//! Keys for the local API server. A key is 256 random bits; only a salted
//! SHA-256 of it is kept, so the stored form cannot be turned back into a key
//! and the key can be shown once only. (A slow password hash would add
//! nothing: there is no guessing 256 random bits.)
const std = @import("std");
const json = @import("json_pull");
const worker = @import("worker_thread");
const sys = @import("sys.sig");
const text = @import("text.sig");
const hashing = @import("hashing.sig");

pub const prefix = "sk-sbai-";
/// Prefix plus 32 bytes in base64url.
pub const key_len = prefix.len + 43;

/// What a key may do; each level includes the ones before it.
pub const Access = enum(u8) {
    inference = 0,
    /// Inference, and loading or switching models.
    models = 1,
    /// Everything but managing keys and network settings, which only the
    /// app's own window does.
    full = 2,
};

pub const Error = error{ Full, NotFound, InvalidName, InvalidExpiry, HashFailed, BadRecord, BufferTooSmall };

pub const Record = struct {
    id: u64 = 0,
    name_buf: [128]u8 = undefined,
    name_len: u8 = 0,
    /// First characters of the key, to recognise it by.
    start: [prefix.len + 4]u8 = undefined,
    salt: [16]u8 = undefined,
    hash: [32]u8 = undefined,
    access: Access = .inference,
    created_ms: i64 = 0,
    /// 0 = never.
    expires_ms: i64 = 0,
    last_used_ms: i64 = 0,

    pub fn name(self: *const Record) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn expired(self: *const Record, now_ms: i64) bool {
        return self.expires_ms != 0 and now_ms >= self.expires_ms;
    }
};

pub const Granted = struct {
    id: u64,
    access: Access,
    /// Whose key it is when it is not the owner's. The ring gives 0.
    person: u64 = 0,
};

pub const capacity = 64;

pub const Ring = struct {
    mutex: worker.Mutex = .{},
    items: [capacity]Record = undefined,
    len: usize = 0,

    /// Make a key. The key text lands in `out` and nowhere else.
    pub fn create(self: *Ring, name: []const u8, access: Access, days: ?u32, out: *[key_len]u8) Error!Record {
        if (name.len == 0 or name.len > 128 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidName;
        for (name) |c| if (c < ' ') return error.InvalidName;
        if (days) |d| if (d == 0 or d > 36_500) return error.InvalidExpiry;
        var r: Record = .{ .id = sys.randomU64() | 1, .access = access, .created_ms = sys.unixMs() };
        if (days) |d| r.expires_ms = r.created_ms + @as(i64, d) * 86_400_000;
        @memcpy(r.name_buf[0..name.len], name);
        r.name_len = @intCast(name.len);
        var raw: [32]u8 = undefined;
        sys.random(&raw);
        defer std.crypto.secureZero(u8, &raw);
        @memcpy(out[0..prefix.len], prefix);
        _ = std.base64.url_safe_no_pad.Encoder.encode(out[prefix.len..], &raw);
        @memcpy(&r.start, out[0..r.start.len]);
        sys.random(&r.salt);
        r.hash = try digest(&r.salt, out);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.len == capacity) return error.Full;
        self.items[self.len] = r;
        self.len += 1;
        return r;
    }

    fn digest(salt: *const [16]u8, key: []const u8) Error![32]u8 {
        var h = try hashing.Hasher.init(.sha256);
        errdefer h.deinit();
        try h.update(salt);
        try h.update(key);
        var out: [32]u8 = undefined;
        _ = try h.final(&out);
        return out;
    }

    /// Whose key this is, or null. Every stored key is compared in full
    /// whatever the outcome, so timing tells nothing about them.
    pub fn check(self: *Ring, presented: []const u8, now_ms: i64) ?Granted {
        if (presented.len != key_len) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        var found: ?usize = null;
        for (self.items[0..self.len], 0..) |*r, i| {
            const got = digest(&r.salt, presented) catch return null;
            if (hashing.equalConstantTime(&got, &r.hash)) found = i;
        }
        const r = &self.items[found orelse return null];
        if (r.expired(now_ms)) return null;
        r.last_used_ms = now_ms;
        return .{ .id = r.id, .access = r.access };
    }

    pub fn revoke(self: *Ring, id: u64) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const i = self.indexOf(id) orelse return error.NotFound;
        std.mem.copyForwards(Record, self.items[i .. self.len - 1], self.items[i + 1 .. self.len]);
        self.len -= 1;
    }

    /// Another name for a key; the key itself stays. Returns the record to
    /// store.
    pub fn rename(self: *Ring, id: u64, name: []const u8) Error!Record {
        if (name.len == 0 or name.len > 128 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidName;
        for (name) |c| if (c < ' ') return error.InvalidName;
        self.mutex.lock();
        defer self.mutex.unlock();
        const r = &self.items[self.indexOf(id) orelse return error.NotFound];
        @memcpy(r.name_buf[0..name.len], name);
        r.name_len = @intCast(name.len);
        return r.*;
    }

    fn indexOf(self: *const Ring, id: u64) ?usize {
        for (self.items[0..self.len], 0..) |*r, i| if (r.id == id) return i;
        return null;
    }

    pub fn count(self: *Ring) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.len;
    }

    pub fn list(self: *Ring, out: []Record) []Record {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = @min(out.len, self.len);
        @memcpy(out[0..n], self.items[0..n]);
        return out[0..n];
    }

    /// Add a record read back from storage.
    pub fn restore(self: *Ring, r: Record) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.indexOf(r.id) != null) return;
        if (self.len == capacity) return error.Full;
        self.items[self.len] = r;
        self.len += 1;
    }
};

/// The stored form (store.Kind.api_key): holds the salted hash, not the key.
pub fn encode(r: *const Record, out: []u8) Error![]const u8 {
    var w = json.Writer.init(out);
    var hex: [64]u8 = undefined;
    w.beginObject();
    w.field("id", std.fmt.bufPrint(&hex, "{x}", .{r.id}) catch unreachable);
    w.field("name", r.name());
    w.field("start", &r.start);
    w.field("salt", hashing.hex(&r.salt, &hex));
    w.field("hash", hashing.hex(&r.hash, &hex));
    w.key("access");
    w.int(@backingInt(r.access));
    w.key("created");
    w.int(r.created_ms);
    w.key("expires");
    w.int(r.expires_ms);
    w.key("used");
    w.int(r.last_used_ms);
    w.endObject();
    return if (w.overflow) error.BufferTooSmall else w.bytes();
}

pub fn decode(value: []const u8) Error!Record {
    var r: Record = .{};
    var seen: u8 = 0;
    var j = json.Reader.init(value);
    if (j.next().kind != .begin_object) return error.BadRecord;
    while (true) {
        const k = j.next();
        if (k.kind == .end_object) break;
        if (k.kind != .string) return error.BadRecord;
        const key = j.str(k);
        const v = j.next();
        const s = j.str(v);
        if (v.kind == .string) {
            if (std.mem.eql(u8, key, "id")) {
                r.id = std.fmt.parseInt(u64, s, 16) catch return error.BadRecord;
                seen |= 1;
            } else if (std.mem.eql(u8, key, "name")) {
                const n = json.unescape(s, &r.name_buf) orelse return error.BadRecord;
                r.name_len = @intCast(n.len);
            } else if (std.mem.eql(u8, key, "start")) {
                if (s.len != r.start.len) return error.BadRecord;
                @memcpy(&r.start, s);
                seen |= 2;
            } else if (std.mem.eql(u8, key, "salt")) {
                if (!hashing.parseHex(s, &r.salt)) return error.BadRecord;
                seen |= 4;
            } else if (std.mem.eql(u8, key, "hash")) {
                if (!hashing.parseHex(s, &r.hash)) return error.BadRecord;
                seen |= 8;
            }
        } else if (v.kind == .number) {
            const n = std.fmt.parseInt(i64, s, 10) catch return error.BadRecord;
            if (std.mem.eql(u8, key, "access")) {
                // An unknown level must not widen: treat it as the lowest.
                r.access = if (n == 2) .full else if (n == 1) .models else .inference;
            } else if (std.mem.eql(u8, key, "created")) {
                r.created_ms = n;
            } else if (std.mem.eql(u8, key, "expires")) {
                r.expires_ms = n;
                seen |= 16;
            } else if (std.mem.eql(u8, key, "used")) r.last_used_ms = n;
        }
        _ = j.skip(v) orelse return error.BadRecord;
    }
    return if (seen == 31) r else error.BadRecord;
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "a renamed key keeps working, and bad names change nothing" {
    const S = struct {
        var ring: Ring = .{};
    };
    var key: [key_len]u8 = undefined;
    const r = try S.ring.create("first", .models, 7, &key);
    try testing.expectEqualStrings("second", (try S.ring.rename(r.id, "second")).name());
    try testing.expectError(error.InvalidName, S.ring.rename(r.id, ""));
    try testing.expectError(error.InvalidName, S.ring.rename(r.id, "a\nb"));
    try testing.expectError(error.NotFound, S.ring.rename(r.id + 2, "x"));
    try testing.expectEqualStrings("second", S.ring.items[0].name());
    try testing.expectEqual(r.id, S.ring.check(&key, r.created_ms).?.id);
}

test "api_keys: create, check, expire, store, revoke" {
    var ring: Ring = .{};
    var key: [key_len]u8 = undefined;
    const r = try ring.create("Key \"1\"", .models, 7, &key);
    var key2: [key_len]u8 = undefined;
    _ = try ring.create("two", .inference, null, &key2);
    try testing.expect(std.mem.startsWith(u8, &key, prefix));
    const now = sys.unixMs();
    try testing.expectEqual(Access.models, ring.check(&key, now).?.access);
    try testing.expectEqual(Access.inference, ring.check(&key2, (now + 1) << 50).?.access);
    try testing.expect(ring.check(&key, now + 8 * 86_400_000) == null);
    for (0..key.len) |i| {
        var bad = key;
        bad[i] ^= 1;
        try testing.expect(ring.check(&bad, now) == null);
    }
    try testing.expect(ring.check("", now) == null and ring.check(key[0 .. key_len - 1], now) == null);
    var out: [1024]u8 = undefined;
    const stored = try encode(&r, &out);
    try testing.expect(std.mem.find(u8, stored, key[prefix.len + 4 ..]) == null);
    var again: Ring = .{};
    try again.restore(try decode(stored));
    try testing.expectEqual(r.id, again.check(&key, now).?.id);
    try testing.expectEqualStrings("Key \"1\"", again.items[0].name());
    for (0..stored.len) |n| try testing.expectError(error.BadRecord, decode(stored[0..n]));
    try ring.revoke(r.id);
    try testing.expect(ring.check(&key, now) == null and ring.check(&key2, now) != null);
    try testing.expectError(error.InvalidExpiry, ring.create("x", .full, 0, &key));
    try testing.expectError(error.InvalidName, ring.create("a\nb", .full, null, &key));
}
