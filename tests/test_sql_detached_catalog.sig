//! A detached read answers a statement exactly as the database path does,
//! or refuses it while it is prepared (the caller then runs it on the
//! serialized lane). A server decides by timing which lane a statement
//! takes (other sessions' locks, the reactor's lane), so a statement the
//! detached lane answered differently would answer differently from run to
//! run: domain casts, 'name'::regtype, privileges, XPath and definition
//! texts did (PostgreSQL regression enum, domain, xml, xmlmap, privileges).
//!
//! A detached read also never reads the state of the statement writer that
//! runs beside it (RamSQL phase 1): enum labels are read at the read's own
//! snapshot, not at a writer's, whose uncommitted ALTER TYPE ... ADD VALUE
//! it would otherwise see.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 16, .work_rows = 128, .name_bytes = 64, .text_bytes = 256, .transactions = 4 });

var db: DB = .{};
var result: DB.Result = .{};
var reader: DB.ReadContext = .{};
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("detached catalog assertion {d} failed\n", .{assertions});
        return error.DetachedCatalogContract;
    }
}

const Answer = struct {
    failed: ?anyerror = null,
    text: [512]u8 = undefined,
    len: usize = 0,

    fn of(outcome: anyerror!void) Answer {
        var answer: Answer = .{};
        outcome catch |err| {
            answer.failed = err;
            return answer;
        };
        var w: std.Io.Writer = .fixed(&answer.text);
        for (0..result.row_count) |row| {
            for (result.row(row)[0..result.column_count]) |*cell| {
                switch (cell.*) {
                    .null_value => w.writeAll("NULL|") catch {},
                    .integer => |value| w.print("{d}|", .{value}) catch {},
                    .boolean => |value| w.print("{}|", .{value}) catch {},
                    .text, .bpchar, .xml => |*text| w.print("{s}|", .{text.slice()}) catch {},
                    else => w.print("<{s}>|", .{@tagName(cell.*)}) catch {},
                }
            }
            w.writeAll("\n") catch {};
        }
        answer.len = w.end;
        return answer;
    }

    fn same(a: *const Answer, b: *const Answer) bool {
        if (a.failed != null or b.failed != null) return a.failed == b.failed;
        return std.mem.eql(u8, a.text[0..a.len], b.text[0..b.len]);
    }
};

/// Detached: refused at preparation, or the database path's answer.
fn faithful(query: []const u8) !void {
    const prepared = reader.prepare(&db, query, .{ .csn = db.csn });
    const database = Answer.of(db.execute(query, &result));
    if (prepared) |_| {
        const detached = Answer.of(reader.run(&result));
        if (!detached.same(&database)) {
            std.debug.print("{s}\n  detached: {?} {s}\n  database: {?} {s}\n", .{ query, detached.failed, detached.text[0..detached.len], database.failed, database.text[0..database.len] });
        }
        try check(detached.same(&database));
    } else |_| try check(true);
}

/// Answered by the detached run (not refused) exactly as by the database
/// path.
fn answered(query: []const u8) !void {
    const database = Answer.of(db.execute(query, &result));
    try answeredAs(query, &database);
}

fn answeredAs(query: []const u8, want: *const Answer) !void {
    const prepared = Answer.of(reader.prepare(&db, query, .{ .csn = db.csn }));
    if (prepared.failed) |failure| std.debug.print("{s}\n  refused: {}\n", .{ query, failure });
    try check(prepared.failed == null);
    if (prepared.failed != null) return;
    const detached = Answer.of(reader.run(&result));
    if (!detached.same(want)) {
        std.debug.print("{s}\n  detached: {?} {s}\n  want: {?} {s}\n", .{ query, detached.failed, detached.text[0..detached.len], want.failed, want.text[0..want.len] });
    }
    try check(detached.same(want));
}

/// Catalog reads that deparse stored text or tell temporary schemas apart.
const catalog_reads = [_][]const u8{
    "SELECT definition FROM pg_views WHERE viewname = 'cheerful'",
    "SELECT definition FROM pg_matviews WHERE matviewname = 'happy_count'",
    "SELECT indexdef FROM pg_indexes WHERE indexname = 'people_note' OR indexname = 'people_shout'",
    "SELECT indkey::text, indcollation::text, indexprs IS NULL FROM pg_index WHERE indexrelid = (SELECT oid FROM pg_class WHERE relname = 'people_note')",
    "SELECT attname, atttypid FROM pg_attribute WHERE attrelid = (SELECT oid FROM pg_class WHERE relname = 'people_shout') ORDER BY attnum",
    "SELECT view_definition FROM information_schema.views WHERE table_name = 'cheerful'",
    "SELECT column_name, column_default FROM information_schema.columns WHERE table_name = 'people' ORDER BY ordinal_position",
    "SELECT constraint_name, check_clause FROM information_schema.check_constraints WHERE constraint_name = 'people_id_check'",
    "SELECT schema_name FROM information_schema.schemata ORDER BY 1",
    "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' ORDER BY 1",
};

pub fn main(init: std.process.Init) !void {
    _ = init;
    try db.execute("CREATE DOMAIN short_text AS varchar(5) CHECK (VALUE <> 'bad')", &result);
    try db.execute("CREATE DOMAIN positive AS int NOT NULL CHECK (VALUE > 0)", &result);
    try db.execute("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')", &result);
    try db.execute("CREATE TABLE people (id INT PRIMARY KEY, name short_text, feeling mood, note TEXT DEFAULT 'n' || 'ote')", &result);
    try db.execute("INSERT INTO people VALUES (1, 'Ada', 'ok'), (2, 'Lin', 'happy')", &result);
    try db.execute("CREATE VIEW cheerful AS SELECT id, upper(name) AS shout FROM people WHERE feeling = 'happy'", &result);
    try db.execute("CREATE INDEX people_note ON people (lower(note))", &result);
    try db.execute("CREATE INDEX people_shout ON people (upper(note) COLLATE \"C\", id)", &result);
    try db.execute("ALTER TABLE people ADD CONSTRAINT people_id_check CHECK (id > 0 AND id < 1000)", &result);
    try db.execute("CREATE MATERIALIZED VIEW happy_count AS SELECT count(*) AS n FROM people WHERE feeling = 'happy'", &result);
    try db.execute("CREATE SCHEMA elsewhere", &result);

    // Domain casts (CoerceToDomain through the database's domain hook).
    try faithful("SELECT cast('12345' AS short_text)");
    try faithful("SELECT cast('123456' AS short_text)");
    try faithful("SELECT cast('bad' AS short_text)");
    try faithful("SELECT cast(NULL AS positive)");
    try faithful("SELECT 7::positive");
    // A user type by name.
    try faithful("SELECT count(*) FROM pg_enum WHERE enumtypid = 'mood'::regtype");
    try faithful("SELECT to_regtype('mood') IS NULL");
    try faithful("SELECT format_type('mood'::regtype, NULL)");
    // Privileges and ACLs.
    try faithful("SELECT has_table_privilege('people', 'SELECT')");
    try faithful("SELECT pg_has_role('ramsql', 'MEMBER')");
    // XPath and XMLEXISTS.
    try faithful("SELECT xpath('/a/text()', '<a>x</a>')::text");
    try faithful("SELECT xmlexists('//b' PASSING '<a><b/></a>')");
    // ts_stat runs its query nested, through the database's query hook
    // (PostgreSQL regression tsearch).
    try faithful("SELECT word, ndoc, nentry FROM ts_stat('SELECT to_tsvector(''simple'', note) FROM people') ORDER BY ndoc DESC, word LIMIT 1");
    // Catalog views and information_schema answer on the detached lane,
    // in the read's own catalog scope (snapshot, node pool, session).
    for (catalog_reads) |query| try answered(query);
    // What the detached lane does answer stays the same.
    try faithful("SELECT feeling FROM people ORDER BY id");
    try faithful("SELECT id FROM people WHERE feeling = 'happy'");
    try faithful("SELECT name, note FROM people WHERE id = 2");
    try faithful("SELECT * FROM cheerful");
    try faithful("SELECT xmlserialize(document '<a/>' AS text)");

    // The serialized session's own search path is not the read's: a
    // detached read qualifies names by its own path (public), whatever the
    // statement writer's session has set.
    var wants: [catalog_reads.len]Answer = undefined;
    for (catalog_reads, &wants) |query, *want| want.* = Answer.of(db.execute(query, &result));
    try db.execute("SET search_path = elsewhere", &result);
    for (catalog_reads, &wants) |query, *want| try answeredAs(query, want);
    try db.execute("SET search_path = \"$user\", public", &result);

    // A writer's uncommitted ALTER TYPE ... ADD VALUE: a read beside it
    // sees the committed labels only (PostgreSQL: 22P02 for 'calm').
    const writer = try db.begin();
    try db.statement(writer, "ALTER TYPE mood ADD VALUE 'calm'", &result, .{});
    const calm = Answer.of(reader.execute(&db, "SELECT 'calm'::mood", .{ .csn = db.csn }, &result));
    if (calm.failed == null) std.debug.print("uncommitted label read: {s}\n", .{calm.text[0..calm.len]});
    try check(calm.failed != null and calm.failed.? == error.InvalidTextRepresentation);
    try reader.execute(&db, "SELECT 'happy'::mood", .{ .csn = db.csn }, &result);
    try check(result.row_count == 1);
    db.abort(writer);

    // A dropped table stays in its slot until no snapshot can see it (an
    // older transaction, a detached read): DROP DOMAIN / TYPE does not count
    // its columns as dependents (PostgreSQL regression domain: "drop table
    // basictest; drop domain domainvarchar restrict;").
    try db.execute("CREATE DOMAIN tag AS text", &result);
    try db.execute("CREATE TABLE tagged (t tag)", &result);
    const older = try db.begin();
    try db.statement(older, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", &result, .{});
    try db.statement(older, "SELECT count(*) FROM people", &result, .{});
    try db.execute("DROP TABLE tagged", &result);
    const dropped = Answer.of(db.execute("DROP DOMAIN tag RESTRICT", &result));
    if (dropped.failed) |failure| std.debug.print("DROP DOMAIN after DROP TABLE: {}\n", .{failure});
    try check(dropped.failed == null);
    // Nor a table's row type, after a table with a column of it is dropped.
    try db.execute("CREATE TABLE inner_row (a INT)", &result);
    try db.execute("CREATE TABLE outer_row (r inner_row)", &result);
    try db.execute("DROP TABLE outer_row", &result);
    const inner = Answer.of(db.execute("DROP TABLE inner_row", &result));
    if (inner.failed) |failure| std.debug.print("DROP TABLE after its row type's user is dropped: {}\n", .{failure});
    try check(inner.failed == null);
    db.abort(older);

    // A tsquery literal without lexemes sends a NOTICE, which a detached
    // read has no session to send through: refused while it is prepared
    // (tsearch.sql ts_headline).
    for ([_][]const u8{ "SELECT ts_headline('english', '', to_tsquery('english', ''))", "SELECT websearch_to_tsquery('english', 'the')" }) |source| {
        if (reader.prepare(&db, source, .{ .csn = db.csn })) |_| try check(false) else |err| try check(err == error.UnsupportedStatement);
    }
    try answered("SELECT ts_headline('english', 'fat cats', to_tsquery('english', 'cat'))");

    std.debug.print("{{\"suite\":\"sql-detached-catalog\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
