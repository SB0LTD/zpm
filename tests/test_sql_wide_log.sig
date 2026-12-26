//! Change records for schemas wider than a byte (16-bit table and column
//! numbers, definition format 10 and the wide row / ALTER ops).
//!
//! A narrow workload's records hash to the bytes the writer produced before
//! the wide formats existed (commit 0b1e6150), so narrow schemas keep their
//! format byte for byte. A wide configuration (300 columns, 260 tables)
//! then defines a 300-column table whose keys, indexes (INCLUDE columns and
//! expression keys), constraints, defaults and partition key sit past
//! column 255, writes, alters, sequences and triggers it there, creates 260
//! tables, and replays every record into a fresh database statement by
//! statement and as one combined record; rows and catalog must agree.
const std = @import("std");
const sql = @import("sql");
const pages = @import("page_region");

const Narrow = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 8, .work_rows = 64, .name_bytes = 16, .text_bytes = 64,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 1024, .routines = 4, .triggers = 4 });

var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("wide-log contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.WideLogContractFailed;
    }
}

// ----- narrow records stay byte-identical -----------------------------------

const narrow_workload = [_][]const u8{
    "CREATE SCHEMA s1",
    "CREATE TABLE p (id INT PRIMARY KEY, u INT UNIQUE, c INT CONSTRAINT c_pos CHECK (c > 0), n TEXT NOT NULL DEFAULT 'x')",
    "CREATE TABLE f (x INT CONSTRAINT f_fk REFERENCES p ON DELETE CASCADE, y INT REFERENCES p (u))",
    "CREATE INDEX p_ci ON p (c DESC) INCLUDE (n)",
    "CREATE INDEX p_expr ON p ((c + 1), u)",
    "CREATE TABLE pt (k INT, v TEXT) PARTITION BY RANGE (k)",
    "CREATE TABLE pt1 PARTITION OF pt FOR VALUES FROM (0) TO (10)",
    "CREATE SEQUENCE sq START 7 INCREMENT 3",
    "ALTER SEQUENCE sq OWNED BY p.c",
    "CREATE TABLE s1.ser (id SERIAL, g INT GENERATED ALWAYS AS IDENTITY)",
    "CREATE FUNCTION tf() RETURNS TRIGGER LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$",
    "CREATE TRIGGER tr BEFORE INSERT OR UPDATE OF c, n ON p FOR EACH ROW EXECUTE FUNCTION tf()",
    "INSERT INTO p VALUES (1, 10, 5, 'a'), (2, 20, 6, DEFAULT)",
    "UPDATE p SET c = 7 WHERE id = 2",
    "INSERT INTO f VALUES (1, 20)",
    "DELETE FROM f",
    "INSERT INTO s1.ser DEFAULT VALUES",
    "ALTER TABLE p ADD COLUMN extra INT DEFAULT 4",
    "ALTER TABLE p RENAME COLUMN extra TO more",
    "ALTER TABLE p ALTER COLUMN more TYPE BIGINT",
    "ALTER TABLE p DROP COLUMN more",
    "SELECT nextval('sq')",
    "INSERT INTO pt VALUES (3, 'z')",
    "TRUNCATE pt1",
    "DROP TABLE f",
};

/// Wyhash of every narrow record (each statement's, then the catalog
/// counters) as commit 0b1e6150 wrote them, with the partition layout of
/// round 2 (multi-column keys, kinds, hash bounds; flagged 0x80 so the
/// older single-key layout still decodes). Round 11: SERIAL / identity
/// sequences take their OIDs before their table's (PostgreSQL's order), so
/// s1.ser's records carry other OID values in the same bytes. Round 22:
/// p's ALTERs also log its row type's history (row_history), and a rewrite
/// its file number (relation_state); every other record is unchanged.
const narrow_hash: u64 = 0x2b886ba0e657f404;
const narrow_bytes: usize = 3125;

var narrow_primary: Narrow = .{};
var narrow_replica: Narrow = .{};
var narrow_scratch: Narrow.ReplayScratch = .{};
var narrow_result: Narrow.Result = .{};
var narrow_record: [16384]u8 = undefined;

fn narrowRecords() !void {
    var hasher = std.hash.Wyhash.init(0);
    var total: usize = 0;
    for (narrow_workload) |source| {
        var used: usize = 0;
        narrow_primary.executeChanges(source, &narrow_result, &narrow_record, &used, null, null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
            return err;
        };
        hasher.update(narrow_record[0..used]);
        total += used;
        if (used != 0) try narrow_replica.applyChangeRecord(narrow_record[0..used], &narrow_scratch);
    }
    var used: usize = 0;
    try narrow_primary.encodeCatalogCounters(&narrow_record, &used);
    hasher.update(narrow_record[0..used]);
    total += used;
    try narrow_replica.applyChangeRecord(narrow_record[0..used], &narrow_scratch);
    const hash = hasher.final();
    std.debug.print("narrow records: {d} bytes, hash 0x{x:0>16}\n", .{ total, hash });
    try check(total == narrow_bytes);
    try check(hash == narrow_hash);
}

// ----- wide schemas ----------------------------------------------------------

const wide_tables: usize = 260;
const wide_columns: usize = 300;
const Wide = sql.Database(.{ .tables = wide_tables, .columns = wide_columns, .rows_per_table = 4, .work_rows = 2048, .result_rows = 300, .name_bytes = 32, .text_bytes = 64,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 4096, .routines = 4, .triggers = 4, .table_indexes = 4, .table_constraints = 8,
    .expansion_bytes = 16384, .tx_writes = 2048 });

// The wide databases and results live in pages mapped at start (made
// ready by initFresh): as `.{}` globals their default images put over
// 2 GiB in .data, past the reach of the program's RIP-relative references
// (it faulted in _init), and in .bss they would end past it as well.
var wide_region: pages.Region = .{};
var wide_primary: *Wide = undefined;
const WideTable = @TypeOf(wide_primary.tables[0]);
const WideColumn = @TypeOf(wide_primary.tables[0].constraints[0].columns[0]);
/// Applies each statement's record as it commits.
var wide_replica: *Wide = undefined;
/// Replays the whole log afterwards.
var wide_fresh: *Wide = undefined;
var wide_scratch: Wide.ReplayScratch = .{};
var wide_result: *Wide.Result = undefined;
var probe_result: *Wide.Result = undefined;

fn mapWide() !void {
    const db_bytes = std.mem.alignForward(usize, @sizeOf(Wide), 1 << 12);
    const result_bytes = std.mem.alignForward(usize, @sizeOf(Wide.Result), 1 << 12);
    wide_region = try pages.reserve(3 * db_bytes + 2 * result_bytes);
    const base = wide_region.bytes.ptr;
    wide_primary = @ptrCast(@alignCast(base));
    wide_replica = @ptrCast(@alignCast(base + db_bytes));
    wide_fresh = @ptrCast(@alignCast(base + 2 * db_bytes));
    wide_result = @ptrCast(@alignCast(base + 3 * db_bytes));
    probe_result = @ptrCast(@alignCast(base + 3 * db_bytes + result_bytes));
    wide_primary.initFresh();
    wide_replica.initFresh();
    wide_fresh.initFresh();
    wide_result.initFresh();
    probe_result.initFresh();
}
var wide_record: [1 << 16]u8 = undefined;
/// Every statement's record: length u32 then the bytes.
var wide_log: [4 << 20]u8 = undefined;
var wide_log_used: usize = 0;
var wide_records: usize = 0;
var sql_text: [16384]u8 = undefined;

/// Runs a statement on the primary, logs its record and applies it to the
/// replica. Returns the record.
fn wide(source: []const u8) ![]const u8 {
    var used: usize = 0;
    wide_primary.executeChanges(source, wide_result, &wide_record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source[0..@min(source.len, 200)], @errorName(err) });
        return err;
    };
    if (used == 0) return wide_record[0..0];
    wide_replica.applyChangeRecord(wide_record[0..used], &wide_scratch) catch |err| {
        std.debug.print("replay of {s}: {s}\n", .{ source[0..@min(source.len, 200)], @errorName(err) });
        return err;
    };
    std.mem.writeInt(u32, wide_log[wide_log_used..][0..4], @intCast(used), .little);
    @memcpy(wide_log[wide_log_used + 4 ..][0..used], wide_record[0..used]);
    wide_log_used += 4 + used;
    wide_records += 1;
    return wide_record[0..used];
}

/// A statement the engine refuses with `expected`, changing nothing.
fn wideFails(source: []const u8, expected: anyerror) !void {
    var used: usize = 0;
    if (wide_primary.executeChanges(source, wide_result, &wide_record, &used, null, null)) |_| {
        std.debug.print("{s}: accepted\n", .{source});
        try check(false);
    } else |err| {
        if (err != expected) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(err == expected);
    }
}

/// The first op of a record and, for a definition, its format version.
fn firstOp(record: []const u8) u8 {
    return record[sql.change_records.header_size];
}

fn definitionVersion(record: []const u8) u16 {
    const at = sql.change_records.header_size + 5;
    const name_len = record[at];
    return std.mem.readInt(u16, record[at + 1 + name_len ..][0..2], .little);
}

const Shape = enum { w, pw, sx };

/// A 300-column CREATE TABLE whose interesting columns sit past 255.
fn wideTable(name: []const u8, shape: Shape) ![]const u8 {
    var at: usize = 0;
    at += (try std.fmt.bufPrint(sql_text[at..], "CREATE TABLE {s} (", .{name})).len;
    for (0..wide_columns) |column| {
        const sep = if (column == 0) "" else ", ";
        const kind = switch (shape) {
            .w => switch (column) {
                280 => " TEXT DEFAULT 'd'",
                285 => " INT GENERATED ALWAYS AS IDENTITY",
                286 => " SERIAL",
                287 => " INT DEFAULT 42",
                289 => " INT NOT NULL DEFAULT 0",
                else => " INT",
            },
            .pw => " INT",
            .sx => if (column == 270) " INT GENERATED BY DEFAULT AS IDENTITY" else " INT",
        };
        at += (try std.fmt.bufPrint(sql_text[at..], "{s}c{d}{s}", .{ sep, column, kind })).len;
    }
    const tail = switch (shape) {
        .w => ", PRIMARY KEY (c260, c0), UNIQUE (c270, c271), CHECK (c290 > 0))",
        .pw => ") PARTITION BY RANGE (c280)",
        .sx => ")",
    };
    at += (try std.fmt.bufPrint(sql_text[at..], "{s}", .{tail})).len;
    return sql_text[0..at];
}

fn wideWorkload() !void {
    _ = try wide("CREATE SCHEMA s1");
    // 300 columns, a composite key, UNIQUE and CHECK past column 255, an
    // identity and a serial sequence owned by columns 285 and 286.
    const create = try wide(try wideTable("w", .w));
    try check(firstOp(create) == 1 and definitionVersion(create) == 10);
    // A narrow table whose FOREIGN KEY references columns 270 and 271.
    const foreign = try wide("CREATE TABLE f (a INT, b INT, CONSTRAINT f_fk FOREIGN KEY (a, b) REFERENCES w (c270, c271))");
    try check(firstOp(foreign) == 1 and definitionVersion(foreign) == 10);
    _ = try wide("CREATE INDEX w_keys ON w (c299 DESC, c258) INCLUDE (c297, c298)");
    _ = try wide("CREATE INDEX w_expr ON w ((c290 + c291), c295)");
    _ = try wide(try wideTable("pw", .pw));
    _ = try wide("CREATE TABLE pw1 PARTITION OF pw FOR VALUES FROM (0) TO (100)");
    // A schema-scoped identity sequence owned by column 270 (op 30, op 21).
    _ = try wide(try wideTable("s1.sx", .sx));
    _ = try wide("CREATE SEQUENCE ws START 5");
    const owned = try wide("ALTER SEQUENCE ws OWNED BY w.c288");
    try check(firstOp(owned) == 31);
    // Statistics keep byte column numbers: refused past column 255.
    try wideFails("CREATE STATISTICS w_st ON c1, c260 FROM w", error.ProgramLimitExceeded);
    const insert = try wide("INSERT INTO w (c0, c260, c270, c271, c290, c299) VALUES (1, 2, 3, 4, 5, 6), (2, 2, 4, 4, 7, 8), (3, 3, 5, 5, 9, 10)");
    try check(firstOp(insert) == 26);
    const update = try wide("UPDATE w SET c299 = 60, c257 = 1 WHERE c0 = 1");
    try check(firstOp(update) == 27);
    _ = try wide("INSERT INTO f VALUES (3, 4)");
    _ = try wide("DELETE FROM w WHERE c0 = 2");
    _ = try wide("INSERT INTO pw (c0, c280, c299) VALUES (1, 50, 9)");
    _ = try wide("INSERT INTO s1.sx (c0, c299) VALUES (1, 2)");
    _ = try wide("SELECT nextval('ws')");
    // ALTER TABLE past column 255: drop (later sources shift; owned
    // sequence columns keep their positions), rename, add, retype.
    _ = try wide("ALTER TABLE w DROP COLUMN c293");
    _ = try wide("ALTER TABLE w RENAME COLUMN c298 TO z298");
    _ = try wide("ALTER TABLE w ADD COLUMN extra INT DEFAULT 7");
    const retype = try wide("ALTER TABLE w ALTER COLUMN c296 TYPE BIGINT");
    try check(firstOp(retype) == 105 and definitionVersion(retype) == 10);
    // UPDATE OF columns past 255 (created after the ALTERs: trigger column
    // lists are positions that ALTER TABLE does not remap yet).
    _ = try wide("CREATE FUNCTION tf() RETURNS TRIGGER LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$");
    _ = try wide("CREATE TRIGGER wt BEFORE UPDATE OF c257, c299 ON w FOR EACH ROW EXECUTE FUNCTION tf()");
    _ = try wide("UPDATE w SET extra = 8, c296 = 9000000000 WHERE c0 = 1");
    // Table slots past 255: fill the catalog to 260 tables.
    var created: usize = 5;
    while (created < wide_tables) : (created += 1) {
        _ = try wide(try std.fmt.bufPrint(&sql_text, "CREATE TABLE t{d} (k INT PRIMARY KEY, v TEXT)", .{created}));
    }
    try check(wide_primary.tableCount() == wide_tables);
    _ = try wide("INSERT INTO t259 VALUES (1, 'last'), (2, 'gone')");
    _ = try wide("UPDATE t259 SET v = 'kept' WHERE k = 1");
    _ = try wide("DELETE FROM t259 WHERE k = 2");
    _ = try wide("DROP TABLE t10");
    _ = try wide("CREATE TABLE t10 (k INT PRIMARY KEY, v TEXT)");
    _ = try wide("INSERT INTO t10 VALUES (10, 'again')");
    // More than 255 tables: the counters are op 29.
    var used: usize = 0;
    try wide_primary.encodeCatalogCounters(&wide_record, &used);
    try check(firstOp(wide_record[0..used]) == 29);
    try wide_replica.applyChangeRecord(wide_record[0..used], &wide_scratch);
    std.mem.writeInt(u32, wide_log[wide_log_used..][0..4], @intCast(used), .little);
    @memcpy(wide_log[wide_log_used + 4 ..][0..used], wide_record[0..used]);
    wide_log_used += 4 + used;
    wide_records += 1;
}

// ----- comparison ------------------------------------------------------------

var render_text: [1 << 18]u8 = undefined;
var left_text: [1 << 18]u8 = undefined;

fn render(result: *const Wide.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [Wide.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |index| {
        if (index != 0) {
            render_text[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                render_text[at] = '|';
                at += 1;
            }
            const cell = &result.row(index)[column];
            const text = if (cell.* == .null_value) "NULL" else try Wide.Io.format(cell, false, Wide.Result.default_session, &cell_buffer);
            if (text.len > render_text.len - at) return error.RenderCapacity;
            @memcpy(render_text[at..][0..text.len], text);
            at += text.len;
        }
    }
    return render_text[0..at];
}

fn rowsOf(db: *Wide, source: []const u8) ![]const u8 {
    db.execute(source, probe_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(probe_result);
}

/// The same answer on both databases.
fn sameQuery(a: *Wide, b: *Wide, source: []const u8) !void {
    const left = try rowsOf(a, source);
    @memcpy(left_text[0..left.len], left);
    const right = try rowsOf(b, source);
    const same = std.mem.eql(u8, left_text[0..left.len], right);
    if (!same) std.debug.print("{s}\n  left  {s}\n  right {s}\n", .{ source, left_text[0..@min(left.len, 400)], right[0..@min(right.len, 400)] });
    try check(same);
}

fn expectQuery(db: *Wide, source: []const u8, wanted: []const u8) !void {
    const got = try rowsOf(db, source);
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn committed(table: anytype) bool {
    return table.live and !table.pending_create and !table.pending_drop and table.dead_csn == 0;
}

fn sameSpec(a: anytype, b: @TypeOf(a)) bool {
    return a.type_oid == b.type_oid and a.increment == b.increment and a.min == b.min and a.max == b.max and a.start == b.start and a.cache == b.cache and a.cycle == b.cycle;
}

fn sameColumns(comptime T: type, a: []const T, b: []const T) bool {
    return std.mem.eql(T, a, b);
}

/// Every committed table, sequence and trigger agrees, field by field.
fn sameCatalog(a: *Wide, b: *Wide, values: bool) !void {
    var tables: usize = 0;
    for (&a.tables) |*left| {
        if (!committed(left)) continue;
        tables += 1;
        var found: ?*WideTable = null;
        for (&b.tables) |*right| if (committed(right) and right.oid == left.oid) {
            found = right;
        };
        const right = found orelse {
            std.debug.print("table {s} missing\n", .{left.name.slice()});
            return check(false);
        };
        try check(std.mem.eql(u8, left.name.slice(), right.name.slice()) and left.namespace == right.namespace and left.relkind == right.relkind);
        try check(left.column_count == right.column_count and left.primary_column == right.primary_column and left.next_rowid == right.next_rowid);
        try check(left.primary_constraint_oid == right.primary_constraint_oid and left.primary_index_oid == right.primary_index_oid);
        for (left.columns[0..left.column_count], right.columns[0..right.column_count]) |*x, *y| {
            try check(std.mem.eql(u8, x.name.slice(), y.name.slice()) and x.data_type == y.data_type and x.typmod == y.typmod and
                x.not_null == y.not_null and x.primary_key == y.primary_key and x.default_kind == y.default_kind and
                std.mem.eql(u8, x.expression.slice(), y.expression.slice()) and x.default_oid == y.default_oid);
        }
        try check(left.constraint_count == right.constraint_count);
        for (left.constraints[0..left.constraint_count], right.constraints[0..right.constraint_count]) |*x, *y| {
            try check(x.kind == y.kind and x.oid == y.oid and std.mem.eql(u8, x.name.slice(), y.name.slice()) and
                sameColumns(WideColumn, x.keyColumns(), y.keyColumns()) and x.ref_oid == y.ref_oid and
                sameColumns(WideColumn, x.refColumns(), y.refColumns()) and std.mem.eql(u8, x.expression.slice(), y.expression.slice()));
        }
        try check(left.index_count == right.index_count);
        for (left.indexes[0..left.index_count], right.indexes[0..right.index_count]) |*x, *y| {
            try check(x.oid == y.oid and std.mem.eql(u8, x.name.slice(), y.name.slice()) and x.unique == y.unique and
                sameColumns(WideColumn, x.keyColumns(), y.keyColumns()) and std.mem.eql(u8, x.options[0..x.key_count], y.options[0..y.key_count]) and
                sameColumns(WideColumn, x.includes[0..x.include_count], y.includes[0..y.include_count]) and
                std.mem.eql(u8, x.expressions.slice(), y.expressions.slice()) and std.mem.eql(u8, x.predicate.slice(), y.predicate.slice()));
        }
        try check(left.parent == right.parent and left.partition.strategy == right.partition.strategy and sameColumns(WideColumn, left.partition.keyColumns(), right.partition.keyColumns()) and
            left.partition.bound == right.partition.bound and left.partition.count == right.partition.count and
            std.mem.eql(u8, left.partition.data[0..left.partition.data_len], right.partition.data[0..right.partition.data_len]));
        try check(sameColumns(u32, left.depends[0..left.depend_count], right.depends[0..right.depend_count]));
    }
    var right_tables: usize = 0;
    for (&b.tables) |*right| right_tables += @intFromBool(committed(right));
    try check(tables == right_tables);
    var sequences: usize = 0;
    for (&a.seqs) |*left| {
        if (!committed(left)) continue;
        sequences += 1;
        var matched = false;
        for (&b.seqs) |*right| if (committed(right) and right.oid == left.oid) {
            matched = std.mem.eql(u8, left.name.slice(), right.name.slice()) and left.namespace == right.namespace and
                left.owner == right.owner and left.owner_column == right.owner_column and sameSpec(left.spec, right.spec) and
                (!values or (left.last_value == right.last_value and left.is_called == right.is_called));
        };
        try check(matched);
    }
    var right_sequences: usize = 0;
    for (&b.seqs) |*right| right_sequences += @intFromBool(committed(right));
    try check(sequences == right_sequences);
    var triggers: usize = 0;
    for (a.objects.triggers[0..a.objects.triggers_end]) |*left| {
        if (!left.live) continue;
        triggers += 1;
        var matched = false;
        for (b.objects.triggers[0..b.objects.triggers_end]) |*right| if (right.live and right.oid == left.oid) {
            matched = right.table_oid == left.table_oid and right.tgtype == left.tgtype and
                sameColumns(@TypeOf(left.columns[0]), left.columns[0..left.column_count], right.columns[0..right.column_count]);
        };
        try check(matched);
    }
    _ = &triggers;
}

/// Rows of every table and catalog rows over columns past 255.
fn sameRows(a: *Wide, b: *Wide) !void {
    var query: [128]u8 = undefined;
    for ([_][]const u8{ "w", "f", "pw", "pw1", "s1.sx" }) |name| {
        try sameQuery(a, b, try std.fmt.bufPrint(&query, "SELECT * FROM {s} ORDER BY 1", .{name}));
    }
    for (5..wide_tables) |table| try sameQuery(a, b, try std.fmt.bufPrint(&query, "SELECT * FROM t{d} ORDER BY 1", .{table}));
    for ([_][]const u8{
        "SELECT conname, contype, conkey, confkey FROM pg_constraint WHERE conrelid IN ('w'::regclass, 'f'::regclass) ORDER BY conname",
        "SELECT indexrelid::regclass, indkey, indnkeyatts FROM pg_index WHERE indrelid = 'w'::regclass ORDER BY 1",
        "SELECT attname, attnum, atttypid FROM pg_attribute WHERE attrelid = 'w'::regclass AND attnum > 250 ORDER BY attnum",
        "SELECT trigger_name, event_object_column FROM information_schema.triggered_update_columns ORDER BY 1, 2",
        "SELECT pg_get_partkeydef('pw'::regclass)",
        "SELECT seqrelid::regclass, refobjsubid FROM pg_sequence s JOIN pg_depend d ON d.objid = s.seqrelid AND d.refobjsubid > 0 ORDER BY 1",
        "SELECT count(*) FROM pg_class WHERE relkind = 'r'",
    }) |source| try sameQuery(a, b, source);
}

fn replayLog(target: *Wide) !void {
    var at: usize = 0;
    var records: usize = 0;
    while (at < wide_log_used) {
        const length = std.mem.readInt(u32, wide_log[at..][0..4], .little);
        try target.applyChangeRecord(wide_log[at + 4 ..][0..length], &wide_scratch);
        at += 4 + length;
        records += 1;
    }
    try check(records == wide_records);
}

/// Prepared-transaction envelopes carry 300-cell images (ops 27 / 28).
fn widePrepared() !void {
    _ = try wide("INSERT INTO w (c0, c260, c270, c271, c290) VALUES (4, 4, 6, 6, 1)");
    const slot = try wide_primary.begin();
    try wide_primary.statement(slot, "UPDATE w SET c299 = 61 WHERE c0 = 1", wide_result, .{});
    try wide_primary.statement(slot, "DELETE FROM w WHERE c0 = 4", wide_result, .{});
    const payload = try wide_primary.prepareTransactionPayload(slot, try Wide.PreparedWal.Gid.init("wide"), 1, 0, &wide_record);
    const decoded = try Wide.PreparedWal.decode(payload);
    const changes = decoded.prepare.changes;
    try check(try sql.change_records.opCount(changes) == 2);
    const first = firstOp(changes);
    try check(first == 27 or first == 28);
    try wide_replica.validatePrepared(decoded.prepare);
}

fn wideSchemas() !void {
    try wideWorkload();
    try sameCatalog(wide_primary, wide_replica, false);
    try sameRows(wide_primary, wide_replica);
    try expectQuery(wide_replica, "SELECT c0, c257, c260, c296, z298, c299, extra, c280, c285, c286, c287 FROM w ORDER BY c0", "1|1|2|9000000000|NULL|60|8|d|1|1|42;3|NULL|3|NULL|NULL|10|7|d|3|3|42");
    try expectQuery(wide_replica, "SELECT event_object_column FROM information_schema.triggered_update_columns WHERE trigger_name = 'wt' ORDER BY 1", "c257;c299");
    try expectQuery(wide_replica, "SELECT pg_get_partkeydef('pw'::regclass)", "RANGE (c280)");
    // The whole log replays into a fresh database.
    try replayLog(wide_fresh);
    try sameCatalog(wide_primary, wide_fresh, false);
    try sameCatalog(wide_replica, wide_fresh, true);
    try sameRows(wide_primary, wide_fresh);
    // Fail closed: an unknown definition version, a prepared-only op in a
    // change record, and a 300-column definition in an 8-column database.
    const create_at = blk: {
        var at: usize = 0;
        var index: usize = 0;
        while (index < 1) : (index += 1) at += 4 + std.mem.readInt(u32, wide_log[at..][0..4], .little);
        break :blk at;
    };
    const create_len = std.mem.readInt(u32, wide_log[create_at..][0..4], .little);
    var copy: [1 << 16]u8 = undefined;
    @memcpy(copy[0..create_len], wide_log[create_at + 4 ..][0..create_len]);
    try check(firstOp(copy[0..create_len]) == 1 and definitionVersion(copy[0..create_len]) == 10);
    if (narrow_replica.applyChangeRecord(copy[0..create_len], &narrow_scratch)) |_| try check(false) else |err| try check(err == error.ChangeRecordConflict);
    const version_at = sql.change_records.header_size + 6 + copy[sql.change_records.header_size + 5];
    copy[version_at] = 12; // one past inheritance_format_version (11)
    var scratch_db: *Wide = wide_fresh;
    const tables_before = scratch_db.tableCount();
    if (scratch_db.applyChangeRecord(copy[0..create_len], &wide_scratch)) |_| try check(false) else |err| try check(err == error.UnsupportedLogVersion);
    try check(scratch_db.tableCount() == tables_before);
    const delete = try wide("DELETE FROM t259 WHERE k = 1");
    @memcpy(copy[0..delete.len], delete);
    try check(firstOp(copy[0..delete.len]) == 5);
    copy[sql.change_records.header_size] = 28;
    if (wide_fresh.applyChangeRecord(copy[0..delete.len], &wide_scratch)) |_| try check(false) else |err| try check(err == error.UnsupportedLogVersion);
    try widePrepared();
}

/// A 300-column CREATE TABLE parses and binds on the stack.
const stack_bytes: usize = 256 << 20;

fn run() !void {
    try narrowRecords();
    try wideSchemas();
}

fn runOn(outcome: *anyerror!void) void {
    mapWide() catch |err| {
        outcome.* = err;
        return;
    };
    outcome.* = run();
}

pub fn main(init: std.process.Init) !void {
    var outcome: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, runOn, .{&outcome});
    thread.join();
    try outcome;
    var buffer: [256]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-wide-log\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
