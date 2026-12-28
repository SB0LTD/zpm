//! Text of EPUB books, OpenDocument files (ODT, ODS, ODP), RTF and e-mails
//! (EML, MHT). Like the other readers: everything is made for files nobody
//! vouches for, nothing is fetched, no macro, script or link is followed.
const std = @import("std");
const zip = @import("zip.sig");
const xml = @import("xml.sig");
const html = @import("html.sig");
const charset = @import("charset.sig");
const document = @import("doc.sig");

const Doc = document.Doc;
pub const Error = zip.Error || document.Error || charset.Error || error{ MissingPart, Encrypted };
pub const Kind = enum { epub, odt, ods, odp };

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn is(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn kindOf(a: *const zip.Archive) ?Kind {
    if (a.find("META-INF/container.xml") != null) return .epub;
    if (a.find("content.xml") == null) return null;
    const e = a.find("mimetype") orelse return .odt;
    const mime = a.rawBytes(e) catch return .odt;
    if (e.method != 0) return .odt;
    if (std.mem.find(u8, mime, "opendocument.spreadsheet") != null) return .ods;
    if (std.mem.find(u8, mime, "opendocument.presentation") != null) return .odp;
    return .odt;
}

pub fn read(kind: Kind, a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    switch (kind) {
        .epub => try readEpub(a, work, doc),
        else => try readOpen(kind, a, work, doc),
    }
}

// ── EPUB ──

const Item = struct { id: []const u8, href: []const u8 };

fn readEpub(a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    if (a.find("META-INF/encryption.xml")) |e| {
        // Fonts may be masked; pages that are belong to a shop's lock.
        const text = try a.extract(e, work);
        var r: xml.Reader = .{ .s = text };
        while (r.next()) |ev| if (ev == .start and eq(ev.start.name, "CipherReference")) {
            const uri = xml.attr(ev.start.attrs, "URI") orelse "";
            if (std.ascii.endsWithIgnoreCase(uri, "html") or std.ascii.endsWithIgnoreCase(uri, ".htm")) return error.Encrypted;
        };
    }
    const box = try a.extract(a.find("META-INF/container.xml") orelse return error.MissingPart, work);
    var opf_path: []const u8 = "";
    var r: xml.Reader = .{ .s = box };
    while (r.next()) |ev| if (ev == .start and eq(ev.start.name, "rootfile")) {
        opf_path = xml.attr(ev.start.attrs, "full-path") orelse "";
        break;
    };
    const opf = try a.extract(a.find(opf_path) orelse return error.MissingPart, work[box.len..]);
    const used = box.len + opf.len;
    const folder = opf_path[0 .. if (std.mem.findScalarLast(u8, opf_path, '/')) |i| i + 1 else 0];
    // The title before the pages: each has one of its own.
    r = .{ .s = opf };
    while (r.next()) |ev| if (ev == .start and eq(ev.start.name, "title") and !ev.start.closed) {
        var buf: [512]u8 = undefined;
        if (r.next()) |t| if (t == .text) if (xml.plain(t.text.raw, &buf)) |s| doc.setTitle(s);
        break;
    };
    // The pages in reading order.
    var any = false;
    r = .{ .s = opf };
    while (r.next()) |ev| {
        if (ev != .start or !eq(ev.start.name, "itemref")) continue;
        const id = xml.attr(ev.start.attrs, "idref") orelse continue;
        const href = hrefOf(opf, id) orelse continue;
        var name: [1024]u8 = undefined;
        const path = join(folder, href, &name) orelse continue;
        const e = a.find(path) orelse {
            doc.notes.damaged_parts = true;
            continue;
        };
        const part = a.extract(e, work[used..]) catch |err| switch (err) {
            error.ZipDamaged => {
                doc.notes.damaged_parts = true;
                continue;
            },
            else => return err,
        };
        const got = try charset.decode(part, null, null, work[used + part.len ..]);
        any = true;
        try html.read(got.text, doc);
    }
    if (!any) return error.MissingPart;
}
fn hrefOf(opf: []const u8, id: []const u8) ?[]const u8 {
    var r: xml.Reader = .{ .s = opf };
    while (r.next()) |ev| if (ev == .start and eq(ev.start.name, "item") and eq(xml.attr(ev.start.attrs, "id") orelse "", id)) {
        const kind = xml.attr(ev.start.attrs, "media-type") orelse "";
        if (std.mem.find(u8, kind, "html") == null) return null;
        return xml.attr(ev.start.attrs, "href");
    };
    return null;
}
/// "%20" is a space; "../" goes up. Only ever compared with names inside.
fn join(folder: []const u8, href_: []const u8, out: []u8) ?[]const u8 {
    const href = href_[0 .. std.mem.findScalar(u8, href_, '#') orelse href_.len];
    if (folder.len > out.len) return null;
    @memcpy(out[0..folder.len], folder);
    var n = folder.len;
    var i: usize = 0;
    while (i < href.len) {
        if (std.mem.startsWith(u8, href[i..], "../")) {
            n = if (std.mem.findScalarLast(u8, out[0..n -| 1], '/')) |k| k + 1 else 0;
            i += 3;
            continue;
        }
        if (n == out.len) return null;
        if (href[i] == '%' and i + 2 < href.len) if (std.fmt.parseInt(u8, href[i + 1 ..][0..2], 16)) |c| {
            out[n] = c;
            n += 1;
            i += 3;
            continue;
        } else |_| {};
        out[n] = href[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

// ── OpenDocument ──

fn readOpen(kind: Kind, a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    if (a.find("META-INF/manifest.xml")) |e| {
        const m = try a.extract(e, work);
        if (std.mem.find(u8, m, "encryption-data") != null) return error.Encrypted;
    }
    if (a.find("meta.xml")) |e| {
        const m = a.extract(e, work) catch "";
        var r: xml.Reader = .{ .s = m };
        while (r.next()) |ev| if (ev == .start and eq(ev.start.name, "title") and !ev.start.closed) {
            var buf: [512]u8 = undefined;
            if (r.next()) |t| if (t == .text) if (xml.plain(t.text.raw, &buf)) |s| doc.setTitle(s);
            break;
        };
    }
    const text = try a.extract(a.find("content.xml") orelse return error.MissingPart, work);
    if (kind == .ods) doc.unit = .sheet;
    if (kind == .odp) doc.unit = .slide;
    var r: xml.Reader = .{ .s = text };
    var open = false;
    var what: document.Kind = .paragraph;
    var level: u8 = 0;
    var inside: usize = 0; // paragraphs within a paragraph, as in a note
    var lists: usize = 0;
    var rows: usize = 0; // rows that are open: a table within a table is one row
    var cells: usize = 0;
    var gap: usize = 0; // empty cells since the last with text
    var notes: usize = 0;
    var page_open = false;
    while (r.next()) |ev| switch (ev) {
        .start => |e| {
            const n = e.name;
            if (e.closed) {
                if (!open) {
                    if (rows > 0 and (eq(n, "table-cell") or eq(n, "covered-table-cell"))) gap +|= times(e.attrs);
                    continue;
                }
                if (eq(n, "s")) {
                    const c = std.fmt.parseInt(usize, xml.attr(e.attrs, "c") orelse "1", 10) catch 1;
                    for (0..@min(c, 64)) |_| try doc.put(" ");
                } else if (eq(n, "tab")) {
                    try doc.put("\t");
                } else if (eq(n, "line-break")) {
                    try doc.put(if (rows > 0 or what == .heading) " " else "\n");
                } else if (rows > 0 and (eq(n, "table-cell") or eq(n, "covered-table-cell"))) gap +|= times(e.attrs);
                continue;
            }
            if (eq(n, "tracked-changes") or eq(n, "annotation") or eq(n, "note-citation") or eq(n, "script") or eq(n, "forms")) {
                r.skip(n);
            } else if (eq(n, "table") and rows == 0) {
                if (open) try doc.end(what, level);
                open = false;
                if (kind == .ods) {
                    try doc.beginPage();
                    page_open = true;
                    doc.resetSections();
                    try sheetName(doc, xml.attr(e.attrs, "name") orelse "");
                }
            } else if (eq(n, "page") and kind == .odp) {
                try doc.beginPage();
                page_open = true;
                doc.resetSections();
            } else if (eq(n, "notes") and kind == .odp) {
                notes += 1;
            } else if (eq(n, "table-row")) {
                rows += 1;
                if (rows == 1) {
                    try doc.begin(.table_row);
                    what = .table_row;
                    level = 0;
                    open = true;
                    cells = 0;
                    gap = 0;
                }
            } else if (rows == 1 and (eq(n, "table-cell") or eq(n, "covered-table-cell"))) {
                gap +|= times(e.attrs);
            } else if (eq(n, "list")) {
                lists += 1;
            } else if (eq(n, "p") or eq(n, "h")) {
                if (rows > 0) {
                    // The cell has text: now its place in the row counts.
                    for (0..@min(gap, 100)) |_| {
                        if (cells > 0) try doc.cell();
                        cells += 1;
                    }
                    if (gap == 0) try doc.space();
                    gap = 0;
                    inside += 1;
                } else if (open) {
                    try doc.space();
                    inside += 1;
                } else {
                    level = if (eq(n, "h")) std.math.clamp(std.fmt.parseInt(u8, xml.attr(e.attrs, "outline-level") orelse "1", 10) catch 1, 1, 9) else 0;
                    what = if (level > 0) .heading else if (notes > 0) .note else if (lists > 0) .list_item else .paragraph;
                    try doc.begin(what);
                    open = true;
                    inside = 0;
                }
            }
        },
        .text => |t| if (open and (rows == 0 or inside > 0)) {
            var it: xml.Text = .{ .s = t.raw, .literal = t.literal };
            while (it.next()) |p| switch (p) {
                .bytes => |b| try doc.putWords(b),
                .cp => |cp| try doc.putCodepoint(cp),
            };
        },
        .end => |n| {
            if (eq(n, "p") or eq(n, "h")) {
                if (inside > 0) {
                    inside -= 1;
                } else if (open and rows == 0) {
                    try doc.end(what, level);
                    open = false;
                }
            } else if (eq(n, "table-row")) {
                rows -|= 1;
                if (rows == 0 and open) {
                    try doc.end(.table_row, 0);
                    open = false;
                    inside = 0;
                }
            } else if (eq(n, "list")) {
                lists -|= 1;
            } else if (eq(n, "notes")) {
                notes -|= 1;
            } else if ((eq(n, "table") and kind == .ods and rows == 0) or (eq(n, "page") and kind == .odp)) {
                if (open) try doc.end(what, level);
                open = false;
                if (page_open) doc.endPage(.text);
                page_open = false;
            }
        },
    };
    if (open) try doc.end(what, level);
    if (page_open) doc.endPage(.text);
}
fn times(attrs: []const u8) usize {
    return std.fmt.parseInt(usize, xml.attr(attrs, "number-columns-repeated") orelse "1", 10) catch 1;
}
fn sheetName(doc: *Doc, raw: []const u8) Error!void {
    var buf: [256]u8 = undefined;
    const name = xml.plain(raw, &buf) orelse return;
    if (name.len == 0) return;
    try doc.begin(.heading);
    const start: u32 = @intCast(doc.len);
    try doc.put(name);
    const p = &doc.mem.pages[doc.page_count - 1];
    p.name_start = start;
    p.name_end = @intCast(doc.len);
    try doc.end(.heading, 1);
}

// ── RTF ──

const Group = struct { skip: bool = false, uc: u8 = 1, title: bool = false, font: u16 = 0 };

/// Characters of RTF: plain ones, \uN and \'xx, whose set the font names.
const Rtf = struct {
    doc: *Doc,
    page: ?charset.Charset = .windows_1252,
    fonts: [128]struct { n: u16, set: ?charset.Charset } = undefined,
    fonts_n: usize = 0,
    open: bool = false,
    row: bool = false,
    cells: usize = 0,
    level: u8 = 0,
    list: bool = false,
    high: u16 = 0,
    title: [512]u8 = undefined,
    title_len: usize = 0,

    fn start(r: *Rtf) document.Error!void {
        if (r.open) return;
        try r.doc.begin(if (r.row) .table_row else if (r.level > 0) .heading else if (r.list) .list_item else .paragraph);
        r.open = true;
    }
    fn stop(r: *Rtf) document.Error!void {
        if (!r.open) return;
        r.open = false;
        const kind: document.Kind = if (r.row) .table_row else if (r.level > 0) .heading else if (r.list) .list_item else .paragraph;
        try r.doc.end(kind, if (r.row) 0 else r.level);
    }
    fn put(r: *Rtf, g: Group, text: []const u8) document.Error!void {
        if (g.title) {
            const n = @min(text.len, r.title.len - r.title_len);
            @memcpy(r.title[r.title_len..][0..n], text[0..n]);
            r.title_len += n;
        }
        if (g.skip or text.len == 0) return;
        if (!r.open and std.mem.trim(u8, text, " \t").len == 0) return;
        try r.start();
        try r.doc.put(text);
    }
    fn set(r: *const Rtf, g: Group) ?charset.Charset {
        for (r.fonts[0..r.fonts_n]) |f| if (f.n == g.font) return f.set orelse r.page;
        return r.page;
    }
};
fn codepage(n: i32) ?charset.Charset {
    return switch (n) {
        0, 1, 1252 => .windows_1252,
        437 => .ibm437,
        850 => .ibm850,
        862 => .ibm862,
        866 => .ibm866,
        1250 => .windows_1250,
        1251 => .windows_1251,
        1253 => .windows_1253,
        1254 => .windows_1254,
        1255 => .windows_1255,
        1256 => .windows_1256,
        1257 => .windows_1257,
        1258 => .windows_1258,
        10000 => .macintosh,
        65001 => .utf8,
        else => null,
    };
}
fn fontset(n: i32) ?charset.Charset {
    return switch (n) {
        77 => .macintosh,
        161 => .windows_1253,
        162 => .windows_1254,
        163 => .windows_1258,
        177 => .windows_1255,
        178 => .windows_1256,
        186 => .windows_1257,
        204 => .windows_1251,
        238 => .windows_1250,
        else => null,
    };
}

/// Destinations whose words are not the document's.
const hidden = " fonttbl colortbl stylesheet listtable listoverridetable rsidtbl info pict object objdata themedata colorschememapping latentstyles datastore xmlnstbl generator header headerl headerr headerf footer footerl footerr footerf pntext pntxta pntxtb fldinst bkmkstart bkmkend revtbl filetbl atnid atnauthor annotation nonesttables template ";

pub fn readRtf(s: []const u8, doc: *Doc) Error!void {
    var stack: [256]Group = undefined;
    var depth: usize = 0;
    var g: Group = .{};
    var r: Rtf = .{ .doc = doc };
    var i: usize = 0;
    var star = false;
    var in_fonts: usize = 0; // depth of the font table
    var font: u16 = 0;
    var eat: usize = 0; // characters that stand for the \u before them
    while (i < s.len) switch (s[i]) {
        '{' => {
            if (depth == stack.len) return error.TooManyBlocks;
            stack[depth] = g;
            depth += 1;
            eat = 0;
            i += 1;
        },
        '}' => {
            if (depth == 0) break;
            depth -= 1;
            if (in_fonts > depth) in_fonts = 0;
            g = stack[depth];
            eat = 0;
            i += 1;
        },
        '\r', '\n', 0 => i += 1,
        '\\' => {
            i += 1;
            if (i == s.len) break;
            const c = s[i];
            if (!std.ascii.isAlphabetic(c)) {
                i += 1;
                switch (c) {
                    '\'' => {
                        if (s.len - i < 2) break;
                        const b = std.fmt.parseInt(u8, s[i..][0..2], 16) catch '?';
                        i += 2;
                        if (eat > 0) {
                            eat -= 1;
                            continue;
                        }
                        var out: [4]u8 = undefined;
                        if (r.set(g)) |cs| {
                            const got = charset.decode(&.{b}, null, cs, &out) catch charset.Result{ .text = "\u{FFFD}", .charset = .utf8 };
                            try r.put(g, got.text);
                        } else {
                            if (!g.skip) doc.notes.replaced_characters = true;
                            try r.put(g, "\u{FFFD}");
                        }
                    },
                    '*' => star = true,
                    '~' => try r.put(g, " "),
                    '_' => try r.put(g, "-"),
                    '-' => {},
                    '\r', '\n' => if (!g.skip) try r.stop(),
                    '\\', '{', '}' => if (eat > 0) {
                        eat -= 1;
                    } else try r.put(g, &.{c}),
                    else => {},
                }
                continue;
            }
            const from = i;
            while (i < s.len and i - from < 32 and std.ascii.isAlphabetic(s[i])) i += 1;
            const word = s[from..i];
            const digits = i;
            if (i < s.len and s[i] == '-') i += 1;
            while (i < s.len and i - digits < 11 and std.ascii.isDigit(s[i])) i += 1;
            const arg: ?i32 = std.fmt.parseInt(i32, s[digits..i], 10) catch null;
            if (i < s.len and s[i] == ' ') i += 1;
            const unknown = star;
            star = false;
            if (eat > 0 and !eq(word, "u")) eat = 0;
            if (eq(word, "bin")) {
                i = @min(s.len, i + @as(usize, @intCast(@max(0, arg orelse 0))));
            } else if (eq(word, "u")) {
                const v: u16 = @bitCast(std.math.lossyCast(i16, if ((arg orelse 0) > 32767) (arg orelse 0) - 65536 else arg orelse 0));
                eat = g.uc;
                if (v >= 0xD800 and v < 0xDC00) {
                    r.high = v;
                    continue;
                }
                var cp: u21 = v;
                if (v >= 0xDC00 and v < 0xE000) cp = if (r.high != 0) @as(u21, 0x10000) + (@as(u21, r.high - 0xD800) << 10) + (v - 0xDC00) else 0xFFFD;
                r.high = 0;
                var out: [4]u8 = undefined;
                if (cp != 0) try r.put(g, out[0 .. std.unicode.utf8Encode(cp, &out) catch 0]);
            } else if (eq(word, "uc")) {
                g.uc = std.math.lossyCast(u8, arg orelse 1);
            } else if (eq(word, "ansicpg")) {
                r.page = codepage(arg orelse 1252);
            } else if (eq(word, "mac")) {
                r.page = .macintosh;
            } else if (eq(word, "pc")) {
                r.page = .ibm437;
            } else if (eq(word, "pca")) {
                r.page = .ibm850;
            } else if (eq(word, "fonttbl")) {
                in_fonts = depth;
                g.skip = true;
            } else if (eq(word, "f")) {
                font = std.math.lossyCast(u16, arg orelse 0);
                g.font = font;
            } else if (eq(word, "fcharset")) {
                if (in_fonts > 0 and r.fonts_n < r.fonts.len) {
                    r.fonts[r.fonts_n] = .{ .n = font, .set = fontset(arg orelse 0) };
                    r.fonts_n += 1;
                }
            } else if (eq(word, "title") and g.skip) {
                g.title = true;
            } else if (listed(word) or (unknown and !eq(word, "shppict") and !eq(word, "nesttableprops"))) {
                g.skip = true;
                g.title = false;
            } else if (g.skip) {
                // Nothing here is the document's.
            } else if (eq(word, "footnote")) {
                try r.put(g, " (");
            } else if (eq(word, "par") or eq(word, "sect") or eq(word, "page")) {
                if (r.row) {
                    if (r.open) try doc.space();
                } else try r.stop();
            } else if (eq(word, "pard")) {
                if (!r.open or !r.row) {
                    r.row = false;
                    r.level = 0;
                    r.list = false;
                }
            } else if (eq(word, "intbl")) {
                if (!r.open) r.row = true;
            } else if (eq(word, "trowd")) {
                if (!r.open) r.row = true;
            } else if (eq(word, "cell")) {
                if (!r.row) try r.stop();
                r.row = true;
                try r.start();
                try doc.cell();
                r.cells += 1;
            } else if (eq(word, "row")) {
                if (r.open) {
                    // The mark after the last cell parts nothing.
                    const t = doc.text();
                    if (r.cells > 0 and std.mem.endsWith(u8, t, " | ")) doc.len -= 3;
                    r.row = true;
                    try r.stop();
                }
                r.cells = 0;
                r.row = false;
            } else if (eq(word, "outlinelevel")) {
                if (!r.open and !r.row) r.level = std.math.clamp(std.math.lossyCast(u8, arg orelse 9) +| 1, 1, 9);
            } else if (eq(word, "ls")) {
                if (!r.open) r.list = true;
            } else if (eq(word, "tab")) {
                try r.put(g, "\t");
            } else if (eq(word, "line")) {
                if (r.open) try doc.put(if (r.row or r.level > 0) " " else "\n");
            } else if (eq(word, "emdash")) {
                try r.put(g, "\u{2014}");
            } else if (eq(word, "endash")) {
                try r.put(g, "\u{2013}");
            } else if (eq(word, "lquote")) {
                try r.put(g, "\u{2018}");
            } else if (eq(word, "rquote")) {
                try r.put(g, "\u{2019}");
            } else if (eq(word, "ldblquote")) {
                try r.put(g, "\u{201C}");
            } else if (eq(word, "rdblquote")) {
                try r.put(g, "\u{201D}");
            } else if (eq(word, "bullet")) {
                try r.put(g, "\u{2022}");
            }
        },
        else => {
            const from = i;
            while (i < s.len) : (i += 1) switch (s[i]) {
                '{', '}', '\\', '\r', '\n', 0 => break,
                else => if (s[i] >= 0x80) break,
            };
            if (i == from) {
                // A byte that should have been written as \'xx.
                var out: [4]u8 = undefined;
                const got = charset.decode(s[i..][0..1], null, r.set(g) orelse .windows_1252, &out) catch charset.Result{ .text = "\u{FFFD}", .charset = .utf8 };
                try r.put(g, got.text);
                i += 1;
                continue;
            }
            const n = @min(eat, i - from);
            eat -= n;
            try r.put(g, s[from + n .. i]);
        },
    };
    try r.stop();
    if (r.title_len > 0) doc.setTitle(r.title[0..r.title_len]);
}
fn listed(word: []const u8) bool {
    var buf: [34]u8 = undefined;
    buf[0] = ' ';
    @memcpy(buf[1..][0..word.len], word);
    buf[word.len + 1] = ' ';
    return std.mem.find(u8, hidden, buf[0 .. word.len + 2]) != null;
}

// ── E-mail ──

const Part = struct { headers: []const u8, body: []const u8 };

fn split(s: []const u8) Part {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, s, i, '\n')) |e| {
        const line = std.mem.trimEnd(u8, s[i..e], "\r");
        if (line.len == 0) return .{ .headers = s[0..i], .body = s[e + 1 ..] };
        i = e + 1;
    }
    return .{ .headers = s, .body = "" };
}
/// The value of a header with its folded lines, words not decoded yet.
fn header(headers: []const u8, name: []const u8, out: []u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, headers, '\n');
    var n: usize = 0;
    var found = false;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (found) {
            if (line.len == 0 or (line[0] != ' ' and line[0] != '\t')) break;
            const more = std.mem.trimStart(u8, line, " \t");
            const k = @min(more.len, out.len - n -| 1);
            out[n] = ' ';
            @memcpy(out[n + 1 ..][0..k], more[0..k]);
            n += k + 1;
            if (n == out.len) break;
            continue;
        }
        if (line.len <= name.len or line[name.len] != ':' or !is(line[0..name.len], name)) continue;
        found = true;
        const v = std.mem.trim(u8, line[name.len + 1 ..], " \t");
        n = @min(v.len, out.len - 1);
        @memcpy(out[0..n], v[0..n]);
    }
    return if (found) out[0..n] else null;
}
/// `charset` of "text/plain; charset=utf-8".
fn param(value: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, value, i, ';')) |semi| {
        i = semi + 1;
        const rest = std.mem.trimStart(u8, value[i..], " \t");
        if (rest.len <= name.len or !is(rest[0..name.len], name)) continue;
        const v = std.mem.trimStart(u8, rest[name.len..], " \t");
        if (v.len == 0 or v[0] != '=') continue;
        const x = std.mem.trimStart(u8, v[1..], " \t");
        if (x.len > 0 and x[0] == '"') return x[1 .. std.mem.findScalarPos(u8, x, 1, '"') orelse x.len];
        return x[0 .. std.mem.findAny(u8, x, "; \t") orelse x.len];
    }
    return null;
}
/// "=?utf-8?B?...?=" to its letters.
fn words(raw: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    var joined = false;
    while (i < raw.len) {
        if (std.mem.startsWith(u8, raw[i..], "=?")) coded: {
            const a = std.mem.findScalarPos(u8, raw, i + 2, '?') orelse break :coded;
            if (raw.len < a + 3 or raw[a + 2] != '?') break :coded;
            const end = std.mem.findPos(u8, raw, a + 3, "?=") orelse break :coded;
            var bytes: [1024]u8 = undefined;
            const got = if (raw[a + 1] == 'B' or raw[a + 1] == 'b') base64(raw[a + 3 .. end], &bytes) else quoted(raw[a + 3 .. end], true, &bytes);
            const text = charset.decode(got, charset.byName(raw[i + 2 .. a]), null, out[n..]) catch break :coded;
            const keep = @min(text.text.len, out.len - n);
            std.mem.copyForwards(u8, out[n..][0..keep], text.text[0..keep]);
            n += keep;
            i = end + 2;
            joined = true;
            // Space between two coded words is none.
            const next = std.mem.trimStart(u8, raw[i..], " \t");
            if (std.mem.startsWith(u8, next, "=?")) i = raw.len - next.len;
            continue;
        }
        if (n == out.len) break;
        out[n] = raw[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}
fn base64(s: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var bits: u32 = 0;
    var have: u5 = 0;
    for (s) |c| {
        const v: u32 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+', '-' => 62,
            '/', '_' => 63,
            '=' => break,
            else => continue,
        };
        bits = (bits << 6) | v;
        have += 6;
        if (have >= 8) {
            have -= 8;
            if (n == out.len) break;
            out[n] = @truncate(bits >> have);
            n += 1;
            bits &= (@as(u32, 1) << have) - 1;
        }
    }
    return out[0..n];
}
fn quoted(s: []const u8, in_header: bool, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) {
        if (s[i] == '=') {
            if (s.len - i > 2) if (std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16)) |c| {
                out[n] = c;
                n += 1;
                i += 3;
                continue;
            } else |_| {};
            // A line that goes on.
            const e = std.mem.findScalarPos(u8, s, i, '\n') orelse s.len;
            if (std.mem.trim(u8, s[i + 1 .. e], " \t\r").len == 0) {
                i = @min(e + 1, s.len);
                continue;
            }
        }
        out[n] = if (in_header and s[i] == '_') ' ' else s[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

const Mail = struct {
    doc: *Doc,
    work: []u8,
    names: usize = 0,
    done: bool = false,

    /// The first text of a kind that can be read; a plain one before a page.
    fn part(m: *Mail, p: Part, depth: usize, plain_only: bool) Error!void {
        if (m.done or depth > 8) return;
        var type_buf: [1024]u8 = undefined;
        const kind = header(p.headers, "Content-Type", &type_buf) orelse "text/plain";
        var way_buf: [200]u8 = undefined;
        const way = header(p.headers, "Content-Disposition", &way_buf) orelse "";
        if (std.ascii.startsWithIgnoreCase(kind, "multipart/")) {
            const mark = param(kind, "boundary") orelse return;
            if (mark.len == 0) return;
            var i: usize = 0;
            var from: ?usize = null;
            while (i < p.body.len) {
                const e = std.mem.findScalarPos(u8, p.body, i, '\n') orelse p.body.len;
                const line = std.mem.trimEnd(u8, p.body[i..e], "\r \t");
                const next = @min(e + 1, p.body.len);
                if (std.mem.startsWith(u8, line, "--") and std.mem.startsWith(u8, line[2..], mark)) {
                    const end = eq(line[2 + mark.len ..], "--");
                    if (end or line.len == 2 + mark.len) {
                        if (from) |f| try m.part(split(p.body[f..i]), depth + 1, plain_only);
                        from = if (end) null else next;
                    }
                }
                i = next;
                if (i >= p.body.len) if (from) |f| if (f < p.body.len and next == p.body.len and e + 1 >= p.body.len) {
                    try m.part(split(p.body[f..]), depth + 1, plain_only);
                    break;
                };
            }
            return;
        }
        const page = std.ascii.startsWithIgnoreCase(kind, "text/html");
        if (std.ascii.startsWithIgnoreCase(way, "attachment") or !(page or std.ascii.startsWithIgnoreCase(kind, "text/plain"))) return;
        if (page == plain_only) return;
        var code_buf: [100]u8 = undefined;
        const code = header(p.headers, "Content-Transfer-Encoding", &code_buf) orelse "";
        const bytes = if (is(code, "base64")) base64(p.body, m.work) else if (is(code, "quoted-printable")) quoted(p.body, false, m.work) else p.body;
        const rest = if (bytes.ptr == m.work.ptr) m.work[bytes.len..] else m.work;
        const named = if (param(kind, "charset")) |n| charset.byName(n) else null;
        const got = try charset.decode(bytes, named, null, rest);
        if (std.mem.trim(u8, got.text, " \t\r\n").len == 0) return;
        m.doc.notes.guessed_encoding = got.guessed;
        m.done = true;
        if (page) return html.read(got.text, m.doc);
        // Paragraphs are parted by empty lines; quoted lines begin with ">".
        var lines = std.mem.splitScalar(u8, got.text, '\n');
        var open: ?document.Kind = null;
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r \t");
            const now: document.Kind = if (std.mem.startsWith(u8, line, ">")) .quote else .paragraph;
            const text = if (now == .quote) std.mem.trimStart(u8, line, "> ") else line;
            if (open) |k| if (text.len == 0 or k != now) {
                try m.doc.end(k, 0);
                open = null;
            };
            if (text.len == 0) continue;
            if (open == null) {
                try m.doc.begin(now);
                open = now;
            } else try m.doc.put("\n");
            try m.doc.put(text);
        }
        if (open) |k| try m.doc.end(k, 0);
    }

    /// Files that came along, by name only.
    fn attached(m: *Mail, all: []const u8) Error!void {
        var i: usize = 0;
        while (std.ascii.findIgnoreCasePos(all, i, "content-disposition:")) |at| {
            i = at + 20;
            var buf: [600]u8 = undefined;
            if (at > 0 and all[at - 1] != '\n') continue;
            const v = header(all[at..@min(all.len, at + 2000)], "Content-Disposition", &buf) orelse continue;
            const name = param(v, "filename") orelse continue;
            var out: [600]u8 = undefined;
            if (m.names == 100) return;
            m.names += 1;
            try m.doc.begin(.list_item);
            try m.doc.put("Attachment: ");
            try m.doc.put(words(name, &out));
            try m.doc.end(.list_item, 0);
        }
    }
};

/// Whether a text begins as a message does.
pub fn looksLikeMail(s: []const u8) bool {
    const p = split(s[0..@min(s.len, 64 << 10)]);
    var buf: [2000]u8 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "From", "Subject", "Date", "Message-ID", "MIME-Version", "Content-Type" }) |h| n += @intFromBool(header(p.headers, h, &buf) != null);
    return n >= 2;
}

pub fn readMail(s: []const u8, work: []u8, doc: *Doc) Error!void {
    const p = split(s);
    var raw: [4000]u8 = undefined;
    var out: [4000]u8 = undefined;
    if (header(p.headers, "Subject", &raw)) |v| {
        const subject = words(v, &out);
        if (subject.len > 0) {
            doc.setTitle(subject);
            try doc.begin(.heading);
            try doc.put(subject);
            try doc.end(.heading, 1);
        }
    }
    for ([_][]const u8{ "From", "To", "Cc", "Date" }) |h| if (header(p.headers, h, &raw)) |v| {
        try doc.begin(.list_item);
        try doc.put(h);
        try doc.put(": ");
        try doc.put(words(v, &out));
        try doc.end(.list_item, 0);
    };
    var m: Mail = .{ .doc = doc, .work = work };
    try m.part(p, 0, true);
    if (!m.done) try m.part(p, 0, false);
    try m.attached(p.body);
}

// ── Tests ──

const testing = std.testing;
const T = struct {
    var s: document.Storage(1 << 16, 256, 16) = undefined;
    var work: [1 << 16]u8 = undefined;
    var file: [1 << 16]u8 = undefined;
    fn pack(parts: []const [2][]const u8) ![]const u8 {
        var w: zip.Writer = .{ .buf = &file };
        for (parts) |p| try w.add(p[0], p[1]);
        return w.finish();
    }
};

test "epub: pages in the order of the book" {
    const container = "<container><rootfiles><rootfile full-path=\"OEBPS/book.opf\"/></rootfiles></container>";
    const opf = "<package><metadata><dc:title>A &amp; B</dc:title></metadata><manifest><item id=\"b\" href=\"two%20b.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"a\" href=\"../one.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"c\" href=\"x.css\" media-type=\"text/css\"/></manifest><spine><itemref idref=\"a\"/><itemref idref=\"c\"/><itemref idref=\"b\"/></spine></package>";
    const parts = [_][2][]const u8{ .{ "mimetype", "application/epub+zip" }, .{ "META-INF/container.xml", container }, .{ "OEBPS/book.opf", opf }, .{ "OEBPS/two b.xhtml", "<html><head><title>x</title></head><body><h1>Second</h1><p>Two.</p></body></html>" }, .{ "one.xhtml", "<html><body><h1>First</h1><p>One.</p></body></html>" } };
    var a = try zip.Archive.open(try T.pack(&parts), 1 << 20);
    try testing.expectEqual(Kind.epub, kindOf(&a).?);
    var d = Doc.init(T.s.memory());
    try read(.epub, &a, &T.work, &d);
    try testing.expectEqualStrings("First\n\nOne.\n\nSecond\n\nTwo.", d.text());
    try testing.expectEqualStrings("A & B", d.title());
    const locked = [_][2][]const u8{ parts[1], parts[2], parts[4], .{ "META-INF/encryption.xml", "<e><CipherReference URI=\"one.xhtml\"/></e>" } };
    a = try zip.Archive.open(try T.pack(&locked), 1 << 20);
    d = Doc.init(T.s.memory());
    try testing.expectError(error.Encrypted, read(.epub, &a, &T.work, &d));
}

test "opendocument: text, sheets and slides" {
    const text = "<office:document-content><office:body><office:text><text:tracked-changes><text:p>old</text:p></text:tracked-changes><text:h text:outline-level=\"2\">Head</text:h><text:p>One<text:s text:c=\"2\"/>two<text:line-break/>three &amp; four<text:note><text:note-citation>1</text:note-citation><text:note-body><text:p>a note</text:p></text:note-body></text:note></text:p><text:list><text:list-item><text:p>item</text:p></text:list-item></text:list><table:table><table:table-row><table:table-cell><text:p>a</text:p></table:table-cell><table:table-cell/><table:table-cell><text:p>c</text:p><text:p>d</text:p></table:table-cell></table:table-row></table:table></office:text></office:body></office:document-content>";
    var a = try zip.Archive.open(try T.pack(&.{ .{ "mimetype", "application/vnd.oasis.opendocument.text" }, .{ "content.xml", text } }), 1 << 20);
    var d = Doc.init(T.s.memory());
    try testing.expectEqual(Kind.odt, kindOf(&a).?);
    try read(.odt, &a, &T.work, &d);
    try testing.expectEqualStrings("Head\n\nOne  two\nthree & four a note\n\nitem\n\na |  | c d", d.text());
    try testing.expectEqual(document.Kind.list_item, d.blocks()[2].kind);
    const sheet = "<x><table:table table:name=\"Money\"><table:table-row><table:table-cell><text:p>5</text:p></table:table-cell><table:table-cell table:number-columns-repeated=\"1000\"/></table:table-row></table:table><table:table table:name=\"Two\"><table:table-row><table:table-cell table:number-columns-repeated=\"2\"/><table:table-cell><text:p>z</text:p></table:table-cell></table:table-row></table:table></x>";
    a = try zip.Archive.open(try T.pack(&.{ .{ "mimetype", "application/vnd.oasis.opendocument.spreadsheet" }, .{ "content.xml", sheet } }), 1 << 20);
    d = Doc.init(T.s.memory());
    try testing.expectEqual(Kind.ods, kindOf(&a).?);
    try read(.ods, &a, &T.work, &d);
    try testing.expectEqual(@as(usize, 2), d.pages().len);
    try testing.expectEqualStrings("Money", d.text()[d.pages()[0].name_start..d.pages()[0].name_end]);
    try testing.expect(std.mem.endsWith(u8, d.text(), "|  | z"));
    a = try zip.Archive.open(try T.pack(&.{ .{ "META-INF/manifest.xml", "<m><manifest:encryption-data/></m>" }, .{ "content.xml", "???" } }), 1 << 20);
    try testing.expectError(error.Encrypted, read(.odt, &a, &T.work, &d));
}

test "rtf: letters, tables, what is not the document's" {
    var d = Doc.init(T.s.memory());
    try readRtf("{\\rtf1\\ansi\\ansicpg1252{\\fonttbl{\\f0\\fcharset0 Arial;}{\\f1\\fcharset204 Cyr;}}{\\info{\\title My title}{\\author Me}}{\\*\\generator Nobody;}\\pard\\outlinelevel0 Head\\par\\pard Caf\\'e9 \\u8364?5 {\\f1\\'cf\\'f0} \\{x\\}\\line next\\par{\\pntext *}\\trowd\\intbl a\\cell b\\cell\\row\\pard End \\u-10179?\\u-8704?.{\\pict 00ff00}\\par}", &d);
    try testing.expectEqualStrings("Head\n\nCaf\u{e9} \u{20ac}5 \u{41f}\u{440} {x}\nnext\n\na | b\n\nEnd \u{1f600}.", d.text());
    try testing.expectEqualStrings("My title", d.title());
    try testing.expectEqual(document.Kind.heading, d.blocks()[0].kind);
    try testing.expectEqual(document.Kind.table_row, d.blocks()[2].kind);
}

test "mail: the plain text, the names of what came along" {
    const mail = "From: =?utf-8?B?SsO8cmdlbg==?= <j@example.com>\r\nSubject: =?iso-8859-1?Q?Caf=E9_at?=\r\n =?utf-8?Q?_noon?=\r\nContent-Type: multipart/mixed; boundary=\"XX\"\r\n\r\n--XX\r\nContent-Type: multipart/alternative; boundary=YY\r\n\r\n--YY\r\nContent-Type: text/html\r\n\r\n<p>page</p>\r\n--YY\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nHi =E2=82=AC5, a long=\r\n line\r\n\r\n> before\r\n--YY--\r\n--XX\r\nContent-Disposition: attachment; filename=\"plan.pdf\"\r\nContent-Type: application/pdf\r\n\r\nJVBERi0=\r\n--XX--\r\n";
    var d = Doc.init(T.s.memory());
    try testing.expect(looksLikeMail(mail) and !looksLikeMail("Dear all:\n\nhello"));
    try readMail(mail, &T.work, &d);
    try testing.expectEqualStrings("Caf\u{e9} at noon\n\nFrom: J\u{fc}rgen <j@example.com>\n\nHi \u{20ac}5, a long line\n\nbefore\n\nAttachment: plan.pdf", d.text());
    d = Doc.init(T.s.memory());
    try readMail("Subject: x\nContent-Type: text/html\nContent-Transfer-Encoding: base64\n\nPGgxPkhpPC9oMT4=", &T.work, &d);
    try testing.expectEqualStrings("x\n\nHi", d.text());
}

test "broken books, texts and mails do no harm" {
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    const seeds = [_][]const u8{ "{\\rtf1\\ansi{\\fonttbl{\\f1\\fcharset204 C;}}\\u8364?\\'e9\\trowd\\intbl a\\cell\\row{\\*\\x y}\\bin4 abcd\\par}", "From: a\nSubject: =?utf-8?B?SsO8?=\nContent-Type: multipart/mixed; boundary=X\n\n--X\n\nhi\n--X\nContent-Type: text/plain\n\nyo\n--X--\n" };
    for (0..4000) |k| {
        var buf: [400]u8 = undefined;
        const seed = seeds[k % seeds.len];
        @memcpy(buf[0..seed.len], seed);
        for (0..1 + k % 7) |_| buf[rnd.uintLessThan(usize, seed.len)] = "{}\\'u9-?=\n:;"[rnd.uintLessThan(usize, 12)];
        var d = Doc.init(T.s.memory());
        const s = buf[0 .. 1 + rnd.uintLessThan(usize, seed.len)];
        (if (k % 2 == 0) readRtf(s, &d) else readMail(s, &T.work, &d)) catch {};
        try testing.expect(d.len <= T.s.text.len);
    }
}
