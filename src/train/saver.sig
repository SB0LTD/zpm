//! Writes a checkpoint on a thread of its own, from a copy, while the training
//! goes on. One at a time.
const std = @import("std");
const worker = @import("worker_thread");
const checkpoint = @import("checkpoint.sig");
const Memory = @import("memory.sig").Memory;

/// Stays where it is while `busy`.
pub const Saver = struct {
    /// Of the copy; given back as soon as it is written.
    memory: Memory = .{},
    thread: worker.Thread = .{},
    busy: bool = false,
    done: std.atomic.Value(bool) = .init(false),
    room: [4096]u8 = undefined,
    path: []const u8 = "",
    head: checkpoint.Head = .{ .fingerprint = 0 },
    loss: f64 = 0,
    parts: [][]const u8 = &.{},
    result: checkpoint.Error!u64 = 0,

    /// False: there is no memory (at most `limit`) for a copy, or no thread.
    pub fn start(s: *Saver, path: []const u8, head: checkpoint.Head, loss: f64, pieces: []const []const u8, limit: u64) bool {
        std.debug.assert(!s.busy);
        s.memory.limit = limit;
        s.begin(path, pieces) catch {
            s.memory.close();
            return false;
        };
        s.head = head;
        s.loss = loss;
        s.done.store(false, .monotonic);
        s.thread.start(work, s) catch {
            s.memory.close();
            return false;
        };
        s.busy = true;
        return true;
    }
    fn begin(s: *Saver, path: []const u8, pieces: []const []const u8) error{NotEnoughMemory}!void {
        @memcpy(s.room[0..path.len], path);
        s.path = s.room[0..path.len];
        var all: usize = 0;
        for (pieces) |p| all += p.len;
        s.parts = try s.memory.take([]const u8, pieces.len);
        const copy = try s.memory.take(u8, all);
        var at: usize = 0;
        for (pieces, s.parts) |p, *o| {
            @memcpy(copy[at..][0..p.len], p);
            o.* = copy[at..][0..p.len];
            at += p.len;
        }
    }
    fn work(raw: ?*anyopaque) void {
        const s: *Saver = @ptrCast(@alignCast(raw.?));
        s.result = checkpoint.write(s.path, s.head, s.parts);
        s.done.store(true, .release);
    }
    pub fn ready(s: *const Saver) bool {
        return s.busy and s.done.load(.acquire);
    }
    /// Waits for the end; the bytes that were written.
    pub fn finish(s: *Saver) checkpoint.Error!u64 {
        s.thread.join() catch return error.FolderProblem;
        s.busy = false;
        s.memory.close();
        return s.result;
    }
};

test "a checkpoint written beside the training is of the moment it began" {
    const t = std.testing;
    const files = @import("files.sig");
    const S = struct {
        var saver: Saver = .{};
        var w: [100_000]f32 = undefined;
        var back: [100_000]f32 = undefined;
    };
    const dir = "train-saver-test";
    if (files.exists(dir)) try files.removeFolder(dir);
    defer files.removeFolder(dir) catch {};
    for (&S.w, 0..) |*x, i| x.* = @floatFromInt(i);
    const none: []const u8 = &.{};
    const nothing: []u8 = &.{};
    const pieces = [_][]const u8{ std.mem.sliceAsBytes(&S.w), none };
    try t.expect(!S.saver.start(dir, .{ .fingerprint = 5 }, 0, &pieces, 1000) and !S.saver.busy);
    for (1..3) |step| {
        S.w[7] = @floatFromInt(step);
        try t.expect(S.saver.start(dir, .{ .fingerprint = 5, .step = step }, 0, &pieces, 64 << 20));
        S.w[7] = -1;
        try t.expect(try S.saver.finish() > 400_000 and !S.saver.busy and S.saver.memory.used == 0);
        const head = try checkpoint.load(dir, 5, &.{ std.mem.sliceAsBytes(&S.back), nothing });
        try t.expect(head.step == step and S.back[7] == @as(f32, @floatFromInt(step)) and S.back[99_999] == 99_999);
    }
    // What goes wrong on the disk is told at the end.
    try t.expect(S.saver.start(dir ++ "/none/1", .{ .fingerprint = 5 }, 0, &pieces, 64 << 20));
    if (S.saver.finish()) |_| return error.TestUnexpectedResult else |_| {}
}
