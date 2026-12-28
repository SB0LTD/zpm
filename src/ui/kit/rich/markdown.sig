//! Markdown for a growing chat message: CommonMark plus GitHub tables, task
//! lists, strikethrough, bare links and footnotes, plus math delimiters.
//!
//! `Parser.update(source, final)` takes the whole message so far. Complete
//! lines are parsed once and kept; only the unfinished last line and the open
//! paragraph it belongs to are looked at again on the next call. The result
//! is a flat list of blocks in document order and a flat list of styled spans;
//! both point into the source, nothing is copied. All storage belongs to the
//! caller. A table that is full is a sticky, typed error.
//!
//! While `final` is false the end of the text is drawn optimistically: an
//! unclosed `**`, code span, link, formula, fence or table already looks like
//! what it is about to become, and marks that are still ambiguous are hidden.
//! With `final` true the text is read exactly as the specification says.
//!
//! Raw HTML is never interpreted beyond a handful of inline style tags; every
//! other tag stays visible as text.
const std = @import("std");

pub const NONE: u32 = 0xFFFF_FFFF;
/// Open containers and leaf at one time. Deeper nesting is read as text.
pub const MAX_DEPTH = 64;

pub const Error = error{ BlocksFull, LinesFull, SpansFull, LinksFull, DefsFull, MaskFull, SourceTooLong };

pub const Kind = enum(u8) {
    // Containers.
    quote,
    list,
    item,
    footnote,
    table,
    row,
    // Leaves with spans.
    cell,
    paragraph,
    heading,
    // Leaves with lines only.
    code,
    math,
    html,
    rule,

    pub fn hasSpans(k: Kind) bool {
        return k == .cell or k == .paragraph or k == .heading;
    }
    pub fn isLeaf(k: Kind) bool {
        return @backingInt(k) >= @backingInt(Kind.cell);
    }
};

pub const Align = enum(u8) { none, left, center, right };

pub const Block = struct {
    kind: Kind,
    /// Still growing (only while streaming).
    open: bool = true,
    /// List: items are separated by blank lines.
    loose: bool = false,
    /// List: numbered.
    ordered: bool = false,
    /// Item: has a check box, and its state.
    task: bool = false,
    checked: bool = false,
    /// Code: fenced. Row: header row.
    fenced: bool = false,
    header: bool = false,
    /// Code, math: the closing mark was seen.
    complete: bool = false,
    /// Heading level 1-6. Cell: `Align`.
    level: u8 = 0,
    /// Containers above this block.
    depth: u8 = 0,
    parent: u32 = NONE,
    /// One past the last descendant.
    end: u32 = 0,
    src_start: u32,
    src_end: u32,
    first_line: u32,
    line_count: u32 = 0,
    first_span: u32,
    span_count: u32 = 0,
    first_link: u32,
    /// List: first number. Item: its number. Cell: column. Table: columns.
    num: u32 = 0,
    /// Code: info string. Footnote: label.
    info_start: u32 = 0,
    info_end: u32 = 0,

    pub fn alignment(b: Block) Align {
        return @fromBackingInt(@intCast(b.level));
    }
};

/// One content line of a leaf, without container marks and the line ending.
/// `pad` columns of spaces stand before it (a tab cut by a container).
pub const Line = struct { start: u32, end: u32, pad: u8 = 0 };

pub const Style = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    underline: bool = false,
    mark: bool = false,
    sup: bool = false,
    sub: bool = false,
    kbd: bool = false,
};

pub const SpanKind = enum(u8) {
    text,
    code,
    /// A line ending that reads as a space.
    soft_break,
    hard_break,
    /// Formula source without its delimiters.
    math,
    math_display,
    /// `start..end` is the alternative text, `aux` the link index.
    image,
    /// A tag that is not interpreted: show it as text.
    html,
    /// `start..end` is the label.
    footnote_ref,
    /// `start..end` is the entity, `aux` the character it stands for.
    entity,
    // Internal, never in a finished list.
    delim,
    hidden,
    style_on,
    style_off,
};

pub const Span = struct {
    start: u32,
    end: u32,
    link: u32 = NONE,
    aux: u32 = 0,
    kind: SpanKind,
    style: Style = .{},
    /// The closing mark has not arrived yet.
    open: bool = false,
};

pub const LinkKind = enum(u8) { inline_link, reference, autolink, www, email };
pub const Link = struct {
    dest_start: u32,
    dest_end: u32,
    title_start: u32 = 0,
    title_end: u32 = 0,
    kind: LinkKind,
    /// Its address may still grow (only while streaming): not to be opened.
    open: bool = false,
};

const Def = struct { hash: u64, dest_start: u32, dest_end: u32, title_start: u32, title_end: u32 };
pub const Delim = struct {
    span: u32,
    prev: i32,
    next: i32,
    orig: u32,
    left: u32,
    close_used: u32 = 0,
    close_bold: u32 = 0,
    close_ital: u32 = 0,
    open_bold: u32 = 0,
    open_ital: u32 = 0,
    close_strike: bool = false,
    open_strike: bool = false,
    ch: u8,
    can_open: bool,
    can_close: bool,
};
pub const Bracket = struct { span: u32, delim_at: u32, prev_active: i32, pos: u32, image: bool, bracket_after: bool = false };

pub const Storage = struct {
    blocks: []Block,
    lines: []Line,
    spans: []Span,
    links: []Link,
    defs: []Def,
    /// Hash index over `defs`; a power of two, at least twice `defs.len`.
    def_index: []u32,
    delims: []Delim,
    brackets: []Bracket,
    /// Holds the longest quoted paragraph.
    mask: []u8,
};

pub const Caps = struct {
    blocks: usize,
    lines: usize,
    spans: usize,
    links: usize,
    defs: usize = 256,
    delims: usize = 4096,
    brackets: usize = 1024,
    mask: usize,

    /// Enough for ordinary prose, code and tables of `bytes` length.
    pub fn forBytes(comptime bytes: usize) Caps {
        return .{
            .blocks = bytes / 12 + 64,
            .lines = bytes / 8 + 64,
            .spans = bytes / 6 + 128,
            .links = bytes / 32 + 32,
            .mask = bytes / 4 + 1024,
        };
    }
};

pub fn Buffers(comptime caps: Caps) type {
    const index = std.math.ceilPowerOfTwoAssert(usize, caps.defs * 2);
    return struct {
        blocks: [caps.blocks]Block = undefined,
        lines: [caps.lines]Line = undefined,
        spans: [caps.spans]Span = undefined,
        links: [caps.links]Link = undefined,
        defs: [caps.defs]Def = undefined,
        def_index: [index]u32 = undefined,
        delims: [caps.delims]Delim = undefined,
        brackets: [caps.brackets]Bracket = undefined,
        mask: [caps.mask]u8 = undefined,

        pub fn storage(b: *@This()) Storage {
            return .{
                .blocks = &b.blocks,
                .lines = &b.lines,
                .spans = &b.spans,
                .links = &b.links,
                .defs = &b.defs,
                .def_index = &b.def_index,
                .delims = &b.delims,
                .brackets = &b.brackets,
                .mask = &b.mask,
            };
        }
    };
}

/// A finished view. Valid until the next `update`.
pub const Doc = struct {
    source: []const u8,
    blocks: []const Block,
    lines: []const Line,
    spans: []const Span,
    links: []const Link,
    /// Blocks below this index are the same as at the last `Parser.settle`.
    dirty_from: u32,

    pub fn blockSpans(d: Doc, b: Block) []const Span {
        return d.spans[b.first_span..][0..b.span_count];
    }
    pub fn blockLines(d: Doc, b: Block) []const Line {
        return d.lines[b.first_line..][0..b.line_count];
    }
    pub fn info(d: Doc, b: Block) []const u8 {
        return d.source[b.info_start..b.info_end];
    }
    /// The first word of a fence's info string.
    pub fn language(d: Doc, b: Block) []const u8 {
        const s = d.info(b);
        for (s, 0..) |c, i| if (isSpace(c) or c == '{' or c == ',') return s[0..i];
        return s;
    }
    /// `title="name"` (or title=name) of a fence's info string, or what
    /// follows a colon in ```lang:path/name.
    pub fn title(d: Doc, b: Block) []const u8 {
        const s = d.info(b);
        if (std.mem.find(u8, s, "title=")) |at| {
            const r = s[at + 6 ..];
            if (r.len > 0 and (r[0] == '"' or r[0] == '\'')) {
                const e = std.mem.findScalarPos(u8, r, 1, r[0]) orelse r.len;
                return r[1..e];
            }
            return r[0 .. std.mem.findAny(u8, r, " \t}") orelse r.len];
        }
        const lang = d.language(b);
        if (std.mem.findScalar(u8, lang, ':')) |at| return lang[at + 1 ..];
        return "";
    }
    /// What a span shows. `buf` is used only for entities.
    pub fn spanText(d: Doc, s: Span, buf: *[4]u8) []const u8 {
        return switch (s.kind) {
            .soft_break => " ",
            .hard_break => "\n",
            .entity => buf[0..encode(@intCast(s.aux), buf)],
            else => d.source[s.start..s.end],
        };
    }
    /// The definition block of a footnote label.
    pub fn footnote(d: Doc, label: []const u8) ?u32 {
        const h = labelHash(label) orelse return null;
        var i: u32 = 0;
        while (i < d.blocks.len) {
            const b = d.blocks[i];
            if (b.kind == .footnote and labelHash(d.info(b)) == h) return i;
            i = if (b.kind == .quote or b.kind == .list or b.kind == .item or b.kind == .footnote) i + 1 else @max(b.end, i + 1);
        }
        return null;
    }
    /// Copies `start..end` of a leaf without the container marks between its
    /// lines (`> ` and indentation). Null when `out` is too small.
    pub fn copyRange(d: Doc, b: Block, start: u32, end: u32, out: []u8) ?[]const u8 {
        var n: usize = 0;
        var any = false;
        for (d.blockLines(b)) |l| {
            const s = @max(l.start, start);
            const e = @min(l.end, end);
            if (l.end < start or l.start > end) continue;
            if (any) {
                if (n == out.len) return null;
                out[n] = '\n';
                n += 1;
            }
            any = true;
            if (e <= s) continue;
            if (n + (e - s) > out.len) return null;
            @memcpy(out[n..][0 .. e - s], d.source[s..e]);
            n += e - s;
        }
        return out[0..n];
    }
    /// The address of a link with escapes and entities resolved and the
    /// implied scheme added. Null when `out` is too small.
    pub fn url(d: Doc, link: u32, out: []u8) ?[]const u8 {
        const l = d.links[link];
        var n: usize = 0;
        const prefix = switch (l.kind) {
            .www => "http://",
            .email => "mailto:",
            else => "",
        };
        if (prefix.len > out.len) return null;
        @memcpy(out[0..prefix.len], prefix);
        n = prefix.len;
        return unescape(d.source[l.dest_start..l.dest_end], out, n, l.kind == .inline_link or l.kind == .reference);
    }
    pub fn linkTitle(d: Doc, link: u32, out: []u8) ?[]const u8 {
        const l = d.links[link];
        return unescape(d.source[l.title_start..l.title_end], out, 0, true);
    }
};

fn unescape(s: []const u8, out: []u8, at: usize, resolve: bool) ?[]const u8 {
    var n = at;
    var i: usize = 0;
    while (i < s.len) {
        if (resolve and s[i] == '\\' and i + 1 < s.len and isPunct(s[i + 1])) {
            i += 1;
        } else if (resolve and s[i] == '&') {
            if (parseEntity(s, i)) |e| {
                if (n + 4 > out.len) return null;
                n += encode(e.cp, out[n..][0..4]);
                i = e.next;
                continue;
            }
        }
        if (n == out.len) return null;
        out[n] = s[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

/// Whether opening this address can be offered at all. Script and data
/// addresses are refused; no scheme means a relative path.
pub fn safeUrl(u: []const u8) bool {
    const allowed = [_][]const u8{ "http", "https", "mailto", "ftp", "tel", "file" };
    for (u) |c| if (c < 0x20) return false;
    const colon = std.mem.findScalar(u8, u, ':') orelse return true;
    if (std.mem.findAny(u8, u[0..colon], "/?#")) |_| return true;
    // A drive letter is a local path.
    if (colon == 1 and std.ascii.isAlphabetic(u[0])) return true;
    for (allowed) |a| if (std.ascii.eqlIgnoreCase(u[0..colon], a)) return true;
    return false;
}

const Open = struct {
    block: u32,
    /// Item: content column. Code: fence length. HTML: block type.
    a: u32 = 0,
    /// Fence, list or math delimiter character.
    ch: u8 = 0,
    /// Fence indentation.
    indent: u8 = 0,
};

const Snapshot = struct {
    n_blocks: u32 = 0,
    n_lines: u32 = 0,
    n_spans: u32 = 0,
    n_links: u32 = 0,
    depth: u32 = 0,
    prev_blank: bool = false,
    blank_quote: u32 = 0,
    stack: [MAX_DEPTH]Open = undefined,
    blocks: [MAX_DEPTH]Block = undefined,
};

pub const Parser = struct {
    s: Storage,
    source: []const u8 = "",
    /// Everything before this offset is parsed for good.
    committed: u32 = 0,
    n_blocks: u32 = 0,
    n_lines: u32 = 0,
    n_spans: u32 = 0,
    n_links: u32 = 0,
    n_defs: u32 = 0,
    depth: u32 = 0,
    stack: [MAX_DEPTH]Open = undefined,
    prev_blank: bool = false,
    was_blank: bool = false,
    blank_quote: u32 = 0,
    snap: Snapshot = .{},
    has_snap: bool = false,
    provisional: bool = false,
    finished: bool = false,
    failed: ?Error = null,
    /// Where parsing stopped when `failed` is set.
    failed_at: u32 = 0,
    dirty_from: u32 = 0,
    tail_end: u32 = 0,
    /// Labels that were looked up and not found.
    bloom: [64]u64 = @splat(0),
    first_unresolved: u32 = NONE,
    reinline: bool = false,
    failed_def: bool = false,
    /// Work counters, for tests.
    lines_parsed: u64 = 0,
    inline_bytes: u64 = 0,

    pub fn init(s: Storage) Parser {
        std.debug.assert(std.math.isPowerOfTwo(s.def_index.len) and s.def_index.len >= 2 * s.defs.len);
        var p: Parser = .{ .s = s };
        p.reset();
        return p;
    }

    pub fn reset(p: *Parser) void {
        const s = p.s;
        p.* = .{ .s = s };
        @memset(s.def_index, NONE);
    }

    pub fn doc(p: *const Parser) Doc {
        return .{
            .source = p.source,
            .blocks = p.s.blocks[0..p.n_blocks],
            .lines = p.s.lines[0..p.n_lines],
            .spans = p.s.spans[0..p.n_spans],
            .links = p.s.links[0..p.n_links],
            .dirty_from = p.dirty_from,
        };
    }

    /// Forgets which blocks changed. Call it once a layout has taken them in.
    pub fn settle(p: *Parser) void {
        p.dirty_from = p.n_blocks;
    }

    /// Reads a message that has only grown since the last call. When earlier
    /// text changed, call `reset` first. After an error the parsed part stays
    /// readable and `failed_at` says where it ends.
    pub fn update(p: *Parser, source: []const u8, final: bool) Error!void {
        if (source.len < p.source.len or (p.finished and source.len != p.source.len)) p.reset();
        if (p.failed) |e| return e;
        if (p.finished) {
            p.source = source;
            return;
        }
        if (source.len >= NONE) return p.fail(error.SourceTooLong, 0);
        p.rollback();
        p.source = source;
        p.tail_end = @intCast(std.mem.trimEnd(u8, source, " \t\r\n").len);
        while (std.mem.findScalarPos(u8, source, p.committed, '\n')) |nl| {
            var end: u32 = @intCast(nl);
            if (end > p.committed and source[end - 1] == '\r') end -= 1;
            p.processLine(p.committed, end) catch |e| return p.fail(e, p.committed);
            p.committed = @intCast(nl + 1);
        }
        if (final) {
            if (p.committed < source.len) {
                p.processLine(p.committed, @intCast(source.len)) catch |e| return p.fail(e, p.committed);
                p.committed = @intCast(source.len);
            }
            p.closeTo(0) catch |e| return p.fail(e, p.committed);
        }
        if (p.reinline) p.inlineAgain() catch |e| return p.fail(e, p.committed);
        if (final) {
            p.finished = true;
            return;
        }
        p.takeSnapshot();
        p.provisional = true;
        p.tail() catch |e| {
            p.provisional = false;
            return p.fail(e, p.committed);
        };
        p.provisional = false;
        p.sealEnds();
    }

    fn fail(p: *Parser, e: Error, at: u32) Error {
        p.failed = e;
        p.failed_at = at;
        p.sealEnds();
        return e;
    }

    fn sealEnds(p: *Parser) void {
        for (p.stack[0..p.depth]) |o| p.s.blocks[o.block].end = p.n_blocks;
    }

    fn takeSnapshot(p: *Parser) void {
        const n = &p.snap;
        n.n_blocks = p.n_blocks;
        n.n_lines = p.n_lines;
        n.n_spans = p.n_spans;
        n.n_links = p.n_links;
        n.depth = p.depth;
        n.prev_blank = p.prev_blank;
        n.blank_quote = p.blank_quote;
        for (p.stack[0..p.depth], 0..) |o, i| {
            n.stack[i] = o;
            n.blocks[i] = p.s.blocks[o.block];
        }
        p.has_snap = true;
    }

    fn rollback(p: *Parser) void {
        if (!p.has_snap) return;
        const n = &p.snap;
        p.dirty_from = @min(p.dirty_from, n.n_blocks);
        p.n_blocks = n.n_blocks;
        p.n_lines = n.n_lines;
        p.n_spans = n.n_spans;
        p.n_links = n.n_links;
        p.depth = n.depth;
        p.prev_blank = n.prev_blank;
        p.blank_quote = n.blank_quote;
        for (n.stack[0..n.depth], n.blocks[0..n.depth], 0..) |o, b, i| {
            const now = p.s.blocks[o.block];
            if (b.kind.isLeaf() or now.loose != b.loose or now.task != b.task or now.checked != b.checked or now.kind != b.kind)
                p.dirty_from = @min(p.dirty_from, o.block);
            p.stack[i] = o;
            p.s.blocks[o.block] = b;
        }
        p.has_snap = false;
    }

    // ── Blocks ───────────────────────────────────────────────────────────

    fn top(p: *Parser) ?*Block {
        return if (p.depth == 0) null else &p.s.blocks[p.stack[p.depth - 1].block];
    }
    fn topIs(p: *Parser, k: Kind) bool {
        const b = p.top() orelse return false;
        return b.kind == k;
    }

    fn newBlock(p: *Parser, kind: Kind, start: u32, end: u32) Error!*Block {
        if (p.n_blocks == p.s.blocks.len) return error.BlocksFull;
        const b = &p.s.blocks[p.n_blocks];
        b.* = .{
            .kind = kind,
            .parent = if (p.depth == 0) NONE else p.stack[p.depth - 1].block,
            .depth = @intCast(p.depth),
            .src_start = start,
            .src_end = end,
            .first_line = p.n_lines,
            .first_span = p.n_spans,
            .first_link = p.n_links,
        };
        p.n_blocks += 1;
        b.end = p.n_blocks;
        for (p.stack[0..p.depth]) |o| p.s.blocks[o.block].src_end = @max(p.s.blocks[o.block].src_end, end);
        return b;
    }

    /// Adds a block below the innermost open container and opens it.
    fn push(p: *Parser, kind: Kind, start: u32, end: u32, o: Open) Error!*Block {
        if (kind != .item and p.topIs(.list)) try p.closeTop();
        if (p.was_blank and p.depth >= 1 and p.depth > p.blank_quote) {
            const at = p.stack[p.depth - 1].block;
            if (p.s.blocks[at].kind == .item and p.n_blocks > at + 1) p.loosen(p.stack[p.depth - 2].block);
            if (kind == .item and p.n_blocks > at + 1) p.loosen(at);
        }
        const b = try p.newBlock(kind, start, end);
        p.stack[p.depth] = o;
        p.stack[p.depth].block = p.n_blocks - 1;
        p.depth += 1;
        return b;
    }

    fn loosen(p: *Parser, list: u32) void {
        const b = &p.s.blocks[list];
        if (b.loose) return;
        b.loose = true;
        p.dirty_from = @min(p.dirty_from, list);
    }

    fn addLine(p: *Parser, c: Cursor, end: u32) Error!void {
        if (p.n_lines == p.s.lines.len) return error.LinesFull;
        var l: Line = .{ .start = @min(c.pos, end), .end = end };
        if (c.part) {
            l.pad = @intCast(4 - c.col % 4);
            l.start += 1;
        }
        p.s.lines[p.n_lines] = l;
        p.n_lines += 1;
        p.top().?.line_count += 1;
        for (p.stack[0..p.depth]) |o| p.s.blocks[o.block].src_end = end;
    }

    fn closeTo(p: *Parser, depth: u32) Error!void {
        while (p.depth > depth) try p.closeTop();
    }

    fn closeTop(p: *Parser) Error!void {
        const at = p.stack[p.depth - 1];
        const b = &p.s.blocks[at.block];
        b.open = false;
        b.end = p.n_blocks;
        p.depth -= 1;
        switch (b.kind) {
            .paragraph => {
                p.stripDefs(at.block, !p.provisional);
                if (p.failed_def) return error.DefsFull;
                if (b.line_count == 0) {
                    p.n_blocks -= 1;
                    return;
                }
                try p.inlineBlock(at.block, false);
            },
            .code => if (at.ch == 0) {
                while (b.line_count > 0) {
                    const l = p.s.lines[b.first_line + b.line_count - 1];
                    if (std.mem.trim(u8, p.source[l.start..l.end], " \t").len != 0) break;
                    b.line_count -= 1;
                    b.src_end = if (b.line_count > 0) p.s.lines[b.first_line + b.line_count - 1].end else b.src_end;
                }
            },
            else => {},
        }
    }

    fn processLine(p: *Parser, start: u32, end: u32) Error!void {
        const src = p.source;
        p.lines_parsed += 1;
        p.was_blank = p.prev_blank;
        p.prev_blank = false;
        var c: Cursor = .{ .pos = start, .end = end };
        var i: u32 = 0;
        var quote: u32 = 0;
        // Which open blocks go on in this line?
        while (i < p.depth) : (i += 1) {
            const o = p.stack[i];
            const b = &p.s.blocks[o.block];
            const ns = c.nonspace(src);
            const ind = ns.col - c.col;
            const blank = ns.pos >= end;
            switch (b.kind) {
                .quote => {
                    if (blank or ind > 3 or src[ns.pos] != '>') break;
                    c.to(ns);
                    c.skipMark(1);
                    c.oneSpace(src);
                    quote = i + 1;
                },
                .list => {},
                .item => if (blank) {
                    if (p.n_blocks == o.block + 1) break;
                    c.to(ns);
                } else if (ind >= o.a) c.columns(src, o.a) else break,
                .footnote => if (blank) c.to(ns) else if (ind >= 4) c.columns(src, 4) else break,
                .paragraph, .table => if (blank) break,
                .code => if (o.ch != 0) {
                    if (ind <= 3 and !blank and src[ns.pos] == o.ch) {
                        const n = runLen(src[ns.pos..end], o.ch);
                        if (n >= o.a and isBlank(src[ns.pos + n .. end])) {
                            b.complete = true;
                            // (what is drawn can depend on it)
                            p.dirty_from = @min(p.dirty_from, o.block);
                            p.extend(end);
                            return p.closeTop();
                        }
                    }
                    c.columns(src, @min(ind, o.indent));
                    return p.addLine(c, end);
                } else if (ind >= 4) {
                    c.columns(src, 4);
                    return p.addLine(c, end);
                } else if (blank) {
                    c.to(ns);
                    try p.addLine(c, end);
                    p.prev_blank = true;
                    p.blank_quote = quote;
                    return;
                } else break,
                .math => {
                    if (blank and b.line_count > 0) break;
                    const text = std.mem.trim(u8, src[c.pos..end], " \t");
                    const close: []const u8 = if (o.ch == '$') "$$" else "\\]";
                    if (std.mem.endsWith(u8, text, close)) {
                        const stop: u32 = @intCast(std.mem.findLast(u8, src[c.pos..end], close).? + c.pos);
                        if (!isBlank(src[c.pos..stop])) try p.addLine(c, stop);
                        b.complete = true;
                        p.extend(end);
                        return p.closeTop();
                    }
                    return p.addLine(c, end);
                },
                .html => {
                    if (o.a >= 6) {
                        if (blank) break;
                        return p.addLine(c, end);
                    }
                    const from = c.pos;
                    try p.addLine(c, end);
                    if (htmlEnds(o.a, src[from..end])) try p.closeTop();
                    return;
                },
                .row, .cell, .heading, .rule => unreachable,
            }
        }
        const matched = i;
        const all = matched == p.depth;
        const is_para = all and p.topIs(.paragraph);
        const is_table = all and p.topIs(.table);
        const lazy_para = !all and p.topIs(.paragraph);
        const base = if (is_para or is_table) p.depth - 1 else matched;
        var started = false;
        var item_started = false;
        while (true) {
            const ns = c.nonspace(src);
            const ind = ns.col - c.col;
            if (ns.pos >= end) break;
            const para = is_para and !started;
            const tip_para = !started and (is_para or lazy_para);
            if (ind >= 4) {
                if (tip_para or (is_table and !started)) break;
                try p.closeTo(if (started) p.depth else base);
                c.columns(src, 4);
                _ = try p.push(.code, start, end, .{ .block = 0 });
                return p.addLine(c, end);
            }
            const rest = src[ns.pos..end];
            const ch = rest[0];
            const room = p.depth + 3 < MAX_DEPTH;
            if (ch == '>' and room) {
                if (!started) try p.closeTo(base);
                started = true;
                c.to(ns);
                _ = try p.push(.quote, ns.pos, end, .{ .block = 0 });
                c.skipMark(1);
                c.oneSpace(src);
                quote = p.depth;
                continue;
            }
            if (ch == '#') {
                const n = runLen(rest, '#');
                if (n <= 6 and (n == rest.len or isSpace(rest[n]))) {
                    if (!started) try p.closeTo(base);
                    const b = try p.push(.heading, ns.pos, end, .{ .block = 0 });
                    b.level = @intCast(n);
                    try p.headingLine(ns.pos + n, end);
                    return p.finishLeaf(p.depth);
                }
            }
            if (ch == '`' or ch == '~') {
                const n = runLen(rest, ch);
                if (n >= 3 and (ch == '~' or std.mem.findScalarPos(u8, rest, n, '`') == null)) {
                    if (!started) try p.closeTo(base);
                    const b = try p.push(.code, ns.pos, end, .{ .block = 0, .a = n, .ch = ch, .indent = @intCast(ind) });
                    b.fenced = true;
                    const info = std.mem.trim(u8, rest[n..], " \t");
                    if (info.len > 0) {
                        b.info_start = @intCast(@intFromPtr(info.ptr) - @intFromPtr(src.ptr));
                        b.info_end = b.info_start + @as(u32, @intCast(info.len));
                    }
                    return;
                }
            }
            if (mathStart(rest)) |m| {
                if (!started) try p.closeTo(base);
                const b = try p.push(.math, ns.pos, end, .{ .block = 0, .ch = ch });
                if (m.stop) |stop| {
                    b.complete = true;
                    var k: Cursor = .{ .pos = ns.pos + 2, .end = end };
                    k.to(k.nonspace(src));
                    try p.addLine(k, ns.pos + stop);
                    p.extend(end);
                    return p.closeTop();
                }
                if (!isBlank(rest[2..])) {
                    var k: Cursor = .{ .pos = ns.pos + 2, .end = end };
                    k.to(k.nonspace(src));
                    try p.addLine(k, end);
                }
                return;
            }
            if (ch == '<') {
                const t = htmlStart(rest);
                if (t != 0 and (t < 7 or !tip_para)) {
                    if (!started) try p.closeTo(base);
                    _ = try p.push(.html, ns.pos, end, .{ .block = 0, .a = t });
                    try p.addLine(c, end);
                    if (t < 6 and htmlEnds(t, rest)) try p.closeTop();
                    return;
                }
            }
            if (para and (ch == '=' or ch == '-')) {
                const n = runLen(rest, ch);
                if (isBlank(rest[n..])) {
                    const at = p.stack[p.depth - 1].block;
                    p.stripDefs(at, !p.provisional);
                    if (p.failed_def) return error.DefsFull;
                    const b = &p.s.blocks[at];
                    if (b.line_count > 0) {
                        b.kind = .heading;
                        b.level = if (ch == '=') 1 else 2;
                        p.extend(end);
                        return p.finishLeaf(p.depth);
                    }
                    // Only definitions stood above: this is ordinary text.
                    try p.addLine(.{ .pos = ns.pos, .end = end }, end);
                    b.first_line = p.n_lines - 1;
                    return;
                }
            }
            if (isRule(rest)) {
                if (!started) try p.closeTo(base);
                _ = try p.push(.rule, ns.pos, end, .{ .block = 0 });
                return p.closeTop();
            }
            if (para) if (try p.tableStart(ns.pos, end)) return;
            if (ch == '[' and rest.len > 4 and rest[1] == '^' and room) {
                if (footnoteLabel(rest)) |n| if (n + 1 < rest.len and rest[n + 1] == ':') {
                    if (!started) try p.closeTo(base);
                    started = true;
                    const b = try p.push(.footnote, ns.pos, end, .{ .block = 0 });
                    b.info_start = ns.pos + 2;
                    b.info_end = ns.pos + n;
                    c.to(ns);
                    c.skipMark(n + 2);
                    c.to(c.nonspace(src));
                    item_started = true;
                    continue;
                };
            }
            if (room) if (listMarker(rest, para)) |m| {
                if (!started) try p.closeTo(base);
                started = true;
                item_started = true;
                c.to(ns);
                c.skipMark(m.len);
                const mark = c;
                const from = c.col;
                while (c.pos < end and isSpace(src[c.pos]) and c.col - from < 5) c.columns(src, 1);
                const gap = c.col - from;
                const empty = c.nonspace(src).pos >= end;
                var pad = m.len + gap;
                if (gap >= 5 or gap < 1 or empty) {
                    pad = m.len + 1;
                    c = mark;
                    c.oneSpace(src);
                }
                const same = p.topIs(.list) and p.stack[p.depth - 1].ch == m.ch;
                if (!same) {
                    if (p.topIs(.list)) try p.closeTop();
                    const l = try p.push(.list, ns.pos, end, .{ .block = 0, .ch = m.ch });
                    l.ordered = m.ordered;
                    l.num = m.num;
                }
                // The running number is kept in the list's stack entry.
                const ordinal = if (same) p.stack[p.depth - 1].a + 1 else m.num;
                p.stack[p.depth - 1].a = ordinal;
                const b = try p.push(.item, ns.pos, end, .{ .block = 0, .a = ind + pad });
                b.num = ordinal;
                continue;
            };
            break;
        }
        const ns = c.nonspace(src);
        const blank = ns.pos >= end;
        if (!started and lazy_para and !blank) {
            c.to(ns);
            return p.addLine(c, end);
        }
        if (!started and !all) try p.closeTo(matched);
        if (blank) {
            // The blank first line of an item does not count as a gap.
            if (!item_started) {
                p.prev_blank = true;
                p.blank_quote = quote;
            }
            return;
        }
        c.to(ns);
        if (is_para and !started) return p.addLine(c, end);
        if (is_table and !started) return p.tableRow(ns.pos, end, p.stack[p.depth - 1].block, false);
        const parent = p.top();
        if (parent) |it| if (it.kind == .item and p.n_blocks == p.stack[p.depth - 1].block + 1) {
            const r = src[c.pos..end];
            if (r.len >= 4 and r[0] == '[' and r[2] == ']' and isSpace(r[3]) and (r[1] == ' ' or r[1] == 'x' or r[1] == 'X') and !isBlank(r[3..])) {
                it.task = true;
                it.checked = r[1] != ' ';
                p.dirty_from = @min(p.dirty_from, p.stack[p.depth - 1].block);
                c.skipMark(3);
                c.to(c.nonspace(src));
            }
        };
        _ = try p.push(.paragraph, c.pos, end, .{ .block = 0 });
        return p.addLine(c, end);
    }

    fn extend(p: *Parser, end: u32) void {
        for (p.stack[0..p.depth]) |o| p.s.blocks[o.block].src_end = end;
    }

    /// Closes a heading, whose text ends with its line.
    fn finishLeaf(p: *Parser, depth: u32) Error!void {
        const at = p.stack[depth - 1].block;
        const b = &p.s.blocks[at];
        b.open = false;
        b.end = p.n_blocks;
        p.depth -= 1;
        const tail_here = b.line_count > 0 and p.s.lines[b.first_line + b.line_count - 1].end >= p.tail_end;
        try p.inlineBlock(at, p.provisional and tail_here);
    }

    fn headingLine(p: *Parser, from: u32, end: u32) Error!void {
        const src = p.source;
        var s = from;
        var e = end;
        while (s < e and isSpace(src[s])) s += 1;
        while (e > s and isSpace(src[e - 1])) e -= 1;
        var h = e;
        while (h > s and src[h - 1] == '#') h -= 1;
        if (h < e and (h == s or isSpace(src[h - 1]))) {
            e = h;
            while (e > s and isSpace(src[e - 1])) e -= 1;
        }
        try p.addLine(.{ .pos = s, .end = e }, e);
        p.extend(end);
    }

    // ── Tables ───────────────────────────────────────────────────────────

    /// The line at `pos` turns the last line of the open paragraph into a
    /// table header when both have the same number of cells.
    fn tableStart(p: *Parser, pos: u32, end: u32) Error!bool {
        const src = p.source;
        const row = src[pos..end];
        if (row[0] != '|' and row[0] != '-' and row[0] != ':') return false;
        const cols = delimiterRow(row) orelse return false;
        const para = &p.s.blocks[p.stack[p.depth - 1].block];
        const head = p.s.lines[para.first_line + para.line_count - 1];
        const text = src[head.start..head.end];
        if (std.mem.findScalar(u8, text, '|') == null and std.mem.findScalar(u8, row, '|') == null) return false;
        if (cellCount(text) != cols) return false;
        try p.makeTable(head, row, end);
        return true;
    }

    fn makeTable(p: *Parser, head: Line, delims: []const u8, end: u32) Error!void {
        const para = &p.s.blocks[p.stack[p.depth - 1].block];
        para.line_count -= 1;
        if (para.line_count == 0) {
            p.depth -= 1;
            p.n_blocks -= 1;
        } else {
            para.src_end = p.s.lines[para.first_line + para.line_count - 1].end;
            try p.closeTop();
        }
        p.was_blank = p.was_blank and para.line_count == 0;
        const t = try p.push(.table, head.start, end, .{ .block = 0 });
        const at = p.n_blocks - 1;
        t.num = cellCount(p.source[head.start..head.end]);
        try p.tableRow(head.start, head.end, at, true);
        // Alignment lives in the header cells.
        var it: CellIter = .init(delims);
        var k: u32 = at + 2;
        while (it.next()) |r| : (k += 1) {
            const cell = std.mem.trim(u8, delims[r.start..r.end], " \t");
            if (cell.len == 0 or k >= p.n_blocks) continue;
            const l = cell[0] == ':';
            const g = cell.len > 1 and cell[cell.len - 1] == ':';
            p.s.blocks[k].level = @backingInt(if (l and g) Align.center else if (l) Align.left else if (g) Align.right else Align.none);
        }
        p.extend(end);
    }

    fn tableRow(p: *Parser, start: u32, end: u32, table: u32, header: bool) Error!void {
        const cols = p.s.blocks[table].num;
        const row = try p.newBlock(.row, start, end);
        const row_at = p.n_blocks - 1;
        row.header = header;
        row.open = false;
        p.extend(end);
        // Cells hang below the row, which itself is never on the stack.
        const text = p.source[start..end];
        var it: CellIter = .init(text);
        var col: u32 = 0;
        while (col < cols) : (col += 1) {
            const r = it.next() orelse break;
            const cell = try p.newBlock(.cell, start + r.start, start + r.end);
            const at = p.n_blocks - 1;
            cell.parent = row_at;
            cell.depth += 1;
            cell.open = false;
            cell.num = col;
            if (!header) cell.level = p.s.blocks[table + 2 + col].level;
            if (p.n_lines == p.s.lines.len) return error.LinesFull;
            p.s.lines[p.n_lines] = .{ .start = start + r.start, .end = start + r.end };
            p.n_lines += 1;
            cell.line_count = 1;
            try p.inlineBlock(at, p.provisional and start + r.end >= p.tail_end and p.committed < p.source.len);
        }
        p.s.blocks[row_at].end = p.n_blocks;
    }

    // ── The unfinished end ───────────────────────────────────────────────

    fn tail(p: *Parser) Error!void {
        const src = p.source;
        var hidden = false;
        if (p.committed < src.len) {
            var end: u32 = @intCast(src.len);
            if (src[end - 1] == '\r') end -= 1;
            hidden = p.hideTail(src[p.committed..end]);
            if (!hidden) try p.processLine(p.committed, end);
        }
        if (!p.topIs(.paragraph)) return;
        const at = p.stack[p.depth - 1].block;
        const b = &p.s.blocks[at];
        // A line that starts with a bar is most likely a table header.
        const last = p.s.lines[b.first_line + b.line_count - 1];
        if (src[last.start..last.end].len > 1 and src[last.start] == '|' and (!hidden or isDelimish(src[p.committed..]))) {
            const cut: Line = last;
            return p.makeTable(cut, "", cut.end);
        }
        p.stripDefs(at, false);
        try p.inlineBlock(at, true);
    }

    /// Whether the unfinished last line is only a mark whose meaning is still
    /// open, so that drawing it now would make the text jump.
    fn hideTail(p: *Parser, line: []const u8) bool {
        var s = std.mem.trim(u8, line, " \t");
        while (s.len > 0 and (s[0] == '>' or isSpace(s[0]))) s = s[1..];
        if (s.len == 0) return false;
        const c = s[0];
        const same = runLen(s, c) == s.len;
        if (p.depth > 0) {
            const o = p.stack[p.depth - 1];
            switch (p.s.blocks[o.block].kind) {
                .code => return o.ch != 0 and c == o.ch and same and s.len < o.a,
                .math => return (o.ch == '$' and s.len == 1 and c == '$') or (o.ch == '\\' and s.len == 1 and c == '\\'),
                .html => return false,
                else => {},
            }
        }
        const in_para = p.topIs(.paragraph);
        if (in_para and isDelimish(s)) {
            const b = p.top().?;
            const last = p.s.lines[b.first_line + b.line_count - 1];
            const text = p.source[last.start..last.end];
            if (std.mem.findScalar(u8, text, '|') != null) {
                const cols = delimiterRow(s) orelse return true;
                return cols != cellCount(text);
            }
        }
        switch (c) {
            '`', '~' => return same and s.len < 3,
            '-' => return same and (in_para or s.len == 2),
            '=' => return same and in_para,
            '*', '_' => return same and s.len <= 3,
            '#' => return same and s.len <= 6,
            '|', '$', '\\', '<' => return s.len == 1,
            '0'...'9' => {
                if (in_para or s.len > 3) return false;
                for (s) |d| if (!std.ascii.isDigit(d)) return false;
                return true;
            },
            '[' => {
                // A check box, a footnote definition, or a link.
                if (s.len == 1) return true;
                if (s[1] == '^') {
                    for (s) |d| if (isSpace(d)) return false;
                    return std.mem.find(u8, s, "]:") == null and (std.mem.findScalar(u8, s, ']') orelse s.len) >= s.len - 1;
                }
                return s.len <= 3 and (s[1] == ' ' or s[1] == 'x' or s[1] == 'X') and (s.len == 2 or s[2] == ']');
            },
            else => return false,
        }
    }

    // ── Link reference definitions ───────────────────────────────────────

    /// Takes leading definitions off a paragraph.
    fn stripDefs(p: *Parser, at: u32, register: bool) void {
        const b = &p.s.blocks[at];
        if (b.line_count == 0) return;
        const lines = p.s.lines[b.first_line..][0..b.line_count];
        if (lines[0].start >= p.source.len or p.source[lines[0].start] != '[') return;
        const v = p.view(lines) catch return;
        var k: u32 = 0;
        while (k < lines.len) {
            const from = lines[k].start - v.base;
            const base = v.base + from;
            const t = v.t[@min(from, v.t.len)..];
            const d = parseDef(t) orelse {
                if (!register) {
                    // `[label]:` whose address has not arrived yet.
                    if (t.len > 0 and t[0] == '[') if (labelEnd(t, 0)) |e| if (e + 1 < t.len and t[e + 1] == ':' and isBlank(t[e + 2 ..])) {
                        k = @intCast(lines.len);
                    };
                }
                break;
            };
            if (register) if (labelHash(t[1..d.label_end])) |h| {
                p.addDef(.{
                    .hash = h,
                    .dest_start = base + d.dest_start,
                    .dest_end = base + d.dest_end,
                    .title_start = base + d.title_start,
                    .title_end = base + d.title_end,
                });
                if (p.failed_def) return;
            };
            while (k < lines.len and lines[k].start < base + d.next) k += 1;
        }
        b.first_line += k;
        b.line_count -= k;
        if (k > 0 and b.line_count > 0) b.src_start = p.s.lines[b.first_line].start;
    }

    fn addDef(p: *Parser, d: Def) void {
        const mask: u64 = p.s.def_index.len - 1;
        var slot = d.hash & mask;
        while (p.s.def_index[slot] != NONE) : (slot = (slot + 1) & mask)
            if (p.s.defs[p.s.def_index[slot]].hash == d.hash) return;
        if (p.n_defs == p.s.defs.len) {
            p.failed_def = true;
            return;
        }
        p.s.defs[p.n_defs] = d;
        p.s.def_index[slot] = p.n_defs;
        p.n_defs += 1;
        const bit = d.hash >> 52;
        if ((p.bloom[bit >> 6] >> @intCast(bit & 63)) & 1 != 0) p.reinline = true;
    }

    fn findDef(p: *Parser, label: []const u8, block: u32) ?Def {
        const h = labelHash(label) orelse return null;
        const mask: u64 = p.s.def_index.len - 1;
        var slot = h & mask;
        while (p.s.def_index[slot] != NONE) : (slot = (slot + 1) & mask) {
            const d = p.s.defs[p.s.def_index[slot]];
            if (d.hash == h) return d;
        }
        if (!p.provisional) {
            const bit = h >> 52;
            p.bloom[bit >> 6] |= @as(u64, 1) << @intCast(bit & 63);
            p.first_unresolved = @min(p.first_unresolved, block);
        }
        return null;
    }

    /// A definition arrived after its use: read the spans again from the
    /// first block that asked for an unknown label.
    fn inlineAgain(p: *Parser) Error!void {
        p.reinline = false;
        const from = p.first_unresolved;
        if (from >= p.n_blocks) return;
        p.first_unresolved = NONE;
        p.bloom = @splat(0);
        p.dirty_from = @min(p.dirty_from, from);
        p.n_spans = p.s.blocks[from].first_span;
        p.n_links = p.s.blocks[from].first_link;
        var i = from;
        while (i < p.n_blocks) : (i += 1) {
            const b = &p.s.blocks[i];
            b.first_span = p.n_spans;
            b.first_link = p.n_links;
            if (b.kind.hasSpans() and !b.open) try p.inlineBlock(i, false);
        }
    }

    // ── Spans ────────────────────────────────────────────────────────────

    const View = struct { t: []const u8, base: u32 };

    /// The text of a paragraph at its source offsets. Container marks between
    /// lines read as spaces.
    fn view(p: *Parser, lines: []const Line) Error!View {
        const start = lines[0].start;
        const end = @max(start, lines[lines.len - 1].end);
        const raw = p.source[start..end];
        var clean = true;
        for (lines[1..], lines[0 .. lines.len - 1]) |b, a| {
            for (p.source[a.end..b.start]) |c| if (!isSpace(c) and c != '\n' and c != '\r') {
                clean = false;
            };
            if (!clean) break;
        }
        if (clean) return .{ .t = raw, .base = start };
        if (raw.len > p.s.mask.len) return error.MaskFull;
        const m = p.s.mask[0..raw.len];
        @memcpy(m, raw);
        for (lines[1..], lines[0 .. lines.len - 1]) |b, a| {
            @memset(m[a.end - start .. b.start - start], ' ');
            m[a.end - start] = '\n';
        }
        return .{ .t = m, .base = start };
    }

    fn inlineBlock(p: *Parser, at: u32, tail_open: bool) Error!void {
        const b = &p.s.blocks[at];
        b.first_span = p.n_spans;
        b.first_link = p.n_links;
        b.span_count = 0;
        if (b.line_count == 0) return;
        const v = try p.view(p.s.lines[b.first_line..][0..b.line_count]);
        const t = std.mem.trimEnd(u8, v.t, " \t\r\n");
        p.inline_bytes += t.len;
        var in: Inline = .{ .p = p, .t = t, .base = v.base, .block = at, .first = p.n_spans, .tail = tail_open, .cell = b.kind == .cell };
        try in.run();
        b.span_count = p.n_spans - b.first_span;
    }
};

const Cursor = struct {
    pos: u32,
    end: u32,
    col: u32 = 0,
    /// `pos` is on a tab of which some columns are used up.
    part: bool = false,

    const At = struct { pos: u32, col: u32 };

    fn nonspace(c: Cursor, src: []const u8) At {
        var r: At = .{ .pos = c.pos, .col = c.col };
        while (r.pos < c.end) : (r.pos += 1) switch (src[r.pos]) {
            ' ', '\r' => r.col += 1,
            '\t' => r.col += 4 - r.col % 4,
            else => break,
        };
        return r;
    }
    fn to(c: *Cursor, at: At) void {
        if (at.pos != c.pos) c.part = false;
        c.pos = at.pos;
        c.col = at.col;
    }
    fn skipMark(c: *Cursor, n: u32) void {
        c.pos += n;
        c.col += n;
        c.part = false;
    }
    fn oneSpace(c: *Cursor, src: []const u8) void {
        if (c.pos < c.end and isSpace(src[c.pos])) c.columns(src, 1);
    }
    fn columns(c: *Cursor, src: []const u8, count: u32) void {
        var n = count;
        while (n > 0 and c.pos < c.end) {
            if (src[c.pos] == '\t') {
                const w = 4 - c.col % 4;
                if (w > n) {
                    c.col += n;
                    c.part = true;
                    return;
                }
                n -= w;
                c.col += w;
            } else if (isSpace(src[c.pos])) {
                n -= 1;
                c.col += 1;
            } else return;
            c.pos += 1;
            c.part = false;
        }
    }
};

// ── Line classification ──────────────────────────────────────────────────

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}
fn isBlank(s: []const u8) bool {
    for (s) |c| if (!isSpace(c) and c != '\n') return false;
    return true;
}
fn isPunct(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}
fn runLen(s: []const u8, c: u8) u32 {
    var n: u32 = 0;
    while (n < s.len and s[n] == c) n += 1;
    return n;
}

fn isRule(s: []const u8) bool {
    const c = s[0];
    if (c != '*' and c != '-' and c != '_') return false;
    var n: u32 = 0;
    for (s) |x| {
        if (x == c) n += 1 else if (!isSpace(x)) return false;
    }
    return n >= 3;
}

const Marker = struct { len: u32, ch: u8, ordered: bool, num: u32 };
fn listMarker(s: []const u8, in_para: bool) ?Marker {
    var m: Marker = .{ .len = 1, .ch = s[0], .ordered = false, .num = 0 };
    switch (s[0]) {
        '-', '+', '*' => {},
        '0'...'9' => {
            var n: u32 = 0;
            while (n < s.len and std.ascii.isDigit(s[n])) : (n += 1) {
                if (n == 9) return null;
                m.num = m.num * 10 + (s[n] - '0');
            }
            if (n == s.len or (s[n] != '.' and s[n] != ')')) return null;
            if (in_para and m.num != 1) return null;
            m.ch = s[n];
            m.len = n + 1;
            m.ordered = true;
        },
        else => return null,
    }
    if (m.len < s.len and !isSpace(s[m.len])) return null;
    if (in_para and isBlank(s[m.len..])) return null;
    return m;
}

/// Offset of the `]` of a leading `[^label]`.
fn footnoteLabel(s: []const u8) ?u32 {
    if (s.len < 4 or s[0] != '[' or s[1] != '^') return null;
    var i: u32 = 2;
    while (i < s.len and i < 256) : (i += 1) switch (s[i]) {
        ']' => return if (i > 2) i else null,
        ' ', '\t', '\r', '\n', '[' => return null,
        else => {},
    };
    return null;
}

const MathStart = struct { stop: ?u32 };
/// A display formula that starts a block: `$$` or `\[`. Text after a closing
/// mark on the same line makes it part of a paragraph instead.
fn mathStart(s: []const u8) ?MathStart {
    if (s.len < 2) return null;
    const dollar = s[0] == '$' and s[1] == '$';
    if (!dollar and !(s[0] == '\\' and s[1] == '[')) return null;
    const close: []const u8 = if (dollar) "$$" else "\\]";
    if (std.mem.findPos(u8, s, 2, close)) |at| {
        if (!isBlank(s[at + 2 ..]) or isBlank(s[2..at])) return null;
        return .{ .stop = @intCast(at) };
    }
    if (!dollar and s.len > 2 and !isSpace(s[2])) return null;
    return .{ .stop = null };
}

const CellIter = struct {
    s: []const u8,
    i: u32,
    end: u32,
    const Cell = struct { start: u32, end: u32 };
    fn init(s: []const u8) CellIter {
        var i: u32 = 0;
        var e: u32 = @intCast(s.len);
        while (i < e and isSpace(s[i])) i += 1;
        while (e > i and isSpace(s[e - 1])) e -= 1;
        if (i < e and s[i] == '|') i += 1;
        return .{ .s = s, .i = i, .end = e };
    }
    fn next(it: *CellIter) ?Cell {
        if (it.i >= it.end) return null;
        var a = it.i;
        var b = a;
        while (b < it.end and it.s[b] != '|') b += if (it.s[b] == '\\' and b + 1 < it.end) 2 else 1;
        it.i = b + 1;
        while (a < b and isSpace(it.s[a])) a += 1;
        while (b > a and isSpace(it.s[b - 1])) b -= 1;
        return .{ .start = a, .end = b };
    }
};

fn cellCount(s: []const u8) u32 {
    var it: CellIter = .init(s);
    var n: u32 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn delimiterRow(s: []const u8) ?u32 {
    for (s) |c| if (c != '|' and c != '-' and c != ':' and !isSpace(c)) return null;
    var it: CellIter = .init(s);
    var n: u32 = 0;
    while (it.next()) |r| : (n += 1) {
        var c = s[r.start..r.end];
        if (c.len > 0 and c[0] == ':') c = c[1..];
        if (c.len > 0 and c[c.len - 1] == ':') c = c[0 .. c.len - 1];
        if (c.len == 0) return null;
        for (c) |x| if (x != '-') return null;
    }
    return if (n == 0) null else n;
}

fn isDelimish(s: []const u8) bool {
    for (s) |c| if (c != '|' and c != '-' and c != ':' and !isSpace(c)) return false;
    return true;
}

const block_tags = std.StaticStringMap(void).initComptime(blk: {
    const names = [_][]const u8{ "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem", "nav", "noframes", "ol", "optgroup", "option", "p", "param", "search", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr", "track", "ul" };
    var kv: [names.len]struct { []const u8 } = undefined;
    for (names, 0..) |n, i| kv[i] = .{n};
    break :blk kv;
});

fn startsNoCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

fn htmlStart(s: []const u8) u32 {
    for ([_][]const u8{ "<script", "<pre", "<style", "<textarea" }) |t|
        if (startsNoCase(s, t) and (s.len == t.len or isSpace(s[t.len]) or s[t.len] == '>')) return 1;
    if (std.mem.startsWith(u8, s, "<!--")) return 2;
    if (std.mem.startsWith(u8, s, "<?")) return 3;
    if (std.mem.startsWith(u8, s, "<![CDATA[")) return 5;
    if (s.len > 2 and s[1] == '!' and std.ascii.isAlphabetic(s[2])) return 4;
    var i: usize = 1;
    if (i < s.len and s[i] == '/') i += 1;
    const from = i;
    while (i < s.len and std.ascii.isAlphanumeric(s[i])) i += 1;
    var low: [16]u8 = undefined;
    if (i > from and i - from <= low.len) {
        const name = loweredInto(&low, s[from..i]);
        if (block_tags.has(name) and (i == s.len or isSpace(s[i]) or s[i] == '>' or std.mem.startsWith(u8, s[i..], "/>"))) return 6;
        // Style tags work inside paragraphs here.
        if (styleTag(name) != null or std.mem.eql(u8, name, "br")) return 0;
    }
    if (tagEnd(s, 0)) |e| if (isBlank(s[e..])) return 7;
    return 0;
}

fn htmlEnds(kind: u32, s: []const u8) bool {
    return switch (kind) {
        1 => blk: {
            for ([_][]const u8{ "</script>", "</pre>", "</style>", "</textarea>" }) |t|
                if (std.ascii.findIgnoreCase(s, t) != null) break :blk true;
            break :blk false;
        },
        2 => std.mem.find(u8, s, "-->") != null,
        3 => std.mem.find(u8, s, "?>") != null,
        4 => std.mem.findScalar(u8, s, '>') != null,
        5 => std.mem.find(u8, s, "]]>") != null,
        else => false,
    };
}

/// End of a complete open or closing tag at `at`.
fn tagEnd(s: []const u8, at: usize) ?usize {
    var i = at + 1;
    const closing = i < s.len and s[i] == '/';
    if (closing) i += 1;
    if (i >= s.len or !std.ascii.isAlphabetic(s[i])) return null;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-')) i += 1;
    while (true) {
        const gap = i;
        while (i < s.len and (isSpace(s[i]) or s[i] == '\n')) i += 1;
        if (i >= s.len) return null;
        if (s[i] == '>') return i + 1;
        if (closing) return null;
        if (s[i] == '/') return if (i + 1 < s.len and s[i + 1] == '>') i + 2 else null;
        if (i == gap) return null;
        if (!std.ascii.isAlphabetic(s[i]) and s[i] != '_' and s[i] != ':') return null;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == ':' or s[i] == '.' or s[i] == '-')) i += 1;
        var j = i;
        while (j < s.len and (isSpace(s[j]) or s[j] == '\n')) j += 1;
        if (j >= s.len or s[j] != '=') continue;
        j += 1;
        while (j < s.len and (isSpace(s[j]) or s[j] == '\n')) j += 1;
        if (j >= s.len) return null;
        if (s[j] == '"' or s[j] == '\'') {
            i = (std.mem.findScalarPos(u8, s, j + 1, s[j]) orelse return null) + 1;
        } else {
            i = j;
            while (i < s.len and !isSpace(s[i]) and std.mem.findScalar(u8, "\n\"'=<>`", s[i]) == null) i += 1;
            if (i == j) return null;
        }
    }
}

fn styleTag(name: []const u8) ?Style {
    const Pair = struct { []const u8, Style };
    const tags = [_]Pair{
        .{ "b", .{ .bold = true } },      .{ "strong", .{ .bold = true } },   .{ "i", .{ .italic = true } },
        .{ "em", .{ .italic = true } },   .{ "s", .{ .strike = true } },      .{ "del", .{ .strike = true } },
        .{ "u", .{ .underline = true } }, .{ "ins", .{ .underline = true } }, .{ "mark", .{ .mark = true } },
        .{ "sup", .{ .sup = true } },     .{ "sub", .{ .sub = true } },       .{ "kbd", .{ .kbd = true } },
    };
    for (tags) |t| if (std.ascii.eqlIgnoreCase(t[0], name)) return t[1];
    return null;
}

// ── Labels, addresses, titles ────────────────────────────────────────────

/// Case and white space do not matter in labels. Null for an empty one.
fn labelHash(label: []const u8) ?u64 {
    if (label.len > 999) return null;
    var h: u64 = 0xcbf29ce484222325;
    var i: usize = 0;
    var gap = false;
    var any = false;
    while (i < label.len) {
        const c = label[i];
        if (isSpace(c) or c == '\n') {
            gap = any;
            i += 1;
            continue;
        }
        if (gap) h = (h ^ ' ') *% 0x100000001b3;
        gap = false;
        any = true;
        const d = decode(label[i..]);
        h = (h ^ fold(d.cp)) *% 0x100000001b3;
        i += d.len;
    }
    if (!any) return null;
    h ^= h >> 32;
    h *%= 0xd6e8feb86659fd93;
    return h ^ (h >> 32);
}

/// Simple case folding: Latin, Greek, Cyrillic.
pub fn fold(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z', 0xC0...0xD6, 0xD8...0xDE, 0x391...0x3A9, 0x410...0x42F => cp + 32,
        0x400...0x40F => cp + 80,
        0x3C2 => 0x3C3,
        0x100...0x12F, 0x132...0x137, 0x14A...0x177, 0x460...0x481, 0x48A...0x4BF, 0x4D0...0x52F, 0x1E00...0x1E95, 0x1EA0...0x1EFF => cp | 1,
        0x139...0x148, 0x179...0x17E => if (cp % 2 == 1) cp + 1 else cp,
        else => cp,
    };
}

/// Offset of the `]` that ends the label starting at `[`.
fn labelEnd(t: []const u8, at: usize) ?u32 {
    var i = at + 1;
    while (i < t.len and i - at <= 1000) : (i += 1) switch (t[i]) {
        '\\' => i += 1,
        '[' => return null,
        ']' => return @intCast(i),
        else => {},
    };
    return null;
}

const Range = struct { start: u32, end: u32, next: u32 };

fn parseDest(t: []const u8, at: usize) ?Range {
    var i = at;
    if (i >= t.len) return null;
    if (t[i] == '<') {
        i += 1;
        while (i < t.len) : (i += 1) switch (t[i]) {
            '>' => return .{ .start = @intCast(at + 1), .end = @intCast(i), .next = @intCast(i + 1) },
            '<', '\n' => return null,
            '\\' => i += 1,
            else => {},
        };
        return null;
    }
    var nest: u32 = 0;
    while (i < t.len) : (i += 1) switch (t[i]) {
        '\\' => if (i + 1 < t.len and isPunct(t[i + 1])) {
            i += 1;
        },
        '(' => {
            nest += 1;
            if (nest > 32) return null;
        },
        ')' => {
            if (nest == 0) break;
            nest -= 1;
        },
        0...' ', 0x7F => break,
        else => {},
    };
    i = @min(i, t.len);
    if (nest != 0 or i == at) return null;
    return .{ .start = @intCast(at), .end = @intCast(i), .next = @intCast(i) };
}

fn parseTitle(t: []const u8, at: usize) ?Range {
    if (at >= t.len) return null;
    const close: u8 = switch (t[at]) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var i = at + 1;
    while (i < t.len) : (i += 1) {
        if (t[i] == close) return .{ .start = @intCast(at + 1), .end = @intCast(i), .next = @intCast(i + 1) };
        if (t[i] == '(' and close == ')') return null;
        if (t[i] == '\\') i += 1;
    }
    return null;
}

fn skipWs(t: []const u8, at: usize) usize {
    var i = at;
    while (i < t.len and (isSpace(t[i]) or t[i] == '\n')) i += 1;
    return i;
}

const DefRange = struct { label_end: u32, dest_start: u32, dest_end: u32, title_start: u32, title_end: u32, next: u32 };
fn parseDef(t: []const u8) ?DefRange {
    if (t.len < 4 or t[0] != '[' or t[1] == '^') return null;
    const e = labelEnd(t, 0) orelse return null;
    if (isBlank(t[1..e]) or e + 1 >= t.len or t[e + 1] != ':') return null;
    const d = parseDest(t, skipWs(t, e + 2)) orelse return null;
    const line = std.mem.findScalarPos(u8, t, d.next, '\n') orelse t.len;
    const plain_end = isBlank(t[d.next..line]);
    var r: DefRange = .{ .label_end = e, .dest_start = d.start, .dest_end = d.end, .title_start = 0, .title_end = 0, .next = @intCast(@min(line + 1, t.len)) };
    const at = skipWs(t, d.next);
    if (at > d.next) if (parseTitle(t, at)) |title| {
        const stop = std.mem.findScalarPos(u8, t, title.next, '\n') orelse t.len;
        if (isBlank(t[title.next..stop])) {
            r.title_start = title.start;
            r.title_end = title.end;
            r.next = @intCast(@min(stop + 1, t.len));
            return r;
        }
    };
    return if (plain_end) r else null;
}

// ── Characters ───────────────────────────────────────────────────────────

pub const Decoded = struct { cp: u21, len: u8 };
/// One character; a malformed byte reads as U+FFFD and is one byte long.
pub fn decode(s: []const u8) Decoded {
    const c = s[0];
    if (c < 0x80) return .{ .cp = c, .len = 1 };
    const bad: Decoded = .{ .cp = 0xFFFD, .len = 1 };
    const n: u8 = if (c >= 0xC2 and c < 0xE0) 2 else if (c >= 0xE0 and c < 0xF0) 3 else if (c >= 0xF0 and c < 0xF5) 4 else return bad;
    if (s.len < n) return bad;
    var cp: u32 = c & (@as(u8, 0x7F) >> @intCast(n));
    for (s[1..n]) |x| {
        if (x & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (x & 0x3F);
    }
    if ((n == 3 and cp < 0x800) or (n == 4 and (cp < 0x10000 or cp > 0x10FFFF)) or (cp >= 0xD800 and cp < 0xE000)) return bad;
    return .{ .cp = @intCast(cp), .len = n };
}

pub fn encode(cp: u21, out: *[4]u8) u3 {
    return std.unicode.utf8Encode(cp, out) catch std.unicode.utf8Encode(0xFFFD, out) catch unreachable;
}

fn before(t: []const u8, i: usize) u21 {
    if (i == 0) return '\n';
    var k = i - 1;
    while (k > 0 and i - k < 4 and t[k] & 0xC0 == 0x80) k -= 1;
    const d = decode(t[k..i]);
    return if (k + d.len == i) d.cp else 0xFFFD;
}
fn after(t: []const u8, i: usize) u21 {
    return if (i >= t.len) '\n' else decode(t[i..]).cp;
}
pub fn isWhite(cp: u21) bool {
    return switch (cp) {
        ' ', '\t'...'\r', 0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}
/// Punctuation and symbols, by range for what is outside ASCII.
pub fn isPunctuation(cp: u21) bool {
    if (cp < 0x80) return isPunct(@intCast(cp));
    return switch (cp) {
        0xA1...0xA9, 0xAB, 0xAC, 0xAE...0xB1, 0xB4, 0xB6...0xB8, 0xBB, 0xBF, 0xD7, 0xF7 => true,
        0x2010...0x2027, 0x2030...0x205E, 0x20A0...0x20C0, 0x2100...0x2101, 0x2190...0x23FF, 0x2500...0x2775, 0x2794...0x2BFF => true,
        0x3001...0x3003, 0x3008...0x3020, 0x3030, 0x30FB, 0xFE10...0xFE1F, 0xFE30...0xFE6B => true,
        0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65, 0xFFE0...0xFFEE => true,
        0x1F000...0x1FAFF => true,
        else => false,
    };
}
/// Scripts written without spaces between words.
pub fn isCjk(cp: u21) bool {
    return switch (cp) {
        0x1100...0x11FF, 0x2E80...0x2FDF, 0x3001...0x303F, 0x3040...0x30FF, 0x3100...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA960...0xA97F, 0xAC00...0xD7FF, 0xF900...0xFAFF, 0xFF01...0xFFEF, 0x20000...0x3FFFF => true,
        else => false,
    };
}

const Entity = struct { cp: u21, next: usize };
fn parseEntity(t: []const u8, at: usize) ?Entity {
    var i = at + 1;
    if (i >= t.len) return null;
    if (t[i] == '#') {
        i += 1;
        const hex = i < t.len and (t[i] == 'x' or t[i] == 'X');
        if (hex) i += 1;
        const from = i;
        var v: u32 = 0;
        const most: usize = if (hex) 6 else 7;
        while (i < t.len and i - from < most) : (i += 1) {
            const d = std.fmt.charToDigit(t[i], if (hex) 16 else 10) catch break;
            v = v * (if (hex) @as(u32, 16) else 10) + d;
        }
        if (i == from or i >= t.len or t[i] != ';') return null;
        if (v == 0 or v > 0x10FFFF or (v >= 0xD800 and v < 0xE000)) v = 0xFFFD;
        return .{ .cp = @intCast(v), .next = i + 1 };
    }
    const from = i;
    while (i < t.len and i - from < 24 and std.ascii.isAlphanumeric(t[i])) i += 1;
    if (i == from or i >= t.len or t[i] != ';') return null;
    const cp = entities.get(t[from..i]) orelse return null;
    return .{ .cp = cp, .next = i + 1 };
}

/// The names that occur in practice; others stay visible as written.
const entities = std.StaticStringMap(u21).initComptime(.{
    .{ "amp", '&' },        .{ "lt", '<' },        .{ "gt", '>' },        .{ "quot", '"' },            .{ "apos", '\'' },     .{ "nbsp", 0xA0 },
    .{ "AMP", '&' },        .{ "LT", '<' },        .{ "GT", '>' },        .{ "QUOT", '"' },            .{ "COPY", 0xA9 },     .{ "REG", 0xAE },
    .{ "iexcl", 0xA1 },     .{ "cent", 0xA2 },     .{ "pound", 0xA3 },    .{ "curren", 0xA4 },         .{ "yen", 0xA5 },      .{ "brvbar", 0xA6 },
    .{ "sect", 0xA7 },      .{ "uml", 0xA8 },      .{ "copy", 0xA9 },     .{ "ordf", 0xAA },           .{ "laquo", 0xAB },    .{ "not", 0xAC },
    .{ "shy", 0xAD },       .{ "reg", 0xAE },      .{ "macr", 0xAF },     .{ "deg", 0xB0 },            .{ "plusmn", 0xB1 },   .{ "sup2", 0xB2 },
    .{ "sup3", 0xB3 },      .{ "acute", 0xB4 },    .{ "micro", 0xB5 },    .{ "para", 0xB6 },           .{ "middot", 0xB7 },   .{ "cedil", 0xB8 },
    .{ "sup1", 0xB9 },      .{ "ordm", 0xBA },     .{ "raquo", 0xBB },    .{ "frac14", 0xBC },         .{ "frac12", 0xBD },   .{ "frac34", 0xBE },
    .{ "iquest", 0xBF },    .{ "Agrave", 0xC0 },   .{ "Aacute", 0xC1 },   .{ "Acirc", 0xC2 },          .{ "Atilde", 0xC3 },   .{ "Auml", 0xC4 },
    .{ "Aring", 0xC5 },     .{ "AElig", 0xC6 },    .{ "Ccedil", 0xC7 },   .{ "Egrave", 0xC8 },         .{ "Eacute", 0xC9 },   .{ "Ecirc", 0xCA },
    .{ "Euml", 0xCB },      .{ "Igrave", 0xCC },   .{ "Iacute", 0xCD },   .{ "Icirc", 0xCE },          .{ "Iuml", 0xCF },     .{ "ETH", 0xD0 },
    .{ "Ntilde", 0xD1 },    .{ "Ograve", 0xD2 },   .{ "Oacute", 0xD3 },   .{ "Ocirc", 0xD4 },          .{ "Otilde", 0xD5 },   .{ "Ouml", 0xD6 },
    .{ "times", 0xD7 },     .{ "Oslash", 0xD8 },   .{ "Ugrave", 0xD9 },   .{ "Uacute", 0xDA },         .{ "Ucirc", 0xDB },    .{ "Uuml", 0xDC },
    .{ "Yacute", 0xDD },    .{ "THORN", 0xDE },    .{ "szlig", 0xDF },    .{ "agrave", 0xE0 },         .{ "aacute", 0xE1 },   .{ "acirc", 0xE2 },
    .{ "atilde", 0xE3 },    .{ "auml", 0xE4 },     .{ "aring", 0xE5 },    .{ "aelig", 0xE6 },          .{ "ccedil", 0xE7 },   .{ "egrave", 0xE8 },
    .{ "eacute", 0xE9 },    .{ "ecirc", 0xEA },    .{ "euml", 0xEB },     .{ "igrave", 0xEC },         .{ "iacute", 0xED },   .{ "icirc", 0xEE },
    .{ "iuml", 0xEF },      .{ "eth", 0xF0 },      .{ "ntilde", 0xF1 },   .{ "ograve", 0xF2 },         .{ "oacute", 0xF3 },   .{ "ocirc", 0xF4 },
    .{ "otilde", 0xF5 },    .{ "ouml", 0xF6 },     .{ "divide", 0xF7 },   .{ "oslash", 0xF8 },         .{ "ugrave", 0xF9 },   .{ "uacute", 0xFA },
    .{ "ucirc", 0xFB },     .{ "uuml", 0xFC },     .{ "yacute", 0xFD },   .{ "thorn", 0xFE },          .{ "yuml", 0xFF },     .{ "Dcaron", 0x10E },
    .{ "OElig", 0x152 },    .{ "oelig", 0x153 },   .{ "Scaron", 0x160 },  .{ "scaron", 0x161 },        .{ "Yuml", 0x178 },    .{ "fnof", 0x192 },
    .{ "circ", 0x2C6 },     .{ "tilde", 0x2DC },   .{ "Alpha", 0x391 },   .{ "Beta", 0x392 },          .{ "Gamma", 0x393 },   .{ "Delta", 0x394 },
    .{ "Epsilon", 0x395 },  .{ "Zeta", 0x396 },    .{ "Eta", 0x397 },     .{ "Theta", 0x398 },         .{ "Iota", 0x399 },    .{ "Kappa", 0x39A },
    .{ "Lambda", 0x39B },   .{ "Mu", 0x39C },      .{ "Nu", 0x39D },      .{ "Xi", 0x39E },            .{ "Omicron", 0x39F }, .{ "Pi", 0x3A0 },
    .{ "Rho", 0x3A1 },      .{ "Sigma", 0x3A3 },   .{ "Tau", 0x3A4 },     .{ "Upsilon", 0x3A5 },       .{ "Phi", 0x3A6 },     .{ "Chi", 0x3A7 },
    .{ "Psi", 0x3A8 },      .{ "Omega", 0x3A9 },   .{ "alpha", 0x3B1 },   .{ "beta", 0x3B2 },          .{ "gamma", 0x3B3 },   .{ "delta", 0x3B4 },
    .{ "epsilon", 0x3B5 },  .{ "zeta", 0x3B6 },    .{ "eta", 0x3B7 },     .{ "theta", 0x3B8 },         .{ "iota", 0x3B9 },    .{ "kappa", 0x3BA },
    .{ "lambda", 0x3BB },   .{ "mu", 0x3BC },      .{ "nu", 0x3BD },      .{ "xi", 0x3BE },            .{ "omicron", 0x3BF }, .{ "pi", 0x3C0 },
    .{ "rho", 0x3C1 },      .{ "sigmaf", 0x3C2 },  .{ "sigma", 0x3C3 },   .{ "tau", 0x3C4 },           .{ "upsilon", 0x3C5 }, .{ "phi", 0x3C6 },
    .{ "chi", 0x3C7 },      .{ "psi", 0x3C8 },     .{ "omega", 0x3C9 },   .{ "thetasym", 0x3D1 },      .{ "piv", 0x3D6 },     .{ "ensp", 0x2002 },
    .{ "emsp", 0x2003 },    .{ "thinsp", 0x2009 }, .{ "zwnj", 0x200C },   .{ "zwj", 0x200D },          .{ "lrm", 0x200E },    .{ "rlm", 0x200F },
    .{ "ndash", 0x2013 },   .{ "mdash", 0x2014 },  .{ "lsquo", 0x2018 },  .{ "rsquo", 0x2019 },        .{ "sbquo", 0x201A },  .{ "ldquo", 0x201C },
    .{ "rdquo", 0x201D },   .{ "bdquo", 0x201E },  .{ "dagger", 0x2020 }, .{ "Dagger", 0x2021 },       .{ "bull", 0x2022 },   .{ "hellip", 0x2026 },
    .{ "permil", 0x2030 },  .{ "prime", 0x2032 },  .{ "Prime", 0x2033 },  .{ "lsaquo", 0x2039 },       .{ "rsaquo", 0x203A }, .{ "oline", 0x203E },
    .{ "frasl", 0x2044 },   .{ "euro", 0x20AC },   .{ "image", 0x2111 },  .{ "weierp", 0x2118 },       .{ "real", 0x211C },   .{ "trade", 0x2122 },
    .{ "alefsym", 0x2135 }, .{ "larr", 0x2190 },   .{ "uarr", 0x2191 },   .{ "rarr", 0x2192 },         .{ "darr", 0x2193 },   .{ "harr", 0x2194 },
    .{ "crarr", 0x21B5 },   .{ "lArr", 0x21D0 },   .{ "uArr", 0x21D1 },   .{ "rArr", 0x21D2 },         .{ "dArr", 0x21D3 },   .{ "hArr", 0x21D4 },
    .{ "forall", 0x2200 },  .{ "part", 0x2202 },   .{ "exist", 0x2203 },  .{ "empty", 0x2205 },        .{ "nabla", 0x2207 },  .{ "isin", 0x2208 },
    .{ "notin", 0x2209 },   .{ "ni", 0x220B },     .{ "prod", 0x220F },   .{ "sum", 0x2211 },          .{ "minus", 0x2212 },  .{ "lowast", 0x2217 },
    .{ "radic", 0x221A },   .{ "prop", 0x221D },   .{ "infin", 0x221E },  .{ "ang", 0x2220 },          .{ "and", 0x2227 },    .{ "or", 0x2228 },
    .{ "cap", 0x2229 },     .{ "cup", 0x222A },    .{ "int", 0x222B },    .{ "there4", 0x2234 },       .{ "sim", 0x223C },    .{ "cong", 0x2245 },
    .{ "asymp", 0x2248 },   .{ "ne", 0x2260 },     .{ "equiv", 0x2261 },  .{ "le", 0x2264 },           .{ "ge", 0x2265 },     .{ "sub", 0x2282 },
    .{ "sup", 0x2283 },     .{ "nsub", 0x2284 },   .{ "sube", 0x2286 },   .{ "supe", 0x2287 },         .{ "oplus", 0x2295 },  .{ "otimes", 0x2297 },
    .{ "perp", 0x22A5 },    .{ "sdot", 0x22C5 },   .{ "lceil", 0x2308 },  .{ "rceil", 0x2309 },        .{ "lfloor", 0x230A }, .{ "rfloor", 0x230B },
    .{ "lang", 0x27E8 },    .{ "rang", 0x27E9 },   .{ "loz", 0x25CA },    .{ "spades", 0x2660 },       .{ "clubs", 0x2663 },  .{ "hearts", 0x2665 },
    .{ "diams", 0x2666 },   .{ "check", 0x2713 },  .{ "cross", 0x2717 },  .{ "star", 0x2606 },         .{ "starf", 0x2605 },  .{ "phone", 0x260E },
    .{ "num", '#' },        .{ "dollar", '$' },    .{ "percnt", '%' },    .{ "ast", '*' },             .{ "lowbar", '_' },    .{ "vert", '|' },
    .{ "lbrace", '{' },     .{ "rbrace", '}' },    .{ "lbrack", '[' },    .{ "rbrack", ']' },          .{ "bsol", '\\' },     .{ "sol", '/' },
    .{ "colon", ':' },      .{ "semi", ';' },      .{ "comma", ',' },     .{ "period", '.' },          .{ "excl", '!' },      .{ "quest", '?' },
    .{ "commat", '@' },     .{ "equals", '=' },    .{ "plus", '+' },      .{ "grave", '`' },           .{ "Hat", '^' },       .{ "lpar", '(' },
    .{ "rpar", ')' },       .{ "NewLine", '\n' },  .{ "Tab", '\t' },      .{ "HilbertSpace", 0x210B },
});

// ── Inline parser ────────────────────────────────────────────────────────

const special = blk: {
    var s: [256]bool = @splat(false);
    for ("\n\\`$*_~[!]<&hHwWfF@") |c| s[c] = true;
    break :blk s;
};

/// The next closing mark after some point; finding none is remembered too.
const Closer = struct {
    from: u32 = 0,
    at: u32 = 0,
    known: bool = false,
};

const Inline = struct {
    p: *Parser,
    t: []const u8,
    base: u32,
    block: u32,
    first: u32,
    tail: bool,
    cell: bool,
    i: u32 = 0,
    from: u32 = 0,
    n_delims: u32 = 0,
    last: i32 = -1,
    n_brackets: u32 = 0,
    /// Link openers below this index cannot open a link any more.
    dead_below: u32 = 0,
    ticks: [81]u32 = @splat(0),
    ticks_known: bool = false,
    close_dollar: Closer = .{},
    close_dollars: Closer = .{},
    close_paren: Closer = .{},
    close_square: Closer = .{},
    no_comment: bool = false,
    no_pi: bool = false,
    no_cdata: bool = false,

    fn emit(x: *Inline, kind: SpanKind, start: usize, end: usize) Error!*Span {
        const p = x.p;
        if (p.n_spans == p.s.spans.len) return error.SpansFull;
        const s = &p.s.spans[p.n_spans];
        s.* = .{ .kind = kind, .start = x.base + @as(u32, @intCast(start)), .end = x.base + @as(u32, @intCast(end)) };
        p.n_spans += 1;
        return s;
    }

    fn flush(x: *Inline, to: usize) Error!void {
        if (to > x.from) _ = try x.emit(.text, x.from, to);
        x.from = @intCast(to);
    }

    fn skipTo(x: *Inline, to: usize) void {
        x.i = @intCast(to);
        x.from = x.i;
    }

    fn addLink(x: *Inline, l: Link) Error!u32 {
        const p = x.p;
        if (p.n_links == p.s.links.len) return error.LinksFull;
        p.s.links[p.n_links] = l;
        p.n_links += 1;
        return p.n_links - 1;
    }

    fn run(x: *Inline) Error!void {
        const t = x.t;
        while (x.i < t.len) {
            const c = t[x.i];
            if (!special[c]) {
                x.i += 1;
                continue;
            }
            switch (c) {
                '\n' => try x.newline(),
                '\\' => try x.backslash(),
                '`' => try x.codeSpan(),
                '$' => try x.dollar(),
                '*', '_', '~' => try x.delimiter(c),
                '[' => try x.openBracket(false),
                '!' => if (x.i + 1 < t.len and t[x.i + 1] == '[') try x.openBracket(true) else {
                    x.i += 1;
                },
                ']' => try x.closeBracket(),
                '<' => try x.angle(),
                '&' => if (parseEntity(t, x.i)) |e| {
                    try x.flush(x.i);
                    const s = try x.emit(.entity, x.i, e.next);
                    s.aux = e.cp;
                    x.skipTo(e.next);
                } else {
                    x.i += 1;
                },
                '@' => try x.email(),
                else => try x.bareLink(),
            }
        }
        try x.flush(t.len);
        if (x.tail) x.tailMarks();
        x.emphasis(-1, 0);
        if (x.tail) x.tailStyles();
        x.finish();
    }

    fn newline(x: *Inline) Error!void {
        const t = x.t;
        var e = x.i;
        while (e > x.from and isSpace(t[e - 1])) e -= 1;
        var spaces: u32 = 0;
        var k = x.i;
        while (k > e and t[k - 1] == ' ') : (k -= 1) spaces += 1;
        const at = x.i;
        try x.flush(e);
        _ = try x.emit(if (spaces >= 2) .hard_break else .soft_break, at, at + 1);
        x.skipTo(skipWs(t, at));
    }

    fn backslash(x: *Inline) Error!void {
        const t = x.t;
        const n = x.i + 1;
        if (n >= t.len) {
            if (x.tail) {
                try x.flush(x.i);
                x.skipTo(n);
            } else x.i += 1;
            return;
        }
        const c = t[n];
        if (c == '\n') {
            try x.flush(x.i);
            _ = try x.emit(.hard_break, x.i, n + 1);
            return x.skipTo(skipWs(t, n));
        }
        if (c == '(' or c == '[') {
            const close = x.find(if (c == '(') &x.close_paren else &x.close_square, if (c == '(') "\\)" else "\\]", n + 1);
            if (close) |e| if (hasWord(t[n + 1 .. e])) return x.math(n + 1, e, e + 2, c == '[', false);
            if (x.tail and close == null and (n + 1 == t.len or isSpace(t[n + 1]) or looksMath(t[n + 1 ..])))
                return x.math(n + 1, t.len, t.len, c == '[', true);
        }
        if (isPunct(c)) {
            try x.flush(x.i);
            x.from = n;
            x.i = n + 1;
        } else x.i += 1;
    }

    /// Next occurrence of `what` at or after `at`, each stretch searched once.
    fn find(x: *Inline, c: *Closer, what: []const u8, at: usize) ?u32 {
        if (!(c.known and at >= c.from and at <= c.at)) {
            c.from = @intCast(at);
            var i = at;
            // `\\]` is an escaped backslash and a bracket, not a closing mark.
            while (std.mem.findPos(u8, x.t, i, what)) |hit| {
                i = hit;
                if (what[0] != '\\' or runBack(x.t[at..hit]) % 2 == 0) break;
                i = hit + 1;
            } else i = x.t.len;
            c.at = @intCast(i);
            c.known = true;
        }
        return if (c.at < x.t.len) c.at else null;
    }

    fn math(x: *Inline, start: usize, end: usize, next: usize, display: bool, open: bool) Error!void {
        const from = x.i;
        try x.flush(from);
        var e = end;
        while (e > start and isWhite(x.t[e - 1])) e -= 1;
        var s = start;
        while (s < e and isWhite(x.t[s])) s += 1;
        if (e > s) {
            const span = try x.emit(if (display) .math_display else .math, s, e);
            span.open = open;
        }
        x.skipTo(next);
    }

    fn dollar(x: *Inline) Error!void {
        const t = x.t;
        const at = x.i;
        const n = runLen(t[at..], '$');
        if (n == 2) {
            if (x.find(&x.close_dollars, "$$", at + 2)) |e| {
                if (!isBlank(t[at + 2 .. e])) return x.math(at + 2, e, e + 2, true, false);
            } else if (x.tail) return x.math(at + 2, t.len, t.len, true, true);
        }
        if (n != 1) {
            x.i += n;
            return;
        }
        // An opening mark touches its formula and does not follow a word.
        const prev = before(t, at);
        if (at + 1 == t.len and x.tail) {
            try x.flush(at);
            return x.skipTo(at + 1);
        }
        if (at + 1 >= t.len or isWhite(t[at + 1]) or (prev < 0x80 and std.ascii.isAlphanumeric(@intCast(prev)))) {
            x.i += 1;
            return;
        }
        const close = x.findDollar(at + 1);
        if (close) |e| {
            if (e > at + 1 and !isPrice(t[at + 1 .. e])) return x.math(at + 1, e, e + 1, false, false);
        } else if (x.tail and looksMath(t[at + 1 ..])) return x.math(at + 1, t.len, t.len, false, true);
        x.i += 1;
    }

    fn findDollar(x: *Inline, at: usize) ?u32 {
        const c = &x.close_dollar;
        const t = x.t;
        if (!(c.known and at >= c.from and at <= c.at)) {
            c.from = @intCast(at);
            c.known = true;
            var i = at;
            while (i < t.len) : (i += 1) {
                if (t[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (t[i] != '$' or isWhite(t[i - 1])) continue;
                if (i + 1 < t.len and (std.ascii.isDigit(t[i + 1]) or t[i + 1] == '$')) continue;
                break;
            }
            c.at = @intCast(@min(i, t.len));
        }
        return if (c.at < t.len) c.at else null;
    }

    fn codeSpan(x: *Inline) Error!void {
        const t = x.t;
        const at = x.i;
        const n = runLen(t[at..], '`');
        const open = at + n;
        var close: ?u32 = null;
        if (n <= 80 and !(x.ticks_known and x.ticks[n] <= at)) {
            var i = open;
            while (i < t.len) {
                if (t[i] != '`') {
                    i += 1;
                    continue;
                }
                const m = runLen(t[i..], '`');
                if (m <= 80) x.ticks[m] = i;
                if (m == n) {
                    close = i;
                    break;
                }
                i += m;
            } else x.ticks_known = true;
        }
        if (close) |e| {
            try x.flush(at);
            try x.code(open, e, false);
            return x.skipTo(e + n);
        }
        if (x.tail and n <= 80) {
            try x.flush(at);
            var e: u32 = @intCast(t.len);
            while (e > open and t[e - 1] == '`') e -= 1;
            try x.code(open, e, true);
            return x.skipTo(t.len);
        }
        x.i = open;
    }

    fn code(x: *Inline, start: u32, end: u32, open: bool) Error!void {
        const t = x.t;
        var s = start;
        var e = end;
        if (e > s + 1 and isWhite(t[s]) and isWhite(t[e - 1]) and !isBlank(t[s..e])) {
            s += 1;
            e -= 1;
        }
        var i = s;
        while (i < e) {
            if (t[i] == '\n') {
                if (i > s) _ = try x.emit(.code, s, i);
                const b = try x.emit(.soft_break, i, i + 1);
                b.aux = 1;
                i = @intCast(@min(skipWs(t, i), e));
                s = i;
                continue;
            }
            // A bar in a table cell is escaped even inside code.
            if (x.cell and t[i] == '\\' and i + 1 < e and t[i + 1] == '|') {
                if (i > s) _ = try x.emit(.code, s, i);
                s = i + 1;
                i += 2;
                continue;
            }
            i += 1;
        }
        if (e > s) {
            const sp = try x.emit(.code, s, e);
            sp.open = open;
        }
    }

    fn delimiter(x: *Inline, c: u8) Error!void {
        const t = x.t;
        const at = x.i;
        const n = runLen(t[at..], c);
        const prev = before(t, at);
        const next = after(t, at + n);
        const pw = isWhite(prev);
        const nw = isWhite(next);
        const pp = isPunctuation(prev);
        const np = isPunctuation(next);
        const left = !nw and (!np or pw or pp or isCjk(prev));
        const right = !pw and (!pp or nw or np or isCjk(next));
        var can_open = left;
        var can_close = right;
        if (c == '_') {
            can_open = left and (!right or pp);
            can_close = right and (!left or np);
        }
        const at_end = x.tail and at + n == t.len;
        x.i += n;
        if (c == '~' and n > 2) return;
        if (!can_open and !can_close and !at_end) return;
        const p = x.p;
        if (x.n_delims == p.s.delims.len) return;
        try x.flush(at);
        const s = try x.emit(.delim, at, at + n);
        s.aux = x.n_delims;
        x.from = at + n;
        p.s.delims[x.n_delims] = .{ .span = p.n_spans - 1, .prev = x.last, .next = -1, .orig = n, .left = n, .ch = c, .can_open = can_open, .can_close = can_close };
        if (x.last >= 0) p.s.delims[@intCast(x.last)].next = @intCast(x.n_delims);
        x.last = @intCast(x.n_delims);
        x.n_delims += 1;
    }

    fn unlink(x: *Inline, d: *Delim) void {
        const ds = x.p.s.delims;
        if (d.prev >= 0) ds[@intCast(d.prev)].next = d.next;
        if (d.next >= 0) ds[@intCast(d.next)].prev = d.prev else x.last = d.prev;
    }

    /// The delimiter-run algorithm of the specification, over the runs after
    /// `bottom`. `first` is the lowest run index to look at.
    fn emphasis(x: *Inline, bottom: i32, first: u32) void {
        const ds = x.p.s.delims;
        if (first >= x.n_delims) return;
        var floor: [3][2][3]i32 = @splat(@splat(@splat(bottom)));
        var at: i32 = if (bottom < 0) x.head(first) else ds[@intCast(bottom)].next;
        while (at >= 0) {
            const c = &ds[@intCast(at)];
            if (!c.can_close) {
                at = c.next;
                continue;
            }
            const row: usize = switch (c.ch) {
                '*' => 0,
                '_' => 1,
                else => 2,
            };
            const lowest = &floor[row][@intFromBool(c.can_open)][c.orig % 3];
            var o = c.prev;
            const found = while (o > bottom and o > lowest.*) : (o = ds[@intCast(o)].prev) {
                const d = &ds[@intCast(o)];
                if (d.ch != c.ch or !d.can_open) continue;
                if (c.ch == '~') {
                    if (d.orig == c.orig) break true else continue;
                }
                const odd = (c.can_open or d.can_close) and (c.orig + d.orig) % 3 == 0 and (c.orig % 3 != 0 or d.orig % 3 != 0);
                if (!odd) break true;
            } else false;
            if (!found) {
                const next = c.next;
                lowest.* = c.prev;
                if (!c.can_open) x.unlink(c);
                at = next;
                continue;
            }
            const d = &ds[@intCast(o)];
            var use: u32 = if (c.left >= 2 and d.left >= 2) 2 else 1;
            if (c.ch == '~') {
                use = c.left;
                d.open_strike = true;
                c.close_strike = true;
            } else if (use == 2) {
                d.open_bold += 1;
                c.close_bold += 1;
            } else {
                d.open_ital += 1;
                c.close_ital += 1;
            }
            d.left -= use;
            c.left -= use;
            c.close_used += use;
            d.next = at;
            c.prev = o;
            if (d.left == 0) x.unlink(d);
            if (c.left == 0) {
                const next = c.next;
                x.unlink(c);
                at = next;
            }
        }
    }

    /// The first run still in the list, at or after `first`.
    fn head(x: *Inline, first: u32) i32 {
        var k = x.last;
        if (k < first) return -1;
        // The list is walked from its end once per call, over runs that the
        // caller is about to process anyway.
        while (x.p.s.delims[@intCast(k)].prev >= first) k = x.p.s.delims[@intCast(k)].prev;
        return k;
    }

    fn openBracket(x: *Inline, image: bool) Error!void {
        const t = x.t;
        const at = x.i;
        const p = x.p;
        if (!image) if (footnoteLabel(t[at..])) |n| {
            try x.flush(at);
            _ = try x.emit(.footnote_ref, at + 2, at + n);
            return x.skipTo(at + n + 1);
        } else if (x.tail and t.len - at < 24 and std.mem.startsWith(u8, t[at..], "[^") and std.mem.findAny(u8, t[at..], " \n]") == null) {
            try x.flush(at);
            return x.skipTo(t.len);
        };
        const w: u32 = if (image) 2 else 1;
        if (x.n_brackets == p.s.brackets.len) {
            x.i += w;
            return;
        }
        try x.flush(at);
        _ = try x.emit(.text, at, at + w);
        if (x.n_brackets > 0) p.s.brackets[x.n_brackets - 1].bracket_after = true;
        p.s.brackets[x.n_brackets] = .{ .span = p.n_spans - 1, .delim_at = x.n_delims, .prev_active = x.last, .pos = at + w, .image = image };
        x.n_brackets += 1;
        x.skipTo(at + w);
    }

    const Target = struct { link: Link, next: usize };

    fn target(x: *Inline, b: Bracket) ?Target {
        const t = x.t;
        const at = x.i;
        const base = x.base;
        if (at + 1 < t.len and t[at + 1] == '(') direct: {
            var i = skipWs(t, at + 2);
            var l: Link = .{ .dest_start = base, .dest_end = base, .kind = .inline_link };
            if (i < t.len and t[i] != ')') {
                const d = parseDest(t, i) orelse break :direct;
                l.dest_start = base + d.start;
                l.dest_end = base + d.end;
                i = skipWs(t, d.next);
                if (i > d.next) if (parseTitle(t, i)) |title| {
                    l.title_start = base + title.start;
                    l.title_end = base + title.end;
                    i = skipWs(t, title.next);
                };
            }
            if (i < t.len and t[i] == ')') return .{ .link = l, .next = i + 1 };
        }
        var label = t[b.pos..at];
        var next: usize = at + 1;
        var usable = !b.bracket_after;
        if (next < t.len and t[next] == '[') if (labelEnd(t, next)) |e| {
            if (!isBlank(t[next + 1 .. e])) {
                label = t[next + 1 .. e];
                usable = true;
            }
            next = e + 1;
        };
        if (!usable) return null;
        const d = x.p.findDef(label, x.block) orelse return null;
        return .{ .link = .{ .dest_start = d.dest_start, .dest_end = d.dest_end, .title_start = d.title_start, .title_end = d.title_end, .kind = .reference }, .next = next };
    }

    fn closeBracket(x: *Inline) Error!void {
        const t = x.t;
        const p = x.p;
        const at = x.i;
        if (x.n_brackets == 0) {
            x.i += 1;
            return;
        }
        const k = x.n_brackets - 1;
        const b = p.s.brackets[k];
        const dead = !b.image and k < x.dead_below;
        x.dead_below = @min(x.dead_below, k);
        if (dead) {
            x.n_brackets = k;
            x.i += 1;
            return;
        }
        var to = x.target(b);
        if (to == null and x.tail) to: {
            // `[text](addr` and `[text]` at the very end: a link in the making.
            if (at + 1 == t.len) {
                if (b.pos < 2 or b.image or !isWord(t[b.pos - 2])) {
                    try x.flush(at);
                    p.s.spans[b.span].kind = .hidden;
                    x.n_brackets = k;
                    x.skipTo(at + 1);
                    return;
                }
                break :to;
            }
            if (t[at + 1] != '(' and t[at + 1] != '[') break :to;
            const rest = t[at + 2 ..];
            for (rest) |c| if (c == ')' or c == ']' or c == '\n') break :to;
            const s = x.base + @as(u32, @intCast(at + 2));
            to = .{ .link = .{ .dest_start = s, .dest_end = s + @as(u32, @intCast(std.mem.findAny(u8, rest, " \t") orelse rest.len)), .kind = .inline_link, .open = true }, .next = t.len };
        }
        const hit = to orelse {
            x.n_brackets = k;
            x.i += 1;
            return;
        };
        try x.flush(at);
        const link = try x.addLink(hit.link);
        if (b.image) {
            // The alternative text replaces everything inside.
            p.n_spans = b.span;
            x.n_delims = b.delim_at;
            x.last = b.prev_active;
            if (x.last >= 0) p.s.delims[@intCast(x.last)].next = -1;
            const s = try x.emit(.image, b.pos, at);
            s.aux = link;
            s.open = hit.link.open;
        } else {
            x.emphasis(b.prev_active, b.delim_at);
            x.last = b.prev_active;
            if (x.last >= 0) p.s.delims[@intCast(x.last)].next = -1;
            p.s.spans[b.span].kind = .hidden;
            for (p.s.spans[b.span + 1 .. p.n_spans]) |*s| s.link = link;
            x.dead_below = k;
        }
        x.n_brackets = k;
        x.skipTo(hit.next);
    }

    fn angle(x: *Inline) Error!void {
        const t = x.t;
        const at = x.i;
        const rest = t[at..];
        if (rest.len > 1) {
            // <scheme:address> and <name@host>
            var i: usize = 1;
            while (i < rest.len and rest[i] > ' ' and rest[i] != '<' and rest[i] != '>' and rest[i] != 0x7F) i += 1;
            if (i < rest.len and rest[i] == '>') {
                const inner = rest[1..i];
                const kind: ?LinkKind = if (isUri(inner)) .autolink else if (isEmail(inner)) .email else null;
                if (kind) |k| {
                    try x.flush(at);
                    const s = x.base + at + 1;
                    const link = try x.addLink(.{ .dest_start = s, .dest_end = s + @as(u32, @intCast(inner.len)), .kind = k });
                    const sp = try x.emit(.text, at + 1, at + i);
                    sp.link = link;
                    return x.skipTo(at + i + 1);
                }
            }
            if (x.htmlEnd(at)) |e| {
                try x.flush(at);
                var name = rest[1 .. e - at];
                const closing = name[0] == '/';
                if (closing) name = name[1..];
                var n: usize = 0;
                while (n < name.len and std.ascii.isAlphanumeric(name[n])) n += 1;
                if (std.ascii.eqlIgnoreCase(name[0..n], "br")) {
                    _ = try x.emit(.hard_break, at, e);
                    return x.skipTo(skipWs(t, e));
                }
                const st = styleTag(name[0..n]);
                const sp = try x.emit(if (st == null) .html else if (closing) .style_off else .style_on, at, e);
                if (st) |s| sp.aux = @as(u8, @bitCast(s));
                return x.skipTo(e);
            }
        }
        if (x.tail and rest.len < 24) hide: {
            for (rest[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '/' and c != ':' and c != '.' and c != '-' and c != '@') break :hide;
            try x.flush(at);
            return x.skipTo(t.len);
        }
        x.i += 1;
    }

    fn htmlEnd(x: *Inline, at: usize) ?usize {
        const t = x.t;
        const s = t[at..];
        if (std.mem.startsWith(u8, s, "<!--")) {
            if (std.mem.startsWith(u8, s, "<!-->")) return at + 5;
            if (std.mem.startsWith(u8, s, "<!--->")) return at + 6;
            if (x.no_comment) return null;
            const e = std.mem.findPos(u8, t, at + 4, "-->") orelse {
                x.no_comment = true;
                return null;
            };
            return e + 3;
        }
        if (std.mem.startsWith(u8, s, "<?")) {
            if (x.no_pi) return null;
            const e = std.mem.findPos(u8, t, at + 2, "?>") orelse {
                x.no_pi = true;
                return null;
            };
            return e + 2;
        }
        if (std.mem.startsWith(u8, s, "<![CDATA[")) {
            if (x.no_cdata) return null;
            const e = std.mem.findPos(u8, t, at + 9, "]]>") orelse {
                x.no_cdata = true;
                return null;
            };
            return e + 3;
        }
        if (s.len > 2 and s[1] == '!' and std.ascii.isAlphabetic(s[2])) {
            var i: usize = 2;
            while (i < s.len and s[i] != '<') : (i += 1) if (s[i] == '>') return at + i + 1;
            return null;
        }
        return tagEnd(t, at);
    }

    fn bareLink(x: *Inline) Error!void {
        const t = x.t;
        const at = x.i;
        x.i += 1;
        const s = t[at..];
        const www = startsNoCase(s, "www.");
        const scheme: usize = if (startsNoCase(s, "http://")) 7 else if (startsNoCase(s, "https://")) 8 else if (startsNoCase(s, "ftp://")) 6 else 0;
        if (!www and scheme == 0) return;
        const prev = before(t, at);
        if (prev < 0x80 and !isWhite(prev) and std.mem.findScalar(u8, "*_~(\"'[>", @intCast(prev)) == null and !(prev == ':' or prev == ',' or prev == '|')) return;
        // The host: dots needed, no underscore in the last two parts.
        var i = scheme;
        var dots: u32 = 0;
        var under = [2]bool{ false, false };
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '.') {
                dots += 1;
                under = .{ under[1], false };
            } else if (c == '_') {
                under[1] = true;
            } else if (!(std.ascii.isAlphanumeric(c) or c == '-' or c >= 0x80)) break;
            if (cjkStop(s[i..])) break;
        }
        if (i == scheme or under[0] or under[1]) return;
        if (dots == 0 and !startsNoCase(s[scheme..], "localhost")) return;
        while (i < s.len and !isWhite(s[i]) and s[i] != '<' and s[i] != '`' and !cjkStop(s[i..])) : (i += 1) {
            if (s[i] == ']' and x.n_brackets > 0) break;
            if ((s[i] == '*' or s[i] == '~') and (i + 1 == s.len or !isWord(s[i + 1]))) break;
        }
        // More of the address may follow, also after a full stop.
        const growing = x.tail and i == s.len;
        // Closing punctuation belongs to the sentence.
        var opens: u32 = 0;
        var closes: u32 = 0;
        for (s[0..i]) |c| {
            if (c == '(') opens += 1;
            if (c == ')') closes += 1;
        }
        while (i > scheme) {
            const c = s[i - 1];
            if (std.mem.findScalar(u8, "?!.,:*_~'\"$", c) != null) {
                i -= 1;
            } else if (c == ')' and closes > opens) {
                closes -= 1;
                i -= 1;
            } else if (c == ';') {
                var k = i - 1;
                while (k > 0 and std.ascii.isAlphanumeric(s[k - 1])) k -= 1;
                if (k > 0 and k < i - 1 and s[k - 1] == '&') i = k - 1 else i -= 1;
            } else break;
        }
        if (i <= scheme or (www and i <= 4)) return;
        try x.flush(at);
        const a = x.base + at;
        const link = try x.addLink(.{ .dest_start = a, .dest_end = a + @as(u32, @intCast(i)), .kind = if (www) .www else .autolink, .open = growing });
        const sp = try x.emit(.text, at, at + i);
        sp.link = link;
        x.skipTo(at + i);
    }

    fn email(x: *Inline) Error!void {
        const t = x.t;
        const at = x.i;
        x.i += 1;
        var s = at;
        while (s > x.from and (isWord(t[s - 1]) or std.mem.findScalar(u8, ".-_+", t[s - 1]) != null)) s -= 1;
        if (s == at) return;
        var e = at + 1;
        var dot = false;
        while (e < t.len and (isWord(t[e]) or t[e] == '-' or t[e] == '_' or t[e] == '.')) : (e += 1) {
            if (t[e] == '.' and e + 1 < t.len and isWord(t[e + 1])) dot = true;
        }
        while (e > at + 1 and t[e - 1] == '.') e -= 1;
        if (!dot or t[e - 1] == '-' or t[e - 1] == '_') return;
        try x.flush(s);
        const link = try x.addLink(.{ .dest_start = x.base + s, .dest_end = x.base + e, .kind = .email });
        const sp = try x.emit(.text, s, e);
        sp.link = link;
        x.skipTo(e);
    }

    // ── End of a growing paragraph ───────────────────────────────────────

    /// Hides marks at the very end whose partner is still to come.
    fn tailMarks(x: *Inline) void {
        const p = x.p;
        const end = x.base + @as(u32, @intCast(x.t.len));
        if (x.n_delims > 0) {
            const d = &p.s.delims[x.n_delims - 1];
            const s = &p.s.spans[d.span];
            if (s.kind == .delim and s.end == end and x.last == @as(i32, @intCast(x.n_delims - 1))) {
                var o = d.prev;
                const paired = while (o >= 0) : (o = p.s.delims[@intCast(o)].prev) {
                    const q = &p.s.delims[@intCast(o)];
                    if (q.ch == d.ch and q.can_open) break q.orig == d.orig and d.can_close;
                } else false;
                if (!paired) {
                    x.unlink(d);
                    s.kind = .hidden;
                }
            }
        }
        if (x.n_brackets > 0) {
            const b = p.s.brackets[x.n_brackets - 1];
            const dead = !b.image and x.n_brackets - 1 < x.dead_below;
            const inside = x.t[b.pos..];
            if (!dead and inside.len < 256 and std.mem.findScalar(u8, inside, '\n') == null and (b.image or b.pos < 2 or !isWord(x.t[b.pos - 2]))) {
                p.s.spans[b.span].kind = .hidden;
                if (b.image) for (p.s.spans[b.span + 1 .. p.n_spans]) |*s| {
                    if (s.kind != .delim) s.kind = .hidden;
                };
            }
        }
    }

    /// Lets every opener without a partner reach to the end.
    fn tailStyles(x: *Inline) void {
        var k = x.last;
        while (k >= 0) {
            const d = &x.p.s.delims[@intCast(k)];
            k = d.prev;
            if (!d.can_open) continue;
            if (d.ch == '~') {
                d.open_strike = true;
                d.left = 0;
            } else {
                d.open_ital += d.left % 2;
                d.open_bold += d.left / 2;
                d.left = 0;
            }
        }
    }

    /// Turns runs into styles and drops everything internal.
    fn finish(x: *Inline) void {
        const p = x.p;
        var w = x.first;
        var bold: u32 = 0;
        var ital: u32 = 0;
        var strike: u32 = 0;
        var tags: [8]u32 = @splat(0);
        for (x.first..p.n_spans) |r| {
            var s = p.s.spans[r];
            var opened: ?*const Delim = null;
            switch (s.kind) {
                .hidden => continue,
                .style_on, .style_off => {
                    for (&tags, 0..) |*n, bit| if ((s.aux >> @intCast(bit)) & 1 != 0) {
                        if (s.kind == .style_on) n.* += 1 else n.* -|= 1;
                    };
                    continue;
                },
                .delim => {
                    const d = &p.s.delims[s.aux];
                    bold -= d.close_bold;
                    ital -= d.close_ital;
                    if (d.close_strike) strike -= 1;
                    s.kind = .text;
                    s.aux = 0;
                    s.start += d.close_used;
                    s.end = s.start + d.left;
                    opened = d;
                },
                else => {},
            }
            if (s.end > s.start) {
                var bits: u8 = 0;
                for (tags, 0..) |n, bit| if (n > 0) {
                    bits |= @as(u8, 1) << @intCast(bit);
                };
                s.style = @bitCast(bits);
                if (bold > 0) s.style.bold = true;
                if (ital > 0) s.style.italic = true;
                if (strike > 0) s.style.strike = true;
                const prev = if (w > x.first) &p.s.spans[w - 1] else null;
                if (prev != null and s.kind == .text and prev.?.kind == .text and prev.?.end == s.start and prev.?.link == s.link and prev.?.style == s.style) {
                    prev.?.end = s.end;
                } else {
                    p.s.spans[w] = s;
                    w += 1;
                }
            }
            if (opened) |d| {
                bold += d.open_bold;
                ital += d.open_ital;
                if (d.open_strike) strike += 1;
            }
        }
        p.n_spans = w;
    }
};

fn hasWord(s: []const u8) bool {
    for (s) |c| if (isWord(c) or c >= 0x80) return true;
    return false;
}
/// Backslashes at the end of `s`.
fn runBack(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and s[s.len - 1 - n] == '\\') n += 1;
    return n;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c);
}

/// Full-width punctuation ends a bare link.
fn cjkStop(s: []const u8) bool {
    if (s.len < 3 or s[0] < 0xE3) return false;
    const cp = decode(s).cp;
    return (cp >= 0x3000 and cp < 0x3030) or (cp >= 0xFF00 and cp < 0xFF10) or (cp >= 0xFF1A and cp < 0xFF20);
}

fn isUri(s: []const u8) bool {
    const colon = std.mem.findScalar(u8, s, ':') orelse return false;
    if (colon < 2 or colon > 32 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[0..colon]) |c| if (!isWord(c) and c != '+' and c != '.' and c != '-') return false;
    return true;
}

fn isEmail(s: []const u8) bool {
    const at = std.mem.findScalar(u8, s, '@') orelse return false;
    if (at == 0 or at + 1 == s.len) return false;
    for (s[0..at]) |c| if (!isWord(c) and std.mem.findScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return false;
    var parts = std.mem.splitScalar(u8, s[at + 1 ..], '.');
    while (parts.next()) |q| {
        if (q.len == 0 or q.len > 63 or q[0] == '-' or q[q.len - 1] == '-') return false;
        for (q) |c| if (!isWord(c) and c != '-') return false;
    }
    return true;
}

fn looksMath(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    const part = s[0..@min(s.len, 256)];
    if (std.mem.findAny(u8, part, "\\^_={}") != null) return true;
    // One letter so far: `$x`
    return s.len <= 2;
}

/// `5 and ` between two dollar signs is prose, `2x + 1` is not.
fn isPrice(s: []const u8) bool {
    if (!std.ascii.isDigit(s[0])) return false;
    const part = s[0..@min(s.len, 256)];
    if (std.mem.findAny(u8, part, "\\^_={}+*/<>") != null) return false;
    var i: usize = 0;
    while (i < part.len and (std.ascii.isDigit(part[i]) or part[i] == '.' or part[i] == ',')) i += 1;
    var letters: u32 = 0;
    for (part[i..]) |c| {
        letters = if (std.ascii.isAlphabetic(c)) letters + 1 else 0;
        if (letters >= 2) return true;
    }
    return false;
}

test {
    _ = @import("markdown_test.sig");
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
