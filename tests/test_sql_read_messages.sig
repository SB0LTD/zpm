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
//!
//! A read context serves one statement after another, of any connection
//! its worker is given, and not every statement starts with a prepare: a
//! retained key plan is installed, run or viewed without one, a bound plan
//! can be run or described again, and a protocol frame may run no statement
//! on the context at all. `contextStarts` and `storeStarts` go through
//! every such entry after a statement that failed with a description: the
//! entry leaves no description when it succeeds, only its own when it
//! fails, and no refusal on record in the workspace; and a store
//! connection never hands the protocol an earlier statement's text, from
//! the context's report or from the database's.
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
    try run("CREATE TABLE k (id smallint PRIMARY KEY, v int)");
    try run("INSERT INTO k VALUES (1, 10), (2, 20)");
    try run("CREATE TABLE w (id int PRIMARY KEY)");
    try run("INSERT INTO w SELECT i FROM generate_series(1, 64) i");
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
    // A whole-row argument keeps its row type in the report (rowtypes.sql
    // text(fullname), PostgreSQL 18.7).
    try fails("SELECT text(t) FROM t", error.UndefinedFunction, "function text(t) does not exist");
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
    // Grouping errors parse_agg.c describes (check_ungrouped_columns,
    // check_agglevels_and_constraints).
    try fails("SELECT a, b FROM t GROUP BY a", error.GroupingError, "column \"t.b\" must appear in the GROUP BY clause or be used in an aggregate function");
    try fails("SELECT id FROM t WHERE count(*) > 1", error.GroupingError, "aggregate functions are not allowed in WHERE");
}

fn runTime() !void {
    // Data errors the evaluator describes.
    try fails("SELECT (a + 40000)::int2 FROM t", error.NumericValueOutOfRange, "smallint out of range");
    try fails("SELECT sqrt(a - 10) FROM t", error.InvalidArgumentForPowerFunction, "cannot take square root of a negative number");
    try fails("SELECT ln(a - 10) FROM t", error.InvalidArgumentForLogarithm, "cannot take logarithm of a negative number");
    try fails("SELECT power(a - 4, -1) FROM t", error.InvalidArgumentForPowerFunction, "zero raised to a negative power is undefined");
    // Data errors it leaves to the protocol's fixed text.
    try fails("SELECT a / b FROM t", error.DivisionByZero, "");
    try fails("SELECT a * 2147483647 * 2147483647 * 2147483647 FROM t", error.IntegerOverflow, "integer out of range");

    // Text casts describe their input failures (int4in, boolin), every path alike.
    try fails("SELECT s::int FROM t", error.InvalidTextRepresentation, "invalid input syntax for type integer: \"abc\"");
    try fails("SELECT s::boolean FROM t", error.InvalidTextRepresentation, "invalid input syntax for type boolean: \"abc\"");

    // Date input describes its own failures (zpm#435), on every path alike.
    try fails("SELECT s::date FROM t", error.InvalidDatetimeFormat, "invalid input syntax for type date: \"abc\"");
    try fails("SELECT s::numeric FROM t", error.InvalidTextRepresentation, "");
    try fails("SELECT s::jsonb FROM t", error.InvalidTextRepresentation, "invalid input syntax for type json");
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
    try check(read.row(0)[0].integer == 3 and !context.messages.active and context.errorReport(error.InvalidArgumentForPowerFunction) == null);
    var connection: Store.Connection = .{ .store = &store, .id = 7, .read_context = &context };
    defer connection.read_context = null;
    try fails("SELECT nope FROM t", error.ColumnNotFound, "column \"nope\" does not exist");
    connection.read_context = &context;
    try context.prepare(db, "SELECT a FROM t WHERE id = 2", snapshot.now());
    try connection.execute("SELECT a FROM t WHERE id = 2", &read);
    try check(read.row(0)[0].integer == 5 and !context.messages.active and context.errorReport(error.ColumnNotFound) == null);
    // A message longer than the report's storage (message_bytes, 160
    // here) is cut at the same byte on every path: the two reports are the
    // same size.
    try fails("SELECT * FROM (VALUES (1, 2, 3, 4, 5, 6, 7, 8, 9)) v", error.ColumnCapacity, "more than 8 entries (the columns limit, a build option)");
    try check(through_database.text(.message).len == config.message_bytes and through_context.text(.message).len == config.message_bytes);
}

/// A key lookup the context retains a plan for, by a smallint key: a key
/// outside the column's range fails the lookup with the error
/// `out_of_range` fails with, which the evaluator describes ("smallint out
/// of range") and the lookup does not.
const key_lookup = "SELECT v FROM k WHERE id = $1";
const out_of_range = "SELECT (a + 40000)::int2 FROM t";
/// 4,096 rows to order in a workspace of 256.
const too_wide = "SELECT x.id FROM w x, w y ORDER BY 1";
const counted = "SELECT count(*) FROM w WHERE id > 0";
var view_output: [256]u8 = undefined;

/// The statement before: it failed on the context with a description.
fn leaveDescribed() !void {
    if (context.execute(db, out_of_range, snapshot.now(), &read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == error.NumericValueOutOfRange and context.messages.active and context.errorReport(err) != null);
    }
}

/// The statement before: refused for the workspace, described, with the
/// refusal on record there.
fn leaveRefusal() !void {
    if (context.execute(db, too_wide, snapshot.now(), &read)) |_| return error.ReadMessagesContractFailed else |err| {
        const work = &context.workspace.query;
        try check(err == error.WorkspaceCapacity and context.errorReport(err) != null and (work.limit != .none or work.holding != .none));
    }
}

/// Nothing of an earlier statement is left on the context: no description
/// of any error and no refusal on record.
fn nothingOfBefore() bool {
    const work = &context.workspace.query;
    return !context.messages.active and work.limit == .none and work.holding == .none;
}

/// What the scheduler leaves on a worker's context when a request ends: no
/// plan and no source (they belong to the request). The report stays until
/// the next statement or frame starts.
fn endRequest() void {
    context.prepared = null;
    context.preparation_error = null;
    context.database = null;
    context.source = &.{};
}

/// The bound plan runs into a work limit of `units`: described with that
/// number, whatever an earlier run of the plan was told.
fn workLimited(units: u64) !void {
    var limited: DB.ExecutionControl = .{};
    limited.reset(units);
    context.session.control = &limited;
    defer context.session.control = null;
    if (context.run(&read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == error.QueryWorkLimit);
        const report = context.errorReport(err) orelse return error.ReadMessagesContractFailed;
        var wanted: [48]u8 = undefined;
        const needle = try std.fmt.bufPrint(&wanted, "the query work limit of {d} units", .{units});
        if (std.mem.indexOf(u8, report.text(.message), needle) == null) std.debug.print("work limit {d}: {s}\n", .{ units, report.text(.message) });
        try check(std.mem.indexOf(u8, report.text(.message), needle) != null);
    }
}

/// Every entry of a read context through which a statement starts.
fn contextStarts() !void {
    const inside: DB.Cell = .{ .integer = 2 };
    const beyond: DB.Cell = .{ .integer = 40000 };
    var scratch: DB.Cell = undefined;

    // prepare and run, and a Describe that binds (prepareMode).
    try leaveRefusal();
    try context.execute(db, counted, snapshot.now(), &read);
    try check(read.row(0)[0].integer == 64 and nothingOfBefore());
    try leaveRefusal();
    try context.describe(db, counted, snapshot.now(), &read);
    try check(read.column_count == 1 and nothingOfBefore());

    // A bound plan run again without another prepare: each run is told
    // its own limit, and one that succeeds leaves nothing.
    try context.prepare(db, counted, snapshot.now());
    try workLimited(1);
    try workLimited(2);
    try context.run(&read);
    try check(read.row(0)[0].integer == 64 and nothingOfBefore());
    // A Describe served from the bound plan after a run of it failed.
    try workLimited(1);
    try context.describeResult(&read);
    try check(read.column_count == 1 and nothingOfBefore());
    // The same text again at the same snapshot: the retained plan is
    // installed without parsing or binding (prepareMode, reuseRetained).
    try workLimited(1);
    const reuses = context.plan_reuses;
    try context.prepare(db, counted, snapshot.now());
    try check(context.plan_reuses == reuses + 1 and nothingOfBefore());
    try context.run(&read);
    try check(read.row(0)[0].integer == 64 and nothingOfBefore());

    // A key lookup: bound once (preparePrimaryKey through prepareMode) ...
    try leaveRefusal();
    try check(try context.preparePrimaryKey(db, key_lookup, snapshot.now(), .smallint));
    try check(nothingOfBefore());
    // ... and afterwards installed from the retained plans, with no
    // prepare at all, then run.
    try leaveRefusal();
    const hits = context.primary_key_cache_hits;
    try check(try context.preparePrimaryKey(db, key_lookup, snapshot.now(), .smallint));
    try check(context.primary_key_cache_hits == hits + 1 and nothingOfBefore());
    try check(try context.runPrimaryKey(db, snapshot.now(), &inside, &read));
    try check(read.row_count == 1 and read.row(0)[0].integer == 20 and nothingOfBefore());
    // A key outside the column's range fails with the error the statement
    // before was described for: this failure has no description.
    try leaveDescribed();
    try check(try context.preparePrimaryKey(db, key_lookup, snapshot.now(), .smallint));
    try check(nothingOfBefore());
    if (context.runPrimaryKey(db, snapshot.now(), &beyond, &read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == error.NumericValueOutOfRange and context.errorReport(err) == null and nothingOfBefore());
    }
    endRequest();

    // The retained plan run without installing it (the fused exchange's
    // result path).
    try leaveDescribed();
    endRequest();
    if (context.runCachedPrimaryKey(db, key_lookup, snapshot.now(), .smallint, &beyond, &read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == error.NumericValueOutOfRange and context.errorReport(err) == null and nothingOfBefore());
    }
    try leaveRefusal();
    endRequest();
    try check(try context.runCachedPrimaryKey(db, key_lookup, snapshot.now(), .smallint, &inside, &read));
    try check(read.row_count == 1 and read.row(0)[0].integer == 20 and nothingOfBefore());

    // The retained plan viewed in place (the fused exchange's direct path).
    try leaveDescribed();
    endRequest();
    if (context.cachedPrimaryKeyView(db, key_lookup, snapshot.now(), .smallint, &beyond, &view_output)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == error.NumericValueOutOfRange and context.errorReport(err) == null and nothingOfBefore());
    }
    try leaveRefusal();
    endRequest();
    const view = (try context.cachedPrimaryKeyView(db, key_lookup, snapshot.now(), .smallint, &inside, &view_output)) orelse return error.ReadMessagesContractFailed;
    try check(view.version != null and view.cell(0, &scratch).integer == 20 and nothingOfBefore());
}

/// The same through a store connection, as the protocol drives it: what
/// `errorReport` hands out for the connection's statement.
fn storeStarts() !void {
    var connection: Store.Connection = .{ .store = &store, .id = 7, .read_context = &context };
    defer connection.read_context = null;
    const stale = error.NumericValueOutOfRange;

    // A frame that runs no statement on the context (Parse, Bind, Close,
    // Sync): the worker's context still holds what it described for the
    // statement before, perhaps another connection's. The frame's own
    // error, of the same kind, is not worded with it.
    try leaveDescribed();
    endRequest();
    connection.clearMessages();
    try check(connection.errorReport(stale) == null and !context.messages.active);
    // The statement the caller bound for the frame keeps its description
    // through the frame's start.
    context.prepare(db, "SELECT nope FROM t", snapshot.now()) catch {};
    connection.clearMessages();
    if (connection.execute("SELECT nope FROM t", &read)) |_| return error.ReadMessagesContractFailed else |err| {
        const report = connection.errorReport(err) orelse return error.ReadMessagesContractFailed;
        try check(err == error.ColumnNotFound and std.mem.indexOf(u8, report.text(.message), "column \"nope\" does not exist") != null);
    }
    endRequest();

    // The fused key read starts with no frame, so nothing cleared the
    // database's report for it, and a read never writes that report: here
    // it describes a statement the database ran before, and the context
    // one the worker ran before, both with the error the key read fails
    // with. Neither text is the key read's.
    if (db.execute(out_of_range, &r)) |_| return error.ReadMessagesContractFailed else |err| try check(err == stale and db.errorReport(err) != null);
    try check(try context.preparePrimaryKey(db, key_lookup, snapshot.now(), .smallint));
    try leaveDescribed();
    endRequest();
    connection.running_statement = true;
    if (connection.executeCachedDetachedPrimaryKey(key_lookup, 21, 40000, &read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == stale and connection.errorReport(err) == null);
    }
    try leaveDescribed();
    endRequest();
    if (connection.viewCachedDetachedPrimaryKey(key_lookup, 21, 40000, &view_output)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == stale and connection.errorReport(err) == null);
    }
    // The database's report is shared by every worker: the read left it.
    try check(db.errorReport(stale) != null);
    try leaveDescribed();
    endRequest();
    try check(try connection.executeCachedDetachedPrimaryKey(key_lookup, 21, 2, &read));
    try check(read.row_count == 1 and read.row(0)[0].integer == 20 and connection.errorReport(stale) == null);
    try leaveDescribed();
    endRequest();
    const view = (try connection.viewCachedDetachedPrimaryKey(key_lookup, 21, 2, &view_output)) orelse return error.ReadMessagesContractFailed;
    try check(view.version != null and connection.errorReport(stale) == null);

    // The key lookup inside a frame (Execute of a portal whose plan the
    // caller installed): the frame's start leaves the database's report
    // (it is the writer section's), and the read does not borrow it.
    try leaveDescribed();
    endRequest();
    try check(try context.preparePrimaryKey(db, key_lookup, snapshot.now(), .smallint));
    connection.clearMessages();
    try check(db.errorReport(stale) != null and connection.errorReport(stale) == null);
    if (connection.executeDetachedPrimaryKey(key_lookup, 21, 40000, "SELECT v FROM k WHERE id = 40000", &read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == stale and connection.errorReport(err) == null);
    }
    try check(try connection.executeDetachedPrimaryKey(key_lookup, 21, 2, "SELECT v FROM k WHERE id = 2", &read));
    try check(read.row_count == 1 and read.row(0)[0].integer == 20 and connection.errorReport(stale) == null);
    endRequest();
    connection.running_statement = false;

    // A Describe of the statement the caller bound for the frame is served
    // from that plan.
    try leaveRefusal();
    endRequest();
    try context.prepare(db, counted, snapshot.now());
    connection.clearMessages();
    try connection.describe(counted, &read);
    try check(read.column_count == 1 and connection.errorReport(error.WorkspaceCapacity) == null and nothingOfBefore());
    endRequest();
}

/// A cancel request is consumed by the poll that sees it.
var cancel_pending = false;
fn cancelOnce(_: ?*anyopaque) DB.SqlError!void {
    if (cancel_pending) {
        cancel_pending = false;
        return error.QueryCanceled;
    }
}

/// A cancel pending when a statement starts ends that statement, whichever
/// way it is prepared: bound now, or installed from the plan the context
/// retained. The poll consumes the request, so a second prepare of the same
/// request would find none and run the statement; the preparation error
/// makes the run return the cancel instead.
fn canceledAtPrepare() !void {
    var connection: Store.Connection = .{ .store = &store, .id = 7, .read_context = &context };
    defer connection.read_context = null;
    var control: DB.ExecutionControl = .{ .poll = cancelOnce };
    defer context.session.control = null;
    const fresh = "SELECT count(*) FROM w WHERE id > 1";
    for ([_][]const u8{ counted, fresh }, 0..) |source, round| {
        if (round == 0) {
            // Bound, run and retained by an earlier request.
            try context.execute(db, source, snapshot.now(), &read);
            try check(read.row(0)[0].integer == 64);
        }
        endRequest();
        const reuses = context.plan_reuses;
        control.reset(0);
        context.session.control = &control;
        cancel_pending = true;
        // As the detached scheduler does: prepare, then the protocol's
        // execute on the connection that holds the context.
        const prepared = context.prepare(db, source, snapshot.now());
        read.row_count = 99;
        if (connection.execute(source, &read)) |_| {
            std.debug.print("ran after a consumed cancel: {s}\n", .{source});
            try check(false);
        } else |err| try check(err == error.QueryCanceled);
        try check(!cancel_pending and read.row_count == 99 and context.plan_reuses == reuses);
        if (round == 0) {
            // The retained path: the prepare itself met the cancel.
            if (prepared) |_| try check(false) else |err| try check(err == error.QueryCanceled);
        }
        context.session.control = null;
        endRequest();
        // The next request runs it.
        try context.execute(db, source, snapshot.now(), &read);
        try check(read.row(0)[0].integer == (if (round == 0) @as(i64, 64) else 63));
    }
}

/// The poll of a read lane's scheduler: it keeps the lane's statement timer
/// and cancel flag, and tells the store what ended the statement.
var ending: Store.Connection.DetachedEnding = .statement_timeout;
var ending_at: usize = 0;
var ending_polls: usize = 0;
fn endingPoll(_: ?*anyopaque) DB.SqlError!void {
    ending_polls += 1;
    if (ending_polls >= ending_at) return Store.Connection.detachedEnding(&context, ending);
}

/// A detached statement ended by its timer or by a cancel request tells the
/// client what the exclusive lane tells it (tests/test_db_store.sig pins
/// the same two texts there), from the context's own report; a gone peer
/// gets no text. The poll may end the statement while it is prepared or
/// while it runs.
fn detachedEndings() !void {
    var connection: Store.Connection = .{ .store = &store, .id = 7, .read_context = &context };
    defer connection.read_context = null;
    var control: DB.ExecutionControl = .{ .poll = endingPoll, .poll_interval = 1 };
    defer context.session.control = null;
    const cases = [_]struct { cause: Store.Connection.DetachedEnding, text: []const u8 }{
        .{ .cause = .statement_timeout, .text = "canceling statement due to statement timeout" },
        .{ .cause = .cancel_request, .text = "canceling statement due to user request" },
        .{ .cause = .peer_gone, .text = "" },
    };
    for (cases) |case| {
        // At the first poll (while the statement is prepared: the plan is
        // retained, so that is the retained path's checkpoint) and at a
        // later one (while it runs).
        for ([_]usize{ 1, 3 }) |at| {
            try leaveDescribed();
            endRequest();
            try context.execute(db, counted, snapshot.now(), &read);
            endRequest();
            control.reset(0);
            context.session.control = &control;
            ending = case.cause;
            ending_at = at;
            ending_polls = 0;
            context.prepare(db, counted, snapshot.now()) catch {};
            connection.clearMessages();
            if (connection.execute(counted, &read)) |_| {
                std.debug.print("ran to its end: {s} at poll {d}, {d} polls\n", .{ @tagName(case.cause), at, ending_polls });
                try check(false);
            } else |err| {
                try check(err == error.QueryCanceled and ending_polls == at);
                const told = if (connection.errorReport(err)) |report| report.text(.message) else "";
                if (!std.mem.eql(u8, told, case.text)) std.debug.print("{s} at poll {d}: {s}\n", .{ @tagName(case.cause), at, told });
                try check(std.mem.eql(u8, told, case.text));
                try check((connection.errorReport(err) != null) == (case.text.len != 0));
            }
            // The database's report is not the read's to write.
            try check(db.errorReport(error.QueryCanceled) == null);
            context.session.control = null;
            endRequest();
        }
    }
    // The statement after it starts clean.
    try context.execute(db, counted, snapshot.now(), &read);
    try check(read.row(0)[0].integer == 64 and nothingOfBefore());
}

/// A statement writer runs beside detached readers (RamSQL phase 1): a
/// connection answering on its read context, under the shared gate, must
/// leave the database's report alone. Here a writer's statement fails
/// with a described input error; before its connection words the
/// ErrorResponse, another connection starts frames and fails reads of the
/// same kind on its context. The writer still gets its own description
/// (message with the value, position), and the reader only its own.
fn writerBesideReader() !void {
    const bad_insert = "INSERT INTO k VALUES (3, '34.5')";
    const bad_read = "SELECT 'zz'::int2";
    var writer: Store.Connection = .{ .store = &store, .id = 8 };
    var reader: Store.Connection = .{ .store = &store, .id = 9, .read_context = &context };
    defer reader.read_context = null;
    writer.clearMessages();
    const written = if (db.execute(bad_insert, &r)) |_| return error.ReadMessagesContractFailed else |err| err;
    try check(written == error.InvalidTextRepresentation);
    const before = writer.errorReport(written) orelse return error.ReadMessagesContractFailed;
    const position = before.position;
    try check(position != 0 and std.mem.indexOf(u8, before.text(.message), "\"34.5\"") != null);
    for (0..3) |_| {
        // Frame starts (Parse, Bind, Execute) and the failing read.
        endRequest();
        reader.clearMessages();
        context.prepare(db, bad_read, snapshot.now()) catch {};
        reader.clearMessages();
        if (reader.execute(bad_read, &read)) |_| return error.ReadMessagesContractFailed else |err| {
            const own = reader.errorReport(err) orelse return error.ReadMessagesContractFailed;
            try check(err == written and std.mem.indexOf(u8, own.text(.message), "\"zz\"") != null);
        }
        // A frame of the reader that runs nothing on its context.
        endRequest();
        reader.clearMessages();
        try check(reader.errorReport(written) == null);
    }
    const after = writer.errorReport(written) orelse return error.ReadMessagesContractFailed;
    try check(after.position == position and std.mem.indexOf(u8, after.text(.message), "\"34.5\"") != null);
    // A session error raised while answering on the read context (a
    // statement over the size limit) is described there, not in the
    // writer's report.
    const long: [stores.max_statement_bytes + 1]u8 = @splat(' ');
    endRequest();
    reader.clearMessages();
    if (reader.execute(&long, &read)) |_| return error.ReadMessagesContractFailed else |err| {
        try check(err == error.ProgramLimitExceeded and reader.errorReport(err) != null and db.errorReport(err) == null);
    }
    try check(writer.errorReport(written) != null);
    endRequest();
}

pub fn main(init: std.process.Init) !void {
    verbose = @import("builtin").os.tag != .windows and init.minimal.args.vector.len > 1;
    try setup();
    try bindTime();
    try runTime();
    try notOnARead();
    try nothingLeft();
    try contextStarts();
    try storeStarts();
    try canceledAtPrepare();
    try detachedEndings();
    try writerBesideReader();
    std.debug.print("{{\"suite\":\"sql-read-messages\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
}
