//! Messages of the read path (planner lane; docs/SQL_CAPACITY.md, "What a
//! refusal says"): a statement that fails on a detached read context tells
//! the client exactly what it tells on the database path. A read cannot
//! write the database's report, so its context has one of the same size:
//! the binder and the evaluator describe their errors there, and db_store
//! hands the protocol that description for a detached statement.
//!
//! Each statement of the list fails three ways: through the database,
//! through a read context, and through a store connection running it
//! detached. The error, the message, DETAIL, HINT, every other field, the
//! position and the SQLSTATE override must be the same bytes. A read that
//! succeeds leaves no description behind.
const std = @import("std");
const sql = @import("sql");
const stores = @import("db_store");

const config: sql.Config = .{
    .tables = 6,
    .columns = 8,
    .rows_per_table = 64,
    .work_rows = 256,
    .result_rows = 64,
    .text_bytes = 64,
    .relations = 4,
    .subqueries = 8,
    .message_bytes = 160,
};
const DB = sql.Database(config);
const Store = stores.Store(DB);
const Report = sql.messages.Report;
const Field = sql.messages.Field;
/// Every field of a report.
const fields = [_]Field{ .message, .detail, .hint, .context, .schema, .table, .column, .datatype, .constraint, .internal_query };

var store: Store = .{};
const db = &store.database;
var r: DB.Result = .{};
var context: DB.ReadContext = .{};
var read: DB.Result = .{};
var checks: usize = 0;
var verbose = false;

fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("read messages assertion {d} failed\n", .{checks});
        return error.ReadMessagesContractFailed;
    }
}

/// Everything a client is told about one failure.
const Seen = struct {
    err: anyerror = error.Unexpected,
    described: bool = false,
    position: u32 = 0,
    state: [5]u8 = "     ".*,
    lens: [fields.len]usize = @splat(0),
    bytes: [fields.len][config.message_bytes]u8 = undefined,

    fn of(err: anyerror, report: ?*const Report) Seen {
        var seen: Seen = .{ .err = err };
        const found = report orelse return seen;
        seen.described = true;
        seen.position = found.position;
        if (found.sqlstate()) |state| seen.state = state[0..5].*;
        for (fields, 0..) |field, index| {
            const value = found.text(field);
            seen.lens[index] = value.len;
            @memcpy(seen.bytes[index][0..value.len], value);
        }
        return seen;
    }

    fn text(self: *const Seen, field: Field) []const u8 {
        for (fields, 0..) |candidate, index| if (candidate == field) return self.bytes[index][0..self.lens[index]];
        return "";
    }

    fn same(a: *const Seen, b: *const Seen) bool {
        if (a.err != b.err or a.described != b.described or a.position != b.position or !std.mem.eql(u8, &a.state, &b.state)) return false;
        for (a.lens, b.lens, 0..) |left, right, index| {
            if (left != right or !std.mem.eql(u8, a.bytes[index][0..left], b.bytes[index][0..right])) return false;
        }
        return true;
    }

    fn show(self: *const Seen, path: []const u8) void {
        std.debug.print("  {s}: {s}{s} at {d} [{s}]\n", .{ path, @errorName(self.err), if (self.described) "" else " (not described)", self.position, self.state });
        for (fields, 0..) |field, index| {
            if (self.lens[index] != 0) std.debug.print("    {s}: {s}\n", .{ @tagName(field), self.bytes[index][0..self.lens[index]] });
        }
    }
};

const snapshot = struct {
    fn now() DB.Snapshot {
        return .{ .csn = db.csn };
    }
};

var through_database: Seen = .{};
var through_context: Seen = .{};
var through_store: Seen = .{};

/// `source` fails with `expected` on all three paths, described the same,
/// and the description holds `needle`. An empty needle: the engine writes
/// no description for this error on the database path (the protocol's
/// fixed text for the condition applies), and none on a read either.
fn fails(source: []const u8, expected: anyerror, needle: []const u8) !void {
    if (db.execute(source, &r)) |_| {
        std.debug.print("ran, but {s} was expected: {s}\n", .{ @errorName(expected), source });
        return error.ReadMessagesContractFailed;
    } else |err| through_database = Seen.of(err, db.errorReport(err));
    if (context.execute(db, source, snapshot.now(), &read)) |_| {
        std.debug.print("ran on the read context, but {s} was expected: {s}\n", .{ @errorName(expected), source });
        return error.ReadMessagesContractFailed;
    } else |err| through_context = Seen.of(err, context.errorReport(err));
    // As the detached scheduler does: prepare, then the protocol's execute
    // on a connection that holds the context.
    var connection: Store.Connection = .{ .store = &store, .id = 7, .read_context = &context };
    context.prepare(db, source, snapshot.now()) catch {};
    if (connection.execute(source, &read)) |_| {
        std.debug.print("ran through the store, but {s} was expected: {s}\n", .{ @errorName(expected), source });
        return error.ReadMessagesContractFailed;
    } else |err| through_store = Seen.of(err, connection.errorReport(err));
    connection.read_context = null;
    const ok = through_database.err == expected and through_database.described == (needle.len != 0) and
        std.mem.indexOf(u8, through_database.text(.message), needle) != null and
        through_database.same(&through_context) and through_database.same(&through_store);
    if (verbose or !ok) {
        std.debug.print("{s}\n", .{source});
        through_database.show("database");
        if (!through_database.same(&through_context)) through_context.show("read context");
        if (!through_database.same(&through_store)) through_store.show("store");
    }
    try check(ok);
}

fn run(source: []const u8) !void {
    db.execute(source, &r) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn setup() !void {
    try run("CREATE TABLE t (id int PRIMARY KEY, a int, b int, s text)");
    try run("INSERT INTO t VALUES (1, 4, 0, 'abc'), (2, 5, 2, '12'), (3, 6, 3, 'true')");
    try run("CREATE TABLE u (id int PRIMARY KEY, a int, label text)");
    try run("INSERT INTO u VALUES (1, 4, 'one'), (2, 5, 'two')");
    try run("CREATE DOMAIN posint AS int CHECK (VALUE > 5)");
}

fn bindTime() !void {
    // Names, with the position of the name.
    try fails("SELECT nope FROM t", error.ColumnNotFound, "column \"nope\" does not exist");
    try check(through_context.position == 8);
    try fails("SELECT t.nope FROM t", error.ColumnNotFound, "column t.nope does not exist");
    try fails("SELECT x.id FROM t", error.TableNotFound, "missing FROM-clause entry for table \"x\"");
    try fails("SELECT * FROM nowhere", error.TableNotFound, "relation \"nowhere\" does not exist");
    try check(through_context.position == 15);
    try fails("SELECT id FROM t, u", error.AmbiguousColumn, "column reference \"id\" is ambiguous");
    // Functions and operators, with their hints.
    try fails("SELECT nofunc(a) FROM t", error.UndefinedFunction, "function nofunc(integer) does not exist");
    try check(std.mem.indexOf(u8, through_context.text(.hint), "No function matches the given name and argument types") != null);
    try fails("SELECT length(a) FROM t", error.UndefinedFunction, "function length(integer) does not exist");
    try fails("SELECT a + s FROM t", error.UndefinedFunction, "operator does not exist: integer + text");
    try check(std.mem.indexOf(u8, through_store.text(.hint), "No operator matches the given name and argument types") != null);
    try fails("SELECT sum(s) FROM t", error.UndefinedFunction, "function sum(text) does not exist");
    try fails("SELECT max(a, b) FROM t", error.UndefinedFunction, "function max(unknown, unknown) does not exist");
    try fails("SELECT string_agg(s, ',' ORDER BY nope) FROM t", error.ColumnNotFound, "column \"nope\" does not exist");
    try check(through_store.position == 35);
    try fails("SELECT a FROM t JOIN u ON t.id = u.id", error.AmbiguousColumn, "column reference \"a\" is ambiguous");
    try fails("SELECT * FROM t AS x (p, q, r, v, w)", error.InvalidColumnReference, "table \"x\" has 4 columns available but 5 columns specified");
    try fails("SELECT * FROM (SELECT 1) AS q (a, b)", error.InvalidColumnReference, "table \"q\" has 1 columns available but 2 columns specified");
    // A literal that is not of its type: the input is quoted, at its
    // position.
    try fails("SELECT id FROM t WHERE a = 'x'", error.InvalidTextRepresentation, "invalid input syntax for type integer: \"x\"");
    try check(through_store.position == 28);
    try fails("SELECT 'abc'::int", error.InvalidTextRepresentation, "invalid input syntax for type integer: \"abc\"");
    try fails("SELECT 'x'::boolean", error.InvalidTextRepresentation, "invalid input syntax for type boolean: \"x\"");
    try fails("SELECT interval 'abc'", error.InvalidDatetimeFormat, "invalid input syntax for type interval: \"abc\"");
    try check(through_context.position == 17);
    try fails("SELECT '2024-13-45'::date", error.DatetimeFieldOverflow, "date/time field value out of range: \"2024-13-45\"");
    try fails("SELECT '1e400'::float8", error.NumericValueOutOfRange, "\"1e400\" is out of range for type double precision");
    // Syntax, with the position of the token.
    try fails("SELECT a FROM t WHERE", error.Syntax, "syntax error at end of input");
    try fails("SELECT a FROM FROM t", error.Syntax, "syntax error at or near \"FROM\"");
    try check(through_context.position == 15);
    try fails("SELECT 'abc FROM t", error.Syntax, "unterminated quoted string at or near \"'abc FROM t\"");
    // Errors the engine leaves to the protocol's fixed text: none is
    // described on a read either.
    try fails("SELECT a FROM t ORDER BY 5", error.InvalidColumnReference, "");
    try fails("SELECT 1::nosuchtype", error.UndefinedObject, "");
    try fails("SELECT CASE WHEN a THEN 1 END FROM t", error.TypeMismatch, "");
    try fails("SELECT a FROM t UNION SELECT s FROM t", error.TypeMismatch, "");
    try fails("SELECT a, b FROM t GROUP BY a", error.GroupingError, "");
    try fails("SELECT id FROM t WHERE count(*) > 1", error.GroupingError, "");
}

fn runTime() !void {
    // Data errors the evaluator describes.
    try fails("SELECT (a + 40000)::int2 FROM t", error.NumericValueOutOfRange, "smallint out of range");
    try fails("SELECT sqrt(a - 10) FROM t", error.InvalidArgumentForPowerFunction, "cannot take square root of a negative number");
    try fails("SELECT ln(a - 10) FROM t", error.InvalidArgumentForLogarithm, "cannot take logarithm of a negative number");
    try fails("SELECT power(a - 4, -1) FROM t", error.InvalidArgumentForPowerFunction, "zero raised to a negative power is undefined");
    // Data errors it leaves to the protocol's fixed text.
    try fails("SELECT a / b FROM t", error.DivisionByZero, "");
    try fails("SELECT a * 2147483647 * 2147483647 * 2147483647 FROM t", error.IntegerOverflow, "");
    try fails("SELECT s::int FROM t", error.InvalidTextRepresentation, "");
    try fails("SELECT s::boolean FROM t", error.InvalidTextRepresentation, "");
    try fails("SELECT s::date FROM t", error.InvalidDatetimeFormat, "");
    try fails("SELECT s::numeric FROM t", error.InvalidTextRepresentation, "");
    try fails("SELECT s::jsonb FROM t", error.InvalidTextRepresentation, "");
    try fails("SELECT (SELECT id FROM u) FROM t", error.CardinalityViolation, "");
    try fails("SELECT substring(s FROM 1 FOR b - 5) FROM t", error.SubstringError, "");
    // A capacity refusal among them: the same mechanism, the same words.
    try fails("SELECT x.id FROM t x, t y, t z, u, u v", error.StatementTooComplex, "more than 4 FROM items (the relations limit, a build option)");
}

/// A domain's constraints are checked through the serialized engine hook,
/// so a read context does not run a statement that casts to one: it
/// answers UnsupportedStatement, the scheduler's signal to run the
/// statement on the database path, where the violation is described. The
/// one message of the list that a read cannot raise itself.
fn notOnARead() !void {
    const source = "SELECT a::posint FROM t";
    if (db.execute(source, &r)) |_| try check(false) else |err| {
        try check(err == error.CheckViolation);
        try check(std.mem.indexOf(u8, db.errorReport(err).?.text(.message), "value for domain posint violates check constraint") != null);
    }
    if (context.execute(db, source, snapshot.now(), &read)) |_| try check(false) else |err| {
        try check(err == error.UnsupportedStatement and context.errorReport(err) == null);
    }
}

fn nothingLeft() !void {
    // A read that succeeds leaves no description: not of the failure
    // before it, on either entry.
    try fails("SELECT sqrt(a - 10) FROM t", error.InvalidArgumentForPowerFunction, "cannot take square root of a negative number");
    try context.execute(db, "SELECT count(*) FROM t", snapshot.now(), &read);
    try check(read.rows[0].cells[0].integer == 3 and !context.messages.active and context.errorReport(error.InvalidArgumentForPowerFunction) == null);
    var connection: Store.Connection = .{ .store = &store, .id = 7, .read_context = &context };
    defer connection.read_context = null;
    try fails("SELECT nope FROM t", error.ColumnNotFound, "column \"nope\" does not exist");
    connection.read_context = &context;
    try context.prepare(db, "SELECT a FROM t WHERE id = 2", snapshot.now());
    try connection.execute("SELECT a FROM t WHERE id = 2", &read);
    try check(read.rows[0].cells[0].integer == 5 and !context.messages.active and context.errorReport(error.ColumnNotFound) == null);
    // A message longer than the report's storage (message_bytes, 160
    // here) is cut at the same byte on every path: the two reports are the
    // same size.
    try fails("SELECT count(*) FROM t GROUP BY a, b, id, s, a + 1, a + 2, a + 3, a + 4, a + 5", error.ColumnCapacity, "more than 8 entries (the columns limit, a build option)");
    try check(through_database.text(.message).len == config.message_bytes and through_context.text(.message).len == config.message_bytes);
}

pub fn main(init: std.process.Init) !void {
    verbose = @import("builtin").os.tag != .windows and init.minimal.args.vector.len > 1;
    try setup();
    try bindTime();
    try runTime();
    try notOnARead();
    try nothingLeft();
    std.debug.print("{{\"suite\":\"sql-read-messages\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
}
