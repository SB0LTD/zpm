# Batched folds

`scan_batch.sig` folds filtered, star-joined and factorized aggregates over
large tables a zone (1,024 slots) at a time. The row-at-a-time kernels it
replaces above `Work.batch_min_rows` (65,536 slots) stay for smaller tables,
whose cost is setup, not rows: their paths have no change but one comparison
per statement. `EXPLAIN` names the same plan, because the plan is the same;
`stream_stats.batch_scans` counts the scans that ran this way.

## Why

At 8 to 16 million rows a statement costs about 3.2 ns of processor time per
fact row at every size, so the lead over engines whose cost per row falls with
size shrinks. The row kernels spent that time on:

| per row | row kernel | batch |
| --- | --- | --- |
| dimension probe | one branch per root, taken at random by a selective filter (about 15 cycles each time it is guessed wrong) | no branch: the write position advances or not |
| dimension map | 4 bytes per key | one bit per key when every key has one class, one byte for up to 255 classes (large scans only) |
| aggregates | a switch on the kind, a NULL test and a 128-bit add for each | one loop per aggregate at the column's stored width, a 64-bit add when the bounds prove the sum fits |
| COUNT(DISTINCT) | a locked OR | a plain OR unless helper lanes share the bitmap |
| zone test | 16 per zone and predicate | 1 per zone and predicate, none for the rest of the zone once it decides |

## The steps

1. `select`: for each predicate the zone's hull (`docs/SQL_ZONE_MAPS.md`)
   answers none, all or compare. None skips the zone; all drops the predicate
   when the column holds no NULL. Equality stays with the finer block presence
   filter. The remaining predicates give a mask per 64 slots, and the set bits
   become a list of 16-bit positions.
2. `probe`: each root's key is looked up for the whole list. A row without a
   qualifying dimension row is overwritten by the next one.
3. `addKey`: fact keys extend the group number (`value - low`, and one more
   bucket for NULL in filtered folds).
4. Expression comparisons filter the list again, 64 rows at a time.
5. One loop per aggregate. `COUNT(*)`, and the counts of columns without
   NULLs, cost nothing per row: `finish` copies the group's row count.

`finish` runs once per lane, before lanes merge and before a state is read. It
also extends sums kept in the low half of their 128-bit total, which `fits`
allows only when `rows x bound` lies within 64 bits for every subset of rows.

## Expected effect

Arithmetic, not measurement (3 GHz, one core):

- star join, two selective roots: about 2 cycles per row less from the
  branches and about 3.5 per selected row from the adds, 0.6 to 1.2 of the
  3.2 ns;
- `COUNT(DISTINCT)` on one lane: 18 to 20 cycles per selected row;
- a predicate a zone decides at 16 million rows: 15,625 tests instead of
  250,000.

To measure it alone, run the same statement with `batch_min_rows` at the
largest `usize` (rows) and at 0 (batch). RAMSQL's `ramsql-scan-oracle` takes
`rows` or `batch` as its fourth argument.

`contract-sql-scan-batch` compares both kernels and ordinary evaluation on
one thread and on helper lanes; `contract-sql-star-groups` runs each of its
shapes both ways.
