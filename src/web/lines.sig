//! Text and what stands in a line with it: from the children of a box to
//! lines, and from lines to places.
const std = @import("std");
const js = @import("js");
const bidi = @import("kit_bidi");
const uni = @import("kit_unicode");
const st = @import("style.sig");
const boxes = @import("boxes.sig");
const text = @import("text.sig");
const layout = @import("layout.sig");
const Box = boxes.Box;
const Style = st.Style;
const Char = text.Char;
const List = js.heap.List;
const Oom = boxes.Oom;

/// The root of the lines and every inline box in them.
pub const Frame = struct {
    box: *Box,
    style: *const Style,
    up: u32,
    /// Of the font: above and below the baseline; the same with the line's
    /// own height.
    fa: f32 = 0,
    fd: f32 = 0,
    asc: f32 = 0,
    desc: f32 = 0,
    x_height: f32 = 0,
    raise: f32 = 0,
    snap: enum { no, top, bottom } = .no,
    // (while a line is put together)
    lo: f32 = 0,
    hi: f32 = 0,
    line: u32 = 0,
    open: bool = false,
    close: bool = false,
};
pub const Run = struct {
    kind: enum { text, open, close, atom, br, float, hung },
    box: *Box,
    frame: u32,
    from: u32,
    to: u32 = 0,
};
pub const Line = struct {
    y: f32 = 0,
    h: f32 = 0,
    /// Of the baseline, from the top of the box.
    base: f32 = 0,
    x: f32 = 0,
    w: f32 = 0,
    from: u32 = 0,
    to: u32 = 0,
    frag: u32 = 0,
    n: u32 = 0,
    /// Added to every space.
    just: f32 = 0,
    hard: bool = false,
};
pub const Frag = struct { run: u32, line: u32, from: u32, to: u32, x: f32, w: f32, rtl: bool, dots: bool = false };
/// Part of an inline box on one line.
pub const Piece = struct { box: *Box, x: f32, y: f32, w: f32, h: f32, first: bool, last: bool, line: u32 };

pub const Para = struct {
    chars: []Char = &.{},
    runs: []Run = &.{},
    frames: []Frame = &.{},
    glyphs: []text.Glyph = &.{},
    lines: []Line = &.{},
    frags: []Frag = &.{},
    pieces: []Piece = &.{},
    rtl: bool = false,
    mixed: bool = false,
    dots: []text.Glyph = &.{},
    dots_w: f32 = 0,
    /// Marked characters, and the caret in a field.
    sel: [2]u32 = .{ 0, 0 },
    caret: ?u32 = null,
    /// What a search found in it, and the one it stands at.
    finds: [][2]u32 = &.{},
    found: [2]u32 = .{ 0, 0 },

    pub fn adv(p: *const Para, l: *const Line, k: usize) f32 {
        const c = p.chars[k];
        return if (l.just != 0 and c.cp == ' ') c.adv + l.just else c.adv;
    }
    /// The line at a height, the nearest one if there is none.
    pub fn lineAt(p: *const Para, y: f32) usize {
        for (p.lines, 0..) |l, i| if (y < l.y + l.h) return i;
        return p.lines.len -| 1;
    }
    pub fn lineOf(p: *const Para, at_: usize) usize {
        for (p.lines, 0..) |l, i| if (at_ < l.to or (at_ == l.to and (i + 1 == p.lines.len))) return i;
        return p.lines.len -| 1;
    }
    /// Where the caret before character `at` stands.
    pub fn caretX(p: *const Para, line: usize, at_: usize) f32 {
        const l = &p.lines[line];
        var best: ?f32 = null;
        for (p.frags[l.frag..][0..l.n]) |f| {
            if (f.dots or at_ < f.from or at_ > f.to) continue;
            // (at_ the seam of two pieces the one that begins here counts)
            if (at_ == f.to and best != null) continue;
            var x: f32 = 0;
            for (f.from..at_) |k| x += p.adv(l, k);
            best = if (f.rtl) f.x + f.w - x else f.x + x;
            if (at_ < f.to) return best.?;
        }
        return best orelse if (p.rtl) l.x + l.w else l.x;
    }
    /// The character boundary nearest to x on a line.
    pub fn at(p: *const Para, line: usize, x: f32) usize {
        const l = &p.lines[line];
        var end: usize = l.to;
        if (end > l.from and l.hard) end -= 1;
        var best: usize = if (p.rtl) end else l.from;
        var d: f32 = 1e9;
        for (p.frags[l.frag..][0..l.n]) |f| {
            if (f.dots or p.runs[f.run].kind != .text) continue;
            var pen = if (f.rtl) f.x + f.w else f.x;
            for (f.from..f.to + 1) |k| {
                if ((k == f.to or !p.chars[k].part) and @abs(pen - x) < d) {
                    d = @abs(pen - x);
                    best = k;
                }
                if (k < f.to) pen += if (f.rtl) -p.adv(l, k) else p.adv(l, k);
            }
        }
        return @min(best, end);
    }
};

/// Characters that take no part in where lines break.
fn mute(cp: u32) bool {
    return cp == 0x2060 or (cp >= 0x2066 and cp <= 0x2069) or (cp >= 0x202A and cp <= 0x202E);
}
fn rightward(cp: u32) bool {
    return (cp >= 0x590 and cp < 0x900) or (cp >= 0xFB1D and cp <= 0xFDFF) or (cp >= 0xFE70 and cp <= 0xFEFC) or (cp >= 0x10800 and cp < 0x11000) or (cp >= 0x1E800 and cp < 0x1F000) or (cp >= 0x2066 and cp <= 0x2069) or (cp >= 0x202A and cp <= 0x202E) or cp == 0x200F;
}

const Collect = struct {
    l: *layout.Layout,
    p: *Para,
    chars: List(Char) = .{},
    runs: List(Run) = .{},
    frames: List(Frame) = .{},
    space: bool = true,
    /// The last space, which goes when a line ends after it.
    word_start: bool = true,

    fn put(c: *Collect, cp: u32, src: usize) Oom!void {
        _ = try c.chars.add(c.l.a, .{ .cp = cp, .run = @intCast(c.runs.n - 1), .src = @intCast(src) });
    }
    fn run(c: *Collect, kind: @FieldType(Run, "kind"), b: *Box, frame: u32) Oom!void {
        if (c.runs.n > 0) c.runs.slice()[c.runs.n - 1].to = @intCast(c.chars.n);
        _ = try c.runs.add(c.l.a, .{ .kind = kind, .box = b, .frame = frame, .from = @intCast(c.chars.n) });
    }
    fn walk(c: *Collect, b: *Box, frame: u32) Oom!void {
        var k = b.first;
        while (k) |x| : (k = x.next) {
            if (x.out == .float) {
                try c.run(.float, x, frame);
                try c.put(0x2060, 0);
                continue;
            }
            if (x.out == .absolute) {
                try c.run(.hung, x, frame);
                try c.put(0x2060, 0);
                continue;
            }
            switch (x.kind) {
                .br => {
                    try c.run(.br, x, frame);
                    try c.put('\n', 0);
                    c.space = true;
                },
                .text => {
                    try c.run(.text, x, frame);
                    try c.words(x);
                },
                .inline_ => {
                    const f = try c.frames.add(c.l.a, .{ .box = x, .style = x.style, .up = frame });
                    c.l.measure(&c.frames.slice()[f], &c.frames.slice()[frame]);
                    const s = x.style;
                    const marks: ?[2]u32 = switch (s.unicode_bidi) {
                        .normal => null,
                        .embed => if (s.rtl) .{ 0x202B, 0x202C } else .{ 0x202A, 0x202C },
                        .isolate => if (s.rtl) .{ 0x2067, 0x2069 } else .{ 0x2066, 0x2069 },
                        .plaintext => .{ 0x2068, 0x2069 },
                        .override, .isolate_override => if (s.rtl) .{ 0x202E, 0x202C } else .{ 0x202D, 0x202C },
                    };
                    try c.run(.open, x, f);
                    try c.put(if (marks) |m| m[0] else 0x2060, 0);
                    try c.walk(x, f);
                    try c.run(.close, x, f);
                    try c.put(if (marks) |m| m[1] else 0x2060, 0);
                },
                else => {
                    try c.run(.atom, x, frame);
                    try c.put(0xFFFC, 0);
                    c.space = false;
                    c.word_start = true;
                },
            }
        }
    }
    fn words(c: *Collect, b: *Box) Oom!void {
        const s = b.style;
        const keep = s.keepsSpaces();
        const nl = s.keepsLines();
        const wide = b.node != null and b.str.len == 0;
        const src: js.value.Chars = if (wide) b.node.?.data.?.chars() else undefined;
        var i: usize = if (wide) b.part[0] else 0;
        var at: usize = i;
        const n = if (wide) @min(src.len(), b.part[1]) else b.str.len;
        while (i < n) {
            const from = at;
            var cp: u32 = undefined;
            if (wide) {
                const q = src.point(i);
                cp = q.cp;
                i += q.n;
                at = i;
            } else {
                cp = js.strings.decode(b.str, &i);
                at += if (cp > 0xFFFF) 2 else 1;
            }
            if (cp == '\r') {
                if (nl and i < n and (if (wide) src.at(i) else b.str[i]) == '\n') continue;
                cp = '\n';
            }
            if (cp == '\n' and nl) {
                // (a collapsible space before it is gone)
                c.space = !keep;
                c.word_start = true;
                try c.put('\n', from);
                continue;
            }
            if (cp == ' ' or cp == '\t' or cp == '\n' or cp == 0xC) {
                c.word_start = true;
                if (!keep) {
                    if (c.space) continue;
                    c.space = true;
                    cp = ' ';
                } else c.space = false;
                try c.put(cp, from);
                continue;
            }
            c.space = false;
            switch (s.transform_text) {
                .none => {},
                .lower => cp = lower(cp),
                .upper, .capital => if (s.transform_text == .upper or c.word_start) {
                    if (cp == 0xDF) {
                        try c.put('S', from);
                        cp = 'S';
                    } else cp = upper(cp);
                },
            }
            c.word_start = !(cp > 127 or std.ascii.isAlphanumeric(@intCast(cp)) or cp == '\'');
            if (cp < 0x20) continue;
            try c.put(cp, from);
        }
    }
};
fn upper(cp: u32) u32 {
    if (cp < 128) return std.ascii.toUpper(@intCast(cp));
    var m: [3]u21 = undefined;
    return js.unicode.caseMapping(@intCast(cp), .upper, &m)[0];
}
fn lower(cp: u32) u32 {
    if (cp < 128) return std.ascii.toLower(@intCast(cp));
    var m: [3]u21 = undefined;
    return js.unicode.caseMapping(@intCast(cp), .lower, &m)[0];
}

/// Everything about the text of a box that does not depend on its width.
pub fn prepare(l: *layout.Layout, b: *Box) Oom!*Para {
    if (b.para) |p| return p;
    const p = &(try l.a.alloc(Para, 1))[0];
    p.* = .{};
    var c = Collect{ .l = l, .p = p };
    _ = try c.frames.add(l.a, .{ .box = b, .style = b.style, .up = 0 });
    l.measure(&c.frames.slice()[0], null);
    try c.walk(b, 0);
    if (c.runs.n > 0) c.runs.slice()[c.runs.n - 1].to = @intCast(c.chars.n);
    p.chars = c.chars.slice();
    p.runs = c.runs.slice();
    p.frames = c.frames.slice();
    const s = b.style;
    p.rtl = s.rtl;
    var mixed = s.rtl or s.unicode_bidi == .plaintext;
    for (p.chars) |x| mixed = mixed or (x.cp >= 0x590 and rightward(x.cp));
    p.mixed = mixed;
    if (mixed) {
        // Each piece up to a forced break by itself
        const cps = try l.a.alloc(u32, bidi.MAX);
        var i: usize = 0;
        while (i < p.chars.len) {
            var n: usize = 0;
            while (i + n < p.chars.len and n < bidi.MAX) {
                cps[n] = p.chars[i + n].cp;
                n += 1;
                if (cps[n - 1] == '\n') break;
            }
            l.text.para.resolve(cps[0..n], if (s.unicode_bidi == .plaintext) .auto else if (s.rtl) .rtl else .ltr);
            if (i == 0) p.rtl = l.text.para.rtl();
            for (p.chars[i..][0..n], l.text.para.levels[0..n]) |*x, v| x.level = v;
            i += n;
        }
    }
    var out = text.Text.Out{ .a = l.a };
    for (p.runs) |*r| {
        const f = &p.frames[r.frame];
        switch (r.kind) {
            .text => {
                var i: usize = r.from;
                while (i < r.to) {
                    var e = i + 1;
                    while (e < r.to and p.chars[e].level == p.chars[i].level) e += 1;
                    try l.text.shape(p.chars[i..e], f.style, &out);
                    i = e;
                }
            },
            .open, .close => {
                const q = r.box;
                l.edgesOf(q, l.inline_w);
                const side: usize = if ((r.kind == .open) == f.style.rtl) 1 else 3;
                p.chars[r.from].adv = q.m[side] + q.b[side] + q.p[side];
            },
            else => {},
        }
    }
    p.glyphs = out.glyphs.slice();
    if (s.ellipsis or s.line_clamp > 0) {
        var one = [1]Char{.{ .cp = 0x2026 }};
        var o = text.Text.Out{ .a = l.a };
        try l.text.shape(&one, s, &o);
        p.dots = o.glyphs.slice();
        p.dots_w = one[0].adv;
    }
    b.para = p;
    return p;
}

fn styleAt(p: *const Para, k: usize) *const Style {
    return p.frames[p.runs[p.chars[k].run].frame].style;
}
fn mayBreak(p: *const Para, a: usize, b: usize) bool {
    const x = p.chars[a].cp;
    const y = p.chars[b].cp;
    const s = styleAt(p, b);
    if (!s.wraps()) {
        // Between two styles the one around both decides
        if (p.chars[a].run == p.chars[b].run) return false;
        if (!p.frames[0].style.wraps()) return false;
    }
    if (x == 0x200B or y == 0x200B) return x == 0x200B;
    if (x == 0xFFFC or y == 0xFFFC) return y != 0xA0 and x != 0xA0 and !(y != 0xFFFC and !uni.breakable('a', y) and !std.ascii.isAlphanumeric(if (y < 128) @intCast(y) else 'a') and y != '(');
    if (s.break_all == .all and x != ' ' and y != ' ') return true;
    return uni.breakable(x, y);
}
/// Smallest and largest width that the lines can have.
pub fn sizes(l: *layout.Layout, b: *Box) Oom![2]f32 {
    const p = try prepare(l, b);
    var min: f32 = 0;
    var max: f32 = 0;
    var word: f32 = 0;
    var line: f32 = b.style.indent.or0(0);
    var blank: f32 = 0;
    var floats: f32 = 0;
    var prev: ?usize = null;
    for (p.chars, 0..) |c, k| {
        const r = &p.runs[c.run];
        var w = c.adv;
        var w_min = w;
        switch (r.kind) {
            .atom, .float => {
                const z = try l.outer(r.box);
                w = z[1];
                w_min = z[0];
                if (r.kind == .float) {
                    min = @max(min, w_min);
                    floats += w;
                    continue;
                }
            },
            else => {},
        }
        if (c.cp == '\n') {
            max = @max(max, line - blank);
            min = @max(min, word - blank);
            line = 0;
            word = 0;
            blank = 0;
            prev = null;
            continue;
        }
        if (c.cp == '\t') w = l.text.digit(b.style) * b.style.tab;
        if (!mute(c.cp) and !c.part) {
            if (prev) |q| if (mayBreak(p, q, k) or (styleAt(p, k).break_word == .any and styleAt(p, k).wraps())) {
                min = @max(min, word - blank);
                word = 0;
            };
            prev = k;
        }
        const s = styleAt(p, k);
        if (c.cp == ' ' and !(s.keepsSpaces() and !s.wraps())) blank = w else if (!mute(c.cp)) blank = 0;
        word += w_min;
        line += w;
    }
    max = @max(max, line - blank);
    min = @max(min, word - blank);
    return .{ min, @max(min, max + floats) };
}

/// Lays the lines out in `width` from y on; returns where they end.
pub fn flow(l: *layout.Layout, b: *Box, width: f32, x0: f32, y0: f32, fl: ?*layout.Floats, ox: f32, oy: f32) Oom!f32 {
    const p = try prepare(l, b);
    const s = b.style;
    var lines = List(Line){};
    var frags = List(Frag){};
    var pieces = List(Piece){};
    const root = &p.frames[0];
    b.base = null;
    b.base_last = null;
    for (p.runs) |*r| if (r.kind == .atom) {
        const q = r.box;
        q.up = b;
        try l.box(q, .{ .w = width, .h = l.known(b), .shrink = true });
        p.chars[r.from].adv = q.w + q.m[1] + q.m[3];
    };
    var waiting: [16]*Box = undefined;
    var n_waiting: usize = 0;
    var y = y0;
    var i: usize = 0;
    var indent = s.indent.or0(width);
    const strut = root.asc + root.desc;
    while (i < p.chars.len) {
        for (waiting[0..n_waiting]) |q| try l.float(q, b, fl, width, x0, y, ox, oy);
        n_waiting = 0;
        var lo: f32 = 0;
        var hi: f32 = width;
        if (fl) |f| f.room(oy + y, @max(1, strut), ox + x0, &lo, &hi);
        const full = hi - lo >= width - 0.01;
        var w = indent;
        var blank: f32 = 0;
        var brk: ?usize = null;
        var prev: ?usize = null;
        var cand: usize = i;
        var k = i;
        var hard = false;
        var retry = false;
        while (k < p.chars.len) : (k += 1) {
            const c = &p.chars[k];
            const r = &p.runs[c.run];
            if (r.kind == .float) {
                const q = r.box;
                l.edgesOf(q, width);
                try l.box(q, .{ .w = width, .h = l.known(b), .shrink = true });
                const fw = q.w + q.m[1] + q.m[3];
                if (w - blank + fw <= hi - lo + 0.01 or (w == 0 and full)) {
                    try l.float(q, b, fl, width, x0, y, ox, oy);
                    if (fl) |f| f.room(oy + y, @max(1, strut), ox + x0, &lo, &hi);
                } else if (n_waiting < waiting.len) {
                    waiting[n_waiting] = q;
                    n_waiting += 1;
                }
                if (cand == k) cand = k + 1;
                continue;
            }
            if (c.cp == '\n') {
                hard = true;
                k += 1;
                break;
            }
            if (mute(c.cp)) {
                w += c.adv;
                if (r.kind != .open and cand == k) cand = k + 1;
                continue;
            }
            const cs = styleAt(p, k);
            if (c.cp == '\t') {
                const step = @max(1, l.text.digit(s) * cs.tab);
                c.adv = (@floor(w / step + 1.001)) * step - w;
            }
            if (!c.part) if (prev) |q| if (mayBreak(p, q, k)) {
                brk = cand;
            };
            const hangs = c.cp == ' ' and cs.wraps();
            if (!hangs and w + c.adv > hi - lo + 0.02 and !c.part) {
                if (brk) |e| {
                    k = e;
                    break;
                }
                if (!full and prev == null) {
                    retry = true;
                    break;
                }
                if (cs.wraps() and (cs.break_word != .no or cs.break_all == .all) and prev != null) break;
            }
            w += c.adv;
            blank = if (hangs) blank + c.adv else 0;
            prev = k;
            cand = k + 1;
        }
        if (retry) {
            y = fl.?.below(oy + y) - oy;
            continue;
        }
        var e = k;
        if (e == i) e = i + 1;
        try finish(l, b, p, &lines, &frags, &pieces, i, e, hard, e >= p.chars.len, .{ x0 + lo, hi - lo, y, indent });
        const ln = &lines.slice()[lines.n - 1];
        y = ln.y + ln.h;
        indent = 0;
        i = e;
        if (s.line_clamp > 0 and lines.n >= s.line_clamp) {
            if (i < p.chars.len) dots(p, &frags, ln, hi - lo, x0 + lo, true);
            break;
        }
    }
    for (waiting[0..n_waiting]) |q| try l.float(q, b, fl, width, x0, y, ox, oy);
    // A forced break at the end makes one more line where typing goes on.
    if ((p.chars.len == 0 and b.anon and b.parent != null and b.parent.?.kind == .field) or (p.chars.len > 0 and p.chars[p.chars.len - 1].cp == '\n' and p.runs[p.chars[p.chars.len - 1].run].kind == .text and s.keepsLines() and b.parent != null and b.parent.?.kind == .field)) {
        const n: u32 = @intCast(p.chars.len);
        _ = try lines.add(l.a, .{ .y = y, .h = strut, .base = y + root.asc, .x = x0 + if (p.rtl) width else 0, .from = n, .to = n, .frag = @intCast(frags.n) });
        y += strut;
    }
    p.lines = lines.slice();
    p.frags = frags.slice();
    p.pieces = pieces.slice();
    if (p.lines.len > 0) {
        b.base = p.lines[0].base;
        b.base_last = p.lines[p.lines.len - 1].base;
    }
    return y;
}

/// Cuts the end of a line and puts dots there.
fn dots(p: *Para, frags: *List(Frag), ln: *Line, room: f32, x0: f32, always: bool) void {
    if (!always and ln.w <= room + 0.5) return;
    const left = @max(0, room - p.dots_w);
    const list = frags.slice()[ln.frag..][0..ln.n];
    if (p.rtl) {
        // (cut at the left)
        const start = x0 + room - left;
        for (list) |*f| if (f.x < start) {
            while (f.from < f.to and f.x < start) {
                if (f.rtl) {
                    f.to -= 1;
                    f.x += p.chars[f.to].adv;
                    f.w -= p.chars[f.to].adv;
                } else {
                    f.x += p.chars[f.from].adv;
                    f.w -= p.chars[f.from].adv;
                    f.from += 1;
                }
            }
        };
        if (list.len > 0) {
            const last = &list[0];
            _ = last;
        }
        ln.w = @min(ln.w, left) + p.dots_w;
    } else {
        var end = x0;
        for (list) |*f| {
            while (f.from < f.to and f.x + f.w > x0 + left + 0.02) {
                if (f.rtl) {
                    f.w -= p.chars[f.from].adv;
                    f.from += 1;
                } else {
                    f.to -= 1;
                    f.w -= p.chars[f.to].adv;
                }
            }
            if (f.from < f.to) end = @max(end, f.x + f.w);
        }
        ln.w = end - x0 + p.dots_w;
    }
    ln.just = 0;
    // (the place for it was left by finish)
    const q = &frags.slice()[ln.frag + ln.n];
    q.* = .{ .run = p.chars[ln.from].run, .line = q.line, .from = ln.to, .to = ln.to, .x = if (p.rtl) x0 + room - ln.w else x0 + ln.w - p.dots_w, .w = p.dots_w, .rtl = false, .dots = true };
    ln.n += 1;
}

fn finish(l: *layout.Layout, b: *Box, p: *Para, lines: *List(Line), frags: *List(Frag), pieces: *List(Piece), from: usize, to: usize, hard: bool, last: bool, at: [4]f32) Oom!void {
    const s = b.style;
    const left, const room, const y, const indent = at;
    const no: u32 = @intCast(lines.n);
    // Spaces at the end have no width of their own.
    var end = to;
    while (end > from) {
        const c = p.chars[end - 1];
        if (c.cp == '\n' or mute(c.cp) or ((c.cp == ' ' and styleAt(p, end - 1).wraps()) or (c.cp == ' ' and !styleAt(p, end - 1).keepsSpaces()))) end -= 1 else break;
    }
    const first: u32 = @intCast(frags.n);
    // Runs of one direction
    if (!p.mixed) {
        var k = from;
        while (k < to) {
            const r = p.chars[k].run;
            const e = @min(to, p.runs[r].to);
            _ = try frags.add(l.a, .{ .run = r, .line = no, .from = @intCast(k), .to = @intCast(e), .x = 0, .w = 0, .rtl = false });
            k = e;
        }
    } else {
        const n = @min(to - from, 60000);
        const lv = try l.a.alloc(u8, n);
        const order = try l.a.alloc(u16, n);
        const base = @intFromBool(p.rtl);
        for (lv, p.chars[from..][0..n], from..) |*v, c, k| v.* = if (k >= end and !(mute(c.cp) and p.runs[c.run].kind != .text)) base else c.level;
        bidi.reorder(lv, order);
        var k: usize = 0;
        while (k < n) {
            const a = order[k];
            const r = p.chars[from + a].run;
            const rtl = lv[a] & 1 == 1;
            var e = k + 1;
            while (e < n and p.chars[from + order[e]].run == r and lv[order[e]] == lv[a] and (if (rtl) order[e] + 1 == order[e - 1] else order[e] == order[e - 1] + 1)) e += 1;
            const lo = @min(a, order[e - 1]);
            _ = try frags.add(l.a, .{ .run = r, .line = no, .from = @intCast(from + lo), .to = @intCast(from + lo + (e - k)), .x = 0, .w = 0, .rtl = rtl });
            k = e;
        }
    }
    var ln = Line{ .y = y, .from = @intCast(from), .to = @intCast(to), .frag = first, .n = @intCast(frags.n - first), .hard = hard };
    var w: f32 = indent;
    for (from..to) |k| if (k < end or mute(p.chars[k].cp)) {
        w += p.chars[k].adv;
    };
    ln.w = w - indent;
    // Along the line
    var how = s.@"align";
    if (how == .justify and (last or hard)) how = switch (s.align_last) {
        .auto => .start,
        else => |x| x,
    };
    var x = left;
    const free = room - w;
    switch (how) {
        .start => if (p.rtl) {
            x += free;
        },
        .end => if (!p.rtl) {
            x += free;
        },
        .right => x += if (p.rtl) free else @max(0, free),
        .center => x += if (p.rtl) (if (free > 0) free / 2 else free) else @max(0, free / 2),
        .left, .auto => {},
        .justify => {
            var n: f32 = 0;
            for (p.chars[from..end]) |c| n += @floatFromInt(@intFromBool(c.cp == ' '));
            if (n > 0 and free > 0) ln.just = free / n else if (p.rtl) x += free;
        },
    }
    if (!p.rtl) x += indent;
    ln.x = x;
    var pen = x;
    for (frags.slice()[first..]) |*f| {
        f.x = pen;
        for (f.from..f.to) |k| {
            const c = p.chars[k];
            if (k >= end and !mute(c.cp)) continue;
            f.w += p.adv(&ln, k);
        }
        // (what hangs over lies on the side where the text ends)
        pen += f.w;
    }
    if (ln.just != 0) ln.w = pen - x;
    // Heights
    var up: f32 = 0;
    var down: f32 = 0;
    var something = false;
    var tall: f32 = 0;
    for (frags.slice()[first..]) |f| {
        const r = &p.runs[f.run];
        switch (r.kind) {
            .text => something = something or f.from < end or styleAt(p, f.from).keepsSpaces(),
            .open, .close => something = something or p.chars[f.from].adv != 0,
            .atom, .br => something = true,
            .float, .hung => {},
        }
        var fr = r.frame;
        while (fr != 0) : (fr = p.frames[fr].up) {
            const q = &p.frames[fr];
            if (q.snap != .no) {
                tall = @max(tall, q.asc + q.desc);
                continue;
            }
            up = @max(up, q.raise + q.asc);
            down = @max(down, q.desc - q.raise);
        }
        if (r.kind == .atom) {
            const q = r.box;
            const h = q.h + q.m[0] + q.m[2];
            const v = atomRaise(p, r, q);
            switch (q.style.valign) {
                .top, .bottom => tall = @max(tall, h),
                else => {
                    up = @max(up, v.asc + v.raise);
                    down = @max(down, h - v.asc - v.raise);
                },
            }
        }
    }
    if (something) {
        const root = &p.frames[0];
        up = @max(up, root.asc);
        down = @max(down, root.desc);
        if (tall > up + down) down = tall - up;
    } else {
        up = 0;
        down = 0;
    }
    ln.h = up + down;
    ln.base = y + up;
    // Places of what stands in it
    for (frags.slice()[first..]) |f| {
        const r = &p.runs[f.run];
        if (r.kind == .atom) {
            const q = r.box;
            const h = q.h + q.m[0] + q.m[2];
            const v = atomRaise(p, r, q);
            q.x = f.x + q.m[3];
            q.y = q.m[0] + switch (q.style.valign) {
                .top => y,
                .bottom => y + ln.h - h,
                else => ln.base - v.asc - v.raise,
            };
        } else if (r.kind == .hung) {
            r.box.static = .{ f.x, y };
            r.box.static_up = b;
            // (a block would start a line of its own)
            if (r.box.node != null and r.box.style.display != .inline_ and something and wasBlock(r.box)) r.box.static = .{ left, y };
            try l.hang(r.box);
        }
        var fr = r.frame;
        while (fr != 0) : (fr = p.frames[fr].up) {
            const q = &p.frames[fr];
            if (q.line != no + 1) {
                q.line = no + 1;
                q.lo = 1e9;
                q.hi = -1e9;
                q.open = false;
                q.close = false;
            }
            var a = f.x;
            var z = f.x + f.w;
            if (fr == r.frame and (r.kind == .open or r.kind == .close)) {
                const margin = r.box.m;
                if ((r.kind == .open) == f.rtl) z -= margin[1] else a += margin[3];
                if (r.kind == .open) q.open = true else q.close = true;
            }
            q.lo = @min(q.lo, a);
            q.hi = @max(q.hi, z);
        }
    }
    if (p.frames.len > 1) for (p.frames[1..]) |*q| if (q.line == no + 1) {
        const c = q.box;
        c.up = b;
        const raise = switch (q.snap) {
            .no => q.raise,
            .top => ln.base - y - q.asc,
            .bottom => -(y + ln.h - ln.base - q.desc),
        };
        c.raise = raise;
        _ = try pieces.add(l.a, .{ .box = c, .x = q.lo, .y = ln.base - raise - q.fa - c.head(), .w = q.hi - q.lo, .h = q.fa + q.fd + c.edges(1), .first = q.open, .last = q.close, .line = no });
    };
    if (s.ellipsis or s.line_clamp > 0) {
        _ = try frags.add(l.a, .{ .run = 0, .line = no, .from = 0, .to = 0, .x = 0, .w = 0, .rtl = false });
        if (s.ellipsis and s.clips()) dots(p, frags, &ln, room, left, false);
    }
    _ = try lines.add(l.a, ln);
}
fn wasBlock(b: *const Box) bool {
    return switch (b.node.?.tag) {
        .span, .a, .i, .b, .em, .strong, .small, .label, .button, .img, .input => false,
        else => true,
    };
}
fn atomRaise(p: *const Para, r: *const Run, q: *const Box) struct { asc: f32, raise: f32 } {
    const f = &p.frames[r.frame];
    const h = q.h + q.m[0] + q.m[2];
    const own = q.kind != .replaced and !(q.style.clips() and q.kind == .block and !q.centered);
    const asc = if (own and q.base_last != null) q.m[0] + q.base_last.? else h;
    const raise = switch (q.style.valign) {
        .baseline, .top, .bottom => 0,
        .sub => -f.style.size / 5 - 1,
        .super => f.style.size / 3 + 1,
        .middle => f.x_height / 2 + h / 2 - asc,
        .text_top => f.fa - asc,
        .text_bottom => h - asc - f.fd,
        .len => |x| x.or0(q.style.lineOf() orelse (q.style.size * 1.2)),
    };
    return .{ .asc = asc, .raise = raise + f.raise };
}
