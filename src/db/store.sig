//! Caller-owned, allocator-free SQL store over the READ COMMITTED engine.
//!
//! Callers serialize default method calls; opt-in detached read contexts use
//! caller-held shared immutable ownership for the complete codec call.
//! Transaction concurrency comes from interleaved transactions in one shared Raw
//! (sql.Database). Every statement takes a new snapshot; there are no
//! per-connection database copies. A statement that meets a lock held by a
//! live transaction returns error.WouldBlock and is parked: the connection
//! keeps it pending and the caller re-delivers the SAME statement bytes when
//! `wakeReady()` reports progress (wake epoch, timer or cancel); the engine
//! resumes it with the same snapshot (design §4.4-§4.5). lock_timeout (55P03),
//! statement_timeout (57014), the one-time deadlock check (40P01, after
//! deadlock_timeout) and cancel requests (57014) end a parked statement.
//!
//! Commit path (design §4.6), identical for autocommit and COMMIT: a
//! read-only transaction (empty write set) publishes without persistence;
//! otherwise payload = prepareCommit(encode_buffer) -> commit_fn(payload)
//! (flush) -> publishCommit (infallible). Nothing becomes visible to another
//! snapshot before publishCommit (flush-before-publication). A persistence
//! error aborts the transaction and marks storage failed (58030 for later
//! writes) until the owner recovers. A terminal statement error inside a
//! transaction block aborts the work since the innermost savepoint and marks
//! the block failed (25P02 until ROLLBACK / ROLLBACK TO); in autocommit it
//! aborts the implicit transaction.
//!
//! Session settings (SET/SHOW/RESET, SET LOCAL, startup `-c` options) are
//! transactional like PostgreSQL's: reverted by ROLLBACK and ROLLBACK TO,
//! SET LOCAL ends with the transaction. Hooks must not reenter this store.
//! The engine owns the transaction modes (BEGIN/SET TRANSACTION isolation,
//! READ ONLY, DEFERRABLE), search_path, default_transaction_* and
//! placeholder settings, cursors, SQL prepared statements, advisory locks
//! and LISTEN/NOTIFY (sql/session.sig): each connection owns its engine
//! session state and installs it with every call; disconnect() ends it.
//!
//! TimeZone (design §4.2/§4.8): UTC, a number of hours (ISO sign, shown as
//! `<+05>-05`), a zone name resolved through the caller's zone provider
//! (canonical spelling reported), or a POSIX TZ string (`UTC+3`, `+05:30`,
//! west-positive like PostgreSQL). DateStyle accepts ISO with MDY/DMY/YMD
//! order; IntervalStyle accepts postgres. Each statement runs with a session
//! (zone, transaction/statement timestamps from `wall_clock`); without a
//! clock now() and friends fail with 0A000. Changes to reported settings are
//! exposed to the PostgreSQL codec through takeParameterChanges() so it can
//! send ParameterStatus before ReadyForQuery.

const std = @import("std");

pub const max_statement_bytes = 65536;

/// Per-session SQL dialect (design §4.2). MySQL and TDS sessions set it on
/// their first message; PostgreSQL keeps the default. It only changes
/// assignment coercion (integer 0/1 into BOOLEAN) and what an unqualified
/// INTEGER means; expression typing is identical in every dialect.
pub const Dialect = enum { postgres, mysql, tds };

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn upper(byte: u8) u8 {
    return if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
}

/// In-place initialisation for Raw test doubles without the engine's
/// mem_init (sql.mem_init): plain assignment, image included.
const assign_init = struct {
    pub fn initInPlace(comptime T: type, ptr: *T) void {
        ptr.* = .{};
    }

    pub fn initFresh(comptime T: type, ptr: *T) void {
        ptr.* = .{};
    }

    pub fn initInPlaceWith(comptime T: type, ptr: *T, values: anytype) void {
        const info = @typeInfo(T).@"struct";
        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            if (attrs.@"comptime") continue;
            @field(ptr.*, name) = if (@hasField(@TypeOf(values), name)) @field(values, name) else comptime attrs.defaultValue(Field).?;
        }
    }
};

fn lowerByte(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + 32 else byte;
}

/// parse_bool: true/false, yes/no (unique prefixes), on/off (at least
/// two letters), 1/0; null otherwise.
fn parseBoolSetting(value: []const u8) ?bool {
    if (value.len == 0) return null;
    const words = [_]struct { word: []const u8, min: usize, truth: bool }{
        .{ .word = "true", .min = 1, .truth = true },  .{ .word = "false", .min = 1, .truth = false },
        .{ .word = "yes", .min = 1, .truth = true },   .{ .word = "no", .min = 1, .truth = false },
        .{ .word = "on", .min = 2, .truth = true },    .{ .word = "off", .min = 2, .truth = false },
        .{ .word = "1", .min = 1, .truth = true },     .{ .word = "0", .min = 1, .truth = false },
    };
    for (words) |entry| {
        if (value.len >= entry.min and value.len <= entry.word.len and sameInsensitive(value, entry.word[0..value.len])) return entry.truth;
    }
    return null;
}

fn sameInsensitive(a: []const u8, b: []const u8) bool {

    if (a.len != b.len) return false;
    for (a, b) |x, y| if (lowerByte(x) != lowerByte(y)) return false;
    return true;
}

fn whitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

/// 64-bit FNV-1a over the statement bytes (parameters are interpolated by
/// the codecs before the store sees them).
pub fn fingerprint(source: []const u8) u64 {
    var code: u64 = 14695981039346656037;
    for (source) |byte| code = (code ^ byte) *% 1099511628211;
    return code;
}

/// A legacy durable commit batch is [u32 little-endian length][SQL bytes],
/// repeated (WAL kinds 1/2). Length framing preserves semicolons, newlines and
/// comments inside literals. Replay applies a complete batch in one
/// transaction and publishes only when every statement succeeds.
pub const BatchIterator = struct {
    bytes: []const u8,
    position: usize = 0,

    pub fn next(self: *BatchIterator) !?[]const u8 {
        if (self.position == self.bytes.len) return null;
        if (self.position > self.bytes.len or self.bytes.len - self.position < 4) return error.InvalidCommitBatch;
        const header = self.bytes[self.position..][0..4];
        const length: usize = @as(usize, header[0]) | (@as(usize, header[1]) << 8) |
            (@as(usize, header[2]) << 16) | (@as(usize, header[3]) << 24);
        if (length == 0 or length > max_statement_bytes or length > self.bytes.len - self.position - 4) return error.InvalidCommitBatch;
        self.position += 4;
        const source = self.bytes[self.position..][0..length];
        self.position += length;
        return source;
    }
};

/// DateStyle: the output style (PostgreSQL's USE_*_DATES) and the field
/// order (DateOrder) of input and of the Postgres/SQL output styles.
pub const DateStyle = enum(u8) { iso, postgres, sql, german };
pub const DateOrder = enum(u8) { mdy, dmy, ymd };

/// IntervalStyle (U-05, wave 7 wire lane): PostgreSQL's four output styles.
pub const IntervalStyle = enum(u8) { postgres, postgres_verbose, sql_standard, iso_8601 };

/// client_encoding values: UTF8, SQL_ASCII (the server's UTF-8 passes
/// through, as in PostgreSQL) and the encodings whose conversions are built
/// in (sql.encoding).
pub const ClientEncoding = enum(u8) {
    utf8,
    sql_ascii,
    latin1,
    euc_jp,
    euc_kr,

    pub fn label(self: ClientEncoding) []const u8 {
        return switch (self) {
            .utf8 => "UTF8",
            .sql_ascii => "SQL_ASCII",
            .latin1 => "LATIN1",
            .euc_jp => "EUC_JP",
            .euc_kr => "EUC_KR",
        };
    }

    /// The encoding a session's text is converted from and to (pg_enc's
    /// number, as in sql.encoding); UTF8 where nothing is converted.
    pub fn conversion(self: ClientEncoding) u8 {
        return switch (self) {
            .utf8, .sql_ascii => 6,
            .latin1 => 8,
            .euc_jp => 1,
            .euc_kr => 3,
        };
    }
};

/// What a client_encoding name means (U-04): PostgreSQL's
/// clean_encoding_name (letters and digits only, any case) and its alias
/// table. `other` is an encoding PostgreSQL knows that needs a conversion
/// this server does not have (0A000); null is no encoding at all (22023).
pub const EncodingName = union(enum) { supported: ClientEncoding, other: []const u8 };

pub fn encodingName(value: []const u8) ?EncodingName {
    var cleaned: [32]u8 = undefined;
    var length: usize = 0;
    for (value) |byte| {
        const lowered = lowerByte(byte);
        if (!((lowered >= 'a' and lowered <= 'z') or (lowered >= '0' and lowered <= '9'))) continue;
        if (length == cleaned.len) return null;
        cleaned[length] = lowered;
        length += 1;
    }
    const name = cleaned[0..length];
    if (same(name, "utf8") or same(name, "unicode")) return .{ .supported = .utf8 };
    if (same(name, "sqlascii")) return .{ .supported = .sql_ascii };
    // pg_encname_tbl (encnames.c).
    const others = [_][2][]const u8{
        .{ "abc", "WIN1258" },        .{ "alt", "WIN866" },          .{ "big5", "BIG5" },          .{ "euccn", "EUC_CN" },
        .{ "eucjis2004", "EUC_JIS_2004" }, .{ "eucjp", "EUC_JP" },   .{ "euckr", "EUC_KR" },       .{ "euctw", "EUC_TW" },
        .{ "gb18030", "GB18030" },    .{ "gbk", "GBK" },             .{ "iso88591", "LATIN1" },    .{ "iso885910", "LATIN6" },
        .{ "iso885913", "LATIN7" },   .{ "iso885914", "LATIN8" },    .{ "iso885915", "LATIN9" },   .{ "iso885916", "LATIN10" },
        .{ "iso88592", "LATIN2" },    .{ "iso88593", "LATIN3" },     .{ "iso88594", "LATIN4" },    .{ "iso88595", "ISO_8859_5" },
        .{ "iso88596", "ISO_8859_6" }, .{ "iso88597", "ISO_8859_7" }, .{ "iso88598", "ISO_8859_8" }, .{ "iso88599", "LATIN5" },
        .{ "johab", "JOHAB" },        .{ "koi8", "KOI8R" },          .{ "koi8r", "KOI8R" },        .{ "koi8u", "KOI8U" },
        .{ "latin1", "LATIN1" },      .{ "latin10", "LATIN10" },     .{ "latin2", "LATIN2" },      .{ "latin3", "LATIN3" },
        .{ "latin4", "LATIN4" },      .{ "latin5", "LATIN5" },       .{ "latin6", "LATIN6" },      .{ "latin7", "LATIN7" },
        .{ "latin8", "LATIN8" },      .{ "latin9", "LATIN9" },       .{ "mskanji", "SJIS" },       .{ "muleinternal", "MULE_INTERNAL" },
        .{ "shiftjis", "SJIS" },      .{ "shiftjis2004", "SHIFT_JIS_2004" }, .{ "sjis", "SJIS" },  .{ "tcvn", "WIN1258" },
        .{ "tcvn5712", "WIN1258" },   .{ "uhc", "UHC" },             .{ "vscii", "WIN1258" },      .{ "win", "WIN1251" },
        .{ "win1250", "WIN1250" },    .{ "win1251", "WIN1251" },     .{ "win1252", "WIN1252" },    .{ "win1253", "WIN1253" },
        .{ "win1254", "WIN1254" },    .{ "win1255", "WIN1255" },     .{ "win1256", "WIN1256" },    .{ "win1257", "WIN1257" },
        .{ "win1258", "WIN1258" },    .{ "win866", "WIN866" },       .{ "win874", "WIN874" },      .{ "win932", "SJIS" },
        .{ "win936", "GBK" },         .{ "win949", "UHC" },          .{ "win950", "BIG5" },        .{ "windows1250", "WIN1250" },
        .{ "windows1251", "WIN1251" }, .{ "windows1252", "WIN1252" }, .{ "windows1253", "WIN1253" }, .{ "windows1254", "WIN1254" },
        .{ "windows1255", "WIN1255" }, .{ "windows1256", "WIN1256" }, .{ "windows1257", "WIN1257" }, .{ "windows1258", "WIN1258" },
        .{ "windows866", "WIN866" },  .{ "windows874", "WIN874" },   .{ "windows932", "SJIS" },    .{ "windows936", "GBK" },
        .{ "windows949", "UHC" },     .{ "windows950", "BIG5" },
    };
    for (others) |entry| if (same(name, entry[0])) {
        for ([_]ClientEncoding{ .latin1, .euc_jp, .euc_kr }) |encoding| if (std.mem.eql(u8, entry[1], encoding.label())) return .{ .supported = encoding };
        return .{ .other = entry[1] };
    };
    return null;
}

/// The server_version this wire reports: the PostgreSQL release whose
/// behaviour the engine implements (U-42).
pub const server_version = "18.7";
pub const server_version_num = "180007";
/// Explicit client-tooling presentation; the SQL subset is documented by the
/// embedding server. Keep startup, SHOW/current_setting and version() coherent.
pub const PostgresVersion = enum {
    pg16,
    pg18,
    pub fn text(self: @This()) []const u8 { return if (self == .pg16) "16.0" else server_version; }
    pub fn numberText(self: @This()) []const u8 { return if (self == .pg16) "160000" else server_version_num; }
    pub fn number(self: @This()) u32 { return if (self == .pg16) 160000 else 180007; }
    pub fn major(self: @This()) u8 { return if (self == .pg16) 16 else 18; }
};

/// PostgreSQL client order, with INFO independently visible to the client.
pub const ClientMessageLevel = enum {
    debug5, debug4, debug3, debug2, debug1, log, info, notice, warning, @"error", fatal, panic,

    pub fn visibleAt(level: ClientMessageLevel, minimum: ClientMessageLevel) bool {
        return level == .info or @intFromEnum(level) >= @intFromEnum(minimum);
    }

    pub fn label(level: ClientMessageLevel) []const u8 {
        return switch (level) {
            .debug5, .debug4, .debug3, .debug2, .debug1 => "DEBUG",
            .log => "LOG",
            .info => "INFO",
            .notice => "NOTICE",
            .warning => "WARNING",
            .@"error" => "ERROR",
            .fatal => "FATAL",
            .panic => "PANIC",
        };
    }

    fn threshold(value: []const u8) ?ClientMessageLevel {
        inline for (@typeInfo(ClientMessageLevel).@"enum".field_names) |name| {
            const level = @field(ClientMessageLevel, name);
            if (level != .info and level != .fatal and level != .panic and sameInsensitive(value, name)) return level;
        }
        return null;
    }
};

/// Bytes of one engine notice message a connection keeps (engines without
/// their own notice capacities).
pub const notice_capacity: usize = 256;

pub const ClientNotice = struct {
    level: ClientMessageLevel = .warning,
    state: []const u8,
    message: []const u8,
    /// DETAIL, HINT and CONTEXT (messages lane, B11 wave 6); empty: none.
    detail: []const u8 = "",
    hint: []const u8 = "",
    context: []const u8 = "",
    /// Raised while the statement was parsed: it precedes RowDescription.
    parse_time: bool = false,
    /// Statement position + 1 (0: none), as an error's.
    position: u32 = 0,
    /// A character position (1-based; 0: none) in an internal query.
    internal_position: u32 = 0,
    internal_query: []const u8 = "",
};

/// The notices one session queues while a statement runs (messages lane,
/// B11 wave 6), sent in order before its CommandComplete: at most
/// `entries` notices with `capacity` bytes of text in all. A notice past
/// either is dropped and a long one is cut at a UTF-8 boundary: a
/// diagnostic never fails a statement. Dropped notices are reported by a
/// final WARNING (LIM-20, wave 7 wire lane), never silently.
pub fn NoticeQueue(comptime entries: usize, comptime capacity: usize) type {
    if (entries == 0 or capacity == 0 or capacity > std.math.maxInt(u32)) @compileError("notice queue capacities must be non-zero");
    return struct {
        const Self = @This();
        const Span = struct { start: u32 = 0, len: u32 = 0 };
        const Entry = struct {
            level: ClientMessageLevel = .notice,
            state: [5]u8 = "00000".*,
            /// message, detail, hint, context, internal query
            spans: [5]Span = @splat(.{}),
            parse_time: bool = false,
            position: u32 = 0,
            internal_position: u32 = 0,
            after_rows: bool = false,
        };
        items: [entries]Entry = undefined,
        head: usize = 0,
        len: usize = 0,
        used: usize = 0,
        dropped: usize = 0,
        bytes: [capacity]u8 = undefined,
        /// The WARNING that counts dropped notices.
        overflow: [96]u8 = undefined,

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.len = 0;
            self.used = 0;
            self.dropped = 0;
        }

        pub fn push(self: *Self, level: ClientMessageLevel, state: []const u8, fields: [4][]const u8) void {
            self.pushAt(level, state, fields, false);
        }

        pub fn pushAt(self: *Self, level: ClientMessageLevel, state: []const u8, fields: [4][]const u8, parse_time: bool) void {
            if (self.head + self.len == entries or self.used == capacity or state.len != 5) {
                self.dropped += 1;
                return;
            }
            var entry: Entry = .{ .level = level, .parse_time = parse_time };
            @memcpy(&entry.state, state[0..5]);
            for (fields, 0..) |value, index| {
                var length = @min(value.len, capacity - self.used);
                if (length < value.len) while (length > 0 and (value[length] & 0xc0) == 0x80) {
                    length -= 1;
                };
                @memcpy(self.bytes[self.used..][0..length], value[0..length]);
                entry.spans[index] = .{ .start = @intCast(self.used), .len = @intCast(length) };
                self.used += length;
            }
            self.items[self.head + self.len] = entry;
            self.len += 1;
        }

        /// The statement position of the notice queued last.
        pub fn positionLast(self: *Self, position: u32) void {
            if (self.len != 0) self.items[self.head + self.len - 1].position = position;
        }

        /// The internal query the notice queued last points into; one
        /// that does not fit whole is left out.
        pub fn internalLast(self: *Self, query: []const u8, position: u32) void {
            if (self.len == 0 or query.len > capacity - self.used) return;
            @memcpy(self.bytes[self.used..][0..query.len], query);
            const entry = &self.items[self.head + self.len - 1];
            entry.spans[4] = .{ .start = @intCast(self.used), .len = @intCast(query.len) };
            entry.internal_position = position;
            self.used += query.len;
        }

        /// The notice queued last was raised after the statement's rows.
        pub fn afterRowsLast(self: *Self) void {
            if (self.len != 0) self.items[self.head + self.len - 1].after_rows = true;
        }

        /// Whether the oldest queued notice was raised after the rows.
        pub fn afterRowsNext(self: *const Self) bool {
            return self.len != 0 and self.items[self.head].after_rows;
        }

        /// Whether the oldest queued notice was raised at parse time.
        pub fn parseTimeNext(self: *const Self) bool {
            return self.len != 0 and self.items[self.head].parse_time;
        }

        /// The oldest queued notice; its texts stay valid until `clear`.
        /// After the last one, a WARNING when notices were dropped.
        pub fn pop(self: *Self) ?ClientNotice {
            if (self.len == 0) {
                if (self.dropped == 0) return null;
                const count = self.dropped;
                self.dropped = 0;
                const text = std.fmt.bufPrint(&self.overflow, "{d} more notices were not sent: the session's notice queue holds {d}", .{ count, entries }) catch "notices were not sent";
                return .{ .level = .warning, .state = "01000", .message = text };
            }
            const entry = &self.items[self.head];
            self.head += 1;
            self.len -= 1;
            return .{
                .level = entry.level,
                .state = &entry.state,
                .message = self.slice(entry.spans[0]),
                .detail = self.slice(entry.spans[1]),
                .hint = self.slice(entry.spans[2]),
                .context = self.slice(entry.spans[3]),
                .parse_time = entry.parse_time,
                .position = entry.position,
                .internal_position = entry.internal_position,
                .internal_query = self.slice(entry.spans[4]),
            };
        }

        fn slice(self: *const Self, span: Span) []const u8 {
            return self.bytes[span.start..][0..span.len];
        }
    };
}

/// Session settings this store implements. Times are milliseconds.
pub fn SettingsOf(comptime Zone: type) type {
    return struct {
        const Self = @This();
        lock_timeout_ms: u32 = 0,
        statement_timeout_ms: u32 = 0,
        idle_in_transaction_session_timeout_ms: u32 = 0,
        transaction_timeout_ms: u32 = 0,
        xml_document: bool = false,
        /// standard_conforming_strings = off.
        nonstandard_strings: bool = false,
        /// xmlbinary = hex (B11 wave 5 xml lane; base64 by default).
        xml_binary_hex: bool = false,
        client_min_messages: ClientMessageLevel = .notice,
        /// application_name as SHOW reports it: at most 63 bytes of the
        /// value (whole characters), non-ASCII bytes as \xHH (pg_clean_ascii).
        application_name: [application_name_bytes]u8 = @splat(0),
        application_name_len: u16 = 0,
        /// TimeZone as SHOW reports it, and the resolved zone.
        timezone: [64]u8 = [_]u8{ 'U', 'T', 'C' } ++ @as([61]u8, @splat(0)),
        timezone_len: u8 = 3,
        zone: Zone = .{},
        date_style: DateStyle = .iso,
        date_order: DateOrder = .mdy,
        extra_float_digits: i8 = 1,
        explicit_default_tablespace: bool = false,
        interval_style: IntervalStyle = .postgres,
        client_encoding: ClientEncoding = .utf8,

        pub fn applicationName(self: *const Self) []const u8 {
            return self.application_name[0..self.application_name_len];
        }

        pub fn timeZone(self: *const Self) []const u8 {
            return self.timezone[0..self.timezone_len];
        }

        /// DateStyle as SHOW and ParameterStatus report it.
        pub fn dateStyle(self: *const Self) []const u8 {
            const table = [4][3][]const u8{
                .{ "ISO, MDY", "ISO, DMY", "ISO, YMD" },
                .{ "Postgres, MDY", "Postgres, DMY", "Postgres, YMD" },
                .{ "SQL, MDY", "SQL, DMY", "SQL, YMD" },
                .{ "German, MDY", "German, DMY", "German, YMD" },
            };
            return table[@intFromEnum(self.date_style)][@intFromEnum(self.date_order)];
        }
    };
}

/// application_name: NAMEDATALEN - 1 bytes, each possibly escaped as \xHH.
const application_name_bytes = 63 * 4;

/// Bytes of one reported setting value (application_name escaped).
pub const reported_value_bytes = application_name_bytes;

/// ParameterStatus names, in the order the codec reports them.
pub const reported_parameters = [_][]const u8{ "application_name", "client_encoding", "DateStyle", "integer_datetimes", "IntervalStyle", "server_encoding", "server_version", "standard_conforming_strings", "TimeZone" };

fn digitByte(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

/// A plain (possibly signed, fractional) number of hours.
fn hoursValue(text: []const u8) ?i64 {
    var index: usize = 0;
    var negative = false;
    if (index < text.len and (text[index] == '+' or text[index] == '-')) {
        negative = text[index] == '-';
        index += 1;
    }
    var whole: i64 = 0;
    var digits: usize = 0;
    while (index < text.len and digitByte(text[index])) : (index += 1) {
        whole = whole * 10 + (text[index] - '0');
        digits += 1;
        if (whole > 1000) return null;
    }
    var micro_hours: i64 = 0;
    if (index < text.len and text[index] == '.') {
        index += 1;
        var scale: i64 = 100000;
        while (index < text.len and digitByte(text[index])) : (index += 1) {
            micro_hours += (text[index] - '0') * scale;
            scale = @divTrunc(scale, 10);
            digits += 1;
        }
    }
    if (digits == 0 or index != text.len) return null;
    // Seconds east (SQL sign), rounded to whole seconds.
    const seconds = whole * 3600 + @divTrunc(micro_hours * 3600 + 500000, 1000000);
    return if (negative) -seconds else seconds;
}

/// pg_tzset_offset display: `<+05>-05`, `<-03:30>+03:30` (east positive).
fn offsetName(east: i64, out: *[64]u8) u8 {
    var parts: [16]u8 = undefined;
    var used: usize = 0;
    var magnitude: u64 = @abs(east);
    const push2 = struct {
        fn call(buffer: []u8, at: *usize, value: u64) void {
            buffer[at.*] = @intCast('0' + (value / 10) % 10);
            buffer[at.* + 1] = @intCast('0' + value % 10);
            at.* += 2;
        }
    }.call;
    const hours = magnitude / 3600;
    if (hours >= 100) {
        parts[used] = @intCast('0' + hours / 100);
        used += 1;
    }
    push2(&parts, &used, hours);
    magnitude %= 3600;
    if (magnitude != 0) {
        parts[used] = ':';
        used += 1;
        push2(&parts, &used, magnitude / 60);
        magnitude %= 60;
        if (magnitude != 0) {
            parts[used] = ':';
            used += 1;
            push2(&parts, &used, magnitude);
        }
    }
    const inner = if (east >= 0) "+" else "-";
    const outer = if (east >= 0) "-" else "+";
    var at: usize = 0;
    for ([_][]const u8{ "<", inner, parts[0..used], ">", outer, parts[0..used] }) |piece| {
        @memcpy(out[at..][0..piece.len], piece);
        at += piece.len;
    }
    return @intCast(at);
}

/// What a client is told when a statement is ended by its timer or by a
/// cancel request (PostgreSQL's ProcessInterrupts), on either lane.
const statement_timeout_text = "canceling statement due to statement timeout";
const cancel_request_text = "canceling statement due to user request";
const lock_timeout_text = "canceling statement due to lock timeout";

/// One-time deadlock check delay (PostgreSQL's default deadlock_timeout).
pub const deadlock_timeout_ms: u32 = 1000;

/// Settings this store implements; the engine owns the others it knows
/// (transaction_*, default_transaction_*, search_path, placeholders).
const Parameter = enum { lock_timeout, statement_timeout, idle_in_transaction_session_timeout, transaction_timeout, deadlock_timeout, timezone, xmloption, application_name, client_encoding, client_min_messages, standard_conforming_strings, datestyle, intervalstyle, extra_float_digits, default_table_access_method, default_tablespace, server_version, server_encoding, integer_datetimes, xmlbinary, server_version_num };

/// IntervalStyle by name, any case.
fn intervalStyle(value: []const u8) ?IntervalStyle {
    inline for (@typeInfo(IntervalStyle).@"enum".field_names) |name| {
        if (sameInsensitive(value, name)) return @field(IntervalStyle, name);
    }
    return null;
}

/// check_application_name: at most NAMEDATALEN - 1 bytes of whole UTF-8
/// characters, then pg_clean_ascii (bytes outside 32..126 as \xHH).
fn cleanApplicationName(value: []const u8, out: *[application_name_bytes]u8) u16 {
    const kept = clippedName(value);
    const hex = "0123456789abcdef";
    var length: usize = 0;
    for (value[0..kept]) |byte| {
        if (byte >= 32 and byte <= 126) {
            out[length] = byte;
            length += 1;
        } else {
            out[length..][0..4].* = .{ '\\', 'x', hex[byte >> 4], hex[byte & 15] };
            length += 4;
        }
    }
    return @intCast(length);
}

/// pg_mbcliplen(value, NAMEDATALEN - 1): whole characters only.
fn clippedName(value: []const u8) usize {
    if (value.len <= 63) return value.len;
    var length: usize = 63;
    while (length > 0 and (value[length] & 0xc0) == 0x80) length -= 1;
    return length;
}

/// Names a connection remembers from its startup packet (role settings
/// never override them).
const startup_names_bytes = 512;

/// Bytes of one startup `options` item (an unescaped `-c name=value`).
const startup_option_bytes = 4096;

/// pg_split_opts: white-space separated items, `\` escaping the next byte.
const StartupOptions = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *StartupOptions, out: *[startup_option_bytes]u8) error{ProgramLimitExceeded}!?[]const u8 {
        while (self.at < self.text.len and whitespace(self.text[self.at])) self.at += 1;
        if (self.at == self.text.len) return null;
        var length: usize = 0;
        while (self.at < self.text.len and !whitespace(self.text[self.at])) {
            if (self.text[self.at] == '\\' and self.at + 1 < self.text.len) self.at += 1;
            if (length == out.len) return error.ProgramLimitExceeded;
            out[length] = self.text[self.at];
            length += 1;
            self.at += 1;
        }
        return out[0..length];
    }
};

/// Read-only (internal) settings: SET and startup options are 55P02.
fn readOnly(which: Parameter) bool {
    return which == .server_version or which == .server_encoding or which == .integer_datetimes or which == .server_version_num;
}

fn parameter(name: []const u8) ?Parameter {
    inline for (@typeInfo(Parameter).@"enum".field_names) |field| {
        if (sameInsensitive(name, field)) return @field(Parameter, field);
    }
    return null;
}

/// PostgreSQL's canonical spelling, used as the SHOW column name.
fn canonical(which: Parameter) []const u8 {
    return switch (which) {
        .timezone => "TimeZone",
        .datestyle => "DateStyle",
        .intervalstyle => "IntervalStyle",
        else => @tagName(which),
    };
}

fn placementName(raw: []const u8, out: []u8) []const u8 {
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') return raw[1 .. raw.len - 1];
    for (raw, 0..) |byte, index| out[index] = lowerByte(byte);
    return out[0..raw.len];
}

fn parseExtraFloatDigits(raw: []const u8) !i8 {
    const text = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (text.len == 0 or std.mem.indexOfScalar(u8, text, '_') != null) return error.InvalidSettingValue;
    const digits = if (text[0] == '+' or text[0] == '-') text[1..] else text;
    const base: u8 = if (digits.len > 1 and digits[0] == '0')
        (if (digits[1] == 'x' or digits[1] == 'X') 0 else 8)
    else 10;
    const value = std.fmt.parseInt(i8, text, base) catch rounded: {
        // PostgreSQL retries a configuration integer as a double after a
        // decimal point or exponent, then rounds to the nearest even integer.
        var end: usize = if (base == 0) 2 else 0;
        while (end < digits.len) : (end += 1) {
            const byte = digits[end];
            const numeric = if (base == 8) byte >= '0' and byte <= '7' else digitByte(byte);
            const hex_letter = base == 0 and ((byte >= 'a' and byte <= 'f') or (byte >= 'A' and byte <= 'F'));
            if (!numeric and !hex_letter) break;
        }
        if (end == digits.len or (digits[end] != '.' and digits[end] != 'e' and digits[end] != 'E')) return error.InvalidSettingValue;
        const number = std.fmt.parseFloat(f64, text) catch return error.InvalidSettingValue;
        if (!(number > -16 and number < 4)) return error.InvalidSettingValue;
        const floor = @floor(number);
        const fraction = number - floor;
        const below: i8 = @intFromFloat(floor);
        break :rounded if (fraction > 0.5 or (fraction == 0.5 and below & 1 != 0)) below + 1 else below;
    };
    if (value < -15 or value > 3) return error.InvalidSettingValue;
    return value;
}

fn parseMilliseconds(text: []const u8) !u32 {
    var index: usize = 0;
    while (index < text.len and whitespace(text[index])) index += 1;
    var value: u64 = 0;
    const start = index;
    while (index < text.len and text[index] >= '0' and text[index] <= '9') : (index += 1) {
        value = value * 10 + (text[index] - '0');
        if (value > 0x7fffffff) return error.InvalidSettingValue;
    }
    if (index == start) return error.InvalidSettingValue;
    while (index < text.len and whitespace(text[index])) index += 1;
    const unit = text[index..];
    const scale: u64 = if (unit.len == 0 or sameInsensitive(unit, "ms")) 1 else if (sameInsensitive(unit, "s")) 1000 else if (sameInsensitive(unit, "min")) 60000 else if (sameInsensitive(unit, "h")) 3600000 else if (sameInsensitive(unit, "d")) 86400000 else return error.InvalidSettingValue;
    const total = value * scale;
    if (total > 0x7fffffff) return error.InvalidSettingValue;
    return @intCast(total);
}

const guc_timeout_units = [_]struct { name: []const u8, milliseconds: f64 }{
    .{ .name = "d", .milliseconds = 86400000 },
    .{ .name = "h", .milliseconds = 3600000 },
    .{ .name = "min", .milliseconds = 60000 },
    .{ .name = "s", .milliseconds = 1000 },
    .{ .name = "ms", .milliseconds = 1 },
    .{ .name = "us", .milliseconds = 0.001 },
};

fn timeoutNumber(text: []const u8) ?f64 {
    if (text.len == 0 or std.mem.indexOfScalar(u8, text, '_') != null) return null;
    const offset: usize = if (text[0] == '-' or text[0] == '+') 1 else 0;
    const unsigned = text[offset..];
    if (unsigned.len == 0) return null;
    if (std.mem.startsWith(u8, unsigned, "0x") or std.mem.startsWith(u8, unsigned, "0X")) {
        if (std.fmt.parseInt(i64, text, 0)) |number| return @floatFromInt(number) else |_| {}
    } else if (std.mem.indexOfAny(u8, text, ".eE") == null) {
        const base: u8 = if (unsigned.len > 1 and unsigned[0] == '0') 8 else 10;
        const number = std.fmt.parseInt(i64, text, base) catch return null;
        return @floatFromInt(number);
    }
    const number = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(number)) return null;
    return number;
}

fn nearestEven(number: f64) f64 {
    const lower = @floor(number);
    const fraction = number - lower;
    return if (fraction > 0.5 or (fraction == 0.5 and @rem(lower, 2.0) != 0.0)) lower + 1.0 else lower;
}

fn parseGucTimeout(text: []const u8) !u32 {
    const spaces = " \t\n\r\x0b\x0c";
    const source = std.mem.trim(u8, text, spaces);
    const milliseconds = timeoutNumber(source) orelse converted: {
        // Match longer suffixes first, including ms/us before s.
        var index = guc_timeout_units.len;
        while (index != 0) {
            index -= 1;
            const unit = guc_timeout_units[index];
            if (!std.mem.endsWith(u8, source, unit.name)) continue;
            const value = timeoutNumber(std.mem.trimEnd(u8, source[0 .. source.len - unit.name.len], spaces)) orelse return error.InvalidSettingValue;
            const scaled = value * unit.milliseconds;
            if (index + 1 == guc_timeout_units.len) break :converted scaled;
            const next_smaller = guc_timeout_units[index + 1].milliseconds;
            break :converted nearestEven(scaled / next_smaller) * next_smaller;
        }
        return error.InvalidSettingValue;
    };
    const rounded = nearestEven(milliseconds);
    if (!std.math.isFinite(rounded) or rounded < 0 or rounded > 0x7fffffff) return error.InvalidSettingValue;
    return @intFromFloat(rounded);
}

/// PostgreSQL's display: the largest unit that divides the value evenly.
fn formatMilliseconds(value: u32, out: []u8) []const u8 {
    if (value == 0) {
        out[0] = '0';
        return out[0..1];
    }
    const units = [_]struct { scale: u32, name: []const u8 }{
        .{ .scale = 86400000, .name = "d" },  .{ .scale = 3600000, .name = "h" }, .{ .scale = 60000, .name = "min" },
        .{ .scale = 1000, .name = "s" },      .{ .scale = 1, .name = "ms" },
    };
    for (units) |unit| {
        if (value % unit.scale != 0) continue;
        var digits: [16]u8 = undefined;
        var count: usize = 0;
        var number = value / unit.scale;
        while (true) {
            digits[count] = @intCast('0' + number % 10);
            count += 1;
            number /= 10;
            if (number == 0) break;
        }
        for (0..count) |position| out[position] = digits[count - 1 - position];
        @memcpy(out[count..][0..unit.name.len], unit.name);
        return out[0 .. count + unit.name.len];
    }
    unreachable;
}

pub fn Store(comptime Raw: type) type {
    const ProductVersion = struct {
        const product: []const u8 = if (@hasDecl(Raw, "product")) Raw.product else "";
        /// server_version: the release number first, then the product.
        fn reportedVersion(version: PostgresVersion) []const u8 {
            if (comptime product.len == 0) return version.text();
            return switch (version) {
                .pg16 => "16.0 (" ++ product ++ ")",
                .pg18 => server_version ++ " (" ++ product ++ ")",
            };
        }
    };
    const reportedVersion = ProductVersion.reportedVersion;
    // Raw adapters without session values (test doubles) get a unit zone.
    const has_session = @hasDecl(Raw, "Zone");
    const Zone = if (has_session) Raw.Zone else struct {};
    const Settings = SettingsOf(Zone);
    const has_sequences = @hasDecl(Raw, "SequenceSession");
    const SequenceSession = if (has_sequences) Raw.SequenceSession else struct {};
    const has_control = @hasDecl(Raw, "ExecutionControl");
    const ExecutionControl = if (has_control) Raw.ExecutionControl else struct {};
    const ExecutionError = if (@hasDecl(Raw, "SqlError")) Raw.SqlError else anyerror;
    const has_engine_session = @hasDecl(Raw, "SessionState");
    const has_chain_modes = @hasDecl(Raw, "ChainModes");
    // The MySQL dialect layer (Config.mysql_dialect).
    const has_mysql = @hasDecl(Raw, "mysql_dialect_enabled") and Raw.mysql_dialect_enabled;
    const MysqlLayer = if (has_mysql) Raw.MysqlLayer else void;
    const MysqlHook = if (has_mysql) @FieldType(Raw, "host_functions") else void;
    const EngineSession = if (has_engine_session) Raw.SessionState else struct {};
    // Lazy transaction blocks (round 3): BEGIN's modes, the isolation level
    // type and one bit per table the block has read.
    const lazy_blocks = has_engine_session and @hasDecl(Raw, "control") and @hasDecl(Raw, "beginModes") and
        @hasField(Raw, "locks") and @hasField(Raw, "txs") and @hasDecl(Raw, "ReadContext");
    const ControlKind = if (lazy_blocks) @typeInfo(@typeInfo(@TypeOf(Raw.control)).@"fn".return_type.?).error_union.payload else void;
    const LazyModes = if (lazy_blocks) @FieldType(ControlKind, "begin") else void;
    const LazyLevel = if (lazy_blocks) @FieldType(@FieldType(EngineSession, "values"), "isolation") else void;
    const lazy_table_count = if (lazy_blocks) @typeInfo(@FieldType(Raw, "tables")).array.len else 0;
    const LazyTables = [(lazy_table_count + 63) / 64]u64;
    const PrimaryKeyPlans = if (@hasDecl(Raw, "ReadContext") and @hasDecl(Raw.ReadContext, "PrimaryKeyCache")) Raw.ReadContext.PrimaryKeyCache else void;
    const NotificationType = if (has_engine_session) Raw.Notification else struct {};
    const has_read_cache = @hasDecl(Raw, "ReadResultCache") and has_engine_session;
    // Client messages (B11 wave 6): the engine's notice and error records.
    const MessageNotice = if (@hasDecl(Raw, "MessageNotice")) Raw.MessageNotice else void;
    // A session's notices per statement (LIM-20): at least 256 and 32 KiB
    // (object_address's pg_get_object_address loop warns 205 times, 19 KB).
    const Notices = NoticeQueue(@max(if (@hasDecl(Raw, "notice_entries")) Raw.notice_entries else 4, 256), @max(if (@hasDecl(Raw, "notice_bytes")) Raw.notice_bytes else 4 * notice_capacity, 32768));
    const PreparedWal = if (@hasDecl(Raw, "PreparedWal")) Raw.PreparedWal else void;
    return struct {
        const Self = @This();
        pub const CommitFn = *const fn (?*anyopaque, []const u8) anyerror!void;
        pub const PrepareFn = *const fn (?*anyopaque, []const u8) anyerror!u64;
        /// Group commit (server lane, B12 wave 7). StageFn appends a commit
        /// record WITHOUT the stable flush and returns its log sequence;
        /// FlushFn flushes everything appended so far and returns the durable
        /// sequence. Both use the commit context and run under the caller's
        /// writer serialization.
        pub const StageFn = *const fn (?*anyopaque, []const u8) anyerror!u64;
        pub const FlushFn = *const fn (?*anyopaque) anyerror!u64;
        /// Staged commits: at most one per transaction slot.
        pub const staged_capacity = if (@hasDecl(Raw, "transaction_capacity") and @hasDecl(Raw, "publishStagedCommit")) Raw.transaction_capacity else 0;
        const Staged = struct { slot: u16, sequence: u64, connection: *Connection, published: bool = false };
        pub const PreparedOperation = enum { prepare, resolve };
        pub const PreparedCheck = if (PreparedWal != void)
            *const fn (*const Self, *const PreparedWal.Gid, PreparedOperation) anyerror!void
        else void;
        pub const prepared_capacity = if (PreparedWal != void) Raw.transaction_capacity else 0;
        pub const PreparedEntry = if (PreparedWal != void) struct {
            used: bool = false,
            sequence: u64 = 0,
            metadata: PreparedWal.Metadata = undefined,
            slot: ?u16 = null,
        } else void;
        pub const ZoneProvider = struct {
            context: ?*anyopaque = null,
            /// Resolves a zone name; writes the canonical spelling and
            /// returns its length. Unknown names fail (22023).
            lookup: *const fn (?*anyopaque, []const u8, *Zone, *[64]u8) anyerror!usize,
        };

        pub const MysqlWorkspace = if (has_mysql) MysqlLayer.Workspace else void;
        pub const MysqlSessionSlot = if (has_mysql) MysqlLayer.SessionSlot else void;

        /// Turns the MySQL dialect layer on for this store's MySQL
        /// connections. `workspace` (its init ran) is one statement's
        /// memory: stores may share it under one writer gate, and it lives
        /// as long as they do.
        pub fn bindMysqlWorkspace(self: *Self, workspace: *MysqlWorkspace) void {
            if (comptime !has_mysql) return;
            self.mysql_workspace = workspace;
        }

        /// In-place default initialisation (B12 wave 7): the engine's
        /// sql.mem_init, for this store, its connections and the protocol
        /// sessions over them.
        pub const mem_init = if (@hasDecl(Raw, "mem_init")) Raw.mem_init else assign_init;

        /// `self.* = .{}` without embedding the store's default image (the
        /// database's: megabytes, nearly all zero bytes; mem_init.sig).
        pub fn initInPlace(self: *Self) void {
            mem_init.initInPlace(Self, self);
        }

        /// initInPlace on memory that holds only zero bytes (the server's
        /// .bss store, a new cluster region): only the non-zero defaults are
        /// written, so a process does not fault in the whole store at start.
        pub fn initFresh(self: *Self) void {
            mem_init.initFresh(Self, self);
        }

        database: Raw = .{},
        /// Memory of the MySQL dialect layer (bindMysqlWorkspace); without
        /// it MySQL connections read the engine's own small subset.
        mysql_workspace: if (has_mysql) ?*MysqlWorkspace else void = if (has_mysql) null else {},
        /// Optional typed cache bound to this database after recovery. Install
        /// before dispatching readers and keep it alive until they have joined.
        read_result_cache: if (has_read_cache) ?*Raw.ReadResultCache else ?*void = null,
        commit_ctx: ?*anyopaque = null,
        commit_fn: ?CommitFn = null,
        /// Uses the commit context and encode buffer. Returns the stable WAL
        /// sequence assigned to this prepare or resolution frame.
        prepare_fn: ?PrepareFn = null,
        /// Group commit hooks (null: every commit flushes inside commit_fn).
        /// With stage_fn set, an eligible commit appends its record, keeps
        /// its transaction invisible with its locks held, and returns; the
        /// owner flushes OUTSIDE its writer gate (batching concurrent commits
        /// into one flush), then calls publishStagedThrough (or
        /// publishStagedReady, which waits for no reader) under the gate
        /// before acknowledging (flush-before-publication is kept).
        stage_fn: ?StageFn = null,
        flush_fn: ?FlushFn = null,
        staged: [staged_capacity]Staged = undefined,
        staged_head: usize = 0,
        staged_len: usize = 0,
        /// Early lock release (controlled lock violation): a staged commit
        /// publishes at once (versions stamped, row locks released) while
        /// its record is still being flushed. The log is one ordered stream,
        /// so a later commit that used those rows can never be durable
        /// before them. The owner must then hold every reply that could show
        /// undurable state until the log is durable through visible_sequence
        /// (a reply ending outside a transaction block; the committer's own
        /// reply waits for its own record as before). Off: publication waits
        /// for publishStagedThrough (flush-before-publication).
        early_publication: bool = false,
        /// Highest WAL sequence of an early-published commit (atomic store;
        /// readers outside the writer gate load it with acquire ordering).
        visible_sequence: u64 = 0,
        /// A cluster owner may enforce a shared prepared namespace and grant.
        /// Calls run under the same serialization as WAL preparation.
        prepared_check: if (PreparedWal != void) ?PreparedCheck else void = if (PreparedWal != void) null else {},
        prepared_limit: usize = 0,
        /// Physical store identity in this single-database engine. Startup
        /// `database` parameters are session labels and do not change it.
        database_oid: u32 = 5,
        prepared: [prepared_capacity]PreparedEntry = @splat(.{}),
        /// Change-record encode buffer shared by every commit (callers
        /// serialize; persistence reuses its recovery buffer, so any record
        /// written is recoverable).
        encode_buffer: []u8 = &.{},
        durability_required: bool = false,
        /// A failed durable write requires recovery before further writes.
        storage_failed: bool = false,
        /// Monotonic time in nanoseconds, set by the caller before each call
        /// (wait starts, timeouts and deadlock checks use it).
        now_ns: i64 = 0,
        /// Live monotonic clock for running-statement deadlines. Without one,
        /// now_ns remains the deterministic caller-driven clock used by tests.
        monotonic_clock: ?*const fn () i64 = null,
        /// Zero means no work limit. Units count expression/operator/row steps,
        /// not elapsed time. Each connection owns its execution control.
        max_query_work: u64 = 0,
        /// Lazy transaction blocks that have read something (a snapshot to
        /// keep or ACCESS SHARE locks to hold). A writer entering the
        /// exclusive lane materializes them first (materializeLazy).
        lazy_pending: std.atomic.Value(u32) = .init(0),
        /// Opt-in for lazy transaction blocks. Only an embedder that gives
        /// every lazy block with a pending read its slot (materializeLazy on
        /// each, see lazyPending) before another connection's serialized
        /// statement runs may set it, as RAMSQL's server does when a writer
        /// enters its exclusive lane. Otherwise BEGIN takes a slot at once.
        lazy_blocks_enabled: bool = false,

        interrupt_context: ?*anyopaque = null,
        /// May service cancellation I/O, but must not execute SQL/reenter a
        /// database operation. requestCancel is safe from this callback.
        interrupt_poll: ?*const fn (?*anyopaque, u64) void = null,
        /// Wall clock in PostgreSQL-epoch microseconds; null without one
        /// (now() and friends then fail with 0A000).
        wall_clock: ?*const fn () ?i64 = null,
        /// Live sessions of this store authenticated as `role` (PostgreSQL's
        /// CountUserBackends), excluding the connection being bound: the
        /// embedder owns the connection table. Role OIDs belong to one
        /// store's catalog, so an embedder serving several stores counts only
        /// sessions bound to `store`. bindAuthenticatedRole uses it for a
        /// role's CONNECTION LIMIT; without it a role with a positive limit
        /// cannot log in (nothing could enforce it).
        role_sessions: ?*const fn (store: *const Self, role: u32) usize = null,
        /// Live sessions of this store's database, excluding the one being
        /// bound (CountDBConnections), for the database's CONNECTION LIMIT.
        database_sessions: ?*const fn (store: *const Self) usize = null,
        cluster: ?Cluster = null,
        /// The operating system's cryptographic random source (B11 wave 7,
        /// functions lane: gen_random_uuid, uuidv7, pgcrypto's random
        /// functions and random()'s first seed): fills every byte and
        /// returns true, or false when none is available. Null: those
        /// functions raise XX000 "could not generate random values".
        entropy: ?*const fn (out: []u8) bool = null,
        /// Suspends the calling thread (pg_sleep); null waits on the wall
        /// clock instead.
        sleep: ?*const fn (microseconds: u64) void = null,
        /// Named time zones (RAMSQL's zone directory); null = UTC and
        /// POSIX/offset zones only.
        zone_provider: ?ZoneProvider = null,

        /// Zone name -> zone: the provider (exact, then case-insensitive),
        /// built-in UTC, then a POSIX TZ string, as PostgreSQL's pg_tzset.
        fn resolveZone(self: *const Self, name: []const u8, zone: *Zone, spelled: *[64]u8) !usize {
            if (name.len == 0 or name.len > 64) return error.InvalidSettingValue;
            if (self.zone_provider) |provider| {
                if (provider.lookup(provider.context, name, zone, spelled)) |length| {
                    // PostgreSQL JDBC requests UTC at startup. A zoneinfo file
                    // with the same rules can use the cache's built-in UTC profile.
                    if (comptime has_session) {
                        if (same(spelled[0..length], "UTC") and zone.kind == .tzif and Raw.tzif.canonicalUtc(zone.bytes))
                            zone.* = .{};
                    }
                    return length;
                } else |err| {
                    // A full zone cache is a capacity error (53200), not an unknown name.
                    if (err == error.TimeZoneCapacity) return err;
                }
            }
            if (!has_session) return error.InvalidSettingValue;
            if (sameInsensitive(name, "UTC") or sameInsensitive(name, "GMT") or sameInsensitive(name, "Etc/UTC") or sameInsensitive(name, "Zulu")) {
                zone.* = .{};
                const label: []const u8 = if (sameInsensitive(name, "Etc/UTC")) "Etc/UTC" else if (sameInsensitive(name, "GMT")) "GMT" else if (sameInsensitive(name, "Zulu")) "Zulu" else "UTC";
                @memcpy(spelled[0..label.len], label);
                return label.len;
            }
            const rule = Raw.tzif.parsePosix(name) catch return error.InvalidSettingValue;
            zone.* = if (rule.has_dst) .{ .kind = .posix, .posix = rule } else .{ .kind = .fixed, .offset = rule.std_offset, .posix = rule, .named = true };
            for (name, 0..) |byte, index| spelled[index] = upper(byte);
            return name.len;
        }

        fn resolverLookup(context: ?*anyopaque, name: []const u8, zone: *Zone) Raw.SqlError!void {
            const self: *const Self = @ptrCast(@alignCast(context.?));
            var spelled: [64]u8 = undefined;
            _ = self.resolveZone(name, zone, &spelled) catch return error.InvalidParameterValue;
        }

        pub const RoleLoginSecret = struct { password: ?[]const u8, expired: bool, generation: u64 };

        /// A role's stored password for a wire authenticator
        /// (scram.lookupCatalog) from this store's catalog, as
        /// Connection.roleLoginSecret, without a connection: an embedder
        /// routing logins between stores looks a role up in the store the
        /// client asked for before admitting it. Null when no such role
        /// exists. The caller holds the normal store lock.
        pub fn roleLoginSecret(self: *const Self, username: []const u8, buffer: []u8) ?RoleLoginSecret {
            if (comptime !@hasDecl(Raw, "SessionState") or !@hasDecl(Raw, "roleLogin")) return null;
            const login = self.database.roleLogin(username, buffer) orelse return null;
            var expired = false;
            if (login.valid_until) |until| {
                // 'infinity' never expires, with or without a clock.
                const now = self.wallNow();
                expired = until != std.math.maxInt(i64) and (now == null or until < now.?);
            }
            return .{ .password = login.password, .expired = expired, .generation = self.database.roleAuthGeneration() };
        }

        /// Whether `username` names a role of this store's catalog (with or
        /// without LOGIN). The caller holds the normal store lock.
        pub fn roleExists(self: *const Self, username: []const u8) bool {
            if (comptime !@hasDecl(Raw, "SessionState") or !@hasDecl(Raw, "roleLogin")) return false;
            var no_password: [0]u8 = .{};
            return self.database.roleLogin(username, &no_password) != null;
        }

        fn wallNow(self: *const Self) ?i64 {
            const clock = self.wall_clock orelse return null;
            return clock();
        }

        fn storageReady(self: *const Self) !void {
            if (self.storage_failed or (self.durability_required and self.commit_fn == null)) return error.StorageUnavailable;
        }

        /// Read-only transactions publish directly; others persist first.
        /// Deferred constraint triggers fire first (B11 wave 5); without
        /// statement storage (`result`) pending ones are 0A000.
        fn commit(self: *Self, slot: u16, result: ?*Raw.Result) !void {
            return self.commitAs(slot, result, null);
        }

        /// A cluster's other stores, by the registry's index: they keep the
        /// same roles, database attributes and other shared objects, and a
        /// commit that changes them reaches every one (commitShared). Null
        /// for a server with one database.
        pub const Cluster = struct {
            context: ?*const anyopaque = null,
            capacity: usize,
            at: *const fn (?*const anyopaque, usize) ?*Self,
            /// After such a commit is published everywhere: the embedding
            /// reads the databases' names again.
            changed: ?*const fn (?*const anyopaque) void = null,
        };
        pub const cluster_limit = 16;
        const has_shared = @hasDecl(Raw, "mirrorShared");

        fn clusterPeer(self: *const Self, index: usize) ?*Self {
            const cluster = self.cluster orelse return null;
            if (index >= @min(cluster.capacity, cluster_limit)) return null;
            const peer = cluster.at(cluster.context, index) orelse return null;
            return if (peer == self) null else peer;
        }

        /// Commits transaction `slot`, which changed shared objects: this
        /// store's record is the commit point, the others' follow it. Every
        /// record is encoded before the first is written, and each carries
        /// the new version, so a store a crash left behind is brought up to
        /// date from the newest one when the cluster opens (syncCluster).
        /// While any store's last write is in doubt nothing shared changes:
        /// two stores can never hold different changes of one version.
        fn commitShared(self: *Self, slot: u16) !void {
            if (comptime !has_shared) unreachable;
            const db = &self.database;
            var peers: [cluster_limit]?*Self = @splat(null);
            var slots: [cluster_limit]u16 = undefined;
            var payloads: [cluster_limit][]const u8 = undefined;
            var opened: usize = 0;
            var version = db.sharedVersion();
            blk: {
                errdefer {
                    for (peers[0..opened], slots[0..opened]) |held, peer_slot| if (held) |peer| peer.database.abort(peer_slot);
                    db.abort(slot);
                }
                for (0..cluster_limit) |index| if (self.clusterPeer(index)) |peer| {
                    try peer.storageReady();
                    if (peer.staged_len != 0) try peer.settleStaged();
                    version = @max(version, peer.database.sharedVersion());
                };
                try db.stampShared(slot, version + 1);
                for (0..cluster_limit) |index| if (self.clusterPeer(index)) |peer| {
                    slots[opened] = try peer.database.mirrorShared(db, slot);
                    peers[opened] = peer;
                    opened += 1;
                    if (peer.commit_fn != null) payloads[opened - 1] = try peer.database.prepareCommit(slots[opened - 1], peer.encode_buffer);
                };
                const persist = self.commit_fn orelse break :blk;
                const payload = try db.prepareCommit(slot, self.encode_buffer);
                persist(self.commit_ctx, payload) catch |err| {
                    self.storage_failed = true;
                    return err;
                };
            }
            db.publishCommit(slot);
            for (peers[0..opened], slots[0..opened], payloads[0..opened]) |held, peer_slot, payload| {
                const peer = held.?;
                if (peer.commit_fn) |persist| persist(peer.commit_ctx, payload) catch {
                    // Committed all the same: this database takes no more
                    // writes until it is opened again and synchronized.
                    peer.database.abort(peer_slot);
                    peer.storage_failed = true;
                    continue;
                };
                peer.database.publishCommit(peer_slot);
            }
            if (self.cluster) |cluster| if (cluster.changed) |changed| changed(cluster.context);
        }

        /// Makes this store's shared objects those of `source`, durably.
        /// The cluster has not published this store yet, or is opening.
        pub fn adoptShared(self: *Self, source: *Self) !void {
            if (comptime !has_shared) return;
            try self.storageReady();
            const slot = try self.database.mirrorShared(&source.database, null);
            if (self.database.readOnly(slot)) return self.database.publishCommit(slot);
            if (self.commit_fn) |persist| {
                const payload = self.database.prepareCommit(slot, self.encode_buffer) catch |err| {
                    self.database.abort(slot);
                    return err;
                };
                persist(self.commit_ctx, payload) catch |err| {
                    self.database.abort(slot);
                    self.storage_failed = true;
                    return err;
                };
            }
            self.database.publishCommit(slot);
        }

        /// Opening a cluster, before any session: brings every store to the
        /// newest version of the shared objects. Stores written before
        /// databases shared them join when one of them covers the others;
        /// false when their roles differ, and nothing changed: the
        /// embedding then keeps each store to itself (cluster and the
        /// catalog provider's peer stay null).
        pub fn syncCluster(self: *Self) !bool {
            if (comptime !has_shared) return false;
            var newest = self;
            for (0..cluster_limit) |index| if (self.clusterPeer(index)) |peer| {
                if (peer.database.sharedVersion() > newest.database.sharedVersion()) newest = peer;
            };
            if (newest.database.sharedVersion() != 0) {
                if (self.database.sharedVersion() < newest.database.sharedVersion()) try self.adoptShared(newest);
                for (0..cluster_limit) |index| if (self.clusterPeer(index)) |peer| {
                    if (peer.database.sharedVersion() < newest.database.sharedVersion()) try peer.adoptShared(newest);
                };
                return true;
            }
            var any = self.database.sharedObjects();
            for (0..cluster_limit) |index| if (self.clusterPeer(index)) |peer| {
                any = any or peer.database.sharedObjects();
                if (!newest.database.sharedCovers(&peer.database)) newest = peer;
            };
            if (!any) return true;
            if (newest != self and !newest.database.sharedCovers(&self.database)) return false;
            for (0..cluster_limit) |index| if (self.clusterPeer(index)) |peer| {
                if (peer != newest and !newest.database.sharedCovers(&peer.database)) return false;
            };
            try newest.storageReady();
            const slot = try newest.database.beginInternal();
            {
                errdefer newest.database.abort(slot);
                for (0..cluster_limit) |index| if (newest.clusterPeer(index)) |peer| try newest.database.adoptDatabaseAcl(slot, &peer.database);
            }
            try newest.commitShared(slot);
            return true;
        }

        /// CREATE DATABASE, before the embedding lists database `oid`.
        pub fn storeDatabaseAttributes(self: *Self, oid: u32, attributes: *const Raw.DatabaseAttributes) !void {
            try self.storageReady();
            const slot = try self.database.beginInternal();
            {
                errdefer self.database.abort(slot);
                try self.database.insertDatabaseAttributes(slot, oid, attributes);
            }
            try self.commitShared(slot);
        }

        /// After DROP DATABASE and when a cluster opens: what is kept about
        /// databases that are gone goes.
        pub fn forgetDatabases(self: *Self, context: ?*const anyopaque, live: *const fn (?*const anyopaque, u32) bool) !void {
            try self.storageReady();
            const slot = try self.database.beginInternal();
            const any = self.database.forgetDatabases(slot, context, live) catch |err| {
                self.database.abort(slot);
                return err;
            };
            if (!any) return self.database.publishCommit(slot);
            try self.commitShared(slot);
        }

        /// `stager`: the connection whose statement or COMMIT ends here, when
        /// that is the last work of its protocol frame (implicit statement,
        /// COMMIT, Sync, COPY end); it may then be staged (group commit).
        fn commitAs(self: *Self, slot: u16, result: ?*Raw.Result, stager: ?*Connection) !void {
            const db = &self.database;
            if (@hasDecl(@TypeOf(db.*), "fireDeferredTriggers")) {
                if (result) |storage| {
                    db.fireDeferredTriggers(slot, storage) catch |err| {
                        db.abort(slot);
                        return err;
                    };
                } else if (db.deferredTriggersPending(slot)) {
                    db.abort(slot);
                    return error.UnsupportedStatement;
                }
            }
            // Deferred constraints (SQL COMMIT checks) fail the commit and
            // roll the transaction back, durable or not.
            if (@hasDecl(@TypeOf(db.*), "deferredViolation")) db.deferredViolation(slot) catch |err| {
                db.abort(slot);
                return err;
            };
            // ON COMMIT actions of temporary tables, inside the committing
            // transaction (B11 wave 5): a failure rolls it back.
            if (@hasDecl(@TypeOf(db.*), "preCommit")) db.preCommit(slot) catch |err| {
                db.abort(slot);
                return err;
            };
            if (db.readOnly(slot)) {
                db.publishCommit(slot);
                return;
            }
            self.storageReady() catch |err| {
                db.abort(slot);
                return err;
            };
            if (comptime has_shared) if (db.sharedChanged(slot) and (self.cluster != null or db.sharedVersion() != 0)) return self.commitShared(slot);
            if (self.commit_fn) |persist| {
                if (self.encode_buffer.len == 0) {
                    db.abort(slot);
                    return error.InvalidCommitBatch;
                }
                const payload = db.prepareCommit(slot, self.encode_buffer) catch |err| {
                    db.abort(slot);
                    return err;
                };
                if (comptime staged_capacity != 0) if (stager) |connection| if (self.stage_fn) |stage| {
                    if (self.staged_len < staged_capacity and connection.staged_sequence == 0 and db.stageableCommit(slot)) {
                        const sequence = stage(self.commit_ctx, payload) catch |err| {
                            db.abort(slot);
                            self.storage_failed = true;
                            return err;
                        };
                        db.markCommitStaged(slot);
                        if (self.early_publication) {
                            // Before the versions become visible: a reader
                            // that sees them also sees this sequence.
                            @atomicStore(u64, &self.visible_sequence, sequence, .release);
                            db.publishStagedCommit(slot);
                        }
                        self.staged[(self.staged_head + self.staged_len) % staged_capacity] = .{ .slot = slot, .sequence = sequence, .connection = connection, .published = self.early_publication };
                        self.staged_len += 1;
                        connection.staged_sequence = sequence;
                        return;
                    }
                };
                // Synchronous path. Its flush also covers earlier staged
                // records, which publish when their owners next hold the gate:
                // they are concurrent with this commit (they hold their own
                // row and table locks), so either visibility order is a valid
                // serialization and replay in log order reaches the same state.
                persist(self.commit_ctx, payload) catch |err| {
                    db.abort(slot);
                    self.storage_failed = true;
                    return err;
                };
            }
            db.publishCommit(slot);
        }

        /// Staged commits waiting for their flush (group commit).
        pub fn stagedCount(self: *const Self) usize {
            return self.staged_len;
        }

        /// Publish every staged commit whose record is durable (sequence <=
        /// durable). Caller holds the writer serialization and has flushed
        /// the log through `durable`. Each publication runs under its own
        /// connection's session. After a storage failure nothing staged may
        /// publish: every staged commit is aborted instead.
        pub fn publishStagedThrough(self: *Self, durable: u64) void {
            if (comptime staged_capacity == 0) return;
            while (true) {
                const waiting = self.publishStagedReady(durable);
                if (waiting == 0) return;
                self.database.awaitReaders(waiting);
            }
        }

        /// publishStagedThrough without waiting for readers: a commit whose
        /// tables a long read is reading stays staged, and the others
        /// publish past it. In log order otherwise. Staged commits are
        /// concurrent (each still holds its row and table locks, and none
        /// has seen another's rows), so either visibility order is a valid
        /// serialization and replay in log order reaches the same state.
        /// Returns the tables whose readers the commits that stay wait for
        /// (0: none stays), for the owner to wait outside its gate.
        pub fn publishStagedReady(self: *Self, durable: u64) u64 {
            if (comptime staged_capacity == 0) return 0;
            if (self.storage_failed) {
                self.failStaged();
                return 0;
            }
            var waiting: u64 = 0;
            var kept: usize = 0;
            for (0..self.staged_len) |offset| {
                const entry = self.staged[(self.staged_head + offset) % staged_capacity];
                // Nothing becomes visible before its record is durable.
                const blocked: u64 = if (entry.sequence > durable or entry.published) 0 else self.database.publicationBlocked(entry.slot);
                if (entry.sequence > durable or blocked != 0) {
                    self.staged[(self.staged_head + kept) % staged_capacity] = entry;
                    kept += 1;
                    waiting |= blocked;
                    continue;
                }
                if (!entry.published) {
                    _ = entry.connection.db();
                    self.database.publishStagedCommit(entry.slot);
                }
                entry.connection.settled();
            }
            self.staged_len = kept;
            return waiting;
        }

        /// The flush of staged records failed (or storage failed before it
        /// was proven): none may publish or be acknowledged. Their records
        /// may still be durable; storage stays failed until recovery.
        pub fn failStaged(self: *Self) void {
            if (comptime staged_capacity == 0) return;
            self.storage_failed = true;
            while (self.staged_len != 0) {
                const entry = self.staged[self.staged_head];
                self.staged_head = (self.staged_head + 1) % staged_capacity;
                self.staged_len -= 1;
                // An early-published commit cannot be undone: it stays in
                // memory unacknowledged, and with storage failed nothing
                // that could show it is acknowledged either (the owner's
                // durability wait fails).
                if (!entry.published) {
                    _ = entry.connection.db();
                    self.database.abort(entry.slot);
                }
                entry.connection.staged_failed = true;
                entry.connection.settled();
            }
        }

        /// Synchronous settlement under the writer serialization: flush
        /// everything appended, then publish. Used before a checkpoint and
        /// defensively when a connection with a staged commit continues.
        pub fn settleStaged(self: *Self) !void {
            if (self.staged_len == 0) return;
            const flush = self.flush_fn orelse {
                self.failStaged();
                return error.StorageUnavailable;
            };
            const durable = flush(self.commit_ctx) catch |err| {
                self.failStaged();
                return err;
            };
            self.publishStagedThrough(durable);
            if (self.staged_len != 0) {
                self.failStaged();
                return error.StorageUnavailable;
            }
        }

        fn preparedIndex(self: *const Self, gid: *const PreparedWal.Gid) ?usize {
            for (&self.prepared, 0..) |*entry, index| if (entry.used and entry.metadata.gid.eql(gid)) return index;
            return null;
        }

        pub fn hasPreparedGid(self: *const Self, gid: *const PreparedWal.Gid) bool {
            return self.preparedIndex(gid) != null;
        }

        pub fn preparedCount(self: *const Self) usize {
            var count: usize = 0;
            for (&self.prepared) |*entry| count += @intFromBool(entry.used);
            return count;
        }

        fn freePrepared(self: *const Self, gid: *const PreparedWal.Gid) !usize {
            if (self.preparedIndex(gid) != null) return error.DuplicateObject;
            for (&self.prepared, 0..) |*entry, index| if (!entry.used) return index;
            return error.TransactionCapacity;
        }

        fn flushPrepared(self: *Self, payload: []const u8) !u64 {
            try self.storageReady();
            const persist = self.prepare_fn orelse return error.ObjectNotInPrerequisiteState;
            const sequence = persist(self.commit_ctx, payload) catch |err| {
                self.storage_failed = true;
                return err;
            };
            if (sequence == 0) {
                self.storage_failed = true;
                return error.InvalidCommitBatch;
            }
            return sequence;
        }

        fn prepareTransaction(self: *Self, slot: u16, gid: PreparedWal.Gid) !void {
            // PostgreSQL checks temporary objects first (0A000, B11 wave 5).
            if (comptime @hasDecl(Raw, "touchedTemporaryObjects")) if (self.database.touchedTemporaryObjects(slot)) return error.UnsupportedStatement;
            if (self.prepared_limit == 0 or self.prepare_fn == null) return error.ObjectNotInPrerequisiteState;
            // Its shared changes would have to be prepared in every store.
            if (comptime has_shared) if (self.cluster != null and self.database.sharedChanged(slot)) return error.UnsupportedStatement;
            const index = try self.freePrepared(&gid);
            if (self.prepared_check) |check| try check(self, &gid, .prepare);
            if (self.preparedCount() >= self.prepared_limit or self.preparedCount() + 1 >= prepared_capacity) return error.TransactionCapacity;
            const at = self.wallNow() orelse return error.UnsupportedStatement;
            const payload = try self.database.prepareTransactionPayload(slot, gid, self.database_oid, at, self.encode_buffer);
            const metadata = (try PreparedWal.decode(payload)).prepare.metadata;
            const sequence = try self.flushPrepared(payload);
            self.database.detachPrepared(slot);
            self.prepared[index] = .{ .used = true, .sequence = sequence, .metadata = metadata, .slot = slot };
        }

        fn resolvePrepared(self: *Self, gid: PreparedWal.Gid, should_commit: bool) !void {
            if (self.prepared_check) |check| try check(self, &gid, .resolve);
            const index = self.preparedIndex(&gid) orelse return error.UndefinedObject;
            const entry = &self.prepared[index];
            if (!self.database.canResolvePrepared(entry.metadata.owner)) return error.InsufficientPrivilege;
            if (entry.metadata.database != self.database_oid) return error.UnsupportedStatement;
            const slot = entry.slot orelse return error.ObjectNotInPrerequisiteState;
            const payload = try PreparedWal.encodeDecision(self.encode_buffer, &.{ .gid = gid, .prepare_sequence = entry.sequence, .commit = should_commit });
            _ = try self.flushPrepared(payload);
            if (should_commit) self.database.publishPrepared(slot) else self.database.abort(slot);
            entry.* = .{};
        }

        /// Startup records only ledger metadata until its decision or EOF.
        /// The caller owns the positioned WAL coordinates for this entry.
        pub fn rememberPrepared(self: *Self, payload: PreparedWal.Prepared, sequence: u64) !usize {
            if (sequence == 0 or payload.metadata.database != self.database_oid) return error.ChangeRecordConflict;
            const index = self.freePrepared(&payload.metadata.gid) catch |err| switch (err) {
                error.DuplicateObject => return error.ChangeRecordConflict,
                else => return err,
            };
            try self.database.validatePrepared(payload);
            self.prepared[index] = .{ .used = true, .sequence = sequence, .metadata = payload.metadata };
            return index;
        }

        pub fn recoveredDecisionIndex(self: *const Self, decision: PreparedWal.Decision) !usize {
            const index = self.preparedIndex(&decision.gid) orelse return error.ChangeRecordConflict;
            const entry = &self.prepared[index];
            if (entry.sequence != decision.prepare_sequence or entry.slot != null) return error.ChangeRecordConflict;
            return index;
        }

        pub fn restorePreparedEntry(self: *Self, index: usize, payload: PreparedWal.Prepared) !void {
            const entry = &self.prepared[index];
            if (!entry.used or entry.slot != null or !entry.metadata.gid.eql(&payload.metadata.gid) or
                entry.metadata.owner != payload.metadata.owner or entry.metadata.database != payload.metadata.database or
                entry.metadata.prepared_at != payload.metadata.prepared_at) return error.ChangeRecordConflict;
            entry.slot = try self.database.restorePrepared(payload);
        }

        pub fn resolveRecoveredPrepared(self: *Self, index: usize, should_commit: bool) !void {
            const entry = &self.prepared[index];
            if (!entry.used) return error.ChangeRecordConflict;
            if (should_commit) self.database.publishPrepared(entry.slot orelse return error.ChangeRecordConflict)
            else if (entry.slot) |slot| self.database.abort(slot);
            entry.* = .{};
        }

        pub const Pending = struct {
            active: bool = false,
            fingerprint: u64 = 0,
            /// The parked statement runs in an implicit (autocommit) transaction.
            implicit: bool = false,
            wake_epoch: u64 = 0,
            wait_start_ns: i64 = 0,
            deadlock_check_ns: i64 = 0,
            deadlock_checked: bool = false,
            lock_deadline_ns: ?i64 = null,
            statement_deadline_ns: ?i64 = null,
            /// Transactions waited for; a different set is a new lock wait
            /// with its own deadlock check and lock_timeout, as in PostgreSQL.
            waits: Raw.LockSet = .{},
            /// A COPY FROM row is parked on a key wait: the built row is
            /// Connection.copy_row (inflight); copyResume re-checks it.
            copy: bool = false,
            /// Rows the parked COPY had inserted before the blocked one.
            rows_done: usize = 0,
            /// The parked statement may end its transaction (a top-level
            /// CALL / DO run non-atomically; proc-tx, B11 wave 5).
            nonatomic: bool = false,
        };

        const SavedSettings = struct { current: Settings, base: Settings };
        const ReportedValue = struct { bytes: [reported_value_bytes]u8 = @splat(0), len: u16 = 0, valid: bool = false };

        /// Count of lazy blocks a writer must materialize before it runs.
        pub fn lazyPending(self: *const Self) u32 {
            return self.lazy_pending.load(.acquire);
        }

        pub const Connection = struct {
            pub const detached_primary_key = if (@hasDecl(Raw, "ReadContext")) @hasDecl(Raw.ReadContext, "primaryKeyMatches") else false;
            pub const detached_cached_primary_key = if (@hasDecl(Raw, "ReadContext")) @hasDecl(Raw.ReadContext, "runCachedPrimaryKey") else false;
            pub const DetachedKeyView = if (@hasDecl(Raw, "ReadContext") and @hasDecl(Raw.ReadContext, "cachedPrimaryKeyView")) Raw.ReadContext.PrimaryKeyView else void;

            pub const Result = Raw.Result;
            const has_result_scans = @hasDecl(Raw, "ResultScan") and @hasDecl(Raw, "statementStreaming");
            pub const simple_query_batches = @hasDecl(Raw, "preflightPostgresBatch");
            /// BEGIN's transaction modes (lazy blocks; void without them).
            pub const LazyBeginModes = LazyModes;

            const SimpleQueryBatch = struct {
                statement_us: ?i64,
                implicit: bool = false,
            };

            /// The T-SQL front end (core/sql/tsql.sig), for a TDS session.
            pub const tsql = if (@hasDecl(Raw, "tsql")) Raw.tsql else void;
            /// The TDS codec hands its batches to this (src/db/tds.sig).
            pub const runs_tsql = @hasDecl(Raw, "tsql");
            pub const TsqlRunner = if (runs_tsql) tsql.Runner(Self, .{}) else void;

            pub const mem_init = Self.mem_init;

            /// `self.* = .{ .store = store, .id = id }` without embedding the
            /// connection's default image (its engine session, notices and
            /// settings; mem_init.sig).
            pub fn initInPlace(self: *Connection, store: *Self, id: u64) void {
                Self.mem_init.initInPlaceWith(Connection, self, .{ .store = store, .id = id });
            }

            store: *Self,
            id: u64,
            dialect: Dialect = .postgres,
            /// A failed statement undoes itself only and leaves its
            /// transaction usable (SQL Server with XACT_ABORT OFF); set by
            /// tsql_runner.sig around each statement it runs.
            statement_rollback: bool = false,
            postgres_version: PostgresVersion = .pg18,
            failed: bool = false,
            autocommit: bool = true,
            /// The characteristics COMMIT / ROLLBACK AND CHAIN began the
            /// open block with (null: the session defaults).
            chain_modes: if (has_chain_modes) ?Raw.ChainModes else ?void = null,
            /// Transaction slot (explicit block or a parked implicit statement).
            tx: ?u16 = null,
            in_transaction: bool = false,
            simple_query_batch: ?SimpleQueryBatch = null,
            postgres_extended_implicit: bool = false,
            /// Statements run in the open implicit extended group: from the
            /// second on, PostgreSQL's XACT_FLAGS_PIPELINING (the group is
            /// a transaction block to PreventInTransactionBlock, and LOCK,
            /// SET LOCAL see one).
            extended_statements: u32 = 0,
            /// A detached read ran in the open extended group before any
            /// serialized statement: PostgreSQL has set XACT_FLAGS_PIPELINING.
            extended_detached_read: bool = false,
            /// The running statement is its implicit group's first (run's
            /// `outside_block` option).
            outside_block: bool = false,
            /// Opt-in immutable autocommit SELECT route. The caller owns the
            /// context and excludes ALL storage mutations for the entire codec
            /// call, including result formatting. Never set for transaction,
            /// prepared-portal, COPY or session-control execution.
            read_context: if(@hasDecl(Raw,"ReadContext")) ?*Raw.ReadContext else ?*void = null,
            /// Effective settings, the session value SET (non-LOCAL) writes,
            /// the values at transaction start and the startup values.
            settings: Settings = .{},
            base: Settings = .{},
            tx_start: Settings = .{},
            startup: Settings = .{},
            saved: [Raw.savepoint_capacity]SavedSettings = undefined,
            saved_len: usize = 0,
            pending: Pending = .{},
            cancel_requested: bool = false,
            running_statement: bool = false,
            result_scan: if (has_result_scans) Raw.ResultScan else void = if (has_result_scans) .{} else {},
            result_scan_requested: bool = false,
            result_scan_implicit: bool = false,
            result_output_active: bool = false,
            result_scan_error: ?anyerror = null,
            execution: ExecutionControl = .{},
            execution_deadline_ns: ?i64 = null,
            transaction_deadline_ns: ?i64 = null,
            /// Notices of the running statement until they are sent
            /// (messages lane: every one, in order, with its fields).
            notices: Notices = .{},
            /// Savepoint depth of the last ROLLBACK TO, for the codec's portals.
            rolled_back_to: ?usize = null,
            /// Wall-clock start of the open (or implicit) transaction and of
            /// the current statement, PostgreSQL-epoch microseconds.
            transaction_us: ?i64 = null,
            statement_us: ?i64 = null,
            /// Values last reported through ParameterStatus.
            reported: [reported_parameters.len]ReportedValue = @splat(.{}),
            /// currval/lastval state of this session.
            sequences: SequenceSession = .{},
            /// Startup `database` (current_database(); information_schema catalogs).
            database_name: [64]u8 = @splat(0),
            mysql_keep_zero: bool = false,
            mysql_last_insert_id: u64 = 0,
            /// The MySQL session (SQL_MODE, user variables, warnings ...).
            mysql: if (has_mysql) ?*MysqlLayer.Session else void = if (has_mysql) null else {},
            /// The statement at hand is PostgreSQL text the MySQL layer made.
            mysql_running: bool = false,
            /// CLIENT_FOUND_ROWS: ROW_COUNT() counts the rows a statement
            /// found, not only those it changed.
            mysql_found_rows: bool = false,
            mysql_hook: MysqlHook = if (has_mysql) null else {},
            database_len: u8 = 0,
            /// Lower-cased names the startup packet set, each ended by a
            /// zero byte: role settings never override them (PGC_S_CLIENT
            /// outranks PGC_S_USER). Names past the capacity are not kept.
            startup_names: [startup_names_bytes]u8 = undefined,
            startup_names_len: u16 = 0,
            /// The open COPY FROM runs in an implicit transaction.
            copy_implicit: bool = false,
            copy_rows: usize = 0,
            /// pg_stat_progress_copy: the bytes and excluded rows of the
            /// open COPY FROM, and its file's size.
            copy_progress: struct { file: bool = false, bytes: u64 = 0, total: u64 = 0, excluded: u64 = 0 } = .{},
            /// The COPY FROM row being inserted (kept while it is parked).
            copy_row: Raw.Row = .{},
            /// Engine session state: transaction-mode defaults, engine
            /// settings, cursors, prepared statements, LISTEN.
            engine_session: EngineSession = .{},
            /// Why a COMMIT inside the running CALL / DO failed (the store's
            /// own error, persistence included), reported for the statement.
            statement_commit_error: ?anyerror = null,
            /// Group commit: this connection's commit record awaits its flush
            /// (0: none). The owner must not acknowledge it, nor run another
            /// request on this connection, until it is published.
            staged_sequence: u64 = 0,
            /// The flush of this connection's staged commit failed: the
            /// commit was aborted and must never be acknowledged.
            staged_failed: bool = false,
            /// A detached read failed this block (PERF-05); the engine scope
            /// failure is applied on the next serialized request.
            deferred_fail_scope: bool = false,
            /// Lazy transaction block (round 3, server lane): an explicit
            /// READ COMMITTED or REPEATABLE READ block begun without a
            /// transaction slot. BEGIN and the COMMIT or ROLLBACK of a block
            /// that has only read never enter the exclusive lane; its reads
            /// run detached with PostgreSQL's snapshot rules (a snapshot per
            /// statement, or the block's snapshot taken by its first
            /// statement). The first statement that needs a transaction
            /// (a write, a lock, FOR UPDATE, a sequence, DDL, SAVEPOINT, SET,
            /// SHOW ...) materializes it: the slot, BEGIN's modes, ACCESS
            /// SHARE on every table read so far and the block's first
            /// snapshot, so nothing it has seen changes.
            lazy_block: bool = false,
            lazy_modes: LazyModes = if (LazyModes == void) {} else .{},
            /// The csn of the block's first statement (REPEATABLE READ reads
            /// at it; it is the slot's transaction snapshot once materialized).
            lazy_snapshot: ?u64 = null,
            lazy_tables: LazyTables = @splat(0),
            /// Counted in Store.lazy_pending.
            lazy_registered: bool = false,
            /// This connection's retained prepared PK plans (round 3), lent
            /// to the reactor's read context for each of its requests. The
            /// owner provides the storage (a server's client slot), so the
            /// connection itself stays small for embedders and stacks.
            primary_key_plans: ?*PrimaryKeyPlans = null,
            /// pg_stat_activity (B12 wave 7, ddl-compat): the running or last
            /// statement's text (track_activity_query_size bytes) and when
            /// the session last changed state (PostgreSQL-epoch us).
            activity_query: [activity_query_bytes]u8 = undefined,
            activity_query_len: u16 = 0,
            state_change_us: ?i64 = null,

            pub const activity_query_bytes = 1024;

            /// This connection as pg_stat_activity shows it (B12 wave 7):
            /// the server adds the client address, port and connection
            /// start, then passes it to Database.activity_registry's visit.
            /// Slices point into the connection.
            pub fn activitySession(self: *const Connection, out: anytype) void {
                out.* = .{};
                if (comptime has_engine_session) {
                    out.pid = @bitCast(self.engine_session.pid);
                    out.engine_session = self.engine_session.id;
                    out.role = self.engine_session.sessionUser();
                    if (comptime @hasField(@TypeOf(out.*), "query_id")) out.query_id = self.engine_session.reportsQueryId();
                }
                out.database_oid = self.store.database_oid;
                out.database = self.database_name[0..self.database_len];
                out.application_name = self.settings.applicationName();
                const running = self.running_statement or self.pending.active;
                out.state = if (running) .active else if (self.in_transaction and self.failed) .idle_in_transaction_aborted else if (self.in_transaction) .idle_in_transaction else .idle;
                out.xact_start_us = if (self.in_transaction or running) self.transaction_us orelse self.statement_us else null;
                out.query_start_us = self.statement_us;
                out.state_change_us = self.state_change_us;
                out.query = self.activity_query[0..self.activity_query_len];
                out.slot = self.tx;
                if (comptime @hasDecl(Raw, "copyProgress") and @hasField(@TypeOf(out.*), "copy")) {
                    if (self.tx) |slot| out.copy = self.store.database.copyProgress(slot);
                    if (out.copy) |*copy| {
                        copy.file = self.copy_progress.file;
                        copy.bytes_processed = self.copy_progress.bytes;
                        copy.bytes_total = self.copy_progress.total;
                        copy.tuples_excluded = self.copy_progress.excluded;
                    }
                }
            }

            /// Keeps the statement's text for pg_stat_activity (clipped on a
            /// UTF-8 boundary below activity_query_bytes, as PostgreSQL).
            fn noteActivity(self: *Connection, source: []const u8) void {
                var length = @min(source.len, activity_query_bytes - 1);
                if (length < source.len) while (length > 0 and source[length] & 0xc0 == 0x80) {
                    length -= 1;
                };
                @memcpy(self.activity_query[0..length], source[0..length]);
                self.activity_query_len = @intCast(length);
                self.state_change_us = self.statement_us;
            }

            pub const Notification = NotificationType;

            /// Log sequence of this connection's staged commit (0: none).
            /// The owner of the connection may look while another thread
            /// publishes: 0 means that thread is done with the connection.
            pub fn stagedSequence(self: *const Connection) u64 {
                return @atomicLoad(u64, &self.staged_sequence, .acquire);
            }

            /// The staged commit was published or failed. The store does
            /// not touch the connection for it after this.
            fn settled(self: *Connection) void {
                @atomicStore(u64, &self.staged_sequence, 0, .release);
            }

            pub fn stagedCommitFailed(self: *const Connection) bool {
                return self.staged_failed;
            }

            /// Read-your-writes: a later request of this connection waits for
            /// its own staged commit (normally the owner has published it
            /// between protocol frames already).
            fn settleOwnStaged(self: *Connection) !void {
                if (self.staged_sequence != 0) try self.store.settleStaged();
                if (self.staged_failed) return error.StorageUnavailable;
            }

            /// The open block's transaction slot (null outside a block).
            fn blockSlot(self: *const Connection) ?u16 {
                return if (self.in_transaction) self.tx else null;
            }

            /// Install the identity verified by the wire authenticator before
            /// exposing the session, with PostgreSQL's login checks
            /// (InitializeSessionUserId, then CheckMyDatabase): no such role
            /// fails authentication; NOLOGIN is error.RoleCannotLogin
            /// (28000); a CONNECTION LIMIT reached by the role's other
            /// sessions is error.TooManyConnectionsForRole (53300, superusers
            /// exempt); no CONNECT on the database is InsufficientPrivilege.
            /// The caller holds the normal store lock.
            pub fn bindAuthenticatedRole(self: *Connection, username: []const u8) !void {
                if (comptime !has_engine_session or !@hasDecl(Raw, "roleLogin")) return error.AuthenticationFailed;
                if (self.id == 0 or self.in_transaction or self.tx != null or self.pending.active or
                    self.engine_session.values.role != 0)
                    return error.AuthenticationFailed;
                var no_password: [0]u8 = .{};
                const login = self.store.database.roleLogin(username, &no_password) orelse return error.AuthenticationFailed;
                if (!login.can_login) return error.RoleCannotLogin;
                if (login.connection_limit >= 0 and !login.superuser) {
                    const limit: usize = @intCast(login.connection_limit);
                    if (limit == 0) return error.TooManyConnectionsForRole;
                    const count = self.store.role_sessions orelse return error.TooManyConnectionsForRole;
                    if (count(self.store, login.oid) >= limit) return error.TooManyConnectionsForRole;
                }
                // CONNECT on the database (checked after authentication, as
                // PostgreSQL's CheckMyDatabase).
                if (comptime @hasDecl(Raw, "connectAllowed")) {
                    if (comptime has_shared) if (self.store.database.databaseAttributes(self.store.database_oid)) |attributes| {
                        // CheckMyDatabase's order: datallowconn for every
                        // role, CONNECT, datconnlimit but for superusers.
                        if (!attributes.allow_connections) return error.DatabaseConnectionsDisabled;
                        if (!self.store.database.connectAllowed(login.oid)) return error.InsufficientPrivilege;
                        if (attributes.connection_limit >= 0 and !login.superuser) {
                            const count = self.store.database_sessions orelse return error.TooManyConnectionsForDatabase;
                            if (count(self.store) >= attributes.connection_limit) return error.TooManyConnectionsForDatabase;
                        }
                    };
                    if (!self.store.database.connectAllowed(login.oid)) return error.InsufficientPrivilege;
                }
                self.engine_session.session_role = login.oid;
                self.engine_session.authenticated = true;
            }

            /// A role's stored password for a wire authenticator
            /// (scram.lookupCatalog): rolpassword copied into `buffer`,
            /// whether VALID UNTIL has passed on the store's wall clock (a
            /// finite VALID UNTIL and no clock counts as expired), and
            /// the catalog's role-authentication generation. Null when no
            /// such role exists. The caller holds the normal store lock.
            pub fn roleLoginSecret(self: *Connection, username: []const u8, buffer: []u8) ?LoginSecret {
                return self.store.roleLoginSecret(username, buffer);
            }

            pub const LoginSecret = RoleLoginSecret;

            /// The database named at startup ("postgres" by default).
            pub fn databaseName(self: *const Connection) []const u8 {
                return if (self.database_len == 0) "postgres" else self.database_name[0..self.database_len];
            }

            /// Startup parameters have been parsed and the wire identity is
            /// final. Install the role's defaults before the first query.
            pub fn finalizePostgresLogin(self: *Connection) void {
                if (comptime has_engine_session and @hasDecl(Raw, "applyRoleDefaults")) {
                    self.store.database.applyRoleDefaults(&self.engine_session);
                }
                self.applyRoleSettings();
            }

            /// A named Parse: the statement joins the session's prepared
            /// statements (PREPARE's namespace, pg_prepared_statements).
            pub fn registerStatement(self: *Connection, name: []const u8, source: []const u8, oids: []const u32) !void {
                if (comptime !has_engine_session or !@hasDecl(EngineSession, "registerProtocolStatement")) return;
                // The wire session keeps its own statements (up to its own
                // limit, what Bind and Execute use): one the engine's
                // catalog has no room for (Config.prepared_statements /
                // prepared_text_bytes / prepared_bytes) still runs, it is
                // only left out of pg_prepared_statements and EXECUTE.
                self.engine_session.registerProtocolStatement(name, source, oids, self.store.wallNow()) catch |err| switch (err) {
                    error.SessionCapacity => {},
                    else => return err,
                };
            }

            /// Close (or replacement) of a named protocol statement.
            pub fn closeStatement(self: *Connection, name: []const u8) void {
                if (comptime !has_engine_session or !@hasDecl(EngineSession, "dropProtocolStatement")) return;
                self.engine_session.dropProtocolStatement(name);
            }

            /// Backend pid reported with this session's NOTIFY (codec-set).
            pub fn setBackendPid(self: *Connection, pid: u32) void {
                if (comptime has_engine_session) self.engine_session.pid = pid;
            }

            /// The next committed notification for this session, between
            /// transactions only (PostgreSQL never delivers inside a block).
            pub fn takeNotification(self: *Connection, out: *NotificationType) bool {
                if (comptime !has_engine_session) return false;
                if (self.id == 0 or self.in_transaction or self.pending.active) return false;
                if (comptime @hasField(@TypeOf(self.engine_session), "listener")) {
                    // Most connections never LISTEN. Leave the shared SQL
                    // session untouched when ReadyForQuery runs under a read grant.
                    if (self.engine_session.listener == null) return false;
                }
                return self.db().takeNotification(out);
            }

            fn providerShow(context: ?*anyopaque, name: []const u8, out: []u8) ?usize {
                const self: *Connection = @ptrCast(@alignCast(context.?));
                const which = parameter(name) orelse return null;
                var buffer: [128]u8 = undefined;
                const value = self.showValue(which, &buffer);
                if (value.len > out.len) return null;
                @memcpy(out[0..value.len], value);
                return value.len;
            }

            fn providerSet(context: ?*anyopaque, name: []const u8, value: []const u8, local: bool, reset: bool) ExecutionError!bool {
                const self: *Connection = @ptrCast(@alignCast(context.?));
                const which = parameter(name) orelse return false;
                self.setParameter(which, local, reset, value) catch |err| return switch (err) {
                    error.UnsupportedStatement => error.UnsupportedStatement,
                    error.UndefinedSetting => error.UndefinedSetting,
                    error.ObjectNotInPrerequisiteState => error.ObjectNotInPrerequisiteState,
                    else => error.InvalidSettingValue,
                };
                if (comptime has_session and @hasField(Raw.SessionValues, "extra_float_digits")) {
                    if (which == .extra_float_digits) self.store.database.session.extra_float_digits = self.settings.extra_float_digits;
                }
                // The statement that sets them prints with them (a function
                // body, set_config in a select list).
                if (comptime has_session and @hasField(Raw.SessionValues, "interval_style")) {
                    if (which == .intervalstyle) self.store.database.session.interval_style = @enumFromInt(@intFromEnum(self.settings.interval_style));
                }
                if (comptime has_session and @hasField(Raw.SessionValues, "date_style")) {
                    if (which == .datestyle) self.store.database.session.date_style = .{ .style = @enumFromInt(@intFromEnum(self.settings.date_style)), .order = @enumFromInt(@intFromEnum(self.settings.date_order)) };
                }
                return true;
            }

            /// SET [LOCAL] / RESET / set_config of a store setting, with
            /// PostgreSQL's errors (guc.c) and notices.
            fn setParameter(self: *Connection, which: Parameter, local: bool, reset: bool, value: []const u8) !void {
                if (readOnly(which)) return self.describedState(error.ObjectNotInPrerequisiteState, "55P02", "parameter \"{s}\" cannot be changed", .{canonical(which)});
                self.applySet(which, local, reset, value) catch |err| return switch (err) {
                    error.InvalidSettingValue => if (which == .datestyle) self.dateStyleFailure(value) else self.invalidSetting(which, value),
                    else => err,
                };
                // check_application_name keeps NAMEDATALEN - 1 bytes.
                if (which == .application_name and !reset and clippedName(value) < value.len) {
                    var notice: [1024]u8 = undefined;
                    const text = std.fmt.bufPrint(&notice, "identifier \"{s}\" will be truncated to \"{s}\"", .{ value, value[0..clippedName(value)] }) catch "identifier will be truncated";
                    self.queueNotice(.notice, "42622", .{ text, "", "", "" });
                }
            }

            /// SET [LOCAL] of a store setting (DEFAULT when `reset`).
            fn applySet(self: *Connection, which: Parameter, local: bool, reset: bool, value: []const u8) !void {
                var next = self.settings;
                if (reset) {
                    try self.assign(&next, which, "", true);
                    restore(&next, &self.startup, which);
                } else try self.assign(&next, which, value, false);
                if (local) {
                    // Outside a block SET LOCAL has no effect (PostgreSQL warns).
                    if (self.in_transaction) self.settings = next;
                } else {
                    self.settings = next;
                    restore(&self.base, &next, which);
                }
                if (which == .transaction_timeout) self.refreshTransactionTimeout();
                if (comptime has_session) if (which == .xmloption) {
                    self.store.database.session.xml_document = self.settings.xml_document;
                };
                if (comptime has_session) if (which == .xmlbinary) {
                    self.store.database.session.xml_binary_hex = self.settings.xml_binary_hex;
                };
                if (comptime has_session) if (which == .standard_conforming_strings) {
                    self.store.database.session.nonstandard_strings = self.settings.nonstandard_strings;
                };
            }

            pub const CopyInfo = Raw.CopyInfo;
            pub const copy_line_bytes = Raw.copy_line_bytes;
            pub const sql_transaction_controls = true;

            pub const parameter_value_bytes = reported_value_bytes;

            pub fn reportedParameters() []const []const u8 {
                return &reported_parameters;
            }

            /// standard_conforming_strings: how '...' scans (the wire
            /// layer splits a simple Query with it).
            pub fn standardConformingStrings(self: *const Connection) bool {
                return !self.settings.nonstandard_strings;
            }

            /// The encoding this session's client text converts from and to
            /// (sql.encoding's number; UTF8: none).
            pub fn clientEncoding(self: *const Connection) u8 {
                return self.settings.client_encoding.conversion();
            }

            /// Current value of reported_parameters[index].

            pub fn parameterValue(self: *const Connection, index: usize, out: *[parameter_value_bytes]u8) []const u8 {
                const value: []const u8 = switch (index) {
                    0 => self.settings.applicationName(),
                    1 => self.settings.client_encoding.label(),
                    5 => "UTF8",
                    2 => self.settings.dateStyle(),
                    3 => "on",
                    7 => if (self.settings.nonstandard_strings) "off" else "on",
                    4 => @tagName(self.settings.interval_style),
                    6 => reportedVersion(self.postgres_version),
                    8 => self.settings.timeZone(),
                    else => "",
                };
                @memcpy(out[0..value.len], value);
                return out[0..value.len];
            }

            /// Bit i set: reported_parameters[i] changed since the last call
            /// (all bits on the first call). Marks them reported.
            pub fn takeParameterChanges(self: *Connection) u16 {
                var mask: u16 = 0;
                for (&self.reported, 0..) |*entry, index| {
                    var buffer: [parameter_value_bytes]u8 = undefined;
                    const current = self.parameterValue(index, &buffer);
                    if (!entry.valid or !same(entry.bytes[0..entry.len], current)) {
                        mask |= @as(u16, 1) << @intCast(index);
                        @memcpy(entry.bytes[0..current.len], current);
                        entry.len = @intCast(current.len);
                        entry.valid = true;
                    }
                }
                return mask;
            }

            /// Session values (zone, clocks) for output formatting.
            pub fn valueSession(self: *Connection) *const Raw.SessionValues {
                if(comptime @hasDecl(Raw,"ReadContext")) if(self.read_context) |context| return &context.session;
                const raw = self.db();
                // Catalog names for regproc / regtype text (B11 wave 5).
                if (comptime @hasDecl(Raw, "installOutputHooks")) raw.installOutputHooks();
                return &raw.session;
            }
            pub fn detachedReadEligible(self:*const Connection) bool {
                if (self.resultStreamActive()) return false;
                // Detached reads run as the bootstrap superuser: a session
                // after SET ROLE keeps the serialized (privilege-checked) path.
                if (comptime has_engine_session and @hasField(@TypeOf(self.engine_session), "listener")) {
                    // ReadyForQuery drains a listener's committed queue. The
                    // listener cursor belongs to the serialized SQL path.
                    if (self.engine_session.listener != null) return false;
                }
                return self.detachedIdentity() and self.id!=0 and self.staged_sequence==0 and !self.staged_failed and !self.failed and self.detachedTransactionState() and
                    self.settings.transaction_timeout_ms == 0 and !self.pending.active and !self.running_statement and self.read_context==null and
                    // standard_conforming_strings off: its scanning and
                    // escape warnings belong to the serialized path.
                    !self.settings.nonstandard_strings;
            }
            /// Autocommit, or (PERF-05) an explicit READ COMMITTED block that
            /// has written nothing: its reads take a fresh snapshot each, so
            /// a detached context serves them; the block keeps their ACCESS
            /// SHARE locks (Context.markTableReads).
            fn detachedTransactionState(self:*const Connection) bool {
                if (self.autocommit and !self.in_transaction and self.tx == null) return true;
                if (self.lazy_block) return self.dialect == .postgres and !self.postgres_extended_implicit and
                    self.simple_query_batch == null and !self.deferred_fail_scope;
                if (comptime !@hasDecl(Raw, "detachedTransactionReadable")) return false;
                const slot = self.tx orelse return false;
                return self.in_transaction and self.dialect == .postgres and !self.postgres_extended_implicit and
                    self.simple_query_batch == null and !self.deferred_fail_scope and self.store.database.detachedTransactionReadable(slot);
            }
            fn detachedIdentity(self: *const Connection) bool {
                // A search_path over user schemas resolves names on the
                // serialized path (ddl-dml, wave 4).
                // A session with a temporary schema resolves names into it
                // on the serialized path (B11 wave 5).
                if (comptime has_engine_session) return self.engine_session.values.role == 0 and self.engine_session.sessionUser() == 10 and
                    self.engine_session.values.simplePath() and
                    (if (comptime @hasField(@TypeOf(self.engine_session), "temp_namespace")) self.engine_session.temp_namespace == 0 else true);
                return true;
            }
            /// No global Raw.session installation or mutable zone lookup hook.
            /// A caller using named-zone operations must provide a read-safe
            /// resolver or keep those operations on the serialized path.
            pub fn detachedReadSession(self:*const Connection,execution_control:*ExecutionControl,statement_us:?i64) Raw.SessionValues {
                // Inside a block, now() is the block's start (PERF-05).
                const transaction_us = if (self.in_transaction) self.transaction_us orelse statement_us else statement_us;
                var session: Raw.SessionValues = .{.zone=self.settings.zone,.xml_document=self.settings.xml_document,.xml_binary_hex=self.settings.xml_binary_hex,.transaction_us=transaction_us,.statement_us=statement_us,
                    .clock=self.store.wall_clock,.database=if(self.database_len==0) "postgres" else self.database_name[0..self.database_len],.control=execution_control};
                if (comptime @hasField(Raw.SessionValues, "postgres_version_num")) session.postgres_version_num = self.postgres_version.number();
                if (comptime @hasField(Raw.SessionValues, "entropy")) session.entropy = self.store.entropy;
                if (comptime @hasField(Raw.SessionValues, "sleep")) session.sleep = self.store.sleep;
                if (comptime @hasField(Raw.SessionValues, "monotonic_clock")) session.monotonic_clock = self.store.monotonic_clock;
                if (comptime @hasField(Raw.SessionValues, "extra_float_digits")) session.extra_float_digits = self.settings.extra_float_digits;
                if (comptime @hasField(Raw.SessionValues, "interval_style")) session.interval_style = @enumFromInt(@intFromEnum(self.settings.interval_style));
                if (comptime @hasField(Raw.SessionValues, "date_style")) session.date_style = .{ .style = @enumFromInt(@intFromEnum(self.settings.date_style)), .order = @enumFromInt(@intFromEnum(self.settings.date_order)) };
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "public_schema_on_path")) {
                    session.public_schema_on_path = self.engine_session.values.publicSchemaOnPath();
                }
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "path_first")) {
                    session.path_first = self.engine_session.values.search_path.class.first;
                }
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "row_security")) {
                    session.row_security = self.engine_session.values.row_security;
                }
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "synchronize_seqscans")) {
                    session.synchronize_seqscans = self.dialect == .postgres and self.engine_session.values.synchronize_seqscans;
                }
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "quote_all_identifiers")) {
                    session.quote_all_identifiers = self.engine_session.values.quote_all_identifiers;
                }
                // to_tsvector(text) and friends read it: without it a detached
                // read ignored SET default_text_search_config (tsearch).
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "text_search_config")) {
                    session.text_search_config = Raw.textSearchSetting(self.engine_session.values.text_search_config.slice());
                }
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "settings")) session.settings = &self.engine_session;
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "bytea_escape")) session.bytea_escape = self.byteaEscape();
                if (comptime has_engine_session and @hasField(Raw.SessionValues, "restricted_relation_kinds")) {
                    session.restricted_relation_kinds = self.engine_session.values.restricted_relation_kinds;
                }
                return session;
            }

            /// bytea_output = escape in this session (an engine custom
            /// setting): output of both lanes formats bytea with it.
            pub fn byteaEscape(self: *const Connection) bool {
                if (comptime !has_engine_session) return false;
                const state = &self.engine_session;
                const index = state.values.findCustom(&state.custom_text, "bytea_output") orelse return false;
                return std.ascii.eqlIgnoreCase(state.customValue(&state.values.custom[index]), "escape");
            }

            pub fn prepareDetachedRead(self: *const Connection, context: *Raw.ReadContext,
                source: []const u8, snapshot: Raw.Snapshot, result_rows: usize) !void {
                if (comptime has_read_cache and @hasDecl(Raw.ReadContext, "prepareCached")) {
                    if (!self.in_transaction and self.detachedCacheProfile()) {
                        if (self.store.read_result_cache) |cache|
                            return context.prepareCached(&self.store.database, source, snapshot, cache, result_rows);
                    }
                }
                try context.prepare(&self.store.database, source, snapshot);
            }

            fn detachedCacheProfile(self: *const Connection) bool {
                const settings = &self.engine_session.values;
                if (self.dialect != .postgres or self.lazy_block or
                    self.store.max_query_work != 0 or self.settings.statement_timeout_ms != 0 or
                    self.settings.lock_timeout_ms != 0 or self.settings.xml_document or self.settings.xml_binary_hex or self.settings.date_order != .mdy or self.settings.date_style != .iso or
                    self.settings.interval_style != .postgres or
                    !same(self.settings.timeZone(), "UTC") or settings.isolation != .read_committed or
                    settings.read_only or settings.deferrable or !same(settings.search_path.slice(), "\"$user\", public") or
                    !same(settings.text_search_config.slice(), "pg_catalog.english")) return false;
                for (&settings.custom) |*entry| if (entry.used) return false;
                return true;
            }

            /// Number of established savepoints (portal bookkeeping).
            pub fn savepointLevel(self: *const Connection) usize {
                return self.saved_len;
            }

            /// Depth of a ROLLBACK TO executed by the last statement, once.
            pub fn takeRollbackTo(self: *Connection) ?usize {
                const depth = self.rolled_back_to;
                self.rolled_back_to = null;
                return depth;
            }

            /// The engine fields db() installs for a connection.
            const installed_fields = .{ "sequence_session", "dialect", "session", "session_state", "settings_provider" };
            fn InstalledField(comptime name: []const u8) type {
                return if (@hasField(Raw, name)) @FieldType(Raw, name) else void;
            }
            const InstalledSession = struct {
                sequence_session: InstalledField("sequence_session"),
                dialect: InstalledField("dialect"),
                session: InstalledField("session"),
                session_state: InstalledField("session_state"),
                settings_provider: InstalledField("settings_provider"),

                fn take(self: *InstalledSession, raw: *const Raw) void {
                    inline for (installed_fields) |name| {
                        if (comptime @hasField(Raw, name)) @field(self, name) = @field(raw, name) else @field(self, name) = {};
                    }
                }

                fn put(self: *const InstalledSession, raw: *Raw) void {
                    inline for (installed_fields) |name| {
                        if (comptime @hasField(Raw, name)) @field(raw, name) = @field(self, name);
                    }
                }
            };

            fn db(self: *Connection) *Raw {
                const raw = &self.store.database;
                if (comptime has_sequences) raw.sequence_session = &self.sequences;
                raw.dialect = switch (self.dialect) {
                    .postgres => .postgres,
                    .mysql => if (self.mysql_running) .postgres else .mysql,
                    .tds => .tds,
                };
                // The value limit Database.bindValueMemory set (value-heap
                // lane) is the database's, not a per-call session value:
                // the reassignment below must not reset it to 0.
                const keeps_value_limit = comptime has_session and @hasField(@TypeOf(raw.session), "max_value_bytes");
                const max_value_bytes = if (comptime keeps_value_limit) raw.session.max_value_bytes else 0;
                if (comptime has_session) raw.session = .{
                    .zone = self.settings.zone,
                    .xml_document = self.settings.xml_document,
                    .xml_binary_hex = self.settings.xml_binary_hex,
                    .nonstandard_strings = self.settings.nonstandard_strings,
                    .resolver = .{ .context = @ptrCast(self.store), .lookup = &resolverLookup },

                    .transaction_us = self.transaction_us orelse self.statement_us,
                    .statement_us = self.statement_us,
                    .clock = self.store.wall_clock,
                    .database = if (self.database_len == 0) "postgres" else self.database_name[0..self.database_len],
                    .mysql_keep_zero = self.mysql_keep_zero,
                    .mysql_last_insert_id = self.mysql_last_insert_id,
                };
                if (comptime keeps_value_limit) raw.session.max_value_bytes = max_value_bytes;
                if (comptime has_mysql) if (self.mysql_running) {
                    raw.session.mysql = true;
                    raw.session.host_functions = self.mysql_hook;
                };
                if (comptime has_session and @hasField(@TypeOf(raw.session), "postgres_version_num")) raw.session.postgres_version_num = self.postgres_version.number();
                if (comptime has_session and @hasField(@TypeOf(raw.session), "extra_float_digits")) raw.session.extra_float_digits = self.settings.extra_float_digits;
                if (comptime has_session and @hasField(@TypeOf(raw.session), "interval_style")) raw.session.interval_style = @enumFromInt(@intFromEnum(self.settings.interval_style));
                if (comptime has_session and @hasField(@TypeOf(raw.session), "date_style")) raw.session.date_style = .{ .style = @enumFromInt(@intFromEnum(self.settings.date_style)), .order = @enumFromInt(@intFromEnum(self.settings.date_order)) };
                // Rows are formatted through this session after the
                // statement (valueSession): without it a serialized read
                // printed bytea in hex under bytea_output = escape.
                if (comptime has_session and @hasField(@TypeOf(raw.session), "bytea_escape")) raw.session.bytea_escape = self.byteaEscape();
                // As bytea_output: composite values print with it too.
                if (comptime has_engine_session and @hasField(@TypeOf(raw.session), "composite_mismatch") and @hasDecl(Raw, "compositeMismatch"))
                    raw.session.composite_mismatch = Raw.compositeMismatch(&self.engine_session);
                if (comptime has_session and @hasField(@TypeOf(raw.session), "entropy")) raw.session.entropy = self.store.entropy;
                if (comptime has_session and @hasField(@TypeOf(raw.session), "sleep")) raw.session.sleep = self.store.sleep;
                if (comptime has_session and @hasField(@TypeOf(raw.session), "monotonic_clock")) raw.session.monotonic_clock = self.store.monotonic_clock;
                if (comptime has_control) raw.session.control = if (self.running_statement) &self.execution else null;
                if (comptime has_engine_session) {
                    raw.session_state = &self.engine_session;
                    raw.settings_provider = .{ .context = @ptrCast(self), .show = &providerShow, .set = &providerSet };
                    if (comptime @hasField(@TypeOf(raw.settings_provider.?), "warn")) raw.settings_provider.?.warn = &providerWarn;
                    if (comptime @hasField(@TypeOf(raw.settings_provider.?), "notice")) raw.settings_provider.?.notice = &providerNotice;
                    if (comptime MessageNotice != void and @hasField(@TypeOf(raw.settings_provider.?), "message")) raw.settings_provider.?.message = &providerMessage;
                    if (comptime has_session and @hasField(Raw.SessionValues, "restricted_relation_kinds")) {
                        raw.session.restricted_relation_kinds = self.engine_session.values.restricted_relation_kinds;
                    }
                }
                return raw;
            }

            /// BEGIN with these modes may open a lazy block now: a fresh
            /// PostgreSQL block on the detached-read identity, without a
            /// transaction timeout, a LISTEN cursor or pending work, at READ
            /// UNCOMMITTED, READ COMMITTED or REPEATABLE READ. SERIALIZABLE
            /// takes its slot at BEGIN (its reads are tracked for SSI).
            fn lazyBeginAllowed(self: *const Connection, modes: LazyModes) bool {
                if (comptime !lazy_blocks) return false;
                if (!self.store.lazy_blocks_enabled) return false;
                if (self.id == 0 or self.in_transaction or self.tx != null or self.failed or self.dialect != .postgres or
                    !self.autocommit or self.postgres_extended_implicit or self.simple_query_batch != null or
                    self.settings.transaction_timeout_ms != 0 or self.pending.active or
                    self.staged_sequence != 0 or self.staged_failed or !self.detachedIdentity()) return false;
                if (comptime @hasField(@TypeOf(self.engine_session), "listener")) {
                    if (self.engine_session.listener != null) return false;
                }
                return switch (self.lazyLevel(modes)) {
                    .read_uncommitted, .read_committed, .repeatable_read => true,
                    else => false,
                };
            }

            fn lazyLevel(self: *const Connection, modes: LazyModes) LazyLevel {
                return switch (modes.isolation) {
                    .default => self.engine_session.values.isolation,
                    .read_uncommitted => .read_uncommitted,
                    .read_committed => .read_committed,
                    .repeatable_read => .repeatable_read,
                    .serializable => .serializable,
                };
            }

            /// The block state beginTransaction sets, without a slot.
            fn beginLazy(self: *Connection, modes: LazyModes) void {
                self.in_transaction = true;
                self.failed = false;
                self.transaction_us = self.store.wallNow();
                self.transaction_deadline_ns = null;
                self.tx_start = self.settings;
                self.base = self.settings;
                self.saved_len = 0;
                self.lazy_block = true;
                self.lazy_modes = modes;
                self.lazy_snapshot = null;
                @memset(&self.lazy_tables, 0);
            }

            fn clearLazy(self: *Connection) void {
                if (comptime !lazy_blocks) return;
                if (self.lazy_registered) {
                    self.lazy_registered = false;
                    _ = self.store.lazy_pending.fetchSub(1, .acq_rel);
                }
                self.lazy_block = false;
                self.lazy_snapshot = null;
                @memset(&self.lazy_tables, 0);
            }

            fn registerLazy(self: *Connection) void {
                if (self.lazy_registered) return;
                self.lazy_registered = true;
                _ = self.store.lazy_pending.fetchAdd(1, .acq_rel);
            }

            /// A lazy block that has read something: a writer must
            /// materialize it before it runs (its snapshot is a reclamation
            /// point and its reads hold ACCESS SHARE).
            pub fn lazyNeedsMaterializing(self: *const Connection) bool {
                return self.lazy_block and self.lazy_registered;
            }

            /// Whether this connection's open block is a lazy block whose
            /// reads may run detached (the caller holds the shared gate).
            pub fn lazyReadable(self: *const Connection) bool {
                return self.lazy_block and !self.failed and self.detachedReadEligible();
            }

            /// Lazy BEGIN without the exclusive lane (the caller holds the
            /// shared gate). False leaves BEGIN to the serialized path.
            pub fn lazyBegin(self: *Connection, modes: LazyModes, source: []const u8) bool {
                if (comptime !lazy_blocks) return false;
                if (!self.lazyBeginAllowed(modes)) return false;
                self.beginLazy(modes);
                self.noteLazyActivity(source);
                return true;
            }

            /// pg_stat_activity shows a block's statements (its last one
            /// while it idles in transaction), on the read lane too.
            fn noteLazyActivity(self: *Connection, source: []const u8) void {
                self.statement_us = self.store.wallNow();
                self.noteActivity(source);
            }

            /// COMMIT or ROLLBACK of a lazy block without the exclusive lane
            /// (shared gate). Returns whether the block committed (a failed
            /// block's COMMIT is a ROLLBACK), or null when the block is not
            /// lazy (the serialized path ends it).
            pub fn lazyEnd(self: *Connection, committing: bool, source: []const u8) ?bool {
                if (!self.lazy_block or self.postgres_extended_implicit or self.simple_query_batch != null) return null;
                const committed = committing and !self.failed;
                self.endTransaction(committed);
                self.noteLazyActivity(source);
                return committed;
            }

            /// The snapshot csn of this connection's next detached read: a
            /// lazy block's first statement fixes the block snapshot, which
            /// REPEATABLE READ reads at; READ COMMITTED reads `current`.
            pub fn detachedReadCsn(self: *Connection, current: u64) u64 {
                if (!self.lazy_block) return current;
                if (self.lazy_snapshot == null) {
                    self.lazy_snapshot = current;
                    self.registerLazy();
                }
                return if (self.lazyLevel(self.lazy_modes) == .repeatable_read) self.lazy_snapshot.? else current;
            }

            fn lazyTable(self: *Connection, table: usize) void {
                if (table >= lazy_table_count) return;
                self.lazy_tables[table / 64] |= @as(u64, 1) << @intCast(table % 64);
                self.registerLazy();
            }

            /// The base tables a detached read of a lazy block read: they are
            /// its ACCESS SHARE locks once it materializes. Mirrors
            /// ReadContext.markTableReads.
            fn recordLazyReads(self: *Connection, context: *const Raw.ReadContext) void {
                if (comptime !lazy_blocks) return;
                if (context.prepared) |plan| switch (plan) {
                    .simple => |select| if (select.table) |table| self.lazyTable(table),
                    .primary_key => |key| if (key.select.table) |table| self.lazyTable(table),
                    .general => {},
                    else => return, // Proven result tickets are autocommit-only.
                };
                for (context.workspace.plans.items[0..context.workspace.plans.len]) |*block| {
                    for (block.sources[0..block.source_count]) |*item| if (item.table) |table| self.lazyTable(table);
                }
            }

            /// Give a lazy block its transaction slot (exclusive lane: this
            /// connection's own serialized statement, or a writer entering
            /// the lane). The slot gets BEGIN's modes, ACCESS SHARE on every
            /// table the block read and, once a statement ran, the block's
            /// first snapshot as its transaction snapshot. A writer calling
            /// it for another connection reinstalls its own session after.
            pub fn materializeLazy(self: *Connection) !void {
                if (comptime !lazy_blocks) return;
                if (!self.lazy_block) return;
                // A writer can materialize blocks in the middle of its own
                // statement (when it first drains readers): its session
                // stays installed for the rest of that statement.
                var installed: InstalledSession = undefined;
                installed.take(&self.store.database);
                defer installed.put(&self.store.database);
                const raw = self.db();
                const slot = try raw.begin();
                errdefer raw.abort(slot);
                try raw.beginModes(slot, self.lazy_modes);
                for (self.lazy_tables, 0..) |word, index| {
                    var bits = word;
                    while (bits != 0) : (bits &= bits - 1) raw.locks.markShadowShare(index * 64 + @ctz(bits), slot);
                }
                if (self.lazy_snapshot) |csn| {
                    raw.txs[slot].snapshot_csn = csn;
                    raw.txs[slot].snapshot_cid = 0;
                }
                self.tx = slot;
                self.clearLazy();
            }

            /// A lazy block a writer could not give a transaction slot
            /// (transaction capacity): it can no longer keep its snapshot or
            /// locks, so it is aborted. Its statements fail (25P02) until
            /// COMMIT or ROLLBACK ends it.
            pub fn abortLazy(self: *Connection) void {
                if (!self.lazy_block) return;
                if (self.lazy_registered) {
                    self.lazy_registered = false;
                    _ = self.store.lazy_pending.fetchSub(1, .acq_rel);
                }
                self.lazy_snapshot = null;
                @memset(&self.lazy_tables, 0);
                self.failed = true;
            }

            /// This connection's retained PK plans, for its read context.
            pub fn primaryKeyPlans(self: *Connection) ?*PrimaryKeyPlans {
                return if (comptime PrimaryKeyPlans == void) null else self.primary_key_plans;
            }

            /// The owner's storage for this connection's retained PK plans
            /// (a fresh connection starts with none).
            pub fn bindPrimaryKeyPlans(self: *Connection, plans: *PrimaryKeyPlans) void {
                if (comptime PrimaryKeyPlans == void) return;
                plans.* = .{};
                self.primary_key_plans = plans;
            }

            pub const PrimaryKeyPlanStorage = PrimaryKeyPlans;

            /// Reinstall this connection's session after a writer has
            /// materialized other connections' lazy blocks.
            pub fn installSession(self: *Connection) void {
                if (self.id != 0) _ = self.db();
            }

            pub fn beginTransaction(self: *Connection) !void {
                if (self.id == 0) return error.InvalidConnection;
                try self.settleOwnStaged();
                if (self.failed) return error.TransactionFailed;
                if (self.in_transaction) return;
                if (self.pending.active) return error.TransactionFailed;
                self.tx = try self.db().begin();
                self.refreshTransactionTimeout();
                self.in_transaction = true;
                self.failed = false;
                self.transaction_us = if (self.simple_query_batch) |batch| batch.statement_us else self.store.wallNow();
                self.tx_start = self.settings;
                self.base = self.settings;
                self.saved_len = 0;
                if (comptime has_chain_modes) self.chain_modes = null;
            }

            fn endTransaction(self: *Connection, committed: bool) void {
                self.clearLazy();
                self.deferred_fail_scope = false;
                self.discardResultScan();
                self.transaction_us = null;
                self.transaction_deadline_ns = null;
                self.settings = if (committed or !self.in_transaction) self.base else self.tx_start;
                self.base = self.settings;
                self.tx = null;
                self.in_transaction = false;
                if (self.simple_query_batch) |*batch| batch.implicit = false;
                self.postgres_extended_implicit = false;
                self.failed = false;
                self.saved_len = 0;
                self.pending = .{};
                self.cancel_requested = false;
            }

            pub fn commitTransaction(self: *Connection) !void {
                return self.commitTransactionWith(null);
            }

            /// COMMIT with statement storage for deferred constraint triggers.
            pub fn commitTransactionWith(self: *Connection, result: ?*Result) !void {
                if (self.id == 0) return error.InvalidConnection;
                if (!self.in_transaction) return;
                self.discardResultScan();
                if (self.lazy_block) {
                    // Nothing written, no slot: COMMIT (of a failed block:
                    // ROLLBACK) only ends the block.
                    self.endTransaction(!self.failed);
                    return;
                }
                const slot = self.tx.?;
                // COMMIT finalizes session state as well as row versions.
                // An intervening request may have installed a different session.
                const raw = self.db();
                if (self.failed) {
                    raw.abort(slot);
                    self.endTransaction(false);
                    return;
                }
                try self.checkTransactionTimeout();
                // Once durable commit begins, finish its atomic publication.
                self.transaction_deadline_ns = null;
                self.store.commitAs(slot, result, self) catch |err| {
                    // The transaction is gone either way, as in PostgreSQL.
                    self.endTransaction(false);
                    return err;
                };
                self.endTransaction(true);
            }

            /// Sync ends an implicit extended group.
            pub fn finishExtended(self: *Connection) !void {
                self.extended_detached_read = false;
                if (self.postgres_extended_implicit) try self.commitTransaction();
            }

            /// Sync with statement storage for deferred constraint triggers.
            pub fn finishExtendedWith(self: *Connection, result: *Result) !void {
                self.extended_detached_read = false;
                if (self.postgres_extended_implicit) try self.commitTransactionWith(result);
            }

            pub fn beginExtendedGroup(self: *Connection) !void {
                if (self.in_transaction) return;
                try self.beginTransaction();
                self.postgres_extended_implicit = true;
                self.extended_statements = 0;
            }

            /// XACT_FLAGS_PIPELINING: a statement already ran in the open
            /// implicit extended group.
            fn pipelining(self: *const Connection) bool {
                return self.postgres_extended_implicit and (self.extended_statements != 0 or self.extended_detached_read);
            }

            /// Errors at a simple Query or Sync boundary abort the open
            /// implicit group immediately, even if Flush exposed earlier
            /// statement results to the client.
            pub fn abortExtended(self: *Connection) void {
                self.extended_detached_read = false;
                if (!self.postgres_extended_implicit) return;
                if (self.tx) |slot| self.db().abort(slot);
                self.endTransaction(false);
            }

            pub fn rollbackTransaction(self: *Connection) !void {
                if (self.id == 0) return error.InvalidConnection;
                if (self.tx) |slot| self.db().abort(slot);
                const was = self.in_transaction;
                const before = self.settings;
                self.endTransaction(false);
                if (!was) {
                    self.settings = before;
                    self.base = before;
                }
            }

            /// The SQLSTATE a PL/pgSQL RAISE gave the failed statement when
            /// the engine has no error for it (error.RaisedCondition; B11
            /// wave 6, routines lane).
            pub fn raisedState(self: *Connection) [5]u8 {
                return self.db().raisedState();
            }

            /// A codec-level error inside a block fails it like a statement error.
            pub fn failTransaction(self: *Connection) void {
                if (self.resultStreamActive()) self.abortResultStream();
                if (self.id == 0 or !self.in_transaction or self.failed or self.statement_rollback) return;
                if (comptime has_mysql) if (self.mysqlTranslated()) return;
                // A detached read cannot touch the shared engine (PERF-05):
                // its block's failed scope is applied on the serialized lane
                // before the next request uses the block.
                if (self.read_context != null) {
                    self.deferred_fail_scope = true;
                } else if (self.tx) |slot| self.db().failScope(slot);
                self.failed = true;
                self.pending = .{};
                self.revertSettings();
            }

            pub fn simpleQueryBatchAvailable(self: *const Connection) bool {
                return simple_query_batches and self.dialect == .postgres and self.read_context == null;
            }

            pub fn preflightSimpleQueryBatch(self: *Connection, source: []const u8) !usize {
                if (comptime !simple_query_batches) return error.UnsupportedStatement;
                return self.db().preflightPostgresBatch(source);
            }

            pub fn beginSimpleQueryBatch(self: *Connection) !void {
                if (self.id == 0 or self.simple_query_batch != null or self.pending.active) return error.ProtocolViolation;
                // PostgreSQL ends an implicit pipeline transaction at a
                // multi-command Query boundary. A single command keeps it.
                self.simple_query_batch = .{
                    .statement_us = self.store.wallNow(),
                    .implicit = self.postgres_extended_implicit,
                };
                self.postgres_extended_implicit = false;
            }

            pub fn beginSimpleQueryStep(self: *Connection) !void {
                if (self.simple_query_batch == null) return error.ProtocolViolation;
                if (self.in_transaction) return;
                try self.beginTransaction();
                self.simple_query_batch.?.implicit = true;
            }

            pub fn checkSimpleQueryUtility(source: []const u8) !void {
                if (comptime @hasDecl(Raw, "parseDatabaseCommand")) {
                    if (try Raw.parseDatabaseCommand(source, .{})) |_| return error.ActiveSqlTransaction;
                }
            }

            fn implicitSimpleQueryBlock(self: *const Connection) bool {
                return if (self.simple_query_batch) |batch| batch.implicit else false;
            }

            pub fn finishSimpleQueryBatch(self: *Connection, success: bool) !void {
                const batch = self.simple_query_batch orelse return;
                defer self.simple_query_batch = null;
                if (batch.implicit) {
                    if (success) try self.commitTransaction() else try self.rollbackTransaction();
                } else if (!success) self.failTransaction();
            }

            /// An error inside a block reverts settings made since the
            /// innermost savepoint (or BEGIN) at once, as PostgreSQL's
            /// AbortTransaction / AbortSubTransaction (AtEOXact_GUC) do.
            fn revertSettings(self: *Connection) void {
                if (self.saved_len > 0) {
                    self.settings = self.saved[self.saved_len - 1].current;
                    self.base = self.saved[self.saved_len - 1].base;
                    self.refreshTransactionTimeout();
                } else {
                    self.settings = self.tx_start;
                    self.base = self.tx_start;
                    self.transaction_deadline_ns = null;
                }
            }

            pub fn transactionStatus(self: *const Connection) u8 {
                if (self.id == 0 or !self.in_transaction) return 'I';
                return if (self.failed) 'E' else 'T';
            }

            /// The next notice of the command just executed, in the order
            /// raised. Error, fatal, and asynchronous notifications have
            /// separate wire paths.
            pub fn takeNotice(self: *Connection) ?ClientNotice {
                return self.notices.pop();
            }

            /// The next notice raised before the statement's rows were
            /// produced (COPY (query) TO sends the rest after its data).
            pub fn takeNoticeBeforeRows(self: *Connection) ?ClientNotice {
                if (self.notices.len == 0 or self.notices.afterRowsNext()) return null;
                return self.notices.pop();
            }

            /// The next notice only when it was raised at parse time.
            pub fn takeParseNotice(self: *Connection) ?ClientNotice {
                return if (self.notices.parseTimeNext()) self.notices.pop() else null;
            }

            /// Queue a notice the session shows at client_min_messages (as
            /// PostgreSQL's elog decides when the message is raised).
            fn queueNotice(self: *Connection, level: ClientMessageLevel, state: []const u8, fields: [4][]const u8) void {
                self.queueNoticeAt(level, state, fields, false);
            }

            fn queueNoticeAt(self: *Connection, level: ClientMessageLevel, state: []const u8, fields: [4][]const u8, parse_time: bool) void {
                if (self.dialect != .postgres) return;
                if (!level.visibleAt(self.settings.client_min_messages)) return;
                self.notices.pushAt(level, state, fields, parse_time);
            }

            fn warn(self: *Connection, state: []const u8, message: []const u8) void {
                self.queueNotice(.warning, state, .{ message, "", "", "" });
            }

            fn providerWarn(context: ?*anyopaque, state: []const u8, message: []const u8) void {
                const self: *Connection = @ptrCast(@alignCast(context.?));
                self.warn(state, message);
            }

            fn providerNotice(context: ?*anyopaque, state: []const u8, message: []const u8) void {
                const self: *Connection = @ptrCast(@alignCast(context.?));
                self.queueNotice(.notice, state, .{ message, "", "", "" });
            }

            fn providerMessage(context: ?*anyopaque, notice: *const MessageNotice) void {
                const self: *Connection = @ptrCast(@alignCast(context.?));
                const level: ClientMessageLevel = switch (notice.level) {
                    .debug => .debug1,
                    .log => .log,
                    .info => .info,
                    .notice => .notice,
                    .warning => .warning,
                };
                const queued = self.notices.len;
                self.queueNoticeAt(level, &notice.state, .{ notice.message, notice.detail, notice.hint, notice.context }, notice.parse_time);
                if (comptime @hasField(MessageNotice, "position")) if (notice.position != 0 and self.notices.len > queued) self.notices.positionLast(notice.position);
                if (comptime @hasField(MessageNotice, "after_rows")) if (notice.after_rows and self.notices.len > queued) self.notices.afterRowsLast();
                if (comptime @hasField(MessageNotice, "internal_position")) if (notice.internal_position != 0 and self.notices.len > queued) self.notices.internalLast(notice.internal_query, notice.internal_position);

            }

            /// The engine's description of `err` for the client (messages
            /// lane, B11 wave 6): message, DETAIL, HINT, position, CONTEXT
            /// and object names. Null: the error's fixed text applies.
            pub const ErrorReport = if (@hasDecl(Raw, "MessageReport")) Raw.MessageReport else void;

            /// An error the session raises itself, described for the client
            /// with PostgreSQL's text (messages lane).
            fn described(self: *Connection, comptime err: anytype, comptime format: []const u8, args: anytype) @TypeOf(err) {
                if (comptime @hasDecl(Raw, "raiseWith")) _ = self.raise(err).message(format, args);
                return err;
            }

            /// `described` with a DETAIL.
            /// guc.c's invalid value, with an enum's visible values as HINT.
            fn invalidSetting(self: *Connection, which: Parameter, value: []const u8) error{InvalidSettingValue} {
                const options: []const u8 = switch (which) {
                    .intervalstyle => "postgres, postgres_verbose, sql_standard, iso_8601",
                    .xmloption => "content, document",
                    .xmlbinary => "base64, hex",
                    .client_min_messages => "debug5, debug4, debug3, debug2, debug1, log, notice, warning, error",
                    else => "",
                };
                if (comptime @hasDecl(Raw, "raiseWith")) {
                    const builder = self.raise(error.InvalidSettingValue).message("invalid value for parameter \"{s}\": \"{s}\"", .{ canonical(which), value });
                    if (options.len != 0) _ = builder.hint("Available values: {s}.", .{options});
                }
                return error.InvalidSettingValue;
            }

            fn describedDetail(self: *Connection, comptime err: anytype, comptime format: []const u8, args: anytype, comptime detail_format: []const u8, detail_args: anytype) @TypeOf(err) {
                if (comptime @hasDecl(Raw, "raiseWith")) _ = self.raise(err).message(format, args).detail(detail_format, detail_args);
                return err;
            }

            /// A waiting statement's timer: PostgreSQL's lock_timeout,
            /// statement_timeout and deadlock messages.
            fn waitFailure(self: *Connection, err: anyerror) anyerror {
                if (comptime !@hasDecl(Raw, "raiseWith")) return err;
                if (err == error.LockNotAvailable) return self.described(error.LockNotAvailable, lock_timeout_text, .{});
                if (err == error.QueryCanceled) return self.described(error.QueryCanceled, statement_timeout_text, .{});
                if (err == error.DeadlockDetected) {
                    _ = self.raise(error.DeadlockDetected).message("deadlock detected", .{}).hint("See server log for query details.", .{});
                    return err;
                }
                return err;
            }

            /// Forget the engine's error description (a protocol frame or a
            /// statement starts). The read context this connection holds
            /// forgets its own unless the caller bound this frame's
            /// statement in it already (ReadContext.frameStarts): a frame
            /// that runs no statement there must not be answered with what
            /// the worker's context described for an earlier one.
            ///
            /// The database's report belongs to the writer section: a
            /// connection answering on its read context (under the shared
            /// gate, beside a running statement writer) neither clears it
            /// nor reads it, or it would wipe or borrow the writer's
            /// description while the writer still answers with it.
            pub fn clearMessages(self: *Connection) void {
                if (comptime @hasDecl(Raw, "ReadContext") and @hasDecl(Raw.ReadContext, "frameStarts")) if (self.read_context) |context| {
                    context.frameStarts();
                    return;
                };
                if (comptime @hasDecl(Raw, "clearMessages")) self.store.database.clearMessages();
            }
            pub fn errorReport(self: *Connection, err: anyerror) ?*const ErrorReport {
                if (comptime ErrorReport == void) return null;
                // A detached statement runs in its read context, which
                // cannot write the database's report: its errors are
                // described there or not at all (clearMessages).
                if (comptime @hasDecl(Raw, "ReadContext") and @hasDecl(Raw.ReadContext, "errorReport")) if (self.read_context) |context|
                    return context.errorReport(err);
                return self.store.database.errorReport(err);
            }

            /// The report that describes an error of formatting a result's
            /// values: they are written after their statement, whose session
            /// describes nothing any more.
            pub fn outputReport(self: *Connection) ?*ErrorReport {
                if (comptime ErrorReport == void) return null;
                if (comptime @hasDecl(Raw, "ReadContext") and @hasDecl(Raw.ReadContext, "errorReport")) if (self.read_context) |context| return &context.messages;
                return &self.store.database.messages;
            }

            /// Start describing an error the session raises itself: in the
            /// read context while answering on one (see clearMessages),
            /// else in the database's report.
            fn raise(self: *Connection, err: anytype) RaiseBuilder {
                if (comptime @hasDecl(Raw, "ReadContext") and @hasDecl(Raw.ReadContext, "raiseWith")) if (self.read_context) |context| return context.raiseWith(err);
                return self.store.database.raiseWith(err);
            }
            const RaiseBuilder = if (@hasDecl(Raw, "raiseWith")) @typeInfo(@TypeOf(Raw.raiseWith)).@"fn".return_type.? else void;

            /// Current PostgreSQL idle limit in an open or failed block.
            /// The protocol and reactor own the command-read boundary and clock.
            pub fn idleTransactionTimeout(self: *const Connection) u32 {
                if (self.id == 0 or !self.in_transaction or self.pending.active) return 0;
                const idle = self.settings.idle_in_transaction_session_timeout_ms;
                const transaction = self.settings.transaction_timeout_ms;
                return if (transaction == 0 or idle < transaction) idle else 0;
            }

            fn monotonicNow(self: *const Connection) i64 {
                return if (self.store.monotonic_clock) |clock| clock() else self.store.now_ns;
            }

            pub fn transactionDeadline(self: *const Connection) ?i64 {
                return self.transaction_deadline_ns;
            }

            pub fn checkTransactionTimeout(self: *const Connection) error{TransactionTimeout}!void {
                if (self.transaction_deadline_ns) |due| {
                    if (self.monotonicNow() >= due) return error.TransactionTimeout;
                }
            }

            fn refreshTransactionTimeout(self: *Connection) void {
                const timeout = self.settings.transaction_timeout_ms;
                if (timeout == 0 or self.dialect != .postgres or self.tx == null) {
                    self.transaction_deadline_ns = null;
                } else if (self.transaction_deadline_ns == null) {
                    self.transaction_deadline_ns = self.monotonicNow() +| (@as(i64, timeout) * 1000000);
                }
            }

            pub fn isAutocommit(self: *const Connection) bool {
                return self.autocommit;
            }

            pub fn setAutocommit(self: *Connection, enabled: bool) !void {
                if (enabled and !self.autocommit) try self.commitTransaction();
                self.autocommit = enabled;
            }

            /// Aborts any parked statement and open transaction, releasing locks.
            pub fn disconnect(self: *Connection) void {
                if (self.id == 0) return;
                // A staged commit is never abandoned: publish it or abort it.
                self.settleOwnStaged() catch {};
                self.rollbackTransaction() catch {};
                self.simple_query_batch = null;
                self.pending = .{};
                if (comptime has_engine_session) self.db().endSession();
                if (comptime has_mysql) self.mysqlDetach();
            }

            /// The session owner uses this before draining a fatal timeout.
            pub fn terminateTimedOut(self: *Connection) void {
                self.disconnect();
                self.id = 0;
            }

            pub fn blocked(self: *const Connection) bool {
                return self.pending.active;
            }

            /// A cancel request for this connection (key already verified by
            /// the caller). Running work observes it at an execution checkpoint.
            pub fn requestCancel(self: *Connection) void {
                if (self.pending.active or self.running_statement or self.result_output_active) self.cancel_requested = true;
            }

            /// Earliest timer of a parked statement (deadlock check, lock or
            /// statement timeout).
            pub fn nextDeadline(self: *const Connection) ?i64 {
                if (!self.pending.active) return null;
                var out: ?i64 = null;
                if (!self.pending.deadlock_checked) out = self.pending.deadlock_check_ns;
                for ([_]?i64{ self.pending.lock_deadline_ns, self.pending.statement_deadline_ns, self.transaction_deadline_ns }) |candidate| {
                    if (candidate) |at| out = if (out) |current| @min(current, at) else at;
                }
                return out;
            }

            /// True when the parked statement should be re-delivered now.
            pub fn wakeReady(self: *const Connection) bool {
                if (!self.pending.active) return false;
                if (self.cancel_requested) return true;
                if (self.store.database.wake_epoch != self.pending.wake_epoch) return true;
                if (self.nextDeadline()) |at| return self.store.now_ns >= at;
                return false;
            }

            pub fn waitStart(self: *const Connection) i64 {
                return self.pending.wait_start_ns;
            }

            /// `err` described with a SQLSTATE other than its own mapping.
            fn describedState(self: *Connection, comptime err: anytype, comptime state: *const [5]u8, comptime format: []const u8, args: anytype) @TypeOf(err) {
                if (comptime @hasDecl(Raw, "raiseWith")) _ = self.raise(err).message(format, args).state(state);
                return err;
            }

            /// Applies one startup-packet parameter as PostgreSQL's
            /// process_startup_options does (U-01, wave 7 wire lane):
            /// `database`, `user`, `replication` and `options` (`-c
            /// name=value`, `-cname=value` and `--name=value` items split at
            /// white space, `\` escaping the next byte) are protocol keys;
            /// every other key is a setting, applied through the same path as
            /// an `options` item. A name PostgreSQL does not know is 42704
            /// (FATAL at startup); `_pq_.` protocol options are the codec's.
            pub fn startupParameter(self: *Connection, key: []const u8, value: []const u8) !void {
                if (same(key, "database")) {
                    if (value.len > self.database_name.len) return error.InvalidSettingValue;
                    @memcpy(self.database_name[0..value.len], value);
                    self.database_len = @intCast(value.len);
                    return;
                }
                if (same(key, "user") or std.mem.startsWith(u8, key, "_pq_.")) return;
                if (same(key, "replication")) {
                    // replication=false is an ordinary connection; a WAL
                    // sender (true / database) does not exist here.
                    if (sameInsensitive(value, "false") or sameInsensitive(value, "off") or sameInsensitive(value, "no") or same(value, "0")) return;
                    return self.described(error.UnsupportedStatement, "replication connections are not supported", .{});
                }
                if (same(key, "options")) {
                    var items: StartupOptions = .{ .text = value };
                    var item_bytes: [startup_option_bytes]u8 = undefined;
                    var value_bytes: [startup_option_bytes]u8 = undefined;
                    while (try items.next(&item_bytes)) |first| {
                        var item = first;
                        var long = false;
                        if (same(item, "-c")) {
                            const following = (try items.next(&value_bytes)) orelse
                                return self.described(error.Syntax, "-c requires a value", .{});
                            item = following;
                        } else if (item.len > 2 and item[0] == '-' and item[1] == 'c') {
                            item = item[2..];
                        } else if (item.len > 2 and item[0] == '-' and item[1] == '-') {
                            item = item[2..];
                            long = true;
                        } else return self.described(error.Syntax, "invalid command-line argument for server process: {s}", .{item});
                        var equals: usize = 0;
                        while (equals < item.len and item[equals] != '=') equals += 1;
                        if (equals == item.len) return self.described(error.Syntax, "{s}{s} requires a value", .{ if (long) "--" else "-c ", item });
                        if (equals == 0) return self.described(error.UndefinedSetting, "unrecognized configuration parameter \"\"", .{});
                        // ParseLongOption: '-' in a name is '_'.
                        var name_bytes: [startup_option_bytes]u8 = undefined;
                        for (item[0..equals], 0..) |byte, index| name_bytes[index] = if (byte == '-') '_' else byte;
                        try self.startupSetting(name_bytes[0..equals], item[equals + 1 ..]);
                    }
                } else try self.startupSetting(key, value);
                self.base = self.settings;
                self.startup = self.settings;
            }

            /// One startup setting (a packet key or an `options` item).
            fn startupSetting(self: *Connection, name: []const u8, value: []const u8) !void {
                self.recordStartupName(name);
                if (parameter(name)) |which| {
                    if (readOnly(which)) return self.describedState(error.ObjectNotInPrerequisiteState, "55P02", "parameter \"{s}\" cannot be changed", .{canonical(which)});
                    self.assign(&self.settings, which, value, true) catch |err| return self.settingFailure(err, which, value);
                    return;
                }
                if (comptime @hasDecl(Raw, "sessionStartupSetting")) {
                    if (try self.db().sessionStartupSetting(name, value)) return;
                }
                return self.described(error.UndefinedSetting, "unrecognized configuration parameter \"{s}\"", .{name});
            }

            fn recordStartupName(self: *Connection, name: []const u8) void {
                const at: usize = self.startup_names_len;
                if (name.len + 1 > self.startup_names.len - at) return;
                for (name, 0..) |byte, index| self.startup_names[at + index] = lowerByte(byte);
                self.startup_names[at + name.len] = 0;
                self.startup_names_len = @intCast(at + name.len + 1);
            }

            fn startupNamed(self: *const Connection, name: []const u8) bool {
                var names = std.mem.splitScalar(u8, self.startup_names[0..self.startup_names_len], 0);
                while (names.next()) |entry| {
                    if (entry.len != 0 and sameInsensitive(entry, name)) return true;
                }
                return false;
            }

            /// ALTER ROLE ... SET defaults of the authenticated role
            /// (pg_db_role_setting, PostgreSQL's process_settings), below
            /// what the startup packet set. Invalid stored values are
            /// skipped (PostgreSQL only warns at login).
            fn applyRoleSettings(self: *Connection) void {
                if (comptime !has_engine_session or !@hasDecl(Raw, "roleSettingAt")) return;
                const role = self.engine_session.session_role;
                var index: usize = 0;
                while (self.store.database.roleSettingAt(role, index)) |entry| : (index += 1) {
                    if (self.startupNamed(entry.name)) continue;
                    if (parameter(entry.name)) |which| {
                        if (readOnly(which)) continue;
                        var trial = self.settings;
                        self.assign(&trial, which, entry.value, true) catch continue;
                        self.settings = trial;
                        continue;
                    }
                    _ = self.db().sessionRoleSetting(entry.name, entry.value);
                }
                self.base = self.settings;
                self.startup = self.settings;
            }

            /// PostgreSQL's text for a store setting's failed assignment.
            fn settingFailure(self: *Connection, err: anyerror, which: Parameter, value: []const u8) anyerror {
                if (err == error.InvalidSettingValue and which == .datestyle) return self.dateStyleFailure(value);
                if (err == error.InvalidSettingValue) return self.invalidSetting(which, value);
                return err;
            }

            fn assign(self: *Connection, target: *Settings, which: Parameter, value: []const u8, is_default: bool) !void {
                switch (which) {
                    .lock_timeout => target.lock_timeout_ms = if (is_default and value.len == 0) 0 else try parseMilliseconds(value),
                    .statement_timeout => target.statement_timeout_ms = if (is_default and value.len == 0) 0 else try parseMilliseconds(value),
                    .idle_in_transaction_session_timeout => target.idle_in_transaction_session_timeout_ms = if (is_default and value.len == 0) 0 else try parseGucTimeout(value),
                    .transaction_timeout => target.transaction_timeout_ms = if (is_default and value.len == 0) 0 else try parseGucTimeout(value),
                    .application_name => target.application_name_len = cleanApplicationName(value, &target.application_name),
                    .timezone => try self.assignZone(target, value),
                    .xmloption => {
                        if ((is_default and value.len == 0) or sameInsensitive(value, "content")) {
                            target.xml_document = false;
                        } else if (sameInsensitive(value, "document")) {
                            target.xml_document = true;
                        } else return error.InvalidSettingValue;
                    },
                    .xmlbinary => {
                        if ((is_default and value.len == 0) or sameInsensitive(value, "base64")) {
                            target.xml_binary_hex = false;
                        } else if (sameInsensitive(value, "hex")) {
                            target.xml_binary_hex = true;
                        } else return error.InvalidSettingValue;
                    },
                    .client_encoding => {
                        if (value.len == 0 and is_default) {
                            target.client_encoding = .utf8;
                            return;
                        }
                        switch (encodingName(value) orelse return error.InvalidSettingValue) {
                            .supported => |encoding| target.client_encoding = encoding,
                            // check_client_encoding: an encoding PostgreSQL
                            // knows, without a conversion here (0A000, the
                            // conversion as DETAIL; guc.c's primary message).
                            .other => |name| return self.describedDetail(error.UnsupportedStatement, "invalid value for parameter \"client_encoding\": \"{s}\"", .{value}, "Conversion between {s} and UTF8 is not supported.", .{name}),
                        }
                    },
                    .client_min_messages => target.client_min_messages = if (is_default and value.len == 0) .notice else
                        ClientMessageLevel.threshold(value) orelse return error.InvalidSettingValue,
                    .standard_conforming_strings => target.nonstandard_strings = if (value.len == 0 and is_default) false else !(parseBoolSetting(value) orelse return error.InvalidSettingValue),
                    .datestyle => {
                        if (value.len == 0 and is_default) {
                            target.date_style = self.startup.date_style;
                            target.date_order = self.startup.date_order;
                            return;
                        }
                        try dateStyle(value, target, &self.startup);
                    },
                    .default_table_access_method => {
                        if (is_default and value.len == 0) return;
                        if (same(value, "heap")) return;
                        for ([_][]const u8{ "btree", "hash", "gist", "spgist", "gin", "brin" }) |index_method| {
                            if (same(value, index_method)) return error.ObjectNotInPrerequisiteState;
                        }
                        return error.InvalidSettingValue;
                    },
                    .default_tablespace => {
                        if (same(value, "pg_global")) return error.UnsupportedStatement;
                        if (value.len != 0 and !same(value, "pg_default")) return error.InvalidSettingValue;
                        target.explicit_default_tablespace = value.len != 0;
                    },
                    .extra_float_digits => target.extra_float_digits = if (is_default and value.len == 0) 1 else try parseExtraFloatDigits(value),
                    .intervalstyle => target.interval_style = if (value.len == 0 and is_default) .postgres else intervalStyle(value) orelse return error.InvalidSettingValue,
                    .deadlock_timeout, .server_version, .server_encoding, .integer_datetimes, .server_version_num => return error.InvalidSettingValue,
                }
            }

            fn assignZone(self: *Connection, target: *Settings, raw_value: []const u8) !void {
                var value = raw_value;
                while (value.len != 0 and whitespace(value[0])) value = value[1..];
                while (value.len != 0 and whitespace(value[value.len - 1])) value = value[0 .. value.len - 1];
                if (value.len == 0 or sameInsensitive(value, "local") or sameInsensitive(value, "default")) {
                    target.zone = .{};
                    target.timezone_len = 3;
                    @memcpy(target.timezone[0..3], "UTC");
                    return;
                }
                if (hoursValue(value)) |east| {
                    if (!has_session) return error.InvalidSettingValue;
                    // PostgreSQL limits numeric zones to +-15:59:59... via
                    // pg_tzset_offset's range; reject beyond 168 hours.
                    if (east > 168 * 3600 or east < -168 * 3600) return error.InvalidSettingValue;
                    target.zone = .{ .kind = .fixed, .offset = @intCast(east) };
                    target.timezone_len = offsetName(east, &target.timezone);
                    return;
                }
                var zone: Zone = .{};
                var spelled: [64]u8 = undefined;
                const length = try self.store.resolveZone(value, &zone, &spelled);
                target.zone = zone;
                @memcpy(target.timezone[0..length], spelled[0..length]);
                target.timezone_len = @intCast(length);
            }

            /// check_datestyle: a comma list of at most one style keyword
            /// (ISO, SQL, POSTGRES*, GERMAN) and one order keyword (YMD,
            /// DMY/EURO*, MDY/US/NONEURO*); DEFAULT takes the reset value's
            /// parts not named; GERMAN alone implies DMY.
            fn dateStyle(value: []const u8, target: *Settings, reset: *const Settings) !void {
                var style = target.date_style;
                var order = target.date_order;
                var have_style = false;
                var have_order = false;
                var conflict = false;
                var index: usize = 0;
                while (index <= value.len) {
                    var end = index;
                    while (end < value.len and value[end] != ',') end += 1;
                    var item = value[index..end];
                    while (item.len != 0 and whitespace(item[0])) item = item[1..];
                    while (item.len != 0 and whitespace(item[item.len - 1])) item = item[0 .. item.len - 1];
                    var next_style: ?DateStyle = null;
                    var next_order: ?DateOrder = null;
                    if (sameInsensitive(item, "ISO")) {
                        next_style = .iso;
                    } else if (sameInsensitive(item, "SQL")) {
                        next_style = .sql;
                    } else if (keywordPrefix(item, "POSTGRES")) {
                        next_style = .postgres;
                    } else if (sameInsensitive(item, "GERMAN")) {
                        next_style = .german;
                        if (!have_order) order = .dmy;
                    } else if (sameInsensitive(item, "YMD")) {
                        next_order = .ymd;
                    } else if (sameInsensitive(item, "DMY") or keywordPrefix(item, "EURO")) {
                        next_order = .dmy;
                    } else if (sameInsensitive(item, "MDY") or sameInsensitive(item, "US") or keywordPrefix(item, "NONEURO")) {
                        next_order = .mdy;
                    } else if (sameInsensitive(item, "DEFAULT")) {
                        if (!have_style) style = reset.date_style;
                        if (!have_order) order = reset.date_order;
                    } else return error.InvalidSettingValue;
                    if (next_style) |chosen| {
                        if (have_style and style != chosen) conflict = true;
                        style = chosen;
                        have_style = true;
                    }
                    if (next_order) |chosen| {
                        if (have_order and order != chosen) conflict = true;
                        order = chosen;
                        have_order = true;
                    }
                    index = end + 1;
                }
                if (conflict) return error.InvalidSettingValue;
                target.date_style = style;
                target.date_order = order;
            }

            /// check_datestyle's message: an unrecognized key word (as
            /// SplitIdentifierString lower-cases it) or conflicting parts.
            fn dateStyleFailure(self: *Connection, value: []const u8) error{InvalidSettingValue} {
                var index: usize = 0;
                while (index <= value.len) {
                    var end = index;
                    while (end < value.len and value[end] != ',') end += 1;
                    var item = value[index..end];
                    while (item.len != 0 and whitespace(item[0])) item = item[1..];
                    while (item.len != 0 and whitespace(item[item.len - 1])) item = item[0 .. item.len - 1];
                    const known = [_][]const u8{ "ISO", "SQL", "GERMAN", "YMD", "DMY", "MDY", "US", "DEFAULT" };
                    var found = keywordPrefix(item, "POSTGRES") or keywordPrefix(item, "EURO") or keywordPrefix(item, "NONEURO");
                    for (known) |word| found = found or sameInsensitive(item, word);
                    if (!found) {
                        var lowered: [64]u8 = undefined;
                        const length = @min(item.len, lowered.len);
                        for (item[0..length], 0..) |byte, at| lowered[at] = lowerByte(byte);
                        return self.describedDetail(error.InvalidSettingValue, "invalid value for parameter \"DateStyle\": \"{s}\"", .{value}, "Unrecognized key word: \"{s}\".", .{lowered[0..length]});
                    }
                    index = end + 1;
                }
                return self.describedDetail(error.InvalidSettingValue, "invalid value for parameter \"DateStyle\": \"{s}\"", .{value}, "Conflicting \"DateStyle\" specifications.", .{});
            }

            /// pg_strncasecmp(item, word, strlen(word)) == 0.
            fn keywordPrefix(item: []const u8, comptime word: []const u8) bool {
                return item.len >= word.len and sameInsensitive(item[0..word.len], word);
            }

            fn showValue(self: *const Connection, which: Parameter, out: []u8) []const u8 {
                const value: []const u8 = switch (which) {
                    .lock_timeout => return formatMilliseconds(self.settings.lock_timeout_ms, out),
                    .statement_timeout => return formatMilliseconds(self.settings.statement_timeout_ms, out),
                    .idle_in_transaction_session_timeout => return formatMilliseconds(self.settings.idle_in_transaction_session_timeout_ms, out),
                    .transaction_timeout => return formatMilliseconds(self.settings.transaction_timeout_ms, out),
                    .deadlock_timeout => return formatMilliseconds(deadlock_timeout_ms, out),
                    .application_name => self.settings.applicationName(),
                    .timezone => self.settings.timeZone(),
                    .xmloption => if (self.settings.xml_document) "document" else "content",
                    .xmlbinary => if (self.settings.xml_binary_hex) "hex" else "base64",
                    .client_encoding => self.settings.client_encoding.label(),
                    .server_encoding => "UTF8",
                    .client_min_messages => @tagName(self.settings.client_min_messages),
                    .standard_conforming_strings => if (self.settings.nonstandard_strings) "off" else "on",
                    .integer_datetimes => "on",
                    .datestyle => self.settings.dateStyle(),
                    .intervalstyle => @tagName(self.settings.interval_style),
                    .default_table_access_method => "heap",
                    .default_tablespace => if (self.settings.explicit_default_tablespace) "pg_default" else "",
                    .extra_float_digits => return std.fmt.bufPrint(out, "{d}", .{self.settings.extra_float_digits}) catch unreachable,
                    .server_version => reportedVersion(self.postgres_version),
                    .server_version_num => self.postgres_version.numberText(),
                };
                @memcpy(out[0..value.len], value);
                return out[0..value.len];
            }

            fn showResult(self: *const Connection, which: Parameter, result: *Result, rows: bool) void {
                result.clear(0);
                result.command = .show;
                result.setColumns(1);
                const name = canonical(which);
                const name_length = @min(name.len, result.column_names[0].bytes.len);
                result.column_names[0] = .{ .len = name_length };
                @memcpy(result.column_names[0].bytes[0..name_length], name[0..name_length]);
                result.column_types[0] = .text;
                if (!rows) return;
                var buffer: [128]u8 = undefined;
                const value = self.showValue(which, &buffer);
                var text: Raw.Text = .{};
                const length = @min(value.len, text.bytes.len);
                text.len = length;
                @memcpy(text.bytes[0..length], value[0..length]);
                result.row_count = 1;
                if (result.rowCapacity() == 0) return;
                result.rowMut(0)[0] = .{ .text = text };
            }

            /// Parse analysis of an extended-protocol statement (U-02): each
            /// 0 in `oids` becomes the type the statement gives that $n.
            /// Transaction and session commands take no parameters (their
            /// unspecified ones are text); the rows are described in `result`.
            /// `scratch` holds one byte per parameter while binding.
            pub fn describeParameters(self: *Connection, source: []const u8, oids: []u32, scratch: []u8, result: *Result) !void {
                if (comptime !@hasDecl(Raw, "describeParameters")) return error.UnsupportedStatement;
                if (self.id == 0) return error.InvalidConnection;
                // A detached read (the reactor's shared gate, beside a writer
                // holding the store) describes in its own read context, as
                // describe() does: the Database's workspace is the writer's.
                // The reactor takes a statement Describe without parameters
                // detached (psql's \gdesc); it parsed into the shared pool.
                if (comptime @hasDecl(Raw, "ReadContext")) if (self.read_context) |context| {
                    if (self.failed or !self.detachedTransactionState() or self.pending.active) return error.InvalidParameterValue;
                    return context.describeParameters(&self.store.database, source, .{ .csn = self.store.database.csn }, oids, scratch, result);
                };
                const raw = self.db();
                const command = try raw.control(source);
                if (command != .none) {
                    if (self.failed) switch (command) {
                        .commit, .rollback, .rollback_to, .commit_chain, .rollback_chain => {},
                        else => return error.TransactionFailed,
                    };
                    for (oids) |*oid| if (oid.* == 0) {
                        oid.* = 25;
                    };
                    return self.describe(source, result);
                }
                if (self.failed) return error.TransactionFailed;
                return raw.describeParameters(self.tx, source, oids, scratch, result);
            }

            /// The table column behind each output column of a SELECT
            /// (Database.columnOrigins), for the MySQL and TDS codecs. A statement
            /// that does not bind has none: its execution reports why.
            pub fn columnOrigins(self: *Connection, source: []const u8, context: anytype, comptime each: anytype) void {
                if (comptime !@hasDecl(Raw, "columnOrigins")) return;
                if (self.id == 0 or self.failed or self.pending.active) return;
                if (comptime @hasDecl(Raw, "ReadContext")) if (self.read_context != null) return;
                // MySQL text: the columns are those of the engine's text.
                if (comptime has_mysql) if (self.mysqlLayer()) |workspace| {
                    if (MysqlLayer.queryText(workspace, self, source)) |text| {
                        const previous = self.mysqlEnter();
                        defer self.mysqlLeave(previous);
                        self.columnOrigins(text, context, each);
                    }
                    return self.clearMessages();
                };
                const raw = self.db();
                raw.columnOrigins(self.tx, source, context, each) catch {};
                self.clearMessages();
            }

            /// The schema an origin's `namespace` names (Database.originSchema).
            pub fn originSchema(self: *Connection, namespace: u32) []const u8 {
                if (comptime !@hasDecl(Raw, "originSchema")) return "";
                return self.db().originSchema(namespace);
            }

            /// Parse and bind without executing (PostgreSQL Describe).
            pub fn describe(self: *Connection, source: []const u8, result: *Result) !void {
                if (self.id == 0) return error.InvalidConnection;
                if (comptime has_mysql) if (self.mysqlLayer()) |workspace| return MysqlLayer.describe(workspace, self, source, result);
                if(comptime @hasDecl(Raw,"ReadContext")) if(self.read_context) |context| {
                    if(self.failed or !self.detachedTransactionState() or self.pending.active) return error.InvalidParameterValue;
                    if(context.preparation_error) |err| switch(err) {
                        error.QueryCanceled,error.QueryWorkLimit=>return err,
                        else=>{},
                    };
                    // The reactor bound this request's statement already (a
                    // portal or statement Describe, round 3): describe that
                    // plan, a copy of its row description, and keep it for
                    // the Execute that may follow in the same request. Only
                    // an executable plan of this request is ever retained,
                    // so its source is stable for the request.
                    if (context.prepared != null and context.preparation_error == null and
                        context.database == &self.store.database and same(source, context.source)) return context.describeResult(result);
                    // Describe may receive a transient interpolation buffer;
                    // never inspect a source retained from an earlier call.
                    return context.describe(&self.store.database,source,.{.csn=self.store.database.csn},result);
                };
                const raw = self.db();
                const command = try raw.control(source);
                switch (command) {
                    .commit, .rollback, .rollback_to, .commit_chain, .rollback_chain => {},
                    else => if (self.failed) return error.TransactionFailed,
                }
                switch (command) {
                    .none => return raw.describeIn(self.tx, source, result),
                    .show => |name| {
                        const which = parameter(name.slice()) orelse {
                            if (comptime has_engine_session) {
                                try raw.sessionShow(self.blockSlot(), name.slice(), result);
                                result.row_count = 0;
                                return;
                            }
                            return error.UndefinedSetting;
                        };
                        self.showResult(which, result, false);
                    },
                    else => result.clear(0),
                }
            }

            fn control(self: *Connection, command: anytype, result: *Result) !void {
                switch (command) {
                    .none => unreachable,
                    .begin => |modes| {
                        const fresh = !self.in_transaction;
                        const promote = self.postgres_extended_implicit or self.implicitSimpleQueryBlock();
                        if (comptime has_engine_session) {
                            if (fresh and self.lazyBeginAllowed(modes)) {
                                self.beginLazy(modes);
                            } else {
                                try self.beginTransaction();
                                // BEGIN inside a block only warns (its modes are ignored).
                                if (fresh) {
                                    try self.db().beginModes(self.tx.?, modes);
                                } else if (promote) {
                                    try self.materializeLazy();
                                    try self.db().setTransaction(self.tx.?, modes);
                                }
                            }
                        } else {
                            if (modes.isolation == .repeatable_read or modes.isolation == .serializable) return error.UnsupportedStatement;
                            try self.beginTransaction();
                        }
                        if (promote) {
                            self.postgres_extended_implicit = false;
                            if (self.simple_query_batch) |*batch| batch.implicit = false;
                        }
                        if (!fresh and !promote) self.warn("25001", "there is already a transaction in progress");
                        result.clear(0);
                        result.command = .begin;
                    },
                    .commit => {
                        const explicit = self.in_transaction and !self.postgres_extended_implicit and !self.implicitSimpleQueryBlock();
                        try self.commitTransactionWith(result);
                        if (!explicit) self.warn("25P01", "there is no transaction in progress");
                        result.clear(0);
                        result.command = .commit;
                    },
                    .rollback => {
                        const explicit = self.in_transaction and !self.postgres_extended_implicit and !self.implicitSimpleQueryBlock();
                        try self.rollbackTransaction();
                        if (!explicit) self.warn("25P01", "there is no transaction in progress");
                        result.clear(0);
                        result.command = .rollback;
                    },
                    // COMMIT / ROLLBACK AND CHAIN (T261, B11 wave 5): only in
                    // a transaction block (25P01); the block ends as COMMIT
                    // or ROLLBACK does and the next one begins at once with
                    // the same characteristics (session defaults after a
                    // failure outside any savepoint, as PostgreSQL's abort
                    // undoes them).
                    .commit_chain, .rollback_chain => {
                        const explicit = self.in_transaction and !self.postgres_extended_implicit and !self.implicitSimpleQueryBlock();
                        if (!explicit) return self.described(error.NoActiveTransaction, "{s} AND CHAIN can only be used in transaction blocks", .{if (command == .commit_chain) "COMMIT" else "ROLLBACK"});
                        if (comptime !has_engine_session) return error.UnsupportedStatement;
                        const failed = self.failed;
                        const modes = self.db().chainCharacteristics(self.tx.?, failed, if (comptime has_chain_modes) self.chain_modes else null);
                        const committing = command == .commit_chain;
                        if (committing) try self.commitTransactionWith(result) else try self.rollbackTransaction();
                        try self.beginTransaction();
                        if (modes) |chained| try self.db().beginModes(self.tx.?, chained);
                        if (comptime has_chain_modes) self.chain_modes = modes;
                        result.clear(0);
                        result.command = if (committing and !failed) .commit else .rollback;
                    },
                    .prepared_transaction => |prepared| {
                        if (comptime PreparedWal == void) return error.UnsupportedStatement;
                        switch (prepared.action) {
                            .prepare => {
                                if (!self.in_transaction or self.postgres_extended_implicit or self.implicitSimpleQueryBlock()) return error.NoActiveTransaction;
                                const slot = self.tx.?;
                                if (self.failed) {
                                    self.db().abort(slot);
                                    self.endTransaction(false);
                                    result.clear(0);
                                    result.command = .rollback;
                                    return;
                                }
                                // Deferred constraint triggers fire first (B11 wave 5).
                                if (comptime @hasDecl(Raw, "fireDeferredTriggers")) self.db().fireDeferredTriggers(slot, result) catch |err| {
                                    self.db().abort(slot);
                                    self.endTransaction(false);
                                    return err;
                                };
                                if (comptime @hasDecl(Raw, "touchedTemporaryObjects")) if (self.db().touchedTemporaryObjects(slot)) {
                                    const err = self.described(error.UnsupportedStatement, "cannot PREPARE a transaction that has operated on temporary objects", .{});
                                    self.db().abort(slot);
                                    self.endTransaction(false);
                                    return err;
                                };
                                self.store.prepareTransaction(slot, prepared.gid orelse {
                                    self.db().abort(slot);
                                    self.endTransaction(false);
                                    return error.InvalidParameterValue;
                                }) catch |err| {
                                    self.db().abort(slot);
                                    self.endTransaction(false);
                                    return err;
                                };
                                self.endTransaction(true);
                                result.clear(0);
                                result.command = .prepare_transaction;
                            },
                            .commit, .rollback => {
                                if (self.in_transaction or self.tx != null) return error.ActiveSqlTransaction;
                                const should_commit = prepared.action == .commit;
                                try self.store.resolvePrepared(prepared.gid orelse return error.InvalidParameterValue, should_commit);
                                result.clear(0);
                                result.command = if (should_commit) .commit_prepared else .rollback_prepared;
                            },
                        }
                    },
                    .savepoint => |name| {
                        if (!self.in_transaction or self.postgres_extended_implicit or self.implicitSimpleQueryBlock()) return self.described(error.NoActiveTransaction, "SAVEPOINT can only be used in transaction blocks", .{});
                        if (self.failed) return error.TransactionFailed;
                        try self.db().savepoint(self.tx.?, name.slice());
                        self.saved[self.saved_len] = .{ .current = self.settings, .base = self.base };
                        self.saved_len += 1;
                        result.clear(0);
                        result.command = .savepoint;
                    },
                    .release => |name| {
                        if (!self.in_transaction or self.postgres_extended_implicit or self.implicitSimpleQueryBlock()) return self.described(error.NoActiveTransaction, "RELEASE SAVEPOINT can only be used in transaction blocks", .{});
                        if (self.failed) return error.TransactionFailed;
                        self.saved_len = try self.db().release(self.tx.?, name.slice());
                        result.clear(0);
                        result.command = .release;
                    },
                    .rollback_to => |name| {
                        if (!self.in_transaction or self.postgres_extended_implicit or self.implicitSimpleQueryBlock()) return self.described(error.NoActiveTransaction, "ROLLBACK TO SAVEPOINT can only be used in transaction blocks", .{});
                        const depth = try self.db().rollbackTo(self.tx.?, name.slice());
                        self.rolled_back_to = depth;
                        self.settings = self.saved[depth].current;
                        self.base = self.saved[depth].base;
                        self.saved_len = depth + 1;
                        self.failed = false;
                        self.refreshTransactionTimeout();
                        result.clear(0);
                        result.command = .rollback;
                    },
                    .set => |set| {
                        if (self.failed) return error.TransactionFailed;
                        if (set.local and (!self.in_transaction or (self.postgres_extended_implicit and !self.pipelining()))) self.warn("25P01", "SET LOCAL can only be used in transaction blocks");
                        const which = parameter(set.name.slice()) orelse {
                            if (comptime !has_engine_session) return error.UndefinedSetting;
                            try self.db().sessionSet(self.blockSlot(), set.local, set.name.slice(), set.kind, set.value.slice());
                            result.clear(0);
                            result.command = .set;
                            return;
                        };
                        var placement_word: @TypeOf(set.value.bytes) = undefined;
                        const value = if (set.kind == .default) "" else if (set.kind == .word and
                            (which == .default_table_access_method or which == .default_tablespace))
                            placementName(set.value.slice(), &placement_word) else set.value.slice();
                        try self.setParameter(which, set.local, set.kind == .default, value);
                        result.clear(0);
                        result.command = .set;
                    },
                    .set_transaction => |modes| {
                        if (self.failed) return error.TransactionFailed;
                        if (comptime has_engine_session) {
                            // Outside a block SET TRANSACTION only warns.
                            if (self.in_transaction) try self.db().setTransaction(self.tx.?, modes);
                        } else if (modes.isolation == .repeatable_read or modes.isolation == .serializable) return error.UnsupportedStatement;
                        if (!self.in_transaction or (self.postgres_extended_implicit and !self.pipelining())) self.warn("25P01", "SET TRANSACTION can only be used in transaction blocks");
                        result.clear(0);
                        result.command = .set;
                    },
                    .set_session_characteristics => |modes| {
                        if (self.failed) return error.TransactionFailed;
                        if (comptime !has_engine_session) return error.UnsupportedStatement;
                        try self.db().sessionCharacteristics(self.blockSlot(), modes);
                        result.clear(0);
                        result.command = .set;
                    },
                    .show => |name| {
                        if (self.failed) return error.TransactionFailed;
                        const which = parameter(name.slice()) orelse {
                            if (comptime !has_engine_session) return error.UndefinedSetting;
                            return self.db().sessionShow(self.blockSlot(), name.slice(), result);
                        };
                        self.showResult(which, result, true);
                    },
                    .reset => |name| {
                        if (self.failed) return error.TransactionFailed;
                        if (name) |text| {
                            if (parameter(text.slice())) |which| {
                                restore(&self.settings, &self.startup, which);
                                restore(&self.base, &self.startup, which);
                            } else {
                                if (comptime !has_engine_session) return error.UndefinedSetting;
                                try self.db().sessionReset(self.blockSlot(), text.slice());
                            }
                        } else {
                            if (comptime has_engine_session) try self.db().sessionReset(self.blockSlot(), null);
                            self.settings = self.startup;
                            self.base = self.startup;
                        }
                        self.refreshTransactionTimeout();
                        result.clear(0);
                        result.command = .reset;
                    },
                }
            }

            fn restore(target: *Settings, source: *const Settings, which: Parameter) void {
                switch (which) {
                    .lock_timeout => target.lock_timeout_ms = source.lock_timeout_ms,
                    .statement_timeout => target.statement_timeout_ms = source.statement_timeout_ms,
                    .idle_in_transaction_session_timeout => target.idle_in_transaction_session_timeout_ms = source.idle_in_transaction_session_timeout_ms,
                    .transaction_timeout => target.transaction_timeout_ms = source.transaction_timeout_ms,
                    .xmloption => target.xml_document = source.xml_document,
                    .xmlbinary => target.xml_binary_hex = source.xml_binary_hex,
                    .standard_conforming_strings => target.nonstandard_strings = source.nonstandard_strings,
                    .client_min_messages => target.client_min_messages = source.client_min_messages,
                    .application_name => {
                        target.application_name = source.application_name;
                        target.application_name_len = source.application_name_len;
                    },
                    .timezone => {
                        target.timezone = source.timezone;
                        target.timezone_len = source.timezone_len;
                        target.zone = source.zone;
                    },
                    .datestyle => {
                        target.date_style = source.date_style;
                        target.date_order = source.date_order;
                    },
                    .intervalstyle => target.interval_style = source.interval_style,
                    .client_encoding => target.client_encoding = source.client_encoding,
                    .extra_float_digits => target.extra_float_digits = source.extra_float_digits,
                    .default_tablespace => target.explicit_default_tablespace = source.explicit_default_tablespace,
                    else => {},
                }
            }

            /// Terminal statement error policy (§4.4).
            fn terminal(self: *Connection, implicit: bool) void {
                self.pending = .{};
                self.cancel_requested = false;
                const slot = self.tx orelse return;
                // A MySQL statement fails alone: the transaction goes on.
                if (comptime has_mysql) if (!implicit and self.mysqlTranslated()) return self.db().abortStatement(slot);
                if (implicit) {
                    self.db().abort(slot);
                    self.tx = null;
                    self.transaction_deadline_ns = null;
                } else if (comptime @hasDecl(Raw, "abortStatement")) {
                    if (self.statement_rollback) return self.db().abortStatement(slot);
                    self.db().failScope(slot);
                    self.failed = true;
                    self.revertSettings();
                } else {
                    self.db().failScope(slot);
                    self.failed = true;
                    self.revertSettings();
                }
            }

            fn park(self: *Connection, source: []const u8, implicit: bool) void {
                const now = self.store.now_ns;
                self.pending = .{
                    .active = true,
                    .fingerprint = fingerprint(source),
                    .implicit = implicit,
                    .wake_epoch = self.store.database.wake_epoch,
                    .wait_start_ns = now,
                    .deadlock_check_ns = now + @as(i64, deadlock_timeout_ms) * 1000000,
                    .lock_deadline_ns = if (self.settings.lock_timeout_ms != 0) now + @as(i64, self.settings.lock_timeout_ms) * 1000000 else null,
                    .statement_deadline_ns = if (comptime has_control) self.execution_deadline_ns else if (self.settings.statement_timeout_ms != 0) now + @as(i64, self.settings.statement_timeout_ms) * 1000000 else null,
                    .waits = self.store.database.waitingFor(self.tx.?),
                };
                self.cancel_requested = false;
            }

            /// A re-parked statement waiting for different transactions starts
            /// a new lock wait: fresh deadlock check and lock_timeout.
            fn rewait(self: *Connection, slot: u16) void {
                const waits = self.store.database.waitingFor(slot);
                var changed = false;
                for (waits.bits, self.pending.waits.bits) |a, b| changed = changed or a != b;
                if (!changed) return;
                const now = self.store.now_ns;
                self.pending.waits = waits;
                self.pending.wait_start_ns = now;
                self.pending.deadlock_check_ns = now + @as(i64, deadlock_timeout_ms) * 1000000;
                self.pending.deadlock_checked = false;
                if (self.settings.lock_timeout_ms != 0) self.pending.lock_deadline_ns = now + @as(i64, self.settings.lock_timeout_ms) * 1000000;
            }

            fn finish(self: *Connection, slot: u16, implicit: bool, result: *Result) !void {
                self.pending = .{};
                self.cancel_requested = false;
                if (implicit) {
                    self.tx = null;
                    self.transaction_deadline_ns = null;
                    try self.store.commitAs(slot, result, self);
                    self.store.database.lastOutcomeInto(result);
                }
                if (comptime @hasField(Result, "mysql_generated_id")) {
                    if (self.dialect == .mysql and result.mysql_generated_id != 0) self.mysql_last_insert_id = result.mysql_generated_id;
                }
            }

            fn run(self: *Connection, source: []const u8, result: *Result, slot: u16, implicit: bool, resuming: bool, nonatomic: bool) !void {
                if (comptime has_control) {
                    if (!resuming) {
                        self.execution.reset(self.store.max_query_work);
                        self.execution.context = self;
                        self.execution.poll = &pollExecution;
                        const statement = self.settings.statement_timeout_ms;
                        const transaction = self.settings.transaction_timeout_ms;
                        self.execution_deadline_ns = if (statement != 0 and (transaction == 0 or statement < transaction))
                            self.monotonicNow() +| (@as(i64, statement) * 1000000) else null;
                        self.cancel_requested = false;
                    }
                }
                self.running_statement = true;
                if (!resuming) self.noteActivity(source);
                defer {
                    self.running_statement = false;
                    self.state_change_us = self.store.wallNow();
                    if (comptime has_control) self.store.database.session.control = null;
                }
                const writes = if (self.store.storageReady()) |_| true else |_| false;
                // A COMMIT inside the statement moves the transaction start;
                // an implicit statement's ends with it (proc-tx).
                const transaction_us = self.transaction_us;
                defer if (implicit) {
                    self.transaction_us = transaction_us;
                };
                self.statement_commit_error = null;
                const outcome = if (comptime has_engine_session and @hasDecl(Raw, "StatementTransactionControl"))
                    self.runStatement(slot, source, result, .{ .@"resume" = resuming, .writes = writes, .hold_result = implicit, .implicit = implicit,
                        .transaction_control = if (nonatomic) Raw.StatementTransactionControl{ .context = @ptrCast(self), .end = &endStatementTransaction } else null })
                else if (comptime has_engine_session)
                    self.runStatement(slot, source, result, .{ .@"resume" = resuming, .writes = writes, .hold_result = implicit, .implicit = implicit })
                else
                    self.runStatement(slot, source, result, .{ .@"resume" = resuming, .writes = writes, .hold_result = implicit });
                outcome catch |err| {
                    if (err == error.WouldBlock) {
                        if (!resuming) {
                            self.park(source, implicit);
                            self.pending.nonatomic = nonatomic;
                            return err;
                        }
                        return self.stillBlocked(slot, implicit);
                    }
                    self.terminal(implicit);
                    if (self.statement_commit_error) |stashed| {
                        self.statement_commit_error = null;
                        return stashed;
                    }
                    // Writes refused for unavailable storage; a READ ONLY
                    // transaction's own refusal stays 25006.
                    return if (err == error.ReadOnlyTransaction and !writes) error.StorageUnavailable else err;
                };
                self.checkExecutionTimeout() catch |err| {
                    self.terminal(implicit);
                    // statement_timeout's text, not a user's cancel (RB-33).
                    if (err == error.QueryCanceled) return self.described(error.QueryCanceled, statement_timeout_text, .{});
                    return err;
                };
                // DISCARD ALL resets this connection's settings too (RESET
                // ALL; U-12). Outside a block they become the session's.
                if (comptime @hasField(Raw, "outcome") and @hasField(@TypeOf(self.store.database.outcome.command), "discard_all")) {
                    if (self.store.database.outcome.command == .discard_all) {
                        self.settings = self.startup;
                        self.base = self.startup;
                        self.refreshTransactionTimeout();
                    }
                }
                if (self.resultStreamActive()) {
                    self.result_scan_implicit = implicit;
                    self.result_output_active = true;
                    return;
                }
                return self.finish(slot, implicit, result);
            }

            fn runStatement(self: *Connection, slot: u16, source: []const u8, result: *Result, given: @typeInfo(@TypeOf(Raw.statement)).@"fn".param_types[4].?) !void {
                var options = given;
                if (comptime @hasField(@TypeOf(options), "outside_block")) options.outside_block = self.outside_block;
                if (comptime has_result_scans) if (self.result_scan_requested and self.read_context == null)
                    return self.db().statementStreaming(slot, source, result, &self.result_scan, options);
                return self.db().statement(slot, source, result, options);
            }

            pub fn resultStreamActive(self: *const Connection) bool {
                if (comptime has_result_scans) return self.result_scan.active;
                return false;
            }

            pub fn resultStreamEndsTransaction(self: *Connection, source: []const u8) bool {
                if (!self.resultStreamActive()) return false;
                const ending_command = self.db().control(source) catch return false;
                return switch (ending_command) { .commit, .rollback => true, else => false };
            }

            fn discardResultScan(self: *Connection) void {
                if (comptime has_result_scans) if (self.result_scan.active) self.db().closeResultScan(&self.result_scan);
                self.result_scan_implicit = false;
                self.result_output_active = false;
                self.result_scan_error = null;
            }

            /// Abandon an output portal without failing an explicit block.
            /// An unfinished autocommit SELECT still owns an implicit slot.
            pub fn closeResultStream(self: *Connection) void {
                if (!self.resultStreamActive()) {
                    self.result_scan_error = null;
                    return;
                }
                const implicit = self.result_scan_implicit;
                self.discardResultScan();
                if (implicit) self.terminal(true);
            }

            pub fn abortResultStream(self: *Connection) void {
                if (!self.resultStreamActive()) return;
                const implicit = self.result_scan_implicit;
                self.discardResultScan();
                self.terminal(implicit);
            }

            /// Row description of a DECLAREd cursor of this session (a
            /// protocol Describe of it as a portal); false when none.
            pub fn describeCursor(self: *Connection, name: []const u8, result: *Result) !bool {
                if (comptime !@hasDecl(Raw, "describeCursor")) return false;
                if (self.id == 0) return error.InvalidConnection;
                return self.db().describeCursor(name, result);
            }

            pub fn nextResultBatch(self: *Connection, result: *Result, maximum: usize) !bool {
                return self.nextResultBatchIn(null, result, maximum);
            }

            /// The next batch of the open result stream; `source` is the
            /// exact statement text executeStreaming ran (a statement-bound
            /// scan binds it again for each batch).
            pub fn nextResultBatchFor(self: *Connection, source: []const u8, result: *Result, maximum: usize) !bool {
                if (comptime has_mysql) if (self.mysqlLayer()) |workspace| return MysqlLayer.nextBatch(workspace, self, source, result, maximum);
                return self.nextResultBatchIn(source, result, maximum);
            }

            fn nextResultBatchIn(self: *Connection, source: ?[]const u8, result: *Result, maximum: usize) !bool {
                if (comptime !has_result_scans) return error.UnsupportedStatement;
                if (self.result_scan_error) |err| {
                    self.result_scan_error = null;
                    return err;
                }
                if (!self.resultStreamActive()) return error.ObjectNotInPrerequisiteState;
                self.running_statement = true;
                defer {
                    self.running_statement = false;
                    if (comptime has_control) self.store.database.session.control = null;
                }
                pollExecution(self) catch |err| {
                    self.abortResultStream();
                    return err;
                };
                const batch = if (comptime @hasDecl(Raw, "nextResultScanFor")) (if (source) |text|
                    self.db().nextResultScanFor(&self.result_scan, text, result, maximum)
                else
                    self.db().nextResultScan(&self.result_scan, result, maximum)) else self.db().nextResultScan(&self.result_scan, result, maximum);
                return batch catch |err| {
                    self.abortResultStream();
                    return err;
                };
            }

            pub fn finishResultStream(self: *Connection, result: *Result) !void {
                if (!self.resultStreamActive()) return error.ObjectNotInPrerequisiteState;
                const slot = self.tx orelse return error.NoActiveTransaction;
                const implicit = self.result_scan_implicit;
                self.discardResultScan();
                try self.finish(slot, implicit, result);
            }

            /// The embedding polls while the peer cannot drain output. Release
            /// SQL resources immediately, retaining the error until buffered
            /// complete wire frames have drained and the codec can report it.
            pub fn pollResultStream(self: *Connection) void {
                if (!self.resultStreamActive() or !self.result_output_active) return;
                pollExecution(self) catch |err| {
                    self.abortResultStream();
                    self.result_scan_error = err;
                };
            }

            pub fn resultStreamDeadline(self: *const Connection) ?i64 {
                return if (self.result_output_active) self.execution_deadline_ns else null;
            }

            pub fn pauseResultStream(self: *Connection) void {
                self.result_output_active = false;
                self.execution_deadline_ns = null;
                self.cancel_requested = false;
            }

            pub fn resumeResultStream(self: *Connection) !void {
                if (self.result_scan_error) |err| {
                    self.result_scan_error = null;
                    return err;
                }
                if (!self.resultStreamActive()) return error.ObjectNotInPrerequisiteState;
                self.result_output_active = true;
                const statement_timeout = self.settings.statement_timeout_ms;
                const transaction_timeout = self.settings.transaction_timeout_ms;
                self.execution_deadline_ns = if (statement_timeout != 0 and
                    (transaction_timeout == 0 or statement_timeout < transaction_timeout))
                    self.monotonicNow() +| (@as(i64, statement_timeout) * 1000000) else null;
            }

            pub fn executeStreaming(self: *Connection, source: []const u8, result: *Result) !void {
                self.result_scan_requested = true;
                defer self.result_scan_requested = false;
                try self.executeMode(source, result, false);
            }

            pub fn executeExtendedStreaming(self: *Connection, source: []const u8, result: *Result) !void {
                self.result_scan_requested = true;
                defer self.result_scan_requested = false;
                try self.executeMode(source, result, true);
            }

            fn pollExecution(context: ?*anyopaque) ExecutionError!void {
                const self: *Connection = @ptrCast(@alignCast(context.?));
                if (self.store.interrupt_poll) |poll| poll(self.store.interrupt_context, self.id);
                // With both pending, a timeout that has passed is reported
                // and the cancel request is not (ProcessInterrupts tests
                // the timeout indicators before it words a user's cancel).
                self.checkExecutionTimeout() catch |err| {
                    if (err == error.QueryCanceled) return self.described(error.QueryCanceled, statement_timeout_text, .{});
                    return err;
                };
                if (self.cancel_requested) return self.described(error.QueryCanceled, cancel_request_text, .{});
            }

            /// What ended a detached statement at its caller's poll. The
            /// exclusive lane keeps its own timer and cancel flag
            /// (pollExecution); a read lane's belong to its scheduler, which
            /// names the cause so that both lanes tell the client the same.
            /// When more than one is pending the scheduler reports them in
            /// this order (a timeout before a cancel request, as
            /// pollExecution does).
            pub const DetachedEnding = enum { statement_timeout, cancel_request, peer_gone };

            /// The error a detached statement ends with for `cause`, worded
            /// in `context`'s own report, never in the database's (every
            /// worker shares that one and a read cannot write it). A gone
            /// peer gets no text: nobody reads it. Called from the poll that
            /// ends the statement only, so a poll that lets it continue
            /// costs what it did.
            pub fn detachedEnding(context: *Raw.ReadContext, cause: DetachedEnding) ExecutionError {
                if (comptime @hasDecl(Raw.ReadContext, "raiseWith")) switch (cause) {
                    .statement_timeout => _ = context.raiseWith(error.QueryCanceled).message(statement_timeout_text, .{}),
                    .cancel_request => _ = context.raiseWith(error.QueryCanceled).message(cancel_request_text, .{}),
                    .peer_gone => {},
                };
                return error.QueryCanceled;
            }

            fn checkExecutionTimeout(self: *const Connection) error{QueryCanceled, TransactionTimeout}!void {
                if (self.execution_deadline_ns == null and self.transaction_deadline_ns == null) return;
                const now = self.monotonicNow();
                const transaction = self.transaction_deadline_ns orelse std.math.maxInt(i64);
                const statement = self.execution_deadline_ns orelse std.math.maxInt(i64);
                if (self.transaction_deadline_ns != null and transaction <= statement and now >= transaction) return error.TransactionTimeout;
                if (self.execution_deadline_ns != null and now >= statement) return error.QueryCanceled;
            }

            /// A re-delivered statement is still waiting: apply its timers.
            fn stillBlocked(self: *Connection, slot: u16, implicit: bool) !void {
                self.rewait(slot);
                const now = self.store.now_ns;
                var outcome = self.pendingTimeout();
                if (outcome == null and !self.pending.deadlock_checked and now >= self.pending.deadlock_check_ns) {
                    self.pending.deadlock_checked = true;
                    if (self.store.database.deadlocked(slot)) outcome = error.DeadlockDetected;
                }
                if (outcome) |err| {
                    self.db().abortStatement(slot);
                    self.terminal(implicit);
                    return self.waitFailure(err);
                }
                self.pending.wake_epoch = self.store.database.wake_epoch;
                return error.WouldBlock;
            }

            fn pendingTimeout(self: *Connection) ?anyerror {
                const now = self.monotonicNow();
                var outcome: ?anyerror = null;
                var earliest: i64 = std.math.maxInt(i64);
                if (self.transaction_deadline_ns) |at| if (at <= now) {
                    outcome = error.TransactionTimeout;
                    earliest = at;
                };
                if (self.pending.lock_deadline_ns) |at| if (at <= now and at < earliest) {
                    outcome = error.LockNotAvailable;
                    earliest = at;
                };
                if (self.pending.statement_deadline_ns) |at| if (at <= now and at < earliest) {
                    outcome = error.QueryCanceled;
                };
                return outcome;
            }

            fn checkPendingTimeout(self: *Connection, slot: u16, implicit: bool) !void {
                const timeout = self.pendingTimeout() orelse return;
                self.db().abortStatement(slot);
                self.terminal(implicit);
                return self.waitFailure(timeout);
            }

            fn resumeStatement(self: *Connection, source: []const u8, result: *Result) !void {
                const slot = self.tx.?;
                const implicit = self.pending.implicit;
                try self.checkPendingTimeout(slot, implicit);
                if (fingerprint(source) != self.pending.fingerprint or self.cancel_requested) {
                    // A different statement while one is parked is an
                    // internal invariant failure; either way it is canceled.
                    self.db().abortStatement(slot);
                    self.terminal(implicit);
                    return error.QueryCanceled;
                }
                return self.run(source, result, slot, implicit, true, self.pending.nonatomic);
            }

            // ---- COPY (design §4.7, §5.17) ----------------------------------

            /// Parses and validates a COPY statement and binds its target
            /// (never executes). COPY TO writes its SELECT into `select`.
            pub fn copyDescribe(self: *Connection, source: []const u8, select: []u8) !Raw.CopyInfo {
                if (self.id == 0) return error.InvalidConnection;
                try self.settleOwnStaged();
                if (!self.pending.active) try self.checkTransactionTimeout();
                if (self.failed) return error.TransactionFailed;
                if (self.pending.active and self.pending.copy) return error.QueryCanceled;
                return self.db().copyInfo(self.tx, source, select);
            }

            /// Opens COPY FROM STDIN as one statement of the open block (or
            /// an implicit transaction). Its rows stay in the statement
            /// subtransaction until copyEnd; copyFail, an error or a
            /// disconnect rolls the whole COPY back. A table-lock wait
            /// parks it (WouldBlock): re-deliver the same statement.
            /// copyBegin with statement storage for the triggers COPY fires
            /// (B11 wave 5); it must outlive the COPY.
            pub fn copyBeginWith(self: *Connection, source: []const u8, result: *Result) !Raw.CopyInfo {
                return self.copyOpen(source, result);
            }

            pub fn copyBegin(self: *Connection, source: []const u8) !Raw.CopyInfo {
                return self.copyOpen(source, null);
            }

            fn copyOpen(self: *Connection, source: []const u8, storage: ?*Result) !Raw.CopyInfo {
                if (self.id == 0) return error.InvalidConnection;
                if (!self.failed) try self.materializeLazy();
                if (comptime @hasDecl(Raw, "copyStorage")) self.db().copyStorage(storage);
                if (self.pending.active) {
                    const slot = self.tx.?;
                    const implicit = self.pending.implicit;
                    try self.checkPendingTimeout(slot, implicit);
                    if (self.pending.copy or fingerprint(source) != self.pending.fingerprint or self.cancel_requested) {
                        self.db().abortStatement(slot);
                        self.terminal(implicit);
                        return error.QueryCanceled;
                    }
                    const info = self.db().copyBegin(slot, source, true) catch |err| {
                        if (err == error.WouldBlock) {
                            try self.stillBlocked(slot, implicit);
                            unreachable;
                        }
                        self.terminal(implicit);
                        return err;
                    };
                    self.pending = .{};
                    self.cancel_requested = false;
                    self.copy_implicit = implicit;
                    self.copy_rows = 0;
                    self.copy_progress = .{};
                    return info;
                }
                if (self.failed) return error.TransactionFailed;
                if (!self.autocommit and !self.in_transaction) try self.beginTransaction();
                self.statement_us = self.store.wallNow();
                const implicit = !self.in_transaction;
                const slot = if (self.tx) |slot| slot else blk: {
                    const slot = try self.db().begin();
                    self.tx = slot;
                    self.refreshTransactionTimeout();
                    break :blk slot;
                };
                self.store.storageReady() catch |err| {
                    self.terminal(implicit);
                    return err;
                };
                const info = self.db().copyBegin(slot, source, false) catch |err| {
                    if (err == error.WouldBlock) {
                        self.park(source, implicit);
                        return err;
                    }
                    self.terminal(implicit);
                    return err;
                };
                self.copy_implicit = implicit;
                self.copy_rows = 0;
                self.copy_progress = .{};
                return info;
            }

            /// Bytes of the client's copy stream (pg_stat_progress_copy).
            pub fn copyReceived(self: *Connection, count: usize) void {
                self.copy_progress.bytes += count;
            }

            /// One data row (fields in COPY column order, null = NULL).
            /// WouldBlock: the row is parked on a key wait and owned by the
            /// store; call copyResume when wakeReady() reports progress.
            /// Any other error has rolled the COPY back.
            pub fn copyRow(self: *Connection, source: []const u8, fields: []const ?[]const u8) !void {
                const slot = self.tx orelse return error.NoActiveTransaction;
                if (self.pending.active) return error.QueryCanceled;
                try self.checkTransactionTimeout();
                self.db().copyBuild(slot, source, fields, &self.copy_row) catch |err| {
                    self.terminal(self.copy_implicit);
                    return err;
                };
                return self.insertCopyRow(slot);
            }

            /// copyRow with the row's origin (line number, text, extra
            /// fields, DEFAULT markers): errors carry PostgreSQL's COPY
            /// CONTEXT line and ON_ERROR IGNORE applies.
            pub const CopyAt = if (@hasDecl(Raw, "CopyAt")) Raw.CopyAt else void;
            pub fn copyRowAt(self: *Connection, source: []const u8, fields: []const ?[]const u8, at: CopyAt) !void {
                const slot = self.tx orelse return error.NoActiveTransaction;
                if (self.pending.active) return error.QueryCanceled;
                try self.checkTransactionTimeout();
                self.db().copyBuildAt(slot, source, fields, at, &self.copy_row) catch |err| {
                    self.terminal(self.copy_implicit);
                    return err;
                };
                if (comptime @hasField(Raw, "copy_excluded")) {
                    if (self.db().copy_excluded) self.copy_progress.excluded += 1;
                }
                return self.insertCopyRowAt(slot, at);
            }

            /// Describe an error the COPY data stream itself has (framing,
            /// header line, end-of-copy marker), as PostgreSQL words it.
            pub fn copyRaise(self: *Connection, err: anytype) RaiseBuilder {
                return self.raise(err);
            }

            fn insertCopyRow(self: *Connection, slot: u16) !void {
                return self.insertCopyRowAt(slot, null);
            }

            fn insertCopyRowAt(self: *Connection, slot: u16, at: ?CopyAt) !void {
                const inserted = if (comptime @hasDecl(Raw, "copyInsertAt") and CopyAt != void)
                    (if (at) |origin| self.db().copyInsertAt(slot, &self.copy_row, origin) else self.db().copyInsert(slot, &self.copy_row))
                else
                    self.db().copyInsert(slot, &self.copy_row);
                inserted catch |err| {
                    if (err == error.WouldBlock) {
                        self.park("", self.copy_implicit);
                        self.pending.copy = true;
                        self.pending.rows_done = self.copy_rows;
                        return err;
                    }
                    self.terminal(self.copy_implicit);
                    return err;
                };
                self.copy_rows += 1;
            }

            /// A COPY row is parked on a key wait.
            pub fn copyBlocked(self: *const Connection) bool {
                return self.pending.active and self.pending.copy;
            }

            /// Re-checks the parked COPY row: inserted (pending cleared),
            /// still waiting (WouldBlock, timers applied) or a terminal
            /// error (23505 after the other inserter committed, 55P03,
            /// 57014, 40P01) with the COPY rolled back.
            pub fn copyResume(self: *Connection) !void {
                if (!self.copyBlocked()) return;
                const slot = self.tx.?;
                const implicit = self.pending.implicit;
                try self.checkPendingTimeout(slot, implicit);
                if (self.cancel_requested) {
                    self.db().abortStatement(slot);
                    self.terminal(implicit);
                    return error.QueryCanceled;
                }
                self.db().copyInsert(slot, &self.copy_row) catch |err| {
                    if (err == error.WouldBlock) return self.stillBlocked(slot, implicit);
                    self.terminal(implicit);
                    return err;
                };
                self.pending = .{};
                self.cancel_requested = false;
                self.copy_rows += 1;
            }

            /// Completes COPY FROM (CopyDone): commits an implicit
            /// transaction (53200 / storage errors abort it). Returns rows.
            pub fn copyEnd(self: *Connection) !usize {
                const slot = self.tx orelse return error.NoActiveTransaction;
                if (self.pending.active) return error.QueryCanceled;
                try self.checkTransactionTimeout();
                const rows = self.db().copyEnd(slot) catch |err| {
                    self.terminal(self.copy_implicit);
                    return err;
                };
                const storage: ?*Result = if (comptime @hasDecl(Raw, "copyStorageResult")) self.db().copyStorageResult() else null;
                if (self.copy_implicit) {
                    self.tx = null;
                    self.transaction_deadline_ns = null;
                    try self.store.commitAs(slot, storage, self);
                }
                return rows;
            }

            /// COPY FROM / TO 'file': the engine's file streams (the
            /// server's, setLargeObjectFiles), worded as PostgreSQL's.
            pub fn copyFileOpen(self: *Connection, path: []const u8, writing: bool) !usize {
                const handle = try self.db().copyFileOpen(path, writing);
                if (comptime @hasDecl(Raw, "copyFileSize")) if (!writing) {
                    self.copy_progress.file = true;
                    self.copy_progress.total = self.db().copyFileSize(handle) catch |err| {
                        self.db().copyFileClose(handle, true) catch {};
                        return err;
                    };
                };
                return handle;
            }

            pub fn copyFileRead(self: *Connection, handle: usize, output: []u8) !usize {
                const count = try self.db().copyFileRead(handle, output);
                self.copy_progress.bytes += count;
                return count;
            }

            pub fn copyFileWrite(self: *Connection, handle: usize, bytes: []const u8) !void {
                return self.db().copyFileWrite(handle, bytes);
            }

            pub fn copyFileClose(self: *Connection, handle: usize, failed: bool) !void {
                return self.db().copyFileClose(handle, failed);
            }

            /// Closes a COPY file outside a frame (a disconnect).
            pub const CopyFileClose = Raw.CopyFileClose;
            pub fn copyFileCloser(self: *Connection) ?CopyFileClose {
                return self.db().copyFileCloser();
            }

            /// CopyFail, malformed data or a protocol error: rolls the COPY
            /// back (and the implicit transaction, or fails the block).
            pub fn copyFail(self: *Connection) void {
                if (self.id == 0) return;
                self.terminal(self.copy_implicit);
            }

            /// Only an authorized plan installed by the detached scheduler
            /// can bypass parsing the portal's rendered SQL.
            pub fn executeDetachedPrimaryKey(self: *Connection, source: []const u8, oid: u32, key: ?i64, fallback: []const u8, result: *Result) !bool {
                if (comptime !detached_primary_key) return false;
                const context = self.read_context orelse return false;
                // A lazy transaction block reads its PK plans here too (at
                // the snapshot the plan was prepared for: the block's).
                if (self.id == 0 or !self.running_statement or self.failed or (self.in_transaction and !self.lazy_block) or self.tx != null or
                    !self.autocommit or self.pending.active or self.dialect != .postgres) return false;
                if (comptime has_engine_session) {
                    if (self.engine_session.values.role != 0 or self.engine_session.sessionUser() != 10) return false;
                }
                const data_type: @TypeOf(@as(Result, undefined).column_types[0]) = switch (oid) {
                    20 => .integer, 21 => .smallint, 23 => .integer32, else => return false,
                };
                if (!context.primaryKeyMatches(source, data_type)) return false;
                const raw = &self.store.database;
                const snap: Raw.Snapshot = if (self.lazy_block) context.snapshot else .{.csn=raw.csn};
                const argument: Raw.Cell = if (key) |value| .{.integer=value} else .null_value;
                if (self.lazy_block) self.recordLazyReads(context);
                if (!try context.runPrimaryKey(raw, snap, &argument, result)) try context.execute(raw, fallback, snap, result);
                return true;
            }

            pub fn execute(self: *Connection, source: []const u8, result: *Result) !void {
                return self.executeMode(source, result, false);
            }

            // ---- the MySQL dialect layer (sql/mysql_dialect.sig) ------------

            /// @@variables are the layer's (the protocol answers its own).
            pub const mysql_system_variables = has_mysql;

            /// The layer's memory when this connection's next statement is
            /// MySQL text for it; null while the layer runs its own.
            fn mysqlLayer(self: *const Connection) ?*MysqlWorkspace {
                if (comptime !has_mysql) return null;
                if (self.dialect != .mysql or self.mysql_running or self.read_context != null) return null;
                return self.store.mysql_workspace;
            }

            fn mysqlTranslated(self: *const Connection) bool {
                return self.dialect == .mysql and self.store.mysql_workspace != null;
            }

            /// Takes a session for this connection (kept until disconnect).
            pub fn mysqlAttach(self: *Connection) error{SessionCapacity}!void {
                if (comptime !has_mysql) return;
                if (self.mysql != null) return;
                const workspace = self.store.mysql_workspace orelse return error.SessionCapacity;
                for (workspace.sessions) |*slot| {
                    if (slot.taken.cmpxchgStrong(false, true, .acq_rel, .monotonic) != null) continue;
                    slot.session = .{};
                    self.mysql = &slot.session;
                    return;
                }
                return error.SessionCapacity;
            }

            fn mysqlDetach(self: *Connection) void {
                const session = self.mysql orelse return;
                self.mysql = null;
                const slot: *MysqlSessionSlot = @alignCast(@fieldParentPtr("session", session));
                slot.taken.store(false, .release);
            }

            /// Runs PostgreSQL text the layer made, as one statement of this
            /// connection. `stream`: its rows may be read in batches.
            pub fn mysqlEngine(self: *Connection, source: []const u8, result: *Result, stream: bool) anyerror!void {
                if (comptime !has_mysql) return error.UnsupportedStatement;
                const requested = self.result_scan_requested;
                self.result_scan_requested = stream;
                const previous = self.mysqlEnter();
                defer {
                    self.mysqlLeave(previous);
                    self.result_scan_requested = requested;
                }
                try self.executeMode(source, result, false);
            }

            pub fn mysqlDescribe(self: *Connection, source: []const u8, result: *Result) anyerror!void {
                if (comptime !has_mysql) return error.UnsupportedStatement;
                const previous = self.mysqlEnter();
                defer self.mysqlLeave(previous);
                try self.describe(source, result);
            }

            pub fn mysqlBatch(self: *Connection, source: []const u8, result: *Result, maximum: usize) anyerror!bool {
                if (comptime !has_mysql) return error.UnsupportedStatement;
                const previous = self.mysqlEnter();
                defer self.mysqlLeave(previous);
                return self.nextResultBatchIn(source, result, maximum);
            }

            fn mysqlEnter(self: *Connection) MysqlHook {
                const raw = &self.store.database;
                const previous = raw.host_functions;
                self.mysql_hook = &self.store.mysql_workspace.?.hook;
                raw.setHostFunctions(self.mysql_hook);
                self.mysql_running = true;
                return previous;
            }

            fn mysqlLeave(self: *Connection, previous: MysqlHook) void {
                self.mysql_running = false;
                self.mysql_hook = null;
                self.store.database.setHostFunctions(previous);
            }

            pub fn mysqlNoBackslashEscapes(self: *const Connection) bool {
                if (comptime !has_mysql) return false;
                return if (self.mysql) |session| session.mode.no_backslash_escapes else false;
            }

            pub fn mysqlWarningCount(self: *const Connection) u16 {
                if (comptime !has_mysql) return 0;
                return if (self.mysql) |session| session.warning_len else 0;
            }

            /// MySQL's number and SQLSTATE of a failure whose message the
            /// layer wrote (null: the error's general number).
            pub fn mysqlErrorNumber(err: anyerror, message: []const u8) ?(if (has_mysql) MysqlLayer.Number else void) {
                return if (comptime has_mysql) MysqlLayer.errorNumber(err, message) else null;
            }

            /// The protocol's own variables (character sets, set by the
            /// login and SET NAMES), for the statements that read them
            /// together with the layer's.
            pub fn mysqlSessionVariable(self: *Connection, name: []const u8, value: []const u8) void {
                if (comptime has_mysql) if (self.store.mysql_workspace != null) MysqlLayer.setVariable(self, name, value);
            }

            /// The MySQL type of a column (columnOrigins) where the engine's
            /// own does not tell it: `tinyint(1)`, `int unsigned`,
            /// `enum(...)`; "" elsewhere.
            pub fn mysqlTypeName(self: *Connection, domain: u32) []const u8 {
                return if (comptime has_mysql) MysqlLayer.typeName(self, domain) else "";
            }

            /// SHOW WARNINGS lists a failed statement as the client got it.
            pub fn mysqlDiagnostic(self: *Connection, code: u16, message: []const u8) void {
                if (comptime !has_mysql) return;
                const session = self.mysql orelse return;
                if (session.warning_len != 0 and session.warnings[session.warning_len - 1].failure) session.warning_len -= 1;
                session.failed(code, message);
            }

            pub fn mysqlUseDatabase(self: *Connection, name: []const u8) anyerror!void {
                if (comptime !has_mysql) return error.UndefinedSchema;
                return MysqlLayer.useDatabase(self, name);
            }

            pub fn mysqlResetSession(self: *Connection) void {
                if (comptime has_mysql) MysqlLayer.resetSession(self);
            }

            /// The reactor owns the database read gate and a private context.
            /// A cache miss leaves the request to the ordinary portal path.
            pub fn executeCachedDetachedPrimaryKey(self: *Connection, source: []const u8, oid: u32, key: ?i64, result: *Result) !bool {
                if (comptime !detached_cached_primary_key) return false;
                const context = self.read_context orelse return false;
                const data_type = self.detachedKeyType(oid) orelse return false;
                const raw = &self.store.database;
                const argument: Raw.Cell = if (key) |value| .{ .integer = value } else .null_value;
                const snapshot: Raw.Snapshot = .{ .csn = self.detachedReadCsn(raw.csn) };
                if (!try context.runCachedPrimaryKey(raw, source, snapshot, data_type, &argument, result)) return false;
                self.noteCachedKeyRead(context, source, snapshot, data_type);
                return true;
            }

            pub fn viewCachedDetachedPrimaryKey(self: *Connection, source: []const u8, oid: u32, key: ?i64, output: []u8) !?DetachedKeyView {
                if (comptime DetachedKeyView == void) return null;
                const context = self.read_context orelse return null;
                const data_type = self.detachedKeyType(oid) orelse return null;
                const raw = &self.store.database;
                const argument: Raw.Cell = if (key) |value| .{ .integer = value } else .null_value;
                const snapshot: Raw.Snapshot = .{ .csn = self.detachedReadCsn(raw.csn) };
                const view = try context.cachedPrimaryKeyView(raw, source, snapshot, data_type, &argument, output) orelse return null;
                self.noteCachedKeyRead(context, source, snapshot, data_type);
                return view;
            }

            /// A lazy block's fused PK read: ACCESS SHARE on its table once
            /// the block materializes, and pg_stat_activity's statement.
            fn noteCachedKeyRead(self: *Connection, context: *const Raw.ReadContext, source: []const u8, snapshot: Raw.Snapshot, data_type: @TypeOf(@as(Result, undefined).column_types[0])) void {
                if (comptime !lazy_blocks) return;
                if (!self.lazy_block) return;
                if (context.cachedPrimaryKeyTable(&self.store.database, source, snapshot, data_type)) |table| self.lazyTable(table);
                self.noteLazyActivity(source);
            }

            /// Autocommit or a lazy transaction block (its reads take the
            /// block's snapshot: detachedReadCsn).
            fn detachedKeyType(self: *const Connection, oid: u32) ?@TypeOf(@as(Result, undefined).column_types[0]) {
                if (self.id == 0 or !self.running_statement or self.failed or (self.in_transaction and !self.lazy_block) or self.tx != null or
                    !self.autocommit or self.pending.active or self.dialect != .postgres or !self.detachedIdentity()) return null;
                return switch (oid) {
                    20 => .integer,
                    21 => .smallint,
                    23 => .integer32,
                    else => null,
                };
            }

            /// A FunctionCall or a simple SELECT carrying large-object bytes.
            /// It uses the same storage readiness and durable commit boundary
            /// as SQL and owns a slot only for the duration of an implicit call.
            pub fn largeObject(self: *Connection, request: Raw.LargeObjectRequest, output: []u8, extended: bool) !Raw.LargeObjectResponse {
                if (self.id == 0) return error.InvalidConnection;
                if (self.read_context == null) try self.settleOwnStaged();
                if (self.failed or self.pending.active) return error.TransactionFailed;
                if (self.dialect != .postgres or self.read_context != null) return error.UnsupportedStatement;
                try self.materializeLazy();
                if (extended) try self.beginExtendedGroup();
                const implicit = !self.in_transaction;
                if (implicit) try self.beginTransaction();
                errdefer if (implicit) self.rollbackTransaction() catch unreachable;
                try self.checkTransactionTimeout();
                const ready = if (self.store.storageReady()) |_| true else |_| false;
                const response = self.db().largeObjectStatement(self.tx.?, request, output, ready) catch |err| {
                    return if (err == error.ReadOnlyTransaction and !ready) error.StorageUnavailable else err;
                };
                if (implicit) try self.commitTransaction();
                return response;
            }

            pub fn executeExtended(self: *Connection, source: []const u8, result: *Result) !void {
                return self.executeMode(source, result, true);
            }

            fn executeMode(self: *Connection, source: []const u8, result: *Result, extended: bool) !void {
                self.notices.clear();
                self.clearMessages();
                if (self.id == 0) return error.InvalidConnection;
                if (self.read_context == null) {
                    try self.settleOwnStaged();
                    if (self.deferred_fail_scope) {
                        self.deferred_fail_scope = false;
                        if (self.in_transaction) if (self.tx) |slot| self.db().failScope(slot);
                    }
                }
                if (source.len == 0) return error.Syntax;
                // (a stream request belongs to the statement, not to the
                // steps the layer runs around it)
                if (comptime has_mysql) if (self.mysqlLayer()) |workspace| return MysqlLayer.execute(workspace, self, source, result, self.result_scan_requested);
                // A program limit, not a syntax error (54000; B12 wave 7, LIM-35).
                if (source.len > max_statement_bytes) return self.described(error.ProgramLimitExceeded, "statement is too long: {d} bytes, maximum is {d}", .{ source.len, max_statement_bytes });
                if(comptime @hasDecl(Raw,"ReadContext")) if(self.read_context) |context| {
                    if(!self.detachedIdentity() or self.failed or !self.detachedTransactionState() or self.pending.active or self.settings.transaction_timeout_ms != 0 or
                        context.database==null or context.database.?!=&self.store.database or !same(source,context.source)) return error.InvalidParameterValue;
                    // Metadata-only Describe invalidates executable preparation.
                    // Rebind under the same caller-held read snapshot before run.
                    if(context.prepared==null and context.preparation_error==null)
                        try context.prepare(&self.store.database,source,context.snapshot);
                    if(comptime @hasDecl(Raw.ReadContext,"markTableReads")) if(self.in_transaction) if(self.tx) |slot| context.markTableReads(&self.store.database,slot);
                    if (self.lazy_block) {
                        self.recordLazyReads(context);
                        self.noteLazyActivity(source);
                    }
                    self.extended_detached_read = extended;
                    if (comptime has_read_cache) if (self.store.read_result_cache) |cache| {
                        if (self.detachedCacheProfile()) return context.runCached(result, cache);
                    };
                    return context.run(result);
                };
                if (self.pending.active) return self.resumeStatement(source, result);
                try self.checkTransactionTimeout();
                // Bounded MySQL/TDS session commands. Long SQL still goes
                // intact to the strict parser without a second SQL-sized copy.
                var command: [256]u8 = undefined;
                var count: usize = 0;
                var pending_space = false;
                var long_command = false;
                for (source) |byte| {
                    if (whitespace(byte)) {
                        pending_space = count != 0;
                        continue;
                    }
                    if (pending_space and byte != ';') {
                        if (count == command.len) {
                            long_command = true;
                            break;
                        }
                        command[count] = ' ';
                        count += 1;
                    }
                    pending_space = false;
                    if (count == command.len) {
                        long_command = true;
                        break;
                    }
                    command[count] = upper(byte);
                    count += 1;
                }
                if (count != 0 and command[count - 1] == ';') count -= 1;
                const cmd = if (long_command) "" else command[0..count];
                if (self.dialect == .mysql) {
                    for ([_][]const u8{ "SET SESSION SQL_MODE", "SET SQL_MODE" }) |prefix| {
                        if (cmd.len <= prefix.len or !same(prefix, cmd[0..prefix.len])) continue;
                        var assignment = cmd[prefix.len..];
                        while (assignment.len != 0 and assignment[0] == ' ') assignment = assignment[1..];
                        if (assignment.len == 0 or assignment[0] != '=') continue;
                        assignment = assignment[1..];
                        while (assignment.len != 0 and assignment[0] == ' ') assignment = assignment[1..];
                        if (self.failed) return error.TransactionFailed;
                        if (same(assignment, "'NO_AUTO_VALUE_ON_ZERO'")) self.mysql_keep_zero = true
                        else if (same(assignment, "''")) self.mysql_keep_zero = false else return error.UnsupportedStatement;
                        result.clear(0);
                        return;
                    }
                }
                if (same(cmd, "SET AUTOCOMMIT = 0") or same(cmd, "SET AUTOCOMMIT=0") or same(cmd, "SET AUTOCOMMIT = 1") or same(cmd, "SET AUTOCOMMIT=1")) {
                    if (self.failed) return error.TransactionFailed;
                    try self.setAutocommit(cmd[cmd.len - 1] == '1');
                    result.clear(0);
                    return;
                }
                if (same(cmd, "SET NAMES UTF8MB4") or same(cmd, "SET NAMES UTF8") or same(cmd, "SET TEXTSIZE 2147483647")) {
                    if (self.failed) return error.TransactionFailed;
                    result.clear(0);
                    return;
                }
                const command_kind = self.db().control(source) catch |err| {
                    self.failTransaction();
                    return err;
                };
                // A lazy block's first statement that is not BEGIN, COMMIT or
                // ROLLBACK runs serialized with the block's transaction slot.
                if (self.lazy_block) switch (command_kind) {
                    .begin, .commit, .rollback => {},
                    .none => if (!self.failed) try self.materializeLazy(),
                    else => try self.materializeLazy(),
                };
                // PostgreSQL runs the first command of an extended group
                // outside a transaction block: a CALL / DO there may end the
                // transaction; a later pipelined one may not (proc-tx).
                const fresh_group = extended and !self.in_transaction and !self.extended_detached_read;
                // The group's first statement runs before PostgreSQL sets
                // XACT_FLAGS_PIPELINING; every later one sees a block.
                const outside_block = extended and (fresh_group or (self.postgres_extended_implicit and self.extended_statements == 0 and !self.extended_detached_read));
                defer if (extended and self.postgres_extended_implicit) {
                    self.extended_statements +|= 1;
                };
                if (extended and !self.in_transaction) switch (command_kind) {
                    .none, .set, .reset, .set_transaction, .set_session_characteristics, .show => {
                        try self.beginExtendedGroup();
                    },
                    else => {},
                };
                if (command_kind != .none) {
                    const was_block = self.in_transaction;
                    self.control(command_kind, result) catch |err| {
                        if (was_block and self.in_transaction) self.failTransaction();
                        return err;
                    };
                    return;
                }
                if (self.failed) return error.TransactionFailed;
                if (!self.autocommit and !self.in_transaction) try self.beginTransaction();
                self.statement_us = if (self.simple_query_batch) |batch| batch.statement_us else self.store.wallNow();
                const implicit = !self.in_transaction;
                const slot = if (self.tx) |slot| slot else blk: {
                    const slot = try self.db().begin();
                    self.tx = slot;
                    self.refreshTransactionTimeout();
                    break :blk slot;
                };
                const nonatomic = implicit or (fresh_group and self.postgres_extended_implicit);
                self.outside_block = outside_block and self.postgres_extended_implicit;
                defer self.outside_block = false;
                return self.run(source, result, slot, implicit, false, nonatomic);
            }

            /// TransactionControl.end for a COMMIT / ROLLBACK inside the
            /// running CALL / DO (proc-tx, B11 wave 5): the transaction ends
            /// exactly as COMMIT ends one (deferred checks, its record
            /// written and synced through commit_fn, then published) or as
            /// ROLLBACK does, and the engine begins the next one in the same
            /// slot. The next transaction starts its clock and deadline; in
            /// a block-like extended group SET LOCAL values end too. A
            /// failure (the transaction rolled back, the store's error kept
            /// for the statement) ends the CALL with that error.
            fn endStatementTransaction(context: *anyopaque, slot: u16, committing: bool) ExecutionError!void {
                const self: *Connection = @ptrCast(@alignCast(context));
                var ended: anyerror!void = {};
                if (committing) {
                    // The engine fired the deferred trigger events already.
                    ended = self.store.commit(slot, null);
                } else self.store.database.abort(slot);
                const committed = if (ended) |_| committing else |_| false;
                if (self.in_transaction) {
                    self.settings = if (committed) self.base else self.tx_start;
                    self.base = self.settings;
                    self.tx_start = self.settings;
                    self.saved_len = 0;
                }
                self.transaction_us = self.store.wallNow();
                if (comptime has_session) self.store.database.session.transaction_us = self.transaction_us orelse self.statement_us;
                self.transaction_deadline_ns = null;
                self.refreshTransactionTimeout();
                ended catch |err| {
                    self.statement_commit_error = err;
                    // Reported as `err` by run(); this only unwinds the CALL.
                    return error.TransactionLogCapacity;
                };
            }
        };
    };
}
