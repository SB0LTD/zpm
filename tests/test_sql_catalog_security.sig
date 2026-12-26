//! Catalog and security contracts (conformance lane B11, wave 3): roles,
//! role membership and table privileges, row-level security, object
//! comments, the namespace and extension catalogs, foreign-data wrappers and
//! servers, and publications (catalog_objects.sig). Each section checks
//! values and column metadata (PostgreSQL 18 text output), exact errors
//! (SQLSTATE through the error name), atomicity after a failure,
//! concurrency where a lock or an uncommitted object decides, and replay:
//! every committed record is applied to a replica that must answer every
//! probe exactly like the primary (committed state = replay(WAL)), and
//! crafted change records fail closed. Expectations outside the frozen
//! postgres18_oracle.json programs are pending native verification.
//! The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 8, .columns = 16, .rows_per_table = 32, .result_rows = 128, .work_rows = 256, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 4, .expr_nodes = 1024 });
/// Four object versions, 16 text bytes, one role per policy.
const Small = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 8, .name_bytes = 32, .text_bytes = 64, .nulls_first_ascending = false, .integer_bits = 32, .catalog_objects = 4, .object_text_bytes = 16, .policy_roles = 1 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("catalog-security contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.CatalogSecurityContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;

fn same(got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn queryOn(target: anytype, source: []const u8) ![]const u8 {
    var result: @TypeOf(target.*).Result = .{};
    if (@TypeOf(target.*) == Narrow) result.bindValueMemory(&narrow_values);
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return renderResult(@TypeOf(target.*), &result);
}

fn renderResult(comptime T: type, result: *const T.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [T.Io.format_bytes]u8 = undefined;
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
            const text = if (cell.* == .null_value) "NULL" else try T.Io.format(cell, false, T.Result.default_session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn query(target: *DB, source: []const u8) ![]const u8 {
    return queryOn(target, source);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !DB.Result {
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
    return result;
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

/// The autocommit statement fails with `wanted`; the probe answers
/// `unchanged` afterwards (atomicity) on primary and replica.
fn rejects(source: []const u8, wanted: anyerror, probe: []const u8, unchanged: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0);
    const role = currentRole();
    forceRole(0);
    defer forceRole(role);
    try same(try query(&db, probe), unchanged);
    try same(try query(&replica, probe), unchanged);
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0 and db.usage().table_locks == 0);
}

/// The statement fails with `wanted` and PostgreSQL's message.
fn failsMessage(source: []const u8, wanted: anyerror, message: []const u8) !void {
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const got = if (db.errorReport(err)) |report| report.text(.message) else "";
        try same(got, message);
    }
}

/// The statement fails with `wanted` (no state probe).
fn fails(source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0 and db.usage().transactions == 0 and db.usage().pending_versions == 0);
}

fn statement(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn rows(slot: u16, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return renderResult(DB, &result);
}

fn statementFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn parks(slot: u16, source: []const u8) !void {
    try statementFails(slot, source, error.WouldBlock);
    try check(db.parked(slot));
}

fn resumed(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    try db.statement(slot, source, &result, .{ .@"resume" = true });
}

fn resumeFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{ .@"resume" = true })) |_| {
        std.debug.print("resumed: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// Encodes, replays and publishes a transaction (Store.commit order).
fn commit(slot: u16) !void {
    if (!db.readOnly(slot)) {
        const payload = db.prepareCommit(slot, &record) catch |err| {
            std.debug.print("commit of slot {d} after assertion {d}: {s}\n", .{ slot, assertions, @errorName(err) });
            return err;
        };
        try replica.applyChangeRecord(payload, &scratch);
        records_applied += 1;
    }
    db.publishCommit(slot);
}

const state_probes = [_][]const u8{
    "SELECT oid, subname, subowner, subconninfo, subslotname, subpublications FROM pg_subscription ORDER BY oid",
    "SELECT oid, trftype, trflang, trffromsql, trftosql FROM pg_transform ORDER BY oid",
    "SELECT oid, nspname, nspowner FROM pg_namespace ORDER BY oid",
    "SELECT rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb, rolcanlogin, rolreplication, rolconnlimit, rolbypassrls, oid FROM pg_roles ORDER BY oid",
    "SELECT oid, roleid, member, grantor, admin_option FROM pg_auth_members ORDER BY oid",
    // System relations are listed too (PUBLIC SELECT); compare user tables.
    "SELECT grantor, grantee, table_name, privilege_type, is_grantable FROM information_schema.table_privileges WHERE table_schema = 'public' ORDER BY table_name, grantee, privilege_type",
    "SELECT schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check FROM pg_policies ORDER BY tablename, policyname",
    "SELECT oid, polname, polrelid, polcmd, polpermissive, polroles FROM pg_policy ORDER BY oid",
    "SELECT objoid, classoid, objsubid, description FROM pg_description ORDER BY objoid, objsubid",
    "SELECT objoid, classoid, description FROM pg_shdescription ORDER BY objoid",
    "SELECT oid, fdwname, fdwowner, fdwhandler, fdwvalidator FROM pg_foreign_data_wrapper ORDER BY oid",
    "SELECT oid, srvname, srvowner, srvfdw, srvtype, srvversion FROM pg_foreign_server ORDER BY oid",
    "SELECT oid, pubname, pubowner, puballtables, pubinsert, pubupdate, pubdelete, pubtruncate, pubviaroot FROM pg_publication ORDER BY oid",
    "SELECT schemaname, tablename, tableowner, rowsecurity FROM pg_tables ORDER BY tablename",
};

/// Every probe answers identically on the primary and the replay.
fn sameState() !void {
    const role = currentRole();
    forceRole(0);
    defer forceRole(role);
    for (state_probes) |probe| {
        const left = try query(&db, probe);
        var copy: [16384]u8 = undefined;
        @memcpy(copy[0..left.len], left);
        const right = try query(&replica, probe);
        if (!std.mem.eql(u8, copy[0..left.len], right)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, copy[0..left.len], right });
        try check(std.mem.eql(u8, copy[0..left.len], right));
    }
    try check(db.tableCount() == replica.tableCount());
    try check(db.oid_counter == replica.oid_counter);
}

fn reset() !void {
    db = .{};
    replica = .{};
    try run("CREATE TABLE tdd_a(id INT PRIMARY KEY,g INT,v INT)");
    try run("INSERT INTO tdd_a VALUES(1,1,10),(2,1,20),(3,2,30),(4,2,NULL)");
    try run("CREATE TABLE tdd_b(id INT PRIMARY KEY,v INT)");
    try run("INSERT INTO tdd_b VALUES(1,11),(3,33),(5,55)");
}

fn roleOid(name: []const u8) !u32 {
    var source_buffer: [128]u8 = undefined;
    const source = try std.fmt.bufPrint(&source_buffer, "SELECT oid FROM pg_roles WHERE rolname = '{s}'", .{name});
    const role = currentRole();
    forceRole(0);
    defer forceRole(role);
    const text = try query(&db, source);
    return std.fmt.parseInt(u32, text, 10);
}

/// Materialized views of roles other than superusers (viewsdml #464 and
/// security #458 together): CREATE on the schema suffices, the query runs
/// with the creator's privileges (a relation it cannot read is refused at
/// CREATE and at REFRESH), and readers granted SELECT on the materialized
/// view see its rows without any right on the relations under it.
fn ownedMaterializedViews() !void {
    try run("CREATE SCHEMA pm_schema");
    try run("GRANT ALL ON SCHEMA pm_schema TO public");
    try run("CREATE ROLE pm_owner");
    try run("CREATE ROLE pm_reader");
    try run("CREATE TABLE pm_schema.pm_secret (a INTEGER, b TEXT)");
    try run("INSERT INTO pm_schema.pm_secret VALUES (1, 'x')");
    try as("pm_owner");
    try run("CREATE TABLE pm_schema.pm_base (a INTEGER, b TEXT)");
    try run("INSERT INTO pm_schema.pm_base VALUES (1, 'one'), (2, 'two'), (3, 'three')");
    try run("CREATE MATERIALIZED VIEW pm_schema.pm1 AS SELECT a, b FROM pm_schema.pm_base WHERE a > 1");
    try expect("SELECT a FROM pm_schema.pm1 ORDER BY a", "2;3");
    try failsMessage("CREATE MATERIALIZED VIEW pm_schema.pm_steal AS SELECT * FROM pm_schema.pm_secret", error.InsufficientPrivilege, "permission denied for table pm_secret");
    try run("CREATE MATERIALIZED VIEW pm_schema.pm_empty AS SELECT * FROM pm_schema.pm_base WITH NO DATA");
    try run("GRANT SELECT ON pm_schema.pm1 TO pm_reader");
    try as("pm_reader");
    try failsMessage("SELECT * FROM pm_schema.pm_base", error.InsufficientPrivilege, "permission denied for table pm_base");
    try expect("SELECT a FROM pm_schema.pm1 ORDER BY a", "2;3");
    // REFRESH runs the query as the owner and sees the owner's new rows.
    try as("pm_owner");
    try run("INSERT INTO pm_schema.pm_base VALUES (4, 'four')");
    try run("REFRESH MATERIALIZED VIEW pm_schema.pm1");
    try run("REFRESH MATERIALIZED VIEW pm_schema.pm_empty");
    try expect("SELECT count(*) FROM pm_schema.pm_empty", "4");
    try as("pm_reader");
    try expect("SELECT a FROM pm_schema.pm1 ORDER BY a", "2;3;4");
    try as("ramsql");
    try run("DROP SCHEMA pm_schema CASCADE");
    try run("DROP ROLE pm_owner");
    try run("DROP ROLE pm_reader");
}

/// REFRESH MATERIALIZED VIEW runs its query as the view's owner inside a
/// security-restricted operation (matview.c refresh_matview;
/// privileges.sql's sro_mv): no WITH HOLD cursor (portalcmds.c) and no
/// type in a temporary schema (typecmds.c), 42501 both.
fn refreshRestricted() !void {
    try run("CREATE SCHEMA sro_s");
    try run("GRANT ALL ON SCHEMA sro_s TO public");
    try run("CREATE ROLE sro_owner");
    try as("sro_owner");
    try run("CREATE FUNCTION sro_s.sro_who() RETURNS text LANGUAGE sql AS 'SELECT current_user::text'");
    try run("CREATE MATERIALIZED VIEW sro_s.sro_mv AS SELECT sro_s.sro_who() AS who WITH NO DATA");
    try as("ramsql");
    try run("REFRESH MATERIALIZED VIEW sro_s.sro_mv");
    try expect("SELECT who FROM sro_s.sro_mv", "sro_owner");
    try expect("SELECT current_user::text", "ramsql");
    try run("CREATE OR REPLACE FUNCTION sro_s.sro_who() RETURNS text LANGUAGE sql AS 'DECLARE c CURSOR WITH HOLD FOR SELECT 1; SELECT current_user::text'");
    try failsMessage("REFRESH MATERIALIZED VIEW sro_s.sro_mv", error.InsufficientPrivilege, "cannot create a cursor WITH HOLD within security-restricted operation");
    try run("CREATE OR REPLACE FUNCTION sro_s.sro_who() RETURNS text LANGUAGE sql AS 'CREATE DOMAIN pg_temp.sro_domain AS pg_catalog.int4; SELECT current_user::text'");
    try failsMessage("REFRESH MATERIALIZED VIEW sro_s.sro_mv", error.InsufficientPrivilege, "cannot create a type in a temporary schema within security-restricted operation");
    try run("CREATE OR REPLACE FUNCTION sro_s.sro_who() RETURNS text LANGUAGE sql AS 'CREATE TYPE pg_temp.sro_enum AS ENUM (''x''); SELECT current_user::text'");
    try failsMessage("REFRESH MATERIALIZED VIEW sro_s.sro_mv", error.InsufficientPrivilege, "cannot create a type in a temporary schema within security-restricted operation");
    try expect("SELECT current_user::text", "ramsql");
    try run("DROP SCHEMA sro_s CASCADE");
    try run("DROP ROLE sro_owner");
}

/// CREATE MATERIALIZED VIEW and REFRESH run the query under
/// RestrictSearchPath (namespace.sql's test_maint_search_path): search_path
/// reads pg_catalog, pg_temp inside, the session's again after; CREATE
/// TABLE AS keeps the session's.
fn restrictedSearchPath() !void {
    try run("CREATE SCHEMA rsp");
    try run("SET search_path = rsp");
    try run("CREATE MATERIALIZED VIEW rsp.mv AS SELECT current_setting('search_path') AS p");
    try expect("SELECT p FROM rsp.mv", "pg_catalog, pg_temp");
    try run("REFRESH MATERIALIZED VIEW rsp.mv");
    try expect("SELECT p FROM rsp.mv", "pg_catalog, pg_temp");
    try run("CREATE TABLE rsp.t AS SELECT current_setting('search_path') AS p");
    try expect("SELECT p FROM rsp.t", "rsp");
    try expect("SELECT current_setting('search_path')", "rsp");
    try run("RESET search_path");
    try run("DROP SCHEMA rsp CASCADE");
}

/// SET ROLE as the session's setting (RESET ROLE for the bootstrap user).
/// Views of roles other than superusers: CREATE on the schema suffices;
/// a view reads its relations with its owner's privileges and row
/// security (security_invoker: the reader's).
fn ownedViews() !void {
    try run("CREATE SCHEMA pv_schema");
    try run("GRANT ALL ON SCHEMA pv_schema TO public");
    try run("CREATE ROLE pv_owner");
    try run("CREATE ROLE pv_reader");
    try run("CREATE TABLE pv_schema.pv_secret (a INTEGER, b TEXT)");
    try run("INSERT INTO pv_schema.pv_secret VALUES (1, 'x'), (2, 'y')");
    try as("pv_owner");
    try run("CREATE TABLE pv_schema.pv_base (a INTEGER, b TEXT)");
    try run("INSERT INTO pv_schema.pv_base VALUES (1, 'one'), (2, 'two'), (3, 'three')");
    try run("CREATE VIEW pv_schema.pv1 AS SELECT * FROM pv_schema.pv_base");
    try run("CREATE VIEW pv_schema.pv2 WITH (security_barrier) AS SELECT * FROM pv_schema.pv_base WHERE a > 1 WITH CHECK OPTION");
    try run("CREATE VIEW pv_schema.pv_inv WITH (security_invoker) AS SELECT * FROM pv_schema.pv_base");
    // A view over a relation its owner cannot read is refused when used.
    try run("CREATE VIEW pv_schema.pv_steal AS SELECT * FROM pv_schema.pv_secret");
    try failsMessage("SELECT * FROM pv_schema.pv_steal", error.InsufficientPrivilege, "permission denied for table pv_secret");
    try run("GRANT SELECT ON pv_schema.pv1, pv_schema.pv2, pv_schema.pv_inv, pv_schema.pv_steal TO pv_reader");
    try as("pv_reader");
    try failsMessage("SELECT * FROM pv_schema.pv_base", error.InsufficientPrivilege, "permission denied for table pv_base");
    try expect("SELECT a FROM pv_schema.pv1 ORDER BY a", "1;2;3");
    try expect("SELECT a FROM pv_schema.pv2 ORDER BY a", "2;3");
    try failsMessage("SELECT * FROM pv_schema.pv_inv", error.InsufficientPrivilege, "permission denied for table pv_base");
    try failsMessage("SELECT * FROM pv_schema.pv_steal", error.InsufficientPrivilege, "permission denied for table pv_secret");
    // Row security through the view applies to its owner (FORCE: the
    // owner too), through a security_invoker view to the reader.
    try as("pv_owner");
    try run("GRANT SELECT ON pv_schema.pv_base TO pv_reader");
    try run("ALTER TABLE pv_schema.pv_base ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY pv_p ON pv_schema.pv_base USING (b = current_user OR a = 1)");
    try as("pv_reader");
    try expect("SELECT a FROM pv_schema.pv1 ORDER BY a", "1;2;3");
    try expect("SELECT a FROM pv_schema.pv_inv ORDER BY a", "1");
    try as("pv_owner");
    try run("ALTER TABLE pv_schema.pv_base FORCE ROW LEVEL SECURITY");
    try as("pv_reader");
    try expect("SELECT a FROM pv_schema.pv1 ORDER BY a", "1");
    try as("ramsql");
    try run("DROP SCHEMA pv_schema CASCADE");
    try run("DROP ROLE pv_owner");
    try run("DROP ROLE pv_reader");
}

/// ExecBuildSlotPartitionKeyDescription (insert.sql key_desc): the
/// failing row's key is shown only to a role that may SELECT the table
/// or every key column; never for an expression key.
fn partitionKeyDescription() !void {
    try run("CREATE ROLE kd_user");
    try run("CREATE TABLE kd (a INTEGER, b INTEGER) PARTITION BY LIST ((a + 0))");
    try run("CREATE TABLE kd_1 PARTITION OF kd FOR VALUES IN (1) PARTITION BY RANGE (b)");
    try run("GRANT SELECT (a) ON kd_1 TO kd_user");
    try run("GRANT INSERT ON kd TO kd_user");
    try as("kd_user");
    try keyDetail("INSERT INTO kd VALUES (1, 1)", "no partition of relation \"kd_1\" found for row", "");
    try as("ramsql");
    try run("GRANT SELECT (b) ON kd_1 TO kd_user");
    try as("kd_user");
    try keyDetail("INSERT INTO kd VALUES (1, 1)", "no partition of relation \"kd_1\" found for row", "Partition key of the failing row contains (b) = (1).");
    try keyDetail("INSERT INTO kd VALUES (2, 1)", "no partition of relation \"kd\" found for row", "");
    try as("ramsql");
    try keyDetail("INSERT INTO kd VALUES (2, 1)", "no partition of relation \"kd\" found for row", "Partition key of the failing row contains ((a + 0)) = (2).");
    try run("REVOKE ALL ON kd FROM kd_user");
    try run("REVOKE ALL ON kd_1 FROM kd_user");
    try run("DROP TABLE kd");
    try run("DROP ROLE kd_user");
}

fn keyDetail(source: []const u8, message: []const u8, detail: []const u8) !void {
    try failsMessage(source, error.CheckViolation, message);
    const report = db.errorReport(error.CheckViolation) orelse return error.CatalogSecurityContractFailed;
    if (!std.mem.eql(u8, report.text(.detail), detail)) std.debug.print("{s}: detail \"{s}\" want \"{s}\"\n", .{ source, report.text(.detail), detail });
    try check(std.mem.eql(u8, report.text(.detail), detail));
}

fn as(name: []const u8) !void {
    var source_buffer: [96]u8 = undefined;
    const source = if (std.mem.eql(u8, name, "ramsql")) "RESET ROLE" else try std.fmt.bufPrint(&source_buffer, "SET ROLE {s}", .{name});
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(result.command == .set or result.command == .reset);
}

/// The session's SET ROLE value, set directly around probes.
fn currentRole() u32 {
    return db.default_session_state.values.role;
}

fn forceRole(role: u32) void {
    db.default_session_state.values.role = role;
    db.default_session_state.base.role = role;
}

/// Column names, type OIDs and typmods of a result.
fn metadata(source: []const u8, names: []const []const u8, oids: []const u32) !void {
    var result: DB.Result = .{};
    try db.execute(source, &result);
    try check(result.column_count == names.len);
    for (names, oids, 0..) |name, oid, index| {
        try same(result.column_names[index].slice(), name);
        try check(sql.typeOid(result.column_types[index]) == oid);
        try check(result.column_typmods[index] == -1);
    }
}

// ---- the oracle programs ------------------------------------------------------

/// The seven programs as the core driver runs them: one transaction over
/// the base fixture (PG.TYPE.ENUM_DOMAIN_COMPOSITE is not implemented).
fn oraclePrograms() !void {
    const programs = [_]struct { statements: []const []const u8, last: []const u8, name: []const u8, oid: u32 }{
        .{ .statements = &.{}, .last = "information_schema;pg_catalog;pg_toast;public", .name = "SELECT nspname FROM pg_namespace ORDER BY nspname", .oid = 19 },
        .{ .statements = &.{}, .last = "plpgsql", .name = "SELECT extname FROM pg_extension ORDER BY extname", .oid = 19 },
        .{ .statements = &.{}, .last = "", .name = "SELECT pubname FROM pg_publication ORDER BY pubname", .oid = 19 },
        .{ .statements = &.{"COMMENT ON TABLE tdd_a IS 'tdd'"}, .last = "tdd", .name = "SELECT obj_description('tdd_a'::regclass)", .oid = 25 },
        .{ .statements = &.{ "CREATE FOREIGN DATA WRAPPER tdd_fdw", "CREATE SERVER tdd_server FOREIGN DATA WRAPPER tdd_fdw" }, .last = "tdd_server", .name = "SELECT srvname FROM pg_foreign_server WHERE srvname='tdd_server'", .oid = 19 },
        .{ .statements = &.{ "ALTER TABLE tdd_a ENABLE ROW LEVEL SECURITY", "CREATE POLICY tdd_policy ON tdd_a USING(id>1)" }, .last = "tdd_policy", .name = "SELECT policyname FROM pg_policies WHERE policyname='tdd_policy'", .oid = 19 },
        .{ .statements = &.{ "CREATE ROLE ramsql_tdd_role", "GRANT SELECT ON tdd_a TO ramsql_tdd_role", "REVOKE SELECT ON tdd_a FROM ramsql_tdd_role", "DROP ROLE ramsql_tdd_role" }, .last = "", .name = "", .oid = 0 },
    };
    for (programs) |program| {
        try reset();
        const tx = try db.begin();
        for (program.statements) |source| try statement(tx, source);
        if (program.name.len != 0) {
            var result: DB.Result = .{};
            try db.statement(tx, program.name, &result, .{});
            try check(result.column_count == 1);
            try check(sql.typeOid(result.column_types[0]) == program.oid and result.column_typmods[0] == -1);
            try same(try renderResult(DB, &result), program.last);
        }
        db.abort(tx);
        try check(db.usage().pending_versions == 0);
    }
    // Column names and command tags of the programs.
    try reset();
    try metadata("SELECT obj_description('tdd_a'::regclass)", &.{"obj_description"}, &.{25});
    try metadata("SELECT nspname FROM pg_namespace", &.{"nspname"}, &.{19});
    try metadata("SELECT policyname FROM pg_policies", &.{"policyname"}, &.{19});
    const tags = [_]struct { source: []const u8, tag: sql.CommandTag }{
        .{ .source = "CREATE ROLE tag_role", .tag = .create_role },
        .{ .source = "GRANT SELECT ON tdd_a TO tag_role", .tag = .grant },
        .{ .source = "REVOKE SELECT ON tdd_a FROM tag_role", .tag = .revoke },
        .{ .source = "ALTER TABLE tdd_a ENABLE ROW LEVEL SECURITY", .tag = .alter_table },
        .{ .source = "CREATE POLICY tag_policy ON tdd_a USING (id > 1)", .tag = .create_policy },
        .{ .source = "COMMENT ON TABLE tdd_a IS 'tdd'", .tag = .comment },
        .{ .source = "CREATE FOREIGN DATA WRAPPER tag_fdw", .tag = .create_foreign_data_wrapper },
        .{ .source = "CREATE SERVER tag_server FOREIGN DATA WRAPPER tag_fdw", .tag = .create_server },
        .{ .source = "CREATE PUBLICATION tag_publication", .tag = .create_publication },
        .{ .source = "DROP POLICY tag_policy ON tdd_a", .tag = .drop_policy },
        .{ .source = "DROP ROLE tag_role", .tag = .drop_role },
    };
    for (tags) |entry| {
        const result = try replicate(entry.source);
        try check(result.command == entry.tag and result.column_count == 0 and result.affected_rows == 0);
    }
    try sameState();
}

// ---- namespaces and extensions --------------------------------------------------

fn namespacesAndExtensions() !void {
    try reset();
    try expect("SELECT oid, nspname FROM pg_namespace ORDER BY oid", "11|pg_catalog;99|pg_toast;2200|public;13000|information_schema");
    try expect("SELECT schema_name FROM information_schema.schemata ORDER BY schema_name", "information_schema;pg_catalog;pg_toast;public");
    // pg_toast is not writable (42501, heap_create: "permission denied to
    // create", as pg_catalog) and never dropped.
    try rejects("CREATE TABLE pg_toast.t (id INT)", error.InsufficientPrivilege, "SELECT COUNT(*) FROM pg_class WHERE relnamespace = 99 AND relname = 't'", "0");
    try rejects("DROP SCHEMA pg_toast", error.UnsupportedStatement, "SELECT COUNT(*) FROM pg_namespace", "4");
    // pg_ names are reserved (42939; native PostgreSQL 18.7).
    try rejects("CREATE SCHEMA pg_toast", error.ReservedName, "SELECT COUNT(*) FROM pg_namespace", "4");
    try fails("SELECT * FROM pg_toast.t", error.TableNotFound);
    // plpgsql: catalog-only (extension lifecycle is not provided).
    try expect("SELECT extname, extowner, extnamespace, extrelocatable, extversion, extconfig, extcondition FROM pg_extension", "plpgsql|10|11|f|1.0|NULL|NULL");
    try metadata("SELECT oid, extname, extconfig FROM pg_extension", &.{ "oid", "extname", "extconfig" }, &.{ 26, 19, 1028 });
    const extension_query = "SELECT x.tableoid, x.oid, x.extname, n.nspname, x.extrelocatable, x.extversion, x.extconfig, x.extcondition FROM pg_extension x JOIN pg_namespace n ON n.oid = x.extnamespace";
    try expect(extension_query, "3079|13001|plpgsql|pg_catalog|f|1.0|NULL|NULL");
    try metadata(extension_query, &.{ "tableoid", "oid", "extname", "nspname", "extrelocatable", "extversion", "extconfig", "extcondition" }, &.{ 26, 26, 19, 19, 16, 25, 1028, 1009 });
    try expect("SELECT n.tableoid, x.tableoid FROM pg_namespace n LEFT JOIN pg_extension x ON x.extnamespace = n.oid WHERE n.nspname = 'public'", "2615|NULL");
    try expect("SELECT x.tableoid, x.extension_id FROM pg_extension AS x(extension_id)", "3079|13001");
    try expect("SELECT (SELECT x.tableoid) FROM pg_extension x", "3079");
    try expect("SELECT tableoid, count(*) FROM pg_extension GROUP BY tableoid ORDER BY tableoid", "3079|1");
    try expect("SELECT tableoid FROM pg_extension WHERE tableoid = 3079::oid", "3079");
    try expect("SELECT tableoid, count(tableoid) OVER () FROM pg_extension", "3079|1");
    try metadata("SELECT x.* FROM pg_extension x", &.{ "oid", "extname", "extowner", "extnamespace", "extrelocatable", "extversion", "extconfig", "extcondition" }, &.{ 26, 19, 26, 26, 16, 25, 1028, 1009 });
    try fails("SELECT tableoid FROM pg_extension x CROSS JOIN pg_namespace n", error.ColumnNotFound);
    try fails("SELECT tableoid FROM pg_extension x, pg_namespace n", error.AmbiguousColumn);
    try expect("SELECT x.tableoid FROM pg_extension x JOIN (SELECT 1) q ON tableoid = 3079::oid", "3079");
    try expect("SELECT tableoid FROM pg_extension x, (SELECT 1) a CROSS JOIN (SELECT 2) b", "3079");
    try fails("SELECT tableoid, count(*) FROM pg_extension", error.GroupingError);
    try fails("SELECT tableoid FROM pg_settings", error.ColumnNotFound);
    try fails("SELECT v.tableoid FROM (SELECT oid FROM pg_extension) v", error.ColumnNotFound);
    try rejects("CREATE EXTENSION plpgsql", error.DuplicateObject, "SELECT COUNT(*) FROM pg_extension", "1");
    const noop = try replicate("CREATE EXTENSION IF NOT EXISTS plpgsql");
    try check(noop.command == .create_extension);
    // pg_trgm, uuid-ossp and pgcrypto are installable since the functions lane (B12 wave 7).
    try rejects("CREATE EXTENSION hstore", error.UnsupportedStatement, "SELECT COUNT(*) FROM pg_extension", "1");
    try rejects("DROP EXTENSION plpgsql", error.UnsupportedStatement, "SELECT COUNT(*) FROM pg_extension", "1");
    try rejects("COMMENT ON EXTENSION plpgsql IS 'x'", error.UnsupportedStatement, "SELECT COUNT(*) FROM pg_description WHERE classoid NOT IN (2601, 2617)", "0");
    try sameState();
}

fn namespaceOwners() !void {
    try reset();
    try run("CREATE SCHEMA legacy_owner");
    try check(record[8] == 19);
    try expect("SELECT nspowner FROM pg_namespace WHERE nspname='legacy_owner'", "10");
    try metadata("SELECT nspowner FROM pg_namespace", &.{"nspowner"}, &.{26});
    try run("CREATE ROLE schema_owner SUPERUSER");
    const owner_oid = try roleOid("schema_owner");
    try as("schema_owner");
    const abandoned = try db.begin();
    try statement(abandoned, "CREATE SCHEMA abandoned_owner");
    db.abort(abandoned);
    try expect("SELECT nspowner FROM pg_namespace WHERE nspname='abandoned_owner'", "");

    var out: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges("CREATE SCHEMA owned_namespace", &out, &record, &used, null, null);
    try check(record[8] == 19);
    const owner_offset: usize = 14 + @as(usize, record[13]);
    try check(owner_offset + 4 == used);
    try check(std.mem.readInt(u32, record[owner_offset..][0..4], .little) == owner_oid);
    const before = replica.csn;
    try replayFails(record[0 .. used - 1], error.InvalidChangeRecord);
    std.mem.writeInt(u32, record[owner_offset..][0..4], 0, .little);
    try replayFails(record[0..used], error.ChangeRecordConflict);
    try check(replica.csn == before);
    std.mem.writeInt(u32, record[owner_offset..][0..4], owner_oid, .little);
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 1;
    try sameState();

    try as("ramsql");
    const owner_query = "SELECT r.rolname FROM pg_namespace n JOIN pg_roles r ON r.oid = n.nspowner WHERE n.nspname = 'owned_namespace'";
    try rejects("DROP ROLE schema_owner", error.DependentObjects, owner_query, "schema_owner");
    try run("ALTER ROLE schema_owner RENAME TO renamed_owner");
    try run("ALTER ROLE renamed_owner NOSUPERUSER");
    try expect(owner_query, "renamed_owner");
    try as("renamed_owner");
    try run("COMMENT ON SCHEMA owned_namespace IS 'owner comment'");
    try as("ramsql");
    try run("CREATE ROLE unrelated_user");
    try as("unrelated_user");
    try fails("DROP SCHEMA owned_namespace", error.InsufficientPrivilege);
    try as("renamed_owner");
    var dropped_schema: [4096]u8 = undefined;
    var drop_len: usize = 0;
    try db.executeChanges("DROP SCHEMA owned_namespace", &out, &dropped_schema, &drop_len, null, null);
    try as("ramsql");
    used = 0;
    try db.executeChanges("DROP ROLE renamed_owner", &out, &record, &used, null, null);
    try replayFails(record[0..used], error.ChangeRecordConflict);
    try same(try query(&replica, owner_query), "renamed_owner");
    try replica.applyChangeRecord(dropped_schema[0..drop_len], &scratch);
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 2;
    try sameState();
}

// ---- comments -------------------------------------------------------------------

fn namespaceUsage() !void {
    try reset();
    try run("CREATE ROLE guest");
    try run("CREATE SCHEMA protected_ns");
    try run("CREATE TABLE protected_ns.items (id INT PRIMARY KEY)");
    try run("INSERT INTO protected_ns.items VALUES (31)");
    try run("GRANT SELECT, INSERT, UPDATE, DELETE ON protected_ns.items TO guest");
    try run("CREATE VIEW gate_view AS SELECT id FROM protected_ns.items");
    try run("GRANT SELECT ON gate_view TO guest");

    // Old op 15 and op 18 have no private-usage policy. Replay both
    // historical encodings without changing their owner or grants.
    var out: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges("CREATE SCHEMA legacy_boot", &out, &record, &used, null, null);
    try check(record[8] == 19);
    record[8] = 15;
    try replica.applyChangeRecord(record[0 .. used - 4], &scratch);
    records_applied += 1;
    try run("CREATE ROLE schema_super SUPERUSER");
    try as("schema_super");
    used = 0;
    try db.executeChanges("CREATE SCHEMA legacy_owned", &out, &record, &used, null, null);
    try check(record[8] == 19);
    record[8] = 18;
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 1;
    try as("ramsql");
    try run("CREATE TABLE legacy_boot.items (id INT PRIMARY KEY)");
    try run("CREATE TABLE legacy_owned.items (id INT PRIMARY KEY)");
    try run("INSERT INTO legacy_boot.items VALUES (11)");
    try run("INSERT INTO legacy_owned.items VALUES (12)");
    try run("GRANT SELECT ON legacy_boot.items, legacy_owned.items TO guest");

    try as("guest");
    try fails("SELECT id FROM protected_ns.items", error.InsufficientPrivilege);
    try fails("SELECT id FROM protected_ns.missing", error.InsufficientPrivilege);
    try fails("INSERT INTO protected_ns.items VALUES (32)", error.InsufficientPrivilege);
    try fails("UPDATE protected_ns.items SET id=32", error.InsufficientPrivilege);
    try fails("DELETE FROM protected_ns.items", error.InsufficientPrivilege);
    try fails("CREATE TABLE protected_ns.no_access(id INT)", error.InsufficientPrivilege);
    try fails("SELECT to_regclass('protected_ns.items')", error.InsufficientPrivilege);
    try expect("SELECT id FROM gate_view", "31");
    const guest = try roleOid("guest");
    replica.default_session_state.values.role = guest;
    replica.default_session_state.base.role = guest;
    try same(try query(&replica, "SELECT id FROM legacy_boot.items"), "11");
    try same(try query(&replica, "SELECT id FROM legacy_owned.items"), "12");
    if (replica.execute("SELECT id FROM protected_ns.items", &out)) |_| return error.ReplayNamespacePrivilegeLost else |err| try check(err == error.InsufficientPrivilege);
    replica.default_session_state.values.role = 0;
    replica.default_session_state.base.role = 0;
    try as("ramsql");
    try sameState();
}

fn namespaceGrants() !void {
    try reset();
    try run("CREATE ROLE usage_owner SUPERUSER");
    try run("CREATE ROLE usage_admin");
    try run("CREATE ROLE usage_guest");
    try as("usage_owner");
    try run("CREATE SCHEMA usage_ns");
    try run("CREATE TABLE usage_ns.data (id INT PRIMARY KEY)");
    try run("INSERT INTO usage_ns.data VALUES (77)");
    try run("GRANT SELECT ON usage_ns.data TO usage_owner, usage_admin, usage_guest");
    try as("ramsql");
    try run("ALTER ROLE usage_owner NOSUPERUSER");
    try run("GRANT usage_owner TO usage_admin");
    try as("usage_guest");
    const read = "SELECT id FROM usage_ns.data";
    try fails(read, error.InsufficientPrivilege);
    try fails("GRANT USAGE ON SCHEMA usage_ns TO CURRENT_ROLE", error.InsufficientPrivilege);

    try as("usage_admin");
    try expect(read, "77");
    try run("GRANT USAGE ON SCHEMA usage_ns TO usage_guest, usage_guest");
    try run("GRANT USAGE ON SCHEMA usage_ns TO usage_guest");
    try as("usage_guest");
    try expect(read, "77");
    const guest = try roleOid("usage_guest");
    replica.default_session_state.values.role = guest;
    replica.default_session_state.base.role = guest;
    try same(try query(&replica, read), "77");
    replica.default_session_state.values.role = 0;
    replica.default_session_state.base.role = 0;

    try as("ramsql");
    try fails("DROP ROLE usage_guest", error.DependentObjects);
    try as("usage_owner");
    try run("REVOKE USAGE ON SCHEMA usage_ns FROM usage_guest");
    try run("REVOKE USAGE ON SCHEMA usage_ns FROM CURRENT_ROLE");
    try fails(read, error.InsufficientPrivilege);
    try run("GRANT USAGE ON SCHEMA usage_ns TO CURRENT_ROLE");
    try expect(read, "77");
    try run("GRANT USAGE ON SCHEMA usage_ns TO PUBLIC");
    try as("usage_guest");
    try expect(read, "77");
    try as("usage_owner");
    try run("REVOKE USAGE ON SCHEMA usage_ns FROM PUBLIC");
    // CREATE, grant options and CASCADE on schemas (privileges lane, wave 5).
    try run("GRANT CREATE ON SCHEMA usage_ns TO usage_guest");
    try run("GRANT USAGE ON SCHEMA usage_ns TO usage_guest WITH GRANT OPTION");
    try run("REVOKE USAGE ON SCHEMA usage_ns FROM usage_guest CASCADE");
    try run("REVOKE CREATE ON SCHEMA usage_ns FROM usage_guest");
    try as("usage_guest");
    try fails(read, error.InsufficientPrivilege);
    replica.default_session_state.values.role = guest;
    replica.default_session_state.base.role = guest;
    var out: DB.Result = .{};
    if (replica.execute(read, &out)) |_| return error.ReplayNamespacePrivilegeLost else |err| try check(err == error.InsufficientPrivilege);
    replica.default_session_state.values.role = 0;
    replica.default_session_state.base.role = 0;
    try as("ramsql");
    try sameState();
}

fn aclState(target: *const DB, snap: DB.Snapshot) !bool {
    const scope = target.catalog.findSchema("acl_state", snap) orelse return error.NamespaceMissing;
    return target.catalog_objects.findKey(&.{ .kind = .schema_acl_state, .target = scope.oid }, snap) != null;
}

fn expectAclState(label: []const u8, expected: bool) !void {
    const actual = try aclState(&db, .{ .csn = db.csn });
    try check(actual == expected);
    try check(try aclState(&replica, .{ .csn = replica.csn }) == actual);
    std.debug.print("acl state {s}={d}\n", .{ label, @intFromBool(actual) });
}

fn namespaceAclMaterialization() !void {
    try reset();
    try run("CREATE ROLE acl_guest");
    try run("CREATE SCHEMA acl_state");
    try expectAclState("fresh", false);
    const noop_revoke = "REVOKE USAGE ON SCHEMA acl_state FROM acl_guest";
    const original: DB.Snapshot = .{ .csn = db.csn };
    const pending = try db.begin();
    try statement(pending, noop_revoke);
    const own: DB.Snapshot = .{ .csn = db.csn, .slot = pending, .epoch = db.txs[pending].epoch, .cid = db.txs[pending].cid +% 1 };
    const own_state = try aclState(&db, own);
    try check(own_state);
    std.debug.print("acl state own={d}\n", .{@intFromBool(own_state)});
    try expectAclState("other", false);
    db.abort(pending);
    try expectAclState("rollback", false);

    const records_before = records_applied;
    try run(noop_revoke);
    try check(records_applied == records_before + 1);
    try check(record[8] == 70 and record[9] == 17);
    try check(!try aclState(&db, original));
    try expectAclState("committed_noop", true);
    try run("GRANT USAGE ON SCHEMA acl_state TO acl_guest");
    try run(noop_revoke);
    try expectAclState("returned_default", true);
    try run("DROP ROLE acl_guest");

    const scope = db.catalog.findSchema("acl_state", .{ .csn = db.csn }) orelse return error.NamespaceMissing;
    // owner, flags, grant flags, name count, role count, text length and split.
    const state_tail = [_]u8{ 10, 0, 0, 0 } ++ [_]u8{0} ** 14;
    var invalid: [256]u8 = undefined;
    try replayFails(objectRecord(&invalid, 70, 17, 0, scope.oid, 0, 0, state_tail[0 .. state_tail.len - 1]), error.InvalidChangeRecord);
    try replayFails(objectRecord(&invalid, 70, 17, 0, scope.oid, 0, 0, &state_tail), error.ChangeRecordConflict);
    try replayFails(objectRecord(&invalid, 70, 17, 0, 99999, 0, 0, &state_tail), error.ChangeRecordConflict);
    try replayFails(objectRecord(&invalid, 70, 17, 0, scope.oid, 1, 0, &state_tail), error.InvalidChangeRecord);
    try expectAclState("replayed", true);

    try run("DROP SCHEMA acl_state");
    try check(db.catalog_objects.findKey(&.{ .kind = .schema_acl_state, .target = scope.oid }, .{ .csn = db.csn }) == null);
    try check(replica.catalog_objects.findKey(&.{ .kind = .schema_acl_state, .target = scope.oid }, .{ .csn = replica.csn }) == null);
    try run("CREATE SCHEMA acl_state");
    try expectAclState("recreated", false);
}

fn schemaDependencies() !void {
    try reset();
    try run("CREATE SCHEMA view_space");
    try run("CREATE VIEW view_space.drop_view_probe AS SELECT id FROM tdd_a");
    try rejects("DROP SCHEMA view_space", error.DependentObjects, "SELECT COUNT(*) FROM view_space.drop_view_probe", "4");
    try run("CREATE MATERIALIZED VIEW view_space.drop_mat_probe AS SELECT id FROM tdd_b");
    const schema_rows = "SELECT COUNT(*) FROM pg_namespace WHERE nspname = 'view_space'";
    const view_rows = "SELECT COUNT(*) FROM pg_class WHERE relname IN ('drop_view_probe','drop_mat_probe')";
    const aborting = try db.begin();
    try statement(aborting, "DROP SCHEMA view_space CASCADE");
    try same(try rows(aborting, schema_rows), "0");
    try same(try rows(aborting, view_rows), "0");
    db.abort(aborting);
    try expect(schema_rows, "1");
    try expect(view_rows, "2");
    try run("DROP SCHEMA view_space CASCADE");
    try expect(schema_rows, "0");
    try expect(view_rows, "0");
    try same(try query(&replica, schema_rows), "0");
    try same(try query(&replica, view_rows), "0");

    try run("CREATE SCHEMA late_space");
    const older = try db.begin();
    try db.beginModes(older, .{ .isolation = .repeatable_read });
    const base_rows = "SELECT COUNT(*) FROM tdd_a";
    try same(try rows(older, base_rows), "4");
    try run("CREATE TABLE late_space.new_table(id INT)");
    try statementFails(older, "DROP SCHEMA late_space", error.DependentObjects);
    db.abort(older);
    try expect("SELECT COUNT(*) FROM late_space.new_table", "0");

    const cascading = try db.begin();
    try db.beginModes(cascading, .{ .isolation = .repeatable_read });
    try same(try rows(cascading, base_rows), "4");
    try run("CREATE VIEW late_space.new_view AS SELECT id FROM tdd_a");
    try statement(cascading, "DROP SCHEMA late_space CASCADE");
    try commit(cascading);
    const late_rows = "SELECT COUNT(*) FROM pg_class WHERE relname IN ('new_table','new_view')";
    try expect(late_rows, "0");
    try same(try query(&replica, late_rows), "0");

    try run("CREATE SCHEMA old_space");
    const stale_creator = try db.begin();
    try db.beginModes(stale_creator, .{ .isolation = .repeatable_read });
    try same(try rows(stale_creator, base_rows), "4");
    try run("DROP SCHEMA old_space");
    try statementFails(stale_creator, "CREATE TABLE old_space.stranded (id INT)", error.UndefinedSchema);
    db.abort(stale_creator);

    // An in-namespace foreign key: DROP SCHEMA ... CASCADE drops the
    // referencing table before the one it references (r7 security lane),
    // so no rewritten child is left outside the cascade as an orphan.
    try run("CREATE SCHEMA fk_space");
    try run("CREATE TABLE fk_space.father (id INT PRIMARY KEY)");
    try run("CREATE TABLE fk_space.child (id INT REFERENCES fk_space.father(id))");
    const fk_rows = "SELECT COUNT(*) FROM pg_class WHERE relname IN ('father','child')";
    try run("INSERT INTO fk_space.father VALUES (7)");
    try run("INSERT INTO fk_space.child VALUES (7)");
    try fails("INSERT INTO fk_space.child VALUES (8)", error.ForeignKeyViolation);
    try run("DROP SCHEMA fk_space CASCADE");
    try expect(fk_rows, "0");
    try sameState();
}

fn namespaceCreateAuthority() !void {
    try reset();
    try run("CREATE ROLE create_owner SUPERUSER");
    try run("CREATE ROLE create_member");
    try run("CREATE ROLE usage_only");
    try as("create_owner");
    try run("CREATE SCHEMA create_space");
    try as("ramsql");
    try run("ALTER ROLE create_owner NOSUPERUSER");
    try run("GRANT create_owner TO create_member");
    try run("GRANT USAGE ON SCHEMA create_space TO usage_only");

    try as("create_owner");
    try run("REVOKE USAGE ON SCHEMA create_space FROM CURRENT_ROLE");
    try run("CREATE TABLE create_space.owner_data (id INT NOT NULL)");
    try run("CREATE TABLE IF NOT EXISTS create_space.owner_data (id INT PRIMARY KEY)");
    try fails("CREATE TABLE create_space.denied_pk (id INT PRIMARY KEY)", error.InsufficientPrivilege);
    try fails("CREATE TABLE create_space.denied_unique (id INT UNIQUE)", error.InsufficientPrivilege);
    try fails("SELECT id FROM create_space.owner_data", error.InsufficientPrivilege);
    try run("GRANT USAGE ON SCHEMA create_space TO CURRENT_ROLE");
    try run("INSERT INTO create_space.owner_data VALUES (5)");
    try expect("SELECT id FROM create_space.owner_data", "5");

    try as("usage_only");
    try fails("CREATE TABLE create_space.denied (id INT)", error.InsufficientPrivilege);
    try fails("CREATE TABLE IF NOT EXISTS create_space.owner_data (id INT)", error.InsufficientPrivilege);
    try fails("CREATE TABLE public.denied (id INT)", error.InsufficientPrivilege);

    try as("create_member");
    try run("CREATE TABLE create_space.member_data (id INT PRIMARY KEY)");
    try run("INSERT INTO create_space.member_data VALUES (9)");
    try expect("SELECT id FROM create_space.member_data", "9");
    // PostgreSQL: CREATE TABLE AS needs CREATE on the schema and SELECT on
    // its sources, both held here (round 3: CTAS by non-superusers).
    try run("CREATE TABLE create_space.derived AS SELECT id FROM create_space.member_data");
    try expect("SELECT id FROM create_space.derived", "9");
    try run("DROP TABLE create_space.derived");

    try as("create_owner");
    try fails("SELECT id FROM create_space.member_data", error.InsufficientPrivilege);
    const owners = "SELECT tablename, tableowner FROM pg_tables WHERE schemaname = 'create_space' ORDER BY tablename";
    try expect(owners, "member_data|create_member;owner_data|create_owner");
    try same(try query(&replica, owners), "member_data|create_member;owner_data|create_owner");
    try as("ramsql");
    try fails("DROP ROLE create_member", error.DependentObjects);
    try as("create_member");
    try run("DROP TABLE create_space.member_data");
    try as("ramsql");
    try run("DROP ROLE create_member");
    try sameState();
}

fn comments() !void {
    try reset();
    // initdb's built-in descriptions (access methods, operators; r7
    // psqlmisc lane) are left out of the comment probes.
    const probe = "SELECT objoid = 'tdd_a'::regclass, classoid, objsubid, description FROM pg_description WHERE classoid NOT IN (2601, 2617) ORDER BY objoid, objsubid";
    try run("COMMENT ON TABLE tdd_a IS 'tdd'");
    try expect("SELECT obj_description('tdd_a'::regclass)", "tdd");
    try expect("SELECT obj_description('tdd_a'::regclass, 'pg_class')", "tdd");
    try expect("SELECT obj_description('tdd_a'::regclass, 'pg_namespace')", "NULL");
    try expect("SELECT obj_description('tdd_b'::regclass)", "NULL");
    try expect("SELECT obj_description(NULL)", "NULL");
    try run("COMMENT ON COLUMN tdd_a.v IS 'value column'");
    try run("COMMENT ON COLUMN public.tdd_a.g IS 'group'");
    try expect("SELECT col_description('tdd_a'::regclass, 3), col_description('tdd_a'::regclass, 2), col_description('tdd_a'::regclass, 1)", "value column|group|NULL");
    try expect(probe, "t|1259|0|tdd;t|1259|2|group;t|1259|3|value column");
    // A new comment replaces the old; NULL and '' remove it.
    try run("COMMENT ON TABLE tdd_a IS 'it''s replaced'");
    try expect("SELECT obj_description('tdd_a'::regclass)", "it's replaced");
    try run("COMMENT ON COLUMN tdd_a.g IS ''");
    try run("COMMENT ON COLUMN tdd_a.g IS NULL");
    try expect("SELECT col_description('tdd_a'::regclass, 2)", "NULL");
    try sameState();
    // Sequences, views, schemas, roles (shared) and policies.
    try run("CREATE SEQUENCE tdd_seq");
    try run("COMMENT ON SEQUENCE tdd_seq IS 'counter'");
    try expect("SELECT obj_description('tdd_seq'::regclass, 'pg_class')", "counter");
    try run("CREATE VIEW tdd_view AS SELECT id FROM tdd_a");
    try run("COMMENT ON VIEW tdd_view IS 'a view'");
    try run("COMMENT ON COLUMN tdd_view.id IS 'view column'");
    try expect("SELECT obj_description('tdd_view'::regclass), col_description('tdd_view'::regclass, 1)", "a view|view column");
    try run("CREATE SCHEMA tdd_schema");
    try run("COMMENT ON SCHEMA tdd_schema IS 'schema'");
    try run("COMMENT ON SCHEMA public IS 'standard public schema'");
    try expect("SELECT description FROM pg_description WHERE classoid = 2615 ORDER BY objoid", "standard public schema;schema");
    try expect("SELECT obj_description(2200, 'pg_namespace')", "standard public schema");
    try run("CREATE ROLE tdd_commented");
    try run("COMMENT ON ROLE tdd_commented IS 'a role'");
    const role = try roleOid("tdd_commented");
    var source_buffer: [128]u8 = undefined;
    try expect(try std.fmt.bufPrint(&source_buffer, "SELECT shobj_description({d}, 'pg_authid')", .{role}), "a role");
    // Role comments are shared: obj_description does not see them.
    try expect(try std.fmt.bufPrint(&source_buffer, "SELECT obj_description({d}), obj_description({d}, 'pg_authid')", .{ role, role }), "NULL|a role");
    try expect("SELECT classoid, description FROM pg_shdescription", "1260|a role");
    try run("CREATE POLICY tdd_policy ON tdd_a USING (id > 1)");
    try run("COMMENT ON POLICY tdd_policy ON tdd_a IS 'a policy'");
    try expect("SELECT d.description FROM pg_description d JOIN pg_policy p ON p.oid = d.objoid WHERE d.classoid = 3256", "a policy");
    try sameState();
    // Errors: 42P01, 42703, 42809, 3F000, 42704, 0A000; nothing changes.
    const count = "SELECT COUNT(*) FROM pg_description WHERE classoid NOT IN (2601, 2617)";
    try rejects("COMMENT ON TABLE missing IS 'x'", error.TableNotFound, count, "8");
    try rejects("COMMENT ON TABLE nosuch.tdd_a IS 'x'", error.UndefinedSchema, count, "8");
    try rejects("COMMENT ON COLUMN tdd_a.missing IS 'x'", error.ColumnNotFound, count, "8");
    try rejects("COMMENT ON VIEW tdd_a IS 'x'", error.WrongObjectType, count, "8");
    try rejects("COMMENT ON TABLE tdd_view IS 'x'", error.WrongObjectType, count, "8");
    try rejects("COMMENT ON SEQUENCE tdd_a IS 'x'", error.WrongObjectType, count, "8");
    try rejects("COMMENT ON SCHEMA nosuch IS 'x'", error.UndefinedSchema, count, "8");
    try rejects("COMMENT ON ROLE nosuch IS 'x'", error.UndefinedObject, count, "8");
    try rejects("COMMENT ON POLICY nosuch ON tdd_a IS 'x'", error.UndefinedObject, count, "8");
    try rejects("COMMENT ON SERVER nosuch IS 'x'", error.UndefinedObject, count, "8");
    // COMMENT ON INDEX: a table is not an index (42809).
    try rejects("COMMENT ON INDEX tdd_a IS 'x'", error.WrongObjectType, count, "8");
    // PostgreSQL: function f() does not exist (42883; routines lane).
    try rejects("COMMENT ON FUNCTION f() IS 'x'", error.UndefinedFunction, count, "8");
    try rejects("COMMENT ON TABLE tdd_a IS 42", error.Syntax, count, "8");
    // Transactional: an aborted COMMENT leaves the old one.
    const tx = try db.begin();
    try statement(tx, "COMMENT ON TABLE tdd_a IS 'uncommitted'");
    try same(try rows(tx, "SELECT obj_description('tdd_a'::regclass)"), "uncommitted");
    try expect("SELECT obj_description('tdd_a'::regclass)", "it's replaced");
    db.abort(tx);
    try expect("SELECT obj_description('tdd_a'::regclass)", "it's replaced");
    try check(db.usage().pending_versions == 0);
    // ALTER TABLE: column comments follow their column or go with it.
    try run("DROP VIEW tdd_view");
    try expect(count, "6");
    try run("ALTER TABLE tdd_a DROP COLUMN g");
    try expect("SELECT col_description('tdd_a'::regclass, 2), col_description('tdd_a'::regclass, 3)", "value column|NULL");
    try run("ALTER TABLE tdd_a ADD COLUMN w INT");
    try expect("SELECT col_description('tdd_a'::regclass, 2), col_description('tdd_a'::regclass, 3)", "value column|NULL");
    try sameState();
    // Dropping an object drops its comments (and a table's policies' comments).
    try run("DROP SEQUENCE tdd_seq");
    try run("DROP SCHEMA tdd_schema");
    try run("DROP ROLE tdd_commented");
    try expect("SELECT COUNT(*) FROM pg_shdescription", "0");
    try expect(count, "4");
    try run("DROP TABLE tdd_a");
    try expect("SELECT classoid, objsubid, description FROM pg_description WHERE classoid NOT IN (2601, 2617) ORDER BY description", "2615|0|standard public schema");
    try sameState();
}

// ---- roles and membership -------------------------------------------------------

fn roles() !void {
    try reset();
    const listing = "SELECT rolname, rolsuper, rolinherit, rolcreaterole, rolcreatedb, rolcanlogin, rolreplication, rolconnlimit, rolbypassrls FROM pg_roles WHERE rolname NOT LIKE 'pg\\_%' ORDER BY oid";
    try expect(listing, "ramsql|t|t|t|t|t|t|-1|t");
    try expect("SELECT current_user, session_user, current_role, user", "ramsql|ramsql|ramsql|ramsql");
    try metadata("SELECT current_user", &.{"current_user"}, &.{19});
    try run("CREATE ROLE r_plain");
    try run("CREATE USER r_user WITH CREATEDB CONNECTION LIMIT 3");
    try run("CREATE ROLE r_admin WITH CREATEROLE NOINHERIT LOGIN BYPASSRLS");
    try expect(listing, "ramsql|t|t|t|t|t|t|-1|t;r_plain|f|t|f|f|f|f|-1|f;r_user|f|t|f|t|t|f|3|f;r_admin|f|f|t|f|t|f|-1|t");
    try expect("SELECT COUNT(*) FROM pg_authid WHERE rolname LIKE 'r\\_%'", "3");
    try metadata("SELECT rolname, rolconnlimit, oid FROM pg_roles", &.{ "rolname", "rolconnlimit", "oid" }, &.{ 19, 23, 26 });
    // OIDs come from the database counter: each table took three (the
    // table, its primary index and, since the catalog lane of wave 6, its
    // primary key constraint), 16384..16389.
    try check(try roleOid("r_plain") == 16390 and try roleOid("r_user") == 16391 and try roleOid("r_admin") == 16392);
    try sameState();
    // 42710, 42939, 42601 (conflicting options), 0A000 (UNENCRYPTED
    // PASSWORD; passwords: test_sql_roles_auth.sig).
    const count = "SELECT COUNT(*) FROM pg_roles WHERE rolname NOT LIKE 'pg\\_%'";
    try rejects("CREATE ROLE r_plain", error.DuplicateObject, count, "4");
    try rejects("CREATE ROLE ramsql", error.DuplicateObject, count, "4");
    try rejects("CREATE ROLE public", error.ReservedName, count, "4");
    try rejects("CREATE ROLE pg_reader", error.ReservedName, count, "4");
    try rejects("CREATE ROLE r_bad SUPERUSER NOSUPERUSER", error.Syntax, count, "4");
    try rejects("CREATE ROLE r_bad UNENCRYPTED PASSWORD 'secret'", error.UnsupportedStatement, count, "4");
    // SYSID is accepted and ignored with a NOTICE (CreateOptRoleElem).
    try rejects("CREATE ROLE r_bad SYSID 5 SUPERUSER NOSUPERUSER", error.Syntax, count, "4");
    try rejects("CREATE ROLE r_bad VALID UNTIL 'never'", error.InvalidDatetimeFormat, count, "4");
    try rejects("CREATE ROLE r_bad IN ROLE nosuch", error.UndefinedObject, count, "4");
    try rejects("CREATE ROLE r_bad CONNECTION LIMIT -2", error.InvalidParameterValue, count, "4");
    // ALTER ROLE: attributes and rename.
    try run("ALTER ROLE r_plain WITH LOGIN CONNECTION LIMIT 5");
    try run("ALTER ROLE r_user RENAME TO r_renamed");
    try expect("SELECT rolname, rolcanlogin, rolconnlimit FROM pg_roles WHERE rolname IN ('r_plain', 'r_renamed') ORDER BY oid", "r_plain|t|5;r_renamed|t|3");
    try rejects("ALTER ROLE nosuch LOGIN", error.UndefinedObject, count, "4");
    try rejects("ALTER ROLE r_plain RENAME TO r_admin", error.DuplicateObject, count, "4");
    try rejects("ALTER ROLE r_plain RENAME TO pg_x", error.ReservedName, count, "4");
    try rejects("ALTER ROLE ramsql NOLOGIN", error.UnsupportedStatement, count, "4");
    try run("ALTER ROLE ramsql WITH SUPERUSER INHERIT CREATEROLE CREATEDB LOGIN REPLICATION BYPASSRLS");
    try sameState();
    // Membership: GRANT role TO role, IN ROLE, ADMIN OPTION, cycles (0LP01).
    try run("CREATE ROLE r_group");
    try run("CREATE ROLE r_member IN ROLE r_group");
    const result = try replicate("GRANT r_group TO r_plain WITH ADMIN OPTION");
    try check(result.command == .grant_role);
    const members = "SELECT g.rolname, m.rolname, a.admin_option FROM pg_auth_members a JOIN pg_roles g ON g.oid = a.roleid JOIN pg_roles m ON m.oid = a.member WHERE a.roleid >= 16384 ORDER BY a.oid";
    try expect(members, "r_group|r_member|f;r_group|r_plain|t");
    try expect("SELECT COUNT(*) FROM pg_auth_members WHERE grantor = 10 AND roleid >= 16384", "2");
    try rejects("GRANT r_plain TO r_group", error.InvalidGrantOperation, members, "r_group|r_member|f;r_group|r_plain|t");
    try rejects("GRANT r_group TO r_group", error.InvalidGrantOperation, members, "r_group|r_member|f;r_group|r_plain|t");
    try rejects("GRANT nosuch TO r_plain", error.UndefinedObject, members, "r_group|r_member|f;r_group|r_plain|t");
    try rejects("GRANT r_group TO nosuch", error.UndefinedObject, members, "r_group|r_member|f;r_group|r_plain|t");
    try run("REVOKE ADMIN OPTION FOR r_group FROM r_plain");
    try expect(members, "r_group|r_member|f;r_group|r_plain|f");
    const revoked = try replicate("REVOKE r_group FROM r_member");
    try check(revoked.command == .revoke_role);
    try expect(members, "r_group|r_plain|f");
    try sameState();
    // current_user follows SET ROLE (session_user stays); SHOW role and
    // current_setting('role') report it; RESET / NONE return to the
    // session user. SET ROLE is transactional like other settings.
    try as("r_plain");
    try expect("SELECT current_user, session_user", "r_plain|ramsql");
    try expect("SELECT current_setting('role')", "r_plain");
    try as("ramsql");
    try expect("SELECT current_user, current_setting('role')", "ramsql|none");
    try run("SET ROLE \"r_plain\"");
    try run("SET ROLE NONE");
    try expect("SELECT current_user", "ramsql");
    const in_tx = try db.begin();
    try statement(in_tx, "SET ROLE r_plain");
    try same(try rows(in_tx, "SELECT current_user"), "r_plain");
    db.abort(in_tx);
    try expect("SELECT current_user", "ramsql");
    const local_tx = try db.begin();
    try statement(local_tx, "SET LOCAL ROLE r_admin");
    try same(try rows(local_tx, "SELECT current_user"), "r_admin");
    try commit(local_tx);
    try expect("SELECT current_user", "ramsql");
    try fails("SET ROLE nosuch", error.InvalidSettingValue);
    const options = "SELECT admin_option, inherit_option, set_option FROM pg_auth_members WHERE roleid >= 16384";
    try run("GRANT r_group TO r_plain WITH ADMIN TRUE, INHERIT FALSE, SET FALSE GRANTED BY ramsql");
    try expect(options, "t|f|f");
    try rejects("GRANT r_plain TO r_group", error.InvalidGrantOperation, options, "t|f|f");
    try rejects("GRANT r_group TO r_plain WITH SET FALSE, SET TRUE", error.Syntax, options, "t|f|f");
    // PostgreSQL 16+: an explicit grantor needs ADMIN OPTION (checked against native 18.7).
    try rejects("GRANT r_group TO r_plain WITH ADMIN FALSE GRANTED BY r_member", error.InsufficientPrivilege, options, "t|f|f");
    try sameState();
    db.default_session_state.session_role = try roleOid("r_plain");
    try fails("SET ROLE r_group", error.InsufficientPrivilege);
    db.default_session_state.session_role = 10;
    try run("GRANT r_group TO r_plain WITH SET TRUE");
    try expect(options, "t|f|t");
    try run("GRANT r_group TO r_plain WITH ADMIN FALSE, INHERIT TRUE");
    try expect(options, "f|t|t");
    // The session user must be a member of the role it becomes.
    db.default_session_state.session_role = try roleOid("r_plain");
    try as("r_group");
    try expect("SELECT current_user, session_user", "r_group|r_plain");
    try fails("SET ROLE r_admin", error.InsufficientPrivilege);
    try as("ramsql");
    try expect("SELECT current_user", "r_plain");
    db.default_session_state.session_role = 10;
    try as("r_plain");
    // Non-superusers: CREATE ROLE needs CREATEROLE (42501).
    try rejects("CREATE ROLE r_denied", error.InsufficientPrivilege, count, "6");
    try as("r_admin");
    try rejects("CREATE ROLE r_denied SUPERUSER", error.InsufficientPrivilege, count, "6");
    try rejects("CREATE ROLE r_denied REPLICATION", error.InsufficientPrivilege, count, "6");
    try run("CREATE ROLE r_created BYPASSRLS");
    try rejects("DROP ROLE r_plain", error.InsufficientPrivilege, count, "7");
    try as("ramsql");
    // DROP ROLE: 42704, IF EXISTS, 55006 for the current user, 2BP01 for
    // the bootstrap superuser and for a role with grants.
    try rejects("DROP ROLE nosuch", error.UndefinedObject, count, "7");
    try run("DROP ROLE IF EXISTS nosuch, r_created");
    try rejects("DROP ROLE ramsql", error.ObjectInUse, count, "6");
    try run("GRANT SELECT ON tdd_a TO r_renamed");
    try rejects("DROP ROLE r_renamed", error.DependentObjects, count, "6");
    try run("REVOKE SELECT ON tdd_a FROM r_renamed");
    db.default_session_state.session_role = try roleOid("r_admin");
    try rejects("DROP ROLE r_admin", error.ObjectInUse, count, "6");
    db.default_session_state.session_role = 10;
    // Dropping a role drops its memberships.
    try run("DROP ROLE r_group, r_renamed");
    try expect(members, "");
    try expect(listing, "ramsql|t|t|t|t|t|t|-1|t;r_plain|f|t|f|f|t|f|5|f;r_admin|f|f|t|f|t|f|-1|t;r_member|f|t|f|f|f|f|-1|f");
    try sameState();
    // READ ONLY transactions write no catalog objects (25006).
    const read_only = try db.begin();
    try statement(read_only, "SET TRANSACTION READ ONLY");
    try statementFails(read_only, "CREATE ROLE r_read_only", error.ReadOnlyTransaction);
    try statementFails(read_only, "COMMENT ON TABLE tdd_a IS 'x'", error.ReadOnlyTransaction);
    db.abort(read_only);
    // Abort returns the role and its OID.
    const counter = db.oid_counter;
    const tx = try db.begin();
    try statement(tx, "CREATE ROLE r_aborted");
    try same(try rows(tx, "SELECT COUNT(*) FROM pg_roles WHERE rolname = 'r_aborted'"), "1");
    db.abort(tx);
    try check(db.oid_counter == counter);
    try expect("SELECT COUNT(*) FROM pg_roles WHERE rolname = 'r_aborted'", "0");
    // A concurrent creator of the same name is waited for: 42710 after its
    // commit, success after its abort.
    const first = try db.begin();
    const second = try db.begin();
    try statement(first, "CREATE ROLE r_race");
    try parks(second, "CREATE ROLE r_race");
    try commit(first);
    try resumeFails(second, "CREATE ROLE r_race", error.DuplicateObject);
    db.abort(second);
    const third = try db.begin();
    const fourth = try db.begin();
    try statement(third, "DROP ROLE r_race");
    try parks(fourth, "ALTER ROLE r_race LOGIN");
    db.abort(third);
    try resumed(fourth, "ALTER ROLE r_race LOGIN");
    try commit(fourth);
    try expect("SELECT rolcanlogin FROM pg_roles WHERE rolname = 'r_race'", "t");
    try sameState();
    // ALTER GROUP ... ADD / DROP USER: membership grants (AlterGroupStmt).
    try run("CREATE ROLE r_agroup");
    try run("CREATE ROLE r_amember");
    try run("ALTER GROUP r_agroup ADD USER r_amember, r_race");
    try expect("SELECT COUNT(*) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid WHERE g.rolname = 'r_agroup'", "2");
    try run("ALTER GROUP r_agroup DROP USER r_race");
    try expect("SELECT COUNT(*) FROM pg_auth_members m JOIN pg_roles g ON g.oid = m.roleid WHERE g.rolname = 'r_agroup'", "1");
    try run("ALTER GROUP r_agroup RENAME TO r_agroup2");
    try as("r_amember");
    try failsMessage("ALTER GROUP r_agroup2 ADD USER r_race", error.InsufficientPrivilege, "permission denied to alter role");
    try failsMessage("GRANT r_agroup2 TO r_race", error.InsufficientPrivilege, "permission denied to grant role \"r_agroup2\"");
    try as("ramsql");
    // INHERITS / PARTITION OF by a non-superuser: the parents' owner
    // only (MergeAttributes); LOCK names the relation it refuses.
    try run("CREATE ROLE r_aowner");
    try run("GRANT CREATE ON SCHEMA public TO r_aowner, r_amember");
    try as("r_aowner");
    try run("CREATE TABLE r_aparent (a int)");
    try run("CREATE TABLE r_achild (b int) INHERITS (r_aparent)");
    try run("CREATE TABLE r_aparted (k int) PARTITION BY RANGE (k)");
    try run("CREATE TABLE r_apart PARTITION OF r_aparted FOR VALUES FROM (1) TO (10)");
    try expect("SELECT COUNT(*) FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner WHERE r.rolname = 'r_aowner'", "4");
    try as("r_amember");
    try failsMessage("CREATE TABLE r_astranger () INHERITS (r_aparent)", error.InsufficientPrivilege, "must be owner of table r_aparent");
    // ALTER INDEX ... RENAME names the index (a constraint's or the
    // implicit primary key's).
    try as("r_aowner");
    try run("CREATE TABLE r_akeyed (k int PRIMARY KEY, u int CONSTRAINT r_akeyed_u UNIQUE)");
    try as("r_amember");
    try failsMessage("ALTER INDEX r_akeyed_pkey RENAME TO r_ax", error.InsufficientPrivilege, "must be owner of index r_akeyed_pkey");
    try failsMessage("ALTER INDEX r_akeyed_u RENAME TO r_ax", error.InsufficientPrivilege, "must be owner of index r_akeyed_u");
    try failsMessage("ALTER TABLE r_akeyed RENAME CONSTRAINT r_akeyed_u TO r_ax", error.InsufficientPrivilege, "must be owner of table r_akeyed");
    const locker = try db.begin();
    try statementFails(locker, "LOCK TABLE r_aparent", error.InsufficientPrivilege);
    try same(if (db.errorReport(error.InsufficientPrivilege)) |report| report.text(.message) else "", "permission denied for table r_aparent");
    db.abort(locker);
    try as("ramsql");
    try run("DROP TABLE r_achild, r_aparent, r_aparted, r_akeyed");
    try run("REVOKE CREATE ON SCHEMA public FROM r_aowner, r_amember");
    try run("DROP ROLE r_aowner");
    try run("DROP ROLE r_agroup2");
    // user.c's attribute checks for a CREATEROLE role without them.
    try run("CREATE ROLE r_acreator CREATEROLE");
    try run("CREATE ROLE r_asuper SUPERUSER");
    try run("CREATE ROLE r_atarget");
    try run("GRANT r_atarget TO r_acreator WITH ADMIN OPTION");
    try as("r_acreator");
    try failsMessage("CREATE ROLE r_ax SUPERUSER", error.InsufficientPrivilege, "permission denied to create role");
    try failsMessage("CREATE ROLE r_ax CREATEDB", error.InsufficientPrivilege, "permission denied to create role");
    try failsMessage("CREATE ROLE r_ax IN ROLE r_asuper", error.InsufficientPrivilege, "permission denied to grant role \"r_asuper\"");
    try failsMessage("ALTER ROLE r_atarget SUPERUSER", error.InsufficientPrivilege, "permission denied to alter role");
    try failsMessage("ALTER ROLE r_atarget BYPASSRLS", error.InsufficientPrivilege, "permission denied to alter role");
    try failsMessage("ALTER ROLE r_asuper RENAME TO r_ay", error.InsufficientPrivilege, "permission denied to rename role");
    try run("CREATE ROLE r_asysid SYSID 42");
    try as("ramsql");
    try run("DROP ROLE r_asysid");
    try run("DROP ROLE r_atarget");
    try run("DROP ROLE r_asuper");
    try run("DROP ROLE r_acreator");
    // bytea_output = escape (byteaout's traditional format).
    try run("SET bytea_output TO escape");
    try expect("SELECT decode('41005c7f', 'hex')::text", "A\\000\\\\\\177");
    try run("RESET bytea_output");
    try expect("SELECT decode('41', 'hex')::text", "\\x41");
    try run("SET default_with_oids TO f");
    try failsMessage("SET default_with_oids TO t", error.UnsupportedStatement, "tables declared WITH OIDS are not supported");
    try run("DROP ROLE r_amember");
    try sameState();
}

// ---- table privileges -------------------------------------------------------------

fn privileges() !void {
    try reset();
    try run("CREATE ROLE reader");
    try run("CREATE ROLE writer");
    try run("CREATE ROLE grp");
    try run("CREATE ROLE grp_member IN ROLE grp");
    try run("CREATE ROLE no_inherit NOINHERIT IN ROLE grp");
    const grants = "SELECT grantor, grantee, table_name, privilege_type, is_grantable FROM information_schema.table_privileges WHERE grantee <> 'ramsql' AND table_schema = 'public' ORDER BY table_name, grantee, privilege_type";
    // The owner holds every privilege with grant option (acldefault);
    // information_schema lists no MAINTAIN (PostgreSQL 18).
    try expect("SELECT privilege_type, is_grantable, with_hierarchy FROM information_schema.table_privileges WHERE table_name = 'tdd_b' AND grantee = 'ramsql' ORDER BY privilege_type", "DELETE|YES|NO;INSERT|YES|NO;REFERENCES|YES|NO;SELECT|YES|YES;TRIGGER|YES|NO;TRUNCATE|YES|NO;UPDATE|YES|NO");
    // sql_identifier is name; character_data is varchar (the wire reports
    // the domain's base type).
    try metadata("SELECT grantor, privilege_type FROM information_schema.table_privileges WHERE table_schema = 'public'", &.{ "grantor", "privilege_type" }, &.{ 19, 1043 });
    // Without a grant every read and write is 42501 (also through a view).
    try as("reader");
    try fails("SELECT * FROM tdd_a", error.InsufficientPrivilege);
    try fails("SELECT id FROM tdd_b WHERE id IN (SELECT id FROM tdd_a)", error.InsufficientPrivilege);
    try fails("INSERT INTO tdd_a VALUES (9, 9, 9)", error.InsufficientPrivilege);
    try fails("TRUNCATE tdd_a", error.InsufficientPrivilege);
    try fails("SELECT * FROM pg_authid", error.InsufficientPrivilege);
    try expect("SELECT COUNT(*) FROM pg_roles WHERE rolname NOT LIKE 'pg\\_%'", "6");
    // pg_statistic and pg_largeobject are superuser-only; the memory and
    // I/O views need pg_read_all_stats (system_views.sql, r13 security).
    try fails("SELECT * FROM pg_statistic", error.InsufficientPrivilege);
    try fails("SELECT * FROM pg_largeobject", error.InsufficientPrivilege);
    try fails("SELECT * FROM pg_backend_memory_contexts", error.InsufficientPrivilege);
    try expect("SELECT has_table_privilege('pg_shmem_allocations', 'SELECT'), has_table_privilege('pg_aios', 'SELECT')", "f|f");
    try as("ramsql");
    try run("GRANT pg_read_all_stats TO reader");
    try as("reader");
    try expect("SELECT COUNT(*) FROM pg_shmem_allocations", "0");
    try expect("SELECT has_table_privilege('pg_aios', 'SELECT'), 'pg_shmem_allocations_numa'::regclass::oid::int", "t|12138");
    try as("ramsql");
    try run("REVOKE pg_read_all_stats FROM reader");
    try as("reader");
    try as("ramsql");
    try run("GRANT SELECT ON tdd_a TO reader");
    try run("GRANT INSERT, UPDATE ON TABLE tdd_a, tdd_b TO writer WITH GRANT OPTION");
    try run("GRANT ALL PRIVILEGES ON tdd_b TO grp");
    try expect(grants, "ramsql|reader|tdd_a|SELECT|NO;ramsql|writer|tdd_a|INSERT|YES;ramsql|writer|tdd_a|UPDATE|YES;ramsql|grp|tdd_b|DELETE|NO;ramsql|grp|tdd_b|INSERT|NO;ramsql|grp|tdd_b|REFERENCES|NO;ramsql|grp|tdd_b|SELECT|NO;ramsql|grp|tdd_b|TRIGGER|NO;ramsql|grp|tdd_b|TRUNCATE|NO;ramsql|grp|tdd_b|UPDATE|NO;ramsql|writer|tdd_b|INSERT|YES;ramsql|writer|tdd_b|UPDATE|YES");
    try sameState();
    try as("reader");
    try expect("SELECT id FROM tdd_a ORDER BY id", "1;2;3;4");
    try fails("SELECT * FROM tdd_b", error.InsufficientPrivilege);
    try fails("UPDATE tdd_a SET v = 0", error.InsufficientPrivilege);
    try fails("CREATE TABLE mine (id INT)", error.InsufficientPrivilege);
    try fails("DROP TABLE tdd_a", error.InsufficientPrivilege);
    try fails("ALTER TABLE tdd_a ADD COLUMN x INT", error.InsufficientPrivilege);
    // Without grant options a holder only warns (01007; checked against
    // native PostgreSQL 18.7, privileges lane).
    try run("GRANT SELECT ON tdd_a TO writer");
    // INSERT and UPDATE without WHERE need no SELECT; filtering needs it.
    try as("writer");
    try run("INSERT INTO tdd_a VALUES (5, 3, 50)");
    try run("UPDATE tdd_b SET v = 0");
    try fails("UPDATE tdd_a SET v = 1 WHERE id = 1", error.InsufficientPrivilege);
    try fails("INSERT INTO tdd_a VALUES (6, 3, 60) RETURNING id", error.InsufficientPrivilege);
    try fails("DELETE FROM tdd_a", error.InsufficientPrivilege);
    // WITH GRANT OPTION lets the grantee grant; the grantee is the grantor.
    try run("GRANT INSERT ON tdd_a TO reader");
    try run("GRANT DELETE ON tdd_a TO reader");
    // Roles inherit their groups' privileges unless NOINHERIT.
    try as("grp_member");
    try expect("SELECT id, v FROM tdd_b ORDER BY id", "1|0;3|0;5|0");
    try run("DELETE FROM tdd_b WHERE id = 5");
    try as("no_inherit");
    try fails("SELECT * FROM tdd_b", error.InsufficientPrivilege);
    try as("ramsql");
    try expect("SELECT * FROM tdd_a WHERE id = 5", "5|3|50");
    try expect("SELECT * FROM tdd_b ORDER BY id", "1|0;3|0");
    try sameState();
    // PUBLIC grants reach every role; REVOKE removes privileges again.
    try run("GRANT SELECT ON tdd_b TO PUBLIC");
    try as("no_inherit");
    try expect("SELECT COUNT(*) FROM tdd_b", "2");
    try as("ramsql");
    try run("REVOKE SELECT ON tdd_b FROM PUBLIC");
    // reader's INSERT depends on writer's grant option (2BP01 unless CASCADE).
    try fails("REVOKE GRANT OPTION FOR INSERT ON tdd_a FROM writer", error.DependentObjects);
    try run("REVOKE GRANT OPTION FOR INSERT ON tdd_a FROM writer CASCADE");
    try run("REVOKE ALL ON tdd_b FROM grp, writer");
    try run("REVOKE SELECT ON tdd_a FROM reader");
    try expect(grants, "ramsql|writer|tdd_a|INSERT|NO;ramsql|writer|tdd_a|UPDATE|YES");
    try as("reader");
    try fails("SELECT * FROM tdd_a", error.InsufficientPrivilege);
    try as("ramsql");
    try rejects("GRANT SELECT ON missing TO reader", error.TableNotFound, grants, "ramsql|writer|tdd_a|INSERT|NO;ramsql|writer|tdd_a|UPDATE|YES");
    try rejects("GRANT SELECT ON tdd_a TO nosuch", error.UndefinedObject, grants, "ramsql|writer|tdd_a|INSERT|NO;ramsql|writer|tdd_a|UPDATE|YES");
    try rejects("GRANT SELECT ON tdd_a TO reader GRANTED BY writer", error.UnsupportedStatement, grants, "ramsql|writer|tdd_a|INSERT|NO;ramsql|writer|tdd_a|UPDATE|YES");
    // Column, schema and GRANTED BY grants (privileges lane, wave 5).
    try run("GRANT SELECT (id) ON tdd_a TO reader");
    try run("GRANT USAGE ON SCHEMA public TO reader");
    try run("GRANT SELECT ON tdd_a TO reader GRANTED BY ramsql");
    try expect(grants, "ramsql|reader|tdd_a|SELECT|NO;ramsql|writer|tdd_a|INSERT|NO;ramsql|writer|tdd_a|UPDATE|YES");
    try expect("SELECT relacl::text FROM pg_class WHERE relname = 'tdd_a'", "{ramsql=arwdDxtm/ramsql,writer=aw*/ramsql,reader=r/ramsql}");
    // An ACL longer than an inline cell (text_bytes) is written to the
    // statement's value region: pg_class scans that build it (a derived
    // table, an aggregate over relacl, psql's \d footers) answer instead of
    // failing with TextCapacity for every relation once one has many grants.
    try run("CREATE ROLE long_acl_grantee_one");
    try run("CREATE ROLE long_acl_grantee_two");
    try run("CREATE ROLE long_acl_grantee_three");
    try run("GRANT SELECT ON tdd_a TO long_acl_grantee_one, long_acl_grantee_two, long_acl_grantee_three");
    const long_acl = "{ramsql=arwdDxtm/ramsql,writer=aw*/ramsql,reader=r/ramsql,long_acl_grantee_one=r/ramsql,long_acl_grantee_two=r/ramsql,long_acl_grantee_three=r/ramsql}";
    try check(long_acl.len > 128);
    {
        var wide: DB.Result = .{};
        var wide_bytes: [DB.Result.value_bytes]u8 = undefined;
        wide.bindValueMemory(&wide_bytes);
        try db.execute("SELECT relacl::text FROM pg_class WHERE relname = 'tdd_a'", &wide);
        try check(wide.row_count == 1 and wide.column_count == 1);
        try same(wide.row(0)[0].text.slice(), long_acl);
    }
    try expect("SELECT count(*) > 0 FROM (SELECT oid, relname, relacl FROM pg_class) c", "t");
    try expect("SELECT max(length(relacl::text)) FROM pg_class", "150");
    try expect("SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relname = 'tdd_a'", "tdd_a");
    try run("REVOKE SELECT ON tdd_a FROM long_acl_grantee_one, long_acl_grantee_two, long_acl_grantee_three");
    try run("DROP ROLE long_acl_grantee_one");
    try run("DROP ROLE long_acl_grantee_two");
    try run("DROP ROLE long_acl_grantee_three");
    try expect("SELECT relacl::text FROM pg_class WHERE relname = 'tdd_a'", "{ramsql=arwdDxtm/ramsql,writer=aw*/ramsql,reader=r/ramsql}");
    // OWNER TO: the new owner holds every privilege and may grant.
    try run("ALTER TABLE tdd_b OWNER TO reader");
    try expect("SELECT tablename, tableowner FROM pg_tables ORDER BY tablename", "tdd_a|ramsql;tdd_b|reader");
    try as("reader");
    try expect("SELECT COUNT(*) FROM tdd_b", "2");
    try run("GRANT SELECT ON tdd_b TO writer");
    try run("COMMENT ON TABLE tdd_b IS 'reader''s'");
    try fails("ALTER TABLE tdd_b OWNER TO writer", error.InsufficientPrivilege);
    try as("ramsql");
    try expect("SELECT grantor, grantee, privilege_type FROM information_schema.table_privileges WHERE table_name = 'tdd_b' AND grantee = 'writer'", "reader|writer|SELECT");
    try rejects("DROP ROLE reader", error.DependentObjects, "SELECT COUNT(*) FROM pg_roles WHERE rolname NOT LIKE 'pg\\_%'", "6");
    // checkSharedDependencies' DETAIL names what depends on the role.
    try fails("DROP ROLE reader", error.DependentObjects);
    {
        const detail = if (db.errorReport(error.DependentObjects)) |report| report.text(.detail) else "";
        if (std.mem.indexOf(u8, detail, "owner of table tdd_b") == null or std.mem.indexOf(u8, detail, "privileges for schema public") == null) {
            std.debug.print("DROP ROLE reader detail: {s}\n", .{detail});
            return error.CatalogSecurityContractFailed;
        }
    }
    try sameState();
    // DROP TABLE drops its grants, owner entry and comment.
    try run("DROP TABLE tdd_b");
    try expect("SELECT COUNT(*) FROM information_schema.table_privileges WHERE table_name = 'tdd_b'", "0");
    try run("REVOKE ALL ON tdd_a FROM reader, writer");
    try rejects("DROP ROLE reader, writer", error.DependentObjects, "SELECT COUNT(*) FROM pg_roles WHERE rolname IN ('reader', 'writer')", "2");
    try run("REVOKE USAGE ON SCHEMA public FROM reader");
    try run("DROP ROLE reader, writer");
    try sameState();
    // GRANT holds AccessShare: DROP TABLE waits for the granting transaction.
    try run("CREATE ROLE late");
    const granting = try db.begin();
    try statement(granting, "GRANT SELECT ON tdd_a TO late");
    const dropping = try db.begin();
    try parks(dropping, "DROP TABLE tdd_a");
    try commit(granting);
    try resumed(dropping, "DROP TABLE tdd_a");
    try commit(dropping);
    try expect("SELECT COUNT(*) FROM information_schema.table_privileges WHERE table_schema = 'public'", "0");
    try run("DROP ROLE late");
    try sameState();
}

// ---- row-level security --------------------------------------------------------

fn rowSecurity() !void {
    try reset();
    try run("CREATE ROLE alice");
    try run("CREATE ROLE bob");
    try run("CREATE ROLE boss BYPASSRLS");
    try run("GRANT SELECT, INSERT, UPDATE, DELETE ON tdd_a TO alice, bob, boss");
    const enabled = try replicate("ALTER TABLE tdd_a ENABLE ROW LEVEL SECURITY");
    try check(enabled.command == .alter_table);
    try expect("SELECT tablename, rowsecurity FROM pg_tables ORDER BY tablename", "tdd_a|t;tdd_b|f");
    // Enabled without policies: default deny for everyone but the owner.
    try as("alice");
    try expect("SELECT COUNT(*) FROM tdd_a", "0");
    try fails("INSERT INTO tdd_a VALUES (8, 8, 8)", error.InsufficientPrivilege);
    try fails("SELECT COUNT(*) FROM tdd_b", error.InsufficientPrivilege);
    try as("ramsql");
    try expect("SELECT COUNT(*) FROM tdd_a", "4");
    // The oracle program's policy, then per-role and per-command ones.
    try run("CREATE POLICY tdd_policy ON tdd_a USING(id>1)");
    try run("CREATE POLICY bob_reads ON tdd_a AS PERMISSIVE FOR SELECT TO bob USING (g = 1)");
    try run("CREATE POLICY no_nulls ON tdd_a AS RESTRICTIVE FOR ALL TO alice USING (v IS NOT NULL)");
    try run("CREATE POLICY alice_inserts ON tdd_a FOR INSERT TO alice WITH CHECK (v < 100)");
    const policies = "SELECT schemaname, tablename, policyname, permissive, roles, cmd, qual, with_check FROM pg_policies ORDER BY policyname";
    try expect(policies, "public|tdd_a|alice_inserts|PERMISSIVE|{alice}|INSERT|NULL|(v < 100);public|tdd_a|bob_reads|PERMISSIVE|{bob}|SELECT|(g = 1)|NULL;public|tdd_a|no_nulls|RESTRICTIVE|{alice}|ALL|(v IS NOT NULL)|NULL;public|tdd_a|tdd_policy|PERMISSIVE|{public}|ALL|(id > 1)|NULL");
    try expect("SELECT polname, polcmd, polpermissive, polroles FROM pg_policy WHERE polname IN ('tdd_policy', 'bob_reads') ORDER BY polname", "bob_reads|r|t|{16391};tdd_policy|*|t|{0}");
    try metadata("SELECT policyname, roles, qual FROM pg_policies", &.{ "policyname", "roles", "qual" }, &.{ 19, 1003, 25 });
    try sameState();
    // SELECT: permissive OR-ed, restrictive AND-ed.
    try as("alice");
    try expect("SELECT id FROM tdd_a ORDER BY id", "2;3");
    try expect("SELECT a.id, b.id FROM tdd_a a JOIN tdd_a b ON a.id = b.id ORDER BY a.id", "2|2;3|3");
    try as("bob");
    try expect("SELECT id FROM tdd_a ORDER BY id", "1;2;3;4");
    try as("boss");
    try expect("SELECT COUNT(*) FROM tdd_a", "4");
    // INSERT WITH CHECK: alice's insert policy (and USING of ALL policies).
    try as("alice");
    try run("INSERT INTO tdd_a VALUES (6, 6, 60)");
    // Permissive checks are OR-ed: tdd_policy's USING (id > 1) admits v = 700.
    try run("INSERT INTO tdd_a VALUES (7, 7, 700)");
    try fails("INSERT INTO tdd_a VALUES (0, 7, 700)", error.InsufficientPrivilege);
    try fails("INSERT INTO tdd_a VALUES (8, 7, NULL)", error.InsufficientPrivilege);
    // A passing row still meets the (hidden) key: 23505.
    try fails("INSERT INTO tdd_a VALUES (1, 7, 70)", error.PrimaryKeyViolation);
    // UPDATE / DELETE see only visible rows; new rows are checked too.
    const updated = try replicate("UPDATE tdd_a SET v = v + 1");
    try check(updated.affected_rows == 4);
    try fails("UPDATE tdd_a SET id = 0 WHERE id = 2", error.InsufficientPrivilege);
    try fails("UPDATE tdd_a SET v = NULL WHERE id = 2", error.InsufficientPrivilege);
    const deleted = try replicate("DELETE FROM tdd_a WHERE g = 2");
    try check(deleted.affected_rows == 1);
    // A cursor over the secured table alone is a simple scan of it (the
    // policies are its WHERE), so WHERE CURRENT OF reaches its row; the
    // UPDATE's own policies still filter it (rowsecurity: current_check).
    {
        const cursor_tx = try db.begin();
        try statement(cursor_tx, "DECLARE rc CURSOR FOR SELECT id FROM tdd_a");
        try same(try rows(cursor_tx, "FETCH 1 FROM rc"), "2");
        try same(try rows(cursor_tx, "UPDATE tdd_a SET v = v + 1 WHERE CURRENT OF rc RETURNING id, v"), "2|22");
        db.abort(cursor_tx);
    }
    try as("ramsql");
    try expect("SELECT * FROM tdd_a ORDER BY id", "1|1|10;2|1|21;4|2|NULL;6|6|61;7|7|701");
    try sameState();
    // Policies on the session's identity store the keywords, not calls:
    // `current_user()` does not exist (it failed with 42883 under SET ROLE).
    try run("CREATE TABLE tdd_own (id INTEGER PRIMARY KEY, owner TEXT)");
    try run("INSERT INTO tdd_own VALUES (1, 'alice'), (2, 'bob'), (3, 'ramsql')");
    try run("GRANT SELECT ON tdd_own TO alice, bob");
    try run("ALTER TABLE tdd_own ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY own_rows ON tdd_own FOR SELECT USING (owner = current_user OR owner = CURRENT_ROLE)");
    try run("CREATE POLICY session_rows ON tdd_own FOR SELECT TO bob USING (owner = session_user)");
    try expect("SELECT policyname, qual FROM pg_policies WHERE tablename = 'tdd_own' ORDER BY policyname",
        "own_rows|((owner = (CURRENT_USER)::text) OR (owner = (CURRENT_ROLE)::text));session_rows|(owner = (SESSION_USER)::text)");
    try as("alice");
    try expect("SELECT id FROM tdd_own ORDER BY id", "1");
    try as("bob");
    try expect("SELECT id FROM tdd_own ORDER BY id", "2;3");
    // row_security = off: a query policies would filter is refused.
    try run("SET row_security = off");
    try failsMessage("SELECT id FROM tdd_own", error.InsufficientPrivilege, "query would be affected by row-level security policy for table \"tdd_own\"");
    try run("RESET row_security");
    try as("ramsql");
    // A data-modifying WITH entry's UPDATE / DELETE meets its target's
    // policies: USING filters the rows, WITH CHECK the new ones (42501).
    try run("CREATE TABLE tdd_cte (id INTEGER PRIMARY KEY, owner TEXT)");
    try run("INSERT INTO tdd_cte VALUES (1, 'alice'), (2, 'bob'), (3, 'alice')");
    try run("GRANT SELECT, UPDATE, DELETE ON tdd_cte TO alice");
    try run("ALTER TABLE tdd_cte ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY cte_rows ON tdd_cte USING (owner = current_user) WITH CHECK (owner = current_user)");
    try as("alice");
    try same(try renderResult(DB, &(try replicate("WITH u AS (UPDATE tdd_cte SET owner = owner || '' RETURNING id) SELECT id FROM u ORDER BY id"))), "1;3");
    try rejects("WITH u AS (UPDATE tdd_cte SET owner = 'bob' WHERE id = 1 RETURNING id) SELECT id FROM u", error.InsufficientPrivilege, "SELECT id, owner FROM tdd_cte ORDER BY id", "1|alice;2|bob;3|alice");
    try same(try renderResult(DB, &(try replicate("WITH d AS (DELETE FROM tdd_cte WHERE id < 3 RETURNING id) SELECT id FROM d"))), "1");
    try as("ramsql");
    try expect("SELECT id, owner FROM tdd_cte ORDER BY id", "2|bob;3|alice");
    try run("DROP TABLE tdd_cte");
    // Relations in policy expressions are read with the querying role's
    // privileges and row security; a table reached again through its own
    // policies is infinite recursion (42P17).
    try run("CREATE TABLE tdd_rec1 (x INTEGER, y INTEGER)");
    try run("CREATE TABLE tdd_rec2 (a INTEGER, b INTEGER)");
    try run("INSERT INTO tdd_rec1 VALUES (1, 1), (2, 2)");
    try run("INSERT INTO tdd_rec2 VALUES (1, 1), (5, 2)");
    try run("GRANT SELECT ON tdd_rec1 TO alice");
    try run("ALTER TABLE tdd_rec1 ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY r1 ON tdd_rec1 USING (x = (SELECT a FROM tdd_rec2 WHERE b = y))");
    try as("alice");
    try failsMessage("SELECT * FROM tdd_rec1", error.InsufficientPrivilege, "permission denied for table tdd_rec2");
    try as("ramsql");
    try run("GRANT SELECT ON tdd_rec2 TO alice");
    try as("alice");
    try expect("SELECT * FROM tdd_rec1", "1|1");
    try as("ramsql");
    try run("ALTER TABLE tdd_rec2 ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY r2 ON tdd_rec2 USING (a = (SELECT x FROM tdd_rec1 WHERE y = b))");
    try as("alice");
    try failsMessage("SELECT * FROM tdd_rec1", error.InvalidObjectDefinition, "infinite recursion detected in policy for relation \"tdd_rec1\"");
    try failsMessage("SELECT * FROM tdd_rec2", error.InvalidObjectDefinition, "infinite recursion detected in policy for relation \"tdd_rec2\"");
    try as("ramsql");
    try run("DROP POLICY r2 ON tdd_rec2");
    try run("ALTER POLICY r1 ON tdd_rec1 USING (x = (SELECT max(x) FROM tdd_rec1))");
    try as("alice");
    try failsMessage("SELECT * FROM tdd_rec1", error.InvalidObjectDefinition, "infinite recursion detected in policy for relation \"tdd_rec1\"");
    try as("ramsql");
    try expect("SELECT count(*) FROM tdd_rec1", "2");
    try run("DROP TABLE tdd_rec1, tdd_rec2");
    // MERGE under row security: SELECT policies hide target rows (a
    // hidden row is not matched), the chosen action checks the existing
    // row against UPDATE / DELETE USING (an error, not a skip), new rows
    // meet WITH CHECK.
    try run("CREATE TABLE tdd_mt (id INTEGER, v INTEGER)");
    try run("CREATE TABLE tdd_ms (id INTEGER, v INTEGER)");
    try run("INSERT INTO tdd_mt VALUES (1, 10), (2, 20), (3, 30), (9, 90)");
    try run("INSERT INTO tdd_ms VALUES (1, 11), (2, 21), (3, 31), (4, 41), (9, 91)");
    try run("GRANT SELECT, INSERT, UPDATE, DELETE ON tdd_mt TO alice");
    try run("GRANT SELECT ON tdd_ms TO alice");
    try run("ALTER TABLE tdd_mt ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY mt_sel ON tdd_mt FOR SELECT USING (id < 9)");
    try run("CREATE POLICY mt_upd ON tdd_mt FOR UPDATE USING (id <> 2) WITH CHECK (v < 100)");
    try run("CREATE POLICY mt_del ON tdd_mt FOR DELETE USING (id = 3)");
    try run("CREATE POLICY mt_ins ON tdd_mt FOR INSERT WITH CHECK (v < 50)");
    try as("alice");
    try run("MERGE INTO tdd_mt t USING tdd_ms s ON t.id = s.id WHEN MATCHED AND t.id = 1 THEN UPDATE SET v = s.v WHEN MATCHED AND t.id = 3 THEN DELETE WHEN NOT MATCHED AND s.id = 4 THEN INSERT VALUES (s.id, s.v)");
    try expect("SELECT id, v FROM tdd_mt ORDER BY id", "1|11;2|20;4|41");
    try failsMessage("MERGE INTO tdd_mt t USING tdd_ms s ON t.id = s.id WHEN MATCHED AND t.id = 2 THEN UPDATE SET v = 0", error.InsufficientPrivilege, "target row violates row-level security policy (USING expression) for table \"tdd_mt\"");
    try failsMessage("MERGE INTO tdd_mt t USING tdd_ms s ON t.id = s.id WHEN MATCHED AND t.id = 1 THEN DELETE", error.InsufficientPrivilege, "target row violates row-level security policy (USING expression) for table \"tdd_mt\"");
    try failsMessage("MERGE INTO tdd_mt t USING tdd_ms s ON t.id = s.id WHEN MATCHED AND t.id = 1 THEN UPDATE SET v = 500", error.InsufficientPrivilege, "new row violates row-level security policy for table \"tdd_mt\"");
    try failsMessage("MERGE INTO tdd_mt t USING tdd_ms s ON t.id = s.id WHEN NOT MATCHED AND s.id = 9 THEN INSERT VALUES (s.id, s.v)", error.InsufficientPrivilege, "new row violates row-level security policy for table \"tdd_mt\"");
    try as("ramsql");
    try expect("SELECT id, v FROM tdd_mt ORDER BY id", "1|11;2|20;4|41;9|90");
    try run("DROP TABLE tdd_mt, tdd_ms");
    try run("DROP TABLE tdd_own");
    try sameState();
    // Rejected statements change nothing.
    try as("alice");
    try fails("UPDATE tdd_a SET id = id - 10", error.InsufficientPrivilege);
    try as("ramsql");
    try expect("SELECT v FROM tdd_a ORDER BY id", "10;21;NULL;61;701");
    // COPY FROM under row security is not provided (0A000).
    try as("alice");
    var info_ok = true;
    const copy_tx = try db.begin();
    _ = db.copyBegin(copy_tx, "COPY tdd_a FROM STDIN", false) catch |err| blk: {
        info_ok = false;
        try check(err == error.UnsupportedStatement);
        break :blk undefined;
    };
    try check(!info_ok);
    try same(if (db.errorReport(error.UnsupportedStatement)) |report| report.text(.message) else "", "COPY FROM not supported with row-level security");
    db.abort(copy_tx);
    // ON CONFLICT under row security: the INSERT checks run first, then
    // the arbiter (a conflicting row is skipped).
    const skipped = try replicate("INSERT INTO tdd_a VALUES (6, 6, 60) ON CONFLICT DO NOTHING");
    try check(skipped.affected_rows == 0);
    try failsMessage("INSERT INTO tdd_a VALUES (0, 9, 900) ON CONFLICT DO NOTHING", error.InsufficientPrivilege, "new row violates row-level security policy for table \"tdd_a\"");
    // A restrictive policy names itself (WCO polname).
    try failsMessage("INSERT INTO tdd_a VALUES (9, 9, NULL)", error.InsufficientPrivilege, "new row violates row-level security policy \"no_nulls\" for table \"tdd_a\"");
    // FORCE: the owner is subject to its policies; superusers never are.
    try as("ramsql");
    try run("ALTER TABLE tdd_a OWNER TO bob");
    try as("bob");
    try expect("SELECT COUNT(*) FROM tdd_a", "5");
    try run("ALTER TABLE tdd_a FORCE ROW LEVEL SECURITY");
    try expect("SELECT id FROM tdd_a ORDER BY id", "1;2;4;6;7");
    try run("DROP POLICY bob_reads ON tdd_a");
    try expect("SELECT id FROM tdd_a ORDER BY id", "2;4;6;7");
    try run("ALTER TABLE tdd_a NO FORCE ROW LEVEL SECURITY");
    try expect("SELECT COUNT(*) FROM tdd_a", "5");
    try as("ramsql");
    try sameState();
    // ALTER POLICY: rename, roles, expressions.
    try run("ALTER POLICY tdd_policy ON tdd_a RENAME TO renamed");
    try run("ALTER POLICY renamed ON tdd_a TO alice, boss USING (id > 2)");
    try expect("SELECT policyname, roles, qual FROM pg_policies WHERE policyname = 'renamed'", "renamed|{alice,boss}|(id > 2)");
    try as("alice");
    try expect("SELECT id FROM tdd_a ORDER BY id", "6;7");
    try as("ramsql");
    // Errors: 42710, 42704, 42601, 42809, 42501, 42703, 0A000.
    const count = "SELECT COUNT(*) FROM pg_policy";
    try rejects("CREATE POLICY renamed ON tdd_a USING (true)", error.DuplicateObject, count, "3");
    try rejects("CREATE POLICY p ON missing USING (true)", error.TableNotFound, count, "3");
    try rejects("CREATE POLICY p ON tdd_a TO nosuch USING (true)", error.UndefinedObject, count, "3");
    try rejects("CREATE POLICY p ON tdd_a FOR INSERT USING (true)", error.Syntax, count, "3");
    try rejects("CREATE POLICY p ON tdd_a FOR SELECT WITH CHECK (true)", error.Syntax, count, "3");
    try rejects("CREATE POLICY p ON tdd_a USING (missing > 1)", error.ColumnNotFound, count, "3");
    try rejects("CREATE POLICY p ON tdd_a USING (id)", error.TypeMismatch, count, "3");
    // Subqueries are allowed; the stored text is ruleutils' (qualified).
    try run("CREATE POLICY sub ON tdd_a USING (id IN (SELECT id FROM tdd_b))");
    try expect("SELECT qual FROM pg_policies WHERE policyname = 'sub'", "(id IN ( SELECT tdd_b.id\n   FROM tdd_b))");
    try run("DROP POLICY sub ON tdd_a");
    try failsMessage("CREATE POLICY p ON tdd_a AS UGLY USING (true)", error.Syntax, "unrecognized row security option \"ugly\"");
    try rejects("ALTER POLICY nosuch ON tdd_a USING (true)", error.UndefinedObject, count, "3");
    try rejects("DROP POLICY nosuch ON tdd_a", error.UndefinedObject, count, "3");
    try run("DROP POLICY IF EXISTS nosuch ON tdd_a");
    try run("CREATE VIEW tdd_view AS SELECT id FROM tdd_a");
    try rejects("CREATE POLICY p ON tdd_view USING (true)", error.WrongObjectType, count, "3");
    try rejects("ALTER TABLE tdd_view ENABLE ROW LEVEL SECURITY", error.WrongObjectType, count, "3");
    try as("alice");
    try rejects("CREATE POLICY p ON tdd_b USING (true)", error.InsufficientPrivilege, count, "3");
    try rejects("ALTER TABLE tdd_b ENABLE ROW LEVEL SECURITY", error.InsufficientPrivilege, count, "3");
    // Views run with their owner's rights: no policy applies through them.
    try fails("SELECT * FROM tdd_view", error.InsufficientPrivilege);
    try as("ramsql");
    try run("GRANT SELECT ON tdd_view TO alice");
    try as("alice");
    try expect("SELECT COUNT(*) FROM tdd_view", "5");
    try as("ramsql");
    try sameState();
    // DISABLE turns enforcement off; the policies stay.
    try run("ALTER TABLE tdd_a DISABLE ROW LEVEL SECURITY");
    try as("alice");
    try expect("SELECT COUNT(*) FROM tdd_a", "5");
    try as("ramsql");
    try expect(count, "3");
    // CREATE POLICY takes AccessExclusive: a live reader blocks it.
    const reading = try db.begin();
    try same(try rows(reading, "SELECT COUNT(*) FROM tdd_a"), "5");
    const creating = try db.begin();
    try parks(creating, "CREATE POLICY later ON tdd_a USING (true)");
    try commit(reading);
    try resumed(creating, "CREATE POLICY later ON tdd_a USING (true)");
    try commit(creating);
    // DROP TABLE drops its policies.
    try run("DROP VIEW tdd_view");
    try run("DROP TABLE tdd_a");
    try expect(count, "0");
    try sameState();
}

/// A policy over the whole row (rowsecurity's Bug #16006 `rls_tbl >=
/// ROW(1,1,1)`) stores the reference as `t.*` and applies to reads and
/// new rows; has_type_privilege reads a schema-qualified type name.
fn wholeRowPolicies() !void {
    try reset();
    try run("CREATE ROLE alice");
    try run("GRANT SELECT, INSERT ON tdd_b TO alice");
    try run("ALTER TABLE tdd_b ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY whole ON tdd_b USING (tdd_b >= ROW(3, 0))");
    // PostgreSQL shows (tdd_b.* >= ROW(3, 0)); the reference is stored
    // as `tdd_b.*` (the ROW's fields still carry ruleutils' casts here).
    try check(std.mem.startsWith(u8, try query(&db, "SELECT qual FROM pg_policies WHERE policyname = 'whole'"), "(tdd_b.* >= ROW("));
    try as("alice");
    try run("INSERT INTO tdd_b VALUES (4, 44)");
    try fails("INSERT INTO tdd_b VALUES (2, 22)", error.InsufficientPrivilege);
    try expect("SELECT id FROM tdd_b ORDER BY id", "3;4;5");
    try as("ramsql");
    try sameState();
    try run("CREATE SCHEMA tns");
    try run("CREATE DOMAIN tns.dom AS int");
    try run("REVOKE USAGE ON DOMAIN tns.dom FROM PUBLIC");
    try expect("SELECT has_type_privilege('alice', 'tns.dom', 'USAGE'), has_type_privilege('ramsql', 'tns.dom', 'USAGE')", "f|t");
}

// ---- foreign-data wrappers, servers and publications ------------------------------

fn foreignAndPublications() !void {
    try reset();
    try run("CREATE FOREIGN DATA WRAPPER tdd_fdw");
    try run("CREATE FOREIGN DATA WRAPPER plain_fdw NO HANDLER NO VALIDATOR");
    try run("CREATE SERVER tdd_server FOREIGN DATA WRAPPER tdd_fdw");
    try run("CREATE SERVER typed TYPE 'oracle' VERSION '19' FOREIGN DATA WRAPPER tdd_fdw");
    try run("CREATE SERVER IF NOT EXISTS typed FOREIGN DATA WRAPPER plain_fdw");
    try expect("SELECT fdwname, fdwowner, fdwhandler, fdwvalidator, fdwacl, fdwoptions FROM pg_foreign_data_wrapper ORDER BY oid", "tdd_fdw|10|0|0|NULL|NULL;plain_fdw|10|0|0|NULL|NULL");
    try expect("SELECT s.srvname, w.fdwname, s.srvowner, s.srvtype, s.srvversion, s.srvoptions FROM pg_foreign_server s JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw ORDER BY s.oid", "tdd_server|tdd_fdw|10|NULL|NULL|NULL;typed|tdd_fdw|10|oracle|19|NULL");
    try metadata("SELECT srvname, srvfdw, srvtype FROM pg_foreign_server", &.{ "srvname", "srvfdw", "srvtype" }, &.{ 19, 26, 25 });
    try sameState();
    const servers = "SELECT srvname FROM pg_foreign_server ORDER BY srvname";
    try rejects("CREATE FOREIGN DATA WRAPPER tdd_fdw", error.DuplicateObject, servers, "tdd_server;typed");
    try rejects("CREATE SERVER tdd_server FOREIGN DATA WRAPPER tdd_fdw", error.DuplicateObject, servers, "tdd_server;typed");
    try rejects("CREATE SERVER s FOREIGN DATA WRAPPER nosuch", error.UndefinedObject, servers, "tdd_server;typed");
    try rejects("CREATE FOREIGN DATA WRAPPER f HANDLER h", error.UndefinedFunction, servers, "tdd_server;typed");
    try rejects("CREATE FOREIGN DATA WRAPPER f VALIDATOR bar", error.UndefinedFunction, servers, "tdd_server;typed");
    try rejects("CREATE FOREIGN TABLE ft (id INT) SERVER nosuch", error.UndefinedObject, servers, "tdd_server;typed");
    try rejects("DROP FOREIGN DATA WRAPPER tdd_fdw", error.DependentObjects, servers, "tdd_server;typed");
    // Options (round 6): stored in order, checked by
    // postgresql_fdw_validator, changed by ALTER ... OPTIONS.
    // The validator allows no wrapper options (42601, "There are no
    // valid options in this context.").
    try rejects("CREATE FOREIGN DATA WRAPPER pg_fdw VALIDATOR postgresql_fdw_validator OPTIONS (a '1')", error.Syntax, servers, "tdd_server;typed");
    try run("CREATE FOREIGN DATA WRAPPER pg_fdw VALIDATOR postgresql_fdw_validator");
    try rejects("CREATE SERVER s FOREIGN DATA WRAPPER pg_fdw OPTIONS (hots 'x')", error.Syntax, servers, "tdd_server;typed");
    try rejects("CREATE SERVER s FOREIGN DATA WRAPPER pg_fdw OPTIONS (host 'x', host 'y')", error.DuplicateObject, servers, "tdd_server;typed");
    try run("CREATE SERVER opt_server VERSION '1' FOREIGN DATA WRAPPER pg_fdw OPTIONS (host 'x', dbname 'd')");
    try run("ALTER SERVER opt_server VERSION '2' OPTIONS (SET host 'y', DROP dbname, ADD port '5432')");
    try expect("SELECT srvversion, srvoptions FROM pg_foreign_server WHERE srvname = 'opt_server'", "2|{host=y,port=5432}");
    try rejects("ALTER SERVER opt_server OPTIONS (DROP nosuch)", error.UndefinedObject, servers, "opt_server;tdd_server;typed");
    try run("ALTER FOREIGN DATA WRAPPER tdd_fdw OPTIONS (b '2')");
    try run("ALTER FOREIGN DATA WRAPPER tdd_fdw RENAME TO tdd_fdw2");
    try run("ALTER FOREIGN DATA WRAPPER tdd_fdw2 RENAME TO tdd_fdw");
    try run("ALTER SERVER typed RENAME TO typed2");
    try run("ALTER SERVER typed2 RENAME TO typed");
    try expect("SELECT fdwname, fdwvalidator, fdwoptions FROM pg_foreign_data_wrapper ORDER BY oid", "tdd_fdw|0|{b=2};plain_fdw|0|NULL;pg_fdw|2316|NULL");
    try run("CREATE USER MAPPING FOR ramsql SERVER opt_server OPTIONS (user 'u')");
    try run("CREATE USER MAPPING IF NOT EXISTS FOR ramsql SERVER opt_server");
    // host is a server option: not valid for a user mapping.
    try rejects("CREATE USER MAPPING FOR PUBLIC SERVER opt_server OPTIONS (host 'x')", error.Syntax, servers, "opt_server;tdd_server;typed");
    try run("CREATE USER MAPPING FOR PUBLIC SERVER opt_server");
    try rejects("CREATE USER MAPPING FOR ramsql SERVER opt_server", error.DuplicateObject, servers, "opt_server;tdd_server;typed");
    try run("ALTER USER MAPPING FOR ramsql SERVER opt_server OPTIONS (SET user 'v', ADD password 'p')");
    try expect("SELECT umuser, umoptions FROM pg_user_mapping ORDER BY umuser DESC", "10|{user=v,password=p};0|NULL");
    try sameState();
    try rejects("DROP SERVER opt_server", error.DependentObjects, servers, "opt_server;tdd_server;typed");
    try run("DROP USER MAPPING FOR PUBLIC SERVER opt_server");
    try run("DROP USER MAPPING IF EXISTS FOR PUBLIC SERVER opt_server");
    try run("DROP FOREIGN DATA WRAPPER pg_fdw CASCADE");
    try expect("SELECT COUNT(*) FROM pg_user_mapping", "0");
    try sameState();
    try rejects("DROP SERVER nosuch", error.UndefinedObject, servers, "tdd_server;typed");
    // Wrappers need a superuser; servers need USAGE on the wrapper.
    try run("CREATE ROLE outsider");
    try as("outsider");
    try rejects("CREATE FOREIGN DATA WRAPPER mine", error.InsufficientPrivilege, servers, "tdd_server;typed");
    try rejects("CREATE SERVER mine FOREIGN DATA WRAPPER tdd_fdw", error.InsufficientPrivilege, servers, "tdd_server;typed");
    try rejects("DROP SERVER tdd_server", error.InsufficientPrivilege, servers, "tdd_server;typed");
    try rejects("CREATE PUBLICATION mine", error.InsufficientPrivilege, servers, "tdd_server;typed");
    try as("ramsql");
    try run("COMMENT ON SERVER typed IS 'typed server'");
    try run("COMMENT ON FOREIGN DATA WRAPPER tdd_fdw IS 'wrapper'");
    try expect("SELECT obj_description(oid, 'pg_foreign_server') FROM pg_foreign_server WHERE srvname = 'typed'", "typed server");
    try run("DROP SERVER IF EXISTS nosuch, tdd_server");
    try run("DROP FOREIGN DATA WRAPPER tdd_fdw CASCADE");
    try expect(servers, "");
    try expect("SELECT COUNT(*) FROM pg_description WHERE classoid NOT IN (2601, 2617)", "0");
    try sameState();
    // Publications: catalog entries; no logical decoding or subscriptions.
    try expect("SELECT pubname FROM pg_publication ORDER BY pubname", "");
    try run("CREATE PUBLICATION all_pub FOR ALL TABLES");
    try run("CREATE PUBLICATION some_pub WITH (publish = 'insert, delete', publish_via_partition_root = true)");
    try run("CREATE PUBLICATION plain_pub");
    try expect("SELECT pubname, pubowner, puballtables, pubinsert, pubupdate, pubdelete, pubtruncate, pubviaroot, pubgencols FROM pg_publication ORDER BY pubname", "all_pub|10|t|t|t|t|t|f|n;plain_pub|10|f|t|t|t|t|f|n;some_pub|10|f|t|f|t|f|t|n");
    try metadata("SELECT pubname, puballtables FROM pg_publication", &.{ "pubname", "puballtables" }, &.{ 19, 16 });
    const publications = "SELECT pubname FROM pg_publication ORDER BY pubname";
    try rejects("CREATE PUBLICATION all_pub", error.DuplicateObject, publications, "all_pub;plain_pub;some_pub");
    try rejects("CREATE PUBLICATION p FOR TABLE tdd_a WHERE (id > 0)", error.UnsupportedStatement, publications, "all_pub;plain_pub;some_pub");
    try rejects("CREATE PUBLICATION p WITH (publish = 'insert, merge')", error.InvalidParameterValue, publications, "all_pub;plain_pub;some_pub");
    try rejects("CREATE SUBSCRIPTION s CONNECTION 'host=x' PUBLICATION all_pub WITH (create_slot = false)", error.UnsupportedStatement, publications, "all_pub;plain_pub;some_pub");
    try rejects("DROP PUBLICATION nosuch", error.UndefinedObject, publications, "all_pub;plain_pub;some_pub");
    try run("COMMENT ON PUBLICATION some_pub IS 'some'");
    try run("DROP PUBLICATION IF EXISTS nosuch, some_pub");
    try expect(publications, "all_pub;plain_pub");
    try expect("SELECT COUNT(*) FROM pg_description WHERE classoid NOT IN (2601, 2617)", "0");
    // Transactional: an aborted CREATE leaves nothing and returns its OID.
    const counter = db.oid_counter;
    const tx = try db.begin();
    try statement(tx, "CREATE PUBLICATION aborted");
    try statement(tx, "CREATE FOREIGN DATA WRAPPER aborted_fdw");
    db.abort(tx);
    try check(db.oid_counter == counter);
    try expect(publications, "all_pub;plain_pub");
    try sameState();
}

// ---- change records -----------------------------------------------------------

fn put(out: []u8, at: *usize, comptime T: type, value: T) void {
    const Bits = switch (@sizeOf(T)) {
        1 => u8,
        2 => u16,
        4 => u32,
        else => @compileError("record field"),
    };
    const bits: Bits = @bitCast(value);
    for (0..@sizeOf(T)) |index| out[at.* + index] = @truncate(bits >> @intCast(index * 8));
    at.* += @sizeOf(T);
}

/// A one-op record: header (version 1, flags 0, one op) and the op bytes.
fn objectRecord(out: []u8, op: u8, kind: u8, oid: u32, target: u32, grantee: u32, sub: i32, tail: []const u8) []const u8 {
    var at: usize = 0;
    put(out, &at, u16, 1);
    put(out, &at, u16, 0);
    put(out, &at, u32, 1);
    put(out, &at, u8, op);
    put(out, &at, u8, kind);
    put(out, &at, u32, oid);
    put(out, &at, u32, target);
    put(out, &at, u32, grantee);
    put(out, &at, i32, sub);
    @memcpy(out[at..][0..tail.len], tail);
    return out[0..at + tail.len];
}

fn replayFails(bytes: []const u8, wanted: anyerror) !void {
    if (replica.applyChangeRecord(bytes, &scratch)) |_| {
        std.debug.print("crafted record accepted at assertion {d}\n", .{assertions});
        return error.InvalidRecordAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("crafted record: {s} (wanted {s})\n", .{ @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn changeRecords() !void {
    try reset();
    try run("CREATE ROLE logged");
    try run("GRANT SELECT ON tdd_a TO logged");
    try run("COMMENT ON TABLE tdd_a IS 'logged'");
    try sameState();
    // Every object create carries owner, flags, name, roles and text; a
    // record that GRANTs on a table writes op 70 (acl kind 3).
    var used: usize = 0;
    var result: DB.Result = .{};
    try db.executeChanges("GRANT INSERT ON tdd_b TO logged", &result, &record, &used, null, null);
    try check(used > 8 and record[8] == 70 and record[9] == 3);
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 1;
    used = 0;
    try db.executeChanges("REVOKE INSERT ON tdd_b FROM logged", &result, &record, &used, null, null);
    try check(record[8] == 71 and record[9] == 3);
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 1;
    try sameState();
    const before = replica.oid_counter;
    var buffer: [256]u8 = undefined;
    const tail_ok = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 1, 'x', 0, 0, 0, 0, 0 };
    // Unknown kind, truncated bytes, bad key fields: InvalidChangeRecord.
    try replayFails(objectRecord(&buffer, 70, 10, 20000, 0, 0, 0, &tail_ok), error.InvalidChangeRecord);
    try replayFails(objectRecord(&buffer, 70, 1, 20000, 0, 0, 0, tail_ok[0..5]), error.InvalidChangeRecord);
    try replayFails(objectRecord(&buffer, 70, 1, 20000, 5, 0, 0, &tail_ok), error.InvalidChangeRecord);
    try replayFails(objectRecord(&buffer, 71, 6, 0, 1, 9999, 0, &.{}), error.InvalidChangeRecord);
    // A role with unknown attribute bits, a role named like a reserved one.
    var role_tail = tail_ok;
    role_tail[4] = 0x80;
    try replayFails(objectRecord(&buffer, 70, 1, 20000, 0, 0, 0, &role_tail), error.InvalidChangeRecord);
    const reserved_tail = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 6, 'p', 'u', 'b', 'l', 'i', 'c', 0, 0, 0, 0, 0 };
    try replayFails(objectRecord(&buffer, 70, 1, 20000, 0, 0, 0, &reserved_tail), error.ChangeRecordConflict);
    // OIDs below 16384 or already taken; names already taken.
    try replayFails(objectRecord(&buffer, 70, 1, 100, 0, 0, 0, &tail_ok), error.ChangeRecordConflict);
    try replayFails(objectRecord(&buffer, 70, 1, 16384, 0, 0, 0, &tail_ok), error.ChangeRecordConflict);
    const logged = try roleOid("logged");
    const taken_tail = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 6, 'l', 'o', 'g', 'g', 'e', 'd', 0, 0, 0, 0, 0 };
    try replayFails(objectRecord(&buffer, 70, 1, 20000, 0, 0, 0, &taken_tail), error.ChangeRecordConflict);
    // Grants on a missing table or to a missing role; dropping a missing
    // object; a dangling grant left by a dropped role.
    var acl_tail = [_]u8{ 10, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try replayFails(objectRecord(&buffer, 70, 3, 0, 99999, logged, 0, &acl_tail), error.ChangeRecordConflict);
    try replayFails(objectRecord(&buffer, 70, 3, 0, 16384, 99999, 0, &acl_tail), error.ChangeRecordConflict);
    acl_tail[4] = 0;
    try replayFails(objectRecord(&buffer, 70, 3, 0, 16384, logged, 0, &acl_tail), error.InvalidChangeRecord);
    try replayFails(objectRecord(&buffer, 71, 3, 0, 16386, logged, 0, &.{}), error.ChangeRecordConflict);
    try replayFails(objectRecord(&buffer, 71, 1, logged, 0, 0, 0, &.{}), error.ChangeRecordConflict);
    // A comment on a column past the table's last one.
    const comment_tail = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 0, 0, 1, 0, 'c', 0, 0 };
    try replayFails(objectRecord(&buffer, 70, 6, 0, 16384, 1259, 9, &comment_tail), error.ChangeRecordConflict);
    // Ops 72..79 are reserved for this lane: unknown today.
    try replayFails(objectRecord(&buffer, 73, 1, 20000, 0, 0, 0, &tail_ok), error.UnsupportedLogVersion);
    try check(replica.oid_counter == before);
    try sameState();
    // A record that is valid applies (a role created by a crafted op).
    try replica.applyChangeRecord(objectRecord(&buffer, 70, 1, 20000, 0, 0, 0, &tail_ok), &scratch);
    try same(try queryOn(&replica, "SELECT rolname, oid FROM pg_roles WHERE rolname = 'x'"), "x|20000");
    try check(replica.oid_counter == 20001 - 16384);
}

// ---- capacities -------------------------------------------------------------------

var small: Small = .{};

fn smallFails(source: []const u8, wanted: anyerror) !void {
    var result: Small.Result = .{};
    if (small.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(small.usage().pending_versions == 0 and small.usage().transactions == 0);
}

fn capacities() !void {
    var result: Small.Result = .{};
    try small.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT)", &result);
    // object_text_bytes: a 17-byte comment is 54000; 16 fit.
    try smallFails("COMMENT ON TABLE t IS '12345678901234567'", error.TextCapacity);
    try small.execute("COMMENT ON TABLE t IS '1234567890123456'", &result);
    // policy_roles: one role per policy.
    try small.execute("CREATE ROLE a", &result);
    try smallFails("CREATE POLICY p ON t TO a, PUBLIC USING (true)", error.ProgramLimitExceeded);
    try small.execute("CREATE POLICY p ON t TO a USING (id > 0)", &result);
    try smallFails("CREATE POLICY q ON t USING (id > 0 AND v > 0 AND id < 10)", error.TextCapacity);
    // catalog_objects: four versions in all, also inside one statement.
    try small.execute("CREATE ROLE b", &result);
    try smallFails("CREATE ROLE c", error.TableCapacity);
    try smallFails("ALTER ROLE b LOGIN", error.TableCapacity);
    try small.execute("DROP ROLE b", &result);
    try smallFails("CREATE ROLE c IN ROLE a", error.TableCapacity);
    try small.execute("CREATE ROLE c", &result);
    try same(try queryOn(&small, "SELECT rolname FROM pg_roles WHERE oid = 10 OR oid >= 16384 ORDER BY oid"), "ramsql;a;c");
    // Lists in one statement: Config.drop_list_items (64) names since the
    // multi-object DROP of B12 wave 7 (ddl-compat); one more is 54001.
    try small.execute("DROP ROLE IF EXISTS n1, n2, n3, n4, n5, n6, n7, n8, n9", &result);
    try smallFails("DROP ROLE IF EXISTS n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11, n12, n13, n14, n15, n16, n17, n18, n19, n20, n21, n22, n23, n24, n25, n26, n27, n28, n29, n30, n31, n32, n33, n34, n35, n36, n37, n38, n39, n40, n41, n42, n43, n44, n45, n46, n47, n48, n49, n50, n51, n52, n53, n54, n55, n56, n57, n58, n59, n60, n61, n62, n63, n64, n65", error.StatementTooComplex);
}

/// PostgreSQL exposes tables and columns according to distinct sets of
/// privileges (REL_18_3 src/backend/catalog/information_schema.sql).
fn relationDiscovery() !void {
    try reset();
    const tables = "SELECT table_name FROM information_schema.tables WHERE table_name IN ('tdd_a', 'tdd_b') ORDER BY table_name";
    const columns = "SELECT table_name, column_name FROM information_schema.columns WHERE table_name IN ('tdd_a', 'tdd_b') ORDER BY table_name, ordinal_position";
    const constraints = "SELECT table_name FROM information_schema.table_constraints WHERE table_name IN ('tdd_a', 'tdd_b') AND constraint_type = 'PRIMARY KEY' ORDER BY table_name";
    const keys = "SELECT table_name, column_name FROM information_schema.key_column_usage WHERE table_name IN ('tdd_a', 'tdd_b') ORDER BY table_name, ordinal_position";
    const catalog = "SELECT relname FROM pg_class WHERE relname IN ('tdd_a', 'tdd_b') ORDER BY relname";
    try run("CREATE ROLE discover_group");
    try run("CREATE ROLE discover_reader IN ROLE discover_group");
    try expect(tables, "tdd_a;tdd_b");
    try expect(columns, "tdd_a|id;tdd_a|g;tdd_a|v;tdd_b|id;tdd_b|v");
    try expect(constraints, "tdd_a;tdd_b");
    try expect(keys, "tdd_a|id;tdd_b|id");

    try as("discover_reader");
    try expect(tables, "");
    try expect(columns, "");
    try expect(constraints, "");
    try expect(keys, "");
    try expect(catalog, "tdd_a;tdd_b");
    try as("ramsql");
    try run("GRANT SELECT ON tdd_a TO discover_group");
    try run("GRANT DELETE ON tdd_b TO discover_reader");
    try as("discover_reader");
    try expect(tables, "tdd_a;tdd_b");
    try expect(columns, "tdd_a|id;tdd_a|g;tdd_a|v");
    try expect(constraints, "tdd_b");
    try expect(keys, "tdd_a|id");

    try as("ramsql");
    try run("REVOKE SELECT ON tdd_a FROM discover_group");
    try run("REVOKE DELETE ON tdd_b FROM discover_reader");
    try run("GRANT MAINTAIN ON tdd_a TO discover_reader");
    try run("GRANT REFERENCES ON tdd_b TO PUBLIC");
    try as("discover_reader");
    try expect(tables, "tdd_b");
    try expect(columns, "tdd_b|id;tdd_b|v");
    try expect(constraints, "tdd_b");
    try expect(keys, "tdd_b|id");
    try expect(catalog, "tdd_a;tdd_b");

    try as("ramsql");
    try run("REVOKE REFERENCES ON tdd_b FROM PUBLIC");
    try run("ALTER TABLE tdd_b OWNER TO discover_reader");
    try as("discover_reader");
    try expect(tables, "tdd_b");
    try expect(columns, "tdd_b|id;tdd_b|v");
    try expect(constraints, "tdd_b");
    try expect(keys, "tdd_b|id");
    try as("ramsql");

    try run("CREATE VIEW discover_view AS SELECT id FROM tdd_a");
    try run("CREATE MATERIALIZED VIEW discover_matview AS SELECT id FROM tdd_a");
    try expect("SELECT table_name FROM information_schema.tables WHERE table_name IN ('discover_view', 'discover_matview') ORDER BY table_name", "discover_view");
    try expect("SELECT table_name, column_name FROM information_schema.columns WHERE table_name IN ('discover_view', 'discover_matview') ORDER BY table_name", "discover_view|id");
    try as("discover_reader");
    try expect("SELECT relname, relkind FROM pg_class WHERE relname IN ('discover_view', 'discover_matview') ORDER BY relname", "discover_matview|m;discover_view|v");
    try expect("SELECT attname FROM pg_attribute a JOIN pg_class c ON a.attrelid = c.oid WHERE c.relname = 'discover_matview' AND a.attnum > 0 ORDER BY a.attnum", "id");
    try as("ramsql");
    try sameState();
}

fn rowSecuritySetting() !void {
    try reset();
    try run("CREATE ROLE rls_reader");
    try run("CREATE ROLE rls_bypass BYPASSRLS");
    try run("GRANT SELECT, INSERT, UPDATE, DELETE ON tdd_a TO rls_reader, rls_bypass");
    try run("GRANT SELECT ON tdd_b TO rls_reader");
    try run("ALTER TABLE tdd_a ENABLE ROW LEVEL SECURITY");
    try expect("SHOW row_security", "on");
    try run("SET row_security = off");
    try expect("SELECT current_setting('row_security')", "off");
    try expect("SELECT COUNT(*) FROM tdd_a", "4");
    try as("rls_bypass");
    try expect("SELECT COUNT(*) FROM tdd_a", "4");
    try as("rls_reader");
    try expect("SELECT COUNT(*) FROM tdd_b", "3");
    try fails("SELECT id FROM tdd_a WHERE false", error.InsufficientPrivilege);
    try fails("SELECT a.id FROM tdd_b b JOIN tdd_a a ON a.id=b.id", error.InsufficientPrivilege);
    try fails("INSERT INTO tdd_a VALUES (9, 9, 9)", error.InsufficientPrivilege);
    try fails("UPDATE tdd_a SET v=0 WHERE false", error.InsufficientPrivilege);
    try fails("DELETE FROM tdd_a WHERE false", error.InsufficientPrivilege);
    try fails("WITH changed AS (DELETE FROM tdd_a RETURNING id) SELECT * FROM changed", error.InsufficientPrivilege);
    const copy_tx = try db.begin();
    if (db.copyBegin(copy_tx, "COPY tdd_a FROM STDIN", false)) |_| {
        return error.InvalidStatementAccepted;
    } else |err| try check(err == error.InsufficientPrivilege);
    db.abort(copy_tx);
    try run("RESET row_security");
    try expect("SELECT COUNT(*) FROM tdd_a", "0");

    try as("ramsql");
    try run("CREATE POLICY visible_ids ON tdd_a USING (id > 1)");
    try run("ALTER TABLE tdd_a OWNER TO rls_reader");
    try as("rls_reader");
    try run("SET row_security = off");
    try expect("SELECT COUNT(*) FROM tdd_a", "4");
    try run("ALTER TABLE tdd_a FORCE ROW LEVEL SECURITY");
    try fails("SELECT COUNT(*) FROM tdd_a", error.InsufficientPrivilege);
    try expect("SELECT set_config('row_security','on',false)", "on");
    try expect("SELECT id FROM tdd_a ORDER BY id", "2;3;4");
    try run("SET row_security = off");
    const local = try db.begin();
    try statement(local, "SET LOCAL row_security = on");
    try same(try rows(local, "SELECT COUNT(*) FROM tdd_a"), "3");
    try commit(local);
    try expect("SHOW row_security", "off");
    try fails("SELECT COUNT(*) FROM tdd_a", error.InsufficientPrivilege);
    try fails("SET row_security = bogus", error.InvalidSettingValue);
    try expect("SHOW row_security", "off");
    try run("RESET row_security");
    try expect("SHOW row_security", "on");
    try expect("SELECT COUNT(*) FROM tdd_a", "3");
    try as("ramsql");
    try sameState();
}

fn namespaceAclProjection() !void {
    try reset();
    try run("CREATE ROLE inspectors");
    try run("CREATE SCHEMA export_scope");
    try expect("SELECT pg_typeof(nspacl)::text FROM pg_namespace WHERE nspname='export_scope'", "aclitem[]");
    try expect("SELECT nspacl IS NULL FROM pg_namespace WHERE nspname='export_scope'", "t");
    try expect("SELECT acldefault('n',nspowner)::text FROM pg_namespace WHERE nspname='export_scope'", "{ramsql=UC/ramsql}");
    try run("GRANT USAGE ON SCHEMA export_scope TO inspectors");
    try expect("SELECT nspacl::text FROM pg_namespace WHERE nspname='export_scope'", "{ramsql=UC/ramsql,inspectors=U/ramsql}");
    try run("REVOKE USAGE ON SCHEMA export_scope FROM ramsql");
    try expect("SELECT nspacl::text FROM pg_namespace WHERE nspname='export_scope'", "{ramsql=C/ramsql,inspectors=U/ramsql}");
    try run("REVOKE USAGE ON SCHEMA export_scope FROM inspectors");
    try expect("SELECT nspacl::text FROM pg_namespace WHERE nspname='export_scope'", "{ramsql=C/ramsql}");
    try same(try query(&replica, "SELECT nspacl::text FROM pg_namespace WHERE nspname='export_scope'"), "{ramsql=C/ramsql}");
}

fn namespaceOwnerTransfer() !void {
    try reset();
    try run("CREATE ROLE first_owner");
    try run("CREATE ROLE final_owner");
    try run("CREATE ROLE archive_reader");
    try run("CREATE SCHEMA owned_archive");
    const ownership = "SELECT rolname,nspacl::text FROM pg_namespace JOIN pg_roles ON nspowner=pg_roles.oid WHERE nspname='owned_archive'";
    try run("ALTER SCHEMA owned_archive OWNER TO ramsql");
    const created = db.catalog.findSchema("owned_archive", .{ .csn = db.csn }) orelse return error.NamespaceMissing;
    try check(db.catalog_objects.findKey(&.{ .kind = .schema_owner, .target = created.oid }, .{ .csn = db.csn }) == null);
    try expect(ownership, "ramsql|NULL");
    try rejects("ALTER SCHEMA owned_archive OWNER TO no_such_role", error.UndefinedObject, ownership, "ramsql|NULL");

    const pending = try db.begin();
    try statement(pending, "ALTER SCHEMA owned_archive OWNER TO first_owner");
    try same(try rows(pending, ownership), "first_owner|NULL");
    try expect(ownership, "ramsql|NULL");
    db.abort(pending);
    try expect(ownership, "ramsql|NULL");

    try run("ALTER SCHEMA owned_archive OWNER TO first_owner");
    try run("GRANT USAGE ON SCHEMA owned_archive TO archive_reader");
    try run("REVOKE USAGE ON SCHEMA owned_archive FROM first_owner");
    try rejects("DROP ROLE first_owner", error.DependentObjects, ownership, "first_owner|{first_owner=C/first_owner,archive_reader=U/first_owner}");
    try run("ALTER SCHEMA owned_archive OWNER TO final_owner");
    try expect(ownership, "final_owner|{final_owner=C/final_owner,archive_reader=U/final_owner}");
    try same(try query(&replica, ownership), "final_owner|{final_owner=C/final_owner,archive_reader=U/final_owner}");
    try run("DROP ROLE first_owner");
    try run("GRANT USAGE ON SCHEMA owned_archive TO final_owner");
    try expect(ownership, "final_owner|{final_owner=UC/final_owner,archive_reader=U/final_owner}");
    try as("final_owner");
    try run("CREATE TABLE owned_archive.owner_table (id int)");
    try run("DROP TABLE owned_archive.owner_table");
    try as("ramsql");
    var invalid: [256]u8 = undefined;
    const owner_tail = [_]u8{ 10, 0, 0, 0 } ++ [_]u8{0} ** 14;
    try replayFails(objectRecord(&invalid, 70, 18, 0, 99999, 0, 0, &owner_tail), error.ChangeRecordConflict);
    try run("DROP SCHEMA owned_archive");
    try run("DROP ROLE final_owner");
    try same(try query(&replica, ownership), "");
}

fn largeObjectMetadata() !void {
    try reset();
    try run("CREATE ROLE blobowner");
    try run("CREATE ROLE blobreader");
    const owner = try roleOid("blobowner");
    const reader = try roleOid("blobreader");
    const snapshot = "SELECT oid,pg_get_userbyid(lomowner),lomacl::text,obj_description(oid,'pg_largeobject') FROM pg_largeobject_metadata ORDER BY oid";
    try metadata("SELECT pg_catalog.lo_create(NULL),lo_creat(NULL),lo_unlink(NULL)", &.{"lo_create","lo_creat","lo_unlink"}, &.{26,26,23});
    try expect("SELECT pg_catalog.lo_create(NULL),lo_creat(NULL),lo_unlink(NULL)", "NULL|NULL|NULL");
    try expect("SELECT oid,provolatile FROM pg_proc WHERE proname='lo_create'", "715|v");
    try expect("SELECT oid,provolatile FROM pg_proc WHERE proname='lo_creat'", "957|v");
    try expect("SELECT oid,provolatile FROM pg_proc WHERE proname='lo_unlink'", "964|v");
    try same(try renderResult(DB, &(try replicate("SELECT pg_catalog.lo_create('55000')"))), "55000");
    try expect(snapshot, "55000|ramsql|NULL|NULL");
    try fails("SELECT lo_create(55000)", error.PrimaryKeyViolation);
    try fails("SELECT lo_unlink(55001)", error.UndefinedObject);
    try fails("SELECT lo_create(55001),lo_create(55001)", error.PrimaryKeyViolation);
    try expect("SELECT COUNT(*) FROM pg_largeobject_metadata WHERE oid=55001", "0");

    try run("GRANT SELECT ON LARGE OBJECT 55000 TO blobreader");
    try run("GRANT UPDATE ON LARGE OBJECT 55000 TO blobowner");
    try run("COMMENT ON LARGE OBJECT 55000 IS 'stored comment'");
    try run("ALTER LARGE OBJECT 55000 OWNER TO blobowner");
    try expect(snapshot, "55000|blobowner|{blobowner=rw/blobowner,blobreader=r/blobowner}|stored comment");
    try same(try query(&replica, snapshot), "55000|blobowner|{blobowner=rw/blobowner,blobreader=r/blobowner}|stored comment");
    try same(try query(&replica, "SELECT oid,lomacl,acldefault('L',lomowner) FROM pg_largeobject_metadata ORDER BY lomowner,lomacl::text,oid"),
        "55000|{blobowner=rw/blobowner,blobreader=r/blobowner}|{blobowner=rw/blobowner}");
    try fails("DROP ROLE blobowner", error.DependentObjects);
    try fails("DROP ROLE blobreader", error.DependentObjects);
    forceRole(reader);
    try fails("SELECT lo_unlink(55000)", error.InsufficientPrivilege);
    try fails("COMMENT ON LARGE OBJECT 55000 IS 'denied'", error.InsufficientPrivilege);
    try run("GRANT UPDATE ON LARGE OBJECT 55000 TO blobreader");
    try expect(snapshot, "55000|blobowner|{blobowner=rw/blobowner,blobreader=r/blobowner}|stored comment");
    forceRole(owner);
    try fails("ALTER LARGE OBJECT 55000 OWNER TO blobreader", error.InsufficientPrivilege);
    forceRole(0);
    // lo_compat_privileges skips the read, write and owner checks
    // (be-fsstubs.c, r13 security); the denied write names the object.
    forceRole(reader);
    try failsMessage("SELECT lo_put(55000, 0, 'x')", error.InsufficientPrivilege, "permission denied for large object 55000");
    forceRole(0);
    try run("SET lo_compat_privileges = on");
    forceRole(reader);
    try expect("SELECT has_largeobject_privilege(55000, 'UPDATE')", "t");
    forceRole(0);
    try run("RESET lo_compat_privileges");
    forceRole(reader);
    try expect("SELECT has_largeobject_privilege(55000, 'UPDATE')", "f");
    forceRole(0);

    const slot = try db.begin();
    try db.savepoint(slot, "blob");
    try statement(slot, "SELECT lo_create(55001)");
    try statement(slot, "REVOKE SELECT ON LARGE OBJECT 55000 FROM blobreader");
    try same(try rows(slot, "SELECT COUNT(*) FROM pg_largeobject_metadata"), "2");
    _ = try db.rollbackTo(slot, "blob");
    try same(try rows(slot, snapshot), "55000|blobowner|{blobowner=rw/blobowner,blobreader=r/blobowner}|stored comment");
    db.abort(slot);

    const read_only = try db.begin();
    try db.beginModes(read_only, .{ .read_only = true });
    try statementFails(read_only, "SELECT lo_create(55001)", error.ReadOnlyTransaction);
    db.abort(read_only);

    const first = try db.begin();
    const second = try db.begin();
    try statement(first, "SELECT lo_create(55002)");
    try parks(second, "SELECT lo_create(55002)");
    db.abort(first);
    try resumed(second, "SELECT lo_create(55002)");
    try same(try rows(second, "SELECT COUNT(*) FROM pg_largeobject_metadata WHERE oid=55002"), "1");
    db.abort(second);
    try expect("SELECT COUNT(*) FROM pg_largeobject_metadata WHERE oid=55002", "0");

    const before_auto = replica.oid_counter;
    try run("SELECT lo_unlink(lo_creat(-1))");
    try check(replica.oid_counter == db.oid_counter and replica.oid_counter > before_auto);

    try run("SELECT lo_create('4294967295')");
    try expect("SELECT oid FROM pg_largeobject_metadata WHERE oid='4294967295'", "4294967295");
    try run("SELECT lo_unlink('4294967295')");
    try run("SELECT lo_create(CAST('tdd_b'::regclass AS oid))");
    try run("COMMENT ON LARGE OBJECT 55000 IS NULL");
    try run("DROP TABLE tdd_b");
    try expect("SELECT COUNT(*) FROM pg_largeobject_metadata", "2");
    try same(try query(&replica, "SELECT COUNT(*) FROM pg_largeobject_metadata"), "2");

    var buffer: [128]u8 = undefined;
    try replayFails(objectRecord(&buffer, 71, 20, 1, 55000, 0, 0, ""), error.InvalidChangeRecord);
    try replayFails(objectRecord(&buffer, 71, 20, 0, 55000, 0, 0, ""), error.ChangeRecordConflict);
    try same(try query(&replica, "SELECT COUNT(*) FROM pg_largeobject_metadata"), "2");

    try run("REVOKE ALL PRIVILEGES ON LARGE OBJECT 55000 FROM blobreader,blobowner");
    try expect("SELECT lomacl FROM pg_largeobject_metadata WHERE oid=55000", "{}");
    try run("SELECT lo_unlink(55000)");
    try run("DROP ROLE blobowner,blobreader");
    try same(try query(&replica, "SELECT COUNT(*) FROM pg_largeobject_metadata WHERE oid=55000"), "0");
}

fn largeObjectDelegation() !void {
    try reset();
    try run("CREATE ROLE lo_alice");
    try run("CREATE ROLE lo_bob");
    try run("CREATE ROLE lo_carol");
    try run("SELECT lo_create(56000)");
    const acl = "SELECT lomacl::text FROM pg_largeobject_metadata WHERE oid=56000";
    try rejects("GRANT SELECT ON LARGE OBJECT 56000,56001 TO lo_alice WITH GRANT OPTION", error.UndefinedObject, acl, "NULL");
    try run("GRANT SELECT ON LARGE OBJECT 56000 TO lo_alice WITH GRANT OPTION");
    try run("SET SESSION AUTHORIZATION lo_alice");
    try run("RESET ALL");
    try expect("SELECT current_user,session_user", "lo_alice|lo_alice");
    try run("GRANT SELECT ON LARGE OBJECT 56000 TO lo_bob WITH GRANT OPTION");
    try run("RESET SESSION AUTHORIZATION");
    try run("SET ROLE lo_bob");
    try run("GRANT SELECT ON LARGE OBJECT 56000 TO lo_carol");
    try run("RESET SESSION AUTHORIZATION");
    const chain = "{ramsql=rw/ramsql,lo_alice=r*/ramsql,lo_bob=r*/lo_alice,lo_carol=r/lo_bob}";
    try expect(acl, chain);
    try same(try query(&replica, acl), chain);

    // A syntactically correct drop of the root cannot leave an orphaned
    // delegated grant in a replayed record.
    var encoded: [128]u8 = undefined;
    try replayFails(objectRecord(&encoded, 71, 21, 0, 56000, try roleOid("lo_alice"), 0, ""), error.ChangeRecordConflict);
    try same(try query(&replica, acl), chain);
    try rejects("REVOKE GRANT OPTION FOR SELECT ON LARGE OBJECT 56000 FROM lo_alice RESTRICT", error.DependentObjects, acl, chain);
    try run("REVOKE GRANT OPTION FOR SELECT ON LARGE OBJECT 56000 FROM lo_alice CASCADE");
    try expect(acl, "{ramsql=rw/ramsql,lo_alice=r/ramsql}");
    try same(try query(&replica, acl), "{ramsql=rw/ramsql,lo_alice=r/ramsql}");

    const alice = try roleOid("lo_alice");
    db.default_session_state.session_role = alice;
    try fails("SET SESSION AUTHORIZATION ramsql", error.InsufficientPrivilege);
    try run("SET SESSION AUTHORIZATION lo_alice");
    try expect("SELECT current_user,session_user", "lo_alice|lo_alice");
    db.default_session_state.session_role = 10;
    try run("RESET SESSION AUTHORIZATION");
    try expect("SELECT current_user,session_user", "ramsql|ramsql");

    // A valid role can have more than 64 bytes in its SQL-quoted form.
    const quoted = "\"q" ++ "\"\"" ** 31 ++ "\"";
    try run("CREATE ROLE " ++ quoted);
    try run("SET SESSION AUTHORIZATION " ++ quoted);
    try expect("SELECT session_user", "q" ++ "\"" ** 31);
    try run("RESET SESSION AUTHORIZATION");
}

fn largeObjectAclValues() !void {
    try reset();
    const first = "wide_first_" ++ "a" ** 20;
    const second = "wide_second_" ++ "b" ** 19;
    const third = "wide_third_" ++ "c" ** 20;
    try run("CREATE ROLE " ++ first);
    try run("CREATE ROLE " ++ second);
    try run("CREATE ROLE " ++ third);
    try run("SELECT lo_create(56001)");
    try run("ALTER LARGE OBJECT 56001 OWNER TO " ++ first);
    try run("GRANT SELECT ON LARGE OBJECT 56001 TO " ++ second ++ "," ++ third);
    const expected = "{" ++ first ++ "=rw/" ++ first ++ "," ++ second ++ "=r/" ++ first ++ "," ++ third ++ "=r/" ++ first ++ "}";
    try check(expected.len > 128);

    var original: DB.Result = .{};
    var copy: DB.Result = .{};
    var original_bytes: [DB.Result.value_bytes]u8 = undefined;
    var copied_bytes: [DB.Result.value_bytes]u8 = undefined;
    original.bindValueMemory(&original_bytes);
    copy.bindValueMemory(&copied_bytes);
    const projection = "SELECT lomacl,lomacl::text FROM pg_largeobject_metadata ORDER BY lomacl::text";
    try db.execute(projection, &original);
    try check(original.row_count == 1 and original.column_count == 2);
    try same(original.row(0)[1].text.slice(), expected);
    try copy.copyFromChecked(&original);

    try run("REVOKE SELECT ON LARGE OBJECT 56001 FROM " ++ second);
    try db.execute(projection, &original);
    try same(copy.row(0)[1].text.slice(), expected);
    var buffer: [512]u8 = undefined;
    try same(try DB.Io.format(&copy.row(0)[0], false, DB.Result.default_session, &buffer), expected);

    try run("CREATE TABLE lo_acl_value(value text)");
    try fails("INSERT INTO lo_acl_value SELECT lomacl::text FROM pg_largeobject_metadata", error.TextCapacity);
    try expect("SELECT COUNT(*) FROM lo_acl_value", "0");
}

fn largeObjectDefaultPrivileges() !void {
    try reset();
    try run("CREATE ROLE lo_creator");
    try run("CREATE ROLE lo_default_reader");
    try run("CREATE ROLE lo_default_member");
    const owner = try roleOid("lo_creator");
    const reader = try roleOid("lo_default_reader");
    const catalog = "SELECT defaclnamespace,defaclobjtype,defaclacl::text FROM pg_default_acl";
    const visible = "SELECT oid,lomacl::text FROM pg_largeobject_metadata ORDER BY oid";
    try as("lo_creator");
    try run("SELECT lo_create(56300)");
    try run("ALTER DEFAULT PRIVILEGES GRANT SELECT ON LARGE OBJECTS TO lo_default_reader WITH GRANT OPTION");
    try run("SELECT lo_create(56301)");
    try expect(catalog, "0|L|{lo_creator=rw/lo_creator,lo_default_reader=r*/lo_creator}");
    const def_oid = try std.fmt.parseInt(u32, try query(&db, "SELECT oid FROM pg_default_acl"), 10);
    try check(def_oid >= 16384);
    var encoded: [128]u8 = undefined;
    try replayFails(objectRecord(&encoded, 71, 22, def_oid, owner, owner, 0, ""), error.ChangeRecordConflict);
    try run("ALTER DEFAULT PRIVILEGES REVOKE GRANT OPTION FOR SELECT ON LARGE OBJECTS FROM lo_default_reader RESTRICT");
    try check(def_oid == try std.fmt.parseInt(u32, try query(&db, "SELECT oid FROM pg_default_acl"), 10));
    try run("SELECT lo_create(56302)");
    try run("ALTER DEFAULT PRIVILEGES REVOKE SELECT ON LARGE OBJECTS FROM lo_default_reader CASCADE");
    try expect(catalog, "");
    try run("SELECT lo_create(56303)");
    const rows_expected = "56300|NULL;56301|{lo_creator=rw/lo_creator,lo_default_reader=r*/lo_creator};56302|{lo_creator=rw/lo_creator,lo_default_reader=r/lo_creator};56303|NULL";
    try expect(visible, rows_expected);
    try same(try query(&replica, visible), rows_expected);
    forceRole(reader);
    try fails("ALTER DEFAULT PRIVILEGES FOR ROLE lo_creator GRANT SELECT ON LARGE OBJECTS TO PUBLIC", error.InsufficientPrivilege);
    forceRole(owner);
    try fails("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON LARGE OBJECTS TO PUBLIC", error.InvalidGrantOperation);
    try fails("ALTER DEFAULT PRIVILEGES GRANT SELECT ON LARGE OBJECTS TO PUBLIC WITH GRANT OPTION", error.InvalidGrantOperation);
    try run("ALTER DEFAULT PRIVILEGES REVOKE SELECT ON LARGE OBJECTS FROM CURRENT_ROLE");
    try fails("SELECT lo_from_bytea(56304,''::bytea)", error.InsufficientPrivilege);
    try expect("SELECT COUNT(*) FROM pg_largeobject_metadata WHERE oid=56304", "0");
    try run("ALTER DEFAULT PRIVILEGES GRANT SELECT ON LARGE OBJECTS TO CURRENT_ROLE");
    try expect(catalog, "");
    try as("ramsql");

    try run("GRANT lo_creator TO lo_default_member");
    try as("lo_default_member");
    try run("ALTER DEFAULT PRIVILEGES FOR USER lo_creator GRANT SELECT ON LARGE OBJECTS TO PUBLIC");
    try run("SELECT lo_create(56305)");
    try expect("SELECT lomacl::text FROM pg_largeobject_metadata WHERE oid=56305", "NULL");
    try as("lo_creator");
    try run("SELECT lo_create(56306)");
    try expect("SELECT lomacl::text FROM pg_largeobject_metadata WHERE oid=56306", "{lo_creator=rw/lo_creator,=r/lo_creator}");
    try as("ramsql");
    try run("ALTER DEFAULT PRIVILEGES FOR ROLE lo_creator,lo_default_member GRANT SELECT ON LARGE OBJECTS TO lo_default_reader");
    try expect("SELECT COUNT(*) FROM pg_default_acl", "2");
    try fails("DROP ROLE lo_default_reader", error.DependentObjects);
    try same(try query(&replica, "SELECT COUNT(*) FROM pg_default_acl"), "2");
}

/// regoper / regoperator / regcollation / regconfig / regdictionary input
/// and output, to_regoper / to_regoperator / to_regcollation and
/// to_regtypemod (regproc.sql).
fn regTypes() !void {
    try expect("SELECT regoper('||/')::text, regoperator('+(int4,int4)')::text, to_regoper('pg_catalog.||/')::text", "||/|+(integer,integer)|||/");
    try expect("SELECT 551::regoper::text, 551::regoperator::text, 0::regoper::text, 484::regoperator::text", "pg_catalog.+|+(integer,integer)|0|-(NONE,bigint)");
    try expect("SELECT to_regoper('||//') IS NULL, to_regoperator('++(int4,int4)') IS NULL, to_regoper('ng_catalog.||/') IS NULL, to_regoper('-') IS NULL", "t|t|t|t");
    try failsMessage("SELECT regoper('||//')", error.UndefinedFunction, "operator does not exist: ||//");
    try failsMessage("SELECT regoper('-')", error.AmbiguousFunction, "more than one operator named -");
    try failsMessage("SELECT regoperator('ng_catalog.+(int4,int4)')", error.UndefinedFunction, "operator does not exist: ng_catalog.+(int4,int4)");
    try failsMessage("SELECT regoperator('-')", error.InvalidTextRepresentation, "expected a left parenthesis");
    try failsMessage("SELECT regoperator('+(int4')", error.InvalidTextRepresentation, "expected a right parenthesis");
    try failsMessage("SELECT regoperator('+(int4)')", error.Syntax, "missing argument");
    try failsMessage("SELECT regoperator('+(int4,int4,int4)')", error.ProgramLimitExceeded, "too many arguments");
    try expect("SELECT regcollation('\"POSIX\"')::text, to_regcollation('pg_catalog.\"POSIX\"')::text, to_regcollation('notacollation') IS NULL, 0::regcollation::text", "\"POSIX\"|\"POSIX\"|t|-");
    try failsMessage("SELECT regcollation('ng_catalog.\"POSIX\"')", error.UndefinedObject, "collation \"ng_catalog.POSIX\" for encoding \"UTF8\" does not exist");
    try expect("SELECT 'english'::regconfig::text, 'simple'::regdictionary::text, 'simple'::regconfig::oid", "english|simple|3748");
    try failsMessage("SELECT 'no_such_config'::regconfig", error.UndefinedObject, "text search configuration \"no_such_config\" does not exist");
    try failsMessage("SELECT 'no_such_dictionary'::regdictionary", error.UndefinedObject, "text search dictionary \"no_such_dictionary\" does not exist");
    try expect("SELECT pg_typeof(regoper('||/'))::text, pg_typeof(to_regcollation('C'))::text", "regoper|regcollation");
    try expect("SELECT to_regtypemod('text'), to_regtypemod('timestamp(4)'), to_regtypemod('no_such_type(4)'), to_regtypemod('varchar(32)')", "-1|4|NULL|36");
    try expect("SELECT to_regproc('now')::text, to_regprocedure('abs(numeric)')::text, to_regtype('varchar(32)')::text", "now|abs(numeric)|character varying");
    try expect("SELECT message, sql_error_code FROM pg_input_error_info('ng_catalog.pg_class', 'regclass')", "relation \"ng_catalog.pg_class\" does not exist|42P01");
    try expect("SELECT message, sql_error_code FROM pg_input_error_info('Nonexistent', 'regnamespace')", "schema \"nonexistent\" does not exist|3F000");
    try expect("SELECT message, sql_error_code FROM pg_input_error_info('-', 'regoper')", "more than one operator named -|42725");
    try expect("SELECT message, sql_error_code FROM pg_input_error_info('no_such_type', 'regtype')", "type \"no_such_type\" does not exist|42704");
    try expect("SELECT pg_input_is_valid('ng_catalog.\"POSIX\"', 'regcollation'), to_regnamespace('foo.bar') IS NULL", "f|t");
    try failsMessage("SELECT regnamespace('foo.bar')", error.InvalidName, "invalid name syntax");
}

/// Event triggers (event_trigger.c): the catalog, the event_trigger
/// return type, CREATE's checks in PostgreSQL's order, firing around DDL
/// (top level, nested in a function, a DROP list once), the enable modes
/// with session_replication_role, and ALTER / COMMENT / DROP.
fn eventTriggers() !void {
    try run("CREATE TABLE evt_log (ev TEXT, tag TEXT)");
    try run("CREATE FUNCTION evt_log_fn() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO evt_log VALUES (tg_event, tg_tag); END $$");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start EXECUTE PROCEDURE pg_backend_pid()", error.InvalidObjectDefinition, "function pg_backend_pid must return type event_trigger");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start EXECUTE PROCEDURE evt_missing()", error.UndefinedFunction, "function evt_missing() does not exist");
    try failsMessage("SELECT evt_log_fn()", error.UnsupportedStatement, "trigger functions can only be called as triggers");
    try failsMessage("CREATE FUNCTION evt_arg(a TEXT) RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN END $$", error.InvalidFunctionDefinition, "event trigger functions cannot have declared arguments");
    try failsMessage("CREATE FUNCTION evt_sql() RETURNS event_trigger LANGUAGE sql AS $$ SELECT 1 $$", error.InvalidFunctionDefinition, "SQL functions cannot return type event_trigger");
    try failsMessage("CREATE FUNCTION evt_sql() RETURNS trigger LANGUAGE sql AS $$ SELECT 1 $$", error.InvalidFunctionDefinition, "SQL functions cannot return type trigger");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON elephant_bootstrap EXECUTE PROCEDURE evt_log_fn()", error.Syntax, "unrecognized event name \"elephant_bootstrap\"");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start WHEN food IN ('sandwich') EXECUTE PROCEDURE evt_log_fn()", error.Syntax, "unrecognized filter variable \"food\"");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start WHEN tag IN ('create table', 'create skunkcabbage') EXECUTE PROCEDURE evt_log_fn()", error.Syntax, "filter value \"create skunkcabbage\" not recognized for filter variable \"tag\"");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start WHEN tag IN ('DROP EVENT TRIGGER') EXECUTE PROCEDURE evt_log_fn()", error.UnsupportedStatement, "event triggers are not supported for DROP EVENT TRIGGER");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start WHEN tag IN ('CREATE ROLE') EXECUTE PROCEDURE evt_log_fn()", error.UnsupportedStatement, "event triggers are not supported for CREATE ROLE");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON table_rewrite WHEN tag IN ('CREATE TABLE') EXECUTE PROCEDURE evt_log_fn()", error.UnsupportedStatement, "event triggers are not supported for CREATE TABLE");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON login WHEN tag IN ('CREATE TABLE') EXECUTE PROCEDURE evt_log_fn()", error.UnsupportedStatement, "tag filtering is not supported for login event triggers");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start WHEN tag IN ('create table') AND tag IN ('CREATE FUNCTION') EXECUTE PROCEDURE evt_log_fn()", error.Syntax, "filter variable \"tag\" specified more than once");
    try fails("CREATE EVENT TRIGGER evt_bad ON ddl_command_start EXECUTE PROCEDURE evt_log_fn('argument not allowed')", error.Syntax);
    try run("CREATE ROLE evt_user");
    try as("evt_user");
    try failsMessage("CREATE EVENT TRIGGER evt_bad ON ddl_command_start EXECUTE PROCEDURE evt_log_fn()", error.InsufficientPrivilege, "permission denied to create event trigger \"evt_bad\"");
    try check(std.mem.eql(u8, db.errorReport(error.InsufficientPrivilege).?.text(.hint), "Must be superuser to create an event trigger."));
    try as("ramsql");
    try expect("SELECT count(*) FROM pg_event_trigger", "0");
    try run("CREATE EVENT TRIGGER evt_start ON ddl_command_start EXECUTE PROCEDURE evt_log_fn()");
    try run("CREATE EVENT TRIGGER evt_end ON ddl_command_end WHEN TAG IN ('create table', 'DROP TABLE', 'create function') EXECUTE FUNCTION evt_log_fn()");
    try failsMessage("CREATE EVENT TRIGGER evt_start ON ddl_command_end EXECUTE PROCEDURE evt_log_fn()", error.DuplicateObject, "event trigger \"evt_start\" already exists");
    try expect("SELECT evtname, evtevent, evtenabled, evttags FROM pg_event_trigger ORDER BY evtname", "evt_end|ddl_command_end|O|{\"CREATE TABLE\",\"DROP TABLE\",\"CREATE FUNCTION\"};evt_start|ddl_command_start|O|NULL");
    try expect("SELECT count(*) FROM pg_event_trigger WHERE evtfoid = (SELECT oid FROM pg_proc WHERE proname = 'evt_log_fn')", "2");
    try expect("SELECT prorettype = 'event_trigger'::regtype FROM pg_proc WHERE proname = 'evt_log_fn'", "t");
    try same(try query(&replica, "SELECT evtname, evtenabled FROM pg_event_trigger ORDER BY evtname"), "evt_end|O;evt_start|O");
    // Row statements fire nothing; DDL fires start, then end.
    try run("INSERT INTO evt_log VALUES ('x', 'y')");
    try run("DELETE FROM evt_log");
    try run("CREATE TABLE evt_t1 (a INTEGER)");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_start|CREATE TABLE;ddl_command_end|CREATE TABLE");
    try same(try query(&replica, "SELECT ev, tag FROM evt_log"), "ddl_command_start|CREATE TABLE;ddl_command_end|CREATE TABLE");
    // Disabled: only the end trigger; replica role: ORIGIN ones are quiet.
    try run("DELETE FROM evt_log");
    try run("ALTER EVENT TRIGGER evt_start DISABLE");
    try expect("SELECT evtenabled FROM pg_event_trigger WHERE evtname = 'evt_start'", "D");
    try run("CREATE TABLE evt_t2 (a INTEGER)");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_end|CREATE TABLE");
    try run("DELETE FROM evt_log");
    try run("ALTER EVENT TRIGGER evt_start ENABLE REPLICA");
    try run("SET session_replication_role = replica");
    try run("CREATE TABLE evt_t3 (a INTEGER)");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_start|CREATE TABLE");
    try run("RESET session_replication_role");
    try run("DELETE FROM evt_log");
    try run("ALTER EVENT TRIGGER evt_start ENABLE ALWAYS");
    try run("SET event_triggers = off");
    try run("DROP TABLE evt_t3");
    try expect("SELECT count(*) FROM evt_log", "0");
    try run("RESET event_triggers");
    try run("ALTER EVENT TRIGGER evt_start ENABLE");
    try expect("SELECT evtenabled FROM pg_event_trigger WHERE evtname = 'evt_start'", "O");
    // A DROP list fires once; COMMENT, GRANT and a nested CREATE fire too.
    try run("DROP TABLE evt_t1, evt_t2");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_start|DROP TABLE;ddl_command_end|DROP TABLE");
    try run("DELETE FROM evt_log");
    try run("COMMENT ON TABLE evt_log IS 'log'");
    try run("GRANT SELECT ON evt_log TO evt_user");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_start|COMMENT;ddl_command_start|GRANT");
    try run("DELETE FROM evt_log");
    try run("CREATE FUNCTION evt_make() RETURNS INTEGER LANGUAGE plpgsql AS $$ BEGIN CREATE TABLE evt_t4 (a INTEGER); RETURN 0; END $$");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_start|CREATE FUNCTION;ddl_command_end|CREATE FUNCTION");
    try run("DELETE FROM evt_log");
    try run("SELECT evt_make()");
    try expect("SELECT ev, tag FROM evt_log", "ddl_command_start|CREATE TABLE;ddl_command_end|CREATE TABLE");
    try run("DROP TABLE evt_t4");
    try run("DROP FUNCTION evt_make()");
    // ALTER: owner (superusers only), rename, comment, drop.
    try failsMessage("ALTER EVENT TRIGGER evt_start OWNER TO evt_user", error.InsufficientPrivilege, "permission denied to change owner of event trigger \"evt_start\"");
    try check(std.mem.eql(u8, db.errorReport(error.InsufficientPrivilege).?.text(.hint), "The owner of an event trigger must be a superuser."));
    try run("ALTER ROLE evt_user SUPERUSER");
    try run("ALTER EVENT TRIGGER evt_start OWNER TO evt_user");
    try expect("SELECT r.rolname FROM pg_event_trigger e JOIN pg_roles r ON r.oid = e.evtowner WHERE e.evtname = 'evt_start'", "evt_user");
    try failsMessage("ALTER EVENT TRIGGER evt_start RENAME TO evt_end", error.DuplicateObject, "event trigger \"evt_end\" already exists");
    try run("ALTER EVENT TRIGGER evt_start RENAME TO evt_first");
    try failsMessage("DROP EVENT TRIGGER evt_start", error.UndefinedObject, "event trigger \"evt_start\" does not exist");
    try run("DROP EVENT TRIGGER IF EXISTS evt_start");
    try run("COMMENT ON EVENT TRIGGER evt_first IS 'first'");
    try expect("SELECT d.description FROM pg_description d JOIN pg_event_trigger e ON e.oid = d.objoid WHERE d.classoid = 'pg_event_trigger'::regclass", "first");
    try failsMessage("DROP ROLE evt_user", error.DependentObjects, "role \"evt_user\" cannot be dropped because some objects depend on it");
    try check(std.mem.indexOf(u8, db.errorReport(error.DependentObjects).?.text(.detail), "owner of event trigger evt_first") != null);
    try run("ALTER ROLE evt_user NOSUPERUSER");
    try as("evt_user");
    try failsMessage("DROP EVENT TRIGGER evt_end", error.InsufficientPrivilege, "must be owner of event trigger evt_end");
    try as("ramsql");
    try run("DROP OWNED BY evt_user");
    try expect("SELECT evtname FROM pg_event_trigger", "evt_end");
    try expect("SELECT count(*) FROM pg_description WHERE classoid = 'pg_event_trigger'::regclass", "0");
    try run("DROP EVENT TRIGGER evt_end");
    try same(try query(&replica, "SELECT count(*) FROM pg_event_trigger"), "0");
    try run("DROP ROLE evt_user");
    try run("DROP FUNCTION evt_log_fn()");
    try run("DROP TABLE evt_log");
}

/// pg_settings_get_flags and pg_show_all_settings with PostgreSQL 18.7's
/// categories and flags (guc_tables.c data, guc_flags.sig).
fn settingFlags() !void {
    try expect("SELECT pg_settings_get_flags('search_path')", "{EXPLAIN}");
    try expect("SELECT pg_settings_get_flags('DATA_CHECKSUMS')", "{NOT_IN_SAMPLE,RUNTIME_COMPUTED}");
    try expect("SELECT pg_settings_get_flags('event_triggers')", "{}");
    try expect("SELECT pg_settings_get_flags('does_not_exist'), pg_settings_get_flags(NULL)", "NULL|NULL");
    try expect("SELECT setting, unit, category, context, vartype, source, min_val, max_val, boot_val FROM pg_settings WHERE name = 'authentication_timeout'",
        "60|s|Connections and Authentication / Authentication|sighup|integer|default|1|600|60");
    try expect("SELECT setting, unit FROM pg_settings WHERE name = 'bgwriter_flush_after'", "64|8kB");
    try expect("SELECT enumvals, setting FROM pg_settings WHERE name = 'archive_mode'", "{always,on,off}|off");
    try expect("SELECT count(*) FROM pg_settings WHERE name = 'default_with_oids'", "0");
    try run("SET event_triggers = off");
    try expect("SELECT setting, source, boot_val FROM pg_show_all_settings() WHERE name = 'event_triggers'", "off|session|on");
    try run("RESET event_triggers");
    // The lateral form over every parameter runs in the pg-settings
    // contract (this workspace holds 128 rows).
}

/// pg_class.relfilenode: a relation with storage has its own OID as its
/// file number, a view none.
fn relationFileNodes() !void {
    try run("CREATE TABLE rfn_t (a INTEGER PRIMARY KEY)");
    try run("CREATE VIEW rfn_v AS SELECT a FROM rfn_t");
    try run("CREATE SEQUENCE rfn_s");
    try expect("SELECT relname, relfilenode = oid, relfilenode = 0 FROM pg_class WHERE relname IN ('rfn_t', 'rfn_v', 'rfn_s', 'rfn_t_pkey') ORDER BY relname", "rfn_s|t|f;rfn_t|t|f;rfn_t_pkey|t|f;rfn_v|f|t");
    try run("DROP VIEW rfn_v");
    try run("DROP TABLE rfn_t");
    try run("DROP SEQUENCE rfn_s");
}

/// Memberships granted by a role (PostgreSQL 16+): GRANTED BY records the
/// grantor, DROP ROLE lists them, REASSIGN OWNED keeps them and DROP OWNED
/// removes them; ADMIN through an INHERIT FALSE edge still counts
/// (is_admin_of_role follows every membership).
fn grantedMemberships() !void {
    try run("CREATE ROLE gm_1");
    try run("CREATE ROLE gm_2");
    try run("CREATE ROLE gm_3");
    try run("CREATE ROLE gm_4");
    try run("GRANT gm_1 TO gm_2 WITH ADMIN OPTION");
    try run("GRANT gm_1 TO gm_3 GRANTED BY gm_2");
    try expect("SELECT pg_get_userbyid(member), pg_get_userbyid(grantor) FROM pg_auth_members WHERE roleid = 'gm_1'::regrole ORDER BY 1", "gm_2|ramsql;gm_3|gm_2");
    try failsMessage("DROP ROLE gm_2", error.DependentObjects, "role \"gm_2\" cannot be dropped because some objects depend on it");
    try same(db.errorReport(error.DependentObjects).?.text(.detail), "privileges for membership of role gm_3 in role gm_1");
    try run("REASSIGN OWNED BY gm_2 TO gm_4");
    try fails("DROP ROLE gm_2", error.DependentObjects);
    try run("DROP OWNED BY gm_2");
    try expect("SELECT pg_get_userbyid(member) FROM pg_auth_members WHERE roleid = 'gm_1'::regrole ORDER BY 1", "gm_2");
    try run("DROP ROLE gm_2");
    try same(try query(&replica, "SELECT count(*) FROM pg_auth_members WHERE roleid = 'gm_1'::regrole"), "0");
    // ADMIN held by a group reached through an INHERIT FALSE edge.
    try run("GRANT gm_1 TO gm_3 WITH ADMIN OPTION");
    try run("GRANT gm_3 TO gm_4 WITH INHERIT FALSE");
    try run("ALTER ROLE gm_4 CREATEROLE");
    try as("gm_4");
    try run("COMMENT ON ROLE gm_1 IS 'admin through a non-inheriting edge'");
    try as("ramsql");
    try run("COMMENT ON ROLE gm_1 IS NULL");
    try run("DROP ROLE gm_4");
    try run("DROP ROLE gm_3");
    try run("DROP ROLE gm_1");
}

/// pg_describe_object (getObjectDescription) over the kinds this catalog
/// keeps; names are schema-qualified when not visible.
fn objectDescriptions() !void {
    try run("CREATE SCHEMA od_s");
    try run("CREATE TABLE od_t (a INTEGER PRIMARY KEY, b TEXT)");
    try run("CREATE TABLE od_s.od_hidden (a INTEGER)");
    try run("CREATE VIEW od_v AS SELECT a FROM od_t");
    try run("CREATE SEQUENCE od_seq");
    try run("CREATE FUNCTION od_f(INTEGER) RETURNS INTEGER LANGUAGE sql AS 'SELECT $1'");
    try run("CREATE PROCEDURE od_p() LANGUAGE sql AS 'SELECT 1'");
    try run("CREATE ROLE od_role");
    try run("ALTER TABLE od_t ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY od_pol ON od_t USING (true)");
    try expect("SELECT pg_describe_object('pg_class'::regclass, 'od_t'::regclass, 0), pg_describe_object('pg_class'::regclass, 'od_t'::regclass, 2)", "table od_t|column b of table od_t");
    try expect("SELECT pg_describe_object('pg_class'::regclass, 'od_s.od_hidden'::regclass, 0), pg_describe_object('pg_class'::regclass, 'od_v'::regclass, 0)", "table od_s.od_hidden|view od_v");
    try expect("SELECT pg_describe_object('pg_class'::regclass, 'od_seq'::regclass, 0), pg_describe_object('pg_class'::regclass, 'od_t_pkey'::regclass, 0)", "sequence od_seq|index od_t_pkey");
    try expect("SELECT pg_describe_object('pg_proc'::regclass, 'od_f'::regproc, 0), pg_describe_object('pg_proc'::regclass, 'od_p'::regproc, 0)", "function od_f(integer)|procedure od_p()");
    try expect("SELECT pg_describe_object('pg_namespace'::regclass, 'od_s'::regnamespace, 0), pg_describe_object('pg_authid'::regclass, 'od_role'::regrole, 0)", "schema od_s|role od_role");
    try expect("SELECT pg_describe_object(classid, objid, 0) FROM (SELECT 'pg_policy'::regclass AS classid, oid AS objid FROM pg_policy WHERE polname = 'od_pol') p", "policy od_pol on table od_t");
    try expect("SELECT pg_describe_object('pg_class'::regclass, 0, 0), pg_describe_object(NULL, 1, 0)", "NULL|NULL");
    // getObjectDescription's "constraint %s on %s" (round 16).
    try expect("SELECT pg_describe_object(classid, objid, 0) FROM (SELECT 'pg_constraint'::regclass AS classid, oid AS objid FROM pg_constraint WHERE conname = 'od_t_pkey') c", "constraint od_t_pkey on table od_t");
    try run("DROP POLICY od_pol ON od_t");
    try run("DROP ROLE od_role");
    try run("DROP PROCEDURE od_p()");
    try run("DROP FUNCTION od_f(INTEGER)");
    try run("DROP SEQUENCE od_seq");
    try run("DROP VIEW od_v");
    try run("DROP TABLE od_t");
    try run("DROP SCHEMA od_s CASCADE");
}

/// Policies whose expressions read a view (the view's rows as its owner
/// sees them), and recursion through a view back to the policy's table.
fn viewPolicies() !void {
    try run("CREATE TABLE vp_allowed (name TEXT)");
    try run("INSERT INTO vp_allowed VALUES ('one'), ('three')");
    try run("CREATE VIEW vp_names AS SELECT name FROM vp_allowed");
    try run("CREATE TABLE vp_data (id INTEGER, name TEXT)");
    try run("INSERT INTO vp_data VALUES (1, 'one'), (2, 'two'), (3, 'three')");
    try run("CREATE ROLE vp_reader");
    try run("GRANT SELECT ON vp_data, vp_names TO vp_reader");
    try run("ALTER TABLE vp_data ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY vp_p ON vp_data USING (name IN (SELECT name FROM vp_names))");
    try as("vp_reader");
    try expect("SELECT id FROM vp_data ORDER BY id", "1;3");
    // The view reads its table with its owner's privileges.
    try fails("SELECT name FROM vp_allowed", error.InsufficientPrivilege);
    try as("ramsql");
    try same(try query(&replica, "SELECT count(*) FROM pg_policy WHERE polname = 'vp_p'"), "1");
    // A view over the policy's own table makes the policy recursive when
    // its owner is subject to row security (a superuser owner bypasses it).
    try run("CREATE VIEW vp_loop AS SELECT name FROM vp_data");
    try run("CREATE ROLE vp_owner");
    try run("GRANT SELECT ON vp_data, vp_names TO vp_owner");
    try run("ALTER VIEW vp_loop OWNER TO vp_owner");
    try run("CREATE POLICY vp_q ON vp_data USING (name IN (SELECT name FROM vp_loop))");
    try run("GRANT SELECT ON vp_loop TO vp_reader");
    try as("vp_reader");
    try failsMessage("SELECT id FROM vp_data", error.InvalidObjectDefinition, "infinite recursion detected in policy for relation \"vp_data\"");
    try as("ramsql");
    try run("DROP POLICY vp_q ON vp_data");
    try run("DROP VIEW vp_loop");
    try run("DROP OWNED BY vp_owner");
    try run("DROP ROLE vp_owner");
    try run("DROP POLICY vp_p ON vp_data");
    try run("DROP TABLE vp_data");
    try run("DROP VIEW vp_names");
    try run("DROP TABLE vp_allowed");
    try run("DROP ROLE vp_reader");
}

/// pg_identify_object, pg_identify_object_as_address and
/// pg_get_object_address (objectaddress.c): records whose fields bind by
/// name and become columns in FROM; addresses round-trip.
fn objectIdentities() !void {
    try run("CREATE SCHEMA oi_s");
    try run("CREATE TABLE oi_s.oi_t (a INTEGER PRIMARY KEY, b TEXT)");
    try run("CREATE VIEW oi_s.oi_v AS SELECT a FROM oi_s.oi_t");
    try run("CREATE FUNCTION oi_s.oi_f(INTEGER, TEXT) RETURNS INTEGER LANGUAGE sql AS 'SELECT $1'");
    try run("CREATE ROLE oi_role");
    try run("ALTER TABLE oi_s.oi_t ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY oi_pol ON oi_s.oi_t USING (true)");
    try expect("SELECT (pg_identify_object('pg_class'::regclass, 'oi_s.oi_t'::regclass, 0)).*", "table|oi_s|oi_t|oi_s.oi_t");
    try expect("SELECT (pg_identify_object('pg_class'::regclass, 'oi_s.oi_t'::regclass, 2)).identity", "oi_s.oi_t.b");
    try expect("SELECT type, schema, name, identity FROM pg_identify_object('pg_proc'::regclass, 'oi_s.oi_f'::regproc, 0)", "function|oi_s|NULL|oi_s.oi_f(integer,pg_catalog.text)");
    try expect("SELECT * FROM pg_identify_object('pg_type'::regclass, 'int4[]'::regtype, 0)", "type|pg_catalog|_int4|integer[]");
    try expect("SELECT * FROM pg_identify_object('pg_authid'::regclass, 'oi_role'::regrole, 0)", "role|NULL|oi_role|oi_role");
    try expect("SELECT * FROM pg_identify_object_as_address('pg_proc'::regclass, 'oi_s.oi_f'::regproc, 0)", "function|{oi_s,oi_f}|{integer,pg_catalog.text}");
    // An undefined object keeps its class's type (getObjectTypeDescription
    // with missing_ok; r7 security lane), the other fields NULL.
    try expect("SELECT * FROM pg_identify_object('pg_class'::regclass, 0, 0)", "relation|NULL|NULL|NULL");
    try expect("SELECT pg_get_object_address('table', '{oi_s,oi_t}', '{}') = ROW('pg_class'::regclass::oid, 'oi_s.oi_t'::regclass::oid, 0)", "t");
    try expect("SELECT objsubid FROM pg_get_object_address('table column', '{oi_s,oi_t,b}', '{}')", "2");
    // Round trips through the address of each kind.
    try expect("SELECT i.type, i.identity FROM pg_get_object_address('policy', '{oi_s,oi_t,oi_pol}', '{}') a, pg_identify_object(a.classid, a.objid, a.objsubid) i", "policy|oi_pol on oi_s.oi_t");
    try expect("SELECT i.identity FROM pg_get_object_address('function', '{oi_s,oi_f}', '{int4,text}') a, pg_identify_object_as_address(a.classid, a.objid, a.objsubid) x(t, n, g), pg_get_object_address(t, n, g) b, pg_identify_object(b.classid, b.objid, b.objsubid) i", "oi_s.oi_f(integer,pg_catalog.text)");
    try expect("SELECT i.identity FROM pg_get_object_address('schema', '{oi_s}', '{}') a, pg_identify_object(a.classid, a.objid, a.objsubid) i", "oi_s");
    // pg_split_walfile_name (stable, misc_functions r11): its OUT
    // parameters are the columns in FROM.
    try expect("SELECT segment_number > 0, timeline_id FROM pg_split_walfile_name('000000010000000100000000')", "t|1");
    try expect("SELECT * FROM pg_split_walfile_name(NULL)", "NULL|NULL");
    try expect("SELECT segment_number, file_offset FROM pg_walfile_name_offset('0/0'::pg_lsn + 16777217), pg_split_walfile_name(file_name)", "1|1");
    // gist_translate_cmptype_common: COMPARE_OVERLAP, COMPARE_EQ, other.
    try expect("SELECT gist_translate_cmptype_common(7), gist_translate_cmptype_common(3), gist_translate_cmptype_common(6), pg_typeof(gist_translate_cmptype_common(1))", "3|18|0|smallint");
    // PostgreSQL's errors.
    try failsMessage("SELECT pg_get_object_address('stone', '{}', '{}')", error.InvalidParameterValue, "unrecognized object type \"stone\"");
    try failsMessage("SELECT pg_get_object_address('table', '{}', '{}')", error.InvalidParameterValue, "name list length must be at least 1");
    try failsMessage("SELECT pg_get_object_address('table', '{NULL}', '{}')", error.NullValueNotAllowed, "name or argument lists may not contain nulls");
    try failsMessage("SELECT pg_get_object_address('view column', '{one}', '{}')", error.InvalidParameterValue, "unsupported object type \"view column\"");
    try failsMessage("SELECT pg_get_object_address('table', '{oi_s,zwei}', '{}')", error.TableNotFound, "relation \"oi_s.zwei\" does not exist");
    try failsMessage("SELECT pg_get_object_address('view', '{oi_s,oi_t}', '{}')", error.WrongObjectType, "\"oi_s.oi_t\" is not a view");
    try failsMessage("SELECT pg_get_object_address('table column', '{eins}', '{}')", error.Syntax, "column name must be qualified");
    try failsMessage("SELECT pg_get_object_address('function', '{oi_s,zwei}', '{integer}')", error.UndefinedFunction, "function oi_s.zwei(integer) does not exist");
    try failsMessage("SELECT pg_get_object_address('aggregate', '{eins}', '{}')", error.UndefinedFunction, "aggregate eins(*) does not exist");
    try failsMessage("SELECT pg_get_object_address('type', '{a,b}', '{}')", error.InvalidParameterValue, "name list length must be exactly 1");
    try failsMessage("SELECT pg_get_object_address('schema', '{one}', '{}')", error.UndefinedSchema, "schema \"one\" does not exist");
    try failsMessage("SELECT pg_get_object_address('large object', '{blargh}', '{}')", error.InvalidTextRepresentation, "invalid input syntax for type oid: \"blargh\"");
    try failsMessage("SELECT pg_get_object_address('trigger', '{oi_s,oi_t,nope}', '{}')", error.UndefinedObject, "trigger \"nope\" for table \"oi_s.oi_t\" does not exist");
    // get_object_address_opf_member (object_address.sql).
    try failsMessage("SELECT pg_get_object_address('operator of access method', '{btree,integer_ops,1}', '{int4,bool}')", error.UndefinedObject, "operator 1 (int4, bool) of operator family integer_ops for access method btree does not exist");
    try failsMessage("SELECT pg_get_object_address('operator of access method', '{btree,integer_ops,99}', '{int4,int4}')", error.UndefinedObject, "operator 99 (int4, int4) of operator family integer_ops for access method btree does not exist");
    try failsMessage("SELECT pg_get_object_address('function of access method', '{btree,integer_ops,99}', '{int4,int4}')", error.UndefinedObject, "function 99 (int4, int4) of operator family integer_ops for access method btree does not exist");
    try failsMessage("SELECT pg_get_object_address('operator of access method', '{btree,nope_ops,1}', '{int4,int4}')", error.UndefinedObject, "operator family \"nope_ops\" does not exist for access method \"btree\"");
    try expect("SELECT classid::regclass::text, objid = (SELECT oid FROM pg_amop WHERE amopfamily = 1976 AND amoplefttype = 23 AND amoprighttype = 23 AND amopstrategy = 1), objsubid FROM pg_get_object_address('operator of access method', '{btree,integer_ops,1}', '{integer,integer}')", "pg_amop|t|0");
    try run("DROP POLICY oi_pol ON oi_s.oi_t");
    try run("DROP ROLE oi_role");
    try run("DROP SCHEMA oi_s CASCADE");
}

/// CREATE SUBSCRIPTION and CREATE TRANSFORM as catalog objects, and
/// pg_get_object_address / pg_identify_object / pg_describe_object of every
/// kind of object_address.sql (round 21, security lane): identities as in
/// its expected output, each address found again from its own parts.
const AddressCase = struct { kind: []const u8, names: []const u8, args: []const u8, identity: []const u8, long: bool = false };
const address_cases = [_]AddressCase{
        .{ .kind = "default acl", .names = "{oa_user,oa_s}", .args = "{r}", .identity = "default acl|NULL|NULL|for role oa_user in schema oa_s on tables" },
        .{ .kind = "default acl", .names = "{oa_user}", .args = "{r}", .identity = "default acl|NULL|NULL|for role oa_user on tables" },
        .{ .kind = "function", .names = "{pg_catalog,pg_identify_object}", .args = "{pg_catalog.oid,pg_catalog.oid,int4}", .identity = "function|pg_catalog|NULL|pg_catalog.pg_identify_object(pg_catalog.oid,pg_catalog.oid,integer)", .long = true },
        .{ .kind = "user mapping", .names = "{oa_user}", .args = "{integer}", .identity = "user mapping|NULL|NULL|oa_user on server integer" },
        .{ .kind = "access method", .names = "{btree}", .args = "{}", .identity = "access method|NULL|btree|btree" },
        .{ .kind = "operator of access method", .names = "{btree,integer_ops,1}", .args = "{integer,integer}", .identity = "operator of access method|NULL|NULL|operator 1 (integer, integer) of pg_catalog.integer_ops USING btree", .long = true },
        .{ .kind = "function of access method", .names = "{btree,integer_ops,2}", .args = "{integer,integer}", .identity = "function of access method|NULL|NULL|function 2 (integer, integer) of pg_catalog.integer_ops USING btree", .long = true },
        .{ .kind = "default value", .names = "{oa_s,t,b}", .args = "{}", .identity = "default value|NULL|NULL|for oa_s.t.b" },
        .{ .kind = "cast", .names = "{int8}", .args = "{int4}", .identity = "cast|NULL|NULL|(bigint AS integer)" },
        .{ .kind = "table constraint", .names = "{oa_s,t,a_chk}", .args = "{}", .identity = "table constraint|oa_s|NULL|a_chk on oa_s.t" },
        .{ .kind = "domain constraint", .names = "{oa_s.d}", .args = "{domconstr}", .identity = "domain constraint|oa_s|NULL|domconstr on oa_s.d" },
        .{ .kind = "conversion", .names = "{pg_catalog,koi8_r_to_mic}", .args = "{}", .identity = "conversion|pg_catalog|koi8_r_to_mic|pg_catalog.koi8_r_to_mic" },
        .{ .kind = "language", .names = "{plpgsql}", .args = "{}", .identity = "language|NULL|plpgsql|plpgsql" },
        .{ .kind = "operator class", .names = "{btree,int4_ops}", .args = "{}", .identity = "operator class|pg_catalog|int4_ops|pg_catalog.int4_ops USING btree" },
        .{ .kind = "operator family", .names = "{btree,integer_ops}", .args = "{}", .identity = "operator family|pg_catalog|integer_ops|pg_catalog.integer_ops USING btree" },
        .{ .kind = "operator", .names = "{+}", .args = "{int4,int4}", .identity = "operator|pg_catalog|NULL|pg_catalog.+(integer,integer)" },
        .{ .kind = "collation", .names = "{default}", .args = "{}", .identity = "collation|pg_catalog|\"default\"|pg_catalog.\"default\"" },
        .{ .kind = "statistics object", .names = "{oa_s,t_stat}", .args = "{}", .identity = "statistics object|oa_s|t_stat|oa_s.t_stat" },
        .{ .kind = "text search dictionary", .names = "{oa_s,dict}", .args = "{}", .identity = "text search dictionary|oa_s|dict|oa_s.dict" },
        .{ .kind = "transform", .names = "{int}", .args = "{sql}", .identity = "transform|NULL|NULL|for integer language sql" },
        .{ .kind = "subscription", .names = "{oa_sub}", .args = "{}", .identity = "subscription|NULL|oa_sub|oa_sub" },
        .{ .kind = "publication relation", .names = "{oa_s,t}", .args = "{oa_pub}", .identity = "publication relation|NULL|NULL|oa_s.t in publication oa_pub" },
        .{ .kind = "publication namespace", .names = "{oa_s}", .args = "{oa_pub_schema}", .identity = "publication namespace|NULL|NULL|oa_s in publication oa_pub_schema" },
};

/// PreventInTransactionBlock (25001).
fn blockFails(source: []const u8, message: []const u8) !void {
    const tx = try db.begin();
    defer db.abort(tx);
    var result: DB.Result = .{};
    if (db.statement(tx, source, &result, .{})) |_| return error.InvalidStatementAccepted else |err| {
        try check(err == error.ActiveSqlTransaction);
        try same(if (db.errorReport(err)) |report| report.text(.message) else "", message);
    }
}

/// Longer texts than DB's.
const Wide = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 64, .result_rows = 64, .work_rows = 128, .name_bytes = 63, .text_bytes = 512, .nulls_first_ascending = false, .integer_bits = 32, .relations = 16, .expr_nodes = 1024 });
var wide_db: Wide = .{};
/// The server's inline text size, longer values in value memory.
const Narrow = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 64, .result_rows = 64, .work_rows = 128, .name_bytes = 63, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .relations = 16, .expr_nodes = 1024 });
var narrow_db: Narrow = .{};
var narrow_heap: [1 << 20]u8 align(16) = undefined;
var narrow_scratch: [1 << 20]u8 align(16) = undefined;
var narrow_values: [1 << 18]u8 = undefined;

fn objectAddressKinds() !void {
    // subscription.sql's option errors, in PostgreSQL's order.
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (nope)", error.Syntax, "unrecognized subscription parameter: \"nope\"");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (binary, binary)", error.Syntax, "conflicting or redundant options");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (binary = foo)", error.Syntax, "binary requires a Boolean value");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (streaming = foo)", error.Syntax, "streaming requires a Boolean value or \"parallel\"");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (origin = foo)", error.InvalidParameterValue, "unrecognized origin value: \"foo\"");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (connect = false, copy_data = true)", error.Syntax, "connect = false and copy_data = true are mutually exclusive options");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (slot_name = NONE, enabled = true)", error.Syntax, "slot_name = NONE and enabled = true are mutually exclusive options");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (slot_name = NONE)", error.Syntax, "subscription with slot_name = NONE must also set enabled = false");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION 'testconn' PUBLICATION bar WITH (connect = false)", error.Syntax, "invalid connection string syntax: missing \"=\" after \"testconn\" in connection info string");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION foo, bar, foo WITH (connect = false)", error.DuplicateObject, "publication name \"foo\" used more than once");
    try blockFails("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar", "CREATE SUBSCRIPTION ... WITH (create_slot = true) cannot run inside a transaction block");

    try run("CREATE USER oa_user");
    try as("oa_user");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (connect = false)", error.InsufficientPrivilege, "permission denied to create subscription");
    try as("ramsql");
    try run("CREATE SCHEMA oa_s");
    try run("CREATE TABLE oa_s.t (a INTEGER PRIMARY KEY CONSTRAINT a_chk CHECK (a > 0), b TEXT DEFAULT 'hello')");
    try run("CREATE DOMAIN oa_s.d AS int4 CONSTRAINT domconstr CHECK (value > 0)");
    try run("CREATE STATISTICS oa_s.t_stat ON a, b FROM oa_s.t");
    try run("CREATE TEXT SEARCH DICTIONARY oa_s.dict (template = simple)");
    try run("CREATE FOREIGN DATA WRAPPER oa_fdw");
    try run("CREATE SERVER integer FOREIGN DATA WRAPPER oa_fdw");
    try run("CREATE USER MAPPING FOR oa_user SERVER integer");
    try run("ALTER DEFAULT PRIVILEGES FOR ROLE oa_user IN SCHEMA oa_s GRANT ALL ON TABLES TO oa_user");
    try run("ALTER DEFAULT PRIVILEGES FOR ROLE oa_user REVOKE DELETE ON TABLES FROM oa_user");
    try run("CREATE PUBLICATION oa_pub FOR TABLE oa_s.t");
    try run("CREATE PUBLICATION oa_pub_schema FOR TABLES IN SCHEMA oa_s");
    try run("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (connect = false, slot_name = NONE)");
    try failsMessage("CREATE SUBSCRIPTION oa_sub CONNECTION '' PUBLICATION bar WITH (connect = false)", error.DuplicateObject, "subscription \"oa_sub\" already exists");
    try run("CREATE SUBSCRIPTION oa_two CONNECTION 'dbname=x' PUBLICATION p1, p2 WITH (connect = false, binary, streaming = off, origin = NONE, disable_on_error = true)");
    try expect("SELECT subname, subenabled, subbinary, substream, subtwophasestate, subdisableonerr, subpasswordrequired, subrunasowner, subfailover, subconninfo, subslotname, subsynccommit, subpublications, suborigin FROM pg_subscription ORDER BY subname", "oa_sub|f|f|p|d|f|t|f|f||NULL|off|{bar}|any;oa_two|f|t|f|d|t|t|f|f|dbname=x|oa_two|off|{p1,p2}|none");
    try run("ALTER SUBSCRIPTION oa_two RENAME TO oa_three");
    try expect("SELECT subname, subslotname FROM pg_subscription ORDER BY subname", "oa_sub|NULL;oa_three|oa_two");
    // The slot is at the publisher: only a slotless subscription can go.
    try failsMessage("DROP SUBSCRIPTION oa_three", error.UnsupportedStatement, "");
    try blockFails("DROP SUBSCRIPTION oa_three", "DROP SUBSCRIPTION cannot run inside a transaction block");
    try failsMessage("DROP SUBSCRIPTION nope", error.UndefinedObject, "subscription \"nope\" does not exist");
    try run("DROP SUBSCRIPTION IF EXISTS nope");

    // CreateTransform's checks, then object_address.sql's transform.
    try failsMessage("CREATE TRANSFORM FOR oa_s.d LANGUAGE sql (FROM SQL WITH FUNCTION prsd_lextype(internal))", error.WrongObjectType, "data type oa_s.d is a domain");
    try failsMessage("CREATE TRANSFORM FOR int LANGUAGE nope (FROM SQL WITH FUNCTION prsd_lextype(internal))", error.UndefinedObject, "language \"nope\" does not exist");
    try failsMessage("CREATE TRANSFORM FOR int LANGUAGE sql (FROM SQL WITH FUNCTION int4recv(internal))", error.InvalidObjectDefinition, "return data type of FROM SQL function must be internal");
    try failsMessage("CREATE TRANSFORM FOR int LANGUAGE sql (TO SQL WITH FUNCTION prsd_lextype(internal))", error.InvalidObjectDefinition, "return data type of TO SQL function must be the transform data type");
    try failsMessage("CREATE FUNCTION oa_s.tf(int) RETURNS int LANGUAGE sql AS 'select $1 + 1' TRANSFORM FOR TYPE int", error.UndefinedObject, "transform for type integer language \"sql\" does not exist");
    try run("CREATE TRANSFORM FOR int LANGUAGE SQL (FROM SQL WITH FUNCTION prsd_lextype(internal), TO SQL WITH FUNCTION int4recv(internal))");
    try failsMessage("CREATE TRANSFORM FOR int LANGUAGE SQL (FROM SQL WITH FUNCTION prsd_lextype(internal))", error.DuplicateObject, "transform for type integer language \"sql\" already exists");
    try run("CREATE OR REPLACE TRANSFORM FOR int LANGUAGE SQL (FROM SQL WITH FUNCTION prsd_lextype(internal), TO SQL WITH FUNCTION int4recv(internal))");
    try expect("SELECT trftype::regtype::text, trflang, trffromsql::oid, trftosql::oid FROM pg_transform", "integer|14|3721|2406");
    try run("CREATE FUNCTION oa_s.tf(int) RETURNS int LANGUAGE sql AS 'select $1 + 1' TRANSFORM FOR TYPE int");
    try expect("SELECT protrftypes, oa_s.tf(4), pg_get_functiondef('oa_s.tf'::regproc) LIKE E'%\\n TRANSFORM FOR TYPE integer\\n LANGUAGE sql\\n%' FROM pg_proc WHERE proname = 'tf'", "{23}|5|t");

    for (address_cases) |case| {
        var source: [1024]u8 = undefined;
        errdefer std.debug.print("object address: {s} {s}\n", .{ case.kind, case.names });
        var wanted: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(&source, "SELECT i.*, a = b FROM pg_get_object_address('{s}', '{s}', '{s}') a, pg_identify_object(a.classid, a.objid, a.objsubid) i, pg_identify_object_as_address(a.classid, a.objid, a.objsubid) x(t, n, g), pg_get_object_address(t, n, g) b", .{ case.kind, case.names, case.args });
        // Built-in objects whose texts pass the main fixture's 128 bytes.
        const got = if (case.long) try queryOn(&wide_db, text) else try query(&db, text);
        try same(got, try std.fmt.bufPrint(&wanted, "{s}|t", .{case.identity}));
    }
    const describe = "SELECT pg_describe_object(classid, objid, objsubid) FROM pg_get_object_address(";
    try expect(describe ++ "'default value', '{oa_s,t,b}', '{}')", "default value for column b of table oa_s.t");
    try expect(describe ++ "'cast', '{int8}', '{int4}')", "cast from bigint to integer");
    try expect(describe ++ "'operator', '{+}', '{int4,int4}')", "operator +(integer,integer)");
    try expect(describe ++ "'operator class', '{btree,int4_ops}', '{}')", "operator class int4_ops for access method btree");
    try expect(describe ++ "'operator of access method', '{btree,integer_ops,1}', '{int4,int4}')", "operator 1 (integer, integer) of operator family integer_ops for access method btree: <(integer,integer)");
    try expect(describe ++ "'default acl', '{oa_user,oa_s}', '{r}')", "default privileges on new relations belonging to role oa_user in schema oa_s");
    try expect(describe ++ "'publication relation', '{oa_s,t}', '{oa_pub}')", "publication of table oa_s.t in publication oa_pub");
    try expect(describe ++ "'publication namespace', '{oa_s}', '{oa_pub_schema}')", "publication of schema oa_s in publication oa_pub_schema");
    try expect(describe ++ "'user mapping', '{oa_user}', '{integer}')", "user mapping for oa_user on server integer");
    try expect(describe ++ "'transform', '{int}', '{sql}')", "transform for integer language sql");
    try expect(describe ++ "'subscription', '{oa_sub}', '{}')", "subscription oa_sub");
    try expect(describe ++ "'conversion', '{koi8_r_to_mic}', '{}')", "conversion koi8_r_to_mic");
    // No object: type only, and no description.
    try expect("SELECT i.*, pg_describe_object(3576, 0, 0), pg_describe_object(826, 0, 0) FROM pg_identify_object('pg_transform'::regclass, 0, 0) i", "transform|NULL|NULL|NULL|NULL|NULL");

    try failsMessage("SELECT pg_get_object_address('cast', '{int4}', '{date}')", error.UndefinedObject, "cast from type integer to type date does not exist");
    try failsMessage("SELECT pg_get_object_address('table constraint', '{oa_s,t,nope}', '{}')", error.UndefinedObject, "constraint \"nope\" for table \"t\" does not exist");
    try failsMessage("SELECT pg_get_object_address('default value', '{oa_s,t,a}', '{}')", error.UndefinedObject, "default value for column \"a\" of relation \"oa_s.t\" does not exist");
    try failsMessage("SELECT pg_get_object_address('operator class', '{btree,nope}', '{}')", error.UndefinedObject, "operator class \"nope\" does not exist for access method \"btree\"");
    try failsMessage("SELECT pg_get_object_address('operator', '{+}', '{int4,bool}')", error.UndefinedFunction, "operator does not exist: integer + boolean");
    try failsMessage("SELECT pg_get_object_address('default acl', '{oa_user}', '{S}')", error.UndefinedObject, "default ACL for user \"oa_user\" on sequences does not exist");
    try failsMessage("SELECT pg_get_object_address('user mapping', '{public}', '{integer}')", error.UndefinedObject, "user mapping for user \"public\" on server \"integer\" does not exist");
    try failsMessage("SELECT pg_get_object_address('publication relation', '{oa_s,t}', '{oa_pub_schema}')", error.UndefinedObject, "publication relation \"t\" in publication \"oa_pub_schema\" does not exist");
    try sameState();

    // A function declared TRANSFORM FOR the type depends on it.
    try failsMessage("DROP TRANSFORM FOR integer LANGUAGE sql", error.DependentObjects, "cannot drop transform for integer language sql because other objects depend on it");
    try run("DROP FUNCTION oa_s.tf(int)");
    try run("DROP TRANSFORM FOR integer LANGUAGE sql");
    try failsMessage("DROP TRANSFORM FOR integer LANGUAGE sql", error.UndefinedObject, "transform for type integer language \"sql\" does not exist");
    try run("DROP TRANSFORM IF EXISTS FOR integer LANGUAGE sql");
    try run("DROP SUBSCRIPTION oa_sub");
    try run("DROP PUBLICATION oa_pub, oa_pub_schema");
    try run("DROP FOREIGN DATA WRAPPER oa_fdw CASCADE");
    try run("DROP SCHEMA oa_s CASCADE");
    try run("DROP OWNED BY oa_user");
    try run("DROP ROLE oa_user");
    try expect("SELECT (SELECT count(*) FROM pg_transform), (SELECT count(*) FROM pg_subscription)", "0|1");
    try sameState();
}

/// object_address.sql's objects and its whole "successful cases" query:
/// every kind in one statement, its rows in the expected order.
const address_objects = [_][]const u8{
    "CREATE USER regress_addr_user",
    "CREATE SCHEMA addr_nsp",
    "SET search_path TO 'addr_nsp'",
    "CREATE FOREIGN DATA WRAPPER addr_fdw",
    "CREATE SERVER addr_fserv FOREIGN DATA WRAPPER addr_fdw",
    "CREATE TEXT SEARCH DICTIONARY addr_ts_dict (template=simple)",
    "CREATE TEXT SEARCH CONFIGURATION addr_ts_conf (copy=english)",
    "CREATE TEXT SEARCH TEMPLATE addr_ts_temp (lexize=dsimple_lexize)",
    "CREATE TEXT SEARCH PARSER addr_ts_prs (start = prsd_start, gettoken = prsd_nexttoken, end = prsd_end, lextypes = prsd_lextype)",
    "CREATE TABLE addr_nsp.gentable ( a serial primary key CONSTRAINT a_chk CHECK (a > 0), b text DEFAULT 'hello' )",
    "CREATE TABLE addr_nsp.parttable ( a int PRIMARY KEY ) PARTITION BY RANGE (a)",
    "CREATE VIEW addr_nsp.genview AS SELECT * from addr_nsp.gentable",
    "CREATE MATERIALIZED VIEW addr_nsp.genmatview AS SELECT * FROM addr_nsp.gentable",
    "CREATE TYPE addr_nsp.gencomptype AS (a int)",
    "CREATE TYPE addr_nsp.genenum AS ENUM ('one', 'two')",
    "CREATE FOREIGN TABLE addr_nsp.genftable (a int) SERVER addr_fserv",
    "CREATE AGGREGATE addr_nsp.genaggr(int4) (sfunc = int4pl, stype = int4)",
    "CREATE DOMAIN addr_nsp.gendomain AS int4 CONSTRAINT domconstr CHECK (value > 0)",
    "CREATE FUNCTION addr_nsp.trig() RETURNS TRIGGER LANGUAGE plpgsql AS $$ BEGIN END; $$",
    "CREATE TRIGGER t BEFORE INSERT ON addr_nsp.gentable FOR EACH ROW EXECUTE PROCEDURE addr_nsp.trig()",
    "CREATE POLICY genpol ON addr_nsp.gentable",
    "CREATE PROCEDURE addr_nsp.proc(int4) LANGUAGE SQL AS $$ $$",
    "CREATE SERVER \"integer\" FOREIGN DATA WRAPPER addr_fdw",
    "CREATE USER MAPPING FOR regress_addr_user SERVER \"integer\"",
    "ALTER DEFAULT PRIVILEGES FOR ROLE regress_addr_user IN SCHEMA public GRANT ALL ON TABLES TO regress_addr_user",
    "ALTER DEFAULT PRIVILEGES FOR ROLE regress_addr_user REVOKE DELETE ON TABLES FROM regress_addr_user",
    "CREATE TRANSFORM FOR int LANGUAGE SQL ( FROM SQL WITH FUNCTION prsd_lextype(internal), TO SQL WITH FUNCTION int4recv(internal))",
    "CREATE FUNCTION public.sql_func_with_transform(int) RETURNS int LANGUAGE sql AS 'select $1 + 1' TRANSFORM FOR TYPE int",
    "CREATE PUBLICATION addr_pub FOR TABLE addr_nsp.gentable",
    "CREATE PUBLICATION addr_pub_schema FOR TABLES IN SCHEMA addr_nsp",
    "CREATE SUBSCRIPTION regress_addr_sub CONNECTION '' PUBLICATION bar WITH (connect = false, slot_name = NONE)",
    "CREATE STATISTICS addr_nsp.gentable_stat ON a, b FROM addr_nsp.gentable",
};
const address_query =
    \\WITH objects (type, name, args) AS (VALUES
    \\    ('table', '{addr_nsp, gentable}'::text[], '{}'::text[]),
    \\    ('table', '{addr_nsp, parttable}'::text[], '{}'::text[]),
    \\    ('index', '{addr_nsp, gentable_pkey}', '{}'),
    \\    ('index', '{addr_nsp, parttable_pkey}', '{}'),
    \\    ('sequence', '{addr_nsp, gentable_a_seq}', '{}'),
    \\    ('view', '{addr_nsp, genview}', '{}'),
    \\    ('materialized view', '{addr_nsp, genmatview}', '{}'),
    \\    ('foreign table', '{addr_nsp, genftable}', '{}'),
    \\    ('table column', '{addr_nsp, gentable, b}', '{}'),
    \\    ('foreign table column', '{addr_nsp, genftable, a}', '{}'),
    \\    ('aggregate', '{addr_nsp, genaggr}', '{int4}'),
    \\    ('function', '{pg_catalog, pg_identify_object}', '{pg_catalog.oid, pg_catalog.oid, int4}'),
    \\    ('procedure', '{addr_nsp, proc}', '{int4}'),
    \\    ('type', '{pg_catalog._int4}', '{}'),
    \\    ('type', '{addr_nsp.gendomain}', '{}'),
    \\    ('type', '{addr_nsp.gencomptype}', '{}'),
    \\    ('type', '{addr_nsp.genenum}', '{}'),
    \\    ('cast', '{int8}', '{int4}'),
    \\    ('collation', '{default}', '{}'),
    \\    ('table constraint', '{addr_nsp, gentable, a_chk}', '{}'),
    \\    ('domain constraint', '{addr_nsp.gendomain}', '{domconstr}'),
    \\    ('conversion', '{pg_catalog, koi8_r_to_mic}', '{}'),
    \\    ('default value', '{addr_nsp, gentable, b}', '{}'),
    \\    ('language', '{plpgsql}', '{}'),
    \\    ('operator', '{+}', '{int4, int4}'),
    \\    ('operator class', '{btree, int4_ops}', '{}'),
    \\    ('operator family', '{btree, integer_ops}', '{}'),
    \\    ('operator of access method', '{btree,integer_ops,1}', '{integer,integer}'),
    \\    ('function of access method', '{btree,integer_ops,2}', '{integer,integer}'),
    \\    ('rule', '{addr_nsp, genview, _RETURN}', '{}'),
    \\    ('trigger', '{addr_nsp, gentable, t}', '{}'),
    \\    ('schema', '{addr_nsp}', '{}'),
    \\    ('text search parser', '{addr_ts_prs}', '{}'),
    \\    ('text search dictionary', '{addr_ts_dict}', '{}'),
    \\    ('text search template', '{addr_ts_temp}', '{}'),
    \\    ('text search configuration', '{addr_ts_conf}', '{}'),
    \\    ('role', '{regress_addr_user}', '{}'),
    \\    ('foreign-data wrapper', '{addr_fdw}', '{}'),
    \\    ('server', '{addr_fserv}', '{}'),
    \\    ('user mapping', '{regress_addr_user}', '{integer}'),
    \\    ('default acl', '{regress_addr_user,public}', '{r}'),
    \\    ('default acl', '{regress_addr_user}', '{r}'),
    \\    ('policy', '{addr_nsp, gentable, genpol}', '{}'),
    \\    ('transform', '{int}', '{sql}'),
    \\    ('access method', '{btree}', '{}'),
    \\    ('publication', '{addr_pub}', '{}'),
    \\    ('publication namespace', '{addr_nsp}', '{addr_pub_schema}'),
    \\    ('publication relation', '{addr_nsp, gentable}', '{addr_pub}'),
    \\    ('subscription', '{regress_addr_sub}', '{}'),
    \\    ('statistics object', '{addr_nsp, gentable_stat}', '{}')
    \\  )
    \\SELECT (pg_identify_object(addr1.classid, addr1.objid, addr1.objsubid)).*,
    \\        ROW(pg_identify_object(addr1.classid, addr1.objid, addr1.objsubid)) =
    \\          ROW(pg_identify_object(addr2.classid, addr2.objid, addr2.objsubid)) AS roundtrip
    \\FROM objects,
    \\     pg_get_object_address(type, name, args) AS addr1,
    \\     pg_identify_object_as_address(classid, objid, objsubid) AS ioa (typ, nms, args),
    \\     pg_get_object_address(typ, nms, ioa.args) AS addr2
    \\ORDER BY addr1.classid, addr1.objid, addr1.objsubid
;
const address_rows =
    \\default acl|NULL|NULL|for role regress_addr_user in schema public on tables|t
    \\default acl|NULL|NULL|for role regress_addr_user on tables|t
    \\type|pg_catalog|_int4|integer[]|t
    \\type|addr_nsp|gencomptype|addr_nsp.gencomptype|t
    \\type|addr_nsp|genenum|addr_nsp.genenum|t
    \\type|addr_nsp|gendomain|addr_nsp.gendomain|t
    \\function|pg_catalog|NULL|pg_catalog.pg_identify_object(pg_catalog.oid,pg_catalog.oid,integer)|t
    \\aggregate|addr_nsp|NULL|addr_nsp.genaggr(integer)|t
    \\procedure|addr_nsp|NULL|addr_nsp.proc(integer)|t
    \\sequence|addr_nsp|gentable_a_seq|addr_nsp.gentable_a_seq|t
    \\table|addr_nsp|gentable|addr_nsp.gentable|t
    \\table column|addr_nsp|gentable|addr_nsp.gentable.b|t
    \\index|addr_nsp|gentable_pkey|addr_nsp.gentable_pkey|t
    \\table|addr_nsp|parttable|addr_nsp.parttable|t
    \\index|addr_nsp|parttable_pkey|addr_nsp.parttable_pkey|t
    \\view|addr_nsp|genview|addr_nsp.genview|t
    \\materialized view|addr_nsp|genmatview|addr_nsp.genmatview|t
    \\foreign table|addr_nsp|genftable|addr_nsp.genftable|t
    \\foreign table column|addr_nsp|genftable|addr_nsp.genftable.a|t
    \\role|NULL|regress_addr_user|regress_addr_user|t
    \\server|NULL|addr_fserv|addr_fserv|t
    \\user mapping|NULL|NULL|regress_addr_user on server integer|t
    \\foreign-data wrapper|NULL|addr_fdw|addr_fdw|t
    \\access method|NULL|btree|btree|t
    \\operator of access method|NULL|NULL|operator 1 (integer, integer) of pg_catalog.integer_ops USING btree|t
    \\function of access method|NULL|NULL|function 2 (integer, integer) of pg_catalog.integer_ops USING btree|t
    \\default value|NULL|NULL|for addr_nsp.gentable.b|t
    \\cast|NULL|NULL|(bigint AS integer)|t
    \\table constraint|addr_nsp|NULL|a_chk on addr_nsp.gentable|t
    \\domain constraint|addr_nsp|NULL|domconstr on addr_nsp.gendomain|t
    \\conversion|pg_catalog|koi8_r_to_mic|pg_catalog.koi8_r_to_mic|t
    \\language|NULL|plpgsql|plpgsql|t
    \\schema|NULL|addr_nsp|addr_nsp|t
    \\operator class|pg_catalog|int4_ops|pg_catalog.int4_ops USING btree|t
    \\operator|pg_catalog|NULL|pg_catalog.+(integer,integer)|t
    \\rule|NULL|NULL|"_RETURN" on addr_nsp.genview|t
    \\trigger|NULL|NULL|t on addr_nsp.gentable|t
    \\operator family|pg_catalog|integer_ops|pg_catalog.integer_ops USING btree|t
    \\policy|NULL|NULL|genpol on addr_nsp.gentable|t
    \\statistics object|addr_nsp|gentable_stat|addr_nsp.gentable_stat|t
    \\collation|pg_catalog|"default"|pg_catalog."default"|t
    \\transform|NULL|NULL|for integer language sql|t
    \\text search dictionary|addr_nsp|addr_ts_dict|addr_nsp.addr_ts_dict|t
    \\text search parser|addr_nsp|addr_ts_prs|addr_nsp.addr_ts_prs|t
    \\text search configuration|addr_nsp|addr_ts_conf|addr_nsp.addr_ts_conf|t
    \\text search template|addr_nsp|addr_ts_temp|addr_nsp.addr_ts_temp|t
    \\subscription|NULL|regress_addr_sub|regress_addr_sub|t
    \\publication|NULL|addr_pub|addr_pub|t
    \\publication relation|NULL|NULL|addr_nsp.gentable in publication addr_pub|t
    \\publication namespace|NULL|NULL|addr_nsp in publication addr_pub_schema|t
;

fn objectAddressQuery() !void {
    try narrow_db.bindValueMemory(&narrow_heap, &narrow_scratch, 1 << 18);
    for (address_objects) |source| _ = try queryOn(&narrow_db, source);
    var wanted: [address_rows.len]u8 = address_rows.*;
    std.mem.replaceScalar(u8, &wanted, '\n', ';');
    try same(try queryOn(&narrow_db, address_query), &wanted);
    // Identities, address arrays and descriptions longer than a cell.
    const long = "a23456789_123456789_123456789_123456789_123456789_123456789";
    _ = try queryOn(&narrow_db, "CREATE SCHEMA " ++ long);
    _ = try queryOn(&narrow_db, "CREATE TABLE " ++ long ++ "." ++ long ++ " (" ++ long ++ " int)");
    const of_long = " FROM pg_attribute WHERE attname = '" ++ long ++ "'";
    try same(try queryOn(&narrow_db, "SELECT (pg_identify_object(1259, attrelid, attnum)).identity" ++ of_long), long ++ "." ++ long ++ "." ++ long);
    try same(try queryOn(&narrow_db, "SELECT (pg_identify_object_as_address(1259, attrelid, attnum)).object_names" ++ of_long), "{" ++ long ++ "," ++ long ++ "," ++ long ++ "}");
    try same(try queryOn(&narrow_db, "SELECT pg_describe_object(1259, attrelid, attnum)" ++ of_long), "column " ++ long ++ " of table " ++ long ++ "." ++ long);
    // A view's implicit rule by name, and what is not one.
    const address = "SELECT pg_describe_object(classid, objid, objsubid) FROM pg_get_object_address('rule', ";
    try same(try queryOn(&narrow_db, address ++ "'{addr_nsp,genview,_RETURN}', '{}')"), "rule _RETURN on view genview");
    try same(try queryOn(&narrow_db, address ++ "'{addr_nsp,genmatview,_RETURN}', '{}')"), "rule _RETURN on materialized view genmatview");
    var result: Narrow.Result = .{};
    for ([_][2][]const u8{ .{ "gentable,_RETURN", "rule \"_RETURN\" for relation \"addr_nsp.gentable\" does not exist" }, .{ "genview,nope", "rule \"nope\" for relation \"addr_nsp.genview\" does not exist" } }) |case| {
        var source: [160]u8 = undefined;
        const text = try std.fmt.bufPrint(&source, "SELECT pg_get_object_address('rule', '{{addr_nsp,{s}}}', '{{}}')", .{case[0]});
        if (narrow_db.execute(text, &result)) |_| return error.InvalidStatementAccepted else |err| {
            try check(err == error.UndefinedObject);
            try same(if (narrow_db.errorReport(err)) |report| report.text(.message) else "", case[1]);
        }
    }
}

/// A row an UPDATE moves to another partition is checked against that
/// partition's NOT NULL columns (ExecCrossPartitionUpdate inserts it).
fn movedRowNotNull() !void {
    try run("CREATE TABLE mr (a INTEGER, b INTEGER) PARTITION BY LIST (a)");
    try run("CREATE TABLE mr1 PARTITION OF mr FOR VALUES IN (1)");
    try run("CREATE TABLE mr2 PARTITION OF mr (b NOT NULL) FOR VALUES IN (2)");
    try run("INSERT INTO mr VALUES (1, NULL), (1, 7)");
    try failsMessage("UPDATE mr SET a = 2 WHERE b IS NULL", error.NotNullViolation, "null value in column \"b\" of relation \"mr2\" violates not-null constraint");
    try run("UPDATE mr SET a = 2 WHERE b = 7");
    try expect("SELECT tableoid::regclass::text, a, b FROM mr ORDER BY a", "mr1|1|NULL;mr2|2|7");
    try run("DROP TABLE mr");
}

/// sql_drop with pg_event_trigger_dropped_objects, ddl_command_end with
/// pg_event_trigger_ddl_commands, and table_rewrite with its table and
/// reason (event_trigger.c): the lists are the catalog's difference over
/// the firing command.
fn eventObjectLists() !void {
    try run("CREATE TABLE evd_log (n INTEGER, object_type TEXT, schema_name TEXT, object_name TEXT, object_identity TEXT, address_names TEXT[], original BOOLEAN, normal BOOLEAN)");
    try run("CREATE SEQUENCE evd_seq");
    try run("CREATE FUNCTION evd_drop() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO evd_log SELECT nextval('evd_seq'), object_type, schema_name, object_name, object_identity, address_names, original, normal FROM pg_event_trigger_dropped_objects(); END $$");
    try run("CREATE TABLE evd_cmd (n INTEGER, command_tag TEXT, object_type TEXT, object_identity TEXT)");
    try run("CREATE FUNCTION evd_end() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO evd_cmd SELECT nextval('evd_seq'), command_tag, object_type, object_identity FROM pg_event_trigger_ddl_commands(); END $$");
    try failsMessage("SELECT * FROM pg_event_trigger_dropped_objects()", error.ObjectNotInPrerequisiteState, "pg_event_trigger_dropped_objects() can only be called in a sql_drop event trigger function");
    try failsMessage("SELECT * FROM pg_event_trigger_ddl_commands()", error.ObjectNotInPrerequisiteState, "pg_event_trigger_ddl_commands() can only be called in an event trigger function");
    // pg_event_trigger_table_rewrite_oid / _reason are longer than this
    // configuration's 32-byte names; the rewrite trigger below raises.
    try run("CREATE EVENT TRIGGER evd_sql_drop ON sql_drop EXECUTE PROCEDURE evd_drop()");
    try run("CREATE EVENT TRIGGER evd_ddl_end ON ddl_command_end WHEN TAG IN ('CREATE TABLE', 'CREATE SCHEMA', 'CREATE FUNCTION') EXECUTE PROCEDURE evd_end()");
    try run("CREATE SCHEMA evd_s");
    try run("CREATE TABLE evd_s.\"t two\" (a INTEGER)");
    try run("CREATE FUNCTION evd_s.f(INTEGER) RETURNS INTEGER LANGUAGE sql AS 'SELECT $1'");
    try run("CREATE TABLE evd_lone (a INTEGER)");
    try expect("SELECT command_tag, object_type, object_identity FROM evd_cmd ORDER BY n", "CREATE SCHEMA|schema|evd_s;CREATE TABLE|table|evd_s.\"t two\";CREATE FUNCTION|function|evd_s.f(integer);CREATE TABLE|table|public.evd_lone");
    // A drop of nothing fires no sql_drop.
    try run("DROP TABLE IF EXISTS evd_missing");
    try expect("SELECT count(*) FROM evd_log", "0");
    try run("DROP TABLE evd_lone");
    try expect("SELECT object_type, schema_name, object_name, object_identity, address_names, original, normal FROM evd_log ORDER BY n", "table|public|evd_lone|public.evd_lone|{public,evd_lone}|t|f;type|public|evd_lone|public.evd_lone|{public.evd_lone}|f|f;type|public|_evd_lone|public.evd_lone[]|{public.evd_lone[]}|f|f");
    try run("DELETE FROM evd_log");
    try run("DROP SCHEMA evd_s CASCADE");
    try expect("SELECT object_type, object_name, object_identity, original, normal FROM evd_log ORDER BY n", "schema|evd_s|evd_s|t|f;table|t two|evd_s.\"t two\"|f|t;type|t two|evd_s.\"t two\"|f|f;type|_t two|evd_s.\"t two\"[]|f|f;function|NULL|evd_s.f(integer)|f|t");
    try run("DROP EVENT TRIGGER evd_sql_drop");
    try run("DROP EVENT TRIGGER evd_ddl_end");
    // table_rewrite: ALTER COLUMN TYPE that rewrites rows, not widenings.
    try run("CREATE TABLE evd_rw (id INTEGER, foo DOUBLE PRECISION, amount NUMERIC(10,4), label VARCHAR(10))");
    try run("CREATE FUNCTION evd_no_rewrite() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'rewrite of %', tg_tag; END $$");
    try run("CREATE EVENT TRIGGER evd_rewrite ON table_rewrite EXECUTE PROCEDURE evd_no_rewrite()");
    try failsMessage("ALTER TABLE evd_rw ALTER COLUMN foo TYPE NUMERIC", error.RaiseException, "rewrite of ALTER TABLE");
    try run("ALTER TABLE evd_rw ALTER COLUMN amount TYPE NUMERIC(12,4)");
    try run("ALTER TABLE evd_rw ALTER COLUMN label TYPE VARCHAR(20)");
    try run("ALTER TABLE evd_rw ALTER COLUMN label TYPE TEXT");
    try run("ALTER TABLE evd_rw ADD COLUMN baz INTEGER DEFAULT 0");
    try fails("ALTER TABLE evd_rw ALTER COLUMN amount TYPE NUMERIC(12,2)", error.RaiseException);
    try run("DROP EVENT TRIGGER evd_rewrite");
    try run("DROP TABLE evd_rw, evd_log, evd_cmd");
    try run("DROP FUNCTION evd_drop()");
    try run("DROP FUNCTION evd_end()");
    try run("DROP FUNCTION evd_no_rewrite()");
    try run("DROP SEQUENCE evd_seq");
}

/// Circular ADMIN OPTION grants (AddRoleMems) and the RESTRICT / CASCADE
/// revokes that follow from them (plan_recursive_revoke).
fn adminGrantBack() !void {
    try run("CREATE ROLE gb_1");
    try run("CREATE ROLE gb_2");
    try run("CREATE ROLE gb_3");
    try run("GRANT gb_1 TO gb_2 WITH ADMIN OPTION");
    try run("GRANT gb_1 TO gb_3 WITH ADMIN OPTION GRANTED BY gb_2");
    try failsMessage("GRANT gb_1 TO gb_2 WITH ADMIN OPTION GRANTED BY gb_3", error.InvalidGrantOperation, "ADMIN option cannot be granted back to your own grantor");
    try failsMessage("REVOKE ADMIN OPTION FOR gb_1 FROM gb_2", error.DependentObjects, "dependent privileges exist");
    try failsMessage("REVOKE gb_1 FROM gb_2", error.DependentObjects, "dependent privileges exist");
    try run("REVOKE ADMIN OPTION FOR gb_1 FROM gb_2 CASCADE");
    try expect("SELECT pg_get_userbyid(member), admin_option FROM pg_auth_members WHERE roleid = 'gb_1'::regrole", "gb_2|f");
    try run("GRANT gb_1 TO gb_2 WITH ADMIN OPTION");
    try run("GRANT gb_1 TO gb_3 WITH ADMIN OPTION GRANTED BY gb_2");
    try run("REVOKE gb_1 FROM gb_2 CASCADE");
    try expect("SELECT count(*) FROM pg_auth_members WHERE roleid = 'gb_1'::regrole", "0");
    // A plain grant back (no ADMIN OPTION) is allowed.
    try run("GRANT gb_1 TO gb_2 WITH ADMIN OPTION");
    try run("GRANT gb_1 TO gb_3 WITH ADMIN OPTION GRANTED BY gb_2");
    try run("GRANT gb_1 TO gb_2 GRANTED BY gb_3");
    try expect("SELECT pg_get_userbyid(member), pg_get_userbyid(grantor), admin_option FROM pg_auth_members WHERE roleid = 'gb_1'::regrole ORDER BY 2, 1", "gb_3|gb_2|t;gb_2|gb_3|f;gb_2|ramsql|t");
    try fails("DROP ROLE gb_3", error.DependentObjects);
    try run("DROP ROLE gb_1");
    try run("DROP ROLE gb_3");
    try run("DROP ROLE gb_2");
}

pub fn main() !void {
    try adminGrantBack();
    try eventObjectLists();
    try objectIdentities();
    try objectAddressKinds();
    try objectAddressQuery();
    try movedRowNotNull();
    try viewPolicies();
    try objectDescriptions();
    try grantedMemberships();
    try relationFileNodes();
    try settingFlags();
    try eventTriggers();
    try regTypes();
    try ownedViews();
    try partitionKeyDescription();
    try ownedMaterializedViews();
    try refreshRestricted();
    try restrictedSearchPath();
    try largeObjectDefaultPrivileges();
    try largeObjectAclValues();
    try largeObjectDelegation();
    try largeObjectMetadata();
    try namespaceAclProjection();
    try namespaceOwnerTransfer();
    try oraclePrograms();
    try namespacesAndExtensions();
    try namespaceOwners();
    try namespaceUsage();
    try namespaceGrants();
    try namespaceAclMaterialization();
    try schemaDependencies();
    try namespaceCreateAuthority();
    try comments();
    try roles();
    try privileges();
    try relationDiscovery();
    try rowSecurity();
    try rowSecuritySetting();
    try wholeRowPolicies();
    try foreignAndPublications();
    try changeRecords();
    try capacities();
    std.debug.print("catalog security: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
