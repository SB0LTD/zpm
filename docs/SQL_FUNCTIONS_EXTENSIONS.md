# Built-ins, extensions and index kinds (B12 wave 7, functions lane)

This lane closes the production-readiness findings U-07, U-08, U-10, U-11
and U-13, most of U-30 and U-37. Every behaviour below is checked against
native PostgreSQL 18.7 by `contract-sql-functions`
(`tests/test_sql_functions.sig`; the wire codecs by `contract-sql-text`).

## Built-in functions (U-08)

`src/core/sql/functions_builtin.sig` adds:

- `md5(text | bytea)`, `sha224` / `sha256` / `sha384` / `sha512(bytea)`;
- `encode(bytea, text)` / `decode(text, text)` for `hex`, `base64` (a line
  feed after every 76 output characters, as PostgreSQL) and `escape`;
- `format(text [, VARIADIC "any"])`: `%s`, `%I`, `%L`, `%%`, argument
  positions (`%2$s`), widths (`%5s`, `%-5s`, `%*s`, `%*2$s`) and
  PostgreSQL's messages for every malformed specifier;
- `make_interval` (positional and named notation), `num_nulls`,
  `num_nonnulls`, `quote_nullable`, `array_to_json` (and its pretty form),
  `json_typeof`, `json_array_length`, `json[b]_extract_path[_text]`
  (VARIADIC arrays too);
- `random()`, `random(min, max)` over int4, int8 and numeric,
  `random_normal()` and `setseed()`: PostgreSQL's pg_prng (xoroshiro128**
  seeded through splitmix64, `pg_prng.sig`), per session, so a session that
  calls `setseed(x)` draws the same sequence native PostgreSQL does;
- `gen_random_uuid()` / `uuidv4()`, `uuidv7([interval])` (12-bit
  sub-millisecond fraction, monotonic per session),
  `uuid_extract_version`, `uuid_extract_timestamp`;
- `pg_sleep`, `pg_sleep_for`, `pg_sleep_until`;
- `txid_current[_if_assigned]`, `pg_current_xact_id[_if_assigned]`.

A call binds to one of three function families (`builtin_immutable`,
`builtin_stable`, `builtin_volatile`), PostgreSQL's `provolatile`, so
constant folding, generated columns and index expressions accept exactly
the immutable ones. `pg_proc` lists them with their native OIDs.

Limits and differences:

- Strong randomness (`gen_random_uuid`, `uuidv7`, pgcrypto's random
  functions, `random()`'s first seed) comes from the `Store.entropy` hook
  (the operating system's CSPRNG; RAMSQL wires the `entropy` package).
  Without it those functions raise XX000 "could not generate random
  values", as PostgreSQL does without a strong source.
- `pg_sleep` sleeps through the optional `Store.sleep` hook in steps of at
  most 10 ms, polling for cancellation and `statement_timeout`; without the
  hook it waits on the wall clock. The engine executes one statement at a
  time, so a sleeping statement holds other writers back.
- `txid_current()` reports the transaction's engine epoch (plus 2): unique
  and increasing within one server run, but the counter restarts with the
  process, so ids are not comparable across restarts.

## JSON set-returning functions (U-13)

`src/core/sql/json_sets.sig`: `json[b]_array_elements[_text]`,
`json[b]_each[_text]`, `json[b]_object_keys`, `json[b]_to_record[set]`
(with a column definition list, `AS x(a int, b text)`),
`json[b]_populate_record[set]` (a composite or table row type) and
`string_to_table`. They work in FROM (implicitly LATERAL, `WITH
ORDINALITY`, column aliases) and, the set-returning ones, in a select list
(ProjectSet; key/value pairs are anonymous records). Values convert through
the column type's input function; JSON arrays fill array columns.
`json[b]_populate_record` in a select list (a composite result outside
FROM) is 0A000.

## Unique partial and expression indexes (U-10)

A unique partial index compiles its predicate into the index's key program
(`index_key.sig`: column references, constants, casts, comparisons, IS
[NOT] NULL, NOT, AND, OR); every write evaluates it for the new row and for
each candidate with an equal key (`storage.partialUniqueCheck`). `ON
CONFLICT (cols) WHERE predicate` infers a partial unique index the WHERE
implies. Key programs also cover `btrim` / `ltrim` / `rtrim`, `md5(text)`
and `jsonb ->> / ->`. An expression or predicate outside the key-program
subset still makes CREATE UNIQUE INDEX 0A000 (a non-unique index accepts
it and does not order by it).

## Operator classes and access methods (U-07)

Index elements take an operator class: `text_pattern_ops`,
`varchar_pattern_ops`, `bpchar_pattern_ops` (btree, and hash), the default
class names, `jsonb_path_ops` (gin), and pg_trgm's `gin_trgm_ops` /
`gist_trgm_ops` once the extension is installed. Text orders by code
point here, which is the C ordering the pattern classes define, so a
pattern-ops btree index is an ordinary btree index.

`USING gin`, `gist`, `brin` and `spgist` are accepted with PostgreSQL's
operator-class resolution and restrictions (no UNIQUE, no ASC/DESC, no
INCLUDE, spgist single-column) and its messages. **These indexes are
catalog-only**: they hold no entries and the planner never uses them, so
queries over them scan (results stay exact). `pg_am`, `pg_class.relam`,
`pg_index.indclass` and `pg_get_indexdef` report them as they are. They
count against the table's index capacity (Config.table_indexes).

The change log keeps the access method in bits 4-6 of an index's flags and
the operator classes as one byte per key element after the options (flag
8); definitions without them keep their earlier bytes.

## Extensions (U-11)

`CREATE EXTENSION [IF NOT EXISTS] name [WITH] [SCHEMA s] [VERSION v]
[CASCADE]` and `DROP EXTENSION [IF EXISTS] name [, ...] [CASCADE |
RESTRICT]` install and remove the built-in extensions
(`src/core/sql/extensions.sig`; catalog-object kind 107, logged with the
catalog-object change records). An extension's functions resolve only
while it is installed, in its schema; `pg_extension`,
`pg_available_extensions` and `pg_proc` list them.

- **pgcrypto 1.4** (`ext_pgcrypto.sig`): `digest`, `hmac` (md5, sha1,
  sha224, sha256, sha384, sha512), `gen_random_bytes`, `gen_random_uuid`,
  `crypt` / `gen_salt` for Blowfish (`$2a$`, `$2x$`) and MD5 (`$1$`). Not
  provided (0A000): DES / extended-DES crypt salts, the PGP functions,
  `armor` / `dearmor`, `encrypt` / `decrypt[_iv]`, `fips_mode`.
- **uuid-ossp 1.1** (`ext_uuid_ossp.sig`): every function. Version-1
  UUIDs use a random node with the multicast bit set (no hardware address
  is read).
- **pg_trgm 1.6** (`ext_pg_trgm.sig`): `show_trgm`, `similarity`,
  `show_limit`, `set_limit`, `text % text` (pg_trgm.similarity_threshold)
  and `text <-> text`; `gin_trgm_ops` / `gist_trgm_ops` index definitions
  (catalog-only, see above). Not provided (0A000): `word_similarity`,
  `strict_word_similarity` and their operators.
- **citext** and **hstore** are refused with PostgreSQL's error for an
  extension that is not installed (0A000 "extension ... is not
  available"): their types are not built in.

DROP EXTENSION refuses (2BP01, PostgreSQL's message and DETAIL) when a
stored default, generation expression, index expression or predicate,
view or pg_trgm operator class uses the extension. `CASCADE` over such
dependents is 0A000: they are not dropped.

## Full-text ranking, web search and ordering (U-30)

- `ts_rank` and `ts_rank_cd` (`text_search_rank.sig`, after tsrank.c):
  every signature (`[float4[],] tsvector, tsquery [, int4]`; three untyped
  arguments are ambiguous, 42725), the normalization bits 1, 2, 4
  (`ts_rank_cd` only), 8, 16 and 32, and the weight array checks (2202E
  one-dimensional and at least four, 22004 no NULLs, 22023 at most 1; a
  negative weight takes the default). Arithmetic mixes float and double
  as the C code does, so the `real` results print as native ones.
  `ts_rank_cd` keeps at most 512 query-term positions of a document
  (54000 beyond).
- `websearch_to_tsquery([config,] text)`: quoted phrases, `or`, `-`,
  implicit AND, other operator characters ignored, as
  gettoken_query_websearch. Like `to_tsquery`, the configuration is an
  untyped literal (there is no `regconfig` type), so `pg_proc` lists only
  the one-argument form.
- `=`, `<>`, `<`, `<=`, `>`, `>=`, ORDER BY, GROUP BY and DISTINCT over
  `tsvector` and over `tsquery` order as `tsvector_cmp` and `tsquery_cmp`
  do (stored size first, then structure; tsquery operands by their legacy
  CRC; tsquery equality ignores operand weights and prefix marks).

Not provided: `ts_headline` and `ts_rewrite` (42883, as before), and the
NOTICE PostgreSQL raises for a query without lexemes.

## Binary tsvector and tsquery I/O (U-37)

`pg_types` sends and receives both types in PostgreSQL's binary formats
(tsvectorsend / tsvectorrecv, tsquerysend / tsqueryrecv), so binary
results, binary bind parameters and binary COPY work. Receive checks
follow PostgreSQL (lexeme length, position count and order, weight bits,
operator numbers, a well-formed tree: XX000; a short message: 08P01).
Differences: an empty lexeme or operand, position 0 and a phrase distance
outside 0..16384 have no text form here (22P03), and a lexeme sent twice
is merged. `DECLARE ... BINARY CURSOR` is still 0A000.
