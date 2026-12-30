//! MySQL's numbers for the failures the MySQL layer words itself.
//!
//! An engine error has one number (`code` in mysql_dialect.sig, the entries
//! of src/db/mysql_errors.sig). MySQL is finer: a missing table is 1146 in a
//! SELECT and 1051 in DROP TABLE. What tells them apart is the layer's own
//! message, so the wording and the number stand together here, and the
//! message goes to the client as it is.
//!
//! Numbers and states: dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html.
const std = @import("std");

pub const Number = struct { code: u16, state: *const [5]u8 };

const Entry = struct { err: anyerror, start: []const u8, end: []const u8 = "", code: u16, state: *const [5]u8 };

const entries = [_]Entry{
    .{ .err = error.Syntax, .start = "Column count doesn't match", .code = 1136, .state = "21S01" },
    .{ .err = error.Syntax, .start = "Every derived table", .code = 1248, .state = "42000" },
    .{ .err = error.Syntax, .start = "Incorrect usage of", .code = 1221, .state = "HY000" },
    .{ .err = error.Syntax, .start = "Query was empty", .code = 1065, .state = "42000" },
    .{ .err = error.TableNotFound, .start = "Unknown table '", .end = "in MULTI DELETE", .code = 1109, .state = "42S02" },
    .{ .err = error.TableNotFound, .start = "Unknown table '", .end = "in information_schema", .code = 1109, .state = "42S02" },
    .{ .err = error.TableNotFound, .start = "Unknown table '", .code = 1051, .state = "42S02" },
    .{ .err = error.TableNotFound, .start = "Failed to open the referenced table", .code = 1824, .state = "HY000" },
    .{ .err = error.ColumnNotFound, .start = "Column '", .end = "is ambiguous", .code = 1052, .state = "23000" },
    .{ .err = error.ColumnNotFound, .start = "Key column '", .code = 1072, .state = "42000" },
    .{ .err = error.ColumnNotFound, .start = "Can't DROP '", .code = 1091, .state = "42000" },
    .{ .err = error.DuplicateColumn, .start = "Column '", .end = "specified twice", .code = 1110, .state = "42000" },
    .{ .err = error.UndefinedObject, .start = "Unknown character set", .code = 1115, .state = "42000" },
    .{ .err = error.UndefinedObject, .start = "Unknown collation", .code = 1273, .state = "HY000" },
    .{ .err = error.UndefinedObject, .start = "Unknown storage engine", .code = 1286, .state = "42000" },
    .{ .err = error.UndefinedObject, .start = "Key '", .code = 1176, .state = "42000" },
    .{ .err = error.UndefinedSchema, .start = "Can't drop database", .code = 1008, .state = "HY000" },
    .{ .err = error.UndefinedFunction, .start = "Incorrect parameter count", .code = 1582, .state = "42000" },
    .{ .err = error.WrongObjectType, .start = "The target table", .code = 1288, .state = "HY000" },
    .{ .err = error.InvalidColumnReference, .start = "Expression of ORDER BY", .code = 3065, .state = "HY000" },
    .{ .err = error.InvalidColumnDefinition, .start = "Invalid default value", .code = 1067, .state = "42000" },
    .{ .err = error.InvalidColumnDefinition, .start = "Invalid ON UPDATE clause", .code = 1294, .state = "HY000" },
    .{ .err = error.InvalidObjectDefinition, .start = "BLOB/TEXT column", .code = 1170, .state = "42000" },
    .{ .err = error.InvalidParameterValue, .start = "Too-big precision", .code = 1426, .state = "42000" },
    .{ .err = error.InvalidParameterValue, .start = "Display width out of range", .code = 1439, .state = "42000" },
    .{ .err = error.InvalidParameterValue, .start = "Column length too big", .code = 1074, .state = "42000" },
    .{ .err = error.InvalidParameterValue, .start = "Unknown or incorrect time zone", .code = 1298, .state = "HY000" },
    .{ .err = error.InvalidSettingValue, .start = "Unknown or incorrect time zone", .code = 1298, .state = "HY000" },
    .{ .err = error.InvalidSettingValue, .start = "Incorrect argument type", .code = 1232, .state = "42000" },
    .{ .err = error.InvalidSettingValue, .start = "Variable '", .end = "is a read only variable", .code = 1238, .state = "HY000" },
    .{ .err = error.NotNullViolation, .start = "column \"", .end = "contains null values", .code = 1138, .state = "22004" },
    .{ .err = error.NotNullViolation, .start = "Field '", .code = 1364, .state = "HY000" },
    .{ .err = error.InvalidTextRepresentation, .start = "Data truncated", .code = 1265, .state = "01000" },
    .{ .err = error.InvalidTextRepresentation, .start = "Invalid JSON path", .code = 3143, .state = "42000" },
    // An expression's number, where a column's says "Out of range value for
    // column" (1264): the engine's own words.
    .{ .err = error.IntegerOverflow, .start = "bigint out of range", .code = 1690, .state = "22003" },
    .{ .err = error.IntegerOverflow, .start = "integer out of range", .code = 1690, .state = "22003" },
    .{ .err = error.IntegerOverflow, .start = "smallint out of range", .code = 1690, .state = "22003" },
    .{ .err = error.NumericValueOutOfRange, .start = "bigint out of range", .code = 1690, .state = "22003" },
    .{ .err = error.NumericValueOutOfRange, .start = "integer out of range", .code = 1690, .state = "22003" },
    .{ .err = error.NumericValueOutOfRange, .start = "smallint out of range", .code = 1690, .state = "22003" },
    .{ .err = error.NumericValueOutOfRange, .start = "value out of range", .code = 1690, .state = "22003" },
};

/// The number of `err` when `message` is one of these; null: the error's
/// general number is right.
pub fn number(err: anyerror, message: []const u8) ?Number {
    for (&entries) |*entry| {
        if (entry.err == err and std.mem.startsWith(u8, message, entry.start) and std.mem.endsWith(u8, message, entry.end)) return .{ .code = entry.code, .state = entry.state };
    }
    return null;
}
