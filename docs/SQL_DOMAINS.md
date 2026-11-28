# Domains, enums and arrays of them (B11 wave 6, domains lane)

User-defined scalar types are real column types. Every behaviour below was
checked against native PostgreSQL 18.7; `contract-sql-domains`
(`tests/test_sql_domains.sig`) records it and replays every committed
record on a replica.

## Domains

- **CREATE DOMAIN** takes any base type with its typmod (`VARCHAR(n)`,
  `NUMERIC(p,s)`, `TIMESTAMP(p)`, arrays), an enum or composite type, an
  array of a domain or enum, or another domain; `COLLATE`, `DEFAULT`,
  `NOT NULL` / `NULL` and named or unnamed `CHECK` constraints over
  `VALUE`. A domain over a domain copies its base's DEFAULT at creation.
  Generated constraint names follow ChooseConstraintName: `<domain>_check`,
  `<domain>_check1`, ... avoiding every constraint name of the schema, and
  `<domain>_not_null`. Errors: NOT NULL twice 42P17, NULL with NOT NULL
  42601, a non-boolean CHECK 42804, a subquery 0A000, an aggregate 42803,
  a column 42703, two DEFAULTs 42601, a duplicate constraint name 42710,
  `NO INHERIT` 42P17, COLLATE on a non-collatable base 42804, a pseudo-type
  base 42804, UNIQUE / PRIMARY KEY 42601, USAGE on the base type 42501.
- **CoerceToDomain** runs wherever a value becomes a domain value: casts,
  INSERT, UPDATE, ON CONFLICT, COPY FROM, ALTER TABLE ADD COLUMN and ALTER
  COLUMN TYPE rewrites, and domain defaults. NOT NULL anywhere in the
  domain chain is checked first (23502), then every domain's CHECK
  constraints from the base-most domain out, each domain's in name order
  (23514). A domain array checks each element. A column without its own
  DEFAULT takes its domain's; ADD COLUMN fills existing rows with it and a
  NOT NULL domain without one refuses a table with rows (23502).
- **Columns**: CREATE TABLE, ADD COLUMN and ALTER COLUMN TYPE take domains
  and `domain[]`; the column keeps the domain's value type and typmod and
  the domain (or its array type) in definition format 8's domain OID.
  `pg_typeof` names the domain; RowDescription reports the base type and
  typmod (a domain array: its own array type). Operators are the base
  type's.
- **ALTER DOMAIN**: SET / DROP DEFAULT, SET / DROP NOT NULL, ADD
  [CONSTRAINT name] CHECK (...) | NOT NULL [NOT VALID], DROP CONSTRAINT
  [IF EXISTS], VALIDATE CONSTRAINT, RENAME CONSTRAINT, RENAME TO (the array
  type follows), OWNER TO and SET SCHEMA. Adding a constraint, SET NOT NULL
  and VALIDATE check every stored value of the domain (columns of it and of
  domains over it; 23514 / 23502); a domain an array column uses is never
  validated (0A000, "cannot alter type ... because column ... uses it").
- **DROP DOMAIN / DROP TYPE**: RESTRICT refuses a type a column, another
  domain or a routine uses (2BP01); CASCADE drops the dependent domains
  and columns (`ALTER TABLE ... DROP COLUMN ... CASCADE` as commands of the
  statement), also for enums and composite types and under DROP SCHEMA
  CASCADE. DROP OWNED drops the roles' domains and enums the same way;
  without CASCADE another role's column of one, or domain over one, is
  2BP01. REASSIGN OWNED moves a domain with its array type.
- **Catalogs**: pg_type (typbasetype, typtypmod, typnotnull, typcategory,
  typlen, typcollation, typdefault), pg_constraint (contypid, contype `c` /
  `n`, convalidated), pg_attribute (atttypid the domain, atttypmod -1),
  information_schema columns (domain_*, udt of the base; a domain over a
  domain is USER-DEFINED), domains, domain_constraints, check_constraints,
  column_domain_usage, domain_udt_usage and column_udt_usage.
- **USAGE**: a domain or enum column (an array column: its element type)
  needs USAGE on its type (42501); casts need none, as in PostgreSQL.
- **Collations** (with the wave-6 collations lane): COLLATE names a
  built-in or user collation (42704 for none, 42804 on a non-collatable
  base, two clauses 42601); "default" is the base type's. A domain over a
  domain keeps its base's collation. A domain column's collation is the
  domain's unless its own COLLATE names another, and it takes part in
  derivation as the column's (implicit). A cast to a domain with a
  non-default collation gives that collation (implicit) unless the input's
  is explicit, as parse_collate.c. DROP COLLATION finds domains whose
  collation or DEFAULT names it (CASCADE: DROP DOMAIN ... CASCADE) and
  domain CHECK constraints naming it (CASCADE: the constraint alone);
  RESTRICT is 2BP01. Replay checks a domain's user collation is live.

- **Messages** (with the wave-6 messages lane): `value for domain d
  violates check constraint "c"` (23514; the domain being coerced to,
  format_type_be's spelling, with the schema, datatype and constraint
  fields; a base domain's constraint names the outer domain) and `domain
  d does not allow null values` (23502, schema and datatype). A domain's
  NOT NULL holds as the value is coerced, before the row's NOT NULL pass,
  as native. ALTER DOMAIN validation: `column "c" of table "t" contains
  values that violate the new constraint` / `contains null values` with
  the table and column fields. DROP DOMAIN / TYPE without CASCADE is
  `cannot drop type d because other objects depend on it` with every
  dependent in DETAIL and the HINT; CASCADE sends `drop cascades to ...`
  (one line, or the count with the lines in DETAIL). Dependents follow
  findDependentObjects' order: creation order, the array type's columns
  first, a domain's own dependents before it.

## Enums

- Enum values are a value type (`enum_value`, typmod the enum type's OID)
  carrying the label's immutable sort key, so ORDER BY, comparisons,
  min / max, DISTINCT, GROUP BY, greatest / least and btree indexes follow
  the enum's sort order. Labels come from the catalog: results report the
  label and the enum type (an enum array: its array type) on the wire.
- Casts: text and other strings to an enum read a label (22P02 for none);
  an enum to text is an assignment cast; between different enum types
  42846; comparing different enum types 42883; a text value assigned to an
  enum column 42804.
- **ALTER TYPE ... ADD VALUE [IF NOT EXISTS] [BEFORE | AFTER]** and
  **RENAME VALUE** write enum layout version 2 (explicit label OIDs, sort
  keys and enumsortorder). enumsortorder follows AddEnumLabel (float4
  midpoints, RenumberEnumType); a label this transaction added to a type
  created before it is 55P04; a duplicate label 42710 (IF NOT EXISTS: a
  no-op); an unknown neighbour or RENAME source 22023. A sort key is a
  64-bit number; inserting more than about 31 labels in a row between the
  same two neighbours exhausts it (54000).
- ALTER TYPE RENAME TO, OWNER TO (the type's grants follow) and SET
  SCHEMA work for enums and domains; one ALTER TYPE statement serves
  composite types too (records lane's attribute forms). Attribute actions
  on an enum or domain are 42P01 (PostgreSQL looks for a relation); ADD /
  RENAME VALUE on a composite type or a domain is 42809.
- Domains over enums and arrays of enums and domains (S092).

## Durability

- Domain payload version 2 in catalog_objects (base type OID and typmod,
  value type and typmod, NOT NULL, collation; the DEFAULT text after the
  array name). Version 1 domains still replay and become version 2 (their
  NOT NULL and CHECK as constraint objects) on their first ALTER DOMAIN.
- Catalog object kind 106 `domain_constraint` (oid, domain, name, flags
  NOT NULL / NOT VALID, CHECK text).
- Enum layout version 2 (after ADD / RENAME VALUE).
- Value tag 47: an enum value (type OID u32, sort key u64).
- Table definition format 9: enum and enum-array columns (type codes
  anyenum and an enum-array code, typmod the enum OID). Older definitions
  are byte-identical.
- Replay checks that domain and enum columns name live types at the end of
  each record, and that domains name live base types.

## Open

- Routine arguments and results and PL/pgSQL variables of domain or enum
  type stay 0A000 (routine signatures map user OIDs to composite types);
  S211's probe stops there (`RETURNS money2`).
- A domain over a table's row type is 42704 (domains name catalog types).
- `information_schema.check_constraints.check_clause` shows the CHECK text
  as written (as for table CHECKs), not PostgreSQL's deparsed form with
  casts.
- DROP ... CASCADE that would drop a table's last column is 0A000: table
  definitions have at least one column.
- RowDescription of a domain over a domain array reports the element's
  array type, not the base domain's array type.
- CREATE TABLE AS and views keep a domain column's base type, not the
  domain.
