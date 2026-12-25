//! Where a dataset's bytes come from: a file on disk, memory, or a file on a
//! web server read in pieces. Readers only ask for ranges.
const std = @import("std");
const services = @import("studio_services");
const sys = services.sys;
const http = services.http_stream;

pub const Error = error{ ReadFailed, Truncated, Cancelled };

pub const Source = struct {
    ctx: *anyopaque,
    size: u64,
    /// Fills a part of `out`; 0 only at the end.
    read: *const fn (ctx: *anyopaque, at: u64, out: []u8) Error!usize,

    /// All of `out`, or an error.
    pub fn readAll(s: Source, at: u64, out: []u8) Error!void {
        if (at > s.size or out.len > s.size - at) return error.Truncated;
        var done: usize = 0;
        while (done < out.len) {
            const n = try s.read(s.ctx, at + done, out[done..]);
            if (n == 0) return error.Truncated;
            done += n;
        }
    }
    /// As much of `out` as there is.
    pub fn readSome(s: Source, at: u64, out: []u8) Error![]u8 {
        if (at >= s.size) return out[0..0];
        const n: usize = @intCast(@min(out.len, s.size - at));
        try s.readAll(at, out[0..n]);
        return out[0..n];
    }
};

pub const Memory = struct {
    bytes: []const u8,

    pub fn source(m: *Memory) Source {
        return .{ .ctx = m, .size = m.bytes.len, .read = read };
    }
    fn read(ctx: *anyopaque, at: u64, out: []u8) Error!usize {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        if (at >= m.bytes.len) return 0;
        const n = @min(out.len, m.bytes.len - @as(usize, @intCast(at)));
        @memcpy(out[0..n], m.bytes[@intCast(at)..][0..n]);
        return n;
    }
};

pub const File = struct {
    file: @typeInfo(@typeInfo(@TypeOf(sys.openRead)).@"fn".return_type.?).error_union.payload = .{},
    size: u64 = 0,

    pub fn open(f: *File, path: []const u8) sys.FileError!void {
        f.close();
        f.file = try sys.openRead(path);
        f.size = try f.file.length();
    }
    pub fn close(f: *File) void {
        f.file.close();
        f.file = .{};
    }
    pub fn source(f: *File) Source {
        return .{ .ctx = f, .size = f.size, .read = read };
    }
    fn read(ctx: *anyopaque, at: u64, out: []u8) Error!usize {
        const f: *File = @ptrCast(@alignCast(ctx));
        return f.file.readAt(at, out) catch error.ReadFailed;
    }
};

/// A file on a server that answers range requests, such as a dataset on the
/// Hub. Keeps a few windows, so that the many small reads of a Parquet file
/// become few requests. About 5 MB with the exchange beside it.
pub const Remote = struct {
    exchange: *http.Exchange,
    url_buf: [http.url_max]u8 = undefined,
    url_len: usize = 0,
    token: []const u8 = "",
    cancel: ?*const http.Cancel = null,
    windows: [slots][window]u8 = undefined,
    at: [slots]u64 = @splat(std.math.maxInt(u64)),
    len: [slots]usize = @splat(0),
    used: [slots]u64 = @splat(0),
    clock: u64 = 0,
    size: u64 = 0,
    /// Bytes and requests so far.
    received: u64 = 0,
    requests: u32 = 0,
    /// Of the last failure.
    status: u16 = 0,
    failure: ?http.Error = null,

    const slots = 4;
    const window = 1 << 20;

    /// `size` as the Hub's file list gives it; wrong sizes show as damage.
    pub fn open(r: *Remote, exchange: *http.Exchange, url: []const u8, size: u64, token: []const u8, cancel: ?*const http.Cancel) error{InvalidUrl}!void {
        if (url.len > r.url_buf.len) return error.InvalidUrl;
        r.exchange = exchange;
        @memcpy(r.url_buf[0..url.len], url);
        r.url_len = url.len;
        r.size = size;
        r.token = token;
        r.cancel = cancel;
        r.at = @splat(std.math.maxInt(u64));
        r.len = @splat(0);
        r.received = 0;
        r.requests = 0;
        r.failure = null;
        r.status = 0;
    }
    pub fn source(r: *Remote) Source {
        return .{ .ctx = r, .size = r.size, .read = read };
    }
    fn read(ctx: *anyopaque, at: u64, out: []u8) Error!usize {
        const r: *Remote = @ptrCast(@alignCast(ctx));
        if (at >= r.size) return 0;
        const base = at - at % window;
        r.clock += 1;
        var slot: usize = 0;
        for (0..slots) |k| {
            if (r.at[k] == base) {
                slot = k;
                break;
            }
            if (r.used[k] < r.used[slot]) slot = k;
        }
        if (r.at[slot] != base) try r.fetch(slot, base);
        r.used[slot] = r.clock;
        const from: usize = @intCast(at - base);
        const n = @min(out.len, r.len[slot] - from);
        @memcpy(out[0..n], r.windows[slot][from..][0..n]);
        return n;
    }
    fn fetch(r: *Remote, slot: usize, base: u64) Error!void {
        const want: usize = @intCast(@min(window, r.size - base));
        r.at[slot] = std.math.maxInt(u64);
        var into: http.Collector = .{ .out = r.windows[slot][0..want] };
        r.requests += 1;
        const answer = r.exchange.run(.{
            .url = r.url_buf[0..r.url_len],
            .bearer = r.token,
            .range = .{ .start = base, .end = base + want - 1 },
            .cancel = r.cancel,
        }, into.sink()) catch |err| {
            r.failure = err;
            return if (err == error.Cancelled) error.Cancelled else error.ReadFailed;
        };
        r.status = answer.status;
        // (a server without ranges sends 200 and the whole file)
        const right = answer.status == 206 or (answer.status == 200 and base == 0 and want == r.size);
        if (!right or into.len != want) return error.ReadFailed;
        r.at[slot] = base;
        r.len[slot] = want;
        r.received += want;
    }
};
