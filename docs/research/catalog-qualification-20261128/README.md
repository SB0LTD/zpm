# Native catalog observations, 28 November 2026

`native-observations.json` contains actual observations from isolated native
PostgreSQL 18.3 Windows processes, including server version and executable SHA256.
These are local reference values, not hosted PG16/18 qualification results.

The temporary-namespace probe uses libpq extended Parse through psycopg's
`connection.pgconn.prepare(name, sql)` on `CREATE TEMP TABLE`, then reads
`pg_my_temp_schema()` and `pg_namespace`. Parse succeeds without creating a
visible namespace. Executing CREATE inside BEGIN gives a nonzero namespace OID;
ROLLBACK restores zero and removes the namespace row. The existing wire
contracts additionally retain commit/savepoint and cross-session expectations.

The SERIAL probe creates
`public.serial_catalog(id serial, ordinal bigserial)` and reads
`pg_get_expr(adbin, adrelid, false)` in attribute order. The default search path
prints unqualified sequence names. `SET search_path TO ''` requires `public.`;
enabling `quote_all_identifiers` also quotes identifiers inside the regclass
literal and the function/type names. The pure-Sig contracts assert these exact
values, including information_schema.column_default.

Failures motivating this work remain visible in RamSQL CI 46180094755 (strict
inventory) and 46180094650 (PG16/18 durable stock archive lanes). Fresh CI must
prove the fixes; these observations are not a substitute for complete stock
dump/restore round trips, durability recovery or performance comparisons.
