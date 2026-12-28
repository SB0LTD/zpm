# Narrow committed scan projection

The committed scan projection (`scan_values`, `scan_nonnull`, `scan_live`) gives
analytical kernels column-major access to committed integers and DATEs. Until
this change every value occupied an `i64` lane, so a fact row of the reviewer's
sales table cost 56 bytes of scan traffic. A scan that streams more than the
caches hold is bounded by memory bandwidth, so bytes per row set its floor:
`queries/s <= bandwidth / (rows x bytes per row)`.

The projection now stores each column at the narrowest width its committed
values need. It derives the width from the data alone: no table, column or
statement is recognized.

## Layout

Column `c` of a table owns the bytes of its `i64` region,
`[c * rows.len * 8, (c + 1) * rows.len * 8)`, exactly as before. Its `ScanCodec`
(`Table.scan_codec[c]`) says how slot `s` is stored:

| width | element | value |
|---|---|---|
| 1, 2, 4 | `u8`, `u16`, `u32` at byte `s * width` | `base + offset` |
| 8 | raw `i64` at byte `s * 8` | the element itself (`base` is 0) |

NULL and non-integral cells store offset 0; `scan_nonnull` still says whether a
value exists, so readers test it exactly as before. The narrow form never
exceeds the region, so the capacity plan, `Backing` validation and the memory
ledger are unchanged: no new bytes are bound or charged.

`scan_nonnull` holds one plane per table column, `(rows.len + 63) / 64` words
each: bit `s` is set when slot `s` holds a value. The bits of a 64-row block
are one word (`nonnullBlock`), and a query touches only the planes of the
columns it reads that hold a NULL. Before, every slot had one word with a bit
per configured column: 8 bytes a row with up to 64 columns, 200 with 1,600,
whatever the table's width, and a test of one column read all of them. A plane
costs an eighth of a byte per row and column.

TEXT and VARCHAR columns keep a dictionary in the same region (`DictLayout`):
`u16` codes per slot, an open-addressing table of entry numbers, entries
(offset, length) and the string bytes. It holds up to `rows.len / 8` distinct
values (at most 32,767) and only tables of 64 or more rows keep one. Strings are
compared as exact bytes, the identity SQL grouping uses for these types. A value
that does not fit (too many distinct strings, too many bytes, or an out-of-line
value) moves the column to `failed` until the next rebuild; readers then see no
dictionary (`textCodes` returns null) and keep their version-row paths.

## Encoding invariants

- `ScanCodec.low/high` is the hull of every value published into the column
  since the last rebuild (deleted and replaced values included; never
  narrowed). Every stored non-NULL offset decodes inside it.
- The width is the narrowest of 1, 2, 4 holding the hull span, else 8; it never
  shrinks between rebuilds. When a published value falls outside
  `[base, base + cap]`, `reencode` picks the narrowest width (not below the
  current one) and centres the hull, leaving `(cap - span) / 2` room on each
  side, then rewrites slots `[0, scan_high)` from the top down (a wider element
  at slot `s` only covers old elements at slots `>= s`).
- Amortization: the width grows at most three times. At a fixed width a
  rewrite happens only after the hull grew by at least the room on one side,
  and the new room is at most half the old one, so a column is rewritten at
  most `3 + 8 + 16 + 32 = 59` times per rebuild (`contract-sql-narrow-scan`
  drives a hull growing on both sides and checks the bound).
- A rebuild (`rebuildCommitted`, `rebuildScanFromVersions`, table reset) resets
  every codec and republishes; a table copy carries integral codecs with the
  bytes and marks dictionaries `failed` (their layout depends on `rows.len`).
- Compaction moves encoded elements; `scanEnsure` zeroes new slots at the
  column's current element width.

## Who may change an encoding, and snapshot safety

Only publication changes a codec or rewrites a column: `scanPublish` (commit,
replay), rebuilds, compaction and copies. Each finishes the whole column before
returning, and none can fail or allocate. Readers may use the projection only
when it is the statement's view (`committed_only`, `summary.csn <= snap.csn`,
`scan_high == row_high`) and only while no publication runs; this is the
existing read-context contract (docs/PARALLEL_READ_CONTEXTS.md), which RAMSQL
meets with its data gate: writers publish under the exclusive side, readers
and their scan lanes run under the shared side. A reader therefore never sees a
half-encoded column, and it reads `scan_codec[c]` once per scan.

## Readers

`scanColumn(table, c)` returns a `ScanColumn` view: `get(slot)`, `decode`
(values of a block), `block` (the raw slice for width 8, decoded otherwise) and
`indexes(start, low, out)`, which turns stored offsets straight into dense
domain indexes (`offset + (base - low)` modulo 2^64) without forming values.
Comparisons are rewritten in offset space (`offsetTest`): a literal outside the
column's range makes the predicate constant, otherwise the stored elements are
compared at their own width, 64 at a time with `@Vector` on LLVM.

Every kernel of the analytics lane reads the narrow form: compact and wide
groups, typed present groups, the narrow and general factor folds, dimension
group IDs (numeric, formatted DATE, ROLLUP), dimension DISTINCT, nested
producer/consumer folds, the projected filter scan and integer top-K.

The dense folds read their key columns in place: the dimension fold's join and
fact keys (widths 1 and 2), the present-group key and the DISTINCT fold's key
and member (widths 1, 2 and 4) are loaded at their stored width and turned into
domain indexes with one wrapping add, instead of being decoded into an index
block first. The width is known when the scan starts, so the dispatch is one
switch per range; width 8 and wider keys keep the decoded block path.

A dense dimension fold (numeric, formatted DATE and ROLLUP leaves) whose join and
fact keys take 1 or 2 bytes, with at most two SUMs, runs compact: the join index
maps once to its record ordinal x buckets, and each lane adds into arrays indexed
by group = that + fact value (rows, then one total array per SUM), in two passes
per block (the groups from the key lookups, then the adds; one mixed loop costs
AMD Zen 3 up to twice as much). The arrays are added into the records once after
the scan.

A dense DISTINCT fold with one DISTINCT channel whose published hull lies inside
its bitmap domain and at most two SUMs runs compact: each lane adds into arrays
indexed by record ordinal (rows, i128 totals, then one bitmap per record), the
layout of the oracle loop, and the arrays are added into the records once after
the scan (`StreamStats.compact_folds`). Record ordinals come from the dimension
map before the scan; a map whose records are not contiguous keeps the record
path.

The projected top-K (one NOT NULL integral key, current committed table) keeps
the heap root's stored offset: offsets order like their values (width 8 stores
the raw i64 and compares signed), so once the heap is full one data-parallel
compare of 64 stored keys with the root drops every slot that cannot enter, and
ranks are built only for the rest. A key equal to the root never enters, which
keeps slot order on ties.

## Predicates

The typed scans (compact count, factor and dimension folds, stream prefix,
projected filter, nested consumer) take conjunctions of:

- `column op k` over a level-0 integral column, `k` an int literal or a
  prepared-statement parameter bound to an integer (a NULL or other value keeps
  expression evaluation), compared in offset space;
- `column IN (k1, ..., kn)` with int literal items (n <= 16): the OR of the
  items' equality masks; the block presence filter rejects a block when no item
  may be present;
- `column NOT IN (k1, ..., kn)`: the AND of the items' inequality masks.

A NULL column value keeps no row in all three. A block's mask comes from one
data-parallel compare per item; a block where at most eight rows are still
selected tests only those rows, at the column's width.

## Projected filter output and dimension maps

- A projected filter scan whose targets are all projected columns (integers or
  DATE) returns live slots instead of versions and builds its output cells from
  the narrow columns (`slotProjection`); the projection is current, so a live
  slot is exactly a visible row. No version header or row is read per result.
- `projectedDimensionMap` builds a dimension map in one sequential pass over the
  first dimension's slots: its key and label come from the projection (integral
  values or dictionary codes, one label interned per code). A second, smaller
  dimension is probed once per distinct key. It requires a unique-key chain
  whose ON clauses say nothing beyond the probe (`pk = probe`); anything else
  keeps the lane and serial maps.

## Counters

`StreamStats.scan_bytes` and `ReadStats.scan_bytes` count the bytes of narrow
scan columns the dense kernels and the projected filter read (rows x widths);
`StreamStats.projected_maps`, `StreamStats.compact_folds` (DISTINCT and dimension) and
`ReadStats.projected_filter_slots` count the projection paths, and
`ReadStats.result_cell_bytes` the bytes a projected filter writes into result
cells (16 per cell). `contract-sql-narrow-scan` asserts the byte counts equal
`rows x (sum of the widths each kernel reads)` (the top-K: `rows x width`), that
every row is visited once and that dense DISTINCT folds compact, and checks
hand-written oracle loops over the narrow columns against the SQL answers of
the reviewer's star-schema queries, the two-predicate filter and ascending and
descending top-10, before and after deletes.
