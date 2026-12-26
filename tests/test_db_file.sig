const std = @import("std");
const builtin = @import("builtin");
const disk = @import("db_file");
const log = @import("durable_log");
const Win = struct {
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
};
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.DatabaseFileContractFailed;
}
const Replay = struct {
    sequence: u64 = 0,
    pub fn apply(self: *Replay, sequence: u64, payload: []const u8) !void {
        try check(sequence == self.sequence + 1 and std.mem.eql(u8, payload, "durable transaction"));
        self.sequence = sequence;
    }

    fn verifyCheckpoint(self: *Replay, marker: log.Frame, payload: []const u8) !void {
        try check(marker.sequence == 1 and std.mem.eql(u8, payload, "durable transaction"));
        self.sequence = marker.sequence;
    }

    fn applyFrame(self: *Replay, frame: log.Frame, payload: []const u8) !void {
        return self.apply(frame.sequence, payload);
    }
};

fn expectWriterBusy(lock: *disk.WriterLock, path: []const u8) !void {
    if (lock.acquire(path)) |_| return error.ConcurrentWriterAccepted else |err| try check(err == error.DataDirectoryBusy);
}

fn testStreamFile(pid: u32) !void {
    const stream = disk.StreamFile;
    var name: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "sig-out/db-file-contract-{d}.stream", .{pid});
    var seed = try disk.File.createExclusive(path);
    defer disk.remove(path) catch {};
    defer seed.close();
    try seed.appendAll("old file contents");
    seed.close();

    const output = try stream.open(path, true);
    const written = stream.write(output, "a\x00b\xff");
    try stream.close(output);
    try written;

    const input = try stream.open(path, false);
    var buffer: [8]u8 = undefined;
    const read = stream.read(input, &buffer);
    try stream.close(input);
    try check(std.mem.eql(u8, buffer[0..try read], "a\x00b\xff"));
}

/// Entries of a directory and the status of a path (pg_ls_dir and
/// pg_stat_file read the server's files through them).
fn testDirectory(pid: u32) !void {
    var name: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "sig-out/db-file-contract-{d}.listed", .{pid});
    var seed = try disk.File.createExclusive(path);
    defer disk.remove(path) catch {};
    defer seed.close();
    try seed.appendAll("twelve bytes");
    seed.close();

    const file = try disk.pathStatus(path);
    try check(file.regular and !file.directory and file.size == 12);
    // Written just now: later than 2020 in any case.
    try check(file.modified_us.? > 1577836800 * 1000000 and file.accessed_us != null);
    try check((file.changed_us == null) == (builtin.os.tag == .windows) and (file.created_us == null) == (builtin.os.tag != .windows));
    const parent = try disk.pathStatus("sig-out");
    try check(parent.directory and !parent.regular);
    if (disk.pathStatus("sig-out/no such file")) |_| return error.MissingFileFound else |err| try check(err == error.FileNotFound);

    const Walk = struct {
        wanted: []const u8,
        found: usize = 0,
        dots: usize = 0,
        seen: usize = 0,
        limit: usize = std.math.maxInt(usize),
        fn each(self: *@This(), entry: []const u8) anyerror!bool {
            self.seen += 1;
            if (std.mem.eql(u8, entry, self.wanted)) self.found += 1;
            if (std.mem.eql(u8, entry, ".") or std.mem.eql(u8, entry, "..")) self.dots += 1;
            return self.seen < self.limit;
        }
    };
    var walk: Walk = .{ .wanted = path["sig-out/".len..] };
    try disk.listDirectory("sig-out", &walk, &Walk.each);
    try check(walk.found == 1 and walk.dots == 2);
    // The visitor ends the listing.
    walk = .{ .wanted = "", .limit = 1 };
    try disk.listDirectory("sig-out/", &walk, &Walk.each);
    try check(walk.seen == 1);
    if (disk.listDirectory("sig-out/no such directory", &walk, &Walk.each)) |_| return error.MissingDirectoryListed else |err| try check(err == error.FileNotFound);
    if (disk.listDirectory(path, &walk, &Walk.each)) |_| return error.FileListedAsDirectory else |err| try check(err == error.NotRegularFile);
}

fn testWriterLock(pid: u32, first_generation: []const u8, manifest: []const u8, temporary: []const u8) !void {
    var lock_buffer: [256]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&lock_buffer, "sig-out/db-file-contract-{d}.writer-lock", .{pid});
    var generation_buffer: [256]u8 = undefined;
    const second_generation = try std.fmt.bufPrint(&generation_buffer, "sig-out/db-file-contract-{d}.wal.2", .{pid});

    var owner: disk.WriterLock = .{};
    var contender: disk.WriterLock = .{};
    if (owner.acquireExisting(lock_path)) |_| return error.MissingWriterLockCreated else |err| try check(err == error.FileNotFound);
    var seed = try disk.File.createExclusive(lock_path);
    defer disk.remove(lock_path) catch {};
    seed.close();
    defer owner.close();
    defer contender.close();
    if (owner.acquire("")) |_| return error.EmptyLockPathAccepted else |err| try check(err == error.InvalidPath);
    try owner.acquireExisting(lock_path);
    if (owner.acquireExisting(second_generation)) |_| return error.HeldWriterReplaced else |err| try check(err == error.DataDirectoryBusy);
    if (contender.acquireExisting(lock_path)) |_| return error.ConcurrentWriterAccepted else |err| try check(err == error.DataDirectoryBusy);
    try expectWriterBusy(&owner, second_generation);
    try expectWriterBusy(&contender, lock_path);

    var old = try disk.File.openExisting(first_generation);
    old.close();
    try expectWriterBusy(&contender, lock_path);

    var next = try disk.File.createExclusive(second_generation);
    defer disk.remove(second_generation) catch {};
    defer next.close();
    try log.append(&next, 1, "durable transaction");
    next.close();
    var pointer = try disk.File.createExclusive(temporary);
    defer disk.remove(temporary) catch {};
    defer pointer.close();
    try pointer.appendAll(second_generation);
    try pointer.sync();
    pointer.close();
    try disk.replaceAtomic(temporary, manifest);
    try expectWriterBusy(&contender, lock_path);

    var scratch: [128]u8 = undefined;
    pointer = try disk.File.openReadOnly(manifest);
    const selected = try pointer.readAt(0, &scratch);
    try check(std.mem.eql(u8, scratch[0..selected], second_generation));
    pointer.close();
    next = try disk.File.openExisting(scratch[0..selected]);
    var replay: Replay = .{};
    const recovered = try log.recover(&next, &scratch, &replay, Replay.apply);
    try check(recovered.sequence == 1 and !recovered.truncated_tail);
    try expectWriterBusy(&contender, lock_path);
    next.close();
    owner.close();
    seed = try disk.File.openExisting(lock_path);
    seed.close();
    try contender.acquire(lock_path);
    try expectWriterBusy(&owner, lock_path);
    contender.close();
    owner.close();
    try owner.acquire(lock_path);
}

const Seen = struct {
    count: u64 = 0,
    pub fn apply(self: *Seen, sequence: u64, payload: []const u8) !void {
        try check(sequence == self.count + 1 and payload.len == 100);
        self.count = sequence;
    }
};

/// reserveAhead: appends overwrite a stable zero region; length() is the
/// appended bytes; recovery (both policies) reads the zero tail a crash
/// leaves as the end of the log; close() trims the region; a reader
/// copying a live log stops at frameEnd, before bytes still being written.
fn testReserveAhead(pid: u32) !void {
    var name: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "sig-out/db-file-contract-{d}.reserved", .{pid});
    var file = try disk.File.createExclusive(path);
    defer disk.remove(path) catch {};
    var open = true;
    defer if (open) file.close();
    try file.reserveAhead(64 * 1024);
    const payload: [100]u8 = @splat('r');
    var sequence: u64 = 0;
    while (sequence < 1000) {
        sequence += 1;
        try log.appendKindUnsynced(&file, sequence, &payload, 2);
    }
    try file.sync();
    const appended = 1000 * (100 + log.overhead);
    try check(try file.length() == appended);
    var reader = try disk.File.openReadShared(path);
    const physical = try reader.length();
    try check(physical > appended and physical % (64 * 1024) == 0);
    try check(try log.frameEnd(&reader, @as(u32, 1) << 2) == appended);
    reader.close();
    // A crash here leaves the zero region: recovery ends cleanly at it.
    file.reserve_step = 0;
    file.close();
    {
        // Live writers recover fail-closed: the zero tail reads as never
        // written, and recovery truncates it.
        var reopened = try disk.File.openExisting(path);
        defer reopened.close();
        var scratch: [256]u8 = undefined;
        var seen: Seen = .{};
        const recovery = try log.recoverKindPolicy(&reopened, &scratch, &seen, Seen.apply, 2, .fail_closed);
        try check(recovery.sequence == 1000 and recovery.valid_bytes == appended and !recovery.corrupt_tail);
        try check(recovery.truncated_tail and try reopened.length() == appended);
    }
    file = try disk.File.openExisting(path);
    try file.reserveAhead(64 * 1024);
    try check(try file.length() == appended);
    try log.appendKindUnsynced(&file, 1001, &payload, 2);
    try file.sync();
    try file.truncate(appended);
    try check(try file.length() == appended);
    try log.appendKindUnsynced(&file, 1001, &payload, 2);
    try file.sync();
    file.close();
    open = false;
    var trimmed = try disk.File.openReadShared(path);
    defer trimmed.close();
    try check(try trimmed.length() == appended + 100 + log.overhead);
}

pub fn main(init: std.process.Init) !void {
    const pid: u32 = if (builtin.os.tag == .windows) Win.GetCurrentProcessId() else if (builtin.os.tag == .macos) @intCast(std.c.getpid()) else @intCast(std.os.linux.getpid());
    try testStreamFile(pid);
    try testDirectory(pid);
    try testReserveAhead(pid);
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "sig-out/db-file-contract-{d}.wal", .{pid});
    var snapshot_buffer: [256]u8 = undefined;
    const snapshot_path = try std.fmt.bufPrint(&snapshot_buffer, "sig-out/db-file-contract-{d}.snapshot", .{pid});
    var temporary_buffer: [256]u8 = undefined;
    const temporary_path = try std.fmt.bufPrint(&temporary_buffer, "sig-out/db-file-contract-{d}.snapshot.tmp", .{pid});
    // Unique, exclusively created artifacts: never overwrite unrelated files.
    var file = try disk.File.createExclusive(path);
    defer disk.remove(path) catch {};
    var open = true;
    defer if (open) file.close();
    try check(try file.length() == 0);
    if (builtin.os.tag == .macos) {
        // Persistent handles must not leak across exec; creation must never
        // grant group/other access (the process umask can restrict it further).
        try check(std.c.fcntl(file.handle, std.c.F.GETFD) & std.c.FD_CLOEXEC != 0);
        var metadata: std.c.Stat = undefined;
        try check(std.c.fstat(file.handle, &metadata) == 0);
        try check(metadata.mode & 0o077 == 0);
    }
    if (disk.File.createExclusive(path)) |duplicate_value| {
        var duplicate = duplicate_value;
        duplicate.close();
        return error.ExclusiveCreateOverwroteFile;
    } else |_| try check(true);
    if (disk.File.open(path)) |duplicate_value| {
        var duplicate = duplicate_value;
        duplicate.close();
        return error.ConcurrentWriterAccepted;
    } else |err| try check(err == error.DataDirectoryBusy);
    try log.append(&file, 1, "durable transaction");
    const committed_length = try file.length();
    try check(committed_length == log.overhead + "durable transaction".len);
    // Read-only resource handles (zone data) share with the locked writer,
    // read the same bytes and never create files.
    var reader = try disk.File.openReadOnly(path);
    var shared: [64]u8 = undefined;
    try check(try reader.length() == committed_length);
    const shared_count = try reader.readAt(0, &shared);
    try check(shared_count == @min(shared.len, committed_length));
    reader.close();
    var missing_buffer: [256]u8 = undefined;
    const missing_path = try std.fmt.bufPrint(&missing_buffer, "sig-out/db-file-contract-{d}.missing", .{pid});
    if (disk.File.openReadOnly(missing_path)) |unexpected_value| {
        var unexpected = unexpected_value;
        unexpected.close();
        return error.ReadOnlyOpenCreatedFile;
    } else |err| try check(err == error.FileOpenFailed);
    try file.appendAll("RAMS");
    try file.sync();
    file.close();
    open = false;
    // openExisting reports absence as FileNotFound (missing file or missing
    // directory component), still opens an existing file and never creates.
    var existing = try disk.File.openExisting(path);
    try check(try existing.length() == committed_length + 4);
    existing.close();
    if (disk.File.openExisting(missing_path)) |unexpected_value| {
        var unexpected = unexpected_value;
        unexpected.close();
        return error.MissingFileOpened;
    } else |err| try check(err == error.FileNotFound);
    var absent_buffer: [256]u8 = undefined;
    const absent_path = try std.fmt.bufPrint(&absent_buffer, "sig-out/db-file-contract-{d}.absent/child.wal", .{pid});
    if (disk.File.openExisting(absent_path)) |unexpected_value| {
        var unexpected = unexpected_value;
        unexpected.close();
        return error.MissingDirectoryOpened;
    } else |err| try check(err == error.FileNotFound);
    // Creating opens never report FileNotFound; nothing above created a file
    // or directory (exclusive creation proves the file was still absent).
    if (disk.File.open(absent_path)) |unexpected_value| {
        var unexpected = unexpected_value;
        unexpected.close();
        return error.MissingDirectoryCreated;
    } else |err| try check(err == error.FileOpenFailed);
    var fresh = try disk.File.createExclusive(missing_path);
    try check(try fresh.length() == 0);
    fresh.close();
    try disk.remove(missing_path);
    file = try disk.File.open(path);
    open = true;
    var scratch: [128]u8 = undefined;
    var replay: Replay = .{};
    const result = try log.recover(&file, &scratch, &replay, Replay.apply);
    try check(result.sequence == 1 and result.truncated_tail and try file.length() == committed_length);
    try log.append(&file, 2, "durable transaction");
    file.close();
    open = false;
    file = try disk.File.open(path);
    open = true;
    replay = .{};
    const twice = try log.recover(&file, &scratch, &replay, Replay.apply);
    try check(twice.sequence == 2 and !twice.truncated_tail);
    const first_frame: log.Frame = .{ .offset = 0, .sequence = 1, .kind = 1, .payload_len = "durable transaction".len };
    try check(std.mem.eql(u8, try log.readFrame(&file, &scratch, first_frame), "durable transaction"));
    replay = .{};
    const anchored = try log.recoverAfterFrame(&file, &scratch, first_frame, &replay, Replay.verifyCheckpoint, Replay.applyFrame, null, @as(u32, 1) << 1);
    try check(anchored.sequence == 2 and anchored.valid_bytes == twice.valid_bytes and !anchored.truncated_tail);
    try check(replay.sequence == 2);
    try check(try file.length() == twice.valid_bytes);
    var empty: [0]u8 = .{};
    try check(try file.readAt(0, &empty) == 0);
    try check(try file.readAt(try file.length(), &scratch) == 0);
    var batch: [256]u8 = undefined;
    const payloads = [_][]const u8{ "durable transaction", "durable transaction" };
    try check(try log.appendBatch(&file, twice.sequence, &payloads, 1, &batch) == 4);
    file.close();
    open = false;
    file = try disk.File.openExisting(path);
    open = true;
    replay = .{};
    const grouped = try log.recover(&file, &scratch, &replay, Replay.apply);
    try check(grouped.sequence == 4 and !grouped.truncated_tail and replay.sequence == 4);
    // Replacing a snapshot preserves old target until the new file is synced.
    var snapshot = try disk.File.createExclusive(snapshot_path);
    defer disk.remove(snapshot_path) catch {};
    try snapshot.appendAll("old snapshot");
    try snapshot.sync();
    snapshot.close();
    var temporary = try disk.File.createExclusive(temporary_path);
    defer disk.remove(temporary_path) catch {};
    try temporary.appendAll("new snapshot");
    try temporary.sync();
    temporary.close();
    try disk.replaceAtomic(temporary_path, snapshot_path);
    snapshot = try disk.File.open(snapshot_path);
    defer snapshot.close();
    const n = try snapshot.readAt(0, &scratch);
    try check(std.mem.eql(u8, scratch[0..n], "new snapshot"));
    // Source no longer exists: failed replace leaves target readable/unmodified.
    if (disk.replaceAtomic(temporary_path, snapshot_path)) |_| return error.MissingSourceAccepted else |err| try check(err == error.FileRenameFailed);
    const again = try snapshot.readAt(0, &scratch);
    try check(std.mem.eql(u8, scratch[0..again], "new snapshot"));
    snapshot.close();
    temporary = try disk.File.createExclusive(temporary_path);
    try temporary.appendAll("new non-overwriting backup");
    try temporary.sync();
    temporary.close();
    if (builtin.os.tag == .macos) {
        var link_buffer: [256]u8 = undefined;
        const link_bytes = try std.fmt.bufPrint(link_buffer[0 .. link_buffer.len - 1], "sig-out/db-file-contract-{d}.link", .{pid});
        link_buffer[link_bytes.len] = 0;
        const link_path = link_buffer[0..link_bytes.len :0];
        // Relative target is interpreted from the symlink's own directory.
        var target_buffer: [256]u8 = undefined;
        const target_bytes = try std.fmt.bufPrint(target_buffer[0 .. target_buffer.len - 1], "db-file-contract-{d}.snapshot", .{pid});
        target_buffer[target_bytes.len] = 0;
        const target_name = target_buffer[0..target_bytes.len :0];
        try check(std.c.symlinkat(target_name.ptr, std.c.AT.FDCWD, link_path.ptr) == 0);
        defer disk.remove(link_path) catch {};
        if (disk.File.open(link_path)) |unexpected_value| {
            var unexpected = unexpected_value;
            unexpected.close();
            return error.SymlinkDatabaseOpened;
        } else |err| try check(err == error.FileOpenFailed);
        if (disk.publishNew(temporary_path, link_path)) |_| return error.SymlinkTargetOverwritten else |err| try check(err == error.FileRenameFailed);
        var link_contents: [256]u8 = undefined;
        const link_len = std.c.readlinkat(std.c.AT.FDCWD, link_path.ptr, &link_contents, link_contents.len);
        try check(link_len == target_name.len and std.mem.eql(u8, link_contents[0..target_name.len], target_name));
    }
    if (disk.publishNew(temporary_path, snapshot_path)) |_| return error.ExistingTargetOverwritten else |err| try check(err == error.FileRenameFailed);
    snapshot = try disk.File.open(snapshot_path);
    const preserved = try snapshot.readAt(0, &scratch);
    try check(std.mem.eql(u8, scratch[0..preserved], "new snapshot"));
    snapshot.close();
    try disk.remove(snapshot_path);
    try disk.publishNew(temporary_path, snapshot_path);
    snapshot = try disk.File.open(snapshot_path);
    const published = try snapshot.readAt(0, &scratch);
    try check(std.mem.eql(u8, scratch[0..published], "new non-overwriting backup"));
    if (disk.File.open("bad\x00path")) |_| return error.InvalidPathAccepted else |err| try check(err == error.InvalidPath);
    file.poison();
    if (file.appendAll("no")) |_| return error.PoisonedWriteAccepted else |err| try check(err == error.WriterPoisoned);
    if (file.sync()) |_| return error.PoisonedSyncAccepted else |err| try check(err == error.WriterPoisoned);
    if (file.truncate(0)) |_| return error.PoisonedTruncateAccepted else |err| try check(err == error.WriterPoisoned);
    // Exercise native failed syscalls as well as explicit poison guards.
    var invalid_file: disk.File = .{};
    if (invalid_file.appendAll("invalid")) |_| return error.InvalidNativeWriteAccepted else |_| try check(invalid_file.poisoned);
    if (invalid_file.sync()) |_| return error.InvalidNativeSyncAccepted else |err| try check(err == error.WriterPoisoned);
    invalid_file = .{};
    if (invalid_file.sync()) |_| return error.InvalidNativeFlushAccepted else |_| try check(invalid_file.poisoned);
    snapshot.close();
    file.close();
    open = false;
    try testWriterLock(pid, path, snapshot_path, temporary_path);
    var report_buf: [160]u8 = undefined;
    const report = try std.fmt.bufPrint(&report_buf, "{{\"suite\":\"db_file\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
