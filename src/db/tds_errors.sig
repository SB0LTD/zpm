//! The one table from RAMSQL's errors to SQL Server's: number, severity
//! class, state and message form. Numbers without an entry are 50000 (the
//! number SQL Server gives a message that has none of its own) with the
//! engine's own words, never an invented SQL Server number.
//! Source: Microsoft's published "Database Engine events and errors" list
//! (sys.messages numbers, severities and texts).
const wire = @import("tds_wire.sig");

pub const Entry = struct {
    number: u32,
    class: u8 = 16,
    state: u8 = 1,
    /// SQL Server's text; `%1` is the object the engine named and `%2` the
    /// second one. Empty: the engine's message as it is.
    text: []const u8 = "",
};

pub fn lookup(err: anyerror) Entry {
    return switch (err) {
        // Names.
        error.TableNotFound => .{ .number = 208, .text = "Invalid object name '%1'." },
        error.ColumnNotFound => .{ .number = 207, .text = "Invalid column name '%1'." },
        error.AmbiguousColumn => .{ .number = 209, .text = "Ambiguous column name '%1'." },
        error.UndefinedFunction => .{ .number = 195, .class = 15, .state = 10 },
        error.UndefinedSchema => .{ .number = 2760, .text = "The specified schema name \"%1\" either does not exist or you do not have permission to use it." },
        error.UndefinedObject => .{ .number = 15151 },
        error.TableExists, error.DuplicateObject => .{ .number = 2714, .state = 6, .text = "There is already an object named '%1' in the database." },
        error.DuplicateColumn => .{ .number = 2705, .state = 3, .text = "Column names in each table must be unique. Column name '%1' is specified more than once." },
        error.DependentObjects => .{ .number = 3729 },
        error.DatabaseNotFound => .{ .number = 911, .text = "Database '%1' does not exist. Make sure that the name is entered correctly." },
        error.DuplicateDatabase => .{ .number = 1801, .state = 3, .text = "Database '%1' already exists. Choose a different database name." },
        // Constraints.
        error.PrimaryKeyViolation, error.UniqueViolation => .{ .number = 2627, .class = 14 },
        error.NotNullViolation => .{ .number = 515, .state = 2 },
        error.CheckViolation, error.ForeignKeyViolation => .{ .number = 547, .state = 0 },
        error.GeneratedAlways => .{ .number = 544 },
        // Values.
        error.IntegerOverflow, error.NumericValueOutOfRange => .{ .number = 8115, .state = 2 },
        error.DivisionByZero => .{ .number = 8134, .text = "Divide by zero error encountered." },
        error.InvalidTextRepresentation => .{ .number = 245 },
        error.InvalidDatetimeFormat => .{ .number = 241, .text = "Conversion failed when converting date and/or time from character string." },
        error.DatetimeFieldOverflow => .{ .number = 517 },
        error.TypeMismatch => .{ .number = 206, .state = 2 },
        error.CannotCoerce => .{ .number = 529, .state = 2 },
        error.StringDataRightTruncation => .{ .number = 2628 },
        error.CardinalityViolation => .{ .number = 512, .text = "Subquery returned more than 1 value. This is not permitted when the subquery follows =, !=, <, <= , >, >= or when the subquery is used as an expression." },
        error.GroupingError => .{ .number = 8120 },
        error.InvalidRowCountInLimit => .{ .number = 1014, .text = "A TOP or FETCH clause contains an invalid value." },
        // Transactions and locks.
        error.DeadlockDetected => .{ .number = 1205, .class = 13, .state = 51, .text = "Transaction was deadlocked on lock resources with another process and has been chosen as the deadlock victim. Rerun the transaction." },
        error.SerializationFailure => .{ .number = 3960, .state = 2, .text = "Snapshot isolation transaction aborted due to update conflict. Retry the transaction or change the isolation level for the update/delete statement." },
        error.LockNotAvailable, error.DatabaseBusy => .{ .number = 1222, .state = 51, .text = "Lock request time out period exceeded." },
        error.TransactionFailed => .{ .number = 3930, .text = "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction." },
        error.NoActiveTransaction => .{ .number = 3902, .text = "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION." },
        error.InvalidSavepoint, error.SavepointNotFound => .{ .number = 6401 },
        error.ReadOnlyTransaction => .{ .number = 3906 },
        // Permissions.
        error.InsufficientPrivilege => .{ .number = 229, .class = 14, .state = 5 },
        // Resources.
        error.StorageUnavailable => .{ .number = 9001, .class = 17, .state = 4 },
        error.WorkspaceCapacity, error.ResultCapacity, error.RowCapacity, error.TextCapacity, error.BufferTooSmall => .{ .number = 701, .class = 17, .state = 123 },
        error.ProgramLimitExceeded, error.StatementCapacity, error.RequestTooLarge => .{ .number = 8623, .state = 1 },
        // Text.
        error.Syntax => .{ .number = 102, .class = 15 },
        error.UnsupportedStatement, error.FeatureNotSupported => .{ .number = 40510, .class = 15 },
        // The codec's own refusals.
        error.UnsupportedRpc => .{ .number = 2812, .state = 62 },
        error.UnsupportedValue => .{ .number = 8114, .state = 5 },
        error.InvalidUnicode, error.MalformedPacket => .{ .number = 8009, .state = 4 },
        else => .{ .number = 50000 },
    };
}

/// The `index`th "quoted" name of an engine message.
fn quotedName(message: []const u8, index: usize) []const u8 {
    var position: usize = 0;
    var found: usize = 0;
    while (position < message.len) {
        if (message[position] != '"') {
            position += 1;
            continue;
        }
        const start = position + 1;
        var end = start;
        while (end < message.len and message[end] != '"') end += 1;
        if (end == message.len) return "";
        if (found == index) return message[start..end];
        found += 1;
        position = end + 1;
    }
    return "";
}

/// The message `entry` sends for an error the engine worded as `message`
/// (empty: its name). A form whose name the engine did not give falls back
/// to the engine's words.
pub fn describe(entry: Entry, err: anyerror, message: []const u8, detail: []const u8, out: []u8) []const u8 {
    const fallback = if (message.len != 0) message else @errorName(err);
    var used: usize = 0;
    if (entry.text.len != 0) {
        var position: usize = 0;
        while (position < entry.text.len) {
            const byte = entry.text[position];
            if (byte == '%' and position + 1 < entry.text.len and (entry.text[position + 1] == '1' or entry.text[position + 1] == '2')) {
                const name = quotedName(message, entry.text[position + 1] - '1');
                if (name.len == 0) return clip(fallback, out);
                wire.append(out, &used, name) catch return clip(fallback, out);
                position += 2;
                continue;
            }
            wire.append(out, &used, entry.text[position..][0..1]) catch return clip(fallback, out);
            position += 1;
        }
        return out[0..used];
    }
    const main = clip(fallback, out);
    if (detail.len == 0 or main.len + 1 + detail.len > out.len) return main;
    used = main.len;
    out[used] = ' ';
    used += 1;
    @memcpy(out[used..][0..detail.len], detail);
    return out[0 .. used + detail.len];
}

fn clip(message: []const u8, out: []u8) []const u8 {
    var length = @min(message.len, out.len);
    while (length != 0 and length < message.len and message[length] & 0xc0 == 0x80) length -= 1;
    @memcpy(out[0..length], message[0..length]);
    return out[0..length];
}

/// The line of the byte position (1-based; 0: unknown) in a batch.
pub fn lineOf(source: []const u8, position: usize) u32 {
    if (position == 0) return 1;
    var line: u32 = 1;
    for (source[0..@min(position - 1, source.len)]) |byte| {
        if (byte == '\n') line += 1;
    }
    return line;
}
