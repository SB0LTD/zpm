//! A parsed message as HTML, for "formatted" copies and exports. Everything
//! from the source is escaped, raw tags included, and unsafe addresses lose
//! their target, so the result never carries markup the author wrote.
const std = @import("std");
const md = @import("markdown.sig");

pub const Error = error{NoSpace};

pub fn write(doc: md.Doc, out: []u8) Error![]const u8 {
    return writeBlocks(doc, 0, @intCast(doc.blocks.len), out);
}

/// Blocks `from..to` in document order.
pub fn writeBlocks(doc: md.Doc, from: u32, to: u32, out: []u8) Error![]const u8 {
    var w: Writer = .{ .d = doc, .out = out };
    var stack: [md.MAX_DEPTH + 8]u32 = undefined;
    var n: usize = 0;
    var i = from;
    while (i < to) : (i += 1) {
        const b = doc.blocks[i];
        while (n > 0 and doc.blocks[stack[n - 1]].end <= i) : (n -= 1) try w.close(stack[n - 1]);
        try w.open(i);
        if (!b.kind.isLeaf()) {
            stack[n] = i;
            n += 1;
        }
    }
    while (n > 0) : (n -= 1) try w.close(stack[n - 1]);
    return out[0..w.n];
}

const Tag = enum(u4) { em, strong, a, del, u, mark, sup, sub, kbd, code };
const tag_names = [_][]const u8{ "em", "strong", "a", "del", "u", "mark", "sup", "sub", "kbd", "code" };

const Writer = struct {
    d: md.Doc,
    out: []u8,
    n: usize = 0,

    fn put(w: *Writer, s: []const u8) Error!void {
        if (s.len > w.out.len - w.n) return error.NoSpace;
        @memcpy(w.out[w.n..][0..s.len], s);
        w.n += s.len;
    }
    fn cr(w: *Writer) Error!void {
        if (w.n > 0 and w.out[w.n - 1] != '\n') try w.put("\n");
    }
    fn esc(w: *Writer, s: []const u8) Error!void {
        for (s, 0..) |c, i| try switch (c) {
            '&' => w.put("&amp;"),
            '<' => w.put("&lt;"),
            '>' => w.put("&gt;"),
            '"' => w.put("&quot;"),
            0 => w.put("\u{FFFD}"),
            else => w.put(s[i..][0..1]),
        };
    }
    fn number(w: *Writer, v: u32) Error!void {
        var b: [12]u8 = undefined;
        try w.put(std.fmt.bufPrint(&b, "{d}", .{v}) catch unreachable);
    }

    fn open(w: *Writer, i: u32) Error!void {
        const d = w.d;
        const b = d.blocks[i];
        switch (b.kind) {
            .quote => {
                try w.cr();
                try w.put("<blockquote>\n");
            },
            .list => {
                try w.cr();
                try w.put(if (b.ordered) "<ol" else "<ul");
                if (b.ordered and b.num != 1) {
                    try w.put(" start=\"");
                    try w.number(b.num);
                    try w.put("\"");
                }
                try w.put(">\n");
            },
            .item => {
                try w.put("<li>");
                if (b.task) try w.put(if (b.checked) "<input checked=\"\" disabled=\"\" type=\"checkbox\"> " else "<input disabled=\"\" type=\"checkbox\"> ");
            },
            .footnote => {
                try w.cr();
                try w.put("<section class=\"footnote\" id=\"fn-");
                try w.esc(d.info(b));
                try w.put("\">\n");
            },
            .table => {
                try w.cr();
                try w.put("<table>\n");
            },
            .row => {
                try w.cr();
                if (b.header) try w.put("<thead>\n") else if (i > 0 and d.blocks[b.parent + 1].end == i) try w.put("<tbody>\n");
                try w.put("<tr>\n");
            },
            .cell => {
                const head = d.blocks[b.parent].header;
                try w.put(if (head) "<th" else "<td");
                switch (b.alignment()) {
                    .none => {},
                    inline else => |a| try w.put(" align=\"" ++ @tagName(a) ++ "\""),
                }
                try w.put(">");
                try w.spans(b);
                try w.put(if (head) "</th>\n" else "</td>\n");
            },
            .paragraph => {
                if (b.span_count == 0) return;
                const tight = b.parent != md.NONE and d.blocks[b.parent].kind == .item and !d.blocks[d.blocks[b.parent].parent].loose;
                if (!tight) {
                    try w.cr();
                    try w.put("<p>");
                } else if (w.n > 0 and w.out[w.n - 1] == '>' and !std.mem.endsWith(u8, w.out[0..w.n], "<li>") and !std.mem.endsWith(u8, w.out[0..w.n], "\"> ")) try w.cr();
                try w.spans(b);
                if (!tight) try w.put("</p>\n");
            },
            .heading => {
                try w.cr();
                const h = [_]u8{'0' + b.level};
                try w.put("<h");
                try w.put(&h);
                try w.put(">");
                try w.spans(b);
                try w.put("</h");
                try w.put(&h);
                try w.put(">\n");
            },
            .code => {
                try w.cr();
                try w.put("<pre><code");
                if (d.language(b).len > 0) {
                    try w.put(" class=\"language-");
                    try w.esc(d.language(b));
                    try w.put("\"");
                }
                try w.put(">");
                try w.lines(b);
                try w.put("</code></pre>\n");
            },
            .math => {
                try w.cr();
                try w.put("<div class=\"math\">");
                try w.lines(b);
                try w.put("</div>\n");
            },
            .html => {
                try w.cr();
                try w.put("<pre>");
                try w.lines(b);
                try w.put("</pre>\n");
            },
            .rule => {
                try w.cr();
                try w.put("<hr />\n");
            },
        }
    }

    fn close(w: *Writer, i: u32) Error!void {
        const b = w.d.blocks[i];
        switch (b.kind) {
            .quote => {
                try w.cr();
                try w.put("</blockquote>\n");
            },
            .list => {
                try w.cr();
                try w.put(if (b.ordered) "</ol>\n" else "</ul>\n");
            },
            .item => try w.put("</li>\n"),
            .footnote => {
                try w.cr();
                try w.put("</section>\n");
            },
            .table => try w.put(if (w.d.blocks[i + 1].end < b.end) "</tbody>\n</table>\n" else "</table>\n"),
            .row => try w.put(if (b.header) "</tr>\n</thead>\n" else "</tr>\n"),
            else => {},
        }
    }

    fn lines(w: *Writer, b: md.Block) Error!void {
        for (w.d.blockLines(b)) |l| {
            try w.put("    "[0..l.pad]);
            try w.esc(w.d.source[l.start..l.end]);
            try w.put("\n");
        }
    }

    fn has(s: md.Span, tag: Tag) bool {
        return switch (tag) {
            .em => s.style.italic,
            .strong => s.style.bold,
            .a => s.link != md.NONE,
            .del => s.style.strike,
            .u => s.style.underline,
            .mark => s.style.mark,
            .sup => s.style.sup,
            .sub => s.style.sub,
            .kbd => s.style.kbd,
            .code => s.kind == .code or (s.kind == .soft_break and s.aux == 1),
        };
    }

    fn spans(w: *Writer, b: md.Block) Error!void {
        const list = w.d.blockSpans(b);
        var stack: [10]Tag = undefined;
        var n: usize = 0;
        var link: u32 = md.NONE;
        for (list, 0..) |s, i| {
            // Close what this span does not have, and whatever is inside it.
            var keep: usize = 0;
            while (keep < n and has(s, stack[keep]) and (stack[keep] != .a or link == s.link) and
                !(stack[keep] == .code and s.kind == .code and list[i - 1].kind == .code and list[i - 1].end + 1 < s.start)) keep += 1;
            while (n > keep) : (n -= 1) try w.endTag(stack[n - 1]);
            // Open what lasts longest first.
            while (true) {
                var best: ?Tag = null;
                var reach: usize = 0;
                for (std.enums.values(Tag)) |tag| {
                    if (!has(s, tag) or std.mem.findScalar(Tag, stack[0..n], tag) != null) continue;
                    var k = i + 1;
                    while (k < list.len and k < i + 32 and has(list[k], tag) and (tag != .a or list[k].link == s.link)) k += 1;
                    if (best == null or k > reach) {
                        best = tag;
                        reach = k;
                    }
                }
                const tag = best orelse break;
                if (tag == .a) {
                    link = s.link;
                    try w.startLink(link);
                } else {
                    try w.put("<");
                    try w.put(tag_names[@backingInt(tag)]);
                    try w.put(">");
                }
                stack[n] = tag;
                n += 1;
            }
            try w.span(s);
        }
        while (n > 0) : (n -= 1) try w.endTag(stack[n - 1]);
    }

    fn endTag(w: *Writer, tag: Tag) Error!void {
        try w.put("</");
        try w.put(tag_names[@backingInt(tag)]);
        try w.put(">");
    }

    fn address(w: *Writer, link: u32) Error!void {
        const l = w.d.links[link];
        var small: [2048]u8 = undefined;
        // Long addresses are resolved in the free part of the output.
        const buf = if (l.dest_end - l.dest_start < 500) &small else w.out[w.n + (w.out.len - w.n) / 2 ..];
        const u = w.d.url(link, buf) orelse return error.NoSpace;
        if (!md.safeUrl(u)) return;
        for (u) |c| {
            if (c == '&') try w.put("&amp;") else if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~:/?#@!$'()*+,;=%", c) != null) {
                try w.put(&.{c});
            } else {
                const hex = "0123456789ABCDEF";
                try w.put(&.{ '%', hex[c >> 4], hex[c & 15] });
            }
        }
    }

    fn titleOf(w: *Writer, link: u32) Error!void {
        const l = w.d.links[link];
        if (l.title_end <= l.title_start) return;
        var small: [2048]u8 = undefined;
        const t = w.d.linkTitle(link, &small) orelse return error.NoSpace;
        try w.put(" title=\"");
        try w.esc(t);
        try w.put("\"");
    }

    fn startLink(w: *Writer, link: u32) Error!void {
        try w.put("<a href=\"");
        try w.address(link);
        try w.put("\"");
        try w.titleOf(link);
        try w.put(">");
    }

    fn span(w: *Writer, s: md.Span) Error!void {
        var buf: [4]u8 = undefined;
        switch (s.kind) {
            .soft_break => try w.put(if (s.aux == 1) " " else "\n"),
            .hard_break => try w.put("<br />\n"),
            .math => {
                try w.put("<span class=\"math\">");
                try w.esc(w.d.source[s.start..s.end]);
                try w.put("</span>");
            },
            .math_display => {
                try w.put("<span class=\"math display\">");
                try w.esc(w.d.source[s.start..s.end]);
                try w.put("</span>");
            },
            .image => {
                try w.put("<img src=\"");
                try w.address(s.aux);
                try w.put("\" alt=\"");
                try w.esc(w.d.source[s.start..s.end]);
                try w.put("\"");
                try w.titleOf(s.aux);
                try w.put(" />");
            },
            .footnote_ref => {
                try w.put("<sup><a href=\"#fn-");
                try w.esc(w.d.source[s.start..s.end]);
                try w.put("\">");
                try w.esc(w.d.source[s.start..s.end]);
                try w.put("</a></sup>");
            },
            else => try w.esc(w.d.spanText(s, &buf)),
        }
    }
};
