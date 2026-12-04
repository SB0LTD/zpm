//! Exact wire signature for a validated PostgreSQL binary key exchange.
//! The session and store must admit execution separately from matching.
const std = @import("std");

pub const columns_max = 8;
pub const reply_max = 256;
pub const bind_complete = "2\x00\x00\x00\x04";
pub const select_ready = "C\x00\x00\x00\x0dSELECT 1\x00Z\x00\x00\x00\x05I";

/// Private per-CPU handoff between the non-sleeping socket programs.
pub const KernelRead = extern struct {
    pub const Text = extern struct { from: u32, to: u32, length: u32 };
    cookie: u64,
    ticket: u64,
    sequence: u64,
    key: u32,
    length: u32,
    reply: [reply_max]u8,
    row: u64,
    epoch: u64,
    text_count: u32,
    next_text: u32,
    text: [columns_max]Text,
};

/// One bounded canonical column. Width zero selects inline text with a
/// length prefix. Integers are stored little-endian and sent big-endian.
pub const Column = extern struct {
    offset: u32 = 0,
    bitmap_byte: u32 = 0,
    bitmap_mask: u32 = 0,
    width: u32 = 0,
    text_prefix: u32 = 0,
    text_capacity: u32 = 0,
};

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
pub fn CanonicalProjection(comptime Layout: type) type {
    const PlanRecord = extern struct {
        arena_epoch: u64,
        snapshot: u64,
        backend_cookie: u64,
        consumed: u64,
        peer_port: u32,
        column_count: u32,
        key: Column,
        request: Request,
        layout: Layout,
        columns: [columns_max]Column,
    };
    return extern struct {
        const Self = @This();
        pub const Plan = PlanRecord;
        pub const slot_bytes = 512;
        sequence: u64 = 0,
        plan: Plan = std.mem.zeroes(Plan),
        padding: [slot_bytes - @sizeOf(u64) - @sizeOf(Plan)]u8 = @splat(0),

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

/// BindComplete, one DataRow, SELECT 1 and idle
/// ReadyForQuery. Any additional message must go through the reactor.
pub fn canonicalResponse(bytes: []const u8, columns: []const Column) bool {
    if (columns.len == 0 or columns.len > columns_max or bytes.len > reply_max or
        bytes.len < bind_complete.len + 7 + select_ready.len) return false;
    if (!std.mem.eql(u8, bind_complete, bytes[0..bind_complete.len])) return false;
    const end = bytes.len - select_ready.len;
    if (!std.mem.eql(u8, select_ready, bytes[end..])) return false;
    const row = bytes[bind_complete.len..end];
    if (row[0] != 'D' or std.mem.readInt(u32, row[1..5], .big) != row.len - 1 or
        std.mem.readInt(u16, row[5..7], .big) != columns.len) return false;
    var offset: usize = 7;
    for (columns) |field| {
        if (row.len - offset < 4) return false;
        const length = std.mem.readInt(u32, row[offset..][0..4], .big);
        offset += 4;
        if (length == std.math.maxInt(u32)) continue;
        if (length > row.len - offset) return false;
        if (field.width == 0) {
            if (length > field.text_capacity) return false;
        } else if (length != field.width) return false;
        offset += length;
    }
    return offset == row.len;
}

test "a canonical reply cannot hide a notice or a transaction status" {
    const testing = std.testing;
    const idle = "2\x00\x00\x00\x04D\x00\x00\x00\x0e\x00\x01\x00\x00\x00\x04\xff\xff\xff\xecC\x00\x00\x00\x0dSELECT 1\x00Z\x00\x00\x00\x05I";
    const fields = &[_]Column{.{ .width = 4 }};
    try testing.expect(canonicalResponse(idle, fields));
    try testing.expect(!canonicalResponse("N\x00\x00\x00\x04" ++ idle, fields));
    try testing.expect(!canonicalResponse(idle[0 .. idle.len - 1] ++ "T", fields));
}

test "one row retains variable UTF-8, empty, and null fields" {
    const testing = std.testing;
    const frame = bind_complete ++ "D\x00\x00\x00\x1d\x00\x04" ++
        "\x00\x00\x00\x04\x00\x00\x00\x13\x00\x00\x00\x03\xe2\x82\xac\x00\x00\x00\x00\xff\xff\xff\xff" ++ select_ready;
    const fields = &[_]Column{ .{ .width = 4 }, .{ .text_capacity = 3 }, .{ .text_capacity = 5 }, .{ .width = 8 } };
    try testing.expect(canonicalResponse(frame, fields));
    try testing.expect(!canonicalResponse(frame, &.{ .{ .width = 4 }, .{ .text_capacity = 2 }, .{ .text_capacity = 5 }, .{ .width = 8 } }));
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
