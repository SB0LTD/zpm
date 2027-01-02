//! The curves of a run in a file that TensorBoard reads: TFRecord frames
//! (length, its check sum, bytes, their check sum) around protobuf messages
//! `Event`. Numbers of the fields: tensorflow/core/util/event.proto and
//! framework/summary.proto.
const std = @import("std");
const builtin = @import("builtin");
const files = @import("files.sig");

pub const Events = struct {
    out: ?files.Out = null,
    room: [4096]u8 = undefined,

    pub fn open(e: *Events, folder: []const u8, step: u64) files.Error!void {
        var b: [100]u8 = undefined;
        const name = std.fmt.bufPrint(&b, "events.out.tfevents.{d}.sbai.{d}", .{ @as(u64, @intFromFloat(clock())), step }) catch unreachable;
        e.out = try files.Out.make(try files.join(&e.room, folder, name));
        var x: Message = .{};
        x.real(1, clock());
        x.text(3, "brain.Event:2");
        try e.frame(x.bytes());
    }
    pub fn close(e: *Events) void {
        if (e.out) |*o| o.close();
        e.out = null;
    }
    pub fn add(e: *Events, name: []const u8, step: u64, value: f64) files.Error!void {
        if (e.out == null) return;
        var v: Message = .{};
        v.text(1, name);
        v.tag(2, 5);
        v.put(&@as([4]u8, @bitCast(@as(f32, @floatCast(value)))));
        var s: Message = .{};
        s.text(1, v.bytes());
        var x: Message = .{};
        x.real(1, clock());
        x.tag(2, 0);
        x.number(step);
        x.text(5, s.bytes());
        try e.frame(x.bytes());
    }
    fn frame(e: *Events, bytes: []const u8) files.Error!void {
        var b: [600]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], bytes.len, .little);
        std.mem.writeInt(u32, b[8..12], masked(b[0..8]), .little);
        @memcpy(b[12..][0..bytes.len], bytes);
        std.mem.writeInt(u32, b[12 + bytes.len ..][0..4], masked(bytes), .little);
        try e.out.?.put(b[0 .. 16 + bytes.len]);
    }
};
const Message = struct {
    b: [500]u8 = undefined,
    n: usize = 0,
    fn bytes(m: *const Message) []const u8 {
        return m.b[0..m.n];
    }
    fn put(m: *Message, x: []const u8) void {
        @memcpy(m.b[m.n..][0..x.len], x);
        m.n += x.len;
    }
    fn number(m: *Message, value: u64) void {
        var x = value;
        while (x >= 0x80) : (x >>= 7) m.put(&.{@as(u8, @truncate(x)) | 0x80});
        m.put(&.{@truncate(x)});
    }
    /// Kinds: 0 number, 1 eight bytes, 2 with a length, 5 four bytes.
    fn tag(m: *Message, field: u8, kind: u8) void {
        m.put(&.{(field << 3) | kind});
    }
    fn text(m: *Message, field: u8, x: []const u8) void {
        m.tag(field, 2);
        m.number(x.len);
        m.put(x);
    }
    fn real(m: *Message, field: u8, x: f64) void {
        m.tag(field, 1);
        m.put(&@as([8]u8, @bitCast(x)));
    }
};
/// CRC-32C, turned and moved as TFRecord wants it.
fn masked(bytes: []const u8) u32 {
    var c: u32 = 0xffffffff;
    for (bytes) |b| {
        c ^= b;
        for (0..8) |_| c = (c >> 1) ^ (0x82f63b78 & (0 -% (c & 1)));
    }
    c = ~c;
    return ((c >> 15) | (c << 17)) +% 0xa282ead8;
}
extern "kernel32" fn GetSystemTimeAsFileTime(*[2]u32) callconv(.winapi) void;
/// Seconds since 1970.
fn clock() f64 {
    if (comptime builtin.os.tag == .macos) {
        var s: std.c.timespec = undefined;
        if (std.c.clock_gettime(.REALTIME, &s) != 0) return 0;
        return @as(f64, @floatFromInt(s.sec)) + @as(f64, @floatFromInt(s.nsec)) / 1e9;
    }
    if (builtin.os.tag != .windows) return 0;
    var t: [2]u32 = undefined;
    GetSystemTimeAsFileTime(&t);
    const all = (@as(u64, t[1]) << 32) | t[0];
    return @as(f64, @floatFromInt(all)) / 1e7 - 11644473600;
}

test "events: check sum" {
    // CRC-32C of "123456789" is e3069283.
    const c: u32 = 0xe3069283;
    try std.testing.expectEqual(((c >> 15) | (c << 17)) +% 0xa282ead8, masked("123456789"));
}
