//! pg_get_sequence_data (PostgreSQL 18) and client_encoding's error for an
//! encoding without a conversion.
//!
//! pg_dump 18 reads every sequence's state with one query over pg_sequence
//! and pg_get_sequence_data(seqrelid); without the function every pg_dump
//! against a server reporting 18.x fails. The steps run over the
//! PostgreSQL wire on store connections (three sessions), one simple Query
//! each, reduced to `T:name/type-oid,...`, `;cells|...` per row (NULL as
//! \N), `C:tag`, `E:state:message[:D=detail][:H=hint]` and `N:level:state`
//! per notice. Every expectation was recorded from native PostgreSQL 18.7
//! (database w7_seqdata, scratch oracle.py) except where a comment says
//! otherwise. `\dump <query>` runs pg_dump's query text unchanged and
//! names each row's seqrelid by its regclass text (OIDs differ between
//! servers).
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const config: sql.Config = .{ .tables = 16, .columns = 32, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 256,
    .nulls_first_ascending = false, .expr_nodes = 2048, .work_rows = 8192, .result_rows = 256,
    .relations = 16, .subqueries = 32, .ctes = 8, .schemas = 8, .transactions = 8, .predicates = 32, .sequences = 24,
    .routines = 8, .catalog_objects = 64, .cursors = 4, .temp_relations = 8, .temp_sessions = 3 };
const DB = sql.Database(config);
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var failures: usize = 0;
var store: Store = .{};
var conns: [3]Store.Connection = undefined;
var wires: [3]Session = undefined;
var output: [Session.responseCapacity()]u8 = undefined;
var packet: [16384]u8 = undefined;
var canonical: [16384]u8 = undefined;

fn be32(bytes: []const u8) u32 {
    return (@as(u32, bytes[0]) << 24) | (@as(u32, bytes[1]) << 16) | (@as(u32, bytes[2]) << 8) | bytes[3];
}

fn be16(bytes: []const u8) u16 {
    return (@as(u16, bytes[0]) << 8) | bytes[1];
}

fn put32(bytes: []u8, value: u32) void {
    bytes[0] = @truncate(value >> 24);
    bytes[1] = @truncate(value >> 16);
    bytes[2] = @truncate(value >> 8);
    bytes[3] = @truncate(value);
}

fn fixedClock() ?i64 {
    return 770_515_200_000_000;
}

fn startup(index: usize) !void {
    conns[index] = .{ .store = &store, .id = index + 1 };
    wires[index] = .{};
    var at: usize = 4;
    put32(packet[at..], 196608);
    at += 4;
    for ([_][]const u8{ "user", "postgres", "database", "w7_seqdata", "client_encoding", "UTF8", "TimeZone", "UTC" }) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try wires[index].handle(&conns[index], packet[0..at], &output);
    if (reply.consumed != at or !wires[index].startup or reply.close) return error.StartupFailed;
}

const Out = struct {
    len: usize = 0,
    fn put(self: *Out, bytes: []const u8) void {
        const n = @min(bytes.len, canonical.len - self.len);
        @memcpy(canonical[self.len..][0..n], bytes[0..n]);
        self.len += n;
    }
};

/// Sequence OIDs and their regclass text (`\dump`).
const Names = struct {
    oids: [32][16]u8 = undefined,
    oid_lens: [32]usize = undefined,
    names: [32][80]u8 = undefined,
    name_lens: [32]usize = undefined,
    count: usize = 0,

    fn find(self: *const Names, oid: []const u8) ?[]const u8 {
        for (0..self.count) |index| {
            if (std.mem.eql(u8, self.oids[index][0..self.oid_lens[index]], oid)) return self.names[index][0..self.name_lens[index]];
        }
        return null;
    }
};

fn send(index: usize, source: []const u8) ![]const u8 {
    packet[0] = 'Q';
    @memcpy(packet[5..][0..source.len], source);
    packet[5 + source.len] = 0;
    const length = 4 + source.len + 1;
    put32(packet[1..5], @intCast(length));
    const reply = try wires[index].handle(&conns[index], packet[0 .. 1 + length], &output);
    if (reply.blocked) return error.Blocked;
    return output[0..reply.written];
}

/// The reduced response; with `names`, each row's first cell (an OID) is
/// replaced by its regclass text.
fn reduce(bytes: []const u8, names: ?*const Names) ![]const u8 {
    var out: Out = .{};
    var notices: [256]u8 = undefined;
    var notices_len: usize = 0;
    // A failing statement's RowDescription and DataRows are dropped.
    var mark: usize = 0;
    var at: usize = 0;
    while (at + 5 <= bytes.len) {
        const kind = bytes[at];
        const n = be32(bytes[at + 1 ..][0..4]);
        const body = bytes[at + 5 .. at + 1 + n];
        at += 1 + n;
        switch (kind) {
            'T' => {
                out.put("T:");
                var offset: usize = 2;
                var digits: [16]u8 = undefined;
                for (0..be16(body[0..2])) |column| {
                    const end = std.mem.indexOfScalarPos(u8, body, offset, 0) orelse return error.MalformedFrame;
                    if (column != 0) out.put(",");
                    out.put(body[offset..end]);
                    out.put("/");
                    out.put(try std.fmt.bufPrint(&digits, "{d}", .{be32(body[end + 7 ..][0..4])}));
                    offset = end + 19;
                }
            },
            'D' => {
                out.put(";");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |cell| {
                    if (cell != 0) out.put("|");
                    const size: i32 = @bitCast(be32(body[offset..][0..4]));
                    offset += 4;
                    if (size < 0) out.put("\\N") else {
                        const text = body[offset..][0..@intCast(size)];
                        offset += @intCast(size);
                        if (cell == 0) if (names) |table| {
                            out.put(table.find(text) orelse "?");
                            continue;
                        };
                        out.put(text);
                    }
                }
            },
            'C' => {
                if (out.len != 0) out.put(" ");
                out.put("C:");
                out.put(body[0 .. body.len - 1]);
                mark = out.len;
            },
            'E', 'N' => {
                var severity: []const u8 = "";
                var state: []const u8 = "";
                var message: []const u8 = "";
                var detail: ?[]const u8 = null;
                var hint: ?[]const u8 = null;
                var offset: usize = 0;
                while (offset < body.len and body[offset] != 0) {
                    const end = std.mem.indexOfScalarPos(u8, body, offset + 1, 0) orelse return error.MalformedFrame;
                    const value = body[offset + 1 .. end];
                    switch (body[offset]) {
                        'C' => state = value,
                        'V' => severity = value,
                        'M' => message = value,
                        'D' => detail = value,
                        'H' => hint = value,
                        else => {},
                    }
                    offset = end + 1;
                }
                if (kind == 'E') {
                    out.len = mark;
                    if (out.len != 0) out.put(" ");
                    out.put("E:");
                    out.put(state);
                    out.put(":");
                    out.put(message);
                    if (detail) |text| {
                        out.put(":D=");
                        out.put(text);
                    }
                    if (hint) |text| {
                        out.put(":H=");
                        out.put(text);
                    }
                } else {
                    for ([_][]const u8{ " N:", severity, ":", state }) |part| {
                        @memcpy(notices[notices_len..][0..part.len], part);
                        notices_len += part.len;
                    }
                }
            },
            else => {},
        }
    }
    out.put(notices[0..notices_len]);
    return canonical[0..out.len];
}

var dump_names: Names = .{};

/// pg_dump's query: the sequence OIDs are first named through pg_class.
fn dump(index: usize, source: []const u8) ![]const u8 {
    dump_names = .{};
    const mapping = try send(index, "SELECT oid::text, oid::regclass::text FROM pg_class WHERE relkind = 'S'");
    var at: usize = 0;
    while (at + 5 <= mapping.len) {
        const kind = mapping[at];
        const n = be32(mapping[at + 1 ..][0..4]);
        const body = mapping[at + 5 .. at + 1 + n];
        at += 1 + n;
        if (kind != 'D' or dump_names.count == dump_names.oids.len) continue;
        var offset: usize = 2;
        for (0..2) |cell| {
            const size: usize = be32(body[offset..][0..4]);
            offset += 4;
            const text = body[offset..][0..size];
            offset += size;
            if (cell == 0) {
                @memcpy(dump_names.oids[dump_names.count][0..text.len], text);
                dump_names.oid_lens[dump_names.count] = text.len;
            } else {
                @memcpy(dump_names.names[dump_names.count][0..text.len], text);
                dump_names.name_lens[dump_names.count] = text.len;
            }
        }
        dump_names.count += 1;
    }
    return reduce(try send(index, source), &dump_names);
}

const Step = struct { usize, []const u8, []const u8 };

fn steps(list: []const Step) !void {
    for (list) |step| {
        assertions += 1;
        const dump_prefix = "\\dump ";
        const got = if (std.mem.startsWith(u8, step[1], dump_prefix))
            try dump(step[0], step[1][dump_prefix.len..])
        else
            try reduce(try send(step[0], step[1]), null);
        if (!std.mem.eql(u8, got, step[2])) {
            failures += 1;
            std.debug.print("{d}> {s}\n  got  {s}\n  want {s}\n", .{ step[0], step[1], got, step[2] });
        }
    }
}

/// pg_dump 18's sequence queries, as pg_dump 18.7 sends them (collectSequences):
/// with data, and schema-only.
const dump_query = "SELECT seqrelid, format_type(seqtypid, NULL), seqstart, seqincrement, seqmax, seqmin, seqcache, seqcycle, last_value, is_called FROM pg_catalog.pg_sequence, pg_get_sequence_data(seqrelid) ORDER BY seqrelid;";
const dump_schema_query = "SELECT seqrelid, format_type(seqtypid, NULL), seqstart, seqincrement, seqmax, seqmin, seqcache, seqcycle, NULL, 'f' FROM pg_catalog.pg_sequence ORDER BY seqrelid";

/// Native PostgreSQL 18.7 (w7_seqdata).
const native = [_]Step{
    .{ 0, "CREATE SEQUENCE s1", "C:CREATE SEQUENCE" },
    .{ 0, "CREATE SEQUENCE s2 START 10 INCREMENT 5", "C:CREATE SEQUENCE" },
    .{ 0, "CREATE TABLE t1 (id serial, x int)", "C:CREATE TABLE" },
    .{ 0, "CREATE VIEW v1 AS SELECT 1 AS a", "C:CREATE VIEW" },
    .{ 0, "CREATE INDEX t1_x ON t1 (x)", "C:CREATE INDEX" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1')", "T:last_value/20,is_called/16;1|f C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1')", "T:pg_get_sequence_data/2249;(1,f) C:SELECT 1" },
    .{ 0, "SELECT (pg_get_sequence_data('s1')).last_value", "T:last_value/20;1 C:SELECT 1" },
    .{ 0, "SELECT (pg_get_sequence_data('s1')).is_called", "T:is_called/16;f C:SELECT 1" },
    .{ 0, "SELECT (pg_get_sequence_data('s1')).*", "T:last_value/20,is_called/16;1|f C:SELECT 1" },
    .{ 0, "SELECT pg_typeof(pg_get_sequence_data('s1'))", "T:pg_typeof/2206;record C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1')::text", "T:pg_get_sequence_data/25;(1,f) C:SELECT 1" },
    .{ 0, "SELECT (x).last_value, (x).is_called FROM (SELECT pg_get_sequence_data('s1') AS x) q", "T:last_value/20,is_called/16;1|f C:SELECT 1" },
    .{ 0, "SELECT nextval('s1')", "T:nextval/20;1 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1')", "T:last_value/20,is_called/16;1|t C:SELECT 1" },
    .{ 0, "SELECT nextval('s1'), nextval('s1')", "T:nextval/20,nextval/20;2|3 C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1')", "T:pg_get_sequence_data/2249;(3,t) C:SELECT 1" },
    .{ 0, "SELECT setval('s1', 42, false)", "T:setval/20;42 C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'), last_value, is_called FROM s1", "T:pg_get_sequence_data/2249,last_value/20,is_called/16;(42,f)|42|f C:SELECT 1" },
    .{ 0, "SELECT setval('s1', 100)", "T:setval/20;100 C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'), (pg_get_sequence_data('s1')).last_value + 1", "T:pg_get_sequence_data/2249,?column?/20;(100,t)|101 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s2')", "T:last_value/20,is_called/16;10|f C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('t1_id_seq')", "T:last_value/20,is_called/16;1|f C:SELECT 1" },
    // pg_sequence_parameters (sequence.c; sequence.out's sequence_test4
    // row, written from PostgreSQL 18.7's source, not recorded).
    .{ 0, "SELECT * FROM pg_sequence_parameters('s2'::regclass)", "T:start_value/20,minimum_value/20,maximum_value/20,increment/20,cycle_option/16,cache_size/20,data_type/26;10|1|9223372036854775807|5|f|1|20 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_sequence_parameters('t1_id_seq'::regclass)", "T:start_value/20,minimum_value/20,maximum_value/20,increment/20,cycle_option/16,cache_size/20,data_type/26;1|1|2147483647|1|f|1|23 C:SELECT 1" },
    .{ 0, "SELECT (pg_sequence_parameters('s2'::regclass)).increment", "T:increment/20;5 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_sequence_parameters(0)", "E:42P01:relation with OID 0 does not exist" },
    // pg_sequence_last_value (sequence.c, written from its source): NULL
    // before the first nextval.
    .{ 0, "SELECT pg_sequence_last_value('s1'), pg_sequence_last_value('s2'::regclass), pg_sequence_last_value(NULL)", "T:pg_sequence_last_value/20,pg_sequence_last_value/20,pg_sequence_last_value/20;100|\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT relname, pg_sequence_last_value(c.oid) + 1 AS n FROM pg_class c WHERE relname IN ('s1', 's2') ORDER BY relname", "T:relname/19,n/20;s1|101;s2|\\N C:SELECT 2" },
    .{ 0, "SELECT (SELECT coalesce(pg_sequence_last_value(q.seqrelid), 0) FROM pg_sequence q WHERE q.seqrelid = 's1'::regclass) AS v", "T:v/20;100 C:SELECT 1" },
    .{ 0, "SELECT pg_sequence_last_value('missing')", "E:42P01:relation \"missing\" does not exist" },


    .{ 1, "SELECT nextval('s2')", "T:nextval/20;10 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s2')", "T:last_value/20,is_called/16;10|t C:SELECT 1" },
    .{ 0, "\\dump " ++ dump_query, "T:seqrelid/26,format_type/25,seqstart/20,seqincrement/20,seqmax/20,seqmin/20,seqcache/20,seqcycle/16,last_value/20,is_called/16;s1|bigint|1|1|9223372036854775807|1|1|f|100|t;s2|bigint|10|5|9223372036854775807|1|1|f|10|t;t1_id_seq|integer|1|1|2147483647|1|1|f|1|f C:SELECT 3" },
    .{ 0, "\\dump " ++ dump_schema_query, "T:seqrelid/26,format_type/25,seqstart/20,seqincrement/20,seqmax/20,seqmin/20,seqcache/20,seqcycle/16,?column?/25,?column?/25;s1|bigint|1|1|9223372036854775807|1|1|f|\\N|f;s2|bigint|10|5|9223372036854775807|1|1|f|\\N|f;t1_id_seq|integer|1|1|2147483647|1|1|f|\\N|f C:SELECT 3" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('t1')", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('v1')", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('t1_x')", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('pg_class')", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data(1259)", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data(0)", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data(999999)", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data(-1)", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('t1'), pg_get_sequence_data(0)", "T:pg_get_sequence_data/2249,pg_get_sequence_data/2249;(,)|(,) C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('nosuch')", "E:42P01:relation \"nosuch\" does not exist" },
    .{ 0, "SELECT pg_get_sequence_data('public.nosuch')", "E:42P01:relation \"public.nosuch\" does not exist" },
    .{ 0, "SELECT pg_get_sequence_data('NoSuch')", "E:42P01:relation \"nosuch\" does not exist" },
    .{ 0, "SELECT pg_get_sequence_data('\"NoSuch\"')", "E:42P01:relation \"NoSuch\" does not exist" },
    .{ 0, "SELECT pg_get_sequence_data('nosuchschema.x')", "E:42P01:relation \"nosuchschema.x\" does not exist" },
    .{ 0, "SELECT pg_get_sequence_data('nosuch'::text)", "E:42P01:relation \"nosuch\" does not exist" },
    .{ 0, "SELECT (row(1, 2)).f3", "E:42703:could not identify column \"f3\" in record data type" },
    .{ 0, "SELECT pg_get_sequence_data((-1)::int8)", "E:22003:OID out of range" },
    .{ 0, "SELECT pg_get_sequence_data(4294967296)", "E:22003:OID out of range" },
    .{ 0, "SELECT * FROM pg_get_sequence_data(4294967295)", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data(NULL)", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data(NULL)", "T:pg_get_sequence_data/2249;\\N C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data(NULL) IS NULL, pg_get_sequence_data('t1') IS NULL, pg_get_sequence_data('s1') IS NULL, pg_get_sequence_data('t1') IS NOT NULL", "T:?column?/16,?column?/16,?column?/16,?column?/16;t|t|f|f C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'::text)", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'::varchar)", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'::regclass)", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'::regclass::oid)", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'::regclass::oid::int8)", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data(' public.\"s1\" ')", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data('s1'::name)", "E:42883:function pg_get_sequence_data(name) does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT pg_get_sequence_data('s1'::bpchar)", "E:42883:function pg_get_sequence_data(character) does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT pg_get_sequence_data(true)", "E:42883:function pg_get_sequence_data(boolean) does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT pg_get_sequence_data(1.5)", "E:42883:function pg_get_sequence_data(numeric) does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT pg_get_sequence_data('s1', 1)", "E:42883:function pg_get_sequence_data(unknown, integer) does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT pg_get_sequence_data()", "E:42883:function pg_get_sequence_data() does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT * FROM pg_get_sequence_data(sequence_oid => 's1')", "T:last_value/20,is_called/16;100|t C:SELECT 1" },
    .{ 0, "SELECT pg_get_sequence_data(foo => 's1')", "E:42883:function pg_get_sequence_data(foo => unknown) does not exist:H=No function matches the given name and argument types. You might need to add explicit type casts." },
    .{ 0, "SELECT pg_catalog.pg_get_sequence_data('s1')", "T:pg_get_sequence_data/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_catalog.pg_get_sequence_data('s2')", "T:last_value/20,is_called/16;10|t C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1') AS d(a, b)", "T:a/20,b/16;100|t C:SELECT 1" },
    .{ 0, "SELECT d.*, d FROM pg_get_sequence_data('s1') AS d(a)", "T:a/20,is_called/16,d/2249;100|t|(100,t) C:SELECT 1" },
    .{ 0, "SELECT d FROM pg_get_sequence_data('s1') d", "T:d/2249;(100,t) C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1') WITH ORDINALITY", "T:last_value/20,is_called/16,ordinality/20;100|t|1 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1') AS d(a int8, b bool)", "E:42601:a column definition list is redundant for a function with OUT parameters" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1') AS d(a, b, c)", "E:42P10:table \"d\" has 2 columns available but 3 columns specified" },
    .{ 0, "SELECT (pg_get_sequence_data('s1')).nosuch", "E:42703:could not identify column \"nosuch\" in record data type" },
    .{ 0, "SELECT (d).last_value, (d).is_called FROM pg_get_sequence_data('s1') d", "T:last_value/20,is_called/16;100|t C:SELECT 1" },
    .{ 0, "SELECT c.relname, x.* FROM pg_class c, pg_get_sequence_data(c.oid) x WHERE c.relname IN ('s1', 's2', 't1', 'v1') ORDER BY 1", "T:relname/19,last_value/20,is_called/16;s1|100|t;s2|10|t;t1|\\N|\\N;v1|\\N|\\N C:SELECT 4" },
    .{ 0, "SELECT c.relname, x.last_value FROM pg_class c CROSS JOIN LATERAL pg_get_sequence_data(c.oid) AS x WHERE c.relkind = 'S' AND x.is_called ORDER BY 1", "T:relname/19,last_value/20;s1|100;s2|10 C:SELECT 2" },
    .{ 0, "SELECT count(*) FROM pg_sequence, pg_get_sequence_data(seqrelid) WHERE is_called", "T:count/20;2 C:SELECT 1" },
    .{ 0, "SELECT c.relname FROM pg_class c WHERE (pg_get_sequence_data(c.oid)).last_value = 100", "T:relname/19;s1 C:SELECT 1" },
    .{ 0, "SELECT setval('s1', 5)", "T:setval/20;5 C:SELECT 1" },
    .{ 0, "BEGIN", "C:BEGIN" },
    .{ 0, "SELECT nextval('s1')", "T:nextval/20;6 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1')", "T:last_value/20,is_called/16;6|t C:SELECT 1" },
    .{ 0, "ROLLBACK", "C:ROLLBACK" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s1')", "T:last_value/20,is_called/16;6|t C:SELECT 1" },
    .{ 0, "BEGIN", "C:BEGIN" },
    .{ 0, "CREATE SEQUENCE s3 START 7", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;7|f C:SELECT 1" },
    .{ 1, "SELECT count(*) FROM pg_sequence, pg_get_sequence_data(seqrelid)", "T:count/20;3 C:SELECT 1" },
    .{ 0, "SELECT nextval('s3')", "T:nextval/20;7 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;7|t C:SELECT 1" },
    .{ 0, "SELECT setval('s3', 20, false)", "T:setval/20;20 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;20|f C:SELECT 1" },
    .{ 0, "ALTER SEQUENCE s3 RESTART WITH 50", "C:ALTER SEQUENCE" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;50|f C:SELECT 1" },
    .{ 0, "SELECT count(*) FROM pg_sequence, pg_get_sequence_data(seqrelid)", "T:count/20;4 C:SELECT 1" },
    .{ 0, "COMMIT", "C:COMMIT" },
    .{ 1, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;50|f C:SELECT 1" },
    .{ 0, "BEGIN", "C:BEGIN" },
    .{ 0, "CREATE SEQUENCE s4", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT nextval('s4')", "T:nextval/20;1 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s4')", "T:last_value/20,is_called/16;1|t C:SELECT 1" },
    .{ 0, "ROLLBACK", "C:ROLLBACK" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s4')", "E:42P01:relation \"s4\" does not exist" },
    .{ 0, "BEGIN", "C:BEGIN" },
    .{ 0, "ALTER SEQUENCE s3 RESTART WITH 70", "C:ALTER SEQUENCE" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;70|f C:SELECT 1" },
    .{ 0, "ROLLBACK", "C:ROLLBACK" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;50|f C:SELECT 1" },
    .{ 0, "BEGIN", "C:BEGIN" },
    .{ 0, "SELECT setval('s3', 80)", "T:setval/20;80 C:SELECT 1" },
    .{ 0, "ROLLBACK", "C:ROLLBACK" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s3')", "T:last_value/20,is_called/16;80|t C:SELECT 1" },
    .{ 0, "BEGIN ISOLATION LEVEL REPEATABLE READ", "C:BEGIN" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s2')", "T:last_value/20,is_called/16;10|t C:SELECT 1" },
    .{ 1, "SELECT nextval('s2')", "T:nextval/20;15 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s2')", "T:last_value/20,is_called/16;15|t C:SELECT 1" },
    .{ 0, "COMMIT", "C:COMMIT" },
    .{ 0, "CREATE SEQUENCE s5 CACHE 10", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT nextval('s5')", "T:nextval/20;1 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s5')", "T:last_value/20,is_called/16;10|t C:SELECT 1" },
    .{ 1, "SELECT nextval('s5')", "T:nextval/20;11 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s5')", "T:last_value/20,is_called/16;20|t C:SELECT 1" },
    .{ 0, "CREATE SEQUENCE s6 AS smallint START 4 INCREMENT -1 MINVALUE -10 MAXVALUE 4", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT nextval('s6'), nextval('s6')", "T:nextval/20,nextval/20;4|3 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s6')", "T:last_value/20,is_called/16;3|t C:SELECT 1" },
    .{ 0, "CREATE SEQUENCE s7 CYCLE MAXVALUE 2", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT nextval('s7'), nextval('s7'), nextval('s7')", "T:nextval/20,nextval/20,nextval/20;1|2|1 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('s7')", "T:last_value/20,is_called/16;1|t C:SELECT 1" },
    .{ 0, "\\dump " ++ dump_query, "T:seqrelid/26,format_type/25,seqstart/20,seqincrement/20,seqmax/20,seqmin/20,seqcache/20,seqcycle/16,last_value/20,is_called/16;s1|bigint|1|1|9223372036854775807|1|1|f|6|t;s2|bigint|10|5|9223372036854775807|1|1|f|15|t;t1_id_seq|integer|1|1|2147483647|1|1|f|1|f;s3|bigint|7|1|9223372036854775807|1|1|f|80|t;s5|bigint|1|1|9223372036854775807|1|10|f|20|t;s6|smallint|4|-1|4|-10|1|f|3|t;s7|bigint|1|1|2|1|1|t|1|t C:SELECT 7" },
    .{ 0, "CREATE TEMP SEQUENCE ts1 START 3", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT nextval('ts1')", "T:nextval/20;3 C:SELECT 1" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('ts1')", "T:last_value/20,is_called/16;3|t C:SELECT 1" },
    .{ 1, "SELECT x.* FROM pg_class c, pg_get_sequence_data(c.oid) x WHERE c.relname = 'ts1'", "T:last_value/20,is_called/16;\\N|\\N C:SELECT 1" },
    .{ 1, "SELECT pg_get_sequence_data(oid) FROM pg_class WHERE relname = 'ts1'", "T:pg_get_sequence_data/2249;(,) C:SELECT 1" },
    .{ 1, "SELECT count(*) FROM pg_sequence, pg_get_sequence_data(seqrelid) WHERE last_value IS NULL", "T:count/20;1 C:SELECT 1" },
    .{ 0, "SELECT count(*) FROM pg_sequence, pg_get_sequence_data(seqrelid) WHERE last_value IS NULL", "T:count/20;0 C:SELECT 1" },
    .{ 0, "DROP SEQUENCE ts1", "C:DROP SEQUENCE" },
    .{ 0, "CREATE ROLE w7sd_r1", "C:CREATE ROLE" },
    .{ 0, "CREATE SEQUENCE p_sel", "C:CREATE SEQUENCE" },
    .{ 0, "CREATE SEQUENCE p_use", "C:CREATE SEQUENCE" },
    .{ 0, "CREATE SEQUENCE p_upd", "C:CREATE SEQUENCE" },
    .{ 0, "CREATE SEQUENCE p_none", "C:CREATE SEQUENCE" },
    .{ 0, "SELECT setval('p_sel', 11), setval('p_use', 12), setval('p_upd', 13), setval('p_none', 14)", "T:setval/20,setval/20,setval/20,setval/20;11|12|13|14 C:SELECT 1" },
    .{ 0, "GRANT SELECT ON p_sel TO w7sd_r1", "C:GRANT" },
    .{ 0, "GRANT USAGE ON p_use TO w7sd_r1", "C:GRANT" },
    .{ 0, "GRANT UPDATE ON p_upd TO w7sd_r1", "C:GRANT" },
    .{ 0, "SET ROLE w7sd_r1", "C:SET" },
    .{ 0, "SELECT relname, x.* FROM pg_class c, pg_get_sequence_data(c.oid) x WHERE relname LIKE 'p\\_%' ORDER BY relname", "T:relname/19,last_value/20,is_called/16;p_none|\\N|\\N;p_sel|11|t;p_upd|\\N|\\N;p_use|\\N|\\N C:SELECT 4" },
    .{ 0, "SELECT pg_get_sequence_data('p_none'), pg_get_sequence_data('p_sel')", "T:pg_get_sequence_data/2249,pg_get_sequence_data/2249;(,)|(11,t) C:SELECT 1" },
    .{ 0, "SELECT pg_sequence_last_value('p_none'), pg_sequence_last_value('p_sel'), pg_sequence_last_value('p_use'), pg_sequence_last_value('p_upd')", "T:pg_sequence_last_value/20,pg_sequence_last_value/20,pg_sequence_last_value/20,pg_sequence_last_value/20;\\N|11|12|\\N C:SELECT 1" },
    .{ 0, "SELECT last_value FROM p_none", "E:42501:permission denied for sequence p_none" },
    .{ 0, "RESET ROLE", "C:RESET" },
    .{ 0, "GRANT SELECT ON p_none TO PUBLIC", "C:GRANT" },
    .{ 0, "SET ROLE w7sd_r1", "C:SET" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('p_none')", "T:last_value/20,is_called/16;14|t C:SELECT 1" },
    .{ 0, "RESET ROLE", "C:RESET" },
    .{ 0, "REVOKE SELECT ON p_none FROM PUBLIC", "C:REVOKE" },
    .{ 0, "GRANT pg_read_all_data TO w7sd_r1", "C:GRANT ROLE" },
    .{ 0, "SET ROLE w7sd_r1", "C:SET" },
    .{ 0, "SELECT relname, x.* FROM pg_class c, pg_get_sequence_data(c.oid) x WHERE relname LIKE 'p\\_%' ORDER BY relname", "T:relname/19,last_value/20,is_called/16;p_none|14|t;p_sel|11|t;p_upd|13|t;p_use|12|t C:SELECT 4" },
    .{ 0, "RESET ROLE", "C:RESET" },
    .{ 0, "REVOKE pg_read_all_data FROM w7sd_r1", "C:REVOKE ROLE" },
    .{ 0, "ALTER SEQUENCE p_upd OWNER TO w7sd_r1", "C:ALTER SEQUENCE" },
    .{ 0, "SET ROLE w7sd_r1", "C:SET" },
    .{ 0, "SELECT * FROM pg_get_sequence_data('p_upd')", "T:last_value/20,is_called/16;13|t C:SELECT 1" },
    .{ 0, "RESET ROLE", "C:RESET" },
    .{ 0, "SELECT oid, proname, pronamespace, proowner, prolang, procost, prorows, provariadic, prosupport, prokind, prosecdef, proleakproof, proisstrict, proretset, provolatile, proparallel, pronargs, pronargdefaults, prorettype, proargtypes, proallargtypes, proargmodes, proargnames, proargdefaults, protrftypes, prosrc, probin, prosqlbody, proconfig, proacl FROM pg_proc WHERE proname = 'pg_get_sequence_data'", "T:oid/26,proname/19,pronamespace/26,proowner/26,prolang/26,procost/700,prorows/700,provariadic/26,prosupport/24,prokind/18,prosecdef/16,proleakproof/16,proisstrict/16,proretset/16,provolatile/18,proparallel/18,pronargs/21,pronargdefaults/21,prorettype/26,proargtypes/30,proallargtypes/1028,proargmodes/1002,proargnames/1009,proargdefaults/194,protrftypes/1028,prosrc/25,probin/25,prosqlbody/194,proconfig/1009,proacl/1034;6427|pg_get_sequence_data|11|10|12|1|0|0|-|f|f|f|t|f|v|u|1|0|2249|2205|{2205,20,16}|{i,o,o}|{sequence_oid,last_value,is_called}|\\N|\\N|pg_get_sequence_data|\\N|\\N|\\N|\\N C:SELECT 1" },
    .{ 0, "SELECT pg_get_function_arguments(6427), pg_get_function_result(6427), pg_get_function_identity_arguments(6427)", "T:pg_get_function_arguments/25,pg_get_function_result/25,pg_get_function_identity_arguments/25;sequence_oid regclass, OUT last_value bigint, OUT is_called boolean|record|sequence_oid regclass, OUT last_value bigint, OUT is_called boolean C:SELECT 1" },
    .{ 0, "SELECT 6427::regprocedure AS signature, 'pg_get_sequence_data'::regproc::oid, 'pg_get_sequence_data(regclass)'::regprocedure::oid, pg_function_is_visible(6427)", "T:signature/2202,oid/26,oid/26,pg_function_is_visible/16;pg_get_sequence_data(regclass)|6427|6427|t C:SELECT 1" },
    .{ 0, "SELECT n.nspname as \"Schema\",\n  p.proname as \"Name\",\n  pg_catalog.pg_get_function_result(p.oid) as \"Result data type\",\n  pg_catalog.pg_get_function_arguments(p.oid) as \"Argument data types\",\n CASE p.prokind\n  WHEN 'a' THEN 'agg'\n  WHEN 'w' THEN 'window'\n  WHEN 'p' THEN 'proc'\n  ELSE 'func'\n END as \"Type\"\nFROM pg_catalog.pg_proc p\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace\nWHERE p.proname OPERATOR(pg_catalog.~) '^(pg_get_sequence_data)$' COLLATE pg_catalog.default\n  AND pg_catalog.pg_function_is_visible(p.oid)\nORDER BY 1, 2, 4;", "T:Schema/19,Name/19,Result data type/25,Argument data types/25,Type/25;pg_catalog|pg_get_sequence_data|record|sequence_oid regclass, OUT last_value bigint, OUT is_called boolean|func C:SELECT 1" },
    .{ 0, "SELECT specific_name, ordinal_position, parameter_mode, is_result, parameter_name, data_type, udt_name FROM information_schema.parameters WHERE specific_name = 'pg_get_sequence_data_6427' ORDER BY 2", "T:specific_name/19,ordinal_position/23,parameter_mode/1043,is_result/1043,parameter_name/19,data_type/1043,udt_name/19;pg_get_sequence_data_6427|1|IN|NO|sequence_oid|regclass|regclass;pg_get_sequence_data_6427|2|OUT|NO|last_value|bigint|int8;pg_get_sequence_data_6427|3|OUT|NO|is_called|boolean|bool C:SELECT 3" },
    .{ 0, "SELECT specific_name, routine_name, data_type, type_udt_name, routine_body, external_name, is_deterministic, security_type FROM information_schema.routines WHERE specific_name = 'pg_get_sequence_data_6427'", "T:specific_name/19,routine_name/19,data_type/1043,type_udt_name/19,routine_body/1043,external_name/1043,is_deterministic/1043,security_type/1043;pg_get_sequence_data_6427|pg_get_sequence_data|record|record|EXTERNAL|\\N|NO|INVOKER C:SELECT 1" },
    // sequence.out: an out-of-range literal fails while planning, before
    // any column default's nextval runs (from 18.7's expected output).
    .{ 0, "CREATE TABLE st2 (f1 text, f2 serial, f3 smallserial)", "C:CREATE TABLE" },
    .{ 0, "INSERT INTO st2 (f1) VALUES ('first')", "C:INSERT 0 1" },
    .{ 0, "INSERT INTO st2 (f1, f3) VALUES ('bogus', -32769)", "E:22003:smallint out of range" },
    .{ 0, "INSERT INTO st2 (f1, f3) VALUES ('bogus', 32768)", "E:22003:smallint out of range" },
    .{ 0, "SELECT nextval('st2_f2_seq'), nextval('st2_f3_seq')", "T:nextval/20,nextval/20;2|2 C:SELECT 1" },
    // The same with a BEFORE INSERT ROW trigger in the database (the
    // row is built for triggers then): the literal still fails first.
    .{ 0, "CREATE TABLE st2_t (a int)", "C:CREATE TABLE" },
    .{ 0, "CREATE FUNCTION st2_tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$", "C:CREATE FUNCTION" },
    .{ 0, "CREATE TRIGGER st2_tr BEFORE INSERT ON st2_t FOR EACH ROW EXECUTE FUNCTION st2_tf()", "C:CREATE TRIGGER" },
    .{ 0, "INSERT INTO st2 (f1, f3) VALUES ('bogus', -32769)", "E:22003:smallint out of range" },
    .{ 0, "SELECT nextval('st2_f2_seq'), nextval('st2_f3_seq')", "T:nextval/20,nextval/20;3|3 C:SELECT 1" },
    .{ 0, "SET client_encoding TO 'MULE_INTERNAL'", "E:0A000:invalid value for parameter \"client_encoding\": \"MULE_INTERNAL\":D=Conversion between MULE_INTERNAL and UTF8 is not supported." },

    .{ 0, "SET client_encoding = mule_internal", "E:0A000:invalid value for parameter \"client_encoding\": \"mule_internal\":D=Conversion between MULE_INTERNAL and UTF8 is not supported." },
    .{ 0, "SELECT set_config('client_encoding', 'mule-internal', false)", "E:0A000:invalid value for parameter \"client_encoding\": \"mule-internal\":D=Conversion between MULE_INTERNAL and UTF8 is not supported." },
    .{ 0, "SHOW client_encoding", "T:client_encoding/25;UTF8 C:SHOW" },
    .{ 0, "SET client_encoding TO 'nosuch'", "E:22023:invalid value for parameter \"client_encoding\": \"nosuch\"" },
};

/// Encodings PostgreSQL converts and this server does not: native 18.7
/// accepts them; here they take native's error for an encoding without a
/// conversion to the server encoding (recorded above with MULE_INTERNAL).
/// LATIN1, EUC_JP and EUC_KR convert.
const unconverted = [_]Step{
    .{ 0, "SET SESSION client_encoding TO 'WIN1252'", "E:0A000:invalid value for parameter \"client_encoding\": \"WIN1252\":D=Conversion between WIN1252 and UTF8 is not supported." },
    .{ 0, "SELECT set_config('client_encoding', 'ISO_8859_2', false)", "E:0A000:invalid value for parameter \"client_encoding\": \"ISO_8859_2\":D=Conversion between LATIN2 and UTF8 is not supported." },
    .{ 0, "SET client_encoding TO 'LATIN1'", "C:SET" },
    .{ 0, "SHOW client_encoding", "T:client_encoding/25;LATIN1 C:SHOW" },
    .{ 0, "SELECT set_config('client_encoding', 'ISO_8859_1', false)", "T:set_config/25;LATIN1 C:SELECT 1" },
    .{ 0, "SET client_encoding = euc_jp", "C:SET" },
    .{ 0, "SHOW client_encoding", "T:client_encoding/25;EUC_JP C:SHOW" },
    .{ 0, "SET client_encoding TO 'EUC_KR'", "C:SET" },
    .{ 0, "RESET client_encoding", "C:RESET" },
    .{ 0, "SHOW client_encoding", "T:client_encoding/25;UTF8 C:SHOW" },
};

pub fn main(init: std.process.Init) !void {
    store.wall_clock = &fixedClock;
    for (0..conns.len) |index| try startup(index);
    try steps(&native);
    try steps(&unconverted);
    if (failures != 0) {
        std.debug.print("{d} sequence-data mismatches\n", .{failures});
        return error.SequenceDataContractFailed;
    }
    var report: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"sql-sequence-data\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
