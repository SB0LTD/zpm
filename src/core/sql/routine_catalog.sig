//! Routine, trigger and rule catalog objects (Layer 0, conformance lane B11
//! wave 3, docs/SQL_ROUTINES.md).
//!
//! Functions and procedures (pg_proc), triggers (pg_trigger) and rewrite
//! rules (pg_rewrite) are their own fixed-capacity slot arrays
//! (Config.routines, Config.triggers, Config.rules). Every slot is one
//! version of an object with the MVCC stamps of a row version (storage.sig):
//! its creation is visible when it committed at or before the snapshot, or
//! when the snapshot's own transaction created it in an earlier statement;
//! deletion follows the same rule on xmax. CREATE OR REPLACE marks the
//! visible version deleted and writes a new version with the same OID, as
//! ALTER TABLE does with table slots. A slot is reused once its deleting
//! version passed the reclamation horizon (or at once after an abort).
//!
//! Change records (kind 3, change_log.sig) carry each effect as its own op
//! with a length-prefixed payload: 60 create_routine, 61 drop_routine,
//! 62 create_trigger, 63 drop_trigger, 64 create_rule, 65 drop_rule (66-69
//! stay reserved). Payloads (little endian, `name` = len u8 + bytes, `text` =
//! len u16 + bytes):
//!   60: oid u32, namespace u32, name, kind u8 ('f' function, 'p' procedure),
//!       language u8 (0 sql, 1 plpgsql, 3 internal), volatility u8 ('i', 's', 'v'),
//!       strict u8, arg_count u8, per argument: name, type OID u32, typmod
//!       i32; return type OID u32 (2278 void, 2279 trigger), return typmod
//!       i32, body text, optional owner OID u32, and optional EXECUTE ACL
//!       (owner/PUBLIC flags u8, count u8, grantee OIDs u32). Extended ACLs
//!       set flag 0x80 and encode (grantee u32, grantor u32, option u8) per
//!       entry; flag 0x04 retains an explicit owner grant option. Legacy
//!       owner-issued records retain their original encoding.
//!   62: oid u32, name, table OID u32, function OID u32, tgtype u8
//!       (PostgreSQL's bits: 1 ROW, 2 BEFORE, 4 INSERT, 8 DELETE, 16 UPDATE,
//!       32 TRUNCATE, 64 INSTEAD), column_count u8 + column indexes u8
//!       (UPDATE OF), WHEN text, nargs u8, arguments text (NUL-terminated
//!       strings). tgtype bit 128 (never a PostgreSQL bit; set only when an
//!       UPDATE OF column number or count does not fit a byte): column_count
//!       u16 + column indexes u16. Other triggers keep their bytes.
//!   64: oid u32, name, table OID u32, event u8 ('2' UPDATE, '3' INSERT,
//!       '4' DELETE), instead u8, WHERE text (empty: unconditional).
//!   61 / 63 / 65: oid u32.
//!   120 (B11 wave 5): a trigger with REFERENCING transition tables or a
//!       constraint trigger: flags u8 (1 OLD TABLE, 2 NEW TABLE, 4
//!       constraint, 8 DEFERRABLE, 16 INITIALLY DEFERRED), the OLD TABLE
//!       name and the NEW TABLE name (when flagged), for a constraint
//!       trigger its constraint OID u32 and FROM table OID u32 (0: none),
//!       then the op-62 payload. Other triggers keep op 62 byte for byte.
//!   80 (B11 wave 4): a routine with parameter modes, DEFAULT values,
//!       RETURNS SETOF / TABLE, SECURITY DEFINER or SET clauses:
//!       extension length u16, extension, then the op-60 payload. The
//!       extension: version u8 (1), flags u8 (1 retset, 2 security
//!       definer, 4 SETOF a table's row type: its TABLE columns are no
//!       routine variables, B11 wave 5), parameter count u8 and every parameter's mode u8 in
//!       declaration order ('i', 'o', 'b', 'v', 't'), then per 'o' / 't'
//!       parameter: name (len u8, may be 0), type OID u32, typmod i32;
//!       default count u8, defaults text (NUL-terminated expressions of the
//!       last inputs); setting count u8, settings text (NUL-terminated
//!       `name=value`). Routines without these features keep op 60 and
//!       its bytes unchanged.
//! Decoders validate every byte (bounded lengths, known type OIDs, flags,
//! no trailing bytes) and never recurse.
const std = @import("std");
const types = @import("types.sig");
const value_module = @import("value.sig");
const privilege_graph = @import("privilege_graph.sig");
const routine_types = @import("routine_types.sig");
const information_schema = @import("information_schema.sig");
const execute_privilege = @import("catalog_objects.sig").priv_execute;
const storage = @import("storage.sig");
const polymorphic = @import("polymorphic.sig");
const aggregate_def = @import("aggregate_def.sig");
const Error = types.Error;

pub const void_oid: u32 = 2278;
pub const trigger_oid: u32 = 2279;
/// RETURNS event_trigger (event_trigger.c).
pub const event_trigger_oid: u32 = 3838;
/// suppress_redundant_updates_trigger (trigfuncs.c): a built-in trigger
/// function triggers may name (round 14).
pub const suppress_redundant_updates_oid: u32 = 1291;
/// tsvector_update_trigger / tsvector_update_trigger_column
/// (tsvector_op.c): built-in trigger functions (round 16).
pub const tsvector_update_trigger_oid: u32 = 3752;
pub const tsvector_update_trigger_column_oid: u32 = 3753;

/// A built-in trigger function the engine runs itself.
pub fn builtinTrigger(oid: u32) bool {
    return oid == suppress_redundant_updates_oid or oid == tsvector_update_trigger_oid or oid == tsvector_update_trigger_column_oid;
}

/// The built-in trigger function of `name` (pg_catalog), or null.
pub fn builtinTriggerByName(name: []const u8) ?u32 {
    if (types.same(name, "suppress_redundant_updates_trigger")) return suppress_redundant_updates_oid;
    if (types.same(name, "tsvector_update_trigger")) return tsvector_update_trigger_oid;
    if (types.same(name, "tsvector_update_trigger_column")) return tsvector_update_trigger_column_oid;
    return null;
}

/// A built-in trigger function's name.
pub fn builtinTriggerName(oid: u32) []const u8 {
    return switch (oid) {
        tsvector_update_trigger_oid => "tsvector_update_trigger",
        tsvector_update_trigger_column_oid => "tsvector_update_trigger_column",
        else => "suppress_redundant_updates_trigger",
    };
}
/// pg_proc.prorettype of a routine with several OUT parameters.
pub const record_oid: u32 = 2249;
/// The extended creation op (B11 wave 4, routines-sig lane: ops 80-84).
pub const create_routine_extended: u8 = 80;
/// Transition tables and constraint triggers (B11 wave 5, routines-trig
/// lane: op 120).
pub const create_trigger_extended: u8 = 120;
/// User casts (B11 wave 5, composite lane): op 121 creates one (payload in
/// encodeCast), op 122 drops one (its OID u32); 123-124 stay reserved.
pub const create_cast_op: u8 = 121;
pub const drop_cast_op: u8 = 122;
pub const trigger_old_table: u8 = 1;
pub const trigger_new_table: u8 = 2;
pub const trigger_constraint: u8 = 4;
pub const trigger_deferrable: u8 = 8;
pub const trigger_initially_deferred: u8 = 16;
/// Op 120 tgenabled bits (round 2): 0 'O', 32 'D', 64 'R', 96 'A'.
pub const trigger_enabled_mask: u8 = 96;
pub fn enabledFlags(enabled: u8) u8 {
    return switch (enabled) {
        'D' => 32,
        'R' => 64,
        'A' => 96,
        else => 0,
    };
}
/// Logged tgtype bit 128: UPDATE OF column count and numbers are u16.
pub const trigger_wide_columns: u8 = 128;

/// PostgreSQL pg_trigger.tgtype bits.
pub const tg_row: u8 = 1;
pub const tg_before: u8 = 2;
pub const tg_insert: u8 = 4;
pub const tg_delete: u8 = 8;
pub const tg_update: u8 = 16;
pub const tg_truncate: u8 = 32;
pub const tg_instead: u8 = 64;

/// Object class of a write-set entry (Mvcc.Write.new) and of an overlay slot.
pub const Class = enum(u8) { routine = 0, trigger = 1, rule = 2,
    /// User casts (B11 wave 5, composite lane).
    cast = 3 };

pub const Op = enum(u8) { create_routine = 60, drop_routine = 61, create_trigger = 62, drop_trigger = 63, create_rule = 64, drop_rule = 65, create_rule_action = 85, create_trigger_extended = 120 };

/// The MVCC stamps of one object version (the storage.Version rules).
pub const Stamp = struct {
    xmin: storage.TxRef = .{},
    xmin_cid: u32 = 0,
    xmin_csn: u64 = 0,
    xmax: storage.TxRef = .{},
    xmax_cid: u32 = 0,
    xmax_csn: u64 = 0,

    pub fn created(self: *const Stamp, snap: storage.Snapshot) bool {
        if (self.xmin_csn != 0) return self.xmin_csn <= snap.csn;
        return snap.own(self.xmin) and self.xmin_cid < snap.cid;
    }

    pub fn deleted(self: *const Stamp, snap: storage.Snapshot) bool {
        if (self.xmax.epoch == 0) return false;
        if (self.xmax_csn != 0) return self.xmax_csn <= snap.csn;
        return snap.own(self.xmax) and self.xmax_cid < snap.cid;
    }

    pub fn visible(self: *const Stamp, snap: storage.Snapshot) bool {
        return self.created(snap) and !self.deleted(snap);
    }

    /// Committed and not deleted by a committed transaction.
    pub fn committedLive(self: *const Stamp) bool {
        return self.xmin_csn != 0 and !(self.xmax.epoch != 0 and self.xmax_csn != 0);
    }

    /// Another live transaction's uncommitted creation of this version.
    pub fn creatorOther(self: *const Stamp, snap: storage.Snapshot) ?u16 {
        if (self.xmin_csn != 0 or snap.own(self.xmin)) return null;
        return self.xmin.slot;
    }

    /// Another live transaction's uncommitted deletion of this version.
    pub fn deleterOther(self: *const Stamp, snap: storage.Snapshot) ?u16 {
        if (self.xmax.epoch == 0 or self.xmax_csn != 0 or snap.own(self.xmax)) return null;
        return self.xmax.slot;
    }
};

/// Little-endian payload reader: every read is bounded (InvalidChangeRecord).
pub const Reader = struct {
    bytes: []const u8,
    position: usize = 0,

    pub fn take(self: *Reader, count: usize) Error![]const u8 {
        if (count > self.bytes.len - self.position) return error.InvalidChangeRecord;
        const out = self.bytes[self.position..][0..count];
        self.position += count;
        return out;
    }

    pub fn int(self: *Reader, comptime T: type) Error!T {
        const raw = try self.take(@sizeOf(T));
        var bits: u64 = 0;
        for (raw, 0..) |byte, index| bits |= @as(u64, byte) << @intCast(index * 8);
        return switch (T) {
            u8 => @truncate(bits),
            u16 => @truncate(bits),
            u32 => @truncate(bits),
            i32 => @bitCast(@as(u32, @truncate(bits))),
            else => @compileError("unsupported routine payload integer"),
        };
    }

    pub fn finished(self: *const Reader) bool {
        return self.position == self.bytes.len;
    }
};

/// Routine.language of LANGUAGE internal (B11 wave 6; 0 sql, 1 plpgsql).
pub const internal_language: u8 = 3;

/// Routine.language of a regression-test library C function (TEST BUILDS
/// ONLY, Config.regress_helpers; regress_helpers.sig): the body is the link
/// symbol of a native helper. Product builds never store it.
pub const regress_language: u8 = 5;

/// Round 2 (routines lane): user aggregates are routines of kind 'a'
/// with this language; their body is the aggregate_def encoding.
pub const aggregate_language: u8 = 4;
/// The "any" and internal pseudo-types (aggregate signatures).
pub const any_oid: u32 = 2276;
pub const internal_oid: u32 = 2281;
/// cstring: a type input function's argument, an output function's result.
pub const cstring_oid: u32 = 2275;

/// LANGUAGE internal symbols (PostgreSQL's fmgr_builtins names, as
/// pg_proc.prosrc spells them) and the SQL body each runs as here:
/// the routine's arguments are $1, $2, .... A symbol not listed is
/// 42883 at CREATE. PostgreSQL does not check the signature against
/// the C function's; here the body is bound with the routine's own
/// parameter types.
const Internal = struct { symbol: []const u8, body: []const u8 };
/// Operators of int2 / int4 / int8 / float4 / float8 (`int4pl`).
const internal_operators = [_]Internal{
    .{ .symbol = "pl", .body = "SELECT $1 + $2" },     .{ .symbol = "mi", .body = "SELECT $1 - $2" },
    .{ .symbol = "mul", .body = "SELECT $1 * $2" },    .{ .symbol = "div", .body = "SELECT $1 / $2" },
    .{ .symbol = "mod", .body = "SELECT $1 % $2" },    .{ .symbol = "eq", .body = "SELECT $1 = $2" },
    .{ .symbol = "ne", .body = "SELECT $1 <> $2" },    .{ .symbol = "lt", .body = "SELECT $1 < $2" },
    .{ .symbol = "le", .body = "SELECT $1 <= $2" },    .{ .symbol = "gt", .body = "SELECT $1 > $2" },
    .{ .symbol = "ge", .body = "SELECT $1 >= $2" },    .{ .symbol = "abs", .body = "SELECT abs($1)" },
    .{ .symbol = "um", .body = "SELECT -$1" },         .{ .symbol = "larger", .body = "SELECT greatest($1, $2)" },
    .{ .symbol = "smaller", .body = "SELECT least($1, $2)" },
};
const internal_routines = [_]Internal{
    // Round 4 (ddl lane): type I/O functions a base type names (CREATE
    // TYPE reads its representation from them; a direct call relabels).
    .{ .symbol = "int4in", .body = "SELECT $1" },    .{ .symbol = "int4out", .body = "SELECT $1" },
    .{ .symbol = "int8in", .body = "SELECT $1" },    .{ .symbol = "int8out", .body = "SELECT $1" },
    .{ .symbol = "textin", .body = "SELECT $1" },    .{ .symbol = "textout", .body = "SELECT $1" },
    .{ .symbol = "boolin", .body = "SELECT $1" },    .{ .symbol = "boolout", .body = "SELECT $1" },
    .{ .symbol = "varcharin", .body = "SELECT $1" }, .{ .symbol = "varcharout", .body = "SELECT $1" },
    .{ .symbol = "varcharsend", .body = "SELECT $1" }, .{ .symbol = "varcharrecv", .body = "SELECT $1" },
    .{ .symbol = "lower", .body = "SELECT lower($1)" },
    .{ .symbol = "hashint4", .body = "SELECT hashint4($1::int4)" },
    .{ .symbol = "numeric_add", .body = "SELECT $1 + $2" }, .{ .symbol = "numeric_sub", .body = "SELECT $1 - $2" },
    .{ .symbol = "numeric_mul", .body = "SELECT $1 * $2" }, .{ .symbol = "numeric_div", .body = "SELECT $1 / $2" },
    .{ .symbol = "numeric_mod", .body = "SELECT $1 % $2" }, .{ .symbol = "numeric_eq", .body = "SELECT $1 = $2" },
    .{ .symbol = "numeric_ne", .body = "SELECT $1 <> $2" }, .{ .symbol = "numeric_lt", .body = "SELECT $1 < $2" },
    .{ .symbol = "numeric_le", .body = "SELECT $1 <= $2" }, .{ .symbol = "numeric_gt", .body = "SELECT $1 > $2" },
    .{ .symbol = "numeric_ge", .body = "SELECT $1 >= $2" }, .{ .symbol = "numeric_abs", .body = "SELECT abs($1)" },
    .{ .symbol = "numeric_uminus", .body = "SELECT -$1" },  .{ .symbol = "numeric_larger", .body = "SELECT greatest($1, $2)" },
    .{ .symbol = "numeric_smaller", .body = "SELECT least($1, $2)" },
    // Round 2 (routines lane): CREATE OPERATOR's factorial.
    .{ .symbol = "numeric_fac", .body = "SELECT factorial($1)" },
    // geo_selfuncs.c: the geometric estimators' constant selectivities.
    .{ .symbol = "contsel", .body = "SELECT 0.001::float8" },       .{ .symbol = "contjoinsel", .body = "SELECT 0.001::float8" },
    .{ .symbol = "areasel", .body = "SELECT 0.005::float8" },       .{ .symbol = "areajoinsel", .body = "SELECT 0.005::float8" },
    .{ .symbol = "positionsel", .body = "SELECT 0.1::float8" },     .{ .symbol = "positionjoinsel", .body = "SELECT 0.1::float8" },
    .{ .symbol = "texteq", .body = "SELECT $1 = $2" },          .{ .symbol = "textne", .body = "SELECT $1 <> $2" },
    .{ .symbol = "booleq", .body = "SELECT $1 = $2" },          .{ .symbol = "boolne", .body = "SELECT $1 <> $2" },
    .{ .symbol = "text_lt", .body = "SELECT $1 < $2" },         .{ .symbol = "text_le", .body = "SELECT $1 <= $2" },
    .{ .symbol = "text_gt", .body = "SELECT $1 > $2" },         .{ .symbol = "text_ge", .body = "SELECT $1 >= $2" },
    .{ .symbol = "int4and", .body = "SELECT $1 & $2" },         .{ .symbol = "int4or", .body = "SELECT $1 | $2" },
    .{ .symbol = "int4xor", .body = "SELECT $1 # $2" },         .{ .symbol = "int4not", .body = "SELECT ~$1" },
    .{ .symbol = "int4shl", .body = "SELECT $1 << $2" },        .{ .symbol = "int4shr", .body = "SELECT $1 >> $2" },
    .{ .symbol = "int4inc", .body = "SELECT $1 + 1" },          .{ .symbol = "int8inc", .body = "SELECT $1 + 1" },
    // int4_sum: NULL state takes the value; a NULL value keeps the state.
    .{ .symbol = "int4_sum", .body = "SELECT CASE WHEN $2 IS NULL THEN $1 ELSE coalesce($1, 0) + $2 END" },
    .{ .symbol = "numeric_sqrt", .body = "SELECT sqrt($1)" },   .{ .symbol = "dsqrt", .body = "SELECT sqrt($1)" },
    .{ .symbol = "numeric_power", .body = "SELECT power($1, $2)" }, .{ .symbol = "dpow", .body = "SELECT power($1, $2)" },
    .{ .symbol = "numeric_round", .body = "SELECT round($1, $2)" }, .{ .symbol = "dround", .body = "SELECT round($1)" },
    .{ .symbol = "numeric_trunc", .body = "SELECT trunc($1, $2)" }, .{ .symbol = "dtrunc", .body = "SELECT trunc($1)" },
    .{ .symbol = "numeric_ceil", .body = "SELECT ceil($1)" },   .{ .symbol = "dceil", .body = "SELECT ceil($1)" },
    .{ .symbol = "numeric_floor", .body = "SELECT floor($1)" }, .{ .symbol = "dfloor", .body = "SELECT floor($1)" },
    .{ .symbol = "drandom", .body = "SELECT random()" },
    // float.c / numeric.c transcendental functions (round 7, psqlmisc lane:
    // psql's \df+ test declares LANGUAGE internal AS 'dsin').
    .{ .symbol = "dsin", .body = "SELECT sin($1)" },          .{ .symbol = "dcos", .body = "SELECT cos($1)" },
    .{ .symbol = "dtan", .body = "SELECT tan($1)" },          .{ .symbol = "dasin", .body = "SELECT asin($1)" },
    .{ .symbol = "dacos", .body = "SELECT acos($1)" },        .{ .symbol = "datan", .body = "SELECT atan($1)" },
    .{ .symbol = "dexp", .body = "SELECT exp($1)" },          .{ .symbol = "numeric_exp", .body = "SELECT exp($1)" },
    .{ .symbol = "dlog1", .body = "SELECT ln($1)" },          .{ .symbol = "numeric_ln", .body = "SELECT ln($1)" },
    .{ .symbol = "dlog10", .body = "SELECT log($1)" },        .{ .symbol = "dcbrt", .body = "SELECT cbrt($1)" },
    .{ .symbol = "i4tod", .body = "SELECT $1::float8" },        .{ .symbol = "int4_numeric", .body = "SELECT $1::numeric" },
    .{ .symbol = "int4_bool", .body = "SELECT $1::boolean" },   .{ .symbol = "bool_int4", .body = "SELECT $1::int4" },
    .{ .symbol = "text_name", .body = "SELECT $1::name" },      .{ .symbol = "name_text", .body = "SELECT $1::text" },
    .{ .symbol = "text_larger", .body = "SELECT greatest($1, $2)" }, .{ .symbol = "text_smaller", .body = "SELECT least($1, $2)" },
    .{ .symbol = "btint4cmp", .body = "SELECT CASE WHEN $1 < $2 THEN -1 WHEN $1 > $2 THEN 1 ELSE 0 END" },
    .{ .symbol = "btint8cmp", .body = "SELECT CASE WHEN $1 < $2 THEN -1 WHEN $1 > $2 THEN 1 ELSE 0 END" },
    .{ .symbol = "bttextcmp", .body = "SELECT CASE WHEN $1 < $2 THEN -1 WHEN $1 > $2 THEN 1 ELSE 0 END" },
    .{ .symbol = "textlen", .body = "SELECT length($1)" },      .{ .symbol = "bpcharlen", .body = "SELECT length($1)" },
    .{ .symbol = "textoctetlen", .body = "SELECT octet_length($1)" }, .{ .symbol = "textcat", .body = "SELECT $1 || $2" },
    .{ .symbol = "upper", .body = "SELECT upper($1)" },         .{ .symbol = "lower", .body = "SELECT lower($1)" },
    .{ .symbol = "initcap", .body = "SELECT initcap($1)" },     .{ .symbol = "btrim", .body = "SELECT btrim($1, $2)" },
    .{ .symbol = "btrim1", .body = "SELECT btrim($1)" },        .{ .symbol = "ltrim1", .body = "SELECT ltrim($1)" },
    .{ .symbol = "rtrim1", .body = "SELECT rtrim($1)" },        .{ .symbol = "replace_text", .body = "SELECT replace($1, $2, $3)" },
    .{ .symbol = "text_substr", .body = "SELECT substr($1, $2, $3)" }, .{ .symbol = "text_substr_no_len", .body = "SELECT substr($1, $2)" },
    .{ .symbol = "textpos", .body = "SELECT strpos($1, $2)" },  .{ .symbol = "md5_text", .body = "SELECT md5($1)" },
    .{ .symbol = "text_reverse", .body = "SELECT reverse($1)" }, .{ .symbol = "text_left", .body = "SELECT left($1, $2)" },
    .{ .symbol = "text_right", .body = "SELECT right($1, $2)" }, .{ .symbol = "lpad", .body = "SELECT lpad($1, $2, $3)" },
    .{ .symbol = "rpad", .body = "SELECT rpad($1, $2, $3)" },   .{ .symbol = "repeat", .body = "SELECT repeat($1, $2)" },
    .{ .symbol = "split_part", .body = "SELECT split_part($1, $2, $3)" }, .{ .symbol = "to_hex32", .body = "SELECT to_hex($1)" },
    .{ .symbol = "ascii", .body = "SELECT ascii($1)" },         .{ .symbol = "chr", .body = "SELECT chr($1)" },
    .{ .symbol = "quote_ident", .body = "SELECT quote_ident($1)" }, .{ .symbol = "quote_literal", .body = "SELECT quote_literal($1)" },
    .{ .symbol = "now", .body = "SELECT now()" },               .{ .symbol = "timeofday", .body = "SELECT timeofday()" },
    .{ .symbol = "statement_timestamp", .body = "SELECT statement_timestamp()" }, .{ .symbol = "clock_timestamp", .body = "SELECT clock_timestamp()" },
    .{ .symbol = "timestamp_part", .body = "SELECT date_part($1, $2)" }, .{ .symbol = "pg_backend_pid", .body = "SELECT pg_backend_pid()" },
    .{ .symbol = "pg_typeof", .body = "SELECT pg_typeof($1)" }, .{ .symbol = "current_user", .body = "SELECT current_user" },
    .{ .symbol = "session_user", .body = "SELECT session_user" }, .{ .symbol = "current_database", .body = "SELECT current_database()" },
    .{ .symbol = "array_length", .body = "SELECT array_length($1, $2)" }, .{ .symbol = "array_upper", .body = "SELECT array_upper($1, $2)" },
    .{ .symbol = "array_lower", .body = "SELECT array_lower($1, $2)" }, .{ .symbol = "array_ndims", .body = "SELECT array_ndims($1)" },
    // Aggregate support functions (round 2, routines lane): int4_avg_accum's
    // state is {count, sum}; float8_accum's {N, Sx, Sxx} (Youngs-Cramer).
    .{ .symbol = "int8inc_any", .body = "SELECT $1 + 1" },
    .{ .symbol = "int4_avg_accum", .body = "SELECT ARRAY[$1[1] + 1, $1[2] + $2]::int8[]" },
    .{ .symbol = "int8_avg", .body = "SELECT CASE WHEN $1[1] = 0 THEN NULL ELSE $1[2]::numeric / $1[1] END" },
    .{ .symbol = "float8_accum", .body = "SELECT ARRAY[$1[1] + 1, $1[2] + $2, CASE WHEN $1[1] > 0 THEN $1[3] + ($2 * ($1[1] + 1) - ($1[2] + $2)) * ($2 * ($1[1] + 1) - ($1[2] + $2)) / ($1[1] * ($1[1] + 1)) ELSE 0 END]::float8[]" },
    .{ .symbol = "float8_avg", .body = "SELECT CASE WHEN $1[1] = 0 THEN NULL ELSE $1[2] / $1[1] END" },
    .{ .symbol = "array_append", .body = "SELECT array_append($1, $2)" },
    .{ .symbol = "generate_series_int4", .body = "SELECT generate_series($1, $2)" }, .{ .symbol = "generate_series_step_int4", .body = "SELECT generate_series($1, $2, $3)" },
    .{ .symbol = "generate_series_int8", .body = "SELECT generate_series($1, $2)" }, .{ .symbol = "generate_series_step_int8", .body = "SELECT generate_series($1, $2, $3)" },
    // array_cmp's order: the larger / smaller whole array.
    .{ .symbol = "array_larger", .body = "SELECT greatest($1, $2)" },
    .{ .symbol = "array_smaller", .body = "SELECT least($1, $2)" },
};

/// The window functions' symbols (windowfuncs.c) and the built-in function
/// each is: a routine naming one is a window function (prokind 'w'), called
/// only with OVER, which the binder turns into that function. `body` gives
/// the result a type; it never runs.
pub const WindowSymbol = struct { symbol: []const u8, name: []const u8, body: []const u8 };
pub const window_symbols = [_]WindowSymbol{
    .{ .symbol = "window_row_number", .name = "row_number", .body = "SELECT NULL::int8" },
    .{ .symbol = "window_rank", .name = "rank", .body = "SELECT NULL::int8" },
    .{ .symbol = "window_dense_rank", .name = "dense_rank", .body = "SELECT NULL::int8" },
    .{ .symbol = "window_percent_rank", .name = "percent_rank", .body = "SELECT NULL::float8" },
    .{ .symbol = "window_cume_dist", .name = "cume_dist", .body = "SELECT NULL::float8" },
    .{ .symbol = "window_ntile", .name = "ntile", .body = "SELECT $1" },
    .{ .symbol = "window_lag", .name = "lag", .body = "SELECT $1" },
    .{ .symbol = "window_lag_with_offset", .name = "lag", .body = "SELECT $1" },
    .{ .symbol = "window_lag_with_offset_and_default", .name = "lag", .body = "SELECT $1" },
    .{ .symbol = "window_lead", .name = "lead", .body = "SELECT $1" },
    .{ .symbol = "window_lead_with_offset", .name = "lead", .body = "SELECT $1" },
    .{ .symbol = "window_lead_with_offset_and_default", .name = "lead", .body = "SELECT $1" },
    .{ .symbol = "window_first_value", .name = "first_value", .body = "SELECT $1" },
    .{ .symbol = "window_last_value", .name = "last_value", .body = "SELECT $1" },
    .{ .symbol = "window_nth_value", .name = "nth_value", .body = "SELECT $1" },
};

/// The position in window_symbols of a LANGUAGE internal symbol.
pub fn windowSymbol(symbol: []const u8) ?usize {
    for (window_symbols, 0..) |entry, index| if (std.mem.eql(u8, entry.symbol, symbol)) return index;
    return null;
}

/// The SQL body a LANGUAGE internal symbol runs as (null: unknown).
pub fn internalBody(symbol: []const u8) ?[]const u8 {
    if (windowSymbol(symbol)) |index| return window_symbols[index].body;
    for (internal_routines) |entry| if (std.mem.eql(u8, entry.symbol, symbol)) return entry.body;
    inline for (.{ "int2", "int4", "int8", "float4", "float8" }) |prefix| {
        if (symbol.len > prefix.len and std.mem.eql(u8, symbol[0..prefix.len], prefix)) {
            for (internal_operators) |entry| if (std.mem.eql(u8, entry.symbol, symbol[prefix.len..])) return entry.body;
        }
    }
    return null;
}

pub fn Catalog(comptime config: types.Config) type {
    // Write-set entries name an object version by its index in their
    // table-slot field (create_object / drop_object).
    if (config.routines > std.math.maxInt(types.TableSlot(config)) or config.triggers > std.math.maxInt(types.TableSlot(config)) or
        config.rules > std.math.maxInt(types.TableSlot(config))) @compileError("routine capacities must fit write-set slots");
    if (config.routine_args > 255 or config.routine_bytes > 0xffff) @compileError("routine capacities must fit change records");
    const V = types.Values(config);
    return struct {
        pub const Name = V.Name;
        /// A trigger or rule version index in per-table lists.
        pub const TriggerIndex = if (config.triggers <= 256) u8 else u16;
        pub const RuleIndex = if (config.rules <= 256) u8 else u16;
        pub const arg_bytes: usize = @max(config.routine_bytes / 4, 16);
        /// Largest object payload (a routine with every argument named).
        pub const payload_bytes: usize = config.routine_bytes + arg_bytes + config.routine_args * (config.name_bytes + 10) + config.columns + 2 * config.name_bytes + 64 + 9 * @as(usize, config.routine_acl_entries) +
            // The op-80 extension (B11 wave 4).
            2 * arg_bytes + config.routine_args * (config.name_bytes + 10) + 16;

        /// Inline object text (bodies, WHEN conditions, rule qualifications).
        pub const Text = struct {
            bytes: [config.routine_bytes]u8 = @splat(0),
            len: usize = 0,

            pub fn slice(self: *const Text) []const u8 {
                return self.bytes[0..self.len];
            }

            pub fn set(self: *Text, value: []const u8) Error!void {
                if (value.len > config.routine_bytes) return error.TextCapacity;
                @memcpy(self.bytes[0..value.len], value);
                self.len = value.len;
            }
        };

        pub const ExecuteAcl = struct {
            explicit: bool = false,
            owner: bool = true,
            owner_option: bool = false,
            public: bool = true,
            count: u8 = 0,
            grantees: [config.routine_acl_entries]u32 = @splat(0),
            /// Zero denotes the owner, preserving owner-issued ACL constructors.
            grantors: [config.routine_acl_entries]u32 = @splat(0),
            options: [config.routine_acl_entries]bool = @splat(false),

            pub fn roles(self: *const ExecuteAcl) []const u32 {
                return self.grantees[0..self.count];
            }

            pub fn grantor(self: *const ExecuteAcl, index: usize, owner: u32) u32 {
                return if (self.grantors[index] == 0) owner else self.grantors[index];
            }

            pub fn extended(self: *const ExecuteAcl, owner: u32) bool {
                if (self.owner_option) return true;
                for (0..self.count) |index| {
                    if (self.options[index] or self.grantor(index, owner) != owner) return true;
                }
                return false;
            }

            pub fn graph(self: *const ExecuteAcl, owner: u32, edges: []privilege_graph.Edge) privilege_graph.Graph {
                var result: privilege_graph.Graph = .{ .edges = edges, .owner = owner, .privileges = execute_privilege };
                result.add(.{ .grantor = owner, .grantee = 0, .flags = if (self.public) execute_privilege else 0, .options = 0 });
                result.add(.{ .grantor = owner, .grantee = owner, .flags = if (self.owner) execute_privilege else 0,
                    .options = if (self.owner_option) execute_privilege else 0 });
                for (self.roles(), 0..) |role, index| result.add(.{
                    .grantor = self.grantor(index, owner), .grantee = role, .flags = execute_privilege,
                    .options = if (self.options[index]) execute_privilege else 0,
                });
                return result;
            }

            pub fn assignGraph(self: *ExecuteAcl, grants: privilege_graph.Graph) Error!void {
                self.* = .{ .explicit = true, .owner = false, .public = false };
                for (grants.edges[0..grants.len]) |edge| {
                    if (edge.flags == 0) continue;
                    if (edge.grantor == grants.owner and edge.grantee == grants.owner) {
                        self.owner = true;
                        self.owner_option = edge.options != 0;
                    } else if (edge.grantor == grants.owner and edge.grantee == 0) {
                        self.public = true;
                    } else {
                        if (self.count == self.grantees.len) return error.ProgramLimitExceeded;
                        self.grantees[self.count] = edge.grantee;
                        self.grantors[self.count] = if (edge.grantor == grants.owner) 0 else edge.grantor;
                        self.options[self.count] = edge.options != 0;
                        self.count += 1;
                    }
                }
            }

            pub fn set(self: *ExecuteAcl, role: u32, owner: u32, allow: bool) Error!void {
                self.explicit = true;
                if (role == owner) {
                    self.owner = allow;
                    if (!allow) self.owner_option = false;
                    return;
                }
                if (role == 0) {
                    self.public = allow;
                    return;
                }
                for (self.roles(), 0..) |grantee, index| {
                    if (grantee != role or self.grantor(index, owner) != owner) continue;
                    if (!allow) {
                        const count = self.count - 1;
                        for (index..count) |i| {
                            self.grantees[i] = self.grantees[i + 1];
                            self.grantors[i] = self.grantors[i + 1];
                            self.options[i] = self.options[i + 1];
                        }
                        self.count = count;
                    }
                    return;
                }
                if (!allow) return;
                if (self.count == self.grantees.len) return error.ProgramLimitExceeded;
                self.grantees[self.count] = role;
                self.grantors[self.count] = 0;
                self.options[self.count] = false;
                self.count += 1;
            }
        };

        /// proparallel of Routine.parallel: UNSAFE, RESTRICTED, SAFE.
        pub const parallel_letters = "urs";

        pub const Routine = struct {
            live: bool = false,
            stamp: Stamp = .{},
            oid: u32 = 0,
            namespace: u32 = 2200,
            owner: u32 = @import("catalog_objects.sig").bootstrap_role,
            acl: ExecuteAcl = .{},
            name: Name = .{},
            /// 'f' function, 'p' procedure (pg_proc.prokind).
            kind: u8 = 'f',
            /// 0 SQL, 1 PL/pgSQL.
            language: u8 = 0,
            /// pg_proc.provolatile: 'i', 's' or 'v'.
            volatility: u8 = 'v',
            strict: bool = false,
            /// pg_proc.proleakproof (round 4, ddl lane; bit 1 of the logged
            /// strictness byte).
            leakproof: bool = false,
            /// pg_proc.procost as COST wrote it (0: the language's default,
            /// procost()).
            cost: f32 = 0,
            /// pg_proc.proparallel, a place in parallel_letters (bits 4-5
            /// of the logged strictness byte).
            parallel: u8 = 0,
            /// A SQL-standard body's form (prosqlbody; bits 2-3 of the
            /// logged strictness byte): 0 none (prosrc), 1 RETURN, 2 BEGIN
            /// ATOMIC, 3 BEGIN ATOMIC ending with a RETURN statement.
            sql_form: u8 = 0,
            arg_count: usize = 0,
            arg_names: [config.routine_args]Name = @splat(.{}),
            arg_oids: [config.routine_args]u32 = @splat(0),
            arg_typmods: [config.routine_args]i32 = @splat(-1),
            /// 2278 void, 2279 trigger, else a type OID.
            return_oid: u32 = void_oid,
            return_typmod: i32 = -1,
            body: Text = .{},
            // B11 wave 4 (op 80): parameter modes, defaults, set results,
            // SECURITY DEFINER and SET clauses.
            /// Every declared parameter's mode in declaration order ('i'
            /// IN, 'o' OUT, 'b' INOUT, 'v' VARIADIC, 't' TABLE column);
            /// empty when every parameter is IN.
            param_count: usize = 0,
            param_modes: [config.routine_args]u8 = @splat('i'),
            /// Modes of the inputs (the `arg_*` list): 'i', 'b' or 'v'.
            arg_modes: [config.routine_args]u8 = @splat('i'),
            /// Result columns (OUT, INOUT and TABLE parameters) in
            /// declaration order; an INOUT column's input index in
            /// `out_inputs` (0xff for OUT / TABLE).
            out_count: usize = 0,
            out_names: [config.routine_args]Name = @splat(.{}),
            out_oids: [config.routine_args]u32 = @splat(0),
            out_typmods: [config.routine_args]i32 = @splat(-1),
            out_inputs: [config.routine_args]u8 = @splat(0xff),
            /// pronargdefaults: the last `default_count` inputs have DEFAULT
            /// expressions (their SQL text, NUL-terminated in `defaults`).
            default_count: usize = 0,
            defaults: [arg_bytes]u8 = @splat(0),
            defaults_len: usize = 0,
            /// RETURNS SETOF / TABLE (proretset).
            retset: bool = false,
            /// RETURNS SETOF a table's row type (B11 wave 5): the TABLE
            /// columns are its columns, not PL/pgSQL variables.
            rowtype: bool = false,
            security_definer: bool = false,
            /// SET clauses (proconfig): NUL-terminated `name=value` entries.
            setting_count: usize = 0,
            settings: [arg_bytes]u8 = @splat(0),
            settings_len: usize = 0,

            pub fn args(self: *const Routine) []const u32 {
                return self.arg_oids[0..self.arg_count];
            }

            /// pg_proc.procost: 1 for LANGUAGE internal and C, else 100,
            /// unless COST was given (CreateFunction).
            pub fn procost(self: *const Routine) f32 {
                return if (self.cost != 0) self.cost else self.defaultCost();
            }

            pub fn defaultCost(self: *const Routine) f32 {
                return if (nativeLanguage(self.language)) 1 else 100;
            }

            /// Whether the routine needs the extended record (op 80).
            pub fn extended(self: *const Routine) bool {
                return self.param_count != 0 or self.default_count != 0 or self.retset or self.security_definer or self.setting_count != 0 or self.return_oid == record_oid;
            }

            /// A window function (LANGUAGE internal naming one of
            /// windowfuncs.c's): its position in window_symbols.
            pub fn windowFunction(self: *const Routine) ?usize {
                return if (self.language == internal_language) windowSymbol(self.body.slice()) else null;
            }

            /// The last input is VARIADIC (an array of its element type).
            pub fn variadic(self: *const Routine) bool {
                return self.arg_count != 0 and self.arg_modes[self.arg_count - 1] == 'v';
            }

            /// DEFAULT expression of input `index` (it must have one).
            pub fn defaultText(self: *const Routine, index: usize) []const u8 {
                return nulEntry(self.defaults[0..self.defaults_len], index - (self.arg_count - self.default_count));
            }

            pub fn setting(self: *const Routine, index: usize) []const u8 {
                return nulEntry(self.settings[0..self.settings_len], index);
            }
        };

        /// Entry `index` of NUL-terminated strings.
        pub fn nulEntry(bytes: []const u8, index: usize) []const u8 {
            var start: usize = 0;
            var seen: usize = 0;
            for (bytes, 0..) |byte, at| {
                if (byte != 0) continue;
                if (seen == index) return bytes[start..at];
                seen += 1;
                start = at + 1;
            }
            return "";
        }

        fn nulCount(bytes: []const u8) ?usize {
            var count: usize = 0;
            var start: usize = 0;
            for (bytes, 0..) |byte, at| {
                if (byte != 0) continue;
                if (at == start) return null;
                count += 1;
                start = at + 1;
            }
            if (start != bytes.len) return null;
            return count;
        }

        pub const Trigger = struct {
            live: bool = false,
            stamp: Stamp = .{},
            oid: u32 = 0,
            name: Name = .{},
            table_oid: u32 = 0,
            function_oid: u32 = 0,
            tgtype: u8 = 0,
            /// UPDATE OF column indexes (empty: every UPDATE).
            column_count: u16 = 0,
            columns: [config.columns]types.ColumnNumber(config) = @splat(0),
            when: Text = .{},
            nargs: usize = 0,
            /// NUL-terminated argument strings.
            args: [arg_bytes]u8 = @splat(0),
            args_len: usize = 0,
            /// B11 wave 5 (op 120): REFERENCING transition table names
            /// (empty: none), constraint trigger flags, its pg_constraint
            /// OID and FROM table (tgconstrrelid, 0: none).
            old_table: Name = .{},
            new_table: Name = .{},
            constraint: bool = false,
            deferrable: bool = false,
            initially_deferred: bool = false,
            constraint_oid: u32 = 0,
            constraint_relid: u32 = 0,
            /// pg_trigger.tgenabled (round 2, routines lane): 'O' origin,
            /// 'D' disabled, 'R' replica, 'A' always (ALTER TABLE ENABLE /
            /// DISABLE TRIGGER). Op 120 carries other values than 'O' in
            /// flag bits 32 / 64.
            enabled: u8 = 'O',

            /// Whether the trigger needs the extended record (op 120).
            pub fn extended(self: *const Trigger) bool {
                return self.old_table.len != 0 or self.new_table.len != 0 or self.constraint or self.enabled != 'O';
            }

            /// Whether the trigger fires under session_replication_role
            /// `replica` (false: origin / local).
            pub fn fires(self: *const Trigger, replica: bool) bool {
                return firesAs(self.enabled, replica);
            }

            /// fires() of tgenabled `enabled`.
            pub fn firesAs(enabled: u8, replica: bool) bool {
                return switch (enabled) {
                    'D' => false,
                    'R' => replica,
                    'A' => true,
                    else => !replica,
                };
            }

            pub fn transitions(self: *const Trigger) bool {
                return self.old_table.len != 0 or self.new_table.len != 0;
            }

            pub fn argument(self: *const Trigger, index: usize) []const u8 {
                var start: usize = 0;
                var seen: usize = 0;
                for (self.args[0..self.args_len], 0..) |byte, at| {
                    if (byte != 0) continue;
                    if (seen == index) return self.args[start..at];
                    seen += 1;
                    start = at + 1;
                }
                return "";
            }
        };

        pub const Rule = struct {
            live: bool = false,
            stamp: Stamp = .{},
            oid: u32 = 0,
            name: Name = .{},
            table_oid: u32 = 0,
            /// pg_rewrite.ev_type: '2' UPDATE, '3' INSERT, '4' DELETE.
            event: u8 = '4',
            instead: bool = true,
            /// WHERE qualification text (empty: unconditional).
            where: Text = .{},
            /// Action statements (B11 wave 4, op 85): empty for NOTHING;
            /// `multiple` when written in parentheses.
            action: Text = .{},
            multiple: bool = false,
            /// pg_rewrite.ev_enabled: 'O' origin, 'D' disabled, 'R' replica,
            /// 'A' always (ALTER TABLE ENABLE / DISABLE RULE); kept in bits
            /// 1-2 of the record's INSTEAD byte.
            enabled: u8 = 'O',

            /// Whether the rule fires under session_replication_role
            /// `replica` (false: origin / local), as matchLocks: replica
            /// skips ORIGIN and disabled rules, origin REPLICA and
            /// disabled ones.
            pub fn fires(self: *const Rule, replica: bool) bool {
                return switch (self.enabled) {
                    'D' => false,
                    'R' => replica,
                    'A' => true,
                    else => !replica,
                };
            }
        };

        /// A user cast (pg_cast; B11 wave 5, composite lane): `function`
        /// is the cast function's OID for method 'f' (0 otherwise).
        pub const Cast = struct {
            live: bool = false,
            stamp: Stamp = .{},
            oid: u32 = 0,
            source: u32 = 0,
            target: u32 = 0,
            function: u32 = 0,
            /// pg_cast.castcontext: 'e' explicit, 'a' assignment, 'i' implicit.
            context: u8 = 'e',
            /// pg_cast.castmethod: 'f' function, 'i' I/O (WITH INOUT),
            /// 'b' binary (WITHOUT FUNCTION).
            method: u8 = 'f',

            /// Whether the cast applies in a coercion `context`.
            pub fn applies(self: *const Cast, wanted: u8) bool {
                return switch (wanted) {
                    'e' => true,
                    'a' => self.context == 'a' or self.context == 'i',
                    else => self.context == 'i',
                };
            }
        };

        /// Every object slot of a database.
        pub const Set = struct {
            routines: [config.routines]Routine = @splat(.{}),
            triggers: [config.triggers]Trigger = @splat(.{}),
            rules: [config.rules]Rule = @splat(.{}),
            casts: [config.casts]Cast = @splat(.{}),
            /// One past the highest slot of each pool a version has occupied
            /// (B12 wave 7, per-statement cost): every live slot lies below
            /// it, so lookups and the per-statement checks scan the slots in
            /// use instead of the configured capacity (a slot is kilobytes;
            /// 255 of them per statement were a measured cost). occupy()
            /// raises it before a slot takes a version; reclaim() lowers it
            /// past freed trailing slots.
            routines_end: usize = 0,
            triggers_end: usize = 0,
            rules_end: usize = 0,
            casts_end: usize = 0,

            /// Slot `index` of `class` is about to hold a version.
            pub fn occupy(self: *Set, class: Class, index: usize) void {
                switch (class) {
                    .routine => self.routines_end = @max(self.routines_end, index + 1),
                    .trigger => self.triggers_end = @max(self.triggers_end, index + 1),
                    .rule => self.rules_end = @max(self.rules_end, index + 1),
                    .cast => self.casts_end = @max(self.casts_end, index + 1),
                }
            }

            /// The visible cast from type `source` to type `target`.
            pub fn findCast(self: *const Set, source: u32, target: u32, snap: storage.Snapshot) ?usize {
                for (self.casts[0..self.casts_end], 0..) |*item, index| {
                    if (item.live and item.stamp.visible(snap) and item.source == source and item.target == target) return index;
                }
                return null;
            }

            /// Another transaction's uncommitted version of that cast.
            pub fn castWriter(self: *const Set, source: u32, target: u32, snap: storage.Snapshot) ?u16 {
                for (self.casts[0..self.casts_end]) |*item| {
                    if (!item.live or item.source != source or item.target != target) continue;
                    if (item.stamp.creatorOther(snap)) |other| return other;
                    if (item.stamp.deleterOther(snap)) |other| return other;
                }
                return null;
            }

            pub fn visibleRoutine(self: *const Set, index: usize, snap: storage.Snapshot) bool {
                const item = &self.routines[index];
                return item.live and item.stamp.visible(snap);
            }

            /// The visible routine with this name and exact argument types.
            pub fn findRoutine(self: *const Set, namespace: u32, name: []const u8, args: []const u32, snap: storage.Snapshot) ?usize {
                for (self.routines[0..self.routines_end], 0..) |*item, index| {
                    if (!item.live or item.namespace != namespace or !item.stamp.visible(snap)) continue;
                    if (!types.same(item.name.slice(), name) or !sameArgs(item.args(), args)) continue;
                    return index;
                }
                return null;
            }

            /// Another live transaction creating or dropping a routine with
            /// this signature (CREATE waits for it, as for a unique key).
            pub fn routineWriter(self: *const Set, namespace: u32, name: []const u8, args: []const u32, snap: storage.Snapshot) ?u16 {
                for (self.routines[0..self.routines_end]) |*item| {
                    if (!item.live or item.namespace != namespace or !types.same(item.name.slice(), name) or !sameArgs(item.args(), args)) continue;
                    if (item.stamp.creatorOther(snap)) |other| if (item.stamp.xmax.epoch == 0) return other;
                    if (item.stamp.created(snap)) if (item.stamp.deleterOther(snap)) |other| return other;
                }
                return null;
            }

            pub fn routineByOid(self: *const Set, oid: u32, snap: storage.Snapshot) ?usize {
                for (self.routines[0..self.routines_end], 0..) |*item, index| {
                    if (item.live and item.oid == oid and item.stamp.visible(snap)) return index;
                }
                return null;
            }

            /// Visible triggers of a table, in name order (PostgreSQL fires
            /// triggers of the same kind alphabetically).
            pub fn tableTriggers(self: *const Set, table_oid: u32, snap: storage.Snapshot, out: *[config.triggers]TriggerIndex) usize {
                var count: usize = 0;
                for (self.triggers[0..self.triggers_end], 0..) |*item, index| {
                    if (!item.live or item.table_oid != table_oid or !item.stamp.visible(snap)) continue;
                    var at = count;
                    while (at > 0 and types.bytesOrder(self.triggers[out[at - 1]].name.slice(), item.name.slice()) > 0) : (at -= 1) out[at] = out[at - 1];
                    out[at] = @intCast(index);
                    count += 1;
                }
                return count;
            }

            pub fn findTrigger(self: *const Set, table_oid: u32, name: []const u8, snap: storage.Snapshot) ?usize {
                for (self.triggers[0..self.triggers_end], 0..) |*item, index| {
                    if (item.live and item.table_oid == table_oid and item.stamp.visible(snap) and types.same(item.name.slice(), name)) return index;
                }
                return null;
            }

            pub fn triggerWriter(self: *const Set, table_oid: u32, name: []const u8, snap: storage.Snapshot) ?u16 {
                for (self.triggers[0..self.triggers_end]) |*item| {
                    if (!item.live or item.table_oid != table_oid or !types.same(item.name.slice(), name)) continue;
                    if (item.stamp.creatorOther(snap)) |other| if (item.stamp.xmax.epoch == 0) return other;
                    if (item.stamp.created(snap)) if (item.stamp.deleterOther(snap)) |other| return other;
                }
                return null;
            }

            pub fn findRule(self: *const Set, table_oid: u32, name: []const u8, snap: storage.Snapshot) ?usize {
                for (self.rules[0..self.rules_end], 0..) |*item, index| {
                    if (item.live and item.table_oid == table_oid and item.stamp.visible(snap) and types.same(item.name.slice(), name)) return index;
                }
                return null;
            }

            pub fn ruleWriter(self: *const Set, table_oid: u32, name: []const u8, snap: storage.Snapshot) ?u16 {
                for (self.rules[0..self.rules_end]) |*item| {
                    if (!item.live or item.table_oid != table_oid or !types.same(item.name.slice(), name)) continue;
                    if (item.stamp.creatorOther(snap)) |other| if (item.stamp.xmax.epoch == 0) return other;
                    if (item.stamp.created(snap)) if (item.stamp.deleterOther(snap)) |other| return other;
                }
                return null;
            }

            /// Visible rules of a table for one event that fire under the
            /// session's replication role, in name order.
            pub fn tableRules(self: *const Set, table_oid: u32, event: u8, snap: storage.Snapshot, replica: bool, out: *[config.rules]RuleIndex) usize {
                var count: usize = 0;
                for (self.rules[0..self.rules_end], 0..) |*item, index| {
                    if (!item.live or item.table_oid != table_oid or item.event != event or !item.stamp.visible(snap) or !item.fires(replica)) continue;
                    var at = count;
                    while (at > 0 and types.bytesOrder(self.rules[out[at - 1]].name.slice(), item.name.slice()) > 0) : (at -= 1) out[at] = out[at - 1];
                    out[at] = @intCast(index);
                    count += 1;
                }
                return count;
            }

            /// Any visible or pending object version that names `oid` as
            /// its table or function (dependency checks).
            pub fn stampOf(self: *Set, class: Class, index: usize) *Stamp {
                return switch (class) {
                    .routine => &self.routines[index].stamp,
                    .trigger => &self.triggers[index].stamp,
                    .rule => &self.rules[index].stamp,
                    .cast => &self.casts[index].stamp,
                };
            }

            pub fn liveOf(self: *Set, class: Class, index: usize) *bool {
                return switch (class) {
                    .routine => &self.routines[index].live,
                    .trigger => &self.triggers[index].live,
                    .rule => &self.rules[index].live,
                    .cast => &self.casts[index].live,
                };
            }

            pub fn oidOf(self: *const Set, class: Class, index: usize) u32 {
                return switch (class) {
                    .routine => self.routines[index].oid,
                    .trigger => self.triggers[index].oid,
                    .rule => self.rules[index].oid,
                    .cast => self.casts[index].oid,
                };
            }

            /// Frees every slot whose deletion passed the horizon.
            pub fn reclaim(self: *Set, horizon: u64) bool {
                var freed = false;
                inline for (.{ "routines", "triggers", "rules", "casts" }) |field| {
                    const end = &@field(self, field ++ "_end");
                    const items = @field(self, field)[0..end.*];
                    for (items) |*item| {
                        if (item.live and item.stamp.xmax.epoch != 0 and item.stamp.xmax_csn != 0 and item.stamp.xmax_csn <= horizon) {
                            item.live = false;
                            freed = true;
                        }
                    }
                    while (end.* != 0 and !items[end.* - 1].live) end.* -= 1;
                }
                return freed;
            }

            /// Uncommitted object versions or marks (leak accounting).
            pub fn pending(self: *const Set) usize {
                var count: usize = 0;
                inline for (.{ "routines", "triggers", "rules", "casts" }) |field| {
                    for (@field(self, field)[0..@field(self, field ++ "_end")]) |*item| {
                        if (!item.live) continue;
                        if (item.stamp.xmin_csn == 0) count += 1;
                        if (item.stamp.xmax.epoch != 0 and item.stamp.xmax_csn == 0) count += 1;
                    }
                }
                return count;
            }
        };

        // ---- call matching (B11 wave 4) ------------------------------------

        /// One argument of a call: its name in named notation (else
        /// empty), its type and whether it is an untyped literal or NULL.
        pub const Supplied = struct { name: Name = .{}, ty: types.Type = .unknown, unknown: bool = false,
            /// A record's composite type OID (-1 anonymous; composite lane).
            typmod: i32 = -1,
            /// A domain value's domain (or domain array type) OID; 0 for
            /// others (B11 wave 6, domain-routines lane).
            nominal: u32 = 0,
            /// User base types this argument's type converts to by an
            /// implicit pg_cast entry (round 4, ddl lane); 0 ends the list.
            implicit_to: [4]u32 = @splat(0) };

        pub const default_slot: u8 = 0xff;
        pub const expanded_slot: u8 = 0xfe;

        /// How a call fills a routine's parameters: per parameter of the
        /// call view (callParam) the supplied argument, `default_slot` or
        /// `expanded_slot` (supplied[expand_from..] are the elements of the
        /// VARIADIC parameter); `exact` scores the type match.
        pub const Match = struct {
            slots: [config.routine_args]u8 = @splat(default_slot),
            count: usize = 0,
            expand_from: usize = 0,
            expanded: bool = false,
            exact: usize = 0,
            /// Every supplied argument has exactly its parameter's type
            /// (func_get_detail's exact match; domains count as themselves).
            identical: bool = false,
            /// A polymorphic parameter took an argument (round 2).
            polymorphic: bool = false,
        };

        pub const Param = struct { name: Name = .{}, oid: u32 = 0, typmod: i32 = -1, mode: u8 = 'i', default: bool = false, input: u8 = default_slot,
            /// The value type of a domain or enum parameter (B11 wave 6,
            /// domain-routines lane), set by resolveParams; null for others.
            value: ?routine_types.ValueType = null };

        /// Resolves the domain and enum parameters of `params` against the
        /// catalog objects `items` (matchCall needs their value types).
        pub fn resolveParams(params: []Param, items: anytype) void {
            for (params) |*param| {
                param.value = null;
                if (!userTypeOid(param.oid)) continue;
                const typed = routine_types.resolve(items, param.oid, param.typmod) orelse continue;
                if (typed.scalarUser() or types.userRangeType(typed.ty)) param.value = typed;
            }
        }

        /// The parameters a call fills: the inputs, or for CALL every
        /// IN, INOUT, VARIADIC and OUT parameter in declaration order (an
        /// OUT one takes a placeholder argument, as in PostgreSQL 14+).
        pub fn callParams(item: *const Routine, with_outputs: bool, out: *[config.routine_args]Param) usize {
            const first_default = item.arg_count - item.default_count;
            if (!with_outputs or item.param_count == 0) {
                for (0..item.arg_count) |index| out[index] = .{ .name = item.arg_names[index], .oid = item.arg_oids[index], .typmod = item.arg_typmods[index], .mode = item.arg_modes[index], .default = index >= first_default, .input = @intCast(index) };
                return item.arg_count;
            }
            var count: usize = 0;
            var input: usize = 0;
            var output: usize = 0;
            for (item.param_modes[0..item.param_count]) |mode| {
                switch (mode) {
                    'i', 'b', 'v' => {
                        out[count] = .{ .name = item.arg_names[input], .oid = item.arg_oids[input], .typmod = item.arg_typmods[input], .mode = mode, .default = input >= first_default, .input = @intCast(input) };
                        input += 1;
                        count += 1;
                        if (mode == 'b') output += 1;
                    },
                    'o' => {
                        out[count] = .{ .name = item.out_names[output], .oid = item.out_oids[output], .typmod = item.out_typmods[output], .mode = mode };
                        output += 1;
                        count += 1;
                    },
                    else => output += 1,
                }
            }
            return count;
        }

        /// PostgreSQL's argument matching (func_get_detail, simplified like
        /// the wave-3 resolution): positional arguments first, then named
        /// ones; a VARIADIC parameter takes the trailing positional
        /// arguments as elements unless the call says VARIADIC (named
        /// notation reaches it only with VARIADIC); unfilled parameters need
        /// DEFAULTs. An exact type counts 2, an untyped literal 1 for text;
        /// anything else needs an implicit cast. Null: not a candidate.
        pub fn matchCall(params: []const Param, supplied: []const Supplied, variadic_call: bool, out: *Match) bool {
            out.* = .{ .count = params.len };
            var positional: usize = 0;
            while (positional < supplied.len and supplied[positional].name.len == 0) positional += 1;
            const last = params.len -% 1;
            const variadic = params.len != 0 and params[last].mode == 'v';
            if (variadic_call and !variadic) return false;
            // Named notation reaches a variadic routine only with VARIADIC.
            if (variadic and !variadic_call and positional != supplied.len) return false;
            // Variadic expansion: positional arguments from the VARIADIC
            // parameter's position on (at least one) are its elements.
            const expand = variadic and !variadic_call and positional > last;
            if (expand and positional != supplied.len) return false;
            const direct = if (expand) last else positional;
            if (direct > params.len) return false;
            for (0..direct) |index| out.slots[index] = @intCast(index);
            if (expand) {
                out.slots[last] = expanded_slot;
                out.expand_from = last;
                out.expanded = true;
            }
            for (supplied[positional..], positional..) |arg, index| {
                if (arg.name.len == 0) return false;
                var found: ?usize = null;
                for (params, 0..) |param, position| {
                    if (param.name.len != 0 and types.same(param.name.slice(), arg.name.slice())) found = position;
                }
                const position = found orelse return false;
                if (out.slots[position] != default_slot) return false;
                if (params[position].mode == 'v' and !variadic_call) return false;
                out.slots[position] = @intCast(index);
            }
            for (params, 0..) |param, position| {
                if (out.slots[position] == default_slot and !param.default) return false;
            }
            // Types.
            out.identical = supplied.len != 0;
            // Polymorphic parameters (round 2, routines lane): their
            // arguments must agree (check_generic_type_consistency).
            var resolver: polymorphic.Resolver = .{};
            for (params, 0..) |param, position| {
                const slot = out.slots[position];
                if (slot == default_slot) continue;
                if (slot == expanded_slot or suppliedOid(supplied[slot]) != param.oid) out.identical = false;
                if (polymorphic.isPolymorphic(param.oid)) {
                    out.polymorphic = true;
                    if (slot == expanded_slot) {
                        const element: u32 = if (param.oid == polymorphic.anyarray) polymorphic.anyelement else if (param.oid == polymorphic.anycompatiblearray) polymorphic.anycompatible else return false;
                        for (supplied[out.expand_from..]) |arg| if (!resolver.add(element, polyArg(arg))) return false;
                    } else if (!resolver.add(param.oid, polyArg(supplied[slot]))) return false;
                    continue;
                }
                // A domain or enum parameter (domain-routines lane).
                if (param.value) |typed| {
                    if (slot == expanded_slot) {
                        // VARIADIC elements of an enum or domain array.
                        const element = types.elementType(typed.ty) orelse return false;
                        for (supplied[out.expand_from..]) |arg| if (!acceptsElement(arg, element, &typed, &out.exact)) return false;
                        continue;
                    }
                    if (!acceptsUser(supplied[slot], param.oid, &typed, &out.exact)) return false;
                    continue;
                }
                // A composite parameter (composite lane): the same type is
                // exact; an anonymous record or untyped literal may convert.
                if (userTypeOid(param.oid)) {
                    if (slot == expanded_slot) return false;
                    const arg = supplied[slot];
                    if (arg.unknown or arg.ty == .unknown) continue;
                    if (arg.ty != .record) return false;
                    if (arg.typmod == @as(i64, param.oid)) {
                        out.exact += 2;
                    } else if (arg.typmod > 0) {
                        // A typed table's row to its OF type (the binder
                        // lists it among the implicit targets).
                        for (arg.implicit_to) |target| {
                            if (target != 0 and target == param.oid) break;
                        } else return false;
                    }
                    continue;
                }
                // A reg type parameter (regclass, ...; round 15) takes an
                // OID value, as the type's binary-coercible oid casts.
                const declared = if (routine_types.regType(param.oid)) |reg| reg.ty else types.typeOfData(types.typeFromOid(param.oid) orelse return false);
                if (slot == expanded_slot) {
                    const element = types.elementType(declared) orelse return false;
                    for (supplied[out.expand_from..]) |arg| if (!accepts(arg, element, &out.exact)) return false;
                } else if (!accepts(supplied[slot], declared, &out.exact)) return false;
            }
            if (out.polymorphic and !resolver.consistent()) return false;
            return true;
        }

        /// A supplied argument as a polymorphic resolution input.
        pub fn polyArg(arg: Supplied) polymorphic.Arg {
            if (arg.unknown or arg.ty == .unknown) return .{};
            return polymorphic.known(arg.ty, arg.typmod);
        }

        /// An argument of exactly the candidate's types wins (PostgreSQL
        /// looks for one before func_select_candidate); then more exact
        /// matches win; at a tie PostgreSQL prefers a candidate that needs no
        /// variadic expansion (else the call is ambiguous).
        pub fn betterMatch(a: *const Match, b: *const Match) bool {
            if (a.identical != b.identical) return a.identical;
            return a.exact > b.exact or (a.exact == b.exact and !a.expanded and b.expanded);
        }

        /// The type OID a supplied argument has (0: an untyped literal).
        fn suppliedOid(arg: Supplied) u32 {
            if (arg.unknown or arg.ty == .unknown) return 0;
            if (arg.nominal != 0) return arg.nominal;
            if (arg.ty == .record) return types.recordTypeOid(arg.typmod);
            if (types.enumType(arg.ty)) return if (arg.typmod > 0) @as(u32, @intCast(arg.typmod)) + @intFromBool(arg.ty != .enum_value) else 0;
            if (types.userBaseType(arg.ty)) return if (arg.typmod > 0) types.userBaseOid(types.dataTypeOf(arg.ty), arg.typmod) else 0;
            return types.typeOid(types.dataTypeOf(arg.ty));
        }

        /// A VARIADIC element for an enum array (that enum: exact) or a
        /// domain array (its value type's element, implicitly).
        fn acceptsElement(arg: Supplied, element: types.Type, typed: *const routine_types.ValueType, exact: *usize) bool {
            if (arg.unknown or arg.ty == .unknown) return true;
            if (typed.kind == .enum_array) {
                if (arg.ty != .enum_value or arg.typmod != typed.typmod) return false;
                exact.* += 2;
                return true;
            }
            if (types.enumType(element) or element == .record) return arg.ty == element and arg.typmod == typed.typmod;
            return arg.ty == element or value_module.castable(arg.ty, element, .implicit);
        }

        /// A domain or enum parameter (B11 wave 6, domain-routines lane): an
        /// enum takes its own type (exact, as a domain over it reduced to
        /// its base type) and untyped literals; a domain takes itself, its
        /// base type and whatever converts to the base type implicitly, but
        /// never counts as an exact type (func_select_candidate reduces the
        /// input to its base type, not the candidate's domain).
        fn acceptsUser(arg: Supplied, oid: u32, typed: *const routine_types.ValueType, exact: *usize) bool {
            if (arg.unknown or arg.ty == .unknown) return true;
            if (arg.nominal == oid) return true;
            switch (typed.kind) {
                .enum_type, .enum_array, .composite_array => {
                    if (arg.ty != typed.ty or arg.typmod != typed.typmod) return false;
                    exact.* += 2;
                    return true;
                },
                // A base type takes itself, or a type with an implicit cast
                // to it (round 4, ddl lane).
                .base_type, .base_array => {
                    if (arg.ty == typed.ty and arg.typmod == typed.typmod) {
                        exact.* += 2;
                        return true;
                    }
                    for (arg.implicit_to) |target| if (target != 0 and target == oid) return true;
                    return false;
                },
                .domain, .domain_array => {
                    // A domain over an enum or composite type takes values
                    // of that type only.
                    if (types.enumType(typed.ty) or typed.ty == .record or types.recordArray(typed.ty))
                        return arg.ty == typed.ty and (arg.typmod == typed.typmod or (typed.ty == .record and arg.typmod <= 0));
                    if (arg.ty == typed.ty) return true;
                    return value_module.castable(arg.ty, typed.ty, .implicit);
                },
                // A user range or multirange type (or an array of one) takes
                // itself: its value type names the subtype, its typmod the
                // range type where the value knows it.
                .builtin => {
                    if (arg.ty != typed.ty or (arg.typmod > 0 and arg.typmod != typed.typmod)) return false;
                    exact.* += 2;
                    return true;
                },
                else => return false,
            }
        }

        fn accepts(arg: Supplied, to: types.Type, exact: *usize) bool {
            if (arg.unknown or arg.ty == .unknown) {
                if (to == .text) exact.* += 1;
                return true;
            }
            if (arg.ty == to) {
                exact.* += 2;
                return true;
            }
            return value_module.castable(arg.ty, to, .implicit);
        }

        pub fn sameArgs(a: []const u32, b: []const u32) bool {
            if (a.len != b.len) return false;
            for (a, b) |left, right| if (left != right) return false;
            return true;
        }

        // ---- change records ---------------------------------------------

        /// Bounded little-endian payload writer over a caller buffer.
        pub const Payload = struct {
            buffer: []u8,
            used: usize = 0,

            fn reserve(self: *Payload, count: usize) Error![]u8 {
                if (count > self.buffer.len - self.used) return error.TransactionLogCapacity;
                const out = self.buffer[self.used..][0..count];
                self.used += count;
                return out;
            }

            pub fn int(self: *Payload, comptime T: type, value: T) Error!void {
                const Bits = switch (T) {
                    u8 => u8,
                    u16 => u16,
                    u32, i32 => u32,
                    else => @compileError("unsupported routine payload integer"),
                };
                const bits: Bits = @bitCast(value);
                const out = try self.reserve(@sizeOf(T));
                for (0..@sizeOf(T)) |index| out[index] = @truncate(bits >> @intCast(index * 8));
            }

            pub fn bytes(self: *Payload, value: []const u8) Error!void {
                @memcpy(try self.reserve(value.len), value);
            }

            pub fn name(self: *Payload, value: []const u8) Error!void {
                try self.int(u8, @intCast(value.len));
                try self.bytes(value);
            }

            pub fn text(self: *Payload, value: []const u8) Error!void {
                try self.int(u16, @intCast(value.len));
                try self.bytes(value);
            }
        };

        pub fn encodeRoutine(out: *Payload, item: *const Routine) Error!void {
            try out.int(u32, item.oid);
            try out.int(u32, item.namespace);
            try out.name(item.name.slice());
            try out.int(u8, item.kind);
            try out.int(u8, item.language);
            try out.int(u8, item.volatility);
            try out.int(u8, @as(u8, @intFromBool(item.strict)) | (@as(u8, @intFromBool(item.leakproof)) << 1) | (item.sql_form << 2) | (item.parallel << 4) | (if (item.cost != 0) @as(u8, 64) else 0));
            // COST, when the definition gave one (bit 6).
            if (item.cost != 0) try out.int(u32, @bitCast(item.cost));
            try out.int(u8, @intCast(item.arg_count));
            for (0..item.arg_count) |index| {
                try out.name(item.arg_names[index].slice());
                try out.int(u32, item.arg_oids[index]);
                try out.int(i32, item.arg_typmods[index]);
            }
            try out.int(u32, item.return_oid);
            try out.int(i32, item.return_typmod);
            try out.text(item.body.slice());
            // Older routine records end after the body and imply the bootstrap owner.
            if (item.owner != @import("catalog_objects.sig").bootstrap_role or item.acl.explicit) try out.int(u32, item.owner);
            if (item.acl.explicit) {
                const extended = item.acl.extended(item.owner);
                const flags = @as(u8, @intFromBool(item.acl.owner)) | (@as(u8, @intFromBool(item.acl.public)) << 1) |
                    (@as(u8, @intFromBool(item.acl.owner_option)) << 2) | (if (extended) @as(u8, 0x80) else 0);
                try out.int(u8, flags);
                try out.int(u8, item.acl.count);
                for (item.acl.roles(), 0..) |role, index| {
                    try out.int(u32, role);
                    if (extended) {
                        try out.int(u32, item.acl.grantor(index, item.owner));
                        try out.int(u8, @intFromBool(item.acl.options[index]));
                    }
                }
            }
        }

        /// Op 80: the extension, then the op-60 payload.
        pub fn encodeRoutineExtended(out: *Payload, item: *const Routine) Error!void {
            const length_at = out.used;
            try out.int(u16, 0);
            const start = out.used;
            try out.int(u8, 1);
            try out.int(u8, @as(u8, @intFromBool(item.retset)) | (@as(u8, @intFromBool(item.security_definer)) << 1) | (@as(u8, @intFromBool(item.rowtype)) << 2));
            try out.int(u8, @intCast(item.param_count));
            try out.bytes(item.param_modes[0..item.param_count]);
            for (0..item.out_count) |index| {
                if (item.out_inputs[index] != 0xff) continue;
                try out.name(item.out_names[index].slice());
                try out.int(u32, item.out_oids[index]);
                try out.int(i32, item.out_typmods[index]);
            }
            try out.int(u8, @intCast(item.default_count));
            try out.text(item.defaults[0..item.defaults_len]);
            try out.int(u8, @intCast(item.setting_count));
            try out.text(item.settings[0..item.settings_len]);
            const length = out.used - start;
            if (length > 0xffff) return error.TransactionLogCapacity;
            out.buffer[length_at] = @truncate(length);
            out.buffer[length_at + 1] = @truncate(length >> 8);
            try encodeRoutine(out, item);
        }

        /// Op 62 carries plain triggers only; catalog images refuse
        /// transition tables and constraint triggers (op 120).
        /// Op 121 (create_cast, B11 wave 5): oid u32, source type OID u32,
        /// target type OID u32, function OID u32 (0 unless method 'f'),
        /// context u8 ('e', 'a', 'i') and method u8 ('f', 'i', 'b').
        pub fn encodeCast(out: *Payload, item: *const Cast) Error!void {
            try out.int(u32, item.oid);
            try out.int(u32, item.source);
            try out.int(u32, item.target);
            try out.int(u32, item.function);
            try out.int(u8, item.context);
            try out.int(u8, item.method);
        }

        pub fn decodeCast(payload: []const u8, out: *Cast) Error!void {
            var reader = Reader{ .bytes = payload };
            out.* = .{};
            out.oid = try reader.int(u32);
            out.source = try reader.int(u32);
            out.target = try reader.int(u32);
            out.function = try reader.int(u32);
            out.context = try reader.int(u8);
            out.method = try reader.int(u8);
            if (!reader.finished()) return error.InvalidChangeRecord;
            if (out.context != 'e' and out.context != 'a' and out.context != 'i') return error.InvalidChangeRecord;
            if (out.method != 'f' and out.method != 'i' and out.method != 'b') return error.InvalidChangeRecord;
            if ((out.method == 'f') != (out.function != 0)) return error.InvalidChangeRecord;
            if (out.source == out.target or !knownType(out.source) or !knownType(out.target)) return error.InvalidChangeRecord;
            if (out.source == record_oid or out.target == record_oid or out.source == void_oid or out.target == void_oid) return error.InvalidChangeRecord;
        }

        pub fn encodeTrigger(out: *Payload, item: *const Trigger) Error!void {
            if (item.extended()) return error.UnsupportedStatement;
            try encodeTriggerFields(out, item);
        }

        /// Op 120 (B11 wave 5): the extension, then the op-62 payload.
        pub fn encodeTriggerExtended(out: *Payload, item: *const Trigger) Error!void {
            if (!item.extended()) return error.UnsupportedStatement;
            var flags: u8 = 0;
            if (item.old_table.len != 0) flags |= trigger_old_table;
            if (item.new_table.len != 0) flags |= trigger_new_table;
            if (item.constraint) flags |= trigger_constraint;
            if (item.deferrable) flags |= trigger_deferrable;
            if (item.initially_deferred) flags |= trigger_initially_deferred;
            flags |= enabledFlags(item.enabled);
            try out.int(u8, flags);
            if (item.old_table.len != 0) try out.name(item.old_table.slice());
            if (item.new_table.len != 0) try out.name(item.new_table.slice());
            if (item.constraint) {
                try out.int(u32, item.constraint_oid);
                try out.int(u32, item.constraint_relid);
            }
            try encodeTriggerFields(out, item);
        }

        fn encodeTriggerFields(out: *Payload, item: *const Trigger) Error!void {
            try out.int(u32, item.oid);
            try out.name(item.name.slice());
            try out.int(u32, item.table_oid);
            try out.int(u32, item.function_oid);
            // Bit 128: 16-bit UPDATE OF column numbers.
            var wide = item.column_count > 0xff;
            for (item.columns[0..item.column_count]) |column| wide = wide or column > 0xff;
            try out.int(u8, item.tgtype | (if (wide) trigger_wide_columns else 0));
            if (wide) try out.int(u16, @intCast(item.column_count)) else try out.int(u8, @intCast(item.column_count));
            for (item.columns[0..item.column_count]) |column| {
                if (wide) try out.int(u16, column) else try out.int(u8, @intCast(column));
            }
            try out.text(item.when.slice());
            try out.int(u8, @intCast(item.nargs));
            try out.text(item.args[0..item.args_len]);
        }

        /// Op 64 carries DO NOTHING rules only; a rule with actions is op 85
        /// (catalog images do not carry rule actions: they refuse them).
        pub fn encodeRule(out: *Payload, item: *const Rule) Error!void {
            if (item.action.len != 0) return error.UnsupportedStatement;
            try encodeRuleFields(out, item);
        }

        /// Op 85 (B11 wave 4): the op 64 payload, flags u8 (1 multiple),
        /// then the action text (u16 + bytes, at least one byte).
        pub fn encodeRuleAction(out: *Payload, item: *const Rule) Error!void {
            if (item.action.len == 0) return error.UnsupportedStatement;
            try encodeRuleFields(out, item);
            try out.int(u8, @intFromBool(item.multiple));
            try out.text(item.action.slice());
        }

        fn encodeRuleFields(out: *Payload, item: *const Rule) Error!void {
            try out.int(u32, item.oid);
            try out.name(item.name.slice());
            try out.int(u32, item.table_oid);
            try out.int(u8, item.event);
            const enabled: u8 = switch (item.enabled) {
                'D' => 1,
                'R' => 2,
                'A' => 3,
                else => 0,
            };
            try out.int(u8, @intFromBool(item.instead) | (enabled << 1));
            try out.text(item.where.slice());
        }

        fn readName(reader: *Reader, out: *Name) Error!void {
            const len = try reader.int(u8);
            const raw = try reader.take(len);
            if (raw.len == 0 or raw.len > config.name_bytes) return error.InvalidChangeRecord;
            for (raw) |byte| if (byte == 0) return error.InvalidChangeRecord;
            out.* = .{ .len = raw.len };
            @memcpy(out.bytes[0..raw.len], raw);
        }

        fn readText(reader: *Reader, out: []u8) Error!usize {
            const len = try reader.int(u16);
            if (len > out.len) return error.InvalidChangeRecord;
            @memcpy(out[0..len], try reader.take(len));
            return len;
        }

        /// A built-in type, or an allocated OID: a composite type (B11
        /// wave 5, composite lane) that replay checks against the catalog.
        /// "any" and internal: aggregate arguments only (round 2).
        fn pseudoAggregateType(oid: u32) bool {
            return oid == any_oid or oid == internal_oid;
        }

        /// LANGUAGE internal (and the regression helpers') routines may
        /// take or return cstring and take internal, as CREATE FUNCTION
        /// lets them (type I/O and support functions; round 16).
        fn nativeLanguage(language: u8) bool {
            return language == internal_language or (config.regress_helpers and language == regress_language);
        }

        fn nativePseudoType(oid: u32) bool {
            return oid == cstring_oid or oid == internal_oid;
        }

        fn knownType(oid: u32) bool {
            return types.typeFromOid(oid) != null or routine_types.regType(oid) != null or polymorphic.isPolymorphic(oid) or (oid >= 16384 and oid != 0xffffffff);
        }

        /// Whether `oid` names no built-in type (a composite type).
        pub fn userTypeOid(oid: u32) bool {
            return types.typeFromOid(oid) == null and ((oid >= 16384 and oid != 0xffffffff) or information_schema.domainTypeOid(oid));
        }

        /// Every user type a routine's signature names is live: a composite
        /// or row type, a domain or enum type or an array type of one (B11
        /// wave 6, domain-routines lane).
        fn compositeTypesLive(item: *const Routine, context: anytype) bool {
            for (item.arg_oids[0..item.arg_count]) |oid| if (userTypeOid(oid) and !context.userTypeLive(oid)) return false;
            for (item.out_oids[0..item.out_count]) |oid| if (userTypeOid(oid) and !context.userTypeLive(oid)) return false;
            if (userTypeOid(item.return_oid) and !context.userTypeLive(item.return_oid)) return false;
            return true;
        }

        /// Whether a live routine or cast of the overlay names composite
        /// type `oid`.
        /// Every live routine of the overlay names live user types (its
        /// inputs and result; B11 wave 6, domain-routines lane).
        pub fn overlayTypesLive(overlay: *const Overlay, context: anytype) bool {
            for (&overlay.objects) |*object| {
                if (!object.live or object.class != .routine) continue;
                if (userTypeOid(object.return_oid) and !context.userTypeLive(object.return_oid)) return false;
                for (object.arg_oids[0..object.arg_count]) |arg| if (userTypeOid(arg) and !context.userTypeLive(arg)) return false;
            }
            return true;
        }

        pub fn overlayUsesType(overlay: *const Overlay, oid: u32) bool {
            for (&overlay.objects) |*object| {
                if (!object.live or (object.class != .routine and object.class != .cast)) continue;
                if (object.return_oid == oid) return true;
                for (object.arg_oids[0..object.arg_count]) |arg| if (arg == oid) return true;
            }
            return false;
        }

        pub fn decodeRoutine(payload: []const u8, out: *Routine) Error!void {
            var reader = Reader{ .bytes = payload };
            out.* = .{};
            out.oid = try reader.int(u32);
            out.namespace = try reader.int(u32);
            try readName(&reader, &out.name);
            out.kind = try reader.int(u8);
            out.language = try reader.int(u8);
            out.volatility = try reader.int(u8);
            const strict = try reader.int(u8);
            if (strict & 64 != 0) {
                out.cost = @bitCast(try reader.int(u32));
                if (!(out.cost > 0)) return error.InvalidChangeRecord;
            }
            const count = try reader.int(u8);
            if ((out.kind != 'f' and out.kind != 'p' and out.kind != 'a') or (out.language > 1 and out.language != internal_language and out.language != aggregate_language and !(config.regress_helpers and out.language == regress_language)) or strict > 111 or (strict >> 4) & 3 == 3 or count > config.routine_args) return error.InvalidChangeRecord;
            // A user aggregate (round 2): kind 'a' with the aggregate body.
            if ((out.kind == 'a') != (out.language == aggregate_language)) return error.InvalidChangeRecord;
            if (out.volatility != 'i' and out.volatility != 's' and out.volatility != 'v') return error.InvalidChangeRecord;
            out.strict = strict & 1 != 0;
            out.leakproof = strict & 2 != 0;
            out.sql_form = (strict >> 2) & 3;
            out.parallel = (strict >> 4) & 3;
            out.arg_count = count;
            for (0..count) |index| {
                // Unnamed arguments (`f(INT)`) have an empty name.
                if (reader.position < payload.len and payload[reader.position] == 0) {
                    reader.position += 1;
                    out.arg_names[index] = .{};
                } else try readName(&reader, &out.arg_names[index]);
                out.arg_oids[index] = try reader.int(u32);
                out.arg_typmods[index] = try reader.int(i32);
                if (!knownType(out.arg_oids[index]) and !(out.kind == 'a' and pseudoAggregateType(out.arg_oids[index])) and
                    !(nativeLanguage(out.language) and nativePseudoType(out.arg_oids[index]))) return error.InvalidChangeRecord;
            }
            out.return_oid = try reader.int(u32);
            out.return_typmod = try reader.int(i32);
            // record needs the extension (several OUT parameters).
            if (out.return_oid != void_oid and out.return_oid != trigger_oid and out.return_oid != event_trigger_oid and out.return_oid != record_oid and !knownType(out.return_oid) and !(out.kind == 'a' and pseudoAggregateType(out.return_oid)) and
                !(nativeLanguage(out.language) and nativePseudoType(out.return_oid))) return error.InvalidChangeRecord;
            if (out.kind == 'p' and out.return_oid != void_oid and out.return_oid != record_oid) return error.InvalidChangeRecord;
            out.body.len = try readText(&reader, &out.body.bytes);
            // LANGUAGE internal (B11 wave 6): a known built-in symbol.
            if (out.language == internal_language and internalBody(out.body.slice()) == null) return error.InvalidChangeRecord;
            if (comptime config.regress_helpers) if (out.language == regress_language and !@import("regress_helpers.sig").native(out.body.slice())) return error.InvalidChangeRecord;
            if (out.kind == 'a') _ = aggregate_def.decode(out.body.slice()) catch return error.InvalidChangeRecord;
            if (!reader.finished()) {
                out.owner = try reader.int(u32);
                if (out.owner == 0) return error.InvalidChangeRecord;
            }
            if (!reader.finished()) {
                const flags = try reader.int(u8);
                const count_acl = try reader.int(u8);
                const extended = flags & 0x80 != 0;
                if (flags & ~@as(u8, 0x87) != 0 or count_acl > config.routine_acl_entries or
                    (flags & 4 != 0 and (!extended or flags & 1 == 0))) return error.InvalidChangeRecord;
                out.acl = .{ .explicit = true, .owner = flags & 1 != 0, .owner_option = flags & 4 != 0, .public = flags & 2 != 0 };
                for (0..count_acl) |_| {
                    const role = try reader.int(u32);
                    const grantor = if (extended) try reader.int(u32) else out.owner;
                    const option = if (extended) try reader.int(u8) else 0;
                    if (grantor == 0 or option > 1 or
                        (grantor == out.owner and (role == 0 or role == out.owner)) or
                        (option != 0 and (role == 0 or role == grantor))) return error.InvalidChangeRecord;
                    for (out.acl.roles(), 0..) |existing, index| {
                        if (role == existing and grantor == out.acl.grantor(index, out.owner)) return error.InvalidChangeRecord;
                    }
                    out.acl.grantees[out.acl.count] = role;
                    out.acl.grantors[out.acl.count] = if (grantor == out.owner) 0 else grantor;
                    out.acl.options[out.acl.count] = option != 0;
                    out.acl.count += 1;
                }
            }
            if (!reader.finished()) return error.InvalidChangeRecord;
        }

        /// Op 80: validates the extension against the base routine.
        pub fn decodeRoutineExtended(payload: []const u8, out: *Routine) Error!void {
            var reader = Reader{ .bytes = payload };
            const length = try reader.int(u16);
            const extension = try reader.take(length);
            try decodeRoutine(payload[reader.position..], out);
            var ext = Reader{ .bytes = extension };
            if (try ext.int(u8) != 1) return error.InvalidChangeRecord;
            const flags = try ext.int(u8);
            if (flags & ~@as(u8, 7) != 0) return error.InvalidChangeRecord;
            out.retset = flags & 1 != 0;
            out.security_definer = flags & 2 != 0;
            out.rowtype = flags & 4 != 0;
            if (out.rowtype and !out.retset) return error.InvalidChangeRecord;
            const count = try ext.int(u8);
            if (count > config.routine_args or (count != 0 and count < out.arg_count)) return error.InvalidChangeRecord;
            out.param_count = count;
            // Every mode first, then the OUT / TABLE parameters' types.
            const modes = try ext.take(count);
            var input: usize = 0;
            for (modes, 0..) |mode, index| {
                out.param_modes[index] = mode;
                switch (mode) {
                    'i', 'b', 'v' => {
                        if (input == out.arg_count) return error.InvalidChangeRecord;
                        out.arg_modes[input] = mode;
                        if (mode == 'b') {
                            if (out.out_count == out.out_names.len) return error.InvalidChangeRecord;
                            out.out_names[out.out_count] = out.arg_names[input];
                            out.out_oids[out.out_count] = out.arg_oids[input];
                            out.out_typmods[out.out_count] = out.arg_typmods[input];
                            out.out_inputs[out.out_count] = @intCast(input);
                            out.out_count += 1;
                        }
                        input += 1;
                    },
                    'o', 't' => {
                        if (out.out_count == out.out_names.len) return error.InvalidChangeRecord;
                        const name_len = try ext.int(u8);
                        const name = try ext.take(name_len);
                        if (name.len > config.name_bytes) return error.InvalidChangeRecord;
                        for (name) |byte| if (byte == 0) return error.InvalidChangeRecord;
                        out.out_names[out.out_count] = .{ .len = name.len };
                        @memcpy(out.out_names[out.out_count].bytes[0..name.len], name);
                        out.out_oids[out.out_count] = try ext.int(u32);
                        out.out_typmods[out.out_count] = try ext.int(i32);
                        if (!knownType(out.out_oids[out.out_count])) return error.InvalidChangeRecord;
                        out.out_inputs[out.out_count] = 0xff;
                        out.out_count += 1;
                    },
                    else => return error.InvalidChangeRecord,
                }
            }
            if (count != 0 and input != out.arg_count) return error.InvalidChangeRecord;
            // VARIADIC: only the last input, an array.
            for (out.arg_modes[0..out.arg_count], 0..) |mode, index| {
                if (mode != 'v') continue;
                if (index + 1 != out.arg_count) return error.InvalidChangeRecord;
                // A domain's or enum's array type (domain-routines lane):
                // validateOp checks it against the catalog.
                if (userTypeOid(out.arg_oids[index])) continue;
                const variadic_oid = out.arg_oids[index];
                if (variadic_oid == polymorphic.anyarray or variadic_oid == polymorphic.anycompatiblearray) continue;
                // VARIADIC "any" of an aggregate (round 2).
                if (out.kind == 'a' and variadic_oid == any_oid) continue;
                if (types.typeFromOid(variadic_oid) == null or types.elementData(types.typeFromOid(variadic_oid).?) == null) return error.InvalidChangeRecord;
            }
            for (out.param_modes[0..count]) |mode| if (mode == 't' and !out.retset) return error.InvalidChangeRecord;
            out.default_count = try ext.int(u8);
            out.defaults_len = try readText(&ext, &out.defaults);
            if (out.default_count > out.arg_count or (nulCount(out.defaults[0..out.defaults_len]) orelse return error.InvalidChangeRecord) != out.default_count) return error.InvalidChangeRecord;
            out.setting_count = try ext.int(u8);
            out.settings_len = try readText(&ext, &out.settings);
            if ((nulCount(out.settings[0..out.settings_len]) orelse return error.InvalidChangeRecord) != out.setting_count) return error.InvalidChangeRecord;
            for (0..out.setting_count) |index| {
                const entry = nulEntry(out.settings[0..out.settings_len], index);
                const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.InvalidChangeRecord;
                if (eq == 0) return error.InvalidChangeRecord;
            }
            if (!ext.finished()) return error.InvalidChangeRecord;
            // The result type follows the outputs (one: its type; more: record).
            if (out.kind == 'f' and out.out_count == 1 and out.return_oid != out.out_oids[0]) return error.InvalidChangeRecord;
            if (out.out_count > 1 and out.return_oid != record_oid) return error.InvalidChangeRecord;
            // A function's RETURNS record without OUT parameters takes its
            // row's shape from the call (a column definition list) or from
            // the record a PL/pgSQL body returns; one OUT parameter is its
            // own type.
            if (out.return_oid == record_oid and (if (out.kind == 'p') out.out_count == 0 else out.out_count == 1)) return error.InvalidChangeRecord;
            if (out.kind == 'p' and out.out_count == 0 and out.return_oid != void_oid) return error.InvalidChangeRecord;
            if (out.kind == 'p' and out.retset) return error.InvalidChangeRecord;
            if (!out.extended()) return error.InvalidChangeRecord;
        }

        pub fn decodeTrigger(payload: []const u8, out: *Trigger) Error!void {
            var reader = Reader{ .bytes = payload };
            out.* = .{};
            try decodeTriggerFields(&reader, out);
        }

        /// Op 120: every extension byte is validated against PostgreSQL's
        /// rules (transition tables only on AFTER triggers of one event
        /// without columns, OLD for DELETE / UPDATE, NEW for INSERT /
        /// UPDATE, different names; constraint triggers AFTER ROW,
        /// INITIALLY DEFERRED only when DEFERRABLE).
        pub fn decodeTriggerExtended(payload: []const u8, out: *Trigger) Error!void {
            var reader = Reader{ .bytes = payload };
            const flags = try reader.int(u8);
            if (flags == 0 or flags & ~@as(u8, 127) != 0) return error.InvalidChangeRecord;
            var old_table: Name = .{};
            var new_table: Name = .{};
            if (flags & trigger_old_table != 0) try readName(&reader, &old_table);
            if (flags & trigger_new_table != 0) try readName(&reader, &new_table);
            var constraint_oid: u32 = 0;
            var constraint_relid: u32 = 0;
            const constraint = flags & trigger_constraint != 0;
            if (constraint) {
                constraint_oid = try reader.int(u32);
                constraint_relid = try reader.int(u32);
                if (constraint_oid == 0) return error.InvalidChangeRecord;
            } else if (flags & (trigger_deferrable | trigger_initially_deferred) != 0) return error.InvalidChangeRecord;
            if (flags & trigger_initially_deferred != 0 and flags & trigger_deferrable == 0) return error.InvalidChangeRecord;
            out.* = .{};
            try decodeTriggerFields(&reader, out);
            out.old_table = old_table;
            out.new_table = new_table;
            out.constraint = constraint;
            out.deferrable = flags & trigger_deferrable != 0;
            out.initially_deferred = flags & trigger_initially_deferred != 0;
            out.constraint_oid = constraint_oid;
            out.constraint_relid = constraint_relid;
            out.enabled = switch (flags & trigger_enabled_mask) {
                0 => 'O',
                32 => 'D',
                64 => 'R',
                else => 'A',
            };
            if (!out.extended()) return error.InvalidChangeRecord;
            const kind = out.tgtype;
            const events = kind & (tg_insert | tg_delete | tg_update | tg_truncate);
            if (out.transitions()) {
                if (constraint or kind & (tg_before | tg_instead) != 0 or kind & tg_truncate != 0 or out.column_count != 0) return error.InvalidChangeRecord;
                if (events != tg_insert and events != tg_delete and events != tg_update) return error.InvalidChangeRecord;
                if (old_table.len != 0 and events == tg_insert) return error.InvalidChangeRecord;
                if (new_table.len != 0 and events == tg_delete) return error.InvalidChangeRecord;
                if (old_table.len != 0 and new_table.len != 0 and types.same(old_table.slice(), new_table.slice())) return error.InvalidChangeRecord;
            }
            if (constraint and (kind & (tg_before | tg_instead | tg_truncate) != 0 or kind & tg_row == 0)) return error.InvalidChangeRecord;
        }

        fn decodeTriggerFields(reader: *Reader, out: *Trigger) Error!void {
            out.oid = try reader.int(u32);
            try readName(reader, &out.name);
            out.table_oid = try reader.int(u32);
            out.function_oid = try reader.int(u32);
            const tgtype = try reader.int(u8);
            const wide = tgtype & trigger_wide_columns != 0;
            out.tgtype = tgtype & ~trigger_wide_columns;
            if (out.tgtype & (tg_insert | tg_delete | tg_update | tg_truncate) == 0) return error.InvalidChangeRecord;
            const count: u16 = if (wide) try reader.int(u16) else try reader.int(u8);
            if (count > config.columns) return error.InvalidChangeRecord;
            out.column_count = count;
            for (0..count) |index| {
                const column: u16 = if (wide) try reader.int(u16) else try reader.int(u8);
                if (column >= config.columns) return error.InvalidChangeRecord;
                out.columns[index] = @intCast(column);
            }
            out.when.len = try readText(reader, &out.when.bytes);
            out.nargs = try reader.int(u8);
            out.args_len = try readText(reader, &out.args);
            var terminators: usize = 0;
            for (out.args[0..out.args_len]) |byte| {
                if (byte == 0) terminators += 1;
            }
            if (terminators != out.nargs or (out.args_len != 0 and out.args[out.args_len - 1] != 0)) return error.InvalidChangeRecord;
            if (!reader.finished()) return error.InvalidChangeRecord;
        }

        pub fn decodeRule(payload: []const u8, out: *Rule) Error!void {
            var reader = Reader{ .bytes = payload };
            try decodeRuleFields(&reader, out);
            if (!reader.finished()) return error.InvalidChangeRecord;
        }

        pub fn decodeRuleAction(payload: []const u8, out: *Rule) Error!void {
            var reader = Reader{ .bytes = payload };
            try decodeRuleFields(&reader, out);
            const flags = try reader.int(u8);
            if (flags > 1) return error.InvalidChangeRecord;
            out.multiple = flags == 1;
            out.action.len = try readText(&reader, &out.action.bytes);
            if (out.action.len == 0) return error.InvalidChangeRecord;
            for (out.action.slice()) |byte| if (byte == 0) return error.InvalidChangeRecord;
            if (!reader.finished()) return error.InvalidChangeRecord;
        }

        fn decodeRuleFields(reader: *Reader, out: *Rule) Error!void {
            out.* = .{};
            out.oid = try reader.int(u32);
            try readName(reader, &out.name);
            out.table_oid = try reader.int(u32);
            out.event = try reader.int(u8);
            const instead = try reader.int(u8);
            if (out.event < '2' or out.event > '4' or instead > 7) return error.InvalidChangeRecord;
            out.instead = instead & 1 == 1;
            out.enabled = ("ODRA")[instead >> 1];
            out.where.len = try readText(reader, &out.where.bytes);
        }

        pub fn decodeOid(payload: []const u8) Error!u32 {
            var reader = Reader{ .bytes = payload };
            const oid = try reader.int(u32);
            if (!reader.finished()) return error.InvalidChangeRecord;
            return oid;
        }

        // ---- replay validation overlay ------------------------------------

        pub const object_capacity = config.routines + config.triggers + config.rules + config.casts;

        const VObject = struct {
            live: bool = false,
            class: Class = .routine,
            oid: u32 = 0,
            namespace: u32 = 0,
            owner: u32 = 0,
            acl: ExecuteAcl = .{},
            /// Trigger / rule table OID.
            table_oid: u32 = 0,
            /// Trigger function OID.
            function_oid: u32 = 0,
            kind: u8 = 'f',
            return_oid: u32 = 0,
            name: Name = .{},
            arg_count: usize = 0,
            arg_oids: [config.routine_args]u32 = @splat(0),
        };

        /// Caller-owned overlay of the committed objects while a record is
        /// validated (part of ChangeLog.Scratch).
        pub const Overlay = struct {
            objects: [object_capacity]VObject = @splat(.{}),
            counts: [4]usize = @splat(0),
        };

        fn capacityOf(class: Class) usize {
            return switch (class) {
                .routine => config.routines,
                .trigger => config.triggers,
                .rule => config.rules,
                .cast => config.casts,
            };
        }

        /// Loads the committed objects of `set` into the overlay.
        pub fn beginOverlay(overlay: *Overlay, set: *const Set) void {
            overlay.* = .{};
            var at: usize = 0;
            for (set.routines[0..set.routines_end]) |*item| {
                if (!item.live or !item.stamp.committedLive()) continue;
                overlay.objects[at] = .{ .live = true, .class = .routine, .oid = item.oid, .namespace = item.namespace, .owner = item.owner, .acl = item.acl, .kind = item.kind, .return_oid = item.return_oid, .name = item.name, .arg_count = item.arg_count, .arg_oids = item.arg_oids };
                overlay.counts[0] += 1;
                at += 1;
            }
            for (set.triggers[0..set.triggers_end]) |*item| {
                if (!item.live or !item.stamp.committedLive()) continue;
                overlay.objects[at] = .{ .live = true, .class = .trigger, .oid = item.oid, .table_oid = item.table_oid, .function_oid = item.function_oid, .name = item.name };
                overlay.counts[1] += 1;
                at += 1;
            }
            for (set.rules[0..set.rules_end]) |*item| {
                if (!item.live or !item.stamp.committedLive()) continue;
                overlay.objects[at] = .{ .live = true, .class = .rule, .oid = item.oid, .table_oid = item.table_oid, .name = item.name };
                overlay.counts[2] += 1;
                at += 1;
            }
            for (set.casts[0..set.casts_end]) |*item| {
                if (!item.live or !item.stamp.committedLive()) continue;
                overlay.objects[at] = castObject(item);
                overlay.counts[3] += 1;
                at += 1;
            }
        }

        /// A cast in the overlay: its source and target as the first two
        /// argument OIDs, its function as `function_oid`.
        fn castObject(item: *const Cast) VObject {
            var object: VObject = .{ .live = true, .class = .cast, .oid = item.oid, .function_oid = item.function, .arg_count = 2 };
            object.arg_oids[0] = item.source;
            object.arg_oids[1] = item.target;
            return object;
        }

        /// A routine of the overlay lives in this namespace (DROP SCHEMA
        /// records follow the drops of its routines).
        pub fn overlayNamespaceUsed(overlay: *const Overlay, namespace: u32) bool {
            for (&overlay.objects) |*object| if (object.live and object.class == .routine and object.namespace == namespace) return true;
            return false;
        }

        pub fn overlayHas(overlay: *const Overlay, oid: u32) bool {
            for (&overlay.objects) |*object| if (object.live and object.oid == oid) return true;
            return false;
        }

        fn overlayFind(overlay: *Overlay, class: Class, oid: u32) ?*VObject {
            for (&overlay.objects) |*object| if (object.live and object.class == class and object.oid == oid) return object;
            return null;
        }

        fn overlayAdd(overlay: *Overlay, object: VObject) Error!void {
            const class_index = @intFromEnum(object.class);
            if (overlay.counts[class_index] >= capacityOf(object.class)) return error.ChangeRecordConflict;
            for (&overlay.objects) |*slot| if (!slot.live) {
                slot.* = object;
                overlay.counts[class_index] += 1;
                return;
            };
            return error.ChangeRecordConflict;
        }

        /// Validates one object op against the overlay. `oidTaken(oid)`
        /// reports OIDs that tables, indexes, sequences or schemas hold and
        /// `tableLive(oid)` whether a relation exists at this point of the
        /// record. Returns the created OID (the caller keeps the maximum).
        pub fn validateOp(overlay: *Overlay, tag: u8, payload: []const u8, context: anytype) Error!?u32 {
            switch (tag) {
                @intFromEnum(Op.create_routine), create_routine_extended => {
                    var item: Routine = undefined;
                    if (tag == create_routine_extended) try decodeRoutineExtended(payload, &item) else try decodeRoutine(payload, &item);
                    if (item.oid < 16384 or item.oid == 0xffffffff or overlayHas(overlay, item.oid) or context.oidTaken(item.oid)) return error.ChangeRecordConflict;
                    if (!context.namespaceKnown(item.namespace)) return error.ChangeRecordConflict;
                    if (!compositeTypesLive(&item, context)) return error.ChangeRecordConflict;
                    // A VARIADIC user type is a live domain or enum array type.
                    if (item.variadic() and userTypeOid(item.arg_oids[item.arg_count - 1]) and !context.userArrayTypeLive(item.arg_oids[item.arg_count - 1])) return error.ChangeRecordConflict;
                    for (&overlay.objects) |*object| {
                        if (object.live and object.class == .routine and object.namespace == item.namespace and types.same(object.name.slice(), item.name.slice()) and
                            sameArgs(object.arg_oids[0..object.arg_count], item.args())) return error.ChangeRecordConflict;
                    }
                    try overlayAdd(overlay, .{ .live = true, .class = .routine, .oid = item.oid, .namespace = item.namespace, .owner = item.owner, .acl = item.acl, .kind = item.kind, .return_oid = item.return_oid, .name = item.name, .arg_count = item.arg_count, .arg_oids = item.arg_oids });
                    return item.oid;
                },
                @intFromEnum(Op.create_trigger), create_trigger_extended => {
                    var item: Trigger = undefined;
                    if (tag == create_trigger_extended) try decodeTriggerExtended(payload, &item) else try decodeTrigger(payload, &item);
                    if (item.oid < 16384 or item.oid == 0xffffffff or overlayHas(overlay, item.oid) or context.oidTaken(item.oid)) return error.ChangeRecordConflict;
                    if (!context.tableLive(item.table_oid)) return error.ChangeRecordConflict;
                    if (item.constraint) {
                        if (item.constraint_oid < 16384 or item.constraint_oid == 0xffffffff or item.constraint_oid == item.oid or overlayHas(overlay, item.constraint_oid) or context.oidTaken(item.constraint_oid)) return error.ChangeRecordConflict;
                        if (item.constraint_relid != 0 and !context.tableLive(item.constraint_relid)) return error.ChangeRecordConflict;
                    }
                    // suppress_redundant_updates_trigger is built in (round 14).
                    if (!builtinTrigger(item.function_oid)) {
                        const function = overlayFind(overlay, .routine, item.function_oid) orelse return error.ChangeRecordConflict;
                        if (function.return_oid != trigger_oid or function.arg_count != 0) return error.ChangeRecordConflict;
                    }
                    for (&overlay.objects) |*object| {
                        if (object.live and object.class == .trigger and object.table_oid == item.table_oid and types.same(object.name.slice(), item.name.slice())) return error.ChangeRecordConflict;
                    }
                    try overlayAdd(overlay, .{ .live = true, .class = .trigger, .oid = item.oid, .table_oid = item.table_oid, .function_oid = item.function_oid, .name = item.name });
                    return @max(item.oid, item.constraint_oid);
                },
                @intFromEnum(Op.create_rule), @intFromEnum(Op.create_rule_action) => {
                    var item: Rule = undefined;
                    if (tag == @intFromEnum(Op.create_rule)) try decodeRule(payload, &item) else try decodeRuleAction(payload, &item);
                    if (item.oid < 16384 or item.oid == 0xffffffff or overlayHas(overlay, item.oid) or context.oidTaken(item.oid)) return error.ChangeRecordConflict;
                    if (!context.tableLive(item.table_oid)) return error.ChangeRecordConflict;
                    for (&overlay.objects) |*object| {
                        if (object.live and object.class == .rule and object.table_oid == item.table_oid and types.same(object.name.slice(), item.name.slice())) return error.ChangeRecordConflict;
                    }
                    try overlayAdd(overlay, .{ .live = true, .class = .rule, .oid = item.oid, .table_oid = item.table_oid, .name = item.name });
                    return item.oid;
                },
                create_cast_op => {
                    var item: Cast = undefined;
                    try decodeCast(payload, &item);
                    if (item.oid < 16384 or item.oid == 0xffffffff or overlayHas(overlay, item.oid) or context.oidTaken(item.oid)) return error.ChangeRecordConflict;
                    // Domains and enums too (a cast of a domain is kept,
                    // though never applied; round 16, security lane).
                    for ([_]u32{ item.source, item.target }) |oid| if (userTypeOid(oid) and !context.userTypeLive(oid)) return error.ChangeRecordConflict;
                    if (item.method == 'f') {
                        const function = overlayFind(overlay, .routine, item.function) orelse return error.ChangeRecordConflict;
                        if (function.kind != 'f' or function.arg_count < 1 or function.arg_count > 3) return error.ChangeRecordConflict;
                        // A user type may reach the function's own types
                        // through a domain or binary coercion (CreateCast
                        // checked it on the primary).
                        if (function.arg_oids[0] != item.source and !userTypeOid(item.source)) return error.ChangeRecordConflict;
                        if (function.return_oid != item.target and !userTypeOid(item.target) and !userTypeOid(function.return_oid)) return error.ChangeRecordConflict;
                    }
                    for (&overlay.objects) |*object| {
                        if (object.live and object.class == .cast and object.arg_oids[0] == item.source and object.arg_oids[1] == item.target) return error.ChangeRecordConflict;
                    }
                    try overlayAdd(overlay, castObject(&item));
                    return item.oid;
                },
                @intFromEnum(Op.drop_routine), @intFromEnum(Op.drop_trigger), @intFromEnum(Op.drop_rule), drop_cast_op => {
                    const class: Class = switch (tag) {
                        @intFromEnum(Op.drop_routine) => .routine,
                        @intFromEnum(Op.drop_trigger) => .trigger,
                        drop_cast_op => .cast,
                        else => .rule,
                    };
                    const oid = try decodeOid(payload);
                    const object = overlayFind(overlay, class, oid) orelse {
                        // Up to 0.5.0, DROP SCHEMA ... CASCADE logged a trigger's
                        // drop twice in one record: with its function's drop
                        // and with its table's.
                        for (&overlay.objects) |*item| if (!item.live and item.class == class and item.oid == oid) return null;
                        return error.ChangeRecordConflict;
                    };
                    object.live = false;
                    overlay.counts[@intFromEnum(class)] -= 1;
                    return null;
                },
                else => return error.UnsupportedLogVersion,
            }
        }

        /// ACL changes and routine replacement retain the OID with a
        /// drop/create pair. Check dependencies on the final record state.
        pub fn finishOverlay(overlay: *Overlay, roles: anytype) Error!void {
            for (&overlay.objects) |*object| {
                if (!object.live) continue;
                switch (object.class) {
                    .routine => {
                        if (!roles.roleExists(object.owner)) return error.ChangeRecordConflict;
                        for (object.acl.roles(), 0..) |role, index| {
                            if ((role != 0 and !roles.roleExists(role)) or !roles.roleExists(object.acl.grantor(index, object.owner))) return error.ChangeRecordConflict;
                        }
                        var edges: [@as(usize, config.routine_acl_entries) + 2]privilege_graph.Edge = undefined;
                        var support: [edges.len]privilege_graph.Graph.State = undefined;
                        const graph = object.acl.graph(object.owner, &edges);
                        graph.support(&support, null);
                        for (graph.edges[0..graph.len], support[0..graph.len]) |edge, state| {
                            if (edge.flags & ~state.available != 0) return error.ChangeRecordConflict;
                        }
                    },
                    .cast => if (object.function_oid != 0) {
                        _ = overlayFind(overlay, .routine, object.function_oid) orelse return error.ChangeRecordConflict;
                    },
                    .trigger => if (!builtinTrigger(object.function_oid)) {
                        const function = overlayFind(overlay, .routine, object.function_oid) orelse return error.ChangeRecordConflict;
                        if (function.return_oid != trigger_oid or function.arg_count != 0 or function.kind != 'f') return error.ChangeRecordConflict;
                    },
                    .rule => {},
                }
            }
        }

        /// A table dropped by the record takes its triggers and rules along
        /// (replay mirrors the primary's cascade).
        pub fn overlayDropTable(overlay: *Overlay, table_oid: u32) void {
            for (&overlay.objects) |*object| {
                if (!object.live or object.class == .routine or object.table_oid != table_oid) continue;
                object.live = false;
                overlay.counts[@intFromEnum(object.class)] -= 1;
            }
        }
    };
}
