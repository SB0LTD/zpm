# SQL capacities: runtime write sets, snapshot intervals and fair shares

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
