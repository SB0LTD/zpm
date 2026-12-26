//! Single-writer durable database files for Windows, Linux, macOS and native
//! SB0, no heap. SB0 has no OS file namespace: its prongs use the crash-atomic
//! block_fs store on the delegated storage window (sb0/files.sig), where a
//! path is a flat name and every durable operation is one metadata commit.
//! All operations are synchronous; a handle belongs to one reactor/thread.
//! Windows share modes and POSIX flock exclude cooperating writer processes.
//! Every append/sync failure poisons this handle until it is closed and recovered.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const darwin = std.c;
const windows = builtin.os.tag == .windows;
const sb0 = builtin.os.tag == .sb0;
const sb0_files = if (sb0) @import("sb0/files.sig") else struct {};
const Handle = if (windows) ?*anyopaque else if (sb0) i32 else linux.fd_t;
const invalid: Handle = if (windows) @ptrFromInt(~@as(usize, 0)) else -1;
/// FileNotFound is returned only by openExisting, and only when the path or a
/// directory component does not exist; every other open failure is FileOpenFailed.
pub const Error = error{ UnsupportedPlatform, InvalidPath, PathTooLong, FileNotFound, FileOpenFailed, DataDirectoryBusy, FileReadFailed, FileWriteFailed, FileSyncFailed, FileSeekFailed, FileTruncateFailed, FileRenameFailed, FileRemoveFailed, WriterPoisoned, FilePermissionDenied, NotRegularFile, FileCloseFailed };
const Win = struct {
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn CloseHandle(?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(?*anyopaque, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(?*anyopaque, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn FlushFileBuffers(?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn SetFilePointerEx(?*anyopaque, i64, ?*i64, u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetEndOfFile(?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetFileType(?*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetFullPathNameW([*:0]const u16, u32, [*]u16, ?*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn GetFileAttributesExW([*:0]const u16, u32, *AttributeData) callconv(.winapi) c_int;
    extern "kernel32" fn FindFirstFileW([*:0]const u16, *FindData) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FindNextFileW(?*anyopaque, *FindData) callconv(.winapi) c_int;
    extern "kernel32" fn FindClose(?*anyopaque) callconv(.winapi) c_int;
    /// 100 ns ticks since 1601, low word first (so 4-byte aligned).
    const FileTime = extern struct {
        low: u32,
        high: u32,

        fn unixUs(self: FileTime) i64 {
            const ticks = @as(u64, self.high) << 32 | self.low;
            return @as(i64, @intCast(ticks / 10)) - 11644473600 * 1000000;
        }
    };
    /// WIN32_FILE_ATTRIBUTE_DATA.
    const AttributeData = extern struct { attributes: u32, created: FileTime, accessed: FileTime, modified: FileTime, size_high: u32, size_low: u32 };
    /// WIN32_FIND_DATAW.
    const FindData = extern struct { attributes: u32, created: FileTime, accessed: FileTime, modified: FileTime, size_high: u32, size_low: u32, reserved: [2]u32, name: [260]u16, short_name: [14]u16 };
    extern "kernel32" fn SetFileInformationByHandle(?*anyopaque, u32, *const anyopaque, u32) callconv(.winapi) c_int;
};
const path_capacity = 4096;
fn validatePath(path: []const u8) Error!void {
    if (path.len == 0) return error.InvalidPath;
    if (path.len >= path_capacity) return error.PathTooLong;
    for (path) |byte| if (byte == 0) return error.InvalidPath;
}
fn widePath(path: []const u8, out: *[path_capacity]u16) Error![:0]const u16 {
    try validatePath(path);
    const len = std.unicode.utf8ToUtf16Le(out[0 .. out.len - 1], path) catch return error.InvalidPath;
    out[len] = 0;
    return out[0..len :0];
}
fn narrowPath(path: []const u8, out: *[path_capacity]u8) Error![:0]const u8 {
    try validatePath(path);
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
    return out[0..path.len :0];
}

/// A database-wide writer lock independent of its WAL and snapshot handles.
/// Take it at the same dedicated path for every open of the database, before
/// selecting a generation. All writers must leave that lock path in place,
/// even when changing generations or closing the database. Like File, this
/// owns one native handle and must not be copied while held.
pub const WriterLock = struct {
    file: File = .{},

    /// Create the lock file if needed, or reacquire the existing lock file.
    /// An unsuccessful acquisition leaves this instance unchanged.
    pub fn acquire(self: *WriterLock, path: []const u8) Error!void {
        if (self.file.handle != invalid) return error.DataDirectoryBusy;
        self.file = try File.open(path);
    }

    /// Reacquire a previously installed database lock without creating it.
    /// Recovery must fail if the lock name is missing. Creating a replacement
    /// could select a different inode while a writer still holds the old one.
    pub fn acquireExisting(self: *WriterLock, path: []const u8) Error!void {
        if (self.file.handle != invalid) return error.DataDirectoryBusy;
        self.file = try File.openExisting(path);
    }

    pub fn close(self: *WriterLock) void {
        self.file.close();
    }
};

/// Zeros written ahead of an append-only log (reserveAhead); static, no heap.
const zero_block: [64 * 1024]u8 = @splat(0);

pub const File = struct {
    handle: Handle = invalid,
    poisoned: bool = false,
    /// reserveAhead: appends land at `logical`; [logical, reserved) is zero
    /// and already stable on disk. 0 = plain appends at the end of the file.
    reserve_step: u64 = 0,
    logical: u64 = 0,
    reserved: u64 = 0,

    /// Keep a stable, zero-filled region ahead of the appends, as PostgreSQL
    /// zero-fills WAL segments before use: a commit then overwrites
    /// allocated blocks without changing the file size, so its stable flush
    /// (fdatasync) need not journal a size or extent change, which on Linux
    /// ext4 costs about three times the flush itself. The region grows `step`
    /// bytes at a time, each growth flushed before any append lands in it.
    /// length() reports the appended bytes; truncate() drops the region;
    /// close() trims it. Recovery readers must treat a zero tail at a frame
    /// boundary as the end of the log (durable_log does). Call after
    /// recovery, when every byte of the file is appended data. SB0 block_fs
    /// appends only and publishes size with each commit: there this is off.
    pub fn reserveAhead(self: *File, step: u64) Error!void {
        if (sb0 or step == 0) return;
        if (self.poisoned) return error.WriterPoisoned;
        const size = try self.seek(0, 2);
        self.reserve_step = step;
        self.logical = size;
        self.reserved = size;
    }

    /// Refuse writes for the remaining lifetime of this writer lease.
    pub fn poison(self: *File) void {
        self.poisoned = true;
    }

    /// Creates if absent, preserving existing bytes. Hold until server shutdown.
    pub fn open(path: []const u8) Error!File {
        return openImpl(path, false, true);
    }
    /// Open and lock a required source; never create a missing database.
    /// A missing file or directory component is FileNotFound, so callers can
    /// tell "absent" from "present but unusable" (FileOpenFailed).
    pub fn openExisting(path: []const u8) Error!File {
        return openImpl(path, false, false);
    }
    /// Snapshot temporary files must be new; never truncate an existing file.
    pub fn createExclusive(path: []const u8) Error!File {
        return openImpl(path, true, true);
    }
    /// Read-only, shared and unlocked (resource files such as TZif zone
    /// data); follows symbolic links, never creates. Only readAt/length/close
    /// are meaningful on the handle.
    pub fn openReadOnly(path: []const u8) Error!File {
        return openReading(path, 3);
    }
    /// Read-only and unlocked like openReadOnly, and the owner may rename
    /// another file over this name or delete it while it is open (Windows
    /// FILE_SHARE_DELETE; POSIX always allows both). For readers of a live
    /// database's files, such as an online backup, that must never make the
    /// writer's atomic replace or cleanup fail.
    pub fn openReadShared(path: []const u8) Error!File {
        return openReading(path, 7);
    }
    fn openReading(path: []const u8, share: u32) Error!File {
        var file: File = .{};
        if (windows) {
            var path_buf: [path_capacity]u16 = undefined;
            const z = try widePath(path, &path_buf);
            // GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE (| FILE_SHARE_DELETE), OPEN_EXISTING.
            file.handle = Win.CreateFileW(z.ptr, 0x80000000, share, null, 3, 0x80, null);
            if (file.handle == invalid) return error.FileOpenFailed;
        } else if (builtin.os.tag == .linux) {
            var path_buf: [path_capacity]u8 = undefined;
            const z = try narrowPath(path, &path_buf);
            const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
            const rc = linux.openat(linux.AT.FDCWD, z.ptr, flags, 0);
            if (linux.errno(rc) != .SUCCESS) return error.FileOpenFailed;
            file.handle = @intCast(rc);
        } else if (builtin.os.tag == .macos) {
            var path_buf: [path_capacity]u8 = undefined;
            const z = try narrowPath(path, &path_buf);
            const flags: darwin.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
            const fd = darwin.open(z.ptr, flags, @as(c_uint, 0));
            if (fd < 0) return error.FileOpenFailed;
            file.handle = fd;
        } else if (sb0) {
            try validatePath(path);
            file.handle = sb0_files.open(path, .{}) catch |err| return switch (err) {
                error.NameTooLong => error.PathTooLong,
                error.InvalidName => error.InvalidPath,
                else => error.FileOpenFailed,
            };
        } else return error.UnsupportedPlatform;
        return file;
    }
    fn openImpl(path: []const u8, exclusive: bool, create: bool) Error!File {
        var file: File = .{};
        if (windows) {
            var path_buf: [path_capacity]u16 = undefined;
            const z = try widePath(path, &path_buf);
            file.handle = Win.CreateFileW(z.ptr, 0xc0000000, 1, null, if (exclusive) 1 else if (create) 4 else 3, 0x80, null);
            if (file.handle == invalid) {
                const code = Win.GetLastError();
                if (code == 32) return error.DataDirectoryBusy;
                // ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND.
                if (!create and (code == 2 or code == 3)) return error.FileNotFound;
                return error.FileOpenFailed;
            }
        } else if (builtin.os.tag == .linux) {
            var path_buf: [path_capacity]u8 = undefined;
            const z = try narrowPath(path, &path_buf);
            const flags: linux.O = .{ .ACCMODE = .RDWR, .CREAT = create, .CLOEXEC = true, .NOFOLLOW = true, .EXCL = exclusive };
            const rc = linux.openat(linux.AT.FDCWD, z.ptr, flags, 0o600);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .NOENT, .NOTDIR => return if (create) error.FileOpenFailed else error.FileNotFound,
                else => return error.FileOpenFailed,
            }
            file.handle = @intCast(rc);
            if (linux.errno(linux.flock(file.handle, 2 | 4)) != .SUCCESS) { // LOCK_EX | LOCK_NB
                file.close();
                return error.DataDirectoryBusy;
            }
        } else if (builtin.os.tag == .macos) {
            var path_buf: [path_capacity]u8 = undefined;
            const z = try narrowPath(path, &path_buf);
            const flags: darwin.O = .{ .ACCMODE = .RDWR, .CREAT = create, .CLOEXEC = true, .NOFOLLOW = true, .EXCL = exclusive };
            const fd = darwin.open(z.ptr, flags, @as(c_uint, 0o600));
            if (fd < 0) return switch (darwin.errno(fd)) {
                .NOENT, .NOTDIR => if (create) error.FileOpenFailed else error.FileNotFound,
                else => error.FileOpenFailed,
            };
            file.handle = fd;
            while (darwin.flock(file.handle, darwin.LOCK.EX | darwin.LOCK.NB) != 0) {
                if (darwin.errno(@as(c_int, -1)) == .INTR) continue;
                file.close();
                return error.DataDirectoryBusy;
            }
        } else if (sb0) {
            try validatePath(path);
            // Creating a name commits it before returning (the directory sync).
            file.handle = sb0_files.open(path, .{ .create = create, .exclusive = exclusive, .lock = true }) catch |err| return switch (err) {
                error.Busy => error.DataDirectoryBusy,
                error.NotFound => if (create) error.FileOpenFailed else error.FileNotFound,
                error.NameTooLong => error.PathTooLong,
                error.InvalidName => error.InvalidPath,
                else => error.FileOpenFailed,
            };
        } else return error.UnsupportedPlatform;
        errdefer file.close();
        // Sync directory entries before any durable transaction can be promised.
        try syncParent(path);
        return file;
    }
    pub fn close(self: *File) void {
        if (self.handle == invalid) return;
        // Best effort: leave only appended bytes behind. A crash keeps the
        // zero region instead, which recovery reads as the end of the log.
        if (self.reserve_step != 0 and !self.poisoned and self.reserved > self.logical) {
            const size = self.logical;
            self.reserve_step = 0;
            if (self.truncate(size)) |_| self.flushStable() catch {} else |_| {}
        }
        self.reserve_step = 0;
        if (windows) {
            _ = Win.CloseHandle(self.handle);
        } else if (builtin.os.tag == .linux) {
            _ = linux.close(self.handle);
        } else if (builtin.os.tag == .macos) {
            _ = darwin.close(self.handle);
        } else if (sb0) {
            sb0_files.close(self.handle);
        }
        self.handle = invalid;
    }
    fn seek(self: *File, offset: u64, whence: u32) Error!u64 {
        if (offset > 0x7fffffffffffffff) return error.FileSeekFailed;
        if (windows) {
            var position: i64 = 0;
            if (Win.SetFilePointerEx(self.handle, @intCast(offset), &position, whence) == 0 or position < 0) return error.FileSeekFailed;
            return @intCast(position);
        } else if (builtin.os.tag == .linux) {
            const rc = linux.lseek(self.handle, @intCast(offset), whence);
            if (linux.errno(@intCast(rc)) != .SUCCESS) return error.FileSeekFailed;
            return rc;
        } else if (builtin.os.tag == .macos) {
            while (true) {
                const rc = darwin.lseek(self.handle, @intCast(offset), @intCast(whence));
                if (rc >= 0) return @intCast(rc);
                if (darwin.errno(rc) != .INTR) return error.FileSeekFailed;
            }
        } else return error.UnsupportedPlatform;
    }
    pub fn length(self: *File) Error!u64 {
        if (self.reserve_step != 0) return self.logical;
        if (sb0) return sb0_files.length(self.handle) catch error.FileSeekFailed;
        return self.seek(0, 2);
    }
    pub fn readAt(self: *File, offset: u64, buffer: []u8) Error!usize {
        if (buffer.len == 0) return 0;
        if (offset > 0x7fffffffffffffff) return error.FileSeekFailed;
        if (windows) {
            _ = try self.seek(offset, 0);
            var read: u32 = 0;
            if (Win.ReadFile(self.handle, buffer.ptr, @intCast(@min(buffer.len, 0x7fffffff)), &read, null) == 0) return error.FileReadFailed;
            return read;
        } else if (builtin.os.tag == .linux) {
            while (true) {
                const rc = linux.pread(self.handle, buffer.ptr, buffer.len, @intCast(offset));
                switch (linux.errno(rc)) {
                    .SUCCESS => return rc,
                    .INTR => continue,
                    else => return error.FileReadFailed,
                }
            }
        } else if (builtin.os.tag == .macos) {
            while (true) {
                const rc = darwin.pread(self.handle, buffer.ptr, buffer.len, @intCast(offset));
                if (rc >= 0) return @intCast(rc);
                if (darwin.errno(rc) != .INTR) return error.FileReadFailed;
            }
        } else if (sb0) {
            return sb0_files.readAt(self.handle, offset, buffer) catch error.FileReadFailed;
        } else return error.UnsupportedPlatform;
    }
    pub fn appendAll(self: *File, bytes: []const u8) Error!void {
        if (self.poisoned) return error.WriterPoisoned;
        errdefer self.poisoned = true;
        if (self.reserve_step != 0) {
            const end = self.logical + bytes.len;
            if (end > self.reserved) self.extendReserve(end) catch {
                // No room for another zero region (a nearly full device):
                // give the reserve back and append as without one. Only a
                // failing plain append fails the commit, as before.
                try self.dropReserve();
            };
            if (self.reserve_step != 0) {
                try self.writeAllAt(self.logical, bytes);
                self.logical = end;
                return;
            }
        }
        if (!sb0) _ = try self.seek(0, 2);
        try self.writeAll(bytes);
    }

    /// Leaves reserve mode: the file ends at the appended bytes again
    /// (shrinking frees the zero region, partly written ones included).
    fn dropReserve(self: *File) Error!void {
        const size = self.logical;
        self.reserve_step = 0;
        try self.truncate(size);
        try self.flushStable();
    }

    /// Zero-fill the region up to at least `end` and make it stable before
    /// any append lands in it, so a power cut can only ever expose zeros
    /// (never stale blocks) past the appended bytes.
    fn extendReserve(self: *File, end: u64) Error!void {
        const step = self.reserve_step;
        const target = (end + step - 1) / step * step;
        var at = self.reserved;
        while (at < target) {
            const count: usize = @intCast(@min(@as(u64, zero_block.len), target - at));
            try self.writeAllAt(at, zero_block[0..count]);
            at += count;
        }
        try self.flushStable();
        self.reserved = target;
    }

    fn writeAllAt(self: *File, offset: u64, bytes: []const u8) Error!void {
        if (offset > 0x7fffffffffffffff) return error.FileSeekFailed;
        if (windows) {
            _ = try self.seek(offset, 0);
            return self.writeAll(bytes);
        }
        var done: usize = 0;
        while (done < bytes.len) {
            var count: usize = 0;
            if (builtin.os.tag == .linux) {
                const rc = linux.pwrite(self.handle, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
                switch (linux.errno(rc)) {
                    .SUCCESS => count = rc,
                    .INTR => continue,
                    else => return error.FileWriteFailed,
                }
            } else if (builtin.os.tag == .macos) {
                const rc = darwin.pwrite(self.handle, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
                if (rc < 0) {
                    if (darwin.errno(rc) == .INTR) continue;
                    return error.FileWriteFailed;
                }
                count = @intCast(rc);
            } else return error.UnsupportedPlatform;
            if (count == 0 or count > bytes.len - done) return error.FileWriteFailed;
            done += count;
        }
    }

    fn writeAll(self: *File, bytes: []const u8) Error!void {
        // block_fs writes only at the end of a file: appendAll and
        // StreamFile (truncated, then written sequentially) both append.
        if (sb0) return sb0_files.append(self.handle, bytes) catch error.FileWriteFailed;
        var done: usize = 0;
        while (done < bytes.len) {
            var count: usize = 0;
            if (windows) {
                var written: u32 = 0;
                if (Win.WriteFile(self.handle, bytes[done..].ptr, @intCast(@min(bytes.len - done, 0x7fffffff)), &written, null) == 0) return error.FileWriteFailed;
                count = written;
            } else if (builtin.os.tag == .linux) {
                const rc = linux.write(self.handle, bytes[done..].ptr, bytes.len - done);
                switch (linux.errno(rc)) {
                    .SUCCESS => count = rc,
                    .INTR => continue,
                    else => return error.FileWriteFailed,
                }
            } else if (builtin.os.tag == .macos) {
                const rc = darwin.write(self.handle, bytes[done..].ptr, bytes.len - done);
                if (rc < 0) {
                    if (darwin.errno(rc) == .INTR) continue;
                    return error.FileWriteFailed;
                }
                count = @intCast(rc);
            } else return error.UnsupportedPlatform;
            if (count == 0 or count > bytes.len - done) return error.FileWriteFailed;
            done += count;
        }
    }
    pub fn sync(self: *File) Error!void {
        if (self.poisoned) return error.WriterPoisoned;
        errdefer self.poisoned = true;
        return self.flushStable();
    }

    /// Group commit: the same stable flush as sync, callable by one flusher
    /// thread while the owner keeps appending under its own lock. It never
    /// reads or writes `poisoned`; on error the owner must poison the handle
    /// (under that lock) and treat every unflushed record as uncertain.
    pub fn syncConcurrent(self: *const File) Error!void {
        return self.flushStable();
    }

    fn flushStable(self: *const File) Error!void {
        if (windows) {
            if (Win.FlushFileBuffers(self.handle) == 0) return error.FileSyncFailed;
        } else if (builtin.os.tag == .linux) {
            // fdatasync (PostgreSQL's default wal_sync_method on Linux):
            // the data and the metadata needed to read it back, including
            // the file size after appends and truncation, reach stable
            // storage; only timestamps are skipped. New names are made
            // durable separately (syncParent).
            while (true) {
                switch (linux.errno(linux.fdatasync(self.handle))) {
                    .SUCCESS => return,
                    .INTR => continue,
                    else => return error.FileSyncFailed,
                }
            }
        } else if (builtin.os.tag == .macos) {
            // Apple documents fsync as insufficient for ordered database
            // commits: F_FULLFSYNC also flushes the device's write cache.
            // Fail closed on unsupported storage instead of weakening durability.
            while (darwin.fcntl(self.handle, darwin.F.FULLFSYNC, @as(c_int, 0)) != 0) {
                if (darwin.errno(@as(c_int, -1)) != .INTR) return error.FileSyncFailed;
            }
        } else if (sb0) {
            // One block_fs commit: data flushed, then size/extents published.
            sb0_files.sync(self.handle) catch return error.FileSyncFailed;
        } else return error.UnsupportedPlatform;
    }
    pub fn truncate(self: *File, size: u64) Error!void {
        if (self.poisoned) return error.WriterPoisoned;
        errdefer self.poisoned = true;
        if (size > 0x7fffffffffffffff) return error.FileTruncateFailed;
        if (self.reserve_step != 0) {
            self.logical = size;
            self.reserved = size;
        }
        if (windows) {
            _ = try self.seek(size, 0);
            if (Win.SetEndOfFile(self.handle) == 0) return error.FileTruncateFailed;
        } else if (builtin.os.tag == .linux) {
            while (true) {
                switch (linux.errno(linux.ftruncate(self.handle, @intCast(size)))) {
                    .SUCCESS => return,
                    .INTR => continue,
                    else => return error.FileTruncateFailed,
                }
            }
        } else if (builtin.os.tag == .macos) {
            while (darwin.ftruncate(self.handle, @intCast(size)) != 0) {
                if (darwin.errno(@as(c_int, -1)) != .INTR) return error.FileTruncateFailed;
            }
        } else if (sb0) {
            sb0_files.truncate(self.handle, size) catch return error.FileTruncateFailed;
        } else return error.UnsupportedPlatform;
    }
};

/// Sequential regular-file transfers under the server process's credentials.
/// These handles do not acquire the durable database writer lock.
pub const StreamFile = struct {
    pub fn open(path: []const u8, writing: bool) Error!usize {
        var file: File = .{};
        errdefer file.close();
        if (windows) {
            var buffer: [path_capacity]u16 = undefined;
            const name = try widePath(path, &buffer);
            // OPEN_ALWAYS leaves an existing file intact until its type is checked.
            file.handle = Win.CreateFileW(name.ptr, if (writing) 0x40000000 else 0x80000000, 3, null, if (writing) 4 else 3, 0x80, null);
            if (file.handle == invalid) return switch (Win.GetLastError()) {
                2, 3 => error.FileNotFound,
                5 => error.FilePermissionDenied,
                else => error.FileOpenFailed,
            };
            if (Win.GetFileType(file.handle) != 1) return error.NotRegularFile;
        } else if (builtin.os.tag == .linux) {
            var buffer: [path_capacity]u8 = undefined;
            const name = try narrowPath(path, &buffer);
            var flags: linux.O = .{ .ACCMODE = if (writing) .WRONLY else .RDONLY, .CREAT = writing, .EXCL = writing, .CLOEXEC = true, .NONBLOCK = true };
            var rc = linux.openat(linux.AT.FDCWD, name.ptr, flags, 0o644);
            const created = writing and linux.errno(rc) == .SUCCESS;
            if (writing and linux.errno(rc) == .EXIST) {
                flags.CREAT = false;
                flags.EXCL = false;
                rc = linux.openat(linux.AT.FDCWD, name.ptr, flags, 0);
            }
            switch (linux.errno(rc)) {
                .SUCCESS => file.handle = @intCast(rc),
                .NOENT, .NOTDIR => return error.FileNotFound,
                .ACCES, .PERM, .ROFS => return error.FilePermissionDenied,
                .ISDIR, .NXIO => return error.NotRegularFile,
                else => return error.FileOpenFailed,
            }
            var opened: linux.Statx = undefined;
            const info = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &opened);
            if (linux.errno(info) != .SUCCESS or !opened.mask.TYPE) return error.FileOpenFailed;
            if (!linux.S.ISREG(opened.mode)) return error.NotRegularFile;
            // PostgreSQL exports new files as 0644 even with a restrictive umask.
            if (created and linux.errno(linux.fchmod(file.handle, 0o644)) != .SUCCESS) return error.FilePermissionDenied;
        } else if (builtin.os.tag == .macos) {
            var buffer: [path_capacity]u8 = undefined;
            const name = try narrowPath(path, &buffer);
            var flags: darwin.O = .{ .ACCMODE = if (writing) .WRONLY else .RDONLY, .CREAT = writing, .EXCL = writing, .CLOEXEC = true, .NONBLOCK = true };
            var fd = darwin.open(name.ptr, flags, @as(c_uint, 0o644));
            const created = writing and fd >= 0;
            if (writing and fd < 0 and darwin.errno(fd) == .EXIST) {
                flags.CREAT = false;
                flags.EXCL = false;
                fd = darwin.open(name.ptr, flags, @as(c_uint, 0));
            }
            if (fd < 0) return switch (darwin.errno(fd)) {
                .NOENT, .NOTDIR => error.FileNotFound,
                .ACCES, .PERM, .ROFS => error.FilePermissionDenied,
                .ISDIR, .NXIO => error.NotRegularFile,
                else => error.FileOpenFailed,
            };
            file.handle = fd;
            var opened: darwin.Stat = undefined;
            if (darwin.fstat(fd, &opened) != 0) return error.FileOpenFailed;
            if (!darwin.S.ISREG(opened.mode)) return error.NotRegularFile;
            if (created and darwin.fchmod(fd, 0o644) != 0) return error.FilePermissionDenied;
        } else if (sb0) {
            try validatePath(path);
            file.handle = sb0_files.open(path, .{ .create = writing, .write = writing }) catch |err| return switch (err) {
                error.NotFound => error.FileNotFound,
                error.NameTooLong => error.PathTooLong,
                error.InvalidName => error.InvalidPath,
                else => error.FileOpenFailed,
            };
        } else return error.UnsupportedPlatform;
        if (writing) try file.truncate(0);
        return if (windows) @intFromPtr(file.handle) else @intCast(file.handle);
    }

    fn handle(token: usize) Handle {
        return if (windows) @ptrFromInt(token) else @intCast(token);
    }

    pub fn read(token: usize, output: []u8) Error!usize {
        if (output.len == 0) return 0;
        const fd = handle(token);
        if (windows) {
            var count: u32 = 0;
            if (Win.ReadFile(fd, output.ptr, @intCast(@min(output.len, 0x7fffffff)), &count, null) == 0) return error.FileReadFailed;
            return count;
        } else if (builtin.os.tag == .linux) {
            while (true) {
                const rc = linux.read(fd, output.ptr, output.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => return rc,
                    .INTR => continue,
                    else => return error.FileReadFailed,
                }
            }
        } else if (builtin.os.tag == .macos) {
            while (true) {
                const count = darwin.read(fd, output.ptr, output.len);
                if (count >= 0) return @intCast(count);
                if (darwin.errno(count) != .INTR) return error.FileReadFailed;
            }
        } else if (sb0) {
            return sb0_files.readNext(fd, output) catch error.FileReadFailed;
        } else return error.UnsupportedPlatform;
    }

    /// The file's length; reading starts at its first byte again.
    pub fn size(token: usize) Error!u64 {
        var file: File = .{ .handle = handle(token) };
        const bytes = try file.length();
        if (!sb0) _ = try file.seek(0, 0);
        return bytes;
    }

    /// The status of a path and the entries of a directory (pathStatus,
    /// listDirectory), for the SQL layer's server-file functions.
    pub fn status(path: []const u8) Error!Status {
        return pathStatus(path);
    }

    pub fn list(path: []const u8, context: anytype, each: *const fn (@TypeOf(context), []const u8) anyerror!bool) anyerror!void {
        return listDirectory(path, context, each);
    }

    pub fn write(token: usize, input: []const u8) Error!void {
        var file: File = .{ .handle = handle(token) };
        try file.writeAll(input);
    }

    pub fn close(token: usize) Error!void {
        const fd = handle(token);
        if (windows) {
            if (Win.CloseHandle(fd) == 0) return error.FileCloseFailed;
        } else if (builtin.os.tag == .linux) {
            if (linux.errno(linux.close(fd)) != .SUCCESS) return error.FileCloseFailed;
        } else if (builtin.os.tag == .macos) {
            if (darwin.close(fd) != 0) return error.FileCloseFailed;
        } else if (sb0) {
            // Exported files are committed when closed.
            sb0_files.closeSynced(fd) catch return error.FileCloseFailed;
        } else return error.UnsupportedPlatform;
    }
};

/// What the file system says about one path (following symbolic links).
/// Times are microseconds of the Unix epoch; null: the system does not
/// record them (a change time on Windows, a creation time elsewhere).
pub const Status = struct {
    directory: bool = false,
    regular: bool = false,
    size: u64 = 0,
    accessed_us: ?i64 = null,
    modified_us: ?i64 = null,
    changed_us: ?i64 = null,
    created_us: ?i64 = null,
};

/// The status of `path`. FileNotFound when it does not exist.
pub fn pathStatus(path: []const u8) Error!Status {
    if (windows) {
        var buffer: [path_capacity]u16 = undefined;
        const name = try widePath(path, &buffer);
        var data: Win.AttributeData = undefined;
        if (Win.GetFileAttributesExW(name.ptr, 0, &data) == 0) return windowsPathError();
        const directory = data.attributes & 0x10 != 0;
        return .{
            .directory = directory, .regular = !directory,
            .size = @as(u64, data.size_high) << 32 | data.size_low,
            .accessed_us = data.accessed.unixUs(), .modified_us = data.modified.unixUs(), .created_us = data.created.unixUs(),
        };
    } else if (builtin.os.tag == .linux) {
        var buffer: [path_capacity]u8 = undefined;
        const name = try narrowPath(path, &buffer);
        var info: linux.Statx = undefined;
        switch (linux.errno(linux.statx(linux.AT.FDCWD, name.ptr, 0, linux.STATX.BASIC_STATS, &info))) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return error.FileNotFound,
            .ACCES, .PERM => return error.FilePermissionDenied,
            else => return error.FileOpenFailed,
        }
        const stamp = struct {
            fn us(at: linux.statx_timestamp) i64 {
                return at.sec *| 1000000 +| @divFloor(@as(i64, at.nsec), 1000);
            }
        }.us;
        return .{
            .directory = linux.S.ISDIR(info.mode), .regular = linux.S.ISREG(info.mode), .size = info.size,
            .accessed_us = stamp(info.atime), .modified_us = stamp(info.mtime), .changed_us = stamp(info.ctime),
        };
    } else if (builtin.os.tag == .macos) {
        var buffer: [path_capacity]u8 = undefined;
        const name = try narrowPath(path, &buffer);
        var info: darwin.Stat = undefined;
        const rc = darwin.fstatat(darwin.AT.FDCWD, name.ptr, &info, 0);
        if (rc != 0) return switch (darwin.errno(rc)) {
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.FilePermissionDenied,
            else => error.FileOpenFailed,
        };
        const stamp = struct {
            fn us(at: darwin.timespec) i64 {
                return @as(i64, at.sec) *| 1000000 +| @divFloor(@as(i64, at.nsec), 1000);
            }
        }.us;
        return .{
            .directory = darwin.S.ISDIR(info.mode), .regular = darwin.S.ISREG(info.mode), .size = @intCast(@max(info.size, 0)),
            .accessed_us = stamp(info.atime()), .modified_us = stamp(info.mtime()), .changed_us = stamp(info.ctime()),
        };
    } else return error.UnsupportedPlatform;
}

fn windowsPathError() Error {
    return switch (Win.GetLastError()) {
        2, 3 => error.FileNotFound,
        5 => error.FilePermissionDenied,
        267 => error.NotRegularFile, // ERROR_DIRECTORY: not a directory
        else => error.FileOpenFailed,
    };
}

/// Every entry of directory `path` in the system's order, `.` and `..`
/// included, each name (UTF-8) passed to `each` until it returns false.
/// Nothing is buffered beyond one stack block, and the directory is closed
/// on every way out.
pub fn listDirectory(path: []const u8, context: anytype, each: *const fn (@TypeOf(context), []const u8) anyerror!bool) anyerror!void {
    if (windows) {
        var buffer: [path_capacity]u16 = undefined;
        const name = try widePath(path, &buffer);
        // FindFirstFileW takes a pattern; a missing or plain-file `path`
        // must not read as an empty directory.
        const info = try pathStatus(path);
        if (!info.directory) return error.NotRegularFile;
        var end = name.len;
        if (end + 3 > buffer.len) return error.PathTooLong;
        if (buffer[end - 1] != '/' and buffer[end - 1] != '\\') {
            buffer[end] = '\\';
            end += 1;
        }
        buffer[end] = '*';
        buffer[end + 1] = 0;
        var data: Win.FindData = undefined;
        const found = Win.FindFirstFileW(buffer[0 .. end + 1 :0].ptr, &data);
        if (found == invalid) return if (Win.GetLastError() == 2) {} else windowsPathError();
        defer _ = Win.FindClose(found);
        while (true) {
            const length = std.mem.indexOfScalar(u16, &data.name, 0) orelse data.name.len;
            var text: [3 * data.name.len]u8 = undefined;
            const used = std.unicode.wtf16LeToWtf8(&text, data.name[0..length]);
            if (!try each(context, text[0..used])) return;
            if (Win.FindNextFileW(found, &data) == 0) return if (Win.GetLastError() == 18) {} else error.FileReadFailed;
        }
    } else if (builtin.os.tag == .linux) {
        var buffer: [path_capacity]u8 = undefined;
        const name = try narrowPath(path, &buffer);
        const rc = linux.openat(linux.AT.FDCWD, name.ptr, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotRegularFile,
            .ACCES, .PERM => return error.FilePermissionDenied,
            else => return error.FileOpenFailed,
        }
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var block: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const got = linux.getdents64(fd, &block, block.len);
            switch (linux.errno(got)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.FileReadFailed,
            }
            if (got == 0) return;
            var at: usize = 0;
            while (at < got) {
                const entry: *align(1) const linux.dirent64 = @ptrCast(&block[at]);
                const text = block[at + @offsetOf(linux.dirent64, "name") .. at + entry.reclen];
                if (!try each(context, text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse text.len])) return;
                at += entry.reclen;
            }
        }
    } else if (builtin.os.tag == .macos) {
        var buffer: [path_capacity]u8 = undefined;
        const name = try narrowPath(path, &buffer);
        const directory = darwin.opendir(name.ptr) orelse return switch (darwin.errno(@as(c_int, -1))) {
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotRegularFile,
            .ACCES, .PERM => error.FilePermissionDenied,
            else => error.FileOpenFailed,
        };
        defer _ = darwin.closedir(directory);
        while (darwin.readdir(directory)) |entry| {
            const text: []const u8 = &entry.name;
            if (!try each(context, text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse text.len])) return;
        }
    } else return error.UnsupportedPlatform;
}

/// Call after temporary.sync() and temporary.close(). Caller must hold a
/// SEPARATE database lock for the whole checkpoint protocol: replacing a file
/// does not transfer its inode/handle lock. WAL itself must never be replaced.
/// temporary and target must reside on the same filesystem. Keeps old target on
/// failure before rename; after rename failure to sync means outcome is uncertain.
/// On Windows a reader may hold the old target open (File.openReadShared): the
/// replacement then uses POSIX rename semantics, as on Linux and macOS.
pub fn replaceAtomic(temporary: []const u8, target: []const u8) Error!void {
    if (windows) {
        var a: [path_capacity]u16 = undefined;
        var b: [path_capacity]u16 = undefined;
        const az = try widePath(temporary, &a);
        const bz = try widePath(target, &b);
        if (Win.MoveFileExW(az.ptr, bz.ptr, 1 | 8) == 0) {
            // ERROR_ACCESS_DENIED / ERROR_SHARING_VIOLATION: the old target
            // is open elsewhere and nothing was renamed.
            const code = Win.GetLastError();
            if (code != 5 and code != 32) return error.FileRenameFailed;
            try replaceOpenTarget(az, bz);
        }
    } else if (builtin.os.tag == .linux) {
        var a: [path_capacity]u8 = undefined;
        var b: [path_capacity]u8 = undefined;
        const az = try narrowPath(temporary, &a);
        const bz = try narrowPath(target, &b);
        if (linux.errno(linux.renameat(linux.AT.FDCWD, az.ptr, linux.AT.FDCWD, bz.ptr)) != .SUCCESS) return error.FileRenameFailed;
        try syncParent(target);
        // Also persist removal of the source name when directories differ.
        try syncParent(temporary);
    } else if (builtin.os.tag == .macos) {
        var a: [path_capacity]u8 = undefined;
        var b: [path_capacity]u8 = undefined;
        const az = try narrowPath(temporary, &a);
        const bz = try narrowPath(target, &b);
        if (darwin.renameat(darwin.AT.FDCWD, az.ptr, darwin.AT.FDCWD, bz.ptr) != 0) return error.FileRenameFailed;
        try syncParent(target);
        try syncParent(temporary);
        try syncDarwinPublished(target);
    } else if (sb0) {
        try validatePath(temporary);
        try validatePath(target);
        // One commit: the old target (still readable through open handles)
        // or the new one, never neither.
        sb0_files.rename(temporary, target, true) catch return error.FileRenameFailed;
    } else return error.UnsupportedPlatform;
}

/// FileRenameInfoEx with FILE_RENAME_FLAG_REPLACE_IF_EXISTS |
/// FILE_RENAME_FLAG_POSIX_SEMANTICS (Windows 10 1607+): replaces a target that
/// readers hold open with FILE_SHARE_DELETE; their handles keep the old file.
fn replaceOpenTarget(temporary: [:0]const u16, target: [:0]const u16) Error!void {
    var full: [path_capacity + 4]u16 = undefined;
    const length = Win.GetFullPathNameW(target.ptr, path_capacity, full[4..].ptr, null);
    if (length == 0 or length >= path_capacity) return error.FileRenameFailed;
    // Local paths take the \\?\ prefix; UNC paths stay as they are.
    const unc = length >= 2 and full[4] == '\\' and full[5] == '\\';
    if (!unc) full[0..4].* = .{ '\\', '\\', '?', '\\' };
    const name = if (unc) full[4..][0..length] else full[0 .. 4 + length];
    const word = @sizeOf(usize);
    // FILE_RENAME_INFO: u32 flags, HANDLE root (pointer aligned), u32 length, name.
    const name_offset = 2 * word + 4;
    var info: [2 * @sizeOf(usize) + 4 + (path_capacity + 5) * 2]u8 align(@alignOf(usize)) = undefined;
    @memset(info[0..name_offset], 0);
    std.mem.writeInt(u32, info[0..4], 1 | 2, .little);
    std.mem.writeInt(u32, info[2 * word ..][0..4], @intCast(name.len * 2), .little);
    @memcpy(info[name_offset..][0 .. name.len * 2], std.mem.sliceAsBytes(name));
    info[name_offset + name.len * 2 ..][0..2].* = .{ 0, 0 };
    // DELETE access, FILE_SHARE_READ | WRITE | DELETE, OPEN_EXISTING.
    const handle = Win.CreateFileW(temporary.ptr, 0x00010000, 7, null, 3, 0x80, null);
    if (handle == invalid) return error.FileRenameFailed;
    defer _ = Win.CloseHandle(handle);
    if (Win.SetFileInformationByHandle(handle, 22, &info, @intCast(name_offset + name.len * 2 + 2)) == 0) return error.FileRenameFailed;
}

/// Publish a fully synced, closed temporary file atomically at a NEW target.
/// Never replaces any existing destination (including symlinks). Source and
/// target must be on one filesystem. A failure after rename but during directory
/// sync has an uncertain outcome; callers must inspect rather than overwrite.
pub fn publishNew(temporary: []const u8, target: []const u8) Error!void {
    if (windows) {
        var a: [path_capacity]u16 = undefined;
        var b: [path_capacity]u16 = undefined;
        const az = try widePath(temporary, &a);
        const bz = try widePath(target, &b);
        if (Win.MoveFileExW(az.ptr, bz.ptr, 8) == 0) return error.FileRenameFailed;
    } else if (builtin.os.tag == .linux) {
        var a: [path_capacity]u8 = undefined;
        var b: [path_capacity]u8 = undefined;
        const az = try narrowPath(temporary, &a);
        const bz = try narrowPath(target, &b);
        const renamed = linux.errno(linux.renameat2(linux.AT.FDCWD, az.ptr, linux.AT.FDCWD, bz.ptr, .{ .NOREPLACE = true }));
        if (renamed != .SUCCESS) {
            // DrvFS and older filesystems may not implement RENAME_NOREPLACE.
            // linkat still atomically refuses any existing target; persist its
            // new name before retiring the temporary. Never use plain rename.
            if (renamed != .INVAL and renamed != .NOSYS and renamed != .OPNOTSUPP) return error.FileRenameFailed;
            if (linux.errno(linux.linkat(linux.AT.FDCWD, az.ptr, linux.AT.FDCWD, bz.ptr, 0)) != .SUCCESS) return error.FileRenameFailed;
            try syncParent(target);
            if (linux.errno(linux.unlinkat(linux.AT.FDCWD, az.ptr, 0)) != .SUCCESS) return error.FileRenameFailed;
        }
        try syncParent(target);
        try syncParent(temporary);
    } else if (builtin.os.tag == .macos) {
        var a: [path_capacity]u8 = undefined;
        var b: [path_capacity]u8 = undefined;
        const az = try narrowPath(temporary, &a);
        const bz = try narrowPath(target, &b);
        // Native RENAME_EXCL atomically refuses files, directories and symlinks.
        const rc = darwin.renameatx_np(darwin.AT.FDCWD, az.ptr, darwin.AT.FDCWD, bz.ptr, .{ .EXCL = true });
        if (rc != 0) {
            const err = darwin.errno(rc);
            if (err != .INVAL and err != .OPNOTSUPP and err != .NOSYS) return error.FileRenameFailed;
            // Filesystems without RENAME_EXCL can atomically publish a hard
            // link. Sync that name before retiring the source; never plain rename.
            if (darwin.linkat(darwin.AT.FDCWD, az.ptr, darwin.AT.FDCWD, bz.ptr, 0) != 0) return error.FileRenameFailed;
            try syncParent(target);
            if (darwin.unlinkat(darwin.AT.FDCWD, az.ptr, 0) != 0) return error.FileRenameFailed;
        }
        try syncParent(target);
        try syncParent(temporary);
        try syncDarwinPublished(target);
    } else if (sb0) {
        try validatePath(temporary);
        try validatePath(target);
        sb0_files.rename(temporary, target, false) catch return error.FileRenameFailed;
    } else return error.UnsupportedPlatform;
}

/// A directory fsync pushes its metadata to the device; Darwin's subsequent
/// full-sync of the published file also orders the device-cache flush. The
/// existing inode is opened read-only, without following a substituted symlink.
fn syncDarwinPublished(path: []const u8) Error!void {
    if (builtin.os.tag != .macos) return;
    var buf: [path_capacity]u8 = undefined;
    const z = try narrowPath(path, &buf);
    const fd = darwin.open(z.ptr, .{ .CLOEXEC = true, .NOFOLLOW = true });
    if (fd < 0) return error.FileSyncFailed;
    defer _ = darwin.close(fd);
    while (darwin.fcntl(fd, darwin.F.FULLFSYNC, @as(c_int, 0)) != 0) {
        if (darwin.errno(@as(c_int, -1)) != .INTR) return error.FileSyncFailed;
    }
}

fn syncParent(path: []const u8) Error!void {
    if (windows) return; // MoveFileEx WRITE_THROUGH; file FlushFileBuffers on commits.
    if (sb0) return; // Every block_fs name change is its own metadata commit.
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
    var end: usize = 0;
    for (path, 0..) |byte, i| if (byte == '/') {
        end = if (i == 0) 1 else i;
    };
    const parent = if (end == 0) "." else path[0..end];
    var buf: [path_capacity]u8 = undefined;
    const z = try narrowPath(parent, &buf);
    if (builtin.os.tag == .macos) {
        const fd = darwin.open(z.ptr, .{ .DIRECTORY = true, .CLOEXEC = true });
        if (fd < 0) return error.FileSyncFailed;
        defer _ = darwin.close(fd);
        while (darwin.fsync(fd) != 0) {
            if (darwin.errno(@as(c_int, -1)) != .INTR) return error.FileSyncFailed;
        }
    } else {
        const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.FileSyncFailed;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        while (true) {
            switch (linux.errno(linux.fsync(fd))) {
                .SUCCESS => return,
                .INTR => continue,
                else => return error.FileSyncFailed,
            }
        }
    }
}

/// Read a whole small named file (configuration such as a SCRAM verifier or
/// a TLS certificate/key) into `buffer`; returns its length. Read-only and
/// unlocked like File.openReadOnly. A missing file is FileNotFound (other
/// open failures FileOpenFailed); a file larger than `buffer` or one that
/// changes length while read is FileReadFailed. On SB0 the name lives in the
/// block_fs store on the storage window.
pub fn readNamed(path: []const u8, buffer: []u8) Error!usize {
    var file = File.openReadOnly(path) catch |err| switch (err) {
        error.FileOpenFailed => return if (exists(path)) error.FileOpenFailed else error.FileNotFound,
        else => return err,
    };
    defer file.close();
    const size = try file.length();
    if (size > buffer.len) return error.FileReadFailed;
    const total: usize = @intCast(size);
    var done: usize = 0;
    while (done < total) {
        const n = try file.readAt(done, buffer[done..total]);
        if (n == 0) return error.FileReadFailed;
        done += n;
    }
    return total;
}

/// Whether openExisting would find `path` (it is closed again at once).
fn exists(path: []const u8) bool {
    var file = File.openExisting(path) catch |err| return err == error.DataDirectoryBusy;
    file.close();
    return true;
}

/// Intended for caller-owned retired snapshots/test artifacts; never active WAL.
pub fn remove(path: []const u8) Error!void {
    if (windows) {
        var buf: [path_capacity]u16 = undefined;
        const z = try widePath(path, &buf);
        if (Win.DeleteFileW(z.ptr) == 0) return error.FileRemoveFailed;
    } else if (builtin.os.tag == .linux) {
        var buf: [path_capacity]u8 = undefined;
        const z = try narrowPath(path, &buf);
        if (linux.errno(linux.unlinkat(linux.AT.FDCWD, z.ptr, 0)) != .SUCCESS) return error.FileRemoveFailed;
        try syncParent(path);
    } else if (builtin.os.tag == .macos) {
        var buf: [path_capacity]u8 = undefined;
        const z = try narrowPath(path, &buf);
        if (darwin.unlinkat(darwin.AT.FDCWD, z.ptr, 0) != 0) return error.FileRemoveFailed;
        try syncParent(path);
    } else if (sb0) {
        try validatePath(path);
        sb0_files.remove(path) catch return error.FileRemoveFailed;
    } else return error.UnsupportedPlatform;
}
