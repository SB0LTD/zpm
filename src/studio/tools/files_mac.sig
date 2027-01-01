//! How files.sig changes files on macOS.
//!
//! The new text is written beside the file, made durable and renamed over
//! it, so there is always the whole old text or the whole new one. The new
//! file takes over what belongs to the old: who may open it, its access
//! list, that it can be started, and its extended attributes (tags, where it
//! was downloaded from, a resource fork).
//!
//! A name is deleted here, not a file, and macOS has no "only if it is still
//! this one". So a name that goes away is first changed into one nobody
//! knows, looked at, and put back when it is not what was asked for.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const paths = @import("paths.sig");
const files = @import("files.sig");
const m = @import("paths_mac.sig");
const sys = services.sys;
const c = std.c;
const Files = files.Files;
const Error = files.Error;
const Fd = c.fd_t;

extern "c" fn fchflags(c_int, c_uint) c_int;
const hidden: u32 = 0x8000; // UF_HIDDEN of sys/stat.h

/// Folders above the last name, from the shared one down. `close` closes
/// what is not `root`.
const Spot = struct {
    root: Fd,
    parent: Fd,
    name: []const u8,

    fn find(shares: *const paths.Shares, place: paths.Place, make: bool) Error!Spot {
        const root = try paths.Shares.openShare(place);
        errdefer m.close(root);
        var parent = root;
        errdefer if (parent != root) m.close(parent);
        var it = std.mem.splitScalar(u8, place.rest, '/');
        var name = it.first();
        while (it.next()) |following| {
            // (one that is made is made in an open folder, so it can not
            // lie anywhere else)
            const h = try m.openBelow(parent, name, .folder, if (make) .folder_or_new else .existing, shares);
            if (parent != root) m.close(parent);
            parent = h;
            name = following;
        }
        if (name.len == 0) return error.NotAFile;
        var buf: [sys.path_max]u8 = undefined;
        try shares.notGuarded(try m.finalPath(parent, &buf));
        return .{ .root = root, .parent = parent, .name = name };
    }
    fn close(s: *const Spot) void {
        if (s.parent != s.root) m.close(s.parent);
        m.close(s.root);
    }
};

fn digestOf(h: Fd, buf: []u8) Error!files.Digest {
    return files.digest(try files.loadInto(h, buf));
}

/// The name still leads to the file that was looked at, and nobody wrote to
/// it since.
fn same(parent: Fd, name: [*:0]const u8, was: *const c.Stat) bool {
    var now: c.Stat = undefined;
    if (c.fstatat(parent, name, &now, c.AT.SYMLINK_NOFOLLOW) != 0) return false;
    return now.dev == was.dev and now.ino == was.ino and now.size == was.size and
        now.mtimespec.sec == was.mtimespec.sec and now.mtimespec.nsec == was.mtimespec.nsec;
}

/// See `Files.put`.
pub fn put(self: *Files, place: paths.Place, new: []const u8, before: ?files.Digest) Error!void {
    const spot = try Spot.find(&self.shares, place, before == null);
    defer spot.close();
    var name_buf: m.PathZ = undefined;
    const name = try m.z(spot.name, &name_buf);
    var was: c.Stat = undefined;
    var old: ?Fd = null;
    defer if (old) |h| m.close(h);
    if (m.openBelow(spot.parent, spot.name, .file, .existing, &self.shares)) |h| {
        old = h;
        const expected = before orelse return error.Changed;
        was = try m.status(h);
        if (!std.mem.eql(u8, &try digestOf(h, self.b.get()), &expected)) return error.Changed;
        // Renaming over it needs no right to the file itself. That it may
        // not be written, or is locked in the Finder, counts all the same.
        if (c.faccessat(spot.parent, name, c.W_OK, 0) != 0) return error.ReadOnly;
    } else |err| {
        if (err != error.NotFound) return err;
        if (before != null) return error.Changed;
    }

    var temp_buf: [40]u8 = undefined;
    const temp = std.fmt.bufPrintSentinel(&temp_buf, ".studio-{x:0>16}.tmp", .{sys.randomU64()}, 0) catch unreachable;
    const h = try m.create(spot.parent, temp, if (old != null) 0o600 else 0o666);
    defer m.close(h);
    errdefer _ = c.unlinkat(spot.parent, temp.ptr, 0);
    if (old) |from| try take(from, h, &was);
    var at: usize = 0;
    while (at < new.len) {
        const n = c.write(h, new[at..].ptr, @min(new.len - at, 1 << 20));
        if (n < 0) {
            if (m.interrupted()) continue;
            return m.failure();
        }
        at += @intCast(n);
    }
    while (c.fsync(h) != 0) if (!m.interrupted()) return m.failure();
    if (old != null) {
        if (!same(spot.parent, name, &was)) return error.Changed;
        if (c.renameat(spot.parent, temp.ptr, spot.parent, name) != 0) return m.failure();
    } else moveNew(spot.parent, temp.ptr, name) catch |err| return if (err == error.Exists) error.Changed else err;
}

/// Rename to a name that is free. Disks of other systems can not do it in
/// one step; there the look comes just before.
fn moveNew(parent: Fd, from: [*:0]const u8, to: [*:0]const u8) Error!void {
    if (c.renameatx_np(parent, from, parent, to, .{ .EXCL = true }) == 0) return;
    if (!m.unsupported()) return m.failure();
    var st: c.Stat = undefined;
    if (c.fstatat(parent, to, &st, c.AT.SYMLINK_NOFOLLOW) == 0) return error.Exists;
    if (c.renameat(parent, from, parent, to) != 0) return m.failure();
}

/// What belongs to a file besides its text.
fn take(from: Fd, to: Fd, was: *const c.Stat) Error!void {
    // Tags and the like are lost where the disk has no room for them.
    _ = c.fcopyfile(from, to, null, .{ .XATTR = true });
    // A list of who may open it is not: without it others could.
    if (c.fcopyfile(from, to, null, .{ .ACL = true }) != 0 and !m.unsupported()) return error.AccessDenied;
    const st = try m.status(to);
    // (a group the user is not in can not be given; then it gets no rights)
    const grouped = st.gid == was.gid or c.fchown(to, std.math.maxInt(c.uid_t), was.gid) == 0;
    // Never "runs as its owner": the text is another one.
    var mode: u16 = was.mode & 0o777;
    if (!grouped) mode &= 0o707;
    if (c.fchmod(to, mode) != 0 and !m.unsupported()) return error.AccessDenied;
    if ((was.flags & hidden) != 0) _ = fchflags(to, hidden);
}

/// Delete the file at `place` if it holds `after`.
pub fn remove(self: *Files, place: paths.Place, after: files.Digest) Error!void {
    const spot = Spot.find(&self.shares, place, false) catch |err| return if (err == error.NotFound) error.Changed else err;
    defer spot.close();
    var name_buf: m.PathZ = undefined;
    const name = try m.z(spot.name, &name_buf);
    const h = m.openBelow(spot.parent, spot.name, .file, .existing, &self.shares) catch |err| return if (err == error.NotFound) error.Changed else err;
    defer m.close(h);
    const was = try m.status(h);
    if (!std.mem.eql(u8, &try digestOf(h, self.a.get()), &after)) return error.Changed;
    var temp_buf: [40]u8 = undefined;
    const temp = std.fmt.bufPrintSentinel(&temp_buf, ".studio-{x:0>16}.tmp", .{sys.randomU64()}, 0) catch unreachable;
    if (c.renameat(spot.parent, name, spot.parent, temp.ptr) != 0) return m.failure();
    if (!same(spot.parent, temp.ptr, &was)) {
        // Somebody put another one there just now.
        try moveNew(spot.parent, temp.ptr, name);
        return error.Changed;
    }
    if (c.unlinkat(spot.parent, temp.ptr, 0) != 0) {
        const err = m.failure();
        moveNew(spot.parent, temp.ptr, name) catch {};
        return err;
    }
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const support = @import("test_support.sig");
extern "c" fn fsetxattr(c_int, [*:0]const u8, [*]const u8, usize, u32, c_int) c_int;
extern "c" fn fgetxattr(c_int, [*:0]const u8, [*]u8, usize, u32, c_int) isize;
extern "c" fn mkfifo([*:0]const u8, c.mode_t) c_int;
/// 20 MB and more: not on the stack.
var f: Files = .{};

test "files: on a Mac a change keeps what belongs to the file" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    f.shares = .{};
    try temp.folder("work");
    var buf: [sys.path_max]u8 = undefined;
    try f.setUndoFolder(temp.sub(&buf, "app/undo"));
    try f.shares.add(1, temp.sub(&buf, "work"), true);
    try temp.write("work/run.sh", "#!/bin/sh\n");
    var path: m.PathZ = undefined;
    const name = try m.z(temp.sub(&buf, "work/run.sh"), &path);
    try testing.expectEqual(@as(c_int, 0), c.chmod(name, 0o751));
    {
        const h = c.open(name, .{ .ACCMODE = .RDWR });
        try testing.expect(h >= 0);
        defer m.close(h);
        try testing.expectEqual(@as(c_int, 0), fsetxattr(h, "com.example.tag", "blue", 4, 0, 0));
    }
    const id = try f.commit(try f.prepareWrite(1, "run.sh", "#!/bin/sh\necho 2\n"), 1);
    for (0..2) |round| {
        const h = c.open(name, .{ .ACCMODE = .RDONLY });
        try testing.expect(h >= 0);
        defer m.close(h);
        const st = try m.status(h);
        try testing.expectEqual(@as(u16, 0o751), st.mode & 0o7777);
        var tag: [8]u8 = undefined;
        try testing.expectEqual(@as(isize, 4), fgetxattr(h, "com.example.tag", &tag, tag.len, 0, 0));
        try testing.expectEqualStrings("blue", tag[0..4]);
        if (round == 0) try f.undo(id);
    }
    // A new file is an ordinary one.
    _ = try f.commit(try f.prepareWrite(1, "new.txt", "x"), 2);
    const h = c.open(try m.z(temp.sub(&buf, "work/new.txt"), &path), .{ .ACCMODE = .RDONLY });
    try testing.expect(h >= 0);
    defer m.close(h);
    try testing.expectEqual(@as(u16, 0o600), (try m.status(h)).mode & 0o700);
    try testing.expectEqual(@as(u16, 0), (try m.status(h)).mode & 0o111);
}

test "files: on a Mac closed places, pipes and other spellings" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    f.shares = .{};
    var buf: [sys.path_max]u8 = undefined;
    // "s" has a second small letter that the disk takes for the same.
    try f.setUndoFolder(temp.sub(&buf, "data/caseß/undos"));
    try f.shares.add(1, temp.path(), true);
    try temp.write("Library/Keychains/login.keychain-db", "key");
    try testing.expectError(error.Protected, f.bytes(1, "Library/Keychains/login.keychain-db"));
    try testing.expectError(error.Protected, f.prepareWrite(1, "library/KEYCHAINS/new", "x"));
    try testing.expectError(error.Protected, f.list(1, "data/caseß/undos", 0));
    // Each of these is Protected where the disk folds case, and not there
    // where it does not; never open.
    for ([_][]const u8{ "data/cASEß/undo\u{17f}", "data/caseß/undo\u{17f}/x", "Library/Keychain\u{17f}/login.keychain-db" }) |p| {
        if (f.list(1, p, 0)) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.Protected or err == error.NotFound or err == error.NotAFolder);
        if (f.bytes(1, p)) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.Protected or err == error.NotFound or err == error.NotAFile);
    }
    // A pipe does not hold up the reader.
    var path: m.PathZ = undefined;
    try testing.expectEqual(@as(c_int, 0), mkfifo(try m.z(temp.sub(&buf, "pipe"), &path), 0o600));
    try testing.expectError(error.NotAFile, f.bytes(1, "pipe"));
    // The other streams of a file, and a link to a folder on the way.
    try temp.write("a.txt", "a");
    try testing.expectError(error.BadName, f.bytes(1, "a.txt/..namedfork/rsrc"));
    try testing.expectError(error.NotFound, f.bytes(1, "a.txt/b"));
    try testing.expectEqual(@as(c_int, 0), c.symlink("/etc", try m.z(temp.sub(&buf, "etc"), &path)));
    try testing.expectError(error.Link, f.bytes(1, "etc/hosts"));
    try testing.expectError(error.Link, f.list(1, "etc", 0));
    try testing.expectError(error.Link, f.prepareWrite(1, "etc/new", "x"));
    try testing.expectError(error.Outside, f.bytes(1, "/etc/hosts"));
}
