//! SQL/JSON path functions over values longer than a cell (value-heap
//! lane): with Config.text_bytes = 32 and value memory bound, documents,
//! found items, computed values and results of jsonb_path_query / _array /
//! _first / _exists / _match, @? and @@, JSON_VALUE, JSON_QUERY,
//! JSON_EXISTS and JSON_TABLE live out of line in the statement value
//! region like every other long value. The jsonpath and SQL/JSON batteries
//! of the text-json contract (checked against native PostgreSQL 18.7) run
//! again at this cell size; their few expectations of a 54000 at 512-byte
//! cells are skipped. Specific long-value results were checked against
//! PostgreSQL 18.7 as well.
const std = @import("std");
const sql = @import("sql");
const batteries = @import("sql_text_json_batteries.sig");
const time_batteries = @import("sql_text_json_time_batteries.sig");

const DB = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 32, .integer_bits = 32, .nulls_first_ascending = false, .sequences = 8, .expr_nodes = 1024, .work_rows = 512, .result_rows = 64 });
const Io = DB.Io;

var assertions: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};

var heap_bytes: [4 << 20]u8 align(16) = undefined;
var value_scratch: [4 << 20]u8 align(16) = undefined;
var result_values: [2 << 20]u8 = undefined;
var statement: [256 << 10]u8 = undefined;
var rendered: [1 << 20]u8 = undefined;
var cell_text: [512 << 10]u8 = undefined;

fn check(ok: bool, src: std.builtin.SourceLocation) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("jsonpath-long contract failed at assertion {d} (line {d})\n", .{ assertions, src.line });
        return error.JsonPathLongContractFailed;
    }
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("failed: {s}: {s}\n", .{ source[0..@min(source.len, 300)], @errorName(err) });
        return err;
    };
}

/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render() ![]const u8 {
    var at: usize = 0;
    for (0..result.row_count) |index| {
        if (index != 0) {
            rendered[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                rendered[at] = '|';
                at += 1;
            }
            const cell = &result.row(index)[column];
            const text = if (cell.* == .null_value) "NULL" else try Io.format(cell, false, &db.session, &cell_text);
            @memcpy(rendered[at..][0..text.len], text);
            at += text.len;
        }
    }
    return rendered[0..at];
}

fn rows(source: []const u8, expected: []const u8) !void {
    try exec(source);
    const got = try render();
    if (!std.mem.eql(u8, got, expected)) std.debug.print("{s}\n  got:      {s}\n  expected: {s}\n", .{ source[0..@min(source.len, 300)], got[0..@min(got.len, 400)], expected[0..@min(expected.len, 400)] });
    try check(std.mem.eql(u8, got, expected), @src());
}

fn stateOf(err: anyerror) []const u8 {
    const table = [_][2][]const u8{
        .{ "InvalidRegularExpression", "2201B" }, .{ "InvalidParameterValue", "22023" },     .{ "UnsupportedStatement", "0A000" },
        .{ "UndefinedFunction", "42883" },        .{ "ProgramLimitExceeded", "54000" },      .{ "InvalidTextRepresentation", "22P02" },
        .{ "Syntax", "42601" },                   .{ "UndefinedObject", "42704" },           .{ "TextCapacity", "54000" },
        .{ "StatementTooComplex", "54001" },      .{ "TypeMismatch", "42804" },              .{ "DivisionByZero", "22012" },
        .{ "SqlJsonMemberNotFound", "2203A" },    .{ "SqlJsonObjectNotFound", "2203C" },     .{ "MoreThanOneSqlJsonItem", "22034" },
        .{ "NoSqlJsonItem", "22035" },            .{ "SqlJsonScalarRequired", "2203F" },     .{ "CannotCoerce", "42846" },
        .{ "NullValueNotAllowed", "22004" },      .{ "SqlJsonArrayNotFound", "22039" },      .{ "SingletonSqlJsonItemRequired", "22038" },
        .{ "InvalidDatetimeFormat", "22007" },    .{ "DatetimeFieldOverflow", "22008" },     .{ "NonNumericSqlJsonItem", "22036" },
        .{ "InvalidSqlJsonSubscript", "22033" },  .{ "SqlJsonNumberNotFound", "2203B" },     .{ "SqlJsonItemCannotBeCast", "22032" },
        .{ "NumericValueOutOfRange", "22003" },   .{ "InvalidArgumentForSqlJsonDatetimeFunction", "22031" }, .{ "StringDataRightTruncation", "22001" },
        .{ "IntegerOverflow", "22003" },          .{ "UntranslatableCharacter", "22P05" },   .{ "InvalidEscapeSequence", "22025" },
        .{ "DuplicateAlias", "42712" },           .{ "ColumnNotFound", "42703" },            .{ "TableNotFound", "42P01" },
        .{ "IntervalFieldOverflow", "22015" },    .{ "DuplicateJsonObjectKeyValue", "22030" }, .{ "WorkspaceCapacity", "54000" },
    };
    for (table) |entry| if (std.mem.eql(u8, entry[0], @errorName(err))) return entry[1];
    return @errorName(err);
}

/// One battery statement: its rendered rows or `!SQLSTATE`.
fn single(source: []const u8, want: []const u8) !void {
    const state_marker = want.len == 6 and want[0] == '!';
    if (!state_marker) return rows(source, want);
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        const state = stateOf(err);
        if (!std.mem.eql(u8, state, want[1..])) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), want[1..] });
        try check(std.mem.eql(u8, state, want[1..]), @src());
    }
}

/// The battery at small cells; expectations of a full 512-byte cell
/// (54000) do not apply here.
fn battery(entries: []const [2][]const u8) !void {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry[1], "!54000")) continue;
        try single(entry[0], entry[1]);
    }
}

fn integer(source: []const u8) !i64 {
    try exec(source);
    try check(result.row_count == 1 and result.row(0)[0] == .integer, @src());
    return result.row(0)[0].integer;
}

fn print(comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(&statement, format, args);
}

/// The issue's three statements: one string a little longer than a cell.
fn scalarDocuments() !void {
    try rows("SELECT jsonb_path_query('\"2000-01-15 12:00:00 Wire/Plus2xx\"', '$')", "\"2000-01-15 12:00:00 Wire/Plus2xx\"");
    try rows("SELECT json_value('\"2000-01-15 12:00:00 Wire/Plus2xxx\"', '$')", "2000-01-15 12:00:00 Wire/Plus2xxx");
    try rows("SELECT v FROM JSON_TABLE('\"2000-01-15 12:00:00 Wire/Plus2\"', '$' COLUMNS(v TEXT PATH '$')) AS jt", "2000-01-15 12:00:00 Wire/Plus2");
    try rows("SELECT v FROM JSON_TABLE('\"2000-01-15 12:00:00+02\"', '$' COLUMNS(v TIMESTAMP PATH '$')) AS jt", "2000-01-15 12:00:00");
    try rows("SELECT json_query('\"2000-01-15 12:00:00 Wire/Plus2xxx\"', '$'), json_exists('\"2000-01-15 12:00:00 Wire/Plus2xxx\"', '$ ? (@ starts with \"2000\")')", "\"2000-01-15 12:00:00 Wire/Plus2xxx\"|t");
}

/// Documents of several kilobytes through every path function.
fn longDocuments() !void {
    // An object with 200 members {"k000": "value-000-...", ...}.
    var document: [32 << 10]u8 = undefined;
    var at: usize = 0;
    document[at] = '{';
    at += 1;
    for (0..200) |index| {
        at += (try std.fmt.bufPrint(document[at..], "{s}\"k{d:0>3}\": \"value-{d:0>3}-abcdefghijklmnopqrstuvwxyz\"", .{ if (index == 0) "" else ", ", index, index })).len;
    }
    document[at] = '}';
    at += 1;
    const doc = document[0..at];
    try exec("CREATE TABLE docs (id INT PRIMARY KEY, body JSONB, path JSONPATH)");
    try exec(try print("INSERT INTO docs VALUES (1, '{s}', '$.* ? (@ like_regex \"^value-1[0-9]9\")')", .{doc}));
    try rows("SELECT jsonb_path_query_first(body, '$.k150'), jsonb_path_exists(body, '$.k199'), jsonb_path_match(body, 'exists($.k007)'), body @? '$.k100', body @@ '$.k100 == \"x\"' FROM docs", "\"value-150-abcdefghijklmnopqrstuvwxyz\"|t|t|t|f");
    try rows("SELECT jsonb_path_query_array(body, '$.* ? (@ like_regex \"^value-1[0-9]9\")') FROM docs", "[\"value-109-abcdefghijklmnopqrstuvwxyz\", \"value-119-abcdefghijklmnopqrstuvwxyz\", \"value-129-abcdefghijklmnopqrstuvwxyz\", \"value-139-abcdefghijklmnopqrstuvwxyz\", \"value-149-abcdefghijklmnopqrstuvwxyz\", \"value-159-abcdefghijklmnopqrstuvwxyz\", \"value-169-abcdefghijklmnopqrstuvwxyz\", \"value-179-abcdefghijklmnopqrstuvwxyz\", \"value-189-abcdefghijklmnopqrstuvwxyz\", \"value-199-abcdefghijklmnopqrstuvwxyz\"]");
    // A stored path longer than a cell is its canonical text.
    try rows("SELECT path, jsonb_path_query_array(body, path) = jsonb_path_query_array(body, '$.* ? (@ like_regex \"^value-1[0-9]9\")') FROM docs", "$.*?(@ like_regex \"^value-1[0-9]9\")|t");
    try rows("SELECT '$.\"a long key name beyond one cell\" ? (@ == \"a long string literal beyond a cell\")'::jsonpath", "$.\"a long key name beyond one cell\"?(@ == \"a long string literal beyond a cell\")");
    // Results longer than a cell: the whole document, all values.
    try check(try integer("SELECT length(jsonb_path_query_first(body, '$')::text) FROM docs") == doc.len, @src());
    try check(try integer("SELECT jsonb_array_length(jsonb_path_query_array(body, '$.*')) FROM docs") == 200, @src());
    try check(try integer("SELECT count(*) FROM docs, jsonb_path_query(body, '$.*') AS v WHERE v::text LIKE '\"value-%'") == 200, @src());
    try check(try integer("SELECT length(jsonb_path_query_array(body, '$.*')::text) FROM docs") == 200 * 38 + 199 * 2 + 2, @src());
    // keyvalue() and string() build computed values longer than a cell.
    try rows("SELECT jsonb_path_query_first(body, '$.keyvalue() ? (@.key == \"k123\")'), jsonb_path_query_first(body, '$.k042.string()') FROM docs", "{\"id\": 0, \"key\": \"k123\", \"value\": \"value-123-abcdefghijklmnopqrstuvwxyz\"}|\"value-042-abcdefghijklmnopqrstuvwxyz\"");
    try check(try integer("SELECT jsonb_array_length(jsonb_path_query_array(body, '$.keyvalue()')) FROM docs") == 200, @src());
    // A filter comparing long strings, variables longer than a cell.
    try rows("SELECT jsonb_path_query_array(body, '$.* ? (@ == $v)', jsonb_build_object('v', 'value-077-abcdefghijklmnopqrstuvwxyz')) FROM docs", "[\"value-077-abcdefghijklmnopqrstuvwxyz\"]");
    try rows("SELECT jsonb_path_query_array(body, '$.* ? (@ == \"value-078-abcdefghijklmnopqrstuvwxyz\")') FROM docs", "[\"value-078-abcdefghijklmnopqrstuvwxyz\"]");
    // SQL/JSON query functions.
    try rows("SELECT JSON_VALUE(body, '$.k005'), JSON_QUERY(body, '$.k006'), JSON_EXISTS(body, '$.k199'), JSON_VALUE(body, '$.k007' RETURNING varchar(40)) FROM docs", "value-005-abcdefghijklmnopqrstuvwxyz|\"value-006-abcdefghijklmnopqrstuvwxyz\"|t|value-007-abcdefghijklmnopqrstuvwxyz");
    try check(try integer("SELECT length(JSON_QUERY(body, '$.*' WITH WRAPPER)::text) FROM docs") == 200 * 38 + 199 * 2 + 2, @src());
    try check(try integer("SELECT length(JSON_QUERY(body, '$' RETURNING text)) FROM docs") == doc.len, @src());
    try rows("SELECT JSON_VALUE(body, '$.k010'), JSON_QUERY(body, '$.k011' RETURNING text OMIT QUOTES) FROM docs", "value-010-abcdefghijklmnopqrstuvwxyz|value-011-abcdefghijklmnopqrstuvwxyz");
    try rows("SELECT JSON_VALUE(body, '$.* ? (@ == $v)' PASSING 'value-012-abcdefghijklmnopqrstuvwxyz' AS v) FROM docs", "value-012-abcdefghijklmnopqrstuvwxyz");
    // JSON_TABLE over the long document: rows, long column values, nested
    // paths and a long DEFAULT.
    try rows("SELECT jt.* FROM docs, JSON_TABLE(body, '$.keyvalue() ? (@.key starts with \"k19\")' COLUMNS (n FOR ORDINALITY, k TEXT PATH '$.key', v TEXT PATH '$.value', j JSONB PATH '$', z TEXT PATH '$.none' DEFAULT 'a default longer than one cell' ON EMPTY)) AS jt WHERE n = 3", "3|k192|value-192-abcdefghijklmnopqrstuvwxyz|{\"id\": 0, \"key\": \"k192\", \"value\": \"value-192-abcdefghijklmnopqrstuvwxyz\"}|a default longer than one cell");
    try check(try integer("SELECT count(*) FROM docs, JSON_TABLE(body, '$.keyvalue()' COLUMNS (v TEXT PATH '$.value')) AS jt WHERE v LIKE 'value-%-abcdefghijklmnopqrstuvwxyz'") == 200, @src());
    try rows("SELECT * FROM JSON_TABLE(jsonb '[{\"name\": \"a name longer than one cell of text\", \"tags\": [\"the first tag beyond thirty-two bytes\", \"t2\"]}]', '$[*]' COLUMNS (name TEXT PATH '$.name', NESTED PATH '$.tags[*]' COLUMNS (tag TEXT PATH '$')))", "a name longer than one cell of text|the first tag beyond thirty-two bytes;a name longer than one cell of text|t2");
    // jsonb - key, jsonb_strip_nulls and jsonb_pretty of a long document.
    try check(try integer("SELECT length((body - 'k000')::text) FROM docs") == doc.len - 48, @src());
    try check(try integer("SELECT length((jsonb_path_query_array(body, '$.*') - 0)::text) FROM docs") == 200 * 38 + 199 * 2 + 2 - 40, @src());
    try check(try integer("SELECT length(jsonb_strip_nulls(body)::text) FROM docs") == doc.len, @src());
    try check(try integer("SELECT length(jsonb_pretty(body)) FROM docs") == 2 + 200 * 50 + 199 * 2 + 2, @src());
    // A long jsonb subscript.
    try rows("SELECT body['k099'] FROM docs", "\"value-099-abcdefghijklmnopqrstuvwxyz\"");
    try rows("SELECT jsonb_path_query_tz('[\"2000-01-15 12:00:00+02\", \"2000-01-16 12:00:00+02\"]', '$[*].timestamp_tz() ? (@ > \"2000-01-15 13:00:00+02\".timestamp_tz())')", "\"2000-01-16T12:00:00+02:00\"");
}

/// Statements leave the value region as they found it.
fn regionBalance() !void {
    for (0..50) |_| try rows("SELECT jsonb_path_query_first(body, '$.k150'), JSON_VALUE(body, '$.k151') FROM docs", "\"value-150-abcdefghijklmnopqrstuvwxyz\"|value-151-abcdefghijklmnopqrstuvwxyz");
    // A failing path gives back its working memory too.
    for (0..20) |_| if (db.execute("SELECT jsonb_path_query_first(body, 'strict $.nope') FROM docs", &result)) |_| return error.InvalidSqlAccepted else |err| try check(err == error.SqlJsonMemberNotFound, @src());
    try check(try integer("SELECT jsonb_array_length(jsonb_path_query_array(body, '$.*')) FROM docs") == 200, @src());
    try exec("SELECT * FROM docs, JSON_TABLE(body, '$.keyvalue()' COLUMNS (v TEXT PATH '$.value', NESTED PATH '$.key' COLUMNS (k TEXT PATH '$'))) AS jt WHERE v = 'value-007-abcdefghijklmnopqrstuvwxyz'");
    try check(result.row_count == 1, @src());
    // Working memory comes from the region's top and goes back after
    // every call: many calls in one statement (each would take a quarter of
    // what is left otherwise).
    try check(try integer("SELECT count(*) FROM docs, generate_series(1, 300) AS g WHERE jsonb_path_query_first(body, '$.k150') IS NOT NULL AND JSON_VALUE(body, '$.k151') IS NOT NULL AND jsonb_path_exists(body, '$.k152')") == 300, @src());
    try check(try integer("SELECT count(*) FROM docs, generate_series(1, 300) AS g, JSON_TABLE(body, '$.k153' COLUMNS (v TEXT PATH '$')) AS jt") == 300, @src());
}

/// PL/pgSQL variables holding values longer than a cell (round 5,
/// workspace lane): a value computed at the routine's level stays in the
/// value region of the statement the routine runs under, below the
/// floors of the nested statements it runs; PG_CONTEXT longer than a
/// cell goes there too. Before, each was 54000 at any cell size.
fn routineLongValues() !void {
    try exec("CREATE FUNCTION longcat(n INT) RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE t TEXT := ''; BEGIN FOR i IN 1..n LOOP t := t || 'abcdefghij'; END LOOP; RETURN t; END$$");
    try rows("SELECT length(longcat(10)), substr(longcat(10), 95)", "100|efghij");
    try exec("CREATE FUNCTION keeplong() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE t TEXT; n INT; BEGIN t := repeat('x', 50) || 'y'; SELECT count(*) INTO n FROM generate_series(1, 3); PERFORM repeat('z', 80); RETURN t || length(t) || n; END$$");
    try rows("SELECT keeplong() = repeat('x', 50) || 'y513'", "t");
    try exec("CREATE FUNCTION innerctx() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE c TEXT; BEGIN GET DIAGNOSTICS c = PG_CONTEXT; RETURN c; END$$");
    try exec("CREATE FUNCTION outerctx() RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RETURN innerctx(); END$$");
    try rows("SELECT position('innerctx' in outerctx()), length(outerctx()) > 32, strpos(outerctx(), 'outerctx') > 40", "19|t|t");
}

pub fn main() !void {
    try db.bindValueMemory(&heap_bytes, &value_scratch, 2 << 20);
    result.bindValueMemory(&result_values);
    try scalarDocuments();
    try longDocuments();
    try regionBalance();
    try routineLongValues();
    try battery(&batteries.jsonpath_battery);
    try battery(&batteries.json_query_battery);
    try battery(&time_batteries.json_battery);
    std.debug.print("jsonpath-long contract: {d} assertions passed\n", .{assertions});
}
