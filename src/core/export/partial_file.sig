//! A file that appears only when it is complete. Bytes go to
//! "<name>.partial"; a small log beside it holds a checksum per finished
//! section. After an interruption the next run with the same job key checks
//! the logged sections and goes on after the last sound one. `publish` gives
//! the file its real name in one step.
const std = @import("std");
const db = @import("db_file");
const disk = @import("disk.sig");

const key_len = 32;
const record_len = 16;
/// Room to leave free on the disk besides the file itself.
pub const spare: u64 = 32 << 20;

pub const Error = error{ OutputExists, OutputBusy, NotEnoughSpace, SectionSize, NameTooLong } || db.Error;

pub const Options = struct {
    replace: bool = false,
    @"resume": bool = true,
    /// Set for a file that is one of several: the room is checked by the caller.
    check_space: bool = true,
};

pub const Partial = struct {
    file: db.File = .{},
    log: db.File = .{},
    path: []const u8 = "",
    names: [2][4096]u8 = undefined,
    name_len: [2]usize = .{ 0, 0 },
    sizes: []const u64 = &.{},
    /// Where the bytes go instead of to a file.
    memory: ?[]u8 = null,
    /// Section being written and the bytes it has so far.
    section: usize = 0,
    done: u64 = 0,
    start: u64 = 0,
    hash: std.hash.Wyhash = .init(0),

    fn name(p: *const Partial, which: usize) []const u8 {
        return p.names[which][0..p.name_len[which]];
    }

    /// Opens or goes on with the file. `sizes` are the exact sizes of its
    /// sections, `path` and `sizes` must stay in place. Returns how many
    /// sections are already there. `scratch` is a read buffer.
    pub fn open(p: *Partial, path: []const u8, key: *const [key_len]u8, sizes: []const u64, options: Options, scratch: []u8) Error!usize {
        p.* = .{ .path = path, .sizes = sizes };
        for ([_][]const u8{ ".partial", ".partial.log" }, 0..) |ending, i| {
            const s = std.fmt.bufPrint(&p.names[i], "{s}{s}", .{ path, ending }) catch return error.NameTooLong;
            p.name_len[i] = s.len;
        }
        if (!options.replace and exists(path)) return error.OutputExists;
        errdefer p.close();
        if (options.@"resume" and try p.reopen(key, scratch)) {
            if (options.check_space) try p.checkSpace();
            return p.section;
        }
        // Left over from another job or a damaged one: names only this code uses.
        p.close();
        for (0..2) |i| if (exists(p.name(i))) db.remove(p.name(i)) catch return error.OutputBusy;
        if (options.check_space) try p.checkSpace();
        p.file = db.File.createExclusive(p.name(0)) catch |err| return busy(err);
        p.log = db.File.createExclusive(p.name(1)) catch |err| return busy(err);
        try p.log.appendAll(key);
        return 0;
    }

    /// All goes to `memory`, which holds the sum of `sizes`; there is nothing
    /// to seal or publish.
    pub fn hold(p: *Partial, memory: []u8, sizes: []const u64) void {
        p.* = .{ .memory = memory, .sizes = sizes };
    }

    fn busy(err: db.Error) Error {
        return if (err == error.DataDirectoryBusy) error.OutputBusy else err;
    }

    fn checkSpace(p: *Partial) Error!void {
        var need: u64 = spare;
        for (p.sizes[p.section..]) |s| need += s;
        if (disk.freeSpace(disk.parent(p.path))) |free| if (free < need) return error.NotEnoughSpace;
    }

    fn reopen(p: *Partial, key: *const [key_len]u8, scratch: []u8) Error!bool {
        if (!exists(p.name(0)) or !exists(p.name(1))) return false;
        p.file = db.File.openExisting(p.name(0)) catch |err| return busy(err);
        p.log = db.File.openExisting(p.name(1)) catch |err| return busy(err);
        var stored: [key_len]u8 = undefined;
        if (try readAll(&p.log, 0, &stored) != key_len or !std.mem.eql(u8, &stored, key)) return false;
        const length = try p.file.length();
        while (p.section < p.sizes.len) {
            const size = p.sizes[p.section];
            if (size > length - p.start) break;
            const want = try p.loggedHash(p.section) orelse break;
            if (try p.hashRange(p.start, size, scratch) != want) break;
            p.start += size;
            p.section += 1;
        }
        try p.file.truncate(p.start);
        try p.log.truncate(key_len + record_len * p.section);
        return true;
    }

    fn loggedHash(p: *Partial, section: usize) Error!?u64 {
        var record: [record_len]u8 = undefined;
        if (try readAll(&p.log, key_len + record_len * section, &record) != record_len) return null;
        if (std.mem.readInt(u64, record[0..8], .little) != section) return null;
        return std.mem.readInt(u64, record[8..16], .little);
    }

    fn hashRange(p: *Partial, from: u64, size: u64, scratch: []u8) Error!u64 {
        var h = std.hash.Wyhash.init(0);
        var at: u64 = 0;
        while (at < size) {
            const n: usize = @intCast(@min(scratch.len, size - at));
            if (try readAll(&p.file, from + at, scratch[0..n]) != n) return error.FileReadFailed;
            h.update(scratch[0..n]);
            at += n;
        }
        return h.final();
    }

    /// Adds bytes to the current section. Sections of size 0 close themselves.
    pub fn write(p: *Partial, bytes: []const u8) Error!void {
        if (p.section >= p.sizes.len or bytes.len > p.sizes[p.section] - p.done) return error.SectionSize;
        if (p.memory) |all| {
            const at: usize = @intCast(p.start + p.done);
            if (bytes.len > all.len - at) return error.SectionSize;
            @memcpy(all[at..][0..bytes.len], bytes);
        } else {
            try p.file.appendAll(bytes);
            p.hash.update(bytes);
        }
        p.done += bytes.len;
        if (p.done < p.sizes[p.section]) return;
        if (p.memory == null) {
            var record: [record_len]u8 = undefined;
            std.mem.writeInt(u64, record[0..8], p.section, .little);
            std.mem.writeInt(u64, record[8..16], p.hash.final(), .little);
            try p.log.appendAll(&record);
        }
        p.start += p.done;
        p.section += 1;
        p.done = 0;
        p.hash = .init(0);
    }

    pub fn complete(p: *const Partial) bool {
        return p.section == p.sizes.len;
    }

    /// Reads back from the unfinished file, for the check before publishing.
    pub fn readBack(p: *Partial, offset: u64, out: []u8) Error!void {
        if (try readAll(&p.file, offset, out) != out.len) return error.FileReadFailed;
    }
    /// Checksum that was logged when the section was written.
    pub fn sectionHash(p: *Partial, section: usize) Error!u64 {
        return try p.loggedHash(section) orelse error.FileReadFailed;
    }

    /// Puts all bytes on the disk and lets go of the files; they stay partial.
    pub fn seal(p: *Partial) Error!void {
        if (!p.complete()) return error.SectionSize;
        try p.file.sync();
        p.close();
    }
    /// After `seal`: the file takes its name.
    pub fn publish(p: *Partial) Error!void {
        try db.replaceAtomic(p.name(0), p.path);
        db.remove(p.name(1)) catch {};
    }
    /// Lets go of the files; the next run can go on from here.
    pub fn close(p: *Partial) void {
        p.file.close();
        p.log.close();
    }
    /// Removes what was written so far.
    pub fn discard(p: *Partial) void {
        p.close();
        for (0..2) |i| if (p.name_len[i] != 0 and exists(p.name(i))) db.remove(p.name(i)) catch {};
    }
};

pub fn exists(path: []const u8) bool {
    var f = db.File.openReadShared(path) catch return false;
    f.close();
    return true;
}

/// Reads until `out` is full or the file ends.
pub fn readAll(file: *db.File, offset: u64, out: []u8) db.Error!usize {
    var got: usize = 0;
    while (got < out.len) {
        const n = try file.readAt(offset + got, out[got..]);
        if (n == 0) break;
        got += n;
    }
    return got;
}

test "partial_file: into memory" {
    var bytes: [8]u8 = undefined;
    var p: Partial = .{};
    p.hold(&bytes, &.{ 3, 5 });
    try p.write("abc");
    try p.write("de");
    try std.testing.expect(!p.complete());
    try p.write("fgh");
    try std.testing.expect(p.complete());
    try std.testing.expectError(error.SectionSize, p.write("i"));
    try std.testing.expectEqualStrings("abcdefgh", &bytes);
}
