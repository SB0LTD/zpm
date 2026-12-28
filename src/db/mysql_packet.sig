//! MySQL packet reading and writing over caller-owned bytes.
//!
//! A packet is a three-byte length, a sequence number and a payload of at
//! most 0xffffff bytes. A longer payload is sent as several packets, the
//! last one shorter than 0xffffff (possibly empty):
//! dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_packets.html.
const std = @import("std");
const values = @import("mysql_values.sig");

pub const max_request_bytes: usize = 65536;
/// The largest payload one packet carries.
pub const max_payload: usize = 0xffffff;
pub const Error = error{ BufferTooSmall, MalformedPacket, RequestTooLarge, InvalidSequence, InvalidState };

// Capability flags (page_protocol_connection_phase: CapabilityFlags).
pub const long_password: u32 = 0x1;
pub const found_rows: u32 = 0x2;
pub const long_flag: u32 = 0x4;
pub const connect_with_db: u32 = 0x8;
pub const compress: u32 = 0x20;
pub const local_files: u32 = 0x80;
pub const protocol_41: u32 = 0x200;
pub const interactive: u32 = 0x400;
pub const client_ssl: u32 = 0x800;
pub const transactions: u32 = 0x2000;
pub const secure_connection: u32 = 0x8000;
pub const multi_statements: u32 = 0x10000;
pub const multi_results: u32 = 0x20000;
pub const ps_multi_results: u32 = 0x40000;
pub const plugin_auth: u32 = 0x80000;
pub const connect_attrs: u32 = 0x100000;
pub const lenenc_auth: u32 = 0x200000;
pub const session_track: u32 = 0x800000;
pub const deprecate_eof: u32 = 0x1000000;

// Status flags of OK and EOF packets.
pub const status_in_transaction: u16 = 0x1;
pub const status_autocommit: u16 = 0x2;
pub const status_more_results: u16 = 0x8;
pub const status_cursor_exists: u16 = 0x40;
pub const status_last_row_sent: u16 = 0x80;
pub const status_no_backslash_escapes: u16 = 0x200;
pub const status_session_state_changed: u16 = 0x4000;

pub fn readLe(source: []const u8) u64 {
    var value: u64 = 0;
    for (source, 0..) |byte, index| value |= @as(u64, byte) << @intCast(index * 8);
    return value;
}

pub fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (left != right) return false;
    return true;
}

pub fn terminated(source: []const u8, position: *usize) Error![]const u8 {
    const start = position.*;
    while (position.* < source.len and source[position.*] != 0) position.* += 1;
    if (position.* == source.len) return error.MalformedPacket;
    const end = position.*;
    position.* += 1;
    return source[start..end];
}

pub fn readLength(source: []const u8, position: *usize) Error!usize {
    if (position.* >= source.len) return error.MalformedPacket;
    const first = source[position.*];
    position.* += 1;
    if (first < 0xfb) return first;
    const bytes: usize = switch (first) {
        0xfc => 2,
        0xfd => 3,
        0xfe => 8,
        else => return error.MalformedPacket,
    };
    if (bytes > source.len - position.*) return error.MalformedPacket;
    const value = readLe(source[position.*..][0..bytes]);
    position.* += bytes;
    if (value > max_request_bytes) return error.RequestTooLarge;
    return @intCast(value);
}

/// `count` bytes of a payload.
pub fn take(source: []const u8, position: *usize, count: usize) Error![]const u8 {
    if (count > source.len - position.*) return error.MalformedPacket;
    const out = source[position.*..][0..count];
    position.* += count;
    return out;
}

/// The largest text of a u64 in a length-encoded integer.
const longest_length = 9;

pub const Writer = struct {
    output: []u8,
    pos: usize = 0,
    sequence: u8 = 0,
    /// The client's result character set: text() converts into it.
    charset: values.Charset = .utf8mb4,

    pub fn bytes(self: *Writer, value: []const u8) Error!void {
        if (value.len > self.output.len - self.pos) return error.BufferTooSmall;
        @memcpy(self.output[self.pos..][0..value.len], value);
        self.pos += value.len;
    }

    pub fn byte(self: *Writer, value: u8) Error!void {
        if (self.pos == self.output.len) return error.BufferTooSmall;
        self.output[self.pos] = value;
        self.pos += 1;
    }

    pub fn number(self: *Writer, value: u64, comptime count: usize) Error!void {
        for (0..count) |index| try self.byte(@truncate(value >> @intCast(index * 8)));
    }

    pub fn length(self: *Writer, value: u64) Error!void {
        if (value < 0xfb) return self.byte(@intCast(value));
        if (value <= 0xffff) {
            try self.byte(0xfc);
            return self.number(value, 2);
        }
        if (value <= 0xffffff) {
            try self.byte(0xfd);
            return self.number(value, 3);
        }
        try self.byte(0xfe);
        try self.number(value, 8);
    }

    /// A length-encoded string, as it is.
    pub fn string(self: *Writer, value: []const u8) Error!void {
        try self.length(value.len);
        try self.bytes(value);
    }

    /// A length-encoded string of UTF-8 text in the client's character set.
    pub fn text(self: *Writer, value: []const u8) Error!void {
        if (self.charset != .latin1) return self.string(value);
        try self.length(values.latin1Length(value));
        try self.latin1(value);
    }

    /// UTF-8 text in the client's character set, without a length.
    pub fn bare(self: *Writer, value: []const u8) Error!void {
        if (self.charset != .latin1) return self.bytes(value);
        try self.latin1(value);
    }

    fn latin1(self: *Writer, value: []const u8) Error!void {
        var at: usize = 0;
        while (at < value.len) try self.byte(values.nextLatin1(value, &at));
    }

    /// Room for a string that is written straight into the output:
    /// write into it, then call commit() with the bytes written.
    pub fn room(self: *Writer, minimum: usize) Error![]u8 {
        const free = self.output.len - self.pos;
        if (free < minimum + longest_length) return error.BufferTooSmall;
        return self.output[self.pos + longest_length ..];
    }

    /// The first `count` bytes of room() as a length-encoded string.
    pub fn commit(self: *Writer, count: usize) Error!void {
        const from = self.pos + longest_length;
        try self.length(count);
        std.mem.copyForwards(u8, self.output[self.pos..][0..count], self.output[from..][0..count]);
        self.pos += count;
    }

    pub fn packet(self: *Writer) Error!usize {
        const start = self.pos;
        try self.number(0, 3);
        try self.byte(self.sequence);
        self.sequence +%= 1;
        return start;
    }

    pub fn failure(self: *Writer, code: u16, state: []const u8, message: []const u8) Error!void {
        const start = try self.packet();
        try self.byte(0xff);
        try self.number(code, 2);
        try self.byte('#');
        try self.bytes(state);
        try self.bare(message);
        try self.finish(start);
    }

    /// Completes the packet begun at `start`. A payload of 0xffffff bytes
    /// or more becomes a chain: its later parts move up to make room for
    /// their headers.
    pub fn finish(self: *Writer, start: usize) Error!void {
        const len = self.pos - start - 4;
        const parts = len / max_payload + 1;
        const extra = (parts - 1) * 4;
        if (extra > self.output.len - self.pos) return error.BufferTooSmall;
        const first = self.output[start + 3];
        var part = parts;
        while (part != 0) {
            part -= 1;
            const from = start + 4 + part * max_payload;
            const size = @min(len - part * max_payload, max_payload);
            const to = from + part * 4;
            if (part != 0) std.mem.copyBackwards(u8, self.output[to..][0..size], self.output[from..][0..size]);
            const header = self.output[to - 4 ..][0..4];
            for (0..3) |index| header[index] = @truncate(size >> @intCast(index * 8));
            header[3] = first +% @as(u8, @truncate(part));
        }
        self.pos += extra;
        self.sequence +%= @as(u8, @truncate(parts - 1));
    }
};
