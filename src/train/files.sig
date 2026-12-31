//! What a run asks of the disk: whole files mapped to read, safetensors files
//! written, and folders that get their real name when they are whole.
const std = @import("std");
const builtin = @import("builtin");
const db = @import("db_file");
const disk = @import("model_export").disk;
const windows = builtin.os.tag == .windows;
const linux = std.os.linux;
const on_linux = builtin.os.tag == .linux;

const Win = struct {
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) *anyopaque;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetFileSizeEx(*anyopaque, *i64) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileMappingW(*anyopaque, ?*anyopaque, u32, u32, u32, ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn MapViewOfFile(*anyopaque, u32, u32, u32, usize) callconv(.winapi) ?[*]const u8;
    extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) c_int;
    extern "kernel32" fn RemoveDirectoryW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileTime(*anyopaque, ?*u64, ?*u64, *align(4) u64) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
    extern "kernel32" fn FindFirstFileW([*:0]const u16, *Found) callconv(.winapi) *anyopaque;
    extern "kernel32" fn FindNextFileW(*anyopaque, *Found) callconv(.winapi) c_int;
    extern "kernel32" fn FindClose(*anyopaque) callconv(.winapi) c_int;
    const Found = extern struct { attributes: u32, times: [6]u32, size_high: u32, size_low: u32, reserved: [2]u32, name: [260]u16, short: [14]u16, pad: [4]u16 };
    const invalid = std.math.maxInt(usize);
    const folder = 0x10;
    const link = 0x400;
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
/// The same questions to Linux, by its system calls.
const Lin = struct {
    /// What the last one that failed gave; 0: none did.
    var last: u32 = 0;

    fn ok(rc: usize) bool {
        last = @backingInt(linux.errno(rc));
        return last == 0;
    }
    const Path = struct {
        buf: [4096]u8 = undefined,
        fn of(p: *Path, path: []const u8) ?[*:0]const u8 {
            if (path.len == 0) return null;
            return (std.fmt.bufPrintSentinel(&p.buf, "{s}", .{path}, 0) catch return null).ptr;
        }
    };
    /// A link is told of as itself.
    fn about(path: []const u8) ?linux.Statx {
        var p: Path = .{};
        var out: linux.Statx = undefined;
        // That nothing is there is an answer, and none for `failed`.
        defer last = 0;
        return if (ok(linux.statx(linux.AT.FDCWD, p.of(path) orelse return null, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &out))) out else null;
    }
    fn isFolder(s: *const linux.Statx) bool {
        return s.mode & linux.S.IFMT == linux.S.IFDIR;
    }
    fn open(path: []const u8, flags: linux.O) ?i32 {
        var p: Path = .{};
        const rc = linux.openat(linux.AT.FDCWD, p.of(path) orelse return null, flags, 0);
        return if (ok(rc)) @intCast(rc) else null;
    }
    fn map(path: []const u8) Error!Map {
        const file = open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return failed("opening", path, error.FileMissing);
        defer _ = linux.close(file);
        var s: linux.Statx = undefined;
        if (!ok(linux.statx(file, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &s))) return failed("measuring", path, error.FileUnreadable);
        if (isFolder(&s)) return failed("opening", path, error.FileMissing);
        if (s.size == 0) return .{};
        const size: usize = @intCast(s.size);
        const rc = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, file, 0);
        if (!ok(rc)) return failed("mapping", path, error.FileUnreadable);
        const written = @as(i128, s.mtime.sec) * std.time.ns_per_s + s.mtime.nsec;
        return .{ .bytes = @as([*]const u8, @ptrFromInt(rc))[0..size], .written = std.math.lossyCast(u64, written) };
    }
    fn list(path: []const u8, out: []Name) Error![]Name {
        const dir = open(path, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }) orelse return failed("listing", path, error.FolderProblem);
        defer _ = linux.close(dir);
        var room: [8192]u8 align(8) = undefined;
        var n: usize = 0;
        while (true) {
            const got = linux.getdents64(dir, &room, room.len);
            if (!ok(got)) return failed("listing", path, error.FolderProblem);
            if (got == 0) return out[0..n];
            var at: usize = 0;
            while (at < got) {
                // linux_dirent64: number, offset, length of it all, type, name.
                const kind = room[at + 18];
                const s = std.mem.sliceTo(room[at + 19 .. got], 0);
                at += std.mem.readInt(u16, room[at + 16 ..][0..2], .little);
                if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) continue;
                if (s.len == 0 or s.len > 60 or n == out.len) return error.FolderProblem;
                // A link counts as a folder that is not ours, so that nobody
                // goes through it.
                var folder = kind == linux.DT.DIR or kind == linux.DT.LNK;
                if (kind == linux.DT.UNKNOWN) {
                    var b: [4096]u8 = undefined;
                    const x = about(try join(&b, path, s)) orelse return error.FolderProblem;
                    folder = x.mode & linux.S.IFMT != linux.S.IFREG;
                }
                out[n] = .{ .text = undefined, .len = @intCast(s.len), .folder = folder };
                @memcpy(out[n].text[0..s.len], s);
                n += 1;
            }
        }
    }
    fn removeFile(path: []const u8) bool {
        var p: Path = .{};
        return ok(linux.unlink(p.of(path) orelse return false));
    }
    fn removeEmpty(path: []const u8) bool {
        var p: Path = .{};
        return ok(linux.rmdir(p.of(path) orelse return false));
    }
    /// Also makes sure that the name is on the disk.
    fn rename(from: []const u8, to: []const u8) bool {
        var a: Path = .{};
        var b: Path = .{};
        if (!ok(linux.rename(a.of(from) orelse return false, b.of(to) orelse return false))) return false;
        defer last = 0;
        const above = open(disk.parent(to), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }) orelse return true;
        _ = linux.fsync(above);
        _ = linux.close(above);
        return true;
    }
    fn wordsOf(code: u32) []const u8 {
        return switch (@as(linux.E, @fromBackingInt(@intCast(code)))) {
            .NOENT => " (it is not there)",
            .ACCES, .PERM => " (not allowed)",
            .NOMEM => " (too little memory)",
            .BUSY, .TXTBSY => " (another program uses it)",
            .NOSPC, .DQUOT => " (the disk is full)",
            .IO => " (the disk could not read it)",
            else => "",
        };
    }
};

pub const Error = error{ FileMissing, FileUnreadable, FolderProblem, NotEnoughSpace } || db.Error;

/// The last thing that did not work: what, the file, the system's number.
pub var trouble: []const u8 = "";
pub var trouble_error: anyerror = error.None;
var trouble_room: [1000]u8 = undefined;
fn failed(what: []const u8, path: []const u8, e: Error) Error {
    const end = path[path.len - @min(path.len, 700) ..];
    trouble_error = e;
    if (!windows) {
        // What came from db_file.sig has a name only.
        trouble = (if (Lin.last == 0)
            std.fmt.bufPrint(&trouble_room, "{s} {s}: {s}", .{ what, end, @errorName(e) })
        else
            std.fmt.bufPrint(&trouble_room, "{s} {s}: error {d}{s}", .{ what, end, Lin.last, if (on_linux) Lin.wordsOf(Lin.last) else "" })) catch what;
        Lin.last = 0;
        return e;
    }
    const code = Win.GetLastError();
    const words = switch (code) {
        2, 3 => " (it is not there)",
        5 => " (not allowed)",
        8, 14, 1450, 1455 => " (too little memory)",
        32, 33 => " (another program uses it)",
        39, 112 => " (the disk is full)",
        1117, 23 => " (the disk could not read it)",
        else => "",
    };
    trouble = std.fmt.bufPrint(&trouble_room, "{s} {s}: Windows error {d}{s}", .{ what, end, code, words }) catch what;
    return e;
}

/// A whole file to read. Only pages that are looked at take memory, and the
/// system may drop them again.
pub const Map = struct {
    bytes: []const u8 = "",
    /// When it was written last; 0 when the system does not say.
    written: u64 = 0,

    pub fn open(path: []const u8) Error!Map {
        if (on_linux) return Lin.map(path);
        if (!windows) return error.UnsupportedPlatform;
        var wide: Wide = .{};
        const file = Win.CreateFileW(wide.of(path) orelse return error.FileMissing, 0x80000000, 7, null, 3, 0x80, null);
        if (@intFromPtr(file) == Win.invalid) return failed("opening", path, error.FileMissing);
        defer _ = Win.CloseHandle(file);
        var size: i64 = 0;
        if (Win.GetFileSizeEx(file, &size) == 0) return failed("measuring", path, error.FileUnreadable);
        if (size == 0) return .{};
        const map = Win.CreateFileMappingW(file, null, 2, 0, 0, null) orelse return failed("mapping", path, error.FileUnreadable);
        defer _ = Win.CloseHandle(map);
        const ptr = Win.MapViewOfFile(map, 4, 0, 0, 0) orelse return failed("mapping", path, error.FileUnreadable);
        var written: u64 = 0;
        if (Win.GetFileTime(file, null, null, &written) == 0) written = 0;
        return .{ .bytes = ptr[0..@intCast(size)], .written = written };
    }
    pub fn close(m: *Map) void {
        if (windows and m.bytes.len > 0) _ = Win.UnmapViewOfFile(m.bytes.ptr);
        if (on_linux and m.bytes.len > 0) _ = linux.munmap(m.bytes.ptr, m.bytes.len);
        m.* = .{};
    }
};

/// Joins folder and name; the text lies in `out`.
pub fn join(out: []u8, folder: []const u8, name: []const u8) Error![]const u8 {
    return std.fmt.bufPrint(out, "{s}/{s}", .{ folder, name }) catch error.PathTooLong;
}
pub const makeFolder = disk.makeFolder;
pub fn exists(path: []const u8) bool {
    if (on_linux) return Lin.about(path) != null;
    var wide: Wide = .{};
    return windows and Win.GetFileAttributesW(wide.of(path) orelse return false) != 0xffffffff;
}
/// A folder of this name that is no link to somewhere else.
pub fn isOwnFolder(path: []const u8) bool {
    if (on_linux) return Lin.isFolder(&(Lin.about(path) orelse return false));
    if (!windows) return false;
    var wide: Wide = .{};
    const a = Win.GetFileAttributesW(wide.of(path) orelse return false);
    return a != 0xffffffff and a & Win.folder != 0 and a & Win.link == 0;
}

/// The names in a folder, at most `out.len` with 60 bytes each.
pub const Name = struct { text: [60]u8, len: u8, folder: bool };
fn list(path: []const u8, out: []Name) Error![]Name {
    if (!isOwnFolder(path)) return error.FolderProblem;
    if (on_linux) return Lin.list(path, out);
    var b: [4096]u8 = undefined;
    var wide: Wide = .{};
    const all = std.fmt.bufPrint(&b, "{s}/*", .{path}) catch return error.PathTooLong;
    var found: Win.Found = undefined;
    const h = Win.FindFirstFileW(wide.of(all) orelse return error.PathTooLong, &found);
    if (@intFromPtr(h) == Win.invalid) return failed("listing", path, error.FolderProblem);
    defer _ = Win.FindClose(h);
    var n: usize = 0;
    while (true) {
        const name = std.mem.sliceTo(&found.name, 0);
        var text: [800]u8 = undefined;
        const len = std.unicode.utf16LeToUtf8(&text, name) catch 0;
        const s = text[0..len];
        if (!std.mem.eql(u8, s, ".") and !std.mem.eql(u8, s, "..")) {
            if (len == 0 or len > 60 or n == out.len) return error.FolderProblem;
            out[n] = .{ .text = undefined, .len = @intCast(len), .folder = found.attributes & Win.folder != 0 };
            @memcpy(out[n].text[0..len], s);
            n += 1;
        }
        if (Win.FindNextFileW(h, &found) == 0) return out[0..n];
    }
}
/// How a model of texts says what its vector is, after sentence-transformers.
pub const pooling = "1_Pooling";
/// The folders that results may have.
const inner_folders = [_][]const u8{ pooling, @import("decision.sig").templates };
/// Deletes a folder that holds only files, as checkpoints and results do.
/// Links and other folders in it stop the work.
pub fn removeFolder(path: []const u8) Error!void {
    var names: [64]Name = undefined;
    var b: [4096]u8 = undefined;
    var wide: Wide = .{};
    for (try list(path, &names)) |*n| {
        if (n.folder) {
            const known = for (inner_folders) |x| {
                if (std.mem.eql(u8, n.text[0..n.len], x)) break x;
            } else return error.FolderProblem;
            try removeFolder(try join(&b, path, known));
            continue;
        }
        if (on_linux) {
            if (!Lin.removeFile(try join(&b, path, n.text[0..n.len]))) return failed("deleting", b[0 .. path.len + 1 + n.len], error.FileRemoveFailed);
        } else if (Win.DeleteFileW(wide.of(try join(&b, path, n.text[0..n.len])) orelse return error.PathTooLong) == 0) return failed("deleting", b[0 .. path.len + 1 + n.len], error.FileRemoveFailed);
    }
    if (on_linux) {
        if (!Lin.removeEmpty(path)) return failed("deleting", path, error.FileRemoveFailed);
    } else if (Win.RemoveDirectoryW(wide.of(path) orelse return error.PathTooLong) == 0) return failed("deleting", path, error.FileRemoveFailed);
}
/// The steps of the checkpoints in a folder, lowest first.
pub fn steps(path: []const u8, out: []u64) []u64 {
    var names: [1024]Name = undefined;
    var n: usize = 0;
    for (list(path, &names) catch return out[0..0]) |*name| {
        if (!name.folder or n == out.len) continue;
        const text = name.text[0..name.len];
        const step = std.fmt.parseInt(u64, text, 10) catch continue;
        var b: [24]u8 = undefined;
        // Only names this program gives.
        if (!std.mem.eql(u8, text, std.fmt.bufPrint(&b, "{d}", .{step}) catch continue)) continue;
        out[n] = step;
        n += 1;
    }
    std.mem.sort(u64, out[0..n], {}, std.sort.asc(u64));
    return out[0..n];
}

/// A new file that is written from start to end.
pub const Out = struct {
    file: db.File,
    path: []const u8,

    /// `path` stays as it is until `close`.
    pub fn make(path: []const u8) Error!Out {
        return .{ .path = path, .file = db.File.createExclusive(path) catch |e| return failed("making", path, e) };
    }
    pub fn put(o: *Out, bytes: []const u8) Error!void {
        o.file.appendAll(bytes) catch |e| return failed("writing", o.path, e);
    }
    /// All of it is on the disk.
    pub fn end(o: *Out) Error!void {
        o.file.sync() catch |e| return failed("writing", o.path, e);
    }
    pub fn close(o: *Out) void {
        o.file.close();
    }
};

/// A folder that is made under another name: `begin`, write into `path`,
/// `finish`. What an earlier try left behind is removed first.
pub const Folder = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    real: []const u8 = "",
    bytes: u64 = 0,

    pub fn begin(f: *Folder, real: []const u8, need: u64) Error!void {
        const s = std.fmt.bufPrint(&f.buf, "{s}.partial", .{real}) catch return error.PathTooLong;
        f.* = .{ .buf = f.buf, .len = s.len, .real = real };
        if (exists(s)) try removeFolder(s);
        // Room for the system and the studio's own files stays free.
        if (disk.freeSpace(disk.parent(real))) |free| if (free < need + (64 << 20)) return error.NotEnoughSpace;
        if (!disk.makeFolder(s)) return failed("making", s, error.FolderProblem);
    }
    pub fn path(f: *const Folder) []const u8 {
        return f.buf[0..f.len];
    }
    pub fn file(f: *Folder, name: []const u8, bytes: []const u8) Error!void {
        var b: [4096]u8 = undefined;
        var out = try Out.make(try join(&b, f.path(), name));
        defer out.close();
        try out.put(bytes);
        try out.end();
        f.bytes += bytes.len;
    }
    pub fn inner(f: *Folder, name: []const u8) Error!void {
        var b: [4096]u8 = undefined;
        const s = try join(&b, f.path(), name);
        if (!disk.makeFolder(s)) return failed("making", s, error.FolderProblem);
    }
    pub fn finish(f: *Folder) Error!void {
        // An older one of the same name goes only when the new one is whole.
        if (exists(f.real)) try removeFolder(f.real);
        if (on_linux) {
            if (!Lin.rename(f.path(), f.real)) return failed("naming", f.real, error.FileRenameFailed);
            return;
        }
        var a: Wide = .{};
        var b: Wide = .{};
        if (Win.MoveFileExW(a.of(f.path()) orelse return error.PathTooLong, b.of(f.real) orelse return error.PathTooLong, 8) == 0) return failed("naming", f.real, error.FileRenameFailed);
    }
    /// After an error: leaves nothing behind.
    pub fn drop(f: *Folder) void {
        removeFolder(f.path()) catch {};
    }
};

pub const Kind = enum {
    F32,
    BF16,
    F16,
    I8,
    U8,
    I64,
    BOOL,
    pub fn size(k: Kind) usize {
        return switch (k) {
            .F32 => 4,
            .BF16, .F16 => 2,
            .I64 => 8,
            else => 1,
        };
    }
};
/// A tensor to write. `numbers` are turned into `kind` when it is a 16-bit one.
pub const Tensor = struct {
    name: []const u8,
    kind: Kind = .F32,
    shape: [2]usize,
    dims: u8 = 2,
    /// Dimensions after these two.
    more: []const usize = &.{},
    bytes: []const u8 = "",
    numbers: []const f32 = &.{},
    /// Not empty: comes after each `line` numbers, itself so many at a time.
    beside: []const f32 = &.{},
    line: usize = 0,
    /// Not 0: the rows are those of so many matrices, and that is said first.
    stack: usize = 0,
    /// This is taken from the numbers when they are written in 16 bits.
    less: f32 = 0,

    pub fn size(t: *const Tensor) usize {
        return if (t.numbers.len > 0) (t.numbers.len + t.beside.len) * t.kind.size() else t.bytes.len;
    }
};
/// `header` is room for the names.
pub fn writeTensors(f: *Folder, name: []const u8, tensors: []const Tensor, header: []u8) Error!void {
    return writeTensorsOf(f, name, tensors, "", header);
}
/// The same, with the model they are for in the file itself. The other half is
/// in ../sound/lora.sig, which refuses them for another model.
pub fn writeTensorsOf(f: *Folder, name: []const u8, tensors: []const Tensor, made_for: []const u8, header: []u8) Error!void {
    var w: std.Io.Writer = .fixed(header[8..]);
    w.writeAll("{\"__metadata__\":{\"format\":\"pt\"") catch return error.PathTooLong;
    if (made_for.len > 0) w.print(",\"sbai_model\":\"{s}\"", .{made_for}) catch return error.PathTooLong;
    w.writeAll("}") catch return error.PathTooLong;
    var at: usize = 0;
    for (tensors) |*t| {
        w.print(",\"{s}\":{{\"dtype\":\"{s}\",\"shape\":[", .{ t.name, @tagName(t.kind) }) catch return error.PathTooLong;
        if (t.stack > 0) w.print("{d},", .{t.stack}) catch return error.PathTooLong;
        w.print("{d}", .{t.shape[0] / @max(1, t.stack)}) catch return error.PathTooLong;
        if (t.dims == 2) w.print(",{d}", .{t.shape[1]}) catch return error.PathTooLong;
        for (t.more) |n| w.print(",{d}", .{n}) catch return error.PathTooLong;
        w.print("],\"data_offsets\":[{d},{d}]}}", .{ at, at + t.size() }) catch return error.PathTooLong;
        at += t.size();
    }
    w.writeAll("}") catch return error.PathTooLong;
    while (w.end % 8 != 0) w.writeByte(' ') catch return error.PathTooLong;
    std.mem.writeInt(u64, header[0..8], w.end, .little);
    var b: [4096]u8 = undefined;
    var out = try Out.make(try join(&b, f.path(), name));
    defer out.close();
    try out.put(header[0 .. 8 + w.end]);
    for (tensors) |*t| {
        if (t.numbers.len == 0) {
            try out.put(t.bytes);
        } else if (t.beside.len > 0) {
            var room: [16 << 10]f32 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (i < t.numbers.len) : (i += t.line) for ([_][]const f32{ t.numbers, t.beside }) |x| for (x[i..][0..t.line]) |v| {
                room[n] = v;
                n += 1;
                if (n < room.len) continue;
                try out.put(std.mem.sliceAsBytes(&room));
                n = 0;
            };
            try out.put(std.mem.sliceAsBytes(room[0..n]));
        } else if (t.kind == .F32) {
            try out.put(std.mem.sliceAsBytes(t.numbers));
        } else {
            var part: [16 << 10]u16 = undefined;
            var i: usize = 0;
            while (i < t.numbers.len) : (i += part.len) {
                const n = @min(part.len, t.numbers.len - i);
                for (part[0..n], t.numbers[i..][0..n]) |*o, x| o.* = if (t.kind == .F16) @bitCast(@as(f16, @floatCast(x - t.less))) else brain(x - t.less);
                try out.put(std.mem.sliceAsBytes(part[0..n]));
            }
        }
    }
    try out.end();
    f.bytes += 8 + w.end + at;
}
/// To the nearest, ties to even.
pub fn brain(x: f32) u16 {
    const b: u32 = @bitCast(x);
    if (x != x) return 0x7fc0;
    return @intCast((@as(u64, b) + 0x7fff + ((b >> 16) & 1)) >> 16);
}

test "a folder appears when it is whole" {
    var b: [300]u8 = undefined;
    const dir = "train-files-test";
    if (exists(dir)) try removeFolder(dir);
    var f: Folder = .{};
    try f.begin(dir, 0);
    try f.file("a.txt", "hello");
    try f.inner(pooling);
    try f.file(pooling ++ "/config.json", "{}");
    try std.testing.expect(!exists(dir));
    var header: [1000]u8 = undefined;
    try writeTensors(&f, "x.safetensors", &.{ .{ .name = "w", .shape = .{ 1, 3 }, .kind = .BF16, .numbers = &.{ 1, -2, 0.1 } }, .{ .name = "g", .shape = .{ 2, 0 }, .dims = 1, .kind = .U8, .bytes = "ab" } }, &header);
    try f.finish();
    var m = try Map.open(try join(&b, dir, "x.safetensors"));
    try std.testing.expect(std.mem.endsWith(u8, m.bytes, "\x80\x3f\x00\xc0\xcd\x3dab"));
    m.close();
    try std.testing.expectError(error.FileMissing, Map.open(dir ++ "/none"));
    try std.testing.expectEqualStrings("opening " ++ dir ++ "/none: " ++ (if (windows) "Windows " else "") ++ "error 2 (it is not there)", trouble);
    try removeFolder(dir);
    try std.testing.expect(!exists(dir));
}
