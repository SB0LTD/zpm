//! Files that are text already: Markdown, tables, JSON, code and plain text.
//! The text stays exactly as it is, so a position in the document is one in
//! the file; only the blocks are found.
const std = @import("std");
const document = @import("doc.sig");
const json = @import("json_pull");

const Doc = document.Doc;

const Line = struct { start: usize, end: usize, next: usize };

const Lines = struct {
    s: []const u8,
    i: usize = 0,

    fn next(l: *Lines) ?Line {
        if (l.i >= l.s.len) return null;
        const start = l.i;
        const nl = std.mem.findScalarPos(u8, l.s, start, '\n') orelse l.s.len;
        l.i = @min(nl + 1, l.s.len);
        var end = nl;
        if (end > start and l.s[end - 1] == '\r') end -= 1;
        return .{ .start = start, .end = end, .next = l.i };
    }
};

fn blank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\x0c").len == 0;
}

fn add(doc: *Doc, start: usize, end: usize, kind: document.Kind, level: u8) document.Error!void {
    if (end > start) try doc.mark(@intCast(start), @intCast(end), kind, level);
}

/// Paragraphs set apart by empty lines.
pub fn readText(doc: *Doc) document.Error!void {
    const s = doc.text();
    var lines: Lines = .{ .s = s };
    var start: ?usize = null;
    var end: usize = 0;
    while (lines.next()) |l| {
        if (blank(s[l.start..l.end])) {
            if (start) |a| try add(doc, a, end, .paragraph, 0);
            start = null;
        } else {
            start = start orelse l.start;
            end = l.end;
        }
    }
    if (start) |a| try add(doc, a, end, .paragraph, 0);
}

/// Blocks start where an unindented line follows an empty one, so that a
/// function stays whole; lines that only close a bracket belong above.
pub fn readCode(doc: *Doc) document.Error!void {
    const s = doc.text();
    var lines: Lines = .{ .s = s };
    var start: ?usize = null;
    var end: usize = 0;
    var gap = false;
    while (lines.next()) |l| {
        const t = s[l.start..l.end];
        if (blank(t)) {
            gap = true;
            continue;
        }
        const top = t[0] != ' ' and t[0] != '\t' and t[0] != '}' and t[0] != ')' and t[0] != ']';
        if (gap and top) if (start) |a| {
            try add(doc, a, end, .code, 0);
            start = null;
        };
        start = start orelse l.start;
        end = l.end;
        gap = false;
    }
    if (start) |a| try add(doc, a, end, .code, 0);
}

pub fn readMarkdown(doc: *Doc) document.Error!void {
    const s = doc.text();
    var lines: Lines = .{ .s = s };
    var start: ?usize = null;
    var end: usize = 0;
    var kind: document.Kind = .paragraph;
    var fence: ?struct { c: u8, n: usize } = null;
    var front = std.mem.startsWith(u8, s, "---\n") or std.mem.startsWith(u8, s, "---\r\n");
    var first = true;
    while (lines.next()) |l| {
        defer first = false;
        const line = s[l.start..l.end];
        const t = std.mem.trimStart(u8, line, " \t");
        const indent = line.len - t.len;
        if (front) {
            // Settings at the top of the file.
            if (!first and std.mem.eql(u8, std.mem.trimEnd(u8, line, " "), "---")) front = false;
            continue;
        }
        if (fence) |f| {
            end = l.end;
            const run = runOf(t, f.c);
            if (indent < 4 and run >= f.n and blank(t[run..])) {
                try add(doc, start.?, end, .code, 0);
                start = null;
                fence = null;
            }
            continue;
        }
        if (t.len == 0) {
            if (start) |a| try add(doc, a, end, kind, 0);
            start = null;
            continue;
        }
        // Lines that begin something new even without an empty line before.
        const hashes = runOf(t, '#');
        if (indent < 4 and hashes >= 1 and hashes <= 6 and (t.len == hashes or t[hashes] == ' ' or t[hashes] == '\t')) {
            if (start) |a| try add(doc, a, end, kind, 0);
            start = null;
            const body = std.mem.trimEnd(u8, std.mem.trimEnd(u8, std.mem.trim(u8, t[hashes..], " \t"), "#"), " \t");
            // The heading without its marks.
            const at = l.start + indent + hashes + (std.mem.findNone(u8, t[hashes..], " \t") orelse 0);
            try add(doc, at, at + body.len, .heading, @intCast(hashes));
            continue;
        }
        const ticks = @max(runOf(t, '`'), runOf(t, '~'));
        if (indent < 4 and ticks >= 3) {
            if (start) |a| try add(doc, a, end, kind, 0);
            start = l.start;
            end = l.end;
            fence = .{ .c = t[0], .n = ticks };
            continue;
        }
        if (start != null and kind == .paragraph and indent < 4 and (t[0] == '=' or t[0] == '-') and blank(t[runOf(t, t[0])..])) {
            // Underlined heading: the paragraph so far was one.
            try add(doc, start.?, end, .heading, if (t[0] == '=') 1 else 2);
            start = null;
            continue;
        }
        const now: document.Kind = if (t[0] == '>') .quote else if (t[0] == '|') .table_row else if (isItem(t)) .list_item else .paragraph;
        if (start) |a| {
            const goes_on = now == .paragraph or (now == kind and now == .quote);
            if (!goes_on) {
                try add(doc, a, end, kind, 0);
                start = null;
            }
        }
        if (start == null) {
            start = l.start;
            kind = now;
        }
        end = l.end;
    }
    if (start) |a| try add(doc, a, end, if (fence != null) .code else kind, 0);
}

fn runOf(t: []const u8, c: u8) usize {
    var n: usize = 0;
    while (n < t.len and t[n] == c) n += 1;
    return n;
}

fn isItem(t: []const u8) bool {
    if (t.len < 2) return false;
    if ((t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ') return true;
    var n: usize = 0;
    while (n < t.len and n < 9 and std.ascii.isDigit(t[n])) n += 1;
    return n > 0 and n + 1 < t.len and (t[n] == '.' or t[n] == ')') and t[n + 1] == ' ';
}

/// Records of a table with `sep` between fields; quoted fields may hold line
/// ends. The first record names the columns.
pub fn readTable(doc: *Doc, sep: u8) document.Error!void {
    const s = doc.text();
    var i: usize = 0;
    var start: usize = 0;
    var quoted = false;
    var fresh = true;
    var record: usize = 0;
    while (i <= s.len) : (i += 1) {
        const c = if (i < s.len) s[i] else '\n';
        if (quoted and i < s.len) {
            if (c == '"') quoted = false;
            continue;
        }
        if (quoted) doc.notes.invalid_parts = true;
        if (c == '"') {
            // A quote opens a field only at its start, or again after "".
            if (fresh or (i > 0 and s[i - 1] == '"')) quoted = true;
            fresh = false;
        } else if (c == '\n') {
            var end = i;
            if (end > start and s[end - 1] == '\r') end -= 1;
            if (!blank(s[start..end])) {
                if (record == 0) {
                    doc.header_start = @intCast(start);
                    doc.header_end = @intCast(end);
                }
                try add(doc, start, end, .table_row, 0);
                record += 1;
            }
            start = i + 1;
            fresh = true;
            quoted = false;
        } else fresh = c == sep;
    }
}

/// One value a line.
pub fn readJsonLines(doc: *Doc) document.Error!void {
    const s = doc.text();
    var lines: Lines = .{ .s = s };
    while (lines.next()) |l| {
        const t = s[l.start..l.end];
        if (blank(t)) continue;
        if (!valid(t)) doc.notes.invalid_parts = true;
        try add(doc, l.start, l.end, .code, 0);
    }
}

/// Entries of the outermost list or object as blocks; a file that is no
/// valid JSON is still text.
pub fn readJson(doc: *Doc) document.Error!void {
    const s = doc.text();
    var r = json.Reader.init(s);
    const top = r.next();
    if (!valid(s) or (top.kind != .begin_array and top.kind != .begin_object)) {
        doc.notes.invalid_parts = !valid(s);
        return readText(doc);
    }
    while (true) {
        const first = r.next();
        if (first.kind == .end_array or first.kind == .end_object or first.kind == .end) return;
        const start = if (first.kind == .string) first.start - 1 else first.start;
        const v = if (top.kind == .begin_object) r.next() else first;
        const end = r.skip(v) orelse return;
        try add(doc, start, end, .code, 0);
    }
}

fn valid(s: []const u8) bool {
    return @import("json_value.sig").valid(s);
}
