//! What a MySQL session keeps for its dialect (dialect-only): the current
//! database, SQL_MODE, user variables, LAST_INSERT_ID / FOUND_ROWS /
//! ROW_COUNT, warnings, and the system variables SET and SHOW know.
const std = @import("std");
const functions = @import("mysql_functions.sig");
const types = @import("types.sig");

pub const Mode = struct {
    strict: bool = true,
    only_full_group_by: bool = true,
    pipes_as_concat: bool = false,
    ansi_quotes: bool = false,
    no_backslash_escapes: bool = false,
    no_auto_value_on_zero: bool = false,
    no_zero_date: bool = true,

    /// Reads a SQL_MODE list; false for a mode MySQL 8 does not have.
    pub fn parse(self: *Mode, list: []const u8) bool {
        var next: Mode = .{ .strict = false, .only_full_group_by = false, .no_zero_date = false };
        var parts = std.mem.splitScalar(u8, list, ',');
        while (parts.next()) |raw| {
            const part = std.mem.trim(u8, raw, " ");
            if (part.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(part, "STRICT_TRANS_TABLES") or std.ascii.eqlIgnoreCase(part, "STRICT_ALL_TABLES")) {
                next.strict = true;
            } else if (std.ascii.eqlIgnoreCase(part, "TRADITIONAL")) {
                next.strict = true;
                next.no_zero_date = true;
            } else if (std.ascii.eqlIgnoreCase(part, "ONLY_FULL_GROUP_BY")) {
                next.only_full_group_by = true;
            } else if (std.ascii.eqlIgnoreCase(part, "PIPES_AS_CONCAT")) {
                next.pipes_as_concat = true;
            } else if (std.ascii.eqlIgnoreCase(part, "ANSI_QUOTES")) {
                next.ansi_quotes = true;
            } else if (std.ascii.eqlIgnoreCase(part, "ANSI")) {
                next.pipes_as_concat = true;
                next.ansi_quotes = true;
                next.only_full_group_by = true;
            } else if (std.ascii.eqlIgnoreCase(part, "NO_BACKSLASH_ESCAPES")) {
                next.no_backslash_escapes = true;
            } else if (std.ascii.eqlIgnoreCase(part, "NO_AUTO_VALUE_ON_ZERO")) {
                next.no_auto_value_on_zero = true;
            } else if (std.ascii.eqlIgnoreCase(part, "NO_ZERO_DATE") or std.ascii.eqlIgnoreCase(part, "NO_ZERO_IN_DATE")) {
                next.no_zero_date = true;
            } else {
                const accepted = [_][]const u8{ "ERROR_FOR_DIVISION_BY_ZERO", "NO_ENGINE_SUBSTITUTION", "NO_UNSIGNED_SUBTRACTION", "ALLOW_INVALID_DATES", "HIGH_NOT_PRECEDENCE", "IGNORE_SPACE", "NO_DIR_IN_CREATE", "REAL_AS_FLOAT", "PAD_CHAR_TO_FULL_LENGTH", "TIME_TRUNCATE_FRACTIONAL" };
                for (accepted) |name| {
                    if (std.ascii.eqlIgnoreCase(name, part)) break;
                } else return false;
            }
        }
        self.* = next;
        return true;
    }

    /// @@sql_mode, in MySQL's order.
    pub fn text(self: *const Mode, out: []u8) []const u8 {
        var len: usize = 0;
        const parts = [_]struct { on: bool, name: []const u8 }{
            .{ .on = self.pipes_as_concat, .name = "PIPES_AS_CONCAT" },
            .{ .on = self.ansi_quotes, .name = "ANSI_QUOTES" },
            .{ .on = self.only_full_group_by, .name = "ONLY_FULL_GROUP_BY" },
            .{ .on = self.no_auto_value_on_zero, .name = "NO_AUTO_VALUE_ON_ZERO" },
            .{ .on = self.no_backslash_escapes, .name = "NO_BACKSLASH_ESCAPES" },
            .{ .on = self.strict, .name = "STRICT_TRANS_TABLES" },
            .{ .on = self.no_zero_date, .name = "NO_ZERO_IN_DATE,NO_ZERO_DATE" },
            .{ .on = self.strict, .name = "ERROR_FOR_DIVISION_BY_ZERO" },
        };
        for (&parts) |*part| {
            if (!part.on or len + part.name.len + 1 > out.len) continue;
            if (len != 0) {
                out[len] = ',';
                len += 1;
            }
            @memcpy(out[len..][0..part.name.len], part.name);
            len += part.name.len;
        }
        return out[0..len];
    }
};

pub const Warning = struct {
    code: u16 = 0,
    note: bool = false,
    /// The statement's error, which SHOW WARNINGS lists too.
    failure: bool = false,
    len: u8 = 0,
    text: [160]u8 = @splat(0),
};

pub const warning_count = 8;
pub const override_count = 12;

/// A system variable SET changed for this session.
pub const Override = struct {
    index: u16 = 0,
    used: bool = false,
    len: u8 = 0,
    text: [96]u8 = @splat(0),
};

pub const Isolation = enum(u8) { read_uncommitted, read_committed, repeatable_read, serializable };

/// What holds the steps of a statement together: nothing (one engine
/// statement), a transaction of their own, a savepoint in the open one.
pub const StepMode = enum(u8) { single, transaction, savepoint };

pub const Session = struct {
    mode: Mode = .{},
    state: functions.State = .{},
    database: [64]u8 = @splat(0),
    database_len: u8 = 0,
    /// USE ran (or COM_INIT_DB): `database` replaces the login's.
    database_set: bool = false,
    isolation: Isolation = .repeatable_read,
    /// SET TRANSACTION without SESSION: the next transaction only.
    next_isolation: ?Isolation = null,
    next_read_only: ?bool = null,
    found_rows: i64 = 0,
    row_count: i64 = -1,
    last_insert_id: u64 = 0,
    warnings: [warning_count]Warning = @splat(.{}),
    warning_len: u8 = 0,
    overrides: [override_count]Override = @splat(.{}),
    /// The multi-statement translation this connection is inside of (a
    /// parked step is delivered again), and that translation's text.
    step: u16 = 0,
    step_source: u64 = 0,
    /// The catalog a parked translation read: the transaction's own
    /// changes before it (`step_own`) up to this command number.
    step_own: bool = false,
    step_cid: u32 = 0,
    /// Affected rows and the first generated number of its earlier steps.
    step_affected: usize = 0,
    step_insert_id: u64 = 0,
    step_unchanged: usize = 0,
    /// What the statement is, for the protocol's answer: its last main
    /// step's command. A COMMIT or RELEASE after it has another.
    step_command: types.CommandTag = .none,
    /// Rows for FOUND_ROWS(), and whether SQL_CALC_FOUND_ROWS counted them.
    step_rows: i64 = 0,
    step_counted: bool = false,
    /// ON DUPLICATE KEY UPDATE runs its rows one by one.
    step_split: bool = false,
    step_mode: StepMode = .single,

    pub fn databaseName(self: *const Session) []const u8 {
        return self.database[0..self.database_len];
    }

    /// What SET gave a variable in this session, else its default.
    pub fn variable(self: *const Session, index: u16) []const u8 {
        for (&self.overrides) |*entry| if (entry.used and entry.index == index) return entry.text[0..entry.len];
        return variables[index].value;
    }

    pub fn integerVariable(self: *const Session, name: []const u8) i64 {
        const index = variableIndex(name) orelse return 0;
        return std.fmt.parseInt(i64, self.variable(index), 10) catch 0;
    }

    /// False when too many variables were changed.
    pub fn setVariable(self: *Session, index: u16, value: []const u8) bool {
        if (value.len > 96) return false;
        var slot: ?*Override = null;
        for (&self.overrides) |*entry| {
            if (entry.used and entry.index == index) {
                slot = entry;
                break;
            }
            if (!entry.used and slot == null) slot = entry;
        }
        const entry = slot orelse return false;
        entry.* = .{ .index = index, .used = true, .len = @intCast(value.len) };
        @memcpy(entry.text[0..value.len], value);
        return true;
    }

    pub fn setDatabase(self: *Session, name: []const u8) bool {
        if (name.len > self.database.len) return false;
        @memcpy(self.database[0..name.len], name);
        self.database_len = @intCast(name.len);
        self.database_set = true;
        return true;
    }

    pub fn warn(self: *Session, code: u16, note: bool, message: []const u8) void {
        if (self.warning_len == self.warnings.len) return;
        const slot = &self.warnings[self.warning_len];
        slot.* = .{ .code = code, .note = note, .len = @intCast(@min(message.len, slot.text.len)) };
        @memcpy(slot.text[0..slot.len], message[0..slot.len]);
        self.warning_len += 1;
    }

    /// The same, once: an expression may be translated more than once.
    pub fn warnOnce(self: *Session, code: u16, message: []const u8) void {
        for (self.warnings[0..self.warning_len]) |*known| {
            if (known.code == code and std.mem.eql(u8, known.text[0..known.len], message[0..@min(message.len, known.text.len)])) return;
        }
        self.warn(code, false, message);
    }

    /// Keeps the statement's error for SHOW WARNINGS and SHOW ERRORS.
    pub fn failed(self: *Session, code: u16, message: []const u8) void {
        if (self.warning_len == self.warnings.len) self.warning_len -= 1;
        self.warn(code, false, message);
        self.warnings[self.warning_len - 1].failure = true;
    }
};

pub const Variable = struct {
    name: []const u8,
    value: []const u8,
    kind: enum { integer, text, boolean } = .text,
    /// SET may change it for the session (it is then read back).
    settable: bool = true,
};

/// The system variables drivers, ORMs and dump tools read or set. A value
/// here is what this server does; the ones with their own meaning
/// (autocommit, sql_mode, ...) are answered from the session.
pub const variables = [_]Variable{
    .{ .name = "auto_increment_increment", .value = "1", .kind = .integer },
    .{ .name = "auto_increment_offset", .value = "1", .kind = .integer },
    .{ .name = "autocommit", .value = "1", .kind = .boolean },
    .{ .name = "block_encryption_mode", .value = "aes-128-ecb" },
    .{ .name = "character_set_client", .value = "utf8mb4" },
    .{ .name = "character_set_connection", .value = "utf8mb4" },
    .{ .name = "character_set_database", .value = "utf8mb4" },
    .{ .name = "character_set_filesystem", .value = "binary" },
    .{ .name = "character_set_results", .value = "utf8mb4" },
    .{ .name = "character_set_server", .value = "utf8mb4" },
    .{ .name = "character_set_system", .value = "utf8mb3", .settable = false },
    .{ .name = "collation_connection", .value = "utf8mb4_0900_ai_ci" },
    .{ .name = "collation_database", .value = "utf8mb4_0900_ai_ci" },
    .{ .name = "collation_server", .value = "utf8mb4_0900_ai_ci" },
    .{ .name = "default_storage_engine", .value = "InnoDB" },
    .{ .name = "default_tmp_storage_engine", .value = "InnoDB" },
    .{ .name = "div_precision_increment", .value = "4", .kind = .integer, .settable = false },
    .{ .name = "event_scheduler", .value = "OFF", .settable = false },
    .{ .name = "explicit_defaults_for_timestamp", .value = "1", .kind = .boolean },
    .{ .name = "foreign_key_checks", .value = "1", .kind = .boolean },
    .{ .name = "group_concat_max_len", .value = "1024", .kind = .integer },
    .{ .name = "have_ssl", .value = "YES", .settable = false },
    .{ .name = "hostname", .value = "ramsql", .settable = false },
    .{ .name = "init_connect", .value = "", .settable = false },
    .{ .name = "innodb_lock_wait_timeout", .value = "50", .kind = .integer },
    .{ .name = "innodb_version", .value = "8.4.0", .settable = false },
    .{ .name = "interactive_timeout", .value = "28800", .kind = .integer },
    .{ .name = "license", .value = "RamSQL Source-Available License", .settable = false },
    .{ .name = "lock_wait_timeout", .value = "31536000", .kind = .integer },
    .{ .name = "lower_case_file_system", .value = "OFF", .settable = false },
    .{ .name = "lower_case_table_names", .value = "0", .kind = .integer, .settable = false },
    .{ .name = "max_allowed_packet", .value = "65532", .kind = .integer },
    .{ .name = "max_connections", .value = "100", .kind = .integer, .settable = false },
    .{ .name = "max_execution_time", .value = "0", .kind = .integer },
    .{ .name = "net_buffer_length", .value = "16384", .kind = .integer },
    .{ .name = "net_read_timeout", .value = "30", .kind = .integer },
    .{ .name = "net_write_timeout", .value = "60", .kind = .integer },
    .{ .name = "performance_schema", .value = "0", .kind = .boolean, .settable = false },
    .{ .name = "port", .value = "3306", .kind = .integer, .settable = false },
    .{ .name = "protocol_version", .value = "10", .kind = .integer, .settable = false },
    .{ .name = "read_only", .value = "0", .kind = .boolean, .settable = false },
    .{ .name = "sql_auto_is_null", .value = "0", .kind = .boolean },
    .{ .name = "sql_big_selects", .value = "1", .kind = .boolean },
    .{ .name = "sql_log_bin", .value = "1", .kind = .boolean },
    .{ .name = "sql_mode", .value = "" },
    .{ .name = "sql_notes", .value = "1", .kind = .boolean },
    .{ .name = "sql_quote_show_create", .value = "1", .kind = .boolean },
    .{ .name = "sql_safe_updates", .value = "0", .kind = .boolean },
    .{ .name = "sql_select_limit", .value = "18446744073709551615", .kind = .integer },
    .{ .name = "sql_warnings", .value = "0", .kind = .boolean },
    .{ .name = "system_time_zone", .value = "UTC", .settable = false },
    .{ .name = "time_zone", .value = "SYSTEM" },
    .{ .name = "transaction_isolation", .value = "REPEATABLE-READ" },
    .{ .name = "transaction_read_only", .value = "0", .kind = .boolean },
    .{ .name = "tx_isolation", .value = "REPEATABLE-READ" },
    .{ .name = "tx_read_only", .value = "0", .kind = .boolean },
    .{ .name = "unique_checks", .value = "1", .kind = .boolean },
    .{ .name = "version", .value = version, .settable = false },
    .{ .name = "version_comment", .value = "RamSQL", .settable = false },
    .{ .name = "version_compile_machine", .value = @tagName(@import("builtin").cpu.arch), .settable = false },
    .{ .name = "version_compile_os", .value = @tagName(@import("builtin").os.tag), .settable = false },
    .{ .name = "wait_timeout", .value = "28800", .kind = .integer },
};

/// The version the wire handshake (src/db/mysql.sig) announces.
pub const version = "8.4.0-RAMSQL";

pub fn variableIndex(name: []const u8) ?u16 {
    for (&variables, 0..) |*variable, index| if (std.ascii.eqlIgnoreCase(variable.name, name)) return @intCast(index);
    return null;
}
