# Out-of-line values: the SQL value heap (B12 wave 7)

Branch `w7/value-heap`. Contract `contract-sql-value-heap`. Findings LIM-03,
LIM-04, PERF-09 and PERF-10 of the production-readiness audit.

## 1. The problem

Every SQL value lives inline in a fixed-width `Cell` (`types.sig`, `V.Cell`).
Text-like values (`text`, `varchar`, `json`, `jsonb`, `bytea`, `bpchar`,
`xml`, arrays, records, ranges, ...) are a `V.Text`: `Config.text_bytes`
bytes plus a length. That one constant therefore bounds

- every stored text, varchar, json, jsonb and bytea value (200 B on the
  hosted profile, 128 B by default; bytea literals effectively 99 B because the
  limit applies to the hex text);
- every computed value (`repeat`, `||`, `string_agg`, `json_agg`, casts);
- every string literal (the lexer limit is `text_bytes`), so every wire
  parameter, which postgres.sig renders into the statement text;
- and the width of everything that holds cells: a stored row version is
  `columns x 216 B` on the hosted profile whatever the data (PERF-10), work
  rows used by sorts, groups and windows are `2 x columns x 216 B` (PERF-09),
  and a result row is `projection_columns x 216 B` (10.4 KB, PERF-06).

PostgreSQL stores values up to 1 GB (TOAST) and tables up to 1600 columns.

## 2. Representation: the inline threshold and the handle

`text_bytes` stops being a value limit and becomes the **inline threshold**.
A text-like value of at most `text_bytes` bytes stays inline exactly as
today: same cell, same bytes, same change-record encoding. A longer value is
**out of line**.

An out-of-line value uses the indirect `Text` form that already existed for
wide computed results (`pg_get_viewdef`, `string_agg` of catalogs): the
length field is larger than `text_bytes`, and the first eight inline bytes
hold the address of the bytes. `Text.slice()` already resolves both forms,
so every reader that goes through `slice()` (comparisons, hashing, LIKE,
casts, output functions, index keys) works on out-of-line values unchanged.
The address is the handle: it costs nothing to dereference and it keeps
`@sizeOf(Cell)` unchanged.

Where the bytes of an out-of-line value live depends on its lifetime:

| Owner | Lifetime | Storage |
|---|---|---|
| Statement scratch | until the statement ends | `Workspace.query.values`: the statement value region, now runtime-sized (`bindValueMemory`) |
| Statement text | until the statement ends | a raw literal (no `''` or escapes) points straight into the SQL text |
| Value heap | while any row version references it | `Database.value_heap`: a bounded, preallocated arena |
| Result | until the next statement on that result | `Result.values`, runtime-sized by the caller |
| Change record | while the record is applied | the record bytes |

Values move from a shorter-lived owner to a longer-lived one by copying,
never by aliasing: a row version never points into scratch, and a result
never points into the heap (section 7).

A column with a COMPRESSION method may keep its values compressed in the heap
(`docs/SQL_COMPRESSION.md`).

## 3. The value heap

`src/core/sql/value_heap.sig`. One heap per `Database`, bound at startup:

```
db.bindValueMemory(heap_bytes, scratch_bytes, max_value)
```

`heap_bytes` and `scratch_bytes` are caller-owned (RAMSQL carves them from
its preallocated region; tests use static buffers), so both are runtime
sizes from the server's startup options. Nothing allocates. An unbound heap
(the default) keeps the old behaviour exactly: a value longer than
`text_bytes` is 54000 TextCapacity where it is stored.

- **Blocks.** A block is a 16-byte header (size in 16-byte units, payload
  length, allocation epoch, state with a magic and the mark bit) followed by
  the payload, rounded up to 16 bytes. The heap is a sequence of blocks from
  offset 0 to the high-water mark, then free space.
- **Allocation.** Bump allocation at the high-water mark while it fits.
  After that, first fit through segregated free lists (one list per power of
  two of the block size), splitting a larger block. When nothing fits, the
  heap collects (below) and retries once; still nothing is 53200 (out of
  memory: "value heap exhausted").
- **No compaction.** Handles are addresses held by row versions and by
  running statements, so blocks never move. Fragmentation is bounded by the
  power-of-two classes and by coalescing in every sweep.

## 4. Lifecycle: tracing reclamation tied to version garbage collection

Values are shared, not reference counted. An UPDATE that does not change a
large column builds the new version from the old version's cells, so both
versions hold the same handle and no bytes are copied. A block is live while
any row version (committed, pending or dead but not yet reclaimed) holds its
handle.

The heap reclaims by **mark and sweep**, run only when an allocation does
not fit:

0. **Reclaim versions first.** Every live table is vacuumed at the
   reclamation horizon (`Database.reclaimForValues`, what `ensureVersions`
   does for one table), so dead versions no snapshot can see stop holding
   values. Row slots do not move.
1. **Mark.** Every version slot in use (`row_link != 0`) of every table slot,
   including copy-on-write DDL copies and pending versions of open
   transactions, is scanned; every text-like cell whose handle is inside the
   heap marks its block. The cells a table keeps beside its versions are
   roots too: the per-column order proofs (`column_order[].last`) and the
   GROUP BY synopsis keys (`rollups[].groups[].key`).
2. **Sweep.** One pass over the blocks frees every unmarked block, except
   blocks allocated in the current epoch (below), coalesces neighbours,
   rebuilds the free lists and lowers the high-water mark when the tail is
   free.

This ties value reclamation to version reclamation without hooking every
place that frees a version (VACUUM, abort of a (sub)transaction, TRUNCATE,
DROP, ALTER rewrites, replay's `retire`, `pruneRow`, `copyFromInto`): once a
version is gone, its values are garbage at the next collection. No free path
can double-free and none can leak permanently.

**Epochs.** A row's large values are copied into the heap right before its
version is created (`value_store.ownedRow`, called by `placeInsert` and
`placeUpdate` after every check that can fail); nothing runs in between. A
collection triggered by the row's second large column must not free the
first, so blocks of the current epoch are never swept. The epoch advances
before each row's values move (and at every top-level statement, replayed
record and `copyFromInto`), so the previous row's blocks, already referenced
by its version, become ordinary. A row that fails after its values moved
(RowCapacity in `ensureRowSlot`) leaves unreferenced blocks; the next
collection frees them.

**Sharing is exact.** A cell is treated as already stored only when its
handle is exactly one used block's payload (`Heap.owns`: aligned payload
start, valid header, equal length). A value that merely points inside a
block (a slice of a stored value) is copied, so no version ever refers to
bytes the sweep cannot attribute to a block.

**Safety argument.** A running statement can hold handles to heap blocks in
its work rows (it read them from versions). A collection only runs inside a
write statement, under the engine's exclusive write gate, so no detached
reader runs at the same time. Version reclamation only removes versions that
no active snapshot (including the running statement's) can see, so the
statement cannot hold a handle to a block whose versions are gone. Routine
variables, cursors and results never keep heap handles (section 7).

**Cost.** Marking is O(version slots x columns) of cell tag and length
checks: about 2.4 M cells for 32 tables x 8192 versions x 9 columns, a few
milliseconds, run only when the heap is full. Sweeping is O(blocks).

## 5. Durability: value tag 51

| Tag | Layout |
|---|---|
| 51 | out-of-line value: inner tag u8 (3 text/varchar/json, 11 jsonb, 12 bpchar, 14 bytea, 27 xml), length u32 (> the writer's `text_bytes`), bytes |
| 51 | long numeric: inner tag 6, dscale u16, negative u8, length u32, then base-10^9 u32 limbs (little-endian, least significant first, no high zero limb); a value that fits the inline coefficient is InvalidChangeRecord |

- A value of at most `text_bytes` bytes encodes exactly as before (tags 3,
  11, 12, 14, 27), so every existing record and checkpoint image stays byte
  identical. Only a value longer than the writer's inline threshold uses 51.
- The decoder validates tag 51 like the inner tag (jsonb canonical binary
  check, length bounds: at most `max_value` and the record's remaining
  bytes), with no recursion. A binary without a bound heap refuses it as
  ChangeRecordConflict (capacity), never as a crash. An older binary refuses
  the unknown tag as InvalidChangeRecord.
- **Replay stays infallible after validation.** Validation sums the bytes of
  the record's tag-51 values; before anything is applied the heap reserves
  one contiguous extent of that size (collecting first if needed;
  ChangeRecordConflict if it cannot). Apply then carves the values from the
  reservation, which cannot fail.
- Checkpoint images (`base_snapshot.sig`) reuse the row encoding, so they
  carry tag 51 too. The caller's checkpoint and WAL record buffers must hold
  one value plus its row: `max_value` must not exceed them
  (TransactionLogCapacity otherwise, with no state change).
- Arrays and records longer than a cell are stored out of line too, but are
  logged with their own element-wise tags (21 arrays, 57 and 49 records;
  long elements and fields as tag 51), never as tag 51. Replay (and the
  write path's decoder check) rebuilds such a value in the replaying
  database's statement scratch (`bindValueMemory`), one row at a time, then
  moves it into the heap like a tag-51 value; without scratch room it is
  ChangeRecordConflict. The write path checks the rebuild in the record
  buffer's free space and skips the check when that has no room.
- Ops 127-129 and value tags 52-55 stay reserved for this lane (section 11).

## 6. Narrow rows and the column count (LIM-04, PERF-09, PERF-10)

The fixed cell is 216 B because the inline threshold is 200 B. With the
heap, the inline threshold no longer has to cover real values; it only has
to cover small ones cheaply. The plan has three steps:

1. **This wave: every stored large value is out of line.** Stored values no
   longer need `text_bytes` to be large.
2. **Every producer spills.** Each function that builds text (concatenation,
   `repeat`, aggregates, JSON builders, casts, output functions) writes into
   statement scratch when its result outgrows the cell, through one writer
   abstraction (`types.ValueBytes`). Section 8 lists the producers done in
   this wave.
3. **Shrink the cell.** With every producer spilling, `text_bytes` becomes a
   small inline threshold (32 B is enough for keys, codes, short names and
   timestamps-as-text). `@sizeOf(Cell)` drops from 216 B to about 48 B with
   no change to any row layout code: a stored row version, a work row and a
   result row all shrink by about 4.5x. That is the narrow-row fix for
   PERF-09 / PERF-10 / PERF-06 at the cost of one handle dereference for the
   values that are now out of line (which were impossible before).

Beyond that, a version payload can become variable-width (an offset table
plus packed bytes, fixed-size scalars inline and large values by handle),
generalizing the integral banks (`-Dintegral-version-banks`). That is a
storage-format change of its own and is not needed to lift the limits.

**Columns per table.** With 48 B cells, the memory per version slot at 64
columns is about what 9 columns cost today. The hard ceiling is 255 because
change records carry column counts and column indexes as u8. Raising it
uses **table definition format 10**: column count u16 and column indexes
u16 in definitions, and row ops with a u16 cell count. Definitions of at
most 255 columns keep their current formats byte for byte. With format 10
the design permits up to 1600 columns (PostgreSQL's limit) per table; the
practical ceiling is memory (`columns x cell x versions`). ORDER BY, GROUP
BY, DISTINCT ON, window keys, RETURNING and ON CONFLICT lists are sized by
`projection_columns` rather than `columns` in the same step.


## 7. Values leaving the statement

- **Results.** Before a statement returns (`Database.statement`, and the
  detached `ReadContext` run and primary-key paths), every out-of-line cell
  of its result that `Result.values` does not already hold is copied there
  (`value_store.ownResult`; skipped unless value memory is bound, and only
  over text-like columns). A result therefore never holds a heap, scratch or
  statement-text handle, so a suspended portal stays valid after later
  writes collect the heap. `Result.copyCells`, cursor staging and cursor
  compaction copy every out-of-line kind (they covered text, array, bpchar
  and xml before; jsonb and bytea now too). `Result.bindMemory` gives every
  byte after the rows to the value region, so the caller sizes it at
  runtime. A result whose large values do not fit is 54000
  WorkspaceCapacity, as before.
- **Routine variables and kept rows** keep their existing rule: an
  out-of-line value is 54000 there (`ownCell`, strict `Dml.store`). Cursor
  rows copy into the cursor value bytes (54000 SessionCapacity beyond them).
- **copyFromInto / copyFrom** copy the source's large values (versions,
  order proofs, synopsis keys) into the destination's heap. A copy that does
  not fit holds no table (copyFromInto returns WorkspaceCapacity).

## 8. Statement scratch and computed values

`Workspace.query.values` is the statement value region (it held wide catalog
texts before). `bindValueMemory` replaces its comptime backing with the
caller's runtime-sized `scratch` (`Work.value_region`); nested statements
keep their floors (`nested.valueFloor`). A top-level statement installs the
region in the Database session too, so expressions outside a query (INSERT
VALUES, UPDATE SET, defaults, checks) spill into it as query expressions do.
Expressions with a long literal are not folded at bind time
(`foldableScalar`): they evaluate at run time, where the region exists.
Spilling requires bound value memory (`Io.spillRegion`: the session's
`max_value_bytes` is set by `bindValueMemory`); without it every producer
keeps its inline-only behaviour (TextCapacity beyond a cell), so builds that
bind nothing behave exactly as before. Producers that spill into the region
in this wave:

- string literals longer than the inline threshold: raw ones (no doubled
  quote, escape or continuation) point into the SQL text, decoded ones are
  copied;
- input functions: text, varchar, json validation, jsonb (canonical binary,
  `Jsonb.parseWide`), bytea (hex and escape forms); varchar(n) coercion keeps
  an out-of-line value that fits;
- casts between text, json and jsonb, and text output of jsonb and bytea;
- `||` on text and bytea;
- `repeat`, `upper`, `lower`, `initcap`, `casefold`, `replace`, `translate`,
  `lpad`, `rpad`, `reverse`, `overlay`, `quote_ident`, `quote_literal`
  (written again into the region when they outgrow a cell; arguments are
  not evaluated twice), and `substring`, `left`, `right`, `btrim`, `ltrim`,
  `rtrim`, `split_part` results;
- `string_agg` (text and bytea), `json_agg` and `jsonb_agg` (also as window
  aggregates);
- `->`, `->>`, `#>`, `#>>` results (a sub-document or text longer than a
  cell; `->` copied a sub-document into a cell before, without a bound
  check).

Each spill checks the per-value limit (54000 beyond it) and the region's
room (54000 WorkspaceCapacity). Values computed by one statement stay in the
region until the statement ends, so one statement's computed large values
must fit `scratch` together. A PL/pgSQL body is the exception (round 21):
between two of its statements, once half of the region is taken, the long
values of its variables and trigger rows slide together (`V.settle`) and the
rest is free again; a set-returning body keeps everything its emitted rows
refer to. A DO block or CALL keeps the region below its captured rows while
its own statements run.

**Array and record elements.** An element's length is a u16; from 65535
bytes on it is 0xffff and a u32 (`Arrays.putLength` / `takeLength`, for
texts, nested arrays and nested records). The change log writes elements by
themselves and is unchanged.

**JSONB wide containers.** The canonical binary had u16 string lengths and
u16 container sizes and counts, so a document was at most 64 KiB. A string
whose length field is 0xffff continues with a u32 length; a container whose
size field is 0xffff continues with count u32 and size u32 (`closeString` and
`closeContainer` widen in place; `stringHeader` and `containerHeader` read
both). Documents whose strings and containers fit keep the old bytes (old
records replay unchanged), so the encoding stays canonical: a value has
exactly one form, and `validBinary` rejects a wide header around a narrow
size. Object keys stay u16 (a key of 64 KiB or more is 54000). The
canonical sort's key pool holds u32 offsets (`parseWide` places it in the
region after the raw document).

## 9. Wire

The PostgreSQL codec sends an out-of-line result value straight into the
DataRow: `pg_types.sendText` formats out-of-line text, bpchar, xml, array,
jsonb and bytea values into the output buffer instead of a stack buffer.
Inbound, a parameter value still travels inside the 64 KiB packet and SQL
buffers (`max_packet`, `sql_capacity`), rendered as a literal: values up to
about 64 KiB arrive and go out of line through the literal path; larger
ones need the wire lane's packet and parameter work (LIM-06). Binary-format
jsonb and bytea parameters longer than a cell are still a protocol
violation.

## 10. Limits and errors

| Limit | Where set | Error |
|---|---|---|
| Inline threshold | `Config.text_bytes` | none (longer values go out of line) |
| One value | `max_value` given to `bindValueMemory`, at most `Config.max_value_bytes` (default 1 GiB, PostgreSQL's limit); it is also the literal limit | 54000 program_limit_exceeded ("value of N bytes exceeds the maximum value size of M bytes") |
| All stored large values | `heap` given to `bindValueMemory` | 53200 out_of_memory ("out of memory", DETAIL "Failed on request of size N in the value heap."); the statement rolls back |
| Computed large values of one statement | `scratch` given to `bindValueMemory` | 54000 (WorkspaceCapacity) |
| Large values of one result | `Result` value bytes | 54000 (WorkspaceCapacity) |
| Ordered index entry | `Config.index_key_bytes` (2704) | 54000 IndexCapacity, as PostgreSQL for an incompressible key (PostgreSQL also accepts long keys that pglz compresses; keys here are never compressed) |
| Replay without room | heap of the replaying database | ChangeRecordConflict before anything applies |
| Unbound heap | | 54000 TextCapacity (unchanged behaviour) |

`bindValueMemory` requires `Config.text_bytes >= 8` (the handle) and
disjoint regions, and is refused while the heap holds values.

## 11. Cost

- No value memory bound (RAMSQL today): one branch per statement; nothing
  else runs.
- Value memory bound, small values: one epoch increment and region setup
  per top-level statement and one pass over the result's text-like columns
  (a tag and length check per cell). Writes check each cell of a new row
  (`ownedRow`).
- Large values: one copy into the heap at INSERT or UPDATE, none on an
  UPDATE of other columns, one copy into the result.
- Measured numbers are in the branch report (the perf auditor's method).

## 12. Status per stage (this wave)

- (a) Stored large values end to end: done for text, varchar, json, jsonb
  and bytea (INSERT, INSERT ... SELECT, CREATE TABLE AS, UPDATE, DELETE, ON
  CONFLICT and foreign-key cascades through the same row paths, ALTER COLUMN
  TYPE rewrites, WAL tag 51 and replay, checkpoint images, two-phase
  recovery, hash indexes, prefix expression indexes, ordered indexes up to
  `index_key_bytes`). A 1 MB jsonb document round-trips and replays exactly.
- (b) Computed large values: the producers listed in section 8.
- (c) Narrow rows and the higher column count: designed (section 6), not
  implemented.

Open:

- RAMSQL must bind the heap and scratch (startup options such as
  `--value-heap-bytes`, `--value-scratch-bytes`, `--max-value-bytes`) and
  give each session's result a larger value region; until then RAMSQL keeps
  the old behaviour.
- Inbound wire values over 64 KiB and binary jsonb or bytea parameters over
  a cell (section 9).
- Producers not yet spilling: `format`, `concat()`, `concat_ws`, regex
  functions, `to_char`, `json_build_object` and the other JSON builders,
  `jsonb_set`, jsonb `||` and `-` on large documents (64 KiB inline
  buffers), xml and range values, `bpchar` and `xml` input of long values,
  varchar(n) truncation to a long length. (Arrays and records spill:
  `Arrays.Writer.beginIn` / `Records.Builder.beginIn` through
  `Io.arrayWriter` / `Io.recordBuilder`; producers still inline-only include
  most catalog arrays, binary `array_recv` parameters, `show_trgm`, `tsvector_to_array`, and the typmod coercion of a long array
  whose elements change.)
- Detached reads (`ReadContext`) return stored large values, but build
  computed ones only when the caller's session sets `max_value_bytes` (and
  then in the context's own fixed value region).
- Stored definition texts (DEFAULT and generation expressions, CHECK
  constraints, index expressions and predicates) longer than `text_bytes`
  are kept in the value heap, up to 65535 bytes each (the change log's
  length field). The table's definition owns them: installing a definition
  copies its long texts, `markValues` visits them as roots, and replay
  reserves their heap units before it applies the record. Partition key
  expressions and EXCLUDE constraint elements keep the inline limit, and so
  do the text constants (32 bytes together) of an index's compiled key
  program, which a unique index over expressions needs.
- One CALL that loops over large writes keeps one statement scratch.
- Narrow rows and table definition format 10 (section 6).
