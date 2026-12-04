//! Admission at a TCP stream boundary shared by the server and a local verdict.
//! A cursor belongs to one socket identity and starts before its first byte.
const std = @import("std");

pub const Cursor = extern struct {
    pub const armed: u64 = 1;
    const exhausted: u64 = std.math.maxInt(u64) - 1;

    // Upper 63 bits count ordinary bytes. Bit zero grants the verdict a
    // match at this boundary. Incrementing the count revokes it atomically.
    word: u64 = 0,

    pub fn observe(self: *const Cursor) u64 {
        return @atomicLoad(u64, &self.word, .acquire);
    }

    /// Invoked before forwarding any original bytes, including an incomplete
    /// frame. A later local reply cannot bypass this slice of the stream.
    pub fn forward(self: *Cursor, bytes: u64) void {
        var previous = self.observe();
        while (true) {
            const offset = previous & ~armed;
            const next = if (bytes > (exhausted - offset) / 2) exhausted else offset + 2 * bytes;
            previous = @cmpxchgWeak(u64, &self.word, previous, next, .acq_rel, .acquire) orelse return;
        }
    }

    /// After authenticating and draining the ordinary stream, the owning
    /// server publishes an immutable descriptor and arms this exact position.
    /// A descriptor may be armed only once per position, eliminating an ABA
    /// when another path disarms it without forwarding more bytes.
    pub fn activate(self: *Cursor, consumed: u64, last_activation: *u64) bool {
        if (consumed <= last_activation.* or consumed >= exhausted / 2) return false;
        const offset = consumed * 2;
        if (@cmpxchgStrong(u64, &self.word, offset, offset | armed, .release, .monotonic) != null)
            return false;
        last_activation.* = consumed;
        return true;
    }

    pub fn revoke(self: *Cursor) void {
        _ = @atomicRmw(u64, &self.word, .And, ~armed, .acq_rel);
    }

    pub fn unchanged(self: *const Cursor, ticket: u64) bool {
        return ticket & armed != 0 and self.observe() == ticket;
    }
};

test "ordinary bytes and arm state advance together" {
    const testing = std.testing;
    var cursor: Cursor = .{};
    var last: u64 = 0;
    try testing.expect(!cursor.activate(0, &last));
    cursor.forward(24);
    try testing.expect(!cursor.activate(23, &last));
    try testing.expect(cursor.activate(24, &last));
    const old_ticket = cursor.observe();
    try testing.expect(cursor.unchanged(old_ticket));
    cursor.forward(1);
    try testing.expect(!cursor.unchanged(old_ticket));
    try testing.expect(!cursor.activate(24, &last));
    try testing.expect(cursor.activate(25, &last));
    cursor.revoke();
    try testing.expect(!cursor.activate(25, &last));
    cursor.forward(9);
    try testing.expect(cursor.activate(34, &last));
}

test "a revoked descriptor cannot be restored by a stalled server" {
    const testing = std.testing;
    var cursor: Cursor = .{};
    var last: u64 = 0;
    cursor.forward(3);
    const decoded: u64 = 3;
    cursor.forward(5);
    try testing.expect(!cursor.activate(decoded, &last));
    try testing.expectEqual(@as(u64, 16), cursor.observe());
    try testing.expect(cursor.activate(8, &last));
    cursor.forward(std.math.maxInt(u64));
    try testing.expectEqual(Cursor.exhausted, cursor.observe());
    cursor.forward(1);
    try testing.expectEqual(Cursor.exhausted, cursor.observe());
    try testing.expect(!cursor.activate(Cursor.exhausted / 2, &last));
}
