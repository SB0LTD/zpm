//! What paths.sig asks of macOS. Handles are file descriptors.
//!
//! The system has no one call that refuses links at every level on all the
//! versions served here (O_NOFOLLOW_ANY stops at a link too, but says
//! nothing about mounts), so a path is opened one name at a time, each below
//! the folder opened before it, with O_NOFOLLOW. What was opened is then
//! looked at by its descriptor. So there is no gap between a check and the
//! open, and renaming a folder on the way leads nowhere else.
//!
//! Names are compared by the file system: any case, and letters that are
//! put together in another way, are the same name there. Text alone can not
//! tell that, so closed places are also known by their file number, and
//! rules look at the name F_GETPATH gives.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const paths = @import("paths.sig");
const sys = services.sys;
const text = services.text;
const c = std.c;
const Error = paths.Error;
const Fd = c.fd_t;

/// A path as a C string. MAXPATHLEN is 1024 with its zero.
pub const PathZ = [1025]u8;
pub fn z(path: []const u8, out: *PathZ) Error![*:0]const u8 {
    if (path.len >= out.len) return error.PathTooLong;
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.BadName;
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
    return @ptrCast(out);
}

/// What the last call said (sys/errno.h).
pub fn failure() Error {
    return of(c._errno().*);
}
pub fn of(code: c_int) Error {
    return switch (code) {
        2 => error.NotFound,
        1, 13 => error.AccessDenied, // EPERM is also the privacy settings
        16, 26 => error.InUse,
        17 => error.Exists,
        20 => error.NotAFolder,
        // (a socket can not be opened)
        21, 102 => error.NotAFile,
        28, 69 => error.DiskFull,
        30 => error.ReadOnly,
        62 => error.Link,
        63 => error.PathTooLong,
        92 => error.BadName,
        else => error.IoFailed,
    };
}
pub fn interrupted() bool {
    return c._errno().* == 4;
}
/// The file system has no such call: ENOTSUP, EOPNOTSUPP, EINVAL.
pub fn unsupported() bool {
    const code = c._errno().*;
    return code == 45 or code == 102 or code == 22;
}

pub fn close(h: Fd) void {
    _ = c.close(h);
}

pub fn status(h: Fd) Error!c.Stat {
    var st: c.Stat = undefined;
    if (c.fstat(h, &st) != 0) return failure();
    return st;
}
pub fn isKind(st: *const c.Stat, kind: u32) bool {
    return (@as(u32, st.mode) & c.S.IFMT) == kind;
}
pub fn idOf(st: *const c.Stat) paths.Identity {
    var id: paths.Identity = .{ .volume = @as(u32, @bitCast(st.dev)) };
    std.mem.writeInt(u64, id.file[0..8], st.ino, .little);
    return id;
}
pub fn isFolder(h: Fd) Error!bool {
    const st = try status(h);
    return isKind(&st, c.S.IFDIR);
}
pub fn size(h: Fd) Error!u64 {
    const st = try status(h);
    return @intCast(@max(st.size, 0));
}

/// Some bytes from where the file is; 0 at its end.
pub fn read(h: Fd, out: []u8) Error!usize {
    while (true) {
        const n = c.read(h, out.ptr, out.len);
        if (n >= 0) return @intCast(n);
        if (!interrupted()) return failure();
    }
}

/// A request as a path with `/` only. Both slashes separate, as in every
/// other place where a model names a file; so a name with a `\` in it, which
/// macOS would allow, can not be reached.
pub fn absolute(request: []const u8, out: *[sys.path_max]u8) Error![]const u8 {
    var n: usize = 0;
    var rest = request;
    if (rest[0] == '~' and (rest.len == 1 or isSlash(rest[1]))) {
        // (a folder called "~" is never what is meant)
        const home = sys.env("HOME", out) orelse return error.Outside;
        if (home.len == 0 or home[0] != '/') return error.Outside;
        n = home.len;
        rest = rest[1..];
    } else if (rest.len >= 3 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':' and isSlash(rest[2])) {
        // A path of Windows. Here it would make a folder called "C:".
        return error.Outside;
    } else for ([_][]const u8{ "/tmp", "/var", "/etc" }) |link| {
        // The system's own links: shares stand under the real names.
        if (!text.eqlFold(rest[0..@min(link.len, rest.len)], link) or (rest.len > link.len and !isSlash(rest[link.len]))) continue;
        const real = "/private";
        @memcpy(out[0..real.len], real);
        n = real.len;
        break;
    }
    if (n + rest.len > out.len) return error.PathTooLong;
    std.mem.copyForwards(u8, out[n..][0..rest.len], rest);
    n += rest.len;
    std.mem.replaceScalar(u8, out[0..n], '\\', '/');
    return out[0..n];
}
fn isSlash(ch: u8) bool {
    return ch == '/' or ch == '\\';
}

pub fn validName(part: []const u8) bool {
    if (part.len == 0 or part.len > 255) return false;
    if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    for (part) |ch| if (ch < 0x20 or ch == 0x7f or ch == '/' or ch == '\\') return false;
    // The way to the other streams of a file.
    return !text.eqlFold(part, "..namedfork");
}

/// Places of the system for keys and permissions; a path with one of them
/// in it is closed, whatever is shared.
const closed = [_][]const u8{
    "/library/keychains",
    "/library/cookies",
    "/library/application support/com.apple.tcc",
    "/private/var/db/dslocal",
};
pub fn isClosed(path: []const u8) bool {
    for (path, 0..) |ch, at| {
        if (ch != '/') continue;
        const rest = path[at..];
        for (closed) |place| {
            if (rest.len >= place.len and text.eqlFold(rest[0..place.len], place) and (rest.len == place.len or rest[place.len] == '/')) return true;
        }
    }
    return false;
}

// ── Opening ──

/// Open `rest` below an open folder, one name after the other. With
/// `shares` no folder on the way may be one of its closed ones.
pub fn openBelow(root: Fd, rest: []const u8, kind: paths.Kind, mode: paths.Mode, shares: ?*const paths.Shares) Error!Fd {
    const top = try status(root);
    var at = root;
    defer if (at != root) close(at);
    var it = std.mem.tokenizeScalar(u8, rest, '/');
    var part = it.next() orelse return error.BadName;
    while (it.next()) |following| {
        // (as on Windows: below a file there is nothing)
        const h = openOne(at, part, .folder, .existing, top.dev, shares) catch |err| return if (err == error.NotAFolder) error.NotFound else err;
        if (at != root) close(at);
        at = h;
        part = following;
    }
    return openOne(at, part, kind, mode, top.dev, shares);
}

fn openOne(parent: Fd, part: []const u8, kind: paths.Kind, mode: paths.Mode, volume: @FieldType(c.Stat, "dev"), shares: ?*const paths.Shares) Error!Fd {
    if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or text.eqlFold(part, "..namedfork")) return error.BadName;
    var buf: PathZ = undefined;
    const name = try z(part, &buf);
    if (mode == .create_new) return create(parent, part, 0o666);
    if (mode == .folder_or_new and c.mkdirat(parent, name, 0o777) != 0 and c._errno().* != 17) return failure();
    const flags: c.O = .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .CLOEXEC = true,
        .DIRECTORY = kind == .folder,
        // A pipe with nobody at the other end would wait for ever.
        .NONBLOCK = kind == .file,
    };
    const h = while (true) {
        const got = c.openat(parent, name, flags);
        if (got >= 0) break got;
        if (interrupted()) continue;
        const err = failure();
        // Whether a link or "not a folder" is said of a link to a folder is
        // not written down anywhere: look.
        if (err == error.NotAFolder) {
            var st: c.Stat = undefined;
            if (c.fstatat(parent, name, &st, c.AT.SYMLINK_NOFOLLOW) == 0 and isKind(&st, c.S.IFLNK)) return error.Link;
        }
        return err;
    };
    errdefer close(h);
    const st = try status(h);
    if (kind == .file) {
        if (!isKind(&st, c.S.IFREG)) return error.NotAFile;
    } else if (!isKind(&st, c.S.IFDIR)) return error.NotAFolder;
    // Another disk is mounted here.
    if (st.dev != volume) return error.Link;
    if (shares) |s| {
        const id = idOf(&st);
        for (s.guarded[0..s.guarded_len]) |*g| if (std.meta.eql(g.id, id)) return error.Protected;
    }
    return h;
}

/// A new file for reading and writing; `mode` is cut by the user's umask.
pub fn create(parent: Fd, part: []const u8, mode: u16) Error!Fd {
    var buf: PathZ = undefined;
    const name = try z(part, &buf);
    const flags: c.O = .{ .ACCMODE = .RDWR, .NOFOLLOW = true, .CLOEXEC = true, .CREAT = true, .EXCL = true };
    while (true) {
        const h = c.openat(parent, name, flags, @as(c_uint, mode));
        if (h >= 0) return h;
        if (!interrupted()) return failure();
    }
}

/// A folder by full path, links included: only for the user's own choice.
pub fn openPath(path: []const u8) Error!Fd {
    if (path.len == 0 or path[0] != '/') return error.NotLocal;
    var buf: PathZ = undefined;
    const name = try z(path, &buf);
    const flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    while (true) {
        const h = c.open(name, flags);
        if (h >= 0) return h;
        if (!interrupted()) return failure();
    }
}

/// The real path: no links in it, and the names as they are on the disk.
pub fn finalPath(h: Fd, out: *[sys.path_max]u8) Error![]const u8 {
    var buf: [1024]u8 = @splat(0);
    if (c.fcntl(h, c.F.GETPATH, @as([*]u8, &buf)) == -1) return failure();
    const name = buf[0 .. std.mem.findScalar(u8, &buf, 0) orelse return error.PathTooLong];
    if (name.len == 0 or name[0] != '/') return error.NotLocal;
    if (name.len > out.len) return error.PathTooLong;
    if (!std.unicode.utf8ValidateSlice(name)) return error.BadName;
    @memcpy(out[0..name.len], name);
    return out[0..name.len];
}
/// The same for what was opened as `rest` below `root`. A file with several
/// names (hard links) may be given any of them by the system: then its
/// folder says where it is.
pub fn nameOf(root: Fd, rest: []const u8, h: Fd, out: *[sys.path_max]u8) Error![]const u8 {
    const st = try status(h);
    if (isKind(&st, c.S.IFDIR) or st.nlink <= 1) return finalPath(h, out);
    const cut = std.mem.findScalarLast(u8, rest, '/');
    const folder = if (cut) |at| try openBelow(root, rest[0..at], .folder, .existing, null) else root;
    defer if (folder != root) close(folder);
    const base = try finalPath(folder, out);
    const name = if (cut) |at| rest[at + 1 ..] else rest;
    const n = base.len + 1 + name.len;
    if (n > out.len) return error.PathTooLong;
    out[base.len] = '/';
    @memcpy(out[base.len + 1 .. n], name);
    return out[0..n];
}

// ── Disks ──

/// struct statfs of sys/mount.h with 64-bit file numbers; the same on both
/// processors, 2168 bytes.
const Volume = extern struct {
    block: u32,
    io: i32,
    blocks: u64,
    free: u64,
    available: u64,
    files: u64,
    files_free: u64,
    id: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    subtype: u32,
    type_name: [16]u8,
    mounted_on: [1024]u8,
    mounted_from: [1024]u8,
    flags_more: u32,
    reserved: [7]u32,
};
comptime {
    std.debug.assert(@sizeOf(Volume) == 2168);
}
const Calls = struct {
    extern "c" fn fstatfs(c_int, *Volume) c_int;
    extern "c" fn @"fstatfs$INODE64"(c_int, *Volume) c_int;
};
const fstatfs = if (builtin.cpu.arch == .x86_64) Calls.@"fstatfs$INODE64" else Calls.fstatfs;

/// The folder is on a disk of this computer, and not the whole of one.
pub fn local(h: Fd, path: []const u8, whole: *bool) Error!void {
    var v: Volume = undefined;
    if (fstatfs(h, &v) != 0) return failure();
    if ((v.flags & 0x1000) == 0) return error.NotLocal; // MNT_LOCAL
    const top = v.mounted_on[0 .. std.mem.findScalar(u8, &v.mounted_on, 0) orelse 0];
    whole.* = path.len <= 1 or std.mem.eql(u8, path, top);
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "paths: names and requests on a Mac" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    for ([_][]const u8{ "a.txt", "a:b", "CON", "a.", " a", "..a", ".env", "\u{5d0}" }) |name| try testing.expect(validName(name));
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "a\x01", "a\x7f", "..namedfork", "..NamedFork", "x" ** 256 }) |name| try testing.expect(!validName(name));
    var out: [sys.path_max]u8 = undefined;
    try testing.expectEqualStrings("/private/tmp/a", try absolute("/tmp/a", &out));
    try testing.expectEqualStrings("/private/var", try absolute("/var", &out));
    try testing.expectEqualStrings("/variable/a", try absolute("/variable\\a", &out));
    try testing.expectEqualStrings("a/~/b", try absolute("a/~/b", &out));
    try testing.expectEqualStrings("~a", try absolute("~a", &out));
    try testing.expectError(error.Outside, absolute("C:\\x", &out));
    if (absolute("~/x", &out)) |p| try testing.expect(p[0] == '/' and std.mem.endsWith(u8, p, "/x")) else |err| try testing.expectEqual(error.Outside, err);
    try testing.expect(isClosed("/Users/x/Library/KEYCHAINS/login.keychain-db") and isClosed("/Library/Keychains"));
    try testing.expect(!isClosed("/Users/x/Library/Keychains-old/a") and !isClosed("/Users/x/src"));
}
