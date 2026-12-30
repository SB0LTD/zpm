//! Catalog objects (conformance lane B11, wave 3): roles and role
//! membership, table privileges, row-level security, object comments,
//! foreign-data wrappers, foreign servers, publications and the built-in
//! extension row.
//!
//! Every object is one MVCC version in a fixed store (Config.catalog_objects
//! entries, 54000 TableCapacity beyond): created by a transaction (xmin),
//! deleted by one (xmax), visible under the same snapshot rules as table rows
//! (storage.sig), so the statements below are transactional. A change (ALTER
//! ROLE, GRANT on an existing grantee, COMMENT over a comment) deletes the
//! old version and creates a new one. Text payloads (comment text, policy
//! USING / WITH CHECK) live inline (Config.object_text_bytes, TextCapacity
//! beyond); policies name at most Config.policy_roles roles.
//!
//! Durability: change-record op 70 object_create carries a whole version and
//! op 71 object_drop the key of the version it deletes (layout below). The
//! table definition format is unchanged: owners, RLS flags and grants of a
//! table are `relation` / `acl` objects keyed by the table OID, and a DROP
//! TABLE drops them in the same record.
//!
//! Enums support catalog CREATE/DROP, pg_type and pg_enum, and standalone
//! literal casts with nominal result metadata. A type, its generated array
//! and all ordered labels have one MVCC lifetime and contiguous OID range.
//! ALTER TYPE, general enum expressions and enum storage require separate
//! type-system support. Composite CREATE/DROP publishes a catalog relation
//! and typed attributes. A standalone flat ROW literal can be cast to a
//! composite with supported built-in field types.
//! Field descriptors and enum labels share Config.object_text_bytes with
//! the generated array name, in their respective object kind. Composite
//! storage, nested expressions and typed tables require further support.
//!
//!   70 object_create kind u8, oid u32, target u32, grantee u32, sub i32,
//!                    owner u32, flags u32, grant_flags u32, name (len u8 +
//!                    bytes, may be empty), role_count u8 + role OIDs u32,
//!                    text_len u16 + bytes, split u16 (<= text_len)
//!                    domain only: version u8, base u8, not_null u8,
//!                    comparison u8, signed CHECK bound i64
//!                    enum only: version u8, label_count u16
//!                    (text is array name then length-prefixed labels)
//!                    composite only: version u8, field_count u16
//!                    (text is array name then fields: name len u8 + bytes,
//!                    built-in type OID u32, typmod i32)
//!   71 object_drop   kind u8, oid u32, target u32, grantee u32, sub i32
//!
//! Kinds and keys: 1 role (oid), 2 member (target role, grantee member),
//! 3 acl (target table, grantee role or 0 PUBLIC), 4 relation (target
//! table), 5 policy (oid), 6 comment (grantee classoid, target object, sub
//! column), 7 fdw (oid), 8 server (oid), 9 publication (oid), 10 domain
//! (oid, namespace), 11 enum (oid, namespace), 12 composite (oid, namespace).
//! Types append a versioned payload.
//!
//! Roles are SQL-level: the bootstrap superuser (OID 10, `ramsql`) is the
//! role every wire session runs as (RAMSQL authenticates one SCRAM user and
//! maps it to this role). CREATE ROLE makes roles that own nothing at first,
//! carry privileges and policies and can be entered with SET ROLE. A role
//! may hold a password (a SCRAM-SHA-256 secret or a legacy md5 hash) and a
//! VALID UNTIL time in its text; the embedder authenticates against them
//! through the database's roleLogin API.
const types = @import("types.sig");
const row_types = @import("row_types.sig");
const information_schema = @import("information_schema.sig");
const row_versions = @import("row_versions.sig");
const storage = @import("storage.sig");
const lexer = @import("lexer.sig");
const role_defaults = @import("role_defaults.sig");
const role_password = @import("role_password.sig");
const std = @import("std");
const collation_module = @import("collation.sig");
const event_trigger = @import("event_trigger.sig");
const Error = types.Error;

pub const bootstrap_role: u32 = 10;
pub const bootstrap_name = "ramsql";
/// The PUBLIC pseudo-role in grants and policy role lists.
pub const public_role: u32 = 0;
pub const first_oid: u32 = 16384;

/// pg_description.classoid values (catalog relation OIDs).
pub const class_relation: u32 = 1259;
pub const class_namespace: u32 = 2615;
pub const class_authid: u32 = 1260;
pub const class_fdw: u32 = 2328;
pub const class_server: u32 = 1417;
pub const class_publication: u32 = 6104;
pub const class_policy: u32 = 3256;
pub const class_large_object: u32 = 2613;
/// pg_collation (B11 wave 6: comments on collations).
pub const class_collation: u32 = 3456;
/// pg_rewrite (COMMENT ON RULE).
pub const class_rewrite: u32 = 2618;
/// pg_event_trigger (COMMENT ON EVENT TRIGGER).
pub const class_event_trigger: u32 = event_trigger.class_oid;
/// pg_proc and pg_trigger (COMMENT ON FUNCTION / TRIGGER, round 2).
pub const class_proc: u32 = 1255;
pub const class_trigger: u32 = 2620;
/// pg_operator (round 2, routines lane: user operators).
pub const class_operator: u32 = 2617;
/// pg_statistic_ext (COMMENT ON STATISTICS).
pub const class_statistics: u32 = 3381;
/// pg_constraint and pg_type (COMMENT ON CONSTRAINT / TYPE, round 3 ddl).
pub const class_constraint: u32 = 2606;
pub const class_type: u32 = 1247;
/// pg_subscription and pg_transform (round 21, security lane).
pub const class_subscription: u32 = 6100;
pub const class_transform: u32 = 3576;
pub const large_object_privileges = priv_select | priv_update;
/// The owner has implicit SELECT and UPDATE until an ACL is materialized.
pub const large_object_explicit_acl: u32 = 1 << 31;
/// Stored in grant_flags for an automatically generated large-object OID.
pub const large_object_generated_oid: u32 = 1;
pub const priv_execute: u32 = 1 << 7;

/// Built-in routines whose default ACL excludes PUBLIC.
pub fn restrictedRoutine(oid: u32) bool {
    return oid == 764 or oid == 765 or oid == 767 or monitorRoutine(oid) or readFileRoutine(oid) or serverRoutine(oid);
}

/// The integer types' cast functions (pg_proc: int8(integer) and its
/// like), whose EXECUTE privilege REVOKE can take from PUBLIC: PostgreSQL
/// checks it where a cast runs one (ExecInitFunc).
pub const CastRoutine = struct { oid: u32, from: u32, to: u32, name: []const u8 };
pub const cast_routines = [_]CastRoutine{
    .{ .oid = 481, .from = 23, .to = 20, .name = "int8" },
    .{ .oid = 754, .from = 21, .to = 20, .name = "int8" },
    .{ .oid = 483, .from = 701, .to = 20, .name = "int8" },
    .{ .oid = 653, .from = 700, .to = 20, .name = "int8" },
    .{ .oid = 1779, .from = 1700, .to = 20, .name = "int8" },
    .{ .oid = 480, .from = 20, .to = 23, .name = "int4" },
    .{ .oid = 313, .from = 21, .to = 23, .name = "int4" },
    .{ .oid = 317, .from = 701, .to = 23, .name = "int4" },
    .{ .oid = 319, .from = 700, .to = 23, .name = "int4" },
    .{ .oid = 1744, .from = 1700, .to = 23, .name = "int4" },
    .{ .oid = 714, .from = 20, .to = 21, .name = "int2" },
    .{ .oid = 314, .from = 23, .to = 21, .name = "int2" },
    .{ .oid = 237, .from = 701, .to = 21, .name = "int2" },
    .{ .oid = 238, .from = 700, .to = 21, .name = "int2" },
    .{ .oid = 1783, .from = 1700, .to = 21, .name = "int2" },
};

pub fn castRoutine(oid: u32) bool {
    for (&cast_routines) |*entry| if (entry.oid == oid) return true;
    return false;
}

/// pg_read_file and pg_read_binary_file, each signature (round 19, types
/// lane): REVOKE ... FROM public only (system_functions.sql).
pub fn readFileRoutine(oid: u32) bool {
    return switch (oid) {
        2624, 3293, 3826, 6208, 3827, 3295, 3828, 6209 => true,
        else => false,
    };
}

/// pg_ls_dir, pg_stat_file, pg_log_backend_memory_contexts and
/// pg_replication_origin_create / _drop / _oid: REVOKE ... FROM public
/// only (round 22, internals lane).
pub fn serverRoutine(oid: u32) bool {
    return switch (oid) {
        2625, 3297, 2623, 3307, 4543, 6003, 6004, 6005 => true,
        else => false,
    };
}

/// Restricted built-ins initdb also grants EXECUTE on to pg_monitor
/// (system_functions.sql; round 19, types lane): pg_current_logfile()
/// and (text), pg_ls_waldir, pg_ls_logdir, pg_ls_tmpdir,
/// pg_ls_archive_statusdir, pg_ls_summariesdir,
/// pg_ls_logicalsnapdir, pg_ls_logicalmapdir and pg_ls_replslotdir.
pub fn monitorRoutine(oid: u32) bool {
    return switch (oid) {
        3800, 3801, 3353, 3354, 5029, 5030, 5031, 6400, 6270, 6271, 6272 => true,
        else => false,
    };
}

/// The plpgsql row of pg_extension (installed in every PostgreSQL
/// database). PostgreSQL assigns its OID at initdb; ZPM fixes it.
pub const plpgsql_extension_oid: u32 = 13001;

pub const Kind = enum(u8) { role = 1, member = 2, acl = 3, relation = 4, policy = 5, comment = 6, fdw = 7, server = 8, publication = 9, domain = 10, enum_type = 11, composite_type = 12, statistics = 13, publication_table = 14, publication_schema = 15, schema_acl = 16, schema_acl_state = 17, schema_owner = 18, role_settings = 19, large_object = 20, large_object_acl = 21, large_object_default_acl = 22, builtin_routine_acl = 23, routine_default_acl = 24,
    // Privileges lane (B11 wave 5): kinds 100-104 match the lane's reserved
    // change-log range so concurrent lanes never collide on a kind number.
    /// Column grants of one (table, grantee, grantor): text byte c holds
    /// column c's privileges (low nibble) and grant options (high nibble).
    column_acl = 100,
    /// USAGE grants on a domain, enum or composite type.
    type_acl = 101,
    /// USAGE / SELECT / UPDATE grants on a sequence.
    sequence_acl = 102,
    // Privileges lane (B11 wave 6).
    /// CREATE / TEMPORARY / CONNECT grants on the current database
    /// (target `database_target`; pg_database.datacl).
    database_acl = 103,
    /// ALTER DEFAULT PRIVILEGES on tables, sequences, types and schemas
    /// (pg_default_acl): see `default_objtypes`.
    default_acl = 104,
    // Domains lane (B11 wave 6): kinds 106-110 match the lane's change-log
    // range.
    /// A domain's CHECK or NOT NULL constraint (pg_constraint contypid):
    /// `oid` the constraint OID, `target` the domain, `name` its name,
    /// `flags` domain_constraint_* bits, text the CHECK expression (empty
    /// for NOT NULL).
    domain_constraint = 106,
    // Collations lane (B11 wave 6): kind 111 matches the lane's op range.
    /// A user collation (pg_collation row): oid, namespace (`target`),
    /// owner, name, flags and locale segments (collation.sig).
    collation = 111,
    // Functions lane (B11 wave 7): kind 107 matches the lane's range.
    /// An installed extension (pg_extension row): oid, schema (`target`),
    /// owner, name (the extension's), `flags` its version ordinal.
    extension = 107,
    // Range types lane: CREATE TYPE ... AS RANGE. A range type (name, its
    // array name, then the RangeInfo payload) and the multirange type it
    // makes (name, its array name, then the range type's OID); each takes
    // two OIDs, the multirange right after its range.
    range_type = 112,
    multirange_type = 113,
    // DDL-objects lane: schema objects with a name, a namespace (`target`)
    // and an owner. opfamily / opclass keep their access method in
    // `grantee` (an opclass its family in `sub` and input type in
    // `flags`); a text search dictionary its template, a configuration
    // its parser in `grantee`; a parser / template its method OIDs in
    // text; a conversion its encodings in `flags` / `sub` and function in
    // text; a language has no namespace. grant_flags bit 0: an opclass's
    // DEFAULT, a conversion's DEFAULT, a language's TRUSTED.
    opfamily = 114,
    opclass = 115,
    ts_parser = 116,
    ts_template = 117,
    ts_dict = 118,
    ts_config = 119,
    conversion = 120,
    language = 121,
    /// Event triggers: name, owner, the function in `grantee`, the event
    /// and evtenabled in `flags` (event_trigger.packFlags) and the WHEN
    /// TAG IN list in text (upper case, comma separated).
    event_trigger = 122,
    /// A user operator (pg_operator row; round 2, routines lane): name,
    /// namespace (`target`), owner, left type (`grantee`, 0 prefix),
    /// right type (`sub`), result type (`flags`, 0 for a shell),
    /// grant_flags bit 0 oprcanmerge, bit 1 oprcanhash, and text the
    /// OperatorInfo OIDs.
    operator = 130,
    /// Members of a user operator family (pg_amop / pg_amproc; round 2,
    /// routines lane): family (`target`), left type (`grantee`), right
    /// type (`sub`), strategy / support number (`flags`); an operator's
    /// grant_flags bit 0 FOR ORDER BY, text its operator and sort family
    /// OIDs, a function's text its OID.
    amop = 131,
    amproc = 132,
    /// A user base type (CREATE TYPE name [(INPUT = ..., OUTPUT = ...)];
    /// round 4, ddl lane): name, namespace (`target`), owner, `flags`
    /// base_type_defined once the full definition replaced the shell; text
    /// the array name, then the BaseInfo payload (base_info_bytes and the
    /// DEFAULT text). Takes two OIDs: the type and its array type.
    base_type = 133,
    // Catalog lane (round 6): kinds 140-149.
    /// A user mapping (pg_user_mapping row): oid, server (`target`), user
    /// (`grantee`, 0 PUBLIC), umoptions in text (`name=value` entries).
    user_mapping = 140,
    // DDL lane (round 7): kind 150.
    /// A partition's index attached to its partitioned table's index
    /// (pg_inherits for indexes, IndexSetParentIndex): `target` the
    /// partition's index, `grantee` the parent index. No OID of its own.
    index_inherits = 150,
    // DDL lane (round 18): kind 151.
    /// A foreign key's pg_constraint row for one partition of the
    /// partitioned table it references (addFkRecurseReferenced /
    /// CloneFkReferenced): oid, name, the referencing table (`target`,
    /// conrelid), the partition (`grantee`, confrelid) and the clone one
    /// level up or the foreign key itself (`sub`, conparentid). The rest
    /// of the row is the foreign key's.
    fk_clone = 151,
    // Near lane (round 11): kind 160.
    /// A tablespace (pg_tablespace row): oid, name, owner, spcoptions in
    /// text (`name=value` entries). Only in-place tablespaces: a RAM
    /// database keeps no relation files, so placement changes nothing.
    tablespace = 160,
    /// A database's attributes once CREATE DATABASE's options or ALTER
    /// DATABASE changed them (pg_database): its OID, owner, name (empty: as
    /// created), datistemplate / datallowconn, datconnlimit and, in
    /// `grantee`, dattablespace. `sub` is 1 in the database's own store.
    database = 183,
    /// The version of a cluster's shared objects this store holds, a
    /// little-endian u64 in text (Database.mirrorShared).
    shared_version = 184,
    /// A grant on another database of the cluster (its OID in target); its
    /// own store holds the same row as `.database_acl` of database_target.
    peer_database_acl = 185,
    // Near lane (round 14): kind 161.
    /// A user access method (pg_am row; CREATE ACCESS METHOD): oid, name,
    /// amtype ('t' table, 'i' index) in `flags`, the handler function in
    /// `grantee` (a built-in handler: heap_tableam_handler, bthandler ...).
    /// pg_am has no owner and no namespace.
    access_method = 161,
    // PL/pgSQL lane (round 21): kind 170.
    /// pg_trigger.tgenabled of triggers a table does not store itself:
    /// table (`target`), `grantee` the row trigger of a partitioned table
    /// above it whose clone this is, or 0 for the table's internal triggers
    /// (its foreign keys' checks and actions), tgenabled in `flags`. Absent:
    /// a clone fires as its parent's does, an internal trigger is 'O'.
    trigger_state = 170,
    // Composite versions lane (round 22): kind 171.
    /// The attribute history of a table's row type (row_versions.sig) in
    /// text, table in `target`: written by the first ALTER TABLE that adds,
    /// drops or retypes a column. Absent: every attribute has version 0.
    row_history = 171,
    // Security lane (round 21): kinds 162 to 164.
    /// A transform (pg_transform row; CREATE TRANSFORM): oid, trftype in
    /// `target`, trflang in `grantee`, the FROM SQL function in `sub` and
    /// the TO SQL function in `flags` (0: none). No name, no owner. The
    /// built-in languages pay no attention to transforms.
    transform = 162,
    /// A subscription (pg_subscription row): oid, name, owner, its options
    /// in `flags` (subscription_*); in text the connection string (up to
    /// `split`), then the slot name, synchronous_commit and the
    /// publications, each NUL-terminated. It never connects: only the
    /// `connect = false` form is accepted.
    subscription = 163,
    /// pg_proc.protrftypes of a routine (CREATE FUNCTION ... TRANSFORM FOR
    /// TYPE): the routine in `target`, the type OIDs in text (4 bytes each).
    routine_transform = 164,
    // Internals lane (round 22): kinds 180 to 182.
    /// What a table or index (`target`) keeps outside its own version.
    /// `grantee` 0: its pg_class.relfilenode in `flags`, once REINDEX (or
    /// another rewrite) gave it a file number of its own; `sub` 1 and 2:
    /// the one of the table's TOAST relation and of that relation's index.
    /// `grantee` n: pg_attribute.attstattarget of the index's column n, in
    /// `flags`. Absent: the OID, and the default target.
    /// `grantee` index_options: the index's reloptions, name=value texts
    /// each ended by a zero byte.
    relation_state = 180,
    /// CREATE / ALTER FUNCTION ... SUPPORT: the routine in `target`,
    /// prosupport in `grantee`.
    routine_support = 181,
    /// A replication origin (pg_replication_origin row): roident in
    /// `target`, roname in text.
    replication_origin = 182,
    // Catalogs lane (round 22): kinds 190 and 191.
    /// relpages and reltuples a superuser gave a system catalog: its OID
    /// in `target`, reltuples (float4 bits) in `flags`, relpages in
    /// `grant_flags`. A user relation's are activity.RelationSize.
    catalog_size = 190,
    /// A pg_depend row a superuser deleted: view `grantee`'s dependency on
    /// column number `sub` of relation `target`.
    depend_removed = 191,
    _ };

/// The relation_state `grantee` that holds an index's reloptions.
pub const index_options: u32 = 0x10000;

/// A relation_state object that holds a file number, taken from the OID
/// counter.
pub fn relationFile(kind: Kind, grantee: u32) bool {
    return kind == .relation_state and grantee == 0;
}

/// MAX_RONAME_LEN (replication/origin.h).
pub const origin_name_bytes = 512;

pub fn encodeMember(words: []const u32, out: []u8) usize {
    for (words, 0..) |word, index| std.mem.writeInt(u32, out[index * 4 ..][0..4], word, .little);
    return words.len * 4;
}

/// The operator class a pg_amop / pg_amproc row came with (CREATE
/// OPERATOR CLASS: its OID after the member's words), 0 for a family
/// member (ALTER OPERATOR FAMILY ... ADD).
pub fn memberClass(function: bool, bytes: []const u8) u32 {
    const words: usize = if (function) 1 else 2;
    if (bytes.len != (words + 1) * 4) return 0;
    return memberWord(bytes, words);
}

pub fn memberWord(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
}

/// pg_operator's function links of a user operator (Object text).
pub const OperatorInfo = struct { code: u32 = 0, commutator: u32 = 0, negator: u32 = 0, restrict: u32 = 0, join: u32 = 0 };
pub const operator_info_bytes: usize = 20;
pub const operator_merges: u32 = 1;
pub const operator_hashes: u32 = 2;

pub fn encodeOperatorInfo(info: OperatorInfo, out: *[operator_info_bytes]u8) void {
    const words = [_]u32{ info.code, info.commutator, info.negator, info.restrict, info.join };
    for (words, 0..) |word, index| std.mem.writeInt(u32, out[index * 4 ..][0..4], word, .little);
}

pub fn decodeOperatorInfo(bytes: []const u8) ?OperatorInfo {
    if (bytes.len != operator_info_bytes) return null;
    return .{
        .code = std.mem.readInt(u32, bytes[0..4], .little),
        .commutator = std.mem.readInt(u32, bytes[4..8], .little),
        .negator = std.mem.readInt(u32, bytes[8..12], .little),
        .restrict = std.mem.readInt(u32, bytes[12..16], .little),
        .join = std.mem.readInt(u32, bytes[16..20], .little),
    };
}

/// validOperatorName (pg_operator.c).
pub fn validOperatorName(name: []const u8) bool {
    if (name.len == 0 or name.len >= 64) return false;
    for (name) |byte| if (!lexer.operatorChar(byte)) return false;
    for (0..name.len -| 1) |index| {
        if ((name[index] == '/' and name[index + 1] == '*') or (name[index] == '-' and name[index + 1] == '-')) return false;
    }
    if (name.len > 1 and (name[name.len - 1] == '+' or name[name.len - 1] == '-')) {
        const special = for (name[0 .. name.len - 1]) |byte| {
            switch (byte) {
                '~', '!', '@', '#', '^', '&', '|', '`', '?', '%' => break true,
                else => {},
            }
        } else false;
        if (!special) return false;
    }
    return !(name.len == 2 and name[0] == '!' and name[1] == '=');
}

/// Kind numbers of the DDL-objects lane.
pub const first_ddl_kind: u8 = @intFromEnum(Kind.opfamily);
pub const last_ddl_kind: u8 = @intFromEnum(Kind.language);

pub fn ddlKind(kind: Kind) bool {
    const raw = @intFromEnum(kind);
    return raw >= first_ddl_kind and raw <= last_ddl_kind;
}

/// pg_class OIDs of the DDL-objects lane's catalogs (pg_description.classoid).
pub fn ddlClass(kind: Kind) u32 {
    return switch (kind) {
        .opfamily => 2753,
        .opclass => 2616,
        .ts_parser => 3601,
        .ts_template => 3764,
        .ts_dict => 3600,
        .ts_config => 3602,
        .conversion => 2607,
        .language => 2612,
        else => 0,
    };
}

/// The object type words of error messages ("must be owner of ...").
pub fn ddlNoun(kind: Kind) []const u8 {
    return switch (kind) {
        .opfamily => "operator family",
        .opclass => "operator class",
        .ts_parser => "text search parser",
        .ts_template => "text search template",
        .ts_dict => "text search dictionary",
        .ts_config => "text search configuration",
        .conversion => "conversion",
        .language => "language",
        .statistics => "statistics object",
        else => "object",
    };
}

/// Kind numbers of the domains lane (B11 wave 6).
pub const first_domain_kind: u8 = @intFromEnum(Kind.domain_constraint);
pub const last_domain_kind: u8 = @intFromEnum(Kind.domain_constraint);
/// domain_constraint flags: a NOT NULL constraint (contype 'n'; else
/// CHECK), and NOT VALID (convalidated false).
pub const domain_constraint_not_null: u32 = 1;
pub const domain_constraint_not_valid: u32 = 2;

/// Lowest and highest kind numbers of the privileges lane.
pub const first_lane_kind: u8 = @intFromEnum(Kind.column_acl);
pub const last_lane_kind: u8 = @intFromEnum(Kind.default_acl);

/// The target of database grant rows: the database this store holds (the
/// SQL layer has no OID of its own for it; pg_database's provider does).
pub const database_target: u32 = 1;
/// Who a database belongs to until ALTER DATABASE ... OWNER TO (or CREATE
/// DATABASE ... OWNER) writes its `.database` row: the bootstrap superuser.
pub const default_database_owner: u32 = bootstrap_role;
/// Attributes of a `.database` row (pg_database.datistemplate, datallowconn).
pub const database_is_template: u32 = 1;
pub const database_allow_connections: u32 = 2;
/// A `.database` row's `sub` in the store that holds that very database.
pub const database_own: i32 = 1;

/// Kinds every database of a cluster keeps the same copy of (PostgreSQL's
/// shared catalogs). Database.mirrorShared makes the copies agree.
pub fn sharedKind(kind: Kind) bool {
    return switch (kind) {
        .role, .member, .role_settings, .tablespace, .database, .peer_database_acl, .shared_version => true,
        else => false,
    };
}

/// Whether this object is shared: sharedKind, this database's own ACL (the
/// others hold it as `.peer_database_acl`) or a comment on a role.
pub fn sharedObject(o: anytype) bool {
    if (o.kind == .database_acl) return o.target == database_target;
    if (o.kind == .comment) return o.grantee == class_authid;
    return sharedKind(o.kind);
}
/// pg_language OIDs: the trusted languages carry USAGE grants in
/// database_acl rows keyed by their OID (lanacl); internal is untrusted.
pub const language_internal: u32 = 12;
pub const language_sql: u32 = 14;
pub const language_plpgsql: u32 = 13002;

/// The privileges a database_acl row's target accepts: CREATE, TEMPORARY
/// and CONNECT on the database, USAGE on a trusted language.
pub fn sharedAclPrivileges(target: u32) u32 {
    if (target == database_target) return database_privileges;
    if (target == language_sql or target == language_plpgsql) return priv_usage;
    return 0;
}

/// Grant rows (acl, schema_acl, column_acl, type_acl, sequence_acl): `sub`
/// is 0 for a grant issued by the object owner (`owner` holds the owner) and
/// the grantor's OID for a delegated grant (`owner` holds the grantor too).
pub fn grantRow(kind: Kind) bool {
    return kind == .acl or kind == .schema_acl or kind == .column_acl or kind == .type_acl or kind == .sequence_acl or kind == .database_acl or kind == .peer_database_acl;
}

/// Marks the owner's own row (grantee = grantor = owner, sub 0) of a grant
/// kind: `flags` then holds the owner's explicit privileges, which replace
/// the kind's default. Its presence also materializes the ACL (relacl /
/// typacl stop being NULL), as PostgreSQL's first GRANT / REVOKE does.
pub const acl_explicit_owner: u32 = 1 << 31;

/// The grantor key of a grant row.
pub fn grantorKey(object_owner: u32, grantor: u32) i32 {
    return if (object_owner == grantor) 0 else @bitCast(grantor);
}

/// Column privilege nibble <-> AclMode bits (INSERT, SELECT, UPDATE,
/// REFERENCES; PostgreSQL's ACL_ALL_RIGHTS_COLUMN).
pub fn columnNibble(flags: u32) u8 {
    var out: u8 = 0;
    if (flags & priv_insert != 0) out |= 1;
    if (flags & priv_select != 0) out |= 2;
    if (flags & priv_update != 0) out |= 4;
    if (flags & priv_references != 0) out |= 8;
    return out;
}

pub fn columnFlags(nibble: u8) u32 {
    var out: u32 = 0;
    if (nibble & 1 != 0) out |= priv_insert;
    if (nibble & 2 != 0) out |= priv_select;
    if (nibble & 4 != 0) out |= priv_update;
    if (nibble & 8 != 0) out |= priv_references;
    return out;
}

/// PostgreSQL's predefined roles (initdb OIDs, pg_authid.dat): they exist
/// in every database, cannot log in and hold the documented effects
/// (pg_read_all_data, pg_write_all_data, pg_maintain, pg_database_owner).
pub const predefined_oids = [_]u32{ 3373, 3374, 3375, 3377, 4200, 4544, 4550, 4569, 4570, 4571, 6171, 6181, 6182, 6304, 6337, 6392 };
pub const predefined_names = [_][]const u8{ "pg_monitor", "pg_read_all_settings", "pg_read_all_stats", "pg_stat_scan_tables", "pg_signal_backend", "pg_checkpoint", "pg_use_reserved_connections", "pg_read_server_files", "pg_write_server_files", "pg_execute_server_program", "pg_database_owner", "pg_read_all_data", "pg_write_all_data", "pg_create_subscription", "pg_maintain", "pg_signal_autovacuum_worker" };
pub const role_pg_monitor: u32 = 3373;
pub const role_pg_database_owner: u32 = 6171;
pub const role_pg_read_all_stats: u32 = 3375;
pub const role_pg_read_all_data: u32 = 6181;
pub const role_pg_write_all_data: u32 = 6182;
pub const role_pg_maintain: u32 = 6337;
pub const role_pg_read_server_files: u32 = 4569;
pub const role_pg_write_server_files: u32 = 4570;
pub const role_pg_execute_server_program: u32 = 4571;
/// pg_monitor is a member of these three (bootstrap grants, pg_auth_members
/// OIDs 10308-10310).
pub const monitor_members = [_]u32{ 3374, 3375, 3377 };
pub const monitor_member_oids = [_]u32{ 10308, 10309, 10310 };
/// The built-in public schema.
pub const public_namespace: u32 = 2200;
/// pg_toast (catalog.sig), whose USAGE can be granted too.
pub const toast_namespace: u32 = 99;

pub fn predefinedRole(oid: u32) bool {
    for (predefined_oids) |known| if (known == oid) return true;
    return false;
}

pub fn predefinedName(oid: u32) ?[]const u8 {
    for (predefined_oids, predefined_names) |known, name| if (known == oid) return name;
    return null;
}

pub fn predefinedByName(name: []const u8) ?u32 {
    for (predefined_oids, predefined_names) |known, spelled| if (types.same(spelled, name)) return known;
    return null;
}

/// PUBLIC's routine default is stored with the owner marker, not as a role row.
pub const routine_default_public: u32 = 1 << 31;

pub fn defaultAcl(kind: Kind) bool {
    return kind == .large_object_default_acl or kind == .routine_default_acl;
}

pub fn defaultAclFlags(kind: Kind, namespace: u32) u32 {
    return if (kind == .routine_default_acl) (if (namespace == 0) priv_execute | routine_default_public else 0) else large_object_privileges;
}

/// pg_default_acl.defaclobjtype values of the default_acl kind (ALTER
/// DEFAULT PRIVILEGES ... ON TABLES / SEQUENCES / TYPES / SCHEMAS). A parent
/// row (oid: the pg_default_acl OID, grantee: the owner) keeps its objtype
/// in its one text byte; a grantee row keeps it in its oid.
pub const default_objtypes = "rSTn";

pub fn defaultObjtype(code: u32) bool {
    for (default_objtypes) |known| if (code == known) return true;
    return false;
}

/// The privileges ALTER DEFAULT PRIVILEGES may name per objtype.
pub fn objtypePrivileges(objtype: u8) u32 {
    return switch (objtype) {
        'r' => table_privileges,
        'S' => sequence_privileges,
        'T' => type_privileges,
        'n' => schema_privileges,
        'f' => priv_execute,
        else => 0,
    };
}

pub fn publicationMembership(kind: Kind) bool {
    return kind == .publication_table or kind == .publication_schema;
}

pub fn publicationRelationKind(kind: u8) bool {
    return kind == 'r' or kind == 'p';
}

pub fn userType(kind: Kind) bool {
    return kind == .domain or kind == .enum_type or kind == .composite_type or rangeKind(kind) or kind == .base_type;
}

/// A base type object's flags bit: the full definition (not a shell).
pub const base_type_defined: u32 = 1;

/// pg_type columns of a user base type (DefineType; round 4, ddl lane).
/// `repr`: the built-in value type its I/O functions read and write.
pub const BaseInfo = struct {
    repr: types.DataType = .integer32,
    len: i16 = -1,
    byval: bool = false,
    alignment: u8 = 'i',
    storage: u8 = 'p',
    category: u8 = 'U',
    preferred: bool = false,
    delimiter: u8 = ',',
    input: u32 = 0,
    output: u32 = 0,
    receive: u32 = 0,
    send: u32 = 0,
    typmod_in: u32 = 0,
    typmod_out: u32 = 0,
    analyze: u32 = 0,
    subscript: u32 = 0,
    element: u32 = 0,
    collatable: bool = false,
};
pub const base_info_bytes: usize = 47;

pub fn encodeBaseInfo(info: BaseInfo, out: *[base_info_bytes]u8) void {
    const std_mem = @import("std").mem;
    out[0] = @intFromEnum(info.repr);
    std_mem.writeInt(i16, out[1..3], info.len, .little);
    out[3] = @intFromBool(info.byval);
    out[4] = info.alignment;
    out[5] = info.storage;
    out[6] = info.category;
    out[7] = @intFromBool(info.preferred);
    out[8] = info.delimiter;
    out[9] = @intFromBool(info.collatable);
    const words = [_]u32{ info.input, info.output, info.receive, info.send, info.typmod_in, info.typmod_out, info.analyze, info.subscript, info.element };
    for (words, 0..) |word, index| std_mem.writeInt(u32, out[11 + index * 4 ..][0..4], word, .little);
}

pub fn decodeBaseInfo(bytes: []const u8) ?BaseInfo {
    if (bytes.len < base_info_bytes) return null;
    const std_mem = @import("std").mem;
    const repr: types.DataType = @enumFromInt(bytes[0]);
    if (types.userBaseData(repr) == null) return null;
    var words: [9]u32 = undefined;
    for (&words, 0..) |*word, index| word.* = std_mem.readInt(u32, bytes[11 + index * 4 ..][0..4], .little);
    return .{
        .repr = repr,
        .len = std_mem.readInt(i16, bytes[1..3], .little),
        .byval = bytes[3] != 0,
        .alignment = bytes[4],
        .storage = bytes[5],
        .category = bytes[6],
        .preferred = bytes[7] != 0,
        .delimiter = bytes[8],
        .collatable = bytes[9] != 0,
        .input = words[0],
        .output = words[1],
        .receive = words[2],
        .send = words[3],
        .typmod_in = words[4],
        .typmod_out = words[5],
        .analyze = words[6],
        .subscript = words[7],
        .element = words[8],
    };
}

/// A range or multirange type object (range types lane).
pub fn rangeKind(kind: Kind) bool {
    return kind == .range_type or kind == .multirange_type;
}

/// A range type's pg_range facts: its subtype (pg_type OID, possibly a
/// domain), the value type its values take (a types.userRangeData range),
/// its collation, subtype_diff and subtype_opclass (0: none / default).
pub const RangeInfo = struct {
    subtype_oid: u32 = 0,
    value: types.DataType = .ur_int4,
    collation: u32 = 0,
    diff: u32 = 0,
    opclass: u32 = 0,
};
pub const range_info_bytes: usize = 17;
/// A multirange object's payload: its range type's OID.
pub const multirange_info_bytes: usize = 4;

pub fn encodeRangeInfo(info: RangeInfo, out: *[range_info_bytes]u8) void {
    const std_mem = @import("std").mem;
    std_mem.writeInt(u32, out[0..4], info.subtype_oid, .little);
    out[4] = @intFromEnum(info.value);
    std_mem.writeInt(u32, out[5..9], info.collation, .little);
    std_mem.writeInt(u32, out[9..13], info.diff, .little);
    std_mem.writeInt(u32, out[13..17], info.opclass, .little);
}

pub fn decodeRangeInfo(bytes: []const u8) ?RangeInfo {
    if (bytes.len != range_info_bytes) return null;
    const std_mem = @import("std").mem;
    const value: types.DataType = @enumFromInt(bytes[4]);
    if (!types.userRangeValue(value) or types.userMultirangeData(value)) return null;
    return .{
        .subtype_oid = std_mem.readInt(u32, bytes[0..4], .little),
        .value = value,
        .collation = std_mem.readInt(u32, bytes[5..9], .little),
        .diff = std_mem.readInt(u32, bytes[9..13], .little),
        .opclass = std_mem.readInt(u32, bytes[13..17], .little),
    };
}

pub const enum_label_bytes: usize = 63;

pub const EnumLabels = struct {
    bytes: []const u8,

    /// Iterates a catalog payload that has already passed validation.
    pub fn next(self: *EnumLabels) ?[]const u8 {
        if (self.bytes.len == 0) return null;
        const len: usize = self.bytes[0];
        const label = self.bytes[1..][0..len];
        self.bytes = self.bytes[len + 1 ..];
        return label;
    }
};

pub const EncodedEnumLabels = struct { bytes: usize, count: u16 };

/// One enum label with its pg_enum OID, immutable sort key (enum values
/// carry it; domains lane, B11 wave 6) and enumsortorder.
pub const EnumLabel = struct { label: []const u8, oid: u32, key: u64, order: f32 };

/// Version-2 enum labels (after ALTER TYPE ... ADD / RENAME VALUE) follow
/// each label with its OID u32, sort key u64 and enumsortorder bits u32
/// (little-endian); version 1 derives them from the label's rank.
pub const enum_label_extra: usize = 16;

/// The sort key of a version-1 label (rank from 1).
pub fn enumRankKey(rank: u32) u64 {
    return @as(u64, rank) << 32;
}

fn littleWord(comptime T: type, raw: []const u8) T {
    var value: T = 0;
    for (raw[0..@sizeOf(T)], 0..) |byte, index| value |= @as(T, byte) << @intCast(index * 8);
    return value;
}

/// Iterates the labels of an enum version that passed validation, in sort
/// order.
pub const EnumEntries = struct {
    bytes: []const u8,
    version: u8,
    type_oid: u32,
    rank: u32 = 0,

    pub fn next(self: *EnumEntries) ?EnumLabel {
        if (self.bytes.len == 0) return null;
        const len: usize = self.bytes[0];
        const label = self.bytes[1..][0..len];
        self.rank += 1;
        if (self.version == 1) {
            self.bytes = self.bytes[len + 1 ..];
            return .{ .label = label, .oid = self.type_oid + 1 + self.rank, .key = enumRankKey(self.rank), .order = @floatFromInt(self.rank) };
        }
        const tail = self.bytes[1 + len ..];
        self.bytes = tail[enum_label_extra..];
        return .{ .label = label, .oid = littleWord(u32, tail[0..4]), .key = littleWord(u64, tail[4..12]), .order = @bitCast(littleWord(u32, tail[12..16])) };
    }
};

/// Appends one version-2 label entry.
pub fn appendEnumEntry(output: []u8, used: *usize, entry: EnumLabel) Error!void {
    const length = 1 + entry.label.len + enum_label_extra;
    if (entry.label.len > enum_label_bytes) return error.InvalidName;
    if (length > output.len - used.*) return error.TextCapacity;
    const out = output[used.*..][0..length];
    out[0] = @intCast(entry.label.len);
    @memcpy(out[1..][0..entry.label.len], entry.label);
    const tail = out[1 + entry.label.len ..];
    for (0..4) |index| tail[index] = @truncate(entry.oid >> @intCast(index * 8));
    for (0..8) |index| tail[4 + index] = @truncate(entry.key >> @intCast(index * 8));
    const order: u32 = @bitCast(entry.order);
    for (0..4) |index| tail[12 + index] = @truncate(order >> @intCast(index * 8));
    used.* += length;
}

/// One attribute of a composite type. `oid` / `typmod` are the stored value
/// type; `domain` (0: none) the attribute's domain type when it has one
/// (atttypid a domain: populate_record and ROW coercions check its NOT NULL
/// and CHECK constraints). A domain attribute is encoded as a prefix entry
/// (a zero length byte, then the domain OID) before its ordinary entry, so
/// layouts without domains keep their bytes.
pub const CompositeField = struct { name: []const u8, oid: u32, typmod: i32, domain: u32 = 0 };

const composite_field_header = 1 + @sizeOf(u32) + @sizeOf(i32);
pub const composite_domain_prefix = 1 + @sizeOf(u32);

fn fieldWord(raw: []const u8) u32 {
    var value: u32 = 0;
    for (raw[0..4], 0..) |byte, index| value |= @as(u32, byte) << @intCast(index * 8);
    return value;
}

pub const CompositeFields = struct {
    bytes: []const u8,

    pub fn next(self: *CompositeFields) ?CompositeField {
        if (self.bytes.len == 0) return null;
        var domain: u32 = 0;
        if (self.bytes[0] == 0) {
            domain = fieldWord(self.bytes[1..]);
            self.bytes = self.bytes[composite_domain_prefix..];
        }
        const name_len: usize = self.bytes[0];
        const payload = self.bytes[1 + name_len ..];
        const field: CompositeField = .{
            .name = self.bytes[1..][0..name_len],
            .oid = fieldWord(payload),
            .typmod = @bitCast(fieldWord(payload[4..])),
            .domain = domain,
        };
        self.bytes = payload[8..];
        return field;
    }
};

/// Appends one already-bound built-in attribute. WAL validates the same
/// sequence independently before publishing the enclosing catalog object.
pub fn appendCompositeField(output: []u8, used: *usize, field: CompositeField) Error!void {
    const name_len = field.name.len;
    if (name_len == 0 or name_len > 255) return error.InvalidName;
    for (field.name) |byte| if (byte == 0) return error.InvalidName;
    var earlier: CompositeFields = .{ .bytes = output[0..used.*] };
    while (earlier.next()) |prior| if (types.same(prior.name, field.name)) return error.DuplicateColumn;
    const prefix: usize = if (field.domain != 0) composite_domain_prefix else 0;
    const length = prefix + name_len + composite_field_header;
    if (length > output.len - used.*) return error.TextCapacity;
    if (prefix != 0) {
        const head = output[used.*..][0..prefix];
        head[0] = 0;
        for (0..4) |byte| head[1 + byte] = @truncate(field.domain >> @intCast(byte * 8));
        used.* += prefix;
    }
    const encoded = output[used.*..][0 .. length - prefix];
    encoded[0] = @intCast(name_len);
    @memcpy(encoded[1..][0..name_len], field.name);
    for ([_]u32{ field.oid, @bitCast(field.typmod) }, 0..) |word, index| {
        for (0..4) |byte| encoded[1 + name_len + index * 4 + byte] = @truncate(word >> @intCast(byte * 8));
    }
    used.* += length - prefix;
}

/// Freeze exact decoded label bytes into one caller-owned catalog payload.
pub fn encodeEnumLabels(source: []const u8, output: []u8, label_capacity: usize) Error!EncodedEnumLabels {
    var p: Parser = .{ .tokens = .{ .source = source, .text_limit = source.len }, .source = source, .name_bytes = label_capacity };
    try p.advance();
    var encoded: EncodedEnumLabels = .{ .bytes = 0, .count = 0 };
    if (p.current.kind == .end) return encoded;
    while (true) {
        if (encoded.count == 0xffff) return error.ProgramLimitExceeded;
        const quoted = try p.string();
        if (quoted.len > enum_label_bytes) return error.InvalidName;
        if (quoted.len > label_capacity) return error.NameCapacity;
        if (quoted.len + 1 > output.len - encoded.bytes) return error.TextCapacity;
        const label = output[encoded.bytes + 1 ..][0..quoted.len];
        lexer.decodeQuoted(source, quoted, label);
        for (label) |byte| if (byte == 0) return error.InvalidName;
        var earlier: EnumLabels = .{ .bytes = output[0..encoded.bytes] };
        while (earlier.next()) |prior| if (types.same(prior, label)) return error.PrimaryKeyViolation;
        output[encoded.bytes] = @intCast(label.len);
        encoded.bytes += label.len + 1;
        encoded.count += 1;
        if (!try p.takeSymbol(.comma)) break;
    }
    if (p.current.kind != .end) return error.Syntax;
    return encoded;
}

pub const DomainComparison = enum(u8) {
    none = 0, eq = 1, ne = 2, lt = 3, le = 4, gt = 5, ge = 6,

    fn reverse(self: DomainComparison) DomainComparison {
        return switch (self) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => self };
    }

    pub fn accepts(self: DomainComparison, value: i64, bound: i64) bool {
        return switch (self) {
            .none => true, .eq => value == bound, .ne => value != bound,
            .lt => value < bound, .le => value <= bound, .gt => value > bound, .ge => value >= bound,
        };
    }
};

pub const Domain = struct {
    /// The values' type: int2/int4/int8 in version 1; any value type in
    /// version 2 (through base domains).
    base: types.Type = .unknown,
    not_null: bool = false,
    /// Version 1's single integer CHECK (VALUE op bound).
    comparison: DomainComparison = .none,
    bound: i64 = 0,
    // Version 2 (domains lane, B11 wave 6): constraints are
    // domain_constraint objects; the text holds the array name, then
    // (from `split`) the DEFAULT expression.
    version: u8 = 1,
    /// typbasetype: a built-in type, an enum or composite type, or another
    /// domain.
    base_oid: u32 = 0,
    /// typtypmod: the declared typmod of `base_oid` (-1 none).
    base_typmod: i32 = -1,
    /// The values' typmod: the base's through base domains (an enum or
    /// composite base: its type OID).
    typmod: i32 = -1,
    /// typcollation set by COLLATE (0: the base type's).
    collation: u32 = 0,

    /// typbasetype of either version.
    pub fn baseOid(self: *const Domain) u32 {
        if (self.version == 1) return types.typeOid(types.dataTypeOf(self.base));
        return self.base_oid;
    }
};

pub fn domainBase(base: types.Type) bool {
    return base == .int2 or base == .int4 or base == .int8;
}

/// A version-2 domain's value type and typmod: a built-in scalar or array
/// type with a valid typmod, or a composite type (record with its OID).
pub fn domainValueType(comptime config: types.Config, ty: types.Type, typmod: i32) bool {
    const data_type = types.dataTypeOf(ty);
    if (types.typeOfData(data_type) != ty or ty == .unknown or ty == .void or ty == .mysql_bigint_unsigned) return false;
    if (types.pseudoColumn(ty, typmod)) return false;
    return types.validTypeTypmod(config, data_type, typmod) and !types.markedColumn(data_type, typmod);
}

/// Role attributes (pg_authid booleans).
pub const role_superuser: u32 = 1;
pub const role_inherit: u32 = 2;
pub const role_createrole: u32 = 4;
pub const role_createdb: u32 = 8;
pub const role_login: u32 = 16;
pub const role_replication: u32 = 32;
pub const role_bypassrls: u32 = 64;
pub const role_attributes: u32 = 127;

// Memberships written before per-edge options used flags = 0.
pub const member_configured: u32 = 1;
pub const member_inherit: u32 = 2;
pub const member_set: u32 = 4;
pub const member_admin: u32 = 1;
pub const MembershipPath = enum { any, inherit, set };

pub fn membershipFlags(inherit: bool, set: bool) u32 {
    return member_configured | (if (inherit) member_inherit else 0) | (if (set) member_set else 0);
}

/// Table privileges as PostgreSQL's AclMode bits (aclitem letters arwdDxtm).
pub const priv_insert: u32 = 1 << 0;
pub const priv_select: u32 = 1 << 1;
pub const priv_update: u32 = 1 << 2;
pub const priv_delete: u32 = 1 << 3;
pub const priv_truncate: u32 = 1 << 4;
pub const priv_references: u32 = 1 << 5;
pub const priv_trigger: u32 = 1 << 6;
pub const priv_schema_usage: u32 = 1 << 8;
pub const priv_schema_create: u32 = 1 << 9;
pub const priv_maintain: u32 = 1 << 14;
pub const priv_temporary: u32 = 1 << 10;
pub const priv_connect: u32 = 1 << 11;
/// ACL_SET and ACL_ALTER_SYSTEM (parameters, PostgreSQL 15+).
pub const priv_set: u32 = 1 << 12;
pub const priv_alter_system: u32 = 1 << 13;
pub const database_privileges: u32 = priv_create | priv_temporary | priv_connect;
pub const table_privileges: u32 = priv_insert | priv_select | priv_update | priv_delete | priv_truncate | priv_references | priv_trigger | priv_maintain;
/// ACL_USAGE (sequences, schemas, types) and the per-kind privilege sets.
pub const priv_usage: u32 = priv_schema_usage;
pub const priv_create: u32 = priv_schema_create;
pub const column_privileges: u32 = priv_insert | priv_select | priv_update | priv_references;
pub const sequence_privileges: u32 = priv_usage | priv_select | priv_update;
pub const schema_privileges: u32 = priv_usage | priv_create;
pub const type_privileges: u32 = priv_usage;

/// The privilege set of a grant kind.
pub fn kindPrivileges(kind: Kind) u32 {
    return switch (kind) {
        .acl => table_privileges,
        .column_acl => column_privileges,
        .sequence_acl => sequence_privileges,
        .schema_acl => schema_privileges,
        .type_acl => type_privileges,
        .database_acl, .peer_database_acl => database_privileges,
        else => 0,
    };
}

/// aclitem letters in PostgreSQL's ACL_ALL_RIGHTS_STR order (acl.h):
/// a r w d D x t X U C T c s A m.
pub const acl_letter_bits = [_]u32{ priv_insert, priv_select, priv_update, priv_delete, priv_truncate, priv_references, priv_trigger, priv_execute, priv_usage, priv_create, priv_temporary, priv_connect, priv_set, priv_alter_system, priv_maintain };
pub const acl_letters = "arwdDxtXUCTcsAm";

/// The privilege an aclitem letter stands for (0: none).
pub fn aclFlag(letter: u8) u32 {
    for (acl_letter_bits, acl_letters) |bit, known| if (known == letter) return bit;
    return 0;
}

/// Every privilege an aclitem can name.
pub const acl_all: u32 = blk: {
    var all: u32 = 0;
    for (acl_letter_bits) |bit| all |= bit;
    break :blk all;
};

/// How often a database's ACL row stands in datacl: an UPDATE of
/// pg_database may write one entry many times over, and the row keeps the
/// number (little-endian in its text) instead of as many rows. GRANT never
/// writes one twice.
pub fn aclRepeats(o: anytype) u32 {
    if (o.text_len != 4) return 1;
    var count: u32 = 0;
    for (o.text[0..4], 0..) |byte, at| count |= @as(u32, byte) << @intCast(8 * at);
    return count;
}

fn repeatsValid(o: anytype) bool {
    return o.text_len == 0 or (o.text_len == 4 and aclRepeats(o) > 1);
}

/// Writes the aclitem privilege letters of `flags` with `*` after each
/// privilege whose grant option `options` holds.
pub fn aclLetters(flags: u32, options: u32, out: *[2 * acl_letters.len]u8) []const u8 {
    var used: usize = 0;
    for (acl_letter_bits, acl_letters) |bit, letter| {
        if (flags & bit == 0) continue;
        out[used] = letter;
        used += 1;
        if (options & bit != 0) {
            out[used] = '*';
            used += 1;
        }
    }
    return out[0..used];
}

/// The table privileges in aclexplode order: bits, keywords and the
/// information_schema spelling (parallel arrays: no slice-holding structs).
pub const privilege_bits = [_]u32{ priv_insert, priv_select, priv_update, priv_delete, priv_truncate, priv_references, priv_trigger, priv_maintain };
pub const privilege_words = [_][]const u8{ "insert", "select", "update", "delete", "truncate", "references", "trigger", "maintain" };
pub const privilege_sql = [_][]const u8{ "INSERT", "SELECT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "MAINTAIN" };

/// relation flags (pg_class.relrowsecurity / relforcerowsecurity).
pub const rls_enabled: u32 = 1;
pub const rls_forced: u32 = 2;

/// Policy flags: the command in the low byte, permissive bit, and which of
/// the two expressions are present (text[0..split] USING, the rest CHECK).
pub const Command = enum(u8) { all = 0, select = 1, insert = 2, update = 3, delete = 4 };
pub const policy_permissive: u32 = 0x100;
pub const policy_using: u32 = 0x200;
pub const policy_check: u32 = 0x400;

/// Server flags: srvtype / srvversion present (text[0..split] / the rest).
pub const server_type: u32 = 1;
pub const server_version: u32 = 2;
/// srvoptions present (round 6): text[grant_flags..] holds its
/// `name=value` entries (NUL-terminated each), the version ends there.
pub const server_options: u32 = 4;

/// A server version's text layout: type [0, split), version [split,
/// end), options [end, text_len) where end is grant_flags with
/// server_options, else text_len.
pub fn serverLayoutValid(o: anytype) bool {
    const end: u32 = if (o.flags & server_options != 0) o.grant_flags else o.text_len;
    if (o.flags & server_options == 0 and o.grant_flags != 0) return false;
    if (end < o.split or end > o.text_len) return false;
    if (o.flags & server_version == 0 and end != o.split) return false;
    return settingEntriesValid(o.text[end..o.text_len]);
}

/// Publication flags (pg_publication booleans).
pub const pub_all_tables: u32 = 1;
pub const pub_insert: u32 = 2;
pub const pub_update: u32 = 4;
pub const pub_delete: u32 = 8;
pub const pub_truncate: u32 = 16;
pub const pub_via_root: u32 = 32;
pub const pub_default: u32 = pub_insert | pub_update | pub_delete | pub_truncate;

/// Names in one GRANT / REVOKE / DROP list (54000 ProgramLimitExceeded beyond).
pub const list_capacity: usize = 8;

// ---- statements ---------------------------------------------------------------

/// Same layout as ast.Ident: a span into the statement source; quoted names
/// keep their case, others fold.
pub const Span = struct { start: usize = 0, len: usize = 0 };
pub const Ident = struct { span: Span = .{}, quoted: bool = false, len: usize = 0 };
pub const Qualified = struct { has_schema: bool = false, schema: Ident = .{}, name: Ident = .{} };

pub const RoleKind = enum { role, user, group };
pub const RoleBoolean = role_defaults.Boolean;
pub const role_boolean_mask = role_defaults.mask;

/// ALTER ROLE ... SET / RESET (pg_db_role_setting): the parameter name
/// is folded (quoted parts keep their case) into `RoleSpec.setting`; a SET
/// value is the raw SQL text of its value list, flattened by the database.
pub const RoleDefaults = union(enum) {
    reset_all,
    reset,
    from_current,
    set: Span,
};

pub const PasswordChange = enum { unchanged, null_value, value };

pub const setting_name_bytes = 128;

pub const RoleSpec = struct {
    kind: RoleKind = .role,
    name: Ident = .{},
    /// ALTER ROLE CURRENT_USER / SESSION_USER / CURRENT_ROLE (name unset).
    special: ?GranteeKind = null,
    /// ALTER ROLE ALL SET / RESET (pg_db_role_setting.setrole 0).
    all: bool = false,
    set: u32 = 0,
    clear: u32 = 0,
    connlimit_set: bool = false,
    connlimit: i32 = -1,
    rename: bool = false,
    /// CREATE ROLE ... SYSID n: accepted and ignored with a NOTICE.
    sysid: bool = false,
    new_name: Ident = .{},
    /// CREATE ROLE ... IN ROLE a, b: the new role becomes a member of each.
    in_roles: [list_capacity]Ident = @splat(.{}),
    in_count: usize = 0,
    /// CREATE ROLE ... ROLE a, b (members) and ADMIN a, b (members with
    /// ADMIN OPTION).
    members: [list_capacity]Ident = @splat(.{}),
    member_count: usize = 0,
    admins: [list_capacity]Ident = @splat(.{}),
    admin_count: usize = 0,
    /// [ENCRYPTED] PASSWORD 'text' | PASSWORD NULL.
    password: PasswordChange = .unchanged,
    password_text: ?lexer.Quoted = null,
    /// VALID UNTIL 'timestamp'.
    valid_until: ?lexer.Quoted = null,
    defaults: ?RoleDefaults = null,
    /// ALTER ROLE ... IN DATABASE name SET / RESET.
    database: ?Ident = null,
    /// The folded parameter name of `defaults` (not for RESET ALL).
    setting: [setting_name_bytes]u8 = undefined,
    setting_len: usize = 0,

    pub fn settingName(self: *const RoleSpec) []const u8 {
        return self.setting[0..self.setting_len];
    }
};

pub const GranteeKind = enum(u8) { name, public, current_user, session_user, current_role };
pub const Grantee = struct { kind: GranteeKind = .name, name: Ident = .{} };

/// What a privilege GRANT / REVOKE names after ON (privileges lane).
pub const GrantObject = enum(u8) { table, sequence, schema, domain, type_name, all_tables, all_sequences, database, language };

/// `GRANT SELECT (a, b), UPDATE (c)`: one entry per (privilege, column).
pub const ColumnGrant = struct { privileges: u32 = 0, column: Ident = .{} };
/// (privilege, column) pairs in one GRANT / REVOKE (54000 beyond).
pub const column_grant_capacity: usize = 2 * list_capacity;

pub const Grant = struct {
    /// GRANT role TO role (membership) instead of table privileges.
    membership: bool = false,
    schema: bool = false,
    object: GrantObject = .table,
    /// Column privileges; `privileges` holds only the table-wide ones.
    columns: [column_grant_capacity]ColumnGrant = @splat(.{}),
    column_count: usize = 0,
    /// The privilege words as written, for 0LP01 checks per object kind.
    written: u32 = 0,
    all_privileges: bool = false,
    privileges: u32 = 0,
    tables: [list_capacity]Qualified = @splat(.{}),
    table_count: usize = 0,
    large_objects: [list_capacity]u32 = @splat(0),
    large_object_count: usize = 0,
    routine_defaults: bool = false,
    granted: [list_capacity]Ident = @splat(.{}),
    granted_count: usize = 0,
    grantees: [list_capacity]Grantee = @splat(.{}),
    grantee_count: usize = 0,
    /// WITH GRANT / ADMIN OPTION; for REVOKE, GRANT / ADMIN OPTION FOR.
    option: bool = false,
    admin: ?bool = null,
    inherit: ?bool = null,
    set: ?bool = null,
    grantor: ?Grantee = null,
    cascade: bool = false,
    /// REVOKE INHERIT / SET OPTION FOR role (PostgreSQL 16+).
    revoke_option: RevokeOption = .none,
    /// ALTER DEFAULT PRIVILEGES ... ON TABLES ('r'), SEQUENCES ('S'),
    /// TYPES ('T') or SCHEMAS ('n'): pg_default_acl.defaclobjtype.
    default_objtype: u8 = 0,
    /// ALTER GROUP role {ADD | DROP} USER member [, ...]: a membership
    /// GRANT / REVOKE with AlterRole's own error text.
    alter_group: bool = false,
};

pub const RevokeOption = enum(u8) { none, inherit, set };

pub const Policy = struct {
    name: Ident = .{},
    table: Qualified = .{},
    if_exists: bool = false,
    permissive: bool = true,
    command: Command = .all,
    command_set: bool = false,
    roles: [list_capacity]Grantee = @splat(.{}),
    role_count: usize = 0,
    has_using: bool = false,
    using: Span = .{},
    has_check: bool = false,
    check: Span = .{},
    rename: bool = false,
    new_name: Ident = .{},
    /// `AS <word>` naming neither PERMISSIVE nor RESTRICTIVE (gram.y
    /// raises "unrecognized row security option" at the word).
    bogus_option: Span = .{},
};

pub const SecurityAction = enum { enable, disable, force, no_force, owner };
pub const TableSecurity = struct {
    table: Qualified = .{},
    if_exists: bool = false,
    action: SecurityAction = .enable,
    owner: Grantee = .{},
    /// The statement's relation kind for OWNER TO (privileges lane, wave
    /// 6): 0 ALTER TABLE (any relation), 'S' ALTER SEQUENCE, 'v' ALTER
    /// VIEW, 'm' ALTER MATERIALIZED VIEW.
    relkind: u8 = 0,
};

pub const CommentTarget = enum { table, view, materialized_view, sequence, index, foreign_table, column, schema, role, policy, fdw, server, publication, extension, large_object,
    // B11 wave 6 (collations lane).
    collation,
    /// COMMENT ON RULE name ON table (rules lane).
    rule,
    event_trigger,
    /// COMMENT ON STATISTICS name.
    statistics,
    /// COMMENT ON FUNCTION / PROCEDURE / ROUTINE name[(args)] and ON
    /// TRIGGER name ON table (round 2, routines lane).
    function, procedure, routine, trigger,
    /// COMMENT ON AGGREGATE name(args) (round 2, routines lane).
    aggregate,
    /// COMMENT ON OPERATOR name (left | NONE, right) (round 2, routines lane).
    operator,
    /// COMMENT ON CONSTRAINT name ON [DOMAIN] object, ON TYPE / DOMAIN
    /// name (round 3, ddl lane).
    constraint, type, domain };
pub const Comment = struct {
    large_object: u32 = 0,
    target: CommentTarget = .table,
    object: Qualified = .{},
    column: Ident = .{},
    /// COMMENT ON POLICY name ON table.
    on: Qualified = .{},
    /// COMMENT ON CONSTRAINT name ON DOMAIN domain.
    on_domain: bool = false,
    /// A routine's `name[(args)]` as source offsets (function targets).
    routine_start: usize = 0,
    routine_end: usize = 0,
    /// IS NULL removes the comment.
    has_text: bool = false,
    text: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
};

pub const Named = struct { name: Ident = .{}, if_not_exists: bool = false };

/// CREATE EXTENSION [IF NOT EXISTS] name [WITH] [SCHEMA s] [VERSION v]
/// [CASCADE] (B11 wave 7, functions lane).
pub const CreateExtension = struct {
    name: Ident = .{},
    if_not_exists: bool = false,
    schema: ?Ident = null,
    /// VERSION as a string or as a name.
    version: ?lexer.Quoted = null,
    version_name: ?Ident = null,
    cascade: bool = false,
};
pub const Drop = struct { names: [list_capacity]Ident = @splat(.{}), count: usize = 0, if_exists: bool = false, cascade: bool = false };

/// CREATE TABLESPACE name [OWNER role] LOCATION 'dir' [WITH (option [=
/// value], ...)] (CreateTableSpaceStmt).
pub const tablespace_options: usize = 4;
pub const Tablespace = struct {
    name: Ident = .{},
    owner: ?Grantee = null,
    location: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    option_count: usize = 0,
    option_names: [tablespace_options]Ident = @splat(.{}),
    /// The value's token as written (empty: no `= value`).
    option_values: [tablespace_options]Span = @splat(.{}),
};

/// DROP TABLESPACE [IF EXISTS] name (one name, no CASCADE).
pub const DropTablespace = struct { name: Ident = .{}, if_exists: bool = false };

/// One item of ALTER DATABASE's createdb_opt_list, checked by the executor
/// in list order (AlterDatabase).
pub const DatabaseOption = struct {
    /// The folded option name (`connection_limit` for CONNECTION LIMIT).
    name: Ident = .{},
    connection_limit: bool = false,
    /// The value's source text; a string without its quotes. No value:
    /// DEFAULT.
    value: ?Ident = null,
    string: ?lexer.Quoted = null,
    integer: ?i64 = null,
};
pub const database_option_capacity: usize = 8;

/// ALTER DATABASE name (AlterDatabaseStmt, AlterDatabaseSetStmt,
/// AlterDatabaseRefreshCollStmt, RenameStmt, AlterOwnerStmt).
pub const AlterDatabase = struct {
    pub const Action = enum { options, rename, owner, tablespace, refresh_collation, setting };
    name: Ident = .{},
    action: Action = .options,
    options: [database_option_capacity]DatabaseOption = @splat(.{}),
    option_count: usize = 0,
    /// RENAME TO and SET TABLESPACE.
    new_name: Ident = .{},
    owner: Grantee = .{},
    /// SET / RESET of a parameter, in ALTER ROLE's form (`defaults`).
    setting: RoleSpec = .{},
};

/// Subscription flags (pg_subscription booleans and states).
pub const subscription_enabled: u32 = 1;
pub const subscription_binary: u32 = 2;
/// substream: 'f' (neither bit), 't' on, 'p' parallel.
pub const subscription_stream_on: u32 = 4;
pub const subscription_stream_parallel: u32 = 8;
/// subtwophasestate 'p' (pending), else 'd'.
pub const subscription_two_phase: u32 = 16;
pub const subscription_disable_on_error: u32 = 32;
pub const subscription_password_required: u32 = 64;
pub const subscription_run_as_owner: u32 = 128;
pub const subscription_failover: u32 = 256;
/// suborigin 'none', else 'any'.
pub const subscription_origin_none: u32 = 512;
/// A slot name is given (subslotname not NULL).
pub const subscription_slot: u32 = 1024;
const subscription_flags: u32 = 2047;

/// CREATE SUBSCRIPTION name CONNECTION 'conninfo' PUBLICATION name [, ...]
/// [WITH (option [= value], ...)].
pub const subscription_options: usize = 16;
pub const Subscription = struct {
    name: Ident = .{},
    connection: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    publications: [list_capacity]Ident = @splat(.{}),
    publication_count: usize = 0,
    option_names: [subscription_options]Ident = @splat(.{}),
    option_values: [subscription_options]CollationOptionValue = @splat(.{}),
    option_count: usize = 0,
};

/// CREATE [OR REPLACE] TRANSFORM FOR type LANGUAGE lang (FROM SQL WITH
/// FUNCTION signature, TO SQL WITH FUNCTION signature) and DROP TRANSFORM
/// [IF EXISTS] FOR type LANGUAGE lang [CASCADE | RESTRICT].
pub const Transform = struct {
    or_replace: bool = false,
    if_exists: bool = false,
    cascade: bool = false,
    /// The type's text and the functions' `name(types)` texts.
    for_type: Span = .{},
    language: Ident = .{},
    from_sql: ?Span = null,
    to_sql: ?Span = null,
};

/// CREATE ACCESS METHOD name TYPE {TABLE | INDEX} HANDLER function
/// (CreateAmStmt).
pub const AccessMethod = struct { name: Ident = .{}, table: bool = false, handler: Qualified = .{} };

pub const Server = struct {
    name: Ident = .{},
    if_not_exists: bool = false,
    fdw: Ident = .{},
    has_type: bool = false,
    server_type: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    has_version: bool = false,
    version: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    options: GenericOptions = .{},
};

/// One element of OPTIONS (...) (round 6, catalog lane): `name 'value'`,
/// or with ALTER: SET / ADD name 'value' and DROP name.
pub const OptionAction = enum(u8) { unspec, add, set, drop };
pub const GenericOption = struct {
    action: OptionAction = .unspec,
    name: Ident = .{},
    value: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
};
/// Options in one statement (54000 ProgramLimitExceeded beyond).
pub const option_capacity: usize = 16;
pub const GenericOptions = struct {
    items: [option_capacity]GenericOption = @splat(.{}),
    count: usize = 0,
};

/// HANDLER name | NO HANDLER, VALIDATOR name | NO VALIDATOR of a
/// foreign-data wrapper: `name` null for NO ...; `repeat` the source
/// position of a second HANDLER (VALIDATOR) clause, 0 when there is none
/// (parse_func_options raises "conflicting or redundant options" there).
pub const FdwFunction = struct { given: bool = false, name: ?Qualified = null, repeat: usize = 0 };

/// CREATE FOREIGN DATA WRAPPER name [fdw_options] [OPTIONS (...)].
pub const Fdw = struct {
    name: Ident = .{},
    if_not_exists: bool = false,
    handler: FdwFunction = .{},
    validator: FdwFunction = .{},
    options: GenericOptions = .{},
};

/// ALTER FOREIGN DATA WRAPPER / ALTER SERVER (round 6, catalog lane):
/// RENAME TO, OWNER TO, or the wrapper's functions / the server's VERSION
/// with OPTIONS. ALTER PUBLICATION ... RENAME TO / OWNER TO use it too.
pub const AlterForeignKind = enum(u8) { fdw, server, publication, subscription };
pub const AlterForeign = struct {
    kind: AlterForeignKind = .fdw,
    name: Ident = .{},
    action: enum { rename, owner, change } = .change,
    new_name: Ident = .{},
    owner: Grantee = .{},
    handler: FdwFunction = .{},
    validator: FdwFunction = .{},
    has_options: bool = false,
    options: GenericOptions = .{},
    /// VERSION 'v' (`version` set) or VERSION NULL (null).
    has_version: bool = false,
    version: ?lexer.Quoted = null,
};

/// CREATE USER MAPPING [IF NOT EXISTS] FOR user SERVER s [OPTIONS (...)],
/// ALTER USER MAPPING FOR user SERVER s OPTIONS (...), DROP USER MAPPING
/// [IF EXISTS] FOR user SERVER s. USER is CURRENT_USER (auth_ident).
pub const UserMapping = struct {
    user: Grantee = .{},
    server: Ident = .{},
    /// IF NOT EXISTS (CREATE) / IF EXISTS (DROP).
    conditional: bool = false,
    options: GenericOptions = .{},
};

/// Column names of all publication column lists of one statement.
pub const publication_column_capacity: usize = 16;
pub const Publication = struct {
    pub const Member = union(enum) {
        /// `columns`: the table's column list (`name (a, b)`) as
        /// Publication.columns[first..][0..count]; listed false: none.
        table: struct { name: Qualified, only: bool, listed: bool = false, first: u8 = 0, count: u8 = 0 },
        schema: Ident,
    };

    name: Ident = .{},
    flags: u32 = pub_default,
    members: [list_capacity]Member = undefined,
    count: usize = 0,
    columns: [publication_column_capacity]Ident = undefined,
    column_count: u8 = 0,
};
pub const statistics_kinds = [_][]const u8{ "d", "f", "m" };
const all_statistics_kinds: u32 = (1 << statistics_kinds.len) - 1;
pub const statistics_columns = 8;
pub const Statistics = struct {
    /// has_name false: the name is chosen (ChooseExtendedStatisticName).
    name: Qualified = .{},
    has_name: bool = true,
    table: Qualified = .{},
    /// A column name, or (expressions[i] not empty) an expression.
    columns: [statistics_columns]Ident = @splat(.{}),
    expressions: [statistics_columns]Span = @splat(.{}),
    /// Every listed element; more than statistics_columns is refused when
    /// the statement runs (after the object checks, as PostgreSQL does).
    count: usize = 0,
    flags: u32 = 0,
    if_not_exists: bool,
};
/// The NUL-separated expression texts of a statistics object.
pub const StatisticsExpressions = struct {
    bytes: []const u8,

    pub fn next(self: *StatisticsExpressions) ?[]const u8 {
        if (self.bytes.len == 0) return null;
        var end: usize = 0;
        while (end < self.bytes.len and self.bytes[end] != 0) end += 1;
        const text = self.bytes[0..end];
        self.bytes = self.bytes[@min(end + 1, self.bytes.len)..];
        return text;
    }

    pub fn count(self: StatisticsExpressions) usize {
        var rest = self;
        var total: usize = 0;
        while (rest.next()) |_| total += 1;
        return total;
    }
};

/// Logged expression texts: none empty, no more than the dimensions.
fn statisticsExpressionsValid(bytes: []const u8) bool {
    if (bytes.len == 0 or bytes[bytes.len - 1] == 0) return false;
    var parts: StatisticsExpressions = .{ .bytes = bytes };
    var total: usize = 0;
    while (parts.next()) |part| : (total += 1) if (part.len == 0) return false;
    return total <= statistics_columns;
}
pub const AlterStatistics = struct { name: Qualified, if_exists: bool, target: i32 };
/// CREATE DOMAIN: `body` spans what follows the name (the main parser's
/// parseDomainAt reads it; domains lane, B11 wave 6).
pub const CreateDomain = struct { name: Qualified, body: Span };
/// ALTER DOMAIN (domains lane, B11 wave 6).
pub const AlterDomain = struct {
    name: Qualified,
    action: union(enum) {
        set_default: Span,
        drop_default,
        set_not_null,
        drop_not_null,
        /// ADD [CONSTRAINT name] CHECK (expression) | NOT NULL [NOT VALID].
        /// `enforced_at`: where a CHECK's [NOT] ENFORCED attribute starts
        /// (0: none); processCASbits refuses it for domains (0A000).
        add_constraint: struct { name: ?Ident = null, check: ?Span = null, not_valid: bool = false, enforced_at: u32 = 0, not_enforced: bool = false },
        drop_constraint: struct { name: Ident, if_exists: bool = false, cascade: bool = false },
        validate_constraint: Ident,
        rename_constraint: struct { from: Ident, to: Ident },
        rename: Ident,
        owner: Grantee,
        set_schema: Ident,
    },
};
pub const LargeObjectDefaults = struct {
    owners: [list_capacity]Grantee = @splat(.{}),
    count: usize = 0,
    schemas: [list_capacity]Ident = @splat(.{}),
    schema_count: usize = 0,
    revoke: bool = false,
    grant: Grant = .{},
};
/// DROP OWNED BY roles [CASCADE | RESTRICT] and REASSIGN OWNED BY roles TO
/// role (privileges lane, wave 6).
pub const Owned = struct {
    roles: [list_capacity]Grantee = @splat(.{}),
    count: usize = 0,
    new_owner: Grantee = .{},
    cascade: bool = false,
};
pub const CreateEnum = struct { name: Qualified, labels: Span };
pub const CreateComposite = struct { name: Qualified, fields: Span };
/// CREATE TYPE name AS RANGE (SUBTYPE = type [, SUBTYPE_OPCLASS = name]
/// [, COLLATION = name] [, CANONICAL = name] [, SUBTYPE_DIFF = name]
/// [, MULTIRANGE_TYPE_NAME = name]) (range types lane). `subtype` spans
/// the subtype's type text; the other options are (qualified) names.
pub const CreateRange = struct {
    name: Qualified = .{},
    subtype: ?Span = null,
    opclass: ?Qualified = null,
    collation: ?Qualified = null,
    canonical: ?Qualified = null,
    diff: ?Qualified = null,
    multirange: ?Qualified = null,
    /// The first option attribute no range type takes (42601 "type
    /// attribute ... not recognized"), empty when none.
    unknown: Span = .{},
};
/// CREATE TYPE name [( attribute [= value] [, ...] )] (DefineType; round 4,
/// ddl lane): `body` spans the parenthesized list, empty for a shell type
/// (baseAttributes reads it).
pub const CreateBase = struct { name: Qualified = .{}, body: Span = .{} };

/// One attribute of a base type definition: its name token (`quoted`: a
/// quoted identifier, never recognized) and its value's source text (len
/// 0: none; `string`: one string literal, quotes excluded).
pub const BaseAttribute = struct { name: Span = .{}, quoted: bool = false, value: Span = .{}, string: bool = false };
pub const base_attribute_capacity: usize = 32;

/// The attributes of CREATE TYPE name (...) whose list `body` spans.
pub fn baseAttributes(source: []const u8, body: Span, out: []BaseAttribute) Error!usize {
    var p: Parser = .{ .tokens = .{ .source = source[0 .. body.start + body.len], .text_limit = source.len, .dialect = .postgres }, .source = source, .name_bytes = lexer.identifier_bytes };
    p.tokens.position = body.start;
    try p.advance();
    return p.baseList(out);
}

/// One ALTER TYPE attribute action (B11 wave 6, records lane): ADD
/// ATTRIBUTE (`type_span`: the attribute name and its type), DROP ATTRIBUTE
/// [IF EXISTS], ALTER ATTRIBUTE ... [SET DATA] TYPE (`type_span`: the type)
/// and RENAME ATTRIBUTE ... TO; CASCADE / RESTRICT are accepted (typed
/// tables do not exist here).
pub const AttributeAction = struct {
    kind: enum { add, drop, alter, rename } = .add,
    name: Ident = .{},
    new_name: Ident = .{},
    type_span: Span = .{},
    if_exists: bool = false,
    /// CASCADE: typed tables of the type are altered too (else 2BP01).
    cascade: bool = false,
};
/// ALTER TYPE name { action [, ...] | RENAME TO | OWNER TO | SET SCHEMA }
/// (records lane), and an enum's ADD VALUE [IF NOT EXISTS] 'v' [BEFORE |
/// AFTER 'w'] and RENAME VALUE 'v' TO 'w' (domains lane: `label`,
/// `new_label`, `neighbor`; string literals decoded at execution).
pub const AlterType = struct {
    name: Qualified = .{},
    /// set_options: ALTER TYPE name SET (attribute = value, ...) of a base
    /// type (round 4, ddl lane), its list's span in `label` (start, len).
    form: enum { attributes, rename, owner, schema, add_value, rename_value, set_options } = .attributes,
    actions: [list_capacity]AttributeAction = @splat(.{}),
    count: usize = 0,
    new_name: Ident = .{},
    owner: Grantee = .{},
    label: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    new_label: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    neighbor: ?lexer.Quoted = null,
    before: bool = false,
    if_not_exists: bool = false,
};
pub const DropTypes = struct { names: [list_capacity]Qualified = @splat(.{}), count: usize = 0, if_exists: bool = false,
    /// DROP TYPE ... CASCADE (composite lane: dependents decide).
    cascade: bool = false };

/// CREATE / ALTER / DROP COLLATION (B11 wave 6, collations lane).
pub const CollationOptionValue = struct {
    kind: enum { absent, bare, name, string, number } = .absent,
    name: Ident = .{},
    string: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    span: Span = .{},
};
pub const CreateCollation = struct {
    name: Qualified = .{},
    if_not_exists: bool = false,
    /// FROM existing_collation (or the `from` option).
    from: ?Qualified = null,
    from_value: CollationOptionValue = .{},
    provider: CollationOptionValue = .{},
    locale: CollationOptionValue = .{},
    lc_collate: CollationOptionValue = .{},
    lc_ctype: CollationOptionValue = .{},
    deterministic: CollationOptionValue = .{},
    rules: CollationOptionValue = .{},
    version: CollationOptionValue = .{},
    /// DefineCollation's option loop, in list order: the first attribute
    /// it does not know (42601 "collation attribute ... not recognized")
    /// or the first one given twice (errorConflictingDefElem), at its key.
    bad_option: enum { none, unknown, repeat } = .none,
    bad_name: Ident = .{},
};
pub const AlterCollationAction = enum { rename, owner, set_schema, refresh_version };
/// ALTER TEXT SEARCH DICTIONARY (options) and ALTER TEXT SEARCH
/// CONFIGURATION ... MAPPING (types lane round 5).
pub const TextSearchAction = enum { none, dictionary_options, add_mapping, alter_mapping, replace_mapping, drop_mapping };
pub const AlterCollation = struct {
    name: Qualified = .{},
    action: AlterCollationAction = .rename,
    new_name: Ident = .{},
    owner: Grantee = .{},
};

pub const Statement = union(enum) {
    create_role: RoleSpec,
    alter_role: RoleSpec,
    drop_role: Drop,
    grant: Grant,
    revoke: Grant,
    create_policy: Policy,
    alter_policy: Policy,
    drop_policy: Policy,
    table_security: TableSecurity,
    alter_schema_owner: struct { name: Ident, owner: Grantee },
    alter_schema_rename: struct { name: Ident, new_name: Ident },
    alter_large_object_owner: struct { oid: u32, owner: Grantee },
    alter_large_object_defaults: LargeObjectDefaults,
    comment: Comment,
    create_fdw: Fdw,
    drop_fdw: Drop,
    create_tablespace: Tablespace,
    drop_tablespace: DropTablespace,
    /// ALTER DATABASE (round 22, databases lane); CREATE and DROP DATABASE
    /// belong to the server's cluster (Parser.parseDatabaseCommand).
    alter_database: AlterDatabase,
    /// CREATE / DROP ACCESS METHOD (round 14, near lane).
    create_access_method: AccessMethod,
    drop_access_method: Drop,
    /// Subscriptions and transforms (round 21, security lane).
    create_subscription: Subscription,
    drop_subscription: Drop,
    create_transform: Transform,
    drop_transform: Transform,
    /// ALTER FOREIGN DATA WRAPPER / SERVER (round 6, catalog lane).
    alter_foreign: AlterForeign,
    /// CREATE / ALTER / DROP USER MAPPING (round 6, catalog lane).
    create_user_mapping: UserMapping,
    alter_user_mapping: UserMapping,
    drop_user_mapping: UserMapping,
    create_server: Server,
    drop_server: Drop,
    /// DROP FOREIGN TABLE (round 11, deps lane): no foreign table can be
    /// created, so each name is missing or another kind of relation.
    drop_foreign_table: DropTypes,
    create_publication: Publication,
    drop_publication: Drop,
    create_statistics: Statistics,
    alter_statistics: AlterStatistics,
    drop_statistics: DropTypes,
    create_extension: CreateExtension,
    create_domain: CreateDomain,
    drop_domain: DropTypes,
    alter_domain: AlterDomain,
    create_enum: CreateEnum,
    create_composite: CreateComposite,
    /// Range types lane.
    create_range: CreateRange,
    /// Round 4 (ddl lane): CREATE TYPE name (a shell type) and CREATE TYPE
    /// name (attribute = value, ...) (a base type).
    create_base: CreateBase,
    drop_type: DropTypes,
    create_collation: CreateCollation,
    alter_collation: AlterCollation,
    drop_collation: DropTypes,
    drop_owned: Owned,
    reassign_owned: Owned,
    /// B11 wave 6 (records lane).
    alter_type: AlterType,
    /// B11 wave 7 (functions lane).
    drop_extension: Drop,
    /// DDL-objects lane: operator families and classes, text search
    /// objects, conversions and languages.
    create_ddl_object: DdlObject,
    alter_ddl_object: DdlObject,
    drop_ddl_objects: DropDdlObjects,
    /// CREATE / ALTER / DROP EVENT TRIGGER.
    event_trigger: EventTrigger,
};

pub const EventTriggerAction = enum { create, enable, disable, owner, rename, drop };
pub const event_filter_capacity: usize = 4;

/// CREATE EVENT TRIGGER name ON event [WHEN variable IN (value, ...)
/// [AND ...]] EXECUTE { FUNCTION | PROCEDURE } function(); ALTER EVENT
/// TRIGGER name { ENABLE [REPLICA | ALWAYS] | DISABLE | OWNER TO role |
/// RENAME TO name }; DROP EVENT TRIGGER [IF EXISTS] name [CASCADE |
/// RESTRICT].
pub const EventTrigger = struct {
    action: EventTriggerAction = .create,
    name: Ident = .{},
    event: Ident = .{},
    function: Qualified = .{},
    /// WHEN variables in order; each value names its filter.
    filters: [event_filter_capacity]Ident = @splat(.{}),
    filter_count: usize = 0,
    values: [list_capacity]lexer.Quoted = @splat(.{ .start = 0, .end = 0, .len = 0 }),
    value_filters: [list_capacity]u8 = @splat(0),
    value_count: usize = 0,
    /// evtenabled for ENABLE (O, R or A).
    enabled: u8 = 'O',
    owner: Grantee = .{},
    new_name: Ident = .{},
    if_exists: bool = false,
    cascade: bool = false,
};

/// One `key = value` of a definition list (CREATE TEXT SEARCH ...).
pub const DefItem = struct {
    key: Ident = .{},
    value: Qualified = .{},
    string: ?lexer.Quoted = null,
    has_value: bool = false,
    /// A numeric value (T_Integer / T_Float): its source text.
    number: ?Span = null,
};
pub const def_capacity: usize = 8;

/// CREATE / ALTER of a DDL-objects lane object (and ALTER STATISTICS
/// RENAME / OWNER / SET SCHEMA).
pub const DdlObject = struct {
    kind: Kind = .opfamily,
    name: Qualified = .{},
    /// USING access method (operator families and classes).
    method: Ident = .{},
    if_not_exists: bool = false,
    /// CREATE OPERATOR CLASS ... DEFAULT; CREATE DEFAULT CONVERSION;
    /// CREATE TRUSTED LANGUAGE.
    is_default: bool = false,
    or_replace: bool = false,
    /// CREATE OPERATOR CLASS ... FOR TYPE (raw type text) [FAMILY f].
    for_type: Span = .{},
    family: ?Qualified = null,
    items: [def_capacity]DefItem = @splat(.{}),
    item_count: usize = 0,
    /// CREATE CONVERSION ... FOR 'source' TO 'target' FROM function.
    source_encoding: ?lexer.Quoted = null,
    target_encoding: ?lexer.Quoted = null,
    function: Qualified = .{},
    /// ALTER: RENAME TO / OWNER TO / SET SCHEMA.
    action: AlterCollationAction = .rename,
    new_name: Ident = .{},
    owner: Grantee = .{},
    text_search: TextSearchAction = .none,
    /// ALTER TEXT SEARCH CONFIGURATION ... MAPPING: the token types (FOR
    /// ...), the dictionaries (WITH ...; REPLACE old WITH new uses the
    /// first two) and DROP's IF EXISTS.
    tokens: [mapping_capacity]Ident = @splat(.{}),
    token_count: usize = 0,
    dicts: [mapping_capacity]Qualified = @splat(.{}),
    dict_count: usize = 0,
    if_exists: bool = false,
};
pub const mapping_capacity: usize = 24;

pub const DropDdlObjects = struct {
    kind: Kind = .opfamily,
    names: [list_capacity]Qualified = @splat(.{}),
    methods: [list_capacity]Ident = @splat(.{}),
    count: usize = 0,
    if_exists: bool = false,
    cascade: bool = false,
};

// ---- parser -------------------------------------------------------------------

/// Parses one catalog-object statement; null when `source` is some other
/// statement (nothing is reported then: the main parser takes it).
/// Recognized but unsupported forms are 0A000; malformed ones 42601.
pub fn parse(source: []const u8, comptime name_bytes: usize, comptime text_bytes: usize) Error!?Statement {
    return parseWithDialect(source, name_bytes, text_bytes, .postgres);
}

pub fn parseWithDialect(source: []const u8, comptime name_bytes: usize, comptime text_bytes: usize, dialect: types.Dialect) Error!?Statement {
    var lookahead: lexer.Token = .{};
    return parseLookahead(source, name_bytes, text_bytes, dialect, &lookahead);
}

/// parseWithDialect that leaves the token being read when a syntax error
/// was found in `lookahead` (gram.y reports that token's position).
pub fn parseLookahead(source: []const u8, comptime name_bytes: usize, comptime text_bytes: usize, dialect: types.Dialect, lookahead: *lexer.Token) Error!?Statement {
    var p: Parser = .{ .tokens = .{ .source = source, .text_limit = text_bytes, .dialect = dialect }, .source = source, .name_bytes = name_bytes };
    defer lookahead.* = p.current;
    return parseStatement(&p, source, dialect);
}

fn parseStatement(p: *Parser, source: []const u8, dialect: types.Dialect) Error!?Statement {
    try p.advance();
    if (try p.take("create")) {
        if (dialect == .postgres and p.word("event")) return .{ .event_trigger = try p.eventTrigger(.create) };
        if (dialect == .postgres and try p.take("collation")) return .{ .create_collation = try p.createCollation() };
        if (dialect == .postgres) if (try p.createTransform()) |transform| return .{ .create_transform = transform };
        if (dialect == .postgres) if (try p.createDdlObject()) |object| return .{ .create_ddl_object = object };
        if (try p.take("domain")) return .{ .create_domain = try p.createDomain() };
        if (try p.take("type")) {
            // Enum literals are checked against the PostgreSQL label limit
            // after decoding, independently of expression text capacity.
            p.tokens.text_limit = source.len;
            return try p.createType();
        }
        if (try p.take("role")) return .{ .create_role = try p.roleSpec(.role, true) };
        if (p.word("user")) {
            try p.advance();
            if (try p.take("mapping")) return .{ .create_user_mapping = try p.userMapping(.create) };
            return .{ .create_role = try p.roleSpec(.user, true) };
        }
        if (try p.take("group")) return .{ .create_role = try p.roleSpec(.group, true) };
        if (try p.take("policy")) return .{ .create_policy = try p.policy(.create) };
        if (try p.take("foreign")) {
            if (try p.take("data")) {
                try p.expect("wrapper");
                return .{ .create_fdw = try p.fdw() };
            }
            // CREATE FOREIGN TABLE is the statement parser's.
            if (p.word("table")) return if (dialect == .postgres) null else error.UnsupportedStatement;
            return error.Syntax;
        }
        if (try p.take("server")) return .{ .create_server = try p.server() };
        if (dialect == .postgres and try p.take("tablespace")) return .{ .create_tablespace = try p.tablespace() };
        if (dialect == .postgres and try p.take("access")) {
            try p.expect("method");
            var out: AccessMethod = .{ .name = try p.ident() };
            try p.expect("type");
            if (try p.take("table")) out.table = true else try p.expect("index");
            try p.expect("handler");
            out.handler = try p.qualified();
            try p.finish();
            return .{ .create_access_method = out };
        }
        if (try p.take("publication")) return .{ .create_publication = try p.publication() };
        if (dialect == .postgres and try p.take("statistics")) return .{ .create_statistics = try p.statistics() };
        if (dialect == .postgres and try p.take("subscription")) return .{ .create_subscription = try p.subscription() };
        if (try p.take("extension")) {
            var out: CreateExtension = .{ .if_not_exists = try p.ifNotExists() };
            out.name = try p.ident();
            _ = try p.take("with");
            while (!p.atEnd()) {
                if (try p.take("schema")) {
                    out.schema = try p.ident();
                } else if (try p.take("version")) {
                    if (p.current.kind == .string) out.version = try p.string() else out.version_name = try p.ident();
                } else if (try p.take("cascade")) {
                    out.cascade = true;
                } else return error.Syntax;
            }
            try p.finish();
            return .{ .create_extension = out };
        }
        return null;
    }
    if (try p.take("alter")) {
        if (dialect == .postgres and p.word("event")) return .{ .event_trigger = try p.eventTrigger(.enable) };
        if (dialect == .postgres and try p.take("default")) {
            try p.expect("privileges");
            return .{ .alter_large_object_defaults = try p.largeObjectDefaults() };
        }
        if (dialect == .postgres and try p.take("large")) {
            try p.expect("object");
            const oid = try p.objectId();
            try p.expect("owner");
            try p.expect("to");
            const owner = try p.grantee();
            if (owner.kind == .public) return error.Syntax;
            try p.finish();
            return .{ .alter_large_object_owner = .{ .oid = oid, .owner = owner } };
        }
        // ALTER FOREIGN DATA WRAPPER / SERVER (round 6, catalog lane);
        // ALTER FOREIGN TABLE belongs to the main parser.
        if (dialect == .postgres and p.word("foreign")) {
            var probe = p.*;
            try probe.advance();
            if (try probe.take("data")) {
                try probe.expect("wrapper");
                p.* = probe;
                return .{ .alter_foreign = try p.alterForeign(.fdw) };
            }
            return null;
        }
        if (dialect == .postgres and try p.take("server")) return .{ .alter_foreign = try p.alterForeign(.server) };
        if (dialect == .postgres and try p.take("subscription")) return .{ .alter_foreign = try p.alterForeign(.subscription) };
        if (dialect == .postgres and try p.take("database")) return .{ .alter_database = try p.alterDatabase() };
        if (dialect == .postgres and try p.take("schema")) {
            const name = try p.ident();
            if (try p.take("rename")) {
                try p.expect("to");
                const new_name = try p.ident();
                if (!p.atEnd()) return error.Syntax;
                return .{ .alter_schema_rename = .{ .name = name, .new_name = new_name } };
            }
            if (!try p.take("owner")) return error.Syntax;
            try p.expect("to");
            const owner = try p.grantee();
            if (owner.kind == .public or !p.atEnd()) return error.Syntax;
            return .{ .alter_schema_owner = .{ .name = name, .owner = owner } };
        }
        if (dialect == .postgres and try p.take("statistics")) {
            if (try p.alterDdlTail(.statistics)) |object| return .{ .alter_ddl_object = object };
            return .{ .alter_statistics = try p.alterStatistics() };
        }
        if (dialect == .postgres) if (try p.ddlKindWords()) |kind| return .{ .alter_ddl_object = (try p.alterDdlTail(kind)) orelse return error.Syntax };
        if (dialect == .postgres and try p.take("collation")) return .{ .alter_collation = try p.alterCollation() };
        if (dialect == .postgres and try p.take("type")) return .{ .alter_type = try p.alterType() };
        if (dialect == .postgres and try p.take("domain")) return .{ .alter_domain = try p.alterDomain() };
        if (dialect == .postgres and try p.take("type")) {
            // Enum values and type identity (domains lane); other ALTER
            // TYPE forms stay 0A000.
            p.tokens.text_limit = source.len;
            return .{ .alter_type = try p.alterType() };
        }
        if (p.word("domain") or p.word("type")) return error.UnsupportedStatement;
        if (dialect == .postgres and p.word("group")) if (try p.alterGroupMembers()) |statement| return statement;
        if (dialect == .postgres and p.word("user")) {
            var probe = p.*;
            try probe.advance();
            if (try probe.take("mapping")) {
                p.* = probe;
                return .{ .alter_user_mapping = try p.userMapping(.alter) };
            }
        }
        if (try p.take("role") or try p.take("user") or try p.take("group")) return .{ .alter_role = try p.roleSpec(.role, false) };
        if (try p.take("policy")) return .{ .alter_policy = try p.policy(.alter) };
        if (try p.take("table")) return p.tableSecurity();
        // ALTER SEQUENCE / VIEW / MATERIALIZED VIEW ... OWNER TO (other
        // forms belong to the main parser).
        if (dialect == .postgres) {
            const relkind: u8 = if (try p.take("sequence")) 'S' else if (try p.take("view")) 'v' else if (try p.take("materialized")) blk: {
                if (!try p.take("view")) return null;
                break :blk 'm';
            } else return null;
            return p.relationOwner(relkind);
        }
        return null;
    }
    if (dialect == .postgres and try p.take("reassign")) {
        try p.expect("owned");
        var out: Owned = .{};
        try p.ownedRoles(&out);
        try p.expect("to");
        out.new_owner = try p.grantee();
        try p.finish();
        return .{ .reassign_owned = out };
    }
    if (try p.take("drop")) {
        if (dialect == .postgres and p.word("event")) return .{ .event_trigger = try p.eventTrigger(.drop) };
        if (dialect == .postgres and try p.take("owned")) {
            var out: Owned = .{};
            try p.ownedRoles(&out);
            out.cascade = try p.dropBehavior();
            try p.finish();
            return .{ .drop_owned = out };
        }
        if (dialect == .postgres and try p.take("statistics")) return .{ .drop_statistics = try p.dropQualifiedList() };
        if (dialect == .postgres) if (try p.ddlKindWords()) |kind| return .{ .drop_ddl_objects = try p.dropDdlObjects(kind) };
        if (dialect == .postgres and try p.take("collation")) return .{ .drop_collation = try p.dropQualifiedList() };
        if (try p.take("domain")) return .{ .drop_domain = try p.dropQualifiedList() };
        if (try p.take("type")) return .{ .drop_type = try p.dropQualifiedList() };
        if (dialect == .postgres and p.word("user")) {
            var probe = p.*;
            try probe.advance();
            if (try probe.take("mapping")) {
                p.* = probe;
                return .{ .drop_user_mapping = try p.userMapping(.drop) };
            }
        }
        if (try p.take("role") or try p.take("user") or try p.take("group")) return .{ .drop_role = try p.dropList() };
        if (try p.take("policy")) return .{ .drop_policy = try p.policy(.drop) };
        if (try p.take("foreign")) {
            if (try p.take("data")) {
                try p.expect("wrapper");
                return .{ .drop_fdw = try p.dropList() };
            }
            if (p.word("table")) {
                if (dialect != .postgres) return error.UnsupportedStatement;
                try p.advance();
                return .{ .drop_foreign_table = try p.dropQualifiedList() };
            }
            return error.Syntax;
        }
        if (try p.take("server")) return .{ .drop_server = try p.dropList() };
        if (dialect == .postgres and try p.take("tablespace")) {
            var out: DropTablespace = .{ .if_exists = try p.ifExists() };
            out.name = try p.ident();
            try p.finish();
            return .{ .drop_tablespace = out };
        }
        if (dialect == .postgres and try p.take("access")) {
            try p.expect("method");
            return .{ .drop_access_method = try p.dropList() };
        }
        if (try p.take("publication")) return .{ .drop_publication = try p.dropList() };
        if (try p.take("extension")) return .{ .drop_extension = try p.dropList() };
        if (dialect == .postgres and try p.take("subscription")) {
            var out: Drop = .{ .if_exists = try p.ifExists(), .count = 1 };
            out.names[0] = try p.ident();
            out.cascade = try p.dropBehavior();
            try p.finish();
            return .{ .drop_subscription = out };
        }
        if (dialect == .postgres and try p.take("transform")) {
            var out: Transform = .{ .if_exists = try p.ifExists() };
            try p.transformTarget(&out);
            out.cascade = try p.dropBehavior();
            try p.finish();
            return .{ .drop_transform = out };
        }
        return null;
    }
    if (try p.take("grant")) return .{ .grant = try p.grant(false, dialect == .postgres, false) };
    if (try p.take("revoke")) return .{ .revoke = try p.grant(true, dialect == .postgres, false) };
    if (try p.take("comment")) return .{ .comment = try p.comment(dialect == .postgres) };
    return null;
}

const Parser = struct {
    tokens: lexer.Tokenizer,
    current: lexer.Token = .{},
    source: []const u8,
    name_bytes: usize,

    fn advance(self: *Parser) Error!void {
        self.current = try self.tokens.next();
    }

    /// An unquoted word spelled `expected` (any case).
    fn word(self: *const Parser, comptime expected: []const u8) bool {
        return self.current.kind == .word and types.keyword(self.current.raw(self.source), expected);
    }

    fn take(self: *Parser, comptime expected: []const u8) Error!bool {
        if (!self.word(expected)) return false;
        try self.advance();
        return true;
    }

    fn expect(self: *Parser, comptime expected: []const u8) Error!void {
        if (!try self.take(expected)) return error.Syntax;
    }

    fn symbol(self: *const Parser, wanted: lexer.Symbol) bool {
        return self.current.kind == .symbol and self.current.symbol == wanted;
    }

    fn takeSymbol(self: *Parser, wanted: lexer.Symbol) Error!bool {
        if (!self.symbol(wanted)) return false;
        try self.advance();
        return true;
    }

    fn expectSymbol(self: *Parser, wanted: lexer.Symbol) Error!void {
        if (!try self.takeSymbol(wanted)) return error.Syntax;
    }

    fn atEnd(self: *const Parser) bool {
        return self.current.kind == .end or self.symbol(.semicolon);
    }

    fn finish(self: *Parser) Error!void {
        _ = try self.takeSymbol(.semicolon);
        if (self.current.kind != .end) return error.Syntax;
    }

    /// A name: a quoted identifier, or a word that is not reserved.
    fn ident(self: *Parser) Error!Ident {
        const token = self.current;
        if (token.kind == .quoted_word) {
            if (token.len > self.name_bytes) return error.NameCapacity;
            try self.advance();
            return .{ .span = .{ .start = token.start, .len = token.end - token.start }, .quoted = true, .len = token.len };
        }
        if (token.kind != .word or lexer.reserved(token.keyword)) return error.Syntax;
        if (token.len > self.name_bytes) return error.NameCapacity;
        try self.advance();
        return .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
    }

    fn qualified(self: *Parser) Error!Qualified {
        var out: Qualified = .{ .name = try self.ident() };
        if (try self.takeSymbol(.dot)) {
            out.schema = out.name;
            out.has_schema = true;
            out.name = try self.ident();
        }
        return out;
    }

    fn string(self: *Parser) Error!lexer.Quoted {
        if (self.current.kind != .string) return error.Syntax;
        const out = self.current.quoted();
        try self.advance();
        return out;
    }

    fn ifExists(self: *Parser) Error!bool {
        if (!self.word("if")) return false;
        try self.advance();
        try self.expect("exists");
        return true;
    }

    /// The rest of CREATE / ALTER / DROP EVENT TRIGGER (at EVENT); `kind`
    /// is .create, .drop, or .enable for any ALTER.
    fn eventTrigger(self: *Parser, kind: EventTriggerAction) Error!EventTrigger {
        try self.expect("event");
        try self.expect("trigger");
        var out: EventTrigger = .{ .action = kind };
        switch (kind) {
            .create => {
                out.name = try self.ident();
                try self.expect("on");
                out.event = try self.label();
                if (try self.take("when")) while (true) {
                    if (out.filter_count == event_filter_capacity) return error.ProgramLimitExceeded;
                    out.filters[out.filter_count] = try self.ident();
                    try self.expect("in");
                    try self.expectSymbol(.lparen);
                    while (true) {
                        if (out.value_count == list_capacity) return error.ProgramLimitExceeded;
                        out.values[out.value_count] = try self.string();
                        out.value_filters[out.value_count] = @intCast(out.filter_count);
                        out.value_count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    out.filter_count += 1;
                    if (!try self.take("and")) break;
                };
                try self.expect("execute");
                if (!try self.take("function")) try self.expect("procedure");
                out.function = try self.qualified();
                try self.expectSymbol(.lparen);
                try self.expectSymbol(.rparen);
            },
            .drop => {
                out.if_exists = try self.ifExists();
                out.name = try self.ident();
                out.cascade = try self.dropBehavior();
            },
            else => {
                out.name = try self.ident();
                if (try self.take("enable")) {
                    out.action = .enable;
                    out.enabled = if (try self.take("replica")) 'R' else if (try self.take("always")) 'A' else 'O';
                } else if (try self.take("disable")) {
                    out.action = .disable;
                    out.enabled = 'D';
                } else if (try self.take("owner")) {
                    try self.expect("to");
                    out.action = .owner;
                    out.owner = try self.grantee();
                    if (out.owner.kind == .public) return error.Syntax;
                } else if (try self.take("rename")) {
                    try self.expect("to");
                    out.action = .rename;
                    out.new_name = try self.ident();
                } else return error.Syntax;
            },
        }
        try self.finish();
        return out;
    }

    /// ColLabel: any word, reserved or not, or a quoted identifier.
    fn label(self: *Parser) Error!Ident {
        const token = self.current;
        if (token.kind != .word and token.kind != .quoted_word) return error.Syntax;
        if (token.len > self.name_bytes) return error.NameCapacity;
        try self.advance();
        if (token.kind == .quoted_word) return .{ .span = .{ .start = token.start, .len = token.end - token.start }, .quoted = true, .len = token.len };
        return .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
    }

    fn ifNotExists(self: *Parser) Error!bool {
        if (!self.word("if")) return false;
        try self.advance();
        try self.expect("not");
        try self.expect("exists");
        return true;
    }

    fn dropBehavior(self: *Parser) Error!bool {
        if (try self.take("cascade")) return true;
        _ = try self.take("restrict");
        return false;
    }

    fn domainInteger(self: *Parser) Error!i64 {
        const negative = try self.takeSymbol(.minus);
        if (!negative) _ = try self.takeSymbol(.plus);
        if (self.current.kind != .integer) return error.UnsupportedStatement;
        const magnitude = self.current.integer;
        const limit: u64 = if (negative) 0x8000000000000000 else 0x7fffffffffffffff;
        if (magnitude > limit) return error.NumericValueOutOfRange;
        try self.advance();
        return if (negative) @bitCast(0 -% magnitude) else @intCast(magnitude);
    }

    fn domainComparison(self: *Parser) Error!DomainComparison {
        if (self.current.kind != .symbol) return error.UnsupportedStatement;
        const op: DomainComparison = switch (self.current.symbol) {
            .eq => .eq, .ne => .ne, .lt => .lt, .le => .le, .gt => .gt, .ge => .ge,
            else => return error.UnsupportedStatement,
        };
        try self.advance();
        return op;
    }

    /// CREATE DOMAIN name: the rest of the statement is its body.
    fn createDomain(self: *Parser) Error!CreateDomain {
        const name = try self.qualified();
        const start = self.current.start - self.current.prefix;
        var end = start;
        while (!self.atEnd()) {
            end = self.current.end + self.current.suffix;
            try self.advance();
        }
        try self.finish();
        if (end == start) return error.Syntax;
        return .{ .name = name, .body = .{ .start = start, .len = end - start } };
    }

    /// The rest of the statement as a span (SET DEFAULT's expression).
    fn rest(self: *Parser) Error!Span {
        const start = self.current.start - self.current.prefix;
        var end = start;
        while (!self.atEnd()) {
            end = self.current.end + self.current.suffix;
            try self.advance();
        }
        try self.finish();
        if (end == start) return error.Syntax;
        return .{ .start = start, .len = end - start };
    }

    /// ALTER DOMAIN name action (PostgreSQL's AlterDomainStmt forms).
    fn alterDomain(self: *Parser) Error!AlterDomain {
        var out: AlterDomain = .{ .name = try self.qualified(), .action = .drop_default };
        if (try self.take("set")) {
            if (try self.take("default")) {
                out.action = .{ .set_default = try self.rest() };
                return out;
            }
            if (try self.take("not")) {
                try self.expect("null");
                out.action = .set_not_null;
            } else if (try self.take("schema")) {
                out.action = .{ .set_schema = try self.ident() };
            } else return error.Syntax;
        } else if (try self.take("drop")) {
            if (try self.take("default")) {
                out.action = .drop_default;
            } else if (try self.take("not")) {
                try self.expect("null");
                out.action = .drop_not_null;
            } else if (try self.take("constraint")) {
                const conditional = try self.ifExists();
                out.action = .{ .drop_constraint = .{ .name = try self.ident(), .if_exists = conditional, .cascade = try self.dropBehavior() } };
            } else return error.Syntax;
        } else if (try self.take("add")) {
            var name: ?Ident = null;
            if (try self.take("constraint")) name = try self.ident();
            if (try self.take("check")) {
                const check = try self.parenthesized();
                var not_valid = false;
                const attribute_at: u32 = @intCast(self.current.start);
                if (self.word("enforced")) {
                    out.action = .{ .add_constraint = .{ .name = name, .check = check, .enforced_at = attribute_at } };
                    return out;
                }
                if (try self.take("not")) {
                    if (self.word("enforced")) {
                        out.action = .{ .add_constraint = .{ .name = name, .check = check, .enforced_at = attribute_at, .not_enforced = true } };
                        return out;
                    }
                    try self.expect("valid");
                    not_valid = true;
                } else if (self.word("no")) return error.InvalidObjectDefinition;
                out.action = .{ .add_constraint = .{ .name = name, .check = check, .not_valid = not_valid } };
            } else if (try self.take("not")) {
                try self.expect("null");
                var not_valid = false;
                if (try self.take("not")) {
                    try self.expect("valid");
                    not_valid = true;
                }
                out.action = .{ .add_constraint = .{ .name = name, .not_valid = not_valid } };
            } else if (self.word("unique") or self.word("primary") or self.word("exclude") or self.word("foreign") or self.word("references")) {
                return error.Syntax;
            } else return error.Syntax;
        } else if (try self.take("validate")) {
            try self.expect("constraint");
            out.action = .{ .validate_constraint = try self.ident() };
        } else if (try self.take("rename")) {
            if (try self.take("constraint")) {
                const from = try self.ident();
                try self.expect("to");
                out.action = .{ .rename_constraint = .{ .from = from, .to = try self.ident() } };
            } else {
                try self.expect("to");
                out.action = .{ .rename = try self.ident() };
            }
        } else if (try self.take("owner")) {
            try self.expect("to");
            const owner = try self.grantee();
            if (owner.kind == .public) return error.Syntax;
            out.action = .{ .owner = owner };
        } else return error.Syntax;
        try self.finish();
        return out;
    }

    /// CREATE COLLATION [IF NOT EXISTS] name (option [= value] [, ...]) |
    /// FROM existing (gram.y CreateCollationStmt / def_list). Options are
    /// checked for duplicates and names here (42601); their values are the
    /// engine's to check.
    fn createCollation(self: *Parser) Error!CreateCollation {
        var out: CreateCollation = .{ .if_not_exists = try self.ifNotExists() };
        out.name = try self.qualified();
        if (try self.take("from")) {
            out.from = try self.qualified();
            try self.finish();
            return out;
        }
        try self.expectSymbol(.lparen);
        while (true) {
            if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
            var option: [16]u8 = undefined;
            const raw = self.current.raw(self.source);
            const quoted = self.current.kind == .quoted_word;
            const option_len = @min(raw.len, option.len);
            for (raw[0..option_len], 0..) |byte, index| option[index] = if (quoted) byte else types.lower(byte);
            const known = option_len == raw.len;
            const name = option[0..option_len];
            const key = try self.anyName();
            // The grammar takes any key; DefineCollation refuses the first
            // unknown or repeated one in list order (recorded, the list is
            // still parsed).
            var ignored: CollationOptionValue = .{};
            const found: ?*CollationOptionValue = if (!known) null else if (types.same(name, "provider")) &out.provider else if (types.same(name, "locale")) &out.locale else if (types.same(name, "lc_collate")) &out.lc_collate else if (types.same(name, "lc_ctype")) &out.lc_ctype else if (types.same(name, "deterministic")) &out.deterministic else if (types.same(name, "rules")) &out.rules else if (types.same(name, "version")) &out.version else if (types.same(name, "from")) &out.from_value else null;
            const slot: *CollationOptionValue = if (found) |known_slot| blk: {
                if (known_slot.kind == .absent) break :blk known_slot;
                if (out.bad_option == .none) {
                    out.bad_option = .repeat;
                    out.bad_name = key;
                }
                break :blk &ignored;
            } else blk: {
                if (out.bad_option == .none) {
                    out.bad_option = .unknown;
                    out.bad_name = key;
                }
                break :blk &ignored;
            };
            slot.* = .{ .kind = .bare };
            if (try self.takeSymbol(.eq)) {
                const token = self.current;
                switch (token.kind) {
                    // def_arg: any word, reserved ones (true, false) too.
                    .word => {
                        if (token.len > self.name_bytes) return error.NameCapacity;
                        slot.* = .{ .kind = .name, .name = .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len } };
                        try self.advance();
                    },
                    .quoted_word => slot.* = .{ .kind = .name, .name = try self.ident() },
                    .string => slot.* = .{ .kind = .string, .string = try self.string() },
                    .integer, .decimal => {
                        slot.* = .{ .kind = .number, .span = .{ .start = token.start, .len = token.end - token.start } };
                        try self.advance();
                    },
                    .symbol => {
                        // A signed number (def_arg NumericOnly).
                        if (!self.symbol(.minus) and !self.symbol(.plus)) return error.Syntax;
                        const start = token.start;
                        try self.advance();
                        if (self.current.kind != .integer and self.current.kind != .decimal) return error.Syntax;
                        slot.* = .{ .kind = .number, .span = .{ .start = start, .len = self.current.end - start } };
                        try self.advance();
                    },
                    else => return error.Syntax,
                }
            }
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
        try self.finish();
        return out;
    }

    /// Any word or quoted identifier, reserved or not (definition keys
    /// and values such as `end` or `default`).
    fn anyName(self: *Parser) Error!Ident {
        const token = self.current;
        if (token.kind == .quoted_word) return self.ident();
        if (token.kind != .word) return error.Syntax;
        if (token.len > self.name_bytes) return error.NameCapacity;
        try self.advance();
        return .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
    }

    /// The object words after CREATE / ALTER / DROP: OPERATOR FAMILY,
    /// OPERATOR CLASS, TEXT SEARCH PARSER | TEMPLATE | DICTIONARY |
    /// CONFIGURATION, CONVERSION, [PROCEDURAL] LANGUAGE. Null (nothing
    /// taken) for anything else.
    fn ddlKindWords(self: *Parser) Error!?Kind {
        if (self.word("operator")) {
            var probe = self.*;
            try probe.advance();
            if (probe.word("family")) {
                try probe.advance();
                self.* = probe;
                return .opfamily;
            }
            if (probe.word("class")) {
                try probe.advance();
                self.* = probe;
                return .opclass;
            }
            return null;
        }
        if (self.word("text")) {
            var probe = self.*;
            try probe.advance();
            if (!probe.word("search")) return null;
            try probe.advance();
            const kind: Kind = if (probe.word("parser")) .ts_parser else if (probe.word("template")) .ts_template else if (probe.word("dictionary")) .ts_dict else if (probe.word("configuration")) .ts_config else return error.Syntax;
            try probe.advance();
            self.* = probe;
            return kind;
        }
        if (try self.take("conversion")) return .conversion;
        if (try self.take("language")) return .language;
        if (self.word("procedural")) {
            try self.advance();
            try self.expect("language");
            return .language;
        }
        return null;
    }

    /// A `( key = value [, ...] )` definition list.
    fn definitionList(self: *Parser, out: *DdlObject) Error!void {
        try self.expectSymbol(.lparen);
        while (true) {
            if (out.item_count == def_capacity) return error.ProgramLimitExceeded;
            var item: DefItem = .{ .key = try self.anyName() };
            if (try self.takeSymbol(.eq)) {
                item.has_value = true;
                if (self.current.kind == .string) {
                    item.string = try self.string();
                } else if (self.current.kind == .integer or self.current.kind == .decimal) {
                    item.number = .{ .start = self.current.start, .len = self.current.end - self.current.start };
                    try self.advance();
                } else {
                    item.value = .{ .name = try self.anyName() };
                    if (try self.takeSymbol(.dot)) {
                        item.value.schema = item.value.name;
                        item.value.has_schema = true;
                        item.value.name = try self.anyName();
                    }
                }
            }
            out.items[out.item_count] = item;
            out.item_count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
    }

    /// CREATE OPERATOR FAMILY | OPERATOR CLASS | TEXT SEARCH ... |
    /// [DEFAULT] CONVERSION | [OR REPLACE] [TRUSTED] [PROCEDURAL] LANGUAGE.
    fn createDdlObject(self: *Parser) Error!?DdlObject {
        var out: DdlObject = .{};
        if (self.word("or") or self.word("trusted") or self.word("default")) {
            var probe = self.*;
            if (try probe.take("or")) {
                try probe.expect("replace");
                out.or_replace = true;
            }
            if (try probe.take("trusted")) out.is_default = true;
            if (try probe.take("default")) {
                if (!probe.word("conversion")) return null;
                out.is_default = true;
            }
            const kind = (try probe.ddlKindWords()) orelse return null;
            if (kind != .language and kind != .conversion) return null;
            if (kind == .language and out.is_default and probe.word("conversion")) return null;
            self.* = probe;
            out.kind = kind;
        } else out.kind = (try self.ddlKindWords()) orelse return null;
        switch (out.kind) {
            .opfamily => {
                out.name = try self.qualified();
                try self.expect("using");
                out.method = try self.ident();
            },
            .opclass => {
                out.name = try self.qualified();
                if (try self.take("default")) out.is_default = true;
                try self.expect("for");
                try self.expect("type");
                const start = self.current.start;
                var end = self.current.end;
                while (!self.atEnd() and !self.word("using")) {
                    end = self.current.end;
                    try self.advance();
                }
                out.for_type = .{ .start = start, .len = end - start };
                try self.expect("using");
                out.method = try self.ident();
                if (try self.take("family")) out.family = try self.qualified();
                try self.expect("as");
                // The items (OPERATOR / FUNCTION / STORAGE) are not kept.
                while (!self.atEnd()) try self.advance();
            },
            .ts_parser, .ts_template, .ts_dict, .ts_config => {
                out.name = try self.qualified();
                try self.definitionList(&out);
            },
            .conversion => {
                out.name = try self.qualified();
                try self.expect("for");
                out.source_encoding = try self.string();
                try self.expect("to");
                out.target_encoding = try self.string();
                try self.expect("from");
                out.function = try self.qualified();
            },
            .language => {
                out.name = .{ .name = try self.ident() };
                if (try self.take("handler")) {
                    out.function = try self.qualified();
                    if (try self.take("inline")) _ = try self.qualified();
                    if (try self.take("validator")) {
                        _ = try self.qualified();
                    } else if (try self.take("no")) try self.expect("validator");
                }
            },
            else => unreachable,
        }
        try self.finish();
        return out;
    }

    /// The rest of ALTER kind name [USING method] RENAME TO new | OWNER TO
    /// role | SET SCHEMA s; null (ALTER STATISTICS only) for other forms.
    fn alterDdlTail(self: *Parser, kind: Kind) Error!?DdlObject {
        var probe = self.*;
        var out: DdlObject = .{ .kind = kind };
        out.name = if (kind == .language) .{ .name = try probe.ident() } else try probe.qualified();
        if (kind == .opfamily or kind == .opclass) {
            try probe.expect("using");
            out.method = try probe.ident();
        }
        if (try probe.take("rename")) {
            try probe.expect("to");
            out.action = .rename;
            out.new_name = try probe.ident();
        } else if (try probe.take("owner")) {
            try probe.expect("to");
            out.action = .owner;
            out.owner = try probe.grantee();
            if (out.owner.kind == .public) return error.Syntax;
        } else if (kind == .ts_dict and probe.current.kind == .symbol and probe.current.symbol == .lparen) {
            out.text_search = .dictionary_options;
            try probe.definitionList(&out);
        } else if (kind == .ts_config and (probe.word("add") or probe.word("alter") or probe.word("drop"))) {
            try probe.mappingTail(&out);
        } else if (probe.word("set")) {
            var after = probe;
            try after.advance();
            if (!after.word("schema")) {
                if (kind == .statistics) return null;
                return error.UnsupportedStatement;
            }
            try after.advance();
            probe = after;
            if (kind == .language) return error.Syntax;
            out.action = .set_schema;
            out.new_name = try probe.ident();
        } else {
            if (kind == .statistics) return null;
            return error.UnsupportedStatement;
        }
        try probe.finish();
        self.* = probe;
        return out;
    }

    /// ALTER TEXT SEARCH CONFIGURATION name: ADD MAPPING FOR t, ... WITH
    /// d, ... | ALTER MAPPING [FOR t, ...] WITH d, ... | ALTER MAPPING
    /// [FOR t, ...] REPLACE old WITH new | DROP MAPPING [IF EXISTS] FOR
    /// t, ....
    fn mappingTail(self: *Parser, out: *DdlObject) Error!void {
        const add = try self.take("add");
        const drop = !add and try self.take("drop");
        if (!add and !drop) try self.expect("alter");
        try self.expect("mapping");
        if (drop) out.if_exists = try self.ifExists();
        if (try self.take("for")) {
            while (true) {
                if (out.token_count == mapping_capacity) return error.ProgramLimitExceeded;
                out.tokens[out.token_count] = try self.anyName();
                out.token_count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
        } else if (add or drop or !self.word("replace")) return error.Syntax;
        if (drop) {
            out.text_search = .drop_mapping;
            return;
        }
        if (!add and try self.take("replace")) {
            out.text_search = .replace_mapping;
            out.dicts[0] = try self.qualified();
            try self.expect("with");
            out.dicts[1] = try self.qualified();
            out.dict_count = 2;
            return;
        }
        out.text_search = if (add) .add_mapping else .alter_mapping;
        try self.expect("with");
        while (true) {
            if (out.dict_count == mapping_capacity) return error.ProgramLimitExceeded;
            out.dicts[out.dict_count] = try self.qualified();
            out.dict_count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
    }

    /// DROP kind [IF EXISTS] name [USING method] [, ...] [CASCADE | RESTRICT].
    fn dropDdlObjects(self: *Parser, kind: Kind) Error!DropDdlObjects {
        var out: DropDdlObjects = .{ .kind = kind, .if_exists = try self.ifExists() };
        while (true) {
            if (out.count == list_capacity) return error.ProgramLimitExceeded;
            out.names[out.count] = if (kind == .language) .{ .name = try self.ident() } else try self.qualified();
            if (kind == .opfamily or kind == .opclass) {
                try self.expect("using");
                out.methods[out.count] = try self.ident();
            }
            out.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        out.cascade = try self.dropBehavior();
        try self.finish();
        return out;
    }

    /// ALTER COLLATION name RENAME TO new | OWNER TO role | SET SCHEMA s |
    /// REFRESH VERSION.
    fn alterCollation(self: *Parser) Error!AlterCollation {
        var out: AlterCollation = .{ .name = try self.qualified() };
        if (try self.take("rename")) {
            try self.expect("to");
            out.action = .rename;
            out.new_name = try self.ident();
        } else if (try self.take("owner")) {
            try self.expect("to");
            out.action = .owner;
            out.owner = try self.grantee();
            if (out.owner.kind == .public) return error.Syntax;
        } else if (try self.take("set")) {
            try self.expect("schema");
            out.action = .set_schema;
            out.new_name = try self.ident();
        } else if (try self.take("refresh")) {
            try self.expect("version");
            out.action = .refresh_version;
        } else return error.Syntax;
        try self.finish();
        return out;
    }

    fn createType(self: *Parser) Error!Statement {
        const name = try self.qualified();
        // A shell type, or a base type's attribute list (round 4, ddl lane).
        if (self.atEnd()) {
            try self.finish();
            return .{ .create_base = .{ .name = name } };
        }
        if (self.symbol(.lparen)) {
            const start = self.current.start;
            var scratch: [base_attribute_capacity]BaseAttribute = undefined;
            _ = try self.baseList(&scratch);
            const body: Span = .{ .start = start, .len = self.current.start - start };
            try self.finish();
            return .{ .create_base = .{ .name = name, .body = body } };
        }
        if (!try self.take("as")) return error.UnsupportedStatement;
        if (try self.take("enum")) return .{ .create_enum = .{ .name = name, .labels = try self.enumBody() } };
        if (try self.take("range")) return .{ .create_range = try self.rangeBody(name) };
        if (!self.symbol(.lparen)) return error.UnsupportedStatement;
        return .{ .create_composite = .{ .name = name, .fields = try self.compositeBody() } };
    }

    /// `( attribute [= value] [, ...] )` of a base type (def_list); the
    /// parser is left after the closing parenthesis.
    fn baseList(self: *Parser, out: []BaseAttribute) Error!usize {
        try self.expectSymbol(.lparen);
        var count: usize = 0;
        while (true) {
            if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
            if (count == out.len) return error.ProgramLimitExceeded;
            var attribute: BaseAttribute = .{ .name = .{ .start = self.current.start, .len = self.current.end - self.current.start }, .quoted = self.current.kind == .quoted_word };
            try self.advance();
            if (try self.takeSymbol(.eq)) {
                const first = self.current;
                const start = self.current.start;
                var end = start;
                var depth: usize = 0;
                var tokens: usize = 0;
                while (self.current.kind != .end) {
                    if (depth == 0 and (self.symbol(.comma) or self.symbol(.rparen))) break;
                    if (self.symbol(.lparen) or self.symbol(.lbracket)) depth += 1;
                    if ((self.symbol(.rparen) or self.symbol(.rbracket)) and depth > 0) depth -= 1;
                    end = self.current.end;
                    tokens += 1;
                    try self.advance();
                }
                if (tokens == 0) return error.Syntax;
                attribute.string = tokens == 1 and first.kind == .string;
                attribute.value = .{ .start = start, .len = end - start };
            }
            out[count] = attribute;
            count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
        return count;
    }

    /// The option list of CREATE TYPE ... AS RANGE (range types lane):
    /// `attribute = value` pairs; a repeated attribute is 42601
    /// (conflicting or redundant options, raised as Syntax here).
    fn rangeBody(self: *Parser, name: Qualified) Error!CreateRange {
        var out: CreateRange = .{ .name = name };
        try self.expectSymbol(.lparen);
        while (true) {
            if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
            const attribute = self.current;
            const raw = attribute.raw(self.source);
            try self.advance();
            try self.expectSymbol(.eq);
            if (types.keyword(raw, "subtype")) {
                if (out.subtype != null) return error.Syntax;
                // The type text up to the next top-level `,` or `)`.
                const start = self.current.start;
                var end = start;
                var depth: usize = 0;
                while (self.current.kind != .end) {
                    if (depth == 0 and (self.symbol(.comma) or self.symbol(.rparen))) break;
                    if (self.symbol(.lparen) or self.symbol(.lbracket)) depth += 1;
                    if ((self.symbol(.rparen) or self.symbol(.rbracket)) and depth > 0) depth -= 1;
                    end = self.current.end;
                    try self.advance();
                }
                if (end == start) return error.Syntax;
                out.subtype = .{ .start = start, .len = end - start };
            } else {
                const value = try self.qualified();
                var ignored: ?Qualified = null;
                const slot: *?Qualified = if (types.keyword(raw, "subtype_opclass")) &out.opclass else if (types.keyword(raw, "collation")) &out.collation else if (types.keyword(raw, "canonical")) &out.canonical else if (types.keyword(raw, "subtype_diff")) &out.diff else if (types.keyword(raw, "multirange_type_name")) &out.multirange else &ignored;
                if (slot == &ignored and out.unknown.len == 0) out.unknown = .{ .start = attribute.start, .len = attribute.end - attribute.start };
                if (slot.* != null) return error.Syntax;
                slot.* = value;
            }
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
        try self.finish();
        return out;
    }

    fn enumBody(self: *Parser) Error!Span {
        if (!self.symbol(.lparen)) return error.Syntax;
        const start = self.current.end;
        try self.advance();
        if (!self.symbol(.rparen)) {
            while (true) {
                _ = try self.string();
                if (!try self.takeSymbol(.comma)) break;
            }
        }
        const end = self.current.start;
        try self.expectSymbol(.rparen);
        try self.finish();
        return .{ .start = start, .len = end - start };
    }

    /// ALTER TYPE's forms (records lane).
    fn alterType(self: *Parser) Error!AlterType {
        var out: AlterType = .{ .name = try self.qualified() };
        if (try self.take("rename")) {
            if (try self.take("to")) {
                out.form = .rename;
                out.new_name = try self.ident();
                try self.finish();
                return out;
            }
            // RENAME VALUE 'v' TO 'w' (domains lane: enums).
            if (try self.take("value")) {
                out.form = .rename_value;
                out.label = try self.string();
                try self.expect("to");
                out.new_label = try self.string();
                try self.finish();
                return out;
            }
            if (!try self.take("attribute")) return error.Syntax;
            out.actions[0] = .{ .kind = .rename, .name = try self.ident() };
            try self.expect("to");
            out.actions[0].new_name = try self.ident();
            out.count = 1;
            out.actions[0].cascade = try self.behavior();
            try self.finish();
            return out;
        }
        if (try self.take("owner")) {
            try self.expect("to");
            out.form = .owner;
            out.owner = try self.grantee();
            // PUBLIC is no role (42704).
            if (out.owner.kind == .public) return error.UndefinedObject;
            try self.finish();
            return out;
        }
        if (try self.take("set")) {
            if (self.symbol(.lparen)) {
                const start = self.current.start;
                var scratch: [base_attribute_capacity]BaseAttribute = undefined;
                _ = try self.baseList(&scratch);
                out.form = .set_options;
                out.label = .{ .start = start, .end = self.current.start, .len = self.current.start - start };
                try self.finish();
                return out;
            }
            if (!try self.take("schema")) return error.UnsupportedStatement;
            out.form = .schema;
            out.new_name = try self.ident();
            try self.finish();
            return out;
        }
        while (true) {
            if (out.count == list_capacity) return error.ProgramLimitExceeded;
            var action: AttributeAction = .{};
            if (try self.take("add")) {
                // ADD VALUE (domains lane: enums) stands alone.
                if (out.count == 0 and try self.take("value")) {
                    out.form = .add_value;
                    out.if_not_exists = try self.ifNotExists();
                    out.label = try self.string();
                    if (try self.take("before")) {
                        out.before = true;
                        out.neighbor = try self.string();
                    } else if (try self.take("after")) out.neighbor = try self.string();
                    try self.finish();
                    return out;
                }
                try self.expect("attribute");
                const start = self.current.start;
                action.name = try self.ident();
                action.type_span = try self.attributeType(start);
            } else if (try self.take("drop")) {
                try self.expect("attribute");
                if (try self.take("if")) {
                    try self.expect("exists");
                    action.if_exists = true;
                }
                action.kind = .drop;
                action.name = try self.ident();
            } else if (try self.take("alter")) {
                try self.expect("attribute");
                action.kind = .alter;
                action.name = try self.ident();
                if (try self.take("set")) try self.expect("data");
                try self.expect("type");
                action.type_span = try self.attributeType(self.current.start);
            } else return error.Syntax;
            action.cascade = try self.behavior();
            out.actions[out.count] = action;
            out.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.finish();
        return out;
    }

    /// The text of an attribute's type from `start` up to the next `,`,
    /// CASCADE, RESTRICT or the end (COLLATE is 0A000: composite fields
    /// carry no collation here).
    fn attributeType(self: *Parser, start: usize) Error!Span {
        var depth: usize = 0;
        var end = start;
        while (!self.atEnd()) {
            if (depth == 0 and (self.symbol(.comma) or self.word("cascade") or self.word("restrict"))) break;
            if (depth == 0 and self.word("collate")) return error.UnsupportedStatement;
            if (self.symbol(.lparen)) depth += 1;
            if (self.symbol(.rparen)) {
                if (depth == 0) return error.Syntax;
                depth -= 1;
            }
            end = self.current.end;
            try self.advance();
        }
        if (end == start) return error.Syntax;
        return .{ .start = start, .len = end - start };
    }

    /// CASCADE / RESTRICT after an attribute action: whether CASCADE.
    fn behavior(self: *Parser) Error!bool {
        if (try self.take("cascade")) return true;
        _ = try self.take("restrict");
        return false;
    }

    fn compositeBody(self: *Parser) Error!Span {
        const start = self.current.end;
        try self.advance();
        var depth: usize = 1;
        while (true) {
            if (self.atEnd()) return error.Syntax;
            if (self.symbol(.lparen)) depth += 1;
            if (self.symbol(.rparen)) {
                depth -= 1;
                if (depth == 0) break;
            }
            try self.advance();
        }
        const end = self.current.start;
        try self.advance();
        try self.finish();
        return .{ .start = start, .len = end - start };
    }

    fn dropQualifiedList(self: *Parser) Error!DropTypes {
        var drop: DropTypes = .{ .if_exists = try self.ifExists() };
        while (true) {
            if (drop.count == list_capacity) return error.ProgramLimitExceeded;
            drop.names[drop.count] = try self.qualified();
            drop.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        // Type arrays and enum labels always follow the owning type;
        // composite columns and routines decide on CASCADE (composite lane).
        drop.cascade = try self.dropBehavior();
        try self.finish();
        return drop;
    }

    fn statistics(self: *Parser) Error!Statistics {
        const conditional = try self.ifNotExists();
        if (self.symbol(.lparen)) return error.Syntax;
        var out: Statistics = .{ .if_not_exists = conditional, .has_name = !self.word("on") };
        if (out.has_name) out.name = try self.qualified() else if (conditional) return error.Syntax;
        if (try self.takeSymbol(.lparen)) {
            while (true) {
                const flag: u32 = if (try self.take("ndistinct")) 1 else if (try self.take("dependencies")) 2 else if (try self.take("mcv")) 4 else return error.Syntax;
                out.flags |= flag;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }
        try self.expect("on");
        while (true) {
            const element = try self.statisticsElement();
            if (out.count < statistics_columns) {
                out.columns[out.count] = element.column;
                out.expressions[out.count] = element.expression;
            }
            out.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        if (!try self.take("from")) return error.UnsupportedStatement;
        out.table = try self.qualified();
        if (!self.atEnd()) return error.UnsupportedStatement;
        try self.finish();
        return out;
    }

    /// stats_param: a column name, a function call or `(expression)`.
    fn statisticsElement(self: *Parser) Error!struct { column: Ident = .{}, expression: Span = .{} } {
        const start = self.current.start - self.current.prefix;
        if (!self.symbol(.lparen)) {
            // coalesce(...) and the like are calls by a reserved word.
            if (self.current.kind == .word and lexer.reserved(self.current.keyword)) {
                try self.advance();
                if (!self.symbol(.lparen)) return error.Syntax;
            } else {
                const column = try self.ident();
                const qualified_name = try self.takeSymbol(.dot);
                if (qualified_name) _ = try self.ident();
                if (!self.symbol(.lparen)) return if (qualified_name) error.Syntax else .{ .column = column };
            }
            const end = try self.balanced();
            return .{ .expression = .{ .start = start, .len = end - start } };
        }
        const inner = self.current.end;
        const end = try self.balanced() - 1;
        if (end <= inner) return error.Syntax;
        return .{ .expression = .{ .start = inner, .len = end - inner } };
    }

    /// Skips a parenthesized group; the offset past its `)`.
    fn balanced(self: *Parser) Error!usize {
        var depth: usize = 0;
        while (true) {
            if (self.atEnd()) return error.Syntax;
            if (self.symbol(.lparen)) depth += 1;
            const closing = self.symbol(.rparen);
            if (closing) depth -= 1;
            const end = self.current.end;
            try self.advance();
            if (closing and depth == 0) return end;
        }
    }

    fn alterStatistics(self: *Parser) Error!AlterStatistics {
        const conditional = try self.ifExists();
        const name = try self.qualified();
        if (!try self.take("set") or !try self.take("statistics")) return error.UnsupportedStatement;
        const target = try self.domainInteger();
        if (target < -1) return error.InvalidParameterValue;
        try self.finish();
        return .{ .name = name, .if_exists = conditional, .target = @intCast(@min(target, 10000)) };
    }

    fn dropList(self: *Parser) Error!Drop {
        var out: Drop = .{ .if_exists = try self.ifExists() };
        while (true) {
            if (out.count == list_capacity) return error.ProgramLimitExceeded;
            out.names[out.count] = try self.ident();
            out.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        out.cascade = try self.dropBehavior();
        try self.finish();
        return out;
    }

    /// PUBLIC, CURRENT_USER, SESSION_USER, CURRENT_ROLE or a role name.
    fn grantee(self: *Parser) Error!Grantee {
        if (self.current.kind == .word) {
            const raw = self.current.raw(self.source);
            const special: ?GranteeKind = if (types.keyword(raw, "public")) .public else if (types.keyword(raw, "current_user")) .current_user else if (types.keyword(raw, "session_user")) .session_user else if (types.keyword(raw, "current_role")) .current_role else null;
            if (special) |kind| {
                try self.advance();
                return .{ .kind = kind };
            }
            _ = try self.take("group");
        }
        return .{ .name = try self.roleName() };
    }

    /// Role names may be non-reserved keywords; `user`, `role` and the
    /// special role names are not plain names.
    fn roleName(self: *Parser) Error!Ident {
        if (self.current.kind == .word) {
            const raw = self.current.raw(self.source);
            for ([_][]const u8{ "current_user", "session_user", "current_role", "user", "none" }) |reserved| {
                if (types.keyword(raw, reserved)) return error.Syntax;
            }
        }
        return self.ident();
    }

    fn roleSpec(self: *Parser, kind: RoleKind, create: bool) Error!RoleSpec {
        var out: RoleSpec = .{ .kind = kind };
        if (!create and self.current.kind == .word) {
            const raw = self.current.raw(self.source);
            const special: ?GranteeKind = if (types.keyword(raw, "current_user")) .current_user else if (types.keyword(raw, "session_user")) .session_user else if (types.keyword(raw, "current_role")) .current_role else null;
            if (special) |which| {
                try self.advance();
                out.special = which;
            } else if (types.keyword(raw, "all")) {
                try self.advance();
                out.all = true;
            }
        }
        if (out.special == null and !out.all) out.name = try self.roleName();
        if (kind == .user and create) out.set |= role_login;
        if (!create) {
            if (!out.all and out.special == null and try self.take("rename")) {
                try self.expect("to");
                out.rename = true;
                out.new_name = try self.roleName();
                try self.finish();
                return out;
            }
            if (try self.take("in")) {
                try self.expect("database");
                out.database = try self.ident();
                if (!self.word("set") and !self.word("reset")) return error.Syntax;
            }
            if (try self.take("set")) {
                out.defaults = try self.roleDefaults(&out, false);
                return out;
            }
            if (try self.take("reset")) {
                out.defaults = try self.roleDefaults(&out, true);
                return out;
            }
            if (out.all) return error.Syntax;
        }
        _ = try self.take("with");
        var seen: u32 = 0;
        while (!self.atEnd()) {
            const on_words = [_][]const u8{ "superuser", "inherit", "createrole", "createdb", "login", "replication", "bypassrls" };
            const off_words = [_][]const u8{ "nosuperuser", "noinherit", "nocreaterole", "nocreatedb", "nologin", "noreplication", "nobypassrls" };
            const bits = [_]u32{ role_superuser, role_inherit, role_createrole, role_createdb, role_login, role_replication, role_bypassrls };
            var matched = false;
            if (self.current.kind == .word) {
                const raw = self.current.raw(self.source);
                for (on_words, off_words, bits) |on_word, off_word, bit| {
                    const on = types.keyword(raw, on_word);
                    if (!on and !types.keyword(raw, off_word)) continue;
                    // Conflicting or redundant options (42601).
                    if (seen & bit != 0) return error.Syntax;
                    seen |= bit;
                    if (on) {
                        out.set |= bit;
                        out.clear &= ~bit;
                    } else {
                        out.clear |= bit;
                        out.set &= ~bit;
                    }
                    matched = true;
                    break;
                }
            }
            if (matched) {
                try self.advance();
                continue;
            }
            if (try self.take("connection")) {
                try self.expect("limit");
                if (out.connlimit_set) return error.Syntax;
                const negative = try self.takeSymbol(.minus);
                if (self.current.kind != .integer or self.current.integer > 0x7fffffff) return error.Syntax;
                const magnitude: i32 = @intCast(self.current.integer);
                try self.advance();
                out.connlimit = if (negative) -magnitude else magnitude;
                if (out.connlimit < -1) return error.InvalidParameterValue;
                out.connlimit_set = true;
                continue;
            }
            if (create and try self.take("in")) {
                if (!try self.take("role")) try self.expect("group");
                while (true) {
                    if (out.in_count == list_capacity) return error.ProgramLimitExceeded;
                    out.in_roles[out.in_count] = try self.roleName();
                    out.in_count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
                continue;
            }
            // CREATE ROLE ... ROLE / USER a, b and ADMIN a, b.
            if (create and (self.word("role") or self.word("user") or self.word("admin"))) {
                const admin = self.word("admin");
                if ((admin and out.admin_count != 0) or (!admin and out.member_count != 0)) return error.Syntax;
                try self.advance();
                while (true) {
                    if (admin) {
                        if (out.admin_count == list_capacity) return error.ProgramLimitExceeded;
                        out.admins[out.admin_count] = try self.roleName();
                        out.admin_count += 1;
                    } else {
                        if (out.member_count == list_capacity) return error.ProgramLimitExceeded;
                        out.members[out.member_count] = try self.roleName();
                        out.member_count += 1;
                    }
                    if (!try self.takeSymbol(.comma)) break;
                }
                continue;
            }
            // UNENCRYPTED PASSWORD is no longer supported (0A000).
            if (self.word("unencrypted")) return error.UnsupportedStatement;
            const encrypted = try self.take("encrypted");
            // A password (or an encrypted secret) is checked against its
            // own limits by the executor, not the inline text limit.
            const text_limit = self.tokens.text_limit;
            if (self.word("password")) self.tokens.text_limit = @max(text_limit, self.source.len);
            const password = try self.take("password");
            self.tokens.text_limit = text_limit;
            if (password) {
                if (out.password != .unchanged) return error.Syntax;
                if (!encrypted and try self.take("null")) {
                    out.password = .null_value;
                    continue;
                }
                if (self.current.kind != .string) return error.Syntax;
                out.password = .value;
                out.password_text = self.current.quoted();
                try self.advance();
                continue;
            }
            if (encrypted) return error.Syntax;
            if (try self.take("valid")) {
                try self.expect("until");
                if (out.valid_until != null or self.current.kind != .string) return error.Syntax;
                out.valid_until = self.current.quoted();
                try self.advance();
                continue;
            }
            // SYSID Iconst (CreateOptRoleElem): ignored, with a NOTICE.
            if (create and self.word("sysid")) {
                try self.advance();
                if (self.current.kind != .integer) return error.Syntax;
                try self.advance();
                out.sysid = true;
                continue;
            }
            return error.Syntax;
        }
        try self.finish();
        return out;
    }

    /// The parameter of ALTER ROLE ... SET / RESET (var_name: ColId
    /// ['.' ColId], folded unless quoted) into `out.setting`.
    fn settingName(self: *Parser, out: *RoleSpec) Error!void {
        out.setting_len = 0;
        while (true) {
            const token = self.current;
            if (token.kind != .word and token.kind != .quoted_word) return error.Syntax;
            const raw = token.raw(self.source);
            const length = if (token.kind == .quoted_word) token.len else raw.len;
            if (out.setting_len + length + 1 > out.setting.len) return error.NameCapacity;
            if (token.kind == .quoted_word) {
                lexer.decodeQuotedWith(self.source, .{ .start = token.start, .end = token.end, .len = token.len }, '"', out.setting[out.setting_len..][0..token.len]);
            } else {
                for (raw, 0..) |byte, index| out.setting[out.setting_len + index] = types.lower(byte);
            }
            out.setting_len += length;
            try self.advance();
            if (!try self.takeSymbol(.dot)) break;
            out.setting[out.setting_len] = '.';
            out.setting_len += 1;
        }
    }

    fn roleDefaults(self: *Parser, out: *RoleSpec, reset: bool) Error!RoleDefaults {
        if (reset and try self.take("all")) {
            try self.finish();
            return .reset_all;
        }
        try self.settingName(out);
        if (reset) {
            try self.finish();
            return .reset;
        }
        if (try self.take("from")) {
            try self.expect("current");
            try self.finish();
            return .from_current;
        }
        if (!try self.take("to") and !try self.takeSymbol(.eq)) return error.Syntax;
        if (try self.take("default")) {
            try self.finish();
            return .reset;
        }
        const begin = self.current.start - self.current.prefix;
        var end = begin;
        while (true) {
            if (self.symbol(.minus)) try self.advance();
            const token = self.current;
            if (token.kind != .word and token.kind != .quoted_word and token.kind != .string and token.kind != .integer and token.kind != .decimal) return error.Syntax;
            end = token.end + token.suffix;
            try self.advance();
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.finish();
        return .{ .set = .{ .start = begin, .len = end - begin } };
    }

    const PolicyForm = enum { create, alter, drop };

    fn policy(self: *Parser, form: PolicyForm) Error!Policy {
        var out: Policy = .{};
        if (form == .drop) out.if_exists = try self.ifExists();
        out.name = try self.ident();
        try self.expect("on");
        out.table = try self.qualified();
        switch (form) {
            .drop => {
                _ = try self.dropBehavior();
                try self.finish();
                return out;
            },
            .alter => if (try self.take("rename")) {
                try self.expect("to");
                out.rename = true;
                out.new_name = try self.ident();
                try self.finish();
                return out;
            },
            .create => {
                if (try self.take("as")) {
                    if (try self.take("restrictive")) out.permissive = false else if (!try self.take("permissive")) {
                        if (self.current.kind != .word) return error.Syntax;
                        out.bogus_option = .{ .start = self.current.start, .len = self.current.end - self.current.start };
                        try self.advance();
                    }
                }
                if (try self.take("for")) {
                    out.command_set = true;
                    out.command = if (try self.take("all")) .all else if (try self.take("select")) .select else if (try self.take("insert")) .insert else if (try self.take("update")) .update else if (try self.take("delete")) .delete else return error.Syntax;
                }
            },
        }
        if (try self.take("to")) {
            while (true) {
                if (out.role_count == list_capacity) return error.ProgramLimitExceeded;
                out.roles[out.role_count] = try self.grantee();
                out.role_count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
        }
        if (try self.take("using")) {
            out.using = try self.parenthesized();
            out.has_using = true;
        }
        if (try self.take("with")) {
            try self.expect("check");
            out.check = try self.parenthesized();
            out.has_check = true;
        }
        try self.finish();
        if (form == .alter and out.role_count == 0 and !out.has_using and !out.has_check) return error.Syntax;
        return out;
    }

    /// `( expression )`: the span between the parentheses, balanced.
    fn parenthesized(self: *Parser) Error!Span {
        if (!self.symbol(.lparen)) return error.Syntax;
        try self.advance();
        const start = self.current.start - self.current.prefix;
        var depth: usize = 1;
        while (true) {
            if (self.current.kind == .end) return error.Syntax;
            if (self.current.dialectQuotedIdentifier(self.source)) return error.UnsupportedStatement;
            if (self.symbol(.lparen)) depth += 1;
            if (self.symbol(.rparen)) {
                depth -= 1;
                if (depth == 0) break;
            }
            try self.advance();
        }
        const end = self.current.start;
        try self.advance();
        if (end <= start) return error.Syntax;
        return .{ .start = start, .len = end - start };
    }

    /// ALTER TABLE ... {ENABLE|DISABLE|FORCE|NO FORCE} ROW LEVEL SECURITY
    /// or OWNER TO; null for every other ALTER TABLE.
    /// `[IF EXISTS] name OWNER TO role`; null for any other form.
    /// `BY role [, ...]` of DROP / REASSIGN OWNED.
    fn ownedRoles(self: *Parser, out: *Owned) Error!void {
        try self.expect("by");
        while (true) {
            if (out.count == list_capacity) return error.ProgramLimitExceeded;
            out.roles[out.count] = try self.grantee();
            out.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
    }

    fn relationOwner(self: *Parser, relkind: u8) Error!?Statement {
        var out: TableSecurity = .{ .action = .owner, .relkind = relkind };
        out.if_exists = self.ifExists() catch return null;
        out.table = self.qualified() catch return null;
        if (!(self.take("owner") catch return null)) return null;
        try self.expect("to");
        out.owner = try self.grantee();
        if (out.owner.kind == .public) return error.Syntax;
        try self.finish();
        return .{ .table_security = out };
    }

    fn tableSecurity(self: *Parser) Error!?Statement {
        var out: TableSecurity = .{ .if_exists = try self.ifExists() };
        _ = try self.take("only");
        out.table = self.qualified() catch return null;
        _ = try self.takeSymbol(.star);
        if (try self.take("owner")) {
            try self.expect("to");
            out.action = .owner;
            out.owner = try self.grantee();
            if (out.owner.kind == .public) return error.Syntax;
        } else {
            if (try self.take("enable")) {
                out.action = .enable;
            } else if (try self.take("disable")) {
                out.action = .disable;
            } else if (try self.take("force")) {
                out.action = .force;
            } else if (self.word("no")) {
                try self.advance();
                if (!try self.take("force")) return null;
                out.action = .no_force;
            } else return null;
            if (!self.word("row")) return null;
            try self.advance();
            try self.expect("level");
            try self.expect("security");
        }
        // Combining these with other ALTER TABLE actions is outside the subset.
        if (self.symbol(.comma)) return error.UnsupportedStatement;
        try self.finish();
        return .{ .table_security = out };
    }

    fn privilegeWord(raw: []const u8) ?u32 {
        if (types.keyword(raw, "execute")) return priv_execute;
        if (types.keyword(raw, "usage")) return priv_schema_usage;
        if (types.keyword(raw, "create")) return priv_schema_create;
        // Database privileges: recognized, never valid on the objects here (0LP01).
        if (types.keyword(raw, "temporary") or types.keyword(raw, "temp")) return priv_temporary;
        if (types.keyword(raw, "connect")) return priv_connect;
        for (privilege_words, privilege_bits) |spelled, bit| if (types.keyword(raw, spelled)) return bit;
        return null;
    }

    /// `( column [, ...] )` after a privilege word (ALL: every column privilege).
    fn columnList(self: *Parser, out: *Grant, privileges: u32) Error!void {
        try self.expectSymbol(.lparen);
        while (true) {
            if (out.column_count == column_grant_capacity) return error.ProgramLimitExceeded;
            out.columns[out.column_count] = .{ .privileges = privileges, .column = try self.ident() };
            out.column_count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
    }

    fn objectId(self: *Parser) Error!u32 {
        if (self.current.kind != .integer) return error.Syntax;
        if (self.current.integer > 0xffff_ffff) return error.NumericValueOutOfRange;
        const oid: u32 = @intCast(self.current.integer);
        try self.advance();
        return oid;
    }

    fn largeObjectDefaults(self: *Parser) Error!LargeObjectDefaults {
        var out: LargeObjectDefaults = .{};
        while (true) {
            if (try self.take("for")) {
                if (out.count != 0) return error.Syntax;
                if (!try self.take("role")) try self.expect("user");
                while (true) {
                    if (out.count == list_capacity) return error.ProgramLimitExceeded;
                    const owner = try self.grantee();
                    if (owner.kind == .public) return error.InvalidGrantOperation;
                    out.owners[out.count] = owner;
                    out.count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
            } else if (try self.take("in")) {
                if (out.schema_count != 0) return error.Syntax;
                try self.expect("schema");
                while (true) {
                    if (out.schema_count == list_capacity) return error.ProgramLimitExceeded;
                    out.schemas[out.schema_count] = try self.ident();
                    out.schema_count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
            } else break;
        }
        out.revoke = try self.take("revoke");
        if (!out.revoke) try self.expect("grant");
        out.grant = try self.grant(out.revoke, true, true);
        // IN SCHEMA with LARGE OBJECTS is refused as it runs (0LP01 text).
        return out;
    }

    /// `GROUP role {ADD | DROP} USER member [, ...]` (gram.y AlterGroupStmt);
    /// null (nothing consumed) for any other ALTER GROUP.
    fn alterGroupMembers(self: *Parser) Error!?Statement {
        const saved = self.*;
        try self.expect("group");
        const group = self.ident() catch {
            self.* = saved;
            return null;
        };
        const add = self.word("add");
        if (!add and !self.word("drop")) {
            self.* = saved;
            return null;
        }
        try self.advance();
        try self.expect("user");
        var out: Grant = .{ .membership = true, .alter_group = true };
        out.granted[0] = group;
        out.granted_count = 1;
        while (true) {
            if (out.grantee_count == list_capacity) return error.ProgramLimitExceeded;
            out.grantees[out.grantee_count] = try self.grantee();
            out.grantee_count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.finish();
        return if (add) .{ .grant = out } else .{ .revoke = out };
    }

    fn grant(self: *Parser, revoke: bool, postgres: bool, comptime defaults: bool) Error!Grant {
        var out: Grant = .{};
        if (revoke) {
            if (self.word("grant") or self.word("admin")) {
                const admin = self.word("admin");
                try self.advance();
                try self.expect("option");
                try self.expect("for");
                out.option = true;
                out.membership = admin;
            } else if (self.word("inherit") or self.word("set")) {
                // REVOKE { INHERIT | SET } OPTION FOR role FROM member.
                const inherit = self.word("inherit");
                var lookahead = self.tokens;
                const next = try lookahead.next();
                if (next.kind == .word and types.keyword(next.raw(self.source), "option")) {
                    try self.advance();
                    try self.expect("option");
                    try self.expect("for");
                    out.revoke_option = if (inherit) .inherit else .set;
                    out.membership = true;
                }
            }
        }
        // Items up to ON (privileges) or TO / FROM (roles).
        var privileges: u32 = 0;
        var all = false;
        var names_ok = true;
        var only_privileges = true;
        while (true) {
            if (self.word("all")) {
                try self.advance();
                _ = try self.take("privileges");
                names_ok = false;
                // ALL (columns): every column privilege on those columns.
                if (self.symbol(.lparen)) try self.columnList(&out, column_privileges) else all = true;
            } else {
                const bit = if (self.current.kind == .word) privilegeWord(self.current.raw(self.source)) else null;
                if (bit) |known| out.written |= known else only_privileges = false;
                if (out.granted_count == list_capacity) return error.ProgramLimitExceeded;
                if (bit != null and self.current.keyword != .none and lexer.reserved(self.current.keyword)) {
                    // SELECT / UPDATE / DELETE / INSERT are reserved words: never role names.
                    names_ok = false;
                    try self.advance();
                } else {
                    out.granted[out.granted_count] = try self.roleName();
                    out.granted_count += 1;
                }
                if (self.symbol(.lparen)) {
                    // GRANT SELECT (a, b) ...: column privileges.
                    const known = bit orelse return error.Syntax;
                    names_ok = false;
                    try self.columnList(&out, known);
                } else if (bit) |known| privileges |= known;
            }
            if (!try self.takeSymbol(.comma)) break;
        }
        if (try self.take("on")) {
            out.schema = try self.take("schema");
            out.routine_defaults = defaults and (try self.take("functions") or try self.take("routines"));
            // ALTER DEFAULT PRIVILEGES ... ON TABLES / SEQUENCES / TYPES /
            // SCHEMAS (privileges lane, wave 6): privilege types are checked
            // at execution, after the grantees resolve.
            if (defaults and !out.schema and !out.routine_defaults) {
                out.default_objtype = if (try self.take("tables")) 'r' else if (try self.take("sequences")) 'S' else if (try self.take("types")) 'T' else if (try self.take("schemas")) 'n' else 0;
            }
            const large_object = !out.schema and out.default_objtype == 0 and postgres and try self.take("large");
            if (defaults and !large_object and !out.routine_defaults and out.default_objtype == 0) return error.UnsupportedStatement;
            if (large_object) try self.expect(if (defaults) "objects" else "object");
            if (out.default_objtype != 0) {
                if (out.membership) return error.Syntax;
                if (!only_privileges and !all) return error.Syntax;
                out.privileges = privileges;
                out.all_privileges = all;
            } else if (!out.schema and !large_object and !out.routine_defaults) {
                if (postgres and try self.take("sequence")) {
                    out.object = .sequence;
                } else if (postgres and try self.take("domain")) {
                    out.object = .domain;
                } else if (postgres and try self.take("type")) {
                    out.object = .type_name;
                } else if (postgres and try self.take("database")) {
                    out.object = .database;
                } else if (postgres and try self.take("language")) {
                    out.object = .language;
                } else if (postgres and self.word("all")) {
                    try self.advance();
                    if (try self.take("tables")) {
                        out.object = .all_tables;
                    } else if (try self.take("sequences")) {
                        out.object = .all_sequences;
                    } else return error.UnsupportedStatement;
                    try self.expect("in");
                    try self.expect("schema");
                } else if (self.word("sequence") or self.word("database") or self.word("function") or self.word("procedure") or
                    self.word("routine") or self.word("language") or self.word("type") or self.word("domain") or self.word("foreign") or
                    self.word("large") or self.word("tablespace") or self.word("parameter") or self.word("all")) return error.UnsupportedStatement;
            }
            if (out.schema) out.object = .schema;
            if (!only_privileges and !all) return error.Syntax;
            if (out.column_count != 0 and (large_object or out.routine_defaults or out.default_objtype != 0 or out.object != .table)) return error.InvalidGrantOperation;
            if (out.default_objtype != 0) {
                // Privileges kept above; no object names follow.
            } else if (large_object) {
                if (out.membership) return error.Syntax;
                // Other privilege types are 0LP01 after the grantees
                // resolve (ExecuteGrantStmt), with their name.
                out.privileges = if (all) large_object_privileges else privileges;
                out.all_privileges = all;
                while (!defaults) {
                    if (out.large_object_count == list_capacity) return error.ProgramLimitExceeded;
                    out.large_objects[out.large_object_count] = try self.objectId();
                    out.large_object_count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
            } else if (out.routine_defaults) {
                if (out.membership) return error.Syntax;
                if (privileges & ~priv_execute != 0) return error.InvalidGrantOperation;
                out.privileges = if (all) priv_execute else privileges;
                out.all_privileges = all;
            } else if (out.object == .table) {
                _ = try self.take("table");
            }
            if (!large_object and !out.routine_defaults and out.default_objtype == 0) {
                // Privilege types are validated per object at execution
                // (0LP01 after the objects and grantees resolve).
                out.privileges = privileges;
                out.all_privileges = all;
                while (true) {
                    if (out.table_count == list_capacity) return error.ProgramLimitExceeded;
                    out.tables[out.table_count] = try self.qualified();
                    out.table_count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
            }
            out.granted_count = 0;
        } else {
            if (defaults) return error.Syntax;
            if (!names_ok or out.granted_count == 0) return error.Syntax;
            if (revoke and out.option and !out.membership) return error.Syntax;
            out.membership = true;
        }
        if (revoke) try self.expect("from") else try self.expect("to");
        while (true) {
            if (out.grantee_count == list_capacity) return error.ProgramLimitExceeded;
            out.grantees[out.grantee_count] = try self.grantee();
            out.grantee_count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        if (!revoke and try self.take("with")) {
            if (out.membership) {
                while (true) {
                    const option = if (try self.take("admin")) &out.admin
                        else if (try self.take("inherit")) &out.inherit
                        else if (try self.take("set")) &out.set
                        else return error.Syntax;
                    if (option.* != null) return error.Syntax;
                    option.* = if (try self.take("false")) false
                        else if (try self.take("true") or try self.take("option")) true
                        else return error.Syntax;
                    if (!try self.takeSymbol(.comma)) break;
                }
            } else {
                try self.expect("grant");
                try self.expect("option");
                out.option = true;
            }
        }
        if (try self.take("granted")) {
            if (defaults) return error.Syntax;
            try self.expect("by");
            out.grantor = try self.grantee();
        }
        if (revoke) out.cascade = try self.dropBehavior();
        try self.finish();
        return out;
    }

    fn comment(self: *Parser, postgres: bool) Error!Comment {
        try self.expect("on");
        var out: Comment = .{};
        if (postgres and try self.take("large")) {
            try self.expect("object");
            out.target = .large_object;
            out.large_object = try self.objectId();
        } else if (try self.take("table")) {
            out.target = .table;
            out.object = try self.qualified();
        } else if (try self.take("view")) {
            out.target = .view;
            out.object = try self.qualified();
        } else if (try self.take("materialized")) {
            try self.expect("view");
            out.target = .materialized_view;
            out.object = try self.qualified();
        } else if (try self.take("sequence")) {
            out.target = .sequence;
            out.object = try self.qualified();
        } else if (try self.take("index")) {
            out.target = .index;
            out.object = try self.qualified();
        } else if (try self.take("column")) {
            out.target = .column;
            // [schema.]table.column
            const first = try self.ident();
            try self.expectSymbol(.dot);
            const second = try self.ident();
            if (try self.takeSymbol(.dot)) {
                out.object = .{ .has_schema = true, .schema = first, .name = second };
                out.column = try self.ident();
            } else {
                out.object = .{ .name = first };
                out.column = second;
            }
        } else if (try self.take("schema")) {
            out.target = .schema;
            out.object = .{ .name = try self.ident() };
        } else if (try self.take("role")) {
            out.target = .role;
            out.object = .{ .name = try self.roleName() };
        } else if (try self.take("policy")) {
            out.target = .policy;
            out.object = .{ .name = try self.ident() };
            try self.expect("on");
            out.on = try self.qualified();
        } else if (self.word("function") or self.word("procedure") or self.word("routine") or self.word("aggregate")) {
            out.target = if (self.word("function")) .function else if (self.word("procedure")) .procedure else if (self.word("aggregate")) .aggregate else .routine;
            try self.advance();
            out.routine_start = self.current.start - self.current.prefix;
            out.object = try self.qualified();
            if (self.symbol(.lparen)) {
                var depth: usize = 0;
                while (!self.atEnd()) {
                    if (self.symbol(.lparen)) depth += 1;
                    if (self.symbol(.rparen)) {
                        depth -= 1;
                        if (depth == 0) {
                            out.routine_end = self.current.end;
                            try self.advance();
                            break;
                        }
                    }
                    try self.advance();
                }
                if (depth != 0) return error.Syntax;
            } else out.routine_end = out.routine_start;
            if (out.routine_end == out.routine_start) out.routine_end = self.current.start;
        } else if (postgres and self.word("operator")) {
            // name (left | NONE, right): DROP OPERATOR's signature.
            out.target = .operator;
            try self.advance();
            out.routine_start = self.current.start - self.current.prefix;
            var depth: usize = 0;
            while (!self.atEnd()) {
                if (self.symbol(.lparen)) depth += 1;
                if (self.symbol(.rparen)) {
                    if (depth == 0) return error.Syntax;
                    depth -= 1;
                    if (depth == 0) {
                        out.routine_end = self.current.end;
                        try self.advance();
                        break;
                    }
                }
                try self.advance();
            }
            if (depth != 0 or out.routine_end == 0) return error.Syntax;
        } else if (try self.take("trigger")) {
            out.target = .trigger;
            out.object = .{ .name = try self.ident() };
            try self.expect("on");
            out.on = try self.qualified();
        } else if (postgres and try self.take("constraint")) {
            out.target = .constraint;
            out.object = .{ .name = try self.ident() };
            try self.expect("on");
            out.on_domain = try self.take("domain");
            out.on = try self.qualified();
        } else if (postgres and try self.take("type")) {
            out.target = .type;
            out.object = try self.qualified();
        } else if (postgres and try self.take("domain")) {
            out.target = .domain;
            out.object = try self.qualified();
        } else if (try self.take("rule")) {
            out.target = .rule;
            out.object = .{ .name = try self.ident() };
            try self.expect("on");
            out.on = try self.qualified();
        } else if (try self.take("foreign")) {
            if (try self.take("data")) {
                try self.expect("wrapper");
                out.target = .fdw;
                out.object = .{ .name = try self.ident() };
            } else if (try self.take("table")) {
                out.target = .foreign_table;
                out.object = try self.qualified();
            } else return error.Syntax;
        } else if (try self.take("server")) {
            out.target = .server;
            out.object = .{ .name = try self.ident() };
        } else if (try self.take("publication")) {
            out.target = .publication;
            out.object = .{ .name = try self.ident() };
        } else if (try self.take("extension")) {
            out.target = .extension;
            out.object = .{ .name = try self.ident() };
        } else if (try self.take("collation")) {
            out.target = .collation;
            out.object = try self.qualified();
        } else if (postgres and try self.take("statistics")) {
            out.target = .statistics;
            out.object = try self.qualified();
        } else if (postgres and try self.take("event")) {
            try self.expect("trigger");
            out.target = .event_trigger;
            out.object = .{ .name = try self.ident() };
        } else return error.UnsupportedStatement;
        try self.expect("is");
        if (self.current.kind == .word and self.current.isWord("NULL")) {
            try self.advance();
        } else {
            out.text = try self.string();
            out.has_text = true;
        }
        try self.finish();
        return out;
    }

    fn fdw(self: *Parser) Error!Fdw {
        var out: Fdw = .{ .name = try self.ident() };
        _ = try self.fdwFunctions(&out.handler, &out.validator);
        if (self.word("options")) try self.genericOptions(&out.options, false);
        try self.finish();
        return out;
    }

    /// fdw_options: HANDLER name | NO HANDLER | VALIDATOR name | NO
    /// VALIDATOR, any number of them (true when there was one).
    fn fdwFunctions(self: *Parser, handler: *FdwFunction, validator: *FdwFunction) Error!bool {
        var any = false;
        while (true) {
            const start = self.current.start;
            const no = self.word("no");
            var probe = self.*;
            if (no) try probe.advance();
            const which: *FdwFunction = if (probe.word("handler")) handler else if (probe.word("validator")) validator else break;
            try probe.advance();
            self.* = probe;
            const name: ?Qualified = if (no) null else try self.qualified();
            if (which.given) {
                if (which.repeat == 0) which.repeat = start;
            } else which.* = .{ .given = true, .name = name };
            any = true;
        }
        return any;
    }

    /// OPTIONS ( name 'value' [, ...] ); with `alter` an element may start
    /// with ADD or SET, or be DROP name (alter_generic_option_elem).
    fn genericOptions(self: *Parser, out: *GenericOptions, alter: bool) Error!void {
        try self.expect("options");
        try self.expectSymbol(.lparen);
        while (true) {
            var item: GenericOption = .{};
            if (alter and (self.word("add") or self.word("set") or self.word("drop"))) {
                var probe = self.*;
                try probe.advance();
                // `set 'x'` names an option called set.
                if (probe.current.kind != .string) {
                    item.action = if (self.word("add")) .add else if (self.word("set")) .set else .drop;
                    self.* = probe;
                }
            }
            item.name = try self.label();
            if (item.action != .drop) item.value = try self.string();
            if (out.count == option_capacity) return error.ProgramLimitExceeded;
            out.items[out.count] = item;
            out.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
    }

    /// The rest of CREATE / ALTER / DROP USER MAPPING (after MAPPING).
    fn userMapping(self: *Parser, form: enum { create, alter, drop }) Error!UserMapping {
        var out: UserMapping = .{};
        switch (form) {
            .create => out.conditional = try self.ifNotExists(),
            .drop => out.conditional = try self.ifExists(),
            .alter => {},
        }
        try self.expect("for");
        out.user = if (try self.take("user")) .{ .kind = .current_user } else try self.grantee();
        try self.expect("server");
        out.server = try self.ident();
        if (form != .drop and self.word("options")) {
            try self.genericOptions(&out.options, form == .alter);
        } else if (form == .alter) return error.Syntax;
        try self.finish();
        return out;
    }

    /// The rest of ALTER FOREIGN DATA WRAPPER / SERVER / PUBLICATION /
    /// SUBSCRIPTION name RENAME TO / OWNER TO, and of the wrapper's and
    /// server's own forms (AlterFdwStmt, AlterForeignServerStmt).
    fn alterForeign(self: *Parser, kind: AlterForeignKind) Error!AlterForeign {
        var out: AlterForeign = .{ .kind = kind, .name = try self.ident() };
        if (try self.take("rename")) {
            try self.expect("to");
            out.action = .rename;
            out.new_name = try self.ident();
        } else if (try self.take("owner")) {
            try self.expect("to");
            out.action = .owner;
            out.owner = try self.grantee();
            if (out.owner.kind == .public) return error.Syntax;
        } else {
            var any = false;
            switch (kind) {
                .fdw => any = try self.fdwFunctions(&out.handler, &out.validator),
                .server => if (try self.take("version")) {
                    out.has_version = true;
                    if (self.current.kind == .word and self.current.isWord("NULL")) {
                        try self.advance();
                    } else out.version = try self.string();
                    any = true;
                },
                else => return error.UnsupportedStatement,
            }
            if (self.word("options")) {
                try self.genericOptions(&out.options, true);
                out.has_options = true;
                any = true;
            }
            if (!any) return error.Syntax;
        }
        try self.finish();
        return out;
    }

    fn server(self: *Parser) Error!Server {
        var out: Server = .{ .if_not_exists = try self.ifNotExists() };
        out.name = try self.ident();
        if (try self.take("type")) {
            out.server_type = try self.string();
            out.has_type = true;
        }
        if (try self.take("version")) {
            out.version = try self.string();
            out.has_version = true;
        }
        try self.expect("foreign");
        try self.expect("data");
        try self.expect("wrapper");
        out.fdw = try self.ident();
        if (self.word("options")) try self.genericOptions(&out.options, false);
        try self.finish();
        return out;
    }

    fn alterDatabase(self: *Parser) Error!AlterDatabase {
        var out: AlterDatabase = .{ .name = try self.ident() };
        if (try self.take("rename")) {
            try self.expect("to");
            out.action = .rename;
            out.new_name = try self.ident();
            try self.finish();
            return out;
        }
        if (self.word("owner")) {
            // OWNER TO role; OWNER as an option name is not ALTER's.
            var probe = self.*;
            try probe.advance();
            if (try probe.take("to")) {
                self.* = probe;
                out.action = .owner;
                out.owner = try self.grantee();
                if (out.owner.kind == .public) return error.Syntax;
                try self.finish();
                return out;
            }
        }
        if (try self.take("refresh")) {
            try self.expect("collation");
            try self.expect("version");
            out.action = .refresh_collation;
            try self.finish();
            return out;
        }
        if (self.word("set") or self.word("reset")) {
            const reset = self.word("reset");
            try self.advance();
            if (!reset and self.word("tablespace")) {
                var probe = self.*;
                try probe.advance();
                if (!probe.symbol(.eq) and !probe.word("to")) {
                    self.* = probe;
                    out.action = .tablespace;
                    out.new_name = try self.ident();
                    try self.finish();
                    return out;
                }
            }
            out.action = .setting;
            out.setting.defaults = try self.roleDefaults(&out.setting, reset);
            return out;
        }
        _ = try self.take("with");
        while (self.current.kind == .word or self.current.kind == .quoted_word) {
            if (out.option_count == database_option_capacity) return error.ProgramLimitExceeded;
            const option = &out.options[out.option_count];
            option.name = try self.ident();
            if (types.keyword(self.source[option.name.span.start..][0..option.name.span.len], "connection") and self.word("limit")) {
                try self.advance();
                option.connection_limit = true;
            }
            _ = try self.takeSymbol(.eq);
            const negative = try self.takeSymbol(.minus);
            if (!negative) _ = try self.takeSymbol(.plus);
            if (self.current.kind == .integer) {
                const magnitude: i64 = std.math.cast(i64, self.current.integer) orelse return error.Syntax;
                option.integer = if (negative) -magnitude else magnitude;
                try self.advance();
            } else if (negative) {
                return error.Syntax;
            } else if (self.current.kind == .string) {
                option.string = self.current.quoted();
                try self.advance();
            } else if (!try self.take("default")) {
                // opt_boolean_or_string: TRUE, FALSE, ON or a word.
                if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
                const token = self.current;
                const quoted = token.kind == .quoted_word;
                option.value = .{ .span = .{ .start = token.start, .len = token.end - token.start }, .quoted = quoted, .len = token.len };
                try self.advance();
            }
            out.option_count += 1;
        }
        try self.finish();
        return out;
    }

    fn tablespace(self: *Parser) Error!Tablespace {
        var out: Tablespace = .{ .name = try self.ident() };
        if (try self.take("owner")) out.owner = try self.grantee();
        try self.expect("location");
        out.location = try self.string();
        if (try self.take("with")) {
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.option_count == tablespace_options) return error.ProgramLimitExceeded;
                out.option_names[out.option_count] = try self.ident();
                if (try self.takeSymbol(.eq)) {
                    const token = self.current;
                    if (token.kind == .end) return error.Syntax;
                    out.option_values[out.option_count] = .{ .start = token.start, .len = token.end - token.start };
                    try self.advance();
                }
                out.option_count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }
        try self.finish();
        return out;
    }

    /// CREATE [OR REPLACE] TRANSFORM; null (nothing taken) for any other
    /// statement.
    fn createTransform(self: *Parser) Error!?Transform {
        var probe = self.*;
        var out: Transform = .{};
        if (try probe.take("or")) {
            if (!try probe.take("replace")) return null;
            out.or_replace = true;
        }
        if (!try probe.take("transform")) return null;
        self.* = probe;
        try self.transformTarget(&out);
        try self.expectSymbol(.lparen);
        while (true) {
            const from = try self.take("from");
            if (!from) try self.expect("to");
            if ((if (from) out.from_sql else out.to_sql) != null) return error.Syntax;
            try self.expect("sql");
            try self.expect("with");
            try self.expect("function");
            const start = self.current.start - self.current.prefix;
            _ = try self.qualified();
            if (!self.symbol(.lparen)) return error.UnsupportedStatement;
            var depth: usize = 0;
            const end = while (!self.atEnd()) {
                const close = self.current.end;
                if (self.symbol(.lparen)) depth += 1;
                if (self.symbol(.rparen)) depth -= 1;
                try self.advance();
                if (depth == 0) break close;
            } else return error.Syntax;
            const span: Span = .{ .start = start, .len = end - start };
            if (from) out.from_sql = span else out.to_sql = span;
            if (!try self.takeSymbol(.comma)) break;
        }
        try self.expectSymbol(.rparen);
        try self.finish();
        return out;
    }

    /// `FOR type LANGUAGE name`.
    fn transformTarget(self: *Parser, out: *Transform) Error!void {
        try self.expect("for");
        const start = self.current.start - self.current.prefix;
        var end = start;
        while (!self.word("language")) {
            if (self.atEnd()) return error.Syntax;
            end = self.current.end + self.current.suffix;
            try self.advance();
        }
        if (end == start) return error.Syntax;
        out.for_type = .{ .start = start, .len = end - start };
        try self.advance();
        out.language = try self.ident();
    }

    fn subscription(self: *Parser) Error!Subscription {
        var out: Subscription = .{ .name = try self.ident() };
        try self.expect("connection");
        out.connection = try self.string();
        try self.expect("publication");
        while (true) {
            if (out.publication_count == list_capacity) return error.ProgramLimitExceeded;
            out.publications[out.publication_count] = try self.anyName();
            out.publication_count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
        if (try self.take("with")) {
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.option_count == subscription_options) return error.ProgramLimitExceeded;
                out.option_names[out.option_count] = try self.anyName();
                const value = &out.option_values[out.option_count];
                out.option_count += 1;
                value.* = .{ .kind = .bare };
                if (try self.takeSymbol(.eq)) {
                    const token = self.current;
                    switch (token.kind) {
                        .word, .quoted_word => value.* = .{ .kind = .name, .name = try self.anyName() },
                        .string => value.* = .{ .kind = .string, .string = try self.string() },
                        .integer, .decimal => {
                            value.* = .{ .kind = .number, .span = .{ .start = token.start, .len = token.end - token.start } };
                            try self.advance();
                        },
                        else => return error.Syntax,
                    }
                }
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }
        try self.finish();
        return out;
    }

    fn publication(self: *Parser) Error!Publication {
        var out: Publication = .{ .name = try self.ident() };
        if (try self.take("for")) {
            if (try self.take("all")) {
                try self.expect("tables");
                out.flags |= pub_all_tables;
            } else try self.publicationMembers(&out);
        }
        if (try self.take("with")) {
            try self.expectSymbol(.lparen);
            var seen_publish = false;
            var seen_root = false;
            while (true) {
                if (try self.take("publish")) {
                    if (seen_publish) return error.Syntax;
                    seen_publish = true;
                    try self.expectSymbol(.eq);
                    const quoted = try self.string();
                    out.flags = (out.flags & ~pub_default) | try publishList(self.source, quoted);
                } else if (try self.take("publish_via_partition_root")) {
                    if (seen_root) return error.Syntax;
                    seen_root = true;
                    var on = true;
                    if (try self.takeSymbol(.eq)) {
                        if (self.current.kind == .word and (self.current.isWord("TRUE") or types.keyword(self.current.raw(self.source), "on"))) {
                            try self.advance();
                        } else if (self.current.kind == .word and (self.current.isWord("FALSE") or types.keyword(self.current.raw(self.source), "off"))) {
                            on = false;
                            try self.advance();
                        } else if (self.current.kind == .string) {
                            // defGetBoolean over a string: 'true' / 'on' /
                            // 'false' / 'off'.
                            const quoted = try self.string();
                            if (quoted.form != .standard) return error.InvalidParameterValue;
                            const text = self.source[quoted.start..quoted.end];
                            if (types.keyword(text, "true") or types.keyword(text, "on")) {} else if (types.keyword(text, "false") or types.keyword(text, "off")) {
                                on = false;
                            } else return error.InvalidParameterValue;
                        } else return error.InvalidParameterValue;
                    }
                    if (on) out.flags |= pub_via_root else out.flags &= ~pub_via_root;
                } else if (self.current.kind == .word) {
                    // publish_generated_columns and unknown parameters.
                    return error.UnsupportedStatement;
                } else return error.Syntax;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }
        try self.finish();
        return out;
    }

    fn publicationMembers(self: *Parser, publication_spec: *Publication) Error!void {
        var schemas = false;
        while (true) {
            if (try self.take("tables")) {
                try self.expect("in");
                try self.expect("schema");
                schemas = true;
            } else if (try self.take("table")) {
                schemas = false;
            } else if (publication_spec.count == 0) return error.Syntax;
            if (publication_spec.count == list_capacity) return error.ProgramLimitExceeded;
            const member: Publication.Member = if (schemas) blk: {
                if (self.word("current_schema")) return error.UnsupportedStatement;
                break :blk .{ .schema = try self.ident() };
            } else blk: {
                const only = try self.take("only");
                const table = try self.qualified();
                const include_descendants = try self.takeSymbol(.star);
                if (only and include_descendants) return error.Syntax;
                var listed = false;
                const first = publication_spec.column_count;
                // A column list (pub_obj_list's opt_column_list).
                if (try self.takeSymbol(.lparen)) {
                    listed = true;
                    while (true) {
                        if (publication_spec.column_count == publication_column_capacity) return error.ProgramLimitExceeded;
                        publication_spec.columns[publication_spec.column_count] = try self.ident();
                        publication_spec.column_count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                }
                if (self.word("where")) return error.UnsupportedStatement;
                break :blk .{ .table = .{ .name = table, .only = only, .listed = listed, .first = first, .count = publication_spec.column_count - first } };
            };
            publication_spec.members[publication_spec.count] = member;
            publication_spec.count += 1;
            if (!try self.takeSymbol(.comma)) break;
        }
    }
};

/// The `publish` option: a comma-separated list of insert, update, delete
/// and truncate (22023 for anything else).
fn publishList(source: []const u8, quoted: lexer.Quoted) Error!u32 {
    if (quoted.form != .standard) return error.UnsupportedStatement;
    const raw = source[quoted.start..quoted.end];
    var flags: u32 = 0;
    var start: usize = 0;
    while (start <= raw.len) {
        var end = start;
        while (end < raw.len and raw[end] != ',') end += 1;
        var a = start;
        var b = end;
        while (a < b and raw[a] == ' ') a += 1;
        while (b > a and raw[b - 1] == ' ') b -= 1;
        const item = raw[a..b];
        if (item.len != 0) {
            if (types.keyword(item, "insert")) flags |= pub_insert else if (types.keyword(item, "update")) flags |= pub_update else if (types.keyword(item, "delete")) flags |= pub_delete else if (types.keyword(item, "truncate")) flags |= pub_truncate else return error.InvalidParameterValue;
        }
        start = end + 1;
    }
    return flags;
}

/// rolvaliduntil 'infinity' (DT_NOEND).
pub const valid_until_infinity: i64 = std.math.maxInt(i64);

/// A role row's text: rolpassword (a SCRAM secret or an md5 hash; empty
/// is NULL) in [0, split), then nothing or an 8-byte rolvaliduntil.
pub fn roleTextValid(o: anytype) bool {
    const password = o.text[0..o.split];
    const tail = o.text_len - o.split;
    if (tail != 0 and tail != 8) return false;
    return password.len == 0 or role_password.kindOf(password) != .plaintext;
}

/// The stored password of a role row (null: none).
pub fn rolePassword(o: anytype) ?[]const u8 {
    return if (o.split == 0) null else o.text[0..o.split];
}

/// The VALID UNTIL of a role row (null: none).
pub fn roleValidUntil(o: anytype) ?i64 {
    if (o.text_len - o.split != 8) return null;
    return std.mem.readInt(i64, o.text[o.split..][0..8], .little);
}

/// pg_db_role_setting entries: `name=value` items, each ended by a zero
/// byte, the name non-empty without `=`.
pub fn settingEntriesValid(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text[text.len - 1] != 0) return false;
    var entries = std.mem.splitScalar(u8, text[0 .. text.len - 1], 0);
    while (entries.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return false;
        if (eq == 0) return false;
    }
    return true;
}

/// Whether a role name is reserved: `public`, `none` and the pg_ prefix
/// (42939).
pub fn reservedRoleName(name: []const u8) bool {
    if (types.same(name, "public") or types.same(name, "none")) return true;
    return name.len >= 3 and name[0] == 'p' and name[1] == 'g' and name[2] == '_';
}

// ---- the versioned object store ----------------------------------------------

/// Little-endian reads over a change record (InvalidChangeRecord past its end).
pub const Cursor = struct {
    bytes: []const u8,
    position: *usize,

    fn take(self: Cursor, count: usize) Error![]const u8 {
        if (self.position.* > self.bytes.len or count > self.bytes.len - self.position.*) return error.InvalidChangeRecord;
        const out = self.bytes[self.position.*..][0..count];
        self.position.* += count;
        return out;
    }

    fn int(self: Cursor, comptime T: type) Error!T {
        const Bits = switch (@sizeOf(T)) {
            1 => u8,
            2 => u16,
            4 => u32,
            8 => u64,
            else => @compileError("unsupported object field"),
        };
        const raw = try self.take(@sizeOf(T));
        var bits: Bits = 0;
        for (0..@sizeOf(T)) |index| bits |= @as(Bits, raw[index]) << @intCast(index * 8);
        return @bitCast(bits);
    }
};

/// Kinds whose objects own an OID (allocated from the database counter).
pub fn ownsOid(kind: Kind) bool {
    return kind == .role or kind == .member or kind == .policy or kind == .fdw or kind == .server or kind == .publication or kind == .statistics or publicationMembership(kind) or userType(kind) or kind == .collation or
        kind == .user_mapping or kind == .domain_constraint or kind == .extension or ddlKind(kind) or kind == .event_trigger or kind == .operator or kind == .amop or kind == .amproc or kind == .fk_clone or kind == .transform or kind == .subscription;
}

/// Kinds whose objects carry a unique name.
fn named(kind: Kind) bool {
    return kind == .role or kind == .policy or kind == .fdw or kind == .server or kind == .publication or kind == .subscription or kind == .statistics or userType(kind) or kind == .collation or kind == .extension or kind == .event_trigger;
}

fn scoped(kind: Kind) bool {
    return kind == .policy or kind == .statistics or userType(kind) or kind == .collation or (ddlKind(kind) and kind != .language);
}

pub fn Objects(comptime config: types.Config) type {
    const V = types.Values(config);
    if (config.object_text_bytes > 0xffff) @compileError("object_text_bytes must fit u16");
    if (config.policy_roles == 0 or config.policy_roles > 255) @compileError("policy_roles must be 1..255");
    if (config.catalog_objects == 0) @compileError("catalog_objects must be non-zero");
    return struct {
        const Self = @This();
        pub const capacity = config.catalog_objects;
        pub const text_capacity = config.object_text_bytes;
        pub const role_capacity = config.policy_roles;

        pub const Object = struct {
            used: bool = false,
            xmin: storage.TxRef = .{},
            xmin_cid: u32 = 0,
            xmin_csn: u64 = 0,
            xmax: storage.TxRef = .{},
            xmax_cid: u32 = 0,
            xmax_csn: u64 = 0,
            kind: Kind = .role,
            oid: u32 = 0,
            target: u32 = 0,
            grantee: u32 = 0,
            sub: i32 = 0,
            owner: u32 = 0,
            flags: u32 = 0,
            grant_flags: u32 = 0,
            name: V.Name = .{},
            roles: [role_capacity]u32 = @splat(0),
            role_count: u8 = 0,
            text: [text_capacity]u8 = @splat(0),
            text_len: u16 = 0,
            split: u16 = 0,
            /// Domain text is the array name. Enum text splits the array
            /// name from the packed label sequence.
            domain: Domain = .{},
            enum_label_count: u16 = 0,
            composite_field_count: u16 = 0,
            /// Enum layout version (2: explicit label OIDs, keys and sort
            /// orders) and, in version 2, the OID range the type took at
            /// CREATE (type, array, original labels; domains lane).
            enum_version: u8 = 1,
            enum_width: u32 = 0,

            pub fn largeObjectLength(self: *const Object) u64 {
                if (comptime text_capacity < 8) return 0;
                return if (self.text_len == 8) @import("std").mem.readInt(u64, self.text[0..8], .little) else 0;
            }

            pub fn setLargeObjectLength(self: *Object, length: u64) Error!void {
                self.text_len = 0;
                if (length == 0) return;
                if (comptime text_capacity < 8) return error.TextCapacity;
                @import("std").mem.writeInt(u64, self.text[0..8], length, .little);
                self.text_len = 8;
            }

            pub fn oidWidth(self: *const Object) u32 {
                if (self.kind == .composite_type) return 3;
                // An extension's member objects (B11 wave 7).
                if (self.kind == .extension) return @import("extensions.sig").oid_block;
                if (self.kind == .enum_type and self.enum_version != 1) return self.enum_width;
                if (userType(self.kind)) return 2 + @as(u32, self.enum_label_count);
                if (defaultAcl(self.kind)) return @intFromBool(self.oid != 0);
                if (self.kind == .default_acl) return @intFromBool(self.oid >= first_oid);
                return @intFromBool(ownsOid(self.kind));
            }

            pub fn arrayName(self: *const Object) []const u8 {
                return if (self.kind == .domain and self.domain.version == 1) self.textSlice() else self.text[0..self.split];
            }

            /// A version-2 domain's DEFAULT expression text (empty: none).
            pub fn domainDefault(self: *const Object) []const u8 {
                return if (self.kind == .domain and self.domain.version != 1) self.text[self.split..self.text_len] else "";
            }

            pub fn enumLabels(self: *const Object) EnumLabels {
                return .{ .bytes = self.text[self.split..self.text_len] };
            }

            /// An enum's labels with OIDs, sort keys and sort orders.
            pub fn enumEntries(self: *const Object) EnumEntries {
                return .{ .bytes = self.text[self.split..self.text_len], .version = self.enum_version, .type_oid = self.oid };
            }

            /// A statistics object's column numbers and expression texts.
            pub fn statisticsColumns(self: *const Object) []const u8 {
                return self.text[0..self.split];
            }

            pub fn statisticsExpressions(self: *const Object) StatisticsExpressions {
                return .{ .bytes = self.text[self.split..self.text_len] };
            }

            pub fn compositeFields(self: *const Object) CompositeFields {
                const end: usize = if (self.enum_width != 0) self.split + self.enum_width - 1 else self.text_len;
                return .{ .bytes = self.text[self.split..end] };
            }

            /// A row type's attribute history (row_versions.sig; empty: every
            /// attribute has version 0). A composite type's follows its
            /// attributes: `enum_width` is their byte length + 1 (0: none).
            pub fn history(self: *const Object) []const u8 {
                if (self.kind == .row_history) return self.textSlice();
                if (self.enum_width == 0) return "";
                return self.text[self.split + self.enum_width - 1 .. self.text_len];
            }

            /// Appends a composite type's history to its attributes (text
            /// up to text_len).
            pub fn setHistory(self: *Object, bytes: []const u8) Error!void {
                self.enum_width = 0;
                if (bytes.len == 0) return;
                if (bytes.len > text_capacity - self.text_len) return error.TextCapacity;
                @memcpy(self.text[self.text_len..][0..bytes.len], bytes);
                self.enum_width = @as(u32, self.text_len - self.split) + 1;
                self.text_len += @intCast(bytes.len);
            }

            /// Whether values of the type may be older than it: not as
            /// CREATE left it (every version its OID), or from before
            /// versions.
            fn altered(self: *const Object) bool {
                if (self.kind == .row_history) return true;
                if (self.kind != .composite_type) return false;
                if (self.enum_width == 0) return self.composite_field_count != 0;
                const stamp = row_versions.stampOf(self.history());
                return stamp.version != self.oid or stamp.dropped != 0;
            }

            /// A range type's pg_range facts (range types lane).
            /// A base type's pg_type columns (null: a shell type).
            pub fn baseInfo(self: *const Object) ?BaseInfo {
                if (self.kind != .base_type or self.flags & base_type_defined == 0) return null;
                return decodeBaseInfo(self.text[self.split..self.text_len]);
            }

            /// A base type's DEFAULT text (empty: none).
            pub fn baseDefault(self: *const Object) []const u8 {
                if (self.baseInfo() == null) return "";
                return self.text[self.split + base_info_bytes .. self.text_len];
            }

            pub fn rangeInfo(self: *const Object) RangeInfo {
                return decodeRangeInfo(self.text[self.split..self.text_len]) orelse .{};
            }

            /// A multirange type's range type OID (range types lane).
            pub fn multirangeRange(self: *const Object) u32 {
                if (self.text_len - self.split != multirange_info_bytes) return 0;
                return @import("std").mem.readInt(u32, self.text[self.split..][0..4], .little);
            }

            pub fn compositeRelationOid(self: *const Object) u32 {
                return self.oid + 2;
            }

            pub fn textSlice(self: *const Object) []const u8 {
                return self.text[0..self.text_len];
            }

            /// A server's srvversion (server_options: it ends where the
            /// options begin; round 6).
            pub fn serverVersionText(self: *const Object) []const u8 {
                const end: usize = if (self.flags & server_options != 0) self.grant_flags else self.text_len;
                return self.text[self.split..end];
            }

            /// fdwoptions / srvoptions / umoptions: `name=value` entries,
            /// each NUL-terminated (empty: NULL).
            pub fn optionEntries(self: *const Object) []const u8 {
                return switch (self.kind) {
                    .server => if (self.flags & server_options != 0) self.text[self.grant_flags..self.text_len] else "",
                    .fdw, .user_mapping, .tablespace => self.textSlice(),
                    else => "",
                };
            }

            /// A subscription's slot name (0), synchronous_commit (1) and
            /// publications (from 2 on); null past the last.
            pub fn subscriptionPart(self: *const Object, index: usize) ?[]const u8 {
                var rest = self.text[self.split..self.text_len];
                var at: usize = 0;
                while (std.mem.indexOfScalar(u8, rest, 0)) |end| : (at += 1) {
                    if (at == index) return rest[0..end];
                    rest = rest[end + 1 ..];
                }
                return null;
            }

            pub fn usingText(self: *const Object) []const u8 {
                return self.text[0..self.split];
            }

            pub fn checkText(self: *const Object) []const u8 {
                return self.text[self.split..self.text_len];
            }

            pub fn roleList(self: *const Object) []const u32 {
                return self.roles[0..self.role_count];
            }

            pub fn setText(self: *Object, first: []const u8, second: []const u8) Error!void {
                if (first.len + second.len > text_capacity) return error.TextCapacity;
                @memcpy(self.text[0..first.len], first);
                @memcpy(self.text[first.len..][0..second.len], second);
                self.split = @intCast(first.len);
                self.text_len = @intCast(first.len + second.len);
            }

            pub fn setName(self: *Object, value: []const u8) Error!void {
                if (value.len > config.name_bytes) return error.NameCapacity;
                self.name = .{ .len = value.len };
                @memcpy(self.name.bytes[0..value.len], value);
            }
        };

        items: [capacity]Object = @splat(.{}),
        /// Bumped by every committed version of a role, membership or role
        /// settings row (login caches compare it; see Database.roleAuthGeneration).
        auth_generation: u64 = 0,
        /// A trigger_state object was inserted since the store opened: the
        /// row write paths look for one only then.
        trigger_states: bool = false,
        /// Bit (type OID mod 32) of every row type altered since the store
        /// opened (or before it, per replayed object): only expressions over
        /// those types look at value stamps (reshapedType).
        reshaped: u32 = 0,
        /// The same for catalog_size and depend_removed objects.
        catalog_writes: bool = false,
        /// The same for builtin_routine_acl rows of a cast function.
        cast_acls: bool = false,
        /// A `.database` row of this very database was inserted since the
        /// store opened: without one the default owner has it.
        own_database: bool = false,
        /// Any `.database` row was inserted: pg_database reads them then.
        database_rows: bool = false,

        fn authKind(kind: Kind) bool {
            return kind == .role or kind == .role_settings or kind == .member;
        }

        fn created(o: *const Object, snap: storage.Snapshot) bool {
            if (o.xmin_csn != 0) return o.xmin_csn <= snap.csn;
            return snap.own(o.xmin) and o.xmin_cid < snap.cid;
        }

        fn deleted(o: *const Object, snap: storage.Snapshot) bool {
            if (o.xmax.epoch == 0) return false;
            if (o.xmax_csn != 0) return o.xmax_csn <= snap.csn;
            return snap.own(o.xmax) and o.xmax_cid < snap.cid;
        }

        pub fn visible(o: *const Object, snap: storage.Snapshot) bool {
            return o.used and created(o, snap) and !deleted(o, snap);
        }

        /// Same identity: the key of its kind.
        pub fn sameKey(a: *const Object, b: *const Object) bool {
            if (a.kind != b.kind) return false;
            return switch (a.kind) {
                .role, .policy, .fdw, .server, .publication, .statistics, .user_mapping, .tablespace, .access_method, .subscription, .database => a.oid == b.oid,
                .shared_version => true,
                // One transform per type and language.
                .transform => a.target == b.target and a.grantee == b.grantee,
                .routine_transform, .routine_support, .replication_origin => a.target == b.target,
                .relation_state => a.target == b.target and a.grantee == b.grantee and a.sub == b.sub,
                .publication_table, .publication_schema => a.oid == b.oid and a.target == b.target and a.grantee == b.grantee,
                .index_inherits => a.target == b.target,
                .trigger_state => a.target == b.target and a.grantee == b.grantee,
                .row_history => a.target == b.target,
                .catalog_size => a.target == b.target,
                .depend_removed => a.target == b.target and a.grantee == b.grantee and a.sub == b.sub,
                .fk_clone => a.oid == b.oid,
                .domain, .enum_type, .composite_type, .collation, .domain_constraint, .range_type, .multirange_type, .base_type => a.oid == b.oid and a.target == b.target,
                .extension => a.oid == b.oid,
                .opfamily, .opclass, .ts_parser, .ts_template, .ts_dict, .ts_config, .conversion, .language, .event_trigger, .operator, .amop, .amproc => a.oid == b.oid,
                .large_object_default_acl => a.target == b.target and a.grantee == b.grantee,
                // Grant rows and memberships are keyed by their grantor too
                // (sub: 0 for the owner / legacy rows, else the grantor).
                .member, .acl, .schema_acl, .column_acl, .type_acl, .sequence_acl, .database_acl, .peer_database_acl,
                .large_object_acl, .builtin_routine_acl, .routine_default_acl => a.target == b.target and a.grantee == b.grantee and a.sub == b.sub,
                // Parents by their OID, grantee rows by (owner, grantee,
                // namespace, objtype in the oid).
                .default_acl => a.target == b.target and a.grantee == b.grantee and a.sub == b.sub and a.oid == b.oid,
                .relation, .schema_acl_state, .schema_owner, .large_object => a.target == b.target,
                .role_settings => a.target == b.target and a.grantee == b.grantee,
                .comment => a.grantee == b.grantee and a.target == b.target and a.sub == b.sub,
                _ => false,
            };
        }

        /// The visible version with `key`'s identity.
        pub fn findKey(self: *const Self, key: *const Object, snap: storage.Snapshot) ?usize {
            for (&self.items, 0..) |*o, index| if (visible(o, snap) and sameKey(o, key)) return index;
            return null;
        }

        /// The wrapper of the server whose OID `server` spells.
        pub fn foreignWrapperName(self: *const Self, server: []const u8, snap: storage.Snapshot) []const u8 {
            const oid = std.fmt.parseInt(u32, server, 10) catch return "";
            const index = self.byOid(.server, oid, snap) orelse return "";
            const fdw = self.byOid(.fdw, self.items[index].target, snap) orelse return "";
            return self.items[fdw].name.slice();
        }

        pub fn byOid(self: *const Self, kind: Kind, oid: u32, snap: storage.Snapshot) ?usize {
            for (&self.items, 0..) |*o, index| if (o.kind == kind and o.oid == oid and visible(o, snap)) return index;
            return null;
        }

        /// A visible named object (policies: of table `target`).
        pub fn byName(self: *const Self, kind: Kind, target: u32, name: []const u8, snap: storage.Snapshot) ?usize {
            for (&self.items, 0..) |*o, index| {
                if (o.kind != kind or !visible(o, snap) or !types.same(o.name.slice(), name)) continue;
                if (scoped(kind) and o.target != target) continue;
                return index;
            }
            return null;
        }

        pub fn userTypeNameTaken(self: *const Self, namespace: u32, name: []const u8, snap: storage.Snapshot) bool {
            for (&self.items) |*o| if (userType(o.kind) and o.target == namespace and visible(o, snap)) {
                if (types.same(o.name.slice(), name) or types.same(o.arrayName(), name)) return true;
            };
            // information_schema's own domains are no stored objects.
            return namespace == information_schema.namespace and information_schema.domainTypeNamed(name) != null;
        }

        pub fn pendingUserTypeName(self: *const Self, namespace: u32, name: []const u8, snap: storage.Snapshot) ?u16 {
            for (&self.items) |*o| {
                const other = pendingOf(o, snap) orelse continue;
                if (userType(o.kind) and o.target == namespace and (types.same(o.name.slice(), name) or types.same(o.arrayName(), name))) return other;
            }
            return null;
        }

        pub fn pendingCompositeRelationName(self: *const Self, namespace: u32, name: []const u8, snap: storage.Snapshot) ?u16 {
            for (&self.items) |*o| {
                if (o.kind != .composite_type or o.target != namespace or !types.same(o.name.slice(), name)) continue;
                if (pendingOf(o, snap)) |other| return other;
            }
            return null;
        }

        /// The live transaction (other than the snapshot's) holding an
        /// uncommitted version of `o`, if any.
        pub fn pendingOf(o: *const Object, snap: storage.Snapshot) ?u16 {
            if (!o.used) return null;
            if (o.xmin_csn == 0 and !snap.own(o.xmin)) return o.xmin.slot;
            if (o.xmax.epoch != 0 and o.xmax_csn == 0 and !snap.own(o.xmax)) return o.xmax.slot;
            return null;
        }

        /// Another live transaction creating or deleting an object with
        /// this identity, or (for named kinds) this name.
        pub fn pendingConflict(self: *const Self, key: *const Object, snap: storage.Snapshot) ?u16 {
            for (&self.items) |*o| {
                const other = pendingOf(o, snap) orelse continue;
                if (sameKey(o, key)) return other;
                if (named(key.kind) and o.kind == key.kind and types.same(o.name.slice(), key.name.slice()) and (!scoped(key.kind) or o.target == key.target)) return other;
            }
            return null;
        }

        /// Another live transaction with an uncommitted object that names
        /// `oid` (as a role, table, wrapper or object of a comment).
        pub fn pendingReference(self: *const Self, oid: u32, snap: storage.Snapshot) ?u16 {
            for (&self.items) |*o| {
                const other = pendingOf(o, snap) orelse continue;
                const large_object = o.kind == .large_object or o.kind == .large_object_acl or
                    (o.kind == .comment and o.grantee == class_large_object);
                if (o.owner == oid or (!large_object and (o.oid == oid or o.target == oid or o.grantee == oid)) or
                    (o.kind == .large_object_acl and o.grantee == oid) or
                    (o.kind == .routine_default_acl and @as(u32, @bitCast(o.sub)) == oid)) return other;
                for (o.roleList()) |role| if (role == oid) return other;
            }
            return null;
        }

        /// A free entry, reclaiming versions dead at `horizon` first when full.
        pub fn allocate(self: *Self, horizon: u64) Error!usize {
            for (&self.items, 0..) |*o, index| if (!o.used) return index;
            _ = self.vacuum(horizon);
            for (&self.items, 0..) |*o, index| if (!o.used) return index;
            return error.TableCapacity;
        }

        /// Catalog object versions no snapshot point can see (capacity
        /// lane, RB-21): one long snapshot keeps only what it can read.
        pub fn vacuumIntervals(self: *Self, horizon: storage.Horizon) usize {
            var freed: usize = 0;
            for (&self.items) |*o| if (o.used and o.xmax.epoch != 0 and o.xmax_csn != 0 and o.xmin_csn != 0 and
                !horizon.sees(o.xmin_csn, o.xmax_csn))
            {
                o.* = .{};
                freed += 1;
            };
            return freed;
        }

        /// A free entry, reclaiming versions no snapshot point sees first.
        pub fn allocateAt(self: *Self, horizon: storage.Horizon) Error!usize {
            for (&self.items, 0..) |*o, index| if (!o.used) return index;
            _ = self.vacuumIntervals(horizon);
            for (&self.items, 0..) |*o, index| if (!o.used) return index;
            return error.TableCapacity;
        }

        pub fn vacuum(self: *Self, horizon: u64) usize {
            var freed: usize = 0;
            for (&self.items) |*o| if (o.used and o.xmax.epoch != 0 and o.xmax_csn != 0 and o.xmax_csn <= horizon) {
                o.* = .{};
                freed += 1;
            };
            return freed;
        }

        /// Writes `value` as a new version created by `xmin` (csn 0: uncommitted).
        pub fn insert(self: *Self, index: usize, value: *const Object, xmin: storage.TxRef, cid: u32, csn: u64) void {
            const o = &self.items[index];
            o.* = value.*;
            o.used = true;
            o.xmin = xmin;
            o.xmin_cid = cid;
            o.xmin_csn = csn;
            o.xmax = .{};
            o.xmax_cid = 0;
            o.xmax_csn = 0;
            if (csn != 0 and authKind(o.kind)) self.auth_generation +%= 1;
            if (o.kind == .trigger_state) self.trigger_states = true;
            if (o.altered()) self.reshaped |= reshapedBit(if (o.kind == .row_history) o.target else o.oid);
            if (o.kind == .catalog_size or o.kind == .depend_removed) self.catalog_writes = true;
            if (o.kind == .builtin_routine_acl and castRoutine(o.target)) self.cast_acls = true;
            if (o.kind == .database) {
                self.database_rows = true;
                if (o.sub == database_own) self.own_database = true;
            }
        }

        /// A table's row type OID is the table's plus a multiple of 32, so
        /// both spellings name the same bit.
        fn reshapedBit(oid: u32) u32 {
            return @as(u32, 1) << @intCast(oid & 31);
        }

        /// Whether row type `oid` may have been altered (no false "no").
        pub fn reshapedType(self: *const Self, oid: u32) bool {
            return self.reshaped & reshapedBit(oid) != 0;
        }

        /// Whether some version of row type `oid` (`of_table`: a table's)
        /// has an attribute history. The planner asks: types share the bits
        /// of `reshaped`, and a column of a type taken for altered is read
        /// through a cast that no index serves.
        pub fn typeAltered(self: *const Self, oid: u32, of_table: ?u32) bool {
            if (!self.reshapedType(oid)) return false;
            for (&self.items) |*o| {
                if (!o.used or !o.altered()) continue;
                if (o.kind == .row_history) {
                    if (of_table != null and o.target == of_table.?) return true;
                } else if (o.oid == oid) return true;
            }
            return false;
        }

        /// The attribute history of row type `oid`: a composite type's, or
        /// (`of_table`) that of a table's row type. Null: as CREATE left it
        /// (a composite type's versions are its OID, a table's 0), told
        /// without a look at the catalogue.
        pub fn typeHistory(self: *const Self, oid: u32, of_table: ?u32, snap: storage.Snapshot) ?[]const u8 {
            if (!self.reshapedType(oid)) return null;
            if (of_table) |table| {
                for (&self.items) |*o| if (o.kind == .row_history and o.target == table and visible(o, snap)) return o.history();
                return null;
            }
            const index = self.byOid(.composite_type, oid, snap) orelse return null;
            const object = &self.items[index];
            return if (object.altered()) object.history() else null;
        }

        /// The sizes given to system catalog `oid` (catalog_size).
        pub fn catalogSize(self: *const Self, oid: u32, snap: storage.Snapshot) ?*const Object {
            if (!self.catalog_writes) return null;
            for (&self.items) |*o| if (o.kind == .catalog_size and o.target == oid and visible(o, snap)) return o;
            return null;
        }

        /// Whether view `view`'s dependency on column number `number` of
        /// relation `table` was deleted (depend_removed).
        pub fn dependencyRemoved(self: *const Self, view: u32, table: u32, number: i32, snap: storage.Snapshot) bool {
            if (!self.catalog_writes) return false;
            for (&self.items) |*o| {
                if (o.kind == .depend_removed and o.target == table and o.grantee == view and o.sub == number and visible(o, snap)) return true;
            }
            return false;
        }

        /// The recorded tgenabled of table `table`'s clone of row trigger
        /// `trigger` (0: its internal triggers), if any.
        pub fn triggerState(self: *const Self, table: u32, trigger: u32, snap: storage.Snapshot) ?u8 {
            if (!self.trigger_states) return null;
            for (&self.items) |*o| {
                if (o.kind == .trigger_state and o.target == table and o.grantee == trigger and visible(o, snap)) return @intCast(o.flags);
            }
            return null;
        }

        pub fn mark(self: *Self, index: usize, xmax: storage.TxRef, cid: u32) void {
            const o = &self.items[index];
            o.xmax = xmax;
            o.xmax_cid = cid;
            o.xmax_csn = 0;
        }

        pub fn undoInsert(self: *Self, index: usize) void {
            self.items[index] = .{};
        }

        pub fn undoDelete(self: *Self, index: usize) void {
            const o = &self.items[index];
            o.xmax = .{};
            o.xmax_cid = 0;
            o.xmax_csn = 0;
        }

        pub fn stampInsert(self: *Self, index: usize, csn: u64) void {
            self.items[index].xmin_csn = csn;
            if (authKind(self.items[index].kind)) self.auth_generation +%= 1;
        }

        pub fn stampDelete(self: *Self, index: usize, csn: u64) void {
            self.items[index].xmax_csn = csn;
            if (authKind(self.items[index].kind)) self.auth_generation +%= 1;
        }

        /// Uncommitted versions (leak checks).
        pub fn pending(self: *const Self) usize {
            var count: usize = 0;
            for (&self.items) |*o| if (o.used and (o.xmin_csn == 0 or (o.xmax.epoch != 0 and o.xmax_csn == 0))) {
                count += 1;
            };
            return count;
        }

        // ---- roles, privileges and row security ------------------------

        /// Role attributes (null: no such role).
        pub fn roleFlags(self: *const Self, oid: u32, snap: storage.Snapshot) ?u32 {
            if (oid == bootstrap_role) return role_attributes;
            if (predefinedRole(oid)) return role_inherit;
            const index = self.byOid(.role, oid, snap) orelse return null;
            return self.items[index].flags;
        }

        pub fn roleName(self: *const Self, oid: u32, snap: storage.Snapshot) ?[]const u8 {
            if (oid == bootstrap_role) return bootstrap_name;
            if (predefinedName(oid)) |name| return name;
            const index = self.byOid(.role, oid, snap) orelse return null;
            return self.items[index].name.slice();
        }

        pub fn roleByName(self: *const Self, name: []const u8, snap: storage.Snapshot) ?u32 {
            if (types.same(name, bootstrap_name)) return bootstrap_role;
            if (predefinedByName(name)) |oid| return oid;
            const index = self.byName(.role, 0, name, snap) orelse return null;
            return self.items[index].oid;
        }

        pub fn superuser(self: *const Self, oid: u32, snap: storage.Snapshot) bool {
            const flags = self.roleFlags(oid, snap) orelse return false;
            return flags & role_superuser != 0;
        }

        pub fn membershipInherits(self: *const Self, entry: *const Object, snap: storage.Snapshot) bool {
            if (entry.flags != 0) return entry.flags & member_inherit != 0;
            return (self.roleFlags(entry.grantee, snap) orelse 0) & role_inherit != 0;
        }

        pub fn membershipCanSet(entry: *const Object) bool {
            return entry.flags == 0 or entry.flags & member_set != 0;
        }

        /// Walk either all edges (cycle detection) or only edges that allow
        /// the requested use of a membership.
        pub fn membershipPath(self: *const Self, member: u32, group: u32, path: MembershipPath, snap: storage.Snapshot) bool {
            if (member == group) return true;
            // The database's owner is the one member pg_database_owner has.
            const database_owner = if (group == role_pg_database_owner) self.databaseOwner(snap) else public_role;
            // Breadth-first over at most `capacity` roles.
            var queue: [capacity + 1]u32 = undefined;
            queue[0] = member;
            var count: usize = 1;
            var next: usize = 0;
            while (next < count) : (next += 1) {
                const current = queue[next];
                // Built-in memberships: the database owner is implicitly
                // pg_database_owner; pg_monitor is a
                // member of pg_read_all_settings, pg_read_all_stats and
                // pg_stat_scan_tables (inherit and set, granted at initdb).
                if (database_owner != public_role and current == database_owner) return true;
                if (current == role_pg_monitor) {
                    for (monitor_members) |implied| if (implied == group) return true;
                }
                for (&self.items) |*o| {
                    if (o.kind != .member or o.grantee != current or !visible(o, snap)) continue;
                    if (path == .inherit and !self.membershipInherits(o, snap)) continue;
                    if (path == .set and !membershipCanSet(o)) continue;
                    if (o.target == group) return true;
                    var known = false;
                    for (queue[0..count]) |seen| known = known or seen == o.target;
                    if (!known and count < queue.len) {
                        queue[count] = o.target;
                        count += 1;
                    }
                }
                if (current == role_pg_monitor) for (monitor_members) |implied| {
                    var known = false;
                    for (queue[0..count]) |seen| known = known or seen == implied;
                    if (!known and count < queue.len) {
                        queue[count] = implied;
                        count += 1;
                    }
                };
            }
            return false;
        }

        /// Who owns the database this store holds (pg_database.datdba).
        pub fn databaseOwner(self: *const Self, snap: storage.Snapshot) u32 {
            if (!self.own_database) return default_database_owner;
            for (&self.items) |*o| if (o.kind == .database and o.sub == database_own and visible(o, snap)) return o.owner;
            return default_database_owner;
        }

        /// The highest version of the shared objects this store has seen
        /// (0: it never belonged to a cluster).
        pub fn sharedVersion(self: *const Self, snap: storage.Snapshot) u64 {
            for (&self.items) |*o| if (o.kind == .shared_version and visible(o, snap)) return std.mem.readInt(u64, o.text[0..8], .little);
            return 0;
        }

        /// A role holds `privileged` through membership (inherited) in a
        /// predefined role: pg_read_all_data (SELECT on every relation,
        /// USAGE on every schema), pg_write_all_data (INSERT, UPDATE,
        /// DELETE, USAGE on schemas) and pg_maintain (MAINTAIN).
        pub fn predefinedPrivileges(self: *const Self, role: u32, snap: storage.Snapshot) u32 {
            var held: u32 = 0;
            if (self.memberOf(role, role_pg_read_all_data, true, snap)) held |= priv_select | priv_usage;
            if (self.memberOf(role, role_pg_write_all_data, true, snap)) held |= priv_insert | priv_update | priv_delete | priv_usage;
            if (self.memberOf(role, role_pg_maintain, true, snap)) held |= priv_maintain;
            return held;
        }

        pub fn memberOf(self: *const Self, member: u32, group: u32, inherit: bool, snap: storage.Snapshot) bool {
            return self.membershipPath(member, group, if (inherit) .inherit else .any, snap);
        }

        /// The relation object of a table (owner, RLS flags), if any.
        pub fn relation(self: *const Self, table: u32, snap: storage.Snapshot) ?usize {
            const key: Object = .{ .kind = .relation, .target = table };
            return self.findKey(&key, snap);
        }

        pub fn owner(self: *const Self, table: u32, snap: storage.Snapshot) u32 {
            const index = self.relation(table, snap) orelse return bootstrap_role;
            return self.items[index].owner;
        }

        pub fn securityFlags(self: *const Self, table: u32, snap: storage.Snapshot) u32 {
            const index = self.relation(table, snap) orelse return 0;
            return self.items[index].flags;
        }

        /// Superuser, or has the owner's privileges.
        pub fn ownsTable(self: *const Self, role: u32, table: u32, snap: storage.Snapshot) bool {
            return self.superuser(role, snap) or self.memberOf(role, self.owner(table, snap), true, snap);
        }

        /// A private schema's implicit owner USAGE and explicit additions.
        /// The owner can revoke its ordinary privilege without losing the
        /// authority to grant it again.
        pub fn schemaUsage(self: *const Self, role: u32, namespace: u32, owner_role: u32, snap: storage.Snapshot) bool {
            return self.schemaPrivilegeMask(role, namespace, owner_role, snap) & priv_usage != 0;
        }

        /// The schema's ACL was materialized by a GRANT / REVOKE.
        pub fn schemaMaterialized(self: *const Self, namespace: u32, snap: storage.Snapshot) bool {
            const key: Object = .{ .kind = .schema_acl_state, .target = namespace };
            return self.findKey(&key, snap) != null;
        }

        /// USAGE / CREATE on a schema (the public schema grants PUBLIC
        /// USAGE until its ACL is materialized; pg_read_all_data and
        /// pg_write_all_data hold USAGE everywhere).
        pub fn schemaPrivilegeMask(self: *const Self, role: u32, namespace: u32, owner_role: u32, snap: storage.Snapshot) u32 {
            var held = self.objectPrivilegeMask(.schema_acl, namespace, owner_role, role, 0, snap);
            if (namespace == public_namespace and !self.schemaMaterialized(namespace, snap)) held |= priv_usage;
            return held | (self.predefinedPrivileges(role, snap) & priv_usage);
        }

        /// The owner's marker row of a grant kind on `target`, if any.
        pub fn ownerMarker(self: *const Self, kind: Kind, target: u32, owner_role: u32, snap: storage.Snapshot) ?usize {
            for (&self.items, 0..) |*o, index| {
                if (o.kind != kind or o.target != target or o.grantee != owner_role or o.sub != 0 or !visible(o, snap)) continue;
                if (o.grant_flags & acl_explicit_owner != 0) return index;
            }
            return null;
        }

        /// The owner's own privileges on an object: its marker row's, else
        /// every privilege of the kind (a legacy schema row without USAGE
        /// leaves CREATE).
        pub fn ownerPrivileges(self: *const Self, kind: Kind, target: u32, owner_role: u32, snap: storage.Snapshot) u32 {
            for (&self.items) |*o| {
                if (o.kind != kind or o.target != target or o.grantee != owner_role or o.sub != 0 or !visible(o, snap)) continue;
                if (o.grant_flags & acl_explicit_owner != 0) return o.flags;
                if (kind == .schema_acl and o.oid == 0 and o.flags == 0) return priv_schema_create;
            }
            return if (kind == .database_acl) sharedAclPrivileges(target) else kindPrivileges(kind);
        }

        /// Whether a grant row is an ordinary grant (not the owner's marker
        /// row and not a legacy no-op grant from the owner to itself).
        pub fn grantEntry(o: *const Object, owner_role: u32) bool {
            if (o.grant_flags & acl_explicit_owner != 0) return false;
            return !(o.sub == 0 and o.grantee == owner_role);
        }

        /// Privileges `role` holds on an object through the rows of `kind`:
        /// the owner's own ones when it inherits the owner, and every grant
        /// to PUBLIC or to a role it inherits. `public_default` is PUBLIC's
        /// privilege while the ACL is not materialized (types: USAGE).
        pub fn objectPrivilegeMask(self: *const Self, kind: Kind, target: u32, owner_role: u32, role: u32, public_default: u32, snap: storage.Snapshot) u32 {
            if (self.superuser(role, snap)) return ~@as(u32, 0);
            var held: u32 = 0;
            if (self.memberOf(role, owner_role, true, snap)) held |= self.ownerPrivileges(kind, target, owner_role, snap);
            if (public_default != 0 and self.ownerMarker(kind, target, owner_role, snap) == null) held |= public_default;
            for (&self.items) |*o| {
                if (o.kind != kind or o.target != target or !visible(o, snap) or !grantEntry(o, owner_role)) continue;
                if (o.grantee == public_role or self.memberOf(role, o.grantee, true, snap)) held |= o.flags;
            }
            return held;
        }

        /// The privileges held on a relation: ownership, table-wide grants
        /// and the predefined data roles.
        pub fn tablePrivilegeMask(self: *const Self, role: u32, table: u32, snap: storage.Snapshot) u32 {
            const held = self.objectPrivilegeMask(.acl, table, self.owner(table, snap), role, 0, snap);
            return held | (self.predefinedPrivileges(role, snap) & table_privileges);
        }

        /// Column privileges of `role` on column `column` (0-based) from
        /// column grants alone (table-wide privileges apply separately).
        pub fn columnGrantMask(self: *const Self, role: u32, table: u32, column: usize, snap: storage.Snapshot) u32 {
            var held: u32 = 0;
            const super = self.superuser(role, snap);
            for (&self.items) |*o| {
                if (o.kind != .column_acl or o.target != table or !visible(o, snap)) continue;
                if (2 * column + 1 >= o.text_len) continue;
                if (super or o.grantee == public_role or self.memberOf(role, o.grantee, true, snap)) held |= columnFlags(o.text[2 * column] & 0x0f);
            }
            return held;
        }

        /// The privileges `role` holds on one column: table-wide ones plus
        /// the column's own grants.
        pub fn columnPrivilegeMask(self: *const Self, role: u32, table: u32, column: usize, snap: storage.Snapshot) u32 {
            return self.tablePrivilegeMask(role, table, snap) | self.columnGrantMask(role, table, column, snap);
        }

        /// Any column of the table (below `columns`) carries one of `wanted`
        /// through a column grant.
        pub fn anyColumnGrant(self: *const Self, role: u32, table: u32, columns: usize, wanted: u32, snap: storage.Snapshot) bool {
            for (0..columns) |column| {
                if (self.columnGrantMask(role, table, column, snap) & wanted != 0) return true;
            }
            return false;
        }

        /// Every requested privilege is required for statement access.
        pub fn tablePrivileges(self: *const Self, role: u32, table: u32, wanted: u32, snap: storage.Snapshot) bool {
            return self.tablePrivilegeMask(role, table, snap) & wanted == wanted;
        }

        /// Any requested privilege suffices for information-schema discovery.
        pub fn tableHasAnyPrivilege(self: *const Self, role: u32, table: u32, wanted: u32, snap: storage.Snapshot) bool {
            return self.tablePrivilegeMask(role, table, snap) & wanted != 0;
        }

        /// Row security applies to `role` reading or writing `table`
        /// (check_enable_rls): enabled, and the role is no superuser, has no
        /// BYPASSRLS and is not the owner unless FORCE is set.
        pub fn rowSecurity(self: *const Self, role: u32, table: u32, snap: storage.Snapshot) bool {
            const flags = self.securityFlags(table, snap);
            if (flags & rls_enabled == 0) return false;
            const attributes = self.roleFlags(role, snap) orelse 0;
            if (attributes & (role_superuser | role_bypassrls) != 0) return false;
            if (flags & rls_forced == 0 and self.memberOf(role, self.owner(table, snap), true, snap)) return false;
            return true;
        }

        fn policyApplies(self: *const Self, o: *const Object, role: u32, command: Command, snap: storage.Snapshot) bool {
            const policy_command: Command = @enumFromInt(@as(u8, @truncate(o.flags)));
            if (policy_command != .all and policy_command != command) return false;
            for (o.roleList()) |listed| {
                if (listed == public_role or self.memberOf(role, listed, true, snap)) return true;
            }
            return false;
        }

        /// Appends the combined row-security expression for `command` on
        /// `table` (rowsecurity.c): the permissive expressions OR-ed (none:
        /// `false`), AND-ed with every restrictive one. `check` selects the
        /// WITH CHECK expressions (falling back to USING), else USING.
        pub fn securityText(self: *const Self, role: u32, table: u32, command: Command, check: bool, snap: storage.Snapshot, out: []u8, length: *usize) Error!void {
            var text: Appender = .{ .out = out, .len = length };
            try text.add("((");
            var permissive: usize = 0;
            for (&self.items) |*o| {
                if (o.kind != .policy or o.target != table or o.flags & policy_permissive == 0 or !visible(o, snap)) continue;
                if (!self.policyApplies(o, role, command, snap)) continue;
                const expression = policyExpression(o, check) orelse continue;
                if (permissive != 0) try text.add(") OR (");
                try text.add(expression);
                permissive += 1;
            }
            if (permissive == 0) try text.add("false");
            try text.add("))");
            for (&self.items) |*o| {
                if (o.kind != .policy or o.target != table or o.flags & policy_permissive != 0 or !visible(o, snap)) continue;
                if (!self.policyApplies(o, role, command, snap)) continue;
                const expression = policyExpression(o, check) orelse continue;
                try text.add(" AND (");
                try text.add(expression);
                try text.add(")");
            }
        }

        /// The permissive half of securityText: `((p1) OR (p2))`, `((false))`
        /// when no permissive policy has an expression for the command
        /// (add_with_check_options' default deny). Returns how many
        /// permissive expressions were found.
        pub fn permissiveText(self: *const Self, role: u32, table: u32, command: Command, check: bool, snap: storage.Snapshot, out: []u8, length: *usize) Error!usize {
            var text: Appender = .{ .out = out, .len = length };
            try text.add("((");
            var permissive: usize = 0;
            for (&self.items) |*o| {
                if (o.kind != .policy or o.target != table or o.flags & policy_permissive == 0 or !visible(o, snap)) continue;
                if (!self.policyApplies(o, role, command, snap)) continue;
                const expression = policyExpression(o, check) orelse continue;
                if (permissive != 0) try text.add(") OR (");
                try text.add(expression);
                permissive += 1;
            }
            if (permissive == 0) try text.add("false");
            try text.add("))");
            return permissive;
        }

        /// The restrictive policies of `table` applying to `role` and
        /// `command` with an expression, sorted by name (rowsecurity.c's
        /// sort_policies_by_name): their item indexes into `out`.
        pub fn restrictivePolicies(self: *const Self, role: u32, table: u32, command: Command, check: bool, snap: storage.Snapshot, out: []usize) Error!usize {
            var count: usize = 0;
            for (&self.items, 0..) |*o, index| {
                if (o.kind != .policy or o.target != table or o.flags & policy_permissive != 0 or !visible(o, snap)) continue;
                if (!self.policyApplies(o, role, command, snap)) continue;
                if (policyExpression(o, check) == null) continue;
                if (count == out.len) return error.ProgramLimitExceeded;
                var at = count;
                while (at > 0 and std.mem.order(u8, self.items[out[at - 1]].name.slice(), o.name.slice()) == .gt) : (at -= 1) out[at] = out[at - 1];
                out[at] = index;
                count += 1;
            }
            return count;
        }

        /// The expression of policy item `index` (WITH CHECK when `check`
        /// and present, else USING).
        pub fn policyItemText(self: *const Self, index: usize, check: bool) ?[]const u8 {
            return policyExpression(&self.items[index], check);
        }

        fn policyExpression(o: *const Object, check: bool) ?[]const u8 {
            if (check and o.flags & policy_check != 0) return o.checkText();
            if (o.flags & policy_using != 0) return o.usingText();
            return null;
        }

        /// The comment on (classoid, object, sub); classoid 0 matches any
        /// catalog (obj_description(oid)).
        pub fn description(self: *const Self, object: u32, classoid: u32, sub: i32, snap: storage.Snapshot) ?[]const u8 {
            for (&self.items) |*o| {
                if (o.kind != .comment or o.target != object or o.sub != sub or !visible(o, snap)) continue;
                if (classoid != 0 and o.grantee != classoid) continue;
                // Role comments are shared (pg_shdescription).
                if (classoid == 0 and o.grantee == class_authid) continue;
                return o.textSlice();
            }
            return null;
        }

        // ---- change records (ops 70 / 71) ------------------------------

        pub fn encodeCreate(writer: anytype, o: *const Object) Error!void {
            try writer.int(u8, @intFromEnum(o.kind));
            try writer.int(u32, o.oid);
            try writer.int(u32, o.target);
            try writer.int(u32, o.grantee);
            try writer.int(i32, o.sub);
            try writer.int(u32, o.owner);
            try writer.int(u32, o.flags);
            try writer.int(u32, o.grant_flags);
            try writer.name(o.name.slice());
            try writer.int(u8, o.role_count);
            for (o.roleList()) |role| try writer.int(u32, role);
            try writer.int(u16, o.text_len);
            try writer.bytes(o.textSlice());
            try writer.int(u16, o.split);
            if (o.kind == .domain and o.domain.version != 1) {
                // Version 2 (domains lane, B11 wave 6).
                try writer.int(u8, 2);
                try writer.int(u32, o.domain.base_oid);
                try writer.int(i32, o.domain.base_typmod);
                try writer.int(u8, @intFromEnum(o.domain.base));
                try writer.int(i32, o.domain.typmod);
                try writer.int(u8, @intFromBool(o.domain.not_null));
                try writer.int(u32, o.domain.collation);
            } else if (o.kind == .domain) {
                try writer.int(u8, 1);
                try writer.int(u8, @intFromEnum(o.domain.base));
                try writer.int(u8, @intFromBool(o.domain.not_null));
                try writer.int(u8, @intFromEnum(o.domain.comparison));
                try writer.int(i64, o.domain.bound);
            } else if (o.kind == .enum_type and o.enum_version != 1) {
                // Version 2 (domains lane): the creation OID width.
                try writer.int(u8, 2);
                try writer.int(u16, o.enum_label_count);
                try writer.int(u32, o.enum_width);
            } else if (o.kind == .enum_type) {
                try writer.int(u8, 1);
                try writer.int(u16, o.enum_label_count);
            } else if (o.kind == .composite_type) {
                // Version 2 (round 22): a history follows the attributes.
                try writer.int(u8, if (o.enum_width != 0) 2 else 1);
                try writer.int(u16, o.composite_field_count);
                if (o.enum_width != 0) try writer.int(u16, @intCast(o.enum_width - 1));
            } else if (rangeKind(o.kind)) {
                // Range types lane: the payload is in the text.
                try writer.int(u8, 1);
            }
        }

        pub fn encodeDrop(writer: anytype, o: *const Object) Error!void {
            try writer.int(u8, @intFromEnum(o.kind));
            try writer.int(u32, o.oid);
            try writer.int(u32, o.target);
            try writer.int(u32, o.grantee);
            try writer.int(i32, o.sub);
        }

        fn decodeKind(cursor: Cursor) Error!Kind {
            const raw = try cursor.int(u8);
            const known = (raw >= 1 and raw <= @intFromEnum(Kind.routine_default_acl)) or (raw >= first_lane_kind and raw <= last_lane_kind) or
                raw == @intFromEnum(Kind.collation) or (raw >= first_domain_kind and raw <= last_domain_kind) or
                raw == @intFromEnum(Kind.extension) or raw == @intFromEnum(Kind.range_type) or raw == @intFromEnum(Kind.multirange_type) or raw == @intFromEnum(Kind.base_type) or
                raw == @intFromEnum(Kind.user_mapping) or raw == @intFromEnum(Kind.index_inherits) or raw == @intFromEnum(Kind.fk_clone) or
                raw == @intFromEnum(Kind.tablespace) or
                (raw >= @intFromEnum(Kind.database) and raw <= @intFromEnum(Kind.peer_database_acl)) or raw == @intFromEnum(Kind.access_method) or raw == @intFromEnum(Kind.trigger_state) or raw == @intFromEnum(Kind.row_history) or
                raw == @intFromEnum(Kind.catalog_size) or raw == @intFromEnum(Kind.depend_removed) or
                (raw >= @intFromEnum(Kind.transform) and raw <= @intFromEnum(Kind.routine_transform)) or
                (raw >= @intFromEnum(Kind.relation_state) and raw <= @intFromEnum(Kind.replication_origin)) or
                (raw >= first_ddl_kind and raw <= last_ddl_kind) or raw == @intFromEnum(Kind.event_trigger) or raw == @intFromEnum(Kind.operator) or raw == @intFromEnum(Kind.amop) or raw == @intFromEnum(Kind.amproc);
            if (!known) return error.InvalidChangeRecord;
            return @enumFromInt(raw);
        }

        /// A key-only object (op 71); unused key fields must be zero.
        pub fn decodeDrop(bytes: []const u8, position: *usize) Error!Object {
            const cursor: Cursor = .{ .bytes = bytes, .position = position };
            var o: Object = .{ .kind = try decodeKind(cursor) };
            o.oid = try cursor.int(u32);
            o.target = try cursor.int(u32);
            o.grantee = try cursor.int(u32);
            o.sub = try cursor.int(i32);
            try checkKey(&o);
            return o;
        }

        /// The connection string holds no NUL; then a slot name exactly
        /// when the flag says so, synchronous_commit and a publication.
        fn subscriptionTextValid(o: *const Object) bool {
            if (std.mem.indexOfScalar(u8, o.text[0..o.split], 0) != null) return false;
            if (o.text_len == o.split or o.text[o.text_len - 1] != 0) return false;
            const slot = o.subscriptionPart(0) orelse return false;
            const publication = o.subscriptionPart(2) orelse return false;
            return (slot.len != 0) == (o.flags & subscription_slot != 0) and publication.len != 0;
        }

        fn checkKey(o: *const Object) Error!void {
            const ok = switch (o.kind) {
                .role, .fdw, .publication, .tablespace, .subscription => o.oid != 0 and o.target == 0 and o.grantee == 0 and o.sub == 0,
                .access_method => o.oid != 0 and o.target == 0 and o.sub == 0,
                // datid; dattablespace (0: pg_default) in grantee.
                .database => o.oid != 0 and o.target == 0 and (o.sub == 0 or o.sub == database_own),
                .shared_version => o.oid == 0 and o.target == 0 and o.grantee == 0 and o.sub == 0,
                .peer_database_acl => o.target != 0,
                .transform => o.oid >= first_oid and o.target != 0 and o.grantee != 0,
                .routine_transform => o.oid == 0 and o.target >= first_oid and o.grantee == 0 and o.sub == 0,
                .relation_state => o.oid == 0 and o.target >= first_oid and if (o.grantee == 0) o.sub >= 0 and o.sub <= 2 else o.sub == 0 and (o.grantee <= 32 or o.grantee == index_options),
                .routine_support => o.oid == 0 and o.target >= first_oid and o.grantee != 0 and o.sub == 0,
                .replication_origin => o.oid == 0 and o.target != 0 and o.target < 0xffff and o.grantee == 0 and o.sub == 0,
                .policy, .server => o.oid != 0 and o.grantee == 0 and o.sub == 0,
                .user_mapping => o.oid >= first_oid and o.target != 0 and o.sub == 0,
                .domain, .enum_type, .composite_type, .collation, .domain_constraint, .range_type, .multirange_type, .base_type => o.oid != 0 and o.target != 0 and o.grantee == 0 and o.sub == 0,
                // B11 wave 7 (functions lane): oid, schema.
                .extension => o.oid >= first_oid and o.target != 0 and o.grantee == 0 and o.sub == 0,
                // DDL-objects lane: keyed by OID (the rest of the version
                // travels in op 70 only).
                .opfamily, .opclass, .ts_parser, .ts_template, .ts_dict, .ts_config, .conversion, .language, .operator, .amop, .amproc => o.oid >= first_oid,
                .event_trigger => o.oid >= first_oid and o.target == 0 and o.grantee != 0 and o.sub == 0,
                .statistics => o.oid != 0 and o.target != 0 and o.grantee != 0 and o.sub >= -1 and o.sub <= 10000,
                .publication_table, .publication_schema => o.oid != 0 and o.target != 0 and o.grantee != 0 and o.sub == 0,
                .index_inherits => o.oid == 0 and o.target != 0 and o.grantee != 0 and o.target != o.grantee and o.sub == 0,
                .trigger_state => o.oid == 0 and o.target != 0 and o.sub == 0,
                .row_history => o.oid == 0 and o.target != 0 and o.grantee == 0 and o.sub == 0,
                .catalog_size => o.oid == 0 and o.target != 0 and o.target < first_oid and o.grantee == 0 and o.sub == 0,
                .depend_removed => o.oid == 0 and o.target >= first_oid and o.grantee >= first_oid and o.sub > 0,
                .fk_clone => o.oid >= first_oid and o.target != 0 and o.grantee != 0 and o.sub != 0,
                // Memberships and grant rows: sub 0 (owner / bootstrap /
                // legacy grantor) or the grantor's OID. Grant rows carry
                // their ACL position in `oid` (0 on legacy rows).
                .member => o.oid != 0 and o.target != 0 and o.grantee != 0,
                .acl, .schema_acl, .column_acl, .type_acl, .sequence_acl => o.target != 0,
                .database_acl => sharedAclPrivileges(o.target) != 0,
                // A parent (its pg_default_acl OID, grantee = owner) or a
                // grantee row (objtype in its oid, grantee another role).
                .default_acl => o.target != 0 and ((o.oid >= first_oid and o.grantee == o.target) or
                    (defaultObjtype(o.oid) and o.grantee != o.target)),
                // Legacy owner-issued grants keep sub = 0. Delegated grants
                // put their grantor OID in that key field, including in drops.
                .large_object_acl => o.oid == 0 and o.target != 0,
                .builtin_routine_acl => o.oid == 0 and (restrictedRoutine(o.target) or castRoutine(o.target)),
                .large_object_default_acl, .routine_default_acl => o.target != 0 and (o.kind == .routine_default_acl or o.sub == 0) and
                    ((o.oid != 0) == (o.target == o.grantee)),
                .relation, .schema_acl_state, .schema_owner, .large_object => o.oid == 0 and o.target != 0 and o.grantee == 0 and o.sub == 0,
                // setrole (0: ALTER ROLE ALL) and setdatabase (0: every database).
                .role_settings => o.oid == 0 and o.sub == 0,
                .comment => o.oid == 0 and o.target != 0 and o.sub >= 0 and switch (o.grantee) {
                    class_relation => true,
                    class_namespace, class_authid, class_fdw, class_server, class_publication, class_policy, class_large_object, class_collation, class_rewrite, class_event_trigger, class_proc, class_trigger, class_operator, class_constraint, class_type, class_statistics => o.sub == 0,
                    else => false,
                },
                _ => false,
            };
            if (!ok) return error.InvalidChangeRecord;
        }

        /// A whole version (op 70), validated field by field.
        pub fn decodeCreate(bytes: []const u8, position: *usize) Error!Object {
            const cursor: Cursor = .{ .bytes = bytes, .position = position };
            var o: Object = .{ .kind = try decodeKind(cursor) };
            o.oid = try cursor.int(u32);
            o.target = try cursor.int(u32);
            o.grantee = try cursor.int(u32);
            o.sub = try cursor.int(i32);
            o.owner = try cursor.int(u32);
            o.flags = try cursor.int(u32);
            o.grant_flags = try cursor.int(u32);
            try checkKey(&o);
            const name_len = try cursor.int(u8);
            if (name_len > config.name_bytes) return error.InvalidChangeRecord;
            const name_bytes = try cursor.take(name_len);
            for (name_bytes) |byte| if (byte == 0) return error.InvalidChangeRecord;
            o.name = .{ .len = name_len };
            @memcpy(o.name.bytes[0..name_len], name_bytes);
            const role_count = try cursor.int(u8);
            if (role_count > role_capacity) return error.InvalidChangeRecord;
            o.role_count = role_count;
            for (0..role_count) |index| o.roles[index] = try cursor.int(u32);
            const text_len = try cursor.int(u16);
            if (text_len > text_capacity) return error.InvalidChangeRecord;
            @memcpy(o.text[0..text_len], try cursor.take(text_len));
            o.text_len = text_len;
            o.split = try cursor.int(u16);
            if (o.split > o.text_len) return error.InvalidChangeRecord;
            const has_name = name_len != 0;
            const using_ok = if (o.flags & policy_using != 0) o.split != 0 else o.split == 0;
            const check_ok = if (o.flags & policy_check != 0) o.split != o.text_len else o.split == o.text_len;
            const valid = switch (o.kind) {
                // rolpassword in text[0..split] (empty: NULL), then an
                // optional 8-byte rolvaliduntil.
                .role => has_name and o.owner == 0 and o.flags & ~role_attributes == 0 and o.role_count == 0 and roleTextValid(&o),
                // A known built-in extension and its version ordinal.
                .extension => has_name and o.owner != 0 and o.role_count == 0 and o.text_len == 0 and o.split == 0 and o.grant_flags == 0 and
                    @import("extensions.sig").known(o.name.slice(), o.flags),
                .member => !has_name and o.owner != 0 and
                    (o.flags == 0 or (o.flags & member_configured != 0 and o.flags & ~(member_configured | member_inherit | member_set) == 0)) and
                    o.grant_flags <= member_admin and o.role_count == 0 and o.text_len == 0 and o.target != o.grantee and
                    (o.sub == 0 or o.owner == @as(u32, @bitCast(o.sub))),
                // Legacy table grants (sub 0, ordinal 0) keep their old rule.
                .acl => !has_name and o.role_count == 0 and o.text_len == 0 and o.owner != 0 and
                    ((o.sub == 0 and o.oid == 0 and o.flags != 0 and o.flags & ~table_privileges == 0 and o.grant_flags & ~o.flags == 0) or
                    grantRowValid(&o, table_privileges)),
                .sequence_acl, .type_acl => !has_name and o.role_count == 0 and o.text_len == 0 and o.owner != 0 and
                    grantRowValid(&o, kindPrivileges(o.kind)),
                // Owner-issued language rows name the bootstrap superuser.
                .peer_database_acl => !has_name and o.role_count == 0 and repeatsValid(&o) and o.owner != 0 and
                    grantRowValid(&o, acl_all),
                // datname (empty: the name CREATE DATABASE gave), datdba,
                // the attribute bits and datconnlimit in grant_flags.
                .database => o.owner != 0 and o.flags & ~(database_is_template | database_allow_connections) == 0 and
                    @as(i32, @bitCast(o.grant_flags)) >= -1 and o.role_count == 0 and o.text_len == 0 and o.split == 0,
                .shared_version => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 8 and o.split == 0,
                .database_acl => !has_name and o.role_count == 0 and (o.text_len == 0 or (o.target == database_target and repeatsValid(&o))) and o.owner != 0 and
                    (o.sub != 0 or o.target == database_target or o.owner == bootstrap_role) and
                    grantRowValid(&o, if (o.target == database_target) acl_all else sharedAclPrivileges(o.target)),
                .default_acl => !has_name and o.owner == o.target and o.role_count == 0 and o.split == 0 and defaultAclRowValid(&o),
                .column_acl => !has_name and o.role_count == 0 and o.owner != 0 and o.split == 0 and
                    (o.sub == 0 or o.owner == @as(u32, @bitCast(o.sub))) and columnRowValid(&o),
                .large_object => !has_name and o.owner != 0 and o.role_count == 0 and
                    (o.text_len == 0 or (o.text_len == 8 and o.largeObjectLength() != 0 and o.largeObjectLength() <= @import("large_object_pages.sig").max_size)) and o.split == 0 and
                    o.grant_flags & ~(large_object_generated_oid | large_object_privileges) == 0 and
                    (o.grant_flags & large_object_generated_oid == 0 or (o.target >= first_oid and o.target < 0xffff_ffff)) and
                    o.grant_flags & large_object_privileges & ~o.flags == 0 and
                    (o.flags == 0 or (o.flags & large_object_explicit_acl != 0 and o.flags & ~(large_object_explicit_acl | large_object_privileges) == 0)),
                .large_object_acl => !has_name and o.owner != 0 and o.role_count == 0 and o.text_len == 0 and
                    (o.sub == 0 or o.owner == @as(u32, @bitCast(o.sub))) and
                    o.flags != 0 and o.flags & ~large_object_privileges == 0 and (o.owner != o.grantee or (o.sub != 0 and o.grant_flags == 0)) and
                    o.grant_flags & ~o.flags == 0 and (o.grantee != public_role or o.grant_flags == 0),
                .large_object_default_acl => !has_name and o.owner == o.target and o.role_count == 0 and
                    o.text_len == 0 and o.split == 0 and (o.oid != 0 or o.flags != 0) and
                    o.flags & ~large_object_privileges == 0 and o.grant_flags & ~o.flags == 0 and
                    (o.grantee != public_role or o.grant_flags == 0),
                .routine_default_acl => !has_name and o.owner == o.target and o.role_count == 0 and
                    o.text_len == 0 and o.split == 0 and o.grantee != public_role and
                    (o.oid != 0 or o.flags != 0) and
                    o.flags & ~(priv_execute | (if (o.oid != 0) routine_default_public else @as(u32, 0))) == 0 and
                    o.grant_flags & ~priv_execute == 0 and o.grant_flags & ~o.flags == 0,
                .builtin_routine_acl => !has_name and o.owner != 0 and o.role_count == 0 and o.text_len == 0 and o.split == 0 and
                    o.sub == (if (o.owner == bootstrap_role) @as(i32, 0) else @as(i32, @bitCast(o.owner))) and
                    (o.flags != 0 or (o.owner == bootstrap_role and o.grantee == bootstrap_role)) and
                    o.flags & ~priv_execute == 0 and o.grant_flags & ~o.flags == 0 and
                    (o.grantee != public_role or o.grant_flags == 0),
                // Legacy schema rows: USAGE grants, or the owner without its
                // USAGE (flags 0, no marker: the owner keeps CREATE).
                .schema_acl => !has_name and o.owner != 0 and o.role_count == 0 and o.text_len == 0 and
                    ((o.sub == 0 and o.oid == 0 and o.grant_flags == 0 and (o.flags == priv_schema_usage or (o.flags == 0 and o.grantee == o.owner))) or
                    grantRowValid(&o, schema_privileges)),
                .schema_acl_state, .schema_owner => !has_name and o.owner != 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                // Legacy rows keep boolean defaults in flags; later rows
                // `name=value` entries (pg_db_role_setting.setconfig).
                .role_settings => !has_name and o.owner == 0 and o.flags & ~role_boolean_mask == 0 and
                    o.grant_flags & ~o.flags == 0 and o.role_count == 0 and o.split == 0 and
                    (o.flags != 0 or o.text_len != 0) and settingEntriesValid(o.textSlice()),
                .relation => !has_name and o.flags & ~(rls_enabled | rls_forced) == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0 and o.owner != 0,
                .policy => has_name and o.flags & ~@as(u32, 0x7ff) == 0 and (o.flags & 0xff) <= 4 and o.grant_flags == 0 and o.role_count != 0 and o.owner == 0 and using_ok and check_ok,
                .comment => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len != 0 and o.split == 0,
                // fdwoptions in text, fdwvalidator in grant_flags (round 6).
                .fdw => has_name and o.flags == 0 and o.role_count == 0 and o.split == 0 and o.owner != 0 and settingEntriesValid(o.textSlice()),
                // srvtype, srvversion, then (server_options) srvoptions from
                // grant_flags on.
                .server => has_name and o.target != 0 and o.flags & ~(server_type | server_version | server_options) == 0 and o.role_count == 0 and o.owner != 0 and
                    (o.flags & server_type != 0 or o.split == 0) and serverLayoutValid(&o),
                // umuser in grantee (0 PUBLIC), umserver in target, umoptions in text.
                .user_mapping => !has_name and o.target != 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.owner == 0 and o.split == 0 and
                    settingEntriesValid(o.textSlice()),
                .publication => has_name and o.flags & ~@as(u32, 63) == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0 and o.owner != 0,
                .tablespace => has_name and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and o.owner != 0 and settingEntriesValid(o.textSlice()),
                .access_method => has_name and (o.flags == 't' or o.flags == 'i') and o.grantee != 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0 and o.owner == 0,
                .transform => !has_name and o.owner == 0 and (o.sub != 0 or o.flags != 0) and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                .routine_transform => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and
                    o.text_len != 0 and o.text_len % 4 == 0,
                .relation_state => !has_name and o.owner == 0 and (if (o.grantee == 0) o.flags != 0 else o.flags <= 10000) and o.grant_flags == 0 and o.role_count == 0 and
                    if (o.grantee == index_options) o.flags == 0 and o.split == 0 and o.text_len != 0 and o.text[o.text_len - 1] == 0 else o.text_len == 0,
                .routine_support => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                .replication_origin => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and
                    o.text_len != 0 and o.text_len <= origin_name_bytes,
                .subscription => has_name and o.owner != 0 and o.flags & ~subscription_flags == 0 and o.grant_flags == 0 and o.role_count == 0 and
                    subscriptionTextValid(&o),
                // Column numbers (stxkeys) up to split, then the expressions
                // (stxexprs), NUL-separated. Only a single expression has
                // no kind of its own.
                .statistics => has_name and o.flags & ~all_statistics_kinds == 0 and o.grant_flags == 0 and o.role_count == 0 and
                    o.owner != 0 and o.split <= statistics_columns and
                    if (o.split == o.text_len) o.flags != 0 and o.split >= 2 else (o.flags != 0 or o.split == 0) and statisticsExpressionsValid(o.text[o.split..o.text_len]),
                // A table's column list (prattrs): two-byte attnums.
                .publication_table => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and
                    o.split == o.text_len and o.text_len % 2 == 0 and o.text_len <= 2 * publication_column_capacity,
                .publication_schema => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                .index_inherits => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                .trigger_state => !has_name and o.owner == 0 and (o.flags == 'O' or o.flags == 'D' or o.flags == 'R' or o.flags == 'A') and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                .row_history => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and o.text_len != 0 and
                    row_versions.valid(o.textSlice(), null),
                .catalog_size => !has_name and o.owner == 0 and o.role_count == 0 and o.text_len == 0,
                .depend_removed => !has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                .fk_clone => has_name and o.owner == 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len == 0,
                // Version 1 keeps only the array name (split 0); version 2
                // splits it from the DEFAULT text (checked with the version).
                .domain => has_name and o.owner != 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and o.text_len != 0 and
                    o.text[0] == '_' and if (o.split == 0) o.text_len <= config.name_bytes and !types.same(o.name.slice(), o.textSlice()) else
                    o.split <= config.name_bytes and !types.same(o.name.slice(), o.text[0..o.split]),
                .domain_constraint => has_name and o.owner == 0 and o.flags & ~(domain_constraint_not_null | domain_constraint_not_valid) == 0 and
                    o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and (o.flags & domain_constraint_not_null != 0) == (o.text_len == 0),
                .enum_type, .composite_type => has_name and o.owner != 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and
                    o.split != 0 and o.split <= config.name_bytes and o.text[0] == '_' and !types.same(o.name.slice(), o.arrayName()),
                // Range types lane: the array name, then the payload.
                .range_type, .multirange_type => has_name and o.owner != 0 and o.flags == 0 and o.grant_flags == 0 and o.role_count == 0 and
                    o.split != 0 and o.split <= config.name_bytes and o.text[0] == '_' and !types.same(o.name.slice(), o.arrayName()) and
                    if (o.kind == .range_type) decodeRangeInfo(o.text[o.split..o.text_len]) != null else o.text_len - o.split == multirange_info_bytes,
                // Round 4 (ddl lane): a shell or base type; the array name,
                // then (once defined) the BaseInfo payload and DEFAULT text.
                // A shell keeps its reserved array name with split 0 (it has
                // no array type yet: createUserTypeIn's payload .none).
                .base_type => has_name and o.owner != 0 and o.flags & ~base_type_defined == 0 and o.grant_flags == 0 and o.role_count == 0 and
                    o.text_len != 0 and o.text[0] == '_' and if (o.flags & base_type_defined != 0)
                    o.split != 0 and o.split <= config.name_bytes and !types.same(o.name.slice(), o.arrayName()) and decodeBaseInfo(o.text[o.split..o.text_len]) != null
                else
                    o.split == 0 and o.text_len <= config.name_bytes and !types.same(o.name.slice(), o.textSlice()),
                // Collations (wave 6): the payload a CREATE COLLATION stores.
                .collation => has_name and o.owner != 0 and o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and
                    collation_module.validPayload(o.flags, o.textSlice()),
                // DDL-objects lane: a name, an owner and a namespace
                // (languages have none).
                .opfamily, .opclass, .ts_parser, .ts_template, .ts_dict, .ts_config, .conversion => has_name and o.owner != 0 and o.target != 0 and
                    o.grant_flags & ~@as(u32, 1) == 0 and o.role_count == 0 and o.split == 0,
                .language => has_name and o.owner != 0 and o.target == 0 and o.grant_flags & ~@as(u32, 1) == 0 and o.role_count == 0 and o.split == 0,
                .event_trigger => has_name and o.owner != 0 and event_trigger.validFlags(o.flags) and o.grant_flags == 0 and o.role_count == 0 and o.split == 0,
                // Round 2 (routines lane): a user operator.
                .operator => has_name and o.owner != 0 and o.target != 0 and o.sub != 0 and o.grant_flags & ~(operator_merges | operator_hashes) == 0 and
                    o.role_count == 0 and o.split == 0 and validOperatorName(o.name.slice()) and decodeOperatorInfo(o.textSlice()) != null,
                .amop => !has_name and o.owner != 0 and o.target != 0 and o.flags != 0 and o.grant_flags <= 1 and o.role_count == 0 and o.split == 0 and (o.text_len == 8 or o.text_len == 12),
                .amproc => !has_name and o.owner != 0 and o.target != 0 and o.flags != 0 and o.grant_flags == 0 and o.role_count == 0 and o.split == 0 and (o.text_len == 4 or o.text_len == 8),
                _ => false,
            };
            if (!valid) return error.InvalidChangeRecord;
            if (o.kind == .domain) {
                for (o.textSlice()) |byte| if (byte == 0) return error.InvalidChangeRecord;
                const version = try cursor.int(u8);
                if (version == 2) {
                    // Version 2 (domains lane, B11 wave 6): the array name,
                    // then the DEFAULT text.
                    if (o.split == 0) return error.InvalidChangeRecord;
                    var domain: Domain = .{ .version = 2 };
                    domain.base_oid = try cursor.int(u32);
                    domain.base_typmod = try cursor.int(i32);
                    domain.base = @enumFromInt(try cursor.int(u8));
                    domain.typmod = try cursor.int(i32);
                    const not_null = try cursor.int(u8);
                    domain.collation = try cursor.int(u32);
                    if (not_null > 1 or !domainValueType(config, domain.base, domain.typmod) or domain.base_typmod < -1 or
                        (domain.collation != 0 and !@import("collation.sig").storedOid(domain.collation))) return error.InvalidChangeRecord;
                    // A built-in base is the value type itself.
                    if (domain.base_oid < first_oid) {
                        const data_type = types.typeFromOid(domain.base_oid) orelse return error.InvalidChangeRecord;
                        if (types.typeOfData(data_type) != domain.base or domain.base_typmod != domain.typmod) return error.InvalidChangeRecord;
                    }
                    domain.not_null = not_null != 0;
                    o.domain = domain;
                    return o;
                }
                if (version != 1) return error.UnsupportedLogVersion;
                if (o.split != 0) return error.InvalidChangeRecord;
                const base: types.Type = @enumFromInt(try cursor.int(u8));
                const not_null = try cursor.int(u8);
                const comparison = try cursor.int(u8);
                const bound = try cursor.int(i64);
                if (!domainBase(base) or not_null > 1 or comparison > 6 or (comparison == 0 and bound != 0)) return error.InvalidChangeRecord;
                o.domain = .{ .base = base, .not_null = not_null != 0, .comparison = @enumFromInt(comparison), .bound = bound };
            } else if (o.kind == .enum_type) {
                for (o.arrayName()) |byte| if (byte == 0) return error.InvalidChangeRecord;
                const version = try cursor.int(u8);
                if (version == 2) {
                    o.enum_version = 2;
                    o.enum_label_count = try cursor.int(u16);
                    o.enum_width = try cursor.int(u32);
                    try validateEnumEntries(&o);
                    return o;
                }
                if (version != 1) return error.UnsupportedLogVersion;
                o.enum_label_count = try cursor.int(u16);
                try validateEnumLabels(o.text[o.split..o.text_len], o.enum_label_count);
            } else if (rangeKind(o.kind)) {
                for (o.arrayName()) |byte| if (byte == 0) return error.InvalidChangeRecord;
                if (try cursor.int(u8) != 1) return error.UnsupportedLogVersion;
            } else if (o.kind == .composite_type) {
                for (o.arrayName()) |byte| if (byte == 0) return error.InvalidChangeRecord;
                const version = try cursor.int(u8);
                if (version != 1 and version != 2) return error.UnsupportedLogVersion;
                o.composite_field_count = try cursor.int(u16);
                if (version == 2) {
                    const size = try cursor.int(u16);
                    if (size > o.text_len - o.split) return error.InvalidChangeRecord;
                    o.enum_width = @as(u32, size) + 1;
                    if (o.history().len != 0 and !row_versions.valid(o.history(), o.composite_field_count)) return error.InvalidChangeRecord;
                }
                try validateCompositeFields(o.compositeFields().bytes, o.composite_field_count);
            } else if (o.kind == .base_type) {
                const array_name = if (o.split == 0) o.textSlice() else o.arrayName();
                for (array_name) |byte| if (byte == 0) return error.InvalidChangeRecord;
            } else if (o.kind == .statistics) {
                const columns = o.statisticsColumns();
                for (columns[@min(1, columns.len)..], columns[0..columns.len -| 1]) |next, prior| {
                    if (next <= prior) return error.InvalidChangeRecord;
                }
            }
            return o;
        }

        /// A grant row of privilege set `all` (privileges lane): the owner's
        /// marker row (sub 0, grantee = owner, flags its explicit privileges
        /// and options, `oid` its ACL position), or a grant with nonzero privileges,
        /// options within them, PUBLIC without options, a grantor key that
        /// matches `owner` when delegated, and a nonzero ACL position.
        fn grantRowValid(o: *const Object, all: u32) bool {
            if (o.split != 0) return false;
            if (o.grant_flags & acl_explicit_owner != 0)
                return o.sub == 0 and o.grantee == o.owner and o.flags & ~all == 0 and (o.grant_flags & ~acl_explicit_owner) & ~o.flags == 0;
            return o.oid != 0 and o.flags != 0 and o.flags & ~all == 0 and o.grant_flags & ~o.flags == 0 and
                (o.sub == 0 or o.owner == @as(u32, @bitCast(o.sub))) and !(o.sub == 0 and o.grantee == o.owner) and
                (o.grantee != public_role or o.grant_flags == 0);
        }

        /// A default_acl row: the parent holds the owner's own privileges
        /// (possibly none) and its objtype byte; a grantee row holds some
        /// privileges of its objtype (PUBLIC without options). Schemas
        /// have global entries only.
        fn defaultAclRowValid(o: *const Object) bool {
            const parent = o.oid >= first_oid;
            if (parent and o.text_len != 1) return false;
            if (!parent and (o.text_len != 0 or o.flags == 0)) return false;
            // A grantee row's OID is its objtype byte (replayed bytes: RB-10).
            if (!parent and o.oid > 0xff) return false;
            const objtype: u8 = if (parent) o.text[0] else @intCast(o.oid);
            if (!defaultObjtype(objtype)) return false;
            if (objtype == 'n' and o.sub != 0) return false;
            const all = objtypePrivileges(objtype);
            return o.flags & ~all == 0 and o.grant_flags & ~o.flags == 0 and (o.grantee != public_role or o.grant_flags == 0);
        }

        /// Column grant bytes: per column a privilege / option byte and its
        /// ACL position (both zero for a column without privileges); the
        /// row's flags and grant_flags are their unions.
        fn columnRowValid(o: *const Object) bool {
            if (o.oid != 0 or o.text_len < 2 or o.text_len % 2 != 0) return false;
            var flags: u32 = 0;
            var options: u32 = 0;
            var index: usize = 0;
            while (index + 1 < o.text_len) : (index += 2) {
                const bits = o.text[index];
                const privileges = bits & 0x0f;
                const granted = bits >> 4;
                if ((privileges == 0) != (o.text[index + 1] == 0) or granted & ~privileges != 0) return false;
                flags |= columnFlags(privileges);
                options |= columnFlags(granted);
            }
            if (o.text[o.text_len - 2] == 0) return false;
            return flags != 0 and flags == o.flags and options == o.grant_flags and (o.grantee != public_role or options == 0);
        }

        fn validateEnumLabels(bytes: []const u8, expected: u16) Error!void {
            var offset: usize = 0;
            var count: usize = 0;
            while (offset < bytes.len) {
                const length: usize = bytes[offset];
                if (length > bytes.len - offset - 1 or length > enum_label_bytes or
                    length > config.name_bytes or length > config.text_bytes) return error.InvalidChangeRecord;
                const label = bytes[offset + 1 ..][0..length];
                for (label) |byte| if (byte == 0) return error.InvalidChangeRecord;
                var earlier: EnumLabels = .{ .bytes = bytes[0..offset] };
                while (earlier.next()) |prior| if (types.same(prior, label)) return error.InvalidChangeRecord;
                offset += length + 1;
                count += 1;
            }
            if (count != expected) return error.InvalidChangeRecord;
        }

        /// Version-2 enum labels: distinct labels within the name limits,
        /// strictly increasing sort keys and sort orders, distinct OIDs that
        /// lie inside the creation range [oid + 2, oid + width) or after it.
        fn validateEnumEntries(o: *const Object) Error!void {
            if (o.enum_width < 2 or o.oid > 0xffffffff - o.enum_width) return error.InvalidChangeRecord;
            const bytes = o.text[o.split..o.text_len];
            var offset: usize = 0;
            var count: usize = 0;
            while (offset < bytes.len) {
                const length: usize = bytes[offset];
                if (length > bytes.len - offset - 1 or length > enum_label_bytes or length > config.name_bytes or length > config.text_bytes or
                    bytes.len - offset - 1 - length < enum_label_extra) return error.InvalidChangeRecord;
                for (bytes[offset + 1 ..][0..length]) |byte| if (byte == 0) return error.InvalidChangeRecord;
                offset += 1 + length + enum_label_extra;
                count += 1;
            }
            if (count != o.enum_label_count) return error.InvalidChangeRecord;
            var entries = o.enumEntries();
            var index: usize = 0;
            var last_key: u64 = 0;
            var last_order: f32 = 0;
            while (entries.next()) |entry| : (index += 1) {
                if (entry.order != entry.order) return error.InvalidChangeRecord;
                if (index != 0 and (entry.key <= last_key or !(entry.order > last_order))) return error.InvalidChangeRecord;
                const inside = entry.oid >= o.oid + 2 and entry.oid < o.oid + o.enum_width;
                if (!inside and (entry.oid < o.oid + o.enum_width or entry.oid < first_oid)) return error.InvalidChangeRecord;
                var earlier = o.enumEntries();
                for (0..index) |_| {
                    const prior = earlier.next().?;
                    if (prior.oid == entry.oid or types.same(prior.label, entry.label)) return error.InvalidChangeRecord;
                }
                last_key = entry.key;
                last_order = entry.order;
            }
        }

        fn validateCompositeFields(bytes: []const u8, expected: u16) Error!void {
            if (expected > config.columns) return error.ChangeRecordConflict;
            var fields: CompositeFields = .{ .bytes = bytes };
            var count: usize = 0;
            while (fields.bytes.len != 0) {
                // A domain attribute's prefix entry: a user domain OID.
                var prefix: usize = 0;
                if (fields.bytes[0] == 0) {
                    if (fields.bytes.len < composite_domain_prefix + 1) return error.InvalidChangeRecord;
                    const domain = fieldWord(fields.bytes[1..]);
                    if ((domain < first_oid and !information_schema.domainTypeOid(domain)) or domain > 0x7fffffff) return error.InvalidChangeRecord;
                    prefix = composite_domain_prefix;
                }
                const name_len: usize = fields.bytes[prefix];
                if (name_len == 0 or name_len > config.name_bytes or name_len > config.text_bytes or
                    prefix + name_len + composite_field_header > fields.bytes.len) return error.InvalidChangeRecord;
                const offset = bytes.len - fields.bytes.len;
                const field = fields.next().?;
                // A composite field (records lane): an allocated type OID,
                // typmod -1, checked live when the object applies.
                // A base type field (round 17): typmod a representation marker.
                if (types.typeFromOid(field.oid) == null) {
                    if (field.oid < first_oid or field.oid > 0x7fffffff or (field.typmod != -1 and types.baseFieldData(field.typmod) == null)) return error.InvalidChangeRecord;
                } else {
                    const data_type = types.typeFromOid(field.oid).?;
                    if (data_type == .record) return error.InvalidChangeRecord;
                    if (!types.validTypeTypmod(config, data_type, field.typmod)) return error.InvalidChangeRecord;
                }
                for (field.name) |byte| if (byte == 0) return error.InvalidChangeRecord;
                var earlier: CompositeFields = .{ .bytes = bytes[0..offset] };
                while (earlier.next()) |prior| if (types.same(prior.name, field.name)) return error.InvalidChangeRecord;
                count += 1;
            }
            if (count != expected) return error.InvalidChangeRecord;
        }

        /// Replay of op 70: the first free entry (validation reserved it).
        pub fn applyCreate(self: *Self, value: *const Object, epoch: u32, cid: u32, csn: u64) void {
            for (&self.items, 0..) |*o, index| if (!o.used) {
                self.insert(index, value, .{ .epoch = epoch }, cid, csn);
                return;
            };
        }

        /// Replay of op 71: the committed version is freed at once (replay
        /// has no snapshots, as for tables).
        pub fn applyDrop(self: *Self, key: *const Object) void {
            for (&self.items) |*o| if (o.used and o.xmin_csn != 0 and o.xmax.epoch == 0 and sameKey(o, key)) {
                if (authKind(o.kind)) self.auth_generation +%= 1;
                o.* = .{};
                return;
            };
        }

        /// The validation overlay: one entry per store entry, mirroring
        /// exactly what apply will do (creates take the first free entry,
        /// drops free theirs), so a validated record applies infallibly.
        pub const VObject = struct {
            used: bool = false,
            live: bool = false,
            kind: Kind = .role,
            oid: u32 = 0,
            target: u32 = 0,
            grantee: u32 = 0,
            sub: i32 = 0,
            owner: u32 = 0,
            publication_all_tables: bool = false,
            large_object_explicit_acl: bool = false,
            large_object_length: u64 = 0,
            acl_flags: u32 = 0,
            acl_options: u32 = 0,
            roles: [role_capacity]u32 = @splat(0),
            role_count: u8 = 0,
            name: V.Name = .{},
            array_name: V.Name = .{},
            oid_width: u32 = 0,
            last_statistics_column: u8 = 0,
            /// Columns a column_acl row covers (privileges lane).
            acl_columns: u16 = 0,
            /// A default_acl row's objtype (privileges lane, wave 6).
            default_objtype: u8 = 0,
            /// A version-2 domain's base type and collation (domains lane).
            base_oid: u32 = 0,
            collation: u32 = 0,
        };

        pub const Overlay = struct {
            items: [capacity]VObject = @splat(.{}),

            fn project(o: *const Object, live: bool) VObject {
                var out: VObject = .{ .used = o.used, .live = live, .kind = o.kind, .oid = o.oid, .target = o.target, .grantee = o.grantee, .sub = o.sub, .owner = o.owner, .roles = o.roles, .role_count = o.role_count, .name = o.name };
                out.oid_width = o.oidWidth();
                out.publication_all_tables = o.kind == .publication and o.flags & pub_all_tables != 0;
                out.large_object_explicit_acl = o.kind == .large_object and o.flags & large_object_explicit_acl != 0;
                if (o.kind == .large_object) out.large_object_length = o.largeObjectLength();
                if (o.kind == .large_object_acl or o.kind == .builtin_routine_acl or o.kind == .relation) {
                    out.acl_flags = o.flags;
                    out.acl_options = o.grant_flags;
                }
                if (o.kind == .statistics) out.last_statistics_column = if (o.split != 0) o.text[o.split - 1] else 0;
                if (o.kind == .column_acl) out.acl_columns = o.text_len / 2;
                // A composite type's attribute count (its attribute comments).
                if (o.kind == .composite_type) out.acl_columns = o.composite_field_count;
                if (o.kind == .default_acl) out.default_objtype = if (o.oid >= first_oid) o.text[0] else @intCast(o.oid);
                if (o.kind == .domain and o.domain.version != 1) {
                    out.base_oid = o.domain.base_oid;
                    out.collation = o.domain.collation;
                }
                if (userType(o.kind)) {
                    const name = o.arrayName();
                    out.array_name.len = name.len;
                    @memcpy(out.array_name.bytes[0..name.len], name);
                }
                return out;
            }

            /// A replayable entry is committed and never marked: apply only
            /// drops those (anything else stays used).
            pub fn init(self: *Overlay, store: *const Self) void {
                for (&self.items, &store.items) |*v, *o| {
                    const live = o.used and o.xmin_csn != 0 and o.xmax.epoch == 0;
                    v.* = project(o, live);
                }
            }

            fn asObject(v: *const VObject) Object {
                return .{ .kind = v.kind, .oid = v.oid, .target = v.target, .grantee = v.grantee, .sub = v.sub };
            }

            /// Any entry (also uncommitted or dead) owning an OID in [oid, oid + width).
            pub fn oidTaken(self: *const Overlay, oid: u32, width: u32) bool {
                for (&self.items) |*v| {
                    if (!v.used or v.oid_width == 0) continue;
                    if (@as(u64, v.oid) < @as(u64, oid) + width and @as(u64, oid) < @as(u64, v.oid) + v.oid_width) return true;
                }
                return false;
            }

            pub fn largeObjectLength(self: *const Overlay, oid: u32) ?u64 {
                for (&self.items) |*item| {
                    if (item.live and item.kind == .large_object and item.target == oid) return item.large_object_length;
                }
                return null;
            }

            pub fn roleExists(self: *const Overlay, oid: u32) bool {
                if (oid == bootstrap_role or predefinedRole(oid)) return true;
                return self.liveOid(.role, oid);
            }

            fn typeLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.domain, oid) or self.liveOid(.enum_type, oid) or self.liveOid(.composite_type, oid) or self.liveOid(.range_type, oid) or self.liveOid(.base_type, oid);
            }

            /// A live range type (range types lane: range table columns).
            pub fn rangeLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.range_type, oid);
            }

            /// A live range or multirange type, or one's array type: what a
            /// routine signature may name.
            pub fn rangeTypeLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.range_type, oid) or self.liveOid(.multirange_type, oid) or self.rangeArrayLive(oid);
            }

            pub fn rangeArrayLive(self: *const Overlay, oid: u32) bool {
                return oid > first_oid and (self.liveOid(.range_type, oid - 1) or self.liveOid(.multirange_type, oid - 1));
            }

            pub fn userTypeNameTaken(self: *const Overlay, namespace: u32, name: []const u8) bool {
                for (&self.items) |*v| if (v.live and userType(v.kind) and v.target == namespace) {
                    if (types.same(v.name.slice(), name) or (v.array_name.len != 0 and types.same(v.array_name.slice(), name))) return true;
                };
                return false;
            }

            pub fn compositeRelationNameTaken(self: *const Overlay, namespace: u32, name: []const u8) bool {
                for (&self.items) |*v| if (v.live and v.kind == .composite_type and v.target == namespace and types.same(v.name.slice(), name)) return true;
                return false;
            }

            fn liveOid(self: *const Overlay, kind: Kind, oid: u32) bool {
                for (&self.items) |*v| if (v.live and v.kind == kind and v.oid == oid) return true;
                return false;
            }

            /// A live user collation (wave 6: stored column collations).
            pub fn collationLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.collation, oid);
            }

            /// A live composite type (B11 wave 5: composite table columns).
            pub fn compositeLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.composite_type, oid);
            }

            /// The attribute count (VObject.acl_columns) of the live composite type whose
            /// relation OID (compositeRelationOid) is `relation`: its
            /// attribute comments (round 17, types lane).
            fn compositeRelationFields(self: *const Overlay, relation_oid: u32) ?usize {
                for (&self.items) |*v| {
                    if (v.live and v.kind == .composite_type and v.oid +% 2 == relation_oid) return v.acl_columns;
                }
                return null;
            }

            /// Whether a live composite type has a field of type `oid`
            /// (records lane: nested composite types).
            pub fn fieldUses(self: *const Overlay, oid: u32) bool {
                for (&self.items) |*v| {
                    if (!v.live or v.kind != .composite_type) continue;
                    const object = asObject(v);
                    var fields = object.compositeFields();
                    while (fields.next()) |field| if (field.oid == oid or (field.oid == types.record_array_oid and field.typmod == @as(i64, oid))) return true;
                }
                return false;
            }

            /// A live domain's array type (domain-routines lane: VARIADIC).
            pub fn domainArrayLive(self: *const Overlay, oid: u32) bool {
                if (information_schema.arrayDomainOf(oid) != null) return true;
                return oid > first_oid and !self.liveOid(.domain, oid) and self.liveOid(.domain, oid - 1);
            }

            /// A live base type or shell type, or a defined base type's
            /// array type (round 16: routines over base types replay).
            pub fn baseTypeLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.base_type, oid) or (oid > first_oid and self.liveOid(.base_type, oid - 1));
            }

            /// A live enum type (domains lane: enum table columns).
            pub fn enumLive(self: *const Overlay, oid: u32) bool {
                return self.liveOid(.enum_type, oid);
            }

            /// A live domain, or a live domain's array type (domains lane:
            /// domain table columns).
            pub fn domainTypeLive(self: *const Overlay, oid: u32) bool {
                // information_schema's own domains always are.
                if (information_schema.domainTypeOid(oid)) return true;
                return self.liveOid(.domain, oid) or (oid > first_oid and self.liveOid(.domain, oid - 1));
            }

            /// Op 70 against the overlay. `ctx` answers objectTableLive,
            /// objectTableColumns, objectSequenceLive, objectSchemaLive and
            /// objectOidTaken for the record so far, and notes allocated OIDs
            /// (noteObjectOid).
            pub fn create(self: *Overlay, o: *const Object, ctx: anytype) Error!void {
                const width = o.oidWidth();
                if (width != 0) {
                    if (o.oid < first_oid or o.oid > 0xffffffff - width or ctx.objectOidTaken(o.oid, width)) return error.ChangeRecordConflict;
                }
                // A shell type has no array type yet (empty array name).
                if (userType(o.kind) and (self.userTypeNameTaken(o.target, o.name.slice()) or ctx.objectRelationNameTaken(o.target, o.name.slice()) or
                    (o.arrayName().len != 0 and (self.userTypeNameTaken(o.target, o.arrayName()) or ctx.objectRelationNameTaken(o.target, o.arrayName()))))) return error.ChangeRecordConflict;
                if (o.kind == .composite_type and ctx.objectSequenceNameTaken(o.target, o.name.slice())) return error.ChangeRecordConflict;
                // Composite fields name live composite or row types (records lane).
                if (o.kind == .composite_type) {
                    var nested = o.compositeFields();
                    while (nested.next()) |field| {
                        // A user base type field (round 17, types lane): a
                        // defined base type, live in the record so far.
                        if (types.baseFieldData(field.typmod) != null) {
                            if (!self.liveOid(.base_type, field.oid)) return error.ChangeRecordConflict;
                            continue;
                        }
                        if (types.typeFromOid(field.oid) == null and !ctx.compositeLive(field.oid)) return error.ChangeRecordConflict;
                        // record[] of a composite type (records lane).
                        if (field.oid == types.record_array_oid and (field.typmod <= 0 or !ctx.compositeLive(@intCast(field.typmod)))) return error.ChangeRecordConflict;
                    }
                }
                for (&self.items) |*v| {
                    if (!v.live) continue;
                    const existing = asObject(v);
                    if (sameKey(&existing, o)) return error.ChangeRecordConflict;
                    if (publicationMembership(o.kind) and v.kind == o.kind and v.target == o.target and v.grantee == o.grantee) return error.ChangeRecordConflict;
                    // One user mapping per (server, user).
                    if (o.kind == .user_mapping and v.kind == .user_mapping and v.target == o.target and v.grantee == o.grantee) return error.ChangeRecordConflict;
                    // One default ACL per (role, namespace, objtype).
                    if (o.kind == .default_acl and o.oid >= first_oid and v.kind == .default_acl and v.oid >= first_oid and
                        v.target == o.target and v.sub == o.sub and v.default_objtype == o.text[0]) return error.ChangeRecordConflict;
                    if (!userType(o.kind) and named(o.kind) and v.kind == o.kind and (!scoped(o.kind) or v.target == o.target) and
                        types.same(v.name.slice(), o.name.slice())) return error.ChangeRecordConflict;
                    // A domain's constraint names are unique (domains lane).
                    if (o.kind == .domain_constraint and v.kind == .domain_constraint and v.target == o.target and
                        types.same(v.name.slice(), o.name.slice())) return error.ChangeRecordConflict;
                }
                if (o.kind == .role and (types.same(o.name.slice(), bootstrap_name) or reservedRoleName(o.name.slice()))) return error.ChangeRecordConflict;
                const projected = project(o, true);
                try self.references(&projected, ctx);
                for (&self.items) |*v| if (!v.used) {
                    v.* = projected;
                    // A decoded version is not yet an entry: mark it taken.
                    v.used = true;
                    if (width != 0) ctx.noteObjectOid(o.oid + width - 1);
                    // Labels ALTER TYPE ... ADD VALUE took later (domains lane).
                    if (o.kind == .enum_type and o.enum_version != 1) {
                        var entries = o.enumEntries();
                        while (entries.next()) |entry| ctx.noteObjectOid(entry.oid);
                    }
                    if (o.kind == .large_object and o.grant_flags & large_object_generated_oid != 0) ctx.noteObjectOid(o.target);
                    if (relationFile(o.kind, o.grantee)) ctx.noteObjectOid(o.flags);
                    return;
                };
                return error.ChangeRecordConflict;
            }

            /// Op 71: the live version with this identity.
            pub fn drop(self: *Overlay, key: *const Object) Error!void {
                for (&self.items) |*v| {
                    if (!v.live) continue;
                    const existing = asObject(v);
                    if (!sameKey(&existing, key)) continue;
                    if (defaultAcl(v.kind) and v.oid != key.oid) return error.ChangeRecordConflict;
                    v.* = .{};
                    return;
                }
                return error.ChangeRecordConflict;
            }

            pub fn schemaOwner(self: *const Overlay, target: u32, original: u32) u32 {
                for (&self.items) |*v| {
                    if (v.live and v.kind == .schema_owner and v.target == target) return v.owner;
                }
                return original;
            }

            fn references(self: *const Overlay, v: *const VObject, ctx: anytype) Error!void {
                const target = v.target;
                const grantee = v.grantee;
                if (v.owner != 0 and !self.roleExists(v.owner)) return error.ChangeRecordConflict;
                switch (v.kind) {
                    .statistics => {
                        const columns = ctx.objectTableColumns(grantee) orelse return error.ChangeRecordConflict;
                        if (v.last_statistics_column >= columns or !ctx.objectSchemaLive(target)) return error.ChangeRecordConflict;
                    },
                    .publication_table => {
                        if (!self.explicitPublication(target) or !ctx.objectTablePublishable(grantee)) return error.ChangeRecordConflict;
                    },
                    .publication_schema => {
                        if (!self.explicitPublication(target) or (grantee != 2200 and grantee < first_oid) or !ctx.objectSchemaLive(grantee)) return error.ChangeRecordConflict;
                    },
                    .index_inherits => if (!ctx.objectIndexLive(target) or !ctx.objectIndexLive(grantee)) return error.ChangeRecordConflict,
                    .trigger_state, .row_history => if (!ctx.objectTableLive(target)) return error.ChangeRecordConflict,
                    .relation_state => if (!ctx.objectTableLive(target) and !ctx.objectIndexLive(target)) return error.ChangeRecordConflict,
                    .fk_clone, .depend_removed => if (!ctx.objectTableLive(target) or !ctx.objectTableLive(grantee)) return error.ChangeRecordConflict,
                    .member => {
                        const group_live = self.roleExists(target);
                        const member_live = self.roleExists(grantee);
                        if (!group_live) return error.ChangeRecordConflict;
                        if (!member_live) return error.ChangeRecordConflict;
                    },
                    .acl => {
                        const table_live = ctx.objectTableLive(target);
                        if (!table_live) return error.ChangeRecordConflict;
                        if (grantee != public_role) {
                            if (!self.roleExists(grantee)) return error.ChangeRecordConflict;
                        }
                    },
                    .large_object_acl => {
                        var object_owner: ?u32 = null;
                        for (&self.items) |*entry| {
                            if (entry.live and entry.kind == .large_object and entry.target == target and entry.large_object_explicit_acl) {
                                object_owner = entry.owner;
                                break;
                            }
                        }
                        const large_owner = object_owner orelse return error.ChangeRecordConflict;
                        if ((v.sub == 0) != (large_owner == v.owner) or
                            (grantee != public_role and !self.roleExists(grantee))) return error.ChangeRecordConflict;
                    },
                    .large_object_default_acl, .routine_default_acl => {
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                        if (v.kind == .routine_default_acl and v.sub != 0 and !ctx.objectSchemaLive(@as(u32, @bitCast(v.sub)))) return error.ChangeRecordConflict;
                        if (v.oid == 0) {
                            for (&self.items) |*entry| {
                                if (entry.live and entry.kind == v.kind and
                                    entry.target == target and entry.sub == v.sub and entry.oid != 0) break;
                            } else return error.ChangeRecordConflict;
                        }
                    },
                    .builtin_routine_acl => {
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .schema_acl => {
                        // The public schema (owned by pg_database_owner)
                        // carries grants since the privileges lane.
                        const original = if (target == public_namespace) role_pg_database_owner else if (target == toast_namespace) bootstrap_role else ctx.objectPrivateSchemaOwner(target) orelse return error.ChangeRecordConflict;
                        if (v.sub == 0 and self.schemaOwner(target, original) != v.owner) return error.ChangeRecordConflict;
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .schema_acl_state => {
                        const original = if (target == public_namespace) role_pg_database_owner else if (target == toast_namespace) bootstrap_role else ctx.objectPrivateSchemaOwner(target) orelse return error.ChangeRecordConflict;
                        if (self.schemaOwner(target, original) != v.owner) return error.ChangeRecordConflict;
                    },
                    .column_acl => {
                        const columns = ctx.objectTableColumns(target) orelse return error.ChangeRecordConflict;
                        if (v.acl_columns > columns) return error.ChangeRecordConflict;
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .type_acl => {
                        if (!self.typeLive(target)) return error.ChangeRecordConflict;
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .sequence_acl => {
                        if (!ctx.objectSequenceLive(target)) return error.ChangeRecordConflict;
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .database_acl, .peer_database_acl => {
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .default_acl => {
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                        if (v.sub != 0 and !ctx.objectSchemaLive(@as(u32, @bitCast(v.sub)))) return error.ChangeRecordConflict;
                        if (v.oid < first_oid) {
                            for (&self.items) |*entry| {
                                if (entry.live and entry.kind == .default_acl and entry.oid >= first_oid and entry.target == target and
                                    entry.sub == v.sub and entry.default_objtype == v.default_objtype) break;
                            } else return error.ChangeRecordConflict;
                        }
                    },
                    .schema_owner => if (ctx.objectPrivateSchemaOwner(target) == null) return error.ChangeRecordConflict,
                    .role_settings => if (target != 0 and !self.roleExists(target)) return error.ChangeRecordConflict,
                    // A table's owner and RLS flags, or a standalone
                    // sequence's owner (privileges lane, wave 6).
                    .relation => {
                        if (!ctx.objectTableLive(target) and (v.acl_flags != 0 or !ctx.objectSequenceLive(target))) return error.ChangeRecordConflict;
                    },
                    .policy => {
                        if (!ctx.objectTableLive(target)) return error.ChangeRecordConflict;
                        for (v.roles[0..v.role_count]) |role| {
                            if (role == public_role) continue;
                            if (!self.roleExists(role)) return error.ChangeRecordConflict;
                        }
                    },
                    .server => {
                        if (!self.liveOid(.fdw, target)) return error.ChangeRecordConflict;
                    },
                    .user_mapping => {
                        if (!self.liveOid(.server, target)) return error.ChangeRecordConflict;
                        if (grantee != public_role and !self.roleExists(grantee)) return error.ChangeRecordConflict;
                    },
                    .domain, .enum_type, .composite_type, .collation, .range_type, .multirange_type, .base_type => {
                        if ((target != 2200 and target < first_oid) or !ctx.objectSchemaLive(target)) return error.ChangeRecordConflict;
                        // A version-2 domain's user base type (domains lane).
                        // A table's row type (or its array type) as the base
                        // (types lane): the relation must be live.
                        const base_relation = if (v.kind == .domain) row_types.relationOfRowType(v.base_oid) orelse row_types.relationOfArrayType(v.base_oid) else null;
                        if (base_relation) |base_rel| {
                            if (ctx.objectTableColumns(base_rel) == null) return error.ChangeRecordConflict;
                        } else if (v.kind == .domain and v.base_oid >= first_oid and (v.base_oid == v.oid or
                            (!self.typeLive(v.base_oid) and !(v.base_oid > first_oid and self.typeLive(v.base_oid - 1))))) return error.ChangeRecordConflict;
                        // Its user collation (wave 6 collations).
                        if (v.kind == .domain and v.collation >= first_oid and !self.collationLive(v.collation)) return error.ChangeRecordConflict;
                    },
                    .domain_constraint => if (!self.liveOid(.domain, target)) return error.ChangeRecordConflict,
                    .comment => {
                        const exists = switch (grantee) {
                            class_relation => if (ctx.objectTableColumns(target)) |columns| v.sub <= columns else if (self.compositeRelationFields(target)) |fields| v.sub > 0 and v.sub <= fields else v.sub == 0 and (ctx.objectSequenceLive(target) or ctx.objectIndexLive(target)),
                            class_namespace => ctx.objectSchemaLive(target),
                            class_authid => self.roleExists(target),
                            class_fdw => self.liveOid(.fdw, target),
                            class_server => self.liveOid(.server, target),
                            class_publication => self.liveOid(.publication, target),
                            class_policy => self.liveOid(.policy, target),
                            class_event_trigger => self.liveOid(.event_trigger, target),
                            class_rewrite => ctx.objectRuleLive(target),
                            class_proc => ctx.objectClassLive(.routine, target),
                            class_trigger => ctx.objectClassLive(.trigger, target),
                            class_operator => self.liveOid(.operator, target),
                            class_statistics => self.liveOid(.statistics, target),
                            class_constraint => self.liveOid(.domain_constraint, target) or ctx.objectConstraintLive(target),
                            class_type => self.typeLive(target) or ctx.compositeLive(target),
                            class_collation => collation_module.builtinIndex(target) != null or self.liveOid(.collation, target),
                            class_large_object => blk: {
                                for (&self.items) |*entry| {
                                    if (entry.live and entry.kind == .large_object and entry.target == target) break :blk true;
                                }
                                break :blk false;
                            },
                            else => false,
                        };
                        if (!exists) return error.ChangeRecordConflict;
                    },
                    else => {},
                }
            }

            fn explicitPublication(self: *const Overlay, oid: u32) bool {
                for (&self.items) |*v| {
                    if (v.live and v.kind == .publication and v.oid == oid) return !v.publication_all_tables;
                }
                return false;
            }

            /// After the whole record: every live object still names live
            /// tables, roles and objects (a DROP drops its dependents in
            /// the same record).
            pub fn finish(self: *const Overlay, ctx: anytype) Error!void {
                for (&self.items) |*v| {
                    if (!v.live) continue;
                    try self.references(v, ctx);
                }
            }

            /// A frame or sealed base image must leave every delegated grant
            /// supported by an unbroken grant-option path from the owner.
            pub fn verifyLargeObjectGrants(self: *const Overlay) Error!void {
                const acl = @import("privilege_graph.sig");
                for (&self.items, 0..) |*entry, index| {
                    if (!entry.live or (entry.kind != .large_object_acl and entry.kind != .builtin_routine_acl) or entry.sub == 0) continue;
                    for (self.items[0..index]) |*prior| {
                        if (prior.live and prior.kind == entry.kind and prior.sub != 0 and prior.target == entry.target) break;
                    } else {
                        var edges: [capacity]acl.Edge = undefined;
                        var support: [capacity]acl.Graph.State = undefined;
                        var graph: acl.Graph = .{ .edges = &edges, .owner = 0, .privileges = large_object_privileges };
                        if (entry.kind == .builtin_routine_acl) {
                            graph.owner = bootstrap_role;
                            graph.privileges = priv_execute;
                        }
                        for (&self.items) |*item| {
                            if (!item.live or item.target != entry.target) continue;
                            if (entry.kind == .large_object_acl and item.kind == .large_object) graph.owner = item.owner;
                            if (item.kind == entry.kind) graph.add(.{
                                .grantor = item.owner, .grantee = item.grantee, .flags = item.acl_flags, .options = item.acl_options,
                            });
                        }
                        graph.support(&support, null);
                        for (edges[0..graph.len], support[0..graph.len]) |edge, state| {
                            if (edge.flags & ~state.available != 0) return error.ChangeRecordConflict;
                        }
                    }
                }
            }
        };
    };
}

/// Bounded text appends (TextCapacity beyond the buffer).
pub const Appender = struct {
    out: []u8,
    len: *usize,

    pub fn add(self: *Appender, bytes: []const u8) Error!void {
        if (bytes.len > self.out.len - self.len.*) return error.TextCapacity;
        @memcpy(self.out[self.len.*..][0..bytes.len], bytes);
        self.len.* += bytes.len;
    }

    pub fn quoted(self: *Appender, name: []const u8) Error!void {
        try self.add("\"");
        for (name) |byte| {
            try self.add(&[1]u8{byte});
            if (byte == '"') try self.add("\"");
        }
        try self.add("\"");
    }
};
