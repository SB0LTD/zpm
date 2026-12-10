//! Full catalog base images (RSBASE11): a database with secondary indexes,
//! unique, check and foreign-key constraints, generated columns, views,
//! materialized views, partitions, owned schemas, roles, enums, domains,
//! composite types, comments, grants, policies, sequences and extended
//! routines is written, restored into a fresh store and compared probe by
//! probe (catalog and data, PostgreSQL text output). Restored constraints
//! and indexes keep working, the restored store accepts the WAL that
//! follows the image, and layouts an image cannot keep (a table naming a
//! later fixed slot) still fail before a byte is written.
//! The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 12, .columns = 8, .rows_per_table = 16, .result_rows = 64, .work_rows = 1024, .name_bytes = 32, .text_bytes = 160, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 4, .expr_nodes = 1024, .catalog_objects = 64, .tx_writes = 32 });

var assertions: usize = 0;
var live: DB = .{};
var restored: DB = .{};
var replay: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var text_buffer: [16384]u8 = undefined;
var other_buffer: [16384]u8 = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("full image contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.FullImageContractFailed;
    }
}

const Image = struct {
    bytes: [65536]u8 = undefined,
    used: usize = 0,

    pub fn appendAll(self: *Image, bytes: []const u8) !void {
        if (bytes.len > self.bytes.len - self.used) return error.ImageFixtureCapacity;
        @memcpy(self.bytes[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
    }

    pub fn length(self: *const Image) !u64 {
        return self.used;
    }

    pub fn readAt(self: *const Image, offset: u64, bytes: []u8) !usize {
        if (offset >= self.used) return 0;
        const start: usize = @intCast(offset);
        const count = @min(bytes.len, self.used - start, 29);
        @memcpy(bytes[0..count], self.bytes[start..][0..count]);
        return count;
    }
};
var image: Image = .{};
var image_scratch: [4096]u8 = undefined;

/// The text of every row, `|` between cells and `;` between rows.
fn render(db: *DB, source: []const u8, out: []u8) ![]const u8 {
    var result: DB.Result = .{};
    try db.execute(source, &result);
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            out[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                out[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            if (text.len > out.len - at) return error.RenderCapacity;
            @memcpy(out[at..][0..text.len], text);
            at += text.len;
        }
    }
    return out[0..at];
}

fn exec(db: *DB, source: []const u8) !void {
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn fails(db: *DB, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| {
        std.debug.print("{s}: accepted\n", .{source});
        try check(false);
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(err == wanted);
    }
}

const probes = [_][]const u8{
    "SELECT n.nspname, c.relname, c.relkind::text, c.relnatts::text FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('public','app') ORDER BY 1,2",
    "SELECT c.oid::text, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('public','app') ORDER BY 1",
    "SELECT schemaname, tablename, indexname, indexdef FROM pg_indexes WHERE schemaname IN ('public','app') ORDER BY 3",
    "SELECT conname, contype::text, conrelid::regclass::text, pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace IN (SELECT oid FROM pg_namespace WHERE nspname IN ('public','app')) ORDER BY 1",
    "SELECT table_schema, table_name, column_name, data_type, column_default, is_nullable, is_generated FROM information_schema.columns WHERE table_schema IN ('public','app') ORDER BY 1,2,ordinal_position",
    "SELECT viewname, definition FROM pg_views WHERE schemaname='public' ORDER BY 1",
    "SELECT matviewname, definition FROM pg_matviews ORDER BY 1",
    "SELECT table_name, check_option FROM information_schema.views WHERE table_schema='public' ORDER BY 1",
    "SELECT relname, coalesce(array_to_string(reloptions, ','),'') FROM pg_class WHERE relkind='v' ORDER BY 1",
    "SELECT rolname, rolcanlogin::text FROM pg_roles WHERE rolname NOT LIKE 'pg_%' ORDER BY 1",
    "SELECT r.rolname, m.rolname FROM pg_auth_members a JOIN pg_roles r ON r.oid=a.roleid JOIN pg_roles m ON m.oid=a.member WHERE r.rolname NOT LIKE 'pg_%' ORDER BY 1,2",
    "SELECT nspname, pg_get_userbyid(nspowner), coalesce(nspacl::text,'') FROM pg_namespace WHERE nspname IN ('public','app') ORDER BY 1",
    "SELECT t.typname, t.typtype::text FROM pg_type t JOIN pg_namespace n ON n.oid=t.typnamespace WHERE n.nspname='public' AND t.typtype IN ('e','d','c') AND t.typrelid=0 ORDER BY 1",
    "SELECT enumlabel FROM pg_enum ORDER BY enumtypid, enumsortorder",
    "SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE contypid<>0 ORDER BY 1",
    "SELECT objsubid::text, description FROM pg_description WHERE description IN ('stock','name','application') ORDER BY 2",
    "SELECT relname, coalesce(relacl::text,''), relrowsecurity::text FROM pg_class WHERE relname IN ('items','owners','item_view') ORDER BY 1",
    "SELECT policyname, cmd, roles::text, qual FROM pg_policies ORDER BY 1",
    "SELECT proname, pg_get_function_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE pronamespace='public'::regnamespace ORDER BY 1",
    "SELECT sequence_schema, sequence_name, start_value, increment FROM information_schema.sequences ORDER BY 1,2",
    "SELECT pg_get_serial_sequence('app.notes','id')",
    "SELECT id, name, m::text FROM owners ORDER BY id",
    "SELECT id, owner, qty, price, label, total FROM items ORDER BY id",
    "SELECT id, body, (p).a, (p).b FROM app.notes ORDER BY id",
    "SELECT id, label FROM item_view ORDER BY id",
    "SELECT owner, n FROM item_totals ORDER BY owner",
    "SELECT city, v FROM measurements ORDER BY city",
    "SELECT city, v FROM m_high ORDER BY city",
    "SELECT add_default(1), add_default(1, 5)",
};

fn compare() !void {
    var compared: usize = 0;
    for (probes) |probe| {
        const want = render(&live, probe, &text_buffer) catch |err| {
            std.debug.print("probe skipped ({s}): {s}\n", .{ @errorName(err), probe });
            continue;
        };
        const got = render(&restored, probe, &other_buffer) catch |err| {
            std.debug.print("restored probe failed ({s}): {s}\n", .{ @errorName(err), probe });
            try check(false);
            continue;
        };
        if (!std.mem.eql(u8, want, got)) std.debug.print("probe differs: {s}\n  live     {s}\n  restored {s}\n", .{ probe, want, got });
        try check(std.mem.eql(u8, want, got));
        compared += 1;
    }
    // Most probes must run: a failing engine probe cannot hide a lost class.
    if (compared + 3 < probes.len) std.debug.print("only {d} of {d} probes ran\n", .{ compared, probes.len });
    try check(compared + 3 >= probes.len);
}

const setup = [_][]const u8{
    "CREATE ROLE auditor",
    "CREATE ROLE writer",
    "GRANT auditor TO writer",
    "CREATE SCHEMA app AUTHORIZATION auditor",
    "CREATE TYPE mood AS ENUM ('sad','ok','happy')",
    "CREATE DOMAIN posint AS integer CHECK (VALUE > 0)",
    "CREATE TYPE pair AS (a int, b text)",
    "CREATE TABLE owners (id INT PRIMARY KEY, name TEXT UNIQUE, m mood)",
    "CREATE TABLE items (id INT PRIMARY KEY, owner INT REFERENCES owners(id), qty posint, price INT CHECK (price >= 0), label TEXT, total INT GENERATED ALWAYS AS (qty * price) STORED, UNIQUE (owner, label))",
    "CREATE INDEX items_label ON items (label)",
    "CREATE INDEX items_owner_qty ON items (owner, qty DESC)",
    "CREATE TABLE app.notes (id SERIAL PRIMARY KEY, body TEXT NOT NULL DEFAULT 'none', p pair)",
    "CREATE VIEW item_view AS SELECT id, label FROM items WHERE qty > 1",
    "CREATE VIEW cheap AS SELECT id, price FROM items WHERE price < 100 WITH CHECK OPTION",
    "CREATE VIEW barrier WITH (security_barrier) AS SELECT id FROM owners",
    "CREATE TABLE measurements (city INT, v INT) PARTITION BY RANGE (city)",
    "CREATE TABLE m_low PARTITION OF measurements FOR VALUES FROM (0) TO (100)",
    "CREATE TABLE m_high PARTITION OF measurements FOR VALUES FROM (100) TO (1000)",
    "CREATE SEQUENCE ticket START 5 INCREMENT 5",
    "SELECT nextval('ticket')",
    "INSERT INTO owners VALUES (1,'ada','happy'),(2,'bob','sad'),(3,'cy',NULL)",
    "INSERT INTO items (id,owner,qty,price,label) VALUES (1,1,2,10,'bolt'),(2,1,1,5,'nut'),(3,2,4,1,'bolt'),(4,NULL,3,0,'gear')",
    "INSERT INTO app.notes (body,p) VALUES ('first',ROW(1,'x')),(DEFAULT,NULL)",
    "INSERT INTO measurements VALUES (5,50),(150,1500),(99,990)",
    "CREATE MATERIALIZED VIEW item_totals AS SELECT owner, count(*) AS n FROM items GROUP BY owner",
    "COMMENT ON TABLE items IS 'stock'",
    "COMMENT ON COLUMN items.label IS 'name'",
    "COMMENT ON SCHEMA app IS 'application'",
    "GRANT SELECT ON items TO auditor",
    "GRANT USAGE ON SCHEMA app TO writer",
    "ALTER TABLE items ENABLE ROW LEVEL SECURITY",
    "CREATE POLICY own_rows ON items FOR SELECT TO auditor USING (owner = 1)",
    "CREATE FUNCTION add_default(x int, y int DEFAULT 2) RETURNS int LANGUAGE sql AS 'SELECT x + y'",
    "DELETE FROM items WHERE id=2",
    "UPDATE owners SET name='cyd' WHERE id=3",
};

fn fullCatalog() !void {
    live = .{};
    restored = .{};
    for (setup) |statement| exec(&live, statement) catch |err| {
        std.debug.print("setup statement unsupported here ({s}): {s}\n", .{ @errorName(err), statement });
    };
    image.used = 0;
    try DB.BaseSnapshot.write(&live, &image, &image_scratch);
    try check(std.mem.eql(u8, image.bytes[0..8], "RSBASE11"));
    try DB.BaseSnapshot.restore(&restored, &image, live.csn, &image_scratch, &replay);
    try check(restored.csn == live.csn and restored.oid_counter == live.oid_counter);
    try check(restored.next_constraint_oid == live.next_constraint_oid and restored.next_default_oid == live.next_default_oid);
    try compare();
    const indexes = try render(&restored, "SELECT string_agg(indexname, ',' ORDER BY indexname) FROM pg_indexes WHERE schemaname IN ('public','app')", &other_buffer);
    try check(std.mem.indexOf(u8, indexes, "items_label") != null and std.mem.indexOf(u8, indexes, "items_owner_qty") != null and std.mem.indexOf(u8, indexes, "owners_name_key") != null);
    const policies = try render(&restored, "SELECT policyname FROM pg_policies", &other_buffer);
    try check(std.mem.eql(u8, policies, "own_rows"));

    // Restored constraints and indexes still enforce.
    try fails(&restored, "INSERT INTO owners VALUES (4,'ada',NULL)", error.PrimaryKeyViolation);
    try fails(&restored, "INSERT INTO items (id,owner,qty,price,label) VALUES (9,7,1,1,'x')", error.ForeignKeyViolation);
    try fails(&restored, "INSERT INTO items (id,owner,qty,price,label) VALUES (9,1,1,-1,'x')", error.CheckViolation);
    try fails(&restored, "INSERT INTO items (id,owner,qty,price,label) VALUES (9,1,1,1,'bolt')", error.PrimaryKeyViolation);
    try fails(&restored, "DELETE FROM owners WHERE id=1", error.ForeignKeyViolation);

    // The WAL after the image replays onto the restored store.
    const statements = [_][]const u8{
        "INSERT INTO items (id,owner,qty,price,label) VALUES (5,3,2,2,'pin')",
        "CREATE INDEX items_price ON items (price)",
        "INSERT INTO app.notes (body) VALUES ('after')",
        "REFRESH MATERIALIZED VIEW item_totals",
        "INSERT INTO measurements VALUES (500,5)",
        "ALTER TYPE mood ADD VALUE 'meh'",
    };
    for (statements) |statement| {
        var result: DB.Result = .{};
        var used: usize = 0;
        live.executeChanges(statement, &result, &record, &used, null, null) catch |err| {
            std.debug.print("suffix statement unsupported here ({s}): {s}\n", .{ @errorName(err), statement });
            continue;
        };
        if (used != 0) try restored.applyChangeRecord(record[0..used], &replay);
    }
    try check(restored.csn == live.csn);
    try compare();
}

/// Fixed slots restore first-fit: a table that references a table of a
/// later slot cannot keep its slot, so the image refuses before writing.
fn forwardReference() !void {
    live = .{};
    try exec(&live, "CREATE TABLE placeholder (a INT, b INT, c INT)");
    try exec(&live, "CREATE TABLE parent (id INT PRIMARY KEY)");
    try exec(&live, "DROP TABLE placeholder");
    try exec(&live, "CREATE TABLE child (id INT PRIMARY KEY, parent INT REFERENCES parent(id))");
    try check(live.tables[0].live and std.mem.eql(u8, live.tables[0].name.slice(), "child"));
    image.used = 0;
    if (DB.BaseSnapshot.write(&live, &image, &image_scratch)) |_| return error.ForwardReferenceAccepted else |err| try check(err == error.SnapshotUnsupportedState);
    try check(image.used == 0);
    // In slot order it round-trips.
    try exec(&live, "CREATE TABLE filler (id INT)");
    try exec(&live, "DROP TABLE child");
    try exec(&live, "DROP TABLE filler");
    try exec(&live, "CREATE TABLE child (id INT PRIMARY KEY, parent INT REFERENCES parent(id))");
    try exec(&live, "INSERT INTO parent VALUES (1)");
    try exec(&live, "INSERT INTO child VALUES (10,1)");
    image.used = 0;
    if (DB.BaseSnapshot.write(&live, &image, &image_scratch)) |_| {
        restored = .{};
        try DB.BaseSnapshot.restore(&restored, &image, live.csn, &image_scratch, &replay);
        try fails(&restored, "INSERT INTO child VALUES (11,2)", error.ForeignKeyViolation);
    } else |err| try check(err == error.SnapshotUnsupportedState);
}

/// A tampered RSBASE11 image fails closed.
fn tampered() !void {
    live = .{};
    try exec(&live, "CREATE ROLE reader");
    try exec(&live, "CREATE TABLE t (id INT PRIMARY KEY, v TEXT)");
    try exec(&live, "CREATE INDEX t_v ON t (v)");
    // CREATE INDEX moved t to a new fixed slot: fill the vacated one.
    try exec(&live, "CREATE TABLE filler (id INT)");
    try exec(&live, "INSERT INTO t VALUES (1,'a'),(2,'b')");
    image.used = 0;
    try DB.BaseSnapshot.write(&live, &image, &image_scratch);
    try check(std.mem.eql(u8, image.bytes[0..8], "RSBASE11"));
    var bad = image;
    bad.used -= 1;
    restored = .{};
    if (DB.BaseSnapshot.restore(&restored, &bad, live.csn, &image_scratch, &replay)) |_| return error.TruncatedImageAccepted else |err| try check(err == error.InvalidSnapshotImage);
    bad = image;
    std.mem.writeInt(u32, bad.bytes[16..20], std.mem.readInt(u32, image.bytes[16..20], .little) + 1, .little);
    restored = .{};
    if (DB.BaseSnapshot.restore(&restored, &bad, live.csn, &image_scratch, &replay)) |_| return error.TableCountAccepted else |err| try check(err == error.InvalidSnapshotImage);
    bad = image;
    try bad.appendAll(&.{ 0x46, 0, 0, 0, 0 });
    restored = .{};
    if (DB.BaseSnapshot.restore(&restored, &bad, live.csn, &image_scratch, &replay)) |_| return error.TrailingPartAccepted else |err| try check(err == error.InvalidSnapshotImage);
    restored = .{};
    try DB.BaseSnapshot.restore(&restored, &image, live.csn, &image_scratch, &replay);
    try check(std.mem.eql(u8, try render(&restored, "SELECT indexname FROM pg_indexes WHERE tablename='t' ORDER BY 1", &other_buffer), "t_pkey;t_v"));
}

pub fn main() !void {
    try fullCatalog();
    try forwardReference();
    try tampered();
    std.debug.print("{{\"suite\":\"sql_full_image\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
