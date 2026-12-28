//! Text of Word, PowerPoint and Excel files of the 2007 kind (DOCX, PPTX,
//! XLSX and their macro and template variants; macros are never looked at).
//! Headings, lists, tables, foot- and endnotes, speaker notes, sheets with
//! dates as dates. Text marked as deleted and hidden fallbacks are left out.
const std = @import("std");
const zip = @import("zip.sig");
const xml = @import("xml.sig");
const document = @import("doc.sig");

const Doc = document.Doc;

pub const Error = zip.Error || document.Error || error{ MissingPart, TooManyStrings };

pub const Kind = enum { docx, pptx, xlsx };

pub fn kindOf(a: *const zip.Archive) ?Kind {
    if (a.find("word/document.xml") != null) return .docx;
    if (a.find("ppt/presentation.xml") != null) return .pptx;
    if (a.find("xl/workbook.xml") != null) return .xlsx;
    return null;
}

/// `work` holds unpacked parts; as large as the largest file inside, for
/// sheets that and the shared strings.
pub fn read(kind: Kind, a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    if (a.find("docProps/core.xml")) |e| if (a.extract(e, work)) |core| {
        var r: xml.Reader = .{ .s = core };
        while (r.next()) |ev| if (ev == .start and std.mem.eql(u8, ev.start.name, "title")) {
            const t = r.next() orelse break;
            var buf: [512]u8 = undefined;
            if (t == .text) if (xml.plain(t.text.raw, &buf)) |s| doc.setTitle(s);
            break;
        };
    } else |err| switch (err) {
        error.ZipDamaged => doc.notes.damaged_parts = true,
        else => |e2| return e2,
    };
    switch (kind) {
        .docx => try readWord(a, work, doc),
        .pptx => try readSlides(a, work, doc),
        .xlsx => try readSheets(a, work, doc),
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn putRaw(doc: *Doc, raw: []const u8, literal: bool) document.Error!void {
    var t: xml.Text = .{ .s = raw, .literal = literal };
    while (t.next()) |p| switch (p) {
        .bytes => |b| try doc.put(b),
        .cp => |cp| try doc.putCodepoint(cp),
    };
}

// ── Word ──

const Styles = struct {
    ids: [96][]const u8 = undefined,
    levels: [96]u8 = undefined,
    n: usize = 0,

    fn levelOf(s: *const Styles, id: []const u8) u8 {
        for (s.ids[0..s.n], s.levels[0..s.n]) |x, l| if (eq(x, id)) return l;
        return 0;
    }

    fn load(s: *Styles, text: []const u8) void {
        var r: xml.Reader = .{ .s = text };
        var id: []const u8 = "";
        while (r.next()) |ev| {
            if (ev != .start) continue;
            const e = ev.start;
            if (eq(e.name, "style")) {
                id = xml.attr(e.attrs, "styleId") orelse "";
                continue;
            }
            const v = xml.attr(e.attrs, "val") orelse continue;
            var level: u8 = 0;
            if (eq(e.name, "name")) {
                if (std.ascii.startsWithIgnoreCase(v, "heading ")) level = std.fmt.parseInt(u8, v[8..], 10) catch 0;
                if (std.ascii.eqlIgnoreCase(v, "title")) level = 1;
            } else if (eq(e.name, "outlineLvl")) {
                level = (std.fmt.parseInt(u8, v, 10) catch 9) +| 1;
            } else if (eq(e.name, "basedOn")) level = s.levelOf(v);
            if (level == 0 or level > 9 or id.len == 0) continue;
            for (s.ids[0..s.n], s.levels[0..s.n]) |x, *l| {
                if (eq(x, id)) {
                    l.* = level;
                    break;
                }
            } else if (s.n < s.ids.len) {
                s.ids[s.n] = id;
                s.levels[s.n] = level;
                s.n += 1;
            }
        }
    }
};

fn readWord(a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    var styles: Styles = .{};
    var used: usize = 0;
    if (a.find("word/styles.xml")) |e| {
        const s = a.extract(e, work) catch |err| switch (err) {
            error.ZipDamaged => blk: {
                doc.notes.damaged_parts = true;
                break :blk "";
            },
            else => return err,
        };
        used = s.len;
        styles.load(s);
    }
    const main = try a.extract(a.find("word/document.xml") orelse return error.MissingPart, work[used..]);
    try readWordPart(main, &styles, doc, .paragraph);
    for ([_][]const u8{ "word/footnotes.xml", "word/endnotes.xml" }) |name| {
        const e = a.find(name) orelse continue;
        const part = a.extract(e, work[used..]) catch |err| switch (err) {
            error.ZipDamaged => {
                doc.notes.damaged_parts = true;
                continue;
            },
            else => return err,
        };
        doc.resetSections();
        try readWordPart(part, &styles, doc, .note);
    }
}

fn readWordPart(text: []const u8, styles: *const Styles, doc: *Doc, plain_kind: document.Kind) Error!void {
    var r: xml.Reader = .{ .s = text };
    var tables: usize = 0;
    var open = false;
    var row_cells: usize = 0;
    var level: u8 = 0;
    var list = false;
    var in_text = false;
    while (r.next()) |ev| switch (ev) {
        .start => |e| {
            const n = e.name;
            if (e.closed) {
                if (eq(n, "tab") and open) try doc.put("\t");
                if ((eq(n, "br") or eq(n, "cr")) and open) try doc.put(if (tables > 0) " " else "\n");
                if (eq(n, "noBreakHyphen") and open) try doc.put("-");
                if (eq(n, "numPr")) list = true;
                if (eq(n, "pStyle")) level = styles.levelOf(xml.attr(e.attrs, "val") orelse "");
                if (eq(n, "outlineLvl")) level = outline(e.attrs);
                continue;
            }
            // The same drawing a second time for old programs, deleted text.
            if (eq(n, "Fallback") or eq(n, "del") or eq(n, "moveFrom")) {
                r.skip(n);
            } else if (eq(n, "tbl")) {
                if (tables == 0 and open) {
                    try doc.end(plain_kind, 0);
                    open = false;
                }
                tables += 1;
            } else if (eq(n, "tr")) {
                if (tables == 1) {
                    try doc.begin(.table_row);
                    open = true;
                    row_cells = 0;
                }
            } else if (eq(n, "tc")) {
                if (tables == 1) {
                    if (row_cells > 0) try doc.cell();
                    row_cells += 1;
                }
            } else if (eq(n, "p")) {
                if (tables == 0) {
                    // A text box within a paragraph: its text goes on in it.
                    if (!open) {
                        try doc.begin(plain_kind);
                        level = 0;
                        list = false;
                        open = true;
                    } else try doc.space();
                } else if (open) try doc.space();
            } else if (eq(n, "numPr")) {
                list = true;
            } else if (eq(n, "t")) {
                in_text = true;
            }
        },
        .text => |t| if (in_text and open) try putRaw(doc, t.raw, t.literal),
        .end => |n| {
            if (eq(n, "t")) {
                in_text = false;
            } else if (eq(n, "p") and tables == 0 and open) {
                const kind: document.Kind = if (level > 0) .heading else if (list) .list_item else plain_kind;
                try doc.end(kind, level);
                open = false;
            } else if (eq(n, "tr") and tables == 1) {
                try doc.end(.table_row, 0);
                open = false;
            } else if (eq(n, "tbl")) tables -|= 1;
        },
    };
    if (open) try doc.end(plain_kind, 0);
}

fn outline(attrs: []const u8) u8 {
    const v = std.fmt.parseInt(u8, xml.attr(attrs, "val") orelse "9", 10) catch 9;
    return if (v < 9) v + 1 else 0;
}

// ── Parts that point to parts ──

/// The path a relation leads to, from the folder of the part that has it.
fn target(rels: []const u8, id: []const u8, kind: []const u8, folder: []const u8, out: []u8) ?[]const u8 {
    var r: xml.Reader = .{ .s = rels };
    while (r.next()) |ev| {
        if (ev != .start or !eq(ev.start.name, "Relationship")) continue;
        const at = ev.start.attrs;
        if (id.len > 0 and !eq(xml.attr(at, "Id") orelse "", id)) continue;
        if (kind.len > 0 and !std.mem.endsWith(u8, xml.attr(at, "Type") orelse "", kind)) continue;
        var t = xml.attr(at, "Target") orelse continue;
        if (std.mem.startsWith(u8, t, "/")) return copy(out, "", t[1..]);
        var base = folder;
        while (std.mem.startsWith(u8, t, "../")) {
            t = t[3..];
            const up = std.mem.findScalarLast(u8, base[0..base.len -| 1], '/');
            base = if (up) |u| base[0 .. u + 1] else "";
        }
        return copy(out, base, t);
    }
    return null;
}

fn copy(out: []u8, a: []const u8, b: []const u8) ?[]const u8 {
    if (a.len + b.len > out.len) return null;
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..][0..b.len], b);
    return out[0 .. a.len + b.len];
}

/// "ppt/slides/slide1.xml" to "ppt/slides/_rels/slide1.xml.rels".
fn relsOf(path: []const u8, out: []u8) ?[]const u8 {
    const slash = if (std.mem.findScalarLast(u8, path, '/')) |s| s + 1 else 0;
    return std.fmt.bufPrint(out, "{s}_rels/{s}.rels", .{ path[0..slash], path[slash..] }) catch null;
}

// ── PowerPoint ──

fn readSlides(a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    doc.unit = .slide;
    const list = try a.extract(a.find("ppt/presentation.xml") orelse return error.MissingPart, work);
    const rels = try a.extract(a.find("ppt/_rels/presentation.xml.rels") orelse return error.MissingPart, work[list.len..]);
    const free = work[list.len + rels.len ..];
    var r: xml.Reader = .{ .s = list };
    while (r.next()) |ev| {
        if (ev != .start or !eq(ev.start.name, "sldId")) continue;
        // Two attributes end in "id"; the relation is the one with a prefix.
        const id = relationId(ev.start.attrs) orelse continue;
        var path_buf: [512]u8 = undefined;
        const path = target(rels, id, "", "ppt/", &path_buf) orelse continue;
        try doc.beginPage();
        doc.resetSections();
        readSlide(a, path, free, doc) catch |err| switch (err) {
            error.ZipDamaged, error.MissingPart => {
                doc.endPage(.damaged);
                doc.notes.damaged_parts = true;
                continue;
            },
            else => return err,
        };
        const p = doc.pages()[doc.page_count - 1];
        doc.endPage(if (doc.len == p.start) .empty else .text);
    }
}

fn relationId(attrs: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.findPos(u8, attrs, i, ":id")) |at| {
        i = at + 3;
        const v = xml.attr(attrs[at + 1 ..], "id") orelse return null;
        return v;
    }
    return null;
}

fn readSlide(a: *zip.Archive, path: []const u8, work: []u8, doc: *Doc) Error!void {
    const text = try a.extract(a.find(path) orelse return error.MissingPart, work);
    try readDrawing(text, doc, false);
    var rels_buf: [600]u8 = undefined;
    const rels_path = relsOf(path, &rels_buf) orelse return;
    const rels = try a.extract(a.find(rels_path) orelse return, work);
    var note_buf: [512]u8 = undefined;
    const folder = path[0 .. (std.mem.findScalarLast(u8, path, '/') orelse return) + 1];
    const note = target(rels, "", "/notesSlide", folder, &note_buf) orelse return;
    const notes = try a.extract(a.find(note) orelse return, work);
    try readDrawing(notes, doc, true);
}

fn readDrawing(text: []const u8, doc: *Doc, notes: bool) Error!void {
    var r: xml.Reader = .{ .s = text };
    var role: enum { other, title, skip } = .other;
    var in_text = false;
    var open = false;
    var row = false;
    var cells: usize = 0;
    while (r.next()) |ev| switch (ev) {
        .start => |e| {
            const n = e.name;
            if (eq(n, "Fallback") and !e.closed) {
                r.skip(n);
            } else if (eq(n, "sp")) {
                role = if (notes) .skip else .other;
            } else if (eq(n, "ph")) {
                const t = xml.attr(e.attrs, "type") orelse "";
                if (eq(t, "title") or eq(t, "ctrTitle")) role = .title;
                // Of a notes page only the notes; slide numbers never.
                if (notes) role = if (eq(t, "body")) .other else .skip;
                if (eq(t, "sldNum") or eq(t, "dt") or eq(t, "ftr")) role = .skip;
            } else if (e.closed) {
                if (eq(n, "br") and open) try doc.put(if (row or role == .title) " " else "\n");
            } else if (eq(n, "tr")) {
                try doc.begin(.table_row);
                row = true;
                open = true;
                cells = 0;
            } else if (eq(n, "tc")) {
                if (cells > 0) try doc.cell();
                cells += 1;
            } else if (eq(n, "p") and role != .skip) {
                if (row) {
                    try doc.space();
                } else {
                    try doc.begin(if (notes) .note else .paragraph);
                    open = true;
                }
            } else if (eq(n, "t")) in_text = true;
        },
        .text => |t| if (in_text and open and role != .skip) try putRaw(doc, t.raw, t.literal),
        .end => |n| {
            if (eq(n, "t")) in_text = false;
            if (eq(n, "p") and open and !row) {
                try doc.end(if (notes) .note else if (role == .title) .heading else .paragraph, 1);
                open = false;
            }
            if (eq(n, "tr") and row) {
                try doc.end(.table_row, 0);
                row = false;
                open = false;
            }
        },
    };
    if (open) try doc.end(.paragraph, 0);
}

// ── Excel ──

/// Where each shared string starts in the unpacked part.
const max_strings = 1 << 20;

fn readSheets(a: *zip.Archive, work: []u8, doc: *Doc) Error!void {
    doc.unit = .sheet;
    const book = try a.extract(a.find("xl/workbook.xml") orelse return error.MissingPart, work);
    const rels = try a.extract(a.find("xl/_rels/workbook.xml.rels") orelse return error.MissingPart, work[book.len..]);
    var used = book.len + rels.len;
    var dates: std.StaticBitSet(4096) = .empty;
    if (a.find("xl/styles.xml")) |e| if (a.extract(e, work[used..])) |s| readFormats(s, &dates) else |err| switch (err) {
        error.ZipDamaged => doc.notes.damaged_parts = true,
        else => return err,
    };
    // The strings, then a table of where each begins.
    var strings: []const u8 = "";
    var starts: []align(1) const u32 = &.{};
    if (a.find("xl/sharedStrings.xml")) |e| {
        strings = try a.extract(e, work[used..]);
        used += strings.len;
        const room = work[used..];
        const cap: usize = @min(room.len / 4, max_strings);
        const table = std.mem.bytesAsSlice(u32, room[0 .. cap * 4]);
        var n: usize = 0;
        var r: xml.Reader = .{ .s = strings };
        while (r.next()) |ev| if (ev == .start and eq(ev.start.name, "si")) {
            if (n == cap) return error.TooManyStrings;
            table[n] = @intCast(r.i);
            n += 1;
        };
        starts = table[0..n];
        used += n * 4;
    }
    var since_1904 = false;
    var r: xml.Reader = .{ .s = book };
    while (r.next()) |ev| {
        if (ev != .start) continue;
        if (eq(ev.start.name, "workbookPr")) {
            const v = xml.attr(ev.start.attrs, "date1904") orelse "0";
            since_1904 = eq(v, "1") or eq(v, "true");
        }
        if (!eq(ev.start.name, "sheet")) continue;
        const id = relationId(ev.start.attrs) orelse continue;
        var path_buf: [512]u8 = undefined;
        const path = target(rels, id, "", "xl/", &path_buf) orelse continue;
        const part = a.find(path) orelse continue;
        try doc.beginPage();
        doc.resetSections();
        const page = &doc.mem.pages[doc.page_count - 1];
        try doc.begin(.heading);
        page.name_start = @intCast(doc.len);
        try putRaw(doc, xml.attr(ev.start.attrs, "name") orelse "", false);
        page.name_end = @intCast(doc.len);
        try doc.end(.heading, 1);
        const sheet = a.extract(part, work[used..]) catch |err| switch (err) {
            error.ZipDamaged => {
                doc.notes.damaged_parts = true;
                doc.endPage(.damaged);
                continue;
            },
            else => return err,
        };
        const before = doc.block_count;
        try readCells(sheet, strings, starts, &dates, since_1904, doc);
        doc.endPage(if (doc.block_count == before) .empty else .text);
    }
}

fn readCells(sheet: []const u8, strings: []const u8, starts: []align(1) const u32, dates: *const std.StaticBitSet(4096), since_1904: bool, doc: *Doc) Error!void {
    var r: xml.Reader = .{ .s = sheet };
    var open = false;
    var any = false;
    var column: usize = 0;
    var last: usize = 0;
    var kind: enum { number, shared, text, boolean } = .number;
    var date = false;
    var take = false;
    while (r.next()) |ev| switch (ev) {
        .start => |e| {
            if (e.closed) continue;
            if (eq(e.name, "row")) {
                try doc.begin(.table_row);
                open = true;
                any = false;
                last = 0;
                column = 0;
            } else if (eq(e.name, "c") and open) {
                column = columnOf(xml.attr(e.attrs, "r") orelse "") orelse (column + 1);
                const t = xml.attr(e.attrs, "t") orelse "n";
                kind = if (eq(t, "s")) .shared else if (eq(t, "b")) .boolean else if (eq(t, "n")) .number else .text;
                const style = std.fmt.parseInt(usize, xml.attr(e.attrs, "s") orelse "0", 10) catch 0;
                date = style < 4096 and dates.isSet(style);
            } else if (eq(e.name, "v") or eq(e.name, "t")) take = true;
        },
        .end => |n| {
            if (eq(n, "v") or eq(n, "t")) take = false;
            if (eq(n, "row") and open) {
                try doc.end(.table_row, 0);
                open = false;
            }
        },
        .text => |t| {
            if (!take or !open) continue;
            if (any and column == last) {
                // More of the same cell.
            } else {
                // Empty cells between show as empty places, within reason.
                const gap = if (column > last) column - last else 1;
                if (any) for (0..@min(gap, 16)) |_| try doc.put(" | ");
                last = column;
                any = true;
            }
            switch (kind) {
                .text => try putRaw(doc, t.raw, t.literal),
                .boolean => try doc.put(if (eq(t.raw, "1")) "TRUE" else "FALSE"),
                .number => {
                    const x = std.fmt.parseFloat(f64, t.raw) catch {
                        try putRaw(doc, t.raw, t.literal);
                        continue;
                    };
                    var buf: [40]u8 = undefined;
                    if (date) if (dateText(x, since_1904, &buf)) |s| {
                        try doc.put(s);
                        continue;
                    };
                    try doc.put(shortNumber(x, t.raw, &buf));
                },
                .shared => {
                    const i = std.fmt.parseInt(usize, t.raw, 10) catch continue;
                    if (i >= starts.len) {
                        doc.notes.damaged_parts = true;
                        continue;
                    }
                    var s: xml.Reader = .{ .s = strings, .i = starts[i] };
                    var in_text = false;
                    while (s.next()) |x| switch (x) {
                        .start => |e| {
                            if (eq(e.name, "si")) break;
                            // Reading aids of Japanese are no text.
                            if (eq(e.name, "rPh") and !e.closed) s.skip("rPh");
                            in_text = eq(e.name, "t") and !e.closed;
                        },
                        .end => |n| {
                            if (eq(n, "si")) break;
                            in_text = false;
                        },
                        .text => |y| if (in_text) try putRaw(doc, y.raw, y.literal),
                    };
                },
            }
        },
    };
    if (open) try doc.end(.table_row, 0);
}

/// "BC12" is column 55.
fn columnOf(ref: []const u8) ?usize {
    var n: usize = 0;
    for (ref, 0..) |c, i| {
        if (!std.ascii.isAlphabetic(c)) return if (i == 0) null else n;
        if (i == 4) return null;
        n = n * 26 + std.ascii.toUpper(c) - 'A' + 1;
    }
    return null;
}

/// Sums are stored with all their digits: 0.30000000000000004.
fn shortNumber(x: f64, raw: []const u8, buf: []u8) []const u8 {
    if (raw.len < 17) return raw;
    const a = @abs(x);
    if (a >= 1e15 or a < 1e-4) return raw;
    const digits: u8 = @intFromFloat(@floor(std.math.log10(a)) + 5);
    const s = std.fmt.bufPrint(buf, "{d:.[1]}", .{ x, 19 - digits }) catch return raw;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
}

fn dateText(serial: f64, since_1904: bool, buf: []u8) ?[]const u8 {
    if (!(serial >= 0 and serial < 2_958_466)) return null;
    const whole = @floor(serial);
    var secs: u32 = @round((serial - whole) * 86400);
    var days: i64 = @trunc(whole);
    if (secs == 86400) {
        secs = 0;
        days += 1;
    }
    var w: std.Io.Writer = .fixed(buf);
    if (days > 0 or secs == 0) {
        // Day 60 of the 1900 count is a 29 February that never was.
        const unix = if (since_1904) days - 24107 else if (days < 60) days - 25568 else days - 25569;
        const z = unix + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
        const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
        const mp = @divFloor(5 * doy + 2, 153);
        const m = if (mp < 10) mp + 3 else mp - 9;
        const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
        const d = doy - @divFloor(153 * mp + 2, 5) + 1;
        w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(y)), @as(u32, @intCast(m)), @as(u32, @intCast(d)) }) catch return null;
        if (secs != 0) w.writeAll(" ") catch return null;
    }
    if (secs != 0) w.print("{d:0>2}:{d:0>2}", .{ secs / 3600, (secs / 60) % 60 }) catch return null;
    if (secs % 60 != 0) w.print(":{d:0>2}", .{secs % 60}) catch return null;
    return w.buffered();
}

/// Which cell formats show a date or a time.
fn readFormats(styles: []const u8, dates: *std.StaticBitSet(4096)) void {
    var custom: [512]u32 = undefined;
    var n: usize = 0;
    var r: xml.Reader = .{ .s = styles };
    var in_cells = false;
    var index: usize = 0;
    while (r.next()) |ev| switch (ev) {
        .start => |e| {
            if (eq(e.name, "numFmt")) {
                const id = std.fmt.parseInt(u32, xml.attr(e.attrs, "numFmtId") orelse "", 10) catch continue;
                var code: [512]u8 = undefined;
                if (n < custom.len and showsDate(xml.plain(xml.attr(e.attrs, "formatCode") orelse "", &code) orelse "")) {
                    custom[n] = id;
                    n += 1;
                }
            } else if (eq(e.name, "cellXfs")) {
                in_cells = true;
            } else if (in_cells and eq(e.name, "xf")) {
                const id = std.fmt.parseInt(u32, xml.attr(e.attrs, "numFmtId") orelse "0", 10) catch 0;
                const is = (id >= 14 and id <= 22) or (id >= 45 and id <= 47) or std.mem.findScalar(u32, custom[0..n], id) != null;
                if (is and index < 4096) dates.set(index);
                index += 1;
            }
        },
        .end => |name| if (eq(name, "cellXfs")) {
            in_cells = false;
        },
        .text => {},
    };
}

fn showsDate(code: []const u8) bool {
    var i: usize = 0;
    while (i < code.len) : (i += 1) switch (code[i]) {
        // Quoted text, colours and countries in brackets, escapes.
        '"' => i = std.mem.findScalarPos(u8, code, i + 1, '"') orelse return false,
        '[' => i = std.mem.findScalarPos(u8, code, i + 1, ']') orelse return false,
        '\\', '_', '*' => i += 1,
        'y', 'Y', 'd', 'D', 'h', 'H', 'm', 'M', 's', 'S' => return true,
        ';' => return false,
        else => {},
    };
    return false;
}

test "office: dates and numbers" {
    const testing = std.testing;
    var buf: [40]u8 = undefined;
    try testing.expectEqualStrings("2024-02-29", dateText(45351, false, &buf).?);
    try testing.expectEqualStrings("1900-01-01", dateText(1, false, &buf).?);
    try testing.expectEqualStrings("1904-01-02", dateText(1, true, &buf).?);
    try testing.expectEqualStrings("2024-02-29 18:00", dateText(45351.75, false, &buf).?);
    try testing.expectEqualStrings("0.3", shortNumber(0.30000000000000004, "0.30000000000000004", &buf));
    try testing.expectEqual(@as(?usize, 55), columnOf("BC12"));
    try testing.expect(showsDate("[$-409]d\\-mmm\\-yy;@"));
    try testing.expect(!showsDate("#,##0.00\" days\""));
}
