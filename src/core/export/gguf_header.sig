//! GGUF version 3 headers: written into a buffer, and read back with every
//! value kept, so metadata can be copied from file to file.
//!
//! Layout (GGUF specification): magic, version, tensor count, key count, then
//! the keys (name, type, value), then per tensor its name, sizes, type and
//! offset, then the tensors' data, each at a multiple of the alignment. All
//! numbers are little endian.
const std = @import("std");
const quantize = @import("quantize.sig");
const storage = @import("storage.sig");

pub const Kind = enum(u32) {
    u8 = 0,
    i8 = 1,
    u16 = 2,
    i16 = 3,
    u32 = 4,
    i32 = 5,
    f32 = 6,
    boolean = 7,
    string = 8,
    array = 9,
    u64 = 10,
    i64 = 11,
    f64 = 12,

    /// Bytes of one value, or null when it varies.
    pub fn size(k: Kind) ?usize {
        return switch (k) {
            .u8, .i8, .boolean => 1,
            .u16, .i16 => 2,
            .u32, .i32, .f32 => 4,
            .u64, .i64, .f64 => 8,
            .string, .array => null,
        };
    }
};

pub const magic = 0x46554747;
pub const default_alignment = 32;
/// Longest tensor name other readers accept.
pub const max_name = 63;
pub const max_dims = 4;

pub const TensorInfo = struct {
    name: []const u8,
    /// Row length first, as the file has it.
    dims: [max_dims]u64 = @splat(1),
    n_dims: u8,
    type: quantize.Type,
    /// From the start of the tensor data.
    offset: u64,

    pub fn rows(t: *const TensorInfo) u64 {
        return t.dims[1] * t.dims[2] * t.dims[3];
    }
    pub fn byteSize(t: *const TensorInfo) quantize.Error!u64 {
        return try t.type.rowBytes(t.dims[0]) * t.rows();
    }
};

pub const WriteError = error{ HeaderTooLarge, BadName, BadOffset } || quantize.Error;

/// Fills a header. Errors are remembered and reported by `finish`.
pub const Builder = struct {
    buf: []u8,
    len: usize = 0,
    keys: u64 = 0,
    tensors: u64 = 0,
    failed: ?WriteError = null,
    alignment: u32 = default_alignment,

    pub fn init(buf: []u8) Builder {
        var b = Builder{ .buf = buf };
        b.int(u32, magic);
        b.int(u32, 3);
        b.int(u64, 0);
        b.int(u64, 0);
        return b;
    }
    fn fail(b: *Builder, err: WriteError) void {
        if (b.failed == null) b.failed = err;
    }
    pub fn raw(b: *Builder, bytes: []const u8) void {
        if (bytes.len > b.buf.len - b.len) return b.fail(error.HeaderTooLarge);
        @memcpy(b.buf[b.len..][0..bytes.len], bytes);
        b.len += bytes.len;
    }
    fn int(b: *Builder, comptime T: type, v: T) void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, v, .little);
        b.raw(&bytes);
    }
    pub fn text(b: *Builder, s: []const u8) void {
        b.int(u64, s.len);
        b.raw(s);
    }
    /// Starts a key; the caller then adds exactly one value of that kind.
    pub fn key(b: *Builder, name: []const u8, kind: Kind) void {
        if (name.len == 0 or name.len > 65535) b.fail(error.BadName);
        if (b.tensors != 0) b.fail(error.BadOffset);
        b.text(name);
        b.int(u32, @backingInt(kind));
        b.keys += 1;
    }
    pub fn string(b: *Builder, name: []const u8, v: []const u8) void {
        b.key(name, .string);
        b.text(v);
    }
    pub fn boolean(b: *Builder, name: []const u8, v: bool) void {
        b.key(name, .boolean);
        b.int(u8, @intFromBool(v));
    }
    pub fn number(b: *Builder, name: []const u8, comptime T: type, v: T) void {
        b.key(name, comptime kindOf(T));
        b.value(T, v);
    }
    /// One bare value, for arrays.
    pub fn value(b: *Builder, comptime T: type, v: T) void {
        const Bits = @Int(.unsigned, @bitSizeOf(T));
        b.int(Bits, @bitCast(v));
    }
    /// Array header; `count` values follow.
    pub fn array(b: *Builder, name: []const u8, item: Kind, count: u64) void {
        b.key(name, .array);
        b.int(u32, @backingInt(item));
        b.int(u64, count);
    }
    pub fn numbers(b: *Builder, name: []const u8, comptime T: type, items: []const T) void {
        b.array(name, comptime kindOf(T), items.len);
        for (items) |v| b.value(T, v);
    }
    pub fn copyKey(b: *Builder, k: *const Key) void {
        b.key(k.name, k.kind);
        b.raw(k.value);
    }
    pub fn tensor(b: *Builder, t: *const TensorInfo) void {
        if (t.name.len == 0 or t.name.len > max_name) b.fail(error.BadName);
        if (t.offset % b.alignment != 0) b.fail(error.BadOffset);
        b.text(t.name);
        b.int(u32, t.n_dims);
        for (t.dims[0..t.n_dims]) |d| b.int(u64, d);
        b.int(u32, @backingInt(t.type));
        b.int(u64, t.offset);
        b.tensors += 1;
    }
    /// The whole header, padded so that the tensor data can follow.
    pub fn finish(b: *Builder) WriteError![]const u8 {
        const end = std.mem.alignForward(usize, b.len, b.alignment);
        while (b.failed == null and b.len < end) b.int(u8, 0);
        if (b.failed) |err| return err;
        std.mem.writeInt(u64, b.buf[8..16], b.tensors, .little);
        std.mem.writeInt(u64, b.buf[16..24], b.keys, .little);
        return b.buf[0..b.len];
    }
};

fn kindOf(comptime T: type) Kind {
    return switch (T) {
        u8 => .u8,
        i8 => .i8,
        u16 => .u16,
        i16 => .i16,
        u32 => .u32,
        i32 => .i32,
        f32 => .f32,
        u64 => .u64,
        i64 => .i64,
        f64 => .f64,
        else => @compileError("no GGUF type for " ++ @typeName(T)),
    };
}

pub const Key = struct {
    name: []const u8,
    kind: Kind,
    /// The value's bytes exactly as stored (after the type).
    value: []const u8,

    /// Any whole number or boolean.
    pub fn unsigned(k: *const Key) ?u64 {
        return readUnsigned(k.kind, k.value);
    }
    pub fn str(k: *const Key) ?[]const u8 {
        return if (k.kind == .string) k.value[8..] else null;
    }
    pub fn float(k: *const Key) ?f64 {
        return switch (k.kind) {
            .f32 => @as(f32, @bitCast(std.mem.readInt(u32, k.value[0..4], .little))),
            .f64 => @bitCast(std.mem.readInt(u64, k.value[0..8], .little)),
            else => if (k.unsigned()) |v| @floatFromInt(v) else null,
        };
    }
    pub fn items(k: *const Key) ?Items {
        if (k.kind != .array) return null;
        const kind = std.enums.fromInt(Kind, std.mem.readInt(u32, k.value[0..4], .little)) orelse return null;
        return .{ .kind = kind, .count = std.mem.readInt(u64, k.value[4..12], .little), .bytes = k.value[12..] };
    }
};

/// Steps through an array of numbers or strings.
pub const Items = struct {
    kind: Kind,
    count: u64,
    bytes: []const u8,
    at: usize = 0,

    pub fn nextStr(it: *Items) ?[]const u8 {
        if (it.kind != .string or it.at + 8 > it.bytes.len) return null;
        const len: usize = @intCast(std.mem.readInt(u64, it.bytes[it.at..][0..8], .little));
        const out = it.bytes[it.at + 8 ..][0..len];
        it.at += 8 + len;
        return out;
    }
    pub fn nextUnsigned(it: *Items) ?u64 {
        const size = it.kind.size() orelse return null;
        if (it.at + size > it.bytes.len) return null;
        defer it.at += size;
        return readUnsigned(it.kind, it.bytes[it.at..][0..size]);
    }
};

fn readUnsigned(kind: Kind, v: []const u8) ?u64 {
    return switch (kind) {
        .u8, .boolean => v[0],
        .u16 => std.mem.readInt(u16, v[0..2], .little),
        .u32 => std.mem.readInt(u32, v[0..4], .little),
        .u64 => std.mem.readInt(u64, v[0..8], .little),
        .i8 => std.math.cast(u64, @as(i8, @bitCast(v[0]))),
        .i16 => std.math.cast(u64, std.mem.readInt(i16, v[0..2], .little)),
        .i32 => std.math.cast(u64, std.mem.readInt(i32, v[0..4], .little)),
        .i64 => std.math.cast(u64, std.mem.readInt(i64, v[0..8], .little)),
        else => null,
    };
}

pub const ReadError = error{
    NotGguf,
    UnsupportedGgufVersion,
    /// The header goes on past the bytes that were given.
    HeaderCut,
    BadGguf,
    UnknownTensorType,
} || storage.Error;

pub const Header = struct {
    keys: []Key,
    tensors: []TensorInfo,
    /// File offset of the tensor data.
    data: u64,
    alignment: u32,

    pub fn find(h: *const Header, name: []const u8) ?*const Key {
        for (h.keys) |*k| if (std.mem.eql(u8, k.name, name)) return k;
        return null;
    }
};

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(c: *Cursor, n: u64) ReadError![]const u8 {
        if (n > c.bytes.len - c.at) return error.HeaderCut;
        defer c.at += @intCast(n);
        return c.bytes[c.at..][0..@intCast(n)];
    }
    fn int(c: *Cursor, comptime T: type) ReadError!T {
        return std.mem.readInt(T, (try c.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    fn str(c: *Cursor) ReadError![]const u8 {
        return c.take(try c.int(u64));
    }
    fn skip(c: *Cursor, kind: Kind, depth: u32) ReadError!void {
        if (kind.size()) |n| {
            const v = try c.take(n);
            if (kind == .boolean and v[0] > 1) return error.BadGguf;
            return;
        }
        if (kind == .string) {
            _ = try c.str();
            return;
        }
        if (depth == 4) return error.BadGguf;
        const item = std.enums.fromInt(Kind, try c.int(u32)) orelse return error.BadGguf;
        const count = try c.int(u64);
        if (item.size()) |n| {
            _ = try c.take(std.math.mul(u64, count, n) catch return error.BadGguf);
        } else {
            var i: u64 = 0;
            while (i < count) : (i += 1) try c.skip(item, depth + 1);
        }
    }
};

/// Reads the header at the start of `bytes`, which may be only the first part
/// of the file. Names and values point into `bytes`.
pub fn read(bytes: []const u8, file_size: u64, space: *storage.Storage) ReadError!Header {
    var c = Cursor{ .bytes = bytes };
    if (bytes.len < 24 or try c.int(u32) != magic) return error.NotGguf;
    const version = try c.int(u32);
    if (version != 2 and version != 3) return error.UnsupportedGgufVersion;
    const n_tensors = try c.int(u64);
    const n_keys = try c.int(u64);
    // Every key and tensor takes at least a dozen bytes.
    if (n_tensors > file_size / 12 or n_keys > file_size / 12) return error.BadGguf;
    var h = Header{ .keys = try space.take(Key, @intCast(n_keys)), .tensors = try space.take(TensorInfo, @intCast(n_tensors)), .data = 0, .alignment = default_alignment };
    for (h.keys) |*k| {
        k.name = try c.str();
        k.kind = std.enums.fromInt(Kind, try c.int(u32)) orelse return error.BadGguf;
        const start = c.at;
        try c.skip(k.kind, 0);
        k.value = bytes[start..c.at];
        if (std.mem.eql(u8, k.name, "general.alignment")) {
            const a = k.unsigned() orelse return error.BadGguf;
            if (a == 0 or a > 1 << 20 or a < 8 or !std.math.isPowerOfTwo(a)) return error.BadGguf;
            h.alignment = @intCast(a);
        }
    }
    for (h.tensors) |*t| {
        t.* = .{ .name = try c.str(), .n_dims = 0, .type = .f32, .offset = 0 };
        const n = try c.int(u32);
        if (n == 0 or n > max_dims or t.name.len == 0) return error.BadGguf;
        t.n_dims = @intCast(n);
        var count: u64 = 1;
        for (t.dims[0..n]) |*d| {
            d.* = try c.int(u64);
            if (d.* == 0) return error.BadGguf;
            count = std.math.mul(u64, count, d.*) catch return error.BadGguf;
        }
        if (count > 1 << 60) return error.BadGguf;
        t.type = quantize.Type.fromRaw(try c.int(u32)) orelse return error.UnknownTensorType;
        t.offset = try c.int(u64);
        if (t.offset % h.alignment != 0) return error.BadGguf;
    }
    h.data = std.mem.alignForward(u64, c.at, h.alignment);
    for (h.tensors) |*t| {
        const size = t.byteSize() catch return error.BadGguf;
        if (h.data > file_size or t.offset > file_size - h.data or size > file_size - h.data - t.offset) return error.BadGguf;
    }
    return h;
}

test "gguf_header: every value type comes back, cut and damaged headers are refused" {
    const testing = std.testing;
    var buf: [4096]u8 = undefined;
    var b = Builder.init(&buf);
    b.number("a.u8", u8, 200);
    b.number("a.i8", i8, -3);
    b.number("a.u16", u16, 60000);
    b.number("a.i16", i16, -300);
    b.number("a.u32", u32, 4000000000);
    b.number("a.i32", i32, -70000);
    b.number("a.f32", f32, 0.25);
    b.number("a.u64", u64, 1 << 60);
    b.number("a.i64", i64, 77);
    b.number("a.f64", f64, -1e300);
    b.boolean("a.bool", true);
    b.string("a.text", "gr\u{fc}n");
    b.numbers("a.list", i32, &.{ 5, 6, -7 });
    b.array("a.words", .string, 2);
    b.text("one");
    b.text("");
    b.array("a.nested", .array, 2);
    for (0..2) |i| {
        b.value(u32, @backingInt(Kind.u16));
        b.value(u64, 1);
        b.value(u16, @intCast(i + 8));
    }
    b.tensor(&.{ .name = "x.weight", .dims = .{ 32, 2, 1, 1 }, .n_dims = 2, .type = .q8_0, .offset = 0 });
    b.tensor(&.{ .name = "y", .dims = .{ 3, 1, 1, 1 }, .n_dims = 1, .type = .f32, .offset = 96 });
    const head = try b.finish();
    try testing.expect(head.len % 32 == 0);
    var room: [8192]u8 = undefined;
    var space = storage.Storage.init(&room);
    const start = space.mark();
    const h = try read(head, head.len + 108, &space);
    try testing.expectEqual(@as(usize, 15), h.keys.len);
    try testing.expectEqual(@as(?u64, 200), h.find("a.u8").?.unsigned());
    try testing.expectEqual(@as(?u64, null), h.find("a.i8").?.unsigned());
    try testing.expectEqual(@as(?u64, 60000), h.find("a.u16").?.unsigned());
    try testing.expectEqual(@as(?u64, 4000000000), h.find("a.u32").?.unsigned());
    try testing.expectEqual(@as(?u64, 1 << 60), h.find("a.u64").?.unsigned());
    try testing.expectEqual(@as(?f64, 77), h.find("a.i64").?.float());
    try testing.expectEqual(@as(?f64, 0.25), h.find("a.f32").?.float());
    try testing.expectEqual(@as(?f64, -1e300), h.find("a.f64").?.float());
    try testing.expectEqual(@as(?u64, 1), h.find("a.bool").?.unsigned());
    try testing.expectEqualStrings("gr\u{fc}n", h.find("a.text").?.str().?);
    var words = h.find("a.words").?.items().?;
    try testing.expectEqualStrings("one", words.nextStr().?);
    try testing.expectEqualStrings("", words.nextStr().?);
    try testing.expect(words.nextStr() == null);
    try testing.expect(h.tensors[1].offset == 96 and h.tensors[0].dims[1] == 2 and h.data == head.len);
    // Copying every key gives the same bytes.
    var again: [4096]u8 = undefined;
    var c = Builder.init(&again);
    for (h.keys) |*k| c.copyKey(k);
    for (h.tensors) |*t| c.tensor(t);
    try testing.expectEqualSlices(u8, head, try c.finish());
    var cut: usize = 24;
    while (cut < b.len - 40) : (cut += 7) {
        space.release(start);
        try testing.expectError(error.HeaderCut, read(head[0..cut], head.len + 108, &space));
    }
    space.release(start);
    try testing.expectError(error.BadGguf, read(head, head.len + 107, &space));
    var small: [40]u8 = undefined;
    var d = Builder.init(&small);
    d.string("general.name", "does not fit");
    try testing.expectError(error.HeaderTooLarge, d.finish());
}
