//! The computed style of an element, and how the text of a declaration
//! becomes part of it.
const std = @import("std");
const js = @import("js");
const svg = @import("svg");
const css = @import("css.sig");
const Space = @import("space.sig").Space;
const props = @import("props.sig");
const Prop = props.Prop;
const Arena = js.heap.Arena;
const trim = css.trim;
const is = css.is;
const findAny = css.findAny;

/// Straight red, green, blue, alpha, 0..1.
pub const Color = [4]f32;
pub const clear = Color{ 0, 0, 0, 0 };
pub const black = Color{ 0, 0, 0, 1 };

/// px + pct percent of something, or a word.
pub const Len = struct {
    kind: Kind = .px,
    px: f32 = 0,
    pct: f32 = 0,
    calc: ?*const Calc = null,
    pub const Kind = enum(u8) { px, auto, none, min, max, fit, content, normal, number };
    pub const auto = Len{ .kind = .auto };
    pub const none = Len{ .kind = .none };
    pub fn of(x: f32) Len {
        return .{ .px = x };
    }
    pub fn is0(l: Len) bool {
        return l.kind == .px and l.px == 0 and l.pct == 0 and l.calc == null;
    }
    /// In pixels; null when it is a word, or part of something unknown.
    pub fn get(l: Len, base: ?f32) ?f32 {
        if (l.kind != .px) return null;
        if (l.calc) |c| return c.get(base);
        if (l.pct == 0) return l.px;
        return l.px + l.pct / 100 * (base orelse return null);
    }
    pub fn or0(l: Len, base: ?f32) f32 {
        return l.get(base) orelse 0;
    }
    pub fn hasPct(l: Len) bool {
        return l.pct != 0 or l.calc != null;
    }
};
pub const Calc = struct {
    op: enum { min, max, clamp, add, sub, scale },
    x: [3]Len = @splat(.{}),
    n: u8 = 2,
    k: f32 = 1,
    fn get(c: *const Calc, base: ?f32) ?f32 {
        const a = c.x[0].get(base) orelse return null;
        if (c.op == .scale) return a * c.k;
        const b = c.x[1].get(base) orelse return null;
        return switch (c.op) {
            .min => if (c.n == 3) @min(a, b, c.x[2].get(base) orelse return null) else @min(a, b),
            .max => if (c.n == 3) @max(a, b, c.x[2].get(base) orelse return null) else @max(a, b),
            .clamp => @max(a, @min(b, c.x[2].get(base) orelse return null)),
            .add => a + b,
            .sub => a - b,
            .scale => unreachable,
        };
    }
};

pub const Display = enum(u8) { none, contents, block, inline_, inline_block, flow_root, flex, inline_flex, grid, inline_grid, table, inline_table, row_group, header_group, footer_group, row, cell, column, column_group, caption, list_item };
pub const Position = enum(u8) { static, relative, absolute, fixed, sticky };
pub const Side = enum(u8) { none, left, right, both };
pub const Line = enum(u8) { none, hidden, solid, dashed, dotted, double, groove, ridge, inset, outset };
pub const Overflow = enum(u8) { visible, hidden, clip, scroll, auto };
/// Of the box alignment properties; `start` and so on as in flex and grid.
pub const Place = enum(u8) { auto, normal, start, end, center, stretch, baseline, between, around, evenly, left, right, last_baseline };
pub const Align = enum(u8) { start, end, left, right, center, justify, auto };
pub const White = enum(u8) { normal, nowrap, pre, pre_wrap, pre_line, break_spaces };
pub const Blend = @import("vector").Blend;
pub const Tone = @import("tone.sig").Tone;
pub const Cursor = enum(u8) { auto, default, pointer, text, move, crosshair, wait, progress, help, not_allowed, grab, grabbing, none, ew, ns, nesw, nwse, col, row, zoom_in, zoom_out, cell, copy };
pub const Radius = [2]Len;
pub const Stop = struct { color: Color, at: ?Len = null, hint: bool = false };
pub const Gradient = struct {
    kind: enum { linear, radial, conic },
    repeating: bool = false,
    /// Degrees, clockwise from up; with a corner it depends on the box.
    angle: f32 = 180,
    corner: ?[2]i8 = null,
    circle: bool = false,
    extent: enum { closest_side, closest_corner, farthest_side, farthest_corner, given } = .farthest_corner,
    size: [2]Len = .{ .{}, .{} },
    at: [2]Len = .{ .{ .pct = 50 }, .{ .pct = 50 } },
    stops: []const Stop = &.{},
};
pub const Image = union(enum) { none, url: []const u8, gradient: *const Gradient };
pub const Box = enum(u8) { border, padding, content, text };
pub const Repeat = enum(u8) { repeat, no, space, round };
pub const Bg = struct {
    image: Image = .none,
    pos: [2]Len = .{ .{}, .{} },
    size: [2]Len = .{ Len.auto, Len.auto },
    fit: enum(u8) { given, cover, contain } = .given,
    repeat: [2]Repeat = .{ .repeat, .repeat },
    clip: Box = .border,
    origin: Box = .padding,
    fixed: bool = false,
};
pub const Shadow = struct { x: f32 = 0, y: f32 = 0, blur: f32 = 0, spread: f32 = 0, color: Color = black, inside: bool = false };
pub const Ease = union(enum) {
    bezier: [4]f32,
    steps: struct { n: f32, start: bool },
    pub const normal = Ease{ .bezier = .{ 0.25, 0.1, 0.25, 1 } };
    pub const linear = Ease{ .bezier = .{ 0, 0, 1, 1 } };
    pub fn at(e: Ease, t: f32) f32 {
        if (t <= 0 and e == .bezier) return 0;
        if (t >= 1) return 1;
        switch (e) {
            .steps => |s| return @min(1, (@floor(t * s.n) + @as(f32, if (s.start) 1 else 0)) / s.n),
            .bezier => |b| {
                if (b[0] == b[1] and b[2] == b[3]) return t;
                var lo: f32 = 0;
                var hi: f32 = 1;
                var u = t;
                for (0..24) |_| {
                    const x = curve(b[0], b[2], u);
                    if (@abs(x - t) < 1e-5) break;
                    if (x < t) lo = u else hi = u;
                    u = (lo + hi) / 2;
                }
                return curve(b[1], b[3], u);
            },
        }
    }
    fn curve(a: f32, b: f32, u: f32) f32 {
        const v = 1 - u;
        return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u;
    }
};
pub const Transition = struct { prop: Prop = .all, any: bool = true, off: bool = false, dur: f32 = 0, delay: f32 = 0, ease: Ease = Ease.normal };
pub const Animation = struct {
    name: []const u8 = "",
    dur: f32 = 0,
    delay: f32 = 0,
    ease: Ease = Ease.normal,
    count: f32 = 1,
    dir: enum { normal, reverse, alternate, alternate_reverse } = .normal,
    fill: enum { none, forwards, backwards, both } = .none,
    paused: bool = false,
};
pub const Move = union(enum) {
    translate: [3]Len,
    scale: [3]f32,
    /// An axis and degrees.
    rotate: [4]f32,
    skew: [2]f32,
    matrix: [16]f32,
    eye: f32,
};
pub const Filter = struct {
    kind: enum { blur, brightness, contrast, grayscale, hue, invert, opacity, saturate, sepia, shadow },
    x: f32 = 0,
    shadow: Shadow = .{},
};
pub const TrackSize = union(enum) { len: Len, fr: f32, fit: Len };
pub const Track = struct { min: TrackSize = .{ .len = Len.auto }, max: TrackSize = .{ .len = Len.auto } };
pub const Name = struct { line: u32, name: []const u8 };
pub const Tracks = struct {
    list: []const Track = &.{},
    names: []const Name = &.{},
    /// Where repeat(auto-fill, …) stands, and how many tracks it repeats.
    auto_at: u32 = 0,
    auto_n: u32 = 0,
    auto_fit: bool = false,
};
/// A line of a grid: a number, `span n`, or a name.
pub const GridLine = struct { n: i32 = 0, span: bool = false, name: []const u8 = "" };
pub const ListKind = enum(u8) { none, disc, circle, square, closed, opened, decimal, decimal_zero, lower_alpha, upper_alpha, lower_roman, upper_roman, lower_greek, hebrew, string };
pub const ListType = struct { kind: ListKind = .disc, s: []const u8 = "" };
pub const Clip = union(enum) {
    none,
    inset: struct { d: [4]Len, r: Len },
    circle: struct { r: ?Len, at: [2]Len },
    ellipse: struct { r: [2]Len, at: [2]Len },
    polygon: []const [2]Len,
};
pub const Paint = union(enum) { none, color: Color, url: []const u8 };
pub const Vars = struct { up: ?*const Vars, names: []const Var };
pub const Var = struct { name: []const u8, value: ?[]const u8 };

pub const Style = struct {
    display: Display = .inline_,
    position: Position = .static,
    float: Side = .none,
    clear: Side = .none,
    border_box: bool = false,
    width: Len = Len.auto,
    height: Len = Len.auto,
    min_w: Len = Len.auto,
    min_h: Len = Len.auto,
    max_w: Len = Len.none,
    max_h: Len = Len.none,
    inset: [4]Len = @splat(Len.auto),
    margin: [4]Len = @splat(.{}),
    padding: [4]Len = @splat(.{}),
    border_w: [4]f32 = @splat(3),
    border_s: [4]Line = @splat(.none),
    border_c: [4]?Color = @splat(null),
    radius: [4]Radius = @splat(.{ .{}, .{} }),
    outline_w: f32 = 3,
    outline_s: Line = .none,
    outline_c: ?Color = null,
    outline_offset: f32 = 0,
    background: Color = clear,
    bg: []const Bg = &.{},
    opacity: f32 = 1,
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    z: ?i32 = null,
    flex_dir: enum(u8) { row, row_reverse, column, column_reverse } = .row,
    flex_wrap: enum(u8) { no, wrap, reverse } = .no,
    grow: f32 = 0,
    shrink: f32 = 1,
    basis: Len = Len.auto,
    order: i32 = 0,
    align_items: Place = .normal,
    align_self: Place = .auto,
    align_content: Place = .normal,
    justify_content: Place = .normal,
    justify_items: Place = .normal,
    justify_self: Place = .auto,
    row_gap: Len = .{},
    col_gap: Len = .{ .kind = .normal },
    grid_cols: Tracks = .{},
    grid_rows: Tracks = .{},
    grid_areas: []const []const u8 = &.{},
    auto_cols: []const Track = &.{},
    auto_rows: []const Track = &.{},
    grid_flow: struct { column: bool = false, dense: bool = false } = .{},
    grid_at: [4]GridLine = @splat(.{}),
    transform: []const Move = &.{},
    origin: [2]Len = .{ .{ .pct = 50 }, .{ .pct = 50 } },
    /// Of a shape in a drawing: transforms are about its own box.
    fill_box: bool = false,
    translate: ?[2]Len = null,
    rotate: f32 = 0,
    scale: [2]f32 = .{ 1, 1 },
    origin_z: f32 = 0,
    perspective: f32 = 0,
    eye_at: [2]Len = .{ .{ .pct = 50 }, .{ .pct = 50 } },
    preserve_3d: bool = false,
    back_hidden: bool = false,
    transitions: []const Transition = &.{},
    animations: []const Animation = &.{},
    shadows: []const Shadow = &.{},
    filter: []const Filter = &.{},
    backdrop: []const Filter = &.{},
    blend: Blend = .normal,
    tone: ?Tone = null,
    isolate: bool = false,
    clip_path: Clip = .none,
    clip: bool = false,
    mask: []const Bg = &.{},
    fit: enum(u8) { fill, contain, cover, none, scale_down } = .fill,
    fit_pos: [2]Len = .{ .{ .pct = 50 }, .{ .pct = 50 } },
    ratio: f32 = 0,
    valign: union(enum) { baseline, sub, super, top, text_top, middle, bottom, text_bottom, len: Len } = .baseline,
    ellipsis: bool = false,
    line_clamp: u32 = 0,
    deco: struct { under: bool = false, over: bool = false, through: bool = false } = .{},
    deco_color: ?Color = null,
    deco_style: enum(u8) { solid, double, dotted, dashed, wavy } = .solid,
    deco_width: ?f32 = null,
    table_fixed: bool = false,
    content: ?[]const u8 = null,
    counter_reset: []const u8 = "",
    counter_inc: []const u8 = "",
    counter_set: []const u8 = "",
    resize: enum(u8) { none, both, horizontal, vertical } = .none,
    appearance: bool = true,
    will_change: bool = false,
    contain: bool = false,
    unicode_bidi: enum(u8) { normal, embed, isolate, override, isolate_override, plaintext } = .normal,
    columns: u32 = 0,
    column_w: Len = Len.auto,
    /// Is not cut at the end of a column.
    whole: bool = false,
    /// Lies across all columns.
    spans: bool = false,
    column_rule_w: f32 = 3,
    column_rule_s: Line = .none,
    column_rule_c: ?Color = null,
    smooth: bool = false,
    scrollbar_w: enum(u8) { auto, thin, none } = .auto,
    stop_color: Color = black,
    stop_opacity: f32 = 1,
    ignored: void = {},

    color: Color = black,
    family: []const u8 = "",
    size: f32 = 16,
    weight: f32 = 400,
    italic: bool = false,
    small_caps: bool = false,
    /// normal, a number (in px), or pixels
    line_height: Len = .{ .kind = .normal },
    letter_space: f32 = 0,
    word_space: f32 = 0,
    @"align": Align = .start,
    align_last: Align = .auto,
    transform_text: enum(u8) { none, upper, lower, capital } = .none,
    indent: Len = .{},
    white: White = .normal,
    /// `any` also counts when a box asks how narrow it can get.
    break_word: enum(u8) { no, yes, any } = .no,
    break_all: enum(u8) { normal, all, keep } = .normal,
    tab: f32 = 8,
    list: ListType = .{},
    list_inside: bool = false,
    visible: bool = true,
    cursor: Cursor = .auto,
    rtl: bool = false,
    no_pointer: bool = false,
    no_select: enum(u8) { auto, none, all } = .auto,
    text_shadows: []const Shadow = &.{},
    deco_offset: ?f32 = null,
    collapse: bool = false,
    spacing: [2]f32 = .{ 0, 0 },
    caption_bottom: bool = false,
    quotes: []const u8 = "",
    accent: ?Color = null,
    caret: ?Color = null,
    scheme: enum(u8) { normal, light, dark } = .normal,
    fill_text: ?Color = null,
    text_stroke_w: f32 = 0,
    text_stroke_c: ?Color = null,
    pixelated: bool = false,
    fill: Paint = .{ .color = black },
    fill_opacity: f32 = 1,
    fill_even: bool = false,
    stroke: Paint = .none,
    stroke_w: Len = .{ .px = 1 },
    stroke_opacity: f32 = 1,
    cap: enum(u8) { butt, round, square } = .butt,
    join: enum(u8) { miter, round, bevel } = .miter,
    miter: f32 = 4,
    dashes: []const Len = &.{},
    dash_offset: Len = .{},
    anchor: enum(u8) { start, middle, end } = .start,
    baseline: enum(u8) { auto, middle, hanging, central, top, bottom } = .auto,

    /// Custom properties.
    vars: ?*const Vars = null,
    /// ::before and the like, when rules give them something to show.
    before: ?*Style = null,
    after: ?*Style = null,
    marker: ?*Style = null,
    first_letter: ?*Style = null,
    placeholder: ?*Style = null,
    selection: ?*Style = null,
    backdrop_el: ?*Style = null,
    scrollbar: ?*Style = null,
    thumb: ?*Style = null,
    track: ?*Style = null,
    range_thumb: ?*Style = null,
    range_track: ?*Style = null,
    /// Without what animations do to it, when they do.
    base: ?*Style = null,
    file_button: ?*Style = null,

    pub fn lineOf(s: *const Style) ?f32 {
        return switch (s.line_height.kind) {
            .normal => null,
            .number => s.line_height.px * s.size,
            else => s.line_height.or0(s.size),
        };
    }
    pub fn edge(s: *const Style, i: usize) f32 {
        return if (s.border_s[i] == .none or s.border_s[i] == .hidden) 0 else s.border_w[i];
    }
    pub fn edgeColor(s: *const Style, i: usize) Color {
        return s.border_c[i] orelse s.color;
    }
    pub fn moves(s: *const Style) bool {
        return s.transform.len > 0 or s.translate != null or s.rotate != 0 or s.scale[0] != 1 or s.scale[1] != 1;
    }
    pub fn mixes(s: *const Style) bool {
        return s.blend != .normal or s.tone != null;
    }
    /// Its children stand in the same space as it does.
    pub fn deep(s: *const Style) bool {
        return s.preserve_3d and s.opacity >= 1 and s.filter.len == 0 and !s.mixes() and !s.isolate and s.clip_path == .none and s.mask.len == 0 and !s.clips();
    }
    /// Everything in it is painted together, at one place in the order.
    pub fn stacks(s: *const Style) bool {
        return (s.z != null and s.position != .static) or s.position == .fixed or s.position == .sticky or s.opacity < 1 or s.moves() or s.filter.len > 0 or s.backdrop.len > 0 or s.mixes() or s.isolate or s.clip_path != .none or s.mask.len > 0 or s.will_change or s.preserve_3d or s.perspective > 0;
    }
    pub fn holdsAbsolute(s: *const Style) bool {
        return s.position != .static or s.moves() or s.filter.len > 0 or s.will_change or s.contain or s.preserve_3d or s.perspective > 0;
    }
    pub fn clips(s: *const Style) bool {
        return s.overflow_x != .visible or s.overflow_y != .visible;
    }
    pub fn holdsFixed(s: *const Style) bool {
        return s.moves() or s.filter.len > 0 or s.will_change;
    }
    pub fn keepsLines(s: *const Style) bool {
        return s.white == .pre or s.white == .pre_wrap or s.white == .pre_line or s.white == .break_spaces;
    }
    pub fn keepsSpaces(s: *const Style) bool {
        return s.white == .pre or s.white == .pre_wrap or s.white == .break_spaces;
    }
    pub fn wraps(s: *const Style) bool {
        return s.white != .pre and s.white != .nowrap;
    }

    /// What a child has before any rule speaks.
    pub fn child(p: *const Style) Style {
        var s = Style{};
        inline for (props.infos) |q| if (q.inherited) {
            @field(s, q.f) = @field(p, q.f);
        };
        s.vars = p.vars;
        return s;
    }
};

const initial = Style{};
/// Takes one property over from another style.
pub fn copy(p: Prop, to: *Style, from: *const Style) void {
    @setEvalBranchQuota(20000);
    switch (p) {
        inline else => |q| {
            const n = comptime props.infos[@intFromEnum(q)];
            if (n.f.len == 0) {
                inline for (n.sub) |x| copy(x, to, from);
            } else if (n.i) |i| @field(to, n.f)[i] = @field(from, n.f)[i] else @field(to, n.f) = @field(from, n.f);
        },
    }
}
pub fn sameIn(p: Prop, a: *const Style, b: *const Style) bool {
    @setEvalBranchQuota(20000);
    switch (p) {
        inline else => |q| {
            const n = comptime props.infos[@intFromEnum(q)];
            if (n.f.len == 0) {
                inline for (n.sub) |x| if (!sameIn(x, a, b)) return false;
                return true;
            }
            return if (n.i) |i| equal(@field(a, n.f)[i], @field(b, n.f)[i]) else equal(@field(a, n.f), @field(b, n.f));
        },
    }
}
pub fn equal(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .one) return a == b or ((p.child == Calc or p.child == Gradient) and equal(a.*, b.*));
            if (a.len != b.len) return false;
            if (a.ptr == b.ptr) return true;
            for (a, b) |x, y| if (!equal(x, y)) return false;
            return true;
        },
        .optional => return if (a) |x| (if (b) |y| equal(x, y) else false) else b == null,
        .@"struct" => |s| {
            inline for (s.field_names) |f| if (!equal(@field(a, f), @field(b, f))) return false;
            return true;
        },
        .array => {
            for (a, b) |x, y| if (!equal(x, y)) return false;
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |x, tag| return equal(x, @field(b, @tagName(tag))),
            }
        },
        .void => return true,
        else => return a == b,
    }
}
/// A copy whose lists lie in `a`.
pub fn keep(a: *Arena, v: anytype) error{OutOfMemory}!@TypeOf(v) {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.child == Style or p.child == Vars) return v;
            if (p.size == .one) {
                const n = try a.alloc(p.child, 1);
                n[0] = try keep(a, v.*);
                return &n[0];
            }
            const n = try a.alloc(p.child, v.len);
            for (v, n) |x, *y| y.* = try keep(a, x);
            return n;
        },
        .optional => return if (v) |x| try keep(a, x) else null,
        .@"struct" => |s| {
            var r = v;
            inline for (s.field_names) |f| @field(r, f) = try keep(a, @field(v, f));
            return r;
        },
        .array => {
            var r = v;
            for (&r) |*x| x.* = try keep(a, x.*);
            return r;
        },
        .@"union" => switch (v) {
            inline else => |x, tag| return @unionInit(T, @tagName(tag), try keep(a, x)),
        },
        else => return v,
    }
}

// ── In between two styles ───────────────────────────────────────────────────

fn mix(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}
fn between(m: *Arena, a: anytype, b: @TypeOf(a), t: f32) @TypeOf(a) {
    const T = @TypeOf(a);
    const late = if (t < 0.5) a else b;
    switch (T) {
        f32 => return mix(a, b, t),
        Color => {
            const al = mix(a[3], b[3], t);
            if (al <= 0) return .{ b[0], b[1], b[2], 0 };
            var r: Color = undefined;
            for (0..3) |i| r[i] = mix(a[i] * a[3], b[i] * b[3], t) / al;
            r[3] = al;
            return r;
        },
        ?Color => return if (a != null and b != null) between(m, a.?, b.?, t) else late,
        Len => {
            if (a.kind != b.kind or (a.kind != .px and a.kind != .number)) return late;
            if (a.calc == null and b.calc == null) return .{ .kind = a.kind, .px = mix(a.px, b.px, t), .pct = mix(a.pct, b.pct, t) };
            const c = m.alloc(Calc, 3) catch return late;
            c[0] = .{ .op = .scale, .k = 1 - t, .x = .{ a, .{}, .{} } };
            c[1] = .{ .op = .scale, .k = t, .x = .{ b, .{}, .{} } };
            c[2] = .{ .op = .add, .x = .{ .{ .calc = &c[0] }, .{ .calc = &c[1] }, .{} } };
            return .{ .calc = &c[2] };
        },
        ?[2]Len => {
            const zero = [2]Len{ .{}, .{} };
            const x = a orelse zero;
            const y = b orelse zero;
            return .{ between(m, x[0], y[0], t), between(m, x[1], y[1], t) };
        },
        Shadow => return .{ .x = mix(a.x, b.x, t), .y = mix(a.y, b.y, t), .blur = mix(a.blur, b.blur, t), .spread = mix(a.spread, b.spread, t), .color = between(m, a.color, b.color, t), .inside = b.inside },
        Paint => return if (a == .color and b == .color) .{ .color = between(m, a.color, b.color, t) } else late,
        []const Shadow => {
            const n = @max(a.len, b.len);
            const r = m.alloc(Shadow, n) catch return late;
            for (r, 0..) |*q, i| {
                var x = if (i < a.len) a[i] else Shadow{ .color = clear, .inside = b[i].inside };
                var y = if (i < b.len) b[i] else Shadow{ .color = clear, .inside = a[i].inside };
                if (i >= a.len) x.color = .{ y.color[0], y.color[1], y.color[2], 0 };
                if (i >= b.len) y.color = .{ x.color[0], x.color[1], x.color[2], 0 };
                q.* = between(m, x, y, t);
            }
            return r;
        },
        []const Move => {
            const n = @max(a.len, b.len);
            const r = m.alloc(Move, n) catch return late;
            for (r, 0..) |*q, i| {
                const x = if (i < a.len) a[i] else rest(b[i]);
                const y = if (i < b.len) b[i] else rest(a[i]);
                if (std.meta.activeTag(x) != std.meta.activeTag(y)) return late;
                q.* = switch (x) {
                    inline else => |v, tag| @unionInit(Move, @tagName(tag), between(m, v, @field(y, @tagName(tag)), t)),
                };
            }
            return r;
        },
        []const Filter => {
            const n = @max(a.len, b.len);
            const r = m.alloc(Filter, n) catch return late;
            for (r, 0..) |*q, i| {
                const x = if (i < a.len) a[i] else noFilter(b[i]);
                const y = if (i < b.len) b[i] else noFilter(a[i]);
                if (x.kind != y.kind) return late;
                q.* = .{ .kind = x.kind, .x = mix(x.x, y.x, t), .shadow = between(m, x.shadow, y.shadow, t) };
            }
            return r;
        },
        []const Bg => {
            if (a.len != b.len) return late;
            const r = m.alloc(Bg, a.len) catch return late;
            for (r, a, b) |*q, x, y| {
                q.* = y;
                q.pos = between(m, x.pos, y.pos, t);
                if (x.fit == .given and y.fit == .given) q.size = between(m, x.size, y.size, t);
                if (!equal(x.image, y.image) and t < 0.5) q.image = x.image;
            }
            return r;
        },
        else => {},
    }
    if (@typeInfo(T) == .array) {
        var r = a;
        for (&r, a, b) |*q, x, y| q.* = between(m, x, y, t);
        return r;
    }
    return late;
}
fn rest(v: Move) Move {
    return switch (v) {
        .translate => .{ .translate = @splat(.{}) },
        .scale => .{ .scale = .{ 1, 1, 1 } },
        .rotate => |r| .{ .rotate = .{ r[0], r[1], r[2], 0 } },
        .skew => .{ .skew = .{ 0, 0 } },
        .matrix => .{ .matrix = (Space{}).m },
        .eye => .{ .eye = 0 },
    };
}
fn noFilter(f: Filter) Filter {
    return .{ .kind = f.kind, .x = switch (f.kind) {
        .brightness, .contrast, .opacity, .saturate => 1,
        else => 0,
    }, .shadow = .{ .color = clear } };
}
/// Property p of `to`, at t of the way from a to b.
pub fn blendIn(m: *Arena, p: Prop, to: *Style, a: *const Style, b: *const Style, t: f32) void {
    @setEvalBranchQuota(20000);
    switch (p) {
        inline else => |q| {
            const n = comptime props.infos[@intFromEnum(q)];
            if (n.f.len == 0) {
                inline for (n.sub) |x| blendIn(m, x, to, a, b, t);
            } else if (comptime std.mem.eql(u8, n.f, "visible")) {
                to.visible = if (a.visible == b.visible) a.visible else (t < 1 and a.visible) or (t > 0 and b.visible);
            } else if (n.i) |i| {
                @field(to, n.f)[i] = between(m, @field(a, n.f)[i], @field(b, n.f)[i], t);
            } else @field(to, n.f) = between(m, @field(a, n.f), @field(b, n.f), t);
        },
    }
}
/// Whether a transition of `all` moves it.
pub fn canMove(p: Prop) bool {
    return switch (p) {
        .display, .position, .@"transition-property", .@"animation-name", .custom, .content, .cursor, .@"font-family" => false,
        else => true,
    };
}
/// Changing it leaves everything in its place.
pub fn paintOnly(p: Prop) bool {
    return switch (p) {
        .transform, .translate, .rotate, .scale, .opacity, .color, .@"background-color", .@"background-image", .@"background-position", .@"box-shadow", .filter, .@"backdrop-filter", .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color", .@"border-color", .fill, .stroke, .@"stroke-dashoffset", .@"stroke-dasharray", .@"text-shadow", .@"outline-color", .visibility, .@"clip-path" => true,
        else => false,
    };
}

// ── Reading values ──────────────────────────────────────────────────────────

pub const Ctx = struct {
    a: *Arena,
    /// Brackets around the calculation of the moment.
    inside: u8 = 0,
    /// Sizes that units are made of.
    em: f32 = 16,
    rem: f32 = 16,
    lh: f32 = 20,
    ch: f32 = 8,
    vw: f32 = 800,
    vh: f32 = 600,
    parent: *const Style = &initial,
    current: Color = black,
    dark: bool = false,
    /// Letters are so much larger than the page wants them, and the pixel
    /// of the moment with them.
    letters: f32 = 1,
    unit: f32 = 1,
};

/// Whether a declaration makes sense, for @supports and CSS.supports().
pub fn understood(d: css.Decl) bool {
    if (d.prop == .custom or std.mem.indexOf(u8, d.value, "var(") != null) return true;
    for ([_][]const u8{ "inherit", "initial", "unset", "revert" }) |w| if (css.is(d.value, w)) return true;
    var mem: [4096]u8 align(4096) = undefined;
    var a = Arena{ .region = .{ .base = &mem, .size = mem.len, .committed = mem.len } };
    var s = Style{};
    var c = Ctx{ .a = &a };
    return apply(&s, d.prop, d.value, &c) catch true;
}

/// The words of a value, brackets kept together.
const Words = struct {
    s: []const u8,
    i: usize = 0,
    fn next(w: *Words) ?[]const u8 {
        while (w.i < w.s.len and css.isSpace(w.s[w.i])) w.i += 1;
        if (w.i >= w.s.len) return null;
        if (w.s[w.i] == '/') {
            w.i += 1;
            return "/";
        }
        const e = findAny(w.s, w.i, " \t\n\r\x0c/");
        defer w.i = e;
        return w.s[w.i..e];
    }
    fn peek(w: *Words) ?[]const u8 {
        const i = w.i;
        defer w.i = i;
        return w.next();
    }
};
fn words(s: []const u8) Words {
    return .{ .s = s };
}
const Parts = struct {
    s: []const u8,
    i: usize = 0,
    fn next(p: *Parts) ?[]const u8 {
        if (p.i > p.s.len) return null;
        const e = findAny(p.s, p.i, ",");
        defer p.i = e + 1;
        return trim(p.s[p.i..e]);
    }
};
fn commas(s: []const u8) Parts {
    return .{ .s = s };
}
const Call = struct { name: []const u8, args: []const u8 };
fn call(s: []const u8) ?Call {
    const at = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    if (at == 0) return null;
    const e = css.closing(s, at);
    if (trim(s[@min(s.len, e + 1)..]).len > 0) return null;
    return .{ .name = s[0..at], .args = trim(s[at + 1 .. e]) };
}

pub fn number(s0: []const u8) ?f32 {
    const s = trim(s0);
    if (call(s)) |c| if (isMath(c.name)) {
        var cx = Ctx{ .a = undefined };
        const r = sum(s, &cx) orelse return null;
        return if (r.kind == .number) r.px else null;
    };
    const r = js.strings.decimalPrefix(s) orelse return null;
    if (r.n != s.len) return null;
    return @floatCast(r.x);
}
fn percent(s: []const u8) ?f32 {
    if (std.mem.endsWith(u8, s, "%")) return (number(s[0 .. s.len - 1]) orelse return null) / 100;
    return number(s);
}
pub fn angle(s: []const u8) ?f32 {
    const r = js.strings.decimalPrefix(s) orelse {
        const c = call(s) orelse return null;
        if (!is(c.name, "calc")) return null;
        // calc(360deg * 0.4) and the like
        var it = std.mem.splitScalar(u8, c.args, '*');
        var x: f32 = 1;
        while (it.next()) |p| x *= angle(trim(p)) orelse number(p) orelse return null;
        return x;
    };
    const u = s[r.n..];
    const x: f32 = @floatCast(r.x);
    if (u.len == 0) return if (x == 0) 0 else null;
    if (is(u, "deg")) return x;
    if (is(u, "turn")) return x * 360;
    if (is(u, "rad")) return x * 180 / std.math.pi;
    if (is(u, "grad")) return x * 0.9;
    return null;
}
/// Milliseconds.
pub fn time(s: []const u8) ?f32 {
    const r = js.strings.decimalPrefix(s) orelse {
        const c = call(s) orelse return null;
        if (!is(c.name, "calc")) return null;
        var it = std.mem.splitScalar(u8, c.args, '*');
        var x: f32 = 1;
        while (it.next()) |p| x *= time(trim(p)) orelse number(p) orelse return null;
        return x;
    };
    const x: f32 = @floatCast(r.x);
    if (is(s[r.n..], "ms")) return x;
    if (is(s[r.n..], "s")) return x * 1000;
    return null;
}
fn isMath(n: []const u8) bool {
    return for ([_][]const u8{ "calc", "min", "max", "clamp", "-webkit-calc", "abs", "round", "mod", "rem", "sin", "cos", "sqrt", "pow" }) |x| {
        if (is(n, x)) break true;
    } else false;
}
/// A length or percentage; a bare number has kind `number`.
fn dim(s: []const u8, c: *Ctx) ?Len {
    if (s.len == 0) return null;
    if (call(s)) |f| {
        if (isMath(f.name)) return sum(s, c);
        return null;
    }
    const r = js.strings.decimalPrefix(s) orelse return null;
    const x: f32 = @floatCast(r.x);
    const u = s[r.n..];
    if (u.len == 0) return .{ .kind = .number, .px = x };
    if (u[0] == '%') return if (u.len == 1) .{ .pct = x } else null;
    const units = [_]struct { []const u8, f32 }{
        .{ "px", c.unit },                .{ "em", c.em },        .{ "rem", c.rem },      .{ "vw", c.vw / 100 },  .{ "vh", c.vh / 100 },
        .{ "dvh", c.vh / 100 },           .{ "svh", c.vh / 100 }, .{ "lvh", c.vh / 100 }, .{ "dvw", c.vw / 100 }, .{ "svw", c.vw / 100 },
        .{ "vmin", @min(c.vw, c.vh) / 100 }, .{ "vmax", @max(c.vw, c.vh) / 100 },        .{ "ch", c.ch },        .{ "ex", c.em * 0.5 },
        .{ "pt", c.unit * 4.0 / 3.0 },    .{ "pc", c.unit * 16 }, .{ "in", c.unit * 96 }, .{ "cm", c.unit * 96.0 / 2.54 }, .{ "mm", c.unit * 96.0 / 25.4 },
        .{ "lh", c.lh },                  .{ "q", c.unit * 96.0 / 101.6 },   .{ "vi", c.vw / 100 },  .{ "vb", c.vh / 100 },  .{ "cqw", c.vw / 100 },
        .{ "cqi", c.vw / 100 },           .{ "cqh", c.vh / 100 }, .{ "lvw", c.vw / 100 }, .{ "rlh", c.rem * 1.2 },
    };
    for (units) |q| if (is(u, q[0])) return .{ .px = x * q[1] };
    return null;
}
fn node(c: *Ctx, k: Calc) ?Len {
    const p = c.a.alloc(Calc, 1) catch return null;
    p[0] = k;
    return .{ .calc = &p[0] };
}
fn plain(l: Len) bool {
    return l.calc == null;
}
/// Terms joined by + and -.
fn sum(s: []const u8, c: *Ctx) ?Len {
    if (c.inside == 64) return null;
    c.inside += 1;
    defer c.inside -= 1;
    var acc: ?Len = null;
    var sign: f32 = 1;
    var i: usize = 0;
    var from: usize = 0;
    while (true) {
        // + and - stand between blanks
        const e = blk: {
            var k = i;
            while (true) {
                k = findAny(s, k, "+-");
                if (k >= s.len) break :blk s.len;
                if (k > 0 and css.isSpace(s[k - 1]) and k + 1 < s.len and css.isSpace(s[k + 1])) break :blk k;
                k += 1;
            }
        };
        const t = product(trim(s[from..e]), c) orelse return null;
        if (acc) |a| {
            if ((a.kind == .number) != (t.kind == .number)) return null;
            if (plain(a) and plain(t)) {
                acc = .{ .kind = a.kind, .px = a.px + sign * t.px, .pct = a.pct + sign * t.pct };
            } else acc = node(c, .{ .op = if (sign > 0) .add else .sub, .x = .{ a, t, .{} } }) orelse return null;
        } else acc = t;
        if (e >= s.len) return acc;
        sign = if (s[e] == '-') -1 else 1;
        from = e + 1;
        i = from;
    }
}
fn product(s: []const u8, c: *Ctx) ?Len {
    var acc: ?Len = null;
    var div = false;
    var from: usize = 0;
    while (true) {
        const e = findAny(s, from, "*/");
        const t = atom(trim(s[from..e]), c) orelse return null;
        if (acc) |a| {
            if (div) {
                if (t.kind != .number) {
                    // like units go away
                    if (a.kind == .number or !plain(a) or !plain(t) or t.px == 0) return null;
                    acc = .{ .kind = .number, .px = a.px / t.px };
                } else acc = scaled(a, 1 / t.px, c) orelse return null;
            } else if (t.kind == .number) {
                acc = scaled(a, t.px, c) orelse return null;
            } else if (a.kind == .number) {
                acc = scaled(t, a.px, c) orelse return null;
            } else return null;
        } else acc = t;
        if (e >= s.len) return acc;
        div = s[e] == '/';
        from = e + 1;
    }
}
fn scaled(a: Len, k: f32, c: *Ctx) ?Len {
    if (plain(a)) return .{ .kind = a.kind, .px = a.px * k, .pct = a.pct * k };
    return node(c, .{ .op = .scale, .k = k, .x = .{ a, .{}, .{} } });
}
fn atom(s: []const u8, c: *Ctx) ?Len {
    if (s.len == 0) return null;
    if (s[0] == '(') return sum(trim(s[1..css.closing(s, 0)]), c);
    if (is(s, "pi")) return .{ .kind = .number, .px = std.math.pi };
    if (is(s, "e")) return .{ .kind = .number, .px = std.math.e };
    if (is(s, "infinity")) return .{ .kind = .number, .px = 1e9 };
    const f = call(s) orelse return dim(s, c);
    if (is(f.name, "calc") or is(f.name, "-webkit-calc")) return sum(f.args, c);
    var x: [8]Len = undefined;
    var n: usize = 0;
    var it = commas(f.args);
    while (it.next()) |p| {
        if (n == x.len) return null;
        if (n == 0 and is(f.name, "round") and (is(p, "nearest") or is(p, "up") or is(p, "down"))) continue;
        x[n] = sum(p, c) orelse return null;
        n += 1;
    }
    if (n == 0) return null;
    const all_plain = for (x[0..n]) |q| {
        if (!plain(q) or q.pct != 0) break false;
    } else true;
    const is_min = is(f.name, "min");
    if (is_min or is(f.name, "max")) {
        var a = x[0];
        for (x[1..n]) |b| {
            if (all_plain) a.px = if (is_min) @min(a.px, b.px) else @max(a.px, b.px) else a = node(c, .{ .op = if (is_min) .min else .max, .x = .{ a, b, .{} } }) orelse return null;
        }
        return a;
    }
    if (is(f.name, "clamp")) {
        if (n != 3) return null;
        if (all_plain) return .{ .kind = x[0].kind, .px = @max(x[0].px, @min(x[1].px, x[2].px)) };
        return node(c, .{ .op = .clamp, .n = 3, .x = x[0..3].* });
    }
    if (!all_plain) return null;
    const v = x[0].px;
    const w = if (n > 1) x[1].px else 1;
    const r: f32 = if (is(f.name, "abs")) @abs(v) else if (is(f.name, "round")) @round(v / w) * w else if (is(f.name, "mod") or is(f.name, "rem")) v - @floor(v / w) * w else if (is(f.name, "sin")) @sin(v) else if (is(f.name, "cos")) @cos(v) else if (is(f.name, "sqrt")) @sqrt(v) else if (is(f.name, "pow")) std.math.pow(f32, v, w) else return null;
    return .{ .kind = x[0].kind, .px = r };
}
/// A length or percentage; 0 needs no unit.
pub fn length(s: []const u8, c: *Ctx) ?Len {
    const l = dim(s, c) orelse return null;
    if (l.kind == .number) return if (l.px == 0) .{} else null;
    return l;
}
fn pixels(s: []const u8, c: *Ctx) ?f32 {
    const l = length(s, c) orelse return null;
    return if (l.hasPct()) null else l.px;
}
fn size(s: []const u8, c: *Ctx) ?Len {
    const w = [_]struct { []const u8, Len.Kind }{ .{ "auto", .auto }, .{ "none", .none }, .{ "min-content", .min }, .{ "max-content", .max }, .{ "fit-content", .fit }, .{ "content", .content }, .{ "-webkit-fit-content", .fit }, .{ "normal", .normal }, .{ "-moz-fit-content", .fit } };
    for (w) |q| if (is(s, q[0])) return .{ .kind = q[1] };
    if (is(s, "stretch") or is(s, "-webkit-fill-available") or is(s, "-moz-available")) return .{ .pct = 100 };
    if (call(s)) |f| if (is(f.name, "fit-content")) return .{ .kind = .fit };
    return length(s, c);
}

// ── Colours ─────────────────────────────────────────────────────────────────

pub fn color(s0: []const u8, c: *const Ctx) ?Color {
    const s = trim(s0);
    if (css.tooNested(s)) return null;
    if (is(s, "currentcolor")) return c.current;
    const f = call(s) orelse {
        const system = [_]struct { []const u8, u32, u32 }{ .{ "canvas", 0xFFFFFF, 0x121212 }, .{ "canvastext", 0, 0xFFFFFF }, .{ "linktext", 0x0000EE, 0x9E9EFF }, .{ "buttonface", 0xEFEFEF, 0x6B6B6B }, .{ "buttontext", 0, 0xFFFFFF }, .{ "field", 0xFFFFFF, 0x3B3B3B }, .{ "fieldtext", 0, 0xFFFFFF }, .{ "graytext", 0x808080, 0x808080 }, .{ "highlight", 0x3390FF, 0x3390FF }, .{ "highlighttext", 0xFFFFFF, 0xFFFFFF }, .{ "accentcolor", 0x0075FF, 0x0075FF }, .{ "buttonborder", 0x767676, 0x858585 } };
        for (system) |q| if (is(s, q[0])) return hex(if (c.dark) q[2] else q[1]);
        return simple(s);
    };
    if (is(f.name, "light-dark")) {
        var it = commas(f.args);
        const l = it.next() orelse return null;
        const d = it.next() orelse return null;
        return color(if (c.dark) d else l, c);
    }
    if (is(f.name, "color-mix")) return colorMix(f.args, c);
    if (is(f.name, "color") or (((std.mem.indexOf(u8, f.args, "from ") == null and (is(f.name, "hsl") or is(f.name, "hsla"))) and std.mem.indexOf(u8, f.args, "none") == null) and std.mem.indexOf(u8, f.args, "calc") == null)) return simple(s);
    // rgb, hsl, hwb, lab, lch, oklab, oklch
    var v: [4]f32 = .{ 0, 0, 0, 1 };
    var pct: [4]bool = @splat(false);
    var n: usize = 0;
    var i: usize = 0;
    const t = f.args;
    var from: ?Color = null;
    if (std.ascii.startsWithIgnoreCase(t, "from ")) {
        i = findAny(t, 5, " \t\n");
        from = color(t[5..i], c) orelse return null;
    }
    while (i < t.len and n < 4) {
        while (i < t.len and (css.isSpace(t[i]) or t[i] == ',' or t[i] == '/')) i += 1;
        if (i >= t.len) break;
        const e = findAny(t, i, " \t\n\r,/");
        const w = t[i..e];
        i = e;
        if (std.mem.endsWith(u8, w, "%")) pct[n] = true;
        if (from) |q| if (w.len == 1 and is(f.name, "rgb")) {
            const k: usize = switch (w[0]) {
                'r' => 0,
                'g' => 1,
                'b' => 2,
                else => return null,
            };
            v[n] = q[k] * 255;
            n += 1;
            continue;
        };
        v[n] = if (is(w, "none")) 0 else if (pct[n]) number(w[0 .. w.len - 1]) orelse return null else angle(w) orelse number(w) orelse return null;
        n += 1;
    }
    if (n < 3) return null;
    if (pct[3]) v[3] /= 100;
    v[3] = std.math.clamp(v[3], 0, 1);
    if (is(f.name, "rgb") or is(f.name, "rgba")) {
        var r: Color = undefined;
        for (0..3) |k| r[k] = std.math.clamp(if (pct[k]) v[k] / 100 else v[k] / 255, 0, 1);
        r[3] = v[3];
        return r;
    }
    if (is(f.name, "hsl") or is(f.name, "hsla")) return hsl(v[0], v[1] / 100, v[2] / 100, v[3]);
    if (is(f.name, "hwb")) {
        const w = v[1] / 100;
        const b = v[2] / 100;
        if (w + b >= 1) return .{ w / (w + b), w / (w + b), w / (w + b), v[3] };
        var r = hsl(v[0], 1, 0.5, v[3]);
        for (r[0..3]) |*x| x.* = x.* * (1 - w - b) + w;
        return r;
    }
    const ok = is(f.name, "oklab") or is(f.name, "oklch");
    if (!ok and !is(f.name, "lab") and !is(f.name, "lch")) return null;
    var L = v[0];
    if (ok and (pct[0])) L /= 100;
    var a = v[1];
    var b = v[2];
    if (std.ascii.endsWithIgnoreCase(f.name, "lch")) {
        if (pct[1]) a *= if (ok) 0.004 else 1.5;
        const h = b * std.math.pi / 180;
        b = a * @sin(h);
        a = a * @cos(h);
    } else {
        if (pct[1]) a *= if (ok) 0.004 else 1.25;
        if (pct[2]) b *= if (ok) 0.004 else 1.25;
    }
    if (ok) return fromOklab(.{ L, a, b, v[3] });
    // CIE Lab (D50) to linear sRGB
    const fy = (L + 16) / 116;
    const fx = fy + a / 500;
    const fz = fy - b / 200;
    const cube = struct {
        fn f_(x: f32) f32 {
            return if (x * x * x > 216.0 / 24389.0) x * x * x else (116 * x - 16) * 27 / 24389;
        }
    }.f_;
    const X = cube(fx) * 0.96422;
    const Y = cube(fy);
    const Z = cube(fz) * 0.82521;
    return finish(3.1338561 * X - 1.6168667 * Y - 0.4906146 * Z, -0.9787684 * X + 1.9161415 * Y + 0.0334540 * Z, 0.0719453 * X - 0.2289914 * Y + 1.4052427 * Z, v[3]);
}
pub fn hex(x: u32) Color {
    return .{ @as(f32, @floatFromInt((x >> 16) & 255)) / 255, @as(f32, @floatFromInt((x >> 8) & 255)) / 255, @as(f32, @floatFromInt(x & 255)) / 255, 1 };
}
fn simple(s: []const u8) ?Color {
    const p = svg.color.parseColor(s, .convert) orelse return null;
    return switch (p) {
        .rgba => |q| .{ q.r, q.g, q.b, q.a },
        .current => null,
    };
}
fn hsl(h0: f32, s: f32, l: f32, a: f32) Color {
    const h = @mod(h0, 360) / 30;
    var r: Color = undefined;
    const m = s * @min(l, 1 - l);
    for ([3]f32{ 0, 8, 4 }, 0..) |n, i| {
        const k = @mod(n + h, 12);
        r[i] = std.math.clamp(l - m * @max(-1, @min(k - 3, 9 - k, 1)), 0, 1);
    }
    r[3] = a;
    return r;
}
fn finish(r: f32, g: f32, b: f32, a: f32) Color {
    var o = Color{ r, g, b, a };
    for (o[0..3]) |*x| x.* = std.math.clamp(svg.color.encode(std.math.clamp(x.*, 0, 1)), 0, 1);
    return o;
}
fn fromOklab(v: [4]f32) Color {
    const l_ = v[0] + 0.3963377774 * v[1] + 0.2158037573 * v[2];
    const m_ = v[0] - 0.1055613458 * v[1] - 0.0638541728 * v[2];
    const s_ = v[0] - 0.0894841775 * v[1] - 1.2914855480 * v[2];
    const l = l_ * l_ * l_;
    const m = m_ * m_ * m_;
    const s = s_ * s_ * s_;
    return finish(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s, v[3]);
}
fn toOklab(c: Color) [4]f32 {
    const r = svg.color.decode(c[0]);
    const g = svg.color.decode(c[1]);
    const b = svg.color.decode(c[2]);
    const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{ 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s, 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s, c[3] };
}
fn colorMix(s: []const u8, c: *const Ctx) ?Color {
    var it = commas(s);
    const space = it.next() orelse return null;
    var col: [2]Color = undefined;
    var share: [2]?f32 = .{ null, null };
    for (0..2) |i| {
        var w = words(it.next() orelse return null);
        var got = false;
        while (w.next()) |x| {
            if (std.mem.endsWith(u8, x, "%")) share[i] = percent(x) else {
                col[i] = color(x, c) orelse return null;
                got = true;
            }
        }
        if (!got) return null;
    }
    const p1 = share[0] orelse if (share[1]) |q| 1 - q else 0.5;
    const p2 = share[1] orelse (1 - p1);
    if (p1 + p2 <= 0) return null;
    const t = p2 / (p1 + p2);
    const ok = std.mem.indexOf(u8, space, "srgb") == null;
    var a = if (ok) toOklab(col[0]) else col[0];
    const b = if (ok) toOklab(col[1]) else col[1];
    const al = mix(a[3], b[3], t);
    if (al <= 0) return clear;
    for (0..3) |i| a[i] = mix(a[i] * a[3], b[i] * b[3], t) / al;
    a[3] = al;
    var r = if (ok) fromOklab(a) else a;
    r[3] *= @min(1, p1 + p2);
    return r;
}

// ── Properties ──────────────────────────────────────────────────────────────

fn word(comptime T: type, s: []const u8, comptime list_: anytype) ?T {
    inline for (list_) |q| if (is(s, q[0])) return @as(T, q[1]);
    return null;
}
fn onOff(s: []const u8, yes: []const u8) bool {
    return is(s, yes);
}
fn four(comptime T: type, s: []const u8, c: *Ctx, comptime f: fn ([]const u8, *Ctx) ?T) ?[4]T {
    var w = words(s);
    var v: [4]T = undefined;
    var n: usize = 0;
    while (w.next()) |x| {
        if (n == 4) return null;
        v[n] = f(x, c) orelse return null;
        n += 1;
    }
    switch (n) {
        1 => return @splat(v[0]),
        2 => return .{ v[0], v[1], v[0], v[1] },
        3 => return .{ v[0], v[1], v[2], v[1] },
        4 => return v,
        else => return null,
    }
}
fn lineStyle(s: []const u8, _: *Ctx) ?Line {
    return word(Line, s, .{ .{ "none", .none }, .{ "hidden", .hidden }, .{ "solid", .solid }, .{ "dashed", .dashed }, .{ "dotted", .dotted }, .{ "double", .double }, .{ "groove", .groove }, .{ "ridge", .ridge }, .{ "inset", .inset }, .{ "outset", .outset } });
}
fn lineWidth(s: []const u8, c: *Ctx) ?f32 {
    if (word(f32, s, .{ .{ "thin", 1 }, .{ "medium", 3 }, .{ "thick", 5 } })) |x| return x;
    const x = pixels(s, c) orelse return null;
    if (x < 0) return null;
    return if (x > 0 and x < 1) 1 else x;
}
fn maybeColor(s: []const u8, c: *Ctx) ??Color {
    if (is(s, "currentcolor")) return @as(?Color, null);
    return color(s, c) orelse return null;
}
fn place(s0: []const u8) ?Place {
    var s = s0;
    for ([_][]const u8{ "safe ", "unsafe ", "first " }) |x| if (std.ascii.startsWithIgnoreCase(s, x)) {
        s = trim(s[x.len..]);
    };
    return word(Place, s, .{ .{ "auto", .auto }, .{ "normal", .normal }, .{ "start", .start }, .{ "flex-start", .start }, .{ "self-start", .start }, .{ "end", .end }, .{ "flex-end", .end }, .{ "self-end", .end }, .{ "center", .center }, .{ "stretch", .stretch }, .{ "baseline", .baseline }, .{ "last baseline", .baseline }, .{ "space-between", .between }, .{ "space-around", .around }, .{ "space-evenly", .evenly }, .{ "left", .left }, .{ "right", .right } });
}
fn list(comptime T: type, s: []const u8, c: *Ctx, comptime f: fn ([]const u8, *Ctx) ?T) error{OutOfMemory}!?[]const T {
    if (is(s, "none")) return &.{};
    var tmp: [24]T = undefined;
    var n: usize = 0;
    var it = commas(s);
    while (it.next()) |x| {
        if (n == tmp.len) break;
        tmp[n] = f(x, c) orelse return null;
        n += 1;
    }
    const out = try c.a.alloc(T, n);
    @memcpy(out, tmp[0..n]);
    return out;
}
fn shadow(s: []const u8, c: *Ctx) ?Shadow {
    var r = Shadow{ .color = c.current };
    var v: [4]f32 = @splat(0);
    var n: usize = 0;
    var w = words(s);
    while (w.next()) |x| {
        if (is(x, "inset")) r.inside = true else if (pixels(x, c)) |q| {
            if (n == 4) return null;
            v[n] = q;
            n += 1;
        } else r.color = color(x, c) orelse return null;
    }
    if (n < 2) return null;
    r.x = v[0];
    r.y = v[1];
    r.blur = std.math.clamp(v[2], 0, 300);
    r.spread = v[3];
    return r;
}
fn position(s: []const u8, c: *Ctx) ?[2]Len {
    var w = words(s);
    var v: [4][]const u8 = undefined;
    var n: usize = 0;
    while (w.next()) |x| {
        if (n == 4) return null;
        v[n] = x;
        n += 1;
    }
    if (n == 0) return null;
    var r: [2]?Len = .{ null, null };
    var i: usize = 0;
    var free: usize = 0;
    while (i < n) : (i += 1) {
        const x = v[i];
        const axis: usize = if (is(x, "left") or is(x, "right")) 0 else if (is(x, "top") or is(x, "bottom")) 1 else {
            const l = if (is(x, "center")) Len{ .pct = 50 } else length(x, c) orelse return null;
            if (r[free] != null) free = 1 - free;
            r[free] = l;
            continue;
        };
        const far = is(x, "right") or is(x, "bottom");
        var l = Len{ .pct = if (far) 100 else 0 };
        if (n > 2 and i + 1 < n) if (length(v[i + 1], c)) |d| {
            i += 1;
            l = if (far) .{ .px = -d.px, .pct = 100 - d.pct } else d;
        };
        if (r[axis] != null) r[1 - axis] = r[axis];
        r[axis] = l;
    }
    return .{ r[0] orelse .{ .pct = 50 }, r[1] orelse .{ .pct = 50 } };
}
fn gradient(f: Call, c: *Ctx) error{OutOfMemory}!?*const Gradient {
    var name = f.name;
    if (std.ascii.startsWithIgnoreCase(name, "-webkit-")) name = name[8..];
    var g = Gradient{ .kind = .linear };
    if (std.ascii.startsWithIgnoreCase(name, "repeating-")) {
        g.repeating = true;
        name = name[10..];
    }
    g.kind = word(@TypeOf(g.kind), name, .{ .{ "linear-gradient", .linear }, .{ "radial-gradient", .radial }, .{ "conic-gradient", .conic } }) orelse return null;
    if (g.kind == .conic) g.angle = 0;
    var stops: [40]Stop = undefined;
    var n: usize = 0;
    var it = commas(f.args);
    var first = true;
    while (it.next()) |p| {
        defer first = false;
        if (first and try head(&g, p, c)) continue;
        if (n + 2 > stops.len) break;
        var w = words(p);
        var col: ?Color = null;
        var at: [2]?Len = .{ null, null };
        var k: usize = 0;
        while (w.next()) |x| {
            const l: ?Len = if (g.kind == .conic) (if (angle(x)) |q| Len{ .pct = q / 3.6 } else length(x, c)) else length(x, c);
            if (l) |q| {
                if (k == 2) return null;
                at[k] = q;
                k += 1;
            } else col = color(x, c) orelse return null;
        }
        if (col) |q| {
            stops[n] = .{ .color = q, .at = at[0] };
            n += 1;
            if (at[1]) |e| {
                stops[n] = .{ .color = q, .at = e };
                n += 1;
            }
        } else {
            stops[n] = .{ .color = clear, .at = at[0] orelse return null, .hint = true };
            n += 1;
        }
    }
    if (n == 0) return null;
    const l = try c.a.alloc(Stop, n);
    @memcpy(l, stops[0..n]);
    g.stops = l;
    const out = try c.a.alloc(Gradient, 1);
    out[0] = g;
    return &out[0];
}
/// The part before the colours. False: there is none.
fn head(g: *Gradient, p: []const u8, c: *Ctx) error{OutOfMemory}!bool {
    var w = words(p);
    var any = false;
    var sizes: usize = 0;
    while (w.next()) |x| {
        if (g.kind != .radial) if (angle(x)) |a| {
            g.angle = a;
            any = true;
            continue;
        };
        if (is(x, "from")) {
            g.angle = angle(w.next() orelse return false) orelse return false;
            any = true;
        } else if (is(x, "to")) {
            var k: [2]i8 = .{ 0, 0 };
            while (w.next()) |y| {
                if (is(y, "left")) k[0] = -1;
                if (is(y, "right")) k[0] = 1;
                if (is(y, "top")) k[1] = -1;
                if (is(y, "bottom")) k[1] = 1;
            }
            if (k[0] != 0 and k[1] != 0) g.corner = k else g.angle = if (k[1] == -1) 0 else if (k[0] == 1) 90 else if (k[0] == -1) 270 else 180;
            return true;
        } else if (is(x, "at")) {
            g.at = position(w.s[w.i..], c) orelse return false;
            return true;
        } else if (is(x, "in")) {
            _ = w.next();
            any = true;
        } else if (is(x, "circle") or is(x, "ellipse")) {
            g.circle = is(x, "circle");
            any = true;
        } else if (word(@TypeOf(g.extent), x, .{ .{ "closest-side", .closest_side }, .{ "closest-corner", .closest_corner }, .{ "farthest-side", .farthest_side }, .{ "farthest-corner", .farthest_corner } })) |e| {
            g.extent = e;
            any = true;
        } else if (g.kind == .radial and sizes < 2) {
            const l = length(x, c) orelse return false;
            g.size[sizes] = l;
            if (sizes == 0) g.size[1] = l;
            if (sizes == 0) g.circle = true else g.circle = false;
            sizes += 1;
            g.extent = .given;
            any = true;
        } else return any;
    }
    return any;
}
fn image(s: []const u8, c: *Ctx) error{OutOfMemory}!?Image {
    if (is(s, "none")) return .none;
    const f = call(s) orelse return null;
    if (is(f.name, "url")) return .{ .url = css.unquote(f.args) };
    if (is(f.name, "image-set") or is(f.name, "-webkit-image-set")) {
        var it = commas(f.args);
        var w = words(it.next() orelse return null);
        return image(w.next() orelse return null, c);
    }
    return .{ .gradient = try gradient(f, c) orelse return null };
}
fn boxWord(s: []const u8) ?Box {
    return word(Box, s, .{ .{ "border-box", .border }, .{ "padding-box", .padding }, .{ "content-box", .content }, .{ "text", .text } });
}
fn repeats(s: []const u8) ?Repeat {
    return word(Repeat, s, .{ .{ "repeat", .repeat }, .{ "no-repeat", .no }, .{ "space", .space }, .{ "round", .round } });
}
fn bgSize(b: *Bg, s: []const u8, c: *Ctx) bool {
    if (is(s, "cover")) b.fit = .cover else if (is(s, "contain")) b.fit = .contain else {
        b.fit = .given;
        var w = words(s);
        b.size[0] = size(w.next() orelse return false, c) orelse return false;
        b.size[1] = if (w.next()) |y| size(y, c) orelse return false else Len.auto;
    }
    return true;
}
/// The `background` shorthand and its layers.
fn backgrounds(o: *Style, s: []const u8, c: *Ctx) error{OutOfMemory}!bool {
    var tmp: [12]Bg = undefined;
    var n: usize = 0;
    var col = clear;
    var it = commas(s);
    while (it.next()) |p| {
        if (n == tmp.len) break;
        var b = Bg{};
        var w = words(p);
        var pos: [64]u8 = undefined;
        var pn: usize = 0;
        var boxes: usize = 0;
        var reps: usize = 0;
        while (w.next()) |x| {
            if (std.mem.eql(u8, x, "/")) {
                const from = w.i;
                _ = w.next() orelse return false;
                var e = w.i;
                if (!bgSize(&b, trim(p[from..e]), c)) return false;
                if (w.peek()) |y| if (b.fit == .given and size(y, c) != null) {
                    _ = w.next();
                    e = w.i;
                    if (!bgSize(&b, trim(p[from..e]), c)) return false;
                };
            } else if (try image(x, c)) |im| {
                b.image = im;
            } else if (is(x, "repeat-x")) {
                b.repeat = .{ .repeat, .no };
            } else if (is(x, "repeat-y")) {
                b.repeat = .{ .no, .repeat };
            } else if (repeats(x)) |r| {
                if (reps == 0) b.repeat = .{ r, r } else b.repeat[1] = r;
                reps += 1;
            } else if (boxWord(x)) |q| {
                if (boxes == 0 and q != .text) b.origin = q;
                b.clip = q;
                boxes += 1;
            } else if (is(x, "fixed") or is(x, "local") or is(x, "scroll")) {
                b.fixed = is(x, "fixed");
            } else if (color(x, c)) |q| {
                col = q;
            } else {
                if (pn + x.len + 1 > pos.len) return false;
                @memcpy(pos[pn..][0..x.len], x);
                pos[pn + x.len] = ' ';
                pn += x.len + 1;
            }
        }
        if (pn > 0) b.pos = position(pos[0..pn], c) orelse return false;
        tmp[n] = b;
        n += 1;
    }
    o.background = col;
    const l = try c.a.alloc(Bg, n);
    @memcpy(l, tmp[0..n]);
    o.bg = l;
    return true;
}
/// background-size and the like: one value for each layer, going round.
fn layered(old: []const Bg, s: []const u8, c: *Ctx, p: Prop) error{OutOfMemory}!?[]const Bg {
    var n: usize = 0;
    var it = commas(s);
    while (it.next() != null) n += 1;
    const total = if (p == .@"background-image" or p == .@"mask-image") n else @max(old.len, 1);
    const l = try c.a.alloc(Bg, total);
    it = commas(s);
    for (l, 0..) |*b, i| {
        b.* = if (i < old.len) old[i] else if (old.len > 0 and old[0].image == .none) old[0] else .{};
        const x = it.next() orelse blk: {
            it = commas(s);
            break :blk it.next() orelse return null;
        };
        switch (p) {
            .@"background-image", .@"mask-image" => b.image = try image(x, c) orelse return null,
            .@"background-position" => b.pos = position(x, c) orelse return null,
            .@"background-size" => if (!bgSize(b, x, c)) return null,
            .@"background-clip" => b.clip = boxWord(x) orelse return null,
            .@"background-origin" => b.origin = boxWord(x) orelse return null,
            .@"background-attachment" => b.fixed = is(x, "fixed"),
            .@"background-repeat" => if (is(x, "repeat-x")) {
                b.repeat = .{ .repeat, .no };
            } else if (is(x, "repeat-y")) {
                b.repeat = .{ .no, .repeat };
            } else {
                var w = words(x);
                const r = repeats(w.next() orelse return null) orelse return null;
                b.repeat = .{ r, if (w.next()) |y| repeats(y) orelse return null else r };
            },
            else => unreachable,
        }
    }
    return l;
}
pub fn ease(s: []const u8) ?Ease {
    if (word(Ease, s, .{
        .{ "ease", Ease.normal },
        .{ "linear", Ease.linear },
        .{ "ease-in", Ease{ .bezier = .{ 0.42, 0, 1, 1 } } },
        .{ "ease-out", Ease{ .bezier = .{ 0, 0, 0.58, 1 } } },
        .{ "ease-in-out", Ease{ .bezier = .{ 0.42, 0, 0.58, 1 } } },
        .{ "step-start", Ease{ .steps = .{ .n = 1, .start = true } } },
        .{ "step-end", Ease{ .steps = .{ .n = 1, .start = false } } },
    })) |e| return e;
    const f = call(s) orelse return null;
    var it = commas(f.args);
    if (is(f.name, "cubic-bezier")) {
        var v: [4]f32 = undefined;
        for (&v) |*x| x.* = number(it.next() orelse return null) orelse return null;
        return .{ .bezier = v };
    }
    if (is(f.name, "steps")) {
        const n = number(it.next() orelse return null) orelse return null;
        const w = it.next() orelse "end";
        return .{ .steps = .{ .n = n, .start = is(w, "start") or is(w, "jump-start") } };
    }
    if (is(f.name, "linear")) return Ease.linear;
    return null;
}
fn transition(s: []const u8, _: *Ctx) ?Transition {
    var t = Transition{};
    var times: usize = 0;
    var w = words(s);
    while (w.next()) |x| {
        if (time(x)) |v| {
            if (times == 0) t.dur = v else t.delay = v;
            times += 1;
        } else if (ease(x)) |e| t.ease = e else if (is(x, "allow-discrete")) continue else transProp(&t, x);
    }
    return t;
}
fn transProp(t: *Transition, x: []const u8) void {
    t.any = is(x, "all");
    t.off = is(x, "none");
    if (!t.any) {
        if (props.propOf(x)) |p| t.prop = p else t.off = true;
    }
}
fn animation(s: []const u8, _: *Ctx) ?Animation {
    var a = Animation{};
    var times: usize = 0;
    var w = words(s);
    while (w.next()) |x| {
        if (time(x)) |v| {
            if (times == 0) a.dur = v else a.delay = v;
            times += 1;
        } else if (ease(x)) |e| a.ease = e else if (is(x, "infinite")) a.count = std.math.inf(f32) else if (number(x)) |n| a.count = n else if (animWord(&a, x)) {} else a.name = css.unquote(x);
    }
    return a;
}
fn animWord(a: *Animation, x: []const u8) bool {
    if (word(@TypeOf(a.dir), x, .{ .{ "reverse", .reverse }, .{ "alternate", .alternate }, .{ "alternate-reverse", .alternate_reverse }, .{ "normal", .normal } })) |d| a.dir = d else if (word(@TypeOf(a.fill), x, .{ .{ "forwards", .forwards }, .{ "backwards", .backwards }, .{ "both", .both } })) |f| a.fill = f else if (is(x, "paused") or is(x, "running")) a.paused = is(x, "paused") else return is(x, "none");
    return true;
}
/// transition-duration and the like, on the lists that the names made.
fn timed(comptime T: type, old: []const T, s: []const u8, c: *Ctx, p: Prop) error{OutOfMemory}!?[]const T {
    var n: usize = 0;
    var it = commas(s);
    while (it.next() != null) n += 1;
    const names = p == .@"transition-property" or p == .@"animation-name";
    const total = if (names) n else @max(old.len, 1);
    const l = try c.a.alloc(T, total);
    it = commas(s);
    for (l, 0..) |*t, i| {
        t.* = if (old.len > 0) old[i % old.len] else .{};
        const x = it.next() orelse blk: {
            it = commas(s);
            break :blk it.next() orelse return null;
        };
        switch (p) {
            .@"transition-duration", .@"animation-duration" => t.dur = time(x) orelse return null,
            .@"transition-delay", .@"animation-delay" => t.delay = time(x) orelse return null,
            .@"transition-timing-function", .@"animation-timing-function" => t.ease = ease(x) orelse return null,
            else => if (T == Transition) {
                transProp(t, x);
            } else switch (p) {
                .@"animation-name" => t.name = if (is(x, "none")) "" else css.unquote(x),
                .@"animation-iteration-count" => t.count = if (is(x, "infinite")) std.math.inf(f32) else number(x) orelse return null,
                .@"animation-fill-mode" => if (is(x, "none")) {
                    t.fill = .none;
                } else if (!animWord(t, x)) return null,
                else => if (!animWord(t, x)) return null,
            },
        }
    }
    return l;
}
fn transforms(s: []const u8, c: *Ctx) error{OutOfMemory}!?[]const Move {
    if (is(s, "none")) return &.{};
    var tmp: [24]Move = undefined;
    var n: usize = 0;
    var w = words(s);
    while (w.next()) |x| {
        const f = call(x) orelse return null;
        var a: [16][]const u8 = undefined;
        var k: usize = 0;
        var it = commas(f.args);
        while (it.next()) |y| {
            if (k == a.len) return null;
            a[k] = y;
            k += 1;
        }
        if (n + 1 >= tmp.len) return null;
        const z = Len{};
        const m: Move = if (is(f.name, "translate") or is(f.name, "translate3d"))
            .{ .translate = .{ length(a[0], c) orelse return null, if (k > 1) length(a[1], c) orelse return null else z, if (k > 2) length(a[2], c) orelse return null else z } }
        else if (is(f.name, "translatex"))
            .{ .translate = .{ length(a[0], c) orelse return null, z, z } }
        else if (is(f.name, "translatey"))
            .{ .translate = .{ z, length(a[0], c) orelse return null, z } }
        else if (is(f.name, "translatez"))
            .{ .translate = .{ z, z, length(a[0], c) orelse return null } }
        else if (is(f.name, "perspective"))
            .{ .eye = if (is(a[0], "none")) 0 else pixels(a[0], c) orelse return null }
        else if (is(f.name, "scale") or is(f.name, "scale3d"))
            .{ .scale = .{ percent(a[0]) orelse return null, percent(if (k > 1) a[1] else a[0]) orelse return null, if (k > 2) percent(a[2]) orelse return null else 1 } }
        else if (is(f.name, "scalex"))
            .{ .scale = .{ percent(a[0]) orelse return null, 1, 1 } }
        else if (is(f.name, "scaley"))
            .{ .scale = .{ 1, percent(a[0]) orelse return null, 1 } }
        else if (is(f.name, "scalez"))
            .{ .scale = .{ 1, 1, percent(a[0]) orelse return null } }
        else if (is(f.name, "rotate") or is(f.name, "rotatez"))
            .{ .rotate = .{ 0, 0, 1, angle(a[0]) orelse return null } }
        else if (is(f.name, "rotatex"))
            .{ .rotate = .{ 1, 0, 0, angle(a[0]) orelse return null } }
        else if (is(f.name, "rotatey"))
            .{ .rotate = .{ 0, 1, 0, angle(a[0]) orelse return null } }
        else if (is(f.name, "rotate3d")) blk: {
            if (k != 4) return null;
            break :blk .{ .rotate = .{ number(a[0]) orelse return null, number(a[1]) orelse return null, number(a[2]) orelse return null, angle(a[3]) orelse return null } };
        } else if (is(f.name, "skew")) .{ .skew = .{ angle(a[0]) orelse return null, if (k > 1) angle(a[1]) orelse return null else 0 } } else if (is(f.name, "skewx")) .{ .skew = .{ angle(a[0]) orelse return null, 0 } } else if (is(f.name, "skewy")) .{ .skew = .{ 0, angle(a[0]) orelse return null } } else if (is(f.name, "matrix")) blk: {
            if (k != 6) return null;
            var q = (Space{}).m;
            for ([_]usize{ 0, 1, 4, 5, 12, 13 }, 0..) |to, i| q[to] = number(a[i]) orelse return null;
            break :blk .{ .matrix = q };
        } else if (is(f.name, "matrix3d")) blk: {
            if (k != 16) return null;
            var q: [16]f32 = undefined;
            for (&q, 0..) |*to, i| to.* = number(a[i]) orelse return null;
            break :blk .{ .matrix = q };
        } else return null;
        tmp[n] = m;
        n += 1;
    }
    const l = try c.a.alloc(Move, n);
    @memcpy(l, tmp[0..n]);
    return l;
}
pub fn filters(s: []const u8, c: *Ctx) error{OutOfMemory}!?[]const Filter {
    if (is(s, "none")) return &.{};
    var tmp: [12]Filter = undefined;
    var n: usize = 0;
    var w = words(s);
    while (w.next()) |x| {
        const f = call(x) orelse return null;
        if (n == tmp.len) return null;
        const K = @TypeOf(tmp[0].kind);
        const k = word(K, f.name, .{ .{ "blur", .blur }, .{ "brightness", .brightness }, .{ "contrast", .contrast }, .{ "grayscale", .grayscale }, .{ "hue-rotate", .hue }, .{ "invert", .invert }, .{ "opacity", .opacity }, .{ "saturate", .saturate }, .{ "sepia", .sepia }, .{ "drop-shadow", .shadow } }) orelse return null;
        tmp[n] = .{ .kind = k };
        switch (k) {
            .blur => tmp[n].x = if (f.args.len == 0) 0 else @min(300, pixels(f.args, c) orelse return null),
            .hue => tmp[n].x = if (f.args.len == 0) 0 else angle(f.args) orelse return null,
            .shadow => tmp[n].shadow = shadow(f.args, c) orelse return null,
            else => tmp[n].x = if (f.args.len == 0) 1 else percent(f.args) orelse return null,
        }
        n += 1;
    }
    const l = try c.a.alloc(Filter, n);
    @memcpy(l, tmp[0..n]);
    return l;
}
fn trackSize(s: []const u8, c: *Ctx) ?TrackSize {
    if (std.ascii.endsWithIgnoreCase(s, "fr")) return .{ .fr = number(s[0 .. s.len - 2]) orelse return null };
    if (call(s)) |f| if (is(f.name, "fit-content")) return .{ .fit = length(f.args, c) orelse return null };
    return .{ .len = size(s, c) orelse return null };
}
fn track(s: []const u8, c: *Ctx) ?Track {
    if (call(s)) |f| if (is(f.name, "minmax")) {
        var it = commas(f.args);
        const a = trackSize(it.next() orelse return null, c) orelse return null;
        const b = trackSize(it.next() orelse return null, c) orelse return null;
        return .{ .min = a, .max = b };
    };
    const t = trackSize(s, c) orelse return null;
    return switch (t) {
        .fr => .{ .min = .{ .len = Len.auto }, .max = t },
        else => .{ .min = t, .max = t },
    };
}
const TrackList = struct {
    t: [128]Track = undefined,
    n: usize = 0,
    names: [64]Name = undefined,
    n_names: usize = 0,
    out: Tracks = .{},
    fn read(l: *TrackList, s: []const u8, c: *Ctx, again: bool) bool {
        var w = words(s);
        while (w.next()) |x| {
            if (x[0] == '[') {
                var it = std.mem.tokenizeAny(u8, x[1 .. x.len - 1], " \t\n");
                while (it.next()) |q| if (l.n_names < l.names.len) {
                    l.names[l.n_names] = .{ .line = @intCast(l.n), .name = q };
                    l.n_names += 1;
                };
                continue;
            }
            if (call(x)) |f| if (is(f.name, "repeat")) {
                if (again) return false; // (not in each other, says the standard)
                const e = findAny(f.args, 0, ",");
                if (e >= f.args.len) return false;
                const many = trim(f.args[0..e]);
                const what = trim(f.args[e + 1 ..]);
                if (is(many, "auto-fill") or is(many, "auto-fit")) {
                    const from = l.n;
                    if (!l.read(what, c, true)) return false;
                    l.out.auto_at = @intCast(from);
                    l.out.auto_n = @intCast(l.n - from);
                    l.out.auto_fit = is(many, "auto-fit");
                } else {
                    const k: usize = @intFromFloat(std.math.clamp(number(many) orelse return false, 1, 128));
                    for (0..k) |_| if (!l.read(what, c, true)) return false;
                }
                continue;
            };
            if (l.n == l.t.len) return true;
            l.t[l.n] = track(x, c) orelse return false;
            l.n += 1;
        }
        return true;
    }
};
fn tracks(s: []const u8, c: *Ctx) error{OutOfMemory}!?Tracks {
    if (is(s, "none")) return Tracks{};
    var l = TrackList{};
    if (!l.read(s, c, false)) return null;
    const t = try c.a.alloc(Track, l.n);
    @memcpy(t, l.t[0..l.n]);
    const m = try c.a.alloc(Name, l.n_names);
    @memcpy(m, l.names[0..l.n_names]);
    l.out.list = t;
    l.out.names = m;
    return l.out;
}
fn areas(s: []const u8, c: *Ctx) error{OutOfMemory}!?[]const []const u8 {
    if (is(s, "none")) return &.{};
    var tmp: [32][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < tmp.len) {
        if (s[i] == '"' or s[i] == '\'') {
            const e = css.stringEnd(s, i);
            tmp[n] = s[i + 1 .. e - 1];
            n += 1;
            i = e;
        } else i += 1;
    }
    if (n == 0) return null;
    const l = try c.a.alloc([]const u8, n);
    @memcpy(l, tmp[0..n]);
    return l;
}
fn gridLine(s: []const u8) ?GridLine {
    var r = GridLine{};
    if (is(s, "auto")) return r;
    var w = words(s);
    while (w.next()) |x| {
        if (is(x, "span")) r.span = true else if (number(x)) |n| r.n = @intFromFloat(std.math.clamp(n, -1000, 1000)) else r.name = x;
    }
    if (r.span and r.n == 0) r.n = 1;
    return r;
}
fn clipPath(s: []const u8, c: *Ctx) error{OutOfMemory}!?Clip {
    if (is(s, "none")) return .none;
    const f = call(s) orelse return null;
    if (is(f.name, "inset")) {
        const at = std.mem.indexOf(u8, f.args, "round");
        const d = four(Len, trim(f.args[0 .. at orelse f.args.len]), c, length) orelse return null;
        return .{ .inset = .{ .d = d, .r = if (at) |x| length(trim(f.args[x + 5 ..]), c) orelse .{} else .{} } };
    }
    if (is(f.name, "polygon")) {
        var tmp: [64][2]Len = undefined;
        var n: usize = 0;
        var it = commas(f.args);
        while (it.next()) |p| {
            if (is(p, "evenodd") or is(p, "nonzero")) continue;
            if (n == tmp.len) break;
            var w = words(p);
            tmp[n] = .{ length(w.next() orelse return null, c) orelse return null, length(w.next() orelse return null, c) orelse return null };
            n += 1;
        }
        const l = try c.a.alloc([2]Len, n);
        @memcpy(l, tmp[0..n]);
        return .{ .polygon = l };
    }
    const at = std.mem.indexOf(u8, f.args, "at ");
    const where = if (at) |x| position(trim(f.args[x + 3 ..]), c) orelse return null else [2]Len{ .{ .pct = 50 }, .{ .pct = 50 } };
    var w = words(trim(f.args[0 .. at orelse f.args.len]));
    if (is(f.name, "circle")) return .{ .circle = .{ .r = if (w.next()) |x| length(x, c) else null, .at = where } };
    if (is(f.name, "ellipse")) return .{ .ellipse = .{ .r = .{ length(w.next() orelse "50%", c) orelse .{ .pct = 50 }, length(w.next() orelse "50%", c) orelse .{ .pct = 50 } }, .at = where } };
    return null;
}
fn fontSize(s: []const u8, c: *Ctx) ?f32 {
    const p = c.parent.size;
    if (word(f32, s, .{ .{ "xx-small", 9 }, .{ "x-small", 10 }, .{ "small", 13 }, .{ "medium", 16 }, .{ "large", 18 }, .{ "x-large", 24 }, .{ "xx-large", 32 }, .{ "xxx-large", 48 } })) |x| return x * c.letters;
    c.unit = c.letters;
    defer c.unit = 1;
    if (is(s, "smaller")) return p / 1.2;
    if (is(s, "larger")) return p * 1.2;
    const l = length(s, c) orelse return null;
    const x = l.get(p) orelse return null;
    return if (x < 0) null else @min(x, 5000);
}
fn lineHeight(s: []const u8, c: *Ctx) ?Len {
    if (is(s, "normal")) return .{ .kind = .normal };
    c.unit = c.letters;
    defer c.unit = 1;
    const l = dim(s, c) orelse return null;
    if (l.kind == .number) return l;
    return .{ .px = l.or0(c.em) };
}
fn weight(s: []const u8, c: *Ctx) ?f32 {
    if (is(s, "normal")) return 400;
    if (is(s, "bold")) return 700;
    const p = c.parent.weight;
    if (is(s, "bolder")) return if (p < 350) 400 else if (p < 550) 700 else 900;
    if (is(s, "lighter")) return if (p < 550) 100 else if (p < 750) 400 else 700;
    const n = number(s) orelse return null;
    return if (n >= 1 and n <= 1000) n else null;
}
fn font(o: *Style, s: []const u8, c: *Ctx) bool {
    if (word(bool, s, .{ .{ "caption", true }, .{ "menu", true }, .{ "icon", true }, .{ "message-box", true }, .{ "small-caption", true }, .{ "status-bar", true } }) != null) {
        o.family = "system-ui";
        o.size = 13.333 * c.letters;
        return true;
    }
    var w = words(s);
    var ital = false;
    var wt: f32 = 400;
    var caps = false;
    while (w.next()) |x| {
        if (fontSize(x, c)) |z| {
            var lh = Len{ .kind = .normal };
            if (w.peek()) |y| if (std.mem.eql(u8, y, "/")) {
                _ = w.next();
                var c2 = c.*;
                c2.em = z;
                lh = lineHeight(w.next() orelse return false, &c2) orelse return false;
            };
            const fam = trim(s[w.i..]);
            if (fam.len == 0) return false;
            o.size = z;
            o.line_height = lh;
            o.family = fam;
            o.italic = ital;
            o.weight = wt;
            o.small_caps = caps;
            return true;
        }
        if (is(x, "normal")) continue;
        if (is(x, "italic") or is(x, "oblique")) ital = true else if (is(x, "small-caps")) caps = true else wt = weight(x, c) orelse continue;
    }
    return false;
}
fn paint(s: []const u8, c: *Ctx) ?Paint {
    if (is(s, "none") or is(s, "transparent")) return .none;
    if (call(s)) |f| if (is(f.name, "url")) return .{ .url = css.unquote(f.args) };
    return .{ .color = color(s, c) orelse return null };
}
pub fn displayOf(s: []const u8) ?Display {
    return word(Display, s, .{ .{ "none", .none }, .{ "contents", .contents }, .{ "block", .block }, .{ "inline", .inline_ }, .{ "inline-block", .inline_block }, .{ "flow-root", .flow_root }, .{ "flex", .flex }, .{ "inline-flex", .inline_flex }, .{ "grid", .grid }, .{ "inline-grid", .inline_grid }, .{ "table", .table }, .{ "inline-table", .inline_table }, .{ "table-row-group", .row_group }, .{ "table-header-group", .header_group }, .{ "table-footer-group", .footer_group }, .{ "table-row", .row }, .{ "table-cell", .cell }, .{ "table-column", .column }, .{ "table-column-group", .column_group }, .{ "table-caption", .caption }, .{ "list-item", .list_item }, .{ "-webkit-box", .block }, .{ "-webkit-flex", .flex }, .{ "-ms-flexbox", .flex }, .{ "-webkit-inline-box", .inline_block }, .{ "ruby", .inline_ } });
}

/// Puts a value into the style; false when it makes no sense there.
pub fn apply(o: *Style, p: Prop, v: []const u8, c: *Ctx) error{OutOfMemory}!bool {
    if (css.tooNested(v)) return false;
    // Words that every property knows
    const how = word(u8, v, .{ .{ "inherit", 1 }, .{ "initial", 2 }, .{ "unset", 3 }, .{ "revert", 3 }, .{ "revert-layer", 3 } }) orelse 0;
    if (how > 0) {
        if (p == .all) {
            if (how == 3 or how == 1) {
                const vars = o.vars;
                o.* = Style.child(c.parent);
                o.vars = vars;
            }
            return true;
        }
        wide(p, o, c.parent, how);
        return true;
    }
    switch (p) {
        .custom => return true,
        .display => o.display = displayOf(v) orelse return false,
        .position => o.position = word(Position, v, .{ .{ "static", .static }, .{ "relative", .relative }, .{ "absolute", .absolute }, .{ "fixed", .fixed }, .{ "sticky", .sticky }, .{ "-webkit-sticky", .sticky } }) orelse return false,
        .float, .clear => {
            const x = word(Side, v, .{ .{ "none", .none }, .{ "left", .left }, .{ "right", .right }, .{ "both", .both }, .{ "inline-start", .left }, .{ "inline-end", .right } }) orelse return false;
            if (p == .float) o.float = x else o.clear = x;
        },
        .@"box-sizing" => o.border_box = onOff(v, "border-box"),
        .width => o.width = size(v, c) orelse return false,
        .height => o.height = size(v, c) orelse return false,
        .@"min-width" => o.min_w = size(v, c) orelse return false,
        .@"min-height" => o.min_h = size(v, c) orelse return false,
        .@"max-width" => o.max_w = size(v, c) orelse return false,
        .@"max-height" => o.max_h = size(v, c) orelse return false,
        .top, .right, .bottom, .left => o.inset[side(p, .top)] = size(v, c) orelse return false,
        .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => o.margin[side(p, .@"margin-top")] = size(v, c) orelse return false,
        .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" => o.padding[side(p, .@"padding-top")] = length(v, c) orelse return false,
        .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width" => o.border_w[side(p, .@"border-top-width")] = lineWidth(v, c) orelse return false,
        .@"border-top-style", .@"border-right-style", .@"border-bottom-style", .@"border-left-style" => o.border_s[side(p, .@"border-top-style")] = lineStyle(v, c) orelse return false,
        .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color" => o.border_c[side(p, .@"border-top-color")] = maybeColor(v, c) orelse return false,
        .@"border-top-left-radius", .@"border-top-right-radius", .@"border-bottom-right-radius", .@"border-bottom-left-radius" => {
            var w = words(v);
            const a = length(w.next() orelse return false, c) orelse return false;
            o.radius[side(p, .@"border-top-left-radius")] = .{ a, if (w.next()) |x| length(x, c) orelse return false else a };
        },
        .margin => o.margin = four(Len, v, c, size) orelse return false,
        .padding => o.padding = four(Len, v, c, length) orelse return false,
        .inset => o.inset = four(Len, v, c, size) orelse return false,
        .@"border-width" => o.border_w = four(f32, v, c, lineWidth) orelse return false,
        .@"border-style" => o.border_s = four(Line, v, c, lineStyle) orelse return false,
        .@"border-color" => o.border_c = four(?Color, v, c, maybeColor) orelse return false,
        .@"margin-block", .@"margin-inline", .@"padding-block", .@"padding-inline", .@"inset-block", .@"inset-inline", .overflow, .gap, .@"place-items", .@"place-content", .@"place-self" => {
            const sub = props.infos[@intFromEnum(p)].sub;
            var w = words(v);
            const a = w.next() orelse return false;
            if (!try apply(o, sub[0], a, c)) return false;
            return apply(o, sub[1], w.next() orelse a, c);
        },
        .@"border-radius" => {
            const at = std.mem.indexOfScalar(u8, v, '/');
            const x = four(Len, trim(v[0 .. at orelse v.len]), c, length) orelse return false;
            const y = if (at) |i| four(Len, trim(v[i + 1 ..]), c, length) orelse return false else x;
            for (&o.radius, x, y) |*r, a, b| r.* = .{ a, b };
        },
        .border, .@"border-top", .@"border-right", .@"border-bottom", .@"border-left", .@"border-block", .@"border-inline", .outline, .@"column-rule" => {
            var wd: f32 = 3;
            var st = Line.none;
            var col: ?Color = null;
            var w = words(v);
            while (w.next()) |x| {
                if (lineWidth(x, c)) |q| wd = q else if (lineStyle(x, c)) |q| st = q else if (is(x, "auto")) st = .solid else col = maybeColor(x, c) orelse return false;
            }
            if (p == .outline) {
                o.outline_w = wd;
                o.outline_s = st;
                o.outline_c = col;
                return true;
            }
            if (p == .@"column-rule") {
                o.column_rule_w = wd;
                o.column_rule_s = st;
                o.column_rule_c = col;
                return true;
            }
            for (0..4) |i| {
                const on = switch (p) {
                    .border => true,
                    .@"border-block" => i % 2 == 0,
                    .@"border-inline" => i % 2 == 1,
                    else => i == side(p, .@"border-top"),
                };
                if (!on) continue;
                o.border_w[i] = wd;
                o.border_s[i] = st;
                o.border_c[i] = col;
            }
        },
        .@"border-image", .container, .all => {},
        .@"outline-width" => o.outline_w = lineWidth(v, c) orelse return false,
        .@"outline-style" => o.outline_s = if (is(v, "auto")) .solid else lineStyle(v, c) orelse return false,
        .@"outline-color" => o.outline_c = maybeColor(v, c) orelse return false,
        .@"outline-offset" => o.outline_offset = pixels(v, c) orelse return false,
        .background => return backgrounds(o, v, c),
        .@"background-color" => o.background = color(v, c) orelse return false,
        .@"background-image", .@"background-position", .@"background-size", .@"background-repeat", .@"background-clip", .@"background-origin", .@"background-attachment" => o.bg = try layered(o.bg, v, c, p) orelse return false,
        .mask, .@"mask-image" => {
            var w = words(v);
            const f = if (p == .mask) w.next() orelse return false else v;
            o.mask = if (is(v, "none")) &.{} else try layered(&.{}, f, c, .@"mask-image") orelse return false;
        },
        .opacity => o.opacity = std.math.clamp(percent(v) orelse return false, 0, 1),
        .@"overflow-x", .@"overflow-y" => {
            const x = word(Overflow, v, .{ .{ "visible", .visible }, .{ "hidden", .hidden }, .{ "clip", .clip }, .{ "scroll", .scroll }, .{ "auto", .auto }, .{ "overlay", .auto } }) orelse return false;
            if (p == .@"overflow-x") o.overflow_x = x else o.overflow_y = x;
        },
        .@"z-index" => o.z = if (is(v, "auto")) null else @intFromFloat(std.math.clamp(number(v) orelse return false, -2e9, 2e9)),
        .@"flex-direction" => o.flex_dir = word(@TypeOf(o.flex_dir), v, .{ .{ "row", .row }, .{ "row-reverse", .row_reverse }, .{ "column", .column }, .{ "column-reverse", .column_reverse } }) orelse return false,
        .@"flex-wrap" => o.flex_wrap = word(@TypeOf(o.flex_wrap), v, .{ .{ "nowrap", .no }, .{ "wrap", .wrap }, .{ "wrap-reverse", .reverse } }) orelse return false,
        .@"flex-flow" => {
            var w = words(v);
            while (w.next()) |x| if (!try apply(o, .@"flex-direction", x, c) and !try apply(o, .@"flex-wrap", x, c)) return false;
        },
        .@"flex-grow" => o.grow = number(v) orelse return false,
        .@"flex-shrink" => o.shrink = number(v) orelse return false,
        .@"flex-basis" => o.basis = size(v, c) orelse return false,
        .flex => {
            if (is(v, "none")) {
                o.grow = 0;
                o.shrink = 0;
                o.basis = Len.auto;
                return true;
            }
            if (is(v, "auto")) {
                o.grow = 1;
                o.shrink = 1;
                o.basis = Len.auto;
                return true;
            }
            var g: ?f32 = null;
            var k: ?f32 = null;
            var b: ?Len = null;
            var w = words(v);
            while (w.next()) |x| {
                if (number(x)) |n| {
                    if (g == null) g = n else if (k == null) k = n else b = .{};
                } else b = size(x, c) orelse return false;
            }
            o.grow = g orelse 1;
            o.shrink = k orelse 1;
            o.basis = b orelse .{ .pct = 0 };
        },
        .order => o.order = @intFromFloat(std.math.clamp(number(v) orelse return false, -1e6, 1e6)),
        .@"align-items" => o.align_items = place(v) orelse return false,
        .@"align-self" => o.align_self = place(v) orelse return false,
        .@"align-content" => o.align_content = place(v) orelse return false,
        .@"justify-content" => o.justify_content = place(v) orelse return false,
        .@"justify-items" => o.justify_items = place(v) orelse return false,
        .@"justify-self" => o.justify_self = place(v) orelse return false,
        .@"row-gap" => o.row_gap = size(v, c) orelse return false,
        .@"column-gap" => o.col_gap = size(v, c) orelse return false,
        .@"grid-template-columns" => o.grid_cols = try tracks(v, c) orelse return false,
        .@"grid-template-rows" => o.grid_rows = try tracks(v, c) orelse return false,
        .@"grid-template-areas" => o.grid_areas = try areas(v, c) orelse return false,
        .@"grid-auto-columns", .@"grid-auto-rows" => {
            const t = try tracks(v, c) orelse return false;
            if (p == .@"grid-auto-rows") o.auto_rows = t.list else o.auto_cols = t.list;
        },
        .@"grid-auto-flow" => o.grid_flow = .{ .column = std.mem.indexOf(u8, v, "column") != null, .dense = std.mem.indexOf(u8, v, "dense") != null },
        .@"grid-template", .grid => {
            if (is(v, "none")) {
                o.grid_cols = .{};
                o.grid_rows = .{};
                o.grid_areas = &.{};
                return true;
            }
            const at = findAny(v, 0, "/");
            const rows = trim(v[0..at]);
            if (std.mem.indexOfAny(u8, rows, "\"'") != null) {
                // Strings with a height behind each
                o.grid_areas = try areas(rows, c) orelse return false;
                const b = try c.a.alloc(u8, rows.len * 2 + 16);
                var n: usize = 0;
                var had = true;
                var w = words(rows);
                while (w.next()) |x| {
                    const s = x[0] == '"' or x[0] == '\'';
                    const put = if (!s) x else if (!had) "auto" else "";
                    had = !s;
                    if (n + put.len + 1 > b.len) return false;
                    @memcpy(b[n..][0..put.len], put);
                    b[n + put.len] = ' ';
                    n += put.len + 1;
                }
                if (!had and n + 4 <= b.len) {
                    @memcpy(b[n..][0..4], "auto");
                    n += 4;
                }
                o.grid_rows = try tracks(trim(b[0..n]), c) orelse return false;
            } else if (std.mem.indexOf(u8, rows, "auto-flow") == null) o.grid_rows = try tracks(rows, c) orelse return false;
            if (at < v.len) o.grid_cols = try tracks(trim(v[at + 1 ..]), c) orelse return false;
        },
        .@"grid-column-start" => o.grid_at[0] = gridLine(v) orelse return false,
        .@"grid-column-end" => o.grid_at[1] = gridLine(v) orelse return false,
        .@"grid-row-start" => o.grid_at[2] = gridLine(v) orelse return false,
        .@"grid-row-end" => o.grid_at[3] = gridLine(v) orelse return false,
        .@"grid-column", .@"grid-row" => {
            const i: usize = if (p == .@"grid-column") 0 else 2;
            const at = findAny(v, 0, "/");
            const a = gridLine(trim(v[0..at])) orelse return false;
            o.grid_at[i] = a;
            o.grid_at[i + 1] = if (at < v.len) gridLine(trim(v[at + 1 ..])) orelse return false else if (a.name.len > 0) a else .{};
        },
        .@"grid-area" => {
            var it = std.mem.splitScalar(u8, v, '/');
            const rs = gridLine(trim(it.next().?)) orelse return false;
            const cs = if (it.next()) |x| gridLine(trim(x)) orelse return false else if (rs.name.len > 0) rs else GridLine{};
            const re = if (it.next()) |x| gridLine(trim(x)) orelse return false else if (rs.name.len > 0) rs else GridLine{};
            const ce = if (it.next()) |x| gridLine(trim(x)) orelse return false else if (cs.name.len > 0) cs else GridLine{};
            o.grid_at = .{ cs, ce, rs, re };
        },
        .transform => o.transform = try transforms(v, c) orelse return false,
        .@"transform-box" => o.fill_box = is(v, "fill-box") or is(v, "stroke-box") or is(v, "content-box") or is(v, "border-box"),
        .@"transform-origin" => {
            // (a third value is depth)
            var w = words(v);
            _ = w.next();
            _ = w.next();
            o.origin = position(v[0..w.i], c) orelse return false;
            o.origin_z = if (w.next()) |z| pixels(z, c) orelse return false else 0;
        },
        .translate => {
            if (is(v, "none")) {
                o.translate = null;
                return true;
            }
            var w = words(v);
            o.translate = .{ length(w.next() orelse return false, c) orelse return false, if (w.next()) |y| length(y, c) orelse return false else .{} };
        },
        .rotate => o.rotate = if (is(v, "none")) 0 else angle(v) orelse return false,
        .scale => {
            if (is(v, "none")) {
                o.scale = .{ 1, 1 };
                return true;
            }
            var w = words(v);
            const x = percent(w.next() orelse return false) orelse return false;
            o.scale = .{ x, if (w.next()) |y| percent(y) orelse return false else x };
        },
        .perspective => o.perspective = if (is(v, "none")) 0 else pixels(v, c) orelse return false,
        .@"perspective-origin" => o.eye_at = position(v, c) orelse return false,
        .@"transform-style" => o.preserve_3d = is(v, "preserve-3d"),
        .@"backface-visibility" => o.back_hidden = is(v, "hidden"),
        .transition => o.transitions = try list(Transition, v, c, transition) orelse return false,
        .@"transition-property", .@"transition-duration", .@"transition-delay", .@"transition-timing-function" => o.transitions = try timed(Transition, o.transitions, v, c, p) orelse return false,
        .animation => o.animations = try list(Animation, v, c, animation) orelse return false,
        .@"animation-name", .@"animation-duration", .@"animation-delay", .@"animation-timing-function", .@"animation-iteration-count", .@"animation-direction", .@"animation-fill-mode", .@"animation-play-state" => o.animations = try timed(Animation, o.animations, v, c, p) orelse return false,
        .@"box-shadow" => o.shadows = try list(Shadow, v, c, shadow) orelse return false,
        .@"text-shadow" => o.text_shadows = try list(Shadow, v, c, shadow) orelse return false,
        .filter => o.filter = try filters(v, c) orelse return false,
        .@"backdrop-filter" => o.backdrop = try filters(v, c) orelse return false,
        .@"mix-blend-mode" => {
            o.tone = word(Tone, v, .{ .{ "hue", .hue }, .{ "saturation", .saturation }, .{ "color", .color }, .{ "luminosity", .luminosity } });
            o.blend = if (o.tone != null) .normal else blendOf(v) orelse return false;
        },
        .isolation => o.isolate = is(v, "isolate"),
        .@"clip-path" => o.clip_path = try clipPath(v, c) orelse return false,
        .clip => o.clip = !is(v, "auto"),
        .@"object-fit" => o.fit = word(@TypeOf(o.fit), v, .{ .{ "fill", .fill }, .{ "contain", .contain }, .{ "cover", .cover }, .{ "none", .none }, .{ "scale-down", .scale_down } }) orelse return false,
        .@"object-position" => o.fit_pos = position(v, c) orelse return false,
        .@"aspect-ratio" => {
            if (is(v, "auto")) {
                o.ratio = 0;
                return true;
            }
            var it = std.mem.splitScalar(u8, v, '/');
            const a = number(it.next().?) orelse return false;
            const b = if (it.next()) |x| number(x) orelse return false else 1;
            o.ratio = if (a > 0 and b > 0) a / b else 0;
        },
        .@"vertical-align" => {
            inline for (.{ .{ "baseline", .baseline }, .{ "sub", .sub }, .{ "super", .super }, .{ "top", .top }, .{ "text-top", .text_top }, .{ "middle", .middle }, .{ "bottom", .bottom }, .{ "text-bottom", .text_bottom } }) |q| if (is(v, q[0])) {
                o.valign = q[1];
                return true;
            };
            o.valign = .{ .len = length(v, c) orelse return false };
        },
        .@"text-overflow" => o.ellipsis = is(v, "ellipsis"),
        .@"line-clamp" => o.line_clamp = if (is(v, "none")) 0 else @intFromFloat(std.math.clamp(number(v) orelse return false, 0, 1000)),
        .@"text-decoration", .@"text-decoration-line" => {
            var d: @TypeOf(o.deco) = .{};
            if (p == .@"text-decoration") {
                o.deco_color = null;
                o.deco_style = .solid;
                o.deco_width = null;
            }
            var w = words(v);
            while (w.next()) |x| {
                if (is(x, "underline")) d.under = true else if (is(x, "overline")) d.over = true else if (is(x, "line-through")) d.through = true else if (is(x, "none") or is(x, "blink")) continue else if (p == .@"text-decoration-line") return false else if (decoStyle(x)) |q| o.deco_style = q else if (is(x, "from-font") or is(x, "auto")) continue else if (pixels(x, c)) |q| o.deco_width = q else o.deco_color = color(x, c) orelse return false;
            }
            o.deco = d;
        },
        .@"text-decoration-color" => o.deco_color = maybeColor(v, c) orelse return false,
        .@"text-decoration-style" => o.deco_style = decoStyle(v) orelse return false,
        .@"text-decoration-thickness" => o.deco_width = if (is(v, "auto") or is(v, "from-font")) null else (length(v, c) orelse return false).or0(c.em),
        .@"text-underline-offset" => o.deco_offset = if (is(v, "auto")) null else (length(v, c) orelse return false).or0(c.em),
        .@"table-layout" => o.table_fixed = is(v, "fixed"),
        .content => o.content = if (is(v, "none") or is(v, "normal")) null else v,
        .@"counter-reset" => o.counter_reset = if (is(v, "none")) "" else v,
        .@"counter-increment" => o.counter_inc = if (is(v, "none")) "" else v,
        .@"counter-set" => o.counter_set = if (is(v, "none")) "" else v,
        .resize => o.resize = word(@TypeOf(o.resize), v, .{ .{ "none", .none }, .{ "both", .both }, .{ "horizontal", .horizontal }, .{ "vertical", .vertical } }) orelse return false,
        .appearance => o.appearance = !is(v, "none"),
        .@"will-change" => o.will_change = std.mem.indexOf(u8, v, "transform") != null or std.mem.indexOf(u8, v, "opacity") != null,
        .contain => o.contain = std.mem.indexOf(u8, v, "layout") != null or std.mem.indexOf(u8, v, "paint") != null or is(v, "strict") or is(v, "content"),
        .@"unicode-bidi" => o.unicode_bidi = word(@TypeOf(o.unicode_bidi), v, .{ .{ "normal", .normal }, .{ "embed", .embed }, .{ "isolate", .isolate }, .{ "bidi-override", .override }, .{ "isolate-override", .isolate_override }, .{ "plaintext", .plaintext } }) orelse return false,
        .columns => {
            o.columns = 0;
            o.column_w = Len.auto;
            var w = words(v);
            while (w.next()) |x| if (number(x)) |n| {
                o.columns = @intFromFloat(std.math.clamp(n, 0, 100));
            } else {
                o.column_w = size(x, c) orelse return false;
            };
        },
        .@"column-count" => o.columns = if (is(v, "auto")) 0 else @intFromFloat(std.math.clamp(number(v) orelse return false, 0, 100)),
        .@"column-span" => o.spans = is(v, "all"),
        .@"break-inside", .@"page-break-inside" => o.whole = !is(v, "auto"),
        .@"column-width" => o.column_w = size(v, c) orelse return false,
        .@"column-rule-width" => o.column_rule_w = lineWidth(v, c) orelse return false,
        .@"column-rule-style" => o.column_rule_s = lineStyle(v, c) orelse return false,
        .@"column-rule-color" => o.column_rule_c = maybeColor(v, c) orelse return false,
        .@"scroll-behavior" => o.smooth = is(v, "smooth"),
        .@"scrollbar-width" => o.scrollbar_w = word(@TypeOf(o.scrollbar_w), v, .{ .{ "auto", .auto }, .{ "thin", .thin }, .{ "none", .none } }) orelse return false,
        .color => o.color = if (is(v, "currentcolor")) c.parent.color else color(v, c) orelse return false,
        .@"font-family" => o.family = v,
        .@"font-size" => o.size = fontSize(v, c) orelse return false,
        .@"font-weight" => o.weight = weight(v, c) orelse return false,
        .@"font-style" => o.italic = is(v, "italic") or std.ascii.startsWithIgnoreCase(v, "oblique"),
        .@"font-variant" => o.small_caps = std.mem.indexOf(u8, v, "small-caps") != null,
        .font => return font(o, v, c),
        .@"line-height" => o.line_height = lineHeight(v, c) orelse return false,
        .@"letter-spacing" => o.letter_space = if (is(v, "normal")) 0 else (length(v, c) orelse return false).or0(c.em),
        .@"word-spacing" => o.word_space = if (is(v, "normal")) 0 else (length(v, c) orelse return false).or0(c.em),
        .@"text-align", .@"text-align-last" => {
            const x = word(Align, v, .{ .{ "start", .start }, .{ "end", .end }, .{ "left", .left }, .{ "right", .right }, .{ "center", .center }, .{ "justify", .justify }, .{ "-webkit-center", .center }, .{ "auto", .auto } }) orelse return false;
            if (p == .@"text-align") o.@"align" = x else o.align_last = x;
        },
        .@"text-transform" => o.transform_text = word(@TypeOf(o.transform_text), v, .{ .{ "none", .none }, .{ "uppercase", .upper }, .{ "lowercase", .lower }, .{ "capitalize", .capital } }) orelse return false,
        .@"text-indent" => o.indent = length(v, c) orelse return false,
        .@"white-space" => o.white = word(White, v, .{ .{ "normal", .normal }, .{ "nowrap", .nowrap }, .{ "pre", .pre }, .{ "pre-wrap", .pre_wrap }, .{ "pre-line", .pre_line }, .{ "break-spaces", .break_spaces } }) orelse return false,
        .@"overflow-wrap" => o.break_word = word(@TypeOf(o.break_word), v, .{ .{ "normal", .no }, .{ "break-word", .yes }, .{ "anywhere", .any } }) orelse return false,
        .@"word-break" => {
            if (is(v, "break-word")) {
                o.break_word = .any;
                return true;
            }
            o.break_all = word(@TypeOf(o.break_all), v, .{ .{ "normal", .normal }, .{ "break-all", .all }, .{ "keep-all", .keep } }) orelse return false;
        },
        .@"text-wrap" => if (is(v, "nowrap")) {
            o.white = .nowrap;
        } else if (o.white == .nowrap) {
            o.white = .normal;
        },
        .@"tab-size" => o.tab = number(v) orelse return false,
        .@"list-style-type" => o.list = listType(v),
        .@"list-style-position" => o.list_inside = is(v, "inside"),
        .@"list-style" => {
            var w = words(v);
            while (w.next()) |x| if (is(x, "inside") or is(x, "outside")) {
                o.list_inside = is(x, "inside");
            } else {
                o.list = listType(x);
            };
        },
        .visibility => o.visible = is(v, "visible"),
        .cursor => {
            var it = commas(v);
            while (it.next()) |x| o.cursor = word(Cursor, x, .{ .{ "auto", .auto }, .{ "default", .default }, .{ "pointer", .pointer }, .{ "text", .text }, .{ "move", .move }, .{ "all-scroll", .move }, .{ "crosshair", .crosshair }, .{ "wait", .wait }, .{ "progress", .progress }, .{ "help", .help }, .{ "not-allowed", .not_allowed }, .{ "no-drop", .not_allowed }, .{ "grab", .grab }, .{ "grabbing", .grabbing }, .{ "none", .none }, .{ "ew-resize", .ew }, .{ "e-resize", .ew }, .{ "w-resize", .ew }, .{ "ns-resize", .ns }, .{ "n-resize", .ns }, .{ "s-resize", .ns }, .{ "nesw-resize", .nesw }, .{ "ne-resize", .nesw }, .{ "sw-resize", .nesw }, .{ "nwse-resize", .nwse }, .{ "nw-resize", .nwse }, .{ "se-resize", .nwse }, .{ "col-resize", .col }, .{ "row-resize", .row }, .{ "zoom-in", .zoom_in }, .{ "zoom-out", .zoom_out }, .{ "cell", .cell }, .{ "copy", .copy } }) orelse continue;
        },
        .direction => o.rtl = is(v, "rtl"),
        .@"pointer-events" => o.no_pointer = is(v, "none"),
        .@"user-select" => o.no_select = word(@TypeOf(o.no_select), v, .{ .{ "none", .none }, .{ "all", .all } }) orelse .auto,
        .@"border-collapse" => o.collapse = is(v, "collapse"),
        .@"border-spacing" => {
            var w = words(v);
            const x = pixels(w.next() orelse return false, c) orelse return false;
            o.spacing = .{ x, if (w.next()) |y| pixels(y, c) orelse return false else x };
        },
        .@"caption-side" => o.caption_bottom = is(v, "bottom"),
        .quotes => o.quotes = v,
        .@"accent-color" => o.accent = if (is(v, "auto")) null else color(v, c) orelse return false,
        .@"caret-color" => o.caret = if (is(v, "auto")) null else color(v, c) orelse return false,
        .@"color-scheme" => o.scheme = if (std.mem.indexOf(u8, v, "dark") == null) .light else if (std.mem.indexOf(u8, v, "light") == null or c.dark) .dark else .light,
        .@"text-fill-color" => o.fill_text = maybeColor(v, c) orelse return false,
        .@"text-stroke" => {
            var w = words(v);
            while (w.next()) |x| if (pixels(x, c)) |q| {
                o.text_stroke_w = q;
            } else {
                o.text_stroke_c = color(x, c) orelse return false;
            };
        },
        .@"text-stroke-width" => o.text_stroke_w = pixels(v, c) orelse return false,
        .@"text-stroke-color" => o.text_stroke_c = maybeColor(v, c) orelse return false,
        .@"image-rendering" => o.pixelated = is(v, "pixelated") or is(v, "crisp-edges"),
        .fill => o.fill = paint(v, c) orelse return false,
        .stroke => o.stroke = paint(v, c) orelse return false,
        .@"fill-opacity" => o.fill_opacity = percent(v) orelse return false,
        .@"stroke-opacity" => o.stroke_opacity = percent(v) orelse return false,
        .@"stop-opacity" => o.stop_opacity = percent(v) orelse return false,
        .@"stop-color" => o.stop_color = color(v, c) orelse return false,
        .@"fill-rule" => o.fill_even = is(v, "evenodd"),
        .@"stroke-width" => o.stroke_w = bare(v, c) orelse return false,
        .@"stroke-dashoffset" => o.dash_offset = bare(v, c) orelse return false,
        .@"stroke-dasharray" => {
            if (is(v, "none")) {
                o.dashes = &.{};
                return true;
            }
            var tmp: [16]Len = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (i < v.len and n < tmp.len) {
                while (i < v.len and (css.isSpace(v[i]) or v[i] == ',')) i += 1;
                const e = findAny(v, i, " ,\t\n");
                if (e == i) break;
                tmp[n] = bare(v[i..e], c) orelse return false;
                n += 1;
                i = e;
            }
            const l = try c.a.alloc(Len, n);
            @memcpy(l, tmp[0..n]);
            o.dashes = l;
        },
        .@"stroke-linecap" => o.cap = word(@TypeOf(o.cap), v, .{ .{ "butt", .butt }, .{ "round", .round }, .{ "square", .square } }) orelse return false,
        .@"stroke-linejoin" => o.join = word(@TypeOf(o.join), v, .{ .{ "miter", .miter }, .{ "round", .round }, .{ "bevel", .bevel } }) orelse return false,
        .@"stroke-miterlimit" => o.miter = number(v) orelse return false,
        .@"text-anchor" => o.anchor = word(@TypeOf(o.anchor), v, .{ .{ "start", .start }, .{ "middle", .middle }, .{ "end", .end } }) orelse return false,
        .@"dominant-baseline", .@"alignment-baseline" => o.baseline = word(@TypeOf(o.baseline), v, .{ .{ "auto", .auto }, .{ "middle", .middle }, .{ "hanging", .hanging }, .{ "central", .central }, .{ "text-before-edge", .top }, .{ "text-after-edge", .bottom }, .{ "alphabetic", .auto } }) orelse return false,
        else => {},
    }
    return true;
}
/// A length of SVG, where numbers need no unit.
fn bare(v: []const u8, c: *Ctx) ?Len {
    const l = dim(v, c) orelse return null;
    return .{ .px = l.px, .pct = l.pct, .calc = l.calc };
}
fn decoStyle(s: []const u8) ?@FieldType(Style, "deco_style") {
    return word(@FieldType(Style, "deco_style"), s, .{ .{ "solid", .solid }, .{ "double", .double }, .{ "dotted", .dotted }, .{ "dashed", .dashed }, .{ "wavy", .wavy } });
}
pub fn listType(v: []const u8) ListType {
    if (v.len > 0 and (v[0] == '"' or v[0] == '\'')) return .{ .kind = .string, .s = css.unquote(v) };
    return .{ .kind = word(ListKind, v, .{ .{ "none", .none }, .{ "disc", .disc }, .{ "circle", .circle }, .{ "square", .square }, .{ "disclosure-closed", .closed }, .{ "disclosure-open", .opened }, .{ "decimal", .decimal }, .{ "decimal-leading-zero", .decimal_zero }, .{ "lower-alpha", .lower_alpha }, .{ "lower-latin", .lower_alpha }, .{ "upper-alpha", .upper_alpha }, .{ "upper-latin", .upper_alpha }, .{ "lower-roman", .lower_roman }, .{ "upper-roman", .upper_roman }, .{ "lower-greek", .lower_greek }, .{ "hebrew", .hebrew } }) orelse .disc };
}
pub fn blendOf(v: []const u8) ?Blend {
    if (is(v, "plus-lighter") or is(v, "lighter")) return .plus;
    var b: [16]u8 = undefined;
    if (v.len > b.len) return null;
    for (v, b[0..v.len]) |x, *q| q.* = if (x == '-') '_' else std.ascii.toLower(x);
    return std.meta.stringToEnum(Blend, b[0..v.len]);
}
fn side(p: Prop, first: Prop) usize {
    return @intFromEnum(p) - @intFromEnum(first);
}
fn wide(p: Prop, o: *Style, parent: *const Style, how: u8) void {
    const n = props.infos[@intFromEnum(p)];
    for (n.sub) |x| wide(x, o, parent, how);
    if (n.f.len == 0) return;
    copy(p, o, if (how == 1 or (how == 3 and n.inherited)) parent else &initial);
}
