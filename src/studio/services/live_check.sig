//! Run by hand, never by a test step: a few anonymous requests to the real
//! Hub (metadata and one small file) to notice when the public API changes.
const std = @import("std");
const http = @import("http_stream.sig");
const hub = @import("hub.sig");
const text = @import("text.sig");
const hashing = @import("hashing.sig");
const sys = @import("sys.sig");

var ex: http.Exchange = .{};
var buffer: [8 * 1024 * 1024]u8 = undefined;
var store: [512 * 1024]u8 = undefined;
var rows: [8]hub.Repo = undefined;
var files: [512]hub.File = undefined;
var quants: [128]hub.Quant = undefined;
var groups: [512]u16 = undefined;
var card: [120_000]u8 = undefined;

const Check = struct {
    hash: hashing.Hasher,
    fn on(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *Check = @ptrCast(@alignCast(ctx));
        self.hash.update(bytes) catch return false;
        return true;
    }
};

pub fn main() !void {
    var arena: text.Arena = .{ .buf = &store };
    var c: hub.Client = .{ .exchange = &ex, .buffer = &buffer };
    var page: hub.Page = .{};
    var t = sys.monotonicMs();
    const found = c.search(.model, .{ .search = "Qwen3", .filters = &.{"gguf"}, .sort = .downloads, .limit = 4 }, &rows, &arena, &page) catch |err| {
        std.debug.print("search failed: {s} status {d} {s}\n", .{ @errorName(err), c.detail.status, c.detail.message() });
        return;
    };
    std.debug.print("search {d} ms, more={}\n", .{ sys.monotonicMs() - t, page.more() });
    for (found) |r| std.debug.print("  {s} dl={d} params={?d} ctx={?d} arch={s} gguf={}\n", .{ r.id, r.downloads, r.parameters, r.context_length, r.architecture, r.gguf });
    const next = try c.searchNext(rows[4..], &arena, &page);
    std.debug.print("  next page {d} rows, first {s}\n", .{ next.len, if (next.len > 0) next[0].id else "-" });

    const id = "ggml-org/tiny-llamas";
    const repo = try c.repo(.model, id, &arena);
    const list = try c.files(.model, id, repo.commit, &files, &arena);
    const q = try hub.groupQuants(list, &quants, &groups);
    std.debug.print("{s} commit {s}: {d} files, {d} gguf groups\n", .{ id, repo.commit, list.len, q.len });
    const shown = c.card(.model, id, repo.commit, &card) catch |err| blk: {
        std.debug.print("card: {s}\n", .{@errorName(err)});
        break :blk hub.Client.Card{ .text = "", .truncated = false };
    };
    std.debug.print("card {d} bytes\n", .{shown.text.len});

    // The smallest hashed file under 5 MB: crosses to the storage host.
    var best: ?hub.File = null;
    for (list) |f| {
        if (f.digest != .sha256 or f.size > 5_000_000) continue;
        if (best == null or f.size < best.?.size) best = f;
    }
    if (best) |f| {
        var url: [2048]u8 = undefined;
        var check: Check = .{ .hash = try .init(.sha256) };
        t = sys.monotonicMs();
        const r = try ex.run(.{ .url = try c.fileUrl(.model, id, repo.commit, f.path, &url) }, .{ .ctx = &check, .on_data = Check.on });
        var sum: [32]u8 = undefined;
        const good = std.mem.eql(u8, try check.hash.final(&sum), &f.digest.sha256);
        std.debug.print("file {s} {d}/{d} bytes, {d} redirects, {d} ms, hash good={}\n", .{ f.path, r.body_bytes, f.size, r.redirects, sys.monotonicMs() - t, good });
    }
    for ([_][]const u8{ "google/gemma-3-1b-it", "studio-check/this-does-not-exist" }) |gated| {
        if (c.repo(.model, gated, &arena)) |r| {
            std.debug.print("{s}: gate {s}\n", .{ gated, @tagName(r.gate) });
            _ = c.card(.model, gated, "main", &card) catch |err| std.debug.print("  card: {s} ({d}) {s}\n", .{ @errorName(err), c.detail.status, c.detail.message() });
        } else |err| std.debug.print("{s}: {s} ({d}) {s}\n", .{ gated, @errorName(err), c.detail.status, c.detail.message() });
    }
    c.token = "hf_invalidinvalidinvalid";
    _ = c.whoami(&arena) catch |err| std.debug.print("bad token: {s} ({d}) {s}\n", .{ @errorName(err), c.detail.status, c.detail.message() });
}
