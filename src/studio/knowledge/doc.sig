//! What every reader produces: one text, the blocks it is made of, and for
//! files that have them, pages, slides or sheets. All positions are byte
//! offsets into `text`. The caller owns the memory; what does not fit is an
//! error, never a shorter document.
const std = @import("std");

pub const Kind = enum(u8) { paragraph, heading, list_item, table_row, code, quote, note, _ };

pub const none: u32 = std.math.maxInt(u32);

pub const Block = extern struct {
    start: u32,
    end: u32,
    /// Index into `pages`, or `none`.
    page: u32 = none,
    /// The heading this block stands under (for a heading, the one above it),
    /// as a block index, or `none`.
    section: u32 = none,
    kind: Kind = .paragraph,
    /// Of a heading: 1 is the highest.
    level: u8 = 0,
    unused: u16 = 0,
};

pub const PageStatus = enum(u8) {
    text,
    empty,
    /// Only a picture: needs character recognition.
    scan,
    /// Has text, but its fonts do not say which letters.
    unreadable,
    /// Read in part.
    damaged,
    _,
};

pub const Page = extern struct {
    start: u32,
    end: u32,
    status: PageStatus = .text,
    unused: [3]u8 = @splat(0),
    /// Name of a sheet or slide, within `text`; empty when none.
    name_start: u32 = 0,
    name_end: u32 = 0,
};

pub const Unit = enum(u8) { none, page, slide, sheet, _ };

/// Things the reader should know about the result.
pub const Notes = packed struct(u16) {
    /// The character set was guessed.
    guessed_encoding: bool = false,
    /// Some bytes were no characters and show as U+FFFD.
    replaced_characters: bool = false,
    /// Pages without text: only pictures.
    has_scans: bool = false,
    has_unreadable_pages: bool = false,
    damaged_parts: bool = false,
    /// Letters read with an assumed font encoding.
    guessed_letters: bool = false,
    /// JSON or a table with parts that do not follow the rules.
    invalid_parts: bool = false,
    unused: u9 = 0,
};

pub const Memory = struct { text: []u8, blocks: []Block, pages: []Page };

pub const Error = error{ TextFull, TooManyBlocks, TooManyPages };

pub const Doc = struct {
    mem: Memory,
    len: usize = 0,
    block_count: usize = 0,
    page_count: usize = 0,
    unit: Unit = .none,
    notes: Notes = .{},
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,
    /// Column names of a table file, within the text.
    header_start: u32 = 0,
    header_end: u32 = 0,
    open_start: ?u32 = null,
    /// The last heading of each level.
    above: [9]u32 = @splat(none),

    pub fn init(mem: Memory) Doc {
        return .{ .mem = mem };
    }

    pub fn text(self: *const Doc) []const u8 {
        return self.mem.text[0..self.len];
    }
    pub fn blocks(self: *const Doc) []const Block {
        return self.mem.blocks[0..self.block_count];
    }
    pub fn pages(self: *const Doc) []const Page {
        return self.mem.pages[0..self.page_count];
    }
    pub fn title(self: *const Doc) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn setTitle(self: *Doc, s: []const u8) void {
        const t = std.mem.trim(u8, s, " \t\r\n");
        var n = @min(t.len, self.title_buf.len);
        while (n > 0 and n < t.len and t[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(self.title_buf[0..n], t[0..n]);
        self.title_len = n;
    }

    // ── Building ──

    pub fn put(self: *Doc, s: []const u8) Error!void {
        if (s.len > self.mem.text.len - self.len or self.len + s.len >= none) return error.TextFull;
        @memcpy(self.mem.text[self.len..][0..s.len], s);
        self.len += s.len;
    }

    /// `s` with every run of white space as one space, none at the start of a
    /// block or after another space.
    pub fn putWords(self: *Doc, s: []const u8) Error!void {
        var i: usize = 0;
        while (i < s.len) {
            var stop = i;
            while (stop < s.len and !isBlank(s[stop])) stop += 1;
            try self.put(s[i..stop]);
            i = stop;
            while (i < s.len and isBlank(s[i])) i += 1;
            if (i > stop) try self.space();
        }
    }

    pub fn space(self: *Doc) Error!void {
        const start = self.open_start orelse return;
        if (self.len == start or isBlank(self.mem.text[self.len - 1])) return;
        try self.put(" ");
    }

    /// The line between two cells of a row.
    pub fn cell(self: *Doc) Error!void {
        const t = self.text();
        if (t.len > 1 and t[t.len - 1] == ' ' and t[t.len - 2] != '|') self.len -= 1;
        try self.put(" | ");
    }

    fn isBlank(c: u8) bool {
        return c == ' ' or c == '\n' or c == '\t' or c == '\r' or c == 12;
    }

    pub fn putCodepoint(self: *Doc, cp: u32) Error!void {
        var buf: [4]u8 = undefined;
        const ok = cp < 0x110000 and !(cp >= 0xD800 and cp < 0xE000) and cp != 0;
        const n = std.unicode.utf8Encode(if (ok) @intCast(cp) else 0xFFFD, &buf) catch unreachable;
        try self.put(buf[0..n]);
    }

    /// Start a block; blocks are set apart by an empty line, rows and items
    /// of a list by a line break.
    pub fn begin(self: *Doc, kind: Kind) Error!void {
        const close = kind == .table_row or kind == .list_item;
        const last = if (self.block_count > 0) self.mem.blocks[self.block_count - 1] else null;
        const page_start = if (self.unit != .none and self.page_count > 0) self.mem.pages[self.page_count - 1].start else 0;
        if (self.len > page_start) try self.put(if (close and last != null and last.?.kind == kind) "\n" else "\n\n");
        self.open_start = @intCast(self.len);
    }

    /// End the block; one without text leaves nothing behind.
    pub fn end(self: *Doc, kind: Kind, level: u8) Error!void {
        const start = self.open_start orelse return;
        self.open_start = null;
        while (self.len > start and isBlank(self.mem.text[self.len - 1])) self.len -= 1;
        if (self.len == start) {
            const page_start = if (self.unit != .none and self.page_count > 0) self.mem.pages[self.page_count - 1].start else 0;
            while (self.len > page_start and self.mem.text[self.len - 1] == '\n') self.len -= 1;
            return;
        }
        try self.mark(start, @intCast(self.len), kind, level);
    }

    /// Add a block over text that is already there.
    pub fn mark(self: *Doc, start: u32, stop: u32, kind: Kind, level: u8) Error!void {
        if (self.block_count == self.mem.blocks.len) return error.TooManyBlocks;
        const deep: usize = if (kind == .heading) std.math.clamp(level, 1, 9) else 10;
        var section: u32 = none;
        for (self.above[0..@min(deep - 1, 9)]) |h| if (h != none) {
            section = h;
        };
        if (kind == .heading) {
            self.above[deep - 1] = @intCast(self.block_count);
            @memset(self.above[deep..], none);
        }
        self.mem.blocks[self.block_count] = .{
            .start = start,
            .end = stop,
            .page = if (self.unit != .none and self.page_count > 0) @intCast(self.page_count - 1) else none,
            .section = section,
            .kind = kind,
            .level = if (kind == .heading) @intCast(deep) else 0,
        };
        self.block_count += 1;
    }

    pub fn beginPage(self: *Doc) Error!void {
        if (self.page_count == self.mem.pages.len) return error.TooManyPages;
        if (self.len > 0) try self.put("\n\n");
        self.mem.pages[self.page_count] = .{ .start = @intCast(self.len), .end = @intCast(self.len) };
        self.page_count += 1;
    }

    pub fn endPage(self: *Doc, status: PageStatus) void {
        const p = &self.mem.pages[self.page_count - 1];
        p.end = @intCast(self.len);
        p.status = status;
    }

    /// Forget headings, as at the start of another sheet.
    pub fn resetSections(self: *Doc) void {
        self.above = @splat(none);
    }

    // ── Reading ──

    /// The headings above a section, outermost first, joined by " > ".
    pub fn path(self: *const Doc, section: u32, out: []u8) []const u8 {
        return sectionPath(self.text(), self.blocks(), section, out);
    }
};

/// As `Doc.path`, for stored blocks. Cut at a whole character when `out` is
/// too small: this is a label, not content.
pub fn sectionPath(text: []const u8, blocks: []const Block, section: u32, out: []u8) []const u8 {
    var chain: [9]u32 = undefined;
    var n: usize = 0;
    var at = section;
    while (at < blocks.len and n < chain.len) {
        chain[n] = at;
        n += 1;
        const up = blocks[at].section;
        if (up >= at) break;
        at = up;
    }
    var len: usize = 0;
    while (n > 0) {
        n -= 1;
        const b = blocks[chain[n]];
        if (b.end > text.len or b.start > b.end) break;
        for ([_][]const u8{ if (len > 0) " > " else "", text[b.start..b.end] }) |s| for (s) |c| {
            if (len == out.len) {
                while (len > 0 and out[len - 1] & 0xC0 == 0x80) len -= 1;
                return out[0..len -| 1];
            }
            out[len] = if (c == '\n') ' ' else c;
            len += 1;
        };
    }
    return out[0..len];
}

/// Static memory for a document.
pub fn Storage(comptime text_bytes: usize, comptime max_blocks: usize, comptime max_pages: usize) type {
    return struct {
        text: [text_bytes]u8,
        blocks: [max_blocks]Block,
        pages: [max_pages]Page,

        pub fn memory(self: *@This()) Memory {
            return .{ .text = &self.text, .blocks = &self.blocks, .pages = &self.pages };
        }
    };
}

test "doc: blocks, sections and empty blocks" {
    const testing = std.testing;
    const S = struct {
        var s: Storage(256, 16, 4) = undefined;
    };
    var d = Doc.init(S.s.memory());
    for ([_]struct { Kind, u8, []const u8 }{
        .{ .heading, 1, "One" },   .{ .heading, 2, "  Two \n wide " }, .{ .paragraph, 0, "text" },
        .{ .paragraph, 0, "  " },  .{ .list_item, 0, "a" },            .{ .list_item, 0, "b" },
        .{ .heading, 1, "Three" }, .{ .paragraph, 0, "end" },
    }) |x| {
        try d.begin(x[0]);
        try d.putWords(x[2]);
        try d.end(x[0], x[1]);
    }
    try testing.expectEqualStrings("One\n\nTwo wide\n\ntext\n\na\nb\n\nThree\n\nend", d.text());
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("One > Two wide", d.path(d.blocks()[2].section, &buf));
    try testing.expectEqualStrings("Three", d.path(d.blocks()[6].section, &buf));
    try testing.expectError(error.TextFull, d.put(&@as([250]u8, @splat('x'))));
}
