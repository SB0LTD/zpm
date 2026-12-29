//! Which files a tool may touch. The user shares folders; everything else
//! does not exist for the tools.
//!
//! A path from the model is first checked as text (no devices, streams,
//! \\?\ or network names, no way above the shared folder) and then opened
//! relative to a handle of that folder with the kernel told to stop at any
//! link (OBJ_DONT_REPARSE). So a link or junction inside a shared folder is
//! refused at every level, with no gap between a check and the open. What
//! was opened is asked for its real name, and rules look at that.
//!
//! A hard link is another name of the same file and cannot be told apart;
//! only a program with access to both places can make one. Reading follows
//! it; writing replaces the name and leaves the other file as it was.
const std = @import("std");
const services = @import("studio_services");
const sys = services.sys;
const text = services.text;

pub const Error = error{
    /// Not in a folder shared with this chat.
    Outside,
    ReadOnly,
    BadName,
    /// A link, junction or mount point is in the way.
    Link,
    Protected,
    TooWide,
    NotLocal,
    TooMany,
    FolderChanged,
    NotFound,
    NotAFile,
    NotAFolder,
    Exists,
    AccessDenied,
    InUse,
    DiskFull,
    IoFailed,
    PathTooLong,
};

pub fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.Outside => "This place is not in a folder the user shared.",
        error.ReadOnly => "This folder or file may only be read.",
        error.BadName => "This is not a usable file name.",
        error.Link => "There is a link on the way; links are not followed.",
        error.Protected => "This place belongs to the app and is never open to tools.",
        error.TooWide => "Share a folder, not a whole drive.",
        error.NotLocal => "Only folders on this computer's own drives can be shared.",
        error.TooMany => "Too many shared folders.",
        error.FolderChanged => "The shared folder was replaced by another one. Share it again.",
        error.NotFound => "There is no such file or folder.",
        error.NotAFile => "This is a folder, not a file.",
        error.NotAFolder => "This is a file, not a folder.",
        error.Exists => "It exists already.",
        error.AccessDenied => "Windows does not allow access to it.",
        error.InUse => "Another program is using the file.",
        error.DiskFull => "The disk is full.",
        error.PathTooLong => "The path is too long.",
        error.Changed => "The file was changed since. Read it again.",
        error.TooBig => "The file is too big.",
        error.NotText => "This is not a UTF-8 text file.",
        error.NotUnique => "The old text occurs more than once. Give more of the text around it, or set all.",
        error.NoMatch => "The old text is not in the file. Read the file again.",
        error.NoChange => "The edit changes nothing.",
        error.BadArguments => "The arguments do not fit.",
        error.BadPattern => "This is not a usable pattern for names.",
        error.OtherChat => "This change was made in another chat. Undo it there.",
        error.OtherFolder => "The folder this change was made in is no longer shared here.",
        error.NoSnapshot => "The text from before this change is not kept any more.",
        else => "The file could not be used.",
    };
}

pub const Handle = *anyopaque;
const invalid: usize = std.math.maxInt(usize);

const UNICODE_STRING = extern struct { len: u16, max: u16, ptr: [*]const u16 };
const OBJECT_ATTRIBUTES = extern struct { size: u32 = @sizeOf(OBJECT_ATTRIBUTES), root: ?Handle, name: *const UNICODE_STRING, attributes: u32, security: ?*anyopaque = null, quality: ?*anyopaque = null };
pub const IO_STATUS = extern struct { status: usize = 0, information: usize = 0 };
extern "ntdll" fn NtCreateFile(*?Handle, u32, *const OBJECT_ATTRIBUTES, *IO_STATUS, ?*i64, u32, u32, u32, u32, ?*anyopaque, u32) callconv(.winapi) u32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) usize;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) c_int;
extern "kernel32" fn GetFinalPathNameByHandleW(Handle, [*]u16, u32, u32) callconv(.winapi) u32;
extern "kernel32" fn GetFileInformationByHandleEx(Handle, u32, *anyopaque, u32) callconv(.winapi) c_int;
extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) u32;

pub const Identity = extern struct { volume: u64 = 0, file: [16]u8 = @splat(0) };
pub const Want = enum { read, write };
pub const Kind = enum { file, folder };

pub fn close(h: Handle) void {
    _ = CloseHandle(h);
}

const Share = struct {
    /// 0: every chat.
    chat: u64,
    write: bool,
    id: Identity,
    path: [sys.path_max]u8,
    len: usize,

    fn text_(self: *const Share) []const u8 {
        return self.path[0..self.len];
    }
};

/// Where a request leads, as text.
pub const Place = struct {
    share: *const Share,
    /// Below the shared folder, "" for the folder itself.
    rest: []const u8,
    /// Full path; the real one after `real`.
    full: []const u8,
};

pub const Shares = struct {
    list: [32]Share = undefined,
    len: usize = 0,
    /// Places of the app itself: settings, chats, keys, undo copies.
    guarded: [8]Share = undefined,
    guarded_len: usize = 0,

    /// The app calls this for its own folders before anything is shared.
    pub fn protect(self: *Shares, path: []const u8) Error!void {
        if (self.guarded_len == self.guarded.len) return error.TooMany;
        try describe(path, &self.guarded[self.guarded_len]);
        self.guarded_len += 1;
    }

    /// The user shared a folder. Only ever from a user action.
    pub fn add(self: *Shares, chat: u64, path: []const u8, write: bool) Error!void {
        if (self.len == self.list.len) return error.TooMany;
        const share = &self.list[self.len];
        try describe(path, share);
        if (share.len <= 3) return error.TooWide;
        for (self.guarded[0..self.guarded_len]) |*g| if (below(share.text_(), g.text_()) != null) return error.Protected;
        share.chat = chat;
        share.write = write;
        self.len += 1;
    }
    pub fn remove(self: *Shares, chat: u64, path: []const u8) void {
        var n: usize = 0;
        for (self.list[0..self.len]) |s| if (s.chat != chat or !text.eqlFold(s.text_(), path)) {
            self.list[n] = s;
            n += 1;
        };
        self.len = n;
    }

    fn describe(path: []const u8, out: *Share) Error!void {
        const h = try openPath(path);
        defer close(h);
        const name = try finalPath(h, &out.path);
        out.len = name.len;
        out.id = try identity(h);
        const drive = [_:0]u16{ out.path[0], ':', '\\' };
        const kind = GetDriveTypeW(&drive);
        if (kind != 3 and kind != 2) return error.NotLocal;
    }

    /// Check a request as text. Relative ones start in the chat's first
    /// shared folder. `out` holds the result.
    pub fn locate(self: *const Shares, chat: u64, request: []const u8, want: Want, out: *[sys.path_max]u8) Error!Place {
        if (request.len == 0 or request.len > 900 or !std.unicode.utf8ValidateSlice(request)) return error.BadName;
        var clean: [sys.path_max]u8 = undefined;
        @memcpy(clean[0..request.len], request);
        std.mem.replaceScalar(u8, clean[0..request.len], '/', '\\');
        const asked = clean[0..request.len];
        var share: ?*const Share = null;
        var rest: []const u8 = asked;
        if (asked[0] == '\\') return error.Outside;
        if (asked.len >= 2 and asked[1] == ':') {
            if (asked.len < 3 or asked[2] != '\\') return error.BadName;
            for (self.list[0..self.len]) |*s| {
                if (s.chat != 0 and s.chat != chat) continue;
                const tail = below(asked, s.text_()) orelse continue;
                // The innermost folder's rule counts; of two the same, reading only.
                if (share) |old| if (s.len < old.len or (s.len == old.len and s.write)) continue;
                share = s;
                rest = tail;
            }
        } else for (self.list[0..self.len]) |*s| if (s.chat == 0 or s.chat == chat) {
            share = s;
            break;
        };
        const s = share orelse return error.Outside;
        // Resolve . and .. here; above the folder there is nothing.
        var n = s.len;
        @memcpy(out[0..n], s.text_());
        var it = std.mem.tokenizeScalar(u8, rest, '\\');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (n == s.len) return error.Outside;
                n = std.mem.findScalarLast(u8, out[0..n], '\\').?;
                continue;
            }
            if (!validName(part)) return error.BadName;
            if (n + 1 + part.len > out.len) return error.PathTooLong;
            out[n] = '\\';
            @memcpy(out[n + 1 ..][0..part.len], part);
            n += 1 + part.len;
        }
        if (want == .write and !s.write) return error.ReadOnly;
        try self.notGuarded(out[0..n]);
        return .{ .share = s, .rest = if (n > s.len) out[s.len + 1 .. n] else "", .full = out[0..n] };
    }

    pub fn notGuarded(self: *const Shares, path: []const u8) Error!void {
        for (self.guarded[0..self.guarded_len]) |*g| if (below(path, g.text_()) != null) return error.Protected;
    }

    pub fn openShare(place: Place) Error!Handle {
        const h = openPath(place.share.text_()) catch return error.FolderChanged;
        errdefer close(h);
        const now = try identity(h);
        if (!std.meta.eql(now, place.share.id)) return error.FolderChanged;
        return h;
    }

    pub fn open(self: *const Shares, place: Place, kind: Kind) Error!Handle {
        const root = try openShare(place);
        if (place.rest.len == 0) {
            if (kind == .folder) return root;
            close(root);
            return error.NotAFile;
        }
        defer close(root);
        const h = try openBelow(root, place.rest, kind, .existing);
        errdefer close(h);
        var buf: [sys.path_max]u8 = undefined;
        const name = try finalPath(h, &buf);
        if (below(name, place.share.text_()) == null) return error.Outside;
        try self.notGuarded(name);
        return h;
    }

    /// The path under its real, long names, for the policy and the user.
    /// Parts that do not exist yet stay as asked.
    pub fn real(self: *const Shares, place: Place, out: *[sys.path_max]u8) Error![]const u8 {
        const root = try openShare(place);
        defer close(root);
        var rest = place.rest;
        while (rest.len > 0) {
            const h = openBelow(root, rest, .folder, .existing) catch |err| again: {
                if (err == error.NotAFolder) break :again try openBelow(root, rest, .file, .existing);
                if (err != error.NotFound) return err;
                rest = rest[0 .. std.mem.findScalarLast(u8, rest, '\\') orelse 0];
                continue;
            };
            defer close(h);
            return self.joined(try finalPath(h, out), place.rest[rest.len..], out);
        }
        return self.joined(try finalPath(root, out), if (place.rest.len == 0) "" else place.rest, out);
    }
    fn joined(self: *const Shares, base: []const u8, tail: []const u8, out: *[sys.path_max]u8) Error![]const u8 {
        const rest = std.mem.trimStart(u8, tail, "\\");
        if (rest.len == 0) {
            try self.notGuarded(base);
            return base;
        }
        const n = base.len + 1 + rest.len;
        if (n > out.len) return error.PathTooLong;
        out[base.len] = '\\';
        @memcpy(out[base.len + 1 .. n], rest);
        try self.notGuarded(out[0..n]);
        return out[0..n];
    }
};

/// The part of `path` below `folder`; null when it is not there.
pub fn below(path: []const u8, folder: []const u8) ?[]const u8 {
    if (path.len < folder.len or !sameName(path[0..folder.len], folder)) return null;
    if (path.len == folder.len) return "";
    if (folder[folder.len - 1] == '\\') return path[folder.len..];
    return if (path[folder.len] == '\\') path[folder.len + 1 ..] else null;
}

/// ASCII case only. Other letters in another case do not match, which can
/// only refuse; the kernel's own rule applies when the file is opened, and
/// rules look at the real name from there.
fn sameName(a: []const u8, b: []const u8) bool {
    return text.eqlFold(a, b);
}

pub fn validName(part: []const u8) bool {
    if (part.len == 0 or part.len > 255) return false;
    for (part) |c| if (c < 0x20 or std.mem.findScalar(u8, "<>:\"|?*/\\", c) != null) return false;
    // Windows drops these at the end, so the name would be another one.
    if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return false;
    var stem = part[0 .. std.mem.findScalar(u8, part, '.') orelse part.len];
    stem = std.mem.trimEnd(u8, stem, " ");
    for ([_][]const u8{ "con", "prn", "aux", "nul", "conin$", "conout$", "clock$" }) |d| if (text.eqlFold(stem, d)) return false;
    if (stem.len >= 4 and (text.eqlFold(stem[0..3], "com") or text.eqlFold(stem[0..3], "lpt"))) {
        const tail = stem[3..];
        if (tail.len == 1 and std.ascii.isDigit(tail[0])) return false;
        for ([_][]const u8{ "\u{b9}", "\u{b2}", "\u{b3}" }) |d| if (std.mem.eql(u8, tail, d)) return false;
    }
    return true;
}

// ── Handles ──

pub const Mode = enum { existing, create_new, folder_or_new };
const read_access = 0x0012_0089;

/// Open `rest` below an open folder; any link on the way refuses.
pub fn openBelow(root: Handle, rest: []const u8, kind: Kind, mode: Mode) Error!Handle {
    var wide: [sys.path_max]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide, rest) catch return error.BadName;
    const name: UNICODE_STRING = .{ .len = @intCast(n * 2), .max = @intCast(n * 2), .ptr = &wide };
    const attributes: OBJECT_ATTRIBUTES = .{ .root = root, .name = &name, .attributes = 0x40 | 0x1000 };
    var h: ?Handle = null;
    var io: IO_STATUS = .{};
    const access: u32 = if (mode == .create_new) read_access | 0x0012_0116 | 0x0001_0000 | 0x0004_0000 else read_access;
    const status = NtCreateFile(&h, access, &attributes, &io, null, 0x80, if (mode == .create_new) 0 else 7, switch (mode) {
        .existing => 1,
        .create_new => 2,
        .folder_or_new => 3,
    }, @as(u32, 0x20) | if (kind == .folder) @as(u32, 1) else 0x40, null, 0);
    try check(status);
    return h.?;
}

/// Open for deleting this name.
pub fn openToDelete(root: Handle, rest: []const u8) Error!Handle {
    var wide: [sys.path_max]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide, rest) catch return error.BadName;
    const name: UNICODE_STRING = .{ .len = @intCast(n * 2), .max = @intCast(n * 2), .ptr = &wide };
    const attributes: OBJECT_ATTRIBUTES = .{ .root = root, .name = &name, .attributes = 0x40 | 0x1000 };
    var h: ?Handle = null;
    var io: IO_STATUS = .{};
    try check(NtCreateFile(&h, read_access | 0x0001_0000, &attributes, &io, null, 0, 1, 1, 0x20 | 0x40, null, 0));
    return h.?;
}

pub fn check(status: u32) Error!void {
    if (status < 0x8000_0000) return;
    return switch (status) {
        0xC000050B, 0xC0000275, 0xC0000279, 0x8000002D => error.Link,
        0xC0000034, 0xC000003A, 0xC000000F => error.NotFound,
        0xC0000033, 0xC0000039, 0xC000003B => error.BadName,
        0xC0000022, 0xC0000056, 0xC0000121 => error.AccessDenied,
        0xC0000043 => error.InUse,
        0xC00000BA => error.NotAFile,
        0xC0000103 => error.NotAFolder,
        0xC0000035 => error.Exists,
        0xC000007F, 0xC0000044 => error.DiskFull,
        0xC0000106 => error.PathTooLong,
        else => error.IoFailed,
    };
}

/// A folder by full path, links included: only for the user's own choice.
fn openPath(path: []const u8) Error!Handle {
    if (path.len < 3 or path[1] != ':') return error.NotLocal;
    var wide: [sys.path_max + 1]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(wide[0..sys.path_max], path) catch return error.BadName;
    wide[n] = 0;
    const h = CreateFileW(@ptrCast(&wide), read_access, 7, null, 3, 0x0200_0000, null);
    if (h == invalid) return if (sys.exists(path)) error.AccessDenied else error.NotFound;
    errdefer close(@ptrFromInt(h));
    if (!try isFolder(@ptrFromInt(h))) return error.NotAFolder;
    return @ptrFromInt(h);
}

pub fn finalPath(h: Handle, out: *[sys.path_max]u8) Error![]const u8 {
    var wide: [sys.path_max]u16 = undefined;
    const n = GetFinalPathNameByHandleW(h, &wide, wide.len, 0);
    if (n == 0) return error.IoFailed;
    if (n >= wide.len) return error.PathTooLong;
    var name: []const u16 = wide[0..n];
    // \\?\C:\...; anything else is not a local drive.
    if (name.len < 7 or name[0] != '\\' or name[2] != '?' or name[5] != ':') return error.NotLocal;
    name = name[4..];
    if (utf8Length(name) > out.len) return error.PathTooLong;
    return out[0 .. std.unicode.utf16LeToUtf8(out, name) catch return error.BadName];
}

fn utf8Length(wide: []const u16) usize {
    var n: usize = 0;
    // Each half of a pair counts 2: together the 4 bytes they become.
    for (wide) |c| n += if (c < 0x80) 1 else if (c < 0x800 or (c >= 0xD800 and c < 0xE000)) 2 else 3;
    return n;
}

pub fn identity(h: Handle) Error!Identity {
    var id: Identity align(8) = .{};
    if (GetFileInformationByHandleEx(h, 18, &id, @sizeOf(Identity)) == 0) return error.IoFailed;
    return id;
}

const Standard = extern struct { allocated: i64 = 0, size: i64 = 0, links: u32 = 0, delete: u8 = 0, folder: u8 = 0 };
fn standard(h: Handle) Error!Standard {
    var info: Standard = .{};
    if (GetFileInformationByHandleEx(h, 1, &info, @sizeOf(Standard)) == 0) return error.IoFailed;
    return info;
}
pub fn isFolder(h: Handle) Error!bool {
    return (try standard(h)).folder != 0;
}
pub fn size(h: Handle) Error!u64 {
    return @intCast((try standard(h)).size);
}
