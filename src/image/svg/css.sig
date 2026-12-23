//! svg/css — the CSS subset SVG documents use in `<style>`.
//!
//! Rules are kept as slices of the sheet text, one per selector of a
//! comma-separated list, with their specificity. Selectors: `*`, type,
//! `.class`, `#id`, `[attr]`, `[attr=value]`, `:first-child`,
//! `:last-child`, compounds of these, and the descendant (` `) and child
//! (`>`) combinators; anything else (`+`, `~`, other pseudo-classes,
//! pseudo-elements) never matches. At-rules are skipped whole. A
//! `:name` straight after a class that is not a pseudo-class this subset
//! knows is taken as part of the class name: Apple's compiled symbol
//! SVGs name classes `hierarchical-0:primary` and select them so.
//! Declarations are read with `Decls` when a rule applies.

const parse = @import("parse.sig");
const xml = @import("xml.sig");

pub const Rule = struct {
    sel: []const u8,
    spec: u32,
    decls: []const u8,
};

pub const Sheet = struct {
    rules: []Rule,
    n: u32 = 0,
    overflow: bool = false,

    pub fn init(rules: []Rule) Sheet {
        return .{ .rules = rules };
    }

    /// Adds every rule of a style sheet's text.
    pub fn add(sh: *Sheet, text: []const u8) void {
        var i: usize = 0;
        const n = text.len;
        while (i < n) {
            i = skipJunk(text, i);
            if (i >= n) break;
            if (text[i] == '@') {
                // An at-rule: to its ';' or past its block.
                var j = i;
                while (j < n and text[j] != ';' and text[j] != '{') j += 1;
                if (j < n and text[j] == '{') j = matchBrace(text, j) else j += 1;
                i = j;
                continue;
            }
            if (text[i] == '}') {
                i += 1;
                continue;
            }
            const sel0 = i;
            while (i < n and text[i] != '{') i += 1;
            if (i >= n) break;
            const sels = text[sel0..i];
            const end = matchBrace(text, i);
            const decls = text[i + 1 .. @max(i + 1, end - 1)];
            i = end;
            var k: usize = 0;
            while (k <= sels.len) {
                var e = k;
                while (e < sels.len and sels[e] != ',') e += 1;
                const one = clean(sels[k..e]);
                if (one.len > 0) {
                    if (sh.n >= sh.rules.len) {
                        sh.overflow = true;
                        return;
                    }
                    sh.rules[sh.n] = .{ .sel = one, .spec = specificity(one), .decls = decls };
                    sh.n += 1;
                }
                k = e + 1;
            }
        }
    }
};

/// Whitespace, comments and CDATA markers.
fn skipJunk(t: []const u8, from: usize) usize {
    var i = from;
    while (i < t.len) {
        if (parse.isWs(t[i])) {
            i += 1;
        } else if (parse.startsWith(t[i..], "/*")) {
            i += 2;
            while (i + 1 < t.len and !(t[i] == '*' and t[i + 1] == '/')) i += 1;
            i += 2;
        } else if (parse.startsWith(t[i..], "<![CDATA[")) {
            i += 9;
        } else if (parse.startsWith(t[i..], "]]>")) {
            i += 3;
        } else if (parse.startsWith(t[i..], "<!--")) {
            i += 4;
        } else if (parse.startsWith(t[i..], "-->")) {
            i += 3;
        } else break;
    }
    return @min(i, t.len);
}

/// The index just past the '}' that closes the '{' at `open`.
fn matchBrace(t: []const u8, open: usize) usize {
    var depth: i32 = 0;
    var i = open;
    while (i < t.len) : (i += 1) {
        if (t[i] == '{') depth += 1;
        if (t[i] == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return t.len;
}

fn clean(s: []const u8) []const u8 {
    return parse.trim(s);
}

fn isIdent(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-' or c == '_' or c >= 0x80 or c == '\\';
}

const known_pseudo = [_][]const u8{ "first-child", "last-child", "root", "not", "hover", "active", "focus", "visited", "link", "nth-child", "nth-of-type", "only-child", "empty", "is", "where", "has" };

fn isKnownPseudo(name: []const u8) bool {
    for (known_pseudo) |k| if (parse.eql(k, name)) return true;
    return false;
}

/// The end of a class name starting at `i` (after the '.'), Apple's
/// `name:ident` included.
fn classEnd(s: []const u8, i_in: usize) usize {
    var i = i_in;
    while (i < s.len and isIdent(s[i])) i += 1;
    while (i + 1 < s.len and s[i] == ':' and s[i + 1] != ':') {
        var j = i + 1;
        while (j < s.len and isIdent(s[j])) j += 1;
        if (j == i + 1 or isKnownPseudo(s[i + 1 .. j])) break;
        i = j;
    }
    return i;
}

pub fn specificity(sel: []const u8) u32 {
    var a: u32 = 0;
    var b: u32 = 0;
    var c: u32 = 0;
    var i: usize = 0;
    while (i < sel.len) {
        const ch = sel[i];
        if (ch == '#') {
            a += 1;
            i += 1;
            while (i < sel.len and isIdent(sel[i])) i += 1;
        } else if (ch == '.') {
            b += 1;
            i = classEnd(sel, i + 1);
        } else if (ch == '[') {
            b += 1;
            while (i < sel.len and sel[i] != ']') i += 1;
            i += 1;
        } else if (ch == ':') {
            b += 1;
            i += 1;
            if (i < sel.len and sel[i] == ':') i += 1;
            while (i < sel.len and isIdent(sel[i])) i += 1;
        } else if (isIdent(ch)) {
            c += 1;
            while (i < sel.len and isIdent(sel[i])) i += 1;
        } else i += 1;
    }
    return (@as(u32, @min(a, 255)) << 16) | (@as(u32, @min(b, 255)) << 8) | @min(c, 255);
}

/// Whether element `node` of `doc` matches selector `sel`.
pub fn matches(doc: *const xml.Doc, node: u32, sel: []const u8) bool {
    // Split into compounds and the combinators between them.
    var parts: [16][]const u8 = undefined;
    var comb: [16]u8 = undefined; // combinator to the left of parts[i]
    var np: usize = 0;
    var i: usize = 0;
    var pending: u8 = 0;
    while (i < sel.len) {
        while (i < sel.len and parse.isWs(sel[i])) : (i += 1) {
            if (np > 0 and pending == 0) pending = ' ';
        }
        if (i >= sel.len) break;
        if (sel[i] == '>' or sel[i] == '+' or sel[i] == '~') {
            pending = sel[i];
            i += 1;
            continue;
        }
        const s0 = i;
        while (i < sel.len and !parse.isWs(sel[i]) and sel[i] != '>' and sel[i] != '+' and sel[i] != '~') {
            if (sel[i] == '[') {
                while (i < sel.len and sel[i] != ']') i += 1;
            }
            i += 1;
        }
        if (np >= parts.len) return false;
        parts[np] = sel[s0..@min(i, sel.len)];
        comb[np] = if (np == 0) 0 else (if (pending == 0) ' ' else pending);
        pending = 0;
        np += 1;
    }
    if (np == 0) return false;
    return matchFrom(doc, node, parts[0..np], comb[0..np]);
}

fn matchFrom(doc: *const xml.Doc, node: u32, parts: []const []const u8, comb: []const u8) bool {
    const last = parts.len - 1;
    if (!compound(doc, node, parts[last])) return false;
    if (last == 0) return true;
    switch (comb[last]) {
        '>' => {
            const p = doc.node(node).parent;
            return p != xml.none and matchFrom(doc, p, parts[0..last], comb[0..last]);
        },
        ' ' => {
            var p = doc.node(node).parent;
            while (p != xml.none) : (p = doc.node(p).parent) {
                if (matchFrom(doc, p, parts[0..last], comb[0..last])) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn hasClass(classes: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i < classes.len) {
        while (i < classes.len and parse.isWs(classes[i])) i += 1;
        const s = i;
        while (i < classes.len and !parse.isWs(classes[i])) i += 1;
        if (i > s and parse.eql(classes[s..i], name)) return true;
    }
    return false;
}

fn compound(doc: *const xml.Doc, node: u32, c: []const u8) bool {
    const n = doc.node(node);
    var i: usize = 0;
    while (i < c.len) {
        const ch = c[i];
        if (ch == '*') {
            i += 1;
        } else if (ch == '#') {
            const s = i + 1;
            i = s;
            while (i < c.len and isIdent(c[i])) i += 1;
            const id = doc.attr(node, "id") orelse return false;
            if (!parse.eql(id, c[s..i])) return false;
        } else if (ch == '.') {
            const s = i + 1;
            i = classEnd(c, s);
            const cls = doc.attr(node, "class") orelse return false;
            if (!hasClass(cls, c[s..i])) return false;
        } else if (ch == '[') {
            const e = blk: {
                var j = i;
                while (j < c.len and c[j] != ']') j += 1;
                break :blk j;
            };
            const body = c[i + 1 .. @min(e, c.len)];
            i = e + 1;
            var eq: ?usize = null;
            for (body, 0..) |b, k| if (b == '=') {
                eq = k;
                break;
            };
            if (eq) |k| {
                const name = parse.trim(body[0..k]);
                var want = parse.trim(body[k + 1 ..]);
                if (want.len >= 2 and (want[0] == '"' or want[0] == '\'')) want = want[1 .. want.len - 1];
                const v = doc.attr(node, name) orelse return false;
                if (!parse.eql(v, want)) return false;
            } else {
                if (doc.attr(node, parse.trim(body)) == null) return false;
            }
        } else if (ch == ':') {
            i += 1;
            if (i < c.len and c[i] == ':') return false;
            const s = i;
            while (i < c.len and isIdent(c[i])) i += 1;
            const pc = c[s..i];
            if (parse.eql(pc, "first-child")) {
                if (n.parent == xml.none or doc.node(n.parent).first_child != node) return false;
            } else if (parse.eql(pc, "last-child")) {
                if (n.parent == xml.none or doc.node(n.parent).last_child != node) return false;
            } else return false;
        } else if (isIdent(ch)) {
            const s = i;
            while (i < c.len and isIdent(c[i])) i += 1;
            if (!parse.eql(n.name, c[s..i])) return false;
        } else return false;
    }
    return true;
}

pub const Decl = struct {
    name: []const u8,
    value: []const u8,
    important: bool,
};

/// The declarations of a block or a style attribute, in order.
pub const Decls = struct {
    s: []const u8,
    i: usize = 0,

    pub fn next(d: *Decls) ?Decl {
        while (d.i < d.s.len) {
            d.i = skipJunk(d.s, d.i);
            if (d.i >= d.s.len) return null;
            const s0 = d.i;
            var colon: ?usize = null;
            var paren: i32 = 0;
            var quote: u8 = 0;
            while (d.i < d.s.len) : (d.i += 1) {
                const c = d.s[d.i];
                if (quote != 0) {
                    if (c == quote) quote = 0;
                    continue;
                }
                if (c == '"' or c == '\'') quote = c else if (c == '(') paren += 1 else if (c == ')') paren -= 1 else if (c == ':' and colon == null) colon = d.i else if (c == ';' and paren <= 0) break;
            }
            const decl = d.s[s0..d.i];
            if (d.i < d.s.len) d.i += 1;
            const k = colon orelse continue;
            const name = parse.trim(d.s[s0..k]);
            var value = parse.trim(d.s[k + 1 .. s0 + decl.len]);
            var important = false;
            if (value.len >= 10) {
                const tail = value[value.len - 10 ..];
                if (parse.eqlIgnoreCase(tail, "!important")) {
                    important = true;
                    value = parse.trim(value[0 .. value.len - 10]);
                }
            }
            if (name.len == 0) continue;
            return .{ .name = name, .value = value, .important = important };
        }
        return null;
    }
};

const testing = @import("std").testing;

test "rules, specificity and matching" {
    const src =
        \\<svg><g id="a" class="x y"><path class="p hierarchical-0:primary"/><rect/></g></svg>
    ;
    var nodes: [8]xml.Node = undefined;
    var attrs: [8]xml.Attr = undefined;
    const d = try xml.parseDoc(src, &nodes, &attrs);
    var rules: [16]Rule = undefined;
    var sh = Sheet.init(&rules);
    sh.add(
        \\/* c */ path, .y > rect { fill: red; stroke : blue !important }
        \\@media print { rect { fill: green } }
        \\#a .p { opacity: .5 }
        \\.hierarchical-0:primary{opacity:0.0;-sfsymbols-clear-behind:true;}
        \\rect:first-child { fill: none }
    );
    try testing.expectEqual(@as(u32, 5), sh.n);
    try testing.expectEqualStrings("path", sh.rules[0].sel);
    try testing.expectEqualStrings(".y > rect", sh.rules[1].sel);
    try testing.expectEqual(@as(u32, 0x0101_00), sh.rules[2].spec);
    const path: u32 = 2;
    const rect: u32 = 3;
    try testing.expect(matches(&d, path, sh.rules[0].sel));
    try testing.expect(!matches(&d, rect, sh.rules[0].sel));
    try testing.expect(matches(&d, rect, sh.rules[1].sel));
    try testing.expect(matches(&d, path, sh.rules[2].sel));
    try testing.expect(matches(&d, path, sh.rules[3].sel));
    try testing.expect(!matches(&d, rect, sh.rules[4].sel));
    var it = Decls{ .s = sh.rules[0].decls };
    const a = it.next().?;
    try testing.expectEqualStrings("fill", a.name);
    try testing.expectEqualStrings("red", a.value);
    const b = it.next().?;
    try testing.expectEqualStrings("stroke", b.name);
    try testing.expectEqualStrings("blue", b.value);
    try testing.expect(b.important);
    try testing.expectEqual(@as(?Decl, null), it.next());
    var st = Decls{ .s = "fill:url(#a);stroke:color(display-p3 0.1 0.2 0.3)" };
    try testing.expectEqualStrings("url(#a)", st.next().?.value);
    try testing.expectEqualStrings("color(display-p3 0.1 0.2 0.3)", st.next().?.value);
}
