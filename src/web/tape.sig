//! The words of a sheet of paper while it is painted: which letters stand
//! where, and which of them may be put on top of the picture as real text.
const std = @import("std");
const js = @import("js");
const v = @import("vector");
const st = @import("style.sig");
const lines = @import("lines.sig");
const text = @import("text.sig");
const paint = @import("paint.sig");
const Paint = paint.Paint;
const Oom = error{OutOfMemory};

pub const Letter = struct {
    /// (x and y are its whole place)
    g: text.Glyph,
    /// What it reads as.
    n: u8 = 0,
    cps: [8]u32 = undefined,
    /// Of many colors: stays in the picture.
    pic: bool = false,
};
pub const Run = struct {
    /// Only its size, weight and slant.
    s: *const st.Style,
    m: v.Mat,
    c: st.Color,
    /// The pixels it may touch.
    box: v.IRect,
    from: u32,
    to: u32 = 0,
    /// Drawn as text; if not, the picture has it and it can only be marked.
    real: bool = false,
};

pub const Tape = struct {
    a: *js.heap.Arena,
    runs: js.heap.List(Run) = .{},
    letters: js.heap.List(Letter) = .{},
    /// Painting once more, now without what is real.
    leave: bool = false,
    n: usize = 0,
    /// No room: this sheet stays a picture.
    full: bool = false,

    pub fn clear(t: *Tape) void {
        const a = t.a;
        a.reset();
        t.* = .{ .a = a };
    }
    /// True: nothing is left to paint. The same words must come in the same
    /// order each time.
    pub fn take(t: *Tape, p: *Paint, q: *const lines.Para, ln: *const lines.Line, f: *const lines.Frag, s: *const st.Style, x0: f32, y: f32, c: st.Color, reg: paint.Region) bool {
        if (t.full or p.text.n_fonts == 0 or s.size < 0.1) return false;
        const box = v.Rect.xywh(x0, y - s.size, f.w, s.size * 1.25).transform(p.m);
        const mid = (box.y0 + box.y1) / 2;
        if (!(@abs(box.x0) + @abs(box.x1) + @abs(mid) < 1e6)) return false;
        // (a line between two sheets belongs to one of them)
        if (v.IRect.around(box).meet(reg.r).empty() or mid < @as(f32, @floatFromInt(reg.r.y0)) or mid >= @as(f32, @floatFromInt(reg.r.y1))) return false;
        if (t.leave) {
            if (t.n >= t.runs.n) return false;
            const r = &t.runs.items[t.n];
            t.n += 1;
            if (!r.real) return false;
            for (t.letters.items[r.from..r.to]) |l| if (l.pic) p.glyph(l.g, s, l.g.x, l.g.y, c, reg, null);
            return true;
        }
        const d = s.size * 0.4 * p.m.meanScale();
        t.record(p, q, ln, f, s, x0, y, c, .around(.{ .x0 = box.x0 - d, .y0 = box.y0 - d, .x1 = box.x1 + d, .y1 = box.y1 + d })) catch {
            t.full = true;
        };
        return false;
    }
    fn record(t: *Tape, p: *Paint, q: *const lines.Para, ln: *const lines.Line, f: *const lines.Frag, s: *const st.Style, x0: f32, y: f32, c: st.Color, box: v.IRect) Oom!void {
        var like: ?*const st.Style = if (t.runs.n > 0) t.runs.items[t.runs.n - 1].s else null;
        if (like) |o| if (o.size != s.size or o.weight != s.weight or o.italic != s.italic) {
            like = null;
        };
        if (like == null) {
            const o = &(try t.a.alloc(st.Style, 1))[0];
            o.* = .{ .size = s.size, .weight = s.weight, .italic = s.italic };
            like = o;
        }
        const from = t.letters.n;
        if (f.dots) {
            const dot = [1]u32{if (q.dots.len == 1) 0x2026 else '.'};
            for (q.dots) |g| try t.letter(p, g, x0, y, &dot);
        } else {
            var x = x0;
            for (0..f.to - f.from) |k| {
                const i = if (f.rtl) f.to - 1 - k else f.from + k;
                const ch = q.chars[i];
                if (ch.n > 0) {
                    // It also stands for the characters that joined it.
                    var cps: [8]u32 = undefined;
                    cps[0] = ch.cp;
                    var n: usize = 1;
                    while (n < cps.len and i + n < q.chars.len and q.chars[i + n].part and q.chars[i + n].n == 0) : (n += 1) cps[n] = q.chars[i + n].cp;
                    for (q.glyphs[ch.g..][0..ch.n], 0..) |g, z| try t.letter(p, g, x, y, if (z == 0) cps[0..n] else cps[0..0]);
                } else if (!ch.part and ch.adv > 0) {
                    const g = p.text.pick(s, ' ');
                    const blank = [1]u32{' '};
                    if (g.id != 0) try t.letter(p, g, x, y, &blank);
                }
                x += q.adv(ln, i);
            }
        }
        _ = try t.runs.add(t.a, .{ .s = like.?, .m = p.m, .c = .{ c[0], c[1], c[2], c[3] * p.fade }, .box = box, .from = from, .to = t.letters.n });
    }
    fn letter(t: *Tape, p: *Paint, g: text.Glyph, x: f32, y: f32, cps: []const u32) Oom!void {
        var l = Letter{ .g = .{ .face = g.face, .id = g.id, .x = x + g.x, .y = y + g.y }, .n = @intCast(cps.len), .pic = p.text.drawn(g) or p.text.layers(g.face, g.id) != null };
        @memcpy(l.cps[0..cps.len], cps);
        _ = try t.letters.add(t.a, l);
    }
    /// Paints what is real on top of everything.
    pub fn lay(t: *const Tape, p: *Paint, canvas: v.Canvas, area: v.IRect) void {
        const keep = .{ p.canvas, p.m };
        p.canvas = canvas;
        for (t.runs.slice()) |*r| if (r.real) {
            p.m = r.m;
            for (t.letters.items[r.from..r.to]) |l| if (!l.pic) p.glyph(l.g, r.s, l.g.x, l.g.y, r.c, .{ .r = area }, null);
        };
        p.canvas, p.m = keep;
    }
    /// Text on top of the picture (`all`) must look like the page (`seen`):
    /// where something covers, cuts or changes it, it is not real. `bare` is
    /// the picture alone. Whether all were good.
    pub fn check(t: *Tape, seen: []const u8, bare: []const u8, all: []const u8, wide: usize, area: v.IRect) bool {
        var good = true;
        for (t.runs.slice()) |*r| if (r.real) {
            const b = r.box.meet(area);
            var bad: usize = 0;
            var y = b.y0;
            while (y < b.y1) : (y += 1) {
                var i = (@as(usize, @intCast(y)) * wide + @as(usize, @intCast(b.x0))) * 4;
                var x = b.x0;
                while (x < b.x1) : (x += 1) {
                    if (!std.mem.eql(u8, all[i..][0..4], bare[i..][0..4])) for (0..3) |k| {
                        if (@max(all[i + k], seen[i + k]) - @min(all[i + k], seen[i + k]) > 6) {
                            bad += 1;
                            break;
                        }
                    };
                    i += 4;
                }
            }
            if (bad > 0) {
                r.real = false;
                good = false;
            }
        };
        return good;
    }
};
