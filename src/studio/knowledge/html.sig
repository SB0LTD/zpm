//! The readable text of a web page: headings, paragraphs, lists, table rows
//! and code; no scripts, styles, forms' inner workings or comments. Nothing
//! is fetched or run. Faulty markup is normal and never an error.
const std = @import("std");
const document = @import("doc.sig");
const xml = @import("xml.sig");
const names = @import("html_entities.sig");

const Doc = document.Doc;

/// The character set a page names in its first bytes.
pub fn namedCharset(bytes: []const u8) ?[]const u8 {
    const head = bytes[0..@min(bytes.len, 2048)];
    var i: usize = 0;
    while (std.ascii.findIgnoreCasePos(head, i, "charset")) |at| {
        i = at + 7;
        var j = i;
        while (j < head.len and (head[j] == ' ' or head[j] == '=' or head[j] == '"' or head[j] == '\'')) j += 1;
        const start = j;
        while (j < head.len and (std.ascii.isAlphanumeric(head[j]) or head[j] == '-' or head[j] == '_')) j += 1;
        if (j > start) return head[start..j];
    }
    // <?xml encoding="...">
    if (std.mem.startsWith(u8, head, "<?xml")) {
        const end = std.mem.findScalar(u8, head, '>') orelse return null;
        return xml.attr(head[5..end], "encoding");
    }
    return null;
}

const Tag = enum {
    // Content that is no text.
    script,
    style,
    noscript,
    template,
    svg,
    head,
    iframe,
    object,
    title,
    textarea,
    select,
    // Blocks.
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    p,
    div,
    section,
    article,
    main,
    header,
    footer,
    nav,
    aside,
    ul,
    ol,
    dl,
    table,
    form,
    figure,
    figcaption,
    address,
    fieldset,
    details,
    summary,
    hr,
    body,
    li,
    dt,
    dd,
    tr,
    td,
    th,
    pre,
    blockquote,
    br,
    // Beside each other they show apart.
    a,
    button,
};

pub fn read(page: []const u8, doc: *Doc) document.Error!void {
    var i: usize = 0;
    var kind: document.Kind = .paragraph;
    var level: u8 = 0;
    var open = false;
    var quotes: usize = 0;
    var pre: usize = 0;
    var cells: usize = 0;
    var row = false;
    var head = false;
    var link_end: usize = 0;
    while (i < page.len) {
        if (page[i] != '<' or i + 1 >= page.len or !(std.ascii.isAlphabetic(page[i + 1]) or page[i + 1] == '/' or page[i + 1] == '!' or page[i + 1] == '?')) {
            const start = i;
            i = std.mem.findScalarPos(u8, page, i + 1, '<') orelse page.len;
            const text = page[start..i];
            if (head) continue;
            if (!open) {
                if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
                kind = if (pre > 0) .code else if (quotes > 0) .quote else .paragraph;
                level = 0;
                try doc.begin(kind);
                open = true;
            }
            try putText(text, pre > 0, doc);
            continue;
        }
        if (std.mem.startsWith(u8, page[i..], "<!--")) {
            i = if (std.mem.findPos(u8, page, i + 4, "-->")) |e| e + 3 else page.len;
            continue;
        }
        // The tag's end, brackets in quotes aside. A quote that never closes
        // ends with the tag instead of taking the rest of the page.
        const closing = page[i + 1] == '/';
        const name_at = i + 1 + @as(usize, @intFromBool(closing));
        var j = name_at;
        while (j < page.len and (std.ascii.isAlphanumeric(page[j]) or page[j] == '-' or page[j] == ':')) j += 1;
        const name = page[name_at..j];
        const plain_end = std.mem.findScalarPos(u8, page, j, '>') orelse page.len;
        var end = j;
        var quote: u8 = 0;
        const limit = @min(page.len, j + 64 * 1024);
        while (end < limit) : (end += 1) {
            const c = page[end];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') quote = c else if (c == '>') break;
        }
        if (end == limit) end = plain_end;
        i = @min(end + 1, page.len);
        var buf: [12]u8 = undefined;
        if (name.len == 0 or name.len > buf.len) continue;
        const tag = std.meta.stringToEnum(Tag, loweredInto(&buf, name)) orelse continue;
        const own_close = end > 0 and end <= page.len and page[end - 1] == '/';
        switch (tag) {
            .a, .button => if (closing) {
                link_end = i;
            } else if (open and name_at == link_end + 1) try doc.space(),
            .script, .style, .noscript, .template, .svg, .iframe, .object, .title, .textarea, .select => {
                if (closing or (own_close and tag == .svg)) continue;
                const inner_end, const stop = findClose(page, i, @tagName(tag));
                if (tag == .title and doc.title_len == 0) {
                    var t: [1024]u8 = undefined;
                    var n: usize = 0;
                    var it: Characters = .{ .s = page[i..@min(inner_end, i + 512)] };
                    while (it.next()) |p| {
                        var one: [4]u8 = undefined;
                        const b = p.bytes(&one);
                        if (b.len > t.len - n) break;
                        @memcpy(t[n..][0..b.len], b);
                        n += b.len;
                    }
                    doc.setTitle(t[0..n]);
                }
                i = stop;
            },
            .head => head = !closing,
            .br => {
                if (open and !closing) try doc.put(if (row or kind == .heading) " " else "\n");
            },
            .td, .th => {
                head = false;
                if (!row) {
                    if (open) try doc.end(kind, level);
                    open = false;
                } else if (!closing) {
                    if (cells > 0) try doc.cell();
                    cells += 1;
                }
            },
            .p, .div, .ul, .ol, .dl, .section, .li => {
                head = false;
                // Within a row everything stays in the row.
                if (row) {
                    try doc.space();
                    continue;
                }
                if (open and !(kind == .list_item and tag == .p)) {
                    try doc.end(kind, level);
                    open = false;
                } else if (open) try doc.space();
                if (tag == .li and !closing) {
                    kind = .list_item;
                    level = 0;
                    try doc.begin(kind);
                    open = true;
                }
            },
            else => {
                head = false;
                if (row and tag != .tr and tag != .table) {
                    try doc.space();
                    continue;
                }
                if (open) try doc.end(kind, level);
                open = false;
                row = false;
                switch (tag) {
                    .h1, .h2, .h3, .h4, .h5, .h6 => if (!closing) {
                        kind = .heading;
                        level = @intCast(@backingInt(tag) - @backingInt(Tag.h1) + 1);
                        try doc.begin(kind);
                        open = true;
                    },
                    .tr => if (!closing) {
                        kind = .table_row;
                        level = 0;
                        row = true;
                        cells = 0;
                        try doc.begin(kind);
                        open = true;
                    },
                    .pre => pre = if (closing) pre -| 1 else pre + 1,
                    .blockquote => quotes = if (closing) quotes -| 1 else quotes + 1,
                    else => {},
                }
            },
        }
    }
    if (open) try doc.end(kind, level);
}

/// Where "</name ...>" stands and ends; the end of the page when it never closes.
fn findClose(page: []const u8, from: usize, name: []const u8) [2]usize {
    var i = from;
    while (std.mem.findPos(u8, page, i, "</")) |at| {
        i = at + 2;
        if (page.len - i < name.len or !std.ascii.eqlIgnoreCase(page[i..][0..name.len], name)) continue;
        return .{ at, (std.mem.findScalarPos(u8, page, i, '>') orelse (page.len - 1)) + 1 };
    }
    return .{ page.len, page.len };
}

fn putText(text: []const u8, verbatim: bool, doc: *Doc) document.Error!void {
    var it: Characters = .{ .s = text };
    while (it.next()) |p| {
        var one: [4]u8 = undefined;
        const b = p.bytes(&one);
        if (verbatim) {
            // Line ends as one character.
            var parts = std.mem.splitScalar(u8, b, '\r');
            while (parts.next()) |x| try doc.put(x);
        } else if (p == .cp) {
            if (p.cp == 0xA0) try doc.space() else if (p.cp != 0xAD) try doc.put(b);
        } else try doc.putWords(b);
    }
}

const Characters = struct {
    s: []const u8,
    i: usize = 0,

    const Piece = union(enum) {
        text: []const u8,
        cp: u32,

        fn bytes(p: Piece, one: *[4]u8) []const u8 {
            return switch (p) {
                .text => |t| t,
                .cp => |cp| one[0 .. std.unicode.utf8Encode(@intCast(cp), one) catch 0],
            };
        }
    };

    fn next(c: *Characters) ?Piece {
        if (c.i >= c.s.len) return null;
        if (c.s[c.i] != '&') {
            const start = c.i;
            c.i = std.mem.findScalarPos(u8, c.s, c.i, '&') orelse c.s.len;
            return .{ .text = c.s[start..c.i] };
        }
        var j = c.i + 1;
        while (j < c.s.len and j - c.i < 12 and (std.ascii.isAlphanumeric(c.s[j]) or c.s[j] == '#')) j += 1;
        const name = c.s[c.i + 1 .. j];
        if (entity(name)) |cp| {
            c.i = if (j < c.s.len and c.s[j] == ';') j + 1 else j;
            return .{ .cp = cp };
        }
        c.i += 1;
        return .{ .cp = '&' };
    }
};

fn entity(name: []const u8) ?u32 {
    if (xml.Text.number(name)) |cp| {
        // Numbers of the Windows set are read as such, as browsers do.
        if (cp >= 0x80 and cp < 0xA0) return @import("charset_tables.sig").cp1252[cp - 0x80];
        return cp;
    }
    var low: usize = 0;
    var high: usize = names.entities.len;
    while (low < high) {
        const mid = (low + high) / 2;
        switch (std.mem.order(u8, names.entities[mid].name, name)) {
            .eq => return names.entities[mid].cp,
            .lt => low = mid + 1,
            .gt => high = mid,
        }
    }
    return null;
}

test "html: blocks, entities, hidden parts, faulty markup" {
    const testing = std.testing;
    const S = struct {
        var s: document.Storage(4096, 64, 1) = undefined;
    };
    var d = Doc.init(S.s.memory());
    try read(
        \\<!doctype html><html><head><title>A &amp; B</title><style>p{}</style></head><body>
        \\<h1>Top <b>one</b></h1><script>if (a<b) document.write("<p>no</p>")</script>
        \\<p>First&nbsp;&eacute; 1 < 2 &#8220;q&#x201d; &unknown; <!-- <p>hidden</p> --> text<br>next
        \\<ul><li>a<li><p>b</p></ul><table><tr><th>x<th>y</tr><tr><td><div>1</div><td>2</table>
        \\<blockquote>said</blockquote><pre>  let a;
        \\    b &lt; c</pre>end<a href="x>y">link</a><a>two</a>
    , &d);
    try testing.expectEqualStrings("A & B", d.title());
    try testing.expectEqualStrings("Top one\n\nFirst \u{e9} 1 < 2 \u{201c}q\u{201d} &unknown; text\nnext\n\na\nb\n\nx | y\n1 | 2\n\nsaid\n\n  let a;\n    b < c\n\nendlink two", d.text());
    try testing.expectEqual(document.Kind.heading, d.blocks()[0].kind);
    try testing.expectEqual(document.Kind.quote, d.blocks()[6].kind);
    try testing.expectEqual(document.Kind.code, d.blocks()[7].kind);
    d = Doc.init(S.s.memory());
    try read("<p title=\"never closed>a</p><script>x", &d);
    try testing.expectEqualStrings("a", d.text());
    try testing.expectEqualStrings("windows-1255", namedCharset("<meta http-equiv=x content='text/html; charset=windows-1255'>").?);
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
