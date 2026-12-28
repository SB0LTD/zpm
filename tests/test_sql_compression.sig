//! Column compression contracts (docs/SQL_COMPRESSION.md): the LZ4 block
//! and pglz codecs (vectors worked out from the public format descriptions,
//! round trips, truncated and damaged input never read or written past its
//! end), and compressed columns end to end: the COMPRESSION clauses and
//! what the catalog says of them, values stored compressed and read back in
//! projections, predicates, joins, updates, triggers, indexes and COPY-like
//! copies, the change log, a base image, and a column without a method,
//! which is never compressed. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");
const codec = sql.compression;

const config: sql.Config = .{ .tables = 10, .columns = 6, .rows_per_table = 128, .text_bytes = 32, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .result_rows = 128, .work_rows = 512, .expr_nodes = 1024, .tx_writes = 256 };
const DB = sql.Database(config);

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var restored: DB = .{};
var scratch: DB.ReplayScratch = .{};
var result: DB.Result = .{};
var heap_bytes: [8 << 20]u8 align(16) = undefined;
var value_scratch: [1 << 20]u8 align(16) = undefined;
var replica_heap: [8 << 20]u8 align(16) = undefined;
var replica_scratch: [1 << 20]u8 align(16) = undefined;
var restored_heap: [8 << 20]u8 align(16) = undefined;
var restored_scratch: [1 << 20]u8 align(16) = undefined;
var result_values: [4 << 20]u8 = undefined;
var record: [4 << 20]u8 = undefined;
var statement: [1 << 20]u8 = undefined;
var rendered: [1 << 20]u8 = undefined;
var packed_bytes: [1 << 18]u8 = undefined;
var unpacked_bytes: [1 << 17]u8 = undefined;
var raw_bytes: [1 << 16]u8 = undefined;

fn check(ok: bool, src: std.builtin.SourceLocation) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("compression contract failed at assertion {d} (line {d})\n", .{ assertions, src.line });
        return error.CompressionContractFailed;
    }
}

fn expectError(expected: anyerror, actual: anytype, src: std.builtin.SourceLocation) !void {
    if (actual) |_| {
        std.debug.print("expected {s}, got success (line {d})\n", .{ @errorName(expected), src.line });
        return error.CompressionContractFailed;
    } else |err| {
        if (err != expected) std.debug.print("expected {s}, got {s} (line {d})\n", .{ @errorName(expected), @errorName(err), src.line });
        try check(err == expected, src);
    }
}

// ---- codecs ---------------------------------------------------------------

fn vectors() !void {
    var out: [64]u8 = undefined;
    // LZ4: a block of literals only.
    try codec.lz4Decompress("\x50hello", out[0..5]);
    try check(std.mem.eql(u8, out[0..5], "hello"), @src());
    // One literal, a match of 24 one byte back, the last five literals.
    const lz4_run = "\x1fa\x01\x00\x05\x50aaaaa";
    try codec.lz4Decompress(lz4_run, out[0..30]);
    try check(std.mem.allEqual(u8, out[0..30], 'a'), @src());
    const lz4_len = codec.lz4Compress(out[0..30], &packed_bytes) orelse return error.CompressionContractFailed;
    try check(std.mem.eql(u8, packed_bytes[0..lz4_len], lz4_run), @src());
    // pglz: a literal, then a match of 29 one byte back (a third byte).
    const pglz_run = "\x02a\x0f\x01\x0b";
    try codec.pglzDecompress(pglz_run, out[0..30]);
    try check(std.mem.allEqual(u8, out[0..30], 'a'), @src());
    const pglz_len = codec.pglzCompress(out[0..30], &packed_bytes) orelse return error.CompressionContractFailed;
    try check(std.mem.eql(u8, packed_bytes[0..pglz_len], pglz_run), @src());
    // pglz: "abcabcabc" is three literals and a match of six.
    try codec.pglzDecompress("\x08abc\x03\x03", out[0..9]);
    try check(std.mem.eql(u8, out[0..9], "abcabcabc"), @src());
    // Offsets before the start, a zero offset, a wrong length.
    try expectError(error.CorruptCompressedData, codec.lz4Decompress("\x10a\x02\x00\x50aaaaa", out[0..10]), @src());
    try expectError(error.CorruptCompressedData, codec.lz4Decompress("\x10a\x00\x00\x50aaaaa", out[0..10]), @src());
    try expectError(error.CorruptCompressedData, codec.lz4Decompress("\x50hello", out[0..6]), @src());
    try expectError(error.CorruptCompressedData, codec.lz4Decompress("", out[0..1]), @src());
    try expectError(error.CorruptCompressedData, codec.pglzDecompress("\x02a\x00\x02", out[0..4]), @src());
    try expectError(error.CorruptCompressedData, codec.pglzDecompress("\x02a\x00\x00", out[0..4]), @src());
    try expectError(error.CorruptCompressedData, codec.pglzDecompress("\x00a", out[0..2]), @src());
    try expectError(error.CorruptCompressedData, codec.header("\x01\x00"), @src());
}

/// Test data: runs, words, a period, or bytes without a pattern.
fn fill(random: std.Random, kind: usize, out: []u8) void {
    switch (kind) {
        0 => @memset(out, 'x'),
        1 => for (out) |*byte| {
            byte.* = "abcd"[random.uintLessThan(usize, 4)];
        },
        2 => for (out, 0..) |*byte, at| {
            byte.* = @truncate((at % 300) *% 7);
        },
        3 => random.bytes(out),
        else => {
            const words = [_][]const u8{ "select ", "value ", "compressed ", "column ", "of a table ", "0123456789 " };
            var at: usize = 0;
            while (at < out.len) {
                const word = words[random.uintLessThan(usize, words.len)];
                const len = @min(word.len, out.len - at);
                @memcpy(out[at..][0..len], word[0..len]);
                at += len;
            }
        },
    }
}

fn unpackMethod(method: codec.Method, source: []const u8, out: []u8) codec.Error!void {
    return if (method == .pglz) codec.pglzDecompress(source, out) else codec.lz4Decompress(source, out);
}

fn roundTrips() !void {
    var generator = std.Random.DefaultPrng.init(0x5B0_0052);
    const random = generator.random();
    for ([_]codec.Method{ .pglz, .lz4 }) |method| {
        for (0..400) |turn| {
            const len = if (turn < 80) turn else random.uintLessThan(usize, if (turn % 21 == 0) raw_bytes.len else 3000);
            const raw = raw_bytes[0..len];
            fill(random, turn % 5, raw);
            const size = (if (method == .pglz) codec.pglzCompress(raw, &packed_bytes) else codec.lz4Compress(raw, &packed_bytes)) orelse return error.CompressionContractFailed;
            // Guard bytes around the output stay as they are.
            @memset(unpacked_bytes[0 .. len + 32], 0xa5);
            if (len != 0 or method == .lz4) try unpackMethod(method, packed_bytes[0..size], unpacked_bytes[16..][0..len]);
            try check(std.mem.eql(u8, unpacked_bytes[16..][0..len], raw), @src());
            try check(std.mem.allEqual(u8, unpacked_bytes[0..16], 0xa5) and std.mem.allEqual(u8, unpacked_bytes[16 + len ..][0..16], 0xa5), @src());
            if (len == 0) continue;
            // Room for one byte less than it takes: no result, no overrun.
            const small = packed_bytes[size .. size + size];
            const again = if (method == .pglz) codec.pglzCompress(raw, small[0 .. size - 1]) else codec.lz4Compress(raw, small[0 .. size - 1]);
            try check(again == null, @src());
            // Cut anywhere, the data does not fill the value.
            const cut = random.uintLessThan(usize, size);
            try expectError(error.CorruptCompressedData, unpackMethod(method, packed_bytes[0..cut], unpacked_bytes[16..][0..len]), @src());
            // Damaged bytes: an error or some value, inside the buffer.
            for (0..4) |_| {
                const at = random.uintLessThan(usize, size);
                const kept = packed_bytes[at];
                packed_bytes[at] = random.int(u8);
                unpackMethod(method, packed_bytes[0..size], unpacked_bytes[16..][0..len]) catch {};
                packed_bytes[at] = kept;
                try check(std.mem.allEqual(u8, unpacked_bytes[0..16], 0xa5) and std.mem.allEqual(u8, unpacked_bytes[16 + len ..][0..16], 0xa5), @src());
            }
        }
        // Arbitrary bytes as compressed data.
        for (0..4000) |_| {
            const len = random.uintLessThan(usize, 64);
            const out = 1 + random.uintLessThan(usize, 200);
            random.bytes(packed_bytes[0..len]);
            @memset(unpacked_bytes[0 .. out + 32], 0xa5);
            unpackMethod(method, packed_bytes[0..len], unpacked_bytes[16..][0..out]) catch {};
            try check(std.mem.allEqual(u8, unpacked_bytes[0..16], 0xa5) and std.mem.allEqual(u8, unpacked_bytes[16 + out ..][0..16], 0xa5), @src());
        }
    }
    // The stored form: header, method, exact length.
    @memset(raw_bytes[0..1000], 'q');
    const size = codec.pack(.lz4, raw_bytes[0..1000], packed_bytes[0..codec.acceptable(1000)]) orelse return error.CompressionContractFailed;
    const head = try codec.header(packed_bytes[0..size]);
    try check(head.raw_len == 1000 and head.method == .lz4, @src());
    try expectError(error.CorruptCompressedData, codec.unpack(packed_bytes[0..size], unpacked_bytes[0..999]), @src());
    try check(codec.pack(.pglz, raw_bytes[0..31], &packed_bytes) == null, @src());
}

// ---- columns --------------------------------------------------------------

fn run(target: *DB, source: []const u8) !void {
    target.execute(source, &result) catch |err| {
        std.debug.print("statement failed with {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 200)] });
        return err;
    };
}

/// Executes on the primary with a change record and replays it.
fn logged(source: []const u8) !void {
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("logged statement failed with {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 200)] });
        return err;
    };
    if (used != 0) replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
        std.debug.print("replay failed with {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 200)] });
        return err;
    };
}

fn expectText(target: *DB, source: []const u8, expected: ?[]const u8, src: std.builtin.SourceLocation) !void {
    try run(target, source);
    try check(result.row_count == 1, src);
    const cell = &result.row(0)[0];
    const wanted = expected orelse return check(cell.* == .null_value, src);
    try check(cell.* != .null_value, src);
    const shown = try DB.Io.format(cell, false, &DB.Result.default_session.*, &rendered);
    if (!std.mem.eql(u8, shown, wanted)) std.debug.print("line {d}: {s}: got {s}\n", .{ src.line, source, shown[0..@min(shown.len, 100)] });
    try check(std.mem.eql(u8, shown, wanted), src);
}

fn onBoth(source: []const u8, expected: ?[]const u8, src: std.builtin.SourceLocation) !void {
    try expectText(&db, source, expected, src);
    try expectText(&replica, source, expected, src);
}

fn columns() !void {
    try logged("CREATE TABLE c (id INT PRIMARY KEY, body TEXT COMPRESSION pglz, note TEXT, data JSONB COMPRESSION lz4)");
    try onBoth("SELECT attcompression::text FROM pg_attribute WHERE attrelid = 'c'::regclass AND attname = 'body'", "p", @src());
    try onBoth("SELECT attcompression::text FROM pg_attribute WHERE attrelid = 'c'::regclass AND attname = 'data'", "l", @src());
    try onBoth("SELECT attcompression = '' FROM pg_attribute WHERE attrelid = 'c'::regclass AND attname = 'note'", "t", @src());
    try logged("INSERT INTO c SELECT g, repeat('body ' || g || ' ', 1000), repeat('note ', 1000), ('{\"k\": \"' || repeat('json ', 1000) || '\"}')::jsonb FROM generate_series(1, 5) g");
    try logged("INSERT INTO c VALUES (6, 'short', 'short', '{}'), (7, NULL, NULL, NULL)");
    // Each value says how it is stored; the unmarked column never is.
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 1", "pglz", @src());
    try onBoth("SELECT pg_column_compression(data) FROM c WHERE id = 1", "lz4", @src());
    try onBoth("SELECT pg_column_compression(note) FROM c WHERE id = 1", null, @src());
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 6", null, @src());
    try onBoth("SELECT pg_column_size(body) < 1000 FROM c WHERE id = 1", "t", @src());
    try onBoth("SELECT pg_column_size(note) FROM c WHERE id = 1", "5004", @src());
    // Reads give the values.
    try onBoth("SELECT body = repeat('body 3 ', 1000) FROM c WHERE id = 3", "t", @src());
    try onBoth("SELECT length(body) FROM c WHERE id = 2", "7000", @src());
    try onBoth("SELECT length(data->>'k') FROM c WHERE id = 2", "5000", @src());
    try onBoth("SELECT id FROM c WHERE body LIKE '%body 4 body 4%'", "4", @src());
    try onBoth("SELECT count(body) FROM c", "6", @src());
    try onBoth("SELECT count(*) FROM c WHERE body IS NULL", "1", @src());
    try onBoth("SELECT sum(length(body)) FROM c", "35005", @src());
    try onBoth("SELECT count(DISTINCT body) FROM c", "6", @src());
    try onBoth("SELECT count(*) FROM c a JOIN c b ON a.body = b.body", "6", @src());
    try onBoth("SELECT id FROM (SELECT id, body AS x FROM c) s WHERE x = 'short'", "6", @src());
    try onBoth("SELECT id FROM c ORDER BY body DESC NULLS LAST, id LIMIT 1", "6", @src());
    try onBoth("SELECT md5(c::text) = md5((c.*)::text) FROM c WHERE id = 5", "t", @src());
    try run(&db, "SELECT * FROM c WHERE id = 5");
    try check((try DB.Io.format(&result.row(0)[1], false, &DB.Result.default_session.*, &rendered)).len == 7000, @src());
    try run(&db, "INSERT INTO c VALUES (8, repeat('returned ', 500), NULL, NULL) RETURNING length(body), body");
    try check(result.row(0)[0].integer == 4500, @src());
    try check((try DB.Io.format(&result.row(0)[1], false, &DB.Result.default_session.*, &rendered)).len == 4500, @src());
    try run(&db, "DELETE FROM c WHERE id = 8");
}

/// Many rows filtered by a compressed column need room for one value.
fn filters() !void {
    try run(&db, "CREATE TABLE many (id INT PRIMARY KEY, body TEXT COMPRESSION lz4)");
    // About 3.5 MB of values, a 1 MiB value region.
    for (0..10) |batch| {
        const first = batch * 10 + 1;
        try run(&db, try std.fmt.bufPrint(&statement, "INSERT INTO many SELECT g, repeat('x' || g || ' ', 9000) FROM generate_series({d}, {d}) g", .{ first, first + 9 }));
    }
    try expectText(&db, "SELECT count(*) FROM many WHERE body LIKE '%x77 %'", "1", @src());
    try expectText(&db, "SELECT count(*) FROM many WHERE length(body) > 1", "100", @src());
    try expectText(&db, "SELECT count(*) FROM many WHERE substr(body, 1, 3) = 'x99'", "1", @src());
    try run(&db, "DROP TABLE many");
}

fn updates() !void {
    // A row version made by an update of another column keeps the value.
    try logged("UPDATE c SET note = 'n' WHERE id = 1");
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 1", "pglz", @src());
    try onBoth("SELECT body = repeat('body 1 ', 1000) FROM c WHERE id = 1", "t", @src());
    try logged("UPDATE c SET body = body || 'end' WHERE id = 1");
    try onBoth("SELECT right(body, 5) FROM c WHERE id = 1", "1 end", @src());
    // The method of a new value is the column's of now.
    try logged("ALTER TABLE c ALTER COLUMN body SET COMPRESSION lz4");
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 2", "pglz", @src());
    try logged("UPDATE c SET body = body WHERE id = 3");
    try logged("INSERT INTO c VALUES (9, repeat('later ', 900), NULL, NULL)");
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 9", "lz4", @src());
    try onBoth("SELECT length(body) FROM c WHERE id = 3", "7000", @src());
    // EXTERNAL storage keeps new values as they are.
    try logged("ALTER TABLE c ALTER COLUMN body SET STORAGE EXTERNAL");
    try logged("INSERT INTO c VALUES (10, repeat('plain ', 900), NULL, NULL)");
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 10", null, @src());
    try onBoth("SELECT length(body) FROM c WHERE id = 9", "5400", @src());
    try logged("ALTER TABLE c ALTER COLUMN body SET STORAGE EXTENDED");
    // DEFAULT: default_toast_compression decides, attcompression is empty.
    try logged("ALTER TABLE c ALTER COLUMN body SET COMPRESSION DEFAULT");
    try onBoth("SELECT attcompression = '' FROM pg_attribute WHERE attrelid = 'c'::regclass AND attname = 'body'", "t", @src());
    try run(&db, "SET default_toast_compression = 'lz4'");
    try logged("INSERT INTO c VALUES (11, repeat('default ', 900), NULL, NULL)");
    try onBoth("SELECT pg_column_compression(body) FROM c WHERE id = 11", "lz4", @src());
    // Collections keep what versions refer to.
    db.collectValues();
    try expectText(&db, "SELECT sum(length(body)) FROM c WHERE id IN (2, 4, 5, 9, 11)", "33600", @src());
}

/// An index over the column needs the plain values.
fn keys() !void {
    try logged("CREATE TABLE k (id INT PRIMARY KEY, body TEXT COMPRESSION pglz)");
    try logged("INSERT INTO k SELECT g, repeat('k' || g || ' ', 700) FROM generate_series(1, 4) g");
    try onBoth("SELECT pg_column_compression(body) FROM k WHERE id = 1", "pglz", @src());
    try logged("CREATE INDEX k_body ON k (left(body, 20))");
    try onBoth("SELECT pg_column_compression(body) FROM k WHERE id = 1", null, @src());
    try onBoth("SELECT id FROM k WHERE left(body, 20) = left(repeat('k3 ', 700), 20)", "3", @src());
    try logged("INSERT INTO k VALUES (5, repeat('k5 ', 700))");
    try onBoth("SELECT pg_column_compression(body) FROM k WHERE id = 5", null, @src());
    try logged("DROP INDEX k_body");
    try logged("INSERT INTO k VALUES (6, repeat('k6 ', 700))");
    try onBoth("SELECT pg_column_compression(body) FROM k WHERE id = 6", "pglz", @src());
    try onBoth("SELECT sum(length(body)) FROM k", "12600", @src());
    try logged("ALTER TABLE k ALTER COLUMN body TYPE VARCHAR(5000)");
    try onBoth("SELECT sum(length(body)) FROM k", "12600", @src());
}

fn triggers() !void {
    try run(&db, "CREATE TABLE log (id INT, was INT, now INT)");
    try run(&db, "CREATE FUNCTION note() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN INSERT INTO log VALUES (NEW.id, length(OLD.body), length(NEW.body)); RETURN NEW; END;'");
    try run(&db, "CREATE TRIGGER before_k BEFORE UPDATE ON k FOR EACH ROW EXECUTE FUNCTION note()");
    try run(&db, "UPDATE k SET id = 60 WHERE id = 6");
    try expectText(&db, "SELECT was || ' ' || now FROM log", "2100 2100", @src());
    try expectText(&db, "SELECT body = repeat('k6 ', 700) FROM k WHERE id = 60", "t", @src());
    try run(&db, "DROP TRIGGER before_k ON k");
    try run(&db, "CREATE TRIGGER after_k AFTER UPDATE ON k FOR EACH ROW EXECUTE FUNCTION note()");
    try run(&db, "UPDATE k SET id = 61 WHERE id = 60");
    try expectText(&db, "SELECT count(*) FROM log WHERE was = 2100 AND now = 2100", "2", @src());
}

fn definitions() !void {
    try expectError(error.UnsupportedStatement, db.execute("CREATE TABLE bad (a INT COMPRESSION pglz)", &result), @src());
    try expectError(error.InvalidParameterValue, db.execute("CREATE TABLE bad (a TEXT COMPRESSION zstd)", &result), @src());
    try run(&db, "CREATE TABLE liked (LIKE c INCLUDING COMPRESSION)");
    try expectText(&db, "SELECT attcompression::text FROM pg_attribute WHERE attrelid = 'liked'::regclass AND attname = 'data'", "l", @src());
    try run(&db, "CREATE TABLE bare (LIKE c)");
    try expectText(&db, "SELECT attcompression = '' FROM pg_attribute WHERE attrelid = 'bare'::regclass AND attname = 'data'", "t", @src());
    try expectError(error.TypeMismatch, db.execute("CREATE TABLE child (data JSONB COMPRESSION pglz) INHERITS (liked)", &result), @src());
    try run(&db, "CREATE TABLE child () INHERITS (liked)");
    try run(&db, "INSERT INTO child VALUES (1, NULL, NULL, ('{\"k\": \"' || repeat('z', 4000) || '\"}')::jsonb)");
    // Read through the parent, too.
    try expectText(&db, "SELECT length(data->>'k') FROM liked", "4000", @src());
    try run(&db, "ALTER TABLE bare ADD COLUMN extra TEXT COMPRESSION lz4");
    try run(&db, "INSERT INTO bare (id, extra) VALUES (1, repeat('extra ', 900))");
    try expectText(&db, "SELECT pg_column_compression(extra) || length(extra) FROM bare", "lz45400", @src());
    // The definition of a column that went takes its setting along.
    try run(&db, "ALTER TABLE bare DROP COLUMN note");
    try expectText(&db, "SELECT pg_column_compression(extra) || length(extra) FROM bare", "lz45400", @src());
}

const Image = struct {
    bytes: [4 << 20]u8 = undefined,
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
        const count = @min(bytes.len, self.used - start);
        @memcpy(bytes[0..count], self.bytes[start..][0..count]);
        return count;
    }
};

var image: Image = .{};

fn checkpointImage() !void {
    try DB.BaseSnapshot.write(&replica, &image, &record);
    try restored.bindValueMemory(&restored_heap, &restored_scratch, 2 << 20);
    try DB.BaseSnapshot.restore(&restored, &image, replica.csn, &record, &scratch);
    try expectText(&restored, "SELECT pg_column_compression(body) FROM c WHERE id = 2", "pglz", @src());
    try expectText(&restored, "SELECT body = repeat('body 2 ', 1000) FROM c WHERE id = 2", "t", @src());
    try expectText(&restored, "SELECT sum(length(body)) FROM k", "12600", @src());
    try sameValues(&replica, &.{&restored}, "SELECT string_agg(id || ':' || md5(body), ',' ORDER BY id) FROM c", @src());
    // Records after the image: rows it holds change again, new rows come,
    // the method changes, and an index asks for plain values.
    const copies = [_]*DB{ &replica, &restored };
    try later(&db, &copies, "UPDATE c SET note = 'after' WHERE id = 2");
    try later(&db, &copies, "UPDATE c SET body = body || 'x' WHERE id = 4");
    try later(&db, &copies, "DELETE FROM c WHERE id = 5");
    try later(&db, &copies, "ALTER TABLE c ALTER COLUMN body SET COMPRESSION lz4");
    try later(&db, &copies, "INSERT INTO c VALUES (20, repeat('next ', 900), NULL, NULL)");
    for (copies) |copy| {
        try expectText(copy, "SELECT pg_column_compression(body) FROM c WHERE id = 2", "pglz", @src());
        try expectText(copy, "SELECT pg_column_compression(body) FROM c WHERE id = 20", "lz4", @src());
        try expectText(copy, "SELECT length(body) FROM c WHERE id = 4", "7001", @src());
    }
    try sameValues(&db, &copies, "SELECT string_agg(id || ':' || md5(body), ',' ORDER BY id) FROM c", @src());
    try sameValues(&db, &copies, "SELECT string_agg(id || ':' || md5(data::text), ',' ORDER BY id) FROM c", @src());
    try later(&db, &copies, "CREATE INDEX c_body ON c (left(body, 10))");
    for (copies) |copy| try expectText(copy, "SELECT count(pg_column_compression(body)) FROM c", "0", @src());
    try sameValues(&db, &copies, "SELECT string_agg(id || ':' || md5(body), ',' ORDER BY id) FROM c", @src());
}

/// Executes on `source` with a change record and applies it to `copies`.
fn later(source: *DB, copies: []const *DB, text: []const u8) !void {
    var used: usize = 0;
    source.executeChanges(text, &result, &record, &used, null, null) catch |err| {
        std.debug.print("logged statement failed with {s}: {s}\n", .{ @errorName(err), text });
        return err;
    };
    try check(used != 0, @src());
    for (copies) |copy| copy.applyChangeRecord(record[0..used], &scratch) catch |err| {
        std.debug.print("replay failed with {s}: {s}\n", .{ @errorName(err), text });
        return err;
    };
}

/// `query`, one text value, gives in every copy what it gives in `source`.
fn sameValues(source: *DB, copies: []const *DB, query: []const u8, src: std.builtin.SourceLocation) !void {
    try run(source, query);
    try check(result.row_count == 1 and result.row(0)[0] != .null_value, src);
    const shown = try DB.Io.format(&result.row(0)[0], false, &DB.Result.default_session.*, &rendered);
    const expected = statement[0..shown.len];
    @memcpy(expected, shown);
    for (copies) |copy| try expectText(copy, query, expected, src);
}

var one: DB = .{};
var one_full: DB = .{};
var one_compact: DB = .{};
var one_heaps: [3][4 << 20]u8 align(16) = undefined;
var one_scratches: [3][1 << 20]u8 align(16) = undefined;

/// A database of one compressed table and nothing else: the smallest image
/// formats hold no table settings, so it takes the full one. A compact
/// image with settings, as releases up to 0.5.1 wrote them, opens too.
fn loneTable() !void {
    for ([_]*DB{ &one, &one_full, &one_compact }, &one_heaps, &one_scratches) |target, *heap, *values| try target.bindValueMemory(heap, values, 1 << 20);
    try run(&one, "CREATE TABLE docs (id INT PRIMARY KEY, body TEXT COMPRESSION pglz, data JSONB COMPRESSION lz4)");
    try run(&one, "INSERT INTO docs SELECT g, repeat('body ' || g || ' ', 1000), ('{\"k\": \"' || repeat('json ', 1000) || '\"}')::jsonb FROM generate_series(1, 4) g");
    image.used = 0;
    try DB.BaseSnapshot.write(&one, &image, &record);
    try check(std.mem.eql(u8, image.bytes[0..8], "RSBASE11"), @src());
    try DB.BaseSnapshot.restore(&one_full, &image, one.csn, &record, &scratch);
    // The compact image: the table's slot and row count end its header, and
    // the definition, rows and counters follow as they are.
    try check(image.bytes[24] == 0xf0 and std.mem.readInt(u32, image.bytes[25..29], .little) == 8, @src());
    @memcpy(image.bytes[0..8], "RSBASE01");
    image.used -= 13;
    for (16..image.used) |at| image.bytes[at] = image.bytes[at + 13];
    try DB.BaseSnapshot.restore(&one_compact, &image, one.csn, &record, &scratch);
    const copies = [_]*DB{ &one_full, &one_compact };
    for (copies) |copy| {
        try expectText(copy, "SELECT pg_column_compression(body) FROM docs WHERE id = 1", "pglz", @src());
        try expectText(copy, "SELECT pg_column_compression(data) FROM docs WHERE id = 1", "lz4", @src());
    }
    try later(&one, &copies, "UPDATE docs SET body = body || '!' WHERE id = 3");
    try later(&one, &copies, "INSERT INTO docs VALUES (5, repeat('later ', 900), NULL)");
    for (copies) |copy| try expectText(copy, "SELECT pg_column_compression(body) FROM docs WHERE id = 5", "pglz", @src());
    try sameValues(&one, &copies, "SELECT string_agg(id || ':' || md5(body), ',' ORDER BY id) FROM docs", @src());
    try sameValues(&one, &copies, "SELECT string_agg(id || ':' || md5(data::text), ',' ORDER BY id) FROM docs", @src());
}

pub fn main() !void {
    try vectors();
    try roundTrips();
    try db.bindValueMemory(&heap_bytes, &value_scratch, 2 << 20);
    try replica.bindValueMemory(&replica_heap, &replica_scratch, 2 << 20);
    result.bindValueMemory(&result_values);
    try columns();
    try filters();
    try updates();
    try keys();
    try checkpointImage();
    try loneTable();
    try triggers();
    try definitions();
    std.debug.print("compression contract: {d} assertions passed\n", .{assertions});
}
