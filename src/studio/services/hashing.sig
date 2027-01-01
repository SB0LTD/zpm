//! SHA-256 and SHA-1 through the system (Windows CNG, macOS CommonCrypto), which uses the processor's SHA
//! instructions when it has them: a 50 GB model is checked in about half a
//! minute, where portable code needs several.
const std = @import("std");
const w32 = @import("win32");
const mac = @import("builtin").os.tag == .macos;

pub const Algorithm = enum { sha256, sha1 };

/// Streaming hash. Call `deinit` when abandoned before `final`.
pub const Hasher = if (mac) MacHasher else struct {
    handle: w32.BCRYPT_HASH_HANDLE = null,
    algorithm: Algorithm = .sha256,

    pub fn init(algorithm: Algorithm) error{HashFailed}!Hasher {
        var self: Hasher = .{ .algorithm = algorithm };
        // CNG pseudo handles (Windows 10 and later): BCRYPT_SHA256_ALG_HANDLE, BCRYPT_SHA1_ALG_HANDLE.
        const provider: w32.BCRYPT_ALG_HANDLE = @ptrFromInt(@as(usize, if (algorithm == .sha256) 0x41 else 0x31));
        if (w32.BCryptCreateHash(provider, &self.handle, null, 0, null, 0, 0) != 0) return error.HashFailed;
        return self;
    }

    pub fn update(self: *Hasher, bytes: []const u8) error{HashFailed}!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, 1 << 30);
            if (w32.BCryptHashData(self.handle, rest.ptr, @intCast(n), 0) != 0) return error.HashFailed;
            rest = rest[n..];
        }
    }

    /// The digest: 32 bytes for SHA-256, 20 for SHA-1. Releases the hash.
    pub fn final(self: *Hasher, out: *[32]u8) error{HashFailed}![]const u8 {
        const len: usize = if (self.algorithm == .sha256) 32 else 20;
        defer self.deinit();
        if (w32.BCryptFinishHash(self.handle, out, @intCast(len), 0) != 0) return error.HashFailed;
        return out[0..len];
    }

    pub fn deinit(self: *Hasher) void {
        if (self.handle != null) _ = w32.BCryptDestroyHash(self.handle);
        self.handle = null;
    }
};

/// CommonCrypto, a part of libSystem. Its state is ours: nothing to release.
/// <CommonCrypto/CommonDigest.h>: CC_SHA256_CTX is 26 words, CC_SHA1_CTX 24.
const MacHasher = struct {
    state: [26]u32 align(8) = undefined,
    algorithm: Algorithm = .sha256,

    const C = struct {
        extern "c" fn CC_SHA256_Init(*anyopaque) c_int;
        extern "c" fn CC_SHA256_Update(*anyopaque, [*]const u8, u32) c_int;
        extern "c" fn CC_SHA256_Final([*]u8, *anyopaque) c_int;
        extern "c" fn CC_SHA1_Init(*anyopaque) c_int;
        extern "c" fn CC_SHA1_Update(*anyopaque, [*]const u8, u32) c_int;
        extern "c" fn CC_SHA1_Final([*]u8, *anyopaque) c_int;
    };

    pub fn init(algorithm: Algorithm) error{HashFailed}!MacHasher {
        var self: MacHasher = .{ .algorithm = algorithm };
        const ok = switch (algorithm) {
            .sha256 => C.CC_SHA256_Init(&self.state),
            .sha1 => C.CC_SHA1_Init(&self.state),
        };
        return if (ok == 1) self else error.HashFailed;
    }
    pub fn update(self: *MacHasher, bytes: []const u8) error{HashFailed}!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, 1 << 30);
            const ok = switch (self.algorithm) {
                .sha256 => C.CC_SHA256_Update(&self.state, rest.ptr, @intCast(n)),
                .sha1 => C.CC_SHA1_Update(&self.state, rest.ptr, @intCast(n)),
            };
            if (ok != 1) return error.HashFailed;
            rest = rest[n..];
        }
    }
    pub fn final(self: *MacHasher, out: *[32]u8) error{HashFailed}![]const u8 {
        const ok = switch (self.algorithm) {
            .sha256 => C.CC_SHA256_Final(out, &self.state),
            .sha1 => C.CC_SHA1_Final(out, &self.state),
        };
        if (ok != 1) return error.HashFailed;
        return out[0..if (self.algorithm == .sha256) 32 else 20];
    }
    pub fn deinit(_: *MacHasher) void {}
};

/// Parse `out.len * 2` hexadecimal digits.
pub fn parseHex(text: []const u8, out: []u8) bool {
    if (text.len != out.len * 2) return false;
    for (out, 0..) |*b, i| b.* = std.fmt.parseInt(u8, text[i * 2 ..][0..2], 16) catch return false;
    for (text) |c| if (c == '_' or c == '+' or c == '-') return false;
    return true;
}

pub fn hex(bytes: []const u8, out: []u8) []const u8 {
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 15];
    }
    return out[0 .. bytes.len * 2];
}

/// Equality whose time does not depend on where the inputs differ.
pub fn equalConstantTime(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| {
        diff |= x ^ y;
        std.mem.doNotOptimizeAway(diff);
    }
    return diff == 0;
}

const testing = std.testing;

test "hashing: known digests" {
    var out: [32]u8 = undefined;
    var text: [64]u8 = undefined;
    var h = try Hasher.init(.sha256);
    try h.update("a");
    try h.update("bc");
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hex(try h.final(&out), &text));
    h = try Hasher.init(.sha1);
    try h.update("abc");
    try testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", hex(try h.final(&out), &text));
}

test "hashing: hex and comparison" {
    var out: [2]u8 = undefined;
    try testing.expect(parseHex("0aFf", &out));
    try testing.expectEqualSlices(u8, &.{ 10, 255 }, &out);
    try testing.expect(!parseHex("0a+f", &out));
    try testing.expect(!parseHex("0aff0", &out));
    try testing.expect(equalConstantTime("abc", "abc"));
    try testing.expect(!equalConstantTime("abc", "abd"));
    try testing.expect(!equalConstantTime("abc", "ab"));
}
