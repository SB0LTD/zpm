//! The engine's errors as SQL Server's: number, severity, state and words
//! (Layer 0, tsql lane). Numbers and texts are those Microsoft documents for
//! sys.messages. An error without one is 50000 with the engine's own
//! words, never a number that means something else.
const std = @import("std");

pub const message_bytes = 1024;
pub const name_bytes = 128;

pub fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// As much of `value` as fits, whole characters only.
        pub fn set(self: *Self, value: []const u8) void {
            var length = @min(value.len, capacity);
            while (length != 0 and length < value.len and (value[length] & 0xc0) == 0x80) length -= 1;
            @memcpy(self.bytes[0..length], value[0..length]);
            self.len = length;
        }

        pub fn print(self: *Self, comptime format: []const u8, args: anytype) void {
            var writer: std.Io.Writer = .fixed(&self.bytes);
            // What does not fit is cut.
            writer.print(format, args) catch {};
            self.len = writer.end;
        }
    };
}

/// One error or message as the wire layer sends it (TDS ERROR / INFO) and
/// ERROR_NUMBER() and its kin answer.
pub const Failure = struct {
    number: i32 = 50000,
    severity: u8 = 16,
    state: u8 = 1,
    line: u32 = 1,
    message: Text(message_bytes) = .{},
    procedure: Text(name_bytes) = .{},

    /// The statement failed and its batch goes on (XACT_ABORT OFF).
    pub fn statementOnly(self: *const Failure) bool {
        return switch (self.number) {
            515, 547, 2601, 2627, 8134, 8115, 8152, 2628, 512, 544, 229, 1222, 220, 517, 535, 3728, 3701, 15151 => true,
            else => false,
        };
    }

    /// SQL Server undoes the whole transaction with these.
    pub fn endsTransaction(self: *const Failure) bool {
        return switch (self.number) {
            1205, 3960, 3961, 245, 241, 242, 8114 => true,
            else => false,
        };
    }
};

/// What the engine said, copied: asking anything more overwrites it.
pub const Details = struct {
    message: Text(message_bytes) = .{},
    detail: Text(512) = .{},
    table: Text(name_bytes) = .{},
    schema: Text(name_bytes) = .{},
    column: Text(name_bytes) = .{},
    constraint: Text(name_bytes) = .{},
    /// The violated unique name is a constraint's, not only an index's.
    is_constraint: bool = false,
    is_primary: bool = false,
    /// The state a RAISE of a DO block gave.
    state: [5]u8 = @splat(0),
    /// INSERT, UPDATE, DELETE or MERGE.
    verb: []const u8 = "INSERT",
    database: []const u8 = "",

    pub fn take(self: *Details, report: anytype) void {
        self.message.set(report.text(.message));
        self.detail.set(report.text(.detail));
        self.table.set(report.text(.table));
        self.schema.set(report.text(.schema));
        self.column.set(report.text(.column));
        self.constraint.set(report.text(.constraint));
        if (report.sqlstate()) |code| {
            if (code.len == self.state.len) @memcpy(&self.state, code);
        }
    }

    fn schemaName(self: *const Details) []const u8 {
        const name = self.schema.slice();
        return if (name.len == 0 or std.mem.eql(u8, name, "public")) "dbo" else name;
    }

    /// The first quoted name of the message, without schema public.
    fn quoted(self: *const Details) []const u8 {
        const text = self.message.slice();
        const start = (std.mem.indexOfScalar(u8, text, '"') orelse return "") + 1;
        const end = std.mem.indexOfScalarPos(u8, text, start, '"') orelse return "";
        const name = text[start..end];
        return if (std.mem.startsWith(u8, name, "public.")) name[7..] else name;
    }

    /// `Key (a, b)=(1, x) already exists.`: `1, x`.
    fn keyValue(self: *const Details) []const u8 {
        const text = self.detail.slice();
        const start = (std.mem.indexOf(u8, text, ")=(") orelse return "") + 3;
        const end = std.mem.lastIndexOfScalar(u8, text, ')') orelse return "";
        return if (end > start) text[start..end] else "";
    }
};

pub fn describe(err: anyerror, details: *const Details, out: *Failure) void {
    const said = details.message.slice();
    const table = details.table.slice();
    const schema = details.schemaName();
    out.severity = 16;
    out.state = 1;
    switch (err) {
        error.TableNotFound => named(out, 208, "Invalid object name '{s}'.", details.quoted(), said),
        error.ColumnNotFound => named(out, 207, "Invalid column name '{s}'.", lastPart(details.quoted()), said),
        error.AmbiguousColumn => named(out, 209, "Ambiguous column name '{s}'.", lastPart(details.quoted()), said),
        error.UndefinedFunction => {
            const name = functionName(said);
            named(out, 195, "'{s}' is not a recognized built-in function name.", name, said);
            out.severity = 15;
            out.state = 10;
        },
        error.UndefinedSchema => named(out, 2760, "The specified schema name \"{s}\" either does not exist or you do not have permission to use it.", details.quoted(), said),
        error.TableExists, error.DuplicateObject => {
            named(out, 2714, "There is already an object named '{s}' in the database.", details.quoted(), said);
            out.state = 6;
        },
        error.DuplicateColumn => named(out, 2705, "Column names in each table must be unique. Column name '{s}' is specified more than once.", details.quoted(), said),
        error.UndefinedObject => plain(out, 3701, said),
        // The translator's own RAISE (tsql_ddl.sig, dropModule).
        error.RaisedCondition => plain(out, if (std.mem.eql(u8, &details.state, "42704")) 3701 else 50000, said),
        error.DependentObjects => plain(out, 3729, said),
        error.PrimaryKeyViolation => {
            var name = details.constraint.slice();
            if (std.mem.endsWith(u8, name, "$ci")) name = name[0 .. name.len - 3];
            const value = details.keyValue();
            out.severity = 14;
            if (details.is_constraint) {
                out.number = 2627;
                out.message.print("Violation of {s} constraint '{s}'. Cannot insert duplicate key in object '{s}.{s}'.", .{ if (details.is_primary) "PRIMARY KEY" else "UNIQUE KEY", name, schema, table });
            } else {
                out.number = 2601;
                out.message.print("Cannot insert duplicate key row in object '{s}.{s}' with unique index '{s}'.", .{ schema, table, name });
            }
            if (value.len != 0) append(&out.message, " The duplicate key value is ({s}).", .{value});
        },
        error.NotNullViolation => {
            out.number = 515;
            out.state = 2;
            out.message.print("Cannot insert the value NULL into column '{s}', table '{s}.{s}.{s}'; column does not allow nulls. {s} fails.", .{ details.column.slice(), details.database, schema, table, details.verb });
        },
        error.ForeignKeyViolation => {
            out.number = 547;
            out.state = 0;
            // The engine words a parent row still referenced so.
            const parent = std.mem.indexOf(u8, details.detail.slice(), "is still referenced") != null;
            out.message.print("The {s} statement conflicted with the {s} constraint \"{s}\". The conflict occurred in database \"{s}\", table \"{s}.{s}\".", .{ details.verb, if (parent) "REFERENCE" else "FOREIGN KEY", details.constraint.slice(), details.database, schema, table });
        },
        error.CheckViolation => if (table.len == 0) {
            // A value outside a type's range (tinyint).
            out.number = 220;
            out.state = 2;
            out.message.print("Arithmetic overflow error for data type {s}, or the value is too long for it.", .{details.quoted()});
        } else {
            out.number = 547;
            out.state = 0;
            out.message.print("The {s} statement conflicted with the CHECK constraint \"{s}\". The conflict occurred in database \"{s}\", table \"{s}.{s}\".", .{ details.verb, details.constraint.slice(), details.database, schema, table });
        },
        error.GeneratedAlways => {
            out.number = 544;
            if (std.mem.startsWith(u8, said, "cannot insert")) out.message.print("Cannot insert explicit value for identity column in table '{s}' when IDENTITY_INSERT is set to OFF.", .{table}) else {
                out.number = 8102;
                out.message.print("Cannot update identity column '{s}'.", .{details.quoted()});
            }
        },
        error.DivisionByZero => fixed(out, 8134, "Divide by zero error encountered."),
        error.IntegerOverflow, error.NumericValueOutOfRange => {
            out.number = 8115;
            out.state = 2;
            out.message.print("Arithmetic overflow error converting expression to data type. {s}", .{said});
        },
        error.InvalidTextRepresentation => {
            const value = details.quoted();
            const kind = afterWord(said, "type ");
            out.number = 245;
            if (std.mem.eql(u8, kind, "uuid")) {
                out.number = 8169;
                out.severity = 16;
                out.state = 2;
                out.message.set("Conversion failed when converting from a character string to uniqueidentifier.");
            } else if (std.mem.eql(u8, kind, "numeric") or std.mem.startsWith(u8, kind, "double") or std.mem.eql(u8, kind, "real")) {
                out.number = 8114;
                out.state = 5;
                out.message.print("Error converting data type nvarchar to {s}.", .{if (std.mem.eql(u8, kind, "numeric")) "numeric" else if (std.mem.eql(u8, kind, "real")) "real" else "float"});
            } else if (kind.len != 0 and value.len != 0) {
                out.message.print("Conversion failed when converting the nvarchar value '{s}' to data type {s}.", .{ value, typeName(kind) });
            } else out.message.set(said);
        },
        error.InvalidDatetimeFormat => fixed(out, 241, "Conversion failed when converting date and/or time from character string."),
        // A text that is no date, or arithmetic that left the range.
        error.DatetimeFieldOverflow => if (details.quoted().len != 0) fixed(out, 241, "Conversion failed when converting date and/or time from character string.") else fixed(out, 517, "Adding a value to a date and/or time column caused an overflow."),
        error.TypeMismatch => {
            plain(out, 206, said);
            out.state = 2;
        },
        error.CannotCoerce => {
            plain(out, 529, said);
            out.state = 2;
        },
        error.StringDataRightTruncation => {
            out.number = 2628;
            out.message.print("String or binary data would be truncated. {s}", .{said});
        },
        error.CardinalityViolation => fixed(out, 512, "Subquery returned more than 1 value. This is not permitted when the subquery follows =, !=, <, <= , >, >= or when the subquery is used as an expression."),
        error.GroupingError => plain(out, 8120, said),
        error.DeadlockDetected => {
            fixed(out, 1205, "Transaction was deadlocked on lock resources with another process and has been chosen as the deadlock victim. Rerun the transaction.");
            out.severity = 13;
            out.state = 51;
        },
        error.SerializationFailure => {
            fixed(out, 3960, "Snapshot isolation transaction aborted due to update conflict. Retry the transaction or change the isolation level for the update/delete statement.");
            out.state = 2;
        },
        error.LockNotAvailable => {
            fixed(out, 1222, "Lock request time out period exceeded.");
            out.state = 51;
        },
        error.TransactionFailed => {
            fixed(out, 3930, "The current transaction cannot be committed and cannot support operations that write to the log file. Roll back the transaction.");
        },
        error.InvalidRowCountInLimit => fixed(out, 1014, "A TOP or FETCH clause contains an invalid value."),
        error.SavepointNotFound, error.InvalidSavepoint => fixed(out, 6401, "Cannot roll back. No transaction or savepoint of that name was found."),
        error.InsufficientPrivilege => {
            plain(out, 229, said);
            out.severity = 14;
            out.state = 5;
        },
        error.Syntax, error.SyntaxError => {
            if (said.len == 0) out.message.set("Incorrect syntax.") else out.message.set(said);
            out.number = 102;
            out.severity = 15;
        },
        error.UnsupportedType => {
            fixed(out, 2715, "Cannot find data type, or it is not supported.");
            out.state = 6;
        },
        error.InvalidPrecision => fixed(out, 1002, "Specified scale or precision is invalid."),
        error.InvalidLength => {
            fixed(out, 1001, "Length or precision specification is invalid.");
            out.severity = 15;
        },
        error.NameCapacity => {
            fixed(out, 103, "The identifier or constant is too long. The maximum length is 128.");
            out.severity = 15;
            out.state = 4;
        },
        error.StatementTooDeep => {
            fixed(out, 191, "Some part of your SQL statement is nested too deeply. Rewrite the query or break it up into smaller queries.");
            out.severity = 15;
        },
        error.OutputFull, error.TooManyItems, error.StatementCapacity, error.StatementTooComplex => {
            fixed(out, 8623, "The query processor ran out of internal resources and could not produce a query plan: the statement is larger than this server supports.");
        },
        error.UnsupportedStatement, error.FeatureNotSupported => {
            plain(out, 40510, said);
            out.severity = 15;
        },
        error.QueryCanceled => plain(out, 3617, said),
        error.WorkspaceCapacity, error.ResultCapacity, error.RowCapacity, error.TextCapacity => {
            out.number = 701;
            out.severity = 17;
            out.state = 123;
            out.message.print("There is insufficient system memory to run this query. {s}", .{said});
        },
        else => {
            out.number = 50000;
            out.message.set(said);
        },
    }
    if (out.message.len == 0) out.message.set(@errorName(err));
}

fn fixed(out: *Failure, number: i32, text: []const u8) void {
    out.number = number;
    out.message.set(text);
}

fn plain(out: *Failure, number: i32, said: []const u8) void {
    out.number = number;
    out.message.set(said);
}

/// `format` with the object's name, or the engine's words without one.
fn named(out: *Failure, number: i32, comptime format: []const u8, name: []const u8, said: []const u8) void {
    out.number = number;
    if (name.len == 0) out.message.set(said) else out.message.print(format, .{name});
}

fn append(text: *Text(message_bytes), comptime format: []const u8, args: anytype) void {
    var writer: std.Io.Writer = .fixed(text.bytes[text.len..]);
    writer.print(format, args) catch return;
    text.len += writer.end;
}

fn lastPart(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    return name[dot + 1 ..];
}

/// `function foo(integer) does not exist`: foo.
fn functionName(said: []const u8) []const u8 {
    const rest = afterWord(said, "function ");
    const end = std.mem.indexOfScalar(u8, rest, '(') orelse return "";
    return rest[0..end];
}

/// The text after `word` up to a ":", or empty.
fn afterWord(text: []const u8, comptime word: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, text, word) orelse return "") + word.len;
    const end = std.mem.indexOfScalarPos(u8, text, start, ':') orelse text.len;
    return text[start..end];
}

fn typeName(name: []const u8) []const u8 {
    const known = [_][2][]const u8{ .{ "integer", "int" }, .{ "boolean", "bit" }, .{ "smallint", "smallint" }, .{ "bigint", "bigint" } };
    for (known) |entry| if (std.mem.eql(u8, entry[0], name)) return entry[1];
    return name;
}
