//! Layout of a parsed message: blocks and spans become positioned items for a
//! given width.
//!
//! `Layout.update` takes the `markdown.Doc` and lays out only what changed
//! since the last call. Every text leaf keeps its own range of items, leaves
//! are ordered from top to bottom, so `visible(y0, y1)` finds what to draw by
//! binary search however long the message is. Items name their text by source
//! offsets; selections, matches and copies are source offsets too.
//!
//! Text sizes come from `Measure`, a small interface over the kit's text
//! module. Code blocks, tables and wide formulas are `Region`s: their items
//! may reach past the visible width, and the caller clips to the region and
//! subtracts its `scroll_x`.
//!
//! Right-to-left text: a paragraph is ordered as one (UAX #9), across bold,
//! links and formulas. Every text item then reads one way (`Font.rtl`); inline
//! code and formulas are ordered like single characters and read left to right
//! inside. Lists, quotes and tables that begin right to left are mirrored.
const std = @import("std");
const md = @import("markdown.sig");
const math = @import("math.sig");
const hl = @import("highlight.sig");
const bidi = @import("../bidi.sig");

pub const NONE = md.NONE;
pub const Error = error{ ItemsFull, LeavesFull, RegionsFull, StatesFull };

// ── What it asks of the text module ──────────────────────────────────────

pub const Font = struct {
    size: f32,
    bold: bool = false,
    italic: bool = false,
    mono: bool = false,
    /// The whole text reads right to left, whatever its characters are. Not
    /// set: it stands in left-to-right order (its own letters may still run
    /// the other way, as in a comment in code).
    rtl: bool = false,
};
/// Part of a line of text, from its left edge.
pub const Extent = struct { x: f32, w: f32 };
pub const Metrics = struct { ascent: f32, descent: f32 };

pub const Measure = struct {
    ctx: *anyopaque,
    /// Width of one line of text.
    width: *const fn (ctx: *anyopaque, text: []const u8, font: Font) f32,
    metrics: *const fn (ctx: *anyopaque, font: Font) Metrics,
    /// x of the caret before byte `at`. Without it, the width of the prefix.
    caret: ?*const fn (ctx: *anyopaque, text: []const u8, at: usize, font: Font) f32 = null,
    /// Byte offset nearest to `x`. Without it, found with `caret`.
    offset: ?*const fn (ctx: *anyopaque, text: []const u8, x: f32, font: Font) usize = null,
    /// The parts of the text that bytes a..b cover: several when directions
    /// mix. Without it, the stretch between the two carets.
    extents: ?*const fn (ctx: *anyopaque, text: []const u8, a: usize, b: usize, font: Font, out: []Extent) usize = null,
    /// Size of a picture, null while it is not loaded.
    image: ?*const fn (ctx: *anyopaque, link: u32) ?[2]f32 = null,
    math: ?math.Font = null,

    fn caretX(m: Measure, text: []const u8, at: usize, font: Font) f32 {
        if (m.caret) |f| return f(m.ctx, text, at, font);
        const before = if (at == 0) 0 else m.width(m.ctx, text[0..at], font);
        return if (font.rtl) m.width(m.ctx, text, font) - before else before;
    }
    fn offsetAt(m: Measure, text: []const u8, px: f32, mode: Font) usize {
        if (m.offset) |f| return f(m.ctx, text, px, mode);
        var font = mode;
        font.rtl = false;
        const x = if (mode.rtl) m.width(m.ctx, text, font) - px else px;
        // Halve the range, always on character starts.
        var lo: usize = 0;
        var hi: usize = text.len;
        while (lo < hi) {
            var mid = lo + (hi - lo) / 2;
            while (mid > lo and text[mid] & 0xC0 == 0x80) mid -= 1;
            const next = mid + md.decode(text[mid..]).len;
            const middle = (m.caretX(text, mid, font) + m.caretX(text, next, font)) / 2;
            if (x >= middle) lo = next else if (mid == lo) hi = lo else hi = mid;
        }
        return lo;
    }
};

pub const Theme = struct {
    size: f32 = 15,
    /// Line pitch over text size.
    line: f32 = 1.6,
    heading: [6]f32 = .{ 1.6, 1.4, 1.2, 1.07, 1, 0.93 },
    code_size: f32 = 0.88,
    code_line: f32 = 1.55,
    gap: f32 = 12,
    tight_gap: f32 = 4,
    heading_gap: f32 = 20,
    indent: f32 = 26,
    quote_indent: f32 = 16,
    code_header: f32 = 34,
    code_pad: f32 = 12,
    /// Room for line numbers before the code; 0: they are not shown.
    code_left: f32 = 0,
    /// Between the header and the first line.
    code_top: f32 = 8,
    /// The strip that says how many lines are hidden, or hides them again.
    code_footer: f32 = 32,
    chip_pad: f32 = 4,
    cell_pad_x: f32 = 12,
    cell_pad_y: f32 = 7,
    /// Widest cell in a table that scrolls sideways.
    cell_max: f32 = 340,
    /// Room for the scroll bar under a table or formula that is too wide.
    scroll_room: f32 = 10,
    image_max: [2]f32 = .{ 480, 360 },
};

pub const Override = struct { block: u32, wrap: ?bool = null, expanded: bool = false, source: bool = false };

/// A program that shows some code blocks as pictures says here how much room
/// a block needs. It draws them itself, over the `Region`s. The answer
/// depends on nothing but the block's text, `width` and `source` (the
/// reader's wish to see the text).
pub const Figure = struct {
    ctx: *anyopaque,
    place: *const fn (ctx: *anyopaque, doc: md.Doc, block: u32, width: f32, source: bool) Place,

    pub const Place = union(enum) {
        /// An ordinary code block.
        code,
        /// A picture of this height instead of the code: a region of kind `.figure`.
        picture: f32,
        /// The code, with room of this height below it (`Region.note`).
        note: f32,
    };
};

pub const Options = struct {
    width: f32,
    theme: Theme = .{},
    wrap_code: bool = false,
    /// Longer code blocks are cut and say how many lines are hidden. 0: never.
    max_code_lines: u32 = 0,
    /// Choices of the reader for single blocks. After a change call
    /// `Layout.invalidate(block)`.
    overrides: []const Override = &.{},
    figure: ?Figure = null,

    fn of(o: Options, block: u32) Override {
        for (o.overrides) |x| if (x.block == block) return x;
        return .{ .block = block };
    }
};

// ── Results ──────────────────────────────────────────────────────────────

pub const ItemKind = enum(u8) {
    /// `itemText` at (x, baseline).
    text,
    /// Inline code: the same, in a chip that covers x..x+w.
    code,
    /// `mathPieces` at (x, baseline).
    math,
    /// Picture `aux` (a link index) in the box, or its alternative text.
    image,
    footnote_ref,
    /// One row of a code block; `codeRuns` gives the coloured text.
    code_line,
    // Decoration, without source text.
    bullet,
    /// Text of the number in `aux`, followed by a dot. In a mirrored list
    /// marks have `font.rtl` and stand to the right of the text.
    number,
    /// `aux` is 1 when checked.
    checkbox,
    /// Label of a footnote definition: source `start..end`.
    footnote_label,
    rule,
    quote_bar,
    /// Line below a table row.
    row_line,
    /// Background of a table's header row.
    row_fill,

    pub fn isText(k: ItemKind) bool {
        return @backingInt(k) <= @backingInt(ItemKind.code_line);
    }
};

pub const Item = struct {
    kind: ItemKind,
    x: f32,
    /// Top and height of the line it stands in.
    y: f32,
    w: f32,
    h: f32,
    baseline: f32 = 0,
    font: Font = .{ .size = 0 },
    style: md.Style = .{},
    start: u32 = 0,
    end: u32 = 0,
    /// Index into `doc.spans`, or for `code_line` into `doc.lines`.
    span: u32 = NONE,
    link: u32 = NONE,
    aux: u32 = 0,
};

pub const Leaf = struct {
    block: u32,
    /// Whole box; the cells of a row share it. Never overlaps the next row.
    y: f32,
    h: f32,
    x: f32,
    w: f32,
    first: u32,
    /// Decoration comes first, then lines from top to bottom.
    decor: u32 = 0,
    count: u32 = 0,
    region: u32 = NONE,
    kind: md.Kind,
    /// Code: lines laid out, and their greatest width without the last.
    lines: u32 = 0,
    stable_w: f32 = 0,
    lang: hl.Lang = .plain,
};

pub const RegionKind = enum(u8) { code, table, math, figure };
pub const Region = struct {
    kind: RegionKind,
    block: u32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    /// Where the content starts below `y` (the header of a code block).
    top: f32 = 0,
    /// More than `w` when there is something to scroll to.
    content_w: f32,
    /// Lines left out by `max_code_lines`.
    hidden: u32 = 0,
    /// Has a footer to show and hide the lines after `max_code_lines`.
    foldable: bool = false,
    /// A table whose first column is on the right.
    rtl: bool = false,
    wrapped: bool = false,
    lang: hl.Lang = .plain,
    /// Room below a code block for the program's own words (see `Figure`).
    note: f32 = 0,
    /// The caller's; kept while the block grows.
    scroll_x: f32 = 0,

    pub fn maxScroll(r: Region) f32 {
        return @max(0, r.content_w - r.w);
    }
};

pub const Storage = struct {
    items: []Item,
    leaves: []Leaf,
    regions: []Region,
    /// One for each `doc.lines`: the colour state at the line's start.
    states: []hl.State,
    math: math.Storage,
    /// Formula text without quote marks. A longer formula shows its source.
    scratch: []u8,
    /// For paragraphs with right-to-left text; holds nothing between calls, so
    /// any number of layouts may share one (about 290 KB).
    order: *Order,
};

/// Work space for ordering a paragraph and its lines.
pub const Order = struct {
    para: bidi.Paragraph = .{},
    cps: [bidi.MAX]u32 = undefined,
    /// Where each stands in the source, rising.
    at: [bidi.MAX]u32 = undefined,
    n: usize = 0,
    line: [bidi.MAX]u8 = undefined,
    pieces: [MAX_PIECES]Piece = undefined,
    levels: [MAX_PIECES]u8 = undefined,
    seen: [MAX_PIECES]u16 = undefined,

    const MAX_PIECES = 1024;
    /// Part of an item that reads one way, or the space of a line ending.
    const Piece = struct { item: u32, start: u32, end: u32, x: f32 = 0, w: f32 };

    fn add(o: *Order, cp: u32, at: u32) bool {
        if (o.n == o.cps.len) return false;
        o.cps[o.n] = cp;
        o.at[o.n] = at;
        o.n += 1;
        return true;
    }

    /// The last character at or before a source offset.
    fn indexOf(o: *const Order, off: u32) usize {
        var lo: usize = 0;
        var hi = o.n;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (o.at[mid] <= off) lo = mid + 1 else hi = mid;
        }
        return lo -| 1;
    }
};

pub fn Buffers(comptime n: struct { items: usize, leaves: usize, regions: usize, lines: usize, scratch: usize = 16384 }) type {
    return struct {
        items: [n.items]Item = undefined,
        leaves: [n.leaves]Leaf = undefined,
        regions: [n.regions]Region = undefined,
        states: [n.lines]hl.State = undefined,
        math: math.Workspace(4096, 4096) = .{},
        scratch: [n.scratch]u8 = undefined,
        order: Order = .{},

        pub fn storage(b: *@This()) Storage {
            return .{ .items = &b.items, .leaves = &b.leaves, .regions = &b.regions, .states = &b.states, .math = b.math.storage(), .scratch = &b.scratch, .order = &b.order };
        }
    };
}

pub const Hit = struct {
    leaf: u32,
    /// Nearest item, `NONE` in an empty leaf.
    item: u32,
    /// Source offset of the nearest caret position.
    offset: u32,
    /// Link under the pointer (`doc.links`).
    link: u32 = NONE,
    region: u32 = NONE,
    /// The pointer is on the item, not beside it.
    inside: bool = false,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32, region: u32 = NONE };

const LRI = 0x2066;
const PDI = 0x2069;

/// Whether anything in `s` could make it read right to left.
fn hasRtl(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        // Lead bytes below U+0590's cannot.
        if (s[i] < 0xD6) {
            i += 1;
            continue;
        }
        const c = md.decode(s[i..]);
        i += c.len;
        switch (c.cp) {
            0x590...0x8FF, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFB1D...0xFDFF, 0xFE70...0xFEFE, 0x10800...0x10FFF, 0x1E800...0x1EFFF => return true,
            else => {},
        }
    }
    return false;
}

const MAX_COLS = 64;
const TableCache = struct {
    block: u32 = NONE,
    /// Cells below this block index are in `nat` and `least`.
    upto: u32 = 0,
    nat: [MAX_COLS]f32 = undefined,
    least: [MAX_COLS]f32 = undefined,
    w: [MAX_COLS]f32 = undefined,
};

pub const Layout = struct {
    s: Storage,
    doc: md.Doc = undefined,
    m: Measure = undefined,
    o: Options = .{ .width = 0 },
    n_items: u32 = 0,
    n_leaves: u32 = 0,
    n_regions: u32 = 0,
    old_regions: u32 = 0,
    height: f32 = 0,
    dirty: u32 = 0,
    table: TableCache = .{},
    failed: ?Error = null,
    /// Leaves laid out so far, for tests.
    work: u64 = 0,
    line: LineState = .{},

    pub fn init(s: Storage) Layout {
        return .{ .s = s };
    }

    /// For another message, or one that did more than grow.
    pub fn reset(l: *Layout) void {
        l.* = .{ .s = l.s };
    }

    /// Lays `block` and what follows out again at the next `update`.
    pub fn invalidate(l: *Layout, block: u32) void {
        l.dirty = @min(l.dirty, block);
        if (l.table.block != NONE and block <= l.table.block) l.table.block = NONE;
    }

    /// Follows the document. Call `Parser.settle` afterwards. On an error the
    /// items up to the full table are usable and `failed` is set; `height`
    /// then covers only them.
    pub fn update(l: *Layout, doc: md.Doc, m: Measure, o: Options) Error!void {
        if (o.width != l.o.width or !std.meta.eql(o.theme, l.o.theme) or o.wrap_code != l.o.wrap_code or o.max_code_lines != l.o.max_code_lines or !std.meta.eql(o.figure, l.o.figure)) l.invalidate(0);
        l.doc = doc;
        l.m = m;
        l.o = o;
        if (l.failed != null) l.invalidate(0);
        l.failed = null;
        const from = @min(l.dirty, doc.dirty_from);
        const grown = l.dirty > from;
        l.dirty = NONE;
        l.run(from, grown) catch |e| {
            l.failed = e;
            l.setHeight();
            return e;
        };
        l.setHeight();
    }

    fn setHeight(l: *Layout) void {
        l.height = l.bottom();
    }

    fn bottom(l: *Layout) f32 {
        if (l.n_leaves == 0) return 0;
        const last = l.s.leaves[l.n_leaves - 1];
        return last.y + last.h;
    }

    /// Drops leaves from `leaves` on, and the regions of `block` and later.
    fn cut(l: *Layout, keep: u32, block: u32) void {
        while (l.n_regions > 0 and l.s.regions[l.n_regions - 1].block >= block) l.n_regions -= 1;
        if (keep >= l.n_leaves) return;
        l.n_items = l.s.leaves[keep].first;
        l.n_leaves = keep;
    }

    /// `grown`: nothing but the end of the message changed.
    fn run(l: *Layout, dirty: u32, grown: bool) Error!void {
        const d = l.doc;
        var from = @min(dirty, @as(u32, @intCast(d.blocks.len)));
        // Rows of a table depend on the whole table.
        var table: u32 = NONE;
        if (from < d.blocks.len) {
            var b = from;
            for (0..3) |_| {
                if (d.blocks[b].kind == .table) {
                    if (b < from) table = b;
                    break;
                }
                b = d.blocks[b].parent;
                if (b == NONE) break;
            }
        }
        var keep = l.leafOf(from);
        // The row that was still arriving is gone: the table before `from`
        // may have other widths now, and is less high.
        var shorter: u32 = NONE;
        if (table == NONE and keep < l.n_leaves and l.s.leaves[keep].kind == .cell) {
            const region = l.s.leaves[keep].region;
            const t = l.s.regions[region].block;
            if (t < from and d.blocks[t].kind == .table) {
                if (try l.columns(t, d.blocks[t].end)) shorter = region else {
                    from = t;
                    keep = l.leafOf(t);
                }
            }
        }
        // An item that lost its only block gets a leaf of its own.
        if (from > 0 and (d.blocks[from - 1].kind == .item or d.blocks[from - 1].kind == .footnote) and d.blocks[from - 1].end == from) {
            if (keep == 0 or l.s.leaves[keep - 1].block != from - 1) from -= 1;
        }
        // An empty item had a leaf of its own; it may have content now.
        while (keep > 0) {
            const b = d.blocks[l.s.leaves[keep - 1].block];
            if (b.kind.isLeaf() or b.end == l.s.leaves[keep - 1].block + 1) break;
            keep -= 1;
            from = l.s.leaves[keep].block;
            table = NONE;
        }
        l.old_regions = l.n_regions;
        var reuse: ?Leaf = null;
        if (keep < l.n_leaves) {
            const f = l.s.leaves[keep];
            if (grown and f.kind == .code and f.block == from and from < d.blocks.len and d.blocks[from].kind == .code and d.blocks[from].fenced) reuse = f;
        }
        if (table != NONE) {
            // Rows above the changed one stay if no column got another width.
            const row = if (d.blocks[from].kind == .cell) d.blocks[from].parent else from;
            const same = try l.columns(table, row);
            if (!same) {
                from = table;
                keep = l.leafOf(table);
                l.cut(keep, table);
            } else {
                keep = l.leafOf(row);
                const region = if (keep > 0) l.s.leaves[keep - 1].region else NONE;
                l.cut(keep, row);
                if (region == NONE or keep == 0 or d.blocks[l.s.leaves[keep - 1].block].parent < table) {
                    from = table;
                    l.cut(l.leafOf(table), table);
                } else {
                    try l.rows(table, row, region);
                    from = d.blocks[table].end;
                }
            }
        } else l.cut(keep, from);
        if (shorter < l.n_regions) l.endRows(shorter, true);
        if (shorter < l.n_regions) l.s.regions[shorter].h = l.bottom() - l.s.regions[shorter].y;
        var i = from;
        while (i < d.blocks.len) {
            const b = d.blocks[i];
            switch (b.kind) {
                .quote, .list => i += 1,
                .item, .footnote => {
                    if (b.end == i + 1) try l.plainLeaf(i);
                    i += 1;
                },
                .table => {
                    if (d.blocks[i + 1].end == i + 2) {
                        // Only the first `|` of a header is there.
                        try l.plainLeaf(i);
                    } else {
                        _ = try l.columns(i, i);
                        try l.startTable(i);
                    }
                    i = b.end;
                },
                .row, .cell => i += 1,
                .paragraph, .heading, .rule, .html => {
                    try l.plainLeaf(i);
                    i += 1;
                },
                .math => {
                    try l.mathLeaf(i);
                    i += 1;
                },
                .code => {
                    try l.codeLeaf(i, if (reuse != null and reuse.?.block == i) reuse else null);
                    i += 1;
                },
            }
        }
    }

    /// First leaf whose block is not below `block`.
    fn leafOf(l: *const Layout, block: u32) u32 {
        var lo: u32 = 0;
        var hi = l.n_leaves;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (l.s.leaves[mid].block < block) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn add(l: *Layout, it: Item) Error!void {
        if (l.n_items == l.s.items.len) return error.ItemsFull;
        l.s.items[l.n_items] = it;
        l.n_items += 1;
    }

    fn addLeaf(l: *Layout, leaf: Leaf) Error!*Leaf {
        if (l.n_leaves == l.s.leaves.len) return error.LeavesFull;
        l.s.leaves[l.n_leaves] = leaf;
        l.n_leaves += 1;
        l.work += 1;
        return &l.s.leaves[l.n_leaves - 1];
    }

    fn addRegion(l: *Layout, r: Region) Error!u32 {
        if (l.n_regions == l.s.regions.len) return error.RegionsFull;
        const slot = &l.s.regions[l.n_regions];
        // The slot still holds the region laid out before: keep its scroll.
        const same = l.n_regions < l.old_regions and slot.block == r.block and slot.kind == r.kind;
        const scroll = if (same) slot.scroll_x else 0;
        const content = if (same) slot.content_w else 0;
        slot.* = r;
        // (`rows` looks at how far the table was scrolled)
        if (r.kind == .table) slot.content_w = content;
        slot.scroll_x = if (r.kind == .table) scroll else @min(scroll, r.maxScroll());
        l.n_regions += 1;
        return l.n_regions - 1;
    }

    fn indentOf(l: *Layout, k: md.Kind) f32 {
        return switch (k) {
            .item, .footnote => l.o.theme.indent,
            .quote => l.o.theme.quote_indent,
            else => 0,
        };
    }

    const Sides = struct { l: f32 = 0, r: f32 = 0 };

    /// Where a block's content starts and ends, from both edges.
    fn sides(l: *Layout, block: u32) Sides {
        var s: Sides = .{};
        var p = block;
        while (p != NONE) : (p = l.doc.blocks[p].parent) {
            const d = l.indentOf(l.doc.blocks[p].kind);
            if (d == 0) continue;
            if (l.mirrored(p)) s.r += d else s.l += d;
        }
        // Very deep nesting keeps some room for text.
        const most = @max(0, l.o.width - 80);
        s.l = @min(s.l, most);
        s.r = @min(s.r, most - s.l);
        return s;
    }

    /// Whether a list, quote or table begins with right-to-left text. Only
    /// its first leaf counts, so it never changes when more is added.
    fn mirrored(l: *Layout, container: u32) bool {
        const bs = l.doc.blocks;
        var i = container;
        // Items follow their list: numbers stay in one column.
        if (bs[i].kind == .item and bs[i].parent != NONE) i = bs[i].parent;
        const end = bs[i].end;
        while (i < end and !bs[i].kind.isLeaf()) i += 1;
        if (i >= end or !bs[i].kind.hasSpans()) return false;
        return l.isRtl(l.doc.blockSpans(bs[i]));
    }

    fn gapBefore(l: *Layout, block: u32) f32 {
        const t = l.o.theme;
        if (l.n_leaves == 0) return 0;
        const bs = l.doc.blocks;
        var a = l.s.leaves[l.n_leaves - 1].block;
        const prev = bs[a].kind;
        if (bs[a].kind == .cell) a = bs[bs[a].parent].parent;
        var b = block;
        // The innermost container of both.
        while (a != b) {
            if (a != NONE and (b == NONE or a > b)) a = bs[a].parent else b = bs[b].parent;
        }
        if (bs[block].kind == .heading) return t.heading_gap;
        if (prev == .heading) return t.gap * 0.7;
        if (a == NONE) return t.gap;
        const list = if (bs[a].kind == .list) a else if (bs[a].kind == .item) bs[a].parent else return t.gap;
        return if (bs[list].loose or bs[block].kind == .code or prev == .code) t.gap else t.tight_gap;
    }

    /// Opens a leaf with the marks of the containers that start in it.
    fn begin(l: *Layout, block: u32) Error!*Leaf {
        const bs = l.doc.blocks;
        const t = l.o.theme;
        const gap = l.gapBefore(block);
        const y = l.bottom() + gap;
        const s = l.sides(block);
        const leaf = try l.addLeaf(.{ .block = block, .y = y, .h = 0, .x = s.l, .w = l.o.width - s.l - s.r, .first = l.n_items, .kind = bs[block].kind });
        const line_h = l.lineHeight(t.size);
        const base = y + l.baselineIn(.{ .size = t.size }, line_h);
        var p = block;
        var child = block;
        var first = true;
        while (p != NONE) : (p = bs[p].parent) {
            const b = bs[p];
            // `p` starts in this leaf when only ancestors stand between.
            if (p != block and p + 1 != child) first = false;
            child = p;
            if (l.indentOf(b.kind) == 0) continue;
            const edges = l.sides(p);
            const rtl = l.mirrored(p);
            const room = @max(0, @min(if (rtl) edges.r else edges.l, t.indent) - 8);
            const mark_x = if (rtl) l.o.width - edges.r + 8 else @max(0, edges.l - t.indent);
            const mark: Item = .{ .kind = .bullet, .x = mark_x, .y = y, .w = room, .h = line_h, .baseline = base, .font = .{ .size = t.size, .rtl = rtl } };
            switch (b.kind) {
                .item => if (first) {
                    var it = mark;
                    const list = bs[b.parent];
                    if (b.task) {
                        it.kind = .checkbox;
                        it.aux = @intFromBool(b.checked);
                    } else if (list.ordered) {
                        it.kind = .number;
                        it.aux = b.num;
                    } else {
                        // Which of the bullet shapes: the depth of the list.
                        it.aux = b.depth / 2;
                    }
                    try l.add(it);
                },
                .footnote => if (first) {
                    var it = mark;
                    it.kind = .footnote_label;
                    it.start = b.info_start;
                    it.end = b.info_end;
                    try l.add(it);
                },
                .quote => {
                    // The bar also covers the gap to the leaf above it.
                    const joined = !first and gap > 0;
                    try l.add(.{ .kind = .quote_bar, .x = l.barX(p), .y = if (joined) y - gap else y, .w = 3, .h = 0 });
                },
                else => {},
            }
        }
        leaf.decor = l.n_items - leaf.first;
        return leaf;
    }

    fn barX(l: *Layout, quote: u32) f32 {
        const edges = l.sides(quote);
        const d = l.o.theme.quote_indent;
        return if (l.mirrored(quote)) l.o.width - @max(0, edges.r - d) - 3 else @max(0, edges.l - d);
    }

    fn finish(l: *Layout, leaf: *Leaf, h: f32) void {
        leaf.h = h;
        leaf.count = l.n_items - leaf.first;
        // A bullet needs its line even beside a rule.
        for (l.s.items[leaf.first..][0..leaf.decor]) |it| leaf.h = @max(leaf.h, it.h);
        for (l.s.items[leaf.first..][0..leaf.decor]) |*it| if (it.kind == .quote_bar) {
            it.h = leaf.y + leaf.h - it.y;
        };
    }

    fn lineHeight(l: *Layout, size: f32) f32 {
        return @round(size * l.o.theme.line);
    }

    fn baselineIn(l: *Layout, font: Font, h: f32) f32 {
        const m = l.m.metrics(l.m.ctx, font);
        return (h - m.ascent - m.descent) / 2 + m.ascent;
    }

    fn plainLeaf(l: *Layout, block: u32) Error!void {
        const b = l.doc.blocks[block];
        const t = l.o.theme;
        if (b.kind == .paragraph and b.span_count == 0) {
            // Nothing to show, unless it carries the mark of its item.
            const p = b.parent;
            if (p == NONE or p + 1 != block or l.doc.blocks[p].kind == .quote) return;
        }
        const leaf = try l.begin(block);
        switch (b.kind) {
            .rule => {
                const h = t.gap;
                try l.add(.{ .kind = .rule, .x = leaf.x, .y = leaf.y, .w = leaf.w, .h = h, .baseline = leaf.y + h / 2 });
                l.finish(leaf, h);
            },
            .html => {
                l.startLines(leaf.x, leaf.w, leaf.y, l.lineHeight(t.size * t.code_size));
                try l.sourceLines(b, .{ .size = t.size * t.code_size, .mono = true });
                l.finish(leaf, l.line.y - leaf.y);
            },
            .paragraph, .heading => {
                const heading = b.kind == .heading;
                const size = if (heading) t.size * t.heading[b.level - 1] else t.size;
                const h = if (heading) @round(size * 1.35) else l.lineHeight(size);
                l.startLines(leaf.x, leaf.w, leaf.y, h);
                try l.inlineSpans(b, .{ .size = size, .bold = heading }, .none);
                l.finish(leaf, @max(l.line.y - leaf.y, h));
            },
            else => l.finish(leaf, l.lineHeight(t.size)),
        }
    }

    // ── Lines of styled text ─────────────────────────────────────────────

    const Frag = struct { kind: ItemKind, span: u32, start: u32, end: u32, w: f32, solid: f32, font: Font, up: f32 = 0, down: f32 = 0, link: u32 = NONE, aux: u32 = 0, style: md.Style = .{} };

    const LineState = struct {
        x0: f32 = 0,
        w: f32 = 0,
        y: f32 = 0,
        h: f32 = 0,
        /// Width so far, spaces at the end included.
        x: f32 = 0,
        first: u32 = 0,
        rtl: bool = false,
        /// `Order` holds this paragraph: its lines are put in visual order.
        mixed: bool = false,
        how: md.Align = .none,
        /// Pieces since the last place where the line may break.
        unit: [48]Frag = undefined,
        n: u32 = 0,
        last_cp: u21 = 0,
        widest: f32 = 0,
    };

    fn startLines(l: *Layout, x: f32, w: f32, y: f32, h: f32) void {
        l.line.x0 = x;
        l.line.w = @max(w, 8);
        l.line.y = y;
        l.line.h = h;
        l.line.x = 0;
        l.line.first = l.n_items;
        l.line.n = 0;
        l.line.rtl = false;
        l.line.mixed = false;
        l.line.how = .none;
        l.line.last_cp = 0;
        l.line.widest = 0;
    }

    fn fontOf(l: *Layout, base: Font, s: md.Span) Font {
        var f = base;
        f.bold = f.bold or s.style.bold;
        f.italic = f.italic or s.style.italic;
        if (s.kind == .code or s.style.kbd or s.kind == .html) {
            f.mono = true;
            f.size *= l.o.theme.code_size;
        }
        if (s.style.sup or s.style.sub or s.kind == .footnote_ref) f.size *= 0.72;
        return f;
    }

    fn inlineSpans(l: *Layout, b: md.Block, base: Font, how: md.Align) Error!void {
        const d = l.doc;
        const spans = d.blockSpans(b);
        l.line.how = how;
        l.line.mixed = l.resolve(spans);
        l.line.rtl = l.line.mixed and l.s.order.para.rtl();
        for (spans, b.first_span..) |s, at| {
            const index: u32 = @intCast(at);
            const font = l.fontOf(base, s);
            switch (s.kind) {
                .soft_break => try l.space(font),
                .hard_break => {
                    try l.commit();
                    try l.endLine();
                },
                .math, .math_display => try l.formula(b, s, index, font),
                .image => try l.picture(s, index, font),
                .footnote_ref => {
                    const text = d.source[s.start..s.end];
                    const w = l.m.width(l.m.ctx, text, font);
                    try l.push(.{ .kind = .footnote_ref, .span = index, .start = s.start, .end = s.end, .w = w + 2, .solid = w + 2, .font = font, .style = .{ .sup = true } });
                    l.line.last_cp = 'x';
                },
                .entity => {
                    var buf: [4]u8 = undefined;
                    const text = d.spanText(s, &buf);
                    const cp: u21 = @intCast(s.aux);
                    if (breakBetween(l.line.last_cp, cp)) try l.commit();
                    const w = l.m.width(l.m.ctx, text, font);
                    try l.push(.{ .kind = .text, .span = index, .start = s.start, .end = s.end, .w = w, .solid = w, .font = font, .link = s.link, .style = s.style });
                    l.line.last_cp = cp;
                },
                else => try l.words(s, index, font),
            }
        }
        try l.commit();
        try l.endLine();
    }

    /// Whether the first letter with a direction reads right to left.
    fn isRtl(l: *Layout, spans: []const md.Span) bool {
        var seen: usize = 0;
        for (spans) |s| if (s.kind == .text) {
            var i: usize = s.start;
            while (i < s.end and seen < 1024) : (seen += 1) {
                const c = md.decode(l.doc.source[i..s.end]);
                i += c.len;
                switch (bidi.classOf(c.cp)) {
                    .L => return false,
                    .R, .AL => return true,
                    else => {},
                }
            }
        };
        return false;
    }

    /// Finds the direction of every character of a paragraph, if any of it
    /// could read right to left. Not for one longer than `bidi.MAX`: its
    /// pieces then stand in the order of their text.
    fn resolve(l: *Layout, spans: []const md.Span) bool {
        const src = l.doc.source;
        var buf: [4]u8 = undefined;
        for (spans) |s| {
            if (s.kind == .entity and hasRtl(l.doc.spanText(s, &buf))) break;
            if ((s.kind == .text or s.kind == .html) and hasRtl(src[s.start..s.end])) break;
        } else return false;
        const o = l.s.order;
        o.n = 0;
        for (spans) |s| {
            if (s.kind == .text or s.kind == .html) {
                // An address reads left to right as one, slashes and all.
                const address = s.link != NONE and switch (l.doc.links[s.link].kind) {
                    .autolink, .www, .email => true,
                    else => false,
                };
                if (address and !o.add(LRI, s.start)) return false;
                var i = s.start;
                while (i < s.end) {
                    const c = md.decode(src[i..s.end]);
                    if (!o.add(c.cp, i)) return false;
                    i += c.len;
                }
                if (address and !o.add(PDI, s.end - 1)) return false;
            } else if (!o.add(switch (s.kind) {
                .soft_break, .hard_break => ' ',
                .entity => s.aux,
                // Code, formulas, pictures: one sign without a direction.
                else => 0xFFFC,
            }, s.start)) return false;
        }
        o.para.resolve(o.cps[0..o.n], .auto);
        return true;
    }

    /// The space of a line ending. It has no item: a selection closes the hole.
    fn space(l: *Layout, font: Font) Error!void {
        const w = l.m.width(l.m.ctx, " ", font);
        if (l.line.n > 0) l.line.unit[l.line.n - 1].w += w else if (l.n_items > l.line.first) l.line.x += w;
        try l.commit();
        l.line.last_cp = ' ';
    }

    fn words(l: *Layout, s: md.Span, index: u32, font: Font) Error!void {
        const src = l.doc.source;
        const kind: ItemKind = if (s.kind == .code or s.style.kbd) .code else .text;
        const pad: f32 = if (kind == .code) l.o.theme.chip_pad else 0;
        const blank = l.m.width(l.m.ctx, " ", font);
        var at = s.start;
        while (at < s.end) {
            // One word with the spaces after it.
            var e = at;
            var prev = l.line.last_cp;
            var solid = at;
            var spaces: u32 = 0;
            while (e < s.end) {
                const c = md.decode(src[e..s.end]);
                const empty = c.cp == ' ' or c.cp == '\t';
                if (!empty and breakBetween(prev, c.cp)) {
                    if (e == at) try l.commit() else break;
                }
                prev = c.cp;
                e += c.len;
                if (empty) spaces += 1 else {
                    spaces = 0;
                    solid = e;
                }
            }
            l.line.last_cp = prev;
            const lead: f32 = if (at == s.start) pad else 0;
            const trail: f32 = if (e == s.end) pad else 0;
            const w = (if (solid > at) l.m.width(l.m.ctx, src[at..solid], font) else 0) + lead;
            const gap = if (std.mem.findScalar(u8, src[solid..e], '\t') != null) l.m.width(l.m.ctx, src[solid..e], font) else @as(f32, @floatFromInt(spaces)) * blank;
            const full = w + gap + trail;
            try l.push(.{ .kind = kind, .span = index, .start = at, .end = e, .w = full, .solid = if (spaces > 0 and trail == 0) w else full, .font = font, .link = s.link, .style = s.style });
            at = e;
        }
    }

    fn push(l: *Layout, f: Frag) Error!void {
        if (l.line.n == l.line.unit.len) try l.commit();
        l.line.unit[l.line.n] = f;
        l.line.n += 1;
    }

    /// The pieces collected so far stay together on a line if they can.
    fn commit(l: *Layout) Error!void {
        const s = &l.line;
        if (s.n == 0) return;
        var total: f32 = 0;
        // A chip that is cut by a line ending gets an edge on both sides.
        var edges: f32 = 0;
        for (s.unit[0..s.n]) |f| {
            total += f.w;
            if (f.kind == .code) edges = 2 * l.o.theme.chip_pad;
        }
        total += s.unit[s.n - 1].solid - s.unit[s.n - 1].w;
        if (s.x > 0 and s.x + total + edges > s.w + 0.01) try l.endLine();
        if (total + edges <= s.w + 0.01) {
            for (s.unit[0..s.n]) |f| try l.append(f);
        } else for (s.unit[0..s.n]) |f| try l.split(f);
        s.n = 0;
    }

    /// A word wider than the line breaks between any two characters.
    fn split(l: *Layout, whole: Frag) Error!void {
        const s = &l.line;
        var f = whole;
        if ((f.kind != .text and f.kind != .code) or l.doc.spans[f.span].kind == .entity) {
            if (s.x > 0 and s.x + f.solid > s.w + 0.01) try l.endLine();
            return l.append(f);
        }
        const src = l.doc.source;
        const edges = if (f.kind == .code) 2 * l.o.theme.chip_pad else 0;
        while (s.x + f.solid + edges > s.w + 0.01) {
            const text = src[f.start..f.end];
            const room = s.w - s.x - edges;
            // The longest beginning that fits.
            var lo: usize = 0;
            var hi: usize = @min(text.len, @as(usize, @intFromFloat(@max(room, 0))) + 4);
            while (lo < hi) {
                var mid = lo + (hi - lo + 1) / 2;
                while (mid < text.len and text[mid] & 0xC0 == 0x80) mid += 1;
                if (mid > hi or l.m.width(l.m.ctx, text[0..mid], f.font) > room) {
                    hi = lo + (hi - lo + 1) / 2 - 1;
                } else lo = mid;
            }
            if (lo == 0) {
                if (s.x > 0) {
                    try l.endLine();
                    continue;
                }
                lo = md.decode(text).len;
            }
            if (lo >= text.len) break;
            var part = f;
            part.end = f.start + @as(u32, @intCast(lo));
            part.w = l.m.width(l.m.ctx, text[0..lo], f.font);
            part.solid = part.w;
            try l.append(part);
            try l.endLine();
            f.start = part.end;
            const last_edge: f32 = if (f.kind == .code and f.end == l.doc.spans[f.span].end) l.o.theme.chip_pad else 0;
            const rest = src[f.start..f.end];
            // Measured only near the end: no more than one pass over the word.
            if (@as(f32, @floatFromInt(rest.len)) > 4 * s.w + 64) {
                f.solid = std.math.floatMax(f32) / 4;
                f.w = f.solid;
            } else {
                f.solid = l.m.width(l.m.ctx, std.mem.trimEnd(u8, rest, " \t"), f.font) + last_edge;
                f.w = l.m.width(l.m.ctx, rest, f.font) + last_edge;
            }
        }
        try l.append(f);
    }

    fn append(l: *Layout, f: Frag) Error!void {
        const s = &l.line;
        if (l.n_items > s.first) {
            const last = &l.s.items[l.n_items - 1];
            if (last.span == f.span and last.end == f.start and last.kind == f.kind and (f.kind == .text or f.kind == .code)) {
                last.end = f.end;
                last.w += f.w;
                s.x += f.w;
                return;
            }
        }
        try l.add(.{ .kind = f.kind, .x = s.x, .y = f.up, .w = if (f.kind == .text or f.kind == .code) f.w else f.solid, .h = f.down, .font = f.font, .style = f.style, .start = f.start, .end = f.end, .span = f.span, .link = f.link, .aux = f.aux });
        s.x += f.w;
        // A chip that goes on from the line above has an edge here too.
        if (f.kind == .code and f.start > l.doc.spans[f.span].start) {
            s.x += l.o.theme.chip_pad;
            l.s.items[l.n_items - 1].w += l.o.theme.chip_pad;
        }
    }

    /// Gives the items of the line their place.
    fn endLine(l: *Layout) Error!void {
        const s = &l.line;
        const items = l.s.items[s.first..l.n_items];
        if (items.len == 0) {
            s.x = 0;
            return;
        }
        var up: f32 = 0;
        var down: f32 = 0;
        // Widths once more over whole runs, spaces at the very end left out.
        var x: f32 = 0;
        for (items, 0..) |*it, i| {
            if (it.kind == .text or it.kind == .code) {
                const pad: f32 = if (it.kind == .code) l.o.theme.chip_pad else 0;
                var buf: [4]u8 = undefined;
                var text = l.itemText(it.*, &buf);
                if (i + 1 == items.len) text = std.mem.trimEnd(u8, text, " \t");
                it.w = l.m.width(l.m.ctx, text, it.font) + 2 * pad;
                const m = l.m.metrics(l.m.ctx, it.font);
                up = @max(up, m.ascent);
                down = @max(down, m.descent);
            } else if (it.kind == .math or it.kind == .image) {
                up = @max(up, it.y);
                down = @max(down, it.h);
            }
            // What is left over is the space of a line ending in the source,
            // or a rounding difference of the shaper.
            const gap = if (i + 1 < items.len) items[i + 1].x - it.x - it.w else 0;
            it.x = x;
            x += it.w + if (gap < 0.6) 0 else gap;
        }
        var flip = s.rtl;
        if (s.mixed) if (try l.reorderLine()) |w| {
            x = w;
            flip = false;
        };
        const h = @max(s.h, @ceil(up + down + 2));
        const base = s.y + (h - up - down) / 2 + up;
        const free = s.w - x;
        s.widest = @max(s.widest, x);
        const shift: f32 = switch (s.how) {
            .center => @max(0, free / 2),
            .right => @max(0, free),
            else => if (s.rtl) free else 0,
        };
        for (l.s.items[s.first..l.n_items]) |*it| {
            if (flip) it.x = x - it.x - it.w;
            it.x += s.x0 + shift;
            it.y = s.y;
            it.h = h;
            it.baseline = base;
            if (it.style.sup) it.baseline -= it.font.size * 0.5;
            if (it.style.sub) it.baseline += it.font.size * 0.22;
        }
        s.y += h;
        s.x = 0;
        s.first = l.n_items;
    }

    /// Puts the items of a `mixed` line in visual order and cuts those that
    /// read both ways. Returns the line's width, null if it is in too many
    /// pieces for that.
    fn reorderLine(l: *Layout) Error!?f32 {
        const o = l.s.order;
        const first = l.line.first;
        const items = l.s.items[first..l.n_items];
        const last = items[items.len - 1];
        const a = o.indexOf(items[0].start);
        const b = o.indexOf(if (last.kind == .text) @max(last.end, 1) - 1 else last.start) + 1;
        const levels = o.line[0 .. b - a];
        o.para.lineLevels(a, b, levels);
        var n: usize = 0;
        for (items, 0..) |it, k| {
            // (a piece for the item, one for its blanks, one for the gap)
            if (n + 3 > o.pieces.len) return null;
            const from = std.math.clamp(o.indexOf(it.start), a, b - 1);
            const index: u32 = @intCast(k);
            o.pieces[n] = .{ .item = index, .start = it.start, .end = it.end, .w = it.w };
            o.levels[n] = levels[from - a];
            n += 1;
            if (it.kind == .text and !l.isAtom(it)) {
                const head = n - 1;
                const text = l.doc.source[it.start..it.end];
                // Blanks at the end of the line take no room.
                const solid = if (k + 1 == items.len) it.start + @as(u32, @intCast(std.mem.trimEnd(u8, text, " \t").len)) else it.end;
                var i = from + 1;
                while (i < b and o.at[i] < it.end) : (i += 1) {
                    if (o.cps[i] == LRI or o.cps[i] == PDI) continue;
                    const lv = levels[i - a];
                    if (o.at[i] == it.start or (lv == o.levels[n - 1] and o.at[i] != solid)) continue;
                    if (n + 3 > o.pieces.len) return null;
                    o.pieces[n - 1].end = o.at[i];
                    o.pieces[n] = .{ .item = index, .start = o.at[i], .end = it.end, .w = 0 };
                    o.levels[n] = lv;
                    n += 1;
                }
                if (n - head > 1) for (o.pieces[head..n]) |*p| {
                    p.w = if (p.start >= solid) 0 else l.m.width(l.m.ctx, l.doc.source[p.start..p.end], it.font);
                };
            }
            if (k + 1 == items.len) break;
            const next = items[k + 1];
            const gap = next.x - it.x - it.w;
            if (gap < 0.6) continue;
            var j = std.math.clamp(o.indexOf(next.start), a, b - 1);
            var level = @min(o.levels[n - 1], levels[j - a]);
            while (j > a and o.at[j - 1] >= it.end) j -= 1;
            if (o.at[j] >= it.end and o.at[j] < next.start) level = levels[j - a];
            o.pieces[n] = .{ .item = NONE, .start = 0, .end = 0, .w = gap };
            o.levels[n] = level;
            n += 1;
        }
        bidi.reorder(o.levels[0..n], o.seen[0..n]);
        var x: f32 = 0;
        for (o.seen[0..n]) |k| {
            o.pieces[k].x = x;
            x += o.pieces[k].w;
        }
        var count: u32 = 0;
        for (o.pieces[0..n]) |p| count += @intFromBool(p.item != NONE);
        if (l.s.items.len - first < count) return error.ItemsFull;
        // From the back: a piece never comes to stand before its item.
        var to = first + count;
        while (n > 0) {
            n -= 1;
            const p = o.pieces[n];
            if (p.item == NONE) continue;
            to -= 1;
            var it = l.s.items[first + p.item];
            it.start = p.start;
            it.end = p.end;
            it.x = p.x;
            it.w = p.w;
            it.font.rtl = it.kind != .code and o.levels[n] & 1 == 1;
            l.s.items[to] = it;
        }
        l.n_items = first + count;
        return x;
    }

    fn mathText(l: *Layout, b: md.Block, start: u32, end: u32) ?[]const u8 {
        const raw = l.doc.source[start..end];
        if (b.line_count == 1 or std.mem.findScalar(u8, raw, '\n') == null) return raw;
        return l.doc.copyRange(b, start, end, l.s.scratch);
    }

    fn setMath(l: *Layout, b: md.Block, start: u32, end: u32, display: bool, open: bool, size: f32) ?math.Result {
        const f = l.m.math orelse return null;
        const text = l.mathText(b, start, end) orelse return null;
        return math.layout(l.s.math, text, f, .{ .size = size, .display = display, .partial = open }) catch null;
    }

    fn formula(l: *Layout, b: md.Block, s: md.Span, index: u32, font_: Font) Error!void {
        const display = s.kind == .math_display;
        var font = font_;
        var set = l.setMath(b, s.start, s.end, display, s.open, font.size);
        // Text has no scroll bar: a wide formula gets smaller, and one that
        // would be too small to read is shown as source.
        for (0..3) |_| {
            const w = (set orelse break).box.w;
            if (w <= l.line.w) break;
            font.size = @floor(font.size * l.line.w / w * 20) / 20;
            set = if (font.size < font_.size * 0.6) null else l.setMath(b, s.start, s.end, display, s.open, font.size);
        } else set = null;
        const r = set orelse {
            font = font_;
            // Shown as source.
            var plain = s;
            plain.kind = .code;
            var mono = font;
            mono.mono = true;
            var at = s.start;
            // Line by line: the text must not run over a line ending.
            for (l.doc.blockLines(b)) |ln| {
                plain.start = @max(at, ln.start);
                plain.end = @min(s.end, ln.end);
                if (plain.end <= plain.start) continue;
                at = plain.end;
                try l.words(plain, index, mono);
                try l.space(mono);
            }
            return;
        };
        if (display) {
            try l.commit();
            try l.endLine();
        }
        try l.push(.{ .kind = .math, .span = index, .start = s.start, .end = s.end, .w = r.box.w, .solid = r.box.w, .font = font, .up = r.box.ascent, .down = r.box.descent, .link = s.link, .aux = @intFromBool(display) });
        l.line.last_cp = 'x';
        if (display) {
            try l.commit();
            const how = l.line.how;
            l.line.how = .center;
            try l.endLine();
            l.line.how = how;
            l.line.last_cp = ' ';
        }
    }

    fn picture(l: *Layout, s: md.Span, index: u32, font: Font) Error!void {
        const most = l.o.theme.image_max;
        var w: f32 = 0;
        var h: f32 = 0;
        if (l.m.image) |f| if (f(l.m.ctx, s.aux)) |size| {
            const k = @min(1, @min(@min(most[0], l.line.w) / @max(size[0], 1), most[1] / @max(size[1], 1)));
            w = size[0] * k;
            h = size[1] * k;
        };
        if (w == 0) {
            // A chip with the alternative text until the picture is there.
            w = @min(l.line.w, l.m.width(l.m.ctx, l.doc.source[s.start..s.end], font) + 34);
            h = font.size + 10;
        }
        try l.push(.{ .kind = .image, .span = index, .start = s.start, .end = s.end, .w = w, .solid = w, .font = font, .up = h - 4, .down = 4, .link = s.link, .aux = s.aux });
        l.line.last_cp = 'x';
    }

    /// Source shown as it is, wrapped.
    fn sourceLines(l: *Layout, b: md.Block, font: Font) Error!void {
        for (l.doc.blockLines(b), b.first_line..) |ln, index| {
            const text = l.doc.source[ln.start..ln.end];
            const cols = l.cellsPerLine(l.line.w, font);
            var it: RowIter = .{ .text = text, .cols = cols };
            while (it.next()) |r| {
                try l.add(.{ .kind = .code_line, .x = l.line.x0, .y = l.line.y, .w = l.codeWidth(text[r[0]..r[1]], font), .h = l.line.h, .baseline = l.line.y + l.baselineIn(font, l.line.h), .font = font, .start = ln.start + r[0], .end = ln.start + r[1], .span = @intCast(index) });
                l.line.y += l.line.h;
            }
        }
    }

    // ── Formulas ─────────────────────────────────────────────────────────

    fn mathLeaf(l: *Layout, block: u32) Error!void {
        const b = l.doc.blocks[block];
        const t = l.o.theme;
        const leaf = try l.begin(block);
        if (b.line_count == 0) return l.finish(leaf, l.lineHeight(t.size));
        const lines = l.doc.blockLines(b);
        const start = lines[0].start;
        const end = lines[lines.len - 1].end;
        const size = t.size * 1.1;
        // Left open at a blank line: not a formula after all.
        const r = if (!b.complete and !b.open) null else l.setMath(b, start, end, true, !b.complete, size);
        if (r) |f| {
            const over = f.box.w > leaf.w;
            const h = @ceil(f.box.height() + 12) + if (over) t.scroll_room else 0;
            leaf.region = try l.addRegion(.{ .kind = .math, .block = block, .x = leaf.x, .y = leaf.y, .w = leaf.w, .h = h, .content_w = @max(f.box.w, 0) });
            try l.add(.{ .kind = .math, .x = leaf.x + if (over) 0 else (leaf.w - f.box.w) / 2, .y = leaf.y, .w = f.box.w, .h = h, .baseline = leaf.y + 6 + f.box.ascent, .font = .{ .size = size }, .start = start, .end = end, .aux = 1 });
            return l.finish(leaf, h);
        }
        l.startLines(leaf.x, leaf.w, leaf.y, l.lineHeight(t.size * t.code_size));
        try l.sourceLines(b, .{ .size = t.size * t.code_size, .mono = true });
        l.finish(leaf, l.line.y - leaf.y);
    }

    /// The pieces of a `math` item, relative to (x, baseline). Valid until the
    /// next call or update.
    pub fn mathPieces(l: *Layout, leaf: Leaf, it: Item) ?math.Result {
        const b = l.doc.blocks[leaf.block];
        const open = if (it.span != NONE) l.doc.spans[it.span].open else !b.complete;
        return l.setMath(b, it.start, it.end, it.aux == 1, open, it.font.size);
    }

    // ── Code ─────────────────────────────────────────────────────────────

    fn cellsPerLine(l: *Layout, w: f32, font: Font) u32 {
        return @intFromFloat(@max(4, @floor(w / @max(l.m.width(l.m.ctx, "0", font), 0.5))));
    }

    /// Width with tabs every four columns.
    fn codeWidth(l: *Layout, text: []const u8, font: Font) f32 {
        const cell = l.m.width(l.m.ctx, "0", font);
        var x: f32 = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\t') {
                x = tabStop(x, cell);
                i += 1;
                continue;
            }
            var e = i;
            var ascii = true;
            while (e < text.len and text[e] != '\t') : (e += 1) ascii = ascii and text[e] < 0x80;
            x += if (ascii) @as(f32, @floatFromInt(e - i)) * cell else l.m.width(l.m.ctx, text[i..e], font);
            i = e;
        }
        return x;
    }

    fn codeLeaf(l: *Layout, block: u32, was: ?Leaf) Error!void {
        const b = l.doc.blocks[block];
        const t = l.o.theme;
        const font: Font = .{ .size = t.size * t.code_size, .mono = true };
        const pitch = @round(font.size * t.code_line);
        const lines = l.doc.blockLines(b);
        const lang = hl.detect(l.doc.language(b));
        const choice = l.o.of(block);
        const wrap = choice.wrap orelse l.o.wrap_code;
        const most: u32 = if (l.o.max_code_lines == 0 or choice.expanded) NONE else l.o.max_code_lines;
        if (b.first_line + b.line_count > l.s.states.len) return error.StatesFull;
        const leaf = try l.begin(block);
        var note: f32 = 0;
        if (l.o.figure) |f| switch (f.place(f.ctx, l.doc, block, leaf.w, choice.source)) {
            .code => {},
            .note => |h| note = h,
            .picture => |h| {
                leaf.lines = 0;
                leaf.lang = lang;
                leaf.region = try l.addRegion(.{ .kind = .figure, .block = block, .x = leaf.x, .y = leaf.y, .w = leaf.w, .h = h, .content_w = leaf.w, .lang = lang });
                return l.finish(leaf, h);
            },
        };
        const top = leaf.y + t.code_header + t.code_top;
        const x = leaf.x + t.code_pad + t.code_left;
        const room = leaf.w - 2 * t.code_pad - t.code_left;
        const base = l.baselineIn(font, pitch);
        // Lines of a growing block that were laid out before stay as they
        // are, except the last. The items are still where they were.
        var done: u32 = 0;
        var widest: f32 = 0;
        if (was) |o| if (o.first == leaf.first and o.decor == leaf.decor and o.y == leaf.y and o.lines > 1 and lines.len >= o.lines and l.sameCode(b, o, lang)) {
            done = o.lines - 1;
            widest = o.stable_w;
            var n = o.first + o.count;
            while (n > o.first + o.decor and l.s.items[n - 1].span >= b.first_line + done) n -= 1;
            l.n_items = n;
        };
        var y = if (l.n_items > leaf.first + leaf.decor) l.s.items[l.n_items - 1].y + pitch else top;
        const cols = l.cellsPerLine(room, font);
        for (lines[done..], b.first_line + done..) |ln, index| {
            const text = l.doc.source[ln.start..ln.end];
            if (index == b.first_line) l.s.states[index] = .{};
            if (index + 1 < l.s.states.len) l.s.states[index + 1] = hl.line(lang, l.s.states[index], text, &.{}).state;
            leaf.stable_w = widest;
            if (index - b.first_line >= most) continue;
            var it: RowIter = .{ .text = text, .cols = if (wrap) cols else NONE };
            while (it.next()) |r| {
                const w = l.codeWidth(text[r[0]..r[1]], font) + @as(f32, @floatFromInt(ln.pad)) * l.m.width(l.m.ctx, "0", font);
                widest = @max(widest, w);
                try l.add(.{ .kind = .code_line, .x = x, .y = y, .w = w, .h = pitch, .baseline = y + base, .font = font, .start = ln.start + r[0], .end = ln.start + r[1], .span = @intCast(index), .aux = if (r[0] == 0) ln.pad else 0 });
                y += pitch;
            }
        }
        const hidden: u32 = if (lines.len > most) @as(u32, @intCast(lines.len)) - most else 0;
        if (y == top) y += pitch;
        const foldable = l.o.max_code_lines != 0 and lines.len > l.o.max_code_lines;
        const h = y + t.code_pad - leaf.y + if (foldable) t.code_footer else 0;
        leaf.lines = @intCast(lines.len);
        leaf.lang = lang;
        leaf.region = try l.addRegion(.{
            .kind = .code,
            .block = block,
            .x = leaf.x,
            .y = leaf.y,
            .w = leaf.w,
            .h = h,
            .top = t.code_header,
            .content_w = widest + 2 * t.code_pad + t.code_left,
            .hidden = hidden,
            .foldable = foldable,
            .wrapped = wrap,
            .lang = lang,
            .note = note,
        });
        l.finish(leaf, h + note);
    }

    /// The kept items of a code block are valid: same start, same language.
    fn sameCode(l: *Layout, b: md.Block, was: Leaf, lang: hl.Lang) bool {
        if (was.count <= was.decor) return false;
        const it = l.s.items[was.first + was.decor];
        return it.kind == .code_line and it.span == b.first_line and it.start == l.doc.lines[b.first_line].start and lang == was.lang;
    }

    pub const Run = struct { text: []const u8, x: f32, kind: hl.Kind };

    /// The coloured pieces of a `code_line`, tabs resolved to positions.
    /// `x` counts from the item's left edge. Pieces that do not fit in `out`
    /// are joined into one plain piece at the end.
    pub fn codeRuns(l: *const Layout, leaf: Leaf, it: Item, out: []Run) []const Run {
        const src = l.doc.source;
        const ln = l.doc.lines[it.span];
        const cell = l.m.width(l.m.ctx, "0", it.font);
        var toks: [512]hl.Token = undefined;
        var n_toks: usize = 0;
        if (leaf.kind == .code) n_toks = hl.line(l.s.regions[leaf.region].lang, l.s.states[it.span], src[ln.start..ln.end], &toks).count;
        var n: usize = 0;
        var x: f32 = @as(f32, @floatFromInt(it.aux)) * cell;
        var at = it.start;
        var k: usize = 0;
        while (at < it.end) {
            if (src[at] == '\t') {
                x = tabStop(x, cell);
                at += 1;
                continue;
            }
            while (k < n_toks and ln.start + toks[k].end <= at) k += 1;
            var end = it.end;
            var kind: hl.Kind = .plain;
            if (k < n_toks) {
                if (ln.start + toks[k].start <= at) {
                    kind = toks[k].kind;
                    end = @min(end, ln.start + toks[k].end);
                } else end = @min(end, ln.start + toks[k].start);
            }
            if (n + 1 == out.len) {
                kind = .plain;
                end = it.end;
            }
            var e = at;
            var ascii = true;
            while (e < end and src[e] != '\t') : (e += 1) ascii = ascii and src[e] < 0x80;
            if (n == out.len) break;
            out[n] = .{ .text = src[at..e], .x = x, .kind = kind };
            n += 1;
            x += if (ascii) @as(f32, @floatFromInt(e - at)) * cell else l.m.width(l.m.ctx, src[at..e], it.font);
            at = e;
        }
        return out[0..n];
    }

    // ── Tables ───────────────────────────────────────────────────────────

    /// Natural and least width of a cell.
    fn cellWidth(l: *Layout, b: md.Block, header: bool) [2]f32 {
        const base: Font = .{ .size = l.o.theme.size, .bold = header };
        var all: f32 = 0;
        var most: f32 = 0;
        var row: f32 = 0;
        for (l.doc.blockSpans(b)) |s| {
            const font = l.fontOf(base, s);
            var w: f32 = 0;
            var word: f32 = 0;
            switch (s.kind) {
                .hard_break => {
                    all = @max(all, row);
                    row = 0;
                    continue;
                },
                .math, .math_display => {
                    w = if (l.setMath(b, s.start, s.end, s.kind == .math_display, s.open, font.size)) |r| r.box.w else l.m.width(l.m.ctx, l.doc.source[s.start..s.end], font);
                    word = w;
                },
                .image => {
                    w = l.m.width(l.m.ctx, l.doc.source[s.start..s.end], font) + 34;
                    if (l.m.image) |f| if (f(l.m.ctx, s.aux)) |size| {
                        w = @min(size[0], l.o.theme.image_max[0]);
                    };
                    word = @min(w, 120);
                },
                else => {
                    var buf: [4]u8 = undefined;
                    const text = l.doc.spanText(s, &buf);
                    w = l.m.width(l.m.ctx, text, font) + if (s.kind == .code) 2 * l.o.theme.chip_pad else 0;
                    // The longest word, estimated by its share of the text.
                    var long: usize = 0;
                    var it = std.mem.tokenizeAny(u8, text, " -");
                    while (it.next()) |x| long = @max(long, x.len);
                    word = if (text.len == 0) 0 else w * @as(f32, @floatFromInt(long)) / @as(f32, @floatFromInt(text.len));
                },
            }
            row += w;
            most = @max(most, word);
        }
        all = @max(all, row);
        return .{ all + 1, @min(most * 1.1 + 1, 160) };
    }

    /// Column widths of a table. Rows from `from` on are measured again.
    /// True when no width differs from the last time.
    fn columns(l: *Layout, table: u32, from: u32) Error!bool {
        const bs = l.doc.blocks;
        const t = l.o.theme;
        const c = &l.table;
        const tb = bs[table];
        const n: usize = @min(@max(tb.num, 1), MAX_COLS);
        const old = c.*;
        if (c.block != table or c.upto > from) {
            c.block = table;
            c.upto = table + 1;
            c.nat = @splat(24);
            c.least = @splat(24);
        }
        var nat = c.nat;
        var least = c.least;
        var i = c.upto;
        while (i < tb.end) {
            const row = bs[i];
            // The last row may still change: it does not go into the cache.
            if (row.end >= tb.end) {
                c.nat = nat;
                c.least = least;
                c.upto = i;
            }
            for (bs[i + 1 .. row.end]) |cell| {
                const w = l.cellWidth(cell, row.header);
                const k = @min(cell.num, MAX_COLS - 1);
                nat[k] = @max(nat[k], w[0]);
                least[k] = @max(least[k], w[1]);
            }
            i = row.end;
        }
        var sum_nat: f32 = 0;
        var sum_least: f32 = 0;
        for (nat[0..n], least[0..n]) |*a, *b| {
            b.* = @min(a.*, b.*);
            sum_nat += a.*;
            sum_least += b.*;
        }
        const edges = l.sides(table);
        const room = l.o.width - edges.l - edges.r - 2 * t.cell_pad_x * @as(f32, @floatFromInt(n));
        c.w = @splat(0);
        for (c.w[0..n], nat[0..n], least[0..n]) |*w, a, b| {
            w.* = if (sum_nat <= room) a else if (sum_least <= room) b + (a - b) * (room - sum_least) / @max(sum_nat - sum_least, 0.01) else std.math.clamp(a, b, @max(b, t.cell_max));
            w.* = @floor(w.* * 4) / 4;
        }
        return old.block == table and std.mem.eql(f32, old.w[0..n], c.w[0..n]);
    }

    fn startTable(l: *Layout, table: u32) Error!void {
        const edges = l.sides(table);
        const region = try l.addRegion(.{ .kind = .table, .block = table, .x = edges.l, .y = 0, .w = l.o.width - edges.l - edges.r, .h = 0, .content_w = 0, .rtl = l.mirrored(table) });
        try l.rows(table, table + 1, region);
        l.s.regions[region].y = l.s.leaves[l.leafOf(table + 1)].y;
        l.s.regions[region].h = l.bottom() - l.s.regions[region].y;
    }

    fn rows(l: *Layout, table: u32, from: u32, region: u32) Error!void {
        const bs = l.doc.blocks;
        const t = l.o.theme;
        const cols: usize = @min(@max(bs[table].num, 1), MAX_COLS);
        var total: f32 = 0;
        for (l.table.w[0..cols]) |w| total += w + 2 * t.cell_pad_x;
        const r = &l.s.regions[region];
        // The first column is at the right: the table starts there, and
        // shows that end until the reader scrolls.
        const x0 = r.x + if (r.rtl) @max(0, r.w - total) else 0;
        const at_start = r.scroll_x >= r.maxScroll() - 0.5;
        if (from > table + 1) l.endRows(region, false);
        var i = from;
        while (i < bs[table].end) {
            const row = bs[i];
            if (row.end == i + 1) {
                i += 1;
                continue;
            }
            const first_leaf = l.n_leaves;
            var y: f32 = undefined;
            var h: f32 = l.lineHeight(t.size);
            var x = if (r.rtl) x0 + total else x0;
            for (i + 1..row.end) |c| {
                const at: u32 = @intCast(c);
                const cell = bs[c];
                const w = l.table.w[@min(cell.num, MAX_COLS - 1)];
                var leaf: *Leaf = undefined;
                if (c == i + 1) {
                    if (row.header) {
                        leaf = try l.begin(at);
                        // A table does not carry the gap of a line of text.
                        y = leaf.y;
                    } else {
                        y = l.bottom();
                        leaf = try l.addLeaf(.{ .block = at, .y = y, .h = 0, .x = x, .w = 0, .first = l.n_items, .kind = .cell });
                        var p = bs[table].parent;
                        while (p != NONE) : (p = bs[p].parent) if (bs[p].kind == .quote)
                            try l.add(.{ .kind = .quote_bar, .x = l.barX(p), .y = y, .w = 3, .h = 0 });
                    }
                    if (row.header) try l.add(.{ .kind = .row_fill, .x = x0, .y = y, .w = total, .h = 0 });
                    try l.add(.{ .kind = .row_line, .x = x0, .y = y, .w = total, .h = 0 });
                    leaf.decor = l.n_items - leaf.first;
                } else leaf = try l.addLeaf(.{ .block = at, .y = y, .h = 0, .x = x, .w = 0, .first = l.n_items, .kind = .cell });
                leaf.w = w + 2 * t.cell_pad_x;
                if (r.rtl) x -= leaf.w;
                leaf.x = x;
                leaf.region = region;
                l.startLines(x + t.cell_pad_x, w, y + t.cell_pad_y, l.lineHeight(t.size));
                try l.inlineSpans(cell, .{ .size = t.size, .bold = row.header }, cell.alignment());
                leaf.count = l.n_items - leaf.first;
                h = @max(h, l.line.y - y - t.cell_pad_y);
                if (!r.rtl) x += leaf.w;
            }
            h += 2 * t.cell_pad_y;
            for (l.s.leaves[first_leaf..l.n_leaves]) |*leaf| {
                leaf.h = h;
                for (l.s.items[leaf.first..][0..leaf.decor]) |*it| switch (it.kind) {
                    .row_fill => it.h = h,
                    // (`baseline` keeps the height, for `endRows`)
                    .row_line => {
                        it.y = y + h;
                        it.baseline = h;
                    },
                    .quote_bar => it.h = y + h - it.y,
                    else => {},
                };
            }
            i = row.end;
        }
        r.content_w = total;
        l.endRows(region, true);
        r.h = l.bottom() - r.y;
        r.scroll_x = if (r.rtl and at_start) r.maxScroll() else @min(r.scroll_x, r.maxScroll());
    }

    /// Room for the scroll bar under the row that is the last one now, or none
    /// when more rows follow it.
    fn endRows(l: *Layout, region: u32, last: bool) void {
        const r = l.s.regions[region];
        const room = if (last and r.content_w > r.w) l.o.theme.scroll_room else 0;
        const end = l.n_leaves;
        if (end == 0 or l.s.leaves[end - 1].region != region) return;
        var first = end - 1;
        while (first > 0 and l.s.leaves[first - 1].region == region and l.s.leaves[first - 1].y == l.s.leaves[first].y) first -= 1;
        const top = l.s.leaves[first];
        const decor = l.s.items[top.first..][0..top.decor];
        var h = top.h;
        for (decor) |it| {
            if (it.kind == .row_line) h = it.baseline + room;
        }
        for (l.s.leaves[first..end]) |*leaf| leaf.h = h;
        for (decor) |*it| {
            if (it.kind == .quote_bar) it.h = top.y + h - it.y;
        }
    }

    // ── Looking things up ────────────────────────────────────────────────

    pub fn leaves(l: *const Layout) []const Leaf {
        return l.s.leaves[0..l.n_leaves];
    }
    pub fn regions(l: *Layout) []Region {
        return l.s.regions[0..l.n_regions];
    }
    pub fn leafItems(l: *const Layout, leaf: Leaf) []const Item {
        return l.s.items[leaf.first..][0..leaf.count];
    }

    /// First leaf that ends below `y`.
    fn leafAt(l: *const Layout, y: f32) u32 {
        var lo: u32 = 0;
        var hi = l.n_leaves;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const f = l.s.leaves[mid];
            if (f.y + f.h <= y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub const Visible = struct {
        l: *const Layout,
        y0: f32,
        y1: f32,
        leaf: u32,
        item: u32 = 0,
        state: enum { enter, decor, lines } = .enter,

        pub const Entry = struct { item: *const Item, leaf: *const Leaf };

        pub fn next(v: *Visible) ?Entry {
            while (v.leaf < v.l.n_leaves) {
                const f = &v.l.s.leaves[v.leaf];
                switch (v.state) {
                    .enter => {
                        // A bar may reach up into the gap above its leaf.
                        if (f.y - 64 >= v.y1) return null;
                        v.item = f.first;
                        v.state = .decor;
                    },
                    .decor => {
                        if (v.item < f.first + f.decor) {
                            v.item += 1;
                            const it = &v.l.s.items[v.item - 1];
                            if (it.y >= v.y1 or it.y + it.h < v.y0) continue;
                            return .{ .item = it, .leaf = f };
                        }
                        v.item = v.l.firstLine(f, v.y0);
                        v.state = .lines;
                    },
                    .lines => {
                        if (v.item < f.first + f.count and v.l.s.items[v.item].y < v.y1) {
                            v.item += 1;
                            return .{ .item = &v.l.s.items[v.item - 1], .leaf = f };
                        }
                        v.leaf += 1;
                        v.state = .enter;
                    },
                }
            }
            return null;
        }
    };

    /// What touches the band `y0..y1`, from top to bottom.
    pub fn visible(l: *const Layout, y0: f32, y1: f32) Visible {
        return .{ .l = l, .y0 = y0, .y1 = y1, .leaf = l.leafAt(y0) };
    }

    /// First item of a leaf's lines that ends below `y`.
    fn firstLine(l: *const Layout, f: *const Leaf, y: f32) u32 {
        var lo = f.first + f.decor;
        var hi = f.first + f.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const it = l.s.items[mid];
            if (it.y + it.h <= y) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Top of the leaf that shows source offset `at`, to scroll to it.
    pub fn yOf(l: *const Layout, at: u32) f32 {
        const f = l.leafWith(at) orelse return 0;
        const leaf = l.s.leaves[f];
        var y = leaf.y;
        for (l.s.items[leaf.first + leaf.decor .. leaf.first + leaf.count]) |it| {
            if (it.start > at) break;
            y = it.y;
        }
        return y;
    }

    fn leafWith(l: *const Layout, at: u32) ?u32 {
        if (l.n_leaves == 0) return null;
        var lo: u32 = 0;
        var hi = l.n_leaves;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (l.doc.blocks[l.s.leaves[mid].block].src_start <= at) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) 0 else lo - 1;
    }

    /// The text of an item. `buf` holds a resolved entity.
    pub fn itemText(l: *const Layout, it: Item, buf: *[4]u8) []const u8 {
        if (it.span != NONE and it.kind == .text) {
            const s = l.doc.spans[it.span];
            if (s.kind == .entity) return l.doc.spanText(s, buf);
        }
        return l.doc.source[it.start..it.end];
    }

    fn padOf(l: *const Layout, it: Item) f32 {
        return if (it.kind == .code) l.o.theme.chip_pad else 0;
    }

    fn isAtom(l: *const Layout, it: Item) bool {
        return switch (it.kind) {
            .math, .image, .footnote_ref => true,
            .text => it.span != NONE and l.doc.spans[it.span].kind == .entity,
            else => false,
        };
    }

    /// x of the caret before source offset `at`, inside the item.
    fn caretIn(l: *const Layout, it: Item, at: u32) f32 {
        // Blanks at the end of a line take no room.
        if (it.w == 0) return it.x;
        if (l.isAtom(it)) return if ((at <= it.start) != it.font.rtl) it.x else it.x + it.w;
        if (at <= it.start) return if (it.kind == .code_line) it.x else it.x + l.edge(it, 0);
        const k = @min(at, it.end) - it.start;
        const text = l.doc.source[it.start..it.end];
        if (it.kind == .code_line) return it.x + @as(f32, @floatFromInt(it.aux)) * l.m.width(l.m.ctx, "0", it.font) + @constCast(l).codeWidth(text[0..k], it.font);
        return it.x + l.edge(it, k);
    }

    fn edge(l: *const Layout, it: Item, k: usize) f32 {
        return l.padOf(it) + l.m.caretX(l.doc.source[it.start..it.end], k, it.font);
    }

    /// What is at a point, in document coordinates. Region scrolling is taken
    /// into account.
    pub fn hit(l: *const Layout, px: f32, y: f32) ?Hit {
        if (l.n_leaves == 0) return null;
        var f = @min(l.leafAt(y), l.n_leaves - 1);
        var leaf = l.s.leaves[f];
        var x = px;
        if (leaf.region != NONE) x += l.s.regions[leaf.region].scroll_x;
        // The cells of a row stand side by side.
        if (leaf.kind == .cell) {
            var k = f;
            var far: f32 = std.math.floatMax(f32);
            while (k < l.n_leaves and l.s.leaves[k].y == leaf.y) : (k += 1) {
                const c = l.s.leaves[k];
                const d = if (x < c.x) c.x - x else if (x >= c.x + c.w) x - c.x - c.w + 0.01 else 0;
                if (d < far) {
                    far = d;
                    f = k;
                }
            }
            leaf = l.s.leaves[f];
        }
        const b = l.doc.blocks[leaf.block];
        var h: Hit = .{ .leaf = f, .item = NONE, .offset = b.src_start, .region = leaf.region };
        const from = leaf.first + leaf.decor;
        const to = leaf.first + leaf.count;
        if (from == to) return h;
        var i = @min(l.firstLine(&l.s.leaves[f], y), to - 1);
        const line_y = l.s.items[i].y;
        while (i > from and l.s.items[i - 1].y == line_y) i -= 1;
        // Nearest item of that line.
        var best = i;
        var far: f32 = std.math.floatMax(f32);
        while (i < to and l.s.items[i].y == line_y) : (i += 1) {
            const it = l.s.items[i];
            if (!it.kind.isText()) continue;
            const d = if (x < it.x) it.x - x else if (x > it.x + it.w) x - it.x - it.w else 0;
            if (d < far) {
                far = d;
                best = i;
            }
        }
        const it = l.s.items[best];
        h.item = best;
        h.inside = far == 0 and y >= it.y and y < it.y + it.h and it.kind.isText();
        if (h.inside) h.link = it.link;
        if (l.isAtom(it)) {
            h.offset = if ((x < it.x + it.w / 2) != it.font.rtl) it.start else it.end;
        } else if (it.kind == .code_line) {
            h.offset = it.start + l.codeOffset(leaf, it, x - it.x);
        } else {
            h.offset = it.start + @as(u32, @intCast(l.m.offsetAt(l.doc.source[it.start..it.end], x - it.x - l.padOf(it), it.font)));
        }
        return h;
    }

    /// Source offset of a run's end.
    fn after(l: *const Layout, r: Run) u32 {
        return @intCast(@intFromPtr(r.text.ptr) - @intFromPtr(l.doc.source.ptr) + r.text.len);
    }

    /// What a..b covers of code that holds right-to-left text; 0 when the two
    /// carets say it all.
    fn mixedParts(l: *const Layout, leaf: Leaf, it: Item, a: u32, b: u32, out: []Extent) usize {
        const f = l.m.extents orelse return 0;
        if ((it.kind != .code and it.kind != .code_line) or !hasRtl(l.doc.source[it.start..it.end])) return 0;
        if (it.kind == .code) {
            const n = f(l.m.ctx, l.doc.source[it.start..it.end], a - it.start, b - it.start, it.font, out);
            for (out[0..n]) |*p| p.x += it.x + l.padOf(it);
            return n;
        }
        var buf: [256]Run = undefined;
        var n: usize = 0;
        for (l.codeRuns(leaf, it, &buf)) |r| {
            const end = l.after(r);
            const start = end - @as(u32, @intCast(r.text.len));
            if (end <= a or start >= b) continue;
            const m = f(l.m.ctx, r.text, @max(a, start) - start, @min(b, end) - start, it.font, out[n..]);
            for (out[n..][0..m]) |*p| p.x += it.x + r.x;
            n += m;
        }
        return n;
    }

    fn codeOffset(l: *const Layout, leaf: Leaf, it: Item, x: f32) u32 {
        const text = l.doc.source[it.start..it.end];
        if (hasRtl(text)) {
            var buf: [256]Run = undefined;
            for (l.codeRuns(leaf, it, &buf)) |r| {
                const w = l.m.width(l.m.ctx, r.text, it.font);
                if (x >= r.x + w and l.after(r) < it.end) continue;
                return l.after(r) - @as(u32, @intCast(r.text.len)) + @as(u32, @intCast(l.m.offsetAt(r.text, x - r.x, it.font))) - it.start;
            }
            return 0;
        }
        const cell = l.m.width(l.m.ctx, "0", it.font);
        var at = @as(f32, @floatFromInt(it.aux)) * cell;
        var i: usize = 0;
        while (i < text.len) {
            const c = md.decode(text[i..]);
            const next = if (c.cp == '\t') tabStop(at, cell) else if (c.cp < 0x80) at + cell else at + l.m.width(l.m.ctx, text[i..][0..c.len], it.font);
            if (x < (at + next) / 2) break;
            at = next;
            i += c.len;
        }
        return @intCast(i);
    }

    /// Boxes behind the selected (or found) source range, limited to the band
    /// `y0..y1`. Null when `out` is too small.
    pub fn rects(l: *const Layout, a: u32, b: u32, y0: f32, y1: f32, out: []Rect) ?[]const Rect {
        if (b <= a) return out[0..0];
        var n: usize = 0;
        var v = l.visible(y0, y1);
        while (v.next()) |e| {
            const it = e.item.*;
            if (!it.kind.isText()) continue;
            // Empty code lines inside the range show a small mark.
            const none = it.start == it.end and it.start >= a and it.start < b;
            if (!none and (it.end <= a or it.start >= b)) continue;
            var parts: [32]Extent = undefined;
            const n_parts = if (none) 0 else l.mixedParts(e.leaf.*, it, @max(a, it.start), @min(b, it.end), &parts);
            if (n_parts == 0) {
                const p = l.caretIn(it, a);
                const q = if (none) p + it.font.size * 0.3 else l.caretIn(it, b);
                parts[0] = .{ .x = @min(p, q), .w = @abs(p - q) };
            }
            const close = it.font.size * 0.7;
            for (parts[0..@max(n_parts, 1)]) |part| {
                if (n > 0 and out[n - 1].y == it.y and out[n - 1].region == e.leaf.region) {
                    // Next to the last one, on either side: one box.
                    const r = &out[n - 1];
                    const right = part.x + part.w;
                    if ((part.x >= r.x and part.x - (r.x + r.w) < close) or (right <= r.x + r.w and r.x - right < close)) {
                        const lo = @min(r.x, part.x);
                        r.w = @max(r.x + r.w, right) - lo;
                        r.x = lo;
                        continue;
                    }
                }
                if (n == out.len) return null;
                out[n] = .{ .x = part.x, .y = it.y, .w = part.w, .h = it.h, .region = e.leaf.region };
                n += 1;
            }
        }
        return out[0..n];
    }
};

fn tabStop(x: f32, cell: f32) f32 {
    const col = @round(x / cell);
    return (@floor(col / 4) + 1) * 4 * cell;
}

/// Splits a code line into rows of `cols` columns, after a space if there is
/// one near the end. An empty line is one empty row.
const RowIter = struct {
    text: []const u8,
    cols: u32,
    at: usize = 0,
    any: bool = false,

    fn next(r: *RowIter) ?[2]u32 {
        if (r.at >= r.text.len and r.any) return null;
        r.any = true;
        const from = r.at;
        if (r.cols == NONE) {
            r.at = r.text.len;
            return .{ @intCast(from), @intCast(r.at) };
        }
        var col: u32 = 0;
        var i = from;
        var gap: usize = 0;
        while (i < r.text.len) {
            const c = md.decode(r.text[i..]);
            const w: u32 = if (c.cp == '\t') 4 - col % 4 else if (md.isCjk(c.cp)) 2 else 1;
            if (col + w > r.cols and i > from) {
                r.at = if (gap > from + (i - from) / 2) gap else i;
                return .{ @intCast(from), @intCast(r.at) };
            }
            col += w;
            i += c.len;
            if (c.cp == ' ') gap = i;
        }
        r.at = i;
        return .{ @intCast(from), @intCast(i) };
    }
};

/// Whether a line may break between two characters (a small part of UAX #14:
/// spaces, hyphens, and scripts without spaces).
pub fn breakBetween(a: u21, b: u21) bool {
    if (a == 0) return false;
    if (b == ' ' or b == '\t') return false;
    if (a == ' ' or a == '\t' or a == 0x200B) return true;
    if (a == '-' or a == 0x2010 or a == 0x2013) return b >= 0x80 or std.ascii.isAlphabetic(@intCast(b));
    if (a == 0x2014) return true;
    if (!md.isCjk(a) and !md.isCjk(b)) return false;
    return !noStart(b) and !noEnd(a);
}
fn noStart(c: u21) bool {
    return switch (c) {
        '!', ')', ',', '.', ':', ';', '?', ']', '}', '%', 0x2019, 0x201D, 0x2026 => true,
        0x3001, 0x3002, 0x3005, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0x3017, 0x301F => true,
        0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x308E, 0x309B...0x309E => true,
        0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30C3, 0x30E3, 0x30E5, 0x30E7, 0x30EE, 0x30F5, 0x30F6, 0x30FB...0x30FE => true,
        0xFF01, 0xFF05, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3D, 0xFF5D, 0xFF60 => true,
        else => false,
    };
}
fn noEnd(c: u21) bool {
    return switch (c) {
        '(', '[', '{', '$', 0x2018, 0x201C, 0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0x301D, 0xFF08, 0xFF3B, 0xFF5B, 0xFFE5 => true,
        else => false,
    };
}

// ── Selecting and copying ────────────────────────────────────────────────

pub const CopyError = error{NoSpace};

/// The word, or run of spaces or signs, around a source offset.
pub fn wordAt(doc: md.Doc, at: u32) [2]u32 {
    const leaf = leafAround(doc, at) orelse return .{ at, at };
    const ends = contentRange(doc, leaf);
    const src = doc.source;
    const pos = std.math.clamp(at, ends[0], ends[1]);
    if (ends[1] == ends[0]) return ends;
    const kind = charKind(src, if (pos == ends[1]) back(src, pos, ends[0]) else pos);
    var a = pos;
    while (a > ends[0]) {
        const p = back(src, a, ends[0]);
        if (charKind(src, p) != kind) break;
        a = p;
    }
    var b = pos;
    while (b < ends[1] and charKind(src, b) == kind) b += md.decode(src[b..]).len;
    return .{ a, @min(b, ends[1]) };
}

/// The whole text of the leaf at an offset, for a triple click.
pub fn leafRange(doc: md.Doc, at: u32) [2]u32 {
    const leaf = leafAround(doc, at) orelse return .{ at, at };
    return contentRange(doc, leaf);
}

fn back(src: []const u8, at: u32, low: u32) u32 {
    var p = at - 1;
    while (p > low and src[p] & 0xC0 == 0x80) p -= 1;
    return p;
}

fn charKind(src: []const u8, at: u32) u8 {
    const c = md.decode(src[at..]).cp;
    if (c == '\n' or md.isWhite(c)) return 0;
    if (c == '_' or c == '\'') return 1;
    if (md.isPunctuation(c)) return 2;
    return if (md.isCjk(c)) 3 else 1;
}

fn leafAround(doc: md.Doc, at: u32) ?u32 {
    var found: ?u32 = null;
    for (doc.blocks, 0..) |b, i| {
        if (b.src_start > at) break;
        if (b.kind.isLeaf()) found = @intCast(i);
    }
    return found;
}

/// First and last source offset of what a leaf shows.
fn contentRange(doc: md.Doc, leaf: u32) [2]u32 {
    const b = doc.blocks[leaf];
    if (b.kind.hasSpans() and b.span_count > 0) {
        const s = doc.blockSpans(b);
        return .{ s[0].start, s[s.len - 1].end };
    }
    if (b.line_count > 0) {
        const l = doc.blockLines(b);
        return .{ l[0].start, l[l.len - 1].end };
    }
    return .{ b.src_start, b.src_start };
}

const Writer = struct {
    out: []u8,
    n: usize = 0,
    fn put(w: *Writer, s: []const u8) CopyError!void {
        if (s.len > w.out.len - w.n) return error.NoSpace;
        @memcpy(w.out[w.n..][0..s.len], s);
        w.n += s.len;
    }
    fn number(w: *Writer, v: u32) CopyError!void {
        var b: [12]u8 = undefined;
        try w.put(std.fmt.bufPrint(&b, "{d}", .{v}) catch unreachable);
    }
};

/// The selected text as it reads: no marks, cells separated by tabs, items
/// with their bullet or number.
pub fn copyPlain(doc: md.Doc, a: u32, b: u32, out: []u8) CopyError![]const u8 {
    var w: Writer = .{ .out = out };
    var prev: u32 = NONE;
    for (doc.blocks, 0..) |x, index| {
        const i: u32 = @intCast(index);
        if (!x.kind.isLeaf()) continue;
        const r = contentRange(doc, i);
        if (r[0] >= b or r[1] <= a) continue;
        if (prev != NONE) {
            const q = doc.blocks[prev];
            const near = x.kind == .cell and q.kind == .cell;
            try w.put(if (near and q.parent == x.parent) "\t" else if (near or tightNeighbours(doc, prev, i)) "\n" else "\n\n");
        }
        prev = i;
        if (a <= r[0]) try marker(doc, i, &w);
        if (x.kind.hasSpans()) {
            for (doc.blockSpans(x)) |s| {
                if (s.end <= a or s.start >= b) continue;
                switch (s.kind) {
                    .text, .code, .html => try w.put(doc.source[@max(s.start, a)..@min(s.end, b)]),
                    else => {
                        var buf: [4]u8 = undefined;
                        try w.put(doc.spanText(s, &buf));
                    },
                }
            }
        } else try copyLines(doc, x, a, b, &w);
    }
    return out[0..w.n];
}

fn copyLines(doc: md.Doc, x: md.Block, a: u32, b: u32, w: *Writer) CopyError!void {
    var any = false;
    for (doc.blockLines(x)) |l| {
        if (l.end < a or l.start >= b) continue;
        if (any) try w.put("\n");
        any = true;
        if (l.start >= a) try w.put("    "[0..l.pad]);
        try w.put(doc.source[@min(@max(l.start, a), l.end)..@min(l.end, b)]);
    }
}

/// All code of a block, exactly as written.
pub fn copyCode(doc: md.Doc, block: u32, out: []u8) CopyError![]const u8 {
    var w: Writer = .{ .out = out };
    for (doc.blockLines(doc.blocks[block])) |l| {
        try w.put("    "[0..l.pad]);
        try w.put(doc.source[l.start..l.end]);
        try w.put("\n");
    }
    return out[0..w.n];
}

pub const TableFormat = enum { tsv, csv };

/// A whole table for a spreadsheet: tabs for the clipboard, commas for a
/// file. Cells that hold the separator, quotes or a line ending are quoted.
pub fn copyTable(doc: md.Doc, table: u32, how: TableFormat, out: []u8) CopyError![]const u8 {
    var w: Writer = .{ .out = out };
    const bs = doc.blocks;
    var i = table + 1;
    while (i < bs[table].end) {
        const row = bs[i];
        for (bs[i + 1 .. row.end], 0..) |cell, k| {
            if (k > 0) try w.put(if (how == .tsv) "\t" else ",");
            const from = w.n;
            for (doc.blockSpans(cell)) |s| {
                var buf: [4]u8 = undefined;
                try w.put(doc.spanText(s, &buf));
            }
            const text = out[from..w.n];
            if (std.mem.findAny(u8, text, if (how == .tsv) "\t\n" else ",\"\n") == null) continue;
            // Quoted in place, from the back.
            const more = std.mem.countScalar(u8, text, '"') + 2;
            if (more > out.len - w.n) return error.NoSpace;
            var to = w.n + more;
            var at = w.n;
            w.n = to;
            to -= 1;
            out[to] = '"';
            while (at > from) {
                at -= 1;
                to -= 1;
                out[to] = out[at];
                if (out[at] == '"') {
                    to -= 1;
                    out[to] = '"';
                }
            }
            out[from] = '"';
        }
        try w.put("\n");
        i = @max(row.end, i + 1);
    }
    return out[0..w.n];
}

fn tightNeighbours(doc: md.Doc, p: u32, q: u32) bool {
    const bs = doc.blocks;
    var a = p;
    var b = q;
    while (a != b) {
        if (a != NONE and (b == NONE or a > b)) a = bs[a].parent else b = bs[b].parent;
    }
    if (a == NONE) return false;
    const list = if (bs[a].kind == .list) a else if (bs[a].kind == .item) bs[a].parent else return false;
    return !bs[list].loose;
}

/// Bullets and numbers of the items that start in this leaf.
fn marker(doc: md.Doc, leaf: u32, w: *Writer) CopyError!void {
    const bs = doc.blocks;
    var chain: [md.MAX_DEPTH]u32 = undefined;
    var n: usize = 0;
    var child = leaf;
    var p = bs[leaf].parent;
    var first = true;
    var depth: usize = 0;
    while (p != NONE) : (p = bs[p].parent) {
        if (p + 1 != child) first = false;
        child = p;
        if (bs[p].kind != .item) continue;
        if (first) {
            chain[n] = p;
            n += 1;
        } else depth += 1;
    }
    for (0..depth) |_| try w.put("  ");
    while (n > 0) {
        n -= 1;
        const b = bs[chain[n]];
        if (bs[b.parent].ordered) {
            try w.number(b.num);
            try w.put(". ");
        } else try w.put("- ");
        if (b.task) try w.put(if (b.checked) "[x] " else "[ ] ");
    }
}

/// A selection without the code blocks it begins or ends in the middle of:
/// what is spoken of it. One that lies inside a single block stays.
pub fn outsideCode(doc: md.Doc, a: u32, b: u32) [2]u32 {
    var out = [2]u32{ a, b };
    for (doc.blocks, 0..) |x, i| {
        if (x.kind != .code) continue;
        const r = contentRange(doc, @intCast(i));
        if (a >= r[0] and b <= r[1]) return .{ a, b };
        if (a > r[0] and a < r[1]) out[0] = x.src_end;
        if (b > r[0] and b < r[1]) out[1] = x.src_start;
    }
    if (out[0] >= out[1]) return .{ a, a };
    return out;
}

/// The selection as markdown. Blocks inside it come out as they were
/// written; a paragraph that is cut gets its emphasis marks closed again.
pub fn copyMarkdown(doc: md.Doc, a: u32, b: u32, out: []u8) CopyError![]const u8 {
    var w: Writer = .{ .out = out };
    var first: ?u32 = null;
    var last: u32 = 0;
    for (doc.blocks, 0..) |x, i| {
        if (!x.kind.isLeaf()) continue;
        const r = contentRange(doc, @intCast(i));
        if (r[0] >= b or (r[1] <= a and !(x.kind == .rule and r[0] >= a))) continue;
        if (first == null) first = @intCast(i);
        last = @intCast(i);
    }
    const f = first orelse return out[0..0];
    const src = doc.source;
    const fr = contentRange(doc, f);
    const lr = contentRange(doc, last);
    const whole_first = a <= fr[0];
    const whole_last = b >= lr[1];
    if (f == last and !(whole_first and whole_last)) {
        try cutLeaf(doc, f, a, b, &w);
        return out[0..w.n];
    }
    // From the start of the line, so that bullets, quotes and # come along.
    var from: usize = doc.blocks[f].src_start;
    if (whole_first) {
        while (from > 0 and src[from - 1] != '\n') from -= 1;
    } else {
        try cutLeaf(doc, f, a, NONE, &w);
        from = doc.blocks[f].src_end;
        if (f == last) return out[0..w.n];
    }
    if (whole_last) {
        const end = @max(@max(doc.blocks[last].src_end, tableEnd(doc, last)), from);
        try w.put(src[from..end]);
    } else {
        try w.put(src[from..@max(from, lr[0] - openMarks(doc, last))]);
        try cutLeaf(doc, last, 0, b, &w);
    }
    return out[0..w.n];
}

/// Bytes of inline marks between a leaf's own mark and its first span.
fn openMarks(doc: md.Doc, leaf: u32) u32 {
    const s = contentRange(doc, leaf)[0];
    var k: u32 = 0;
    while (k < s and std.mem.findScalar(u8, "*_~`[", doc.source[s - 1 - k]) != null) k += 1;
    return k;
}

/// End of the row when the last cell of it is taken.
fn tableEnd(doc: md.Doc, leaf: u32) u32 {
    const b = doc.blocks[leaf];
    if (b.kind != .cell) return 0;
    const row = doc.blocks[b.parent];
    return if (row.end == leaf + 1) row.src_end else 0;
}

fn cutLeaf(doc: md.Doc, leaf: u32, a: u32, b: u32, w: *Writer) CopyError!void {
    const x = doc.blocks[leaf];
    if (!x.kind.hasSpans()) return copyLines(doc, x, a, b, w);
    var on: md.Style = .{};
    var link: u32 = NONE;
    for (doc.blockSpans(x)) |s| {
        if (s.end <= a or s.start >= b) continue;
        if (s.link != link or !std.meta.eql(on, s.style)) {
            try marks(on, .{}, w);
            if (link != NONE and link != s.link) try endLink(doc, link, w);
            if (s.link != NONE and link != s.link and isInline(doc, s.link)) try w.put("[");
            try marks(.{}, s.style, w);
            on = s.style;
            link = s.link;
        }
        const text = doc.source[@max(s.start, a)..@min(s.end, b)];
        switch (s.kind) {
            .code => {
                const twice = std.mem.findScalar(u8, text, '`') != null;
                try w.put(if (twice) "`` " else "`");
                try w.put(text);
                try w.put(if (twice) " ``" else "`");
            },
            .math => {
                try w.put("$");
                try w.put(text);
                try w.put("$");
            },
            .math_display => {
                try w.put("$$");
                try w.put(text);
                try w.put("$$");
            },
            .image => {
                try w.put("![");
                try w.put(text);
                try w.put("](");
                const l = doc.links[s.aux];
                try w.put(doc.source[l.dest_start..l.dest_end]);
                try w.put(")");
            },
            .footnote_ref => {
                try w.put("[^");
                try w.put(text);
                try w.put("]");
            },
            .soft_break => try w.put(if (s.aux == 1) " " else "\n"),
            .hard_break => try w.put("  \n"),
            else => try w.put(text),
        }
    }
    try marks(on, .{}, w);
    if (link != NONE) try endLink(doc, link, w);
}

fn isInline(doc: md.Doc, link: u32) bool {
    const k = doc.links[link].kind;
    return k == .inline_link or k == .reference;
}
fn endLink(doc: md.Doc, link: u32, w: *Writer) CopyError!void {
    if (!isInline(doc, link)) return;
    const l = doc.links[link];
    try w.put("](");
    try w.put(doc.source[l.dest_start..l.dest_end]);
    try w.put(")");
}
/// Marks that lead from one style to another; one side is always empty.
fn marks(from: md.Style, to: md.Style, w: *Writer) CopyError!void {
    if (from.strike) try w.put("~~");
    if (from.bold) try w.put("**");
    if (from.italic) try w.put("*");
    if (to.italic) try w.put("*");
    if (to.bold) try w.put("**");
    if (to.strike) try w.put("~~");
}

// ── Finding ──────────────────────────────────────────────────────────────

pub const Match = struct { block: u32, start: u32, end: u32 };
pub const Found = struct {
    count: usize,
    /// `out` is full and there are more.
    more: bool,
};

/// Every place where the shown text reads `needle`, upper and lower case
/// alike (Latin, Greek, Cyrillic). Works on the document, laid out or not;
/// a match may cross styles and line endings, not blocks.
pub fn find(doc: md.Doc, needle: []const u8, out: []Match) Found {
    var pat: [256]u21 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < needle.len) {
        const c = md.decode(needle[i..]);
        // Nothing contains a text longer than the longest one looked for.
        if (n == pat.len) return .{ .count = 0, .more = false };
        pat[n] = md.fold(c.cp);
        n += 1;
        i += c.len;
    }
    if (n == 0) return .{ .count = 0, .more = false };
    // Where to go on after a mismatch.
    var fail: [257]u16 = undefined;
    fail[0] = 0;
    fail[1] = 0;
    var k: usize = 0;
    for (1..n) |q| {
        while (k > 0 and pat[k] != pat[q]) k = fail[k];
        if (pat[k] == pat[q]) k += 1;
        fail[q + 1] = @intCast(k);
    }
    var f: Finder = .{ .pat = pat[0..n], .fail = &fail, .out = out };
    for (doc.blocks, 0..) |b, index| {
        if (!b.kind.isLeaf()) continue;
        f.block = @intCast(index);
        f.at = 0;
        if (b.kind.hasSpans()) {
            for (doc.blockSpans(b)) |s| {
                if (s.kind == .entity or s.kind == .soft_break or s.kind == .hard_break) {
                    if (f.feed(if (s.kind == .entity) @intCast(s.aux) else ' ', s.start, s.end)) return f.done();
                } else if (f.run(doc.source, s.start, s.end)) return f.done();
            }
        } else for (doc.blockLines(b), 0..) |l, k2| {
            if (k2 > 0) if (f.feed('\n', l.start, l.start)) return f.done();
            if (f.run(doc.source, l.start, l.end)) return f.done();
        }
    }
    return .{ .count = f.n, .more = false };
}

const Finder = struct {
    pat: []const u21,
    fail: *const [257]u16,
    out: []Match,
    n: usize = 0,
    block: u32 = 0,
    at: usize = 0,
    /// Start offsets of the last characters.
    starts: [256]u32 = undefined,
    total: u64 = 0,

    fn done(f: *Finder) Found {
        return .{ .count = f.n, .more = true };
    }
    fn run(f: *Finder, src: []const u8, start: u32, end: u32) bool {
        var i = start;
        while (i < end) {
            const c = md.decode(src[i..end]);
            if (f.feed(c.cp, i, i + c.len)) return true;
            i += c.len;
        }
        return false;
    }
    fn feed(f: *Finder, cp: u21, start: u32, end: u32) bool {
        f.starts[f.total % 256] = start;
        f.total += 1;
        const c = md.fold(cp);
        while (f.at > 0 and f.pat[f.at] != c) f.at = f.fail[f.at];
        if (f.pat[f.at] == c) f.at += 1;
        if (f.at < f.pat.len) return false;
        f.at = 0;
        if (f.n == f.out.len) return true;
        f.out[f.n] = .{ .block = f.block, .start = f.starts[(f.total - f.pat.len) % 256], .end = end };
        f.n += 1;
        return false;
    }
};

test {
    _ = @import("document_test.sig");
}

test "a code block as a picture, and with room for a note" {
    const S = struct {
        var parse: md.Buffers(.forBytes(512)) = undefined;
        var room: Buffers(.{ .items = 200, .leaves = 50, .regions = 20, .lines = 100 }) = .{};
        var nothing: u8 = 0;
        fn width(_: *anyopaque, s: []const u8, f: Font) f32 {
            return @as(f32, @floatFromInt(s.len)) * f.size * 0.5;
        }
        fn metrics(_: *anyopaque, f: Font) Metrics {
            return .{ .ascent = f.size * 0.8, .descent = f.size * 0.2 };
        }
        fn place(_: *anyopaque, d: md.Doc, b: u32, _: f32, source: bool) Figure.Place {
            if (!std.mem.eql(u8, d.language(d.blocks[b]), "pic")) return .code;
            return if (source) .{ .note = 30 } else .{ .picture = 200 };
        }
    };
    var p = md.Parser.init(S.parse.storage());
    try p.update("a\n\n```pic\nx\n```\n\nb\n\n```c\ny\n```\n", true);
    var l = Layout.init(S.room.storage());
    const m: Measure = .{ .ctx = &S.nothing, .width = S.width, .metrics = S.metrics };
    var o: Options = .{ .width = 400, .figure = .{ .ctx = &S.nothing, .place = S.place } };
    _ = try l.update(p.doc(), m, o);
    try std.testing.expectEqual(2, l.regions().len);
    try std.testing.expect(l.regions()[0].kind == .figure and l.regions()[0].h == 200 and l.regions()[1].kind == .code);
    const tall = l.height;
    const block = l.regions()[0].block;
    o.overrides = &.{.{ .block = block, .source = true }};
    l.invalidate(block);
    var d = p.doc();
    d.dirty_from = 0;
    _ = try l.update(d, m, o);
    try std.testing.expect(l.regions()[0].kind == .code and l.regions()[0].note == 30 and l.height < tall);
}

test "a fence that closes while a message grows is laid out again" {
    const S = struct {
        var parse: md.Buffers(.forBytes(512)) = undefined;
        var room: Buffers(.{ .items = 300, .leaves = 50, .regions = 20, .lines = 100 }) = .{};
        var nothing: u8 = 0;
        fn width(_: *anyopaque, s: []const u8, f: Font) f32 {
            return @as(f32, @floatFromInt(s.len)) * f.size * 0.5;
        }
        fn metrics(_: *anyopaque, f: Font) Metrics {
            return .{ .ascent = f.size * 0.8, .descent = f.size * 0.2 };
        }
        fn place(_: *anyopaque, d: md.Doc, b: u32, _: f32, _: bool) Figure.Place {
            const x = d.blocks[b];
            return if (x.open and !x.complete) .code else .{ .picture = 200 };
        }
    };
    const text = "```mermaid\ngraph LR\n  a --> b\n  c --> d\n```\n\n```mermaid\npie\n  \"x\" : 42\n```\n\n";
    const m: Measure = .{ .ctx = &S.nothing, .width = S.width, .metrics = S.metrics };
    for (1..40) |step| for (0..step) |first| {
        var p = md.Parser.init(S.parse.storage());
        var l = Layout.init(S.room.storage());
        const o: Options = .{ .width = 400, .figure = .{ .ctx = &S.nothing, .place = S.place } };
        var n = first;
        while (true) : (n = @min(text.len, n + step)) {
            try p.update(text[0..n], false);
            _ = try l.update(p.doc(), m, o);
            p.settle();
            if (n == text.len) break;
        }
        try p.update(text, true);
        _ = try l.update(p.doc(), m, o);
        errdefer std.debug.print("step {d}, first {d}\n", .{ step, first });
        try std.testing.expectEqual(2, l.regions().len);
        for (l.regions()) |r| try std.testing.expect(r.kind == .figure);
    };
}
