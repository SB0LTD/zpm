//! Files of the hub by its second way: a file is described as pieces of
//! larger blocks, which are fetched, unpacked and put together. After the
//! published description of the protocol. What comes out has the same
//! checksum as the file itself, and the caller checks that.
const std = @import("std");
const json = @import("json_pull");
const http = @import("http_stream.sig");
const text = @import("text.sig");

pub const max_piece = 128 << 10;
/// A piece that cannot be packed is still kept as an LZ4 frame, which is then
/// a little longer than the piece itself (15 bytes on the hub).
const max_packed = max_piece + (1 << 10);
/// Asked for at once: the answer describes this much of the file.
const window: u64 = 256 << 20;

pub const Failure = error{ NotOffered, Offline, TimedOut, Refused, NotFound, RateLimited, ServerError, BadAnswer, Cancelled, Stopped };

pub const Ask = struct {
    /// "https://hub/owner/name/resolve/revision/" and the file below it.
    prefix: []const u8,
    url: []const u8,
    /// The bytes wanted: from here to the end.
    start: u64,
    size: u64,
    bearer: []const u8 = "",
    cancel: ?*const http.Cancel = null,
    idle_ms: u32 = 30_000,
    roots_fn: @FieldType(http.Options, "roots_fn") = null,
};
/// False from it ends the transfer with error.Stopped.
pub const Take = struct { ctx: *anyopaque, on_data: *const fn (ctx: *anyopaque, bytes: []const u8) bool };

/// Large; one at a time. In static storage or beside its exchange.
pub const Fetch = struct {
    answer: [3 << 20]u8 = undefined,
    answer_n: usize = 0,
    status: u16 = 0,
    hash: [64]u8 = undefined,
    hashed: bool = false,
    token: [8 << 10]u8 = undefined,
    token_n: usize = 0,
    server: [1024]u8 = undefined,
    server_n: usize = 0,
    terms: [8192]Term = undefined,
    places: [4096]Place = undefined,
    places_n: usize = 0,
    address: [http.url_max]u8 = undefined,
    in: [max_packed + 8]u8 = undefined,
    in_n: usize = 0,
    out: [max_piece]u8 = undefined,
    grouped: [max_piece]u8 = undefined,
    // The transfer of one term.
    take: Take = undefined,
    at: u32 = 0,
    from: u32 = 0,
    to: u32 = 0,
    left_out: u64 = 0,
    wanted: u64 = 0,
    unpacked: u64 = 0,
    fault: ?Failure = null,
    finished: bool = false,

    const Term = struct { hash: [64]u8, length: u64, from: u32, to: u32 };
    const Place = struct { hash: [64]u8, from: u32, to: u32, first: u64, last: u64, url: []const u8 };

    /// The rest of the file, in order, into `take`.
    pub fn run(self: *Fetch, exchange: *http.Exchange, ask: Ask, take: Take) Failure!void {
        try self.find(exchange, ask);
        self.token_n = 0;
        self.take = take;
        var at = ask.start;
        while (at < ask.size) {
            const end = @min(ask.size, at + window);
            // (the pass is short-lived: a new one for every part)
            try self.pass(exchange, ask);
            var skip: u64 = 0;
            const n = try self.describe(exchange, ask, at, end, &skip);
            self.wanted = end - at;
            for (self.terms[0..n]) |*t| {
                try self.term(exchange, ask, t, skip);
                skip = 0;
                if (self.wanted == 0) break;
            }
            if (self.wanted != 0) return error.BadAnswer;
            at = end;
        }
    }

    fn find(self: *Fetch, exchange: *http.Exchange, ask: Ask) Failure!void {
        self.hashed = false;
        self.answer_n = 0;
        // The name of the file is in the answer that leads elsewhere.
        _ = exchange.run(.{ .url = ask.url, .bearer = ask.bearer, .show_redirect = true, .range = .{ .start = 0, .end = 0 }, .cancel = ask.cancel, .idle_ms = ask.idle_ms, .roots_fn = ask.roots_fn }, .{ .ctx = self, .on_head = named, .on_data = nothing }) catch |err| if (err != error.Stopped) return map(err);
        try self.judge();
        if (!self.hashed) return error.NotOffered;
    }
    fn named(ctx: *anyopaque, head: *const http.Response) bool {
        const self: *Fetch = @ptrCast(@alignCast(ctx));
        self.status = head.status;
        if (head.header("x-xet-hash")) |h| if (h.len == 64) {
            for (h) |c| if (!std.ascii.isHex(c)) return false;
            self.hash = h[0..64].*;
            self.hashed = true;
        };
        return false;
    }
    fn nothing(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    fn judge(self: *const Fetch) Failure!void {
        return switch (self.status) {
            200...399 => {},
            401, 403 => error.Refused,
            404, 410 => error.NotFound,
            429 => error.RateLimited,
            500...599 => error.ServerError,
            else => error.BadAnswer,
        };
    }

    fn status_(ctx: *anyopaque, head: *const http.Response) bool {
        const self: *Fetch = @ptrCast(@alignCast(ctx));
        self.status = head.status;
        return true;
    }
    fn collect(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *Fetch = @ptrCast(@alignCast(ctx));
        if (bytes.len > self.answer.len - self.answer_n) return false;
        @memcpy(self.answer[self.answer_n..][0..bytes.len], bytes);
        self.answer_n += bytes.len;
        return true;
    }
    fn get(self: *Fetch, exchange: *http.Exchange, ask: Ask, url: []const u8, bearer: []const u8, range: ?http.Range) Failure![]const u8 {
        self.answer_n = 0;
        _ = exchange.run(.{ .url = url, .bearer = bearer, .range = range, .cancel = ask.cancel, .idle_ms = ask.idle_ms, .roots_fn = ask.roots_fn }, .{ .ctx = self, .on_head = status_, .on_data = collect }) catch |err| return if (err == error.Stopped) error.BadAnswer else map(err);
        return self.answer[0..self.answer_n];
    }

    /// "https://hub/[datasets/]a/b/resolve/rev/" -> its address for a pass.
    pub fn passUrl(prefix: []const u8, out: []u8) ?[]const u8 {
        const host = (std.mem.find(u8, prefix, "://") orelse return null) + 3;
        const cut = std.mem.findLast(u8, prefix, "/resolve/") orelse return null;
        const revision = std.mem.trimEnd(u8, prefix[cut + "/resolve/".len ..], "/");
        // Owner and name are the last two parts before it.
        const name = std.mem.findScalarLast(u8, prefix[host..cut], '/') orelse return null;
        const owner = std.mem.findScalarLast(u8, prefix[host..][0..name], '/') orelse return null;
        const id = prefix[host + owner + 1 .. cut];
        var base = prefix[0 .. host + owner];
        const set = std.mem.endsWith(u8, base, "/datasets");
        if (set) base = base[0 .. base.len - "/datasets".len];
        return std.fmt.bufPrint(out, "{s}/api/{s}/{s}/xet-read-token/{s}", .{ base, if (set) "datasets" else "models", id, revision }) catch null;
    }
    fn pass(self: *Fetch, exchange: *http.Exchange, ask: Ask) Failure!void {
        const body = try self.get(exchange, ask, passUrl(ask.prefix, &self.address) orelse return error.NotOffered, ask.bearer, null);
        try self.judge();
        self.token_n = 0;
        self.server_n = 0;
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return error.BadAnswer;
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) break;
            if (k.kind != .string) return error.BadAnswer;
            const v = r.next();
            if (v.kind == .string) {
                if (std.mem.eql(u8, r.str(k), "accessToken")) self.token_n = (json.unescape(r.str(v), &self.token) orelse return error.BadAnswer).len;
                if (std.mem.eql(u8, r.str(k), "casUrl")) self.server_n = (json.unescape(r.str(v), &self.server) orelse return error.BadAnswer).len;
            }
            _ = r.skip(v) orelse return error.BadAnswer;
        }
        if (self.token_n == 0 or self.server_n == 0) return error.BadAnswer;
    }

    /// The terms for these bytes; their places in `places`.
    fn describe(self: *Fetch, exchange: *http.Exchange, ask: Ask, from: u64, to: u64, skip: *u64) Failure!usize {
        const server = std.mem.trimEnd(u8, self.server[0..self.server_n], "/");
        var body: []const u8 = "";
        for ([_][]const u8{ "v2", "v1" }) |v| {
            const url = std.fmt.bufPrint(&self.address, "{s}/{s}/reconstructions/{s}", .{ server, v, self.hash }) catch return error.BadAnswer;
            body = try self.get(exchange, ask, url, self.token[0..self.token_n], .{ .start = from, .end = to - 1 });
            if (self.status != 404 and self.status != 501) break;
        }
        try self.judge();
        return self.read(body, skip);
    }
    pub fn read(self: *Fetch, body: []const u8, skip: *u64) Failure!usize {
        var terms: usize = 0;
        var places: usize = 0;
        var r = json.Reader.init(body);
        if (r.next().kind != .begin_object) return error.BadAnswer;
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) break;
            if (k.kind != .string) return error.BadAnswer;
            const key = r.str(k);
            const v = r.next();
            if (std.mem.eql(u8, key, "offset_into_first_range")) {
                skip.* = number(&r, v) orelse return error.BadAnswer;
            } else if (std.mem.eql(u8, key, "terms") and v.kind == .begin_array) {
                while (true) {
                    const t = r.next();
                    if (t.kind == .end_array) break;
                    if (t.kind != .begin_object or terms == self.terms.len) return error.BadAnswer;
                    try readTerm(&r, &self.terms[terms]);
                    terms += 1;
                }
                continue;
            } else if ((std.mem.eql(u8, key, "xorbs") or std.mem.eql(u8, key, "fetch_info")) and v.kind == .begin_object) {
                while (true) {
                    const h = r.next();
                    if (h.kind == .end_object) break;
                    if (h.kind != .string or r.str(h).len != 64 or r.next().kind != .begin_array) return error.BadAnswer;
                    const hash = r.str(h)[0..64].*;
                    while (true) {
                        const e = r.next();
                        if (e.kind == .end_array) break;
                        if (e.kind != .begin_object) return error.BadAnswer;
                        const first = places;
                        try self.readPlaces(&r, hash, &places);
                        if (places == first) return error.BadAnswer;
                    }
                }
                continue;
            }
            _ = r.skip(v) orelse return error.BadAnswer;
        }
        self.places_n = places;
        return terms;
    }
    fn number(r: *const json.Reader, t: json.Token) ?u64 {
        return if (t.kind == .number) text.parseU64(r.str(t)) else null;
    }
    fn span(r: *json.Reader) Failure![2]u64 {
        var out: [2]u64 = .{ 0, 0 };
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) return out;
            if (k.kind != .string) return error.BadAnswer;
            const v = r.next();
            const n = number(r, v) orelse return error.BadAnswer;
            if (std.mem.eql(u8, r.str(k), "start")) out[0] = n;
            if (std.mem.eql(u8, r.str(k), "end")) out[1] = n;
        }
    }
    fn chunks(r: *json.Reader) Failure![2]u32 {
        const x = try span(r);
        if (x[1] > 8192 or x[0] >= x[1]) return error.BadAnswer;
        return .{ @intCast(x[0]), @intCast(x[1]) };
    }
    fn readTerm(r: *json.Reader, out: *Term) Failure!void {
        out.* = .{ .hash = @splat('0'), .length = 0, .from = 0, .to = 0 };
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) break;
            if (k.kind != .string) return error.BadAnswer;
            const key = r.str(k);
            const v = r.next();
            if (std.mem.eql(u8, key, "hash") and v.kind == .string and r.str(v).len == 64) {
                out.hash = r.str(v)[0..64].*;
            } else if (std.mem.eql(u8, key, "unpacked_length")) {
                out.length = number(r, v) orelse return error.BadAnswer;
            } else if (std.mem.eql(u8, key, "range") and v.kind == .begin_object) {
                out.from, out.to = try chunks(r);
                continue;
            }
            _ = r.skip(v) orelse return error.BadAnswer;
        }
        if (out.to == 0) return error.BadAnswer;
    }
    /// {url, ranges:[{chunks, bytes}]}, or the older {url, range, url_range}.
    fn readPlaces(self: *Fetch, r: *json.Reader, hash: [64]u8, n: *usize) Failure!void {
        const first = n.*;
        var url: []const u8 = "";
        var one: Place = .{ .hash = hash, .from = 0, .to = 0, .first = 0, .last = 0, .url = "" };
        while (true) {
            const k = r.next();
            if (k.kind == .end_object) break;
            if (k.kind != .string) return error.BadAnswer;
            const key = r.str(k);
            const v = r.next();
            if (std.mem.eql(u8, key, "url") and v.kind == .string) {
                url = r.str(v);
            } else if (std.mem.eql(u8, key, "range") and v.kind == .begin_object) {
                one.from, one.to = try chunks(r);
                continue;
            } else if (std.mem.eql(u8, key, "url_range") and v.kind == .begin_object) {
                one.first, one.last = try span(r);
                continue;
            } else if (std.mem.eql(u8, key, "ranges") and v.kind == .begin_array) {
                while (true) {
                    const e = r.next();
                    if (e.kind == .end_array) break;
                    if (e.kind != .begin_object or n.* == self.places.len) return error.BadAnswer;
                    const p = &self.places[n.*];
                    p.* = .{ .hash = hash, .from = 0, .to = 0, .first = 0, .last = 0, .url = "" };
                    while (true) {
                        const q = r.next();
                        if (q.kind == .end_object) break;
                        if (q.kind != .string or r.next().kind != .begin_object) return error.BadAnswer;
                        if (std.mem.eql(u8, r.str(q), "chunks")) {
                            p.from, p.to = try chunks(r);
                        } else if (std.mem.eql(u8, r.str(q), "bytes")) {
                            p.first, p.last = try span(r);
                        } else _ = try span(r);
                    }
                    n.* += 1;
                }
                continue;
            }
            _ = r.skip(v) orelse return error.BadAnswer;
        }
        if (one.to != 0) {
            if (n.* == self.places.len) return error.BadAnswer;
            self.places[n.*] = one;
            n.* += 1;
        }
        if (url.len == 0) return error.BadAnswer;
        for (self.places[first..n.*]) |*p| p.url = url;
    }

    fn term(self: *Fetch, exchange: *http.Exchange, ask: Ask, t: *const Term, skip: u64) Failure!void {
        const p = for (self.places[0..self.places_n]) |*p| {
            if (p.from <= t.from and p.to >= t.to and std.mem.eql(u8, &p.hash, &t.hash)) break p;
        } else return error.BadAnswer;
        self.at = p.from;
        self.from = t.from;
        self.to = t.to;
        self.left_out = skip;
        self.unpacked = 0;
        self.in_n = 0;
        self.fault = null;
        self.finished = false;
        const url = json.unescape(p.url, &self.address) orelse return error.BadAnswer;
        // (the pass is not for this address)
        _ = exchange.run(.{ .url = url, .range = .{ .start = p.first, .end = p.last }, .cancel = ask.cancel, .idle_ms = ask.idle_ms, .roots_fn = ask.roots_fn }, .{ .ctx = self, .on_head = begins, .on_data = pieces }) catch |err| if (err != error.Stopped) return map(err);
        if (self.fault) |f| return f;
        if (self.finished) return;
        if (self.at != self.to or self.unpacked != t.length) return error.BadAnswer;
    }
    fn begins(ctx: *anyopaque, head: *const http.Response) bool {
        const self: *Fetch = @ptrCast(@alignCast(ctx));
        self.status = head.status;
        self.judge() catch |err| {
            self.fault = err;
            return false;
        };
        if (head.status == 206) return true;
        self.fault = error.BadAnswer;
        return false;
    }
    fn pieces(ctx: *anyopaque, received: []const u8) bool {
        const self: *Fetch = @ptrCast(@alignCast(ctx));
        var bytes = received;
        while (bytes.len > 0) {
            const need = if (self.in_n < 8) 8 else 8 + @as(usize, std.mem.readInt(u24, self.in[1..4], .little));
            const n = @min(bytes.len, need - self.in_n);
            @memcpy(self.in[self.in_n..][0..n], bytes[0..n]);
            self.in_n += n;
            bytes = bytes[n..];
            if (self.in_n < 8) return true;
            const packed_n: usize = std.mem.readInt(u24, self.in[1..4], .little);
            const plain_n: usize = std.mem.readInt(u24, self.in[5..8], .little);
            if (self.in[0] != 0 or packed_n > max_packed or plain_n > max_piece) return self.bad(error.BadAnswer);
            if (self.in_n < 8 + packed_n) continue;
            self.in_n = 0;
            defer self.at += 1;
            if (self.at < self.from) continue;
            var piece = unpack(self.in[4], self.in[8..][0..packed_n], self.out[0..plain_n], &self.grouped) orelse return self.bad(error.BadAnswer);
            self.unpacked += piece.len;
            const over: usize = @intCast(@min(self.left_out, piece.len));
            self.left_out -= over;
            piece = piece[over..];
            piece = piece[0..@intCast(@min(piece.len, self.wanted))];
            if (piece.len > 0 and !self.take.on_data(self.take.ctx, piece)) return self.bad(error.Stopped);
            self.wanted -= piece.len;
            if (self.wanted == 0) {
                self.finished = true;
                return false;
            }
            // Past this nothing is of use.
            if (self.at + 1 == self.to) return false;
        }
        return true;
    }
    fn bad(self: *Fetch, why: Failure) bool {
        self.fault = why;
        return false;
    }
};

fn map(err: http.Error) Failure {
    return switch (err) {
        error.Cancelled => error.Cancelled,
        error.Stopped => error.Stopped,
        error.Timeout => error.TimedOut,
        error.BadResponse, error.UnsupportedEncoding, error.TooManyRedirects, error.HeadTooLarge, error.BodyTooLarge, error.InvalidUrl, error.InsecureUrl, error.InvalidHeader => error.BadAnswer,
        else => error.Offline,
    };
}

/// One piece as it was before it was packed. Null: damaged.
pub fn unpack(kind: u8, in: []const u8, out: []u8, room: *[max_piece]u8) ?[]const u8 {
    switch (kind) {
        0 => {
            if (in.len != out.len) return null;
            @memcpy(out, in);
        },
        1 => if ((lz4(in, out) orelse return null) != out.len) return null,
        2 => {
            const g = room[0..out.len];
            if ((lz4(in, g) orelse return null) != g.len) return null;
            // First all first bytes of the groups of four, then the second.
            var at: usize = 0;
            for (0..4) |k| {
                var i = k;
                while (i < out.len) : (i += 4) {
                    out[i] = g[at];
                    at += 1;
                }
            }
        },
        else => return null,
    }
    return out;
}

/// An LZ4 frame; how much came out.
pub fn lz4(in: []const u8, out: []u8) ?usize {
    if (in.len < 7 or std.mem.readInt(u32, in[0..4], .little) != 0x184D2204) return null;
    const flags = in[4];
    if (flags >> 6 != 1) return null;
    var at: usize = 6;
    if (flags & 8 != 0) at += 8;
    if (flags & 1 != 0) at += 4;
    at += 1; // the header's checksum
    var n: usize = 0;
    while (true) {
        if (at + 4 > in.len) return null;
        const word = std.mem.readInt(u32, in[at..][0..4], .little);
        at += 4;
        if (word == 0) return n;
        const size: usize = word & 0x7FFF_FFFF;
        if (size > in.len - at) return null;
        const block = in[at..][0..size];
        if (word >> 31 == 1) {
            if (size > out.len - n) return null;
            @memcpy(out[n..][0..size], block);
            n += size;
        } else n = lz4Block(block, out, n) orelse return null;
        at += size;
        if (flags & 16 != 0) at += 4;
        if (at > in.len) return null;
    }
}
fn lz4Block(in: []const u8, out: []u8, start: usize) ?usize {
    var at: usize = 0;
    var n = start;
    while (at < in.len) {
        const token = in[at];
        at += 1;
        const plain = longer(in, &at, token >> 4) orelse return null;
        if (plain > in.len - at or plain > out.len - n) return null;
        @memcpy(out[n..][0..plain], in[at..][0..plain]);
        at += plain;
        n += plain;
        if (at == in.len) return n;
        if (at + 2 > in.len) return null;
        const back: usize = std.mem.readInt(u16, in[at..][0..2], .little);
        at += 2;
        const len = (longer(in, &at, token & 15) orelse return null) + 4;
        if (back == 0 or back > n or len > out.len - n) return null;
        // (it may repeat what it is just writing)
        for (0..len) |i| out[n + i] = out[n + i - back];
        n += len;
    }
    return null;
}
fn longer(in: []const u8, at: *usize, first: u8) ?usize {
    var n: usize = first;
    if (first != 15) return n;
    while (true) {
        if (at.* == in.len) return null;
        const b = in[at.*];
        at.* += 1;
        n += b;
        if (b != 255) return n;
    }
}

test "LZ4 frames, and pieces grouped by fours" {
    // "abcabcabcabcX": three plain, nine from three back, one plain.
    const frame = "\x04\x22\x4d\x18\x60\x40\x82" ++ "\x08\x00\x00\x00" ++ "\x35abc\x03\x00\x10X" ++ "\x00\x00\x00\x00";
    var out: [13]u8 = undefined;
    try std.testing.expectEqual(13, lz4(frame, &out).?);
    try std.testing.expectEqualStrings("abcabcabcabcX", &out);
    for (0..frame.len) |n| try std.testing.expect(lz4(frame[0..n], &out) == null);
    var small: [12]u8 = undefined;
    try std.testing.expect(lz4(frame, &small) == null);
    // Six bytes: groups of 2, 2, 1, 1.
    const plain = "\x04\x22\x4d\x18\x60\x40\x82" ++ "\x06\x00\x00\x80" ++ "152634" ++ "\x00\x00\x00\x00";
    const S = struct {
        var room: [max_piece]u8 = undefined;
    };
    try std.testing.expectEqualStrings("123456", unpack(2, plain, out[0..6], &S.room).?);
    try std.testing.expect(unpack(3, plain, out[0..6], &S.room) == null);
}
test "a full piece that could not be packed is longer than it was" {
    const S = struct {
        var f: Fetch = .{};
        var plain: [max_piece]u8 = undefined;
        var block: [8 + 15 + max_piece]u8 = undefined;
        var got: [max_piece]u8 = undefined;
        var n: usize = 0;
        fn take(_: *anyopaque, bytes: []const u8) bool {
            @memcpy(got[n..][0..bytes.len], bytes);
            n += bytes.len;
            return true;
        }
    };
    for (&S.plain, 0..) |*b, i| b.* = @truncate(i *% 31 +% i / 251);
    // Its head, the head of the frame, one block as it is, the end.
    S.block[0] = 0;
    std.mem.writeInt(u24, S.block[1..4], max_piece + 15, .little);
    S.block[4] = 1;
    std.mem.writeInt(u24, S.block[5..8], max_piece, .little);
    @memcpy(S.block[8..15], "\x04\x22\x4d\x18\x60\x50\xfb");
    std.mem.writeInt(u32, S.block[15..19], max_piece | 0x8000_0000, .little);
    @memcpy(S.block[19..][0..max_piece], &S.plain);
    @memset(S.block[19 + max_piece ..], 0);
    S.f.take = .{ .ctx = &S.f, .on_data = S.take };
    S.f.to = 1;
    S.f.wanted = max_piece;
    // In two parts, as they may come.
    try std.testing.expect(Fetch.pieces(&S.f, S.block[0..70_000]));
    try std.testing.expect(!Fetch.pieces(&S.f, S.block[70_000..]));
    try std.testing.expect(S.f.finished and S.f.fault == null);
    try std.testing.expectEqualSlices(u8, &S.plain, S.got[0..S.n]);
}
test "the address for a pass, and both shapes of an answer" {
    var b: [300]u8 = undefined;
    try std.testing.expectEqualStrings("https://h.co/api/models/a/b/xet-read-token/main", Fetch.passUrl("https://h.co/a/b/resolve/main/", &b).?);
    try std.testing.expectEqualStrings("http://m/x/api/datasets/a/b/xet-read-token/1f", Fetch.passUrl("http://m/x/datasets/a/b/resolve/1f/", &b).?);
    const S = struct {
        var f: Fetch = .{};
    };
    const h = "0123456789abcdef" ** 4;
    var skip: u64 = 0;
    try std.testing.expectEqual(1, try S.f.read("{\"offset_into_first_range\":7,\"terms\":[{\"hash\":\"" ++ h ++ "\",\"unpacked_length\":9,\"range\":{\"start\":1,\"end\":4}}],\"xorbs\":{\"" ++ h ++ "\":[{\"url\":\"u\",\"ranges\":[{\"chunks\":{\"start\":0,\"end\":4},\"bytes\":{\"start\":5,\"end\":90}}]}]}}", &skip));
    try std.testing.expectEqual(7, skip);
    try std.testing.expectEqual(90, S.f.places[0].last);
    try std.testing.expectEqual(1, try S.f.read("{\"terms\":[{\"hash\":\"" ++ h ++ "\",\"unpacked_length\":9,\"range\":{\"start\":1,\"end\":4}}],\"fetch_info\":{\"" ++ h ++ "\":[{\"range\":{\"start\":1,\"end\":4},\"url\":\"u\",\"url_range\":{\"start\":2,\"end\":80}}]}}", &skip));
    try std.testing.expectEqual(80, S.f.places[0].last);
    try std.testing.expectError(error.BadAnswer, S.f.read("{\"terms\":[{\"hash\":\"x\"}]}", &skip));
}
