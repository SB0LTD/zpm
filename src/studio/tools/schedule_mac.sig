//! Time zones of macOS, with the rules of each year as Foundation knows
//! them. The C library's own calls know only one zone for the whole program.
const std = @import("std");
const builtin = @import("builtin");
const objc = @import("objc");
const Rules = @import("schedule.sig").Zone;

/// A zone by its name in the IANA list, such as "Asia/Jerusalem". Starts as
/// `.{}`; `open` comes before everything else.
pub const SystemZone = struct {
    zone_: objc.Id = null,

    /// Empty name: this computer's zone now.
    pub fn open(self: *SystemZone, name_: []const u8) error{NoSuchZone}!void {
        if (!objc.framework("Foundation")) return error.NoSuchZone;
        const pool = objc.Pool.open();
        defer pool.close();
        const class = objc.class("NSTimeZone");
        const found = if (name_.len == 0) here: {
            // (it is kept from the first look; the computer may have moved)
            objc.send(void, class, "resetSystemTimeZone", .{});
            break :here objc.send(objc.Id, class, "systemTimeZone", .{});
        } else objc.send(objc.Id, class, "timeZoneWithName:", .{objc.string(name_) orelse return error.NoSuchZone});
        if (found == null) return error.NoSuchZone;
        const kept = objc.send(objc.Id, found, "retain", .{});
        objc.send(void, self.zone_, "release", .{});
        self.zone_ = kept;
    }
    pub fn name(self: *const SystemZone, out: *[400]u8) []const u8 {
        const pool = objc.Pool.open();
        defer pool.close();
        return objc.utf8(objc.send(objc.Id, self.zone_, "name", .{}), out) orelse "";
    }
    pub fn zone(self: *const SystemZone) Rules {
        return .{ .ctx = self, .offset = offsetAt };
    }
    fn offsetAt(ctx: *const anyopaque, utc: i64) i64 {
        const self: *const SystemZone = @ptrCast(@alignCast(ctx));
        const pool = objc.Pool.open();
        defer pool.close();
        const date = objc.send(objc.Id, objc.class("NSDate"), "dateWithTimeIntervalSince1970:", .{@as(f64, @floatFromInt(utc))});
        if (date == null) return 0;
        return objc.send(isize, self.zone_, "secondsFromGMTForDate:", .{date});
    }
};

test "schedule: the Mac's own zone has a name and a sane offset" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var w: SystemZone = .{};
    try w.open("");
    var buf: [400]u8 = undefined;
    try std.testing.expect(w.name(&buf).len > 0);
    const off = w.zone().offset(&w, 1_800_000_000);
    try std.testing.expect(off >= -12 * 3600 and off <= 14 * 3600);
    try w.open("Asia/Jerusalem");
    try std.testing.expectEqualStrings("Asia/Jerusalem", w.name(&buf));
    // Summer and winter of 2026.
    try std.testing.expectEqual(@as(i64, 3 * 3600), w.zone().offset(&w, 1_782_864_000));
    try std.testing.expectEqual(@as(i64, 2 * 3600), w.zone().offset(&w, 1_767_225_600));
    try std.testing.expectError(error.NoSuchZone, w.open("Nowhere/Town"));
    // A name that is not known leaves the zone as it was.
    try std.testing.expectEqualStrings("Asia/Jerusalem", w.name(&buf));
}
