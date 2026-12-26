# Temporary relations and DML gaps (B11 wave 5, temp)

Branch `w5/temp`. Every behaviour below was checked against native
PostgreSQL 18.7, statement by statement, in several concurrent sessions:
values, NULLs, SQLSTATEs, NOTICE / WARNING levels and row order where the
statement orders. `contract-sql-temp` (tests/test_sql_temp.sig) runs the
recorded scenarios over store connections through the PostgreSQL wire,
then checks durability against the engine itself: every committed record
replays into a replica that must answer like the primary for the permanent
relations, no record or checkpoint image names a temporary object, work on
temporary objects alone publishes nothing, and a transaction mixing
permanent and temporary writes publishes, byte for byte, the record a twin
store publishes for its permanent statements alone.

## Temporary relations (F531)

Integration correction, 28 November 2026: a namespace's first creation is
transactional. Parse/describe may reserve a private slot but does not create a
visible namespace (`pg_my_temp_schema()` remains 0). Execution attaches the
claim to the transaction epoch and write watermark. Aborting its statement or
rolling back to a preceding savepoint removes it; a savepoint after creation
preserves it. Successful commit makes the namespace visible to other sessions
after durable publication, and a later rollback does not remove it. A failed
durability hook undoes the claim with the transaction. Copies discard provisional
namespaces. The catalog, regnamespace and information_schema paths use the same
snapshot visibility rule; binding can still use a session's private reservation.

| Area | Behaviour |
|---|---|
| Creation | `CREATE [LOCAL \| GLOBAL] {TEMP \| TEMPORARY} TABLE` (column lists, `AS` query, `PARTITION OF`, `INHERITS`, SERIAL / identity), `CREATE [OR REPLACE] TEMP VIEW`, `CREATE TEMP SEQUENCE`. GLOBAL raises PostgreSQL's WARNING 01000 and behaves as LOCAL. `CREATE TABLE pg_temp.x` and an unqualified CREATE while `pg_temp` leads search_path make temporary relations too. TEMP with another schema named is 42P16, another session's `pg_temp_N` 42P16, a missing schema 3F000. |
| Schema | `CREATE SCHEMA` with a `pg_` name (pg_temp, pg_temp_N, pg_toast...) is 42939 before IF NOT EXISTS, as PostgreSQL's reserved-name check. The session's `pg_temp_N` is claimed at its first temporary relation (`Config.temp_sessions` at once, then 54000) and keeps its OID for later sessions, as PostgreSQL keeps the namespace row. It holds `Config.temp_relations` tables, views and sequences (54000 beyond). |
| Name resolution | Unqualified relation names search the temporary schema first, or where search_path lists `pg_temp`; so do type names, which find its relations' row types (records lane: casts, column types, regtype input and output, pg_typeof); routines, operators and collations never search it. `pg_temp.x` names the session's own; another session's `pg_temp_N.x` is 0A000 for reads and writes and 42P16 for creation; before the session has a temporary schema `pg_temp.x` is 42P01. regclass input, pg_table_is_visible and regclass output follow the same path. |
| Views | A view reading a temporary relation (directly or through another view) becomes temporary with PostgreSQL's NOTICE `view "v" will be a temporary view`; named in another schema it is 42P16, a materialized view over one is 0A000. A temporary view's stored text resolves its unqualified names in the temporary schema first, then public. |
| ON COMMIT | `PRESERVE ROWS` (default), `DELETE ROWS` and `DROP`, on temporary tables only (42P16 otherwise, also for PRESERVE ROWS), also before `AS`. The actions run as a last statement of the committing transaction, after deferred triggers and deferred constraint checks as in PostgreSQL (store COMMIT, implicit commits, a COMMIT inside a top-level CALL / DO through the store's statement transaction hook, and the database's autocommit calls): DELETE ROWS empties the tables when the transaction touched a temporary relation, after checking that no table outside that set references one (0A000 "unsupported ON COMMIT and foreign key combination", failing the commit as PostgreSQL does); DROP drops the table and its dependents (views, owned sequences). |
| Persistence rules | Foreign keys reference tables of the same persistence (42P16 in both directions, CREATE and ALTER TABLE ADD FOREIGN KEY). A permanent table cannot inherit from, or be a partition of, a temporary one; a temporary partition of a permanent table is 42809; a temporary child of a permanent INHERITS parent is allowed. CREATE TABLE AS / LIKE over temporary tables make ordinary tables. |
| Privileges | Creating in the session's own temporary schema needs TEMPORARY on the database (wave-6 `database_acl`, PUBLIC's by default) and no CREATE on a schema: a role without CREATE on public creates temporary tables (TEMP or `pg_temp.x`) and owns them; their owner rows, grants (table, column and sequence ACLs) and policies are never durable. Without TEMPORARY (superusers excepted) the claim of the schema is 42501 (PostgreSQL's InitTempTableNamespace), and so is every later CREATE there once the session has one (its pg_namespace_aclmask); existing temporary tables stay readable and writable. |
| READ ONLY | INSERT / UPDATE / DELETE / MERGE of a temporary table and nextval / setval of a temporary sequence run in READ ONLY transactions; DDL (CREATE TEMP, TRUNCATE, DROP) stays 25006. |
| PREPARE TRANSACTION | 0A000 ("cannot PREPARE a transaction that has operated on temporary objects") once the transaction read or wrote a temporary relation (a lock or write on one), checked before the prepared-transaction limit as PostgreSQL does; the transaction rolls back. |
| Session end | Store `Connection.disconnect()` (RAMSQL's connection close) drops every relation of the session's schema in a transaction of its own, with no record, and frees the schema slot. With no transaction slot free the schema stays orphaned: no session resolves into it, and the next claim of a temporary schema empties it first. A database copy (`copyFrom`) orphans the schemas it copies the same way. |
| Catalog | `pg_class.relpersistence` `t` for temporary tables, views, sequences and indexes; `pg_namespace` lists claimed `pg_temp_N` schemas (owner the bootstrap superuser, no ACL); `information_schema.tables.table_type` is `LOCAL TEMPORARY` for the session's own relations (information_schema_rows.sig), every information_schema view hides other sessions' temporary relations (`NOT pg_is_other_temp_schema`), and `schemata` lists the session's own `pg_temp_N` (every claimed one for superusers). `pg_my_temp_schema()` (0 before the session has one) and `pg_is_other_temp_schema(oid)` (STRICT). |
| Detached reads | A session holding a temporary schema reads on the serialized path (`detachedReadEligible` is false), so names resolve into its schema. |
| Row types | Every temporary table and view has its row type (records lane: OIDs derived from the relation's, never logged) in pg_temp_N: `t` whole-row values, `ROW(...)::t`, `'(...)'::t`, `pg_temp.t`, `t[]`, and columns of temporary tables of those types. The session end drops tables whose row type another one stores after that one (dropTable keeps a used row type). |
| Collations | `CREATE COLLATION pg_temp.x` claims the session's schema like a temporary relation and makes a collation there (kind 111, never durable: no op 70 / 71 record, no checkpoint entry, comments on it too). Temporary tables use permanent and temporary user collations (`COLLATE ucoll`, `COLLATE pg_temp.x`) and publish nothing. A temporary collation is reached only qualified: unqualified COLLATE / ALTER / DROP never search the temporary schema, even with `pg_temp` on search_path (42704), and another session's `pg_temp.x` is 3F000 before it has a schema, 42704 after. DROP COLLATION of one a temporary column uses is 2BP01, CASCADE drops the column; ALTER COLLATION ... SET SCHEMA into or out of a temporary schema is 0A000 (the same schema is a no-op); PREPARE TRANSACTION after creating one is 0A000. The session end drops its collations and their comments with its relations. |

## Never durable

Temporary relations live in the same table and sequence slots and the same
MVCC catalog rows as permanent ones; what makes them private is name
resolution, and what keeps them off disk and off replicas is one filter:

- `encodeWrites` skips every write-set entry of a temporary object: row
  inserts, updates and deletes, CREATE / DROP / ALTER TABLE (indexes are
  part of the definition, B+tree ones included; their nodes go with the
  table; ALTER COLUMN TYPE's op 105 and DROP COLUMN ... CASCADE too),
  TRUNCATE, sequences (definition, ALTER and
  log-ahead values: nextval / setval of a temporary sequence never mark it
  dirty), triggers (row, statement, transition-table and constraint
  triggers: ops 62, 120 and 63) and rules of temporary tables, and catalog objects that
  name them (owners, grants, policies, statistics, comments on the
  relation, its columns, constraints, triggers, rules and policies), and
  collations of a temporary schema with their comments (kind 111).
  Temporary row types are derived from the relation's OID and never
  logged on their own.
- `readOnly(slot)` is true when every write is temporary, so the store
  publishes such a transaction without calling the commit hook; the
  database's autocommit conveniences skip their sink the same way.
- Checkpoint images (`BaseSnapshot.write`) leave out temporary tables,
  sequences, triggers, rules and catalog objects, and catalog counters list
  durable tables only (`change_log.encodeDurableCounters`). A bank a
  temporary table holds counts as vacant for the image's first-fit check.
- Temporary tables take the last free table bank (ALTER copies too), so
  permanent tables keep the first-fit banks replay gives them.
- Prepared-transaction payloads are never written (0A000 above).

No change-log op, value tag or definition format was added: ops 116-119
stay unused. Temporary objects take OIDs from the shared counter; a
replica never learns them, and replay accepts any unused OID above the
counter, so later permanent OIDs replay unchanged.

## DML gaps

| Area | Behaviour |
|---|---|
| RETURNING subqueries | Scalar, EXISTS and IN subqueries in INSERT / UPDATE / DELETE RETURNING (also through inheritance and partition roots) run in the statement's subquery runner under the statement snapshot: the rows the statement wrote are invisible to them (an INSERT's `(SELECT max(n) FROM t)` excludes its own rows, an UPDATE's subquery reads the old values), correlated ones per returned row. 21000 rolls the statement back. |
| Row IN subqueries | `(a, b) [NOT] IN (SELECT x, y ...)`, `ROW(...) IN`, `= ANY` and `<> ALL`: each field compares with its own output column, typed like a one-column IN (literal coercion, implicit comparison types, 22P02 for bad literals); a row with an unequal field does not match, one with only equal and NULL comparisons is unknown; TRUE on a match, else NULL when any row was unknown, else FALSE (NOT IN / <> ALL negate). A width mismatch is 42601. |
| Three-part names | `schema.table.column` (and `catalog.schema.table.column`) matches an unaliased FROM item that is a table, view or system view of that schema (PostgreSQL's scanNameSpaceForRelid): another schema, an alias or a CTE / derived table is 42P01; a missing column of a matching relation 42703. Two same-named tables of different schemas are told apart. |

## Errors

Used: 42P16 InvalidTableDefinition, 42809 WrongObjectType, 0A000
UnsupportedStatement, 42P01 TableNotFound, 3F000 UndefinedSchema, 25006
ReadOnlyTransaction, 54000 SessionCapacity, 55000 (PREPARE without
prepared transactions), 42601 Syntax, 21000, 22P02, 42703, 42501
InsufficientPrivilege (no TEMPORARY), 42704 and 2BP01 (collations). The
NOTICE (00000, `view "v" will be a temporary view`) and the parse-time
WARNING (01000, `GLOBAL is deprecated in temporary table creation`) go
through the messages lane's notice queue (`notice(...).send()`) with
PostgreSQL's text. The session-end cleanup and ON COMMIT DROP are quiet
(no `drop cascades to` lines), as PostgreSQL's PERFORM_DELETION_QUIETLY.

## Capacities (Config)

`temp_relations` 8: tables, views and sequences of one session's
temporary schema. `temp_sessions` 8: sessions holding a temporary schema
at once. Both are SessionCapacity (54000) beyond; temporary relations also
count against `tables` and `sequences`.

## Not done / deviations

- Another session's temporary relation: PostgreSQL lets a superuser DROP
  (and LOCK, and name through regclass) it; here every access through
  `pg_temp_N` is 0A000 (creation 42P16).
- Functions in `pg_temp` (`CREATE FUNCTION pg_temp.f`) are 3F000 here;
  PostgreSQL creates temporary functions. Routine argument and result
  types and composite type fields do not search the temporary schema for
  unqualified names (42704 where PostgreSQL finds a temporary row type).
- Permanent definitions of a temporary row type (records lane): a
  permanent table or view column of it or of its array, a composite type
  field or a cast. PostgreSQL creates them and the session end drops them
  (cascade); here the transaction fails at COMMIT / PREPARE TRANSACTION
  with 0A000 (the replica could not replay them), as for temporary
  collations. A routine whose argument or result names one is created as
  in PostgreSQL and is temporary itself (never durable; dropped with the
  table or at the session end). So is a domain or range type over a
  temporary table's row type or its array (round 23).
- Domains and types in `pg_temp` (round 21) are private to the session, never
  durable and dropped at its end; `pg_temp.d(x)` is a cast. A permanent object
  using one fails at COMMIT (0A000), and so does PREPARE TRANSACTION.
- A permanent table's `DEFAULT nextval('temp_seq')` keeps its default when
  the session ends (PostgreSQL's cascade drops it).
- A role that is not a superuser still cannot create views or sequences,
  temporary ones included (the engine's ownership model for them predates
  this lane; PostgreSQL allows both in pg_temp).
- `ALTER ... SET SCHEMA` is not parsed for relations; whoever adds it
  must reject moves into or out of temporary schemas (0A000), as ALTER
  COLLATION ... SET SCHEMA does.
- A permanent table column or view column of a temporary collation
  (`CREATE TABLE p (s text COLLATE pg_temp.c)`, `CREATE VIEW v AS SELECT
  'x' COLLATE pg_temp.c`): PostgreSQL creates it and the session end drops
  the column or view (cascade). Here the transaction fails at COMMIT /
  PREPARE TRANSACTION with 0A000, so no durable definition names a
  temporary collation. A temporary collation named only inside a permanent
  object's expression text (a default, CHECK, index expression or a view's
  WHERE) is not detected: the text stays, and after the session end it no
  longer resolves (42704) where PostgreSQL would have dropped the object.
- Domains, enums and composite types in `pg_temp` (`CREATE DOMAIN
  pg_temp.d`) are 0A000; PostgreSQL creates temporary types.
- `pg_toast_temp_N` schemas are not listed.
- `(a, b) < ANY (SELECT ...)` and the other ordering operators with row
  subqueries stay 0A000; MySQL-dialect temporary tables with
  AUTO_INCREMENT stay 0A000.
- A permanent CREATE TABLE still waits for another session's uncommitted
  CREATE of the same name in any schema, including temporary ones (the
  catalog's creator check is name-wide); a temporary CREATE never waits.
