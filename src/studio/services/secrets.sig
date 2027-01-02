//! Access tokens at rest, sealed with Windows DPAPI for this Windows account:
//! a copied file is useless to another account or another machine. (Programs
//! running as the same user can still unseal it; Windows offers no more
//! without a prompt.)
//!
//! On macOS the files are sealed with a key from the user's login keychain:
//! secrets_mac.sig.
//!
//! Nothing here prints, and no error carries a value. `Secret` renders as
//! "[secret]" when formatted with {f}, and wipes itself.
const std = @import("std");
const sys = @import("sys.sig");
const builtin = @import("builtin");
const on_mac = @import("secrets_mac.sig");
const mac = builtin.os.tag == .macos;

/// What the key is called in the keychain of macOS, and what its user sees
/// when it asks. Set it before the first secret and never change it: another
/// name is another key. Windows has no use for it.
pub var service: []const u8 = if (builtin.is_test) "studio secrets test" else "studio secrets";

pub const Error = error{
    /// Empty, too long, or holding characters no token has.
    InvalidSecret,
    InvalidName,
    /// The sealed file is damaged or belongs to another account, or
    /// the keychain refused the key.
    Unreadable,
    SealFailed,
    DiskFailed,
};

pub const max_len: usize = 4096;
const magic = "SBSEC1\r\n";
const file_max = 16 * 1024;
/// Mixed into the seal so another program's DPAPI blobs do not open here.
const purpose = "sb0 studio secret v1";

const Blob = extern struct { len: u32 = 0, data: ?[*]u8 = null };
const Win = struct {
    extern "crypt32" fn CryptProtectData(*const Blob, ?[*:0]const u16, ?*const Blob, ?*anyopaque, ?*anyopaque, u32, *Blob) callconv(.winapi) c_int;
    extern "crypt32" fn CryptUnprotectData(*const Blob, ?*?[*:0]u16, ?*const Blob, ?*anyopaque, ?*anyopaque, u32, *Blob) callconv(.winapi) c_int;
    extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
};
const ui_forbidden: u32 = 1;

pub const Secret = struct {
    buf: [max_len]u8 = undefined,
    len: usize = 0,

    /// The value itself; do not store, log or show it.
    pub fn reveal(self: *const Secret) []const u8 {
        return self.buf[0..self.len];
    }
    pub fn wipe(self: *Secret) void {
        std.crypto.secureZero(u8, &self.buf);
        self.len = 0;
    }
    pub fn format(_: Secret, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("[secret]");
    }
};

/// What a user pasted, without surrounding spaces and quotes. Null when it
/// cannot be a token.
pub fn clean(input: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, input, " \t\r\n\"'`");
    if (s.len == 0 or s.len > max_len) return null;
    for (s) |c| if (c <= ' ' or c >= 0x7f) return null;
    return s;
}

/// "hf_...wxyz" for display: at most the prefix and the last four, and only
/// when that leaves most of the value hidden.
pub fn masked(value: []const u8, out: *[24]u8) []const u8 {
    if (value.len < 16) return "set";
    const under = std.mem.findScalar(u8, value[0..5], '_');
    const head = if (under) |i| value[0 .. i + 1] else "";
    return std.fmt.bufPrint(out, "{s}...{s}", .{ head, value[value.len - 4 ..] }) catch unreachable;
}

/// Any bytes as one sealed file of their own, for lists too long for a vault
/// (at most 64 MB). `path` is replaced in one step.
pub fn sealFile(path: []const u8, bytes: []const u8) Error!void {
    if (bytes.len > 64 << 20) return error.InvalidSecret;
    if (mac) {
        const pages = on_mac.room(bytes.len + on_mac.extra) orelse return error.SealFailed;
        defer on_mac.leave(pages);
        const sealed = on_mac.seal(bytes, purpose, pages) orelse return error.SealFailed;
        return sys.writeFileAtomic(path, sealed) catch error.DiskFailed;
    }
    var salt: Blob = .{ .len = purpose.len, .data = @constCast(purpose.ptr) };
    var in: Blob = .{ .len = @intCast(bytes.len), .data = @constCast(bytes.ptr) };
    var out: Blob = .{};
    if (Win.CryptProtectData(&in, null, &salt, null, null, ui_forbidden, &out) == 0) return error.SealFailed;
    defer _ = Win.LocalFree(out.data);
    sys.writeFileAtomic(path, out.data.?[0..out.len]) catch return error.DiskFailed;
}
/// What `sealFile` wrote, in `out`; `out` is also the room for the sealed
/// bytes. Null: there is no such file.
pub fn openFile(path: []const u8, out: []u8) Error!?[]const u8 {
    const raw = sys.readFile(path, out) catch |err| return switch (err) {
        error.NotFound => null,
        else => error.DiskFailed,
    };
    if (mac) {
        const opened = on_mac.open(raw, purpose) orelse return error.Unreadable;
        std.mem.copyForwards(u8, out[0..opened.len], opened);
        return out[0..opened.len];
    }
    var salt: Blob = .{ .len = purpose.len, .data = @constCast(purpose.ptr) };
    var in: Blob = .{ .len = @intCast(raw.len), .data = raw.ptr };
    var plain: Blob = .{};
    if (Win.CryptUnprotectData(&in, null, &salt, null, null, ui_forbidden, &plain) == 0) return error.Unreadable;
    const bytes = plain.data.?[0..plain.len];
    defer {
        std.crypto.secureZero(u8, bytes);
        _ = Win.LocalFree(plain.data);
    }
    if (bytes.len > out.len) return error.Unreadable;
    @memcpy(out[0..bytes.len], bytes);
    return out[0..bytes.len];
}

/// Sealed files in one folder, one per name.
pub const Vault = struct {
    dir_buf: [sys.path_max]u8 = undefined,
    dir_len: usize = 0,

    pub fn open(self: *Vault, dir: []const u8) Error!void {
        if (dir.len == 0 or dir.len + 80 > sys.path_max) return error.DiskFailed;
        @memcpy(self.dir_buf[0..dir.len], dir);
        self.dir_len = dir.len;
        sys.makeDirs(dir) catch return error.DiskFailed;
    }

    fn pathOf(self: *const Vault, name: []const u8, out: []u8) Error![]const u8 {
        if (name.len == 0 or name.len > 64) return error.InvalidName;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidName;
        var file: [72]u8 = undefined;
        // The prefix keeps device names such as "con" out.
        const f = std.fmt.bufPrint(&file, "s-{s}.bin", .{name}) catch unreachable;
        return sys.join(out, self.dir_buf[0..self.dir_len], f) catch error.DiskFailed;
    }

    pub fn has(self: *const Vault, name: []const u8) bool {
        var buf: [sys.path_max]u8 = undefined;
        return sys.exists(self.pathOf(name, &buf) catch return false);
    }

    /// Seal and store; replaces an earlier value in one step.
    pub fn set(self: *const Vault, name: []const u8, input: []const u8) Error!void {
        const value = clean(input) orelse return error.InvalidSecret;
        var buf: [sys.path_max]u8 = undefined;
        const path = try self.pathOf(name, &buf);
        if (mac) {
            var whole: [magic.len + max_len + on_mac.extra]u8 = undefined;
            whole[0..magic.len].* = magic.*;
            const sealed = on_mac.seal(value, purpose, whole[magic.len..]) orelse return error.SealFailed;
            return sys.writeFileAtomic(path, whole[0 .. magic.len + sealed.len]) catch error.DiskFailed;
        }
        var salt: Blob = .{ .len = purpose.len, .data = @constCast(purpose.ptr) };
        var in: Blob = .{ .len = @intCast(value.len), .data = @constCast(value.ptr) };
        var out: Blob = .{};
        if (Win.CryptProtectData(&in, null, &salt, null, null, ui_forbidden, &out) == 0) return error.SealFailed;
        defer _ = Win.LocalFree(out.data);
        var file: [file_max]u8 = undefined;
        if (magic.len + out.len > file.len) return error.SealFailed;
        @memcpy(file[0..magic.len], magic);
        @memcpy(file[magic.len..][0..out.len], out.data.?[0..out.len]);
        sys.writeFileAtomic(path, file[0 .. magic.len + out.len]) catch return error.DiskFailed;
    }

    /// False when nothing is stored under this name.
    pub fn get(self: *const Vault, name: []const u8, out: *Secret) Error!bool {
        out.len = 0;
        var buf: [sys.path_max]u8 = undefined;
        const path = try self.pathOf(name, &buf);
        var file: [file_max]u8 = undefined;
        const raw = sys.readFile(path, &file) catch |err| return switch (err) {
            error.NotFound => false,
            error.FileReadFailed => error.Unreadable,
            else => error.DiskFailed,
        };
        if (!std.mem.startsWith(u8, raw, magic)) return error.Unreadable;
        const sealed = raw[magic.len..];
        if (mac) {
            const opened = on_mac.open(sealed, purpose) orelse return error.Unreadable;
            defer std.crypto.secureZero(u8, opened);
            if (opened.len == 0 or opened.len > max_len) return error.Unreadable;
            @memcpy(out.buf[0..opened.len], opened);
            out.len = opened.len;
            return true;
        }
        var salt: Blob = .{ .len = purpose.len, .data = @constCast(purpose.ptr) };
        var in: Blob = .{ .len = @intCast(sealed.len), .data = sealed.ptr };
        var plain: Blob = .{};
        if (Win.CryptUnprotectData(&in, null, &salt, null, null, ui_forbidden, &plain) == 0) return error.Unreadable;
        const bytes = plain.data.?[0..plain.len];
        defer {
            std.crypto.secureZero(u8, bytes);
            _ = Win.LocalFree(plain.data);
        }
        if (bytes.len == 0 or bytes.len > max_len) return error.Unreadable;
        @memcpy(out.buf[0..bytes.len], bytes);
        out.len = bytes.len;
        return true;
    }

    pub fn remove(self: *const Vault, name: []const u8) Error!void {
        var buf: [sys.path_max]u8 = undefined;
        sys.removeFile(try self.pathOf(name, &buf)) catch return error.DiskFailed;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
const support = @import("test_support.sig");

test {
    if (mac) _ = on_mac;
}

test "secrets: seal, reopen, damage, remove" {
    defer if (mac) on_mac.forget();
    var temp: support.Temp = .{};
    try temp.init();
    defer temp.deinit();
    var vault: Vault = .{};
    try vault.open(temp.path());
    var s: Secret = .{};
    defer s.wipe();
    try testing.expect(!try vault.get("hub", &s));
    try vault.set("hub", " \"hf_exampleexample1234\"\n");
    try testing.expect(vault.has("hub") and try vault.get("hub", &s));
    try testing.expectEqualStrings("hf_exampleexample1234", s.reveal());
    var shown: [32]u8 = undefined;
    try testing.expectEqualStrings("[secret]", try std.fmt.bufPrint(&shown, "{f}", .{s}));
    // The file holds no trace of it, and no damaged copy opens.
    var pb: [sys.path_max]u8 = undefined;
    const path = temp.sub(&pb, "s-hub.bin");
    var file: [file_max]u8 = undefined;
    const raw = try sys.readFile(path, &file);
    try testing.expect(std.mem.find(u8, raw, "example") == null);
    var copy: [file_max]u8 = undefined;
    for (0..raw.len) |i| {
        @memcpy(copy[0..raw.len], raw);
        copy[i] ^= 0x40;
        try support.overwrite(path, copy[0..raw.len]);
        // A changed description byte may go unnoticed by DPAPI; a wrong
        // value must never come out.
        if (vault.get("hub", &s)) |found| {
            try testing.expect(found);
            try testing.expectEqualStrings("hf_exampleexample1234", s.reveal());
        } else |err| try testing.expectEqual(error.Unreadable, err);
    }
    for ([_]usize{ 0, 5, 8, 40, raw.len - 1 }) |n| {
        try support.overwrite(path, raw[0..n]);
        try testing.expectError(error.Unreadable, vault.get("hub", &s));
    }
    try vault.remove("hub");
    try testing.expect(!vault.has("hub"));
    try testing.expectError(error.InvalidName, vault.set("../x", "aaaa"));
    try testing.expectError(error.InvalidSecret, vault.set("x", "a b"));
    try testing.expectError(error.InvalidSecret, vault.set("x", " '' "));
}

test "secrets: masks" {
    var out: [24]u8 = undefined;
    try testing.expectEqualStrings("hf_...1234", masked("hf_exampleexample1234", &out));
    try testing.expectEqualStrings("...6789", masked("abcdefghijk0123456789", &out));
    try testing.expectEqualStrings("set", masked("short", &out));
}
