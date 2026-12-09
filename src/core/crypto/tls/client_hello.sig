//! The ClientHello fields used by the private TLS 1.3 server handshake.
const std = @import("std");

const tls_1_3: u16 = 0x0304;
const aes_128_gcm_sha256: u16 = 0x1301;
const x25519_group: u16 = 0x001d;
const secp256r1_group: u16 = 0x0017;
const ecdsa_p256_sha256: u16 = 0x0403;

pub const Error = error{
    DecodeError,
    IllegalParameter,
    UnsupportedVersion,
    MissingExtension,
    NoCommonCipher,
    NoCommonSignature,
    NoUsableKeyShare,
    EarlyDataUnsupported,
};

/// Key-exchange groups the server accepts, preferred in this order.
pub const Group = enum(u16) {
    x25519 = x25519_group,
    secp256r1 = secp256r1_group,

    /// Public key bytes: X25519 32, P-256 uncompressed SEC1 65 (0x04 || X || Y).
    pub fn shareBytes(group: Group) usize {
        return switch (group) {
            .x25519 => 32,
            .secp256r1 => 65,
        };
    }
};

pub const Hello = struct {
    session_id: []const u8,
    group: Group = .x25519,
    /// The client's share for `group`; only the first shareBytes() are used.
    key_share: [65]u8,
    alpn_match: ?bool = null,
    /// No share for any supported listed group: `group` names the group a
    /// HelloRetryRequest must ask for and `key_share` is unused.
    retry: bool = false,
    /// KeyShareEntry count in key_share, for every group (RFC 8446 4.1.4:
    /// the second ClientHello carries exactly one, for the requested group).
    share_count: usize = 0,
};

const Cursor = struct {
    remaining: []const u8,

    fn take(self: *Cursor, n: usize) Error![]const u8 {
        if (n > self.remaining.len) return error.DecodeError;
        const part = self.remaining[0..n];
        self.remaining = self.remaining[n..];
        return part;
    }

    fn read(self: *Cursor, comptime T: type) Error!T {
        const width = @bitSizeOf(T) / 8;
        return std.mem.readInt(T, (try self.take(width))[0..width], .big);
    }

    fn vector(self: *Cursor, comptime Width: type) Error![]const u8 {
        const len = try self.read(Width);
        return self.take(len);
    }

    fn end(self: Cursor) Error!void {
        if (self.remaining.len != 0) return error.DecodeError;
    }
};

const Seen = std.StaticBitSet(1 << 16);

fn mark(seen: *Seen, id: u16) Error!void {
    if (seen.isSet(id)) return error.IllegalParameter;
    seen.set(id);
}

fn offered(input: []const u8, id: u16) Error!bool {
    if (input.len == 0 or input.len % 2 != 0) return error.DecodeError;
    var list: Cursor = .{ .remaining = input };
    var found = false;
    while (list.remaining.len != 0) {
        if (try list.read(u16) == id) found = true;
    }
    return found;
}

const Shares = struct { x25519: ?[32]u8 = null, secp256r1: ?[65]u8 = null, count: usize = 0 };

fn keyShare(input: []const u8) Error!Shares {
    var list: Cursor = .{ .remaining = input };
    var seen: Seen = .empty;
    var shares: Shares = .{};
    while (list.remaining.len != 0) {
        const group = try list.read(u16);
        try mark(&seen, group);
        const public_key = try list.vector(u16);
        if (public_key.len == 0) return error.DecodeError;
        shares.count += 1;
        if (group == x25519_group) {
            if (public_key.len != 32) return error.IllegalParameter;
            shares.x25519 = public_key[0..32].*;
        } else if (group == secp256r1_group) {
            // RFC 8446 4.2.8.2: uncompressed points only.
            if (public_key.len != 65 or public_key[0] != 4) return error.IllegalParameter;
            shares.secp256r1 = public_key[0..65].*;
        }
    }
    return shares;
}

pub const alpn_extension: u16 = 16;

fn alpnMatches(input: []const u8, protocol: ?[]const u8) Error!bool {
    if (input.len == 0) return error.DecodeError;
    var list: Cursor = .{ .remaining = input };
    var matched = false;
    while (list.remaining.len != 0) {
        const offer = try list.vector(u8);
        if (offer.len == 0) return error.DecodeError;
        if (protocol) |wanted| if (std.mem.eql(u8, offer, wanted)) {
            matched = true;
        };
    }
    return matched;
}

/// Parse one exact ClientHello body, excluding its handshake header.
/// Unselected extensions can be ignored after validating their framing.
pub fn parse(body: []const u8) Error!Hello {
    return parseWithAlpn(body, null);
}

pub fn parseWithAlpn(body: []const u8, protocol: ?[]const u8) Error!Hello {
    var hello: Cursor = .{ .remaining = body };
    if (try hello.read(u16) != 0x0303) return error.UnsupportedVersion;
    _ = try hello.take(32);
    const session_id = try hello.vector(u8);
    if (session_id.len > 32) return error.IllegalParameter;
    const ciphers = try hello.vector(u16);
    const null_compression = try hello.vector(u8);
    if (!std.mem.eql(u8, null_compression, &.{0})) return error.IllegalParameter;
    var extensions: Cursor = .{ .remaining = try hello.vector(u16) };
    try hello.end();

    var seen: Seen = .empty;
    var tls13 = false;
    var x25519 = false;
    var secp256r1 = false;
    var ecdsa = false;
    var shares: Shares = .{};
    var alpn_match: ?bool = null;
    while (extensions.remaining.len != 0) {
        const id = try extensions.read(u16);
        try mark(&seen, id);
        var data: Cursor = .{ .remaining = try extensions.vector(u16) };
        switch (id) {
            10 => {
                const groups = try data.vector(u16);
                x25519 = try offered(groups, x25519_group);
                secp256r1 = try offered(groups, secp256r1_group);
            },
            13 => ecdsa = try offered(try data.vector(u16), ecdsa_p256_sha256),
            alpn_extension => alpn_match = try alpnMatches(try data.vector(u16), protocol),
            41 => {
                if (extensions.remaining.len != 0) return error.IllegalParameter;
                continue;
            },
            42 => return error.EarlyDataUnsupported,
            43 => tls13 = try offered(try data.vector(u8), tls_1_3),
            51 => shares = try keyShare(try data.vector(u16)),
            else => continue,
        }
        try data.end();
    }

    if (!tls13) return error.UnsupportedVersion;
    if (!try offered(ciphers, aes_128_gcm_sha256)) return error.NoCommonCipher;
    if (!seen.isSet(10) or !seen.isSet(13) or !seen.isSet(51)) return error.MissingExtension;
    if (!ecdsa) return error.NoCommonSignature;
    // X25519 when the client sent its share, else P-256 (FIPS-configured
    // clients such as Windows Server 2025 Schannel offer only NIST curves).
    // A share only counts for a group named in supported_groups.
    // A supported group listed without its share asks for a HelloRetryRequest
    // (RFC 8446 4.1.4), X25519 first.
    var result: Hello = .{ .session_id = session_id, .key_share = @splat(0), .alpn_match = alpn_match, .share_count = shares.count };
    if (x25519 and shares.x25519 != null) {
        result.key_share[0..32].* = shares.x25519.?;
    } else if (secp256r1 and shares.secp256r1 != null) {
        result.group = .secp256r1;
        result.key_share = shares.secp256r1.?;
    } else if (x25519) {
        result.retry = true;
    } else if (secp256r1) {
        result.group = .secp256r1;
        result.retry = true;
    } else return error.NoUsableKeyShare;
    return result;
}

/// A minimal TLS 1.3 ClientHello body: AES-128-GCM, ECDSA P-256, the given
/// supported_groups and key_share entries (group, share length, fill byte).
fn testHello(out: []u8, groups: []const u16, shares: []const [3]u16) []const u8 {
    return testHelloWith(out, "", aes_128_gcm_sha256, groups, shares);
}

/// testHello with a legacy_session_id and a single offered cipher suite.
pub fn testHelloWith(out: []u8, session_id: []const u8, cipher: u16, groups: []const u16, shares: []const [3]u16) []const u8 {
    var n: usize = 0;
    const put = struct {
        fn u16be(buf: []u8, at: *usize, v: u16) void {
            std.mem.writeInt(u16, buf[at.*..][0..2], v, .big);
            at.* += 2;
        }
    }.u16be;
    put(out, &n, 0x0303);
    @memset(out[n..][0..32], 7);
    n += 32;
    out[n] = @intCast(session_id.len);
    n += 1;
    @memcpy(out[n..][0..session_id.len], session_id);
    n += session_id.len;
    put(out, &n, 2);
    put(out, &n, cipher);
    out[n] = 1;
    out[n + 1] = 0;
    n += 2;
    const extensions_at = n;
    n += 2;
    put(out, &n, 43);
    put(out, &n, 3);
    out[n] = 2;
    n += 1;
    put(out, &n, tls_1_3);
    put(out, &n, 13);
    put(out, &n, 4);
    put(out, &n, 2);
    put(out, &n, ecdsa_p256_sha256);
    put(out, &n, 10);
    put(out, &n, @intCast(2 + groups.len * 2));
    put(out, &n, @intCast(groups.len * 2));
    for (groups) |group| put(out, &n, group);
    var share_bytes: usize = 0;
    for (shares) |share| share_bytes += 4 + share[1];
    put(out, &n, 51);
    put(out, &n, @intCast(2 + share_bytes));
    put(out, &n, @intCast(share_bytes));
    for (shares) |share| {
        put(out, &n, share[0]);
        put(out, &n, share[1]);
        @memset(out[n..][0..share[1]], @intCast(share[2]));
        if (share[0] == secp256r1_group and share[1] == 65 and share[2] == 9) out[n] = 4;
        n += share[1];
    }
    std.mem.writeInt(u16, out[extensions_at..][0..2], @intCast(n - extensions_at - 2), .big);
    return out[0..n];
}

test "key share: X25519 preferred, P-256 when it is the only usable share" {
    const testing = std.testing;
    var buffer: [512]u8 = undefined;
    const both = try parse(testHello(&buffer, &.{ secp256r1_group, x25519_group }, &.{ .{ secp256r1_group, 65, 9 }, .{ x25519_group, 32, 5 } }));
    try testing.expectEqual(Group.x25519, both.group);
    try testing.expectEqual(@as(u8, 5), both.key_share[0]);
    // Windows Server 2025 Schannel: NIST curves only, P-384 share first.
    const nist = try parse(testHello(&buffer, &.{ 0x0018, secp256r1_group }, &.{ .{ 0x0018, 97, 4 }, .{ secp256r1_group, 65, 9 } }));
    try testing.expectEqual(Group.secp256r1, nist.group);
    try testing.expectEqual(@as(u8, 4), nist.key_share[0]);
    try testing.expectEqual(@as(usize, 65), nist.group.shareBytes());
    try testing.expect(!nist.retry);
    try testing.expectEqual(@as(usize, 2), nist.share_count);
    // A share is only usable for a group the client also lists.
    try testing.expectError(error.NoUsableKeyShare, parse(testHello(&buffer, &.{0x0018}, &.{.{ secp256r1_group, 65, 9 }})));
    // P-256 listed but no share for it: HelloRetryRequest for P-256.
    const retry_nist = try parse(testHello(&buffer, &.{ 0x0018, secp256r1_group }, &.{.{ 0x0018, 97, 4 }}));
    try testing.expect(retry_nist.retry);
    try testing.expectEqual(Group.secp256r1, retry_nist.group);
    try testing.expectEqual(@as(usize, 1), retry_nist.share_count);
    // Both listed, no usable share: X25519 is asked for; an empty key_share too.
    const retry_both = try parse(testHello(&buffer, &.{ 0x0018, secp256r1_group, x25519_group }, &.{}));
    try testing.expect(retry_both.retry);
    try testing.expectEqual(Group.x25519, retry_both.group);
    try testing.expectEqual(@as(usize, 0), retry_both.share_count);
    // Nothing supported listed: no retry can help.
    try testing.expectError(error.NoUsableKeyShare, parse(testHello(&buffer, &.{0x0018}, &.{})));
    // Compressed or truncated P-256 points are refused.
    try testing.expectError(error.IllegalParameter, parse(testHello(&buffer, &.{secp256r1_group}, &.{.{ secp256r1_group, 33, 2 }})));
    try testing.expectError(error.IllegalParameter, parse(testHello(&buffer, &.{secp256r1_group}, &.{.{ secp256r1_group, 65, 3 }})));
}

test "ALPN validates opaque offers to the end of the vector" {
    const testing = std.testing;
    try testing.expect(try alpnMatches("\x03foo\x03a\x00b", "a\x00b"));
    try testing.expect(!(try alpnMatches("\x03Foo", "foo")));
    try testing.expectError(error.DecodeError, alpnMatches("", "foo"));
    try testing.expectError(error.DecodeError, alpnMatches("\x03foo\x00", "foo"));
    try testing.expectError(error.DecodeError, alpnMatches("\x03foo\x02x", "foo"));
}
