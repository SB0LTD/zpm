//! PostgreSQL v3 wire protocol over caller-owned input/output buffers (Layer 1).
//! No socket, allocator, borrowed statement, or borrowed parameter storage.
//! Configure SCRAM before startup for credential authentication. Trust mode is
//! intended only for a caller that explicitly binds to a trusted interface.
//! SQL semantics are those provided by DB; unsupported features return SQLSTATE.
const std = @import("std");
const scram = @import("scram");
const sql = @import("sql");
const LargeObject = sql.large_object_command;
const pg_types = @import("pg_types.sig");
const pg_copy = @import("pg_copy.sig");
pub const local_key = @import("pg_local_key.sig");
/// COPY data formats (text, csv, binary framing and escaping).
pub const copy_format = pg_copy;
pub const max_packet: usize = 65535;
pub const sql_capacity: usize = 65536;

/// Extended-protocol capacities of a session (U-03 / LIM-02 / LIM-06, wave
/// 7 wire lane). Statement texts, their parameter types and portals'
/// rendered SQL share one heap that compacts when it fills; past any limit
/// Parse and Bind fail with 54000 and change nothing. A DB type can set
/// its default with `postgres_limits`; a server sizes them at run time
/// with Session.configureStorage.
pub const Limits = struct {
    /// Live named prepared statements (driver caches: pgx 512, pgJDBC
    /// 256, asyncpg 100); the unnamed statement has its own slot.
    statements: usize = 256,
    /// Live named portals; the unnamed portal has its own slot.
    portals: usize = 64,
    /// Bytes for statement texts, parameter types and portals' SQL.
    heap_bytes: usize = 896 * 1024,
    /// Parameters of one statement (the protocol allows 65535).
    parameters: usize = 65535,
};
pub const default_limits: Limits = .{};
pub const statement_capacity: usize = default_limits.statements;
pub const portal_capacity: usize = default_limits.portals;
pub const parameter_capacity: usize = default_limits.parameters;
/// Memory for COPY FROM rows longer than the session's inline line
/// buffers (Config.copy_line_bytes). The session asks for a block of
/// 3 x the line length (the row and its decoded fields) when a row needs
/// it, doubling as rows grow, and returns it when the COPY ends. A refusal
/// fails the COPY with 53200; without this, a longer row is 54000.
pub const CopyLines = struct {
    context: *anyopaque,
    acquire: *const fn (context: *anyopaque, bytes: usize) ?[]u8,
    release: *const fn (context: *anyopaque, bytes: []u8) void,
};

/// A CancelRequest's key; the caller looks it up (the codec never does).
pub const Cancel = struct { pid: u32, secret: u32 };

const startup_version: u32 = 196608;
const cancel_code: u32 = 80877102;
const ssl_code: u32 = 80877103;
const gss_code: u32 = 80877104;

pub const StartupFrame = union(enum) {
    /// Minimum number of bytes to buffer before checking again.
    incomplete: usize,
    invalid_length,
    protocol_violation: usize,
    unsupported_protocol: usize,
    ssl_request,
    gss_request,
    cancel: Cancel,
    /// The StartupMessage parameters, excluding the length and version.
    startup: []const u8,
};

/// Classify one untyped startup frame, leaving coalesced bytes to the caller.
/// An encryption request alone never changes session or transport state.
pub fn classifyStartup(input: []const u8) StartupFrame {
    if (input.len < 4) return .{ .incomplete = 4 };
    const size: usize = read32(input[0..4]);
    if (size < 4 or size > max_packet) return .invalid_length;
    if (input.len < @min(size, 8)) return .{ .incomplete = @min(size, 8) };
    if (size < 8) return .{ .protocol_violation = size };
    if (input.len < size) return .{ .incomplete = size };
    const version = read32(input[4..8]);
    // Protocol 3.x: a newer minor version is negotiated down to 3.0
    // (NegotiateProtocolVersion), as PostgreSQL does.
    if (version >> 16 == 3) return .{ .startup = input[8..size] };
    return switch (version) {
        startup_version => .{ .startup = input[8..size] },
        ssl_code => if (size == 8) .ssl_request else .{ .protocol_violation = size },
        gss_code => if (size == 8) .gss_request else .{ .protocol_violation = size },
        cancel_code => if (size == 16) .{ .cancel = .{ .pid = read32(input[8..12]), .secret = read32(input[12..16]) } }
            else .{ .unsupported_protocol = size },
        else => .{ .unsupported_protocol = size },
    };
}

/// Inspect only the untyped startup header; never executes a session or SQL.
pub fn isCancelHeader(input: []const u8) bool {
    return input.len >= 8 and read32(input[0..4]) == 16 and read32(input[4..8]) == cancel_code;
}

pub fn parseCancel(input: []const u8) ?Cancel {
    return switch (classifyStartup(input)) {
        .cancel => |key| key,
        else => null,
    };
}
/// `blocked`: the message's statement is parked on a lock (consumed =
/// written = 0); re-deliver the same bytes when the store reports progress.
/// During COPY FROM a row parked on a key wait is already owned by the
/// store: `consumed` then covers the input through that row (written = 0);
/// keep the rest buffered and call handle() again on wake (with or without
/// new input) - the parked row is re-checked before anything is read.
/// A simple Query batch can write one result with `consumed = 0`. Keep the
/// identical input frame at the head of the buffer for the next call.
/// `cancel`: the connection carried a CancelRequest (close it afterwards).
pub const Reply = struct { consumed: usize = 0, written: usize = 0, close: bool = false, blocked: bool = false, cancel: ?Cancel = null };

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
fn keyword(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lower(x) != lower(y)) return false;
    return true;
}
fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}
fn word(source: []const u8, wanted: []const u8) bool {
    var s = trim(source);
    while (s.len >= 2 and s[0] == '-' and s[1] == '-') {
        var end: usize = 2;
        while (end < s.len and s[end] != '\n') : (end += 1) {}
        s = trim(s[end..]);
    }
    if (s.len < wanted.len) return false;
    for (s[0..wanted.len], wanted) |x, y| if (lower(x) != lower(y)) return false;
    return s.len == wanted.len or s[wanted.len] == ' ' or s[wanted.len] == '\t' or s[wanted.len] == '\r' or s[wanted.len] == '\n' or s[wanted.len] == ';';
}
fn trim(s: []const u8) []const u8 {
    var a: usize = 0;
    var b = s.len;
    while (a < b and (s[a] == ' ' or s[a] == '\n' or s[a] == '\r' or s[a] == '\t' or s[a] == ';')) : (a += 1) {}
    while (b > a and (s[b - 1] == ' ' or s[b - 1] == '\n' or s[b - 1] == '\r' or s[b - 1] == '\t' or s[b - 1] == ';')) : (b -= 1) {}
    return s[a..b];
}

fn needsQueryScan(source: []const u8) bool {
    const text = std.mem.trim(u8, source, " \t\r\n\x0b\x0c");
    if (text.len == 0) return false;
    if (std.mem.startsWith(u8, text, "--") or std.mem.startsWith(u8, text, "/*")) return true;
    // A single terminal semicolon is already handled by the ordinary parser.
    const end = if (text[text.len - 1] == ';') text.len - 1 else text.len;
    return std.mem.indexOfScalar(u8, text[0..end], ';') != null;
}

fn read32(s: []const u8) u32 {
    return (@as(u32, s[0]) << 24) | (@as(u32, s[1]) << 16) | (@as(u32, s[2]) << 8) | s[3];
}
fn write32(s: []u8, n: u32) void {
    s[0] = @truncate(n >> 24);
    s[1] = @truncate(n >> 16);
    s[2] = @truncate(n >> 8);
    s[3] = @truncate(n);
}
const Reader = struct {
    bytes: []const u8,
    at: usize = 0,
    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.bytes.len - self.at) return error.ProtocolViolation;
        const v = self.bytes[self.at..][0..n];
        self.at += n;
        return v;
    }
    fn byte(self: *Reader) !u8 {
        return (try self.take(1))[0];
    }
    fn u16be(self: *Reader) !u16 {
        const b = try self.take(2);
        return (@as(u16, b[0]) << 8) | b[1];
    }
    fn u32be(self: *Reader) !u32 {
        return read32(try self.take(4));
    }
    fn string(self: *Reader) ![]const u8 {
        const begin = self.at;
        while (self.at < self.bytes.len) : (self.at += 1) {
            if (self.bytes[self.at] == 0) {
                const v = self.bytes[begin..self.at];
                self.at += 1;
                return v;
            }
        }
        return error.ProtocolViolation;
    }
    fn done(self: *const Reader) !void {
        if (self.at != self.bytes.len) return error.ProtocolViolation;
    }
};

/// FunctionCall body without the frame header. Arguments borrow the input
/// until the caller finishes dispatch. Scalar result formats are independent.
pub const FunctionCall = struct {
    const Self = @This();
    pub const Format = enum(u16) { text = 0, binary = 1 };
    pub const Argument = struct {
        format: Format,
        value: ?[]const u8,
    };

    oid: u32,
    count: u16,
    result_format: Format,
    formats: []const u8,
    values: []const u8,

    fn format(code: u16) error{ProtocolViolation}!Format {
        return switch (code) {
            0 => .text,
            1 => .binary,
            else => error.ProtocolViolation,
        };
    }

    fn value(reader: *Reader) error{ProtocolViolation}!?[]const u8 {
        const len = try reader.u32be();
        if (len == 0xffff_ffff) return null;
        if (len > 0x7fff_ffff) return error.ProtocolViolation;
        return try reader.take(len);
    }

    pub fn decode(body: []const u8) error{ProtocolViolation}!Self {
        var reader: Reader = .{ .bytes = body };
        const oid = try reader.u32be();
        const format_count = try reader.u16be();
        const format_start = reader.at;
        for (0..format_count) |_| _ = try format(try reader.u16be());
        const formats = body[format_start..reader.at];
        const count = try reader.u16be();
        if (format_count > 1 and format_count != count) return error.ProtocolViolation;
        const value_start = reader.at;
        for (0..count) |_| _ = try value(&reader);
        const values = body[value_start..reader.at];
        const result_format = try format(try reader.u16be());
        try reader.done();
        return .{ .oid = oid, .count = count, .result_format = result_format, .formats = formats, .values = values };
    }

    pub const Arguments = struct {
        formats: []const u8,
        reader: Reader,
        index: usize = 0,
        count: usize,

        pub fn next(self: *Arguments) ?Argument {
            if (self.index == self.count) return null;
            const code: u8 = switch (self.formats.len) {
                0 => 0,
                2 => self.formats[1],
                else => self.formats[2 * self.index + 1],
            };
            self.index += 1;
            return .{
                .format = if (code == 0) .text else .binary,
                .value = value(&self.reader) catch unreachable,
            };
        }
    };

    pub fn arguments(self: Self) Arguments {
        return .{ .formats = self.formats, .reader = .{ .bytes = self.values }, .count = self.count };
    }
};

/// Emit a complete FunctionCallResponse. A null result and an empty result
/// are distinct. Capacity is checked before modifying output.
pub fn encodeFunctionCallResponse(output: []u8, result: ?[]const u8) error{BufferTooSmall}!usize {
    const length = if (result) |bytes| bytes.len else 0;
    const header = 9;
    if (output.len < header or length > output.len - header or length > 0x7fff_fff7)
        return error.BufferTooSmall;
    var writer: Writer = .{ .bytes = output };
    const at = try writer.begin('V');
    try writer.u32be(if (result != null) @intCast(length) else 0xffff_ffff);
    if (result) |bytes| try writer.append(bytes);
    writer.end(at);
    return writer.at;
}

pub const StartupMethod = enum { trusted, scram };
pub const routed_startup_capacity = 10000;

/// A routed adapter handles this synchronously after verification. Its
/// slices are borrowed for the call. Commit the route and startup options
/// together, or release any provisional Store lease before returning error.
pub const StartupAdmission = struct {
    method: StartupMethod,
    user: []const u8,
    database: []const u8,
    payload: []const u8,
    /// The session authenticated with role binding (configureRoleAuthentication
    /// or configureRoleCredentials): the adapter binds `user` as the
    /// session's login role (DB.bindAuthenticatedRole) in the routed store
    /// before it applies any startup option, and fails the admission when
    /// it cannot. NOLOGIN (RoleCannotLogin), CONNECTION LIMIT
    /// (TooManyConnectionsForRole) and missing CONNECT
    /// (InsufficientPrivilege) are reported after AuthenticationOk.
    bind_role: bool = false,

    pub fn parameters(self: StartupAdmission) StartupParameters {
        return .{ .reader = .{ .bytes = self.payload } };
    }
};

pub const StartupParameters = struct {
    pub const Parameter = struct { key: []const u8, value: []const u8 };
    reader: Reader,
    ended: bool = false,

    pub fn next(self: *StartupParameters) !?Parameter {
        if (self.ended) return null;
        const key = try self.reader.string();
        if (key.len == 0) {
            try self.reader.done();
            self.ended = true;
            return null;
        }
        return .{ .key = key, .value = try self.reader.string() };
    }
};

fn inspectRoutedStartup(payload: []const u8, method: StartupMethod) !StartupAdmission {
    var params: StartupParameters = .{ .reader = .{ .bytes = payload } };
    var user: ?[]const u8 = null;
    var database: ?[]const u8 = null;
    while (try params.next()) |param| {
        if (equal(param.key, "user")) {
            if (user != null) return error.ProtocolViolation;
            user = param.value;
        } else if (equal(param.key, "database")) {
            if (database != null) return error.ProtocolViolation;
            database = param.value;
        } else if (equal(param.key, "client_encoding") and !clientEncodingAccepted(param.value)) {
            return error.UnsupportedEncoding;
        }
    }
    const requested_user = user orelse return error.UserRequired;
    if (requested_user.len == 0) return error.UserRequired;
    const requested_db = if (database != null and database.?.len != 0) database.? else requested_user;
    if (!std.unicode.utf8ValidateSlice(requested_user) or !std.unicode.utf8ValidateSlice(requested_db)) return error.CharacterNotInRepertoire;
    return .{ .method = method, .user = requested_user, .database = requested_db, .payload = payload };
}

const Writer = struct {
    bytes: []u8,
    at: usize = 0,
    inline fn reserve(self: *Writer, size: usize) error{BufferTooSmall}![]u8 {
        if (size > self.bytes.len - self.at) return error.BufferTooSmall;
        const out = self.bytes[self.at..][0..size];
        self.at += size;
        return out;
    }
    fn append(self: *Writer, bytes: []const u8) !void {
        @memcpy(try self.reserve(bytes.len), bytes);
    }
    fn byte(self: *Writer, b: u8) !void {
        (try self.reserve(1))[0] = b;
    }
    fn u16be(self: *Writer, n: u16) !void {
        std.mem.writeInt(u16, (try self.reserve(2))[0..2], n, .big);
    }
    fn u32be(self: *Writer, n: u32) !void {
        write32(try self.reserve(4), n);
    }
    fn textField(self: *Writer, text: []const u8) !void {
        const field = try self.reserve(4 + text.len);
        write32(field[0..4], @intCast(text.len));
        @memcpy(field[4..], text);
    }
    fn string(self: *Writer, s: []const u8) !void {
        try self.append(s);
        try self.byte(0);
    }
    fn begin(self: *Writer, tag: u8) !usize {
        const header = try self.reserve(5);
        header[0] = tag;
        write32(header[1..], 4);
        return self.at - 4;
    }
    fn end(self: *Writer, p: usize) void {
        write32(self.bytes[p..][0..4], @intCast(self.at - p));
    }
    fn empty(self: *Writer, tag: u8) !void {
        _ = try self.begin(tag);
    }
    fn number(self: *Writer, value: i64) !void {
        var digits: [20]u8 = undefined;
        var n: u64 = if (value < 0) @as(u64, @intCast(-(value + 1))) + 1 else @intCast(value);
        var i = digits.len;
        while (true) {
            i -= 1;
            digits[i] = @as(u8, @intCast(n % 10)) + '0';
            n /= 10;
            if (n == 0) break;
        }
        if (value < 0) try self.byte('-');
        try self.append(digits[i..]);
    }
};

pub fn Session(comptime DB: type) type {
    return SessionWithAdmission(DB, false);
}

/// Hosts using an existing adapter may supply an optional startup callback
/// and caller-owned scratch. The configured scratch is required until the
/// connection has finished startup.
pub fn SessionWithAdmission(comptime DB: type, comptime external_admission: bool) type {
    const has_result_streams = @hasDecl(DB, "executeStreaming") and @hasDecl(DB, "nextResultBatch") and @hasDecl(DB, "resultStreamActive");
    const T = pg_types.Types(DB.Result);
    const has_copy = @hasDecl(DB, "copyBegin");
    const inline_wide_values = @hasDecl(DB.Result, "inline_value_bytes") and DB.Result.inline_value_bytes != 0;
    const has_simple_batch = @hasDecl(DB, "simple_query_batches") and DB.simple_query_batches;
    const detects_admission = @hasDecl(DB, "admitPostgresStartup");
    const has_admission = detects_admission or external_admission;
    const has_primary_key = @hasDecl(DB, "executeDetachedPrimaryKey") and
        (if (@hasDecl(DB, "detached_primary_key")) DB.detached_primary_key else true);
    const has_cached_primary_key = @hasDecl(DB, "executeCachedDetachedPrimaryKey") and
        (if (@hasDecl(DB, "detached_cached_primary_key")) DB.detached_cached_primary_key else true);
    const KeyView = if (@hasDecl(DB, "DetachedKeyView") and @hasDecl(DB, "viewCachedDetachedPrimaryKey")) DB.DetachedKeyView else void;
    const primary_key_sql_capacity = 256;
    const result_format_capacity = 256;
    const CopyInfo = if (has_copy) DB.CopyInfo else struct {};
    const line_bytes: usize = if (has_copy) DB.copy_line_bytes else 1;
    const field_capacity: usize = if (has_copy) (CopyInfo{}).types.len else 1;
    // COPY FROM / TO 'file': the engine opens, reads and writes the file.
    const has_copy_files = has_copy and @hasDecl(DB, "copyFileOpen") and @hasDecl(DB, "CopyFileClose");
    const CopyFileClose = if (has_copy_files) DB.CopyFileClose else void;
    const limits: Limits = if (@hasDecl(DB, "postgres_limits")) DB.postgres_limits else default_limits;
    // A server that always configures run-time storage can drop the
    // inline default (`postgres_inline_storage = false`).
    const inline_storage = !@hasDecl(DB, "postgres_inline_storage") or DB.postgres_inline_storage;
    return struct {
        const Self = @This();
        const utc_session: T.Session = .{};

        /// COPY FROM STDIN state (design §4.7). `remaining` counts the
        /// bytes of the current CopyData body not yet consumed (bodies are
        /// streamed, so their size is not bounded by the caller's input
        /// buffer); `carry` holds an incomplete row across messages
        /// (Config.copy_line_bytes); `discard` drops CopyData/CopyDone/
        /// CopyFail after an error, as PostgreSQL does.
        const CopyState = struct {
            mode: enum { none, in, discard } = .none,
            portal: ?usize = null,
            remaining: usize = 0,
            info: CopyInfo = .{},
            sql: [sql_capacity]u8 = undefined,
            sql_start: usize = 0,
            sql_len: usize = 0,
            /// Inline row buffers; `grown` replaces both (CopyLines).
            carry: [line_bytes]u8 = undefined,
            carry_len: usize = 0,
            /// The carry may hold complete rows (left by a parked row).
            carry_rows: bool = false,
            scratch: [2 * line_bytes]u8 = undefined,
            grown: ?[]u8 = null,
            header_pending: bool = false,
            binary_header: bool = false,
            ended: bool = false,
            eol: pg_copy.Eol = .unknown,
            /// COPY FROM's line (or binary tuple) number, for its CONTEXT.
            line_no: u64 = 0,
            /// COPY FROM 'file': the open file the rows are read from
            /// (no CopyData arrives; the COPY runs until the file ends or
            /// a row parks on a key wait).
            file: ?usize = null,
            file_close: ?CopyFileClose = null,
            /// The frame that started a file COPY left it parked.
            file_blocked: bool = false,
        };
        const Fed = struct { used: usize = 0, blocked: bool = false };

        const SimpleBatch = struct {
            position: usize = 0,
            remaining: usize = 0,
            source_length: usize = 0,
            /// COPY takes ownership of the complete Query in CopyState.sql.
            owned: bool = false,
        };

        const SimpleCopySource = struct {
            source: []const u8,
            command_start: usize,
        };

        /// Sync: the implicit extended group commits; deferred constraint
        /// triggers may use the session's result storage (B11 wave 5).
        fn finishGroup(self: *Self, db: *DB) !void {
            if (comptime @hasDecl(DB, "finishExtendedWith")) return db.finishExtendedWith(&self.result);
            return db.finishExtended();
        }

        fn valueSession(db: *DB) *const T.Session {
            if (@hasDecl(DB, "valueSession")) return db.valueSession();
            return &utc_session;
        }
        const Name = struct {
            bytes: [64]u8 = @splat(0),
            len: usize = 0,
            fn set(self: *Name, value: []const u8) !void {
                if (value.len > self.bytes.len) return error.NameCapacity;
                @memcpy(self.bytes[0..value.len], value);
                self.len = value.len;
            }
            pub fn slice(self: *const Name) []const u8 {
                return self.bytes[0..self.len];
            }
        };
        /// A prepared statement: its text and parameter types live in the
        /// session heap (U-03), from `block`: the text, then the OIDs as
        /// native u32 at the next 4-byte boundary.
        pub const Statement = struct {
            live: bool = false,
            name: Name = .{},
            hash: u32 = 0,
            block: u32 = 0,
            len: u32 = 0,
            count: u32 = 0,
            single_parameter: ?ParameterSpan = null,
        };
        pub const DetachedPrimaryKey = struct { source: []const u8, oid: u32, key: ?i64 };
        const PrimaryKeyInput = struct {
            // One small additional buffer per portal. Larger templates keep
            // the existing rendered-SQL execution path.
            sql: [primary_key_sql_capacity]u8 = undefined,
            len: usize,
            oid: u32,
            key: ?i64,

            fn proposal(self: *const PrimaryKeyInput) DetachedPrimaryKey {
                return .{ .source = self.sql[0..self.len], .oid = self.oid, .key = self.key };
            }
        };
        /// A portal: its rendered SQL lives in the session heap from
        /// `block`; rows a suspended portal had left when another statement
        /// needed the result are DataRow messages at `rows_block` (RB-18).
        pub const Portal = struct {
            primary_key: if (has_primary_key) ?PrimaryKeyInput else void = if (has_primary_key) null else {},
            live: bool = false,
            name: Name = .{},
            hash: u32 = 0,
            block: u32 = 0,
            len: u32 = 0,
            rows_block: ?u32 = null,
            rows_len: u32 = 0,
            rows_at: u32 = 0,
            formats: [result_format_capacity]u16 = @splat(0),
            format_count: usize = 0,
            row: usize = 0,
            complete: bool = false,
            streaming: bool = false,
            result_rows: usize = 0,
            affected: usize = 0,
            rolled_back: bool = false,
            command: []const u8 = "",
            /// Savepoint depth when bound: ROLLBACK TO closes newer portals.
            level: usize = 0,
            /// Bytes the portal's text shares with its statement's (before
            /// the first interpolated parameter): error positions there.
            shared: usize = 0,
            fn format(self: *const Portal, c: usize) u16 {
                return if (self.format_count == 0) 0 else self.formats[if (self.format_count == 1) 0 else c];
            }
        };

        /// Extended-protocol storage (U-03 / LIM-02 / LIM-06, wave 7 wire
        /// lane): statement and portal slots (slot 0 of each is the
        /// unnamed one) and the heap their texts share. A caller sizes it
        /// at run time (`Storage.bytesFor`, `Storage.carve`) and installs
        /// it with configureStorage before startup; otherwise the session
        /// uses its inline storage of `DB.postgres_limits` (default_limits).
        pub const Storage = struct {
            statements: []Statement,
            portals: []Portal,
            heap: []u8,
            parameters: usize,

            /// Bytes `carve` needs for `config`.
            pub fn bytesFor(config: Limits) usize {
                return std.mem.alignForward(usize, (config.statements + 1) * @sizeOf(Statement), 8) +
                    std.mem.alignForward(usize, (config.portals + 1) * @sizeOf(Portal), 8) + std.mem.alignForward(usize, config.heap_bytes, 8);
            }

            /// Storage for `config` out of caller memory (bytesFor bytes,
            /// 8-byte aligned), every slot free.
            pub fn carve(bytes: []align(8) u8, config: Limits) error{BufferTooSmall}!Storage {
                if (bytes.len < bytesFor(config) or config.heap_bytes > 0xffff0000) return error.BufferTooSmall;
                var at: usize = 0;
                const statements: []Statement = @as([*]Statement, @ptrCast(@alignCast(bytes.ptr)))[0 .. config.statements + 1];
                at = std.mem.alignForward(usize, (config.statements + 1) * @sizeOf(Statement), 8);
                const portals: []Portal = @as([*]Portal, @ptrCast(@alignCast(bytes.ptr + at)))[0 .. config.portals + 1];
                at += std.mem.alignForward(usize, (config.portals + 1) * @sizeOf(Portal), 8);
                for (statements) |*s| s.* = .{};
                for (portals) |*p| p.* = .{};
                return .{ .statements = statements, .portals = portals, .heap = bytes[at..][0..config.heap_bytes], .parameters = config.parameters };
            }
        };
        const InlineStorage = if (inline_storage) struct {
            statements: [limits.statements + 1]Statement = @splat(.{}),
            portals: [limits.portals + 1]Portal = @splat(.{}),
            heap: [limits.heap_bytes]u8 align(8) = undefined,
        } else struct {};

        /// The heap: blocks of [header][payload], 8-byte aligned, appended at
        /// `top`. A freed block at the top is popped at once (and the free
        /// ones below it); others are reclaimed by compaction, which slides
        /// live blocks down and updates their owners.
        const Heap = struct {
            const header = 16;
            const no_block = std.math.maxInt(u32);
            bytes: []u8 = &.{},
            top: usize = 0,
            last: u32 = no_block,

            fn size(self: *const Heap, at: usize) u32 {
                return std.mem.readInt(u32, self.bytes[at..][0..4], .little);
            }
            fn owner(self: *const Heap, at: usize) u32 {
                return std.mem.readInt(u32, self.bytes[at + 4 ..][0..4], .little);
            }
            fn previous(self: *const Heap, at: usize) u32 {
                return std.mem.readInt(u32, self.bytes[at + 8 ..][0..4], .little);
            }
            fn setOwner(self: *Heap, at: usize, value: u32) void {
                std.mem.writeInt(u32, self.bytes[at + 4 ..][0..4], value, .little);
            }
            fn write(self: *Heap, at: usize, block_size: u32, block_owner: u32, before: u32) void {
                std.mem.writeInt(u32, self.bytes[at..][0..4], block_size, .little);
                std.mem.writeInt(u32, self.bytes[at + 4 ..][0..4], block_owner, .little);
                std.mem.writeInt(u32, self.bytes[at + 8 ..][0..4], before, .little);
            }
        };
        const OwnerKind = enum(u32) { statement = 1, portal_sql = 2, portal_rows = 3 };
        fn ownerCode(kind: OwnerKind, index: usize) u32 {
            return (@intFromEnum(kind) << 30) | @as(u32, @intCast(index));
        }

        fn ensureStorage(self: *Self) void {
            if (self.storage != null) return;
            if (comptime inline_storage) {
                self.storage = .{ .statements = &self.inline_slots.statements, .portals = &self.inline_slots.portals, .heap = &self.inline_slots.heap, .parameters = limits.parameters };
                self.heap = .{ .bytes = &self.inline_slots.heap };
            }
        }

        /// Install run-time sized storage (before startup; see Storage).
        pub fn configureStorage(self: *Self, storage: Storage) error{ProtocolViolation}!void {
            if (self.startup) return error.ProtocolViolation;
            self.storage = storage;
            self.heap = .{ .bytes = storage.heap };
        }

        /// The largest frame this session accepts (LIM-28): at most the
        /// caller's input buffer, which must hold a whole frame.
        pub fn configureMaxMessage(self: *Self, bytes: usize) void {
            self.max_message = @max(bytes, 1024);
        }

        pub fn statementSlots(self: *Self) []Statement {
            self.ensureStorage();
            return if (self.storage) |storage| storage.statements else &.{};
        }
        pub fn portalSlots(self: *Self) []Portal {
            self.ensureStorage();
            return if (self.storage) |storage| storage.portals else &.{};
        }
        /// The heap's bytes (contracts check stale bytes never leak).
        pub fn heapBytes(self: *Self) []u8 {
            self.ensureStorage();
            return self.heap.bytes;
        }
        fn parameterLimit(self: *Self) usize {
            self.ensureStorage();
            return @min(if (self.storage) |storage| storage.parameters else 0, 65535);
        }
        pub fn statementSource(self: *const Self, s: *const Statement) []const u8 {
            return self.heap.bytes[s.block..][0..s.len];
        }
        pub fn statementOids(self: *const Self, s: *const Statement) []u32 {
            const at = s.block + std.mem.alignForward(usize, s.len, 4);
            return oidView(self.heap.bytes[at..][0 .. @as(usize, s.count) * 4]);
        }
        pub fn portalSource(self: *const Self, p: *const Portal) []const u8 {
            return self.heap.bytes[p.block..][0..p.len];
        }

        const Capacity = enum { statements, portals, parameters, heap };
        /// 54000 with what ran out, for every extended-protocol limit.
        fn capacityError(self: *Self, which: Capacity) anyerror {
            self.capacity = which;
            return switch (which) {
                .statements => error.StatementCapacity,
                .portals => error.PortalCapacity,
                .parameters => error.ParameterCapacity,
                .heap => error.StatementMemoryCapacity,
            };
        }

        /// Free space after the last block (payload room for a new one).
        fn heapTail(self: *Self) []u8 {
            const start = self.heap.top + Heap.header;
            if (start >= self.heap.bytes.len) return &.{};
            return self.heap.bytes[start..];
        }
        /// At least `need` payload bytes at the top, compacting once.
        fn heapEnsure(self: *Self, need: usize) bool {
            if (self.heapTail().len >= need) return true;
            self.heapCompact();
            return self.heapTail().len >= need;
        }
        /// The payload at heapTail()[0..len] becomes a block of `owner`.
        fn heapCommit(self: *Self, len: usize, kind: OwnerKind, index: usize) u32 {
            const at = self.heap.top;
            const block_size: u32 = @intCast(std.mem.alignForward(usize, Heap.header + len, 8));
            self.heap.write(at, block_size, ownerCode(kind, index), self.heap.last);
            self.heap.last = @intCast(at);
            self.heap.top = at + block_size;
            return @intCast(at + Heap.header);
        }
        fn heapFree(self: *Self, payload: u32) void {
            const at = payload - Heap.header;
            self.heap.setOwner(at, 0);
            while (self.heap.last != Heap.no_block and self.heap.owner(self.heap.last) == 0) {
                self.heap.top = self.heap.last;
                self.heap.last = self.heap.previous(self.heap.last);
            }
        }
        /// Slides every live block down over the free ones (rare: the
        /// unnamed statement and portal reuse the top).
        fn heapCompact(self: *Self) void {
            var read: usize = 0;
            var write_at: usize = 0;
            var last: u32 = Heap.no_block;
            const statements = self.statementSlots();
            const portals = self.portalSlots();
            while (read < self.heap.top) {
                const block_size = self.heap.size(read);
                const code = self.heap.owner(read);
                if (code != 0) {
                    if (write_at != read) std.mem.copyForwards(u8, self.heap.bytes[write_at..][0..block_size], self.heap.bytes[read..][0..block_size]);
                    self.heap.write(write_at, block_size, code, last);
                    const payload: u32 = @intCast(write_at + Heap.header);
                    const index = code & 0x3fffffff;
                    switch (code >> 30) {
                        @intFromEnum(OwnerKind.statement) => statements[index].block = payload,
                        @intFromEnum(OwnerKind.portal_sql) => portals[index].block = payload,
                        else => portals[index].rows_block = payload,
                    }
                    last = @intCast(write_at);
                    write_at += block_size;
                }
                read += block_size;
            }
            self.heap.top = write_at;
            self.heap.last = last;
        }

        fn dropStatement(self: *Self, s: *Statement) void {
            if (!s.live) return;
            s.live = false;
            // The engine's pg_prepared_statements entry goes with it.
            if (comptime @hasDecl(DB, "closeStatement")) {
                if (s.name.len != 0) if (self.current_database) |db| db.closeStatement(s.name.slice());
            }
            self.heapFree(s.block);
        }
        fn dropPortal(self: *Self, p: *Portal) void {
            if (!p.live) return;
            if (p.streaming) {
                if (comptime has_result_streams) {
                    if (self.current_database) |db| db.closeResultStream()
                    else self.close_scan_pending = true;
                }
                p.streaming = false;
            }
            p.live = false;
            if (p.rows_block) |block| self.heapFree(block);
            p.rows_block = null;
            self.heapFree(p.block);
            if (self.active_portal) |active| if (active == self.portalIndex(p)) {
                self.active_portal = null;
            };
        }
        const AdmissionState = struct {
            payload: if (detects_admission) [routed_startup_capacity]u8 else void = undefined,
            external: if (external_admission) ?AdmissionHook else void = if (external_admission) null else {},
            len: usize = 0,
            rejected: bool = false,
        };

        pub const AdmissionHook = struct {
            context: *anyopaque,
            scratch: []u8,
            admit: *const fn (*anyopaque, *DB, StartupAdmission) anyerror!void,
            /// Optional cluster utility dispatch for one simple-query frame.
            /// The returned slice is a static PostgreSQL command tag.
            utility: ?*const fn (*anyopaque, *DB, []const u8) anyerror!?[]const u8 = null,
            /// Role logins (configureRoleAuthentication or
            /// configureRoleCredentials): the startup user's verifier from
            /// the store the request routes to, found before SCRAM starts
            /// and without admitting the client. `fallback` is the
            /// configured source (credentials or the single verifier); a
            /// user the routed store does not know must come back with
            /// `found` false and a stand-in verifier (the fallback's), so
            /// unknown users and wrong passwords take one path. Required
            /// with role authentication: without it a routed role login
            /// fails.
            lookup: ?*const fn (*anyopaque, *DB, StartupAdmission, scram.Source, *scram.Lookup) void = null,
        };

        pub fn configureStartupAdmission(self: *Self, hook: AdmissionHook) !void {
            if (comptime !external_admission) return error.UnsupportedStatement else {
                if (self.startup or self.admission.rejected or self.admission.external != null) return error.ProtocolViolation;
                if (hook.scratch.len < routed_startup_capacity) return error.BufferTooSmall;
                self.admission.external = hook;
            }
        }

        fn routing(self: *const Self) bool {
            if (comptime detects_admission) return true;
            if (comptime external_admission) return self.admission.external != null;
            return false;
        }

        fn startupScratch(self: *Self) []u8 {
            if (comptime external_admission) if (self.admission.external) |hook| return hook.scratch;
            if (comptime detects_admission) return &self.admission.payload;
            return &.{};
        }

        startup: bool = false,
        /// client_encoding (sql.encoding's number; UTF8 for SQL_ASCII, which
        /// converts nothing): what text sent to the client is converted to.
        client_encoding: u8 = utf8_encoding,
        /// The encoding the frame being handled was read in: a SET inside a
        /// Query changes what follows it, not the text already read.
        frame_encoding: u8 = utf8_encoding,
        /// The statement or portal name a failed lookup asked for.
        missing: Name = .{},
        /// The client bytes an invalid-encoding error names (RB-16).
        bad_text: [4]u8 = undefined,
        bad_text_len: u8 = 0,
        /// The Bind parameter (1-based) whose binary value was refused.
        bad_parameter: u32 = 0,
        /// A protocol violation's PostgreSQL text (exec_bind_message's
        /// parameter count checks); empty: the generic text.
        violation_text: [192]u8 = undefined,
        violation_len: u8 = 0,
        /// Bytes of a SCRAM client's startup packet kept in copy.sql until
        /// it authenticates (its settings then apply; RB-30).
        deferred_startup: usize = 0,
        failed: bool = false,
        waiting_for_command: bool = false,
        /// The frame being handled is a Parse with its Sync right behind it
        /// (PQprepare): the client reads the Parse's own outcome.
        parse_alone: bool = false,
        oversize_remaining: usize = 0,
        oversize_tag: u8 = 0,
        authentication: ?scram.Server = null,
        /// StartupMessage user and database as the client sent them (cut at
        /// 64 bytes): a server's log names the login of a failed or
        /// completed authentication without reading secrets (loginUser).
        login_user: [64]u8 = @splat(0),
        login_user_len: u8 = 0,
        login_database: [64]u8 = @splat(0),
        login_database_len: u8 = 0,
        role_authentication: bool = false,
        role_credentials: ?*const scram.Credentials = null,
        /// Role logins also check catalog-stored passwords (rolpassword).
        role_catalog: bool = false,
        admission: if (has_admission) AdmissionState else void = if (has_admission) .{} else {},
        /// Extended-protocol storage (U-03): the inline default until a
        /// caller configures run-time sized storage.
        inline_slots: InlineStorage = .{},
        storage: ?Storage = null,
        heap: Heap = .{},
        /// Hints into caller-owned statement slots. Always verify the full
        /// name and live state: closing, reusing or moving a slot is safe.
        statement_hints: [32]usize = @splat(0),
        /// What an extended-protocol 54000 ran out of (its message).
        capacity: Capacity = .statements,
        /// Largest accepted frame (LIM-28; configureMaxMessage).
        max_message: usize = max_packet,
        result: DB.Result = if (@hasField(DB.Result, "keep_finished")) .{ .keep_finished = true } else .{},
        /// Bytes of the response an error leaves in front of it: the rows
        /// the failed statement finished (finishedRows).
        kept_output: usize = 0,
        /// Valid only during handle(); never retained between codec calls.
        current_database: ?*DB = null,
        close_scan_pending: bool = false,
        row_stream_requested: bool = false,
        /// Inline-result builds: the bounded wide-value memory of `result`
        /// (DB.Result.inline_value_bytes; 54000 beyond it), bound on first
        /// use. External-result builds bind wide values with the rows.
        wide_values: if (inline_wide_values) [DB.Result.inline_value_bytes]u8 else void = if (inline_wide_values) undefined else {},
        active_portal: ?usize = null,
        /// Every live portal has an index below this bound (Bind raises it;
        /// closeIdlePortals drops them all and resets it). Starts at the
        /// maximum, so the first close also scans slots kept from before.
        portal_high: usize = std.math.maxInt(usize),
        /// A fused PK read inside a transaction block leaves the unnamed
        /// portal deferred: its Bind body and row count, bound (and marked
        /// complete) only when a later message could observe the portal.
        /// Zero length: no deferred portal.
        deferred_portal: [deferred_portal_capacity]u8 = undefined,
        deferred_portal_len: u16 = 0,
        deferred_portal_rows: u8 = 0,
        commit_rolled_back: bool = false,
        backend_pid: u32 = 1,
        backend_secret: u32 = 0,
        copy: CopyState = .{},
        /// Embedder memory for COPY FROM rows longer than copy_line_bytes.
        copy_lines: ?CopyLines = null,
        simple_batch: SimpleBatch = .{},
        /// One pending frontend frame, drained in caller-sized result batches.
        /// The frame stays buffered until completion; a limited Execute can
        /// suspend its portal with the database snapshot still retained.
        result_response: struct {
            kind: enum { none, simple, batch, extended, copy } = .none,
            portal: usize = 0,
            limit: u32 = 0,
            emitted: usize = 0,
            /// `.simple`, `.copy` of a single-statement Query: the streamed
            /// statement's span in the Query text (each batch binds exactly
            /// that text again).
            source_start: usize = 0,
            source_len: usize = 0,
            /// `.copy` (COPY TO STDOUT streamed in result batches): the
            /// portal it runs in, the next row of the held batch to write,
            /// whether the last batch was fetched and the stream finished.
            copy_portal: ?usize = null,
            copy_row: usize = 0,
            copy_last: bool = false,
            copy_closed: bool = false,
        } = .{},
        /// Messages lane (B11 wave 6): the client's query text the running
        /// statement came from, where the statement starts in it, and the
        /// first byte from which engine positions no longer map onto it
        /// (an interpolated parameter). Valid while one frame is handled.
        message_query: []const u8 = "",
        message_offset: usize = 0,
        message_limit: usize = std.math.maxInt(usize),

        /// `self.* = .{}` without embedding the session's default image (its
        /// inline statement and portal storage and result: about a megabyte,
        /// nearly all zero bytes; sql.mem_init).
        pub fn initInPlace(self: *Self) void {
            sql.mem_init.initInPlace(Self, self);
        }

        /// Copy a verifier and a fresh CSPRNG nonce before any startup bytes.
        /// Every accepted connection needs its own unpredictable nonce; the
        /// protocol layer intentionally owns no RNG or transport configuration.
        pub fn configureAuthentication(self: *Self, verifier: *const scram.Verifier, server_nonce: []const u8) scram.Error!void {
            if (self.startup or self.authentication != null) return error.AuthenticationState;
            if (comptime has_admission) if (self.admission.rejected) return error.AuthenticationState;
            self.authentication = try scram.Server.init(verifier, server_nonce);
        }

        /// The transport calls this after verified TLS and before StartupMessage.
        pub fn configureChannelBinding(self: *Self, digest: []const u8, require: bool) scram.Error!void {
            if (self.startup) return error.AuthenticationState;
            if (self.authentication) |*auth| return auth.configureEndpoint(digest, require);
            return error.AuthenticationState;
        }

        /// Authenticate using a verifier and require its exact username to
        /// resolve to a SQL login role. Callers opt in before startup. The
        /// default SCRAM configuration retains the embedding's session role.
        pub fn configureRoleAuthentication(self: *Self, verifier: *const scram.Verifier, server_nonce: []const u8) scram.Error!void {
            if (comptime !has_admission and !@hasDecl(DB, "bindAuthenticatedRole")) return error.AuthenticationFailed;
            try self.configureAuthentication(verifier, server_nonce);
            self.role_authentication = true;
        }

        /// Borrow a validated credential set until StartupMessage is read.
        /// As with single-verifier authentication, the application supplies a
        /// fresh CSPRNG nonce. Configuration errors close the connection.
        pub fn configureRoleCredentials(self: *Self, credentials: *const scram.Credentials, server_nonce: []const u8) scram.Error!void {
            if (self.startup or self.authentication != null) return error.AuthenticationState;
            self.authentication = .{ .state = .failed };
            if (comptime !@hasDecl(DB, "bindAuthenticatedRole")) return error.AuthenticationFailed;
            if (credentials.verifiers.len == 0) return error.InvalidVerifier;
            self.authentication = try scram.Server.initUnselected(server_nonce);
            self.role_credentials = credentials;
            self.role_authentication = true;
        }

        /// After configureRoleAuthentication or configureRoleCredentials: a
        /// role whose rolpassword holds a SCRAM-SHA-256 secret authenticates
        /// with it (DB.roleLoginSecret); other roles keep the configured
        /// verifiers (scram.lookupCatalog). An expired VALID UNTIL fails.
        pub fn configureCatalogPasswords(self: *Self) scram.Error!void {
            if (self.startup or !self.role_authentication) return error.AuthenticationState;
            self.role_catalog = true;
        }

        /// An output of this size is sufficient before any SQL mutation occurs.
        pub fn responseCapacity() usize {
            if (@hasDecl(DB.Result, "storageBytesFor")) return responseCapacityFor(DB.Result.default_row_capacity) catch unreachable;
            return @sizeOf(DB.Result) * 2 + 4096;
        }

        pub fn responseCapacityFor(row_capacity: usize) error{BufferTooSmall}!usize {
            const bytes = if (@hasDecl(DB.Result, "storageBytesFor")) DB.Result.storageBytesFor(row_capacity) catch return error.BufferTooSmall else @sizeOf(DB.Result);
            const multiplied = @mulWithOverflow(bytes, 2);
            const total = @addWithOverflow(multiplied[0], 4096);
            if (multiplied[1] != 0 or total[1] != 0) return error.BufferTooSmall;
            return total[0];
        }

        pub fn requiredCapacity(self: *const Self) error{BufferTooSmall}!usize {
            return responseCapacityFor(self.result.boundRows());
        }

        /// A ReadyForQuery boundary in an open block can arm the reactor's
        /// monotonic idle timer. A partial command leaves the state intact.
        pub fn idleTransactionTimeout(self: *const Self, db: *const DB) u32 {
            if (comptime @hasDecl(DB, "idleTransactionTimeout")) {
                if (self.waiting_for_command) return db.idleTransactionTimeout();
            }
            return 0;
        }

        /// After ReadyForQuery with no live portal, COPY or queued statement,
        /// nothing reads the result storage before the next statement
        /// rewrites it: an owner may return its pages to the OS (PERF-16).
        pub fn resultStorageIdle(self: *const Self) bool {
            if (!self.startup or !self.waiting_for_command or self.copy.mode != .none or self.continuingSimpleQuery() or
                self.active_portal != null or self.oversize_remaining != 0) return false;
            const storage = self.storage orelse return true;
            for (storage.portals) |*portal_value| if (portal_value.live) return false;
            return true;
        }

        pub fn waitingForCopyInput(self: *const Self) bool {
            return self.copy.mode == .in;
        }

        pub fn continuingSimpleQuery(self: *const Self) bool {
            return self.simple_batch.source_length != 0;
        }

        pub fn continuingResponse(self: *const Self) bool {
            return self.continuingSimpleQuery() or self.result_response.kind != .none;
        }

        /// A completed COPY can leave SQL work runnable without socket input.
        pub fn queuedSimpleQuery(self: *const Self) bool {
            return self.simple_batch.owned and self.copy.mode == .none;
        }

        pub const DetachedCandidate=union(enum) {metadata,describe:[]const u8,execute:[]const u8};
        /// A scheduling proposal, never authorization to execute arbitrary SQL
        /// under a read lock. The caller must bind execute/describe sources in
        /// an independent read-only context and reject unsupported plans first.
        /// Session ownership, database immutability, private Describe support,
        /// idle autocommit state and output capacity remain caller obligations.
        fn detachedReady(self: *const Self) bool {
            // The detached paths send and read UTF8 only.
            if (comptime client_conversion) if (self.client_encoding != utf8_encoding) return false;
            return self.startup and !self.failed and !self.continuingResponse() and self.copy.mode==.none and self.active_portal==null and
                self.oversize_remaining==0 and (self.authentication==null or self.authentication.?.state==.complete);
        }
        pub fn detachedCandidate(self:*Self,input:[]const u8) ?DetachedCandidate {
            if(!self.detachedReady()) return null;
            return self.detachedFrame(input) catch null;
        }

        /// A transaction control statement the reactor may answer without the
        /// exclusive lane (lazy transaction blocks, round 3): one complete
        /// simple Query holding exactly BEGIN / START TRANSACTION with
        /// transaction modes, or COMMIT / END / ROLLBACK / ABORT. Anything
        /// else (comments, AND CHAIN, a second statement) is left to the
        /// serialized path, which also issues every warning.
        pub const DetachedControl = struct {
            kind: enum { begin, commit, rollback },
            modes: ControlModes = if (ControlModes == void) {} else .{},
            consumed: usize,
            /// The statement text (for pg_stat_activity), in the input.
            source: []const u8 = &.{},
            /// Extended protocol: Bind of a prepared BEGIN into the unnamed
            /// portal plus its Execute (as pgjdbc starts a transaction),
            /// answered with BindComplete and CommandComplete; `sync` when a
            /// Sync followed and was consumed too (then ReadyForQuery).
            extended: bool = false,
            sync: bool = false,
        };
        const ControlModes = if (@hasDecl(DB, "LazyBeginModes")) DB.LazyBeginModes else void;

        pub fn detachedControl(self: *Self, input: []const u8) ?DetachedControl {
            if (comptime ControlModes == void) return null;
            if (input.len != 0 and input[0] == 'B') return self.extendedBegin(input);
            if (!self.waiting_for_command or !self.detachedReady() or input.len < 6 or input[0] != 'Q') return null;
            if (comptime has_admission) if (self.admission.rejected) return null;
            const size = read32(input[1..5]);
            if (size < 5 or size > self.max_message or @as(usize, size) + 1 > input.len) return null;
            const body = input[5 .. @as(usize, size) + 1];
            if (body[body.len - 1] != 0) return null;
            var control = parseControl(body[0 .. body.len - 1]) orelse return null;
            control.consumed = @as(usize, size) + 1;
            control.source = body[0 .. body.len - 1];
            return control;
        }

        /// Bind (unnamed portal, no parameters) of a prepared statement that
        /// is a plain BEGIN, then Execute of that portal, then either a Bind
        /// into the unnamed portal (which replaces the BEGIN portal unseen)
        /// or a Sync. Anything else stays on the serialized path.
        fn extendedBegin(self: *Self, input: []const u8) ?DetachedControl {
            if (!self.waiting_for_command or !self.detachedReady()) return null;
            if (comptime has_admission) if (self.admission.rejected) return null;
            if (self.active_portal) |active| if (active == 0) return null;
            if (input.len < 5) return null;
            const bind_size = read32(input[1..5]);
            if (bind_size < 4 or bind_size > self.max_message or @as(usize, bind_size) + 1 > input.len) return null;
            var r: Reader = .{ .bytes = input[5 .. @as(usize, bind_size) + 1] };
            const portal_name = r.string() catch return null;
            if (portal_name.len != 0) return null;
            const statement_name = r.string() catch return null;
            const formats = r.u16be() catch return null;
            const parameters = r.u16be() catch return null;
            if (formats != 0 or parameters != 0) return null;
            const result_formats = r.u16be() catch return null;
            _ = r.take(@as(usize, result_formats) * 2) catch return null;
            r.done() catch return null;
            const prepared = self.findStatement(statement_name) orelse return null;
            if (prepared.count != 0) return null;
            var at: usize = @as(usize, bind_size) + 1;
            // Execute ('E', length 9): the unnamed portal, any row limit.
            if (input.len < at + 10 or input[at] != 'E' or read32(input[at + 1 ..][0..4]) != 9 or input[at + 5] != 0) return null;
            at += 10;
            if (input.len < at + 5) return null;
            const sync = input[at] == 'S' and read32(input[at + 1 ..][0..4]) == 4;
            if (sync) {
                at += 5;
            } else if (!(input[at] == 'B' and input.len > at + 5 and input[at + 5] == 0)) return null;
            const source = self.statementSource(prepared);
            var control = parseControl(source) orelse return null;
            if (control.kind != .begin) return null;
            control.consumed = at;
            control.source = source;
            control.extended = true;
            control.sync = sync;
            return control;
        }

        /// Answer a recognized control statement under the caller's shared
        /// gate. Null: the connection cannot take it lazily (the caller
        /// hands the frame to the serialized path, nothing was consumed).
        pub fn handleDetachedControl(self: *Self, db: *DB, control: DetachedControl, output: []u8) error{BufferTooSmall}!?Reply {
            if (comptime ControlModes == void) return null;
            if (output.len < try self.requiredCapacity()) return error.BufferTooSmall;
            // As every simple Query (exec_simple_query): the unnamed statement
            // and portal go first. Null leaves the frame to the serialized
            // path, which drops them the same way.
            if (control.extended) {
                if (!db.lazyBegin(control.modes, control.source)) return null;
                // As Bind into the unnamed portal: it replaces the old one.
                const portals = self.portalSlots();
                if (portals.len != 0 and portals[0].live) self.dropPortal(&portals[0]);
                self.deferred_portal_len = 0;
                var w: Writer = .{ .bytes = output };
                const bound = try w.begin('2');
                w.end(bound);
                const frame = try w.begin('C');
                try w.string("BEGIN");
                w.end(frame);
                if (control.sync) try self.readyAfterDetachedRead(db, &w);
                return .{ .consumed = control.consumed, .written = w.at };
            }
            self.beginSimpleFrame(db, control.source) catch return null;
            const tag: []const u8 = switch (control.kind) {
                .begin => if (db.lazyBegin(control.modes, control.source)) "BEGIN" else return null,
                .commit => if (db.lazyEnd(true, control.source)) |committed| (if (committed) "COMMIT" else "ROLLBACK") else return null,
                .rollback => if (db.lazyEnd(false, control.source)) |_| "ROLLBACK" else return null,
            };
            var w: Writer = .{ .bytes = output };
            const frame = try w.begin('C');
            try w.string(tag);
            w.end(frame);
            // The block's end closes its portals.
            self.closeIdlePortals(db);
            try self.readyAfterDetachedRead(db, &w);
            return .{ .consumed = control.consumed, .written = w.at };
        }

        fn controlWord(text: []const u8, at: *usize) ?[]const u8 {
            var i = at.*;
            while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) i += 1;
            const start = i;
            if (i < text.len and (text[i] == ',' or text[i] == ';')) {
                at.* = i + 1;
                return text[start .. i + 1];
            }
            while (i < text.len and ((text[i] >= 'a' and text[i] <= 'z') or (text[i] >= 'A' and text[i] <= 'Z'))) i += 1;
            if (i == start) {
                at.* = i;
                return null;
            }
            at.* = i;
            return text[start..i];
        }

        fn controlIs(token: ?[]const u8, expected: []const u8) bool {
            const actual = token orelse return false;
            if (actual.len != expected.len) return false;
            for (actual, expected) |a, e| if ((if (a >= 'a' and a <= 'z') a - 32 else a) != e) return false;
            return true;
        }

        /// BEGIN [WORK | TRANSACTION] [modes], START TRANSACTION [modes],
        /// COMMIT | END [WORK | TRANSACTION] [AND NO CHAIN],
        /// ROLLBACK | ABORT [WORK | TRANSACTION] [AND NO CHAIN], with an
        /// optional trailing semicolon. Modes: ISOLATION LEVEL ..., READ
        /// ONLY, READ WRITE, [NOT] DEFERRABLE, optionally comma separated,
        /// each at most once.
        fn parseControl(text: []const u8) ?DetachedControl {
            if (comptime ControlModes == void) return null;
            var at: usize = 0;
            const first = controlWord(text, &at);
            var control: DetachedControl = .{ .kind = .begin, .consumed = 0 };
            var modes_allowed = false;
            if (controlIs(first, "BEGIN")) {
                modes_allowed = true;
            } else if (controlIs(first, "START")) {
                if (!controlIs(controlWord(text, &at), "TRANSACTION")) return null;
                modes_allowed = true;
            } else if (controlIs(first, "COMMIT") or controlIs(first, "END")) {
                control.kind = .commit;
            } else if (controlIs(first, "ROLLBACK") or controlIs(first, "ABORT")) {
                control.kind = .rollback;
            } else return null;
            var tok = controlWord(text, &at);
            if (!controlIs(first, "START") and (controlIs(tok, "WORK") or controlIs(tok, "TRANSACTION"))) tok = controlWord(text, &at);
            var seen_isolation = false;
            var seen_access = false;
            var seen_deferrable = false;
            var after_mode = false;
            var seen_comma = false;
            while (tok) |current| {
                if (controlIs(tok, ";")) {
                    if (seen_comma and !after_mode) return null;
                    tok = controlWord(text, &at);
                    break;
                }
                if (!modes_allowed) {
                    // AND NO CHAIN only (AND CHAIN starts the next block).
                    if (!controlIs(tok, "AND") or !controlIs(controlWord(text, &at), "NO") or !controlIs(controlWord(text, &at), "CHAIN")) return null;
                    modes_allowed = false;
                    tok = controlWord(text, &at);
                    if (tok != null and !controlIs(tok, ";")) return null;
                    continue;
                }
                if (controlIs(tok, ",")) {
                    if (!after_mode) return null;
                    after_mode = false;
                    seen_comma = true;
                    tok = controlWord(text, &at);
                    continue;
                }
                _ = current;
                if (controlIs(tok, "ISOLATION")) {
                    if (seen_isolation or !controlIs(controlWord(text, &at), "LEVEL")) return null;
                    seen_isolation = true;
                    const level = controlWord(text, &at);
                    if (controlIs(level, "SERIALIZABLE")) {
                        control.modes.isolation = .serializable;
                    } else if (controlIs(level, "REPEATABLE")) {
                        if (!controlIs(controlWord(text, &at), "READ")) return null;
                        control.modes.isolation = .repeatable_read;
                    } else if (controlIs(level, "READ")) {
                        const which = controlWord(text, &at);
                        if (controlIs(which, "COMMITTED")) {
                            control.modes.isolation = .read_committed;
                        } else if (controlIs(which, "UNCOMMITTED")) {
                            control.modes.isolation = .read_uncommitted;
                        } else return null;
                    } else return null;
                } else if (controlIs(tok, "READ")) {
                    if (seen_access) return null;
                    seen_access = true;
                    const which = controlWord(text, &at);
                    if (controlIs(which, "ONLY")) {
                        control.modes.read_only = true;
                    } else if (controlIs(which, "WRITE")) {
                        control.modes.read_only = false;
                    } else return null;
                } else if (controlIs(tok, "DEFERRABLE")) {
                    if (seen_deferrable) return null;
                    seen_deferrable = true;
                    control.modes.deferrable = true;
                } else if (controlIs(tok, "NOT")) {
                    if (seen_deferrable or !controlIs(controlWord(text, &at), "DEFERRABLE")) return null;
                    seen_deferrable = true;
                    control.modes.deferrable = false;
                } else return null;
                after_mode = true;
                tok = controlWord(text, &at);
            }
            if (tok != null or (modes_allowed and !after_mode and seen_comma)) return null;
            // Only whitespace may follow.
            while (at < text.len) : (at += 1) switch (text[at]) {
                ' ', '\t', '\n', '\r' => {},
                else => return null,
            };
            return control;
        }

        /// Largest Bind body a fused read in a block defers (pgjdbc's is
        /// about 30 bytes); a longer one is bound at once.
        const deferred_portal_capacity = 256;

        pub const DetachedKeyExchange = struct {
            key: DetachedPrimaryKey,
            formats: []const u8,
            consumed: usize,
            /// The Bind body (a transaction block binds its unnamed portal).
            bind: []const u8 = &.{},

            /// A one-message local transport can replay this shape with another
            /// binary integer. The exchange must already be admitted by the
            /// ordinary session and store. The shape carries no execution right.
            pub fn localRequest(self: DetachedKeyExchange, frame: []const u8) ?local_key.Request {
                if (frame.len != self.consumed or self.key.key == null) return null;
                return self.captureLocalRequest(frame) catch null;
            }

            fn captureLocalRequest(self: DetachedKeyExchange, frame: []const u8) !?local_key.Request {
                var fields: Reader = .{ .bytes = self.bind };
                if (try fields.byte() != 0) return null;
                _ = try fields.string(); // already resolved by detachedBind
                if (try fields.u16be() != 1 or try fields.u16be() != 1 or try fields.u16be() != 1) return null;
                const key = try fields.take(try fields.u32be());
                const request = local_key.Request.capture(frame, key) orelse return null;
                if (request.match(frame) != self.key.key) return null;
                return request;
            }
        };

        /// Recognize a complete unnamed Bind, unlimited Execute, and Sync.
        /// Borrow the statement and frame until the caller consumes the input.
        /// A miss leaves the ordinary decoder in charge of all three frames.
        pub fn detachedKeyExchange(self: *Self, input: []const u8) ?DetachedKeyExchange {
            if (comptime !has_cached_primary_key) return null;
            if (!self.waiting_for_command or !self.detachedReady() or input.len < 5 or input[0] != 'B') return null;
            if (comptime has_admission) if (self.admission.rejected) return null;
            const size = read32(input[1..5]);
            if (size < 4 or size > self.max_message) return null;
            const end = @as(usize, size) + 1;
            const execute_sync = "E\x00\x00\x00\x09\x00\x00\x00\x00\x00S\x00\x00\x00\x04";
            if (end + execute_sync.len > input.len or !equal(input[end..][0..execute_sync.len], execute_sync)) return null;
            return self.detachedBind(input[5..end], end + execute_sync.len) catch null;
        }

        fn detachedBind(self: *Self, body: []const u8, consumed: usize) !?DetachedKeyExchange {
            var r: Reader = .{ .bytes = body };
            if (try r.byte() != 0) return null;
            const stmt = try self.statement(try r.string());
            if (stmt.count != 1 or stmt.single_parameter == null or stmt.len > primary_key_sql_capacity or !integralParameter(self.statementOids(stmt)[0])) return null;
            const oid = self.statementOids(stmt)[0];
            const format_count = try r.u16be();
            if (format_count > 1) return null;
            const format = if (format_count == 0) 0 else try r.u16be();
            if (format > 1 or try r.u16be() != 1) return null;
            const length = try r.u32be();
            var key: ?i64 = null;
            if (length != 0xffffffff) {
                const bytes = try r.take(length);
                if (format == 0 and (bytes.len > 20 or !integerText(bytes))) return null;
                key = primaryKeyNumber(bytes, oid, format) orelse return null;
            }
            const result_count = try r.u16be();
            if (result_count > result_format_capacity) return null;
            const formats = try r.take(@as(usize, result_count) * 2);
            try r.done();
            var index: usize = 0;
            while (index < formats.len) : (index += 2) if (formats[index] != 0 or formats[index + 1] > 1) return null;
            // The unnamed portal's slot (detachedReady: none is suspended).
            if (self.portalSlots().len == 0) return null;
            return .{
                .key = .{ .source = self.statementSource(stmt), .oid = oid, .key = key },
                .formats = formats,
                .consumed = consumed,
                .bind = body,
            };
        }

        /// Execute the recognized exchange under the caller's detached-read
        /// ownership. The DB must leave its result untouched on a cache miss.
        pub fn handleDetachedKeyExchange(self: *Self, db: *DB, exchange: DetachedKeyExchange, output: []u8) error{BufferTooSmall}!?Reply {
            if (comptime !has_cached_primary_key) return null;
            if (output.len < try self.requiredCapacity()) return error.BufferTooSmall;
            var w: Writer = .{ .bytes = output };
            var execution_error: ?anyerror = null;
            const view: ?KeyView = if (comptime KeyView == void) null else
                db.viewCachedDetachedPrimaryKey(exchange.key.source, exchange.key.oid, exchange.key.key, output) catch |err| failed: {
                    execution_error = err;
                    break :failed null;
                };
            const found = view != null or execution_error != null or (db.executeCachedDetachedPrimaryKey(exchange.key.source, exchange.key.oid, exchange.key.key, &self.result) catch |err| failed: {
                execution_error = err;
                break :failed true;
            });
            if (!found) return null;
            // Inside a (lazy) transaction block the unnamed portal outlives
            // Sync, run to completion, until the next Bind or the block's
            // end, as in PostgreSQL. This Bind replaces the old one; the new
            // portal is bound only if a later message could observe it
            // (settleDeferredPortal), a long Bind body at once.
            const in_block = if (@hasDecl(DB, "transactionStatus")) db.transactionStatus() != 'I' else false;
            const deferring = in_block and exchange.bind.len <= deferred_portal_capacity;
            if (in_block) {
                self.deferred_portal_len = 0;
                const unnamed = &self.portalSlots()[0];
                if (deferring) {
                    if (unnamed.live) self.dropPortal(unnamed);
                    try w.empty('2');
                } else {
                    var bind_reader: Reader = .{ .bytes = exchange.bind };
                    self.bind(db, &bind_reader, &w) catch |err| switch (err) {
                        error.BufferTooSmall => return error.BufferTooSmall,
                        else => return null,
                    };
                }
            } else try w.empty('2');
            const bind_end = w.at;
            const columns = if (comptime KeyView == void) self.result.column_count else
                if (view) |projection| projection.columns.len else self.result.column_count;
            if (execution_error == null and exchange.formats.len > 2 and exchange.formats.len / 2 != columns)
                execution_error = error.ProtocolViolation;
            try self.writeNotice(db, &w);
            if (execution_error == null) {
                self.commit_rolled_back = false;
                if (self.writeKeyResult(db, &w, exchange.formats, view)) |row_count| {
                    if (deferring) {
                        @memcpy(self.deferred_portal[0..exchange.bind.len], exchange.bind);
                        self.deferred_portal_len = @intCast(exchange.bind.len);
                        self.deferred_portal_rows = @intCast(row_count);
                    } else if (in_block) self.completeUnnamedPortal(row_count);
                } else |err| {
                    w.at = bind_end;
                    execution_error = err;
                }
            }
            if (execution_error) |err| {
                try self.writeError(db, &w, err);
                if (@hasDecl(DB, "failTransaction")) db.failTransaction();
            }
            // A detached read cannot open an implicit extended transaction.
            self.closeIdlePortals(db);
            try self.readyAfterDetachedRead(db, &w);
            return .{ .consumed = exchange.consumed, .written = w.at };
        }

        /// The unnamed portal after a fused PK read: run to completion.
        fn completeUnnamedPortal(self: *Self, row_count: usize) void {
            const unnamed = &self.portalSlots()[0];
            unnamed.complete = true;
            unnamed.row = 0;
            unnamed.result_rows = row_count;
            unnamed.affected = 0;
            unnamed.rolled_back = false;
            unnamed.command = "select";
        }

        /// Before a message that could observe the deferred unnamed portal,
        /// bind it as the fused read's Bind would have. Sync and Flush leave
        /// it alone; a simple Query, a Bind or a Close of the unnamed portal
        /// replace or close it, so it is dropped unbound. Every other message
        /// (Parse, Describe, Execute, Close of a statement, ...) binds it
        /// first, while the statement and savepoint level are unchanged.
        fn settleDeferredPortal(self: *Self, db: *DB, tag: u8, body: []const u8) !void {
            switch (tag) {
                'S', 'H' => return,
                'Q' => {
                    self.deferred_portal_len = 0;
                    return;
                },
                'B' => if (body.len != 0 and body[0] == 0) {
                    self.deferred_portal_len = 0;
                    return;
                },
                'C' => if (body.len >= 2 and body[0] == 'P' and body[1] == 0) {
                    self.deferred_portal_len = 0;
                    return;
                },
                else => {},
            }
            try self.bindDeferredPortal(db);
        }

        fn bindDeferredPortal(self: *Self, db: *DB) !void {
            const len = self.deferred_portal_len;
            if (len == 0) return;
            self.deferred_portal_len = 0;
            var r: Reader = .{ .bytes = self.deferred_portal[0..len] };
            // Its BindComplete went out with the fused read.
            var discarded: [8]u8 = undefined;
            var sink: Writer = .{ .bytes = &discarded };
            try self.bind(db, &r, &sink);
            self.completeUnnamedPortal(self.deferred_portal_rows);
        }

        fn writeKeyResult(self: *Self, db: *DB, w: *Writer, formats: []const u8, view: ?KeyView) !usize {
            const present = if (comptime KeyView == void) self.result.row_count != 0 else
                if (view) |projection| projection.version != null else self.result.row_count != 0;
            if (comptime KeyView != void) {
                if (view) |projection| {
                    if (present) try self.projectedKeyRow(db, w, formats, projection);
                } else try self.rows(db, w, formats, 0, self.result.row_count);
            } else try self.rows(db, w, formats, 0, self.result.row_count);
            const tag = try w.begin('C');
            try w.append(if (present) "SELECT 1\x00" else "SELECT 0\x00");
            w.end(tag);
            return @intFromBool(present);
        }

        fn projectedKeyRow(self: *Self, db: *DB, w: *Writer, formats: []const u8, view: KeyView) !void {
            const session = valueSession(db);
            const tag = try w.begin('D');
            try w.u16be(@intCast(view.columns.len));
            var scratch: @TypeOf(self.result.cells[0]) = undefined;
            for (view.types, 0..) |data_type, index| {
                if (comptime @hasDecl(KeyView, "textBytes")) if (view.textBytes(index)) |text| {
                    try w.textField(text);
                    continue;
                };
                const format_index = if (formats.len == 2) 1 else index * 2 + 1;
                const binary = formats.len != 0 and formats[format_index] == 1;
                try self.dataCell(db, w, view.cell(index, &scratch), data_type, session, binary, null);
            }
            w.end(tag);
        }

        /// Additional scheduling hint for unlimited Execute. Portal storage
        /// owns the template through the complete handler call. It does not
        /// authorize execution or replace the rendered-SQL fallback.
        pub fn detachedPrimaryKey(self: *Self, input: []const u8) ?DetachedPrimaryKey {
            if (comptime !has_primary_key) return null;
            if (!self.detachedReady() or input.len < 5 or input[0] != 'E') return null;
            const size = read32(input[1..5]);
            if (size < 4 or size > self.max_message or @as(usize,size)+1 > input.len) return null;
            var r: Reader = .{.bytes=input[5..@as(usize,size)+1]};
            const frame = self.executeFrame(&r) catch return null;
            if (frame.limit != 0 or frame.portal.complete) return null;
            if (frame.portal.primary_key) |*key| return key.proposal();
            return null;
        }

        fn executeFrame(self: *Self, r: *Reader) !struct { portal: *Portal, limit: u32 } {
            const name = try r.string();
            const limit = try r.u32be();
            try r.done();
            // pq_getmsgint reads a signed count: not positive is every row.
            return .{ .portal = try self.portal(name), .limit = if (limit > 0x7fffffff) 0 else limit };
        }
        fn detachedFrame(self:*Self,input:[]const u8) !?DetachedCandidate {
            if(input.len<5) return null;
            const size=read32(input[1..5]);
            if(size<4 or size>self.max_message or @as(usize,size)+1>input.len) return null;
            var r:Reader=.{.bytes=input[5..@as(usize,size)+1]};
            switch(input[0]) {
                'Q'=>{const source=try r.string();try r.done();return .{.execute=source};},
                // These mutate only per-session protocol state. Parse's type
                // inference calls Describe, which must use the private context.
                // Parse analysis of untyped parameters (U-02) binds on the
                // serialized path.
                'P'=>{
                    if(!@hasDecl(DB,"describe")) return null;
                    _=try r.string();
                    const source=try r.string();
                    const count=try r.u16be();
                    for(0..count) |_| if(try r.u32be()==0) return null;
                    // Undeclared parameters ($n beyond the types) too.
                    var single:?ParameterSpan=null;
                    if(try scan(source,null,null,&single,self.parameterLimit())>count) return null;
                    // parse() analyses a statement whose Sync follows: only
                    // one the private context can bind may run there (not a
                    // write, nextval() or a row lock).
                    const next=input[@as(usize,size)+1..];
                    if(count==0 and next.len!=0 and next[0]=='S' and analyzedStatement(source)) return .{.describe=source};
                    return .metadata;
                },
                'B','C'=>return .metadata,
                'H','S'=>{try r.done();return .metadata;},
                'D'=>{
                    const kind=try r.byte();const name=try r.string();try r.done();
                    if(kind=='P') {
                        const portal_value=try self.portal(name);
                        if(portal_value.rows_block!=null) return null;
                        return .{.describe=self.portalSource(portal_value)};
                    }
                    if(kind=='S') {
                        const statement_value=try self.statement(name);
                        // Parameterized statement Describe interpolates NULLs;
                        // retain its serialized path instead of a SQL-sized
                        // speculative buffer on every query's stack.
                        if(statement_value.count!=0) return null;
                        return .{.describe=self.statementSource(statement_value)};
                    }
                    return null;
                },
                'E'=>{
                    const frame=try self.executeFrame(&r);
                    if(frame.limit!=0) return null; // suspended portals retain their owner
                    const portal_value=frame.portal;
                    if(portal_value.complete) return .metadata;
                    if(portal_value.rows_block!=null) return null;
                    if (comptime @hasDecl(DB, "finishExtended")) {
                        // A detached read can finish without opening a store
                        // transaction only once its Sync boundary is known.
                        const following = input[@as(usize, size) + 1..];
                        if (following.len < 5 or following[0] != 'S' or read32(following[1..5]) != 4) return null;
                    }
                    return .{.execute=self.portalSource(portal_value)};
                },
                else=>return null,
            }
        }

        fn discardOversize(self: *Self, db: *DB, input: []const u8, output: []u8, prefix: usize) error{BufferTooSmall}!Reply {
            const consumed = @min(input.len, self.oversize_remaining);
            self.oversize_remaining -= consumed;
            if (self.oversize_remaining != 0 or self.failed) return .{ .consumed = prefix + consumed };
            var writer: Writer = .{ .bytes = output };
            try failure(&writer, "54000", "SQL message exceeds the configured packet capacity");
            if (@hasDecl(DB, "failTransaction")) db.failTransaction();
            // Query and FunctionCall are simple-protocol messages.
            if (self.oversize_tag == 'Q' or self.oversize_tag == 'F') {
                if (comptime @hasDecl(DB, "abortExtended")) db.abortExtended();
                try self.ready(db, &writer);
            } else self.failed = true;
            return .{ .consumed = prefix + consumed, .written = writer.at };
        }

        pub fn handle(self: *Self, db: *DB, input: []const u8, output: []u8) error{BufferTooSmall}!Reply {
            self.current_database = db;
            defer self.current_database = null;
            if (self.close_scan_pending) {
                if (comptime has_result_streams) db.closeResultStream();
                self.close_scan_pending = false;
            }
            if (output.len < try self.requiredCapacity()) return error.BufferTooSmall;
            if (comptime inline_wide_values) {
                if (self.result.values.bytes.len == 0) self.result.bindValueMemory(&self.wide_values);
            }
            self.ensureStorage();
            if (self.oversize_remaining != 0) return self.discardOversize(db, input, output, 0);
            if (comptime has_admission) if (self.admission.rejected) return .{ .close = true };
            if (self.authentication) |*auth| if (auth.state == .failed) return .{ .close = true };
            if (has_copy and self.copy.mode != .none) return self.copyHandle(db, input, output);
            if (!self.startup) return self.handleStartup(db, input, output);
            if (self.queuedSimpleQuery()) {
                return self.dispatchFrame(db, 'Q', self.copy.sql[0 .. self.simple_batch.source_length + 1], output, 0);
            }
            const prefix: usize = 1;
            if (input.len < prefix + 4) return .{};
            const size = read32(input[prefix..][0..4]);
            var w: Writer = .{ .bytes = output };
            if (size < 4 or size > self.max_message) {
                self.waiting_for_command = false;
                // Drain an oversized frame without retaining it (RB-24):
                // a message PostgreSQL reads with its large limit (1 GB:
                // Query, Parse, Bind, FunctionCall) gets a SQL error and the
                // session stays synchronized; the small control messages
                // beyond the limit are FATAL, as pq_getmessage makes them.
                if ((self.authentication == null or self.authentication.?.state == .complete) and size > self.max_message and size < 0x40000000 and
                    (input[0] == 'Q' or input[0] == 'P' or input[0] == 'B' or input[0] == 'F')) {
                    self.oversize_remaining = size - 4;
                    self.oversize_tag = input[0];
                    return self.discardOversize(db, input[5..], output, 5);
                }
                try failure(&w, "08P01", "invalid packet length");
                return .{ .consumed = @min(input.len, prefix + 4), .written = w.at, .close = true };
            }
            const total: usize = @as(usize, size) + prefix;
            if (input.len < total) return .{};
            self.parse_alone = input[0] == 'P' and input.len > total and input[total] == 'S';
            return self.dispatchFrame(db, input[0], input[5..total], output, total);
        }

        /// Handle a prepared detached Execute and its immediately buffered Sync
        /// with the caller's existing read ownership. Failed or incomplete
        /// Execute retains the ordinary frame-by-frame recovery path.
        pub fn handleDetachedExecuteSync(self: *Self, db: *DB, input: []const u8, output: []u8) error{BufferTooSmall}!Reply {
            const execute_reply = try self.handle(db, input, output);
            if (input.len == 0 or input[0] != 'E' or execute_reply.consumed == 0 or
                execute_reply.close or execute_reply.blocked or execute_reply.cancel != null or !self.detachedReady()) return execute_reply;
            const next = input[execute_reply.consumed..];
            if (next.len < 5 or next[0] != 'S' or read32(next[1..5]) != 4) return execute_reply;
            // Execute has updated state by this point. If the caller's output
            // cannot hold another handler invocation, keep its completed reply.
            const remaining = output[execute_reply.written..];
            if (remaining.len < try self.requiredCapacity()) return execute_reply;
            const sync = try self.dispatchFrame(db, 'S', next[5..5], remaining, 5);
            return .{
                .consumed = execute_reply.consumed + sync.consumed,
                .written = execute_reply.written + sync.written,
                .close = sync.close,
                .blocked = sync.blocked,
                .cancel = sync.cancel,
            };
        }

        /// A detached Describe of a portal followed, in the same input, by
        /// an unlimited Execute of that portal and Sync (psycopg's shape
        /// for its first executions): all three run under the caller's one
        /// read ownership on the plan it bound for the Describe, so Describe
        /// costs a copy of the row description, not another parse and bind.
        pub fn handleDetachedDescribeExecuteSync(self: *Self, db: *DB, input: []const u8, output: []u8) error{BufferTooSmall}!Reply {
            const described = try self.handle(db, input, output);
            if (input.len < 7 or input[0] != 'D' or input[5] != 'P' or described.consumed == 0 or
                described.close or described.blocked or described.cancel != null or !self.detachedReady()) return described;
            const size = read32(input[1..5]);
            if (size < 6 or @as(usize, size) + 1 != described.consumed) return described;
            const name = input[6..described.consumed - 1];
            const next = input[described.consumed..];
            if (next.len < 5 or next[0] != 'E') return described;
            const execute_size = read32(next[1..5]);
            if (@as(usize, execute_size) + 1 > next.len or execute_size != 4 + name.len + 1 + 4) return described;
            const body = next[5 .. @as(usize, execute_size) + 1];
            if (!equal(body[0..name.len], name) or body[name.len] != 0 or read32(body[name.len + 1 ..][0..4]) != 0) return described;
            const remaining = output[described.written..];
            if (remaining.len < try self.requiredCapacity()) return described;
            const rest = try self.handleDetachedExecuteSync(db, next, remaining);
            return .{
                .consumed = described.consumed + rest.consumed,
                .written = described.written + rest.written,
                .close = rest.close,
                .blocked = rest.blocked,
                .cancel = rest.cancel,
            };
        }

        fn dispatchFrame(self: *Self, db: *DB, tag: u8, body: []const u8, output: []u8, total: usize) error{BufferTooSmall}!Reply {
            self.waiting_for_command = false;
            self.bad_text_len = 0;
            self.bad_parameter = 0;
            self.messageQuery("", 0);
            // Every frame starts with no error description (messages lane).
            if (comptime @hasDecl(DB, "clearMessages")) db.clearMessages();
            var w: Writer = .{ .bytes = output };
            var close = false;
            if (self.authentication != null and self.authentication.?.state != .complete) {
                close = self.authenticate(db, tag, body, &w) catch blk: {
                    self.authentication.?.state = .failed;
                    w.at = 0;
                    try authenticationFailure(&w);
                    break :blk true;
                };
            } else {
                if (self.failed and tag != 'S' and tag != 'X') return .{ .consumed = total };
                close = self.dispatch(db, tag, body, &w) catch |err| blk: {
                    const any: anyerror = err;
                    // Parked statement: nothing consumed or written.
                    if (any == error.WouldBlock) return .{ .blocked = true };
                    if (any == error.TransactionTimeout) {
                        try self.terminateTransaction(db, &w);
                        return .{ .consumed = total, .written = w.at, .close = true };
                    }
                    w.at = self.kept_output;
                    self.kept_output = 0;
                    if (comptime @hasField(DB.Result, "finished_rows")) self.result.finished_rows = 0;
                    self.abortResultResponse(db);
                    try self.writeNotice(db, &w);
                    try self.writeError(db, &w, err);
                    if (tag == 'Q') try self.abortSimpleBatch(db);
                    if (@hasDecl(DB, "failTransaction")) db.failTransaction();
                    if (tag == 'Q' or tag == 'S' or tag == 'F') {
                        if (comptime @hasDecl(DB, "abortExtended")) db.abortExtended();
                        self.failed = false;
                        self.closeIdlePortals(db);
                        try self.ready(db, &w);
                    } else self.failed = true;
                    break :blk false;
                };
            }
            const parked = has_copy and self.copy.file_blocked;
            if (has_copy) self.copy.file_blocked = false;
            return .{ .consumed = if (self.result_response.kind != .none or (self.continuingSimpleQuery() and !self.simple_batch.owned)) 0 else total, .written = w.at, .close = close, .blocked = parked };
        }

        fn handleStartup(self: *Self, db: *DB, input: []const u8, output: []u8) error{BufferTooSmall}!Reply {
            var writer: Writer = .{ .bytes = output };
            const frame = classifyStartup(input);
            switch (frame) {
                .incomplete => return .{},
                .invalid_length => {
                    try failure(&writer, "08P01", "invalid packet length");
                    return .{ .consumed = 4, .written = writer.at, .close = true };
                },
                .protocol_violation, .unsupported_protocol => |size| {
                    const err = if (frame == .protocol_violation) error.ProtocolViolation else error.UnsupportedProtocol;
                    try failure(&writer, sqlstate(err), @errorName(err));
                    return .{ .consumed = size, .written = writer.at, .close = true };
                },
                .ssl_request, .gss_request => {
                    try writer.byte('N');
                    return .{ .consumed = 8, .written = writer.at };
                },
                .cancel => |key| return .{ .consumed = 16, .close = true, .cancel = key },
                .startup => |parameters| {
                    const minor: u16 = @truncate(read32(input[4..8]));
                    const close = self.handshake(db, parameters, minor, &writer) catch |err| blk: {
                        if (has_admission and self.routing()) self.admission.rejected = true;
                        writer.at = 0;
                        try startupFailure(db, &writer, err);
                        break :blk true;
                    };
                    return .{ .consumed = 8 + parameters.len, .written = writer.at, .close = close };
                },
            }
        }
        /// RAMSQL-supplied BackendKeyData (pid, secret) sent after authentication.
        pub fn configureBackendKey(self: *Self, pid: u32, secret: u32) void {
            self.backend_pid = pid;
            self.backend_secret = secret;
        }

        /// Every startup-packet key goes to the store (U-01), which applies
        /// it as PostgreSQL does or refuses it (FATAL).
        fn applyStartupParameters(db: *DB, payload: []const u8) !void {
            if (comptime !@hasDecl(DB, "startupParameter")) return;
            var params: StartupParameters = .{ .reader = .{ .bytes = payload } };
            while (try params.next()) |param| try db.startupParameter(param.key, param.value);
        }

        /// The StartupMessage user (empty before it arrived).
        pub fn loginUser(self: *const Self) []const u8 {
            return self.login_user[0..self.login_user_len];
        }

        /// The StartupMessage database; the user name when none was given,
        /// as PostgreSQL defaults it (empty before the StartupMessage).
        pub fn loginDatabase(self: *const Self) []const u8 {
            return if (self.login_database_len != 0) self.login_database[0..self.login_database_len] else self.loginUser();
        }

        fn noteLogin(self: *Self, user: []const u8, database: []const u8) void {
            const kept_user = @min(user.len, self.login_user.len);
            @memcpy(self.login_user[0..kept_user], user[0..kept_user]);
            self.login_user_len = @intCast(kept_user);
            const kept_database = @min(database.len, self.login_database.len);
            @memcpy(self.login_database[0..kept_database], database[0..kept_database]);
            self.login_database_len = @intCast(kept_database);
        }

        fn handshake(self: *Self, db: *DB, payload: []const u8, minor: u16, w: *Writer) !bool {
            if (has_admission and self.routing()) {
                const startup_request = try inspectRoutedStartup(payload, if (self.authentication == null) .trusted else .scram);
                self.noteLogin(startup_request.user, startup_request.database);
                if (payload.len > routed_startup_capacity) return error.ProtocolViolation;
                try negotiateProtocol(minor, payload, w);
                if (self.authentication != null) {
                    @memcpy(self.startupScratch()[0..payload.len], payload);
                    self.admission.len = payload.len;
                    try self.offerScram(db, startup_request.user, startup_request, w);
                    return false;
                }
                if (!try self.admitStartup(db, startup_request, w, null)) return true;
                try self.authenticationComplete(db, w);
                return false;
            }

            var r: Reader = .{ .bytes = payload };
            var user: ?[]const u8 = null;
            var database: []const u8 = "";
            while (true) {
                const key = try r.string();
                if (key.len == 0) break;
                const value = try r.string();
                if (equal(key, "user")) {
                    if (user != null) return error.ProtocolViolation;
                    user = value;
                }
                if (equal(key, "database")) database = value;
                if (equal(key, "client_encoding") and !clientEncodingAccepted(value)) return error.UnsupportedEncoding;
            }
            try r.done();
            if (user == null or user.?.len == 0) return error.UserRequired;
            self.noteLogin(user.?, database);
            try negotiateProtocol(minor, payload, w);
            if (self.authentication != null) {
                // Settings apply once the client has authenticated (RB-30):
                // keep the packet until SCRAM completes. Before startup the
                // COPY statement buffer is unused and holds max_packet bytes.
                if (@hasDecl(DB, "startupParameter")) {
                    @memcpy(self.copy.sql[0..payload.len], payload);
                    self.deferred_startup = payload.len;
                }
                try self.offerScram(db, user.?, null, w);
            } else {
                // Trusted: AuthenticationOk, then the settings (a refused
                // one is FATAL after it, as InitPostgres reports it).
                applyStartupParameters(db, payload) catch |err| {
                    const ok = try w.begin('R');
                    try w.u32be(0);
                    w.end(ok);
                    try startupFailure(db, w, err);
                    return true;
                };
                try self.authenticationComplete(db, w);
            }
            return false;
        }

        fn offerScram(self: *Self, db: *DB, user: []const u8, route: ?StartupAdmission, w: *Writer) !void {
            const auth = &self.authentication.?;
            if (route != null and self.role_authentication) {
                // A routed role login: the role and its password come from
                // the database the client asked for (the adapter's lookup).
                const hook: AdmissionHook = if (comptime external_admission) (self.admission.external orelse return error.AuthenticationFailed) else return error.AuthenticationFailed;
                const lookup_fn = hook.lookup orelse return error.AuthenticationFailed;
                var lookup: scram.Lookup = .{};
                defer std.crypto.secureZero(u8, std.mem.asBytes(&lookup));
                const configured = auth.verifier;
                const fallback = if (self.role_credentials) |credentials| scram.Source.fromCredentials(credentials) else scram.Source.fromVerifier(&configured);
                lookup_fn(hook.context, db, route.?, fallback, &lookup);
                self.role_credentials = null;
                try auth.selectLookup(&lookup);
            } else if (self.role_catalog) {
                var lookup: scram.Lookup = .{};
                defer std.crypto.secureZero(u8, std.mem.asBytes(&lookup));
                if (self.role_credentials) |credentials| {
                    scram.lookupCatalog(db, scram.Source.fromCredentials(credentials), user, &lookup);
                } else {
                    const configured = auth.verifier;
                    scram.lookupCatalog(db, scram.Source.fromVerifier(&configured), user, &lookup);
                }
                self.role_credentials = null;
                try auth.selectLookup(&lookup);
            } else if (self.role_credentials) |credentials| {
                try auth.selectCredentials(credentials, user);
                self.role_credentials = null;
            } else auth.setUsername(user);
            const p = try w.begin('R');
            try w.u32be(10);
            if (auth.offersEndpoint()) try w.string(scram.mechanism_plus);
            if (auth.offersUnbound()) try w.string(scram.mechanism);
            try w.byte(0);
            w.end(p);
            self.startup = true;
        }

        fn admitStartup(self: *Self, db: *DB, startup_request: StartupAdmission, w: *Writer, scram_final: ?[]const u8) !bool {
            self.invokeAdmission(db, startup_request) catch |err| {
                self.admission.rejected = true;
                if (self.authentication) |*auth| auth.state = .failed;
                // A role refused by InitPostgres after its password was
                // verified: SASLFinal, AuthenticationOk, then the FATAL
                // (NOLOGIN 28000, CONNECTION LIMIT 53300, no CONNECT 42501).
                if (startup_request.bind_role and scram_final != null and (err == error.RoleCannotLogin or
                    err == error.TooManyConnectionsForRole or err == error.InsufficientPrivilege or databaseRefusal(err)))
                {
                    const p = try w.begin('R');
                    try w.u32be(12);
                    try w.append(scram_final.?);
                    w.end(p);
                    const ok = try w.begin('R');
                    try w.u32be(0);
                    w.end(ok);
                    if (err == error.InsufficientPrivilege) {
                        try connectDenied(w, startup_request.database);
                    } else try roleRefused(w, err, if (databaseRefusal(err)) startup_request.database else startup_request.user);
                    return false;
                }
                // A refused startup setting is reported after authentication,
                // as PostgreSQL applies startup options in InitPostgres:
                // SASLFinal (SCRAM), AuthenticationOk, then the FATAL.
                if (startupSettingError(err)) {
                    if (scram_final) |final| {
                        const p = try w.begin('R');
                        try w.u32be(12);
                        try w.append(final);
                        w.end(p);
                    }
                    const ok = try w.begin('R');
                    try w.u32be(0);
                    w.end(ok);
                }
                try startupFailure(db, w, err);
                return false;
            };
            return true;
        }

        fn startupSettingError(err: anyerror) bool {
            return err == error.InvalidSettingValue or err == error.UndefinedSetting or err == error.InvalidParameterValue or
                err == error.Syntax;
        }

        /// FATAL for a refused startup: the store's description of the
        /// error (an unknown setting's name, a bad value) when it has one.
        fn startupFailure(db: *DB, w: *Writer, err: anyerror) !void {
            if (comptime @hasDecl(DB, "errorReport") and @hasDecl(DB, "ErrorReport") and DB.ErrorReport != void) {
                if (db.errorReport(err)) |report| {
                    const message = report.text(.message);
                    if (message.len != 0) return fatal(w, report.sqlstate() orelse sqlstate(err), message);
                }
            }
            return fatal(w, sqlstate(err), startupMessage(err));
        }

        fn invokeAdmission(self: *Self, db: *DB, request: StartupAdmission) !void {
            if (comptime external_admission) if (self.admission.external) |hook| return hook.admit(hook.context, db, request);
            if (comptime detects_admission) return db.admitPostgresStartup(request);
            return error.AdmissionDenied;
        }

        fn clusterCommand(self: *Self, db: *DB, source: []const u8) !?[]const u8 {
            if (comptime external_admission) {
                if (self.admission.external) |hook| if (hook.utility) |utility| return utility(hook.context, db, source);
            }
            return null;
        }

        fn authenticate(self: *Self, db: *DB, tag: u8, payload: []const u8, w: *Writer) !bool {
            if (tag != 'p' or payload.len > scram.max_message + 64) return error.AuthenticationFailed;
            const auth = &self.authentication.?;
            var message: [512]u8 = undefined;
            if (auth.state == .initial) {
                var r: Reader = .{ .bytes = payload };
                const name = try r.string();
                const mode: scram.Mode = if (equal(name, scram.mechanism_plus) and auth.offersEndpoint())
                    .endpoint
                else if (equal(name, scram.mechanism) and auth.offersUnbound())
                    .unbound
                else
                    return error.AuthenticationFailed;
                const length = try r.u32be();
                if (length > scram.max_message) return error.AuthenticationFailed;
                const first = try r.take(length);
                try r.done();
                const challenge = try auth.startNegotiated(mode, first, &message);
                const p = try w.begin('R');
                try w.u32be(11);
                try w.append(challenge);
                w.end(p);
            } else if (auth.state == .challenge) {
                const final = try auth.finish(payload, &message);
                if (has_admission and self.routing()) {
                    var startup_request = try inspectRoutedStartup(self.startupScratch()[0..self.admission.len], .scram);
                    startup_request.bind_role = self.role_authentication;
                    self.admission.len = 0;
                    if (!try self.admitStartup(db, startup_request, w, final)) return true;
                } else if (self.role_authentication) {
                    if (comptime @hasDecl(DB, "bindAuthenticatedRole")) {
                        db.bindAuthenticatedRole(auth.verifier.identity()) catch |err| {
                            if (err != error.InsufficientPrivilege and err != error.RoleCannotLogin and
                                err != error.TooManyConnectionsForRole and !databaseRefusal(err)) return err;
                            // Authenticated, but refused by InitPostgres:
                            // AuthenticationOk, then the FATAL (NOLOGIN 28000,
                            // CONNECTION LIMIT 53300, no CONNECT 42501).
                            const p = try w.begin('R');
                            try w.u32be(12);
                            try w.append(final);
                            w.end(p);
                            const ok = try w.begin('R');
                            try w.u32be(0);
                            w.end(ok);
                            const name = if (comptime @hasDecl(DB, "databaseName")) db.databaseName() else "postgres";
                            if (err == error.InsufficientPrivilege) {
                                try connectDenied(w, name);
                            } else if (databaseRefusal(err)) try roleRefused(w, err, name) else try roleRefused(w, err, auth.verifier.identity());
                            auth.state = .failed;
                            return true;
                        };
                    } else return error.AuthenticationFailed;
                }
                const p = try w.begin('R');
                try w.u32be(12);
                try w.append(final);
                w.end(p);
                const deferred = self.deferred_startup;
                self.deferred_startup = 0;
                if (deferred != 0) applyStartupParameters(db, self.copy.sql[0..deferred]) catch |err| {
                    // Authenticated: AuthenticationOk, then the FATAL
                    // (PostgreSQL applies startup options in InitPostgres).
                    const ok = try w.begin('R');
                    try w.u32be(0);
                    w.end(ok);
                    try startupFailure(db, w, err);
                    auth.state = .failed;
                    return true;
                };
                try self.authenticationComplete(db, w);
            } else return error.AuthenticationFailed;
            return false;
        }
        fn authenticationComplete(self: *Self, db: *DB, w: *Writer) !void {
            if (comptime @hasDecl(DB, "finalizePostgresLogin")) db.finalizePostgresLogin();
            const auth = try w.begin('R');
            try w.u32be(0);
            w.end(auth);
            if (@hasDecl(DB, "takeParameterChanges")) {
                // Every reported setting at startup (design §4.7).
                try reportParameters(db, w, db.takeParameterChanges());
                self.noteClientEncoding(db);
            } else {
                try parameter(w, "server_version", server_version);
                try parameter(w, "server_encoding", "UTF8");
                try parameter(w, "client_encoding", "UTF8");
                try parameter(w, "DateStyle", "ISO, MDY");
                try parameter(w, "TimeZone", "UTC");
                try parameter(w, "integer_datetimes", "on");
                try parameter(w, "standard_conforming_strings", "on");
            }
            const key = try w.begin('K');
            try w.u32be(self.backend_pid);
            try w.u32be(self.backend_secret);
            w.end(key);
            const ready_at = try w.begin('Z');
            try w.byte('I');
            w.end(ready_at);
            self.startup = true;
            // The session now waits for its first command, as after any
            // ReadyForQuery: its first request may take a detached path.
            self.waiting_for_command = true;
        }
        fn reportParameters(db: *DB, w: *Writer, mask: u16) !void {
            if (!@hasDecl(DB, "takeParameterChanges")) return;
            const names = DB.reportedParameters();
            for (names, 0..) |name, index| {
                if (mask & (@as(u16, 1) << @intCast(index)) == 0) continue;
                var buffer: [if (@hasDecl(DB, "parameter_value_bytes")) DB.parameter_value_bytes else 64]u8 = undefined;
                try parameter(w, name, db.parameterValue(index, &buffer));
            }
        }
        fn ready(self: *Self, db: *DB, w: *Writer) !void {
            // Committed notifications for this session (between transactions,
            // as PostgreSQL's ProcessCompletedNotifies), then changed reported
            // settings, before ReadyForQuery.
            try self.writeNotifications(db, w);
            // A read on a detached context runs no SET or role change, so no
            // reported setting can have changed: skip formatting and
            // comparing all of them (round 3, cheap statements).
            const detached = comptime @hasField(DB, "read_context");
            if (@hasDecl(DB, "takeParameterChanges")) {
                if (!detached or db.read_context == null) {
                    try reportParameters(db, w, db.takeParameterChanges());
                    self.noteClientEncoding(db);
                }
            }
            const p = try w.begin('Z');
            try w.byte(if (@hasDecl(DB, "transactionStatus")) db.transactionStatus() else 'I');
            w.end(p);
            self.waiting_for_command = true;
        }
        /// ReadyForQuery after a fused detached key read. The exchange
        /// started idle, right after a ReadyForQuery that reported every
        /// changed setting, and a detached read runs no SET or role change:
        /// the reported parameters cannot have changed, so they are not
        /// formatted and compared again.
        fn readyAfterDetachedRead(self: *Self, db: *DB, w: *Writer) !void {
            try self.writeNotifications(db, w);
            const p = try w.begin('Z');
            try w.byte(if (@hasDecl(DB, "transactionStatus")) db.transactionStatus() else 'I');
            w.end(p);
            self.waiting_for_command = true;
        }
        /// NotificationResponse ('A'): sender pid, channel, payload.
        fn writeNotifications(self: *Self, db: *DB, w: *Writer) !void {
            if (!@hasDecl(DB, "takeNotification")) return;
            var note: DB.Notification = undefined;
            while (db.takeNotification(&note)) {
                const p = try w.begin('A');
                try w.u32be(note.pid);
                try w.string(note.channel.slice());
                try w.string(note.payloadSlice());
                w.end(p);
                if (self.converting()) _ = try self.clientFrame(w, p, .notification);
            }
        }

        /// The queued notices raised before the statement's rows (all when
        /// the session does not tell them apart).
        fn writeNoticeBeforeRows(self: *const Self, db: *DB, w: *Writer) !void {
            if (comptime @hasDecl(DB, "takeNoticeBeforeRows")) {
                while (db.takeNoticeBeforeRows()) |notice| try self.writeOneNotice(w, notice);
            } else try self.writeNotice(db, w);
        }

        /// Every queued notice, in the order raised, with its fields.
        fn writeNotice(self: *const Self, db: *DB, w: *Writer) !void {
            if (comptime @hasDecl(DB, "takeNotice")) {
                while (db.takeNotice()) |notice| try self.writeOneNotice(w, notice);
            }
        }

        fn writeOneNotice(self: *const Self, w: *Writer, notice: anytype) !void {
            const p = try w.begin('N');
            try w.byte('S');
            try w.string(notice.level.label());
            try w.byte('V');
            try w.string(notice.level.label());
            try w.byte('C');
            try w.string(notice.state);
            try w.byte('M');
            try w.string(notice.message);
            if (@hasField(@TypeOf(notice), "detail")) {
                try optionalField(w, 'D', notice.detail);
                try optionalField(w, 'H', notice.hint);
            }
            // A statement position (scan.l's warnings), in the Query's
            // characters as an error's.
            if (@hasField(@TypeOf(notice), "position")) if (notice.position != 0 and self.message_query.len != 0) {
                const byte = self.message_offset + notice.position - 1;
                if (byte <= self.message_query.len) {
                    try w.byte('P');
                    try w.number(@intCast(sql.messages.characterPosition(self.message_query, byte)));
                    try w.byte(0);
                }
            };
            if (@hasField(@TypeOf(notice), "internal_position")) if (notice.internal_position != 0) {
                try w.byte('p');
                try w.number(@intCast(notice.internal_position));
                try w.byte(0);
                try optionalField(w, 'q', notice.internal_query);
            };
            if (@hasField(@TypeOf(notice), "detail")) try optionalField(w, 'W', notice.context);

            try w.byte(0);
            w.end(p);
            if (self.converting()) _ = try self.clientFrame(w, p, .message);
        }

        fn messageQuery(self: *Self, query: []const u8, offset: usize) void {
            self.message_query = query;
            self.message_offset = offset;
            self.message_limit = std.math.maxInt(usize);
        }

        /// ErrorResponse for `err`: the engine's description when it
        /// recorded one (messages lane), else the error's fixed text.
        fn writeError(self: *Self, db: *DB, w: *Writer, err: anyerror) !void {
            const p = w.at + 1;
            try self.writeErrorText(db, w, err);
            if (self.converting()) _ = try self.clientFrame(w, p, .message);
        }

        fn writeErrorText(self: *Self, db: *DB, w: *Writer, err: anyerror) !void {
            if (comptime @hasDecl(DB, "errorReport") and @hasDecl(DB, "ErrorReport") and DB.ErrorReport != void) {
                if (db.errorReport(err)) |report| return self.reportFailure(w, err, report);
            }
            if (err == error.ProtocolViolation and self.violation_len != 0) {
                const length = self.violation_len;
                self.violation_len = 0;
                return failure(w, "08P01", self.violation_text[0..length]);
            }
            // pq_getmsgint / pq_getmsgbyte short of bytes (protocol violation).
            if (err == error.NoDataLeftInMessage) return failure(w, "08P01", "no data left in message");
            if (err == error.InsufficientDataLeftInMessage) return failure(w, "08P01", "insufficient data left in message");
            // A Bind value its type's receive function refused (exec_bind_message).
            if (self.bad_parameter != 0 and (err == error.InvalidBinaryRepresentation or err == error.DatetimeFieldOverflow)) {
                var text: [96]u8 = undefined;
                const message = if (err == error.DatetimeFieldOverflow) "timestamp out of range" else
                    std.fmt.bufPrint(&text, "incorrect binary data format in bind parameter {d}", .{self.bad_parameter}) catch unreachable;
                return failure(w, sqlstate(err), message);
            }
            // Invalid client text (RB-16): the bytes, as report_invalid_encoding.
            if (err == error.CharacterNotInRepertoire and self.bad_text_len != 0) {
                var text: [96]u8 = undefined;
                var at = (std.fmt.bufPrint(&text, "invalid byte sequence for encoding \"UTF8\":", .{}) catch unreachable).len;
                for (self.bad_text[0..self.bad_text_len]) |byte| at += (std.fmt.bufPrint(text[at..], " 0x{x:0>2}", .{byte}) catch unreachable).len;
                return failure(w, "22021", text[0..at]);
            }
            // Extended-protocol capacities (U-03): what ran out, and how much.
            if (err == error.StatementCapacity or err == error.PortalCapacity or err == error.ParameterCapacity or err == error.StatementMemoryCapacity) {
                var text: [160]u8 = undefined;
                const storage = self.storage orelse return failure(w, "54000", "no extended-protocol storage configured");
                const message = switch (err) {
                    error.StatementCapacity => std.fmt.bufPrint(&text, "too many prepared statements (at most {d}); deallocate one first", .{storage.statements.len - 1}),
                    error.PortalCapacity => std.fmt.bufPrint(&text, "too many open portals (at most {d}); close one first", .{storage.portals.len - 1}),
                    error.ParameterCapacity => std.fmt.bufPrint(&text, "too many parameters (at most {d})", .{@min(storage.parameters, 65535)}),
                    else => std.fmt.bufPrint(&text, "prepared statement memory exhausted ({d} bytes)", .{storage.heap.len}),
                } catch "extended-protocol capacity exceeded";
                return failure(w, "54000", message);
            }
            // A protocol-level statement or portal name the client gave.
            if (err == error.StatementNotFound or err == error.PortalNotFound) {
                var text: [160]u8 = undefined;
                const name = self.missing.slice();
                const message = if (err == error.PortalNotFound)
                    std.fmt.bufPrint(&text, "portal \"{s}\" does not exist", .{name}) catch "portal does not exist"
                else if (name.len == 0) "unnamed prepared statement does not exist" else
                    std.fmt.bufPrint(&text, "prepared statement \"{s}\" does not exist", .{name}) catch "prepared statement does not exist";
                return failure(w, sqlstate(err), message);
            }
            // A RAISE with its own SQLSTATE (B11 wave 6, routines lane).
            var raised_state: [5]u8 = undefined;
            try failure(w, errorState(db, err, &raised_state), diagnosticMessage(err));
        }

        /// PostgreSQL's field order: S V C M D H P p q W s t c d n (the
        /// server's F L R are not sent).
        fn reportFailure(self: *Self, w: *Writer, err: anyerror, report: anytype) !void {
            var message = report.text(.message);
            if (message.len == 0) message = diagnosticMessage(err);
            var position: usize = 0;
            if (report.position != 0 and self.message_query.len != 0) {
                const byte = self.message_offset + report.position - 1;
                if (byte <= self.message_query.len and report.position - 1 < self.message_limit) {
                    position = sql.messages.characterPosition(self.message_query, byte);
                    // The engine ran the statement without its `;`: the
                    // grammar's end of input is the terminator's token.
                    if (byte < self.message_query.len and self.message_query[byte] == ';' and equal(message, "syntax error at end of input"))
                        message = "syntax error at or near \";\"";
                }
            }
            const p = try w.begin('E');
            try w.byte('S');
            try w.string("ERROR");
            try w.byte('V');
            try w.string("ERROR");
            try w.byte('C');
            try w.string(report.sqlstate() orelse sqlstate(err));
            try w.byte('M');
            try w.string(message);
            try optionalField(w, 'D', report.text(.detail));
            try optionalField(w, 'H', report.text(.hint));
            if (position != 0) {
                try w.byte('P');
                try w.number(@intCast(position));
                try w.byte(0);
            }
            if (report.internal_position != 0) {
                try w.byte('p');
                try w.number(@intCast(report.internal_position));
                try w.byte(0);
                try optionalField(w, 'q', report.text(.internal_query));
            }
            try optionalField(w, 'W', report.text(.context));
            try optionalField(w, 's', report.text(.schema));
            try optionalField(w, 't', report.text(.table));
            try optionalField(w, 'c', report.text(.column));
            try optionalField(w, 'd', report.text(.datatype));
            try optionalField(w, 'n', report.text(.constraint));
            try w.byte(0);
            w.end(p);
        }

        /// Notifications committed while the client is idle (PostgreSQL
        /// sends them asynchronously): call when the connection has no
        /// pending input. Returns the bytes written.
        pub fn notifications(self: *Self, db: *DB, output: []u8) error{BufferTooSmall}!usize {
            if (!self.startup or self.copy.mode != .none) return 0;
            if (@hasDecl(DB, "transactionStatus")) if (db.transactionStatus() != 'I') return 0;
            var w: Writer = .{ .bytes = output };
            self.writeNotifications(db, &w) catch return error.BufferTooSmall;
            return w.at;
        }

        /// RB-16: client text is UTF-8 without NUL (pg_verify_mbstr):
        /// 22021 naming the offending bytes, as PostgreSQL does.
        fn validText(self: *Self, bytes: []const u8) !void {
            const at = invalidText(bytes) orelse return;
            const lead = bytes[at];
            const expected: usize = if (lead & 0x80 == 0) 1 else if (lead & 0xe0 == 0xc0) 2 else if (lead & 0xf0 == 0xe0) 3 else if (lead & 0xf8 == 0xf0) 4 else 1;
            const length = @min(expected, bytes.len - at);
            @memcpy(self.bad_text[0..length], bytes[at..][0..length]);
            self.bad_text_len = @intCast(length);
            return error.CharacterNotInRepertoire;
        }

        /// A simple Query drops the unnamed statement and portal; a
        /// suspended portal keeps its rows in the heap (RB-18).
        fn beginSimpleFrame(self: *Self, db: *DB, source: []const u8) !void {
            const portals = self.portalSlots();
            // Query destroys the unnamed portal. Do so before trying to spill
            // rows: an unfinished database scan is intentionally not spilled.
            if (portals.len != 0 and portals[0].streaming) self.dropPortal(&portals[0]);
            if (comptime has_result_streams and @hasDecl(DB, "resultStreamEndsTransaction")) {
                if (db.resultStreamEndsTransaction(source)) if (self.active_portal) |index|
                    self.dropPortal(&portals[index]);
            }
            try self.releaseResult(db);
            const statements = self.statementSlots();
            if (statements.len != 0) self.dropStatement(&statements[0]);
            if (portals.len != 0) self.dropPortal(&portals[0]);
            self.deferred_portal_len = 0;
        }

        fn abortSimpleBatch(self: *Self, db: *DB) error{BufferTooSmall}!void {
            if (comptime has_simple_batch) {
                if (!self.continuingSimpleQuery()) return;
                self.simple_batch = .{};
                db.finishSimpleQueryBatch(false) catch return error.BufferTooSmall;
            }
        }

        fn beginSimpleBatch(self: *Self, db: *DB, source: []const u8) !void {
            const count = try db.preflightSimpleQueryBatch(source);
            try db.beginSimpleQueryBatch();
            self.simple_batch = .{ .remaining = count, .source_length = source.len };
        }

        fn largeFunctionCall(db: *DB, call: FunctionCall, w: *Writer) !void {
            const function = LargeObject.Function.fromOid(call.oid) orelse return error.UnsupportedStatement;
            const types = function.argumentTypes();
            if (call.count != types.len) return error.ProtocolViolation;
            var args = call.arguments();
            var decoded: [3]LargeObject.Argument = undefined;
            var null_value = false;
            for (types, 0..) |oid, index| {
                const arg = args.next().?;
                const data = arg.value orelse {
                    decoded[index] = .null_value;
                    null_value = true;
                    continue;
                };
                if (oid == 17) {
                    decoded[index] = if (arg.format == .binary) .{ .bytes = .{ .raw = data } }
                        else if (std.mem.startsWith(u8, data, &.{ '\\', 'x' })) .{ .bytes = .{ .hex = data[2..] } }
                        else return error.InvalidTextRepresentation;
                    continue;
                }
                const number: i64 = if (arg.format == .text) try LargeObject.argumentNumber(oid, data) else switch (oid) {
                    26 => if (data.len == 4) std.mem.readInt(u32, data[0..4], .big) else return error.ProtocolViolation,
                    23 => if (data.len == 4) std.mem.readInt(i32, data[0..4], .big) else return error.ProtocolViolation,
                    20 => if (data.len == 8) std.mem.readInt(i64, data[0..8], .big) else return error.ProtocolViolation,
                    else => return error.ProtocolViolation,
                };
                decoded[index] = .{ .number = number };
            }
            const request = if (null_value) null else function.request(decoded[0..types.len]);
            try largeResult(db, request, call.result_format == .binary, false, true, w);
        }

        fn largeDescription(w: *Writer, function: LargeObject.Function, binary: bool) !void {
            const frame = try w.begin('T');
            try w.u16be(1);
            try w.string(function.name());
            try w.u32be(0);
            try w.u16be(0);
            const oid = function.resultType();
            try w.u32be(oid);
            const length: u16 = switch (oid) { 20 => 8, 17 => 0xffff, else => 4 };
            try w.u16be(length);
            try w.u32be(0xffff_ffff);
            try w.u16be(@intFromBool(binary));
            w.end(frame);
        }

        fn largeResult(db: *DB, request: ?LargeObject.Request, binary: bool, extended: bool, fastpath: bool, w: *Writer) !void {
            if (comptime !@hasDecl(DB, "largeObject")) return error.UnsupportedStatement;
            if (comptime @hasDecl(DB, "transactionStatus")) {
                if (db.transactionStatus() == 'E') return error.TransactionFailed;
            }
            if (comptime @hasDecl(DB, "beginExtendedGroup")) {
                if (request == null and extended) try db.beginExtendedGroup();
            }
            const frame = try w.begin(if (fastpath) 'V' else 'D');
            if (!fastpath) try w.u16be(1);
            const length_at = w.at;
            try w.u32be(0xffff_ffff);
            if (request) |operation| {
                // Leave room for CommandComplete and ReadyForQuery. Raw
                // bytes are written into the response region itself.
                const remaining = w.bytes.len - w.at;
                if (remaining < 64) return error.BufferTooSmall;
                const available = remaining - 32;
                // bytea_output = escape: raw bytes in the last quarter,
                // expanded forward (at most four characters a byte).
                const escape = blk: {
                    if (comptime !@hasDecl(DB, "byteaEscape")) break :blk false;
                    break :blk !binary and db.byteaEscape();
                };
                const quarter = available / 4;
                const buffer = if (binary) w.bytes[w.at..][0..available] else if (escape) w.bytes[w.at + 3 * quarter ..][0..quarter] else w.bytes[w.at + 2 ..][0..(available - 2) / 2];
                const response = try db.largeObject(operation, buffer, extended);
                const start = w.at;
                switch (response) {
                    .bytes => |count| if (binary) {
                        w.at += count;
                    } else if (escape) {
                        // byteaout's escape format.
                        var out = start;
                        for (buffer[0..count]) |value| {
                            if (value == '\\') {
                                w.bytes[out..][0..2].* = .{ '\\', '\\' };
                                out += 2;
                            } else if (value < 0x20 or value > 0x7e) {
                                w.bytes[out..][0..4].* = .{ '\\', '0' + (value >> 6), '0' + ((value >> 3) & 7), '0' + (value & 7) };
                                out += 4;
                            } else {
                                w.bytes[out] = value;
                                out += 1;
                            }
                        }
                        w.at = out;
                    } else {
                        const hex = "0123456789abcdef";
                        var cursor = count;
                        while (cursor != 0) {
                            cursor -= 1;
                            const value = buffer[cursor];
                            w.bytes[start + 2 + cursor * 2] = hex[value >> 4];
                            w.bytes[start + 3 + cursor * 2] = hex[value & 15];
                        }
                        w.bytes[start..][0..2].* = .{ '\\', 'x' };
                        w.at += 2 + count * 2;
                    },
                    .oid => |value| if (binary) try w.u32be(value) else try w.number(value),
                    .int4 => |value| if (binary) try w.u32be(@bitCast(value)) else try w.number(value),
                    .int8 => |value| if (binary) {
                        var encoded: [8]u8 = undefined;
                        std.mem.writeInt(i64, &encoded, value, .big);
                        try w.append(&encoded);
                    } else try w.number(value),
                    .empty => {},
                }
                write32(w.bytes[length_at..][0..4], @intCast(w.at - start));
            }
            w.end(frame);
        }

        fn largeCompletion(w: *Writer) !void {
            const frame = try w.begin('C');
            try w.string("SELECT 1");
            w.end(frame);
        }

        fn simpleLargeObject(db: *DB, source: []const u8, w: *Writer) !bool {
            if (comptime !@hasDecl(DB, "largeObject")) return false;
            // Text the scanner rejects is not a call: the SQL parser
            // reports it (with its message and position).
            const parsed = LargeObject.parseSql(source) catch |err| {
                if (err == error.Syntax) return false;
                return err;
            };
            const call = parsed orelse return false;
            try largeDescription(w, call.function, false);
            try largeResult(db, call.request, false, false, false, w);
            return true;
        }

        fn simpleResult(self: *Self, db: *DB, w: *Writer) !void {
            // PostgreSQL describes a query's rows before running it: the
            // notices it raised follow the RowDescription.
            if (!self.describesRows()) return self.writeNotice(db, w);
            // Parse-time notices (identifier truncation) come first.
            if (comptime @hasDecl(DB, "takeParseNotice")) {
                while (db.takeParseNotice()) |notice| try self.writeOneNotice(w, notice);
            }
            try self.description(w, null);
            try self.writeNotice(db, w);
            try self.rows(db, w, @as([]const u16, &.{}), 0, self.result.row_count);
        }

        /// `source` failed: the rows it finished first stay in the response,
        /// before the error, as PostgreSQL has sent them by then. Only what
        /// its executor sends row by row: a FETCH, an EXECUTE or a COPY of
        /// these rows sends none (a portal's tuplestore, or CopyData). An
        /// Execute whose row limit they reach would have been suspended, not
        /// failed: it keeps the error alone, as does a response they would
        /// fill past half (the error follows them), and a client_encoding
        /// that converts (its own errors would replace the statement's).
        noinline fn finishedRows(self: *Self, db: *DB, w: *Writer, formats: []const u16, source: []const u8, describe: bool, limit: usize) void {
            if (comptime !@hasField(DB.Result, "finished_rows")) return;
            const count = self.result.finished_rows;
            self.result.finished_rows = 0;
            if (count == 0 or (limit != 0 and limit <= count) or self.converting()) return;
            if (formats.len > 1 and formats.len != self.result.column_count) return;
            const selects = for ([_][]const u8{ "select", "with", "table", "values" }) |first| {
                if (word(source, first)) break true;
            } else false;
            if (!selects) return;
            if (describe) self.description(w, null) catch return;
            self.rows(db, w, formats, 0, count) catch return;
            if (w.at <= w.bytes.len / 2) self.kept_output = w.at;
        }

        /// The command tag of a streamed result: a FETCH whose rows
        /// streamed reports FETCH n, any other stream SELECT n.
        fn streamedCommand(source: []const u8) []const u8 {
            return if (word(trim(source), "fetch")) "fetch" else "select";
        }

        fn resultStreamActive(db: *const DB) bool {
            if (comptime has_result_streams) return db.resultStreamActive();
            return false;
        }

        fn abortResultResponse(self: *Self, db: *DB) void {
            if (comptime has_result_streams) {
                if (db.resultStreamActive()) db.abortResultStream();
            }
            if (self.active_portal) |index| if (self.portalSlots()[index].streaming) {
                self.dropPortal(&self.portalSlots()[index]);
            };
            self.result_response = .{};
        }

        /// `source`: the exact statement text the stream was started with.
        fn resultBatch(self: *Self, db: *DB, w: *Writer, formats: []const u16, source: []const u8) !bool {
            if (comptime !has_result_streams) return error.UnsupportedStatement;
            const response = &self.result_response;
            // Rows of the stream's width: a wide result gets fewer per batch.
            const capacity = self.result.rowCapacity();
            const maximum = if (response.limit == 0) capacity else
                @min(capacity, response.limit - response.emitted);
            const batch = if (comptime @hasDecl(DB, "nextResultBatchFor"))
                db.nextResultBatchFor(source, &self.result, maximum)
            else
                db.nextResultBatch(&self.result, maximum);
            const finished = batch catch |err| {
                self.finishedRows(db, w, formats, source, false, 0);
                return err;
            };
            try self.rows(db, w, formats, 0, self.result.row_count);
            response.emitted += self.result.row_count;
            if (response.kind == .extended) self.portalSlots()[response.portal].result_rows += self.result.row_count;
            if (finished) try db.finishResultStream(&self.result);
            return finished;
        }

        fn extendedResultBatch(self: *Self, db: *DB, p: *Portal, w: *Writer) !void {
            const finished = try self.resultBatch(db, w, p.formats[0..p.format_count], self.portalSource(p));
            if (finished) {
                p.result_rows = self.result_response.emitted;
                try commandFor(w, self.portalSource(p), p.command, p.result_rows, p.affected, p.rolled_back);
                p.complete = true;
                p.streaming = false;
                self.active_portal = null;
                self.result_response = .{};
            } else if (self.result_response.limit != 0 and self.result_response.emitted == self.result_response.limit) {
                if (comptime has_result_streams) db.pauseResultStream();
                try w.empty('s');
                self.result_response = .{};
            }
        }

        /// The session's standard_conforming_strings (on for a backend
        /// without the setting).
        fn standardStrings(db: anytype) bool {
            const Backend = @typeInfo(@TypeOf(db)).pointer.child;
            if (comptime @hasDecl(Backend, "standardConformingStrings")) return db.standardConformingStrings();
            return true;
        }

        /// Produce one complete command's responses using the same result and

        /// output capacities as a single query. Advance only after execution;
        /// parked statements are redelivered without rerunning prior commands.
        fn simpleBatchStep(self: *Self, db: *DB, source: []const u8, w: *Writer) !void {
            if (source.len != self.simple_batch.source_length) return error.ProtocolViolation;
            var boundaries: sql.PostgresStatements = .{ .source = source, .position = self.simple_batch.position, .standard_conforming_strings = standardStrings(db) };
            const span = (try boundaries.next()) orelse return error.ProtocolViolation;
            const command_source = span.slice(source);
            self.messageQuery(source, span.start);
            const copy_resuming = self.result_response.kind == .copy;
            const resuming = self.result_response.kind == .batch or copy_resuming;
            if (!resuming) {
                try db.beginSimpleQueryStep();
                try DB.checkSimpleQueryUtility(command_source);
            }
            const copying = has_copy and word(command_source, "copy");
            const large = if (!copying and !resuming) try simpleLargeObject(db, command_source, w) else false;
            var streamed: ?usize = null;
            if (copy_resuming) {
                if (!try self.continueCopyOut(db, command_source, w)) return;
            } else if (copying) {
                try self.startCopy(db, command_source, w, null, .{ .source = source, .command_start = span.start });
                if (self.result_response.kind == .copy) return;
            } else if (!large) {
                if (!resuming) {
                    self.executeRows(db, command_source) catch |err| {
                        self.finishedRows(db, w, &.{}, command_source, true, 0);
                        return err;
                    };
                    self.discardProtocolState(null);
                    try self.simpleResult(db, w);
                    if (self.result.column_count == 0) self.noteClientEncoding(db);
                    if (resultStreamActive(db)) self.result_response = .{ .kind = .batch };
                }
                if (self.result_response.kind == .batch) {
                    if (!try self.resultBatch(db, w, &.{}, command_source)) return;
                    streamed = self.result_response.emitted;
                    self.result_response = .{};
                }
            }
            self.simple_batch.position = boundaries.position;
            self.simple_batch.remaining -= 1;
            if (self.copy.mode == .in) return;
            const final = self.simple_batch.remaining == 0;
            if (final) try db.finishSimpleQueryBatch(true);
            if (streamed) |count| try commandFor(w, command_source, streamedCommand(command_source), count, 0, false)
            else if (large) try largeCompletion(w) else if (!copying) try self.command(w, command_source);
            if (final) {
                self.simple_batch = .{};
                self.closeIdlePortals(db);
                try self.ready(db, w);
            }
        }

        fn dispatch(self: *Self, db: *DB, tag: u8, body: []const u8, w: *Writer) !bool {
            if (self.deferred_portal_len != 0) try self.settleDeferredPortal(db, tag, body);
            var r: Reader = .{ .bytes = body };
            if (comptime client_conversion) if (self.client_encoding != utf8_encoding or self.frame_encoding != utf8_encoding) {
                // A frame delivered again keeps the encoding it was read in.
                if (self.result_response.kind == .none and !self.continuingSimpleQuery()) self.frame_encoding = self.client_encoding;
                if (self.frame_encoding != utf8_encoding) r.bytes = try self.fromClient(db, tag, body);
            };
            switch (tag) {
                'Q' => {
                    var source = try r.string();
                    try self.validText(source);
                    try r.done();
                    const query_text = source;
                    if (self.result_response.kind == .simple) {
                        const response = self.result_response;
                        if (response.source_start + response.source_len > source.len) return error.ProtocolViolation;
                        const streamed = source[response.source_start..][0..response.source_len];
                        if (try self.resultBatch(db, w, &.{}, streamed)) {
                            const count = self.result_response.emitted;
                            self.result_response = .{};
                            try commandFor(w, streamed, streamedCommand(streamed), count, 0, false);
                            try self.ready(db, w);
                        }
                        return false;
                    }
                    if (comptime has_simple_batch) if (self.continuingSimpleQuery()) {
                        try self.simpleBatchStep(db, source, w);
                        return false;
                    };
                    if (self.result_response.kind == .copy) {
                        const response = self.result_response;
                        if (response.source_start + response.source_len > source.len) return error.ProtocolViolation;
                        if (!try self.continueCopyOut(db, source[response.source_start..][0..response.source_len], w)) return false;
                        try self.ready(db, w);
                        return false;
                    }
                    try self.beginSimpleFrame(db, source);
                    self.messageQuery(source, 0);
                    if (comptime has_simple_batch) if (db.simpleQueryBatchAvailable() and needsQueryScan(source)) scan: {
                        var boundaries: sql.PostgresStatements = .{ .source = source, .standard_conforming_strings = standardStrings(db) };
                        const first_span = boundaries.next() catch |err| {
                            if (err == error.Syntax) break :scan;
                            return err;
                        };
                        if (first_span) |first| {
                            const second = boundaries.next() catch |err| {
                                if (err == error.Syntax) break :scan;
                                return err;
                            };
                            if (second != null) {
                                try self.beginSimpleBatch(db, source);
                                try self.simpleBatchStep(db, source, w);
                                return false;
                            }
                            self.message_offset = first.start;
                            source = first.slice(source);
                        } else source = "";
                    };
                    if (trim(source).len == 0) try w.empty('I') else if (has_copy and word(source, "copy")) {
                        try self.startCopy(db, source, w, null, null);
                        // COPY FROM: ReadyForQuery follows CopyDone/CopyFail.
                        if (self.copy.mode == .in) return false;
                        if (self.result_response.kind == .copy) {
                            self.result_response.source_start = @intFromPtr(source.ptr) - @intFromPtr(query_text.ptr);
                            self.result_response.source_len = source.len;
                            return false;
                        }
                    } else if (try self.clusterCommand(db, source)) |command_tag| {
                        const completion = try w.begin('C');
                        try w.string(command_tag);
                        w.end(completion);
                    } else if (try simpleLargeObject(db, source, w)) {
                        try largeCompletion(w);
                    } else {
                        self.executeRows(db, source) catch |err| {
                            self.finishedRows(db, w, &.{}, source, true, 0);
                            return err;
                        };
                        self.discardProtocolState(null);
                        try self.simpleResult(db, w);
                        if (resultStreamActive(db)) {
                            self.result_response = .{ .kind = .simple, .source_start = @intFromPtr(source.ptr) - @intFromPtr(query_text.ptr), .source_len = source.len };
                            if (!try self.resultBatch(db, w, &.{}, source)) return false;
                            const count = self.result_response.emitted;
                            self.result_response = .{};
                            try commandFor(w, source, streamedCommand(source), count, 0, false);
                        } else try self.command(w, source);
                    }
                    try self.ready(db, w);
                },
                'F' => {
                    try largeFunctionCall(db, try FunctionCall.decode(body), w);
                    try self.ready(db, w);
                },
                'P' => try self.parse(db, &r, w),
                'B' => try self.bind(db, &r, w),
                'D' => {
                    const kind = try r.byte();
                    const name = try r.string();
                    try r.done();
                    // Describing uses the result: a suspended portal's rows
                    // move to the heap first (RB-18).
                    try self.releaseResult(db);
                    if (kind == 'S') {
                        const s = try self.statement(name);
                        const p = try w.begin('t');
                        try w.u16be(@intCast(s.count));
                        for (self.statementOids(s)) |oid| try w.u32be(if (oid == 0) 25 else oid);
                        w.end(p);
                        // The statement with NULL for every parameter, for
                        // large-object calls and engines without typed
                        // parameter analysis.
                        var query: [sql_capacity]u8 = undefined;
                        var q: Writer = .{ .bytes = &query };
                        const nulls_fit = if (interpolateNulls(self.statementSource(s), &q, self.parameterLimit())) |_| true else |err| if (err == error.BufferTooSmall) false else return err;
                        if (comptime @hasDecl(DB, "largeObject")) if (nulls_fit) {
                            if (try LargeObject.parseSql(q.bytes[0..q.at])) |call| {
                                try largeDescription(w, call.function, false);
                                return false;
                            }
                        };
                        if (comptime @hasDecl(DB, "describeParameters")) {
                            // Bound with its parameters' types, as Parse
                            // analysed them (never executes or locks).
                            self.result.setColumns(0);
                            self.result.row_count = 0;
                            if (@hasField(DB.Result, "command")) self.result.command = .none;
                            // The heap's free tail holds the types while
                            // binding (compaction may move `s`: read it after).
                            if (!self.heapEnsure(s.count)) return self.capacityError(.heap);
                            const source = self.statementSource(s);
                            // Errors point into the statement's text.
                            self.messageQuery(source, 0);
                            if (!utilityStatement(source)) try db.describeParameters(source, self.statementOids(s), self.heapTail()[0..s.count], &self.result);
                            if (self.describesRows()) try self.description(w, null) else try w.empty('n');
                        } else if (!nulls_fit) {
                            return self.capacityError(.heap);
                        } else if (@hasDecl(DB, "describe")) {
                            // Parse and bind only: never executes or locks.
                            try self.describeOnly(db, q.bytes[0..q.at]);
                            if (self.describesRows()) try self.description(w, null) else try w.empty('n');
                        } else if (word(q.bytes[0..q.at], "select")) {
                            try self.execute(db, q.bytes[0..q.at]);
                            try self.description(w, null);
                        } else try w.empty('n');
                    } else if (kind == 'P') {
                        // A DECLAREd SQL cursor is a portal too (drivers'
                        // server-side cursors describe it after DECLARE).
                        if (comptime @hasDecl(DB, "describeCursor")) if (self.findPortal(name) == null) {
                            if (try db.describeCursor(name, &self.result)) {
                                try self.description(w, null);
                                return false;
                            }
                        };
                        const p = try self.portal(name);
                        if (comptime @hasDecl(DB, "largeObject")) {
                            if (try LargeObject.parseSql(self.portalSource(p))) |call| {
                                if (p.format_count > 1) return error.ProtocolViolation;
                                try largeDescription(w, call.function, p.format_count == 1 and p.formats[0] == 1);
                                return false;
                            }
                        }
                        if (@hasDecl(DB, "describe")) {
                            // Errors point into the statement's text, as far
                            // as the portal's rendering keeps it.
                            self.messageQuery(self.portalSource(p), 0);
                            self.message_limit = p.shared;
                            try self.describeOnly(db, self.portalSource(p));
                            if (self.describesRows()) try self.description(w, p) else try w.empty('n');
                        } else if (word(self.portalSource(p), "select")) {
                            try self.execute(db, self.portalSource(p));
                            try self.description(w, p);
                        } else try w.empty('n');
                    } else return error.ProtocolViolation;
                },
                'E' => {
                    const frame = try self.executeFrame(&r);
                    const limit = frame.limit;
                    const p = frame.portal;

                    const index = self.portalIndex(p);
                    if (self.result_response.kind == .copy) {
                        if (self.result_response.copy_portal == null or self.result_response.copy_portal.? != index) return error.ProtocolViolation;
                        _ = try self.continueCopyOut(db, self.portalSource(p), w);
                        return false;
                    }
                    if (p.complete) {
                        if (equal(p.command, "COPY")) {
                            try copyCommand(w, p.affected);
                        } else try commandFor(w, self.portalSource(p), p.command, p.result_rows, p.affected, p.rolled_back);
                        return false;
                    }
                    if (p.streaming) {
                        if (self.result_response.kind == .none) {
                            if (comptime has_result_streams) try db.resumeResultStream();
                            self.result_response = .{ .kind = .extended, .portal = index, .limit = limit };
                        }
                        else if (self.result_response.kind != .extended or self.result_response.portal != index or self.result_response.limit != limit)
                            return error.ProtocolViolation;
                        try self.extendedResultBatch(db, p, w);
                        return false;
                    }
                    if (p.rows_block != null) {
                        try self.executeReleased(p, limit, w);
                        return false;
                    }
                    // Another portal suspended mid-result: its rows move to
                    // the heap so this one can run (RB-18).
                    if (self.active_portal) |active| if (active != index) try self.releaseResult(db);
                    if (comptime has_copy and @hasDecl(DB, "beginExtendedGroup")) if (word(self.portalSource(p), "copy")) {
                        try db.beginExtendedGroup();
                        try self.startCopy(db, self.portalSource(p), w, index, null);
                        return false;
                    };
                    if (comptime @hasDecl(DB, "largeObject")) if (self.active_portal == null) {
                        if (try LargeObject.parseSql(self.portalSource(p))) |call| {
                            if (p.format_count > 1) return error.ProtocolViolation;
                            try largeResult(db, call.request, p.format_count == 1 and p.formats[0] == 1, true, false, w);
                            try largeCompletion(w);
                            p.result_rows = 1;
                            p.command = "SELECT";
                            p.complete = true;
                            return false;
                        }
                    };
                    if (self.active_portal == null) {
                        self.messageQuery(self.portalSource(p), 0);
                        self.message_limit = p.shared;
                        self.executePortal(db, p, limit) catch |err| {
                            self.finishedRows(db, w, p.formats[0..p.format_count], self.portalSource(p), false, limit);
                            return err;
                        };
                        if (comptime @hasField(DB.Result, "rule_rows")) if (self.result.rule_rows) self.result.dropRows();
                        try self.writeNotice(db, w);
                        self.active_portal = index;
                        p.row = 0;
                        p.result_rows = self.result.row_count;
                        p.affected = self.result.affected_rows;
                        p.rolled_back = self.commit_rolled_back;
                        p.command = self.completed();
                        if (self.result.column_count == 0) self.noteClientEncoding(db);
                    }
                    if (p.format_count > 1 and p.format_count != self.result.column_count) return error.ProtocolViolation;
                    if (resultStreamActive(db)) {
                        p.streaming = true;
                        self.result_response = .{ .kind = .extended, .portal = index, .limit = limit };
                        try self.extendedResultBatch(db, p, w);
                        return false;
                    }
                    const first = p.row;
                    const end = if (limit == 0) self.result.row_count else @min(self.result.row_count, p.row + limit);
                    try self.rows(db, w, @as([]const u16, p.formats[0..p.format_count]), p.row, end);
                    p.row = end;
                    if (end < self.result.row_count) try w.empty('s') else if (first != 0) {
                        // A later Execute reports the rows it fetched
                        // (PortalRunSelect's nprocessed).
                        try commandFor(w, self.portalSource(p), p.command, end - first, p.affected, p.rolled_back);
                        p.complete = true;
                        self.active_portal = null;
                    } else {
                        try self.command(w, self.portalSource(p));
                        p.complete = true;
                        self.active_portal = null;
                    }
                },
                'C' => {
                    const kind = try r.byte();
                    const name = try r.string();
                    try r.done();
                    // "It is not an error to issue Close against a
                    // nonexistent statement or portal name."
                    if (kind == 'S') {
                        if (self.findStatement(name)) |s| self.dropStatement(s);
                    } else if (kind == 'P') {
                        if (self.findPortal(name)) |p| self.dropPortal(p);
                    } else return error.ProtocolViolation;
                    try w.empty('3');
                },
                'S' => {
                    try r.done();
                    self.failed = false;
                    if (comptime @hasDecl(DB, "finishExtended")) self.finishGroup(db) catch |err| {
                        if (@as(anyerror, err) == error.TransactionTimeout) return err;
                        try self.writeError(db, w, err);
                    };
                    self.closeIdlePortals(db);
                    try self.ready(db, w);
                },
                'H' => {
                    try r.done();
                },
                'X' => {
                    try r.done();
                    return true;
                },
                else => return error.UnsupportedMessage,
            }
            return false;
        }
        fn closeIdlePortals(self: *Self, db: *DB) void {
            if (!@hasDecl(DB, "transactionStatus") or db.transactionStatus() == 'I') {
                const slots = self.portalSlots();
                // Only slots below portal_high can be live: an idle
                // exchange (no Bind since the last close) touches none.
                for (slots[0..@min(self.portal_high, slots.len)]) |*p| self.dropPortal(p);
                self.portal_high = 0;
                self.deferred_portal_len = 0;
                self.active_portal = null;
            }
        }

        fn executePortal(self: *Self, db: *DB, portal_value: *const Portal, limit: u32) !void {
            if (comptime has_primary_key) if (limit == 0) {
                if (portal_value.primary_key) |*key| {
                    if (try db.executeDetachedPrimaryKey(key.proposal().source, key.oid, key.key, self.portalSource(portal_value), &self.result)) {
                        self.commit_rolled_back = false;
                        return;
                    }
                }
            };
            self.row_stream_requested = true;
            defer self.row_stream_requested = false;
            try self.executeMode(db, self.portalSource(portal_value), true);
            self.discardProtocolState(portal_value);
        }

        fn execute(self: *Self, db: *DB, source: []const u8) !void {
            return self.executeMode(db, source, false);
        }

        fn executeRows(self: *Self, db: *DB, source: []const u8) !void {
            self.row_stream_requested = true;
            defer self.row_stream_requested = false;
            return self.executeMode(db, source, false);
        }

        fn executeMode(self: *Self, db: *DB, source: []const u8, extended: bool) !void {
            self.result.setColumns(0);
            self.result.row_count = 0;
            self.result.affected_rows = 0;
            if (@hasField(DB.Result, "command")) self.result.command = .none;
            self.commit_rolled_back = false;
            if (@hasDecl(DB, "setBackendPid")) db.setBackendPid(self.backend_pid);
            const command_source = trim(source);
            if (keyword(command_source, "begin") or keyword(command_source, "begin work") or keyword(command_source, "begin transaction") or keyword(command_source, "start transaction")) {
                if (@hasDecl(DB, "transactionStatus") and db.transactionStatus() == 'E') return error.TransactionFailed;
                if (comptime @hasDecl(DB, "sql_transaction_controls") and DB.sql_transaction_controls) {
                    try db.execute(source, &self.result);
                } else if (@hasDecl(DB, "beginTransaction")) try db.beginTransaction() else return error.UnsupportedStatement;
            } else if (keyword(command_source, "commit") or keyword(command_source, "commit work") or keyword(command_source, "commit transaction") or keyword(command_source, "end")) {
                if (@hasDecl(DB, "transactionStatus")) self.commit_rolled_back = db.transactionStatus() == 'E';
                if (comptime @hasDecl(DB, "sql_transaction_controls") and DB.sql_transaction_controls) {
                    try db.execute(source, &self.result);
                } else if (@hasDecl(DB, "commitTransaction")) try db.commitTransaction() else return error.UnsupportedStatement;
            } else if (keyword(command_source, "rollback") or keyword(command_source, "rollback work") or keyword(command_source, "rollback transaction") or keyword(command_source, "abort")) {
                if (comptime @hasDecl(DB, "sql_transaction_controls") and DB.sql_transaction_controls) {
                    try db.execute(source, &self.result);
                } else if (@hasDecl(DB, "rollbackTransaction")) try db.rollbackTransaction() else return error.UnsupportedStatement;
            } else if (word(source, "deallocate")) {
                if (@hasDecl(DB, "transactionStatus") and db.transactionStatus() == 'E') return error.TransactionFailed;
                // Protocol-level statements first; SQL PREPARE names (and
                // DEALLOCATE ALL) belong to the engine too.
                const forward = self.deallocate(source) catch |err| switch (err) {
                    error.StatementNotFound => if (@hasDecl(DB, "takeNotification")) true else return err,
                    else => return err,
                };
                if (forward and @hasDecl(DB, "takeNotification")) try db.execute(source, &self.result);
            } else {
                if (comptime has_result_streams) {
                    if (self.row_stream_requested) {
                        if (extended) try db.executeExtendedStreaming(source, &self.result)
                        else try db.executeStreaming(source, &self.result);
                    } else if (extended and @hasDecl(DB, "executeExtended")) {
                        try db.executeExtended(source, &self.result);
                    } else try db.execute(source, &self.result);
                } else if (extended and @hasDecl(DB, "executeExtended")) {
                    try db.executeExtended(source, &self.result);
                } else try db.execute(source, &self.result);
                // ROLLBACK TO closes portals created after the savepoint.
                if (@hasDecl(DB, "takeRollbackTo")) if (db.takeRollbackTo()) |depth| {
                    for (self.portalSlots(), 0..) |*p, index| {
                        if (!p.live or p.level <= depth) continue;
                        if (self.active_portal) |active| if (active == index) continue;
                        self.dropPortal(p);
                    }
                };
            }
        }
        // ---- COPY ---------------------------------------------------------

        fn copyOptions(self: *const Self) pg_copy.Options {
            return optionsOf(&self.copy.info.options);
        }

        fn optionsOf(options: anytype) pg_copy.Options {
            return .{
                .format = switch (options.format) {
                    .text => .text,
                    .csv => .csv,
                    .binary => .binary,
                },
                .delimiter = options.delimiter,
                .null_string = options.nullString(),
                .quote = options.quote,
                .escape = options.escape,
            };
        }

        fn resolveCopyQuoteColumns(self: *Self, db: *DB, query: []const u8, info: *CopyInfo) !void {
            if (comptime @hasDecl(CopyInfo, "needsQuoteColumns") and @hasDecl(CopyInfo, "resolveQuoteColumns")) {
                if (!info.needsQuoteColumns()) return;
                if (comptime @hasDecl(DB, "describe")) {
                    try db.describe(query, &self.result);
                    try info.resolveQuoteColumns(self.result.column_names[0..self.result.column_count]);
                } else return error.UnsupportedStatement;
            }
        }

        /// COPY TO STDOUT runs its SELECT and streams CopyData; COPY FROM
        /// STDIN opens the store's COPY and sends CopyInResponse.
        fn startCopy(self: *Self, db: *DB, source: []const u8, w: *Writer, portal_index: ?usize, batch: ?SimpleCopySource) !void {
            var select: [sql_capacity + 1024]u8 = undefined;
            var info = try db.copyDescribe(source, &select);
            if (copyToFile(&info)) {
                const query = select[0..info.select_len];
                try self.resolveCopyQuoteColumns(db, query, &info);
                const copied = try self.copyOutFile(db, &info, query, w);
                try self.writeNotice(db, w);
                try copyCommand(w, copied);
                if (portal_index) |index| self.completeCopyPortal(index, copied);
                return;
            }
            if (info.direction == .to) {
                const query = select[0..info.select_len];
                try self.resolveCopyQuoteColumns(db, query, &info);
                if (comptime has_result_streams and @hasDecl(DB, "nextResultBatchFor")) {
                    // Rows past result_rows stream in result batches, one
                    // output buffer at a time (continueCopyOut).
                    try self.executeRows(db, query);
                    try self.writeNoticeBeforeRows(db, w);
                    if (resultStreamActive(db)) {
                        self.copy.info = info;
                        self.result_response = .{ .kind = .copy, .copy_portal = portal_index };
                        try self.copyOutHeader(&info, w);
                        _ = try self.copyOutStream(db, query, w);
                        return;
                    }
                } else {
                    try self.execute(db, query);
                    try self.writeNoticeBeforeRows(db, w);
                }
                try self.copyOut(db, &info, w);
                try self.writeNotice(db, w);
                if (portal_index) |index| self.completeCopyPortal(index, self.result.row_count);
                return;
            }
            if (source.len > sql_capacity) return error.StatementCapacity;
            if (batch) |frame| if (frame.source.len >= sql_capacity) return error.StatementCapacity;
            const begun = if (comptime @hasDecl(DB, "copyBeginWith")) try db.copyBeginWith(source, &self.result) else try db.copyBegin(source);
            // BeginCopyFrom opens the file once the table is locked.
            var file: ?usize = null;
            if (copyFromFile(&info)) {
                if (comptime !has_copy_files) {
                    db.copyFail();
                    return error.UnsupportedStatement;
                }
                file = db.copyFileOpen(info.path(), false) catch |err| {
                    db.copyFail();
                    return err;
                };
            }
            self.copy.mode = .in;
            self.copy.portal = portal_index;
            self.copy.remaining = 0;
            self.copy.info = begun;
            if (batch) |frame| {
                if (!self.simple_batch.owned) {
                    // A converted Query already lies here.
                    std.mem.copyForwards(u8, self.copy.sql[0..frame.source.len], frame.source);
                    self.copy.sql[frame.source.len] = 0;
                    self.simple_batch.owned = true;
                }
                self.copy.sql_start = frame.command_start;
            } else {
                std.mem.copyForwards(u8, self.copy.sql[0..source.len], source);
                self.copy.sql_start = 0;
            }
            self.copy.sql_len = source.len;
            self.copy.carry_len = 0;
            self.copy.carry_rows = false;
            self.releaseCopyLines();
            self.copy.ended = false;
            self.copy.eol = .unknown;
            self.copy.line_no = 0;
            self.copy.binary_header = begun.options.format == .binary;
            self.copy.header_pending = begun.options.format != .binary and begun.options.header != .off;
            if (file) |token| {
                if (comptime has_copy_files) {
                    self.copy.file = token;
                    self.copy.file_close = db.copyFileCloser();
                }
                return self.copyFileStart(db, w);
            }
            const binary: u16 = @intFromBool(begun.options.format == .binary);
            const p = try w.begin('G');
            try w.byte(@intCast(binary));
            try w.u16be(@intCast(begun.count));
            for (0..begun.count) |_| try w.u16be(binary);
            w.end(p);
        }

        fn copyOut(self: *Self, db: *DB, info: *const CopyInfo, w: *Writer) !void {
            try self.copyOutHeader(info, w);
            for (0..self.result.row_count) |row_index| try self.copyRow(db, info, self.result.row(row_index), w);
            try copyOutTrailer(info, w, self.result.row_count);
        }

        /// A streamed COPY TO's next rows (result_response `.copy`): the
        /// rest of the held batch, then further batches, until the output
        /// is full (false: the frame is delivered again once it drained)
        /// or the stream ends. `source` is the COPY statement; its SELECT
        /// is described again for each call.
        fn continueCopyOut(self: *Self, db: *DB, source: []const u8, w: *Writer) !bool {
            if (comptime !has_copy or !has_result_streams) return error.UnsupportedStatement;
            var select: [sql_capacity + 1024]u8 = undefined;
            const described = try db.copyDescribe(source, &select);
            if (described.direction != .to) return error.ProtocolViolation;
            return self.copyOutStream(db, select[0..described.select_len], w);
        }

        fn copyOutStream(self: *Self, db: *DB, query: []const u8, w: *Writer) !bool {
            if (comptime !has_result_streams or !@hasDecl(DB, "nextResultBatchFor")) return error.UnsupportedStatement;
            const response = &self.result_response;
            const info = &self.copy.info;
            while (!response.copy_closed) {
                while (response.copy_row < self.result.row_count) {
                    const mark = w.at;
                    self.copyRow(db, info, self.result.row(response.copy_row), w) catch |err| {
                        w.at = mark;
                        // Earlier output drains first; a row larger than
                        // a whole response stays an error.
                        if (err == error.BufferTooSmall and mark != 0) return false;
                        return err;
                    };
                    response.copy_row += 1;
                    response.emitted += 1;
                }
                if (response.copy_last) {
                    try db.finishResultStream(&self.result);
                    response.copy_closed = true;
                    break;
                }
                response.copy_row = 0;
                self.result.row_count = 0;
                response.copy_last = try db.nextResultBatchFor(query, &self.result, self.result.rowCapacity());
            }
            const mark = w.at;
            copyOutTrailer(info, w, response.emitted) catch |err| {
                w.at = mark;
                if (err == error.BufferTooSmall and mark != 0) return false;
                return err;
            };
            if (response.copy_portal) |index| self.completeCopyPortal(index, response.emitted);
            self.result_response = .{};
            try self.writeNotice(db, w);
            return true;
        }

        fn copyOutHeader(self: *Self, info: *const CopyInfo, w: *Writer) !void {
            const options = optionsOf(&info.options);
            const binary = options.format == .binary;
            const count = self.result.column_count;
            const h = try w.begin('H');
            try w.byte(@intFromBool(binary));
            try w.u16be(@intCast(count));
            for (0..count) |_| try w.u16be(@intFromBool(binary));
            w.end(h);
            if (binary) {
                const p = try w.begin('d');
                try w.append(pg_copy.signature);
                try w.u32be(0);
                try w.u32be(0);
                w.end(p);
            } else if (info.options.header != .off) {
                const p = try w.begin('d');
                var sink: pg_copy.Sink = .{ .bytes = w.bytes[w.at..] };
                for (0..count) |field| {
                    if (field != 0) try sink.byte(options.delimiter);
                    const name = self.result.column_names[field].slice();
                    if (options.format == .csv) try pg_copy.appendCsv(&options, name, count == 1, &sink) else try pg_copy.appendText(&options, name, &sink);
                }
                try sink.byte('\n');
                w.at += sink.at;
                if (self.copyTarget(info)) |encoding| try clientSpan(self.current_database.?, w, p + 4, encoding);
                w.end(p);
            }
        }

        fn copyOutTrailer(info: *const CopyInfo, w: *Writer, rows_copied: usize) !void {
            if (info.options.format == .binary) {
                const p = try w.begin('d');
                try w.u16be(0xffff);
                w.end(p);
            }
            try w.empty('c');
            try copyCommand(w, rows_copied);
        }

        fn copyRow(self: *Self, db: *DB, info: *const CopyInfo, row: anytype, w: *Writer) !void {
            const options = optionsOf(&info.options);
            const binary = options.format == .binary;
            const count = self.result.column_count;
            const session = valueSession(db);
            var text: [DB.Result.ValueIo.format_bytes]u8 = undefined;
            const p = try w.begin('d');
            if (binary) {
                try w.u16be(@intCast(count));
                for (0..count) |field| {
                    const cell = &row[field];
                    if (cell.* == .null_value) {
                        try w.u32be(0xffffffff);
                        continue;
                    }
                    const length = w.at;
                    try w.u32be(0);
                    const start = w.at;
                    w.at += T.sendBinary(cell, self.result.column_types[field], session, w.bytes[w.at..]) catch |err| return outputFailure(db, session, cell, err);
                    write32(w.bytes[length..][0..4], @intCast(w.at - start));
                    if (self.converting()) try self.clientField(db, w, length, cell, true, session);
                }
            } else {
                var sink: pg_copy.Sink = .{ .bytes = w.bytes[w.at..] };
                for (0..count) |field| {
                    if (field != 0) try sink.byte(options.delimiter);
                    const cell = &row[field];
                    if (cell.* == .null_value) {
                        try sink.append(options.null_string);
                        continue;
                    }
                    const nominal = try self.nominalText(field, cell, session, &text);
                    // An out-of-line value can be longer than the text
                    // buffer: it formats into the free end of the
                    // message, and the escaped field is written below it.
                    const whole = sink.bytes;
                    defer sink.bytes = whole;
                    var value: []const u8 = undefined;
                    if (nominal == null and T.outOfLine(cell)) {
                        const free = whole[sink.at..];
                        const length = T.sendText(cell, session, free) catch |err| return outputFailure(db, session, cell, err);
                        const tail = whole[whole.len - length ..];
                        std.mem.copyBackwards(u8, tail, free[0..length]);
                        value = tail;
                        sink.bytes = whole[0 .. whole.len - length];
                    } else {
                        const length = nominal orelse (T.sendText(cell, session, &text) catch |err| return outputFailure(db, session, cell, err));
                        value = text[0..length];
                    }
                    if (options.format == .csv) {
                        const forced = if (comptime @hasDecl(CopyInfo, "forceQuoteColumn")) info.forceQuoteColumn(field) else false;
                        try pg_copy.appendCsvField(&options, value, count == 1, forced, &sink);
                    } else try pg_copy.appendText(&options, value, &sink);
                }
                try sink.byte('\n');
                w.at += sink.at;
                if (self.copyTarget(info)) |encoding| try clientSpan(db, w, p + 4, encoding);
            }
            w.end(p);
        }

        fn copyCommand(w: *Writer, rows_copied: usize) error{BufferTooSmall}!void {
            const c = try w.begin('C');
            try w.append("COPY ");
            try w.number(@intCast(rows_copied));
            try w.byte(0);
            w.end(c);
        }

        fn completeCopyPortal(self: *Self, index: usize, rows_copied: usize) void {
            const bound = &self.portalSlots()[index];
            bound.complete = true;
            bound.command = "COPY";
            bound.affected = rows_copied;
        }

        fn copyHandle(self: *Self, db: *DB, input: []const u8, output: []u8) error{BufferTooSmall}!Reply {
            var w: Writer = .{ .bytes = output };
            // CopyData, CopyDone and CopyFail are frames too (dispatchFrame
            // never sees them): they start with no error description, or
            // an error the copy hits without describing it would be worded
            // with what the database's report holds from the writer
            // section before, perhaps another session's statement.
            if (comptime @hasDecl(DB, "clearMessages")) if (self.copy.mode == .in) db.clearMessages();
            if (self.copy.mode == .in) {
                // The parked row first, then rows the session still carries.
                if (db.copyBlocked()) {
                    db.copyResume() catch |err| {
                        if (err == error.WouldBlock) return .{ .blocked = true };
                        const close = try self.copyError(db, &w, err);
                        return .{ .written = w.at, .close = close };
                    };
                }
                if (self.copy.carry_rows) {
                    const fed = self.copyRows(db, self.carryBytes()[0..self.copy.carry_len]) catch |err| {
                        const close = try self.copyError(db, &w, err);
                        return .{ .written = w.at, .close = close };
                    };
                    self.shiftCarry(fed.used);
                    if (fed.blocked) return .{ .blocked = true };
                    self.copy.carry_rows = false;
                }
                if (self.copy.file != null) return self.copyFileResume(db, &w);
            }
            if (self.copy.remaining != 0) return self.copyBody(db, input, 0, &w);
            if (input.len < 5) return .{};
            const tag = input[0];
            const size = read32(input[1..5]);
            if (size < 4) {
                if (self.copy.mode == .in) db.copyFail();
                self.endCopy();
                try failure(&w, "08P01", "invalid packet length");
                return .{ .consumed = input.len, .written = w.at, .close = true };
            }
            if (tag == 'd') {
                // PQ_LARGE_MESSAGE_LIMIT: a longer CopyData is FATAL 08P01.
                if (size - 4 > 0x3fffffff) {
                    if (self.copy.mode == .in) db.copyFail();
                    self.endCopy();
                    try fatal(&w, "08P01", "invalid message length");
                    return .{ .consumed = input.len, .written = w.at, .close = true };
                }
                self.copy.remaining = size - 4;
                if (self.copy.remaining == 0) return .{ .consumed = 5 };
                return self.copyBody(db, input, 5, &w);
            }
            if (size > max_packet) {
                if (self.copy.mode == .in) db.copyFail();
                self.endCopy();
                try failure(&w, "08P01", "invalid packet length");
                return .{ .consumed = input.len, .written = w.at, .close = true };
            }
            const total: usize = @as(usize, size) + 1;
            if (input.len < total) return .{};
            const discarding = self.copy.mode == .discard;
            if (comptime @hasDecl(DB, "checkTransactionTimeout")) if (!discarding) {
                db.checkTransactionTimeout() catch {
                    try self.terminateTransaction(db, &w);
                    return .{ .consumed = total, .written = w.at, .close = true };
                };
            };
            switch (tag) {
                'c' => {
                    if (discarding) {
                        self.endCopy();
                        return .{ .consumed = total };
                    }
                    var close = false;
                    self.copyFinish(db, &w) catch |err| {
                        if (err == error.WouldBlock) return .{ .blocked = true };
                        w.at = 0;
                        close = try self.copyError(db, &w, err);
                        self.endCopy();
                    };
                    self.endCopy();
                    return .{ .consumed = total, .written = w.at, .close = close };
                },
                'f' => {
                    self.endCopy();
                    if (discarding) return .{ .consumed = total };
                    db.copyFail();
                    try failure(&w, "57014", "COPY from stdin failed");
                    try self.copyErrorBoundary(db, &w);
                    return .{ .consumed = total, .written = w.at };
                },
                // Flush and Sync are ignored in copy-in mode. After a failed
                // COPY only copy messages are dropped: a Sync is answered
                // (the extended group's end, or ReadyForQuery again).
                'H' => {
                    if (discarding) self.endCopy();
                    return .{ .consumed = total };
                },
                'S' => {
                    if (discarding) {
                        self.endCopy();
                        return self.handle(db, input, output);
                    }
                    return .{ .consumed = total };
                },
                else => {
                    if (discarding) {
                        self.endCopy();
                        return self.handle(db, input, output);
                    }
                    self.endCopy();
                    db.copyFail();
                    try failure(&w, "08P01", "unexpected message type during COPY from stdin");
                    try self.copyErrorBoundary(db, &w);
                    return .{ .consumed = total, .written = w.at };
                },
            }
        }

        /// Consumes CopyData body bytes at input[offset..] (the header,
        /// if any, is input[0..offset]).
        fn copyBody(self: *Self, db: *DB, input: []const u8, offset: usize, w: *Writer) error{BufferTooSmall}!Reply {
            const n = @min(self.copy.remaining, input.len - offset);
            if (n == 0) return .{ .consumed = offset };
            if (self.copy.mode == .discard) {
                self.copy.remaining -= n;
                return .{ .consumed = offset + n };
            }
            const fed = self.copyFeed(db, input[offset..][0..n]) catch |err| {
                self.copy.remaining -= n;
                const close = try self.copyError(db, w, err);
                return .{ .consumed = offset + n, .written = w.at, .close = close };
            };
            if (comptime @hasDecl(DB, "copyReceived")) db.copyReceived(fed.used);
            self.copy.remaining -= fed.used;
            return .{ .consumed = offset + fed.used, .blocked = fed.blocked };
        }

        /// A terminal COPY error: roll back, report, then discard the rest
        /// of the copy stream.
        fn copyError(self: *Self, db: *DB, w: *Writer, err: anyerror) error{BufferTooSmall}!bool {
            if (err == error.TransactionTimeout) {
                try self.terminateTransaction(db, w);
                return true;
            }
            // NOTICEs the rows raised (triggers, ON_ERROR) come first.
            self.writeNotice(db, w) catch {};
            db.copyFail();
            try self.writeError(db, w, err);
            try self.copyErrorBoundary(db, w);
            // A file COPY has no client stream left to discard.
            self.copy.mode = if (self.copy.file != null) .none else .discard;
            self.releaseCopyLines();
            self.copy.carry_len = 0;
            self.copy.carry_rows = false;
            return false;
        }

        fn terminateTransaction(self: *Self, db: *DB, w: *Writer) error{BufferTooSmall}!void {
            self.endCopy();
            self.simple_batch = .{};
            self.waiting_for_command = false;
            if (comptime @hasDecl(DB, "terminateTimedOut")) db.terminateTimedOut();
            w.at = 0;
            try transactionTimeoutFatal(w);
        }

        fn copyErrorBoundary(self: *Self, db: *DB, w: *Writer) error{BufferTooSmall}!void {
            if (self.copy.portal != null) {
                self.failed = true;
            } else {
                try self.abortSimpleBatch(db);
                if (comptime @hasDecl(DB, "abortExtended")) db.abortExtended();
                self.closeIdlePortals(db);
                try self.ready(db, w);
            }
        }

        fn carryBytes(self: *Self) []u8 {
            return if (self.copy.grown) |block| block[0 .. block.len / 3] else &self.copy.carry;
        }

        fn scratchBytes(self: *Self) []u8 {
            return if (self.copy.grown) |block| block[block.len / 3 ..] else &self.copy.scratch;
        }

        /// Grows the row buffers to hold a row of `needed` bytes (the
        /// carried bytes move along).
        fn growCopy(self: *Self, needed: usize) !void {
            const lines = self.copy_lines orelse return error.CopyLineCapacity;
            const current = self.carryBytes();
            var capacity: usize = @max(current.len, 4096);
            while (capacity < needed) capacity = std.math.mul(usize, capacity, 2) catch return error.CopyLineCapacity;
            const total = std.math.mul(usize, capacity, 3) catch return error.CopyLineCapacity;
            const block = lines.acquire(lines.context, total) orelse return error.CopyLineMemory;
            if (block.len != total) {
                lines.release(lines.context, block);
                return error.CopyLineMemory;
            }
            @memcpy(block[0..self.copy.carry_len], current[0..self.copy.carry_len]);
            self.releaseCopyLines();
            self.copy.grown = block;
        }

        /// Returns grown COPY row memory to the embedder (the COPY ended,
        /// or the connection closes during one).
        pub fn releaseCopyLines(self: *Self) void {
            self.dropCopyFile();
            const block = self.copy.grown orelse return;
            self.copy.grown = null;
            if (self.copy_lines) |lines| lines.release(lines.context, block);
        }

        fn endCopy(self: *Self) void {
            self.copy.mode = .none;
            self.releaseCopyLines();
        }

        fn shiftCarry(self: *Self, used: usize) void {
            const rest = self.copy.carry_len - used;
            const carry = self.carryBytes();
            for (0..rest) |index| carry[index] = carry[used + index];
            self.copy.carry_len = rest;
        }

        fn copyFeed(self: *Self, db: *DB, chunk: []const u8) !Fed {
            var rest = chunk;
            var used: usize = 0;
            while (rest.len != 0) {
                if (self.copy.ended) {
                    // CopyReadBinaryTuple: bytes after the trailer (22P04).
                    if (self.copyOptions().format == .binary) return error.BadCopyFormat;
                    used += rest.len;
                    break;
                }
                if (self.copy.carry_len == 0) {
                    const fed = try self.copyRows(db, rest);
                    used += fed.used;
                    rest = rest[fed.used..];
                    if (fed.blocked) return .{ .used = used, .blocked = true };
                    if (rest.len == 0 or self.copy.ended) continue;
                    if (rest.len > self.carryBytes().len) try self.growCopy(rest.len);
                    @memcpy(self.carryBytes()[0..rest.len], rest);
                    self.copy.carry_len = rest.len;
                    used += rest.len;
                    break;
                }
                const carry = self.carryBytes();
                const n = @min(rest.len, carry.len - self.copy.carry_len);
                @memcpy(carry[self.copy.carry_len..][0..n], rest[0..n]);
                self.copy.carry_len += n;
                used += n;
                rest = rest[n..];
                const fed = try self.copyRows(db, carry[0..self.copy.carry_len]);
                self.shiftCarry(fed.used);
                if (fed.blocked) {
                    self.copy.carry_rows = self.copy.carry_len != 0;
                    return .{ .used = used, .blocked = true };
                }
                // An incomplete row fills the buffers: they grow.
                if (fed.used == 0 and self.copy.carry_len == self.carryBytes().len) try self.growCopy(self.copy.carry_len + 1);
            }
            return .{ .used = used };
        }

        fn rowLength(self: *const Self, bytes: []const u8) !?usize {
            const options = self.copyOptions();
            if (options.format == .binary) {
                if (self.copy.binary_header) return pg_copy.binaryHeader(bytes);
                return pg_copy.tupleEnd(bytes, self.copy.info.count);
            }
            return pg_copy.lineEnd(&options, bytes);
        }

        /// Complete rows at the start of `bytes`; stops at an incomplete
        /// one, the end marker or a parked row (included in `used`).
        fn copyRows(self: *Self, db: *DB, bytes: []const u8) !Fed {
            var at: usize = 0;
            while (at < bytes.len and !self.copy.ended) {
                const length = (try self.rowLength(bytes[at..])) orelse break;
                // A complete row longer than the buffers (it is read from
                // the message; its fields decode into the scratch).
                if (length > self.carryBytes().len) try self.growCopy(length);
                const blocked = try self.copyLine(db, bytes[at..][0..length], true);
                at += length;
                if (blocked) return .{ .used = at, .blocked = true };
            }
            return .{ .used = at };
        }

        /// One row (or the binary header / a header line). Returns true when
        /// the row is parked on a key wait.
        fn copyLine(self: *Self, db: *DB, source: []const u8, terminated: bool) !bool {
            const options = self.copyOptions();
            const info = &self.copy.info;
            var fields: [field_capacity]?[]const u8 = undefined;
            if (options.format == .binary) {
                if (self.copy.binary_header) {
                    self.copy.binary_header = false;
                    return false;
                }
                if (source.len == 2 and source[0] == 0xff and source[1] == 0xff) {
                    self.copy.ended = true;
                    return false;
                }
                const count = pg_copy.tupleFields(source, &fields);
                // CopyFromErrorCallback counts binary tuples as lines.
                self.copy.line_no += 1;
                var used: usize = 0;
                for (fields[0..count], 0..) |*field, index| if (field.*) |bytes| {
                    const out = self.scratchBytes()[used..];
                    const text = T.receiveText(bytes, info.types[index], out) catch |err| {
                        if (err == error.BufferTooSmall) return error.TextCapacity;
                        return self.copyBinaryError(db, index);
                    };
                    if (text.len != 0 and @intFromPtr(text.ptr) == @intFromPtr(out.ptr)) used += text.len;
                    field.* = text;
                    // textrecv: character data is in the client's encoding.
                    if (self.converting() and text.ptr == bytes.ptr and !plainAscii(text)) {
                        const converted = self.copyConvertLine(db, self.client_encoding, text, self.scratchBytes()[used..]) catch |err| return err;
                        field.* = converted;
                        used += converted.len;
                    }
                };
                if (comptime @hasDecl(DB, "copyRowAt") and DB.CopyAt != void and @hasField(DB.CopyAt, "binary")) {
                    db.copyRowAt(self.copy.sql[self.copy.sql_start..][0..self.copy.sql_len], fields[0..count], .{ .line = self.copy.line_no, .binary = true }) catch |err| {
                        if (err == error.WouldBlock) return true;
                        return err;
                    };
                    return false;
                }
                return self.copyInsert(db, fields[0..count]);
            }
            // The file's encoding: the line verified and converted to UTF8
            // (sql.encoding); UTF8 and encodings
            // without a verifier or conversion here are checked as UTF-8.
            const encoding = self.copyEncoding(info);
            const converted = copyConverts(encoding);
            if (!converted) try self.validText(source);
            self.copy.line_no += 1;
            var scratch = self.scratchBytes();
            // Converted lines take the scratch's upper half (split fields
            // use at most the line's length from its start).
            const row = if (converted) try self.copyConvertLine(db, encoding, source, scratch[scratch.len / 2 ..]) else source;
            if (row.ptr != source.ptr) scratch = scratch[0 .. scratch.len / 2];
            const csv = options.format == .csv;
            const previous_eol = self.copy.eol;
            const line = pg_copy.stripLine(row, &self.copy.eol, terminated) catch {
                // CopyReadLineText: a terminator other than the first line's.
                if (previous_eol == .nl) return self.copyStreamError(db, if (csv) "unquoted carriage return found in data" else "literal carriage return found in data", if (csv) "Use quoted CSV field to represent carriage return." else "Use \"\\r\" to represent carriage return.", null);
                return self.copyStreamError(db, if (csv) "unquoted newline found in data" else "literal newline found in data", if (csv) "Use quoted CSV field to represent newline." else "Use \"\\n\" to represent newline.", null);
            };
            if (options.format == .text) switch (pg_copy.endMarker(line)) {
                .end => {
                    self.copy.ended = true;
                    return false;
                },
                .not_alone => return self.copyStreamError(db, "end-of-copy marker is not alone on its line", null, null),
                .none => {},
            };
            // HEADER skips the first line; HEADER MATCH checks its names.
            if (self.copy.header_pending and info.options.header == .on) {
                self.copy.header_pending = false;
                return false;
            }
            var split_options = options;
            if (comptime @hasDecl(@TypeOf(info.options), "defaultString")) split_options.default_string = info.options.defaultString();
            var marks: [field_capacity]bool = undefined;
            const header = self.copy.header_pending;
            const capacity = if (header) field_capacity else @min(@max(info.count, 1), field_capacity);
            const split = pg_copy.splitFields(&split_options, line, scratch, fields[0..capacity], marks[0..capacity]) catch |err| {
                if (err == error.BadCopyFormat and csv) return self.copyStreamError(db, "unterminated CSV quoted field", null, line);
                return err;
            };
            const count = split.count;
            if (header) {
                self.copy.header_pending = false;
                if (count != info.count) return self.copyHeaderError(db, line, "wrong number of fields in header line: got {d}, expected {d}", .{ count, info.count });
                for (fields[0..count], 0..) |field, index| {
                    const expected = info.names[index].slice();
                    const value = field orelse return self.copyHeaderError(db, line, "column name mismatch in header line field {d}: got null value (\"{s}\"), expected \"{s}\"", .{ index + 1, options.null_string, expected });
                    if (!equal(value, expected)) return self.copyHeaderError(db, line, "column name mismatch in header line field {d}: got \"{s}\", expected \"{s}\"", .{ index + 1, value, expected });
                }
                return false;
            }
            if (comptime @hasDecl(DB, "copyRowAt") and DB.CopyAt != void) {
                const at: DB.CopyAt = .{ .line = self.copy.line_no, .text = line, .extra = split.extra, .defaults = if (split_options.default_string != null) marks[0..count] else null };
                db.copyRowAt(self.copy.sql[self.copy.sql_start..][0..self.copy.sql_len], fields[0..count], at) catch |err| {
                    if (err == error.WouldBlock) return true;
                    return err;
                };
                return false;
            }
            if (split.extra or count != info.count) return error.BadCopyFormat;
            return self.copyInsert(db, fields[0..count]);
        }

        /// A COPY data error the stream itself has, with PostgreSQL's
        /// CONTEXT ("COPY t, line N[: \"line\"]").
        fn copyStreamError(self: *Self, db: *DB, message: []const u8, hint: ?[]const u8, line: ?[]const u8) anyerror {
            if (comptime @hasDecl(DB, "copyRaise") and @hasField(CopyInfo, "table")) {
                var context: [512]u8 = undefined;
                const text = copyContextText(&context, self.copy.info.table.slice(), self.copy.line_no, line);
                const builder = db.copyRaise(error.BadCopyFormat).message("{s}", .{message}).field(.context, text);
                if (hint) |value| _ = builder.hint("{s}", .{value});
            }
            return error.BadCopyFormat;
        }

        const utf8_encoding: u8 = sql.encoding.utf8;
        const client_conversion = has_copy and @hasDecl(DB, "clientEncoding") and @hasDecl(DB, "copyRaise");

        /// A COPY's file encoding: ENCODING, else the client's.
        fn copyEncoding(self: *const Self, info: *const CopyInfo) u8 {
            if (comptime !@hasField(@TypeOf(info.options), "encoding")) return utf8_encoding;
            if (comptime @hasField(@TypeOf(info.options), "encoding_set")) if (!info.options.encoding_set) return self.client_encoding;
            return info.options.encoding;
        }

        /// The file encoding COPY TO converts to, when it does.
        fn copyTarget(self: *const Self, info: *const CopyInfo) ?u8 {
            const encoding = self.copyEncoding(info);
            return if (encoding == utf8_encoding or encoding == sql.encoding.sql_ascii) null else encoding;
        }

        /// A binary field its type's receive function refuses (22P03),
        /// with CopyFromErrorCallback's binary CONTEXT line.
        fn copyBinaryError(self: *Self, db: *DB, index: usize) anyerror {
            if (comptime @hasDecl(DB, "copyRaise") and @hasField(CopyInfo, "table") and @hasField(CopyInfo, "names")) {
                var context: [512]u8 = undefined;
                const text = std.fmt.bufPrint(&context, "COPY {s}, line {d}, column {s}", .{ self.copy.info.table.slice(), self.copy.line_no, self.copy.info.names[index].slice() }) catch "";
                _ = db.copyRaise(error.InvalidBinaryRepresentation).message("incorrect binary data format", .{}).field(.context, text);
            }
            return error.InvalidBinaryRepresentation;
        }

        /// Whether COPY converts `encoding` to the server's UTF8 itself.
        fn copyConverts(encoding: u8) bool {
            return encoding != utf8_encoding and sql.encoding.verifiable(encoding) and sql.encoding.hasConversion(encoding, utf8_encoding);
        }

        /// The line in UTF8 (CopyConvertBuf): itself when it is ASCII.
        fn copyConvertLine(self: *Self, db: *DB, encoding: u8, line: []const u8, out: []u8) ![]const u8 {
            if (plainAscii(line) and std.mem.indexOfScalar(u8, line, 0) == null) return line;
            const bad = sql.encoding.verify(encoding, line) orelse switch (sql.encoding.convert(encoding, utf8_encoding, line, out)) {
                .bytes => |result| return result,
                .failure => |failed| failed,
            };
            if (bad.kind == .capacity) return error.CopyLineCapacity;
            var context: [512]u8 = undefined;
            const text = if (comptime @hasField(CopyInfo, "table")) copyContextText(&context, self.copy.info.table.slice(), self.copy.line_no, null) else null;
            return conversionError(db, bad, line, text);
        }

        fn copyHeaderError(self: *Self, db: *DB, line: []const u8, comptime format: []const u8, args: anytype) anyerror {
            if (comptime @hasDecl(DB, "copyRaise") and @hasField(CopyInfo, "table")) {
                var context: [512]u8 = undefined;
                const text = copyContextText(&context, self.copy.info.table.slice(), self.copy.line_no, line);
                _ = db.copyRaise(error.BadCopyFormat).message(format, args).field(.context, text);
            }
            return error.BadCopyFormat;
        }

        fn copyContextText(buffer: []u8, table: []const u8, line_no: u64, line: ?[]const u8) []const u8 {
            const text = line orelse return std.fmt.bufPrint(buffer, "COPY {s}, line {d}", .{ table, line_no }) catch "";
            const cut = sql.messages.utf8Prefix(text, 100);
            return std.fmt.bufPrint(buffer, "COPY {s}, line {d}: \"{s}{s}\"", .{ table, line_no, text[0..cut], if (cut < text.len) "..." else "" }) catch "";
        }

        fn copyInsert(self: *Self, db: *DB, fields: []const ?[]const u8) !bool {
            db.copyRow(self.copy.sql[self.copy.sql_start..][0..self.copy.sql_len], fields) catch |err| {
                if (err == error.WouldBlock) return true;
                return err;
            };
            return false;
        }

        /// CopyDone: the final unterminated row, then COPY n and ReadyForQuery.
        fn copyFinish(self: *Self, db: *DB, w: *Writer) !void {
            if (!self.copy.ended and self.copy.carry_len != 0) {
                const options = self.copyOptions();
                const length = self.copy.carry_len;
                // Owned by this call either way (a parked row is the store's).
                self.copy.carry_len = 0;
                self.copy.carry_rows = false;
                // A partial binary tuple; an open CSV quote fails in csvFields.
                if (options.format == .binary) return error.BadCopyFormat;
                if (try self.copyLine(db, self.carryBytes()[0..length], false)) return error.WouldBlock;
            }
            if (self.copy.binary_header) return error.BadCopyFormat;
            const copied = try db.copyEnd();
            try self.writeNotice(db, w);
            if (comptime has_simple_batch) {
                if (self.continuingSimpleQuery() and self.simple_batch.remaining == 0) {
                    try db.finishSimpleQueryBatch(true);
                    self.simple_batch = .{};
                    self.closeIdlePortals(db);
                }
            }
            try copyCommand(w, copied);
            if (self.copy.portal) |index| {
                self.completeCopyPortal(index, copied);
            } else if (!self.continuingSimpleQuery()) try self.ready(db, w);
        }

        // ---- COPY FROM / TO 'file' ---------------------------------------

        fn copyToFile(info: *const CopyInfo) bool {
            if (comptime !@hasField(CopyInfo, "file")) return false;
            return info.direction == .to and info.file;
        }

        fn copyFromFile(info: *const CopyInfo) bool {
            if (comptime !@hasField(CopyInfo, "file")) return false;
            return info.direction == .from and info.file;
        }

        /// Closes a COPY FROM file without a report (an error, a
        /// disconnect or the end of the COPY).
        fn dropCopyFile(self: *Self) void {
            if (comptime !has_copy_files) return;
            const token = self.copy.file orelse return;
            self.copy.file = null;
            if (self.copy.file_close) |close| close(token) catch {};
            self.copy.file_close = null;
        }

        /// The frame's own run of a COPY FROM 'file': every row, then
        /// COPY n as for a statement (the caller writes ReadyForQuery). A
        /// row parked on a key wait leaves the COPY open: copyHandle
        /// resumes it (copyFileResume) and ends it as CopyDone would.
        fn copyFileStart(self: *Self, db: *DB, w: *Writer) !void {
            if (comptime !has_copy_files) unreachable;
            const parked = self.copyFileRows(db) catch |err| {
                self.copyFileAbort(db, err);
                return err;
            };
            if (parked) {
                self.copy.file_blocked = true;
                return;
            }
            const copied = self.copyFileEnd(db) catch |err| {
                if (err == error.WouldBlock) {
                    self.copy.file_blocked = true;
                    return;
                }
                self.copyFileAbort(db, err);
                return err;
            };
            self.dropCopyFile();
            self.endCopy();
            // Trigger and ON_ERROR messages precede COPY n (as copyFinish).
            try self.writeNotice(db, w);
            try copyCommand(w, copied);
            if (self.copy.portal) |index| self.completeCopyPortal(index, copied);
        }

        fn copyFileAbort(self: *Self, db: *DB, err: anyerror) void {
            self.dropCopyFile();
            self.endCopy();
            if (err != error.TransactionTimeout) db.copyFail();
        }

        /// A parked file COPY continues (copyHandle, after the parked row
        /// and the rows the carry still held).
        fn copyFileResume(self: *Self, db: *DB, w: *Writer) error{BufferTooSmall}!Reply {
            if (comptime !has_copy_files) unreachable;
            const parked = self.copyFileRows(db) catch |err| return self.copyFileError(db, w, err);
            if (parked) return .{ .blocked = true };
            self.copyFinish(db, w) catch |err| {
                if (err == error.WouldBlock) return .{ .blocked = true };
                w.at = 0;
                return self.copyFileError(db, w, err);
            };
            self.dropCopyFile();
            self.endCopy();
            return .{ .written = w.at };
        }

        fn copyFileError(self: *Self, db: *DB, w: *Writer, err: anyerror) error{BufferTooSmall}!Reply {
            const close = try self.copyError(db, w, err);
            self.endCopy();
            return .{ .written = w.at, .close = close };
        }

        /// Reads the file into the carry and inserts its complete rows
        /// until the file ends (false) or a row parks (true).
        fn copyFileRows(self: *Self, db: *DB) !bool {
            if (comptime !has_copy_files) unreachable;
            const token = self.copy.file.?;
            while (true) {
                if (self.copy.ended) {
                    // CopyReadBinaryTuple: data after the trailer (22P04).
                    if (self.copyOptions().format == .binary) {
                        var probe: [1]u8 = undefined;
                        if (self.copy.carry_len != 0 or try db.copyFileRead(token, &probe) != 0) return error.BadCopyFormat;
                    }
                    self.copy.carry_len = 0;
                    return false;
                }
                // An incomplete row fills the buffers: they grow.
                if (self.copy.carry_len == self.carryBytes().len) try self.growCopy(self.copy.carry_len + 1);
                const carry = self.carryBytes();
                const count = try db.copyFileRead(token, carry[self.copy.carry_len..]);
                if (count == 0) return false;
                self.copy.carry_len += count;
                const fed = try self.copyRows(db, carry[0..self.copy.carry_len]);
                self.shiftCarry(fed.used);
                if (fed.blocked) {
                    self.copy.carry_rows = self.copy.carry_len != 0;
                    return true;
                }
            }
        }

        /// End of a file COPY run in its own frame: the last unterminated
        /// row, then the store's end (rows copied).
        fn copyFileEnd(self: *Self, db: *DB) !usize {
            if (!self.copy.ended and self.copy.carry_len != 0) {
                const length = self.copy.carry_len;
                self.copy.carry_len = 0;
                if (self.copyOptions().format == .binary) return error.BadCopyFormat;
                if (try self.copyLine(db, self.carryBytes()[0..length], false)) {
                    // The final row parked: copyHandle finishes the COPY.
                    return error.WouldBlock;
                }
            }
            if (self.copy.binary_header) return error.BadCopyFormat;
            return db.copyEnd();
        }

        /// COPY {table | (query)} TO 'file': the rows as CopyData bodies,
        /// written in output-buffer-sized pieces (no CopyOutResponse).
        fn copyOutFile(self: *Self, db: *DB, info: *const CopyInfo, query: []const u8, w: *Writer) !usize {
            if (comptime !has_copy_files) return error.UnsupportedStatement;
            const token = try db.copyFileOpen(info.path(), true);
            var closed = false;
            defer if (!closed) db.copyFileClose(token, true) catch {};
            var copied: usize = 0;
            // The free end of the response buffer: no response is written
            // until the file is complete.
            var buffer: Writer = .{ .bytes = w.bytes[w.at..] };
            const options = optionsOf(&info.options);
            if (comptime has_result_streams and @hasDecl(DB, "nextResultBatchFor")) try self.executeRows(db, query) else try self.execute(db, query);
            if (options.format == .binary) {
                try buffer.append(pg_copy.signature);
                try buffer.u32be(0);
                try buffer.u32be(0);
            } else if (info.options.header != .off) {
                var sink: pg_copy.Sink = .{ .bytes = buffer.bytes[buffer.at..] };
                const count = self.result.column_count;
                for (0..count) |field| {
                    if (field != 0) try sink.byte(options.delimiter);
                    const name = self.result.column_names[field].slice();
                    if (options.format == .csv) try pg_copy.appendCsv(&options, name, count == 1, &sink) else try pg_copy.appendText(&options, name, &sink);
                }
                try sink.byte('\n');
                buffer.at += sink.at;
                if (self.copyTarget(info)) |encoding| try clientSpan(db, &buffer, 0, encoding);
            }
            var last = !resultStreamActive(db);
            while (true) {
                for (0..self.result.row_count) |row_index| {
                    try self.copyFileRow(db, info, self.result.row(row_index), token, &buffer);
                    copied += 1;
                }
                if (last) break;
                if (comptime has_result_streams and @hasDecl(DB, "nextResultBatchFor")) {
                    self.result.row_count = 0;
                    last = try db.nextResultBatchFor(query, &self.result, self.result.rowCapacity());
                } else unreachable;
            }
            if (comptime has_result_streams and @hasDecl(DB, "nextResultBatchFor")) {
                if (resultStreamActive(db)) try db.finishResultStream(&self.result);
            }
            if (options.format == .binary) {
                if (buffer.bytes.len - buffer.at < 2) try self.flushCopyFile(db, token, &buffer);
                try buffer.u16be(0xffff);
            }
            try self.flushCopyFile(db, token, &buffer);
            closed = true;
            try db.copyFileClose(token, false);
            return copied;
        }

        fn copyFileRow(self: *Self, db: *DB, info: *const CopyInfo, row: anytype, token: usize, buffer: *Writer) !void {
            var retried = false;
            while (true) {
                const mark = buffer.at;
                self.copyRow(db, info, row, buffer) catch |err| {
                    buffer.at = mark;
                    if (err == error.BufferTooSmall and mark != 0 and !retried) {
                        try self.flushCopyFile(db, token, buffer);
                        retried = true;
                        continue;
                    }
                    return err;
                };
                // Drop the CopyData header: the file holds the bodies.
                const body = buffer.bytes[mark + 5 .. buffer.at];
                std.mem.copyForwards(u8, buffer.bytes[mark..][0..body.len], body);
                buffer.at = mark + body.len;
                if (buffer.at >= buffer.bytes.len / 2) try self.flushCopyFile(db, token, buffer);
                return;
            }
        }

        fn flushCopyFile(self: *Self, db: *DB, token: usize, buffer: *Writer) !void {
            _ = self;
            if (buffer.at == 0) return;
            try db.copyFileWrite(token, buffer.bytes[0..buffer.at]);
            buffer.at = 0;
        }

        fn describeOnly(self: *Self, db: *DB, source: []const u8) !void {
            self.result.setColumns(0);
            self.result.row_count = 0;
            if (@hasField(DB.Result, "command")) self.result.command = .none;
            const command_source = trim(source);
            if (word(command_source, "begin") or word(command_source, "commit") or word(command_source, "rollback") or
                word(command_source, "end") or word(command_source, "abort") or word(command_source, "deallocate") or
                word(command_source, "start") or word(command_source, "copy")) return;
            try db.describe(source, &self.result);
        }

        /// Returns true when the engine should see the command as well
        /// (DEALLOCATE ALL); a name that is no protocol statement is
        /// StatementNotFound.
        fn deallocate(self: *Self, source: []const u8) !bool {
            var tokens: Tokens = .{ .source = source };
            if (!keyword(try tokens.next(), "deallocate")) return error.Syntax;
            var name = try tokens.next();
            if (keyword(name, "prepare")) name = try tokens.next();
            if (name.len == 0) return error.Syntax;
            var next = try tokens.next();
            if (equal(next, ";")) next = try tokens.next();
            if (next.len != 0) return error.Syntax;
            if (keyword(name, "all")) {
                for (self.statementSlots()) |*s| self.dropStatement(s);
                return true;
            }
            var unquoted: [64]u8 = undefined;
            if (name[0] == '"') {
                if (name.len < 2 or name[name.len - 1] != '"') return error.Syntax;
                var used: usize = 0;
                var i: usize = 1;
                while (i + 1 < name.len) : (i += 1) {
                    if (used == unquoted.len) return error.NameCapacity;
                    unquoted[used] = name[i];
                    used += 1;
                    if (name[i] == '"') {
                        if (i + 2 >= name.len or name[i + 1] != '"') return error.Syntax;
                        i += 1;
                    }
                }
                name = unquoted[0..used];
            } else if (!identifier(name)) return error.Syntax;
            self.dropStatement(try self.statement(name));
            return false;
        }
        fn statement(self: *Self, name: []const u8) !*Statement {
            if (self.findStatement(name)) |found| return found;
            self.missing.set(name[0..@min(name.len, self.missing.bytes.len)]) catch {};
            return error.StatementNotFound;
        }
        fn portal(self: *Self, name: []const u8) !*Portal {
            if (self.findPortal(name)) |found| return found;
            self.missing.set(name[0..@min(name.len, self.missing.bytes.len)]) catch {};
            return error.PortalNotFound;
        }
        /// Slot 0 is the unnamed statement. A named Bind normally reuses a
        /// checked hint; collisions or reused slots fall back to the scan.
        fn findStatement(self: *Self, name: []const u8) ?*Statement {
            const list = self.statementSlots();
            if (list.len == 0) return null;
            if (name.len == 0) return if (list[0].live) &list[0] else null;
            const hash = nameHash(name);
            const hint = &self.statement_hints[hash % self.statement_hints.len];
            if (hint.* != 0 and hint.* < list.len) {
                const stmt = &list[hint.*];
                if (stmt.live and stmt.hash == hash and equal(stmt.name.slice(), name)) return stmt;
            }
            for (list[1..], 1..) |*stmt, index| {
                if (!stmt.live or stmt.hash != hash or !equal(stmt.name.slice(), name)) continue;
                hint.* = index;
                return stmt;
            }
            return null;
        }
        fn findPortal(self: *Self, name: []const u8) ?*Portal {
            const list = self.portalSlots();
            if (list.len == 0) return null;
            if (name.len == 0) return if (list[0].live) &list[0] else null;
            const hash = nameHash(name);
            for (list[1..]) |*p| if (p.live and p.hash == hash and equal(p.name.slice(), name)) return p;
            return null;
        }
        fn statementIndex(self: *Self, s: *const Statement) usize {
            return (@intFromPtr(s) - @intFromPtr(self.statementSlots().ptr)) / @sizeOf(Statement);
        }
        fn portalIndex(self: *Self, p: *const Portal) usize {
            return (@intFromPtr(p) - @intFromPtr(self.portalSlots().ptr)) / @sizeOf(Portal);
        }

        /// Parse: the statement text and its parameter types go to the
        /// heap (U-03); unspecified types come from parse analysis (U-02).
        fn parse(self: *Self, db: *DB, r: *Reader, w: *Writer) !void {
            const name = try r.string();
            const source = try r.string();
            try self.validText(source);
            const count = try r.u16be();
            const declared = try r.take(@as(usize, count) * 4);
            try r.done();
            self.messageQuery(source, 0);
            // exec_parse_message: one raw statement at most (42601).
            {
                var statements: sql.PostgresStatements = .{ .source = source };
                var commands: usize = 0;
                while (statements.next() catch null) |_| commands += 1;
                if (commands > 1) {
                    if (comptime @hasDecl(DB, "copyRaise")) _ = db.copyRaise(error.Syntax).message("cannot insert multiple commands into a prepared statement", .{});
                    return error.Syntax;
                }
            }
            const list = self.statementSlots();
            if (list.len == 0) return self.capacityError(.statements);
            // exec_parse_message drops the old unnamed statement first.
            if (name.len == 0) {
                if (list[0].live) self.dropStatement(&list[0]);
            } else if (self.findStatement(name) != null) return error.DuplicateStatement;
            var next: Statement = .{};
            try next.name.set(name);
            var single: ?ParameterSpan = null;
            const highest = try scan(source, null, null, &single, self.parameterLimit());
            // Fewer declared types than parameters leaves the rest
            // unspecified; more declares unused ones (PostgreSQL both).
            const total = @max(@as(usize, count), highest);
            if (total > self.parameterLimit()) return self.capacityError(.parameters);
            const slot: *Statement = if (name.len == 0) &list[0] else free: {
                for (list[1..]) |*s| if (!s.live) break :free s;
                return self.capacityError(.statements);
            };
            var unknown = total > count;
            for (0..count) |index| unknown = unknown or read32(declared[4 * index ..][0..4]) == 0;
            // Inference describes into the result: a suspended portal's
            // rows move to the heap first (RB-18).
            if (unknown) try self.releaseResult(db);
            const oid_at = std.mem.alignForward(usize, source.len, 4);
            const need = oid_at + total * 4;
            // Inference keeps one type byte per parameter after the block,
            // in the free tail (never committed).
            if (!self.heapEnsure(need + if (unknown) total else 0)) return self.capacityError(.heap);
            const tail = self.heapTail();
            @memcpy(tail[0..source.len], source);
            const oids = oidView(tail[oid_at..][0 .. total * 4]);
            for (oids, 0..) |*oid, index| oid.* = if (index < count) read32(declared[4 * index ..][0..4]) else 0;
            if (unknown) {
                // check_variable_parameters: a parameter the statement never
                // names and the client left untyped has no type (42P18).
                for (oids, 1..) |oid, n| {
                    if (oid != 0 or referencesParameter(source, n)) continue;
                    if (comptime @hasDecl(DB, "copyRaise")) _ = db.copyRaise(error.IndeterminateDatatype).message("could not determine data type of parameter ${d}", .{n});
                    return error.IndeterminateDatatype;
                }
                try self.inferParameters(db, tail[0..source.len], oids, tail[need..][0..total]);
            } else if (total == 0 and self.parse_alone and self.active_portal == null) {
                // exec_parse_message analyses the statement, so PQprepare
                // fails (psql's \gdesc). A pipeline needs no analysis here:
                // the Bind or Describe behind it reports the same error.
                if (comptime @hasDecl(DB, "describeParameters")) {
                    if (analyzedStatement(source)) try db.describeParameters(source, oids, tail[need..][0..0], &self.result);
                }
            }
            // StorePreparedStatement: a named statement shares PREPARE's
            // namespace (42P05) and shows in pg_prepared_statements.
            if (comptime @hasDecl(DB, "registerStatement")) {
                if (name.len != 0) try db.registerStatement(name, tail[0..source.len], oids);
            }
            next.hash = nameHash(name);
            next.block = self.heapCommit(need, .statement, self.statementIndex(slot));
            next.len = @intCast(source.len);
            next.count = @intCast(total);
            next.single_parameter = if (total == 1) single else null;
            next.live = true;
            slot.* = next;
            try w.empty('1');
        }

        /// Parse analysis of `$n` without a client type (U-02): the
        /// engine's binder gives each the type its context implies; what
        /// stays untyped is text, as an unknown-type output is.
        fn inferParameters(self: *Self, db: *DB, source: []const u8, oids: []u32, scratch: []u8) !void {
            if (comptime @hasDecl(DB, "describeParameters")) {
                if (!utilityStatement(source)) try db.describeParameters(source, oids, scratch, &self.result);
            }
            for (oids) |*oid| if (oid.* == 0) {
                oid.* = 25;
            };
        }

        /// Bind: the statement with its values rendered as SQL literals
        /// becomes the portal's text in the heap.
        /// The statement text each Bind among the buffered frames will
        /// render (its prepared statement with the values as literals), in
        /// `scratch`, without consuming the frames or changing the session:
        /// the caller can parse it before taking the writer lock. A Bind
        /// that does not decode, or names no prepared statement yet, is
        /// skipped. The text is a guess the engine checks byte for byte
        /// (a Parse earlier in the batch may redefine the statement).
        pub fn renderBinds(self: *Self, input: []const u8, scratch: []align(4) u8, out: [][]const u8) usize {
            const saved = self.bad_parameter;
            defer self.bad_parameter = saved;
            var count: usize = 0;
            var at: usize = 0;
            var used: usize = 0;
            while (count < out.len and input.len >= at + 5) {
                const size = read32(input[at + 1 ..][0..4]);
                if (size < 4 or size > self.max_message or @as(usize, size) + 1 > input.len - at) break;
                const end = at + 1 + @as(usize, size);
                defer at = end;
                if (input[at] != 'B') continue;
                var r: Reader = .{ .bytes = input[at + 5 .. end] };
                _ = r.string() catch continue;
                const statement_name = r.string() catch continue;
                const prepared = self.findStatement(statement_name) orelse continue;
                const nf = r.u16be() catch continue;
                const parameter_formats = r.take(@as(usize, nf) * 2) catch continue;
                const parameters = r.u16be() catch continue;
                if (parameters != prepared.count or (nf > 1 and nf != parameters)) continue;
                const values_start = r.at;
                var valid = true;
                for (0..parameters) |_| {
                    const value_size = r.u32be() catch {
                        valid = false;
                        break;
                    };
                    if (value_size == 0xffffffff) continue;
                    _ = r.take(value_size) catch {
                        valid = false;
                        break;
                    };
                }
                if (!valid) continue;
                const values = r.bytes[values_start..r.at];
                const free = scratch[used..];
                if (@as(usize, parameters) * 4 > free.len) break;
                const offsets = oidView(free[0 .. @as(usize, parameters) * 4]);
                var value_at: usize = 0;
                for (offsets) |*offset| {
                    offset.* = @intCast(value_at);
                    const value_size = read32(values[value_at..][0..4]);
                    value_at += 4 + (if (value_size == 0xffffffff) 0 else value_size);
                }
                var text: Writer = .{ .bytes = free[@as(usize, parameters) * 4 ..] };
                self.renderInto(prepared, values, offsets, .{ .bytes = parameter_formats, .count = nf }, &text) catch continue;
                out[count] = free[@as(usize, parameters) * 4 ..][0..text.at];
                count += 1;
                used += std.mem.alignForward(usize, @as(usize, parameters) * 4 + text.at, 4);
            }
            return count;
        }

        fn violation(self: *Self, comptime format: []const u8, args: anytype) error{ProtocolViolation} {
            const text = std.fmt.bufPrint(&self.violation_text, format, args) catch self.violation_text[0..];
            self.violation_len = @intCast(text.len);
            return error.ProtocolViolation;
        }

        fn bind(self: *Self, db: *DB, r: *Reader, w: *Writer) !void {
            const name = try r.string();
            const statement_name = try r.string();
            const s = try self.statement(statement_name);
            const nf = try r.u16be();
            const parameter_formats = try r.take(@as(usize, nf) * 2);
            for (0..nf) |index| if (read16(parameter_formats[2 * index ..][0..2]) > 1) return error.ProtocolViolation;
            const count = try r.u16be();
            // exec_bind_message's 08P01 texts.
            if (nf > 1 and nf != count) {
                return self.violation("bind message has {d} parameter formats but {d} parameters", .{ nf, count });
            }
            if (count != s.count) {
                return self.violation("bind message supplies {d} parameters, but prepared statement \"{s}\" requires {d}", .{ count, statement_name, s.count });
            }
            const values_start = r.at;
            for (0..count) |_| {
                const size = try r.u32be();
                if (size != 0xffffffff) {
                    if (size > 0x7fffffff) return error.ProtocolViolation;
                    _ = try r.take(size);
                }
            }
            const values = r.bytes[values_start..r.at];
            const formats: ParameterFormats = .{ .bytes = parameter_formats, .count = nf };
            // Text values (and binary character values) are client text:
            // valid UTF-8 without NUL, as pg_client_to_server verifies.
            {
                const oids = self.statementOids(s);
                var at: usize = 0;
                for (0..count) |index| {
                    const size = read32(values[at..][0..4]);
                    at += 4;
                    if (size == 0xffffffff) continue;
                    const oid = oids[index];
                    if (formats.at(index) == 0 or oid == 25 or oid == 1043 or oid == 1042 or oid == 19) try self.validText(values[at..][0..size]);
                    at += size;
                }
            }
            var next: Portal = .{};
            try next.name.set(name);
            next.format_count = try r.u16be();
            if (next.format_count > next.formats.len) return error.ColumnCapacity;
            for (0..next.format_count) |index| {
                next.formats[index] = try r.u16be();
                if (next.formats[index] > 1) return error.ProtocolViolation;
            }
            try r.done();
            const list = self.portalSlots();
            if (list.len == 0) return self.capacityError(.portals);
            // CreatePortal replaces the unnamed portal (exec_bind_message).
            if (name.len == 0) {
                if (self.active_portal) |active| if (active == 0) return error.PortalBusy;
                if (list[0].live) self.dropPortal(&list[0]);
            } else if (self.findPortal(name) != null) return error.DuplicatePortal;
            const slot: *Portal = if (name.len == 0) &list[0] else free: {
                for (list[1..]) |*p| if (!p.live) break :free p;
                return self.capacityError(.portals);
            };
            var key: ?i64 = null;
            const first_oid: u32 = if (count != 0) self.statementOids(s)[0] else 0;
            var key_candidate = has_primary_key and count == 1 and integralParameter(first_oid) and s.len <= primary_key_sql_capacity;
            if (key_candidate) {
                const size = read32(values[0..4]);
                if (size != 0xffffffff) {
                    if (primaryKeyNumber(values[4..][0..size], first_oid, formats.at(0))) |number| key = number else key_candidate = false;
                }
            }
            const rendered = try self.renderPortal(s, values, formats, count);
            next.hash = nameHash(name);
            next.len = @intCast(rendered);
            if (@hasDecl(DB, "savepointLevel")) next.level = db.savepointLevel();
            const source = self.statementSource(s);
            next.shared = sharedPrefix(source, self.heapTail()[0..rendered]);
            if (comptime has_primary_key) {
                next.primary_key = if (key_candidate) .{ .len = s.len, .oid = first_oid, .key = key } else null;
                if (next.primary_key) |*bound_key| @memcpy(bound_key.sql[0..s.len], source);
            }
            next.block = self.heapCommit(rendered, .portal_sql, self.portalIndex(slot));
            next.live = true;
            slot.* = next;
            self.portal_high = @max(self.portal_high, self.portalIndex(slot) + 1);
            try w.empty('2');
        }

        /// The statement's text with `$n` replaced by each value as a SQL
        /// literal, written at the start of the heap's free space (the
        /// value offsets sit in front of it while it is built). Returns
        /// its length; 54000 when even a compacted heap cannot hold it.
        fn renderPortal(self: *Self, s: *const Statement, values: []const u8, formats: ParameterFormats, count: usize) !usize {
            var compacted = false;
            while (true) {
                const tail = self.heapTail();
                if (count * 4 <= tail.len) {
                    const offsets = oidView(tail[0 .. count * 4]);
                    var at: usize = 0;
                    for (offsets) |*offset| {
                        offset.* = @intCast(at);
                        const size = read32(values[at..][0..4]);
                        at += 4 + (if (size == 0xffffffff) 0 else size);
                    }
                    var out: Writer = .{ .bytes = tail[count * 4 ..] };
                    if (self.renderInto(s, values, offsets, formats, &out)) |_| {
                        std.mem.copyForwards(u8, tail[0..out.at], tail[count * 4 ..][0..out.at]);
                        return out.at;
                    } else |err| if (err != error.BufferTooSmall) return err;
                }
                if (compacted) return self.capacityError(.heap);
                self.heapCompact();
                compacted = true;
            }
        }

        fn renderInto(self: *Self, s: *const Statement, values: []const u8, offsets: []const u32, formats: ParameterFormats, out: *Writer) !void {
            const source = self.statementSource(s);
            const oids = self.statementOids(s);
            if (s.single_parameter) |span| {
                try out.append(source[0..span.start]);
                renderValue(T, out, values, offsets[0], oids[0], formats.at(0), source[span.end..]) catch |err| {
                    if (err == error.InvalidBinaryRepresentation or err == error.DatetimeFieldOverflow) self.bad_parameter = 1;
                    return err;
                };
                return out.append(source[span.end..]);
            }
            var tokenizer: sql.Tokenizer = .{ .source = source, .text_limit = source.len };
            var copied: usize = 0;
            while (true) {
                const token = try tokenizer.next();
                if (token.kind == .end) break;
                if (token.kind != .parameter) continue;
                const n: usize = @intCast(token.integer);
                if (n == 0 or n > offsets.len) return error.ProtocolViolation;
                try out.append(source[copied..token.start]);
                renderValue(T, out, values, offsets[n - 1], oids[n - 1], formats.at(n - 1), source[token.end..]) catch |err| {
                    if (err == error.InvalidBinaryRepresentation or err == error.DatetimeFieldOverflow) self.bad_parameter = @intCast(n);
                    return err;
                };
                copied = token.end;
            }
            try out.append(source[copied..]);
        }

        /// The suspended portal's remaining rows become DataRow messages
        /// in the heap, so another statement can use the result (RB-18).
        fn releaseResult(self: *Self, db: *DB) !void {
            const active = self.active_portal orelse return;
            const p = &self.portalSlots()[active];
            // A live database scan cannot be materialized into the protocol
            // heap. Keep the ordinary multi-portal spill path unchanged.
            if (p.streaming) return error.PortalBusy;
            var compacted = false;
            while (true) {
                var out: Writer = .{ .bytes = self.heapTail() };
                if (self.rows(db, &out, @as([]const u16, p.formats[0..p.format_count]), p.row, self.result.row_count)) |_| {
                    p.rows_block = self.heapCommit(out.at, .portal_rows, active);
                    p.rows_len = @intCast(out.at);
                    p.rows_at = 0;
                    p.row = self.result.row_count;
                    self.active_portal = null;
                    return;
                } else |err| if (err != error.BufferTooSmall) return err;
                if (compacted) return self.capacityError(.heap);
                self.heapCompact();
                compacted = true;
            }
        }

        /// Execute of a portal whose rows were moved to the heap.
        fn executeReleased(self: *Self, p: *Portal, limit: u32, w: *Writer) !void {
            const bytes = self.heap.bytes[p.rows_block.?..][0..p.rows_len];
            var sent: u32 = 0;
            while (p.rows_at < p.rows_len and (limit == 0 or sent < limit)) : (sent += 1) {
                const size = read32(bytes[p.rows_at + 1 ..][0..4]);
                try w.append(bytes[p.rows_at..][0 .. 1 + size]);
                p.rows_at += 1 + size;
            }
            if (p.rows_at < p.rows_len) return w.empty('s');
            try commandFor(w, self.portalSource(p), p.command, sent, p.affected, p.rolled_back);
            self.heapFree(p.rows_block.?);
            p.rows_block = null;
            p.complete = true;
        }

        /// A result with a row shape: any with columns, and a SELECT with an
        /// empty target list (PostgreSQL describes its zero columns).
        fn describesRows(self: *const Self) bool {
            if (self.result.column_count != 0) return true;
            if (comptime @hasField(DB.Result, "command")) return self.result.command == .select;
            return false;
        }

        fn description(self: *Self, w: *Writer, portal_value: ?*const Portal) !void {
            if (!self.describesRows()) {
                try w.empty('n');
                return;
            }
            const p = try w.begin('T');
            try w.u16be(@intCast(self.result.column_count));
            for (0..self.result.column_count) |i| {
                try w.string(self.result.column_names[i].slice());
                try w.u32be(0);
                try w.u16be(0);
                const data_type = self.result.column_types[i];
                const nominal = if (@hasDecl(DB.Result, "nominalColumnType")) self.result.nominalColumnType(i) else null;
                var typmod: i32 = if (@hasField(DB.Result, "column_typmods")) self.result.column_typmods[i] else -1;
                // A composite column (B11 wave 5): its typmod is the type's OID.
                const record_oid: ?u32 = if (data_type == .record) (if (typmod > 0) @as(u32, @intCast(typmod)) else 2249) else null;
                if (record_oid != null) typmod = -1;
                try w.u32be(if (nominal) |identity| identity.oid else record_oid orelse T.oid(data_type));
                try w.u16be(@bitCast(if (nominal) |identity| identity.len else T.length(data_type)));
                try w.u32be(@bitCast(typmod));
                if (portal_value) |v| {
                    if (v.format_count > 1 and v.format_count != self.result.column_count) return error.ProtocolViolation;
                    try w.u16be(v.format(i));
                } else try w.u16be(0);
            }
            w.end(p);
            if (self.converting()) if (try self.clientFrame(w, p, .description)) |err| return err;
        }

        fn nominalText(self: *const Self, column_index: usize, cell: anytype, session: *const T.Session, out: []u8) !?usize {
            if (comptime @hasDecl(DB.Result, "formatNominalText"))
                return self.result.formatNominalTextIn(column_index, cell, session, out) catch error.BufferTooSmall;
            return null;
        }

        fn rows(self: *Self, db: *DB, w: *Writer, formats: anytype, first: usize, end: usize) !void {
            if (self.converting()) return self.clientRows(db, w, formats, first, end);
            const session = valueSession(db);
            const stride = if (@TypeOf(formats) == []const u8) 2 else 1;
            const format_count = formats.len / stride;
            for (first..end) |row| {
                const p = try w.begin('D');
                try w.u16be(@intCast(self.result.column_count));
                for (0..self.result.column_count) |i| {
                    const format_index = if (format_count == 1) 0 else i;
                    const binary = format_count != 0 and formats[format_index * stride + stride - 1] == 1;
                    try self.dataCell(db, w, &self.result.row(row)[i], self.result.column_types[i], session, binary, i);
                }
                w.end(p);
            }
        }

        /// `rows` for a client_encoding that converts: text values, and the
        /// binary form of character types, as pq_sendcountedtext sends them.
        fn clientRows(self: *Self, db: *DB, w: *Writer, formats: anytype, first: usize, end: usize) !void {
            const session = valueSession(db);
            const stride = if (@TypeOf(formats) == []const u8) 2 else 1;
            const format_count = formats.len / stride;
            for (first..end) |row| {
                const p = try w.begin('D');
                try w.u16be(@intCast(self.result.column_count));
                for (0..self.result.column_count) |i| {
                    const format_index = if (format_count == 1) 0 else i;
                    const binary = format_count != 0 and formats[format_index * stride + stride - 1] == 1;
                    const at = w.at;
                    const cell = &self.result.row(row)[i];
                    try self.dataCell(db, w, cell, self.result.column_types[i], session, binary, i);
                    try self.clientField(db, w, at, cell, binary, session);
                }
                w.end(p);
            }
        }

        /// The field written at `at` (its length word first) in the client's
        /// encoding. A binary array or composite holding text that would
        /// have to be converted inside it is refused.
        fn clientField(self: *Self, db: *DB, w: *Writer, at: usize, cell: anytype, binary: bool, session: *const T.Session) !void {
            if (comptime !client_conversion) return;
            const start = at + 4;
            if (cell.* == .null_value) return;
            if (binary) switch (binaryText(cell)) {
                .none => return,
                .whole => {},
                .inside => {
                    const length = T.sendText(cell, session, w.bytes[w.at..]) catch |err| return outputFailure(db, session, cell, err);
                    if (plainAscii(w.bytes[w.at..][0..length])) return;
                    _ = db.copyRaise(error.UnsupportedStatement).message("binary output of an array or composite value with text outside ASCII is not supported with client_encoding {s}", .{sql.encoding_names[self.client_encoding]});
                    return error.UnsupportedStatement;
                },
            };
            try clientSpan(db, w, start, self.client_encoding);
            write32(w.bytes[at..][0..4], @intCast(w.at - start));
        }

        /// A value's output failed. TypeMismatch is the value's own error (a
        /// row whose type was altered since): it is formatted once more with
        /// the connection's report to describe it. Anything else means the
        /// text did not fit.
        noinline fn outputFailure(db: *DB, session: *const T.Session, cell: anytype, err: anyerror) error{ BufferTooSmall, TypeMismatch } {
            if (err != error.TypeMismatch) return error.BufferTooSmall;
            if (comptime @hasDecl(DB, "outputReport")) if (db.outputReport()) |report| {
                var describing = session.*;
                describing.report = report;
                var text: [DB.Result.ValueIo.format_bytes]u8 = undefined;
                _ = T.sendText(cell, &describing, &text) catch {};
            };
            return error.TypeMismatch;
        }

        /// Where a value's binary form has text: it is text (after JSONB's
        /// version byte), it holds other values' text, or nowhere.
        fn binaryText(cell: anytype) enum { none, whole, inside } {
            const name = @tagName(std.meta.activeTag(cell.*));
            for ([_][]const u8{ "text", "bpchar", "xml", "jsonb", "enum_value" }) |kind| if (equal(name, kind)) return .whole;
            for ([_][]const u8{ "array", "range", "multirange", "record", "tsvector", "tsquery" }) |kind| if (equal(name, kind)) return .inside;
            return .none;
        }

        /// The text written from `start` on, converted from UTF8 to
        /// `target` where it stands.
        fn clientSpan(db: *DB, w: *Writer, start: usize, target: u8) !void {
            if (plainAscii(w.bytes[start..w.at])) return;
            const source = try raiseTail(w, start, target);
            switch (sql.encoding.convert(utf8_encoding, target, source, w.bytes[start..])) {
                .bytes => |result| w.at = start + result.len,
                .failure => |bad| return conversionError(db, bad, source, null),
            }
        }

        /// Moves what was written from `start` on to the end of the buffer,
        /// so that its conversion can be written from `start` on: LATIN1
        /// never grows; an EUC character takes at most 3 bytes for UTF8's 2.
        fn raiseTail(w: *Writer, start: usize, target: u8) error{BufferTooSmall}![]const u8 {
            const length = w.at - start;
            if (target != sql.encoding.latin1 and w.bytes.len - w.at <= length / 2) return error.BufferTooSmall;
            const tail = w.bytes[w.bytes.len - length ..];
            if (tail.ptr != w.bytes[start..].ptr) std.mem.copyBackwards(u8, tail, w.bytes[start..w.at]);
            w.at = start;
            return tail;
        }

        /// report_invalid_encoding / report_untranslatable_char for `bytes`.
        fn conversionError(db: *DB, bad: sql.encoding.Failure, bytes: []const u8, context: ?[]const u8) anyerror {
            if (bad.kind == .capacity) return error.BufferTooSmall;
            const err: anyerror = switch (bad.kind) {
                .untranslatable => error.UntranslatableCharacter,
                .invalid => error.CharacterNotInRepertoire,
                else => error.UnsupportedStatement,
            };
            if (comptime @hasDecl(DB, "copyRaise")) {
                var list: [64]u8 = undefined;
                const names = sql.encoding_names;
                const at = @min(bad.at, bytes.len);
                const piece = sql.encoding.byteList(bytes[at..][0..@min(bad.len, bytes.len - at)], &list);
                const builder = switch (bad.kind) {
                    .untranslatable => db.copyRaise(error.UntranslatableCharacter).message("character with byte sequence {s} in encoding \"{s}\" has no equivalent in encoding \"{s}\"", .{ piece, names[bad.encoding], names[bad.target] }),
                    .invalid => db.copyRaise(error.CharacterNotInRepertoire).message("invalid byte sequence for encoding \"{s}\": {s}", .{ names[bad.encoding], piece }),
                    else => db.copyRaise(error.UnsupportedStatement).message("conversion from {s} to {s} is not supported", .{ names[bad.encoding], names[bad.target] }),
                };
                if (context) |text| _ = builder.field(.context, text);
            }
            return err;
        }

        inline fn converting(self: *const Self) bool {
            return if (comptime client_conversion) self.client_encoding != utf8_encoding else false;
        }

        fn noteClientEncoding(self: *Self, db: *DB) void {
            if (comptime client_conversion) self.client_encoding = db.clientEncoding();
        }

        const FrameText = enum {
            /// ErrorResponse and NoticeResponse: tagged strings. Reporting
            /// must not fail, so a character the client's encoding lacks
            /// becomes `?` (PostgreSQL's err_sendstring falls back to ASCII).
            message,
            /// NotificationResponse: the sender, then strings (as above: it
            /// is sent after its transaction ended).
            notification,
            /// RowDescription: each name followed by 18 bytes.
            description,
        };

        /// The strings of the frame whose length word is at `p`, converted
        /// to the client's encoding. Returns the error a name raises.
        fn clientFrame(self: *const Self, w: *Writer, p: usize, kind: FrameText) error{BufferTooSmall}!?anyerror {
            if (comptime !client_conversion) return null;
            const start = p + 4;
            if (plainAscii(w.bytes[start..w.at])) return null;
            const target = self.client_encoding;
            const body = try raiseTail(w, start, target);
            var at: usize = switch (kind) {
                .message => 0,
                .notification => 4,
                .description => 2,
            };
            shiftDown(w, body[0..at]);
            while (at < body.len) {
                const length = std.mem.indexOfScalar(u8, body[at..], 0) orelse (body.len - at);
                const text = body[at..][0..length];
                if (kind == .description) {
                    switch (sql.encoding.convert(utf8_encoding, target, text, w.bytes[w.at..])) {
                        .bytes => |result| if (result.ptr == text.ptr) shiftDown(w, text) else {
                            w.at += result.len;
                        },
                        .failure => |bad| {
                            const raised: ?anyerror = conversionError(self.current_database.?, bad, text, null);
                            return raised;
                        },
                    }
                } else {
                    var index: usize = 0;
                    while (index < text.len) {
                        const width = @min(std.unicode.utf8ByteSequenceLength(text[index]) catch 1, text.len - index);
                        var character: [4]u8 = undefined;
                        @memcpy(character[0..width], text[index..][0..width]);
                        index += width;
                        var converted: [4]u8 = undefined;
                        shiftDown(w, switch (sql.encoding.convert(utf8_encoding, target, character[0..width], &converted)) {
                            .bytes => |result| result,
                            .failure => "?",
                        });
                    }
                }
                at += length;
                const rest = @min(body.len - at, if (kind == .description) @as(usize, 19) else 1);
                shiftDown(w, body[at..][0..rest]);
                at += rest;
            }
            w.end(p);
            return null;
        }

        /// Appends bytes that may overlap what is written (from above).
        fn shiftDown(w: *Writer, bytes: []const u8) void {
            std.mem.copyForwards(u8, w.bytes[w.at..][0..bytes.len], bytes);
            w.at += bytes.len;
        }

        /// A frame's text from the client's encoding to UTF8: the body
        /// rebuilt in the COPY statement's buffer (unused outside a COPY),
        /// or `body` itself when it is ASCII or already lies there (a Query
        /// a COPY kept).
        fn fromClient(self: *Self, db: *DB, tag: u8, body: []const u8) ![]const u8 {
            if (comptime !client_conversion) return body;
            if (body.ptr == @as([*]const u8, &self.copy.sql) or plainAscii(body)) return body;
            return self.convertBody(db, tag, body) catch |err| {
                if (err != error.BufferTooSmall) return err;
                _ = db.copyRaise(error.TextCapacity).message("message of {d} bytes is too long to convert from {s} to UTF8", .{ body.len, sql.encoding_names[self.frame_encoding] });
                return error.TextCapacity;
            };
        }

        fn convertBody(self: *Self, db: *DB, tag: u8, body: []const u8) ![]const u8 {
            var r: Reader = .{ .bytes = body };
            var out: Writer = .{ .bytes = &self.copy.sql };
            switch (tag) {
                'Q', 'E' => try self.convertString(db, &r, &out),
                'P' => for (0..2) |_| try self.convertString(db, &r, &out),
                'D', 'C' => {
                    try out.byte(try r.byte());
                    try self.convertString(db, &r, &out);
                },
                'B' => {
                    try self.convertString(db, &r, &out);
                    const name_at = out.at;
                    try self.convertString(db, &r, &out);
                    // An unknown statement or a count that differs is Bind's
                    // to report.
                    const s = self.findStatement(out.bytes[name_at .. out.at - 1]);
                    const nf = try r.u16be();
                    const formats = try r.take(@as(usize, nf) * 2);
                    const count = try r.u16be();
                    try out.u16be(nf);
                    try out.append(formats);
                    try out.u16be(count);
                    if (nf <= 1 or nf == count) for (0..count) |index| {
                        const size = try r.u32be();
                        try out.u32be(size);
                        if (size == 0xffffffff) continue;
                        const value = try r.take(size);
                        const binary = nf != 0 and read16(formats[if (nf == 1) 0 else 2 * index ..][0..2]) == 1;
                        const oid: u32 = if (s) |known| (if (index < known.count) self.statementOids(known)[index] else 0) else 0;
                        if (binary and oid != 25 and oid != 1043 and oid != 1042 and oid != 19) {
                            try out.append(value);
                            continue;
                        }
                        const start = out.at;
                        try self.convertPiece(db, value, &out);
                        write32(out.bytes[start - 4 ..][0..4], @intCast(out.at - start));
                    };
                },
                else => return body,
            }
            try out.append(body[r.at..]);
            return out.bytes[0..out.at];
        }

        fn convertString(self: *Self, db: *DB, r: *Reader, out: *Writer) !void {
            try self.convertPiece(db, try r.string(), out);
            try out.byte(0);
        }

        fn convertPiece(self: *Self, db: *DB, bytes: []const u8, out: *Writer) !void {
            if (plainAscii(bytes)) return out.append(bytes);
            switch (sql.encoding.convert(self.frame_encoding, utf8_encoding, bytes, out.bytes[out.at..])) {
                .bytes => |result| out.at += result.len,
                .failure => |bad| return conversionError(db, bad, bytes, null),
            }
        }

        fn dataCell(self: *const Self, db: *DB, w: *Writer, cell: anytype, data_type: @TypeOf(@as(DB.Result, undefined).column_types[0]), session: *const T.Session, binary: bool, nominal_column: ?usize) !void {
            // When the length is known, reserve the prefix and payload
            // together and write directly into their final response offsets.
            switch (cell.*) {
                .null_value => return w.u32be(0xffffffff),
                .integer => |n| if (binary) {
                    const size = T.binaryIntegerBytes(data_type);
                    const field = try w.reserve(4 + size);
                    write32(field[0..4], @intCast(size));
                    T.writeBinaryInteger(data_type, n, field[4..]);
                    return;
                },
                .boolean => |b| {
                    const field = try w.reserve(5);
                    write32(field[0..4], 1);
                    field[4] = if (binary) @intFromBool(b) else if (b) 't' else 'f';
                    return;
                },
                .text => |*t| return w.textField(t.slice()),
                else => {},
            }
            const length = w.at;
            try w.u32be(0);
            const start = w.at;
            switch (cell.*) {
                .null_value, .boolean, .text => unreachable,
                .integer => |n| if (if (nominal_column) |i| try self.nominalText(i, cell, session, w.bytes[w.at..]) else null) |size| {
                    // regclass / regtype / regnamespace (B11 wave 6): the name.
                    w.at += size;
                } else try w.number(n),
                else => {
                    const nominal = if (binary) null else if (nominal_column) |i| try self.nominalText(i, cell, session, w.bytes[w.at..]) else null;
                    const size = nominal orelse ((if (binary) T.sendBinary(cell, data_type, session, w.bytes[w.at..]) else T.sendText(cell, session, w.bytes[w.at..])) catch |err| return outputFailure(db, session, cell, err));
                    w.at += size;
                },
            }
            write32(w.bytes[length..][0..4], @intCast(w.at - start));
        }
        fn command(self: *Self, w: *Writer, source: []const u8) !void {
            if (self.objectTag()) |tag| {
                const p = try w.begin('C');
                try w.append(tag);
                try w.byte(0);
                w.end(p);
                return;
            }
            try commandFor(w, source, self.completed(), self.result.row_count, self.result.affected_rows, self.commit_rolled_back);
        }
        /// Command tags of the catalog-object statements (B11 wave 3).
        fn objectTag(self: *const Self) ?[]const u8 {
            if (!@hasField(DB.Result, "command")) return null;
            return switch (self.result.command) {
                .create_role => "CREATE ROLE",
                .alter_role => "ALTER ROLE",
                .alter_default_privileges => "ALTER DEFAULT PRIVILEGES",
                .drop_role => "DROP ROLE",
                .grant => "GRANT",
                .revoke => "REVOKE",
                .grant_role => "GRANT ROLE",
                .revoke_role => "REVOKE ROLE",
                .create_policy => "CREATE POLICY",
                .alter_policy => "ALTER POLICY",
                .drop_policy => "DROP POLICY",
                .comment => "COMMENT",
                .create_foreign_data_wrapper => "CREATE FOREIGN DATA WRAPPER",
                .create_tablespace => "CREATE TABLESPACE",
                .drop_tablespace => "DROP TABLESPACE",
                .drop_foreign_data_wrapper => "DROP FOREIGN DATA WRAPPER",
                .create_server => "CREATE SERVER",
                .drop_server => "DROP SERVER",
                .create_publication => "CREATE PUBLICATION",
                .drop_publication => "DROP PUBLICATION",
                .create_statistics => "CREATE STATISTICS",
                .alter_statistics => "ALTER STATISTICS",
                .alter_schema => "ALTER SCHEMA",
                .alter_large_object => "ALTER LARGE OBJECT",
                .alter_view => "ALTER VIEW",
                .alter_materialized_view => "ALTER MATERIALIZED VIEW",
                .drop_owned => "DROP OWNED",
                .reassign_owned => "REASSIGN OWNED",
                .drop_statistics => "DROP STATISTICS",
                .create_extension => "CREATE EXTENSION",
                .drop_extension => "DROP EXTENSION",
                .create_domain => "CREATE DOMAIN",
                .drop_domain => "DROP DOMAIN",
                .alter_domain => "ALTER DOMAIN",
                .alter_type => "ALTER TYPE",
                .create_type => "CREATE TYPE",
                .drop_type => "DROP TYPE",
                .create_collation => "CREATE COLLATION",
                .alter_collation => "ALTER COLLATION",
                .drop_collation => "DROP COLLATION",
                .create_operator_family => "CREATE OPERATOR FAMILY",
                .alter_operator_family => "ALTER OPERATOR FAMILY",
                .drop_operator_family => "DROP OPERATOR FAMILY",
                .create_operator_class => "CREATE OPERATOR CLASS",
                .alter_operator_class => "ALTER OPERATOR CLASS",
                .drop_operator_class => "DROP OPERATOR CLASS",
                .create_text_search_parser => "CREATE TEXT SEARCH PARSER",
                .alter_text_search_parser => "ALTER TEXT SEARCH PARSER",
                .drop_text_search_parser => "DROP TEXT SEARCH PARSER",
                .create_text_search_template => "CREATE TEXT SEARCH TEMPLATE",
                .alter_text_search_template => "ALTER TEXT SEARCH TEMPLATE",
                .drop_text_search_template => "DROP TEXT SEARCH TEMPLATE",
                .create_text_search_dictionary => "CREATE TEXT SEARCH DICTIONARY",
                .alter_text_search_dictionary => "ALTER TEXT SEARCH DICTIONARY",
                .drop_text_search_dictionary => "DROP TEXT SEARCH DICTIONARY",
                .create_text_search_configuration => "CREATE TEXT SEARCH CONFIGURATION",
                .alter_text_search_configuration => "ALTER TEXT SEARCH CONFIGURATION",
                .drop_text_search_configuration => "DROP TEXT SEARCH CONFIGURATION",
                .create_conversion => "CREATE CONVERSION",
                .alter_conversion => "ALTER CONVERSION",
                .drop_conversion => "DROP CONVERSION",
                .create_language => "CREATE LANGUAGE",
                .alter_language => "ALTER LANGUAGE",
                .alter_trigger => "ALTER TRIGGER",
                .create_aggregate => "CREATE AGGREGATE",
                .drop_aggregate => "DROP AGGREGATE",
                .alter_aggregate => "ALTER AGGREGATE",
                .create_operator => "CREATE OPERATOR",
                .drop_operator => "DROP OPERATOR",
                .alter_operator => "ALTER OPERATOR",
                .drop_language => "DROP LANGUAGE",
                .drop_database => "DROP DATABASE",
                .alter_database => "ALTER DATABASE",
        .drop_access_method => "DROP ACCESS METHOD",
                .create_access_method => "CREATE ACCESS METHOD",
                .create_event_trigger => "CREATE EVENT TRIGGER",
                .alter_foreign_data_wrapper => "ALTER FOREIGN DATA WRAPPER",
                .alter_server => "ALTER SERVER",
                .alter_publication => "ALTER PUBLICATION",
                .create_user_mapping => "CREATE USER MAPPING",
                .alter_user_mapping => "ALTER USER MAPPING",
                .drop_user_mapping => "DROP USER MAPPING",
                .create_subscription => "CREATE SUBSCRIPTION",
                .alter_subscription => "ALTER SUBSCRIPTION",
                .drop_subscription => "DROP SUBSCRIPTION",
                .create_transform => "CREATE TRANSFORM",
                .drop_transform => "DROP TRANSFORM",
                .drop_foreign_table => "DROP FOREIGN TABLE",
                .create_foreign_table => "CREATE FOREIGN TABLE",
                .alter_foreign_table => "ALTER FOREIGN TABLE",
                .load => "LOAD",
                .alter_event_trigger => "ALTER EVENT TRIGGER",
                .drop_event_trigger => "DROP EVENT TRIGGER",
                else => null,
            };
        }
        /// The engine's own command tag for the last statement, when it has one.
        fn completed(self: *const Self) []const u8 {
            if (!@hasField(DB.Result, "command")) return "";
            const create_query_data = if (comptime @hasField(DB.Result, "create_query_data")) self.result.create_query_data else false;
            return switch (self.result.command) {
                .select => "select",
                .insert => "insert",
                .update => "update",
                .delete => "delete",
                .merge => "merge",
                .explain => "EXPLAIN",
                .create_table => "create",
                .create_table_as => if (create_query_data) "select_created" else "CREATE TABLE AS",
                .create_materialized_view => if (create_query_data) "select_created" else "CREATE MATERIALIZED VIEW",
                .refresh_materialized_view => "REFRESH MATERIALIZED VIEW",
                .create_index => "CREATE INDEX",
                .create_view => "CREATE VIEW",
                .drop_view => "DROP VIEW",
                .drop_materialized_view => "DROP MATERIALIZED VIEW",
                .drop_table => "drop",
                .drop_index => "DROP INDEX",
                .create_sequence => "create_sequence",
                .drop_sequence => "drop_sequence",
                .truncate => "truncate",
                .vacuum => "VACUUM",
                .analyze => "ANALYZE",
                .reindex => "REINDEX",
                .cluster => "CLUSTER",
                .checkpoint => "CHECKPOINT",
                .alter_table => "alter_table",
                .alter_sequence => "alter_sequence",
                .create_schema => "create_schema",
                .drop_schema => "drop_schema",
                .begin => "begin",
                .commit => "commit",
                .rollback => "rollback",
                .savepoint => "savepoint",
                .release => "release",
                .set => "set",
                .set_constraints => "SET CONSTRAINTS",
                .show => "show",
                .reset => "reset",
                .lock_table => "lock_table",
                .declare_cursor => "declare_cursor",
                .fetch => "fetch",
                .move => "move",
                .close_cursor => "close_cursor",
                .prepare => "prepare",
                .prepare_transaction => "PREPARE TRANSACTION",
                .commit_prepared => "COMMIT PREPARED",
                .rollback_prepared => "ROLLBACK PREPARED",
                .deallocate => "deallocate",
                .listen => "listen",
                .notify => "notify",
                .unlisten => "unlisten",
                .create_function => "CREATE FUNCTION",
                .drop_function => "DROP FUNCTION",
                .create_procedure => "CREATE PROCEDURE",
                .drop_procedure => "DROP PROCEDURE",
                .alter_function => "ALTER FUNCTION",
                .alter_procedure => "ALTER PROCEDURE",
                .call => "CALL",
                .do_block => "DO",
                .create_trigger => "CREATE TRIGGER",
                .drop_trigger => "DROP TRIGGER",
                .create_rule => "CREATE RULE",
                .drop_rule => "DROP RULE",
                .alter_rule => "ALTER RULE",
                .create_cast => "CREATE CAST",
                .drop_cast => "DROP CAST",
                .alter_type => "ALTER TYPE",
                else => wireCommand(self.result.command),
            };
        }

        /// Command tags added after the table above (B12 wave 7).
        fn wireCommand(tag: anytype) []const u8 {
            if (comptime !@hasField(@TypeOf(tag), "discard_all")) return "";
            return switch (tag) {
                .discard_all => "DISCARD ALL",
                .discard_temp => "DISCARD TEMP",
                .discard_plans => "DISCARD PLANS",
                .discard_sequences => "DISCARD SEQUENCES",
                else => "",
            };
        }

        /// DISCARD ALL drops the session's protocol-level prepared
        /// statements and portals too (DropAllPreparedStatements,
        /// PortalHashTableDeleteAll), except the portal running it.
        fn discardProtocolState(self: *Self, running: ?*const Portal) void {
            if (comptime !@hasField(DB.Result, "command")) return;
            if (comptime !@hasField(@TypeOf(self.result.command), "discard_all")) return;
            if (self.result.command != .discard_all) return;
            for (self.statementSlots()) |*s| self.dropStatement(s);
            for (self.portalSlots()) |*p| if (running == null or p != running.?) {
                self.dropPortal(p);
            };
        }
        fn isCommand(completed_command: []const u8, source: []const u8, wanted: []const u8) bool {
            return if (completed_command.len != 0) equal(completed_command, wanted) else word(source, wanted);
        }
        fn commandFor(w: *Writer, source: []const u8, completed_command: []const u8, row_count: usize, affected: usize, rolled_back: bool) !void {
            const p = try w.begin('C');
            if (equal(completed_command, "lock_table")) {
                try w.append("LOCK TABLE");
            } else if (equal(completed_command, "declare_cursor")) {
                try w.append("DECLARE CURSOR");
            } else if (equal(completed_command, "fetch")) {
                try w.append("FETCH ");
                try w.number(@intCast(row_count));
            } else if (equal(completed_command, "move")) {
                try w.append("MOVE ");
                try w.number(@intCast(affected));
            } else if (equal(completed_command, "close_cursor")) {
                try w.append(if (deallocateAll(source)) "CLOSE CURSOR ALL" else "CLOSE CURSOR");
            } else if (equal(completed_command, "prepare")) {
                try w.append("PREPARE");
            } else if (equal(completed_command, "deallocate")) {
                try w.append(if (deallocateAll(source)) "DEALLOCATE ALL" else "DEALLOCATE");
            } else if (equal(completed_command, "listen")) {
                try w.append("LISTEN");
            } else if (equal(completed_command, "notify")) {
                try w.append("NOTIFY");
            } else if (equal(completed_command, "unlisten")) {
                try w.append("UNLISTEN");
            } else if (completed_command.len != 0 and completed_command[0] >= 'A' and completed_command[0] <= 'Z') {
                try w.append(completed_command);
            } else if (equal(completed_command, "create_sequence")) {
                try w.append("CREATE SEQUENCE");
            } else if (equal(completed_command, "drop_sequence")) {
                try w.append("DROP SEQUENCE");
            } else if (equal(completed_command, "truncate")) {
                try w.append("TRUNCATE TABLE");
            } else if (equal(completed_command, "alter_table")) {
                try w.append("ALTER TABLE");
            } else if (equal(completed_command, "alter_sequence")) {
                try w.append("ALTER SEQUENCE");
            } else if (equal(completed_command, "create_schema")) {
                try w.append("CREATE SCHEMA");
            } else if (equal(completed_command, "drop_schema")) {
                try w.append("DROP SCHEMA");
            } else if (equal(completed_command, "select_created")) {
                try w.append("SELECT ");
                try w.number(@intCast(affected));
            } else if (isCommand(completed_command, source, "select")) {
                try w.append("SELECT ");
                try w.number(@intCast(row_count));
            } else if (isCommand(completed_command, source, "insert")) {
                try w.append("INSERT 0 ");
                try w.number(@intCast(affected));
            } else if (isCommand(completed_command, source, "update")) {
                try w.append("UPDATE ");
                try w.number(@intCast(affected));
            } else if (isCommand(completed_command, source, "delete")) {
                try w.append("DELETE ");
                try w.number(@intCast(affected));
            } else if (equal(completed_command, "merge")) {
                try w.append("MERGE ");
                try w.number(@intCast(affected));
            } else if (isCommand(completed_command, source, "create")) try w.append("CREATE TABLE") else if (isCommand(completed_command, source, "drop")) try w.append("DROP TABLE") else if (equal(completed_command, "savepoint")) try w.append("SAVEPOINT") else if (equal(completed_command, "release")) try w.append("RELEASE") else if (equal(completed_command, "show")) try w.append("SHOW") else if (equal(completed_command, "reset")) try w.append("RESET") else if (equal(completed_command, "set")) try w.append("SET") else if (equal(completed_command, "begin")) try w.append(if (word(source, "start")) "START TRANSACTION" else "BEGIN") else if (equal(completed_command, "commit")) try w.append(if (rolled_back) "ROLLBACK" else "COMMIT") else if (equal(completed_command, "rollback")) try w.append("ROLLBACK") else if (word(source, "begin")) try w.append("BEGIN") else if (word(source, "start")) try w.append("START TRANSACTION") else if (word(source, "commit") or word(source, "end")) try w.append(if (rolled_back) "ROLLBACK" else "COMMIT") else if (word(source, "rollback") or word(source, "abort")) try w.append("ROLLBACK") else if (word(source, "set")) try w.append("SET") else if (word(source, "deallocate")) try w.append("DEALLOCATE") else try w.append("OK");
            try w.byte(0);
            w.end(p);
        }
    };
}

/// The PostgreSQL release whose behaviour this wire implements (U-42).
pub const server_version = "18.7";

/// The newest protocol minor version (3.0); NegotiateProtocolVersion tells
/// a client that asked for more, or sent `_pq_.` options, what is spoken.
fn negotiateProtocol(minor: u16, payload: []const u8, w: *Writer) !void {
    var options: StartupParameters = .{ .reader = .{ .bytes = payload } };
    var unknown: u32 = 0;
    while (try options.next()) |param| {
        if (std.mem.startsWith(u8, param.key, "_pq_.")) unknown += 1;
    }
    if (minor == 0 and unknown == 0) return;
    // PostgreSQL 18 sends the whole version it speaks (3.0 = 196608).
    const p = try w.begin('v');
    try w.u32be(startup_version);
    try w.u32be(unknown);
    options = .{ .reader = .{ .bytes = payload } };
    while (try options.next()) |param| {
        if (std.mem.startsWith(u8, param.key, "_pq_.")) try w.string(param.key);
    }
    w.end(p);
}

/// client_encoding values a startup packet may carry (U-04): UTF8 under
/// any PostgreSQL spelling (`utf-8`, `'UTF8'`, `unicode` ...) and
/// SQL_ASCII, and the encodings this server converts, after clean_encoding_name (letters and digits, any case).
pub fn clientEncodingAccepted(value: []const u8) bool {
    var cleaned: [16]u8 = undefined;
    var length: usize = 0;
    for (value) |byte| {
        const folded = lower(byte);
        if (!((folded >= 'a' and folded <= 'z') or (folded >= '0' and folded <= '9'))) continue;
        if (length == cleaned.len) return false;
        cleaned[length] = folded;
        length += 1;
    }
    const name = cleaned[0..length];
    for ([_][]const u8{ "utf8", "unicode", "sqlascii", "latin1", "iso88591", "eucjp", "euckr" }) |known| if (equal(name, known)) return true;
    return false;
}

fn plainAscii(bytes: []const u8) bool {
    var high: u8 = 0;
    for (bytes) |byte| high |= byte;
    return high < 0x80;
}

/// Startup refusals without a store description.
fn startupMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedEncoding => "conversion between the requested client_encoding and UTF8 is not supported",
        error.UserRequired => "no PostgreSQL user name specified in startup packet",
        else => diagnosticMessage(err),
    };
}

fn deallocateAll(source: []const u8) bool {
    const text = trim(source);
    return text.len >= 3 and keyword(text[text.len - 3 ..], "all") and (text.len == 3 or text[text.len - 4] == ' ' or text[text.len - 4] == '\t' or text[text.len - 4] == '\n');
}

fn parameter(w: *Writer, key: []const u8, value: []const u8) !void {
    const p = try w.begin('S');
    try w.string(key);
    try w.string(value);
    w.end(p);
}
/// The SQLSTATE of a failed statement: a PL/pgSQL RAISE of a code the
/// engine has no error for keeps its own (B11 wave 6, routines lane).
fn errorState(db: anytype, err: anyerror, buffer: *[5]u8) []const u8 {
    if (err == error.RaisedCondition) if (comptime @hasDecl(@TypeOf(db.*), "raisedState")) {
        buffer.* = db.raisedState();
        return buffer;
    };
    return sqlstate(err);
}

fn failure(w: *Writer, state: []const u8, message: []const u8) !void {
    return diagnostic(w, 'E', "ERROR", state, message);
}

fn optionalField(w: *Writer, tag: u8, value: []const u8) !void {
    if (value.len == 0) return;
    try w.byte(tag);
    try w.string(value);
}

/// Bytes `a` and `b` share from their start.
fn sharedPrefix(a: []const u8, b: []const u8) usize {
    var at: usize = 0;
    while (at < a.len and at < b.len and a[at] == b[at]) at += 1;
    return at;
}

fn diagnostic(w: *Writer, tag: u8, severity: []const u8, state: []const u8, message: []const u8) !void {
    const p = try w.begin(tag);
    try w.byte('S');
    try w.string(severity);
    try w.byte('V');
    try w.string(severity);
    try w.byte('C');
    try w.string(state);
    try w.byte('M');
    try w.string(message);
    try w.byte(0);
    w.end(p);
}
/// CheckMyDatabase without CONNECT: FATAL 42501 with PostgreSQL's text.
fn connectDenied(w: *Writer, database: []const u8) !void {
    const p = try w.begin('E');
    for ([_][]const u8{ "SFATAL", "VFATAL", "C42501" }) |item| {
        try w.byte(item[0]);
        try w.string(item[1..]);
    }
    try w.byte('M');
    var message: [128]u8 = undefined;
    try w.string(std.fmt.bufPrint(&message, "permission denied for database \"{s}\"", .{database[0..@min(database.len, 64)]}) catch "permission denied for database");
    try w.byte('D');
    try w.string("User does not have CONNECT privilege.");
    try w.byte(0);
    w.end(p);
}

/// InitializeSessionUserId's refusals of an authenticated role.
/// CheckMyDatabase's refusals that name the database.
fn databaseRefusal(err: anyerror) bool {
    return err == error.DatabaseConnectionsDisabled or err == error.TooManyConnectionsForDatabase;
}

fn roleRefused(w: *Writer, err: anyerror, role: []const u8) !void {
    var message: [160]u8 = undefined;
    const name = role[0..@min(role.len, 64)];
    if (err == error.DatabaseConnectionsDisabled) {
        return fatal(w, "55000", std.fmt.bufPrint(&message, "database \"{s}\" is not currently accepting connections", .{name}) catch "database is not currently accepting connections");
    }
    if (err == error.TooManyConnectionsForDatabase) {
        return fatal(w, "53300", std.fmt.bufPrint(&message, "too many connections for database \"{s}\"", .{name}) catch "too many connections for database");
    }
    if (err == error.RoleCannotLogin) {
        return fatal(w, "28000", std.fmt.bufPrint(&message, "role \"{s}\" is not permitted to log in", .{name}) catch "role is not permitted to log in");
    }
    return fatal(w, "53300", std.fmt.bufPrint(&message, "too many connections for role \"{s}\"", .{name}) catch "too many connections for role");
}

fn authenticationFailure(w: *Writer) !void {
    return fatal(w, "28P01", "password authentication failed");
}

pub fn connectionLimitError(output: []u8) error{BufferTooSmall}!usize {
    var writer: Writer = .{ .bytes = output };
    try fatal(&writer, "53300", "too many connections");
    return writer.at;
}
pub fn memoryLimitError(output: []u8) error{BufferTooSmall}!usize {
    var writer: Writer = .{ .bytes = output };
    try fatal(&writer, "53200", "database memory budget exhausted");
    return writer.at;
}

/// PostgreSQL terminates the session after sending this fatal response.
pub fn idleTransactionTimeoutError(output: []u8) error{BufferTooSmall}!usize {
    var writer: Writer = .{ .bytes = output };
    try fatal(&writer, "25P03", "terminating connection due to idle-in-transaction timeout");
    return writer.at;
}

/// The login did not complete within the server's authentication time limit:
/// the words and SQLSTATE of PostgreSQL's authentication_timeout. PostgreSQL
/// writes them to its log only and closes the connection without a message;
/// a server that sends them tells the client why. FATAL: close afterwards.
pub fn authenticationTimeoutError(output: []u8) error{BufferTooSmall}!usize {
    var writer: Writer = .{ .bytes = output };
    try fatal(&writer, "57014", "canceling authentication due to timeout");
    return writer.at;
}

/// PostgreSQL's idle_session_timeout. FATAL: close afterwards.
pub fn idleSessionTimeoutError(output: []u8) error{BufferTooSmall}!usize {
    var writer: Writer = .{ .bytes = output };
    try fatal(&writer, "57P05", "terminating connection due to idle-session timeout");
    return writer.at;
}

pub fn transactionTimeoutError(output: []u8) error{BufferTooSmall}!usize {
    var writer: Writer = .{ .bytes = output };
    try transactionTimeoutFatal(&writer);
    return writer.at;
}

fn transactionTimeoutFatal(writer: *Writer) error{BufferTooSmall}!void {
    try fatal(writer, "25P04", "terminating connection due to transaction timeout");
}

fn fatal(w: *Writer, state: []const u8, message: []const u8) !void {
    return diagnostic(w, 'E', "FATAL", state, message);
}
fn sqlstate(err: anyerror) []const u8 {
    return knownSqlstate(err) orelse "54000";
}

fn diagnosticMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.RestrictedNonSystemView => "access to non-system view is restricted",
        error.RestrictedNonSystemForeignTable => "access to non-system foreign table is restricted",
        else => fixedMessage(@errorName(err)) orelse defaultMessage(@errorName(err)) orelse @errorName(err),
    };
}

/// The message of an engine error no raise site described (B12 wave 7,
/// RB-33 / LIM-39): PostgreSQL's generic text for the condition, and for a
/// program limit the server capacity (Config field) it hit, never the
/// engine's error name.
fn defaultMessage(name: []const u8) ?[]const u8 {
    const texts = [_][2][]const u8{
        .{ "TableCapacity", "too many relations for this server (capacity \"tables\")" },
        .{ "ColumnCapacity", "too many columns or arguments for this server (capacity \"columns\")" },
        .{ "RowCapacity", "too many rows for this server (capacity \"rows_per_table\")" },
        .{ "NameCapacity", "name is too long for this server (capacity \"name_bytes\")" },
        .{ "TextCapacity", "value is too long for this server (capacity \"text_bytes\")" },
        .{ "PredicateCapacity", "too many predicates for this server (capacity \"predicates\")" },
        .{ "VersionCapacity", "out of row versions for this table (capacity \"versions_per_table\")" },
        .{ "TransactionLogCapacity", "transaction is too large for this server's change record" },
        .{ "TransactionCapacity", "too many concurrent transactions for this server (capacity \"transactions\")" },
        .{ "WriteSetCapacity", "transaction writes too many rows for this server (capacity \"tx_writes\")" },
        .{ "LockCapacity", "out of lock slots for this server (capacity \"row_locks\" or \"advisory_locks\")" },
        .{ "CatalogCapacity", "out of catalog slots for this server (capacity \"catalog_objects\")" },
        .{ "SavepointCapacity", "too many savepoints for this server (capacity \"savepoints\")" },
        .{ "NumericCapacity", "numeric value has too many digits for this server (capacity \"numeric_digits\")" },
        .{ "WorkspaceCapacity", "statement needs more working rows than this server provides (capacity \"work_rows\" or \"result_rows\")" },
        .{ "QueryWorkLimit", "statement exceeded this server's query work limit" },
        .{ "CopyLineCapacity", "COPY row is longer than this server's COPY line buffers (capacity \"copy_line_bytes\")" },
        .{ "CopyLineMemory", "out of memory for a COPY row of this length (the memory budget)" },
        .{ "IndexCapacity", "out of index entries for this server (capacity \"index_entries\")" },
        .{ "SessionCapacity", "out of session slots for this server" },
        .{ "StatementCapacity", "statement is too long for this server" },
        .{ "TimeZoneCapacity", "out of time zone cache entries for this server" },
        .{ "StatementTooComplex", "statement is too complex for this server (capacity \"expr_nodes\" or \"expr_depth\")" },
        .{ "ProgramLimitExceeded", "program limit exceeded" },
        .{ "UnsupportedStatement", "feature not supported" },
        .{ "TableExists", "relation already exists" },
        .{ "TableNotFound", "relation does not exist" },
        .{ "ColumnNotFound", "column does not exist" },
        .{ "DuplicateColumn", "column specified more than once" },
        .{ "TypeMismatch", "datatype mismatch" },
        .{ "NotNullViolation", "null value violates not-null constraint" },
        .{ "PrimaryKeyViolation", "duplicate key value violates unique constraint" },
        .{ "UnsupportedLogVersion", "unsupported change record version" },
        .{ "InvalidChangeRecord", "invalid change record" },
        .{ "ChangeRecordConflict", "change record does not apply to this database" },
        .{ "UndefinedFunction", "function does not exist" },
        .{ "AmbiguousFunction", "function is not unique" },
        .{ "CannotCoerce", "cannot cast type" },
        .{ "InvalidTextRepresentation", "invalid input syntax" },
        .{ "InvalidName", "invalid name syntax" },
        .{ "InvalidArgumentForPowerFunction", "invalid argument for power function" },
        .{ "InvalidEscapeSequence", "invalid escape sequence" },
        .{ "CharacterNotInRepertoire", "invalid byte sequence for encoding \"UTF8\"" },
        .{ "SubstringError", "negative substring length not allowed" },
        .{ "InvalidArgumentForLogarithm", "invalid argument for logarithm" },
        .{ "UndefinedParameter", "there is no parameter" },
        .{ "InvalidColumnReference", "invalid column reference" },
        .{ "LockNotAvailable", "could not obtain lock" },
        .{ "TransactionTimeout", "terminating connection due to transaction timeout" },
        .{ "SavepointNotFound", "savepoint does not exist" },
        .{ "ReadOnlyTransaction", "cannot execute statement in a read-only transaction" },
        .{ "UndefinedSetting", "unrecognized configuration parameter" },
        .{ "UndefinedFile", "could not open file: no such file or directory" },
        .{ "FileAccessFailure", "could not access file" },
        .{ "InvalidSettingValue", "invalid value for parameter" },
        .{ "NumericValueOutOfRange", "value out of range" },
        .{ "InvalidParameterValue", "invalid parameter value" },
        .{ "InvalidDatetimeFormat", "invalid input syntax for type date or time" },
        .{ "DatetimeFieldOverflow", "date/time field value out of range" },
        .{ "IntervalFieldOverflow", "interval field value out of range" },
        .{ "UntranslatableCharacter", "character has no equivalent in the target encoding" },
        .{ "ClockUnavailable", "the system clock is unavailable" },
        .{ "GroupingError", "column must appear in the GROUP BY clause or be used in an aggregate function" },
        .{ "WindowingError", "window functions are not allowed here" },
        .{ "InvalidWindowFrameOffset", "frame offset must not be negative" },
        .{ "InvalidArgumentForNtile", "argument of ntile must be greater than zero" },
        .{ "InvalidArgumentForNthValue", "argument of nth_value must be greater than zero" },
        .{ "NullWindowFrameOffset", "frame offset must not be null" },
        .{ "AmbiguousColumn", "column reference is ambiguous" },
        .{ "CardinalityViolation", "more than one row returned by a subquery used as an expression" },
        .{ "InvalidRowCountInLimit", "LIMIT must not be negative" },
        .{ "InvalidRowCountInResultOffset", "OFFSET must not be negative" },
        .{ "GeneratedAlways", "cannot insert a non-DEFAULT value into a generated column" },
        .{ "InvalidObjectDefinition", "invalid object definition" },
        .{ "SequenceLimit", "nextval: reached the bound of the sequence" },
        .{ "SequenceNotReady", "currval of sequence is not yet defined in this session" },
        .{ "WrongObjectType", "wrong object type" },
        .{ "DependentObjects", "cannot drop the object because other objects depend on it" },
        .{ "UndefinedObject", "object does not exist" },
        .{ "BadCopyFormat", "invalid COPY data" },
        .{ "InvalidBinaryRepresentation", "invalid binary representation" },
        .{ "StringDataRightTruncation", "value too long for type character varying" },
        .{ "InvalidTimeZoneDisplacement", "time zone displacement out of range" },
        .{ "StringDataLengthMismatch", "string length mismatch" },
        .{ "CheckViolation", "new row violates check constraint" },
        .{ "DuplicateObject", "object already exists" },
        .{ "InvalidTableDefinition", "invalid table definition" },
        .{ "UndefinedSchema", "schema does not exist" },
        .{ "DuplicateSchema", "schema already exists" },
        .{ "IndeterminateDatatype", "could not determine data type of parameter" },
        .{ "ArraySubscriptError", "array subscript out of range" },
        .{ "DataException", "data exception" },
        .{ "InvalidXmlContent", "invalid XML content" },
        .{ "InvalidXmlDocument", "invalid XML document" },
        .{ "NotAnXmlDocument", "not an XML document" },
        .{ "ForeignKeyViolation", "insert or update violates foreign key constraint" },
        .{ "ExclusionViolation", "conflicting key value violates exclusion constraint" },
        .{ "InvalidForeignKey", "invalid foreign key" },
        .{ "ObjectNotInPrerequisiteState", "object not in prerequisite state" },
        .{ "InvalidTablesampleArgument", "invalid TABLESAMPLE argument" },
        .{ "InvalidTablesampleRepeat", "TABLESAMPLE REPEATABLE parameter cannot be null" },
        .{ "StatementNotFound", "prepared statement does not exist" },
        .{ "PortalNotFound", "cursor does not exist" },
        .{ "DuplicateStatement", "prepared statement already exists" },
        .{ "DuplicatePortal", "cursor already exists" },
        .{ "DuplicateFunction", "function already exists with same argument types" },
        .{ "InvalidFunctionDefinition", "invalid function definition" },
        .{ "RaiseException", "raise exception" },
        .{ "NullValueNotAllowed", "null value not allowed" },
        .{ "ErrorInAssignment", "error in assignment" },
        .{ "SqlJsonArrayNotFound", "SQL/JSON array not found" },
        .{ "SqlJsonMemberNotFound", "SQL/JSON member not found" },
        .{ "SqlJsonObjectNotFound", "SQL/JSON object not found" },
        .{ "InvalidSqlJsonSubscript", "jsonpath array subscript is out of bounds" },
        .{ "SingletonSqlJsonItemRequired", "JSON path expression must return a single item" },
        .{ "NonNumericSqlJsonItem", "jsonpath item is not numeric" },
        .{ "SqlJsonNumberNotFound", "SQL/JSON number not found" },
        .{ "SqlJsonScalarRequired", "SQL/JSON scalar required" },
        .{ "SqlJsonItemCannotBeCast", "SQL/JSON item cannot be cast to the target type" },
        .{ "MoreThanOneSqlJsonItem", "JSON path expression returned more than one item" },
        .{ "NoSqlJsonItem", "no SQL/JSON item" },
        .{ "InsufficientPrivilege", "permission denied" },
        .{ "ReservedName", "reserved name" },
        .{ "ObjectInUse", "object is in use" },
        .{ "InvalidGrantOperation", "invalid grant operation" },
        .{ "CollationMismatch", "collation mismatch between implicit collations" },
        .{ "InvalidRegularExpression", "invalid regular expression" },
        .{ "InvalidEscapeCharacterUse", "invalid escape string" },
        .{ "StackedDiagnosticsAccessedWithoutActiveHandler", "GET STACKED DIAGNOSTICS cannot be used outside an exception handler" },
        .{ "InvalidTransactionTermination", "invalid transaction termination" },
        .{ "InvalidXmlProcessingInstruction", "invalid XML processing instruction" },
        .{ "InvalidXmlComment", "invalid XML comment" },
        .{ "TriggeredDataChangeViolation", "tuple to be updated was already modified by an operation triggered by the current command" },
        .{ "WithCheckOptionViolation", "new row violates check option for view" },
        .{ "RestrictViolation", "update or delete violates foreign key constraint" },
        .{ "DuplicateJsonObjectKeyValue", "duplicate JSON object key value" },
        .{ "ZeroLengthCharacterString", "zero-length delimited identifier" },
        .{ "InvalidCursorState", "invalid cursor state" },
        .{ "InvalidArgumentForXquery", "invalid XPath expression" },
        .{ "InternalError", "internal error" },
        .{ "InvalidColumnDefinition", "invalid column definition" },
        .{ "InvalidSchemaDefinition", "invalid schema definition" },
        .{ "InvalidArgumentForWidthBucket", "invalid argument for width_bucket" },
        .{ "DuplicateAlias", "table name specified more than once" },
        .{ "InvalidArgumentForSqlJsonDatetimeFunction", "invalid argument for SQL/JSON datetime function" },
        .{ "IndeterminateCollation", "could not determine which collation to use" },
        .{ "DatabaseNotFound", "database does not exist" },
        .{ "AmbiguousAlias", "table reference is ambiguous" },
        .{ "UnsafeNewEnumValueUsage", "unsafe use of new value of enum type" },
        .{ "InvalidCursorDefinition", "cannot open query as cursor" },
        .{ "UnreplayableValue", "value cannot be written to the change log: replay would reject it" },
        .{ "InvalidRecursion", "invalid recursion" },
    };
    for (texts) |entry| if (equal(entry[0], name)) return entry[1];
    return null;
}

/// PostgreSQL's primary message for engine errors that always read the
/// same (messages lane, B11 wave 6); raise sites describe the others.
fn fixedMessage(name: []const u8) ?[]const u8 {
    const texts = [_][2][]const u8{
        .{ "TransactionFailed", "current transaction is aborted, commands ignored until end of transaction block" },
        .{ "DivisionByZero", "division by zero" },
        .{ "Syntax", "syntax error" },
        .{ "IntegerOverflow", "integer out of range" },
        .{ "SerializationFailure", "could not serialize access due to concurrent update" },
        .{ "DeadlockDetected", "deadlock detected" },
        .{ "QueryCanceled", "canceling statement due to user request" },
        .{ "NoDataFound", "query returned no rows" },
        .{ "TooManyRows", "query returned more than one row" },
        .{ "AssertFailure", "assertion failed" },
        .{ "CaseNotFound", "case not found" },
        .{ "FunctionExecutedNoReturn", "control reached end of function without RETURN" },
        .{ "StackDepthExceeded", "stack depth limit exceeded" },
        .{ "NoActiveTransaction", "there is no transaction in progress" },
        .{ "ActiveSqlTransaction", "there is already a transaction in progress" },
        .{ "ProtocolViolation", "protocol violation" },
        // Value-heap lane (B12 wave 7): out-of-line value memory is full.
        .{ "ValueHeapCapacity", "out of memory" },
    };
    for (texts) |entry| if (equal(entry[0], name)) return entry[1];
    return null;
}

/// SQLSTATE for every engine, store and protocol error this codec knows;
/// null means the error would fall back to 54000 (program_limit_exceeded).
pub fn knownSqlstate(err: anyerror) ?[]const u8 {
    const name = @errorName(err);
    if (equal(name, "TransactionTimeout")) return "25P04";
    if (equal(name, "DatabaseNotFound")) return "3D000";
    if (equal(name, "DuplicateDatabase")) return "42P04";
    if (equal(name, "InvalidDatabaseName")) return "42602";
    if (equal(name, "DatabaseBusy")) return "55006";
    if (equal(name, "DatabaseConnectionsDisabled")) return "55000";
    if (equal(name, "DropTemplateDatabase")) return "42809";
    if (equal(name, "AdmissionDenied")) return "42501";
    if (equal(name, "LeaseCapacity")) return "53300";
    if (equal(name, "UndefinedFunction")) return "42883";
    if (equal(name, "AmbiguousFunction")) return "42725";
    if (equal(name, "CannotCoerce")) return "42846";
    if (equal(name, "InvalidTextRepresentation")) return "22P02";
    if (equal(name, "DivisionByZero")) return "22012";
    if (equal(name, "InvalidArgumentForPowerFunction")) return "2201F";
    if (equal(name, "InvalidEscapeSequence")) return "22025";
    if (equal(name, "CharacterNotInRepertoire")) return "22021";
    if (equal(name, "SubstringError")) return "22011";
    if (equal(name, "InvalidArgumentForLogarithm")) return "2201E";
    if (equal(name, "ProgramLimitExceeded")) return "54000";
    if (equal(name, "UndefinedParameter")) return "42P02";
    if (equal(name, "InvalidColumnReference")) return "42P10";
    if (equal(name, "WorkspaceCapacity")) return "54000";
    if (equal(name, "QueryWorkLimit")) return "54000";
    if (equal(name, "GroupingError")) return "42803";
    if (equal(name, "WindowingError")) return "42P20";
    if (equal(name, "InvalidWindowFrameOffset")) return "22013";
    if (equal(name, "InvalidArgumentForNtile")) return "22014";
    if (equal(name, "InvalidArgumentForNthValue")) return "22016";
    if (equal(name, "NullWindowFrameOffset")) return "22004";
    if (equal(name, "AmbiguousColumn")) return "42702";
    if (equal(name, "CardinalityViolation")) return "21000";
    if (equal(name, "InvalidRowCountInLimit")) return "2201W";
    if (equal(name, "InvalidRowCountInResultOffset")) return "2201X";
    if (equal(name, "GeneratedAlways")) return "428C9";
    if (equal(name, "InvalidObjectDefinition")) return "42P17";
    if (equal(name, "SequenceLimit")) return "2200H";
    if (equal(name, "SequenceNotReady")) return "55000";
    if (equal(name, "WrongObjectType")) return "42809";
    if (equal(name, "AmbiguousAlias")) return "42P09";
    if (equal(name, "DependentObjects")) return "2BP01";
    if (equal(name, "UndefinedObject")) return "42704";
    if (equal(name, "UndefinedFile")) return "58P01";
    if (equal(name, "FileAccessFailure")) return "58030";
    if (equal(name, "InvalidName")) return "42602";
    if (equal(name, "BadCopyFormat")) return "22P04";
    if (equal(name, "InvalidBinaryRepresentation")) return "22P03";
    if (equal(name, "StringDataRightTruncation")) return "22001";
    if (equal(name, "InvalidTimeZoneDisplacement")) return "22009";
    if (equal(name, "StringDataLengthMismatch")) return "22026";
    if (equal(name, "NumericValueOutOfRange")) return "22003";
    if (equal(name, "NumericCapacity")) return "54000";
    if (equal(name, "InvalidParameterValue")) return "22023";
    if (equal(name, "InvalidDatetimeFormat")) return "22007";
    if (equal(name, "DatetimeFieldOverflow")) return "22008";
    if (equal(name, "IntervalFieldOverflow")) return "22015";
    if (equal(name, "UntranslatableCharacter")) return "22P05";
    if (equal(name, "ClockUnavailable")) return "0A000";
    if (equal(name, "TimeZoneCapacity")) return "53200";
    if (equal(name, "StatementTooComplex")) return "54001";
    if (equal(name, "VersionCapacity")) return "53200";
    if (equal(name, "CopyLineMemory")) return "53200";
    if (equal(name, "CopyLineCapacity")) return "54000";
    if (equal(name, "ValueHeapCapacity")) return "53200";
    if (equal(name, "TableCapacity") or equal(name, "ColumnCapacity") or equal(name, "RowCapacity") or
        equal(name, "NameCapacity") or equal(name, "TextCapacity") or equal(name, "PredicateCapacity")) return "54000";
    if (equal(name, "UnsupportedLogVersion") or equal(name, "InvalidChangeRecord") or equal(name, "ChangeRecordConflict")) return "XX001";
    if (equal(name, "TableNotFound")) return "42P01";
    if (equal(name, "ColumnNotFound")) return "42703";
    if (equal(name, "TableExists")) return "42P07";
    if (equal(name, "DuplicateColumn")) return "42701";
    if (equal(name, "PrimaryKeyViolation")) return "23505";
    if (equal(name, "NotNullViolation")) return "23502";
    if (equal(name, "CheckViolation")) return "23514";
    if (equal(name, "ForeignKeyViolation")) return "23503";
    if (equal(name, "RestrictViolation")) return "23001";
    if (equal(name, "ExclusionViolation")) return "23P01";
    if (equal(name, "IndexCapacity")) return "54000";
    if (equal(name, "InvalidForeignKey")) return "42830";
    if (equal(name, "ObjectNotInPrerequisiteState") or equal(name, "RestrictedNonSystemView") or equal(name, "RestrictedNonSystemForeignTable")) return "55000";
    if (equal(name, "DuplicateObject")) return "42710";
    if (equal(name, "InvalidTableDefinition")) return "42P16";
    if (equal(name, "InvalidColumnDefinition")) return "42611";
    if (equal(name, "InvalidSchemaDefinition")) return "42P15";
    if (equal(name, "UnsafeNewEnumValueUsage")) return "55P04";
    if (equal(name, "UndefinedSchema")) return "3F000";
    if (equal(name, "DuplicateSchema")) return "42P06";
    if (equal(name, "IndeterminateDatatype")) return "42P18";
    if (equal(name, "ArraySubscriptError")) return "2202E";
    if (equal(name, "DataException")) return "22000";
    if (equal(name, "InvalidXmlContent")) return "2200N";
    if (equal(name, "InvalidXmlDocument")) return "2200M";
    if (equal(name, "NotAnXmlDocument")) return "2200L";
    if (equal(name, "InvalidXmlProcessingInstruction")) return "2200T";
    if (equal(name, "InvalidXmlComment")) return "2200S";
    if (equal(name, "InvalidArgumentForXquery")) return "10608";
    if (equal(name, "InternalError")) return "XX000";
    if (equal(name, "UnreplayableValue")) return "XX000";
    if (equal(name, "InvalidRecursion")) return "42P19";
    if (equal(name, "CollationMismatch")) return "42P21";
    if (equal(name, "IndeterminateCollation")) return "42P22";
    if (equal(name, "InvalidRegularExpression")) return "2201B";
    if (equal(name, "InvalidEscapeCharacterUse")) return "2200C";
    if (equal(name, "InvalidTablesampleArgument")) return "2202H";
    if (equal(name, "InvalidTablesampleRepeat")) return "2202G";
    // Nested statements, views and rules (B11 wave 4).
    if (equal(name, "TriggeredDataChangeViolation")) return "27000";
    if (equal(name, "WithCheckOptionViolation")) return "44000";
    // Routines, triggers and rules (B11 wave 3).
    if (equal(name, "DuplicateFunction")) return "42723";
    if (equal(name, "InvalidFunctionDefinition")) return "42P13";
    if (equal(name, "RaiseException")) return "P0001";
    if (equal(name, "AssertFailure")) return "P0004";
    if (equal(name, "StackedDiagnosticsAccessedWithoutActiveHandler")) return "0Z002";
    if (equal(name, "InvalidTransactionTermination")) return "2D000";
    if (equal(name, "NoDataFound")) return "P0002";
    if (equal(name, "TooManyRows")) return "P0003";
    if (equal(name, "FunctionExecutedNoReturn")) return "2F005";
    if (equal(name, "CaseNotFound")) return "20000";
    if (equal(name, "StackDepthExceeded")) return "54001";
    if (equal(name, "NullValueNotAllowed")) return "22004";
    if (equal(name, "DuplicateJsonObjectKeyValue")) return "22030";
    if (equal(name, "ZeroLengthCharacterString")) return "2200F";
    if (equal(name, "ErrorInAssignment")) return "22005";
    if (equal(name, "SqlJsonArrayNotFound")) return "22039";
    if (equal(name, "SqlJsonMemberNotFound")) return "2203A";
    if (equal(name, "SqlJsonObjectNotFound")) return "2203C";
    if (equal(name, "InvalidSqlJsonSubscript")) return "22033";
    if (equal(name, "SingletonSqlJsonItemRequired")) return "22038";
    if (equal(name, "NonNumericSqlJsonItem")) return "22036";
    if (equal(name, "SqlJsonNumberNotFound")) return "2203B";
    if (equal(name, "SqlJsonScalarRequired")) return "2203F";
    if (equal(name, "SqlJsonItemCannotBeCast")) return "2203G";
    if (equal(name, "MoreThanOneSqlJsonItem")) return "22034";
    if (equal(name, "NoSqlJsonItem")) return "22035";
    // Catalog objects (B11 wave 3).
    if (equal(name, "InsufficientPrivilege")) return "42501";
    if (equal(name, "ReservedName")) return "42939";
    if (equal(name, "ObjectInUse")) return "55006";
    if (equal(name, "InvalidGrantOperation")) return "0LP01";
    if (equal(name, "TypeMismatch")) return "42804";
    if (equal(name, "IntegerOverflow")) return "22003";
    if (equal(name, "ProtocolViolation")) return "08P01";
    if (equal(name, "StatementNotFound")) return "26000";
    if (equal(name, "PortalNotFound")) return "34000";
    if (equal(name, "InvalidCursorState")) return "24000";
    // B11 wave 6 (routines lane).
    if (equal(name, "InvalidCursorDefinition")) return "42P11";
    if (equal(name, "RaisedCondition")) return "P0001";
    if (equal(name, "DuplicateStatement")) return "42P05";
    if (equal(name, "DuplicatePortal")) return "42P03";
    if (equal(name, "TransactionFailed")) return "25P02";
    if (equal(name, "ActiveSqlTransaction")) return "25001";
    if (equal(name, "SessionCapacity")) return "54000";
    if (equal(name, "DatabaseBusy")) return "55P03";
    if (equal(name, "SerializationFailure")) return "40001";
    if (equal(name, "DeadlockDetected")) return "40P01";
    // WouldBlock never reaches a client (it becomes Reply.blocked).
    if (equal(name, "LockNotAvailable") or equal(name, "WouldBlock")) return "55P03";
    if (equal(name, "QueryCanceled")) return "57014";
    if (equal(name, "WriteSetCapacity") or equal(name, "LockCapacity") or equal(name, "CatalogCapacity") or equal(name, "SavepointCapacity")) return "53200";
    if (equal(name, "SavepointNotFound")) return "3B001";
    if (equal(name, "NoActiveTransaction")) return "25P01";
    if (equal(name, "ReadOnlyTransaction")) return "25006";
    if (equal(name, "UndefinedSetting")) return "42704";
    if (equal(name, "InvalidSettingValue")) return "22023";
    if (equal(name, "TransactionCapacity") or equal(name, "TransactionLogCapacity")) return "53200";
    if (equal(name, "StorageUnavailable") or equal(name, "StorageFailure") or equal(name, "FileWriteFailed") or equal(name, "FileSyncFailed") or equal(name, "FileTruncateFailed") or equal(name, "WriterPoisoned")) return "58030";
    if (equal(name, "Syntax")) return "42601";
    if (equal(name, "InvalidArgumentForWidthBucket")) return "2201G";
    if (equal(name, "DuplicateAlias")) return "42712";
    if (equal(name, "InvalidArgumentForSqlJsonDatetimeFunction")) return "22031";
    if (equal(name, "UnsupportedStatement") or equal(name, "UnsupportedMessage") or equal(name, "UnsupportedProtocol") or equal(name, "UnsupportedEncoding") or equal(name, "UnsupportedBinaryType")) return "0A000";
    return null;
}

// The engine tokenizer owns quote/comment/identifier boundaries. Counting and
// interpolation visit precisely its parameter tokens; every untouched byte is
// copied verbatim, including whitespace and nested comments.
const ParameterSpan = struct { start: usize, end: usize };
fn scan(source: []const u8, values: ?[]const []const u8, w: ?*Writer, single: ?*?ParameterSpan, limit: usize) !usize {
    var tokenizer: sql.Tokenizer = .{ .source = source, .text_limit = source.len };
    var copied: usize = 0;
    var highest: usize = 0;
    while (true) {
        const token = try tokenizer.next();
        if (token.kind == .end) break;
        if (token.kind != .parameter) continue;
        if (token.integer > limit) return error.ParameterCapacity;
        const n: usize = @intCast(token.integer);
        if (single) |span| span.* = if (highest == 0 and n == 1) .{ .start = token.start, .end = token.end } else null;
        highest = @max(highest, n);
        if (values) |v| {
            if (n > v.len) return error.ProtocolViolation;
            if (w) |out| {
                try out.append(source[copied..token.start]);
                try splice(out, v[n - 1], source[token.end..]);
            }
        }
        copied = token.end;
    }
    if (w) |out| try out.append(source[copied..]);
    return highest;
}
/// Whether the statement names parameter `$n`.
fn referencesParameter(source: []const u8, n: usize) bool {
    var tokenizer: sql.Tokenizer = .{ .source = source, .text_limit = source.len };
    while (true) {
        const token = tokenizer.next() catch return true;
        if (token.kind == .end) return false;
        if (token.kind == .parameter and token.integer > 0 and @as(usize, @intCast(token.integer)) == n) return true;
    }
}
/// A byte that can continue a word, number, string or quoted identifier.
fn tokenByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$' or c == '.' or c == '\'' or c == '"' or c >= 0x80;
}
/// Whether `a` directly followed by `b` could lex as one token (a word, a
/// number, `''` or `""`) or open a comment (`--`, `/*`).
fn joins(a: u8, b: u8) bool {
    return (tokenByte(a) and tokenByte(b)) or (a == '-' and b == '-') or (a == '/' and b == '*');
}
/// Appends a rendered parameter as a self-contained token sequence (NET-01):
/// a space separates it from the preceding output or the following `rest`
/// only where they would otherwise merge, so other spliced text is unchanged.
fn splice(w: *Writer, value: []const u8, rest: []const u8) !void {
    if (value.len == 0) return;
    // An exponent sign on the left: `1e-$1` must not lex as the number 1e-5.
    const sign = w.at >= 2 and (w.bytes[w.at - 1] == '-' or w.bytes[w.at - 1] == '+') and (w.bytes[w.at - 2] | 0x20) == 'e';
    if (w.at != 0 and (sign or joins(w.bytes[w.at - 1], value[0]))) try w.byte(' ');
    try w.append(value);
    if (rest.len != 0 and joins(value[value.len - 1], rest[0])) try w.byte(' ');
}
/// The statement with NULL for every parameter (Describe without typed
/// parameter analysis).
fn interpolateNulls(source: []const u8, w: *Writer, limit: usize) !void {
    var tokenizer: sql.Tokenizer = .{ .source = source, .text_limit = source.len };
    var copied: usize = 0;
    while (true) {
        const token = try tokenizer.next();
        if (token.kind == .end) break;
        if (token.kind != .parameter) continue;
        if (token.integer > limit) return error.ParameterCapacity;
        try w.append(source[copied..token.start]);
        try splice(w, "NULL", source[token.end..]);
        copied = token.end;
    }
    try w.append(source[copied..]);
}

/// The first byte of an invalid UTF-8 sequence or NUL in client text.
fn invalidText(bytes: []const u8) ?usize {
    var at: usize = 0;
    while (at < bytes.len) {
        const byte = bytes[at];
        if (byte >= 0x01 and byte < 0x80) {
            at += 1;
            continue;
        }
        if (byte == 0) return at;
        const length = std.unicode.utf8ByteSequenceLength(byte) catch return at;
        if (length > bytes.len - at) return at;
        _ = std.unicode.utf8Decode(bytes[at..][0..length]) catch return at;
        at += length;
    }
    return null;
}

/// A u32 view of 4-byte aligned heap bytes (native order).
fn oidView(bytes: []u8) []u32 {
    return @as([*]u32, @ptrCast(@alignCast(bytes.ptr)))[0 .. bytes.len / 4];
}

fn read16(s: []const u8) u16 {
    return (@as(u16, s[0]) << 8) | s[1];
}

/// FNV-1a of a statement or portal name (slot lookup).
fn nameHash(name: []const u8) u32 {
    var hash: u32 = 2166136261;
    for (name) |byte| hash = (hash ^ byte) *% 16777619;
    return hash;
}

/// Bind's parameter format codes, read in place.
const ParameterFormats = struct {
    bytes: []const u8,
    count: usize,
    fn at(self: ParameterFormats, index: usize) u16 {
        if (self.count == 0) return 0;
        const position = if (self.count == 1) 0 else index;
        return read16(self.bytes[2 * position ..][0..2]);
    }
};

/// Statements Parse and Describe leave to the session commands' own path
/// (no parse analysis of parameters). An empty statement has none to
/// analyse: exec_parse_message and exec_describe_statement_message accept
/// it even in an aborted transaction (NoData; psql's \gdesc after `;`).
/// A statement parse analysis transforms (stmt_requires_parse_analysis).
fn analyzedStatement(source: []const u8) bool {
    return word(source, "select") or word(source, "with") or word(source, "values") or word(source, "insert") or
        word(source, "update") or word(source, "delete") or word(source, "merge");
}
fn utilityStatement(source: []const u8) bool {
    const command = trim(source);
    return command.len == 0 or word(command, "begin") or word(command, "commit") or word(command, "rollback") or word(command, "end") or
        word(command, "abort") or word(command, "deallocate") or word(command, "start") or word(command, "copy");
}
/// `$n`: a dollar-quoted string (`$$x$$`, `$q$x$q$`) is not a parameter.
fn parameterToken(token: []const u8) bool {
    return token.len > 1 and token[0] == '$' and token[1] >= '0' and token[1] <= '9';
}
fn identifier(token: []const u8) bool {
    if (token.len == 0) return false;
    const first = lower(token[0]);
    return (first >= 'a' and first <= 'z') or first == '_';
}
// Inference and DEALLOCATE use the same tokenizer as execution, while keeping
// quoted delimiters in their borrowed source spans for existing name handling.
const Tokens = struct {
    const Relation = struct { schema: ?[]const u8 = null, name: []const u8 };

    source: []const u8,
    at: usize = 0,

    fn name(self: *Tokens) ![]const u8 {
        const token = try self.next();
        if (!identifier(token) and !(token.len >= 2 and token[0] == '"')) return error.UnsupportedStatement;
        return token;
    }

    fn relation(self: *Tokens) !Relation {
        const first = try self.name();
        var rest = self.*;
        if (!equal(try rest.next(), ".")) return .{ .name = first };
        const relation_name = try rest.name();
        self.* = rest;
        return .{ .schema = first, .name = relation_name };
    }

    fn next(self: *Tokens) ![]const u8 {
        var tokenizer: sql.Tokenizer = .{ .source = self.source, .position = self.at, .text_limit = self.source.len };
        const token = try tokenizer.next();
        self.at = tokenizer.position;
        if (token.kind == .end) return "";
        if (token.kind == .string or token.kind == .quoted_word)
            return token.whole(self.source);
        return self.source[token.start..token.end];
    }
};
/// One Bind value as a SQL literal at the end of `w`, separated from the
/// text around it only where they would otherwise lex as one token
/// (NET-01, as `splice`). `at` is the value's length field in `values`.
fn renderValue(comptime T: type, w: *Writer, values: []const u8, at: u32, oid: u32, format: u16, rest: []const u8) !void {
    const size = read32(values[at..][0..4]);
    if (size == 0xffffffff) return splice(w, "NULL", rest);
    const bytes = values[at + 4 ..][0..size];
    const start = w.at;
    if (w.at == w.bytes.len) return error.BufferTooSmall;
    w.at += 1;
    const literal_start = w.at;
    if (T.handles(oid)) {
        // A receive function short of bytes is 08P01 (pq_getmsg*); one
        // that leaves bytes over, or rejects them, is 22P03.
        w.at += T.literal(bytes, oid, format, w.bytes[w.at..]) catch |err| return if (err == error.ProtocolViolation) widthError(bytes.len, oid) else err;
    } else try literal(w, bytes, oid, format);
    const length = w.at - literal_start;
    if (length == 0) {
        w.at = start;
        return;
    }
    const first = w.bytes[literal_start];
    const sign = start >= 2 and (w.bytes[start - 1] == '-' or w.bytes[start - 1] == '+') and (w.bytes[start - 2] | 0x20) == 'e';
    if (start != 0 and (sign or joins(w.bytes[start - 1], first))) {
        w.bytes[start] = ' ';
    } else {
        std.mem.copyForwards(u8, w.bytes[start..][0..length], w.bytes[literal_start..][0..length]);
        w.at -= 1;
    }
    if (rest.len != 0 and joins(w.bytes[w.at - 1], rest[0])) try w.byte(' ');
}
fn integerText(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    var i: usize = if (bytes[0] == '-' or bytes[0] == '+') 1 else 0;
    if (i == bytes.len) return false;
    while (i < bytes.len) : (i += 1) if (bytes[i] < '0' or bytes[i] > '9') return false;
    return true;
}
fn quoted(w: *Writer, bytes: []const u8) !void {
    try w.byte('\'');
    for (bytes) |c| {
        if (c == 0) return error.CharacterNotInRepertoire;
        try w.byte(c);
        if (c == '\'') try w.byte(c);
    }
    try w.byte('\'');
}
fn integralParameter(oid: u32) bool {
    return oid == 20 or oid == 21 or oid == 23;
}

/// A binary value of the wrong width, as PostgreSQL's receive functions
/// report it: fewer bytes than the type reads are 08P01, more are 22P03.
fn widthError(length: usize, oid: u32) anyerror {
    const width: usize = switch (oid) {
        16, 18 => 1,
        21 => 2,
        23, 26, 28, 700, 1082 => 4,
        20, 701, 790, 1083, 1114, 1184, 3220, 5069 => 8,
        1186, 2950 => 16,
        else => return error.InvalidBinaryRepresentation,
    };
    if (length == 0) return error.NoDataLeftInMessage;
    if (length < width) return error.InsufficientDataLeftInMessage;
    return error.InvalidBinaryRepresentation;
}

fn binaryInteger(bytes: []const u8, oid: u32) !i64 {
    const count: usize = if (oid == 20) 8 else if (oid == 21) 2 else 4;
    if (bytes.len != count) return widthError(bytes.len, oid);
    var bits: u64 = if (bytes[0] & 128 != 0) 0xffffffffffffffff else 0;
    for (bytes) |b| bits = (bits << 8) | b;
    return @bitCast(bits);
}

fn primaryKeyNumber(bytes: []const u8, oid: u32, format: u16) ?i64 {
    if (format == 1) return binaryInteger(bytes, oid) catch null;
    // The ordinary literal path already enforces integerText. Only values
    // that fit their declared SQL type are eligible for the typed route.
    const value = std.fmt.parseInt(i64, bytes, 10) catch return null;
    if (oid == 21 and (value < -32768 or value > 32767)) return null;
    if (oid == 23 and (value < -2147483648 or value > 2147483647)) return null;
    return value;
}

fn literal(w: *Writer, bytes: []const u8, oid: u32, format: u16) !void {
    if (format == 1) {
        if (oid == 16) {
            // boolrecv: one byte, any nonzero value is true.
            if (bytes.len != 1) return widthError(bytes.len, oid);
            try w.append(if (bytes[0] != 0) "TRUE" else "FALSE");
        } else if (integralParameter(oid)) {
            const value = try binaryInteger(bytes, oid);
            // NET-01: a negative is `(-5)`, so `x-$1` never becomes `x--5`
            // (a comment) and `$1::text` casts the whole value.
            if (value < 0) try w.byte('(');
            try w.number(value);
            if (value < 0) try w.byte(')');
        } else if (oid == 25 or oid == 1043 or oid == 1042) try quoted(w, bytes) else return error.UnsupportedBinaryType;
    } else if (oid == 20 or oid == 21 or oid == 23 or (oid == 0 and integerText(bytes))) {
        if (!integerText(bytes)) return error.TypeMismatch;
        const digits = if (bytes[0] == '+') bytes[1..] else bytes;
        // NET-01: parenthesize negatives as above. Non-negative values stay
        // bare, since LIMIT and OFFSET accept only an integer token.
        if (digits[0] == '-') try w.byte('(');
        try w.append(digits);
        if (digits[0] == '-') try w.byte(')');
    } else if (oid == 16) {
        if (keyword(bytes, "t") or keyword(bytes, "true") or keyword(bytes, "yes") or keyword(bytes, "on") or equal(bytes, "1")) try w.append("TRUE") else if (keyword(bytes, "f") or keyword(bytes, "false") or keyword(bytes, "no") or keyword(bytes, "off") or equal(bytes, "0")) try w.append("FALSE") else return error.TypeMismatch;
    } else try quoted(w, bytes);
}
