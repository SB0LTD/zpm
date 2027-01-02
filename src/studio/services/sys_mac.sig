//! What sys.sig promises, on macOS: libc calls only. Paths are "/" paths,
//! taken as they are; nothing here turns a backslash into a slash, because
//! there it is an ordinary character of a name.
const std = @import("std");
const builtin = @import("builtin");
const db_file = @import("db_file");
const sys = @import("sys.sig");
const c = std.c;

const Error = sys.Error;
const FileError = sys.FileError;
const path_max = sys.path_max;
const Z = [path_max + 1]u8;

/// struct statfs with 64-bit inodes, <sys/mount.h>: 2168 bytes on both
/// processors; on Intel its function has another name.
const Statfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};
comptime {
    std.debug.assert(@sizeOf(Statfs) == 2168);
}
const C = struct {
    extern "c" fn statfs(path: [*:0]const u8, out: *Statfs) c_int;
    const Order = *const fn (*const *c.dirent, *const *c.dirent) callconv(.c) c_int;
    extern "c" fn scandir(path: [*:0]const u8, list: *?[*]*c.dirent, select: ?*const fn (*const c.dirent) callconv(.c) c_int, order: ?Order) c_int;
    extern "c" fn @"scandir$INODE64"(path: [*:0]const u8, list: *?[*]*c.dirent, select: ?*const fn (*const c.dirent) callconv(.c) c_int, order: ?Order) c_int;
    extern "c" fn @"statfs$INODE64"(path: [*:0]const u8, out: *Statfs) c_int;
    extern "c" fn confstr(name: c_int, out: ?[*]u8, len: usize) usize;
};
const scandir = if (builtin.cpu.arch == .x86_64) C.@"scandir$INODE64" else C.scandir;
const statfs = if (builtin.cpu.arch == .x86_64) C.@"statfs$INODE64" else C.statfs;
const user_temp_dir = 65537; // _CS_DARWIN_USER_TEMP_DIR
const flag_hidden = 0x8000; // UF_HIDDEN

fn lastError() Error {
    return switch (c.errno(@as(c_int, -1))) {
        .NOENT, .NOTDIR => error.NotFound,
        .ACCES, .PERM, .ROFS => error.AccessDenied,
        .NAMETOOLONG => error.PathTooLong,
        .ILSEQ => error.InvalidPath, // not Unicode, which APFS asks for
        else => error.IoFailed,
    };
}
fn is(what: c.E) bool {
    return c.errno(@as(c_int, -1)) == what;
}

fn terminated(path: []const u8, out: *Z) Error![:0]const u8 {
    if (path.len == 0) return error.InvalidPath;
    if (path.len > path_max) return error.PathTooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
    return out[0..path.len :0];
}

/// Since the computer started, time asleep included, whatever anybody does
/// to the clock on the wall.
pub fn monotonicMs() u64 {
    return @intCast(ms(now(.MONOTONIC_RAW)));
}
pub fn unixMs() i64 {
    return ms(now(.REALTIME));
}
fn now(clock: c.clockid_t) c.timespec {
    var t: c.timespec = undefined;
    if (c.clock_gettime(clock, &t) != 0) @panic("the system's clock failed");
    return t;
}
fn ms(t: c.timespec) i64 {
    return @as(i64, t.sec) * 1000 + @divFloor(@as(i64, t.nsec), 1_000_000);
}

pub fn random(out: []u8) void {
    if (out.len != 0) c.arc4random_buf(out.ptr, out.len); // (never fails)
}

pub fn native(path: []const u8, out: *sys.PathBuf) Error![]const u8 {
    var z: Z = undefined;
    const p = try terminated(path, &z);
    @memcpy(out[0..p.len], p);
    return out[0..p.len];
}

pub fn join(out: []u8, parent: []const u8, child: []const u8) Error![]const u8 {
    const bare = std.mem.trimEnd(u8, parent, "/");
    if (parent.len == 0 or bare.len + 1 + child.len > @min(out.len, path_max)) return error.PathTooLong;
    std.mem.copyForwards(u8, out[0..bare.len], bare);
    out[bare.len] = '/';
    @memcpy(out[bare.len + 1 ..][0..child.len], child);
    return out[0 .. bare.len + 1 + child.len];
}

/// "" above "/" and of a bare name, so that a walk upwards ends.
pub fn dirName(path: []const u8) []const u8 {
    const at = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return if (at == 0 and path.len > 1) path[0..1] else path[0..at];
}

/// A link is told as one; `directory` and `size` are of what it leads to (the
/// programs of Homebrew are all links), and nothing for a link to nowhere.
fn look(dir: c_int, name: [*:0]const u8) Error!struct { sys.Stat, c.Stat } {
    var s: c.Stat = undefined;
    if (c.fstatat(dir, name, &s, c.AT.SYMLINK_NOFOLLOW) != 0) return lastError();
    const link = c.S.ISLNK(s.mode);
    var there = s;
    const found = !link or c.fstatat(dir, name, &there, 0) == 0;
    return .{ .{
        .size = if (found and c.S.ISREG(there.mode)) @intCast(there.size) else 0,
        .directory = found and c.S.ISDIR(there.mode),
        .reparse = link,
        .modified_ms = ms(s.mtimespec),
    }, s };
}
pub fn stat(path: []const u8) Error!sys.Stat {
    var z: Z = undefined;
    return (try look(c.AT.FDCWD, (try terminated(path, &z)).ptr))[0];
}

pub fn freeSpace(path: []const u8) Error!u64 {
    var at = path;
    while (at.len > 1) {
        const bare = std.mem.trimEnd(u8, at, "/");
        if (stat(bare)) |info| {
            if (info.directory) break;
        } else |_| {}
        at = dirName(bare);
    }
    if (at.len == 0) return error.NotFound;
    var z: Z = undefined;
    var s: Statfs = undefined;
    if (statfs((try terminated(at, &z)).ptr, &s) != 0) return lastError();
    return s.bavail *| s.bsize;
}

pub fn makeDirs(path: []const u8) Error!void {
    if (stat(path)) |info| {
        if (!info.directory) return error.AccessDenied;
        return;
    } else |err| if (err != error.NotFound) return err;
    const bare = std.mem.trimEnd(u8, path, "/");
    const up = dirName(bare);
    if (up.len > 1 and up.len < bare.len) try makeDirs(up);
    var z: Z = undefined;
    if (c.mkdir((try terminated(bare, &z)).ptr, 0o777) == 0) return; // (less the umask)
    if (!is(.EXIST)) return lastError();
    if (!(try stat(bare)).directory) return error.AccessDenied;
}

pub fn removeFile(path: []const u8) Error!void {
    var z: Z = undefined;
    if (c.unlink((try terminated(path, &z)).ptr) == 0) return;
    const err = lastError();
    if (err != error.NotFound) return err;
}

/// A link to a folder is taken away itself, never what it leads to.
pub fn removeEmptyDir(path: []const u8) Error!void {
    var z: Z = undefined;
    const p = try terminated(path, &z);
    if (c.rmdir(p.ptr) == 0) return;
    const err = lastError();
    if (is(.NOTDIR) and (try stat(path)).reparse) return removeFile(path);
    return err;
}

pub fn env(name: [*:0]const u8, out: []u8) ?[]const u8 {
    const value = std.mem.span(c.getenv(name) orelse return null);
    if (value.len == 0 or value.len > out.len) return null;
    @memcpy(out[0..value.len], value);
    return out[0..value.len];
}

/// The user's own, which the system empties from time to time.
pub fn tempDir(out: []u8) Error![]const u8 {
    if (env("TMPDIR", out)) |dir| if (dir[0] == '/' and dir.len > 1) return std.mem.trimEnd(u8, dir, "/");
    const n = C.confstr(user_temp_dir, out.ptr, out.len); // (with its 0)
    if (n > out.len) return error.PathTooLong;
    if (n > 2) return std.mem.trimEnd(u8, out[0 .. n - 1], "/");
    if (out.len < 4) return error.PathTooLong;
    out[0..4].* = "/tmp".*;
    return out[0..4];
}

/// No slash at the end, except of "/" itself. Links are not followed.
pub fn fullPath(given: []const u8, out: []u8) Error![]const u8 {
    var own: Z = undefined; // (`given` may be in `out`)
    const path: []const u8 = try terminated(given, &own);
    var here: Z = undefined;
    const start: []const u8 = if (path[0] == '/') "" else from: {
        _ = c.getcwd(&here, here.len) orelse return lastError();
        break :from std.mem.sliceTo(&here, 0);
    };
    var n: usize = 0;
    for ([_][]const u8{ start, path }) |text| {
        var parts = std.mem.tokenizeScalar(u8, text, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                n = std.mem.findScalarLast(u8, out[0..n], '/') orelse 0;
                continue;
            }
            if (n + 1 + part.len > @min(out.len, path_max)) return error.PathTooLong;
            out[n] = '/';
            @memcpy(out[n + 1 ..][0..part.len], part);
            n += 1 + part.len;
        }
    }
    if (n != 0) return out[0..n];
    if (out.len == 0) return error.PathTooLong;
    out[0] = '/';
    return out[0..1];
}

/// In the order of the names, as Windows gives them: a Mac's file system has
/// none. libc reads and sorts the folder, and keeps the list until `close`.
pub const Dir = struct {
    handle: ?[*]*c.dirent = null,
    n: usize = 0,
    at: usize = 0,
    fd: c_int = -1,
    name_buf: [1024]u8 = undefined,

    pub const Entry = struct { name: []const u8, directory: bool, reparse: bool, hidden: bool, size: u64, modified_ms: i64, created_ms: i64 = 0 };

    pub fn open(self: *Dir, path: []const u8) Error!void {
        var z: Z = undefined;
        const p = try terminated(path, &z);
        const fd = c.open(p.ptr, .{ .DIRECTORY = true, .CLOEXEC = true });
        if (fd < 0) return lastError();
        const n = scandir(p.ptr, &self.handle, null, &inOrder);
        if (n < 0) {
            const err = lastError();
            _ = c.close(fd);
            self.handle = null;
            return err;
        }
        self.n = @intCast(n);
        self.at = 0;
        self.fd = fd;
    }
    fn inOrder(a: *const *c.dirent, b: *const *c.dirent) callconv(.c) c_int {
        const x = a.*.name[0..a.*.namlen];
        const y = b.*.name[0..b.*.namlen];
        for (x[0..@min(x.len, y.len)], y[0..@min(x.len, y.len)]) |i, j| {
            const k = std.ascii.toUpper(i);
            const l = std.ascii.toUpper(j);
            if (k != l) return if (k < l) -1 else 1;
        }
        if (x.len != y.len) return if (x.len < y.len) -1 else 1;
        return switch (std.mem.order(u8, x, y)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
    }

    pub fn next(self: *Dir) Error!?Entry {
        while (true) {
            if (self.at == self.n) return null;
            const e = self.handle.?[self.at];
            self.at += 1;
            const len: usize = e.namlen;
            if (len == 0 or len >= self.name_buf.len) return error.InvalidPath;
            @memcpy(self.name_buf[0..len], e.name[0..len]);
            self.name_buf[len] = 0;
            const name = self.name_buf[0..len];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidPath;
            const kind = e.type;
            const s, const all = look(self.fd, self.name_buf[0..len :0].ptr) catch |err| {
                if (err == error.NotFound) continue; // gone since it was listed
                // What is known without looking: that it is there.
                return .{ .name = name, .directory = kind == c.DT.DIR, .reparse = kind == c.DT.LNK, .hidden = name[0] == '.', .size = 0, .modified_ms = 0 };
            };
            return .{
                .name = name,
                .directory = s.directory,
                .reparse = s.reparse,
                .hidden = name[0] == '.' or all.flags & flag_hidden != 0,
                .size = s.size,
                .modified_ms = s.modified_ms,
                .created_ms = ms(all.birthtimespec),
            };
        }
    }

    pub fn close(self: *Dir) void {
        if (self.handle) |l| {
            for (l[0..self.n]) |e| c.free(e);
            c.free(@ptrCast(l));
            _ = c.close(self.fd);
        }
        self.* = .{};
    }
};

/// Only files: opening a pipe would wait for its other side, and a folder
/// opens but has nothing to read.
pub fn openRead(path: []const u8) FileError!db_file.File {
    var z: Z = undefined;
    const p = try terminated(path, &z);
    var s: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, p.ptr, &s, 0) != 0) return if (lastError() == error.NotFound) error.NotFound else error.FileOpenFailed;
    if (!c.S.ISREG(s.mode)) return error.FileOpenFailed;
    return db_file.File.openReadShared(p);
}

/// Here and not through db_file: a file of the user's keeps its rights (a
/// script stays one that can be run), and a disk that cannot promise more
/// than fsync, such as one in the network, is good enough.
pub fn writeFileAtomic(path: []const u8, bytes: []const u8) FileError!void {
    var a: Z = undefined;
    var b: Z = undefined;
    var temp_buf: [path_max]u8 = undefined;
    const temp = try terminated(try sys.suffixed(&temp_buf, path, ".new"), &a);
    const target = try terminated(path, &b);
    try removeFile(temp);
    const fd = c.open(temp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) return error.FileOpenFailed;
    errdefer _ = c.unlink(temp.ptr);
    {
        defer _ = c.close(fd);
        var rest = bytes;
        while (rest.len != 0) {
            const n = c.write(fd, rest.ptr, @min(rest.len, 1 << 30));
            if (n < 0 and is(.INTR)) continue;
            if (n <= 0) return error.FileWriteFailed;
            rest = rest[@intCast(n)..];
        }
        var old: c.Stat = undefined;
        if (c.fstatat(c.AT.FDCWD, target.ptr, &old, 0) == 0 and c.S.ISREG(old.mode)) _ = c.fchmod(fd, old.mode & 0o777);
        try settle(fd);
    }
    if (c.rename(temp.ptr, target.ptr) != 0) return error.FileRenameFailed;
    settleFolder(path);
}
fn settle(fd: c_int) FileError!void {
    if (c.fcntl(fd, c.F.FULLFSYNC, @as(c_int, 0)) == 0) return;
    while (c.fsync(fd) != 0) if (!is(.INTR)) return error.FileSyncFailed;
}
/// The new name itself. It is there already: a failure changes nothing now.
fn settleFolder(path: []const u8) void {
    const up = dirName(path);
    var z: Z = undefined;
    const p = terminated(if (up.len == 0) "." else up, &z) catch return;
    const fd = c.open(p.ptr, .{ .DIRECTORY = true, .CLOEXEC = true });
    if (fd < 0) return;
    _ = c.fsync(fd);
    _ = c.close(fd);
}

pub fn moveFile(from: []const u8, to: []const u8) FileError!void {
    var a: Z = undefined;
    var b: Z = undefined;
    if (c.rename((try terminated(from, &a)).ptr, (try terminated(to, &b)).ptr) != 0) return error.FileRenameFailed;
    settleFolder(to);
    settleFolder(from);
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const mac = builtin.os.tag == .macos;

test "sys on macOS: paths" {
    if (!mac) return error.SkipZigTest;
    var buf: [path_max]u8 = undefined;
    try testing.expectEqualStrings("/m/a.gguf", try sys.join(&buf, "/m/", "a.gguf"));
    try testing.expectEqualStrings("/a", try sys.join(&buf, "/", "a"));
    try testing.expectError(error.PathTooLong, sys.join(&buf, "", "a"));
    try testing.expectEqualStrings("a\\b", sys.baseName("/m/a\\b"));
    try testing.expectEqualStrings("/", sys.dirName("/m"));
    try testing.expectEqualStrings("", sys.dirName("/"));
    try testing.expectEqualStrings("", sys.dirName("m"));
    try testing.expectEqualStrings("/a/c", try sys.fullPath("/a/./b//../c/", &buf));
    try testing.expectEqualStrings("/", try sys.fullPath("/../..", &buf));
    try testing.expect((try sys.fullPath("x", &buf))[0] == '/');
    try testing.expectEqualStrings("refs/main", sys.local("refs\\main"));
}

test "sys on macOS: a folder's names come in order" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const support = @import("test_support.sig");
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    for ([_][]const u8{ "b.txt", "a10", "C", "a2", "_z", "A3" }) |name| try temp.write(name, "x");
    var dir: sys.Dir = .{};
    try dir.open(temp.path());
    defer dir.close();
    var out: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    while (try dir.next()) |e| try w.print("{s} ", .{e.name});
    try std.testing.expectEqualStrings("a10 a2 A3 b.txt C _z ", w.buffered());
}

test "sys on macOS: links, rights and replacing" {
    if (!mac) return error.SkipZigTest;
    const support = @import("test_support.sig");
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    try temp.write("real/run.sh", "one");
    var a: [path_max]u8 = undefined;
    var b: [path_max]u8 = undefined;
    var za: Z = undefined;
    var zb: Z = undefined;
    const run = temp.sub(&a, "real/run.sh");
    try testing.expectEqual(0, c.fchmodat(c.AT.FDCWD, (try terminated(run, &za)).ptr, 0o755, 0));
    try sys.writeFileAtomic(run, "two!");
    var s: c.Stat = undefined;
    try testing.expectEqual(0, c.fstatat(c.AT.FDCWD, (try terminated(run, &za)).ptr, &s, 0));
    try testing.expect(s.mode & 0o777 == 0o755 and s.size == 4);

    const link = temp.sub(&b, "link");
    try testing.expectEqual(0, c.symlink("real", (try terminated(link, &zb)).ptr));
    const seen = try sys.stat(link);
    try testing.expect(seen.reparse and seen.directory and seen.size == 0);
    var dir: sys.Dir = .{};
    try dir.open(temp.path());
    var n: usize = 0;
    while (try dir.next()) |e| : (n += 1) try testing.expect(e.directory and e.reparse == std.mem.eql(u8, e.name, "link"));
    dir.close();
    try testing.expectEqual(2, n);
    try sys.removeEmptyDir(link);
    try testing.expect(!sys.exists(link) and sys.exists(run));
    // A program of Homebrew: a link to the file. And one to nowhere.
    try testing.expectEqual(0, c.symlink("real/run.sh", (try terminated(link, &zb)).ptr));
    const program = try sys.stat(link);
    try testing.expect(program.reparse and !program.directory and program.size == 4);
    try testing.expectEqual(0, c.unlink((try terminated(link, &zb)).ptr));
    try testing.expectEqual(0, c.symlink("nowhere", (try terminated(link, &zb)).ptr));
    const lost = try sys.stat(link);
    try testing.expect(lost.reparse and !lost.directory and lost.size == 0);
    try testing.expectError(error.FileOpenFailed, sys.openRead(temp.path()));
    try testing.expectError(error.NotFound, sys.openRead(link));
    try testing.expect(try sys.freeSpace(link) > 0);
    try testing.expect(sys.unixMs() - (try sys.stat(run)).modified_ms < 60_000);
}
