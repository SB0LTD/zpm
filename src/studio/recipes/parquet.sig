//! Reading Parquet files row by row, as JSON objects, from any `Source`.
//!
//! Only the footer and one page a column are in memory, so a file of any size
//! can be paged through. Nested columns (lists, structs, maps: the form chat
//! datasets have) are put together again.
//!
//! Read: every physical and logical type; plain, dictionary, run-length,
//! the three delta encodings and byte stream split; pages of version 1 and 2;
//! uncompressed, Snappy, gzip and Zstandard. Not read: LZ4, LZO and Brotli
//! compression, encrypted files, columns kept in another file, and the
//! bit-packed levels of files from before 2014. Page checksums are not
//! checked.
const std = @import("std");
const json = @import("json_pull");
const know = @import("studio_knowledge");
const codec = @import("codec.sig");
const when = @import("when.sig");
const src = @import("source.sig");
const rows = @import("rows.sig");

pub const Error = src.Error || error{
    NotParquet,
    Damaged,
    /// LZ4, LZO, Brotli.
    UnsupportedCompression,
    UnsupportedEncoding,
    Encrypted,
    TooManyColumns,
    TooManyGroups,
    /// The caller's memory is too small; `needed` says how much it takes.
    MemoryTooSmall,
    RowTooLarge,
};

pub const max_nodes = 768;
pub const max_leaves = 384;
pub const max_groups = 8192;
const max_depth = 16;

const Physical = enum(u8) { boolean, int32, int64, int96, float, double, bytes, fixed, _ };
const Logical = enum(u8) { none, string, map, list, enum_, decimal, date, time, stamp, unsigned, json, uuid, float16, other };
const Repeat = enum(u8) { required, optional, repeated, _ };

const Node = struct {
    name: []const u8 = "",
    repeat: Repeat = .required,
    physical: ?Physical = null,
    logical: Logical = .none,
    /// Bytes of a `fixed`.
    len: u32 = 0,
    scale: i32 = 0,
    /// Ticks a second, for times.
    per: i64 = 1000,
    utc: bool = true,
    children: u32 = 0,
    /// The node after this one and all below it.
    next: u32 = 0,
    def: u8 = 0,
    rep: u8 = 0,
    first_leaf: u16 = 0,
    end_leaf: u16 = 0,
};

pub const Options = struct {
    /// Pictures and other bytes that are no text: whole as a base64 data
    /// address, or only their kind and size (previews).
    blobs: enum { data, note } = .data,
};

pub const Reader = struct {
    source: src.Source,
    options: Options,
    footer: []const u8,
    /// What is left of the memory after the footer.
    pool: []u8,
    pool_used: usize = 0,
    nodes: [max_nodes]Node = undefined,
    n_nodes: usize = 0,
    leaves: [max_leaves]Leaf = undefined,
    n_leaves: usize = 0,
    groups: [max_groups]Group = undefined,
    n_groups: usize = 0,
    total: u64 = 0,
    /// Memory in bytes the last MemoryTooSmall was about.
    needed: u64 = 0,
    group: usize = 0,
    group_open: bool = false,
    /// The next row, in the file.
    at: u64 = 0,
    packed_buf: []u8 = &.{},
    head: [64 << 10]u8 = undefined,
    /// Which top-level columns to read.
    skipped: [max_leaves]bool = undefined,

    const Group = struct { meta: u32, first: u64, rows: u64 };

    /// `memory` holds the footer and the pages being read: 32 MB does for
    /// most files, ones with pictures want more.
    pub fn open(r: *Reader, source: src.Source, memory: []u8, options: Options) Error!void {
        r.source = source;
        r.options = options;
        r.pool_used = 0;
        r.n_nodes = 0;
        r.n_leaves = 0;
        r.n_groups = 0;
        r.total = 0;
        r.needed = 0;
        r.group_open = false;
        r.at = 0;
        r.packed_buf = &.{};
        r.skipped = @splat(false);
        if (source.size < 12) return error.NotParquet;
        var tail: [8]u8 = undefined;
        try source.readAll(source.size - 8, &tail);
        if (std.mem.eql(u8, tail[4..], "PARE")) return error.Encrypted;
        if (!std.mem.eql(u8, tail[4..], "PAR1")) return error.NotParquet;
        const len = std.mem.readInt(u32, tail[0..4], .little);
        if (len > source.size - 8) return error.Damaged;
        if (len > memory.len) return r.tooSmall(len);
        try source.readAll(source.size - 8 - len, memory[0..len]);
        r.footer = memory[0..len];
        r.pool = memory[len..];
        try r.readFooter();
    }

    fn tooSmall(r: *Reader, bytes: u64) Error {
        r.needed = bytes;
        return error.MemoryTooSmall;
    }

    // ── The footer ──────────────────────────────────────────────────────────

    fn readFooter(r: *Reader) Error!void {
        var t: Thrift = .{ .data = r.footer };
        var last: i16 = 0;
        while (try t.field(&last)) |f| switch (f.id) {
            2 => {
                const n = try t.list(12);
                if (n == 0) return error.Damaged;
                if (n > max_nodes) return error.TooManyColumns;
                for (r.nodes[0..n]) |*node| node.* = try readNode(&t);
                r.n_nodes = n;
            },
            3 => {
                const n = try t.int();
                if (n < 0) return error.Damaged;
                r.total = @intCast(n);
            },
            4 => {
                const n = try t.list(12);
                if (n > max_groups) return error.TooManyGroups;
                var first: u64 = 0;
                for (r.groups[0..n]) |*g| {
                    g.meta = @intCast(t.at);
                    var in: i16 = 0;
                    var count: i64 = -1;
                    while (try t.field(&in)) |x| if (x.id == 3) {
                        count = try t.int();
                    } else try t.skip(x.kind, 0);
                    if (count < 0) return error.Damaged;
                    g.first = first;
                    g.rows = @intCast(count);
                    first = std.math.add(u64, first, g.rows) catch return error.Damaged;
                }
                r.n_groups = n;
                if (r.total != first) r.total = first;
            },
            8 => return error.Encrypted,
            else => try t.skip(f.kind, 0),
        };
        if (r.n_nodes == 0) return error.Damaged;
        var at: u32 = 0;
        try r.tree(&at, 0, 0, 0);
        if (at != r.n_nodes or r.nodes[0].children == 0) return error.Damaged;
    }

    fn readNode(t: *Thrift) Error!Node {
        var n: Node = .{};
        var last: i16 = 0;
        var converted: ?i64 = null;
        while (try t.field(&last)) |f| switch (f.id) {
            1 => n.physical = @fromBackingInt(std.math.cast(u8, try t.int()) orelse return error.Damaged),
            2 => n.len = std.math.cast(u32, try t.int()) orelse return error.Damaged,
            3 => n.repeat = @fromBackingInt(std.math.cast(u8, try t.int()) orelse return error.Damaged),
            4 => n.name = try t.bytes(),
            5 => n.children = std.math.cast(u32, try t.int()) orelse return error.Damaged,
            6 => converted = try t.int(),
            7 => n.scale = std.math.cast(i32, try t.int()) orelse return error.Damaged,
            10 => try logicalType(t, &n),
            else => try t.skip(f.kind, 0),
        };
        if (n.logical == .none) if (converted) |c| {
            n.logical = switch (c) {
                0 => .string,
                1, 2 => .map,
                3 => .list,
                4 => .enum_,
                5 => .decimal,
                6 => .date,
                7, 8 => .time,
                9, 10 => .stamp,
                11...14 => .unsigned,
                19 => .json,
                else => .none,
            };
            if (c == 8 or c == 10) n.per = 1_000_000;
        };
        if (n.children > 0) n.physical = null;
        return n;
    }

    fn logicalType(t: *Thrift, n: *Node) Error!void {
        var last: i16 = 0;
        while (try t.field(&last)) |f| {
            if (f.kind != 12) {
                try t.skip(f.kind, 0);
                continue;
            }
            n.logical = switch (f.id) {
                1 => .string,
                2 => .map,
                3 => .list,
                4 => .enum_,
                5 => .decimal,
                6 => .date,
                7 => .time,
                8 => .stamp,
                10 => .none, // signed, unless told otherwise below
                12 => .json,
                14 => .uuid,
                15 => .float16,
                else => .other,
            };
            var in: i16 = 0;
            while (try t.field(&in)) |x| {
                if (f.id == 5 and x.id == 1) {
                    n.scale = std.math.cast(i32, try t.int()) orelse return error.Damaged;
                } else if ((f.id == 7 or f.id == 8) and x.id == 1) {
                    n.utc = x.kind == 1;
                } else if ((f.id == 7 or f.id == 8) and x.id == 2 and x.kind == 12) {
                    var unit: i16 = 0;
                    while (try t.field(&unit)) |u| {
                        n.per = switch (u.id) {
                            1 => 1000,
                            2 => 1_000_000,
                            else => 1_000_000_000,
                        };
                        try t.skip(u.kind, 0);
                    }
                } else if (f.id == 10 and x.id == 2) {
                    if (x.kind == 2) n.logical = .unsigned;
                } else try t.skip(x.kind, 0);
            }
        }
    }

    /// Levels, ranges and leaves of the node at `at` and below.
    fn tree(r: *Reader, at: *u32, def: u8, rep: u8, depth: u8) Error!void {
        if (at.* >= r.n_nodes or depth > max_depth) return error.Damaged;
        const n = &r.nodes[at.*];
        const me = at.*;
        at.* += 1;
        n.def = def;
        n.rep = rep;
        if (depth > 0) switch (n.repeat) {
            .required => {},
            .optional => n.def += 1,
            .repeated => {
                n.def += 1;
                n.rep += 1;
            },
            _ => return error.Damaged,
        };
        n.first_leaf = @intCast(r.n_leaves);
        if (n.children == 0 and depth > 0) {
            const p = n.physical orelse return error.Damaged;
            if (@backingInt(p) > 7) return error.Damaged;
            if (r.n_leaves == max_leaves) return error.TooManyColumns;
            r.leaves[r.n_leaves] = .{ .node = me };
            r.n_leaves += 1;
        } else for (0..n.children) |_| try r.tree(at, n.def, n.rep, depth + 1);
        n.end_leaf = @intCast(r.n_leaves);
        n.next = at.*;
    }

    // ── Columns ─────────────────────────────────────────────────────────────

    pub const Column = struct { name: []const u8, type: rows.Type, nullable: bool };

    pub fn columnCount(r: *const Reader) usize {
        return r.nodes[0].children;
    }
    fn columnNode(r: *const Reader, index: usize) u32 {
        var n: u32 = 1;
        for (0..index) |_| n = r.nodes[n].next;
        return n;
    }
    pub fn column(r: *const Reader, index: usize) Column {
        const n = &r.nodes[r.columnNode(index)];
        const kind: rows.Type = if (n.repeat == .repeated or n.logical == .list) .list else if (n.physical) |p| switch (n.logical) {
            .date, .time, .stamp => .date,
            .decimal => .float,
            .float16 => .float,
            .string, .enum_, .uuid => .text,
            .json => .object,
            else => switch (p) {
                .boolean => .boolean,
                .int32, .int64 => .integer,
                .int96 => .date,
                .float, .double => .float,
                else => .bytes,
            },
        } else if (n.logical == .map) .object else blk: {
            // {bytes, path}: how the Hub's libraries store pictures and sound.
            var c = r.columnNode(index) + 1;
            for (0..n.children) |_| {
                const x = &r.nodes[c];
                if (std.mem.eql(u8, x.name, "bytes") and x.physical == .bytes and x.logical == .none) break :blk .bytes;
                c = x.next;
            }
            break :blk .object;
        };
        return .{ .name = n.name, .type = kind, .nullable = n.repeat == .optional };
    }
    /// Leave a column out of the rows: its pages are not even read.
    pub fn skipColumn(r: *Reader, index: usize, off: bool) void {
        r.skipped[index] = off;
        r.group_open = false;
    }

    // ── Rows ────────────────────────────────────────────────────────────────

    pub fn seek(r: *Reader, row: u64) void {
        if (row < r.at) r.group_open = false;
        r.at = @min(row, r.total);
    }

    /// The next row as a JSON object in `out`; null after the last.
    pub fn next(r: *Reader, out: []u8) Error!?[]const u8 {
        if (r.at >= r.total) return null;
        if (r.group_open) {
            const g = r.groups[r.group];
            if (r.at >= g.first + g.rows) r.group_open = false;
        }
        if (!r.group_open) {
            r.group = r.groupOf(r.at);
            try r.openGroup();
        }
        const row = r.at - r.groups[r.group].first;
        var w = json.Writer.init(out);
        w.beginObject();
        var n: u32 = 1;
        for (0..r.columnCount()) |c| {
            defer n = r.nodes[n].next;
            if (r.skipped[c]) continue;
            try r.catchUp(n, row);
            w.key(r.nodes[n].name);
            // (a row that is too long is still read to its end)
            try r.value(n, &w, true);
            for (r.leaves[r.nodes[n].first_leaf..r.nodes[n].end_leaf]) |*l| l.row += 1;
        }
        w.endObject();
        r.at += 1;
        if (w.overflow) return error.RowTooLarge;
        return w.bytes();
    }

    fn groupOf(r: *const Reader, row: u64) usize {
        var lo: usize = 0;
        var hi = r.n_groups;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (r.groups[mid].first <= row) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Bring a column to `row` of the group; whole pages are jumped over
    /// where a page is known to hold whole rows.
    fn catchUp(r: *Reader, n: u32, row: u64) Error!void {
        const node = &r.nodes[n];
        const first = &r.leaves[node.first_leaf];
        if (first.row == row) return;
        if (node.end_leaf - node.first_leaf == 1 and node.rep == 0 and r.nodes[first.node].rep == 0) {
            var k = row - first.row;
            while (k > 0) {
                if (!first.fresh and first.page_left == 0) {
                    const h = try r.pageHeader(first) orelse return error.Damaged;
                    if (h.kind != .dictionary and h.values <= k) {
                        first.offset += h.len + h.packed_size;
                        first.values_left -= @min(first.values_left, h.values);
                        k -= h.values;
                        continue;
                    }
                }
                try r.drop(first);
                k -= 1;
            }
        } else for (@intCast(first.row)..@intCast(row)) |_| try r.value(n, null, true);
        for (r.leaves[node.first_leaf..node.end_leaf]) |*l| l.row = row;
    }

    /// The node, whose parents are there, at the place its leaves stand.
    fn value(r: *Reader, at: u32, w: ?*json.Writer, check: bool) Error!void {
        const n = &r.nodes[at];
        if (check) switch (n.repeat) {
            .optional => if (!try r.present(n)) {
                if (w) |x| x.null_();
                return;
            },
            .repeated => {
                if (w) |x| x.beginArray();
                try r.elements(at, w);
                if (w) |x| x.endArray();
                return;
            },
            else => {},
        };
        if (n.physical != null) return r.leafValue(&r.leaves[n.first_leaf], w);
        const inner = at + 1;
        if (n.children == 1 and r.nodes[inner].repeat == .repeated) {
            const c = &r.nodes[inner];
            if (n.logical == .list) {
                if (w) |x| x.beginArray();
                try r.elements(inner, w);
                if (w) |x| x.endArray();
                return;
            }
            if (n.logical == .map and c.children == 2) return r.mapValue(inner, w);
        }
        if (w) |x| x.beginObject();
        var c = inner;
        for (0..n.children) |_| {
            if (w) |x| x.key(r.nodes[c].name);
            try r.value(c, w, true);
            c = r.nodes[c].next;
        }
        if (w) |x| x.endObject();
    }

    /// Whether an optional or repeated node has something here; when not,
    /// its empty entry is taken from every leaf.
    fn present(r: *Reader, n: *const Node) Error!bool {
        const first = &r.leaves[n.first_leaf];
        if (!try r.ensure(first)) return error.Damaged;
        if (first.def >= n.def) return true;
        for (r.leaves[n.first_leaf..n.end_leaf]) |*l| try r.drop(l);
        return false;
    }

    fn elements(r: *Reader, at: u32, w: ?*json.Writer) Error!void {
        const n = &r.nodes[at];
        if (!try r.present(n)) return;
        // The usual three-level list has a group around each element.
        const wrapped = n.children == 1 and !std.mem.eql(u8, n.name, "array") and !std.mem.endsWith(u8, n.name, "_tuple");
        while (true) {
            if (wrapped) try r.value(at + 1, w, true) else try r.value(at, w, false);
            const first = &r.leaves[n.first_leaf];
            if (!try r.ensure(first) or first.rep != n.rep) return;
        }
    }

    fn mapValue(r: *Reader, at: u32, w: ?*json.Writer) Error!void {
        const n = &r.nodes[at];
        const key = at + 1;
        const val = r.nodes[key].next;
        const named = r.nodes[key].physical == .bytes and r.nodes[key].repeat == .required;
        if (w) |x| if (named) x.beginObject() else x.beginArray();
        if (try r.present(n)) while (true) {
            if (named) {
                const l = &r.leaves[r.nodes[key].first_leaf];
                if (!try r.ensure(l)) return error.Damaged;
                const v = try r.take(l);
                if (w) |x| {
                    if (!std.unicode.utf8ValidateSlice(v.bytes)) return error.Damaged;
                    x.key(v.bytes);
                }
                try r.value(val, w, true);
            } else {
                if (w) |x| {
                    x.beginObject();
                    x.key("key");
                }
                try r.value(key, w, true);
                if (w) |x| x.key("value");
                try r.value(val, w, true);
                if (w) |x| x.endObject();
            }
            const first = &r.leaves[n.first_leaf];
            if (!try r.ensure(first) or first.rep != n.rep) break;
        };
        if (w) |x| if (named) x.endObject() else x.endArray();
    }

    // ── Values as JSON ──────────────────────────────────────────────────────

    fn leafValue(r: *Reader, l: *Leaf, w_: ?*json.Writer) Error!void {
        if (!try r.ensure(l)) return error.Damaged;
        const v = try r.take(l);
        const w = w_ orelse return;
        const n = &r.nodes[l.node];
        var b: [420]u8 = undefined;
        switch (v) {
            .boolean => |x| w.boolean(x),
            .int => |x| switch (n.logical) {
                .date => if (when.date(&b, x)) |s| w.string(s) else w.int(x),
                .time => if (when.clock(&b, x, n.per)) |s| w.string(s) else w.int(x),
                .stamp => if (when.stamp(&b, x, n.per, if (n.utc) "Z" else "")) |s| w.string(s) else w.int(x),
                .decimal => w.raw(decimal(&b, x, n.scale)),
                .unsigned => {
                    const u: u64 = if (n.physical == .int32) @as(u32, @truncate(@as(u64, @bitCast(x)))) else @bitCast(x);
                    w.raw(std.fmt.bufPrint(&b, "{d}", .{u}) catch unreachable);
                },
                else => w.int(x),
            },
            .float => |x| w.raw(rows.float(&b, x)),
            .double => |x| w.raw(rows.float(&b, x)),
            .bytes => |x| switch (n.logical) {
                .decimal => {
                    if (x.len > 32) return error.Damaged;
                    var big: i256 = if (x.len > 0 and x[0] & 0x80 != 0) -1 else 0;
                    for (x) |c| big = (big << 8) | c;
                    w.raw(decimal(&b, big, n.scale));
                },
                .uuid => if (x.len == 16) w.string(rows.uuid(&b, x[0..16].*)) else return error.Damaged,
                .float16 => if (x.len == 2) w.raw(rows.float(&b, @as(f32, @as(f16, @bitCast(std.mem.readInt(u16, x[0..2], .little)))))) else return error.Damaged,
                .json => if (know.json_value.valid(x)) w.raw(x) else text(w, x),
                .string, .enum_ => text(w, x),
                else => if (n.physical == .int96) {
                    const nanos = std.mem.readInt(i64, x[0..8], .little);
                    const day = @as(i64, std.mem.readInt(u32, x[8..12], .little)) - 2440588;
                    const all = std.math.add(i64, std.math.mul(i64, day, 86400 * 1_000_000_000) catch return error.Damaged, nanos) catch return error.Damaged;
                    if (when.stamp(&b, all, 1_000_000_000, "Z")) |s| w.string(s) else return error.Damaged;
                } else if (std.unicode.utf8ValidateSlice(x) and std.mem.findScalar(u8, x, 0) == null) w.string(x) else r.blob(w, x),
            },
        }
    }

    fn text(w: *json.Writer, x: []const u8) void {
        if (std.unicode.utf8ValidateSlice(x)) return w.string(x);
        rows.lossy(w, x);
    }

    fn blob(r: *const Reader, w: *json.Writer, x: []const u8) void {
        const mime = rows.mimeOf(x);
        if (r.options.blobs == .note) {
            var b: [80]u8 = undefined;
            return w.string(std.fmt.bufPrint(&b, "[{s}, {d} bytes]", .{ mime, x.len }) catch unreachable);
        }
        rows.dataUrl(w, mime, x);
    }

    // ── Pages ───────────────────────────────────────────────────────────────

    fn openGroup(r: *Reader) Error!void {
        r.pool_used = 0;
        r.group_open = false;
        var t: Thrift = .{ .data = r.footer, .at = r.groups[r.group].meta };
        var last: i16 = 0;
        var seen = false;
        while (try t.field(&last)) |f| if (f.id == 1) {
            if (try t.list(12) != r.n_leaves) return error.Damaged;
            for (r.leaves[0..r.n_leaves]) |*l| try readChunk(&t, l);
            seen = true;
        } else try t.skip(f.kind, 0);
        if (!seen) return error.Damaged;

        // Look at every page's size first, so memory is laid out once and a
        // file that needs more says so before anything is unpacked.
        var most_packed: usize = 0;
        var need: u64 = 0;
        var n: u32 = 1;
        for (0..r.columnCount()) |c| {
            defer n = r.nodes[n].next;
            if (r.skipped[c]) continue;
            for (r.leaves[r.nodes[n].first_leaf..r.nodes[n].end_leaf]) |*l| {
                switch (l.codec) {
                    0, 1, 2, 6 => {},
                    else => return error.UnsupportedCompression,
                }
                var probe = l.*;
                while (try r.pageHeader(&probe)) |h| {
                    switch (h.kind) {
                        .dictionary => l.dict_size = @max(l.dict_size, h.size),
                        .data, .data2 => {
                            l.page_size = @max(l.page_size, h.size);
                            probe.values_left -= @min(probe.values_left, h.values);
                            if (h.encoding == 7) l.has_prefixes = true;
                        },
                        .other => {},
                    }
                    if (h.kind == .dictionary) l.dict_values = h.values;
                    if (l.codec != 0) most_packed = @max(most_packed, h.packed_size);
                    probe.offset += h.len + h.packed_size;
                }
                need += l.memory(r.nodes[l.node].physical.?);
            }
        }
        if (need + most_packed + 64 > r.pool.len) return r.tooSmall(need + most_packed + 64 + r.footer.len);
        r.packed_buf = r.grab(u8, most_packed);
        n = 1;
        for (0..r.columnCount()) |c| {
            defer n = r.nodes[n].next;
            if (r.skipped[c]) continue;
            for (r.leaves[r.nodes[n].first_leaf..r.nodes[n].end_leaf]) |*l| {
                if (r.nodes[l.node].physical == .bytes and l.dict_values > 0) l.dict_at = r.grab(u32, l.dict_values + 1);
                l.page_buf = r.grab(u8, l.page_size + codec.slack);
                if (l.dict_size > 0) l.dict_buf = r.grab(u8, l.dict_size + codec.slack);
                if (l.has_prefixes) l.previous = r.grab(u8, l.page_size);
            }
        }
        r.group_open = true;
    }

    fn grab(r: *Reader, comptime T: type, n: usize) []T {
        const base = @intFromPtr(r.pool.ptr);
        const from = std.mem.alignForward(usize, base + r.pool_used, @alignOf(T)) - base;
        r.pool_used = from + n * @sizeOf(T);
        const p: [*]T = @ptrCast(@alignCast(r.pool[from..r.pool_used].ptr));
        return p[0..n];
    }

    fn readChunk(t: *Thrift, l: *Leaf) Error!void {
        const node = l.node;
        l.* = .{ .node = node };
        var last: i16 = 0;
        var data: i64 = -1;
        var dict: i64 = -1;
        while (try t.field(&last)) |f| switch (f.id) {
            1 => return error.UnsupportedEncoding, // in another file
            3 => {
                var in: i16 = 0;
                while (try t.field(&in)) |x| switch (x.id) {
                    4 => l.codec = std.math.cast(u8, try t.int()) orelse return error.Damaged,
                    5 => l.values_left = std.math.cast(u64, try t.int()) orelse return error.Damaged,
                    9 => data = try t.int(),
                    11 => dict = try t.int(),
                    else => try t.skip(x.kind, 0),
                };
            },
            8, 9 => return error.Encrypted,
            else => try t.skip(f.kind, 0),
        };
        if (data < 0) return error.Damaged;
        // (some writers leave a 0 for "no dictionary")
        l.offset = @intCast(if (dict > 0 and dict < data) dict else data);
    }

    const PageKind = enum { data, data2, dictionary, other };
    const Page = struct {
        kind: PageKind = .other,
        /// Of the header itself.
        len: usize = 0,
        size: usize = 0,
        packed_size: usize = 0,
        values: usize = 0,
        encoding: u8 = 0,
        def_encoding: u8 = 3,
        rep_encoding: u8 = 3,
        def_bytes: usize = 0,
        rep_bytes: usize = 0,
        is_packed: bool = true,
    };

    /// The header at the leaf's place; null when its values are all read.
    fn pageHeader(r: *Reader, l: *const Leaf) Error!?Page {
        if (l.values_left == 0) return null;
        var room: usize = 512;
        while (true) {
            const bytes = try r.source.readSome(l.offset, r.head[0..room]);
            const p = parsePage(bytes) catch |err| {
                if (err != error.Damaged or bytes.len < room or room == r.head.len) return err;
                room = @min(r.head.len, room * 8);
                continue;
            };
            if (p.packed_size > r.source.size - l.offset or (p.values == 0 and p.packed_size == 0 and p.kind == .other)) return error.Damaged;
            return p;
        }
    }

    fn parsePage(bytes: []const u8) Error!Page {
        var t: Thrift = .{ .data = bytes };
        var p: Page = .{};
        var last: i16 = 0;
        while (try t.field(&last)) |f| switch (f.id) {
            1 => p.kind = switch (try t.int()) {
                0 => .data,
                2 => .dictionary,
                3 => .data2,
                else => .other,
            },
            2 => p.size = try size(&t),
            3 => p.packed_size = try size(&t),
            5, 7 => {
                var in: i16 = 0;
                while (try t.field(&in)) |x| switch (x.id) {
                    1 => p.values = try size(&t),
                    2 => p.encoding = std.math.cast(u8, try t.int()) orelse return error.Damaged,
                    3 => if (f.id == 5) {
                        p.def_encoding = std.math.cast(u8, try t.int()) orelse return error.Damaged;
                    } else try t.skip(x.kind, 0),
                    4 => p.rep_encoding = std.math.cast(u8, try t.int()) orelse return error.Damaged,
                    else => try t.skip(x.kind, 0),
                };
            },
            8 => {
                var in: i16 = 0;
                while (try t.field(&in)) |x| switch (x.id) {
                    1 => p.values = try size(&t),
                    4 => p.encoding = std.math.cast(u8, try t.int()) orelse return error.Damaged,
                    5 => p.def_bytes = try size(&t),
                    6 => p.rep_bytes = try size(&t),
                    7 => p.is_packed = x.kind == 1,
                    else => try t.skip(x.kind, 0),
                };
            },
            else => try t.skip(f.kind, 0),
        };
        p.len = t.at;
        return p;
    }
    fn size(t: *Thrift) Error!usize {
        const n = try t.int();
        return if (n < 0 or n > std.math.maxInt(i32)) error.Damaged else @intCast(n);
    }

    fn unpack(r: *Reader, l: *const Leaf, at: u64, packed_size: usize, room: []u8, bytes: usize, is_packed: bool) Error!void {
        if (l.codec == 0 or !is_packed) {
            if (packed_size != bytes) return error.Damaged;
            return r.source.readAll(at, room[0..bytes]);
        }
        const in = r.packed_buf[0..packed_size];
        try r.source.readAll(at, in);
        (switch (l.codec) {
            1 => codec.snappy(in, room[0..bytes]),
            2 => codec.gzip(in, room, bytes),
            else => codec.zstd(in, room, bytes),
        }) catch return error.Damaged;
    }

    /// Unpack the next data page, and a dictionary before it.
    fn loadPage(r: *Reader, l: *Leaf) Error!bool {
        const n = &r.nodes[l.node];
        while (true) {
            const h = try r.pageHeader(l) orelse return false;
            const at = l.offset + h.len;
            l.offset = at + h.packed_size;
            switch (h.kind) {
                .other => {},
                .dictionary => {
                    if (h.encoding != 0 and h.encoding != 2) return error.UnsupportedEncoding;
                    try r.unpack(l, at, h.packed_size, l.dict_buf, h.size, true);
                    l.dict = l.dict_buf[0..h.size];
                    l.dict_n = h.values;
                    if (n.physical == .bytes) {
                        var pos: usize = 0;
                        for (0..h.values) |k| {
                            l.dict_at[k] = @intCast(pos);
                            if (l.dict.len - pos < 4) return error.Damaged;
                            const len = std.mem.readInt(u32, l.dict[pos..][0..4], .little);
                            if (len > l.dict.len - pos - 4) return error.Damaged;
                            pos += 4 + len;
                        }
                        l.dict_at[h.values] = @intCast(pos);
                    }
                },
                .data, .data2 => {
                    if (h.values == 0) continue;
                    if (h.values > l.values_left) return error.Damaged;
                    l.values_left -= h.values;
                    l.page_left = h.values;
                    var body = l.page_buf[0..h.size];
                    if (h.kind == .data2) {
                        const levels = h.rep_bytes + h.def_bytes;
                        if (levels > h.size or levels > h.packed_size) return error.Damaged;
                        try r.source.readAll(at, body[0..levels]);
                        // (a page of nulls alone has nothing to unpack)
                        if (h.size > levels) try r.unpack(l, at + levels, h.packed_size - levels, l.page_buf[levels..], h.size - levels, h.is_packed);
                        l.reps = .{ .data = body[0..h.rep_bytes], .width = bits(n.rep) };
                        l.defs = .{ .data = body[h.rep_bytes..levels], .width = bits(n.def) };
                        body = body[levels..];
                    } else {
                        try r.unpack(l, at, h.packed_size, l.page_buf, h.size, true);
                        for ([_]u8{ n.rep, n.def }, [_]u8{ h.rep_encoding, h.def_encoding }, [_]*Hybrid{ &l.reps, &l.defs }) |max, encoding, out| {
                            if (max == 0) continue;
                            if (encoding != 3) return error.UnsupportedEncoding;
                            if (body.len < 4) return error.Damaged;
                            const len = std.mem.readInt(u32, body[0..4], .little);
                            if (len > body.len - 4) return error.Damaged;
                            out.* = .{ .data = body[4..][0..len], .width = bits(max) };
                            body = body[4 + len ..];
                        }
                    }
                    try l.start(n, h.encoding, body);
                    return true;
                },
            }
        }
    }

    /// Read the levels of the leaf's next entry; false after the last.
    fn ensure(r: *Reader, l: *Leaf) Error!bool {
        if (l.fresh) return true;
        if (l.page_left == 0 and !try r.loadPage(l)) return false;
        const n = &r.nodes[l.node];
        l.rep = if (n.rep == 0) 0 else @truncate(try l.reps.next());
        l.def = if (n.def == 0) 0 else @truncate(try l.defs.next());
        if (l.rep > n.rep or l.def > n.def) return error.Damaged;
        l.page_left -= 1;
        l.fresh = true;
        return true;
    }

    fn take(r: *Reader, l: *Leaf) Error!Value {
        const n = &r.nodes[l.node];
        if (!l.fresh or l.def != n.def) return error.Damaged;
        l.fresh = false;
        return l.read(n);
    }
    /// Take an entry without looking at it.
    fn drop(r: *Reader, l: *Leaf) Error!void {
        if (!try r.ensure(l)) return error.Damaged;
        l.fresh = false;
        if (l.def == r.nodes[l.node].def) _ = try l.read(&r.nodes[l.node]);
    }
};

fn bits(max: u8) u6 {
    return @intCast(8 - @clz(max));
}

/// A number with `scale` digits behind the point.
fn decimal(out: []u8, v: anytype, scale: i32) []const u8 {
    var digits: [100]u8 = undefined;
    const mag = @abs(v);
    const d = std.fmt.bufPrint(&digits, "{d}", .{mag}) catch unreachable;
    var w: std.Io.Writer = .fixed(out);
    if (v < 0) w.writeByte('-') catch unreachable;
    const s: usize = @intCast(std.math.clamp(scale, 0, 100));
    if (s == 0) {
        w.writeAll(d) catch unreachable;
    } else if (d.len > s) {
        w.print("{s}.{s}", .{ d[0 .. d.len - s], d[d.len - s ..] }) catch unreachable;
    } else {
        w.writeAll("0.") catch unreachable;
        w.splatByteAll('0', s - d.len) catch unreachable;
        w.writeAll(d) catch unreachable;
    }
    return w.buffered();
}

const Value = union(enum) { boolean: bool, int: i64, float: f32, double: f64, bytes: []const u8 };

/// One physical column.
const Leaf = struct {
    node: u32,
    codec: u8 = 0,
    offset: u64 = 0,
    values_left: u64 = 0,
    // Memory, from sizes seen in the page headers.
    page_size: usize = 0,
    dict_size: usize = 0,
    dict_values: usize = 0,
    has_prefixes: bool = false,
    page_buf: []u8 = &.{},
    dict_buf: []u8 = &.{},
    dict_at: []u32 = &.{},
    previous: []u8 = &.{},
    // The page.
    page_left: usize = 0,
    reps: Hybrid = .{},
    defs: Hybrid = .{},
    dict: []const u8 = "",
    dict_n: usize = 0,
    encoding: Encoding = .plain,
    data: []const u8 = "",
    pos: usize = 0,
    bit: usize = 0,
    keys: Hybrid = .{},
    ints: Delta = .{},
    more: Delta = .{},
    previous_len: usize = 0,
    split_buf: [64]u8 = undefined,
    // The entry.
    fresh: bool = false,
    rep: u8 = 0,
    def: u8 = 0,
    /// Rows of the group taken.
    row: u64 = 0,

    const Encoding = enum { plain, dictionary, run_length, delta, delta_length, delta_bytes, split };

    fn memory(l: *const Leaf, p: Physical) u64 {
        var n: u64 = l.page_size + codec.slack;
        if (l.dict_size > 0) n += l.dict_size + codec.slack;
        if (p == .bytes) n += 4 * (@as(u64, l.dict_values) + 2);
        if (l.has_prefixes) n += l.page_size;
        return n;
    }

    fn start(l: *Leaf, n: *const Node, encoding: u8, body: []const u8) Error!void {
        l.data = body;
        l.pos = 0;
        l.bit = 0;
        l.previous_len = 0;
        const p = n.physical.?;
        l.encoding = switch (encoding) {
            0 => .plain,
            2, 8 => .dictionary,
            3 => .run_length,
            5 => .delta,
            6 => .delta_length,
            7 => .delta_bytes,
            9 => .split,
            else => return error.UnsupportedEncoding,
        };
        switch (l.encoding) {
            .plain => {},
            .dictionary => {
                // (no byte at all when every value is null)
                if (body.len > 0 and body[0] > 32) return error.Damaged;
                l.keys = if (body.len > 0) .{ .data = body[1..], .width = @intCast(body[0]) } else .{};
            },
            .run_length => {
                if (p != .boolean) return error.UnsupportedEncoding;
                if (body.len < 4) return error.Damaged;
                const len = std.mem.readInt(u32, body[0..4], .little);
                if (len > body.len - 4) return error.Damaged;
                l.keys = .{ .data = body[4..][0..len], .width = 1 };
            },
            .delta => {
                if (p != .int32 and p != .int64) return error.UnsupportedEncoding;
                l.ints = try Delta.init(body);
            },
            .delta_length, .delta_bytes => {
                if (p != .bytes and p != .fixed) return error.UnsupportedEncoding;
                l.ints = try Delta.init(body);
                var end = l.ints;
                l.pos = try end.finish();
                if (l.encoding == .delta_bytes) {
                    l.more = try Delta.init(body[l.pos..]);
                    end = l.more;
                    l.pos += try end.finish();
                }
            },
            .split => switch (p) {
                .int32, .int64, .float, .double, .fixed => {},
                else => return error.UnsupportedEncoding,
            },
        }
    }

    fn read(l: *Leaf, n: *const Node) Error!Value {
        const p = n.physical.?;
        const width: usize = switch (p) {
            .int32, .float => 4,
            .int64, .double => 8,
            .int96 => 12,
            .fixed => n.len,
            else => 0,
        };
        switch (l.encoding) {
            .plain => switch (p) {
                .boolean => {
                    if (l.bit / 8 >= l.data.len) return error.Damaged;
                    const on = (l.data[l.bit / 8] >> @intCast(l.bit % 8)) & 1 == 1;
                    l.bit += 1;
                    return .{ .boolean = on };
                },
                .bytes => {
                    if (l.data.len - l.pos < 4) return error.Damaged;
                    const len = std.mem.readInt(u32, l.data[l.pos..][0..4], .little);
                    if (len > l.data.len - l.pos - 4) return error.Damaged;
                    defer l.pos += 4 + len;
                    return .{ .bytes = l.data[l.pos + 4 ..][0..len] };
                },
                else => {
                    if (l.data.len - l.pos < width) return error.Damaged;
                    defer l.pos += width;
                    return number(p, l.data[l.pos..][0..width]);
                },
            },
            .dictionary => {
                const k = try l.keys.next();
                if (k >= l.dict_n) return error.Damaged;
                if (p == .bytes) return .{ .bytes = l.dict[l.dict_at[k] + 4 .. l.dict_at[k + 1]] };
                if (p == .boolean or (@as(u64, k) + 1) * width > l.dict.len) return error.Damaged;
                return number(p, l.dict[k * width ..][0..width]);
            },
            .run_length => return .{ .boolean = try l.keys.next() != 0 },
            .delta => {
                const v = try l.ints.next();
                return .{ .int = if (p == .int32) @as(i32, @truncate(v)) else v };
            },
            .delta_length => {
                const len = std.math.cast(usize, try l.ints.next()) orelse return error.Damaged;
                if (len > l.data.len - l.pos) return error.Damaged;
                defer l.pos += len;
                return .{ .bytes = l.data[l.pos..][0..len] };
            },
            .delta_bytes => {
                const keep = std.math.cast(usize, try l.ints.next()) orelse return error.Damaged;
                const len = std.math.cast(usize, try l.more.next()) orelse return error.Damaged;
                if (keep > l.previous_len or len > l.data.len - l.pos or len > l.previous.len - keep) return error.Damaged;
                @memcpy(l.previous[keep..][0..len], l.data[l.pos..][0..len]);
                l.pos += len;
                l.previous_len = keep + len;
                return .{ .bytes = l.previous[0..l.previous_len] };
            },
            .split => {
                if (width == 0 or width > 64) return error.UnsupportedEncoding;
                const count = l.data.len / width;
                if (l.pos >= count) return error.Damaged;
                for (l.split_buf[0..width], 0..) |*b, k| b.* = l.data[k * count + l.pos];
                l.pos += 1;
                return number(p, l.split_buf[0..width]);
            },
        }
    }

    fn number(p: Physical, b: []const u8) Value {
        return switch (p) {
            .int32 => .{ .int = std.mem.readInt(i32, b[0..4], .little) },
            .int64 => .{ .int = std.mem.readInt(i64, b[0..8], .little) },
            .float => .{ .float = @bitCast(std.mem.readInt(u32, b[0..4], .little)) },
            .double => .{ .double = @bitCast(std.mem.readInt(u64, b[0..8], .little)) },
            else => .{ .bytes = b },
        };
    }
};

/// Runs of one value and groups of packed ones, mixed.
const Hybrid = struct {
    data: []const u8 = "",
    width: u6 = 0,
    pos: usize = 0,
    run: usize = 0,
    value: u32 = 0,
    /// Bits left in, and place of, a packed group.
    packed_left: usize = 0,
    bit: usize = 0,

    fn next(h: *Hybrid) Error!u32 {
        while (true) {
            if (h.run > 0) {
                h.run -= 1;
                return h.value;
            }
            if (h.packed_left > 0) {
                h.packed_left -= 1;
                defer h.bit += h.width;
                return bitsAt(h.data, h.bit, h.width);
            }
            if (h.width == 0 and h.data.len == 0) return 0;
            var at = h.pos;
            const head = try varint(h.data, &at);
            if (head & 1 == 1) {
                const bytes = std.math.mul(usize, @intCast(head >> 1), h.width) catch return error.Damaged;
                // (the last group may be cut short)
                const have = @min(bytes, h.data.len - at);
                h.bit = at * 8;
                h.packed_left = if (h.width == 0) @intCast((head >> 1) * 8) else have * 8 / h.width;
                h.pos = at + have;
                if (h.packed_left == 0) return error.Damaged;
            } else {
                const n = (@as(usize, h.width) + 7) / 8;
                if (head >> 1 == 0 or h.data.len - at < n) return error.Damaged;
                h.value = 0;
                for (0..n) |k| h.value |= @as(u32, h.data[at + k]) << @intCast(8 * k);
                h.run = @intCast(head >> 1);
                h.pos = at + n;
            }
        }
    }
};

fn bitsAt(data: []const u8, bit: usize, width: u6) u32 {
    var v: u64 = 0;
    const first = bit / 8;
    for (0..5) |k| {
        if (first + k < data.len) v |= @as(u64, data[first + k]) << @intCast(8 * k);
    }
    return @truncate((v >> @intCast(bit % 8)) & ((@as(u64, 1) << width) - 1));
}

fn varint(data: []const u8, at: *usize) Error!u64 {
    var v: u64 = 0;
    var shift: u7 = 0;
    while (shift < 64) : (shift += 7) {
        if (at.* >= data.len) return error.Damaged;
        const b = data[at.*];
        at.* += 1;
        v |= @as(u64, b & 0x7F) << @intCast(shift);
        if (b & 0x80 == 0) return v;
    }
    return error.Damaged;
}
fn zigzag(v: u64) i64 {
    return @as(i64, @bitCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
}

/// DELTA_BINARY_PACKED.
const Delta = struct {
    data: []const u8 = "",
    pos: usize = 0,
    block: usize = 0,
    minis: usize = 0,
    left: u64 = 0,
    value: i64 = 0,
    first: bool = true,
    least: i64 = 0,
    widths: usize = 0,
    mini: usize = 0,
    in_mini: usize = 0,
    per_mini: usize = 0,

    fn init(data: []const u8) Error!Delta {
        var d: Delta = .{ .data = data };
        const block = try varint(data, &d.pos);
        const minis = try varint(data, &d.pos);
        d.left = try varint(data, &d.pos);
        d.value = zigzag(try varint(data, &d.pos));
        if (block == 0 or block > 1 << 20 or block % 128 != 0 or minis == 0 or minis > 512 or block % minis != 0 or (block / minis) % 32 != 0) return error.Damaged;
        d.block = @intCast(block);
        d.minis = @intCast(minis);
        d.per_mini = d.block / d.minis;
        d.mini = d.minis;
        return d;
    }

    fn next(d: *Delta) Error!i64 {
        if (d.left == 0) return error.Damaged;
        d.left -= 1;
        if (d.first) {
            d.first = false;
            return d.value;
        }
        if (d.mini == d.minis or d.in_mini == d.per_mini) try d.turn();
        const width = d.data[d.widths + d.mini];
        const bit = d.in_mini * width;
        var raw: u64 = 0;
        var got: usize = 0;
        // (a mini block at the end may be cut short)
        while (got < width) {
            const at = d.pos + (bit + got) / 8;
            const off: u3 = @intCast((bit + got) % 8);
            const n = @min(8 - @as(usize, off), width - got);
            const b: u64 = if (at < d.data.len) d.data[at] >> off else return error.Damaged;
            raw |= (b & ((@as(u64, 1) << @intCast(n)) - 1)) << @intCast(got);
            got += n;
        }
        d.in_mini += 1;
        d.value = d.value +% d.least +% @as(i64, @bitCast(raw));
        return d.value;
    }

    fn turn(d: *Delta) Error!void {
        if (d.mini < d.minis) {
            d.pos += d.per_mini / 8 * d.data[d.widths + d.mini];
            d.mini += 1;
        }
        d.in_mini = 0;
        if (d.mini == d.minis) {
            if (d.pos > d.data.len) return error.Damaged;
            d.least = zigzag(try varint(d.data, &d.pos));
            if (d.data.len - d.pos < d.minis) return error.Damaged;
            d.widths = d.pos;
            d.pos += d.minis;
            d.mini = 0;
        }
        if (d.data[d.widths + d.mini] > 64) return error.Damaged;
    }

    /// Read to the end; where the data behind it starts.
    fn finish(d: *Delta) Error!usize {
        while (d.left > 0) _ = try d.next();
        if (d.mini < d.minis) {
            d.pos += d.per_mini / 8 * d.data[d.widths + d.mini];
        }
        return if (d.pos > d.data.len) error.Damaged else d.pos;
    }
};

/// The compact protocol of Thrift, as far as a footer needs it.
const Thrift = struct {
    data: []const u8,
    at: usize = 0,

    const Field = struct { id: i16, kind: u8 };

    fn byte(t: *Thrift) Error!u8 {
        if (t.at >= t.data.len) return error.Damaged;
        defer t.at += 1;
        return t.data[t.at];
    }
    fn int(t: *Thrift) Error!i64 {
        return zigzag(try varint(t.data, &t.at));
    }
    fn bytes(t: *Thrift) Error![]const u8 {
        const n = try varint(t.data, &t.at);
        if (n > t.data.len - t.at) return error.Damaged;
        defer t.at += @intCast(n);
        return t.data[t.at..][0..@intCast(n)];
    }
    /// Null at the end of a struct. Kind 1 and 2 are true and false.
    fn field(t: *Thrift, last: *i16) Error!?Field {
        const b = try t.byte();
        if (b == 0) return null;
        const id = if (b >> 4 != 0) std.math.add(i16, last.*, b >> 4) catch return error.Damaged else std.math.cast(i16, try t.int()) orelse return error.Damaged;
        last.* = id;
        return .{ .id = id, .kind = b & 15 };
    }
    fn list(t: *Thrift, kind: u8) Error!usize {
        const b = try t.byte();
        const n = if (b >> 4 == 15) try varint(t.data, &t.at) else b >> 4;
        if (b & 15 != kind and n > 0) return error.Damaged;
        if (n > t.data.len - t.at) return error.Damaged;
        return @intCast(n);
    }
    fn skip(t: *Thrift, kind: u8, depth: u8) Error!void {
        if (depth > 16) return error.Damaged;
        switch (kind) {
            1, 2 => {},
            3 => _ = try t.byte(),
            4, 5, 6 => _ = try varint(t.data, &t.at),
            7 => {
                if (t.data.len - t.at < 8) return error.Damaged;
                t.at += 8;
            },
            8 => _ = try t.bytes(),
            9, 10 => {
                const b = try t.byte();
                const n = if (b >> 4 == 15) try varint(t.data, &t.at) else b >> 4;
                if (n > t.data.len - t.at) return error.Damaged;
                for (0..@intCast(n)) |_| if (b & 15 <= 2) {
                    _ = try t.byte();
                } else try t.skip(b & 15, depth + 1);
            },
            11 => {
                const n = try varint(t.data, &t.at);
                if (n == 0) return;
                if (n > t.data.len - t.at) return error.Damaged;
                const kinds = try t.byte();
                for (0..@intCast(n)) |_| for ([_]u8{ kinds >> 4, kinds & 15 }) |k| if (k <= 2) {
                    _ = try t.byte();
                } else try t.skip(k, depth + 1);
            },
            12 => {
                var last: i16 = 0;
                while (try t.field(&last)) |f| try t.skip(f.kind, depth + 1);
            },
            else => return error.Damaged,
        }
    }
};
