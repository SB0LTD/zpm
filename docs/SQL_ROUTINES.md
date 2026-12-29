# SQL routines, triggers and rules (conformance lane B11, wave 3)

Branch `b11/routines` closes the four routine smoke programs of the
118-program inventory test-first: PG.ROUTINE.FUNCTION,
PG.ROUTINE.PROCEDURE, PG.ROUTINE.TRIGGER and PG.ROUTINE.RULE. On main
f505a80 the unchanged driver moves from 79 smoke passes to 83; it still
exits 1 (SqlConformanceIncomplete) and no other program changed. A smoke
pass is not family closure.

`contract-sql-routines` (tests/test_sql_routines.sig, 663 assertions, 125
replayed records) covers each program with values and PostgreSQL text
output, column names and type OIDs, command tags, exact errors with an
untouched database afterwards (atomicity), two-transaction schedules, work
budgets and cancellation, capacities and replay: every committed record is
applied to a replica that must answer every probe like the primary,
including the replayed triggers and rules firing on new statements. Only the
four oracle programs from `postgres18_oracle.json` are native-verified;
every other expectation follows the PostgreSQL 18 documentation and source
and is pending native verification.

## Design

Code: `src/core/sql/routine_catalog.sig` (object slots, MVCC stamps, change
records, replay validation) and `src/core/sql/routine.sig` (statement
parser and the PL/pgSQL interpreter); the Database executes them in
`src/core/sql.sig` (section "routines, triggers and rules").

- **Catalog objects.** Functions/procedures, triggers and rules are their
  own fixed slot arrays (`Config.routines`, `Config.triggers`,
  `Config.rules`). Each slot is one version with the MVCC stamps of a row
  version: created/deleted by a transaction and command id, published by
  the commit's csn, undone at abort. `CREATE OR REPLACE` marks the visible
  version deleted and writes a new version with the same OID (as ALTER
  TABLE does). A concurrent CREATE or DROP of the same object waits for the
  other transaction. OIDs come from the shared OID counter.
- **Statements** are recognized by their leading words before the SQL
  parser runs (`Routines.classify`) and parsed by `routine.sig`; they run
  as one statement subtransaction like any other statement.
- **SQL functions** called in expressions are bound by name and argument
  types (exact types count most, an untyped literal prefers a text
  parameter, ties are 42725) into a `routine` call node; the session's
  routine hook runs the body when the call is evaluated: every argument is
  evaluated once, STRICT returns NULL for a NULL argument, and the body's
  expression is parsed, bound with the parameters as variables and
  evaluated at the top of the statement's node pool, which is restored
  afterwards. Parameters are referenced by name, `function.name` or `$n`.
- **PL/pgSQL** runs straight from the body text: one recursive-descent walk
  either checks (CREATE FUNCTION, DO), runs or skips each statement, and
  every expression goes through the same parse/bind/evaluate path with the
  frame's variables (parameters, DECLAREd variables, FOUND, loop variables,
  NEW/OLD, TG_*). Variables live in a fixed frame on the caller's stack
  (`Config.routine_variables`). Every statement and loop iteration is a
  work-control checkpoint.
- **Procedures and DO.** CALL resolves the procedure like a function call
  (42809 when only a function matches). The statements of a SQL procedure
  body, and the SQL statements of a PL/pgSQL procedure or DO block, run one
  after another as statements of their own: each takes a new command id and
  snapshot (READ COMMITTED), sees the earlier statements' writes, and binds
  routine variables (PL/pgSQL: a name that is both a variable and a column
  is 42702). `SELECT ... INTO [STRICT]`, `... RETURNING ... INTO`,
  `GET DIAGNOSTICS ROW_COUNT`, FOUND and nested CALL / DO are supported. An
  EXCEPTION block rolls back the writes made inside it (write-set and lock
  watermark). A statement that must wait for a lock undoes the routine's
  writes and parks the CALL / DO statement; the re-delivered statement runs
  the routine again from its start, so every effect happens exactly once.
- **Triggers.** BEFORE ROW triggers run inside the INSERT / UPDATE / DELETE
  (and MERGE, ON CONFLICT DO UPDATE) row paths after defaults and SET
  values and before NOT NULL, stored generated columns and CHECK
  constraints (PostgreSQL's order); NEW changes in place, RETURN NULL skips
  the row, RETURN OLD keeps the old row. AFTER ROW triggers fire at the end
  of the statement over the statement's own slice of the write set, in
  write order (PostgreSQL's after-trigger queue), so a statement that parks
  and resumes fires each exactly once. Statement triggers fire before and
  after the statement (also with no qualifying row, and for TRUNCATE).
  Triggers of one kind fire in name order; triggers of a partitioned table
  fire for rows of its partitions. WHEN conditions and UPDATE OF columns
  are honored. CREATE / DROP TRIGGER take AccessExclusive on the table
  (PostgreSQL's CREATE TRIGGER takes ShareRowExclusive, which readers do
  not wait for; this engine has no such mode).
- **Rules.** `CREATE [OR REPLACE] RULE ... ON INSERT | UPDATE | DELETE TO t
  [WHERE cond] DO [ALSO | INSTEAD] NOTHING`. An unconditional INSTEAD rule
  turns the statement into nothing (after its table lock); a conditional
  one skips the rows whose qualification is TRUE (PostgreSQL adds
  `qual IS NOT TRUE`); ALSO NOTHING changes nothing. RETURNING with an
  INSTEAD rule, MERGE, ON CONFLICT and data-modifying WITH on a table with
  rules are 0A000, as in PostgreSQL.
- **Dependencies.** DROP TABLE drops the table's triggers and rules (their
  drops are recorded first); DROP FUNCTION of a trigger function is 2BP01
  unless CASCADE drops the triggers.
- **Recursion.** Routine calls and trigger firings nest up to
  `Config.routine_depth`; deeper is 54001. Inside an expression or a
  trigger, a routine's SQL statements run as nested statements (wave 4,
  docs/SQL_NESTED_STATEMENTS.md).
- **Stack depth (B12 wave 7, `sql/stack_guard.sig`).** Whatever the Config
  limits allow, PostgreSQL's check_stack_depth guards the native stack of
  every thread that runs statements: expression evaluation, routine
  calls, nested statements, subqueries, the parser and binder, record_in,
  JSON input and regular expression compilation compare their frame with
  the thread's stack floor and fail with 54001 `stack depth limit
  exceeded` and PostgreSQL's HINT (`max_stack_depth` reports the thread's
  usable depth). Each thread finds its bounds on its first check
  (Windows: GetCurrentThreadStackLimits; Linux main thread: the stack top
  and RLIMIT_STACK; other Linux threads: /proc/self/maps; macOS libc:
  pthread_get_stackaddr_np and pthread_get_stacksize_np), so RAMSQL's
  main thread, reactors and workers need no hook. A Linux main thread
  without a stack limit (`ulimit -s unlimited`) is given 16 MiB, Sig's own
  main stack size, and one with a very large limit at most 64 MiB: the
  kernel keeps that much free below the stack, not more. `stack_guard.
  setThreadStack` sets them for a stack of the embedder's own. The floor
  keeps a margin of 256 KiB (96 KiB in Debug, inside the 4 MiB gate's
  headroom) for the frames between two checks.

## Catalogs

User-defined functions/procedures support EXECUTE grants with grant options,
owner-rooted delegation, RESTRICT/CASCADE, PUBLIC, inherited roles, function and
grantee lists, and GRANTED BY naming the current SQL user. ON ROUTINE accepts
mixed function/procedure targets. CREATE accepts unqualified or public-qualified
names, as do CALL, DROP and expression calls. An explicit public qualifier
resolves user routines before built-in name classification. Empty search paths
do not implicitly search public; explicit qualifiers still work. Other
namespaces and ALL ROUTINES IN SCHEMA remain
open. CREATE/DROP and privilege changes return 25006 in read-only transactions;
read-only CALL/DO remain available.

ALTER DEFAULT PRIVILEGES ON FUNCTIONS/ROUTINES supports global and IN SCHEMA
EXECUTE grants, PUBLIC, grant options and FOR ROLE/USER lists for future routines.
Defaults are taken from the actual creator, with committed catalog visibility
and the creator's own prior changes. Existing objects and OR REPLACE keep their
ACL. Schema defaults add to global grants/options and merge duplicate grantees;
schema REVOKE cannot remove global privileges. Namespace deletion removes its
templates. RSBASE09 preserves scoped defaults and validates schema references.
Other routine namespaces and default-privilege object classes remain open. The
TDD checkpoint records qualification and remaining privilege-family scope.

RSBASE10 compact images preserve supported public routines, delegated ACLs,
triggers and DO NOTHING rules, including subsequent owner/body/ACL WAL changes.
ALTER FUNCTION/PROCEDURE OWNER retains OIDs and transfers ACL owner endpoints.
Stock PG16/18 archives preserve these objects both ways; typed default ACLs and
definition output use caller-owned memory for long names/text. Other catalog
image classes and arbitrary rule actions remain
open. See the TDD checkpoint for exact qualification evidence.

`pg_proc.proacl` is a typed ACL array rendered in grant-dependency order, using
caller-owned value storage for ACLs larger than an inline cell. Every edge retains
its grantor, grantee and grant option. The shared `privilege_graph.sig` supplies
support propagation, cycle checks and topological rendering without allocation.

`pg_proc` (oid, proname, pronamespace, prokind, prolang as the language
name, provolatile, proisstrict, pronargs, prorettype, proargtypes as text,
prosrc), `pg_trigger` (oid, tgrelid, tgname, tgfoid, tgtype with
PostgreSQL's bits, tgenabled, tgisinternal, tgnargs, tgparentid), `pg_rewrite` (oid,
rulename, ev_class, ev_type, ev_enabled, is_instead) and `pg_rules`
(schemaname, tablename, rulename, definition in pg_get_ruledef's layout).

`pg_get_ruledef` also renders the implicit `_RETURN` rules exposed by `pg_rewrite`
for supported views and materialized views. Their actual SELECT is rendered using
the view-definition writer, preserving declared column aliases and qualifying
dependencies. The target respects pretty mode and `quote_all_identifiers`.
Caller-owned value storage handles definitions wider than an inline text cell;
exhausted storage returns an error without truncation. `pg_rules` excludes these
implicit rules. Formatting can differ from native PostgreSQL; executing the SELECT
action must retain the view's rows, column names and type OIDs. Stock PG16/18
qualification passes both directions in
[CI 46033230142](https://github.com/SB0LTD/ramsql/actions/runs/46033230142).
Debug/ReleaseSafe routine contracts also pass on the 4 MiB Linux CI stack in
[ZPM CI 46036894578](https://github.com/SB0LTD/zpm/actions/runs/46036894578).

`pg_get_triggerdef(oid [, pretty])` renders the stored trigger version visible
to the statement, including decoded arguments and UPDATE OF column names.
The default qualifies the target table schema. Pretty output elides it when
the relation is visible through the supported catalog path. WHEN expressions
retain their stored SQL spelling. Each supported trigger is user-created and
enabled in origin mode, so its metadata reports `O`, `false` and a zero
parent OID. Partition trigger dispatch reuses the stored parent trigger.

## Durability

Change-record ops (each `tag u8, payload_len u32, payload`, decoded and
validated by routine_catalog.sig): 60 create_routine, 61 drop_routine, 62
create_trigger, 63 drop_trigger, 64 create_rule, 65 drop_rule; 66-69 stay
reserved. Payload layouts are in routine_catalog.sig's header. Existing
records and the table definition format are unchanged (no definition
version bump). Replay validates every op against an overlay (names, OIDs,
referenced tables and functions, capacities; InvalidChangeRecord for bad
bytes, ChangeRecordConflict for conflicts) before applying anything.

The optional routine ACL payload retains the old flags/count/grantee encoding
for owner-issued ordinary grants. Flag 0x80 selects extended entries (grantee
u32, grantor u32, option u8); flag 0x04 retains an explicit owner grant option.
Older records remain readable. Replay rejects disconnected grant chains and
invalid roles/options before changing the live catalog.

## Limits (Config, each with a default)

| Constant | Default | Beyond |
|---|---|---|
| `routines` | 8 | 54000 (TableCapacity) |
| `triggers` | 8 | 54000 (TableCapacity) |
| `rules` | 4 | 54000 (TableCapacity) |
| `routine_args` | 8 | 54000 (ColumnCapacity) |
| `routine_bytes` | 1024 (body, WHEN, rule qualification) | 54000 (TextCapacity) |
| `routine_depth` | 16 | 54001 (StackDepthExceeded) |
| `routine_variables` | 24 | 54000 (ColumnCapacity) |
| `routine_acl_entries` | 16 grantor/grantee pairs, plus owner/PUBLIC markers | 54000 (ProgramLimitExceeded) |

A replaced or dropped version keeps its slot until the reclamation horizon
passes it, so OR REPLACE needs a free slot.

## Errors (SQLSTATE)

New: 42723 (DuplicateFunction), 42P13 (InvalidFunctionDefinition), P0001
(RaiseException), P0004 (AssertFailure, wave 4), 0Z002
(StackedDiagnosticsAccessedWithoutActiveHandler, wave 4), 2D000
(InvalidTransactionTermination, wave 4),
P0002 (NoDataFound), P0003 (TooManyRows), 2F005 (FunctionExecutedNoReturn),
20000 (CaseNotFound), 54001 (StackDepthExceeded), 22004
(NullValueNotAllowed), 22005 (ErrorInAssignment). Also used: 42883, 42725,
42809, 42P17, 42710, 42704, 42601, 42703, 42702, 2BP01, 0A000, 23502,
23505, 22012, 22P02, 54000, 57014, 55P03.

## Wave 4: signatures, sets, SQL bodies (routines-sig lane)

`contract-sql-routines-sig` (tests/test_sql_routines_sig.sig) covers this
section with values, column names and type OIDs, exact errors, atomicity
and replay; every expectation was checked against native PostgreSQL 18.7.

- **Schemas.** CREATE FUNCTION / PROCEDURE in any schema (3F000 when it
  is missing; a user schema needs CREATE on it), qualified calls, CALL,
  DROP with or without a signature (IF EXISTS on a missing schema is a
  no-op; 42725 for an ambiguous name), trigger functions and regproc
  lookup. Unqualified names search the search path in order (`"$user"`,
  public); a routine with the same input types in an earlier schema hides
  later ones, and unqualified CREATE uses the first existing schema.
  pg_catalog's place in the path counts since wave 5 (below). DROP SCHEMA RESTRICT keeps routines (2BP01); CASCADE drops
  them (and their triggers) before the schema. SET search_path itself
  accepts only `$user`, public, pg_catalog and pg_temp (session lane), so
  paths over other schemas cannot be set yet.
- **Parameters.** IN, OUT, INOUT and VARIADIC modes, DEFAULT values and
  named notation (`name => v`, `name := v`). Matching follows PostgreSQL:
  positional then named arguments (a positional one after a named one,
  or a repeated name, is 42601), VARIADIC expansion of trailing arguments
  (named notation reaches a variadic routine only with VARIADIC), DEFAULTs
  for unfilled inputs, 42725 when candidates tie, and a candidate without
  variadic expansion preferred. The 42P13 rules (unique input names and
  output names, VARIADIC last and an array, DEFAULT only on inputs and on
  every later input, a result type matching the OUT parameters) and the
  OR REPLACE rules (result columns, input names and existing defaults
  stay) hold. DEFAULT expressions are analyzed at CREATE (no column 42703,
  subquery 0A000 or aggregate 42803; assignment to the parameter type,
  42804; constants evaluated, so 22P02 shows at CREATE) and evaluated in
  the caller's context per call. One OUT parameter is the function value.
  CALL fills OUT parameters with placeholders and returns the outputs as
  a row; a CALL inside a routine assigns them to the caller's variables
  (42601 when an argument is not a variable). Built-in functions accept no
  named arguments here (42883).
- **Sets.** RETURNS SETOF / TABLE and routines with several OUT parameters
  are table functions in FROM, with column alias lists, WITH ORDINALITY
  and LATERAL arguments; result columns are named after the OUT / TABLE
  parameters (else the function or the alias). PL/pgSQL adds rows with
  RETURN NEXT (42804 in a non-set function or with an expression beside
  OUT parameters; 42601 without either). A STRICT set function with a
  NULL argument returns no row.
- **SQL bodies.** A body that is one read-only query (SELECT ... FROM,
  WITH, VALUES, a subquery) is appended to the statement like a view and
  bound as a correlated plan over the arguments' frame: in FROM it gives
  the rows, in an expression its first row (NULL for none), converted to
  the result type. Its tables are checked with the caller's privileges.
  `RETURN expression` and `BEGIN ATOMIC ... END` bodies are accepted (and
  imply LANGUAGE SQL; prosrc shows the kept text where PostgreSQL has an
  empty prosrc). SECURITY DEFINER and SET routines are not inlined.
- **SECURITY DEFINER and SET.** A SECURITY DEFINER routine (function,
  procedure or trigger function) runs as its owner: current_user and
  every privilege check inside it. SET clauses hold for the call and are
  undone afterwards together with any setting the routine changed; an
  unknown setting is 42704 and a bad value 22023 at CREATE; settings the
  store implements, SET ROLE and transaction modes are 0A000. pg_proc
  reports prosecdef, proretset and prorows; proconfig since wave 5.
- **Diagnostics.** SQLSTATE and SQLERRM inside handlers, GET STACKED
  DIAGNOSTICS (RETURNED_SQLSTATE, MESSAGE_TEXT, PG_EXCEPTION_DETAIL,
  PG_EXCEPTION_HINT, COLUMN_NAME, CONSTRAINT_NAME, PG_DATATYPE_NAME,
  TABLE_NAME, SCHEMA_NAME; 0Z002 outside a handler), RAISE message
  formatting and its USING options, condition classes (`data_exception`
  or SQLSTATE '22000' catch class 22), and ASSERT as assert_failure
  (P0004), which OTHERS does not catch. SQLERRM is PostgreSQL's text for
  RAISE, ASSERT and conditions with a fixed message; other engine errors
  report the engine's diagnostic text. PG_EXCEPTION_CONTEXT, PG_CONTEXT
  and PG_ROUTINE_OID: wave 5 (below).
- **Transaction control.** COMMIT / ROLLBACK [AND [NO] CHAIN] in PL/pgSQL
  procedures and DO blocks are accepted at CREATE and fail with 2D000
  where PostgreSQL forbids them (an explicit transaction block, a function
  or trigger below, a block with an EXCEPTION clause, a SECURITY DEFINER or
  SET routine on the stack). Where PostgreSQL allows them (a top-level
  CALL / DO run non-atomically) they end the transaction in the middle of
  the statement since B11 wave 5 (proc-tx lane, docs/SQL_PROC_TX.md): each
  COMMIT writes, syncs and publishes its own record through the store, and
  a lock wait after one fails with 55P03 instead of re-running the CALL.
  Callers without the store's transaction hook (Database.execute and
  executeChanges in autocommit) still get 0A000.

Change-log op 80 (create_routine_extended) carries routines with these
features: an extension (modes, OUT / TABLE parameter types, DEFAULT
texts, retset and SECURITY DEFINER flags, SET clauses) before the op-60
payload. Routines without them keep op 60 byte for byte; replay validates
every extension byte (modes against the inputs, VARIADIC arrays, result
types against the OUT parameters, NUL-terminated defaults and settings)
before applying it. RSBASE10 images refuse such routines before writing
(SnapshotUnsupportedState). Ops 81-84 stay reserved for this lane.


## Wave 5: schema statements, paths, context, transition tables (routines-trig lane)

`contract-sql-routines-trig` (tests/test_sql_routines_trig.sig, 449
assertions, 223 replayed records) covers this section with values in PostgreSQL text output, command tags, exact errors
(the SQLSTATE through the error name), atomicity after a failure and
replay: every committed record is applied to a replica that must answer
every probe like the primary. Expected values were checked against native
PostgreSQL 18.7.

- **SQL-schema statements in routines (T651, T653).** DDL runs inside SQL
  and PL/pgSQL functions called from expressions (as nested statements),
  in procedures and DO blocks, routine DDL (CREATE FUNCTION, TRIGGER,
  RULE ...) included; a STABLE or IMMUTABLE routine runs none (0A000).
  DROP / ALTER / TRUNCATE / CREATE INDEX of a table a suspended statement
  uses (its sources and its target) is 55006, PostgreSQL's
  CheckTableNotInUse. Void functions are values of the void type in
  expressions and FROM (NULL from a SQL body, an empty non-NULL value from
  PL/pgSQL, as in PostgreSQL). SQL bodies are analyzed past utility
  statements, as PostgreSQL 18 does: a later statement naming a table an
  earlier one would create is 42P01 at CREATE.
- **EXECUTE.** `EXECUTE command [INTO [STRICT] targets] [USING values]`
  (either clause first) and `RETURN QUERY EXECUTE ... USING`: the string's
  statements run as statements of the routine (nested inside a running
  statement) with the USING values as `$1..$n` and none of the routine's
  variables; INTO takes the last statement's first row (42601 for a
  command that returns no data), ROW_COUNT changes and FOUND does not; a
  NULL string is 22004; an untyped USING literal is text.
- **Assignment.** PL/pgSQL assignment, INTO targets and DECLARE defaults
  convert through the types' text forms when no assignment cast exists
  (exec_cast_value's I/O coercion): `r INT := '7'::text` works and
  `r INT := true` is 22P02.
- **Routine context.** `GET DIAGNOSTICS PG_CONTEXT` and `GET STACKED
  DIAGNOSTICS PG_EXCEPTION_CONTEXT` render PostgreSQL's error-context
  lines, innermost first: `PL/pgSQL function name(argument types) line N
  at STATEMENT` (schema-qualified when the path does not find it;
  `inline_code_block` for DO; `during statement block local variable
  initialization`), `SQL statement "..."` for statements run through SPI
  (SQL statements, PERFORM, EXECUTE, RETURN QUERY, CALL), `PL/pgSQL
  expression "..."` / `PL/pgSQL assignment "..."` for expressions that
  read tables or are constant (PostgreSQL folds those while planning),
  and `SQL function "f" statement N`. PG_EXCEPTION_CONTEXT is the context
  the caught error had where it was raised. `PG_ROUTINE_OID` is the
  routine's OID (0 in DO). A context longer than a text value is 54000.
- **proconfig and SET clauses.** pg_proc.proconfig lists the SET clauses
  as PostgreSQL stores them (`name=value`, a string's content, a search
  path's items as quoted identifiers joined by `, `). `SET name FROM
  CURRENT` stores the session's value at CREATE, and custom
  `prefix.name` settings are accepted.
- **SQL paths (S071).** A domain resolves through search_path anywhere in
  a query, and pg_typeof reports it; regtype output names user types
  (schema-qualified when the path does not find them), also on the wire.
  pg_catalog listed after a schema lets that schema's function with a
  built-in's input types hide the built-in; a user function takes calls
  no built-in of its name accepts (`length(5)` with `public.length(int)`).
- **Set-returning functions in the select list.** One user set-returning
  call (RETURNS SETOF / TABLE of one column) may sit in a select-list
  target, which is evaluated per row it returns (PostgreSQL's
  ProjectSet); anywhere else it is 0A000.
- **RETURNS SETOF table.** The table's (or view's) columns become the
  routine's TABLE columns, as of CREATE (PostgreSQL keeps the row type;
  this catalog has no pg_type rows for tables, so prorettype is record or
  the single column's type). They are no PL/pgSQL variables (op-80 flag
  4). A missing relation is 42704.
- **External routines (T653).** No C library can be loaded here: CREATE
  FUNCTION ... LANGUAGE C (AS 'obj_file' [, 'link_symbol']) is 58P01,
  PostgreSQL's answer for a missing object file. Other unknown languages
  are 42704 as before.

Triggers:

- **Transition tables (T212).** `REFERENCING OLD TABLE AS o NEW TABLE AS
  n` on AFTER triggers: the statement's rows of the trigger's table (and
  its partitions), also none, read like relations by the trigger
  function's own statements and its EXECUTE (not by functions it calls),
  after CTE names and before relations. They cannot be modified (0A000).
  CREATE TRIGGER follows PostgreSQL's checks and order: views 42809, ROW
  triggers on partitions or inheritance children 0A000, non-AFTER 42P17,
  TRUNCATE 0A000, more than one event 0A000, column lists 0A000, ROW
  variables 0A000, OLD without DELETE / UPDATE and NEW without INSERT /
  UPDATE 42P17, a transition named twice or both with one name 42P17.
- **Constraint triggers.** `CREATE CONSTRAINT TRIGGER name AFTER events ON
  t [FROM r] [NOT] DEFERRABLE [INITIALLY IMMEDIATE | DEFERRED] FOR EACH ROW
  ...`. An immediate one fires like an AFTER ROW trigger. A deferred one's
  events fire at COMMIT and PREPARE TRANSACTION (an autocommit statement
  before it commits), or when SET CONSTRAINTS name /
  ALL IMMEDIATE makes it immediate, in write order with each row's
  triggers in name order; an error there rolls the transaction back. SET
  CONSTRAINTS on a NOT DEFERRABLE one is 42809. CREATE OR REPLACE
  CONSTRAINT TRIGGER is 0A000; BEFORE, FOR EACH STATEMENT, REFERENCING and
  NOT DEFERRABLE INITIALLY DEFERRED are 42601.
- **pg_trigger / pg_get_triggerdef.** pg_trigger gains tgconstrrelid,
  tgconstraint, tgdeferrable, tginitdeferred, tgoldtable and tgnewtable;
  pg_get_triggerdef renders CONSTRAINT, FROM, the deferral and REFERENCING
  in PostgreSQL's layout.
- **Referential actions fire the referencing table's triggers.** ON DELETE
  / UPDATE CASCADE, SET NULL and SET DEFAULT run as statements on the
  referencing table: its BEFORE STATEMENT triggers fire once per
  statement (also when no row references the key), BEFORE ROW triggers
  per row (NULL keeps the row; a row a trigger changed itself is 27000),
  and the action rows' AFTER ROW events and each action table's AFTER
  STATEMENT follow the statement's own AFTER ROW and AFTER STATEMENT
  events, in PostgreSQL's order.
- **COPY FROM fires triggers.** BEFORE STATEMENT at its start, BEFORE ROW
  per row after the defaults (NULL skips the row; NEW may fix it before
  NOT NULL, generated columns and CHECK), AFTER ROW and AFTER STATEMENT
  at its end. The triggers' SQL uses statement storage the caller gives
  with the COPY (Store.copyBeginWith; the PostgreSQL wire passes its
  result).

Durability: change-log op 120 (`create_trigger_extended`) carries a
trigger with transition tables or a constraint trigger: flags u8 (1 OLD
TABLE, 2 NEW TABLE, 4 constraint, 8 DEFERRABLE, 16 INITIALLY DEFERRED),
the transition names, for a constraint trigger its constraint OID and
FROM table OID, then the op-62 payload. Replay validates every byte
against PostgreSQL's rules and the overlay (live tables, unused OIDs).
Op 62 records stay byte-identical; catalog images (RSBASE) refuse op-120
triggers (0A000). Ops 121-124 stay reserved. Op 80 gains flag 4 (SETOF
a table's row type); records without it are unchanged. Nothing else
changed in the log: proconfig and FROM CURRENT live in op-80 SET texts.

New SQLSTATEs: none (55006 ObjectInUse, 58P01 UndefinedFile and 22004
were mapped). Used: 55006, 58P01, 22004, 42601, P0002, P0003, 42P02,
42703, 22P02, 22007, 54000, 42P17, 0A000, 42809, 42P01, P0001, 27000,
23514, 42883, 42704, 55P03.

Not covered (open):

- Record values, user casts and several set-returning calls in one select
  list: the composite lane (below) covers them; its section lists what
  stays open.
- Referential actions run while the parent rows change, so the
  referencing table's BEFORE triggers fire before the parent's AFTER ROW
  triggers; PostgreSQL runs the actions from its after-trigger queue,
  interleaved with the parent's AFTER ROW triggers. Multi-level cascades
  fire their AFTER events in write order.
- Constraint triggers have no pg_constraint row (contype 't'). An
  autocommit statement with RETURNING whose rows leave deferred
  constraint-trigger events is 0A000 (its rows wait in the workspace the
  trigger statements reuse); PostgreSQL returns them.
- A lock wait inside COPY's triggers is 55P03 (the COPY cannot park
  there); deferred constraint triggers left at a COMMIT without statement
  storage (a Store commit from copyEnd without copyBeginWith) are 0A000.
- PG_EXCEPTION_CONTEXT for errors PostgreSQL raises while planning (for
  example while inlining a SQL function) can differ.
- T323: SECURITY DEFINER / INVOKER work (wave 4);
  information_schema.routines (security_type) belongs to the catalog
  lane. LANGUAGE internal routines are 42704 (PostgreSQL maps them to
  its built-in C symbols).
- Rule actions stay as wave 4 left them (docs/SQL_NESTED_STATEMENTS.md):
  SELECT and NOTIFY actions and RETURNING in actions are 0A000 at CREATE
  RULE; ALSO or conditional INSTEAD rules on a view without INSTEAD OF
  triggers are 0A000 where PostgreSQL runs the automatic update beside an
  ALSO action and reports 55000 otherwise; an action runs once per row
  where PostgreSQL runs it once joined with all the original rows (an
  aggregating ALSO action over 3 inserted rows sums 3 times in
  PostgreSQL).

## Wave 5: composite values, user casts, ProjectSet (composite lane)

`contract-sql-composite` (tests/test_sql_composite.sig, 467 assertions,
55 replayed records) covers this section with values in PostgreSQL text
output, column names and type OIDs, exact errors (the SQLSTATE through the
error name), atomicity after a failure, replay (every committed record is
applied to a replica that must answer every probe like the primary) and
corrupted records that must fail closed. Expected values were checked
against native PostgreSQL 18.7.

- **Composite values (X014, F641).** A record is one cell
  (`src/core/sql/record.sig`): its type OID (a composite type, or 2249
  `record` for an anonymous record), then per field its built-in type,
  typmod and value; fields are never records. `ROW(...)` and `(a, b)` are
  values of type `record` (fields f1, f2, ...; an untyped field reads as
  text). A cast to a composite type works anywhere in an expression: a
  row constructor converts field by field (explicitly in a cast, by
  assignment for a column; a different count is 42846), an untyped literal
  is read by record_in (PostgreSQL's quoting; 22P02 for too few or too many
  columns or junk after the parenthesis), a string by I/O conversion, a
  record of the same type passes and an anonymous record is checked field
  by field when evaluated. `'...'::record` and an untyped side of a
  record comparison are 0A000 (input of anonymous composite types). Text
  output is record_out (`(1,"a b",)`), binary output record_send.
  `pg_typeof`, RowDescription and pg_attribute name the composite type:
  a result column of a composite type carries the type's OID as its
  nominal type with typmod -1 (an anonymous record is OID 2249).
- **Field selection.** `(x).field` (42809 when `x` is no record, 42703
  for a missing field; a field name may be any keyword), `(x).*` in a
  select list (one column per field), `variable.field` for composite
  routine parameters and PL/pgSQL variables. `(f()).*` evaluates `f`
  once per field, as PostgreSQL does.
- **Comparison.** Two row constructors (or a row constructor and a row
  subquery) compare row-wise with SQL NULL semantics; other record
  comparisons are record_eq / record_cmp: two NULL fields are equal and a
  NULL field sorts after every value. A row constructor beside a
  composite value, or two composite types, must have the same field types
  (42804); two composite types with them compare. `IS [NOT] NULL` tests
  every field. ORDER BY, GROUP BY, DISTINCT, `min` / `max`, CASE and
  COALESCE work on records; `to_json` and `row_to_json(record [,
  pretty])` render objects.
- **Composite columns.** `CREATE TABLE t (d doc)` stores records whose
  type is the column's. The column is `record` (type OID 2249) with the
  composite type's OID as its typmod in the definition encoding, so the
  table definition format is unchanged; pg_attribute reports the type's
  OID and typmod -1. Values are change-log value tag 57 (the record's type
  OID u32, a field count u8, then per field a built-in type OID u32, a
  typmod i32 and the value; never a record), validated on replay against
  the column type and every field's own checks. Replay also checks that a
  composite column's type is live and refuses to drop a type a live
  column, routine or cast uses. Domain and enum columns stay 0A000, a
  `record` column is 42P16 and an unknown type 42704. Base images
  (RSBASE) refuse composite columns.
- **Routines.** Composite parameters and results (pg_proc stores the
  type's OID); a SQL body may return a record or one column per field.
  A function with several OUT parameters is an anonymous record in an
  expression (`f()`, `(f()).a`, `(f()).*`). DROP TYPE of a type a
  column, routine or cast uses is 2BP01 (CASCADE is 0A000 here), also
  when another transaction is creating that dependent or committed it
  after the dropper's snapshot; a column, routine or cast naming a type
  another transaction is dropping is 40001 (PostgreSQL waits on the
  type's lock), so a dependent never outlives its type in the log.
- **PL/pgSQL variables.** `DECLARE p pt` and `DECLARE r record`;
  assignment, field assignment (a NULL composite becomes a row of NULLs),
  `SELECT ... INTO` a lone composite or record target from separate
  columns and RETURN of a composite. A record variable keeps the shape of
  the row it last took (Config.routine_records shapes per frame; 54000
  beyond); before its first row it is 55000.
- **User casts (S211).** `CREATE CAST (source AS target) {WITH FUNCTION
  f[(types)] | WITHOUT FUNCTION | WITH INOUT} [AS ASSIGNMENT | AS
  IMPLICIT]` and `DROP CAST [IF EXISTS] (source AS target) [CASCADE |
  RESTRICT]`, with CreateCast's checks: types exist (42704), are no
  pseudo-type (42809) and differ (42P17); the caller owns one of them
  (42501); no cast exists for the pair, built-in or user (42710); the
  function is a normal, non-set function of one to three arguments (the
  source type, int4, boolean) returning the target type (42P17); WITHOUT
  FUNCTION needs physically compatible built-in types (42P17; between
  different cell kinds 0A000 here). Casts are routine-catalog objects
  with MVCC versions (Config.casts) and pg_cast rows. Explicit,
  assignment and implicit coercion consult them before the built-in
  rules, as find_coercion_pathway does: WITH FUNCTION calls the function
  (passing the typmod and explicitness when it takes them), WITH INOUT
  converts through text and WITHOUT FUNCTION relabels; a cast of another
  context leaves no coercion path (no I/O fallback). DROP FUNCTION of a
  cast function is 2BP01 unless CASCADE drops the cast. regtype input
  resolves user type names.
- **ProjectSet.** Every set-returning call of a select list
  (generate_series, unnest, generate_subscripts, regexp_matches,
  regexp_split_to_table, jsonb_path_query, user set-returning routines),
  at the top of a target or inside an expression, runs once per input row
  (after aggregation in a grouped select list) and the calls are zipped as
  in PostgreSQL 10+: the longest decides the row count, exhausted calls
  yield NULL and a call with no rows contributes NULLs. Their values are
  chained in workspace cells (54000 when they do not fit). A call in
  WHERE, CASE, COALESCE or an aggregate's arguments is 0A000, as in
  PostgreSQL. `(f()).*` over a set-returning `f` runs it once for all
  its fields.
- **information_schema.** A composite column, routine result or
  parameter is `USER-DEFINED` with the type's schema and name as its
  udt (columns, routines, parameters); user_defined_types and attributes
  list composite types as native 18.7 does.
  `information_schema._pg_expandarray(anyarray)` is a select-list
  set-returning call returning the anonymous record (x, n): every element
  in storage order with its ordinal (PostgreSQL 18's unnest WITH
  ORDINALITY body; NULL yields nothing, an untyped literal is 42804).
  `(record).field` and `(record).*` follow a derived table's or CTE's
  anonymous record column to the target that computes it, as
  expandRecordVariable does, so pgjdbc's getPrimaryKeys shape
  `(result.KEYS).x` binds. pg_index.indkey is text here, not int2vector,
  so that query itself still needs the catalog's int2vector.

Durability: change-log ops 121 `create_cast` (payload: oid u32, source and
target type OIDs u32, function OID u32, context u8 `e` / `a` / `i`, method
u8 `f` / `i` / `b`) and 122 `drop_cast` (the OID), validated on replay
(method and context, function present for method `f` only, a live
function of one to three arguments taking the source and returning the
target, live composite types, one cast per pair, the function outliving
its casts); 123-124 stay reserved. Value tag 57 carries records (above);
58 stays reserved. Routine records (ops 60 / 80) may name composite type
OIDs, checked against the live types on replay. Existing records and the
table definition format are unchanged; base images (RSBASE) refuse casts,
composite columns and routines naming composite types.

Limits: Config.casts (4 cast versions; TableCapacity, 54000, beyond) and
Config.routine_records (4 record shapes per PL/pgSQL frame; 54000 beyond).
A record value fits one cell (Config.text_bytes; TextCapacity, 54000).

New SQLSTATE mappings: none. Used: 42846, 42809, 42703, 42804, 42P16,
42704, 22P02, 0A000, 2BP01, 42710, 42P17, 42501, 55000, 22023, 2200N,
54000, 40001.

Not covered (open):

- (Domain and enum table columns: the wave-6 domains lane; records of
  records, arrays of composite types and table row types: the records lane
  below.)
- `(ROW(1,'a')).*` on a constant row constructor works here where
  PostgreSQL raises XX000.
- DROP TYPE ... CASCADE over columns, routines or casts (0A000); field
  assignment in UPDATE (`SET d.body = ...`). (`FOR r IN SELECT` loops:
  wave 6, routines lane.)
- (S211's probe, a function returning a domain over NUMERIC(10,2), passes
  since wave 6: domain and enum types in routine signatures and PL/pgSQL
  are docs/SQL_DOMAINS.md's "Routines" section; PL/pgSQL conversions,
  signature typmods, CALL targets and regprocedure its "Routine leftovers"
  section.)
- A set-returning call nested in another one's arguments
  (`generate_series(1, generate_series(1, 3))`) is 0A000 where PostgreSQL
  stacks ProjectSet nodes. JSON set-returning functions (json_each,
  jsonb_array_elements, ...) and string_to_table do not exist yet.

## Wave 6: table row types, nested records, composite arrays (records lane)

`contract-sql-records` (tests/test_sql_records.sig) covers this section with
values in PostgreSQL text output, column names and type OIDs, exact errors
(the SQLSTATE through the error name), atomicity after a failure, replay
(every committed record is applied to a replica that must answer every
probe like the primary) and corrupted records that must fail closed. Every
expectation was checked against native PostgreSQL 18.7.

- **Table row types (S211 surroundings).** Every table, view, materialized
  view and partitioned table has a composite pg_type row (typtype `c`,
  category `C`, typrelid the relation, record_in) and an array type over it
  (`_name`, array_in); pg_class.reltype names it. Their OIDs are derived
  from the relation's OID (`src/core/sql/row_types.sig`: row type =
  relation + 2^29, array = relation + 2^30) instead of being taken from the
  OID counter, so existing OIDs, change records and catalog images stay
  byte-identical and old logs gain row types on replay. Allocated OIDs stay
  below 2^29 (TableCapacity, 54000) and replay refuses records naming OIDs
  there. A type name resolves to a table's row type wherever a composite
  type name does: casts (`ROW(...)::t`, `'(1,x)'::t`), column, parameter,
  result and variable types, regtype input (`t`, `t[]`, `_t`) and output,
  format_type and pg_typeof. CREATE TYPE / DOMAIN with a table's name is
  42710 as before.
- **Whole-row references.** A name no column binds that names a FROM item
  is its whole row (transformWholeRowRef: innermost query block first;
  42P09 when two items share it): `SELECT t FROM t`, `t.*` as a function
  argument or field operand, `(t).col`, `(t.*).col`; `ROW(t.*, 9)` expands
  the columns. A table's or view's whole row has its row type; a derived
  table's or CTE's is an anonymous record whose fields keep the column
  names. The column is named after the reference.
- **Table types in use.** A table type is a column type (stored as a
  record of that type), a parameter and result type (`RETURNS t`, `SETOF
  t`) and a PL/pgSQL variable type; `name%ROWTYPE` (a table's, view's or
  composite type's row type; 42P01 for none) and `table.column%TYPE`
  (42703 without the column), optionally schema-qualified, declare
  variables. DROP TABLE is 2BP01 while a column, routine, cast or composite
  field uses its row type (CASCADE over them 0A000). ALTER TABLE adding,
  dropping or retyping a column of a row type another table stores is
  0A000 (PostgreSQL refuses ALTER COLUMN TYPE the same way and reshapes
  stored values for ADD / DROP COLUMN); RENAME COLUMN works. A column may
  not contain its own table's row type, directly or nested (42P16).
- **Composite parameters and results.** `$n.field` and `$n[i]` parse in
  routine bodies; `(p).field` and `p.field` in SQL and PL/pgSQL bodies. A
  routine returning a composite or SETOF composite (or a table's row type)
  is one column per field in FROM: an inlined SQL body may give the field
  columns or one record column, other bodies yield a record per row that
  the scan spreads (a NULL record: NULLs); RETURNS TABLE / OUT columns may
  be composite. RETURNS SETOF composite from a SQL body or RETURN QUERY
  works in the select list too. SELECT ... INTO a composite variable takes
  the columns as its fields even from one record column (converted through
  its text, as PL/pgSQL's I/O coercion: 22P02 for a record into an integer
  field); SELECT ... INTO a `record` variable takes the row, a record
  column becoming a nested record field. CREATE CAST ... WITH FUNCTION over
  composite types works end to end (the S211 probe's composite half).
- **Nested records.** A record field may be a record (`ROW(ROW(1,2),3)`,
  CREATE TYPE fields naming composite or table row types, tables storing
  them, whole rows holding them, OUT parameters): its typmod is the
  composite type's OID (-1 anonymous). record_out quotes nested text in
  place and record_in parses nested fields from one scratch buffer, so the
  recursion keeps no buffer per level. Nesting is bounded by
  Config.record_depth (8 levels; StatementTooComplex, 54001, beyond) and
  checked without recursion when a value is built. In a row-wise
  comparison a pair of nested rows compares with the record operators
  (`ROW(ROW(1,2),3) = ROW(ROW(1,2),3)` is true); record_eq over anonymous
  records with an untyped field is 42883, and record_eq / record_cmp of two
  record values check their column counts and types at run time (42804).
  A nested row inside a row IN list stays 0A000 because
  `test_sql_row_membership` (evidence-pinned) still expects that;
  PostgreSQL answers it.
- **Arrays of composite values.** `record[]` exists (typmod: the element's
  composite type, -1 for an anonymous record): ARRAY[...] of records (row
  constructors take the first composite type; two different composite
  types are 42846), ARRAY(subquery), array_agg, `x::pt[]` (array_in with
  record_in elements; record[] converts explicitly only), `pt[]` columns,
  CREATE TYPE fields and ALTER TYPE attributes, subscripts and slices,
  `= ANY`, comparisons, array functions and `||` (keeping the composite
  type), to_json, unnest in the select list and in FROM (one column per
  field for one composite array, WITH ORDINALITY). pg_typeof, RowDescription,
  pg_attribute and information_schema.columns (`ARRAY`, `_pt`) name the
  array type (a composite type's array OID is its OID + 1, a table's is
  derived as above).
- **record_image operators.** `*= *<> *< *<= *> *>=` compare two records'
  binary images as rowtypes.c does: by-value types as unsigned Datums
  (sign-extended integers, float bits), fixed-length ones bytewise in
  memory order (interval, timetz, uuid, macaddr, point, box), varlena ones
  bytewise then shorter first (text, bytea, bit strings, inet, numeric in
  PostgreSQL's short or long digit format), NULLs last. Equality compares
  the stored bytes of every field type; ordering a field whose image is not
  modelled (jsonb, arrays, ranges, records) is 0A000. Two row constructors
  stay row-wise (42883 for scalar operands).
- **ALTER TYPE on composite types.** ADD ATTRIBUTE, DROP ATTRIBUTE [IF
  EXISTS], ALTER ATTRIBUTE ... [SET DATA] TYPE (several comma-separated,
  applied in order), RENAME ATTRIBUTE ... TO, RENAME TO (the array type is
  renamed too), OWNER TO (grants follow) and SET SCHEMA, with PostgreSQL's
  errors (42701, 42703, 42P16, 42P07 / 42710, 42501, 42809 for a table,
  42P01 / 42704 for none). CASCADE / RESTRICT are accepted; typed tables
  (CREATE TABLE OF) do not exist here. Each change is a new catalog version
  of the type under its OID.

Durability: value tag 49 carries a record with record fields (each a
composite type OID with that OID as its typmod, or 2249 with -1, holding
NULL, a flat tag-57 record of that type or another tag-49 record),
decoded with an explicit stack into one output; flat records keep tag 57.
Arrays of records use value tag 21 with element type 2249 (NULLs and
tag-57 / tag-49 records); a record's array field holds flat records only,
which V.validate requires of stored values (0A000 otherwise), so decoding
never recurses beyond two fixed levels. ALTER TYPE writes ops 71 + 70 (drop
and re-create the object version); replay checks a dropped composite
type's users only at the end of the record, so a re-created version keeps
them. Composite fields (including record[] fields, type 2287 with the
element's OID as typmod) must name live composite or row types. No new op
or object kind was needed (113-114 and 123-124 stay reserved); value tag
50 stays reserved. Existing records, the table definition format and
catalog images are unchanged.

New Config constant: `record_depth` (8). New SQLSTATE mapping: 42P09
(AmbiguousAlias). Used: 42P09, 42P16, 42P01, 42P07, 42701, 42703, 42704,
42710, 42804, 42809, 42846, 42883, 2BP01, 22P02, 0A000, 54000, 54001,
42501, 3F000.

Not covered (open):

- PostgreSQL rewrites stored values when ALTER TABLE adds or drops a
  column of a row type another table stores, or when ALTER TYPE adds or
  drops an attribute of a stored type; both are 0A000 here.
- A record nests at most 8 levels; an array of records inside a record
  holds flat records only (0A000 when storing deeper structures).
- A whole-row reference to the null-extended side of an outer join is a
  row of NULLs here, where PostgreSQL gives NULL (its `IS NULL` agrees).
- `(ROW(1,'a')).*` expands the anonymous record where PostgreSQL raises an
  internal error (XX000), which is not copied.
- Typed tables (CREATE TABLE OF) are not provided. (`variable.*` and
  FOR r IN query loops: the routines lane below.)
- record_image ordering over jsonb, arrays, ranges and nested records.
- Composite attributes carry no collation (COLLATE on an ALTER TYPE
  attribute is 0A000).
- S211's probe also needs a NUMERIC domain (domains lane).
## Wave 6: PL/pgSQL completeness, routine leftovers, rules and views (routines lane)

`contract-sql-plpgsql` (tests/test_sql_plpgsql.sig) runs every statement
through the PostgreSQL wire over store connections and compares type
OIDs, rows, command tags, SQLSTATEs and notifications with responses
recorded from native PostgreSQL 18.7 (checked against native PostgreSQL
18.7, statement by statement); after each step the replica, fed every
committed change record, answers the section's probe like the primary.

- **refcursor (OID 1790).** A type of its own with text storage (array
  2201): input and output as text, no comparison or ordering operators
  (42883), strings by I/O conversion only (explicit from text, assignment
  to text), `refcursor || text`, table columns, parameters and results.
  Table values are ordinary text cells in the change log (value tag 56 is
  not needed and stays reserved).
- **Cursors.** `name refcursor`, bound `name [NO] SCROLL CURSOR [(arg
  type, ...)] FOR | IS query`, `OPEN unbound [[NO] SCROLL] FOR query | FOR
  EXECUTE command [USING ...]`, `OPEN bound [(args)]` (positional or `name
  := / => value`; 42601 for missing, extra or unknown arguments, and for
  FOR on a bound or none on an unbound cursor), `FETCH [direction {FROM |
  IN}] cursor INTO targets` (NEXT, PRIOR, FIRST, LAST, ABSOLUTE n,
  RELATIVE n, FORWARD, BACKWARD; n an expression; a FETCH that could
  return several rows is 0A000), `MOVE [direction] cursor` (also ALL and
  counts), `CLOSE cursor` and `UPDATE / DELETE ... WHERE CURRENT OF
  cursor_variable`. A PL/pgSQL cursor is a session portal: OPEN runs the
  query as a statement of the routine and keeps its rows in the shared
  cursor pool (Config.cursors, Config.cursor_rows), named after the
  variable's value or a new `<unnamed portal N>` (the session's counter,
  as PostgreSQL's CreateNewPortal), which the variable then holds. The
  client can FETCH / MOVE / CLOSE it in the same transaction, a function
  can FETCH from a cursor the client DECLAREd, pg_cursors lists them, a
  name in use is 42P03, a NULL variable 22004, a closed portal 34000 and a
  backward step of a NO SCROLL cursor 55000. Portals close at the end of
  their transaction; a portal opened inside a block whose EXCEPTION
  handler catches an error closes with it (PostgreSQL's subtransaction
  abort). FETCH assigns like PostgreSQL's exec_move_row: a lone record
  variable takes the whole row and its shape, otherwise columns go to the
  targets in order, missing ones NULL and extra ones ignored; no row
  leaves NULLs. FOUND and GET DIAGNOSTICS ROW_COUNT are the rows fetched
  or moved over. A cursor whose query is a simple single-table scan keeps
  its rows' rowids, so WHERE CURRENT OF works as for DECLARE.
- **Loops.** `FOR record | scalar, ... IN query LOOP`, `FOR ... IN EXECUTE
  command [USING ...] LOOP` and `FOR record IN bound_cursor [(args)] LOOP`
  (an unbound cursor is 42601; the loop variable is a new record variable
  and the cursor variable names the portal while the loop runs). The
  query runs once into an unnamed portal (visible in pg_cursors, as in
  PostgreSQL) that the loop reads row by row; the targets keep the last
  row and FOUND tells whether any came. In a procedure the portal outlives
  COMMIT and ROLLBACK inside the loop (PostgreSQL holds pinned portals).
  `FOREACH target [SLICE n] IN ARRAY expression LOOP`: elements in storage
  order, or n-dimensional slices (lower bounds 1); NULL is 22004, a
  non-array 42804, a slice into a non-array variable 42804, an element
  into an array variable 42804 and n past the dimensions 2202E. EXIT /
  CONTINUE with labels work in every loop.
- **`variable.*`.** A row-typed or composite PL/pgSQL variable's `r.*`
  and a trigger's `NEW.*` / `OLD.*` expand to their fields in a select
  list (SELECT INTO, RETURN QUERY, PERFORM, INSERT ... SELECT, derived
  tables) and in INSERT VALUES rows, as PostgreSQL expands them. A
  `record` variable's `r.*` is 42809 (PostgreSQL passes it as an
  unregistered record type) and a scalar's 42P01. `SELECT t.*` without
  FROM is 42P01 (only `SELECT *` is 42601).
- **Queries that lock rows.** `SELECT ... FOR UPDATE / SHARE` in PL/pgSQL
  (SELECT INTO, OPEN, FOR) runs on the row-locking select path as a
  top-level SELECT does (it was 0A000); STRICT gives P0002 / P0003.
- **RAISE and ASSERT.** RAISE SQLSTATE and USING ERRCODE take any
  five-character code of digits and upper-case letters (42601 otherwise);
  a code no engine error has is raised as itself (error.RaisedCondition,
  reported through Database.raisedState() / Connection.raisedState() on
  the wire) and caught by `WHEN SQLSTATE 'code'`, its class (`SQLSTATE
  'AB000'`, `data_exception` for 22xxx) or OTHERS. USING ERRCODE is
  evaluated when the RAISE runs (a variable works; an unknown name is
  42704 then, as in PostgreSQL). `RAISE SQLSTATE '...' USING MESSAGE`
  works. `plpgsql.check_asserts = off` skips ASSERT.
- **Declarations.** `variable%TYPE`, `table.column%TYPE` and
  `schema.table.column%TYPE` (42P01 / 42703 when missing), `name ALIAS
  FOR $n | variable` (42704 for a missing parameter), and assignment that
  keeps the target's typmod (a value too long for varchar(n) is 22001 as
  in PostgreSQL; it was truncated).
- **LANGUAGE internal.** `CREATE FUNCTION / PROCEDURE ... LANGUAGE
  internal AS 'symbol'` for about 150 of PostgreSQL's built-in symbols
  (arithmetic and comparison of int2 / int4 / int8 / float4 / float8 /
  numeric, text functions, now(), ...): pg_proc reports language 12 and
  the symbol as prosrc; each runs as the SQL body it stands for, bound
  with the routine's own parameter types. An unknown symbol is 42883 and
  an inline SQL body 42P13. PostgreSQL does not check the C function's
  signature (a mismatch reads garbage there; here the body is bound with
  the declared types).
- **Schema privilege.** A non-superuser creating a function or procedure
  needs CREATE on its schema, public included (42501; PostgreSQL 15+
  grants none on public to PUBLIC).
- **Deferred triggers behind RETURNING.** An autocommit INSERT / UPDATE /
  DELETE with RETURNING whose rows leave deferred constraint-trigger
  events fires them at commit above its staged rows and returns them (it
  was 0A000).
- **ALTER VIEW.** `ALTER VIEW [IF EXISTS] v RENAME TO n`, `RENAME [COLUMN]
  a TO b`, `ALTER [COLUMN] c SET DEFAULT e | DROP DEFAULT`, `SET SCHEMA
  s` and `SET (check_option = local | cascaded,
  security_barrier [= bool], security_invoker [= bool]) / RESET (...)`
  (OWNER TO is the privileges lane's, wave 6);
  `CREATE VIEW ... WITH (...)` takes the same options and ALTER TABLE
  accepts RENAME, column defaults and SET SCHEMA on a view. A table is
  42809, an unknown option or a bad value 22023, a taken name 42P07; SET
  SCHEMA into or out of a temporary schema is 0A000 (even pg_temp to
  itself, as PostgreSQL's CheckSetNamespace). View column defaults fill columns an INSERT through the view leaves out and
  its DEFAULT items (PostgreSQL's rewriteTargetListIU; INSERT ... SELECT
  keeps the base defaults here). pg_class.reloptions shows the options
  (`{check_option=local,security_barrier=true}`), pg_views.viewowner the
  owner. security_barrier is stored only (it changes plans, not results,
  here); security_invoker is stored and reported.
- **Rule actions.** NOTIFY actions (`DO ALSO | INSTEAD NOTIFY channel [,
  'payload']`) run once per statement whatever rows it changed, as
  PostgreSQL runs a utility action unconditionally; a rule with WHERE
  cannot have one (42P17). RETURNING in a non-INSTEAD action is 0A000 at
  CREATE RULE. LISTEN / NOTIFY live in ZPM (docs/SQL_TX_SESSION.md), so
  RAMSQL needs nothing new for them.

Durability: change-log op 125 `view_options` (oid u32, check_option u8,
view flags u8: 1 security_barrier set, 2 its value, 4 security_invoker
set, 8 its value) after the definition of a view with security_barrier
or security_invoker set; other views keep op 115 byte for byte. An op-12
view redefinition may change the view's namespace (SET SCHEMA): replay
checks the schema is live and the name free there. Routine records (ops
60 / 80) gain language 3 (internal), validated on replay against the
symbol table. Op 126 and object kinds 125-126 stay reserved; value tag
56 stays reserved. No table definition format change.

New SQLSTATE mappings: 42P11 (InvalidCursorDefinition, an OPEN of an
INSERT / UPDATE / DELETE without RETURNING) and RaisedCondition (the
raised code). Used: 34000, 42P03, 22004, 55000, 0A000, 42601, 42804,
2202E, P0002, P0003, P0004, 42704, 42883, 42P13, 42501, 22001, 22023,
42809, 42P07, 42P17, 3F000.

Not covered (open):

- A lock wait after a COMMIT inside a procedure still fails with 55P03
  (docs/SQL_PROC_TX.md): blocking would need the CALL to resume after its
  last COMMIT, that is a saved interpreter state (variables, the position
  inside nested blocks, loops and handlers, and the CALL stack) that the
  re-delivered statement continues from. The interpreter walks the body
  text recursively, so that needs a resumable interpreter.
- Referential actions still run while the parent rows change, so the
  referencing table's BEFORE triggers fire before the parent's later
  BEFORE ROW triggers and its AFTER ROW triggers (PostgreSQL runs the
  action of each parent row from its after-trigger queue, by trigger name
  among the parent's AFTER ROW triggers). The AFTER events' order already
  matches. Moving the actions into the after-trigger queue changes where
  their lock waits and the foreign-key checks happen in every DML path.
- Rule SELECT actions and RETURNING in INSTEAD actions stay 0A000 (a
  statement's result would need several row sets, or the action rows
  collected across the per-row action runs), and an action still runs
  once per row where PostgreSQL runs it once joined with all the original
  rows.
- A view another view reads cannot be renamed, moved or have its columns
  renamed (0A000): views keep their stored text. security_invoker does
  not change whose privileges the base relations are checked with.
  reloptions list the options in a fixed order with values true / false
  (PostgreSQL keeps their order and spelling).
- An OPEN without SCROLL / NO SCROLL is scrollable unless its query has
  no FROM or locks rows (PostgreSQL asks the plan); a FOR loop's portal is
  NO SCROLL.
- FOREACH over arrays of composite types. `t.*` of a FROM table when a
  PL/pgSQL variable has the same name reads the table (PostgreSQL's
  variable_conflict = error makes that 42702).

## Not covered (open)

- INSTEAD OF triggers, automatically updatable views, rule actions, SQL
  in trigger functions and in functions called from expressions,
  data-modifying and multi-statement SQL bodies called from an
  expression, RETURN QUERY and CALL from a function run as nested
  statements (wave 4 nested-stmts lane, docs/SQL_NESTED_STATEMENTS.md,
  which lists what stays open).
- RETURNS record without OUT parameters and polymorphic types remain
  open (cursors, FOREACH, FOR over queries, %TYPE and %ROWTYPE: wave 6
  above; record values and record variables: the composite lane above).
- COMMIT / ROLLBACK where PostgreSQL allows them work through the store
  (docs/SQL_PROC_TX.md); a lock wait after one fails instead of waiting.
- A SQL body is validated under the session's settings, not the
  routine's SET clauses (PostgreSQL applies them at CREATE).
- A SQL function whose query body calls itself exceeds the inlining
  capacity (Config.subqueries, 54000).
- RAISE DEBUG .. WARNING reach the client as notices and RAISE
  EXCEPTION carries its USING fields (docs/SQL_MESSAGES.md); since wave 6
  RAISE takes any five-character SQLSTATE (above). The internal query and
  position (`q`, `p`) of an error in a routine statement are not sent.
- pg_rules shows a WHERE qualification as written, where PostgreSQL
  deparses it (`(old.id < 3)`); overload resolution is a simplified form
  of PostgreSQL's (exact > implicit, untyped literal prefers text).
- A recursive SQL function cannot be created (its own body does not bind
  yet, as in PostgreSQL); recursion goes through PL/pgSQL.
- User functions are 0A000 in detached reads (ReadContext).
- Statement-level triggers of data-modifying WITH entries do not fire;
  BEFORE STATEMENT triggers fire again when a parked statement resumes.

Pending native verification: everything in the contract beyond the four
oracle programs, in particular the error codes of definition checks,
pg_proc / pg_trigger / pg_rewrite / pg_rules contents, the AFTER-trigger
and statement-trigger timing, rule qualification semantics and the
CALL/DO restart on a lock wait.
