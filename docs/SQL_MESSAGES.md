# Client messages (B11 wave 6, messages lane)

PostgreSQL clients see PostgreSQL's own ErrorResponse and NoticeResponse
fields, not engine error names. Engine errors stay payload-free Sig error
values; a per-statement diagnostics record carries what PostgreSQL sends.
Everything here is checked against native PostgreSQL 18.7 by
`contract-sql-messages` (`tests/test_sql_messages.sig`, programs in
`tests/sql_conformance/messages_programs.sql`, recorded by
`tests/sql_conformance/record_messages.py` into
`tests/sql_messages_oracle.sig`), byte for byte on the wire.

## Raising a described error (API for every lane)

`src/core/sql/messages.sig` defines the record (`Report`), a chainable
`Builder` and the notice type. A raise site describes its error in the same
line it returns it.

In the engine (`Database`, `*Self`):

```zig
return self.raiseWith(error.TableExists).message("relation \"{s}\" already exists", .{name}).raise();
return self.raiseWith(error.PrimaryKeyViolation)
    .message("duplicate key value violates unique constraint \"{s}\"", .{constraint})
    .detail("Key ({s})=({s}) already exists.", .{ columns, values })
    .schema(schema).table(table).constraint(constraint).raise();
```

Builder methods: `message`, `detail`, `hint` (formatted, `std.fmt` syntax),
`schema`, `table`, `column`, `datatype`, `constraint`, `field(.context, ..)`
(plain bytes), `position(byte_offset)` (into the statement text the engine
runs; ignored while a nested routine statement is bound), `state("XXXXX")`
(a SQLSTATE other than the error's own mapping) and `raise()` (returns the
error). `self.amendFailure(err)` adds fields to an existing description of
`err` (a caller naming the table of an error a callee described).

Elsewhere:

- Binder (`binder.sig`): `fail(context, err)` and `failAt(context, err,
  identStart(ident))` (with the statement position, dropped for text
  appended by view or policy expansion); `amendAt` adds a position to an
  error a callback described.
- Evaluation (`expr.sig`, `dml.sig`, `value.sig`, `functions_eval.sig`):
  `ctx.session.report` (`?*messages.Report`) is set for every statement;
  `report.begin(err).message(...)`. `report.namespace = table.namespace`
  lets the Database fill the schema name.
- Const queries (privilege checks): `self.denied(format, args)`.
- Store (`store.sig`): `self.described(error.X, format, args)`.

Notices: `self.notice(.notice).message(...).detail(...).send()` (levels
`debug`, `log`, `info`, `notice`, `warning`; SQLSTATE 00000, or 01000 for a
WARNING, unless `.state(...)` says otherwise). The binder queues the ones
its decisions imply (IF [NOT] EXISTS skips) with `skipNotice`; they are
sent once the statement is bound.

Rules for raise sites:

- Describe with PostgreSQL's exact text (check it against native 18.7).
- A site that catches an engine error and carries on should leave no
  description behind (`self.messages.reset()`); the codec uses a record only
  when it describes the error that reached it, so a stale record of a
  different error is harmless.
- Keep big buffers off the stack: the record formats into the Database's
  storage, and a value's text output uses `report.scratch`
  (`message_scratch`). Put the describing code in a `noinline` function
  called from the raise site, and do not wrap a hot or recursive function
  (casts, input functions, evaluation) to describe its errors: the extra
  frame lies on the statement -> executeQuery -> sourceRows -> catalog
  view path that the 4 MiB stack gate measures (it already needs between
  3968 and 4096 KiB in Debug on main).

## Wire format

`src/db/postgres.sig` writes ErrorResponse from the record when it
describes the error (`Store.Connection.errorReport`), in PostgreSQL's field
order: S, V, C, M, D, H, P, p, q, W, s, t, c, d, n. The server's F, L and R
(source file, line and routine) are not sent. Without a record, M is the
error's fixed PostgreSQL text where it always reads the same (`fixedMessage`:
25P02 current transaction is aborted..., division by zero, ...) and the
engine error name otherwise.

Positions: the engine records a byte offset into the statement text it
ran; the codec turns it into PostgreSQL's 1-based character position in
the client's query string (a statement of a multi-statement simple Query
counts from the start of the whole string; the extended protocol counts in
the prepared statement's text, and a position after the first interpolated
parameter is dropped). A statement the engine ran without its `;` whose
error is at end of input reports `syntax error at or near ";"`, as gram.y
does. Text the statement scanner rejects (unbalanced parentheses, an
unterminated quote) is parsed whole, so the parser's message and position
apply.

Notices: every notice of a statement is sent in order before its
CommandComplete (after the RowDescription of a query, as PostgreSQL
describes rows before running them), with D, H and W. `client_min_messages`
filters when a notice is raised.

## Capacities (Config)

| Constant | Default | Meaning |
|---|---|---|
| `message_bytes` | 2048 | Bytes of the running statement's error description (message, DETAIL, HINT, CONTEXT and object names together), of one notice being built, of the binder's pending notices and of the DROP ... CASCADE list. |
| `notices` | 16 | Notices a session queues per statement (and pending binder notices). |
| `notice_bytes` | 4096 | Text bytes of those notices. |

A field that does not fit is cut at a UTF-8 boundary and notices past the
queue are dropped: a diagnostic never fails a statement. RAISE ... NOTICE
texts longer than a text value (`text_bytes`) are cut the same way (RAISE
EXCEPTION texts keep failing with 54000, as before).

## What is converted

- Syntax: `syntax error at or near "x"` / `at end of input` with position;
  scan.l's `unterminated quoted string`, `unterminated quoted identifier`,
  `unterminated dollar-quoted string`, `unterminated /* comment`.
- Undefined objects: `relation "[s.]t" does not exist` (position),
  `column "c" does not exist` / `column t.c does not exist` with the fuzzy
  HINT (errorMissingColumn's Levenshtein rule, one or two candidates),
  `missing FROM-clause entry for table "x"`, `column reference "c" is
  ambiguous`, `column "c" of relation "t" does not exist` (INSERT / UPDATE
  targets), `function f(integer, text) does not exist` and `operator does
  not exist: text - integer` with PostgreSQL's HINT.
- Constraints: unique (`Key (a, b)=(1, 2) already exists.`, primary keys,
  UNIQUE constraints and unique indexes, deferred checks), NOT NULL
  (`Failing row contains (...)`, values cut at 64 bytes), CHECK, foreign
  keys (insert/update and update/delete, RESTRICT), exclusion; schema,
  table, column and constraint fields as native.
  `check constraint "c" of relation "t" is violated by some row`, `column
  "c" of relation "t" contains null values` (constraints added over rows),
  `there is no unique constraint matching given keys for referenced table`.
- Bad input: `invalid input syntax for type T: "x"` (integers, numeric,
  floats, boolean, uuid, date/time types, money, network types, bytea,
  pg_lsn, xid8) with the literal's position when it is bound,
  `value "x" is out of range for type T`, `"x" is out of range for type
  double precision`, `date/time field value out of range: "x"`, `value too
  long for type character varying(n)` / `character(n)`, `numeric field
  overflow` with its DETAIL, `smallint/integer/bigint out of range` (casts
  and stored values), `division by zero`, square root and logarithm
  domain errors, `a negative number raised to a non-integer power ...`,
  `zero raised to a negative power is undefined`.
- Privileges: `permission denied for table / view / materialized view /
  sequence / function / procedure / schema` (schema with position) and
  `for database d`; `must be owner of table t`.
- Already exists / does not exist, with the IF [NOT] EXISTS NOTICEs:
  relations (tables, views, materialized views, sequences, indexes; DROP's
  kind-specific texts and `"v" is not a table` with its HINT), schemas,
  columns, constraints, roles, types and domains, functions and
  procedures (with argument types), triggers, policies, rules, duplicate
  column definitions, savepoints.
- Roles: `current user cannot be dropped`, `session user cannot be
  dropped` (55006), `cannot drop role r because it is required by the
  database system` and `role "r" cannot be dropped because some objects
  depend on it` (2BP01; its DETAIL lines are not built yet).
- Dependencies: DROP TABLE / VIEW / SCHEMA / COLUMN without CASCADE
  (`cannot drop ... because other objects depend on it`, every dependent in
  DETAIL, HINT); with CASCADE one NOTICE (`drop cascades to view v`, or
  `drop cascades to N other objects` with the list in DETAIL).
- Transactions: 25P02 aborted block, 25P01 / 25001 notices, `SAVEPOINT /
  RELEASE SAVEPOINT / ROLLBACK TO SAVEPOINT / COMMIT AND CHAIN can only be
  used in transaction blocks`, `savepoint "x" does not exist`, `cannot
  execute CREATE TABLE in a read-only transaction`, `could not obtain lock
  on row in relation "t"` / `on relation "t"` (NOWAIT), `canceling statement
  due to lock timeout` / `statement timeout`, `deadlock detected` with its
  HINT, `could not serialize access due to concurrent update` and the
  SERIALIZABLE `read/write dependencies` failure with reason and HINT.
- PL/pgSQL: RAISE EXCEPTION / RAISE condition / SQLSTATE / ASSERT with every
  USING field and CONTEXT; RAISE DEBUG / LOG / INFO / NOTICE / WARNING as
  notices with CONTEXT, filtered by `client_min_messages`; an uncaught error
  in a routine statement carries its CONTEXT; SQLERRM and GET STACKED
  DIAGNOSTICS see the described message and fields.
- The privileges lane's 01006 / 01007 warnings and role NOTICEs, the
  text lane's 42622 identifier truncation NOTICE and the collations lane's
  NOTICEs (42710 IF NOT EXISTS skips, REFRESH VERSION, DROP ... IF EXISTS)
  and version-mismatch WARNING go through the same queue. A parse-time notice (`NoticeBuilder.parseTime()`, the 42622 one)
  is sent before a query's RowDescription, as PostgreSQL sends it while
  parsing.

## Not converted (fixed text or engine name)

- DETAIL of a deadlock (process and transaction ids) and the CONTEXT of a
  lock wait (`while updating tuple (0,1) ...`): ZPM has neither.
- Internal query and position (`q`, `p`) of errors in routine statements.
- `type "x" does not exist`, malformed array / range / record literals,
  JSON input errors, the DateStyle HINT of a date field overflow.
- Statement position of an operator error.
- The DETAIL of DROP ROLE / DROP OWNED 2BP01 (`owner of table t`,
  `privileges for table t`, ...): `roleDependents` in sql.sig is where
  the list would be built, in pg_shdepend's order.
- Dependencies through types, function defaults and other non-relation
  objects (the engine does not track them), TRUNCATE of a referenced table.
- Messages of COPY rows (CONTEXT `COPY t, line n`), of the large-object,
  XML, JSON path, text-search and geometry functions, and other errors not
  listed above: they keep their fixed text or the default text below.
- MySQL and TDS texts: those sessions keep their codes and receive no
  PostgreSQL notices.

An engine error that reaches the codec undescribed is never shown by its
engine name (B12 wave 7, `defaultMessage` in postgres.sig): it carries
PostgreSQL's generic text for its condition, and a program limit (54000,
54001, 53200) names the server capacity (Config field) it hit, for
example `value is too long for this server (capacity "text_bytes")`.
