//! Rows into a file: JSON Lines, a JSON list, or CSV.
const std = @import("std");
const services = @import("studio_services");
const db_file = @import("db_file");
const rows = @import("rows.sig");
const sys = services.sys;

pub const Format = enum { jsonl, json, csv };
pub const Error = error{ WriteFailed, RowTooLarge };

pub const Sink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) error{WriteFailed}!void,
};

pub const Writer = struct {
    sink: Sink,
    format: Format,
    /// CSV: these, in this order. A row's other columns are left out.
    columns: []const []const u8 = &.{},
    /// CSV: for the longest cell.
    scratch: []u8 = &.{},
    count: u64 = 0,

    pub fn begin(w: *Writer) Error!void {
        switch (w.format) {
            .jsonl => {},
            .json => try w.put("["),
            .csv => {
                for (w.columns, 0..) |c, i| {
                    if (i > 0) try w.put(",");
                    try w.cell(c, false);
                }
                try w.put("\r\n");
            },
        }
    }

    /// `row`: a JSON object on one line.
    pub fn add(w: *Writer, row: []const u8) Error!void {
        switch (w.format) {
            .jsonl => {
                try w.put(row);
                try w.put("\n");
            },
            .json => {
                try w.put(if (w.count == 0) "\n" else ",\n");
                try w.put(row);
            },
            .csv => {
                for (w.columns, 0..) |c, i| {
                    if (i > 0) try w.put(",");
                    const v = rows.get(row, c);
                    var a: rows.Arena = .{ .buf = w.scratch };
                    // "" is an empty text, nothing at all is no value.
                    try w.cell(rows.plain(v, &a) catch return error.RowTooLarge, v.kind() == .string);
                }
                try w.put("\r\n");
            },
        }
        w.count += 1;
    }

    pub fn end(w: *Writer) Error!void {
        if (w.format == .json) try w.put(if (w.count == 0) "]\n" else "\n]\n");
    }

    fn put(w: *Writer, s: []const u8) Error!void {
        return w.sink.write(w.sink.ctx, s);
    }
    fn cell(w: *Writer, s: []const u8, text: bool) Error!void {
        const quote = (text and (s.len == 0 or s[0] == ' ' or s[s.len - 1] == ' ')) or std.mem.findAny(u8, s, ",\"\r\n;\t") != null;
        if (!quote) return w.put(s);
        try w.put("\"");
        var it = std.mem.splitScalar(u8, s, '"');
        var first = true;
        while (it.next()) |part| {
            if (!first) try w.put("\"\"");
            first = false;
            try w.put(part);
        }
        try w.put("\"");
    }
};

/// Writes beside `path` and takes its place when finished: a file that was
/// there stays whole until then.
pub const FileSink = struct {
    file: db_file.File = .{},
    path_buf: [sys.path_max]u8 = undefined,
    path_len: usize = 0,
    buf: [64 << 10]u8 = undefined,
    len: usize = 0,
    bytes: u64 = 0,

    pub fn open(f: *FileSink, path: []const u8) sys.FileError!void {
        var t: [sys.path_max]u8 = undefined;
        var n: sys.PathBuf = undefined;
        if (path.len > f.path_buf.len) return error.PathTooLong;
        @memcpy(f.path_buf[0..path.len], path);
        f.path_len = path.len;
        f.len = 0;
        f.bytes = 0;
        const temp = try f.temporary(&t);
        try sys.removeFile(temp);
        f.file = try db_file.File.createExclusive(try sys.native(temp, &n));
    }
    fn temporary(f: *const FileSink, out: *[sys.path_max]u8) sys.Error![]const u8 {
        return sys.suffixed(out, f.path_buf[0..f.path_len], ".part");
    }
    pub fn sink(f: *FileSink) Sink {
        return .{ .ctx = f, .write = write };
    }
    fn write(ctx: *anyopaque, s: []const u8) error{WriteFailed}!void {
        const f: *FileSink = @ptrCast(@alignCast(ctx));
        if (s.len > f.buf.len - f.len) try f.flush();
        f.bytes += s.len;
        if (s.len > f.buf.len) return f.file.appendAll(s) catch error.WriteFailed;
        @memcpy(f.buf[f.len..][0..s.len], s);
        f.len += s.len;
    }
    fn flush(f: *FileSink) error{WriteFailed}!void {
        f.file.appendAll(f.buf[0..f.len]) catch return error.WriteFailed;
        f.len = 0;
    }
    pub fn finish(f: *FileSink) (sys.FileError || error{WriteFailed})!void {
        errdefer f.abandon();
        try f.flush();
        try f.file.sync();
        f.file.close();
        f.file = .{};
        var t: [sys.path_max]u8 = undefined;
        var a: sys.PathBuf = undefined;
        var b: sys.PathBuf = undefined;
        try db_file.replaceAtomic(try sys.native(try f.temporary(&t), &a), try sys.native(f.path_buf[0..f.path_len], &b));
    }
    pub fn abandon(f: *FileSink) void {
        f.file.close();
        f.file = .{};
        var t: [sys.path_max]u8 = undefined;
        sys.removeFile(f.temporary(&t) catch return) catch {};
    }
};

pub const MemorySink = struct {
    out: []u8,
    len: usize = 0,

    pub fn sink(m: *MemorySink) Sink {
        return .{ .ctx = m, .write = write };
    }
    fn write(ctx: *anyopaque, s: []const u8) error{WriteFailed}!void {
        const m: *MemorySink = @ptrCast(@alignCast(ctx));
        if (s.len > m.out.len - m.len) return error.WriteFailed;
        @memcpy(m.out[m.len..][0..s.len], s);
        m.len += s.len;
    }
    pub fn bytes(m: *const MemorySink) []const u8 {
        return m.out[0..m.len];
    }
};

const testing = std.testing;
test "writer: three formats, and CSV reads back the same" {
    const S = struct {
        var out: [2048]u8 = undefined;
        var scratch: [256]u8 = undefined;
        var mem: dataset.Storage(1024, 512, 0) = undefined;
        var d: dataset.Dataset = undefined;
        const dataset = @import("dataset.sig");
    };
    const in = [_][]const u8{ "{\"a\":1,\"b\":\"x, \\\"y\\\"\\nz\",\"c\":null}", "{\"a\":2,\"b\":\"\",\"c\":[1,\"q\"]}" };
    for ([_]Format{ .jsonl, .json, .csv }) |f| {
        var m: MemorySink = .{ .out = &S.out };
        var w: Writer = .{ .sink = m.sink(), .format = f, .columns = &.{ "a", "b", "c" }, .scratch = &S.scratch };
        try w.begin();
        for (in) |r| try w.add(r);
        try w.end();
        if (f == .csv) try testing.expectEqualStrings("a,b,c\r\n1,\"x, \"\"y\"\"\nz\",\r\n2,\"\",\"[1,\"\"q\"\"]\"\r\n", m.bytes());
        var src: @import("source.sig").Memory = .{ .bytes = m.bytes() };
        var name: [10]u8 = undefined;
        try S.d.open(src.source(), try std.fmt.bufPrint(&name, "x.{s}", .{@tagName(f)}), .{}, S.mem.memory());
        var row: [256]u8 = undefined;
        try testing.expectEqualStrings(in[0], (try S.d.next(&row)).?);
        try testing.expectEqualStrings(if (f == .csv) "{\"a\":2,\"b\":\"\",\"c\":\"[1,\\\"q\\\"]\"}" else in[1], (try S.d.next(&row)).?);
        try testing.expectEqual(null, try S.d.next(&row));
    }
}
