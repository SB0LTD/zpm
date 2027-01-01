//! File system, clock and random helpers for the studio services: Windows
//! here, macOS in sys_mac.sig.
//! No heap: every result goes into caller storage. Paths are UTF-8; long
//! absolute paths take the \\?\ form so the 260-character limit never cuts a
//! model cache path short.
const std = @import("std");
const w32 = @import("win32");
const db_file = @import("db_file");
const on_mac = @import("sys_mac.sig");
const mac = @import("builtin").os.tag == .macos;

/// Longest UTF-8 path the services accept.
pub const path_max: usize = 1024;

pub const Error = error{ PathTooLong, InvalidPath, NotFound, AccessDenied, IoFailed };

const FileAttributeData = extern struct {
    attributes: u32 = 0,
    created: w32.FILETIME = .{},
    accessed: w32.FILETIME = .{},
    written: w32.FILETIME = .{},
    size_high: u32 = 0,
    size_low: u32 = 0,
};
const Win = struct {
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetFileAttributesExW([*:0]const u16, u32, *FileAttributeData) callconv(.winapi) c_int;
    extern "kernel32" fn GetDiskFreeSpaceExW([*:0]const u16, ?*u64, ?*u64, ?*u64) callconv(.winapi) c_int;
    extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn RemoveDirectoryW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, ?[*]u16, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetTempPathW(u32, [*]u16) callconv(.winapi) u32;
    extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*anyopaque) callconv(.winapi) u32;
};
const attr_directory: u32 = 0x10;
const attr_reparse: u32 = 0x400;
const attr_hidden: u32 = 0x2;

/// What stands between the parts of a path, and a path written down in the
/// program with backslashes, as this system wants it.
pub const separator: u8 = if (mac) '/' else '\\';
pub fn local(comptime path: []const u8) *const [path.len]u8 {
    return comptime own: {
        @setEvalBranchQuota(10_000);
        var out: [path.len]u8 = path[0..path.len].*;
        for (&out) |*c| if (c.* == '\\') {
            c.* = separator;
        };
        const done = out;
        break :own &done;
    };
}

/// Milliseconds since boot; never steps backwards.
pub fn monotonicMs() u64 {
    if (mac) return on_mac.monotonicMs();
    return Win.GetTickCount64();
}

/// Milliseconds since 1970 (UTC).
pub fn unixMs() i64 {
    if (mac) return on_mac.unixMs();
    var ft: w32.FILETIME = .{};
    w32.GetSystemTimeAsFileTime(&ft);
    return fileTimeMs(ft);
}

pub fn unixSeconds() i64 {
    return @divFloor(unixMs(), 1000);
}

fn fileTimeMs(ft: w32.FILETIME) i64 {
    const ticks = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    return @as(i64, @intCast(ticks / 10_000)) - 11_644_473_600_000;
}

/// Fill `out` from the system generator. A failure stops the program: no key
/// or file identity may ever be made from predictable bytes.
pub fn random(out: []u8) void {
    if (mac) return on_mac.random(out);
    if (out.len == 0) return;
    if (w32.BCryptGenRandom(null, out.ptr, @intCast(out.len), 2) != 0) @panic("system random generator failed");
}

pub fn randomU64() u64 {
    var bytes: [8]u8 = undefined;
    random(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

pub const PathBuf = [path_max + 8]u8;
const WideBuf = [path_max + 16]u16;

/// The path the system calls take. Windows: backslashes only, and the \\?\ prefix for
/// long drive paths. Also what to hand to db_file.
pub fn native(path: []const u8, out: *PathBuf) Error![]const u8 {
    if (mac) return on_mac.native(path, out);
    if (path.len == 0) return error.InvalidPath;
    if (path.len > path_max) return error.PathTooLong;
    for (path) |c| if (c == 0) return error.InvalidPath;
    const drive = path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
    // Room for the suffixes the services add and for a directory's 8.3 rule.
    const long = drive and path.len >= 230;
    const at: usize = if (long) 4 else 0;
    if (long) out[0..4].* = "\\\\?\\".*;
    for (path, 0..) |c, i| out[at + i] = if (c == '/') '\\' else c;
    return out[0 .. at + path.len];
}

fn wide(path: []const u8, out: *WideBuf) Error![:0]const u16 {
    var native_buf: PathBuf = undefined;
    const text = try native(path, &native_buf);
    const len = std.unicode.utf8ToUtf16Le(out[0 .. out.len - 1], text) catch return error.InvalidPath;
    out[len] = 0;
    return out[0..len :0];
}

/// `child` within the folder `parent`, into `out`.
pub fn join(out: []u8, parent: []const u8, child: []const u8) Error![]const u8 {
    if (mac) return on_mac.join(out, parent, child);
    const bare = std.mem.trimEnd(u8, parent, "\\/");
    if (bare.len == 0 or bare.len + 1 + child.len > @min(out.len, path_max)) return error.PathTooLong;
    std.mem.copyForwards(u8, out[0..bare.len], bare);
    out[bare.len] = '\\';
    @memcpy(out[bare.len + 1 ..][0..child.len], child);
    return out[0 .. bare.len + 1 + child.len];
}

/// `base` ++ `suffix` into `out`.
pub fn suffixed(out: []u8, base: []const u8, suffix: []const u8) Error![]const u8 {
    if (base.len + suffix.len > @min(out.len, path_max)) return error.PathTooLong;
    std.mem.copyForwards(u8, out[0..base.len], base);
    @memcpy(out[base.len..][0..suffix.len], suffix);
    return out[0 .. base.len + suffix.len];
}

pub fn baseName(path: []const u8) []const u8 {
    const at = std.mem.findLastAny(u8, path, if (mac) "/" else "\\/") orelse return path;
    return path[at + 1 ..];
}

pub fn dirName(path: []const u8) []const u8 {
    if (mac) return on_mac.dirName(path);
    const at = std.mem.findLastAny(u8, path, "\\/") orelse return "";
    return path[0..at];
}

pub const Stat = struct {
    size: u64,
    directory: bool,
    /// A symbolic link, junction or other redirecting entry.
    reparse: bool,
    modified_ms: i64,
};

pub fn stat(path: []const u8) Error!Stat {
    if (mac) return on_mac.stat(path);
    var buf: WideBuf = undefined;
    const z = try wide(path, &buf);
    var data: FileAttributeData = .{};
    if (Win.GetFileAttributesExW(z.ptr, 0, &data) == 0) return lastError();
    return .{
        .size = (@as(u64, data.size_high) << 32) | data.size_low,
        .directory = data.attributes & attr_directory != 0,
        .reparse = data.attributes & attr_reparse != 0,
        .modified_ms = fileTimeMs(data.written),
    };
}

fn lastError() Error {
    return switch (Win.GetLastError()) {
        2, 3, 15, 21, 53, 67, 123, 161 => error.NotFound,
        5, 32 => error.AccessDenied,
        206 => error.PathTooLong,
        else => error.IoFailed,
    };
}

pub fn exists(path: []const u8) bool {
    _ = stat(path) catch return false;
    return true;
}

/// Free bytes for this user on the volume that holds `path`; the path itself
/// need not exist yet.
pub fn freeSpace(path: []const u8) Error!u64 {
    if (mac) return on_mac.freeSpace(path);
    var at = std.mem.trimEnd(u8, path, "\\/");
    while (at.len > 0) {
        if (stat(at)) |info| {
            if (info.directory) break;
        } else |_| {}
        const up = dirName(at);
        if (up.len == at.len) break;
        at = up;
    }
    if (at.len == 0) return error.NotFound;
    var with_slash: [path_max + 1]u8 = undefined;
    @memcpy(with_slash[0..at.len], at);
    with_slash[at.len] = '\\';
    var buf: WideBuf = undefined;
    const z = try wide(with_slash[0 .. at.len + 1], &buf);
    var free: u64 = 0;
    if (Win.GetDiskFreeSpaceExW(z.ptr, &free, null, null) == 0) return lastError();
    return free;
}

/// Create `path` and every missing parent.
pub fn makeDirs(path: []const u8) Error!void {
    if (mac) return on_mac.makeDirs(path);
    if (stat(path)) |info| {
        if (!info.directory) return error.AccessDenied;
        return;
    } else |err| if (err != error.NotFound) return err;
    const up = dirName(std.mem.trimEnd(u8, path, "\\/"));
    if (up.len > 2 and up.len < path.len) try makeDirs(up);
    var buf: WideBuf = undefined;
    const z = try wide(path, &buf);
    if (Win.CreateDirectoryW(z.ptr, null) == 0) {
        if (Win.GetLastError() == 183) return; // made by someone else meanwhile
        return lastError();
    }
}

/// Delete one file. Already gone counts as done.
pub fn removeFile(path: []const u8) Error!void {
    if (mac) return on_mac.removeFile(path);
    var buf: WideBuf = undefined;
    const z = try wide(path, &buf);
    if (Win.DeleteFileW(z.ptr) == 0) {
        const err = lastError();
        if (err != error.NotFound) return err;
    }
}

/// Delete one empty directory.
pub fn removeEmptyDir(path: []const u8) Error!void {
    if (mac) return on_mac.removeEmptyDir(path);
    var buf: WideBuf = undefined;
    const z = try wide(path, &buf);
    if (Win.RemoveDirectoryW(z.ptr) == 0) return lastError();
}

/// An environment variable as UTF-8, or null when unset or too long.
pub fn env(comptime name: []const u8, out: []u8) ?[]const u8 {
    if (mac) return on_mac.env("" ++ name, out);
    var buf: [path_max]u16 = undefined;
    const n = Win.GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral(name), &buf, buf.len);
    if (n == 0 or n >= buf.len) return null;
    var need: usize = 0;
    for (buf[0..n]) |unit| need += if (unit < 0x80) 1 else 3;
    if (need > out.len) return null;
    const len = std.unicode.utf16LeToUtf8(out, buf[0..n]) catch return null;
    return out[0..len];
}

pub fn tempDir(out: []u8) Error![]const u8 {
    if (mac) return on_mac.tempDir(out);
    var buf: [path_max]u16 = undefined;
    const n = Win.GetTempPathW(buf.len, &buf);
    if (n == 0 or n >= buf.len or @as(usize, n) * 3 > out.len) return error.PathTooLong;
    const len = std.unicode.utf16LeToUtf8(out, buf[0..n]) catch return error.InvalidPath;
    return std.mem.trimEnd(u8, out[0..len], "\\/");
}

/// The absolute form of `path` ("." and ".." resolved), without touching disk.
pub fn fullPath(path: []const u8, out: []u8) Error![]const u8 {
    if (mac) return on_mac.fullPath(path, out);
    var buf: WideBuf = undefined;
    const z = try wide(path, &buf);
    var full: WideBuf = undefined;
    const n = Win.GetFullPathNameW(z.ptr, full.len, &full, null);
    if (n == 0 or n >= full.len) return error.PathTooLong;
    if (@as(usize, n) * 3 > out.len) return error.PathTooLong;
    const len = std.unicode.utf16LeToUtf8(out, full[0..n]) catch return error.InvalidPath;
    return out[0..len];
}

/// Directory listing. The entry's name is valid until the next call.
pub const Dir = if (mac) on_mac.Dir else struct {
    handle: ?w32.HANDLE = null,
    data: w32.WIN32_FIND_DATAW = .{},
    pending: bool = false,
    name_buf: [w32.MAX_PATH * 3]u8 = undefined,

    pub const Entry = struct { name: []const u8, directory: bool, reparse: bool, hidden: bool, size: u64, modified_ms: i64, created_ms: i64 = 0 };

    pub fn open(self: *Dir, path: []const u8) Error!void {
        var pattern: [path_max + 2]u8 = undefined;
        const bare = std.mem.trimEnd(u8, path, "\\/");
        if (bare.len == 0) return error.InvalidPath;
        if (bare.len + 2 > path_max) return error.PathTooLong;
        @memcpy(pattern[0..bare.len], bare);
        pattern[bare.len..][0..2].* = "\\*".*;
        var buf: WideBuf = undefined;
        const z = try wide(pattern[0 .. bare.len + 2], &buf);
        const handle = w32.FindFirstFileW(z.ptr, &self.data);
        if (handle == w32.INVALID_HANDLE_VALUE) return lastError();
        self.handle = handle;
        self.pending = true;
    }

    /// The next entry, without "." and "..". A name that is not valid Unicode
    /// is an error rather than a skipped file.
    pub fn next(self: *Dir) Error!?Entry {
        while (true) {
            if (!self.pending and w32.FindNextFileW(self.handle.?, &self.data) == 0) {
                if (Win.GetLastError() == 18) return null; // no more files
                return error.IoFailed;
            }
            self.pending = false;
            const units = std.mem.sliceTo(&self.data.cFileName, 0);
            const len = std.unicode.utf16LeToUtf8(&self.name_buf, units) catch return error.InvalidPath;
            const name = self.name_buf[0..len];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{
                .name = name,
                .directory = self.data.dwFileAttributes & attr_directory != 0,
                .reparse = self.data.dwFileAttributes & attr_reparse != 0,
                .hidden = self.data.dwFileAttributes & attr_hidden != 0,
                .size = (@as(u64, self.data.nFileSizeHigh) << 32) | self.data.nFileSizeLow,
                .modified_ms = fileTimeMs(self.data.ftLastWriteTime),
                .created_ms = fileTimeMs(self.data.ftCreationTime),
            };
        }
    }

    pub fn close(self: *Dir) void {
        if (self.handle) |h| _ = w32.FindClose(h);
        self.handle = null;
    }
};

pub const FileError = db_file.Error || Error;

/// Read-only shared handle; the owner may rename or delete the file meanwhile.
pub fn openRead(path: []const u8) FileError!db_file.File {
    if (mac) return on_mac.openRead(path);
    var buf: PathBuf = undefined;
    return db_file.File.openReadShared(try native(path, &buf)) catch |err| {
        if (err == error.FileOpenFailed and !exists(path)) return error.NotFound;
        return err;
    };
}

/// Read a whole small file. FileReadFailed when it is larger than `out`.
pub fn readFile(path: []const u8, out: []u8) FileError![]u8 {
    var file = try openRead(path);
    defer file.close();
    const size = try file.length();
    if (size > out.len) return error.FileReadFailed;
    const total: usize = @intCast(size);
    var done: usize = 0;
    while (done < total) {
        const n = try file.readAt(done, out[done..total]);
        if (n == 0) return error.FileReadFailed;
        done += n;
    }
    return out[0..total];
}

/// Replace `path` with `bytes` in one step: after a crash the file holds
/// either the old content or the new, never a mixture.
pub fn writeFileAtomic(path: []const u8, bytes: []const u8) FileError!void {
    if (mac) return on_mac.writeFileAtomic(path, bytes);
    var temp_buf: [path_max]u8 = undefined;
    const temp = try suffixed(&temp_buf, path, ".new");
    var a: PathBuf = undefined;
    var b: PathBuf = undefined;
    {
        try removeFile(temp);
        var file = try db_file.File.createExclusive(try native(temp, &a));
        defer file.close();
        try file.appendAll(bytes);
        try file.sync();
    }
    errdefer removeFile(temp) catch {};
    try db_file.replaceAtomic(try native(temp, &a), try native(path, &b));
}

/// Give a file another name on the same disk, in place of what is there.
pub fn moveFile(from: []const u8, to: []const u8) FileError!void {
    if (mac) return on_mac.moveFile(from, to);
    var a: PathBuf = undefined;
    var b: PathBuf = undefined;
    try db_file.replaceAtomic(try native(from, &a), try native(to, &b));
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "sys: native paths" {
    if (mac) return error.SkipZigTest;
    var buf: PathBuf = undefined;
    try testing.expectEqualStrings("C:\\a\\b", try native("C:/a/b", &buf));
    var long: [300]u8 = @splat('x');
    long[0..3].* = "C:/".*;
    try testing.expectEqualStrings("\\\\?\\C:\\x", (try native(&long, &buf))[0..8]);
    try testing.expectError(error.InvalidPath, native("a\x00b", &buf));
    try testing.expectError(error.InvalidPath, native("", &buf));
}

test {
    if (mac) _ = on_mac;
}

test "sys: join, base and dir names" {
    if (mac) return error.SkipZigTest;
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("C:\\m\\a.gguf", try join(&buf, "C:\\m\\", "a.gguf"));
    try testing.expectEqualStrings("a.gguf", baseName("C:\\m/a.gguf"));
    try testing.expectEqualStrings("C:\\m", dirName("C:\\m\\a.gguf"));
}
