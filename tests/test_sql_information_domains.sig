//! information_schema's own domains (0.5.2, pgdetail lane): sql_identifier,
//! cardinal_number, character_data, yes_or_no and time_stamp as real types.
//! Their pg_type and pg_constraint rows, the type pg_typeof and format_type
//! give the views' columns, tables and CREATE TABLE AS columns of them (the
//! checks run wherever a value becomes one), comparisons with plain types,
//! and the refusal to change them. Expected values are PostgreSQL 18.7's,
//! except the OIDs, which initdb assigns there and which are not compared,
//! and the refusals. Every committed record is applied to a replica that
//! must answer alike.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 12, .columns = 8, .projection_columns = 48, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .schemas = 8, .relations = 8, .expr_nodes = 2048, .catalog_objects = 64, .object_text_bytes = 256,
    .tx_writes = 128, .work_rows = 16384, .result_rows = 128 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("information domains contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.InformationDomainsContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(result: *const DB.Result, session: *const DB.SessionValues) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn answers(target: *DB, source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    const got = try render(&result, &target.session);
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

/// The primary and the replica both answer `wanted`.
fn expect(source: []const u8, wanted: []const u8) !void {
    try answers(&db, source, wanted);
    try answers(&replica, source, wanted);
}

/// Autocommit on the primary; its change record is applied to the replica.
fn run(source: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (used != 0) {
        replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
            std.debug.print("replay of {s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        records_applied += 1;
    }
}

/// The autocommit statement fails with `wanted` and `message`.
fn rejects(source: []const u8, wanted: anyerror, message: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err);
        const text = if (report) |r| r.text(.message) else "";
        if (!std.mem.eql(u8, text, message)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, text, message });
        try check(std.mem.eql(u8, text, message));
    }
    try check(used == 0);
}

fn catalog() !void {
    try expect("SELECT typname, typtype, typbasetype::regtype::text, typtypmod, typnotnull, typdefault FROM pg_type WHERE typnamespace = 'information_schema'::regnamespace AND typtype = 'd' ORDER BY typname",
        "cardinal_number|d|integer|-1|f|NULL;character_data|d|character varying|-1|f|NULL;sql_identifier|d|name|-1|f|NULL;time_stamp|d|timestamp with time zone|2|f|CURRENT_TIMESTAMP(2);yes_or_no|d|character varying|7|f|NULL");
    // Each has its array type.
    try expect("SELECT e.typname, a.typname, a.typelem = e.oid, a.typtype FROM pg_type e JOIN pg_type a ON a.oid = e.typarray WHERE e.typnamespace = 'information_schema'::regnamespace AND e.typtype = 'd' ORDER BY 1",
        "cardinal_number|_cardinal_number|t|b;character_data|_character_data|t|b;sql_identifier|_sql_identifier|t|b;time_stamp|_time_stamp|t|b;yes_or_no|_yes_or_no|t|b");
    try expect("SELECT conname, contypid::regtype::text, contype, convalidated FROM pg_constraint WHERE contypid <> 0 ORDER BY conname",
        "cardinal_number_domain_check|information_schema.cardinal_number|c|t;yes_or_no_check|information_schema.yes_or_no|c|t");
    try expect("SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE contypid <> 0 ORDER BY conname",
        "cardinal_number_domain_check|CHECK ((VALUE >= 0));yes_or_no_check|CHECK (((VALUE)::text = ANY ((ARRAY['YES'::character varying, 'NO'::character varying])::text[])))");
    try expect("SELECT 'information_schema.yes_or_no'::regtype::text, format_type('information_schema.sql_identifier'::regtype, NULL), format_type('information_schema.cardinal_number[]'::regtype, NULL)",
        "information_schema.yes_or_no|information_schema.sql_identifier|information_schema.cardinal_number[]");
    try expect("SELECT to_regtype('sql_identifier') IS NULL, to_regtype('information_schema.sql_identifier')::text", "t|information_schema.sql_identifier");
}

/// The views' columns, and what queries make of them.
fn viewColumns() !void {
    try run("CREATE TABLE things (id integer NOT NULL, label text)");
    try expect("SELECT pg_typeof(table_name), pg_typeof(table_type), pg_typeof(is_insertable_into) FROM information_schema.tables WHERE table_name = 'things'",
        "information_schema.sql_identifier|information_schema.character_data|information_schema.yes_or_no");
    try expect("SELECT pg_typeof(ordinal_position), pg_typeof(s.column_name) FROM (SELECT * FROM information_schema.columns) s WHERE table_name = 'things' AND column_name = 'id'",
        "information_schema.cardinal_number|information_schema.sql_identifier");
    // An operator works on the base type.
    try expect("SELECT pg_typeof(ordinal_position + 1), pg_typeof(table_name || 'x') FROM information_schema.columns WHERE table_name = 'things' AND column_name = 'id'", "integer|text");
    // Compared with name, text, varchar and regclass text, and joined.
    try expect("SELECT c.relname, t.table_name FROM pg_class c JOIN information_schema.tables t ON t.table_name = c.relname WHERE t.table_schema = 'public'", "things|things");
    try expect("SELECT count(*) FROM information_schema.columns WHERE table_name = 'things'::text AND is_nullable = 'NO' AND data_type IN ('integer', 'text')", "1");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = ANY (ARRAY['things', 'others']) ORDER BY ordinal_position", "id;label");
}

fn storedColumns() !void {
    try run("CREATE TABLE kept AS SELECT table_name, ordinal_position, is_nullable FROM information_schema.columns WHERE table_name = 'things'");
    const kept = "SELECT attname, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'kept'::regclass AND attnum > 0 ORDER BY attnum";
    try expect(kept, "table_name|information_schema.sql_identifier;ordinal_position|information_schema.cardinal_number;is_nullable|information_schema.yes_or_no");
    try expect("SELECT table_name, ordinal_position, is_nullable FROM kept ORDER BY 2", "things|1|NO;things|2|YES");
    try expect("SELECT column_name, data_type, domain_schema, domain_name, udt_name FROM information_schema.columns WHERE table_name = 'kept' ORDER BY ordinal_position",
        "table_name|name|information_schema|sql_identifier|name;ordinal_position|integer|information_schema|cardinal_number|int4;is_nullable|character varying|information_schema|yes_or_no|varchar");
    try run("CREATE TABLE typed (n information_schema.cardinal_number, f information_schema.yes_or_no DEFAULT 'NO', many information_schema.cardinal_number[])");
    try run("INSERT INTO typed VALUES (4, 'YES', '{1,2}')");
    try run("INSERT INTO typed (n) VALUES (5)");
    try expect("SELECT n, f, many, pg_typeof(n), pg_typeof(many) FROM typed ORDER BY n",
        "4|YES|{1,2}|information_schema.cardinal_number|information_schema.cardinal_number[];5|NO|NULL|information_schema.cardinal_number|information_schema.cardinal_number[]");
    const number = "value for domain information_schema.cardinal_number violates check constraint \"cardinal_number_domain_check\"";
    try rejects("INSERT INTO typed (n) VALUES (-1)", error.CheckViolation, number);
    try rejects("UPDATE typed SET n = n - 100", error.CheckViolation, number);
    try rejects("INSERT INTO typed (f) VALUES ('no')", error.CheckViolation, "value for domain information_schema.yes_or_no violates check constraint \"yes_or_no_check\"");
    try expect("SELECT count(*) FROM typed", "2");
    try run("DROP TABLE typed, kept");
}

fn fixed() !void {
    const refused = "type information_schema.yes_or_no is built in and cannot be changed";
    try rejects("DROP DOMAIN information_schema.yes_or_no", error.UnsupportedStatement, refused);
    try rejects("ALTER DOMAIN information_schema.yes_or_no SET NOT NULL", error.UnsupportedStatement, refused);
    try rejects("CREATE DOMAIN over_it AS information_schema.cardinal_number", error.UnsupportedStatement, "a domain over information_schema.cardinal_number is not supported");
    // The name is free in another schema.
    try run("CREATE DOMAIN yes_or_no AS text");
    try expect("SELECT 'maybe'::yes_or_no, pg_typeof('maybe'::yes_or_no)", "maybe|yes_or_no");
    try run("DROP DOMAIN yes_or_no");
}

pub fn main() !void {
    try catalog();
    try viewColumns();
    try storedColumns();
    try fixed();
    std.debug.print("information-domains: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
