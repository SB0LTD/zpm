//! One table file, opened: JSON Lines, JSON (a list of rows, rows under a
//! name, or columns), CSV and its relatives, plain text, Parquet. Rows come
//! as JSON objects, from any place in the file, and the file is never in
//! memory as a whole: places passed are remembered so that going to a page
//! is quick.
const std = @import("std");
const json = @import("json_pull");
const parquet = @import("parquet.sig");
const src = @import("source.sig");
const rows = @import("rows.sig");

pub const Format = enum {
    jsonl,
    json,
    csv,
    text,
    parquet,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .jsonl => "JSON Lines",
            .json => "JSON",
            .csv => "CSV",
            .text => "Text",
            .parquet => "Parquet",
        };
    }
};

pub const Error = parquet.Error || error{
    UnknownFormat,
    /// Not UTF-8 (UTF-16 files are such).
    NotUtf8,
    NotJson,
    /// One row is wrong; `problem` says what. The next call goes on after it.
    BadRow,
    NoColumns,
    NamesFull,
};

/// One sentence for the user.
pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownFormat => "This kind of file cannot be used as a table. Use CSV, JSON, JSONL or Parquet.",
        error.NotUtf8 => "The text is not in UTF-8. Save it as UTF-8 and try again.",
        error.NotJson => "The file is not valid JSON.",
        error.BadRow => "A row could not be read.",
        error.NoColumns => "The file has no columns.",
        error.NamesFull, error.TooManyColumns => "The file has too many columns.",
        error.NotParquet, error.Damaged, error.Truncated => "The file is damaged or incomplete.",
        error.UnsupportedCompression => "The Parquet file uses a compression that is not supported (LZ4, LZO or Brotli). Save it with Snappy, gzip or Zstandard.",
        error.UnsupportedEncoding => "The Parquet file stores its values in a way that is not supported.",
        error.Encrypted => "The file is encrypted.",
        error.TooManyGroups => "The Parquet file has too many parts.",
        error.MemoryTooSmall => "The Parquet file has pages that are too large to read here.",
        error.RowTooLarge => "A row is too large.",
        error.ReadFailed => "The file could not be read.",
        error.Cancelled => "Stopped.",
        else => "The file could not be opened.",
    };
}

pub const Options = struct {
    /// Null: by the name, checked against the content.
    format: ?Format = null,
    /// CSV: null finds it out.
    delimiter: ?u8 = null,
    header: bool = true,
    /// JSON kept by columns: {"a":[1,2],"b":[3,4]}. Null finds it out.
    by_columns: ?bool = null,
    /// Plain text: what makes a row.
    text: enum { lines, paragraphs, whole } = .lines,
    blobs: @FieldType(parquet.Options, "blobs") = .data,
};

pub const Memory = struct {
    /// Read ahead; 64 KB or more, more for JSON by columns.
    window: []u8,
    /// One CSV cell, or one row while it is checked: the longest there may be.
    cell: []u8,
    /// Places in the file.
    index: []u64,
    /// Column names.
    names: []u8,
    /// Parquet footer and pages. May be empty if that is not needed.
    pages: []u8,
};

pub fn Storage(comptime window: usize, comptime cell: usize, comptime pages: usize) type {
    return struct {
        window: [window]u8,
        cell: [cell]u8,
        index: [4096]u64,
        names: [32 << 10]u8,
        pages: [pages]u8,

        pub fn memory(s: *@This()) Memory {
            return .{ .window = &s.window, .cell = &s.cell, .index = &s.index, .names = &s.names, .pages = &s.pages };
        }
    };
}

pub const max_columns = 384;
pub const Column = struct {
    name: []const u8,
    type: rows.Type = .empty,
    nullable: bool = false,
};

const sample_rows = 1000;

pub fn formatOf(name: []const u8) ?Format {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
    const ext = name[dot + 1 ..];
    const map = .{ .{ "jsonl", Format.jsonl }, .{ "ndjson", Format.jsonl }, .{ "json", Format.json }, .{ "csv", Format.csv }, .{ "tsv", Format.csv }, .{ "tab", Format.csv }, .{ "txt", Format.text }, .{ "text", Format.text }, .{ "md", Format.text }, .{ "parquet", Format.parquet } };
    inline for (map) |m| if (std.ascii.eqlIgnoreCase(ext, m[0])) return m[1];
    return null;
}

/// Reads bytes in order through a buffer.
const Window = struct {
    source: src.Source,
    buf: []u8,
    base: u64 = 0,
    len: usize = 0,
    pos: u64 = 0,
    /// Where a column of a JSON file starts.
    first: u64 = 0,

    fn peek(w: *Window) src.Error!?u8 {
        const at = w.pos -% w.base;
        if (at < w.len) return w.buf[@intCast(at)];
        if (w.pos >= w.source.size) return null;
        w.base = w.pos;
        w.len = 0;
        w.len = (try w.source.readSome(w.pos, w.buf)).len;
        return w.buf[0];
    }
    fn next(w: *Window) src.Error!?u8 {
        const c = try w.peek() orelse return null;
        w.pos += 1;
        return c;
    }
    fn space(w: *Window) src.Error!void {
        while (try w.peek()) |c| {
            if (c != ' ' and c != '\t' and c != '\n' and c != '\r') return;
            w.pos += 1;
        }
    }
    /// What is buffered from here on; empty at the end.
    fn ahead(w: *Window) src.Error![]const u8 {
        if (try w.peek() == null) return "";
        return w.buf[@intCast(w.pos - w.base)..w.len];
    }
};

/// Bytes into a buffer; what does not fit is counted, not kept.
const Keep = struct {
    out: ?[]u8,
    len: usize = 0,

    fn put(k: *Keep, s: []const u8) void {
        if (k.out) |o| {
            if (k.len <= o.len and s.len <= o.len - k.len) @memcpy(o[k.len..][0..s.len], s);
        }
        k.len += s.len;
    }
    fn full(k: *const Keep) bool {
        return if (k.out) |o| k.len > o.len else false;
    }
    fn bytes(k: *const Keep) []const u8 {
        return k.out.?[0..k.len];
    }
};

pub const Dataset = struct {
    source: src.Source,
    options: Options,
    mem: Memory,
    format: Format,
    delimiter: u8 = ',',
    win: Window,
    /// The first row's place; of a JSON list, behind its "[".
    start: u64 = 0,
    /// The row `next` gives.
    at: u64 = 0,
    /// Known once the end was seen (always for Parquet).
    total: ?u64 = null,
    stride: u64 = 1,
    n_index: usize = 0,
    names_len: usize = 0,
    cols: [max_columns]Column = undefined,
    n_cols: usize = 0,
    /// The columns come from the first rows only: a later row may have more.
    sampled: bool = false,
    json_shape: enum { list, columns, single } = .list,
    parts: [64]Window = undefined,
    pq: parquet.Reader = undefined,
    problem_buf: [200]u8 = undefined,
    problem_len: usize = 0,

    pub fn open(d: *Dataset, source: src.Source, name: []const u8, options: Options, mem: Memory) Error!void {
        d.source = source;
        d.options = options;
        d.mem = mem;
        d.win = .{ .source = source, .buf = mem.window };
        d.start = 0;
        d.at = 0;
        d.total = null;
        d.stride = 1;
        d.n_index = 0;
        d.names_len = 0;
        d.n_cols = 0;
        d.sampled = false;
        d.json_shape = .list;
        d.problem_len = 0;
        const head = try d.win.ahead();
        const is_parquet = std.mem.startsWith(u8, head, "PAR1") or std.mem.startsWith(u8, head, "PARE");
        d.format = if (is_parquet) .parquet else options.format orelse formatOf(name) orelse return error.UnknownFormat;
        if (d.format == .parquet) {
            try d.pq.open(source, mem.pages, .{ .blobs = options.blobs });
            d.total = d.pq.total;
            if (d.pq.columnCount() > max_columns) return error.TooManyColumns;
            for (0..d.pq.columnCount()) |i| {
                const c = d.pq.column(i);
                if (!std.unicode.utf8ValidateSlice(c.name)) return error.Damaged;
                try d.addColumn(c.name, c.type, c.nullable);
            }
            return;
        }
        if (std.mem.startsWith(u8, head, "\xFF\xFE") or std.mem.startsWith(u8, head, "\xFE\xFF")) return error.NotUtf8;
        if (std.mem.startsWith(u8, head, "\xEF\xBB\xBF")) d.win.pos = 3;
        d.start = d.win.pos;
        switch (d.format) {
            .csv => try d.openCsv(std.ascii.endsWithIgnoreCase(name, ".tsv") or std.ascii.endsWithIgnoreCase(name, ".tab")),
            .json => try d.openJson(),
            .text => try d.addColumn("text", .text, false),
            else => {},
        }
        if (d.n_cols == 0) try d.sampleColumns();
        d.rewind();
    }

    pub fn columns(d: *const Dataset) []const Column {
        return d.cols[0..d.n_cols];
    }
    /// What was wrong with the last BadRow.
    pub fn problem(d: *const Dataset) []const u8 {
        return d.problem_buf[0..d.problem_len];
    }
    fn bad(d: *Dataset, comptime fmt: []const u8, args: anytype) Error {
        const s = std.fmt.bufPrint(&d.problem_buf, "Row {d}: " ++ fmt, .{d.at} ++ args) catch d.problem_buf[0..];
        d.problem_len = s.len;
        return error.BadRow;
    }

    fn addColumn(d: *Dataset, name: []const u8, kind: rows.Type, nullable: bool) Error!void {
        if (d.n_cols == max_columns) return error.TooManyColumns;
        if (name.len > d.mem.names.len - d.names_len) return error.NamesFull;
        const kept = d.mem.names[d.names_len..][0..name.len];
        @memcpy(kept, name);
        d.names_len += name.len;
        d.cols[d.n_cols] = .{ .name = kept, .type = kind, .nullable = nullable };
        d.n_cols += 1;
    }

    fn rewind(d: *Dataset) void {
        d.win.pos = d.start;
        d.at = 0;
        if (d.json_shape == .columns) for (d.parts[0..d.n_cols]) |*p| {
            p.pos = p.first;
        };
    }

    // ── Moving ──────────────────────────────────────────────────────────────

    /// The next row; null after the last. After BadRow and RowTooLarge the
    /// next call goes on behind that row.
    pub fn next(d: *Dataset, out: []u8) Error!?[]const u8 {
        if (d.format == .parquet) {
            d.pq.seek(d.at);
            const row = d.pq.next(out) catch |err| {
                if (err == error.RowTooLarge) d.at += 1;
                return err;
            };
            if (row != null) d.at += 1;
            return row;
        }
        return d.step(out);
    }

    /// Go to a row, counted from 0. Past the end: `next` gives null.
    pub fn seek(d: *Dataset, row: u64) Error!void {
        if (d.format == .parquet) {
            d.at = @min(row, d.pq.total);
            return;
        }
        if (d.total) |t| if (row >= t) {
            d.win.pos = d.source.size;
            d.at = t;
            return;
        };
        if (row < d.at or (d.n_index > 0 and (d.n_index - 1) * d.stride > d.at)) {
            if (d.n_index > 0) {
                const k = @min(row / d.stride, d.n_index - 1);
                if (row < d.at or k * d.stride > d.at) {
                    d.at = k * d.stride;
                    d.win.pos = d.mem.index[@intCast(k)];
                }
            } else d.rewind();
        }
        while (d.at < row) if ((d.step(null) catch |err| switch (err) {
            error.BadRow, error.RowTooLarge => continue,
            else => return err,
        }) == null) return;
    }

    /// Count all rows by going through the file once. `stop` is asked now
    /// and then. The place is lost.
    pub fn count(d: *Dataset, stop: ?*const @import("studio_services").net_socket.Cancel) Error!u64 {
        while (d.total == null) {
            if (d.at % 256 == 0) if (stop) |s| if (s.requested()) return error.Cancelled;
            _ = d.step(null) catch |err| switch (err) {
                error.BadRow, error.RowTooLarge => {},
                else => return err,
            };
        }
        return d.total.?;
    }

    fn step(d: *Dataset, out: ?[]u8) Error!?[]const u8 {
        // Blank stretches between rows belong to no row.
        switch (d.format) {
            .jsonl => try d.win.space(),
            .csv => while (try d.win.peek()) |c| {
                if (c != '\n' and c != '\r') break;
                d.win.pos += 1;
            },
            .json => if (d.json_shape == .list) {
                try d.win.space();
                if (try d.win.peek() == ',') d.win.pos += 1;
                try d.win.space();
                if (try d.win.peek() == ']') {
                    d.total = d.at;
                    return null;
                }
                if (try d.win.peek() == null) return error.NotJson;
            },
            .text => if (d.options.text == .paragraphs) {
                while (try d.win.peek()) |c| {
                    if (c != '\n' and c != '\r') break;
                    d.win.pos += 1;
                }
            },
            .parquet => unreachable,
        }
        if (d.json_shape != .columns) {
            if (try d.win.peek() == null or (d.json_shape == .single and d.at > 0)) {
                d.total = d.at;
                return null;
            }
            d.remember();
        }
        defer d.at += 1;
        return switch (d.format) {
            .jsonl => d.line(out),
            .csv => d.csvRow(out),
            .text => d.textRow(out),
            .json => switch (d.json_shape) {
                .columns => d.columnRow(out),
                else => d.element(out),
            },
            .parquet => unreachable,
        } catch |err| {
            if (err == error.EndOfRows) {
                d.total = d.at;
                d.at -= 1; // (the defer counts a row that is none)
                return null;
            }
            return @errorCast(err);
        };
    }

    fn remember(d: *Dataset) void {
        if (d.at != d.n_index * d.stride or d.mem.index.len < 2) return;
        if (d.n_index == d.mem.index.len) {
            const half = d.n_index / 2;
            for (0..half) |i| d.mem.index[i] = d.mem.index[2 * i];
            d.n_index = half;
            d.stride *= 2;
            if (d.at != d.n_index * d.stride) return;
        }
        d.mem.index[d.n_index] = d.win.pos;
        d.n_index += 1;
    }

    // ── JSON ────────────────────────────────────────────────────────────────

    fn line(d: *Dataset, out: ?[]u8) Error!?[]const u8 {
        var k: Keep = .{ .out = out };
        while (true) {
            const s = try d.win.ahead();
            if (s.len == 0) break;
            const nl = std.mem.findScalar(u8, s, '\n');
            k.put(s[0 .. nl orelse s.len]);
            d.win.pos += if (nl) |n| n + 1 else s.len;
            if (nl != null) break;
        }
        return d.checked(&k);
    }

    fn checked(d: *Dataset, k: *Keep) Error!?[]const u8 {
        const o = k.out orelse return "";
        if (k.full()) return error.RowTooLarge;
        const s = std.mem.trim(u8, k.bytes(), " \t\r\n");
        if (!std.unicode.utf8ValidateSlice(s)) return d.bad("it is not valid UTF-8.", .{});
        if (!rows.valid(s)) return d.bad("it is not valid JSON.", .{});
        if (s[0] == '{') return s;
        // A bare value becomes a row of one column.
        const start = @intFromPtr(s.ptr) - @intFromPtr(o.ptr);
        if (s.len + 10 > o.len) return error.RowTooLarge;
        std.mem.copyBackwards(u8, o[9..][0..s.len], o[start..][0..s.len]);
        @memcpy(o[0..9], "{\"value\":");
        o[9 + s.len] = '}';
        return o[0 .. s.len + 10];
    }

    /// Pass over one JSON value, keeping it. Only its extent is looked at.
    fn scanValue(w: *Window, k: *Keep) Error!void {
        var depth: usize = 0;
        while (true) {
            const s = try w.ahead();
            if (s.len == 0) {
                if (depth == 0 and k.len > 0) return;
                return error.NotJson;
            }
            var i: usize = 0;
            while (i < s.len) {
                const c = s[i];
                switch (c) {
                    '"' => {
                        // Strings may go over many windows.
                        k.put(s[0 .. i + 1]);
                        w.pos += i + 1;
                        try scanString(w, k);
                        if (depth == 0) return;
                        break;
                    },
                    '{', '[' => depth += 1,
                    '}', ']' => {
                        if (depth == 0) {
                            k.put(s[0..i]);
                            w.pos += i;
                            return;
                        }
                        depth -= 1;
                        if (depth == 0) {
                            k.put(s[0 .. i + 1]);
                            w.pos += i + 1;
                            return;
                        }
                    },
                    ',' => if (depth == 0) {
                        k.put(s[0..i]);
                        w.pos += i;
                        return;
                    },
                    else => {},
                }
                i += 1;
            } else {
                k.put(s);
                w.pos += s.len;
            }
        }
    }
    fn scanString(w: *Window, k: *Keep) Error!void {
        var escape = false;
        while (true) {
            const s = try w.ahead();
            if (s.len == 0) return error.NotJson;
            for (s, 0..) |c, i| {
                if (escape) {
                    escape = false;
                } else if (c == '\\') {
                    escape = true;
                } else if (c == '"') {
                    k.put(s[0 .. i + 1]);
                    w.pos += i + 1;
                    return;
                }
            }
            k.put(s);
            w.pos += s.len;
        }
    }

    fn element(d: *Dataset, out: ?[]u8) Error!?[]const u8 {
        var k: Keep = .{ .out = out };
        const from = d.win.pos;
        try scanValue(&d.win, &k);
        if (d.win.pos == from) return error.NotJson;
        return d.checked(&k);
    }

    fn openJson(d: *Dataset) Error!void {
        const w = &d.win;
        try w.space();
        switch (try w.peek() orelse return error.NotJson) {
            '[' => {
                w.pos += 1;
                d.start = w.pos;
                return;
            },
            '{' => {},
            else => return error.NotJson,
        }
        d.start = w.pos;
        // An object: rows under a name, columns, one row, or JSON Lines.
        w.pos += 1;
        var lists: usize = 0;
        var members: usize = 0;
        var row_list: ?u64 = null;
        while (true) {
            try w.space();
            var c = try w.peek() orelse return error.NotJson;
            if (c == ',') {
                w.pos += 1;
                continue;
            }
            if (c == '}') {
                w.pos += 1;
                break;
            }
            if (c != '"') return error.NotJson;
            w.pos += 1;
            var name: Keep = .{ .out = d.mem.cell };
            try scanString(w, &name);
            if (name.full()) return error.NamesFull;
            try w.space();
            if (try w.next() != ':') return error.NotJson;
            try w.space();
            c = try w.peek() orelse return error.NotJson;
            members += 1;
            if (c == '[') {
                const at = w.pos;
                w.pos += 1;
                try w.space();
                if (try w.peek() == '{' and row_list == null) row_list = w.pos;
                w.pos = at;
                if (lists < d.parts.len) {
                    var b: [512]u8 = undefined;
                    const raw = name.bytes();
                    const clean = json.unescape(raw[0 .. raw.len - 1], b[0..]) orelse return error.NamesFull;
                    try d.addColumn(clean, .empty, false);
                    d.parts[lists] = .{ .source = d.source, .buf = d.mem.window, .base = at + 1, .pos = at + 1 };
                }
                lists += 1;
            }
            var none: Keep = .{ .out = null };
            try scanValue(w, &none);
        }
        try w.space();
        const more = try w.peek() != null;
        const all = lists == members and lists > 0 and lists <= d.parts.len;
        const by_columns = d.options.by_columns orelse (all and row_list == null);
        if (more) {
            d.format = .jsonl;
        } else if (by_columns) {
            if (!all) return error.NotJson;
            d.json_shape = .columns;
            const share = d.mem.window.len / lists;
            for (d.parts[0..lists], 0..) |*p, i| {
                p.first = p.pos;
                p.buf = d.mem.window[i * share ..][0..share];
                p.base = 0;
            }
            for (0..d.n_cols) |i| d.cols[i].type = try d.columnType(i);
            return;
        } else if (row_list) |at| {
            d.start = at;
        } else d.json_shape = .single;
        d.n_cols = 0;
        d.names_len = 0;
    }

    fn columnType(d: *Dataset, i: usize) Error!rows.Type {
        const p = &d.parts[i];
        var kind: rows.Type = .empty;
        for (0..sample_rows) |_| {
            var k: Keep = .{ .out = d.mem.cell };
            if (!try nextItem(p, &k)) break;
            if (k.full() or !rows.valid(k.bytes())) continue;
            const t = rows.typeOf(.of(k.bytes()));
            if (t == .empty) d.cols[i].nullable = true;
            kind = kind.join(t);
        }
        return kind;
    }

    fn nextItem(w: *Window, k: *Keep) Error!bool {
        try w.space();
        if (try w.peek() == ',') w.pos += 1;
        try w.space();
        if (try w.peek() == ']') return false;
        const from = w.pos;
        try scanValue(w, k);
        if (w.pos == from) return error.NotJson;
        return true;
    }

    fn columnRow(d: *Dataset, out: ?[]u8) !?[]const u8 {
        var w = json.Writer.init(out orelse &.{});
        w.beginObject();
        var ended: usize = 0;
        var wrong = false;
        for (d.cols[0..d.n_cols], d.parts[0..d.n_cols]) |c, *p| {
            var k: Keep = .{ .out = if (out == null) null else d.mem.cell };
            if (!try nextItem(p, &k)) {
                ended += 1;
                continue;
            }
            if (out == null) continue;
            if (k.full()) return error.RowTooLarge;
            const s = std.mem.trimEnd(u8, k.bytes(), " \t\r\n");
            if (!rows.valid(s) or !std.unicode.utf8ValidateSlice(s)) wrong = true;
            w.key(c.name);
            w.raw(s);
        }
        if (ended == d.n_cols) return error.EndOfRows;
        if (ended > 0) return d.bad("the columns do not have the same length.", .{});
        if (wrong) return d.bad("it is not valid JSON.", .{});
        if (out == null) return "";
        w.endObject();
        if (w.overflow) return error.RowTooLarge;
        return w.bytes();
    }

    /// Names and types from the first rows.
    fn sampleColumns(d: *Dataset) Error!void {
        d.sampled = true;
        d.win.pos = d.start;
        d.at = 0;
        var seen: u64 = 0;
        for (0..sample_rows) |_| {
            const row = (d.step(d.mem.cell) catch |err| switch (err) {
                error.BadRow, error.RowTooLarge => continue,
                else => return err,
            }) orelse {
                d.sampled = false;
                break;
            };
            var it = (rows.Value{ .raw = row }).members();
            while (it.next()) |m| {
                var b: [512]u8 = undefined;
                const name = json.unescape(m.key, &b) orelse continue;
                const t = rows.typeOf(m.value);
                const c = for (d.cols[0..d.n_cols]) |*c| {
                    if (std.mem.eql(u8, c.name, name)) break c;
                } else blk: {
                    try d.addColumn(name, .empty, seen > 0);
                    break :blk &d.cols[d.n_cols - 1];
                };
                if (t == .empty) c.nullable = true;
                c.type = c.type.join(t);
            }
            seen += 1;
            if (d.win.pos > 32 << 20) break;
        }
        d.problem_len = 0;
        if (d.n_cols == 0 and seen == 0 and d.total == null) return error.NotJson;
    }

    // ── CSV ─────────────────────────────────────────────────────────────────

    const End = enum { cell, row };

    /// One cell into `k`, without its quotes. `quoted` tells "" from nothing.
    fn cell(d: *Dataset, k: *Keep, quoted: *bool) Error!End {
        const w = &d.win;
        quoted.* = false;
        if (try w.peek() == '"') {
            quoted.* = true;
            w.pos += 1;
            while (true) {
                const s = try w.ahead();
                if (s.len == 0) return d.bad("a quote is not closed.", .{});
                const q = std.mem.findScalar(u8, s, '"') orelse {
                    k.put(s);
                    w.pos += s.len;
                    continue;
                };
                k.put(s[0..q]);
                w.pos += q + 1;
                if (try w.peek() != '"') break;
                k.put("\"");
                w.pos += 1;
            }
        }
        while (true) {
            const s = try w.ahead();
            if (s.len == 0) return .row;
            for (s, 0..) |c, i| {
                if (c != d.delimiter and c != '\n' and c != '\r') continue;
                k.put(s[0..i]);
                w.pos += i + 1;
                if (c == d.delimiter) return .cell;
                if (c == '\r' and try w.peek() == '\n') w.pos += 1;
                return .row;
            }
            k.put(s);
            w.pos += s.len;
        }
    }

    fn openCsv(d: *Dataset, tabs: bool) Error!void {
        const w = &d.win;
        d.delimiter = d.options.delimiter orelse if (tabs) '\t' else try d.sniff();
        w.pos = d.start;
        while (try w.peek()) |c| {
            if (c != '\n' and c != '\r') break;
            w.pos += 1;
        }
        if (try w.peek() == null) return error.NoColumns;
        var quoted: bool = undefined;
        while (true) {
            var k: Keep = .{ .out = d.mem.cell };
            const end = d.cell(&k, &quoted) catch |err| return if (err == error.BadRow) error.NoColumns else err;
            if (k.full()) return error.NamesFull;
            if (!std.unicode.utf8ValidateSlice(k.bytes())) return error.NotUtf8;
            var b: [600]u8 = undefined;
            var name = std.mem.trim(u8, k.bytes(), " \t");
            if (name.len > 500) return error.NamesFull;
            if (name.len == 0 or !d.options.header) name = std.fmt.bufPrint(&b, "column_{d}", .{d.n_cols + 1}) catch unreachable;
            const first = name;
            var turn: usize = 2;
            while (d.columnOf(name) != null) : (turn += 1) name = std.fmt.bufPrint(&b, "{s}_{d}", .{ first, turn }) catch return error.NamesFull;
            try d.addColumn(name, .empty, false);
            if (end == .row) break;
        }
        if (d.options.header) d.start = w.pos;
        w.pos = d.start;
        // Types: what all of the first cells can be read as.
        var row: usize = 0;
        while (row < sample_rows and w.pos < d.start + (8 << 20)) : (row += 1) {
            while (try w.peek()) |c| {
                if (c != '\n' and c != '\r') break;
                w.pos += 1;
            }
            if (try w.peek() == null) break;
            var i: usize = 0;
            var kinds: [max_columns]rows.Type = undefined;
            while (true) : (i += 1) {
                var k: Keep = .{ .out = d.mem.cell };
                const end = d.cell(&k, &quoted) catch |err| if (err == error.BadRow) break else return err;
                if (i < d.n_cols) kinds[i] = if (k.full()) .text else if (k.len == 0 and !quoted) .empty else cellType(k.bytes());
                if (end == .row) break;
            }
            // (a row with too many cells says nothing about the columns)
            if (i < d.n_cols) for (d.cols[0..d.n_cols], 0..) |*c, x| {
                const t = if (x <= i) kinds[x] else .empty;
                if (t == .empty) c.nullable = true;
                // A cell can always be text.
                const both = c.type.join(t);
                c.type = if (both == .mixed) .text else both;
            };
        }
        d.sampled = try w.peek() != null;
        d.problem_len = 0;
    }

    pub fn columnOf(d: *const Dataset, name: []const u8) ?usize {
        for (d.columns(), 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
        return null;
    }

    fn cellType(s: []const u8) rows.Type {
        if (std.ascii.eqlIgnoreCase(s, "true") or std.ascii.eqlIgnoreCase(s, "false")) return .boolean;
        if (isNumber(s)) return if (std.mem.findAny(u8, s, ".eE") != null) .float else .integer;
        if (@import("when.sig").parse(s) != null) return .date;
        return .text;
    }

    /// Exactly a JSON number, and one that is not changed by being one: 007
    /// and very long digits stay text.
    fn isNumber(s: []const u8) bool {
        if (s.len == 0 or s.len > 24 or (s[0] != '-' and !std.ascii.isDigit(s[0])) or !rows.valid(s)) return false;
        return std.mem.findAny(u8, s, ".eE") != null or s.len <= 18;
    }

    /// The separator that cuts the first lines most evenly.
    fn sniff(d: *Dataset) Error!u8 {
        const s = try d.win.ahead();
        var best: u8 = ',';
        var score: usize = 0;
        for (",;\t|") |c| {
            var quoted = false;
            var n: usize = 0;
            var first: ?usize = null;
            var same: usize = 0;
            var lines: usize = 0;
            for (s) |x| {
                if (x == '"') quoted = !quoted;
                if (quoted) continue;
                if (x == c) n += 1;
                if (x == '\n') {
                    if (first == null) first = n;
                    same += @intFromBool(n == first.?);
                    lines += 1;
                    n = 0;
                    if (lines == 20) break;
                }
            }
            const f = first orelse n;
            const points = if (f == 0) 0 else (if (lines == 0) 1 else same * 100 / lines) * 100 + @min(f, 99);
            if (points > score) {
                score = points;
                best = c;
            }
        }
        return best;
    }

    fn csvRow(d: *Dataset, out: ?[]u8) Error!?[]const u8 {
        var w = json.Writer.init(out orelse &.{});
        w.beginObject();
        var i: usize = 0;
        var big = false;
        var coded = true;
        while (true) : (i += 1) {
            var k: Keep = .{ .out = if (out == null) null else d.mem.cell };
            var quoted: bool = undefined;
            const end = try d.cell(&k, &quoted);
            if (out != null and i < d.n_cols) {
                w.key(d.cols[i].name);
                if (k.full()) big = true else {
                    const s = k.bytes();
                    if (!std.unicode.utf8ValidateSlice(s)) coded = false;
                    if (s.len == 0 and !quoted) w.null_() else switch (d.cols[i].type) {
                        .integer, .float => if (isNumber(s)) w.raw(s) else w.string(s),
                        .boolean => if (std.ascii.eqlIgnoreCase(s, "true")) w.boolean(true) else if (std.ascii.eqlIgnoreCase(s, "false")) w.boolean(false) else w.string(s),
                        else => w.string(s),
                    }
                }
            }
            if (end == .row) break;
        }
        if (out == null) return "";
        if (i >= d.n_cols) return d.bad("it has {d} cells and the header has {d}.", .{ i + 1, d.n_cols });
        if (!coded) return d.bad("it is not valid UTF-8.", .{});
        for (d.cols[i + 1 .. d.n_cols]) |c| {
            w.key(c.name);
            w.null_();
        }
        w.endObject();
        if (big or w.overflow) return error.RowTooLarge;
        return w.bytes();
    }

    // ── Text ────────────────────────────────────────────────────────────────

    fn textRow(d: *Dataset, out: ?[]u8) Error!?[]const u8 {
        var k: Keep = .{ .out = if (out == null) null else d.mem.cell };
        const w = &d.win;
        while (true) {
            const s = try w.ahead();
            if (s.len == 0) break;
            if (d.options.text == .whole) {
                k.put(s);
                w.pos += s.len;
                continue;
            }
            const nl = std.mem.findScalar(u8, s, '\n') orelse {
                k.put(s);
                w.pos += s.len;
                continue;
            };
            k.put(s[0..nl]);
            w.pos += nl + 1;
            if (d.options.text == .lines) break;
            // A paragraph ends at a blank line.
            if (try w.peek() == '\r') w.pos += 1;
            const c = try w.peek() orelse break;
            if (c == '\n') break;
            k.put("\n");
        }
        const o = out orelse return "";
        if (k.full()) return error.RowTooLarge;
        const s = std.mem.trimEnd(u8, k.bytes(), "\r\n");
        if (!std.unicode.utf8ValidateSlice(s)) return d.bad("it is not valid UTF-8.", .{});
        var j = json.Writer.init(o);
        j.beginObject();
        j.field("text", s);
        j.endObject();
        if (j.overflow) return error.RowTooLarge;
        return j.bytes();
    }
};

const testing = std.testing;
const S = struct {
    var mem: Storage(4096, 2048, 1 << 20) = undefined;
    var d: Dataset = undefined;
    var m: src.Memory = undefined;
    var out: [2048]u8 = undefined;
};
fn opened(name: []const u8, bytes: []const u8, o: Options) !*Dataset {
    S.m = .{ .bytes = bytes };
    try S.d.open(S.m.source(), name, o, S.mem.memory());
    return &S.d;
}
fn expectRows(d: *Dataset, want: []const []const u8) !void {
    for (want) |w| try testing.expectEqualStrings(w, (try d.next(&S.out)).?);
    try testing.expectEqual(null, try d.next(&S.out));
    try testing.expectEqual(@as(?u64, want.len), d.total);
}

test "dataset: CSV with quotes, line ends, types and odd rows" {
    const d = try opened("a.csv", "\xEF\xBB\xBFid;name;ok;when;code;id\r\n1;\"Ann; \"\"A\"\"\r\nB\";true;2024-01-02;007;x\r\n\r\n2;;false;2024-02-03;12;\"\"\r\n3;c;true\r\n4;a;b;c;d;e;f\r\nx;d;maybe;2024-01-01;1;1", .{});
    try testing.expectEqual(@as(u8, ';'), d.delimiter);
    try testing.expectEqualStrings("id_2", d.columns()[5].name);
    try testing.expectEqual(rows.Type.date, d.columns()[3].type);
    try testing.expectEqualStrings("{\"id\":\"1\",\"name\":\"Ann; \\\"A\\\"\\r\\nB\",\"ok\":\"true\",\"when\":\"2024-01-02\",\"code\":\"007\",\"id_2\":\"x\"}", (try d.next(&S.out)).?);
    try testing.expectEqualStrings("{\"id\":\"2\",\"name\":null,\"ok\":\"false\",\"when\":\"2024-02-03\",\"code\":\"12\",\"id_2\":\"\"}", (try d.next(&S.out)).?);
    try testing.expectEqualStrings("{\"id\":\"3\",\"name\":\"c\",\"ok\":\"true\",\"when\":null,\"code\":null,\"id_2\":null}", (try d.next(&S.out)).?);
    try testing.expectError(error.BadRow, d.next(&S.out));
    try testing.expectEqualStrings("Row 3: it has 7 cells and the header has 6.", d.problem());
    try testing.expect(try d.next(&S.out) != null);
    try testing.expectEqual(null, try d.next(&S.out));
    const n = try opened("a.tsv", "a\tb\n1\t2.5\n-3\t4\n", .{});
    try expectRows(n, &.{ "{\"a\":1,\"b\":2.5}", "{\"a\":-3,\"b\":4}" });
    try testing.expectError(error.NotUtf8, opened("a.csv", "\xFF\xFEa\x00", .{}));
    try testing.expectError(error.NoColumns, opened("a.csv", "\n\n", .{}));
    try testing.expectError(error.UnknownFormat, opened("a.xlsx", "PK", .{}));
}

test "dataset: the shapes JSON comes in" {
    try expectRows(try opened("a.jsonl", "{\"a\":1}\n\n {\"a\":null,\"b\":[1,{\"c\":\"]}\"}]} \r\n5\n", .{}), &.{ "{\"a\":1}", "{\"a\":null,\"b\":[1,{\"c\":\"]}\"}]}", "{\"value\":5}" });
    try testing.expectEqual(@as(usize, 3), S.d.n_cols);
    try testing.expect(S.d.cols[1].nullable and S.d.cols[0].type == .integer);
    try expectRows(try opened("a.json", " [ {\"a\":\"x\\\"]\"} , {\"a\":2} ]", .{}), &.{ "{\"a\":\"x\\\"]\"}", "{\"a\":2}" });
    try testing.expectEqual(rows.Type.mixed, S.d.cols[0].type);
    try expectRows(try opened("a.json", "{\"version\":1,\"data\":[{\"a\":1},{\"a\":2}],\"n\":3}", .{}), &.{ "{\"a\":1}", "{\"a\":2}" });
    try expectRows(try opened("a.json", "{\"a\":[1,2],\"b\\n\":[\"x\",[\"y\"]]}", .{}), &.{ "{\"a\":1,\"b\\n\":\"x\"}", "{\"a\":2,\"b\\n\":[\"y\"]}" });
    try S.d.seek(1);
    try testing.expectEqualStrings("{\"a\":2,\"b\\n\":[\"y\"]}", (try S.d.next(&S.out)).?);
    try S.d.seek(0);
    try testing.expectEqualStrings("{\"a\":1,\"b\\n\":\"x\"}", (try S.d.next(&S.out)).?);
    try expectRows(try opened("a.json", "{\"a\":1}\n{\"a\":2}\n", .{}), &.{ "{\"a\":1}", "{\"a\":2}" });
    try expectRows(try opened("a.json", "{\"a\":1,\"b\":[1]}", .{}), &.{"{\"a\":1,\"b\":[1]}"});
    try expectRows(try opened("a.json", "[]", .{}), &.{});
    try testing.expectError(error.NotJson, opened("a.json", "[{\"a\":1}", .{}));
    const d = try opened("a.jsonl", "{\"a\":1}\n{\"a\":}\n{\"a\":3}", .{});
    _ = try d.next(&S.out);
    try testing.expectError(error.BadRow, d.next(&S.out));
    try testing.expectEqualStrings("Row 1: it is not valid JSON.", d.problem());
    try testing.expectEqualStrings("{\"a\":3}", (try d.next(&S.out)).?);
}

test "dataset: text as lines, paragraphs or one row" {
    const t = "one\r\ntwo\r\n\r\n\r\nthree \"x\"\r\n";
    try expectRows(try opened("a.txt", t, .{}), &.{ "{\"text\":\"one\"}", "{\"text\":\"two\"}", "{\"text\":\"\"}", "{\"text\":\"\"}", "{\"text\":\"three \\\"x\\\"\"}" });
    try expectRows(try opened("a.txt", t, .{ .text = .paragraphs }), &.{ "{\"text\":\"one\\r\\ntwo\"}", "{\"text\":\"three \\\"x\\\"\"}" });
    try expectRows(try opened("a.md", "a\n\nb", .{ .text = .whole }), &.{"{\"text\":\"a\\n\\nb\"}"});
}

test "dataset: any page of a long file, with an index that thins out" {
    const L = struct {
        var text: [3 << 20]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&L.text);
    for (0..40_000) |i| try w.print("{{\"n\":{d},\"pad\":\"{s}\"}}\n", .{ i, "abcdefghijklmnopqrstuvwxyz"[0 .. i % 26] });
    const d = try opened("long.jsonl", w.buffered(), .{});
    try testing.expect(d.sampled and d.total == null);
    var random = std.Random.DefaultPrng.init(1);
    for (0..300) |_| {
        const row = random.random().uintLessThan(u64, 40_000);
        try d.seek(row);
        try testing.expectEqual(row, rows.get((try d.next(&S.out)).?, "n").int(u64).?);
    }
    try testing.expectEqual(@as(u64, 40_000), try d.count(null));
    try testing.expect(d.stride >= 8 and d.n_index > 2000);
    try d.seek(39_999);
    try testing.expect(try d.next(&S.out) != null and try d.next(&S.out) == null);
    try d.seek(50_000);
    try testing.expectEqual(null, try d.next(&S.out));
    try d.seek(0);
    try testing.expectEqual(@as(u64, 0), rows.get((try d.next(&S.out)).?, "n").int(u64).?);
    // A row longer than the caller's memory is named and passed over.
    try d.seek(25);
    try testing.expectError(error.RowTooLarge, d.next(S.out[0..20]));
    try testing.expectEqual(@as(u64, 26), rows.get((try d.next(&S.out)).?, "n").int(u64).?);
}
