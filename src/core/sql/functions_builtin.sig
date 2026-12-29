//! Built-in functions of B11 wave 7 (functions lane, Layer 0): the
//! everyday application functions PostgreSQL 18 ships that earlier waves
//! left out (production-readiness finding U-08):
//!
//!   md5(text | bytea), sha224 / sha256 / sha384 / sha512(bytea),
//!   encode(bytea, text) / decode(text, text) (hex, base64, escape),
//!   format(text [, VARIADIC "any"]) (%s %I %L, positions, widths, -),
//!   make_interval(...) (named notation), num_nulls / num_nonnulls,
//!   quote_nullable, array_to_json, json_typeof, json_array_length,
//!   json[b]_extract_path[_text], random() / random(min, max) /
//!   random_normal() / setseed() (pg_prng.sig, bit for bit), gen_random_uuid
//!   / uuidv4 / uuidv7, uuid_extract_version / uuid_extract_timestamp,
//!   pg_sleep / pg_sleep_for / pg_sleep_until, txid_current[_if_assigned]
//!   and pg_current_xact_id[_if_assigned].
//!
//! A call is a `function` node whose `func` is builtin_immutable,
//! builtin_stable or builtin_volatile (pg_proc.provolatile, which the
//! planner's folding and index-expression rules read) and whose `integer`
//! holds the Fn below in bits 0-7; bit 8 marks a VARIADIC array argument
//! (the last argument is the array). The binder (binder.sig,
//! typeBuiltinScalar) types the arguments; evaluation is here.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const value_module = @import("value.sig");
const strings = @import("functions_string.sig");
const temporal = @import("temporal.sig");
const numeric = @import("numeric.sig");
const json_build = @import("json_build.sig");
const pg_prng = @import("pg_prng.sig");
const uuid_module = @import("uuid.sig");
const array_module = @import("array.sig");
const pgcrypto = @import("ext_pgcrypto.sig");
const uuid_ossp = @import("ext_uuid_ossp.sig");
const pg_trgm = @import("ext_pg_trgm.sig");
const text_search_rank = @import("text_search_rank.sig");
const text_search = @import("text_search.sig");
const text_search_dict = @import("text_search_dict.sig");
const text_search_headline = @import("text_search_headline.sig");
const text_search_rewrite = @import("text_search_rewrite.sig");
const messages = @import("messages.sig");
const sequence_data = @import("sequence_data.sig");
const catalog = @import("catalog.sig");
const catalog_ids = @import("catalog_ids.sig");
const guc_flags = @import("guc_flags.sig");
const functions_types = @import("functions_types.sig");
const compression = @import("compression.sig");
const compression_bind = @import("compression_bind.sig");
const server_sets = @import("server_sets.sig");
const Error = types.Error;
const none = ast.none;

pub const Fn = enum(u8) {
    md5, sha224, sha256, sha384, sha512, encode, decode, format, make_interval,
    num_nulls, num_nonnulls, quote_nullable, array_to_json, json_typeof, json_array_length,
    jsonb_extract_path, jsonb_extract_path_text, json_extract_path, json_extract_path_text,
    random, random_normal, setseed, gen_random_uuid, uuidv7, uuid_extract_version, uuid_extract_timestamp,
    pg_sleep, pg_sleep_for, pg_sleep_until, txid_current, txid_current_if_assigned, pg_current_xact_id, pg_current_xact_id_if_assigned,
    // timeofday() (round 2, routines lane).
    timeofday,
    // Extension functions (extensions.sig): pgcrypto (ext_pgcrypto.sig),
    // uuid-ossp (ext_uuid_ossp.sig) and pg_trgm (ext_pg_trgm.sig). They
    // resolve only while their extension is installed.
    digest, hmac, gen_random_bytes, crypt, gen_salt,
    uuid_nil, uuid_ns_dns, uuid_ns_url, uuid_ns_oid, uuid_ns_x500, uuid_generate_v1, uuid_generate_v1mc, uuid_generate_v3, uuid_generate_v4, uuid_generate_v5,
    similarity, show_trgm, show_limit, set_limit, similarity_op, similarity_dist,
    // Text search ranking and web-search queries (U-30;
    // text_search_rank.sig, text_search.sig webQuery).
    ts_rank, ts_rank_cd, websearch_to_tsquery,
    // pg_get_sequence_data(regclass) -> record (PostgreSQL 18; pg_dump 18
    // reads sequence state with it; sequence_data.sig).
    pg_get_sequence_data,
    // pg_sequence_last_value(regclass) -> bigint (sequence_data.sig).
    pg_sequence_last_value,
    // pg_input_is_valid(text, text) -> boolean and pg_input_error_info(text,
    // text) -> record (PostgreSQL 16 soft-error input; expr.sig inputCheck).
    pg_input_is_valid, pg_input_error_info,
    // A view's reference to a column gone without it (ruleutils' Lost).
    lost_column,
    // A reference to a compressed column (compression_bind.sig); no name
    // calls it.
    compressed_value,
    // tsquery operators and dictionaries (text_search.sig): && || !! @>
    // <@ and tsquery_phrase([distance]), ts_lexize(regdictionary, text).
    tsquery_and, tsquery_or, tsquery_not, tsquery_phrase, tsq_mcontains, tsq_mcontained, ts_lexize,
    // json_object(text[] [, text[]]) / jsonb_object (json lane).
    json_object, jsonb_object,
    // getdatabaseencoding() -> name: databases are UTF8.
    getdatabaseencoding,
    // json_strip_nulls(json [, boolean]) (json lane).
    json_strip_nulls,
    // pg_column_size("any") -> int4 (jsontext lane): the datum's bytes.
    pg_column_size,
    // pg_column_compression("any") -> text: the method a stored value is
    // compressed with. Values are never compressed here, so NULL.
    pg_column_compression,
    // record_send(record) -> bytea (rowtypes.c; binary_send.sig).
    record_send,
    // ts_headline([regconfig,] text | json | jsonb, tsquery [, text])
    // (jsontext lane; text_search_headline.sig).
    ts_headline,
    // ts_rewrite(tsquery, tsquery, tsquery) and ts_rewrite(tsquery, text)
    // (jsontext lane; text_search_rewrite.sig).
    ts_rewrite,
    // psql's catalog queries (psqlcopy lane): pg_notification_queue_usage(),
    // pg_char_to_encoding(name), pg_size_pretty(bigint), the relation sizes
    // (RamSQL keeps no relation files: 0 bytes), and the *_is_visible tests
    // of catalogs whose objects all live in pg_catalog.
    pg_notification_queue_usage, pg_char_to_encoding, pg_size_pretty,
    pg_table_size, pg_relation_size, pg_total_relation_size, pg_indexes_size, pg_relation_filenode, pg_filenode_relation,
    pg_opfamily_is_visible, pg_opclass_is_visible, pg_operator_is_visible, pg_conversion_is_visible,
    pg_ts_config_is_visible, pg_ts_dict_is_visible, pg_ts_parser_is_visible, pg_ts_template_is_visible,
    pg_statistics_obj_is_visible, pg_collation_is_visible,
    // pg_basetype(regtype) (types lane round 5).
    pg_basetype,
    // The aggregate support functions
    // the aggregates test calls directly: float8_accum,
    // float8_regr_accum, float8_combine, float8_regr_combine (Youngs-
    // Cramer states) and booland_statefunc / boolor_statefunc (query lane;
    // erf / erfc are the types lane's, in its range below).
    float8_accum, float8_regr_accum, float8_combine, float8_regr_combine, booland_statefunc, boolor_statefunc,
    // Transaction snapshots and ids (xid8funcs.c, txid.c; catalog_ids.sig):
    // the *_xip calls return the in-progress ids as an array, which the
    // select list unnests (binder selectSetBuiltin).
    pg_snapshot_xmin, pg_snapshot_xmax, pg_snapshot_xip, pg_visible_in_snapshot, pg_current_snapshot,
    txid_snapshot_xmin, txid_snapshot_xmax, txid_snapshot_xip, txid_visible_in_snapshot, txid_current_snapshot,
    pg_xact_status, txid_status, xid8cmp,
    // pg_settings_get_flags(text) -> text[] (guc_funcs.c; guc_flags.sig).
    pg_settings_get_flags,
    // pg_describe_object(oid, oid, integer) -> text (objectaddress.c).
    pg_describe_object,
    // pg_get_statisticsobjdef(oid) -> text (ruleutils.c; views lane r15).
    pg_get_statisticsobjdef,
    // pg_get_acl(classid, objid, objsubid) -> aclitem[] (acl.c, PG 18).
    pg_get_acl,
    // Object identities (objectaddress.c): records.
    pg_identify_object, pg_identify_object_as_address, pg_get_object_address,
    // table_rewrite event trigger state (event_trigger.c).
    pg_event_trigger_table_rewrite_oid, pg_event_trigger_table_rewrite_reason,
    // WAL file names (xlogfuncs.c): records.
    pg_split_walfile_name, pg_walfile_name_offset,
    // pg_sequence_parameters(oid) -> record (sequence.c; sequence_data.sig).
    pg_sequence_parameters,
    // pg_relation_is_updatable(regclass, boolean) -> int4 and
    // pg_column_is_updatable(regclass, int2, boolean) -> boolean (misc.c).
    pg_relation_is_updatable, pg_column_is_updatable,
    // gist_translate_cmptype_common(int4) -> int2 (gistutil.c; query lane
    // r11, misc_functions).
    gist_translate_cmptype_common,
    // textcat(text, text) -> text (varlena.c; textcat is `||`'s
    // function, strict; near lane r13, create_index's functional index).
    textcat,
    // int4mul(int4, int4) -> int4 (int.c; `*`'s function, strict; query
    // lane r14, tsrf's int4mul(generate_series(1,2), 10)).
    int4mul,
    // The session's committed LISTEN channels as text[] (async.c's
    // pg_listening_channels, setof text): no name entry; the select list
    // unnests it (binder selectSetBuiltin; r15 security).
    pg_listening_channels,
    // pg_tablespace_databases(oid) -> setof oid (misc.c; round 19 types):
    // no name entry; the select list unnests its oid[] like
    // pg_listening_channels.
    pg_tablespace_databases,
    // pg_current_logfile([text]) -> text (misc.c; round 19 types): no
    // logging collector writes current_logfiles here, so NULL after the
    // format check; EXECUTE is the owner's and pg_monitor's.
    pg_current_logfile,
    // pg_read_file / pg_read_binary_file(text [, int8, int8] [, bool])
    // (genfile.c; round 19 types): through the server's file streams.
    pg_read_file, pg_read_binary_file,
    // Records of server_sets.sig: pg_stat_file(text [, bool]) and the
    // control data (round 22, internals lane).
    pg_stat_file, pg_control_checkpoint, pg_control_init, pg_control_recovery, pg_control_system,
    // mcxtfuncs.c, replication/logical/origin.c.
    pg_column_toast_chunk_id,
    // information_schema._pg_index_position (binder.indexPositionCall).
    index_position,
    pg_log_backend_memory_contexts, pg_replication_origin_create, pg_replication_origin_drop, pg_replication_origin_oid,
    // Types lane (functions_types.sig): bit strings, bytea bits and bytes,
    // float specials, bool and money support, parse_ident and the hash
    // functions (type_hash: the family in `integer` bits 16-24). Keep
    // varbit_length first and type_hash last (functions_types.owns).
    varbit_length, varbit_octet_length, varbit_bit_length, varbit_substring, varbit_overlay, varbit_position,
    get_bit, set_bit, bit_count, get_byte, set_byte, varbit_and, varbit_or, varbit_xor, varbit_not, varbit_shift_left, varbit_shift_right, varbit_concat,
    float4send, float8send, erf, erfc, gamma, lgamma,
    booleq, boolne, boollt, boolgt, boolle, boolge, cashlarger, cashsmaller, int2larger, int2smaller, int4larger, int4smaller, int8larger, int8smaller, parse_ident,
    type_cast, cash_words, unistr, unicode_assigned, unicode_version, bytea_reverse, bytea_position, bytea_substring, bytea_overlay, bytea_btrim, bytea_ltrim, bytea_rtrim, to_bin, to_oct, crc32, crc32c, pg_lsn_numeric, convert_to, convert_from, convert_bytes,
    type_hash,
    _,
};

/// `integer` bit 8: the last argument is a VARIADIC array.
pub const variadic_flag: i64 = 0x100;
/// `integer` bit 12 of ts_headline: no configuration argument (the
/// session's default_text_search_config).
pub const default_config_flag: i64 = 0x1000;

const Entry = struct { name: []const u8, f: Fn };
const entries = [_]Entry{
    .{ .name = "md5", .f = .md5 },                         .{ .name = "sha224", .f = .sha224 },
    .{ .name = "sha256", .f = .sha256 },                   .{ .name = "sha384", .f = .sha384 },
    .{ .name = "sha512", .f = .sha512 },                   .{ .name = "encode", .f = .encode },
    .{ .name = "decode", .f = .decode },                   .{ .name = "format", .f = .format },
    .{ .name = "make_interval", .f = .make_interval },     .{ .name = "num_nulls", .f = .num_nulls },
    .{ .name = "num_nonnulls", .f = .num_nonnulls },       .{ .name = "quote_nullable", .f = .quote_nullable },
    .{ .name = "array_to_json", .f = .array_to_json },     .{ .name = "json_typeof", .f = .json_typeof },
    .{ .name = "json_array_length", .f = .json_array_length },
    .{ .name = "jsonb_extract_path", .f = .jsonb_extract_path }, .{ .name = "jsonb_extract_path_text", .f = .jsonb_extract_path_text },
    .{ .name = "json_extract_path", .f = .json_extract_path }, .{ .name = "json_extract_path_text", .f = .json_extract_path_text },
    .{ .name = "random", .f = .random },                   .{ .name = "random_normal", .f = .random_normal },
    .{ .name = "setseed", .f = .setseed },                 .{ .name = "gen_random_uuid", .f = .gen_random_uuid },
    .{ .name = "uuidv4", .f = .gen_random_uuid },          .{ .name = "uuidv7", .f = .uuidv7 },
    .{ .name = "uuid_extract_version", .f = .uuid_extract_version }, .{ .name = "uuid_extract_timestamp", .f = .uuid_extract_timestamp },
    .{ .name = "pg_sleep", .f = .pg_sleep },               .{ .name = "pg_sleep_for", .f = .pg_sleep_for },
    .{ .name = "pg_sleep_until", .f = .pg_sleep_until },   .{ .name = "txid_current", .f = .txid_current },
    .{ .name = "txid_current_if_assigned", .f = .txid_current_if_assigned },
    .{ .name = "pg_current_xact_id", .f = .pg_current_xact_id },
    .{ .name = "pg_current_xact_id_if_assigned", .f = .pg_current_xact_id_if_assigned },
    .{ .name = "timeofday", .f = .timeofday },
    .{ .name = "ts_rank", .f = .ts_rank },                 .{ .name = "ts_rank_cd", .f = .ts_rank_cd },
    .{ .name = "websearch_to_tsquery", .f = .websearch_to_tsquery },
    .{ .name = "pg_get_sequence_data", .f = .pg_get_sequence_data },
    .{ .name = "pg_sequence_last_value", .f = .pg_sequence_last_value },
    .{ .name = "pg_input_is_valid", .f = .pg_input_is_valid },
    .{ .name = "pg_input_error_info", .f = .pg_input_error_info },
    .{ .name = "?dropped?column?", .f = .lost_column },
    .{ .name = "tsquery_and", .f = .tsquery_and },         .{ .name = "tsquery_or", .f = .tsquery_or },
    .{ .name = "tsquery_not", .f = .tsquery_not },         .{ .name = "tsquery_phrase", .f = .tsquery_phrase },
    .{ .name = "tsq_mcontains", .f = .tsq_mcontains },     .{ .name = "tsq_mcontained", .f = .tsq_mcontained },
    .{ .name = "ts_lexize", .f = .ts_lexize },
    .{ .name = "json_object", .f = .json_object },         .{ .name = "jsonb_object", .f = .jsonb_object },
    .{ .name = "getdatabaseencoding", .f = .getdatabaseencoding },
    .{ .name = "json_strip_nulls", .f = .json_strip_nulls },
    .{ .name = "pg_column_size", .f = .pg_column_size },
    .{ .name = "pg_column_compression", .f = .pg_column_compression },
    .{ .name = "record_send", .f = .record_send },
    .{ .name = "ts_headline", .f = .ts_headline },
    .{ .name = "ts_rewrite", .f = .ts_rewrite },
    .{ .name = "pg_notification_queue_usage", .f = .pg_notification_queue_usage },
    .{ .name = "pg_char_to_encoding", .f = .pg_char_to_encoding },
    .{ .name = "pg_size_pretty", .f = .pg_size_pretty },
    .{ .name = "pg_table_size", .f = .pg_table_size },
    .{ .name = "pg_relation_size", .f = .pg_relation_size },
    .{ .name = "pg_total_relation_size", .f = .pg_total_relation_size },
    .{ .name = "pg_indexes_size", .f = .pg_indexes_size },
    .{ .name = "pg_relation_filenode", .f = .pg_relation_filenode },
    .{ .name = "pg_filenode_relation", .f = .pg_filenode_relation },
    .{ .name = "pg_opfamily_is_visible", .f = .pg_opfamily_is_visible },
    .{ .name = "pg_opclass_is_visible", .f = .pg_opclass_is_visible },
    .{ .name = "pg_operator_is_visible", .f = .pg_operator_is_visible },
    .{ .name = "pg_conversion_is_visible", .f = .pg_conversion_is_visible },
    .{ .name = "pg_ts_config_is_visible", .f = .pg_ts_config_is_visible },
    .{ .name = "pg_ts_dict_is_visible", .f = .pg_ts_dict_is_visible },
    .{ .name = "pg_ts_parser_is_visible", .f = .pg_ts_parser_is_visible },
    .{ .name = "pg_ts_template_is_visible", .f = .pg_ts_template_is_visible },
    .{ .name = "pg_statistics_obj_is_visible", .f = .pg_statistics_obj_is_visible },
    .{ .name = "pg_collation_is_visible", .f = .pg_collation_is_visible },
    .{ .name = "pg_basetype", .f = .pg_basetype },
    .{ .name = "float8_accum", .f = .float8_accum },       .{ .name = "float8_regr_accum", .f = .float8_regr_accum },
    .{ .name = "float8_combine", .f = .float8_combine },   .{ .name = "float8_regr_combine", .f = .float8_regr_combine },
    .{ .name = "booland_statefunc", .f = .booland_statefunc }, .{ .name = "boolor_statefunc", .f = .boolor_statefunc },
    .{ .name = "pg_snapshot_xmin", .f = .pg_snapshot_xmin },   .{ .name = "pg_snapshot_xmax", .f = .pg_snapshot_xmax },
    .{ .name = "pg_snapshot_xip", .f = .pg_snapshot_xip },     .{ .name = "pg_visible_in_snapshot", .f = .pg_visible_in_snapshot },
    .{ .name = "pg_current_snapshot", .f = .pg_current_snapshot },
    .{ .name = "txid_snapshot_xmin", .f = .txid_snapshot_xmin }, .{ .name = "txid_snapshot_xmax", .f = .txid_snapshot_xmax },
    .{ .name = "txid_snapshot_xip", .f = .txid_snapshot_xip }, .{ .name = "txid_visible_in_snapshot", .f = .txid_visible_in_snapshot },
    .{ .name = "txid_current_snapshot", .f = .txid_current_snapshot },
    .{ .name = "pg_xact_status", .f = .pg_xact_status },       .{ .name = "txid_status", .f = .txid_status },
    .{ .name = "xid8cmp", .f = .xid8cmp },
    .{ .name = "pg_settings_get_flags", .f = .pg_settings_get_flags },
    .{ .name = "pg_describe_object", .f = .pg_describe_object },
    .{ .name = "pg_get_statisticsobjdef", .f = .pg_get_statisticsobjdef },
    .{ .name = "pg_get_acl", .f = .pg_get_acl },
    .{ .name = "pg_identify_object", .f = .pg_identify_object },
    .{ .name = "pg_identify_object_as_address", .f = .pg_identify_object_as_address },
    .{ .name = "pg_get_object_address", .f = .pg_get_object_address },
    .{ .name = "pg_event_trigger_table_rewrite_oid", .f = .pg_event_trigger_table_rewrite_oid },
    .{ .name = "pg_event_trigger_table_rewrite_reason", .f = .pg_event_trigger_table_rewrite_reason },
    .{ .name = "pg_split_walfile_name", .f = .pg_split_walfile_name },
    .{ .name = "pg_walfile_name_offset", .f = .pg_walfile_name_offset },
    .{ .name = "pg_sequence_parameters", .f = .pg_sequence_parameters },
    .{ .name = "pg_relation_is_updatable", .f = .pg_relation_is_updatable },
    .{ .name = "pg_column_is_updatable", .f = .pg_column_is_updatable },
    .{ .name = "gist_translate_cmptype_common", .f = .gist_translate_cmptype_common },
    .{ .name = "textcat", .f = .textcat },
    .{ .name = "int4mul", .f = .int4mul },
    .{ .name = "pg_current_logfile", .f = .pg_current_logfile },
    .{ .name = "pg_read_file", .f = .pg_read_file },
    .{ .name = "pg_read_binary_file", .f = .pg_read_binary_file },
    .{ .name = "pg_stat_file", .f = .pg_stat_file },
    .{ .name = "pg_control_checkpoint", .f = .pg_control_checkpoint }, .{ .name = "pg_control_init", .f = .pg_control_init },
    .{ .name = "pg_control_recovery", .f = .pg_control_recovery },     .{ .name = "pg_control_system", .f = .pg_control_system },
    .{ .name = "pg_column_toast_chunk_id", .f = .pg_column_toast_chunk_id },
    .{ .name = "pg_log_backend_memory_contexts", .f = .pg_log_backend_memory_contexts },
    .{ .name = "pg_replication_origin_create", .f = .pg_replication_origin_create },
    .{ .name = "pg_replication_origin_drop", .f = .pg_replication_origin_drop },
    .{ .name = "pg_replication_origin_oid", .f = .pg_replication_origin_oid },
};

/// The built-in of an (unqualified or pg_catalog-qualified) call name.
pub fn lookup(name: []const u8) ?Fn {
    if (types.NameMap(Fn, "f", entries).get(name)) |f| return f;
    return functions_types.lookup(name);
}

/// A field of a built-in's record result (its pg_proc OUT parameters).
pub const RecordField = sequence_data.ParameterField;


/// The OUT parameters of the built-ins returning a record whose fields
/// bind by name ((f()).*, f().field) and become the columns in FROM.
pub fn recordFields(f: Fn) ?[]const RecordField {
    const text_array = comptime types.arrayType(.text).?;
    return switch (f) {
        .pg_identify_object => &.{ .{ .name = "type", .ty = .text }, .{ .name = "schema", .ty = .text }, .{ .name = "name", .ty = .text }, .{ .name = "identity", .ty = .text } },
        .pg_identify_object_as_address => &.{ .{ .name = "type", .ty = .text }, .{ .name = "object_names", .ty = text_array }, .{ .name = "object_args", .ty = text_array } },
        .pg_get_object_address => &.{ .{ .name = "classid", .ty = .oid }, .{ .name = "objid", .ty = .oid }, .{ .name = "objsubid", .ty = .int4 } },
        .pg_split_walfile_name => &.{ .{ .name = "segment_number", .ty = .numeric }, .{ .name = "timeline_id", .ty = .int8 } },
        .pg_walfile_name_offset => &.{ .{ .name = "file_name", .ty = .text }, .{ .name = "file_offset", .ty = .int4 } },
        .pg_sequence_parameters => &sequence_data.parameter_fields,
        .pg_stat_file, .pg_control_checkpoint, .pg_control_init, .pg_control_recovery, .pg_control_system => server_sets.recordFields(serverRecord(f).?),
        else => null,
    };
}

/// The server_sets.sig record a built-in returns.
pub fn serverRecord(f: Fn) ?server_sets.Record {
    return switch (f) {
        .pg_stat_file => .stat_file,
        .pg_control_checkpoint => .checkpoint,
        .pg_control_init => .init,
        .pg_control_recovery => .recovery,
        .pg_control_system => .system,
        else => null,
    };
}

/// The Fn of a bound call node.
pub fn of(n: *const ast.Node) Fn {
    return @enumFromInt(@as(u8, @truncate(@as(u64, @bitCast(n.integer)))));
}

/// pg_proc.provolatile of each built-in ('i', 's', 'v'); quote_nullable
/// is 's' over anything but text (binder).
pub fn volatility(f: Fn) u8 {
    return switch (f) {
        .format, .array_to_json, .txid_current, .txid_current_if_assigned, .pg_current_xact_id, .pg_current_xact_id_if_assigned => 's',
        .random, .random_normal, .setseed, .gen_random_uuid, .uuidv7, .pg_sleep, .pg_sleep_for, .pg_sleep_until, .timeofday => 'v',
        .gen_random_bytes, .gen_salt, .uuid_generate_v1, .uuid_generate_v1mc, .uuid_generate_v4, .set_limit => 'v',
        // Read by no one until its column is: stable, so an unread one is
        // not evaluated, and never folded.
        .lost_column => 's',
        .show_limit, .similarity_op => 's',
        .pg_get_sequence_data, .pg_sequence_last_value => 'v',
        .pg_input_is_valid, .pg_input_error_info, .getdatabaseencoding, .pg_column_size, .pg_column_compression, .record_send => 's',
        .ts_rewrite => 'v',
        .pg_notification_queue_usage, .pg_listening_channels, .pg_table_size, .pg_relation_size, .pg_total_relation_size, .pg_indexes_size => 'v',
        .pg_opfamily_is_visible, .pg_opclass_is_visible, .pg_operator_is_visible, .pg_conversion_is_visible,
        .pg_ts_config_is_visible, .pg_ts_dict_is_visible, .pg_ts_parser_is_visible, .pg_ts_template_is_visible,
        .pg_statistics_obj_is_visible, .pg_collation_is_visible, .pg_char_to_encoding, .pg_basetype => 's',
        .pg_current_snapshot, .txid_current_snapshot => 's',
        .pg_xact_status, .txid_status => 'v',
        .pg_walfile_name_offset => 'v',
        // pg_proc.dat: provolatile 's'; recordFields' FROM expansion and
        // field selection read stable or volatile calls.
        .pg_split_walfile_name, .pg_sequence_parameters => 's',
        .pg_relation_is_updatable, .pg_column_is_updatable => 's',
        .pg_tablespace_databases => 's',
        .pg_current_logfile, .pg_read_file, .pg_read_binary_file => 'v',
        .pg_stat_file, .pg_control_checkpoint, .pg_control_init, .pg_control_recovery, .pg_control_system => 'v',
        .pg_log_backend_memory_contexts, .pg_replication_origin_create, .pg_replication_origin_drop => 'v',
        .pg_replication_origin_oid, .pg_column_toast_chunk_id, .index_position => 's',
        .pg_settings_get_flags, .pg_describe_object, .pg_get_statisticsobjdef, .pg_get_acl, .pg_identify_object, .pg_identify_object_as_address, .pg_get_object_address, .pg_event_trigger_table_rewrite_oid, .pg_event_trigger_table_rewrite_reason => 's',
        else => 'i',
    };
}

pub fn funcOf(volatility_code: u8) ast.Func {
    return switch (volatility_code) {
        'i' => .builtin_immutable,
        's' => .builtin_stable,
        else => .builtin_volatile,
    };
}

// ---- pure kernels -------------------------------------------------------

/// Appends to a caller-owned buffer (TextCapacity beyond).
pub const Out = strings.Out;

const hex_digits = "0123456789abcdef";

pub fn hexEncode(bytes: []const u8, out: *Out) Error!void {
    for (bytes) |byte| {
        try out.byte(hex_digits[byte >> 4]);
        try out.byte(hex_digits[byte & 15]);
    }
}

const base64_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// pg_base64_encode: a newline after every 76 output characters.
pub fn base64Encode(bytes: []const u8, out: *Out) Error!void {
    var buf: u32 = 0;
    var pos: i32 = 2;
    var line: usize = 0;
    for (bytes) |byte| {
        buf |= @as(u32, byte) << @intCast(pos * 8);
        pos -= 1;
        if (pos < 0) {
            try out.byte(base64_chars[(buf >> 18) & 0x3f]);
            try out.byte(base64_chars[(buf >> 12) & 0x3f]);
            try out.byte(base64_chars[(buf >> 6) & 0x3f]);
            try out.byte(base64_chars[buf & 0x3f]);
            line += 4;
            pos = 2;
            buf = 0;
        }
        if (line >= 76) {
            try out.byte('\n');
            line = 0;
        }
    }
    if (pos != 2) {
        try out.byte(base64_chars[(buf >> 18) & 0x3f]);
        try out.byte(base64_chars[(buf >> 12) & 0x3f]);
        try out.byte(if (pos == 0) base64_chars[(buf >> 6) & 0x3f] else '=');
        try out.byte('=');
    }
}

/// esc_encode: \ooo for NUL and high-bit bytes, \\ for a backslash.
pub fn escapeEncode(bytes: []const u8, out: *Out) Error!void {
    for (bytes) |c| {
        if (c == 0 or c >= 0x80) {
            try out.byte('\\');
            try out.byte('0' + (c >> 6));
            try out.byte('0' + ((c >> 3) & 7));
            try out.byte('0' + (c & 7));
        } else if (c == '\\') {
            try out.append("\\\\");
        } else try out.byte(c);
    }
}

/// Why a decode failed (the binder-independent message of each case).
pub const DecodeFailure = union(enum) {
    none,
    hex_digit: u8,
    hex_odd,
    base64_symbol: u8,
    base64_equals,
    base64_end,
    escape,
};

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn space(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}

/// hex_decode_safe.
pub fn hexDecode(text: []const u8, out: *Out, failure: *DecodeFailure) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        if (space(text[at])) {
            at += 1;
            continue;
        }
        const high = hexValue(text[at]) orelse {
            failure.* = .{ .hex_digit = text[at] };
            return error.InvalidParameterValue;
        };
        at += 1;
        if (at >= text.len) {
            failure.* = .hex_odd;
            return error.InvalidParameterValue;
        }
        const low = hexValue(text[at]) orelse {
            failure.* = .{ .hex_digit = text[at] };
            return error.InvalidParameterValue;
        };
        at += 1;
        try out.byte((high << 4) | low);
    }
}

fn base64Value(c: u8) ?u8 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

/// pg_base64_decode.
pub fn base64Decode(text: []const u8, out: *Out, failure: *DecodeFailure) Error!void {
    var buf: u32 = 0;
    var pos: u8 = 0;
    var end: u8 = 0;
    for (text) |c| {
        if (space(c)) continue;
        var b: u32 = 0;
        if (c == '=') {
            if (end == 0) {
                if (pos == 2) {
                    end = 1;
                } else if (pos == 3) {
                    end = 2;
                } else {
                    failure.* = .base64_equals;
                    return error.InvalidParameterValue;
                }
            }
        } else {
            b = base64Value(c) orelse {
                failure.* = .{ .base64_symbol = c };
                return error.InvalidParameterValue;
            };
        }
        buf = (buf << 6) +% b;
        pos += 1;
        if (pos == 4) {
            try out.byte(@truncate(buf >> 16));
            if (end == 0 or end > 1) try out.byte(@truncate(buf >> 8));
            if (end == 0 or end > 2) try out.byte(@truncate(buf));
            buf = 0;
            pos = 0;
        }
    }
    if (pos != 0) {
        failure.* = .base64_end;
        return error.InvalidParameterValue;
    }
}

/// esc_decode.
pub fn escapeDecode(text: []const u8, out: *Out, failure: *DecodeFailure) Error!void {
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] != '\\') {
            try out.byte(text[at]);
            at += 1;
        } else if (at + 3 < text.len and text[at + 1] >= '0' and text[at + 1] <= '3' and
            text[at + 2] >= '0' and text[at + 2] <= '7' and text[at + 3] >= '0' and text[at + 3] <= '7')
        {
            try out.byte(((text[at + 1] - '0') << 6) | ((text[at + 2] - '0') << 3) | (text[at + 3] - '0'));
            at += 4;
        } else if (at + 1 < text.len and text[at + 1] == '\\') {
            try out.byte('\\');
            at += 2;
        } else {
            failure.* = .escape;
            return error.InvalidTextRepresentation;
        }
    }
}

pub const Encoding = enum { hex, base64, escape };

/// pg_find_encoding (case-insensitive names).
pub fn encodingOf(name: []const u8) ?Encoding {
    if (types.keyword(name, "hex")) return .hex;
    if (types.keyword(name, "base64")) return .base64;
    if (types.keyword(name, "escape")) return .escape;
    return null;
}

pub const HashKind = enum { md5, sha224, sha256, sha384, sha512 };

/// The digest of `bytes` into `out` (its length).
pub fn digest(kind: HashKind, bytes: []const u8, out: *[64]u8) usize {
    const hash = std.crypto.hash;
    switch (kind) {
        .md5 => {
            hash.Md5.hash(bytes, out[0..16], .{});
            return 16;
        },
        .sha224 => {
            hash.sha2.Sha224.hash(bytes, out[0..28], .{});
            return 28;
        },
        .sha256 => {
            hash.sha2.Sha256.hash(bytes, out[0..32], .{});
            return 32;
        },
        .sha384 => {
            hash.sha2.Sha384.hash(bytes, out[0..48], .{});
            return 48;
        },
        .sha512 => {
            hash.sha2.Sha512.hash(bytes, out[0..64], .{});
            return 64;
        },
    }
}

/// Days between the Gregorian (1582-10-15) and PostgreSQL (2000-01-01)
/// epochs, and between the Unix and PostgreSQL epochs.
const gregorian_days: i64 = 2451545 - 2299161;
const unix_days: i64 = 2451545 - 2440588;
const usecs_per_day: i64 = 86400 * 1000000;

/// uuid_extract_version: the version of an RFC 9562 variant UUID.
pub fn uuidVersion(id: *const [16]u8) ?i64 {
    if (id[8] & 0xc0 != 0x80) return null;
    return id[6] >> 4;
}

/// uuid_extract_timestamp: versions 1 and 7 (PostgreSQL-epoch us).
pub fn uuidTimestamp(id: *const [16]u8) ?i64 {
    if (id[8] & 0xc0 != 0x80) return null;
    switch (id[6] >> 4) {
        1 => {
            const tms: u64 = (@as(u64, id[0]) << 24) + (@as(u64, id[1]) << 16) + (@as(u64, id[2]) << 8) + @as(u64, id[3]) +
                (@as(u64, id[4]) << 40) + (@as(u64, id[5]) << 32) + (@as(u64, id[6] & 0xf) << 56) + (@as(u64, id[7]) << 48);
            return @as(i64, @intCast(tms / 10)) - gregorian_days * usecs_per_day;
        },
        7 => {
            var tms: u64 = 0;
            for (id[0..6]) |byte| tms = (tms << 8) | byte;
            return @as(i64, @intCast(tms * 1000)) - unix_days * usecs_per_day;
        },
        else => return null,
    }
}

/// generate_uuidv7 at `ns` nanoseconds since the Unix epoch, with the
/// 12-bit sub-millisecond fraction (RFC 9562 method 3) and 64 random bits.
pub fn uuidV7(ns: i64, random_tail: *const [8]u8) [16]u8 {
    return uuidV7At(@divFloor(ns, 1000000), @mod(ns, 1000000), random_tail);
}

/// generate_uuidv7(unix_ts_ms, sub_ms): the millisecond and its
/// nanoseconds apart, so dates past 2262 (an i64 of nanoseconds) fit.
pub fn uuidV7At(unix_ms: i64, sub_ms_ns: i64, random_tail: *const [8]u8) [16]u8 {
    var id: [16]u8 = undefined;
    const ms: u64 = @bitCast(unix_ms);
    for (0..6) |index| id[index] = @truncate(ms >> @intCast(8 * (5 - index)));
    const fraction: u32 = @intCast(@divFloor(sub_ms_ns * 4096, 1000000));
    id[6] = @truncate(fraction >> 8);
    id[7] = @truncate(fraction);
    @memcpy(id[8..16], random_tail);
    id[6] = (id[6] & 0x0f) | 0x70;
    id[8] = (id[8] & 0x3f) | 0x80;
    return id;
}

/// gen_random_uuid: version 4 over 16 random bytes.
pub fn uuidV4(random_bytes: *const [16]u8) [16]u8 {
    var id = random_bytes.*;
    id[6] = (id[6] & 0x0f) | 0x40;
    id[8] = (id[8] & 0x3f) | 0x80;
    return id;
}

/// Minimum step of uuidv7's monotonic clock (SUBMS_MINIMAL_STEP_NS with
/// 12 sub-millisecond bits).
pub const uuidv7_step_ns: i64 = 1000000 / 4096;

/// One format() conversion: %[n$][-][width | * | *n$](s|I|L).
pub const Spec = struct {
    argpos: i32 = -1,
    widthpos: i32 = -1,
    minus: bool = false,
    width: i32 = 0,
    conversion: u8 = 's',
    /// Bytes consumed after the '%'.
    len: usize = 0,
};

pub const FormatFailure = enum { none, unterminated, argument_zero, width_dollar, number_range, specifier };

fn parseDigits(text: []const u8, at: *usize, value: *i32, failure: *FormatFailure) Error!bool {
    var found = false;
    var number: i32 = 0;
    while (at.* < text.len and text[at.*] >= '0' and text[at.*] <= '9') {
        const digit: i32 = text[at.*] - '0';
        const scaled = @mulWithOverflow(number, 10);
        const summed = @addWithOverflow(scaled[0], digit);
        if (scaled[1] != 0 or summed[1] != 0) {
            failure.* = .number_range;
            return error.NumericValueOutOfRange;
        }
        number = summed[0];
        try advance(text, at, failure);
        found = true;
    }
    value.* = number;
    return found;
}

fn advance(text: []const u8, at: *usize, failure: *FormatFailure) Error!void {
    at.* += 1;
    if (at.* >= text.len) {
        failure.* = .unterminated;
        return error.InvalidParameterValue;
    }
}

/// text_format_parse_format plus the conversion character check; `text`
/// starts just after the '%' (not "%%").
pub fn parseSpec(text: []const u8, failure: *FormatFailure) Error!Spec {
    var spec: Spec = .{};
    var at: usize = 0;
    var number: i32 = 0;
    const done = blk: {
        if (try parseDigits(text, &at, &number, failure)) {
            if (text[at] != '$') {
                spec.width = number;
                break :blk true;
            }
            spec.argpos = number;
            if (number == 0) {
                failure.* = .argument_zero;
                return error.InvalidParameterValue;
            }
            try advance(text, &at, failure);
        }
        break :blk false;
    };
    if (!done) {
        while (text[at] == '-') {
            spec.minus = true;
            try advance(text, &at, failure);
        }
        if (text[at] == '*') {
            try advance(text, &at, failure);
            if (try parseDigits(text, &at, &number, failure)) {
                if (text[at] != '$') {
                    failure.* = .width_dollar;
                    return error.InvalidParameterValue;
                }
                spec.widthpos = number;
                if (number == 0) {
                    failure.* = .argument_zero;
                    return error.InvalidParameterValue;
                }
                try advance(text, &at, failure);
            } else spec.widthpos = 0;
        } else if (try parseDigits(text, &at, &number, failure)) spec.width = number;
    }
    spec.conversion = text[at];
    if (spec.conversion != 's' and spec.conversion != 'I' and spec.conversion != 'L') {
        failure.* = .specifier;
        return error.InvalidParameterValue;
    }
    spec.len = at + 1;
    return spec;
}

/// text_format_append_string: pads to `width` characters.
pub fn appendPadded(out: *Out, text: []const u8, minus: bool, width_in: i32) Error!void {
    if (width_in == 0) return out.append(text);
    var width: i64 = width_in;
    var left = minus;
    if (width < 0) {
        left = true;
        if (width_in == std.math.minInt(i32)) return error.NumericValueOutOfRange;
        width = -width;
    }
    var length: i64 = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) length += 1;
    }
    if (left) try out.append(text);
    var pad = width - length;
    while (pad > 0) : (pad -= 1) try out.byte(' ');
    if (!left) try out.append(text);
}

/// The 22P02 / 22003 of pg_strtoint32 over a width argument's text.
pub fn parseWidth(text: []const u8) Error!i32 {
    var at: usize = 0;
    while (at < text.len and space(text[at])) at += 1;
    var negative = false;
    if (at < text.len and (text[at] == '-' or text[at] == '+')) {
        negative = text[at] == '-';
        at += 1;
    }
    if (at == text.len or text[at] < '0' or text[at] > '9') return error.InvalidTextRepresentation;
    var number: i64 = 0;
    while (at < text.len and text[at] >= '0' and text[at] <= '9') : (at += 1) {
        number = number * 10 + (text[at] - '0');
        if (number > 2147483648) return error.NumericValueOutOfRange;
    }
    while (at < text.len and space(text[at])) at += 1;
    if (at != text.len) return error.InvalidTextRepresentation;
    if (negative) number = -number;
    if (number > std.math.maxInt(i32) or number < std.math.minInt(i32)) return error.NumericValueOutOfRange;
    return @intCast(number);
}

/// C's "%g" (six significant digits, trailing zeros removed, an exponent
/// below 1e-4 or from 1e6), for messages that print a double that way.
pub fn formatG(value: f64, out: *[32]u8) []const u8 {
    if (value != value) return "nan";
    if (std.math.isInf(value)) return if (value < 0) "-inf" else "inf";
    if (value == 0) return if (std.math.signbit(value)) "-0" else "0";
    var scientific: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&scientific, "{e:.5}", .{value}) catch return "?";
    const e_at = std.mem.indexOfScalar(u8, text, 'e') orelse return "?";
    const exponent = std.fmt.parseInt(i32, text[e_at + 1 ..], 10) catch return "?";
    if (exponent < -4 or exponent >= 6) {
        var mantissa = text[0..e_at];
        if (std.mem.indexOfScalar(u8, mantissa, '.') != null) {
            while (mantissa[mantissa.len - 1] == '0') mantissa = mantissa[0 .. mantissa.len - 1];
            if (mantissa[mantissa.len - 1] == '.') mantissa = mantissa[0 .. mantissa.len - 1];
        }
        const sign: u8 = if (exponent < 0) '-' else '+';
        return std.fmt.bufPrint(out, "{s}e{c}{d:0>2}", .{ mantissa, sign, @abs(exponent) }) catch "?";
    }
    const decimals: usize = @intCast(@max(0, 5 - exponent));
    const fixed = (switch (decimals) {
        0 => std.fmt.bufPrint(out, "{d:.0}", .{value}),
        1 => std.fmt.bufPrint(out, "{d:.1}", .{value}),
        2 => std.fmt.bufPrint(out, "{d:.2}", .{value}),
        3 => std.fmt.bufPrint(out, "{d:.3}", .{value}),
        4 => std.fmt.bufPrint(out, "{d:.4}", .{value}),
        5 => std.fmt.bufPrint(out, "{d:.5}", .{value}),
        6 => std.fmt.bufPrint(out, "{d:.6}", .{value}),
        7 => std.fmt.bufPrint(out, "{d:.7}", .{value}),
        8 => std.fmt.bufPrint(out, "{d:.8}", .{value}),
        else => std.fmt.bufPrint(out, "{d:.9}", .{value}),
    }) catch return "?";
    var len = fixed.len;
    if (std.mem.indexOfScalar(u8, fixed, '.') != null) {
        while (out[len - 1] == '0') len -= 1;
        if (out[len - 1] == '.') len -= 1;
    }
    return out[0..len];
}

/// array_to_json(anyarray, true): a line feed and a space after every
/// separator of the outermost dimension (array_dim_to_json).
pub fn prettyArray(json: []const u8, out: *Out) Error!void {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (json) |c| {
        try out.byte(c);
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') quoted = false;
            continue;
        }
        switch (c) {
            '"' => quoted = true,
            '[', '{' => depth += 1,
            ']', '}' => depth -|= 1,
            ',' => if (depth == 1) try out.append("\n "),
            else => {},
        }
    }
}

// ---- evaluation -----------------------------------------------------------

pub fn Eval(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    const Io = value_module.Io(config);
    const J = Io.Documents;
    const JB = json_build.JsonBuild(config);
    const NOps = numeric.Ops(config.numeric_digits);
    return struct {
        fn node(ctx: *const E.Context, id: u16) *const ast.Node {
            return &ctx.pool.nodes[id];
        }

        /// pg_settings_get_flags: the reported GUC_* flags of a parameter
        /// as text[] ('{}' without any), NULL for no such parameter.
        fn settingsFlags(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 1) return .null_value;
            const entry = guc_flags.find(textOf(&cells[0])) orelse return .null_value;
            const count: u32 = @popCount(entry.flags);
            var shape: array_module.Shape = .{ .element = .text, .ndim = if (count == 0) 0 else 1 };
            shape.dims[0] = count;
            var out: V.Text = .{};
            var writer = try V.Arrays.Writer.begin(&out, &shape);
            for (guc_flags.flag_names, 0..) |flag, bit| {
                if (entry.flags & (@as(u8, 1) << @intCast(bit)) == 0) continue;
                const element = try E.textCell(flag);
                try writer.append(&element);
            }
            return .{ .array = out };
        }

        /// pg_describe_object(classid, objid, objsubid): the catalog's
        /// getObjectDescription text, NULL for an unknown object.
        fn describeObject(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 3) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            if (cells[0].integer < 0 or cells[0].integer > 0xffffffff or cells[1].integer < 0 or cells[1].integer > 0xffffffff) return .null_value;
            var buffer: [@max(config.text_bytes, 2048)]u8 = undefined;
            const length = (try text_fn(hook.ptr, .object_description, @intCast(cells[1].integer), @intCast(cells[0].integer), @intCast(std.math.clamp(cells[2].integer, -0x80000000, 0x7fffffff)), &buffer)) orelse return .null_value;
            return .{ .text = try Io.textIn(buffer[0..length], ctx.session) };
        }

        /// pg_get_statisticsobjdef(oid): the statistics object's CREATE
        /// STATISTICS command; NULL for an OID that names none.
        fn statisticsDefinition(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 1) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            if (cells[0].integer < 0 or cells[0].integer > 0xffffffff) return .null_value;
            var buffer: [@max(config.text_bytes, 2048)]u8 = undefined;
            const length = (try text_fn(hook.ptr, .statistics_definition, @intCast(cells[0].integer), 0, 0, &buffer)) orelse return .null_value;
            return .{ .text = try Io.textIn(buffer[0..length], ctx.session) };
        }

        /// pg_get_acl(classid, objid, objsubid): the object's stored ACL
        /// (a column's for objsubid > 0 of a relation), NULL for an object
        /// without one or none at all.
        fn objectAcl(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 3) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            if (cells[0].integer < 0 or cells[0].integer > 0xffffffff or cells[1].integer < 0 or cells[1].integer > 0xffffffff) return .null_value;
            var buffer: [@max(config.text_bytes, 2048)]u8 = undefined;
            const length = (try text_fn(hook.ptr, .object_acl, @intCast(cells[1].integer), @intCast(cells[0].integer), @intCast(std.math.clamp(cells[2].integer, -0x80000000, 0x7fffffff)), &buffer)) orelse return .null_value;
            return .{ .array = try Io.textIn(buffer[0..length], ctx.session) };
        }

        /// pg_identify_object(_as_address)(classid, objid, objsubid): the
        /// catalog's identity fields (type, schema, name, identity; or
        /// type, object_names, object_args) as a record; NULL fields for an
        /// unknown object.
        fn identifyObject(ctx: *const E.Context, n: *const ast.Node, address: bool) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 3) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            var buffer: [@max(config.text_bytes, 2048)]u8 = undefined;
            var parts: [6][]const u8 = @splat("");
            var known = false;
            if (cells[0].integer >= 0 and cells[0].integer <= 0xffffffff and cells[1].integer >= 0 and cells[1].integer <= 0xffffffff) {
                if (try text_fn(hook.ptr, .object_identity, @intCast(cells[1].integer), @intCast(cells[0].integer), @intCast(std.math.clamp(cells[2].integer, -0x80000000, 0x7fffffff)), &buffer)) |length| {
                    var split = std.mem.splitScalar(u8, buffer[0..length], 0);
                    for (&parts) |*part| part.* = split.next() orelse "";
                    known = true;
                }
            }
            // An undefined object keeps its class's type (getObjectTypeDescription
            // with missing_ok); the other fields are NULL.
            const missing_type: ?[]const u8 = if (known) null else undefinedObjectType(cells[0].integer, cells[2].integer);
            const fields = recordFields(if (address) .pg_identify_object_as_address else .pg_identify_object).?;
            // Every field first: a long one takes value memory, which an
            // open record builder must not share.
            var values: [4]V.Cell = @splat(.null_value);
            if (known) values[0] = .{ .text = try Io.textIn(parts[0], ctx.session) } else if (missing_type) |name| values[0] = try E.textCell(name);
            if (known) {
                if (address) {
                    for (values[1..3], [_][]const u8{ parts[4], parts[5] }) |*value, list| value.* = try textArray(list, ctx.session);
                } else for (values[1..4], parts[1..4]) |*value, part| {
                    if (part.len != 0) value.* = .{ .text = try Io.textIn(part, ctx.session) };
                }
            }
            var out: V.Text = .{};
            var builder = try Io.recordBuilder(&out, types.record_oid, ctx.session);
            for (values[0..if (address) 3 else 4], 0..) |*value, index| try builder.append(types.dataTypeOf(fields[index].ty), -1, value);
            try Io.finishRecord(&builder, ctx.session);
            return .{ .record = out };
        }

        /// getObjectTypeDescription of an object that does not exist, by
        /// its catalog (objectaddress.c's fallbacks); null for a class
        /// that is not a catalog.
        fn undefinedObjectType(classid: i64, sub: i64) ?[]const u8 {
            return switch (classid) {
                1259 => if (sub != 0) "table column" else "relation",
                1255 => "routine",
                1247 => "type",
                2605 => "cast",
                3456 => "collation",
                2606 => "constraint",
                2607 => "conversion",
                2604 => "default value",
                2612 => "language",
                2613 => "large object",
                2617 => "operator",
                2616 => "operator class",
                2753 => "operator family",
                2601 => "access method",
                2602 => "operator of access method",
                2603 => "function of access method",
                2618 => "rule",
                2620 => "trigger",
                2615 => "schema",
                3381 => "statistics object",
                3601 => "text search parser",
                3600 => "text search dictionary",
                3764 => "text search template",
                3602 => "text search configuration",
                1260 => "role",
                1261 => "role membership",
                1262 => "database",
                1213 => "tablespace",
                2328 => "foreign-data wrapper",
                1417 => "server",
                1418 => "user mapping",
                826 => "default acl",
                3079 => "extension",
                3466 => "event trigger",
                6243 => "parameter ACL",
                3256 => "policy",
                6104 => "publication",
                6237 => "publication namespace",
                6106 => "publication relation",
                6100 => "subscription",
                3576 => "transform",
                else => null,
            };
        }

        /// A text[] of the 0x1f-separated elements (empty: no elements).
        fn textArray(list: []const u8, session: *const value_module.Session) Error!V.Cell {
            var count: u32 = 0;
            if (list.len != 0) count = @intCast(std.mem.count(u8, list, "\x1f") + 1);
            var shape: array_module.Shape = .{ .element = .text, .ndim = if (count == 0) 0 else 1 };
            shape.dims[0] = count;
            var out: V.Text = .{};
            var writer = try Io.arrayWriter(&out, &shape, session);
            if (count != 0) {
                var split = std.mem.splitScalar(u8, list, 0x1f);
                while (split.next()) |item| {
                    const element = try E.textCell(item);
                    try writer.append(&element);
                }
            }
            try Io.finishArray(&writer, session);
            return .{ .array = out };
        }

        /// pg_get_object_address(type, object_names, object_args): the
        /// record (classid, objid, objsubid). NULL list elements are 22004.
        fn objectAddress(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 3) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            var buffer: [@max(config.text_bytes, 2048)]u8 = undefined;
            var length: usize = 2;
            const object_type = textOf(&cells[0]);
            if (object_type.len + 3 > buffer.len) return error.TextCapacity;
            @memcpy(buffer[length..][0..object_type.len], object_type);
            length += object_type.len;
            buffer[length] = 0;
            length += 1;
            for (cells[1..3], 0..) |*list, which| {
                var reader = V.Arrays.Reader.init(list.array.slice());
                var element: V.Cell = .null_value;
                var count: usize = 0;
                while (reader.next(&element)) {
                    if (element == .null_value) {
                        if (ctx.session.report) |report| _ = report.begin(error.NullValueNotAllowed).message("name or argument lists may not contain nulls", .{});
                        return error.NullValueNotAllowed;
                    }
                    const item = textOf(&element);
                    if (length + item.len + 1 > buffer.len or count == 255) return error.TextCapacity;
                    @memcpy(buffer[length..][0..item.len], item);
                    length += item.len;
                    buffer[length] = 0;
                    length += 1;
                    count += 1;
                }
                buffer[which] = @intCast(count);
            }
            const answer = (try text_fn(hook.ptr, .object_address, @intCast(length), 0, 0, &buffer)) orelse return .null_value;
            if (answer != 12) return error.UnsupportedStatement;
            var out: V.Text = .{};
            var builder = try V.Records.Builder.begin(&out, types.record_oid);
            const classid: V.Cell = .{ .integer = std.mem.readInt(u32, buffer[0..4], .little) };
            const objid: V.Cell = .{ .integer = std.mem.readInt(u32, buffer[4..8], .little) };
            const objsubid: V.Cell = .{ .integer = std.mem.readInt(i32, buffer[8..12], .little) };
            try builder.append(types.dataTypeOf(.oid), -1, &classid);
            try builder.append(types.dataTypeOf(.oid), -1, &objid);
            try builder.append(types.dataTypeOf(.int4), -1, &objsubid);
            return .{ .record = out };
        }

        fn textOf(cell: *const V.Cell) []const u8 {
            return switch (cell.*) {
                .bpchar => |*value| value.slice(),
                .bytea => |*value| value.slice(),
                // boolout (format's %s / %L of a boolean argument).
                .boolean => |flag| if (flag) "t" else "f",
                else => cell.text.slice(),
            };
        }

        fn textResult(out: *const Out) V.Cell {
            var text: V.Text = .{ .len = out.len };
            @memcpy(text.bytes[0..out.len], out.bytes[0..out.len]);
            return .{ .text = text };
        }

        fn byteaResult(out: *const Out) V.Cell {
            var text: V.Text = .{ .len = out.len };
            @memcpy(text.bytes[0..out.len], out.bytes[0..out.len]);
            return .{ .bytea = text };
        }

        /// wal_segment_size (a server constant; guc_catalog's 16MB) and
        /// XLogSegmentsPerXLogId for it.
        const wal_segment_size: u64 = 16 * 1024 * 1024;
        const wal_segments_per_id: u64 = 0x100000000 / wal_segment_size;

        /// pg_split_walfile_name(text): a WAL file name's segment number
        /// and timeline (XLogFromFileName); 22023 unless the name is 24
        /// hexadecimal digits (IsXLogFileName, either case).
        fn splitWalfileName(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 1) return .null_value;
            const name = (try E.toText(&cells[0], false, ctx.session)).text;
            const text = name.slice();
            var valid = text.len == 24;
            if (valid) for (text) |byte| {
                if (!std.ascii.isHex(byte)) valid = false;
            };
            if (!valid) return describe(ctx, error.InvalidParameterValue, "invalid WAL file name \"{s}\"", .{text});
            const timeline = std.fmt.parseInt(u64, text[0..8], 16) catch unreachable;
            const log = std.fmt.parseInt(u64, text[8..16], 16) catch unreachable;
            const seg = std.fmt.parseInt(u64, text[16..24], 16) catch unreachable;
            const segno: i64 = @bitCast(log *% wal_segments_per_id +% seg);
            var out: V.Text = .{};
            var builder = try V.Records.Builder.begin(&out, types.record_oid);
            const number: V.Cell = .{ .numeric = NOps.fromInt(segno) };
            const tli: V.Cell = .{ .integer = @intCast(timeline) };
            try builder.append(types.dataTypeOf(.numeric), -1, &number);
            try builder.append(types.dataTypeOf(.int8), -1, &tli);
            return .{ .record = out };
        }

        /// pg_walfile_name_offset(pg_lsn): the WAL file name holding the
        /// location on timeline 1 (XLogFileName) and the byte offset in it.
        fn walfileNameOffset(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 1 or cells[0] != .pg_lsn) return .null_value;
            const location: u64 = cells[0].pg_lsn;
            const segno = location / wal_segment_size;
            var name: [24]u8 = undefined;
            _ = std.fmt.bufPrint(&name, "{X:0>8}{X:0>8}{X:0>8}", .{ @as(u64, 1), segno / wal_segments_per_id, segno % wal_segments_per_id }) catch unreachable;
            var out: V.Text = .{};
            var builder = try V.Records.Builder.begin(&out, types.record_oid);
            const file: V.Cell = try E.textCell(&name);
            const offset: V.Cell = .{ .integer = @intCast(location % wal_segment_size) };
            try builder.append(types.dataTypeOf(.text), -1, &file);
            try builder.append(types.dataTypeOf(.int4), -1, &offset);
            return .{ .record = out };
        }

        /// gist_translate_cmptype_common(int4): the GiST strategy number
        /// of a CompareType (cmptype.h, stratnum.h); InvalidStrategy (0)
        /// for the others.
        fn gistStrategy(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 1) return .null_value;
            const strategy: i64 = switch (cells[0].integer) {
                3 => 18, // COMPARE_EQ: RTEqualStrategyNumber
                1 => 20, // COMPARE_LT: RTLessStrategyNumber
                2 => 21, // COMPARE_LE: RTLessEqualStrategyNumber
                5 => 22, // COMPARE_GT: RTGreaterStrategyNumber
                4 => 23, // COMPARE_GE: RTGreaterEqualStrategyNumber
                7 => 3, // COMPARE_OVERLAP: RTOverlapStrategyNumber
                8 => 8, // COMPARE_CONTAINED_BY: RTContainedByStrategyNumber
                else => 0,
            };
            return .{ .integer = strategy };
        }

        /// void_out's empty text.
        fn voidCell() V.Cell {
            return .{ .text = .{} };
        }

        fn describe(ctx: *const E.Context, err: Error, comptime format_text: []const u8, args: anytype) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format_text, args);
            return err;
        }

        /// erf/erfc and the float8 / bool aggregate transition functions
        /// (float.c float8_accum, float8_regr_accum, float8_combine,
        /// float8_regr_combine; bool.c booland/boolor_statefunc). All strict.
        noinline fn aggregateSupport(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            switch (f) {
                .booland_statefunc => return .{ .boolean = cells[0].boolean and cells[1].boolean },
                .boolor_statefunc => return .{ .boolean = cells[0].boolean or cells[1].boolean },
                else => {},
            }
            const regr = f == .float8_regr_accum or f == .float8_regr_combine;
            const width: usize = if (regr) 6 else 3;
            const name: []const u8 = switch (f) {
                .float8_accum => "float8_accum",
                .float8_regr_accum => "float8_regr_accum",
                .float8_combine => "float8_combine",
                else => "float8_regr_combine",
            };
            var t: [6]f64 = undefined;
            try float8State(ctx, &cells[0], width, name, &t);
            var out: [6]f64 = t;
            switch (f) {
                .float8_accum => {
                    const value = cells[1].float8;
                    out[0] = t[0] + 1.0;
                    out[1] = t[1] + value;
                    if (t[0] > 0.0) {
                        const tmp = value * out[0] - out[1];
                        out[2] = t[2] + tmp * tmp / (out[0] * t[0]);
                        if (std.math.isInf(out[1]) or std.math.isInf(out[2])) {
                            if (!std.math.isInf(t[1]) and !std.math.isInf(value)) return error.NumericValueOutOfRange;
                            out[2] = std.math.nan(f64);
                        }
                    } else if (std.math.isNan(value) or std.math.isInf(value)) out[2] = std.math.nan(f64);
                },
                .float8_regr_accum => {
                    const y = cells[1].float8;
                    const x = cells[2].float8;
                    out[0] = t[0] + 1.0;
                    out[1] = t[1] + x;
                    out[3] = t[3] + y;
                    if (t[0] > 0.0) {
                        const tmp_x = x * out[0] - out[1];
                        const tmp_y = y * out[0] - out[3];
                        const scale = 1.0 / (out[0] * t[0]);
                        out[2] = t[2] + tmp_x * tmp_x * scale;
                        out[4] = t[4] + tmp_y * tmp_y * scale;
                        out[5] = t[5] + tmp_x * tmp_y * scale;
                        if (std.math.isInf(out[1]) or std.math.isInf(out[2]) or std.math.isInf(out[3]) or std.math.isInf(out[4]) or std.math.isInf(out[5])) {
                            if ((std.math.isInf(out[1]) and !std.math.isInf(t[1]) and !std.math.isInf(x)) or
                                (std.math.isInf(out[3]) and !std.math.isInf(t[3]) and !std.math.isInf(y)) or
                                (std.math.isInf(out[2]) and !std.math.isInf(t[2])) or
                                (std.math.isInf(out[4]) and !std.math.isInf(t[4])) or
                                (std.math.isInf(out[5]) and !std.math.isInf(t[5]))) return error.NumericValueOutOfRange;
                            if (std.math.isInf(out[2])) out[2] = std.math.nan(f64);
                            if (std.math.isInf(out[4])) out[4] = std.math.nan(f64);
                            if (std.math.isInf(out[5])) out[5] = std.math.nan(f64);
                        }
                    } else {
                        if (std.math.isNan(x) or std.math.isInf(x)) {
                            out[2] = std.math.nan(f64);
                            out[5] = std.math.nan(f64);
                        }
                        if (std.math.isNan(y) or std.math.isInf(y)) {
                            out[4] = std.math.nan(f64);
                            out[5] = std.math.nan(f64);
                        }
                    }
                },
                else => {
                    var u: [6]f64 = undefined;
                    try float8State(ctx, &cells[1], width, name, &u);
                    if (t[0] == 0.0) {
                        out = u;
                    } else if (u[0] != 0.0) {
                        const count = t[0] + u[0];
                        out[0] = count;
                        out[1] = t[1] + u[1];
                        if (std.math.isInf(out[1]) and !std.math.isInf(t[1]) and !std.math.isInf(u[1])) return error.NumericValueOutOfRange;
                        const tmp_x = t[1] / t[0] - u[1] / u[0];
                        out[2] = t[2] + u[2] + t[0] * u[0] * tmp_x * tmp_x / count;
                        if (regr) {
                            out[3] = t[3] + u[3];
                            if (std.math.isInf(out[3]) and !std.math.isInf(t[3]) and !std.math.isInf(u[3])) return error.NumericValueOutOfRange;
                            const tmp_y = t[3] / t[0] - u[3] / u[0];
                            out[4] = t[4] + u[4] + t[0] * u[0] * tmp_y * tmp_y / count;
                            out[5] = t[5] + u[5] + t[0] * u[0] * tmp_x * tmp_y / count;
                        }
                    }
                },
            }
            var layout: array_module.Shape = .{ .element = .double, .ndim = 1 };
            layout.dims[0] = @intCast(width);
            var text: V.Text = .{};
            var writer = try Io.arrayWriter(&text, &layout, ctx.session);
            for (out[0..width]) |item| {
                const cell: V.Cell = .{ .float8 = item };
                try writer.append(&cell);
            }
            try Io.finishArray(&writer, ctx.session);
            return .{ .array = text };
        }

        /// check_float8_array: a one-dimensional float8 array of `width`
        /// non-NULL elements (.pg_table_size, .pg_relation_size, .pg_total_relation_size, .pg_indexes_size => 'v'000 otherwise).
        fn float8State(ctx: *const E.Context, cell: *const V.Cell, width: usize, name: []const u8, out: *[6]f64) Error!void {
            const shape = V.Arrays.shape(cell.array.slice());
            if (shape.ndim != 1 or shape.dims[0] != width or shape.has_nulls)
                return describe(ctx, error.InternalError, "{s}: expected {d}-element float8 array", .{ name, width });
            var reader = V.Arrays.Reader.init(cell.array.slice());
            var item: V.Cell = undefined;
            var index: usize = 0;
            while (reader.next(&item)) : (index += 1) out[index] = item.float8;
        }

        fn describeHint(ctx: *const E.Context, err: Error, comptime format_text: []const u8, args: anytype, comptime hint_text: []const u8) Error {
            if (ctx.session.report) |report| _ = report.begin(err).message(format_text, args).hint(hint_text, .{});
            return err;
        }

        /// psql's catalog helpers (strict).
        fn catalogCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            switch (f) {
                // pg_char_to_encoding: -1 for a name no encoding has.
                .pg_char_to_encoding => return .{ .integer = if (catalog.encodingId(cells[0].text.slice())) |id| id else -1 },
                .pg_size_pretty => return sizePretty(cells[0].integer),
                // dbsize.c: the file a relation with storage has (NULL for
                // a view, a partitioned table or no relation), and the
                // relation a file belongs to (never a temporary one).
                .pg_relation_filenode, .pg_filenode_relation => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const find = hook.relation_size orelse return error.UnsupportedStatement;
                    const by_file = f == .pg_filenode_relation;
                    const wanted = cells[@intFromBool(by_file)].integer;
                    if (wanted == 0) return .null_value;
                    // Everything lives in the default tablespace.
                    if (by_file and cells[0].integer != 0 and cells[0].integer != 1663) return .null_value;
                    const found = find(hook.ptr, if (by_file) .filenode_relation else .filenode, @intCast(wanted & 0xffff_ffff)) orelse return .null_value;
                    return .{ .integer = found };
                },
                .pg_table_size, .pg_relation_size, .pg_total_relation_size, .pg_indexes_size => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const size = hook.relation_size orelse return error.UnsupportedStatement;
                    const kind: value_module.SizeKind = switch (f) {
                        .pg_table_size => .table,
                        .pg_relation_size => .relation,
                        .pg_indexes_size => .indexes,
                        else => .total,
                    };
                    const bytes = size(hook.ptr, kind, @intCast(cells[0].integer & 0xffff_ffff)) orelse return .null_value;
                    // pg_relation_size(regclass, fork): forkname_to_number
                    // after the relation opened. RamSQL keeps no free space
                    // map, visibility map or init fork: those are empty.
                    if (evaluated.count == 2) {
                        const fork = cells[1].text.slice();
                        if (std.mem.eql(u8, fork, "main")) return .{ .integer = bytes };
                        if (std.mem.eql(u8, fork, "fsm") or std.mem.eql(u8, fork, "vm") or std.mem.eql(u8, fork, "init")) return .{ .integer = 0 };
                        return describeHint(ctx, error.InvalidParameterValue, "invalid fork name", .{}, "Valid fork names are \"main\", \"fsm\", \"vm\", and \"init\".");
                    }
                    return .{ .integer = bytes };
                },
                else => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const visible = hook.object_visible orelse return error.UnsupportedStatement;
                    const kind: value_module.VisibleKind = switch (f) {
                        .pg_opfamily_is_visible => .opfamily,
                        .pg_opclass_is_visible => .opclass,
                        .pg_operator_is_visible => .operator,
                        .pg_conversion_is_visible => .conversion,
                        .pg_ts_config_is_visible => .ts_config,
                        .pg_ts_dict_is_visible => .ts_dict,
                        .pg_ts_parser_is_visible => .ts_parser,
                        .pg_ts_template_is_visible => .ts_template,
                        .pg_statistics_obj_is_visible => .statistics_obj,
                        else => .collation,
                    };
                    return if (visible(hook.ptr, kind, @intCast(cells[0].integer & 0xffff_ffff))) |found| .{ .boolean = found } else .null_value;
                },
            }
        }

        /// pg_relation_is_updatable(reloid, include_triggers): the events
        /// (1 << CMD_UPDATE | INSERT | DELETE) the relation supports, 0
        /// for no relation; pg_column_is_updatable(reloid, attnum,
        /// include_triggers): UPDATE and DELETE both, never for a system
        /// column (misc.c). Strict.
        fn relationUpdatable(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const column: i64 = if (f == .pg_column_is_updatable) cells[1].integer else 0;
            const triggers = (if (f == .pg_column_is_updatable) cells[2] else cells[1]).boolean;
            if (f == .pg_column_is_updatable and column <= 0) return .{ .boolean = false };
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            var buffer: [4]u8 = undefined;
            const len = (try text_fn(hook.ptr, .relation_updatable, @intCast(cells[0].integer & 0xffff_ffff), @intFromBool(triggers), @intCast(column), &buffer)) orelse 0;
            const events: i32 = if (len == 4) std.mem.readInt(i32, &buffer, .little) else 0;
            if (f == .pg_relation_is_updatable) return .{ .integer = events };
            // REQ_EVENTS: (1 << CMD_UPDATE) | (1 << CMD_DELETE).
            return .{ .boolean = events & 20 == 20 };
        }

        /// pg_basetype(regtype): the domain chain's base type; NULL for an
        /// OID that is no type.
        fn baseType(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
            var buffer: [4]u8 = undefined;
            const len = (try text_fn(hook.ptr, .domain_base_type, @intCast(cells[0].integer & 0xffff_ffff), 0, 0, &buffer)) orelse return .null_value;
            if (len != 4) return .null_value;
            return .{ .integer = std.mem.readInt(u32, &buffer, .little) };
        }

        /// dbsize.c pg_size_pretty(bigint): bytes below 10 kB, then kB,
        /// MB, GB, TB and PB below 20 * 1024 - 1, half rounded.
        fn sizePretty(size_in: i64) Error!V.Cell {
            const Unit = struct { name: []const u8, limit: u64, round: bool, bits: u8 };
            const units = [_]Unit{
                .{ .name = "bytes", .limit = 10 * 1024, .round = false, .bits = 0 },
                .{ .name = "kB", .limit = 20 * 1024 - 1, .round = true, .bits = 10 },
                .{ .name = "MB", .limit = 20 * 1024 - 1, .round = true, .bits = 20 },
                .{ .name = "GB", .limit = 20 * 1024 - 1, .round = true, .bits = 30 },
                .{ .name = "TB", .limit = 20 * 1024 - 1, .round = true, .bits = 40 },
                .{ .name = "PB", .limit = 20 * 1024 - 1, .round = true, .bits = 50 },
            };
            var size = size_in;
            var buffer: [48]u8 = undefined;
            for (units, 0..) |unit, index| {
                const magnitude: u64 = if (size < 0) 0 -% @as(u64, @bitCast(size)) else @intCast(size);
                if (index + 1 == units.len or magnitude < unit.limit) {
                    if (unit.round) size = @divTrunc(size + @as(i64, if (size < 0) -1 else 1), 2);
                    const text = std.fmt.bufPrint(&buffer, "{d} {s}", .{ size, unit.name }) catch unreachable;
                    return E.textCell(text);
                }
                const next = units[index + 1];
                const bits: u6 = @intCast(next.bits - unit.bits - @as(u8, @intFromBool(next.round)) + @as(u8, @intFromBool(unit.round)));
                size = @divTrunc(size, @as(i64, 1) << bits);
            }
            unreachable;
        }

        /// Evaluates every argument (strict: any NULL makes the result NULL).
        fn arguments(ctx: *const E.Context, n: *const ast.Node, cells: []V.Cell) Error!struct { count: usize, any_null: bool } {
            var count: usize = 0;
            var any_null = false;
            var item = n.b;
            while (item != none) : (item = node(ctx, item).next) {
                if (count == cells.len) return error.UndefinedFunction;
                cells[count] = try E.eval(ctx, item);
                if (cells[count] == .null_value) any_null = true;
                count += 1;
            }
            return .{ .count = count, .any_null = any_null };
        }

        /// pg_column_size: a fixed-length type's typlen; a varlena's
        /// payload plus its header (1 byte below 127 bytes of payload,
        /// the short form PostgreSQL stores, else 4). Our binary encodings
        /// of json, jsonb, arrays and records stand in for PostgreSQL's.
        fn columnSize(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const arg = node(ctx, n.b);
            const cell = try E.eval(ctx, n.b);
            if (cell == .null_value) return .null_value;
            const info = types.typeInfo(types.dataTypeOf(arg.ty));
            if (info.len > 0) return .{ .integer = info.len };
            if (storedValue(ctx, &cell)) |stored| return .{ .integer = @intCast(stored.len + 4) };
            var payload: usize = 0;
            switch (cell) {
                .text => |*v| payload = v.slice().len,
                .bpchar => |*v| payload = v.slice().len,
                .bytea => |*v| payload = v.slice().len,
                .jsonb => |*v| payload = v.slice().len,
                .array => |*v| payload = v.slice().len,
                .record => |*v| payload = v.slice().len,
                else => {
                    var buffer: [Io.format_bytes]u8 = undefined;
                    payload = (try Io.format(&cell, false, ctx.session, &buffer)).len;
                },
            }
            if (info.len == -2) payload += 1;
            return .{ .integer = @intCast(payload + @as(usize, if (payload + 1 <= 127) 1 else 4)) };
        }

        /// record_send: the number of columns, then each one's type OID,
        /// length (-1: NULL) and binary form.
        noinline fn recordSend(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const cell = try E.eval(ctx, n.b);
            if (cell == .null_value) return .null_value;
            const region = Io.spillRegion(ctx.session) orelse {
                var buffer: [config.text_bytes]u8 = undefined;
                const len = sendInto(ctx, &cell, &buffer) catch |err| return if (err == error.WorkspaceCapacity) error.TextCapacity else err;
                var text: V.Text = .{ .len = len };
                @memcpy(text.bytes[0..len], buffer[0..len]);
                return .{ .bytea = text };
            };
            // The value itself lies below the region's used mark. The
            // encoder may rebuild an older record in the region
            // (currentRecord), so what it writes is held first.
            const held = region.hold();
            errdefer region.settle(held, 0);
            const len = try sendInto(ctx, &cell, held);
            if (len > Io.outOfLineLimit(ctx.session)) return error.ProgramLimitExceeded;
            if (len > config.text_bytes) {
                region.settle(held, len);
                return .{ .bytea = V.Text.fromValueBytes(held[0..len]) };
            }
            var text: V.Text = .{ .len = len };
            @memcpy(text.bytes[0..len], held[0..len]);
            region.settle(held, 0);
            return .{ .bytea = text };
        }

        fn sendInto(ctx: *const E.Context, cell: *const V.Cell, out: []u8) Error!usize {
            return Io.Send.sendBinary(cell, .record, ctx.session, out) catch |err| switch (err) {
                error.BufferTooSmall => error.WorkspaceCapacity,
                error.UnsupportedBinaryType => error.UnsupportedStatement,
                error.ProtocolViolation, error.InvalidBinaryRepresentation => error.InternalError,
                else => |other| other,
            };
        }

        pub noinline fn call(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            // A strict call with a syntactic NULL argument (binder).
            if (n.planned_null) return .null_value;
            const f = of(n);
            if (functions_types.owns(f)) return functions_types.Eval(config, E).call(ctx, n, f);
            switch (f) {
                .format => return format(ctx, n),
                .num_nulls, .num_nonnulls => return countNulls(ctx, n, f == .num_nulls),
                .quote_nullable => return quoteNullable(ctx, n),
                .jsonb_extract_path, .jsonb_extract_path_text, .json_extract_path, .json_extract_path_text => return extractPath(ctx, n, f),
                .random, .random_normal, .setseed => return randomCall(ctx, n, f),
                .gen_random_uuid, .uuidv7 => return uuidCall(ctx, n, f),
                .pg_sleep, .pg_sleep_for, .pg_sleep_until => return sleepCall(ctx, n, f),
                .timeofday => return timeOfDay(ctx),
                .lost_column => return lostColumn(ctx, n),
                .compressed_value => return compressedValue(ctx, n),
                .txid_current, .txid_current_if_assigned, .pg_current_xact_id, .pg_current_xact_id_if_assigned => return xactCall(ctx, n, f),
                .array_to_json => return arrayToJson(ctx, n),
                .json_object, .jsonb_object => return jsonObject(ctx, n, f == .jsonb_object),
                .getdatabaseencoding => return E.textCell("UTF8"),
                .pg_notification_queue_usage => return .{ .float8 = 0 },
                .pg_listening_channels => return listeningChannels(ctx),
                .pg_tablespace_databases => return tablespaceDatabases(ctx, n),
                .pg_current_logfile => return currentLogfile(ctx, n),
                .pg_read_file, .pg_read_binary_file => return readServerFile(ctx, n, f == .pg_read_binary_file),
                .pg_char_to_encoding, .pg_size_pretty, .pg_table_size, .pg_relation_size, .pg_total_relation_size, .pg_indexes_size, .pg_relation_filenode, .pg_filenode_relation,
                .pg_opfamily_is_visible, .pg_opclass_is_visible, .pg_operator_is_visible, .pg_conversion_is_visible,
                .pg_ts_config_is_visible, .pg_ts_dict_is_visible, .pg_ts_parser_is_visible, .pg_ts_template_is_visible,
                .pg_statistics_obj_is_visible, .pg_collation_is_visible => return catalogCall(ctx, n, f),
                .pg_settings_get_flags => return settingsFlags(ctx, n),
                .pg_basetype => return baseType(ctx, n),
                .pg_describe_object => return describeObject(ctx, n),
                .pg_get_statisticsobjdef => return statisticsDefinition(ctx, n),
                .pg_get_acl => return objectAcl(ctx, n),
                .pg_identify_object => return identifyObject(ctx, n, false),
                .pg_identify_object_as_address => return identifyObject(ctx, n, true),
                .pg_get_object_address => return objectAddress(ctx, n),
                .pg_stat_file, .pg_control_checkpoint, .pg_control_init, .pg_control_recovery, .pg_control_system => return serverRecordCall(ctx, n, serverRecord(of(n)).?),
                .pg_column_toast_chunk_id => return toastChunk(ctx, n),
                .index_position => return indexPosition(ctx, n),
                .pg_log_backend_memory_contexts => return logMemoryContexts(ctx, n),
                .pg_replication_origin_create, .pg_replication_origin_drop, .pg_replication_origin_oid => return replicationOrigin(ctx, n, of(n)),
                .pg_split_walfile_name => return splitWalfileName(ctx, n),
                .pg_walfile_name_offset => return walfileNameOffset(ctx, n),
                .pg_sequence_parameters => {
                    var cells: [1]V.Cell = undefined;
                    const args = try arguments(ctx, n, &cells);
                    return sequence_data.Eval(config, E).parameters(ctx, n, cells[0..args.count]);
                },

                .pg_relation_is_updatable, .pg_column_is_updatable => return relationUpdatable(ctx, n, f),
                .gist_translate_cmptype_common => return gistStrategy(ctx, n),
                .pg_event_trigger_table_rewrite_oid, .pg_event_trigger_table_rewrite_reason => {
                    const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
                    const text_fn = hook.catalog_text orelse return error.UnsupportedStatement;
                    var buffer: [8]u8 = undefined;
                    const which: u32 = @intFromBool(f == .pg_event_trigger_table_rewrite_reason);
                    _ = (try text_fn(hook.ptr, .event_rewrite, 0, which, 0, &buffer)) orelse return .null_value;
                    return .{ .integer = if (which == 0) std.mem.readInt(u32, buffer[0..4], .little) else std.mem.readInt(i32, buffer[0..4], .little) };
                },
                .json_strip_nulls => return stripNulls(ctx, n),
                .pg_column_size => return columnSize(ctx, n),
                .pg_column_compression => {
                    const cell = try E.eval(ctx, n.b);
                    const stored = storedValue(ctx, &cell) orelse return .null_value;
                    const head = compression.header(stored) catch return error.InternalError;
                    return E.textCell(head.method.name());
                },
                .record_send => return recordSend(ctx, n),
                .ts_headline => return headlineCall(ctx, n),
                .ts_rewrite => return rewriteCall(ctx, n),
                .float8_accum, .float8_regr_accum, .float8_combine, .float8_regr_combine, .booland_statefunc, .boolor_statefunc => return aggregateSupport(ctx, n, f),
                .digest, .hmac, .gen_random_bytes, .crypt, .gen_salt, .uuid_nil, .uuid_ns_dns, .uuid_ns_url, .uuid_ns_oid, .uuid_ns_x500,
                .uuid_generate_v1, .uuid_generate_v1mc, .uuid_generate_v3, .uuid_generate_v4, .uuid_generate_v5 => return extensionCall(ctx, n, f),
                .similarity, .show_trgm, .show_limit, .set_limit, .similarity_op, .similarity_dist => return trigramCall(ctx, n, f),
                .ts_rank, .ts_rank_cd => return rankCall(ctx, n, f),
                .websearch_to_tsquery => return webSearchCall(ctx, n),
                .tsquery_and, .tsquery_or, .tsquery_not, .tsquery_phrase, .tsq_mcontains, .tsq_mcontained, .ts_lexize => return tsqueryCall(ctx, n, f),
                .pg_get_sequence_data => return sequence_data.Eval(config, E).call(ctx, n),
                .pg_sequence_last_value => return sequence_data.Eval(config, E).lastValue(ctx, n),
                .pg_input_is_valid, .pg_input_error_info => return E.inputCheck(ctx, n, f == .pg_input_error_info),
                .pg_snapshot_xmin, .pg_snapshot_xmax, .pg_snapshot_xip, .pg_visible_in_snapshot, .pg_current_snapshot, .txid_snapshot_xmin, .txid_snapshot_xmax,
                .txid_snapshot_xip, .txid_visible_in_snapshot, .txid_current_snapshot, .pg_xact_status, .txid_status, .xid8cmp => return snapshotCall(ctx, n, f),
                else => {},
            }
            var cells: [7]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const control = ctx.session.control;
            switch (f) {
                .md5, .sha224, .sha256, .sha384, .sha512 => {
                    var buffer: [64]u8 = undefined;
                    const kind: HashKind = switch (f) {
                        .md5 => .md5,
                        .sha224 => .sha224,
                        .sha256 => .sha256,
                        .sha384 => .sha384,
                        else => .sha512,
                    };
                    const length = digest(kind, textOf(&cells[0]), &buffer);
                    if (f != .md5) {
                        var text: V.Text = .{ .len = length };
                        @memcpy(text.bytes[0..length], buffer[0..length]);
                        return .{ .bytea = text };
                    }
                    var result: V.Text = .{};
                    var out: Out = .{ .bytes = &result.bytes };
                    try hexEncode(buffer[0..length], &out);
                    result.len = out.len;
                    return .{ .text = result };
                },
                .encode, .decode => return encoding(ctx, f, textOf(&cells[0]), cells[1].text.slice()),
                .make_interval => return makeInterval(&cells, evaluated.count) catch |err| {
                    // float8_mul's overflow check on secs * 1e6 (22003).
                    if (err == error.NumericValueOutOfRange) return describe(ctx, err, "value out of range: overflow", .{});
                    return err;
                },
                .json_typeof => {
                    const inspected = try J.inspectJson(cells[0].text.slice(), control);
                    return E.textCell(switch (inspected.tag) {
                        .null_value => "null",
                        .false_value, .true_value => "boolean",
                        .number => "number",
                        .string => "string",
                        .array => "array",
                        .object => "object",
                    });
                },
                .json_array_length => {
                    var scalar_root = false;
                    const length = (try J.jsonArrayLength(cells[0].text.slice(), control, &scalar_root)) orelse
                        return describe(ctx, error.InvalidParameterValue, "cannot get array length of a {s}", .{if (scalar_root) "scalar" else "non-array"});
                    return .{ .integer = length };
                },
                .textcat => {
                    // Text longer than a cell is out of line (Io.Growing).
                    var text: Io.Growing = undefined;
                    text.init(ctx.session);
                    text.out.add(textOf(&cells[0])) catch |err| return text.failure(err);
                    text.out.add(textOf(&cells[1])) catch |err| return text.failure(err);
                    return .{ .text = try text.finish(ctx.session) };
                },
                .int4mul => {
                    // int4mul: "integer out of range" (22003) on overflow.
                    const product = @as(i64, cells[0].integer) * @as(i64, cells[1].integer);
                    if (product < -2147483648 or product > 2147483647) return describe(ctx, error.IntegerOverflow, "integer out of range", .{});
                    return .{ .integer = product };
                },
                .uuid_extract_version => return if (uuidVersion(&cells[0].uuid)) |version| .{ .integer = version } else .null_value,
                .uuid_extract_timestamp => return if (uuidTimestamp(&cells[0].uuid)) |us| .{ .timestamptz = us } else .null_value,
                else => return error.UnsupportedStatement,
            }
        }

        noinline fn encoding(ctx: *const E.Context, f: Fn, input: []const u8, name: []const u8) Error!V.Cell {
            const kind = encodingOf(name) orelse return describe(ctx, error.InvalidParameterValue, "unrecognized encoding: \"{s}\"", .{name});
            if (f == .encode) {
                // Text longer than a cell is out of line (Io.Growing).
                var text: Io.Growing = undefined;
                text.init(ctx.session);
                (switch (kind) {
                    .hex => hexEncode(input, &text.out),
                    .base64 => base64Encode(input, &text.out),
                    .escape => escapeEncode(input, &text.out),
                }) catch |err| return text.failure(err);
                return .{ .text = try text.finish(ctx.session) };
            }
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            const out = &result.out;
            var failure: DecodeFailure = .none;
            (switch (kind) {
                .hex => hexDecode(input, out, &failure),
                .base64 => base64Decode(input, out, &failure),
                .escape => escapeDecode(input, out, &failure),
            }) catch |err| return switch (failure) {
                .none => result.failure(err),
                .hex_digit => |c| describe(ctx, err, "invalid hexadecimal digit: \"{s}\"", .{charAt(input, c)}),
                .hex_odd => describe(ctx, err, "invalid hexadecimal data: odd number of digits", .{}),
                .base64_symbol => |c| describe(ctx, err, "invalid symbol \"{s}\" found while decoding base64 sequence", .{charAt(input, c)}),
                .base64_equals => describe(ctx, err, "unexpected \"=\" while decoding base64 sequence", .{}),
                .base64_end => describeHint(ctx, err, "invalid base64 end sequence", .{}, "Input data is missing padding, is truncated, or is otherwise corrupted."),
                .escape => describe(ctx, err, "invalid input syntax for type bytea", .{}),
            };
            return .{ .bytea = try result.finish(ctx.session) };
        }

        /// The whole (UTF-8) character starting with byte `c` in `text`.
        fn charAt(text: []const u8, c: u8) []const u8 {
            const at = std.mem.indexOfScalar(u8, text, c) orelse return text[0..0];
            const width = @min(strings.leadWidth(c), text.len - at);
            return text[at..][0..width];
        }

        fn makeInterval(cells: *const [7]V.Cell, count: usize) Error!V.Cell {
            if (count != 7) return error.UndefinedFunction;
            const secs = cells[6].float8;
            if (secs != secs or std.math.isInf(secs)) return error.DatetimeFieldOverflow;
            const years: i32 = @intCast(cells[0].integer);
            const months: i32 = @intCast(cells[1].integer);
            const weeks: i32 = @intCast(cells[2].integer);
            const days: i32 = @intCast(cells[3].integer);
            const total_months = @mulWithOverflow(years, 12);
            if (total_months[1] != 0) return error.DatetimeFieldOverflow;
            const month_sum = @addWithOverflow(total_months[0], months);
            if (month_sum[1] != 0) return error.DatetimeFieldOverflow;
            const week_days = @mulWithOverflow(weeks, 7);
            if (week_days[1] != 0) return error.DatetimeFieldOverflow;
            const day_sum = @addWithOverflow(week_days[0], days);
            if (day_sum[1] != 0) return error.DatetimeFieldOverflow;
            const time: i64 = cells[4].integer * 3600 * 1000000 + cells[5].integer * 60 * 1000000;
            const scaled = secs * 1000000.0;
            if (std.math.isInf(scaled)) return error.NumericValueOutOfRange;
            const micros = @round(scaled);
            // FLOAT8_FITS_IN_INT64.
            if (!(micros >= -9223372036854775808.0 and micros < 9223372036854775808.0)) return error.DatetimeFieldOverflow;
            const sum = @addWithOverflow(time, @as(i64, @intFromFloat(micros)));
            if (sum[1] != 0) return error.DatetimeFieldOverflow;
            // INTERVAL_NOT_FINITE: PostgreSQL's infinity encodings.
            const result: temporal.Interval = .{ .months = month_sum[0], .days = day_sum[0], .us = sum[0] };
            if ((result.months == std.math.maxInt(i32) and result.days == std.math.maxInt(i32) and result.us == std.math.maxInt(i64)) or
                (result.months == std.math.minInt(i32) and result.days == std.math.minInt(i32) and result.us == std.math.minInt(i64))) return error.DatetimeFieldOverflow;
            return .{ .interval = result };
        }

        /// The variadic values of a call: its arguments after `skip`, or the
        /// elements of its VARIADIC array (null: a NULL array).
        const Variadic = struct {
            ctx: *const E.Context,
            /// The first variadic argument node (list form).
            first: u16 = none,
            array: ?V.Cell = null,
            is_array: bool = false,

            fn count(self: *const Variadic) usize {
                if (self.is_array) {
                    const cell = self.array orelse return 0;
                    return V.Arrays.Reader.init(cell.array.slice()).total;
                }
                var total: usize = 0;
                var item = self.first;
                while (item != none) : (item = node(self.ctx, item).next) total += 1;
                return total;
            }

            /// Value `index` (0-based).
            fn get(self: *const Variadic, index: usize) Error!V.Cell {
                if (self.is_array) {
                    const cell = self.array orelse return .null_value;
                    var reader = V.Arrays.Reader.init(cell.array.slice());
                    var element: V.Cell = .null_value;
                    var position: usize = 0;
                    while (reader.next(&element)) : (position += 1) if (position == index) return element;
                    return .null_value;
                }
                var item = self.first;
                var position: usize = 0;
                while (item != none) : (item = node(self.ctx, item).next) {
                    if (position == index) return E.eval(self.ctx, item);
                    position += 1;
                }
                return .null_value;
            }
        };

        /// The variadic part of a call after its first `skip` arguments.
        fn variadicOf(ctx: *const E.Context, n: *const ast.Node, skip: usize) Error!Variadic {
            var item = n.b;
            for (0..skip) |_| {
                if (item == none) break;
                item = node(ctx, item).next;
            }
            var out: Variadic = .{ .ctx = ctx, .first = item };
            if (n.integer & variadic_flag != 0) {
                out.is_array = true;
                if (item != none) {
                    const cell = try E.eval(ctx, item);
                    out.array = if (cell == .null_value) null else cell;
                }
            }
            return out;
        }

        noinline fn countNulls(ctx: *const E.Context, n: *const ast.Node, nulls: bool) Error!V.Cell {
            const values = try variadicOf(ctx, n, 0);
            if (values.is_array and values.array == null) return .null_value;
            var total: i64 = 0;
            var matched: i64 = 0;
            if (values.is_array) {
                var reader = V.Arrays.Reader.init(values.array.?.array.slice());
                var element: V.Cell = .null_value;
                while (reader.next(&element)) {
                    total += 1;
                    if (element == .null_value) matched += 1;
                }
            } else {
                var item = n.b;
                while (item != none) : (item = node(ctx, item).next) {
                    total += 1;
                    if (try E.eval(ctx, item) == .null_value) matched += 1;
                }
            }
            return .{ .integer = if (nulls) matched else total - matched };
        }

        noinline fn quoteNullable(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const argument = try E.eval(ctx, n.b);
            if (argument == .null_value) return E.textCell("NULL");
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            strings.quoteSql(textOf(&argument), false, false, &result.out, ctx.session.control) catch |err| return result.failure(err);
            return .{ .text = try result.finish(ctx.session) };
        }

        /// json_object / jsonb_object over a text[] of alternating keys
        /// and values (one dimension, or two of two columns), or over a
        /// text[] of keys and one of values (json.c json_object[_two_arg]).
        noinline fn jsonObject(ctx: *const E.Context, n: *const ast.Node, jsonb: bool) Error!V.Cell {
            const first = try E.eval(ctx, n.b);
            const second_id = node(ctx, n.b).next;
            const second: V.Cell = if (second_id == none) .null_value else try E.eval(ctx, second_id);
            if (first == .null_value or (second_id != none and second == .null_value)) return .null_value;
            const A = V.Arrays;
            const keys = first.array.slice();
            const key_shape = A.shape(keys);
            var pairs: usize = 0;
            if (second_id == none) {
                switch (key_shape.ndim) {
                    0 => {},
                    1 => if (key_shape.dims[0] % 2 != 0) return describe(ctx, error.ArraySubscriptError, "array must have even number of elements", .{}),
                    2 => if (key_shape.dims[1] != 2) return describe(ctx, error.ArraySubscriptError, "array must have two columns", .{}),
                    else => return describe(ctx, error.ArraySubscriptError, "wrong number of array subscripts", .{}),
                }
                pairs = key_shape.count() / 2;
            } else {
                const value_shape = A.shape(second.array.slice());
                if (key_shape.ndim > 1 or value_shape.ndim > 1) return describe(ctx, error.ArraySubscriptError, "wrong number of array subscripts", .{});
                if (key_shape.count() != value_shape.count()) return describe(ctx, error.ArraySubscriptError, "mismatched array dimensions", .{});
                pairs = key_shape.count();
            }
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            objectPairs(ctx, &result.out, keys, if (second_id == none) null else second.array.slice(), pairs) catch |err| return result.failure(err);
            if (jsonb) return result.finishJsonb(ctx.session);
            return .{ .text = try result.finish(ctx.session) };
        }

        /// jsonObject's members; `values` null: they alternate with the keys.
        fn objectPairs(ctx: *const E.Context, out: *Out, keys: []const u8, values: ?[]const u8, pairs: usize) Error!void {
            const A = V.Arrays;
            var key_reader = A.Reader.init(keys);
            var value_reader = A.Reader.init(values orelse keys);
            try out.byte('{');
            for (0..pairs) |index| {
                if (ctx.session.control) |c| try c.checkpoint();
                var key: V.Cell = .null_value;
                var item: V.Cell = .null_value;
                _ = key_reader.next(&key);
                if (values == null) {
                    _ = key_reader.next(&item);
                } else _ = value_reader.next(&item);
                if (key == .null_value) return describe(ctx, error.NullValueNotAllowed, "null value not allowed for object key", .{});
                if (index != 0) try out.append(", ");
                try json_build.escaped(out, key.text.slice());
                try out.append(" : ");
                if (item == .null_value) try out.append("null") else try json_build.escaped(out, item.text.slice());
            }
            try out.byte('}');
        }

        /// json_strip_nulls(json [, strip_in_arrays]): the document without
        /// object fields whose value is null (and null array elements when
        /// asked), whitespace dropped (jsonfuncs.c json_strip_nulls).
        noinline fn stripNulls(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const document = try E.eval(ctx, n.b);
            const flag_id = node(ctx, n.b).next;
            const flag: V.Cell = if (flag_id == none) .{ .boolean = false } else try E.eval(ctx, flag_id);
            if (document == .null_value or flag == .null_value) return .null_value;
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            stripNullsInto(document.text.slice(), flag.boolean, &result.out, ctx.session.control) catch |err| return result.failure(err);
            return .{ .text = try result.finish(ctx.session) };
        }

        fn stripNullsInto(text: []const u8, strip_arrays: bool, out: *Out, control: ?*types.ExecutionControl) Error!void {
            const Level = struct { object: bool, first: bool };
            var levels: [J.max_path]Level = undefined;
            var depth: usize = 0;
            var after_key = false;
            var at: usize = 0;
            const blank = struct {
                fn skip(t: []const u8, from: usize) usize {
                    var i = from;
                    while (i < t.len and (t[i] == ' ' or t[i] == '\t' or t[i] == '\n' or t[i] == '\r')) i += 1;
                    return i;
                }
                fn stringEnd(t: []const u8, from: usize) usize {
                    var i = from + 1;
                    while (i < t.len and t[i] != '"') : (i += 1) {
                        if (t[i] == '\\') i += 1;
                    }
                    return @min(i + 1, t.len);
                }
                fn isNull(t: []const u8, from: usize) bool {
                    if (from + 4 > t.len or !std.mem.eql(u8, t[from..][0..4], "null")) return false;
                    return from + 4 == t.len or !std.ascii.isAlphanumeric(t[from + 4]);
                }
            };
            while (true) {
                if (control) |c| try c.checkpoint();
                at = blank.skip(text, at);
                if (at >= text.len) break;
                const c = text[at];
                if (c == ',' or c == ':') {
                    at += 1;
                    continue;
                }
                if (c == '}' or c == ']') {
                    try out.byte(c);
                    if (depth > 0) depth -= 1;
                    at += 1;
                    continue;
                }
                if (depth > 0 and levels[depth - 1].object and !after_key) {
                    // A key: dropped with its value when that is null.
                    const key_end = blank.stringEnd(text, at);
                    var probe = blank.skip(text, key_end);
                    if (probe < text.len and text[probe] == ':') probe += 1;
                    probe = blank.skip(text, probe);
                    if (blank.isNull(text, probe)) {
                        at = probe + 4;
                        continue;
                    }
                    if (!levels[depth - 1].first) try out.byte(',');
                    levels[depth - 1].first = false;
                    try out.append(text[at..key_end]);
                    try out.byte(':');
                    at = probe;
                    after_key = true;
                    continue;
                }
                if (depth > 0 and !after_key) {
                    if (strip_arrays and blank.isNull(text, at)) {
                        at += 4;
                        continue;
                    }
                    if (!levels[depth - 1].first) try out.byte(',');
                    levels[depth - 1].first = false;
                }
                after_key = false;
                if (c == '{' or c == '[') {
                    if (depth == levels.len) return error.StatementTooComplex;
                    levels[depth] = .{ .object = c == '{', .first = true };
                    depth += 1;
                    try out.byte(c);
                    at += 1;
                    continue;
                }
                var end = if (c == '"') blank.stringEnd(text, at) else at;
                if (c != '"') {
                    while (end < text.len and std.mem.indexOfScalar(u8, ",:}] \t\n\r", text[end]) == null) end += 1;
                }
                try out.append(text[at..end]);
                at = end;
            }
        }

        noinline fn arrayToJson(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const array = try E.eval(ctx, n.b);
            const pretty_id = node(ctx, n.b).next;
            const pretty: V.Cell = if (pretty_id == none) .{ .boolean = false } else try E.eval(ctx, pretty_id);
            if (array == .null_value or pretty == .null_value) return .null_value;
            // A result longer than a cell is out of line (Io.Growing).
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            JB.append(&result.out, &array, node(ctx, n.b).ty, false, false, ctx.session) catch |err| return result.failure(err);
            if (!pretty.boolean) return .{ .text = try result.finish(ctx.session) };
            // The pretty form follows the compact one, then moves down.
            const compact = result.out;
            const rest = compact.bytes[compact.len..];
            var pretty_out: Out = .{ .bytes = rest };
            prettyArray(compact.slice(), &pretty_out) catch |err| {
                result.out.full = pretty_out.full;
                return result.failure(err);
            };
            for (compact.bytes[0..pretty_out.len], pretty_out.slice()) |*target, byte| target.* = byte;
            result.out.len = pretty_out.len;
            return .{ .text = try result.finish(ctx.session) };
        }

        noinline fn extractPath(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const document = try E.eval(ctx, n.b);
            if (document == .null_value) return .null_value;
            const values = try variadicOf(ctx, n, 1);
            if (values.is_array and values.array == null) return .null_value;
            var step_cells: [J.max_path]V.Cell = undefined;
            var steps: [J.max_path]?[]const u8 = undefined;
            const count = values.count();
            // A path longer than any document's depth selects nothing (each
            // step still has to be evaluated; a NULL one is NULL).
            var any_null = false;
            var deep = false;
            for (0..count) |index| {
                const cell = try values.get(index);
                if (cell == .null_value) any_null = true;
                if (index >= step_cells.len) {
                    deep = true;
                    continue;
                }
                step_cells[index] = cell;
            }
            if (any_null) return .null_value;
            if (deep) return .null_value;
            for (0..count) |index| steps[index] = step_cells[index].text.slice();
            const as_text = f == .jsonb_extract_path_text or f == .json_extract_path_text;
            if (f == .json_extract_path or f == .json_extract_path_text) {
                var out: J.Buffer = .{};
                if (!(J.extractJsonSteps(document.text.slice(), steps[0..count], as_text, &out, ctx.session.control) catch |err| return Io.jsonOperandFailure(ctx.session, err, document.text.slice()))) return .null_value;
                return E.textCell(out.bytes[0..out.len]);
            }
            const bytes = document.jsonb.slice();
            const at = J.pathSteps(bytes, steps[0..count]) orelse return .null_value;
            if (as_text) {
                // Text longer than a cell renders out of line (Io.Growing).
                var result: Io.Growing = undefined;
                result.init(ctx.session);
                var out: J.Text = .{ .bytes = result.out.bytes };
                const present = J.renderText(bytes, at, &out) catch |err| {
                    result.out.full = err == error.TextCapacity;
                    return result.failure(err);
                };
                if (!present) {
                    result.discard();
                    return .null_value;
                }
                result.out.len = out.len;
                return .{ .text = try result.finish(ctx.session) };
            }
            // A sub-document longer than a cell is copied out of line.
            const size = @import("jsonb.sig").sizeAt(bytes, at);
            if (size > config.text_bytes) return .{ .jsonb = try Io.textIn(bytes[at..][0..size], ctx.session) };
            var text: V.Text = .{};
            text.len = J.copyValue(bytes, at, &text.bytes).len;
            return .{ .jsonb = text };
        }

        /// format(): text_format over arguments the binder cast to text. A
        /// result longer than a cell is out of line (Io.Growing).
        noinline fn format(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const format_cell = try E.eval(ctx, n.b);
            if (format_cell == .null_value) return .null_value;
            const text = format_cell.text.slice();
            const values = try variadicOf(ctx, n, 1);
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            var evaluating = false;
            formatInto(ctx, text, &values, &result, &evaluating) catch |err| {
                // Out of room writing (not evaluating): a full region.
                if (evaluating) {
                    result.discard();
                    return err;
                }
                return result.failure(err);
            };
            return .{ .text = try result.finish(ctx.session) };
        }

        fn formatInto(ctx: *const E.Context, text: []const u8, values: *const Variadic, result: *Io.Growing, evaluating: *bool) Error!void {
            const out = &result.out;
            const nargs = values.count() + 1;
            const control = ctx.session.control;
            var arg: usize = 1;
            var at: usize = 0;
            while (at < text.len) : (at += 1) {
                if (control) |active| try active.checkpoint();
                if (text[at] != '%') {
                    try out.byte(text[at]);
                    continue;
                }
                if (at + 1 >= text.len) return formatFailure(ctx, .unterminated, "");
                at += 1;
                if (text[at] == '%') {
                    try out.byte('%');
                    continue;
                }
                var failure: FormatFailure = .none;
                const spec = parseSpec(text[at..], &failure) catch |err| return if (failure == .none) err else formatFailure(ctx, failure, text[at..]);
                var width = spec.width;
                if (spec.widthpos >= 0) {
                    if (spec.widthpos > 0) arg = @intCast(spec.widthpos);
                    if (arg >= nargs) return describe(ctx, error.InvalidParameterValue, "too few arguments for format()", .{});
                    const width_cell = try argumentOf(values, arg - 1, result, evaluating);
                    arg += 1;
                    width = if (width_cell == .null_value) 0 else try parseWidth(width_cell.text.slice());
                }
                if (spec.argpos > 0) arg = @intCast(spec.argpos);
                if (arg >= nargs) return describe(ctx, error.InvalidParameterValue, "too few arguments for format()", .{});
                const cell = try argumentOf(values, arg - 1, result, evaluating);
                arg += 1;
                if (cell == .null_value) {
                    switch (spec.conversion) {
                        's' => try appendPadded(out, "", spec.minus, width),
                        'L' => try appendPadded(out, "NULL", spec.minus, width),
                        else => return describe(ctx, error.NullValueNotAllowed, "null values cannot be formatted as an SQL identifier", .{}),
                    }
                } else if (spec.conversion == 's') {
                    try appendPadded(out, textOf(&cell), spec.minus, width);
                } else {
                    try quotePadded(out, textOf(&cell), spec.conversion == 'I', ctx.session.quote_all_identifiers and spec.conversion == 'I', spec.minus, width, control);
                }
                at += spec.len - 1;
            }
        }

        /// An argument of format(), evaluated with the result so far held
        /// (it may spill into the statement value region itself).
        fn argumentOf(values: *const Variadic, index: usize, result: *Io.Growing, evaluating: *bool) Error!V.Cell {
            result.hold();
            evaluating.* = true;
            const cell = try values.get(index);
            evaluating.* = false;
            try result.rejoin();
            return cell;
        }

        /// %I / %L: the quoted text written in place, then padded to
        /// `width_in` characters as appendPadded does.
        fn quotePadded(out: *Out, text: []const u8, identifier: bool, quote_all: bool, minus: bool, width_in: i32, control: strings.Control) Error!void {
            var width: i64 = width_in;
            var left = minus;
            if (width < 0) {
                left = true;
                if (width_in == std.math.minInt(i32)) return error.NumericValueOutOfRange;
                width = -width;
            }
            const begin = out.len;
            try strings.quoteSql(text, identifier, quote_all, out, control);
            var length: i64 = 0;
            for (out.bytes[begin..out.len]) |byte| {
                if (byte & 0xc0 != 0x80) length += 1;
            }
            if (width <= length) return;
            const pad: usize = @intCast(width - length);
            if (pad > out.bytes.len - out.len) return out.overflow();
            if (!left) {
                std.mem.copyBackwards(u8, out.bytes[begin + pad .. out.len + pad], out.bytes[begin..out.len]);
                @memset(out.bytes[begin..][0..pad], ' ');
            } else @memset(out.bytes[out.len..][0..pad], ' ');
            out.len += pad;
        }

        fn formatFailure(ctx: *const E.Context, failure: FormatFailure, rest: []const u8) Error {
            return switch (failure) {
                .none => error.InvalidParameterValue,
                .unterminated => describeHint(ctx, error.InvalidParameterValue, "unterminated format() type specifier", .{}, "For a single \"%\" use \"%%\"."),
                .argument_zero => describe(ctx, error.InvalidParameterValue, "format specifies argument 0, but arguments are numbered from 1", .{}),
                .width_dollar => describe(ctx, error.InvalidParameterValue, "width argument position must be ended by \"$\"", .{}),
                .number_range => describe(ctx, error.NumericValueOutOfRange, "number is out of range", .{}),
                .specifier => blk: {
                    // The character at the end of the parsed prefix.
                    var at: usize = 0;
                    while (at < rest.len and ((rest[at] >= '0' and rest[at] <= '9') or rest[at] == '$' or rest[at] == '-' or rest[at] == '*')) at += 1;
                    const width = if (at < rest.len) @min(strings.leadWidth(rest[at]), rest.len - at) else 0;
                    break :blk describeHint(ctx, error.InvalidParameterValue, "unrecognized format() type specifier \"{s}\"", .{rest[at..][0..width]}, "For a single \"%\" use \"%%\".");
                },
            };
        }

        fn prngOf(ctx: *const E.Context) Error!*pg_prng.State {
            const state = ctx.session.prng orelse return error.UnsupportedStatement;
            if (!state.seeded) {
                // pg_prng_strong_seed, falling back to the clock.
                var seed_bytes: [16]u8 = undefined;
                const strong = if (ctx.session.entropy) |fill| fill(&seed_bytes) else false;
                if (strong) {
                    state.s0 = std.mem.readInt(u64, seed_bytes[0..8], .little);
                    state.s1 = std.mem.readInt(u64, seed_bytes[8..16], .little);
                    if (state.s0 == 0 and state.s1 == 0) state.seed(0);
                    state.seeded = true;
                } else {
                    const now: i64 = if (ctx.session.clock) |clock| clock() orelse 0 else 0;
                    state.seed(@bitCast(now));
                }
            }
            return state;
        }

        noinline fn randomCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            switch (f) {
                .setseed => {
                    const seed = cells[0].float8;
                    if (seed < -1 or seed > 1 or seed != seed) {
                        var shown: [32]u8 = undefined;
                        return describe(ctx, error.InvalidParameterValue, "setseed parameter {s} is out of allowed range [-1,1]", .{formatG(seed, &shown)});
                    }
                    const state = ctx.session.prng orelse return error.UnsupportedStatement;
                    state.seedFloat(seed);
                    return voidCell();
                },
                .random_normal => {
                    const mean = if (evaluated.count > 0) cells[0].float8 else 0;
                    const stddev = if (evaluated.count > 1) cells[1].float8 else 1;
                    const state = try prngOf(ctx);
                    return .{ .float8 = stddev * state.doubleNormal() + mean };
                },
                else => {},
            }
            if (evaluated.count == 0) return .{ .float8 = (try prngOf(ctx)).double() };
            if (n.ty == .numeric) return randomNumeric(ctx, &cells[0].numeric, &cells[1].numeric);
            const low = cells[0].integer;
            const high = cells[1].integer;
            if (low > high) return describe(ctx, error.InvalidParameterValue, "lower bound must be less than or equal to upper bound", .{});
            return .{ .integer = (try prngOf(ctx)).intRange(low, high) };
        }

        /// numeric.c random_var over base-10000 digits.
        noinline fn randomNumeric(ctx: *const E.Context, rmin: *const numeric.Numeric, rmax: *const numeric.Numeric) Error!V.Cell {
            if (rmin.special != .finite) return describe(ctx, error.InvalidParameterValue, "lower bound cannot be {s}", .{if (rmin.special == .nan) "NaN" else "infinity"});
            if (rmax.special != .finite) return describe(ctx, error.InvalidParameterValue, "upper bound cannot be {s}", .{if (rmax.special == .nan) "NaN" else "infinity"});
            const rscale: u16 = @max(rmin.dscale, rmax.dscale);
            const rlen = try NOps.sub(rmax, rmin);
            if (rlen.negative and !rlen.isZero()) return describe(ctx, error.InvalidParameterValue, "lower bound must be less than or equal to upper bound", .{});
            const state = try prngOf(ctx);
            if (rlen.isZero()) {
                var result = rmin.*;
                const scaled = try NOps.round(&result, rscale);
                return .{ .numeric = scaled };
            }
            const base = NOps.toBase10000(&rlen);
            const scale_digits: i32 = @divTrunc(@as(i32, rscale) + 3, 4);
            const res_ndigits_signed: i32 = @as(i32, base.weight) + 1 + scale_digits;
            if (res_ndigits_signed <= 0 or res_ndigits_signed > 40) return error.NumericCapacity;
            const res_ndigits: usize = @intCast(res_ndigits_signed);
            const n_pad: u32 = @intCast(scale_digits * 4 - @as(i32, rscale));
            var pow10: u64 = 1;
            for (0..n_pad) |_| pow10 *= 10;
            var rlen64: u64 = base.digits[0];
            var rlen64_ndigits: usize = 1;
            while (rlen64_ndigits < res_ndigits and rlen64_ndigits < 4) {
                rlen64 *= 10000;
                if (rlen64_ndigits < base.ndigits) rlen64 += base.digits[rlen64_ndigits];
                rlen64_ndigits += 1;
            }
            var digits: [40]u16 = undefined;
            while (true) {
                if (ctx.session.control) |active| try active.checkpoint();
                var rand: u64 = if (rlen64_ndigits == res_ndigits and pow10 != 1)
                    state.uintRange(0, rlen64 / pow10) * pow10
                else
                    state.uintRange(0, rlen64);
                var index = rlen64_ndigits;
                while (index > 0) {
                    index -= 1;
                    digits[index] = @intCast(rand % 10000);
                    rand /= 10000;
                }
                var whole_ndigits = res_ndigits;
                if (pow10 != 1) whole_ndigits -= 1;
                var i = rlen64_ndigits;
                while (i + 3 < whole_ndigits) {
                    var chunk = state.uintRange(0, 10000 * 10000 * 10000 * 10000 - 1);
                    for (0..4) |_| {
                        digits[i] = @intCast(chunk % 10000);
                        chunk /= 10000;
                        i += 1;
                    }
                }
                while (i < whole_ndigits) : (i += 1) digits[i] = @intCast(state.uintRange(0, 9999));
                if (i < res_ndigits) digits[i] = @intCast(state.uintRange(0, 10000 / pow10 - 1) * pow10);
                const candidate = try NOps.fromBase10000(digits[0..res_ndigits], base.weight, false, rscale);
                if (numeric.compareValues(&candidate, &rlen) <= 0) {
                    // add_var: the result keeps the larger scale, rscale.
                    return .{ .numeric = try NOps.add(&candidate, rmin) };
                }
            }
        }

        fn strongRandom(ctx: *const E.Context, out: []u8) Error!void {
            const fill = ctx.session.entropy orelse return describe(ctx, error.InternalError, "could not generate random values", .{});
            if (!fill(out)) return describe(ctx, error.InternalError, "could not generate random values", .{});
        }

        /// The wall clock in nanoseconds since the Unix epoch.
        fn clockNs(ctx: *const E.Context) Error!i64 {
            const clock = ctx.session.clock orelse return error.ClockUnavailable;
            const us = clock() orelse return error.ClockUnavailable;
            return (us + unix_days * usecs_per_day) * 1000;
        }

        noinline fn uuidCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            if (f == .gen_random_uuid) {
                var random_bytes: [16]u8 = undefined;
                try strongRandom(ctx, &random_bytes);
                return .{ .uuid = uuidV4(&random_bytes) };
            }
            var shift: ?temporal.Interval = null;
            if (n.b != none) {
                const cell = try E.eval(ctx, n.b);
                if (cell == .null_value) return .null_value;
                shift = cell.interval;
            }
            // get_real_time_ns_ascending: per-session monotonic steps.
            var ns = try clockNs(ctx);
            if (ctx.session.prng) |state| {
                if (state.previous_ns + uuidv7_step_ns >= ns) ns = state.previous_ns + uuidv7_step_ns;
                state.previous_ns = ns;
            }
            var tail: [8]u8 = undefined;
            if (shift) |span| {
                // uuidv7(interval): infinite shifts and times outside the
                // 48-bit millisecond field are 22008.
                if (!temporal.finiteInterval(span)) {
                    if (ctx.session.report) |report| _ = report.begin(error.DatetimeFieldOverflow).message("interval out of range for UUID version 7", .{}).detail("UUID version 7 does not support infinite intervals.", .{});
                    return error.DatetimeFieldOverflow;
                }
                const us = @divFloor(ns, 1000) - unix_days * usecs_per_day;
                const moved = try temporal.timestamptzPlus(us, span, &ctx.session.zone);
                const unix_us = moved + unix_days * usecs_per_day;
                if (unix_us < 0 or @divFloor(unix_us, 1000) > (1 << 48) - 1) {
                    if (ctx.session.report) |report| _ = report.begin(error.DatetimeFieldOverflow).message("timestamp out of range for UUID version 7", .{}).detail("UUID version 7 supports timestamps from 1970-01-01 to approximately year 10889.", .{});
                    return error.DatetimeFieldOverflow;
                }
                try strongRandom(ctx, &tail);
                return .{ .uuid = uuidV7At(@divFloor(unix_us, 1000), @mod(unix_us, 1000) * 1000 + @mod(ns, 1000), &tail) };
            }
            try strongRandom(ctx, &tail);
            return .{ .uuid = uuidV7(ns, &tail) };
        }

        /// timeofday(): the current wall-clock time as text, PostgreSQL's
        /// "%a %b %d %H:%M:%S.%06d %Y %Z" in the session time zone.
        noinline fn timeOfDay(ctx: *const E.Context) Error!V.Cell {
            const clock = ctx.session.clock orelse return error.ClockUnavailable;
            const now = clock() orelse return error.ClockUnavailable;
            var zone_name: @import("tzif.sig").Name = .{};
            temporal.zoneAbbrev(&ctx.session.zone, now, &zone_name);
            const offset = temporal.offsetAt(&ctx.session.zone, now);
            const local = now + @as(i64, offset) * temporal.usecs_per_second;
            const days = @divFloor(local, temporal.usecs_per_day);
            const in_day: u64 = @intCast(local - days * temporal.usecs_per_day);
            const civil = temporal.civilOf(days);
            // Day 0 of the PostgreSQL epoch (2000-01-01) was a Saturday.
            const day_names = [_][]const u8{ "Sat", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri" };
            const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
            const seconds = in_day / 1000000;
            var buffer: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "{s} {s} {d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>6} {d} {s}", .{
                day_names[@intCast(@mod(days, 7))], month_names[@intCast(civil.month - 1)], @as(u64, @intCast(civil.day)),
                seconds / 3600, (seconds / 60) % 60, seconds % 60, in_day % 1000000, civil.year, zone_name.slice(),
            }) catch return error.TextCapacity;
            return E.textCell(text);
        }

        /// CheckVarSlotCompatibility: the column a view reads was dropped
        /// or changed its type without the view knowing.
        /// A compressed column's value restored in the statement's value
        /// memory, or (scope_flag) a by-value result computed from such
        /// values, whose memory is given back.
        noinline fn compressedValue(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            if (n.integer & compression_bind.scope_flag == 0) return Io.unpacked(try E.eval(ctx, n.b), ctx.session);
            const region = Io.spillRegion(ctx.session) orelse return E.eval(ctx, n.b);
            const mark = region.used;
            const out = try E.eval(ctx, n.b);
            region.used = mark;
            return out;
        }

        /// The compressed value `cell` is as it is stored; null: a plain one.
        fn storedValue(ctx: *const E.Context, cell: *const V.Cell) ?[]const u8 {
            const heap = ctx.session.packed_values orelse return null;
            return heap.packedValue(V.outOfLine(cell) orelse return null);
        }

        noinline fn lostColumn(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var parts: [6]V.Cell = undefined;
            var item = n.b;
            for (&parts) |*part| {
                part.* = try E.eval(ctx, item);
                if (part.* != .text) return .null_value;
                item = ctx.pool.nodes[item].next;
            }
            const report = ctx.session.report;
            const wanted = parts[4].text.slice();
            if (wanted.len == 0) {
                if (report) |to| _ = to.begin(error.ColumnNotFound).message("attribute {s} of type {s} has been dropped", .{ parts[0].text.slice(), parts[1].text.slice() });
                return error.ColumnNotFound;
            }
            if (report) |to| _ = to.begin(error.TypeMismatch).message("attribute {s} of type {s} has wrong type", .{ parts[0].text.slice(), parts[1].text.slice() })
                .detail("Table has type {s}, but query expects {s}.", .{ wanted, parts[5].text.slice() });
            return error.TypeMismatch;
        }

        noinline fn sleepCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const argument = try E.eval(ctx, n.b);
            if (argument == .null_value) return voidCell();
            const clock = ctx.session.clock orelse return error.ClockUnavailable;
            const start = clock() orelse return error.ClockUnavailable;
            const deadline: i64 = switch (f) {
                .pg_sleep => blk: {
                    const secs = argument.float8;
                    if (!(secs > 0)) return voidCell();
                    const span = secs * 1000000.0;
                    break :blk if (span >= 9.0e18) std.math.maxInt(i64) else start +| @as(i64, @intFromFloat(@ceil(span)));
                },
                .pg_sleep_for => try temporal.timestamptzPlus(start, argument.interval, &ctx.session.zone),
                else => argument.timestamptz,
            };
            // Relative sleeps measure elapsed time, so wall-clock corrections
            // cannot shorten or extend them. Absolute sleep_until retains its
            // wall-time deadline. Avoid duration*1000 overflow for huge delays.
            const monotonic = if (f == .pg_sleep_until) null else ctx.session.monotonic_clock;
            const origin = if (monotonic) |read| read() else start;
            const duration = deadline -| start;
            // Sleep in steps of at most 10 ms, polling for cancellation
            // (statement_timeout, cancel requests) between them; without a
            // sleep hook, wait on the clock and poll once a millisecond.
            var polled: i64 = 0;
            while (true) {
                const elapsed = if (monotonic) |read| @divFloor(read() -| origin, 1000) else
                    (clock() orelse return error.ClockUnavailable) -| origin;
                if (elapsed >= duration) break;
                if (ctx.session.sleep != null or elapsed -| polled >= 1000) {
                    if (ctx.session.control) |active| try active.checkpoint();
                    polled = elapsed;
                }
                const remaining: u64 = @intCast(duration -| elapsed);
                if (ctx.session.sleep) |pause| pause(@min(remaining, 10000));
            }
            return voidCell();
        }

        fn byteaBytes(bytes: []const u8) Error!V.Cell {
            if (bytes.len > config.text_bytes) return error.TextCapacity;
            var text: V.Text = .{ .len = bytes.len };
            @memcpy(text.bytes[0..bytes.len], bytes);
            return .{ .bytea = text };
        }

        /// pgcrypto and uuid-ossp (all strict).
        noinline fn extensionCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [3]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            switch (f) {
                .digest, .hmac => {
                    const name = cells[evaluated.count - 1].text.slice();
                    const algorithm = pgcrypto.algorithmOf(name) orelse return describe(ctx, error.InvalidParameterValue, "Cannot use \"{s}\": No such hash algorithm", .{name});
                    var out: [64]u8 = undefined;
                    const length = if (f == .digest) pgcrypto.digest(algorithm, textOf(&cells[0]), &out) else pgcrypto.hmac(algorithm, textOf(&cells[0]), textOf(&cells[1]), &out);
                    return byteaBytes(out[0..length]);
                },
                .gen_random_bytes => {
                    const count = cells[0].integer;
                    if (count < 1 or count > 1024) {
                        if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("Length not in range", .{}).state("39000");
                        return error.InvalidParameterValue;
                    }
                    if (count > config.text_bytes) return error.TextCapacity;
                    var text: V.Text = .{ .len = @intCast(count) };
                    try strongRandom(ctx, text.bytes[0..text.len]);
                    return .{ .bytea = text };
                },
                .crypt => {
                    var out: [pgcrypto.crypt_bytes]u8 = undefined;
                    var failure: pgcrypto.CryptFailure = .none;
                    const result = pgcrypto.crypt(textOf(&cells[0]), textOf(&cells[1]), &out, &failure) catch |err| return switch (failure) {
                        .invalid_salt => describe(ctx, err, "invalid salt", .{}),
                        .unsupported_salt => describe(ctx, err, "crypt() with a DES or extended DES salt is not supported", .{}),
                        .none => err,
                    };
                    return E.textCell(result);
                },
                .gen_salt => {
                    var random_bytes: [16]u8 = undefined;
                    try strongRandom(ctx, &random_bytes);
                    var out: [32]u8 = undefined;
                    var failure: pgcrypto.SaltFailure = .none;
                    const rounds: ?i64 = if (evaluated.count == 2) cells[1].integer else null;
                    const salt = pgcrypto.genSalt(textOf(&cells[0]), rounds, &random_bytes, &out, &failure) catch |err| return switch (failure) {
                        .unknown => describe(ctx, err, "gen_salt: Unknown salt algorithm", .{}),
                        .rounds => describe(ctx, err, "gen_salt: Incorrect number of rounds", .{}),
                        .unsupported => describe(ctx, err, "gen_salt: DES and extended DES salts are not supported", .{}),
                        .none => err,
                    };
                    return E.textCell(salt);
                },
                .uuid_nil => return .{ .uuid = uuid_ossp.nil },
                .uuid_ns_dns => return .{ .uuid = uuid_ossp.ns_dns },
                .uuid_ns_url => return .{ .uuid = uuid_ossp.ns_url },
                .uuid_ns_oid => return .{ .uuid = uuid_ossp.ns_oid },
                .uuid_ns_x500 => return .{ .uuid = uuid_ossp.ns_x500 },
                .uuid_generate_v3, .uuid_generate_v5 => return .{ .uuid = uuid_ossp.nameBased(&cells[0].uuid, textOf(&cells[1]), f == .uuid_generate_v5) },
                .uuid_generate_v4 => {
                    var random_bytes: [16]u8 = undefined;
                    try strongRandom(ctx, &random_bytes);
                    return .{ .uuid = uuid_ossp.random(&random_bytes) };
                },
                .uuid_generate_v1, .uuid_generate_v1mc => {
                    var random_bytes: [8]u8 = undefined;
                    try strongRandom(ctx, &random_bytes);
                    const ns = try clockNs(ctx);
                    return .{ .uuid = uuid_ossp.timeBased(@divFloor(ns, 1000), &random_bytes) };
                },
                else => return error.UnsupportedStatement,
            }
        }

        /// pg_trgm.similarity_threshold (a custom setting; 0.3 unset).
        fn trigramThreshold(ctx: *const E.Context) f64 {
            const hook = ctx.session.engine orelse return pg_trgm.default_threshold;
            var out: [64]u8 = undefined;
            const reply = hook.call(hook.ptr, .current_setting, "pg_trgm.similarity_threshold", "", 0, 0, 1, &out) catch return pg_trgm.default_threshold;
            if (reply.null_value or reply.len == 0) return pg_trgm.default_threshold;
            return std.fmt.parseFloat(f64, out[0..reply.len]) catch pg_trgm.default_threshold;
        }

        /// pg_trgm (all strict).
        noinline fn trigramCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const control = ctx.session.control;
            switch (f) {
                .show_limit => return .{ .float4 = @floatCast(trigramThreshold(ctx)) },
                .set_limit => {
                    const limit = cells[0].float4;
                    if (!(limit >= 0 and limit <= 1)) return describe(ctx, error.InternalError, "wrong limit, should be between 0 and 1", .{});
                    const hook = ctx.session.engine orelse return error.UnsupportedStatement;
                    var shown: [32]u8 = undefined;
                    const text = std.fmt.bufPrint(&shown, "{d}", .{limit}) catch return error.TextCapacity;
                    var out: [64]u8 = undefined;
                    _ = try hook.call(hook.ptr, .set_config, "pg_trgm.similarity_threshold", text, 0, 0, 0, &out);
                    return .{ .float4 = limit };
                },
                .show_trgm => {
                    var trigrams: [pg_trgm.max_trigrams]pg_trgm.Trigram = undefined;
                    const count = try pg_trgm.generate(textOf(&cells[0]), &trigrams, control);
                    var shape: array_module.Shape = .{ .element = .text, .ndim = if (count == 0) 0 else 1 };
                    shape.dims[0] = @intCast(count);
                    var out: V.Text = .{};
                    var writer = try V.Arrays.Writer.begin(&out, &shape);
                    for (trigrams[0..count]) |*trigram| {
                        var shown: [8]u8 = undefined;
                        const element = try E.textCell(pg_trgm.showText(trigram, &shown));
                        try writer.append(&element);
                    }
                    return .{ .array = out };
                },
                else => {},
            }
            var left: [pg_trgm.max_trigrams]pg_trgm.Trigram = undefined;
            var right: [pg_trgm.max_trigrams]pg_trgm.Trigram = undefined;
            const left_count = try pg_trgm.generate(textOf(&cells[0]), &left, control);
            const right_count = try pg_trgm.generate(textOf(&cells[1]), &right, control);
            const result = pg_trgm.similarity(left[0..left_count], right[0..right_count]);
            return switch (f) {
                .similarity => .{ .float4 = result },
                .similarity_dist => .{ .float4 = 1.0 - result },
                else => .{ .boolean = @as(f64, result) >= trigramThreshold(ctx) },
            };
        }

        /// getWeights: a one-dimensional float4[] of at least four
        /// weights {D, C, B, A}, no NULLs; a negative weight takes the
        /// default, one above 1 is out of range.
        fn rankWeights(ctx: *const E.Context, cell: *const V.Cell, weights: *[4]f32) Error!void {
            const bytes = cell.array.slice();
            const layout = V.Arrays.shape(bytes);
            if (layout.ndim != 1) return describe(ctx, error.ArraySubscriptError, "array of weight must be one-dimensional", .{});
            if (layout.count() < 4) return describe(ctx, error.ArraySubscriptError, "array of weight is too short", .{});
            if (layout.has_nulls) return describe(ctx, error.NullValueNotAllowed, "array of weight must not contain nulls", .{});
            var reader = V.Arrays.Reader.init(bytes);
            var element: V.Cell = .null_value;
            for (weights, text_search_rank.default_weights) |*weight, default| {
                if (!reader.next(&element)) return error.ArraySubscriptError;
                const given: f32 = switch (element) {
                    .float4 => |value| value,
                    .float8 => |value| @floatCast(value),
                    .null_value => return describe(ctx, error.NullValueNotAllowed, "array of weight must not contain nulls", .{}),
                    else => return error.TypeMismatch,
                };
                weight.* = if (given >= 0) given else default;
                if (weight.* > 1.0) return describe(ctx, error.InvalidParameterValue, "weight out of range", .{});
            }
        }

        /// ts_rank / ts_rank_cd ([weights,] vector, query [, normalization]).
        noinline fn rankCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const TS = Io.TextSearch;
            const R = text_search_rank.Rank(TS);
            var cells: [4]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const weighted = cells[0] == .array;
            var weights = text_search_rank.default_weights;
            if (weighted) try rankWeights(ctx, &cells[0], &weights);
            const first: usize = if (weighted) 1 else 0;
            if (evaluated.count < first + 2) return error.UndefinedFunction;
            const method: i64 = if (evaluated.count > first + 2) cells[first + 2].integer else 0;
            var vector: TS.Vector = undefined;
            try TS.readVector(cells[first].tsvector.slice(), &vector);
            var query: TS.Query = .{};
            try TS.readQuery(cells[first + 1].tsquery.slice(), &query, .as_is);
            const result = if (f == .ts_rank) try R.rank(&weights, &vector, &query, method) else try R.rankCd(&weights, &vector, &query, method, ctx.session.control);
            return .{ .float4 = result };
        }

        /// The tsquery operators (tsquery_op.c) and ts_lexize over the
        /// built-in dictionaries (an empty array for a stop word).
        noinline fn tsqueryCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            const TS = Io.TextSearch;
            var cells: [3]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            var out: TS.Out = .{};
            switch (f) {
                .tsquery_and => try TS.joinQueries(cells[0].tsquery.slice(), cells[1].tsquery.slice(), .@"and", 0, &out),
                .tsquery_or => try TS.joinQueries(cells[0].tsquery.slice(), cells[1].tsquery.slice(), .@"or", 0, &out),
                .tsquery_phrase => {
                    var distance: i64 = 1;
                    if (evaluated.count == 3) {
                        distance = cells[2].integer;
                        if (distance < 0 or distance > text_search_max_distance)
                            return describe(ctx, error.InvalidParameterValue, "distance in phrase operator must be an integer value between zero and {d} inclusive", .{text_search_max_distance});
                    }
                    try TS.joinQueries(cells[0].tsquery.slice(), cells[1].tsquery.slice(), .phrase, @intCast(distance), &out);
                },
                .tsquery_not => try TS.negateQuery(cells[0].tsquery.slice(), &out),
                .tsq_mcontains => return .{ .boolean = try TS.queryContains(cells[0].tsquery.slice(), cells[1].tsquery.slice()) },
                .tsq_mcontained => return .{ .boolean = try TS.queryContains(cells[1].tsquery.slice(), cells[0].tsquery.slice()) },
                .ts_lexize => {
                    const name = cells[0].text.slice();
                    const dictionary = text_search.dictionaryByName(name) orelse {
                        // A dictionary of the user's own (types lane round 5).
                        const ts_catalog = E.textSearchCatalog(ctx) orelse
                            return describe(ctx, error.UndefinedObject, "text search dictionary \"{s}\" does not exist", .{name});
                        const oid = (try ts_catalog.dictionary_oid(ts_catalog.ptr, name, true)) orelse
                            return describe(ctx, error.UndefinedObject, "text search dictionary \"{s}\" does not exist", .{name});
                        var registry: text_search_dict.Registry = .{ .catalog = ts_catalog };
                        var lexemes: text_search_dict.Lexemes = .{};
                        if (!try registry.lexizeOnce(oid, cells[1].text.slice(), &lexemes)) return .null_value;
                        var result: V.Text = .{};
                        var writer = try V.Arrays.Writer.begin(&result, &.{ .element = .text, .ndim = if (lexemes.count == 0) 0 else 1, .dims = .{ @intCast(lexemes.count), 0, 0, 0, 0, 0 } });
                        for (0..lexemes.count) |index| {
                            const cell = try E.textCell(lexemes.text(index));
                            try writer.append(&cell);
                        }
                        return .{ .array = result };
                    };
                    var buffer: TS.WordBuffer = undefined;
                    var stemmed: TS.StemBuffer = undefined;
                    const lexeme = try TS.lexizeWord(dictionary, cells[1].text.slice(), &buffer, &stemmed);
                    var result: V.Text = .{};
                    var writer = try V.Arrays.Writer.begin(&result, &.{ .element = .text, .ndim = if (lexeme == null) 0 else 1, .dims = .{ if (lexeme == null) 0 else 1, 0, 0, 0, 0, 0 } });
                    if (lexeme) |word| {
                        const cell = try E.textCell(word);
                        try writer.append(&cell);
                    }
                    return .{ .array = result };
                },
                else => unreachable,
            }
            return .{ .tsquery = try Io.textIn(out.slice(), ctx.session) };
        }

        /// MAXENTRYPOS: the largest phrase distance.
        const text_search_max_distance: i64 = 16384;

        /// websearch_to_tsquery([config,] text): one argument uses
        /// default_text_search_config.
        /// ts_headline (wparser.c ts_headline_byid_opt and its json /
        /// jsonb forms): the options parse (and fail) before the document
        /// is read; a json or jsonb document keeps its shape with every
        /// string value replaced by its headline.
        noinline fn headlineCall(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const TS = Io.TextSearch;
            const H = text_search_headline.Headline(TS);
            var cells: [4]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const default_config = n.integer & default_config_flag != 0;
            const first: usize = if (default_config) 0 else 1;
            const ts_config: TS.Configuration = if (default_config)
                (if (ctx.session.text_search_config == 0) .simple else .english)
            else
                try TS.configByName(cells[0].text.slice());
            var doc_id = n.b;
            for (0..first) |_| doc_id = node(ctx, doc_id).next;
            const doc_type = node(ctx, doc_id).ty;
            var query: TS.Query = .{};
            try TS.readQuery(cells[first + 1].tsquery.slice(), &query, .as_is);
            var option_bytes: [TS.text_capacity]u8 = undefined;
            var options: text_search_headline.Options = .{};
            if (evaluated.count > first + 2) options = try text_search_headline.parseOptions(cells[first + 2].text.slice(), &option_bytes, ctx.session.report);
            var prs: H.Parsed = undefined;
            const control = ctx.session.control;
            if (doc_type == .jsonb or doc_type == .json) {
                var unescaped: [TS.text_capacity]u8 = undefined;
                var scratch: [2 * TS.text_capacity]u8 = undefined;
                var run: H.Run = .{ .prs = &prs, .query = &query, .config = ts_config, .options = options, .control = control, .unescaped = &unescaped, .scratch = &scratch };
                if (doc_type == .jsonb) {
                    var claim: Io.TopClaim = .{};
                    defer claim.release();
                    var out: J.Buffer = .{ .wide = claim.take(ctx.session, 2) };
                    try H.jsonb(J, &run, cells[first].jsonb.slice(), 0, &out);
                    const bytes = out.written();
                    if (bytes.len <= config.text_bytes) {
                        var text: V.Text = .{ .len = bytes.len };
                        @memcpy(text.bytes[0..bytes.len], bytes);
                        return .{ .jsonb = text };
                    }
                    return .{ .jsonb = try Io.textIn(bytes, ctx.session) };
                }
                var result: Io.Growing = undefined;
                result.init(ctx.session);
                H.jsonText(&run, cells[first].text.slice(), &result.out) catch |err| return result.failure(err);
                return .{ .text = try result.finish(ctx.session) };
            }
            var result: Io.Growing = undefined;
            result.init(ctx.session);
            H.headline(&prs, textOf(&cells[first]), &query, ts_config, options, &result.out, control) catch |err| return result.failure(err);
            return .{ .text = try result.finish(ctx.session) };
        }

        /// ts_rewrite (tsquery_rewrite.c): the 3-argument form substitutes
        /// one target; the query form runs its text as a nested read-only
        /// statement and substitutes every row's (target, substitute)
        /// pair in turn, re-preparing the tree after each.
        noinline fn rewriteCall(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const TS = Io.TextSearch;
            const RW = text_search_rewrite.Rewrite(TS);
            var cells: [3]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            var query: TS.Query = .{};
            try TS.readQuery(cells[0].tsquery.slice(), &query, .as_is);
            if (query.root == null) return cells[0];
            var t: RW.Tree = .{ .control = ctx.session.control };
            var root: ?u16 = (try RW.fromQuery(&t, &query)).?;
            try RW.prepare(&t, root.?);
            if (evaluated.count == 3) {
                var target: TS.Query = .{};
                try TS.readQuery(cells[1].tsquery.slice(), &target, .as_is);
                if (target.root == null) return cells[0];
                const ex = (try RW.fromQuery(&t, &target)).?;
                try RW.prepare(&t, ex);
                var replacement: TS.Query = .{};
                try TS.readQuery(cells[2].tsquery.slice(), &replacement, .as_is);
                const subs = try RW.fromQuery(&t, &replacement);
                root = try RW.substitute(&t, root.?, ex, subs, false);
            } else {
                const sequences = ctx.session.sequences orelse return error.UnsupportedStatement;
                const hook = sequences.xml_query orelse return error.UnsupportedStatement;
                const Sink = struct {
                    tree: *RW.Tree,
                    root: ?u16,
                    report: ?*messages.Report,

                    fn columns(raw: *anyopaque, count: usize, _: *const anyopaque, tys: [*]const types.Type, _: [*]const i32) Error!void {
                        const self: *@This() = @ptrCast(@alignCast(raw));
                        if (count != 2 or tys[0] != .tsquery or tys[1] != .tsquery) {
                            if (self.report) |r| _ = r.begin(error.InvalidParameterValue).message("ts_rewrite query must return two tsquery columns", .{});
                            return error.InvalidParameterValue;
                        }
                    }

                    fn row(raw: *anyopaque, cells_raw: *const anyopaque) Error!void {
                        const self: *@This() = @ptrCast(@alignCast(raw));
                        const current = self.root orelse return;
                        const row_cells: [*]const V.Cell = @ptrCast(@alignCast(cells_raw));
                        if (row_cells[0] == .null_value or row_cells[1] == .null_value) return;
                        var target: TS.Query = .{};
                        try TS.readQuery(row_cells[0].tsquery.slice(), &target, .as_is);
                        if (target.root == null) return;
                        const ex = (try RW.fromQuery(self.tree, &target)).?;
                        try RW.prepare(self.tree, ex);
                        var replacement: TS.Query = .{};
                        try TS.readQuery(row_cells[1].tsquery.slice(), &replacement, .as_is);
                        const subs = try RW.fromQuery(self.tree, &replacement);
                        self.root = try RW.substitute(self.tree, current, ex, subs, true);
                    }
                };
                var sink: Sink = .{ .tree = &t, .root = root, .report = ctx.session.report };
                try hook(sequences.ptr, cells[1].text.slice(), &.{ .context = &sink, .columns = &Sink.columns, .row = &Sink.row });
                root = sink.root;
            }
            var result: TS.Query = .{};
            try RW.toQuery(&t, root, &result);
            var out: TS.Out = .{};
            try TS.writeQuery(&result, &out);
            return .{ .tsquery = try Io.textIn(out.slice(), ctx.session) };
        }

        noinline fn webSearchCall(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const TS = Io.TextSearch;
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const default_config = evaluated.count == 1;
            const ts_config: TS.Configuration = if (default_config)
                (if (ctx.session.text_search_config == 0) .simple else .english)
            else
                try TS.configByName(cells[0].text.slice());
            var out: TS.Out = .{};
            const text = cells[if (default_config) 0 else 1].text.slice();
            E.textSearchNotice(ctx, try TS.webQuery(text, ts_config, &out), text);
            return .{ .tsquery = try Io.textIn(out.slice(), ctx.session) };
        }

        /// pg_snapshot / txid_snapshot functions, pg_xact_status /
        /// txid_status and xid8cmp (xid8funcs.c).
        noinline fn snapshotCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            if (f == .pg_current_snapshot or f == .txid_current_snapshot) {
                const hook = ctx.session.engine orelse return error.UnsupportedStatement;
                var out: [1024]u8 = undefined;
                const reply = try hook.call(hook.ptr, .current_snapshot, "", "", 0, 0, 0, &out);
                return .{ .text = try Io.textIn(out[0..reply.len], ctx.session) };
            }
            var cells: [2]V.Cell = undefined;
            const evaluated = try arguments(ctx, n, &cells);
            if (evaluated.any_null) return .null_value;
            const txid = switch (f) {
                .txid_snapshot_xmin, .txid_snapshot_xmax, .txid_snapshot_xip, .txid_visible_in_snapshot, .txid_status => true,
                else => false,
            };
            switch (f) {
                .xid8cmp => return .{ .integer = switch (std.math.order(cells[0].xid8, cells[1].xid8)) {
                    .lt => -1,
                    .eq => 0,
                    .gt => 1,
                } },
                .pg_xact_status, .txid_status => {
                    const xid: u64 = if (txid) @bitCast(cells[0].integer) else cells[0].xid8;
                    const hook = ctx.session.engine orelse return error.UnsupportedStatement;
                    var scratch: [1]u8 = undefined;
                    const reply = try hook.call(hook.ptr, .xact_status, "", "", @bitCast(xid), 0, 0, &scratch);
                    if (reply.null_value) return .null_value;
                    return E.textCell(switch (reply.integer) {
                        0 => "committed",
                        1 => "aborted",
                        else => "in progress",
                    });
                },
                else => {},
            }
            const snapshot_cell = &cells[evaluated.count - 1];
            const snap = catalog_ids.Snapshot.of(snapshot_cell.text.slice());
            switch (f) {
                .pg_snapshot_xmin => return .{ .xid8 = snap.xmin },
                .pg_snapshot_xmax => return .{ .xid8 = snap.xmax },
                .txid_snapshot_xmin => return .{ .integer = @bitCast(snap.xmin) },
                .txid_snapshot_xmax => return .{ .integer = @bitCast(snap.xmax) },
                .pg_visible_in_snapshot => return .{ .boolean = snap.visible(cells[0].xid8) },
                .txid_visible_in_snapshot => return .{ .boolean = snap.visible(@bitCast(cells[0].integer)) },
                .pg_snapshot_xip, .txid_snapshot_xip => {
                    var count: usize = 0;
                    var at: usize = 0;
                    while (snap.nextXip(&at)) |_| count += 1;
                    var shape: array_module.Shape = .{ .element = if (txid) .integer else .xid8, .ndim = if (count == 0) 0 else 1 };
                    shape.dims[0] = @intCast(count);
                    var out: V.Text = .{};
                    var writer = try Io.arrayWriter(&out, &shape, ctx.session);
                    at = 0;
                    while (snap.nextXip(&at)) |xid| {
                        const element: V.Cell = if (txid) .{ .integer = @bitCast(xid) } else .{ .xid8 = xid };
                        try writer.append(&element);
                    }
                    try Io.finishArray(&writer, ctx.session);
                    return .{ .array = out };
                },
                else => unreachable,
            }
        }

        /// pg_listening_channels' channels (Exec_ListenCommit order) as a
        /// text[]; the select list unnests it.
        noinline fn listeningChannels(ctx: *const E.Context) Error!V.Cell {
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var name: [config.name_bytes]u8 = undefined;
            var count: usize = 0;
            while (!(try hook.call(hook.ptr, .listening_channel, "", "", @intCast(count), 0, 0, &name)).null_value) count += 1;
            var shape: array_module.Shape = .{ .element = .text, .ndim = if (count == 0) 0 else 1 };
            shape.dims[0] = @intCast(count);
            var out: V.Text = .{};
            var writer = try Io.arrayWriter(&out, &shape, ctx.session);
            for (0..count) |index| {
                const reply = try hook.call(hook.ptr, .listening_channel, "", "", @intCast(index), 0, 0, &name);
                if (reply.null_value) return error.UnsupportedStatement;
                const element = try E.textCell(name[0..reply.len]);
                try writer.append(&element);
            }
            try Io.finishArray(&writer, ctx.session);
            return .{ .array = out };
        }

        /// pg_tablespace_databases(oid) (misc.c): the databases with
        /// files in a tablespace as an oid[]; the select list unnests it.
        /// Every database lives in pg_default; pg_global never has one
        /// (WARNING), and any other OID is no tablespace (WARNING).
        noinline fn tablespaceDatabases(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            if (args.any_null or args.count != 1) return .null_value;
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            const tablespace: u32 = @truncate(@as(u64, @bitCast(cells[0].integer)));
            var scratch: [1]u8 = undefined;
            // Two passes over the provider's entries: count, then write.
            var count: u32 = 0;
            if (tablespace == 1663) {
                var index: i64 = 0;
                while (true) : (index += 1) {
                    const reply = try hook.call(hook.ptr, .tablespace_database, ctx.session.database, "", index, 0, 0, &scratch);
                    if (reply.null_value) break;
                    if (reply.integer >= 0) count += 1;
                }
            } else {
                var message: [48]u8 = undefined;
                const text = if (tablespace == 1664) "global tablespace never has databases" else std.fmt.bufPrint(&message, "{d} is not a tablespace OID", .{tablespace}) catch unreachable;
                _ = try hook.call(hook.ptr, .notice, text, "", 0, 0, 1, &scratch);
            }
            var shape: array_module.Shape = .{ .element = .oid, .ndim = if (count == 0) 0 else 1 };
            shape.dims[0] = @intCast(count);
            var out: V.Text = .{};
            var writer = try Io.arrayWriter(&out, &shape, ctx.session);
            if (count != 0) {
                var index: i64 = 0;
                var written: u32 = 0;
                while (written < count) : (index += 1) {
                    const reply = try hook.call(hook.ptr, .tablespace_database, ctx.session.database, "", index, 0, 0, &scratch);
                    if (reply.null_value) return error.UnsupportedStatement;
                    if (reply.integer < 0) continue;
                    const element: V.Cell = .{ .integer = reply.integer };
                    try writer.append(&element);
                    written += 1;
                }
            }
            try Io.finishArray(&writer, ctx.session);
            return .{ .array = out };
        }

        /// pg_current_logfile([format]) (misc.c): EXECUTE first (the
        /// function's ACL), then the format check (22023); without a
        /// logging collector there is no current_logfiles file: NULL.
        noinline fn currentLogfile(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var scratch: [1]u8 = undefined;
            _ = try hook.call(hook.ptr, .builtin_execute, "pg_current_logfile", "", if (args.count == 0) 3800 else 3801, 0, 0, &scratch);
            if (args.count == 1 and !args.any_null) {
                const format_name = textOf(&cells[0]);
                if (!std.mem.eql(u8, format_name, "stderr") and !std.mem.eql(u8, format_name, "csvlog") and !std.mem.eql(u8, format_name, "jsonlog")) {
                    if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("log format \"{s}\" is not supported", .{format_name})
                        .hint("The supported log formats are \"stderr\", \"csvlog\", and \"jsonlog\".", .{});
                    return error.InvalidParameterValue;
                }
            }
            return .null_value;
        }

        /// pg_read_file / pg_read_binary_file (genfile.c): EXECUTE first
        /// (the function's ACL), a NULL argument gives NULL (strict), a
        /// negative length is 22023, then the Database checks the path and
        /// reads the file; text is verified as UTF8 (pg_verifymbstr).
        noinline fn readServerFile(ctx: *const E.Context, n: *const ast.Node, binary: bool) Error!V.Cell {
            var cells: [4]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            const oids = if (binary) [4]i64{ 3828, 6209, 3827, 3295 } else [4]i64{ 3826, 6208, 2624, 3293 };
            if (args.count == 0 or args.count > 4) return error.UndefinedFunction;
            var scratch: [1]u8 = undefined;
            _ = try hook.call(hook.ptr, .builtin_execute, if (binary) "pg_read_binary_file" else "pg_read_file", "", oids[args.count - 1], 0, 0, &scratch);
            if (args.any_null) return .null_value;
            const ranged = args.count >= 3;
            const offset: i64 = if (ranged) cells[1].integer else 0;
            const length: i64 = if (ranged) cells[2].integer else -1;
            const missing_ok = (args.count == 2 and cells[1].boolean) or (args.count == 4 and cells[3].boolean);
            if (ranged and length < 0) {
                if (ctx.session.report) |report| _ = report.begin(error.InvalidParameterValue).message("requested length cannot be negative", .{});
                return error.InvalidParameterValue;
            }
            var inline_buffer: [config.text_bytes]u8 = undefined;
            const region = ctx.session.value_bytes;
            const out: []u8 = if (region) |values| values.available() else &inline_buffer;
            const reply = try hook.call(hook.ptr, .read_server_file, textOf(&cells[0]), "", offset, length, @intFromBool(missing_ok), out);
            if (reply.null_value) return .null_value;
            const bytes = out[0..reply.len];
            if (!binary) if (@import("encoding.sig").verify(@import("encoding.sig").utf8, bytes)) |failure| {
                var list: [64]u8 = undefined;
                if (ctx.session.report) |report| _ = report.begin(error.CharacterNotInRepertoire).message("invalid byte sequence for encoding \"UTF8\": {s}", .{@import("encoding.sig").byteList(bytes[failure.at..][0..failure.len], &list)});
                return error.CharacterNotInRepertoire;
            };
            if (bytes.len > config.text_bytes) region.?.used += bytes.len;
            const text = V.Text.fromValueBytes(bytes);
            return if (binary) .{ .bytea = text } else .{ .text = text };
        }

        /// pg_stat_file and pg_control_*: EXECUTE first where PUBLIC has
        /// none, a NULL argument gives NULL (strict), then the Database's
        /// one row as a record (none: NULL).
        noinline fn serverRecordCall(ctx: *const E.Context, n: *const ast.Node, record: server_sets.Record) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var scratch: [1]u8 = undefined;
            if (record == .stat_file) _ = try hook.call(hook.ptr, .builtin_execute, "pg_stat_file", "", if (args.count == 1) 2623 else 3307, 0, 0, &scratch);
            if (args.any_null) return .null_value;
            const Taker = struct {
                ctx: *const E.Context,
                record: server_sets.Record,
                out: V.Cell = .null_value,
                fn row(context: *anyopaque, values: []const V.Cell) Error!bool {
                    const taker: *@This() = @ptrCast(@alignCast(context));
                    var out: V.Text = .{};
                    var builder = try Io.recordBuilder(&out, types.record_oid, taker.ctx.session);
                    errdefer builder.discard();
                    for (server_sets.recordFields(taker.record), values) |field, *value| try builder.append(types.dataTypeOf(field.ty), -1, value);
                    try Io.finishRecord(&builder, taker.ctx.session);
                    taker.out = .{ .record = out };
                    return false;
                }
            };
            var taker: Taker = .{ .ctx = ctx, .record = record };
            var sink: server_sets.Sink(V.Cell) = .{ .context = &taker, .row = &Taker.row };
            _ = try hook.call(hook.ptr, .server_rows, if (args.count != 0) textOf(&cells[0]) else "", "", server_sets.record_base + @intFromEnum(record), 0, @intFromBool(args.count == 2 and cells[1].boolean), std.mem.asBytes(&sink));
            return taker.out;
        }

        /// pg_column_toast_chunk_id: a value kept out of its row is known by
        /// its place in the value heap (toast.sig).
        noinline fn toastChunk(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            const cell = try E.eval(ctx, n.b);
            const bytes = V.outOfLine(&cell) orelse return .null_value;
            const hook = ctx.session.engine orelse return .null_value;
            var scratch: [1]u8 = undefined;
            const reply = try hook.call(hook.ptr, .toast_chunk, bytes, "", @intCast(n.text.len), n.column, 0, &scratch);
            return if (reply.null_value) .null_value else .{ .integer = reply.integer };
        }

        /// The place of a column in an index's indkey.
        noinline fn indexPosition(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [2]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            const hook = ctx.session.engine orelse return .null_value;
            if (args.any_null) return .null_value;
            var scratch: [1]u8 = undefined;
            const reply = try hook.call(hook.ptr, .index_position, "", "", cells[0].integer, cells[1].integer, 0, &scratch);
            return if (reply.null_value) .null_value else .{ .integer = reply.integer };
        }

        noinline fn logMemoryContexts(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var scratch: [1]u8 = undefined;
            _ = try hook.call(hook.ptr, .builtin_execute, "pg_log_backend_memory_contexts", "", 4543, 0, 0, &scratch);
            if (args.any_null) return .null_value;
            return .{ .boolean = (try hook.call(hook.ptr, .log_memory, "", "", cells[0].integer, 0, 0, &scratch)).integer != 0 };
        }

        noinline fn replicationOrigin(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            var cells: [1]V.Cell = undefined;
            const args = try arguments(ctx, n, &cells);
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            const which: i64 = switch (f) {
                .pg_replication_origin_create => 0,
                .pg_replication_origin_drop => 1,
                else => 2,
            };
            const names = [_][]const u8{ "pg_replication_origin_create", "pg_replication_origin_drop", "pg_replication_origin_oid" };
            var scratch: [1]u8 = undefined;
            _ = try hook.call(hook.ptr, .builtin_execute, names[@intCast(which)], "", 6003 + which, 0, 0, &scratch);
            if (args.any_null) return .null_value;
            const reply = try hook.call(hook.ptr, .replication_origin, textOf(&cells[0]), "", which, 0, 0, &scratch);
            if (which == 1) return .{ .text = .{} };
            return if (reply.null_value) .null_value else .{ .integer = reply.integer };
        }

        noinline fn xactCall(ctx: *const E.Context, n: *const ast.Node, f: Fn) Error!V.Cell {
            _ = n;
            const hook = ctx.session.engine orelse return error.UnsupportedStatement;
            var scratch: [1]u8 = undefined;
            const only_assigned = f == .txid_current_if_assigned or f == .pg_current_xact_id_if_assigned;
            const reply = try hook.call(hook.ptr, .xact_id, "", "", 0, 0, if (only_assigned) 1 else 0, &scratch);
            if (reply.null_value) return .null_value;
            if (f == .pg_current_xact_id or f == .pg_current_xact_id_if_assigned) return .{ .xid8 = @bitCast(reply.integer) };
            return .{ .integer = reply.integer };
        }
    };
}
