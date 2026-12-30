//! Executable SQL contracts. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{
    .tables = 2,
    .columns = 4,
    .rows_per_table = 4,
    .name_bytes = 32,
    .text_bytes = 64,
    .predicates = 8,
});

var assertions: usize = 0;
var statements: usize = 0;
var cases: usize = 0;
var fuzz_inputs: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.SqlContractFailed;
}

fn same(actual: []const u8, expected: []const u8) !void {
    try check(std.mem.eql(u8, actual, expected));
}

fn execute(db: *DB, result: *DB.Result, source: []const u8) !void {
    try db.execute(source, result);
    statements += 1;
    // An autocommit statement publishes everything and holds nothing.
    try check(quiet(db));
}

/// A statement parsed before the writer section (Database.preparse, the
/// caller's pool) runs exactly as if parsed under it, once, and only for
/// the same text and options; refusals read the same.
fn preparsedStatements() !void {
    cases += 1;
    var db: DB = .{};
    var result: DB.Result = .{};
    var plain: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)");
    try execute(&db, &result, "INSERT INTO t VALUES (1, 10), (2, 20)");
    var pre: DB.Preparsed = .{};
    const update = "UPDATE t SET v = v + 5 WHERE id = 1";
    DB.preparse(&pre, update, db.parseOptions());
    try check(pre.ready);
    db.preparsed[0] = &pre;
    try execute(&db, &result, update);
    try check(result.affected_rows == 1);
    // Taken once: the binder wrote into its pool.
    try check(db.preparsed[0] == null and !pre.ready);
    try execute(&db, &result, "SELECT v FROM t WHERE id = 1");
    try check(result.row_count == 1 and result.row(0)[0].integer == 15);
    // Other text: parsed as usual, the preparsed statement left alone.
    DB.preparse(&pre, update, db.parseOptions());
    db.preparsed[1] = &pre;
    try execute(&db, &result, "UPDATE t SET v = v + 1 WHERE id = 2");
    try check(db.preparsed[1] == &pre and pre.ready);
    try execute(&db, &result, "SELECT v FROM t ORDER BY id");
    try check(result.row(0)[0].integer == 15 and result.row(1)[0].integer == 21);
    // Other options: not taken either.
    var options = db.parseOptions();
    options.literal_limit += 1;
    DB.preparse(&pre, update, options);
    db.preparsed = .{ &pre, null };
    try execute(&db, &result, update);
    try check(db.preparsed[0] == &pre and pre.ready);
    db.preparsed = .{ null, null };
    // A SELECT and its result, both ways.
    const query = "SELECT id, v * 2 AS doubled FROM t WHERE v > 0 ORDER BY id DESC";
    try execute(&db, &plain, query);
    DB.preparse(&pre, query, db.parseOptions());
    db.preparsed[0] = &pre;
    try execute(&db, &result, query);
    try check(db.preparsed[0] == null and equalResult(&plain, &result));
    // A refusal (more rows than the table holds) reads the same.
    const wide = "INSERT INTO t VALUES (3, 1), (4, 1), (5, 1)";
    var plain_error: u16 = 0;
    var plain_message: [256]u8 = undefined;
    var plain_len: usize = 0;
    db.execute(wide, &result) catch |err| {
        plain_error = @intFromError(err);
        if (db.errorReport(err)) |report| {
            plain_len = @min(report.text(.message).len, plain_message.len);
            @memcpy(plain_message[0..plain_len], report.text(.message)[0..plain_len]);
        }
    };
    DB.preparse(&pre, wide, db.parseOptions());
    db.preparsed[0] = &pre;
    var pre_error: u16 = 0;
    db.execute(wide, &result) catch |err| {
        pre_error = @intFromError(err);
        if (db.errorReport(err)) |report| try same(report.text(.message), plain_message[0..plain_len]);
    };
    try check(plain_error == @intFromError(error.RowCapacity) and plain_error == pre_error);
    try check(plain_len != 0);
    db.preparsed = .{ null, null };
    try check(quiet(&db));
}

fn equalResult(left: *const DB.Result, right: *const DB.Result) bool {
    if (left.column_count != right.column_count or left.row_count != right.row_count or
        left.affected_rows != right.affected_rows) return false;
    for (0..left.column_count) |column| {
        if (!std.mem.eql(u8, left.column_names[column].slice(), right.column_names[column].slice())) return false;
    }
    for (0..left.row_count) |row| {
        for (0..left.column_count) |column| {
            const a = left.row(row)[column];
            const b = right.row(row)[column];
            switch (a) {
                .null_value => switch (b) {
                    .null_value => {},
                    else => return false,
                },
                .integer => |value| switch (b) {
                    .integer => |other| {
                        if (value != other) return false;
                    },
                    else => return false,
                },
                .boolean => |value| switch (b) {
                    .boolean => |other| {
                        if (value != other) return false;
                    },
                    else => return false,
                },
                .text => |value| switch (b) {
                    .text => |other| {
                        if (!std.mem.eql(u8, value.slice(), other.slice())) return false;
                    },
                    else => return false,
                },
                // This contract's tables use INTEGER/BOOLEAN/TEXT only.
                else => return false,
            }
        }
    }
    return true;
}

fn rejects(db: *DB, result: *DB.Result, source: []const u8, expected: ?anyerror) !void {
    const before = result.*;
    if (db.execute(source, result)) |_| {
        return error.InvalidSqlAccepted;
    } else |err| {
        if (expected) |wanted| try check(err == wanted) else try check(true);
        try check(equalResult(&before, result));
        try check(quiet(db));
    }
}

/// No active transaction, held lock or uncommitted version remains.
fn quiet(db: *const DB) bool {
    const usage = db.usage();
    return usage.transactions == 0 and usage.row_locks == 0 and usage.table_locks == 0 and usage.pending_versions == 0;
}

fn isNull(cell: DB.Cell) bool {
    return switch (cell) {
        .null_value => true,
        else => false,
    };
}

fn crud() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT NOT NULL, active BOOLEAN, note TEXT)");
    try execute(&db, &result, "INSERT INTO people VALUES (3, 'Carol', false, NULL)");
    try check(result.affected_rows == 1);
    try execute(&db, &result, "INSERT INTO people (name, id, active) VALUES ('Alice', 1, TRUE)");
    try execute(&db, &result, "INSERT INTO people VALUES (2, 'Bob', true, 'ready')");
    try execute(&db, &result, "SELECT name, id FROM people WHERE active = TRUE AND id >= 1 ORDER BY id ASC LIMIT 1;");
    try check(result.column_count == 2 and result.row_count == 1);
    try same(result.column_names[0].slice(), "name");
    try same(result.row(0)[0].text.slice(), "Alice");
    try check(result.row(0)[1].integer == 1);
    try execute(&db, &result, "UPDATE people SET name = 'Bobby', note = NULL WHERE id = 2");
    try check(result.affected_rows == 1);
    try execute(&db, &result, "SELECT * FROM people ORDER BY id DESC");
    try check(result.column_count == 4 and result.row_count == 3);
    try check(result.row(0)[0].integer == 3);
    try same(result.row(1)[1].text.slice(), "Bobby");
    try check(isNull(result.row(1)[3]));
    try execute(&db, &result, "DELETE FROM people WHERE id <> 2 AND active = FALSE");
    try check(result.affected_rows == 1);
    try execute(&db, &result, "DELETE FROM people WHERE id != 99");
    try check(result.affected_rows == 2);
    try execute(&db, &result, "SELECT * FROM people");
    try check(result.row_count == 0 and result.column_count == 4);
    cases += 1;
}

fn nullAndPredicates() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE items (id INT, value INT, flag BOOL, label TEXT)");
    try execute(&db, &result, "INSERT INTO items VALUES (1, NULL, true, 'alpha')");
    try execute(&db, &result, "INSERT INTO items VALUES (2, 10, false, 'beta')");
    try execute(&db, &result, "INSERT INTO items VALUES (3, -5, NULL, 'gamma')");
    try execute(&db, &result, "SELECT id FROM items WHERE value IS NULL");
    try check(result.row_count == 1 and result.row(0)[0].integer == 1);
    try execute(&db, &result, "SELECT id FROM items WHERE value IS NOT NULL AND value <= 10 AND value > -6 ORDER BY id");
    try check(result.row_count == 2 and result.row(0)[0].integer == 2 and result.row(1)[0].integer == 3);
    try execute(&db, &result, "SELECT id FROM items WHERE value = NULL");
    try check(result.row_count == 0);
    try execute(&db, &result, "SELECT id FROM items WHERE value != NULL");
    try check(result.row_count == 0);
    try execute(&db, &result, "SELECT id FROM items WHERE label >= 'beta' AND label < 'z' ORDER BY id DESC");
    try check(result.row_count == 2 and result.row(0)[0].integer == 3);
    try execute(&db, &result, "SELECT id FROM items WHERE flag IS NULL");
    try check(result.row_count == 1 and result.row(0)[0].integer == 3);
    try execute(&db, &result, "SELECT id FROM items LIMIT 0");
    try check(result.row_count == 0);
    cases += 1;
}

fn constraintsAndAtomicity() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE accounts (id INT PRIMARY KEY, name TEXT NOT NULL, balance INTEGER, enabled BOOL)");
    try execute(&db, &result, "INSERT INTO accounts VALUES (1, 'first', 10, TRUE)");
    try execute(&db, &result, "INSERT INTO accounts VALUES (2, 'second', 20, FALSE)");
    try execute(&db, &result, "SELECT * FROM accounts ORDER BY id");
    const before = result;
    try rejects(&db, &result, "INSERT INTO accounts VALUES (1, 'duplicate', 30, true)", error.PrimaryKeyViolation);
    try rejects(&db, &result, "INSERT INTO accounts VALUES (NULL, 'missing', 30, true)", error.NotNullViolation);
    try rejects(&db, &result, "INSERT INTO accounts (id, balance) VALUES (3, 30)", error.NotNullViolation);
    try rejects(&db, &result, "INSERT INTO accounts VALUES (3, 'wrong', 'thirty', true)", error.InvalidTextRepresentation);
    try rejects(&db, &result, "UPDATE accounts SET id = 7", error.PrimaryKeyViolation);
    try rejects(&db, &result, "UPDATE accounts SET balance = 999, id = 7", error.PrimaryKeyViolation);
    try rejects(&db, &result, "UPDATE accounts SET name = NULL WHERE id = 1", error.NotNullViolation);
    try rejects(&db, &result, "UPDATE accounts SET balance = TRUE WHERE id = 2", error.TypeMismatch);
    try rejects(&db, &result, "UPDATE accounts SET id = 1 WHERE id = 2", error.PrimaryKeyViolation);
    try execute(&db, &result, "SELECT * FROM accounts ORDER BY id");
    try check(equalResult(&before, &result));
    try execute(&db, &result, "UPDATE accounts SET enabled = TRUE WHERE id = 99");
    try check(result.affected_rows == 0);
    try execute(&db, &result, "DELETE FROM accounts WHERE id = 99");
    try check(result.affected_rows == 0);
    cases += 1;
}

fn malformedDoesNotMutate() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE data (id INT PRIMARY KEY, name TEXT)");
    try execute(&db, &result, "INSERT INTO data VALUES (1, 'stable')");
    try execute(&db, &result, "SELECT * FROM data");
    const before = result;
    const malformed = [_][]const u8{
        "INSERT INTO data VALUES (2, 'extra'); DELETE FROM data",
        "UPDATE data SET name = 'changed' unexpected",
        "DELETE FROM data WHERE id = 1 unexpected",
        "DROP TABLE data trailing",
        "CREATE TABLE other (id INT) trailing",
        "INSERT INTO data VALUES (2, 'unterminated)",
        "INSERT INTO data VALUES (2, 'extra',)",
        "UPDATE data SET name = 'changed', WHERE id = 1",
        "SELECT * FROM data;;",
        "SELECT * FROM data WHERE id =",
        "SELECT * FROM data WHERE id = 1 AND",
        "SELECT * FROM data LIMIT -1",
        "UPDATE data SET id = 9WHERE id = 1",
        "DELETE FROM data WHERE id = 1AND name = 'stable'",
        "SELECT * FROM data WHERE id = 1AND name = 'stable'",
        "SELECT * FROM data WHERE id = 1ORDER BY id",
        "SELECT * FROM data LIMIT 1_rows",
    };
    for (malformed) |source| try rejects(&db, &result, source, null);
    try execute(&db, &result, "SELECT * FROM data");
    try check(equalResult(&before, &result));
    try execute(&db, &result, "CREATE TABLE other (id INT)");
    try check(result.row_count == 0);
    cases += 1;
}

fn namesAndTypeErrors() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE records (id INT, note TEXT)");
    try execute(&db, &result, "SELECT * FROM records");
    try rejects(&db, &result, "CREATE TABLE RECORDS (id INT)", error.TableExists);
    try rejects(&db, &result, "CREATE TABLE repeated (id INT, ID TEXT)", error.DuplicateColumn);
    try rejects(&db, &result, "SELECT missing FROM records", error.ColumnNotFound);
    try rejects(&db, &result, "SELECT * FROM missing", error.TableNotFound);
    try rejects(&db, &result, "SELECT * FROM records WHERE absent = 1", error.ColumnNotFound);
    try rejects(&db, &result, "SELECT * FROM records WHERE id = 'wrong'", error.InvalidTextRepresentation);
    try rejects(&db, &result, "UPDATE records SET absent = 1", error.ColumnNotFound);
    try rejects(&db, &result, "UPDATE records SET id = 'wrong'", error.InvalidTextRepresentation);
    try rejects(&db, &result, "DELETE FROM records WHERE id = TRUE", error.UndefinedFunction);
    try rejects(&db, &result, "INSERT INTO records (id, ID) VALUES (1, 2)", error.DuplicateColumn);
    try rejects(&db, &result, "SELECT * FROM records ORDER BY absent", error.ColumnNotFound);
    try rejects(&db, &result, "DROP TABLE absent", error.TableNotFound);
    try execute(&db, &result, "DROP TABLE records");
    try execute(&db, &result, "CREATE TABLE records (new_column TEXT)");
    try execute(&db, &result, "SELECT * FROM records");
    try check(result.column_count == 1 and result.row_count == 0);
    try same(result.column_names[0].slice(), "new_column");
    cases += 1;
}

fn capacityAndReuse() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE items (id INT PRIMARY KEY, name TEXT)");
    try execute(&db, &result, "CREATE TABLE second (id INT)");
    try execute(&db, &result, "SELECT * FROM items");
    try rejects(&db, &result, "CREATE TABLE third (id INT)", error.TableCapacity);
    try execute(&db, &result, "DROP TABLE second");
    try rejects(&db, &result, "CREATE TABLE too_many (a INT, b INT, c INT, d INT, e INT)", error.ColumnCapacity);
    try rejects(&db, &result, "CREATE TABLE name_beyond_the_configured_thirty_two_byte_limit (id INT)", error.NameCapacity);
    try execute(&db, &result, "INSERT INTO items VALUES (1, 'one')");
    try execute(&db, &result, "INSERT INTO items VALUES (2, 'two')");
    try execute(&db, &result, "INSERT INTO items VALUES (3, 'three')");
    try execute(&db, &result, "INSERT INTO items VALUES (4, 'four')");
    try execute(&db, &result, "SELECT * FROM items ORDER BY id");
    const before = result;
    try rejects(&db, &result, "INSERT INTO items VALUES (5, 'five')", error.RowCapacity);
    try rejects(&db, &result, "UPDATE items SET name = '12345678901234567890123456789012345678901234567890123456789012345'", error.TextCapacity);
    try execute(&db, &result, "SELECT * FROM items ORDER BY id");
    try check(equalResult(&before, &result));
    // More leaf predicates than Config.predicates use general evaluation
    // (B12 wave 7, LIM-07); they no longer raise PredicateCapacity.
    try execute(&db, &result, "SELECT * FROM items WHERE id > 0 AND id > 0 AND id > 0 AND id > 0 AND id > 0 AND id > 0 AND id > 0 AND id > 0 AND id > 0");
    try check(result.row_count == 4);
    try execute(&db, &result, "DELETE FROM items WHERE id = 2");
    try execute(&db, &result, "INSERT INTO items VALUES (5, 'five')");
    try execute(&db, &result, "SELECT id FROM items ORDER BY id");
    try check(result.row_count == 4 and result.row(3)[0].integer == 5);
    for (0..16) |_| {
        try execute(&db, &result, "DELETE FROM items");
        try check(result.affected_rows == 4 or result.affected_rows == 1);
        try execute(&db, &result, "INSERT INTO items VALUES (1, 'reused')");
    }
    try execute(&db, &result, "SELECT * FROM items");
    try check(result.row_count == 1);
    try same(result.row(0)[1].text.slice(), "reused");
    cases += 1;
}

/// ADD PRIMARY KEY (a, b) validates the key in the copy slot's key bank:
/// a slot reused from a dropped table with a scalar key still holds that
/// table's entries, which are stale, not a full index (was 54000).
fn compositeKeyOnReusedSlot() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE keyed (id INT PRIMARY KEY)");
    try execute(&db, &result, "INSERT INTO keyed VALUES (1)");
    try execute(&db, &result, "INSERT INTO keyed VALUES (2)");
    try execute(&db, &result, "INSERT INTO keyed VALUES (3)");
    try execute(&db, &result, "DROP TABLE keyed");
    try execute(&db, &result, "CREATE TABLE pair (a INT, b INT)");
    try execute(&db, &result, "INSERT INTO pair VALUES (1, 1)");
    try execute(&db, &result, "INSERT INTO pair VALUES (1, 2)");
    try execute(&db, &result, "ALTER TABLE pair ADD PRIMARY KEY (a, b)");
    try rejects(&db, &result, "INSERT INTO pair VALUES (1, 2)", null);
    try execute(&db, &result, "INSERT INTO pair VALUES (2, 2)");
    try execute(&db, &result, "SELECT a FROM pair");
    try check(result.row_count == 3);
    cases += 1;
}

fn lexerAndOwnership() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, " \r\n cReAtE\tTaBlE People (ID InT PRIMARY KEY, Name TeXt, Flag bOoL); \n");
    var source = [_]u8{ 'I', 'N', 'S', 'E', 'R', 'T', ' ', 'I', 'N', 'T', 'O', ' ', 'P', 'e', 'o', 'p', 'l', 'e', ' ', 'V', 'A', 'L', 'U', 'E', 'S', ' ', '(', '1', ',', ' ', '\'', 'o', 'w', 'n', 'e', 'd', '\'', ',', ' ', 'T', 'R', 'U', 'E', ')' };
    try execute(&db, &result, &source);
    @memset(&source, 'x');
    try execute(&db, &result, "INSERT INTO people VALUES (2, 'O''Brien; still one value', false)");
    try execute(&db, &result, "INSERT INTO people VALUES (3, '', NULL)");
    try execute(&db, &result, "SELECT name FROM PEOPLE WHERE id = 1");
    try same(result.row(0)[0].text.slice(), "owned");
    const owned = result;
    var other: DB.Result = .{};
    try execute(&db, &other, "UPDATE people SET name = 'changed' WHERE id = 1");
    try check(equalResult(&owned, &result));
    try execute(&db, &other, "DROP TABLE people");
    try same(result.row(0)[0].text.slice(), "owned");
    try execute(&db, &other, "CREATE TABLE people (id INT, name TEXT)");
    try execute(&db, &other, "INSERT INTO people VALUES (1, 'O''Brien; still one value')");
    try execute(&db, &other, "INSERT INTO people VALUES (2, '')");
    try execute(&db, &other, "SELECT name FROM people ORDER BY id");
    try same(other.row(0)[0].text.slice(), "O'Brien; still one value");
    try same(other.row(1)[0].text.slice(), "");
    cases += 1;
}

fn integerBounds() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE numbers (value BIGINT)");
    try execute(&db, &result, "INSERT INTO numbers VALUES (-9223372036854775808)");
    try execute(&db, &result, "INSERT INTO numbers VALUES (9223372036854775807)");
    try execute(&db, &result, "INSERT INTO numbers VALUES (0)");
    try execute(&db, &result, "SELECT value FROM numbers ORDER BY value");
    try check(result.row_count == 3);
    try check(result.row(0)[0].integer == std.math.minInt(i64));
    try check(result.row(1)[0].integer == 0);
    try check(result.row(2)[0].integer == std.math.maxInt(i64));
    const before = result;
    try rejects(&db, &result, "INSERT INTO numbers VALUES (9223372036854775808)", error.IntegerOverflow);
    try rejects(&db, &result, "INSERT INTO numbers VALUES (-9223372036854775809)", error.IntegerOverflow);
    try rejects(&db, &result, "UPDATE numbers SET value = 999999999999999999999999999999999999", error.IntegerOverflow);
    try execute(&db, &result, "SELECT value FROM numbers ORDER BY value");
    try check(equalResult(&before, &result));
    cases += 1;
}

fn parserAndSortEdges() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try execute(&db, &result, "CREATE TABLE edges (id INT, rank INT)");
    try execute(&db, &result, "INSERT INTO edges VALUES (1, 5)");
    try execute(&db, &result, "INSERT INTO edges VALUES (2, NULL)");
    try execute(&db, &result, "INSERT INTO edges VALUES (3, 5)");
    try execute(&db, &result, "INSERT INTO edges VALUES (4, 2)");
    try execute(&db, &result, "-- before statement\nSELECT id FROM edges -- before ordering\nORDER BY rank ASC; -- trailing comment");
    try check(result.row_count == 4);
    try check(result.row(0)[0].integer == 2 and result.row(1)[0].integer == 4);
    try check(result.row(2)[0].integer == 1 and result.row(3)[0].integer == 3);
    // The largest bigint count; past it is 22003, as PostgreSQL's
    // "bigint out of range" (B12 wave 7: 2^64 - 1 aliased LIMIT ALL).
    try rejects(&db, &result, "SELECT id FROM edges LIMIT 18446744073709551615", error.IntegerOverflow);
    try execute(&db, &result, "SELECT id FROM edges ORDER BY rank DESC LIMIT 9223372036854775807");
    try check(result.row_count == 4);
    try check(result.row(0)[0].integer == 1 and result.row(1)[0].integer == 3);
    try check(result.row(2)[0].integer == 4 and result.row(3)[0].integer == 2);
    try rejects(&db, &result, "SELECT id FROM edges LIMIT 18446744073709551616", error.IntegerOverflow);
    try execute(&db, &result, "SELECT id FROM edges WHERE id = 1 OR id = 2 ORDER BY id");
    try check(result.row_count == 2 and result.row(0)[0].integer == 1 and result.row(1)[0].integer == 2);
    // Aggregates are supported since step 3.4 (design §5.5).
    try execute(&db, &result, "SELECT COUNT(*) FROM edges");
    try check(result.row_count == 1 and result.row(0)[0].integer == 4);
    // PostgreSQL: multiple primary keys are 42P16, not a syntax error.
    try rejects(&db, &result, "CREATE TABLE two_keys (a INT PRIMARY KEY, b INT PRIMARY KEY)", error.InvalidTableDefinition);
    try execute(&db, &result, "CREATE TABLE abcdefghijklmnopqrstuvwxyzabcdef (value TEXT)");
    try execute(&db, &result, "INSERT INTO abcdefghijklmnopqrstuvwxyzabcdef VALUES ('1234567890123456789012345678901234567890123456789012345678901234')");
    try execute(&db, &result, "SELECT value FROM abcdefghijklmnopqrstuvwxyzabcdef");
    try same(result.row(0)[0].text.slice(), "1234567890123456789012345678901234567890123456789012345678901234");
    cases += 1;
}

fn fuzzOne(baseline: *const DB, before: *const DB.Result, source: []const u8) !void {
    var db = baseline.*;
    var result = before.*;
    fuzz_inputs += 1;
    if (db.execute(source, &result)) |_| {
        // A truncation can itself be a complete valid SQL statement.
        try check(quiet(&db));
    } else |_| {
        // Failure atomicity through the MVCC API: no transaction, lock or
        // uncommitted version of the failed statement survives.
        try check(quiet(&db));
        try check(equalResult(before, &result));
        try check(db.tableCount() == baseline.tableCount());
        try execute(&db, &result, "SELECT * FROM fuzz ORDER BY id");
        try check(equalResult(before, &result));
    }
}

fn deterministicFuzz() !void {
    var baseline: DB = .{};
    var result: DB.Result = .{};
    try execute(&baseline, &result, "CREATE TABLE fuzz (id INT PRIMARY KEY, name TEXT)");
    try execute(&baseline, &result, "INSERT INTO fuzz VALUES (1, 'unchanged')");
    try execute(&baseline, &result, "INSERT INTO fuzz VALUES (2, 'also unchanged')");
    try execute(&baseline, &result, "SELECT * FROM fuzz ORDER BY id");
    const truncations = [_][]const u8{
        "CREATE TABLE extra (id INT PRIMARY KEY, name TEXT NOT NULL)",
        "INSERT INTO fuzz VALUES (3, 'O''Brien')",
        "SELECT name, id FROM fuzz WHERE id > 0 AND name IS NOT NULL ORDER BY id DESC LIMIT 2;",
        "UPDATE fuzz SET name = 'changed', id = 7 WHERE id > 0;",
        "DELETE FROM fuzz WHERE id = 1;",
        "DROP TABLE fuzz;",
    };
    for (truncations) |source| {
        for (0..source.len + 1) |length| try fuzzOne(&baseline, &result, source[0..length]);
    }
    const prefixes = [_][]const u8{
        "",                        "SELECT ",       "INSERT INTO fuzz VALUES (", "UPDATE fuzz SET name = ",
        "DELETE FROM fuzz WHERE ", "CREATE TABLE ", "DROP TABLE fuzz ",
    };
    var state: u32 = 0x52414d53;
    var source: [128]u8 = undefined;
    for (0..1024) |iteration| {
        const prefix = prefixes[iteration % prefixes.len];
        @memcpy(source[0..prefix.len], prefix);
        state = state *% 1664525 +% 1013904223;
        const length: usize = 1 + state % 96;
        for (source[prefix.len..][0..length]) |*byte| {
            state = state *% 1664525 +% 1013904223;
            byte.* = @truncate(state >> 24);
        }
        try fuzzOne(&baseline, &result, source[0 .. prefix.len + length]);
    }
    try check(fuzz_inputs > 1024);
    cases += 1;
}

fn snapshots() !void {
    var source: DB = .{};
    var target: DB = undefined;
    @memset(std.mem.asBytes(&target), 0xaa);
    var result: DB.Result = .{};
    var copied: DB.Result = undefined;
    @memset(std.mem.asBytes(&copied), 0xaa);
    source.copyFrom(&source);
    target.copyFrom(&source);
    try check(target.tableCount() == 0);
    // Empty slots must not touch or examine their poisoned row storage.
    for (std.mem.asBytes(&target.tables[0].rows)) |byte| try check(byte == 0xaa);
    try execute(&source, &result, "CREATE TABLE t (id INT PRIMARY KEY, value TEXT)");
    try execute(&source, &result, "INSERT INTO t VALUES (1, 'first')");
    try execute(&source, &result, "INSERT INTO t VALUES (2, NULL)");
    try execute(&source, &result, "CREATE TABLE unindexed (flag BOOLEAN)");
    try execute(&source, &result, "INSERT INTO unindexed VALUES (TRUE)");
    target.copyFrom(&source);
    target.copyFrom(&target);
    try check(target.tableCount() == 2);
    for (std.mem.asBytes(&target.tables[0].rows[2])) |byte| try check(byte == 0xaa);
    const queries = [_][]const u8{ "SELECT * FROM t ORDER BY id", "SELECT * FROM t WHERE id = 2", "SELECT * FROM unindexed" };
    var other: DB.Result = .{};
    for (queries) |query| {
        try execute(&source, &result, query);
        try execute(&target, &other, query);
        try check(equalResult(&result, &other));
        copied.copyFrom(&result);
        copied.copyFrom(&copied);
        try check(equalResult(&result, &copied));
    }
    try execute(&target, &result, "UPDATE t SET value = 'private' WHERE id = 1");
    try execute(&source, &result, "SELECT value FROM t WHERE id = 1");
    try same(result.row(0)[0].text.slice(), "first");
    try rejects(&target, &result, "INSERT INTO t VALUES (1, 'duplicate')", error.PrimaryKeyViolation);
    try execute(&source, &result, "DELETE FROM t WHERE id = 2");
    target.copyFrom(&source);
    try execute(&target, &result, "INSERT INTO t VALUES (2, 'reused')");
    try execute(&target, &result, "SELECT value FROM t WHERE id = 2");
    try same(result.row(0)[0].text.slice(), "reused");
    // A copy holds the storage parameters of its tables, and only those.
    try execute(&source, &result, "ALTER TABLE unindexed SET (fillfactor = 70)");
    target.copyFrom(&source);
    var settings: usize = 0;
    for (&target.tables) |*table| {
        try check(std.mem.eql(u8, target.rel_options.find(table.oid), source.rel_options.find(table.oid)));
        if (std.mem.indexOf(u8, target.rel_options.find(table.oid), "fillfactor=70") != null) settings += 1;
    }
    try check(settings == 1);
    try execute(&source, &result, "DROP TABLE t");
    try execute(&source, &result, "DROP TABLE unindexed");
    target.copyFrom(&source);
    try check(target.tableCount() == 0);
    try execute(&target, &result, "CREATE TABLE t (name TEXT PRIMARY KEY)");
    try execute(&target, &result, "INSERT INTO t VALUES ('fresh')");
    try execute(&target, &result, "SELECT name FROM t WHERE name = 'fresh'");
    try check(result.row_count == 1);
    // A DDL result copies just the header, leaving old destination rows alone.
    @memset(std.mem.asBytes(&copied), 0xaa);
    result.clear(7);
    copied.copyFrom(&result);
    try check(copied.row_count == 0 and copied.column_count == 0 and copied.affected_rows == 7);
    for (std.mem.sliceAsBytes(copied.cells[0..])) |byte| try check(byte == 0xaa);
    cases += 1;
}

fn nullOrdering() !void {
    const PostgresDB = sql.Database(.{ .tables = 1, .columns = 2, .rows_per_table = 4, .nulls_first_ascending = false });
    var db: PostgresDB = .{};
    var result: PostgresDB.Result = .{};
    try db.execute("CREATE TABLE t (id INT PRIMARY KEY, rank INT)", &result);
    try db.execute("INSERT INTO t VALUES (1, 5)", &result);
    try db.execute("INSERT INTO t VALUES (2, NULL)", &result);
    try db.execute("INSERT INTO t VALUES (3, 1)", &result);
    try db.execute("INSERT INTO t VALUES (4, NULL)", &result);
    const queries = [_][]const u8{
        "SELECT id FROM t ORDER BY rank ASC", "SELECT id FROM t ORDER BY rank DESC",
        "SELECT id FROM t ORDER BY rank ASC NULLS FIRST", "SELECT id FROM t ORDER BY rank ASC NULLS LAST",
        "SELECT id FROM t ORDER BY rank DESC NULLS FIRST", "SELECT id FROM t ORDER BY rank DESC NULLS LAST",
    };
    const expected = [_][4]i64{ .{ 3, 1, 2, 4 }, .{ 2, 4, 1, 3 }, .{ 2, 4, 3, 1 }, .{ 3, 1, 2, 4 }, .{ 2, 4, 1, 3 }, .{ 1, 3, 2, 4 } };
    for (queries, expected) |query, ids| {
        try db.execute(query, &result);
        try check(result.row_count == ids.len);
        for (ids, 0..) |id, row| try check(result.row(row)[0].integer == id);
    }
    const before = result;
    if (db.execute("SELECT id FROM t ORDER BY rank NULLS invalid", &result)) |_| return error.InvalidNullOrder else |err| try check(err == error.Syntax);
    try check(std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&result)));
    cases += 1;
}

fn postgresIntegers() !void {
    const IntDB = sql.Database(.{ .tables = 1, .columns = 2, .rows_per_table = 4, .integer_bits = 32 });
    var db: IntDB = .{};
    var result: IntDB.Result = .{};
    try db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, wide BIGINT)", &result);
    try db.execute("INSERT INTO t VALUES (-2147483648, -9223372036854775808)", &result);
    try db.execute("INSERT INTO t VALUES (2147483647, 9223372036854775807)", &result);
    try db.execute("SELECT * FROM t ORDER BY id", &result);
    try check(result.column_types[0] == .integer32 and result.column_types[1] == .integer);
    try check(result.row(0)[0].integer == -2147483648 and result.row(1)[0].integer == 2147483647);
    try check(result.row(0)[1].integer == std.math.minInt(i64) and result.row(1)[1].integer == std.math.maxInt(i64));
    const before = result;
    const invalid = [_][]const u8{ "INSERT INTO t VALUES (2147483648, 0)", "INSERT INTO t VALUES (-2147483649, 0)", "UPDATE t SET id = 2147483648", "UPDATE t SET id = -2147483649" };
    for (invalid) |query| {
        if (db.execute(query, &result)) |_| return error.OverflowAccepted else |err| try check(err == error.IntegerOverflow);
        try check(std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&result)));
    }
    try db.execute("SELECT id FROM t WHERE id < 2147483648 ORDER BY id", &result);
    try check(result.row_count == 2);
    cases += 1;
}

const BoundaryProbe = struct {
    db: *DB,
    result: *DB.Result,
    before: DB = .{},
    before_result: DB.Result = .{},
    calls: usize = 0,
    fail: bool = false,

    fn commit(context: ?*anyopaque) anyerror!void {
        const self: *BoundaryProbe = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        try check(equalResult(self.result, &self.before_result));
        try check(self.db.tableCount() == self.before.tableCount());
        // An observer at the persistence boundary must see the complete old
        // state, including affected rows and indices, before publication.
        for ([_][]const u8{ "SELECT * FROM t ORDER BY id", "SELECT * FROM u ORDER BY id" }) |query| {
            var expected: DB.Result = .{};
            var observed: DB.Result = .{};
            if (self.before.execute(query, &expected)) |_| {
                // Under MVCC an unpublished DROP TABLE holds AccessExclusive:
                // a reader waits (WouldBlock) instead of seeing a change.
                if (self.db.execute(query, &observed)) |_| {
                    try check(equalResult(&expected, &observed));
                } else |err| try check(err == error.WouldBlock and self.db.usage().table_locks != 0);
            } else |err| {
                if (self.db.execute(query, &observed)) |_| return error.EarlyPublication else |other| try check(err == other);
            }
        }
        if (self.fail) return error.InjectedCommitFailure;
    }
};

fn commitBoundary() !void {
    var db: DB = .{};
    var result: DB.Result = .{};
    try db.execute("CREATE TABLE t (id INT PRIMARY KEY, value TEXT NOT NULL)", &result);
    try db.execute("INSERT INTO t VALUES (1, 'old')", &result);
    try db.execute("INSERT INTO t VALUES (2, 'two')", &result);
    var probe = BoundaryProbe{ .db = &db, .result = &result };
    const writes = [_][]const u8{
        "CREATE TABLE u (id INT PRIMARY KEY)",
        "INSERT INTO t VALUES (3, 'three')",
        "UPDATE t SET value = 'changed' WHERE id = 1",
        "UPDATE t SET id = 4 WHERE id = 1",
        "UPDATE t SET value = 'none' WHERE id = 99",
        "DELETE FROM t WHERE id = 2",
        "DELETE FROM t WHERE id = 99",
        "DROP TABLE t",
        "CREATE TABLE t (id INT PRIMARY KEY, value TEXT NOT NULL)",
        "INSERT INTO t VALUES (4, 'reused')",
        "DROP TABLE u",
    };
    for (writes) |source| {
        probe.before.copyFrom(&db);
        probe.before_result = result;
        const calls = probe.calls;
        probe.fail = true;
        if (db.executeWithCommit(source, &result, &probe, BoundaryProbe.commit)) |_| return error.CommitFailureIgnored else |err| try check(err == error.InjectedCommitFailure);
        try check(probe.calls == calls + 1 and equalResult(&result, &probe.before_result));
        probe.fail = false;
        try db.executeWithCommit(source, &result, &probe, BoundaryProbe.commit);
        try check(probe.calls == calls + 2);
        // The same validated statement must produce the same logical database
        // and affected-row result through ordinary execution and the boundary.
        var expected: DB.Result = .{};
        try probe.before.execute(source, &expected);
        try check(equalResult(&expected, &result) and expected.affected_rows == result.affected_rows);
        probe.before_result = result;
        try BoundaryProbe.commit(&probe);
    }
    const invalid = [_][]const u8{
        "CREATE TABLE t (id INT)", "CREATE TABLE u (id WRONG)",
        "CREATE TABLE u (id INT); DROP TABLE t", "DROP TABLE t trailing",
        "DROP TABLE missing", "INSERT INTO t VALUES (4, 'duplicate')",
        "INSERT INTO t VALUES (5, NULL)", "INSERT INTO t VALUES (5, 1 / 0)",
        "INSERT INTO t VALUES (5, 'bad'); DELETE FROM t",
        "UPDATE t SET value = NULL", "UPDATE t SET missing = 1",
        "UPDATE t SET id = 5 trailing", "DELETE FROM t trailing",
        "DELETE FROM missing", "SELECT * FROM t; DELETE FROM t", "VACUUM missing",
    };
    const calls = probe.calls;
    for (invalid) |source| {
        if (db.executeWithCommit(source, &result, &probe, BoundaryProbe.commit)) |_| return error.InvalidSqlCommitted else |_| {}
        try check(probe.calls == calls and equalResult(&result, &probe.before_result));
    }
    try db.executeWithCommit("SELECT * FROM t WHERE id = 4", &result, &probe, BoundaryProbe.commit);
    try check(probe.calls == calls and result.row_count == 1);
    try same(result.row(0)[1].text.slice(), "reused");
    cases += 1;
}

fn refused(outcome: anyerror!void) bool {
    outcome catch |err| return err == error.UnsupportedStatement;
    return false;
}

/// Catalog text a detached read cannot produce (pg_get_expr's deparse,
/// the names reg* values print as) needs the database's catalog hooks:
/// the detached read refuses it, so the serialized path answers, for
/// every join shape and every reg* output.
/// One workspace serves statement after statement (a reactor's detached
/// read context serves all its connections; the database its sessions).
/// A statement refused for want of room leaves the region used up; the
/// next single-table SELECT must find it free again, not fail with
/// "needs more than the N value cells" (the round-5 timestamptz failure:
/// timestamp.sql's generate_series to infinity on the same reactor).
fn workspaceRefused(outcome: anyerror!void) bool {
    outcome catch |err| return err == error.WorkspaceCapacity;
    return false;
}

fn workspaceReuseAfterRefusal() !void {
    cases += 1;
    const SmallDB = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 16, .work_rows = 16, .text_bytes = 16, .transactions = 2 });
    const S = struct {
        var db: SmallDB = .{};
        var result: SmallDB.Result = .{};
        var reader: SmallDB.ReadContext = .{};
    };
    try S.db.execute("CREATE TABLE tz (d INT, e INT, f INT, g INT)", &S.result);
    for (0..8) |_| try S.db.execute("INSERT INTO tz VALUES (1, 2, 3, 4)", &S.result);
    const exhaust = "SELECT generate_series(1, 1000000) FROM tz";
    const simple = "SELECT d, e, f, g FROM tz WHERE d > 0";
    for (0..2) |_| {
        // The detached path: the same context, statement after statement.
        try check(workspaceRefused(S.reader.execute(&S.db, exhaust, .{ .csn = S.db.csn }, &S.result)));
        try check(S.reader.workspace.query.cell_high - S.reader.workspace.query.cell_low < 4);
        try S.reader.execute(&S.db, simple, .{ .csn = S.db.csn }, &S.result);
        try check(S.result.row_count == 8 and S.result.row(7)[3].integer == 4);
        // The serialized path.
        try check(workspaceRefused(S.db.execute(exhaust, &S.result)));
        try S.db.execute(simple, &S.result);
        try check(S.result.row_count == 8);
    }
}

fn detachedCatalogHooks() !void {
    cases += 1;
    const CatalogDB = sql.Database(.{ .tables = 4, .columns = 8, .rows_per_table = 8, .work_rows = 512, .name_bytes = 64, .text_bytes = 128, .transactions = 4 });
    const S = struct {
        var db: CatalogDB = .{};
        var result: CatalogDB.Result = .{};
        var reader: CatalogDB.ReadContext = .{};
    };
    try S.db.execute("CREATE TABLE ac (aa TEXT, CONSTRAINT ac_check CHECK (aa IS NOT NULL))", &S.result);
    try S.db.execute("CREATE TABLE bc (bb TEXT) INHERITS (ac)", &S.result);
    try S.db.execute("CREATE SCHEMA other", &S.result);
    try S.db.execute("CREATE TABLE other.hid (x INT)", &S.result);
    const deparsed = [_][]const u8{
        "SELECT pg_get_expr(pgc.conbin, pc.oid) FROM pg_class pc JOIN pg_constraint pgc ON pgc.conrelid = pc.oid WHERE pc.relname = 'ac'",
        "SELECT pg_get_expr(pgc.conbin, pc.oid) FROM pg_class pc LEFT JOIN pg_constraint pgc ON pgc.conrelid = pc.oid WHERE pc.relname = 'ac'",
        "SELECT pg_get_expr(pgc.conbin, pc.oid) FROM pg_class pc, pg_constraint pgc WHERE pgc.conrelid = pc.oid AND pc.relname = 'ac'",
        "SELECT pg_get_expr(conbin, oid) FROM (SELECT pc.oid, pgc.conbin FROM pg_class pc JOIN pg_constraint pgc ON pgc.conrelid = pc.oid WHERE pc.relname = 'ac') s",
        "SELECT pg_get_expr(conbin, conrelid) FROM pg_constraint WHERE conname = 'ac_check' AND conrelid = (SELECT oid FROM pg_class WHERE relname = 'ac')",
    };
    for (deparsed) |query| {
        try check(refused(S.reader.execute(&S.db, query, .{ .csn = S.db.csn }, &S.result)));
        try S.db.execute(query, &S.result);
        try check(S.result.row_count == 1);
        try same(S.result.row(0)[0].text.slice(), "(aa IS NOT NULL)");
    }
    // reg* values print as names (schema-qualified off the search path).
    S.db.installOutputHooks();
    const named = [_]struct { query: []const u8, text: []const u8 }{
        .{ .query = "SELECT inhrelid::regclass FROM pg_inherits", .text = "bc" },
        .{ .query = "SELECT c.oid::regclass FROM pg_class c WHERE c.relname = 'ac'", .text = "ac" },
        .{ .query = "SELECT c.oid::regclass FROM pg_class c WHERE c.relname = 'hid'", .text = "other.hid" },
        .{ .query = "SELECT typnamespace::regnamespace FROM pg_type WHERE typname = 'int4'", .text = "pg_catalog" },
        .{ .query = "SELECT t::regtype FROM (VALUES (23::oid)) v(t)", .text = "integer" },
    };
    for (named) |item| {
        try check(refused(S.reader.execute(&S.db, item.query, .{ .csn = S.db.csn }, &S.result)));
        try S.db.execute(item.query, &S.result);
        try check(S.result.row_count == 1);
        var buffer: [128]u8 = undefined;
        const length = (try S.result.formatNominalTextIn(0, &S.result.row(0)[0], &S.db.session, &buffer)) orelse return error.SqlContractFailed;
        try same(buffer[0..length], item.text);
    }
    // A user type's regtype input needs the hook too (42704 detached); a
    // built-in type's does not.
    try S.db.execute("CREATE TYPE rainbow AS ENUM ('red', 'blue')", &S.result);
    const enum_count = "SELECT COUNT(*) FROM pg_enum WHERE enumtypid = 'rainbow'::regtype";
    try check(refused(S.reader.execute(&S.db, enum_count, .{ .csn = S.db.csn }, &S.result)));
    try S.db.execute(enum_count, &S.result);
    try check(S.result.row_count == 1 and S.result.row(0)[0].integer == 2);
    // A built-in type's name and its text need no hook: the detached read
    // answers what the serialized path does (contract-parallel-read).
    try S.reader.execute(&S.db, "SELECT 'integer'::regtype::text", .{ .csn = S.db.csn }, &S.result);
    try same(S.result.row(0)[0].text.slice(), "integer");
    try S.db.execute("SELECT 'integer'::regtype::text", &S.result);
    try same(S.result.row(0)[0].text.slice(), "integer");
    // In an IN list a string literal is the reg type's input (a name).
    for ([_]struct { query: []const u8, count: i64 }{
        .{ .query = "SELECT COUNT(*) FROM pg_constraint WHERE conrelid::regclass IN ('ac', 'bc')", .count = 2 },
        .{ .query = "SELECT COUNT(*) FROM pg_class WHERE oid::regclass IN ('other.hid')", .count = 1 },
        .{ .query = "SELECT COUNT(*) FROM pg_namespace WHERE oid::regnamespace IN ('other', 'pg_catalog')", .count = 2 },
        .{ .query = "SELECT COUNT(*) FROM (VALUES (23::oid), (25::oid)) v(t) WHERE t::regtype IN ('integer')", .count = 1 },
    }) |item| {
        S.db.execute(item.query, &S.result) catch |err| {
            std.debug.print("reg literal input: {s}: {s}\n", .{ item.query, @errorName(err) });
            return err;
        };
        try check(S.result.row_count == 1 and S.result.row(0)[0].integer == item.count);
    }
    // `=` is oideq in PostgreSQL: the literal is oid text there (22P02).
    if (S.db.execute("SELECT COUNT(*) FROM pg_constraint WHERE conrelid::regclass = 'bc'", &S.result)) |_| try check(false) else |err| try check(err != error.TableNotFound);
    // A name that is no relation is 42P01, as regclassin reports it.
    if (S.db.execute("SELECT COUNT(*) FROM pg_class WHERE oid::regclass IN ('ac', 'nosuch')", &S.result)) |_| try check(false) else |err| try check(err == error.TableNotFound);
    // Plain OIDs and other catalog columns still read detached.
    try S.reader.execute(&S.db, "SELECT inhrelid FROM pg_inherits", .{ .csn = S.db.csn }, &S.result);
    try check(S.result.row_count == 1);
}

/// DateStyle output (ISO, Postgres, SQL, German with MDY/DMY/YMD) and
/// PostgreSQL's date/time input decoding under each field order.
fn dateStyles() !void {
    cases += 1;
    const T = sql.temporal;
    const D = sql.datetime_decode;
    var buffer: [128]u8 = undefined;
    const day = T.dateOf(1957, 4, 9);
    const bc = T.dateOf(-2039, 4, 10);
    const styles = [_]struct { style: T.Style, date: []const u8, bc: []const u8 }{
        .{ .style = .{}, .date = "1957-04-09", .bc = "2040-04-10 BC" },
        .{ .style = .{ .style = .postgres }, .date = "04-09-1957", .bc = "04-10-2040 BC" },
        .{ .style = .{ .style = .postgres, .order = .dmy }, .date = "09-04-1957", .bc = "10-04-2040 BC" },
        .{ .style = .{ .style = .postgres, .order = .ymd }, .date = "04-09-1957", .bc = "04-10-2040 BC" },
        .{ .style = .{ .style = .sql }, .date = "04/09/1957", .bc = "04/10/2040 BC" },
        .{ .style = .{ .style = .sql, .order = .dmy }, .date = "09/04/1957", .bc = "10/04/2040 BC" },
        .{ .style = .{ .style = .german, .order = .dmy }, .date = "09.04.1957", .bc = "10.04.2040 BC" },
    };
    for (styles) |entry| {
        try same(T.formatDateStyle(@intCast(day), entry.style, &buffer), entry.date);
        try same(T.formatDateStyle(@intCast(bc), entry.style, &buffer), entry.bc);
        try same(T.formatDateStyle(T.date_no_end, entry.style, &buffer), "infinity");
    }
    // Timestamps: fractional seconds, weekday, BC, zone abbreviations.
    const stamp = (T.dateOf(1997, 2, 10) * 86400 + 17 * 3600 + 32 * 60 + 1) * 1000000 + 500000;
    try same(T.formatTimestampStyle(stamp, null, .{ .style = .postgres }, &buffer), "Mon Feb 10 17:32:01.5 1997");
    try same(T.formatTimestampStyle(stamp, null, .{ .style = .postgres, .order = .dmy }, &buffer), "Mon 10 Feb 17:32:01.5 1997");
    try same(T.formatTimestampStyle(stamp, null, .{ .style = .sql }, &buffer), "02/10/1997 17:32:01.5");
    try same(T.formatTimestampStyle(stamp, null, .{ .style = .german, .order = .dmy }, &buffer), "10.02.1997 17:32:01.5");
    try same(T.formatTimestampStyle(stamp, null, .{}, &buffer), "1997-02-10 17:32:01.5");
    const old = (T.dateOf(-96, 2, 16) * 86400 + 17 * 3600 + 32 * 60 + 1) * 1000000;
    try same(T.formatTimestampStyle(old, null, .{ .style = .postgres }, &buffer), "Tue Feb 16 17:32:01 0097 BC");
    try same(T.formatTimestampStyle(T.timestamp_no_begin, null, .{ .style = .postgres }, &buffer), "-infinity");
    const eastern: T.Zone = .{ .kind = .posix, .posix = try sql.tzif.parsePosix("EST5EDT,M3.2.0,M11.1.0") };
    const summer = (T.dateOf(2000, 7, 1) * 86400 + 4 * 3600) * 1000000;
    try same(T.formatTimestampStyle(summer, &eastern, .{ .style = .postgres }, &buffer), "Sat Jul 01 00:00:00 2000 EDT");
    try same(T.formatTimestampStyle(summer, &eastern, .{ .style = .sql, .order = .dmy }, &buffer), "01/07/2000 00:00:00 EDT");
    try same(T.formatTimestampStyle(summer, &eastern, .{}, &buffer), "2000-07-01 00:00:00-04");
    const utc: T.Zone = .{};
    try same(T.formatTimestampStyle(summer, &utc, .{ .style = .german, .order = .dmy }, &buffer), "01.07.2000 04:00:00 UTC");
    const plus5: T.Zone = .{ .kind = .fixed, .offset = 5 * 3600 };
    try same(T.formatTimestampStyle(summer, &plus5, .{ .style = .postgres }, &buffer), "Sat Jul 01 09:00:00 2000 +05");
    const minus530: T.Zone = .{ .kind = .fixed, .offset = -(5 * 3600 + 1800) };
    try same(T.formatTimestampStyle(summer, &minus530, .{ .style = .postgres }, &buffer), "Fri Jun 30 22:30:00 2000 -05:30");
    const named: T.Zone = .{ .kind = .fixed, .offset = -3 * 3600, .posix = try sql.tzif.parsePosix("UTC+3"), .named = true };
    const unnamed: T.Zone = .{ .kind = .fixed, .offset = -2 * 3600, .posix = try sql.tzif.parsePosix("+02:00"), .named = true };
    try same(T.formatTimestampStyle(summer, &unnamed, .{ .style = .postgres }, &buffer), "Sat Jul 01 02:00:00 2000 ");
    try same(T.formatTimestampStyle(summer, &named, .{ .style = .postgres }, &buffer), "Sat Jul 01 01:00:00 2000 UTC");
    // SHOW DateStyle and check_datestyle.
    try same((T.Style{ .style = .postgres }).text(), "Postgres, MDY");
    const parsed = T.Style.parse("German", .{}, .{}) orelse return error.SqlContractFailed;
    try check(parsed.style == .german and parsed.order == .dmy);
    const german_us = T.Style.parse("german, us", .{}, .{}) orelse return error.SqlContractFailed;
    try check(german_us.style == .german and german_us.order == .mdy);
    try check(T.Style.parse("SQL, Postgres", .{}, .{}) == null and T.Style.parse("foo", .{}, .{}) == null and T.Style.parse("ymd, dmy", .{}, .{}) == null);
    const reset = T.Style.parse("DEFAULT", .{ .style = .sql, .order = .dmy }, .{ .style = .postgres }) orelse return error.SqlContractFailed;
    try check(reset.style == .postgres and reset.order == .mdy);

    // Input: the documented forms under each order (date.sql).
    const zone: T.Zone = eastern;
    const Case = struct { text: []const u8, ymd: ?[3]i64, dmy: ?[3]i64, mdy: ?[3]i64 };
    const date_cases = [_]Case{
        .{ .text = "January 8, 1999", .ymd = .{ 1999, 1, 8 }, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "1/8/1999", .ymd = null, .dmy = .{ 1999, 8, 1 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "01/02/03", .ymd = .{ 2001, 2, 3 }, .dmy = .{ 2003, 2, 1 }, .mdy = .{ 2003, 1, 2 } },
        .{ .text = "19990108", .ymd = .{ 1999, 1, 8 }, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "990108", .ymd = .{ 1999, 1, 8 }, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "1999.008", .ymd = .{ 1999, 1, 8 }, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "J2451187", .ymd = .{ 1999, 1, 8 }, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "January 8, 99 BC", .ymd = null, .dmy = .{ -98, 1, 8 }, .mdy = .{ -98, 1, 8 } },
        .{ .text = "99-Jan-08", .ymd = .{ 1999, 1, 8 }, .dmy = null, .mdy = null },
        .{ .text = "08-Jan-99", .ymd = null, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "Jan-08-99", .ymd = null, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
        .{ .text = "1999-08-Jan", .ymd = null, .dmy = null, .mdy = null },
        .{ .text = "08 01 99", .ymd = null, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 8, 1 } },
        .{ .text = "1999 Jan 08", .ymd = .{ 1999, 1, 8 }, .dmy = .{ 1999, 1, 8 }, .mdy = .{ 1999, 1, 8 } },
    };
    for (date_cases) |entry| {
        inline for (.{ T.DateOrder.ymd, T.DateOrder.dmy, T.DateOrder.mdy }) |order| {
            const ctx: D.Context = .{ .order = order, .zone = &zone };
            const want = switch (order) {
                .ymd => entry.ymd,
                .dmy => entry.dmy,
                .mdy => entry.mdy,
            };
            switch (D.dateIn(entry.text, &ctx)) {
                .ok => |days| {
                    const expected = want orelse return error.SqlContractFailed;
                    try check(days == T.dateOf(expected[0], expected[1], expected[2]));
                },
                .failed => try check(want == null),
            }
        }
    }
    const mdy: D.Context = .{ .zone = &zone };
    try check(D.dateIn("1999-13-01", &mdy).failed == .field_hint);
    try check(D.dateIn("1997-02-29", &mdy).failed == .field);
    try check(D.dateIn("5874898-01-01", &mdy).failed == .range);
    try check(D.dateIn("garbage", &mdy).failed == .syntax);
    try check(D.dateIn("today", &mdy).failed == .clock);
    try check(D.dateIn("epoch", &mdy).ok == -10957 and D.dateIn("-infinity", &mdy).ok == T.date_no_begin);
    // Timestamps with zones: abbreviations, numeric zones, ISO "T".
    const at = struct {
        fn stampOf(y: i64, mo: i64, d: i64, h: i64, mi: i64, s: i64) i64 {
            return (T.dateOf(y, mo, d) * 86400 + h * 3600 + mi * 60 + s) * 1000000;
        }
    }.stampOf;
    try check(D.timestampIn("Mon Feb 10 17:32:01 1997 PST", true, &mdy).ok == at(1997, 2, 11, 1, 32, 1));
    try check(D.timestampIn("1997-06-10 18:32:01 PDT", true, &mdy).ok == at(1997, 6, 11, 1, 32, 1));
    try check(D.timestampIn("19970210 173201 -0800", true, &mdy).ok == at(1997, 2, 11, 1, 32, 1));
    const ymd: D.Context = .{ .order = .ymd, .zone = &zone };
    try check(D.timestampIn("97FEB10 5:32:01PM UTC", true, &ymd).ok == at(1997, 2, 10, 17, 32, 1));
    try check(D.timestampIn("97FEB10 5:32:01PM UTC", true, &mdy).failed == .syntax);
    try check(D.timestampIn("1997.041 17:32:01 UTC", true, &mdy).ok == at(1997, 2, 10, 17, 32, 1));
    try check(D.timestampIn("2001-09-22T18:19:20", false, &mdy).ok == at(2001, 9, 22, 18, 19, 20));
    try check(D.timestampIn("Feb 16 17:32:01 0097 BC", false, &mdy).ok == at(-96, 2, 16, 17, 32, 1));
    try check(D.timestampIn("Mon Feb 10 17:32:01.5 1997", false, &mdy).ok == at(1997, 2, 10, 17, 32, 1) + 500000);
    // The session zone (EST5EDT) resolves a zoneless local time.
    try check(D.timestampIn("2000-07-01 00:00", true, &mdy).ok == at(2000, 7, 1, 4, 0, 0));
    try check(D.timestampIn("1997-02-10 17:32:01 +16:00", true, &mdy).failed == .displacement);
    try check(D.timestampIn("294277-01-01", false, &mdy).failed == .range);
    try check(D.timestampIn("Feb 10 17:32:01 1997 Mars/Base", true, &mdy).failed == .zone);
    // Times: AM/PM, zones, allballs.
    const time = D.timeIn("04:05:06 PM PST", true, &mdy).ok;
    try check(time.us == ((16 * 60 + 5) * 60 + 6) * 1000000 and time.zone == 8 * 3600);
    try check(D.timeIn("allballs", true, &mdy).ok.us == 0);
    try check(D.timeIn("040506.789-08", true, &mdy).ok.us == ((4 * 60 + 5) * 60 + 6) * 1000000 + 789000);
    try check(D.timeIn("25:00:00", true, &mdy).failed == .field);
    // A zone name is tried as the input spelled it, then lower-cased
    // (a resolver without a case-insensitive index).
    const exact = struct {
        fn lookup(context: ?*anyopaque, name: []const u8, out: *T.Zone) sql.Error!void {
            if (!std.mem.eql(u8, name, "America/New_York")) return error.InvalidParameterValue;
            out.* = @as(*const T.Zone, @ptrCast(@alignCast(context.?))).*;
        }
    };
    const named_ctx: D.Context = .{ .zone = &utc, .resolver = .{ .context = @ptrCast(@constCast(&eastern)), .lookup = &exact.lookup } };
    try check(D.timestampIn("2000-07-01 00:00 America/New_York", true, &named_ctx).ok == at(2000, 7, 1, 4, 0, 0));
    try check(D.timestampIn("2000-07-01 00:00 america/new_york", true, &named_ctx).failed == .zone);
    var rejected: [64]u8 = undefined;
    try same(D.rejectedZone("2000-07-01 00:00 America/Nowhere", &named_ctx, &rejected), "america/nowhere");
    // IntervalStyle: sql_standard's leading sign covers every field
    // unless another field is signed; infinity in every style.
    const sql_std = try T.parseIntervalStyled("-1 day 23 hours 45 min 12.34 sec", -1, .sql_standard);
    try check(sql_std.months == 0 and sql_std.days == -1 and sql_std.us == -((23 * 60 + 45) * 60 * 1000000 + 12340000));
    try same(T.formatIntervalStyle(sql_std, .sql_standard, &buffer), "-1 23:45:12.34");
    const mixed = try T.parseIntervalStyled("-1 year 2 months 1 day 23 hours 45 min +12.34 sec", -1, .sql_standard);
    try same(T.formatIntervalStyle(mixed, .sql_standard, &buffer), "-0-10 +1 +23:45:12.34");
    const pg_style = try T.parseIntervalStyled("-1 day 23 hours", -1, .postgres);
    try check(pg_style.days == -1 and pg_style.us == 23 * 3600 * 1000000);
    try same(T.formatIntervalStyle(try T.parseIntervalStyled("-23 hours 45 min 12.34 sec", -1, .sql_standard), .sql_standard, &buffer), "-23:45:12.34");
    try same(T.formatIntervalStyle(T.interval_no_end, .postgres_verbose, &buffer), "infinity");
    try same(T.formatIntervalStyle(T.interval_no_begin, .sql_standard, &buffer), "-infinity");
    try same(T.formatIntervalStyle(T.interval_no_end, .iso_8601, &buffer), "infinity");
}

pub fn main(init: std.process.Init) !void {
    if (comptime @import("builtin").os.tag == .windows) {
        if (std.mem.indexOf(u16, init.minimal.args.vector, std.unicode.utf8ToUtf16LeStringLiteral("--prove-failure")) != null)
            try check(false);
    } else {
        var args = std.process.Args.Iterator.init(init.minimal.args);
        _ = args.next();
        if (args.next()) |mode| {
            if (std.mem.eql(u8, mode, "--prove-failure")) try check(false) else return error.UnknownArgument;
        }
    }
    try crud();
    try nullAndPredicates();
    try constraintsAndAtomicity();
    try malformedDoesNotMutate();
    try namesAndTypeErrors();
    try capacityAndReuse();
    try compositeKeyOnReusedSlot();
    try lexerAndOwnership();
    try integerBounds();
    try parserAndSortEdges();
    try deterministicFuzz();
    try snapshots();
    try nullOrdering();
    try postgresIntegers();
    try commitBoundary();
    try preparsedStatements();
    try detachedCatalogHooks();
    try workspaceReuseAfterRefusal();
    try dateStyles();
    var buffer: [256]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql\",\"pass\":true,\"cases\":{d},\"assertions\":{d},\"statements\":{d},\"fuzz_inputs\":{d},\"database_bytes\":{d}}}\n", .{ cases, assertions, statements, fuzz_inputs, @sizeOf(DB) });
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
