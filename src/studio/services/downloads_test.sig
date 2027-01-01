const std = @import("std");
const testing = std.testing;
const downloads = @import("downloads.sig");
const store = @import("store.sig");
const sys = @import("sys.sig");
const worker = @import("worker_thread");
const secrets = @import("secrets.sig");
const support = @import("test_support.sig");

const St = store.Store(.{ .entries = 256, .messages = 8 });
const M = downloads.Manager(.{ .jobs = 16, .files = 32, .workers = 3 }, St);
var db: St = .{};
var manager: M = .{};
var server: support.Server = .{};
var temp: support.Temp = .{};
var body: [3_300_000]u8 = undefined;
var check: [3_300_001]u8 = undefined;
var sha: [32]u8 = undefined;
var git: [20]u8 = undefined;

const Mode = enum { honest, slow, truncate, wrong_range, wrong_total, ignore_range, corrupt, too_long, too_short, busy, needs_token, stall };
var mode: Mode = .honest;
/// Body bytes requested from the honest offset on, over all requests.
var served = std.atomic.Value(u64).init(0);
var lowest = std.atomic.Value(u64).init(0);
var requests = std.atomic.Value(u32).init(0);

fn handler(_: *support.Server, c: *support.Conn) void {
    const n = requests.fetchAdd(1, .acq_rel);
    const to = c.target();
    asked_len = @min(to.len, asked.len);
    @memcpy(asked[0..asked_len], to[0..asked_len]);
    const at: usize = @intCast(c.rangeStart() orelse 0);
    lowest.store(at, .release);
    const left = body[at..];
    switch (mode) {
        .honest => {
            _ = served.fetchAdd(left.len, .acq_rel);
            c.file(&body);
        },
        .slow, .stall => {
            start(c, at, body.len);
            var i: usize = 0;
            while (i < left.len) : (i += 60_000) {
                if (mode == .stall and i >= 600_000) return worker.sleepMicroseconds(900_000);
                c.stream.writeAll(left[i..@min(left.len, i + 60_000)]) catch return;
                worker.sleepMicroseconds(10_000);
            }
        },
        // Every connection dies after 900 KB.
        .truncate => {
            start(c, at, body.len);
            c.send(left[0..@min(left.len, 900_000)]);
        },
        .wrong_range => if (at == 0) {
            start(c, at, body.len);
            c.send(left[0..1_500_000]);
        } else {
            c.print("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\n\r\n", .{ at - 1, body.len - 1, body.len, body.len - at + 1 });
            c.send(body[at - 1 ..]);
        },
        .wrong_total => {
            start(c, at, body.len + 1);
        },
        .ignore_range => if (n == 0) {
            start(c, 0, body.len);
            c.send(body[0..1_500_000]);
        } else c.ok(&body),
        .corrupt => {
            start(c, at, body.len);
            c.send(left[0 .. left.len - 1]);
            c.send(&.{left[left.len - 1] ^ 1});
        },
        .too_long => {
            c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
            c.print("{x}\r\n", .{body.len + 1});
            c.send(&body);
            c.send("x\r\n0\r\n\r\n");
        },
        .too_short => {
            c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nabcde\r\n0\r\n\r\n");
        },
        .busy => if (n < 2) c.send("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n") else c.file(&body),
        .needs_token => if (std.mem.eql(u8, c.header("authorization") orelse "", "Bearer hf_testtoken")) c.file(&body) else c.send("HTTP/1.1 401 No\r\nContent-Length: 0\r\n\r\n"),
    }
}
fn start(c: *support.Conn, at: usize, total: usize) void {
    if (at == 0) return c.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{total});
    c.print("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {d}-{d}/{d}\r\nContent-Length: {d}\r\n\r\n", .{ at, total - 1, total, total - at });
}
fn giveToken(_: ?*anyopaque, out: *secrets.Secret) bool {
    const token = "hf_testtoken";
    @memcpy(out.buf[0..token.len], token);
    out.len = token.len;
    return true;
}

/// The path the server was asked for last.
var asked: [200]u8 = undefined;
var asked_len: usize = 0;

const quick: downloads.Options = .{ .backoff_ms = 10, .backoff_max_ms = 40, .attempts = 4, .reserve = 1 << 20, .idle_ms = 400, .token_fn = giveToken };

fn setUp(m: Mode) !void {
    try temp.init();
    support.fill(&body, 77);
    std.crypto.hash.sha2.Sha256.hash(&body, &sha, .{});
    var h = std.crypto.hash.Sha1.init(.{});
    h.update("blob 3300000\x00");
    h.update(&body);
    h.final(&git);
    reset(m);
    try server.start(handler, null);
    _ = try db.open(temp.path());
    try manager.open(&db, quick);
}
fn tearDown() void {
    manager.close();
    db.close();
    server.finish();
    temp.deinit();
}
fn reset(m: Mode) void {
    mode = m;
    served.store(0, .release);
    requests.store(0, .release);
}
fn restart() !void {
    manager.close();
    db.close();
    _ = try db.open(temp.path());
    try manager.open(&db, quick);
}

fn addOne(name: []const u8, digest: downloads.Digest) !u64 {
    return addOptions(name, digest, false, false);
}
fn addOptions(name: []const u8, digest: downloads.Digest, authorize: bool, replace: bool) !u64 {
    var url: [64]u8 = undefined;
    var dir: [sys.path_max]u8 = undefined;
    return manager.add(.{
        .url_prefix = server.url(&url, "/o/r/resolve/main/"),
        .folder = temp.sub(&dir, "models"),
        .label = name,
        .authorize = authorize,
        .replace = replace,
        .files = &.{.{ .path = name, .size = body.len, .digest = digest }},
    }, null);
}
fn await(id: u64, want: downloads.State) !downloads.Snapshot {
    const until = sys.monotonicMs() + 15_000;
    var last: u64 = 0;
    while (sys.monotonicMs() < until) {
        const s = manager.get(id) orelse return error.JobGone;
        try testing.expect(s.percent < 100 or s.state == .done);
        if (s.state == want) return s;
        if (s.state == .failed or s.state == .done) {
            std.debug.print("wanted {t}, is {t} ({t})\n", .{ want, s.state, s.failure });
            return error.WrongEnd;
        }
        last = s.bytes_done;
        worker.sleepMicroseconds(3_000);
    }
    return error.TooSlow;
}
fn awaitBytes(id: u64, bytes: u64) !void {
    const until = sys.monotonicMs() + 15_000;
    while (sys.monotonicMs() < until) {
        if (manager.get(id).?.bytes_done >= bytes) return;
        worker.sleepMicroseconds(2_000);
    }
    return error.TooSlow;
}
fn onDisk(name: []const u8, out: []u8) []const u8 {
    var rel: [300]u8 = undefined;
    return temp.sub(out, std.fmt.bufPrint(&rel, "models\\{s}", .{name}) catch unreachable);
}
fn has(name: []const u8) bool {
    var pb: [sys.path_max]u8 = undefined;
    return sys.exists(onDisk(name, &pb));
}
fn expectWhole(name: []const u8) !void {
    var pb: [sys.path_max]u8 = undefined;
    try testing.expectEqualSlices(u8, &body, try sys.readFile(onDisk(name, &pb), &check));
    var part: [300]u8 = undefined;
    try testing.expect(!has(try std.fmt.bufPrint(&part, "{s}.part", .{name})));
    try testing.expect(!has(try std.fmt.bufPrint(&part, "{s}.part.idx", .{name})));
}

test "downloads: names that would leave the folder" {
    for ([_][]const u8{ "a.gguf", "UD-Q4/m-00001-of-00002.gguf", "caf\u{e9}/x y.bin", ".gitattributes", "comet.bin", "a..b" }) |p| try testing.expect(downloads.safePath(p));
    for ([_][]const u8{ "", "/a", "a/", "a//b", "..", "../a", "a/../b", ".", "a/./b", "a\\b", "C:a", "C:/a", "a:stream", "a.", "a ", " a", "nul", "NUL.gguf", "x/con", "Com1.bin", "lpt9", "com\u{b9}", "a\x00b", "a\nb", "a?", "a*", "a|b", "a<b", "a\"b", "x.part", "x.PART.idx", "\xff", "a" ** 241, "nul .txt" }) |p| {
        testing.expect(!downloads.safePath(p)) catch |err| {
            std.debug.print("admitted: {s}\n", .{p});
            return err;
        };
    }
}

test "downloads: honest server, several files, guards" {
    try setUp(.honest);
    defer tearDown();
    var url: [64]u8 = undefined;
    var dir: [sys.path_max]u8 = undefined;
    const files = [_]downloads.FileSpec{ .{ .path = "a/one.gguf", .size = body.len, .digest = .{ .sha256 = sha } }, .{ .path = "two.bin", .size = body.len, .digest = .{ .git_sha1 = git } }, .{ .path = "three.bin", .size = body.len } };
    var spec: downloads.JobSpec = .{ .url_prefix = server.url(&url, "/x/"), .folder = temp.sub(&dir, "models"), .label = "L", .tag = "T", .files = &files };
    const id = try manager.add(spec, null);
    const s = try await(id, .done);
    try testing.expectEqual(@as(u32, 3), s.files_done);
    try testing.expect(s.percent == 100 and s.size_only and s.bytes_done == 3 * body.len);
    try expectWhole("a\\one.gguf");
    try expectWhole("two.bin");
    try expectWhole("three.bin");
    // Again: everything is there, nothing is fetched.
    reset(.honest);
    const again = try manager.add(spec, null);
    _ = try await(again, .done);
    try testing.expectEqual(@as(u32, 0), requests.load(.acquire));
    try manager.remove(again);
    try testing.expect(manager.get(again) == null);
    try testing.expectError(error.NotFound, manager.pause(again));
    // Guards.
    spec.files = &.{ files[0], .{ .path = "A/ONE.gguf", .size = 1 } };
    try testing.expectError(error.DuplicateFile, manager.add(spec, null));
    spec.files = &.{.{ .path = "../x", .size = 1 }};
    try testing.expectError(error.UnsafePath, manager.add(spec, null));
    var space: downloads.Space = .{};
    spec.files = &.{.{ .path = "huge", .size = 1 << 60 }};
    try testing.expectError(error.NotEnoughSpace, manager.add(spec, &space));
    try testing.expect(space.needed > 1 << 60 and space.free > 0);
    mode = .slow;
    const slow = try addOne("s.bin", .{ .sha256 = sha });
    try testing.expectError(error.AlreadyQueued, addOne("S.bin", .none));
    try testing.expectError(error.WrongState, manager.remove(slow));
    try testing.expect(manager.touches(temp.path()) and !manager.touches("C:\\elsewhere"));
    try awaitBytes(slow, 100_000);
    try manager.cancel(slow, true);
    _ = try await(slow, .cancelled);
    try testing.expect(!has("s.bin") and !has("s.bin.part") and !has("s.bin.part.idx"));
}

test "downloads: pause, resume, restart, damaged partial files" {
    try setUp(.slow);
    defer tearDown();
    const id = try addOne("m.gguf", .{ .sha256 = sha });
    try awaitBytes(id, 1_400_000);
    try manager.pause(id);
    const paused = try await(id, .paused);
    try testing.expect(paused.bytes_done >= 1_400_000 and !has("m.gguf") and has("m.gguf.part"));
    // A restart knows the job, still paused, with its progress.
    try restart();
    try testing.expectEqual(paused.bytes_done, (try await(id, .paused)).bytes_done);
    // It remembers its way, whatever is set by now.
    try testing.expectEqual(downloads.Method.https, manager.get(id).?.method.?);
    manager.setMethod(.automatic);
    reset(.slow);
    try manager.unpause(id);
    try awaitBytes(id, paused.bytes_done + 300_000);
    try testing.expectEqual(paused.bytes_done, lowest.load(.acquire));
    // Closing in the middle and opening again goes on by itself.
    manager.close();
    var pb: [sys.path_max]u8 = undefined;
    const held = (try sys.stat(onDisk("m.gguf.part", &pb))).size;
    db.close();
    _ = try db.open(temp.path());
    reset(.honest);
    try manager.open(&db, quick);
    _ = try await(id, .done);
    try expectWhole("m.gguf");
    try testing.expectEqual(body.len - held, served.load(.acquire));
    // Finished is remembered.
    try restart();
    try testing.expectEqual(downloads.State.done, manager.get(id).?.state);

    // Damage of every kind to the parts; the result is always right, and
    // only what is damaged is fetched again.
    mode = .truncate;
    var idx: [400]u8 = undefined;
    const id2 = try addOne("n.gguf", .{ .sha256 = sha });
    try awaitBytes(id2, 2_000_000);
    try manager.pause(id2);
    _ = try await(id2, .paused);
    const whole = try sys.readFile(onDisk("n.gguf.part", &pb), &check);
    const have = whole.len;
    const index = try sys.readFile(onDisk("n.gguf.part.idx", &pb), &idx);
    // Start of each piece, from the index itself.
    var starts: [16]u64 = undefined;
    var pieces: usize = 0;
    var sum: u64 = 0;
    while (96 + pieces * 16 < index.len) : (pieces += 1) {
        starts[pieces] = sum;
        sum += std.mem.readInt(u32, index[96 + pieces * 16 ..][0..4], .little);
    }
    starts[pieces] = sum;
    try testing.expectEqual(have, sum);
    const copy = struct {
        var part: [3_300_000]u8 = undefined;
    };
    @memcpy(copy.part[0..have], whole);
    const Damage = union(enum) { part_byte: usize, part_len: usize, index_byte: usize, index_len: usize, no_index };
    const last = starts[pieces - 1];
    const cases = [_]struct { Damage, u64 }{
        .{ .{ .part_byte = 0 }, 0 },
        .{ .{ .part_byte = @intCast(starts[1]) }, starts[1] },
        .{ .{ .part_byte = @intCast(starts[1] - 1) }, 0 },
        .{ .{ .part_byte = have - 1 }, last },
        .{ .{ .part_len = have - 1 }, last },
        .{ .{ .part_len = @intCast(last) }, last },
        .{ .{ .part_len = 0 }, 0 },
        .{ .{ .index_byte = 0 }, 0 },
        .{ .{ .index_byte = 95 }, 0 },
        .{ .{ .index_byte = 96 }, 0 },
        .{ .{ .index_byte = 96 + 16 + 5 }, starts[1] },
        .{ .{ .index_len = index.len - 1 }, last },
        .{ .{ .index_len = 95 }, 0 },
        .{ .{ .index_len = index.len }, have },
        .{ .no_index, 0 },
    };
    var job = id2;
    var first = true;
    for (cases) |c| {
        manager.close();
        var part_len = have;
        var index_len = index.len;
        var b: [sys.path_max]u8 = undefined;
        switch (c[0]) {
            .part_byte => |i| copy.part[i] ^= 1,
            .part_len => |n| part_len = n,
            .index_byte => |i| index[i] ^= 1,
            .index_len => |n| index_len = n,
            .no_index => {},
        }
        sys.removeFile(onDisk("n.gguf", &b)) catch {};
        try support.overwrite(onDisk("n.gguf.part", &b), copy.part[0..part_len]);
        if (c[0] == .no_index) try sys.removeFile(onDisk("n.gguf.part.idx", &b)) else try support.overwrite(onDisk("n.gguf.part.idx", &b), index[0..index_len]);
        switch (c[0]) {
            .part_byte => |i| copy.part[i] ^= 1,
            .index_byte => |i| index[i] ^= 1,
            else => {},
        }
        reset(.honest);
        try manager.open(&db, quick);
        if (first) {
            try manager.unpause(job);
        } else {
            try manager.remove(job);
            job = try addOne("n.gguf", .{ .sha256 = sha });
        }
        first = false;
        _ = try await(job, .done);
        try expectWhole("n.gguf");
        try testing.expectEqual(body.len - c[1], served.load(.acquire));
    }
}

test "downloads: another way of fetching, going on or anew" {
    try setUp(.slow);
    defer tearDown();
    const id = try addOne("w.gguf", .{ .sha256 = sha });
    try awaitBytes(id, 1_200_000);
    try testing.expectError(error.WrongState, manager.goOn(id, false, true));
    try manager.pause(id);
    const paused = try await(id, .paused);
    manager.setMethod(.automatic);
    reset(.slow);
    try manager.goOn(id, false, false);
    try awaitBytes(id, paused.bytes_done + 200_000);
    try testing.expectEqual(downloads.Method.automatic, manager.get(id).?.method.?);
    try manager.pause(id);
    _ = try await(id, .paused);
    manager.setMethod(.https);
    reset(.honest);
    try manager.goOn(id, false, true);
    _ = try await(id, .done);
    try testing.expectEqual(@as(u64, body.len), served.load(.acquire));
    try expectWhole("w.gguf");
}

test "downloads: servers that cut off, lie or are busy" {
    try setUp(.truncate);
    defer tearDown();
    _ = try await(try addOne("cut", .{ .sha256 = sha }), .done);
    try expectWhole("cut");
    try testing.expectEqual(@as(u32, 4), requests.load(.acquire));
    reset(.ignore_range);
    _ = try await(try addOne("ignore", .{ .sha256 = sha }), .done);
    try expectWhole("ignore");
    reset(.busy);
    _ = try await(try addOne("busy", .none), .done);
    try expectWhole("busy");
    reset(.needs_token);
    _ = try await(try addOptions("auth", .none, true, false), .done);
    // Silence: every try brings something, so it gets there.
    reset(.stall);
    _ = try await(try addOne("stall", .{ .sha256 = sha }), .done);
    try expectWhole("stall");

    const Bad = struct { Mode, downloads.Failure };
    for ([_]Bad{
        .{ .wrong_range, .bad_answer },
        .{ .wrong_total, .file_changed },
        .{ .corrupt, .checksum },
        .{ .too_long, .file_changed },
        .{ .too_short, .offline },
        .{ .needs_token, .needs_token },
    }) |bad| {
        reset(bad[0]);
        const id = try addOne(@tagName(bad[0]), .{ .sha256 = sha });
        const s = try await(id, .failed);
        try testing.expectEqual(bad[1], s.failure);
        try testing.expect(!has(@tagName(bad[0])));
        // The same job, once the server behaves.
        reset(.honest);
        try manager.unpause(id);
        _ = try await(id, .done);
        try expectWhole(@tagName(bad[0]));
    }
}

test "downloads: existing files, replacing, shared files, speed limit" {
    try setUp(.honest);
    defer tearDown();
    try temp.write("models\\old.gguf", "older contents");
    const id = try addOne("old.gguf", .{ .sha256 = sha });
    try testing.expectEqual(downloads.Failure.file_exists, (try await(id, .failed)).failure);
    var pb: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings("older contents", try sys.readFile(onDisk("old.gguf", &pb), &check));
    try manager.remove(id);
    // While the new version arrives the old one stays; a damaged new version
    // never takes its place.
    reset(.corrupt);
    const id2 = try addOptions("old.gguf", .{ .sha256 = sha }, false, true);
    _ = try await(id2, .failed);
    try testing.expectEqualStrings("older contents", try sys.readFile(onDisk("old.gguf", &pb), &check));
    reset(.honest);
    try manager.unpause(id2);
    _ = try await(id2, .done);
    try expectWhole("old.gguf");
    // A file that gets another name here; the name is known after a restart.
    reset(.slow);
    {
        var address: [64]u8 = undefined;
        var folder: [sys.path_max]u8 = undefined;
        var one: downloads.JobSpec = .{ .url_prefix = server.url(&address, "/x/"), .folder = temp.sub(&folder, "models"), .from = "vae/its name.bin", .files = &.{.{ .path = "own.bin", .size = body.len, .digest = .{ .sha256 = sha } }} };
        const named = try manager.add(one, null);
        try restart();
        _ = try await(named, .done);
        try expectWhole("own.bin");
        try testing.expect(std.mem.endsWith(u8, asked[0..asked_len], "/x/vae/its%20name.bin"));
        one.from = "../x";
        try testing.expectError(error.UnsafePath, manager.add(one, null));
    }
    // Two jobs with a file in common fetch it once.
    reset(.slow);
    var url: [64]u8 = undefined;
    var dir: [sys.path_max]u8 = undefined;
    var ids: [2]u64 = undefined;
    for (&ids, [_][]const u8{ "q4", "q8" }) |*i, name| i.* = try manager.add(.{ .url_prefix = server.url(&url, "/x/"), .folder = temp.sub(&dir, "models"), .files = &.{ .{ .path = "mmproj", .size = body.len, .digest = .{ .sha256 = sha } }, .{ .path = name, .size = body.len, .digest = .{ .sha256 = sha } } } }, null);
    for (ids) |i| _ = try await(i, .done);
    try testing.expectEqual(@as(u32, 3), requests.load(.acquire));
    var rows: [8]downloads.Snapshot = undefined;
    const all = manager.list(&rows);
    try testing.expectEqual(ids[1], all[all.len - 1].id);
    // 3.3 MB at 3 MB/s takes a second and shows a speed near that.
    reset(.honest);
    manager.setSpeedLimit(3_000_000);
    const t0 = sys.monotonicMs();
    const lim = try addOne("limited", .none);
    var seen: u64 = 0;
    while (manager.get(lim).?.state != .done and sys.monotonicMs() - t0 < 10_000) {
        seen = @max(seen, manager.get(lim).?.speed);
        worker.sleepMicroseconds(5000);
    }
    const took = sys.monotonicMs() - t0;
    // (a shared Mac sleeps longer than asked, which makes it slower only)
    const mac = @import("builtin").os.tag == .macos;
    try testing.expect(took > 900 and took < @as(u64, if (mac) 9000 else 4000));
    errdefer std.debug.print("{d} bytes a second seen, done in {d} ms\n", .{ seen, took });
    try testing.expect(seen > @as(u64, if (mac) 300_000 else 1_500_000) and seen < 5_000_000);
}
