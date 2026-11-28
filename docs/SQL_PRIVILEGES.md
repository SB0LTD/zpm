# SQL privileges (conformance lane B11, wave 5)

Branch `w5/privileges` replaces wave 3's "one aclitem per table and grantee,
granted by the owner" with PostgreSQL's privilege model and closes the open
privilege features of the scoreboard: E081-05..08 (column UPDATE,
REFERENCES at table and column level, WITH GRANT OPTION), E081-09 (USAGE),
F034, F035, F037 (extended REVOKE, CASCADE, GRANT OPTION FOR), F311-05
(GRANT on ALL TABLES IN SCHEMA), F731 (INSERT column privileges), T217
(TRIGGER), T281 (column SELECT) and T332 (extended roles). Every behaviour
below was checked against native PostgreSQL 18.7.

`contract-sql-privileges` (tests/test_sql_privileges.sig) runs programs
recorded from native PostgreSQL 18.7
(tests/sql_conformance/privileges_programs.sql, recorded by
record_privileges.py into tests/sql_privileges_oracle.sig) through the
PostgreSQL wire session over a store connection: message order, column
metadata, command tags, SQLSTATEs, NoticeResponse SQLSTATE and text, and
rows must match. Every committed change record is applied to a replica
that must answer the ACL catalogs (relacl, attacl, nspacl, typacl,
pg_auth_members, pg_roles) exactly like the primary. Direct sections check
crafted change records, capacity (54000), atomicity and waits on
uncommitted grants. The only rewrite between the recording and the
contract is the bootstrap superuser's name (`postgres` there, `ramsql`
here).

## Rules

GRANT and REVOKE apply PostgreSQL's own algorithms
(src/core/sql/acl_update.sig, after acl.c and aclchk.c) to an in-memory ACL
in ACL order: `aclupdate`, `recursive_revoke`, `check_circularity`,
`aclmask`, `aclmask_direct`, `select_best_grantor`, `merge_acl_with_grant`
and `restrict_and_check_grant`. Hence:

- The grantor is the owner for owners and superusers, else the closest
  role (the current one, then the roles it inherits) holding the needed
  grant options. A delegated grant is recorded with that grantor
  (`w5p_b=r/w5p_a`).
- Without any grant option, a grantor holding no privilege on the object
  fails (42501); one holding some privilege only warns: `no privileges were
  granted for "t"` / `not all privileges were granted for "t"` (01007),
  `no privileges could be revoked for "t"` / `not all privileges could be
  revoked for "t"` (01006); columns say `for column "a" of relation "t"`.
- Grant options go to roles only (0LP01 for PUBLIC); granting options back
  to one's own grantor is 0LP01 (check_circularity).
- REVOKE removes privileges and options, REVOKE GRANT OPTION FOR only the
  options; grants that depended on them go with CASCADE and are 2BP01
  (`dependent privileges exist`) under RESTRICT, unless the grantee still
  holds the option through another grant or role.
- A table-level REVOKE of SELECT, INSERT, UPDATE or REFERENCES also revokes
  them from every column. GRANTED BY must name the current user (0A000).
- Privilege types are checked per object (0LP01: `USAGE` on a table,
  `CREATE` on a relation, `DELETE` on a column, column lists outside
  relations); GRANT ... ON TABLE of a sequence keeps its USAGE, SELECT and
  UPDATE and warns about the rest (0LP01 warning). Unknown words are 42601.
- ACL text keeps PostgreSQL's order (entries keep their position, new ones
  are appended) and is NULL until the first GRANT / REVOKE materializes it
  (types show `{=U/owner,owner=U/owner}` from then on; the public schema
  always shows its initdb ACL `{pg_database_owner=UC/pg_database_owner,
  =U/pg_database_owner}`, and belongs to pg_database_owner). attacl is
  NULL without column grants. The owner's own entry follows REVOKE too
  (`REVOKE SELECT ON t FROM owner`), and ALTER ... OWNER TO moves the ACL
  to the new owner (aclnewowner).

Enforcement:

| Object | Privileges | Checked by |
|---|---|---|
| table, view, materialized view | SELECT INSERT UPDATE DELETE TRUNCATE REFERENCES TRIGGER MAINTAIN | reads, DML, TRUNCATE, FOREIGN KEY creation (REFERENCES on every referenced column), CREATE TRIGGER (TRIGGER), REFRESH MATERIALIZED VIEW (MAINTAIN) |
| column | SELECT INSERT UPDATE REFERENCES | a FROM item admitted by column grants reads only granted columns (select list, `*`, WHERE, ORDER BY, joins, subqueries); INSERT target columns (none: some column), UPDATE SET targets, ON CONFLICT DO UPDATE SET, RETURNING and every column UPDATE / DELETE read |
| sequence | USAGE SELECT UPDATE | nextval (USAGE or UPDATE, also SERIAL defaults), currval / lastval (SELECT or USAGE), setval (UPDATE), SELECT from it (SELECT); identity columns need none |
| schema | USAGE CREATE | name lookup (USAGE), CREATE TABLE / VIEW / TYPE / DOMAIN (CREATE; PostgreSQL 15+: the public schema too) |
| domain, enum, composite type | USAGE | a composite column type (CREATE TABLE, ALTER TABLE ADD COLUMN or a column changing type), a routine argument or result type (CREATE FUNCTION / PROCEDURE), both types of CREATE CAST; reading such values, casts in queries and DROP CAST need none (as PostgreSQL) |

information_schema (the catalog lane's views) reads this model through
`Database.nextAclItem` / `nextColumnAclItem` (aclexplode of relacl,
attacl, typacl and a sequence's relacl, acldefault until materialized):
table_privileges and role_table_grants list each entry with its grantor;
column_privileges and role_column_grants are the UNION of the relation's
entries for every column and each column's own entries (a column entry
repeating a relation entry with the same grantability is listed once, as
PostgreSQL's UNION does); usage_privileges lists domains from typacl and
sequences once their relacl exists (PostgreSQL explodes acldefault('r')
there, which has no USAGE), udt_privileges composite types from typacl.
The filters follow PostgreSQL: tables, views, table_constraints,
referential_constraints and triggers admit relations through column
grants (has_any_column_privilege), columns, key_column_usage,
triggered_update_columns, element_types and data_type_privileges check
each column (has_column_privilege), domains, domain_constraints,
user_defined_types and attributes check has_type_privilege, sequences
has_sequence_privilege, and schemata lists the public schema with its
owner pg_database_owner under its ACL. pg_read_all_data /
pg_write_all_data read / update every sequence (has_sequence_privilege,
nextval, setval). The `information_schema_grants` and
`information_schema_usage` programs check all of it against native 18.7
(F231 and E081-08's information_schema statement).

Non-superusers may now create tables with defaults, CHECK and FOREIGN KEY
constraints, SERIAL and identity columns, and sequences (wave 6).

Roles (PostgreSQL 16+): every pg_auth_members row records its grantor
(the bootstrap superuser for superusers, else the closest role holding
ADMIN OPTION; GRANTED BY a role the current one has the privileges of, that
holds ADMIN OPTION). The same membership may be granted by several
grantors; regranting it unchanged sends the NOTICE `role "c" has already
been granted membership in role "a" by role "b"`; REVOKE matches the
grantor PostgreSQL would pick and only warns (`role "c" has not been
granted membership in role "a" by role "ramsql"`) without such a grant.
REVOKE [ADMIN | INHERIT | SET] OPTION FOR, CASCADE and RESTRICT follow
plan_recursive_revoke. pg_database_owner cannot have or be a member
(0A000).

Predefined roles: the sixteen roles of PostgreSQL 18 exist with their
initdb OIDs (pg_roles, pg_authid; pg_monitor's three memberships in
pg_auth_members), are reserved (CREATE / ALTER 42939, DROP 2BP01) and
grant their effects: pg_read_all_data (SELECT everywhere, USAGE on every
schema), pg_write_all_data (INSERT, UPDATE, DELETE, USAGE), pg_maintain
(MAINTAIN), pg_database_owner (implicitly the database owner, the
bootstrap role). SET SESSION AUTHORIZATION resets SET ROLE; an unknown
role is 22023.

schema_to_xml, database_to_xml and their XML Schema forms list only the
relations the user may SELECT, in schemas it may use (PostgreSQL's
schema_get_xml_visible_tables / XML_VISIBLE_SCHEMAS).

Inquiry functions: has_table_privilege, has_column_privilege,
has_any_column_privilege, has_schema_privilege, has_sequence_privilege,
has_type_privilege and pg_has_role with an optional user and names or
OIDs; privilege lists are comma-separated, any case, optionally WITH GRANT
OPTION (pg_has_role: WITH ADMIN OPTION); unknown privilege words are
22023, unknown names 42704 / 42P01 / 3F000 / 42703, an OID naming nothing
NULL.

## Storage and durability

Grant rows are catalog objects (src/core/sql/catalog_objects.sig) carried
by the existing op 70 `object_create` / op 71 `object_drop` records; no
new op is used. Row identity is (object, grantee, grantor key): `sub` is 0
for a grant issued by the object owner (`owner` holds the owner, as wave 3
recorded every table grant) and the grantor's OID for a delegated grant
(`owner` holds it too). `oid` holds the entry's ACL position. The owner's
own entry is a marker row (grantee = owner, sub 0, grant flags bit 31 plus
its options, flags its privileges); its presence materializes the ACL.

| Kind | Object | Payload |
|---|---|---|
| 3 `acl` | table, view, materialized view | flags = privileges, grant_flags = options |
| 16 `schema_acl` | schema (2200 public included; owner pg_database_owner) | USAGE, CREATE |
| 100 `column_acl` | table (one row per grantee and grantor) | text: per column a privilege byte (low nibble INSERT 1, SELECT 2, UPDATE 4, REFERENCES 8; high nibble their options) and its ACL position; flags / grant_flags are their unions |
| 101 `type_acl` | domain, enum, composite type | USAGE |
| 102 `sequence_acl` | sequence | USAGE, SELECT, UPDATE |
| 2 `member` | role membership | `sub` = grantor OID for rows written since this lane (legacy rows keep 0, grantor in `owner`) |

Kinds 100-104 are the lane's range (its reserved change-log numbers, so no
lane collides on a kind; 103 and 104 are wave 6's, below). Old records stay byte-identical and replay as
before: legacy table and schema grants (sub 0, position 0) keep their
meaning, and the first GRANT / REVOKE on such an object rewrites them in
the new form. Decoding validates every field (InvalidChangeRecord): column
bytes (even length, options within privileges, positions exactly where
privileges are, unions equal to the flags, a non-empty last column),
grantor keys, PUBLIC without options, positions, marker rows; replay
checks references after the whole record (ChangeRecordConflict): live
tables (and their column count), sequences, types, schemas and roles
(predefined roles included). Dropping a table, sequence, type or schema
drops its grant rows in the same record; ALTER TABLE moves column grants
with their columns.

## Errors

42501 (privileges, GRANT without any privilege, explicit grantor without
ADMIN OPTION), 0LP01 (invalid privilege type, grant options to PUBLIC,
circular grant options, membership cycles), 2BP01 (dependent privileges,
DROP of a predefined role), 42939 (ALTER of a predefined role), 0A000
(GRANTED BY another role, members of pg_database_owner, column grants on
sequences), 22023 (unknown privilege in an inquiry, unknown SET SESSION
AUTHORIZATION role), 42601, 42704, 42P01, 42703, 3F000, 42809, 54000.
Wave 6 adds 3D000 (an unknown database), 42809 (GRANT on the untrusted
language internal, OWNER TO through the wrong relation kind), 0A000
(GRANT on another store's database, OWNER TO of a sequence linked to a
table), 22P02 / 42883 (has_function_privilege's signature text), 22023
(createrole_self_grant), 2BP01 (DROP / REASSIGN OWNED of the bootstrap
superuser, DROP OWNED RESTRICT with dependents) and FATAL 42501 (CONNECT
at login). Warnings 01006 / 01007 / 0LP01 / 01000 and the notice 00000
carry PostgreSQL's text. Error messages remain the engine's error names.

## Limits

Config.catalog_objects bounds grant rows, markers and memberships
(TableCapacity 54000); a column grant row needs 2 bytes per column up to
its last granted column within Config.object_text_bytes (TextCapacity
54000); a column ACL keeps at most 255 entry positions (54000 beyond); one
GRANT names at most 16 (privilege, column) pairs and 8 objects or roles
(54000). The GRANT scratch (one ACL, its circularity copy, the relation's
ACL, column rows) lives in database storage.

## Wave 6

Branch `w6/privileges` extends `contract-sql-privileges` with eleven more
programs recorded from native PostgreSQL 18.7 (database `w6_privileges`,
roles `w6p_*`; the probe database is `w6_privileges_probe`, which the
contract's pg_database provider lists as the session's database). Every
behaviour below was checked against native PostgreSQL 18.7.

- **Database privileges.** GRANT / REVOKE CONNECT, CREATE, TEMPORARY (TEMP)
  and ALL ON DATABASE for the database the store holds, with grant options,
  grantors, CASCADE / RESTRICT and the warnings above; pg_database.datacl
  (NULL until materialized, acldefault `=Tc/owner,owner=CTc/owner`; the
  bootstrap superuser owns every database); has_database_privilege by name
  or OID (another database pg_database lists answers its acldefault).
  Another database of the cluster lives in another store: GRANT on it is
  0A000; an unknown name is 3D000. CREATE SCHEMA by a non-superuser needs
  CREATE on the database and the right to become the owner (AUTHORIZATION;
  the elements are created by the owner); ALTER SCHEMA ... OWNER TO needs
  ownership, the right to become the new owner and CREATE on the database,
  and checks nothing when the owner does not change. CONNECT is checked
  when a role authenticated through `configureRoleAuthentication` binds:
  without it the login ends with AuthenticationOk and FATAL 42501
  (`permission denied for database "x"`, DETAIL `User does not have CONNECT
  privilege.`), as CheckMyDatabase.
- **Sequences and owners.** CREATE SEQUENCE with CREATE on the schema (the
  creator owns it), SERIAL and identity columns in tables of non-superusers
  (the sequences follow the table's owner), ALTER / DROP SEQUENCE by the
  owner (DROP also by the schema owner), and OWNER TO on tables, sequences,
  views and materialized views (ALTER TABLE / SEQUENCE / VIEW / MATERIALIZED
  VIEW) with ATExecChangeOwner's rules: ownership, then the statement's
  relation kind (42809), then for a changed owner the right to become it and
  its CREATE on the schema; a sequence linked to a table is 0A000; ACLs move
  to the new owner. `IF EXISTS` of a missing relation sends PostgreSQL's
  notice.
- **ALTER DEFAULT PRIVILEGES** `[FOR ROLE r] [IN SCHEMA s] GRANT / REVOKE ...
  ON TABLES / SEQUENCES / TYPES / SCHEMAS` (functions, routines and large
  objects keep the routines lane's entries): grantees (42704), privilege
  types per object type (0LP01; IN SCHEMA is not for SCHEMAS), FOR ROLE
  needs the privileges of the role (42501), schemas resolve per role (3F000);
  SetDefaultACL's merge with the role as grantor, an entry equal to
  acldefault removed. pg_default_acl lists them in aclitemsort order. New
  tables, views, materialized views, partitions, sequences (SERIAL and
  identity included), composite types, enums, domains and schemas start
  with get_user_default_acl's ACL (the global entry, else acldefault,
  merged with the schema's, sorted; NULL when equal to acldefault).
  information_schema lists no default privileges (as PostgreSQL). DROP
  SCHEMA drops the schema's entries; DROP ROLE sees them.
- **Ownership commands.** REASSIGN OWNED BY roles TO role and DROP OWNED BY
  roles [CASCADE | RESTRICT] (below); DROP ROLE of several roles removes the
  memberships naming any of them before it checks memberships they granted.
- **Maintenance.** LOCK TABLE follows LockTableAclCheck per lock mode
  (MAINTAIN, UPDATE, DELETE or TRUNCATE for any mode, SELECT up to ACCESS
  SHARE, INSERT up to ROW EXCLUSIVE; table privileges only), checking a
  view's relations with the view owner's privileges; VACUUM and ANALYZE of
  a relation the role may not maintain (no MAINTAIN, not the database owner;
  pg_maintain counts) warn `permission denied to vacuum "t", skipping it`
  (01000) and skip it; REFRESH MATERIALIZED VIEW needs MAINTAIN.
- **CREATEROLE (PostgreSQL 16+).** A creator that is no superuser receives
  ADMIN OPTION on the new role, granted by the bootstrap superuser (after
  IN ROLE grants); `createrole_self_grant` (`set`, `inherit`, any case,
  22023 otherwise; SET / SHOW / RESET) adds the creator's own grant; CREATE
  ROLE with CREATEDB, REPLICATION or BYPASSRLS needs the creator to hold
  it; ALTER ROLE by a CREATEROLE role with ADMIN OPTION may not name
  SUPERUSER and may name CREATEDB, REPLICATION or BYPASSRLS only when it
  holds them; is_admin_of_role follows inherited roles.
- **Routines and languages.** GRANT / REVOKE USAGE ON LANGUAGE for the
  trusted languages sql and plpgsql (pg_language.lanacl; internal is not
  trusted: 42809), CREATE FUNCTION / PROCEDURE needs USAGE on its language;
  GRANT / REVOKE EXECUTE ON ALL FUNCTIONS / PROCEDURES / ROUTINES IN SCHEMA
  (functions exclude procedures); has_function_privilege (an OID, or
  regprocedure text `[schema.]name(type, ...)`: 22P02 without the
  parentheses, 42883 when nothing matches), has_language_privilege,
  has_tablespace_privilege (pg_default, pg_global),
  has_foreign_data_wrapper_privilege and has_server_privilege (owners hold
  USAGE), has_parameter_privilege and has_largeobject_privilege.
- **Column grants narrowed.** A row-security expansion records the outer
  query's column reads on the secured table and none of its policy quals;
  an UPDATE / DELETE target's policy quals need no SELECT; the FROM / USING
  list of UPDATE / DELETE reads only the columns the statement uses.

### DROP OWNED and REASSIGN OWNED

Both need the privileges of every named role (42501) and refuse the
bootstrap superuser and the predefined roles (2BP01). REASSIGN OWNED
(shdepReassignOwned) gives the new owner every relation, standalone
sequence, schema, type, collation, routine, large object, statistics object,
wrapper, server and publication the roles own, moving their ACLs; privileges
granted to the roles and default privileges stay. DROP OWNED
(shdepDropOwned) first revokes what was granted to the roles, as REVOKE ALL
... CASCADE by the current role on every object whose ACL names them
(tables and columns, sequences, schemas, types, the database, languages,
routines, built-in routines, large objects, default privileges), removes
their own default privileges entries and takes them out of policies (a
policy left without roles is dropped), then drops what they own
(collations after the relations, with DROP COLLATION's dependency rules). RESTRICT
refuses (2BP01) when an object of another role depends on one being dropped:
a view reading it, a foreign key to it, a column of its type, a member of
its schema, a trigger or routine using it, a server of its wrapper; CASCADE
drops those too. Each step runs as its own command of the statement, so
later steps see earlier ones; the statement stays atomic.

### Storage (wave 6)

Catalog object kinds 103 and 104 (the lane's range; no change-log op was
added, ops 100-104 stay unused):

| Kind | Rows | Validation |
|---|---|---|
| 103 `database_acl` | grant rows keyed by target 1 (this database: CREATE, TEMPORARY, CONNECT) or a trusted language's OID (14 sql, 13002 plpgsql: USAGE) | the target's privilege set, owner-issued rows from the bootstrap owner, known grantees |
| 104 `default_acl` | a parent per (role, schema, objtype) with its pg_default_acl OID, the role's own privileges and its objtype byte (`r`, `S`, `T`, `n`); a row per other grantee (PUBLIC included) keeping the objtype in `oid` | objtype privileges, PUBLIC without options, schemas global only, one parent per key, a grantee row needs its parent, live schema and roles |

A standalone sequence's owner is a kind-4 `relation` entry keyed by the
sequence (no RLS flags); replay accepts it for live sequences. Old records
replay unchanged. ACL text gained PostgreSQL's letters T, c, s and A.

## Not covered

- GRANT as a CREATE SCHEMA element (needs the schema-element grammar of
  the ddl-alter lane; standalone GRANT ... ON ALL TABLES IN SCHEMA works).
- One notice per statement reaches the client (PostgreSQL may send
  several, e.g. one per column of an implied column revoke); per-column
  warnings for system columns (ZPM has none). The messages lane's notice
  queue is not merged yet.
- DROP ROLE / DROP OWNED report 2BP01 without PostgreSQL's DETAIL lines
  (`owner of table t`, `privileges for database x`): the messages lane's
  diagnostics API is not merged yet.
- TEMPORARY on the database: non-superusers cannot create temporary tables
  in ZPM yet (the TEMP tables lane); `databasePrivileges` carries the bit
  for that check.
- CONNECT for RAMSQL logins: RAMSQL authenticates its single SCRAM user (a
  superuser) and its cluster admission has its own ACL; checking CONNECT
  for mapped roles there needs RAMSQL to bind roles through
  `configureRoleAuthentication` or call `Database.connectAllowed`.
- GRANT on another database of the cluster (its ACL lives in its own
  store: 0A000); has_database_privilege answers such a database from its
  acldefault, and pg_database.datacl is NULL for it.
- GRANT SET / ALTER SYSTEM ON PARAMETER and pg_parameter_acl rows (no
  parameter catalog; ZPM has no superuser-only settings);
  has_parameter_privilege answers superusers only. GRANT USAGE ON FOREIGN
  DATA WRAPPER / SERVER stays 0A000 (owners hold USAGE).
- CREATE VIEW and CREATE MATERIALIZED VIEW by non-superusers (the view
  query's FROM items are still checked at creation); views are given to
  other roles with ALTER VIEW ... OWNER TO.
- CLUSTER and REINDEX (ZPM has neither command); VACUUM and ANALYZE without
  a table name or with options stay 0A000.
- `createrole_self_grant` is not listed in pg_settings and cannot be set
  per role (ALTER ROLE ... SET); built-in functions outside pg_proc's rows
  are not resolvable by has_function_privilege's signature text.
- Domain and enum columns and domains over user types stay 0A000 in ZPM,
  so only composite types reach the USAGE checks above.
