//! Looking for words in what the page shows: in its lines, so that words
//! are found across elements, and nothing that is not shown.
const std = @import("std");
const js = @import("js");
const boxes = @import("boxes.sig");
const lines = @import("lines.sig");
const Page = @import("page.sig").Page;
const Box = boxes.Box;
const Oom = boxes.Oom;

/// `at` counts from 1; 0: nothing was found.
pub const Found = struct { at: u32 = 0, count: u32 = 0 };
pub const Step = enum(u8) { first, next, back };

/// Case makes no difference, and all kinds of space are one.
fn fold(cp: u32) u32 {
    if (cp < 128) return if (cp >= 'A' and cp <= 'Z') cp + 32 else if (cp < ' ') ' ' else cp;
    if (cp == 0xA0 or cp == 0x3000 or (cp >= 0x2000 and cp <= 0x200A)) return ' ';
    if (cp > 0x10FFFF) return cp;
    var b: [js.unicode.longest_case_mapping]u21 = undefined;
    const l = js.unicode.caseMapping(@intCast(cp), .lower, &b);
    return if (l.len == 1) l[0] else cp;
}
/// Stands in a word without being seen.
fn unseen(cp: u32) bool {
    return cp == 0xAD or (cp >= 0x200B and cp <= 0x200F) or cp == 0x2060 or cp == 0xFEFF;
}

const Hit = struct { b: *Box, q: *lines.Para, from: u32, to: u32 };
const Walk = struct {
    p: *Page,
    n: u32 = 0,
    /// The number of the hit that is wanted, and the hit.
    want: u32 = std.math.maxInt(u32),
    hit: ?Hit = null,
    /// The first one that is not above the window.
    first: ?u32 = null,
    /// Whether the paragraphs are told.
    mark: bool = false,

    fn go(w: *Walk, b: *Box) Oom!void {
        if (b.lined) if (b.para) |q| try w.para(b, q);
        var k = b.first;
        while (k) |x| : (k = x.next) if (x.kind != .text and x.kind != .br) try w.go(x);
    }
    fn para(w: *Walk, b: *Box, q: *lines.Para) Oom!void {
        const words = w.p.seek[0..w.p.seek_n];
        var l: js.heap.List([2]u32) = .{};
        if (w.mark) {
            q.found = .{ 0, 0 };
            defer q.finds = l.slice();
            try w.hits(b, q, words, &l);
        } else try w.hits(b, q, words, null);
    }
    fn hits(w: *Walk, b: *Box, q: *lines.Para, words: []const u32, l: ?*js.heap.List([2]u32)) Oom!void {
        if (words.len == 0) return;
        var i: usize = 0;
        while (i < q.chars.len) {
            var k = i;
            var j: usize = 0;
            while (k < q.chars.len and j < words.len) : (k += 1) {
                const c = q.chars[k].cp;
                if (k > i and unseen(c)) continue;
                if (fold(c) != words[j]) break;
                j += 1;
            }
            if (j < words.len or !q.runs[q.chars[i].run].box.style.visible) {
                i += 1;
                continue;
            }
            const h = Hit{ .b = b, .q = q, .from = @intCast(i), .to = @intCast(k) };
            if (w.n == w.want) {
                w.hit = h;
                q.found = .{ h.from, h.to };
            }
            if (l) |x| _ = try x.add(&w.p.paint_mem, .{ h.from, h.to });
            if (w.first == null and !w.mark) if (placeOf(w.p, h)) |r| if (r.y >= 0) {
                w.first = w.n;
            };
            w.n += 1;
            i = k;
        }
    }
};
fn placeOf(p: *Page, h: Hit) ?boxes.Rect {
    const q = h.q;
    if (q.lines.len == 0) return null;
    const i = q.lineOf(h.from);
    const l = &q.lines[i];
    const a = q.caretX(i, h.from);
    const z = q.caretX(i, @min(h.to, l.to));
    return p.moved(h.b, .{ .x = h.b.ax + @min(a, z), .y = h.b.ay + l.y, .w = @abs(z - a), .h = l.h });
}

/// Finds words and brings one of them into the window. No words: the end of
/// the search.
pub fn find(p: *Page, words: []const u8, step: Step) Found {
    p.vm.enter();
    p.now = p.out.mono(p.out.ctx);
    p.doc.soil(.paint);
    var new: [200]u32 = undefined;
    var n: u32 = 0;
    var i: usize = 0;
    while (i < words.len and n < new.len) {
        const k = std.unicode.utf8ByteSequenceLength(words[i]) catch 1;
        const cp: u32 = if (i + k <= words.len) std.unicode.utf8Decode(words[i..][0..k]) catch '?' else '?';
        i += k;
        if (unseen(cp)) continue;
        new[n] = fold(cp);
        n += 1;
    }
    const same = std.mem.eql(u32, new[0..n], p.seek[0..p.seek_n]);
    p.seek = new;
    p.seek_n = n;
    if (n == 0) return .{};
    p.flush() catch |e| {
        p.fail(e);
        return .{};
    };
    var w = Walk{ .p = p };
    w.go(p.root orelse return .{}) catch return .{};
    if (w.n == 0) return .{};
    p.seek_at = if (!same or step == .first) w.first orelse 0 else switch (step) {
        .back => (@min(p.seek_at, w.n) + w.n - 1) % w.n,
        else => (p.seek_at + 1) % w.n,
    };
    var one = Walk{ .p = p, .want = p.seek_at, .first = 0 };
    one.go(p.root.?) catch {};
    if (one.hit) |h| if (placeOf(p, h)) |r0| {
        var r = r0;
        var b: ?*Box = h.b;
        while (b) |x| : (b = x.parent) if (x.node != null) break;
        // Something often lies over the edges of a page.
        const far = r.y < 60 or r.y + r.h > p.opt.h - 60;
        p.intoRect(if (b) |x| x.node else null, &r, .{ 3, if (far) 1 else 3 }, false);
    };
    return .{ .at = p.seek_at + 1, .count = w.n };
}
/// Tells the paragraphs what to mark, before they are painted.
pub fn mark(p: *Page) void {
    if (p.seek_n == 0 and !p.seek_shown) return;
    p.seek_shown = p.seek_n > 0;
    var w = Walk{ .p = p, .want = p.seek_at, .mark = true };
    w.go(p.root orelse return) catch {};
}
