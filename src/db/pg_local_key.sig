//! Exact wire signature for a validated PostgreSQL binary key exchange.
//! The session and store must admit execution separately from matching.
const std = @import("std");

pub const Request = extern struct {
    // An optimization budget. Larger frames keep the ordinary PostgreSQL path.
    pub const max_bytes = 128;

    bytes: [max_bytes]u8 = @splat(0),
    len: u8,
    key_offset: u8,
    key_bytes: u8,

    /// Capture a frame and its parser-identified binary integer parameter.
    /// The key's bytes are the only part that subsequent requests may change.
    pub fn capture(frame: []const u8, key: []const u8) ?Request {
        if (frame.len > max_bytes or (key.len != 2 and key.len != 4 and key.len != 8)) return null;
        const start = @intFromPtr(frame.ptr);
        const argument = @intFromPtr(key.ptr);
        if (argument < start or argument - start > frame.len) return null;
        const offset = argument - start;
        if (key.len > frame.len - offset) return null;
        var result: Request = .{
            .len = @intCast(frame.len),
            .key_offset = @intCast(offset),
            .key_bytes = @intCast(key.len),
        };
        @memcpy(result.bytes[0..frame.len], frame);
        @memset(result.bytes[offset .. offset + key.len], 0);
        return result;
    }

    pub fn match(self: *const Request, frame: []const u8) ?i64 {
        if (frame.len != self.len or self.len > self.bytes.len or self.key_offset > self.len or
            self.key_bytes > self.len - self.key_offset) return null;
        const start = self.key_offset;
        const end = @as(usize, start) + self.key_bytes;
        if (!std.mem.eql(u8, frame[0..start], self.bytes[0..start]) or
            !std.mem.eql(u8, frame[end..], self.bytes[end..self.len])) return null;
        return switch (self.key_bytes) {
            2 => std.mem.readInt(i16, frame[start..][0..2], .big),
            4 => std.mem.readInt(i32, frame[start..][0..4], .big),
            8 => std.mem.readInt(i64, frame[start..][0..8], .big),
            else => null,
        };
    }
};

/// A server-owned publication slot for a narrow canonical lookup. The
/// transport must additionally verify its own connection identity and
/// ordinary-byte cursor. Capture does not arm a socket.
pub fn CanonicalInt32(comptime Layout: type) type {
    return extern struct {
        const Self = @This();
        sequence: u64 = 0,
        plan: Plan = std.mem.zeroes(Plan),

        pub const Plan = extern struct {
            arena_epoch: u64,
            snapshot: u64,
            backend_cookie: u64,
            consumed: u64,
            peer_port: u32,
            key_offset: u32,
            key_present_byte: u32,
            key_present_mask: u32,
            output_offset: u32,
            output_present_byte: u32,
            output_present_mask: u32,
            request: Request,
            layout: Layout,
        };

        pub fn clear(self: *Self) void {
            const before = @atomicLoad(u64, &self.sequence, .monotonic);
            if (before == 0 or before == std.math.maxInt(u64)) return;
            _ = @atomicRmw(u64, &self.sequence, .Or, 1, .acq_rel);
        }

        pub fn publish(self: *Self, plan: Plan) void {
            const current = @atomicLoad(u64, &self.sequence, .monotonic);
            const odd = current | 1;
            if (odd == std.math.maxInt(u64)) {
                self.clear();
                return;
            }
            _ = @atomicRmw(u64, &self.sequence, .Or, 1, .acq_rel);
            self.plan = plan;
            @atomicStore(u64, &self.sequence, odd + 1, .release);
        }
    };
}

/// BindComplete, a one-column binary int4 DataRow, SELECT 1 and idle
/// ReadyForQuery. Any additional message must go through the reactor.
pub fn int32Response(bytes: []const u8) bool {
    const prefix = "2\x00\x00\x00\x04D\x00\x00\x00\x0e\x00\x01\x00\x00\x00\x04";
    const suffix = "C\x00\x00\x00\x0dSELECT 1\x00Z\x00\x00\x00\x05I";
    if (bytes.len != prefix.len + 4 + suffix.len) return false;
    return std.mem.eql(u8, prefix, bytes[0..prefix.len]) and
        std.mem.eql(u8, suffix, bytes[prefix.len + 4 ..]);
}

test "an int4 reply cannot hide a notice or a transaction status" {
    const testing = std.testing;
    const idle = "2\x00\x00\x00\x04D\x00\x00\x00\x0e\x00\x01\x00\x00\x00\x04\xff\xff\xff\xecC\x00\x00\x00\x0dSELECT 1\x00Z\x00\x00\x00\x05I";
    try testing.expect(int32Response(idle));
    try testing.expect(!int32Response("N\x00\x00\x00\x04" ++ idle));
    try testing.expect(!int32Response(idle[0 .. idle.len - 1] ++ "T"));
}

test "exact wire guard rejects every nonparameter mutation" {
    const testing = std.testing;
    const sample = "B\x00\x00\x00\x19\x00S_1\x00\x00\x01\x00\x01\x00\x01\x00\x00\x00\x04\x00\x00\x00\x17\x00\x00E\x00\x00\x00\x09\x00\x00\x00\x00\x00S\x00\x00\x00\x04";
    const request = Request.capture(sample, sample[20..24]) orelse return error.MissingRequest;
    try testing.expectEqual(@as(?i64, 23), request.match(sample));
    for (sample, 0..) |value, index| {
        var modified = sample.*;
        modified[index] = value ^ 0x80;
        if (index >= 20 and index < 24) {
            try testing.expect(request.match(&modified) != null);
        } else {
            try testing.expectEqual(@as(?i64, null), request.match(&modified));
        }
    }
    try testing.expectEqual(@as(?i64, null), request.match(sample[0 .. sample.len - 1]));
    try testing.expectEqual(@as(?i64, null), request.match(sample ++ "S\x00\x00\x00\x04"));
}

test "wire guards retain signed values at each PostgreSQL integer width" {
    const testing = std.testing;
    inline for (.{ i16, i32, i64 }) |Int| {
        const len = @sizeOf(Int);
        var frame: [len + 2]u8 = @splat(0);
        frame[0] = 'B';
        frame[len + 1] = 'S';
        std.mem.writeInt(Int, frame[1..][0..len], std.math.minInt(Int), .big);
        const request = Request.capture(&frame, frame[1..][0..len]) orelse return error.MissingRequest;
        try testing.expectEqual(@as(?i64, std.math.minInt(Int)), request.match(&frame));
        std.mem.writeInt(Int, frame[1..][0..len], std.math.maxInt(Int), .big);
        try testing.expectEqual(@as(?i64, std.math.maxInt(Int)), request.match(&frame));
    }
}
