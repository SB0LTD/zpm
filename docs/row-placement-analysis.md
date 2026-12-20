# Row placement after UPDATE: analysis (round 10, lane rowplace)

Status: analysis only. No storage change is made on this branch; the owner
decides. Base: zpm r9/merged d32983a2. Regression evidence: the r9 full run
(`~/lanes/r9-merged/run/regression.diffs`). No speed numbers are claimed:
the comparisons below count work and memory touched, from the code. Only
dbMeter CI may measure.

## 1. The question

PostgreSQL writes an updated row's new version as a new heap tuple. For the
small tables of the regression suite (one page) the new tuple lands after
every existing tuple, so an unordered `SELECT * FROM t` after an UPDATE lists
the updated rows last. RamSQL keeps the logical row in its directory slot and
chains the new version onto it, so the row keeps its position.

Note on PostgreSQL itself: `heap_update` puts the new tuple on the *same page*
when it fits (HOT or not), otherwise on a page with free space, otherwise at
a new page. "Appended at the end" is exact only for one-page tables, which is
what the regression tests use. For large tables PostgreSQL's order after an
UPDATE is "end of the same page", not "end of the table".

## 2. How zpm stores rows today (src/core/sql/storage.sig)

- `RowSlot` (l.224): `rowid u64, generation u32, newest u32` = 16 bytes, four
  slots per cache line. `newest` is the head of the row's version chain.
- `Version` (l.231): row link, creation/deletion stamps, `older_link`. Cells
  live in `version_rows` / `integral_rows` (split banks) or inline.
- Directory: slots `[0, row_high)`; `row_index` hashes rowid -> slot
  (`findRow` l.5378, used by change-log replay, catalogs and row locks via
  rowid). Holes come only from reclaimed rows (`freeRow` l.6027) and are
  reused only when the directory is full with < 1/8 free (`reusesFreeSlot`
  l.6129); otherwise a full directory compacts (`compact` l.6133, O(row_high)
  moves, rebuilds `row_index` and presence, under `exclusive.require()`).
- Scan order: `PhysicalScan` (l.1252) walks slots `[0, row_high)` (fixed at
  cursor start) and resolves `visibleAt` (l.3940) per slot, newest first.
  exec.sig `sourceRowsBody` (l.2152) is the plain scan; index paths sort their
  version handles back into slot order ("heap order", exec.sig l.19604).
- Compact scan projection (`scan_values`, `scan_live`, `scan_nonnull`,
  presence bits, zone hulls), column-major, one lane per *slot*, up to
  `scan_high`. `scanPublish` (l.3892) writes a slot's lane at commit.
  Vectorized readers consume `scan_live` eight lanes at a time
  (exec.sig l.6352), so dead lanes cost read bandwidth.
- Read fast paths keyed on slot position:
  - `primary_directory` (l.5766, used by `lookupVersionAt` l.5879): when the
    integer primary key equals `base + slot`, a point lookup goes straight to
    the slot (prefetches newest + key cell) with no hash probe.
  - `column_order` proofs (`noteOrder` l.5784, used by exec.sig `layoutOrder`
    l.18722): a column proven increasing/decreasing over physical slots lets
    ORDER BY [LIMIT] read in stored order instead of sorting.
- Every version is indexed: `indexKey` (l.5755) inserts the new version into
  the primary key hash and every secondary hash/tree. There is no HOT;
  index entries point at versions, not slots.

### What an UPDATE costs today

`placeUpdate` (sql.sig l.34285) and publication (`mvcc.sig stamp` l.414):

1. `ensureTableVersions` (one version; reclaims only if the arena is full).
2. `createVersion` (storage l.5957): pop/bump a version, write its header
   and cells, publish `rows[row].newest` (the slot line the scan or lookup
   that found the row already touched).
3. `markDeletion` on the old version (header line already hot).
4. `indexKey`: bounds, `noteOrder` (keeps a proof when the column value is
   unchanged), `notePrimaryDirectory` (same slot, same key: stays valid),
   one entry per index (PK hash + each secondary).
5. Commit: `summarizeUpdate`; `scanPublish(new)` overwrites the *same* lane
   (lines that already hold the row's old lane); stamp both versions.
6. Reclaim (`mvcc.reclaim` l.506 -> `reclaimVersion` l.6039): walk the
   chain from `newest` (one step), unindex the old version from each index,
   free it. The row slot stays: no hole, no directory or `row_index` change.

No row-slot allocation, no `row_index` change, no projection growth, and an
UPDATE can never fail for lack of row slots.

## 3. What "append the new version at the scan end" would cost

Design that would reproduce PostgreSQL's order (the cheapest correct one I
found):

- `placeUpdate` allocates a new directory slot at `row_high`
  (`ensureRowSlot` + `allocRow`), creates the new version there with
  `older = 0`, marks the old version deleted. The old slot keeps the old
  version for older snapshots (MVCC stays per-slot, `visibleAt` unchanged).
- The logical row identity (rowid, used by row locks `rowHolders`, replay
  `findRow`, ALTER rewrite records) moves to the new slot: `unindexRow(old)`
  + `indexRow(new)` on `row_index`, reverted on abort.
- `successor` (l.3966, used by EvalPlanQual `target` sql.sig l.31397 and
  `keysKept` l.31457) must follow rowid -> newest slot instead of the
  in-slot chain; `versionBefore`/`pruneRow`/ALTER rewrite must skip old
  slots whose row moved (they currently assume one chain per slot).
- Replay (change_log.sig l.4178) must append the same way so a restart
  keeps the order (the durable format can stay: records carry the rowid).
- Commit must also `scanPublish(old, false)` (dead lane) besides writing
  the new lane at `row_high` (`scanEnsure` grows `scan_high` and zero-fills
  the new lane of every column, presence and zone blocks).

### Writes: strictly more work than today

| step | in place (today) | append |
|---|---|---|
| version alloc + cells | 1 | 1 |
| index entries (PK + secondaries) | 1 insert + 1 delete each | same (no HOT either way) |
| row slot | none | `ensureRowSlot` + `allocRow` (cold slot line, `row_high` publish) |
| `row_index` | none | unindex old + index new (2 probes), again on abort |
| projection at commit | overwrite 1 lane | write 1 new lane (+ zero-fill on growth) + mark old lane dead |
| reclaim | free old version | free old version + `freeRow` (unindex, free list) |
| later | nothing | compaction: O(row_high) slot + lane moves + `row_index` rebuild, exclusive |
| failure modes | VersionCapacity only | also RowCapacity (53200) when a static directory is full and pinned snapshots block vacuum |

Index maintenance is equal (both index every version), so there is nothing
to win back there: appending is never cheaper for writes.

### Reads: worse, on exactly the paths RamSQL is fast on

- **Holes.** Every UPDATE eventually leaves a dead slot. Today only DELETE
  does. Holes stay until the directory fills and compacts (or are reused
  from the middle when < 1/8 free, which breaks PostgreSQL order anyway).
  A full scan walks `row_high` slots, not live rows: on an update-heavy
  table up to the directory capacity (bank growth makes that up to ~2x live).
- **Projection sparsity.** The column-major lanes grow with every UPDATE
  instead of being overwritten; vector scans read the dead lanes
  (`scan_live` mask, exec.sig l.6352), and zone/presence blocks cover more
  slots per live row.
- **Primary directory disabled.** `notePrimaryDirectory` requires
  `key == base + slot`; the first UPDATE of a non-tail row moves it and
  disables the hint for good (until reset). Point lookups fall back to the
  hash probe path (`lookupVersionAt` l.5903).
- **Order proofs lost.** An updated row reappears at `row_high` with its old
  key, so `noteOrder` turns the primary key's increasing proof `unordered`;
  ORDER BY [LIMIT] on the key loses its stored-order path (`layoutOrder`).
  In place keeps every proof of an unchanged column.
- **Compaction pauses.** Compaction runs under `exclusive.require()` and is
  O(table); today it follows deletes, with append it follows updates.
- Parallel / synchronized scans: neutral (a cursor fixes `high` at start, so
  appended rows are invisible to it either way).
- Hot small tables (pgbench `branches`/`tellers`, counters, queues) are
  updated every transaction: each would churn row slots and lose the dense
  key path.

Conclusion: appending is more expensive for writes and worse for reads.
By the owner's rule ("if changing to postgres's way is more efficient we
should do it, if not, let's think more"), it should **not** become the
storage behaviour. I did not prototype it.

## 4. Alternatives, with their costs

A. **Keep in place; accept the divergence (recommended default).** Zero
   cost. The ~83 hunks below stay. Document it in the RamSQL scope note as a
   physical-order difference: SQL leaves unordered result order unspecified,
   and every one of these hunks is a pure permutation of a result without
   ORDER BY.

B. **Gate rule: compare an unordered result set as a multiset.** A harness
   change in RamSQL's `tools/regress/run_regress.py`, the owner's decision
   like the EXPLAIN mask: when a hunk is a pure permutation of the rows of one
   result whose statement has no top-level ORDER BY, it does not count.
   Product cost zero. It also covers the ~80 other pure-reorder hunks (join
   output order, recursive CTE order, CLUSTER, partition order: ~260 rows).
   Risk: it would hide a real ordering bug inside such a result; keep it
   strictly to "no ORDER BY in the statement" and to whole-result
   permutations, and report the masked count separately.

C. **Opt-in "heap order" storage mode (off by default).** The append design
   of section 3 behind a run-time database setting (not a GUC users toggle
   per session), used by the regress harness only. Reads in the default
   mode are unchanged in code (`visibleAt` is not touched: the appended
   version has `older = 0`); writes pay one predictable branch in
   `placeUpdate` and replay. Cost: a second storage behaviour to test
   (successor-by-rowid, abort re-pointing, replay, ALTER rewrite, compaction
   with moved rows), and the gate would then test a mode the product does not
   run by default. Same reasoning as the regress-helpers test build, but this
   one changes MVCC code paths, so it carries more risk.

D. **Scan the version arena instead of the directory** (versions are bump
   allocated, so arena order resembles PostgreSQL's tuple order). Rejected:
   the arena holds dead versions, is ~2x the directory, and the compact
   column projection is per slot, so vector scans could not use it.

E. **Sort scans by last-change stamp.** Rejected: adds a sort to every
   unordered scan (reads first).

F. **Append only for small tables (one "page").** Matches PostgreSQL's rule
   for small tables exactly, but the hot small tables of OLTP (branches,
   tellers, counters) are the worst case of section 3, and order would change
   behaviour at a size cliff. Not recommended.

Recommendation: A for the product, plus B if the owner wants these files
exact in the gate. C only if the owner wants the gate to stay a pure textual
compare and accepts a second storage mode.

## 5. Interaction with other lanes

- **syscols:** PostgreSQL shows a new `ctid` after UPDATE. If `ctid` is
  derived from the *version* index (bump allocated, so a new version gets a
  new, higher number) rather than the slot, updated rows show a changed ctid
  as PostgreSQL does, independent of this decision. Deriving it from the
  slot would show an unchanged ctid under A.
- **regress (RamSQL harness):** owns alternative B.

## 6. Regression hunks that depend on row placement

Method: hunks in `regression.diffs` whose removed and added lines are the
same multiset (pure permutations), attributed to this cause when a table the
query reads was changed by UPDATE / MERGE / ON CONFLICT DO UPDATE / an FK
cascade earlier in the file, then checked by reading the hunks (the updated
rows appear last in PostgreSQL's output and in place in RamSQL's). Script:
`scratchpad/r10/rowplace_hunks.py`. Mixed hunks (a reorder plus another
difference, e.g. NOTICE order from per-row triggers or `f_leak`) are not
counted, so the totals are a lower bound.

| file | hunks | moved rows | expected-line starts |
|---|---:|---:|---|
| foreign_key | 18 | 41 | 77 138 151 164 184 253 266 279 571 593 669 692 714 780 805 830 1501 1510 |
| update | 6 | 14 | 86 112 125 140 167 198 |
| merge | 9 | 13 | 300 1000 1013 1037 1078 1331 1348 2484 2500 |
| constraints | 6 | 11 | 356 460 570 701 717 728 |
| rowsecurity | 3 | 11 | 1982 3045 3062 |
| updatable_views | 3 | 9 | 2047 2294 3361 |
| insert_conflict | 5 | 8 | 552 561 572 583 596 |
| portals | 2 | 7 | 1170 1190 |
| arrays | 5 | 7 | 129 141 151 160 316 |
| with | 3 | 6 | 2750 3587 3600 |
| rules | 4 | 5 | 254 263 396 2930 |
| inherit | 4 | 4 | 157 231 276 350 |
| transactions | 4 | 4 | 517 533 549 564 |
| triggers | 2 | 3 | 1304 3199 |
| identity | 2 | 3 | 222 238 |
| case | 1 | 1 | 323 |
| generated_stored | 1 | 1 | 172 |
| jsonb | 1 | 1 | 5249 |
| plpgsql | 1 | 1 | 1618 |
| domain | 1 | 1 | 325 |
| rowtypes | 1 | 1 | 159 |
| returning | 1 | 1 | 93 |
| **total** | **83** | **153** | (~306 diff lines) |

`case` would become exact (its only other hunk is EXPLAIN, which the gate
masks). Not this cause (other pure reorders, ~82 hunks / ~260 rows): join
output order (join, 24 hunks), recursive CTE order (with), CLUSTER (cluster),
partition order (insert, partition_prune), geometry/numeric/select scan or
join order, plpgsql 1661 (2 before 100: not an end-of-heap order).
