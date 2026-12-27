//! A cluster's databases (docs/SQL_DATABASE_REGISTRY.md, "Shared objects"):
//! every store keeps the same roles, memberships, settings, tablespaces and
//! database attributes. Checks what each database shows after a change made
//! in another, PostgreSQL's permission checks of ALTER / CREATE / DROP
//! DATABASE and REASSIGN OWNED (dbcommands.c, pg_shdepend.c, the texts of
//! its regression test `database`), a crash between any two of a shared
//! commit's writes, a failed write, and logs from before databases shared
//! their roles. "Restart" is a fresh store replaying the recorded log.
const std = @import("std");
const sql = @import("sql");
const Raw = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256,
    .nulls_first_ascending = false, .integer_bits = 32, .result_rows = 64, .schemas = 4, .transactions = 4, .sequences = 4,
    .routines = 8, .catalog_objects = 96 });
const Store = @import("db_store").Store(Raw);

const count = 3;
const Log = struct {
    bytes: [131072]u8 = undefined,
    ends: [512]usize = undefined,
    len: usize = 0,
    fail: bool = false,
    encode: [32768]u8 = undefined,

    fn append(context: ?*anyopaque, payload: []const u8) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(context.?));
        if (self.fail) return error.InjectedWriteFailure;
        const at = if (self.len == 0) 0 else self.ends[self.len - 1];
        if (self.len == self.ends.len or payload.len > self.bytes.len - at) return error.TestLogFull;
        @memcpy(self.bytes[at..][0..payload.len], payload);
        self.ends[self.len] = at + payload.len;
        self.len += 1;
    }
    fn record(self: *const Log, index: usize) []const u8 {
        return self.bytes[if (index == 0) 0 else self.ends[index - 1]..self.ends[index]];
    }
};

/// What the server's cluster journal keeps: which databases exist.
const Entry = struct { listed: bool = false, name: [64]u8 = undefined, len: usize = 0, clients: u32 = 0 };
const oids = [count]u32{ 5, 16385, 16386 };
const created_names = [count][]const u8{ "postgres", "alpha", "beta" };

var logs: [count]Log = @splat(.{});
var stores: [count]Store = @splat(.{});
var entries: [count]Entry = @splat(.{});
var connections: [count]Store.Connection = undefined;
var scratch: Raw.ReplayScratch = .{};
var result: Raw.Result = .{};
var query_values: [Raw.Result.value_bytes]u8 = undefined;
var assertions: usize = 0;
var text: [16384]u8 = undefined;
var expected_dump: [16384]u8 = undefined;
var joined = true;

fn check(at: std.builtin.SourceLocation, ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("cluster assertion {d} failed at line {d}\n", .{ assertions, at.line });
        return error.ClusterContract;
    }
}

fn rowAt(_: ?*const anyopaque, index: usize) ?sql.DatabaseCatalogRow {
    if (index == count) return .{ .oid = 4, .owner = 10, .name = "template0", .is_template = true, .allow_connections = false };
    if (!entries[index].listed) return null;
    return .{ .oid = oids[index], .owner = 10, .name = created_names[index], .clients = entries[index].clients };
}
fn enginePeer(_: ?*const anyopaque, index: usize) ?*anyopaque {
    return if (index < count and entries[index].listed) &stores[index].database else null;
}
fn storePeer(_: ?*const anyopaque, index: usize) ?*Store {
    return if (index < count and entries[index].listed) &stores[index] else null;
}
fn listed(_: ?*const anyopaque, oid: u32) bool {
    if (oid == 4) return true;
    for (oids, 0..) |known, index| if (known == oid) return entries[index].listed;
    return false;
}

fn noSessions(_: *const Store, _: u32) usize {
    return 0;
}
fn sessionsOf(store: *const Store) usize {
    for (&stores, &entries) |*known, *entry| if (known == store) return entry.clients;
    return 0;
}

/// Starts store `index` from its log.
fn start(index: usize) !void {
    const store = &stores[index];
    store.* = .{ .database_oid = oids[index], .commit_ctx = &logs[index], .commit_fn = Log.append, .encode_buffer = &logs[index].encode, .role_sessions = &noSessions, .database_sessions = &sessionsOf };
    for (0..logs[index].len) |at| try store.database.applyChangeRecord(logs[index].record(at), &scratch);
    provide(index);
    connections[index] = .{ .store = store, .id = 1 };
    try connections[index].startupParameter("database", created_names[index]);
}
fn provide(index: usize) void {
    stores[index].database.setDatabaseCatalog(.{ .capacity = count + 1, .row = &rowAt, .oid = oids[index], .peer = if (joined) &enginePeer else null });
    stores[index].cluster = if (joined) .{ .capacity = count, .at = &storePeer } else null;
}
fn restart() !void {
    joined = true;
    for (&entries, 0..) |*entry, index| if (entry.listed) try start(index);
    joined = try stores[0].syncCluster();
    for (&entries, 0..) |*entry, index| if (entry.listed) provide(index);
    if (joined) try stores[0].forgetDatabases(null, &listed);
}

/// What the server does for CREATE DATABASE, a copy of an empty template.
fn create(index: usize, attributes: ?*const Raw.DatabaseAttributes) !void {
    if (attributes) |given| try stores[0].storeDatabaseAttributes(oids[index], given);
    logs[index].len = 0;
    try start(index);
    try stores[index].adoptShared(&stores[0]);
    entries[index].listed = true;
}

fn run(index: usize, source: []const u8) !void {
    result.bindValueMemory(&query_values);
    connections[index].execute(source, &result) catch |err| {
        std.debug.print("{d}: {s}: {s} {s}\n", .{ index, source, @errorName(err), if (connections[index].errorReport(err)) |report| report.text(.message) else "" });
        return err;
    };
}
fn refuse(index: usize, source: []const u8, err: anyerror, message: []const u8, detail: []const u8) !void {
    if (connections[index].execute(source, &result)) |_| {
        std.debug.print("{s}: no error\n", .{source});
        return error.ClusterContract;
    } else |found| {
        const report = connections[index].errorReport(found);
        const said = if (report) |known| known.text(.message) else "";
        const more = if (report) |known| known.text(.detail) else "";
        if (found != err or !std.mem.eql(u8, said, message) or !std.mem.eql(u8, more, detail))
            std.debug.print("{s}: {s} \"{s}\" \"{s}\"\n", .{ source, @errorName(found), said, more });
        try check(@src(), found == err and std.mem.eql(u8, said, message) and std.mem.eql(u8, more, detail));
    }
}
fn render(index: usize, source: []const u8, out: []u8) ![]const u8 {
    try run(index, source);
    var at: usize = 0;
    var cell_buffer: [Raw.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| for (0..result.column_count) |column| {
        out[at] = if (column != 0) '|' else ';';
        if (at != 0 or column != 0) at += 1;
        const cell = &result.row(row)[column];
        const shown = if (cell.* == .null_value) "NULL" else try Raw.Io.format(cell, false, Raw.Result.default_session, &cell_buffer);
        @memcpy(out[at..][0..shown.len], shown);
        at += shown.len;
    };
    return out[0..at];
}
fn expect(index: usize, source: []const u8, wanted: []const u8) !void {
    const got = try render(index, source, &text);
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{d}: {s}\n  got    {s}\n  wanted {s}\n", .{ index, source, got, wanted });
    try check(@src(), std.mem.eql(u8, got, wanted));
}

const shared_queries = [_][]const u8{
    "SELECT oid, rolname, rolsuper, rolcreatedb, rolcanlogin, rolconnlimit FROM pg_roles ORDER BY oid",
    "SELECT roleid, member, grantor, admin_option FROM pg_auth_members ORDER BY oid",
    "SELECT oid, datname, datdba, datistemplate, datallowconn, datconnlimit, dattablespace, datacl::text FROM pg_database ORDER BY oid",
    "SELECT setdatabase, setrole, setconfig::text FROM pg_db_role_setting ORDER BY setdatabase, setrole",
    "SELECT oid, spcname, spcowner FROM pg_tablespace ORDER BY oid",
};
fn dump(index: usize, out: []u8) ![]const u8 {
    var at: usize = 0;
    for (shared_queries) |query| {
        at += (try render(index, query, out[at..])).len;
        out[at] = '\n';
        at += 1;
    }
    return out[0..at];
}
/// Every database shows the same shared catalogs.
fn agree() ![]const u8 {
    const first = try dump(0, &expected_dump);
    for (1..count) |index| if (entries[index].listed) {
        const other = try dump(index, &text);
        if (!std.mem.eql(u8, first, other)) std.debug.print("postgres:\n{s}\n{s}:\n{s}\n", .{ first, created_names[index], other });
        try check(@src(), std.mem.eql(u8, first, other));
    };
    return first;
}

fn reset() !void {
    for (&logs) |*log| {
        log.len = 0;
        log.fail = false;
    }
    entries = @splat(.{});
    joined = true;
    entries[0].listed = true;
    try start(0);
    try create(1, null);
    try create(2, null);
}

fn sharedCatalogs() !void {
    try reset();
    try run(1, "CREATE ROLE ann CREATEDB LOGIN CONNECTION LIMIT 7");
    try run(2, "CREATE ROLE bob");
    try run(0, "GRANT bob TO ann");
    try run(1, "ALTER ROLE ann IN DATABASE beta SET work_mem = '8MB'");
    try run(2, "GRANT CREATE ON DATABASE alpha TO bob");
    try run(0, "REVOKE CONNECT ON DATABASE beta FROM PUBLIC");
    _ = try agree();
    try expect(2, "SELECT rolname, rolcreatedb, rolconnlimit FROM pg_roles WHERE oid > 16383 ORDER BY 1", "ann|t|7;bob|f|-1");
    try expect(1, "SELECT datname, datacl::text FROM pg_database WHERE datacl IS NOT NULL ORDER BY 1",
        "alpha|{=Tc/ramsql,ramsql=CTc/ramsql,bob=C/ramsql};beta|{=T/ramsql,ramsql=CTc/ramsql}");
    try expect(1, "SELECT has_database_privilege('bob', 'alpha', 'CREATE'), has_database_privilege('bob', 'beta', 'CONNECT')", "t|f");
    // The same lists written whole, from any database, for any other.
    const lists = "SELECT datname, cardinality(datacl), datacl[1]::text, datacl[cardinality(datacl)]::text FROM pg_database WHERE datacl IS NOT NULL ORDER BY 1";
    const written = "UPDATE pg_database SET datacl = CASE datname WHEN 'alpha' THEN ARRAY[makeaclitem(0, 10, 'TEMP, CONNECT', false), makeaclitem(10, 10, 'CREATE, TEMP, CONNECT', false), makeaclitem('bob'::regrole, 10, 'CREATE', false)] ELSE ARRAY[makeaclitem(0, 10, 'TEMP', false), makeaclitem(10, 10, 'CREATE, TEMP, CONNECT', false)] END WHERE datname IN ('alpha', 'beta')";
    const many = "alpha|12|ramsql=U/ramsql|ramsql=U/ramsql;beta|12|ramsql=U/ramsql|ramsql=U/ramsql";
    try run(2, "UPDATE pg_database SET datacl = array_fill(makeaclitem(10, 10, 'USAGE', false), ARRAY[12]) WHERE datname IN ('alpha', 'beta')");
    for (0..count) |index| try expect(index, lists, many);
    try restart();
    for (0..count) |index| try expect(index, lists, many);
    try run(0, written);
    _ = try agree();
    try expect(1, "SELECT datname, datacl::text FROM pg_database WHERE datacl IS NOT NULL ORDER BY 1",
        "alpha|{=Tc/ramsql,ramsql=CTc/ramsql,bob=C/ramsql};beta|{=T/ramsql,ramsql=CTc/ramsql}");
    // CONNECT is the database's own, as are its limits (CheckMyDatabase).
    var guest: Store.Connection = .{ .store = &stores[2], .id = 2 };
    if (guest.bindAuthenticatedRole("ann")) |_| return error.ClusterContract else |err| try check(@src(), err == error.InsufficientPrivilege);
    guest = .{ .store = &stores[1], .id = 2 };
    try run(0, "ALTER DATABASE alpha CONNECTION LIMIT 1");
    entries[1].clients = 1;
    if (guest.bindAuthenticatedRole("ann")) |_| return error.ClusterContract else |err| try check(@src(), err == error.TooManyConnectionsForDatabase);
    entries[1].clients = 0;
    try run(0, "ALTER DATABASE alpha ALLOW_CONNECTIONS false");
    if (guest.bindAuthenticatedRole("ann")) |_| return error.ClusterContract else |err| try check(@src(), err == error.DatabaseConnectionsDisabled);
    try run(0, "ALTER DATABASE alpha ALLOW_CONNECTIONS true CONNECTION LIMIT -1");
    try guest.bindAuthenticatedRole("ann");
    // A role some other database uses stays (checkSharedDependencies).
    try run(2, "CREATE TABLE b (a int4)");
    try run(2, "ALTER TABLE b OWNER TO bob");
    try refuse(0, "DROP ROLE bob", error.DependentObjects, "role \"bob\" cannot be dropped because some objects depend on it",
        "privileges for database alpha\n1 object in database beta");
    try run(2, "DROP TABLE b");
    try run(1, "REVOKE ALL ON DATABASE alpha FROM bob");
    try run(0, "DROP ROLE bob");
    try expect(2, "SELECT count(*) FROM pg_auth_members WHERE member > 16383", "0");
    _ = try agree();
    // Objects made after a role in another database get other OIDs.
    try run(1, "CREATE TABLE t (a int4)");
    try run(1, "CREATE ROLE cid");
    try expect(1, "SELECT count(*) FROM pg_roles WHERE oid = 't'::regclass::oid", "0");
    // One transaction at a time changes them, across databases.
    try run(1, "BEGIN");
    try run(1, "CREATE ROLE dee");
    try refuse(2, "CREATE ROLE eve", error.LockNotAvailable, "could not obtain lock on the shared catalogs", "A transaction in database \"alpha\" is changing them.");
    try run(2, "CREATE TABLE unrelated (a int4)");
    try run(1, "ROLLBACK");
    try run(2, "CREATE ROLE eve");
    try run(1, "BEGIN");
    try run(1, "ALTER ROLE eve CREATEROLE");
    try run(1, "CREATE TABLE with_role (a int4)");
    try expect(0, "SELECT rolcreaterole FROM pg_roles WHERE rolname = 'eve'", "f");
    try run(1, "COMMIT");
    try expect(0, "SELECT rolcreaterole FROM pg_roles WHERE rolname = 'eve'", "t");
    const before = try agree();
    var saved: [16384]u8 = undefined;
    @memcpy(saved[0..before.len], before);
    try restart();
    try check(@src(), joined and std.mem.eql(u8, saved[0..before.len], try agree()));
    try expect(1, "SELECT count(*) FROM with_role", "0");
}

/// regress/sql/database.sql, with the target another database, and the
/// checks around it.
fn alterDatabase() !void {
    try reset();
    try run(0, "CREATE ROLE regress_datdba_before");
    try run(0, "CREATE ROLE regress_datdba_after");
    try run(0, "CREATE ROLE plain");
    try run(0, "ALTER DATABASE alpha RENAME TO regression_utf8");
    // Nobody was in it: sessions begin after a rename.
    connections[1] = .{ .store = &stores[1], .id = 1 };
    try connections[1].startupParameter("database", "regression_utf8");
    try expect(2, "SELECT datname FROM pg_database WHERE oid = 16385", "regression_utf8");
    try refuse(2, "ALTER DATABASE beta RENAME TO x", error.UnsupportedStatement, "current database cannot be renamed", "");
    try refuse(0, "ALTER DATABASE beta RENAME TO regression_utf8", error.DuplicateDatabase, "database \"regression_utf8\" already exists", "");
    try refuse(0, "ALTER DATABASE alpha RENAME TO y", error.DatabaseNotFound, "database \"alpha\" does not exist", "");
    entries[1].clients = 1;
    try refuse(0, "ALTER DATABASE regression_utf8 RENAME TO y", error.ObjectInUse, "database \"regression_utf8\" is being accessed by other users", "There is 1 other session using the database.");
    entries[1].clients = 0;
    try run(0, "ALTER DATABASE regression_utf8 RESET TABLESPACE");
    try run(0, "ALTER DATABASE regression_utf8 CONNECTION_LIMIT 123");
    try run(1, "ALTER DATABASE regression_utf8 WITH ALLOW_CONNECTIONS true IS_TEMPLATE = off");
    try expect(2, "SELECT datconnlimit, datallowconn, datistemplate FROM pg_database WHERE datname = 'regression_utf8'", "123|t|f");
    try refuse(0, "ALTER DATABASE regression_utf8 CONNECTION LIMIT -2", error.InvalidParameterValue, "invalid connection limit: -2", "");
    try refuse(1, "ALTER DATABASE regression_utf8 ALLOW_CONNECTIONS false", error.InvalidParameterValue, "cannot disallow connections for current database", "");
    try refuse(0, "ALTER DATABASE beta SET TABLESPACE nosuch", error.UndefinedObject, "tablespace \"nosuch\" does not exist", "");
    try refuse(0, "ALTER DATABASE postgres SET TABLESPACE pg_default", error.ObjectInUse, "cannot change the tablespace of the currently open database", "");
    try run(0, "BEGIN");
    try refuse(0, "ALTER DATABASE beta SET TABLESPACE pg_default", error.ActiveSqlTransaction, "ALTER DATABASE SET TABLESPACE cannot run inside a transaction block", "");
    try run(0, "ROLLBACK");
    // A transaction's change is undone everywhere.
    try run(0, "BEGIN");
    try run(0, "ALTER DATABASE regression_utf8 CONNECTION LIMIT 5");
    try run(0, "ROLLBACK");
    try expect(1, "SELECT datconnlimit FROM pg_database WHERE oid = 16385", "123");

    try run(0, "ALTER DATABASE regression_utf8 OWNER TO regress_datdba_before");
    try run(0, "GRANT regress_datdba_before, regress_datdba_after TO plain");
    try run(0, "SET ROLE plain");
    try refuse(0, "ALTER DATABASE regression_utf8 OWNER TO regress_datdba_after", error.InsufficientPrivilege, "permission denied to change owner of database", "");
    try refuse(0, "REASSIGN OWNED BY regress_datdba_before TO regress_datdba_after", error.InsufficientPrivilege, "permission denied to change owner of database", "");
    try refuse(0, "ALTER DATABASE regression_utf8 RENAME TO z", error.InsufficientPrivilege, "permission denied to rename database", "");
    try refuse(0, "ALTER DATABASE beta CONNECTION LIMIT 1", error.InsufficientPrivilege, "must be owner of database beta", "");
    try refuse(0, "ALTER DATABASE regression_utf8 OWNER TO ramsql", error.InsufficientPrivilege, "must be able to SET ROLE \"ramsql\"", "");
    try run(0, "RESET ROLE");
    try refuse(2, "DROP ROLE regress_datdba_before", error.DependentObjects, "role \"regress_datdba_before\" cannot be dropped because some objects depend on it", "owner of database regression_utf8");
    try run(0, "ALTER ROLE plain CREATEDB");
    try run(0, "SET ROLE plain");
    try run(0, "REASSIGN OWNED BY regress_datdba_before TO regress_datdba_after");
    try run(0, "RESET ROLE");
    try expect(2, "SELECT datdba::regrole::text FROM pg_database WHERE datname = 'regression_utf8'", "regress_datdba_after");
    // Its owner is pg_database_owner's member there alone.
    try expect(1, "SELECT pg_has_role('regress_datdba_after', 'pg_database_owner', 'MEMBER')", "t");
    try expect(2, "SELECT pg_has_role('regress_datdba_after', 'pg_database_owner', 'MEMBER')", "f");
    // From a function, on the current database (privileges.sql).
    try run(1, "DO $$ BEGIN EXECUTE format('ALTER DATABASE %I OWNER TO plain', current_catalog); END $$");
    try expect(0, "SELECT datdba::regrole::text FROM pg_database WHERE oid = 16385", "plain");
    try refuse(1, "DO $$ BEGIN EXECUTE 'CREATE DATABASE nested'; END $$", error.ActiveSqlTransaction, "CREATE DATABASE cannot be executed from a function", "");
    // The database's settings, and RESET without any.
    try run(0, "ALTER DATABASE beta SET work_mem = '9MB'");
    try expect(2, "SELECT setrole, setconfig::text FROM pg_db_role_setting WHERE setdatabase = 16386", "0|{work_mem=9MB}");
    try run(0, "ALTER DATABASE beta RESET work_mem");
    try expect(2, "SELECT count(*) FROM pg_db_role_setting", "0");
    _ = try agree();
    try restart();
    try expect(1, "SELECT datname, datconnlimit, datdba::regrole::text FROM pg_database WHERE oid = 16385", "regression_utf8|123|plain");
    _ = try agree();
}

fn createAndDrop() !void {
    try reset();
    entries[2].listed = false;
    try stores[0].forgetDatabases(null, &listed);
    try run(0, "CREATE ROLE maker CREATEDB");
    try run(0, "CREATE ROLE other");
    try run(0, "SET ROLE maker");
    const db = &stores[0].database;
    var command = (try Raw.parseDatabaseCommand("CREATE DATABASE beta CONNECTION LIMIT 4 IS_TEMPLATE true TEMPLATE template0", .{})).?.create;
    // The session of the statement is the one last installed.
    const attributes = try db.checkCreateDatabase(&command);
    try check(@src(), attributes.owner >= 16384 and attributes.connection_limit == 4 and attributes.is_template);
    command = (try Raw.parseDatabaseCommand("CREATE DATABASE beta OWNER other", .{})).?.create;
    if (db.checkCreateDatabase(&command)) |_| return error.ClusterContract else |err| try check(@src(), err == error.InsufficientPrivilege);
    command = (try Raw.parseDatabaseCommand("CREATE DATABASE beta OWNER nobody", .{})).?.create;
    if (db.checkCreateDatabase(&command)) |_| return error.ClusterContract else |err| try check(@src(), err == error.UndefinedObject);
    command = (try Raw.parseDatabaseCommand("CREATE DATABASE alpha", .{})).?.create;
    if (db.checkCreateDatabase(&command)) |_| return error.ClusterContract else |err| try check(@src(), err == error.DuplicateDatabase);
    // A crash after the attributes, before the database is listed.
    try stores[0].storeDatabaseAttributes(oids[2], &attributes);
    try expect(0, "SELECT count(*) FROM pg_database", "3");
    try restart();
    try check(@src(), stores[0].database.databaseAttributes(oids[2]) == null and stores[1].database.databaseAttributes(oids[2]) == null);
    try create(2, &attributes);
    for (0..count) |index| try expect(index, "SELECT datdba::regrole::text, datistemplate, datconnlimit FROM pg_database WHERE datname = 'beta'", "maker|t|4");
    _ = try agree();
    // Dropped: a crash before its attributes and settings go.
    try run(0, "ALTER DATABASE beta SET work_mem = '9MB'");
    try run(0, "GRANT CREATE ON DATABASE beta TO other");
    entries[2].listed = false;
    try restart();
    try expect(1, "SELECT count(*) FROM pg_db_role_setting", "0");
    try check(@src(), stores[1].database.databaseAttributes(oids[2]) == null);
    try run(1, "DROP ROLE other");
    try run(1, "DROP ROLE maker");
    _ = try agree();
}

/// A shared commit writes to the statement's own store first, then to each
/// other one: cut after every write, and before the first.
var change_records: [count][32768]u8 = undefined;
var change_lens: [count]usize = undefined;
fn crashes() !void {
    const changes = [_][]const u8{
        "CREATE ROLE fay",
        "ALTER DATABASE beta OWNER TO gus",
        "GRANT CREATE ON DATABASE postgres TO gus",
        "ALTER DATABASE beta RENAME TO gamma",
        "ALTER ROLE gus RENAME TO hal",
        "DROP ROLE ivy",
    };
    for (changes) |change| for (0..count) |from| {
        // beta cannot rename itself.
        if (from == 2 and std.mem.endsWith(u8, change, "gamma")) continue;
        try reset();
        try run(0, "CREATE ROLE gus");
        try run(1, "CREATE ROLE ivy");
        var before: [count]usize = undefined;
        for (&logs, &before) |*log, *len| len.* = log.len;
        var old: [16384]u8 = undefined;
        const old_len = (try agree()).len;
        @memcpy(old[0..old_len], expected_dump[0..old_len]);
        try run(from, change);
        // One record in each log.
        for (&logs, &change_records, &change_lens, before) |*log, *saved, *len, was| {
            try check(@src(), log.len == was + 1);
            const record = log.record(was);
            @memcpy(saved[0..record.len], record);
            len.* = record.len;
        }
        var new: [16384]u8 = undefined;
        const new_len = (try agree()).len;
        @memcpy(new[0..new_len], expected_dump[0..new_len]);
        try check(@src(), !std.mem.eql(u8, old[0..old_len], new[0..new_len]));
        for (0..count + 1) |written| {
            // The order of the writes: `from`, then the others by index.
            var left = written;
            for (&logs, before) |*log, len| log.len = len;
            if (left != 0) {
                try Log.append(&logs[from], change_records[from][0..change_lens[from]]);
                left -= 1;
            }
            for (0..count) |index| if (index != from and left != 0) {
                try Log.append(&logs[index], change_records[index][0..change_lens[index]]);
                left -= 1;
            };
            try restart();
            const now = try agree();
            try check(@src(), std.mem.eql(u8, now, if (written == 0) old[0..old_len] else new[0..new_len]));
            // Synchronized durably: a second start changes nothing.
            var lens: [count]usize = undefined;
            for (&logs, &lens) |*log, *len| len.* = log.len;
            try restart();
            for (&logs, lens) |*log, len| try check(@src(), log.len == len);
            try run(1, "CREATE ROLE later");
            _ = try agree();
        }
    };
}

fn failedWrites() !void {
    try reset();
    // The statement's own write fails: nothing changed, and nothing shared
    // may change until that store is opened again.
    logs[1].fail = true;
    if (connections[1].execute("CREATE ROLE one", &result)) |_| return error.ClusterContract else |_| {}
    try expect(0, "SELECT count(*) FROM pg_roles WHERE rolname = 'one'", "0");
    try refuse(0, "CREATE ROLE two", error.StorageUnavailable, "", "");
    try run(0, "CREATE TABLE still_writable (a int4)");
    logs[1].fail = false;
    try restart();
    // Another store's write fails after the commit: committed all the same.
    logs[2].fail = true;
    try run(0, "CREATE ROLE three");
    try expect(1, "SELECT count(*) FROM pg_roles WHERE rolname = 'three'", "1");
    try refuse(2, "CREATE TABLE refused (a int4)", error.StorageUnavailable, "", "");
    logs[2].fail = false;
    try restart();
    try expect(2, "SELECT count(*) FROM pg_roles WHERE rolname = 'three'", "1");
    _ = try agree();
}

/// Stores written before databases shared their roles.
fn olderClusters() !void {
    try reset();
    // Each on its own, as those servers ran them.
    joined = false;
    for (0..count) |index| provide(index);
    try run(1, "CREATE ROLE old_role");
    try run(1, "GRANT CREATE ON DATABASE alpha TO old_role");
    try run(2, "REVOKE CONNECT ON DATABASE beta FROM PUBLIC");
    try restart();
    try check(@src(), joined);
    _ = try agree();
    try expect(0, "SELECT datname, datacl::text FROM pg_database WHERE datacl IS NOT NULL ORDER BY 1",
        "alpha|{=Tc/ramsql,ramsql=CTc/ramsql,old_role=C/ramsql};beta|{=T/ramsql,ramsql=CTc/ramsql}");
    // Different roles in two of them: left alone, none is lost.
    try reset();
    joined = false;
    for (0..count) |index| provide(index);
    try run(1, "CREATE ROLE only_alpha");
    try run(2, "CREATE ROLE only_beta");
    var lens: [count]usize = undefined;
    for (&logs, &lens) |*log, *len| len.* = log.len;
    try restart();
    try check(@src(), !joined);
    for (&logs, lens) |*log, len| try check(@src(), log.len == len);
    try expect(1, "SELECT rolname FROM pg_roles WHERE oid > 16383", "only_alpha");
    try expect(2, "SELECT rolname FROM pg_roles WHERE oid > 16383", "only_beta");
    try run(1, "DROP ROLE only_alpha");
    // One database of a cluster opened on its own keeps its roles.
    try reset();
    try run(0, "CREATE ROLE shared_role");
    joined = false;
    for (0..count) |index| provide(index);
    try refuse(1, "DROP ROLE shared_role", error.ObjectNotInPrerequisiteState, "cannot drop a role while the other databases of the cluster are not open", "");
    try run(1, "CREATE ROLE added_alone");
    try restart();
    try check(@src(), joined);
    try expect(2, "SELECT count(*) FROM pg_roles WHERE rolname = 'added_alone'", "1");
    _ = try agree();
}

pub fn main() !void {
    try sharedCatalogs();
    try alterDatabase();
    try createAndDrop();
    try failedWrites();
    try olderClusters();
    try crashes();
    std.debug.print("cluster databases: {d} assertions\n", .{assertions});
}
