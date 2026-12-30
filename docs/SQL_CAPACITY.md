# SQL capacities: runtime write sets, snapshot intervals and fair shares

The [projection result-stream candidate](SQL_RESULT_STREAMING.md) makes the
result-row budget a batch size for eligible PostgreSQL direct projections.
Other query shapes retain their materialized result/workspace limits. Streaming
snapshots also join the interval-reclamation points and prevent row compaction
until closed; they do not copy a table or allocate storage per returned row.

B12 wave 7, capacity lane. Contract: `contract-sql-capacity`
(`tests/test_sql_capacity.sig`). No change-record format changed: the lane
uses none of its assigned operation numbers (123-124).

Every capacity of the engine is a `Config` field (`src/core/sql/types.sig`)
or a caller-bound runtime budget. Going past one returns a SQLSTATE and
changes nothing: 54000 (program_limit_exceeded), 54001 (statement too
complex) or 53200 (out of memory: write sets, row locks, transactions,
savepoints, version slots). This page covers the three mechanisms added in
wave 7. RAMSQL's `CAPACITY.md` lists every limit of the server with its
production value.

## Runtime write sets (`Config.external_write_sets`)

A transaction's write set records every row version it created or marked
deleted, and every catalog version it changed. Before wave 7 each of the
`Config.transactions` slots held an inline array of `Config.tx_writes`
entries, fixed at build time (RAMSQL: 4,096), so `UPDATE`, `DELETE` or `COPY`
over more rows than that failed with 53200 however many rows the server was
started with.

With `external_write_sets = true` the caller binds the write sets at run time:

```zig
const budget: DB.WriteSetBudget = .{ .entries = 4096, .bulk_entries = 80_000, .bulk_count = 2 };
const bytes = try DB.writeSetBytes(budget);        // 12 bytes per entry
try db.bindWriteSets(region[0..bytes], budget);    // no transaction active
```

- Every slot owns `entries` entries.
- `bulk_count` shared slices of `bulk_entries` serve transactions that
  outgrow their own. A transaction that fills its slice moves into a free
  bulk slice (its entries are copied; positions stay valid) and keeps it
  until it ends.
- When no bulk slice is free, or the bulk slice is full too, the write is
  `WriteSetCapacity` (53200) and the statement rolls back.
- `writeSetCapacity()` reports the largest transaction the binding allows.
  Unbound write sets reject every write.
- The region and the database must stay in place while bound. The region
  must not overlap the database or its other bound storage
  (`InvalidParameterValue` otherwise).

`Config.tx_writes` still sizes the inline write sets when the option is off,
and replay's large-object page overlay. A transaction that writes large-object
pages therefore stays within `Config.tx_writes` entries (53200 beyond). A
prepared transaction restored at startup needs a write set as large as the
one that prepared it.

A record can now hold more rows than `Config.tx_writes`. With
`external_write_sets` the replay validation overlay (`ReplayScratch`) is
therefore caller-bound too:

```zig
const bytes = try DB.replayScratchBytes(entries);   // largest record's rows
try DB.bindReplayScratch(&scratch, region[0..bytes], entries);
```

Size `entries` for the largest transaction and the largest table, because an
ALTER TABLE rewrite record lists every row of its table. The overlay takes 48
bytes per entry, at least `4 x entries` entries, rounded up to a power of two.
An unbound overlay rejects every record with WorkspaceCapacity rather than
validating nothing. The inline overlay, sized from `tx_writes`, is also
smaller than an ALTER rewrite record of a table with more than about
`2 x tx_writes` rows. That follows from the code; it was not reproduced.

## Runtime cursor pool (`Config.external_cursors`, LIM-14)

DECLARE and PL/pgSQL `FOR ... IN query` loops materialize their rows into a
pool shared by every session. Before wave 7 this pool held `Config.cursor_rows`
rows inline: RAMSQL used 1,024, so a loop over more rows failed with 54000.
With `external_cursors = true` the caller binds the rows, their rowids and the
pool's value area at run time:

```zig
const bytes = try DB.cursorBytes(rows);
try db.bindCursorMemory(region[0..bytes], rows);   // no cursor open
```

An unbound pool refuses every DECLARE (54000). `Config.cursors` still bounds
the number of open cursors, and the fair shares below apply to the rows.

## Reclamation by snapshot intervals (RB-13, RB-21)

A committed dead version lived over `[creation csn, deletion csn)`. A
snapshot at csn `s` sees it exactly when `creation <= s < deletion`.
`snapshotPoints` collects every snapshot a live reader can still read at:

- running statement bodies;
- parked statements;
- COPY FROM between messages;
- large-object descriptors;
- REPEATABLE READ and SERIALIZABLE transaction snapshots.

A version is reclaimed when no point falls inside its lifetime
(`storage.Horizon.sees`), not only when it died before the oldest snapshot.
`horizon()` (the oldest point) now derives from the same list, so a new kind
of held snapshot is added in one place.

The effect: one long REPEATABLE READ snapshot, such as pg_dump's, keeps exactly
the versions it can see. Every later version of a hot row that no snapshot
can see is reclaimed as before, so writers keep working. PostgreSQL bloats in
this case instead of failing. Before wave 7 the 8,093rd update of a
100-row table failed with 53200 (VersionCapacity) for every writer until the
snapshot ended.

The same rule reclaims catalog-object versions: comments, grants, roles and
policies (`CatalogObjects.vacuumIntervals`, `allocateAt`). Churn under an open
snapshot no longer exhausts `Config.catalog_objects`.

Large-object pages keep the oldest-snapshot rule.

## Fair shares of database-wide pools (`Config.pool_reserve_divisor`, RB-15)

Row locks (`row_locks`, per transaction), advisory locks (`advisory_locks`, per
session) and cursors with their materialized rows (`cursors`, `cursor_rows`,
per session) are shared by every session. With `pool_reserve_divisor = N`,
`pool / N` entries are kept back. Once no more than that many are free, a
holder that already has that many gets the pool's error instead of taking the
rest:

- row locks: `LockCapacity` (53200);
- advisory locks and cursors: `SessionCapacity` (54000).

A single client still reaches about `(1 - 1/N)` of each pool, and a client
holding less than its share is never refused while reserved entries remain.

The default is 0, which disables the reserve and keeps the exact pool limits
for embedded, single-client callers. RAMSQL sets 4.

The NOTIFY queue keeps PostgreSQL's model: a bounded queue, read at each
listener's own position. A listener that stops reading makes NOTIFY fail with
54000 once the queue is full. PostgreSQL has the same failure, at 8 GB.
`notify_queue` sizes it.

## Correlated subqueries and the query workspace (planner lane)

A correlated subquery is planned so that its cost does not grow with outer
rows times inner rows (docs/SQL_PLANNER_FORMS.md): it runs once per
statement keyed by its correlation columns, or once per distinct key, or
through an index on the correlation key. The keyed rows and memos live in
the statement's query workspace (`work_rows`). When they do not all fit,
the block holds the rows of one class of its keys at a time and is run
again when an outer row brings a key of another class (class mode): the
work is classes x the block's cost when outer rows arrive in key order,
and nothing fails. 54000 (WorkspaceCapacity, with a message naming the
workspace) is left for a class of one key that does not fit, a block
whose own scratch does not fit, and the few shapes class mode cannot run;
those may read their tables whole for 16 outer rows per subquery and
statement (`Exec.decor_rescans`) before failing. An equi-join stage never
fails for want of room for its hash table: when its inner rows fit the
workspace neither hashed nor sorted by key it runs in passes over a part
of them at a time (passes x (outer + inner) rows of work); 54000 is left
for a join's output that does not fit, or the inner rows of one key. The
other planner limits (four key pairs per decorrelated block, eight
enclosing columns and a bounded share of the workspace per key memo, four
statement constants, four blocks in class mode) fall back to the written
form and never fail a statement.

## Query blocks and WITH queries per statement

`Config.subqueries` (16 by default; RAMSQL builds with 32) bounds the
plans a statement binds to, and `Config.ctes` (4 by default; RAMSQL 16)
its WITH queries. Both are arrays in the statement workspace, sized when
the server is built. One plan each is taken by the statement itself and
by every WITH query, derived table and subquery, whatever it does, and by
every set operation and each of its branches: a UNION of n branches is
2n - 1 blocks, so each further branch takes two. A scalar subquery that
only reads a WITH query is a block of its own, so sixteen WITH queries
each read through a scalar subquery are 33 blocks.

A statement may be *written* in twice as many blocks as it may hold plans
(`types.queryBlocks`): the parser gives every written block one of its
parsed blocks, the binder gives every bound block a plan and takes one
back when an uncorrelated scalar or EXISTS subquery over base tables is
identical to one bound earlier in the statement (both read one plan). So
a subquery written N times is two plans and N + 1 written blocks. A
decorrelated block is the one block its subquery already was; its written
form and its class of rows live in the query workspace, not in a plan.

Going past a limit is 54001 (StatementTooComplex) with a message naming
it, before anything runs:

    the statement is written in more than N query blocks (twice the
    subqueries limit): the statement, each WITH query, derived table,
    subquery, set operation and set-operation branch is one

    the statement has more than N query blocks (the subqueries limit):
    ...

    the statement has more than N WITH queries (the ctes limit)

What the limits cost. Measured with a server's configuration (8 columns,
48 projection columns, 8 relations, 8192 expression nodes, 128-byte
text), bytes of one statement workspace; a database has one and every
read context has one of its own:

| | parsed block | plan | workspace at 32 / 16 | at 128 / 64 | at 256 / 64 |
|---|---:|---:|---:|---:|---:|
| before (parsed block and plan at 16 WITH slots; 34,048 and 27,320 at 64) | 13,696 | 22,712 | 2,790,312 | 9,777,384 | 17,878,760 |
| now | 6,928 | 7,352 | 2,368,832 | 4,838,144 | 7,906,048 |

- One more unit of `subqueries` costs 23,776 bytes per workspace: two
  parsed blocks (2 x 6,928), one plan (7,352) and its share of the
  statement pools (four constant cells, its cache entry and window
  slots). It was 38,328 with half the written blocks.
- One more unit of `ctes` costs 3,888 bytes per workspace (at 128
  subqueries). It used to cost 424 bytes in every parsed block and 96 in
  every plan: 68,896 bytes at 128 subqueries.

How the blocks got smaller, and what the pools bound instead:

- The WITH queries of all blocks are one list of `2 x ctes` entries in
  the parsed statement (`Ast.Pool.ctes`); a block's own list is a run of
  it. A block used to hold `ctes` entries itself. The statement's total
  is still `ctes` (the binder counts them).
- A plan's constant outputs (the cell and the WITH-query dependencies of
  each output column the planner proved constant) are spans of one
  statement pool, `4 x projection_columns + 4 x subqueries` cells
  (`Binder.constant_pool`), instead of `2 x projection_columns` cells in
  every plan. A plan that finds no room in the pool folds no constants:
  it is planned as if its outputs were not constant, and nothing fails.

The cost of a statement does not depend on the limits: `SELECT 1` takes
about 1.5 microseconds and a statement with sixteen scalar subqueries
about 87 at 32 / 16, 128 / 64 and 256 / 64 alike (92 before, at 32 / 16).
A statement suspended for a nested one (a function's query) saves what it
uses of these structures, not their capacity: its WITH list, its constant
cells and the caches of the plans it has (`nested.sig`). Four calls of a
PL/pgSQL function that runs a query take 48 microseconds at 32 / 16 and
52 at 256 / 64; before, with every plan's cache saved whatever the
statement had, 54 and 74.

`tests/test_sql_equivalent_forms.sig` ("query blocks") pins the counts,
the sharing, the three messages, and WITH lists of several blocks sharing
the statement's list.

## Expression depth and chains

`Config.expr_depth` (64 by default) bounds how deep an expression nests:
parentheses, function arguments, NOT, CASE, subqueries. It is what keeps
every recursive walker of the engine (the binder's passes, the evaluator,
the deparsers, the scan compilers) inside a worker's stack, so raising it
deepens recursion on every thread. Past it a statement is refused with
54001 and "the statement nests expressions or query blocks deeper than N
(the expr_depth limit, a build option)".

The length of a chain is not depth. Generated SQL writes WHERE clauses of
hundreds of predicates and long sums and concatenations; they are bounded
by `expr_nodes` alone (`parser.sig` Balance and Runs, `Ast.chain_run`):

- A chain of AND, or of OR, of up to 32 operands (half of `expr_depth`
  when that is smaller) is the left-deep tree it always was. A longer one
  is a balanced tree over the same operands in the same order: about
  2 log2 n levels, 11 for 1,000 operands. Both operators are associative in
  three-valued logic, and the operands are still evaluated left to right
  up to the one that decides, so nothing a statement can observe changes.
- A chain of binary operators of one precedence (`+ -`, `* / %`, `||` and
  the operators beside it) of up to 32 operands is the left-deep tree it
  always was. They are applied as written, left to right (overflow,
  rounding and the type each step reaches depend on it), so a longer chain
  is not regrouped: it is cut into runs of 8 terms. Each run is an
  ordinary tree of binary operators; every run after the first starts
  from a `chain_carry` leaf, the value of the run before, and the runs are
  the arguments of one `chain` call (`ast.Func`) that the binder types run
  by run and the evaluator runs in a loop. Such a chain nests 9 levels
  whatever its length.

A chain of n operands takes 2n - 1 expression nodes, and one more per
seven operands once it is cut. What treats a cut chain as a call it does
not know: the typed scan compilers (the row path evaluates it), expression
index key programs, and `pg_get_viewdef` / `pg_get_expr`, which keep the
stored text of an expression that holds one. Bind-time constant folding
judges a chain whole, never one of its runs.

`tests/test_sql_chains.sig` (`contract-sql-chains`, one of the 4 MiB stack
gates in Debug and ReleaseSafe): 1,000-operand chains of AND, OR, `+ -`,
`*` and `||` against computed values, NULL, FALSE and TRUE in every
position of long AND and OR chains, evaluation order, overflow in the run
it happens in, mixed chains with parentheses, chains in joins, grouping
keys, key bounds and prepared statements, and nesting past `expr_depth`
still refused with its message.

## What a refusal says

A statement refused for a capacity keeps its SQLSTATE (54000 or 54001) and
says which limit it met and which option raises it. The place that refuses
records the limit with one call and the database words it when the error
leaves the statement (`Database.limitFailure`, `types.Limit`): the parser
and the binder through `over(limit, error)`, or `overList(what, max, error)`
for a list with no option of its own; the executor through `Work.short`,
and each stage the error passes says what it was holding (`types.Held`;
the innermost stage's answer stands). A message a deeper layer already
wrote stands. Parse analysis (Describe) words its refusals the same way.

A detached read (`Database.ReadContext`, the read path of a server's
workers) cannot write the database's report. Its context has a report of
its own with the same storage (`Config.message_bytes` for the fields and
the value formatter's scratch, so a message longer than that is cut at the
same byte on both paths). The binder and the evaluator describe their
errors there (message, DETAIL, HINT, position, the names an error
carries); the parser's syntax message, the condition's own text and a
capacity refusal are worded there by the functions the database uses
(`describeSyntax`, `describeCondition`, `describeLimit`); and `db_store`'s
`Connection.errorReport` hands the protocol that report for a detached
statement. It is forgotten when the context's next statement starts. So a
statement that fails on a read worker says what it says on the database
path, byte for byte, and an error the engine leaves to the protocol's
fixed text is left to it on both. The one difference is a statement a
read does not run at all: a cast to a domain is checked through the
serialized engine, so the read answers UnsupportedStatement and the
statement, and its violation message, belong to the database path.

Limits are named as the `Config` fields are. An embedding sets them when it
builds (RAMSQL: `-Dexpr-nodes=...`, the field's name with dashes), except
the ones it binds when the server starts: `work_rows` (`--work-rows`),
`result_rows` (`--result-rows`), the tables' row budgets (`--rows`,
`--table-rows`) and the query work limit (`--max-query-work`).

| Limit met | SQLSTATE (error) | The message names |
| --- | --- | --- |
| expression nodes of one statement: operands, operators, IN-list members, VALUES cells; in the parser and while the binder lowers (`*`, views, rewrites) | 54001 (StatementTooComplex) | `expr_nodes` |
| nesting of expressions and query blocks (not the length of a chain: see above) | 54001 | `expr_depth` |
| query blocks as written, plans, WITH queries | 54001 | `subqueries` (twice it for written blocks), `ctes` |
| FROM items of one query block | 54001 | `relations` |
| output columns of one block: select list, `*`, set-returning calls, hidden ORDER BY and GROUP BY columns | 54000 (ColumnCapacity), 54001 for the hidden ones | `projection_columns` |
| a table's columns; GROUP BY, ORDER BY, DISTINCT ON, PARTITION BY, USING and column lists; aggregates and windows of one block; ALTER TABLE actions | 54000 (ColumnCapacity), 54001 | `columns` |
| constraints of one table | 54000 (ColumnCapacity) | `table_constraints` |
| indexes of one table besides its keys' (a definition block holds the ones the table has, so a higher limit reserves nothing) | 54000 (IndexCapacity) | `table_indexes` |
| tables named by one statement (TRUNCATE, LOCK, cascades) | 54000 (TableCapacity) | `tables` |
| declared parameters of PREPARE | 54000 (SessionCapacity) | `statement_parameters` |
| window definitions of one statement | 54001 | `columns` times `subqueries` |
| lists with no option of their own: 64 GROUP BY keys, 4096 grouping sets, 12 CUBE elements, 8 MERGE WHEN clauses, 8 locking-clause names, 8 SET CONSTRAINTS names, 8 tables and 16 columns of a maintenance statement, 64 XML publishing arguments, 6 array dimensions, 24 ORDER BY keys and 31 arguments of an aggregate call, 255 fields of a row value, JSON_TABLE paths and nesting, collation names | as before (54001, 54000) | what the list holds, how many, and that no option of its own raises it |
| the query workspace: value cells or row references | 54000 (WorkspaceCapacity) | `work_rows` and `--work-rows`, which of the two was short and how many there are, and what the statement was holding: the rows of a FROM item, of a join, of a WITH query or subquery, a block's rows, the groups of a GROUP BY or DISTINCT, the rows being sorted or combined by a set operation |
| the rows a single-table query matched (it holds them all until they are ordered and returned) | 54000 (WorkspaceCapacity) | `work_rows` and `--work-rows`, and how many fit |
| the values longer than `text_bytes` of one result that is not streamed | 54000 (WorkspaceCapacity) | how many bytes fit, and `--max-value-bytes`, which sizes them |
| the rows of one result (SELECT, RETURNING, FETCH) | 54000 (WorkspaceCapacity from the single-table path, RowCapacity otherwise) | `result_rows` and `--result-rows` |
| the planner lane's own refusals (a join's output or one key's inner rows in a join in passes; a correlated subquery after 16 whole reads) | 54000 (WorkspaceCapacity) | what did not fit, the workspace's size, `work_rows` and `--work-rows` |
| the query work limit | 54000 (QueryWorkLimit) | the limit and `--max-query-work` |

A refusal that recorded no limit is worded from its error, which names the
option but not the place: TextCapacity (`text_bytes` for a value; the
text of a definition has a limit of its own), NameCapacity
(`name_bytes`), NumericCapacity (`numeric_digits`), TableCapacity
(`tables`: no free slot that fits, or a full list of tables; creating a
table and rebuilding one for a new index or column each take a slot; a
database out of object identifiers says that instead), RowCapacity (a table's row budget, or a
result filled outside the executor), ColumnCapacity and StatementTooComplex
from lists outside the parser and the binder, PredicateCapacity
(`predicates`), and WorkspaceCapacity from a scan operator that fills its
own table (the workspace's size and `work_rows`, without which part).
SessionCapacity, IndexCapacity and ProgramLimitExceeded are left to the
sites that know which slot they mean (prepared statements and too many
parameters say so today); the others keep the wire layer's text for the
condition. StackDepthExceeded keeps PostgreSQL's message and hint.

`tests/test_sql_limits.sig` (`contract-sql-limits`) provokes each named
limit in a small configuration, at its edge where it has one, and asserts
the error, that no SQLSTATE is overridden, and that the message names the
right option; then it runs 25 of the refusals on a read context and
compares each text with the database path's. `contract-parallel-read`
reads three of them (a block limit, the result's rows, the workspace)
through a store connection. `tests/test_sql_read_messages.sig`
(`contract-sql-read-messages`) fails 46 times three ways (the
database, a read context, a store connection running the statement
detached) and compares the error, every field of the description, the
position and the SQLSTATE override: unknown and ambiguous names, unknown
functions and operators with their hints, literals quoted in input
errors, syntax errors, the data errors the evaluator describes and the
ones it leaves to the protocol, a capacity refusal and a message cut at
`message_bytes`.

## Session state size

Every engine session (`Session.State`: one per RAMSQL connection, plus the
Database's embedded default) holds its SQL `PREPARE` texts and settings
inline, sized by Config:

| Field | Config | Default bytes |
|---|---|---:|
| Shared `PREPARE` text | `prepared_text_bytes` | 65,536 |
| Prepared statement table | `prepared_statements` (64) | about 35,800 |
| Saved settings per savepoint level | `setting_snapshots` | about 11,000 |
| Placeholder setting text | `setting_text_bytes` | 8,192 |

That is about 125 KiB per session. Going past any of them is
`SessionCapacity` (54000) with nothing changed.

Still open: bind these per session at run time (from the server's startup
options), as the cursor pool and write sets already are, so idle connections
and the unused embedded default stop carrying them.

Extended-protocol parameter types (up to the protocol's 65,535) live in the
wire session's runtime-sized statement heap while Parse binds them, not in the
Database.
