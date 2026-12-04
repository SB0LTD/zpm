//! A writer-owned sequence for a shared read-only view of mutable storage.
const std = @import("std");

pub const Epoch = extern struct {
    word: u64 = 0,
    const closed = std.math.maxInt(u64);

    /// Claim fresh pages before initializing data. Zero and odd epochs never
    /// authorize reads. A closed or already claimed map cannot be reopened.
    pub fn claim(self: *Epoch) bool {
        return @cmpxchgStrong(u64, &self.word, 0, 1, .acq_rel, .acquire) == null;
    }

    /// Caller must own the existing writer lock. Kernel reads that start
    /// here, or that raced with this transition, take the normal path.
    pub fn beginWrite(self: *Epoch) void {
        const known = @atomicLoad(u64, &self.word, .monotonic);
        if (known == closed) return;
        std.debug.assert(known != 0 and known & 1 == 0);
        _ = @atomicRmw(u64, &self.word, .Add, 1, .acq_rel);
    }

    /// Publish initialized data after startup, or the completed writer turn.
    pub fn publish(self: *Epoch) void {
        const known = @atomicLoad(u64, &self.word, .monotonic);
        if (known == closed) return;
        std.debug.assert(known & 1 == 1);
        @atomicStore(u64, &self.word, known + 1, .release);
    }

    pub fn close(self: *Epoch) void {
        @atomicStore(u64, &self.word, closed, .release);
    }

    pub fn observe(self: *const Epoch) ?u64 {
        const epoch = @atomicLoad(u64, &self.word, .acquire);
        return if (epoch == 0 or epoch & 1 != 0) null else epoch;
    }

    pub fn current(self: *const Epoch, captured: u64) bool {
        return self.observe() == captured;
    }
};

test "initialization, writes and shutdown revoke old shared snapshots" {
    const testing = std.testing;
    var epoch: Epoch = .{};
    try testing.expect(epoch.observe() == null);
    try testing.expect(epoch.claim());
    try testing.expect(!epoch.claim());
    try testing.expect(epoch.observe() == null);
    epoch.publish();
    const first = epoch.observe().?;
    try testing.expect(epoch.current(first));
    epoch.beginWrite();
    try testing.expect(!epoch.current(first));
    try testing.expect(epoch.observe() == null);
    epoch.publish();
    try testing.expect(!epoch.current(first));
    try testing.expect(epoch.current(first + 2));
    epoch.close();
    try testing.expect(epoch.observe() == null);
    try testing.expect(!epoch.claim());
}

test "publication fails closed at the sequence limit" {
    var epoch: Epoch = .{ .word = Epoch.closed - 1 };
    epoch.beginWrite();
    epoch.publish();
    try std.testing.expect(epoch.observe() == null);
}
