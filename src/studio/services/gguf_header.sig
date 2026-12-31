//! What a GGUF file says about itself, read from its header without loading
//! it: architecture, sizes, chat template, and whether all tensor data the
//! header promises is there. Every count and length is untrusted.
const std = @import("std");
const db_file = @import("db_file");

pub const Error = error{
    NotGguf,
    /// Version 1, or a big-endian or future file.
    UnsupportedVersion,
    /// The file ends inside its header.
    Truncated,
    Damaged,
    ReadFailed,
};

pub fn Text(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: u16 = 0,
        pub fn get(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

pub const Header = struct {
    architecture: Text(64) = .{},
    /// general.name, cut to fit.
    name: Text(160) = .{},
    file_type: ?u32 = null,
    context: u64 = 0,
    blocks: u64 = 0,
    experts: u64 = 0,
    chat_template: bool = false,
    /// It gives one vector for a text instead of writing on.
    vectors: bool = false,
    /// 1-based; 1 of 1 for a file that is not split.
    part: u32 = 1,
    parts: u32 = 1,
    tensors: u64 = 0,
    /// Values in this file's tensors.
    parameters: u64 = 0,
    /// File size the tensor list asks for; null with a tensor type unknown
    /// here.
    needed: ?u64 = null,
};

/// Keep in static or caller-owned storage.
pub const Reader = struct {
    file: *db_file.File = undefined,
    size: u64 = 0,
    pos: u64 = 0,
    win_at: u64 = 0,
    win_len: usize = 0,
    win: [64 * 1024]u8 = undefined,

    pub fn read(self: *Reader, file: *db_file.File) Error!Header {
        self.file = file;
        self.size = file.length() catch return error.ReadFailed;
        self.pos = 0;
        self.win_at = 0;
        self.win_len = 0;
        var h: Header = .{};
        var magic: [4]u8 = undefined;
        self.bytes(&magic) catch |err| return if (err == error.Truncated) error.NotGguf else err;
        if (!std.mem.eql(u8, &magic, "GGUF")) return error.NotGguf;
        const version = try self.int(u32);
        if (version != 2 and version != 3) return error.UnsupportedVersion;
        h.tensors = try self.int(u64);
        const keys = try self.int(u64);
        // The smallest entry of either kind takes more than 12 bytes.
        if (h.tensors > self.size / 12 or keys > self.size / 12) return error.Damaged;
        var alignment: u64 = 32;
        var context: Named = .{};
        var blocks: Named = .{};
        var experts: Named = .{};
        for (0..keys) |_| {
            var key_buf: [160]u8 = undefined;
            const key = try self.string(&key_buf);
            const kind = try self.int(u32);
            if (eql(key, "general.architecture") and kind == 8) {
                h.architecture.len = @intCast((try self.string(&h.architecture.buf)).len);
            } else if (eql(key, "general.name") and kind == 8) {
                const s = try self.string(&h.name.buf);
                h.name.len = @intCast(@import("text.sig").utf8Prefix(s, s.len).len);
            } else if (eql(key, "tokenizer.chat_template") and kind == 8) {
                h.chat_template = try self.skipString() > 0;
            } else if (try self.scalar(kind)) |v| {
                if (eql(key, "general.file_type")) h.file_type = std.math.cast(u32, v);
                if (eql(key, "general.alignment")) alignment = v;
                if (eql(key, "split.no")) h.part = (std.math.cast(u32, v) orelse return error.Damaged) +| 1;
                if (eql(key, "split.count") and v > 0) h.parts = std.math.cast(u32, v) orelse return error.Damaged;
                context.offer(key, ".context_length", v);
                blocks.offer(key, ".block_count", v);
                experts.offer(key, ".expert_count", v);
                if (std.mem.endsWith(u8, key, ".pooling_type") and v != 0) h.vectors = true;
            } else try self.skip(kind, 0);
        }
        // The architecture may be named after the values that belong to it.
        h.context = context.take(h.architecture.get());
        h.blocks = blocks.take(h.architecture.get());
        h.experts = experts.take(h.architecture.get());
        if (alignment == 0 or alignment > 1 << 30 or !std.math.isPowerOfTwo(alignment)) return error.Damaged;
        if (h.part > h.parts) return error.Damaged;

        var end: u64 = 0;
        var known = true;
        for (0..h.tensors) |_| {
            _ = try self.skipString();
            const dims = try self.int(u32);
            if (dims > 8) return error.Damaged;
            var count: u64 = 1;
            for (0..dims) |_| count = std.math.mul(u64, count, try self.int(u64)) catch return error.Damaged;
            const layout = typeSize(try self.int(u32));
            const offset = try self.int(u64);
            h.parameters +|= count;
            if (layout) |l| {
                const data = std.math.mul(u64, std.math.divCeil(u64, count, l.values) catch unreachable, l.bytes) catch return error.Damaged;
                end = @max(end, std.math.add(u64, offset, data) catch return error.Damaged);
            } else known = false;
        }
        const start = std.mem.alignForward(u64, self.pos, alignment);
        if (known) h.needed = if (h.tensors == 0) self.pos else std.math.add(u64, start, end) catch return error.Damaged;
        return h;
    }

    fn bytes(self: *Reader, out: []u8) Error!void {
        var n: usize = 0;
        while (n < out.len) {
            if (self.pos < self.win_at or self.pos >= self.win_at + self.win_len) {
                self.win_at = self.pos;
                self.win_len = self.file.readAt(self.pos, &self.win) catch return error.ReadFailed;
                if (self.win_len == 0) return error.Truncated;
            }
            const from: usize = @intCast(self.pos - self.win_at);
            const len = @min(out.len - n, self.win_len - from);
            @memcpy(out[n..][0..len], self.win[from..][0..len]);
            n += len;
            self.pos += len;
        }
    }

    fn int(self: *Reader, comptime T: type) Error!T {
        var b: [@sizeOf(T)]u8 = undefined;
        try self.bytes(&b);
        return std.mem.readInt(T, &b, .little);
    }

    fn advance(self: *Reader, len: u64) Error!void {
        if (len > self.size - self.pos) return error.Truncated;
        self.pos += len;
    }

    /// The string, cut to `out`; the reader passes all of it.
    fn string(self: *Reader, out: []u8) Error![]const u8 {
        const len = try self.int(u64);
        if (len > self.size - self.pos) return error.Truncated;
        const n: usize = @intCast(@min(len, out.len));
        try self.bytes(out[0..n]);
        self.pos += len - n;
        return out[0..n];
    }

    fn skipString(self: *Reader) Error!u64 {
        const len = try self.int(u64);
        try self.advance(len);
        return len;
    }

    /// An integer or boolean value; null (and nothing read) for other kinds.
    fn scalar(self: *Reader, kind: u32) Error!?u64 {
        return switch (kind) {
            0, 7 => try self.int(u8),
            1 => @intCast(@max(try self.int(i8), 0)),
            2 => try self.int(u16),
            3 => @intCast(@max(try self.int(i16), 0)),
            4 => try self.int(u32),
            5 => @intCast(@max(try self.int(i32), 0)),
            10 => try self.int(u64),
            11 => @intCast(@max(try self.int(i64), 0)),
            else => null,
        };
    }

    fn skip(self: *Reader, kind: u32, depth: u8) Error!void {
        switch (kind) {
            8 => _ = try self.skipString(),
            9 => {
                if (depth == 4) return error.Damaged;
                const of = try self.int(u32);
                const count = try self.int(u64);
                if (width(of)) |w| return self.advance(std.math.mul(u64, count, w) catch return error.Truncated);
                if (count > self.size / 8) return error.Truncated;
                for (0..count) |_| try self.skip(of, depth + 1);
            },
            else => try self.advance(width(kind) orelse return error.Damaged),
        }
    }
};

/// A value under "<architecture>.something".
const Named = struct {
    owner: Text(64) = .{},
    value: u64 = 0,
    fn offer(self: *Named, key: []const u8, ending: []const u8, v: u64) void {
        if (!std.mem.endsWith(u8, key, ending)) return;
        const owner = key[0 .. key.len - ending.len];
        // The shortest owner is the model itself; "clip.vision" is not.
        if (owner.len > 64 or (self.owner.len != 0 and self.owner.len <= owner.len)) return;
        @memcpy(self.owner.buf[0..owner.len], owner);
        self.owner.len = @intCast(owner.len);
        self.value = v;
    }
    fn take(self: *const Named, architecture: []const u8) u64 {
        return if (eql(self.owner.get(), architecture)) self.value else 0;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn width(kind: u32) ?u64 {
    return switch (kind) {
        0, 1, 7 => 1,
        2, 3 => 2,
        4, 5, 6 => 4,
        10, 11, 12 => 8,
        else => null,
    };
}

const Layout = struct { values: u64, bytes: u64 };

/// Values per block and bytes per block of a tensor type.
fn typeSize(kind: u32) ?Layout {
    const l: struct { u64, u64 } = switch (kind) {
        0, 26 => .{ 1, 4 },
        1, 25, 30 => .{ 1, 2 },
        2, 20 => .{ 32, 18 },
        3 => .{ 32, 20 },
        6 => .{ 32, 22 },
        7 => .{ 32, 24 },
        8 => .{ 32, 34 },
        9 => .{ 32, 36 },
        10 => .{ 256, 84 },
        11, 21 => .{ 256, 110 },
        12 => .{ 256, 144 },
        13 => .{ 256, 176 },
        14 => .{ 256, 210 },
        15 => .{ 256, 292 },
        16 => .{ 256, 66 },
        17 => .{ 256, 74 },
        18 => .{ 256, 104 },
        19 => .{ 256, 50 },
        22 => .{ 256, 82 },
        23 => .{ 256, 136 },
        24 => .{ 1, 1 },
        27, 28 => .{ 1, 8 },
        29 => .{ 256, 56 },
        34 => .{ 256, 54 },
        35 => .{ 256, 64 },
        39 => .{ 32, 17 },
        else => return null,
    };
    return .{ .values = l[0], .bytes = l[1] };
}
