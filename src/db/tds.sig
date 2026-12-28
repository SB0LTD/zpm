//! Bounded allocation-free TDS 7.2-7.4 and TDS 8.0 (strict) endpoint.
//!
//! PRELOGIN, LOGIN7, SQL batches, RPCs (sp_executesql, the sp_prepare and
//! sp_cursor families, the two describe procedures), transaction manager
//! requests, bulk load, attention and connection reset. Wire values, types,
//! error numbers, session statements, RPC arguments, prepared handles, bulk
//! rows, column origins and descriptions are in tds_*.sig; this file is the
//! session that runs them. MARS, integrated and federated authentication, table-valued
//! parameters, CLR types and Always Encrypted are refused.
//!
//! Without configureAuthentication, login is empty-password local trust; the
//! server owner must restrict access. With it, LOGIN7 passwords are checked
//! against SCRAM-SHA-256 verifiers (scram.Source) and are accepted only on an
//! encrypted connection:
//! - offerEncryption: PRELOGIN answers ENCRYPT_ON/ENCRYPT_REQ (the whole
//!   session is encrypted) and returns Reply.start_tls; the owner carries the
//!   TLS handshake in PRELOGIN (0x12) packets, then TLS records directly.
//! - enterStrict: TDS 8 strict, TLS was negotiated before the first packet.
//! A client that cannot encrypt is refused before it sends a password.
//! Source: Microsoft [MS-TDS], sections 2.2.4–2.2.7.
const std = @import("std");
const scram = @import("scram");
const wire = @import("tds_wire.sig");
const errors = @import("tds_errors.sig");
const types = @import("tds_types.sig");
const results = @import("tds_result.sig");
const settings = @import("tds_session.sig");
const calls = @import("tds_rpc.sig");
const prepared = @import("tds_prepared.sig");
const bulk_load = @import("tds_bulk.sig");
const description = @import("tds_describe.sig");
const origin_data = @import("tds_origins.sig");
const bulk_copy = @import("tds_bulkcopy.sig");

/// The largest request (all packets of one message), its text as UTF-8 and
/// one engine statement. A bulk load has no limit but one row's size.
pub const max_request_bytes: usize = 262144;
pub const max_batch_bytes: usize = 131072;
pub const max_statement_bytes: usize = 65536;
pub const max_parameters: usize = calls.max_parameters;
/// `blocked`: the statement is parked on a lock (consumed = written = 0);
/// call again when the store reports progress.
/// An answer larger than the output buffer comes in parts: while
/// `Session.continuing()`, call handle() again (with the input that is
/// there, maybe none) after `written` has room again.
/// `start_tls`: send the `written` plaintext PRELOGIN response, then run the
/// TLS handshake inside PRELOGIN packets before delivering further input.
pub const Reply = struct { consumed: usize = 0, written: usize = 0, close: bool = false, blocked: bool = false, start_tls: bool = false };

/// Password logins: where verifiers come from and whether the verified
/// username must bind a SQL login role (DB.bindAuthenticatedRole).
/// `catalog` also uses catalog-stored role passwords (scram.lookupCatalog).
pub const Authentication = struct {
    source: scram.Source,
    bind_role: bool = false,
    catalog: bool = false,
};
pub const Encryption = enum { unavailable, offered, strict };
const encrypt_off = 0;
const encrypt_on = 1;
const encrypt_not_sup = 2;
const encrypt_req = 3;

/// LOGIN7 password obfuscation is reversible: XOR 0xA5, then swap nibbles.
pub fn deobfuscate(source: []const u8, target: []u8) void {
    for (source, target[0..source.len]) |byte, *out| {
        const plain = byte ^ 0xa5;
        out.* = (plain << 4) | (plain >> 4);
    }
}
/// WouldBlock never leaves handle(); it becomes Reply.blocked.
pub const Error = wire.Error;
const DeclarationError = Error || error{ DuplicateVariable, DeclarationCapacity, IntegerOverflow, BadDeclaration };
const le = wire.le;
const be16 = wire.be16;
const fromUtf16 = wire.fromUtf16;
const unicodeEqual = wire.unicodeEqual;
const equal = wire.equal;
const nameByte = wire.nameByte;
const joins = wire.joins;
const whitespace = wire.whitespace;
const trimSpace = wire.trimSpace;
const takeBatchWord = wire.takeBatchWord;
const append = wire.append;
const Writer = wire.Writer;
const Parameter = calls.Parameter;

/// The one database of a server (USE and LOGIN7 accept no other).
const database_name = "ramsql";
/// Free output a step wants before it takes the engine's queued notices
/// (they cannot be put back).
const notice_room: usize = 32768;

/// What the session is answering.
const Work = enum { none, batch, rpc, bulk };
/// The next step of that answer. Every step either writes a whole number of
/// tokens and moves on, or changes nothing (its output is taken back), so
/// an answer can stop anywhere between two steps and go on in a later
/// handle() call.
const Phase = enum {
    /// Read the next RPC of the request.
    call,
    /// DONE tokens of the batch's leading DECLAREs.
    declared,
    /// Run the next statement of the text.
    statement,
    /// Run the next command of an API server cursor.
    cursor,
    /// Answer from the statement's description, without running it.
    describe,
    /// Transaction change, messages, COLMETADATA or the DONE of a
    /// statement without rows.
    result,
    rows,
    problem,
    /// Evaluate the output parameters.
    outputs,
    /// Return status, output parameters and DONEPROC; a batch's last DONE.
    finish,
    /// A transaction ended and the next one begins at once.
    restart,
    /// Rows of a bulk load.
    bulk,
    /// Take the T-SQL runner's next event, and tell it.
    front,
    event,
};

const Problem = struct {
    number: u32 = 0,
    class: u8 = 16,
    state: u8 = 1,
    line: u32 = 1,
    length: usize = 0,
    /// The statements after the failed one do not run.
    ends: bool = true,
};

/// An argument's name as the caller wrote it (at most 128 UTF-16 units).
const ReturnedName = struct {
    bytes: [128 * 4]u8 = undefined,
    len: usize = 0,

    fn set(self: *ReturnedName, name: []const u8) void {
        self.len = @min(name.len, self.bytes.len);
        @memcpy(self.bytes[0..self.len], name[0..self.len]);
    }

    fn slice(self: *const ReturnedName) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// The RPC at hand.
const Call = struct {
    procedure: calls.Procedure = .user,
    /// Arguments of the procedure itself (calls.Role).
    handle: ?i64 = null,
    cursor: ?i64 = null,
    scroll: i64 = 0,
    concurrency: i64 = 0,
    options: i64 = 0,
    fetch: i64 = 0,
    row: i64 = 0,
    count: i64 = 0,
    returned: [calls.role_count]bool = @splat(false),
    /// The names the caller gave those: tedious looks for its own.
    returned_names: [calls.role_count]ReturnedName = @splat(.{}),
    has_statement: bool = false,
    /// Bytes of parameter text (names and literals) in rpc_values, and of
    /// the declarations at its start.
    values_len: usize = 0,
    declared_len: usize = 0,
    supplied: usize = 0,
    /// Cursor commands done.
    stage: u8 = 0,
    /// SET FMTONLY and SET NO_BROWSETABLE inside a call end with it.
    format_only: bool = false,
    browse: bool = false,
    window: prepared.Window = .{ .first = 0, .count = 0 },
    /// What the T-SQL runner told of the text without running it, and where
    /// the engine's statement stands in rpc_expanded.
    preview: enum { none, reading, found, empty } = .none,
    preview_start: usize = 0,
    preview_len: usize = 0,
    /// It is the only statement of the text.
    alone: bool = false,
    status: i32 = 0,
    failed: bool = false,
    no_metadata: bool = false,
};

const Bulk = struct {
    /// INSERT BULK ran; its rows come in BulkLoad packets.
    expected: bool = false,
    opened: bool = false,
    described: bool = false,
    /// A row waits for a lock in the engine.
    waiting: bool = false,
    failed: bool = false,
    /// The last packet of the stream is in `message`.
    final: bool = false,
    ended: bool = false,
    /// Read bytes of `message`.
    position: usize = 0,
};

/// What the columns' origins are for: only COLMETADATA's flags, or TABNAME
/// and COLINFO as well.
const OriginUse = enum { none, flags, tables };

/// A DONE of the T-SQL runner's statement: whether more follows is known
/// with the next event only.
const Held = struct { token: u8, flags: u16 = 0, command: u16 = 0, count: u64 = 0 };

/// Parameters a `SELECT @a = ..., @b = ...` assigns, in column order.
const Targets = struct { items: [64]u16 = undefined, count: usize = 0 };
/// Variables of a statement that nobody declared, in order of appearance.
const Undeclared = struct {
    names: [max_parameters]struct { start: u32, len: u16 } = undefined,
    count: usize = 0,
};

pub fn Session(comptime DB: type) type {
    return struct {
        const Self = @This();
        const State = enum { prelogin, login, ready, closed };
        state: State = .prelogin,
        auth: ?Authentication = null,
        encryption: Encryption = .unavailable,
        /// TLS protects this connection (negotiated in PRELOGIN or strict).
        encrypted: bool = false,
        packet_size: usize = 4096,
        version: u32 = 0x74000004,
        message: [max_request_bytes]u8 = undefined,
        message_len: usize = 0,
        message_type: u8 = 0,
        /// The message outgrew `message`: its rest is dropped and refused.
        message_dropped: bool = false,
        /// The text of the batch or of the RPC's statement.
        query: [max_batch_bytes]u8 = undefined,
        /// Parameter names (their declarations), then their literals.
        ///
        /// While a T-SQL runner has a text at hand it keeps its variables and
        /// the texts of procedures here, and the engine's statement in
        /// rpc_expanded (frontBuffers). The two uses never meet: the codec
        /// reads names and literals before the runner's first step only
        /// (startFront copies them to `scratch`), and between that step and
        /// the runner's end it writes neither. Afterwards names and values of
        /// output parameters are read from the runner (`front_ran`), before
        /// the next call or batch begins.
        rpc_values: [max_batch_bytes]u8 = undefined,
        /// The statement at hand with its parameters' values.
        rpc_expanded: [max_statement_bytes]u8 = undefined,
        rpc_parameters: [max_parameters]Parameter = undefined,
        /// Values that came in chunks, cursor commands, value formatting,
        /// column origins, the T-SQL runner's working memory: one at a time.
        scratch: [scratch_bytes]u8 align(8) = undefined,
        prepared: prepared.Store = .{},
        result: DB.Result = .{},
        columns: results.Columns(DB) = .{},
        /// Whether `scratch` holds the origins of the columns at hand.
        origin_use: OriginUse = .none,

        front: Front = .{},
        front_event: FrontEvent = if (has_front_end) undefined else {},
        front_held: ?Held = null,
        /// The rows at hand are the runner's.
        front_rows: bool = false,
        /// The runner has the parameters of the request at hand.
        front_ran: bool = false,
        /// A transaction ended and SET CURSOR_CLOSE_ON_COMMIT is ON.
        cursors_due: bool = false,
        /// The line of the request the runner's text begins on.
        front_line: u32 = 1,
        /// The runner lets other sessions run before it goes on.
        pausing: bool = false,

        // The request at hand.
        work: Work = .none,
        phase: Phase = .statement,
        /// This step ended the work without an answer (more packets, or
        /// the client's Attention, follow).
        quiet: bool = false,
        /// Packet id of the answer's next packet.
        response_id: u8 = 1,
        /// `query[0..body_len]` and the byte its next statement starts at.
        body_len: usize = 0,
        position: usize = 0,
        /// The whole text is one unit for the engine (settings.procedural).
        whole: bool = false,
        parameter_count: usize = 0,
        /// The parameters are the batch's DECLAREd variables: their names
        /// are in `query`, not in `rpc_values`.
        declared_in_query: bool = false,
        declared_done: usize = 0,
        /// The statement text the engine ran: rpc_expanded[0..text_len], or
        /// query[text_start..][0..text_len].
        text_expanded: bool = false,
        text_start: usize = 0,
        text_len: usize = 0,
        targets: Targets = .{},
        /// The RPC request: bytes of `message` and the next RPC in them.
        request_len: usize = 0,
        rpc_position: usize = 0,
        call: Call = .{},
        /// The rows are a server cursor's: each ends with ROWSTAT.
        cursor_rows: bool = false,
        streaming: bool = false,
        last_batch: bool = true,
        row: usize = 0,
        sent: u64 = 0,
        notices_due: bool = false,
        /// The last DONE promised more, or none was sent yet.
        open_done: bool = true,
        problem: Problem = .{},
        problem_text: [2048]u8 = undefined,
        bulk: Bulk = .{},
        bulk_columns: bulk_load.Columns = .{},

        // The session.
        /// The client knows of an open transaction, under `descriptor`.
        transaction_told: bool = false,
        descriptor: u64 = 0,
        /// The open transaction's end is a rollback, not a commit.
        rolled_back: bool = false,
        /// BEGIN TRAN inside a transaction only counts (@@TRANCOUNT - 1).
        nesting: u32 = 0,
        nocount: bool = false,
        /// SET FMTONLY ON: statements answer with their columns only.
        format_only: bool = false,
        /// SET NO_BROWSETABLE ON: answers name tables and keys.
        browse: bool = false,
        text_size: usize = 0x7fffffff,
        close_cursors: bool = false,
        /// The client reads VARCHAR as UTF-8 (UTF8_SUPPORT).
        utf8: bool = false,
        /// The client asked for the running statement's cancellation; its
        /// Attention packet is still in the input.
        attention: bool = false,
        /// A request ended for its Attention packet, which is still to be
        /// read: its message was not ended.
        unfinished: bool = false,
        reset_done: bool = false,

        /// `self.* = .{}` without embedding the session's default image
        /// (DB.mem_init, the engine's sql.mem_init; doubles assign `.{}`).
        pub fn initInPlace(self: *Self) void {
            if (comptime @hasDecl(DB, "mem_init")) DB.mem_init.initInPlace(Self, self) else self.* = .{};
        }

        pub fn responseCapacity() usize {
            // Includes UTF-16 expansion plus every packet/metadata header. The
            // minimum negotiated packet size is 512, so headers add < 1.6%.
            if (@hasDecl(DB.Result, "storageBytesFor")) return responseCapacityFor(DB.Result.default_row_capacity) catch unreachable;
            return @sizeOf(DB.Result) * 3 + 4096;
        }

        pub fn responseCapacityFor(row_capacity: usize) Error!usize {
            const bytes = if (@hasDecl(DB.Result, "storageBytesFor")) DB.Result.storageBytesFor(row_capacity) catch return error.BufferTooSmall else @sizeOf(DB.Result);
            const multiplied = @mulWithOverflow(bytes, 3);
            const total = @addWithOverflow(multiplied[0], 4096);
            if (multiplied[1] != 0 or total[1] != 0) return error.BufferTooSmall;
            return total[0];
        }

        pub fn requiredCapacity(self: *const Self) Error!usize {
            return responseCapacityFor(self.result.boundRows());
        }

        pub fn begin(_: *Self, _: []u8) Error!usize {
            return 0;
        }

        /// Require LOGIN7 passwords checked against `auth.source`.
        pub fn configureAuthentication(self: *Self, auth: Authentication) Error!void {
            if (self.state != .prelogin or self.auth != null) return error.InvalidState;
            self.auth = auth;
        }

        /// TLS is available: PRELOGIN negotiates it.
        pub fn offerEncryption(self: *Self) Error!void {
            if (self.state != .prelogin or self.message_len != 0) return error.InvalidState;
            if (self.encryption == .unavailable) self.encryption = .offered;
        }

        /// TDS 8 strict: TLS was negotiated before the first TDS packet.
        pub fn enterStrict(self: *Self) Error!void {
            if (self.state != .prelogin or self.message_len != 0) return error.InvalidState;
            self.encryption = .strict;
            self.encrypted = true;
        }

        pub fn awaitingPrelogin(self: *const Self) bool {
            return self.state == .prelogin and self.message_len == 0 and self.encryption == .offered;
        }

        /// PRELOGIN and LOGIN7 did not complete within the server's time
        /// limit: one ERROR token under the number SQL Server logs for a
        /// login that timed out (17830). The session is closed; the owner
        /// sends the packet and closes the connection.
        pub fn loginTimeout(self: *Self, out: []u8) Error!usize {
            if (self.state != .prelogin and self.state != .login) return error.InvalidState;
            var writer: Writer = .{ .out = out, .packet_size = self.packet_size };
            try writer.open();
            try writer.failure(17830, "The login did not complete within the server's login time limit; the connection has been closed.");
            writer.seal(true);
            self.state = .closed;
            // A partly received LOGIN7 holds the obfuscated password.
            std.crypto.secureZero(u8, self.message[0..self.message_len]);
            self.message_len = 0;
            return writer.pos;
        }

        /// The answer at hand is not complete: call handle() again as soon
        /// as its output buffer has room, without waiting for input.
        pub fn continuing(self: *const Self) bool {
            return self.work != .none or self.attention;
        }

        /// The owner saw an Attention packet behind the request that is
        /// running or parked and cancels it (Connection.requestCancel).
        /// The packet itself still goes through handle().
        pub fn noteAttention(self: *Self) void {
            if (self.work != .none) self.attention = true;
        }

        fn prelogin(self: *Self, source: []const u8, writer: *Writer, reply: *Reply) Error!bool {
            var position: usize = 0;
            var encryption: u8 = 2;
            var found_encryption = false;
            var seen: [256]bool = @splat(false);
            while (true) {
                if (position >= source.len) return error.MalformedPacket;
                const token = source[position];
                if (token == 0xff) break;
                if (source.len - position < 5 or seen[token]) return error.MalformedPacket;
                seen[token] = true;
                const offset = be16(source[position + 1 ..][0..2]);
                const len = be16(source[position + 3 ..][0..2]);
                if (offset > source.len or len > source.len - offset) return error.MalformedPacket;
                if (token == 1) {
                    if (len != 1) return error.MalformedPacket;
                    encryption = source[offset];
                    found_encryption = true;
                }
                position += 5;
            }
            // Every option points beyond the complete option table.
            var entry: usize = 0;
            while (entry < position) : (entry += 5) if (be16(source[entry + 1 ..][0..2]) < position + 1) return error.MalformedPacket;
            if (!found_encryption or encryption > 3) return error.MalformedPacket;
            // Server ENCRYPTION per [MS-TDS] 2.2.6.5: ON/REQ encrypt the whole
            // session. A client that cannot encrypt gets REQ and closes
            // before sending a password; local trust keeps NOT_SUP.
            var answer: u8 = encrypt_not_sup;
            var close = false;
            switch (self.encryption) {
                .unavailable => close = encryption == encrypt_on or encryption == encrypt_req,
                .offered => if (encryption == encrypt_not_sup) {
                    if (self.auth != null) {
                        answer = encrypt_req;
                        close = true;
                    }
                } else {
                    answer = if (encryption == encrypt_off) encrypt_req else encrypt_on;
                    reply.start_tls = true;
                },
                // Already inside TLS: nothing further to negotiate.
                .strict => answer = if (encryption == encrypt_not_sup) encrypt_not_sup else encrypt_on,
            }
            try writer.bytes(&.{ 0, 0, 16, 0, 6, 1, 0, 22, 0, 1, 4, 0, 23, 0, 1, 0xff });
            try writer.bytes(&.{ 16, 0, 0, 0, 0, 0, answer, 0 }); // version, ENCRYPTION, MARS disabled
            if (reply.start_tls) self.encrypted = true;
            self.state = if (close) .closed else .login;
            return close;
        }

        const Features = struct { federated: bool = false, utf8: bool = false };

        /// Walk LOGIN7's FeatureExt block (MS-TDS 2.2.6.4): ibExtension points
        /// to a DWORD offset of FEATUREEXT entries (id, DWORD length, data)
        /// ending in 0xFF. Report FEDAUTH (0x02) and UTF8_SUPPORT (0x0A);
        /// other features go unacknowledged, which tells the client they
        /// are off.
        fn loginFeatures(source: []const u8) Error!Features {
            var found: Features = .{};
            const pointer: usize = @intCast(le(source[56..58]));
            if (@as(usize, @intCast(le(source[58..60]))) < 4 or pointer < 94 or pointer > source.len - 4) return error.MalformedPacket;
            var at: usize = @intCast(le(source[pointer..][0..4]));
            if (at < 94) return error.MalformedPacket;
            while (true) {
                if (at >= source.len) return error.MalformedPacket;
                const feature = source[at];
                if (feature == 0xff) return found;
                if (source.len - at < 5) return error.MalformedPacket;
                const length: usize = @intCast(le(source[at + 1 ..][0..4]));
                if (length > source.len - at - 5) return error.MalformedPacket;
                if (feature == 0x02) found.federated = true;
                if (feature == 0x0a) found.utf8 = true;
                at += 5 + length;
            }
        }

        fn loginField(source: []const u8, offset: usize) Error![]const u8 {
            const start: usize = @intCast(le(source[offset..][0..2]));
            const count: usize = @intCast(le(source[offset + 2 ..][0..2]));
            if (count == 0) return source[0..0];
            if (start < 94 or start > source.len or count * 2 > source.len - start) return error.MalformedPacket;
            return source[start..][0 .. count * 2];
        }

        /// Check the LOGIN7 SQL login against the configured verifiers and
        /// bind its role. Unknown users and wrong passwords do the same work.
        const LoginOutcome = enum { accepted, failed, cannot_login, too_many, no_connect };

        fn verifyLogin(self: *Self, db: *DB, auth: Authentication, user_field: []const u8, password_field: []const u8) Error!LoginOutcome {
            _ = self;
            var user_buffer: [512]u8 = undefined;
            const user = fromUtf16(user_field, &user_buffer) catch return .failed;
            var obfuscated: [256]u8 = undefined;
            defer std.crypto.secureZero(u8, &obfuscated);
            var password_buffer: [512]u8 = undefined;
            defer std.crypto.secureZero(u8, &password_buffer);
            if (password_field.len > obfuscated.len) return .failed;
            deobfuscate(password_field, &obfuscated);
            const password = fromUtf16(obfuscated[0..password_field.len], &password_buffer) catch return .failed;
            var lookup: scram.Lookup = .{};
            defer std.crypto.secureZero(u8, std.mem.asBytes(&lookup));
            if (auth.catalog) scram.lookupCatalog(db, auth.source, user, &lookup) else auth.source.lookup(user, &lookup);
            if (!scram.verifyPassword(&lookup, password)) return .failed;
            if (auth.bind_role) {
                if (comptime !@hasDecl(DB, "bindAuthenticatedRole")) return .failed else {
                    db.bindAuthenticatedRole(lookup.verifier.identity()) catch |err| return switch (err) {
                        error.RoleCannotLogin => .cannot_login,
                        error.TooManyConnectionsForRole, error.TooManyConnectionsForDatabase => .too_many,
                        error.InsufficientPrivilege, error.DatabaseConnectionsDisabled => .no_connect,
                        else => .failed,
                    };
                    if (comptime @hasDecl(DB, "finalizePostgresLogin")) db.finalizePostgresLogin();
                }
            }
            return .accepted;
        }

        fn login(self: *Self, db: *DB, source: []const u8, writer: *Writer) Error!bool {
            if (source.len < 94 or le(source[0..4]) != source.len) return error.MalformedPacket;
            const version: u32 = @intCast(le(source[4..8]));
            // A strict (TDS 8.0) login names version 8.0 and is 7.4 in all
            // that follows.
            const strict = version == 0x08000000 and self.encryption == .strict;
            switch (version) {
                0x72090002, 0x730a0003, 0x730b0003, 0x74000004 => {},
                else => if (!strict) {
                    try writer.failure(18456, "RAMSQL supports TDS 7.2 through 7.4, and 8.0 on a strict connection");
                    return true;
                },
            }
            // Bound every variable-length field before accessing any contents.
            inline for (.{ 36, 40, 44, 48, 52, 60, 64, 68, 82, 86 }) |offset| _ = try loginField(source, offset);
            // OptionFlags2 0x80 is integrated security and OptionFlags3 0x01 a
            // password change; OptionFlags3 0x10 (fExtension) only announces a
            // FeatureExt block, where FEDAUTH is the federated login.
            const extension = source[27] & 0x10 != 0;
            const features: Features = if (extension) try loginFeatures(source) else .{};
            const integrated = source[25] & 0x80 != 0 or source[27] & 0x01 != 0 or le(source[80..82]) != 0 or le(source[90..94]) != 0 or
                (try loginField(source, 86)).len != 0 or features.federated;
            const password = try loginField(source, 44);
            if (self.auth == null and (integrated or password.len != 0)) {
                try writer.failure(18456, "RAMSQL local trust requires empty password; integrated and federated authentication are unavailable");
                return true;
            }
            if (integrated) {
                try writer.failure(18456, "Login failed: integrated and federated authentication are unavailable; use a SQL login");
                return true;
            }
            if (self.auth != null and !self.encrypted) {
                try writer.failure(18456, "Login failed: RAMSQL accepts passwords only on an encrypted connection");
                return true;
            }
            if ((try loginField(source, 82)).len != 0) {
                try writer.failure(18456, "Attaching databases is unavailable");
                return true;
            }
            const database = try loginField(source, 68);
            if (self.auth) |auth| {
                switch (try self.verifyLogin(db, auth, try loginField(source, 40), password)) {
                    .accepted => {},
                    .failed => {
                        try writer.failure(18456, "Login failed for user");
                        return true;
                    },
                    // SQL Server's disabled login.
                    .cannot_login => {
                        try writer.failure(18470, "Login failed for user. Reason: The account is disabled.");
                        return true;
                    },
                    .too_many => {
                        try writer.failure(18456, "Login failed for user. Reason: too many connections for role");
                        return true;
                    },
                    .no_connect => {
                        try writer.failure(4060, "Cannot open database \"ramsql\" requested by the login. The login failed.");
                        return true;
                    },
                }
            }
            if (database.len != 0 and !unicodeEqual(database, database_name)) {
                try writer.failure(4060, "Unknown database; use " ++ database_name);
                return true;
            }
            // As SQL Server: 0 asks for the server default; other sizes are
            // clamped to 512..32767 and the chosen size is reported below.
            const requested: u64 = le(source[8..12]);
            const packet_size: usize = if (requested == 0) 4096 else @intCast(std.math.clamp(requested, 512, 32767));
            self.version = if (strict) 0x74000004 else version;
            self.packet_size = packet_size;
            self.utf8 = features.utf8;
            // DB_NAME() and USE know the database by its name here.
            if (comptime @hasDecl(DB, "startupParameter")) db.startupParameter("database", database_name) catch {};
            // HOST_NAME() and APP_NAME().
            if (comptime has_front_end) inline for (.{ .{ 36, "workstation" }, .{ 48, "application" } }) |item| {
                var buffer: [512]u8 = undefined;
                const field = try loginField(source, item[0]);
                if (fromUtf16(field[0..@min(field.len, 256)], &buffer)) |text| @field(self.front, item[1]).set(text) else |_| {}
            };
            // Keep this login response within the original 4096-byte packet.
            try writer.byte(0xad);
            try writer.number(22, 2); // fixed 10 + 6 UTF-16 product characters
            try writer.byte(1);
            try writer.big(version);
            try writer.byte(6);
            try writer.unicode("RAMSQL");
            try writer.bytes(&.{ 16, 0, 0, 0 });
            try writer.change(1, database_name, "");
            try writer.message(0xab, 5701, 2, 0, "Changed database context to '" ++ database_name ++ "'.", 1);
            try writer.change(2, "us_english", "");
            try writer.message(0xab, 5703, 1, 0, "Changed language setting to us_english.", 1);
            // The server's collation (ENVCHANGE 7), as bytes.
            try writer.bytes(&.{ 0xe3, 8, 0, 7, 5 });
            try writer.bytes(&wire.collation);
            try writer.byte(0);
            // Packet-size ENVCHANGE (type 4), new then old size in characters.
            var new_text: [10]u8 = undefined;
            var old_text: [10]u8 = undefined;
            const new_size = std.fmt.bufPrint(&new_text, "{d}", .{packet_size}) catch unreachable;
            const old_size = std.fmt.bufPrint(&old_text, "{d}", .{requested}) catch unreachable;
            try writer.change(4, new_size, old_size);
            // FEATUREEXTACK: UTF8_SUPPORT is on; every other requested
            // extension is off.
            if (extension) {
                try writer.byte(0xae);
                if (features.utf8) try writer.bytes(&.{ 0x0a, 1, 0, 0, 0, 1 });
                try writer.byte(0xff);
            }
            try writer.done(0, 0);
            self.state = .ready;
            return false;
        }

        fn allHeaders(source: []const u8) Error![]const u8 {
            if (source.len < 4) return error.MalformedPacket;
            const total: usize = @intCast(le(source[0..4]));
            if (total < 4 or total > source.len) return error.MalformedPacket;
            var position: usize = 4;
            var transaction = false;
            var seen: [4]bool = @splat(false);
            while (position < total) {
                if (total - position < 6) return error.MalformedPacket;
                const length: usize = @intCast(le(source[position..][0..4]));
                const kind: usize = @intCast(le(source[position + 4 ..][0..2]));
                if (length < 6 or length > total - position or kind == 0 or kind >= seen.len or seen[kind]) return error.MalformedPacket;
                seen[kind] = true;
                if (kind == 2) {
                    if (length != 18) return error.MalformedPacket;
                    transaction = true;
                }
                position += length;
            }
            if (!transaction) return error.MalformedPacket;
            return source[total..];
        }

        fn txStatus(db: *DB) u8 {
            return if (@hasDecl(DB, "transactionStatus")) db.transactionStatus() else 'I';
        }

        fn blockedError(err: anyerror) bool {
            return err == error.WouldBlock;
        }

        // ---- what the engine offers ---------------------------------------

        const has_streams = @hasDecl(DB, "executeStreaming") and @hasDecl(DB, "nextResultBatchFor") and @hasDecl(DB, "finishResultStream");
        const has_transactions = @hasDecl(DB, "beginTransaction") and @hasDecl(DB, "commitTransaction") and @hasDecl(DB, "rollbackTransaction");
        const has_reports = @hasDecl(DB, "errorReport") and @hasDecl(DB, "ErrorReport") and DB.ErrorReport != void;
        const has_notices = @hasDecl(DB, "takeNotice");
        const has_copy = @hasDecl(DB, "copyBeginWith") and @hasDecl(DB, "copyRow") and @hasDecl(DB, "copyEnd");
        const has_cursors = @hasDecl(DB, "describeCursor");
        /// The connection has a T-SQL front end (DB.runs_tsql): a runner,
        /// DB.TsqlRunner, that takes batches, sp_executesql's statements
        /// and procedure calls and tells what they do event by event
        /// (core/sql/tsql_runner.sig). It owns variables, BEGIN/COMMIT TRAN
        /// nesting, SET options and stored procedures. Without it the text
        /// is the engine's own SQL with its SQL Server additions.
        /// `execute` takes the engine's SQL either way.
        const has_front_end = @hasDecl(DB, "runs_tsql") and DB.runs_tsql;
        const Front = if (has_front_end) DB.TsqlRunner else struct {};
        const FrontEvent = if (has_front_end) @typeInfo(@typeInfo(@TypeOf(Front.next)).@"fn".return_type.?).error_union.payload else void;
        const literal_names: types.Names = .engine;
        const scratch_bytes = if (has_front_end) @max(131072, @sizeOf(Front.Scratch)) else 131072;

        const Origins = origin_data.Origins(@typeInfo(@FieldType(DB.Result, "column_types")).array.len);

        fn originStore(self: *Self) *Origins {
            comptime if (@sizeOf(Origins) > scratch_bytes or @alignOf(Origins) > 8) @compileError("the column origins do not fit in the session's scratch");
            return @ptrCast(@alignCast(&self.scratch));
        }

        /// Asks the engine where the columns of `text` come from. It binds
        /// the statement for that, so only answers that say it ask; see
        /// tds_origins.sig. The answer stays in `scratch` until the
        /// metadata is written.
        fn originate(self: *Self, db: *DB, text: []const u8, use: OriginUse) void {
            self.origin_use = .none;
            if (comptime !@hasDecl(DB, "columnOrigins")) return;
            const store = self.originStore();
            store.clear();
            db.columnOrigins(text, store, Origins.take);
            self.origin_use = use;
        }

        /// The origins of the result at hand, when the engine named them.
        fn knownOrigins(self: *Self) ?*const Origins {
            if (self.origin_use == .none) return null;
            const store = self.originStore();
            return if (store.known(self.columns.count)) store else null;
        }

        /// Puts the origins into the planned columns' flags.
        fn flagColumns(self: *Self) void {
            const known = self.knownOrigins();
            for (self.columns.items[0..self.columns.count], 0..) |*column, index| {
                if (known) |store| column.flags = store.flags(index, self.origin_use == .tables);
                // RAMSQL's server cursors are read only.
                if (self.cursor_rows) column.flags &= ~(origin_data.Flag.read_write | origin_data.Flag.unknown);
            }
        }

        fn parked(db: *DB) bool {
            return if (comptime @hasDecl(DB, "blocked")) db.blocked() else false;
        }

        fn valueSession(db: *DB) @TypeOf(DB.Result.default_session) {
            return if (comptime @hasDecl(DB, "valueSession")) db.valueSession() else DB.Result.default_session;
        }

        /// Runs a command of the codec's own, written in PostgreSQL's SQL.
        fn internal(self: *Self, db: *DB, text: []const u8) anyerror!void {
            if (comptime !@hasField(DB, "dialect")) return db.execute(text, &self.result);
            const dialect = db.dialect;
            db.dialect = .postgres;
            defer db.dialect = dialect;
            try db.execute(text, &self.result);
        }

        fn streamActive(db: *DB) bool {
            return if (comptime has_streams) db.resultStreamActive() else false;
        }

        fn closeStream(self: *Self, db: *DB) void {
            if (comptime has_streams) db.closeResultStream();
            self.streaming = false;
        }

        fn wireOptions(self: *const Self) results.Options {
            const text_size: usize = if (comptime has_front_end) @intCast(@max(0, self.front.text_size)) else self.text_size;
            return .{ .version = self.version, .utf8 = self.utf8, .text_size = text_size };
        }

        fn quietCounts(self: *const Self) bool {
            return if (comptime has_front_end) self.front.nocount else self.nocount;
        }

        fn closesCursors(self: *const Self) bool {
            return if (comptime has_front_end) self.front.close_cursors else self.close_cursors;
        }

        // ---- failures -----------------------------------------------------

        /// Takes down an error of the codec's own under a SQL Server number.
        fn note(self: *Self, number: u32, class: u8, state: u8, comptime format: []const u8, arguments: anytype) void {
            const text = std.fmt.bufPrint(&self.problem_text, format, arguments) catch blk: {
                const short = "The request is not supported.";
                @memcpy(self.problem_text[0..short.len], short);
                break :blk self.problem_text[0..short.len];
            };
            self.problem = .{ .number = number, .class = class, .state = state, .length = text.len };
        }

        fn refuse(self: *Self, number: u32, class: u8, state: u8, comptime format: []const u8, arguments: anytype) error{Refused} {
            self.note(number, class, state, format, arguments);
            return error.Refused;
        }

        /// Whether SQL Server goes on with the batch after this error (it
        /// ends the statement only). Inside a transaction the engine's
        /// failed scope refuses the rest anyway, so the batch ends there.
        fn statementOnly(number: u32) bool {
            return switch (number) {
                515, 547, 2627, 2628, 8115, 8134 => true,
                else => false,
            };
        }

        /// Takes down `err` of the statement `text`, whose first line is
        /// line `line` of the request; the next step reports it. The text
        /// is copied: another session may run before it is written.
        fn fail(self: *Self, db: *DB, err: anyerror, text: []const u8, line: u32) void {
            self.stopFront(db);
            self.closeStream(db);
            if (err == error.QueryCanceled and self.attention) {
                // The client asked for this; its Attention packet is next
                // in the input and gets the answer.
                self.endWork();
                self.quiet = true;
                self.unfinished = true;
                return;
            }
            if (err != error.Refused) {
                const entry = errors.lookup(err);
                var message: []const u8 = "";
                var detail: []const u8 = "";
                var position: usize = 0;
                if (comptime has_reports) if (db.errorReport(err)) |report| {
                    message = report.text(.message);
                    detail = report.text(.detail);
                    position = report.position;
                };
                const described = errors.describe(entry, err, message, detail, &self.problem_text);
                self.problem = .{
                    .number = entry.number,
                    .class = entry.class,
                    .state = entry.state,
                    .length = described.len,
                    .line = line + errors.lineOf(text, position) - 1,
                };
            } else self.problem.line = line;
            const in_text = !self.cursor_rows and (self.phase == .statement or self.phase == .result or self.phase == .rows);
            self.problem.ends = !(in_text and statementOnly(self.problem.number) and txStatus(db) == 'I');
            self.notices_due = has_notices;
            self.phase = .problem;
        }

        fn endWork(self: *Self) void {
            if (self.work == .rpc) {
                self.format_only = self.call.format_only;
                self.browse = self.call.browse;
            }
            self.work = .none;
            self.message_len = 0;
            self.request_len = 0;
            self.parameter_count = 0;
        }

        // ---- the parts of an answer ---------------------------------------

        fn doneKind(self: *const Self) u8 {
            return if (self.work == .rpc) 0xff else 0xfd;
        }

        fn moreText(self: *const Self) bool {
            return settings.skipEmpty(self.query[0..self.body_len], self.position) != self.body_len;
        }

        /// A statement's DONE. The change of state comes last: a step whose
        /// output does not fit runs again.
        fn statementDone(self: *Self, writer: *Writer, flags: u16, command: u16, count: u64) Error!void {
            const more = self.work == .rpc or self.moreText();
            try writer.doneCommand(self.doneKind(), flags | (if (more) wire.done_more else 0), command, count);
            self.open_done = more;
        }

        /// Tells the client about a transaction that began or ended. True:
        /// something was written (one step of its own).
        fn tellTransaction(self: *Self, db: *DB, writer: *Writer) Error!bool {
            const open = txStatus(db) != 'I';
            if (open == self.transaction_told) {
                if (!open) self.rolled_back = false;
                return false;
            }
            if (open) {
                try writer.transaction(8, self.descriptor + 1);
                self.descriptor += 1;
            } else {
                try writer.transaction(if (self.rolled_back) 10 else 9, self.descriptor);
                self.nesting = 0;
                self.rolled_back = false;
            }
            self.transaction_told = open;
            return true;
        }

        /// The engine's notices as INFO tokens. True: written.
        fn tellNotices(self: *Self, db: *DB, writer: *Writer) Error!bool {
            if (comptime !has_notices) return false;
            if (!self.notices_due) return false;
            if (writer.pos > 8 and writer.out.len - writer.pos < notice_room) return error.BufferTooSmall;
            while (db.takeNotice()) |notice| {
                // PRINT and informational messages have number 0.
                writer.message(0xab, 0, 1, if (notice.level == .warning) 10 else 0, notice.message, 1) catch |err| {
                    if (err == error.BufferTooSmall) return err;
                };
            }
            self.notices_due = false;
            return true;
        }

        const Completion = struct { command: u16, counted: bool };

        /// The statement's token number (CurCmd) and whether it counts rows.
        fn completion(self: *const Self) Completion {
            if (comptime !@hasField(DB.Result, "command")) return .{ .command = 0, .counted = true };
            return switch (self.result.command) {
                .select, .fetch => .{ .command = 0xc1, .counted = true },
                .create_table_as => .{ .command = 0xc2, .counted = true },
                .insert => .{ .command = 0xc3, .counted = true },
                .delete => .{ .command = 0xc4, .counted = true },
                .update => .{ .command = 0xc5, .counted = true },
                .merge => .{ .command = 0x117, .counted = true },
                .copy => .{ .command = 0xf0, .counted = true },
                .create_table => .{ .command = 0xc6, .counted = false },
                .drop_table => .{ .command = 0xc7, .counted = false },
                .begin => .{ .command = 0xd4, .counted = false },
                .commit => .{ .command = 0xd5, .counted = false },
                .rollback => .{ .command = 0xd2, .counted = false },
                else => .{ .command = 0, .counted = false },
            };
        }

        fn finishStatement(self: *Self, writer: *Writer) Error!void {
            const with_rows = self.columns.count != 0;
            const what = self.completion();
            const count: u64 = if (with_rows) self.sent else self.result.affected_rows;
            const counted = (with_rows or what.counted) and !self.quietCounts();
            try self.statementDone(writer, if (counted) wire.done_count else 0, what.command, if (counted) count else 0);
            if (self.cursor_rows) {
                // A cursor read tells where the engine's cursor stands.
                if (self.call.procedure == .cursorfetch) if (self.prepared.findCursor(self.call.cursor orelse 0)) |cursor| {
                    const asked = self.call.window.count;
                    cursor.at = if (asked != 0 and self.sent == @as(u64, @intCast(asked))) self.call.window.first + asked - 1 else null;
                };
                self.cursor_rows = false;
                self.phase = .finish;
            } else self.phase = .statement;
        }

        fn writeResult(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (try self.tellTransaction(db, writer)) return;
            if (try self.tellNotices(db, writer)) return;
            self.columns.plan(&self.result, self.wireOptions());
            if (self.columns.count == 0) return self.finishStatement(writer);
            self.flagColumns();
            if (self.cursor_rows and self.call.no_metadata) {
                try writer.bytes(&.{ 0x81, 0xff, 0xff });
            } else if (self.cursor_rows) {
                try writer.byte(0x81);
                try writer.number(self.columns.count + 1, 2);
                for (self.columns.items[0..self.columns.count], 0..) |column, index| try results.writeColumn(writer, column, self.result.column_names[index].slice());
                try results.writeColumn(writer, rowstat, "ROWSTAT");
            } else try self.columns.writeMetadata(writer, &self.result);
            if (self.knownOrigins()) |store| if (!self.cursor_rows or !self.call.no_metadata) {
                if (self.origin_use == .tables) try store.writeTables(writer, db, &self.result, self.cursor_rows);
                try store.writeOrder(writer);
            };
            self.origin_use = .none;
            self.phase = .rows;
        }

        const rowstat: results.Column = .{ .kind = .int4, .nullable = false, .size = 4 };

        fn writeNextRow(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (self.row < self.result.row_count) {
                const mark = writer.*;
                var options = self.wireOptions();
                // ROWSTAT is not in NBCROW's bitmap: plain rows only.
                if (self.cursor_rows) options.version = @min(options.version, results.version_7_3a);
                self.columns.writeRow(writer, &self.result, self.row, valueSession(db), &self.scratch, options) catch |err| {
                    if (err == error.BufferTooSmall) return error.BufferTooSmall;
                    writer.* = mark;
                    return self.fail(db, err, "", 1);
                };
                if (self.cursor_rows) try results.writeInteger(writer, rowstat, 1);
                self.row += 1;
                self.sent += 1;
                return;
            }
            if (comptime has_front_end) if (self.front_rows) {
                if (self.front.moreRows(db, self.frontScratch(), &self.result)) {
                    self.row = 0;
                    return;
                }
                self.front_rows = false;
                self.phase = .front;
                return;
            };
            if (self.streaming) {
                if (!self.last_batch) return self.nextBatch(db) catch |err| self.fail(db, err, "", 1);
                if (comptime has_streams) {
                    self.streaming = false;
                    const saved = self.openFront(db);
                    const ended = db.finishResultStream(&self.result);
                    closeFront(db, saved);
                    ended catch |err| return self.fail(db, err, "", 1);
                }
            }
            return self.finishStatement(writer);
        }

        fn nextBatch(self: *Self, db: *DB) anyerror!void {
            if (comptime !has_streams) return error.UnsupportedStatement;
            self.row = 0;
            const saved = self.openFront(db);
            defer closeFront(db, saved);
            self.last_batch = try db.nextResultBatchFor(self.ranText(), &self.result, self.result.rowCapacity());
        }

        fn writeProblem(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (try self.tellTransaction(db, writer)) return;
            if (try self.tellNotices(db, writer)) return;
            const problem = self.problem;
            try writer.message(0xaa, problem.number, problem.state, problem.class, self.problem_text[0..problem.length], problem.line);
            if (self.work == .rpc) {
                if (!problem.ends) {
                    try writer.doneToken(0xff, wire.done_error | wire.done_more, 0);
                    self.phase = .statement;
                } else self.phase = .finish;
                self.call.failed = true;
                self.call.status = @intCast(@min(problem.number, 0x7fffffff));
                self.cursor_rows = false;
                return;
            }
            const more = self.work == .batch and !problem.ends and self.moreText();
            try writer.done(wire.done_error | (if (more) wire.done_more else 0), 0);
            self.open_done = false;
            if (more) self.phase = .statement else self.endWork();
        }

        // ---- running statements -------------------------------------------

        fn ranText(self: *const Self) []const u8 {
            return if (self.text_expanded) self.rpc_expanded[0..self.text_len] else self.query[self.text_start..][0..self.text_len];
        }

        fn statementLine(self: *const Self, start: usize) u32 {
            return errors.lineOf(self.query[0..self.body_len], start + 1);
        }

        /// Runs ranText() and prepares its result for the wire.
        fn run(self: *Self, db: *DB, stream: bool) anyerror!void {
            self.streaming = false;
            self.last_batch = true;
            self.row = 0;
            self.sent = 0;
            self.notices_due = has_notices;
            if (comptime has_streams) {
                if (stream) try db.executeStreaming(self.ranText(), &self.result) else try db.execute(self.ranText(), &self.result);
            } else try db.execute(self.ranText(), &self.result);
            if (comptime @hasField(DB.Result, "command")) {
                if (self.result.command == .rollback) self.rolled_back = true;
            }
            if (streamActive(db)) {
                self.streaming = true;
                try self.nextBatch(db);
            }
        }

        const Command = enum { begin, commit, rollback, select };

        /// The result of a statement the codec ran itself.
        fn commandDone(self: *Self, command: Command) void {
            self.result.clear(0);
            if (comptime @hasField(DB.Result, "command")) self.result.command = switch (command) {
                .begin => .begin,
                .commit => .commit,
                .rollback => .rollback,
                .select => .select,
            };
            self.phase = .result;
        }

        fn beginTransaction(self: *Self, db: *DB) anyerror!void {
            if (comptime !has_transactions) return error.UnsupportedStatement;
            if (comptime has_front_end) {
                // The runner counts, and knows the isolation level.
                const open = txStatus(db) != 'I';
                if (!open) try self.internal(db, self.front.isolation.begin());
                self.front.trancount = if (open) @max(1, self.front.trancount) + 1 else 1;
                return;
            }
            if (txStatus(db) == 'I') {
                try db.beginTransaction();
                self.nesting = 0;
            } else self.nesting += 1;
        }

        /// COMMIT TRAN. `outermost`: whatever the nesting count (transaction
        /// manager requests of a driver).
        fn commitTransaction(self: *Self, db: *DB) anyerror!void {
            if (comptime !has_transactions) return error.UnsupportedStatement;
            switch (txStatus(db)) {
                'I' => return self.refuse(3902, 16, 1, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.", .{}),
                'E' => {
                    // Never a commit that did not happen.
                    self.rolled_back = true;
                    try db.rollbackTransaction();
                    return self.refuse(3930, 16, 1, "The current transaction cannot be committed: a statement of it failed. It was rolled back.", .{});
                },
                else => {},
            }
            if (comptime has_front_end) {
                if (self.front.trancount > 1) {
                    self.front.trancount -= 1;
                    return;
                }
            } else if (self.nesting != 0) {
                self.nesting -= 1;
                return;
            }
            db.commitTransaction() catch |err| {
                self.rolled_back = true;
                return err;
            };
            if (self.closesCursors()) self.closeCursors(db);
        }

        fn rollbackTransaction(self: *Self, db: *DB) anyerror!void {
            if (comptime !has_transactions) return error.UnsupportedStatement;
            if (txStatus(db) == 'I') return self.refuse(3903, 16, 1, "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.", .{});
            self.rolled_back = true;
            try db.rollbackTransaction();
            if (self.closesCursors()) self.closeCursors(db);
        }

        fn closeCursors(self: *Self, db: *DB) void {
            while (self.prepared.cursor_count != 0) self.closeCursor(db, self.prepared.cursors[0].handle);
        }

        fn closeCursor(self: *Self, db: *DB, number: i32) void {
            var buffer: [64]u8 = undefined;
            var used: usize = 0;
            append(&buffer, &used, "CLOSE ") catch unreachable;
            prepared.appendCursorName(&buffer, &used, number) catch unreachable;
            // One a rollback already closed is gone.
            self.internal(db, buffer[0..used]) catch {};
            self.prepared.removeCursor(number);
        }

        fn setIsolation(self: *Self, db: *DB, level: settings.Isolation) anyerror!void {
            try self.internal(db, switch (level) {
                .read_uncommitted => "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL READ UNCOMMITTED",
                .read_committed => "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL READ COMMITTED",
                .repeatable_read, .snapshot => "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL REPEATABLE READ",
                .serializable => "SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL SERIALIZABLE",
            });
        }

        fn applySetting(self: *Self, db: *DB, action: settings.Action) anyerror!void {
            switch (action) {
                .accepted => {},
                .nocount => |on| self.nocount = on,
                .format_only => |on| self.format_only = on,
                .no_browsetable => |on| self.browse = on,
                .cursor_close_on_commit => |on| self.close_cursors = on,
                .text_size => |bytes| self.text_size = bytes,
                .refused => |reason| return self.refuse(40510, 16, 1, "{s}.", .{reason}),
                .isolation => |level| try self.setIsolation(db, level),
                .implicit_transactions => |on| {
                    if (comptime !@hasDecl(DB, "setAutocommit") or !@hasField(DB, "autocommit")) return error.UnsupportedStatement;
                    // Turning it off leaves an open transaction open.
                    if (txStatus(db) == 'I') try db.setAutocommit(!on) else db.autocommit = !on;
                },
                .lock_timeout => |milliseconds| {
                    // The engine's 0 waits for ever; SQL Server's does not wait.
                    var buffer: [48]u8 = undefined;
                    const value = if (milliseconds) |time| @max(time, 1) else 0;
                    try self.internal(db, std.fmt.bufPrint(&buffer, "SET lock_timeout = {d}", .{value}) catch unreachable);
                },
                .date_order => |order| try self.internal(db, switch (order) {
                    .mdy => "SET datestyle = 'ISO, MDY'",
                    .dmy => "SET datestyle = 'ISO, DMY'",
                    .ymd => "SET datestyle = 'ISO, YMD'",
                }),
            }
        }

        fn nextStatement(self: *Self, db: *DB) Error!void {
            const source = self.query[0..self.body_len];
            const start = settings.skipEmpty(source, self.position);
            self.position = start;
            if (start == source.len) {
                self.phase = if (self.work == .rpc and !self.call.failed and self.wantsOutputs()) .outputs else .finish;
                return;
            }
            self.nextStatementAt(db, source, start) catch |err| {
                if (blockedError(err)) return error.WouldBlock;
                self.fail(db, err, if (self.phase == .statement) self.ranText() else "", self.statementLine(start));
            };
        }

        /// Moves `position` past the statement as soon as nothing can make
        /// it run again (a lock wait runs the same text once more).
        fn nextStatementAt(self: *Self, db: *DB, source: []const u8, start: usize) anyerror!void {
            self.text_expanded = false;
            self.text_start = start;
            self.text_len = 0;
            if (!parked(db)) self.origin_use = .none;
            if (comptime has_front_end) {
                // INSERT BULK is the wire's; all other T-SQL is the runner's.
                if (bulk_load.isInsertBulk(source[start..])) return self.insertBulk(db, source, start);
                self.position = source.len;
                self.front_line = self.statementLine(start);
                return self.startFront(db, source[start..], .run);
            }
            if (settings.parseSetting(source, start)) |setting| {
                self.position = setting.end;
                return self.applySetting(db, setting.action);
            }
            if (settings.useDatabase(source, start)) |use| {
                self.position = use.end;
                if (!equal(use.name, database_name)) return self.refuse(911, 16, 1, "Database '{s}' does not exist. Make sure that the name is entered correctly.", .{use.name});
                return;
            }
            if (settings.unprepareCall(source, start)) |release| {
                self.position = release.end;
                if (!self.prepared.remove(release.handle)) return self.refuse(8179, 16, 2, "Could not find prepared statement with handle {d}.", .{release.handle});
                return;
            }
            if (settings.transactionCount(source, start)) |end| {
                self.position = end;
                return self.countTransactions(db);
            }
            if (bulk_copy.collationsCall(source, start)) |call| {
                self.position = call.end;
                return self.tableCollations(db, call.name);
            }
            if (settings.conditionalControl(source, start)) |control| {
                self.position = control.end;
                if (txStatus(db) == 'I') return;
                if (control.verb == .commit) try self.commitTransaction(db) else try self.rollbackTransaction(db);
                return if (control.verb == .commit) self.commandDone(.commit) else self.commandDone(.rollback);
            }
            if (settings.plainControl(source, start)) |control| {
                self.position = control.end;
                switch (control.verb) {
                    .begin => {
                        try self.beginTransaction(db);
                        self.commandDone(.begin);
                    },
                    .commit => {
                        try self.commitTransaction(db);
                        self.commandDone(.commit);
                    },
                    .rollback => {
                        try self.rollbackTransaction(db);
                        self.commandDone(.rollback);
                    },
                }
                return;
            }
            if (self.format_only) return self.describeOnly(db, source, start);
            if (bulk_load.isInsertBulk(source[start..])) return self.insertBulk(db, source, start);
            const end = if (self.whole) source.len else if (self.browse) settings.optionEnd(source, start) else settings.statementEnd(source, start);
            const text = trimSpace(source[start..end]);
            self.runStatement(db, source, start, end, text) catch |err| {
                if (!blockedError(err)) self.position = end;
                return err;
            };
        }

        /// The statement `text` at `start` of the batch, which ends at `end`.
        fn runStatement(self: *Self, db: *DB, source: []const u8, start: usize, end: usize, text: []const u8) anyerror!void {
            // FOR BROWSE is about the answer, not about the rows.
            const statement = settings.withoutBrowse(text) orelse text;
            if (self.parameter_count != 0) {
                if (settings.assignment(source, start)) |verb| {
                    if (self.whole) return self.refuse(40510, 16, 1, "Assigning a parameter inside a procedural batch is not supported.", .{});
                    try self.assign(db, text, verb);
                    self.position = end;
                    return;
                }
                self.text_len = (try self.expand(statement, null, null)).len;
                self.text_expanded = true;
            } else {
                if (statement.len > max_statement_bytes) return error.RequestTooLarge;
                self.text_len = statement.len;
            }
            if ((self.browse or statement.len != text.len) and !parked(db)) self.originate(db, self.ranText(), .tables);
            try self.run(db, true);
            self.position = end;
            self.phase = .result;
        }

        /// A statement under SET FMTONLY ON: its columns and no rows.
        fn describeOnly(self: *Self, db: *DB, source: []const u8, start: usize) anyerror!void {
            if (comptime !@hasDecl(DB, "describe")) return error.UnsupportedStatement;
            self.position = settings.optionEnd(source, start);
            const written = trimSpace(source[start..self.position]);
            const statement = settings.withoutBrowse(written) orelse written;
            const text = try self.expand(statement, null, null);
            self.text_len = text.len;
            self.text_expanded = true;
            try db.describe(text, &self.result);
            self.originate(db, text, if (self.browse or statement.len != written.len) .tables else .flags);
            self.streaming = false;
            self.last_batch = true;
            self.row = self.result.row_count;
            self.result.affected_rows = 0;
            self.sent = 0;
            self.notices_due = has_notices;
            self.phase = .result;
        }

        /// The result of a statement the codec answers with a query of its
        /// own becomes the statement's.
        fn ownRows(self: *Self) void {
            self.streaming = false;
            self.last_batch = true;
            self.row = if (self.format_only) self.result.row_count else 0;
            self.sent = 0;
            self.notices_due = has_notices;
            self.phase = .result;
        }

        /// SELECT @@TRANCOUNT.
        fn countTransactions(self: *Self, db: *DB) anyerror!void {
            var count: u32 = 0;
            if (txStatus(db) != 'I') count = self.nesting + 1;
            var buffer: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "SELECT CAST({d} AS INTEGER)", .{count}) catch unreachable;
            try db.execute(text, &self.result);
            self.ownRows();
        }

        /// sp_tablecollations_100: every column's number, name and
        /// collation; no rows when there is no such table. `literal` is the
        /// table's name as a string literal spells it.
        fn tableCollations(self: *Self, db: *DB, literal: []const u8) anyerror!void {
            var spelled: [1200]u8 = undefined;
            var length: usize = 0;
            var at: usize = 0;
            while (at < literal.len) : (at += 1) {
                try append(&spelled, &length, literal[at..][0..1]);
                if (literal[at] == '\'') at += 1;
            }
            const target = &self.rpc_expanded;
            var used: usize = 0;
            // The columns' collation is the one COLMETADATA and LOGIN name.
            try append(target, &used, "SELECT CAST(a.attnum AS INTEGER) AS colid, a.attname AS name, " ++
                "CASE WHEN a.attcollation <> 0 THEN CAST('\\x" ++ collation_hex ++ "' AS BYTEA) END AS tds_collation_100, " ++
                "CAST(CASE WHEN a.attcollation <> 0 THEN 'SQL_Latin1_General_CP1_CI_AS' END AS VARCHAR(128)) AS collation_100 " ++
                "FROM pg_catalog.pg_attribute a WHERE a.attrelid = CAST(COALESCE(");
            // As for INSERT BULK: the quoted spelling, then the folded one.
            for ([_]bool{ false, true }) |fold| {
                var names_buffer: [2600]u8 = undefined;
                var names_len: usize = 0;
                var position: usize = 0;
                const table = try bulk_load.tableName(spelled[0..length], &position, fold, &names_buffer, &names_len);
                if (position != length) return error.Syntax;
                try append(target, &used, if (fold) ", to_regclass('" else "to_regclass('");
                for (table) |byte| {
                    if (byte == '\'') try append(target, &used, "'");
                    try append(target, &used, &.{byte});
                }
                try append(target, &used, "')");
            }
            try append(target, &used, ") AS OID) AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum");
            try self.internal(db, target[0..used]);
            self.ownRows();
        }

        const collation_hex = blk: {
            const digits = "0123456789abcdef";
            var text: [wire.collation.len * 2]u8 = undefined;
            for (wire.collation, 0..) |byte, index| {
                text[index * 2] = digits[byte >> 4];
                text[index * 2 + 1] = digits[byte & 15];
            }
            const fixed = text;
            break :blk &fixed;
        };

        // ---- the T-SQL runner ---------------------------------------------

        const FrontSaved = if (has_front_end) Front.Saved else void;

        /// The engine reads what the runner translated until closeFront.
        fn openFront(self: *Self, db: *DB) FrontSaved {
            return if (comptime has_front_end) self.front.open(db) else {};
        }

        fn closeFront(db: *DB, saved: FrontSaved) void {
            if (comptime has_front_end) Front.close(db, saved);
        }

        fn frontBuffers(self: *Self) Front.Buffers {
            const half = max_batch_bytes / 2;
            return .{ .text = &self.rpc_expanded, .values = self.rpc_values[0..half], .sources = self.rpc_values[half..max_batch_bytes] };
        }

        fn stopFront(self: *Self, db: *DB) void {
            if (comptime has_front_end) self.front.cancel(db);
            self.front_held = null;
            self.front_rows = false;
        }

        /// The runner's working memory, which no call leaves anything in.
        fn frontScratch(self: *Self) *Front.Scratch {
            comptime if (@alignOf(Front.Scratch) > 8) @compileError("the T-SQL runner's scratch needs more than the session's alignment");
            return @ptrCast(@alignCast(&self.scratch));
        }

        const FrontUse = enum { run, preview, undeclared };

        /// Hands `text` and the request's parameters to the runner.
        fn startFront(self: *Self, db: *DB, text: []const u8, use: FrontUse) anyerror!void {
            // The runner takes over rpc_values: names and literals are read
            // from a copy.
            const length = if (self.parameter_count == 0) 0 else self.call.values_len;
            const kept = self.scratch[0..length];
            @memcpy(kept, self.rpc_values[0..kept.len]);
            self.front_ran = true;
            self.front.start(db, text, .{
                .buffers = self.frontBuffers(),
                .scoped = self.work == .rpc,
                .preview = use == .preview,
                .undeclared = use == .undeclared,
            });
            for (self.rpc_parameters[0..self.parameter_count]) |*parameter| {
                var used: usize = 0;
                try types.appendTypeName(&self.rpc_expanded, &used, parameter.declared, .tsql);
                const given = kept[parameter.literal_start..][0..parameter.literal_len];
                try self.front.declare(kept[parameter.name_start..][0..parameter.name_len], self.rpc_expanded[0..used], try literalText(given, self.rpc_expanded[used..]));
            }
            self.front_held = null;
            self.front_rows = false;
            self.phase = .front;
        }

        /// The value of a parameter's literal (types.appendLiteral, or a
        /// declared default as T-SQL writes it): null for NULL.
        fn literalText(source: []const u8, target: []u8) anyerror!?[]const u8 {
            var text = trimSpace(source);
            while (text.len > 1 and text[0] == '(' and text[text.len - 1] == ')') text = trimSpace(text[1 .. text.len - 1]);
            const cast = "CAST(";
            if (text.len > cast.len and equal(text[0..cast.len], cast)) {
                text = trimSpace(text[cast.len..]);
                if (takeBatchWord(text, "NULL") != null) return null;
                text = text[0..(wire.skipQuoted(text, 0) orelse return error.Syntax)];
                if (text.len == 0) return error.Syntax;
            }
            if (equal(text, "NULL")) return null;
            if (text.len > 2 and (text[0] == 'N' or text[0] == 'n') and text[1] == '\'') text = text[1..];
            if (text.len < 2 or text[0] != '\'') return text;
            var used: usize = 0;
            var at: usize = 1;
            while (at < text.len - 1) : (at += 1) {
                try append(target, &used, text[at..][0..1]);
                if (text[at] == '\'') at += 1;
            }
            return target[0..used];
        }

        /// Asks the runner what the call's text answers, without running it.
        /// True: `result` has the columns of the first answer and ranText()
        /// is its statement as the engine reads it (between openFront and
        /// closeFront), whose origins `use` asked for. `undeclared`: up to
        /// the first statement, whose unknown variables are $n; `result` is
        /// not set. A lock wait calls this again.
        fn previewText(self: *Self, db: *DB, undeclared: bool, use: OriginUse) anyerror!bool {
            if (comptime !has_front_end) return error.UnsupportedStatement;
            const call = &self.call;
            if (call.preview == .none) {
                const phase = self.phase;
                try self.startFront(db, self.query[self.position..self.body_len], if (undeclared) .undeclared else .preview);
                self.phase = phase;
                self.front_line = self.statementLine(self.position);
                call.preview = .reading;
            }
            while (call.preview == .reading) switch (try self.front.next(db, self.frontScratch(), &self.result)) {
                .statement => |told| {
                    call.preview_start = @intFromPtr(told.text.ptr) - @intFromPtr(&self.rpc_expanded);
                    call.preview_len = told.text.len;
                    call.alone = told.last;
                    if (undeclared) {
                        self.takePreview(db);
                    } else if (use != .none) {
                        const saved = self.openFront(db);
                        defer closeFront(db, saved);
                        self.originate(db, told.text, use);
                    }
                },
                .rows => self.takePreview(db),
                .failure => |said| {
                    const number: u32 = if (said.number > 0) @intCast(said.number) else 0;
                    return self.refuse(number, said.severity, said.state, "{s}", .{said.message.slice()});
                },
                .finished => call.preview = .empty,
                else => {},
            };
            return call.preview == .found;
        }

        fn takePreview(self: *Self, db: *DB) void {
            const call = &self.call;
            self.front.cancel(db);
            const text = self.rpc_expanded[call.preview_start..][0..call.preview_len];
            std.mem.copyForwards(u8, self.rpc_expanded[0..text.len], text);
            self.text_expanded = true;
            self.text_len = text.len;
            call.preview = .found;
        }

        fn frontStep(self: *Self, db: *DB) Error!void {
            if (comptime !has_front_end) return error.InvalidState;
            self.front_event = try self.front.next(db, self.frontScratch(), &self.result);
            self.rolled_back = switch (self.front_event) {
                .transaction => |undone| undone,
                // It ended unasked: an error undid it.
                else => self.transaction_told and txStatus(db) == 'I',
            };
            self.phase = .event;
        }

        fn eventStep(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (comptime !has_front_end) return error.InvalidState;
            if (try self.tellTransaction(db, writer)) {
                if (!self.transaction_told and self.closesCursors()) self.cursors_due = true;
                return;
            }
            const ended = self.front_event == .finished;
            if (self.front_held) |held| {
                // DONEPROC follows whatever a call did.
                const more = self.work == .rpc or !ended or self.moreText();
                try writer.doneCommand(held.token, held.flags | (if (more) wire.done_more else 0), held.command, held.count);
                self.open_done = more;
                self.front_held = null;
                // An error that ended the call is the call's.
                if (ended and held.flags & wire.done_error != 0) self.call.failed = true;
                return;
            }
            switch (self.front_event) {
                .rows => {
                    self.columns.plan(&self.result, self.wireOptions());
                    self.flagColumns();
                    try self.columns.writeMetadata(writer, &self.result);
                    if (self.knownOrigins()) |store| {
                        if (self.origin_use == .tables) try store.writeTables(writer, db, &self.result, false);
                        try store.writeOrder(writer);
                    }
                    self.origin_use = .none;
                    self.row = 0;
                    self.sent = 0;
                    self.front_rows = true;
                    self.phase = .rows;
                    return;
                },
                .done => |done| self.front_held = .{
                    .token = self.doneKind(),
                    .flags = if (done.count != null) wire.done_count else 0,
                    .command = self.completion().command,
                    .count = done.count orelse 0,
                },
                .message => |said| try self.writeSaid(writer, 0xab, said),
                .failure => |said| {
                    try self.writeSaid(writer, 0xaa, said);
                    self.front_held = .{ .token = self.doneKind(), .flags = wire.done_error };
                },
                .return_status => |status| if (self.work == .rpc) {
                    self.call.status = status;
                } else {
                    try writer.byte(0x79);
                    try writer.number(@as(u32, @bitCast(status)), 4);
                    self.front_held = .{ .token = 0xfe };
                },
                .paused => self.pausing = true,
                .statement => |told| {
                    // The runner leaves `scratch` alone until the answer's
                    // columns are here, so the origins can wait in it.
                    const saved = self.openFront(db);
                    defer closeFront(db, saved);
                    self.originate(db, told.text, if (told.browse) .tables else .flags);
                    self.phase = .front;
                    return;
                },
                .transaction => {},
                .unprepare => |id| self.front.known = self.prepared.remove(id),
                .finished => {
                    if (self.cursors_due) self.closeCursors(db);
                    self.cursors_due = false;
                    self.phase = if (self.moreText()) .statement else if (self.work == .rpc and !self.call.failed and self.wantsOutputs()) .outputs else .finish;
                    return;
                },
            }
            self.origin_use = .none;
            self.phase = .front;
        }

        /// A message or error of the runner (tsql_errors.sig, Failure).
        fn writeSaid(self: *const Self, writer: *Writer, token: u8, said: anytype) Error!void {
            const number: u32 = if (said.number > 0) @intCast(said.number) else 0;
            // A procedure's lines are its own.
            const line = if (said.procedure.slice().len == 0) said.line + self.front_line - 1 else said.line;
            try writer.message(token, number, said.state, said.severity, said.message.slice(), line);
        }

        /// The value parameter `index` has now, as a literal.
        fn appendCurrent(self: *Self, used: *usize, index: usize) anyerror!void {
            if (comptime has_front_end) if (self.front_ran) {
                const text = self.front.parameterAt(index).text orelse return append(&self.rpc_expanded, used, "NULL");
                try append(&self.rpc_expanded, used, "'");
                try types.appendText(&self.rpc_expanded, used, .{ .utf8 = text }, true);
                return append(&self.rpc_expanded, used, "'");
            };
            const parameter = &self.rpc_parameters[index];
            try append(&self.rpc_expanded, used, self.rpc_values[parameter.literal_start..][0..parameter.literal_len]);
        }

        /// The name parameter `index` was declared with.
        fn returnedName(self: *const Self, index: usize, buffer: []u8) []const u8 {
            if (comptime has_front_end) if (self.front_ran) {
                const name = self.front.parameterAt(index).name;
                return std.fmt.bufPrint(buffer, "@{s}", .{name}) catch name;
            };
            return self.parameterName(index);
        }

        /// `SET @x = ...` and `SELECT @x = ...` over the request's
        /// parameters: the statement runs as a SELECT of the values and
        /// its last row becomes the parameters' new values.
        fn assign(self: *Self, db: *DB, text: []const u8, verb: settings.Assignment) anyerror!void {
            self.targets.count = 0;
            self.text_len = (try self.expand(text, &self.targets, null)).len;
            self.text_expanded = true;
            try self.run(db, false);
            if (self.result.column_count != self.targets.count)
                return self.refuse(141, 15, 1, "A SELECT statement that assigns a value to a variable must not be combined with data-retrieval operations.", .{});
            const rows = self.result.row_count;
            if (rows != 0) for (self.targets.items[0..self.targets.count], 0..) |target, column| {
                try self.setParameter(db, target, &self.result.row(rows - 1)[column], column);
            };
            if (verb == .set) return;
            self.commandDone(.select);
            self.result.affected_rows = rows;
        }

        fn setParameter(self: *Self, db: *DB, index: usize, cell: anytype, column: usize) anyerror!void {
            const value: types.Value = switch (cell.*) {
                .null_value => .{ .null_value = {} },
                .integer => |integer| .{ .integer = integer },
                .boolean => |flag| .{ .boolean = flag },
                .bytea => |*bytes| .{ .binary = bytes.slice() },
                .text => |*text| .{ .utf8 = text.slice() },
                else => blk: {
                    const session = valueSession(db);
                    if (try self.result.formatNominalTextIn(column, cell, session, &self.scratch)) |length| break :blk .{ .utf8 = self.scratch[0..length] };
                    break :blk .{ .utf8 = try DB.Result.ValueIo.format(cell, false, session, &self.scratch) };
                },
            };
            try self.bind(index, value);
        }

        /// Appends the parameter's literal; an earlier one stays unused.
        fn bind(self: *Self, index: usize, value: types.Value) anyerror!void {
            const parameter = &self.rpc_parameters[index];
            const start = self.call.values_len;
            try types.appendLiteral(&self.rpc_values, &self.call.values_len, value, parameter.declared, literal_names);
            parameter.literal_start = @intCast(start);
            parameter.literal_len = @intCast(self.call.values_len - start);
        }

        // ---- parameters ---------------------------------------------------

        fn names(self: *const Self) []const u8 {
            return if (self.declared_in_query) self.query[0..self.body_len] else &self.rpc_values;
        }

        /// Appends a parameter literal as a self-contained token sequence
        /// (NET-01): a space separates it from the preceding output or the
        /// following `rest` only where they would otherwise merge.
        fn splice(target: []u8, position: *usize, value: []const u8, rest: []const u8) Error!void {
            if (value.len == 0) return;
            // An exponent sign on the left: `1e-@p` must not lex as the number 1e-5.
            const sign = position.* >= 2 and (target[position.* - 1] == '-' or target[position.* - 1] == '+') and (target[position.* - 2] | 0x20) == 'e';
            if (position.* != 0 and (sign or joins(target[position.* - 1], value[0]))) try append(target, position, " ");
            try append(target, position, value);
            if (rest.len != 0 and joins(value[value.len - 1], rest[0])) try append(target, position, " ");
        }

        fn undeclaredIndex(source: []const u8, undeclared: *Undeclared, start: usize, length: usize) Error!usize {
            const name = source[start..][0..length];
            for (undeclared.names[0..undeclared.count], 0..) |known, index| {
                if (equal(source[known.start..][0..known.len], name)) return index;
            }
            if (undeclared.count == undeclared.names.len) return error.RequestTooLarge;
            undeclared.names[undeclared.count] = .{ .start = @intCast(start), .len = @intCast(length) };
            undeclared.count += 1;
            return undeclared.count - 1;
        }

        /// `source` with its parameters' values, in rpc_expanded. Strings,
        /// quoted names, comments and @@functions stay as they are.
        /// `targets`: the statement assigns; `@x =` at the start of an item
        /// is dropped and noted. `undeclared`: a variable without a
        /// declaration becomes $n instead of an error.
        fn expand(self: *Self, source: []const u8, targets: ?*Targets, undeclared: ?*Undeclared) anyerror![]const u8 {
            const target: []u8 = &self.rpc_expanded;
            const parameters = self.rpc_parameters[0..self.parameter_count];
            var written: usize = 0;
            var position: usize = 0;
            var copied: usize = 0;
            var hint: usize = 0;
            var depth: usize = 0;
            var item = false;
            if (targets != null) {
                // SET and SELECT both become SELECT.
                var words: settings.Words = .{ .source = source };
                _ = words.next();
                try append(target, &written, "SELECT");
                position = words.position;
                copied = position;
                item = true;
            }
            while (position < source.len) {
                const byte = source[position];
                if (whitespace(byte)) {
                    position += 1;
                    continue;
                }
                const quoted_end = wire.skipQuoted(source, position) orelse return error.Syntax;
                if (quoted_end != position) {
                    if (byte != '-' and byte != '/') item = false;
                    position = quoted_end;
                    continue;
                }
                if (byte != '@') {
                    if (byte == '(') depth += 1;
                    if (byte == ')' and depth != 0) depth -= 1;
                    item = byte == ',' and depth == 0 and targets != null;
                    position += 1;
                    continue;
                }
                if (position != 0 and nameByte(source[position - 1])) return error.Syntax;
                const start = position;
                position += 1;
                const function = position < source.len and source[position] == '@';
                if (function) position += 1;
                while (position < source.len and (nameByte(source[position]) or source[position] == '#' or source[position] == '$' or source[position] >= 0x80)) position += 1;
                const starts_item = item;
                item = false;
                if (function) continue;
                const name = source[start..position];
                const index = calls.nameIndex(self.names(), parameters, name, hint);
                if (starts_item) if (targets) |list| {
                    const after = wire.skipBlank(source, position);
                    if (after < source.len and source[after] == '=') {
                        const found = index orelse return self.undeclaredName(name);
                        if (list.count == list.items.len) return error.RequestTooLarge;
                        list.items[list.count] = @intCast(found);
                        list.count += 1;
                        try append(target, &written, source[copied..start]);
                        position = after + 1;
                        copied = position;
                        continue;
                    }
                };
                try append(target, &written, source[copied..start]);
                if (index) |found| {
                    hint = found + 1;
                    const parameter = &parameters[found];
                    try splice(target, &written, self.rpc_values[parameter.literal_start..][0..parameter.literal_len], source[position..]);
                } else if (undeclared) |list| {
                    const number = try undeclaredIndex(source, list, start, name.len);
                    try append(target, &written, " $");
                    try wire.appendNumber(target, &written, number + 1);
                } else return self.undeclaredName(name);
                copied = position;
            }
            try append(target, &written, source[copied..]);
            return target[0..written];
        }

        fn undeclaredName(self: *Self, name: []const u8) error{Refused} {
            return self.refuse(137, 15, 2, "Must declare the scalar variable \"{s}\".", .{name});
        }

        // ---- batches ------------------------------------------------------

        fn startBatch(self: *Self, db: *DB, source: []const u8) Error!void {
            const text = try allHeaders(source);
            self.work = .batch;
            self.phase = .statement;
            self.position = 0;
            self.body_len = 0;
            self.parameter_count = 0;
            self.declared_in_query = false;
            self.open_done = true;
            self.whole = false;
            self.front_ran = false;
            const query = fromUtf16(text, &self.query) catch |err| return self.fail(db, err, "", 1);
            self.body_len = query.len;
            if (bulk_copy.begin(&self.query, &self.body_len)) return;
            if (has_front_end) return;
            if (takeBatchWord(trimSpace(query), "DECLARE") != null) {
                self.variableBatch() catch |err| switch (err) {
                    // Not a list of INT locals before a SELECT: the engine's.
                    error.BadDeclaration => {
                        self.parameter_count = 0;
                        self.declared_in_query = false;
                        self.position = 0;
                    },
                    else => {
                        // Nothing of the batch runs.
                        self.parameter_count = 0;
                        self.declared_in_query = false;
                        self.position = self.body_len;
                        return self.fail(db, err, "", 1);
                    },
                };
                if (self.parameter_count != 0) {
                    self.phase = .declared;
                    return;
                }
            }
            self.whole = settings.procedural(query, true);
        }

        fn intInitializer(token: []const u8) DeclarationError!types.Value {
            if (equal(token, "NULL")) return .{ .null_value = {} };
            if (token.len == 0) return error.BadDeclaration;
            const has_sign = token[0] == '+' or token[0] == '-';
            const digits = trimSpace(token[@intFromBool(has_sign)..]);
            if (digits.len == 0) return error.BadDeclaration;
            var magnitude: u32 = 0;
            const bound: u32 = if (token[0] == '-') 2147483648 else 2147483647;
            for (digits) |digit| {
                if (digit < '0' or digit > '9') return error.BadDeclaration;
                const numeric: u32 = digit - '0';
                if (magnitude > (bound - numeric) / 10) return error.IntegerOverflow;
                magnitude = magnitude * 10 + numeric;
            }
            return .{ .integer = if (token[0] == '-') -@as(i64, magnitude) else magnitude };
        }

        /// Leading `DECLARE @x INT [= n];` of a batch that goes on with
        /// SELECT statements: typed INT locals whose values are spliced as
        /// an RPC's parameters are. Everything else is the engine's.
        fn variableBatch(self: *Self) anyerror!void {
            const query = self.query[0..self.body_len];
            var source = trimSpace(query);
            self.parameter_count = 0;
            self.declared_in_query = true;
            self.declared_done = 0;
            self.call = .{};
            while (takeBatchWord(source, "DECLARE")) |declaration| {
                const index = self.parameter_count;
                if (index == self.rpc_parameters.len) return self.refuse(8623, 16, 1, "Too many variables are declared in this batch (at most {d}).", .{max_parameters});
                if (declaration.len < 2 or declaration[0] != '@' or !nameByte(declaration[1]) or
                    (declaration[1] >= '0' and declaration[1] <= '9')) return error.BadDeclaration;
                var name_end: usize = 2;
                while (name_end < declaration.len and nameByte(declaration[name_end])) name_end += 1;
                if (name_end > 128 or name_end == declaration.len or !whitespace(declaration[name_end])) return error.BadDeclaration;
                const name = declaration[0..name_end];
                if (calls.nameIndex(query, self.rpc_parameters[0..index], name, index) != null)
                    return self.refuse(134, 15, 2, "The variable name '{s}' has already been declared. Variable names must be unique within a query batch or stored procedure.", .{name});
                const data_type = trimSpace(declaration[name_end..]);
                const assignment = takeBatchWord(data_type, "INT") orelse takeBatchWord(data_type, "INTEGER") orelse return error.BadDeclaration;
                const initialized = assignment.len != 0 and assignment[0] == '=';
                if (!initialized and assignment.len != 0 and assignment[0] != ';') return error.BadDeclaration;
                var end: usize = @intFromBool(initialized);
                while (end < assignment.len and assignment[end] != ';') end += 1;
                const value: types.Value = if (initialized) try intInitializer(trimSpace(assignment[1..end])) else .{ .null_value = {} };
                self.rpc_parameters[index] = .{
                    .name_start = @intCast(@intFromPtr(name.ptr) - @intFromPtr(query.ptr)),
                    .name_len = @intCast(name.len),
                    .declared = .{ .family = .integer, .size = 4 },
                    .supplied = initialized,
                };
                // (CAST(n AS INTEGER)): the variable is INT and may be NULL.
                const start = self.call.values_len;
                try append(&self.rpc_values, &self.call.values_len, "(CAST(");
                try types.appendLiteral(&self.rpc_values, &self.call.values_len, value, .{ .family = .integer, .size = 4 }, literal_names);
                try append(&self.rpc_values, &self.call.values_len, " AS INTEGER))");
                self.rpc_parameters[index].literal_start = @intCast(start);
                self.rpc_parameters[index].literal_len = @intCast(self.call.values_len - start);
                self.parameter_count = index + 1;
                source = if (end < assignment.len) trimSpace(assignment[end + 1 ..]) else "";
            }
            if (source.len != 0 and (takeBatchWord(source, "SELECT") == null or settings.procedural(source, false))) return error.BadDeclaration;
            // An undeclared variable fails the batch before it starts.
            _ = try self.expand(source, null, null);
            self.position = if (source.len == 0) query.len else @intFromPtr(source.ptr) - @intFromPtr(query.ptr);
        }

        fn writeDeclared(self: *Self, writer: *Writer) Error!void {
            const index = self.declared_done;
            if (index == self.parameter_count) {
                self.phase = .statement;
                return;
            }
            const initialized = self.rpc_parameters[index].supplied;
            const more = index + 1 < self.parameter_count or self.moreText();
            try writer.done((if (initialized) wire.done_count else 0) | (if (more) wire.done_more else 0), @intFromBool(initialized));
            self.open_done = more;
            self.declared_done = index + 1;
        }

        // ---- RPC ----------------------------------------------------------

        fn startRpc(self: *Self, db: *DB, source: []const u8) Error!void {
            self.work = .rpc;
            self.phase = .call;
            self.call = .{ .format_only = self.format_only, .browse = self.browse };
            self.body_len = 0;
            self.position = 0;
            self.parameter_count = 0;
            self.request_len = 0;
            self.rpc_position = 0;
            const requests = allHeaders(source) catch |err| return self.fail(db, err, "", 1);
            if (requests.len == 0) return self.fail(db, error.MalformedPacket, "", 1);
            if (@intFromPtr(source.ptr) != @intFromPtr(&self.message)) @memcpy(self.message[0..source.len], source);
            self.request_len = source.len;
            self.rpc_position = source.len - requests.len;
        }

        /// Reads one RPC and decides how it runs. Nothing is executed
        /// before all of its arguments are read.
        fn nextCall(self: *Self, db: *DB) Error!void {
            self.call = .{ .format_only = self.format_only, .browse = self.browse };
            self.body_len = 0;
            self.position = 0;
            self.parameter_count = 0;
            self.declared_in_query = false;
            self.whole = false;
            self.front_ran = false;
            self.cursor_rows = false;
            self.columns.count = 0;
            var reader: calls.Reader = .{
                .cursor = .{ .source = self.message[0..self.request_len], .position = self.rpc_position },
                .scratch = &self.scratch,
            };
            var readable = false;
            self.readCall(&reader, &readable) catch |err| {
                // After an argument that cannot be read, neither can the
                // rest of the request: no later RPC of it runs.
                self.rpc_position = if (readable and reader.skip()) reader.cursor.position else self.request_len;
                return self.fail(db, err, "", 1);
            };
            self.rpc_position = reader.cursor.position;
            self.startCall(db) catch |err| {
                if (blockedError(err)) return error.WouldBlock;
                self.fail(db, err, "", 1);
            };
        }

        fn readCall(self: *Self, reader: *calls.Reader, readable: *bool) anyerror!void {
            try reader.begin();
            const own = calls.slots(reader.procedure);
            self.call.procedure = reader.procedure;
            self.call.no_metadata = reader.no_metadata;
            readable.* = true;
            if (reader.procedure == .user) try self.beginUserCall(reader.procedureName());
            var ordinal: usize = 0;
            while (true) : (ordinal += 1) {
                readable.* = false;
                const argument = (try reader.next()) orelse break;
                readable.* = true;
                if (ordinalRole(own, &argument, ordinal)) |role| {
                    try self.takeOwn(role, &argument);
                } else try self.takeValue(&argument, ordinal);
            }
            // The separator was read: from here the next RPC can be.
            readable.* = true;
            try self.loadPrepared();
            if (self.call.procedure == .user) return;
            for (self.rpc_parameters[0..self.parameter_count], 0..) |*parameter, index| {
                if (parameter.supplied) continue;
                const describing = switch (self.call.procedure) {
                    .prepare, .cursorprepare, .describe_first_result_set, .describe_undeclared_parameters => true,
                    else => false,
                };
                if (describing) {
                    // Only its type matters.
                    const start = self.call.values_len;
                    try append(&self.rpc_values, &self.call.values_len, "CAST(NULL AS ");
                    try types.appendTypeName(&self.rpc_values, &self.call.values_len, parameter.declared, literal_names);
                    try append(&self.rpc_values, &self.call.values_len, ")");
                    parameter.literal_start = @intCast(start);
                    parameter.literal_len = @intCast(self.call.values_len - start);
                } else if (parameter.default_len != 0) {
                    parameter.literal_start = parameter.default_start;
                    parameter.literal_len = parameter.default_len;
                } else return self.refuse(8178, 16, 1, "The parameterized query expects the parameter '{s}', which was not supplied.", .{self.parameterName(index)});
            }
            if (!self.call.has_statement and needsStatement(self.call.procedure))
                return self.refuse(214, 16, 3, "Procedure expects parameter '@statement' of type 'ntext/nchar/nvarchar'.", .{});
        }

        fn ordinalRole(own: anytype, argument: *const calls.Argument, ordinal: usize) ?calls.Role {
            if (ordinal >= own.len) return null;
            if (argument.name.len == 0) return own[ordinal].role;
            for (own) |slot| if (equal(slot.name, argument.name)) return slot.role;
            // Another name for the argument at this place: tedious calls
            // sp_executesql's @statement and @params. SQL Server goes by
            // the place alone here.
            return own[ordinal].role;
        }

        fn needsStatement(procedure: calls.Procedure) bool {
            return switch (procedure) {
                .executesql, .prepare, .prepexec, .cursoropen, .cursorprepare, .cursorprepexec, .execute, .cursorexecute, .describe_first_result_set, .describe_undeclared_parameters => true,
                else => false,
            };
        }

        fn parameterName(self: *const Self, index: usize) []const u8 {
            const parameter = &self.rpc_parameters[index];
            return self.names()[parameter.name_start..][0..parameter.name_len];
        }

        /// An argument of the procedure itself.
        fn takeOwn(self: *Self, role: calls.Role, argument: *const calls.Argument) anyerror!void {
            const call = &self.call;
            if (argument.by_reference) {
                call.returned[@intFromEnum(role)] = true;
                call.returned_names[@intFromEnum(role)].set(argument.name);
            }
            switch (role) {
                .statement => {
                    if (argument.value == .null_value) return;
                    if (!isText(argument.value)) return error.UnsupportedValue;
                    var used: usize = 0;
                    try types.appendText(&self.query, &used, argument.value, false);
                    self.body_len = used;
                    call.has_statement = true;
                },
                .parameters => {
                    if (argument.value == .null_value) return;
                    if (!isText(argument.value) or call.values_len != 0) return error.UnsupportedValue;
                    var used: usize = 0;
                    try types.appendText(&self.rpc_values, &used, argument.value, false);
                    call.values_len = used;
                    call.declared_len = used;
                    self.parameter_count = try calls.declarations(self.rpc_values[0..used], &self.rpc_parameters);
                },
                else => {
                    const number: ?i64 = switch (argument.value) {
                        .null_value => null,
                        .integer => |integer| integer,
                        .boolean => |flag| @intFromBool(flag),
                        else => return error.UnsupportedValue,
                    };
                    switch (role) {
                        .handle => call.handle = number,
                        .cursor => call.cursor = number,
                        .scroll => call.scroll = number orelse 0,
                        .concurrency => call.concurrency = number orelse 0,
                        .options => call.options = number orelse 0,
                        .fetch => call.fetch = number orelse prepared.Fetch.next,
                        .row => call.row = number orelse 0,
                        .count => call.count = number orelse 0,
                        // The row count of an open is output only; the
                        // cursor options are refused as a whole.
                        .rows, .code, .value => {},
                        .statement, .parameters => unreachable,
                    }
                },
            }
        }

        fn isText(value: types.Value) bool {
            return value == .utf16 or value == .utf8 or value == .narrow;
        }

        /// A value of the statement's parameters.
        fn takeValue(self: *Self, argument: *const calls.Argument, ordinal: usize) anyerror!void {
            if (self.call.procedure == .user) return self.takeUserValue(argument, ordinal);
            if (!calls.takesValues(self.call.procedure)) return self.refuse(8144, 16, 2, "Procedure or function has too many arguments specified.", .{});
            try self.loadPrepared();
            const call = &self.call;
            const parameters = self.rpc_parameters[0..self.parameter_count];
            const index = if (argument.name.len == 0) call.supplied else calls.nameIndex(self.names(), parameters, argument.name, call.supplied) orelse
                return self.refuse(8145, 16, 1, "{s} is not a parameter for the statement.", .{argument.name});
            if (index >= parameters.len) return self.refuse(8144, 16, 2, "Procedure or function has too many arguments specified.", .{});
            const parameter = &parameters[index];
            if (parameter.supplied) return self.refuse(8143, 16, 1, "Parameter '{s}' was supplied multiple times.", .{self.parameterName(index)});
            if (argument.use_default) {
                if (parameter.default_len == 0) return;
                parameter.literal_start = parameter.default_start;
                parameter.literal_len = parameter.default_len;
            } else try self.bind(index, argument.value);
            parameter.supplied = true;
            parameter.returned = argument.by_reference;
            parameter.ordinal = @intCast(ordinal);
            call.supplied += 1;
        }

        /// The text and declarations of a handle sp_execute names; needed
        /// before the first value, which is converted to its declared type.
        fn loadPrepared(self: *Self) anyerror!void {
            const call = &self.call;
            if (call.has_statement or (call.procedure != .execute and call.procedure != .cursorexecute)) return;
            const statement = self.prepared.find(call.handle orelse 0) orelse
                return self.refuse(8179, 16, 2, "Could not find prepared statement with handle {d}.", .{call.handle orelse 0});
            var used: usize = 0;
            try append(&self.query, &used, self.prepared.statementText(statement));
            self.body_len = used;
            used = 0;
            try append(&self.rpc_values, &used, self.prepared.declarationText(statement));
            call.values_len = used;
            self.parameter_count = try calls.declarations(self.rpc_values[0..used], &self.rpc_parameters);
            call.has_statement = true;
        }

        /// A stored procedure: `EXEC name @a = @a OUTPUT, ...` for the
        /// runner, over variables that hold the arguments.
        fn beginUserCall(self: *Self, name: []const u8) anyerror!void {
            if (comptime !has_front_end) return self.refuse(2812, 16, 62, "Could not find stored procedure '{s}'.", .{name});
            try append(&self.query, &self.body_len, "EXEC ");
            try append(&self.query, &self.body_len, name);
        }

        fn takeUserValue(self: *Self, argument: *const calls.Argument, ordinal: usize) anyerror!void {
            const index = self.parameter_count;
            if (index == self.rpc_parameters.len) return self.refuse(8144, 16, 2, "Procedure or function has too many arguments specified.", .{});
            const used = &self.body_len;
            try append(&self.query, used, if (self.call.supplied == 0) " " else ", ");
            self.call.supplied += 1;
            if (argument.name.len != 0) {
                try append(&self.query, used, argument.name);
                try append(&self.query, used, " = ");
            }
            if (argument.use_default) return append(&self.query, used, "DEFAULT");
            const start = self.call.values_len;
            if (argument.name.len != 0) {
                try append(&self.rpc_values, &self.call.values_len, argument.name);
            } else {
                try append(&self.rpc_values, &self.call.values_len, "@_argument");
                try wire.appendNumber(&self.rpc_values, &self.call.values_len, ordinal + 1);
            }
            self.rpc_parameters[index] = .{
                .name_start = @intCast(start),
                .name_len = @intCast(self.call.values_len - start),
                .declared = types.declaredOf(&argument.kind),
                .supplied = true,
                .unnamed = argument.name.len == 0,
                .returned = argument.by_reference,
                .ordinal = @intCast(ordinal),
            };
            self.parameter_count = index + 1;
            try append(&self.query, used, self.parameterName(index));
            if (argument.by_reference) try append(&self.query, used, " OUTPUT");
            try self.bind(index, argument.value);
        }

        fn startCall(self: *Self, db: *DB) anyerror!void {
            const call = &self.call;
            self.origin_use = .none;
            switch (call.procedure) {
                .executesql, .execute, .user => self.startStatements(),
                .prepexec => {
                    try self.keepStatement();
                    self.startStatements();
                },
                .prepare => {
                    try self.keepStatement();
                    // Option 1: the metadata of the result comes back.
                    const single = settings.statementEnd(self.query[0..self.body_len], 0);
                    const describes = call.options & 1 != 0 and settings.skipEmpty(self.query[0..self.body_len], single) == self.body_len;
                    self.phase = if (describes) .describe else .finish;
                },
                .cursorprepare => {
                    try self.keepStatement();
                    self.phase = .finish;
                },
                .unprepare, .cursorunprepare => {
                    const number = call.handle orelse 0;
                    if (!self.prepared.remove(number)) return self.refuse(8179, 16, 2, "Could not find prepared statement with handle {d}.", .{number});
                    self.phase = .finish;
                },
                .cursoropen, .cursorexecute => try self.openCursor(),
                .cursorprepexec => {
                    try self.keepStatement();
                    try self.openCursor();
                },
                .cursorfetch, .cursorclose => {
                    const number = call.cursor orelse 0;
                    const cursor = self.prepared.findCursor(number) orelse
                        return self.refuse(16916, 16, 1, "A cursor with the handle {d} does not exist.", .{number});
                    if (call.procedure == .cursorclose) {
                        self.closeCursor(db, cursor.handle);
                        self.phase = .finish;
                        return;
                    }
                    if (call.fetch == prepared.Fetch.info) {
                        self.phase = .finish;
                        return;
                    }
                    if (call.count < 0) return self.refuse(16914, 16, 1, "The number of rows to fetch must not be negative.", .{});
                    call.window = prepared.window(cursor, call.fetch, call.row, call.count) orelse
                        return self.refuse(16911, 16, 1, "The fetch type {d} is not supported by RAMSQL's server cursors.", .{call.fetch});
                    if (!cursor.scrollable and call.fetch != prepared.Fetch.next and !(call.fetch == prepared.Fetch.first and cursor.first == 0))
                        return self.refuse(16911, 16, 1, "This fetch type cannot be used with forward only cursors.", .{});
                    self.phase = .cursor;
                },
                .cursoroption => return self.refuse(40510, 16, 1, "RAMSQL's server cursors are read only and take no sp_cursoroption.", .{}),
                .reset_connection => {
                    self.resetConnection(db, true);
                    self.phase = .finish;
                },
                .describe_first_result_set, .describe_undeclared_parameters => self.phase = .describe,
            }
        }

        fn startStatements(self: *Self) void {
            self.whole = self.whole or settings.procedural(self.query[0..self.body_len], false);
            self.phase = .statement;
        }

        fn keepStatement(self: *Self) anyerror!void {
            const call = &self.call;
            // The declarations are still at the start of rpc_values.
            call.handle = self.prepared.add(self.rpc_values[0..call.declared_len], self.query[0..self.body_len]) catch
                return self.refuse(701, 17, 123, "There is no room for another prepared statement in this session (at most {d}, {d} bytes of text); unprepare some.", .{ prepared.max_statements, prepared.text_bytes });
        }

        /// Whether the request waits for output parameter values.
        fn wantsOutputs(self: *const Self) bool {
            for (self.rpc_parameters[0..self.parameter_count]) |*parameter| if (parameter.returned) return true;
            return false;
        }

        /// The returned parameters' current values as typed columns of one
        /// row, for writeFinish.
        fn evaluateOutputs(self: *Self, db: *DB) Error!void {
            self.evaluate(db) catch |err| {
                if (blockedError(err)) return error.WouldBlock;
                return self.fail(db, err, "", 1);
            };
            self.columns.plan(&self.result, self.wireOptions());
            self.phase = .finish;
        }

        fn evaluate(self: *Self, db: *DB) anyerror!void {
            var used: usize = 0;
            try append(&self.rpc_expanded, &used, "SELECT ");
            var first = true;
            for (self.rpc_parameters[0..self.parameter_count], 0..) |*parameter, index| {
                if (!parameter.returned) continue;
                if (!first) try append(&self.rpc_expanded, &used, ", ");
                first = false;
                // The declared type, whatever the literal's own.
                try append(&self.rpc_expanded, &used, "CAST(");
                try self.appendCurrent(&used, index);
                try append(&self.rpc_expanded, &used, " AS ");
                try types.appendTypeName(&self.rpc_expanded, &used, parameter.declared, literal_names);
                try append(&self.rpc_expanded, &used, ")");
            }
            self.text_expanded = true;
            self.text_len = used;
            try self.run(db, false);
        }

        fn writeReturned(writer: *Writer, ordinal: usize, name: []const u8) Error!void {
            try writer.byte(0xac); // RETURNVALUE
            try writer.number(ordinal, 2);
            try writer.byte(@intCast(@min(try wire.utf16Length(name), 255)));
            try writer.unicode(name);
            try writer.byte(1); // an output parameter
            try writer.number(0, 4); // user type
            try writer.number(1, 2); // nullable
        }

        fn writeFinish(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (self.work != .rpc) {
                // A batch whose last statement had no DONE of its own (SET,
                // an empty batch) still ends with one.
                if (self.open_done) try writer.done(0, 0);
                return self.endWork();
            }
            const call = &self.call;
            try writer.byte(0x79); // RETURNSTATUS
            try writer.number(@as(u32, @bitCast(call.status)), 4);
            for (calls.slots(call.procedure), 0..) |slot, ordinal| {
                if (!call.returned[@intFromEnum(slot.role)]) continue;
                try writeReturned(writer, ordinal, call.returned_names[@intFromEnum(slot.role)].slice());
                try writer.bytes(&.{ types.Token.intn, 4 });
                if (self.returnedNumber(slot.role)) |number| {
                    try writer.byte(4);
                    try writer.number(@as(u32, @bitCast(@as(i32, @truncate(number)))), 4);
                } else try writer.byte(0);
            }
            if (!call.failed and self.wantsOutputs()) {
                var column: usize = 0;
                for (self.rpc_parameters[0..self.parameter_count], 0..) |*parameter, index| {
                    if (!parameter.returned) continue;
                    var name_buffer: [1040]u8 = undefined;
                    try writeReturned(writer, parameter.ordinal, if (parameter.unnamed) "" else self.returnedName(index, &name_buffer));
                    self.columns.writeOutput(writer, &self.result, column, valueSession(db), &self.scratch, self.wireOptions()) catch |err| {
                        if (err == error.BufferTooSmall) return error.BufferTooSmall;
                        // proceed() takes this step's output back.
                        self.fail(db, err, "", 1);
                        return error.InvalidState;
                    };
                    column += 1;
                }
            }
            self.format_only = call.format_only;
            self.browse = call.browse;
            const more = self.rpc_position < self.request_len;
            try writer.doneToken(0xfe, (if (call.failed) wire.done_error else 0) | (if (more) wire.done_more else 0), 0);
            if (more) self.phase = .call else self.endWork();
        }

        fn returnedNumber(self: *Self, role: calls.Role) ?i64 {
            const call = &self.call;
            const cursor = if (call.cursor) |number| self.prepared.findCursor(number) else null;
            return switch (role) {
                .handle => call.handle,
                .cursor => call.cursor,
                // What the cursor is, whatever was asked for: static, or
                // (fast) forward only, and read only.
                .scroll => if (cursor) |open| (if (open.scrollable) 8 else call.scroll & 0x14) else 0,
                .concurrency => 1,
                .rows => if (cursor) |open| (if (open.rows == prepared.unknown_rows) -1 else open.rows) else 0,
                .row => if (cursor) |open| open.first else null,
                .count => if (cursor) |open| (if (open.rows == prepared.unknown_rows) -1 else open.rows) else null,
                .options => call.options,
                .fetch => call.fetch,
                .statement, .parameters, .code, .value => null,
            };
        }

        // ---- server cursors -----------------------------------------------

        fn openCursor(self: *Self) anyerror!void {
            const call = &self.call;
            const text = self.query[0..self.body_len];
            const start = settings.skipEmpty(text, 0);
            const words: settings.Words = .{ .source = text, .position = start };
            const verb = words.peek();
            const single = settings.skipEmpty(text, settings.statementEnd(text, start)) == text.len;
            if (!has_cursors or !single or !(equal(verb, "select") or equal(verb, "with"))) {
                // SQL Server runs what cannot be a cursor and returns no
                // cursor handle: its rows come at once.
                call.cursor = 0;
                return self.startStatements();
            }
            const cursor = self.prepared.addCursor() catch
                return self.refuse(16914, 16, 1, "This session has {d} server cursors open already; close some.", .{prepared.max_cursors});
            cursor.scrollable = call.scroll & 0x0b != 0 or call.scroll & 0x14 == 0;
            call.cursor = cursor.handle;
            call.stage = 0;
            self.position = start;
            self.phase = .cursor;
        }

        fn cursorStep(self: *Self, db: *DB) Error!void {
            const saved = self.openFront(db);
            const outcome = self.runCursor(db);
            closeFront(db, saved);
            outcome catch |err| {
                if (blockedError(err)) return error.WouldBlock;
                self.fail(db, err, "", 1);
                if (self.call.procedure != .cursorfetch) {
                    self.closeCursor(db, @intCast(self.call.cursor orelse 0));
                    self.call.cursor = 0;
                }
            };
        }

        /// The next engine command of an open or a fetch. A lock wait runs
        /// the same command again.
        fn runCursor(self: *Self, db: *DB) anyerror!void {
            if (comptime !has_cursors) return error.UnsupportedStatement;
            const call = &self.call;
            const cursor = self.prepared.findCursor(call.cursor orelse 0) orelse return error.InvalidState;
            var name_buffer: [32]u8 = undefined;
            var name_len: usize = 0;
            try prepared.appendCursorName(&name_buffer, &name_len, cursor.handle);
            const name = name_buffer[0..name_len];
            if (call.procedure == .cursorfetch) return self.fetchCursor(db, cursor, name);
            var used: usize = 0;
            switch (call.stage) {
                0 => {
                    if (comptime has_front_end) {
                        if (call.preview != .found) {
                            // The translated text; the next step declares it.
                            if (!try self.previewText(db, false, .none) or !call.alone)
                                return self.refuse(16937, 16, 1, "A server cursor cannot be opened on the given statement or statements. Use a default result set or client cursor.", .{});
                            return;
                        }
                    } else {
                        const source = self.query[self.position..self.body_len];
                        const written = trimSpace(source[0..settings.statementEnd(source, 0)]);
                        const text = try self.expand(settings.withoutBrowse(written) orelse written, null, null);
                        self.text_expanded = true;
                        self.text_len = text.len;
                    }
                    try append(&self.scratch, &used, "DECLARE ");
                    try append(&self.scratch, &used, name);
                    try append(&self.scratch, &used, if (cursor.scrollable) " SCROLL CURSOR WITH HOLD FOR " else " CURSOR WITH HOLD FOR ");
                    try append(&self.scratch, &used, self.ranText());
                    try db.execute(self.scratch[0..used], &self.result);
                    // Only a static cursor is counted (SQL Server fills it
                    // when it opens); a forward one reports -1 rows.
                    call.stage = if (cursor.scrollable) 1 else 3;
                },
                1 => {
                    try append(&self.scratch, &used, "MOVE FORWARD ALL IN ");
                    try append(&self.scratch, &used, name);
                    try self.internal(db, self.scratch[0..used]);
                    cursor.rows = @intCast(self.result.affected_rows);
                    call.stage = 2;
                },
                2 => {
                    try append(&self.scratch, &used, "MOVE ABSOLUTE 0 IN ");
                    try append(&self.scratch, &used, name);
                    try self.internal(db, self.scratch[0..used]);
                    call.stage = 3;
                },
                else => {
                    // rpc_expanded still holds the cursor's statement.
                    self.originate(db, self.ranText(), .tables);
                    try self.cursorShape(db, name);
                },
            }
        }

        /// The cursor's columns and no rows.
        fn cursorShape(self: *Self, db: *DB, name: []const u8) anyerror!void {
            if (comptime !has_cursors) return error.UnsupportedStatement;
            if (!try db.describeCursor(name, &self.result)) return error.ObjectNotInPrerequisiteState;
            if (comptime has_front_end) Front.clean(&self.result);
            self.streaming = false;
            self.last_batch = true;
            self.row = 0;
            self.sent = 0;
            self.cursor_rows = true;
            self.phase = .result;
        }

        fn fetchCursor(self: *Self, db: *DB, cursor: *prepared.Cursor, name: []const u8) anyerror!void {
            const call = &self.call;
            const window = call.window;
            if (window.first <= 0 or window.count == 0 or window.first > cursor.rows) {
                // Before the first row or past the last one: no rows.
                try self.cursorShape(db, name);
                cursor.first = if (window.first <= 0) 0 else window.first;
                cursor.fetched = 0;
                call.window.count = 0;
                return;
            }
            var used: usize = 0;
            if (cursor.scrollable and call.stage == 0 and cursor.at != window.first - 1) {
                try append(&self.scratch, &used, "MOVE ABSOLUTE ");
                try wire.appendNumber(&self.scratch, &used, @intCast(window.first - 1));
                try append(&self.scratch, &used, " IN ");
                try append(&self.scratch, &used, name);
                try self.internal(db, self.scratch[0..used]);
                call.stage = 1;
                return;
            }
            try append(&self.rpc_expanded, &used, "FETCH FORWARD ");
            try wire.appendNumber(&self.rpc_expanded, &used, @intCast(window.count));
            try append(&self.rpc_expanded, &used, " FROM ");
            try append(&self.rpc_expanded, &used, name);
            self.text_expanded = true;
            self.text_len = used;
            cursor.at = null;
            try self.run(db, true);
            if (comptime has_front_end) Front.clean(&self.result);
            cursor.first = window.first;
            cursor.fetched = window.count;
            self.cursor_rows = true;
            self.phase = .result;
        }

        // ---- descriptions -------------------------------------------------

        fn describeStep(self: *Self, db: *DB, writer: *Writer) Error!void {
            self.writeDescription(db, writer) catch |err| {
                if (err == error.BufferTooSmall) return error.BufferTooSmall;
                if (blockedError(err)) return error.WouldBlock;
                // proceed() takes this step's output back.
                self.fail(db, err, "", 1);
                return error.InvalidState;
            };
            self.phase = .finish;
        }

        /// writeDescription over the T-SQL runner. All that it asks stays as
        /// it is until the last byte is written: a full buffer runs it again.
        fn writePreview(self: *Self, db: *DB, writer: *Writer) anyerror!void {
            var count: usize = 0;
            if (self.call.procedure == .describe_undeclared_parameters) {
                if (comptime !@hasDecl(DB, "describeParameters")) return error.UnsupportedStatement;
                var oids: [max_parameters]u32 = @splat(0);
                if (try self.previewText(db, true, .none)) {
                    count = self.front.undeclared_count;
                    if (count > oids.len) return error.RequestTooLarge;
                    const saved = self.openFront(db);
                    defer closeFront(db, saved);
                    try db.describeParameters(self.ranText(), oids[0..count], self.scratch[0..count], &self.result);
                }
                try description.metadata(writer, &description.undeclared_parameters);
                for (oids[0..count], 1..) |oid, ordinal| {
                    var name: [1040]u8 = undefined;
                    try description.row(writer, &description.undeclared_parameters, .{
                        .ordinal = ordinal,
                        .name = std.fmt.bufPrint(&name, "@{s}", .{self.front.undeclaredName(ordinal)}) catch return error.UnsupportedValue,
                        .column = description.columnOfOid(oid),
                    });
                }
            } else {
                // @browse_information_mode: 1 as FOR BROWSE, 2 as a cursor;
                // both name the tables.
                const preparing = self.call.procedure == .prepare;
                const tables = !preparing and self.call.options != 0;
                const found = try self.previewText(db, false, if (tables) .tables else .flags);
                if (preparing and !found) return;
                if (found) self.columns.plan(&self.result, self.wireOptions()) else self.columns.count = 0;
                if (preparing) {
                    self.flagColumns();
                    try self.columns.writeMetadata(writer, &self.result);
                } else {
                    count = self.columns.count;
                    const known = if (found) self.knownOrigins() else null;
                    try description.metadata(writer, &description.first_result_set);
                    for (self.columns.items[0..count], 0..) |column, index| {
                        try description.row(writer, &description.first_result_set, .{ .ordinal = index + 1, .name = self.result.column_names[index].slice(), .column = column, .origin = if (known) |store| description.originOf(store, db, index, tables) else null });
                    }
                }
            }
            try writer.doneCommand(0xff, wire.done_count | wire.done_more, 0xc1, count);
            self.origin_use = .none;
        }

        fn writeDescription(self: *Self, db: *DB, writer: *Writer) anyerror!void {
            if (comptime has_front_end) return self.writePreview(db, writer);
            const written = trimSpace(self.query[0..self.body_len]);
            const source = settings.withoutBrowse(written) orelse written;
            var count: usize = 0;
            if (self.call.procedure == .describe_undeclared_parameters) {
                if (comptime !@hasDecl(DB, "describeParameters")) return error.UnsupportedStatement;
                var undeclared: Undeclared = .{};
                const text = try self.expand(source, null, &undeclared);
                var oids: [max_parameters]u32 = @splat(0);
                count = undeclared.count;
                try db.describeParameters(text, oids[0..count], self.scratch[0..count], &self.result);
                try description.metadata(writer, &description.undeclared_parameters);
                for (undeclared.names[0..count], oids[0..count], 1..) |name, oid, ordinal| {
                    try description.row(writer, &description.undeclared_parameters, .{
                        .ordinal = ordinal,
                        .name = source[name.start..][0..name.len],
                        .column = description.columnOfOid(oid),
                    });
                }
            } else {
                if (comptime !@hasDecl(DB, "describe")) return error.UnsupportedStatement;
                const text = try self.expand(source, null, null);
                try db.describe(text, &self.result);
                self.columns.plan(&self.result, self.wireOptions());
                if (self.call.procedure == .prepare) {
                    if (self.columns.count == 0) return;
                    self.originate(db, text, .flags);
                    self.flagColumns();
                    self.origin_use = .none;
                    try self.columns.writeMetadata(writer, &self.result);
                } else {
                    count = self.columns.count;
                    // @browse_information_mode: 1 as FOR BROWSE, 2 as a
                    // cursor; both name the tables.
                    const tables = self.call.options != 0;
                    self.originate(db, text, if (tables) .tables else .flags);
                    const known = self.knownOrigins();
                    self.origin_use = .none;
                    try description.metadata(writer, &description.first_result_set);
                    for (self.columns.items[0..count], 0..) |column, index| {
                        try description.row(writer, &description.first_result_set, .{ .ordinal = index + 1, .name = self.result.column_names[index].slice(), .column = column, .origin = if (known) |store| description.originOf(store, db, index, tables) else null });
                    }
                }
            }
            try writer.doneCommand(0xff, wire.done_count | wire.done_more, 0xc1, count);
        }

        // ---- bulk load ----------------------------------------------------

        /// INSERT BULK: checks the target now, so a wrong name is this
        /// batch's error, and expects the rows in the next message.
        fn insertBulk(self: *Self, db: *DB, source: []const u8, start: usize) anyerror!void {
            if (comptime !has_copy or !@hasDecl(DB, "copyDescribe")) return error.UnsupportedStatement;
            self.position = source.len;
            const dialect = db.dialect;
            db.dialect = .postgres;
            defer db.dialect = dialect;
            // Drivers quote every name. One created without quotes was
            // folded to lower case, so that spelling is tried second.
            for ([_]bool{ false, true }) |fold| {
                var buffer: [16384]u8 = undefined;
                const target = try bulk_load.parse(source[start..], fold, &buffer);
                var used: usize = 0;
                try append(&self.rpc_expanded, &used, "COPY ");
                try append(&self.rpc_expanded, &used, target.table);
                try append(&self.rpc_expanded, &used, " (");
                try append(&self.rpc_expanded, &used, target.columns);
                try append(&self.rpc_expanded, &used, ") FROM STDIN");
                self.text_expanded = true;
                self.text_len = used;
                if (db.copyDescribe(self.rpc_expanded[0..used], &self.scratch)) |_| {
                    self.bulk = .{ .expected = true };
                    return;
                } else |err| {
                    const any: anyerror = err;
                    if (fold or (any != error.TableNotFound and any != error.ColumnNotFound)) return any;
                }
            }
        }

        /// One packet of a BulkLoad message. Its rows are inserted as they
        /// come: only a row cut by the packet's end stays in `message`.
        fn bulkPacket(self: *Self, db: *DB, payload: []const u8, final: bool) void {
            const bulk = &self.bulk;
            if (!bulk.expected and !bulk.failed) {
                self.bulk = .{ .failed = true };
                self.message_len = 0;
                self.note(4002, 16, 1, "The incoming tabular data stream (TDS) protocol stream is incorrect: bulk load data without an INSERT BULK statement.", .{});
            }
            bulk.final = final;
            if (!bulk.failed) {
                if (bulk.position != 0) {
                    std.mem.copyForwards(u8, self.message[0 .. self.message_len - bulk.position], self.message[bulk.position..self.message_len]);
                    self.message_len -= bulk.position;
                    bulk.position = 0;
                }
                if (payload.len > self.message.len - self.message_len) {
                    self.fail(db, error.RequestTooLarge, "", 1);
                    self.dropBulk(db);
                } else {
                    @memcpy(self.message[self.message_len..][0..payload.len], payload);
                    self.message_len += payload.len;
                }
            }
            self.work = .bulk;
            self.phase = .bulk;
        }

        fn dropBulk(self: *Self, db: *DB) void {
            if (comptime has_copy) if (self.bulk.opened) db.copyFail();
            self.bulk.opened = false;
            self.bulk.failed = true;
            self.phase = .bulk;
        }

        /// The packets read so far are used up; the next ones follow.
        fn awaitPackets(self: *Self) void {
            self.work = .none;
            self.quiet = true;
        }

        fn bulkStep(self: *Self, db: *DB) Error!void {
            if (self.bulk.failed) {
                self.message_len = 0;
                if (!self.bulk.final) return self.awaitPackets();
                self.bulk = .{};
                self.phase = .problem;
                return;
            }
            self.bulkRow(db) catch |err| {
                if (blockedError(err)) return error.WouldBlock;
                if (err == error.MalformedPacket and !self.bulk.final) return self.awaitPackets();
                self.fail(db, err, "", 1);
                self.dropBulk(db);
                // The client's Attention ended it: nothing is reported.
                if (self.work == .none) self.bulk = .{};
            };
        }

        fn bulkRow(self: *Self, db: *DB) anyerror!void {
            if (comptime !has_copy) return error.UnsupportedStatement;
            const bulk = &self.bulk;
            const dialect = db.dialect;
            db.dialect = .postgres;
            defer db.dialect = dialect;
            if (!bulk.opened) {
                _ = try db.copyBeginWith(self.ranText(), &self.result);
                bulk.opened = true;
                return;
            }
            if (bulk.waiting) {
                db.copyResume() catch |err| {
                    bulk.opened = blockedError(err);
                    return err;
                };
                bulk.waiting = false;
                return;
            }
            var cursor: wire.Cursor = .{ .source = self.message[bulk.position..self.message_len] };
            if (!bulk.described) {
                try self.bulk_columns.read(&cursor);
                bulk.position += cursor.position;
                bulk.described = true;
                return;
            }
            if (bulk.ended or cursor.source.len == 0) {
                if (!bulk.final) return self.awaitPackets();
                bulk.opened = false;
                const rows = db.copyEnd() catch |err| {
                    self.rolled_back = true;
                    return err;
                };
                self.bulk = .{};
                self.result.clear(rows);
                if (comptime @hasField(DB.Result, "command")) self.result.command = .copy;
                self.work = .batch;
                self.body_len = 0;
                self.position = 0;
                self.notices_due = has_notices;
                self.phase = .result;
                return;
            }
            var fields: [bulk_load.max_columns]?[]const u8 = undefined;
            if (try bulk_load.next(&self.bulk_columns, &cursor, &fields, &self.rpc_values, &self.scratch) == .done) {
                bulk.position += cursor.position;
                bulk.ended = true;
                return;
            }
            bulk.position += cursor.position;
            // A row that waits for a lock is the engine's already; an error
            // has rolled the load back.
            db.copyRow(self.ranText(), fields[0..self.bulk_columns.count]) catch |err| {
                bulk.waiting = blockedError(err);
                bulk.opened = bulk.waiting;
                return err;
            };
        }

        // ---- transaction manager ------------------------------------------

        fn startTransactionRequest(self: *Self, db: *DB, source: []const u8) Error!void {
            const payload = try allHeaders(source);
            if (payload.len < 4) return error.MalformedPacket;
            self.work = .batch;
            self.phase = .result;
            self.body_len = 0;
            self.position = 0;
            self.parameter_count = 0;
            self.open_done = true;
            self.transactionRequest(db, payload) catch |err| {
                if (err == error.MalformedPacket) {
                    self.work = .none;
                    return error.MalformedPacket;
                }
                self.fail(db, err, "", 1);
            };
        }

        fn transactionRequest(self: *Self, db: *DB, payload: []const u8) anyerror!void {
            const operation = le(payload[0..2]);
            if (comptime !has_transactions) return self.refuse(40510, 16, 1, "Transactions are unavailable for this database adapter.", .{});
            switch (operation) {
                5 => { // TM_BEGIN_XACT
                    const name_bytes: usize = @as(usize, payload[3]) * 2;
                    if (payload.len != 4 + name_bytes) return error.MalformedPacket;
                    try self.isolate(db, payload[2]);
                    try self.beginTransaction(db);
                    self.commandDone(.begin);
                },
                7, 8 => { // TM_COMMIT_XACT, TM_ROLLBACK_XACT
                    const name_bytes: usize = @as(usize, payload[2]) * 2;
                    if (name_bytes > payload.len - 4) return error.MalformedPacket;
                    const flags = payload[3 + name_bytes];
                    const continuation = flags & 1 != 0;
                    if (flags & 0xfe != 0) return error.MalformedPacket;
                    if (continuation) {
                        const rest = payload[4 + name_bytes ..];
                        if (rest.len < 2 or rest.len != 2 + @as(usize, rest[1]) * 2) return error.MalformedPacket;
                    } else if (payload.len != 4 + name_bytes) return error.MalformedPacket;
                    if (operation == 8 and name_bytes != 0) {
                        try self.savepoint(db, "ROLLBACK TO SAVEPOINT ", payload[3..][0..name_bytes]);
                        return self.commandDone(.rollback);
                    }
                    if (operation == 7) try self.commitTransaction(db) else try self.rollbackTransaction(db);
                    if (continuation) {
                        try self.isolate(db, payload[4 + name_bytes]);
                        // The end is told before the next one begins.
                        self.phase = .restart;
                    } else if (operation == 7) self.commandDone(.commit) else self.commandDone(.rollback);
                },
                9 => { // TM_SAVE_XACT
                    const name_bytes: usize = @as(usize, payload[2]) * 2;
                    if (name_bytes == 0 or payload.len < 3 + name_bytes) return error.MalformedPacket;
                    if (txStatus(db) == 'I') return self.refuse(628, 16, 0, "Cannot issue SAVE TRANSACTION when there is no active transaction.", .{});
                    try self.savepoint(db, "SAVEPOINT ", payload[3..][0..name_bytes]);
                    self.commandDone(.begin);
                },
                else => return self.refuse(40510, 16, 1, "Distributed transactions are not supported (transaction manager request {d}).", .{operation}),
            }
        }

        fn isolate(self: *Self, db: *DB, level: u8) anyerror!void {
            if (comptime has_front_end) {
                self.front.isolation = switch (level) {
                    0 => return, // as it is
                    1, 2 => .read_committed,
                    3, 5 => .repeatable_read,
                    4 => .serializable,
                    else => return error.MalformedPacket,
                };
                return;
            }
            try self.setIsolation(db, switch (level) {
                0 => return, // as it is
                1 => .read_uncommitted,
                2 => .read_committed,
                3 => .repeatable_read,
                4 => .serializable,
                5 => .snapshot,
                else => return error.MalformedPacket,
            });
        }

        fn savepoint(self: *Self, db: *DB, comptime command: []const u8, name: []const u8) anyerror!void {
            var decoded: [256]u8 = undefined;
            const text = try fromUtf16(name, &decoded);
            var buffer: [600]u8 = undefined;
            var used: usize = 0;
            try append(&buffer, &used, command ++ "\"");
            for (text) |byte| {
                if (byte == '"') try append(&buffer, &used, "\"");
                try append(&buffer, &used, &.{byte});
            }
            try append(&buffer, &used, "\"");
            self.internal(db, buffer[0..used]) catch |err| {
                if (blockedError(err)) return error.UnsupportedStatement;
                return err;
            };
        }

        /// The second half of a commit or rollback that begins a new
        /// transaction.
        fn restartTransaction(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (try self.tellTransaction(db, writer)) return;
            self.beginTransaction(db) catch |err| return self.fail(db, err, "", 1);
            self.commandDone(.begin);
        }

        // ---- the session --------------------------------------------------

        /// sp_reset_connection: DISCARD ALL's session reset (cursors,
        /// prepared statements, settings, temporary objects, locks), after
        /// a rollback unless the client keeps its transaction.
        fn resetConnection(self: *Self, db: *DB, end_transaction: bool) void {
            if (comptime has_front_end) self.front.reset(db, !end_transaction);
            self.cursors_due = false;
            if (comptime @hasDecl(DB, "setAutocommit") and @hasField(DB, "autocommit")) db.autocommit = true;
            if (end_transaction) {
                if (comptime @hasDecl(DB, "rollbackTransaction")) db.rollbackTransaction() catch {};
                self.rolled_back = true;
            }
            self.prepared.clear();
            self.bulk = .{};
            self.nocount = false;
            self.format_only = false;
            self.browse = false;
            self.text_size = 0x7fffffff;
            self.close_cursors = false;
            self.reset_done = true;
            if (comptime @hasDecl(DB, "transactionStatus")) {
                if (db.transactionStatus() != 'I') return;
            }
            self.internal(db, "DISCARD ALL") catch {};
        }

        /// Whether the input begins with a whole Attention packet.
        fn attentionLength(input: []const u8) usize {
            if (input.len < 8 or input[0] != 6) return 0;
            const length = be16(input[2..4]);
            return if (length >= 8 and length <= input.len) length else 0;
        }

        /// The client gave up on the answer at hand: whatever runs, waits
        /// or streams ends here.
        fn abandon(self: *Self, db: *DB) void {
            if (comptime @hasDecl(DB, "requestCancel") and @hasDecl(DB, "blocked")) if (db.blocked()) {
                db.requestCancel();
                // Another text than the parked one: it ends canceled.
                const copying = if (comptime has_copy) db.copyBlocked() else false;
                if (copying) {
                    if (comptime has_copy) db.copyResume() catch {
                        self.bulk.opened = false;
                    };
                } else {
                    db.execute("SELECT 1", &self.result) catch {};
                }
            };
            self.stopFront(db);
            self.closeStream(db);
            if (self.bulk.opened) self.dropBulk(db);
            self.bulk = .{};
            self.endWork();
            self.attention = false;
        }

        fn step(self: *Self, db: *DB, writer: *Writer) Error!void {
            if (self.reset_done) {
                // ENVCHANGE 18: the reset the request asked for is done.
                try writer.bytes(&.{ 0xe3, 3, 0, 18, 0, 0 });
                self.reset_done = false;
                return;
            }
            return switch (self.phase) {
                .call => self.nextCall(db),
                .declared => self.writeDeclared(writer),
                .statement => self.nextStatement(db),
                .cursor => self.cursorStep(db),
                .describe => self.describeStep(db, writer),
                .result => self.writeResult(db, writer),
                .rows => self.writeNextRow(db, writer),
                .problem => self.writeProblem(db, writer),
                .outputs => self.evaluateOutputs(db),
                .finish => self.writeFinish(db, writer),
                .restart => self.restartTransaction(db, writer),
                .bulk => self.bulkStep(db),
                .front => self.frontStep(db),
                .event => self.eventStep(db, writer),
            };
        }

        /// Takes the work's steps until it ends, waits for a lock or more
        /// packets, or the output is full. `consumed`: input this call read.
        fn proceed(self: *Self, db: *DB, out: []u8, consumed: usize) Error!Reply {
            var writer: Writer = .{ .out = out, .packet_size = self.packet_size, .packet_id = self.response_id };
            try writer.open();
            var progressed = consumed != 0;
            var waiting = false;
            self.quiet = false;
            self.pausing = false;
            while (self.work != .none and !self.pausing) {
                const mark = writer;
                const phase = self.phase;
                self.step(db, &writer) catch |err| {
                    writer = mark;
                    switch (err) {
                        error.WouldBlock => {
                            waiting = true;
                            break;
                        },
                        error.BufferTooSmall => {
                            if (mark.pos != 8) break; // go on in the next buffer
                            // One token run larger than the whole buffer.
                            if (phase == .problem) return err;
                            self.note(701, 17, 123, "A row or its metadata is larger than the server's response buffer.", .{});
                            self.fail(db, error.Refused, "", 1);
                        },
                        else => {
                            if (phase == .problem) {
                                // Its text cannot be sent as UTF-16.
                                if (self.problem.length == 0) return err;
                                self.problem.length = 0;
                            } else if (self.work != .none and self.phase == phase) self.fail(db, err, "", 1);
                        },
                    }
                };
                progressed = true;
            }
            var reply: Reply = .{ .consumed = consumed };
            const ended = self.work == .none and !self.quiet;
            if (!ended and writer.pos == writer.start + 8) {
                // Nothing in the last packet: it is not sent.
                writer.pos = writer.start;
                writer.packet_id -%= 1;
            } else writer.seal(ended);
            reply.written = writer.pos;
            self.response_id = if (ended) 1 else writer.packet_id;
            reply.blocked = waiting and !progressed;
            return reply;
        }

        /// The answer to an Attention packet of `length` bytes. As from SQL
        /// Server, the message of a request it `interrupted` ends first and
        /// the acknowledgement is a message of its own: JDBC and tedious
        /// wait for both.
        fn acknowledge(self: *Self, out: []u8, length: usize, interrupted: bool) Error!Reply {
            var used: usize = 0;
            if (interrupted or self.unfinished) {
                var ending: Writer = .{ .out = out, .packet_size = self.packet_size, .packet_id = self.response_id };
                try ending.open();
                try ending.done(wire.done_error, 0);
                ending.seal(true);
                used = ending.pos;
                self.response_id = 1;
                self.unfinished = false;
            }
            var writer: Writer = .{ .out = out[used..], .packet_size = self.packet_size, .packet_id = self.response_id };
            try writer.open();
            try writer.done(wire.done_attention, 0);
            writer.seal(true);
            self.response_id = 1;
            self.attention = false;
            return .{ .consumed = length, .written = used + writer.pos };
        }

        pub fn handle(self: *Self, db: *DB, input: []const u8, out: []u8) Error!Reply {
            // TDS BIT parameters arrive as integer 0/1 (design §4.2).
            if (@hasField(DB, "dialect")) db.dialect = .tds;
            if (self.state == .closed) return error.InvalidState;
            if (self.work != .none) {
                if (out.len < try self.requiredCapacity()) return error.BufferTooSmall;
                const attention_length = attentionLength(input);
                if (attention_length != 0) {
                    self.abandon(db);
                    return self.acknowledge(out, attention_length, true);
                }
                const reply = try self.proceed(db, out, 0);
                if (self.work != .none or reply.written != 0 or reply.blocked) return reply;
                // The packets read so far are used up: on to the next one.
            }
            if (input.len < 8) return .{};
            const packet_length = be16(input[2..4]);
            // Status: EOM 0x01, IGNORE 0x02, RESETCONNECTION 0x08,
            // RESETCONNECTIONSKIPTRAN 0x10 (MS-TDS 2.2.3.1.2). The other bits
            // are ignored, as it says: SqlClient sets 0x04 in every packet
            // of a message but the last.
            const status = input[1];
            if (packet_length < 8 or input[7] != 0) return error.MalformedPacket;
            if (input.len < packet_length) return .{};
            if (out.len < try self.requiredCapacity()) return error.BufferTooSmall;
            const payload = input[8..packet_length];
            const final = status & 1 != 0;
            if (self.state == .ready and input[0] == 6) {
                // Nothing runs any more: only a load or a message in parts
                // is given up.
                self.abandon(db);
                self.message_dropped = false;
                return self.acknowledge(out, packet_length, false);
            }
            if (self.state == .ready and input[0] == 7) {
                if (self.message_len != 0 and !self.bulk.expected) return error.InvalidSequence;
                if (final and status & 0x02 != 0) {
                    self.abandon(db);
                    return .{ .consumed = packet_length };
                }
                self.bulkPacket(db, payload, final);
                return self.proceed(db, out, packet_length);
            }
            // Any other request ends a load that got no rows.
            if (self.bulk.opened or self.bulk.position != 0) return error.InvalidSequence;
            const continued = self.message_len != 0 or self.message_dropped;
            // The PacketID is ignored, as MS-TDS 2.2.3.1.5 says: FreeTDS
            // (pymssql, PHP, Ruby) numbers every packet 1.
            if (continued and input[0] != self.message_type) return error.InvalidSequence;
            if (!final and payload.len == 0) return error.MalformedPacket;
            // A pooled connection is reset before its next request (RB-23):
            // the transaction ends unless SKIPTRAN, then the session's state.
            if (!continued and self.state == .ready and status & 0x18 != 0) self.resetConnection(db, status & 0x08 != 0);
            // IGNORE with EOM: the client abandoned the message.
            if (final and status & 0x02 != 0) {
                self.message_len = 0;
                self.message_dropped = false;
                return .{ .consumed = packet_length };
            }
            if (!final or continued) {
                self.message_type = input[0];
                if (self.message_dropped or payload.len > self.message.len - self.message_len) {
                    if (self.state != .ready) return error.RequestTooLarge;
                    self.message_dropped = true;
                    self.message_len = 0;
                } else {
                    @memcpy(self.message[self.message_len..][0..payload.len], payload);
                    self.message_len += payload.len;
                }
                if (!final) return .{ .consumed = packet_length };
            }
            if (self.state == .ready) {
                self.bulk = .{};
                try self.startRequest(db, input[0], if (continued) self.message[0..self.message_len] else payload);
                // Batches are decoded and RPCs copied by now.
                self.message_len = 0;
                return self.proceed(db, out, packet_length);
            }
            const source = if (continued) self.message[0..self.message_len] else payload;
            defer self.message_len = 0;
            var writer: Writer = .{ .out = out, .packet_size = self.packet_size };
            try writer.open();
            var reply: Reply = .{ .consumed = packet_length };
            if (self.state == .prelogin) {
                if (input[0] != 0x12) return error.InvalidState;
                reply.close = try self.prelogin(source, &writer, &reply);
            } else {
                if (input[0] != 0x10) return error.InvalidState;
                // A reassembled LOGIN7 holds the obfuscated password.
                defer if (continued) std.crypto.secureZero(u8, self.message[0..self.message_len]);
                reply.close = try self.login(db, source, &writer);
            }
            writer.seal(true);
            reply.written = writer.pos;
            if (reply.close) self.state = .closed;
            return reply;
        }

        /// A complete request of a logged-in client becomes the work.
        fn startRequest(self: *Self, db: *DB, kind: u8, source: []const u8) Error!void {
            self.attention = false;
            self.unfinished = false;
            self.response_id = 1;
            const known = kind == 1 or kind == 3 or kind == 0x0e;
            if (self.message_dropped or !known) {
                self.work = .batch;
                self.phase = .statement;
                self.body_len = 0;
                self.position = 0;
                self.parameter_count = 0;
                const dropped = self.message_dropped;
                self.message_dropped = false;
                if (dropped) {
                    self.note(8623, 16, 1, "The request is larger than {d} bytes, the server's limit for one request.", .{max_request_bytes});
                } else self.note(40510, 16, 1, "The TDS packet type {d} is not supported.", .{kind});
                return self.fail(db, error.Refused, "", 1);
            }
            switch (kind) {
                1 => try self.startBatch(db, source),
                3 => try self.startRpc(db, source),
                else => try self.startTransactionRequest(db, source),
            }
        }
    };
}
