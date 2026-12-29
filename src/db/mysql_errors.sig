//! MySQL error numbers and SQLSTATEs of engine and protocol errors.
//!
//! One table: every engine error a statement can end with has the number,
//! SQLSTATE and wording MySQL 8 gives the same failure. Failures MySQL has
//! no number for keep the general ones (1105 HY000, 1235 42000 for what is
//! not supported), so a client never sees an invented code. The engine's own
//! report, when it describes the error, supplies the object names.
//!
//! Numbers and states: dev.mysql.com/doc/mysql-errors/8.0/en/server-error-reference.html.
const std = @import("std");

pub const Entry = struct {
    code: u16,
    state: *const [5]u8,
    /// The message when the engine's report has none.
    text: []const u8,
};

fn e(code: u16, state: *const [5]u8, text: []const u8) Entry {
    return .{ .code = code, .state = state, .text = text };
}

// Errors the protocol layer raises itself.
pub const unknown_command = e(1047, "08S01", "Unknown command");
pub const unknown_database = e(1049, "42000", "Unknown database");
pub const packet_too_large = e(1153, "08S01", "Got a packet bigger than 'max_allowed_packet' bytes");
pub const wrong_arguments = e(1210, "HY000", "Incorrect arguments to mysqld_stmt_execute");
pub const unknown_statement = e(1243, "HY000", "Unknown prepared statement handler given to mysqld_stmt_execute");
pub const too_many_parameters = e(1390, "HY000", "Prepared statement contains too many placeholders");
pub const no_open_cursor = e(1421, "HY000", "The statement has no open cursor");
pub const too_many_statements = e(1461, "42000", "Can't create more prepared statements on this connection");
pub const empty_query = e(1065, "42000", "Query was empty");
pub const local_infile_disabled = e(3948, "42000", "Loading local data is disabled; this must be enabled on both the client and server sides");
pub const unknown_character_set = e(1115, "42000", "Unknown character set");
pub const collation_mismatch = e(1253, "42000", "COLLATION is not valid for CHARACTER SET");
pub const unknown_collation = e(1273, "HY000", "Unknown collation");
pub const no_such_thread = e(1094, "HY000", "Unknown thread id");
pub const kill_denied = e(1095, "HY000", "You are not owner of this thread");
pub const interrupted = e(1317, "70100", "Query execution was interrupted");
pub const long_data_too_long = e(1105, "HY000", "Parameter of prepared statement which is set through mysql_send_long_data() is longer than the server's long data buffer");
pub const response_too_large = e(1105, "HY000", "A result row does not fit the connection's response buffer");
pub const wrong_variable_type = e(1232, "42000", "Incorrect argument type to variable");

/// The number, SQLSTATE and fallback wording of `err`.
pub fn entry(err: anyerror) Entry {
    return switch (err) {
        // Syntax and statement shape.
        error.Syntax => e(1064, "42000", "You have an error in your SQL syntax"),
        error.UnsupportedStatement => e(1235, "42000", "This version of RamSQL doesn't yet support this statement"),
        error.StatementTooComplex, error.StackDepthExceeded => e(1436, "HY000", "Thread stack overrun: the statement is nested too deeply"),
        error.UndefinedParameter => e(1210, "HY000", "Incorrect arguments to EXECUTE"),
        error.InvalidRowCountInLimit, error.InvalidRowCountInResultOffset => e(1064, "42000", "LIMIT and OFFSET must not be negative"),
        error.InvalidName, error.ReservedName => e(1102, "42000", "Incorrect name"),
        error.NameCapacity => e(1059, "42000", "Identifier name is too long"),

        // Names.
        error.TableNotFound => e(1146, "42S02", "Table doesn't exist"),
        error.TableExists => e(1050, "42S01", "Table already exists"),
        error.ColumnNotFound => e(1054, "42S22", "Unknown column"),
        error.DuplicateColumn => e(1060, "42S21", "Duplicate column name"),
        error.AmbiguousColumn => e(1052, "23000", "Column is ambiguous"),
        error.AmbiguousAlias, error.DuplicateAlias => e(1066, "42000", "Not unique table/alias"),
        error.UndefinedFunction => e(1305, "42000", "FUNCTION does not exist for these argument types"),
        error.AmbiguousFunction => e(1064, "42000", "The function call is ambiguous for these argument types"),
        error.UndefinedObject => e(1091, "42000", "The named object doesn't exist"),
        error.DuplicateObject => e(1061, "42000", "Duplicate key name"),
        error.DuplicateFunction => e(1304, "42000", "The routine already exists"),
        error.DatabaseNotFound => e(1049, "42000", "Unknown database"),
        error.UndefinedSchema => e(1049, "42000", "Unknown database"),
        error.DuplicateDatabase, error.DuplicateSchema => e(1007, "HY000", "Can't create database; database exists"),
        error.WrongObjectType => e(1347, "HY000", "The object is not of the expected kind"),
        error.UndefinedSetting => e(1193, "HY000", "Unknown system variable"),
        error.InvalidSettingValue => e(1231, "42000", "Variable can't be set to this value"),
        error.StatementNotFound => e(1243, "HY000", "Unknown prepared statement handler given to EXECUTE"),
        error.PortalNotFound, error.InvalidCursorState => e(1324, "42000", "Undefined CURSOR"),
        error.SavepointNotFound => e(1305, "42000", "SAVEPOINT does not exist"),

        // Constraints.
        error.PrimaryKeyViolation => e(1062, "23000", "Duplicate entry for a unique key"),
        error.NotNullViolation => e(1048, "23000", "Column cannot be null"),
        error.ForeignKeyViolation => e(1452, "23000", "Cannot add or update a child row: a foreign key constraint fails"),
        error.RestrictViolation => e(1451, "23000", "Cannot delete or update a parent row: a foreign key constraint fails"),
        error.CheckViolation, error.WithCheckOptionViolation => e(3819, "HY000", "Check constraint is violated"),
        error.ExclusionViolation => e(1062, "23000", "The row conflicts with an exclusion constraint"),
        error.InvalidForeignKey => e(1822, "HY000", "Failed to add the foreign key constraint. Missing index for the constraint in the referenced table"),
        error.DependentObjects => e(3730, "HY000", "Cannot drop the object: other objects depend on it"),
        error.GeneratedAlways => e(3105, "HY000", "The value specified for generated column is not allowed"),
        error.InvalidTableDefinition => e(1068, "42000", "Multiple primary key defined"),
        error.InvalidObjectDefinition, error.InvalidColumnDefinition => e(1063, "42000", "Incorrect column specifier"),

        // Values.
        error.TypeMismatch, error.IntegerOverflow, error.NumericValueOutOfRange => e(1264, "22003", "Out of range value for column"),
        error.NumericCapacity => e(1690, "22003", "The numeric value is out of range"),
        error.StringDataRightTruncation, error.StringDataLengthMismatch => e(1406, "22001", "Data too long for column"),
        error.TextCapacity => e(1301, "HY000", "The value is larger than the largest value this server holds"),
        error.InvalidTextRepresentation => e(1366, "HY000", "Incorrect value for column"),
        error.InvalidDatetimeFormat => e(1292, "22007", "Incorrect datetime value"),
        error.DatetimeFieldOverflow, error.IntervalFieldOverflow => e(1441, "22008", "Datetime function: datetime field overflow"),
        error.InvalidTimeZoneDisplacement => e(1298, "HY000", "Unknown or incorrect time zone"),
        error.DivisionByZero => e(1365, "22012", "Division by 0"),
        error.InvalidArgumentForPowerFunction, error.InvalidArgumentForLogarithm => e(3020, "2201E", "Invalid argument for logarithm or power"),
        error.CannotCoerce => e(1064, "42000", "The value cannot be converted to the requested type"),
        error.CharacterNotInRepertoire, error.UntranslatableCharacter => e(1300, "HY000", "Invalid utf8mb4 character string"),
        error.InvalidRegularExpression => e(3692, "HY000", "The regular expression is invalid"),
        error.InvalidParameterValue => e(1210, "HY000", "Incorrect arguments"),
        error.CollationMismatch, error.IndeterminateCollation => e(1267, "HY000", "Illegal mix of collations"),
        error.CardinalityViolation => e(1242, "21000", "Subquery returns more than 1 row"),
        error.GroupingError => e(1055, "42000", "Expression is not in GROUP BY clause and contains a nonaggregated column"),
        error.WindowingError => e(3593, "HY000", "You cannot use the window function in this context"),
        error.InvalidRecursion => e(3577, "HY000", "The recursive common table expression is not well formed"),
        error.SqlJsonArrayNotFound, error.SqlJsonMemberNotFound, error.SqlJsonObjectNotFound, error.InvalidSqlJsonSubscript => e(3143, "42000", "Invalid JSON path expression"),
        error.SequenceLimit => e(1467, "HY000", "Failed to read auto-increment value from storage engine"),

        // Transactions, locks and interruption.
        error.DatabaseBusy, error.LockNotAvailable => e(1205, "HY000", "Lock wait timeout exceeded; try restarting transaction"),
        error.DeadlockDetected, error.SerializationFailure => e(1213, "40001", "Deadlock found when trying to get lock; try restarting transaction"),
        error.QueryCanceled => interrupted,
        error.TransactionTimeout => e(1317, "70100", "The transaction was ended by its timeout"),
        error.QueryWorkLimit => e(3024, "HY000", "Query execution was interrupted, maximum statement execution time exceeded"),
        error.ReadOnlyTransaction => e(1792, "25006", "Cannot execute statement in a READ ONLY transaction."),
        error.ActiveSqlTransaction => e(1568, "25001", "Transaction characteristics can't be changed while a transaction is in progress"),
        error.NoActiveTransaction, error.InvalidTransactionTermination => e(1305, "42000", "There is no active transaction"),
        // The block failed and only ROLLBACK is accepted.
        error.TransactionFailed => e(1180, "HY000", "The transaction failed earlier; send ROLLBACK"),
        error.StorageUnavailable => e(1290, "HY000", "The server's storage is unavailable, so it cannot execute this statement"),

        // Privileges and sessions.
        error.InsufficientPrivilege => e(1142, "42000", "The command was denied to this user"),
        error.TooManyConnectionsForRole => e(1203, "42000", "The user already has more than 'max_user_connections' active connections"),

        // Conditions raised by routines.
        error.RaiseException, error.RaisedCondition, error.AssertFailure => e(1644, "45000", "Unhandled user-defined exception condition"),
        error.NoDataFound => e(1329, "02000", "No data - zero rows fetched, selected, or processed"),
        error.TooManyRows => e(1172, "42000", "Result consisted of more than one row"),
        error.CaseNotFound => e(1339, "20000", "Case not found for CASE statement"),
        error.FunctionExecutedNoReturn => e(1321, "2F005", "FUNCTION ended without RETURN"),
        error.TriggeredDataChangeViolation => e(1442, "HY000", "Can't update the table in a trigger because it is already used by the statement which invoked it"),

        // Fixed capacities (no heap: a full region refuses the statement).
        error.TableCapacity, error.ColumnCapacity => e(1117, "HY000", "Too many columns or tables"),
        error.IndexCapacity => e(1069, "42000", "Too many keys or index entries"),
        error.RowCapacity => e(1114, "HY000", "The table or result is full"),
        error.VersionCapacity, error.ValueHeapCapacity, error.CatalogCapacity => e(1114, "HY000", "The table is full"),
        error.LockCapacity => e(1206, "HY000", "The total number of locks exceeds the lock table size"),
        error.WorkspaceCapacity => e(1041, "HY000", "Out of memory: the statement needs more working memory than the server has (--work-rows, --result-rows)"),
        error.PredicateCapacity => e(1041, "HY000", "Out of memory: the statement has more conditions than the server holds"),
        error.WriteSetCapacity => e(1041, "HY000", "Out of memory: the transaction changes more rows than the server holds (--tx-writes)"),
        error.TransactionLogCapacity => e(1041, "HY000", "Out of memory: the transaction's changes are larger than the server holds (--transaction-bytes)"),
        error.TransactionCapacity => e(1041, "HY000", "Out of memory: every transaction slot of the server is in use"),
        error.SavepointCapacity => e(1041, "HY000", "Out of memory: the transaction has more savepoints than the server holds"),
        error.SessionCapacity => e(1041, "HY000", "Out of memory: the session memory of the server is full"),
        error.ProgramLimitExceeded => e(1153, "08S01", "The statement is larger than the server accepts"),
        else => e(1105, "HY000", "Unknown error"),
    };
}

/// `entry` with what only the report tells: a foreign key fails for the
/// referencing row (1452) or for the referenced one (1451), and a routine's
/// condition carries its own SQLSTATE.
pub fn resolve(err: anyerror, report: anytype) Entry {
    var out = entry(err);
    const record = report orelse return out;
    if (err == error.ForeignKeyViolation and std.mem.startsWith(u8, record.text(.message), "update or delete")) out = entry(error.RestrictViolation);
    if (err == error.RaiseException or err == error.RaisedCondition) if (record.sqlstate()) |state| if (state.len == 5) {
        out.state = state[0..5];
    };
    return out;
}

/// A bounded message: text that does not fit is cut, never an error.
pub const Message = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Message) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn add(self: *Message, value: []const u8) void {
        var length = @min(value.len, self.buffer.len - self.len);
        // Cut between characters: a continuation byte goes with its lead.
        if (length < value.len) while (length != 0 and (value[length] & 0xc0) == 0x80) : (length -= 1) {};
        @memcpy(self.buffer[self.len..][0..length], value[0..length]);
        self.len += length;
    }

    pub fn number(self: *Message, value: u64) void {
        var digits: [20]u8 = undefined;
        self.add(std.fmt.bufPrint(&digits, "{d}", .{value}) catch return);
    }
};

/// The first `"quoted"` name of an engine message.
fn quotedName(text: []const u8) ?[]const u8 {
    const open = std.mem.indexOfScalar(u8, text, '"') orelse return null;
    const rest = text[open + 1 ..];
    const close = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
    return if (close == 0) null else rest[0..close];
}

/// The values of a unique violation's DETAIL, `Key (a, b)=(1, x) already exists.`
fn keyValues(detail: []const u8) ?[]const u8 {
    const open = std.mem.indexOf(u8, detail, ")=(") orelse return null;
    const rest = detail[open + 3 ..];
    const close = std.mem.lastIndexOfScalar(u8, rest, ')') orelse return null;
    return rest[0..close];
}

/// MySQL's wording of `err`, with the names of the engine's `report` (null,
/// or a pointer to a record with text(field)) when it describes the error.
pub fn describe(out: *Message, err: anyerror, database: []const u8, report: anytype) void {
    const fixed = entry(err);
    const record = report orelse return out.add(fixed.text);
    const message = record.text(.message);
    switch (err) {
        error.PrimaryKeyViolation => {
            const values = keyValues(record.text(.detail)) orelse return out.add(if (message.len != 0) message else fixed.text);
            out.add("Duplicate entry '");
            // MySQL joins the key's values with '-'.
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, values, at, ", ")) |comma| {
                out.add(values[at..comma]);
                out.add("-");
                at = comma + 2;
            }
            out.add(values[at..]);
            out.add("' for key '");
            const table = record.text(.table);
            const constraint = record.text(.constraint);
            // The MySQL layer's keys carry their table's name already.
            const named = constraint.len > table.len and constraint[table.len] == '.' and std.mem.startsWith(u8, constraint, table);
            if (table.len != 0 and !named) {
                out.add(table);
                out.add(".");
            }
            out.add(if (std.mem.endsWith(u8, constraint, "_pkey")) "PRIMARY" else constraint);
            out.add("'");
        },
        error.TableNotFound => if (quotedName(message)) |name| {
            out.add("Table '");
            if (std.mem.indexOfScalar(u8, name, '.') == null) {
                out.add(database);
                out.add(".");
            }
            out.add(name);
            out.add("' doesn't exist");
        } else out.add(if (message.len != 0) message else fixed.text),
        error.TableExists => if (quotedName(message)) |name| {
            out.add("Table '");
            out.add(name);
            out.add("' already exists");
        } else out.add(if (message.len != 0) message else fixed.text),
        error.ColumnNotFound => if (quotedName(message)) |name| {
            out.add("Unknown column '");
            out.add(name);
            out.add("'");
        } else out.add(if (message.len != 0) message else fixed.text),
        error.NotNullViolation => {
            const column = record.text(.column);
            if (column.len == 0) return out.add(if (message.len != 0) message else fixed.text);
            out.add("Column '");
            out.add(column);
            out.add("' cannot be null");
        },
        error.Syntax => {
            out.add(fixed.text);
            if (message.len == 0) return;
            out.add(": ");
            out.add(message);
        },
        error.QueryCanceled => out.add(fixed.text),
        else => out.add(if (message.len != 0) message else fixed.text),
    }
}
