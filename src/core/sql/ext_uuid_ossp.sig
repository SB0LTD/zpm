//! uuid-ossp (B11 wave 7, functions lane; extension 1.1, Layer 0): the
//! RFC 4122 namespace constants, uuid_nil, name-based versions 3 (MD5) and
//! 5 (SHA-1), random version 4 and time-based version 1. Version 1's node
//! is random with the multicast bit set (uuid_generate_v1mc's form, which
//! RFC 4122 section 4.5 allows when no hardware address is used): this
//! engine reads no network interfaces. Random bytes come from the caller.
const std = @import("std");

pub const Uuid = [16]u8;

pub const nil: Uuid = @splat(0);

fn namespace(last: u8) Uuid {
    return .{ 0x6b, 0xa7, 0xb8, last, 0x9d, 0xad, 0x11, 0xd1, 0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8 };
}

pub const ns_dns = namespace(0x10);
pub const ns_url = namespace(0x11);
pub const ns_oid = namespace(0x12);
pub const ns_x500 = namespace(0x14);

fn stamp(id: *Uuid, version: u8) void {
    id[6] = (id[6] & 0x0f) | (version << 4);
    id[8] = (id[8] & 0x3f) | 0x80;
}

/// uuid_generate_v3 (MD5) / uuid_generate_v5 (SHA-1) of `name` in `space`.
pub fn nameBased(space: *const Uuid, name: []const u8, sha1: bool) Uuid {
    var id: Uuid = undefined;
    if (sha1) {
        var hash = std.crypto.hash.Sha1.init(.{});
        hash.update(space);
        hash.update(name);
        var digest: [20]u8 = undefined;
        hash.final(&digest);
        @memcpy(&id, digest[0..16]);
        stamp(&id, 5);
    } else {
        var hash = std.crypto.hash.Md5.init(.{});
        hash.update(space);
        hash.update(name);
        hash.final(&id);
        stamp(&id, 3);
    }
    return id;
}

/// uuid_generate_v4 over 16 random bytes.
pub fn random(bytes: *const [16]u8) Uuid {
    var id = bytes.*;
    stamp(&id, 4);
    return id;
}

/// Days between the Gregorian reform (1582-10-15) and the Unix epoch.
const gregorian_to_unix_100ns: u64 = 122192928000000000;

/// uuid_generate_v1 / v1mc: `unix_us` microseconds since the Unix epoch,
/// a 14-bit clock sequence and a node from `random_bytes` (8 bytes).
pub fn timeBased(unix_us: i64, random_bytes: *const [8]u8) Uuid {
    const ticks: u64 = @as(u64, @intCast(@max(unix_us, 0))) * 10 + gregorian_to_unix_100ns;
    var id: Uuid = undefined;
    const time_low: u32 = @truncate(ticks);
    const time_mid: u16 = @truncate(ticks >> 32);
    const time_hi: u16 = @truncate(ticks >> 48);
    std.mem.writeInt(u32, id[0..4], time_low, .big);
    std.mem.writeInt(u16, id[4..6], time_mid, .big);
    std.mem.writeInt(u16, id[6..8], time_hi & 0x0fff, .big);
    id[8] = random_bytes[0];
    id[9] = random_bytes[1];
    @memcpy(id[10..16], random_bytes[2..8]);
    // The node's multicast bit marks it as not a hardware address.
    id[10] |= 0x01;
    stamp(&id, 1);
    return id;
}
