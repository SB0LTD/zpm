//! The two questions an export asks the disk besides reading and writing
//! files: how much room is left, and please make this folder.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;
const linux = std.os.linux;

const Win = struct {
    extern "kernel32" fn GetDiskFreeSpaceExW([*:0]const u16, ?*u64, ?*u64, ?*u64) callconv(.winapi) c_int;
    extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
};

/// (sys/mount.h: 2168 bytes on both processors; on Intel the function has
/// another name)
const Mac = struct {
    const Statfs = extern struct { bsize: u32, iosize: i32, blocks: u64, free: u64, available: u64, rest: [2136]u8 align(8) };
    comptime {
        std.debug.assert(@sizeOf(Statfs) == 2168);
    }
    extern "c" fn statfs([*:0]const u8, *Statfs) c_int;
    extern "c" fn @"statfs$INODE64"([*:0]const u8, *Statfs) c_int;
    const room = if (builtin.cpu.arch == .x86_64) @"statfs$INODE64" else statfs;
};

const Wide = struct {
    buf: [4096:0]u16 = undefined,
    fn of(w: *Wide, path: []const u8) ?[*:0]const u16 {
        if (path.len == 0 or path.len >= w.buf.len) return null;
        const n = std.unicode.utf8ToUtf16Le(&w.buf, path) catch return null;
        for (w.buf[0..n]) |*c| if (c.* == '/') {
            c.* = '\\';
        };
        w.buf[n] = 0;
        return &w.buf;
    }
};

pub fn parent(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) : (i -= 1) if (path[i - 1] == '/' or (windows and path[i - 1] == '\\')) {
        // Keep the slash of a root folder.
        const root = i == 1 or (windows and i == 3 and path[1] == ':');
        return path[0..if (root) i else i - 1];
    };
    return ".";
}

/// Bytes this user may still write in `folder`; null when the system does not say.
pub fn freeSpace(folder: []const u8) ?u64 {
    if (windows) {
        var wide: Wide = .{};
        var free: u64 = 0;
        const p = wide.of(folder) orelse return null;
        return if (Win.GetDiskFreeSpaceExW(p, &free, null, null) != 0) free else null;
    }
    if (builtin.os.tag == .linux and @sizeOf(usize) == 8) {
        // struct statfs: type, block size, blocks, free, free for users, ...
        var info: [32]u64 = @splat(0);
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{folder}, 0) catch return null;
        if (linux.errno(linux.syscall2(.statfs, @intFromPtr(z.ptr), @intFromPtr(&info))) != .SUCCESS) return null;
        return std.math.mul(u64, info[1], info[4]) catch null;
    }
    if (mac) {
        var info: Mac.Statfs = undefined;
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{folder}, 0) catch return null;
        return if (Mac.room(z.ptr, &info) == 0) info.available *| info.bsize else null;
    }
    return null;
}

pub fn isFolder(path: []const u8) bool {
    if (windows) {
        var wide: Wide = .{};
        const a = Win.GetFileAttributesW(wide.of(path) orelse return false);
        return a != 0xffffffff and a & 0x10 != 0;
    }
    if (builtin.os.tag == .linux) {
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
        const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        _ = linux.close(@intCast(rc));
        return true;
    }
    if (mac) {
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
        var info: std.c.Stat = undefined;
        return std.c.stat(z.ptr, &info) == 0 and std.c.S.ISDIR(info.mode);
    }
    return false;
}

/// Makes one folder; its parent must exist. True when it exists afterwards.
pub fn makeFolder(path: []const u8) bool {
    if (isFolder(path)) return true;
    if (windows) {
        var wide: Wide = .{};
        return Win.CreateDirectoryW(wide.of(path) orelse return false, null) != 0;
    }
    if (builtin.os.tag == .linux) {
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
        return linux.errno(linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755)) == .SUCCESS;
    }
    if (mac) {
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
        return std.c.mkdir(z.ptr, 0o755) == 0;
    }
    return false;
}

pub const PathError = error{ PathEmpty, PathTooLong, PathHasControl, PathGoesUp, PathPartTooLong };

/// Refuses "..", control characters and names over 255 characters.
pub fn checkPath(path: []const u8) PathError!void {
    if (path.len == 0) return error.PathEmpty;
    if (path.len > 3000) return error.PathTooLong;
    for (path) |c| if (c < 32 or c == 127) return error.PathHasControl;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.PathGoesUp;
        if (part.len > 255) return error.PathPartTooLong;
    }
}

test "disk: parents and path rules" {
    try std.testing.expectEqualStrings("a/b", parent("a/b/c.gguf"));
    try std.testing.expectEqualStrings(".", parent("c.gguf"));
    try std.testing.expectEqualStrings("/", parent("/c"));
    if (windows) {
        try std.testing.expectEqualStrings("C:\\", parent("C:\\c"));
        try std.testing.expect(freeSpace(".").? > 0);
        try std.testing.expect(isFolder("."));
    }
    if (mac) {
        try std.testing.expect(freeSpace(".").? > 0);
        try std.testing.expect(isFolder(".") and !isFolder("none of this name"));
    }
    try checkPath("C:/models/out..v2.gguf");
    try std.testing.expectError(error.PathGoesUp, checkPath("C:/models/../out.gguf"));
    try std.testing.expectError(error.PathHasControl, checkPath("a\nb"));
    try std.testing.expectError(error.PathPartTooLong, checkPath("a/" ++ "x" ** 256));
}
