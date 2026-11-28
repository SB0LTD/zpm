//! pgcrypto (B11 wave 7, functions lane; extension 1.4 subset, Layer 0):
//! digest, hmac, gen_random_bytes (random bytes come from the caller),
//! crypt and gen_salt for the Blowfish ($2a$, $2x$) and MD5 ($1$)
//! algorithms, as contrib/pgcrypto does them (crypt-blowfish.c,
//! crypt-md5.c, px-crypt.c). DES and extended-DES crypt salts, the PGP
//! functions, armor / dearmor and the raw encrypt / decrypt functions are
//! not provided: calling them raises 0A000 (functions_builtin.sig).
const std = @import("std");
const types = @import("types.sig");
const Error = types.Error;

pub const Algorithm = enum { md5, sha1, sha224, sha256, sha384, sha512 };

/// pgcrypto's digest names (case-insensitive).
pub fn algorithmOf(name: []const u8) ?Algorithm {
    const names = [_][]const u8{ "md5", "sha1", "sha224", "sha256", "sha384", "sha512" };
    for (names, 0..) |known, index| if (types.keyword(name, known)) return @enumFromInt(index);
    return null;
}

pub fn digestLength(algorithm: Algorithm) usize {
    return switch (algorithm) {
        .md5 => 16,
        .sha1 => 20,
        .sha224 => 28,
        .sha256 => 32,
        .sha384 => 48,
        .sha512 => 64,
    };
}

/// digest(data, type) into `out` (its length).
pub fn digest(algorithm: Algorithm, data: []const u8, out: *[64]u8) usize {
    const hash = std.crypto.hash;
    switch (algorithm) {
        .md5 => hash.Md5.hash(data, out[0..16], .{}),
        .sha1 => hash.Sha1.hash(data, out[0..20], .{}),
        .sha224 => hash.sha2.Sha224.hash(data, out[0..28], .{}),
        .sha256 => hash.sha2.Sha256.hash(data, out[0..32], .{}),
        .sha384 => hash.sha2.Sha384.hash(data, out[0..48], .{}),
        .sha512 => hash.sha2.Sha512.hash(data, out[0..64], .{}),
    }
    return digestLength(algorithm);
}

/// hmac(data, key, type) into `out` (its length).
pub fn hmac(algorithm: Algorithm, data: []const u8, key: []const u8, out: *[64]u8) usize {
    const auth = std.crypto.auth.hmac;
    switch (algorithm) {
        .md5 => auth.HmacMd5.create(out[0..16], data, key),
        .sha1 => auth.HmacSha1.create(out[0..20], data, key),
        .sha224 => auth.sha2.HmacSha224.create(out[0..28], data, key),
        .sha256 => auth.sha2.HmacSha256.create(out[0..32], data, key),
        .sha384 => auth.sha2.HmacSha384.create(out[0..48], data, key),
        .sha512 => auth.sha2.HmacSha512.create(out[0..64], data, key),
    }
    return digestLength(algorithm);
}

// ---- crypt ----------------------------------------------------------------

pub const CryptFailure = enum { none, invalid_salt, unsupported_salt };

/// The longest crypt() result (a Blowfish hash: 60 bytes).
pub const crypt_bytes: usize = 64;

/// crypt(password, salt): the salt's algorithm (px_crypt's table: $2a$ /
/// $2x$ Blowfish, $1$ MD5, `_` extended DES, anything else DES).
pub fn crypt(password: []const u8, salt: []const u8, out: *[crypt_bytes]u8, failure: *CryptFailure) Error![]const u8 {
    if (salt.len >= 4 and salt[0] == '$' and salt[1] == '2' and (salt[2] == 'a' or salt[2] == 'x') and salt[3] == '$')
        return blowfishCrypt(password, salt, out, failure);
    if (salt.len >= 3 and std.mem.eql(u8, salt[0..3], "$1$")) return md5Crypt(password, salt, out);
    failure.* = .unsupported_salt;
    return error.UnsupportedStatement;
}

const bf_itoa64 = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

fn bfAtoi(c: u8) ?u8 {
    return @intCast(std.mem.indexOfScalar(u8, bf_itoa64, c) orelse return null);
}

/// BF_decode: `size` bytes from bcrypt's base64.
fn bfDecode(dst: []u8, src: []const u8) bool {
    var at: usize = 0;
    var out: usize = 0;
    while (out < dst.len) {
        if (at + 1 >= src.len) return false;
        const c1 = bfAtoi(src[at]) orelse return false;
        const c2 = bfAtoi(src[at + 1]) orelse return false;
        at += 2;
        dst[out] = (c1 << 2) | ((c2 & 0x30) >> 4);
        out += 1;
        if (out >= dst.len) break;
        if (at >= src.len) return false;
        const c3 = bfAtoi(src[at]) orelse return false;
        at += 1;
        dst[out] = ((c2 & 0x0f) << 4) | ((c3 & 0x3c) >> 2);
        out += 1;
        if (out >= dst.len) break;
        if (at >= src.len) return false;
        const c4 = bfAtoi(src[at]) orelse return false;
        at += 1;
        dst[out] = ((c3 & 0x03) << 6) | c4;
        out += 1;
    }
    return true;
}

/// BF_encode.
fn bfEncode(dst: []u8, src: []const u8) usize {
    var at: usize = 0;
    var out: usize = 0;
    while (at < src.len) {
        var c1: u8 = src[at];
        at += 1;
        dst[out] = bf_itoa64[c1 >> 2];
        out += 1;
        c1 = (c1 & 0x03) << 4;
        if (at >= src.len) {
            dst[out] = bf_itoa64[c1];
            out += 1;
            break;
        }
        var c2: u8 = src[at];
        at += 1;
        c1 |= c2 >> 4;
        dst[out] = bf_itoa64[c1];
        out += 1;
        c1 = (c2 & 0x0f) << 2;
        if (at >= src.len) {
            dst[out] = bf_itoa64[c1];
            out += 1;
            break;
        }
        c2 = src[at];
        at += 1;
        c1 |= c2 >> 6;
        dst[out] = bf_itoa64[c1];
        dst[out + 1] = bf_itoa64[c2 & 0x3f];
        out += 2;
    }
    return out;
}

const Blowfish = struct {
    s: [4][256]u32,
    p: [18]u32,

    fn init() Blowfish {
        const initial: std.crypto.pwhash.bcrypt.State = .{};
        return .{ .s = initial.sboxes, .p = initial.subkeys };
    }

    fn f(self: *const Blowfish, x: u32) u32 {
        var r = self.s[0][@as(u8, @truncate(x >> 24))];
        r +%= self.s[1][@as(u8, @truncate(x >> 16))];
        r ^= self.s[2][@as(u8, @truncate(x >> 8))];
        r +%= self.s[3][@as(u8, @truncate(x))];
        return r;
    }

    fn encipher(self: *const Blowfish, l_in: u32, r_in: u32) [2]u32 {
        var l = l_in ^ self.p[0];
        var r = r_in;
        var i: usize = 1;
        while (i < 16) : (i += 2) {
            r ^= self.f(l) ^ self.p[i];
            l ^= self.f(r) ^ self.p[i + 1];
        }
        return .{ r ^ self.p[17], l };
    }

    /// Re-encrypts P and S, the chaining value XORed with `salt` (or 0).
    fn body(self: *Blowfish, salt: ?*const [4]u32) void {
        var l: u32 = 0;
        var r: u32 = 0;
        var k: usize = 0;
        var i: usize = 0;
        while (i < 18) : (i += 2) {
            if (salt) |words| {
                l ^= words[k & 3];
                r ^= words[(k + 1) & 3];
                k += 2;
            }
            const out = self.encipher(l, r);
            l = out[0];
            r = out[1];
            self.p[i] = l;
            self.p[i + 1] = r;
        }
        for (&self.s) |*box| {
            var j: usize = 0;
            while (j < 256) : (j += 2) {
                if (salt) |words| {
                    l ^= words[k & 3];
                    r ^= words[(k + 1) & 3];
                    k += 2;
                }
                const out = self.encipher(l, r);
                l = out[0];
                r = out[1];
                box[j] = l;
                box[j + 1] = r;
            }
        }
    }
};

/// _crypt_blowfish_rn ($2a$ and the sign-extension-bug $2x$).
fn blowfishCrypt(password: []const u8, setting: []const u8, out: *[crypt_bytes]u8, failure: *CryptFailure) Error![]const u8 {
    failure.* = .invalid_salt;
    if (setting.len < 7 + 22 or setting[4] < '0' or setting[4] > '3' or setting[5] < '0' or setting[5] > '9' or
        (setting[4] == '3' and setting[5] > '1') or setting[6] != '$') return error.InvalidParameterValue;
    const log_rounds: u6 = @intCast((setting[4] - '0') * 10 + (setting[5] - '0'));
    if (log_rounds < 4) return error.InvalidParameterValue;
    var salt_bytes: [16]u8 = undefined;
    if (!bfDecode(&salt_bytes, setting[7..][0..22])) return error.InvalidParameterValue;
    failure.* = .none;
    var salt: [4]u32 = undefined;
    for (0..4) |index| salt[index] = std.mem.readInt(u32, salt_bytes[index * 4 ..][0..4], .big);
    const bug = setting[2] == 'x';
    // BF_set_key: 18 words from the key cycled through its NUL.
    var expanded: [18]u32 = undefined;
    var at: usize = 0;
    for (&expanded) |*word| {
        var value: u32 = 0;
        for (0..4) |_| {
            const byte: u8 = if (at < password.len) password[at] else 0;
            value <<= 8;
            value |= if (bug) @bitCast(@as(i32, @as(i8, @bitCast(byte)))) else byte;
            if (at >= password.len) at = 0 else at += 1;
        }
        word.* = value;
    }
    var state = Blowfish.init();
    for (&state.p, expanded) |*p, key| p.* ^= key;
    state.body(&salt);
    var count: u64 = @as(u64, 1) << log_rounds;
    while (count != 0) : (count -= 1) {
        for (&state.p, expanded) |*p, key| p.* ^= key;
        state.body(null);
        for (0..16) |index| state.p[index] ^= salt[index & 3];
        state.p[16] ^= salt[0];
        state.p[17] ^= salt[1];
        state.body(null);
    }
    var data = [6]u32{ 0x4f727068, 0x65616e42, 0x65686f6c, 0x64657253, 0x63727944, 0x6f756274 };
    var block: usize = 0;
    while (block < 6) : (block += 2) {
        var l = data[block];
        var r = data[block + 1];
        for (0..64) |_| {
            const next = state.encipher(l, r);
            l = next[0];
            r = next[1];
        }
        data[block] = l;
        data[block + 1] = r;
    }
    var raw: [24]u8 = undefined;
    for (data, 0..) |word, index| std.mem.writeInt(u32, raw[index * 4 ..][0..4], word, .big);
    @memcpy(out[0 .. 7 + 21], setting[0 .. 7 + 21]);
    out[7 + 21] = bf_itoa64[(bfAtoi(setting[7 + 21]) orelse 0) & 0x30];
    const used = bfEncode(out[7 + 22 ..], raw[0..23]);
    return out[0 .. 7 + 22 + used];
}

const md5_itoa64 = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

fn md5To64(out: []u8, value_in: u32, count: usize) void {
    var value = value_in;
    for (out[0..count]) |*c| {
        c.* = md5_itoa64[value & 0x3f];
        value >>= 6;
    }
}

/// px_crypt_md5 (FreeBSD's md5crypt).
fn md5Crypt(password: []const u8, setting: []const u8, out: *[crypt_bytes]u8) Error![]const u8 {
    const Md5 = std.crypto.hash.Md5;
    var salt = setting[3..];
    if (std.mem.indexOfScalar(u8, salt, '$')) |end| salt = salt[0..end];
    if (salt.len > 8) salt = salt[0..8];
    var ctx = Md5.init(.{});
    ctx.update(password);
    ctx.update("$1$");
    ctx.update(salt);
    var alt = Md5.init(.{});
    alt.update(password);
    alt.update(salt);
    alt.update(password);
    var final: [16]u8 = undefined;
    alt.final(&final);
    var remaining = password.len;
    while (remaining > 0) {
        const take = @min(remaining, 16);
        ctx.update(final[0..take]);
        remaining -= take;
    }
    @memset(&final, 0);
    var bits = password.len;
    while (bits != 0) : (bits >>= 1) {
        if (bits & 1 != 0) ctx.update(final[0..1]) else ctx.update(password[0..@min(1, password.len)]);
    }
    ctx.final(&final);
    for (0..1000) |round| {
        var step = Md5.init(.{});
        if (round & 1 != 0) step.update(password) else step.update(&final);
        if (round % 3 != 0) step.update(salt);
        if (round % 7 != 0) step.update(password);
        if (round & 1 != 0) step.update(&final) else step.update(password);
        step.final(&final);
    }
    var at: usize = 0;
    @memcpy(out[0..3], "$1$");
    at = 3;
    @memcpy(out[at..][0..salt.len], salt);
    at += salt.len;
    out[at] = '$';
    at += 1;
    const groups = [_][3]u8{ .{ 0, 6, 12 }, .{ 1, 7, 13 }, .{ 2, 8, 14 }, .{ 3, 9, 15 }, .{ 4, 10, 5 } };
    for (groups) |g| {
        md5To64(out[at..][0..4], (@as(u32, final[g[0]]) << 16) | (@as(u32, final[g[1]]) << 8) | final[g[2]], 4);
        at += 4;
    }
    md5To64(out[at..][0..2], final[11], 2);
    at += 2;
    return out[0..at];
}

// ---- gen_salt -------------------------------------------------------------

pub const SaltFailure = enum { none, unknown, rounds, unsupported };

/// gen_salt(type [, rounds]) from `random` (16 bytes): bf (rounds 4-31,
/// default 6) and md5 (1000 rounds only); des / xdes are 0A000 here.
pub fn genSalt(kind: []const u8, rounds: ?i64, random: *const [16]u8, out: *[32]u8, failure: *SaltFailure) Error![]const u8 {
    if (types.keyword(kind, "bf")) {
        const log: i64 = rounds orelse 6;
        if (log < 4 or log > 31) {
            failure.* = .rounds;
            return error.InvalidParameterValue;
        }
        @memcpy(out[0..4], "$2a$");
        out[4] = '0' + @as(u8, @intCast(@divTrunc(log, 10)));
        out[5] = '0' + @as(u8, @intCast(@mod(log, 10)));
        out[6] = '$';
        const used = bfEncode(out[7..], random[0..16]);
        return out[0 .. 7 + used];
    }
    if (types.keyword(kind, "md5")) {
        if (rounds) |value| if (value != 1000) {
            failure.* = .rounds;
            return error.InvalidParameterValue;
        };
        @memcpy(out[0..3], "$1$");
        // _crypt_gensalt_md5_rn: 6 random bytes as 8 characters.
        md5To64(out[3..7], @as(u32, random[0]) | (@as(u32, random[1]) << 8) | (@as(u32, random[2]) << 16), 4);
        md5To64(out[7..11], @as(u32, random[3]) | (@as(u32, random[4]) << 8) | (@as(u32, random[5]) << 16), 4);
        return out[0..11];
    }
    if (types.keyword(kind, "des") or types.keyword(kind, "xdes")) {
        failure.* = .unsupported;
        return error.UnsupportedStatement;
    }
    failure.* = .unknown;
    return error.InvalidParameterValue;
}
