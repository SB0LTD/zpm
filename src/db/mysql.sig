//! Allocation-free MySQL protocol 10 / protocol 4.1 text-query endpoint.
//!
//! The owner supplies input/output storage and a serialized database adapter.
//! Without configureAuthentication the endpoint is local trust: empty
//! mysql_native_password responses only. With it, logins use
//! caching_sha2_password against SCRAM-SHA-256 verifiers (scram.Source):
//! - offerTls advertises CLIENT_SSL; an SSLRequest returns Reply.start_tls
//!   and the owner switches the socket to TLS before delivering more bytes.
//! - Fast authentication: the scramble XOR(SHA256(pw), SHA256(SHA256(
//!   SHA256(pw)) || nonce)) is checked against FastAuthCache, filled only
//!   after a successful full authentication and bound to the verifier and
//!   its generation.
//! - Full authentication (cache miss) requests the cleartext password (0x01
//!   0x04) only over TLS and checks it with scram.verifyPassword. Without
//!   TLS a cache miss is refused: there is no RSA key exchange.
//! - mysql_native_password and other plugins get an AuthSwitchRequest.
//! Unknown users and wrong passwords take the same path.
//! Supports COM_QUERY, COM_INIT_DB, COM_PING and COM_QUIT. Prepared statements,
//! compression, multiple statements/results and replication are not supported.
//! Source: dev.mysql.com/doc/dev/mysql-server/latest/PAGE_PROTOCOL.html.
const std = @import("std");
const scram = @import("scram");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_request_bytes: usize = 65536;
/// `blocked`: the statement is parked on a lock (consumed = written = 0);
/// re-deliver the same bytes when the store reports progress.
/// `start_tls`: send the `written` plaintext bytes, then switch the socket to
/// TLS before delivering any further input (MySQL SSLRequest).
pub const Reply = struct { consumed: usize = 0, written: usize = 0, close: bool = false, blocked: bool = false, start_tls: bool = false };
pub const Error = error{ BufferTooSmall, MalformedPacket, RequestTooLarge, InvalidSequence, InvalidState };

const protocol_41: u32 = 0x200;
const secure_connection: u32 = 0x8000;
const plugin_auth: u32 = 0x80000;
const connect_attrs: u32 = 0x100000;
const lenenc_auth: u32 = 0x200000;
const capabilities: u32 = 1 | 4 | 8 | protocol_41 | 0x2000 | secure_connection | plugin_auth | connect_attrs | lenenc_auth;
const client_ssl: u32 = 0x800;
pub const nonce_bytes = 20;
const caching_sha2 = "caching_sha2_password";
const local_nonce = "RAMSQL01RAMSQLLOCAL1".*;

/// One remembered SHA256(SHA256(password)), bound to the verifier (StoredKey)
/// and the credential generation it was verified against.
pub const FastAuthEntry = struct {
    used: bool = false,
    name: [64]u8 = @splat(0),
    name_len: usize = 0,
    generation: u64 = 0,
    stored_key: [32]u8 = @splat(0),
    digest: [32]u8 = @splat(0),
    stamp: u64 = 0,
};

/// caching_sha2_password's server-side cache over caller-owned entries.
/// Every session shares it; an internal spin lock serializes access. An entry
/// is used only while the user's verifier and generation are unchanged, so a
/// changed or dropped credential never fast-authenticates; the least
/// recently filled entry is replaced when the storage is full.
pub const FastAuthCache = struct {
    entries: []FastAuthEntry,
    lock: std.atomic.Value(bool) = .init(false),
    clock: u64 = 0,

    pub fn init(storage: []FastAuthEntry) FastAuthCache {
        for (storage) |*entry| entry.* = .{};
        return .{ .entries = storage };
    }

    fn acquire(self: *FastAuthCache) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }

    fn release(self: *FastAuthCache) void {
        self.lock.store(false, .release);
    }

    fn key(username: []const u8) ?[64]u8 {
        if (username.len == 0 or username.len > 64) return null;
        var name: [64]u8 = @splat(0);
        @memcpy(name[0..username.len], username);
        return name;
    }

    fn matches(entry: *const FastAuthEntry, name: *const [64]u8, length: usize) bool {
        return entry.used and entry.name_len == length and std.crypto.timing_safe.eql([64]u8, entry.name, name.*);
    }

    fn wipe(entry: *FastAuthEntry) void {
        std.crypto.secureZero(u8, std.mem.asBytes(entry));
        entry.* = .{};
    }

    /// Remember a password that has just passed full authentication.
    pub fn remember(self: *FastAuthCache, lookup: *const scram.Lookup, password: []const u8) void {
        if (!lookup.found or self.entries.len == 0) return;
        const identity = lookup.verifier.identity();
        const name = key(identity) orelse return;
        var stage1: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &stage1);
        Sha256.hash(password, &stage1, .{});
        self.acquire();
        defer self.release();
        self.clock += 1;
        var target: *FastAuthEntry = &self.entries[0];
        for (self.entries) |*entry| {
            if (matches(entry, &name, identity.len)) {
                target = entry;
                break;
            }
            if (!entry.used) {
                if (target.used) target = entry;
            } else if (target.used and entry.stamp < target.stamp) target = entry;
        }
        target.* = .{ .used = true, .name = name, .name_len = identity.len, .generation = lookup.generation,
            .stored_key = lookup.verifier.stored_key, .stamp = self.clock };
        Sha256.hash(&stage1, &target.digest, .{});
    }

    /// Check a caching_sha2_password scramble against the remembered digest.
    /// A stale entry (other verifier or generation) is dropped and misses.
    pub fn check(self: *FastAuthCache, lookup: *const scram.Lookup, nonce: []const u8, scramble: []const u8) bool {
        if (scramble.len != 32 or !lookup.found) return false;
        const identity = lookup.verifier.identity();
        const name = key(identity) orelse return false;
        var digest: [32]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &digest);
        var present = false;
        {
            self.acquire();
            defer self.release();
            for (self.entries) |*entry| {
                if (!matches(entry, &name, identity.len)) continue;
                if (entry.generation != lookup.generation or
                    !std.crypto.timing_safe.eql([32]u8, entry.stored_key, lookup.verifier.stored_key))
                {
                    wipe(entry);
                    continue;
                }
                digest = entry.digest;
                present = true;
            }
        }
        var mask: [32]u8 = undefined;
        var hash = Sha256.init(.{});
        hash.update(&digest);
        hash.update(nonce);
        hash.final(&mask);
        var stage1: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &stage1);
        for (&stage1, scramble, mask) |*out, a, b| out.* = a ^ b;
        var candidate: [32]u8 = undefined;
        Sha256.hash(&stage1, &candidate, .{});
        return std.crypto.timing_safe.eql([32]u8, candidate, digest) and present;
    }

    /// Drop one user's entry (credential changed, role dropped, login refused).
    pub fn forget(self: *FastAuthCache, username: []const u8) void {
        const name = key(username) orelse return;
        self.acquire();
        defer self.release();
        for (self.entries) |*entry| if (matches(entry, &name, username.len)) wipe(entry);
    }

    pub fn clear(self: *FastAuthCache) void {
        self.acquire();
        defer self.release();
        for (self.entries) |*entry| wipe(entry);
    }

    pub fn count(self: *FastAuthCache) usize {
        self.acquire();
        defer self.release();
        var used: usize = 0;
        for (self.entries) |*entry| used += @intFromBool(entry.used);
        return used;
    }
};

/// Password logins for a session: where verifiers come from, the shared
/// fast-authentication cache, and whether the verified username must bind a
/// SQL login role (DB.bindAuthenticatedRole), as PostgreSQL role logins do.
/// `catalog` also uses catalog-stored role passwords (scram.lookupCatalog:
/// DB.roleLoginSecret) before `source`; the catalog's role generation then
/// keys the fast-authentication cache.
pub const Authentication = struct {
    source: scram.Source,
    cache: ?*FastAuthCache = null,
    bind_role: bool = false,
    catalog: bool = false,
};

/// The client's scramble for `password` (fixtures and tests).
pub fn clientScramble(password: []const u8, nonce: []const u8, out: *[32]u8) void {
    var stage1: [32]u8 = undefined;
    var stage2: [32]u8 = undefined;
    Sha256.hash(password, &stage1, .{});
    Sha256.hash(&stage1, &stage2, .{});
    var hash = Sha256.init(.{});
    hash.update(&stage2);
    hash.update(nonce);
    hash.final(out);
    for (out, stage1) |*o, s| o.* ^= s;
}

fn readLe(source: []const u8) u64 {
    var value: u64 = 0;
    for (source, 0..) |byte, index| value |= @as(u64, byte) << @intCast(index * 8);
    return value;
}

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (left != right) return false;
    return true;
}

fn terminated(source: []const u8, position: *usize) Error![]const u8 {
    const start = position.*;
    while (position.* < source.len and source[position.*] != 0) position.* += 1;
    if (position.* == source.len) return error.MalformedPacket;
    const end = position.*;
    position.* += 1;
    return source[start..end];
}

fn readLength(source: []const u8, position: *usize) Error!usize {
    if (position.* >= source.len) return error.MalformedPacket;
    const first = source[position.*];
    position.* += 1;
    if (first < 0xfb) return first;
    const bytes: usize = switch (first) {
        0xfc => 2,
        0xfd => 3,
        0xfe => 8,
        else => return error.MalformedPacket,
    };
    if (bytes > source.len - position.*) return error.MalformedPacket;
    const value = readLe(source[position.*..][0..bytes]);
    position.* += bytes;
    if (value > max_request_bytes) return error.RequestTooLarge;
    return @intCast(value);
}

const Writer = struct {
    output: []u8,
    pos: usize = 0,
    sequence: u8 = 0,

    fn bytes(self: *Writer, value: []const u8) Error!void {
        if (value.len > self.output.len - self.pos) return error.BufferTooSmall;
        @memcpy(self.output[self.pos..][0..value.len], value);
        self.pos += value.len;
    }

    fn byte(self: *Writer, value: u8) Error!void {
        if (self.pos == self.output.len) return error.BufferTooSmall;
        self.output[self.pos] = value;
        self.pos += 1;
    }

    fn number(self: *Writer, value: u64, comptime count: usize) Error!void {
        for (0..count) |index| try self.byte(@truncate(value >> @intCast(index * 8)));
    }

    fn length(self: *Writer, value: u64) Error!void {
        if (value < 0xfb) return self.byte(@intCast(value));
        if (value <= 0xffff) {
            try self.byte(0xfc);
            return self.number(value, 2);
        }
        if (value <= 0xffffff) {
            try self.byte(0xfd);
            return self.number(value, 3);
        }
        try self.byte(0xfe);
        try self.number(value, 8);
    }

    fn string(self: *Writer, value: []const u8) Error!void {
        try self.length(value.len);
        try self.bytes(value);
    }

    fn packet(self: *Writer) Error!usize {
        const start = self.pos;
        try self.number(0, 3);
        try self.byte(self.sequence);
        self.sequence +%= 1;
        return start;
    }

    fn finish(self: *Writer, start: usize) Error!void {
        const len = self.pos - start - 4;
        if (len > 0xffffff) return error.BufferTooSmall;
        for (0..3) |index| self.output[start + index] = @truncate(len >> @intCast(index * 8));
    }

    fn ok(self: *Writer, affected: usize, insert_id: u64, status: u16) Error!void {
        const start = try self.packet();
        try self.byte(0);
        try self.length(affected);
        try self.length(insert_id);
        try self.number(status, 2);
        try self.number(0, 2); // warnings
        try self.finish(start);
    }

    fn eof(self: *Writer, status: u16) Error!void {
        const start = try self.packet();
        try self.byte(0xfe);
        try self.number(0, 2); // warnings
        try self.number(status, 2);
        try self.finish(start);
    }

    fn failure(self: *Writer, code: u16, state: []const u8, message: []const u8) Error!void {
        const start = try self.packet();
        try self.byte(0xff);
        try self.number(code, 2);
        try self.byte('#');
        try self.bytes(state);
        try self.bytes(message);
        try self.finish(start);
    }

    fn decimal(self: *Writer, value: i64) Error!void {
        const magnitude: u64 = if (value < 0) @as(u64, @intCast(-(value + 1))) + 1 else @intCast(value);
        try self.decimalMagnitude(magnitude, value < 0);
    }

    fn decimalMagnitude(self: *Writer, value: anytype, negative: bool) Error!void {
        var scratch: [if (@TypeOf(value) == u64) 21 else 40]u8 = undefined;
        var position = scratch.len;
        var magnitude = value;
        while (true) {
            position -= 1;
            scratch[position] = @as(u8, @intCast(magnitude % 10)) + '0';
            magnitude /= 10;
            if (magnitude == 0) break;
        }
        if (negative) {
            position -= 1;
            scratch[position] = '-';
        }
        try self.string(scratch[position..]);
    }
};

pub fn Session(comptime DB: type) type {
    return struct {
        const Self = @This();
        const Phase = enum { handshake, switched, full };
        authenticated: bool = false,
        greeted: bool = false,
        closed: bool = false,
        /// Password authentication (null: local trust, empty passwords).
        auth: ?Authentication = null,
        nonce: [nonce_bytes]u8 = local_nonce,
        tls_offered: bool = false,
        tls: bool = false,
        phase: Phase = .handshake,
        /// The next client sequence number before authentication completes.
        sequence: u8 = 1,
        lookup: scram.Lookup = .{},
        user: [64]u8 = @splat(0),
        user_len: usize = 0,
        database_ok: bool = true,
        result: DB.Result = .{},

        /// Require caching_sha2_password logins against `auth.source`. The
        /// nonce must come from a CSPRNG, be fresh per connection and hold no
        /// zero byte. Call before begin().
        pub fn configureAuthentication(self: *Self, auth: Authentication, nonce: *const [nonce_bytes]u8) Error!void {
            if (self.greeted or self.auth != null) return error.InvalidState;
            for (nonce) |byte| if (byte == 0) return error.InvalidState;
            self.auth = auth;
            self.nonce = nonce.*;
        }

        /// Advertise CLIENT_SSL; the owner can switch to TLS on start_tls.
        pub fn offerTls(self: *Self) Error!void {
            if (self.greeted) return error.InvalidState;
            self.tls_offered = true;
        }

        fn serverCapabilities(self: *const Self) u32 {
            return if (self.tls_offered) capabilities | client_ssl else capabilities;
        }

        fn clearSecrets(self: *Self) void {
            std.crypto.secureZero(u8, std.mem.asBytes(&self.lookup));
            self.lookup = .{};
        }

        /// `self.* = .{}` without embedding the session's default image
        /// (DB.mem_init, the engine's sql.mem_init; doubles assign `.{}`).
        pub fn initInPlace(self: *Self) void {
            if (comptime @hasDecl(DB, "mem_init")) DB.mem_init.initInPlace(Self, self) else self.* = .{};
        }

        /// A conservative bound for the complete largest possible response.
        /// Provision before processing requests so successful mutations cannot
        /// subsequently fail while encoding their response.
        pub fn responseCapacity() usize {
            if (@hasDecl(DB.Result, "storageBytesFor")) return responseCapacityFor(DB.Result.default_row_capacity) catch unreachable;
            return @sizeOf(DB.Result) * 2 + 4096;
        }

        pub fn responseCapacityFor(row_capacity: usize) Error!usize {
            const bytes = if (@hasDecl(DB.Result, "storageBytesFor")) DB.Result.storageBytesFor(row_capacity) catch return error.BufferTooSmall else @sizeOf(DB.Result);
            const multiplied = @mulWithOverflow(bytes, 2);
            const total = @addWithOverflow(multiplied[0], 4096);
            if (multiplied[1] != 0 or total[1] != 0) return error.BufferTooSmall;
            return total[0];
        }

        pub fn requiredCapacity(self: *const Self) Error!usize {
            return responseCapacityFor(self.result.boundRows());
        }

        pub fn begin(self: *Self, out: []u8) Error!usize {
            if (self.greeted or self.closed) return error.InvalidState;
            var writer: Writer = .{ .output = out };
            const start = try writer.packet();
            try writer.byte(10);
            try writer.bytes("8.0.0-RAMSQL\x00");
            try writer.number(1, 4);
            try writer.bytes(self.nonce[0..8]);
            try writer.byte(0);
            const flags = self.serverCapabilities();
            try writer.number(flags & 0xffff, 2);
            try writer.byte(45); // utf8mb4_general_ci
            try writer.number(2, 2); // SERVER_STATUS_AUTOCOMMIT
            try writer.number(flags >> 16, 2);
            try writer.byte(21);
            try writer.bytes(&@as([10]u8, @splat(0)));
            try writer.bytes(self.nonce[8..]);
            try writer.byte(0);
            try writer.bytes(if (self.auth != null) caching_sha2 ++ "\x00" else "mysql_native_password\x00");
            try writer.finish(start);
            self.greeted = true;
            self.sequence = 1;
            return writer.pos;
        }

        /// The login did not complete within the server's time limit: the
        /// error MySQL documents for its connect_timeout ("Bad handshake").
        /// The session is closed; the owner sends the packet and closes the
        /// connection. The packet takes the number the client would have
        /// used next, as a server that stops waiting for it does.
        pub fn loginTimeout(self: *Self, out: []u8) Error!usize {
            if (!self.greeted or self.authenticated or self.closed) return error.InvalidState;
            var writer: Writer = .{ .output = out, .sequence = self.sequence };
            try writer.failure(1043, "08S01", "Bad handshake");
            self.closed = true;
            self.clearSecrets();
            return writer.pos;
        }

        fn status(_: *const Self, db: *DB) u16 {
            var flags: u16 = 2;
            if (@hasDecl(DB, "isAutocommit")) flags = if (db.isAutocommit()) 2 else 0;
            if (@hasDecl(DB, "transactionStatus")) {
                if (db.transactionStatus() != 'I') flags |= 1;
            }
            return flags;
        }

        const Response = struct { client: u32, user: []const u8, auth: []const u8, database: []const u8 = "", plugin: ?[]const u8 = null };

        fn parseResponse(payload: []const u8) Error!Response {
            const client: u32 = @intCast(readLe(payload[0..4]));
            var position: usize = 32;
            const user = try terminated(payload, &position);
            var auth: []const u8 = undefined;
            if (client & lenenc_auth != 0) {
                const count = try readLength(payload, &position);
                if (count > payload.len - position) return error.MalformedPacket;
                auth = payload[position..][0..count];
                position += count;
            } else if (client & secure_connection != 0) {
                if (position == payload.len) return error.MalformedPacket;
                const count: usize = payload[position];
                position += 1;
                if (count > payload.len - position) return error.MalformedPacket;
                auth = payload[position..][0..count];
                position += count;
            } else auth = try terminated(payload, &position);
            var response: Response = .{ .client = client, .user = user, .auth = auth };
            if (client & 8 != 0) response.database = try terminated(payload, &position);
            if (client & plugin_auth != 0) response.plugin = try terminated(payload, &position);
            if (client & connect_attrs != 0) {
                const count = try readLength(payload, &position);
                if (count > payload.len - position) return error.MalformedPacket;
                const end = position + count;
                while (position < end) {
                    const key = try readLength(payload[0..end], &position);
                    if (key > end - position) return error.MalformedPacket;
                    position += key;
                    const value = try readLength(payload[0..end], &position);
                    if (value > end - position) return error.MalformedPacket;
                    position += value;
                }
            }
            if (position != payload.len) return error.MalformedPacket;
            return response;
        }

        fn denied(writer: *Writer) Error!void {
            try writer.failure(1045, "28000", "Access denied for user (using password: YES)");
        }

        fn authenticate(self: *Self, db: *DB, payload: []const u8, writer: *Writer, reply: *Reply) Error!bool {
            switch (self.phase) {
                .switched => return self.verifyScramble(db, payload, writer),
                .full => return self.verifyCleartext(db, payload, writer),
                .handshake => {},
            }
            if (payload.len < 32) return error.MalformedPacket;
            const client: u32 = @intCast(readLe(payload[0..4]));
            if (client & protocol_41 == 0 or client & 0x20 != 0) {
                try writer.failure(1045, "28000", "RAMSQL requires uncompressed protocol 4.1");
                return false;
            }
            if (client & client_ssl != 0) {
                if (!self.tls_offered) {
                    try writer.failure(1045, "28000", "RAMSQL requires uncompressed protocol 4.1; TLS is unavailable");
                    return false;
                }
                if (!self.tls) {
                    // SSLRequest: the short response, then the TLS handshake.
                    if (payload.len != 32) return error.MalformedPacket;
                    reply.start_tls = true;
                    self.tls = true;
                    return true;
                }
            }
            const response = try parseResponse(payload);
            const database_ok = response.database.len == 0 or equal(response.database, "ramsql");
            const auth = self.auth orelse {
                if (response.auth.len != 0) {
                    try writer.failure(1045, "28000", "RAMSQL local trust accepts empty passwords only");
                    return false;
                }
                if (!database_ok) {
                    try writer.failure(1049, "42000", "Unknown database; use ramsql");
                    return false;
                }
                if (response.plugin) |plugin| if (plugin.len != 0 and !equal(plugin, "mysql_native_password")) {
                    try writer.failure(1251, "08004", "Only mysql_native_password with an empty password is available");
                    return false;
                };
                try writer.ok(0, 0, 2);
                self.authenticated = true;
                return true;
            };
            if (client & plugin_auth == 0) {
                try writer.failure(1251, "08004", "Client does not support authentication protocol requested by server; use caching_sha2_password");
                return false;
            }
            // An unknown database is reported only after the password.
            self.database_ok = database_ok;
            const length = @min(response.user.len, self.user.len);
            @memcpy(self.user[0..length], response.user[0..length]);
            self.user_len = length;
            if (auth.catalog) scram.lookupCatalog(db, auth.source, response.user, &self.lookup) else auth.source.lookup(response.user, &self.lookup);
            const plugin = response.plugin orelse "";
            if (!equal(plugin, caching_sha2)) {
                // AuthSwitchRequest: the client answers with a scramble.
                const start = try writer.packet();
                try writer.byte(0xfe);
                try writer.bytes(caching_sha2 ++ "\x00");
                try writer.bytes(&self.nonce);
                try writer.byte(0);
                try writer.finish(start);
                self.phase = .switched;
                return true;
            }
            return self.verifyScramble(db, response.auth, writer);
        }

        /// A verified login the role catalog refuses: CONNECT (1044),
        /// NOLOGIN (3118, a locked account), CONNECTION LIMIT (1203,
        /// max_user_connections), anything else access denied.
        fn refused(writer: *Writer, err: anyerror, user: []const u8) Error!void {
            var message: [192]u8 = undefined;
            const name = user[0..@min(user.len, 64)];
            switch (err) {
                error.InsufficientPrivilege => try writer.failure(1044, "42000", "Access denied for user to database 'ramsql'"),
                error.RoleCannotLogin => try writer.failure(3118, "HY000", std.fmt.bufPrint(&message, "Access denied for user '{s}'. Account is locked.", .{name}) catch "Access denied. Account is locked."),
                error.TooManyConnectionsForRole => try writer.failure(1203, "42000", std.fmt.bufPrint(&message, "User {s} already has more than 'max_user_connections' active connections", .{name}) catch "too many connections for role"),
                error.DatabaseConnectionsDisabled, error.TooManyConnectionsForDatabase => try writer.failure(1040, "08004", "Too many connections"),
                else => try denied(writer),
            }
        }

        fn authMoreData(writer: *Writer, code: u8) Error!void {
            const start = try writer.packet();
            try writer.byte(0x01);
            try writer.byte(code);
            try writer.finish(start);
        }

        fn verifyScramble(self: *Self, db: *DB, data: []const u8, writer: *Writer) Error!bool {
            const auth = self.auth.?;
            if (auth.cache) |cache| {
                if (cache.check(&self.lookup, &self.nonce, data)) {
                    try authMoreData(writer, 0x03); // fast_auth_success
                    return self.complete(db, writer);
                }
            }
            if (data.len == 0) {
                // An empty password: the same derivation, then refusal.
                _ = scram.verifyPassword(&self.lookup, "");
                try denied(writer);
                return false;
            }
            if (!self.tls) {
                // No RSA key exchange: the cleartext never crosses plain TCP.
                try writer.failure(1045, "28000", "Access denied: caching_sha2_password full authentication requires TLS");
                return false;
            }
            try authMoreData(writer, 0x04); // perform_full_authentication
            self.phase = .full;
            return true;
        }

        fn verifyCleartext(self: *Self, db: *DB, payload: []const u8, writer: *Writer) Error!bool {
            if (!self.tls) return error.InvalidState;
            const password = if (payload.len != 0 and payload[payload.len - 1] == 0) payload[0 .. payload.len - 1] else payload;
            if (!scram.verifyPassword(&self.lookup, password)) {
                try denied(writer);
                return false;
            }
            if (self.auth.?.cache) |cache| cache.remember(&self.lookup, password);
            return self.complete(db, writer);
        }

        fn complete(self: *Self, db: *DB, writer: *Writer) Error!bool {
            const auth = self.auth.?;
            if (!self.database_ok) {
                try writer.failure(1049, "42000", "Unknown database; use ramsql");
                return false;
            }
            if (auth.bind_role) {
                if (comptime !@hasDecl(DB, "bindAuthenticatedRole")) {
                    try denied(writer);
                    return false;
                } else {
                    db.bindAuthenticatedRole(self.lookup.verifier.identity()) catch |err| {
                        // The role was dropped or lost LOGIN: its entry goes too.
                        if (err != error.TooManyConnectionsForRole) {
                            if (auth.cache) |cache| cache.forget(self.lookup.verifier.identity());
                        }
                        try refused(writer, err, self.lookup.verifier.identity());
                        return false;
                    };
                    if (comptime @hasDecl(DB, "finalizePostgresLogin")) db.finalizePostgresLogin();
                }
            }
            try writer.ok(0, 0, 2);
            self.authenticated = true;
            self.clearSecrets();
            return true;
        }

        fn sqlError(writer: *Writer, err: anyerror) Error!void {
            const details: struct { u16, []const u8 } = switch (err) {
                error.TableNotFound => .{ 1146, "42S02" },
                error.TableExists => .{ 1050, "42S01" },
                error.ColumnNotFound => .{ 1054, "42S22" },
                error.PrimaryKeyViolation => .{ 1062, "23000" },
                error.NotNullViolation => .{ 1048, "23000" },
                error.TypeMismatch, error.IntegerOverflow => .{ 1264, "22003" },
                error.DatabaseBusy => .{ 1205, "HY000" },
                else => .{ 1064, "42000" },
            };
            try writer.failure(details[0], details[1], @errorName(err));
        }


        /// New types (NUMERIC, REAL/DOUBLE, temporal, JSON) travel as TEXT
        /// columns here: native metadata is not implemented (flag F-M).
        fn textify(db: *DB, result: *DB.Result) anyerror!void {
            if (!@hasDecl(DB.Result, "textify")) return;
            const session = if (@hasDecl(DB, "valueSession")) db.valueSession() else DB.Result.default_session;
            if (@hasDecl(DB.Result, "textifyMysql")) try result.textifyMysql(session) else try result.textify(session);
        }

        fn results(self: *Self, writer: *Writer, flags: u16) Error!void {
            const insert_id = if (@hasField(DB.Result, "mysql_insert_id")) self.result.mysql_insert_id else 0;
            if (self.result.column_count == 0) return writer.ok(self.result.affected_rows, insert_id, flags);
            var start = try writer.packet();
            try writer.length(self.result.column_count);
            try writer.finish(start);
            for (0..self.result.column_count) |column| {
                start = try writer.packet();
                try writer.string("def");
                try writer.string("ramsql");
                try writer.string(""); // table
                try writer.string(""); // original table
                try writer.string(self.result.column_names[column].slice());
                try writer.string(""); // original name
                try writer.byte(0x0c);
                const kind = self.result.column_types[column];
                try writer.number(if (kind == .numeric) 63 else 45, 2);
                try writer.number(switch (kind) {
                    .integer, .mysql_bigint_unsigned => 20,
                    .integer32 => 11,
                    .boolean => 1,
                    .date => 10,
                    .numeric => 43, // SUM(BIGINT UNSIGNED) DECIMAL(42,0) plus sign
                    else => 65535,
                }, 4);
                try writer.byte(switch (kind) {
                    .integer, .mysql_bigint_unsigned => 8,
                    .integer32 => 3,
                    .boolean => 1,
                    .date => 10,
                    .numeric => 246, // MYSQL_TYPE_NEWDECIMAL
                    .bpchar => 254,
                    else => 253,
                });
                try writer.number(if (kind == .mysql_bigint_unsigned) 0x20 else 0, 2); // UNSIGNED_FLAG
                try writer.byte(if (kind == .bpchar) 31 else 0); // decimals
                try writer.number(0, 2);
                try writer.finish(start);
            }
            try writer.eof(flags);
            for (0..self.result.row_count) |row_index| {
                start = try writer.packet();
                for (self.result.row(row_index)[0..self.result.column_count], 0..) |*cell, column| switch (cell.*) {
                    .null_value => try writer.byte(0xfb),
                    .integer => |value| try writer.decimal(value),
                    .numeric => |*value| {
                        // textify() refuses long values (TypeMismatch).
                        if (value.long) return error.InvalidState;
                        const raw = value.coef();
                        if (raw > ~@as(u128, 0)) return error.InvalidState;
                        const coefficient: u128 = @intCast(raw);
                        if (self.result.column_types[column] == .numeric) {
                            try writer.decimalMagnitude(coefficient, value.negative);
                        } else {
                            // BIGINT UNSIGNED: a non-negative u64 (RB-10).
                            if (value.negative or coefficient > ~@as(u64, 0)) return error.InvalidState;
                            try writer.decimalMagnitude(@as(u64, @intCast(coefficient)), false);
                        }
                    },
                    .boolean => |value| try writer.string(if (value) "1" else "0"),
                    .text => |*value| try writer.string(value.slice()),
                    // textify() rendered every other type as text; a cell
                    // that disagrees with its column is an engine bug, not
                    // UB (B12 wave 7, RB-10).
                    else => return error.InvalidState,
                };
                try writer.finish(start);
            }
            try writer.eof(flags);
        }

        pub fn handle(self: *Self, db: *DB, input: []const u8, out: []u8) Error!Reply {
            // MySQL BIT clients assign booleans as integer 0/1 (design §4.2).
            if (@hasField(DB, "dialect")) db.dialect = .mysql;
            if (!self.greeted or self.closed) return error.InvalidState;
            if (input.len < 4) return .{};
            const length: usize = @intCast(readLe(input[0..3]));
            if (length > max_request_bytes - 4) return error.RequestTooLarge;
            if (length > input.len - 4) return .{};
            const expected: u8 = if (self.authenticated) 0 else self.sequence;
            if (input[3] != expected) return error.InvalidSequence;
            if (out.len < try self.requiredCapacity()) return error.BufferTooSmall;
            var writer: Writer = .{ .output = out, .sequence = expected +% 1 };
            const payload = input[4..][0..length];
            var reply: Reply = .{ .consumed = length + 4 };
            if (!self.authenticated) {
                reply.close = !try self.authenticate(db, payload, &writer, &reply);
                self.sequence = writer.sequence;
                if (reply.close) self.clearSecrets();
            } else {
                if (payload.len == 0) return error.MalformedPacket;
                switch (payload[0]) {
                    1 => {
                        if (payload.len != 1) return error.MalformedPacket;
                        reply.close = true;
                    },
                    2 => {
                        if (equal(payload[1..], "ramsql")) try writer.ok(0, 0, self.status(db)) else try writer.failure(1049, "42000", "Unknown database; use ramsql");
                    },
                    3 => {
                        if (db.execute(payload[1..], &self.result)) |_| {
                            if (textify(db, &self.result)) |_| {
                                try self.results(&writer, self.status(db));
                            } else |err| try sqlError(&writer, err);
                        } else |err| {
                            // A parked statement: nothing consumed or written;
                            // the caller re-delivers the same packet later.
                            const any: anyerror = err;
                            if (any == error.WouldBlock) return .{ .blocked = true };
                            try sqlError(&writer, err);
                        }
                    },
                    14 => {
                        if (payload.len != 1) return error.MalformedPacket;
                        try writer.ok(0, 0, self.status(db));
                    },
                    else => try writer.failure(1047, "08S01", "Unsupported MySQL command"),
                }
            }
            reply.written = writer.pos;
            self.closed = reply.close;
            return reply;
        }
    };
}
