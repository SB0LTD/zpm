//! PostgreSQL's server-internal functions, relations and REINDEX: the
//! directory and file functions of genfile.c, the control data, zone names,
//! memory context logs, replication origins, TOAST identities and sizes,
//! the file numbers REINDEX gives, and the support functions of routines.
//! Expected values are PostgreSQL 18.7's. Every committed record is applied
//! to a replica that must answer alike. The assertion counter proves this
//! suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 20, .rows_per_table = 32, .tx_writes = 128, .name_bytes = 63, .text_bytes = 1024, .catalog_objects = 96, .object_text_bytes = 600, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 4, .expr_nodes = 1024, .relations = 8, .subqueries = 32, .ctes = 8, .routines = 16, .triggers = 12, .rules = 4, .routine_depth = 16, .nested_statements = 8, .work_rows = 256, .schemas = 6 });

const trace = false;
var assertions: usize = 0;
var value_memory: [1 << 18]u8 align(16) = undefined;
var value_scratch: [1 << 17]u8 align(16) = undefined;
var replica_memory: [1 << 18]u8 align(16) = undefined;
var replica_scratch: [1 << 17]u8 align(16) = undefined;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("server-internals contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.ServerInternalsContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
var result_slot: DB.Result = .{};
var other_slot: DB.Result = .{};

/// Rows as `a|b;c|d`, NULL for null cells (PostgreSQL text output).
fn render(result: *const DB.Result) ![]const u8 {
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
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn same(got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn query(target: *DB, source: []const u8) ![]const u8 {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    if (trace) std.debug.print("{s}\n", .{source});
    target.execute(source, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !*DB.Result {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    if (trace) std.debug.print("{s}\n", .{source});
    db.executeChanges(source, result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ source, @errorName(err), if (db.errorReport(err)) |r| r.text(.message) else "" });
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
    const result = &other_slot;
    result.* = .{};
    var used: usize = 0;
    if (db.executeChanges(source, result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0);
    try same(try query(&db, probe), unchanged);
    try same(try query(&replica, probe), unchanged);
    try idle();
}

fn fails(source: []const u8, wanted: anyerror) !void {
    try rejects(source, wanted, "SELECT 1", "1");
}

fn statement(slot: u16, source: []const u8) !void {
    const result = &other_slot;
    result.* = .{};
    db.statement(slot, source, result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn rows(slot: u16, source: []const u8) ![]const u8 {
    const result = &other_slot;
    result.* = .{};
    db.statement(slot, source, result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(result);
}

fn statementFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    const result = &other_slot;
    result.* = .{};
    if (db.statement(slot, source, result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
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

var copy_buffer: [16384]u8 = undefined;

/// Every probe answers identically on the primary and the replay.
fn sameState(probes: []const []const u8) !void {
    for (probes) |probe| {
        const left = try query(&db, probe);
        @memcpy(copy_buffer[0..left.len], left);
        const right = try query(&replica, probe);
        if (!std.mem.eql(u8, copy_buffer[0..left.len], right)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, copy_buffer[0..left.len], right });
        try check(std.mem.eql(u8, copy_buffer[0..left.len], right));
    }
    try check(db.tableCount() == replica.tableCount());
    try check(db.oid_counter == replica.oid_counter);
}

fn reset() void {
    db = .{};
    replica = .{};
}

fn idle() !void {
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0 and usage.table_locks == 0);
}


/// The statement fails with `wanted` and PostgreSQL's words.
fn refuses(source: []const u8, wanted: anyerror, message: []const u8, detail: []const u8) !void {
    const result = &other_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    var used: usize = 0;
    if (db.executeChanges(source, result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s}) {s}\n", .{ source, @errorName(err), @errorName(wanted), if (db.errorReport(err)) |r| r.text(.message) else "" });
        try check(err == wanted);
        const report = db.errorReport(err);
        try same(if (report) |r| r.text(.message) else "", message);
        try same(if (report) |r| r.text(.detail) else "", detail);
    }
}

/// A server directory held in memory.
const Files = struct {
    const Entry = struct { path: []const u8, bytes: ?[]const u8 = null };
    const zone = "TZif2" ++ "\x00" ** 15 ++ "\x00" ** 16 ++ "\x00\x00\x00\x01" ++ "\x00\x00\x00\x04" ++ "\x00\x00\x00\x00\x00\x00" ++ "UTC\x00" ++
        "TZif2" ++ "\x00" ** 15 ++ "\x00" ** 12 ++ "\x00\x00\x00\x01" ++ "\x00\x00\x00\x01" ++ "\x00\x00\x00\x04" ++ "\x00" ** 9 ++ "\x00\x00\x0e\x10\x00\x00" ++ "CET\x00" ++ "\nCET-1CEST,M3.5.0,M10.5.0/3\n";
    const entries = [_]Entry{
        .{ .path = "." },                              .{ .path = "./ramsql.wal", .bytes = "0123456789" },
        .{ .path = "./.hidden", .bytes = "x" },        .{ .path = "./sub" },
        .{ .path = "wal" },                            .{ .path = "wal/ramsql.g2.wal", .bytes = "log" },
        .{ .path = "wal/ramsql.g2.image", .bytes = "page" }, .{ .path = "wal/ramsql.db-9.wal", .bytes = "" },
        .{ .path = "zones" },                          .{ .path = "zones/Europe" },
        .{ .path = "zones/Europe/Oslo", .bytes = zone }, .{ .path = "zones/zone.tab", .bytes = "NO\tOslo" },
        .{ .path = "log" },                            .{ .path = "log/server.log", .bytes = "started" },
    };
    const Handle = struct { entry: usize = 0, at: usize = 0, live: bool = false };
    var handles: [4]Handle = @splat(.{});

    fn find(path: []const u8) ?usize {
        for (&entries, 0..) |*entry, index| {
            const name = entry.path;
            if (std.mem.eql(u8, name, path) or (std.mem.startsWith(u8, name, "./") and std.mem.eql(u8, name[2..], path))) return index;
        }
        return null;
    }

    fn open(path: []const u8, write_: bool) sql.Error!usize {
        if (write_) return error.InsufficientPrivilege;
        const index = find(path) orelse return error.UndefinedFile;
        if (entries[index].bytes == null) return error.WrongObjectType;
        for (&handles, 0..) |*handle, at| if (!handle.live) {
            handle.* = .{ .entry = index, .live = true };
            return at;
        };
        return error.FileAccessFailure;
    }

    fn read(handle: usize, out: []u8) sql.Error!usize {
        const h = &handles[handle];
        const bytes = entries[h.entry].bytes.?;
        const count = @min(out.len, bytes.len - h.at);
        @memcpy(out[0..count], bytes[h.at..][0..count]);
        h.at += count;
        return count;
    }

    fn write(_: usize, _: []const u8) sql.Error!void {
        return error.FileAccessFailure;
    }

    fn close(handle: usize) sql.Error!void {
        handles[handle].live = false;
    }

    const second: i64 = 1000000;

    fn status(path: []const u8) sql.Error!sql.LargeObjectFiles.Status {
        if (std.mem.eql(u8, path, "locked")) return error.InsufficientPrivilege;
        const index = find(path) orelse return error.UndefinedFile;
        const bytes = entries[index].bytes;
        // A fraction of a second PostgreSQL's time_t does not show.
        return .{ .directory = bytes == null, .regular = bytes != null, .size = if (bytes) |b| b.len else 4096, .accessed_us = 5 * second + 700, .modified_us = 6 * second + 1, .changed_us = 7 * second };
    }

    fn list(path: []const u8, visit: sql.LargeObjectFiles.Visit) sql.Error!void {
        const directory = find(path) orelse return error.UndefinedFile;
        if (entries[directory].bytes != null) return error.WrongObjectType;
        const parent = entries[directory].path;
        if (!try visit.each(visit.context, ".")) return;
        if (!try visit.each(visit.context, "..")) return;
        for (&entries) |*entry| {
            const name = entry.path;
            if (name.len <= parent.len + 1 or !std.mem.startsWith(u8, name, parent) or name[parent.len] != '/' or std.mem.indexOfScalar(u8, name[parent.len + 1 ..], '/') != null) continue;
            if (!try visit.each(visit.context, name[parent.len + 1 ..])) return;
        }
    }

    const access: sql.LargeObjectFiles = .{ .open = &open, .read = &read, .write = &write, .close = &close, .more = &.{ .status = &status, .list = &list } };
};

/// A server that tells where its files are and keeps a log.
const Server = struct {
    var log_text: [1024]u8 = undefined;
    var log_len: usize = 0;
    var told: bool = true;

    fn log(line: []const u8) void {
        @memcpy(log_text[log_len..][0..line.len], line);
        log_text[log_len + line.len] = '/';
        log_len += line.len + 1;
    }

    fn sessions(_: *anyopaque, visit: DB.ActivityVisit) sql.Error!void {
        const own: DB.ActivitySession = .{ .pid = 4242, .engine_session = 1, .database_oid = 5, .database = "postgres", .role = 10 };
        try visit.each(visit.context, &own);
    }

    fn signal(_: *anyopaque, _: i32, _: DB.ActivitySignal) bool {
        return false;
    }

    fn stats(_: *anyopaque, out: *DB.ServerStats) void {
        out.* = .{};
        if (told) out.files = .{ .wal_path = "wal/ramsql.g2.wal", .zone_directory = "zones", .log = &log, .control = .{ .system_identifier = 77, .checkpoint_lsn = 0x1_0000_0020, .checkpoint_us = 9 * Files.second } };
    }

    fn memory(_: *anyopaque, visit: DB.MemoryVisit) sql.Error!void {
        const regions = [_]DB.MemoryRegion{ .{ .region = "ledger", .used_bytes = 1024, .capacity_bytes = 8192 }, .{ .database_oid = 5, .database = "postgres", .region = "wal_buffer", .capacity_bytes = 100 } };
        for (&regions) |*region| try visit.each(visit.context, region);
    }
};

/// genfile.c, pg_controldata.c, mcxtfuncs.c, origin.c.
fn serverFiles() !void {
    try refuses("SELECT pg_ls_dir('.')", error.UnsupportedStatement, "reading server directories is not supported by this server", "");
    db.setLargeObjectFiles(Files.access);
    var anchor: u8 = 0;
    db.activity_registry = .{ .ptr = &anchor, .sessions = &Server.sessions, .signal = &Server.signal, .server_stats = &Server.stats, .memory = &Server.memory };
    defer db.activity_registry = null;

    try expect("SELECT pg_ls_dir('.') ORDER BY 1", ".hidden;ramsql.wal;sub");
    try expect("SELECT * FROM pg_ls_dir('.') a WHERE a = 'sub'", "sub");
    try expect("SELECT * FROM (SELECT pg_ls_dir('.') a) a WHERE a = 'ramsql.wal' LIMIT 1", "ramsql.wal");
    try expect("SELECT count(*) = 1 FROM pg_ls_dir('.', false, true) AS ls WHERE ls = '.'", "t");
    try expect("SELECT count(*) = 1 FROM pg_ls_dir('.', false, false) AS ls WHERE ls = '.'", "f");
    try expect("SELECT pg_ls_dir('does not exist', true, false)", "");
    try expect("SELECT count(*) FROM pg_ls_dir(NULL)", "0");
    try expect("SELECT n, d FROM pg_ls_dir('wal') WITH ORDINALITY AS t(d, n) ORDER BY n", "1|ramsql.g2.wal;2|ramsql.g2.image;3|ramsql.db-9.wal");
    try refuses("SELECT pg_ls_dir('does not exist', false, false)", error.UndefinedFile, "could not open directory \"does not exist\": No such file or directory", "");
    try refuses("SELECT pg_ls_dir('ramsql.wal')", error.WrongObjectType, "could not open directory \"ramsql.wal\": Not a directory", "");
    try fails("SELECT pg_ls_dir('.', true)", error.UndefinedFunction);
    try fails("SELECT 1 WHERE pg_ls_dir('.') = 'sub'", error.UnsupportedStatement);

    // Whole seconds; a system that keeps the change time has no creation.
    try expect("SELECT * FROM pg_stat_file('ramsql.wal')", "10|2000-01-01 00:00:05+00|2000-01-01 00:00:06+00|2000-01-01 00:00:07+00|NULL|f");
    try expect("SELECT size > 5, isdir FROM pg_stat_file('ramsql.wal')", "t|f");
    try expect("SELECT (pg_stat_file('sub')).isdir, (pg_stat_file('sub', true)).size", "t|4096");
    try expect("SELECT pg_stat_file('nothing', true) IS NULL, pg_stat_file(NULL) IS NULL", "t|t");
    try refuses("SELECT pg_stat_file('nothing')", error.UndefinedFile, "could not stat file \"nothing\": No such file or directory", "");
    try refuses("SELECT pg_stat_file('locked', true)", error.InsufficientPrivilege, "could not stat file \"locked\": Permission denied", "");

    // The log's own files: no image, hidden files or directories.
    try expect("SELECT * FROM pg_ls_waldir() ORDER BY name", "ramsql.db-9.wal|0|2000-01-01 00:00:06+00;ramsql.g2.wal|3|2000-01-01 00:00:06+00");
    try expect("SELECT count(*) > 0 FROM (SELECT pg_ls_waldir()) ss", "t");
    try expect("SELECT * FROM pg_ls_waldir() LIMIT 0", "");
    try expect("SELECT count(*) > 0 FROM (SELECT * FROM pg_ls_waldir() LIMIT 1) ss", "t");
    try expect("SELECT (w).size FROM (SELECT pg_ls_waldir() w) ss WHERE length((w).name) = 13", "3");
    try expect("SELECT name, size FROM pg_ls_logdir()", "server.log|7");
    try expect("SELECT count(*) FROM pg_ls_tmpdir()", "0");
    try expect("SELECT count(*) FROM pg_ls_tmpdir(1664)", "0");
    try refuses("SELECT * FROM pg_ls_tmpdir(77)", error.UndefinedObject, "tablespace with OID 77 does not exist", "");
    try expect("SELECT count(*) FROM pg_ls_archive_statusdir()", "0");
    try expect("SELECT count(*) FROM (SELECT pg_ls_summariesdir()) s", "0");
    try refuses("SELECT pg_ls_replslotdir('none')", error.UndefinedObject, "replication slot \"none\" does not exist", "");

    // Zones: the directory's files, and UTC, which needs none.
    // At 2026-07-01 00:00:00+00: summer time in Oslo.
    db.session.transaction_us = 836179200 * Files.second;
    defer db.session.transaction_us = null;
    try expect("SELECT * FROM pg_timezone_names() ORDER BY name", "Europe/Oslo|CEST|02:00:00|t;UTC|UTC|00:00:00|f");
    try expect("SELECT * FROM (SELECT (pg_timezone_names()).name) ptn WHERE name = 'UTC' LIMIT 1", "UTC");

    // The control data: what RamSQL has, and NULL for what it has not.
    try expect("SELECT count(*) > 0 FROM pg_control_checkpoint()", "t");
    try expect("SELECT checkpoint_lsn, timeline_id, next_xid LIKE '0:%', next_oid >= 16384, oldest_multi_xid, checkpoint_time FROM pg_control_checkpoint()", "1/20|1|t|t|NULL|2000-01-01 00:00:09+00");
    try expect("SELECT database_block_size, bytes_per_wal_segment, max_identifier_length, max_index_columns FROM pg_control_init()", "8192|16777216|64|32");
    try expect("SELECT * FROM pg_control_recovery()", "0/0|0|0/0|0/0|f");
    try expect("SELECT system_identifier, pg_control_version FROM pg_control_system()", "77|NULL");

    // Memory contexts go to the server's log.
    try expect("SELECT pg_log_backend_memory_contexts(4242)", "t");
    try same(Server.log_text[0..Server.log_len], "logging memory contexts of PID 4242/level: 1; ledger: 8192 total; 7168 free; 1024 used/level: 1; wal_buffer: 100 total; database postgres/Grand total: 8292 bytes in 2 regions; 1024 used/");
    try expect("SELECT pg_log_backend_memory_contexts(1), pg_log_backend_memory_contexts(NULL)", "f|NULL");
    Server.told = false;
    try expect("SELECT pg_log_backend_memory_contexts(4242)", "f");
    try refuses("SELECT * FROM pg_ls_waldir()", error.UnsupportedStatement, "this server keeps no write-ahead log files", "");
    try expect("SELECT name FROM pg_timezone_names()", "UTC");
    Server.told = true;

    // EXECUTE: nobody but superusers, and pg_monitor for some.
    try run("CREATE ROLE reader");
    try run("CREATE ROLE watcher");
    try run("GRANT pg_monitor TO watcher");
    try expect("SELECT has_function_privilege('reader', 'pg_log_backend_memory_contexts(integer)', 'EXECUTE')", "f");
    try run("SET ROLE reader");
    try refuses("SELECT pg_log_backend_memory_contexts(4242)", error.InsufficientPrivilege, "permission denied for function pg_log_backend_memory_contexts", "");
    try refuses("SELECT pg_ls_dir('.')", error.InsufficientPrivilege, "permission denied for function pg_ls_dir", "");
    try refuses("SELECT * FROM pg_stat_file('ramsql.wal')", error.InsufficientPrivilege, "permission denied for function pg_stat_file", "");
    try refuses("SELECT * FROM pg_ls_waldir()", error.InsufficientPrivilege, "permission denied for function pg_ls_waldir", "");
    try refuses("SELECT pg_replication_origin_create('regress_x')", error.InsufficientPrivilege, "permission denied for function pg_replication_origin_create", "");
    try expect("SELECT count(*) FROM pg_control_system()", "1");
    try run("RESET ROLE");
    try run("GRANT EXECUTE ON FUNCTION pg_log_backend_memory_contexts(integer), pg_ls_dir(text), pg_stat_file(text) TO reader");
    try expect("SELECT has_function_privilege('reader', 'pg_log_backend_memory_contexts(integer)', 'EXECUTE')", "t");
    try run("SET ROLE reader");
    try expect("SELECT pg_log_backend_memory_contexts(4242)", "t");
    try refuses("SELECT pg_ls_dir('/etc')", error.InsufficientPrivilege, "absolute path not allowed", "");
    try refuses("SELECT pg_stat_file('../x')", error.InsufficientPrivilege, "path must be in or below the data directory", "");
    try run("SET ROLE watcher");
    try expect("SELECT count(*) FROM pg_ls_waldir()", "2");
    try refuses("SELECT pg_ls_dir('.')", error.InsufficientPrivilege, "permission denied for function pg_ls_dir", "");
    try run("RESET ROLE");
    try run("REVOKE EXECUTE ON FUNCTION pg_log_backend_memory_contexts(integer), pg_ls_dir(text), pg_stat_file(text) FROM reader");
    try run("DROP ROLE reader");
    try run("DROP ROLE watcher");
    for (&Files.handles) |*handle| try check(!handle.live);
}

fn replicationOrigins() !void {
    try same(try render(try replicate("SELECT pg_replication_origin_create('regress_one')")), "1");
    try same(try render(try replicate("SELECT pg_replication_origin_create('regress_two')")), "2");
    try expect("SELECT pg_replication_origin_oid('regress_two'), pg_replication_origin_oid('missing'), pg_replication_origin_oid(NULL)", "2|NULL|NULL");
    try refuses("SELECT pg_replication_origin_create('regress_one')", error.PrimaryKeyViolation, "duplicate key value violates unique constraint \"pg_replication_origin_roname_index\"", "Key (roname)=(regress_one) already exists.");
    try refuses("SELECT pg_replication_origin_create('regress_' || repeat('a', 505))", error.ProgramLimitExceeded, "replication origin name is too long", "Replication origin names must be no longer than 512 bytes.");
    try refuses("SELECT pg_replication_origin_create('Any')", error.ReservedName, "replication origin name \"Any\" is reserved", "Origin names \"any\", \"none\", and names starting with \"pg_\" are reserved.");
    try refuses("SELECT pg_replication_origin_drop('missing')", error.UndefinedObject, "replication origin \"missing\" does not exist", "");
    try run("SELECT pg_replication_origin_drop('regress_one')");
    try sameState(&.{"SELECT pg_replication_origin_oid('regress_one'), pg_replication_origin_oid('regress_two')"});
    // The first free id; a rolled back origin leaves its own free.
    const slot = try db.begin();
    try same(try rows(slot, "SELECT pg_replication_origin_create('regress_three')"), "1");
    db.abort(slot);
    try same(try render(try replicate("SELECT pg_replication_origin_create('regress_four')")), "1");
    try run("SELECT pg_replication_origin_drop('regress_two'), pg_replication_origin_drop('regress_four')");
    try sameState(&.{"SELECT pg_replication_origin_oid('regress_two'), pg_replication_origin_oid('regress_four')"});
}

/// A TOAST table shows the values kept out of their rows (toast.sig): the
/// sizes, chunk ids and chunks of one storage.
fn toasted() !void {
    var name: [160]u8 = undefined;
    const Of = struct {
        fn relation(out: []u8, comptime text: []const u8) ![]const u8 {
            const oid = try query(&db, "SELECT oid FROM pg_class WHERE relname = 'wide'");
            var kept: [16]u8 = undefined;
            @memcpy(kept[0..oid.len], oid);
            return std.fmt.bufPrint(out, text, .{kept[0..oid.len]});
        }
    };
    const empty = "SELECT pg_relation_size(reltoastrelid) = 0 FROM pg_class WHERE relname = 'wide'";
    try run("CREATE TABLE wide (f1 text)");
    try expect(empty, "t");
    try expect("SELECT pg_relation_size('wide'), pg_table_size('wide'), pg_total_relation_size('wide'), pg_indexes_size('wide')", "0|8192|8192|0");
    for (0..4) |_| try run("INSERT INTO wide VALUES (repeat('1234567890', 300))");
    try expect(empty, "f");
    try expect("SELECT pg_relation_size(reltoastrelid) FROM pg_class WHERE relname = 'wide'", "16384");
    try expect("SELECT count(DISTINCT pg_column_toast_chunk_id(f1)) FROM wide", "4");
    try expect("SELECT pg_column_toast_chunk_id('x'), pg_column_toast_chunk_id(NULL), pg_column_toast_chunk_id(7)", "NULL|NULL|NULL");
    try expect(try Of.relation(&name, "SELECT count(*), count(DISTINCT chunk_id), min(chunk_seq), max(chunk_seq), sum(length(chunk_data)) FROM pg_toast.pg_toast_{s}"), "8|4|0|1|12000");
    try expect(try Of.relation(&name, "SELECT count(*) FROM wide WHERE pg_column_toast_chunk_id(f1) IN (SELECT chunk_id FROM pg_toast.pg_toast_{s})"), "4");
    // A wider target keeps the values in their tuples; so does PLAIN.
    try run("TRUNCATE wide");
    try run("ALTER TABLE wide SET (toast_tuple_target = 4080)");
    for (0..4) |_| try run("INSERT INTO wide VALUES (repeat('1234567890', 300))");
    try expect(empty, "t");
    try expect("SELECT count(pg_column_toast_chunk_id(f1)), pg_relation_size('wide') FROM wide", "0|16384");
    try run("ALTER TABLE wide RESET (toast_tuple_target)");
    try expect("SELECT count(pg_column_toast_chunk_id(f1)) FROM wide", "4");
    try run("ALTER TABLE wide ALTER f1 SET STORAGE PLAIN");
    try expect("SELECT count(pg_column_toast_chunk_id(f1)) FROM wide", "0");
    try run("ALTER TABLE wide ALTER f1 SET STORAGE EXTERNAL");
    // Its owner reads it, with USAGE on the schema.
    try expect(try Of.relation(&name, "SELECT count(*) FROM pg_toast.pg_toast_{s}"), "8");
    try run("CREATE ROLE toaster");
    try run("GRANT SELECT ON wide TO toaster");
    try run("SET ROLE toaster");
    try refuses(try Of.relation(&name, "SELECT * FROM pg_toast.pg_toast_{s}"), error.InsufficientPrivilege, "permission denied for schema pg_toast", "");
    try refuses("SELECT * FROM pg_toast.pg_toast_1213", error.InsufficientPrivilege, "permission denied for schema pg_toast", "");
    try run("RESET ROLE");
    try run("GRANT USAGE ON SCHEMA pg_toast TO toaster");
    try expect("SELECT has_schema_privilege('toaster', 'pg_toast', 'USAGE')", "t");
    try run("SET ROLE toaster");
    const oid = try query(&db, "SELECT oid FROM pg_class WHERE relname = 'wide'");
    var message: [64]u8 = undefined;
    const denied = try std.fmt.bufPrint(&message, "permission denied for table pg_toast_{s}", .{oid});
    try refuses(try Of.relation(&name, "SELECT * FROM pg_toast.pg_toast_{s}"), error.InsufficientPrivilege, denied, "");
    try run("RESET ROLE");
    try run("ALTER TABLE wide OWNER TO toaster");
    try run("SET ROLE toaster");
    try expect(try Of.relation(&name, "SELECT count(*) FROM pg_toast.pg_toast_{s}"), "8");
    try run("RESET ROLE");
    try run("REVOKE USAGE ON SCHEMA pg_toast FROM toaster");
    try run("DROP TABLE wide");
    try run("DROP ROLE toaster");
    try expect("SELECT count(*) FROM pg_toast.pg_toast_1262", "0");
}

/// REINDEX builds an index's storage again in a file of its own
/// (pg_class.relfilenode); the relation keeps its OID.
fn reindexed() !void {
    const files = "SELECT relname || CASE WHEN relfilenode = oid THEN '' ELSE '*' END FROM pg_class WHERE relname LIKE 'ri%' AND relkind IN ('r', 'i', 'm') ORDER BY relname COLLATE \"C\"";
    try run("CREATE SCHEMA ris");
    try run("CREATE TABLE ri_t (a int PRIMARY KEY, b int UNIQUE, c text)");
    try run("CREATE INDEX ri_t_c ON ri_t (c)");
    try run("INSERT INTO ri_t SELECT i, i * 2, 'v' || i FROM generate_series(1, 20) i");
    try run("DELETE FROM ri_t WHERE a > 15");
    try sameState(&.{files});
    try expect(files, "ri_t;ri_t_b_key;ri_t_c;ri_t_pkey");
    try run("REINDEX INDEX ri_t_c");
    try expect(files, "ri_t;ri_t_b_key;ri_t_c*;ri_t_pkey");
    try run("REINDEX TABLE ri_t");
    try expect(files, "ri_t;ri_t_b_key*;ri_t_c*;ri_t_pkey*");
    try sameState(&.{ files, "SELECT relname, relfilenode FROM pg_class WHERE relname LIKE 'ri_t%' ORDER BY 1" });
    try expect("SELECT count(DISTINCT relfilenode) FROM pg_class WHERE relname LIKE 'ri_t%'", "4");
    // Every index answers as before, and still refuses duplicates.
    try expect("SELECT a FROM ri_t WHERE c = 'v7'", "7");
    try expect("SELECT c FROM ri_t WHERE a = 9", "v9");
    try expect("SELECT count(*) FROM ri_t WHERE a BETWEEN 3 AND 18", "13");
    try refuses("INSERT INTO ri_t VALUES (3, 100, 'x')", error.PrimaryKeyViolation, "duplicate key value violates unique constraint \"ri_t_pkey\"", "Key (a)=(3) already exists.");
    try refuses("INSERT INTO ri_t VALUES (100, 6, 'x')", error.PrimaryKeyViolation, "duplicate key value violates unique constraint \"ri_t_b_key\"", "Key (b)=(6) already exists.");
    try run("INSERT INTO ri_t VALUES (16, 32, 'v16')");
    try expect("SELECT a FROM ri_t WHERE c = 'v16'", "16");
    // The file number is the one the functions tell and look up.
    try expect("SELECT pg_relation_filenode('ri_t_c') = relfilenode, pg_filenode_relation(0, relfilenode)::text, pg_filenode_relation(0, oid) IS NULL FROM pg_class WHERE relname = 'ri_t_c'", "t|ri_t_c|t");
    // The table's TOAST index has a new file too, not the TOAST table.
    const toast_files = "SELECT t.relfilenode = t.oid, i.relfilenode = i.oid FROM pg_class c JOIN pg_class t ON t.oid = c.reltoastrelid JOIN pg_index x ON x.indrelid = t.oid JOIN pg_class i ON i.oid = x.indexrelid WHERE c.relname = '{s}'";
    var text: [512]u8 = undefined;
    try expect(try std.fmt.bufPrint(&text, toast_files, .{"ri_t"}), "t|f");
    // Rolled back with the transaction; the next number is still new.
    const slot = try db.begin();
    try statement(slot, "REINDEX INDEX ri_t_pkey");
    db.abort(slot);
    try expect("SELECT count(DISTINCT relfilenode) FROM pg_class WHERE relname LIKE 'ri_t%'", "4");
    try run("REINDEX INDEX CONCURRENTLY ri_t_pkey");
    try sameState(&.{"SELECT relname, relfilenode FROM pg_class WHERE relname LIKE 'ri_t%' ORDER BY 1"});
    try run("DROP TABLE ri_t");
    // A partitioned index has no file; its leaves have.
    try run("CREATE TABLE ri_p (a int, b int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE ri_p1 PARTITION OF ri_p FOR VALUES FROM (0) TO (10) PARTITION BY LIST (b)");
    try run("CREATE TABLE ri_p11 PARTITION OF ri_p1 FOR VALUES IN (1)");
    try run("CREATE TABLE ri_p2 PARTITION OF ri_p FOR VALUES FROM (10) TO (20)");
    try run("CREATE INDEX ri_pi ON ri_p (a)");
    try run("INSERT INTO ri_p VALUES (1, 1), (11, 5)");
    try expect(files, "ri_p11;ri_p11_a_idx;ri_p2;ri_p2_a_idx");
    try run("REINDEX INDEX ri_pi");
    try expect(files, "ri_p11;ri_p11_a_idx*;ri_p2;ri_p2_a_idx*");
    try expect("SELECT relname, relfilenode FROM pg_class WHERE relname IN ('ri_p', 'ri_pi') ORDER BY 1", "ri_p|0;ri_pi|0");
    try expect("SELECT b FROM ri_p WHERE a = 11", "5");
    try run("DROP TABLE ri_p");
    // REINDEX SCHEMA: tables and materialized views, that schema's only.
    try run("CREATE TABLE ris.ri_a (a int PRIMARY KEY)");
    try run("CREATE MATERIALIZED VIEW ris.ri_m AS SELECT 1 AS x");
    try run("CREATE INDEX ri_mi ON ris.ri_m (x)");
    try run("CREATE TABLE ri_b (a int PRIMARY KEY)");
    try run("REINDEX SCHEMA CONCURRENTLY ris");
    try expect(files, "ri_a;ri_a_pkey*;ri_b;ri_b_pkey;ri_m;ri_mi*");
    try run("DROP SCHEMA ris CASCADE");
    try run("DROP TABLE ri_b");
    // A dropped index leaves nothing behind for the replica to refuse.
    try sameState(&.{files});
    try expect(files, "");
}

/// Every row of pg_proc reads, the longest signature's included.
fn routines() !void {
    try expect("SELECT array_length(proallargtypes, 1), array_length(proargmodes, 1), proargnames[1], proargnames[18] FROM pg_proc WHERE proname = 'pg_control_checkpoint'", "18|18|checkpoint_lsn|checkpoint_time");
}

/// PARALLEL and SUPPORT of a routine (pg_proc.proparallel, prosupport).
fn supported() !void {
    try run("CREATE FUNCTION my_int_eq(int, int) RETURNS bool LANGUAGE internal STRICT IMMUTABLE PARALLEL SAFE AS $$int4eq$$");
    try run("CREATE FUNCTION sup(internal) RETURNS internal LANGUAGE internal STRICT AS $$now$$");
    try run("CREATE FUNCTION not_sup(internal) RETURNS int LANGUAGE internal STRICT AS $$pg_backend_pid$$");
    const state = "SELECT proname, proparallel, prosupport::text FROM pg_proc WHERE proname IN ('my_int_eq', 'my_gen_series') ORDER BY 1";
    try expect(state, "my_int_eq|s|-");
    try run("COMMENT ON FUNCTION my_int_eq(int, int) IS 'kept'");
    try run("ALTER FUNCTION my_int_eq(int, int) SUPPORT sup");
    try expect(state, "my_int_eq|s|sup");
    try run("CREATE FUNCTION my_gen_series(int, int) RETURNS SETOF integer LANGUAGE internal STRICT IMMUTABLE PARALLEL RESTRICTED AS $$generate_series_int4$$ SUPPORT sup");
    try expect(state, "my_gen_series|r|sup;my_int_eq|s|sup");
    try expect("SELECT my_int_eq(42, 42), array(SELECT g FROM my_gen_series(1, 4) g)::text", "t|{1,2,3,4}");
    try expect("SELECT pg_get_functiondef('my_gen_series'::regproc)", "CREATE OR REPLACE FUNCTION public.my_gen_series(integer, integer)\n RETURNS SETOF integer\n LANGUAGE internal\n IMMUTABLE PARALLEL RESTRICTED STRICT SUPPORT sup\nAS $function$generate_series_int4$function$\n");
    try run("ALTER FUNCTION my_int_eq(int, int) PARALLEL UNSAFE COST 5");
    try sameState(&.{ state, "SELECT obj_description('my_int_eq'::regproc, 'pg_proc')" });
    try expect(state, "my_gen_series|r|sup;my_int_eq|u|sup");
    try expect("SELECT obj_description('my_int_eq'::regproc, 'pg_proc')", "kept");
    try refuses("ALTER FUNCTION my_int_eq(int, int) SUPPORT nothere", error.UndefinedFunction, "function nothere(internal) does not exist", "");
    try refuses("ALTER FUNCTION my_int_eq(int, int) SUPPORT not_sup", error.InvalidObjectDefinition, "support function not_sup must return type internal", "");
    // The dependency pg_dump orders by, one row per supported function.
    const depends = "SELECT objid::regprocedure::text, refobjid::regprocedure::text, deptype FROM pg_depend WHERE classid = 'pg_proc'::regclass AND refclassid = 'pg_proc'::regclass AND refobjid = 'sup'::regproc ORDER BY 1";
    try expect(depends, "my_gen_series(integer,integer)|sup(internal)|n;my_int_eq(integer,integer)|sup(internal)|n");
    try sameState(&.{depends});
    // Only a superuser names one.
    try run("CREATE ROLE support_user");
    try run("SET ROLE support_user");
    try refuses("ALTER FUNCTION my_int_eq(int, int) SUPPORT sup", error.InsufficientPrivilege, "must be owner of function my_int_eq", "");
    try run("RESET ROLE");
    try run("ALTER FUNCTION my_int_eq(int, int) OWNER TO support_user");
    try run("SET ROLE support_user");
    try refuses("ALTER FUNCTION my_int_eq(int, int) SUPPORT sup", error.InsufficientPrivilege, "must be superuser to specify a support function", "");
    try run("RESET ROLE");
    try run("ALTER FUNCTION my_int_eq(int, int) OWNER TO CURRENT_USER");
    try run("DROP ROLE support_user");
    try refuses("DROP FUNCTION sup(internal)", error.DependentObjects, "cannot drop function sup(internal) because other objects depend on it", "function my_int_eq(integer,integer) depends on function sup(internal)\nfunction my_gen_series(integer,integer) depends on function sup(internal)");
    // CREATE OR REPLACE without the clauses takes both defaults.
    try run("CREATE OR REPLACE FUNCTION my_int_eq(int, int) RETURNS bool LANGUAGE internal STRICT IMMUTABLE AS $$int4eq$$");
    try sameState(&.{state});
    try expect(state, "my_gen_series|r|sup;my_int_eq|u|-");
    try run("DROP FUNCTION sup(internal) CASCADE");
    try sameState(&.{state});
    try expect(state, "my_int_eq|u|-");
    try run("DROP FUNCTION my_int_eq(int, int), not_sup(internal)");
}

/// The rows psql's \\dAo, \\do, \\df and \\sf read: anyarray's operators and
/// their btree family, and the SQL functions of the system schemas.
fn describedSystem() !void {
    try expect("SELECT o.amopopr::regoperator::text, o.amopstrategy FROM pg_amop o JOIN pg_opfamily f ON f.oid = o.amopfamily JOIN pg_am a ON a.oid = f.opfmethod WHERE a.amname = 'btree' AND f.opfname = 'array_ops' ORDER BY 2",
        "<(anyarray,anyarray)|1;<=(anyarray,anyarray)|2;=(anyarray,anyarray)|3;>=(anyarray,anyarray)|4;>(anyarray,anyarray)|5");
    try expect("SELECT oprresult::regtype::text, obj_description(oid, 'pg_operator'), oprcode::text FROM pg_operator WHERE oprname = '&&' AND oprleft = 'anyarray'::regtype", "boolean|overlaps|arrayoverlap");
    try expect("SELECT ARRAY[1, 2] && ARRAY[2, 3], ARRAY[1] < ARRAY[2], ARRAY['a'] = ARRAY['b']", "t|t|f");
    try expect("SELECT n.nspname, pg_get_function_result(p.oid), pg_get_function_arguments(p.oid) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE proname = '_pg_expandarray'",
        "information_schema|SETOF record|anyarray, OUT x anyelement, OUT n integer");
    try refuses("SELECT '_pg_index_position'::regproc", error.UndefinedFunction, "function \"_pg_index_position\" does not exist", "");
    try expect("SELECT 'information_schema._pg_index_position'::regproc::oid = 'information_schema._pg_index_position(oid, smallint)'::regprocedure::oid, 'ts_debug(text)'::regprocedure::oid", "t|6184");
    try expect("SELECT pg_get_functiondef('information_schema._pg_index_position'::regproc) LIKE E'CREATE OR REPLACE FUNCTION information\\\\_schema.\\\\_pg\\\\_index\\\\_position(oid, smallint)\\n RETURNS integer\\n%\\nEND\\n'", "t");
    try run("CREATE TABLE ip (a int, b int, c int)");
    try run("CREATE INDEX ip_i ON ip (c, (a + 1), a) INCLUDE (b)");
    try expect("SELECT information_schema._pg_index_position('ip_i'::regclass::oid, 3::smallint), information_schema._pg_index_position('ip_i'::regclass::oid, 1::smallint), information_schema._pg_index_position('ip_i'::regclass::oid, 2::smallint), information_schema._pg_index_position('ip_i'::regclass::oid, 9::smallint)", "1|3|4|NULL");
    try expect("SELECT (ss.a).n FROM (SELECT information_schema._pg_expandarray(indkey) AS a FROM pg_index WHERE indexrelid = 'ip_i'::regclass) ss WHERE (ss.a).x = 1", "3");
    try run("DROP TABLE ip");
    // The TOAST relations, a catalog's and a table's.
    try expect("SELECT c.relname, c.relkind::text, c.relnatts, t.relname FROM pg_class c JOIN pg_class t ON t.reltoastrelid = c.oid WHERE c.oid = 'pg_toast.pg_toast_2619'::regclass", "pg_toast_2619|t|3|pg_statistic");
    try expect("SELECT attname, atttypid::regtype::text, attnotnull, attstorage::text FROM pg_attribute WHERE attrelid = 'pg_toast.pg_toast_2619'::regclass AND attnum > 0 ORDER BY attnum", "chunk_id|oid|t|p;chunk_seq|integer|t|p;chunk_data|bytea|f|p");
    try expect("SELECT c.relname, i.indisprimary, i.indisunique, pg_get_indexdef(i.indexrelid), pg_get_indexdef(i.indexrelid, 2, true) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE i.indrelid = 'pg_toast.pg_toast_2619'::regclass",
        "pg_toast_2619_index|t|t|CREATE UNIQUE INDEX pg_toast_2619_index ON pg_toast.pg_toast_2619 USING btree (chunk_id, chunk_seq)|chunk_seq");
    try expect("SELECT 'pg_toast.pg_toast_2619'::regclass::text, to_regclass('pg_toast.pg_toast_1') IS NULL", "pg_toast.pg_toast_2619|t");
    try run("CREATE TABLE tt (a int, b text)");
    try expect("SELECT a.attname FROM pg_attribute a JOIN pg_class c ON c.reltoastrelid = a.attrelid WHERE c.relname = 'tt' AND a.attnum > 0 ORDER BY a.attnum", "chunk_id;chunk_seq;chunk_data");
    try run("DROP TABLE tt");
}

/// An index's storage parameters: pg_class.reloptions, pg_get_indexdef and
/// ALTER INDEX ... SET / RESET.
fn indexOptions() !void {
    const shown = "SELECT reloptions::text FROM pg_class WHERE relname = 'io_i'";
    try run("CREATE TABLE io (a int, b int[])");
    try run("CREATE INDEX io_i ON io USING gin (b) WITH (fastupdate=on, gin_pending_list_limit=128)");
    try expect(shown, "{fastupdate=on,gin_pending_list_limit=128}");
    try expect("SELECT pg_get_indexdef('io_i'::regclass)", "CREATE INDEX io_i ON public.io USING gin (b) WITH (fastupdate='on', gin_pending_list_limit='128')");
    try run("ALTER INDEX io_i SET (fastupdate = OFF)");
    try expect(shown, "{gin_pending_list_limit=128,fastupdate=off}");
    try run("ALTER INDEX io_i RENAME TO io_j");
    try run("ALTER INDEX io_j RENAME TO io_i");
    try run("ALTER INDEX io_i RESET (gin_pending_list_limit, unknown)");
    try expect(shown, "{fastupdate=off}");
    try refuses("ALTER INDEX io_i SET (fillfactor = 40)", error.InvalidParameterValue, "unrecognized parameter \"fillfactor\"", "");
    try refuses("ALTER INDEX io_i SET (fastupdate = 7)", error.InvalidParameterValue, "invalid value for boolean option \"fastupdate\": 7", "");
    try refuses("ALTER INDEX io_none SET (fillfactor = 40)", error.TableNotFound, "relation \"io_none\" does not exist", "");
    try refuses("CREATE INDEX io_k ON io (a) WITH (fillfactor = 30, fillfactor = 40)", error.InvalidParameterValue, "parameter \"fillfactor\" specified more than once", "");
    try run("ALTER INDEX io_i SET (fastupdate)");
    try expect(shown, "{fastupdate=true}");
    try run("ALTER INDEX io_i RESET (fastupdate)");
    try expect(shown, "NULL");
    try run("CREATE INDEX io_k ON io (a) WITH (fillfactor = 30) WHERE a > 0");
    try run("ALTER TABLE io ADD COLUMN c int");
    try expect("SELECT pg_get_indexdef('io_k'::regclass)", "CREATE INDEX io_k ON public.io USING btree (a) WITH (fillfactor='30') WHERE (a > 0)");
    try run("DROP INDEX io_k");
    try run("DROP TABLE io");
    try run("CREATE TABLE iop (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE iop1 PARTITION OF iop FOR VALUES FROM (0) TO (9)");
    try run("CREATE INDEX iop_i ON iop (a) WITH (fillfactor = 70)");
    try expect("SELECT relname, reloptions::text FROM pg_class WHERE relname IN ('iop_i', 'iop1_a_idx') ORDER BY 1", "iop1_a_idx|{fillfactor=70};iop_i|{fillfactor=70}");
    try run("DROP TABLE iop");
}

/// ALTER INDEX ... SET STATISTICS and ANALYZE of index expressions; what a
/// REINDEX may not do to itself; TOAST relations of the catalogs.
fn indexState() !void {
    try run("CREATE TABLE ix (c1 int, c2 boolean)");
    try run("INSERT INTO ix VALUES (1369652450, false), (414515746, true), (897778963, false)");
    try run("CREATE UNIQUE INDEX ix_expr ON ix ((c1::text COLLATE \"C\"))");
    try run("CREATE UNIQUE INDEX ix_pred ON ix (c1) WHERE (c1::text > 500000000::text COLLATE \"C\")");
    try run("ALTER INDEX ix_expr ALTER COLUMN 1 SET STATISTICS 100");
    const targets = "SELECT attrelid::regclass::text, attnum, attstattarget FROM pg_attribute WHERE attrelid IN ('ix_expr'::regclass, 'ix_pred'::regclass) ORDER BY 1, 2";
    try expect(targets, "ix_expr|1|100;ix_pred|1|NULL");
    try run("ANALYZE ix");
    try run("REINDEX TABLE CONCURRENTLY ix");
    try sameState(&.{targets});
    try expect(targets, "ix_expr|1|100;ix_pred|1|NULL");
    try run("ALTER INDEX ix_expr ALTER COLUMN 1 SET STATISTICS -1");
    try expect(targets, "ix_expr|1|NULL;ix_pred|1|NULL");
    try run("DROP TABLE ix");
    try sameState(&.{"SELECT count(*) FROM pg_class WHERE relname LIKE 'ix%'"});

    try run("CREATE TABLE rd (i int)");
    try run("INSERT INTO rd VALUES (1), (2)");
    try run("CREATE FUNCTION rd_f() RETURNS void AS $$ BEGIN DROP INDEX IF EXISTS public.rd2; END $$ LANGUAGE plpgsql");
    try run("CREATE FUNCTION rd_im(i int) RETURNS int AS $$ BEGIN PERFORM public.rd_f(); RETURN i; END $$ LANGUAGE plpgsql IMMUTABLE");
    try run("CREATE INDEX rd1 ON rd (rd_im(i))");
    try run("CREATE INDEX rd2 ON rd (i)");
    try refuses("REINDEX TABLE CONCURRENTLY rd", error.ObjectInUse, "cannot DROP INDEX \"rd2\" because it is being used by active queries in this session", "");
    // The functions were compiled when they were created, under the session's
    // search_path (fn_signature): REINDEX's restricted one does not show.
    try same(db.errorReport(error.ObjectInUse).?.text(.context), "SQL statement \"DROP INDEX IF EXISTS public.rd2\"\nPL/pgSQL function rd_f() line 1 at SQL statement\nSQL statement \"SELECT public.rd_f()\"\nPL/pgSQL function rd_im(integer) line 1 at PERFORM");
    try run("REINDEX INDEX CONCURRENTLY rd2");
    try run("REINDEX INDEX CONCURRENTLY rd1");
    try refuses("REINDEX INDEX CONCURRENTLY rd2", error.TableNotFound, "relation \"rd2\" does not exist", "");
    try run("DROP TABLE rd");
    try run("DROP FUNCTION rd_im(int), rd_f()");
    // A setting an index function changes for good leaves the session's own
    // search_path, not the restricted one, behind.
    try run("CREATE TABLE rs (i int)");
    try run("INSERT INTO rs VALUES (1)");
    try run("CREATE FUNCTION rs_f(i int) RETURNS int AS $$ BEGIN PERFORM set_config('rs.seen', 'yes', false); RETURN i; END $$ LANGUAGE plpgsql IMMUTABLE");
    try run("CREATE INDEX rs1 ON rs (rs_f(i))");
    try expect("SELECT current_setting('search_path'), current_setting('rs.seen')", "\"$user\", public|yes");
    try run("DROP TABLE rs");
    try run("DROP FUNCTION rs_f(int)");

    try refuses("REINDEX TABLE CONCURRENTLY pg_toast.pg_toast_1262", error.UnsupportedStatement, "cannot reindex system catalogs concurrently", "");
    try refuses("REINDEX INDEX CONCURRENTLY pg_toast.pg_toast_1262_index", error.UnsupportedStatement, "cannot reindex system catalogs concurrently", "");
    try refuses("REINDEX INDEX pg_toast.pg_toast_1262", error.WrongObjectType, "\"pg_toast_1262\" is not an index", "");
    try refuses("UPDATE pg_toast.pg_toast_1213 SET chunk_id = 1", error.WrongObjectType, "cannot change TOAST relation \"pg_toast_1213\"", "");
    try run("REINDEX TABLE pg_toast.pg_toast_1262");
    try run("CREATE ROLE rider");
    try run("SET ROLE rider");
    try refuses("REINDEX TABLE pg_toast.pg_toast_1262", error.InsufficientPrivilege, "permission denied for schema pg_toast", "");
    try refuses("UPDATE pg_toast.pg_toast_1213 SET chunk_id = 1", error.InsufficientPrivilege, "permission denied for schema pg_toast", "");
    try run("RESET ROLE");
    try run("GRANT USAGE ON SCHEMA pg_toast TO rider");
    try run("SET ROLE rider");
    try refuses("REINDEX TABLE pg_toast.pg_toast_1262", error.InsufficientPrivilege, "permission denied for table pg_toast_1262", "");
    try refuses("REINDEX INDEX pg_toast.pg_toast_1262_index", error.InsufficientPrivilege, "permission denied for index pg_toast_1262_index", "");
    try refuses("UPDATE pg_toast.pg_toast_1213 SET chunk_id = 1", error.InsufficientPrivilege, "permission denied for table pg_toast_1213", "");
    try run("RESET ROLE");
    try run("REVOKE USAGE ON SCHEMA pg_toast FROM rider");
    try run("DROP ROLE rider");
}

pub fn main() !void {
    try db.bindValueMemory(&value_memory, &value_scratch, 1 << 16);
    try replica.bindValueMemory(&replica_memory, &replica_scratch, 1 << 16);
    try serverFiles();
    try replicationOrigins();
    try toasted();
    try routines();
    try supported();
    try describedSystem();
    try indexOptions();
    try reindexed();
    try indexState();
    std.debug.print("{{\"suite\":\"sql_server_internals\",\"pass\":true,\"assertions\":{d},\"records_replayed\":{d}}}\n", .{ assertions, records_applied });
}
