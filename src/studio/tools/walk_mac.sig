//! Reads an open folder on macOS, by its descriptor: getattrlistbulk gives
//! names, kinds, sizes and times of many files at once, without looking at
//! each one and without memory of the C library's.
//!
//! APFS keeps names in no order a person would know. So what fits into the
//! buffer, about 600 names, is sorted as Windows gives it; a larger folder
//! comes in several such parts. The same folder comes the same way each time.
const std = @import("std");
const builtin = @import("builtin");
const paths = @import("paths.sig");
const m = @import("paths_mac.sig");
const Error = @import("files.sig").Error;

/// struct attrlist of sys/attr.h
const List = extern struct { count: u16 = 5, reserved: u16 = 0, common: u32, volume: u32 = 0, folder: u32 = 0, file: u32, fork: u32 = 0 };
extern "c" fn getattrlistbulk(c_int, *const List, [*]u8, usize, u64) c_int;

const with_returned: u32 = 0x8000_0000;
const with_error: u32 = 0x2000_0000;
const with_name: u32 = 0x1;
const with_kind: u32 = 0x8;
const with_written: u32 = 0x400;
const with_length: u32 = 0x200;
const wanted: List = .{ .common = with_returned | with_error | with_name | with_kind | with_written, .file = with_length };

/// The longest name has 255 letters of up to 3 bytes; before it 76 bytes.
const longest = 1024;

pub const Folder = struct {
    handle: paths.Handle,
    buf: [64 << 10]u8 align(8) = undefined,
    /// Where the records of this part begin, in order.
    order: [1400]u32 = undefined,
    n: usize = 0,
    at: usize = 0,
    ended: bool = false,

    pub const Entry = struct { name: []const u8, folder: bool, link: bool, size: u64, written: i64 };

    /// The name is good until the next call.
    pub fn next(self: *Folder) Error!?Entry {
        while (true) {
            if (self.at == self.n) {
                if (self.ended) return null;
                try self.fill();
                continue;
            }
            const from = self.order[self.at];
            self.at += 1;
            return entry(&self.buf, from) orelse continue;
        }
    }

    fn fill(self: *Folder) Error!void {
        self.n = 0;
        self.at = 0;
        var used: usize = 0;
        while (self.buf.len - used >= longest and self.n < self.order.len) {
            // No more than there is room for in `order`; a record has at
            // least 48 bytes.
            const room = @min(self.buf.len - used, @max(longest, (self.order.len - self.n) * 48));
            const got = getattrlistbulk(self.handle, &wanted, self.buf[used..].ptr, room, 0);
            if (got < 0) {
                if (m.interrupted()) continue;
                // What there is first; the next call meets the same again.
                if (self.n > 0) break;
                return m.failure();
            }
            if (got == 0) {
                self.ended = true;
                break;
            }
            for (0..@intCast(got)) |_| {
                if (used + 4 > self.buf.len or self.n == self.order.len) return error.IoFailed;
                const len = std.mem.readInt(u32, self.buf[used..][0..4], .little);
                if (len < 4 or len > self.buf.len - used) return error.IoFailed;
                self.order[self.n] = @intCast(used);
                self.n += 1;
                used += len;
            }
        }
        std.mem.sort(u32, self.order[0..self.n], @as([]const u8, &self.buf), before);
    }
};

fn before(buf: []const u8, a: u32, b: u32) bool {
    const x = nameAt(buf, a) orelse "";
    const y = nameAt(buf, b) orelse "";
    for (x[0..@min(x.len, y.len)], y[0..@min(x.len, y.len)]) |p, q| {
        const u = std.ascii.toUpper(p);
        const v = std.ascii.toUpper(q);
        if (u != v) return u < v;
    }
    if (x.len != y.len) return x.len < y.len;
    return std.mem.lessThan(u8, x, y);
}

/// One record: its length, which attributes it has (five words), and those
/// in the order of sys/attr.h, each at the next multiple of 4.
const Record = struct {
    bytes: []const u8,
    at: usize,

    fn take(self: *Record, comptime T: type) ?T {
        if (self.at + @sizeOf(T) > self.bytes.len) return null;
        defer self.at += @sizeOf(T);
        return std.mem.readInt(T, self.bytes[self.at..][0..@sizeOf(T)], .little);
    }
};
fn nameAt(buf: []const u8, from: u32) ?[]const u8 {
    return (entry(buf, from) orelse return null).name;
}
fn entry(buf: []const u8, from: u32) ?Folder.Entry {
    const len = std.mem.readInt(u32, buf[from..][0..4], .little);
    var r: Record = .{ .bytes = buf[from..][0..len], .at = 4 };
    const common = r.take(u32) orelse return null;
    r.at += 8;
    const file = r.take(u32) orelse return null;
    r.at += 4;
    // A file that is there and can not be looked at is still named.
    if ((common & with_error) != 0) _ = r.take(u32) orelse return null;
    if ((common & with_name) == 0) return null;
    const here = r.at;
    const offset = r.take(i32) orelse return null;
    const size = r.take(u32) orelse return null;
    const start = @as(i64, @intCast(here)) + offset;
    if (start < 0 or size == 0 or start + size > r.bytes.len) return null;
    // (with its zero)
    const name = r.bytes[@intCast(start)..][0 .. size - 1];
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    const kind: u32 = if ((common & with_kind) != 0) r.take(u32) orelse return null else 0;
    var written: i64 = 0;
    if ((common & with_written) != 0) {
        const s = r.take(i64) orelse return null;
        const ns = r.take(i64) orelse return null;
        written = (s *| 1_000_000_000) +| ns;
    }
    const bytes: i64 = if ((file & with_length) != 0) r.take(i64) orelse return null else 0;
    // enum vtype of sys/vnode.h: VDIR 2, VLNK 5
    return .{ .name = name, .folder = kind == 2, .link = kind == 5, .size = @intCast(@max(bytes, 0)), .written = written };
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "walk: a folder of many files comes whole, and the same each time" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const S = struct {
        var folder: Folder = undefined;
        var seen: [3000]bool = undefined;
    };
    var temp: @import("test_support.sig").Temp = .{};
    try temp.init();
    defer temp.deinit();
    var name: [200]u8 = undefined;
    for (0..3000) |i| try temp.write(try std.fmt.bufPrint(&name, "many\\{s}{d}", .{ "a long name " ** 5, i }), "x");
    try temp.folder("many\\zz");
    var buf: [@import("studio_services").sys.path_max]u8 = undefined;
    var sums: [2]u64 = undefined;
    for (&sums) |*sum| {
        @memset(&S.seen, false);
        var h: std.hash.Wyhash = .init(0);
        const at = try m.openPath(temp.sub(&buf, "many"));
        defer m.close(at);
        S.folder = .{ .handle = at };
        var folders: usize = 0;
        while (try S.folder.next()) |e| {
            h.update(e.name);
            try testing.expect(!e.link);
            if (e.folder) {
                folders += 1;
                continue;
            }
            try testing.expectEqual(@as(u64, 1), e.size);
            try testing.expect(e.written > 1_600_000_000 * 1_000_000_000);
            const i = try std.fmt.parseInt(usize, e.name[60..], 10);
            try testing.expect(!S.seen[i]);
            S.seen[i] = true;
        }
        try testing.expectEqual(@as(usize, 1), folders);
        for (S.seen) |x| try testing.expect(x);
        sum.* = h.final();
    }
    try testing.expectEqual(sums[0], sums[1]);
}
