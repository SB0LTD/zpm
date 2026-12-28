//! Allocation-free MySQL protocol 10 / protocol 4.1 endpoint.
//!
//! The owner supplies input/output storage and a serialized database adapter.
//! Without configureAuthentication the endpoint is local trust: empty
//! passwords only (mysql_native_password or caching_sha2_password). With it, logins use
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
//!
//! Commands: COM_QUERY with multi-statements, the binary prepared statement
//! commands with long data and read-only cursors, COM_INIT_DB, COM_PING,
//! COM_FIELD_LIST, COM_STATISTICS, COM_PROCESS_KILL, COM_CHANGE_USER,
//! COM_RESET_CONNECTION, COM_SET_OPTION and COM_QUIT. Compression, LOAD DATA
//! LOCAL and replication are not supported.
//!
//! A response larger than the output buffer, and each statement of a
//! multi-statement, is written over several handle() calls: a reply with
//! bytes written and nothing consumed asks for the same packet again once
//! the bytes are sent (continuingResponse()).
//!
//! The parts: mysql_packet.sig (framing), mysql_values.sig (character sets,
//! parameters, statement scanning), mysql_statements.sig (prepared statement
//! storage), mysql_variables.sig (connection-level statements) and
//! mysql_errors.sig (error numbers).
//! Source: dev.mysql.com/doc/dev/mysql-server/latest/PAGE_PROTOCOL.html.
const std = @import("std");
const scram = @import("scram");
const P = @import("mysql_packet.sig");
const V = @import("mysql_values.sig");
const S = @import("mysql_statements.sig");
const Vars = @import("mysql_variables.sig");
const Parameters = @import("mysql_parameters.sig");
const Errors = @import("mysql_errors.sig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_request_bytes = P.max_request_bytes;
/// `blocked`: the statement is parked on a lock (consumed = written = 0);
/// re-deliver the same bytes when the store reports progress.
/// `start_tls`: send the `written` plaintext bytes, then switch the socket to
/// TLS before delivering any further input (MySQL SSLRequest).
pub const Reply = struct { consumed: usize = 0, written: usize = 0, close: bool = false, blocked: bool = false, start_tls: bool = false };
pub const Error = P.Error;

/// Drivers choose features by this number (Connector/J: transaction_isolation
/// and performance_schema from 8.0.3; SQLAlchemy: window functions, CTEs and
/// CHECK constraints from 8.0.16). Django 6.1 refuses anything before 8.4,
/// MySQL's long-term release.
pub const server_version = "8.4.0-RAMSQL";

const Writer = P.Writer;
const readLe = P.readLe;
const equal = P.equal;
const terminated = P.terminated;
const readLength = P.readLength;
const protocol_41 = P.protocol_41;
const secure_connection = P.secure_connection;
const plugin_auth = P.plugin_auth;
const connect_attrs = P.connect_attrs;
const lenenc_auth = P.lenenc_auth;
const client_ssl = P.client_ssl;
const capabilities: u32 = P.long_password | P.found_rows | P.long_flag | P.connect_with_db | protocol_41 | P.interactive | P.transactions |
    secure_connection | P.multi_statements | P.multi_results | P.ps_multi_results | plugin_auth | connect_attrs | lenenc_auth |
    P.session_track | P.deprecate_eof;
pub const nonce_bytes = 20;
const caching_sha2 = "caching_sha2_password";
const local_nonce = "RAMSQL01RAMSQLLOCAL1".*;
const only_database = "ramsql";

/// What a session asks of the server around it (configureConnection).
pub const Control = struct {
    context: *anyopaque,
    /// KILL: `user` is the asking session's login name.
    kill: *const fn (context: *anyopaque, id: u64, query_only: bool, user: []const u8) KillResult,
    /// COM_STATISTICS's one line, written into `out`.
    statistics: *const fn (context: *anyopaque, out: []u8) []const u8,
    /// A fresh nonce without zero bytes for COM_CHANGE_USER; false: none.
    nonce: *const fn (context: *anyopaque, out: *[nonce_bytes]u8) bool,
};
pub const KillResult = enum { killed, unknown, denied };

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
        /// The connection id: the handshake's thread id, CONNECTION_ID()
        /// and what KILL names.
        id: u32 = 1,
        control: ?Control = null,
        /// Capabilities both sides have.
        client: u32 = 0,
        initial_charsets: Vars.Charsets = .{},
        charsets: Vars.Charsets = .{},
        /// CLIENT_MULTI_STATEMENTS or COM_SET_OPTION.
        multi: bool = false,
        /// The running statement ended with an error.
        failed: bool = false,
        /// KILL of this connection by itself.
        quit: bool = false,
        /// COM_CHANGE_USER is authenticating.
        changing: bool = false,
        diagnostic: Diagnostic = .{},
        response: Response = .{},
        /// The next packet number of an answer in several replies.
        out_sequence: u8 = 0,
        /// Where the next statement of a multi-statement starts.
        batch: usize = 0,
        batching: bool = false,
        query_latin1: bool = false,
        /// Length of EXECUTE's text in `statements.sql`.
        rendered: usize = 0,
        /// Whether the engine's strings have backslash escapes (backslash()).
        escapes: ?bool = null,
        drain: Drain = .{},
        tracked: [256]u8 = undefined,
        tracked_len: usize = 0,
        scratch: [1024]u8 = undefined,
        scratch_len: usize = 0,
        wires: [max_columns]Wire = undefined,
        origins: [max_columns]Origin = undefined,
        origin_count: usize = 0,
        origin_names: [16384]u8 = undefined,
        origin_bytes: usize = 0,
        statements: S.Store = .{},

        /// The last statement's error, for SHOW WARNINGS.
        const Diagnostic = struct { code: u16 = 0, message: Errors.Message = .{} };

        /// The server around the session: its connection id, KILL and
        /// COM_STATISTICS. Call before begin().
        pub fn configureConnection(self: *Self, id: u32, control: Control) Error!void {
            if (self.greeted) return error.InvalidState;
            self.id = id;
            self.control = control;
        }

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
            try writer.bytes(server_version ++ "\x00");
            try writer.number(self.id, 4);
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

        const Login = struct { client: u32, collation: u16 = 0, user: []const u8, auth: []const u8, database: []const u8 = "", plugin: ?[]const u8 = null };

        /// Connection attributes (program_name, _client_version, ...): pairs
        /// of strings, checked and not kept.
        fn skipAttributes(payload: []const u8, position: *usize) Error!void {
            const count = try readLength(payload, position);
            if (count > payload.len - position.*) return error.MalformedPacket;
            const end = position.* + count;
            while (position.* < end) {
                for (0..2) |_| _ = try P.take(payload[0..end], position, try readLength(payload[0..end], position));
            }
        }

        fn parseResponse(payload: []const u8) Error!Login {
            const client: u32 = @intCast(readLe(payload[0..4]));
            var position: usize = 32;
            const user = try terminated(payload, &position);
            var auth: []const u8 = undefined;
            if ((client & lenenc_auth) != 0) {
                const count = try readLength(payload, &position);
                if (count > payload.len - position) return error.MalformedPacket;
                auth = payload[position..][0..count];
                position += count;
            } else if ((client & secure_connection) != 0) {
                if (position == payload.len) return error.MalformedPacket;
                const count: usize = payload[position];
                position += 1;
                if (count > payload.len - position) return error.MalformedPacket;
                auth = payload[position..][0..count];
                position += count;
            } else auth = try terminated(payload, &position);
            var response: Login = .{ .client = client, .collation = payload[8], .user = user, .auth = auth };
            if ((client & P.connect_with_db) != 0) response.database = try terminated(payload, &position);
            if ((client & plugin_auth) != 0) response.plugin = try terminated(payload, &position);
            if ((client & connect_attrs) != 0) try skipAttributes(payload, &position);
            if (position != payload.len) return error.MalformedPacket;
            return response;
        }

        /// COM_CHANGE_USER's body: a login without the capabilities.
        fn parseChange(client: u32, payload: []const u8) Error!Login {
            var position: usize = 0;
            var response: Login = .{ .client = client, .user = try terminated(payload, &position), .auth = "" };
            const count: usize = (try P.take(payload, &position, 1))[0];
            response.auth = try P.take(payload, &position, count);
            response.database = try terminated(payload, &position);
            if (position == payload.len) return response;
            response.collation = @intCast(readLe(try P.take(payload, &position, 2)));
            if (position == payload.len) return response;
            if ((client & plugin_auth) != 0) response.plugin = try terminated(payload, &position);
            if ((client & connect_attrs) != 0 and position != payload.len) try skipAttributes(payload, &position);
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
            if ((client & protocol_41) == 0 or (client & P.compress) != 0) {
                try writer.failure(1045, "28000", "RAMSQL requires uncompressed protocol 4.1");
                return false;
            }
            if ((client & client_ssl) != 0) {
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
            self.client = client & self.serverCapabilities();
            self.multi = (client & P.multi_statements) != 0;
            return self.login(db, &response, writer);
        }

        /// A fresh login over the open connection. False closes it, as
        /// MySQL does for a refused COM_CHANGE_USER.
        fn changeUser(self: *Self, db: *DB, payload: []const u8, writer: *Writer) Error!bool {
            const response = try parseChange(self.client, payload);
            self.resetState(db);
            db.disconnect();
            if (self.auth != null) {
                const control = self.control orelse {
                    try denied(writer);
                    return false;
                };
                if (!control.nonce(control.context, &self.nonce)) {
                    try denied(writer);
                    return false;
                }
            }
            self.changing = true;
            const accepted = try self.login(db, &response, writer);
            self.sequence = writer.sequence;
            if (!accepted) self.clearSecrets();
            return accepted;
        }

        fn login(self: *Self, db: *DB, response: *const Login, writer: *Writer) Error!bool {
            // A character set this server cannot convert would store and
            // show wrong text.
            const collation = V.collationById(response.collation) orelse {
                try writer.failure(Errors.unknown_character_set.code, Errors.unknown_character_set.state, "Unknown character set; use utf8mb4, utf8mb3, latin1, ascii or binary");
                return false;
            };
            self.initial_charsets = .all(collation);
            self.charsets = self.initial_charsets;
            const length = @min(response.user.len, self.user.len);
            @memcpy(self.user[0..length], response.user[0..length]);
            self.user_len = length;
            const database_ok = response.database.len == 0 or useDatabase(db, response.database);
            const auth = self.auth orelse {
                // libmysqlclient's caching_sha2_password sends an empty
                // password as one zero byte.
                if (response.auth.len != 0 and !equal(response.auth, "\x00")) {
                    try writer.failure(1045, "28000", "RAMSQL local trust accepts empty passwords only");
                    return false;
                }
                if (!database_ok) {
                    try writer.failure(1049, "42000", "Unknown database; use ramsql");
                    return false;
                }
                if (response.plugin) |plugin| if (plugin.len != 0 and !equal(plugin, "mysql_native_password") and !equal(plugin, caching_sha2)) {
                    try writer.failure(1251, "08004", "Only mysql_native_password and caching_sha2_password with an empty password are available");
                    return false;
                };
                try self.welcome(db, writer);
                return true;
            };
            if ((response.client & plugin_auth) == 0) {
                try writer.failure(1251, "08004", "Client does not support authentication protocol requested by server; use caching_sha2_password");
                return false;
            }
            // An unknown database is reported only after the password.
            self.database_ok = database_ok;
            if (auth.catalog) scram.lookupCatalog(db, auth.source, response.user, &self.lookup) else auth.source.lookup(response.user, &self.lookup);
            const plugin = response.plugin orelse "";
            // COM_CHANGE_USER scrambled the previous nonce.
            if (self.changing or !equal(plugin, caching_sha2)) {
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
            try self.welcome(db, writer);
            self.clearSecrets();
            return true;
        }

        /// The login is accepted.
        fn welcome(self: *Self, db: *DB, writer: *Writer) Error!void {
            self.authenticated = true;
            self.changing = false;
            self.phase = .handshake;
            if (comptime @hasDecl(DB, "setBackendPid")) db.setBackendPid(self.id);
            _ = self.backslash(db);
            if (comptime engine_dialect) db.mysql_found_rows = (self.client & P.found_rows) != 0;
            self.shareCharsets(db);
            try self.ok(db, writer, 0, 0, "", 0);
        }

        // ---- errors and diagnostics ----------------------------------------

        /// Ends the command with an ERR packet and keeps the error for
        /// SHOW WARNINGS.
        fn refuse(self: *Self, w: *Writer, entry: Errors.Entry, message: []const u8) Error!void {
            self.failed = true;
            self.diagnostic = .{ .code = entry.code };
            self.diagnostic.message.add(message);
            try w.failure(entry.code, entry.state, self.diagnostic.message.slice());
        }

        fn refuseNamed(self: *Self, w: *Writer, entry: Errors.Entry, name: []const u8) Error!void {
            var message: Errors.Message = .{};
            message.add(entry.text);
            message.add(": '");
            message.add(name);
            message.add("'");
            try self.refuse(w, entry, message.slice());
        }

        fn fail(self: *Self, db: *DB, w: *Writer, err: anyerror) Error!void {
            const entry: Errors.Entry = switch (err) {
                error.ResponseRowTooLarge, error.BufferTooSmall => Errors.response_too_large,
                error.MalformedPacket => Errors.wrong_arguments,
                error.RequestTooLarge => Errors.packet_too_large,
                else => {
                    const report = errorReport(db, err);
                    var message: Errors.Message = .{};
                    var number = Errors.resolve(err, report);
                    const own = if (comptime engine_dialect) (if (report) |record| DB.mysqlErrorNumber(err, record.text(.message)) else null) else null;
                    if (comptime engine_dialect) if (own) |found| {
                        // The engine's MySQL layer wrote MySQL's own message.
                        number.code = found.code;
                        number.state = found.state;
                        message.add(report.?.text(.message));
                    };
                    if (own == null) Errors.describe(&message, err, only_database, report);
                    if (comptime engine_dialect) db.mysqlDiagnostic(number.code, message.slice());
                    return self.refuse(w, number, message.slice());
                },
            };
            try self.refuse(w, entry, entry.text);
        }

        const NoReport = struct {
            pub fn text(_: *const NoReport, _: anytype) []const u8 {
                return "";
            }
            pub fn sqlstate(_: *const NoReport) ?[]const u8 {
                return null;
            }
        };
        const has_reports = @hasDecl(DB, "errorReport") and DB.ErrorReport != void;
        const Report = if (has_reports) DB.ErrorReport else NoReport;

        fn errorReport(db: *DB, err: anyerror) ?*const Report {
            if (comptime !has_reports) return null;
            return db.errorReport(err);
        }

        fn warningCount(self: *const Self, db: *DB) u16 {
            if (comptime engine_dialect) if (!self.failed) return db.mysqlWarningCount();
            return 0;
        }

        // ---- OK packets and metadata ---------------------------------------

        fn ok(self: *Self, db: *DB, w: *Writer, rows: u64, insert_id: u64, info: []const u8, extra: u16) Error!void {
            const start = try w.packet();
            try w.byte(0);
            try self.okBody(db, w, rows, insert_id, info, extra);
            try w.finish(start);
        }

        fn okBody(self: *Self, db: *DB, w: *Writer, rows: u64, insert_id: u64, info: []const u8, extra: u16) Error!void {
            const tracked = self.tracked[0..self.tracked_len];
            self.tracked_len = 0;
            try w.length(rows);
            try w.length(insert_id);
            try w.number(self.status(db) | extra | (if (tracked.len != 0) P.status_session_state_changed else 0), 2);
            try w.number(self.warningCount(db), 2);
            // With its length, whatever the protocol's description says:
            // libmysqlclient and Connector/J read one.
            if ((self.client & P.session_track) == 0) return if (info.len != 0) w.string(info);
            if (info.len == 0 and tracked.len == 0) return;
            try w.string(info);
            if (tracked.len != 0) try w.string(tracked);
        }

        /// The packet after column definitions and after the last row: EOF,
        /// or OK with an 0xfe header for a CLIENT_DEPRECATE_EOF client.
        fn terminator(self: *Self, db: *DB, w: *Writer, extra: u16) Error!void {
            const start = try w.packet();
            try w.byte(0xfe);
            if ((self.client & P.deprecate_eof) != 0) {
                try self.okBody(db, w, 0, 0, "", extra);
            } else {
                try w.number(self.warningCount(db), 2);
                try w.number(self.status(db) | extra, 2);
            }
            try w.finish(start);
        }

        /// The EOF packet between definitions and rows, which a
        /// CLIENT_DEPRECATE_EOF client does without.
        fn definitionsEnd(self: *Self, db: *DB, w: *Writer, extra: u16) Error!void {
            if ((self.client & P.deprecate_eof) == 0) try self.terminator(db, w, extra);
        }

        /// Session state for the next OK packet (CLIENT_SESSION_TRACK):
        /// kind 0 is a system variable with its new value, 1 the database.
        fn track(self: *Self, kind: u8, name: []const u8, value: []const u8) void {
            if ((self.client & P.session_track) == 0) return;
            const size = name.len + value.len + @as(usize, if (kind == 0) 2 else 1);
            if (size > 0xfa or size + 2 > self.tracked.len - self.tracked_len) return;
            var w: Writer = .{ .output = &self.tracked, .pos = self.tracked_len };
            w.byte(kind) catch return;
            w.length(size) catch return;
            if (kind == 0) w.string(name) catch return;
            w.string(value) catch return;
            self.tracked_len = w.pos;
        }

        fn trackCharsets(self: *Self) void {
            self.track(0, "character_set_client", self.charsets.client.name());
            self.track(0, "character_set_connection", self.charsets.connection.charset.name());
            self.track(0, "character_set_results", if (self.charsets.results) |results| results.charset.name() else "");
        }

        const Definition = struct {
            table: []const u8 = "",
            org_table: []const u8 = "",
            name: []const u8,
            org_name: []const u8 = "",
            wire: Wire = .{},
        };

        fn definition(w: *Writer, column: Definition, with_default: bool) Error!void {
            const start = try w.packet();
            try w.string("def");
            try w.string(if (column.org_table.len != 0) only_database else "");
            try w.text(column.table);
            try w.text(column.org_table);
            try w.text(column.name);
            try w.text(column.org_name);
            try w.byte(0x0c);
            try w.number(column.wire.charset, 2);
            try w.number(column.wire.length, 4);
            try w.byte(column.wire.kind);
            try w.number(column.wire.flags, 2);
            try w.byte(column.wire.decimals);
            try w.number(0, 2);
            // COM_FIELD_LIST adds the column's default; NULL when the
            // definition has none this layer can print.
            if (with_default) try w.byte(0xfb);
            try w.finish(start);
        }

        const flag_not_null: u16 = 1;
        const flag_primary: u16 = 2;
        const flag_unique: u16 = 4;
        const flag_multiple: u16 = 8;
        const flag_blob: u16 = 16;
        const flag_unsigned: u16 = 32;
        const flag_binary: u16 = 128;
        const flag_enum: u16 = 256;
        const flag_auto_increment: u16 = 512;
        const flag_set: u16 = 2048;
        const flag_no_default: u16 = 4096;
        const flag_part_key: u16 = 0x4000;

        /// How a column travels: its definition, and the form of its cells.
        const Wire = struct {
            kind: u8 = V.kind_var_string,
            charset: u16 = V.binary_collation,
            length: u32 = 65535,
            flags: u16 = 0,
            decimals: u8 = 0,
            /// Bytes of a binary-protocol integer (0: not an integer).
            integer: u8 = 0,
            /// The value's text ends in padding MySQL does not send.
            padded: bool = false,
        };

        /// Where a column comes from (DB.columnOrigins): names in
        /// `origin_names`, one after the other.
        const Origin = struct { start: u16 = 0, alias: u8 = 0, table: u8 = 0, column: u8 = 0, flags: u16 = 0, shape: Shape = .{} };

        /// What a MySQL type name adds to the engine's type (kind 0: nothing).
        const Shape = struct { kind: u8 = 0, length: u32 = 0, integer: u8 = 0, flags: u16 = 0 };
        const shapes = [_]struct { []const u8, Shape }{
            .{ "tinyint(1)", .{ .kind = V.kind_tiny, .length = 1, .integer = 1 } },
            .{ "tinyint unsigned", .{ .kind = V.kind_tiny, .length = 3, .integer = 1, .flags = flag_unsigned } },
            .{ "tinyint", .{ .kind = V.kind_tiny, .length = 4, .integer = 1 } },
            .{ "smallint unsigned", .{ .kind = V.kind_short, .length = 5, .integer = 2, .flags = flag_unsigned } },
            .{ "mediumint unsigned", .{ .kind = V.kind_int24, .length = 8, .integer = 4, .flags = flag_unsigned } },
            .{ "mediumint", .{ .kind = V.kind_int24, .length = 9, .integer = 4 } },
            .{ "int unsigned", .{ .kind = V.kind_long, .length = 10, .integer = 4, .flags = flag_unsigned } },
            .{ "bigint unsigned", .{ .kind = V.kind_longlong, .length = 20, .integer = 8, .flags = flag_unsigned } },
            .{ "year", .{ .kind = V.kind_year, .length = 4, .integer = 2, .flags = flag_unsigned } },
        };

        fn shapeOf(name: []const u8) Shape {
            for (&shapes) |*entry| if (std.mem.startsWith(u8, name, entry[0])) return entry[1];
            if (std.mem.startsWith(u8, name, "enum")) return .{ .flags = flag_enum };
            if (std.mem.startsWith(u8, name, "set")) return .{ .flags = flag_set };
            return if (std.mem.indexOf(u8, name, " unsigned") != null) .{ .flags = flag_unsigned } else .{};
        }

        const DataType = @typeInfo(@FieldType(DB.Result, "column_types")).array.child;
        const max_columns = @typeInfo(@FieldType(DB.Result, "column_types")).array.len;
        const ValueIo = DB.Result.ValueIo;
        const Temporal = ValueIo.Temporal;
        const Cell = ValueIo.Cell;

        /// The base columns of the SELECT about to run. A statement without
        /// a table is not asked about.
        fn originate(self: *Self, db: *DB, source: []const u8) void {
            self.origin_count = 0;
            self.origin_bytes = 0;
            if (comptime @hasDecl(DB, "columnOrigins")) {
                if (std.ascii.findIgnoreCase(source, "from") == null) return;
                var asked: Asked = .{ .session = self, .db = db };
                db.columnOrigins(source, &asked, takeOrigin);
            }
        }

        const Asked = struct { session: *Self, db: *DB };

        fn takeOrigin(asked: *Asked, column: usize, origin: anytype) void {
            const self = asked.session;
            if (column >= max_columns) return;
            // Columns arrive in order; one without an origin has an empty one.
            while (self.origin_count <= column) : (self.origin_count += 1) self.origins[self.origin_count] = .{};
            const from = origin orelse return;
            const alias = from.alias.slice();
            const table = from.table.slice();
            const name = from.column.name.slice();
            const total = alias.len + table.len + name.len;
            if (alias.len > 255 or table.len > 255 or name.len > 255 or total > self.origin_names.len - self.origin_bytes) return;
            var flags: u16 = 0;
            if (from.not_null) flags |= flag_not_null;
            if (from.primary) flags |= flag_primary | flag_part_key;
            if (from.unique) flags |= flag_unique | flag_part_key;
            if (from.multiple) flags |= flag_multiple | flag_part_key;
            const kind = from.column.default_kind;
            if (kind == .mysql_auto_increment or kind == .identity_by_default or kind == .identity_always) flags |= flag_auto_increment;
            if (from.not_null and kind == .none) flags |= flag_no_default;
            self.origins[column] = .{ .start = @intCast(self.origin_bytes), .alias = @intCast(alias.len), .table = @intCast(table.len), .column = @intCast(name.len), .flags = flags };
            if (comptime engine_dialect) self.origins[column].shape = shapeOf(asked.db.mysqlTypeName(from.column.domain));
            for ([_][]const u8{ alias, table, name }) |part| {
                @memcpy(self.origin_names[self.origin_bytes..][0..part.len], part);
                self.origin_bytes += part.len;
            }
        }

        /// The definition of one output column of `result`.
        fn describeColumn(self: *Self, column: usize) Definition {
            var out: Definition = .{ .name = self.result.column_names[column].slice() };
            var base = false;
            var flags: u16 = 0;
            if (column < self.origin_count) {
                const origin = &self.origins[column];
                if (origin.column != 0) {
                    base = true;
                    flags = origin.flags;
                    const names = self.origin_names[origin.start..];
                    out.table = names[0..origin.alias];
                    out.org_table = names[origin.alias..][0..origin.table];
                    out.org_name = names[@as(usize, origin.alias) + origin.table ..][0..origin.column];
                }
            }
            out.wire = self.wireType(column, base);
            out.wire.flags |= flags;
            if (column < self.origin_count) {
                const shape = &self.origins[column].shape;
                out.wire.flags |= shape.flags;
                if (shape.flags & (flag_enum | flag_set) != 0) out.wire.kind = V.kind_string;
                if (shape.kind != 0) {
                    out.wire.kind = shape.kind;
                    out.wire.length = shape.length;
                    out.wire.integer = shape.integer;
                    out.wire.decimals = 0;
                }
            }
            return out;
        }

        fn wireType(self: *const Self, column: usize, base: bool) Wire {
            const result = &self.result;
            const kind: DataType = result.column_types[column];
            const typmod = result.column_typmods[column];
            const results = self.charsets.results orelse self.charsets.connection;
            const width: u32 = switch (results.charset) {
                .utf8mb4 => 4,
                .utf8mb3 => 3,
                .latin1, .ascii, .binary => 1,
            };
            // Text: what every type without a MySQL counterpart prints as.
            var out: Wire = .{ .charset = results.id };
            if (result.nominalColumnType(column)) |nominal| if (nominal.representation != .scalar) return out;
            const number: Wire = .{ .flags = flag_binary };
            switch (kind) {
                .integer => {
                    out = number;
                    out.kind = V.kind_longlong;
                    out.length = 20;
                    out.integer = 8;
                },
                .mysql_bigint_unsigned => {
                    out = number;
                    out.kind = V.kind_longlong;
                    out.length = 20;
                    out.flags |= flag_unsigned;
                    out.integer = 8;
                },
                .integer32 => {
                    out = number;
                    out.kind = V.kind_long;
                    out.length = 11;
                    out.integer = 4;
                },
                .smallint => {
                    out = number;
                    out.kind = V.kind_short;
                    out.length = 6;
                    out.integer = 2;
                },
                .boolean => {
                    out = number;
                    out.kind = V.kind_tiny;
                    out.length = 1;
                    out.integer = 1;
                },
                .oid => {
                    out = number;
                    out.kind = V.kind_long;
                    out.length = 10;
                    out.flags |= flag_unsigned;
                    out.integer = 4;
                },
                .real => {
                    out = number;
                    out.kind = V.kind_float;
                    out.length = 12;
                    out.decimals = 31;
                },
                .double => {
                    out = number;
                    out.kind = V.kind_double;
                    out.length = 22;
                    out.decimals = 31;
                },
                .numeric => {
                    out = number;
                    out.kind = V.kind_newdecimal;
                    if (typmod >= 4) {
                        const precision: u32 = @intCast((typmod - 4) >> 16);
                        const scale: u32 = @intCast((typmod - 4) & 0x7ff);
                        out.length = precision + 1 + @as(u32, @intFromBool(scale != 0));
                        out.decimals = @intCast(@min(scale, 30));
                    } else if (typmod == unsigned_sum_typmod) {
                        out.length = 43; // DECIMAL(42,0) and its sign
                    } else {
                        // An expression: the widest scale of the rows at hand.
                        out.length = 67;
                        out.decimals = self.widestScale(column);
                    }
                },
                .date => {
                    out = number;
                    out.kind = V.kind_date;
                    out.length = 10;
                },
                .timestamp, .timestamptz => {
                    out = number;
                    out.kind = if (kind == .timestamp) V.kind_datetime else V.kind_timestamp;
                    out.decimals = fraction(typmod);
                    out.length = 19 + @as(u32, if (out.decimals != 0) out.decimals + 1 else 0);
                },
                .time => {
                    out = number;
                    out.kind = V.kind_time;
                    out.decimals = fraction(typmod);
                    out.length = 10 + @as(u32, if (out.decimals != 0) out.decimals + 1 else 0);
                },
                .bytea => {
                    out = .{ .kind = V.kind_blob, .length = 0xffffffff, .flags = flag_blob | flag_binary };
                },
                .json, .jsonb => {
                    out = .{ .kind = V.kind_json, .length = 0xffffffff, .flags = flag_blob | flag_binary };
                },
                .bit => {
                    // BIT(n) up to MySQL's 64 bits; a longer one is text.
                    if (typmod > 0 and typmod <= 64) out = .{ .kind = V.kind_bit, .length = @intCast(typmod), .flags = flag_unsigned };
                },
                .varchar => {
                    if (typmod >= 4) out.length = @as(u32, @intCast(typmod - 4)) *| width;
                },
                .bpchar => {
                    out.kind = V.kind_string;
                    if (typmod == date_text_typmod) {
                        out.decimals = 31;
                    } else {
                        out.padded = true;
                        if (typmod >= 4) out.length = @as(u32, @intCast(typmod - 4)) *| width;
                    }
                },
                .uuid => {
                    out.kind = V.kind_string;
                    out.length = 36 * width;
                },
                .enum_value => {
                    out.kind = V.kind_string;
                    out.flags = flag_enum;
                },
                .text => if (base) {
                    out.kind = V.kind_blob;
                    out.length = 0xffffffff;
                    out.flags = flag_blob;
                },
                else => {},
            }
            return out;
        }

        /// types.ast.mysql_unsigned_sum_typmod and mysql_date_text_typmod:
        /// SUM of BIGINT UNSIGNED, and DATE_ADD of a string.
        const unsigned_sum_typmod = -7;
        const date_text_typmod = -4;

        /// Fractional digits of a TIME or TIMESTAMP column: 6 when undeclared.
        fn fraction(typmod: i32) u8 {
            return if (typmod >= 0 and typmod <= 6) @intCast(typmod) else 6;
        }

        fn widestScale(self: *const Self, column: usize) u8 {
            // Rows of a stream are not here yet.
            if (self.result.row_count == 0) return 30;
            var widest: u16 = 0;
            for (0..self.result.row_count) |row_index| {
                const cell = &self.result.row(row_index)[column];
                if (cell.* == .numeric) widest = @max(widest, cell.numeric.dscale);
            }
            return @intCast(@min(widest, 30));
        }

        /// The column count and definitions of `result`; the cells' forms
        /// are kept for its rows.
        fn definitions(self: *Self, w: *Writer) Error!void {
            const start = try w.packet();
            try w.length(self.result.column_count);
            try w.finish(start);
            try self.definitionList(w);
        }

        fn definitionList(self: *Self, w: *Writer) Error!void {
            for (0..self.result.column_count) |column| {
                const described = self.describeColumn(column);
                self.wires[column] = described.wire;
                try definition(w, described, false);
            }
        }

        // ---- rows ----------------------------------------------------------

        /// Room kept free after rows for the packet that ends them.
        const ending_room = 1024;

        /// Writes row `index` of `result` as one packet.
        fn writeRow(self: *Self, session: *const ValueIo.SessionValues, w: *Writer, index: usize) anyerror!void {
            const count = self.result.column_count;
            const cells = self.result.row(index)[0..count];
            const start = try w.packet();
            if (self.response.binary) {
                try w.byte(0);
                const bitmap = w.pos;
                for (0..(count + 9) / 8) |_| try w.byte(0);
                for (cells, 0..) |*cell, column| {
                    if (cell.* == .null_value) {
                        w.output[bitmap + (column + 2) / 8] |= @as(u8, 1) << @intCast((column + 2) % 8);
                    } else try self.binaryCell(w, column, cell, session);
                }
            } else for (cells, 0..) |*cell, column| {
                if (cell.* == .null_value) try w.byte(0xfb) else try self.textCell(w, column, cell, session);
            }
            try w.finish(start);
        }

        fn binaryCell(self: *Self, w: *Writer, column: usize, cell: *const Cell, session: *const ValueIo.SessionValues) anyerror!void {
            const wire = &self.wires[column];
            if (wire.integer != 0) {
                const value: u64 = switch (cell.*) {
                    .integer => |signed| @bitCast(signed),
                    .boolean => |set| @intFromBool(set),
                    .numeric => |*unsigned| try unsignedValue(unsigned),
                    else => return error.InvalidState,
                };
                return switch (wire.integer) {
                    1 => w.number(value, 1),
                    2 => w.number(value, 2),
                    4 => w.number(value, 4),
                    else => w.number(value, 8),
                };
            }
            switch (cell.*) {
                .float4 => |value| {
                    if (!std.math.isFinite(value)) return error.NumericValueOutOfRange;
                    try w.number(@as(u32, @bitCast(value)), 4);
                },
                .float8 => |value| {
                    if (!std.math.isFinite(value)) return error.NumericValueOutOfRange;
                    try w.number(@as(u64, @bitCast(value)), 8);
                },
                .date, .timestamp, .timestamptz => {
                    const moment = try momentOf(cell, session);
                    const size: u8 = if (moment.microsecond != 0) 11 else if (moment.hour != 0 or moment.minute != 0 or moment.second != 0) 7 else 4;
                    try w.byte(size);
                    try w.number(@intCast(moment.year), 2);
                    try w.byte(moment.month);
                    try w.byte(moment.day);
                    if (size == 4) return;
                    try w.byte(moment.hour);
                    try w.byte(moment.minute);
                    try w.byte(moment.second);
                    if (size == 11) try w.number(moment.microsecond, 4);
                },
                .time => |value| {
                    var moment: V.Moment = .{};
                    moment.setTime(@intCast(value));
                    if (value == 0) return w.byte(0);
                    const size: u8 = if (moment.microsecond != 0) 12 else 8;
                    try w.byte(size);
                    try w.byte(0); // not negative
                    try w.number(moment.hour / 24, 4);
                    try w.byte(moment.hour % 24);
                    try w.byte(moment.minute);
                    try w.byte(moment.second);
                    if (size == 12) try w.number(moment.microsecond, 4);
                },
                else => try self.textCell(w, column, cell, session),
            }
        }

        fn textCell(self: *Self, w: *Writer, column: usize, cell: *const Cell, session: *const ValueIo.SessionValues) anyerror!void {
            const wire = &self.wires[column];
            var buffer: [32]u8 = undefined;
            switch (cell.*) {
                .integer => |value| if (wire.integer != 0) return w.string(try std.fmt.bufPrint(&buffer, "{d}", .{value})),
                .boolean => |value| return w.string(if (value) "1" else "0"),
                .numeric => |*value| {
                    if (wire.integer != 0) return w.string(try std.fmt.bufPrint(&buffer, "{d}", .{try unsignedValue(value)}));
                    // MySQL has no NaN and no infinity.
                    if (value.special != .finite) return error.NumericValueOutOfRange;
                },
                .float4 => |value| if (!std.math.isFinite(value)) return error.NumericValueOutOfRange,
                .float8 => |value| if (!std.math.isFinite(value)) return error.NumericValueOutOfRange,
                .text => |*value| return w.text(value.slice()),
                .bytea => |*value| if (wire.kind == V.kind_blob) return w.string(value.slice()),
                .bpchar => |*value| {
                    const whole = value.slice();
                    // PostgreSQL's "char" zero is stored as a NUL.
                    if (whole.len != 0 and whole[0] == 0) return w.string("");
                    return w.text(if (wire.padded) std.mem.trimEnd(u8, whole, " ") else whole);
                },
                .date => {
                    const moment = try momentOf(cell, session);
                    return w.string(V.dateText(&moment, &buffer));
                },
                .timestamp, .timestamptz => {
                    const moment = try momentOf(cell, session);
                    return w.string(V.momentText(&moment, shown(wire.decimals, moment.microsecond, self.result.column_typmods[column]), &buffer));
                },
                .time => |value| {
                    var moment: V.Moment = .{};
                    moment.setTime(@intCast(value));
                    return w.string(V.timeText(&moment, shown(wire.decimals, moment.microsecond, self.result.column_typmods[column]), &buffer));
                },
                .bits => |*value| if (wire.kind == V.kind_bit) {
                    // Big-endian and right-aligned, as MySQL stores BIT(n).
                    var bytes: [8]u8 = @splat(0);
                    if (value.len > 64) return error.InvalidState;
                    const used = (value.len + 7) / 8;
                    for (0..value.len) |index| if (value.bit(value.len - 1 - index)) {
                        bytes[used - 1 - index / 8] |= @as(u8, 1) << @intCast(index % 8);
                    };
                    return w.string(bytes[0..used]);
                },
                else => {},
            }
            const room = try w.room(ValueIo.format_bytes);
            const count = if (try self.result.formatNominalTextIn(column, cell, session, room)) |length| length else blk: {
                const text = try ValueIo.format(cell, false, session, room);
                if (text.ptr != room.ptr) std.mem.copyForwards(u8, room[0..text.len], text);
                break :blk text.len;
            };
            if (w.charset != .latin1) return w.commit(count);
            // latin1 is never longer than UTF-8: convert in place.
            var read: usize = 0;
            var written: usize = 0;
            while (read < count) : (written += 1) room[written] = V.nextLatin1(room[0..count], &read);
            try w.commit(written);
        }

        /// The digits to print: all declared ones; an undeclared fraction
        /// only when it is not zero.
        fn shown(decimals: u8, microsecond: u32, typmod: i32) u8 {
            return if (typmod < 0 and microsecond == 0) 0 else decimals;
        }

        /// A BIGINT UNSIGNED cell (RB-10: any other value is an engine bug,
        /// not undefined behaviour).
        fn unsignedValue(value: anytype) error{InvalidState}!u64 {
            if (value.negative or value.long or value.special != .finite or value.dscale != 0) return error.InvalidState;
            const raw = value.coef();
            if (raw > ~@as(u64, 0)) return error.InvalidState;
            return @intCast(raw);
        }

        /// A date or timestamp cell as MySQL's calendar fields: TIMESTAMP
        /// WITH TIME ZONE in the session's zone. Infinities and years
        /// outside 0 to 9999 have no MySQL form.
        fn momentOf(cell: *const Cell, session: *const ValueIo.SessionValues) error{ DatetimeFieldOverflow, InvalidState }!V.Moment {
            const out: V.Moment = switch (cell.*) {
                .date => |days| if (days == Temporal.date_no_begin or days == Temporal.date_no_end) return error.DatetimeFieldOverflow else V.Moment.ofDays(days),
                .timestamp => |value| if (value == Temporal.timestamp_no_begin or value == Temporal.timestamp_no_end) return error.DatetimeFieldOverflow else V.Moment.ofMicroseconds(value),
                .timestamptz => |value| if (value == Temporal.timestamp_no_begin or value == Temporal.timestamp_no_end) return error.DatetimeFieldOverflow else V.Moment.ofMicroseconds(Temporal.toLocal(&session.zone, value)),
                else => return error.InvalidState,
            };
            return if (out.representable()) out else error.DatetimeFieldOverflow;
        }

        /// Rows of the open response until the last (true), until the output
        /// is full or a batch of a stream is written (false). A failed row
        /// leaves the rows before it.
        fn writeRows(self: *Self, db: *DB, source: []const u8, w: *Writer) anyerror!bool {
            const response = &self.response;
            response.full = false;
            while (response.spill_at < response.spill_len) {
                const row = self.statements.cursorRoom()[response.spill_at..];
                const size: usize = std.mem.readInt(u24, row[0..3], .little);
                if (!try copyRow(w, row[4..][0..size])) {
                    response.full = true;
                    return false;
                }
                response.spill_at += size + 4;
            }
            var fetched = false;
            while (true) {
                const session = db.valueSession();
                while (response.row < self.result.row_count) : (response.row += 1) {
                    const mark = w.*;
                    self.writeRow(session, w, response.row) catch |err| {
                        w.* = mark;
                        if (err != error.BufferTooSmall and err != error.TextCapacity) return err;
                        if (mark.pos == 0) return error.ResponseRowTooLarge;
                        response.full = true;
                        return false;
                    };
                }
                if (!response.streaming) return true;
                if (response.drained) {
                    try db.finishResultStream(&self.result);
                    response.streaming = false;
                    return true;
                }
                // One batch per reply, so the client reads while the next
                // one is produced.
                if (fetched and w.pos != 0) return false;
                response.drained = try db.nextResultBatchFor(source, &self.result, self.result.rowCapacity());
                response.row = 0;
                fetched = true;
            }
        }

        /// Sends an encoded row again; false when it does not fit now.
        fn copyRow(w: *Writer, payload: []const u8) error{ResponseRowTooLarge}!bool {
            if (payload.len + 4 > w.output.len - w.pos) return if (w.pos == 0) error.ResponseRowTooLarge else false;
            const start = w.packet() catch return false;
            w.bytes(payload) catch return false;
            w.finish(start) catch return false;
            return true;
        }

        /// Ends the open response with an error after what is written.
        fn abandon(self: *Self, db: *DB, w: *Writer, err: anyerror) Error!void {
            if (db.resultStreamActive()) db.abortResultStream();
            self.response = .{};
            try self.fail(db, w, err);
        }

        // ---- statements ----------------------------------------------------

        const Step = enum { done, partial, parked };

        /// An answer being written over several replies.
        const Response = struct {
            active: bool = false,
            binary: bool = false,
            /// Another statement of the same packet follows.
            more: bool = false,
            streaming: bool = false,
            /// The stream's last batch is in `result`.
            drained: bool = false,
            full: bool = false,
            /// The next row of `result`.
            row: usize = 0,
            /// Rows encoded for a cursor that did not fit its storage,
            /// still to be sent.
            spill_at: usize = 0,
            spill_len: usize = 0,
            /// COM_STMT_FETCH: rows still asked for.
            fetching: bool = false,
            fetch_left: u32 = 0,
        };

        /// Whether the current packet's answer goes on: its owner sends the
        /// bytes written and delivers the packet again.
        pub fn continuingResponse(self: *const Self) bool {
            return self.response.active or self.batching;
        }

        /// Whether backslashes escape in the engine's MySQL strings. Asked
        /// once: the engine tells by accepting `'\'` as a whole string.
        fn backslash(self: *Self, db: *DB) bool {
            if (comptime engine_dialect) return !db.mysqlNoBackslashEscapes();
            if (self.escapes) |known| return known;
            // Never while a statement is parked or streaming: its plan is
            // in the workspace a describe uses.
            if (db.blocked() or db.resultStreamActive()) return true;
            const literal = if (db.describe("SELECT '\\'", &self.result)) |_| true else |_| false;
            db.clearMessages();
            self.escapes = !literal;
            return !literal;
        }

        fn status(self: *const Self, db: *DB) u16 {
            var flags: u16 = if (db.isAutocommit()) P.status_autocommit else 0;
            if (db.transactionStatus() != 'I') flags |= P.status_in_transaction;
            const literal = if (comptime engine_dialect) db.mysqlNoBackslashEscapes() else !(self.escapes orelse true);
            if (literal) flags |= P.status_no_backslash_escapes;
            return flags;
        }

        /// Runs one statement and writes its answer, or as much of it as
        /// fits. `cursor`: EXECUTE asked for a read-only cursor.
        fn run(self: *Self, db: *DB, source: []const u8, w: *Writer, binary: bool, more: bool, cursor: ?*S.Slot) Error!Step {
            if (!self.response.active) {
                self.failed = false;
                if (!db.blocked()) {
                    if (try self.local(db, source, w, binary, more)) return .done;
                    self.originate(db, source);
                }
                const before = db.isAutocommit();
                db.executeStreaming(source, &self.result) catch |err| {
                    const any: anyerror = err;
                    if (any == error.WouldBlock) return .parked;
                    if (comptime engine_dialect) if (errorReport(db, any)) |record| if (DB.mysqlErrorNumber(any, record.text(.message))) |found| if (found.code == Errors.empty_query.code) {
                        // Only a comment for other versions, /*!99999 ... */.
                        try self.ok(db, w, 0, 0, "", if (more) P.status_more_results else 0);
                        return .done;
                    };
                    try self.fail(db, w, any);
                    return .done;
                };
                self.diagnostic = .{};
                if (db.isAutocommit() != before) self.track(0, "autocommit", if (before) "OFF" else "ON");
                if (self.result.column_count == 0) {
                    try self.affected(db, w, more);
                    return .done;
                }
                self.response = .{ .active = true, .binary = binary, .more = more, .streaming = db.resultStreamActive() };
                const mark = w.*;
                self.definitions(w) catch {
                    w.* = mark;
                    try self.abandon(db, w, error.ResponseRowTooLarge);
                    return .done;
                };
                if (cursor) |slot| if (try self.openCursor(db, source, w, &mark, slot)) return .done;
                try self.definitionsEnd(db, w, if (more) P.status_more_results else 0);
            }
            return self.rowsStep(db, source, w);
        }

        fn rowsStep(self: *Self, db: *DB, source: []const u8, w: *Writer) Error!Step {
            const whole = w.output;
            w.output = whole[0 .. whole.len - ending_room];
            const finished = self.writeRows(db, source, w) catch |err| {
                w.output = whole;
                try self.abandon(db, w, err);
                return .done;
            };
            w.output = whole;
            if (!finished) return .partial;
            const more = self.response.more;
            self.response = .{};
            try self.terminator(db, w, if (more) P.status_more_results else 0);
            return .done;
        }

        /// Keeps the whole result in the statement's cursor when it fits
        /// (true). Otherwise what is encoded goes out as ordinary rows,
        /// which the protocol allows for any cursor request.
        fn openCursor(self: *Self, db: *DB, source: []const u8, w: *Writer, mark: *const Writer, slot: *S.Slot) Error!bool {
            var sink: Writer = .{ .output = self.statements.cursorRoom(), .charset = w.charset };
            while (true) {
                const finished = self.writeRows(db, source, &sink) catch |err| {
                    if (err == error.ResponseRowTooLarge) break;
                    w.* = mark.*;
                    try self.abandon(db, w, err);
                    return true;
                };
                if (finished) {
                    self.statements.openCursor(slot, sink.pos);
                    self.response = .{};
                    try self.terminator(db, w, P.status_cursor_exists);
                    return true;
                }
                if (self.response.full) break;
            }
            self.response.spill_len = sink.pos;
            return false;
        }

        /// The OK packet of a statement without rows. An UPDATE counts the
        /// changed rows, or the matched ones for CLIENT_FOUND_ROWS. INSERT
        /// ... ON DUPLICATE KEY UPDATE counts 1 for a new row, 2 for one it
        /// changed and 0 (or 1) for one it left as it was.
        fn affected(self: *Self, db: *DB, w: *Writer, more: bool) Error!void {
            var count: u64 = self.result.affected_rows;
            var info: [96]u8 = undefined;
            var text: []const u8 = "";
            const matched = count;
            const changed = matched -| self.result.mysql_unchanged_rows;
            if ((self.client & P.found_rows) == 0) count = changed;
            if (self.result.command == .update) {
                text = std.fmt.bufPrint(&info, "Rows matched: {d}  Changed: {d}  Warnings: {d}", .{ matched, changed, self.warningCount(db) }) catch "";
            }
            try self.ok(db, w, count, self.result.mysql_insert_id, text, if (more) P.status_more_results else 0);
        }

        /// A client's text as UTF-8: a latin1 client's is converted into the
        /// session's statement buffer.
        fn clientText(self: *Self, text: []const u8, latin1: bool) V.Error![]const u8 {
            if (!latin1) return text;
            var out: V.Text = .{ .buffer = &self.statements.sql };
            try V.fromLatin1(&out, text);
            return out.slice();
        }

        /// COM_QUERY: the next statement of the packet.
        fn query(self: *Self, db: *DB, payload: []const u8, w: *Writer) Error!Step {
            if (!self.continuingResponse()) {
                self.batch = 0;
                self.query_latin1 = self.charsets.client == .latin1;
            }
            const source = self.clientText(payload, self.query_latin1) catch |err| {
                try self.fail(db, w, err);
                return .done;
            };
            if (self.batch > source.len) return error.InvalidState;
            const rest = source[self.batch..];
            const cut = V.split(rest, self.backslash(db));
            const alone = V.blank(rest[cut.next..]) and !(self.multi and V.commentOnly(rest[cut.next..]));
            // Without CLIENT_MULTI_STATEMENTS a second statement is the
            // parser's syntax error.
            const statement = if (alone or self.multi) rest[0..cut.end] else rest;
            const more = self.multi and !alone;
            if (V.commentOnly(statement)) {
                self.failed = false;
                try self.ok(db, w, 0, 0, "", if (more) P.status_more_results else 0);
                self.batching = more;
                if (!more) return .done;
                self.batch += cut.next;
                return .partial;
            }
            if (V.body(statement).len == 0) {
                self.batching = false;
                try self.refuse(w, Errors.empty_query, Errors.empty_query.text);
                return .done;
            }
            const step = try self.run(db, statement, w, false, more, null);
            if (step != .done) return step;
            self.batching = more and !self.failed;
            if (!self.batching) return .done;
            self.batch += cut.next;
            return .partial;
        }

        /// The next statement of COM_STMT_PREPARE.
        fn prepare(self: *Self, db: *DB, payload: []const u8, w: *Writer) Error!void {
            self.failed = false;
            const converted = self.clientText(payload, self.charsets.client == .latin1) catch |err| return self.fail(db, w, err);
            const escapes = self.backslash(db);
            const cut = V.split(converted, escapes);
            const source = if (V.blank(converted[cut.next..])) converted[0..cut.end] else converted;
            if (V.body(source).len == 0) return self.refuse(w, Errors.empty_query, Errors.empty_query.text);
            var marks: V.Scanner = .{ .source = source, .backslash = escapes };
            var count: usize = 0;
            while (marks.next()) |mark| count += @intFromBool(mark.kind == .placeholder);
            if (count > 65535) return self.refuse(w, Errors.too_many_parameters, Errors.too_many_parameters.text);
            const slot = self.statements.open(source, @intCast(count)) orelse return self.refuse(w, Errors.too_many_statements, Errors.too_many_statements.text);
            const mark = w.*;
            self.prepared(db, w, slot, escapes) catch |err| {
                w.* = mark;
                self.statements.close(slot);
                try self.fail(db, w, err);
            };
        }

        fn prepared(self: *Self, db: *DB, w: *Writer, slot: *S.Slot, escapes: bool) anyerror!void {
            const source = self.statements.text(slot);
            var items: [local_items]Vars.Item = undefined;
            var fields: [local_items]Local = undefined;
            const own: ?[]const Local = if (slot.parameters == 0) try self.localFields(db, source, &items, &fields) else null;
            var parameters: [Parameters.limit]Shape = @splat(.{});
            if (slot.parameters != 0) self.describeParameters(db, source, escapes, &parameters);
            self.origin_count = 0;
            if (own == null) {
                if (slot.parameters == 0 and try self.ownCommand(db, source)) self.result.clear(0) else try self.describePrepared(db, source, slot.parameters, escapes);
            }
            const columns = if (own) |list| list.len else self.result.column_count;
            const start = try w.packet();
            try w.byte(0);
            try w.number(self.statements.id(slot), 4);
            try w.number(columns, 2);
            try w.number(slot.parameters, 2);
            try w.byte(0);
            try w.number(0, 2); // warnings
            try w.finish(start);
            if (slot.parameters != 0) {
                for (0..slot.parameters) |index| {
                    var wire: Wire = .{ .flags = flag_binary };
                    if (index < parameters.len and parameters[index].kind != 0) {
                        wire.kind = parameters[index].kind;
                        wire.length = parameters[index].length;
                        wire.flags |= flag_unsigned;
                    }
                    try definition(w, .{ .name = "?", .wire = wire }, false);
                }
                try self.definitionsEnd(db, w, 0);
            }
            if (columns == 0) return;
            if (own) |list| {
                for (list) |*field| try definition(w, self.localDefinition(field), false);
            } else try self.definitionList(w);
            try self.definitionsEnd(db, w, 0);
            self.diagnostic = .{};
        }

        /// The unsigned integer columns the parameters are for. A driver
        /// that is not told sends the upper half of BIGINT UNSIGNED as
        /// negative numbers.
        fn describeParameters(self: *Self, db: *DB, source: []const u8, escapes: bool, shapes_out: *[Parameters.limit]Shape) void {
            if (comptime !engine_dialect) return;
            var out: V.Text = .{ .buffer = &self.statements.sql };
            var found: Parameters.Columns = .{};
            Parameters.columns(source, escapes, &out, &found) catch return;
            if (found.query.len == 0) return;
            self.originate(db, found.query);
            for (shapes_out, found.column) |*shape, column| {
                if (column >= self.origin_count) continue;
                const origin = self.origins[column].shape;
                if (origin.flags & flag_unsigned != 0 and origin.kind != 0 and origin.kind != V.kind_year) shape.* = origin;
            }
        }

        /// Describes the statement before its values are known: a NULL, a
        /// number and a text stand in for every parameter in turn. The
        /// values themselves are checked when EXECUTE plans them; a
        /// statement whose parameters fit none of the three reports no
        /// columns, which EXECUTE's own definitions then correct.
        fn describePrepared(self: *Self, db: *DB, source: []const u8, parameters: u16, escapes: bool) anyerror!void {
            var first: ?anyerror = null;
            for ([_][]const u8{ " NULL ", " 1 ", " '1' " }) |stand_in| {
                var out: V.Text = .{ .buffer = &self.statements.sql };
                try S.Store.renderWith(source, stand_in, escapes, &out);
                db.describe(out.slice(), &self.result) catch |err| {
                    if (parameters == 0) return err;
                    if (first == null) first = err;
                    continue;
                };
                if (self.result.column_count != 0) self.originate(db, out.slice());
                return;
            }
            const err = first.?;
            switch (err) {
                error.TypeMismatch, error.UndefinedFunction, error.AmbiguousFunction, error.CannotCoerce, error.InvalidTextRepresentation,
                error.InvalidDatetimeFormat, error.InvalidParameterValue, error.NumericValueOutOfRange, error.IntegerOverflow, error.DivisionByZero,
                => {
                    db.clearMessages();
                    self.result.clear(0);
                },
                else => {
                    // Again, for the report that describes it.
                    var out: V.Text = .{ .buffer = &self.statements.sql };
                    try S.Store.renderWith(source, " NULL ", escapes, &out);
                    try db.describe(out.slice(), &self.result);
                    return err;
                },
            }
        }

        /// Whether a statement without rows is this layer's.
        fn ownCommand(self: *Self, db: *DB, source: []const u8) Error!bool {
            if (Vars.kill(source) != null or Vars.localInfile(source)) return true;
            if (Vars.charsetChange(source, &self.charsets, &self.initial_charsets) != .none) return true;
            return self.assign(db, source, false);
        }

        fn unknownStatement(self: *Self, w: *Writer, command: []const u8) Error!void {
            var message: Errors.Message = .{};
            message.add("Unknown prepared statement handler given to ");
            message.add(command);
            try self.refuse(w, Errors.unknown_statement, message.slice());
        }

        /// COM_STMT_EXECUTE: id, cursor flags, an iteration count of 1, then
        /// the NULL bitmap, types and values.
        fn execute(self: *Self, db: *DB, payload: []const u8, w: *Writer) Error!Step {
            if (payload.len < 9) return error.MalformedPacket;
            const slot = self.statements.find(@intCast(readLe(payload[0..4]))) orelse {
                try self.unknownStatement(w, "mysqld_stmt_execute");
                return .done;
            };
            if (!self.continuingResponse()) {
                self.statements.dropCursor(slot);
                self.failed = false;
                if (slot.long_failed) {
                    self.statements.dropLong(slot);
                    try self.refuse(w, Errors.long_data_too_long, Errors.long_data_too_long.text);
                    return .done;
                }
                // A parked EXECUTE is rendered again, to the same text.
                var out: V.Text = .{ .buffer = &self.statements.sql };
                self.statements.render(slot, payload[9..], &out, .{ .backslash = self.backslash(db), .latin1 = self.charsets.client == .latin1 }) catch |err| {
                    self.statements.dropLong(slot);
                    if (err == error.InvalidParameterValue) try self.refuse(w, Errors.wrong_arguments, Errors.wrong_arguments.text) else try self.fail(db, w, err);
                    return .done;
                };
                self.rendered = out.len;
            }
            const read_only_cursor = (payload[4] & 1) != 0;
            const step = try self.run(db, self.statements.sql[0..self.rendered], w, true, false, if (read_only_cursor) slot else null);
            if (step == .done) self.statements.dropLong(slot);
            return step;
        }

        /// COM_STMT_FETCH: up to `count` rows of the open cursor.
        fn fetch(self: *Self, db: *DB, payload: []const u8, w: *Writer) Error!Step {
            if (payload.len != 8) return error.MalformedPacket;
            const slot = self.statements.find(@intCast(readLe(payload[0..4]))) orelse {
                try self.unknownStatement(w, "mysqld_stmt_fetch");
                return .done;
            };
            if (!self.response.active) {
                self.failed = false;
                if (!slot.cursor) {
                    try self.refuse(w, Errors.no_open_cursor, Errors.no_open_cursor.text);
                    return .done;
                }
                self.response = .{ .active = true, .fetching = true, .fetch_left = @intCast(readLe(payload[4..8])) };
            }
            const whole = w.output;
            w.output = whole[0 .. whole.len - ending_room];
            var last = false;
            while (self.response.fetch_left != 0) : (self.response.fetch_left -= 1) {
                const at = slot.cursor_at;
                const row = self.statements.nextRow(slot) orelse {
                    last = true;
                    break;
                };
                const copied = copyRow(w, row) catch |err| {
                    w.output = whole;
                    self.response = .{};
                    try self.fail(db, w, err);
                    return .done;
                };
                if (copied) continue;
                slot.cursor_at = at;
                w.output = whole;
                return .partial;
            }
            w.output = whole;
            self.response = .{};
            if (last) self.statements.dropCursor(slot);
            try self.terminator(db, w, if (last) P.status_last_row_sent else P.status_cursor_exists);
            return .done;
        }

        // ---- connection-level statements -----------------------------------

        /// The longest variable list answered here; Connector/J's has 19.
        const local_items = 64;
        const Local = struct { name: []const u8, value: Vars.Value };

        fn localDefinition(self: *const Self, field: *const Local) Definition {
            const results = self.charsets.results orelse self.charsets.connection;
            return .{ .name = field.name, .wire = switch (field.value) {
                .integer => .{ .kind = V.kind_longlong, .length = 21, .flags = flag_binary | flag_unsigned, .integer = 8 },
                .null_value, .text => .{ .charset = results.id, .length = 4096 },
            } };
        }

        /// One row of values this layer knows (none when `rows` is 0).
        fn localResult(self: *Self, db: *DB, w: *Writer, fields: []const Local, rows: usize, binary: bool, more: bool) Error!void {
            const extra: u16 = if (more) P.status_more_results else 0;
            var start = try w.packet();
            try w.length(fields.len);
            try w.finish(start);
            for (fields) |*field| try definition(w, self.localDefinition(field), false);
            try self.definitionsEnd(db, w, extra);
            if (rows != 0) {
                start = try w.packet();
                var bitmap: usize = 0;
                if (binary) {
                    try w.byte(0);
                    bitmap = w.pos;
                    for (0..(fields.len + 9) / 8) |_| try w.byte(0);
                }
                for (fields, 0..) |*field, column| switch (field.value) {
                    .null_value => if (binary) {
                        w.output[bitmap + (column + 2) / 8] |= @as(u8, 1) << @intCast((column + 2) % 8);
                    } else try w.byte(0xfb),
                    .text => |text| try w.text(text),
                    .integer => |value| if (binary) try w.number(value, 8) else {
                        var digits: [20]u8 = undefined;
                        try w.string(std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable);
                    },
                };
                try w.finish(start);
            }
            try self.terminator(db, w, extra);
        }

        /// The database has the MySQL dialect layer compiled in: it answers
        /// for its variables, warnings, modes and databases. Without it the
        /// engine's older MySQL subset runs and this file answers.
        const engine_dialect = @hasDecl(DB, "mysql_system_variables") and DB.mysql_system_variables;

        /// Answers a statement about the connection itself (mysql_variables.sig);
        /// false leaves it to the engine.
        fn local(self: *Self, db: *DB, source: []const u8, w: *Writer, binary: bool, more: bool) Error!bool {
            const text = V.body(source);
            if (text.len == 0) return false;
            const extra: u16 = if (more) P.status_more_results else 0;
            switch (text[0] | 0x20) {
                'k' => if (Vars.kill(text)) |target| {
                    try self.killThread(db, w, target, extra);
                    return true;
                },
                'l' => if (Vars.localInfile(text)) {
                    try self.refuse(w, Errors.local_infile_disabled, Errors.local_infile_disabled.text);
                    return true;
                },
                's' => {
                    var items: [local_items]Vars.Item = undefined;
                    var fields: [local_items]Local = undefined;
                    if (self.localFields(db, text, &items, &fields) catch null) |found| {
                        const none_kept = Vars.diagnostics(text) != null and self.diagnostic.code == 0 and found.len == 3;
                        try self.localResult(db, w, found, if (none_kept) 0 else 1, binary, more);
                        return true;
                    }
                    return self.setLocal(db, text, w, extra);
                },
                else => {},
            }
            return false;
        }

        /// The columns and values of a query this layer answers: a list of
        /// variables it knows, or SHOW WARNINGS and its relatives.
        fn localFields(self: *Self, db: *DB, source: []const u8, items: *[local_items]Vars.Item, out: *[local_items]Local) anyerror!?[]const Local {
            if (!engine_dialect) if (Vars.diagnostics(source)) |which| {
                const failed = self.diagnostic.code != 0;
                switch (which) {
                    .warning_count => out[0] = .{ .name = "@@session.warning_count", .value = .{ .integer = @intFromBool(failed) } },
                    .error_count => out[0] = .{ .name = "@@session.error_count", .value = .{ .integer = @intFromBool(failed) } },
                    .warnings, .errors => {
                        out[0] = .{ .name = "Level", .value = .{ .text = "Error" } };
                        out[1] = .{ .name = "Code", .value = .{ .integer = self.diagnostic.code } };
                        out[2] = .{ .name = "Message", .value = .{ .text = self.diagnostic.message.slice() } };
                        return out[0..3];
                    },
                }
                return out[0..1];
            };
            const list = Vars.selection(source, items) orelse return null;
            self.scratch_len = 0;
            for (list, 0..) |*item, index| out[index] = .{ .name = item.name, .value = self.variable(db, item.variable) orelse return null };
            return out[0..list.len];
        }

        const Variable = enum { character_set_client, character_set_connection, character_set_results, collation_connection, max_allowed_packet, pseudo_thread_id, warning_count, error_count, version, autocommit, lower_case_table_names, last_insert_id, identity, sql_mode, system_time_zone, time_zone, transaction_isolation, tx_isolation, transaction_read_only, tx_read_only };

        fn variableId(name: []const u8) ?Variable {
            inline for (@typeInfo(Variable).@"enum".field_names) |field| if (std.ascii.eqlIgnoreCase(name, field)) return @field(Variable, field);
            return null;
        }

        /// The value of a session variable, or null when only the engine
        /// can tell. An engine with MySQL's variables of its own
        /// (DB.mysql_system_variables) answers for all but the wire's.
        fn variable(self: *Self, db: *DB, name: []const u8) ?Vars.Value {
            const known = variableId(name);
            if (known) |which| switch (which) {
                .character_set_client => return .{ .text = self.charsets.client.name() },
                .character_set_connection => return .{ .text = self.charsets.connection.charset.name() },
                .character_set_results => return if (self.charsets.results) |results| Vars.Value{ .text = results.charset.name() } else @as(Vars.Value, .null_value),
                .collation_connection => return .{ .text = self.charsets.connection.name },
                .max_allowed_packet => return .{ .integer = max_request_bytes - 4 },
                .pseudo_thread_id => return .{ .integer = self.id },
                .warning_count, .error_count => if (!engine_dialect) return .{ .integer = @intFromBool(self.diagnostic.code != 0) },
                else => {},
            };
            if (comptime engine_dialect) return null;
            const which = known orelse return Vars.constant(name);
            switch (which) {
                .version => return .{ .text = server_version },
                .autocommit => return .{ .integer = @intFromBool(db.isAutocommit()) },
                // Unquoted names are folded, quoted ones compare exactly.
                .lower_case_table_names => return .{ .integer = 0 },
                .last_insert_id, .identity => return .{ .integer = db.mysql_last_insert_id },
                .sql_mode => return .{ .text = self.sqlMode(db) },
                .system_time_zone => return .{ .text = "UTC" },
                .time_zone => return .{ .text = self.setting(db, "TimeZone") orelse return null },
                .transaction_isolation, .tx_isolation => {
                    const level = self.setting(db, "transaction_isolation") orelse return null;
                    // READ-COMMITTED for the engine's "read committed".
                    for (level) |*byte| byte.* = if (byte.* == ' ') '-' else std.ascii.toUpper(byte.*);
                    return .{ .text = level };
                },
                .transaction_read_only, .tx_read_only => {
                    const value = self.setting(db, "transaction_read_only") orelse return null;
                    return .{ .integer = @intFromBool(equal(value, "on")) };
                },
                else => return null,
            }
        }

        /// The engine behaves as these modes say.
        fn sqlMode(self: *Self, db: *DB) []const u8 {
            const start = self.scratch_len;
            self.keep(if (self.backslash(db)) "" else "NO_BACKSLASH_ESCAPES,");
            if (db.mysql_keep_zero) self.keep("NO_AUTO_VALUE_ON_ZERO,");
            // Double quotes name a column where they are not a string.
            if (db.describe("SELECT \"ramsql\"", &self.result)) |_| {} else |err| {
                if (err == error.ColumnNotFound) self.keep("ANSI_QUOTES,");
                db.clearMessages();
            }
            self.keep("ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,STRICT_ALL_TABLES,ERROR_FOR_DIVISION_BY_ZERO");
            return self.scratch[start..self.scratch_len];
        }

        fn keep(self: *Self, text: []const u8) void {
            const count = @min(text.len, self.scratch.len - self.scratch_len);
            @memcpy(self.scratch[self.scratch_len..][0..count], text[0..count]);
            self.scratch_len += count;
        }

        /// An engine setting's text (SHOW name), kept in `scratch`.
        fn setting(self: *Self, db: *DB, comptime name: []const u8) ?[]u8 {
            db.dialect = .postgres;
            defer db.dialect = .mysql;
            db.execute("SHOW " ++ name, &self.result) catch return null;
            if (self.result.row_count != 1 or self.result.column_count != 1) return null;
            const cell = &self.result.row(0)[0];
            if (cell.* != .text) return null;
            const start = self.scratch_len;
            self.keep(cell.text.slice());
            return self.scratch[start..self.scratch_len];
        }

        /// SET of the connection's character sets, of autocommit, and of
        /// variables to the value they have. True when answered.
        fn setLocal(self: *Self, db: *DB, source: []const u8, w: *Writer, extra: u16) Error!bool {
            switch (Vars.charsetChange(source, &self.charsets, &self.initial_charsets)) {
                .none => {},
                .unknown_charset => |name| {
                    try self.refuseNamed(w, Errors.unknown_character_set, name);
                    return true;
                },
                .unknown_collation => |name| {
                    try self.refuseNamed(w, Errors.unknown_collation, name);
                    return true;
                },
                .mismatch => {
                    try self.refuse(w, Errors.collation_mismatch, Errors.collation_mismatch.text);
                    return true;
                },
                .change => |change| {
                    if (change.rest.len != 0) {
                        // The other assignments of the list, as a SET.
                        var buffer: [1024]u8 = undefined;
                        var text: V.Text = .{ .buffer = &buffer };
                        text.add("SET ") catch unreachable;
                        text.add(change.rest) catch {
                            try self.refuse(w, Errors.packet_too_large, "The SET statement is too long");
                            return true;
                        };
                        if (!try self.assign(db, text.slice(), true)) db.execute(text.slice(), &self.result) catch |err| {
                            try self.fail(db, w, err);
                            return true;
                        };
                        if (self.failed) {
                            try self.refuse(w, Errors.entry(error.TransactionFailed), "The transaction failed earlier; send ROLLBACK");
                            return true;
                        }
                    }
                    self.charsets = change.charsets;
                    self.shareCharsets(db);
                    self.trackCharsets();
                    try self.ok(db, w, 0, 0, "", extra);
                    return true;
                },
            }
            if (!try self.assign(db, source, true)) return false;
            if (!self.failed) try self.ok(db, w, 0, 0, "", extra) else try self.refuse(w, Errors.entry(error.TransactionFailed), "The transaction failed earlier; send ROLLBACK");
            return true;
        }

        /// Tells the engine's session the character sets this file keeps.
        fn shareCharsets(self: *Self, db: *DB) void {
            if (comptime !engine_dialect) return;
            db.mysqlSessionVariable("character_set_client", self.charsets.client.name());
            db.mysqlSessionVariable("character_set_connection", self.charsets.connection.charset.name());
            db.mysqlSessionVariable("character_set_results", if (self.charsets.results) |results| results.charset.name() else "NULL");
            db.mysqlSessionVariable("collation_connection", self.charsets.connection.name);
        }

        /// Applies a SET whose assignments are all this layer's; false when
        /// any is not. An assignment that fails sets `failed`.
        /// `apply` false only asks.
        fn assign(self: *Self, db: *DB, source: []const u8, apply: bool) Error!bool {
            var autocommit: ?bool = null;
            var list = Vars.Assignments.init(source) orelse return false;
            self.scratch_len = 0;
            while (list.next() catch return false) |assignment| {
                if (std.ascii.eqlIgnoreCase(assignment.name, "autocommit")) {
                    autocommit = Vars.boolean(assignment.value) orelse return false;
                    continue;
                }
                const current = self.variable(db, assignment.name) orelse return false;
                if (!Vars.unchanged(current, assignment.value)) return false;
            }
            const enabled = autocommit orelse return true;
            if (!apply) return true;
            const before = db.isAutocommit();
            if (db.transactionStatus() == 'E') {
                self.failed = true;
                return true;
            }
            db.setAutocommit(enabled) catch {
                self.failed = true;
                return true;
            };
            if (enabled != before) self.track(0, "autocommit", if (enabled) "ON" else "OFF");
            return true;
        }

        fn killThread(self: *Self, db: *DB, w: *Writer, target: Vars.Kill, extra: u16) Error!void {
            if (target.id == self.id) {
                // As MySQL: the statement that kills its own connection
                // reports the interruption.
                self.quit = !target.query_only;
                return self.refuse(w, Errors.interrupted, Errors.interrupted.text);
            }
            const result: KillResult = if (self.control) |control| control.kill(control.context, target.id, target.query_only, self.user[0..self.user_len]) else .unknown;
            const failure = switch (result) {
                .killed => return self.ok(db, w, 0, 0, "", extra),
                .unknown => Errors.no_such_thread,
                .denied => Errors.kill_denied,
            };
            var message: Errors.Message = .{};
            message.add(failure.text);
            message.add(": ");
            message.number(target.id);
            try self.refuse(w, failure, message.slice());
        }

        // ---- other commands ------------------------------------------------

        /// The database `name` can be used: there is one, `ramsql`.
        fn useDatabase(db: *DB, name: []const u8) bool {
            if (comptime engine_dialect) {
                db.mysqlUseDatabase(name) catch return false;
                return true;
            }
            return equal(name, only_database);
        }

        /// COM_RESET_CONNECTION and COM_CHANGE_USER: the state of a fresh
        /// login. Prepared statements, settings, temporary tables and the
        /// open transaction are gone.
        fn resetState(self: *Self, db: *DB) void {
            db.rollbackTransaction() catch {};
            db.setAutocommit(true) catch {};
            db.dialect = .postgres;
            db.execute("DISCARD ALL", &self.result) catch {};
            db.dialect = .mysql;
            db.clearMessages();
            db.mysql_last_insert_id = 0;
            db.mysql_keep_zero = false;
            if (comptime engine_dialect) db.mysqlResetSession();
            self.statements.clear();
            self.response = .{};
            self.batching = false;
            self.charsets = self.initial_charsets;
            self.shareCharsets(db);
            self.multi = (self.client & P.multi_statements) != 0;
            self.diagnostic = .{};
            self.tracked_len = 0;
        }

        /// COM_FIELD_LIST: the columns of a table whose names match the
        /// pattern (empty: all).
        fn fieldList(self: *Self, db: *DB, payload: []const u8, w: *Writer) Error!void {
            self.failed = false;
            var position: usize = 0;
            const table = try terminated(payload, &position);
            const pattern = payload[position..];
            var out: V.Text = .{ .buffer = &self.statements.sql };
            fieldQuery(&out, table) catch |err| return self.fail(db, w, err);
            db.describe(out.slice(), &self.result) catch |err| return self.fail(db, w, err);
            self.originate(db, out.slice());
            for (0..self.result.column_count) |column| {
                const described = self.describeColumn(column);
                if (pattern.len == 0 or like(pattern, described.name)) try definition(w, described, true);
            }
            try self.terminator(db, w, 0);
        }

        fn fieldQuery(out: *V.Text, table: []const u8) V.Error!void {
            try out.add("SELECT * FROM `");
            for (table) |byte| {
                if (byte == '`') try out.byte('`');
                try out.byte(byte);
            }
            try out.byte('`');
        }

        /// LIKE with % and _ and no escape, letters in any case.
        fn like(pattern: []const u8, text: []const u8) bool {
            var p: usize = 0;
            var t: usize = 0;
            var star: ?usize = null;
            var retry: usize = 0;
            while (t < text.len) {
                if (p < pattern.len and pattern[p] == '%') {
                    star = p;
                    retry = t;
                    p += 1;
                } else if (p < pattern.len and (pattern[p] == '_' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t]))) {
                    p += 1;
                    t += 1;
                } else if (star) |at| {
                    p = at + 1;
                    retry += 1;
                    t = retry;
                } else return false;
            }
            while (p < pattern.len and pattern[p] == '%') p += 1;
            return p == pattern.len;
        }

        fn dispatch(self: *Self, db: *DB, payload: []const u8, w: *Writer, reply: *Reply) Error!Step {
            const body = payload[1..];
            switch (payload[0]) {
                0x01 => { // COM_QUIT
                    if (body.len != 0) return error.MalformedPacket;
                    reply.close = true;
                },
                0x02 => { // COM_INIT_DB
                    self.failed = false;
                    if (useDatabase(db, body)) {
                        self.track(1, "", body);
                        try self.ok(db, w, 0, 0, "", 0);
                    } else try self.refuse(w, Errors.unknown_database, "Unknown database; use ramsql");
                },
                0x03 => return self.query(db, body, w),
                0x04 => try self.fieldList(db, body, w),
                0x09 => { // COM_STATISTICS: a bare string, not an OK packet
                    const control = self.control orelse {
                        try self.refuse(w, Errors.unknown_command, "COM_STATISTICS is not available");
                        return .done;
                    };
                    var line: [256]u8 = undefined;
                    const start = try w.packet();
                    try w.bytes(control.statistics(control.context, &line));
                    try w.finish(start);
                },
                0x0c => { // COM_PROCESS_KILL
                    if (body.len != 4) return error.MalformedPacket;
                    self.failed = false;
                    try self.killThread(db, w, .{ .id = readLe(body[0..4]), .query_only = false }, 0);
                },
                0x0e => { // COM_PING
                    if (body.len != 0) return error.MalformedPacket;
                    try self.ok(db, w, 0, 0, "", 0);
                },
                0x11 => reply.close = !try self.changeUser(db, body, w),
                0x16 => try self.prepare(db, body, w),
                0x17 => return self.execute(db, body, w),
                0x18 => { // COM_STMT_SEND_LONG_DATA: never answered
                    if (body.len < 6) return error.MalformedPacket;
                    if (self.statements.find(@intCast(readLe(body[0..4])))) |slot| {
                        const parameter: u16 = @intCast(readLe(body[4..6]));
                        if (parameter < slot.parameters) self.statements.addLong(slot, parameter, body[6..]) else slot.long_failed = true;
                    }
                },
                0x19 => { // COM_STMT_CLOSE: never answered
                    if (body.len != 4) return error.MalformedPacket;
                    if (self.statements.find(@intCast(readLe(body[0..4])))) |slot| self.statements.close(slot);
                },
                0x1a => { // COM_STMT_RESET
                    if (body.len != 4) return error.MalformedPacket;
                    self.failed = false;
                    const slot = self.statements.find(@intCast(readLe(body[0..4]))) orelse {
                        try self.unknownStatement(w, "mysqld_stmt_reset");
                        return .done;
                    };
                    self.statements.dropLong(slot);
                    self.statements.dropCursor(slot);
                    try self.ok(db, w, 0, 0, "", 0);
                },
                0x1b => { // COM_SET_OPTION
                    if (body.len != 2 or readLe(body[0..2]) > 1) return error.MalformedPacket;
                    self.multi = readLe(body[0..2]) == 0;
                    try self.terminator(db, w, 0);
                },
                0x1c => return self.fetch(db, body, w),
                0x1f => { // COM_RESET_CONNECTION
                    if (body.len != 0) return error.MalformedPacket;
                    self.resetState(db);
                    self.failed = false;
                    try self.ok(db, w, 0, 0, "", 0);
                },
                else => try self.refuse(w, Errors.unknown_command, "Unsupported MySQL command"),
            }
            return .done;
        }

        /// A packet, or chain of 0xffffff-byte packets, longer than the
        /// input buffer: its bytes are dropped as they arrive.
        const Drain = struct { active: bool = false, left: usize = 0, chained: bool = false, sequence: u8 = 0 };

        fn drained(self: *Self, input: []const u8, out: []u8) Error!Reply {
            const drain = &self.drain;
            var at: usize = 0;
            while (true) {
                const skipped = @min(drain.left, input.len - at);
                drain.left -= skipped;
                at += skipped;
                if (drain.left != 0) return .{ .consumed = at };
                if (!drain.chained) break;
                if (input.len - at < 4) return .{ .consumed = at };
                if (input[at + 3] != drain.sequence) return error.InvalidSequence;
                drain.left = @intCast(readLe(input[at..][0..3]));
                drain.chained = drain.left == P.max_payload;
                drain.sequence +%= 1;
                at += 4;
            }
            var w: Writer = .{ .output = out, .sequence = drain.sequence };
            drain.active = false;
            try self.refuse(&w, Errors.packet_too_large, Errors.packet_too_large.text);
            return .{ .consumed = at, .written = w.pos };
        }

        pub fn handle(self: *Self, db: *DB, input: []const u8, out: []u8) Error!Reply {
            // MySQL BIT clients assign booleans as integer 0/1 (design §4.2).
            if (@hasField(DB, "dialect")) db.dialect = .mysql;
            if (!self.greeted or self.closed) return error.InvalidState;
            if (self.drain.active) return self.drained(input, out);
            if (input.len < 4) return .{};
            const length: usize = @intCast(readLe(input[0..3]));
            const commanding = self.authenticated and !self.changing;
            if (length > max_request_bytes - 4) {
                if (!commanding) return error.RequestTooLarge;
                if (input[3] != 0) return error.InvalidSequence;
                self.drain = .{ .active = true, .left = length, .chained = length == P.max_payload, .sequence = 1 };
                const reply = try self.drained(input[4..], out);
                return .{ .consumed = reply.consumed + 4, .written = reply.written };
            }
            if (length > input.len - 4) return .{};
            const expected: u8 = if (commanding) 0 else self.sequence;
            if (input[3] != expected) return error.InvalidSequence;
            if (out.len < try self.requiredCapacity()) return error.BufferTooSmall;
            const results = self.charsets.results;
            var writer: Writer = .{ .output = out, .sequence = expected +% 1, .charset = if (results != null and results.?.charset == .latin1) .latin1 else .utf8mb4 };
            const payload = input[4..][0..length];
            var reply: Reply = .{ .consumed = length + 4 };
            if (!commanding) {
                reply.close = !try self.authenticate(db, payload, &writer, &reply);
                self.sequence = writer.sequence;
                if (reply.close) self.clearSecrets();
            } else {
                if (payload.len == 0) return error.MalformedPacket;
                if (self.continuingResponse()) writer.sequence = self.out_sequence;
                switch (try self.dispatch(db, payload, &writer, &reply)) {
                    .parked => {
                        // Nothing consumed or written: the caller delivers
                        // the same packet again later.
                        return .{ .blocked = true };
                    },
                    .partial => {
                        reply.consumed = 0;
                        self.out_sequence = writer.sequence;
                    },
                    .done => {},
                }
                reply.close = reply.close or self.quit;
            }
            reply.written = writer.pos;
            self.closed = reply.close;
            return reply;
        }
    };
}
