//! Detached reads name the fields of table rows and composite types:
//! row_to_json(t), to_json(t) and json of composite values give column
//! names, as on the path that binds in the database (not f1, f2, ...).
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 4, .columns = 8, .rows_per_table = 8, .work_rows = 64, .name_bytes = 64, .text_bytes = 128, .transactions = 4 });

var db: DB = .{};
var result: DB.Result = .{};
var reader: DB.ReadContext = .{};
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("detached row json assertion {d} failed\n", .{assertions});
        return error.DetachedRowJsonContract;
    }
}

/// The same statement through a detached read and through the database.
fn same(query: []const u8, want: []const u8) !void {
    try reader.execute(&db, query, .{ .csn = db.csn }, &result);
    try check(result.row_count == 1);
    const detached = result.rows[0].cells[0].text.slice();
    if (!std.mem.eql(u8, detached, want)) std.debug.print("detached: {s}\n  want {s}\n", .{ detached, want });
    try check(std.mem.eql(u8, detached, want));
    try db.execute(query, &result);
    try check(result.row_count == 1 and std.mem.eql(u8, result.rows[0].cells[0].text.slice(), want));
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    try db.execute("CREATE TABLE people (id INT PRIMARY KEY, name TEXT, score INT)", &result);
    try db.execute("INSERT INTO people VALUES (1, 'Ada', 7), (2, 'Lin', NULL)", &result);
    try db.execute("CREATE TYPE pair AS (left_side INT, right_side TEXT)", &result);
    try db.execute("CREATE TABLE holders (id INT PRIMARY KEY, p pair)", &result);
    try db.execute("INSERT INTO holders VALUES (1, ROW(3, 'x'))", &result);

    try same("SELECT row_to_json(people)::text FROM people WHERE id = 1", "{\"id\":1,\"name\":\"Ada\",\"score\":7}");
    try same("SELECT row_to_json(p)::text FROM people p WHERE id = 2", "{\"id\":2,\"name\":\"Lin\",\"score\":null}");
    try same("SELECT to_json(people)::text FROM people WHERE id = 1", "{\"id\":1,\"name\":\"Ada\",\"score\":7}");
    try same("SELECT to_jsonb(people)::text FROM people WHERE id = 1", "{\"id\": 1, \"name\": \"Ada\", \"score\": 7}");
    try same("SELECT row_to_json(h.p)::text FROM holders h", "{\"left_side\":3,\"right_side\":\"x\"}");
    // An anonymous record keeps PostgreSQL's f1, f2.
    try same("SELECT row_to_json(ROW(1, 'a'))::text", "{\"f1\":1,\"f2\":\"a\"}");
    // After ALTER the detached read sees the new columns.
    try db.execute("ALTER TABLE people ADD COLUMN team TEXT", &result);
    try same("SELECT row_to_json(people)::text FROM people WHERE id = 1", "{\"id\":1,\"name\":\"Ada\",\"score\":7,\"team\":null}");

    std.debug.print("{{\"suite\":\"sql-detached-row-json\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
