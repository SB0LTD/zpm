//! Kind-3 change records (Layer 0, design Â§4.6).
//!
//! A record is architecture-independent little-endian bytes:
//!   header: version u16 (= 1), flags u16 (= 0), op_count u32
//!   ops, each: tag u8 then its fields
//!     1 create_table  oid u32, name, expr_format_version u16 (= 1),
//!                     column_count u8, columns: name, type_oid u32,
//!                     typmod i32 (-1, NUMERIC(p,s), TIMESTAMP[TZ](p) or
//!                     VARCHAR(n)/CHAR(n) n + 4),
//!                     flags u8 (1 not null, 2 primary key, bits 2..4 the
//!                     default kind: 1 DEFAULT, 2 identity ALWAYS, 3 identity
//!                     BY DEFAULT, 4 GENERATED ... STORED),
//!                     expression_len u16 + canonical expression source text
//!                     (DEFAULT / generation; 0 otherwise); with
//!                     expr_format_version 2 (written only when needed, so
//!                     version-1 records stay byte-identical) then:
//!                     namespace u32, constraint_count u8, constraints: kind
//!                     u8 (1 CHECK, 2 UNIQUE, 3 PRIMARY KEY), name, flags u8
//!                     (1 NULLS NOT DISTINCT), key column_count u8 + column
//!                     indexes u8, CHECK text_len u16 + source text
//!     2 drop_table    oid u32
//!     3 insert        oid u32, rowid u64, count u8, values
//!     4 update        oid u32, rowid u64, count u8, values (complete row)
//!     5 delete        oid u32, rowid u64
//!     6 catalog_counters next_oid u32, count u8, (oid u32, next_rowid u64)*
//!     7 create_sequence oid u32, name, type_oid u32, increment i64, min i64,
//!                     max i64, start i64, cycle u8 (bit 0 CYCLE; bits 1-2
//!                     the sequence's own persistence, round 17: 1 logged, 2
//!                     unlogged), owner table oid u32 (0 none), owner column u8
//!     8 drop_sequence oid u32
//!     9 sequence      oid u32, last_value i64, is_called u8 (log-ahead value)
//!    (10 stays unassigned: existing contracts use it as the unknown-op probe)
//!    11 truncate      oid u32 (every row of the table is deleted; rows the
//!                     same record inserts later survive)
//!    12 alter_table   oid u32, the new definition (as create_table after its
//!                     OID), then per new column: source u8 (old column index,
//!                     or 255 for an added column followed by its fill value)
//!    13 create_sequence_cached  op 7's fields, then cache i64 (CACHE > 1;
//!                     CACHE 1 keeps writing op 7)
//!    14 alter_sequence oid u32, type_oid u32, increment i64, min i64, max
//!                     i64, start i64, cycle u8, cache i64, last_value i64,
//!                     is_called u8 (options and state after ALTER SEQUENCE)
//!    15 create_schema oid u32, name
//!    16 drop_schema   oid u32 (the schema holds no table at that point)
//!    17 catalog_counters_with_constraints: op 6 plus next constraint OID u32
//!    20 catalog_counters_with_defaults: op 17 plus next default OID u32
//!    18 create_owned_schema: op 15 plus nonzero owner role OID u32
//!    19 create_private_schema: op 18 with owner-only USAGE
//!    23 alter_sequence_ownership: op 14 plus table OID u32 and column u8
//!                     (zero table and column detach an automatic dependency)
//!    24 create_scoped_serial_sequence: op 21 layout for an automatic dependency
//!                     (checkpoint images also use it for an explicit attachment)
//!    26 insert_wide / 27 update_wide: ops 3 / 4 with count u16, written only
//!                     for a row of more than 255 cells (16-bit column
//!                     numbers); narrower rows keep ops 3 and 4 byte for byte.
//!    28 delete_wide   prepared-transaction envelopes only (never a change
//!                     record; apply() rejects it as an unknown op): a delete
//!                     whose before-image has more than 255 cells. Envelopes
//!                     write ops 26 / 27 / 28 with u16 cell counts whenever
//!                     an image has more than 255 cells.
//!    29 catalog_counters_wide: next_oid u32, count u32, (oid u32,
//!                     next_rowid u64)*, next constraint OID u32, next default
//!                     OID u32 (op 20 with a wider count), written only for
//!                     more than 255 committed tables.
//!    30 create_sequence_wide: the op u8 it stands for (7, 13, 21 or 24), then
//!                     that op's fields with the owner column u16; written
//!                     only for an owner column past 255.
//!    31 alter_sequence_ownership_wide: op 23 with the column u16 (likewise).
//!                     25 and 32-59 stay unassigned.
//!    60-65 routines, triggers and rules (B11 wave 3): payload_len u32 +
//!                     payload, decoded by routine_catalog.sig: 60
//!                     create_routine, 61 drop_routine, 62 create_trigger,
//!                     63 drop_trigger, 64 create_rule, 65 drop_rule (66-69
//!                     reserved). A dropped table's triggers and rules are
//!                     dropped by their own ops first; a dropped routine has
//!                     no trigger left.
//!   105 alter_table_rewrite (ddl-alter, wave 5): ALTER COLUMN TYPE. Op 12's
//!                     layout, where a rewritten column's source is 0xfe
//!                     followed by its old column index u8, then the
//!                     rewritten table: row_count u32 (every live row) and
//!                     per row rowid u64 + its complete new row (as op 4),
//!                     each live rowid exactly once, in any order. The
//!                     definition may add the table's first PRIMARY KEY
//!                     (round 23: records older replicas refused). Op 12
//!                     records stay byte-identical; 106-114 stay reserved.
//!   115 view_check_option (B11 wave 5): oid u32, option u8 (1 LOCAL, 2
//!                     CASCADED). Written right after the op 1 / op 12 that
//!                     defines a view with WITH CHECK OPTION; a definition
//!                     replayed without it has none, so older records stay
//!                     byte-identical. 116-119 stay reserved.
//!    120 create_trigger_extended (B11 wave 5): a trigger with REFERENCING
//!                     transition tables or a constraint trigger
//!                     (routine_catalog.sig).
//!    121 create_cast / 122 drop_cast (B11 wave 5, composite lane): a user
//!                     cast, payload_len u32 + payload (routine_catalog.sig
//!                     encodeCast; drop: the OID); 123-124 stay reserved.
//!    125 view_options (B11 wave 6, routines lane): oid u32, check_option
//!                     u8 (0-2) and view flags u8 (1 security_barrier set,
//!                     2 its value true, 4 security_invoker set, 8 its value
//!                     true; never 0), written instead of op 115 after the
//!                     definition of a view with security_barrier or
//!                     security_invoker set. Views without them keep op 115
//!                     byte for byte. An op-12 redefinition of a view may
//!                     change its namespace (ALTER VIEW SET SCHEMA) to a live
//!                     schema where its name is free, and so may one of a
//!                     plain table (ALTER TABLE SET SCHEMA, round 16: records
//!                     older replicas refused) or foreign table (round 22); 126 stays reserved.
//!    157 table_options (regression dml lane): oid u32, len u8 (0-120) and
//!                     the table's storage parameters ("name=value" items,
//!                     each ended by a zero byte), written after the
//!                     definition of a table created WITH (...). Tables
//!                     without them keep their records byte for byte.
//!                     Alone (round 23) it is an ALTER TABLE that changes
//!                     only settings; length 0, which older replicas
//!                     refuse, leaves the table none.
//!    166 rename_sequence (regression security lane, round 12): oid u32 and
//!                     the new name (len u8 + bytes), written after the op 14
//!                     record of a sequence renamed (ALTER SEQUENCE / ALTER
//!                     TABLE ... RENAME TO); the name must be free in the
//!                     sequence's schema.
//!    167 sequence_schema (round 16, ddl lane): oid u32 and namespace u32,
//!                     written after the op 14 record of a sequence that
//!                     moved to another schema with the table owning it
//!                     (ALTER TABLE ... SET SCHEMA); its name must be free
//!                     in that live schema. Strictly additive.
//!    168 rename_schema (round 20, security lane): oid u32 and the new name
//!                     (len u8 + bytes) of a live schema (ALTER SCHEMA ...
//!                     RENAME TO); the name must be free. Stored texts that
//!                     name the schema are rewritten as the primary did;
//!                     views follow in op 12 records. Strictly additive.
//!    85 create_rule_action (B11 wave 4): a rule with INSERT / UPDATE /
//!                     DELETE actions, payload_len u32 + payload: the op 64
//!                     payload, flags u8 (1: parenthesized actions) and the
//!                     action text (u16 + bytes, non-empty, no NUL). Op 64
//!                     records stay byte-identical; 86-89 stay reserved.
//!   Definitions (ops 1 and 12) use expr_format_version 3 only when they
//!   need it (older definitions stay byte-identical): column flags bit 5
//!   VIRTUAL; constraint kinds 4 FOREIGN KEY (then ref_oid u32, one
//!   referenced column u8 per key column, on_delete u8, on_update u8) and 5
//!   EXCLUDE (one operator u8 per key column: 1 =, 2 &&, 3 -|-; a key
//!   column 0xff / 0xffff is an expression, and a non-empty text is the
//!   index definition, S.Constraint.ExclusionParts), constraint flags
//!   bit 1 DEFERRABLE, bit 2 INITIALLY DEFERRED; then relkind u8 ('r', 'v',
//!   'm', 'p'), index_count u8 and per secondary index: oid u32, name, flags
//!   u8 (1 unique, 2 nulls not distinct, 4 USING hash; an index without
//!   4 is an ordered btree index, also when logged before B11 wave 5 wrote
//!   the bit), key_count u8, keys (column u8 or
//!   255 for an expression), options u8 per key (1 DESC, 2 NULLS FIRST),
//!   include_count u8 + columns, expression texts (NUL-separated) and
//!   predicate text (each u16 + bytes); view query text (u16 + bytes),
//!   (a table's text, empty before round 22, lists its dropped columns:
//!   dropped_columns.sig), populated u8, dependency count u8 + OIDs u32; parent OID u32
//!   (INHERITS / PARTITION OF); partition strategy u8, key column u8, bound
//!   kind u8, value count u8, unbounded flags u8 and the bound values.
//!   CREATE / DROP INDEX are op 12 with the indexes changed; views and
//!   materialized views are op 1 / op 2 with their relkind and query.
//!   Definition version 4 appends the primary constraint OID (zero for an
//!   unkeyed relation), then one OID for each nonprimary constraint in
//!   definition order. Replaying versions 1-3 assigns these identities in
//!   record order and preserves them through legacy ALTER TABLE records.
//!   Definition version 5 adds one nonzero primary-index OID immediately
//!   after the version-4 identity fields. Versions 1-4 retain the implicit
//!   table OID + 1 alias for a primary key. Version 5 requires a primary key.
//!   Definition version 10 (16-bit column numbers): version 9's layout where
//!   column_count, constraint_count, each constraint's key column_count and
//!   key columns, FOREIGN KEY referenced columns, index_count, each index's
//!   key_count and keys (0xffff for an expression), include_count and
//!   INCLUDE columns, the dependency count and the partition key column are
//!   u16. After a version-10 definition, op 12 / op 105 sources are u16 too
//!   (0xffff: added, then its fill value; 0xfffe: rewritten, then the old
//!   column u16, or 0xffff for an added column the rewrite computes). Written only when a number does not fit a byte: more than
//!   255 columns, constraints, indexes or dependencies, a referenced column
//!   past 255, or an ALTER source at or past the byte sentinels (255 for op
//!   12, 254 for op 105); every other definition keeps versions 1-9 byte for
//!   byte. Op 105 rows count their cells in u16 when the definition has more
//!   than 255 columns.
//!   name: len u8 + bytes. value: 0 null | 1 i64 | 2 bool u8 | 3 len u32 + bytes
//!   | 4 f32 bits u32 | 5 f64 bits u64 | 6 numeric {special u8, negative u8,
//!   dscale u16, coefficient 4 x u64} | 7 date i32 | 8 timestamp i64
//!   | 9 timestamptz i64 | 10 interval {months i32, days i32, us i64}
//!   | 11 jsonb len u32 + canonical bytes | 12 bpchar len u32 + padded bytes
//!   (VARCHAR values use 3) | 13 uuid 16 bytes | 14 bytea len u32 + bytes
//!   | 15 time i64 | 16 timetz {us i64, zone i32 seconds west}
//!   | 17 bit/varbit bit length u32 + packed bytes (zero padded)
//!   | 18 money i64 cents | 19 pg_lsn u64 | 20 xid8 u64 | 60 tid u64
//!   | 21 array {element type OID u32, ndim u8, ndim x (dim u32, lbound
//!   i32), every element as a value (0 for NULL) in row-major order}.
//!   | 22 range {subtype OID u32, flags u8 (PostgreSQL's range flags), the
//!   finite bounds as values} | 23 inet/cidr {family u8 (4/6), bits u8,
//!   cidr u8, 16 address bytes} | 24 macaddr 6 bytes | 25 point {x, y as
//!   f64 bits u64} | 26 box {high x, high y, low x, low y as f64 bits}
//!   | 27 xml len u32 + the stored text | 28 tsvector / 29 tsquery len u32
//!   + canonical output text (re-read and checked on replay) | 30 regtype
//!   OID u32 | 31 PostgreSQL internal "char" byte | 32 regproc OID u32
//!   | 57 record {type OID u32 (2249 for an anonymous record), field count
//!   u8, per field: built-in type OID u32, typmod i32, value (never a
//!   record)} (B11 wave 5, composite lane)
//!   | 58 stamp {flags u8 (1; 3 with a drop), version u32, newest drop u32
//!   when flags is 3} before the tag 57 or 49 of a record formed with a
//!   versioned type (round 22; docs/SQL_COMPOSITE_VERSIONS.md)
//!   | 51 out-of-line value (B12 wave 7, value-heap lane; docs/SQL_VALUE_HEAP.md):
//!   inner tag u8 (3 text, 11 jsonb, 12 bpchar, 14 bytea, 27 xml, 28 tsvector, 29 tsquery), len u32
//!   (more than the writer's Config.text_bytes) + bytes. A value of at most
//!   text_bytes keeps its own tag, so older records stay byte-identical;
//!   replay copies tag-51 values into the value heap (ChangeRecordConflict
//!   without one or when it is full). Tags 52-55 stay reserved.
//!    21 create_scoped_identity_sequence: op 7 plus cache i64 and schema OID u32.
//!    22 create_scoped_sequence: op 21's layout with no owning table.
//!    70 object_create / 71 object_drop: catalog objects (roles, grants,
//!                     policies, comments, wrappers, servers, publications);
//!                     layout in catalog_objects.sig (B11 wave 3)
//!   Array type OIDs (1007, ...) name a column's array type. Every value is
//!   checked against the column's type OID (create_table) before anything
//!   applies.
//! Ops may repeat a (table, rowid) and apply in record order.
//!
//! apply() decodes and validates the WHOLE record against a bounded,
//! caller-owned overlay before changing anything, then applies it without any
//! further failure. Unknown versions or ops fail closed with
//! UnsupportedLogVersion, malformed bytes with InvalidChangeRecord, and
//! unknown OIDs, rowid or key conflicts and capacity overflow with
//! ChangeRecordConflict. A create needs an unused OID at or above first_oid,
//! not an ascending one: OIDs are taken when CREATE runs, so concurrent DDL
//! commits out of OID order. The OID counter keeps the maximum seen.
const std = @import("std");
const types = @import("types.sig");
const index_catalog = @import("index_catalog.sig");
const collation_module = @import("collation.sig");
const information_schema = @import("information_schema.sig");
const storage = @import("storage.sig");
const numeric = @import("numeric.sig");
const temporal = @import("temporal.sig");
const jsonb = @import("jsonb.sig");
const sequence = @import("sequence.sig");
const time_of_day = @import("time_of_day.sig");
const bit_string = @import("bit_string.sig");
const array = @import("array.sig");
const range = @import("range.sig");
const network = @import("network.sig");
const routine_catalog = @import("routine_catalog.sig");
const record_module = @import("record.sig");
const row_versions = @import("row_versions.sig");
const dropped_columns = @import("dropped_columns.sig");
const catalog_objects = @import("catalog_objects.sig");
const LargePages = @import("large_object_pages.sig");
const text_search = @import("text_search.sig");
const value_heap = @import("value_heap.sig");
const value_store = @import("value_store.sig");
const compression_store = @import("compression_store.sig");
const Error = types.Error;

fn std_zero(bytes: []const u8) bool {
    for (bytes) |byte| if (byte != 0) return false;
    return true;
}

pub const format_version: u16 = 1;
pub const header_size: usize = 8;
pub const first_oid: u32 = 16384;
/// Private definition code, distinct from the PostgreSQL NUMERIC wire OID.
const mysql_unsigned_type: u32 = 0xffff_fffe;
pub const expr_format_version: u16 = 1;
/// create_table definitions that carry a namespace and table constraints.
pub const definition_format_version: u16 = 2;
/// Definitions with relation kinds, secondary indexes, FOREIGN KEY /
/// EXCLUDE / deferrable constraints, virtual columns, view queries,
/// inheritance and partitioning (written only when needed: older
/// definitions keep versions 1 and 2 byte for byte).
pub const extensions_format_version: u16 = 3;
pub const constraint_identity_format_version: u16 = 4;
pub const primary_index_identity_format_version: u16 = 5;
pub const default_identity_format_version: u16 = 6;
/// ddl-dml (wave 4): version 6 plus constraint flag bits 3, NOT VALID (a
/// CHECK or FOREIGN KEY whose existing rows were not checked), and 4, NOT
/// ENFORCED (one never checked). Written only when a constraint has either:
/// older definitions stay byte-identical. The catalog lane (wave 6) adds
/// flag bit 5, MATCH FULL (foreign keys only), under the same version and
/// rule: a log without MATCH FULL keys is unchanged.
pub const not_valid_format_version: u16 = 7;
/// ddl-alter (wave 5): version 7 plus, after the version-5 fields, one
/// entry per column: flags u8 (1 collation, 2 NOT NULL constraint name, 4
/// domain), then collation OID u32 (a user base type's column: its type
/// modifier with bit 31 set, round 22), name (len u8 + bytes) and domain OID
/// u32 as flagged. Written only when some column has one of them: older
/// definitions stay byte-identical.
pub const column_extension_format_version: u16 = 8;
/// Domains lane (B11 wave 6): version 8 whose columns may be enum values:
/// an enum column's type code is anyenum (3500), an enum array column's
/// enum_array_type, and the typmod is the enum type's OID. The version-8
/// column entries are always present (all flags may be 0). Written only
/// for a table with such a column: older definitions stay byte-identical.
pub const enum_column_format_version: u16 = 9;
/// 16-bit column numbers and counts (see the header): written only for a
/// definition whose numbers do not fit a byte.
pub const wide_format_version: u16 = 10;
/// Table inheritance (regress lane): version 10 (wide numbers) plus, after
/// the version-8 column entries, the INHERITS parents after the first
/// (count u8 + OIDs u32), one byte per column (1: inherited only, not
/// local; 2: its NOT NULL constraint inherited only; 4: its NOT NULL
/// constraint NO INHERIT) and one byte per written constraint (1: NO INHERIT, 2:
/// inherited only). Written only when a definition has any of them (or
/// no columns at all, which only this format allows): older definitions
/// stay byte-identical.
pub const inheritance_format_version: u16 = 11;
const enum_array_type: u32 = 0xffff_fffc;
/// Range types lane: a user range or multirange value type (or an array of
/// one) in a column definition or a multirange value is this base plus its
/// DataType ordinal (the typmod holds the range type's OID). Columns need
/// definition format 9.
const user_range_type_base: u32 = 0xffff_fe00;

fn userRangeCode(data_type: types.DataType) u32 {
    return user_range_type_base + @intFromEnum(data_type);
}

fn userRangeFromCode(code: u32) ?types.DataType {
    if (code < user_range_type_base or code > user_range_type_base + 0xff) return null;
    const data_type: types.DataType = @enumFromInt(code - user_range_type_base);
    return if (ordinalCoded(data_type)) data_type else null;
}

/// Value types written by their DataType ordinal (user_range_type_base):
/// user ranges and multiranges, and (round 17, types lane) user base
/// types, whose four representations all have pg_type OID 0 (the typmod
/// holds the base type's OID). Arrays of either too.
fn ordinalCoded(data_type: types.DataType) bool {
    const value = types.elementData(data_type) orelse data_type;
    return types.userRangeValue(value) or types.baseFieldTypmod(value) != null;
}

/// A type code of a column, array element or multirange value: a user
/// range or base type's own code, else its PostgreSQL OID.
fn typeCode(data_type: types.DataType) u32 {
    if (ordinalCoded(data_type)) return userRangeCode(data_type);
    return types.typeOid(data_type);
}

pub const Op = enum(u8) { create_table = 1, drop_table = 2, insert = 3, update = 4, delete = 5, catalog_counters = 6, create_sequence = 7, drop_sequence = 8, sequence = 9, truncate = 11, alter_table = 12, create_sequence_cached = 13, alter_sequence = 14, create_schema = 15, drop_schema = 16, catalog_counters_with_constraints = 17, create_owned_schema = 18, create_private_schema = 19, catalog_counters_with_defaults = 20, create_scoped_identity_sequence = 21, create_scoped_sequence = 22, alter_sequence_ownership = 23, create_scoped_serial_sequence = 24,
    // 16-bit table and column numbers (written only when a byte cannot hold them).
    insert_wide = 26, update_wide = 27, delete_wide = 28, catalog_counters_wide = 29, create_sequence_wide = 30, alter_sequence_ownership_wide = 31,
    create_routine = 60, drop_routine = 61, create_trigger = 62, drop_trigger = 63, create_rule = 64, drop_rule = 65, object_create = 70, object_drop = 71, large_object_page = 72, create_routine_extended = 80, create_rule_action = 85, alter_table_rewrite = 105, view_check_option = 115, create_trigger_extended = 120,
    // B11 wave 5 (composite lane): user casts.
    create_cast = 121, drop_cast = 122,
    // B11 wave 6 (routines lane): view options beyond WITH CHECK OPTION.
    view_options = 125,
    // Regression dml lane: a table's storage parameters (reloptions).
    table_options = 157,
    // Regression security lane (round 12): RENAME of a sequence (oid, name).
    rename_sequence = 166,
    // Round 16 (ddl lane): a sequence moved to another schema (oid, namespace).
    sequence_schema = 167,
    // Round 20 (security lane): ALTER SCHEMA ... RENAME TO (oid, name).
    rename_schema = 168 };

fn Unsigned(comptime T: type) type {
    return switch (T) {
        u8 => u8,
        u16 => u16,
        u32, i32 => u32,
        u64, i64 => u64,
        else => @compileError("unsupported change-record integer"),
    };
}

fn put(comptime T: type, out: []u8, value: T) void {
    const Bits = Unsigned(T);
    const bits: Bits = @bitCast(value);
    for (0..@sizeOf(T)) |index| out[index] = @truncate(bits >> @intCast(index * 8));
}

fn get(comptime T: type, input: []const u8) T {
    const Bits = Unsigned(T);
    var bits: Bits = 0;
    for (0..@sizeOf(T)) |index| bits |= @as(Bits, input[index]) << @intCast(index * 8);
    return @bitCast(bits);
}

/// Validates the header and returns the op count.
pub fn opCount(record: []const u8) Error!u32 {
    if (record.len < header_size) return error.InvalidChangeRecord;
    if (get(u16, record[0..2]) != format_version or get(u16, record[2..4]) != 0) return error.UnsupportedLogVersion;
    return get(u32, record[4..8]);
}

/// Appends ops after `used` bytes of `buffer`, writing a header when the
/// record is empty. Nothing is published until finish() returns the new length.
pub const Writer = struct {
    buffer: []u8,
    base: usize,
    used: usize,
    ops: u32 = 0,

    pub fn init(buffer: []u8, used: usize) Error!Writer {
        if (used > buffer.len) return error.TransactionLogCapacity;
        var writer = Writer{ .buffer = buffer, .base = used, .used = used };
        if (used == 0) {
            const header = try writer.reserve(header_size);
            put(u16, header[0..2], format_version);
            put(u16, header[2..4], 0);
            put(u32, header[4..8], 0);
        } else if (used < header_size) return error.InvalidChangeRecord;
        return writer;
    }

    fn reserve(self: *Writer, count: usize) Error![]u8 {
        if (count > self.buffer.len - self.used) return error.TransactionLogCapacity;
        const out = self.buffer[self.used..][0..count];
        self.used += count;
        return out;
    }

    pub fn int(self: *Writer, comptime T: type, value: T) Error!void {
        put(T, try self.reserve(@sizeOf(T)), value);
    }

    pub fn bytes(self: *Writer, value: []const u8) Error!void {
        @memcpy(try self.reserve(value.len), value);
    }

    pub fn name(self: *Writer, value: []const u8) Error!void {
        try self.int(u8, @intCast(value.len));
        try self.bytes(value);
    }

    /// A column number or count: u16 in a wide (16-bit) layout, else a byte.
    pub fn number(self: *Writer, wide: bool, value: usize) Error!void {
        if (wide) try self.int(u16, @intCast(value)) else try self.int(u8, @intCast(value));
    }

    pub fn op(self: *Writer, tag: Op) Error!void {
        try self.int(u8, @intFromEnum(tag));
        self.ops += 1;
    }

    /// Updates the header count; returns the record's new length.
    pub fn finish(self: *Writer) Error!usize {
        const previous = get(u32, self.buffer[4..8]);
        if (self.ops > 0xffffffff - previous) return error.TransactionLogCapacity;
        put(u32, self.buffer[4..8], previous + self.ops);
        return self.used;
    }
};

const LargePageRecord = struct { key: LargePages.Key, bytes: ?[]const u8 };

/// Version 1, op 72: object OID, page number, and a complete page image.
/// The 0xffff length represents removal of a present page.
pub fn encodeLargeObjectPage(writer: *Writer, key: LargePages.Key, bytes: ?[]const u8) Error!void {
    if (key.oid == 0 or key.page > LargePages.end_page) return error.InvalidParameterValue;
    if (bytes) |data| {
        if (data.len > LargePages.page_bytes or (key.page == LargePages.end_page and data.len != 0))
            return error.InvalidParameterValue;
    }
    try writer.op(.large_object_page);
    try writer.int(u32, key.oid);
    try writer.int(u32, key.page);
    try writer.int(u16, if (bytes) |data| @intCast(data.len) else 0xffff);
    if (bytes) |data| try writer.bytes(data);
}

fn decodeLargeObjectPage(reader: *Reader) Error!LargePageRecord {
    const key: LargePages.Key = .{ .oid = try reader.int(u32), .page = try reader.int(u32) };
    const size = try reader.int(u16);
    if (key.oid == 0 or key.page > LargePages.end_page) return error.InvalidChangeRecord;
    if (size == 0xffff) return .{ .key = key, .bytes = null };
    if (size > LargePages.page_bytes or (key.page == LargePages.end_page and size != 0)) return error.InvalidChangeRecord;
    return .{ .key = key, .bytes = try reader.take(size) };
}

const Reader = struct {
    bytes: []const u8,
    position: usize = header_size,
    /// Where an array or record longer than a cell is rebuilt (value-heap
    /// lane): the replaying database's statement scratch, or the record
    /// buffer's free space when the write path checks a value. Null keeps
    /// the inline-only decoding (ChangeRecordConflict beyond a cell).
    values: ?*types.ValueBytes = null,

    fn take(self: *Reader, count: usize) Error![]const u8 {
        if (count > self.bytes.len - self.position) return error.InvalidChangeRecord;
        const out = self.bytes[self.position..][0..count];
        self.position += count;
        return out;
    }

    fn int(self: *Reader, comptime T: type) Error!T {
        return get(T, try self.take(@sizeOf(T)));
    }

    fn name(self: *Reader) Error![]const u8 {
        const len = try self.int(u8);
        return self.take(len);
    }

    /// Writer.number's counterpart.
    fn number(self: *Reader, wide: bool) Error!u16 {
        return if (wide) self.int(u16) else try self.int(u8);
    }
};

/// An op tag with its 16-bit variant (ops 26, 27, 30, 31) folded into the
/// op it widens: `wide` then marks u16 cell counts or column numbers.
const OpTag = struct { tag: u8, wide: bool = false };

fn readOp(reader: *Reader) Error!OpTag {
    const tag = try reader.int(u8);
    return switch (tag) {
        @intFromEnum(Op.insert_wide) => .{ .tag = @intFromEnum(Op.insert), .wide = true },
        @intFromEnum(Op.update_wide) => .{ .tag = @intFromEnum(Op.update), .wide = true },
        @intFromEnum(Op.alter_sequence_ownership_wide) => .{ .tag = @intFromEnum(Op.alter_sequence_ownership), .wide = true },
        @intFromEnum(Op.create_sequence_wide) => blk: {
            const variant = try reader.int(u8);
            switch (variant) {
                @intFromEnum(Op.create_sequence), @intFromEnum(Op.create_sequence_cached), @intFromEnum(Op.create_scoped_identity_sequence), @intFromEnum(Op.create_scoped_serial_sequence) => {},
                else => return error.InvalidChangeRecord,
            }
            break :blk .{ .tag = variant, .wide = true };
        },
        else => .{ .tag = tag },
    };
}

/// The 16-bit op that widens a row op (prepared envelopes also widen deletes).
fn wideRowOp(tag: Op) Op {
    return switch (tag) {
        .insert => .insert_wide,
        .update => .update_wide,
        .delete => .delete_wide,
        else => unreachable,
    };
}

pub fn ChangeLog(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const overlay_capacity = blk: {
        var capacity: usize = 2;
        const entries: usize = if (config.external_storage)
            (if (config.tx_writes == 0) @max(config.rows_per_table * 2, 64) else config.tx_writes)
        else config.rows_per_table * config.tables;
        while (capacity < entries * 4) capacity *= 2;
        break :blk capacity;
    };
    const RC = routine_catalog.Catalog(config);
    const O = catalog_objects.Objects(config);
    const Column = S.ColumnNumber;
    // A table slot in the validation overlay (wider than a byte past 256 tables).
    const TableSlot = if (config.tables <= 256) u8 else u16;
    return struct {
        // ----- encoding -------------------------------------------------

        /// An object op (B11 wave 3): tag, payload length u32, payload.
        pub fn encodeObject(writer: *Writer, tag: Op, payload: []const u8) Error!void {
            try writer.op(tag);
            try writer.int(u32, @intCast(payload.len));
            try writer.bytes(payload);
        }

        /// A value as replay reads it (decodeValue). The write path checks
        /// every value it logs against that decoder (B12 wave 7, RB-02): a
        /// value replay would reject, or read back as different bytes, fails
        /// the statement with UnreplayableValue (XX000) instead of making the
        /// change log unreplayable after the commit was acknowledged.
        pub fn encodeValue(writer: *Writer, cell: *const V.Cell) Error!void {
            const start = writer.used;
            try encodeValueRaw(writer, cell);
            try checkEncoded(writer, start);
        }

        /// The replay decoder accepts the value written at `start` and, when
        /// the record has room for a second copy, encodes what it decoded to
        /// the same bytes. Fixed-width scalars decode every bit pattern as
        /// written; text-like values check only their length.
        noinline fn checkEncoded(writer: *Writer, start: usize) Error!void {
            const bytes = writer.buffer[start..writer.used];
            switch (bytes[0]) {
                0, 1, 2, 4, 5, 10, 13, 18, 19, 20, 24, 25, 30, 31, 32, 46 => return,
                3, 12, 14, 27 => {
                    if (bytes.len < 5 or get(u32, bytes[1..5]) > config.text_bytes) return error.UnreplayableValue;
                    return;
                },
                else => {},
            }
            // An array or record longer than a cell is rebuilt in the
            // record buffer's free space (value-heap lane); without room the
            // value goes unchecked, as a second copy does below.
            var spare: types.ValueBytes = .{ .bytes = writer.buffer[writer.used..] };
            var reader = Reader{ .bytes = bytes, .position = 0, .values = &spare };
            const decoded = decodeValue(&reader) catch |err| {
                if (err == error.WorkspaceCapacity) return;
                return error.UnreplayableValue;
            };
            if (reader.position != bytes.len) return error.UnreplayableValue;
            if (writer.buffer.len - writer.used - spare.used < bytes.len) return;
            var again = Writer{ .buffer = writer.buffer[writer.used + spare.used ..], .base = 0, .used = 0 };
            encodeValueRaw(&again, &decoded.cell) catch return;
            if (again.used != bytes.len) return error.UnreplayableValue;
            for (again.buffer[0..again.used], bytes) |left, right| if (left != right) return error.UnreplayableValue;
        }

        /// Inner tag bit of value tag 51: a compressed value.
        const packed_flag: u8 = 0x80;

        /// Value tag 51 (value-heap lane): inner tag, u32 length, bytes.
        fn encodeOutOfLine(writer: *Writer, inner: u8, bytes: []const u8) Error!void {
            if (bytes.len > 0xffff_ffff) return error.TransactionLogCapacity;
            try writer.int(u8, 51);
            try writer.int(u8, inner);
            try writer.int(u32, @intCast(bytes.len));
            try writer.bytes(bytes);
        }

        fn encodeValueRaw(writer: *Writer, cell: *const V.Cell) Error!void {
            if (V.outOfLine(cell)) |bytes| {
                const inner: u8 = switch (cell.*) {
                    .text => 3,
                    .jsonb => 11,
                    .bpchar => 12,
                    .bytea => 14,
                    .xml => 27,
                    .tsvector => 28,
                    .tsquery => 29,
                    // A path or polygon longer than a cell: geo's tag 41.
                    .geo => 41,
                    // A long numeric: inner tag 6, dscale and sign first.
                    .numeric => {
                        const number = &cell.numeric;
                        if (bytes.len > 0xffff_ffff) return error.TransactionLogCapacity;
                        try writer.int(u8, 51);
                        try writer.int(u8, 6);
                        try writer.int(u16, number.dscale);
                        try writer.int(u8, @intFromBool(number.negative));
                        try writer.int(u32, @intCast(bytes.len));
                        try writer.bytes(bytes);
                        return;
                    },
                    // Arrays and records longer than a cell keep their
                    // element-wise tags (21, 57, 49): replay rebuilds them;
                    // so do ranges and multiranges (22, 40; round 18).
                    .array, .record, .range, .multirange => 0,
                    // Never stored: a value the heap does not hold is not logged.
                    else => return error.TextCapacity,
                };
                if (inner != 0) {
                    // A compressed value (compression_store.sig): bit 7, and
                    // the zero bytes that end it.
                    const padding = V.packedMark(cell) orelse return encodeOutOfLine(writer, inner, bytes);
                    try writer.int(u8, 51);
                    try writer.int(u8, inner | packed_flag);
                    try writer.int(u16, @intCast(padding));
                    try writer.int(u32, @intCast(bytes.len));
                    return writer.bytes(bytes);
                }
            }
            switch (cell.*) {
                .null_value => try writer.int(u8, 0),
                .integer => |value| {
                    try writer.int(u8, 1);
                    try writer.int(i64, value);
                },
                .boolean => |value| {
                    try writer.int(u8, 2);
                    try writer.int(u8, @intFromBool(value));
                },
                .text => |*text| {
                    try writer.int(u8, 3);
                    try writer.int(u32, @intCast(text.len));
                    try writer.bytes(text.slice());
                },
                .float4 => |value| {
                    try writer.int(u8, 4);
                    try writer.int(u32, @bitCast(value));
                },
                .float8 => |value| {
                    try writer.int(u8, 5);
                    try writer.int(u64, @bitCast(value));
                },
                .numeric => |*value| {
                    try writer.int(u8, 6);
                    try writer.int(u8, @intFromEnum(value.special));
                    try writer.int(u8, @intFromBool(value.negative));
                    try writer.int(u16, value.dscale);
                    for (value.limbs) |limb| try writer.int(u64, limb);
                },
                .date => |value| {
                    try writer.int(u8, 7);
                    try writer.int(i32, value);
                },
                .timestamp => |value| {
                    try writer.int(u8, 8);
                    try writer.int(i64, value);
                },
                .timestamptz => |value| {
                    try writer.int(u8, 9);
                    try writer.int(i64, value);
                },
                .interval => |value| {
                    try writer.int(u8, 10);
                    try writer.int(i32, value.months);
                    try writer.int(i32, value.days);
                    try writer.int(i64, value.us);
                },
                .jsonb => |*document| {
                    try writer.int(u8, 11);
                    try writer.int(u32, @intCast(document.len));
                    try writer.bytes(document.slice());
                },
                .bpchar => |*text| {
                    try writer.int(u8, 12);
                    try writer.int(u32, @intCast(text.len));
                    try writer.bytes(text.slice());
                },
                .uuid => |*bytes| {
                    try writer.int(u8, 13);
                    try writer.bytes(bytes);
                },
                .bytea => |*bytes| {
                    try writer.int(u8, 14);
                    try writer.int(u32, @intCast(bytes.len));
                    try writer.bytes(bytes.slice());
                },
                .time => |value| {
                    try writer.int(u8, 15);
                    try writer.int(i64, value);
                },
                .timetz => |value| {
                    try writer.int(u8, 16);
                    try writer.int(i64, value.us);
                    try writer.int(i32, value.zone);
                },
                .money => |value| {
                    try writer.int(u8, 18);
                    try writer.int(i64, value);
                },
                .bits => |*value| {
                    try writer.int(u8, 17);
                    try writer.int(u32, @intCast(value.len));
                    try writer.bytes(value.slice());
                },
                .pg_lsn => |value| {
                    try writer.int(u8, 19);
                    try writer.int(u64, value);
                },
                .xid8 => |value| {
                    try writer.int(u8, 20);
                    try writer.int(u64, value);
                },
                .tid => |value| {
                    try writer.int(u8, 60);
                    try writer.int(u64, value);
                },
                .inet => |*value| {
                    try writer.int(u8, 23);
                    try writer.bytes(&.{ value.family, value.bits, @intFromBool(value.cidr) });
                    try writer.bytes(&value.address);
                },
                .macaddr => |*value| {
                    try writer.int(u8, 24);
                    try writer.bytes(value);
                },
                // B11 wave 4 (types-ext): value tag 40 (multirange): range
                // type OID, u16 count, then each range as a tag-22 value.
                .multirange => |*set| {
                    const MR = V.Multiranges;
                    try writer.int(u8, 40);
                    try writer.int(u32, typeCode(MR.rangeType(set.slice())));
                    try writer.int(u16, @intCast(MR.count(set.slice())));
                    var it = MR.iterate(set.slice());
                    while (it.nextBytes()) |raw| {
                        const range_cell: V.Cell = .{ .range = V.Text.fromValueBytes(raw) };
                        try encodeValueRaw(writer, &range_cell);
                    }
                },
                // B11 wave 4 (types-ext): value tag 41, validated on replay.
                .geo => |*text| {
                    try writer.int(u8, 41);
                    try writer.int(u32, @intCast(text.len));
                    try writer.bytes(text.slice());
                },
                // B11 wave 4 (types-ext): value tag 46.
                .macaddr8 => |*value| {
                    try writer.int(u8, 46);
                    try writer.bytes(value);
                },
                .xml => |*text| {
                    try writer.int(u8, 27);
                    try writer.int(u32, @intCast(text.len));
                    try writer.bytes(text.slice());
                },
                .pg_internal_char => |value| {
                    try writer.int(u8, 31);
                    try writer.int(u8, value);
                },
                .regtype => |oid| {
                    try writer.int(u8, 30);
                    try writer.int(u32, oid);
                },
                .regproc => |oid| {
                    try writer.int(u8, 32);
                    try writer.int(u32, oid);
                },
                .tsvector, .tsquery => |*text| {
                    try writer.int(u8, if (cell.* == .tsvector) 28 else 29);
                    try writer.int(u32, @intCast(text.len));
                    try writer.bytes(text.slice());
                },
                .point => |value| {
                    try writer.int(u8, 25);
                    try writer.int(u64, @bitCast(value.x));
                    try writer.int(u64, @bitCast(value.y));
                },
                .box => |value| {
                    try writer.int(u8, 26);
                    for ([_]f64{ value.high.x, value.high.y, value.low.x, value.low.y }) |coordinate| try writer.int(u64, @bitCast(coordinate));
                },
                .range => |*span| {
                    const value = V.Ranges.decode(span.slice());
                    try writer.int(u8, 22);
                    try writer.int(u32, types.typeOid(value.subtype));
                    try writer.int(u8, span.slice()[1]);
                    if (!value.empty and !value.lower.infinite) try encodeValueRaw(writer, &value.lower.value);
                    if (!value.empty and !value.upper.infinite) try encodeValueRaw(writer, &value.upper.value);
                },
                // B11 wave 6 (domains lane): value tag 47, an enum value:
                // its enum type's OID u32 and its label's sort key u64.
                .enum_value => |label| {
                    try writer.int(u8, 47);
                    try writer.int(u32, label.type_oid);
                    try writer.int(u64, label.key);
                },
                // B11 wave 5 (composite lane): value tag 57, a record: its
                // type OID u32 (2249 anonymous), field count u8, then per
                // field its type OID u32, typmod i32 and value (no records).
                .record => |*fields| {
                    const bytes = fields.slice();
                    // Tag 49 (B11 wave 6, records lane): the same layout
                    // with record fields (composite type OID or 2249, typmod,
                    // a tag 57 / 49 value); flat records keep tag 57.
                    var nested = false;
                    var probe = V.Records.Reader.init(bytes);
                    var seen: V.Records.Field = .{};
                    while (probe.next(&seen)) nested = nested or seen.data_type == .record;
                    const stamp = record_module.stampOf(bytes);
                    if (stamp.version != 0 or stamp.dropped != 0) {
                        try writer.int(u8, 58);
                        try writer.int(u8, if (stamp.dropped != 0) 3 else 1);
                        try writer.int(u32, stamp.version);
                        if (stamp.dropped != 0) try writer.int(u32, stamp.dropped);
                    }
                    try writer.int(u8, if (nested) 49 else 57);
                    try writer.int(u32, V.Records.typeOf(bytes));
                    try writer.int(u8, @intCast(V.Records.count(bytes)));
                    var reader = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    while (reader.next(&item)) {
                        // A user range or base type field: its ordinal code (round 18,
                        // types lane; its pg_type OID is 0 and replayed as ub_int4).
                        try writer.int(u32, if (item.data_type == .record) types.recordTypeOid(item.typmod) else typeCode(item.data_type));
                        try writer.int(i32, item.typmod);
                        try encodeValueRaw(writer, &item.cell);
                    }
                },
                .array => |*items| {
                    const shape = V.Arrays.shape(items.slice());
                    try writer.int(u8, 21);
                    try writer.int(u32, typeCode(shape.element));
                    // Bit 7: an int2vector / oidvector (added after the
                    // counts 0 to 6, which read as before).
                    try writer.int(u8, @as(u8, @intCast(shape.ndim)) | (if (array.isVector(items.slice())) vector_flag else 0));
                    for (0..shape.ndim) |dim| {
                        try writer.int(u32, shape.dims[dim]);
                        try writer.int(i32, shape.lbounds[dim]);
                    }
                    var reader = V.Arrays.Reader.init(items.slice());
                    var element: V.Cell = undefined;
                    while (reader.next(&element)) try encodeValueRaw(writer, &element);
                },
            }
        }

        /// `reloptions`: the table's storage parameters (Database.rel_options).
        pub fn encodeCreate(writer: *Writer, table: *const S.Table, reloptions: []const u8) Error!void {
            try writer.op(.create_table);
            try writer.int(u32, table.oid);
            try encodeDefinition(writer, table);
            try encodeViewOptions(writer, table, reloptions);
        }

        /// Op 1 with only the constraints `filter.keep(constraint)` holds
        /// (RSBASE11: a foreign key of a reference cycle follows as op 12,
        /// encodeConstraintsAdded). The definition keeps the format version
        /// of the whole table; its constraint list and OIDs shrink alike.
        pub fn encodeCreateKeeping(writer: *Writer, table: *const S.Table, filter: anytype, reloptions: []const u8) Error!void {
            try writer.op(.create_table);
            try writer.int(u32, table.oid);
            try encodeDefinitionWith(writer, table, false, filter);
            try encodeViewOptions(writer, table, reloptions);
        }

        /// Op 12 as ALTER TABLE ... ADD CONSTRAINT logs it: the whole
        /// definition, every column its own source.
        pub fn encodeConstraintsAdded(writer: *Writer, table: *const S.Table, reloptions: []const u8) Error!void {
            var sources: [config.columns]Column = undefined;
            for (sources[0..table.column_count], 0..) |*source, column| source.* = @intCast(column);
            try encodeAlter(writer, table, sources[0..table.column_count], &.{}, reloptions);
        }

        /// Op 115 after a view definition with a check option.
        pub fn encodeViewOptions(writer: *Writer, table: *const S.Table, reloptions: []const u8) Error!void {
            // security_barrier / security_invoker (B11 wave 6): op 125 carries
            // every option; views without them keep op 115 byte for byte.
            if (table.relkind == 'v' and table.view_flags != 0) {
                try writer.op(.view_options);
                try writer.int(u32, table.oid);
                try writer.int(u8, table.check_option);
                try writer.int(u8, table.view_flags);
                return;
            }
            if (table.relkind != 'v' and reloptions.len != 0) return encodeTableOptions(writer, table, reloptions);
            if (table.relkind != 'v' or table.check_option == 0) return;
            try writer.op(.view_check_option);
            try writer.int(u32, table.oid);
            try writer.int(u8, table.check_option);
        }

        /// Op 157: a table's storage parameters and settings (none: no op).
        /// Also written after the rows of an op 105 (round 22).
        pub fn encodeTableOptions(writer: *Writer, table: *const S.Table, reloptions: []const u8) Error!void {
            if (reloptions.len == 0) return;
            try encodeSettings(writer, table, reloptions);
        }

        /// Op 157 of an ALTER TABLE done in place: the whole list after it,
        /// also an empty one.
        pub fn encodeSettings(writer: *Writer, table: *const S.Table, reloptions: []const u8) Error!void {
            try writer.op(.table_options);
            try writer.int(u32, table.oid);
            try writer.int(u8, @intCast(reloptions.len));
            for (reloptions) |byte| try writer.int(u8, byte);
        }

        /// Name, format version, columns and (version 2) namespace and
        /// constraints of a table definition.
        /// A definition text's u16 length prefix: a Config with text_bytes
        /// past 65535 fails the DDL (54000) instead of truncating the length
        /// of a record replay would then reject (B12 wave 7, RB-10).
        fn shortLength(len: usize) Error!u16 {
            if (len > 0xffff) return error.ProgramLimitExceeded;
            return @intCast(len);
        }

        pub fn encodeDefinition(writer: *Writer, table: *const S.Table) Error!void {
            return encodeDefinitionWith(writer, table, false, {});
        }

        /// Whether a definition needs format 10: a column number or count
        /// that does not fit a byte (key and INCLUDE columns are below the
        /// column count; a referenced column belongs to another table).
        fn wideDefinition(table: *const S.Table) bool {
            // Format 11 (inheritance) builds on format 10.
            if (inheritanceDefinition(table)) return true;
            if (table.column_count > 0xff or table.constraint_count > 0xff or table.index_count > 0xff or table.depend_count > 0xff) return true;
            for (table.constraints[0..table.constraint_count]) |*constraint| {
                if (constraint.kind == .foreign) for (constraint.refColumns()) |column| if (column > 0xff) return true;
            }
            return false;
        }

        /// `force_wide`: ALTER sources that need format 10 (encodeAlter).
        /// `filter`: `{}` for every constraint, else `filter.keep(constraint)`
        /// selects those written (encodeCreateKeeping).
        fn encodeDefinitionWith(writer: *Writer, table: *const S.Table, force_wide: bool, filter: anytype) Error!void {
            const filtered = @TypeOf(filter) != void;
            const v11 = inheritanceDefinition(table);
            const wide = force_wide or wideDefinition(table);
            var v9 = wide;
            for (table.columns[0..table.column_count]) |*column| v9 = v9 or enumColumn(column.data_type) or ordinalCoded(column.data_type);
            var v8 = v9;
            for (table.columns[0..table.column_count]) |*column| v8 = v8 or columnExtended(column);
            var v7 = v8;
            for (table.constraints[0..table.constraint_count]) |*constraint| v7 = v7 or constraint.not_valid or constraint.not_enforced or constraint.match_full;
            var v6 = v7;
            for (table.columns[0..table.column_count]) |*column| v6 = v6 or column.default_oid != 0;
            const v5 = v6 or table.primary_index_oid != 0;
            const v4 = v5 or table.primary_constraint_oid != 0 or table.constraint_count != 0;
            const v3 = v4 or S.extended(table);
            const extended = v3 or table.namespace != public_namespace or table.constraint_count != 0;
            try writer.name(table.name.slice());
            try writer.int(u16, if (v11) inheritance_format_version else if (wide) wide_format_version else if (v9) enum_column_format_version else if (v8) column_extension_format_version else if (v7) not_valid_format_version else if (v6) default_identity_format_version else if (v5) primary_index_identity_format_version else if (v4) constraint_identity_format_version else if (v3) extensions_format_version else if (extended) definition_format_version else expr_format_version);
            try writer.number(wide, table.column_count);
            for (table.columns[0..table.column_count]) |*column| {
                try writer.name(column.name.slice());
                try writer.int(u32, if (column.data_type == .mysql_bigint_unsigned) mysql_unsigned_type else if (types.elementData(column.data_type) == .enum_value) enum_array_type else typeCode(column.data_type));
                try writer.int(i32, column.typmod);
                try writer.int(u8, @as(u8, @intFromBool(column.not_null)) | (@as(u8, @intFromBool(column.primary_key)) << 1) | (@as(u8, @intFromEnum(column.default_kind)) << 2) | (@as(u8, @intFromBool(column.virtual)) << 5));
                const text = column.expression.slice();
                try writer.int(u16, try shortLength(text.len));
                try writer.bytes(text);
                if (v6 and text.len != 0) try writer.int(u32, column.default_oid);
            }
            if (!extended) return;
            try writer.int(u32, table.namespace);
            var kept: usize = table.constraint_count;
            if (filtered) {
                kept = 0;
                for (table.constraints[0..table.constraint_count]) |*constraint| kept += @intFromBool(filter.keep(constraint));
            }
            try writer.number(wide, kept);
            for (table.constraints[0..table.constraint_count]) |*constraint| {
                if (filtered and !filter.keep(constraint)) continue;
                try writer.int(u8, @intFromEnum(constraint.kind));
                try writer.name(constraint.name.slice());
                try writer.int(u8, @as(u8, @intFromBool(constraint.nulls_not_distinct)) | (@as(u8, @intFromBool(constraint.deferrable)) << 1) | (@as(u8, @intFromBool(constraint.initially_deferred)) << 2) | (@as(u8, @intFromBool(constraint.not_valid)) << 3) | (@as(u8, @intFromBool(constraint.not_enforced)) << 4) | (@as(u8, @intFromBool(constraint.match_full)) << 5));
                try writer.number(wide, constraint.column_count);
                // An EXCLUDE expression element (round 20) as an index's.
                for (constraint.keyColumns()) |column| try writer.number(wide, if (column != S.expression_key) @as(usize, column) else if (wide) 0xffff else 0xff);
                const text = constraint.expression.slice();
                try writer.int(u16, try shortLength(text.len));
                try writer.bytes(text);
                switch (constraint.kind) {
                    .foreign => {
                        try writer.int(u32, constraint.ref_oid);
                        for (constraint.refColumns()) |column| try writer.number(wide, column);
                        // Bit 7: a temporal (PERIOD) key (tableddl lane).
                        // Bit 6: ON DELETE SET ... (columns), a u8 per key
                        // column after on_update (1: set).
                        const listed = constraint.hasSetColumns();
                        try writer.int(u8, @intFromEnum(constraint.on_delete) | @as(u8, if (constraint.period == 'f') 0x80 else 0) | @as(u8, if (listed) 0x40 else 0));
                        try writer.int(u8, @intFromEnum(constraint.on_update));
                        if (listed) for (constraint.operators[0..constraint.column_count]) |operator| try writer.int(u8, @intFromBool(operator == .overlap));
                    },
                    .exclusion => for (constraint.operators[0..constraint.column_count], 0..) |operator, position| {
                        const period: u8 = if (position != 0) 0 else switch (constraint.period) { 'p' => 0x10, 'u' => 0x20, else => 0 };
                        try writer.int(u8, @intFromEnum(operator) | period);
                    },
                    else => {},
                }
            }
            if (!v3) return;
            try writer.int(u8, table.relkind);
            try writer.number(wide, table.index_count);
            for (table.indexes[0..table.index_count]) |*index| {
                try writer.int(u32, index.oid);
                try writer.name(index.name.slice());
                // Flag 8 (B11 wave 7, functions lane): an operator class
                // byte per key element follows the options; bits 4-6 hold
                // the access method (index_catalog.Method). Definitions
                // without either keep their earlier bytes. Bit 7 marks an
                // invalid index (S.Index.invalid_bit; round 20).
                var classes = false;
                for (index.opclasses[0..index.key_count]) |code| classes = classes or code != 0;
                try writer.int(u8, @as(u8, @intFromBool(index.unique)) | (@as(u8, @intFromBool(index.nulls_not_distinct)) << 1) | (@as(u8, @intFromBool(index.hash)) << 2) |
                    (@as(u8, @intFromBool(classes)) << 3) | (index.method << 4));
                try writer.number(wide, index.key_count);
                for (index.keyColumns()) |column| try writer.number(wide, if (column != S.expression_key) @as(usize, column) else if (wide) 0xffff else 0xff);
                for (index.options[0..index.key_count]) |option| try writer.int(u8, option & S.Index.shown_options);
                if (classes) try writer.bytes(index.opclasses[0..index.key_count]);
                try writer.number(wide, index.include_count);
                for (index.includes[0..index.include_count]) |column| try writer.number(wide, column);
                for ([_][]const u8{ index.expressions.slice(), index.predicate.slice() }) |text| {
                    try writer.int(u16, try shortLength(text.len));
                    try writer.bytes(text);
                }
            }
            const query = table.query.slice();
            try writer.int(u16, @intCast(query.len));
            try writer.bytes(query);
            try writer.int(u8, @intFromBool(table.populated));
            try writer.number(wide, table.depend_count);
            for (table.depends[0..table.depend_count]) |oid| try writer.int(u32, oid);
            try writer.int(u32, table.parent);
            try encodePartition(writer, wide, &table.partition);
            if (v4) {
                try writer.int(u32, table.primary_constraint_oid);
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (filtered and !filter.keep(constraint)) continue;
                    if (constraint.kind != .primary) try writer.int(u32, constraint.oid);
                }
            }
            if (v5) try writer.int(u32, table.primary_index_oid);
            if (v8) for (table.columns[0..table.column_count]) |*column| {
                const flags: u8 = @as(u8, @intFromBool(column.collation != 0)) | (@as(u8, @intFromBool(column.not_null_name.len != 0)) << 1) | (@as(u8, @intFromBool(column.domain != 0)) << 2);
                try writer.int(u8, flags);
                if (column.collation != 0) try writer.int(u32, column.collation);
                if (column.not_null_name.len != 0) try writer.name(column.not_null_name.slice());
                if (column.domain != 0) try writer.int(u32, column.domain);
            };
            if (v11) {
                try writer.int(u8, table.more_parent_count);
                for (table.more_parents[0..table.more_parent_count]) |oid| try writer.int(u32, oid);
                for (0..@as(usize, table.more_parent_count) + 1) |position| try writer.int(u8, table.parent_seqnos[position]);
                for (table.columns[0..table.column_count]) |*column| try writer.int(u8, columnInheritanceFlags(column));
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (filtered and !filter.keep(constraint)) continue;
                    try writer.int(u8, @as(u8, @intFromBool(constraint.no_inherit)) | (@as(u8, @intFromBool(constraint.inherited)) << 1));
                }
            }
        }

        /// A column's format-11 byte: 1 inherited only (attislocal false),
        /// 2 NOT NULL constraint inherited only (conislocal false), 4 NOT
        /// NULL constraint NO INHERIT, 8 NOT NULL constraint NOT VALID.
        fn columnInheritanceFlags(column: *const V.Column) u8 {
            return @as(u8, @intFromBool(column.inherited)) | (@as(u8, @intFromBool(column.not_null_state.inherited_only)) << 1) | (@as(u8, @intFromBool(column.not_null_no_inherit)) << 2) |
                (@as(u8, @intFromBool(column.not_null_state.invalid)) << 3);
        }

        /// Whether a definition needs format 11 (inheritance metadata).
        fn inheritanceDefinition(table: *const S.Table) bool {
            if (table.column_count == 0 or table.more_parent_count != 0) return true;
            for (table.parent_seqnos) |seqno| if (seqno != 0) return true;
            for (table.columns[0..table.column_count]) |*column| if (columnInheritanceFlags(column) != 0) return true;
            for (table.constraints[0..table.constraint_count]) |*constraint| if (constraint.no_inherit or constraint.inherited) return true;
            return false;
        }

        /// An enum or enum-array column (definition format 9).
        fn enumColumn(data_type: types.DataType) bool {
            return data_type == .enum_value or types.elementData(data_type) == .enum_value;
        }

        /// A user range or multirange column (range types lane; format 9).
        fn userRangeColumn(data_type: types.DataType) bool {
            return types.userRangeValue(types.elementData(data_type) orelse data_type);
        }

        /// A column with a format-8 attribute (collation, constraint name, domain).
        fn columnExtended(column: *const V.Column) bool {
            return column.collation != 0 or column.not_null_name.len != 0 or column.domain != 0;
        }

        pub fn encodeCreateSequence(writer: *Writer, seq: anytype, serial: bool) Error!void {
            const scoped = seq.namespace != public_namespace;
            const operation: Op = if (scoped)
                if (seq.owner == 0) .create_scoped_sequence else if (serial) .create_scoped_serial_sequence else .create_scoped_identity_sequence
            else if (seq.spec.cache != 1) .create_sequence_cached else .create_sequence;
            // An owner column past 255: op 30 names the op it widens.
            const wide = seq.owner_column > 0xff;
            if (wide) {
                try writer.op(.create_sequence_wide);
                try writer.int(u8, @intFromEnum(operation));
            } else try writer.op(operation);
            try writer.int(u32, seq.oid);
            try writer.name(seq.name.slice());
            try writer.int(u32, seq.spec.type_oid);
            try writer.int(i64, seq.spec.increment);
            try writer.int(i64, seq.spec.min);
            try writer.int(i64, seq.spec.max);
            try writer.int(i64, seq.spec.start);
            try writer.int(u8, cycleByte(seq.spec));
            try writer.int(u32, seq.owner);
            try writer.number(wide, seq.owner_column);
            if (scoped or seq.spec.cache != 1) try writer.int(i64, seq.spec.cache);
            if (scoped) try writer.int(u32, seq.namespace);
        }

        pub fn encodeCreateSchema(writer: *Writer, schema: anytype) Error!void {
            const owner_field = schema.private_usage or schema.owner != catalog_objects.bootstrap_role;
            try writer.op(if (schema.private_usage) .create_private_schema else if (owner_field) .create_owned_schema else .create_schema);
            try writer.int(u32, schema.oid);
            try writer.name(schema.name.slice());
            if (owner_field) try writer.int(u32, schema.owner);
        }

        pub fn encodeRenameSchema(writer: *Writer, oid: u32, new_name: []const u8) Error!void {
            try writer.op(.rename_schema);
            try writer.int(u32, oid);
            try writer.name(new_name);
        }

        pub fn encodeDropSchema(writer: *Writer, oid: u32) Error!void {
            try writer.op(.drop_schema);
            try writer.int(u32, oid);
        }

        pub fn encodeAlterSequence(writer: *Writer, seq: anytype, ownership_changed: bool) Error!void {
            const wide = ownership_changed and seq.owner_column > 0xff;
            try writer.op(if (wide) .alter_sequence_ownership_wide else if (ownership_changed) .alter_sequence_ownership else .alter_sequence);
            try writer.int(u32, seq.oid);
            try writer.int(u32, seq.spec.type_oid);
            try writer.int(i64, seq.spec.increment);
            try writer.int(i64, seq.spec.min);
            try writer.int(i64, seq.spec.max);
            try writer.int(i64, seq.spec.start);
            try writer.int(u8, cycleByte(seq.spec));
            try writer.int(i64, seq.spec.cache);
            try writer.int(i64, seq.last_value);
            try writer.int(u8, @intFromBool(seq.is_called));
            if (ownership_changed) {
                try writer.int(u32, seq.owner);
                try writer.number(wide, seq.owner_column);
            }
        }

        /// ALTER SEQUENCE / ALTER TABLE ... RENAME TO on a sequence, written
        /// after the alter_sequence record of the same oid.
        pub fn encodeRenameSequence(writer: *Writer, oid: u32, new_name: []const u8) Error!void {
            try writer.op(.rename_sequence);
            try writer.int(u32, oid);
            try writer.name(new_name);
        }

        /// ALTER TABLE ... SET SCHEMA moving an owned sequence, written
        /// after the alter_sequence record of the same oid.
        pub fn encodeSequenceSchema(writer: *Writer, oid: u32, namespace: u32) Error!void {
            try writer.op(.sequence_schema);
            try writer.int(u32, oid);
            try writer.int(u32, namespace);
        }

        pub fn encodeDropSequence(writer: *Writer, oid: u32) Error!void {
            try writer.op(.drop_sequence);
            try writer.int(u32, oid);
        }

        pub fn encodeSequenceValue(writer: *Writer, oid: u32, last_value: i64, called: bool) Error!void {
            try writer.op(.sequence);
            try writer.int(u32, oid);
            try writer.int(i64, last_value);
            try writer.int(u8, @intFromBool(called));
        }

        pub fn encodeDrop(writer: *Writer, oid: u32) Error!void {
            try writer.op(.drop_table);
            try writer.int(u32, oid);
        }

        pub fn encodeTruncate(writer: *Writer, oid: u32) Error!void {
            try writer.op(.truncate);
            try writer.int(u32, oid);
        }

        /// ALTER TABLE: the definition after the statement and how each new
        /// column is obtained from the previous one.
        pub fn encodeAlter(writer: *Writer, table: *const S.Table, sources: []const Column, fills: []const V.Cell, reloptions: []const u8) Error!void {
            try writer.op(.alter_table);
            try writer.int(u32, table.oid);
            const wide = wideSources(table, sources, 0xff);
            try encodeDefinitionWith(writer, table, wide, {});
            for (sources, 0..) |origin, column| {
                try writer.number(wide, sourceCode(wide, origin));
                if (origin == S.added_column) try encodeValue(writer, &fills[column]);
            }
            try encodeViewOptions(writer, table, reloptions);
        }

        /// Format 10 for an ALTER: the definition needs it, or a source
        /// reaches the byte sentinels (`limit`: 0xff for op 12, 0xfe for op
        /// 105, whose 0xfe marks a rewritten column).
        fn wideSources(table: *const S.Table, sources: []const Column, limit: u16) bool {
            if (wideDefinition(table)) return true;
            for (sources) |origin| if (origin != S.added_column and origin >= limit) return true;
            return false;
        }

        /// A source as logged: the old column, or the added-column sentinel.
        fn sourceCode(wide: bool, origin: Column) u16 {
            return if (origin != S.added_column) origin else if (wide) 0xffff else 0xff;
        }

        /// ALTER COLUMN TYPE (op 105): the definition, each new column's
        /// source (0xfe + old index for a rewritten one) and the row count;
        /// encodeRewriteRow follows for each of the `rows` rows.
        pub fn encodeAlterRewrite(writer: *Writer, table: *const S.Table, sources: []const Column, fills: []const V.Cell, rewritten: []const bool, rows: u32) Error!void {
            try writer.op(.alter_table_rewrite);
            try writer.int(u32, table.oid);
            const wide = wideSources(table, sources, 0xfe);
            try encodeDefinitionWith(writer, table, wide, {});
            for (sources, 0..) |origin, column| {
                if (rewritten[column]) {
                    // An added column the rewrite computes (ADD COLUMN ...
                    // AS IDENTITY / GENERATED): 0xfe then 0xff, no fill.
                    try writer.number(wide, if (wide) 0xfffe else 0xfe);
                    try writer.number(wide, sourceCode(wide, origin));
                    continue;
                }
                try writer.number(wide, sourceCode(wide, origin));
                if (origin == S.added_column) try encodeValue(writer, &fills[column]);
            }
            try writer.int(u32, rows);
        }

        /// An op 105 row: its cell count is u16 past 255 cells (the
        /// definition then has more than 255 columns).
        pub fn encodeRewriteRow(writer: *Writer, rowid: u64, cells: []const V.Cell) Error!void {
            try writer.int(u64, rowid);
            try encodeCells(writer, cells, cells.len > 0xff);
        }

        /// Ops 3 / 4, or 26 / 27 for a row of more than 255 cells.
        pub fn encodeRow(writer: *Writer, tag: Op, oid: u32, rowid: u64, cells: []const V.Cell) Error!void {
            const wide = cells.len > 0xff;
            try writer.op(if (wide) wideRowOp(tag) else tag);
            try writer.int(u32, oid);
            try writer.int(u64, rowid);
            try encodeCells(writer, cells, wide);
        }

        fn encodeCells(writer: *Writer, cells: []const V.Cell, wide: bool) Error!void {
            try writer.number(wide, cells.len);
            for (cells) |*cell| try encodeValue(writer, cell);
        }

        /// Prepared DML uses the same typed cell encoding as committed WAL.
        /// Its separate envelope also records before-images for exact replay
        /// against the committed state at the decision or end of recovery.
        pub fn encodePreparedRow(writer: *Writer, tag: Op, oid: u32, rowid: u64, old: []const V.Cell, new: []const V.Cell) Error!void {
            const wide = (tag != .insert and old.len > 0xff) or (tag != .delete and new.len > 0xff);
            try writer.op(if (wide) wideRowOp(tag) else tag);
            try writer.int(u32, oid);
            try writer.int(u64, rowid);
            if (tag != .insert) try encodeCells(writer, old, wide);
            if (tag != .delete) try encodeCells(writer, new, wide);
        }

        pub const PreparedRow = struct {
            tag: Op,
            oid: u32,
            rowid: u64,
            old_count: usize = 0,
            new_count: usize = 0,
        };

        pub const PreparedReader = struct {
            reader: Reader,
            remaining: u32,

            pub fn init(record: []const u8) Error!PreparedReader {
                return .{ .reader = .{ .bytes = record }, .remaining = try opCount(record) };
            }

            pub fn next(self: *PreparedReader, old: *V.Row, new: *V.Row) Error!?PreparedRow {
                if (self.remaining == 0) {
                    if (self.reader.position != self.reader.bytes.len) return error.InvalidChangeRecord;
                    return null;
                }
                const raw = try self.reader.int(u8);
                const tag: Op = switch (raw) {
                    @intFromEnum(Op.insert), @intFromEnum(Op.insert_wide) => .insert,
                    @intFromEnum(Op.update), @intFromEnum(Op.update_wide) => .update,
                    @intFromEnum(Op.delete), @intFromEnum(Op.delete_wide) => .delete,
                    else => return error.InvalidChangeRecord,
                };
                const wide = raw == @intFromEnum(Op.insert_wide) or raw == @intFromEnum(Op.update_wide) or raw == @intFromEnum(Op.delete_wide);
                var row: PreparedRow = .{ .tag = tag, .oid = try self.reader.int(u32), .rowid = try self.reader.int(u64) };
                if (row.oid == 0 or row.rowid == 0 or row.rowid == 0xffffffffffffffff) return error.InvalidChangeRecord;
                if (tag != .insert) row.old_count = try self.readCells(old, wide);
                if (tag != .delete) row.new_count = try self.readCells(new, wide);
                self.remaining -= 1;
                return row;
            }

            fn readCells(self: *PreparedReader, row: *V.Row, wide: bool) Error!usize {
                const count = try self.reader.number(wide);
                if (count == 0 or count > config.columns) return error.InvalidChangeRecord;
                row.* = .{};
                for (row.cells[0..count]) |*cell| cell.* = (try decodeValue(&self.reader)).cell;
                return count;
            }
        };

        pub fn encodeDelete(writer: *Writer, oid: u32, rowid: u64) Error!void {
            try writer.op(.delete);
            try writer.int(u32, oid);
            try writer.int(u64, rowid);
        }

        /// Catalog counters and every live table's next rowid.
        pub fn encodeCounters(writer: *Writer, next_oid: u32, next_constraint_oid: u32, next_default_oid: u32, tables: []const S.Table) Error!void {
            const none: [config.tables]bool = @splat(false);
            return encodeDurableCounters(writer, next_oid, next_constraint_oid, next_default_oid, tables, &none);
        }

        /// encodeCounters without the table slots `skip` marks (temporary
        /// tables, B11 wave 5: nothing durable names them).
        pub fn encodeDurableCounters(writer: *Writer, next_oid: u32, next_constraint_oid: u32, next_default_oid: u32, tables: []const S.Table, skip: *const [config.tables]bool) Error!void {
            return encodeDurableCountersAt(writer, next_oid, next_constraint_oid, next_default_oid, tables, skip, null);
        }

        /// encodeDurableCounters with each table's next rowid as sampled
        /// earlier (`next_rowids`, by slot) instead of its current one: a
        /// checkpoint image pinned at a snapshot (BaseSnapshot.Frozen).
        pub fn encodeDurableCountersAt(writer: *Writer, next_oid: u32, next_constraint_oid: u32, next_default_oid: u32, tables: []const S.Table, skip: *const [config.tables]bool, next_rowids: ?*const [config.tables]u64) Error!void {
            const tag: Op = if (next_default_oid != first_oid) .catalog_counters_with_defaults else
                if (next_constraint_oid != first_oid) .catalog_counters_with_constraints else .catalog_counters;
            // Committed tables only: a dropped or ALTERed slot awaiting
            // reclamation, or an uncommitted one, has no replayed OID.
            var count: u32 = 0;
            for (tables, skip) |*table, skipped| if (S.committedTable(table) and !skipped) {
                count += 1;
            };
            // More than 255 tables: op 29 counts them in u32 (with both OIDs).
            const wide = count > 0xff;
            try writer.op(if (wide) .catalog_counters_wide else tag);
            try writer.int(u32, next_oid);
            if (wide) try writer.int(u32, count) else try writer.int(u8, @intCast(count));
            for (tables, skip, 0..) |*table, skipped, slot| if (S.committedTable(table) and !skipped) {
                try writer.int(u32, table.oid);
                try writer.int(u64, if (next_rowids) |sampled| sampled[slot] else table.next_rowid);
            };
            if (wide or tag != .catalog_counters) try writer.int(u32, next_constraint_oid);
            if (wide or tag == .catalog_counters_with_defaults) try writer.int(u32, next_default_oid);
        }

        // ----- validation overlay ---------------------------------------

        const RowEntry = struct {
            epoch: u32 = 0,
            table: TableSlot = 0,
            live: bool = false,
            has_key: bool = false,
            /// Listed by the current op 105 (each row once, ddl-alter).
            rewritten: bool = false,
            rowid: u64 = 0,
            key_offset: u32 = 0,
        };

        const KeyEntry = struct {
            epoch: u32 = 0,
            table: TableSlot = 0,
            hash: usize = 0,
            rowid: u64 = 0,
        };

        const VTable = struct {
            live: bool = false,
            /// Rows of this slot still come from the database (not recreated).
            base: bool = false,
            mutated: bool = false,
            late_primary: bool = false,
            /// A primary key, with an optional explicit index identity.
            keyed: bool = false,
            primary_index_oid: u32 = 0,
            namespace: u32 = 2200,
            oid: u32 = 0,
            name: V.Name = .{},
            column_count: usize = 0,
            /// The definition's columns: a base table's own (external_schema
            /// reads them in place; the database does not change while a
            /// record validates), or a copy (setVColumns).
            columns: S.PerColumn(V.Column) = if (S.dynamic_schema) &.{} else undefined,
            primary: ?usize = null,
            base_next_rowid: u64 = 0,
            next_rowid: u64 = 0,
            live_rows: usize = 0,
            relkind: u8 = 'r',
            /// Secondary index OIDs of the definition.
            index_count: usize = 0,
            index_oids: [S.index_capacity]u32 = @splat(0),
            constraint_ids: ConstraintIdentities = .{},
        };

        const ConstraintIdentities = struct {
            const Entry = struct { name: V.Name, kind: S.ConstraintKind, oid: u32 };
            primary: u32 = 0,
            count: usize = 0,
            entries: [S.constraint_capacity]Entry = undefined,

            fn from(primary: u32, constraints: []const S.Constraint) ConstraintIdentities {
                var ids: ConstraintIdentities = .{ .primary = primary };
                for (constraints) |*constraint| {
                    if (constraint.kind == .primary) continue;
                    ids.entries[ids.count] = .{ .name = constraint.name, .kind = constraint.kind, .oid = constraint.oid };
                    ids.count += 1;
                }
                return ids;
            }

            fn sameConstraint(ids: *const ConstraintIdentities, constraint: *const S.Constraint) u32 {
                for (ids.entries[0..ids.count]) |*entry| {
                    if (entry.kind == constraint.kind and types.same(entry.name.slice(), constraint.name.slice())) return entry.oid;
                }
                return 0;
            }

            fn has(ids: *const ConstraintIdentities, oid: u32) bool {
                if (ids.primary == oid) return true;
                for (ids.entries[0..ids.count]) |*entry| if (entry.oid == oid) return true;
                return false;
            }
        };

        const VSeq = struct {
            live: bool = false,
            oid: u32 = 0,
            namespace: u32 = public_namespace,
            name: V.Name = .{},
            owner: u32 = 0,
            owner_column: Column = 0,
            identity: bool = false,
        };
        const VSchema = struct { live: bool = false, oid: u32 = 0, owner: u32 = catalog_objects.bootstrap_role, private_usage: bool = false, name: V.Name = .{} };

        const PageOverlay = struct {
            const write_capacity: usize = if (config.tx_writes == 0) @max(config.rows_per_table * 2, 64) else config.tx_writes;
            const cap = @as(usize, write_capacity) * @as(usize, 2);
            const Entry = struct { key: u64 = 0, size: ?u16 = null };
            items: [cap]Entry = undefined,
            active: bool = false,
            live: usize = 0,
            audit: bool = false,

            fn position(self: *const PageOverlay, key: LargePages.Key) Error!usize {
                const id = key.rowId();
                var at: usize = @intCast(((id *% 0x9e3779b97f4a7c15) ^ (id >> 29)) % cap);
                for (0..cap) |_| {
                    if (self.items[at].key == 0 or self.items[at].key == id) return at;
                    at = (at + 1) % cap;
                }
                return error.ChangeRecordConflict;
            }

            fn validate(self: *PageOverlay, page: LargePageRecord, pages: *const LargePages.Pages, catalog_overlay: *const O.Overlay, at: u64) Error!void {
                if (!self.active) {
                    self.items = @splat(.{});
                    self.live = pages.committed_count;
                    self.active = true;
                }
                const length = catalog_overlay.largeObjectLength(page.key.oid) orelse return error.ChangeRecordConflict;
                const found = try self.position(page.key);
                const entry = &self.items[found];
                const existed = if (entry.key == 0) pages.page(page.key, .{ .csn = at }) != null else entry.size != null;
                if (page.bytes) |data| {
                    if (!pageFits(page.key, data.len, length)) return error.ChangeRecordConflict;
                    if (!existed) {
                        if (self.live == pages.capacity()) return error.ChangeRecordConflict;
                        self.live += 1;
                    }
                } else {
                    if (!existed) return error.ChangeRecordConflict;
                    self.live -= 1;
                }
                entry.* = .{ .key = page.key.rowId(), .size = if (page.bytes) |data| @intCast(data.len) else null };
            }

            fn finish(self: *const PageOverlay, db: anytype, catalog_overlay: *const O.Overlay) Error!void {
                if (self.active) {
                    for (&self.items) |*entry| {
                        const size = entry.size orelse continue;
                        const key: LargePages.Key = .{ .oid = @truncate(entry.key >> 32), .page = @truncate(entry.key) };
                        const length = catalog_overlay.largeObjectLength(key.oid) orelse return error.ChangeRecordConflict;
                        if (!pageFits(key, size, length)) return error.ChangeRecordConflict;
                    }
                }
                if (!self.audit) return;
                const pages = &db.large_pages.?;
                const snapshot: storage.Snapshot = .{ .csn = db.csn };
                var may_have_removed_pages = false;
                for (&db.catalog_objects.items) |*object| {
                    if (object.kind != .large_object or !O.visible(object, snapshot)) continue;
                    const after = catalog_overlay.largeObjectLength(object.target);
                    if (after == null or after.? < object.largeObjectLength()) {
                        may_have_removed_pages = true;
                        break;
                    }
                }
                if (!may_have_removed_pages) return;
                var cursor: LargePages.Pages.Cursor = .{};
                var previous_oid: u32 = 0;
                var length: ?u64 = null;
                while (cursor.next(pages, snapshot)) |item| {
                    if (self.active and self.items[try self.position(item.key)].key != 0) continue;
                    if (item.key.oid != previous_oid) {
                        previous_oid = item.key.oid;
                        length = catalog_overlay.largeObjectLength(item.key.oid);
                    }
                    if (!pageFits(item.key, pages.versionBytes(item.version).len, length orelse return error.ChangeRecordConflict))
                        return error.ChangeRecordConflict;
                }
            }
        };

        fn pageFits(key: LargePages.Key, size: usize, length: u64) bool {
            return @as(u64, key.page) * LargePages.page_bytes + size <= length;
        }

        /// Caller-owned replay overlay. Bounded by 2 x rows x tables live
        /// entries (rows touched from the database plus rows created by the
        /// record that are still alive) at <= 50% load. Reset is O(1).
        /// Config.external_write_sets (capacity lane, B12 wave 7): a record
        /// can hold as many rows as the runtime write sets allow, so the
        /// overlay is caller-bound too (bindScratch, scratchBytes) and sized
        /// from the largest transaction or table instead of Config.tx_writes.
        pub const Scratch = struct {
            epoch: u32 = 0,
            rows: if (external_overlay) []RowEntry else [overlay_capacity]RowEntry = if (external_overlay) &.{} else @splat(.{}),
            keys: if (external_overlay) []KeyEntry else [overlay_capacity]KeyEntry = if (external_overlay) &.{} else @splat(.{}),
            tables: [config.tables]VTable = undefined,
            seqs: [config.sequences]VSeq = undefined,
            schemas: [config.schemas]VSchema = undefined,
            /// Routines, triggers and rules (B11 wave 3).
            objects: RC.Overlay = .{},
            /// Catalog objects (catalog-security lane, catalog_objects.sig).
            object_overlay: O.Overlay = .{},
            large_pages: PageOverlay = .{},
            /// Value-heap units the record's out-of-line values need.
            value_units: usize = 0,
            /// external_schema: the columns of the definitions a record
            /// creates or alters, one table's worth inline and more in a
            /// caller pool (bindColumns, sized by the columns of the largest
            /// record, a base image's whole schema for checkpoints). Past it
            /// a record is WorkspaceCapacity (54000) and changes nothing.
            column_inline: if (S.dynamic_schema) [config.columns]V.Column else void = if (S.dynamic_schema) undefined else {},
            column_pool: if (S.dynamic_schema) []V.Column else void = if (S.dynamic_schema) &.{} else {},
            column_used: if (S.dynamic_schema) usize else void = if (S.dynamic_schema) 0 else {},
            inline_used: if (S.dynamic_schema) bool else void = if (S.dynamic_schema) false else {},

            /// Binds the column pool of an external_schema replay overlay.
            pub fn bindColumns(self: *Scratch, columns: []V.Column) void {
                if (comptime !S.dynamic_schema) @compileError("bindColumns requires external_schema");
                self.column_pool = columns;
                self.column_used = 0;
            }
        };

        /// A virtual table's columns become `columns` (create, alter).
        fn setVColumns(scratch: *Scratch, vt: *VTable, columns: []const V.Column) Error!void {
            vt.column_count = columns.len;
            if (comptime !S.dynamic_schema) {
                @memcpy(vt.columns[0..columns.len], columns);
                return;
            }
            const out: []V.Column = if (columns.len <= scratch.column_pool.len - scratch.column_used) pooled: {
                defer scratch.column_used += columns.len;
                break :pooled scratch.column_pool[scratch.column_used..][0..columns.len];
            } else if (!scratch.inline_used) inline_copy: {
                scratch.inline_used = true;
                break :inline_copy scratch.column_inline[0..columns.len];
            } else return error.WorkspaceCapacity;
            @memcpy(out, columns);
            vt.columns = out;
        }

        /// What object ops (routine_catalog.validateOp) may ask the overlay.
        fn ObjectChecks(comptime D: type) type {
            return struct {
                db: D,
                scratch: *Scratch,

                pub fn oidTaken(self: @This(), oid: u32) bool {
                    return oidTakenIn(self.db, self.scratch, oid, 1);
                }

                pub fn tableLive(self: @This(), oid: u32) bool {
                    _ = findVTable(self.scratch, oid) catch return false;
                    return true;
                }

                pub fn namespaceKnown(self: @This(), namespace: u32) bool {
                    return knownNamespace(self.scratch, namespace);
                }

                /// A live composite type (B11 wave 5, composite lane).
                pub fn compositeLive(self: @This(), oid: u32) bool {
                    return rowTypeLive(self.scratch, oid);
                }

                /// A live type a routine signature may name: a composite or
                /// row type, a domain or enum type or an array type of one
                /// (B11 wave 6, domain-routines lane).
                pub fn userTypeLive(self: @This(), oid: u32) bool {
                    return rowTypeLive(self.scratch, oid) or scalarTypeLive(self.scratch, oid) or compositeArrayLive(self.scratch, oid);
                }

                /// A live domain or enum array type (VARIADIC).
                pub fn userArrayTypeLive(self: @This(), oid: u32) bool {
                    const overlay = &self.scratch.object_overlay;
                    return overlay.domainArrayLive(oid) or (oid > first_oid and overlay.enumLive(oid - 1)) or overlay.rangeArrayLive(oid);
                }
            };
        }

        /// A live domain, enum, range or multirange type, or an array type of one;
        /// a live base or shell type or a base type's array type (round 16).
        fn scalarTypeLive(scratch: *const Scratch, oid: u32) bool {
            const overlay = &scratch.object_overlay;
            return overlay.domainTypeLive(oid) or overlay.enumLive(oid) or (oid > first_oid and overlay.enumLive(oid - 1)) or overlay.baseTypeLive(oid) or overlay.rangeTypeLive(oid);
        }

        /// A composite column's type (its typmod) is a live composite type
        /// (B11 wave 5, composite lane).
        fn compositeColumns(scratch: *const Scratch, definition: *const Definition) Error!void {
            for (definition.columns[0..definition.count]) |*column| {
                // A user collation of a column is live (B11 wave 6).
                if (column.collationOid() >= first_oid and !scratch.object_overlay.collationLive(column.collation)) return error.ChangeRecordConflict;
                // An enum column's type (its typmod) is a live enum.
                if (enumColumn(column.data_type) and (column.typmod <= 0 or !scratch.object_overlay.enumLive(@intCast(column.typmod)))) return error.ChangeRecordConflict;
                // A user range column's range type is live (range types lane).
                if (userRangeColumn(column.data_type) and column.typmod > 0 and !scratch.object_overlay.rangeLive(@intCast(column.typmod))) return error.ChangeRecordConflict;
                // A domain column's domain (or domain array type) is live
                // (domains lane, B11 wave 6).
                if (column.domain != 0 and !scratch.object_overlay.domainTypeLive(column.domain)) return error.ChangeRecordConflict;
                if (column.data_type != .record and types.elementData(column.data_type) != .record) continue;
                if (column.typmod <= 0 or !rowTypeLive(scratch, @intCast(column.typmod))) return error.ChangeRecordConflict;
            }
        }

        /// Whether a live table has a column of domain `oid` or of its array
        /// type (domains lane).
        fn domainInUse(scratch: *const Scratch, oid: u32) bool {
            for (&scratch.tables) |*vt| {
                if (!vt.live) continue;
                for (vt.columns[0..vt.column_count]) |*column| {
                    if (column.domain != 0 and (column.domain == oid or column.domain == oid +% 1)) return true;
                    if (enumColumn(column.data_type) and column.typmod == @as(i64, oid)) return true;
                }
            }
            return false;
        }

        /// A live composite type, or the row type of a live table or view
        /// (B11 wave 6, records lane).
        fn rowTypeLive(scratch: *const Scratch, oid: u32) bool {
            if (scratch.object_overlay.compositeLive(oid)) return true;
            const relation = @import("row_types.sig").relationOfRowType(oid) orelse return false;
            for (&scratch.tables) |*vt| if (vt.live and vt.oid == relation) return @import("row_types.sig").hasRowType(vt.relkind);
            return false;
        }

        /// An array type of a live composite type or row type.
        fn compositeArrayLive(scratch: *const Scratch, oid: u32) bool {
            if (@import("row_types.sig").relationOfArrayType(oid) != null) return rowTypeLive(scratch, @import("row_types.sig").elementOfArrayType(oid));
            return oid > first_oid and scratch.object_overlay.compositeLive(oid - 1);
        }

        /// Whether a live table has a column of composite type `oid`.
        fn compositeInUse(scratch: *const Scratch, oid: u32) bool {
            for (&scratch.tables) |*vt| {
                if (!vt.live) continue;
                for (vt.columns[0..vt.column_count]) |*column| {
                    if ((column.data_type == .record or types.elementData(column.data_type) == .record) and column.typmod == @as(i64, oid)) return true;
                }
            }
            return false;
        }

        /// What catalog-object validation asks of the record so far.
        fn ObjectCheck(comptime DB: type) type {
            return struct {
                db: DB,
                scratch: *Scratch,
                next_oid: *u32,

                pub fn objectOidTaken(self: *const @This(), oid: u32, width: u32) bool {
                    return oidTaken(self.db, self.scratch, oid, width);
                }

                pub fn objectRelationNameTaken(self: *const @This(), namespace: u32, name: []const u8) bool {
                    return tableNameTaken(self.scratch, name, namespace);
                }

                pub fn objectSequenceNameTaken(self: *const @This(), namespace: u32, name: []const u8) bool {
                    return sequenceNameTaken(self.scratch, name, namespace);
                }

                pub fn noteObjectOid(self: *const @This(), oid: u32) void {
                    self.next_oid.* = @max(self.next_oid.*, oid + 1);
                }

                /// A live composite or table row type (records lane: the
                /// fields of a composite type).
                pub fn compositeLive(self: *const @This(), oid: u32) bool {
                    return rowTypeLive(self.scratch, oid);
                }

                pub fn objectTableLive(self: *const @This(), oid: u32) bool {
                    return self.objectTableColumns(oid) != null;
                }

                pub fn objectTablePublishable(self: *const @This(), oid: u32) bool {
                    for (&self.scratch.tables) |*table| {
                        if (table.live and table.oid == oid) return catalog_objects.publicationRelationKind(table.relkind);
                    }
                    return false;
                }

                pub fn objectTableColumns(self: *const @This(), oid: u32) ?usize {
                    for (&self.scratch.tables) |*vt| if (vt.live and vt.oid == oid) return vt.column_count;
                    return null;
                }

                pub fn objectSequenceLive(self: *const @This(), oid: u32) bool {
                    for (&self.scratch.seqs) |*vs| if (vs.live and vs.oid == oid) return true;
                    return false;
                }

                /// A live table constraint (COMMENT ON CONSTRAINT, round 3
                /// ddl): a primary key's, another kept constraint's, or a
                /// NOT NULL one's derived OID (Engine.notNullOid).
                pub fn objectConstraintLive(self: *const @This(), oid: u32) bool {
                    if (oid >= 0xc0000000) {
                        const table_oid = first_oid +% ((oid >> 8) & 0x3fffff);
                        const attnum: usize = oid & 0xff;
                        for (&self.scratch.tables) |*vt| if (vt.live and vt.oid == table_oid) {
                            return attnum >= 1 and attnum <= vt.column_count and vt.columns[attnum - 1].not_null;
                        };
                        return false;
                    }
                    for (&self.scratch.tables) |*vt| if (vt.live) {
                        if (vt.constraint_ids.primary == oid) return true;
                        for (vt.constraint_ids.entries[0..vt.constraint_ids.count]) |*entry| if (entry.oid == oid) return true;
                    };
                    return false;
                }

                /// A live index (COMMENT ON INDEX, round 3 ddl).
                pub fn objectIndexLive(self: *const @This(), oid: u32) bool {
                    for (&self.scratch.tables) |*vt| if (vt.live) {
                        if (vt.keyed and S.primaryIndexAlias(vt.oid, vt.keyed, vt.primary_index_oid) == oid) return true;
                        for (vt.index_oids[0..vt.index_count]) |index| if (index == oid) return true;
                        for (vt.constraint_ids.entries[0..vt.constraint_ids.count]) |*entry| {
                            if ((entry.kind == .unique or entry.kind == .exclusion) and index_catalog.uniqueIndexOid(entry.oid) == oid) return true;
                        }
                    };
                    return false;
                }

                /// A live routine or trigger (COMMENT ON FUNCTION / TRIGGER).
                pub fn objectClassLive(self: *const @This(), class: anytype, oid: u32) bool {
                    for (&self.scratch.objects.objects) |*object| if (object.live and object.class == class and object.oid == oid) return true;
                    return false;
                }

                /// A live rule (COMMENT ON RULE).
                pub fn objectRuleLive(self: *const @This(), oid: u32) bool {
                    for (&self.scratch.objects.objects) |*object| if (object.live and object.class == .rule and object.oid == oid) return true;
                    return false;
                }

                pub fn objectPrivateSchemaOwner(self: *const @This(), oid: u32) ?u32 {
                    for (&self.scratch.schemas) |*schema| {
                        if (schema.live and schema.private_usage and schema.oid == oid) return schema.owner;
                    }
                    return null;
                }

                pub fn objectSchemaLive(self: *const @This(), oid: u32) bool {
                    if (oid == 11 or oid == 99 or oid == public_namespace or oid == 13000) return true;
                    for (&self.scratch.schemas) |*vs| if (vs.live and vs.oid == oid) return true;
                    return false;
                }
            };
        }

        const SequenceDefinition = struct { oid: u32, name: V.Name, spec: sequence.Spec, owner: u32, owner_column: Column, namespace: u32 = public_namespace };

        /// `wide`: op 30 (a u16 owner column).
        fn decodeCreateSequence(reader: *Reader, tag: u8, wide: bool) Error!SequenceDefinition {
            var out: SequenceDefinition = .{ .oid = try reader.int(u32), .name = .{}, .spec = .{}, .owner = 0, .owner_column = 0 };
            const seq_name = try reader.name();
            if (!validName(seq_name)) return error.InvalidChangeRecord;
            out.name.len = seq_name.len;
            @memcpy(out.name.bytes[0..seq_name.len], seq_name);
            out.spec.type_oid = try reader.int(u32);
            out.spec.increment = try reader.int(i64);
            out.spec.min = try reader.int(i64);
            out.spec.max = try reader.int(i64);
            out.spec.start = try reader.int(i64);
            const cycle = try reader.int(u8);
            if (!validCycleByte(cycle)) return error.InvalidChangeRecord;
            setCycleByte(&out.spec, cycle);
            out.owner = try reader.int(u32);
            out.owner_column = std.math.cast(Column, try reader.number(wide)) orelse return error.ChangeRecordConflict;
            if (tag == @intFromEnum(Op.create_sequence_cached)) {
                out.spec.cache = try reader.int(i64);
                if (out.spec.cache <= 1) return error.InvalidChangeRecord;
            } else if (tag == @intFromEnum(Op.create_scoped_identity_sequence) or tag == @intFromEnum(Op.create_scoped_sequence) or
                tag == @intFromEnum(Op.create_scoped_serial_sequence))
            {
                out.spec.cache = try reader.int(i64);
                out.namespace = try reader.int(u32);
                if (out.spec.cache < 1 or out.namespace < first_oid) return error.InvalidChangeRecord;
                if (tag == @intFromEnum(Op.create_scoped_sequence)) {
                    if (out.owner != 0 or out.owner_column != 0) return error.InvalidChangeRecord;
                } else if (out.owner == 0) return error.InvalidChangeRecord;
            }
            const spec = out.spec;
            if ((spec.type_oid != 20 and spec.type_oid != 21 and spec.type_oid != 23) or spec.increment == 0 or spec.min >= spec.max or spec.start < spec.min or spec.start > spec.max)
                return error.InvalidChangeRecord;
            return out;
        }

        /// The cycle byte of ops 7, 13, 14 and their kin: bit 0 CYCLE; bits
        /// 1-2 the sequence's own persistence (round 17, additive: 1 logged,
        /// 2 unlogged, 0 none set).
        fn cycleByte(spec: sequence.Spec) u8 {
            const persistence: u8 = switch (spec.persistence) {
                'p' => 1,
                'u' => 2,
                else => 0,
            };
            return @as(u8, @intFromBool(spec.cycle)) | (persistence << 1);
        }

        fn validCycleByte(byte: u8) bool {
            return byte & ~@as(u8, 7) == 0 and byte >> 1 != 3;
        }

        fn setCycleByte(spec: *sequence.Spec, byte: u8) void {
            spec.cycle = byte & 1 == 1;
            spec.persistence = switch (byte >> 1) {
                1 => 'p',
                2 => 'u',
                else => 0,
            };
        }

        fn validSpec(spec: sequence.Spec) bool {
            return (spec.type_oid == 20 or spec.type_oid == 21 or spec.type_oid == 23) and spec.increment != 0 and spec.min < spec.max and
                spec.start >= spec.min and spec.start <= spec.max and spec.cache >= 1;
        }

        /// Op 14 fields after the OID.
        const SequenceState = struct { spec: sequence.Spec, last_value: i64, is_called: bool };

        fn decodeSequenceState(reader: *Reader) Error!SequenceState {
            var out: SequenceState = .{ .spec = .{}, .last_value = 0, .is_called = false };
            out.spec.type_oid = try reader.int(u32);
            out.spec.increment = try reader.int(i64);
            out.spec.min = try reader.int(i64);
            out.spec.max = try reader.int(i64);
            out.spec.start = try reader.int(i64);
            const cycle = try reader.int(u8);
            out.spec.cache = try reader.int(i64);
            out.last_value = try reader.int(i64);
            const called = try reader.int(u8);
            if (!validCycleByte(cycle) or called > 1 or !validSpec(out.spec)) return error.InvalidChangeRecord;
            setCycleByte(&out.spec, cycle);
            out.is_called = called == 1;
            if (out.last_value < out.spec.min or out.last_value > out.spec.max) return error.InvalidChangeRecord;
            return out;
        }

        fn findVSeq(scratch: *Scratch, oid: u32) Error!usize {
            for (&scratch.seqs, 0..) |*seq, index| if (seq.live and seq.oid == oid) return index;
            return error.ChangeRecordConflict;
        }

        /// Relation names, including sequences, are unique per schema.
        fn tableNameTaken(scratch: *const Scratch, name: []const u8, namespace: u32) bool {
            for (&scratch.tables) |*vt| if (vt.live and vt.namespace == namespace and types.same(vt.name.slice(), name)) return true;
            return false;
        }

        fn sequenceNameTaken(scratch: *const Scratch, name: []const u8, namespace: u32) bool {
            for (&scratch.seqs) |*seq| if (seq.live and seq.namespace == namespace and types.same(seq.name.slice(), name)) return true;
            return false;
        }

        fn relationNameTaken(scratch: *const Scratch, name: []const u8, namespace: u32) bool {
            return tableNameTaken(scratch, name, namespace) or sequenceNameTaken(scratch, name, namespace);
        }

        fn nameTaken(scratch: *const Scratch, name: []const u8, namespace: u32) bool {
            return relationNameTaken(scratch, name, namespace) or scratch.object_overlay.userTypeNameTaken(namespace, name);
        }

        fn findVSchema(scratch: *Scratch, oid: u32) Error!usize {
            for (&scratch.schemas, 0..) |*schema, index| if (schema.live and schema.oid == oid) return index;
            return error.ChangeRecordConflict;
        }

        fn overlaps(start: u32, width: u32, oid: u32, oid_width: u32) bool {
            return @as(u64, oid) < @as(u64, start) + width and @as(u64, start) < @as(u64, oid) + oid_width;
        }

        /// Whether [oid, oid + width) meets an OID the record or the database
        /// still holds: a table and its primary-key index, or a
        /// sequence. Database slots count until reclaimed, even uncommitted.
        fn oidTaken(db: anytype, scratch: *const Scratch, oid: u32, width: u32) bool {
            for (&scratch.objects.objects) |*object| if (object.live and overlaps(object.oid, 1, oid, width)) return true;
            return oidTakenIn(db, scratch, oid, width);
        }

        fn oidTakenIn(db: anytype, scratch: *const Scratch, oid: u32, width: u32) bool {
            // Table row types own the OIDs from table_type_base (B11 wave
            // 6, records lane): no record may allocate there.
            if (!@import("row_types.sig").allocatable(oid, width)) return true;
            for (&scratch.tables) |*vt| if (vt.live) {
                if (overlaps(vt.oid, 1, oid, width) or overlaps(S.primaryIndexAlias(vt.oid, vt.keyed, vt.primary_index_oid), 1, oid, width)) return true;
                for (vt.index_oids[0..vt.index_count]) |index_oid| if (overlaps(index_oid, 1, oid, width)) return true;
            };
            for (db.tables[0..]) |*table| if (table.live) for (table.indexes[0..table.index_count]) |*index| {
                if (overlaps(index.oid, 1, oid, width)) return true;
            };
            for (&scratch.seqs) |*vs| if (vs.live and overlaps(vs.oid, 1, oid, width)) return true;
            for (db.tables[0..]) |*table| if (table.live) {
                if (overlaps(table.oid, 1, oid, width) or overlaps(S.primaryIndexOid(table), 1, oid, width)) return true;
            };
            for (&db.seqs) |*seq| if (seq.live and overlaps(seq.oid, 1, oid, width)) return true;
            for (&scratch.schemas) |*vs| if (vs.live and overlaps(vs.oid, 1, oid, width)) return true;
            for (&db.schemas) |*schema| if (schema.live and overlaps(schema.oid, 1, oid, width)) return true;
            if (scratch.object_overlay.oidTaken(oid, width)) return true;
            return false;
        }

        const mask = overlay_capacity - 1;
        const external_overlay = config.external_write_sets;

        /// The overlay's power-of-two size minus one (bound, or inline).
        inline fn maskOf(scratch: *const Scratch) usize {
            return if (comptime external_overlay) scratch.rows.len - 1 else mask;
        }

        fn rowHome(scratch: *const Scratch, table: TableSlot, rowid: u64) usize {
            return storage.mix(rowid ^ (@as(u64, table) << 56)) & maskOf(scratch);
        }

        fn keyHome(scratch: *const Scratch, table: TableSlot, hash: usize) usize {
            return storage.mix(@as(u64, hash) ^ (@as(u64, table) << 56)) & maskOf(scratch);
        }

        /// Overlay entries (rows and keys each) for records of up to
        /// `entries` rows at most half full: a power of two.
        fn scratchCapacity(entries: usize) Error!usize {
            if (entries == 0 or entries > 0x7fffffff) return error.InvalidParameterValue;
            var capacity: usize = 64;
            while (capacity < entries * 4) capacity *= 2;
            return capacity;
        }

        fn alignUp(value: usize, comptime alignment: usize) usize {
            return (value + alignment - 1) & ~@as(usize, alignment - 1);
        }

        /// Bytes bindScratch needs for records of up to `entries` rows.
        pub fn scratchBytes(entries: usize) Error!usize {
            const capacity = try scratchCapacity(entries);
            return capacity * (@sizeOf(RowEntry) + @sizeOf(KeyEntry)) + @alignOf(RowEntry) + @alignOf(KeyEntry);
        }

        /// Binds an external overlay (Config.external_write_sets) to caller
        /// memory and clears it. `entries` is the largest record's row count:
        /// the runtime write-set capacity, or a whole table for a rewrite.
        pub fn bindScratch(scratch: *Scratch, bytes: []u8, entries: usize) Error!void {
            if (comptime !external_overlay) @compileError("bindScratch requires external_write_sets");
            const capacity = try scratchCapacity(entries);
            if (bytes.len < try scratchBytes(entries)) return error.WorkspaceCapacity;
            const base = @intFromPtr(bytes.ptr);
            const rows_at = alignUp(base, @alignOf(RowEntry)) - base;
            const keys_at = alignUp(base + rows_at + capacity * @sizeOf(RowEntry), @alignOf(KeyEntry)) - base;
            const rows: [*]RowEntry = @ptrCast(@alignCast(bytes.ptr + rows_at));
            const keys: [*]KeyEntry = @ptrCast(@alignCast(bytes.ptr + keys_at));
            scratch.rows = rows[0..capacity];
            scratch.keys = keys[0..capacity];
            // An entry counts only with the running epoch, so clearing its
            // epoch is enough; memory that is zero already is not written,
            // so fresh pages stay unbacked until a record needs them.
            for (scratch.rows) |*entry| if (entry.epoch != 0) {
                entry.* = .{};
            };
            for (scratch.keys) |*entry| if (entry.epoch != 0) {
                entry.* = .{};
            };
            scratch.epoch = 0;
        }

        fn findRow(scratch: *Scratch, table: TableSlot, rowid: u64) ?usize {
            var position = rowHome(scratch, table, rowid);
            while (true) {
                const entry = &scratch.rows[position];
                if (entry.epoch != scratch.epoch) return null;
                if (entry.table == table and entry.rowid == rowid) return position;
                position = (position + 1) & maskOf(scratch);
            }
        }

        fn putRow(scratch: *Scratch, value: RowEntry) Error!void {
            if (findRow(scratch, value.table, value.rowid)) |position| {
                scratch.rows[position] = value;
                return;
            }
            var position = rowHome(scratch, value.table, value.rowid);
            var probes: usize = 0;
            while (scratch.rows[position].epoch == scratch.epoch) : (position = (position + 1) & maskOf(scratch)) {
                probes += 1;
                if (probes == scratch.rows.len / 2) return error.ChangeRecordConflict;
            }
            scratch.rows[position] = value;
        }

        fn removeRowAt(scratch: *Scratch, start: usize) void {
            var hole = start;
            var probe = start;
            while (true) {
                probe = (probe + 1) & maskOf(scratch);
                const entry = scratch.rows[probe];
                if (entry.epoch != scratch.epoch) break;
                const distance_entry = (probe -% rowHome(scratch, entry.table, entry.rowid)) & maskOf(scratch);
                if (((probe -% hole) & maskOf(scratch)) <= distance_entry) {
                    scratch.rows[hole] = entry;
                    hole = probe;
                }
            }
            scratch.rows[hole].epoch = scratch.epoch -% 1;
        }

        fn putKey(scratch: *Scratch, table: TableSlot, hash: usize, rowid: u64) Error!void {
            var position = keyHome(scratch, table, hash);
            var probes: usize = 0;
            while (scratch.keys[position].epoch == scratch.epoch) : (position = (position + 1) & maskOf(scratch)) {
                probes += 1;
                if (probes == scratch.keys.len / 2) return error.ChangeRecordConflict;
            }
            scratch.keys[position] = .{ .epoch = scratch.epoch, .table = table, .hash = hash, .rowid = rowid };
        }

        fn removeKeyAt(scratch: *Scratch, start: usize) void {
            var hole = start;
            var probe = start;
            while (true) {
                probe = (probe + 1) & maskOf(scratch);
                const entry = scratch.keys[probe];
                if (entry.epoch != scratch.epoch) break;
                const distance_entry = (probe -% keyHome(scratch, entry.table, entry.hash)) & maskOf(scratch);
                if (((probe -% hole) & maskOf(scratch)) <= distance_entry) {
                    scratch.keys[hole] = entry;
                    hole = probe;
                }
            }
            scratch.keys[hole].epoch = scratch.epoch -% 1;
        }

        fn removeKey(scratch: *Scratch, table: TableSlot, hash: usize, rowid: u64) void {
            var position = keyHome(scratch, table, hash);
            while (scratch.keys[position].epoch == scratch.epoch) : (position = (position + 1) & maskOf(scratch)) {
                const entry = &scratch.keys[position];
                if (entry.table == table and entry.hash == hash and entry.rowid == rowid) {
                    removeKeyAt(scratch, position);
                    return;
                }
            }
        }

        /// Removes every overlay entry of a dropped table slot. Backward
        /// shifts only move entries into the current or a later hole, so
        /// re-checking the same position visits every entry.
        fn purge(scratch: *Scratch, table: TableSlot) void {
            var position: usize = 0;
            while (position < scratch.rows.len) {
                const entry = &scratch.rows[position];
                if (entry.epoch == scratch.epoch and entry.table == table) {
                    removeRowAt(scratch, position);
                    continue;
                }
                position += 1;
            }
            position = 0;
            while (position < scratch.keys.len) {
                const entry = &scratch.keys[position];
                if (entry.epoch == scratch.epoch and entry.table == table) {
                    removeKeyAt(scratch, position);
                    continue;
                }
                position += 1;
            }
        }

        // ----- decoding -------------------------------------------------

        const Value = struct { cell: V.Cell, offset: u32 };

        fn decodeValue(reader: *Reader) Error!Value {
            const offset: u32 = @intCast(reader.position);
            const tag = try reader.int(u8);
            const cell: V.Cell = switch (tag) {
                0 => .null_value,
                1 => .{ .integer = try reader.int(i64) },
                2 => blk: {
                    const value = try reader.int(u8);
                    if (value > 1) return error.InvalidChangeRecord;
                    break :blk .{ .boolean = value == 1 };
                },
                51 => try decodeOutOfLine(reader),
                3, 11, 12, 14 => blk: {
                    const len = try reader.int(u32);
                    if (len > config.text_bytes) return error.ChangeRecordConflict;
                    var text: V.Text = .{ .len = len };
                    @memcpy(text.bytes[0..len], try reader.take(len));
                    if (tag == 3) break :blk .{ .text = text };
                    if (tag == 12) break :blk .{ .bpchar = text };
                    if (tag == 14) break :blk .{ .bytea = text };
                    if (!jsonb.validBinary(text.slice(), config.json_depth, config.numeric_digits)) return error.InvalidChangeRecord;
                    break :blk .{ .jsonb = text };
                },
                4 => .{ .float4 = @bitCast(try reader.int(u32)) },
                5 => .{ .float8 = @bitCast(try reader.int(u64)) },
                6 => blk: {
                    const special = try reader.int(u8);
                    const negative = try reader.int(u8);
                    if (special > 3 or negative > 1) return error.InvalidChangeRecord;
                    var out: numeric.Numeric = .{ .special = @enumFromInt(special), .negative = negative == 1, .dscale = try reader.int(u16) };
                    for (&out.limbs) |*limb| limb.* = try reader.int(u64);
                    if (out.dscale > numeric.max_scale or numeric.digitCount(out.coef()) > config.numeric_digits) return error.InvalidChangeRecord;
                    if (out.special != .finite and (out.coef() != 0 or out.dscale != 0 or out.negative)) return error.InvalidChangeRecord;
                    if (out.negative and out.coef() == 0) return error.InvalidChangeRecord;
                    break :blk .{ .numeric = out };
                },
                7 => blk: {
                    const days = try reader.int(i32);
                    if (temporal.finiteDate(days) and !temporal.validDate(days)) return error.InvalidChangeRecord;
                    break :blk .{ .date = days };
                },
                8, 9 => blk: {
                    const us = try reader.int(i64);
                    // AdjustTimestampForTypmod may round up to the end of the
                    // range, as PostgreSQL stores it (B12 wave 7, RB-02).
                    if (temporal.finiteTimestamp(us) and !temporal.validTimestamp(us) and us != temporal.end_timestamp) return error.InvalidChangeRecord;
                    break :blk if (tag == 8) V.Cell{ .timestamp = us } else V.Cell{ .timestamptz = us };
                },
                10 => .{ .interval = .{ .months = try reader.int(i32), .days = try reader.int(i32), .us = try reader.int(i64) } },
                13 => .{ .uuid = (try reader.take(16))[0..16].* },
                15 => blk: {
                    const us = try reader.int(i64);
                    if (!time_of_day.validTime(us)) return error.InvalidChangeRecord;
                    break :blk .{ .time = us };
                },
                18 => .{ .money = try reader.int(i64) },
                19 => .{ .pg_lsn = try reader.int(u64) },
                20 => .{ .xid8 = try reader.int(u64) },
                60 => .{ .tid = try reader.int(u64) },
                21 => try decodeArray(reader, false),
                22 => try decodeRange(reader),
                23 => blk: {
                    const head = try reader.take(3);
                    var value: network.Inet = .{ .family = head[0], .bits = head[1], .cidr = head[2] == 1 };
                    @memcpy(&value.address, try reader.take(16));
                    if ((value.family != 4 and value.family != 6) or value.bits > value.maxBits() or head[2] > 1) return error.InvalidChangeRecord;
                    if (value.family == 4 and !std_zero(value.address[4..])) return error.InvalidChangeRecord;
                    if (value.cidr and !network.maskClean(&value)) return error.InvalidChangeRecord;
                    break :blk .{ .inet = value };
                },
                24 => .{ .macaddr = (try reader.take(6))[0..6].* },
                46 => .{ .macaddr8 = (try reader.take(8))[0..8].* },
                40 => try decodeMultirange(reader),
                57 => try decodeRecord(reader, .{}),
                49 => try decodeNestedRecord(reader, .{}),
                58 => blk: {
                    reader.position -= 1;
                    const stamp = try recordStamp(reader);
                    break :blk switch (try reader.int(u8)) {
                        57 => try decodeRecord(reader, stamp),
                        49 => try decodeNestedRecord(reader, stamp),
                        else => return error.InvalidChangeRecord,
                    };
                },
                47 => blk: {
                    const type_oid = try reader.int(u32);
                    if (type_oid < first_oid) return error.InvalidChangeRecord;
                    break :blk .{ .enum_value = .{ .type_oid = type_oid, .key = try reader.int(u64) } };
                },
                41 => blk: {
                    const len = try reader.int(u32);
                    if (len > config.text_bytes) return error.ChangeRecordConflict;
                    var text: V.Text = .{ .len = len };
                    @memcpy(text.bytes[0..len], try reader.take(len));
                    if (!@import("geometry.sig").valid(text.slice())) return error.InvalidChangeRecord;
                    break :blk .{ .geo = text };
                },
                30 => .{ .regtype = try reader.int(u32) },
                31 => .{ .pg_internal_char = try reader.int(u8) },
                32 => .{ .regproc = try reader.int(u32) },
                28, 29 => blk: {
                    const len = try reader.int(u32);
                    if (len > config.text_bytes) return error.ChangeRecordConflict;
                    var text: V.Text = .{ .len = len };
                    @memcpy(text.bytes[0..len], try reader.take(len));
                    // Only canonical text (what the engine writes) replays.
                    const TS = text_search.TextSearch(config.text_bytes, config.expr_depth);
                    if (tag == 28) {
                        if (!TS.canonicalVector(text.slice())) return error.InvalidChangeRecord;
                        break :blk .{ .tsvector = text };
                    }
                    if (!TS.canonicalQuery(text.slice())) return error.InvalidChangeRecord;
                    break :blk .{ .tsquery = text };
                },
                27 => blk: {
                    const len = try reader.int(u32);
                    if (len > config.text_bytes) return error.ChangeRecordConflict;
                    var text: V.Text = .{ .len = len };
                    @memcpy(text.bytes[0..len], try reader.take(len));
                    break :blk .{ .xml = text };
                },
                25 => blk: {
                    const x: f64 = @bitCast(try reader.int(u64));
                    break :blk .{ .point = .{ .x = x, .y = @bitCast(try reader.int(u64)) } };
                },
                26 => blk: {
                    var coordinates: [4]f64 = undefined;
                    for (&coordinates) |*coordinate| coordinate.* = @bitCast(try reader.int(u64));
                    // box_in keeps the high corner first.
                    if (coordinates[0] < coordinates[2] or coordinates[1] < coordinates[3]) return error.InvalidChangeRecord;
                    break :blk .{ .box = .{ .high = .{ .x = coordinates[0], .y = coordinates[1] }, .low = .{ .x = coordinates[2], .y = coordinates[3] } } };
                },
                17 => blk: {
                    const bits = try reader.int(u32);
                    if (bits > V.BitString.max_bits) return error.ChangeRecordConflict;
                    var value: V.BitString = .{ .len = bits };
                    const count = bit_string.byteLength(bits);
                    @memcpy(value.bytes[0..count], try reader.take(count));
                    if (!value.padded()) return error.InvalidChangeRecord;
                    break :blk .{ .bits = value };
                },
                16 => blk: {
                    const us = try reader.int(i64);
                    const zone = try reader.int(i32);
                    // Any int zone: AT TIME ZONE keeps displacements past
                    // +-15:59:59 (B12 wave 7, RB-02).
                    if (!time_of_day.validTime(us)) return error.InvalidChangeRecord;
                    break :blk .{ .timetz = .{ .us = us, .zone = zone } };
                },
                else => return error.InvalidChangeRecord,
            };
            return .{ .cell = cell, .offset = offset };
        }

        /// Value tag 51 (value-heap lane): the value stays in the record
        /// (the cell points at it) until replay copies it into the heap. A
        /// writer with a smaller Config.text_bytes may log a value this
        /// build keeps inline: it is copied into the cell.
        fn decodeOutOfLine(reader: *Reader) Error!V.Cell {
            const inner = try reader.int(u8);
            if (inner == 6) {
                // A long numeric: dscale, sign, then base-10^9 limbs.
                const dscale = try reader.int(u16);
                const negative = try reader.int(u8);
                const size: usize = try reader.int(u32);
                const limbs = try reader.take(size);
                if (negative > 1 or !numeric.validLong(limbs, dscale)) return error.InvalidChangeRecord;
                const out = numeric.fromLong(limbs, dscale, negative == 1);
                // The canonical form: a value that fits a cell is inline.
                if (dscale <= numeric.max_scale and numeric.coefficientDigits(&out) <= config.numeric_digits) return error.InvalidChangeRecord;
                if (negative == 1 and limbs.len == 0) return error.InvalidChangeRecord;
                return .{ .numeric = out };
            }
            if (inner & packed_flag != 0) return decodePacked(reader, inner & ~packed_flag);
            const len: usize = try reader.int(u32);
            if (inner != 3 and inner != 11 and inner != 12 and inner != 14 and inner != 27 and inner != 28 and inner != 29 and inner != 41) return error.InvalidChangeRecord;
            const bytes = try reader.take(len);
            if (len > config.max_value_bytes) return error.ChangeRecordConflict;
            if (len > config.text_bytes and comptime config.text_bytes < @sizeOf(usize)) return error.ChangeRecordConflict;
            const text = V.Text.fromValueBytes(bytes);
            return switch (inner) {
                3 => .{ .text = text },
                11 => blk: {
                    if (!jsonb.validBinary(bytes, config.json_depth, config.numeric_digits)) return error.InvalidChangeRecord;
                    break :blk .{ .jsonb = text };
                },
                12 => .{ .bpchar = text },
                14 => .{ .bytea = text },
                28, 29 => blk: {
                    // Only canonical text (what the engine writes) replays.
                    const TS = text_search.TextSearch(config.text_bytes, config.expr_depth);
                    if (inner == 28) {
                        if (!TS.canonicalVector(bytes)) return error.InvalidChangeRecord;
                        break :blk .{ .tsvector = text };
                    }
                    if (!TS.canonicalQuery(bytes)) return error.InvalidChangeRecord;
                    break :blk .{ .tsquery = text };
                },
                41 => blk: {
                    if (!@import("geometry.sig").valid(bytes)) return error.InvalidChangeRecord;
                    break :blk .{ .geo = text };
                },
                else => .{ .xml = text },
            };
        }

        /// A compressed value of value tag 51: its header is checked here,
        /// its data when it is read. The cell carries the packed mark until
        /// the value is in the heap.
        fn decodePacked(reader: *Reader, inner: u8) Error!V.Cell {
            const compression = @import("compression.sig");
            const padding: usize = try reader.int(u16);
            const len: usize = try reader.int(u32);
            const bytes = try reader.take(len);
            if (padding >= len or padding > value_heap.max_padding) return error.InvalidChangeRecord;
            const head = compression.header(bytes[0 .. len - padding]) catch return error.InvalidChangeRecord;
            // A build that keeps longer values in the cell cannot tell a
            // compressed one there.
            if (comptime config.text_bytes < V.packed_mark_end) return error.ChangeRecordConflict;
            if (len <= config.text_bytes or head.raw_len > config.max_value_bytes) return error.ChangeRecordConflict;
            const text = V.Text.fromValueBytes(bytes);
            var cell: V.Cell = switch (inner) {
                3 => .{ .text = text },
                11 => .{ .jsonb = text },
                12 => .{ .bpchar = text },
                14 => .{ .bytea = text },
                27 => .{ .xml = text },
                else => return error.InvalidChangeRecord,
            };
            V.markPacked(&cell, padding);
            return cell;
        }

        /// The replaying database's statement scratch (value-heap lane):
        /// where rows' long arrays and records are rebuilt. Empty without
        /// bound value memory (inline-only decoding).
        fn replayRegion(db: anytype) []u8 {
            if (comptime !@hasField(@TypeOf(db.*), "workspace")) return &.{};
            return db.workspace.query.value_region;
        }

        /// Heap units the out-of-line values of `cells` need (value-heap lane).
        fn outOfLineUnits(cells: []const V.Cell) Error!usize {
            var total: usize = 0;
            for (cells) |*cell| if (V.outOfLine(cell)) |bytes| {
                const units = value_heap.unitsFor(bytes.len) orelse return error.ChangeRecordConflict;
                total = @addWithOverflow(total, units)[0];
            };
            return total;
        }

        /// The row a replayed version stores: its out-of-line values (in
        /// the record) copied into the heap reservation validation made.
        fn ownedReplayRow(db: anytype, row: *const V.Row) Error!*const [config.columns]V.Cell {
            var any = false;
            for (&row.cells) |*cell| if (V.outOfLine(cell) != null) {
                any = true;
            };
            if (!any) return &row.cells;
            db.value_row.cells = row.cells;
            for (&db.value_row.cells) |*cell| cell.* = try ownedReplayCell(db, cell.*);
            return &db.value_row.cells;
        }

        fn ownedReplayCell(db: anytype, cell: V.Cell) Error!V.Cell {
            const bytes = V.outOfLine(&cell) orelse return cell;
            if (db.value_heap.owns(bytes)) return cell;
            const out = db.value_heap.takeReserved(bytes.len) orelse return error.ChangeRecordConflict;
            @memcpy(out, bytes);
            if (V.packedMark(&cell)) |padding| db.value_heap.setPacked(out, padding);
            return V.relocated(&cell, out);
        }

        /// Reserves heap room for every out-of-line value a validated record
        /// writes (collecting once), so applying it cannot run out.
        fn reserveValues(db: anytype, units: usize) Error!void {
            if (units == 0) return;
            const heap = &db.value_heap;
            if (!heap.enabled()) return error.ChangeRecordConflict;
            heap.advance();
            if (heap.reserve(units)) return;
            value_store.Store(config).collect(db);
            if (!heap.reserve(units)) return error.ChangeRecordConflict;
        }

        /// Value tag 21: a scalar element type, at most six dimensions and
        /// exactly the shape's element count, each NULL or of the element's
        /// cell kind; capacity overflow is ChangeRecordConflict.
        /// A non-record field of a record: no record value (tags 57 and 49
        /// are record fields), and an array of records whose elements are
        /// flat (records lane), so decoding never recurses past two levels.
        fn decodeFieldValue(reader: *Reader) Error!V.Cell {
            if (reader.position >= reader.bytes.len) return error.InvalidChangeRecord;
            switch (reader.bytes[reader.position]) {
                57, 58, 49 => return error.InvalidChangeRecord,
                21 => {
                    reader.position += 1;
                    return decodeArray(reader, true);
                },
                else => return (try decodeValue(reader)).cell,
            }
        }

        /// The stamp of value tag 58 at the reader, if one is there, and
        /// (`recordTag`) the tag of the record it belongs to.
        fn recordStamp(reader: *Reader) Error!row_versions.Stamp {
            if (reader.position >= reader.bytes.len or reader.bytes[reader.position] != 58) return .{};
            reader.position += 1;
            const flags = try reader.int(u8);
            if (flags != 1 and flags != 3) return error.InvalidChangeRecord;
            var stamp: row_versions.Stamp = .{ .version = try reader.int(u32) };
            if (flags == 3) stamp.dropped = try reader.int(u32);
            if (stamp.version == 0 and stamp.dropped == 0) return error.InvalidChangeRecord;
            if (flags == 3 and stamp.dropped == 0) return error.InvalidChangeRecord;
            return stamp;
        }

        /// The value tag at the reader, past a record's stamp.
        fn recordTag(reader: *const Reader) ?u8 {
            var at = reader.position;
            if (at < reader.bytes.len and reader.bytes[at] == 58) {
                if (at + 1 >= reader.bytes.len) return null;
                at += if (reader.bytes[at + 1] == 3) 10 else 6;
            }
            return if (at < reader.bytes.len) reader.bytes[at] else null;
        }

        const vector_flag: u8 = 0x80;

        /// Value tag 21. An array of records (records lane: element type
        /// 2249) holds NULLs and tag-57 records, and at the top of a value
        /// tag-49 ones; a record's array field (`nested`) holds flat records
        /// only, which V.validate requires of stored values too.
        fn decodeArray(reader: *Reader, nested: bool) Error!V.Cell {
            const element_code = try reader.int(u32);
            const element = userRangeFromCode(element_code) orelse types.typeFromOid(element_code) orelse return error.InvalidChangeRecord;
            if (types.elementData(element) != null) return error.InvalidChangeRecord;
            const counted = try reader.int(u8);
            const vector = counted & vector_flag != 0;
            var shape: array.Shape = .{ .element = element, .ndim = counted & ~vector_flag };
            if (shape.ndim > array.max_dims or (vector and shape.ndim > 1)) return error.InvalidChangeRecord;
            for (0..shape.ndim) |dim| {
                shape.dims[dim] = try reader.int(u32);
                shape.lbounds[dim] = try reader.int(i32);
                if (shape.dims[dim] == 0) return error.InvalidChangeRecord;
            }
            // An array longer than a cell is rebuilt in the reader's value
            // region (value-heap lane); an element decoded into it is held.
            var result: V.Text = .{};
            var writer = V.Arrays.Writer.beginIn(&result, &shape, reader.values) catch |err| return capacityError(err);
            errdefer writer.discard();
            while (!writer.complete()) {
                // Elements are scalars: no nested arrays (and no recursion).
                if (reader.position < reader.bytes.len and reader.bytes[reader.position] == 21) return error.InvalidChangeRecord;
                const tag = recordTag(reader) orelse return error.InvalidChangeRecord;
                if (tag == 49 and (nested or element != .record)) return error.InvalidChangeRecord;
                if (tag == 57 and element != .record) return error.InvalidChangeRecord;
                writer.hold();
                const item = (try decodeValue(reader)).cell;
                writer.rejoin() catch |err| return capacityError(err);
                if (item != .null_value and @as(V.CellTag, item) != V.cellTag(element)) return error.InvalidChangeRecord;
                writer.append(&item) catch |err| return capacityError(err);
            }
            writer.finish(config.max_value_bytes) catch return error.ChangeRecordConflict;
            if (vector) array.markVector(@constCast(result.slice()), true);
            return .{ .array = result };
        }

        /// A rebuilt value that does not fit: past a cell (no value region)
        /// is ChangeRecordConflict, a full value region WorkspaceCapacity
        /// (callers map it); anything else is a malformed record.
        fn capacityError(err: Error) Error {
            return switch (err) {
                error.TextCapacity => error.ChangeRecordConflict,
                error.WorkspaceCapacity => error.WorkspaceCapacity,
                else => error.InvalidChangeRecord,
            };
        }

        /// Value tag 22: a range subtype, known flags and its finite bounds
        /// of the subtype's cell kind; the range is remade (validated and
        /// canonical) before it is accepted.
        fn decodeRange(reader: *Reader) Error!V.Cell {
            const subtype = types.typeFromOid(try reader.int(u32)) orelse return error.InvalidChangeRecord;
            if (types.rangeOfData(subtype) == null and types.userRangeData(subtype, false) == null) return error.InvalidChangeRecord;
            const flags = try reader.int(u8);
            if (flags & ~@as(u8, 0x1f) != 0) return error.InvalidChangeRecord;
            const R = V.Ranges;
            var lower: R.Bound = .{ .lower = true, .inclusive = flags & range.lower_inclusive_flag != 0 };
            var upper: R.Bound = .{ .lower = false, .inclusive = flags & range.upper_inclusive_flag != 0 };
            const empty = flags & range.empty_flag != 0;
            for ([_]*R.Bound{ &lower, &upper }, [_]u8{ range.lower_infinite_flag, range.upper_infinite_flag }) |bound, infinite| {
                if (empty or flags & infinite != 0) continue;
                // An array bound (tag 21) only for an array subtype (round
                // 15, types lane: a range over int4[]), of its element type.
                const array_subtype = types.elementData(subtype) != null;
                if (reader.position < reader.bytes.len and ((reader.bytes[reader.position] == 21 and !array_subtype) or reader.bytes[reader.position] == 22)) return error.InvalidChangeRecord;
                const cell = (try decodeValue(reader)).cell;
                if (@as(V.CellTag, cell) != V.cellTag(subtype)) return error.InvalidChangeRecord;
                if (array_subtype and V.Arrays.shape(cell.array.slice()).element != types.elementData(subtype).?) return error.InvalidChangeRecord;
                bound.value = cell;
                bound.infinite = false;
            }
            const made = R.make(subtype, lower, upper, empty) catch return error.InvalidChangeRecord;
            var out: V.Text = .{};
            R.encode(&made, &out) catch {
                // A range longer than a cell (round 18, types lane) is
                // rebuilt in the reader's value region, as arrays are.
                const values = reader.values orelse return error.ChangeRecordConflict;
                var sink: V.Arrays.Out = .{ .bytes = values.available(), .wide = true };
                R.encodeOut(&made, &sink) catch |err| return if (err == error.WorkspaceCapacity) err else error.ChangeRecordConflict;
                if (sink.len > config.max_value_bytes) return error.ChangeRecordConflict;
                values.used += sink.len;
                return .{ .range = V.Text.fromValueBytes(sink.slice()) };
            };
            return .{ .range = out };
        }

        /// Value tag 57 (B11 wave 5, composite lane): a record's type OID
        /// (`record` or an allocated OID), a field count and per field a
        /// built-in type OID, a typmod valid for it and a value of its cell
        /// kind (never another record: no recursion). The in-cell record is
        /// rebuilt; capacity overflow is ChangeRecordConflict.
        fn decodeRecord(reader: *Reader, stamp: row_versions.Stamp) Error!V.Cell {
            const type_oid = try reader.int(u32);
            if (type_oid != types.record_oid and type_oid < first_oid) return error.InvalidChangeRecord;
            const count = try reader.int(u8);
            // A record longer than a cell is rebuilt in the reader's value
            // region (value-heap lane); a field decoded into it is held.
            var out: V.Text = .{};
            var builder = V.Records.Builder.beginIn(&out, type_oid, reader.values) catch return error.ChangeRecordConflict;
            errdefer builder.discard();
            builder.stamp = stamp;
            for (0..count) |_| {
                const field_code = try reader.int(u32);
                const data_type = userRangeFromCode(field_code) orelse types.typeFromOid(field_code) orelse return error.InvalidChangeRecord;
                if (data_type == .record or data_type == .void or data_type == .mysql_bigint_unsigned) return error.InvalidChangeRecord;
                const typmod = try reader.int(i32);
                if (!types.validTypeTypmod(config, data_type, typmod)) return error.InvalidChangeRecord;
                builder.hold();
                const cell = try decodeFieldValue(reader);
                builder.rejoin() catch |err| return capacityError(err);
                if (cell != .null_value and @as(V.CellTag, cell) != V.cellTag(data_type)) return error.InvalidChangeRecord;
                const member: V.Column = .{ .data_type = data_type, .typmod = typmod };
                V.validateValue(&member, &cell) catch return error.InvalidChangeRecord;
                builder.append(data_type, typmod, &cell) catch |err| return capacityError(err);
            }
            builder.finish(config.max_value_bytes) catch return error.ChangeRecordConflict;
            return .{ .record = out };
        }

        /// Value tag 49 (B11 wave 6, records lane): a record with record
        /// fields. Each record field names a composite type OID with that
        /// OID as its typmod, or `record` (2249) with typmod -1, and holds
        /// NULL, a flat tag-57 record or another tag-49 record of that type
        /// (any type for `record`). Decoded with an explicit stack of at
        /// most record_depth levels into one output (no recursion).
        noinline fn decodeNestedRecord(reader: *Reader, stamp: row_versions.Stamp) Error!V.Cell {
            const type_oid = try reader.int(u32);
            if (type_oid != types.record_oid and (type_oid < first_oid or type_oid > 0x7fffffff)) return error.InvalidChangeRecord;
            var out: V.Text = .{};
            var builder = V.Records.NestedBuilder.beginIn(&out, type_oid, reader.values) catch return error.ChangeRecordConflict;
            errdefer builder.discard();
            builder.setStamp(stamp);
            var remaining: [config.record_depth]usize = undefined;
            remaining[0] = try reader.int(u8);
            var depth: usize = 1;
            while (depth != 0) {
                if (remaining[depth - 1] == 0) {
                    depth -= 1;
                    if (depth != 0) builder.close() catch return error.ChangeRecordConflict;
                    continue;
                }
                remaining[depth - 1] -= 1;
                const field_oid = try reader.int(u32);
                const typmod = try reader.int(i32);
                const tag = recordTag(reader) orelse return error.InvalidChangeRecord;
                if (userRangeFromCode(field_oid) orelse types.typeFromOid(field_oid)) |data_type| {
                    if (data_type == .record or data_type == .void or data_type == .mysql_bigint_unsigned) return error.InvalidChangeRecord;
                    if (!types.validTypeTypmod(config, data_type, typmod)) return error.InvalidChangeRecord;
                    if (tag == 57 or tag == 49) return error.InvalidChangeRecord;
                    builder.hold();
                    const cell = try decodeFieldValue(reader);
                    builder.rejoin() catch |err| return capacityError(err);
                    if (cell != .null_value and @as(V.CellTag, cell) != V.cellTag(data_type)) return error.InvalidChangeRecord;
                    const member: V.Column = .{ .data_type = data_type, .typmod = typmod };
                    V.validateValue(&member, &cell) catch return error.InvalidChangeRecord;
                    builder.append(data_type, typmod, &cell) catch |err| return capacityError(err);
                    continue;
                }
                // A record field: its type and typmod agree.
                if (field_oid == types.record_oid) {
                    if (typmod != -1) return error.InvalidChangeRecord;
                } else if (field_oid < first_oid or field_oid > 0x7fffffff or typmod != @as(i64, field_oid)) return error.InvalidChangeRecord;
                const field_stamp = try recordStamp(reader);
                switch (tag) {
                    0 => {
                        if (field_stamp.version != 0 or field_stamp.dropped != 0) return error.InvalidChangeRecord;
                        reader.position += 1;
                        const nothing: V.Cell = .null_value;
                        builder.append(.record, typmod, &nothing) catch return error.InvalidChangeRecord;
                    },
                    57 => {
                        reader.position += 1;
                        builder.hold();
                        const cell = try decodeRecord(reader, field_stamp);
                        builder.rejoin() catch |err| return capacityError(err);
                        if (field_oid != types.record_oid and V.Records.typeOf(cell.record.slice()) != field_oid) return error.InvalidChangeRecord;
                        builder.append(.record, typmod, &cell) catch |err| return capacityError(err);
                    },
                    49 => {
                        reader.position += 1;
                        if (depth == config.record_depth) return error.InvalidChangeRecord;
                        const nested_oid = try reader.int(u32);
                        if (field_oid != types.record_oid and nested_oid != field_oid) return error.InvalidChangeRecord;
                        if (nested_oid != types.record_oid and (nested_oid < first_oid or nested_oid > 0x7fffffff)) return error.InvalidChangeRecord;
                        builder.open(typmod, nested_oid) catch |err| return capacityError(err);
                        builder.setStamp(field_stamp);
                        remaining[depth] = try reader.int(u8);
                        depth += 1;
                    },
                    else => return error.InvalidChangeRecord,
                }
            }
            builder.finish(config.max_value_bytes) catch return error.ChangeRecordConflict;
            return .{ .record = out };
        }

        /// Value tag 40: a range type, a count and that many tag-22
        /// ranges; replay rebuilds the multirange and accepts it only when
        /// the record was canonical (sorted, disjoint, non-adjacent).
        fn decodeMultirange(reader: *Reader) Error!V.Cell {
            const range_code = try reader.int(u32);
            const range_type = userRangeFromCode(range_code) orelse types.typeFromOid(range_code) orelse return error.InvalidChangeRecord;
            if (types.isArray(types.typeOfData(range_type)) or types.rangeSubtype(types.typeOfData(range_type)) == null) return error.InvalidChangeRecord;
            const MR = V.Multiranges;
            const total = try reader.int(u16);
            const first = reader.position;
            const spilled = if (reader.values) |values| values.used else 0;
            var set: V.Text = .{};
            var scratch_text: V.Text = .{};
            MR.empty(range_type, &set);
            for (0..total) |_| {
                const cell = try decodeComponent(reader, range_type);
                const component = V.Ranges.decode(cell.range.slice());
                MR.add(&set, &component, &scratch_text) catch |err| {
                    if (err != error.TextCapacity) return error.ChangeRecordConflict;
                    reader.position = first;
                    if (reader.values) |values| values.used = spilled;
                    return decodeLongMultirange(reader, range_type, total);
                };
            }
            if (MR.count(set.slice()) != total) return error.InvalidChangeRecord;
            return .{ .multirange = set };
        }

        /// One tag-22 range of a tag-40 multirange: non-empty, of its
        /// range type's subtype.
        fn decodeComponent(reader: *Reader, range_type: types.DataType) Error!V.Cell {
            if (reader.position >= reader.bytes.len or reader.bytes[reader.position] != 22) return error.InvalidChangeRecord;
            reader.position += 1;
            const cell = try decodeRange(reader);
            const component = V.Ranges.decode(cell.range.slice());
            if (component.empty or V.Ranges.subtypeOf(cell.range.slice()) != types.dataTypeOf(types.rangeSubtype(types.typeOfData(range_type)).?)) return error.InvalidChangeRecord;
            return cell;
        }

        /// A tag-40 multirange longer than a cell (round 18, types lane),
        /// rebuilt in the reader's value region in two passes: the first
        /// checks the ranges are canonical (each after the previous one,
        /// neither overlapping nor touching it) and sizes the result, the
        /// second writes it, each range's own spills above it.
        noinline fn decodeLongMultirange(reader: *Reader, range_type: types.DataType, total: u16) Error!V.Cell {
            const values = reader.values orelse return error.ChangeRecordConflict;
            const first = reader.position;
            const mark = values.used;
            var size: usize = 3;
            var previous: ?V.Ranges.Range = null;
            for (0..total) |_| {
                const cell = try decodeComponent(reader, range_type);
                const component = V.Ranges.decode(cell.range.slice());
                if (previous) |before| if (!(V.Multiranges.follows(&before, &component) catch return error.InvalidChangeRecord)) return error.InvalidChangeRecord;
                previous = component;
                size += V.Multiranges.lengthBytes(cell.range.slice().len) + cell.range.slice().len;
            }
            values.used = mark;
            if (size > config.max_value_bytes) return error.ChangeRecordConflict;
            if (size > values.bytes.len - values.used) return error.WorkspaceCapacity;
            const out = values.bytes[mark..][0..size];
            values.used = mark + size;
            out[0] = @intFromEnum(range_type);
            out[1] = @truncate(total);
            out[2] = @truncate(total >> 8);
            reader.position = first;
            var at: usize = 3;
            for (0..total) |_| {
                const spill = values.used;
                const cell = try decodeComponent(reader, range_type);
                const raw = cell.range.slice();
                const prefix = V.Multiranges.lengthBytes(raw.len);
                V.Multiranges.putLength(out[at..], raw.len);
                @memcpy(out[at + prefix ..][0..raw.len], raw);
                at += prefix + raw.len;
                values.used = spill;
            }
            return .{ .multirange = V.Text.fromValueBytes(out) };
        }

        fn valueAt(record: []const u8, offset: u32) Error!V.Cell {
            var reader = Reader{ .bytes = record, .position = offset };
            return (try decodeValue(&reader)).cell;
        }

        fn sameValue(left: *const V.Cell, right: *const V.Cell) bool {
            if (@as(V.CellTag, left.*) != @as(V.CellTag, right.*)) return false;
            return V.compare(left, right) == 0;
        }

        const Definition = struct {
            oid: u32,
            name: V.Name,
            columns: [config.columns]V.Column,
            count: usize,
            namespace: u32 = public_namespace,
            constraints: [S.constraint_capacity]S.Constraint = undefined,
            constraint_count: usize = 0,
            has_constraint_ids: bool = false,
            primary_constraint_oid: u32 = 0,
            primary_index_oid: u32 = 0,
            extras: S.Extras = .{},
            /// Format 10: 16-bit column numbers (also in the ALTER sources).
            wide: bool = false,

            fn keyed(self: *const Definition) bool {
                for (self.columns[0..self.count]) |*column| if (column.primary_key) return true;
                for (self.constraints[0..self.constraint_count]) |*constraint| if (constraint.kind == .primary) return true;
                return false;
            }
        };

        const public_namespace: u32 = 2200;

        fn validName(value: []const u8) bool {
            // These are decoded identifier bytes, not unquoted SQL tokens.
            // Quoted names preserve case, punctuation and non-ASCII bytes.
            if (value.len == 0 or value.len > config.name_bytes) return false;
            for (value) |byte| if (byte == 0) return false;
            return true;
        }

        fn decodeCreate(reader: *Reader) Error!Definition {
            var out: Definition = .{ .oid = try reader.int(u32), .name = .{}, .columns = @splat(.{}), .count = 0 };
            try decodeDefinition(reader, &out);
            return out;
        }

        /// Version-2 tail: namespace and constraints, each checked against
        /// the decoded columns.
        fn decodeConstraints(reader: *Reader, out: *Definition, version: u16) Error!void {
            const v3 = version >= extensions_format_version;
            out.namespace = try reader.int(u32);
            const wide = out.wide;
            const count = try reader.number(wide);
            if (count > S.constraint_capacity) return error.ChangeRecordConflict;
            var primary_entries: usize = 0;
            var flagged: ?usize = null;
            for (out.columns[0..out.count], 0..) |*column, index| if (column.primary_key) {
                flagged = index;
            };
            for (0..count) |index| {
                var constraint: S.Constraint = .{};
                const kind = try reader.int(u8);
                if (kind < 1 or kind > @as(u8, if (v3) 5 else 3)) return error.InvalidChangeRecord;
                constraint.kind = @enumFromInt(kind);
                const constraint_name = try reader.name();
                if (!validName(constraint_name)) return error.InvalidChangeRecord;
                constraint.name.len = constraint_name.len;
                @memcpy(constraint.name.bytes[0..constraint_name.len], constraint_name);
                for (out.constraints[0..index]) |*previous| if (types.same(previous.name.slice(), constraint.name.slice())) return error.InvalidChangeRecord;
                const flags = try reader.int(u8);
                // Bit 5 (MATCH FULL, foreign keys only) rides the NOT VALID
                // format: older logs never set it.
                if (flags > @as(u8, if (version >= not_valid_format_version) 63 else if (v3) 7 else 1)) return error.InvalidChangeRecord;
                constraint.nulls_not_distinct = flags & 1 != 0;
                constraint.deferrable = flags & 2 != 0;
                constraint.initially_deferred = flags & 4 != 0;
                constraint.not_valid = flags & 8 != 0;
                constraint.not_enforced = flags & 16 != 0;
                constraint.match_full = flags & 32 != 0;
                if (constraint.match_full and constraint.kind != .foreign) return error.InvalidChangeRecord;
                if ((constraint.not_valid or constraint.not_enforced) and constraint.kind != .check and constraint.kind != .foreign) return error.InvalidChangeRecord;
                if (constraint.initially_deferred and !constraint.deferrable) return error.InvalidChangeRecord;
                const key_count = try reader.number(wide);
                if (key_count > out.count and constraint.kind != .exclusion) return error.InvalidChangeRecord;
                if (key_count > S.key_capacity) return error.ChangeRecordConflict;
                constraint.column_count = @intCast(key_count);
                for (0..key_count) |position| {
                    const column = try reader.number(wide);
                    if (constraint.kind == .exclusion and column == @as(usize, if (wide) 0xffff else 0xff)) {
                        constraint.columns[position] = S.expression_key;
                        continue;
                    }
                    if (column >= out.count) return error.InvalidChangeRecord;
                    for (constraint.columns[0..position]) |previous| if (previous == column) return error.InvalidChangeRecord;
                    constraint.columns[position] = @intCast(column);
                }
                const text_len = try reader.int(u16);
                constraint.expression = try decodedText(try reader.take(text_len), constraint.kind == .check);
                switch (constraint.kind) {
                    .check => if (constraint.column_count != 0 or text_len == 0 or constraint.deferrable) return error.InvalidChangeRecord,
                    .unique => if (constraint.column_count == 0 or !includeText(&constraint, out.count)) return error.InvalidChangeRecord,
                    .foreign => {
                        if (constraint.column_count == 0 or text_len != 0 or constraint.nulls_not_distinct) return error.InvalidChangeRecord;
                        constraint.ref_oid = try reader.int(u32);
                        if (constraint.ref_oid < first_oid) return error.InvalidChangeRecord;
                        for (constraint.ref_columns[0..constraint.column_count]) |*referenced| {
                            const column = try reader.number(wide);
                            if (column >= config.columns) return error.InvalidChangeRecord;
                            referenced.* = @intCast(column);
                        }
                        var on_delete = try reader.int(u8);
                        const on_update = try reader.int(u8);
                        if (on_delete & 0x80 != 0) {
                            if (constraint.column_count < 2) return error.InvalidChangeRecord;
                            constraint.period = 'f';
                            on_delete &= 0x7f;
                        }
                        if (on_delete & 0x40 != 0) {
                            on_delete &= 0x3f;
                            var any = false;
                            for (constraint.operators[0..constraint.column_count]) |*operator| {
                                const flag = try reader.int(u8);
                                if (flag > 1) return error.InvalidChangeRecord;
                                operator.* = if (flag == 1) .overlap else .equal;
                                any = any or flag == 1;
                            }
                            if (!any or (on_delete != 3 and on_delete != 4)) return error.InvalidChangeRecord;
                        }
                        if (on_delete > 4 or on_update > 4) return error.InvalidChangeRecord;
                        constraint.on_delete = @enumFromInt(on_delete);
                        constraint.on_update = @enumFromInt(on_update);
                    },
                    .exclusion => {
                        if (constraint.column_count == 0 or constraint.nulls_not_distinct) return error.InvalidChangeRecord;
                        for (constraint.operators[0..constraint.column_count], 0..) |*operator, position| {
                            var code = try reader.int(u8);
                            // WITHOUT OVERLAPS keys (tableddl lane).
                            if (position == 0 and code & 0x30 != 0) {
                                if (code & 0x30 == 0x30 or constraint.column_count < 2) return error.InvalidChangeRecord;
                                constraint.period = if (code & 0x10 != 0) 'p' else 'u';
                                code &= 0x0f;
                            }
                            if (code < 1 or code > 3) return error.InvalidChangeRecord;
                            operator.* = @enumFromInt(code);
                        }
                        // The index definition (round 20; older logs: none).
                        if (!constraint.validExclusion(out.count)) return error.InvalidChangeRecord;
                    },
                    .primary => {
                        primary_entries += 1;
                        if (constraint.column_count == 0 or !includeText(&constraint, out.count) or constraint.nulls_not_distinct) return error.InvalidChangeRecord;
                        // A DEFERRABLE key never flags its column (the
                        // binder marks only an immediate one-column key).
                        if (constraint.column_count == 1 and !constraint.deferrable) {
                            if (flagged != constraint.columns[0]) return error.InvalidChangeRecord;
                        } else {
                            if (flagged != null) return error.InvalidChangeRecord;
                            for (constraint.keyColumns()) |column| if (!out.columns[column].not_null) return error.InvalidChangeRecord;
                        }
                    },
                }
                out.constraints[index] = constraint;
            }
            if (primary_entries > 1) return error.InvalidChangeRecord;
            out.constraint_count = count;
        }

        /// A UNIQUE / PRIMARY KEY constraint's text: its INCLUDE columns, a
        /// little-endian u16 each (S.Constraint.includeColumns), every one
        /// a column of the table.
        fn includeText(constraint: *const S.Constraint, column_count: usize) bool {
            const bytes = constraint.expression.slice();
            if (bytes.len % 2 != 0 or bytes.len / 2 + constraint.column_count > S.key_capacity) return false;
            var position: usize = 0;
            while (position < bytes.len) : (position += 2) {
                if ((@as(usize, bytes[position]) | (@as(usize, bytes[position + 1]) << 8)) >= column_count) return false;
            }
            return true;
        }

        /// A decoded definition text. Past Config.text_bytes it stands in
        /// the record until applying the op moves it to the value heap
        /// (S.definitionText; validation reserved its room).
        fn decodedText(bytes: []const u8, long: bool) Error!V.Text {
            if (bytes.len > config.text_bytes and !long) return error.ChangeRecordConflict;
            return S.definitionText(bytes) catch error.ChangeRecordConflict;
        }

        /// Heap units the long texts of a decoded definition need.
        fn definitionUnits(definition: *Definition) Error!usize {
            const Count = struct {
                fn text(total: *usize, value: *V.Text) Error!void {
                    const units = value_heap.unitsFor(value.len) orelse return error.ChangeRecordConflict;
                    total.* = @addWithOverflow(total.*, units)[0];
                }
            };
            var total: usize = 0;
            try S.longTexts(definition.columns[0..definition.count], definition.constraints[0..definition.constraint_count], definition.extras.indexes[0..definition.extras.index_count], &total, Count.text);
            return total;
        }

        fn ownReplayTexts(db: anytype, definition: *Definition) Error!void {
            const Own = struct {
                fn text(target: @TypeOf(db), value: *V.Text) Error!void {
                    const out = target.value_heap.takeReserved(value.len) orelse return error.ChangeRecordConflict;
                    @memcpy(out, value.slice());
                    value.* = V.Text.fromValueBytes(out);
                }
            };
            try S.longTexts(definition.columns[0..definition.count], definition.constraints[0..definition.constraint_count], definition.extras.indexes[0..definition.extras.index_count], db, Own.text);
        }

        fn decodeText(reader: *Reader, out: anytype) Error!void {
            const length = try reader.int(u16);
            if (length > out.bytes.len) return error.ChangeRecordConflict;
            const text = try reader.take(length);
            out.len = length;
            @memcpy(out.bytes[0..length], text);
        }

        /// Version-3 tail: relation kind, secondary indexes, view query and
        /// dependencies, inheritance parent and partitioning.
        fn decodeExtras(reader: *Reader, out: *Definition) Error!void {
            const extras = &out.extras;
            extras.relkind = try reader.int(u8);
            switch (extras.relkind) {
                'r', 'v', 'm', 'p', 'f' => {},
                else => return error.InvalidChangeRecord,
            }
            const wide = out.wide;
            const index_count = try reader.number(wide);
            if (index_count > S.index_capacity) return error.ChangeRecordConflict;
            extras.index_count = index_count;
            for (extras.indexes[0..index_count], 0..) |*index, position| {
                index.* = .{};
                index.oid = try reader.int(u32);
                if (index.oid < first_oid or index.oid >= 0xfffffffe) return error.InvalidChangeRecord;
                const index_name = try reader.name();
                if (!validName(index_name)) return error.InvalidChangeRecord;
                index.name.len = index_name.len;
                @memcpy(index.name.bytes[0..index_name.len], index_name);
                for (extras.indexes[0..position]) |*previous| {
                    if (previous.oid == index.oid or types.same(previous.name.slice(), index.name.slice())) return error.InvalidChangeRecord;
                }
                const flags = try reader.int(u8);
                index.unique = flags & 1 != 0;
                index.nulls_not_distinct = flags & 2 != 0;
                index.hash = flags & 4 != 0;
                index.method = flags >> 4;
                const method = index.accessMethod();
                if (method >= index_catalog.method_count or (index.hash and method != 0)) return error.InvalidChangeRecord;
                const key_count = try reader.number(wide);
                if (key_count == 0 or key_count > config.columns) return error.InvalidChangeRecord;
                if (key_count > S.key_capacity) return error.ChangeRecordConflict;
                index.key_count = @intCast(key_count);
                // An expression element: 0xff (0xffff in format 10).
                for (index.keys[0..key_count]) |*key| {
                    const column = try reader.number(wide);
                    key.* = if (column == @as(u16, if (wide) 0xffff else 0xff)) S.expression_key else if (column < out.count) @intCast(column) else return error.InvalidChangeRecord;
                }
                @memcpy(index.options[0..index.key_count], try reader.take(index.key_count));
                index.opclasses = @splat(0);
                if (flags & 8 != 0) {
                    @memcpy(index.opclasses[0..index.key_count], try reader.take(index.key_count));
                    var named = false;
                    for (index.opclasses[0..index.key_count]) |code| {
                        if (code >= index_catalog.opclass_count) return error.InvalidChangeRecord;
                        if (!index_catalog.opclassMethod(@enumFromInt(code), @enumFromInt(method), index.hash)) return error.InvalidChangeRecord;
                        named = named or code != 0;
                    }
                    if (!named) return error.InvalidChangeRecord;
                }
                // A catalog-only method: never unique, no ordering options,
                // no INCLUDE columns (checked below with the columns).
                if (method != 0) {
                    if (index.unique) return error.InvalidChangeRecord;
                    for (index.options[0..index.key_count]) |option| if (option != 0) return error.InvalidChangeRecord;
                }
                var expressions: usize = 0;
                for (index.keyColumns(), index.options[0..index.key_count]) |column, option| {
                    if (option > S.Index.shown_options) return error.InvalidChangeRecord;
                    if (column == S.expression_key) expressions += 1 else if (column >= out.count) return error.InvalidChangeRecord;
                }
                for (0..index.key_count) |key| index.setOptions(key, index.options[key]);
                const include_count = try reader.number(wide);
                if (include_count > config.columns) return error.InvalidChangeRecord;
                if (include_count > S.key_capacity) return error.ChangeRecordConflict;
                index.include_count = @intCast(include_count);
                // amcaninclude: gist and spgist take INCLUDE columns (binder).
                if (method != 0 and method != @intFromEnum(index_catalog.Method.gist) and method != @intFromEnum(index_catalog.Method.spgist) and index.include_count != 0) return error.InvalidChangeRecord;
                for (index.includes[0..include_count]) |*include| {
                    const column = try reader.number(wide);
                    if (column >= out.count) return error.InvalidChangeRecord;
                    include.* = @intCast(column);
                }
                index.expressions = try decodedText(try reader.take(try reader.int(u16)), true);
                index.predicate = try decodedText(try reader.take(try reader.int(u16)), true);
                var parts: usize = if (index.expressions.len == 0) 0 else 1;
                for (index.expressions.slice()) |byte| {
                    if (byte == 0) parts += 1;
                }
                if (parts != expressions) return error.InvalidChangeRecord;
                // Unique indexes over expressions (B11 wave 6) and unique
                // partial indexes (B11 wave 7, functions lane: the same
                // layout; binaries before it rejected them) are valid.
                // A hash index has one key element, no ordering options, no
                // INCLUDE columns and is never unique.
                if (index.hash) {
                    if (index.unique or index.key_count != 1 or index.include_count != 0 or index.options[0] != 0) return error.InvalidChangeRecord;
                }
            }
            try decodeText(reader, &extras.query);
            const view = extras.relkind == 'v' or extras.relkind == 'm';
            // A table's text lists its dropped columns (round 22; none in
            // older records).
            if (view != (extras.query.len != 0) and (view or !dropped_columns.validate(extras.query.slice(), out.count))) return error.InvalidChangeRecord;
            const populated = try reader.int(u8);
            if (populated > 1) return error.InvalidChangeRecord;
            extras.populated = populated == 1;
            extras.depend_count = try reader.number(wide);
            if (extras.depend_count > S.depend_capacity) return error.ChangeRecordConflict;
            for (extras.depends[0..extras.depend_count]) |*oid| oid.* = try reader.int(u32);
            extras.parent = try reader.int(u32);
            try decodePartition(reader, wide, extras, out.count);
        }

        /// The partitioning part of a definition. Round 2 (partitioning
        /// lane) writes strategy | 0x80, then the key (element count u8;
        /// per element its column number or the expression sentinel, data
        /// type u8, collation u32, operator class u32), the expression
        /// texts (u16 + bytes), bound kind u8, value count u8, eight range
        /// datum kinds, modulus u32, remainder u32 and the values. Earlier
        /// definitions (strategy without 0x80: one key column, unbounded
        /// flags) still decode.
        fn encodePartition(writer: anytype, wide: bool, partition: *const S.Partition) Error!void {
            try writer.int(u8, @intFromEnum(partition.strategy) | 0x80);
            try writer.int(u8, partition.key_count);
            for (partition.keyColumns(), 0..) |column, position| {
                try writer.number(wide, if (column != S.expression_key) @as(usize, column) else if (wide) 0xffff else 0xff);
                try writer.int(u8, @intFromEnum(partition.key_types[position]));
                try writer.int(u32, partition.collations[position]);
                try writer.int(u32, partition.opclasses[position]);
            }
            const text = partition.expressions.slice();
            try writer.int(u16, try shortLength(text.len));
            try writer.bytes(text);
            try writer.int(u8, @intFromEnum(partition.bound));
            try writer.int(u8, partition.count);
            try writer.bytes(&partition.kinds);
            try writer.int(u32, partition.modulus);
            try writer.int(u32, partition.remainder);
            for (0..partition.count) |position| {
                const cell = partition.value(position);
                try encodeValue(writer, &cell);
            }
        }

        fn decodePartition(reader: *Reader, wide: bool, extras: *S.Extras, column_count: usize) Error!void {
            const partition = &extras.partition;
            partition.* = .{};
            const first = try reader.int(u8);
            if (first & 0x80 == 0) {
                const key = std.math.cast(Column, try reader.number(wide)) orelse return error.InvalidChangeRecord;
                const bound = try reader.int(u8);
                const count = try reader.int(u8);
                const unbounded = try reader.int(u8);
                if (first > 2 or bound > 3 or count > 4 or unbounded > 3) return error.InvalidChangeRecord;
                partition.strategy = @enumFromInt(first);
                partition.bound = @enumFromInt(bound);
                if (partition.strategy != .none) {
                    if (key >= column_count) return error.InvalidChangeRecord;
                    partition.key_count = 1;
                    partition.keys[0] = key;
                }
                for (0..count) |position| {
                    const cell = (try decodeValue(reader)).cell;
                    if (partition.bound == .range and (unbounded >> @intCast(position)) & 1 != 0) {
                        partition.kinds[position] = if (position == 0) 1 else 2;
                    }
                    partition.push(&cell) catch return error.InvalidChangeRecord;
                }
            } else {
                const strategy = first & 0x7f;
                const key_count = try reader.int(u8);
                if (strategy > 3 or key_count > S.partition_keys or (strategy == 0) != (key_count == 0)) return error.InvalidChangeRecord;
                partition.strategy = @enumFromInt(strategy);
                partition.key_count = key_count;
                for (0..key_count) |position| {
                    const raw = try reader.number(wide);
                    const sentinel: usize = if (wide) 0xffff else 0xff;
                    if (raw == sentinel) partition.keys[position] = S.expression_key else {
                        if (raw >= column_count) return error.InvalidChangeRecord;
                        partition.keys[position] = std.math.cast(Column, raw) orelse return error.InvalidChangeRecord;
                    }
                    partition.key_types[position] = @enumFromInt(try reader.int(u8));
                    partition.collations[position] = try reader.int(u32);
                    partition.opclasses[position] = try reader.int(u32);
                }
                try decodeText(reader, &partition.expressions);
                const bound = try reader.int(u8);
                if (bound > 4) return error.InvalidChangeRecord;
                partition.bound = @enumFromInt(bound);
                const count = try reader.int(u8);
                for (&partition.kinds) |*kind| {
                    kind.* = try reader.int(u8);
                    if (kind.* > 2) return error.InvalidChangeRecord;
                }
                partition.modulus = try reader.int(u32);
                partition.remainder = try reader.int(u32);
                for (0..count) |_| {
                    const cell = (try decodeValue(reader)).cell;
                    partition.push(&cell) catch return error.InvalidChangeRecord;
                }
            }
            if ((partition.strategy == .none) != (extras.relkind != 'p')) return error.InvalidChangeRecord;
            if (partition.bound != .none and extras.parent == 0) return error.InvalidChangeRecord;
        }

        fn decodeDefinition(reader: *Reader, out: *Definition) Error!void {
            const table_name = try reader.name();
            if (!validName(table_name)) return error.InvalidChangeRecord;
            out.name.len = table_name.len;
            @memcpy(out.name.bytes[0..table_name.len], table_name);
            const version = try reader.int(u16);
            if (version < expr_format_version or version > inheritance_format_version) return error.UnsupportedLogVersion;
            out.wide = version >= wide_format_version;
            out.count = try reader.number(out.wide);
            // A table without columns: format 11 only.
            if (out.count == 0 and version < inheritance_format_version) return error.InvalidChangeRecord;
            if (out.count > config.columns) return error.ChangeRecordConflict;
            var has_primary = false;
            for (0..out.count) |index| {
                const column_name = try reader.name();
                if (!validName(column_name)) return error.InvalidChangeRecord;
                var column: V.Column = .{ .name = .{ .len = column_name.len } };
                @memcpy(column.name.bytes[0..column_name.len], column_name);
                for (out.columns[0..index]) |*previous|
                    if (types.same(previous.name.slice(), column.name.slice())) return error.InvalidChangeRecord;
                const type_code = try reader.int(u32);
                column.data_type = if (type_code == mysql_unsigned_type) .mysql_bigint_unsigned else if (type_code == enum_array_type and version >= enum_column_format_version)
                    types.arrayData(.enum_value).?
                else if (version >= enum_column_format_version and userRangeFromCode(type_code) != null)
                    userRangeFromCode(type_code).?
                else
                    types.typeFromOid(type_code) orelse return error.UnsupportedLogVersion;
                // Enum columns need format 9 (domains lane).
                if (enumColumn(column.data_type) and version < enum_column_format_version) return error.InvalidChangeRecord;
                column.typmod = try reader.int(i32);
                if (!types.validTypeTypmod(config, column.data_type, column.typmod)) return error.InvalidChangeRecord;
                var flags = try reader.int(u8);
                if (version >= extensions_format_version) {
                    column.virtual = flags & 0x20 != 0;
                    flags &= 0x1f;
                }
                if (flags >> 2 > @intFromEnum(types.DefaultKind.mysql_auto_increment)) return error.InvalidChangeRecord;
                column.not_null = flags & 1 != 0;
                column.primary_key = flags & 2 != 0;
                column.default_kind = @enumFromInt(flags >> 2);
                if (column.data_type == .mysql_bigint_unsigned and column.default_kind != .none)
                    return error.InvalidChangeRecord;
                if (column.primary_key) {
                    if (has_primary or !column.not_null) return error.InvalidChangeRecord;
                    has_primary = true;
                }
                const text_len = try reader.int(u16);
                const needs_text = column.default_kind == .default or column.default_kind == .generated;
                if (needs_text != (text_len != 0)) return error.InvalidChangeRecord;
                column.expression = try decodedText(try reader.take(text_len), true);
                if (version >= default_identity_format_version and needs_text) {
                    column.default_oid = try reader.int(u32);
                    if (!validConstraintOid(column.default_oid)) return error.InvalidChangeRecord;
                    for (out.columns[0..index]) |*previous| {
                        if (previous.default_oid == column.default_oid) return error.InvalidChangeRecord;
                    }
                }
                if ((column.default_kind == .identity_always or column.default_kind == .identity_by_default) and
                    (!column.not_null or (column.data_type != .smallint and column.data_type != .integer32 and column.data_type != .integer)))
                    return error.InvalidChangeRecord;
                if (column.default_kind == .mysql_auto_increment and (!column.primary_key or
                    (column.data_type != .integer32 and column.data_type != .integer))) return error.InvalidChangeRecord;
                out.columns[index] = column;
            }
            for (out.columns[0..out.count]) |*column| if (column.virtual and column.default_kind != .generated) return error.InvalidChangeRecord;
            if (version != expr_format_version) try decodeConstraints(reader, out, version);
            if (version >= extensions_format_version) try decodeExtras(reader, out);
            if (version >= constraint_identity_format_version) {
                out.has_constraint_ids = true;
                out.primary_constraint_oid = try reader.int(u32);
                if (out.keyed()) {
                    if (!validConstraintOid(out.primary_constraint_oid)) return error.InvalidChangeRecord;
                } else if (out.primary_constraint_oid != 0) return error.InvalidChangeRecord;
                for (out.constraints[0..out.constraint_count], 0..) |*constraint, i| {
                    if (constraint.kind == .primary) continue;
                    constraint.oid = try reader.int(u32);
                    if (!validConstraintOid(constraint.oid) or constraint.oid == out.primary_constraint_oid) return error.InvalidChangeRecord;
                    for (out.constraints[0..i]) |*previous| if (constraint.oid == previous.oid) return error.InvalidChangeRecord;
                }
            }
            if (version >= primary_index_identity_format_version) {
                out.primary_index_oid = try reader.int(u32);
                if (version == primary_index_identity_format_version or out.primary_index_oid != 0) {
                    if (!out.keyed() or !validConstraintOid(out.primary_index_oid) or out.primary_index_oid == out.oid) return error.InvalidChangeRecord;
                }
            }
            if (version >= column_extension_format_version) {
                var any = false;
                for (out.columns[0..out.count]) |*column| {
                    const flags = try reader.int(u8);
                    if (flags == 0) continue;
                    if (flags > 7) return error.InvalidChangeRecord;
                    any = true;
                    if (flags & 1 != 0) {
                        column.collation = try reader.int(u32);
                        // A known collation of a collatable column, or the
                        // modifier of a user base type's.
                        if (types.userBaseType(types.typeOfData(column.data_type))) {
                            if (column.userTypmod() < 0) return error.InvalidChangeRecord;
                        } else if (!collation_module.collatable(types.typeOfData(column.data_type)) or !collation_module.storedOid(column.collation)) return error.InvalidChangeRecord;
                    }
                    if (flags & 2 != 0) {
                        const label = try reader.name();
                        if (!validName(label) or label.len > config.name_bytes or !column.not_null) return error.InvalidChangeRecord;
                        column.not_null_name.len = label.len;
                        @memcpy(column.not_null_name.bytes[0..label.len], label);
                    }
                    if (flags & 4 != 0) {
                        column.domain = try reader.int(u32);
                        if (column.domain < first_oid and !information_schema.domainTypeOid(column.domain)) return error.InvalidChangeRecord;
                    }
                }
                if (!any and version == column_extension_format_version) return error.InvalidChangeRecord;
            }
            if (version >= inheritance_format_version) {
                const count = try reader.int(u8);
                if (count > S.more_parent_capacity or (count != 0 and out.extras.parent == 0)) return error.InvalidChangeRecord;
                out.extras.more_parent_count = count;
                for (out.extras.more_parents[0..count]) |*oid| {
                    oid.* = try reader.int(u32);
                    if (oid.* == 0) return error.InvalidChangeRecord;
                }
                for (out.extras.parent_seqnos[0 .. @as(usize, count) + 1]) |*seqno| seqno.* = try reader.int(u8);
                for (out.columns[0..out.count]) |*column| {
                    const flag = try reader.int(u8);
                    if (flag > 15 or (flag & 14 != 0 and !column.not_null) or flag & 6 == 6) return error.InvalidChangeRecord;
                    column.inherited = flag & 1 != 0;
                    column.not_null_state.inherited_only = flag & 2 != 0;
                    column.not_null_no_inherit = flag & 4 != 0;
                    column.not_null_state.invalid = flag & 8 != 0;
                }
                for (out.constraints[0..out.constraint_count]) |*constraint| {
                    const flags = try reader.int(u8);
                    if (flags > 3) return error.InvalidChangeRecord;
                    constraint.no_inherit = flags & 1 != 0;
                    constraint.inherited = flags & 2 != 0;
                }
            }
        }

        pub fn assignDefaultOids(columns: []V.Column, previous: []const V.Column, sources: []const Column, next: *u32) Error!void {
            for (columns, 0..) |*column, index| {
                column.default_oid = 0;
                if (column.default_kind != .default and column.default_kind != .generated) continue;
                if (sources.len != 0 and sources[index] < previous.len) {
                    const old = &previous[sources[index]];
                    if (old.default_kind == column.default_kind and (column.default_kind == .generated or
                        types.same(old.expression.slice(), column.expression.slice()))) column.default_oid = old.default_oid;
                }
                if (column.default_oid == 0) {
                    if (next.* == 0xffffffff) return error.TableCapacity;
                    column.default_oid = next.*;
                    next.* += 1;
                }
            }
        }

        fn resolveDefaultOids(definition: *Definition, previous: []const V.Column, sources: []const Column, next: *u32) Error!void {
            const columns = definition.columns[0..definition.count];
            // A version with persisted identities encodes all expressions.
            for (columns) |*column| {
                if (column.default_oid == 0) continue;
                for (columns) |*other| next.* = @max(next.*, other.default_oid + 1);
                return;
            }
            try assignDefaultOids(columns, previous, sources, next);
        }

        fn validateDefaultOids(scratch: *const Scratch, definition: *const Definition, replaced: ?usize, sources: []const Column) Error!void {
            for (definition.columns[0..definition.count], 0..) |*column, position| {
                if (column.default_oid == 0) continue;
                for (&scratch.tables, 0..) |*table, index| {
                    if (!table.live) continue;
                    for (table.columns[0..table.column_count], 0..) |*prior, prior_position| {
                        if (prior.default_oid != column.default_oid) continue;
                        if (replaced != index or sources[position] != prior_position) return error.ChangeRecordConflict;
                    }
                }
            }
        }

        fn validConstraintOid(oid: u32) bool {
            return oid >= first_oid and oid < 0xffffffff;
        }

        fn resolveConstraintOid(encoded: u32, legacy: bool, saved: u32, next: *u32) Error!u32 {
            if (!legacy) {
                next.* = @max(next.*, encoded + 1);
                return encoded;
            }
            if (saved != 0) return saved;
            if (!validConstraintOid(next.*)) return error.ChangeRecordConflict;
            const oid = next.*;
            next.* += 1;
            return oid;
        }

        fn resolveConstraintOids(definition: *Definition, previous: *const ConstraintIdentities, next: *u32) Error!void {
            const legacy = !definition.has_constraint_ids;
            if (definition.keyed()) {
                definition.primary_constraint_oid = try resolveConstraintOid(definition.primary_constraint_oid, legacy, previous.primary, next);
            }
            for (definition.constraints[0..definition.constraint_count]) |*constraint| {
                if (constraint.kind == .primary) continue;
                constraint.oid = try resolveConstraintOid(constraint.oid, legacy, previous.sameConstraint(constraint), next);
            }
        }

        fn constraintOidTaken(scratch: *const Scratch, oid: u32) bool {
            for (&scratch.tables) |*table| if (table.live and table.constraint_ids.has(oid)) return true;
            return false;
        }

        fn validateConstraintOids(scratch: *const Scratch, definition: *const Definition, previous: *const ConstraintIdentities) Error!void {
            const primary = definition.primary_constraint_oid;
            if (primary != 0 and primary != previous.primary and constraintOidTaken(scratch, primary)) return error.ChangeRecordConflict;
            for (definition.constraints[0..definition.constraint_count]) |*constraint| {
                if (constraint.kind == .primary) continue;
                // RENAME CONSTRAINT keeps the identity under a new name (ddl-dml).
                if (constraint.oid != previous.sameConstraint(constraint) and !previous.has(constraint.oid) and constraintOidTaken(scratch, constraint.oid)) return error.ChangeRecordConflict;
            }
        }

        const pg_catalog_namespace: u32 = 11;

        /// Namespaces a replayed definition may name: public or a live schema,
        /// or pg_catalog (ALTER TABLE ... SET SCHEMA pg_catalog under
        /// allow_system_table_mods).
        fn knownNamespace(scratch: *Scratch, namespace: u32) bool {
            if (namespace == public_namespace or namespace == pg_catalog_namespace) return true;
            _ = findVSchema(scratch, namespace) catch return false;
            return true;
        }

        fn findVTable(scratch: *Scratch, oid: u32) Error!TableSlot {
            for (&scratch.tables, 0..) |*table, index| if (table.live and table.oid == oid) return @intCast(index);
            return error.ChangeRecordConflict;
        }

        /// Decodes `count` values for the table into row, checking types.
        /// `wide`: a u16 cell count (ops 26 / 27, op 105 rows past 255 cells).
        fn decodeRow(reader: *Reader, table: *const VTable, row: *V.Row, key_offset: *u32, value_units: *usize, wide: bool) Error!void {
            const count = try reader.number(wide);
            if (count != table.column_count) return error.ChangeRecordConflict;
            // Each row's long arrays and records are rebuilt afresh (only
            // this row's checks read them).
            if (reader.values) |values| values.used = 0;
            for (0..count) |index| {
                const value = decodeValue(reader) catch |err| return if (err == error.WorkspaceCapacity) error.ChangeRecordConflict else err;
                row.cells[index] = value.cell;
                // Stored values are already typed; integers must fit int4 columns.
                // A jsonpath that is not its own canonical text is corrupt
                // bytes (InvalidChangeRecord); other mismatches conflict.
                // Out-of-line values (tag 51) go to the value heap.
                // A NOT VALID not-null constraint keeps the NULLs from before
                // it (a rewrite's rows, a checkpoint's); the primary checks
                // new ones.
                if (row.cells[index] == .null_value and table.columns[index].not_null_state.invalid) continue;
                V.validateValue(&table.columns[index], &row.cells[index]) catch |err| return if (err == error.InvalidTextRepresentation) error.InvalidChangeRecord else error.ChangeRecordConflict;
                if (table.primary == index) key_offset.* = value.offset;
            }
            value_units.* = @addWithOverflow(value_units.*, try outOfLineUnits(row.cells[0..count]))[0];
        }

        fn rowExists(db: anytype, scratch: *Scratch, table: TableSlot, rowid: u64) bool {
            if (findRow(scratch, table, rowid)) |position| return scratch.rows[position].live;
            const vt = &scratch.tables[table];
            if (!vt.base or rowid >= vt.base_next_rowid) return false;
            const entry = &db.tables[table];
            const slot = S.findRow(entry, rowid) orelse return false;
            return S.visible(entry, slot) != null;
        }

        fn keyTaken(db: anytype, scratch: *Scratch, record: []const u8, table: TableSlot, key: *const V.Cell, exclude: u64) Error!bool {
            const vt = &scratch.tables[table];
            if (vt.base) {
                const entry = &db.tables[table];
                if (S.lookupKey(entry, key)) |slot| {
                    const rowid = entry.rows[slot].rowid;
                    if (rowid != exclude) {
                        const position = findRow(scratch, table, rowid) orelse return true;
                        const touched = &scratch.rows[position];
                        if (touched.live and touched.has_key) {
                            const current = try valueAt(record, touched.key_offset);
                            if (sameValue(&current, key)) return true;
                        }
                    }
                }
            }
            const hash = V.hash(key);
            var position = keyHome(scratch, table, hash);
            while (scratch.keys[position].epoch == scratch.epoch) : (position = (position + 1) & maskOf(scratch)) {
                const entry = &scratch.keys[position];
                if (entry.table != table or entry.hash != hash or entry.rowid == exclude) continue;
                const row = findRow(scratch, table, entry.rowid) orelse continue;
                const current = try valueAt(record, scratch.rows[row].key_offset);
                if (sameValue(&current, key)) return true;
            }
            return false;
        }

        fn noteMutation(table: *VTable) Error!void {
            if (table.late_primary) return error.ChangeRecordConflict;
            table.mutated = true;
        }

        fn rangesOverlap(a: usize, a_len: usize, b: usize, b_len: usize) bool {
            if (a_len == 0 or b_len == 0) return false;
            return if (a <= b) b - a < a_len else a - b < b_len;
        }

        /// Op 105's rows (ddl-alter, wave 5): exactly the table's live rows,
        /// each once, complete and typed by the new definition, with unique
        /// keys. A rewritten key column leaves the database's key index
        /// stale, so the overlay then holds every row and key of the table;
        /// so does a primary key the statement adds (`late`), which the
        /// database's index does not have yet.
        fn validateRewriteRows(db: anytype, scratch: *Scratch, record: []const u8, reader: *Reader, index: TableSlot, rewritten: *const [config.columns]bool, row: *V.Row, extras: *const S.Extras, late: bool) Error!void {
            const vt = &scratch.tables[index];
            var any = false;
            for (rewritten[0..vt.column_count]) |flag| any = any or flag;
            if (!any) return error.InvalidChangeRecord;
            const count = try reader.int(u32);
            if (count != vt.live_rows) return error.ChangeRecordConflict;
            const rekey = if (vt.primary) |column| late or rewritten[column] else false;
            for (scratch.rows[0..]) |*entry| {
                if (entry.epoch == scratch.epoch and entry.table == index) entry.rewritten = false;
            }
            if (rekey) {
                var position: usize = 0;
                while (position < scratch.keys.len) {
                    const entry = &scratch.keys[position];
                    if (entry.epoch == scratch.epoch and entry.table == index) {
                        removeKeyAt(scratch, position);
                        continue;
                    }
                    position += 1;
                }
            }
            for (0..count) |_| {
                const rowid = try reader.int(u64);
                if (!rowExists(db, scratch, index, rowid)) return error.ChangeRecordConflict;
                const existing = findRow(scratch, index, rowid);
                if (existing) |position| if (scratch.rows[position].rewritten) return error.InvalidChangeRecord;
                var key_offset: u32 = 0;
                try decodeRow(reader, vt, row, &key_offset, &scratch.value_units, vt.column_count > 0xff);
                // Each ordered index entry fits this database's index_key_bytes.
                for (extras.indexes[0..extras.index_count]) |*entry| if (!S.entryFits(entry, row.cells[0..vt.column_count])) return error.ChangeRecordConflict;
                if (vt.primary) |column| {
                    const base = vt.base;
                    if (rekey) vt.base = false;
                    const taken = keyTaken(db, scratch, record, index, &row.cells[column], rowid);
                    vt.base = base;
                    if (try taken) return error.ChangeRecordConflict;
                    if (!rekey) if (existing) |position| if (scratch.rows[position].has_key) {
                        const old = try valueAt(record, scratch.rows[position].key_offset);
                        removeKey(scratch, index, V.hash(&old), rowid);
                    };
                    try putKey(scratch, index, V.hash(&row.cells[column]), rowid);
                }
                try putRow(scratch, .{ .epoch = scratch.epoch, .table = index, .live = true, .has_key = vt.primary != null, .rowid = rowid, .key_offset = key_offset, .rewritten = true });
            }
            if (rekey) vt.base = false;
        }

        fn validateLatePrimary(db: anytype, scratch: *Scratch, record: []const u8, index: usize, columns: []const Column, definitions: []const V.Column) Error!void {
            if (!db.replayQuiescent()) return error.ChangeRecordConflict;
            const table = &db.tables[index];
            const bank = table.key_index[0..];
            const bank_start = @intFromPtr(bank.ptr);
            const bank_bytes = bank.len * @sizeOf(u32);
            if (rangesOverlap(bank_start, bank_bytes, @intFromPtr(record.ptr), record.len) or
                rangesOverlap(bank_start, bank_bytes, @intFromPtr(scratch), @sizeOf(Scratch))) return error.InvalidParameterValue;
            var duplicate: u32 = 0;
            S.validatePrimaryColumns(table, columns, definitions, storage.committed_view, null, &duplicate) catch return error.ChangeRecordConflict;
        }

        pub const BaseImageRecord = struct {
            csn: u64,
            op: Op,
            bank: usize = 0,
            table_count: usize = 0,
            with_defaults: bool = false,
            with_schemas: bool = false,
            with_routines: bool = false,
            catalog_kind: ?catalog_objects.Kind = null,
            /// RSBASE11 (full catalog image): every table layout WAL replay
            /// accepts, every catalog object kind and extended routine op.
            /// Parts arrive in dependency order, each validated as replay
            /// validates the same op.
            full: bool = false,
        };

        fn baseImageSchema(relkind: u8, indexes: usize, parent: u32, dependencies: usize, constraints: usize, columns: []const V.Column, with_defaults: bool) bool {
            if (relkind != 'r' or indexes != 0 or parent != 0 or dependencies != 0 or constraints != 0) return false;
            for (columns) |column| {
                if (column.virtual) return false;
                // Composite columns need their types first (composite lane).
                if (column.data_type == .record) return false;
                switch (column.default_kind) {
                    .none => {},
                    .default, .identity_always, .identity_by_default => if (!with_defaults) return false,
                    else => return false,
                }
            }
            return true;
        }

        pub fn supportsBaseImage(table: *const S.Table) bool {
            return baseImageSchema(table.relkind, table.index_count, table.parent, table.depend_count, table.constraint_count, table.columns[0..table.column_count], true);
        }

        fn validate(db: anytype, record: []const u8, scratch: *Scratch, image: anytype) Error!void {
            const base_image = @TypeOf(image) == BaseImageRecord;
            const count = try opCount(record);
            const base_sequence = if (comptime base_image) image.op == .create_sequence else false;
            if (comptime base_image) {
                const required: usize = if (base_sequence) 2 else 1;
                // A definition may carry its options op: a view's (115 /
                // 125), or a table's settings (157).
                const options = image.op == .create_table and count == 2;
                if (count == 0 or count > config.tx_writes or (image.op != .insert and count != required and !options))
                    return error.InvalidChangeRecord;
            }
            // An unbound external overlay validates nothing (capacity lane).
            if (comptime external_overlay) if (scratch.rows.len == 0) return error.WorkspaceCapacity;
            scratch.epoch +%= 1;
            scratch.value_units = 0;
            if (comptime S.dynamic_schema) {
                scratch.column_used = 0;
                scratch.inline_used = false;
            }
            if (scratch.epoch == 0) {
                @memset(scratch.rows[0..], .{});
                @memset(scratch.keys[0..], .{});
                scratch.epoch = 1;
            }
            for (&scratch.tables, db.tables[0..]) |*vt, *table| {
                const committed = S.committedTable(table);
                vt.* = .{ .live = committed, .base = committed };
                if (!committed) continue;
                vt.oid = table.oid;
                vt.keyed = S.keyed(table);
                vt.primary_index_oid = table.primary_index_oid;
                vt.namespace = table.namespace;
                vt.name = table.name;
                vt.column_count = table.column_count;
                vt.columns = table.columns;
                vt.primary = table.primary_column;
                vt.base_next_rowid = table.next_rowid;
                vt.next_rowid = table.next_rowid;
                // Replay updates committed summaries with every published row
                // transition. Cross-check the count against occupied slots:
                // legacy or pinned state can retain rows with no live version.
                const summary = &table.summary;
                vt.live_rows = if (summary.valid and summary.csn != 0 and summary.csn <= db.csn and
                    summary.rows >= 0 and @as(u64, @intCast(summary.rows)) == table.row_used)
                    table.row_used
                else
                    S.liveRows(table);
                vt.relkind = table.relkind;
                vt.index_count = table.index_count;
                for (table.indexes[0..table.index_count], 0..) |*index, position| vt.index_oids[position] = index.oid;
                vt.constraint_ids = ConstraintIdentities.from(table.primary_constraint_oid, table.constraints[0..table.constraint_count]);
            }
            for (&scratch.seqs, &db.seqs) |*vs, *seq| {
                vs.* = .{ .live = seq.live and !seq.pending_create and seq.dead_csn == 0, .oid = seq.oid, .namespace = seq.namespace,
                    .name = seq.name, .owner = seq.owner, .owner_column = seq.owner_column };
                if (vs.live and seq.namespace != public_namespace and seq.owner != 0) {
                    const owner = &scratch.tables[try findVTable(scratch, seq.owner)];
                    if (seq.owner_column >= owner.column_count) return error.ChangeRecordConflict;
                    const kind = owner.columns[seq.owner_column].default_kind;
                    vs.identity = kind == .identity_always or kind == .identity_by_default;
                }
            }
            for (&scratch.schemas, &db.schemas) |*vs, *schema| {
                vs.* = .{ .live = schema.live and !schema.pending_create and schema.dead_csn == 0, .oid = schema.oid, .owner = schema.owner, .private_usage = schema.private_usage, .name = schema.name };
            }
            RC.beginOverlay(&scratch.objects, &db.objects);
            scratch.object_overlay.init(&db.catalog_objects);
            scratch.large_pages.active = false;
            scratch.large_pages.audit = false;
            var next_oid: u32 = first_oid + db.oid_counter;
            var next_constraint_oid = db.next_constraint_oid;
            var next_default_oid = db.next_default_oid;
            const object_check: ObjectCheck(@TypeOf(db)) = .{ .db = db, .scratch = scratch, .next_oid = &next_oid };
            // Rows' long arrays and records are rebuilt in the statement
            // scratch (value-heap lane; replay runs between statements).
            var region: types.ValueBytes = .{ .bytes = replayRegion(db) };
            var reader = Reader{ .bytes = record, .values = &region };
            var row: V.Row = .{};
            // One definition for the CREATE and ALTER ops (each used to
            // hold its own: about columns x 360 bytes apiece).
            var definition_store: Definition = undefined;
            var check_schema_owners = false;
            // Composite types the record drops (records lane: ALTER TYPE
            // drops and re-creates a version, so the in-use check waits for
            // the end of the record).
            var dropped_composites: [16]u32 = undefined;
            var dropped_composite_count: usize = 0;
            var check_routine_references = false;
            // A dropped domain version: every live domain column still
            // names a live domain at the end (domains lane).
            var check_domain_columns = false;
            // A dropped domain or enum version: every live routine still
            // names live types at the end (domain-routines lane).
            var check_routine_types = false;
            var check_large_object_grants = false;
            // A collation dropped (or replaced: ALTER COLLATION) by the
            // record: no live column may name it afterwards (B11 wave 6).
            var check_collations = false;
            var image_sequence: SequenceDefinition = undefined;
            for (0..count) |part| {
                const op_tag = try readOp(&reader);
                const tag = op_tag.tag;
                if (comptime base_image) {
                    const required = if (base_sequence and part == 1) Op.sequence else image.op;
                    const cached_definition = base_sequence and part == 0 and tag == @intFromEnum(Op.create_sequence_cached);
                    const scoped_sequence = image.with_schemas and base_sequence and part == 0 and
                        (tag == @intFromEnum(Op.create_scoped_sequence) or tag == @intFromEnum(Op.create_scoped_identity_sequence) or
                            tag == @intFromEnum(Op.create_scoped_serial_sequence));
                    const private_schema = image.with_schemas and required == .create_schema and tag == @intFromEnum(Op.create_private_schema);
                    const owned_schema = image.full and required == .create_schema and tag == @intFromEnum(Op.create_owned_schema);
                    if (image.op == .create_table and part == 1) {
                        // Only the definition's own options follow it. A
                        // compact image has no views; up to 0.5.1 it was
                        // written for tables with settings too.
                        const view = tag == @intFromEnum(Op.view_check_option) or tag == @intFromEnum(Op.view_options);
                        if (tag != @intFromEnum(Op.table_options) and !(image.full and view)) return error.InvalidChangeRecord;
                    } else if (tag != @intFromEnum(required) and !cached_definition and !scoped_sequence and !private_schema and !owned_schema) return error.InvalidChangeRecord;
                }
                switch (tag) {
                    @intFromEnum(Op.create_table) => {
                        const definition = &definition_store;
                        definition.* = .{ .oid = try reader.int(u32), .name = .{}, .columns = @splat(.{}), .count = 0 };
                        try decodeDefinition(&reader, definition);
                        scratch.value_units = @addWithOverflow(scratch.value_units, try definitionUnits(definition))[0];
                        // OIDs are taken when CREATE runs, so concurrent DDL
                        // commits in any OID order (STO-01): an OID need only
                        // be unused, not ascending. A primary key's index owns
                        // the next OID.
                        const width: u32 = 1 + @as(u32, @intFromBool(definition.keyed() and definition.primary_index_oid == 0));
                        if (!knownNamespace(scratch, definition.namespace)) return error.ChangeRecordConflict;
                        if (definition.oid < first_oid or definition.oid >= 0xfffffffe or oidTaken(db, scratch, definition.oid, width)) return error.ChangeRecordConflict;
                        if (definition.primary_index_oid != 0 and oidTaken(db, scratch, definition.primary_index_oid, 1)) return error.ChangeRecordConflict;
                        if (nameTaken(scratch, definition.name.slice(), definition.namespace)) return error.ChangeRecordConflict;
                        try compositeColumns(scratch, definition);
                        const columns = definition.columns[0..definition.count];
                        var free: ?usize = null;
                        for (&scratch.tables, 0..) |*vt, index| {
                            if (!vt.live and free == null and S.createBankFits(&db.tables[index], columns, definition.extras.index_count)) free = index;
                        }
                        const index = free orelse return error.ChangeRecordConflict;
                        if (comptime base_image) {
                            const extras = &definition.extras;
                            if (index != image.bank or (!image.with_schemas and definition.namespace != public_namespace) or
                                (!image.full and !baseImageSchema(extras.relkind, extras.index_count,
                                extras.parent, extras.depend_count, definition.constraint_count, columns, image.with_defaults))) return error.ChangeRecordConflict;
                        }
                        if (!S.indexFits(&db.tables[index], definition.extras.index_count, 0)) return error.ChangeRecordConflict;
                        try validateExtras(db, scratch, definition, null);
                        try resolveConstraintOids(definition, &.{}, &next_constraint_oid);
                        try validateConstraintOids(scratch, definition, &.{});
                        try resolveDefaultOids(definition, &.{}, &.{}, &next_default_oid);
                        try validateDefaultOids(scratch, definition, null, &.{});
                        purge(scratch, @intCast(index));
                        const vt = &scratch.tables[index];
                        vt.* = .{ .live = true, .mutated = true, .keyed = definition.keyed(), .primary_index_oid = definition.primary_index_oid, .namespace = definition.namespace, .oid = definition.oid, .name = definition.name, .next_rowid = 1, .relkind = definition.extras.relkind };
                        try setVColumns(scratch, vt, definition.columns[0..definition.count]);
                        for (definition.columns[0..definition.count], 0..) |column, position| if (column.primary_key) {
                            vt.primary = position;
                        };
                        next_oid = @max(next_oid, definition.oid + width, definition.primary_index_oid + 1);
                        noteIndexes(vt, definition, &next_oid);
                        vt.constraint_ids = ConstraintIdentities.from(definition.primary_constraint_oid, definition.constraints[0..definition.constraint_count]);
                    },
                    @intFromEnum(Op.drop_table) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        try noteMutation(&scratch.tables[index]);
                        scratch.tables[index].live = false;
                        scratch.tables[index].base = false;
                        purge(scratch, index);
                        // Its row type outlives no column or routine (B11
                        // wave 6, records lane).
                        const row_type = @import("row_types.sig").rowTypeOf(scratch.tables[index].oid);
                        if (compositeInUse(scratch, row_type) or RC.overlayUsesType(&scratch.objects, row_type) or scratch.object_overlay.fieldUses(row_type)) return error.ChangeRecordConflict;
                    },
                    @intFromEnum(Op.alter_table), @intFromEnum(Op.alter_table_rewrite) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        if (S.heterogeneousBanks(db.tables[0..])) return error.ChangeRecordConflict;
                        const vt = &scratch.tables[index];
                        const definition = &definition_store;
                        definition.* = .{ .oid = vt.oid, .name = .{}, .columns = @splat(.{}), .count = 0 };
                        try decodeDefinition(&reader, definition);
                        scratch.value_units = @addWithOverflow(scratch.value_units, try definitionUnits(definition))[0];
                        // ALTER VIEW SET SCHEMA (B11 wave 6): a view may move to
                        // another live schema where its name is free.
                        // ALTER TABLE SET SCHEMA of a plain table (round 16,
                        // ddl lane) the same way, and every other kind (round 22).
                        if (definition.namespace != vt.namespace and definition.extras.relkind == vt.relkind) {
                            if (!knownNamespace(scratch, definition.namespace) or nameTaken(scratch, definition.name.slice(), definition.namespace)) return error.ChangeRecordConflict;
                            vt.namespace = definition.namespace;
                        }
                        if (definition.namespace != vt.namespace) return error.ChangeRecordConflict;
                        try compositeColumns(scratch, definition);
                        if (!types.same(definition.name.slice(), vt.name.slice()) and nameTaken(scratch, definition.name.slice(), vt.namespace)) return error.ChangeRecordConflict;
                        // ALTER COLUMN TYPE (op 105, ddl-alter): 0xfe marks a
                        // rewritten column, followed by its old position;
                        // 0xff an added one (0xfffe / 0xffff in format 10).
                        const rewrite = tag == @intFromEnum(Op.alter_table_rewrite);
                        const wide = definition.wide;
                        var rewritten: [config.columns]bool = @splat(false);
                        var sources: [config.columns]Column = undefined;
                        var used: [config.columns]bool = @splat(false);
                        for (definition.columns[0..definition.count], 0..) |*column, position| {
                            var origin = try reader.number(wide);
                            if (rewrite and origin == @as(u16, if (wide) 0xfffe else 0xfe)) {
                                origin = try reader.number(wide);
                                if (origin == @as(u16, if (wide) 0xffff else 0xff)) {
                                    sources[position] = S.added_column;
                                    rewritten[position] = true;
                                    continue;
                                }
                                if (origin >= vt.column_count or used[origin]) return error.ChangeRecordConflict;
                                used[origin] = true;
                                sources[position] = @intCast(origin);
                                rewritten[position] = true;
                                continue;
                            }
                            if (origin == @as(u16, if (wide) 0xffff else 0xff)) {
                                sources[position] = S.added_column;
                                region.used = 0;
                                const fill = [1]V.Cell{(try decodeValue(&reader)).cell};
                                V.validateValue(column, &fill[0]) catch |err| {
                                    // A NULL fill under NOT NULL is valid only for an empty table.
                                    if (err != error.NotNullViolation or vt.live_rows != 0) return error.ChangeRecordConflict;
                                };
                                scratch.value_units = @addWithOverflow(scratch.value_units, try outOfLineUnits(&fill))[0];
                                continue;
                            }
                            if (origin >= vt.column_count or used[origin]) return error.ChangeRecordConflict;
                            used[origin] = true;
                            sources[position] = @intCast(origin);
                            const previous = &vt.columns[origin];
                            if (previous.data_type != column.data_type or previous.typmod != column.typmod) return error.ChangeRecordConflict;
                        }
                        // The key column survives (moved or not) or the key is gone.
                        var primary: ?usize = null;
                        for (definition.columns[0..definition.count], 0..) |*column, position| if (column.primary_key) {
                            primary = position;
                        };
                        const late = definition.keyed() and !vt.keyed;
                        if (late) {
                            const base = &db.tables[index];
                            if (vt.mutated or !vt.base or definition.primary_index_oid == 0 or
                                // ATTACH PARTITION may give a plain table its parent's key (ddl-dml);
                                // a child or partition keeping its parent may take one (round 7);
                                // so may a partitioned table (DefineIndex; round 14).
                                (base.relkind != 'r' and base.relkind != 'p') or (base.parent != 0 and base.parent != definition.extras.parent) or
                                !types.same(definition.name.slice(), vt.name.slice()) or
                                oidTaken(db, scratch, definition.primary_index_oid, 1)) return error.ChangeRecordConflict;
                            // The table's indexes stay, but the one PRIMARY
                            // KEY USING INDEX made the key's. ATTACH PARTITION
                            // may add the parent's other indexes, and ALTER
                            // COLUMN TYPE builds the column's again.
                            var missing: usize = 0;
                            for (vt.index_oids[0..vt.index_count]) |old| {
                                for (definition.extras.indexes[0..definition.extras.index_count]) |*new| {
                                    if (new.oid == old) break;
                                } else missing += 1;
                            }
                            if (missing > 1 and !rewrite) return error.ChangeRecordConflict;
                            // The key is the only index-backed constraint the
                            // ALTER adds (CHECK and FOREIGN KEY may go with it,
                            // dropped columns may take constraints away).
                            var base_keys: usize = 0;
                            var keys: usize = 0;
                            var primaries: usize = 0;
                            for (base.constraints[0..base.constraint_count]) |*constraint| {
                                if (constraint.kind == .unique or constraint.kind == .exclusion or constraint.kind == .primary) base_keys += 1;
                            }
                            for (definition.constraints[0..definition.constraint_count]) |*constraint| {
                                if (constraint.kind == .unique or constraint.kind == .exclusion) keys += 1;
                                if (constraint.kind == .primary) primaries += 1;
                            }
                            if (primaries != 1 or keys > base_keys) return error.ChangeRecordConflict;
                            const scalar = [1]Column{@intCast(primary orelse 0)};
                            const columns = if (primary != null) &scalar else blk: {
                                for (definition.constraints[0..definition.constraint_count]) |*constraint| {
                                    if (constraint.kind == .primary) break :blk constraint.keyColumns();
                                }
                                return error.ChangeRecordConflict;
                            };
                            // The key's columns as the base bank numbers them
                            // (ADD COLUMN ... PRIMARY KEY, DROP / ADD COLUMN
                            // with ADD PRIMARY KEY): an added column holds its
                            // fill in every row, non-null when rows exist
                            // (checked above), so the kept columns alone decide
                            // uniqueness; a key of added columns only allows
                            // one row.
                            var mapped: [config.columns]Column = undefined;
                            // The values of a rewritten key column are in the
                            // rows after the definition: a scalar key is
                            // checked over them (validateRewriteRows). A
                            // composite one with such a column is only
                            // checked for NULLs, as a composite key is for
                            // every other row operation.
                            var kept: usize = 0;
                            var recomputed = false;
                            for (columns) |column| {
                                if (column >= definition.count) return error.ChangeRecordConflict;
                                if (rewritten[column]) recomputed = true;
                                if (sources[column] == S.added_column) continue;
                                mapped[kept] = sources[column];
                                kept += 1;
                            }
                            if (recomputed) {} else if (kept == 0) {
                                if (vt.live_rows > 1) return error.ChangeRecordConflict;
                            } else try validateLatePrimary(db, scratch, record, index, mapped[0..kept], base.columns[0..base.column_count]);
                            vt.late_primary = true;
                            next_oid = @max(next_oid, definition.primary_index_oid + 1);
                        } else {
                            try noteMutation(vt);
                            if (primary) |column| {
                                const old = vt.primary orelse return error.ChangeRecordConflict;
                                if (sources[column] != old) return error.ChangeRecordConflict;
                            }
                            if (definition.keyed() and definition.primary_index_oid != vt.primary_index_oid) return error.ChangeRecordConflict;
                        }
                        if (definition.extras.relkind != vt.relkind) return error.ChangeRecordConflict;
                        if (!S.indexFits(&db.tables[index], definition.extras.index_count, 0)) return error.ChangeRecordConflict;
                        try validateExtras(db, scratch, definition, vt);
                        try resolveConstraintOids(definition, &vt.constraint_ids, &next_constraint_oid);
                        try validateConstraintOids(scratch, definition, &vt.constraint_ids);
                        try resolveDefaultOids(definition, vt.columns[0..vt.column_count], sources[0..definition.count], &next_default_oid);
                        try validateDefaultOids(scratch, definition, index, sources[0..definition.count]);
                        noteIndexes(vt, definition, &next_oid);
                        vt.constraint_ids = ConstraintIdentities.from(definition.primary_constraint_oid, definition.constraints[0..definition.constraint_count]);
                        // Identity sequences keep their column positions
                        // (one an earlier record of the batch dropped, as
                        // DROP COLUMN does its owned sequence, is gone).
                        for (&db.seqs, &scratch.seqs) |*seq, *vs| {
                            if (!seq.live or !vs.live or seq.owner != vt.oid or !vt.base) continue;
                            if (seq.owner_column >= definition.count or sources[seq.owner_column] != seq.owner_column) return error.ChangeRecordConflict;
                        }
                        vt.name = definition.name;
                        try setVColumns(scratch, vt, definition.columns[0..definition.count]);
                        vt.primary = primary;
                        vt.keyed = definition.keyed();
                        vt.primary_index_oid = definition.primary_index_oid;
                        if (rewrite) try validateRewriteRows(db, scratch, record, &reader, index, &rewritten, &row, &definition.extras, late);
                    },
                    @intFromEnum(Op.view_check_option) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        if (scratch.tables[index].relkind != 'v') return error.InvalidChangeRecord;
                        const option = try reader.int(u8);
                        if (option == 0 or option > 2) return error.InvalidChangeRecord;
                    },
                    // Storage parameters: len u8, then "name=value" items each
                    // ended by a zero byte.
                    @intFromEnum(Op.table_options) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        if (scratch.tables[index].relkind == 'v') return error.InvalidChangeRecord;
                        const len = try reader.int(u8);
                        if (len > S.reloptions_capacity) return error.InvalidChangeRecord;
                        var last: u8 = 0;
                        for (0..len) |_| last = try reader.int(u8);
                        if (last != 0) return error.InvalidChangeRecord;
                    },
                    // B11 wave 6: check_option u8 (0-2) and the view flags u8.
                    @intFromEnum(Op.view_options) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        if (scratch.tables[index].relkind != 'v') return error.InvalidChangeRecord;
                        const option = try reader.int(u8);
                        const flags = try reader.int(u8);
                        // Bits 1 / 4: security_barrier / security_invoker set,
                        // 2 / 8: their value true (only when set); 16: their order.
                        if (option > 2 or flags == 0 or flags & ~@as(u8, 15 | S.view_invoker_first) != 0 or (flags & 2 != 0 and flags & 1 == 0) or (flags & 8 != 0 and flags & 4 == 0)) return error.InvalidChangeRecord;
                    },
                    @intFromEnum(Op.truncate) => {
                        // Every database row and every row created so far by
                        // this record is gone; later inserts may reuse keys.
                        const index = try findVTable(scratch, try reader.int(u32));
                        const vt = &scratch.tables[index];
                        try noteMutation(vt);
                        purge(scratch, index);
                        vt.base = false;
                        vt.live_rows = 0;
                    },
                    @intFromEnum(Op.insert) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        if (comptime base_image) if (index != image.bank) return error.ChangeRecordConflict;
                        const vt = &scratch.tables[index];
                        try noteMutation(vt);
                        const rowid = try reader.int(u64);
                        // Concurrent transactions commit in any order, so rowids
                        // need only be unused, not ascending.
                        if (rowid == 0 or rowid == 0xffffffffffffffff or rowExists(db, scratch, index, rowid)) return error.ChangeRecordConflict;
                        if (findRow(scratch, index, rowid) != null) return error.ChangeRecordConflict;
                        var key_offset: u32 = 0;
                        try decodeRow(&reader, vt, &row, &key_offset, &scratch.value_units, op_tag.wide);
                        if (vt.live_rows >= S.rowLimit(&db.tables[index])) return error.ChangeRecordConflict;
                        if (vt.primary) |column| {
                            if (try keyTaken(db, scratch, record, index, &row.cells[column], 0)) return error.ChangeRecordConflict;
                            try putKey(scratch, index, V.hash(&row.cells[column]), rowid);
                        }
                        try putRow(scratch, .{ .epoch = scratch.epoch, .table = index, .live = true, .has_key = vt.primary != null, .rowid = rowid, .key_offset = key_offset });
                        if (rowid + 1 > vt.next_rowid) vt.next_rowid = rowid + 1;
                        vt.live_rows += 1;
                    },
                    @intFromEnum(Op.update) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        const vt = &scratch.tables[index];
                        try noteMutation(vt);
                        const rowid = try reader.int(u64);
                        if (!rowExists(db, scratch, index, rowid)) return error.ChangeRecordConflict;
                        var key_offset: u32 = 0;
                        try decodeRow(&reader, vt, &row, &key_offset, &scratch.value_units, op_tag.wide);
                        if (vt.primary) |column| {
                            if (try keyTaken(db, scratch, record, index, &row.cells[column], rowid)) return error.ChangeRecordConflict;
                            if (findRow(scratch, index, rowid)) |position| {
                                if (scratch.rows[position].has_key) {
                                    const old = try valueAt(record, scratch.rows[position].key_offset);
                                    removeKey(scratch, index, V.hash(&old), rowid);
                                }
                            }
                            try putKey(scratch, index, V.hash(&row.cells[column]), rowid);
                        }
                        try putRow(scratch, .{ .epoch = scratch.epoch, .table = index, .live = true, .has_key = vt.primary != null, .rowid = rowid, .key_offset = key_offset });
                    },
                    @intFromEnum(Op.delete) => {
                        const index = try findVTable(scratch, try reader.int(u32));
                        const vt = &scratch.tables[index];
                        try noteMutation(vt);
                        const rowid = try reader.int(u64);
                        if (!rowExists(db, scratch, index, rowid)) return error.ChangeRecordConflict;
                        const created = !vt.base or rowid >= vt.base_next_rowid;
                        if (findRow(scratch, index, rowid)) |position| {
                            if (scratch.rows[position].has_key) {
                                const old = try valueAt(record, scratch.rows[position].key_offset);
                                removeKey(scratch, index, V.hash(&old), rowid);
                            }
                            if (created) removeRowAt(scratch, position);
                        }
                        if (!created) try putRow(scratch, .{ .epoch = scratch.epoch, .table = index, .live = false, .rowid = rowid });
                        vt.live_rows -= 1;
                    },
                    @intFromEnum(Op.catalog_counters), @intFromEnum(Op.catalog_counters_with_constraints), @intFromEnum(Op.catalog_counters_with_defaults), @intFromEnum(Op.catalog_counters_wide) => {
                        const wide = tag == @intFromEnum(Op.catalog_counters_wide);
                        const counter = try reader.int(u32);
                        // next_oid is the maximum so far; a counter never lowers it.
                        if (counter < next_oid) return error.ChangeRecordConflict;
                        next_oid = counter;
                        const tables: u32 = if (wide) try reader.int(u32) else try reader.int(u8);
                        if (comptime base_image) if (tables != image.table_count) return error.InvalidChangeRecord;
                        if (tables > config.tables) return error.ChangeRecordConflict;
                        var seen: if (base_image) [config.tables]bool else void = if (base_image) @splat(false) else {};
                        for (0..tables) |_| {
                            const index = try findVTable(scratch, try reader.int(u32));
                            if (comptime base_image) {
                                if (seen[index]) return error.InvalidChangeRecord;
                                seen[index] = true;
                            }
                            const next = try reader.int(u64);
                            if (next < scratch.tables[index].next_rowid) return error.ChangeRecordConflict;
                            scratch.tables[index].next_rowid = next;
                        }
                        if (tag != @intFromEnum(Op.catalog_counters)) {
                            const constraint_counter = try reader.int(u32);
                            if (constraint_counter < next_constraint_oid) return error.ChangeRecordConflict;
                            next_constraint_oid = constraint_counter;
                        }
                        if (wide or tag == @intFromEnum(Op.catalog_counters_with_defaults)) {
                            const default_counter = try reader.int(u32);
                            if (default_counter < next_default_oid) return error.ChangeRecordConflict;
                            next_default_oid = default_counter;
                        }
                    },
                    @intFromEnum(Op.alter_sequence), @intFromEnum(Op.alter_sequence_ownership) => {
                        const index = try findVSeq(scratch, try reader.int(u32));
                        _ = try decodeSequenceState(&reader);
                        if (tag == @intFromEnum(Op.alter_sequence_ownership)) {
                            const seq = &scratch.seqs[index];
                            if (seq.owner != 0) {
                                const old = &scratch.tables[try findVTable(scratch, seq.owner)];
                                if (seq.owner_column >= old.column_count) return error.ChangeRecordConflict;
                                switch (old.columns[seq.owner_column].default_kind) {
                                    .identity_always, .identity_by_default, .mysql_auto_increment => return error.ChangeRecordConflict,
                                    else => {},
                                }
                            }
                            const owner = try reader.int(u32);
                            const column = try reader.number(op_tag.wide);
                            if (owner != 0) {
                                const target = &scratch.tables[try findVTable(scratch, owner)];
                                if ((target.relkind != 'r' and target.relkind != 'p') or
                                    target.namespace != seq.namespace or column >= target.column_count)
                                    return error.ChangeRecordConflict;
                                switch (target.columns[column].default_kind) {
                                    .identity_always, .identity_by_default, .mysql_auto_increment => return error.ChangeRecordConflict,
                                    else => {},
                                }
                            } else if (column != 0) return error.InvalidChangeRecord;
                            seq.owner = owner;
                            seq.owner_column = @intCast(column);
                        }
                    },
                    @intFromEnum(Op.create_schema), @intFromEnum(Op.create_owned_schema), @intFromEnum(Op.create_private_schema) => {
                        const oid = try reader.int(u32);
                        const schema_name = try reader.name();
                        const owner = if (tag != @intFromEnum(Op.create_schema)) try reader.int(u32) else catalog_objects.bootstrap_role;
                        if (!validName(schema_name)) return error.InvalidChangeRecord;
                        if (oid < first_oid or oid == 0xffffffff or oidTaken(db, scratch, oid, 1)) return error.ChangeRecordConflict;
                        if (!scratch.object_overlay.roleExists(owner)) return error.ChangeRecordConflict;
                        for (&scratch.schemas) |*vs| if (vs.live and types.same(vs.name.slice(), schema_name)) return error.ChangeRecordConflict;
                        var free: ?usize = null;
                        for (&scratch.schemas, 0..) |*vs, index| if (!vs.live and free == null) {
                            free = index;
                        };
                        const index = free orelse return error.ChangeRecordConflict;
                        scratch.schemas[index] = .{ .live = true, .oid = oid, .owner = owner, .private_usage = tag == @intFromEnum(Op.create_private_schema), .name = .{ .len = schema_name.len } };
                        @memcpy(scratch.schemas[index].name.bytes[0..schema_name.len], schema_name);
                        next_oid = @max(next_oid, oid + 1);
                    },
                    @intFromEnum(Op.drop_schema) => {
                        const index = try findVSchema(scratch, try reader.int(u32));
                        for (&scratch.tables) |*vt| if (vt.live and vt.namespace == scratch.schemas[index].oid) return error.ChangeRecordConflict;
                        if (RC.overlayNamespaceUsed(&scratch.objects, scratch.schemas[index].oid)) return error.ChangeRecordConflict;
                        scratch.schemas[index].live = false;
                    },
                    @intFromEnum(Op.rename_schema) => {
                        const index = try findVSchema(scratch, try reader.int(u32));
                        const new_name = try reader.name();
                        if (!validName(new_name)) return error.InvalidChangeRecord;
                        for (&scratch.schemas) |*vs| if (vs.live and types.same(vs.name.slice(), new_name)) return error.ChangeRecordConflict;
                        scratch.schemas[index].name.len = new_name.len;
                        @memcpy(scratch.schemas[index].name.bytes[0..new_name.len], new_name);
                    },
                    @intFromEnum(Op.create_routine)...@intFromEnum(Op.drop_rule), @intFromEnum(Op.create_routine_extended), @intFromEnum(Op.create_rule_action), @intFromEnum(Op.create_trigger_extended), @intFromEnum(Op.create_cast), @intFromEnum(Op.drop_cast) => {
                        const payload = try reader.take(try reader.int(u32));
                        const checks: ObjectChecks(@TypeOf(db)) = .{ .db = db, .scratch = scratch };
                        if (try RC.validateOp(&scratch.objects, tag, payload, checks)) |oid| next_oid = @max(next_oid, oid + 1);
                        check_routine_references = true;
                    },
                    @intFromEnum(Op.create_sequence), @intFromEnum(Op.create_sequence_cached), @intFromEnum(Op.create_scoped_identity_sequence), @intFromEnum(Op.create_scoped_sequence), @intFromEnum(Op.create_scoped_serial_sequence) => {
                        const definition = try decodeCreateSequence(&reader, tag, op_tag.wide);
                        if (base_sequence) {
                            if ((definition.owner == 0 and definition.owner_column != 0) or
                                (!image.with_defaults and definition.owner != 0)) return error.InvalidChangeRecord;
                            image_sequence = definition;
                        }
                        if (definition.oid < first_oid or definition.oid == 0xffffffff or oidTaken(db, scratch, definition.oid, 1)) return error.ChangeRecordConflict;
                        if (!object_check.objectSchemaLive(definition.namespace)) return error.ChangeRecordConflict;
                        if (relationNameTaken(scratch, definition.name.slice(), definition.namespace) or
                            scratch.object_overlay.compositeRelationNameTaken(definition.namespace, definition.name.slice())) return error.ChangeRecordConflict;
                        if (definition.owner != 0) {
                            const owner = try findVTable(scratch, definition.owner);
                            if (definition.owner_column >= scratch.tables[owner].column_count) return error.ChangeRecordConflict;
                            if (!base_image and tag == @intFromEnum(Op.create_scoped_serial_sequence) and
                                scratch.tables[owner].columns[definition.owner_column].default_kind != .default)
                                return error.ChangeRecordConflict;
                            if (tag == @intFromEnum(Op.create_scoped_identity_sequence) or
                                (!base_image and tag == @intFromEnum(Op.create_scoped_serial_sequence)))
                            {
                                for (&scratch.seqs) |*seq| {
                                    if (seq.live and seq.owner == definition.owner and seq.owner_column == definition.owner_column) return error.ChangeRecordConflict;
                                }
                            }
                        }
                        var free: ?usize = null;
                        for (&scratch.seqs, 0..) |*vs, index| if (!vs.live and free == null) {
                            free = index;
                        };
                        const index = free orelse return error.ChangeRecordConflict;
                        scratch.seqs[index] = .{ .live = true, .oid = definition.oid, .namespace = definition.namespace, .name = definition.name,
                            .owner = definition.owner, .owner_column = definition.owner_column,
                            .identity = tag == @intFromEnum(Op.create_scoped_identity_sequence),
                        };
                        next_oid = @max(next_oid, definition.oid + 1);
                    },
                    @intFromEnum(Op.drop_sequence) => {
                        const index = try findVSeq(scratch, try reader.int(u32));
                        scratch.seqs[index].live = false;
                    },
                    @intFromEnum(Op.rename_sequence) => {
                        const index = try findVSeq(scratch, try reader.int(u32));
                        const new_name = try reader.name();
                        if (!validName(new_name)) return error.InvalidChangeRecord;
                        const seq = &scratch.seqs[index];
                        if (relationNameTaken(scratch, new_name, seq.namespace) or
                            scratch.object_overlay.compositeRelationNameTaken(seq.namespace, new_name)) return error.ChangeRecordConflict;
                        seq.name.len = new_name.len;
                        @memcpy(seq.name.bytes[0..new_name.len], new_name);
                    },
                    @intFromEnum(Op.sequence_schema) => {
                        const index = try findVSeq(scratch, try reader.int(u32));
                        const namespace = try reader.int(u32);
                        const seq = &scratch.seqs[index];
                        if (namespace == seq.namespace) return error.InvalidChangeRecord;
                        if (!knownNamespace(scratch, namespace)) return error.ChangeRecordConflict;
                        if (relationNameTaken(scratch, seq.name.slice(), namespace) or
                            scratch.object_overlay.compositeRelationNameTaken(namespace, seq.name.slice())) return error.ChangeRecordConflict;
                        seq.namespace = namespace;
                    },
                    @intFromEnum(Op.sequence) => {
                        const oid = try reader.int(u32);
                        _ = try findVSeq(scratch, oid);
                        const value = try reader.int(i64);
                        const called = try reader.int(u8);
                        if (called > 1) return error.InvalidChangeRecord;
                        if (base_sequence and (oid != image_sequence.oid or
                            value < image_sequence.spec.min or value > image_sequence.spec.max)) return error.InvalidChangeRecord;
                    },
                    @intFromEnum(Op.object_create) => {
                        const object = try O.decodeCreate(record, &reader.position);
                        if (comptime base_image) {
                            if (image.catalog_kind != object.kind or
                                (!image.full and object.kind == .comment and object.grantee != catalog_objects.class_large_object))
                                return error.InvalidChangeRecord;
                        }
                        if (object.kind == .large_object and object.largeObjectLength() != 0 and db.large_pages == null)
                            return error.ChangeRecordConflict;
                        try scratch.object_overlay.create(&object, &object_check);
                        check_large_object_grants = check_large_object_grants or object.kind == .large_object_acl or object.kind == .builtin_routine_acl;
                    },
                    @intFromEnum(Op.object_drop) => {
                        const key = try O.decodeDrop(record, &reader.position);
                        if (key.kind == .large_object) {
                            if (db.large_pages) |*pages| {
                                if ((scratch.object_overlay.largeObjectLength(key.target) orelse 0) != 0 or
                                    pages.page(.{ .oid = key.target, .page = 0 }, .{ .csn = db.csn }) != null)
                                    scratch.large_pages.audit = true;
                            }
                        }
                        // A composite type a live column uses stays (composite
                        // lane), unless the record re-creates it (checked below).
                        if (key.kind == .composite_type) {
                            if (dropped_composite_count == dropped_composites.len) return error.InvalidChangeRecord;
                            dropped_composites[dropped_composite_count] = key.oid;
                            dropped_composite_count += 1;
                        }
                        check_collations = check_collations or key.kind == .collation;
                        // A domain a live column uses stays, unless a later
                        // version of it follows in this record (domains lane).
                        if ((key.kind == .domain or key.kind == .enum_type) and domainInUse(scratch, key.oid)) check_domain_columns = true;
                        if (key.kind == .domain or key.kind == .enum_type) check_routine_types = true;
                        try scratch.object_overlay.drop(&key);
                        check_schema_owners = check_schema_owners or key.kind == .role;
                        check_large_object_grants = check_large_object_grants or key.kind == .large_object_acl or key.kind == .builtin_routine_acl;
                    },
                    @intFromEnum(Op.large_object_page) => {
                        const page = try decodeLargeObjectPage(&reader);
                        if (!db.replayQuiescent() or db.large_pages == null) return error.ChangeRecordConflict;
                        try scratch.large_pages.validate(page, &db.large_pages.?, &scratch.object_overlay, db.csn);
                    },
                    else => return error.UnsupportedLogVersion,
                }
            }
            if (reader.position != record.len) return error.InvalidChangeRecord;
            for (dropped_composites[0..dropped_composite_count]) |oid| {
                if (scratch.object_overlay.compositeLive(oid)) continue;
                if (compositeInUse(scratch, oid) or RC.overlayUsesType(&scratch.objects, oid) or scratch.object_overlay.fieldUses(oid)) return error.ChangeRecordConflict;
            }
            for (&scratch.seqs) |*seq| {
                if (!seq.live or seq.namespace == public_namespace) continue;
                if (!object_check.objectSchemaLive(seq.namespace)) return error.ChangeRecordConflict;
                if (seq.owner == 0) continue;
                const owner = &scratch.tables[try findVTable(scratch, seq.owner)];
                if (seq.namespace != owner.namespace or seq.owner_column >= owner.column_count) return error.ChangeRecordConflict;
                const kind = owner.columns[seq.owner_column].default_kind;
                if (seq.identity and kind != .identity_always and kind != .identity_by_default) return error.ChangeRecordConflict;
            }
            // Objects never outlive the tables, roles and objects they name.
            try scratch.object_overlay.finish(&object_check);
            if (check_collations) for (&scratch.tables) |*vt| {
                if (!vt.live) continue;
                for (vt.columns[0..vt.column_count]) |*column| {
                    if (column.collationOid() >= first_oid and !scratch.object_overlay.collationLive(column.collation)) return error.ChangeRecordConflict;
                }
            };
            if (check_domain_columns) for (&scratch.tables) |*vt| {
                if (!vt.live) continue;
                for (vt.columns[0..vt.column_count]) |*column| {
                    if (column.domain != 0 and !scratch.object_overlay.domainTypeLive(column.domain)) return error.ChangeRecordConflict;
                    if (enumColumn(column.data_type) and !scratch.object_overlay.enumLive(@intCast(column.typmod))) return error.ChangeRecordConflict;
                }
            };
            if (check_routine_types) {
                const checks: ObjectChecks(@TypeOf(db)) = .{ .db = db, .scratch = scratch };
                if (!RC.overlayTypesLive(&scratch.objects, checks)) return error.ChangeRecordConflict;
            }
            if (!base_image and check_large_object_grants) try scratch.object_overlay.verifyLargeObjectGrants();
            try scratch.large_pages.finish(db, &scratch.object_overlay);
            if (check_routine_references or check_schema_owners) try RC.finishOverlay(&scratch.objects, &scratch.object_overlay);
            if (check_schema_owners) for (&scratch.schemas) |*schema| {
                if (schema.live and !scratch.object_overlay.roleExists(scratch.object_overlay.schemaOwner(schema.oid, schema.owner))) return error.ChangeRecordConflict;
            };
        }

        /// Version-3 definition parts against the overlay: new secondary
        /// index OIDs unused (`previous` keeps its own), referenced and parent
        /// tables live (or the definition itself).
        fn validateExtras(db: anytype, scratch: *Scratch, definition: *const Definition, previous: ?*const VTable) Error!void {
            const primary_alias = S.primaryIndexAlias(definition.oid, definition.keyed(), definition.primary_index_oid);
            for (definition.extras.indexes[0..definition.extras.index_count]) |*index| {
                if (index.oid == primary_alias) return error.ChangeRecordConflict;
                if (previous) |vt| {
                    var kept = false;
                    for (vt.index_oids[0..vt.index_count]) |oid| kept = kept or oid == index.oid;
                    if (kept) continue;
                }
                if (index.oid == definition.oid or oidTaken(db, scratch, index.oid, 1)) return error.ChangeRecordConflict;
            }
            for (definition.constraints[0..definition.constraint_count]) |*constraint| {
                if (constraint.kind != .foreign or constraint.ref_oid == definition.oid) continue;
                const referenced = try findVTable(scratch, constraint.ref_oid);
                for (constraint.refColumns()) |column| if (column >= scratch.tables[referenced].column_count) return error.ChangeRecordConflict;
            }
            if (definition.extras.parent != 0 and definition.extras.parent != definition.oid) _ = try findVTable(scratch, definition.extras.parent);
            for (definition.extras.more_parents[0..definition.extras.more_parent_count]) |parent| {
                if (parent != definition.oid) _ = try findVTable(scratch, parent);
            }
        }

        fn noteIndexes(vt: *VTable, definition: *const Definition, next_oid: *u32) void {
            vt.index_count = definition.extras.index_count;
            for (definition.extras.indexes[0..definition.extras.index_count], 0..) |*index, position| {
                vt.index_oids[position] = index.oid;
                next_oid.* = @max(next_oid.*, index.oid + 1);
            }
        }

        fn explicitPrimaryHighWater(definition: *const Definition) u32 {
            return if (definition.primary_index_oid == 0) 0 else definition.primary_index_oid + 1 - first_oid;
        }

        /// Constraint OIDs share the database OID counter (B11 wave 6): a
        /// replayed definition advances it past them. OIDs of the former
        /// separate constraint counter are below the table's own.
        fn constraintHighWater(definition: *const Definition) u32 {
            var high: u32 = if (definition.primary_constraint_oid >= first_oid) definition.primary_constraint_oid + 1 - first_oid else 0;
            for (definition.constraints[0..definition.constraint_count]) |*constraint| {
                if (constraint.oid >= first_oid) high = @max(high, constraint.oid + 1 - first_oid);
            }
            return high;
        }

        fn indexOidWidth(extras: *const S.Extras) u32 {
            var high: u32 = 0;
            for (extras.indexes[0..extras.index_count]) |*index| high = @max(high, index.oid + 1 - first_oid);
            return high;
        }

        fn seqByOid(db: anytype, oid: u32) Error!usize {
            for (&db.seqs, 0..) |*seq, index| if (seq.live and seq.oid == oid) return index;
            return error.ChangeRecordConflict;
        }

        // ----- application (infallible after validation) ----------------

        fn tableByOid(db: anytype, oid: u32) Error!*S.Table {
            for (db.tables[0..]) |*table| if (S.committedTable(table) and table.oid == oid) return table;
            return error.ChangeRecordConflict;
        }

        fn writeVersion(db: anytype, table: *S.Table, slot: u32, older: u32, row: *const V.Row, csn: u64) Error!u32 {
            try S.ensureVersions(table, 1, csn);
            try S.admitVersion(table, &row.cells);
            S.noteVirtualNulls(table, &row.cells);
            const cells = try ownedReplayRow(db, row);
            const version = S.createVersion(table, .{ .row = slot, .xmin = .{ .epoch = db.epoch }, .cid = db.cid, .csn = csn, .older = older }, cells);
            S.indexKey(table, version);
            if (older == 0) {
                S.summarize(table, version, true, csn);
                S.scanPublish(table, version, true);
            }
            return version;
        }

        fn retire(db: anytype, table: *S.Table, version: u32, csn: u64) void {
            const entry = &table.versions[version];
            entry.markDeletion(.{ .epoch = db.epoch }, db.cid);
            entry.publishDeletion(csn);
            S.reclaimVersion(table, version);
        }

        /// `db` provides tables, catalog OID counters, csn, cid and epoch.
        pub fn apply(db: anytype, record: []const u8, scratch: *Scratch) Error!void {
            return applyRecord(db, record, scratch, null);
        }

        /// Restore one checked image part into an unpublished startup store.
        /// All image parts share the original committed SQL CSN.
        pub fn applyBaseImageRecord(db: anytype, record: []const u8, scratch: *Scratch, image: BaseImageRecord) Error!void {
            if (image.csn == 0 or (db.csn != 0 and db.csn != image.csn)) return error.InvalidParameterValue;
            if (image.full) {
                if (!image.with_defaults or !image.with_schemas or !image.with_routines) return error.InvalidChangeRecord;
                switch (image.op) {
                    .create_table, .insert => if (image.bank >= config.tables) return error.InvalidChangeRecord,
                    // A foreign key of a reference cycle, added after every table.
                    .alter_table => {},
                    .create_sequence, .create_schema, .create_routine, .create_trigger, .create_rule,
                    .create_routine_extended, .create_trigger_extended, .create_rule_action, .create_cast => {},
                    .object_create => if (image.catalog_kind == null) return error.InvalidChangeRecord,
                    .catalog_counters, .catalog_counters_with_constraints, .catalog_counters_with_defaults, .catalog_counters_wide => if (image.table_count > config.tables) return error.InvalidChangeRecord,
                    else => return error.InvalidChangeRecord,
                }
                return applyRecord(db, record, scratch, image);
            }
            switch (image.op) {
                .create_table, .insert => if (image.bank >= config.tables) return error.InvalidChangeRecord,
                .create_sequence => {},
                .create_schema => if (!image.with_schemas) return error.InvalidChangeRecord,
                .create_routine, .create_trigger, .create_rule => if (!image.with_routines) return error.InvalidChangeRecord,
                .object_create => switch (image.catalog_kind orelse return error.InvalidChangeRecord) {
                    .role, .large_object, .large_object_acl, .large_object_default_acl, .builtin_routine_acl, .routine_default_acl, .comment => {},
                    else => return error.InvalidChangeRecord,
                },
                .catalog_counters, .catalog_counters_with_constraints, .catalog_counters_with_defaults, .catalog_counters_wide => if (image.table_count > config.tables) return error.InvalidChangeRecord,
                else => return error.InvalidChangeRecord,
            }
            return applyRecord(db, record, scratch, image);
        }

        /// applyRecord's CREATE TABLE and ALTER TABLE ops, out of line: each
        /// holds a table definition (about columns x 360 bytes), and an
        /// applyRecord frame held both, and both again for validate.
        noinline fn replayCreate(db: anytype, reader: *Reader, csn: u64) Error!void {
            var definition: Definition = .{ .oid = try reader.int(u32), .name = .{}, .columns = @splat(.{}), .count = 0 };
            try decodeDefinition(reader, &definition);
            try ownReplayTexts(db, &definition);
            try resolveConstraintOids(&definition, &.{}, &db.next_constraint_oid);
            try resolveDefaultOids(&definition, &.{}, &.{}, &db.next_default_oid);
            const columns = definition.columns[0..definition.count];
            for (db.tables[0..], 0..) |*table, index| if (!table.live and S.createBankFits(table, columns, definition.extras.index_count)) {
                if (!S.indexFits(table, definition.extras.index_count, 0)) return error.ChangeRecordConflict;
                S.planCreate(table, &definition.extras);
                try S.prepareTypedRows(table, columns, .{ .columns = columns.len, .text = definition.extras.query.len, .constraints = definition.constraint_count, .indexes = definition.extras.index_count });
                S.reset(table, definition.oid, definition.name, columns);
                table.namespace = definition.namespace;
                table.primary_constraint_oid = definition.primary_constraint_oid;
                table.primary_index_oid = definition.primary_index_oid;
                S.setConstraints(table, definition.constraints[0..definition.constraint_count]);
                S.setExtras(table, &definition.extras);
                S.initSummary(table, csn);
                try db.replayCreate(index, csn);
                // Creates arrive in any OID order: keep the maximum.
                db.oid_counter = @max(db.oid_counter, definition.oid + S.oidWidth(table) - first_oid, indexOidWidth(&definition.extras), explicitPrimaryHighWater(&definition), constraintHighWater(&definition));
                break;
            };
        }

        noinline fn replayAlterTable(db: anytype, reader: *Reader, tag: u8, csn: u64, row: *V.Row, region: *types.ValueBytes) Error!void {
            const table = try tableByOid(db, try reader.int(u32));
            // The record's op 157 (if any) carries the table's whole
            // settings list after the ALTER (tableddl lane: RESET can
            // empty it).
            try db.rel_options.set(table.oid, &.{}, db.liveTables());
            var definition: Definition = .{ .oid = table.oid, .name = .{}, .columns = @splat(.{}), .count = 0 };
            try decodeDefinition(reader, &definition);
            try ownReplayTexts(db, &definition);
            const prior = ConstraintIdentities.from(table.primary_constraint_oid, table.constraints[0..table.constraint_count]);
            try resolveConstraintOids(&definition, &prior, &db.next_constraint_oid);
            const rewrite = tag == @intFromEnum(Op.alter_table_rewrite);
            const wide = definition.wide;
            var sources: [config.columns]Column = undefined;
            // A rewritten column starts NULL; op 105's rows set it.
            var layout: [config.columns]Column = undefined;
            var fills: [config.columns]V.Cell = @splat(.null_value);
            for (0..definition.count) |position| {
                const origin = try reader.number(wide);
                if (rewrite and origin == @as(u16, if (wide) 0xfffe else 0xfe)) {
                    const old = try reader.number(wide);
                    sources[position] = if (old == @as(u16, if (wide) 0xffff else 0xff)) S.added_column else @intCast(old);
                    layout[position] = S.added_column;
                    continue;
                }
                sources[position] = if (origin == @as(u16, if (wide) 0xffff else 0xff)) S.added_column else @intCast(origin);
                layout[position] = sources[position];
                if (sources[position] == S.added_column) {
                    region.used = 0;
                    reader.values = region;
                    fills[position] = try ownedReplayCell(db, (try decodeValue(reader)).cell);
                    reader.values = null;
                }
            }
            try resolveDefaultOids(&definition, table.columns[0..table.column_count], sources[0..definition.count], &db.next_default_oid);
            const old_count = table.column_count;
            // Compressed values: the columns new keys read take their plain
            // ones, the others go on (compression_store.sig).
            const Packing = compression_store.Store(config);
            try Packing.restoreKeys(db, table, definition.columns[0..definition.count], &sources, definition.constraints[0..definition.constraint_count], &definition.extras);
            Packing.carry(definition.columns[0..definition.count], table, &sources);
            if (!S.indexFits(table, definition.extras.index_count, 0)) return error.ChangeRecordConflict;
            // Existing rows must fit every ordered index entry
            // (a replica with a smaller index_key_bytes).
            var identity = !rewrite and definition.count == table.column_count;
            for (sources[0..definition.count], 0..) |origin, position| identity = identity and origin == position;
            if (identity) for (definition.extras.indexes[0..definition.extras.index_count]) |*index| {
                if (!S.keysFit(table, index)) return error.ChangeRecordConflict;
            };
            if (rewrite) {
                try S.redefinePending(table, definition.name, definition.columns[0..definition.count], definition.constraints[0..definition.constraint_count], &definition.extras, layout[0..definition.count], fills[0..definition.count]);
                // Replay keeps no old snapshots: each row keeps its
                // current version, which takes its rewritten row.
                for (0..table.row_high) |slot| {
                    if (table.rows[slot].newest == 0) continue;
                    S.pruneRow(table, @intCast(slot), S.visible(table, slot));
                }
                const rows = try reader.int(u32);
                for (0..rows) |_| {
                    const rowid = try reader.int(u64);
                    const columns = try reader.number(definition.count > 0xff);
                    row.* = .{};
                    region.used = 0;
                    reader.values = region;
                    for (0..columns) |position| row.cells[position] = (try decodeValue(reader)).cell;
                    reader.values = null;
                    const slot = S.findRow(table, rowid) orelse return error.ChangeRecordConflict;
                    const version = S.visible(table, slot) orelse return error.ChangeRecordConflict;
                    for (0..columns) |position| S.setVersionCell(table, version, position, try ownedReplayCell(db, row.cells[position]));
                }
                S.finishRelayout(table);
            } else try S.redefine(table, definition.name, definition.columns[0..definition.count], definition.constraints[0..definition.constraint_count], &definition.extras, sources[0..definition.count], fills[0..definition.count]);
            table.primary_constraint_oid = definition.primary_constraint_oid;
            table.primary_index_oid = definition.primary_index_oid;
            // ALTER VIEW SET SCHEMA (B11 wave 6; validated above).
            table.namespace = definition.namespace;
            db.oid_counter = @max(db.oid_counter, indexOidWidth(&definition.extras), explicitPrimaryHighWater(&definition), constraintHighWater(&definition));
            S.rebuildCommitted(table, csn);
            try db.replayAlter((@intFromPtr(table) - @intFromPtr(&db.tables[0])) / @sizeOf(S.Table), old_count, csn);
        }

        fn applyRecord(db: anytype, record: []const u8, scratch: *Scratch, image: anytype) Error!void {
            const scratch_start = @intFromPtr(scratch);
            if (rangesOverlap(scratch_start, @sizeOf(Scratch), @intFromPtr(db), @sizeOf(@TypeOf(db.*))) or
                rangesOverlap(scratch_start, @sizeOf(Scratch), @intFromPtr(record.ptr), record.len)) return error.InvalidParameterValue;
            if (comptime config.external_storage) for (db.tables[0..]) |*table| {
                const bank = table.key_index;
                if (rangesOverlap(scratch_start, @sizeOf(Scratch), @intFromPtr(bank.ptr), bank.len * @sizeOf(u32))) return error.InvalidParameterValue;
            };
            if (db.large_pages) |*pages| {
                const backing = pages.backing();
                inline for (.{ "rows", "versions", "version_rows", "row_index", "key_index" }) |field| {
                    const bank = @field(backing, field);
                    const bytes = bank.len * @sizeOf(@TypeOf(bank[0]));
                    if (rangesOverlap(scratch_start, @sizeOf(Scratch), @intFromPtr(bank.ptr), bytes) or
                        rangesOverlap(@intFromPtr(record.ptr), record.len, @intFromPtr(bank.ptr), bytes))
                        return error.InvalidParameterValue;
                }
            }
            try validate(db, record, scratch, image);
            // A replayed csn past the last one would wrap (RB-10).
            if (comptime @TypeOf(image) != BaseImageRecord) if (db.csn == 0xffff_ffff_ffff_ffff) return error.InvalidChangeRecord;
            try reserveValues(db, scratch.value_units);
            defer db.value_heap.release();
            // Validated: the remaining errors are unreachable invariants.
            const csn = if (comptime @TypeOf(image) == BaseImageRecord) image.csn else db.csn + 1;
            if (scratch.large_pages.active) db.large_pages.?.replayStart(db.csn);
            db.epoch +%= 1;
            if (db.epoch == 0) db.epoch = 1;
            db.cid +%= 1;
            const count = try opCount(record);
            var reader = Reader{ .bytes = record };
            // Rows' long arrays and records are rebuilt in the statement
            // scratch before they move into the value heap (value-heap lane).
            var region: types.ValueBytes = .{ .bytes = replayRegion(db) };
            var row: V.Row = .{};
            for (0..count) |_| {
                const op_tag = try readOp(&reader);
                const tag = op_tag.tag;
                switch (tag) {
                    @intFromEnum(Op.create_table) => {
                        try replayCreate(db, &reader, csn);
                    },
                    @intFromEnum(Op.alter_table), @intFromEnum(Op.alter_table_rewrite) => {
                        try replayAlterTable(db, &reader, tag, csn, &row, &region);
                    },
                    @intFromEnum(Op.view_check_option) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        table.check_option = try reader.int(u8);
                    },
                    @intFromEnum(Op.view_options) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        table.check_option = try reader.int(u8);
                        table.view_flags = try reader.int(u8);
                    },
                    @intFromEnum(Op.table_options) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        const len = try reader.int(u8);
                        var bytes: [S.reloptions_capacity]u8 = undefined;
                        if (len > bytes.len) return error.InvalidChangeRecord;
                        for (bytes[0..len]) |*byte| byte.* = try reader.int(u8);
                        if (len != 0 and bytes[len - 1] != 0) return error.InvalidChangeRecord;
                        try db.rel_options.set(table.oid, bytes[0..len], db.liveTables());
                        if (comptime @hasDecl(@TypeOf(db.*), "syncHeapLayout")) db.syncHeapLayout(table.oid);
                    },
                    @intFromEnum(Op.truncate) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        for (0..table.row_high) |slot| {
                            if (table.rows[slot].newest == 0) continue;
                            const old = S.visible(table, slot) orelse continue;
                            S.summarize(table, old, false, csn);
                            S.scanPublish(table, old, false);
                            retire(db, table, old, csn);
                        }
                        if (table.relkind != 'm') S.publishTruncate(table, csn);
                    },
                    @intFromEnum(Op.drop_table) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        db.replayDrop((@intFromPtr(table) - @intFromPtr(&db.tables[0])) / @sizeOf(S.Table), csn);
                        // Replay has no snapshot: the slot is free at once.
                        table.live = false;
                        table.dead_csn = 0;
                        S.releaseTypedRows(table);
                    },
                    @intFromEnum(Op.insert), @intFromEnum(Op.update) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        const rowid = try reader.int(u64);
                        const columns = try reader.number(op_tag.wide);
                        row = .{};
                        region.used = 0;
                        reader.values = &region;
                        for (0..columns) |index| row.cells[index] = (try decodeValue(&reader)).cell;
                        reader.values = null;
                        if (tag == @intFromEnum(Op.insert)) {
                            try S.ensureVersions(table, 1, csn);
                            try S.admitVersion(table, &row.cells);
                            try S.ensureRowSlot(table, csn);
                            const slot = S.allocRow(table, rowid);
                            _ = try writeVersion(db, table, slot, 0, &row, csn);
                            if (rowid + 1 > table.next_rowid) table.next_rowid = rowid + 1;
                        } else {
                            const slot = S.findRow(table, rowid) orelse return error.ChangeRecordConflict;
                            const old = S.visible(table, slot) orelse return error.ChangeRecordConflict;
                            const new = try writeVersion(db, table, slot, old + 1, &row, csn);
                            S.summarizeUpdate(table, old, new, csn);
                            S.scanPublish(table, new, true);
                            retire(db, table, old, csn);
                        }
                    },
                    @intFromEnum(Op.delete) => {
                        const table = try tableByOid(db, try reader.int(u32));
                        const slot = S.findRow(table, try reader.int(u64)) orelse return error.ChangeRecordConflict;
                        const old = S.visible(table, slot) orelse return error.ChangeRecordConflict;
                        S.summarize(table, old, false, csn);
                        S.scanPublish(table, old, false);
                        retire(db, table, old, csn);
                    },
                    @intFromEnum(Op.catalog_counters), @intFromEnum(Op.catalog_counters_with_constraints), @intFromEnum(Op.catalog_counters_with_defaults), @intFromEnum(Op.catalog_counters_wide) => {
                        const wide = tag == @intFromEnum(Op.catalog_counters_wide);
                        db.oid_counter = (try reader.int(u32)) - first_oid;
                        const tables: u32 = if (wide) try reader.int(u32) else try reader.int(u8);
                        for (0..tables) |_| {
                            const table = try tableByOid(db, try reader.int(u32));
                            table.next_rowid = try reader.int(u64);
                        }
                        if (tag != @intFromEnum(Op.catalog_counters)) db.next_constraint_oid = try reader.int(u32);
                        if (wide or tag == @intFromEnum(Op.catalog_counters_with_defaults)) db.next_default_oid = try reader.int(u32);
                    },
                    @intFromEnum(Op.alter_sequence), @intFromEnum(Op.alter_sequence_ownership) => {
                        const index = try seqByOid(db, try reader.int(u32));
                        const state = try decodeSequenceState(&reader);
                        db.seqs[index].spec = state.spec;
                        sequence.Sequences(config).restore(&db.seqs[index], state.last_value, state.is_called);
                        if (tag == @intFromEnum(Op.alter_sequence_ownership)) {
                            db.seqs[index].owner = try reader.int(u32);
                            db.seqs[index].owner_column = @intCast(try reader.number(op_tag.wide));
                        }
                    },
                    @intFromEnum(Op.create_schema), @intFromEnum(Op.create_owned_schema), @intFromEnum(Op.create_private_schema) => {
                        const oid = try reader.int(u32);
                        const schema_name = try reader.name();
                        const owner = if (tag != @intFromEnum(Op.create_schema)) try reader.int(u32) else catalog_objects.bootstrap_role;
                        for (&db.schemas, 0..) |*schema, index| if (!schema.live) {
                            schema.* = .{ .live = true, .oid = oid, .owner = owner, .private_usage = tag == @intFromEnum(Op.create_private_schema), .name = .{ .len = schema_name.len } };
                            @memcpy(schema.name.bytes[0..schema_name.len], schema_name);
                            try db.replayCreateSchema(index, csn);
                            break;
                        };
                        db.oid_counter = @max(db.oid_counter, oid + 1 - first_oid);
                    },
                    @intFromEnum(Op.drop_schema) => {
                        const oid = try reader.int(u32);
                        for (&db.schemas, 0..) |*schema, index| if (schema.live and schema.oid == oid) {
                            db.replayDropSchema(index, csn);
                            schema.live = false;
                            break;
                        };
                    },
                    @intFromEnum(Op.rename_schema) => {
                        const oid = try reader.int(u32);
                        const new_name = try reader.name();
                        for (&db.schemas, 0..) |*schema, index| if (schema.live and schema.dead_csn == 0 and schema.oid == oid) {
                            try db.replayRenameSchema(index, new_name, csn);
                            break;
                        };
                    },
                    @intFromEnum(Op.create_routine)...@intFromEnum(Op.drop_rule), @intFromEnum(Op.create_routine_extended), @intFromEnum(Op.create_rule_action), @intFromEnum(Op.create_trigger_extended), @intFromEnum(Op.create_cast), @intFromEnum(Op.drop_cast) => {
                        const payload = try reader.take(try reader.int(u32));
                        try db.replayObject(tag, payload, csn);
                    },
                    @intFromEnum(Op.create_sequence), @intFromEnum(Op.create_sequence_cached), @intFromEnum(Op.create_scoped_identity_sequence), @intFromEnum(Op.create_scoped_sequence), @intFromEnum(Op.create_scoped_serial_sequence) => {
                        const definition = try decodeCreateSequence(&reader, tag, op_tag.wide);
                        for (&db.seqs, 0..) |*seq, index| if (!seq.live) {
                            sequence.Sequences(config).init(seq, definition.oid, definition.name, definition.spec, definition.owner, definition.owner_column);
                            seq.namespace = definition.namespace;
                            try db.replayCreateSequence(index, csn);
                            break;
                        };
                        db.oid_counter = @max(db.oid_counter, definition.oid + 1 - first_oid);
                    },
                    @intFromEnum(Op.drop_sequence) => {
                        const index = try seqByOid(db, try reader.int(u32));
                        db.replayDropSequence(index, csn);
                        db.seqs[index].live = false;
                    },
                    @intFromEnum(Op.rename_sequence) => {
                        const index = try seqByOid(db, try reader.int(u32));
                        const new_name = try reader.name();
                        db.replayDropSequence(index, csn);
                        const seq = &db.seqs[index];
                        const old_name = seq.name;
                        seq.name.len = new_name.len;
                        @memcpy(seq.name.bytes[0..new_name.len], new_name);
                        // The column defaults naming it follow (ALTER's
                        // renameSerialDefaults).
                        try db.renameSerialDefaults(seq.namespace, old_name, seq.name);
                        try db.replayCreateSequence(index, csn);
                    },
                    @intFromEnum(Op.sequence_schema) => {
                        const index = try seqByOid(db, try reader.int(u32));
                        const namespace = try reader.int(u32);
                        db.replayDropSequence(index, csn);
                        db.seqs[index].namespace = namespace;
                        try db.replayCreateSequence(index, csn);
                    },
                    @intFromEnum(Op.sequence) => {
                        const index = try seqByOid(db, try reader.int(u32));
                        const last_value = try reader.int(i64);
                        const called = try reader.int(u8) == 1;
                        sequence.Sequences(config).restore(&db.seqs[index], last_value, called);
                    },
                    @intFromEnum(Op.object_create) => {
                        const object = try O.decodeCreate(record, &reader.position);
                        db.catalog_objects.applyCreate(&object, db.epoch, db.cid, csn);
                        const width = object.oidWidth();
                        if (width != 0) db.oid_counter = @max(db.oid_counter, object.oid + width - first_oid);
                        if (catalog_objects.relationFile(object.kind, object.grantee)) db.oid_counter = @max(db.oid_counter, object.flags + 1 - first_oid);
                        if (object.kind == .large_object and object.grant_flags & catalog_objects.large_object_generated_oid != 0)
                            db.oid_counter = @max(db.oid_counter, object.target + 1 - first_oid);
                    },
                    @intFromEnum(Op.object_drop) => {
                        const key = try O.decodeDrop(record, &reader.position);
                        db.catalog_objects.applyDrop(&key);
                    },
                    @intFromEnum(Op.large_object_page) => {
                        const page = try decodeLargeObjectPage(&reader);
                        db.large_pages.?.replay(page.key, page.bytes, csn);
                    },
                    else => return error.UnsupportedLogVersion,
                }
            }
            db.csn = csn;
        }
    };
}
