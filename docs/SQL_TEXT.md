# SQL text features (conformance lane B11, wave 3)

> Wave 6 (`w6/collations`, contract `contract-sql-collations`, checked
> against native PostgreSQL 18.7 with the database locale C.UTF-8 under
> libc) adds user collations and PostgreSQL's collation derivation; it
> supersedes the Collation row below. See "Collations (wave 6)".

> Wave 5 (`w5/text-json-time`, contract `contract-sql-text-json-time`,
> checked against native PostgreSQL 18.7) adds the lexical forms
> (compound string literals, NAMEDATALEN truncation with NOTICE 42622,
> U&"" identifiers, 0x / 0o / 0b and underscore literals), width_bucket,
> the hyperbolic and degree trigonometric functions, glibc's cbrt,
> factorial, ANY_VALUE, NCHAR / N'' literals, PostgreSQL's interval_in with
> interval qualifiers and typmods, LOCALTIME / LOCALTIMESTAMP /
> CURRENT_TIME precision, AT LOCAL / timezone() / AT TIME ZONE over time,
> timetz and intervals, and querytree(). Still open from this table:
> tsvector / tsquery ordering and the other tsquery operators,
> websearch_to_tsquery, ts_rank, ts_rank_cd, ts_headline, ts_rewrite and
> the binary send / receive of tsvector and tsquery.
>
> Wave 4 (`w4/text-json`) closes much of what the tables below list as
> not covered (back references, BREs, the regexp_* functions, english text
> search, SQL/JSON query functions, constructors, like_regex, keyvalue(),
> jsonb_path_query) and moves the engine to the C.UTF-8 ctype; see "Text and
> JSON (lane B11 wave 4, text-json)" in SQL_CONFORMANCE_TDD_STATUS.md.

Branch `b11/text` closes four smoke programs of the 118-program inventory
test-first: PG.FUNC.DISCOVERY, PG.TEXT.COLLATION, PG.PRED.REGEX and
PG.TEXT.SEARCH. On main 8ae0468 (96 passes) the unchanged driver reports
100; it still exits 1 (SqlConformanceIncomplete) and no other program
changed. A smoke pass is not family closure.

`contract-sql-text` (tests/test_sql_text.sig, 3341 assertions) covers each
program with values in PostgreSQL text output, type OIDs, typmods and
column names, NULLs, exact errors with an untouched result afterwards
(statement atomicity), work budgets and cancellation points for regular
expressions and text search, the wire text of the new types and replay of
change records into a replica compared with sameDatabase/sameCatalog.
Only the four oracle fixtures of `postgres18_oracle.json` are
native-verified. Every other expectation is pending native verification:
each was compared by hand with a local PostgreSQL 18.3 (Ubuntu build,
database created with `LOCALE 'C'`, UTF8), which is not a recorded oracle
run. That includes the 343-expression regular-expression battery and the
363-expression text-search battery (243 written cases and 120 generated
parser inputs) embedded in the contract.

## Scope

| Program | Implemented | Not covered |
|---|---|---|
| Discovery | `pg_typeof("any")` returning regtype (2206; not strict, argument evaluated; unknown 705, regclass/regtype for the OID casts); regtype values with oid's operators (binary coercible, so `pg_typeof(x) = 'integer'` is 22P02 as in PostgreSQL), pg_cast casts, regtypein/regtypeout; `pg_get_serial_sequence(table, column)` for SERIAL and identity columns (regclass text, exact column name, `public.<quote_identifier>`) | `::regtype` / `to_regtype` still return the older OID marker (oid 26); quote_identifier does not quote keywords; a sequence's own columns and index attributes are approximated |
| Collation | `expr COLLATE any_name` (precedence between unary minus and AT TIME ZONE; b_expr contexts stop before it); "default", "C", "POSIX", "ucs_basic" (all identical to this C database); explicit derivation per parse_collate.c with 42P21 for different explicit collations (CASE results, IN, COALESCE, LIKE, GREATEST, NULLIF, ANY arrays, operators); 42804 before 42704; `pg_catalog.` qualification; deparse `(x COLLATE "C")`; column `COLLATE "default"` | column collations other than "default" (0A000: the table definition cannot carry them); pg_c_utf8, unicode, pg_unicode_fast (0A000); implicit collations of derived-table columns (never 42P22); pg_collation catalog and `COLLATION FOR`; a user schema qualifier is 3F000 even when the schema exists |
| Regular expressions | ARE syntax of regcomp.c compiled to a bounded Pike VM (regex.sig): escapes, brackets, classes, collating elements, equivalence classes, groups, alternation, bounds, non-greedy forms, all constraints, lookahead/lookbehind, comments, directors, embedded options and ERE via `(?e)`; `~ ~* !~ !~*` on text/varchar/name and padded bpchar; `[NOT] SIMILAR TO ... [ESCAPE]` through PostgreSQL 18's similar_escape; `similar_to_escape()`; `regexp_like()` with parse_re_flags options | back references, BREs (`(?b)`, and regexp_like options `b` and `e`, which parse_re_flags turns into BREs) and lookarounds nested deeper than three (0A000); match positions, so substring/regexp_replace/regexp_match/regexp_matches/regexp_split_* and the other regexp_* functions; non-ASCII case folding and classes (C ctype only) |
| Full text search | tsvector (3614) and tsquery (3615) types with array types, their text I/O (tsvector_parser.c, tsquery.c) kept as canonical text; the default parser as a mechanical translation of wparser_def.c's state tables (every token type, verified on 400 generated inputs); the `simple` configuration (regconfig names as identifiers, `pg_catalog.` qualified); `to_tsvector`, `to_tsquery`, `plainto_tsquery`, `phraseto_tsquery` (pushval_morph, stop-word cleanup); `@@` both ways with TS_execute / TS_phrase_execute (phrase distances, NOT and OR inside phrases, prefix and weight matches) | Snowball configurations and dictionaries (0A000); the one-argument forms and `text @@ tsquery`, which use default_text_search_config = pg_catalog.english (0A000); two untyped operands of @@ resolve to the json-agg lane's jsonb @@ jsonpath here, where PostgreSQL picks text @@ text; tsvector/tsquery comparison, ordering and hashing operators (42883 here); binary send/receive (0A000); websearch_to_tsquery, ts_rank, ts_headline, setweight, strip, length, the tsvector/tsquery operators other than @@, json/jsonb to_tsvector; regconfig as a type (the configuration must be an untyped literal or parameter) |

## Collations (wave 6)

- **CREATE COLLATION** (F692): `provider = libc` with the reference
  cluster's locales ("C", "POSIX", "" and the C.UTF-8 family: language C,
  any territory and modifier, codeset UTF-8 / UTF8 in any case),
  `provider = builtin` with locale "C", `LC_COLLATE` / `LC_CTYPE`, `FROM
  existing` and the `from` option, `deterministic` (true only),
  `version`, IF NOT EXISTS (NOTICE 42710), schema-qualified names and the
  creating role as owner. DefineCollation's order of checks: 42601
  (options), 42P17 (provider, missing locale, ICU rules, FROM "default"),
  42809 (builtin locale), 0A000 (nondeterministic), 42710 (name), then
  22023 (a libc locale the reference cluster cannot load) and XX000 /
  01000 (a recorded version with no or another actual version).
  pg_collation shows collprovider, collencoding, collcollate, collctype,
  colllocale and collversion as native does (glibc 2.39 for libc
  locales other than C, POSIX and C.*; "1" for builtin), and
  information_schema.collations, collation_character_set_applicability
  and usage_privileges list user collations.
- **ALTER COLLATION** RENAME TO, OWNER TO, SET SCHEMA (42710 / 42501 /
  3F000 as native) and REFRESH VERSION (NOTICE "version has not changed"
  or "changing version from X to Y"; XX000 for "default"). **DROP
  COLLATION** [IF EXISTS] ... [CASCADE | RESTRICT]: built-ins are 2BP01;
  RESTRICT is 2BP01 while a column, view, materialized view, generated
  column, column default, CHECK constraint or index names the
  collation; CASCADE drops them (ALTER TABLE ... DROP COLUMN / DROP
  DEFAULT / DROP CONSTRAINT, DROP INDEX, DROP VIEW). DROP SCHEMA cascades
  to its collations, DROP ROLE refuses an owner (2BP01), COMMENT ON
  COLLATION is stored.
- **Durability**: a user collation is catalog object kind 111, logged by
  ops 70 / 71 (no new op or table format); replay validates its payload
  (provider, ctype and locale segments must be what CREATE COLLATION
  could store) and that no live column names a collation the record
  dropped.
- **COLLATE** takes user collations (search path, pg_catalog first) in
  expressions, column definitions, ALTER COLUMN TYPE, ADD COLUMN and index
  elements (`col COLLATE x`, `(expr) COLLATE x`, shown as pg_indexes
  does). `COLLATION FOR (expr)` and `pg_collation_for` return
  generate_collation_name (qualified when not visible; NULL without a
  collation; 42804 for a type without collations).
- **Derivation** follows parse_collate.c: columns, plan outputs
  (subqueries, CTEs, VALUES, set operations, views) and scalar subqueries
  are implicit; a non-default implicit collation beats "default"; two
  different non-default ones conflict. A conflict is 42P21 for ORDER BY /
  GROUP BY / DISTINCT / window / aggregate DISTINCT targets and for
  UNION / INTERSECT / EXCEPT (UNION ALL's column has none), and 42P22 when
  a comparison, LIKE / ILIKE, a regular expression, upper / lower /
  initcap / casefold, strpos, replace, starts_with, split_part, min / max,
  GREATEST / LEAST, NULLIF, IN, ANY or CASE x WHEN meets two non-NULL
  values. CREATE VIEW / CREATE TABLE AS store derived column collations
  (42P22 when none can be derived) and LIKE copies them.
- **Ctype**: "C", "POSIX", ucs_basic and builtin "C" collations (and libc
  ones with lc_ctype C / POSIX) map case and classify characters
  ASCII-only, as PostgreSQL's C ctype: upper, lower, initcap, casefold,
  ILIKE, `~*` and the regexp_* functions' `i` flag, regular-expression
  classes, `\w` / `\s`, word boundaries and back references. The database
  default and the C.UTF-8 family keep glibc's C.UTF-8 tables.

Not covered: ICU (provider = icu, the "unicode" collation and the 853
imported ICU locales) and the builtin provider's C.UTF-8 /
PG_UNICODE_FAST locales (pg_c_utf8, pg_unicode_fast) are 0A000 — their
case mapping and classes differ from glibc's and are not reproduced;
nondeterministic collations need ICU (0A000 natively too for libc and
builtin). Renaming or changing the owner of a built-in collation (a
superuser may in PostgreSQL) is 0A000. regcollation,
pg_collation_actual_version and pg_collation_is_visible are not
provided. GROUP BY / DISTINCT keys of a derived column whose inputs'
collations conflicted are 42P22 at once (PostgreSQL raises it at the
first hashed row, so an empty input differs). A CASCADE that would drop a
table's last column is 0A000 (zero-column tables are not supported). Index
COLLATE elements are expression elements: they are not used by plain
column probes, and UNIQUE ones are 0A000. Stored view, default, CHECK and
index texts name collations by name: after ALTER COLLATION RENAME / SET
SCHEMA they no longer resolve (42704 when used), while PostgreSQL keeps
OIDs; DROP COLLATION still finds such views through their stored column
collations. Domain collations are the domains lane's.

## Errors (SQLSTATE)

New: 42P21 CollationMismatch, 2201B InvalidRegularExpression, 2200C
InvalidEscapeCharacterUse. Also used: 42804 (COLLATE on a non-collatable
type, column collation type), 42704 (collation, text search configuration,
regtype input), 3F000 (collation schema), 0A000 (see Scope), 22P02,
22003, 22012, 22023 (regexp options, tsquery phrase distance above
16384), 22025 (SIMILAR TO escape), 42601 (tsvector/tsquery syntax), 42883,
42P01, 42703, 54000 (ProgramLimitExceeded for a regular-expression program
beyond Config.regex_states, the position arena of a phrase match, text
capacity), 54001 (nesting beyond Config.expr_depth), 57014.

## Limits and storage

Nothing allocates. A regular expression compiles into at most
Config.regex_states (new, default 512) instructions; bracket sets and
their non-ASCII ranges are sized from it. Matching keeps two thread lists
and a closure stack per simulation on the caller's stack and spends one
ExecutionControl checkpoint per text position, also inside lookarounds.
Text-search values live in the cell's Text (Config.text_bytes); parsing
and matching use caller-stack tables sized from text_bytes and nest at
most Config.expr_depth deep.

Change records: value tags 28 (tsvector) and 29 (tsquery) carry len u32 +
the canonical output text and are re-read on replay (anything that does not
re-read to itself is InvalidChangeRecord); tag 30 carries a regtype OID
(u32). Tag 31 and change-log ops 40-44 stay unused. No table-definition
format change. The built-in pg_type view grows from 80 to 86 rows
(regtype, tsvector, tsquery and their array types).
