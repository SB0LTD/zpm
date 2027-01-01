//! A folder for tests under the user's temporary folder.
const std = @import("std");
const sys = @import("studio_services").sys;

pub const Temp = struct {
    buf: [sys.path_max]u8 = undefined,
    len: usize = 0,

    pub fn init(t: *Temp) !void {
        const base = try sys.tempDir(&t.buf);
        t.len = base.len + (try std.fmt.bufPrint(t.buf[base.len..], sys.local("\\studio-know-{x}"), .{sys.randomU64()})).len;
        try sys.makeDirs(t.path());
    }
    pub fn path(t: *const Temp) []const u8 {
        return t.buf[0..t.len];
    }
    pub fn sub(t: *const Temp, out: []u8, name: []const u8) []const u8 {
        const p = sys.join(out, t.path(), name) catch unreachable;
        if (sys.separator != '\\') std.mem.replaceScalar(u8, out[t.len..p.len], '\\', sys.separator);
        return p;
    }
    pub fn write(t: *const Temp, name: []const u8, bytes: []const u8) !void {
        var buf: [sys.path_max]u8 = undefined;
        const p = t.sub(&buf, name);
        try sys.makeDirs(sys.dirName(p));
        try sys.writeFileAtomic(p, bytes);
    }
    pub fn deinit(t: *Temp) void {
        // Only ever our own folder.
        if (std.mem.find(u8, t.path(), sys.local("\\studio-know-")) != null) wipe(t.path(), 0);
    }

    fn wipe(dir: []const u8, depth: u32) void {
        if (depth > 8) return;
        // From the start after every removal: the listing changes.
        while (true) {
            var d: sys.Dir = .{};
            d.open(dir) catch return;
            const e = (d.next() catch null) orelse {
                d.close();
                break;
            };
            var buf: [sys.path_max]u8 = undefined;
            const p = sys.join(&buf, dir, e.name) catch return d.close();
            const folder = e.directory;
            const link = e.reparse;
            d.close();
            if (link) return;
            if (folder) wipe(p, depth + 1) else sys.removeFile(p) catch return;
            if (sys.exists(p)) return;
        }
        sys.removeEmptyDir(dir) catch {};
    }
};
