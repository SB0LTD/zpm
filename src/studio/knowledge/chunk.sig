//! Cutting a document into passages for search and for the model. A passage
//! is one stretch of the document's text, so a citation is a pair of
//! positions. Cuts fall between blocks where they can, then between
//! sentences, then between words; a new heading of the upper levels starts a
//! new passage, and a passage repeats the end of the one before it.
const std = @import("std");
const document = @import("doc.sig");

pub const Options = struct {
    /// Bytes: about four a token, for Latin and Hebrew alike.
    max: u32 = 2000,
    /// Passages shorter than this go on past a page or a heading.
    min: u32 = 500,
    overlap: u32 = 240,

    fn sane(o: Options) Options {
        const max = @max(o.max, 64);
        return .{ .max = max, .min = @min(o.min, max / 2), .overlap = @min(o.overlap, max / 4) };
    }
};

pub const Chunk = extern struct {
    start: u32,
    end: u32,
    /// First and last page, as indexes, or `doc.none`.
    page: u32,
    last_page: u32,
    /// The heading it stands under, a block index or `doc.none`.
    section: u32,
};

pub const Error = error{TooManyChunks};

/// Fills `out`; the passages together hold all text that is in a block.
pub fn split(d: *const document.Doc, options: Options, out: []Chunk) Error![]Chunk {
    const o = options.sane();
    const text = d.text();
    const blocks = d.blocks();
    var n: usize = 0;
    var i: usize = 0;
    // The passage being made: from `start` through the end of a block.
    var start: ?u32 = null;
    var end: u32 = 0;
    var first: usize = 0;
    while (i < blocks.len) : (i += 1) {
        const b = blocks[i];
        if (start) |s| {
            const size = b.end - s;
            const heading = b.kind == .heading and b.level <= 3;
            const turn = b.page != blocks[i - 1].page;
            // Do not leave a heading alone at the end of a passage.
            const after_heading = blocks[i - 1].kind == .heading;
            const whole = end - s;
            const cut = size > o.max or (!after_heading and whole >= o.min and (heading or turn));
            if (cut and !(after_heading and i - 1 == first)) {
                // Take headings right before the cut along to the next one.
                var keep = i;
                while (keep > first + 1 and blocks[keep - 1].kind == .heading) keep -= 1;
                try add(out, &n, d, s, blocks[keep - 1].end, first, keep - 1);
                const fresh = heading or keep != i or blocks[keep].kind == .table_row;
                start = if (fresh) blocks[keep].start else overlapped(text, s, blocks[keep - 1].end, o.overlap, blocks[keep].start);
                first = keep;
                if (b.end - start.? > o.max) start = blocks[keep].start;
            }
        } else {
            start = b.start;
            first = i;
        }
        end = b.end;
        // A block too long for one passage is cut inside.
        while (end - start.? > o.max) {
            const s = start.?;
            const at = cutAt(text, s, s + o.max, s + o.max / 2);
            try add(out, &n, d, s, at, first, i);
            const go = overlapped(text, s, at, o.overlap, skipBlank(text, at, end));
            start = if (go > s) go else at;
            first = i;
        }
    }
    if (start) |s| if (end > s) try add(out, &n, d, s, end, first, blocks.len - 1);
    return out[0..n];
}

fn add(out: []Chunk, n: *usize, d: *const document.Doc, start: u32, end: u32, first: usize, last: usize) Error!void {
    const text = d.text();
    var e = end;
    while (e > start and std.ascii.isWhitespace(text[e - 1])) e -= 1;
    var s = start;
    while (s < e and std.ascii.isWhitespace(text[s])) s += 1;
    if (s == e) return;
    if (n.* == out.len) return error.TooManyChunks;
    const blocks = d.blocks();
    const f = blocks[first];
    out[n.*] = .{
        .start = s,
        .end = e,
        .page = pageAt(d.pages(), s) orelse f.page,
        .last_page = blocks[last].page,
        .section = if (f.kind == .heading) @intCast(first) else f.section,
    };
    n.* += 1;
}

/// The page that holds position `at`.
pub fn pageAt(pages: []const document.Page, at: u32) ?u32 {
    if (pages.len == 0) return null;
    var low: usize = 0;
    var high: usize = pages.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (pages[mid].start <= at) low = mid + 1 else high = mid;
    }
    return if (low == 0) 0 else @intCast(low - 1);
}

fn skipBlank(text: []const u8, from: u32, end: u32) u32 {
    var i = from;
    while (i < end and std.ascii.isWhitespace(text[i])) i += 1;
    return i;
}

/// The best place for a cut in (low, high]: after a paragraph, a sentence, a
/// line, a word, or at least not inside a character.
fn cutAt(text: []const u8, start: u32, high: u32, low: u32) u32 {
    var line: ?u32 = null;
    var sentence: ?u32 = null;
    var word: ?u32 = null;
    var i = high;
    while (i > low) : (i -= 1) {
        const c = text[i - 1];
        if (c == '\n') {
            if (i >= 2 and text[i - 2] == '\n') return i;
            line = line orelse i;
        }
        if (c == ' ' or c == '\n' or c == '\t') {
            word = word orelse i;
            if (sentence == null and i >= 2 and endsSentence(text[start .. i - 1])) sentence = i;
        }
    }
    if (sentence orelse line orelse word) |x| return x;
    i = high;
    while (i > start + 1 and text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

fn endsSentence(s: []const u8) bool {
    var i = s.len;
    // Quotes and brackets after the stop.
    while (i > 0 and (s[i - 1] == '"' or s[i - 1] == '\'' or s[i - 1] == ')' or s[i - 1] == ']')) i -= 1;
    if (i == 0) return false;
    const c = s[i - 1];
    if (c == '.' or c == '!' or c == '?' or c == ':') return true;
    return std.mem.endsWith(u8, s[0..i], "\u{3002}") or std.mem.endsWith(u8, s[0..i], "\u{2026}");
}

/// Where the next passage starts so that it repeats some of the last one:
/// at a sentence if one begins there, else at a word.
fn overlapped(text: []const u8, start: u32, end: u32, overlap: u32, next: u32) u32 {
    if (overlap == 0 or end - start <= overlap * 2) return next;
    const from = end - overlap;
    var word: ?u32 = null;
    var i = from;
    while (i < end) : (i += 1) {
        if (!std.ascii.isWhitespace(text[i])) continue;
        if (i + 1 >= end) break;
        if (endsSentence(text[start..i])) return skipBlank(text, i, end);
        word = word orelse skipBlank(text, i, end);
    }
    return word orelse next;
}

test "chunk: all text is covered, sizes hold, cuts are clean" {
    const testing = std.testing;
    const S = struct {
        var s: document.Storage(1 << 18, 8192, 64) = undefined;
        var chunks: [8192]Chunk = undefined;
    };
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..300) |round| {
        var d = document.Doc.init(S.s.memory());
        if (round % 3 == 0) d.unit = .page;
        for (0..r.uintLessThan(usize, 60) + 1) |b| {
            if (round % 3 == 0 and b % 9 == 0) try d.beginPage();
            const kind: document.Kind = switch (r.uintLessThan(u8, 8)) {
                0 => .heading,
                1 => .table_row,
                else => .paragraph,
            };
            try d.begin(kind);
            const words = if (kind == .heading) 3 else r.uintLessThan(usize, if (b % 7 == 0) 900 else 60) + 1;
            for (0..words) |_| {
                if (r.uintLessThan(usize, 200) == 0) for (0..300) |_| try d.put("\u{5d0}\u{5d1}");
                try d.put(([_][]const u8{ "word ", "\u{5e9}\u{5dc}\u{5d5}\u{5dd} ", "end. ", "a ", "line\n" })[r.uintLessThan(usize, 5)]);
            }
            try d.end(kind, 1 + r.uintLessThan(u8, 5));
        }
        const o: Options = .{ .max = 200 + r.uintLessThan(u32, 3000), .min = r.uintLessThan(u32, 400), .overlap = r.uintLessThan(u32, 300) };
        const got = try split(&d, o, &S.chunks);
        var covered: u32 = 0;
        for (got, 0..) |c, i| {
            try testing.expect(c.end > c.start and c.end - c.start <= o.max);
            try testing.expect(std.unicode.utf8ValidateSlice(d.text()[c.start..c.end]));
            if (i > 0) try testing.expect(c.start > got[i - 1].start and c.end > got[i - 1].end);
            // Nothing but white space between one passage and the next.
            if (c.start > covered) try testing.expect(std.mem.trim(u8, d.text()[covered..c.start], " \n\t").len == 0);
            covered = c.end;
            if (d.unit == .page) try testing.expect(c.start >= d.pages()[c.page].start);
        }
        try testing.expect(std.mem.trim(u8, d.text()[covered..], " \n\t").len == 0);
    }
}

test "chunk: headings stay with their text, sentences stay whole" {
    const testing = std.testing;
    const S = struct {
        var s: document.Storage(8192, 64, 1) = undefined;
        var chunks: [64]Chunk = undefined;
    };
    var d = document.Doc.init(S.s.memory());
    for (0..3) |_| {
        try d.begin(.heading);
        try d.put("Title");
        try d.end(.heading, 1);
        try d.begin(.paragraph);
        for (0..12) |_| try d.put("This is one sentence of the text. ");
        try d.end(.paragraph, 0);
    }
    const got = try split(&d, .{ .max = 300, .min = 100, .overlap = 60 }, &S.chunks);
    for (got) |c| {
        const t = d.text()[c.start..c.end];
        try testing.expect(std.mem.startsWith(u8, t, "Title") or std.mem.startsWith(u8, t, "This is"));
        try testing.expect(std.mem.endsWith(u8, t, "text."));
        try testing.expect(c.section != document.none);
    }
    try testing.expect(got[1].start < got[0].end);
}
