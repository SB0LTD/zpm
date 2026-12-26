//! PostgreSQL composite type DDL, catalog visibility and checked WAL replay.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 4, .columns = 8, .rows_per_table = 8, .work_rows = 512, .name_bytes = 64, .text_bytes = 128, .transactions = 4 });

var primary: DB = .{};
var restored: DB = .{};
var scratch: DB.ReplayScratch = .{};
var result: DB.Result = .{};
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("composite catalog assertion {d} failed\n", .{assertions});
        return error.CompositeCatalogContract;
    }
}

fn equal(left: []const u8, right: []const u8) bool {
    return std.mem.eql(u8, left, right);
}

fn rejects(source: []const u8, wanted: sql.Error) !void {
    primary.execute(source, &result) catch |err| {
        if (err != wanted) {
            std.debug.print("{s}: expected {s}, got {s}\n", .{ source, @errorName(wanted), @errorName(err) });
            return err;
        }
        return check(true);
    };
    return error.ExpectedCompositeCatalogError;
}

fn durable(source: []const u8) !void {
    var record: [4096]u8 = undefined;
    var used: usize = 0;
    try primary.executeChanges(source, &result, &record, &used, null, null);
    try restored.applyChangeRecord(record[0..used], &scratch);
}

const point_relation = "SELECT oid,relkind,relnatts,relnamespace FROM pg_class WHERE relname='Point'";

fn catalog(db: *DB) ![5]i64 {
    try db.execute("SELECT oid,typarray,typrelid,typowner,typnamespace,typlen,typcategory,typinput FROM pg_type WHERE typname='Point' AND typtype='c'", &result);
    try check(result.row_count == 1 and result.column_count == 8 and result.row(0)[5].integer == -1);
    const cells = result.row(0);
    try check(cells[6].pg_internal_char == 'C' and equal(cells[7].text.slice(), "record_in"));
    const identity = [5]i64{ cells[0].integer, cells[1].integer, cells[2].integer, cells[3].integer, cells[4].integer };
    try check(identity[0] >= sql.change_records.first_oid and identity[1] > identity[0] and identity[2] > identity[1]);
    try check(identity[3] != 10 and identity[4] != 2200);
    try db.execute(point_relation, &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == identity[2]);
    try check(result.row(0)[1] == .pg_internal_char and result.row(0)[1].pg_internal_char == 'c' and result.row(0)[2].integer == 6);
    try check(result.row(0)[3].integer == identity[4]);
    try db.execute("SELECT oid,typelem,typrelid FROM pg_type WHERE typname='_Point'", &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == identity[1]);
    try check(result.row(0)[1].integer == identity[0] and result.row(0)[2].integer == 0);

    var query: [256]u8 = undefined;
    try db.execute(try std.fmt.bufPrint(&query,
        "SELECT attname,atttypid,atttypmod,attnum,attnotnull,attisdropped FROM pg_attribute WHERE attrelid={d} ORDER BY attnum",
        .{identity[2]}), &result);
    const names = [_][]const u8{ "X", "x", "amount", "labels", "note", "stamp" };
    const oids = [_]i64{ 23, 21, 1700, 1009, 1043, 1114 };
    const typmods = [_]i64{ -1, -1, (9 << 16) + 2 + 4, -1, 9, 3 };
    try check(result.row_count == names.len);
    for (0..names.len, names, oids, typmods, 1..) |row_index, name, oid, typmod, ordinal| {
        try check(equal(result.row(row_index)[0].text.slice(), name) and result.row(row_index)[1].integer == oid);
        try check(result.row(row_index)[2].integer == typmod and result.row(row_index)[3].integer == @as(i64, @intCast(ordinal)));
        try check(!result.row(row_index)[4].boolean and !result.row(row_index)[5].boolean);
    }
    return identity;
}

fn rejectRecord(record: []const u8, wanted: sql.Error) !void {
    const before_csn = restored.csn;
    const before_oid = restored.oid_counter;
    if (restored.applyChangeRecord(record, &scratch)) |_| return error.InvalidCompositeRecordAccepted else |err| try check(err == wanted);
    try check(restored.csn == before_csn and restored.oid_counter == before_oid);
}

fn corruptRecords(existing_relation_oid: u32) !void {
    var record: [4096]u8 = undefined;
    var used: usize = 0;
    try primary.executeChanges("CREATE TYPE secondary AS (i INTEGER)", &result, &record, &used, null, null);
    // Version 2: the attributes' history (one run of 6 bytes) follows them.
    const version = used - 5;
    const field_oid = version - 6 - 2 - 8;
    try check(record[version] == 2 and record[version+1] == 1 and record[version+3] == 10 and record[field_oid] == 23);
    record[version] = 3;
    try rejectRecord(record[0..used], error.UnsupportedLogVersion);
    record[version] = 2;
    record[version-8] = 2;
    try rejectRecord(record[0..used], error.InvalidChangeRecord);
    record[version-8] = 1;
    record[version+1] = 0;
    try rejectRecord(record[0..used], error.InvalidChangeRecord);
    record[version+1] = 1;
    record[field_oid] = 0;
    try rejectRecord(record[0..used], error.InvalidChangeRecord);
    record[field_oid] = 23;
    record[field_oid+4] = 0;
    try rejectRecord(record[0..used], error.InvalidChangeRecord);
    record[field_oid+4] = 0xff;
    const object_oid = sql.change_records.header_size + 2;
    const original = record[object_oid..][0..4].*;
    for (0..4) |i| record[object_oid+i] = @truncate(existing_relation_oid >> @intCast(i * 8));
    try rejectRecord(record[0..used], error.ChangeRecordConflict);
    record[object_oid..][0..4].* = original;
    // A type written before versions existed: layout version 1, the text
    // ends with the attributes. It loads, and altering it gives a history.
    var old: [4096]u8 = undefined;
    const run_at = version - 2 - 6;
    const text_len = run_at - 10 - "_secondary".len - 2;
    try check(record[text_len] == 26 and record[text_len + 1] == 0);
    @memcpy(old[0..run_at], record[0..run_at]);
    old[text_len] = 20;
    @memcpy(old[run_at..][0..5], &[_]u8{ 10, 0, 1, 1, 0 });
    try restored.applyChangeRecord(old[0 .. run_at + 5], &scratch);
    try restored.execute("ALTER TYPE secondary ADD ATTRIBUTE j INT", &result);
    try restored.execute("SELECT ROW(1,2)::secondary::text, (ROW(1,2)::secondary).j", &result);
    try check(equal(result.row(0)[0].text.slice(), "(1,2)") and result.row(0)[1].integer == 2);
    try restored.execute("DROP TYPE secondary", &result);
    try primary.executeChanges("DROP TYPE secondary", &result, &record, &used, null, null);
    // Both databases go on alike.
    restored.csn = primary.csn;
    restored.oid_counter = primary.oid_counter;
}

/// A composite value is a record column whose typmod is the type's OID
/// (B11 wave 5, composite lane); its text is record_out's.
fn recordText(db: *DB, statement: []const u8, expected: []const u8, name: []const u8) !void {
    try db.execute(statement, &result);
    try check(result.row_count == 1 and result.column_count == 1 and equal(result.column_names[0].slice(), name));
    try check(result.column_types[0] == .record and result.column_typmods[0] == -1);
    try check(result.nominalColumnType(0).?.oid >= sql.change_records.first_oid);
    try check(result.row(0)[0] == .record);
    try result.textify(DB.Result.default_session);
    try check(result.column_types[0] == .text and equal(result.row(0)[0].text.slice(), expected));
}

fn flatRecordContracts() !void {
    try durable("CREATE TYPE pair AS (n INTEGER, label TEXT)");
    try durable("CREATE TYPE narrow_fields AS (s SMALLINT, l BIGINT, b BOOLEAN)");
    for ([_]*DB{ &primary, &restored }) |db| {
        try recordText(db, "SELECT ROW(1,'x')::pair", "(1,x)", "row");
        try recordText(db, "SELECT ROW(NULL,'')::pair", "(,\"\")", "row");
        try recordText(db, "SELECT ROW(-7,' a,b()\"\\ ')::pair", "(-7,\" a,b()\"\"\\\\ \")", "row");
        try recordText(db, "SELECT ROW(-32768,-9223372036854775808,TRUE)::narrow_fields", "(-32768,-9223372036854775808,t)", "row");
        try recordText(db, "SELECT ROW('003','nice')::pair", "(3,nice)", "row");
        try recordText(db, "SELECT ROW(1+2,'x')::pair", "(3,x)", "row");
        try db.execute("SELECT CAST(NULL AS pair)", &result);
        try check(result.row(0)[0] == .null_value and result.column_types[0] == .record and result.nominalColumnType(0).?.oid >= sql.change_records.first_oid);
        try check(equal(result.column_names[0].slice(), "pair"));
        try db.execute("DECLARE records CURSOR WITH HOLD FOR SELECT ROW(1,'x')::pair", &result);
        try recordText(db, "FETCH NEXT FROM records", "(1,x)", "row");
        try db.execute("CLOSE records", &result);
    }
    try rejects("SELECT ROW(1)::pair", error.CannotCoerce);
    try rejects("SELECT ROW(1,'x',NULL)::pair", error.CannotCoerce);
    try rejects("SELECT ROW('invalid','x')::pair", error.InvalidTextRepresentation);
    try rejects("SELECT ROW(32768,1,TRUE)::narrow_fields", error.NumericValueOutOfRange);
    try primary.execute("SELECT ROW(1,'x')::pair::TEXT, ROW(1,'x')::pair = ROW(1,'x')::pair", &result);
    try check(equal(result.row(0)[0].text.slice(), "(1,x)") and result.row(0)[1].boolean);
}

fn contract() !void {
    // Replay must continue to decode the old domain and enum op layouts.
    try durable("CREATE DOMAIN old_domain AS INT");
    try durable("CREATE TYPE old_enum AS ENUM ('old')");
    try durable("CREATE SCHEMA coords");
    try durable("CREATE ROLE coordinates_owner SUPERUSER");
    try primary.execute("SET ROLE coordinates_owner", &result);
    try durable("CREATE TYPE coords.\"Point\" AS (\"X\" INTEGER, x SMALLINT, amount NUMERIC(9,2), labels TEXT[], note VARCHAR(5), stamp TIMESTAMP(3))");
    try check(result.command == .create_type);
    try primary.execute("RESET ROLE", &result);
    const original = try catalog(&primary);
    const replayed = try catalog(&restored);
    try check(std.mem.eql(i64, &original, &replayed));
    try check(primary.tableCount() == 0 and restored.tableCount() == 0);
    try corruptRecords(@intCast(original[2]));
    try check(primary.oid_counter == restored.oid_counter);
    try restored.execute("SELECT 'old'::old_enum, 7::old_domain", &result);
    try check(result.nominalColumnType(0) != null and result.row(0)[1].integer == 7);

    try rejects("CREATE TYPE duplicate_fields AS (x INT, x TEXT)", error.DuplicateColumn);
    try rejects("CREATE TYPE trailing_comma AS (x INT,)", error.Syntax);
    // A domain attribute (PostgreSQL allows it): replayed, checked on
    // input, and the domain cannot be dropped while the type uses it.
    try durable("CREATE TYPE nested AS (x old_domain)");
    try restored.execute("SELECT ROW(7)::nested", &result);
    try check(result.row_count == 1);
    try rejects("DROP DOMAIN old_domain", error.DependentObjects);
    try durable("DROP TYPE nested");
    try rejects("CREATE TYPE collated AS (x TEXT COLLATE \"C\")", error.UnsupportedStatement);
    try rejects("CREATE DOMAIN coords.\"Point\" AS INT", error.DuplicateObject);
    try rejects("CREATE TABLE coords.\"Point\" (id INT)", error.DuplicateObject);
    // Composite columns and values of every field type (composite lane).
    try durable("CREATE TABLE stored (p coords.\"Point\")");
    try rejects("DROP TYPE coords.\"Point\"", error.DependentObjects);
    try durable("DROP TABLE stored");
    try primary.execute("SELECT ROW(1, 2, NULL, NULL, NULL, NULL)::coords.\"Point\"", &result);
    try result.textify(DB.Result.default_session);
    try check(equal(result.row(0)[0].text.slice(), "(1,2,,,,)"));
    // ADD ATTRIBUTE works since B11 wave 6 (records lane; checked against
    // native PostgreSQL 18.7). A scratch type keeps Point's shape for the
    // catalog() checks below.
    try durable("CREATE TYPE coords.widened AS (x INT)");
    try durable("ALTER TYPE coords.widened ADD ATTRIBUTE note2 TEXT");
    try durable("DROP TYPE coords.widened");
    try rejects("DROP DOMAIN coords.\"Point\"", error.WrongObjectType);
    try rejects("DROP ROLE coordinates_owner", error.DependentObjects);
    try rejects("DROP SCHEMA coords RESTRICT", error.DependentObjects);

    const slot = try primary.begin();
    try primary.statement(slot, "CREATE TYPE transient AS (val INTEGER)", &result, .{});
    const transient = "SELECT oid FROM pg_class WHERE relkind='c' AND relname='transient'";
    try primary.statement(slot, transient, &result, .{});
    try check(result.row_count == 1);
    try primary.execute(transient, &result);
    try check(result.row_count == 0);
    primary.abort(slot);
    try primary.execute(transient, &result);
    try check(result.row_count == 0);

    const drop = try primary.begin();
    try primary.statement(drop, "DROP TYPE coords.\"Point\"", &result, .{});
    try primary.statement(drop, point_relation, &result, .{});
    try check(result.row_count == 0);
    _ = try catalog(&primary);
    primary.abort(drop);
    _ = try catalog(&primary);

    try durable("CREATE SEQUENCE seq_conflict");
    try rejects("CREATE TYPE seq_conflict AS ()", error.TableExists);
    try durable("CREATE TYPE empty_shape AS ()");
    try rejects("CREATE SEQUENCE empty_shape", error.TableExists);
    try durable("CREATE SEQUENCE _empty_shape");
    try restored.execute("SELECT relnatts FROM pg_class WHERE relname='empty_shape' AND relkind='c'", &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == 0);
    try durable("DROP TYPE IF EXISTS absent, empty_shape");
    try check(result.command == .drop_type);
    try durable("DROP SCHEMA coords CASCADE");
    try durable("DROP ROLE coordinates_owner");
    try restored.execute(point_relation, &result);
    try check(result.row_count == 0);
    try restored.execute("SELECT oid FROM pg_type WHERE typname IN ('Point','_Point')", &result);
    try check(result.row_count == 0 and restored.oid_counter == primary.oid_counter);
    try flatRecordContracts();
}

pub fn main(init: std.process.Init) !void {
    contract() catch |err| {
        std.debug.print("composite catalog stopped after {d} assertions\n", .{assertions});
        return err;
    };
    var report: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"sql-composite-catalog\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
