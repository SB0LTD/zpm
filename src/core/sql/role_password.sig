//! Role passwords as PostgreSQL stores them in pg_authid.rolpassword
//! (crypt.c / scram-common.c): a SCRAM-SHA-256 secret
//! `SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>` (base64,
//! 16-byte salt) or a legacy `md5<32 hex>` hash of password || role name.
//! A string already in either form is stored as written; any other string
//! is a plaintext password and is hashed with password_encryption.
//!
//! SASLprep (RFC 4013) as pg_saslprep: ASCII passes unchanged; other valid
//! UTF-8 has non-ASCII spaces mapped to U+0020, "commonly mapped to nothing"
//! characters dropped and NFKC applied; a prohibited character (RFC 3454
//! C.1.2-C.9) or invalid UTF-8 keeps the raw bytes, as PostgreSQL does. The
//! unassigned-code-point (A.1) and bidirectional checks are not made: such
//! passwords are hashed after normalization where PostgreSQL would use the
//! raw bytes. Pure Sig, no allocation: callers own every buffer.
const std = @import("std");
const unicode = @import("functions_unicode.sig");
/// Scalar UTF-8 validation: std.unicode's uses @reduce, which the SB0
/// native compiler does not implement.
const sig_text = @import("../sig_text.sig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Md5 = std.crypto.hash.Md5;
const b64 = std.base64.standard;

pub const scram_prefix = "SCRAM-SHA-256$";
pub const salt_bytes = 16;
pub const default_iterations: u32 = 4096;
/// Longest secret this module writes (a 10-digit iteration count).
pub const secret_bytes = scram_prefix.len + 10 + 1 + 24 + 1 + 44 + 1 + 44;
pub const md5_bytes = 35;
/// Longest plaintext password hashed here (PostgreSQL has no limit below
/// its 1 GB text; RAMSQL bounds statement text far lower anyway).
pub const max_password_bytes = 1024;
/// MAX_ENCRYPTED_PASSWORD_LEN: a stored secret is at most this long.
pub const max_encrypted_bytes = 512;

pub const Kind = enum { plaintext, md5, scram };

/// get_password_type.
pub fn kindOf(text: []const u8) Kind {
    if (isMd5(text)) return .md5;
    if (isScram(text)) return .scram;
    return .plaintext;
}

/// `md5` followed by 32 lowercase hexadecimal digits.
pub fn isMd5(text: []const u8) bool {
    if (text.len != md5_bytes or !std.mem.startsWith(u8, text, "md5")) return false;
    for (text[3..]) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

pub const Scram = struct {
    iterations: u32,
    salt: [64]u8 = undefined,
    salt_len: usize = 0,
    stored_key: [32]u8 = undefined,
    server_key: [32]u8 = undefined,
};

/// parse_scram_secret: the iteration count (strtol: digits, an optional
/// sign and leading space), the salt and both keys as base64.
pub fn parseScram(text: []const u8) ?Scram {
    if (!std.mem.startsWith(u8, text, scram_prefix)) return null;
    const rest = text[scram_prefix.len..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    const dollar = std.mem.indexOfScalarPos(u8, rest, colon + 1, '$') orelse return null;
    const key_colon = std.mem.indexOfScalarPos(u8, rest, dollar + 1, ':') orelse return null;
    if (std.mem.indexOfScalarPos(u8, rest, key_colon + 1, ':') != null) return null;
    const count = rest[0..colon];
    if (count.len == 0) return null;
    var iterations: u64 = 0;
    for (count) |c| {
        if (c < '0' or c > '9') return null;
        iterations = iterations * 10 + (c - '0');
        if (iterations > std.math.maxInt(i32)) return null;
    }
    if (iterations == 0 or iterations > std.math.maxInt(i32)) return null;
    var out: Scram = .{ .iterations = @intCast(iterations) };
    out.salt_len = decode(rest[colon + 1 .. dollar], &out.salt) orelse return null;
    if (out.salt_len == 0) return null;
    if ((decode(rest[dollar + 1 .. key_colon], &out.stored_key) orelse return null) != 32) return null;
    if ((decode(rest[key_colon + 1 ..], &out.server_key) orelse return null) != 32) return null;
    return out;
}

pub fn isScram(text: []const u8) bool {
    return parseScram(text) != null;
}

fn decode(text: []const u8, out: []u8) ?usize {
    const size = b64.Decoder.calcSizeForSlice(text) catch return null;
    if (size > out.len) return null;
    b64.Decoder.decode(out[0..size], text) catch return null;
    return size;
}

/// scram_build_secret: SASLprep, Hi() with HMAC-SHA-256, then the keys.
pub fn scramSecret(password: []const u8, salt: *const [salt_bytes]u8, iterations: u32, out: *[secret_bytes]u8) error{InvalidPassword}![]const u8 {
    if (password.len > max_password_bytes) return error.InvalidPassword;
    var prepared: [4 * max_password_bytes]u8 = undefined;
    const secret = saslprep(password, &prepared);
    var salted: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &salted);
    std.crypto.pwhash.pbkdf2(&salted, secret, salt, iterations, Hmac) catch return error.InvalidPassword;
    std.crypto.secureZero(u8, &prepared);
    var client_key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &client_key);
    Hmac.create(&client_key, "Client Key", &salted);
    var stored_key: [32]u8 = undefined;
    Sha256.hash(&client_key, &stored_key, .{});
    var server_key: [32]u8 = undefined;
    Hmac.create(&server_key, "Server Key", &salted);
    var salt_text: [24]u8 = undefined;
    var stored_text: [44]u8 = undefined;
    var server_text: [44]u8 = undefined;
    return std.fmt.bufPrint(out, scram_prefix ++ "{d}:{s}${s}:{s}", .{
        iterations,
        b64.Encoder.encode(&salt_text, salt),
        b64.Encoder.encode(&stored_text, &stored_key),
        b64.Encoder.encode(&server_text, &server_key),
    }) catch error.InvalidPassword;
}

/// pg_md5_encrypt(password, role name): `md5` || hex(md5(password || role)).
pub fn md5Secret(password: []const u8, role: []const u8, out: *[md5_bytes]u8) []const u8 {
    var hash = Md5.init(.{});
    hash.update(password);
    hash.update(role);
    var digest: [16]u8 = undefined;
    hash.final(&digest);
    const hex = "0123456789abcdef";
    out[0..3].* = "md5".*;
    for (digest, 0..) |byte, index| {
        out[3 + 2 * index] = hex[byte >> 4];
        out[4 + 2 * index] = hex[byte & 15];
    }
    return out[0..md5_bytes];
}

/// Whether a plaintext password matches a stored secret (plain_crypt_verify):
/// for embedders that accept cleartext password authentication.
pub fn verifyPlaintext(stored: []const u8, role: []const u8, password: []const u8) bool {
    switch (kindOf(stored)) {
        .md5 => {
            var buffer: [md5_bytes]u8 = undefined;
            return std.crypto.timing_safe.eql([md5_bytes]u8, md5Secret(password, role, &buffer)[0..md5_bytes].*, stored[0..md5_bytes].*);
        },
        .scram => {
            const parsed = parseScram(stored) orelse return false;
            if (password.len > max_password_bytes) return false;
            var prepared: [4 * max_password_bytes]u8 = undefined;
            const secret = saslprep(password, &prepared);
            var salted: [32]u8 = undefined;
            defer std.crypto.secureZero(u8, &salted);
            std.crypto.pwhash.pbkdf2(&salted, secret, parsed.salt[0..parsed.salt_len], parsed.iterations, Hmac) catch return false;
            std.crypto.secureZero(u8, &prepared);
            var server_key: [32]u8 = undefined;
            Hmac.create(&server_key, "Server Key", &salted);
            return std.crypto.timing_safe.eql([32]u8, server_key, parsed.server_key);
        },
        .plaintext => return false,
    }
}

// ---- SASLprep ---------------------------------------------------------------

const Range = struct { u21, u21 };

/// RFC 3454 C.1.2 (non-ASCII space characters).
const non_ascii_space = [_]Range{ .{ 0x00A0, 0x00A0 }, .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200B }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F }, .{ 0x3000, 0x3000 } };
/// B.1 (commonly mapped to nothing).
const mapped_to_nothing = [_]Range{ .{ 0x00AD, 0x00AD }, .{ 0x034F, 0x034F }, .{ 0x1806, 0x1806 }, .{ 0x180B, 0x180D }, .{ 0x200B, 0x200D }, .{ 0x2060, 0x2060 }, .{ 0xFE00, 0xFE0F }, .{ 0xFEFF, 0xFEFF } };
/// C.1.2 (after mapping only a space can remain), C.2.1, C.2.2, C.3,
/// C.4, C.5, C.6, C.7, C.8 and C.9.
const prohibited = [_]Range{
    .{ 0x0000, 0x001F },   .{ 0x007F, 0x009F },   .{ 0x00A0, 0x00A0 },   .{ 0x0340, 0x0341 },   .{ 0x06DD, 0x06DD },
    .{ 0x070F, 0x070F },   .{ 0x1680, 0x1680 },   .{ 0x180E, 0x180E },   .{ 0x2000, 0x200F },   .{ 0x2028, 0x202F },
    .{ 0x205F, 0x2063 },   .{ 0x206A, 0x206F },   .{ 0x2FF0, 0x2FFB },   .{ 0x3000, 0x3000 },   .{ 0xD800, 0xF8FF },
    .{ 0xFDD0, 0xFDEF },   .{ 0xFEFF, 0xFEFF },   .{ 0xFFF9, 0xFFFF },   .{ 0x1D173, 0x1D17A }, .{ 0xE0001, 0xE0001 },
    .{ 0xE0020, 0xE007F }, .{ 0xF0000, 0x10FFFF },
};

fn inRanges(code: u21, ranges: []const Range) bool {
    for (ranges) |range| if (code >= range[0] and code <= range[1]) return true;
    return false;
}

fn nonCharacter(code: u21) bool {
    return code & 0xFFFE == 0xFFFE;
}

/// pg_saslprep: the prepared password, or `password` itself when it is
/// ASCII, invalid UTF-8 or holds a prohibited character.
pub fn saslprep(password: []const u8, scratch: *[4 * max_password_bytes]u8) []const u8 {
    var ascii = true;
    for (password) |byte| ascii = ascii and byte < 0x80;
    if (ascii) return password;
    if (!sig_text.utf8ValidateSlice(password)) return password;
    // Mapping into the first half, NFKC into the second.
    const mapped_out = scratch[0 .. 2 * max_password_bytes];
    var mapped: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(password);
    var it = view.iterator();
    while (it.nextCodepoint()) |code| {
        if (inRanges(code, &non_ascii_space)) {
            mapped_out[mapped] = ' ';
            mapped += 1;
            continue;
        }
        if (inRanges(code, &mapped_to_nothing)) continue;
        const width = std.unicode.utf8Encode(code, mapped_out[mapped..]) catch return password;
        mapped += width;
    }
    if (mapped == 0) return password;
    const normal_out = scratch[2 * max_password_bytes ..];
    const length = unicode.normalize(mapped_out[0..mapped], .nfkc, normal_out, null) catch return password;
    const prepared = normal_out[0..length];
    if (length == 0) return password;
    var check = std.unicode.Utf8View.initUnchecked(prepared);
    var codes = check.iterator();
    while (codes.nextCodepoint()) |code| {
        if (inRanges(code, &prohibited) or nonCharacter(code)) return password;
    }
    return prepared;
}

test "SASLprep maps, keeps invalid UTF-8 and prohibited input as is" {
    var scratch: [4 * max_password_bytes]u8 = undefined;
    // RFC 4013 examples: SOFT HYPHEN maps to nothing; ASCII passes through.
    try std.testing.expectEqualStrings("IX", saslprep("I\xc2\xadX", &scratch));
    try std.testing.expectEqualStrings("user", saslprep("user", &scratch));
    // Invalid UTF-8 and a prohibited control character: used unprepared.
    try std.testing.expectEqualStrings("a\xffb", saslprep("a\xffb", &scratch));
    try std.testing.expectEqualStrings("\xc3\xa9\x07", saslprep("\xc3\xa9\x07", &scratch));
}

test "PostgreSQL SCRAM secret of a known salt" {
    var out: [secret_bytes]u8 = undefined;
    const salt: [16]u8 = @splat(0);
    const secret = try scramSecret("pencil", &salt, 4096, &out);
    try std.testing.expect(isScram(secret));
    try std.testing.expect(verifyPlaintext(secret, "u", "pencil"));
    try std.testing.expect(!verifyPlaintext(secret, "u", "pencils"));
}
