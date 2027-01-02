//! Linked folders that tell when something in them changed, so that they are
//! only walked then. Windows says that there was a change, not where; what
//! did not change is known by its date and size and is not read again.
//! Never waits. Network folders may stay silent: look at those from time to
//! time as well. macOS: the same, with what watch_mac.sig has.
const std = @import("std");
const services = @import("studio_services");
const sys = services.sys;
const on_mac = @import("watch_mac.sig");
const mac = @import("builtin").os.tag == .macos;

const Win = struct {
    extern "kernel32" fn FindFirstChangeNotificationW([*:0]const u16, c_int, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FindNextChangeNotification(?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn FindCloseChangeNotification(?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(?*anyopaque, u32) callconv(.winapi) u32;
};
// Names of files and folders, sizes, and the time of the last write.
const changes: u32 = 0x1 | 0x2 | 0x8 | 0x10;

pub fn Watch(comptime max: usize) type {
    return struct {
        const Self = @This();
        const Slot = struct { base: u64 = 0, folder: u64 = 0, handle: if (mac) ?*on_mac.Mark else ?*anyopaque = null, since: u64 = 0, last: u64 = 0 };
        pub const Changed = struct { base: u64, folder: u64 };

        slots: [max]Slot = @splat(.{}),

        /// False when the folder can not be watched, or there is no room.
        pub fn add(w: *Self, base: u64, folder: u64, path: []const u8) bool {
            if (w.has(base, folder)) return true;
            const s = for (&w.slots) |*s| {
                if (s.handle == null) break s;
            } else return false;
            if (mac) {
                s.* = .{ .base = base, .folder = folder, .handle = on_mac.open(path) orelse return false };
                return true;
            }
            var native: sys.PathBuf = undefined;
            var wide: [sys.path_max + 8]u16 = undefined;
            const p = sys.native(path, &native) catch return false;
            const n = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], p) catch return false;
            wide[n] = 0;
            const h = Win.FindFirstChangeNotificationW(wide[0..n :0].ptr, 1, changes);
            if (h == null or @intFromPtr(h) == std.math.maxInt(usize)) return false;
            s.* = .{ .base = base, .folder = folder, .handle = h };
            return true;
        }
        pub fn has(w: *const Self, base: u64, folder: u64) bool {
            for (&w.slots) |*s| if (s.handle != null and s.base == base and s.folder == folder) return true;
            return false;
        }
        /// `folder` 0: all of this base.
        pub fn remove(w: *Self, base: u64, folder: u64) void {
            for (&w.slots) |*s| if (s.handle != null and s.base == base and (folder == 0 or s.folder == folder)) {
                if (mac) on_mac.close(s.handle.?) else _ = Win.FindCloseChangeNotification(s.handle);
                s.* = .{};
            };
        }
        pub fn close(w: *Self) void {
            for (&w.slots) |*s| if (s.handle != null) {
                if (mac) on_mac.close(s.handle.?) else _ = Win.FindCloseChangeNotification(s.handle);
                s.* = .{};
            };
        }

        /// A folder in which something changed and which has been quiet for
        /// `quiet_ms` since, or has not been for ten times as long.
        pub fn next(w: *Self, now: u64, quiet_ms: u64) ?Changed {
            for (&w.slots) |*s| {
                if (s.handle == null) continue;
                if (if (mac) on_mac.changed(s.handle.?) else Win.WaitForSingleObject(s.handle, 0) == 0) {
                    if (s.since == 0) s.since = now;
                    s.last = now;
                    if (!mac) _ = Win.FindNextChangeNotification(s.handle);
                }
                if (s.since == 0 or (now -| s.last < quiet_ms and now -| s.since < 10 * quiet_ms)) continue;
                s.since = 0;
                return .{ .base = s.base, .folder = s.folder };
            }
            return null;
        }
    };
}

test "watch: a change is told once, after it is quiet" {
    const testing = std.testing;
    var temp: @import("test_support.sig").Temp = .{};
    try temp.init();
    defer temp.deinit();
    var w: Watch(2) = .{};
    defer w.close();
    try temp.write("sub\\a.txt", "one");
    try testing.expect(w.add(1, 2, temp.path()));
    try testing.expect(w.add(1, 2, temp.path()));
    try testing.expect(!w.add(1, 3, "C:\\no such folder at all"));
    // (macOS may still tell of the file that was there before)
    if (mac) _ = w.next(1000, 500);
    if (mac) while (w.next(1000, 500) != null) {};
    try testing.expect(w.next(1000, 0) == null);
    try temp.write("sub\\a.txt", "two!");
    // The system tells it with a short delay.
    const end = sys.monotonicMs() + 5000;
    while (w.next(2000, 500) == null and w.slots[0].since == 0 and sys.monotonicMs() < end) {}
    const c = w.next(2600, 500) orelse w.next(4000, 500).?;
    try testing.expect(c.base == 1 and c.folder == 2);
    w.remove(1, 0);
    try testing.expect(!w.has(1, 2));
}
