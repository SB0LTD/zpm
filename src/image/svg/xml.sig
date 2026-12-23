//! svg/xml — a zero-copy XML reader for SVG documents.
//!
//! Elements become nodes (tag, parent, first child, next sibling, the
//! element's attributes and the raw text between its tags) in slices the
//! caller gives; names and values point into the source. Comments,
//! processing instructions, CDATA and the DOCTYPE (internal subset
//! included) are skipped as markup; text is only kept as each element's
//! inner range (what `<style>` needs). A `svg:` prefix on element names is
//! dropped. Entities are not expanded except where `decode` is asked.

const parse = @import("parse.sig");

pub const none: u32 = 0xffff_ffff;

pub const Tag = enum(u8) {
    unknown,
    svg,
    g,
    defs,
    path,
    rect,
    circle,
    ellipse,
    line,
    polyline,
    polygon,
    use,
    symbol,
    clipPath,
    mask,
    linearGradient,
    radialGradient,
    stop,
    pattern,
    image,
    style,
    text,
    switch_,
    a,
    marker,
    title,
    desc,
    metadata,
    filter,
};

fn tagOf(name: []const u8) Tag {
    const table = [_]struct { []const u8, Tag }{
        .{ "svg", .svg },           .{ "g", .g },                           .{ "defs", .defs },
        .{ "path", .path },         .{ "rect", .rect },                     .{ "circle", .circle },
        .{ "ellipse", .ellipse },   .{ "line", .line },                     .{ "polyline", .polyline },
        .{ "polygon", .polygon },   .{ "use", .use },                       .{ "symbol", .symbol },
        .{ "clipPath", .clipPath }, .{ "mask", .mask },                     .{ "linearGradient", .linearGradient },
        .{ "radialGradient", .radialGradient }, .{ "stop", .stop },         .{ "pattern", .pattern },
        .{ "image", .image },       .{ "style", .style },                   .{ "text", .text },
        .{ "switch", .switch_ },    .{ "a", .a },                           .{ "marker", .marker },
        .{ "title", .title },       .{ "desc", .desc },                     .{ "metadata", .metadata },
        .{ "filter", .filter },
    };
    for (table) |t| if (parse.eql(t[0], name)) return t[1];
    return .unknown;
}

pub const Attr = struct {
    name: []const u8,
    value: []const u8,
};

pub const Node = struct {
    tag: Tag,
    name: []const u8,
    parent: u32,
    first_child: u32 = none,
    last_child: u32 = none,
    next: u32 = none,
    attr0: u32,
    nattr: u32 = 0,
    /// The raw content between the start and end tags.
    inner0: u32 = 0,
    inner1: u32 = 0,
};

pub const Error = error{ Malformed, TooManyNodes, TooManyAttrs, TooDeep };

pub const Doc = struct {
    src: []const u8,
    nodes: []Node,
    attrs: []Attr,
    n_nodes: u32 = 0,
    n_attrs: u32 = 0,

    pub fn node(d: *const Doc, i: u32) *const Node {
        return &d.nodes[i];
    }

    pub fn attrsOf(d: *const Doc, i: u32) []const Attr {
        const n = &d.nodes[i];
        return d.attrs[n.attr0..][0..n.nattr];
    }

    pub fn attr(d: *const Doc, i: u32, name: []const u8) ?[]const u8 {
        for (d.attrsOf(i)) |a| if (parse.eql(a.name, name)) return a.value;
        return null;
    }

    /// href or xlink:href, as a same-document fragment id ("#x" → "x").
    pub fn hrefId(d: *const Doc, i: u32) ?[]const u8 {
        const h = d.attr(i, "href") orelse d.attr(i, "xlink:href") orelse return null;
        return fragment(h);
    }

    pub fn inner(d: *const Doc, i: u32) []const u8 {
        const n = &d.nodes[i];
        return d.src[n.inner0..n.inner1];
    }

    /// The element whose id is `id`.
    pub fn byId(d: *const Doc, id: []const u8) ?u32 {
        if (id.len == 0) return null;
        var i: u32 = 0;
        while (i < d.n_nodes) : (i += 1) {
            if (d.attr(i, "id")) |v| if (parse.eql(v, id)) return i;
        }
        return null;
    }

    /// The root element (the first one).
    pub fn root(d: *const Doc) ?u32 {
        return if (d.n_nodes > 0) 0 else null;
    }
};

/// "#id" → "id"; "url(#id)" handled by the caller.
pub fn fragment(h: []const u8) ?[]const u8 {
    const t = parse.trim(h);
    if (t.len > 1 and t[0] == '#') return t[1..];
    return null;
}

/// Upper bounds on what `parse` will need for `src`: one node per '<',
/// one attribute per '='.
pub fn counts(src: []const u8) struct { nodes: usize, attrs: usize } {
    var n: usize = 0;
    var a: usize = 0;
    for (src) |c| {
        if (c == '<') n += 1;
        if (c == '=') a += 1;
    }
    return .{ .nodes = n, .attrs = a };
}

const MAX_DEPTH = 256;

pub fn parseDoc(src: []const u8, nodes: []Node, attrs: []Attr) Error!Doc {
    var d = Doc{ .src = src, .nodes = nodes, .attrs = attrs };
    var stack: [MAX_DEPTH]u32 = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    const n = src.len;
    while (i < n) {
        if (src[i] != '<') {
            i += 1;
            continue;
        }
        const rest = src[i..];
        if (parse.startsWith(rest, "<!--")) {
            i = find(src, i + 4, "-->") orelse return error.Malformed;
            i += 3;
        } else if (parse.startsWith(rest, "<![CDATA[")) {
            i = find(src, i + 9, "]]>") orelse return error.Malformed;
            i += 3;
        } else if (parse.startsWith(rest, "<?")) {
            i = find(src, i + 2, "?>") orelse return error.Malformed;
            i += 2;
        } else if (parse.startsWith(rest, "<!")) {
            // DOCTYPE and its internal subset in brackets.
            var j = i + 2;
            var br: i32 = 0;
            while (j < n) : (j += 1) {
                const c = src[j];
                if (c == '[') br += 1 else if (c == ']') br -= 1 else if (c == '>' and br <= 0) break;
            }
            i = j + 1;
        } else if (parse.startsWith(rest, "</")) {
            if (depth == 0) return error.Malformed;
            depth -= 1;
            d.nodes[stack[depth]].inner1 = @intCast(i);
            const j = indexFrom(src, i, '>') orelse return error.Malformed;
            i = j + 1;
        } else {
            // A start tag.
            var j = i + 1;
            const ns = j;
            while (j < n and !parse.isWs(src[j]) and src[j] != '>' and src[j] != '/') j += 1;
            var name = src[ns..j];
            if (parse.startsWith(name, "svg:")) name = name[4..];
            if (d.n_nodes >= d.nodes.len) return error.TooManyNodes;
            const id = d.n_nodes;
            d.n_nodes += 1;
            const parent: u32 = if (depth > 0) stack[depth - 1] else none;
            d.nodes[id] = .{ .tag = tagOf(name), .name = name, .parent = parent, .attr0 = d.n_attrs };
            if (parent != none) {
                const p = &d.nodes[parent];
                if (p.last_child == none) p.first_child = id else d.nodes[p.last_child].next = id;
                p.last_child = id;
            }
            // Attributes.
            var self_close = false;
            while (true) {
                while (j < n and parse.isWs(src[j])) j += 1;
                if (j >= n) return error.Malformed;
                if (src[j] == '>') {
                    j += 1;
                    break;
                }
                if (src[j] == '/') {
                    self_close = true;
                    j = (indexFrom(src, j, '>') orelse return error.Malformed) + 1;
                    break;
                }
                const an = j;
                while (j < n and src[j] != '=' and !parse.isWs(src[j]) and src[j] != '>' and src[j] != '/') j += 1;
                const aname = src[an..j];
                while (j < n and parse.isWs(src[j])) j += 1;
                if (j >= n or src[j] != '=') {
                    // An attribute without a value (not XML; skip it).
                    if (aname.len == 0) j += 1;
                    continue;
                }
                j += 1;
                while (j < n and parse.isWs(src[j])) j += 1;
                if (j >= n) return error.Malformed;
                const q = src[j];
                var value: []const u8 = undefined;
                if (q == '"' or q == '\'') {
                    const e = indexFrom(src, j + 1, q) orelse return error.Malformed;
                    value = src[j + 1 .. e];
                    j = e + 1;
                } else {
                    const vs = j;
                    while (j < n and !parse.isWs(src[j]) and src[j] != '>') j += 1;
                    value = src[vs..j];
                }
                if (d.n_attrs >= d.attrs.len) return error.TooManyAttrs;
                d.attrs[d.n_attrs] = .{ .name = aname, .value = value };
                d.n_attrs += 1;
                d.nodes[id].nattr += 1;
            }
            d.nodes[id].inner0 = @intCast(j);
            d.nodes[id].inner1 = @intCast(j);
            if (!self_close) {
                if (depth >= MAX_DEPTH) return error.TooDeep;
                stack[depth] = id;
                depth += 1;
            }
            i = j;
        }
    }
    if (d.n_nodes == 0) return error.Malformed;
    return d;
}

fn indexFrom(s: []const u8, from: usize, c: u8) ?usize {
    var i = from;
    while (i < s.len) : (i += 1) if (s[i] == c) return i;
    return null;
}

fn find(s: []const u8, from: usize, needle: []const u8) ?usize {
    var i = from;
    while (i + needle.len <= s.len) : (i += 1) {
        if (parse.eql(s[i..][0..needle.len], needle)) return i;
    }
    return null;
}

/// The five predefined entities and character references of `s` into
/// `out` (truncated to fit).
pub fn decode(s: []const u8, out: []u8) []const u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i < s.len and o < out.len) {
        if (s[i] == '&') {
            if (indexFrom(s, i, ';')) |e| {
                const ent = s[i + 1 .. e];
                var ch: ?u32 = null;
                if (parse.eql(ent, "amp")) ch = '&' else if (parse.eql(ent, "lt")) ch = '<' else if (parse.eql(ent, "gt")) ch = '>' else if (parse.eql(ent, "quot")) ch = '"' else if (parse.eql(ent, "apos")) ch = '\'' else if (ent.len > 1 and ent[0] == '#') {
                    var v: u32 = 0;
                    if (ent[1] == 'x' or ent[1] == 'X') {
                        for (ent[2..]) |c| v = v * 16 + switch (c) {
                            '0'...'9' => c - '0',
                            'a'...'f' => c - 'a' + 10,
                            'A'...'F' => c - 'A' + 10,
                            else => 0,
                        };
                    } else {
                        for (ent[1..]) |c| v = v * 10 + (if (c >= '0' and c <= '9') c - '0' else 0);
                    }
                    ch = v;
                }
                if (ch) |c| {
                    if (c < 128) {
                        out[o] = @intCast(c);
                        o += 1;
                    } else {
                        out[o] = '?';
                        o += 1;
                    }
                    i = e + 1;
                    continue;
                }
            }
        }
        out[o] = s[i];
        o += 1;
        i += 1;
    }
    return out[0..o];
}

const testing = @import("std").testing;

test "elements, attributes and inner text" {
    const src =
        \\<?xml version="1.0"?>
        \\<!DOCTYPE svg [ <!ENTITY a "b"> ]>
        \\<svg viewBox='0 0 10 10' xmlns="http://www.w3.org/2000/svg">
        \\  <!-- a comment with <tags> -->
        \\  <defs><style><![CDATA[ .a { fill: red } ]]></style></defs>
        \\  <g id="grp"><path d="M0 0L1 1"/><svg:rect width="2"/></g>
        \\</svg>
    ;
    var nodes: [16]Node = undefined;
    var attrs: [16]Attr = undefined;
    const d = try parseDoc(src, &nodes, &attrs);
    try testing.expectEqual(@as(u32, 6), d.n_nodes);
    try testing.expectEqual(Tag.svg, d.node(0).tag);
    try testing.expectEqualStrings("0 0 10 10", d.attr(0, "viewBox").?);
    const g = d.byId("grp").?;
    try testing.expectEqual(Tag.g, d.node(g).tag);
    const p = d.node(g).first_child;
    try testing.expectEqual(Tag.path, d.node(p).tag);
    try testing.expectEqual(Tag.rect, d.node(d.node(p).next).tag);
    try testing.expectEqual(g, d.node(p).parent);
    const style = d.node(d.node(0).first_child).first_child;
    try testing.expectEqual(Tag.style, d.node(style).tag);
    try testing.expectEqualStrings("<![CDATA[ .a { fill: red } ]]>", d.inner(style));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("a&b<\"", decode("a&amp;b&lt;&#34;", &buf));
    try testing.expectError(error.Malformed, parseDoc("<svg><g></svg", &nodes, &attrs));
}
