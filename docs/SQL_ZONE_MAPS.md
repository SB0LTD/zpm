# Zone maps of the committed scan projection

`block_zone_maps` (default on, effective only with `block_presence_filters` and
the compact projection) keeps, for every zone of 1,024 directory slots and every
projected column, the hull `[low, high]` of the integral and DATE values
published into the zone's live slots. A comparison of a projected column with a
constant is decided per zone before any value is read:

| hull vs. predicate | result for the zone's 64-slot blocks |
|---|---|
| no hull value can pass (`k < low` for `col = k`, `high <= k` for `col > k`, an empty zone, ...) | mask 0: the block is skipped |
| every hull value passes (`high < k` for `col < k`, `low = high = k` for `col = k`, ...) | the column's non-NULL mask, without comparing |
| otherwise | the ordinary narrow comparison |

The hook is `comparisonMask` (exec.sig), so every typed kernel that takes
`CompactPredicate`s (compact count and groups, factor and dimension folds,
typed groups, projected filters, stream prefixes, IN/NOT IN items) skips zones
the same way. It pays off when the data is clustered on the predicate column:
a date-ordered fact under a date range, an ordered key under a key range, an
append-only table under recency filters.

## Exactness

- A hull only grows between rebuilds: publication (`scanPublish`, commit and
  replay) widens it with every live published value; deletion and replacement
  leave it as is. So every live non-NULL value of a zone is inside its hull at
  every point a reader may use the projection.
- Private and aborted writes never publish, so they never touch a hull. Readers
  use the projection only when it is the statement's view (committed-only, the
  current summary CSN, no own writes); older snapshots and transactions with
  their own writes keep MVCC row scans, exactly as for the projection itself.
- Rebuilds (`rebuildCommitted`, directory compaction) recompute every hull
  from live values (`rebuildPresence`); `scanEnsure` empties zones the
  projection newly reaches; table copies carry hulls into a destination of any
  capacity.
- A skipped zone is still charged to the statement's work control: the kernels
  charge scanned slots, not compared values.

## Memory

`ceil(rows / 1024) * columns * 16` bytes per table, one more caller-owned span
of the external backing (`StorageBacking.scan_zones`, carved by
`bindMemoryFor`, checked by `Backing.valid` and the overlap validation like
every other span). Two million rows and nine columns cost 281 KB.

## Validation

`contract-sql-zone-maps` compares a database with zones against one scanning
MVCC rows, and against an independent live-row model, over ranges, equalities,
inequalities, DATE ranges, joined factor folds and unclustered columns; across
updates that move values between zones, deletes, private writes, a retained
snapshot, a failed flush, a copy into a larger capacity, change-record replay,
directory compaction and i64 extremes. After each step it checks that every
live value lies inside its zone's hull, and that zones were actually rejected
and accepted (`Database.zoneDecided`, with `path_stats`).
