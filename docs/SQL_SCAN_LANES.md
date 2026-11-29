# Intra-query scan lanes and block folds

Large fact scans and the dimension key maps that feed them can run on helper
lanes of one statement. The owner of a reader's workspace installs a
`LaneHook` in `Work.lanes`; the library default is none, so every scan runs on
the statement's thread exactly as before. No heap, task queue or thread is
created by the SQL layer.

## What runs on lanes

| Kernel | Work split | Lane-private state | Merge |
| --- | --- | --- | --- |
| `factorGroup` (aggregate before unique-key joins) | fact slot chunks | per-key (rows, count, i128 total) | add per key |
| dense NULL-free unfiltered `factorGroup` | fact slot chunks | narrow per-key row count and i64 totals | add per key |
| `dimensionGroup` (numeric, formatted DATE, ROLLUP) | fact slot chunks | copy of the dimension record region | add per bucket |
| `dimensionDistinctGroup` | fact slot chunks | copy of the record region, incl. DISTINCT bitmaps | add, OR bitmaps |
| `typedMultiGroup` present groups | fact slot chunks | per-key buckets | add |
| `nestedFactorGroup` producer | fact slot chunks | per-key narrow buckets | add |
| `nestedFactorGroup` consumer, `dimensionMap` | key chunks | small label dictionaries | intern each lane label once |
| `projectedFilterScan` | slot chunks | one region of reference scratch per lane | concatenate in chunk order |

Lanes only read statement-immutable data: committed scan projections, MVCC
versions under the statement snapshot, and the statement's mapping tables.
Only lane 0, the statement's own thread, uses the session, the workspace
allocator and statistics. SQL expressions are never evaluated on a helper:
formatted DATE keys are resolved for the whole admitted domain first (any
failure keeps the original lazy path), and ON conditions on lanes are limited
to the integral comparison/AND/OR forms that `factorOn` already proves; any
other shape returns to the statement's thread.

Lane 0 charges every scanned slot to the statement's work control while the
scan runs, so cancellation and work limits still stop it, and every helper
stops at its next chunk. DISTINCT membership updates and filter comparison
charges are summed and charged after the scan; totals equal the sequential
work. A lane that cannot continue (a DISTINCT value outside its admitted
domain, a full lane dictionary, an unsupported ON shape) fails the attempt
with `WorkspaceCapacity`, which keeps the existing fallback to ordinary SQL.

Lane state is borrowed from the query arena. A scan asks for at most one
helper per `lane_min_rows` (32,768) slots, and only for as many helpers as fit
in half of the remaining cell scratch. Filter scans give every lane a region
the size of the whole result, so a full region is exactly the sequential
`WorkspaceCapacity` result; physical (synchronized) scan order is preserved.

## Block folds

Independently of lanes, dense NULL-free scans now fold in blocks of 1,024
slots: resolve every row's group state first, then add one column at a time.
This removes per-row null-bit tests, channel dispatch and mask iteration from
the hot loops. Unfiltered aggregate-before-join folds use narrow i64 totals
when every subset sum is proved to fit, and convert to the exact channel
layout once per key.

Dimension key maps prefetch the version row of the key a few positions ahead
(`Storage.prefetchKey`); it is only a hint, and lookups still validate every
candidate.

## The lane pool

`src/platform/lane_pool.sig` provides a fixed set of helper threads with
caller-owned control blocks. `run` grants only idle helpers, only to a
statement running alone (the caller's count of running statements is 1), only
when none of the last `contention_window` (32) requests saw another statement
running, and only while statements plus busy helpers leave CPUs of the budget
free. With several clients every scan therefore runs on its own statement's
thread: there the CPUs are already busy, and helpers would only add dispatch
and merge work (measured on hosted runners: 8 clients lost 2-5% with grants
allowed below half of the budget). Jobs live on the requester's stack until
every lane has returned.

## Validation

`contract-sql-scan-lanes` builds 140,000-row fact tables (dense NOT NULL and
nullable variants, with and without directory holes) and compares every lane
kernel with the same statement run on one thread, using a deterministic
helper-first runner, a lane-0-first runner and a real six-helper pool. It also
checks that lanes actually ran, lane key maps were used, the narrow fold was
taken, filter order is kept with and without synchronized scans, and an
oversized filter result fails exactly as it does serially.
`contract-lane-pool` covers chunk coverage, lane numbering, CPU-budget grants,
concurrent requesters and shutdown.
