//! Statement syntax trees (Layer 0, design §4.1).
//! Identifiers and string literals are spans into the caller's source and are
//! only valid for the statement. Expression nodes live in a statement-scoped,
//! caller-owned pool (Database.workspace); exhausting it or exceeding
//! Config.expr_depth raises StatementTooComplex (SQLSTATE 54001). The binder
//! annotates nodes in place (types, column indices, coerced literals).
const types = @import("types.sig");
const lexer = @import("lexer.sig");
const sequence = @import("sequence.sig");
const catalog_objects = @import("catalog_objects.sig");
const collation = @import("collation.sig");
const Error = types.Error;

/// Absent child / end of a sibling list.
pub const none: u16 = 0xffff;
/// Bytes of a grammar-raised message (Pool.parse_message).
pub const parse_message_bytes = 192;

pub const Span = struct {
    start: usize = 0,
    len: usize = 0,

    pub fn slice(self: Span, source: []const u8) []const u8 {
        return source[self.start..][0..self.len];
    }
};

/// A list kept in a statement pool (Ast.Pool names, assignments, column
/// definitions ...): `len` entries from `start`.
pub const Run = struct {
    start: u32 = 0,
    len: u32 = 0,
};

/// An identifier as written. Unquoted names fold to lower case; quoted
/// names keep their case and collapse doubled delimiters.
pub const Ident = struct {
    span: Span = .{},
    quoted: bool = false,
    /// Decoded length (quoted) or raw length.
    len: usize = 0,
};

/// Bound expression type (types.Type). Declared column and cast targets use
/// the same enum (never `unknown`) plus a typmod.
pub const Type = types.Type;
pub const TypeName = types.Type;

/// `arrow` ->, `arrow_text` ->>, `path` #>, `path_text` #>>, `contains` @>,
/// `contained` <@, `exists` ?.
/// array_any's `integer` for `x [NOT] [I]LIKE ANY|ALL (array)`.
pub const like_any_flag: i64 = 1;
pub const not_like_any_flag: i64 = 2;
/// array_any's `integer` for `x ~ ANY|ALL (array)` (~*, !~, !~*: with
/// `insensitive` and not_like_any_flag).
pub const regex_any_flag: i64 = 4;

pub const Op = enum { add, sub, mul, div, mod, concat, eq, ne, lt, le, gt, ge, neg, pos, arrow, arrow_text, path, path_text, contains, contained, exists, is_distinct, is_not_distinct,
    // Integer bitwise operators (B11): & | # << >> and prefix ~.
    bit_and, bit_or, bit_xor, shift_left, shift_right, bit_not,
    // Array/range overlap && (B11 advanced types).
    overlap,
    // Range &< &> -|-.
    over_left, over_right, adjacent,
    // Network <<= and >>=.
    within_eq, contains_eq,
    // Geometric <-> (distance) and ~= (same as).
    distance, same,
    // The other geometric operators (geo_ops.sig): <^ >^ <<| |>> &<| |&>
    // ?# ?- ?-| ?|| ## and prefix @-@ (# is bit_xor, ?| exists_any and
    // prefix @@ path_match).
    below, above, strict_below, strict_above, over_below, over_above, intersects, horizontal, perpendicular, parallel, closest, length,
    // JSONB #- ?| ?& and SQL/JSON path @? @@ (B11 json-agg lane); the
    // binder rewrites them into calls of the *_op functions.
    delete_path, exists_any, exists_all, path_exists, path_match,
    // POSIX regular expression match (B11 text): ~ ~* !~ !~* with the
    // node's `insensitive` / `negated`. A `.like` node with this op is
    // SIMILAR TO (its pattern converted by similar_to_escape).
    regex_match,
    // Full text search @@ (tsvector @@ tsquery, either order).
    text_match,
    // record_image_eq ... record_image_ge: *= *<> *< *<= *> *>= (B11 wave
    // 6, records lane).
    image_eq, image_ne, image_lt, image_le, image_gt, image_ge,
    // Prefix !! (tsquery_not; jsontext lane).
    tsquery_not,
    // text_pattern_ops ~<~ ~<=~ ~>=~ ~>~: bytewise text order (types lane).
    pattern_lt, pattern_le, pattern_ge, pattern_gt,
    // A CREATE OPERATOR operator (round 2, routines lane): the node's
    // `text` spans its name; the binder resolves it to its function.
    user_operator };

pub const DateAddPart = enum { days, weeks, months, quarters, years };

/// Built-in functions bound by name.
pub const Func = enum { none, grouping, window_call, to_char, now, transaction_timestamp, statement_timestamp, clock_timestamp, current_timestamp, current_date, jsonb_typeof, jsonb_array_length, nextval, currval, setval, lastval, identity_next, lo_create, lo_creat, lo_unlink, lo_from_bytea, lo_get, lo_truncate, lo_truncate64, lo_import, lo_export, current_database, current_schema, to_regtype, to_regclass, format_type, pg_get_expr, regclass_in, regtype_in, regclass_out, regtype_out, round, abs, ceil, floor, trunc, sign, sqrt, greatest, least,
    // String functions (B11, functions_string.sig).
    lower, upper, initcap, char_length, octet_length, bit_length, substring, btrim, ltrim, rtrim, strpos, replace, left, right, repeat, reverse, lpad, rpad, split_part, starts_with, ascii, chr, translate, concat, concat_ws, overlay, to_hex,
    // Mathematical functions (B11, numeric_math.sig).
    power, ln, log, log10, exp, mod, div, pi, degrees, radians, cbrt, sin, cos, tan, cot, asin, acos, atan, atan2, gcd, lcm, scale, min_scale, trim_scale,
    // Date/time functions (B11, functions_temporal.sig); *_tz are the STABLE
    // timestamptz (session time zone) overloads chosen by the binder.
    extract, extract_tz, date_part, date_part_tz, date_trunc, date_trunc_tz, date_bin, age, age_tz, justify_days, justify_hours, justify_interval, make_date, make_time, make_timestamp, make_timestamptz, date_add, date_subtract, isfinite, tds_dateadd, tds_isnull,
    // (a, b) OVERLAPS (c, d); overlaps_tz includes session-dependent zone arithmetic or coercion.
    overlaps, overlaps_tz,
    // Internal: the (Y, X) input of a two-argument aggregate, NULL when either is.
    aggregate_pair,
    // Formatting input functions (B11, functions_format.sig); STABLE.
    to_date, to_number, to_timestamp,
    // Unicode normalization (B11, functions_unicode.sig).
    normalize, is_normalized,
    // Arrays (B11 advanced types, array_eval.sig). array_constructor is
    // ARRAY[...] (arguments are elements or sub-arrays); array_subscript is
    // base[...]... with its subscript layout in `integer` (array_eval.sig);
    // array_any is `a op ANY/ALL (array)` encoded like in_subquery (op,
    // negated for ALL).
    array_constructor, array_subquery, array_subscript, array_any, array_length, cardinality, array_ndims, array_dims, array_lower, array_upper,
    array_append, array_prepend, array_cat, array_to_string,
    // Ranges (B11 advanced types, range_eval.sig): int4range(...) and the
    // other constructors (result type in the node), lower/upper of a range,
    // and the bound predicates.
    range_constructor, range_lower, range_upper, isempty, lower_inc, upper_inc, lower_inf, upper_inf,
    // Network address functions (B11 advanced types, network.sig).
    inet_host, masklen, inet_family, inet_network, broadcast, netmask,
    // Geometric functions (B11 advanced types, geometric.sig).
    point_constructor, box_constructor, area, center, width, height,
    // XML (B11 advanced types, xml.sig): XMLPARSE / XMLSERIALIZE (node
    // `integer` 1 for DOCUMENT; XMLSERIALIZE's target in cast_type/typmod)
    // and the well-formedness predicates.
    xmlparse, xmlserialize, xml_is_well_formed, xml_is_well_formed_document, xml_is_well_formed_content,
    // Session functions (tx-session lane, Database session hook; volatile).
    current_setting, set_config, pg_try_advisory_lock, pg_try_advisory_lock_shared, pg_try_advisory_xact_lock, pg_try_advisory_xact_lock_shared,
    pg_advisory_unlock, pg_advisory_unlock_shared, pg_backend_pid, pg_trigger_depth, pg_is_in_recovery,
    // Routines (B11 wave 3, routine_catalog.sig): a call of a user function
    // (`integer` its routine slot; arguments `b` -> next, converted to the
    // parameter types) and a bound routine variable (`relation` 0 a
    // parameter / PL/pgSQL variable `integer`, 1 NEW.`column`, 2
    // OLD.`column`), read from the evaluation frame.
    routine, routine_param,
    // Internal (B11 json-agg lane): the inputs of an aggregate with ORDER BY
    // keys or several arguments: `b` -> next lists the value arguments, then
    // the sort keys; `integer` is an AggregateInput layout. Exec reads its
    // members directly; evaluating it as a value is 0A000.
    aggregate_input,
    // JSONB modification, conversion and SQL/JSON path functions (B11
    // json-agg lane, json_eval.sig); *_op are the operator forms
    // (jsonb - x, #-, ?|, ?&, @?, @@), named ?column?.
    jsonb_set, jsonb_set_lax, jsonb_insert, jsonb_delete_path, jsonb_strip_nulls, jsonb_pretty, to_json, to_jsonb,
    jsonb_path_exists, jsonb_path_match, jsonb_path_query_array, jsonb_path_query_first, jsonb_exists_any, jsonb_exists_all,
    jsonb_minus_op, jsonb_delete_path_op, jsonb_exists_any_op, jsonb_exists_all_op, jsonb_path_exists_op, jsonb_path_match_op,
    // JSON_TABLE in FROM (B11 json-agg lane): the table node (`a` context
    // item, `c` row path, `b` -> next PASSING values then columns,
    // `integer` bit 0 ERROR ON ERROR), a PASSING value (`name` AS, `b`
    // value) and a column (`name`, type in cast_type/typmod, `a` PATH, `b`
    // / `c` DEFAULT ON EMPTY / ON ERROR, `integer` a JsonTableColumn).
    // Exec reads them; evaluating one as a value is 0A000.
    json_table, json_table_passing, json_table_column,
    // Catalog objects (B11 wave 3, catalog_objects.sig): comments and the
    // current / session role (STABLE).
    obj_description, col_description, shobj_description, current_user, session_user, system_user,
    // Discovery (B11 text lane): pg_typeof (the argument's type OID in
    // `integer`, set by the binder) and pg_get_serial_sequence.
    pg_typeof, pg_get_serial_sequence, pg_table_is_visible, pg_get_indexdef, pg_get_constraintdef, pg_get_triggerdef, pg_get_ruledef, pg_get_viewdef, pg_partition_ancestors,
    to_regnamespace, regnamespace_in, regnamespace_out, pg_get_statisticsobjdef_columns, pg_relation_is_publishable, pg_get_partkeydef,
    // Round 2 partitioning lane: pg_partition_root and
    // pg_get_partition_constraintdef (strict, oid -> regclass / text).
    pg_partition_root, pg_get_partition_constraintdef,
    // satisfies_hash_partition(oid, int4, int4, VARIADIC "any") (not
    // strict: NULL modulus / remainder / array is false).
    satisfies_hash_partition,
    // Regular expressions (B11 text lane, regex.sig).
    regexp_like, similar_to_escape,
    // Full text search (B11 text lane, text_search.sig): the first argument
    // is the regconfig name.
    to_tsvector, to_tsquery, plainto_tsquery, phraseto_tsquery, mysql_ifnull, mysql_date_add, mysql_last_insert_id, sind, cosd, acldefault, pg_encoding_to_char, current_schemas, array_remove, to_regproc,
    quote_ident, quote_literal, pg_get_userbyid, pg_tablespace_location,
    pg_get_function_arguments, pg_get_function_identity_arguments, pg_get_function_result, pg_get_function_sqlbody,
    // void-returning session functions (B11 wave-4 types-ext, Database
    // session hook; volatile).
    pg_notify, pg_advisory_lock, pg_advisory_lock_shared, pg_advisory_xact_lock, pg_advisory_xact_lock_shared, pg_advisory_unlock_all,
    // Arrays (B11 wave-4 types-ext, array_eval.sig): the remaining
    // array_userfuncs.c functions, width_bucket(anycompatible,
    // anycompatiblearray) and the element / slice assignment of UPDATE
    // SET a[...] = v (array_set: `b` the base, the new value, then the
    // subscripts; its layout in `integer` as for array_subscript).
    array_position, array_positions, array_replace, trim_array, array_fill, array_reverse, array_sort, array_sample, array_shuffle,
    string_to_array, array_width_bucket, array_set,
    // Types-ext operators and functions (B11 wave 4, types_ext_eval.sig):
    // ext_op is an operator call (`integer` the Op, the operands in `b`),
    // named ?column?; then the network and macaddr8 functions.
    ext_op, inet_abbrev, set_masklen, hostmask, inet_merge, inet_same_family, macaddr8_set7bit, to_macaddr8, to_macaddr, mac_trunc,
    // Geometric functions over the B11 wave-4 types (`integer` a GeoFn).
    geo_call,
    // Multiranges (B11 wave 4): the int4multirange(...) family (result
    // type in the node), multirange(anyrange), range_merge, and the range
    // accessors over a multirange (`integer` a MultirangeFn).
    multirange_constructor, multirange_of, range_merge, mr_call,
    // SQL/XML publishing (B11 wave 4, xml_publish.sig): XMLELEMENT (`b` an
    // xml_name, then xml_attribute nodes, `integer` their count, then the
    // content), XMLFOREST (xml_attribute nodes), XMLCONCAT, XMLCOMMENT,
    // XMLPI (xml_name, optional content) and XMLROOT (`integer`: bit 0
    // a version argument, bits 1-2 standalone 0 absent / 1 yes / 2 no /
    // 3 no value). xml_name carries an identifier in `name`; an
    // xml_attribute its name and value (`b`). Neither is a value.
    xmlelement, xmlforest, xmlconcat, xmlcomment, xmlpi, xmlroot, xml_name, xml_attribute,
    // Regular-expression functions (wave 4 text-json lane, regex_eval.sig):
    // substring_regex is substring(text, text) and substring_similar
    // substring(text, text, text) (SIMILAR ... ESCAPE). regexp_matches and
    // regexp_split_to_table return sets (FROM items or one target).
    regexp_match, regexp_matches, regexp_replace, regexp_split_to_array, regexp_split_to_table, regexp_count, regexp_instr, regexp_substr,
    substring_regex, substring_similar,
    // jsonb_path_query (and jsonb_path_query_tz): the items of a path as a
    // set (wave 4 text-json; json_eval.sig rows).
    jsonb_path_query,
    // JSON_EXISTS / JSON_VALUE / JSON_QUERY (wave 4 text-json): `a` the
    // context item, `b` -> next PASSING values (json_table_passing), `c`
    // a json_table_column describing the path, RETURNING type, wrapper,
    // quotes and ON EMPTY / ON ERROR; `integer` 0 EXISTS, 1 VALUE, 2 QUERY.
    json_query_function,
    // expr IS [NOT] JSON [VALUE|ARRAY|OBJECT|SCALAR] [WITH|WITHOUT UNIQUE
    // [KEYS]] (wave 4 text-json): `b` the operand, `integer` bits 0-1 the
    // item type (value, array, object, scalar), bit 2 WITH UNIQUE KEYS,
    // bit 3 NOT.
    is_json,
    // JSON_OBJECT / JSON_ARRAY / JSON_SCALAR / JSON_SERIALIZE (wave 4
    // text-json): `b` -> next the arguments (object: key, value pairs);
    // `integer` bits 0-1 the form (0 object, 1 array, 2 scalar, 3
    // serialize), bit 2 ABSENT ON NULL, bit 3 WITH UNIQUE KEYS; the
    // RETURNING type in cast_type / typmod.
    json_constructor,
    // tsvector / tsquery utilities (wave 4 text-json, text_search.sig):
    // length(tsvector), strip, setweight (2 or 3 arguments),
    // tsvector_to_array, array_to_tsvector, ts_delete (text or text[]),
    // ts_filter and numnode.
    tsvector_length, ts_strip, ts_setweight, tsvector_to_array, array_to_tsvector, ts_delete, ts_filter, ts_numnode,
    // SQL/XML (B11 wave 5 xml lane, xml_eval.sig): xml_call is an XmlFn
    // (`integer`) with its arguments in `b`: xpath, xpath_exists,
    // XMLEXISTS, IS DOCUMENT and the table mapping functions. XMLTABLE in
    // FROM: the table node (`a` the PASSING document, `c` the row path,
    // `b` -> next the namespaces then the columns), an XMLNAMESPACES entry
    // (`name` its prefix, `integer` 1 for DEFAULT, `b` the URI) and a
    // column (`name`, type in cast_type / typmod, `a` PATH, `b` DEFAULT,
    // `integer` an XmlTableColumn). Exec reads the table's members.
    xml_call, xmltable, xmltable_namespace, xmltable_column,
    // pg_function_is_visible(oid) and version() (B11 wave 5 catalog lane).
    pg_function_is_visible, version,
    // row_to_json(record [, pretty]) (B11 wave 5, composite lane).
    row_to_json,
    // Set-returning built-ins in a select list (ProjectSet, B11 wave 5
    // composite lane): generate_series (`integer`: 0 integer, 1 numeric,
    // 2 timestamp series), unnest and generate_subscripts.
    srf_series, srf_unnest, srf_subscripts,
    // information_schema._pg_expandarray(anyarray) -> setof (x, n).
    srf_expandarray,
    // Access privilege inquiry (privileges lane, B11 wave 5): an optional
    // user, the object, has_column_privilege's column, then the privilege
    // text; bit i of `integer` marks argument i as an OID or a number.
    has_table_privilege, has_column_privilege, has_any_column_privilege, has_schema_privilege,
    has_sequence_privilege, has_type_privilege, pg_has_role,
    // Wave 5 (text-json-time): width_bucket(operand, low, high, count), the
    // hyperbolic functions and the remaining degree-based trigonometry.
    width_bucket, sinh, cosh, tanh, asinh, acosh, atanh, tand, cotd, asind, acosd, atand, atan2d, factorial,
    // SQL niladic datetime functions (F051-07/08); the node typmod is the
    // optional precision, as for CURRENT_TIMESTAMP(p).
    localtime, localtimestamp, current_time,
    // JSON_TABLE NESTED [PATH] 'path' [AS name] COLUMNS (...) (T827): `c`
    // the path, `b` the member list, `name` the optional path name; and a
    // path name marker (the row path's AS name) for the uniqueness check.
    json_table_nested, json_table_path_name,
    // querytree(tsquery): the query without its ! parts (wave 5).
    ts_querytree,
    // COLLATION FOR (expr) / pg_collation_for (B11 wave 6, collations):
    // `integer` holds the argument's collation OID (0: none, -1: a type
    // without collations, 42804 when it runs).
    pg_collation_for,
    // casefold(text) (PostgreSQL 18; B11 wave 6): lower() under the
    // libc provider, so it follows the input collation's ctype.
    casefold,
    // The rest of the family (privileges lane, B11 wave 6).
    has_database_privilege, has_function_privilege, has_language_privilege, has_foreign_data_wrapper_privilege,
    has_server_privilege, has_tablespace_privilege, has_parameter_privilege, has_largeobject_privilege,
    // row_security_active(table): row security applies to the current user.
    row_security_active,
    // makeaclitem(grantee, grantor, privileges, is_grantable).
    makeaclitem,
    // Temporary schemas (B11 wave 5, F531; Database session hook).
    pg_my_temp_schema, pg_is_other_temp_schema,
    // pg_type_is_visible(oid) and pg_get_functiondef(oid) (B11 wave 6,
    // catalog lane).
    pg_type_is_visible, pg_get_functiondef,
    // pg_get_function_arg_default(oid, int4) (views lane round 7).
    pg_get_function_arg_default,
    // json[b]_build_object / json[b]_build_array(VARIADIC "any") (B11
    // wave 6, catalog lane: SQLAlchemy's column reflection builds one).
    json_build_object, jsonb_build_object, json_build_array, jsonb_build_array,
    // regprocedure input and output, to_regprocedure (B11 wave 6).
    to_regprocedure, regprocedure_in, regprocedure_out,
    // regrole input and output, to_regrole (RamSQL 0.5.0 roles).
    to_regrole, regrole_in, regrole_out,
    // regoper / regoperator / regcollation / regconfig / regdictionary
    // input and output (Node.reg names the type), to_regoper,
    // to_regoperator, to_regcollation and to_regtypemod (security lane).
    to_regoper, to_regoperator, to_regcollation, to_regtypemod, regx_in, regx_out,
    // The large-object descriptor functions and lo_put in any expression
    // (security lane; large_object_command.sig holds the requests).
    lo_open, lo_close, loread, lowrite, lo_lseek, lo_lseek64, lo_tell, lo_tell64, lo_put,
    // aclexplode(aclitem[]) in a select list -> setof (grantor,
    // grantee, privilege_type, is_grantable).
    srf_aclexplode,
    // ts_token_type(parser) in a select list -> setof (tokid, alias,
    // description).
    srf_token_type,
    // pg_ls_dir, pg_ls_waldir, pg_timezone_names and their kin in a select
    // list (`integer`: the server_sets.Set).
    srf_server_set,
    // Backend signals (B12 wave 7, ddl-compat; activity.sig).
    pg_cancel_backend, pg_terminate_backend,
    // Built-ins of B11 wave 7 (functions lane, functions_builtin.sig): md5,
    // sha*, encode, decode, format, make_interval, random, gen_random_uuid,
    // ... `integer` holds a functions_builtin.Fn (bits 0-7) and flags; the
    // member is the function's pg_proc.provolatile.
    builtin_immutable, builtin_stable, builtin_volatile,
    // JSON set-returning functions and string_to_table (B11 wave 7,
    // functions lane, json_sets.sig): `integer` holds a json_sets.SetFn.
    json_set_call,
    // A long chain of binary operators of one precedence (planner lane,
    // Ast.chain_run): `a + b - c ...` past chain_run operands is cut into
    // runs of chain_step terms. Each run is an ordinary left-deep tree of
    // binary nodes; the
    // second and later ones start from a chain_carry leaf, the value of
    // the run before. `chain` holds the runs as its arguments (`b`, then
    // `next`) and is the value of the last: evaluated in a loop, with the
    // operands in written order and every operator applied as written, so
    // an expression's depth counts nesting and not the length of a chain.
    chain, chain_carry,
    // enum_first / enum_last / enum_range (tableddl lane, enum.c).
    enum_first, enum_last, enum_range,
    // JSON_ARRAY(query) (round 11 json): a scalar_subquery aggregated as
    // JSON_ARRAYAGG(q.a ABSENT ON NULL RETURNING cast_type) over its rows.
    json_array_subquery,
    // A call of a function the embedding program defines
    // (value.HostFunctionHook): `integer` is the host's id, arguments `b`
    // -> next; evaluation passes their values to the hook.
    host_function };

/// Nesting depth of JSON_TABLE NESTED PATH clauses (each level evaluates
/// its own path on the stack); deeper is 54001.
pub const json_table_nesting: usize = 8;
/// INHERITS parents after the first (storage more_parent_capacity).
pub const inherit_more: usize = 7;
/// Table-level NOT NULL elements of one CREATE TABLE.
pub const not_null_elements: usize = 8;

/// xml_call variants (xml_eval.sig).
pub const XmlFn = enum(u8) {
    xpath, xpath_exists, xmlexists, is_document,
    table_to_xml, query_to_xml, cursor_to_xml, table_to_xmlschema, query_to_xmlschema, cursor_to_xmlschema,
    table_to_xml_and_xmlschema, query_to_xml_and_xmlschema, schema_to_xml, schema_to_xmlschema, schema_to_xml_and_xmlschema,
    database_to_xml, database_to_xmlschema, database_to_xml_and_xmlschema,
};

/// XMLTABLE column flags (Node.integer of an xmltable_column).
pub const XmlTableColumn = struct {
    ordinality: bool = false,
    not_null: bool = false,
    /// NULL or NOT NULL was written (a second one is 42601).
    nullability: bool = false,

    pub fn encode(self: XmlTableColumn) i64 {
        return @as(i64, @intFromBool(self.ordinality)) | (@as(i64, @intFromBool(self.not_null)) << 1) | (@as(i64, @intFromBool(self.nullability)) << 2);
    }

    pub fn decode(raw: i64) XmlTableColumn {
        return .{ .ordinality = raw & 1 != 0, .not_null = raw & 2 != 0, .nullability = raw & 4 != 0 };
    }
};


/// mr_call variants: the range accessors applied to a multirange's span.
pub const MultirangeFn = enum(u8) { lower, upper, isempty, lower_inc, upper_inc, lower_inf, upper_inf };

/// geo_call variants (types_ext_eval.sig), chosen by name and arguments.
pub const GeoFn = enum(u8) { area, center, length, npoints, radius, diameter, isclosed, isopen, pclose, popen, slope, diagonal, bound_box, box, circle, line, lseg, path, polygon, point, ishorizontal, isvertical, isparallel, isperp, pt_contained_circle, pt_contained_poly };

/// JSON_TABLE column flags (Node.integer of a json_table_column).
pub const JsonTableColumn = struct {
    pub const Kind = enum(u2) { regular = 0, ordinality = 1, exists = 2 };
    /// ON EMPTY / ON ERROR behaviors (0: not written).
    pub const Behavior = enum(u4) { unspecified = 0, null_value = 1, error_value = 2, empty_array = 3, empty_object = 4, default_value = 5, true_value = 6, false_value = 7, unknown = 8 };
    pub const Wrapper = enum(u2) { unspecified = 0, without = 1, unconditional = 2, conditional = 3 };
    pub const Quotes = enum(u2) { unspecified = 0, keep = 1, omit = 2 };
    kind: Kind = .regular,
    format_json: bool = false,
    wrapper: Wrapper = .unspecified,
    quotes: Quotes = .unspecified,
    on_empty: Behavior = .unspecified,
    on_error: Behavior = .unspecified,
    /// Source offsets of the ON EMPTY / ON ERROR behaviors (for errors
    /// pointing at them; offsets past 2^23 read as 0).
    on_empty_at: u32 = 0,
    on_error_at: u32 = 0,

    const position_mask: u64 = (1 << 23) - 1;

    pub fn encode(self: JsonTableColumn) i64 {
        const positions: u64 = (@as(u64, self.on_empty_at & position_mask) << 16) | (@as(u64, self.on_error_at & position_mask) << 39);
        return @as(i64, @intFromEnum(self.kind)) | (@as(i64, @intFromBool(self.format_json)) << 2) | (@as(i64, @intFromEnum(self.wrapper)) << 3) |
            (@as(i64, @intFromEnum(self.quotes)) << 5) | (@as(i64, @intFromEnum(self.on_empty)) << 8) | (@as(i64, @intFromEnum(self.on_error)) << 12) |
            @as(i64, @bitCast(positions));
    }

    pub fn decode(raw: i64) JsonTableColumn {
        const word: u64 = @bitCast(raw);
        return .{
            .kind = @enumFromInt(@as(u2, @truncate(word & 3))),
            .format_json = (word >> 2) & 1 != 0,
            .wrapper = @enumFromInt(@as(u2, @truncate((word >> 3) & 3))),
            .quotes = @enumFromInt(@as(u2, @truncate((word >> 5) & 3))),
            .on_empty = behavior(word >> 8),
            .on_error = behavior(word >> 12),
            .on_empty_at = @intCast((word >> 16) & position_mask),
            .on_error_at = @intCast((word >> 39) & position_mask),
        };
    }

    fn behavior(word: u64) Behavior {
        const code: u4 = @truncate(word & 15);
        return if (code > 8) .unspecified else @enumFromInt(code);
    }
};

/// The JSONB / SQL/JSON path functions of json_eval.sig.
pub fn jsonFunction(func: Func) bool {
    return @intFromEnum(func) >= @intFromEnum(Func.jsonb_set) and @intFromEnum(func) <= @intFromEnum(Func.jsonb_path_match_op);
}

/// Conservative proof for repeated evaluation during an operator retry. Every
/// argument is checked separately by the pool walk, so wrapping a sequence,
/// clock or subquery in a pure function never makes its effects repeatable.
pub fn canRepeatFunction(func: Func) bool {
    return switch (func) {
        .grouping, .window_call, .to_char, .round, .abs, .ceil, .floor, .trunc, .sign, .sqrt, .greatest, .least => true,
        // A chain repeats when its operands do (they are its arguments).
        .chain, .chain_carry => true,
        // STABLE wave-7 built-ins repeat within a statement.
        .builtin_stable => true,
        else => immutableBuiltin(func) or func == .concat or func == .concat_ws or
            func == .extract_tz or func == .date_part_tz or func == .date_trunc_tz or func == .overlaps_tz or
            func == .to_date or func == .to_number or func == .to_timestamp,
    };
}

/// PostgreSQL immutability is stronger than retry safety. Catalogue lookups
/// and clocks depend on session/database state even with constant arguments.
pub fn immutableFunction(func: Func) bool {
    return switch (func) {
        .round, .abs, .ceil, .floor, .trunc, .sign, .sqrt, .greatest, .least, .jsonb_typeof, .jsonb_array_length => true,
        else => immutableBuiltin(func),
    };
}

/// IMMUTABLE B11 builtins (pg_proc provolatile 'i'). concat/concat_ws are
/// STABLE: they use type output functions.
pub fn immutableBuiltin(func: Func) bool {
    return switch (func) {
        .quote_ident, .quote_literal => true,
        // A chain is as immutable as its operators and operands, which
        // are its arguments and are judged one by one.
        .chain, .chain_carry => true,
        .lower, .upper, .initcap, .casefold, .char_length, .octet_length, .bit_length, .substring, .btrim, .ltrim, .rtrim, .strpos, .replace,
        .left, .right, .repeat, .reverse, .lpad, .rpad, .split_part, .starts_with, .ascii, .chr, .translate, .overlay, .to_hex => true,
        .power, .ln, .log, .log10, .exp, .mod, .div, .pi, .degrees, .radians, .cbrt, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan, .atan2, .gcd, .lcm, .scale, .min_scale, .trim_scale,
        .width_bucket, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand, .atan2d, .factorial => true,
        .extract, .date_part, .date_trunc, .date_bin, .age, .justify_days, .justify_hours, .justify_interval, .make_date, .make_time, .make_timestamp, .isfinite => true,
        .overlaps, .aggregate_pair, .normalize, .is_normalized, .mysql_date_add => true,
        .array_constructor, .array_subscript, .array_any, .array_length, .cardinality, .array_ndims, .array_dims, .array_lower, .array_upper,
        .array_append, .array_prepend, .array_cat, .array_remove => true,
        .array_position, .array_positions, .array_replace, .trim_array, .array_fill, .array_reverse, .array_sort, .string_to_array, .array_width_bucket, .array_set => true,
        .ext_op, .inet_abbrev, .set_masklen, .hostmask, .inet_merge, .inet_same_family, .macaddr8_set7bit, .to_macaddr8, .to_macaddr, .mac_trunc, .geo_call => true,
        .multirange_constructor, .multirange_of, .range_merge, .mr_call => true,
        .range_constructor, .range_lower, .range_upper, .isempty, .lower_inc, .upper_inc, .lower_inf, .upper_inf => true,
        .inet_host, .masklen, .inet_family, .inet_network, .broadcast, .netmask => true,
        .point_constructor, .box_constructor, .area, .center, .width, .height => true,
        .xmlparse, .xmlserialize, .xml_is_well_formed_document, .xml_is_well_formed_content => true,
        // to_json / to_jsonb are STABLE (timestamptz output).
        .to_json, .to_jsonb => false,
        .regexp_like, .similar_to_escape => true,
        .regexp_match, .regexp_replace, .regexp_split_to_array, .regexp_count, .regexp_instr, .regexp_substr, .substring_regex, .substring_similar => true,
        .tsvector_length, .ts_strip, .ts_setweight, .tsvector_to_array, .array_to_tsvector, .ts_delete, .ts_filter, .ts_numnode, .ts_querytree => true,
        .to_tsvector, .to_tsquery, .plainto_tsquery, .phraseto_tsquery => true,
        .builtin_immutable => true,
        else => jsonFunction(func),
    };
}

pub fn strictFunction(func: Func) bool {
    return switch (func) {
        .quote_ident, .quote_literal => true,
        .to_char, .round, .abs, .ceil, .floor, .trunc, .sign, .sqrt, .jsonb_typeof, .jsonb_array_length,
        .nextval, .currval, .setval, .lastval, .identity_next, .lo_create, .lo_creat, .lo_unlink, .lo_from_bytea, .lo_get, .lo_truncate, .lo_truncate64, .lo_import, .lo_export,
        .now, .transaction_timestamp, .statement_timestamp, .clock_timestamp,
        .current_timestamp, .current_date, .localtime, .localtimestamp, .current_time, .current_database, .current_schema, .current_schemas, .pg_encoding_to_char, .version,
        .to_regtype, .to_regclass, .to_regproc, .pg_get_expr, .acldefault, .pg_get_userbyid, .pg_tablespace_location,
        .pg_get_function_arguments, .pg_get_function_identity_arguments, .pg_get_function_result, .pg_get_function_sqlbody, .pg_get_functiondef, .pg_get_function_arg_default,
        .pg_advisory_lock, .pg_advisory_lock_shared, .pg_advisory_xact_lock, .pg_advisory_xact_lock_shared,
        .regclass_in, .regtype_in, .regclass_out, .regtype_out, .to_regnamespace, .regnamespace_in, .regnamespace_out => true,
        .to_regprocedure, .regprocedure_in, .regprocedure_out => true,
        .to_regrole, .regrole_in, .regrole_out => true,
        .to_regoper, .to_regoperator, .to_regcollation, .to_regtypemod, .regx_in, .regx_out => true,
        .lo_open, .lo_close, .loread, .lowrite, .lo_lseek, .lo_lseek64, .lo_tell, .lo_tell64, .lo_put => true,
        .lower, .upper, .initcap, .casefold, .char_length, .octet_length, .bit_length, .substring, .btrim, .ltrim, .rtrim, .strpos, .replace,
        .left, .right, .repeat, .reverse, .lpad, .rpad, .split_part, .starts_with, .ascii, .chr, .translate, .overlay, .to_hex => true,
        .power, .ln, .log, .log10, .exp, .mod, .div, .pi, .degrees, .radians, .cbrt, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan, .atan2, .gcd, .lcm, .scale, .min_scale, .trim_scale,
        .width_bucket, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand, .atan2d, .factorial => true,
        .extract, .extract_tz, .date_part, .date_part_tz, .date_trunc, .date_trunc_tz, .date_bin, .age, .age_tz, .justify_days, .justify_hours, .justify_interval, .make_date, .make_time, .make_timestamp, .make_timestamptz, .date_add, .date_subtract, .isfinite => true,
        .to_date, .to_number, .to_timestamp, .aggregate_pair, .normalize, .is_normalized => true,
        .array_length, .cardinality, .array_ndims, .array_dims, .array_lower, .array_upper => true,
        .trim_array, .array_reverse, .array_sort, .array_sample, .array_shuffle => true,
        .ext_op, .inet_abbrev, .set_masklen, .hostmask, .inet_merge, .inet_same_family, .macaddr8_set7bit, .to_macaddr8, .to_macaddr, .mac_trunc, .geo_call => true,
        .multirange_of, .range_merge, .mr_call => true,
        .xmlcomment, .xmlpi => true,
        .range_lower, .range_upper, .isempty, .lower_inc, .upper_inc, .lower_inf, .upper_inf => true,
        .inet_host, .masklen, .inet_family, .inet_network, .broadcast, .netmask => true,
        .point_constructor, .box_constructor, .area, .center, .width, .height => true,
        .xml_is_well_formed, .xml_is_well_formed_document, .xml_is_well_formed_content => true,
        // jsonb_set_lax reads NULL arguments itself.
        .jsonb_set_lax => false,
        .pg_get_serial_sequence, .pg_table_is_visible, .pg_get_indexdef, .pg_get_constraintdef, .pg_get_triggerdef, .pg_get_ruledef, .pg_get_viewdef, .pg_partition_ancestors, .pg_get_statisticsobjdef_columns, .pg_relation_is_publishable, .pg_get_partkeydef, .pg_partition_root, .pg_get_partition_constraintdef => true,
        .pg_function_is_visible, .pg_type_is_visible => true,
        .regexp_like, .similar_to_escape => true,
        .regexp_match, .regexp_matches, .regexp_replace, .regexp_split_to_array, .regexp_split_to_table, .regexp_count, .regexp_instr, .regexp_substr, .substring_regex, .substring_similar => true,
        .tsvector_length, .ts_strip, .ts_setweight, .tsvector_to_array, .array_to_tsvector, .ts_delete, .ts_filter, .ts_numnode, .ts_querytree => true,
        .to_tsvector, .to_tsquery, .plainto_tsquery, .phraseto_tsquery => true,
        else => jsonFunction(func),
    };
}

/// Set-returning built-ins (wave 4 text-json): bound only as a FROM item
/// or inside one target of a select list.
pub fn setFunction(func: Func) bool {
    return func == .regexp_matches or func == .regexp_split_to_table or func == .jsonb_path_query or func == .json_set_call;
}

/// A set-returning call a select list expands (ProjectSet): the built-ins,
/// and user set-returning routines (`boolean`).
pub fn selectSetCall(n: *const Node) bool {
    if (n.kind != .function) return false;
    return setFunction(n.func) or n.func == .srf_series or n.func == .srf_unnest or n.func == .srf_subscripts or n.func == .srf_expandarray or n.func == .srf_aclexplode or n.func == .srf_token_type or n.func == .srf_server_set or (n.func == .routine and n.boolean);
}

/// A built-in set-returning function by name, for unbound definitions
/// (a view's stored query before binding names its calls only).
pub fn setReturningName(name: []const u8) bool {
    const names = [_][]const u8{
        "generate_series", "generate_subscripts", "unnest", "regexp_matches", "regexp_split_to_table", "jsonb_path_query",
        "json_array_elements", "jsonb_array_elements", "json_array_elements_text", "jsonb_array_elements_text",
        "json_each", "jsonb_each", "json_each_text", "jsonb_each_text", "json_object_keys", "jsonb_object_keys", "aclexplode",
    };
    for (names) |known| if (types.same(known, name)) return true;
    return false;
}

/// Cast typmods marking `::regclass` / `::regtype` (OID-valued casts).
pub const regclass_typmod: i32 = -2;
pub const regtype_typmod: i32 = -3;
/// Wire metadata for MySQL DATE_ADD returning its fixed date string.
pub const mysql_date_text_typmod: i32 = -4;
pub const regnamespace_typmod: i32 = -5;
/// Result metadata for MySQL's scale-zero unsigned integer SUM.
pub const mysql_unsigned_sum_typmod: i32 = -7;
/// Contextual MySQL CAST(... AS SIGNED/UNSIGNED), distinct from assignment.
pub const mysql_integer_cast_typmod: i32 = -6;
/// Catalog columns whose wire identity differs from their value storage
/// (B11 wave 6, catalog lane): int2vector / oidvector are int2[] / oid[]
/// arrays with lower bound 0 that print space-separated; pg_node_tree is
/// text.
pub const int2vector_typmod: i32 = -8;
pub const oidvector_typmod: i32 = -9;
pub const pg_node_tree_typmod: i32 = -10;
/// pg_statistic_ext_data's columns (round 22): text of the types
/// pg_ndistinct, pg_dependencies and pg_mcv_list, and pg_statistic[] held
/// as an array of anonymous records.
pub const pg_ndistinct_typmod: i32 = -19;
pub const pg_dependencies_typmod: i32 = -20;
pub const pg_mcv_list_typmod: i32 = -21;
pub const pg_statistic_array_typmod: i32 = -22;
/// `::regprocedure` (B11 wave 6): an OID that prints as `name(argtypes)`.
pub const regprocedure_typmod: i32 = -11;
/// A date converted to compare with a timestamp[tz] (date_cmp_timestamp):
/// a date past the timestamp range orders as an infinite timestamp
/// (date2timestamp_opt_overflow) instead of failing.
pub const date_compare_typmod: i32 = -18;
/// `::regrole` (RamSQL 0.5.0 roles): an OID that prints as the role name.
pub const regrole_typmod: i32 = -12;

/// `::regoper`, `::regoperator`, `::regcollation`, `::regconfig`,
/// `::regdictionary` (security lane): OIDs that print as the object.
pub const regoper_typmod: i32 = -13;
pub const regoperator_typmod: i32 = -14;
pub const regcollation_typmod: i32 = -15;
pub const regconfig_typmod: i32 = -16;
pub const regdictionary_typmod: i32 = -17;

/// Node.reg: an OID-valued expression known to be a regclass / regtype.
pub const Reg = enum(u8) { none, regclass, regtype, regnamespace, regprocedure, regrole, regoper, regoperator, regcollation, regconfig, regdictionary };

pub fn regKind(typmod: i32) Reg {
    return switch (typmod) { regclass_typmod => .regclass, regtype_typmod => .regtype, regnamespace_typmod => .regnamespace, regprocedure_typmod => .regprocedure, regrole_typmod => .regrole,
        regoper_typmod => .regoper, regoperator_typmod => .regoperator, regcollation_typmod => .regcollation, regconfig_typmod => .regconfig, regdictionary_typmod => .regdictionary, else => .none };
}

/// The typmod marker of a reg type (-1 for none).
pub fn regTypmod(reg: Reg) i32 {
    return switch (reg) { .none => -1, .regclass => regclass_typmod, .regtype => regtype_typmod, .regnamespace => regnamespace_typmod, .regprocedure => regprocedure_typmod, .regrole => regrole_typmod,
        .regoper => regoper_typmod, .regoperator => regoperator_typmod, .regcollation => regcollation_typmod, .regconfig => regconfig_typmod, .regdictionary => regdictionary_typmod };
}

/// The pg_type OID of a reg type (oid for none).
pub fn regOid(reg: Reg) u32 {
    return switch (reg) { .none => 26, .regclass => 2205, .regtype => 2206, .regnamespace => 4089, .regprocedure => 2202, .regrole => 4096,
        .regoper => 2203, .regoperator => 2204, .regcollation => 4191, .regconfig => 3734, .regdictionary => 3769 };
}

/// The reg type of a pg_type OID (none for any other).
pub fn regFromOid(oid: u32) Reg {
    return switch (oid) { 2205 => .regclass, 2206 => .regtype, 4089 => .regnamespace, 2202 => .regprocedure, 4096 => .regrole,
        2203 => .regoper, 2204 => .regoperator, 4191 => .regcollation, 3734 => .regconfig, 3769 => .regdictionary, else => .none };
}

/// The input function a text value of a reg type is read by.
pub fn regInFunc(reg: Reg) Func {
    return switch (reg) { .regclass => .regclass_in, .regtype => .regtype_in, .regnamespace => .regnamespace_in, .regprocedure => .regprocedure_in, .regrole => .regrole_in, .none => .none, else => .regx_in };
}

/// The output function printing a reg type's OID as its object.
pub fn regOutFunc(reg: Reg) Func {
    return switch (reg) { .regclass => .regclass_out, .regtype => .regtype_out, .regnamespace => .regnamespace_out, .regprocedure => .regprocedure_out, .regrole => .regrole_out, .none => .none, else => .regx_out };
}

pub const Test = enum { is_null, is_not_null, is_true, is_not_true, is_false, is_not_false, is_unknown, is_not_unknown };

/// Aggregate functions (design §4.9). `count_star` is COUNT(*).
pub const Agg = enum { none, count, count_star, sum, avg, min, max, bool_and, bool_or,
    // Statistical (B11, aggregates_stat.sig): one-argument variance family and
    // two-argument (Y, X) float8 regression aggregates; integer bitwise folds.
    stddev_pop, stddev_samp, var_pop, var_samp, corr, covar_pop, covar_samp, regr_count, regr_sxx, regr_syy,
    regr_sxy, regr_avgx, regr_avgy, regr_slope, regr_intercept, regr_r2, bit_and, bit_or, bit_xor,
    // Collection, JSON and ordered-set aggregates (B11 json-agg lane,
    // aggregates_collect.sig). They read every input of a group (sorted by
    // their ORDER BY / WITHIN GROUP keys) and so run only on the sorted
    // grouping operator; the other operators reject them with 0A000.
    array_agg, string_agg, json_agg, jsonb_agg, json_object_agg, jsonb_object_agg,
    percentile_cont, percentile_disc, mode, hypothetical_rank, hypothetical_dense_rank, hypothetical_percent_rank, hypothetical_cume_dist,
    // Multirange aggregates (B11 wave 4): collecting, not ordered-set.
    range_agg, range_intersect_agg,
    // XMLAGG (B11 wave 4): collecting.
    xmlagg,
    // ANY_VALUE (T626, wave 5): the first non-null input, any type; a
    // fixed-size transition like min/max, not collecting.
    any_value,
    // A user aggregate (CREATE AGGREGATE, round 2 routines lane):
    // collecting; its support functions run through the routine hook.
    user,
    // An aggregate the embedding program defines (value.HostFunctionHook):
    // collecting, its group's rows go to the host's step one by one; the
    // binder's grouped Agg keeps the host's id.
    host };

/// Aggregates that need their group's whole input (Exec.collectAggregate).
pub fn collectingAggregate(agg: Agg) bool {
    return @intFromEnum(agg) >= @intFromEnum(Agg.array_agg) and agg != .any_value;
}

/// Ordered-set and hypothetical-set aggregates (WITHIN GROUP).
pub fn orderedSetAggregate(agg: Agg) bool {
    return @intFromEnum(agg) >= @intFromEnum(Agg.percentile_cont) and @intFromEnum(agg) <= @intFromEnum(Agg.hypothetical_cume_dist);
}

/// Two-argument (Y, X) aggregates; their argument is an aggregate_pair node.
pub fn pairAggregate(agg: Agg) bool {
    return switch (agg) {
        .corr, .covar_pop, .covar_samp, .regr_count, .regr_sxx, .regr_syy, .regr_sxy, .regr_avgx, .regr_avgy, .regr_slope, .regr_intercept, .regr_r2 => true,
        else => false,
    };
}

/// `ptr.* = .{}` for a struct whose defaults are mostly `undefined` arrays:
/// stores every field's default except those that are `undefined` (any
/// value refines `undefined`), recursing into struct fields, so neither
/// the whole default image is copied nor every byte written. Sized by the
/// defined fields, not by the configured capacities. (mem_init.sig does
/// the zero-filling variants; this module's files may not import it.)
pub inline fn initDefined(comptime T: type, ptr: *T) void {
    storeDefined(T, comptime defaultValue(T), ptr);
}

fn defaultValue(comptime T: type) T {
    const value: T = .{};
    return value;
}

fn storeDefined(comptime F: type, comptime value: F, ptr: *F) void {
    if (comptime undefinedValue(F, value)) return;
    switch (@typeInfo(F)) {
        .@"struct" => |info| if (info.layout == .auto or info.layout == .@"extern") {
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") continue;
                storeDefined(Field, @field(value, name), &@field(ptr.*, name));
            }
            return;
        },
        else => {},
    }
    ptr.* = value;
}

/// A type whose identity is the interned comptime value it captures.
fn ValueProbe(comptime F: type, comptime value: F) type {
    return struct {
        const captured = value;
    };
}

/// Whether `value` is `undefined` as a whole, decided without reading it.
fn undefinedValue(comptime F: type, comptime value: F) bool {
    return ValueProbe(F, value) == ValueProbe(F, undefined);
}

/// Relation slot of the grouped row (keys then aggregates) after grouping.
pub fn groupRelation(comptime config: types.Config) u8 {
    return @intCast(config.relations);
}

pub const NodeKind = enum {
    null_literal,
    bool_literal,
    int_literal,
    text_literal,
    decimal_literal,
    column,
    /// A bootstrap catalog's hidden tableoid. Its OID is in `integer`,
    /// and `relation` and `level` locate the row required to expose it.
    catalog_tableoid,
    param,
    unary,
    binary,
    and_op,
    or_op,
    not_op,
    test_op,
    between,
    in_list,
    like,
    case_expr,
    when_arm,
    coalesce,
    nullif,
    cast,
    function,
    /// `a` AT TIME ZONE `b`.
    at_zone,
    /// Aggregate call: argument `a` (none for COUNT(*)), FILTER `c`.
    /// Replaced by a grouped-row column during binding.
    aggregate,
    /// `(SELECT ...)`; `integer` is the query (parser) / plan (binder) index.
    scalar_subquery,
    /// EXISTS (SELECT ...).
    exists_subquery,
    /// `a` [NOT] IN (SELECT ...), or `a op ANY/SOME/ALL (SELECT ...)`.
    /// IN is equality ANY. ALL is NOT ANY with the opposite comparison.
    in_subquery,
    /// One INSERT VALUES row: items `b` -> next; rows are linked by `next`.
    values_row,
    /// The DEFAULT keyword as an INSERT VALUES item or SET value.
    default_value,
    /// Structural ROW(...) / (x,y), only in qualified predicate contexts.
    /// Members are `b` -> next; this is not a scalar record value type.
    row_constructor,
    /// Bound field-pair comparisons in `b` -> next, with the row operator `op`.
    /// With `a` present and `b` absent, strict comparison to a bare NULL record:
    /// `a` retains binding dependencies but is never evaluated at runtime.
    /// Its `integer` is the deferred-validation source owner: 0 = statement,
    /// -1 = excluded (DDL default or unreachable subtree), positive =
    /// 1 + table*columns + column.
    row_compare,
    /// Bound flat IN candidates: row_compare nodes in `b` -> next.
    /// Each owns a separate left expression, as PostgreSQL's OR expansion does.
    row_in,
    /// A function-call argument in named notation (`name => a`, `name :=
    /// a`) or marked VARIADIC (`integer` 1; `name` empty when positional).
    /// Only user routine calls accept it; binding unwraps it (B11 wave 4).
    named_argument,
    /// `(a).name` or `(a).*` on a composite value (B11 wave 5, composite
    /// lane): `a` is the record, `name` the field (`star` for `.*`, which
    /// only a select list expands). Binding sets `integer` to the field's
    /// 0-based index and `ty` / `typmod` to its type.
    field_select,
};

/// Children by kind: unary/not/test/cast `a`; binary/and/or/nullif `a`,`b`;
/// between `a` BETWEEN `b` AND `c`; in_list `a` IN (`b` -> next ...);
/// like `a` LIKE `b` [ESCAPE `c`]; case_expr operand `a` (or none), arms `b` -> next,
/// ELSE `c`; when_arm condition `a`, result `b`; coalesce/function args `b`
/// -> next. row_constructor/row_compare/row_in own a `b` -> next list.
/// A node of Select.grouping_tree (an int_literal whose `integer` is this
/// kind): PostgreSQL's GroupingSet kinds, `b` linking the content, and
/// `key`, whose `column` is the expression's position in Select.group.
pub const GroupingNode = enum(u8) { empty, simple, rollup, cube, sets, key };

pub const Node = struct {
    /// OVER specification in the statement's caller-owned window pool.
    window: u16 = none,
    kind: NodeKind = .null_literal,
    op: Op = .add,
    test_kind: Test = .is_null,
    negated: bool = false,
    /// BETWEEN SYMMETRIC; consumed by binding into ordinary comparisons.
    symmetric: bool = false,
    /// A cast the binder inserted (implicit coercion), which
    /// strip_implicit_coercions looks through (query lane).
    implicit_coercion: bool = false,
    insensitive: bool = false,
    /// Constant subtree (no column reference); set by the binder.
    constant: bool = false,
    /// Numeric strict call with a syntactic NULL argument. Keep its children
    /// for semantic/constant validation; do not execute or lower them.
    planned_null: bool = false,
    /// Binder-validated DATE literal: integer stores its exact day count.
    date_bound: bool = false,
    /// A bound, root-projection domain cast. `integer` holds the CHECK bound.
    domain_cast: bool = false,
    /// A root literal cast whose decoded text labels were validated by binding.
    enum_cast: bool = false,
    /// A cast to a user range or multirange type (range types lane): the
    /// typmod holds the range type's OID, the name the type's.
    range_cast: bool = false,
    /// A root flat ROW cast. `integer` holds the declared field count.
    flat_record_cast: bool = false,
    domain_not_null: bool = false,
    domain_comparison: catalog_objects.DomainComparison = .none,
    ty: Type = .unknown,
    cast_type: TypeName = .int4,
    /// Cast target typmod (-1 none).
    typmod: i32 = -1,
    func: Func = .none,
    depth: u16 = 1,
    a: u16 = none,
    b: u16 = none,
    c: u16 = none,
    next: u16 = none,
    name: Ident = .{},
    qualifier: Ident = .{},
    /// Text payload, or the source digits of a parsed integer literal.
    text: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    integer: i64 = 0,
    boolean: bool = false,
    /// Bound column index (column nodes).
    column: u16 = 0,
    /// Bound FROM item of a column (groupRelation for grouped-row columns).
    relation: u8 = 0,
    /// Enclosing query levels up to the column's scope (correlation).
    level: u8 = 0,
    /// DISTINCT inside an aggregate call. On a bound field selection: the
    /// record may be older than its type (binder.versionedBase).
    distinct: bool = false,
    /// `f(*)`, or `t.*` / `*` in a target list.
    star: bool = false,
    agg: Agg = .none,
    reg: Reg = .none,
    /// Aggregate ORDER BY (inside the call) or WITHIN GROUP (ORDER BY ...)
    /// keys: an index into Pool.windows whose `order` keys hold them (B11).
    order: u16 = none,
    /// On a bound column: its stored value may be a compressed one, until
    /// compression_bind.sig seals the reference.
    within_group: bool = false,
    /// Collation (collation.sig): a COLLATE clause on this node
    /// (`collate_clause`: a built-in OID, or a Pool.collation_names slot
    /// while `collation_state` is pending) or the binder's derivation from
    /// its inputs (an OID with its strength).
    collation: u32 = 0,
    collate_clause: bool = false,
    collation_state: collation.State = .none,
    /// The ctype of the collation the node's inputs derive (PostgreSQL's
    /// inputcollid): what upper / lower / initcap, ILIKE and regular
    /// expressions follow, or indeterminate (42P22 when one runs).
    input_ctype: collation.Ctype = .utf8,
    /// The user type naming this expression's value (domains lane, B11
    /// wave 6): a domain or a domain's array type, for a column of one or
    /// a cast to one (0: the value type's own). pg_typeof reports it.
    nominal: u32 = 0,
    /// `nominal` is a domain's array type (`domain[]`): results report
    /// it as the column type (a domain itself reports its base type).
    nominal_array: bool = false,
};

/// A COLLATE clause of a column definition or ALTER COLUMN TYPE (wave 6
/// collations): state none (no clause), explicit (a built-in OID in
/// `value`), pending (a Pool.collation_names slot) or unsupported.
pub const CollateClause = struct { state: collation.State = .none, value: u32 = 0 };

/// A collation name a COLLATE clause wrote that the binder resolves
/// through the catalog (user collations). `inner` is the slot of a COLLATE
/// clause this one wraps (`x COLLATE a COLLATE b`): it is resolved first, as
/// PostgreSQL checks every clause; `builtin` / `unsupported` stand for a
/// built-in outer clause over such an inner one.
pub const CollationName = struct {
    schema: Ident = .{},
    name: Ident = .{},
    inner: u32 = no_inner_collation,
    builtin: u32 = 0,
    unsupported: bool = false,
};
pub const no_inner_collation: u32 = 0xffff_ffff;

/// Collation names one statement may write (54001 beyond).
pub const collation_name_capacity: usize = 16;

/// The member layout of an aggregate_input node (its `integer`): value
/// argument count in bits 0..4 (a hypothetical-set aggregate has as many
/// direct arguments as keys, up to 24; B12 wave 7, RB-31), sort key count
/// in bits 5..12, then per key two bits at 13 + 2 * index: DESC and NULLS
/// FIRST. Bits 61..63 hold 1 + the index of the key that orders records by
/// their binary images (USING *< or *>; 0: none).
pub const AggregateInput = struct {
    values: usize = 1,
    keys: usize = 0,
    descending: u64 = 0,
    nulls_first: u64 = 0,
    image_key: usize = 0,

    pub fn encode(self: *const AggregateInput) i64 {
        var word: u64 = @as(u64, @intCast(self.values & 31)) | (@as(u64, @intCast(self.keys & 0xff)) << 5);
        for (0..@min(self.keys, 24)) |index| {
            word |= ((self.descending >> @intCast(index)) & 1) << @intCast(13 + 2 * index);
            word |= ((self.nulls_first >> @intCast(index)) & 1) << @intCast(14 + 2 * index);
        }
        word |= @as(u64, @intCast(self.image_key & 7)) << 61;
        return @bitCast(word);
    }

    pub fn decode(raw: i64) AggregateInput {
        const word: u64 = @bitCast(raw);
        var out: AggregateInput = .{ .values = @intCast(word & 31), .keys = @intCast((word >> 5) & 0xff), .image_key = @intCast(word >> 61) };
        if (out.keys > 24) out.keys = 24;
        for (0..out.keys) |index| {
            out.descending |= ((word >> @intCast(13 + 2 * index)) & 1) << @intCast(index);
            out.nulls_first |= ((word >> @intCast(14 + 2 * index)) & 1) << @intCast(index);
        }
        return out;
    }
};

/// Catalog qualifiers one statement may write (`catalog.schema.name`).
pub const catalog_ref_capacity: usize = 8;

/// The schema part of a `schema.table.column` reference (B11 wave 5): a
/// column node keeps it in `text` (otherwise unused by column nodes), the
/// quoted flag in the top bit of `len`.
pub fn setColumnSchema(node: *Node, schema: Ident) void {
    node.text = .{ .start = schema.span.start, .end = schema.span.start + schema.span.len, .len = schema.len | (if (schema.quoted) schema_quoted_bit else 0) };
}

const schema_quoted_bit: usize = @as(usize, 1) << (@bitSizeOf(usize) - 1);

pub fn columnSchema(node: *const Node) ?Ident {
    if (node.kind != .column or node.text.end <= node.text.start) return null;
    return .{ .span = .{ .start = node.text.start, .len = node.text.end - node.text.start }, .quoted = node.text.len & schema_quoted_bit != 0, .len = node.text.len & ~schema_quoted_bit };
}
/// Constraints one CREATE DOMAIN may declare (domains lane, B11 wave 6;
/// 54001 beyond).
pub const domain_constraints: usize = 16;

pub fn Ast(comptime config: types.Config) type {
    return struct {
        /// What a syntax error was found at (scan.l / gram.y messages).
        pub const SyntaxKind = enum(u8) { none, token, end_of_input, unterminated_string, unterminated_identifier, unterminated_dollar, unterminated_comment, select_into_here, select_into_view, select_into_copy,
            numeric_junk, parameter_junk, parameter_large, invalid_hexadecimal, invalid_octal, invalid_binary,
            unicode_escape, unicode_escape_e, surrogate_pair, surrogate_pair_near, escape_value, escape_value_near, uescape_literal, uescape_character,
            // U&'...' with standard_conforming_strings off (0A000).
            unsafe_unicode,
            /// gram.y / parse analysis raised its own 42601 text (`parse_message`).
            message,
            /// The same for a 42P17 (InvalidObjectDefinition) raised while
            /// parsing (DefineDomain's NO INHERIT refusals).
            definition_message,
            /// gram.y's oper_argtypes `(type)`: "missing argument" and its hint.
            missing_argument };

        /// Operands a chain of AND, of OR, or of binary operators of one
        /// precedence may have and still parse as the left-deep tree it
        /// always was (parser.sig Balance and Runs). A longer chain is
        /// regrouped (AND, OR) or cut into runs of chain_step terms (the
        /// others), and then nests a few levels deep however long it is:
        /// every walker's recursion stays within expr_depth, and depth
        /// counts nesting, not the length of a chain.
        pub const chain_run: usize = @max(3, @min(32, config.expr_depth / 2));
        pub const chain_step: usize = @min(8, chain_run);

        pub const Pool = struct {
            windows:[config.windows]Window=undefined,
            window_len:usize=0,
            /// PARTITION BY and ORDER BY keys of the windows, each window's
            /// keys contiguous (Window.partition_start / order_start).
            window_partition:[config.window_key_pool]u16=undefined,
            window_partition_origin:[config.window_key_pool]u16=undefined,
            window_partition_len:usize=0,
            window_order:[config.window_key_pool]OrderKey=undefined,
            window_order_origin:[config.window_key_pool]u16=undefined,
            window_order_len:usize=0,
            nodes: [config.expr_nodes]Node = undefined,
            len: usize = 0,
            /// Query blocks of the statement (top query, subqueries, CTE
            /// bodies, set-operation branches).
            /// A statement may be written in twice as many blocks as it
            /// may hold plans (types.queryBlocks): identical subqueries
            /// share a plan, and a parsed block is the smaller of the two.
            queries: [types.queryBlocks(config)]Select = undefined,
            query_len: usize = 0,
            /// The WITH queries of every block of the statement. Twice
            /// Config.ctes: a block whose entries were not read one after
            /// the other (a WITH list inside one of their bodies) has them
            /// copied to the end as one run. `cte_at[i]` is the length
            /// this list had when block i was created, and `query_seen`
            /// the blocks created since the list was last cut back: when
            /// a caller drops the blocks of a nested parse (query_len set
            /// back), their entries go with them at the next use.
            ctes: [2 * config.ctes]Cte = undefined,
            cte_len: usize = 0,
            cte_at: [2 * config.subqueries]u16 = undefined,
            query_seen: usize = 0,
            /// Which capacity refused the statement, for the message that
            /// names it (types.Limit; set by the parser and the binder).
            limit: types.Limit = .none,
            /// The error that limit was refused with: a later refusal of
            /// another kind is not worded from it.
            limit_error: Error = error.InternalError,
            /// For Limit.fixed: what the list holds (a literal) and how
            /// many.
            limit_what: []const u8 = "",
            limit_max: usize = 0,
            /// The statement needs the general query engine (joins,
            /// grouping, DISTINCT, OFFSET, subqueries, CTEs, set operations).
            complex: bool = false,
            /// The bound UPDATE or DELETE reads a system column of its
            /// target's row (binder systemColumnUse).
            target_system: bool = false,
            /// One of them is changed by the write itself (cmin, xmax, cmax):
            /// the old row no longer shows the value WHERE read.
            target_system_written: bool = false,
            /// A reference to a compressed column was bound and not sealed
            /// yet (compression_bind.sig), and the nodes seen by the last seal.
            compressed: bool = false,
            sealed_len: usize = 0,
            /// Strict NULL record comparisons need a post-binding constant pass.
            discarded_row_constants: bool = false,
            planned_nulls: bool = false,
            /// Catalog qualifiers of `catalog.schema.name` (F651, B11 wave
            /// 5), checked against the session's database before binding.
            catalog_refs: [catalog_ref_capacity]Ident = undefined,
            catalog_ref_len: usize = 0,
            /// The first identifier the lexer clipped to NAMEDATALEN - 1
            /// bytes, as written (the 42622 notice).
            truncated: ?Span = null,
            /// Collation names of COLLATE clauses the binder resolves
            /// (wave 6 collations).
            collation_names: [collation_name_capacity]CollationName = undefined,
            collation_name_len: usize = 0,
            /// Where the last parse failed with a syntax error (B11 wave 6,
            /// messages lane): the offending token's bytes (its delimiters
            /// included) and what failed there.
            syntax_start: usize = 0,
            syntax_end: usize = 0,
            syntax_kind: SyntaxKind = .none,
            /// The text of a `.message` syntax failure (tableddl lane):
            /// PostgreSQL's wording for a 42601 the grammar reports itself.
            parse_message: [parse_message_bytes]u8 = undefined,
            parse_message_len: u16 = 0,
            parse_message_positioned: bool = true,
            /// Column-name lists of the statement (Config.statement_lists):
            /// CREATE TABLE AS, view, CTE, INSERT, COPY, ON CONFLICT and
            /// MERGE INSERT columns, constraint keys and referenced
            /// columns, index INCLUDE columns, USING lists. Each list is a
            /// Run; `name_tags` holds a constraint key's EXCLUDE operator
            /// (1 `=`, 2 `&&`). Statements used to carry a [columns] array
            /// per list, copied with them through every parse and bind.
            names: [types.statementLists(config)]Ident = undefined,
            name_tags: [types.statementLists(config)]u8 = undefined,
            name_len: usize = 0,
            /// SET items of UPDATE, ON CONFLICT DO UPDATE and MERGE.
            assignments: [types.statementLists(config)]Assignment = undefined,
            assignment_len: usize = 0,
            /// Entries at the end of `nodes` that hold lists instead of
            /// nodes (keep): MERGE's WHEN clauses, parsed and bound. They
            /// count against expr_nodes and cost the pool nothing else.
            kept: u32 = 0,
            /// CREATE TABLE column definitions, ALTER TABLE actions and
            /// CREATE INDEX elements (one list of each per statement, up to
            /// `columns` entries); RETURNING targets and ON CONFLICT
            /// inference expressions (data-modifying WITH entries add
            /// theirs, so these take statement_lists).
            column_defs: [config.columns]ColumnDef = undefined,
            column_def_len: usize = 0,
            actions: [config.columns]AlterAction = undefined,
            action_len: usize = 0,
            index_elements: [config.columns]IndexElement = undefined,
            index_element_len: usize = 0,
            returning_targets: [types.statementLists(config)]Target = undefined,
            returning_target_len: usize = 0,
            node_lists: [types.statementLists(config)]u16 = undefined,
            node_list_len: usize = 0,
            /// COPY FORCE_QUOTE column names, decoded.
            quote_names: [config.columns]types.Values(config).Name = undefined,
            quote_name_len: usize = 0,
            /// Select lists of every query block (Config.statement_targets):
            /// each block's `targets` is a run of this list.
            targets: [types.statementTargets(config)]Target = undefined,
            target_len: usize = 0,

            /// Where the pooled lists end, for a speculative parse to undo
            /// (restoreLists).
            pub const ListMark = struct { names: u32 = 0, assignments: u32 = 0, kept: u32 = 0, column_defs: u32 = 0, actions: u32 = 0, index_elements: u32 = 0, returning_targets: u32 = 0, node_lists: u32 = 0, quote_names: u32 = 0, targets: u32 = 0 };

            pub fn markLists(self: *const Pool) ListMark {
                return .{ .names = @intCast(self.name_len), .assignments = @intCast(self.assignment_len), .kept = self.kept, .column_defs = @intCast(self.column_def_len), .actions = @intCast(self.action_len), .index_elements = @intCast(self.index_element_len), .returning_targets = @intCast(self.returning_target_len), .node_lists = @intCast(self.node_list_len), .quote_names = @intCast(self.quote_name_len), .targets = @intCast(self.target_len) };
            }

            pub fn restoreLists(self: *Pool, mark: ListMark) void {
                self.name_len = mark.names;
                self.assignment_len = mark.assignments;
                self.kept = mark.kept;
                self.column_def_len = mark.column_defs;
                self.action_len = mark.actions;
                self.index_element_len = mark.index_elements;
                self.returning_target_len = mark.returning_targets;
                self.node_list_len = mark.node_lists;
                self.quote_name_len = mark.quote_names;
                self.target_len = mark.targets;
            }

            /// Appends `item` to `run` in `items[0..used.*]`. A run that is
            /// not the last of the list (another list grew after it, as a
            /// nested parse does) moves to the end first. False when full.
            fn pushRun(comptime T: type, items: []T, used: *usize, run: *Run, item: T) bool {
                if (run.len == 0) {
                    run.start = @intCast(used.*);
                } else if (run.start + run.len != used.*) {
                    if (items.len - used.* < @as(usize, run.len) + 1) return false;
                    const at = used.*;
                    for (0..run.len) |i| items[at + i] = items[run.start + i];
                    run.start = @intCast(at);
                    used.* += run.len;
                }
                if (used.* == items.len) return false;
                items[used.*] = item;
                used.* += 1;
                run.len += 1;
                return true;
            }

            pub fn namesOf(self: *const Pool, run: Run) []const Ident {
                return self.names[run.start..][0..run.len];
            }
            pub fn nameTagsOf(self: *const Pool, run: Run) []const u8 {
                return self.name_tags[run.start..][0..run.len];
            }
            /// Appends a name (and its tag) to `run`.
            pub fn pushName(self: *Pool, run: *Run, name: Ident, tag: u8) Error!void {
                const moved = run.len != 0 and run.start + run.len != self.name_len;
                const old_start = run.start;
                if (!pushRun(Ident, &self.names, &self.name_len, run, name)) return self.over(.statement_lists);
                if (moved) for (0..run.len - 1) |i| {
                    self.name_tags[run.start + i] = self.name_tags[old_start + i];
                };
                self.name_tags[run.start + run.len - 1] = tag;
            }
            /// A new run holding `names` (a copy).
            pub fn nameRun(self: *Pool, names: []const Ident) Error!Run {
                var run: Run = .{};
                for (names) |name| try self.pushName(&run, name, 0);
                return run;
            }

            /// TRUNCATE and LOCK table lists live in `names`: a table is its
            /// name entry, tagged `table_only` for ONLY, after its schema's
            /// entry (tagged `table_schema`) when qualified. Statements used
            /// to carry [tables]TableRef (450 KB at 4,096 tables) in every
            /// parsed statement, on the stack of every nested parse.
            pub const table_only: u8 = 1;
            pub const table_schema: u8 = 2;
            pub fn pushTableRef(self: *Pool, run: *Run, ref: TableRef, only: bool) Error!void {
                if (ref.schema) |schema| try self.pushName(run, schema, table_schema);
                try self.pushName(run, ref.name, if (only) table_only else 0);
            }
            pub const TableRefItem = struct { ref: TableRef, only: bool };
            pub const TableRefs = struct {
                names: []const Ident,
                tags: []const u8,
                at: usize = 0,
                pub fn next(self: *TableRefs) ?TableRefItem {
                    if (self.at >= self.names.len) return null;
                    var ref: TableRef = .{};
                    if (self.tags[self.at] == table_schema) {
                        ref.schema = self.names[self.at];
                        self.at += 1;
                    }
                    ref.name = self.names[self.at];
                    const only = self.tags[self.at] == table_only;
                    self.at += 1;
                    return .{ .ref = ref, .only = only };
                }
            };
            pub fn tableRefsOf(self: *const Pool, run: Run) TableRefs {
                return .{ .names = self.namesOf(run), .tags = self.nameTagsOf(run) };
            }

            pub fn assignmentsOf(self: *const Pool, run: Run) []const Assignment {
                return self.assignments[run.start..][0..run.len];
            }
            pub fn assignmentsMut(self: *Pool, run: Run) []Assignment {
                return self.assignments[run.start..][0..run.len];
            }
            pub fn pushAssignment(self: *Pool, run: *Run, item: Assignment) Error!void {
                if (!pushRun(Assignment, &self.assignments, &self.assignment_len, run, item)) return self.over(.statement_lists);
            }

            /// Room for `count` items at the free end of `nodes`, which
            /// `kept` marks as taken; the run's start is a node index.
            pub fn keep(self: *Pool, comptime T: type, count: usize) Error!Run {
                comptime if (@alignOf(T) > @alignOf(Node)) @compileError("a kept item is aligned as a node");
                const entries = (count * @sizeOf(T) + @sizeOf(Node) - 1) / @sizeOf(Node);
                if (entries > config.expr_nodes - self.len - self.kept) return self.over(.expr_nodes);
                self.kept += @intCast(entries);
                return .{ .start = @intCast(config.expr_nodes - self.kept), .len = @intCast(count) };
            }
            pub fn keptOf(self: *Pool, comptime T: type, run: Run) []T {
                if (run.len == 0) return &.{};
                const first: [*]T = @ptrCast(@alignCast(&self.nodes[run.start]));
                return first[0..run.len];
            }

            pub fn mergeWhensOf(self: *const Pool, run: Run) []const MergeWhen {
                return @constCast(self).keptOf(MergeWhen, run);
            }
            pub fn mergeWhensMut(self: *Pool, run: Run) []MergeWhen {
                return self.keptOf(MergeWhen, run);
            }
            pub fn keepMergeWhens(self: *Pool, whens: []const MergeWhen) Error!Run {
                const run = try self.keep(MergeWhen, whens.len);
                @memcpy(self.keptOf(MergeWhen, run), whens);
                return run;
            }
            pub fn mergeFull(self: *Pool) Error {
                return self.overList("WHEN clauses in one MERGE", merge_clauses);
            }

            pub fn columnDefsOf(self: *const Pool, run: Run) []const ColumnDef {
                return self.column_defs[run.start..][0..run.len];
            }
            pub fn columnDefsMut(self: *Pool, run: Run) []ColumnDef {
                return self.column_defs[run.start..][0..run.len];
            }
            pub fn pushColumnDef(self: *Pool, run: *Run, item: *const ColumnDef) Error!void {
                if (!pushRun(ColumnDef, &self.column_defs, &self.column_def_len, run, item.*)) return self.over(.columns);
            }

            pub fn actionsOf(self: *const Pool, run: Run) []const AlterAction {
                return self.actions[run.start..][0..run.len];
            }
            pub fn actionsMut(self: *Pool, run: Run) []AlterAction {
                return self.actions[run.start..][0..run.len];
            }
            pub fn pushAction(self: *Pool, run: *Run, item: *const AlterAction) Error!void {
                if (!pushRun(AlterAction, &self.actions, &self.action_len, run, item.*)) return self.over(.columns);
            }

            pub fn indexElementsOf(self: *const Pool, run: Run) []const IndexElement {
                return self.index_elements[run.start..][0..run.len];
            }
            pub fn pushIndexElement(self: *Pool, run: *Run, item: IndexElement) Error!void {
                if (!pushRun(IndexElement, &self.index_elements, &self.index_element_len, run, item)) return self.over(.columns);
            }

            pub fn returningOf(self: *const Pool, run: Run) []const Target {
                return self.returning_targets[run.start..][0..run.len];
            }
            pub fn pushReturning(self: *Pool, run: *Run, item: Target) Error!void {
                if (!pushRun(Target, &self.returning_targets, &self.returning_target_len, run, item)) return self.over(.statement_lists);
            }

            pub fn quoteNamesOf(self: *const Pool, run: Run) []const types.Values(config).Name {
                return self.quote_names[run.start..][0..run.len];
            }
            /// Appends an empty name to `run`; the caller fills it.
            pub fn pushQuoteName(self: *Pool, run: *Run) Error!*types.Values(config).Name {
                if (!pushRun(types.Values(config).Name, &self.quote_names, &self.quote_name_len, run, .{})) return self.over(.columns);
                return &self.quote_names[run.start + run.len - 1];
            }

            /// Appends `item` to block `q`'s select list (a run of
            /// `targets`; 54001 past statement_targets, ColumnCapacity past
            /// projection_columns in one block).
            pub fn pushTarget(self: *Pool, q: *Select, item: Target) Error!void {
                if (q.targets.len == types.projectionColumns(config)) {
                    self.limit = .projection_columns;
                    self.limit_error = error.ColumnCapacity;
                    return error.ColumnCapacity;
                }
                const len = q.targets.len;
                var start: usize = if (len == 0) self.target_len else self.targetStart(q.targets);
                if (len >= q.target_room) {
                    if (len == 0 or start + q.target_room == self.target_len) {
                        // The last run of the list: it grows in place.
                        if (self.target_len == self.targets.len) return self.over(.statement_targets);
                        self.target_len += 1;
                        q.target_room = @intCast(len + 1);
                    } else {
                        // Another block's list follows (a subquery in a
                        // select list): the run moves to the end with
                        // room to grow, so a list of n subqueries moves
                        // about log n times, not n.
                        const free = self.targets.len - self.target_len;
                        var room = @min(@max(2 * len, 8), types.projectionColumns(config));
                        if (room > free) room = len + 1;
                        if (room > free) return self.over(.statement_targets);
                        const at = self.target_len;
                        for (0..len) |i| self.targets[at + i] = self.targets[start + i];
                        start = at;
                        self.target_len += room;
                        q.target_room = @intCast(room);
                    }
                }
                self.targets[start + len] = item;
                q.targets = self.targets[start..][0 .. len + 1];
                q.count = len + 1;
            }
            /// Gives block `q` (a copy of another block) a select list of
            /// its own, equal to the one it shares.
            pub fn ownTargets(self: *Pool, q: *Select) Error!void {
                const shared = q.targets;
                q.targets = &.{};
                q.target_room = 0;
                q.count = 0;
                for (shared) |item| try self.pushTarget(q, item);
            }
            fn targetStart(self: *const Pool, list: []const Target) u32 {
                return @intCast((@intFromPtr(list.ptr) - @intFromPtr(&self.targets)) / @sizeOf(Target));
            }

            pub fn nodeListOf(self: *const Pool, run: Run) []const u16 {
                return self.node_lists[run.start..][0..run.len];
            }
            pub fn pushNodeList(self: *Pool, run: *Run, item: u16) Error!void {
                if (!pushRun(u16, &self.node_lists, &self.node_list_len, run, item)) return self.over(.statement_lists);
            }

            pub fn partitionOf(self:*const Pool,w:*const Window) []const u16 {return self.window_partition[w.partition_start..][0..w.partition_count];}
            pub fn partitionOriginOf(self:*const Pool,w:*const Window) []const u16 {return self.window_partition_origin[w.partition_start..][0..w.partition_count];}
            pub fn orderOf(self:*const Pool,w:*const Window) []const OrderKey {return self.window_order[w.order_start..][0..w.order_count];}
            pub fn orderMut(self:*Pool,w:*const Window) []OrderKey {return self.window_order[w.order_start..][0..w.order_count];}
            pub fn orderOriginOf(self:*const Pool,w:*const Window) []const u16 {return self.window_order_origin[w.order_start..][0..w.order_count];}

            /// Append one window's keys contiguously; false when the
            /// statement's key pool is full.
            pub fn commitWindowKeys(self:*Pool,w:*Window,partition:[]const u16,partition_origin:[]const u16,order:[]const OrderKey,order_origin:[]const u16) bool {
                if(partition.len>self.window_partition.len-self.window_partition_len or order.len>self.window_order.len-self.window_order_len) return false;
                const p=self.window_partition_len;const o=self.window_order_len;
                @memcpy(self.window_partition[p..][0..partition.len],partition);@memcpy(self.window_partition_origin[p..][0..partition.len],partition_origin);
                @memcpy(self.window_order[o..][0..order.len],order);@memcpy(self.window_order_origin[o..][0..order.len],order_origin);
                w.partition_start=@intCast(p);w.partition_count=partition.len;w.order_start=@intCast(o);w.order_count=order.len;
                self.window_partition_len+=partition.len;self.window_order_len+=order.len;
                return true;
            }

            /// Drop the windows from `len` on (a speculative parse undone)
            /// and the keys only they used.
            pub fn truncateWindows(self:*Pool,len:usize) void {
                self.window_len=len;
                var p:usize=0;var o:usize=0;
                for(self.windows[0..len]) |*w| {p=@max(p,w.partition_start+w.partition_count);o=@max(o,w.order_start+w.order_count);}
                self.window_partition_len=p;self.window_order_len=o;
            }

            pub fn reset(self: *Pool) void {
                self.syntax_kind = .none;
                self.window_len=0;self.window_partition_len=0;self.window_order_len=0;
                self.truncated = null;
                self.len = 0;
                self.query_len = 0;
                self.cte_len = 0;
                self.query_seen = 0;
                self.limit = .none;
                self.complex = false;
                self.target_system = false;
                self.target_system_written = false;
                self.compressed = false;
                self.sealed_len = 0;
                self.discarded_row_constants = false;
                self.planned_nulls = false;
                self.catalog_ref_len = 0;
                self.collation_name_len = 0;
                self.restoreLists(.{});
            }

            /// Records a collation name; its slot (54001 past the capacity).
            pub fn addCollationName(self: *Pool, name: CollationName) Error!u32 {
                if (self.collation_name_len == collation_name_capacity) return self.overList("collation names", collation_name_capacity);
                self.collation_names[self.collation_name_len] = name;
                self.collation_name_len += 1;
                return @intCast(self.collation_name_len - 1);
            }

            /// Records a catalog qualifier (54001 past the capacity).
            pub fn addCatalog(self: *Pool, ident: Ident) Error!void {
                if (self.catalog_ref_len == catalog_ref_capacity) return self.overList("names qualified by a database", catalog_ref_capacity);
                self.catalog_refs[self.catalog_ref_len] = ident;
                self.catalog_ref_len += 1;
            }

            /// A new default query block, initialized in place (blocks are
            /// large; they are never copied while parsing).
            fn syncCtes(self: *Pool) void {
                if (self.query_len < self.query_seen) {
                    self.cte_len = self.cte_at[self.query_len];
                    self.query_seen = self.query_len;
                }
            }

            /// Appends one WITH query to the statement's list.
            pub fn newCte(self: *Pool, cte: *const Cte) Error!u16 {
                self.syncCtes();
                if (self.cte_len == self.ctes.len) {
                    self.limit = .ctes;
                    self.limit_error = error.StatementTooComplex;
                    return error.StatementTooComplex;
                }
                self.ctes[self.cte_len] = cte.*;
                self.cte_len += 1;
                return @intCast(self.cte_len - 1);
            }

            /// The entries `slots`, in that order, as one run of the list:
            /// where they are when they follow each other, else copied to
            /// its end.
            pub fn cteRun(self: *Pool, slots: []const u16) Error![]Cte {
                if (slots.len == 0) return &.{};
                var adjacent = true;
                for (slots[1..], slots[0 .. slots.len - 1]) |slot, previous| adjacent = adjacent and slot == previous + 1;
                if (adjacent) return self.ctes[slots[0]..][0..slots.len];
                if (self.ctes.len - self.cte_len < slots.len) {
                    self.limit = .ctes;
                    self.limit_error = error.StatementTooComplex;
                    return error.StatementTooComplex;
                }
                const at = self.cte_len;
                for (slots) |slot| {
                    self.ctes[self.cte_len] = self.ctes[slot];
                    self.cte_len += 1;
                }
                return self.ctes[at..][0..slots.len];
            }

            /// `first` then `second` as one run at the end of the list.
            pub fn cteJoin(self: *Pool, first: []const Cte, second: []const Cte) Error![]Cte {
                const total = first.len + second.len;
                if (self.ctes.len - self.cte_len < total) {
                    self.limit = .ctes;
                    self.limit_error = error.StatementTooComplex;
                    return error.StatementTooComplex;
                }
                const at = self.cte_len;
                for (first) |cte| {
                    self.ctes[self.cte_len] = cte;
                    self.cte_len += 1;
                }
                for (second) |cte| {
                    self.ctes[self.cte_len] = cte;
                    self.cte_len += 1;
                }
                return self.ctes[at..][0..total];
            }

            pub fn newQuery(self: *Pool) Error!u16 {
                if (self.query_len == self.queries.len) {
                    self.limit = .query_blocks;
                    self.limit_error = error.StatementTooComplex;
                    return error.StatementTooComplex;
                }
                // `.{}` copied the block's whole default image (tens of KiB
                // with the production relations, columns and CTEs) per
                // block; its arrays default to undefined and are written
                // before they are read, so only the defined defaults go in.
                initDefined(Select, &self.queries[self.query_len]);
                self.syncCtes();
                self.cte_at[self.query_len] = @intCast(self.cte_len);
                self.query_len += 1;
                self.query_seen = self.query_len;
                return @intCast(self.query_len - 1);
            }

            /// 54001, with the limit that was met recorded for its message.
            fn over(self: *Pool, limit: types.Limit) Error {
                self.limit = limit;
                self.limit_error = error.StatementTooComplex;
                return error.StatementTooComplex;
            }

            /// 54001 from a list with no option of its own.
            fn overList(self: *Pool, comptime what: []const u8, max: usize) Error {
                self.limit_what = what;
                self.limit_max = max;
                return self.over(.fixed);
            }

            /// Adds a node whose depth is one more than its deepest child.
            pub fn add(self: *Pool, node: Node) Error!u16 {
                if (self.len + self.kept >= config.expr_nodes or self.len >= none) return self.over(.expr_nodes);
                var copy = node;
                var depth: u16 = 0;
                for ([_]u16{ node.a, node.b, node.c }) |child| {
                    if (child != none) depth = @max(depth, self.nodes[child].depth);
                }
                copy.depth = depth + 1;
                if (copy.depth > config.expr_depth) return self.over(.expr_depth);
                self.nodes[self.len] = copy;
                self.len += 1;
                return @intCast(self.len - 1);
            }

            /// Links list members; the list's depth covers every member.
            pub fn raise(self: *Pool, owner: u16, member: u16) Error!void {
                const depth = self.nodes[member].depth + 1;
                if (depth > config.expr_depth) return self.over(.expr_depth);
                if (depth > self.nodes[owner].depth) self.nodes[owner].depth = depth;
            }
        };

        pub const ColumnDef = struct {
            name: Ident = .{},
            type_name: TypeName = .int4,
            typmod: i32 = -1,
            not_null: bool = false,
            primary_key: bool = false,
            default_kind: types.DefaultKind = .none,
            /// DEFAULT / GENERATED ... AS (expr) source text.
            expression: Span = .{},
            /// Identity sequence options.
            sequence: sequence.Options = .{},
            /// SERIAL family: the owned sequence's AS type OID (0: none;
            /// int2/int4/int8 OIDs fit 16 bits, keeping ColumnDef's size).
            serial: u16 = 0,
            /// GENERATED ALWAYS AS (expr) VIRTUAL (or without STORED).
            virtual: bool = false,
            /// A user type name (`type_name` .record until binding resolves
            /// it to a composite type; B11 wave 5, composite lane).
            user_type: Ident = .{},
            user_type_schema: Ident = .{},
            /// `user_type[]`: an array of the user type (domains lane).
            user_array: bool = false,
            /// COLLATE clause (ddl-alter, wave 5; user collations wave 6).
            collation: CollateClause = .{},
            /// CONSTRAINT name NOT NULL (ddl-alter): the constraint's name.
            not_null_name: ?Ident = null,
            /// NOT NULL NO INHERIT.
            not_null_no_inherit: bool = false,
            /// STORAGE { PLAIN | EXTERNAL | EXTENDED | MAIN }: attstorage
            /// p e x m (0: not written, or DEFAULT).
            storage: u8 = 0,
            /// COMPRESSION { pglz | lz4 }: attcompression p l (0: not
            /// written, or DEFAULT).
            compression: u8 = 0,
            /// PARTITION OF column options: no type was written (round 2,
            /// partitioning lane); the column must exist in the parent.
            options_only: bool = false,
        };

        /// A table-level `[CONSTRAINT name] NOT NULL column [NO INHERIT]`
        /// (CREATE TABLE element or ALTER TABLE ADD).
        pub const NotNullDef = struct {
            name: ?Ident = null,
            column: Ident = .{},
            no_inherit: bool = false,
            /// NOT VALID: existing rows are not checked (PostgreSQL 18).
            not_valid: bool = false,
        };

        /// ALTER SEQUENCE [IF EXISTS] name options (RESTART included).
        pub const AlterSequence = struct {
            if_exists: bool = false,
            name: TableRef = .{},
            options: sequence.Options = .{},
            owned_by: ?SequenceOwner = null,
            /// RENAME TO name (ALTER SEQUENCE, or ALTER TABLE on a sequence).
            rename: ?Ident = null,
            /// SET LOGGED ('p') | SET UNLOGGED ('u'); 0: not written. Kept
            /// out of sequence.Options, which every column definition holds.
            persistence: u8 = 0,
        };

        pub const SequenceOwner = struct { table: TableRef = .{}, column: ?Ident = null,
            /// OWNED BY one name other than NONE (42601 when bound).
            invalid: bool = false };

        pub const ConstraintKind = enum { check, unique, primary, foreign, exclusion };

        /// FOREIGN KEY ON DELETE / ON UPDATE actions.
        pub const ForeignAction = enum(u8) { no_action = 0, restrict = 1, cascade = 2, set_null = 3, set_default = 4 };

        /// A CHECK, UNIQUE or PRIMARY KEY constraint as written, at column
        /// or table level. Column-level UNIQUE / PRIMARY KEY list their own
        /// column. `expression` is the CHECK source text and `node` its parsed
        /// root (statement pool) for naming.
        pub const ConstraintDef = struct {
            name: ?Ident = null,
            kind: ConstraintKind = .check,
            expression: Span = .{},
            node: u16 = none,
            /// Key columns (Pool.namesOf; Pool.nameTagsOf: EXCLUDE
            /// operators, 1 `=`, 2 `&&`).
            columns: Run = .{},
            nulls_not_distinct: bool = false,
            deferrable: bool = false,
            initially_deferred: bool = false,
            /// FOREIGN KEY: REFERENCES table [(columns)] and actions.
            ref_table: TableRef = .{},
            ref_columns: Run = .{},
            on_delete: ForeignAction = .no_action,
            on_update: ForeignAction = .no_action,
            /// ON DELETE SET NULL / SET DEFAULT (columns) (Pool.namesOf); an
            /// ON UPDATE action with a list records its offset (0A000).
            set_columns: Run = .{},
            update_set_columns_at: ?usize = null,
            /// MATCH FULL: a foreign key whose columns are all NULL or all
            /// non-NULL (MATCH SIMPLE is the default).
            match_full: bool = false,
            /// NOT VALID (ddl-dml, wave 4): ALTER TABLE ADD skips the
            /// existing rows of a CHECK or FOREIGN KEY constraint.
            not_valid: bool = false,
            /// NOT ENFORCED (PostgreSQL 18): a CHECK or FOREIGN KEY never
            /// checked.
            not_enforced: bool = false,
            /// CHECK (...) NO INHERIT.
            no_inherit: bool = false,
            /// Parser only: a table-level NOT NULL on this column (the
            /// callers turn it into a NotNullDef).
            not_null_column: ?Ident = null,
            /// PRIMARY KEY / UNIQUE (..., last WITHOUT OVERLAPS) and FOREIGN
            /// KEY (..., PERIOD last) REFERENCES t (..., PERIOD last)
            /// (PostgreSQL 18 temporal keys; tableddl lane).
            without_overlaps: bool = false,
            /// UNIQUE / PRIMARY KEY / EXCLUDE (...) INCLUDE (columns)
            /// (Pool.namesOf).
            includes: Run = .{},
            /// EXCLUDE's access method: index_catalog.Method + 1, 0x80 for
            /// hash (0: none written). `expression` and `node` are its WHERE
            /// predicate; a key whose name tag has bit 7 is an expression
            /// (its Ident spans the text).
            method: u8 = 0,
            period: bool = false,
            ref_period: bool = false,

            /// UNIQUE / PRIMARY KEY USING INDEX name: no key columns, the
            /// index name as the only INCLUDE entry (parser existingIndex).
            pub fn usingIndex(self: *const ConstraintDef, pool: *const Pool) ?Ident {
                if ((self.kind != .unique and self.kind != .primary) or self.columns.len != 0 or self.includes.len != 1) return null;
                return pool.namesOf(self.includes)[0];
            }
        };

        /// LIKE source [INCLUDING | EXCLUDING option ...] inside CREATE TABLE:
        /// `position` is the column index its columns take.
        pub const Like = struct {
            table: TableRef = .{},
            position: usize = 0,
            defaults: bool = false,
            constraints: bool = false,
            indexes: bool = false,
            identity: bool = false,
            generated: bool = false,
            comments: bool = false,
            /// INCLUDING STORAGE: the source columns' attstorage.
            storage: bool = false,
            /// INCLUDING COMPRESSION: the source columns' attcompression.
            compression: bool = false,
            /// INCLUDING STATISTICS: the source's extended statistics.
            statistics: bool = false,
        };

        pub const PartitionStrategy = enum { none, range, list, hash };

        /// Key elements one PARTITION BY may name here (PostgreSQL: 32).
        pub const partition_elements: usize = 4;
        /// Values one FOR VALUES clause may hold.
        pub const partition_bound_values: usize = 64;

        /// One PARTITION BY key element: a column, `(expression)` or a
        /// function call, with an optional COLLATE and operator class.
        pub const PartitionElement = struct {
            column: ?Ident = null,
            expression: Span = .{},
            node: u16 = none,
            /// COLLATE clause (state none: not written).
            collation: CollateClause = .{},
            opclass: ?Ident = null,
            opclass_schema: ?Ident = null,
            start: u32 = 0,
        };

        /// FOR VALUES FROM (...) TO (...) | IN (...) | WITH (MODULUS m,
        /// REMAINDER r) | DEFAULT: expression nodes. RANGE: the lower
        /// bound's `lower_count` datums, then the upper bound's; a MINVALUE /
        /// MAXVALUE datum has no node and its `kinds` entry 1 / 2.
        pub const PartitionBound = struct {
            kind: enum { none, range, list, default, hash } = .none,
            values: [partition_bound_values]u16 = @splat(none),
            starts: [partition_bound_values]u32 = @splat(0),
            kinds: [partition_bound_values]u8 = @splat(0),
            count: usize = 0,
            lower_count: usize = 0,
            /// Position of the clause after FOR VALUES (or DEFAULT).
            start: u32 = 0,
            /// WITH (MODULUS m, REMAINDER r): null when not written.
            modulus: ?i64 = null,
            remainder: ?i64 = null,
            /// An option name other than MODULUS / REMAINDER (or one twice).
            bad_option: Span = .{},
            duplicate_option: Span = .{},
        };

        /// PARTITION BY strategy (key elements).
        pub const PartitionSpec = struct {
            strategy: PartitionStrategy = .none,
            elements: [partition_elements]PartitionElement = @splat(.{}),
            count: usize = 0,
            /// Position of the strategy word (errors point at it).
            start: u32 = 0,
            /// The strategy word when it is not RANGE / LIST / HASH.
            unknown: Span = .{},
        };

        pub const CreateTable = struct {
            if_not_exists: bool = false,
            invalid_definition: bool = false,
            schema: ?Ident = null,
            name: Ident = .{},
            /// Column definitions (Pool.columnDefsOf).
            columns: Run = .{},
            constraints: [config.table_constraints]ConstraintDef = undefined,
            constraint_count: usize = 0,
            /// CREATE [LOCAL | GLOBAL] TEMP / TEMPORARY (B11 wave 5): a
            /// relation of the session's pg_temp_N schema.
            temporary: bool = false,
            like: ?Like = null,
            /// A second LIKE clause (round 7, ddl lane).
            like_more: ?Like = null,
            /// INHERITS (first parent, more_inherits...).
            inherits: ?TableRef = null,
            more_inherits: [inherit_more]TableRef = undefined,
            more_inherit_count: u8 = 0,
            /// Table-level NOT NULL elements.
            not_nulls: [not_null_elements]NotNullDef = undefined,
            not_null_count: u8 = 0,
            partition_by: PartitionStrategy = .none,
            partition: PartitionSpec = .{},
            /// PARTITION OF parent FOR VALUES ...
            partition_of: ?TableRef = null,
            bound: PartitionBound = .{},
            /// CREATE TABLE ... AS query [WITH [NO] DATA]: Pool.queries index.
            as_query: u16 = none,
            as_columns: Run = .{},
            with_data: bool = true,
            /// CREATE TABLE ... AS EXECUTE name [(args)]: the prepared
            /// statement, its argument list, and where EXECUTE starts.
            as_execute: ?Ident = null,
            as_execute_args: u16 = none,
            as_execute_count: usize = 0,
            as_execute_at: usize = 0,
            /// GLOBAL TEMP (PostgreSQL's deprecation WARNING, then LOCAL).
            global_temp: bool = false,
            /// ON COMMIT PRESERVE ROWS / DELETE ROWS / DROP (B11 wave 5).
            on_commit: ?OnCommit = null,
            /// CREATE UNLOGGED TABLE (relpersistence 'u'; tableddl lane).
            unlogged: bool = false,
            /// CREATE FOREIGN TABLE: `access_method` is the SERVER name and
            /// `options` the OPTIONS list.
            foreign: bool = false,
            /// WITH (storage_parameter [= value], ...) in written order.
            options: [rel_options]RelOption = undefined,
            option_count: u8 = 0,
            /// CREATE TABLE name OF type [(elements)] [rest] (typed tables;
            /// tableddl lane): the type, its offset, the element list
            /// inside the parentheses and the clauses after it, as written.
            /// The Database expands it into a column list.
            of_type: ?TableRef = null,
            of_head: usize = 0,
            of_at: usize = 0,
            of_elements: Span = .{},
            of_rest: Span = .{},
            /// The composite type OID a typed table is created OF (set by
            /// the Database for the expanded statement; pg_class.reloftype).
            of_type_oid: u32 = 0,
            /// USING method (table_access_method_clause; round 14, near).
            access_method: ?Ident = null,
        };

        /// One storage parameter of CREATE TABLE ... WITH (...): an optional
        /// namespace (toast.), the name and the value as written (`value`
        /// spans the literal; `negative` a leading minus; `string` a quoted
        /// literal whose span excludes the quotes). No value: `has_value`
        /// false (PostgreSQL reads it as true).
        pub const RelOption = struct {
            space: ?Ident = null,
            name: Ident = .{},
            value: Span = .{},
            has_value: bool = false,
            negative: bool = false,
            string: bool = false,
        };
        pub const rel_options = 8;

        /// A temporary table's ON COMMIT action (F531).
        pub const OnCommit = enum(u8) { preserve_rows = 0, delete_rows = 1, drop = 2 };

        /// CREATE [UNIQUE] INDEX [IF NOT EXISTS] [name] ON table [USING m]
        /// (element [ASC|DESC] [NULLS FIRST|LAST], ...) [INCLUDE (columns)]
        /// [NULLS [NOT] DISTINCT] [WHERE predicate]. An element is a column
        /// (`column`) or an expression (`expression` source span).
        pub const IndexElement = struct { column: ?Ident = null, expression: Span = .{}, node: u16 = none, descending: bool = false, nulls_first: ?bool = null,
            /// The element's operator class name (B11 wave 7, functions lane).
            opclass: ?Ident = null,
            /// `opclass (name = value, ...)` under btree or hash: no class
            /// of theirs has options (22023 once the class resolves).
            opclass_options: bool = false };
        pub const CreateIndex = struct {
            unique: bool = false,
            /// CREATE INDEX CONCURRENTLY (ddl-dml, wave 4): never inside a
            /// transaction block (25001).
            concurrently: bool = false,
            if_not_exists: bool = false,
            name: ?Ident = null,
            table: TableRef = .{},
            /// Pool.indexElementsOf.
            elements: Run = .{},
            includes: Run = .{},
            nulls_not_distinct: bool = false,
            predicate: Span = .{},
            predicate_node: u16 = none,
            /// USING hash (B11 wave 5); btree otherwise.
            hash: bool = false,
            /// ON ONLY: a partitioned table's index without its partitions'.
            only: bool = false,
            /// USING gin / gist / brin / spgist (B11 wave 7, functions lane:
            /// an index_catalog.Method; 0 btree or hash).
            method: u8 = 0,
            /// USING rtree: gist, with DefineIndex's NOTICE.
            rtree: bool = false,
            /// WITH (storage parameters): validated as index_reloptions
            /// does, kept as pg_class.reloptions.
            options: [rel_options]RelOption = undefined,
            option_count: u8 = 0,
        };

        /// CREATE [OR REPLACE] [TEMP] VIEW / CREATE MATERIALIZED VIEW name
        /// [(columns)] AS query [WITH [NO] DATA].
        pub const CreateView = struct {
            materialized: bool = false,
            replace: bool = false,
            if_not_exists: bool = false,
            name: TableRef = .{},
            columns: Run = .{},
            query: u16 = none,
            text: Span = .{},
            with_data: bool = true,
            /// WITH [LOCAL | CASCADED] CHECK OPTION or WITH (check_option =
            /// ...) (B11 wave 5): 0 none, 1 LOCAL, 2 CASCADED.
            check_option: u8 = 0,
            /// CREATE [OR REPLACE] TEMP VIEW (F531).
            temporary: bool = false,
            /// CREATE RECURSIVE VIEW: `query` is makeRecursiveViewSelect's
            /// WITH RECURSIVE name (columns) AS (text) SELECT columns FROM name.
            recursive: bool = false,
            /// WITH (security_barrier, security_invoker ...) (B11 wave 6).
            view_options: ViewOptions = .{},
            /// CREATE MATERIALIZED VIEW ... USING method (round 14, near).
            access_method: ?Ident = null,
        };

        /// MERGE INTO target [AS alias] USING source ON condition WHEN ...
        pub const MergeAction = enum { update, delete, insert, nothing };
        pub const MergeWhen = struct {
            matched: bool = true,
            /// WHEN NOT MATCHED BY SOURCE.
            by_source: bool = false,
            condition: u16 = none,
            action: MergeAction = .nothing,
            assignments: Run = .{},
            columns: Run = .{},
            /// INSERT VALUES row (a values_row node) or none (DEFAULT VALUES).
            values: u16 = none,
            /// INSERT OVERRIDING SYSTEM | USER VALUE.
            overriding: Overriding = .none,
            /// INSERT's subscripted targets, as Insert.indirection.
            indirection: u16 = none,
        };
        /// WHEN clauses per MERGE (more are StatementTooComplex, 54001).
        pub const merge_clauses: usize = 64;
        pub const Merge = struct {
            table: TableRef = .{},
            /// USING items (a FROM-list query block, SELECT *).
            source: u16 = none,
            on: u16 = none,
            /// The WHEN clauses, a run Pool.keep made (mergeWhensOf).
            whens: Run = .{},
            /// The rows of the target that exist for the statement: the
            /// WHERE of the auto-updatable view a MERGE names (rewritten
            /// onto its base relation), over the target only.
            target_where: u16 = none,
            /// RETURNING (PostgreSQL 17/18): the target's, the sources',
            /// OLD / NEW and merge_action().
            returning: Returning = .{},
            /// MERGE INTO ONLY: the named table alone, not its inheritance
            /// children.
            only: bool = false,
            /// `WITH ... MERGE` (PostgreSQL 15+): the WITH list's block, as
            /// Update.with.
            with: u16 = none,
        };

        /// REFRESH MATERIALIZED VIEW name [WITH [NO] DATA]; `query` is the
        /// stored definition parsed into the statement pool by the facade.
        pub const Refresh = struct { name: TableRef = .{}, with_data: bool = true, query: u16 = none, concurrently: bool = false };

        /// SET CONSTRAINTS { ALL | name [, ...] } { DEFERRED | IMMEDIATE }.
        pub const SetConstraints = struct {
            all: bool = false,
            names: [8]Ident = undefined,
            /// A name's schema qualifier, when it has one.
            schemas: [8]?Ident = undefined,
            count: usize = 0,
            deferred: bool = false,
        };

        pub const CreateSequence = struct {
            if_not_exists: bool = false,
            name: TableRef = .{},
            options: sequence.Options = .{},
            /// CREATE TEMP SEQUENCE (F531).
            temporary: bool = false,
            /// CREATE UNLOGGED SEQUENCE: 'u' (0: logged).
            persistence: u8 = 0,
            /// OWNED BY table.column | NONE (tableddl lane).
            owned_by: ?SequenceOwner = null,
        };

        pub const Drop = struct { name: Ident, if_exists: bool = false, schema: ?Ident = null, cascade: bool = false, concurrently: bool = false };

        /// CREATE SCHEMA [IF NOT EXISTS] name.
        pub const CreateSchema = struct {
            name: Ident = .{},
            if_not_exists: bool = false,
            /// AUTHORIZATION role (ddl-dml, wave 4): a role name, or 1
            /// CURRENT_USER / CURRENT_ROLE, 2 SESSION_USER.
            owner: ?Ident = null,
            owner_special: u8 = 0,
            named: bool = true,
            /// Schema elements (ddl-alter, wave 5): the text after the name
            /// and AUTHORIZATION clause, run by the engine.
            elements: Span = .{},
        };

        /// DROP SCHEMA [IF EXISTS] name [CASCADE | RESTRICT].
        pub const DropSchema = struct { name: Ident = .{}, if_exists: bool = false, cascade: bool = false };

        pub const Target = struct {
            expr: u16 = none,
            star: bool = false,
            alias: ?Ident = null,
            expression_end: usize = 0,
        };

        /// RETURNING or T-SQL OUTPUT target list (count 0: none).
        pub const Returning = struct {
            /// Pool.returningOf.
            targets: Run = .{},
            output: bool = false,
            /// RETURNING WITH (OLD AS name, NEW AS name) (PostgreSQL 18):
            /// the aliases and the offsets of their OLD / NEW words; a
            /// repeated OLD or NEW (`repeated`, at `repeated_at`).
            old_alias: ?Ident = null,
            new_alias: ?Ident = null,
            old_at: usize = 0,
            new_at: usize = 0,
            repeated: enum { none, old, new } = .none,
            repeated_at: usize = 0,
        };

        pub const InsertSource = enum { values, query, default_values };

        /// ON CONFLICT [(columns) | ON CONSTRAINT name] DO NOTHING |
        /// DO UPDATE SET ... [WHERE ...].
        pub const OnConflict = struct {
            columns: Run = .{},
            constraint: ?Ident = null,
            action: ConflictAction = .nothing,
            assignments: Run = .{},
            where: u16 = none,
            /// Expression elements of the inference target (B11 wave 6:
            /// `ON CONFLICT (lower(email))` infers a unique expression index).
            /// Pool.nodeListOf.
            expressions: Run = .{},
            /// Elements written with COLLATE or an operator class
            /// (InferenceElem.infercollid / inferopclass), Pool.nodeListOf:
            /// a node that is never typed, its `a` the expression element
            /// (none: the column `name`), its COLLATE clause a column
            /// element's, `qualifier` the operator class.
            limits: Run = .{},
            /// `ON CONFLICT (target) WHERE index_predicate` (B11 wave 7,
            /// functions lane): infers a partial unique index it implies.
            index_where: u16 = none,
            /// Offset of ON CONFLICT's ON (error positions).
            at: u32 = 0,
        };

        pub const Insert = struct {
            schema: ?Ident = null,
            table: Ident = .{},
            alias: ?Ident = null,
            explicit_columns: bool = false,
            columns: Run = .{},
            source: InsertSource = .values,
            /// First values_row node (VALUES rows linked by `next`).
            rows: u16 = none,
            row_count: usize = 0,
            /// INSERT ... SELECT: index into Pool.queries.
            query: u16 = none,
            overriding: Overriding = .none,
            replace: bool = false,
            /// SQLite's INSERT OR action (sqlite_semantics).
            or_action: OrAction = .none,
            conflict: ?OnConflict = null,
            returning: Returning = .{},
            /// `WITH ... INSERT` (B12 wave 7): the query block holding the
            /// WITH list, or none. An INSERT ... SELECT's query takes them.
            with: u16 = none,
            /// Target columns with subscripts or fields (`f[1]`, `f.x[2]`):
            /// a list (linked by `next`) of carrier nodes, each with the
            /// target position in `integer` and in `a` its read tree
            /// (array_subscript / field_select nodes) over a null_literal
            /// leaf; none when every target is a plain column.
            indirection: u16 = none,
        };

        pub const OrderKey = struct {
            expr: u16 = none,
            descending: bool = false,
            nulls_first: ?bool = null,
            /// `USING op`: 1 + its index in `using_operators` (the binder
            /// checks it against the key's type); fits the struct's padding.
            using: u8 = 0,
        };

        /// Operators ORDER BY ... USING may name (others are a syntax error).
        pub const using_operators = [_][]const u8{ "<", ">", "*<", "*>", "~<~", "~>~", "=", "<>", "!=", "<=", ">=", "*=", "*<>", "*<=", "*>=", "~<=~", "~>=~", "+", "-", "*", "/", "%", "^", "@@", "@>", "<@", "&&", "||", "~", "!~", "~~", "!~~", "~*", "!~*", "#", "<<", ">>", "&", "|", "<->", "?", "@", "~=", "-|-", "&<", "&>" } ++ pattern_operators;
        /// `using` past the written operators: `~<~` / `~>~` of a key the
        /// parser gave its COLLATE "C".
        pub const pattern_operators = [_][]const u8{ "~<~", "~>~" };
        pub const written_operators: usize = using_operators.len - pattern_operators.len;

        pub const WindowKind=enum {aggregate,rank,dense_rank,row_number,lag,lead,percent_rank,cume_dist,ntile,first_value,last_value,nth_value};
        pub const Frame=enum {default,rows_prefix,full,rows,groups,range};
        pub const BoundKind=enum {unbounded_preceding,preceding,current_row,following,unbounded_following};
        pub const FrameBound=struct {kind:BoundKind=.current_row,offset:u16=none};
        pub const Exclusion=enum {no_others,current_row,group,ties};
        pub const Window=struct {
            /// The statement offset of the specification's `(` (its errors' position).
            location:u32=0,
            definition:?Ident=null,base:?Ident=null,direct:bool=false,framed:bool=false,next:u16=none,
            partition_typed:bool=false,order_typed:bool=false,bounds_typed:bool=false,
            /// Keys live in the statement's Pool (partitionOf, orderOf).
            partition_start:u16=0,partition_count:usize=0,
            order_start:u16=0,order_count:usize=0,
            frame:Frame=.default,
            /// `BETWEEN start AND end` was written (ruleutils prints it so).
            between:bool=false,
            start:FrameBound=.{.kind=.unbounded_preceding},end:FrameBound=.{},
            exclude:Exclusion=.no_others,
        };

        pub const TableRef = struct {
            schema: ?Ident = null,
            name: Ident = .{},
            alias: ?Ident = null,
        };

        /// One FROM item: a table or CTE name, or a derived table
        /// (`query` != none), joined to the items before it.
        pub const FromItem = struct {
            /// pg_catalog / information_schema / public qualifier.
            schema: ?Ident = null,
            name: Ident = .{},
            alias: ?Ident = null,
            query: u16 = none,
            join: JoinKind = .first,
            /// A separate FROM operand, rather than SQL CROSS JOIN.
            comma_separated: bool = false,
            on: u16 = none,
            using: Run = .{},
            /// FROM ONLY name: no inheritance children.
            only: bool = false,
            /// A derived table expanded from a stored view definition.
            view: bool = false,
            view_table: u16 = none,
            /// An inheritance or partition family expanded to UNION ALL: the
            /// derived table's last column is the hidden tableoid.
            family: bool = false,
            /// The table a row-security expansion reads (privileges lane,
            /// wave 6): the statement's column reads of the item are that
            /// table's, its policy quals' are not checked.
            secured_table: u16 = none,
            /// The table's policies stand at the end of the block's WHERE
            /// (Database.expandBlocks merged them).
            policed: bool = false,
            // Query composition (B11). NATURAL join: USING over every common
            // column name of the two operands.
            natural: bool = false,
            /// LATERAL derived table: it sees the FROM items before it.
            lateral: bool = false,
            /// `(a JOIN b ...) AS alias`: the derived table standing for an
            /// aliased join (its items are hidden: errorMissingRTE).
            join_alias: bool = false,
            /// This item starts a parenthesized right join operand that ends
            /// at item `group_end`; `join`/`on` join that whole group.
            group_end: u16 = none,
            /// `AS alias (c1, c2, ...)`: column nodes linked by `next`.
            column_aliases: u16 = none,
            /// Table function call (function node) in FROM, WITH ORDINALITY.
            function: u16 = none,
            ordinality: bool = false,
            /// TABLESAMPLE method (0 none, 1 BERNOULLI, 2 SYSTEM), its
            /// percentage argument and REPEATABLE seed expressions.
            sample_method: u8 = 0,
            sample_percent: u16 = none,
            sample_seed: u16 = none,
            /// `JOIN ... USING (columns) AS alias` (F404, B11 wave 5): the
            /// range variable naming the join's merged columns.
            using_alias: ?Ident = null,
        };

        pub const Cte = struct {
            name: Ident = .{},
            columns: Run = .{},
            query: u16 = none,
            // Query composition (B11).
            /// [NOT] MATERIALIZED as written (0 default, 1 MATERIALIZED,
            /// 2 NOT MATERIALIZED). Results are identical: the engine always
            /// materializes, and PostgreSQL never inlines volatile bodies.
            materialized: u8 = 0,
            /// Data-modifying body (INSERT/UPDATE/DELETE ... RETURNING):
            /// statement kind and the source offset of its first keyword.
            dml: DmlKind = .none,
            dml_start: usize = 0,
            /// The data-modifying body sits below the statement's top
            /// level: the binder reports PostgreSQL's 0A000 at the name.
            dml_nested: bool = false,
            /// Its first query block: the binder's second parse takes the
            /// blocks of the first, which expandRelations expanded.
            dml_block: u16 = 0,
            /// The body has a WITH list of its own before the
            /// data-modifying statement; its blocks end at `dml_end`.
            dml_with: bool = false,
            dml_end: u16 = 0,
            /// SEARCH {DEPTH|BREADTH} FIRST BY columns SET name.
            search: SearchClause = .{},
            /// CYCLE columns SET mark [TO value DEFAULT value] USING path.
            cycle: CycleClause = .{},
        };

        pub const DmlKind = enum { none, insert, update, delete, merge };

        pub const SearchClause = struct {
            present: bool = false,
            /// Statement offset of SEARCH (its errors' position).
            location: u32 = 0,
            breadth: bool = false,
            /// Column nodes (names only) linked by `next`.
            columns: u16 = none,
            set: Ident = .{},
        };

        pub const CycleClause = struct {
            present: bool = false,
            /// Statement offset of CYCLE (its errors' position).
            location: u32 = 0,
            columns: u16 = none,
            mark: Ident = .{},
            /// TO / DEFAULT values (none: boolean true / false).
            mark_value: u16 = none,
            mark_default: u16 = none,
            path: Ident = .{},
        };

        /// A query block: a SELECT core, or a set operation over the
        /// blocks `left` and `right` (set_op != none). ORDER BY, LIMIT and
        /// OFFSET apply to the block's result.
        pub const Select = struct {
            /// The select list: a run of the statement's list
            /// (Pool.targets, Pool.pushTarget), up to projection_columns
            /// entries. A block held [projection_columns] of them inline,
            /// in every block of the pool. A VALUES block has none (its
            /// `count` is its width).
            targets: []Target = &.{},
            /// Entries of Pool.targets reserved for `targets` from its
            /// start (pushTarget).
            target_room: u32 = 0,
            count: usize = 0,
            /// The single FROM table of a simple statement.
            from: ?TableRef = null,
            items: [config.relations]FromItem = undefined,
            item_count: usize = 0,
            where: u16 = none,
            distinct: bool = false,
            distinct_on: [config.list_keys]u16 = undefined,
            distinct_on_count: usize = 0,
            group: [config.list_keys]u16 = undefined,
            group_count: usize = 0,
            rollup:bool=false,
            having: u16 = none,
            window_defs:u16=none,
            order: [config.list_keys]OrderKey = undefined,
            order_count: usize = 0,
            /// No LIMIT (or LIMIT ALL) is maxInt(u64).
            limit: u64 = 0xffffffffffffffff,
            offset: u64 = 0,
            limit_present:bool=false,
            offset_present:bool=false,
            negative_limit: bool = false,
            negative_offset: bool = false,
            lock: Locking = .{},
            set_op: SetOp = .none,
            set_all: bool = false,
            left: u16 = none,
            right: u16 = none,
            /// The block's WITH queries: a run of the statement's list
            /// (Pool.ctes), in the order written. A block holds no slots
            /// of its own (they were Config.ctes entries in every block).
            ctes: []Cte = &.{},
            cte_count: usize = 0,
            recursive: bool = false,
            // Query composition (B11).
            /// GROUPING SETS / CUBE / composite ROLLUP: int_literal nodes
            /// linked by `next`, each a bit mask over `group` positions.
            grouping_sets: u16 = none,
            /// The clause as written, for the deparser (none: a plain
            /// list): its elements linked by `next` (GroupingNode).
            grouping_tree: u16 = none,
            /// GROUP BY DISTINCT: duplicate grouping sets are removed.
            group_distinct: bool = false,
            /// LIMIT / OFFSET / FETCH count expressions (none: the constant
            /// `limit` / `offset` fields apply).
            limit_expr: u16 = none,
            offset_expr: u16 = none,
            /// FETCH FIRST n ROWS WITH TIES.
            with_ties: bool = false,
            /// Standalone VALUES block: values_row nodes linked by `next`.
            values: u16 = none,
        };

        pub const Assignment = struct {
            column: Ident = .{},
            value: u16 = none,
            /// `SET column.field... = v` (composite field steps, mixed with
            /// subscripts): the target as a read tree (field_select /
            /// array_subscript nodes) over a column node leaf; the binder
            /// folds it (transformAssignmentIndirection). none: plain.
            indirection: u16 = none,
        };

        pub const Update = struct {
            /// UPDATE ONLY: no inheritance children.
            only: bool = false,
            schema: ?Ident = null,
            table: Ident = .{},
            assignments: Run = .{},
            where: u16 = none,
            returning: Returning = .{},
            alias: ?Ident = null,
            /// UPDATE ... FROM items: a query block (index into Pool.queries)
            /// holding only the FROM list, or none.
            from: u16 = none,
            /// WHERE CURRENT OF cursor (E121-06, B11 wave 5).
            current_of: ?Ident = null,
            /// Row-security quals AND-ed into WHERE (privileges lane, wave
            /// 6): their columns need no SELECT.
            security: u16 = none,
            /// `WITH ... UPDATE` (B12 wave 7): the query block holding the
            /// WITH list (CTEs visible to FROM and subqueries), or none.
            with: u16 = none,
            /// SQLite's UPDATE OR action (sqlite_semantics).
            or_action: OrAction = .none,
        };

        pub const Delete = struct {
            only: bool = false,
            schema: ?Ident = null,
            table: Ident = .{},
            where: u16 = none,
            returning: Returning = .{},
            alias: ?Ident = null,
            /// DELETE ... USING items (a FROM-list query block), or none.
            using: u16 = none,
            /// WHERE CURRENT OF cursor (E121-07, B11 wave 5).
            current_of: ?Ident = null,
            /// Row-security quals AND-ed into WHERE (privileges lane, wave 6).
            security: u16 = none,
            /// `WITH ... DELETE` (B12 wave 7), as Update.with.
            with: u16 = none,
        };

        /// COPY t [(columns)] FROM {STDIN | 'file'} | COPY t [(columns)] |
        /// (query) TO {STDOUT | 'file'}, with options. `query` is the raw
        /// text of `(query)`.
        pub const Copy = struct {
            table: TableRef = .{},
            explicit_columns: bool = false,
            columns: Run = .{},
            query: ?Span = null,
            direction: CopyDirection = .from,
            options: CopyOptions = .{},
            force_quote_all: bool = false,
            /// FORCE_QUOTE column names (Pool.quoteNamesOf).
            force_quote_columns: Run = .{},
            /// FROM 'file' / TO 'file': the server-side file name as
            /// written (lexer.decodeQuoted gives its bytes).
            file: ?lexer.Quoted = null,
            /// FROM PROGRAM / TO PROGRAM (refused: no program is run).
            program: bool = false,
            /// FORCE_NOT_NULL / FORCE_NULL column names (Pool.quoteNamesOf;
            /// the `_all` flags of CopyOptions say `*`).
            force_not_null_columns: Run = .{},
            force_null_columns: Run = .{},
            /// COPY FROM ... WHERE condition (a node; none: no WHERE) and
            /// the WHERE keyword's offset + 1 (COPY TO refuses it there).
            where: u16 = none,
            where_at: u32 = 0,
        };

        /// TRUNCATE [TABLE] [ONLY] name [, ...] [RESTART | CONTINUE IDENTITY]
        /// [CASCADE | RESTRICT].
        pub const Truncate = struct {
            /// The listed tables (Pool.tableRefsOf; ONLY name: no
            /// inheritance children, ddl-dml wave 4).
            tables: Run = .{},
            count: usize = 0,
            restart_identity: bool = false,
            /// CASCADE: tables referencing a truncated table are truncated.
            cascade: bool = false,
        };

        /// One ALTER TABLE action. Column-level CHECK / UNIQUE of an ADD
        /// COLUMN follow it as add_constraint actions.
        pub const AlterAction = union(enum) {
            /// constraints: how many add_constraint actions (the column's
            /// own CHECK / UNIQUE / REFERENCES) follow it.
            add_column: struct { column: ColumnDef, if_not_exists: bool = false, constraints: u16 = 0 },
            drop_column: struct { name: Ident, if_exists: bool = false, cascade: bool = false },
            rename_column: struct { from: Ident, to: Ident },
            set_default: struct { column: Ident, expression: Span },
            drop_default: Ident,
            add_identity: struct {
                column: Ident,
                always: bool,
                name: ?TableRef = null,
                options: sequence.Options = .{},
            },
            set_not_null: Ident,
            drop_not_null: Ident,
            legacy_attribute_options: Ident,
            /// Index into AlterTable.constraints: a definition carries two
            /// column lists, too large to repeat in every action slot.
            add_constraint: u8,
            drop_constraint: struct { name: Ident, if_exists: bool = false },
            rename_table: Ident,
            // ddl-dml (wave 4): ALTER TABLE parent ATTACH / DETACH PARTITION.
            /// The bound is AlterTable.attach_bound (ATTACH stands alone).
            attach_partition: struct { table: TableRef },
            detach_partition: struct { table: TableRef, concurrently: bool = false, finalize: bool = false },
            rename_constraint: struct { from: Ident, to: Ident },
            validate_constraint: Ident,
            // ALTER [COLUMN] c DROP IDENTITY / DROP EXPRESSION [IF EXISTS],
            // SET GENERATED { ALWAYS | BY DEFAULT }, RESTART [[WITH] n].
            drop_identity: struct { column: Ident, if_exists: bool = false },
            drop_expression: struct { column: Ident, if_exists: bool = false },
            set_generated: struct { column: Ident, always: bool },
            restart_identity: struct { column: Ident, value: ?i64 = null },
            /// ALTER COLUMN c SET sequence_option ... in an identity option
            /// list (tableddl lane); RESTART and SET GENERATED in the same
            /// list are their own actions.
            identity_options: struct { column: Ident, options: sequence.Options },
            /// ALTER COLUMN c SET EXPRESSION AS (expression) (PostgreSQL 17).
            set_expression: struct { column: Ident, expression: Span },
            /// ALTER CONSTRAINT name [NOT] ENFORCED.
            alter_enforced: struct { name: Ident, enforced: bool },
            /// ALTER [COLUMN] c [SET DATA] TYPE t [COLLATE n] [USING expr]
            /// (ddl-alter, wave 5). `collation` is the COLLATE clause;
            /// `using` is the expression's source span.
            alter_type: struct { column: Ident, type_name: TypeName, typmod: i32 = -1, collation: CollateClause = .{}, using: Span = .{}, user_type: Ident = .{}, user_type_schema: Ident = .{}, user_array: bool = false },
            /// ALTER [COLUMN] c SET STATISTICS n / SET STORAGE s / SET
            /// COMPRESSION m (ddl-alter; the binder keeps the last two in
            /// the table's settings, rel_settings.sig).
            column_option: struct { column: Ident, option: ColumnOption, value: i64 = 0 },
            /// ALTER CONSTRAINT name [[NOT] DEFERRABLE] [INITIALLY
            /// {DEFERRED | IMMEDIATE}] (ddl-alter): 0 unset, 1 no, 2 yes.
            alter_deferrable: struct { name: Ident, deferrable: u8 = 0, deferred: u8 = 0 },
            /// ALTER VIEW / ALTER TABLE ... SET SCHEMA s (B11 wave 6; views only).
            set_schema: Ident,
            /// ALTER VIEW ... SET / RESET (view options) (B11 wave 6).
            view_options: ViewOptions,
            /// ALTER TABLE child INHERIT parent / NO INHERIT parent.
            inherit: TableRef,
            no_inherit: TableRef,
            /// ADD [CONSTRAINT n] NOT NULL column [NO INHERIT].
            add_not_null: NotNullDef,
            /// ALTER CONSTRAINT name [NO] INHERIT (a NOT NULL constraint).
            alter_inherit: struct { name: Ident, inherit: bool },
            // Relation settings (tableddl lane, rel_settings.sig): SET
            // LOGGED / UNLOGGED (true: UNLOGGED), SET / RESET (storage
            // parameters) over AlterTable.options[first..][0..count],
            // CLUSTER ON index / SET WITHOUT CLUSTER, REPLICA IDENTITY
            // {DEFAULT | FULL | NOTHING | USING INDEX i} (kind d f n i),
            // SET WITHOUT OIDS, and a column's SET / RESET (attribute
            // options).
            set_persistence: bool,
            /// OF type / NOT OF (typed tables; tableddl lane).
            of_type: TableRef,
            not_of: void,
            table_options: struct { reset: bool, first: u8, count: u8 },
            cluster_on: Ident,
            /// SET ACCESS METHOD name (null: DEFAULT).
            set_access_method: ?Ident,
            without_cluster,
            replica_identity: struct { kind: u8, index: Ident = .{} },
            without_oids,
            column_settings: struct { column: Ident, reset: bool, first: u8, count: u8 },
        };

        /// SET STORAGE / SET COMPRESSION / SET STATISTICS (ddl-alter).
        /// index_statistics: ALTER INDEX ... ALTER [COLUMN] n SET STATISTICS
        /// (the column Ident spans the number).
        pub const ColumnOption = enum(u8) { statistics, storage_plain, storage_external, storage_extended, storage_main, storage_default, compression_pglz, compression_lz4, compression_default, index_statistics };

        /// View options of ALTER VIEW SET / RESET: bits 1 check_option, 2
        /// security_barrier, 4 security_invoker; SET gives their values.
        pub const ViewOptions = struct { set: u8 = 0, reset: u8 = 0, check_option: u8 = 0, barrier: bool = false, invoker: bool = false,
            /// security_invoker came before security_barrier in the list.
            invoker_first: bool = false,
            /// A refused option (the binder raises PostgreSQL's 22023):
            /// 1 unrecognized parameter (`bad_name`), 2 a boolean option's
            /// invalid value, 3 check_option's (`bad_value`; `bad_option`
            /// the option bit).
            bad: u8 = 0,
            bad_option: u8 = 0,
            bad_name: Span = .{},
            bad_value: Span = .{} };

        /// ALTER TABLE [IF EXISTS] [ONLY] name action [, ...] | RENAME ...
        pub const AlterTable = struct {
            if_exists: bool = false,
            /// ALTER VIEW (B11 wave 6): the relation must be a view.
            view: bool = false,
            /// ALTER MATERIALIZED VIEW: a materialized view.
            materialized: bool = false,
            /// ALTER INDEX ... RENAME TO (round 4, ddl lane).
            index: bool = false,
            /// ALTER FOREIGN TABLE: a foreign table.
            foreign: bool = false,
            table: TableRef = .{},
            /// Pool.actionsOf.
            actions: Run = .{},
            constraints: [config.table_constraints]ConstraintDef = undefined,
            constraint_count: usize = 0,
            /// ALTER TABLE ONLY (wave 6 planner: ALTER COLUMN TYPE checks it).
            only: bool = false,
            /// Storage parameters / attribute options of the actions
            /// (table_options, column_settings), in written order.
            options: [rel_options]RelOption = undefined,
            option_count: u8 = 0,
            /// ATTACH PARTITION's FOR VALUES / DEFAULT.
            attach_bound: PartitionBound = .{},
        };

        pub const Statement = union(enum) {
            create_table: CreateTable,
            drop_table: Drop,
            create_sequence: CreateSequence,
            drop_sequence: Drop,
            insert: Insert,
            /// A simple single-table SELECT: index into Pool.queries.
            select: u16,
            /// A query for the general engine: index into Pool.queries.
            query: u16,
            update: Update,
            delete: Delete,
            control: Control,
            copy: Copy,
            truncate: Truncate,
            alter_table: AlterTable,
            alter_sequence: AlterSequence,
            create_schema: CreateSchema,
            drop_schema: DropSchema,
            create_index: CreateIndex,
            drop_index: Drop,
            create_view: CreateView,
            /// DROP VIEW / DROP MATERIALIZED VIEW (`materialized`).
            drop_view: struct { drop: Drop, materialized: bool },
            refresh_view: Refresh,
            merge: Merge,
            set_constraints: SetConstraints,
            /// Session and transaction-scoped commands executed by the
            /// engine (tx-session lane, session.sig): LOCK TABLE, cursors,
            /// SQL prepared statements, LISTEN/NOTIFY/UNLISTEN.
            session: SessionCommand,
            /// Roles, grants, policies, comments, foreign servers and
            /// publications (catalog_objects.sig, B11 wave 3).
            catalog_object: catalog_objects.Statement,
        };

        /// `body`: byte offset of the inner statement (DECLARE's query,
        /// PREPARE's statement) in the source; it is re-parsed at run time.
        pub const SessionCommand = union(enum) {
            /// `tables`: Pool.tableRefsOf.
            lock_table: struct { tables: Run = .{}, count: usize = 0, mode: TableLockMode = .access_exclusive, nowait: bool = false },
            declare: struct { name: Ident, scroll: ?bool = null, hold: bool = false, binary: bool = false, body: usize = 0 },
            fetch: struct { name: Ident, direction: FetchDirection = .forward, count: i64 = 1, all: bool = false, move: bool = false },
            close: struct { name: Ident = .{}, all: bool = false },
            prepare: struct { name: Ident, types: [config.statement_parameters]TypeName = undefined, typmods: [config.statement_parameters]i32 = undefined, count: usize = 0, body: usize = 0 },
            execute: struct { name: Ident, args: u16 = none, count: usize = 0 },
            deallocate: struct { name: Ident = .{}, all: bool = false },
            listen: Ident,
            unlisten: struct { name: Ident = .{}, all: bool = false },
            notify: struct { channel: Ident, payload: ?lexer.Quoted = null },
            /// DISCARD { ALL | TEMP | PLANS | SEQUENCES } (U-12, wave 7 wire lane).
            discard: DiscardTarget,
            /// LOAD 'filename' (load_file; r15 security).
            load: lexer.Quoted,
        };
    };
}

pub const DiscardTarget = enum { all, temp, plans, sequences };

pub const CopyDirection = enum { from, to };
pub const CopyFormat = enum { text, csv, binary };
pub const CopyHeader = enum { off, on, match };

/// A decoded COPY option string (DELIMITER, NULL, QUOTE, ESCAPE). `len` is
/// the decoded length even when it exceeds `bytes` (validation rejects it).
pub const CopyText = struct {
    set: bool = false,
    bytes: [64]u8 = @splat(0),
    len: usize = 0,

    pub fn slice(self: *const CopyText) []const u8 {
        return self.bytes[0..@min(self.len, self.bytes.len)];
    }
};

pub const CopyOnError = enum(u8) { unset, stop, ignore };
pub const CopyVerbosity = enum(u8) { unset, default, verbose, silent };

/// The first error of ProcessCopyOptions' option loop (in list order),
/// raised by Database.copyInfo with PostgreSQL's text: `bad_at` is the
/// option name's offset + 1 (its statement position), `bad_value` the
/// value or name the message quotes.
pub const CopyBad = enum(u8) {
    none,
    /// conflicting or redundant options (42601, position).
    conflict,
    /// COPY format "x" not recognized (22023, position).
    format,
    /// HEADER requires a Boolean value or "match" (42601).
    header_value,
    /// cannot use "match" with HEADER in COPY TO (0A000).
    header_match_to,
    /// COPY ON_ERROR cannot be used with COPY TO (22023, position).
    on_error_to,
    /// COPY ON_ERROR "x" not recognized (22023, position).
    on_error_value,
    /// COPY LOG_VERBOSITY "x" not recognized (22023, position).
    verbosity_value,
    /// option "x" not recognized (42601, position).
    unknown_option,
    /// argument to option "x" must be a list of column names (22023, position).
    column_list,
    /// x requires a parameter (42601).
    needs_parameter,
    /// x requires a Boolean value (42601).
    needs_boolean,
    /// argument to option "encoding" must be a valid encoding name (22023, position).
    encoding,
    /// REJECT_LIMIT requires a numeric value (42601).
    reject_limit_numeric,
    /// REJECT_LIMIT (n) must be greater than zero (22023).
    reject_limit_value,
};

/// COPY options as written; Database.copyInfo validates them and fills the
/// PostgreSQL defaults (text: tab and \N; csv: comma, empty NULL, `"`).
pub const CopyOptions = struct {
    format: CopyFormat = .text,
    format_set: bool = false,
    delimiter: CopyText = .{},
    null_string: CopyText = .{},
    quote: CopyText = .{},
    escape: CopyText = .{},
    header: CopyHeader = .off,
    header_set: bool = false,
    freeze_set: bool = false,
    encoding_set: bool = false,
    /// DEFAULT 'marker' (COPY FROM).
    default_string: CopyText = .{},
    freeze: bool = false,
    /// ENCODING 'name' as written.
    encoding: CopyText = .{},
    on_error: CopyOnError = .unset,
    log_verbosity: CopyVerbosity = .unset,
    reject_limit: i64 = 0,
    reject_limit_set: bool = false,
    force_quote_set: bool = false,
    force_not_null_set: bool = false,
    force_not_null_all: bool = false,
    force_null_set: bool = false,
    force_null_all: bool = false,
    convert_selectively: bool = false,
    bad: CopyBad = .none,
    bad_at: u32 = 0,
    bad_value: CopyText = .{},
};

pub const Overriding = enum { none, system, user };

pub const ConflictAction = enum { none, nothing, update };

/// SQLite's conflict clause, `INSERT OR action` / `UPDATE OR action`
/// (lang_conflict.html; bound under Session.sqlite_semantics only).
pub const OrAction = enum(u8) { none, rollback, abort, fail, ignore, replace };

pub const JoinKind = enum { first, cross, inner, left, right, full };
pub const SetOp = enum { none, @"union", intersect, except };

/// SELECT ... FOR {UPDATE|NO KEY UPDATE|SHARE|KEY SHARE} [OF name [, ...]]
/// [NOWAIT|SKIP LOCKED]. `of` is the first OF name; `of_other` the first
/// OF name spelled differently (single-table locking: 42P01 when bound).
pub const LockStrength = enum { none, update, share, key_share, no_key_update };
pub const LockWait = enum { block, nowait, skip_locked };
pub const Locking = struct {
    strength: LockStrength = .none,
    wait: LockWait = .block,
    of: Ident = .{},
    of_set: bool = false,
    of_other: Ident = .{},
    of_other_set: bool = false,
    /// Every locking clause (B12 wave 7, ddl-compat): a clause without OF
    /// sets `all_strength` / `all_wait`; each OF name keeps its clause's
    /// strength and wait. PostgreSQL applies the strongest strength and
    /// the strongest wait policy (NOWAIT > SKIP LOCKED > block) a relation
    /// is named with. The general query engine reads these.
    all_strength: LockStrength = .none,
    all_wait: LockWait = .block,
    name_count: u8 = 0,
    names: [lock_names]Ident = undefined,
    name_strength: [lock_names]LockStrength = undefined,
    name_wait: [lock_names]LockWait = undefined,
    clauses: u8 = 0,
};

/// OF names across a block's locking clauses (54001 beyond).
pub const lock_names = 8;

/// PostgreSQL's LCS_asString: the clause's words in messages.
pub fn lockWords(strength: LockStrength) []const u8 {
    return switch (strength) {
        .none, .update => "FOR UPDATE",
        .no_key_update => "FOR NO KEY UPDATE",
        .share => "FOR SHARE",
        .key_share => "FOR KEY SHARE",
    };
}

/// The stronger of two row-lock strengths (PostgreSQL LockClauseStrength order).
pub fn strongerLock(a: LockStrength, b: LockStrength) LockStrength {
    const rank = struct {
        fn of(s: LockStrength) u8 {
            return switch (s) {
                .none => 0,
                .key_share => 1,
                .share => 2,
                .no_key_update => 3,
                .update => 4,
            };
        }
    };
    return if (rank.of(b) > rank.of(a)) b else a;
}

/// The stronger wait policy (PostgreSQL: LockWaitBlock < LockWaitSkip < LockWaitError).
pub fn strongerWait(a: LockWait, b: LockWait) LockWait {
    const rank = struct {
        fn of(w: LockWait) u8 {
            return switch (w) {
                .block => 0,
                .skip_locked => 1,
                .nowait => 2,
            };
        }
    };
    return if (rank.of(b) > rank.of(a)) b else a;
}

pub const Isolation = enum { default, read_uncommitted, read_committed, repeatable_read, serializable };

/// Transaction modes of BEGIN / START TRANSACTION / SET TRANSACTION / SET
/// SESSION CHARACTERISTICS AS TRANSACTION (null: not given).
/// Interval qualifier fields, coarsest first.
pub const IntervalField = enum(u8) { none, year, month, day, hour, minute, second };

pub const Characteristics = struct {
    isolation: Isolation = .default,
    read_only: ?bool = null,
    deferrable: ?bool = null,
    /// SET TRANSACTION SNAPSHOT 'id': the literal's text as written.
    snapshot: ?[]const u8 = null,
};

/// A configuration parameter name: an identifier, or the special SQL forms
/// TIME ZONE, XML OPTION and TRANSACTION ISOLATION LEVEL.
pub const SettingName = struct {
    ident: Ident = .{},
    special: enum { none, time_zone, xml_option, transaction_isolation, session_authorization, schema } = .none,
};

/// SET value: DEFAULT, LOCAL (TIME ZONE LOCAL), a word, a string literal or
/// a (signed) number. `span` is the raw word/number; `quoted` the string.
pub const SettingValue = struct {
    kind: enum { default, word, string, number, interval } = .default,
    /// SET TIME ZONE INTERVAL 'text' [fields] (F761, B11 wave 5): the
    /// qualifier's last field (IntervalField; none without one).
    interval_field: IntervalField = .none,
    span: Span = .{},
    // Sign of a numeric token, separate from whitespace or comments.
    number_sign: u8 = 0,
    integer: bool = false,
    quoted: lexer.Quoted = .{ .start = 0, .end = 0, .len = 0 },
    /// A comma list (`SET search_path TO a, b`): its raw source bytes
    /// [list_start, list_end); 0 when the value is a single item.
    list_start: usize = 0,
    list_end: usize = 0,
};

/// Transaction control and session commands; executed by the store, never
/// by a single statement.
pub const PreparedTransactionAction = enum { prepare, commit, rollback };

/// VACUUM / ANALYZE / REINDEX / CLUSTER / CHECKPOINT (B12 wave 7,
/// ddl-compat): options, targets and ANALYZE column lists.
pub const maintenance_targets = 8;
pub const maintenance_columns = 16;
pub const MaintenanceOperation = enum { vacuum, analyze, reindex, cluster, checkpoint };
pub const ReindexKind = enum { none, index, table, schema, database, system };
pub const MaintenanceTarget = struct {
    schema: ?Ident = null,
    name: Ident = .{},
    only: bool = false,
    column_start: u8 = 0,
    column_count: u8 = 0,
};
pub const Maintenance = struct {
    operation: MaintenanceOperation,
    full: bool = false,
    /// VACUUM ... ANALYZE.
    analyze: bool = false,
    verbose: bool = false,
    concurrently: bool = false,
    reindex: ReindexKind = .none,
    /// REINDEX DATABASE / SYSTEM name, when given.
    database: ?Ident = null,
    /// CLUSTER table USING index.
    using: ?Ident = null,
    /// An option PostgreSQL does not know (42601 with its position).
    bad_option: ?Span = null,
    /// A column list without ANALYZE (VACUUM; 42601).
    columns_without_analyze: bool = false,
    target_count: u8 = 0,
    targets: [maintenance_targets]MaintenanceTarget = undefined,
    column_count: u8 = 0,
    columns: [maintenance_columns]Ident = undefined,
};

pub const Control = union(enum) {
    maintenance: Maintenance,
    begin: Characteristics,
    commit: void,
    rollback: void,
    prepared_transaction: struct { action: PreparedTransactionAction, gid: lexer.Quoted },
    savepoint: Ident,
    release: Ident,
    rollback_to: Ident,
    set: struct { local: bool, name: SettingName, value: SettingValue },
    set_transaction: Characteristics,
    show: SettingName,
    /// null = RESET ALL.
    reset: ?SettingName,
    set_session_characteristics: Characteristics,
    /// COMMIT / ROLLBACK AND CHAIN (T261, B11 wave 5): the next
    /// transaction starts at once with the same characteristics.
    commit_chain: void,
    rollback_chain: void,
};

/// LOCK TABLE modes (PostgreSQL's eight, weakest first).
pub const TableLockMode = enum { access_share, row_share, row_exclusive, share_update_exclusive, share, share_row_exclusive, exclusive, access_exclusive };

/// FETCH / MOVE direction; `count` is the row count or position.
pub const FetchDirection = enum { forward, backward, absolute, relative };
