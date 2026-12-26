//! What getComputedStyle says: a value of a Style as text.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const css = @import("css.sig");
const st = @import("style.sig");
const props = @import("props.sig");
const boxes = @import("boxes.sig");
const cascade = @import("cascade.sig");
const page = @import("page.sig");
const dom = @import("dom.sig");
const Page = page.Page;
const Paint = @import("paint.sig").Paint;
const Style = st.Style;
const Prop = props.Prop;

pub fn value(p: *Page, n: *dom.Node, pseudo: *js.String, name: []const u8) js.Error![]const u8 {
    try p.flush();
    var s: *const Style = cascade.Cascade.of(n) orelse (p.cas.alone(n) catch |e| return if (e == error.OutOfMemory) p.vm.outOfMemory() else @as(js.Error, @errorCast(e)));
    var box = boxes.of(n);
    if (pseudo.len > 0) {
        const c = pseudo.chars();
        const q = if (c.is("::before") or c.is(":before")) s.before else if (c.is("::after") or c.is(":after")) s.after else null;
        s = q orelse if (c.len() > 1 and c.at(0) == ':') &Style{} else s;
        box = null;
    }
    if (std.mem.startsWith(u8, name, "--")) return css.trim(cascade.Cascade.lookup(s.vars, name) orelse "");
    var o = Out{ .p = p, .s = s, .b = if (box) |b| (if (b.kind == .inline_) null else b) else null };
    o.prop(props.propOf(name) orelse return "");
    return o.done();
}
/// A longhand out of a shorthand as it is written.
pub fn part(p: *Page, r: css.Raw, want: Prop) ?[]const u8 {
    var s = Style{};
    var c = st.Ctx{ .a = &p.work };
    if (std.mem.indexOf(u8, r.value, "var(") != null) return "";
    if (!(st.apply(&s, props.propOf(r.name).?, r.value, &c) catch return null)) return null;
    var o = Out{ .p = p, .s = &s, .b = null };
    o.prop(want);
    return o.done();
}

const Out = struct {
    p: *Page,
    s: *const Style,
    b: ?*boxes.Box,
    buf: [2000]u8 = undefined,
    n: usize = 0,

    fn done(o: *Out) []const u8 {
        return o.p.work.dupe(o.buf[0..o.n]) catch "";
    }
    fn put(o: *Out, comptime f: []const u8, a: anytype) void {
        o.n += (std.fmt.bufPrint(o.buf[o.n..], f, a) catch return).len;
    }
    fn num(o: *Out, x: f32) void {
        var b: [32]u8 = undefined;
        const y: f64 = @round(@as(f64, x) * 10000) / 10000;
        o.put("{s}", .{js.strings.numberText(y, &b)});
    }
    fn px(o: *Out, x: f32) void {
        o.num(x);
        o.put("px", .{});
    }
    fn len(o: *Out, l: st.Len) void {
        switch (l.kind) {
            .px => {
                if (l.calc != null) return o.put("calc()", .{});
                if (l.pct == 0) return o.px(l.px);
                if (l.px == 0) {
                    o.num(l.pct);
                    return o.put("%", .{});
                }
                o.put("calc(", .{});
                o.num(l.pct);
                o.put("% {s} ", .{if (l.px < 0) "-" else "+"});
                o.px(@abs(l.px));
                o.put(")", .{});
            },
            .min => o.put("min-content", .{}),
            .max => o.put("max-content", .{}),
            .fit => o.put("fit-content", .{}),
            .number => o.px(l.px * o.s.size),
            else => o.put("{s}", .{@tagName(l.kind)}),
        }
    }
    fn color(o: *Out, c: st.Color) void {
        const b = [4]f32{ @round(@max(0, c[0]) * 255), @round(@max(0, c[1]) * 255), @round(@max(0, c[2]) * 255), @round(@max(0, c[3]) * 1000) };
        if (c[3] >= 1) return o.put("rgb({d}, {d}, {d})", .{ b[0], b[1], b[2] });
        o.put("rgba({d}, {d}, {d}, ", .{ b[0], b[1], b[2] });
        o.num(b[3] / 1000);
        o.put(")", .{});
    }
    fn word(o: *Out, t: []const u8) void {
        for (t) |c| if (o.n < o.buf.len) {
            o.buf[o.n] = if (c == '_') '-' else c;
            o.n += 1;
        };
    }
    fn prop(o: *Out, q: Prop) void {
        const s = o.s;
        switch (q) {
            .display => o.word(switch (s.display) {
                .inline_ => "inline",
                .row_group => "table-row-group",
                .header_group => "table-header-group",
                .footer_group => "table-footer-group",
                .row, .cell, .column, .column_group, .caption => blk: {
                    o.put("table-", .{});
                    break :blk @tagName(s.display);
                },
                else => @tagName(s.display),
            }),
            .@"box-sizing" => o.word(if (s.border_box) "border-box" else "content-box"),
            .width => if (o.b) |b| o.px(if (s.border_box) b.w else b.innerW()) else o.len(s.width),
            .height => if (o.b) |b| o.px(if (s.border_box) b.h else b.innerH()) else o.len(s.height),
            .@"margin-top", .@"margin-right", .@"margin-bottom", .@"margin-left" => |x| {
                const i = @intFromEnum(x) - @intFromEnum(Prop.@"margin-top");
                if (o.b) |b| o.px(b.m[i]) else o.len(s.margin[i]);
            },
            .@"padding-top", .@"padding-right", .@"padding-bottom", .@"padding-left" => |x| {
                const i = @intFromEnum(x) - @intFromEnum(Prop.@"padding-top");
                if (o.b) |b| o.px(b.p[i]) else o.len(s.padding[i]);
            },
            .top, .right, .bottom, .left => |x| {
                const i = @intFromEnum(x) - @intFromEnum(Prop.top);
                const b = o.b orelse return o.len(s.inset[i]);
                if (s.position == .static) return o.len(s.inset[i]);
                const u = b.up orelse b.parent orelse return o.len(s.inset[i]);
                if (s.position == .relative or s.position == .sticky) return o.px(s.inset[i].get(if (i & 1 == 0) u.innerH() else u.innerW()) orelse 0);
                // Where it came to stand in what holds it
                o.px(switch (i) {
                    0 => b.y - b.m[0] - u.b[0],
                    3 => b.x - b.m[3] - u.b[3],
                    1 => u.w - u.b[1] - b.x - b.w - b.m[1],
                    else => u.h - u.b[2] - b.y - b.h - b.m[2],
                });
            },
            .@"border-top-width", .@"border-right-width", .@"border-bottom-width", .@"border-left-width" => |x| o.px(s.edge(@intFromEnum(x) - @intFromEnum(Prop.@"border-top-width"))),
            .@"border-top-color", .@"border-right-color", .@"border-bottom-color", .@"border-left-color" => |x| o.color(s.edgeColor(@intFromEnum(x) - @intFromEnum(Prop.@"border-top-color"))),
            .@"outline-width" => o.px(if (s.outline_s == .none) 0 else s.outline_w),
            .@"flex-wrap" => o.word(switch (s.flex_wrap) {
                .no => "nowrap",
                .wrap => "wrap",
                .reverse => "wrap-reverse",
            }),
            .@"align-items", .@"align-self", .@"align-content", .@"justify-content", .@"justify-items", .@"justify-self" => |x| {
                const a = switch (x) {
                    .@"align-items" => s.align_items,
                    .@"align-self" => s.align_self,
                    .@"align-content" => s.align_content,
                    .@"justify-content" => s.justify_content,
                    .@"justify-items" => s.justify_items,
                    else => s.justify_self,
                };
                o.word(switch (a) {
                    .between => "space-between",
                    .around => "space-around",
                    .evenly => "space-evenly",
                    .last_baseline => "last baseline",
                    else => @tagName(a),
                });
            },
            .@"z-index" => if (s.z) |z| o.put("{d}", .{z}) else o.put("auto", .{}),
            .order => o.put("{d}", .{s.order}),
            .@"font-family" => o.put("{s}", .{s.family}),
            .@"font-style" => o.word(if (s.italic) "italic" else "normal"),
            .@"line-height" => if (s.lineOf()) |x| o.px(x) else o.word("normal"),
            .@"letter-spacing" => if (s.letter_space == 0) o.word("normal") else o.px(s.letter_space),
            .@"text-decoration-line" => {
                if (s.deco.under) o.put("underline ", .{});
                if (s.deco.over) o.put("overline ", .{});
                if (s.deco.through) o.put("line-through ", .{});
                if (o.n == 0) o.put("none", .{}) else o.n -= 1;
            },
            .@"text-decoration" => o.prop(.@"text-decoration-line"),
            .@"text-transform" => o.word(switch (s.transform_text) {
                .none => "none",
                .upper => "uppercase",
                .lower => "lowercase",
                .capital => "capitalize",
            }),
            .visibility => o.word(if (s.visible) "visible" else "hidden"),
            .direction => o.word(if (s.rtl) "rtl" else "ltr"),
            .@"pointer-events" => o.word(if (s.no_pointer) "none" else "auto"),
            .cursor => o.word(switch (s.cursor) {
                .ew, .ns, .nesw, .nwse, .col, .row => blk: {
                    o.word(@tagName(s.cursor));
                    break :blk "-resize";
                },
                else => @tagName(s.cursor),
            }),
            .transform => {
                if (s.transform.len == 0) return o.word("none");
                var one = s.*;
                one.origin = .{ .{}, .{} };
                one.translate = null;
                one.rotate = 0;
                one.scale = .{ 1, 1 };
                var b = boxes.Box{ .kind = .block, .style = &one };
                if (o.b) |x| {
                    b.w = x.w;
                    b.h = x.h;
                }
                const all = Paint.spaceOf(&b).m;
                const flat = all[2] == 0 and all[3] == 0 and all[6] == 0 and all[7] == 0 and all[8] == 0 and all[9] == 0 and all[10] == 1 and all[11] == 0 and all[14] == 0;
                const six = [_]f32{ all[0], all[1], all[4], all[5], all[12], all[13] };
                o.put("{s}(", .{if (flat) "matrix" else "matrix3d"});
                for (if (flat) @as([]const f32, &six) else &all, 0..) |x, i| {
                    if (i > 0) o.put(", ", .{});
                    o.num(x);
                }
                o.put(")", .{});
            },
            .@"transform-origin" => {
                o.px(s.origin[0].or0(if (o.b) |b| b.w else 0));
                o.put(" ", .{});
                o.px(s.origin[1].or0(if (o.b) |b| b.h else 0));
            },
            .@"background-image" => {
                if (s.bg.len == 0) return o.word("none");
                for (s.bg, 0..) |g, i| {
                    if (i > 0) o.put(", ", .{});
                    switch (g.image) {
                        .none => o.put("none", .{}),
                        .url => |u| o.put("url(\"{s}\")", .{u}),
                        .gradient => |x| {
                            o.put("{s}{s}-gradient(", .{ if (x.repeating) "repeating-" else "", @tagName(x.kind) });
                            if (x.kind == .linear and x.corner == null and x.angle != 180) {
                                o.num(x.angle);
                                o.put("deg, ", .{});
                            }
                            for (x.stops, 0..) |t, k| {
                                if (k > 0) o.put(", ", .{});
                                o.color(t.color);
                                if (t.at) |l| {
                                    o.put(" ", .{});
                                    o.len(l);
                                }
                            }
                            o.put(")", .{});
                        },
                    }
                }
            },
            .@"box-shadow", .@"text-shadow" => {
                const l = if (q == .@"box-shadow") s.shadows else s.text_shadows;
                if (l.len == 0) return o.word("none");
                for (l, 0..) |x, i| {
                    if (i > 0) o.put(", ", .{});
                    o.color(x.color);
                    for ([_]f32{ x.x, x.y, x.blur, x.spread }, 0..) |k, j| if (j < 3 or q == .@"box-shadow") {
                        o.put(" ", .{});
                        o.px(k);
                    };
                    if (x.inside) o.put(" inset", .{});
                }
            },
            .@"transition-duration", .@"transition-delay" => {
                if (s.transitions.len == 0) return o.word("0s");
                for (s.transitions, 0..) |t, i| {
                    if (i > 0) o.put(", ", .{});
                    o.num(if (q == .@"transition-delay") t.delay else t.dur);
                    o.put("s", .{});
                }
            },
            .@"animation-name" => o.put("{s}", .{if (s.animations.len > 0) s.animations[0].name else "none"}),
            .@"animation-duration" => {
                o.num(if (s.animations.len > 0) s.animations[0].dur else 0);
                o.put("s", .{});
            },
            .@"grid-template-columns", .@"grid-template-rows" => {
                const t = if (q == .@"grid-template-columns") s.grid_cols else s.grid_rows;
                if (t.list.len == 0) return o.word("none");
                for (t.list, 0..) |x, i| {
                    if (i > 0) o.put(" ", .{});
                    switch (x.max) {
                        .len, .fit => |l| o.len(l),
                        .fr => |f| {
                            o.num(f);
                            o.put("fr", .{});
                        },
                    }
                }
            },
            .@"vertical-align" => switch (s.valign) {
                .len => |l| o.len(l),
                inline else => |_, t| o.word(@tagName(t)),
            },
            .opacity, .@"flex-grow", .@"flex-shrink", .@"font-weight", .@"fill-opacity", .@"stroke-opacity", .@"stroke-miterlimit", .@"stop-opacity", .@"tab-size" => o.num(switch (q) {
                .opacity => s.opacity,
                .@"flex-grow" => s.grow,
                .@"flex-shrink" => s.shrink,
                .@"font-weight" => s.weight,
                .@"fill-opacity" => s.fill_opacity,
                .@"stroke-opacity" => s.stroke_opacity,
                .@"stroke-miterlimit" => s.miter,
                .@"stop-opacity" => s.stop_opacity,
                else => s.tab,
            }),
            .@"white-space" => o.word(@tagName(s.white)),
            .all, .custom => {},
            else => o.plain(q),
        }
    }
    fn plain(o: *Out, q: Prop) void {
        const info = props.infos[@intFromEnum(q)];
        if (info.sub.len > 0) {
            // A shorthand: its parts, those that are the same said once
            const from = o.n;
            o.prop(info.sub[0]);
            const first = o.n - from;
            var same = true;
            for (info.sub[1..]) |x| {
                const at = o.n;
                o.put(" ", .{});
                const k = o.n;
                o.prop(x);
                if (o.n - k != first or !std.mem.eql(u8, o.buf[from..][0..first], o.buf[k..o.n])) same = false;
                _ = at;
            }
            if (same) o.n = from + first;
            return;
        }
        inline for (props.infos) |i| if (comptime i.sub.len == 0 and i.f.len > 0 and !std.mem.eql(u8, i.f, "ignored")) if (i.p == q) {
            const f = &@field(o.s, i.f);
            return o.any(if (i.i) |k| f[k] else f.*);
        };
    }
    fn any(o: *Out, x: anytype) void {
        const T = @TypeOf(x);
        if (T == st.Len) return o.len(x);
        if (T == st.Color) return o.color(x);
        if (T == ?st.Color) return o.color(x orelse o.s.color);
        if (T == st.Paint) return switch (x) {
            .none => o.word("none"),
            .color => |c| o.color(c),
            .url => |u| o.put("url(\"{s}\")", .{u}),
        };
        if (T == [2]st.Len) {
            o.len(x[0]);
            if (!st.equal(x[0], x[1])) {
                o.put(" ", .{});
                o.len(x[1]);
            }
            return;
        }
        switch (@typeInfo(T)) {
            .float => o.px(x),
            .int => o.put("{d}", .{x}),
            .@"enum" => o.word(@tagName(x)),
            .bool => o.word(if (x) "auto" else "none"),
            .optional => if (x) |y| o.any(y) else o.word("auto"),
            .pointer => |i| if (i.child == u8) o.put("{s}", .{x}) else o.word(if (x.len == 0) "none" else "auto"),
            else => o.word("auto"),
        }
    }
};
