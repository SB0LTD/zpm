//! Value conversions (Layer 0, design Â§4.2): text input and output for every
//! type, casts (explicit, assignment and implicit contexts follow
//! PostgreSQL's pg_cast for the supported types), typmod coercion and the
//! operators over the Q02/Q03/Q04 types. Cells are the tagged union in
//! types.sig with inline storage bounded by Config.text_bytes.
//!
//! The per-statement Session supplies what PostgreSQL takes from GUCs and
//! the transaction: the TimeZone (output and local-time input of
//! TIMESTAMPTZ), a zone-name resolver, transaction/statement start times and
//! the wall clock. Without a clock, now() and friends fail with 0A000.
const std = @import("std");
const types = @import("types.sig");
const strings = @import("functions_string.sig");
const numeric = @import("numeric.sig");
const float_text = @import("float_text.sig");
const temporal = @import("temporal.sig");
const datetime_decode = @import("datetime_decode.sig");
const jsonb = @import("jsonb.sig");
const expr = @import("expr.sig");
const ast = @import("ast.sig");
const character = @import("character.sig");
const uuid = @import("uuid.sig");
const bytea = @import("bytea.sig");
const time_of_day = @import("time_of_day.sig");
const bit_string = @import("bit_string.sig");
const money = @import("money.sig");
const catalog_ids = @import("catalog_ids.sig");
const array_text = @import("array_text.sig");
const array_module = @import("array.sig");
const range_text = @import("range_text.sig");
const text_search_dict = @import("text_search_dict.sig");
const network = @import("network.sig");
const geometric = @import("geometric.sig");
const geometry = @import("geometry.sig");
const multirange = @import("multirange.sig");
const xml = @import("xml.sig");
const jsonpath = @import("jsonpath.sig");
const json_errors = @import("json_errors.sig");
const text_search = @import("text_search.sig");
const record_module = @import("record.sig");
const catalog_objects = @import("catalog_objects.sig");
const messages = @import("messages.sig");
const stack_guard = @import("stack_guard.sig");
const qualified_names = @import("qualified_names.sig");
const row_types = @import("row_types.sig");
const row_versions = @import("row_versions.sig");
const Error = types.Error;
const Type = types.Type;

/// The two relation kinds supported by PostgreSQL's session access guard.
/// current_schemas(): schemas the search path lists (ddl-dml, wave 4).
pub const schema_path_names = 10;
/// A search path's first schema after "$user" and pg_temp (none: no
/// built-in schema heads it).
pub const PathFirst = enum(u2) { public, pg_catalog, none };

pub const RestrictedRelationKinds = packed struct {
    view: bool = false,
    foreign_table: bool = false,

    /// Only call for a relation in the user catalog. Built-in system views
    /// resolve separately and have no entries in caller-owned table storage.
    pub fn check(self: RestrictedRelationKinds, kind: u8) Error!void {
        if (kind == 'v' and self.view) return error.RestrictedNonSystemView;
        if (kind == 'f' and self.foreign_table) return error.RestrictedNonSystemForeignTable;
    }
};

/// Session.tsql.
pub const Tsql = enum(u8) { off, plain, identity };

pub const Session = struct {
    zone: temporal.Zone = .{},
    resolver: temporal.Resolver = .{},
    xml_document: bool = false,
    restricted_relation_kinds: RestrictedRelationKinds = .{},
    /// PostgreSQL-epoch microseconds (2000-01-01 UTC); null without a clock.
    transaction_us: ?i64 = null,
    statement_us: ?i64 = null,
    /// Current wall clock in PostgreSQL-epoch microseconds.
    clock: ?*const fn () ?i64 = null,
    /// Sequence functions, identity defaults and regclass lookups (set by
    /// the Database for each statement); null rejects them (0A000).
    sequences: ?*const SequenceHook = null,
    /// Internal rendering for the PostgreSQL binary-input bridge.
    regproc_numeric_output: bool = false,
    /// current_database(): the session's startup database.
    database: []const u8 = "postgres",
    /// The frontend's explicit PostgreSQL tooling compatibility profile.
    postgres_version_num: u32 = 180007,
    /// The implicit catalog remains visible when a PostgreSQL session
    /// installs an empty explicit schema path.
    public_schema_on_path: bool = true,
    /// The search path's first schema after "$user" and pg_temp: what
    /// current_schema answers in a detached read (no catalog hook).
    path_first: PathFirst = .public,
    row_security: bool = true,
    synchronize_seqscans: bool = true,
    quote_all_identifiers: bool = false,
    /// standard_conforming_strings off (set by the caller): statements
    /// read '...' with backslash escapes.
    nonstandard_strings: bool = false,

    /// default_text_search_config as a text_search.Config ordinal (wave 4
    /// text-json; 1 is english).
    text_search_config: u8 = 1,
    extra_float_digits: i8 = 1,
    /// bytea_output = 'escape' (byteaout's traditional format).
    bytea_escape: bool = false,
    /// composite_type_mismatch (round 22): reading a composite value whose
    /// row type was altered after it was formed.
    composite_mismatch: enum(u8) { @"error", warn, disabled } = .@"error",
    /// IntervalStyle (U-05, wave 7 wire lane): interval text output.
    interval_style: temporal.IntervalStyle = .postgres,
    /// DateStyle: date/time output style and input field order.
    date_style: temporal.Style = .{},
    mysql_keep_zero: bool = false,
    mysql_last_insert_id: u64 = 0,
    control: ?*types.ExecutionControl = null,
    /// Caller-backed bytes for catalog values and their text casts.
    value_bytes: ?*types.ValueBytes = null,
    /// The longest out-of-line value a statement may build (value-heap
    /// lane, B12 wave 7); 0 leaves Config.max_value_bytes.
    max_value_bytes: usize = 0,
    /// The heap the statement's stored values lie in: it knows which of
    /// them are compressed (unpacked). Set with max_value_bytes.
    packed_values: ?*const @import("value_heap.sig").Heap = null,
    /// SQLite's meaning where it differs from PostgreSQL (an embedder's
    /// libsqlite3, e.g. Galaxy's; docs/sql.md "SQLite semantics"): LIMIT /
    /// OFFSET on a recursive WITH body stop the recursion, a WITH entry
    /// naming itself is recursive without RECURSIVE, a recursive body may
    /// have ORDER BY (its queue order), and a string meeting a number is
    /// read as one (a number meeting a string is its text). Off:
    /// PostgreSQL's rules.
    sqlite_semantics: bool = false,
    /// The statement was written in T-SQL (tsql_translate.sig): the
    /// `tsql_*` forms bind, names fall back to any case, and assignments
    /// convert as SQL Server's do. `identity`: result columns also carry
    /// their SQL Server type (tsql_types.sig Marker). Off: PostgreSQL.
    tsql: Tsql = .off,
    /// The statement is a translated MySQL one (docs/SQL_MYSQL_DIALECT.md):
    /// INSERT / UPDATE OR IGNORE and REPLACE are read, ON CONFLICT DO
    /// UPDATE takes every unique key, an identity column given NULL or 0
    /// is AUTO_INCREMENT. Off for every PostgreSQL statement.
    mysql: bool = false,
    /// Values of $1..$n while an EXECUTEd SQL prepared statement runs
    /// ([Config.statement_parameters]Cell of the Database; tx-session lane).
    params: ?*const anyopaque = null,
    /// Session functions (current_setting, set_config, advisory locks,
    /// pg_notify, pg_backend_pid); set by the Database per statement.
    engine: ?*const SessionHook = null,
    /// The session's settings (session.sig State) for a detached read, which
    /// has no engine hook: read only to describe an error (max_stack_depth).
    settings: ?*const anyopaque = null,
    /// User function calls (B11 wave 3; set by the Database for each
    /// statement); null rejects them (0A000).
    routines: ?*const RoutineHook = null,
    /// Functions the embedding program defines (HostFunctionHook): calls
    /// whose name no built-in and no user routine takes; null: none.
    host_functions: ?*const HostFunctionHook = null,
    /// The routine frame (Exec's ExprFrame) that routine variables of a
    /// statement run by a procedure or DO block read; null outside one.
    routine_frame: ?*const anyopaque = null,
    /// current_user and session_user as role OIDs (B11 wave 3): privilege
    /// and row-security checks use `role`. 10 is the bootstrap superuser
    /// every wire session authenticates as; SET ROLE changes `role`.
    role: u32 = 10,
    session_role: u32 = 10,
    /// SQL/XML scratch storage (B11 wave 5 xml lane): the Database's
    /// Config-sized region, used in stack order by XPath, XMLTABLE,
    /// XMLSERIALIZE ... INDENT and the table mapping functions; null
    /// outside a Database (0A000 then).
    xml_scratch: ?*types.ValueBytes = null,
    /// xmlbinary (B11 wave 5 xml lane): bytea values map to hex instead of
    /// base64 in SQL/XML.
    xml_binary_hex: bool = false,
    /// Client messages (B11 wave 6): where evaluation describes the error
    /// it raises (set by the Database for each statement; null drops it).
    report: ?*messages.Report = null,
    /// Domain coercion (domains lane, B11 wave 6; set by the Database for
    /// each statement); null rejects version-2 domains (0A000).
    domains: ?*const DomainHook = null,
    /// Field layouts of composite and table row types for a context
    /// without catalog hooks (a detached read): row_to_json, record output.
    composites: ?*const CompositeHook = null,
    /// B11 wave 7 (functions lane). The operating system's cryptographic
    /// random source (gen_random_uuid, uuidv7, gen_random_bytes, gen_salt,
    /// and the first seed of random()): fills every byte and returns true,
    /// or false when no strong random value is available (XX000 "could not
    /// generate random values", as PostgreSQL without a strong source).
    /// Set by the Store from its embedder (RAMSQL: the entropy package).
    entropy: ?*const fn (out: []u8) bool = null,
    /// Suspends the calling thread for about `microseconds` (pg_sleep);
    /// null makes pg_sleep wait on `clock` instead.
    sleep: ?*const fn (microseconds: u64) void = null,
    /// Elapsed-time clock in nanoseconds for relative sleeps. Supplied by the
    /// Store alongside its existing monotonic deadline clock; null preserves
    /// the wall-clock fallback for embedders that provide only `clock`.
    monotonic_clock: ?*const fn () i64 = null,
    /// The session's pg_prng state (random, setseed; set by the Database
    /// for each statement); null rejects them (0A000).
    prng: ?*@import("pg_prng.sig").State = null,

    pub fn checkpoint(self: *const Session) Error!void {
        if (self.control) |control| try control.checkpoint();
    }
    pub fn checkpoints(self:*const Session,count:usize) Error!void {
        if(self.control) |control| try control.advance(count);
    }
};

/// combo_command: the cmin / cmax of a row the transaction created (command
/// `value`) and deleted (command `oid`).
pub const SequenceCall = enum { nextval, currval, setval, lastval, identity, regclass, combo_command };

/// CoerceToDomain (domains lane, B11 wave 6): the Database checks a value
/// becoming a value of domain `oid` (or of a domain's array type, element
/// by element) against its NOT NULL (23502) and CHECK (23514) constraints
/// through every base domain, and evaluates a domain's DEFAULT.
pub const DomainHook = struct {
    ptr: *anyopaque,
    /// `cell` is a Values(config).Cell of the domain's value type.
    check: *const fn (ptr: *anyopaque, oid: u32, cell: *const anyopaque) Error!void,
    /// The DEFAULT of domain `oid` (or its base domains') into `out` (a
    /// Values(config).Cell); false when it has none.
    default: *const fn (ptr: *anyopaque, oid: u32, out: *anyopaque) Error!bool,
    /// enum_out: the label of an enum value (its type and sort key) into
    /// `out`, returning its length.
    enum_label: *const fn (ptr: *anyopaque, type_oid: u32, key: u64, out: []u8) Error!usize,
    /// enum_in: the sort key of `label` in enum type `type_oid` (22P02
    /// when it has no such label, 55P04 for a label this transaction added
    /// to an older type).
    enum_key: *const fn (ptr: *anyopaque, type_oid: u32, label: []const u8) Error!u64,
    /// The sort keys of enum type `type_oid`, ascending, into `out`
    /// (enum_first / enum_last / enum_range); their count.
    enum_keys: ?*const fn (ptr: *anyopaque, type_oid: u32, out: []u64) Error!usize = null,
    /// The pg_enum OID of an enum value (hashenum); null: unavailable.
    enum_oid: ?*const fn (ptr: *anyopaque, type_oid: u32, key: u64) Error!u32 = null,
    /// A value of user base type `type_oid` read by its input function into
    /// `out` (a Values(config).Cell of its representation); false: the
    /// representation's own input reads it (test builds' regression-library
    /// input functions only).
    base_input: ?*const fn (ptr: *anyopaque, type_oid: u32, input: []const u8, out: *anyopaque) Error!bool = null,
};

/// A value becoming a value of user type `oid` (a domain or a domain's
/// array type; 0 or another type: nothing to check).
pub fn checkDomain(session: *const Session, oid: u32, cell: *const anyopaque) Error!void {
    if (oid == 0) return;
    const hook = session.domains orelse return error.UnsupportedStatement;
    return hook.check(hook.ptr, oid, cell);
}

/// The DEFAULT of domain `oid` into `out`; false when it has none.
pub fn domainDefault(session: *const Session, oid: u32, out: *anyopaque) Error!bool {
    if (oid == 0) return false;
    const hook = session.domains orelse return error.UnsupportedStatement;
    return hook.default(hook.ptr, oid, out);
}

/// `name` is the regclass text (nextval/currval/setval; or `oid` when the
/// argument is a regclass); identity passes the table slot in `oid` and the
/// column in `value`; regclass resolves a relation name to its OID (-1 when
/// missing unless `called`, which raises 42P01).
pub const LargeObjectData = enum { create, read };

pub const LargeObjectFileHook = struct {
    authorize: *const fn (ptr: *anyopaque, function: u32) Error!void,
    call: *const fn (ptr: *anyopaque, operation: @import("large_object_file.sig").Operation, oid: u32, path: []const u8) Error!u32,
};

pub const VisibleKind = enum { opfamily, opclass, operator, conversion, ts_config, ts_dict, ts_parser, ts_template, statistics_obj, collation };
/// `filenode`: a relation's file number (its OID; null without storage);
/// `filenode_relation`: the relation of a file number (null for none or a
/// temporary one).
pub const SizeKind = enum { relation, table, indexes, total, filenode, filenode_relation };

pub const SequenceHook = struct {
    large_object_file: ?LargeObjectFileHook = null,
    /// lo_open, lo_close, loread, lowrite, lo_lseek[64], lo_tell[64] and
    /// lo_put by pg_proc OID (lo_truncate / lo_truncate64 too): the
    /// numeric arguments in order, the bytea one in `bytes`; loread's
    /// bytes go to `output` (the count returns).
    large_object_function: ?*const fn (ptr: *anyopaque, function: u32, numbers: [3]i64, bytes: []const u8, output: []u8) Error!i64 = null,
    large_object: ?*const fn (ptr: *anyopaque, create: bool, oid: u32) Error!u32 = null,
    large_object_data: ?*const fn (ptr: *anyopaque, operation: LargeObjectData, oid: u32, offset: i64, input: []const u8, output: []u8, requested: ?usize) Error!usize = null,
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, kind: SequenceCall, name: []const u8, oid: u32, value: i64, called: bool) Error!i64,
    /// regclass output: the relation named by `oid`, if any.
    relation_name: *const fn (ptr: *anyopaque, oid: u32, out: *[64]u8) ?usize,
    relation_display_name: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    /// Catalog-object text (B11 wave 3): a comment (obj_description,
    /// col_description, shobj_description) or a role name, written to `out`.
    catalog_text: ?*const fn (ptr: *anyopaque, kind: CatalogText, object: u32, classoid: u32, sub: i32, out: []u8) Error!?usize = null,
    schema_path: ?*const fn (ptr: *anyopaque, implicit: bool, names: *[schema_path_names][]const u8) usize = null,
    /// pg_get_serial_sequence(table, column): the qualified name of the
    /// sequence a column owns (SERIAL or identity) into `out`, null when it
    /// owns none (42P01 / 42703 for a missing table / column).
    serial_sequence: ?*const fn (ptr: *anyopaque, table: []const u8, column: []const u8, out: *[serial_name_bytes]u8) Error!?usize = null,
    /// Visibility of an existing relation in the owning catalog snapshot.
    relation_visible: ?*const fn (ptr: *anyopaque, oid: u32) ?bool = null,
    /// pg_function_is_visible: a routine of that OID visible on the path
    /// (null: no such routine).
    function_visible: ?*const fn (ptr: *anyopaque, oid: u32) ?bool = null,
    /// pg_type_is_visible (B11 wave 6, catalog lane).
    type_visible: ?*const fn (ptr: *anyopaque, oid: u32) ?bool = null,
    /// pg_{opfamily,opclass,operator,conversion,ts_*,statistics_obj,
    /// collation}_is_visible: `kind` is VisibleKind (null: no such object).
    object_visible: ?*const fn (ptr: *anyopaque, kind: VisibleKind, oid: u32) ?bool = null,
    /// pg_relation_size / pg_table_size / pg_indexes_size /
    /// pg_total_relation_size in bytes (null: no such relation).
    relation_size: ?*const fn (ptr: *anyopaque, kind: SizeKind, oid: u32) ?i64 = null,
    /// Index definition or one index attribute in the owning snapshot.
    index_definition: ?*const fn (ptr: *anyopaque, oid: u32, column: i32, pretty: bool, out: []u8) Error!?usize = null,
    constraint_definition: ?*const fn (ptr: *anyopaque, oid: u32, pretty: bool, out: []u8) Error!?usize = null,
    view_definition: ?*const fn (ptr: *anyopaque, oid: u32, pretty: bool, out: []u8) Error!?usize = null,
    /// pg_get_expr(expr, relation, true): the pretty deparse of a stored
    /// pg_node_tree text over its relation (B11 wave 6, catalog lane).
    expression_text: ?*const fn (ptr: *anyopaque, relation: u32, text: []const u8, pretty: bool, out: []u8) Error!?usize = null,
    statistics_columns: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    relation_publishable: ?*const fn (ptr: *anyopaque, oid: u32) ?bool = null,
    partition_key_definition: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    trigger_definition: ?*const fn (ptr: *anyopaque, oid: u32, pretty: bool, out: []u8) Error!?usize = null,
    rule_definition: ?*const fn (ptr: *anyopaque, oid: u32, pretty: bool, out: []u8) Error!?usize = null,
    partition_ancestors: ?*const fn (ptr: *anyopaque, oid: u32, out: []u32) Error!usize = null,
    /// pg_get_partition_constraintdef (round 2 partitioning lane).
    partition_constraint_definition: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    /// satisfies_hash_partition (round 2 partitioning lane): whether key
    /// values `keys` (a pointer to `key_types.len` cells of the caller's
    /// Values; argument types `key_types`, all the VARIADIC array's
    /// element type when `variadic`) hash to `remainder` under `modulus`
    /// for hash-partitioned table `oid`.
    hash_partition_satisfies: ?*const fn (ptr: *anyopaque, oid: u32, modulus: i64, remainder: i64, keys: *const anyopaque, key_types: []const ast.Type, variadic: bool) Error!bool = null,
    /// pg_partition_tree: the relation and its partitions, breadth first.
    partition_tree: ?*const fn (ptr: *anyopaque, oid: u32, out: []PartitionTreeRow) Error!usize = null,
    namespace_lookup: ?*const fn (ptr: *anyopaque, name: []const u8, strict: bool) Error!?u32 = null,
    namespace_name: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    /// regprocedurein / to_regprocedure and regprocedureout (B11 wave 6).
    procedure_lookup: ?*const fn (ptr: *anyopaque, text: []const u8, strict: bool) Error!?u32 = null,
    procedure_name: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    /// regrolein / to_regrole and regroleout (RamSQL 0.5.0 roles).
    /// regrole / regoper / regoperator / regcollation / regconfig /
    /// regdictionary input and output; `kind` is the ast.Reg ordinal.
    reg_lookup: ?*const fn (ptr: *anyopaque, kind: u8, text: []const u8, strict: bool) Error!?u32 = null,
    reg_name: ?*const fn (ptr: *anyopaque, kind: u8, oid: u32, out: []u8) Error!?usize = null,
    routine_lookup: ?*const fn (ptr: *anyopaque, name: []const u8, strict: bool) Error!?u32 = null,
    routine_name: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    /// SQL/XML table mapping (B11 wave 5 xml lane): runs `query` nested in
    /// the running statement, read-only under its snapshot, and passes its
    /// columns and rows to `sink` (a query that is not a SELECT is 22000).
    xml_query: ?*const fn (ptr: *anyopaque, query: []const u8, sink: *const XmlQuerySink) Error!void = null,
    /// cursor_to_xml / cursor_to_xmlschema (B11 wave 5 xml lane): the
    /// session cursor `name` (34000 when there is none) passes its columns
    /// to `sink`, then with `fetch` the rows of FETCH FORWARD `count`.
    xml_cursor: ?*const fn (ptr: *anyopaque, name: []const u8, count: i64, fetch: bool, sink: *const XmlQuerySink) Error!void = null,
    /// A user type's regtype output (domains, enums, composite types;
    /// schema-qualified when the search path does not find it; S071).
    type_name: ?*const fn (ptr: *anyopaque, oid: u32, out: []u8) Error!?usize = null,
    /// The fields of a composite type (B11 wave 5, composite lane): its
    /// catalog_objects.CompositeFields bytes, null when no such type.
    composite_layout: ?*const fn (ptr: *anyopaque, oid: u32) ?[]const u8 = null,
    /// regtype input of a user type name (`name` or `schema.name`, quoted
    /// or not; the search path finds an unqualified one): its OID, null
    /// when there is none (composite lane).
    type_oid: ?*const fn (ptr: *anyopaque, input: []const u8) Error!?u32 = null,
    /// has_*_privilege / pg_has_role (privileges lane): null is SQL NULL
    /// (an OID naming nothing).
    privilege: ?*const fn (ptr: *anyopaque, request: *const PrivilegeRequest) Error!?bool = null,
    /// A role's OID by name (aclexplode reads aclitem text), null when
    /// there is no such role.
    role_oid: ?*const fn (ptr: *anyopaque, name: []const u8) ?u32 = null,
    /// pg_get_sequence_data and pg_sequence_parameters (sequence_data.sig):
    /// the state and parameters of sequence `oid`, null when there is no
    /// such visible sequence or it is another session's temporary one; the
    /// state says which privileges the current user holds on it.
    sequence_data: ?*const fn (ptr: *anyopaque, oid: u32) ?SequenceState = null,
};

/// The Database's text search catalog (types lane round 5): the user's own
/// configurations and dictionaries and the text search data files, asked
/// through catalog_text (.text_search_catalog) so the hook table keeps its
/// size; null outside a Database.
pub fn textSearchCatalog(session: *const Session) ?text_search_dict.Catalog {
    const hook = session.sequences orelse return null;
    const text_fn = hook.catalog_text orelse return null;
    var catalog: text_search_dict.Catalog = undefined;
    const len = (text_fn(hook.ptr, .text_search_catalog, 0, 0, 0, std.mem.asBytes(&catalog)) catch return null) orelse return null;
    if (len != @sizeOf(text_search_dict.Catalog)) return null;
    catalog.report = session.report;
    return catalog;
}

/// A sequence's current state as `SELECT last_value, is_called FROM seq`
/// reads it (pg_get_sequence_data), and its pg_sequence parameters
/// (pg_sequence_parameters).
pub const SequenceState = struct {
    last_value: i64,
    is_called: bool,
    /// SELECT (pg_get_sequence_data reads NULLs without it).
    readable: bool = true,
    /// SELECT or USAGE (pg_sequence_last_value is NULL without).
    observable: bool = true,
    /// SELECT, UPDATE or USAGE (pg_sequence_parameters is 42501 without).
    usable: bool = true,
    name: []const u8 = "",
    start: i64 = 1,
    min: i64 = 1,
    max: i64 = 0x7fffffffffffffff,
    increment: i64 = 1,
    cycle: bool = false,
    cache: i64 = 1,
    type_oid: u32 = 20,
};


/// The fields of composite type `oid` through the session's catalog hook.
const TypeToken = struct { at: usize, len: usize, kind: enum { word, quoted, number, symbol, end } };

fn typeToken(text: []const u8, from: usize) TypeToken {
    var at = from;
    while (at < text.len and (text[at] == ' ' or text[at] == '\t' or text[at] == '\r' or text[at] == '\n')) at += 1;
    if (at == text.len) return .{ .at = at, .len = 0, .kind = .end };
    const lead = text[at];
    var end = at + 1;
    if (std.ascii.isAlphabetic(lead) or lead == '_' or lead >= 0x80) {
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '$' or text[end] >= 0x80)) end += 1;
        return .{ .at = at, .len = end - at, .kind = .word };
    }
    if (lead == '"') {
        while (end < text.len) : (end += 1) {
            if (text[end] != '"') continue;
            if (end + 1 < text.len and text[end + 1] == '"') {
                end += 1;
                continue;
            }
            end += 1;
            break;
        }
        return .{ .at = at, .len = end - at, .kind = .quoted };
    }
    if (std.ascii.isDigit(lead)) {
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        return .{ .at = at, .len = end - at, .kind = .number };
    }
    return .{ .at = at, .len = 1, .kind = .symbol };
}

/// gram.y's Typename over a type string (typeStringToTypeName): the token
/// where the grammar stops (len 0: the end of the input), or null when the
/// whole text is one type name. Multi-word SQL type names, attributes,
/// modifiers and array bounds; the names' meaning is checked later.
fn typeNameSyntax(text: []const u8) ?TypeToken {
    const Is = struct {
        fn word(source: []const u8, token: TypeToken, wanted: []const u8) bool {
            return token.kind == .word and types.same(source[token.at..][0..token.len], wanted);
        }
        fn symbol(source: []const u8, token: TypeToken, wanted: u8) bool {
            return token.kind == .symbol and source[token.at] == wanted;
        }
    };
    // regtypein reads digits as an OID and "-" as InvalidOid first.
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "-")) return null;
    for (trimmed) |byte| {
        if (!std.ascii.isDigit(byte)) break;
    } else return null;
    var token = typeToken(text, 0);
    if (token.kind == .end) return null;
    if (Is.word(text, token, "setof")) token = typeToken(text, token.at + token.len);
    var time_type = false;
    if (Is.word(text, token, "double")) {
        token = typeToken(text, token.at + token.len);
        if (!Is.word(text, token, "precision")) return token;
        token = typeToken(text, token.at + token.len);
    } else if (Is.word(text, token, "national")) {
        token = typeToken(text, token.at + token.len);
        if (!Is.word(text, token, "character") and !Is.word(text, token, "char")) return token;
        token = typeToken(text, token.at + token.len);
        if (Is.word(text, token, "varying")) token = typeToken(text, token.at + token.len);
    } else if (Is.word(text, token, "character") or Is.word(text, token, "char") or Is.word(text, token, "nchar") or Is.word(text, token, "bit")) {
        token = typeToken(text, token.at + token.len);
        if (Is.word(text, token, "varying")) token = typeToken(text, token.at + token.len);
    } else if (Is.word(text, token, "time") or Is.word(text, token, "timestamp")) {
        time_type = true;
        token = typeToken(text, token.at + token.len);
    } else if (Is.word(text, token, "interval")) {
        token = typeToken(text, token.at + token.len);
        for ([_][]const u8{ "year", "month", "day", "hour", "minute", "second", "to" }) |_| {
            var field = false;
            for ([_][]const u8{ "year", "month", "day", "hour", "minute", "second", "to" }) |name| field = field or Is.word(text, token, name);
            if (!field) break;
            token = typeToken(text, token.at + token.len);
        }
    } else {
        // GenericType: type_function_name attrs.
        if (token.kind != .word and token.kind != .quoted) return token;
        token = typeToken(text, token.at + token.len);
        while (Is.symbol(text, token, '.')) {
            token = typeToken(text, token.at + 1);
            if (token.kind != .word and token.kind != .quoted) return token;
            token = typeToken(text, token.at + token.len);
        }
    }
    if (Is.symbol(text, token, '(')) {
        var depth: usize = 0;
        while (true) {
            if (token.kind == .end) return token;
            if (Is.symbol(text, token, '(')) depth += 1;
            if (Is.symbol(text, token, ')')) {
                depth -= 1;
                if (depth == 0) break;
            }
            token = typeToken(text, token.at + @max(token.len, 1));
        }
        token = typeToken(text, token.at + 1);
    }
    if (time_type and (Is.word(text, token, "with") or Is.word(text, token, "without"))) {
        token = typeToken(text, token.at + token.len);
        if (!Is.word(text, token, "time")) return token;
        token = typeToken(text, token.at + token.len);
        if (!Is.word(text, token, "zone")) return token;
        token = typeToken(text, token.at + token.len);
    }
    if (Is.word(text, token, "array")) {
        token = typeToken(text, token.at + token.len);
        if (Is.symbol(text, token, '[')) {
            token = typeToken(text, token.at + 1);
            if (token.kind != .number) return token;
            token = typeToken(text, token.at + token.len);
            if (!Is.symbol(text, token, ']')) return token;
            token = typeToken(text, token.at + 1);
        }
    } else while (Is.symbol(text, token, '[')) {
        token = typeToken(text, token.at + 1);
        if (token.kind == .number) token = typeToken(text, token.at + token.len);
        if (!Is.symbol(text, token, ']')) return token;
        token = typeToken(text, token.at + 1);
    }
    return if (token.kind == .end) null else token;
}

/// regtypein's hard failures (parseTypeString): a type-name syntax
/// error, a name of more
/// than three dotted parts, a three-part name in another database,
/// and numeric's type modifier count. PostgreSQL raises them even
/// in a soft input check, so they carry their SQLSTATE on errors
/// the check does not treat as soft.
pub fn regtypeNameCheck(session: *const Session, text: []const u8) Error!void {
    if (typeNameSyntax(text)) |bad| {
        // raw_parser(RAW_PARSE_TYPE_NAME)'s error, located in the type
        // string (as PostgreSQL reports it), with pts_error_callback's
        // CONTEXT.
        if (session.report) |r| {
            const builder = if (bad.len == 0) r.begin(error.Syntax).message("syntax error at end of input", .{}) else r.begin(error.Syntax).message("syntax error at or near \"{s}\"", .{text[bad.at..][0..bad.len]});
            var context: [160]u8 = undefined;
            _ = builder.position(bad.at).field(.context, std.fmt.bufPrint(&context, "invalid type name \"{s}\"", .{text[0..@min(text.len, 120)]}) catch "invalid type name");
        }
        return error.Syntax;
    }
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const open = std.mem.indexOfScalar(u8, trimmed, '(') orelse trimmed.len;
    const name = std.mem.trim(u8, trimmed[0..open], " \t\r\n");
    var dots: usize = 0;
    var first_dot: usize = 0;
    var quoted = false;
    for (name, 0..) |byte, index| {
        if (byte == '"') quoted = !quoted;
        if (byte == '.' and !quoted) {
            if (dots == 0) first_dot = index;
            dots += 1;
        }
    }
    const report = session.report;
    if (dots > 2) {
        if (report) |r| _ = r.begin(error.InvalidName).message("improper qualified name (too many dotted names): {s}", .{name}).state("42601");
        return error.InvalidName;
    }
    if (dots == 2 and !types.same(name[0..first_dot], session.database)) {
        if (report) |r| _ = r.begin(error.UnsupportedStatement).message("cross-database references are not implemented: {s}", .{name});
        return error.UnsupportedStatement;
    }
    if (open < trimmed.len and types.same(name, "numeric")) {
        var commas: usize = 0;
        for (trimmed[open..]) |byte| commas += @intFromBool(byte == ',');
        if (commas > 1) {
            if (report) |r| _ = r.begin(error.InvalidName).message("invalid NUMERIC type modifier", .{}).state("22023");
            return error.InvalidName;
        }
    }
}

/// Set in a row type's OID, the layout hooks answer its attribute history
/// (row_versions.sig; empty: version 0) instead of its fields. OIDs stay
/// below 3 * 2^29 (row_types.sig).
pub const history_request: u32 = 0x8000_0000;

/// The attribute history of row type `oid` (row_versions.sig); null when
/// it is as CREATE left it (originalStamp).
pub fn compositeHistory(session: *const Session, oid: u32) ?[]const u8 {
    return compositeLayout(session, oid | history_request);
}

/// Asks the composite layout hook for the type the bounds of a user range
/// type over composites have: the range type's OID above it answers four
/// bytes, a composite or row type's OID or its array type's. Range types are
/// allocated below 2^29 and every type OID stays below 3 * 2^29, so these
/// requests fill the space between the OIDs and history_request.
pub const range_request: u32 = 0x6000_0000;

/// Whether `oid` is a range_request.
pub fn rangeRequested(oid: u32) bool {
    return oid >= range_request and oid < history_request;
}

/// The composite type of the bounds (or of the bounds' elements) of the
/// user range type `range_oid`; -1 for a range over anything else.
pub fn rangeRowType(session: *const Session, range_oid: i32) i32 {
    if (range_oid <= 0 or range_oid >= row_types.table_type_base) return -1;
    const named = compositeLayout(session, @as(u32, @intCast(range_oid)) | range_request) orelse return -1;
    if (named.len != 4) return -1;
    const oid = std.mem.readInt(u32, named[0..4], .little);
    if (row_types.relationOfRowType(oid) != null) return @intCast(oid);
    if (row_types.relationOfArrayType(oid) != null) return @intCast(row_types.elementOfArrayType(oid));
    if (oid < row_types.first_oid or oid >= row_types.table_type_base) return -1;
    // A composite type's array type is the OID after it.
    return @intCast(if (compositeLayout(session, oid) != null) oid else oid - 1);
}

/// Asks a composite layout hook what a row type's history was when the
/// running statement began, if its attributes were altered since (empty: it
/// had none); null otherwise. Row types and composite types have neither bit.
pub const statement_request: u32 = 0xc000_0000;

/// The stamp of a row type never altered: a composite type's OID; a table's
/// columns have version 0 until an ALTER TABLE.
pub fn originalStamp(oid: u32) row_versions.Stamp {
    return .{ .version = if (row_types.relationOfRowType(oid) == null) oid else 0 };
}

pub fn compositeLayout(session: *const Session, oid: u32) ?[]const u8 {
    if (session.sequences) |hook| if (hook.composite_layout) |layout| return layout(hook.ptr, oid);
    const composites = session.composites orelse return null;
    return composites.layout(composites.ptr, oid);
}

/// regclassout / regnamespaceout / regprocedureout / regroleout / ...
/// of OID `oid` (a record field or element that kept its reg typmod)
/// through the session's catalog hooks; null when no hook names the
/// object (the number prints, as those functions print it).
pub fn regOutput(session: *const Session, reg: ast.Reg, oid: u32, out: []u8) Error!?usize {
    if (reg == .none or reg == .regtype) return null;
    if (oid == 0) {
        if (out.len == 0) return error.TextCapacity;
        out[0] = if (reg == .regoper or reg == .regoperator) '0' else '-';
        return 1;
    }
    const hook = session.sequences orelse return null;
    return switch (reg) {
        .regclass => if (hook.relation_display_name) |name| try name(hook.ptr, oid, out) else if (out.len >= 64) hook.relation_name(hook.ptr, oid, out[0..64]) else null,
        .regnamespace => if (hook.namespace_name) |name| try name(hook.ptr, oid, out) else null,
        .regprocedure => if (hook.procedure_name) |name| try name(hook.ptr, oid, out) else null,
        else => if (hook.reg_name) |name| try name(hook.ptr, @intFromEnum(reg), oid, out) else null,
    };
}

/// The input function of a reg type (regclassin, ...) for a value read as
/// text: an OID in digits, `-` (no object) or a name the session's catalog
/// hooks look up.
pub fn regInput(session: *const Session, reg: ast.Reg, input: []const u8) Error!u32 {
    if (std.mem.eql(u8, input, "-")) return 0;
    if (input.len != 0 and std.mem.indexOfNone(u8, input, "0123456789") == null)
        return std.fmt.parseInt(u32, input, 10) catch error.NumericValueOutOfRange;
    if (reg == .regtype) {
        try regtypeNameCheck(session, input);
        if (types.typeByName(input)) |data_type| return types.typeOid(data_type);
    }
    const hook = session.sequences orelse return error.UnsupportedStatement;
    const found: ?u32 = switch (reg) {
        .none => null,
        .regclass => blk: {
            const oid = try hook.call(hook.ptr, .regclass, input, 0, 0, true);
            break :blk if (oid < 0) null else @intCast(oid);
        },
        .regtype => blk: {
            if (hook.type_oid) |lookup| {
                const oid = lookup(hook.ptr, input) catch |err| if (err == error.UndefinedObject) null else return err;
                if (oid) |known| break :blk known;
            }
            break :blk types.regtypeInput(input) catch null;
        },
        .regnamespace => if (hook.namespace_lookup) |lookup| try lookup(hook.ptr, input, true) else null,
        .regprocedure => if (hook.procedure_lookup) |lookup| try lookup(hook.ptr, input, true) else null,
        else => if (hook.reg_lookup) |lookup| try lookup(hook.ptr, @intFromEnum(reg), input, true) else null,
    };
    return found orelse error.UndefinedObject;
}

/// Read-only composite layouts (Session.composites).
pub const CompositeHook = struct {
    ptr: *anyopaque,
    layout: *const fn (ptr: *anyopaque, oid: u32) ?[]const u8,
};

/// The receiver of an xml_query (B11 wave 5 xml lane).
pub const XmlQuerySink = struct {
    context: *anyopaque,
    /// Once, before the rows: the column count, names (Values(config).Name),
    /// types and typmods.
    columns: *const fn (context: *anyopaque, count: usize, names: *const anyopaque, tys: [*]const Type, typmods: [*]const i32) Error!void,
    /// Each row: its cells (Values(config).Cell), valid during the call.
    row: *const fn (context: *anyopaque, cells: *const anyopaque) Error!void,
};

pub const SessionCall = enum { current_setting, set_config, advisory_lock, advisory_try_lock, advisory_unlock, advisory_unlock_all, notify, backend_pid, trigger_depth, recovery_status,
    // A pseudo-random 64-bit word (array_sample / array_shuffle, B11 wave 4).
    random,
    // generate_collation_name of collation OID `x` (B11 wave 6).
    collation_name,
    // The session's temporary schema OID and whether `x` is another
    // session's temporary schema (B11 wave 5, F531).
    my_temp_schema, other_temp_schema,
    // pg_cancel_backend / pg_terminate_backend of pid `x` (B12 wave 7).
    cancel_backend, terminate_backend,
    // B11 wave 7 (functions lane): the running transaction's id
    // (txid_current, pg_current_xact_id; flags 1: only when already
    // assigned, else null_value).
    xact_id,
    // pg_current_snapshot (canonical text into `out`) and pg_xact_status
    // of id `x` (0 committed, 1 aborted, 2 in progress; null_value when
    // too old to tell; 22023 for an id in the future).
    current_snapshot, xact_status,
    // pg_listening_channels: the session's committed LISTEN channel `x`
    // (0-based) into `out`; null_value past the last one (r15 security).
    listening_channel,
    // A NOTICE an expression raises as it runs (`a`: its message), e.g.
    // parse_tsquery's (round 15, near lane); flags 1 sends a WARNING
    // instead, with SQLSTATE `b` when it has 5 bytes (jsonpath's
    // precision warnings, round 16).
    notice,
    // ExecBuildSlotValueDescription's choice for a failing row of relation
    // `x` (round 16, security lane): `a` holds one byte per column of it,
    // nonzero for a column the statement inserts or updates. Replies:
    // null_value: no DETAIL (row security, or no column visible);
    // integer 0: every column as stored; 1: `(names) = (values)` of the
    // columns listed in `out`; 2: values only of the columns listed in
    // `out` (a family member described in its root's column order).
    // `out` lists column numbers of `x` as u16 little-endian (`len` bytes).
    row_description,
    // pg_tablespace_databases (round 19, types lane): the OID of the
    // pg_database entry at index `x` (`a`: the session's database name);
    // integer -1 for an index with no visible entry, null_value past the
    // last index.
    tablespace_database,
    // EXECUTE on restricted built-in routine `x` (`a`: its name) for the
    // current role: 42501 "permission denied for function" when not held
    // (round 19, types lane).
    builtin_execute,
    // pg_read_file / pg_read_binary_file (genfile.c; round 19, types
    // lane): file `a` from byte `x` (negative: from its end) for `y` bytes
    // (negative: to its end) into `out`; flags 1 missing_ok (null_value
    // for a missing file). The Database checks the path for roles without
    // pg_read_server_files and reads through its server file streams.
    read_server_file,
    // The rows of a server_sets.sig function (`x`: which; `a`, `y` and
    // the flags: its arguments) into the server_sets.Sink at `out`.
    server_rows,
    // pg_log_backend_memory_contexts of pid `x`; integer 1: logged.
    log_memory,
    // pg_column_toast_chunk_id: the out-of-line bytes in `a`, of column `y`
    // of the table in slot `x` - 1 (0: no column of a table); null_value
    // for a value that is not out of line.
    toast_chunk,
    // pg_replication_origin_create (`x` 0; the id), _drop (1) and _oid (2;
    // null_value: none) of the origin named `a`.
    replication_origin,
    // information_schema._pg_index_position: the 1-based place of column
    // `y` in the indkey of index `x`; null_value: none.
    index_position };

/// regprocin (`strict`) / to_regproc: `-` and digits are an OID as
/// parseDashOrOid reads them (oidin's errors; NULL for to_regproc), any
/// other text a routine name through the catalog hook.
pub fn routineOid(session: *const Session, input: []const u8, strict: bool) Error!?u32 {
    switch (qualified_names.dashOrOid(input)) {
        .oid => |oid| return oid,
        .invalid => {
            if (!strict) return null;
            return oidInputFailure(session, error.InvalidTextRepresentation, input);
        },
        .out_of_range => {
            if (!strict) return null;
            return oidInputFailure(session, error.NumericValueOutOfRange, input);
        },
        .name => {},
    }
    if (session.sequences) |hook| {
        if (hook.routine_lookup) |lookup| return lookup(hook.ptr, input, strict);
    }
    if (strict) return error.UndefinedFunction;
    return null;
}

/// oidin's message for a reg* text of digits it rejects (messages lane).
pub noinline fn oidInputFailure(session: *const Session, err: Error, input: []const u8) Error {
    if (session.report) |report| messages.describeInput(report, err, .oid, input);
    return err;
}

/// Advisory call flags: 1 shared, 2 transaction-level, 4 two int4 keys;
/// current_setting / set_config: 1 missing_ok / is_local.
pub const SessionReply = struct { integer: i64 = 0, len: usize = 0, null_value: bool = false };

/// Engine session functions: text arguments `a`/`b`, integer keys `x`/`y`,
/// text results written to `out` (`len`), booleans/integers in `integer`.
pub const SessionHook = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, kind: SessionCall, a: []const u8, b: []const u8, x: i64, y: i64, flags: u8, out: []u8) Error!SessionReply,
};
/// Room for `schema.name` with both parts quoted (pg_get_serial_sequence).
pub const serial_name_bytes = 520;

/// RoutineHook.rows' `defaulted` bit asking for each row of a routine
/// with several OUT parameters as one record cell (a select-list
/// set-returning call; round 15, plpgsql lane). Calls take fewer than 64
/// arguments, so the bit is no argument's.
pub const routine_record_rows: u64 = @as(u64, 1) << 63;

/// A user function call: `routine` is the routine slot, `args` the
/// evaluated argument cells (Values(config).Cell) and `out` receives the
/// result cell. The Database runs the body (B11 wave 3).
pub const RoutineHook = struct {
    ptr: *anyopaque,
    call: *const fn (ptr: *anyopaque, routine: usize, args: *const anyopaque, count: usize, out: *anyopaque) Error!void,
    /// A call with DEFAULT arguments (B11 wave 4): bit p of `defaulted`
    /// marks input p as taking its DEFAULT expression.
    call_defaults: ?*const fn (ptr: *anyopaque, routine: usize, args: *const anyopaque, count: usize, defaulted: u64, out: *anyopaque) Error!void = null,
    /// A call whose SQL body evaluates its arguments where it reads them
    /// (Node.insensitive, set by the binder): `call` is the caller's
    /// expression context and the call's node (Exprs(config).LazyCall).
    lazy: ?*const fn (ptr: *anyopaque, routine: usize, call: *const anyopaque, count: usize, defaulted: u64, out: *anyopaque) Error!void = null,
    /// Before an inlined SQL body runs: EXECUTE privilege, DEFAULTs filled
    /// into `args` in place; false when STRICT meets a NULL argument.
    prepare: ?*const fn (ptr: *anyopaque, routine: usize, args: *anyopaque, count: usize, defaulted: u64) Error!bool = null,
    /// Rows of a routine in FROM (set-returning or several OUT columns):
    /// `emit(sink, cells)` once per row with the result columns.
    rows: ?*const fn (ptr: *anyopaque, routine: usize, args: *const anyopaque, count: usize, defaulted: u64, sink: *anyopaque, emit: *const fn (sink: *anyopaque, cells: *const anyopaque) Error!void) Error!void = null,
    /// Rows of a REFERENCING transition table (B11 wave 5): `code` is the
    /// firing trigger's window * 2 + 1 for OLD TABLE (+ 0 for NEW TABLE).
    transition: ?*const fn (ptr: *anyopaque, code: u64, sink: *anyopaque, emit: *const fn (sink: *anyopaque, cells: *const anyopaque) Error!void) Error!void = null,
    /// Before the next call of a polymorphic routine (round 2, routines
    /// lane): its arguments' resolved types (`arg_types`: `count`
    /// polymorphic.Arg), which the Database binds the body with.
    polymorphic: ?*const fn (ptr: *anyopaque, routine: usize, arg_types: *const anyopaque, count: usize) void = null,
    /// One step of user aggregate `routine` (round 2, routines lane):
    /// `step` 0 gives its initial state, 1 the transition (`args`: the
    /// state, then the inputs), 2 the final value (`args`: the state, then
    /// NULL for every input). `arg_types` are the aggregate's inputs'
    /// types (`type_count` polymorphic.Arg).
    aggregate: ?*const fn (ptr: *anyopaque, routine: usize, step: u8, args: *const anyopaque, count: usize, arg_types: *const anyopaque, type_count: usize, out: *anyopaque) Error!void = null,
};

/// A value crossing the host-function boundary (HostFunctionHook). Slices
/// stay valid only for the call they are passed to (arguments), or until
/// the engine's next call into the hook (results: the engine copies a
/// result at once).
pub const HostValue = union(enum) {
    null_value,
    /// smallint, integer, bigint, oid and boolean (0 / 1) values.
    integer: i64,
    /// real and double precision.
    float: f64,
    /// text, varchar, char(n), and every other type as its text output.
    text: []const u8,
    /// bytea.
    bytes: []const u8,
    /// numeric, as its decimal text.
    numeric: []const u8,
};

/// A host function a name resolved to: the hook's own `id` (passed back
/// on every call), whether it is an aggregate, and its result type.
/// A scalar's `.unknown` takes its type from context as an untyped
/// literal or parameter does (a comparison, LIMIT, a cast, an INSERT
/// column), text when nothing decides; an aggregate's `.unknown` is text.
pub const HostFunction = struct {
    /// The host's number for it, passed back on every call.
    id: u16,
    aggregate: bool = false,
    result: Type = .unknown,
};

/// What a host call writes: its value, or (when the hook returns an
/// error) the error's message, which the engine reports with that error.
pub const HostResult = struct {
    value: HostValue = .null_value,
    message: []const u8 = "",
};

/// Most arguments one host function call takes (54000 beyond).
pub const host_function_args = 32;

/// Functions an embedding program defines (docs/SQL_HOST_FUNCTIONS.md).
/// The binder offers an unqualified call whose name no built-in and no
/// user routine takes to `resolve` (the name as the statement folds it,
/// and the argument count); null keeps 42883. A scalar runs `call` at
/// every evaluation (it is never folded as a constant) wherever an
/// expression runs: plain statements, SQL and PL/pgSQL routine bodies
/// (PERFORM included) and trigger functions. An aggregate folds one group
/// at a time: `step` for each input row (NULL arguments included; after
/// FILTER, DISTINCT and the call's ORDER BY), then `final` once, also for
/// an empty group and after a failing step (its result then ignored).
/// `state` is one word per fold, 0 at its first step, for the host to keep
/// the group's state in. An error a hook returns fails the statement.
pub const HostFunctionHook = struct {
    ptr: *anyopaque,
    resolve: *const fn (ptr: *anyopaque, name: []const u8, args: usize) ?HostFunction,
    call: *const fn (ptr: *anyopaque, id: u16, args: []const HostValue, out: *HostResult) Error!void,
    step: ?*const fn (ptr: *anyopaque, id: u16, state: *u64, args: []const HostValue, out: *HostResult) Error!void = null,
    final: ?*const fn (ptr: *anyopaque, id: u16, state: *u64, out: *HostResult) Error!void = null,
};

pub const CatalogText = enum { description, shared_description, role_name,
    // SYSTEM_USER: `method:identity` of an authenticated session, else null.
    system_user,
    function_arguments, function_identity_arguments, function_result, function_sqlbody,
    // pg_get_functiondef (B11 wave 6, catalog lane).
    function_definition,
    // pg_get_function_arg_default (the argument number as `sub`).
    function_arg_default,
    // pg_describe_object (getObjectDescription).
    object_description,
    // pg_basetype(regtype) (types lane round 5): the type under a domain
    // chain, its OID as 4 little-endian bytes; null for no type.
    domain_base_type,
    // The text search catalog (types lane round 5): a
    // text_search_dict.Catalog written as its bytes (textSearchCatalog).
    text_search_catalog,
    // pg_identify_object(_as_address): type, schema, name, identity,
    // address names and arguments, NUL-terminated (0x1f between list
    // elements).
    object_identity,
    // pg_get_object_address: the encoded input in `out` (its length as
    // the object argument), answered with classid, objid, objsubid.
    object_address,
    // pg_event_trigger_dropped_objects (classid 0) / ddl_commands (1):
    // row `object` of the firing command, null past the last.
    event_object,
    // pg_event_trigger_table_rewrite_oid (classid 0) / _reason (1).
    event_rewrite,
    // pg_get_acl: the object's aclitem[] value bytes; null for no ACL.
    object_acl,
    // pg_relation_is_updatable / pg_column_is_updatable
    // (rewriteHandler.c relation_is_updatable): relation `object`, its
    // INSTEAD OF triggers counted when classid is 1, only column `sub`
    // (an attnum) when it is not 0; the event bits as 4 little-endian
    // bytes.
    relation_updatable,
    // pg_get_statisticsobjdef: the statistics object's CREATE STATISTICS
    // text; null for no such object (views lane r15).
    statistics_definition,
    // format_type of a user base type (or its array type): typmod_out's
    // text for the modifier `sub`; null for any other type.
    base_type_modifier };

/// Access privilege inquiry (privileges lane, B11 wave 5).
pub const PrivilegeInquiry = enum(u8) { table, column, any_column, schema, sequence, type_usage, role,
    // B11 wave 6.
    database, function, language, foreign_data_wrapper, server, tablespace, parameter, large_object,
    // row_security_active (no privilege text).
    row_security };

/// A name or OID argument of a privilege inquiry (none: the current user).
pub const PrivilegeSubject = union(enum) { none, oid: i64, name: []const u8 };

pub const PrivilegeRequest = struct {
    inquiry: PrivilegeInquiry,
    user: PrivilegeSubject = .none,
    object: PrivilegeSubject,
    column: PrivilegeSubject = .none,
    privileges: []const u8,
};

pub const default_session: Session = .{};
const SessionType = Session;

pub const Context = enum { implicit, assignment, explicit };

/// The geometric types (point, box and the B11 wave-4 types).
pub fn geometryType(ty: Type) bool {
    return switch (ty) {
        .point, .box, .lseg, .line, .path, .polygon, .circle => true,
        else => false,
    };
}

pub fn numericCategory(ty: Type) bool {
    return switch (ty) {
        .int2, .int4, .int8, .numeric, .float4, .float8 => true,
        else => false,
    };
}

pub fn integral(ty: Type) bool {
    return ty == .int2 or ty == .int4 or ty == .int8;
}

pub fn stringType(ty: Type) bool {
    return ty == .text or ty == .name or ty == .varchar;
}

/// The string category including CHAR(n), whose values are padded and so
/// need a cast (rtrim) wherever TEXT operators read their bytes.
pub fn characterType(ty: Type) bool {
    return stringType(ty) or ty == .bpchar;
}

pub fn bitType(ty: Type) bool {
    return ty == .bit or ty == .varbit;
}

/// pg_cast entries of the B11 types; null when the pair is not one of them.
fn extendedCast(from: Type, to: Type, context: Context) ?bool {
    // bytea <-> int2 / int4 / int8 (PostgreSQL 18), explicit.
    if ((from == .bytea and (to == .int2 or to == .int4 or to == .int8)) or (to == .bytea and (from == .int2 or from == .int4 or from == .int8))) return context == .explicit;
    if (from == .void or to == .void) {
        // void (B11 wave 4): void_in/void_out only, by I/O conversion.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (to == .pg_internal_char) return switch (from) {
        .int4, .name => context == .explicit,
        .text, .varchar, .bpchar => context != .implicit,
        else => false,
    };
    if (from == .pg_internal_char) return switch (to) {
        .text => true,
        .varchar, .bpchar, .name => context != .implicit,
        .int4 => context == .explicit,
        else => false,
    };
    if (from == .bpchar or to == .bpchar) {
        // text/varchar <-> bpchar and bpchar -> name are implicit; name ->
        // bpchar is an assignment cast.
        if (characterType(from) and characterType(to)) return from != .name or context != .implicit;
        // I/O conversion: to a string type in assignment, from one explicitly.
        if (to == .bpchar) return context != .implicit;
        return context == .explicit;
    }
    if (from == .money or to == .money) {
        // int4/int8/numeric -> money and money -> numeric are assignment
        // casts; strings by I/O conversion; nothing else.
        if (to == .money and (from == .int4 or from == .int8 or from == .numeric)) return context != .implicit;
        if (from == .money and to == .numeric) return context != .implicit;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .macaddr8 or to == .macaddr8) {
        // macaddr <-> macaddr8 are implicit (B11 wave 4); strings by I/O.
        if ((from == .macaddr and to == .macaddr8) or (from == .macaddr8 and to == .macaddr)) return true;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .inet or from == .cidr or to == .inet or to == .cidr or from == .macaddr or to == .macaddr) {
        // cidr -> inet is implicit, inet -> cidr by assignment; strings by
        // I/O conversion (text(inet) by assignment).
        if (from == .cidr and to == .inet) return true;
        if (from == .inet and to == .cidr) return context != .implicit;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .refcursor or to == .refcursor) {
        // refcursor has no pg_cast entries either (B11 wave 6): strings by
        // I/O conversion only.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .pg_snapshot or to == .pg_snapshot or from == .txid_snapshot or to == .txid_snapshot) {
        // Snapshots have no pg_cast entries: strings by I/O conversion only.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .jsonpath or to == .jsonpath) {
        // jsonpath has no pg_cast entries: strings by I/O conversion only.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .xml or to == .xml) {
        // xml -> text/varchar/bpchar by assignment (binary); text -> xml
        // explicitly (XMLPARSE CONTENT).
        if (from == .xml) return characterType(to) and context != .implicit;
        return characterType(from) and context == .explicit;
    }
    if (from == .tsvector or to == .tsvector or from == .tsquery or to == .tsquery) {
        // No pg_cast entries: strings by I/O conversion only.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .regtype or to == .regtype or from == .regproc or to == .regproc) {
        // OID aliases share binary casts with oid, integer casts and string I/O.
        const target_alias = to == .regtype or to == .regproc;
        const source_alias = from == .regtype or from == .regproc;
        if (from == .oid or to == .oid or (target_alias and integral(from))) return true;
        if (source_alias and (to == .int4 or to == .int8)) return context != .implicit;
        // conversion.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (geometryType(from) or geometryType(to)) {
        // geo_ops casts (B11 wave 4): point -> box, path <-> polygon and
        // box -> polygon by assignment; the other conversions explicitly;
        // strings by I/O conversion.
        if ((from == .point and to == .box) or (from == .path and to == .polygon) or (from == .polygon and to == .path) or (from == .box and to == .polygon)) return context != .implicit;
        const explicit = switch (from) {
            .lseg => to == .point,
            .box => to == .point or to == .lseg or to == .circle,
            .polygon => to == .point or to == .box or to == .circle,
            .circle => to == .point or to == .box or to == .polygon,
            else => false,
        };
        if (explicit) return context == .explicit;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .point or to == .point or from == .box or to == .box) {
        // Geometric types: strings by I/O conversion only here.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (multirange.isMultirange(from) or multirange.isMultirange(to)) {
        // range -> its multirange explicitly (B11 wave 4); strings by I/O.
        if (types.isRange(from) and multirange.ofRange(types.dataTypeOf(from)) == types.dataTypeOf(to)) return context == .explicit;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (types.isRange(from) or types.isRange(to)) {
        // Ranges have no pg_cast entries: strings by I/O conversion only.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    // xid(xid8): the explicit cast keeps the low 32 bits (pg_cast).
    if (from == .xid8 and to == .xid) return context == .explicit;
    if (from == .pg_lsn or to == .pg_lsn or from == .xid8 or to == .xid8 or from == .tid or to == .tid) {
        // pg_lsn and xid8 have no pg_cast entries for the supported types
        // (xid8 -> xid is outside them): strings by I/O conversion only.
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (bitType(from) or bitType(to)) {
        // bit <-> varbit are implicit (binary); int4/int8 <-> bit explicit.
        if (bitType(from) and bitType(to)) return true;
        if ((to == .bit and (from == .int4 or from == .int8)) or (from == .bit and (to == .int4 or to == .int8))) return context == .explicit;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    if (from == .time or to == .time or from == .timetz or to == .timetz) {
        // pg_cast: time -> interval and time -> timetz are implicit;
        // interval/timestamp/timestamptz/timetz -> time and timestamptz ->
        // timetz are assignment casts; strings by I/O conversion.
        const implicit = (from == .time and (to == .interval or to == .timetz));
        const assignment = (to == .time and (from == .interval or from == .timestamp or from == .timestamptz or from == .timetz)) or
            (to == .timetz and from == .timestamptz);
        if (implicit) return true;
        if (assignment) return context != .implicit;
        if (stringType(to)) return context != .implicit;
        if (stringType(from)) return context == .explicit;
        return false;
    }
    return null;
}

/// select_common_type within the string category for the B11 types: TEXT is
/// preferred, NAME wins over VARCHAR/CHAR (implicit only one way), and
/// otherwise the first type wins.
fn characterCommon(a: Type, b: Type) Type {
    if (a == .text or b == .text) return .text;
    if (a == .name or b == .name) return .name;
    return a;
}

pub fn datetime(ty: Type) bool {
    return ty == .date or ty == .timestamp or ty == .timestamptz;
}

/// Promotion rank in the numeric category (int2 < ... < float8).
pub fn numericRank(ty: Type) u8 {
    return switch (ty) {
        .int2 => 0,
        .int4 => 1,
        .int8 => 2,
        .numeric => 3,
        .float4 => 4,
        .float8 => 5,
        else => 255,
    };
}

fn datetimeRank(ty: Type) u8 {
    return switch (ty) {
        .date => 0,
        .timestamp => 1,
        .timestamptz => 2,
        else => 255,
    };
}

/// Whether a cast from `from` to `to` exists in `context`.
pub fn castable(from: Type, to: Type, context: Context) bool {
    if (from == to) return true;
    if (from == .unknown) return true;
    if (to == .mysql_bigint_unsigned)
        return context == .assignment and (integral(from) or from == .numeric);
    if (from == .mysql_bigint_unsigned)
        return context == .explicit and (to == .numeric or stringType(to));
    if (types.elementType(from)) |element| {
        // array_coerce: an element cast in the same context; to strings by
        // I/O conversion (assignment).
        if (types.elementType(to)) |target| return castable(element, target, context);
        return stringType(to) and context != .implicit;
    }
    // From strings by I/O conversion (array_in), explicitly.
    if (types.isArray(to)) return stringType(from) and context == .explicit;
    if (extendedCast(from, to, context)) |allowed| return allowed;
    // Implicit promotions.
    if (numericCategory(from) and numericCategory(to) and numericRank(from) < numericRank(to)) return true;
    if (datetime(from) and datetime(to) and datetimeRank(from) < datetimeRank(to)) return true;
    if (stringType(from) and stringType(to)) return true;
    if ((from == .int2 or from == .int4 or from == .int8) and to == .oid) return true;
    if (context == .implicit) return false;
    // Assignment.
    if (numericCategory(from) and numericCategory(to)) return true;
    if (datetime(from) and datetime(to)) return true;
    if (stringType(to)) return true;
    if (from == .oid and (to == .int4 or to == .int8)) return true;
    if ((from == .json and to == .jsonb) or (from == .jsonb and to == .json)) return true;
    if (context == .assignment) return false;
    // Explicit only.
    if (stringType(from)) return true;
    if ((from == .boolean and to == .int4) or (from == .int4 and to == .boolean)) return true;
    // jsonb -> boolean / numeric / int2 / int4 / int8 / float4 / float8.
    if (from == .jsonb and (to == .boolean or numericCategory(to))) return true;
    return false;
}

/// select_common_type / operator promotion for two typed operands; null
/// when they do not unify.
/// Mixed REAL comparisons resolve a float8 operator, unlike CASE/GREATEST
/// common-type selection. Rounding an exact int/numeric to float4 first can
/// turn distinct values into equal ones (e.g. 16777217 and 16777216::real).
pub fn comparisonType(a: Type, b: Type) ?Type {
    // regtype has no operators of its own: oid's apply (binary coercible).
    if (a == .regtype or b == .regtype) return comparisonType(if (a == .regtype) .oid else a, if (b == .regtype) .oid else b);
    // point has no = operator and box compares only by area: neither has
    // ordinary comparison operators here.
    if (a == .point or b == .point or a == .box or b == .box) return null;
    if (a == .void or b == .void) return null;
    // xml and jsonpath have no comparison operators; tsvector and tsquery
    // compare only with their own type.
    if (a == .xml or b == .xml or a == .jsonpath or b == .jsonpath or a == .refcursor or b == .refcursor) return null;
    if (a == .pg_snapshot or b == .pg_snapshot or a == .txid_snapshot or b == .txid_snapshot) return null;
    if (a != b and (a == .tsvector or b == .tsvector or a == .tsquery or b == .tsquery)) return null;
    if (a != b and (a == .pg_internal_char or b == .pg_internal_char)) {
        const other = if (a == .pg_internal_char) b else a;
        return if (characterType(other)) .text else null;
    }
    // anyarray operators need the same array type on both sides.
    if (a != b and (types.isArray(a) or types.isArray(b))) return null;
    if (a != b and numericCategory(a) and numericCategory(b) and (a == .float4 or b == .float4)) return .float8;
    // bit and varbit compare with varbit's operators (varbit is preferred).
    if (a != b and bitType(a) and bitType(b)) return .varbit;
    // bpchar with varchar resolves bpchareq (one exact operand, varchar is
    // binary-coercible); any other string mix compares as TEXT.
    if (a != b and characterType(a) and characterType(b) and (a == .bpchar or b == .bpchar))
        return if ((a == .bpchar or a == .varchar) and (b == .bpchar or b == .varchar)) .bpchar else .text;
    return common(a, b);
}

pub fn common(a: Type, b: Type) ?Type {
    if (a == b) return a;
    // cidr values take inet's operators.
    if ((a == .inet and b == .cidr) or (a == .cidr and b == .inet)) return .inet;
    // Arrays unify through their element types (ARRAY[] sub-arrays, ||).
    if (types.elementType(a)) |left| {
        const right = types.elementType(b) orelse return null;
        return types.arrayType(common(left, right) orelse return null);
    }
    if (types.isArray(b)) return null;
    // time -> timetz and time -> interval are implicit one way only.
    if ((a == .time and b == .timetz) or (a == .timetz and b == .time)) return .timetz;
    if ((a == .time and b == .interval) or (a == .interval and b == .time)) return .interval;
    if (bitType(a) and bitType(b)) return a;
    if ((a == .bpchar and stringType(b)) or (stringType(a) and b == .bpchar) or
        (a == .varchar and stringType(b)) or (stringType(a) and b == .varchar)) return characterCommon(a, b);
    if (numericCategory(a) and numericCategory(b)) {
        const high = if (numericRank(a) > numericRank(b)) a else b;
        return high;
    }
    if (datetime(a) and datetime(b)) return if (datetimeRank(a) > datetimeRank(b)) a else b;
    if (stringType(a) and stringType(b)) return .text;
    // int2/int4/int8 -> oid is implicit (catalog OID comparisons).
    if ((a == .oid and (b == .int2 or b == .int4 or b == .int8)) or (b == .oid and (a == .int2 or a == .int4 or a == .int8))) return .oid;
    return null;
}

/// Arithmetic result type over two numeric-category operands. float4 with
/// a non-float operand promotes to float8 (no int/numeric x float4
/// operators exist).
pub fn arithmeticType(a: Type, b: Type) Type {
    if (a == .float8 or b == .float8) return .float8;
    if (a == .float4 or b == .float4) return if (a == b) .float4 else .float8;
    if (a == .numeric or b == .numeric) return .numeric;
    if (a == .int8 or b == .int8) return .int8;
    if (a == .int4 or b == .int4) return .int4;
    return .int2;
}

pub fn integerRange(ty: Type) struct { low: i64, high: i64 } {
    return switch (ty) {
        .int2 => .{ .low = -32768, .high = 32767 },
        .int4 => .{ .low = -2147483648, .high = 2147483647 },
        .oid => .{ .low = 0, .high = 4294967295 },
        else => .{ .low = -9223372036854775808, .high = 9223372036854775807 },
    };
}

pub fn Io(comptime config: types.Config) type {
    const V = types.Values(config);
    const N = numeric.Ops(config.numeric_digits);
    const J = jsonb.Jsonb(config.text_bytes, config.json_depth, config.numeric_digits);
    const TS = text_search.TextSearch(config.text_bytes, config.expr_depth);
    return struct {
        pub const TextSearch = TS;
        pub const Text = V.Text;
        pub const Cell = V.Cell;
        pub const Numerics = N;

        /// Validate PostgreSQL UTF-8 text using the scalar streaming lexer.
        /// NUL is invalid. Callers with C-string input semantics clip first.
        pub fn validTextUtf8(input: []const u8) bool {
            var check: @import("lexer.sig").Utf8Check = .{};
            for (input) |byte| check.feed(byte);
            return check.finish();
        }

        pub const Documents = J;
        /// The *send functions (binary results, record_send).
        pub const Send = @import("binary_send.sig").Send(@This());
        pub const SessionValues = SessionType;
        /// Calendar and time zone arithmetic (the MySQL codec's local times).
        pub const Temporal = temporal;
        pub const typeInfo = types.typeInfo;
        pub const typeFromOid = types.typeFromOid;
        /// Array types (wire codecs): element types and in-cell arrays.
        pub const elementData = types.elementData;
        pub const arrayData = types.arrayData;
        pub const typeOfData = types.typeOfData;
        pub const dataTypeOf = types.dataTypeOf;
        pub const rangeSubtype = types.rangeSubtype;
        pub const Arrays = V.Arrays;
        pub const Ranges = V.Ranges;
        pub const Records = V.Records;
        pub const ArrayShape = @import("array.sig").Shape;
        /// Largest text form of one cell (codec buffers).
        pub const format_bytes: usize = @as(usize, @max(config.text_bytes * 8, numeric.format_bytes)) + 64;

        fn appendBytes(text: *V.Text, bytes: []const u8) Error!void {
            if (bytes.len > config.text_bytes - text.len) return error.TextCapacity;
            @memcpy(text.bytes[text.len..][0..bytes.len], bytes);
            text.len += bytes.len;
        }

        fn integerText(value: i64, buffer: []u8) []const u8 {
            var digits: [20]u8 = undefined;
            var index: usize = digits.len;
            var magnitude: u64 = if (value < 0) @as(u64, @bitCast(-%value)) else @intCast(value);
            while (true) {
                index -= 1;
                digits[index] = @intCast('0' + magnitude % 10);
                magnitude /= 10;
                if (magnitude == 0) break;
            }
            var at: usize = 0;
            if (value < 0) {
                buffer[0] = '-';
                at = 1;
            }
            @memcpy(buffer[at..][0 .. digits.len - index], digits[index..]);
            return buffer[0 .. at + digits.len - index];
        }

        /// Text output of a non-NULL cell into `buffer` (at least
        /// format_bytes long). `verbose` booleans are true/false (casts,
        /// assignment); otherwise t/f (the output function).
        pub fn format(cell: *const V.Cell, verbose: bool, session: *const Session, buffer: []u8) Error![]const u8 {
            return switch (cell.*) {
                .null_value => buffer[0..0],
                .integer => |value| integerText(value, buffer),
                .boolean => |value| copy(buffer, if (verbose) (if (value) "true" else "false") else (if (value) "t" else "f")),
                .text => |*value| if (value.len > buffer.len) error.TextCapacity else copy(buffer, value.slice()),
                .float4 => |value| float_text.format(f32, value, session.extra_float_digits, buffer),
                .float8 => |value| float_text.format(f64, value, session.extra_float_digits, buffer),
                .numeric => |*value| N.format(value, buffer),
                .date => |value| temporal.formatDateStyle(value, session.date_style, buffer),
                .timestamp => |value| temporal.formatTimestampStyle(value, null, session.date_style, buffer),
                .timestamptz => |value| temporal.formatTimestampStyle(value, &session.zone, session.date_style, buffer),
                .interval => |value| temporal.formatIntervalStyle(value, session.interval_style, buffer),
                .jsonb => |*value| blk: {
                    var out: J.Text = .{ .bytes = buffer };
                    try J.render(value.slice(), 0, &out);
                    break :blk buffer[0..out.len];
                },
                .bpchar => |*value| if (value.len > buffer.len)
                    error.TextCapacity
                else if (value.len != 0 and value.slice()[0] == 0)
                    buffer[0..0]
                else
                    copy(buffer, value.slice()),
                .uuid => |*value| uuid.format(value, buffer),
                .bytea => |*value| if (session.bytea_escape)
                    (if (bytea.escapedLength(value.slice()) > buffer.len) error.TextCapacity else bytea.formatEscape(value.slice(), buffer))
                else if (value.len > (buffer.len -| 2) / 2) error.TextCapacity else bytea.format(value.slice(), buffer),
                .time => |value| time_of_day.format(value, buffer),
                .timetz => |value| time_of_day.formatTz(value, buffer),
                .bits => |*value| value.format(buffer),
                .money => |value| money.format(value, buffer),
                .pg_lsn => |value| catalog_ids.formatLsn(value, buffer),
                .xid8 => |value| catalog_ids.formatXid8(value, buffer),
                .tid => |value| catalog_ids.formatTid(value, buffer),
                .array => |*value| try ArrayText.format(value.slice(), session, buffer),
                .range => |*value| try RangeText.format(value.slice(), session, buffer),
                // inet hides a full-length netmask except in its text cast.
                .inet => |*value| network.format(value, value.cidr or verbose, buffer),
                .macaddr => |*value| network.formatMac(value, buffer),
                .macaddr8 => |*value| network.formatMac8(value, buffer),
                .geo => |*value| if (geometry.formatBytes(value.len) > buffer.len) error.TextCapacity else geometry.format(value.slice(), session.extra_float_digits, buffer),
                .multirange => |*value| try MultirangeText.format(value.slice(), session, buffer),
                .point => |value| geometric.formatPoint(value, session.extra_float_digits, buffer),
                .box => |value| geometric.formatBox(value, session.extra_float_digits, buffer),
                .xml => |*value| try xml.output(value.slice(), buffer),
                // regtypeout: the type's SQL name, or the number.
                .regtype => |oid| blk: {
                    if (types.regtypeName(oid)) |name| break :blk copy(buffer, name);
                    if (session.sequences) |hook| if (hook.type_name) |name| {
                        if (try name(hook.ptr, oid, buffer)) |used| break :blk buffer[0..used];
                    };
                    break :blk integerText(oid, buffer);
                },
                .regproc => |oid| blk: {
                    if (session.regproc_numeric_output) break :blk integerText(oid, buffer);
                    if (oid == 0) break :blk copy(buffer, "-");
                    if (session.sequences) |hook| if (hook.routine_name) |name| {
                        if (try name(hook.ptr, oid, buffer)) |used| break :blk buffer[0..used];
                    };
                    if (@import("catalog.sig").builtinRoutineName(oid)) |name| break :blk copy(buffer, name);
                    break :blk integerText(oid, buffer);
                },
                // Stored as their canonical output text.
                .tsvector, .tsquery => |*value| if (value.len > buffer.len) error.TextCapacity else copy(buffer, value.slice()),
                .pg_internal_char => |value| if (value == 0)
                    buffer[0..0]
                else if (value < 128)
                    copy(buffer, &.{value})
                else
                    copy(buffer, &.{ '\\', '0' + (value >> 6), '0' + ((value >> 3) & 7), '0' + (value & 7) }),
                .record => |*value| try formatRecord(value.slice(), session, buffer),
                // enum_out: the label, through the Database (domains lane).
                .enum_value => |label| blk: {
                    const hook = session.domains orelse return error.UnsupportedStatement;
                    break :blk buffer[0..try hook.enum_label(hook.ptr, label.type_oid, label.key, buffer)];
                },
            };
        }

        /// record_out (B11 wave 5, composite lane): `(f1,f2,...)`, each
        /// field's output text quoted as rowtypes.c does, NULL as nothing.
        fn formatRecord(stored: []const u8, session: *const Session, buffer: []u8) Error![]const u8 {
            if (buffer.len < 2) return error.TextCapacity;
            var fresh: V.Text = .{};
            const bytes = try currentRecord(stored, session, &fresh);
            buffer[0] = '(';
            var used: usize = 1;
            var reader = V.Records.Reader.init(bytes);
            var item: V.Records.Field = .{};
            while (reader.next(&item)) {
                if (reader.index > 1) {
                    if (used == buffer.len) return error.TextCapacity;
                    buffer[used] = ',';
                    used += 1;
                }
                if (item.cell == .null_value) continue;
                if (item.cell == .record) {
                    // A nested record (records lane): its text goes straight
                    // into the output and is quoted there (it always holds
                    // parentheses), so the recursion keeps no buffer.
                    if (used == buffer.len) return error.TextCapacity;
                    buffer[used] = '"';
                    used += 1;
                    const inner = try formatRecord(item.cell.record.slice(), session, buffer[used..]);
                    used = try quoteInPlace(buffer, used, inner.len);
                } else if (try regFieldText(&item, session, buffer, used)) |end| {
                    used = end;
                } else used = try appendFieldText(&item.cell, session, buffer, used);
            }
            // Fields the type gained after the value was stored print as
            // NULLs (a table's row type after ADD COLUMN).
            if (record_module.typeOid(bytes) != types.record_oid) if (compositeLayout(session, record_module.typeOid(bytes))) |layout| {
                var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                var count: usize = 0;
                while (fields.next()) |_| count += 1;
                var at = record_module.fieldCount(bytes);
                while (at < count) : (at += 1) {
                    if (used == buffer.len) return error.TextCapacity;
                    buffer[used] = ',';
                    used += 1;
                }
            };
            if (used == buffer.len) return error.TextCapacity;
            buffer[used] = ')';

            return buffer[0 .. used + 1];
        }

        /// A field of a reg type (its typmod kept, e.g. oid::regclass):
        /// the type's output text, quoted, after buffer[0..used]; null for
        /// any other field.
        noinline fn regFieldText(item: *const V.Records.Field, session: *const Session, buffer: []u8, used: usize) Error!?usize {
            const reg = ast.regKind(item.typmod);
            if (reg == .none or item.cell != .integer or item.cell.integer < 0 or item.cell.integer > 0xffffffff) return null;
            var field_text: [format_bytes]u8 = undefined;
            const length = (try regOutput(session, reg, @intCast(item.cell.integer), &field_text)) orelse return null;
            var at = used;
            try record_module.appendQuoted(buffer, &at, field_text[0..length]);
            return at;
        }

        /// One non-record field's output text, quoted as record_out does,
        /// after buffer[0..used]; its own frame holds the field text.
        noinline fn appendFieldText(cell: *const V.Cell, session: *const Session, buffer: []u8, used: usize) Error!usize {
            var at = used;
            // Text of any length (out of line too) quotes as it is.
            if (cell.* == .text) {
                try record_module.appendQuoted(buffer, &at, cell.text.slice());
                return at;
            }
            // A long value formats into the free end of the output and is
            // quoted below it.
            if (V.outOfLine(cell) != null) {
                const text = try format(cell, false, session, buffer[used..]);
                const tail = buffer[buffer.len - text.len ..];
                std.mem.copyBackwards(u8, tail, text);
                try record_module.appendQuoted(buffer[0 .. buffer.len - text.len], &at, tail);
                return at;
            }
            var field_text: [format_bytes]u8 = undefined;
            const text = try format(cell, false, session, &field_text);
            try record_module.appendQuoted(buffer, &at, text);
            return at;
        }

        /// Doubles the quotes and backslashes of buffer[start..start + len]
        /// in place and closes the quote; returns the end.
        fn quoteInPlace(buffer: []u8, start: usize, len: usize) Error!usize {
            var extra: usize = 0;
            for (buffer[start..][0..len]) |byte| {
                if (byte == '"' or byte == '\\') extra += 1;
            }
            if (start + len + extra + 1 > buffer.len) return error.TextCapacity;
            var from = len;
            var to = len + extra;
            while (from > 0) {
                from -= 1;
                const byte = buffer[start + from];
                to -= 1;
                buffer[start + to] = byte;
                if (byte == '"' or byte == '\\') {
                    to -= 1;
                    buffer[start + to] = byte;
                }
            }
            buffer[start + len + extra] = '"';
            return start + len + extra + 1;
        }

        /// record_in (B11 wave 5, composite lane) of composite type `oid`
        /// whose fields are `layout`: 22P02 for malformed input (too few or
        /// too many columns, junk after the right parenthesis).
        pub noinline fn parseRecord(input: []const u8, oid: u32, layout: []const u8, session: *const Session) Error!V.Cell {
            var scratch: [format_bytes]u8 = undefined;
            // Unquoting never lengthens: a longer literal takes its room
            // from the top of the value region.
            var claim: TopClaim = .{};
            const large: []u8 = if (input.len > scratch.len) claim.take(session, 2) else &.{};
            defer claim.release();
            return parseRecordIn(input, oid, layout, session, if (large.len > scratch.len) large else &scratch, 1);
        }

        /// record_in over `scratch`: a nested record field's text is
        /// unquoted into it and parsed from there with the rest of it, so
        /// the recursion (at most record_depth levels) keeps no buffer.
        fn parseRecordIn(input: []const u8, oid: u32, layout: []const u8, session: *const Session, scratch: []u8, level: usize) Error!V.Cell {
            try stack_guard.check();
            var at: usize = 0;
            while (at < input.len and record_module.space(input[at])) at += 1;
            if (at >= input.len or input[at] != '(') return malformedRecord(session, input, "Missing left parenthesis.");
            at += 1;
            var out: V.Text = .{};
            var builder = try recordBuilder(&out, oid, session);
            errdefer builder.discard();
            var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
            var first = true;
            while (fields.next()) |field| {
                if (!first) {
                    // A missing comma: too few columns.
                    if (at >= input.len) return malformedRecord(session, input, "Unexpected end of input.");
                    if (input[at] != ',') return malformedRecord(session, input, "Too few columns.");
                    at += 1;
                }
                first = false;
                const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                const data_type = types.dataTypeOf(typed.ty);
                const scanned = record_module.scanField(input, &at, scratch) catch |err| return if (err == error.InvalidTextRepresentation) malformedRecord(session, input, "Unexpected end of input.") else err;
                builder.hold();
                const cell: V.Cell = if (scanned.null_value) .null_value else if (typed.ty == .record) blk: {
                    // A nested composite field (records lane).
                    if (level >= V.record_depth) return error.StatementTooComplex;
                    const nested = compositeLayout(session, field.oid) orelse return error.UndefinedObject;
                    break :blk try parseRecordIn(scratch[0..scanned.len], field.oid, nested, session, scratch[scanned.len..], level + 1);
                } else parse(typed.ty, typed.typmod, scratch[0..scanned.len], session) catch |err| return fieldInputFailure(session, err, typed.ty, scratch[0..scanned.len]);
                // domain_in checks the constraints, a NULL's too.
                if (field.domain != 0) try checkDomain(session, field.domain, &cell);
                try builder.rejoin();
                // A base type field's typmod is the base type's OID (oidType).
                try builder.append(data_type, typed.typmod, &cell);
            }
            if (at >= input.len) return malformedRecord(session, input, "Unexpected end of input.");
            if (input[at] != ')') return malformedRecord(session, input, "Too many columns.");
            at += 1;
            while (at < input.len and record_module.space(input[at])) at += 1;
            if (at != input.len) return malformedRecord(session, input, "Junk after right parenthesis.");
            try finishRecord(&builder, session);
            return .{ .record = out };
        }

        /// record_in's 22P02: malformed record literal: "<input>" + DETAIL.
        noinline fn malformedRecord(session: *const Session, input: []const u8, detail: []const u8) Error {
            if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("malformed record literal: \"{s}\"", .{input}).detail("{s}", .{detail});
            return error.InvalidTextRepresentation;
        }

        /// A record field (or range bound) its type's input function
        /// rejects: that function's message (record_in reports the
        /// field's, `"zed"` for double precision).
        pub noinline fn fieldInputFailure(session: *const Session, err: Error, ty: Type, bytes: []const u8) Error {
            const report = session.report orelse return err;
            if (!report.describes(err)) messages.describeInput(report, err, ty, bytes);
            return err;
        }

        /// ExecEvalConvertRowtype (convert_tuples_by_name): a table's row as
        /// the row of another table, usually an ancestor, whose columns it
        /// holds by name, wherever they stand; its other columns drop out.
        /// Null when a column is missing or of another type.
        noinline fn rowByNames(stored: []const u8, layout: []const u8, typmod: i32, session: *const Session) Error!?V.Cell {
            var fresh: V.Text = .{};
            const bytes = try currentRecord(stored, session, &fresh);
            const from = compositeLayout(session, V.Records.typeOf(bytes)) orelse return null;
            var out: V.Text = .{};
            var builder = try recordBuilder(&out, @intCast(typmod), session);
            var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
            while (fields.next()) |field| {
                var sources: catalog_objects.CompositeFields = .{ .bytes = from };
                var reader = V.Records.Reader.init(bytes);
                var item: V.Records.Field = .{};
                const found = while (sources.next()) |source| {
                    // A column added after the row was formed reads as NULL.
                    if (!reader.next(&item)) item = .{ .data_type = types.typeFromOid(source.oid) orelse break false, .typmod = source.typmod };
                    if (std.mem.eql(u8, source.name, field.name)) break source.oid == field.oid;
                } else false;
                if (!found) {
                    builder.discard();
                    return null;
                }
                errdefer builder.discard();
                try builder.append(item.data_type, item.typmod, &item.cell);
            }
            try finishRecord(&builder, session);
            return .{ .record = out };
        }

        /// Record casts: to and from the string types by I/O conversion,
        /// between records when the target is anonymous or the same type,
        /// or when its fields have exactly the value's field types. Casts to
        /// an enum pass through here too (domains lane).
        fn castRecord(cell: V.Cell, to: Type, typmod: i32, session: *const Session) Error!V.Cell {
            if (to == .enum_value) return castEnum(&cell, typmod, session);
            if (cell == .record) {
                const bytes = cell.record.slice();
                if (to == .record) {
                    // To its own type: made current (the binder puts such a
                    // cast over columns of altered types).
                    if (typmod > 0 and V.Records.typeOf(bytes) == @as(u32, @intCast(typmod))) return currentCell(cell, session);
                    if (typmod <= 0) return cell;
                    const layout = compositeLayout(session, @intCast(typmod)) orelse return error.CannotCoerce;
                    if (row_types.relationOfRowType(@intCast(typmod)) != null and row_types.relationOfRowType(V.Records.typeOf(bytes)) != null) {
                        if (try rowByNames(bytes, layout, typmod, session)) |converted| return converted;
                    }
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout };
                    var reader = V.Records.Reader.init(bytes);
                    var item: V.Records.Field = .{};
                    while (fields.next()) |field| {
                        if (!reader.next(&item)) return error.CannotCoerce;
                        // A base type field: its value type, the base type's OID as typmod.
                        if (types.baseFieldData(field.typmod)) |base| {
                            if (item.data_type != base or item.typmod != @as(i64, field.oid)) return error.CannotCoerce;
                            continue;
                        }
                        if (types.typeOid(item.data_type) != field.oid or item.typmod != field.typmod) return error.CannotCoerce;
                    }
                    if (reader.index != reader.total) return error.CannotCoerce;
                    return .{ .record = try V.Records.retyped(bytes, @intCast(typmod), typeStamp(session, @intCast(typmod)), spillRegion(session)) };
                }
                if (!characterType(to)) return error.CannotCoerce;
                // Text longer than a cell renders out of line (toText).
                return cast(try toText(&cell, false, session), .text, to, typmod, session);
            }
            return switch (cell) {
                .text => |*value| parse(.record, typmod, value.slice(), session),
                .bpchar => |*value| parse(.record, typmod, value.slice(), session),
                else => error.CannotCoerce,
            };
        }

        /// The lseg/line/path/polygon/circle layout (wire codecs).
        pub const Geometry = geometry;

        /// Multirange text I/O (multirange.sig).
        pub const MultirangeText = multirange.MultirangeText(config, @This());
        pub const Multiranges = V.Multiranges;

        /// multirange(range) and the range -> multirange cast.
        /// `multirange_type`: the result type (a user range shares its
        /// subtype with a built-in one, so the cell cannot name it).
        pub fn multirangeOf(range_cell: *const V.Cell, multirange_type: Type, session: *const Session) Error!V.Cell {
            const range = V.Ranges.decode(range_cell.range.slice());
            const range_data = multirange.rangeOf(types.dataTypeOf(multirange_type)) orelse types.rangeOfData(range.subtype) orelse return error.UndefinedFunction;
            var builder = MultirangeBuilder.init(range_data);
            errdefer builder.discard();
            try builder.add(&range, session);
            return .{ .multirange = try builder.finish(session) };
        }

        /// A range's cell bytes: inline, else (round 18, types lane: a
        /// bound longer than a cell) written out of line in the statement
        /// value region; TextCapacity without one.
        pub fn rangeTextIn(range: *const V.Ranges.Range, session: *const Session) Error!V.Text {
            var out: V.Text = .{};
            V.Ranges.encode(range, &out) catch |err| {
                if (err != error.TextCapacity) return err;
                if (comptime config.text_bytes < @sizeOf(usize)) return err;
                const region = spillRegion(session) orelse return err;
                var sink: V.Arrays.Out = .{ .bytes = region.available(), .wide = true };
                try V.Ranges.encodeOut(range, &sink);
                if (sink.len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
                region.used += sink.len;
                return V.Text.fromValueBytes(sink.slice());
            };
            return out;
        }

        /// A multirange built range by range (Multiranges.add): in a cell
        /// while it fits, then (round 18, types lane) in two halves of a
        /// claim on the top of the statement value region, so ranges and
        /// bounds the caller spills meanwhile stay below it. finish()
        /// copies a longer result out of line and gives the claim back.
        pub const MultirangeBuilder = struct {
            set: V.Text = .{},
            scratch: V.Text = .{},
            claim: TopClaim = .{},
            wide_set: V.Arrays.Out = undefined,
            wide_scratch: V.Arrays.Out = undefined,
            wide: bool = false,

            pub fn init(range_type: types.DataType) MultirangeBuilder {
                var builder: MultirangeBuilder = .{};
                V.Multiranges.empty(range_type, &builder.set);
                return builder;
            }

            pub fn add(self: *MultirangeBuilder, range: *const V.Ranges.Range, session: *const Session) Error!void {
                if (self.wide) return V.Multiranges.addOut(&self.wide_set, range, &self.wide_scratch);
                // add() leaves `set` as it was when the result outgrows it.
                V.Multiranges.add(&self.set, range, &self.scratch) catch |err| {
                    if (err != error.TextCapacity) return err;
                    try self.widen(session);
                    return V.Multiranges.addOut(&self.wide_set, range, &self.wide_scratch);
                };
            }

            fn widen(self: *MultirangeBuilder, session: *const Session) Error!void {
                const bytes = self.claim.take(session, 2);
                if (bytes.len == 0) return error.TextCapacity;
                const half = bytes.len / 2;
                self.wide = true;
                self.wide_set = .{ .bytes = bytes[0..half], .wide = true };
                self.wide_scratch = .{ .bytes = bytes[half..], .wide = true };
                try V.Arrays.putBytesOut(&self.wide_set, self.set.slice());
            }

            /// The multirange's Text (out of line when longer than a cell).
            pub fn finish(self: *MultirangeBuilder, session: *const Session) Error!V.Text {
                if (!self.wide) return self.set;
                defer self.claim.release();
                self.wide = false;
                return textIn(self.wide_set.slice(), session);
            }

            /// Gives the claim back (a failed build).
            pub fn discard(self: *const MultirangeBuilder) void {
                if (self.wide) self.claim.release();
            }
        };

        fn geometryKind(ty: Type) geometry.Kind {
            return switch (ty) {
                .lseg => .lseg,
                .line => .line,
                .path => .path,
                .polygon => .polygon,
                else => .circle,
            };
        }

        /// The function-based geometric casts (B11 wave 4): point(box |
        /// lseg | polygon | circle), box(point | polygon | circle),
        /// lseg(box), circle(box | polygon), polygon(box | circle | path)
        /// and path(polygon).
        pub fn geometryCast(cell: *const V.Cell, to: Type, session: *const Session) Error!V.Cell {
            var build: GeoBuild = undefined;
            build.init(session);
            const out = &build.out;
            const bytes: []const u8 = if (cell.* == .geo) cell.geo.slice() else &.{};
            const kind: ?geometry.Kind = if (cell.* == .geo) geometry.kindOf(bytes) else null;
            switch (to) {
                .point => return .{ .point = switch (cell.*) {
                    .box => |value| geometric.center(value),
                    .geo => switch (kind.?) {
                        .lseg => try geometry.lsegCenter(geometry.lseg(bytes)),
                        .circle => geometry.circle(bytes).center,
                        .polygon => (try geometry.polygonCircle(bytes)).center,
                        else => return error.CannotCoerce,
                    },
                    else => return error.CannotCoerce,
                } },
                .box => return .{ .box = switch (cell.*) {
                    .point => |value| .{ .high = value, .low = value },
                    .geo => switch (kind.?) {
                        .polygon => geometry.boundBox(bytes),
                        .circle => try geometry.circleBox(geometry.circle(bytes)),
                        else => return error.CannotCoerce,
                    },
                    else => return error.CannotCoerce,
                } },
                .lseg => {
                    if (cell.* != .box) return error.CannotCoerce;
                    try geometry.writeLseg(out, .{ .a = cell.box.high, .b = cell.box.low });
                },
                .circle => {
                    if (cell.* == .box) {
                        try geometry.writeCircle(out, try geometry.boxCircle(cell.box));
                    } else if (kind == .polygon) {
                        try geometry.writeCircle(out, try geometry.polygonCircle(bytes));
                    } else return error.CannotCoerce;
                },
                .polygon => {
                    if (cell.* == .box) {
                        try geometry.boxPolygon(cell.box, out);
                    } else if (kind == .circle) {
                        geometry.circlePolygon(12, geometry.circle(bytes), out) catch |err| {
                            if (err == error.UnsupportedStatement) if (session.report) |report| {
                                _ = report.begin(err).message("cannot convert circle with radius zero to polygon", .{});
                            };
                            return err;
                        };
                    } else if (kind == .path) {
                        geometry.repoint(bytes, .polygon, out) catch |err| {
                            if (err == error.InvalidParameterValue) if (session.report) |report| {
                                _ = report.begin(err).message("open path cannot be converted to polygon", .{});
                            };
                            return err;
                        };
                    } else return error.CannotCoerce;
                },
                .path => {
                    if (kind != .polygon) return error.CannotCoerce;
                    try geometry.repoint(bytes, .path, out);
                },
                else => return error.CannotCoerce,
            }
            return build.finish(session);
        }

        /// Builds a geometric value (geometry.sig bytes) into the statement
        /// value region when there is one, so a path or polygon longer than
        /// a cell stays there out of line; else into a cell (TextCapacity
        /// past it).
        pub const GeoBuild = struct {
            text: V.Text,
            region: ?*types.ValueBytes,
            out: geometry.Writer,

            pub fn init(self: *GeoBuild, session: *const Session) void {
                self.text = .{};
                self.region = null;
                if (comptime config.text_bytes >= @sizeOf(usize)) if (spillRegion(session)) |region| {
                    if (region.available().len > config.text_bytes) {
                        self.region = region;
                        self.out = .{ .bytes = region.available() };
                        return;
                    }
                };
                self.out = .{ .bytes = &self.text.bytes };
            }

            pub fn finish(self: *GeoBuild, session: *const Session) Error!V.Cell {
                const bytes = self.out.slice();
                const region = self.region orelse {
                    self.text.len = bytes.len;
                    return .{ .geo = self.text };
                };
                if (bytes.len > config.text_bytes) {
                    if (bytes.len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
                    region.used += bytes.len;
                }
                return .{ .geo = V.Text.fromValueBytes(bytes) };
            }
        };

        /// Range text I/O and constructors (range_text.sig).
        pub const RangeText = range_text.RangeText(config, @This());

        /// Array text I/O and element-wise casts (array_text.sig).
        pub const ArrayText = array_text.ArrayText(config, @This());

        fn copy(buffer: []u8, value: []const u8) []const u8 {
            @memcpy(buffer[0..value.len], value);
            return buffer[0..value.len];
        }

        pub fn appendCell(text: *V.Text, cell: *const V.Cell, verbose: bool, session: *const Session) Error!void {
            switch (cell.*) {
                .null_value => {},
                .text => |*value| try appendBytes(text, value.slice()),
                else => {
                    var buffer: [format_bytes]u8 = undefined;
                    try appendBytes(text, try format(cell, verbose, session, &buffer));
                },
            }
        }

        pub fn toText(cell: *const V.Cell, verbose: bool, session: *const Session) Error!V.Cell {
            if (cell.* == .null_value) return .null_value;
            if (cell.* == .text) return cell.*;
            if (comptime config.text_bytes >= @sizeOf(usize)) {
                // Out-of-line jsonb and bytea render out of line too (value-heap lane).
                if ((cell.* == .jsonb or cell.* == .bytea) and V.outOfLine(cell) != null and spillRegion(session) != null)
                    return .{ .text = try renderIn(cell, verbose, session) };
                if (V.largeBytes(cell) != null or (aclArray(cell) and session.value_bytes != null)) {
                    const arena = session.value_bytes orelse return error.TextCapacity;
                    const rendered = try format(cell, verbose, session, arena.available());
                    if (rendered.len > config.text_bytes) arena.used += rendered.len;
                    return .{ .text = V.Text.fromValueBytes(rendered) };
                }
            }
            var text: V.Text = .{};
            appendCell(&text, cell, verbose, session) catch |err| {
                // Any value whose text is longer than a cell holds inline
                // (a jsonb document, a long array or numeric) renders into
                // the statement value region and is kept out of line.
                if (comptime config.text_bytes >= @sizeOf(usize)) if (err == error.TextCapacity) if (session.value_bytes) |arena| {
                    const rendered = try format(cell, verbose, session, arena.available());
                    if (rendered.len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
                    if (rendered.len > config.text_bytes) arena.used += rendered.len;
                    return .{ .text = V.Text.fromValueBytes(rendered) };
                };
                return err;
            };
            return .{ .text = text };
        }

        fn aclArray(cell: *const V.Cell) bool {
            return cell.* == .array and V.Arrays.elementType(cell.array.slice()) == .aclitem;
        }

        fn clipName(bytes: []const u8) []const u8 {
            if (bytes.len < types.pg_name_bytes) return bytes;
            var end: usize = types.pg_name_bytes - 1;
            while (end != 0 and bytes[end] & 0xc0 == 0x80) end -= 1;
            return bytes[0..end];
        }

        /// A date past the timestamp range: 22008, or for a comparison
        /// (ast.date_compare_typmod) the infinite timestamp of its side.
        fn dateOverflow(err: Error, days: i32, typmod: i32, zoned: bool) Error!V.Cell {
            if (typmod != ast.date_compare_typmod) return err;
            const end: i64 = if (days < 0) temporal.timestamp_no_begin else temporal.timestamp_no_end;
            return if (zoned) .{ .timestamptz = end } else .{ .timestamp = end };
        }

        noinline fn specialIntegerFailure(session: *const Session, nan: bool, to: Type) Error {
            const name = if (to == .int2) "smallint" else if (to == .int4) "integer" else "bigint";
            if (session.report) |report| _ = report.begin(error.UnsupportedStatement).message("cannot convert {s} to {s}", .{ if (nan) "NaN" else "infinity", name });
            return error.UnsupportedStatement;
        }

        /// bytea_int2 / bytea_int4 / bytea_int8: the bytes, most
        /// significant first, in the integer's width (shorter is zero-
        /// extended; longer is out of range).
        noinline fn byteaInteger(bytes: []const u8, to: Type, session: *const Session) Error!V.Cell {
            const width: usize = if (to == .int2) 2 else if (to == .int4) 4 else 8;
            if (bytes.len > width) {
                if (session.report) |report| _ = report.begin(error.NumericValueOutOfRange).message("{s} out of range", .{if (to == .int2) "smallint" else if (to == .int4) "integer" else "bigint"});
                return error.NumericValueOutOfRange;
            }
            var word: u64 = 0;
            for (bytes) |byte| word = (word << 8) | byte;
            const value: i64 = switch (width) {
                2 => @as(i16, @bitCast(@as(u16, @truncate(word)))),
                4 => @as(i32, @bitCast(@as(u32, @truncate(word)))),
                else => @bitCast(word),
            };
            return .{ .integer = value };
        }

        fn textCell(bytes: []const u8) Error!V.Cell {

            var text: V.Text = .{};
            try appendBytes(&text, bytes);
            return .{ .text = text };
        }

        pub fn jsonbCell(source: []const u8) Error!V.Cell {
            return jsonbCellControlled(source, null);
        }

        pub fn jsonbCellControlled(source: []const u8, control: ?*types.ExecutionControl) Error!V.Cell {
            var buffer: J.Buffer = .{};
            try J.parseControlled(source, &buffer, control);
            var text: V.Text = .{};
            try appendBytes(&text, buffer.bytes[0..buffer.len]);
            return .{ .jsonb = text };
        }

        /// jsonb_in with the statement value region (value-heap lane): a
        /// canonical document longer than a cell is out of line there.
        pub fn jsonbCellIn(source: []const u8, session: *const Session) Error!V.Cell {
            if (jsonbCellControlled(source, session.control)) |cell| return cell else |err| {
                if (err != error.TextCapacity) return err;
            }
            if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
            const region = spillRegion(session) orelse return error.TextCapacity;
            const available = region.available();
            const used = J.parseWide(source, available, session.control) catch |err|
                return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (used > outOfLineLimit(session)) return error.ProgramLimitExceeded;
            if (used <= config.text_bytes) {
                var text: V.Text = .{};
                try appendBytes(&text, available[0..used]);
                return .{ .jsonb = text };
            }
            region.used += used;
            return .{ .jsonb = V.Text.fromValueBytes(available[0..used]) };
        }

        /// The statement value region when values may go out of line (value
        /// memory is bound, value-heap lane); null keeps the inline-only
        /// behaviour (TextCapacity beyond a cell).
        pub fn spillRegion(session: *const Session) ?*types.ValueBytes {
            if (session.max_value_bytes == 0) return null;
            return session.value_bytes;
        }

        /// The longest out-of-line value a statement may build.
        pub fn outOfLineLimit(session: *const Session) usize {
            if (session.max_value_bytes == 0) return config.max_value_bytes;
            return @min(config.max_value_bytes, session.max_value_bytes);
        }

        /// `bytes` as a cell's Text: inline, else copied out of line into the
        /// statement value region (value-heap lane), else TextCapacity.
        pub fn textIn(bytes: []const u8, session: *const Session) Error!V.Text {
            var text: V.Text = .{};
            if (bytes.len <= config.text_bytes) {
                try appendBytes(&text, bytes);
                return text;
            }
            if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
            const region = spillRegion(session) orelse return error.TextCapacity;
            if (bytes.len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
            // A value the region already holds is not copied again.
            const base = @intFromPtr(region.bytes.ptr);
            const at = @intFromPtr(bytes.ptr);
            if (region.bytes.len != 0 and at >= base and at - base + bytes.len <= region.used) return V.Text.fromValueBytes(bytes);
            return V.Text.fromValueBytes(try region.copy(bytes));
        }

        /// `cell`, or the value a compressed one stands for, restored in the
        /// statement value region (compression_store.sig). Only a reference
        /// to a column with a compression method comes here.
        pub fn unpacked(cell: V.Cell, session: *const Session) Error!V.Cell {
            const heap = session.packed_values orelse return cell;
            const stored = heap.packedValue(V.outOfLine(&cell) orelse return cell) orelse return cell;
            return unpack(&cell, stored, session);
        }

        noinline fn unpack(cell: *const V.Cell, stored: []const u8, session: *const Session) Error!V.Cell {
            const compression = @import("compression.sig");
            const head = compression.header(stored) catch return corruptValue(session, null);
            const region = spillRegion(session) orelse return error.TextCapacity;
            if (head.raw_len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
            if (head.raw_len > region.bytes.len - region.used) return error.WorkspaceCapacity;
            const out = region.available()[0..head.raw_len];
            compression.unpack(stored, out) catch return corruptValue(session, head.method.name());
            region.used += out.len;
            return V.relocated(cell, out);
        }

        /// PostgreSQL's data_corrupted for a value that does not unpack.
        fn corruptValue(session: *const Session, method: ?[]const u8) Error {
            if (session.report) |report| {
                const builder = report.begin(error.InternalError).state("XX001");
                _ = if (method) |name| builder.message("compressed {s} data is corrupt", .{name}) else builder.message("invalid compression method id", .{});
            }
            return error.InternalError;
        }

        /// Working memory taken from the top of the statement value region
        /// (value-heap lane): the region's end moves down by the claimed
        /// bytes until release(), so values spilled meanwhile (which grow
        /// from the bottom) never meet it, and values spilled below it
        /// outlive it. Claims nest and are released in reverse order.
        /// Without a region (or a nearly full one) the claim is empty and
        /// the caller keeps its inline buffers.
        pub const TopClaim = struct {
            region: ?*types.ValueBytes = null,
            full: usize = 0,

            /// Claims a `share`-th of the region's free bytes.
            pub fn take(self: *TopClaim, session: *const Session, share: usize) []u8 {
                self.region = null;
                if (comptime config.text_bytes < @sizeOf(usize)) return &.{};
                const region = spillRegion(session) orelse return &.{};
                const free = region.bytes.len - region.used;
                const count = (free / share) & ~@as(usize, 15);
                if (count <= 2 * config.text_bytes) return &.{};
                self.region = region;
                self.full = region.bytes.len;
                const keep = region.bytes.len - count;
                const claimed = region.bytes[keep..];
                region.bytes = region.bytes[0..keep];
                return claimed;
            }

            pub fn release(self: *const TopClaim) void {
                const region = self.region orelse return;
                region.bytes = region.bytes.ptr[0..self.full];
            }
        };

        /// The output of a function whose text result may outgrow a cell
        /// (value-heap lane). With a statement value region it is written
        /// straight into the region's free space; a result that fits a cell
        /// is copied inline at the end and its region bytes are given back,
        /// a longer one stays there out of line. Without a region it is the
        /// inline cell (TextCapacity beyond, as before).
        ///
        /// A builder that evaluates an argument while it writes (concat,
        /// format, json_build_object) brackets the evaluation with hold() and
        /// rejoin(): an argument may itself spill into the region, and the
        /// bytes written so far move above it rather than under it.
        ///
        /// Initialise in place (`var g: Growing = undefined; g.init(...)`):
        /// the inline output points into the value itself.
        pub const Growing = struct {
            out: strings.Out,
            region: ?*types.ValueBytes,
            start: usize,
            text: V.Text,

            pub fn init(self: *Growing, session: *const Session) void {
                self.region = null;
                self.start = 0;
                self.text = .{};
                if (comptime config.text_bytes >= @sizeOf(usize)) if (spillRegion(session)) |region| {
                    // A nearly full region keeps the inline behaviour.
                    if (region.available().len > config.text_bytes) {
                        self.region = region;
                        self.start = region.used;
                        self.out = .{ .bytes = region.available() };
                        return;
                    }
                };
                self.out = .{ .bytes = &self.text.bytes };
            }

            /// Claims the bytes written so far before an argument is evaluated.
            pub fn hold(self: *Growing) void {
                if (self.region) |region| region.used = self.start + self.out.len;
            }

            /// After the evaluation: whatever it spilled into the region sits
            /// at the claimed end, so the written bytes move above it.
            pub fn rejoin(self: *Growing) Error!void {
                const region = self.region orelse return;
                const end = self.start + self.out.len;
                if (region.used <= end) return;
                const to = region.used;
                if (self.out.len > region.bytes.len - to) return error.WorkspaceCapacity;
                @memcpy(region.bytes[to..][0..self.out.len], region.bytes[self.start..end]);
                self.start = to;
                self.out.bytes = region.bytes[to..];
            }

            /// Gives the region bytes back (a NULL or failed result).
            pub fn discard(self: *const Growing) void {
                if (self.region) |region| region.used = self.start;
            }

            /// A failed build: a write that found no room in the region is
            /// a full region (WorkspaceCapacity); inline it is a full cell
            /// (TextCapacity). Other errors pass through.
            pub fn failure(self: *const Growing, err: Error) Error {
                self.discard();
                if (self.region != null and self.out.full and err == error.TextCapacity) return error.WorkspaceCapacity;
                return err;
            }

            /// Appends a value's text output (appendCell).
            pub fn appendCell(self: *Growing, cell: *const V.Cell, verbose: bool, session: *const Session) Error!void {
                switch (cell.*) {
                    .null_value => {},
                    .text => |*value| try self.out.append(value.slice()),
                    else => self.out.len += (format(cell, verbose, session, self.out.bytes[self.out.len..]) catch |err|
                        return if (err == error.TextCapacity) self.out.overflow() else err).len,
                }
            }

            /// The bytes written so far.
            pub fn slice(self: *const Growing) []const u8 {
                return self.out.slice();
            }

            /// The result's Text: inline when it fits a cell, else out of
            /// line in the region.
            pub fn finish(self: *Growing, session: *const Session) Error!V.Text {
                const region = self.region orelse {
                    self.text.len = self.out.len;
                    return self.text;
                };
                const bytes = self.out.slice();
                if (bytes.len <= config.text_bytes) {
                    region.used = self.start;
                    return V.Text.fromValueBytes(bytes);
                }
                if (bytes.len > outOfLineLimit(session)) {
                    region.used = self.start;
                    return error.ProgramLimitExceeded;
                }
                region.used = self.start + bytes.len;
                return V.Text.fromValueBytes(bytes);
            }

            /// A jsonb result of the JSON text written: parsed after the text,
            /// then moved down over it.
            pub fn finishJsonb(self: *Growing, session: *const Session) Error!V.Cell {
                const region = self.region orelse return jsonbCellControlled(self.out.slice(), session.control);
                const len = self.out.len;
                region.used = self.start + len;
                const cell = jsonbCellIn(region.bytes[self.start..][0..len], session) catch |err| {
                    region.used = self.start;
                    return err;
                };
                const bytes = V.outOfLine(&cell) orelse {
                    region.used = self.start;
                    return cell;
                };
                // The document follows the text (to > from): copy forwards.
                const to = region.bytes[self.start..][0..bytes.len];
                for (to, bytes) |*target, byte| target.* = byte;
                region.used = self.start + bytes.len;
                return .{ .jsonb = V.Text.fromValueBytes(to) };
            }
        };

        /// aclitemin (acl.c aclparse): `[grantee]=privileges[/grantor]`,
        /// names as getid reads them; the value is aclitemout's text.
        /// A missing grantor defaults to the bootstrap superuser.
        noinline fn aclitemIn(input: []const u8, session: *const Session) Error!V.Cell {
            const CatalogAcl = @import("catalog_acl.sig");
            const hook = session.sequences orelse return error.UnsupportedStatement;
            const role_oid = hook.role_oid orelse return error.UnsupportedStatement;
            const role_name = hook.catalog_text orelse return error.UnsupportedStatement;
            var at: usize = 0;
            var grantee: [64]u8 = undefined;
            var grantee_len = try aclName(input, &at, &grantee, session);
            if (at >= input.len or input[at] != '=') {
                const word = grantee[0..grantee_len];
                if (!std.mem.eql(u8, word, "group") and !std.mem.eql(u8, word, "user")) {
                    if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("unrecognized key word: \"{s}\"", .{word}).hint("ACL key word must be \"group\" or \"user\".", .{});
                    return error.InvalidTextRepresentation;
                }
                grantee_len = try aclName(input, &at, &grantee, session);
                if (grantee_len == 0) {
                    if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("missing name", .{}).hint("A name must follow the \"group\" or \"user\" key word.", .{});
                    return error.InvalidTextRepresentation;
                }
            }
            while (at < input.len and std.ascii.isWhitespace(input[at])) at += 1;
            if (at >= input.len or input[at] != '=') {
                if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("missing \"=\" sign", .{});
                return error.InvalidTextRepresentation;
            }
            at += 1;
            var privileges: u32 = 0;
            var options: u32 = 0;
            var read: u32 = 0;
            while (at < input.len and (std.ascii.isAlphabetic(input[at]) or input[at] == '*')) : (at += 1) {
                const c = input[at];
                if (c == '*') {
                    options |= read;
                    continue;
                }
                if (c == 'R') {
                    // Old RULE privileges are ignored.
                    read = 0;
                    continue;
                }
                const bit = std.mem.indexOfScalar(u8, CatalogAcl.letters, c) orelse {
                    if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("invalid mode character: must be one of \"{s}\"", .{CatalogAcl.letters});
                    return error.InvalidTextRepresentation;
                };
                read = @as(u32, 1) << @intCast(bit);
                privileges |= read;
            }
            const grantee_name = grantee[0..grantee_len];
            if (grantee_len != 0 and role_oid(hook.ptr, grantee_name) == null) return missingRole(grantee_name, session);
            var grantor: [64]u8 = undefined;
            var grantor_name: []const u8 = undefined;
            if (at < input.len and input[at] == '/') {
                at += 1;
                const grantor_len = try aclName(input, &at, &grantor, session);
                if (grantor_len == 0) {
                    if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("a name must follow the \"/\" sign", .{});
                    return error.InvalidTextRepresentation;
                }
                grantor_name = grantor[0..grantor_len];
                if (role_oid(hook.ptr, grantor_name) == null) return missingRole(grantor_name, session);
            } else {
                const used = (try role_name(hook.ptr, .role_name, 10, 0, 0, &grantor)) orelse return error.UndefinedObject;
                grantor_name = grantor[0..used];
            }
            while (at < input.len and std.ascii.isWhitespace(input[at])) at += 1;
            if (at != input.len) {
                if (session.report) |report| _ = report.begin(error.InvalidTextRepresentation).message("extra garbage at the end of the ACL specification", .{});
                return error.InvalidTextRepresentation;
            }
            var letters: [2 * CatalogAcl.letters.len]u8 = undefined;
            var used: usize = 0;
            for (CatalogAcl.letters, 0..) |letter, bit| {
                const flag = @as(u32, 1) << @intCast(bit);
                if (privileges & flag == 0) continue;
                letters[used] = letter;
                used += 1;
                if (options & flag != 0) {
                    letters[used] = '*';
                    used += 1;
                }
            }
            var out: [256]u8 = undefined;
            return textCell(try CatalogAcl.itemText(&out, grantee_name, letters[0..used], grantor_name));
        }

        /// acl.c getid: blanks, then a name of letters, digits, `_` and
        /// double-quoted runs (`""` is a quote), then blanks.
        fn aclName(input: []const u8, at: *usize, out: *[64]u8, session: *const Session) Error!usize {
            while (at.* < input.len and std.ascii.isWhitespace(input[at.*])) at.* += 1;
            var len: usize = 0;
            var quoted = false;
            while (at.* < input.len) : (at.* += 1) {
                const c = input[at.*];
                if (!(quoted or std.ascii.isAlphanumeric(c) or c == '_' or c == '"')) break;
                if (c == '"') {
                    if (!quoted) {
                        quoted = true;
                        continue;
                    }
                    if (at.* + 1 >= input.len or input[at.* + 1] != '"') {
                        quoted = false;
                        continue;
                    }
                    at.* += 1;
                }
                if (len >= 63) {
                    if (session.report) |report| _ = report.begin(error.InvalidName).message("identifier too long", .{}).detail("Identifier must be less than 64 characters.", .{}).state("42622");
                    return error.InvalidName;
                }
                out[len] = input[at.*];
                len += 1;
            }
            while (at.* < input.len and std.ascii.isWhitespace(input[at.*])) at.* += 1;
            return len;
        }

        noinline fn missingRole(name: []const u8, session: *const Session) Error {
            if (session.report) |report| _ = report.begin(error.UndefinedObject).message("role \"{s}\" does not exist", .{name});
            return error.UndefinedObject;
        }

        /// pg_snapshot_in / txid_snapshot_in: the canonical text
        /// (catalog_ids.canonicalSnapshot), longer ones out of line.
        noinline fn snapshotIn(input: []const u8, session: *const Session) Error!V.Text {
            var buffer: [4096]u8 = undefined;
            const text = catalog_ids.canonicalSnapshot(input, &buffer) catch |err| return if (err == error.TextCapacity) error.ProgramLimitExceeded else err;
            return textIn(text, session);
        }

        /// An array writer whose result may outgrow a cell (value-heap
        /// lane): with a statement value region it writes there and
        /// finishArray keeps a result longer than a cell out of line;
        /// without one it is the inline writer (TextCapacity beyond).
        /// int2vectorin / oidvectorin: whitespace-separated int2 (oid)
        /// values; a one-dimensional array with lower bound 0 marked as a
        /// vector. Each token's error is its element input's (int2in /
        /// oidin) naming the token.
        noinline fn vectorIn(oid: bool, input: []const u8, session: *const Session) Error!V.Cell {
            const element_type: Type = if (oid) .oid else .int2;
            var count: usize = 0;
            var at: usize = 0;
            while (true) {
                while (at < input.len and isVectorSpace(input[at])) at += 1;
                if (at == input.len) break;
                const start = at;
                while (at < input.len and !isVectorSpace(input[at])) at += 1;
                const token = input[start..at];
                // oidvectorin reads the digits (uint32in_subr) and goes on
                // at the first other byte: "01XYZ" is 01 then "XYZ".
                var end = token.len;
                if (oid) {
                    var digits: usize = 0;
                    if (digits < token.len and (token[digits] == '-' or token[digits] == '+')) digits += 1;
                    while (digits < token.len and token[digits] >= '0' and token[digits] <= '9') digits += 1;
                    if (digits > 0 and digits < token.len and token[digits - 1] >= '0' and token[digits - 1] <= '9') end = digits;
                }
                var piece = token[0..end];
                while (true) {
                    _ = parse(element_type, -1, piece, session) catch |err| {
                        if (session.report) |report| switch (err) {
                            error.InvalidTextRepresentation => _ = report.begin(err).message("invalid input syntax for type {s}: \"{s}\"", .{ if (oid) "oid" else "smallint", piece }),
                            error.NumericValueOutOfRange, error.IntegerOverflow => {
                                _ = report.begin(error.NumericValueOutOfRange).message("value \"{s}\" is out of range for type {s}", .{ piece, if (oid) "oid" else "smallint" });
                                return error.NumericValueOutOfRange;
                            },
                            else => {},
                        };
                        return if (err == error.IntegerOverflow) error.NumericValueOutOfRange else err;
                    };
                    count += 1;
                    if (end == token.len) break;
                    const rest = token[end..];
                    piece = rest;
                    end = token.len;
                    _ = parse(element_type, -1, rest, session) catch |err| {
                        if (session.report) |report| if (err == error.InvalidTextRepresentation) {
                            _ = report.begin(err).message("invalid input syntax for type oid: \"{s}\"", .{rest});
                        };
                        return err;
                    };
                    count += 1;
                    break;
                }
            }
            var text: V.Text = .{};
            var layout: array_module.Shape = .{ .element = types.dataTypeOf(element_type) };
            if (count != 0) {
                layout.ndim = 1;
                layout.dims[0] = @intCast(count);
                layout.lbounds[0] = 0;
            }
            var writer = try V.Arrays.Writer.begin(&text, &layout);
            at = 0;
            while (true) {
                while (at < input.len and isVectorSpace(input[at])) at += 1;
                if (at == input.len) break;
                const start = at;
                while (at < input.len and !isVectorSpace(input[at])) at += 1;
                const token = input[start..at];
                var end = token.len;
                if (oid) {
                    var digits: usize = 0;
                    if (digits < token.len and (token[digits] == '-' or token[digits] == '+')) digits += 1;
                    while (digits < token.len and token[digits] >= '0' and token[digits] <= '9') digits += 1;
                    if (digits > 0 and digits < token.len) end = digits;
                }
                try writer.append(&(try parse(element_type, -1, token[0..end], session)));
            }
            try writer.finish(config.text_bytes);
            array_module.markVector(text.bytes[0..text.len], true);
            return .{ .array = text };
        }

        /// An array as an int2vector / oidvector: one dimension without
        /// NULLs, renumbered from 0 ("array is not a valid oidvector").
        pub fn toVector(cell: *const V.Cell, oid: bool, session: *const Session) Error!V.Cell {
            const bytes = cell.array.slice();
            if (array_module.isVector(bytes)) return cell.*;
            const shape = V.Arrays.shape(bytes);
            if (shape.ndim != 1 or shape.has_nulls) {
                if (session.report) |report| _ = report.begin(error.InvalidParameterValue).message("array is not a valid {s}", .{if (oid) "oidvector" else "int2vector"});
                return error.InvalidParameterValue;
            }
            var text: V.Text = .{};
            var layout = shape;
            layout.lbounds[0] = 0;
            var writer = try V.Arrays.Writer.begin(&text, &layout);
            var reader = V.Arrays.Reader.init(bytes);
            var element: V.Cell = undefined;
            while (reader.next(&element)) try writer.append(&element);
            try writer.finish(config.text_bytes);
            array_module.markVector(text.bytes[0..text.len], true);
            return .{ .array = text };
        }

        fn isVectorSpace(byte: u8) bool {

            return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '\x0b' or byte == '\x0c';
        }

        pub fn arrayWriter(out: *V.Text, layout: *const array_module.Shape, session: *const Session) Error!V.Arrays.Writer {

            return V.Arrays.Writer.beginIn(out, layout, spillRegion(session));
        }

        /// Completes an arrayWriter's result into its output Text.
        pub fn finishArray(writer: *V.Arrays.Writer, session: *const Session) Error!void {
            return writer.finish(outOfLineLimit(session));
        }

        /// A record builder whose result may outgrow a cell (value-heap
        /// lane), as arrayWriter.
        pub fn recordBuilder(out: *V.Text, type_oid: u32, session: *const Session) Error!V.Records.Builder {
            var builder = try V.Records.Builder.beginIn(out, type_oid, spillRegion(session));
            builder.stamp = typeStamp(session, type_oid);
            return builder;
        }

        /// The stamp a value of row type `oid` formed now carries.
        pub fn typeStamp(session: *const Session, oid: u32) record_module.Stamp {
            if (oid == types.record_oid) return .{};
            return if (compositeHistory(session, oid)) |history| row_versions.stampOf(history) else originalStamp(oid);
        }

        /// typeStamp for a value formed with a row descriptor that
        /// PostgreSQL looks up once per statement (a function's result type,
        /// json_populate_record's cache): the stamp from before an ALTER of
        /// the type's attributes by the statement itself.
        pub fn statementStamp(session: *const Session, oid: u32) record_module.Stamp {
            if (oid == types.record_oid or compositeHistory(session, oid) == null) return typeStamp(session, oid);
            const former = compositeLayout(session, oid | statement_request) orelse return typeStamp(session, oid);
            return if (former.len == 0) originalStamp(oid) else row_versions.stampOf(former);
        }

        /// A record value as its type is now (docs/SQL_COMPOSITE_VERSIONS.md;
        /// heap_datum_check): its own bytes when it was formed with today's
        /// attributes, else rebuilt into `out` without the dropped ones and
        /// with NULL for the new ones. A value whose attributes were altered
        /// since is 22P07, as composite_type_mismatch says.
        pub fn currentRecord(bytes: []const u8, session: *const Session, out: *V.Text) Error![]const u8 {
            const oid = record_module.typeOid(bytes);
            if (oid == types.record_oid) return bytes;
            const stamp = record_module.stampOf(bytes);
            const now = typeStamp(session, oid);
            // Without a stamp the number of fields tells too.
            if (stamp.eql(now) and now.version != 0) return bytes;
            return olderRecord(bytes, oid, session, out);
        }

        noinline fn olderRecord(bytes: []const u8, oid: u32, session: *const Session, out: *V.Text) Error![]const u8 {
            const layout = compositeLayout(session, oid) orelse return bytes;
            var live: usize = 0;
            var counting: catalog_objects.CompositeFields = .{ .bytes = layout };
            while (counting.next()) |_| live += 1;
            var original: [row_versions.uniform_bytes]u8 = undefined;
            const history = compositeHistory(session, oid) orelse try row_versions.uniform(live, originalStamp(oid).version, &original);
            switch (row_versions.check(history, live, record_module.stampOf(bytes), record_module.fieldCount(bytes))) {
                .current => return bytes,
                .older => {
                    var builder = try recordBuilder(out, oid, session);
                    errdefer builder.discard();
                    try V.Records.rebuild(bytes, history, catalog_objects.CompositeFields{ .bytes = layout }, &builder);
                    try finishRecord(&builder, session);
                    return out.slice();
                },
                .altered => try recordMismatch(session, "row type of datum tuple was altered after the datum's creation"),
                .outdated => try recordMismatch(session, "using outdated tuple descriptor when deforming row type"),
            }
            return bytes;
        }

        /// heap_datum_version_mismatch_error at composite_type_mismatch's
        /// level.
        pub fn recordMismatch(session: *const Session, message: []const u8) Error!void {
            const hint = "See server log for additional details.";
            switch (session.composite_mismatch) {
                .disabled => {},
                .warn => if (session.engine) |hook| {
                    var empty: [0]u8 = undefined;
                    // Flags 1: a WARNING; 2: with the server log's hint.
                    _ = hook.call(hook.ptr, .notice, message, "22P07", 0, 0, 3, &empty) catch {};
                },
                .@"error" => {
                    if (session.report) |report| _ = report.begin(error.TypeMismatch).message("{s}", .{message}).hint("{s}", .{hint}).state("22P07");
                    return error.TypeMismatch;
                },
            }
        }

        /// currentRecord of a record cell, its fields as they are.
        pub fn currentValue(cell: V.Cell, session: *const Session) Error!V.Cell {
            if (cell != .record) return cell;
            // Its type was never altered (compositeHistory reads a mask).
            const oid = record_module.typeOid(cell.record.slice());
            if (oid == types.record_oid or (compositeHistory(session, oid) == null and record_module.stampOf(cell.record.slice()).eql(originalStamp(oid)))) return cell;
            var out: V.Text = .{};
            const bytes = try currentRecord(cell.record.slice(), session, &out);
            return if (bytes.ptr == out.slice().ptr) .{ .record = out } else cell;
        }

        /// currentRecord of a record cell; any other cell as it is. Its
        /// record fields, and an array's records, are made current too, for
        /// consumers that compare or hash them without the catalogue.
        pub fn currentCell(cell: V.Cell, session: *const Session) Error!V.Cell {
            if (cell == .array) {
                const shape = V.Arrays.shape(cell.array.slice());
                if (shape.element != .record) return cell;
                try stack_guard.check();
                var whole: V.Text = .{};
                var writer = try V.Arrays.Writer.beginIn(&whole, &shape, spillRegion(session));
                errdefer writer.discard();
                var items = V.Arrays.Reader.init(cell.array.slice());
                var element: V.Cell = undefined;
                while (items.next(&element)) {
                    writer.hold();
                    const current = try currentCell(element, session);
                    try writer.rejoin();
                    try writer.append(&current);
                }
                try writer.finish(outOfLineLimit(session));
                return .{ .array = whole };
            }
            if (cell != .record) return cell;
            try stack_guard.check();
            var out: V.Text = .{};
            const bytes = try currentRecord(cell.record.slice(), session, &out);
            var reader = V.Records.Reader.init(bytes);
            var item: V.Records.Field = .{};
            var nested = false;
            while (reader.next(&item)) nested = nested or item.cell == .record or (item.cell == .array and types.elementData(item.data_type) == .record);
            if (!nested) return if (bytes.ptr == out.slice().ptr) .{ .record = out } else cell;
            var whole: V.Text = .{};
            var builder = try recordBuilder(&whole, record_module.typeOid(bytes), session);
            errdefer builder.discard();
            reader = V.Records.Reader.init(bytes);
            while (reader.next(&item)) {
                builder.hold();
                const field = try currentCell(item.cell, session);
                try builder.rejoin();
                try builder.append(item.data_type, item.typmod, &field);
            }
            try finishRecord(&builder, session);
            return .{ .record = whole };
        }

        pub fn finishRecord(builder: *V.Records.Builder, session: *const Session) Error!void {
            return builder.finish(outOfLineLimit(session));
        }

        /// bytea_in with the statement value region (value-heap lane).
        fn byteaIn(input: []const u8, session: *const Session) Error!V.Cell {
            var bytes: V.Text = .{};
            if (bytea.parse(input, &bytes.bytes)) |len| {
                bytes.len = len;
                return .{ .bytea = bytes };
            } else |err| if (err != error.TextCapacity) return err;
            if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
            const region = spillRegion(session) orelse return error.TextCapacity;
            const available = region.available();
            const len = bytea.parse(input, available) catch |err| return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
            region.used += len;
            return .{ .bytea = V.Text.fromValueBytes(available[0..len]) };
        }

        /// A cell's text output out of line in the statement value region
        /// (value-heap lane: jsonb, bytea and text longer than a cell).
        fn renderIn(cell: *const V.Cell, verbose: bool, session: *const Session) Error!V.Text {
            const region = spillRegion(session) orelse return error.TextCapacity;
            const rendered = format(cell, verbose, session, region.available()) catch |err|
                return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
            if (rendered.len <= config.text_bytes) return V.Text.fromValueBytes(rendered);
            if (rendered.len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
            region.used += rendered.len;
            return V.Text.fromValueBytes(rendered);
        }

        /// Input function of `ty` (typmod applied).
        fn checkedUnsigned(input: numeric.Numeric) Error!V.Cell {
            var value = input;
            if (value.special != .finite or value.negative) return error.IntegerOverflow;
            if (value.dscale != 0) {
                const exact = try N.round(&value, 0);
                if (numeric.compareValues(&value, &exact) != 0) return error.UnsupportedStatement;
                value = exact;
            }
            if (types.mysqlUnsignedValue(&value) == null) return error.IntegerOverflow;
            return .{ .numeric = value };
        }

        /// MySQL explicit integer casts preserve the 64-bit pattern.
        /// Assignment still uses checkedUnsigned/checkedInteger.
        pub fn mysqlIntegerCast(cell: V.Cell, target: Type) Error!V.Cell {
            const bits: u64 = switch (cell) {
                .null_value => return .null_value,
                .integer => |signed| @bitCast(signed),
                .numeric => |*unsigned| types.mysqlUnsignedValue(unsigned) orelse return error.TypeMismatch,
                else => return error.TypeMismatch,
            };
            if (target == .int8) return .{ .integer = @bitCast(bits) };
            if (target != .mysql_bigint_unsigned) return error.TypeMismatch;
            var value: numeric.Numeric = .{};
            value.setCoef(bits);
            return .{ .numeric = value };
        }

        /// parse() for a table column: a reg type column (typmod its
        /// marker) reads names.
        pub fn parseColumn(ty: Type, typmod: i32, input: []const u8, session: *const Session) Error!V.Cell {
            if (ty == .oid and ast.regKind(typmod) != .none) return .{ .integer = try regInput(session, ast.regKind(typmod), input) };
            return parse(ty, typmod, input, session);
        }

        pub fn parse(ty: Type, typmod: i32, input: []const u8, session: *const Session) Error!V.Cell {
            // A user base type reads its representation (round 4, ddl lane),
            // or goes through its input function when the host has one
            // (base_input; the typmod is the base type's OID).
            if (types.userBaseType(ty)) return parseBase(ty, typmod, input, session);
            const cell: V.Cell = switch (ty) {
                .int2, .int4, .int8 => .{ .integer = blk: {
                    const value = try expr.parseInteger(input, if (ty == .int2) .int4 else ty);
                    if (ty == .int2 and (value < -32768 or value > 32767)) return error.NumericValueOutOfRange;
                    break :blk value;
                } },
                .xid => .{ .integer = try catalog_ids.parseXid(input) },
                .oid => .{ .integer = blk: {
                    const value = expr.parseInteger(input, .int8) catch |err| return if (err == error.IntegerOverflow) error.NumericValueOutOfRange else err;
                    // oidin accepts -2^31..2^32-1, negatives wrap.
                    if (value < -2147483648 or value > 4294967295) return error.NumericValueOutOfRange;
                    break :blk if (value < 0) value + 4294967296 else value;
                } },
                .boolean => .{ .boolean = try expr.parseBoolean(input) },
                .text, .unknown, .json, .refcursor => blk: {
                    if (ty == .json) J.validateJsonControlled(input, session.control) catch |err| return jsonInputFailure(session, err, input, false);
                    break :blk .{ .text = try textIn(input, session) };
                },
                .name => try textCell(clipName(input)),
                .numeric => .{ .numeric = try N.parseIn(input, spillRegion(session)) },
                .mysql_bigint_unsigned => try checkedUnsigned(try N.parse(input)),
                .float4 => .{ .float4 = try float_text.parse(f32, input) },
                .float8 => .{ .float8 = try float_text.parse(f64, input) },
                .date => .{ .date = try dateIn(input, session) },
                .timestamp => .{ .timestamp = try timestampIn(input, false, session) },
                .timestamptz => .{ .timestamptz = try timestampIn(input, true, session) },
                .interval => .{ .interval = try temporal.parseIntervalStyled(input, typmod, session.interval_style) },
                .jsonb => jsonbCellIn(input, session) catch |err| return jsonInputFailure(session, err, input, true),
                .varchar, .bpchar => {
                    try character.validateText(input);
                    // An out-of-line input owns its bytes first (value-heap lane).
                    const owned = if (input.len > config.text_bytes) (try textIn(input, session)).slice() else input;
                    return characterCell(owned, ty, typmod, .implicit, spillRegion(session));
                },
                .uuid => .{ .uuid = try uuid.parse(input) },
                .bytea => try byteaIn(input, session),
                .time, .timetz => try parseTime(ty, input, session),
                .bit, .varbit => .{ .bits = try V.BitString.parse(input) },
                .money => .{ .money = try money.parse(input) },
                .pg_lsn => .{ .pg_lsn = try catalog_ids.parseLsn(input) },
                .xid8 => .{ .xid8 = try catalog_ids.parseXid8(input) },
                .tid => .{ .tid = try catalog_ids.parseTid(input) },
                .int4range, .int8range, .numrange, .daterange, .tsrange, .tstzrange, .ur_int2, .ur_int4, .ur_int8, .ur_numeric, .ur_float4, .ur_float8, .ur_text, .ur_varchar, .ur_bpchar, .ur_name, .ur_oid, .ur_date, .ur_timestamp, .ur_timestamptz, .ur_time, .ur_timetz, .ur_interval, .ur_uuid, .ur_inet, .ur_bit, .ur_varbit, .ur_bytea, .ur_money, .ur_macaddr, .ur_record, .ur_int4array, .ur_recordarray => try RangeText.parse(ty, typmod, input, session),
                .inet, .cidr => .{ .inet = try network.parse(input, ty == .cidr) },
                .macaddr => .{ .macaddr = try network.parseMac(input) },
                .macaddr8 => .{ .macaddr8 = try network.parseMac8(input) },
                .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange, .umr_int2, .umr_int4, .umr_int8, .umr_numeric, .umr_float4, .umr_float8, .umr_text, .umr_varchar, .umr_bpchar, .umr_name, .umr_oid, .umr_date, .umr_timestamp, .umr_timestamptz, .umr_time, .umr_timetz, .umr_interval, .umr_uuid, .umr_inet, .umr_bit, .umr_varbit, .umr_bytea, .umr_money, .umr_macaddr, .umr_record, .umr_int4array, .umr_recordarray => return MultirangeText.parse(ty, typmod, input, session),
                .lseg, .line, .path, .polygon, .circle => blk: {
                    var build: GeoBuild = undefined;
                    build.init(session);
                    switch (ty) {
                        .lseg => try geometry.parseLseg(input, &build.out),
                        .line => try geometry.parseLine(input, &build.out),
                        .path => try geometry.parsePath(input, &build.out),
                        .polygon => try geometry.parsePolygon(input, &build.out),
                        else => try geometry.parseCircle(input, &build.out),
                    }
                    break :blk try build.finish(session);
                },
                .point => .{ .point = try geometric.parsePoint(input) },
                .box => .{ .box = try geometric.parseBox(input) },
                // xml_in: casts and textual input honor the session XML mode.
                .xml => blk: {
                    if (session.xml_document) {
                        if (!xml.validDocument(input)) return xmlInputFailure(session, error.InvalidXmlDocument, input);
                    } else if (!xml.validContent(input)) return xmlInputFailure(session, error.InvalidXmlContent, input);
                    // A document longer than a cell is out of line (value-heap lane).
                    break :blk .{ .xml = try textIn(input, session) };
                },
                // jsonpath_in: the canonical text of the parsed path (B11).
                .pg_snapshot, .txid_snapshot => .{ .text = try snapshotIn(input, session) },
                .jsonpath => blk: {
                    const Paths = jsonpath.Engine(config);
                    var buffer: [config.text_bytes]u8 = undefined;
                    if (Paths.canonical(input, &buffer, session.control)) |printed| break :blk try textCell(printed) else |err| {
                        if (err != error.TextCapacity) return jsonpathFailure(session, err, input);
                    }
                    // A canonical text longer than a cell is printed into
                    // the statement value region and kept there.
                    if (comptime config.text_bytes < @sizeOf(usize)) return error.TextCapacity;
                    const region = spillRegion(session) orelse return error.TextCapacity;
                    const printed = Paths.canonical(input, region.available(), session.control) catch |err|
                        return if (err == error.TextCapacity) error.WorkspaceCapacity else err;
                    if (printed.len > outOfLineLimit(session)) return error.ProgramLimitExceeded;
                    region.used += printed.len;
                    break :blk .{ .text = V.Text.fromValueBytes(printed) };
                },
                .regtype => .{ .regtype = (if (regtypeNameCheck(session, input)) |_| types.regtypeInput(input) else |hard| hard) catch |err| blk: {
                    // A user type name through the catalog hook (composite lane).
                    if (err != error.UndefinedObject) return err;
                    const hook = session.sequences orelse return err;
                    const lookup = hook.type_oid orelse return err;
                    const found = lookup(hook.ptr, input) catch |lookup_err| {
                        if (lookup_err != error.UndefinedObject) return lookup_err;
                        return unknownType(input, session);
                    };
                    break :blk found orelse return unknownType(input, session);
                } },
                .regproc => .{ .regproc = (try routineOid(session, input, true)) orelse return error.UndefinedFunction },
                .aclitem => try aclitemIn(input, session),
                // void_in ignores its input.
                .void => .{ .text = .{} },
                // record_in: a named composite type's fields (the typmod
                // holds its OID); anonymous records have no input (0A000).
                .record => {
                    if (typmod <= 0) return error.UnsupportedStatement;
                    const layout = compositeLayout(session, @intCast(typmod)) orelse return error.UndefinedObject;
                    return parseRecord(input, @intCast(typmod), layout, session);
                },
                .pg_internal_char => .{ .pg_internal_char = parseInternalChar(input) },
                // enum_in: the typmod holds the enum type's OID (domains lane).
                .enum_value => blk: {
                    if (typmod <= 0) return error.UnsupportedStatement;
                    const hook = session.domains orelse return error.UnsupportedStatement;
                    const type_oid: u32 = @intCast(typmod);
                    break :blk .{ .enum_value = .{ .type_oid = type_oid, .key = hook.enum_key(hook.ptr, type_oid, input) catch |err| return enumInputFailure(session, err, type_oid, input) } };
                },
                .tsvector, .tsquery => blk: {
                    var out: TS.Out = .{};
                    if (ty == .tsvector) try TS.vectorIn(input, &out) else try TS.queryIn(input, &out);
                    const text = try textIn(out.slice(), session);
                    break :blk if (ty == .tsvector) V.Cell{ .tsvector = text } else V.Cell{ .tsquery = text };
                },
                .ub_int4, .ub_int8, .ub_text, .ub_bool => unreachable,
                // int2vectorin / oidvectorin: elements separated by spaces.
                _ => if ((typmod == ast.int2vector_typmod or typmod == ast.oidvector_typmod) and ty != comptime types.arrayType(.text).?)
                    return vectorIn(typmod == ast.oidvector_typmod, input, session)
                else if (typmod == ast.int2vector_typmod or typmod == ast.oidvector_typmod)
                    // int2vector[] / oidvector[]: the vectors' text forms.
                    return ArrayText.parse(.text, -1, input, session)
                else
                    // array_in applies the typmod to every element itself.
                    return ArrayText.parse(types.elementType(ty) orelse return error.UndefinedFunction, typmod, input, session),
            };

            return applyTypmodIn(cell, ty, typmod, spillRegion(session));
        }

        /// The session zone's offset (seconds west) on the transaction date,
        /// at local time `us` (a TIMETZ without an explicit zone).
        fn sessionZoneWest(zone: *const temporal.Zone, session: *const Session, us: i64) Error!i32 {
            const now = session.transaction_us orelse session.statement_us orelse 0;
            const today = @divFloor(temporal.toLocal(zone, now), temporal.usecs_per_day);
            return time_of_day.zoneWest(zone, today * temporal.usecs_per_day + us);
        }

        fn parseInternalChar(input: []const u8) u8 {
            if (input.len == 0) return 0;
            if (input.len == 4 and input[0] == '\\') {
                var byte: u8 = 0;
                for (input[1..]) |digit| {
                    if (digit < '0' or digit > '7') return input[0];
                    byte = (byte << 3) | (digit - '0');
                }
                return byte;
            }
            return input[0];
        }

        fn parseTime(ty: Type, input: []const u8, session: *const Session) Error!V.Cell {
            const ctx = decodeContext(session);
            const parsed = switch (datetime_decode.timeIn(input, ty == .timetz, &ctx)) {
                .ok => |value| value,
                .failed => |failure| return temporalFailure(failure, ty, input, session),
            };
            if (ty == .time) return .{ .time = parsed.us };
            return .{ .timetz = .{ .us = parsed.us, .zone = parsed.zone } };
        }

        /// The DateStyle field order, zone and clock of input decoding.
        fn decodeContext(session: *const Session) datetime_decode.Context {
            var now = session.transaction_us orelse session.statement_us;
            if (now == null) if (session.clock) |clock| {
                now = clock();
            };
            return .{ .order = session.date_style.order, .zone = &session.zone, .resolver = session.resolver, .now_us = now };
        }

        /// date_in.
        pub fn dateIn(input: []const u8, session: *const Session) Error!i32 {
            const ctx = decodeContext(session);
            return switch (datetime_decode.dateIn(input, &ctx)) {
                .ok => |value| value,
                .failed => |failure| temporalFailure(failure, .date, input, session),
            };
        }

        /// timestamp_in / timestamptz_in.
        pub fn timestampIn(input: []const u8, with_zone: bool, session: *const Session) Error!i64 {
            const ctx = decodeContext(session);
            return switch (datetime_decode.timestampIn(input, with_zone, &ctx)) {
                .ok => |value| value,
                .failed => |failure| temporalFailure(failure, if (with_zone) .timestamptz else .timestamp, input, session),
            };
        }

        /// DateTimeParseError: the error of a rejected date/time input and,
        /// with a report, its message.
        noinline fn temporalFailure(failure: datetime_decode.InputFailure, ty: Type, input: []const u8, session: *const Session) Error {
            const err: Error = switch (failure) {
                .syntax => error.InvalidDatetimeFormat,
                .field, .field_hint, .range => error.DatetimeFieldOverflow,
                .displacement => error.InvalidTimeZoneDisplacement,
                .zone => error.InvalidParameterValue,
                .clock => error.ClockUnavailable,
            };
            const report = session.report orelse return err;
            switch (failure) {
                // The input functions name their type as time_in and
                // timestamp_in do ("time", "timestamp"), not format_type's.
                .syntax => _ = report.begin(err).message("invalid input syntax for type {s}: \"{s}\"", .{ switch (ty) {
                    .time => "time",
                    .timestamp => "timestamp",
                    else => types.sqlTypeName(types.dataTypeOf(ty)),
                }, input }),
                .field => _ = report.begin(err).message("date/time field value out of range: \"{s}\"", .{input}),
                .field_hint => _ = report.begin(err).message("date/time field value out of range: \"{s}\"", .{input})
                    .hint("Perhaps you need a different \"DateStyle\" setting.", .{}),
                .displacement => _ = report.begin(err).message("time zone displacement out of range: \"{s}\"", .{input}),
                .zone => {
                    var name: [128]u8 = undefined;
                    const ctx = decodeContext(session);
                    _ = report.begin(err).message("time zone \"{s}\" not recognized", .{datetime_decode.rejectedZone(input, &ctx, &name)});
                },
                .range => _ = report.begin(err).message("{s} out of range: \"{s}\"", .{ if (ty == .date) "date" else "timestamp", input }),
                .clock => {},
            }
            return err;
        }

        /// The typmod the bounds of range type `ty` (typmod: the range
        /// type's OID) are read with: their composite type, else none.
        pub fn rangeBoundTypmod(ty: Type, typmod: i32, session: *const Session) i32 {
            return if (types.recordRangeType(ty)) rangeRowType(session, typmod) else -1;
        }

        /// Input of a cast's literal (`'...'::type(n)`): PostgreSQL passes typmod
        /// -1 to the input function and then applies the explicit length
        /// coercion, so VARCHAR/CHAR truncate here instead of raising 22001.
        pub fn parseCast(ty: Type, typmod: i32, input: []const u8, session: *const Session) Error!V.Cell {
            if (types.userBaseType(ty)) return parseBase(ty, typmod, input, session);
            // An enum's typmod is its type (domains lane).
            if (types.enumType(ty) or types.recordRangeType(ty)) return parse(ty, typmod, input, session);
            if (ty == .varchar or ty == .bpchar) {
                try character.validateText(input);
                return characterCell(input, ty, typmod, .explicit, spillRegion(session));
            }
            // interval_in reads a bare number in the typmod's last field.
            return applyTypmodExplicitIn(try parse(ty, if (ty == .interval) typmod else -1, input, session), ty, typmod, spillRegion(session));
        }

        /// A user base value (or an array of them) of base type `typmod`:
        /// the host's input function (DomainHook.base_input) when it has
        /// one for that type, element by element for an array; else the
        /// representation's input.
        noinline fn parseBase(ty: Type, typmod: i32, input: []const u8, session: *const Session) Error!V.Cell {
            const repr = types.userBaseReprType(ty);
            const hook = session.domains orelse return parse(repr, -1, input, session);
            const base_input = hook.base_input orelse return parse(repr, -1, input, session);
            if (typmod <= 0) return parse(repr, -1, input, session);
            const type_oid: u32 = @intCast(typmod);
            if (!types.isArray(ty)) {
                var cell: V.Cell = undefined;
                if (try base_input(hook.ptr, type_oid, input, @ptrCast(&cell))) return cell;
                return parse(repr, -1, input, session);
            }
            // array_in: every element through the element type's input.
            const parsed = try parse(repr, -1, input, session);
            if (parsed != .array) return parsed;
            const bytes = parsed.array.slice();
            const shape = V.Arrays.shape(bytes);
            var out: V.Text = .{};
            var writer = try arrayWriter(&out, &shape, session);
            errdefer writer.discard();
            var reader = V.Arrays.Reader.init(bytes);
            var element: V.Cell = undefined;
            while (reader.next(&element)) {
                if (element == .null_value) {
                    try writer.append(&element);
                    continue;
                }
                var read: V.Cell = undefined;
                if (!try base_input(hook.ptr, type_oid, element.text.slice(), @ptrCast(&read))) {
                    writer.discard();
                    return parsed;
                }
                try writer.append(&read);
            }
            try finishArray(&writer, session);
            return .{ .array = out };
        }

        /// A cast to or from a user base type (round 4, ddl lane): the
        /// binder allows only a user cast's relabeling (WITHOUT FUNCTION)
        /// or I/O conversion. Values of one representation stay as they
        /// are; between an integer and a float representation of one width
        /// the bits are reinterpreted (binary coercion).
        noinline fn castBase(cell: V.Cell, from: Type, to: Type, session: *const Session) Error!V.Cell {
            const source = types.userBaseReprType(from);
            const target = types.userBaseReprType(to);
            if (source == target) return cell;
            switch (cell) {
                .integer => |value| {
                    if (source == .int4 and target == .float4) return .{ .float4 = @bitCast(@as(i32, @truncate(value))) };
                    if (source == .int8 and target == .float8) return .{ .float8 = @bitCast(value) };
                },
                .float4 => |value| if (source == .float4 and target == .int4) return .{ .integer = @as(i32, @bitCast(value)) },
                .float8 => |value| if (source == .float8 and target == .int8) return .{ .integer = @as(i64, @bitCast(value)) },
                else => {},
            }
            return cast(cell, source, target, -1, session);
        }

        /// A CHAR(n)/VARCHAR(n) value of `bytes` coerced to `typmod`.
        fn characterCell(bytes: []const u8, ty: Type, typmod: i32, mode: character.Mode, region: numeric.Region) Error!V.Cell {
            const shape = if (ty == .bpchar) try character.bpchar(bytes, typmod, mode) else try character.varchar(bytes, typmod, mode);
            // An out-of-line value that fits as it is stays out of line (value-heap lane).
            if (bytes.len > config.text_bytes and shape.pad == 0 and shape.keep == bytes.len) {
                const text = V.Text.fromValueBytes(bytes);
                return if (ty == .bpchar) .{ .bpchar = text } else .{ .text = text };
            }
            if (shape.pad > config.text_bytes or shape.keep > config.text_bytes - shape.pad) {
                // A padded value longer than a cell (char(4096)) is built
                // out of line in the statement's value region.
                const values = region orelse return error.TextCapacity;
                const total = shape.keep + shape.pad;
                const area = values.available();
                if (total > area.len) return error.TextCapacity;
                @memcpy(area[0..shape.keep], bytes[0..shape.keep]);
                @memset(area[shape.keep..total], ' ');
                values.used += total;
                const long = V.Text.fromValueBytes(area[0..total]);
                return if (ty == .bpchar) .{ .bpchar = long } else .{ .text = long };
            }
            var text: V.Text = .{ .len = shape.keep + shape.pad };
            @memcpy(text.bytes[0..shape.keep], bytes[0..shape.keep]);
            @memset(text.bytes[shape.keep..text.len], ' ');
            return if (ty == .bpchar) .{ .bpchar = text } else .{ .text = text };
        }

        /// Length coercion of the explicit-cast kind (truncation, padding).
        pub fn applyTypmodExplicit(cell: V.Cell, ty: Type, typmod: i32) Error!V.Cell {
            return applyTypmodExplicitIn(cell, ty, typmod, null);
        }

        /// applyTypmodExplicit with long numerics in `region`.
        pub fn applyTypmodExplicitIn(cell: V.Cell, ty: Type, typmod: i32, region: numeric.Region) Error!V.Cell {
            if (typmod < 0 or cell == .null_value or types.enumType(ty) or types.userRangeType(ty)) return cell;
            if (cell == .array) return ArrayText.applyTypmod(cell.array.slice(), types.elementType(ty) orelse return cell, typmod, true);
            return switch (ty) {
                .varchar => switch (cell) {
                    .text => |*value| characterCell(value.slice(), .varchar, typmod, .explicit, region),
                    else => cell,
                },
                .bpchar => switch (cell) {
                    .bpchar => |*value| characterCell(value.slice(), .bpchar, typmod, .explicit, region),
                    else => cell,
                },
                .bit, .varbit => switch (cell) {
                    .bits => |*value| .{ .bits = try value.resized(try bit_string.coercedLength(value.len, typmod, ty == .bit, .explicit)) },
                    else => cell,
                },
                else => applyTypmodIn(cell, ty, typmod, region),
            };
        }

        /// Length coercion: NUMERIC(p,s) and TIMESTAMP[TZ](p).
        pub fn applyTypmod(cell: V.Cell, ty: Type, typmod: i32) Error!V.Cell {
            return applyTypmodIn(cell, ty, typmod, null);
        }

        /// applyTypmod with long numerics in `region` (the statement value
        /// region: Io.spillRegion).
        pub fn applyTypmodIn(cell: V.Cell, ty: Type, typmod: i32, region: numeric.Region) Error!V.Cell {
            if (typmod < 0 or cell == .null_value or types.enumType(ty) or types.userRangeType(ty)) return cell;
            if (cell == .array) return ArrayText.applyTypmod(cell.array.slice(), types.elementType(ty) orelse return cell, typmod, false);
            return switch (ty) {
                .numeric => .{ .numeric = try N.applyTypmodIn(&cell.numeric, typmod, region) },
                .timestamp => .{ .timestamp = temporal.roundTimestamp(cell.timestamp, typmod) },
                .timestamptz => .{ .timestamptz = temporal.roundTimestamp(cell.timestamptz, typmod) },
                // INTERVAL fields / precision (AdjustIntervalForTypmod).
                .interval => switch (cell) {
                    .interval => |value| .{ .interval = try temporal.adjustInterval(value, typmod) },
                    else => cell,
                },
                .varchar => switch (cell) {
                    .text => |*value| try characterCell(value.slice(), .varchar, typmod, .implicit, region),
                    else => cell,
                },
                .bpchar => switch (cell) {
                    .bpchar => |*value| try characterCell(value.slice(), .bpchar, typmod, .implicit, region),
                    else => cell,
                },
                .time => switch (cell) {
                    .time => |value| .{ .time = time_of_day.round(value, typmod) },
                    else => cell,
                },
                .timetz => switch (cell) {
                    .timetz => |value| .{ .timetz = .{ .us = time_of_day.round(value.us, typmod), .zone = value.zone } },
                    else => cell,
                },
                .bit, .varbit => switch (cell) {
                    .bits => |*value| blk: {
                        _ = try bit_string.coercedLength(value.len, typmod, ty == .bit, .implicit);
                        break :blk cell;
                    },
                    else => cell,
                },
                else => cell,
            };
        }

        fn floatToNumeric(value: f64, significant: usize) Error!numeric.Numeric {
            if (value != value) return numeric.nan();
            if (float_text.isInf(value)) return .{ .special = if (value < 0) .ninf else .pinf };
            if (value == 0) return .{};
            var buffer: [64]u8 = undefined;
            const text = float_text.roundedText(f64, value, significant, &buffer);
            // %g: drop trailing fraction zeros before numeric_in.
            var mantissa_end: usize = 0;
            while (mantissa_end < text.len and text[mantissa_end] != 'e') mantissa_end += 1;
            var trimmed = mantissa_end;
            var has_point = false;
            for (text[0..mantissa_end]) |c| if (c == '.') {
                has_point = true;
            };
            if (has_point) {
                while (trimmed > 0 and text[trimmed - 1] == '0') trimmed -= 1;
                if (trimmed > 0 and text[trimmed - 1] == '.') trimmed -= 1;
            }
            var joined: [64]u8 = undefined;
            @memcpy(joined[0..trimmed], text[0..trimmed]);
            @memcpy(joined[trimmed..][0 .. text.len - mantissa_end], text[mantissa_end..]);
            return N.parse(joined[0 .. trimmed + text.len - mantissa_end]);
        }

        fn numericToFloat(comptime T: type, value: *const numeric.Numeric) Error!T {
            switch (value.special) {
                .nan => return float_text.nan(T),
                .pinf => return float_text.inf(T),
                .ninf => return -float_text.inf(T),
                .finite => {},
            }
            var buffer: [N.float_text_bytes]u8 = undefined;
            return float_text.parse(T, N.floatText(value, &buffer));
        }

        fn checkedInteger(value: i64, ty: Type) Error!i64 {
            const range = integerRange(ty);
            if (value < range.low or value > range.high) return if (ty == .int4 or ty == .int8) error.IntegerOverflow else error.NumericValueOutOfRange;
            return value;
        }

        /// A json (text) operand a function or operator parses with
        /// de-escaping (pg_parse_json with need_escapes): the error json_in
        /// would report for it, with escapes checked.
        pub fn jsonOperandFailure(session: *const Session, err: Error, input: []const u8) Error {
            return jsonInputFailure(session, err, input, true);
        }

        /// A document past Config.json_depth: check_stack_depth's error when
        /// PostgreSQL's parser cannot nest that deep under max_stack_depth
        /// either (a level takes two frames there, 64 bytes at the least),
        /// else the engine's own limit.
        noinline fn jsonTooDeep(session: *const Session, err: Error, input: []const u8) Error {
            const report = session.report orelse return err;
            // A detached read has no engine hook: past the setting's default
            // and minimum (100kB), described with its value by the reader.
            const hook = session.engine orelse return if (json_errors.deepest(input) * 64 > 100 * 1024) error.StackDepthExceeded else err;
            var out: [config.text_bytes]u8 = undefined;
            const reply = hook.call(hook.ptr, .current_setting, "max_stack_depth", "", 0, 0, 1, &out) catch return err;
            if (reply.null_value) return err;
            var digits: usize = 0;
            while (digits < reply.len and types.digit(out[digits])) digits += 1;
            const amount = std.fmt.parseInt(usize, out[0..digits], 10) catch return err;
            const unit = std.mem.trim(u8, out[digits..reply.len], " ");
            const scale: usize = if (std.mem.eql(u8, unit, "GB")) 1024 * 1024 else if (std.mem.eql(u8, unit, "MB")) 1024 else 1;
            const kib = amount *| scale;
            if (json_errors.deepest(input) * 64 <= kib *| 1024) return err;
            _ = report.begin(error.StackDepthExceeded).message("stack depth limit exceeded", .{})
                .hint("Increase the configuration parameter \"max_stack_depth\" (currently {d}kB), after ensuring the platform's stack depth limit is adequate.", .{kib});
            return error.StackDepthExceeded;
        }

        /// json_in / jsonb_in's 22P02 (json_errsave_error): one message
        /// for both types, with the lexer's detail where it is known.
        noinline fn jsonInputFailure(session: *const Session, err: Error, input: []const u8, escapes: bool) Error {
            if (err == error.StatementTooComplex) return jsonTooDeep(session, err, input);
            if (err != error.InvalidTextRepresentation and err != error.UntranslatableCharacter) return err;
            const report = session.report orelse return err;
            // PostgreSQL's lexer and parser decisions: DETAIL and CONTEXT.
            if (json_errors.describe(report, err, input, escapes)) return err;
            if (err != error.InvalidTextRepresentation) return err;
            _ = report.begin(err).message("invalid input syntax for type json", .{});
            if (J.endedUnexpectedly(input)) report.print(.detail, "The input string ended unexpectedly.", .{});
            return err;
        }

        /// xml_in's 2200N / 2200M: `invalid XML content` / `invalid XML
        /// document`, or xml_parse's declaration failure when the text
        /// after a malformed `<?xml ...?>` declaration is itself valid.
        noinline fn xmlInputFailure(session: *const Session, err: Error, input: []const u8) Error {
            const report = session.report orelse return err;
            const what = if (err == error.InvalidXmlDocument) "document" else "content";
            var at: usize = 0;
            while (at < input.len and (input[at] == ' ' or input[at] == '\t' or input[at] == '\n' or input[at] == '\r')) at += 1;
            const rest = input[at..];
            if (rest.len > 6 and std.mem.startsWith(u8, rest, "<?xml") and (rest[5] == ' ' or rest[5] == '\t' or rest[5] == '\n' or rest[5] == '\r')) {
                if (std.mem.indexOf(u8, rest, "?>")) |end| {
                    const body = rest[end + 2 ..];
                    const valid = if (err == error.InvalidXmlDocument) xml.validDocument(body) else xml.validContent(body);
                    if (valid) {
                        _ = report.begin(err).message("invalid XML {s}: invalid XML declaration", .{what});
                        return err;
                    }
                }
            }
            // xml_errorHandler's DETAIL: libxml2's errors with their context.
            var detail: [1024]u8 = undefined;
            const described = xml.describeFailure(input, err == error.InvalidXmlDocument, false, &detail);
            const builder = report.begin(err).message("invalid XML {s}", .{what});
            if (described.len != 0) _ = builder.detail("{s}", .{described});
            return err;
        }

        /// enum_in's 22P02: `invalid input value for enum T: "x"` (T as
        /// format_type prints it).
        noinline fn enumInputFailure(session: *const Session, err: Error, type_oid: u32, input: []const u8) Error {
            if (err != error.InvalidTextRepresentation) return err;
            const report = session.report orelse return err;
            var buffer: [160]u8 = undefined;
            var name: []const u8 = "";
            if (session.sequences) |hook| if (hook.type_name) |lookup| {
                if (lookup(hook.ptr, type_oid, &buffer) catch null) |length| name = buffer[0..length];
            };
            if (name.len == 0) return err;
            _ = report.begin(err).message("invalid input value for enum {s}: \"{s}\"", .{ name, input });
            return err;
        }

        noinline fn infiniteTimeFailure(session: *const Session, subtract: bool) Error {
            const report = session.report orelse return error.DatetimeFieldOverflow;
            _ = report.begin(error.DatetimeFieldOverflow).message("{s}", .{if (subtract) "cannot subtract infinite interval from time" else "cannot add infinite interval to time"});
            return error.DatetimeFieldOverflow;
        }

        /// float_overflow_error / float_underflow_error (22003).
        pub noinline fn floatRangeFailure(session: *const Session, underflow: bool) Error {
            const report = session.report orelse return error.NumericValueOutOfRange;
            _ = report.begin(error.NumericValueOutOfRange).message("value out of range: {s}", .{if (underflow) "underflow" else "overflow"});
            return error.NumericValueOutOfRange;
        }

        /// A float operator's range error: overflow when the raw result is
        /// infinite, underflow when it is zero (division by zero is kept).
        noinline fn floatOpFailure(session: *const Session, err: Error, raw: anytype) Error {
            if (err != error.NumericValueOutOfRange) return err;
            return floatRangeFailure(session, !float_text.isInf(raw));
        }

        /// int84 / int42 ...: `smallint out of range` and its kin for the
        /// client (messages lane; off the cast's own frame).
        pub noinline fn integerRangeFailure(session: *const Session, err: Error, to: Type) Error {
            const report = session.report orelse return err;
            const text = switch (to) {
                .int2 => "smallint out of range",
                .int4 => "integer out of range",
                .int8 => "bigint out of range",
                // int8 -> oid (oid(int8)): oidin's range message.
                .oid => "OID out of range",
                else => return err,
            };
            _ = report.begin(err).message("{s}", .{text});
            return err;
        }

        /// A cast to an enum (domains lane), out of cast's frame: enum_in of
        /// a string's text; between enums only the same type (42846).
        noinline fn castEnum(cell: *const V.Cell, typmod: i32, session: *const Session) Error!V.Cell {
            switch (cell.*) {
                .enum_value => |label| {
                    if (typmod > 0 and label.type_oid != typmod) return error.CannotCoerce;
                    return cell.*;
                },
                .text => |*value| return parse(.enum_value, typmod, value.slice(), session),
                .bpchar => |*value| return parse(.enum_value, typmod, character.trimmed(value.slice()), session),
                else => return error.CannotCoerce,
            }
        }

        /// Explicit, assignment or implicit cast of a value of type `from`.
        /// jsonpath_in's errors (jsonpath_scan.l jsonpath_yyerror, the
        /// grammar's and flattenJsonPathParseItem's).
        noinline fn jsonpathFailure(session: *const Session, err: Error, input: []const u8) Error {
            const report = session.report orelse return err;
            if (err == error.InvalidRegularExpression) {
                if (jsonpath.Engine(config).regexReason(input)) |reason|
                    _ = report.begin(err).message("invalid regular expression: {s}", .{reason.text()});
                return err;
            }
            if (err != error.Syntax and err != error.UnsupportedStatement and err != error.UntranslatableCharacter) return err;
            const failure = jsonpath.Engine(config).diagnose(input);
            if (err == error.UntranslatableCharacter and failure.message != .unsupported_unicode) return err;
            const what: []const u8 = switch (failure.message) {
                .unsupported_unicode => {
                    _ = report.begin(err).message("unsupported Unicode escape sequence", .{}).detail("\\u0000 cannot be converted to text.", .{});
                    return err;
                },
                .surrogate_high, .surrogate_low => {
                    _ = report.begin(err).message("invalid input syntax for type jsonpath", .{}).detail("Unicode {s} surrogate must {s} a high surrogate.", .{ if (failure.message == .surrogate_high) "high" else "low", if (failure.message == .surrogate_high) "not follow" else "follow" });
                    return err;
                },
                .last_outside => {
                    _ = report.begin(err).message("LAST is allowed only in array subscripts", .{});
                    return err;
                },
                .current_at_root => {
                    _ = report.begin(err).message("@ is not allowed in root expressions", .{});
                    return err;
                },
                .flag => {
                    _ = report.begin(err).message("invalid input syntax for type jsonpath", .{}).detail("Unrecognized flag character \"{c}\" in LIKE_REGEX predicate.", .{failure.flag});
                    return err;
                },
                .xquery_flag => {
                    _ = report.begin(err).message("XQuery \"x\" flag (expanded regular expressions) is not implemented", .{});
                    return err;
                },
                .empty => {
                    _ = report.begin(err).message("invalid input syntax for type jsonpath: \"{s}\"", .{input});
                    return err;
                },
                .syntax => "syntax error",
                .trailing_junk => "trailing junk after numeric literal",
                .invalid_numeric => "invalid numeric literal",
                .unterminated_string => "unterminated quoted string",
                .unexpected_backslash => "unexpected end after backslash",
                .invalid_unicode => "invalid Unicode escape sequence",
                .invalid_hex => "invalid hexadecimal character sequence",
                .unexpected_comment_end => "unexpected end of comment",
            };
            if (failure.at_end) {
                _ = report.begin(err).message("{s} at end of jsonpath input", .{what});
            } else _ = report.begin(err).message("{s} at or near \"{s}\" of jsonpath input", .{ what, input[failure.start..failure.end] });
            return err;
        }

        /// The jsonb -> scalar casts (jsonb.c jsonb_bool, jsonb_numeric,
        /// jsonb_int2 ...): their target type's name.
        fn jsonbScalarTarget(to: Type) ?[]const u8 {
            return switch (to) {
                .boolean => "boolean",
                .numeric => "numeric",
                .int2 => "smallint",
                .int4 => "integer",
                .int8 => "bigint",
                .float4 => "real",
                .float8 => "double precision",
                else => null,
            };
        }

        /// A jsonb null is NULL; a boolean or number of the right kind
        /// converts (numbers through numeric); others are 22023
        /// (cannotCastJsonbValue).
        noinline fn jsonbScalar(bytes: []const u8, to: Type, name: []const u8, typmod: i32, session: *const Session) Error!V.Cell {
            const tag: jsonb.Tag = @enumFromInt(bytes[0]);
            switch (tag) {
                .null_value => return .null_value,
                .true_value, .false_value => if (to == .boolean) return .{ .boolean = tag == .true_value },
                .number => if (to != .boolean) {
                    var number = jsonb.numberAt(bytes, 0);
                    // Its limbs lie in the document: the result keeps its own.
                    if (number.long) {
                        const region = spillRegion(session) orelse return error.NumericCapacity;
                        number = number.relocated(try region.copy(number.longBytes()));
                    }
                    return cast(.{ .numeric = number }, .numeric, to, typmod, session);
                },
                else => {},
            }
            const kind = switch (tag) {
                .string => "string",
                .number => "numeric",
                .true_value, .false_value => "boolean",
                .array => "array",
                .object => "object",
                .null_value => "null",
            };
            if (session.report) |report| _ = report.begin(error.InvalidParameterValue).message("cannot cast jsonb {s} to type {s}", .{ kind, name });
            return error.InvalidParameterValue;
        }

        pub fn cast(cell: V.Cell, from: Type, to: Type, typmod: i32, session: *const Session) Error!V.Cell {
            if (cell == .null_value) return .null_value;
            if (from == to and typmod < 0) return cell;
            if (types.userBaseType(from) or types.userBaseType(to)) {
                // A string to a user base type: its input function (CoerceViaIO).
                if (!types.userBaseType(from) and stringType(from) and cell == .text) return parseBase(to, typmod, cell.text.slice(), session);
                return castBase(cell, from, to, session);
            }
            if (cell == .pg_internal_char) {
                if (to == .int4) return .{ .integer = @as(i8, @bitCast(cell.pg_internal_char)) };
                if (to == .bpchar) return characterCell(&.{cell.pg_internal_char}, .bpchar, typmod, .explicit, null);
                if (!characterType(to)) return error.CannotCoerce;
                var buffer: [4]u8 = undefined;
                return cast(try textCell(try format(&cell, true, session, &buffer)), .text, to, typmod, session);
            }
            if (cell == .bytea and (to == .int2 or to == .int4 or to == .int8)) return byteaInteger(cell.bytea.slice(), to, session);
            if (to == .bytea and cell == .integer and (from == .int2 or from == .int4 or from == .int8)) {
                // int2send / int4send / int8send: big-endian, two's complement.
                const width: usize = if (from == .int2) 2 else if (from == .int4) 4 else 8;
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, @bitCast(cell.integer), .big);
                var text: V.Text = .{};
                try appendBytes(&text, bytes[8 - width ..]);
                return .{ .bytea = text };
            }
            if (cell == .xml and to != .xml) {
                // xml -> text is binary coercible: the stored text (a wide
                // SQL/XML result keeps pointing at its bytes).
                if (!characterType(to)) return error.CannotCoerce;
                if (cell.xml.indirect()) return cast(.{ .text = cell.xml }, .text, to, typmod, session);
                return cast(try textCell(cell.xml.slice()), .text, to, typmod, session);
            }
            if (cell == .jsonb and from == .jsonb) if (jsonbScalarTarget(to)) |name| return jsonbScalar(cell.jsonb.slice(), to, name, typmod, session);
            if ((cell == .regtype and to != .regtype) or (cell == .regproc and to != .regproc)) {
                const oid = if (cell == .regtype) cell.regtype else cell.regproc;
                if (to == .oid or to == .int8) return .{ .integer = oid };
                if (to == .int4) return .{ .integer = @as(i32, @bitCast(oid)) };
                if (!characterType(to)) return error.CannotCoerce;
                var buffer: [format_bytes]u8 = undefined;
                return cast(try textCell(try format(&cell, true, session, &buffer)), .text, to, typmod, session);
            }
            if ((to == .regtype or to == .regproc) and cell == .integer) {
                // int8 -> OID aliases checks the range; int4 wraps.
                const value = cell.integer;
                const oid: u32 = if (from == .int4 or from == .int2)
                    @bitCast(@as(i32, @intCast(value)))
                else if (value >= 0 and value <= 4294967295)
                    @intCast(value)
                else
                    return error.NumericValueOutOfRange;
                return if (to == .regtype) .{ .regtype = oid } else .{ .regproc = oid };
            }
            if ((to == .regtype or to == .regproc) and cell == .text) return parse(to, -1, cell.text.slice(), session);
            if (to == .aclitem and cell == .text) return aclitemIn(cell.text.slice(), session);
            if (cell == .array and types.isArray(to)) {
                // record[] (records lane): elements convert to the composite
                // type the typmod names (castRecord).
                if (types.recordArray(to)) {
                    if (!types.recordArray(from)) return error.CannotCoerce;
                    if (typmod <= 0) return cell;
                    return ArrayText.cast(cell.array.slice(), .record, .record, typmod, session);
                }
                if (from == to) return applyTypmodExplicitIn(cell, to, typmod, spillRegion(session));
                return ArrayText.cast(cell.array.slice(), types.elementType(from) orelse return error.CannotCoerce, types.elementType(to).?, typmod, session);
            }
            // Records and enums (user types) share one call, so cast's frame
            // (on deep wide-cell chains) holds one result slot for both.
            if (cell == .record or to == .record or to == .enum_value) return castRecord(cell, to, typmod, session);
            if (cell == .bpchar and to != .bpchar) {
                // text(bpchar) drops trailing spaces for the string types;
                // other targets read bpcharout's padded text (I/O conversion).
                const bytes = cell.bpchar.slice();
                const text = try textCell(if (characterType(to)) character.trimmed(bytes) else bytes);
                return cast(text, .text, to, typmod, session);
            }
            const out: V.Cell = switch (to) {
                .aclitem => return error.UnsupportedStatement,
                // void_in ignores its input (I/O conversion from a string).
                .void => V.Cell{ .text = .{} },
                .record, .enum_value, .ub_int4, .ub_int8, .ub_text, .ub_bool => unreachable,
                .pg_internal_char => switch (cell) {
                    .integer => |value| blk: {
                        if (value < -128 or value > 127) return error.NumericValueOutOfRange;
                        break :blk .{ .pg_internal_char = @bitCast(@as(i8, @intCast(value))) };
                    },
                    .text => |*value| .{ .pg_internal_char = parseInternalChar(value.slice()) },
                    .bpchar => |*value| .{ .pg_internal_char = parseInternalChar(value.slice()) },
                    else => return error.CannotCoerce,
                },
                .int2, .int4, .int8 => switch (cell) {
                    .integer => |value| blk: {
                        if (from == .oid and to == .int4) break :blk V.Cell{ .integer = if (value > 2147483647) value - 4294967296 else value };
                        break :blk V.Cell{ .integer = checkedInteger(value, to) catch |err| return integerRangeFailure(session, err, to) };
                    },
                    .boolean => |value| V.Cell{ .integer = @intFromBool(value) },
                    .numeric => |*value| blk: {
                        // numeric_int2/4/8: NaN and infinities are 0A000.
                        if (value.special != .finite) return specialIntegerFailure(session, value.special == .nan, to);
                        const range = integerRange(to);
                        break :blk V.Cell{ .integer = N.toInt(value, range.low, range.high) catch |err| return integerRangeFailure(session, if (err == error.NumericValueOutOfRange and to != .int2) error.IntegerOverflow else err, to) };
                    },
                    .float4 => |value| blk: {
                        const range = integerRange(to);
                        break :blk V.Cell{ .integer = float_text.toInt(value, range.low, range.high) catch return integerRangeFailure(session, if (to == .int2) error.NumericValueOutOfRange else error.IntegerOverflow, to) };
                    },
                    .float8 => |value| blk: {
                        const range = integerRange(to);
                        break :blk V.Cell{ .integer = float_text.toInt(value, range.low, range.high) catch return integerRangeFailure(session, if (to == .int2) error.NumericValueOutOfRange else error.IntegerOverflow, to) };
                    },
                    .text => |*value| parse(to, -1, value.slice(), session) catch |err| return fieldInputFailure(session, err, to, value.slice()),
                    // bittoint4 / bittoint8.
                    .bits => |*value| V.Cell{ .integer = try value.toInteger(if (to == .int4) 32 else 64) },
                    else => return error.CannotCoerce,
                },
                .oid, .xid => switch (cell) {
                    .xid8 => |value| V.Cell{ .integer = @as(u32, @truncate(value)) },
                    .integer => |value| V.Cell{ .integer = if (from == .int4 and value < 0) value + 4294967296 else checkedInteger(value, .oid) catch |err| return integerRangeFailure(session, err, to) },
.text => |*value| parse(.oid, -1, value.slice(), session) catch |err| return fieldInputFailure(session, err, to, value.slice()),
                    else => return error.CannotCoerce,
                },
                .boolean => switch (cell) {
                    .integer => |value| V.Cell{ .boolean = value != 0 },
                    .boolean => cell,
                    .text => |*value| parse(.boolean, -1, value.slice(), session) catch |err| return fieldInputFailure(session, err, .boolean, value.slice()),
                    else => return error.CannotCoerce,
                },
                .mysql_bigint_unsigned => switch (cell) {
                    .integer => |value| try checkedUnsigned(N.fromInt(value)),
                    .numeric => |value| try checkedUnsigned(value),
                    .text => |*value| try parse(.mysql_bigint_unsigned, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .numeric => switch (cell) {
                    .integer => |value| V.Cell{ .numeric = N.fromInt(value) },
                    .numeric => cell,
                    .float4 => |value| V.Cell{ .numeric = try floatToNumeric(value, 6) },
                    .float8 => |value| V.Cell{ .numeric = try floatToNumeric(value, 15) },
                    .text => |*value| try parse(.numeric, -1, value.slice(), session),
                    // cash_numeric: the amount with scale 2.
                    .money => |value| blk: {
                        var digits: [32]u8 = undefined;
                        break :blk V.Cell{ .numeric = try N.parse(money.decimal(value, &digits)) };
                    },
                    else => return error.CannotCoerce,
                },
                .float4 => switch (cell) {
                    .integer => |value| V.Cell{ .float4 = @floatFromInt(value) },
                    .numeric => |*value| V.Cell{ .float4 = try numericToFloat(f32, value) },
                    .float4 => cell,
                    .float8 => |value| blk: {
                        const narrowed: f32 = @floatCast(value);
                        if (float_text.isInf(narrowed) and !float_text.isInf(value)) return floatRangeFailure(session, false);
                        if (narrowed == 0 and value != 0) return floatRangeFailure(session, true);
                        break :blk V.Cell{ .float4 = narrowed };
                    },
                    .text => |*value| try parse(.float4, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .float8 => switch (cell) {
                    .integer => |value| V.Cell{ .float8 = @floatFromInt(value) },
                    .numeric => |*value| V.Cell{ .float8 = try numericToFloat(f64, value) },
                    .float4 => |value| V.Cell{ .float8 = value },
                    .float8 => cell,
                    .text => |*value| try parse(.float8, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .text, .name => blk: {
                    if (V.largeBytes(&cell) != null or aclArray(&cell)) {
                        const text = try toText(&cell, true, session);
                        break :blk if (to == .name) try textCell(clipName(text.text.slice())) else text;
                    }
                    if (cell == .text) {
                        const bytes = cell.text.slice();
                        break :blk try textCell(if (to == .name) clipName(bytes) else bytes);
                    }
                    // toText keeps a text longer than a cell holds inline
                    // (a jsonb document, a long array) out of line.
                    const text = try toText(&cell, true, session);
                    break :blk if (to == .name) try textCell(clipName(text.text.slice())) else text;
                },
                .json => switch (cell) {
                    .text => |*value| blk: {
                        // json_in's 22P02 with its DETAIL and CONTEXT.
                        if (from != .json) J.validateJsonControlled(value.slice(), session.control) catch |err| return jsonInputFailure(session, err, value.slice(), false);
                        break :blk cell;
                    },
                    .jsonb => blk: {
                        if (V.outOfLine(&cell) != null) break :blk V.Cell{ .text = try renderIn(&cell, true, session) };
                        break :blk try toText(&cell, true, session);
                    },
                    else => return error.CannotCoerce,
                },
                .jsonb => switch (cell) {
                    .text => |*value| jsonbCellIn(value.slice(), session) catch |err| return jsonInputFailure(session, err, value.slice(), true),
                    .jsonb => cell,
                    else => return error.CannotCoerce,
                },
                .date => switch (cell) {
                    .date => cell,
                    .timestamp => |value| V.Cell{ .date = temporal.timestampToDate(value) },
                    .timestamptz => |value| V.Cell{ .date = temporal.timestampToDate(if (temporal.finiteTimestamp(value)) temporal.toLocal(&session.zone, value) else value) },
                    .text => |*value| try parse(.date, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .timestamp => switch (cell) {
                    .date => |value| V.Cell{ .timestamp = temporal.dateToTimestamp(value) catch |err| return dateOverflow(err, value, typmod, false) },
                    .timestamp => cell,
                    .timestamptz => |value| V.Cell{ .timestamp = if (temporal.finiteTimestamp(value)) temporal.toLocal(&session.zone, value) else value },
                    .text => |*value| try parse(.timestamp, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .timestamptz => switch (cell) {
                    .date => |value| blk: {
                        const local = temporal.dateToTimestamp(value) catch |err| return dateOverflow(err, value, typmod, true);
                        if (!temporal.finiteTimestamp(local)) break :blk V.Cell{ .timestamptz = local };
                        // date2timestamptz: the UTC instant must be in range too.
                        const utc = try temporal.toUtc(&session.zone, local);
                        if (!temporal.validTimestamp(utc)) return dateOverflow(error.DatetimeFieldOverflow, value, typmod, true);
                        break :blk V.Cell{ .timestamptz = utc };
                    },
                    .timestamp => |value| V.Cell{ .timestamptz = if (temporal.finiteTimestamp(value)) try temporal.toUtc(&session.zone, value) else value },
                    .timestamptz => cell,
                    .text => |*value| try parse(.timestamptz, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .interval => switch (cell) {
                    .interval => cell,
                    .text => |*value| try parse(.interval, -1, value.slice(), session),
                    .time => |value| V.Cell{ .interval = .{ .us = value } },
                    else => return error.CannotCoerce,
                },
                .unknown => cell,
                .varchar => switch (cell) {
                    .text => cell,
                    else => try toText(&cell, true, session),
                },
                .bpchar => switch (cell) {
                    .text => |value| V.Cell{ .bpchar = value },
                    .bpchar => cell,
                    else => .{ .bpchar = (try toText(&cell, true, session)).text },
                },
                .uuid => switch (cell) {
                    .uuid => cell,
                    .text => |*value| try parse(.uuid, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .bytea => switch (cell) {
                    .bytea => cell,
                    .text => |*value| try parse(.bytea, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .time => switch (cell) {
                    .time => cell,
                    .timetz => |value| V.Cell{ .time = value.us },
                    // timestamp_time / timestamptz_time: infinity is NULL.
                    .timestamp => |value| if (temporal.finiteTimestamp(value)) V.Cell{ .time = time_of_day.ofTimestamp(value) } else @as(V.Cell, .null_value),
                    .timestamptz => |value| if (temporal.finiteTimestamp(value)) V.Cell{ .time = time_of_day.ofTimestamp(temporal.toLocal(&session.zone, value)) } else @as(V.Cell, .null_value),
                    // interval_time: "cannot convert infinite interval to time".
                    .interval => |value| if (temporal.finiteInterval(value)) V.Cell{ .time = time_of_day.fromInterval(value) } else {
                        if (session.report) |report| _ = report.begin(error.DatetimeFieldOverflow).message("cannot convert infinite interval to time", .{});
                        return error.DatetimeFieldOverflow;
                    },
                    .text => |*value| try parse(.time, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .money => switch (cell) {
                    .money => cell,
                    // int4_cash / int8_cash.
                    .integer => |value| V.Cell{ .money = try money.fromInteger(value) },
                    // numeric_cash: amount * 100 rounded half away from zero.
                    .numeric => |*value| blk: {
                        const hundred = N.fromInt(money.scale);
                        const cents = try N.mul(value, &hundred);
                        break :blk V.Cell{ .money = try N.toInt(&cents, -9223372036854775808, 9223372036854775807) };
                    },
                    .text => |*value| try parse(.money, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .pg_lsn, .xid8, .tid => switch (cell) {
                    .pg_lsn, .xid8, .tid => cell,
                    .text => |*value| try parse(to, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .inet => switch (cell) {
                    .inet => |value| blk: {
                        var out = value;
                        out.cidr = false;
                        break :blk V.Cell{ .inet = out };
                    },
                    .text => |*value| try parse(.inet, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                // cidr(inet): the host bits are cleared.
                .cidr => switch (cell) {
                    .inet => |*value| V.Cell{ .inet = network.network(value) },
                    .text => |*value| try parse(.cidr, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange, .umr_int2, .umr_int4, .umr_int8, .umr_numeric, .umr_float4, .umr_float8, .umr_text, .umr_varchar, .umr_bpchar, .umr_name, .umr_oid, .umr_date, .umr_timestamp, .umr_timestamptz, .umr_time, .umr_timetz, .umr_interval, .umr_uuid, .umr_inet, .umr_bit, .umr_varbit, .umr_bytea, .umr_money, .umr_macaddr, .umr_record, .umr_int4array, .umr_recordarray => switch (cell) {
                    .multirange => cell,
                    .range => try multirangeOf(&cell, to, session),
                    .text => |*value| try parse(to, types.inputTypmod(to, typmod), value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .lseg, .line, .path, .polygon, .circle => switch (cell) {
                    .text => |*value| try parse(to, -1, value.slice(), session),
                    .geo => if (geometryKind(to) == geometry.kindOf(cell.geo.slice())) cell else try geometryCast(&cell, to, session),
                    .box => try geometryCast(&cell, to, session),
                    else => return error.CannotCoerce,
                },
                .macaddr8 => switch (cell) {
                    .macaddr8 => cell,
                    .macaddr => |*value| V.Cell{ .macaddr8 = network.mac8FromMac(value) },
                    .text => |*value| try parse(.macaddr8, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .macaddr => switch (cell) {
                    .macaddr => cell,
                    .macaddr8 => |*value| V.Cell{ .macaddr = try network.macFromMac8(value) },
                    .text => |*value| try parse(.macaddr, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .xml => switch (cell) {
                    .text => |*value| try parse(.xml, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .jsonpath => switch (cell) {
                    .text => |*value| try parse(.jsonpath, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .pg_snapshot, .txid_snapshot => switch (cell) {
                    .text => |*value| if (from == .pg_snapshot or from == .txid_snapshot) cell else try parse(to, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .refcursor => switch (cell) {
                    .text => cell,
                    else => return error.CannotCoerce,
                },
                .tsvector, .tsquery => switch (cell) {
                    .tsvector, .tsquery => cell,
                    .text => |*value| try parse(to, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
                // Integers and text are converted above.
                .regtype => switch (cell) {
                    .regtype => cell,
                    else => return error.CannotCoerce,
                },
                .regproc => switch (cell) {
                    .regproc => cell,
                    else => return error.CannotCoerce,
                },
                .point, .box => switch (cell) {
                    .text => |*value| try parse(to, -1, value.slice(), session),
                    else => if (@as(V.CellTag, cell) == V.cellTag(types.dataTypeOf(to))) cell else try geometryCast(&cell, to, session),
                },
                .int4range, .int8range, .numrange, .daterange, .tsrange, .tstzrange, .ur_int2, .ur_int4, .ur_int8, .ur_numeric, .ur_float4, .ur_float8, .ur_text, .ur_varchar, .ur_bpchar, .ur_name, .ur_oid, .ur_date, .ur_timestamp, .ur_timestamptz, .ur_time, .ur_timetz, .ur_interval, .ur_uuid, .ur_inet, .ur_bit, .ur_varbit, .ur_bytea, .ur_money, .ur_macaddr, .ur_record, .ur_int4array, .ur_recordarray => switch (cell) {
                    .range => cell,
                    .text => |*value| try parse(to, types.inputTypmod(to, typmod), value.slice(), session),
                    else => return error.CannotCoerce,
                },
                // Arrays from text by array_in (array -> array is above); a
                // record[]'s typmod is its element's composite type, an enum
                // array's its enum type (domain-routines lane).
                _ => switch (cell) {
                    .text => |*value| try parse(to, types.inputTypmod(to, typmod), value.slice(), session),
                    else => return error.CannotCoerce,
                },
                .bit, .varbit => switch (cell) {
                    .bits => cell,
                    .text => |*value| try parse(to, -1, value.slice(), session),
                    // bitfromint4 / bitfromint8: BIT(n), n defaulting to 1.
                    .integer => |value| if (to == .bit and (from == .int4 or from == .int8))
                        V.Cell{ .bits = try V.BitString.fromInteger(value, if (from == .int4) 32 else 64, if (typmod > 0) @intCast(typmod) else 1) }
                    else
                        return error.CannotCoerce,
                    else => return error.CannotCoerce,
                },
                .timetz => switch (cell) {
                    .timetz => cell,
                    .time => |value| V.Cell{ .timetz = .{ .us = value, .zone = try sessionZoneWest(&session.zone, session, value) } },
                    .timestamptz => |value| blk: {
                        if (!temporal.finiteTimestamp(value)) break :blk @as(V.Cell, .null_value);
                        const local = temporal.toLocal(&session.zone, value);
                        const east = @divFloor(local - value, temporal.usecs_per_second);
                        break :blk V.Cell{ .timetz = .{ .us = time_of_day.ofTimestamp(local), .zone = @intCast(-east) } };
                    },
                    .text => |*value| try parse(.timetz, -1, value.slice(), session),
                    else => return error.CannotCoerce,
                },
            };
            return applyTypmodExplicitIn(out, to, typmod, spillRegion(session));
        }

        // ---- operators --------------------------------------------------

        const F8 = float_text.ArithmeticOf(f64);
        const F4 = float_text.ArithmeticOf(f32);

        /// + - * / % over same-typed numeric operands (the binder casts
        /// both sides to the operator's type) and the datetime operators.
        pub fn arithmetic(op: ast.Op, left: *const V.Cell, right: *const V.Cell, result: Type, session: *const Session) Error!V.Cell {
            if (try timeArithmetic(op, left, right, session)) |cell| return cell;
            if (moneyArithmetic(op, left, right) catch |err| return moneyFailure(session, err)) |cell| return cell;
            if (try lsnArithmetic(op, left, right, session)) |cell| return cell;
            if (left.* == .range and right.* == .range) return rangeArithmetic(op, left, right) catch |err| {
                // range_union / range_minus: 22000 for a gap.
                if (err == error.DataException and (op == .add or op == .sub)) if (session.report) |report| {
                    _ = report.begin(err).message("result of range {s} would not be contiguous", .{if (op == .add) "union" else "difference"});
                };
                return err;
            };
            switch (left.*) {

                .integer => |a| switch (right.*) {
                    .integer => |b| {
                        const value = expr.arithmetic(op, .int8, a, b) catch |err| return integerRangeFailure(session, err, if (integral(result)) result else .int8);
                        return .{ .integer = checkedInteger(value, result) catch |err| return integerRangeFailure(session, err, result) };
                    },
                    .date => |b| return .{ .date = try temporal.datePlusDays(b, a) },
                    else => {},
                },
                .numeric => |*a| {
                    const b = &right.numeric;
                    const region = spillRegion(session);
                    return .{ .numeric = switch (op) {
                        .add => try N.addIn(a, b, region),
                        .sub => try N.subIn(a, b, region),
                        .mul => try N.mulIn(a, b, region),
                        .div => try N.divIn(a, b, region),
                        .mod => try N.modIn(a, b, region),
                        else => unreachable,
                    } };
                },
                .float8 => |a| {
                    const b = right.float8;
                    return .{ .float8 = switch (op) {
                        .add => F8.add(a, b) catch |err| return floatOpFailure(session, err, a + b),
                        .sub => F8.sub(a, b) catch |err| return floatOpFailure(session, err, a - b),
                        .mul => F8.mul(a, b) catch |err| return floatOpFailure(session, err, a * b),
                        .div => F8.div(a, b) catch |err| return floatOpFailure(session, err, if (b == 0) 0 else a / b),
                        else => return error.UndefinedFunction,
                    } };
                },
                .float4 => |a| {
                    const b = right.float4;
                    return .{ .float4 = switch (op) {
                        .add => F4.add(a, b) catch |err| return floatOpFailure(session, err, a + b),
                        .sub => F4.sub(a, b) catch |err| return floatOpFailure(session, err, a - b),
                        .mul => F4.mul(a, b) catch |err| return floatOpFailure(session, err, a * b),
                        .div => F4.div(a, b) catch |err| return floatOpFailure(session, err, if (b == 0) 0 else a / b),
                        else => return error.UndefinedFunction,
                    } };
                },
                .date => |a| switch (right.*) {
                    .time => |b| return .{ .timestamp = try time_of_day.dateTime(a, b) },
                    .timetz => |b| return .{ .timestamptz = try dateTimeTz(a, b) },
                    .integer => |b| return .{ .date = try temporal.datePlusDays(a, if (op == .sub) -b else b) },
                    .date => |b| {
                        if (!temporal.finiteDate(a) or !temporal.finiteDate(b)) return error.DatetimeFieldOverflow;
                        return .{ .integer = @as(i64, a) - b };
                    },
                    else => {},
                },
                .timestamp => |a| switch (right.*) {
                    .interval => |b| return .{ .timestamp = try temporal.timestampPlus(a, if (op == .sub) try temporal.negateInterval(b) else b) },
                    .timestamp => |b| return .{ .interval = try temporal.timestampDifference(a, b) },
                    else => {},
                },
                .timestamptz => |a| switch (right.*) {
                    .interval => |b| return .{ .timestamptz = try temporal.timestamptzPlus(a, if (op == .sub) try temporal.negateInterval(b) else b, &session.zone) },
                    .timestamptz => |b| return .{ .interval = try temporal.timestampDifference(a, b) },
                    else => {},
                },
                .interval => |a| switch (right.*) {
                    .time => |b| return .{ .time = time_of_day.plus(b, a, false) },
                    .timetz => |b| return .{ .timetz = .{ .us = time_of_day.plus(b.us, a, false), .zone = b.zone } },
                    // interval_pl / interval_mi (sum and avg too): "interval out
                    // of range" (22008).
                    .interval => |b| return .{ .interval = (if (op == .sub) temporal.subIntervals(a, b) else temporal.addIntervals(a, b)) catch |err| {
                        if (err == error.DatetimeFieldOverflow) if (session.report) |report| {
                            _ = report.begin(err).message("interval out of range", .{});
                        };
                        return err;
                    } },
                    .timestamp => |b| return .{ .timestamp = try temporal.timestampPlus(b, a) },
                    .timestamptz => |b| return .{ .timestamptz = try temporal.timestamptzPlus(b, a, &session.zone) },
                    else => {},
                },
                else => {},
            }
            return error.UndefinedFunction;
        }

        /// time - time, time +- interval, time + date and the TIMETZ forms.
        fn timeArithmetic(op: ast.Op, left: *const V.Cell, right: *const V.Cell, session: *const Session) Error!?V.Cell {
            // time_pl_interval / time_mi_interval: no infinite interval
            // (B12 wave 7, RB-32).
            const span: ?temporal.Interval = if (right.* == .interval) right.interval else if (left.* == .interval) left.interval else null;
            if (span) |value| if (!temporal.finiteInterval(value) and (left.* == .time or left.* == .timetz or right.* == .time or right.* == .timetz))
                return infiniteTimeFailure(session, op == .sub);
            switch (left.*) {
                .time => |a| switch (right.*) {
                    .time => |b| if (op == .sub) return .{ .interval = .{ .us = a - b } },
                    .interval => |b| return .{ .time = time_of_day.plus(a, b, op == .sub) },
                    .date => |b| if (op == .add) return .{ .timestamp = try time_of_day.dateTime(b, a) },
                    else => {},
                },
                .timetz => |a| switch (right.*) {
                    .interval => |b| return .{ .timetz = .{ .us = time_of_day.plus(a.us, b, op == .sub), .zone = a.zone } },
                    .date => |b| if (op == .add) return .{ .timestamptz = try dateTimeTz(b, a) },
                    else => {},
                },
                else => {},
            }
            return null;
        }

        /// pg_lsn operators (pg_lsn.c): pg_lsn - pg_lsn -> numeric, and
        /// pg_lsn +- numeric / numeric + pg_lsn -> pg_lsn. The sum goes through
        /// numeric and back (numeric_pg_lsn rounds to an integer): NaN bytes
        /// are 22023, an infinite result 0A000 and anything outside
        /// 0..2^64-1 is 22003.
        fn lsnArithmetic(op: ast.Op, left: *const V.Cell, right: *const V.Cell, session: *const Session) Error!?V.Cell {
            if (left.* == .pg_lsn and right.* == .pg_lsn) {
                if (op != .sub) return error.UndefinedFunction;
                const a = try lsnNumeric(left.pg_lsn);
                const b = try lsnNumeric(right.pg_lsn);
                return .{ .numeric = try N.sub(&a, &b) };
            }
            const lsn_left = left.* == .pg_lsn and right.* == .numeric;
            const lsn_right = left.* == .numeric and right.* == .pg_lsn;
            if (!lsn_left and !lsn_right) return null;
            if (op != .add and !(op == .sub and lsn_left)) return error.UndefinedFunction;
            const bytes = if (lsn_left) &right.numeric else &left.numeric;
            if (bytes.special == .nan) {
                if (op == .add) return lsnFailure(session, error.InvalidParameterValue, "cannot add NaN to pg_lsn");
                return lsnFailure(session, error.InvalidParameterValue, "cannot subtract NaN from pg_lsn");
            }
            const position = try lsnNumeric(if (lsn_left) left.pg_lsn else right.pg_lsn);
            const sum = if (op == .add) try N.add(&position, bytes) else try N.sub(&position, bytes);
            if (sum.special != .finite) return lsnFailure(session, error.UnsupportedStatement, "cannot convert infinity to pg_lsn");
            const rounded = try N.round(&sum, 0);
            if (rounded.long) return lsnFailure(session, error.NumericValueOutOfRange, "pg_lsn out of range");
            const raw = rounded.coef();
            if ((rounded.negative and raw != 0) or raw > 0xffffffffffffffff) return lsnFailure(session, error.NumericValueOutOfRange, "pg_lsn out of range");
            return .{ .pg_lsn = @intCast(raw) };
        }

        noinline fn lsnFailure(session: *const Session, err: Error, comptime text: []const u8) Error {
            if (session.report) |report| _ = report.begin(err).message(text, .{});
            return err;
        }

        /// range + range (union), * (intersection) and - (difference).
        fn rangeArithmetic(op: ast.Op, left: *const V.Cell, right: *const V.Cell) Error!V.Cell {
            const a = V.Ranges.decode(left.range.slice());
            const b = V.Ranges.decode(right.range.slice());
            const result = switch (op) {
                .add => try V.Ranges.merge(&a, &b),
                .mul => try V.Ranges.intersect(&a, &b),
                .sub => try V.Ranges.minus(&a, &b),
                else => return error.UndefinedFunction,
            };
            return RangeText.encoded(&result);
        }

        fn lsnNumeric(value: u64) Error!numeric.Numeric {
            if (value != 0 and numeric.digitCount(value) > config.numeric_digits) return error.NumericCapacity;
            var out: numeric.Numeric = .{};
            out.setCoef(value);
            return out;
        }

        /// MONEY operators (cash.c): money +- money, money * / integer or
        /// float8, number * money and money / money (float8).
        /// cash.c's overflow message (22003).
        noinline fn moneyFailure(session: *const Session, err: Error) Error {
            switch (err) {
                error.NumericValueOutOfRange, error.IntegerOverflow => {
                    if (session.report) |report| _ = report.begin(error.NumericValueOutOfRange).message("money out of range", .{});
                    return error.NumericValueOutOfRange;
                },
                else => return err,
            }
        }

        fn moneyArithmetic(op: ast.Op, left: *const V.Cell, right: *const V.Cell) Error!?V.Cell {
            switch (left.*) {
                .money => |a| switch (right.*) {
                    .money => |b| return switch (op) {
                        .add => .{ .money = try money.add(a, b) },
                        .sub => .{ .money = try money.sub(a, b) },
                        .div => .{ .float8 = try money.ratio(a, b) },
                        else => error.UndefinedFunction,
                    },
                    .integer => |b| return switch (op) {
                        .mul => .{ .money = try money.mulInteger(a, b) },
                        .div => .{ .money = try money.divInteger(a, b) },
                        else => error.UndefinedFunction,
                    },
                    .float8, .float4 => {
                        const b: f64 = if (right.* == .float8) right.float8 else right.float4;
                        return switch (op) {
                            .mul => .{ .money = try money.mulFloat(a, b) },
                            .div => .{ .money = try money.divFloat(a, b) },
                            else => error.UndefinedFunction,
                        };
                    },
                    else => {},
                },
                .integer => |a| if (right.* == .money and op == .mul) return .{ .money = try money.mulInteger(right.money, a) },
                .float8 => |a| if (right.* == .money and op == .mul) return .{ .money = try money.mulFloat(right.money, a) },
                .float4 => |a| if (right.* == .money and op == .mul) return .{ .money = try money.mulFloat(right.money, a) },
                else => {},
            }
            return null;
        }

        /// date + timetz: the local date and time at the value's zone.
        fn dateTimeTz(days: i32, value: time_of_day.TimeTz) Error!i64 {
            const local = try time_of_day.dateTime(days, value.us);
            if (!temporal.finiteTimestamp(local)) return local;
            const sum = @addWithOverflow(local, @as(i64, value.zone) * temporal.usecs_per_second);
            if (sum[1] != 0 or !temporal.validTimestamp(sum[0])) return error.DatetimeFieldOverflow;
            return sum[0];
        }

        pub fn negate(cell: *const V.Cell, ty: Type) Error!V.Cell {
            return switch (cell.*) {
                .integer => |value| blk: {
                    if (value == -9223372036854775808) return error.IntegerOverflow;
                    break :blk .{ .integer = try checkedInteger(-value, ty) };
                },
                .numeric => |value| .{ .numeric = N.negate(value) },
                .float4 => |value| .{ .float4 = -value },
                .float8 => |value| .{ .float8 = -value },
                .interval => |value| .{ .interval = try temporal.negateInterval(value) },
                else => error.UndefinedFunction,
            };
        }

        /// AT TIME ZONE: timestamptz -> timestamp in the zone, timestamp ->
        /// timestamptz interpreting it as local time in the zone.
        pub fn atZone(cell: *const V.Cell, zone_name: []const u8, session: *const Session) Error!V.Cell {
            // DecodeTimezoneName: a zone abbreviation before a full name.
            const ctx = decodeContext(session);
            const abbrev = datetime_decode.timezoneAbbrevName(zone_name, &ctx);
            if (abbrev.len != 0) {
                if (!abbrev.dynamic) {
                    const fixed: temporal.Zone = .{ .kind = .fixed, .offset = abbrev.offset };
                    return atZoneResolved(cell, &fixed, session);
                }
                // A dynamic abbreviation means its offset at the value's time.
                switch (cell.*) {
                    .timestamptz => |value| {
                        if (!temporal.finiteTimestamp(value)) return .{ .timestamp = value };
                        const east = datetime_decode.abbrevOffsetAt(zone_name, &abbrev.zone, value);
                        return .{ .timestamp = try validShift(value + @as(i64, east) * temporal.usecs_per_second) };
                    },
                    .timestamp => |value| {
                        if (!temporal.finiteTimestamp(value)) return .{ .timestamptz = value };
                        const west = datetime_decode.abbrevOffsetLocal(zone_name, &abbrev.zone, value);
                        return .{ .timestamptz = try validShift(value + @as(i64, west) * temporal.usecs_per_second) };
                    },
                    .time, .timetz => {
                        const now = session.transaction_us orelse session.statement_us orelse 0;
                        const east = datetime_decode.abbrevOffsetAt(zone_name, &abbrev.zone, now);
                        const fixed: temporal.Zone = .{ .kind = .fixed, .offset = east };
                        return atZoneResolved(cell, &fixed, session);
                    },
                    else => return error.UndefinedFunction,
                }
            }
            var zone: temporal.Zone = .{};
            try resolveZone(zone_name, session, &zone);
            return atZoneResolved(cell, &zone, session);
        }

        /// `x AT LOCAL` / timezone(x): the session time zone (PostgreSQL 17).
        pub fn atLocal(cell: *const V.Cell, session: *const Session) Error!V.Cell {
            return atZoneResolved(cell, &session.zone, session);
        }

        fn atZoneResolved(cell: *const V.Cell, zone: *const temporal.Zone, session: *const Session) Error!V.Cell {
            return switch (cell.*) {
                // timestamptz_zone / timestamp_zone: a finite result must be
                // a valid timestamp (22008, B12 wave 7, RB-02).
                .timestamptz => |value| .{ .timestamp = if (temporal.finiteTimestamp(value)) try validShift(temporal.toLocal(zone, value)) else value },
                .timestamp => |value| .{ .timestamptz = if (temporal.finiteTimestamp(value)) try validShift(try temporal.toUtc(zone, value)) else value },
                // timetz_zone: the zone's offset now (transaction start).
                .time => |value| timetzAt(.{ .us = value, .zone = try sessionZoneWest(&session.zone, session, value) }, try zoneWestNow(zone, session)),
                .timetz => |value| timetzAt(value, try zoneWestNow(zone, session)),
                else => error.UndefinedFunction,
            };
        }

        fn validShift(us: i64) Error!i64 {
            if (!temporal.validTimestamp(us)) return error.DatetimeFieldOverflow;
            return us;
        }

        /// `x AT TIME ZONE INTERVAL ...` (timestamp_izone, timetz_izone):
        /// the interval is the offset east of UTC; months or days are 22023.
        pub fn atZoneInterval(cell: *const V.Cell, span: temporal.Interval, session: *const Session) Error!V.Cell {
            if (span.months != 0 or span.days != 0) {
                // timestamp_izone & co.: 22023 naming the interval.
                if (session.report) |report| {
                    var buffer: [128]u8 = undefined;
                    const text = temporal.formatIntervalStyle(span, session.interval_style, &buffer);

                    _ = report.begin(error.InvalidParameterValue).message("interval time zone \"{s}\" must {s}", .{ text, if (temporal.finiteInterval(span)) "not include months or days" else "be finite" });
                }
                return error.InvalidParameterValue;
            }

            const east = @divTrunc(span.us, temporal.usecs_per_second);
            const shift = east * temporal.usecs_per_second;
            return switch (cell.*) {
                .timestamp => |value| blk: {
                    if (!temporal.finiteTimestamp(value)) break :blk .{ .timestamptz = value };
                    const moved = @subWithOverflow(value, shift);
                    if (moved[1] != 0 or !temporal.validTimestamp(moved[0])) return error.DatetimeFieldOverflow;
                    break :blk .{ .timestamptz = moved[0] };
                },
                .timestamptz => |value| blk: {
                    if (!temporal.finiteTimestamp(value)) break :blk .{ .timestamp = value };
                    const moved = @addWithOverflow(value, shift);
                    if (moved[1] != 0 or !temporal.validTimestamp(moved[0])) return error.DatetimeFieldOverflow;
                    break :blk .{ .timestamp = moved[0] };
                },
                .time => |value| timetzAt(.{ .us = value, .zone = try sessionZoneWest(&session.zone, session, value) }, -east),
                .timetz => |value| timetzAt(value, -east),
                else => error.UndefinedFunction,
            };
        }

        /// Seconds west of UTC that `zone` has at the transaction start.
        fn zoneWestNow(zone: *const temporal.Zone, session: *const Session) Error!i64 {
            switch (zone.kind) {
                .utc => return 0,
                .fixed => return -@as(i64, zone.offset),
                else => {},
            }
            const now = session.transaction_us orelse session.statement_us orelse 0;
            return -@divFloor(temporal.toLocal(zone, now) - now, temporal.usecs_per_second);
        }

        /// timetz moved to the zone `west` seconds west of UTC.
        fn timetzAt(value: time_of_day.TimeTz, west: i64) Error!V.Cell {
            // timetz_zone / timetz_izone keep any displacement (the output
            // widens past two hour digits); it must fit the int zone field
            // (B12 wave 7, RB-02: change-record replay accepts it too).
            if (west < -2147483648 or west > 2147483647) return error.DatetimeFieldOverflow;
            var us = value.us + (@as(i64, value.zone) - west) * temporal.usecs_per_second;
            us = @mod(us, temporal.usecs_per_day);
            return .{ .timetz = .{ .us = us, .zone = @intCast(west) } };
        }

        pub fn resolveZone(name: []const u8, session: *const Session, zone: *temporal.Zone) Error!void {
            if (types.keyword(name, "utc") or types.keyword(name, "gmt") or types.keyword(name, "z") or types.keyword(name, "zulu")) {
                zone.* = .{};
                return;
            }
            const lookup = session.resolver.lookup orelse return unknownZone(name, session);
            lookup(session.resolver.context, name, zone) catch return unknownZone(name, session);
        }

        /// DecodeTimezoneNameToTz: a fixed abbreviation as a fixed-offset
        /// zone, a dynamic one as its zone, else a full zone name.
        pub fn resolveZoneName(name: []const u8, session: *const Session, zone: *temporal.Zone) Error!void {
            const ctx = decodeContext(session);
            const abbrev = datetime_decode.timezoneAbbrevName(name, &ctx);
            if (abbrev.len != 0) {
                zone.* = if (abbrev.dynamic) abbrev.zone else .{ .kind = .fixed, .offset = abbrev.offset };
                return;
            }
            return resolveZone(name, session, zone);
        }

        /// typenameTypeId's refusal (regtypein).
        noinline fn unknownType(name: []const u8, session: *const Session) Error {
            const err = error.UndefinedObject;
            if (session.report) |report| if (!report.describes(err)) {
                _ = report.begin(err).message("type \"{s}\" does not exist", .{std.mem.trim(u8, name, " \t\r\n")});
            };
            return err;
        }

        /// timestamp_zone's refusal of a zone name, spelled as given.
        noinline fn unknownZone(name: []const u8, session: *const Session) Error {
            const err = error.InvalidParameterValue;
            if (session.report) |report| _ = report.begin(err).message("time zone \"{s}\" not recognized", .{name});
            return err;
        }
    };
}

/// One pg_partition_tree row (round 2 partitioning lane): relid,
/// parentrelid (0: NULL), isleaf, level.
pub const PartitionTreeRow = struct { relid: u32, parent: u32, leaf: bool, level: u32 };
