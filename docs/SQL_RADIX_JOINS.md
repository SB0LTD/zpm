# Radix joins over committed projections

`src/core/sql/join_radix.sig`, hooked from `Exec.coreBlock` (`radixJoin`).

Dimension joins go through primary-key probes, dense key maps and the fact
summaries. A join of two large tables on columns that are not a primary key
(fact to fact, self joins, joins on non-key columns, EXISTS / IN over another
large table) used the general executor's hash join (`join_hash.sig`,
[SQL_HASH_JOINS.md](SQL_HASH_JOINS.md)): both inputs materialized as version
handles, every key hashed through the expression evaluator, every joined
tuple handed to the grouping operators. The radix join answers such a block
over the tables' committed column projections, with no tuple, cell or
handle per input row.

## What the existing hash join does, and its limits

`join_hash.sig` is a chained hash table in workspace references (codes,
links, buckets) used by `Exec.joinBuild`/`hashStage` for every left-deep
stage with equality keys, by hashed `IN (subquery)` membership, by the
correlated-subquery memo and by decorrelated blocks. Its limits for large
inputs:

- the inner side is always the later FROM item, whatever its size;
- both sides are lists of version handles (`sourceRows`), and each key is
  evaluated with `E.evalRef` and hashed with `V.hash` per row;
- the table is one chain array over the whole build: random accesses miss
  the cache once it outgrows L2;
- every joined tuple is emitted (or sunk into hash groups) through the
  evaluator; aggregates are folded per tuple through `Accumulator` cells;
- when the table does not fit, a sorted form and then passes over hash
  classes (`partitionedStage`) take over, each pass reading the whole inner
  side again.

## Shapes

A grouped block (GROUP BY or aggregates without it) that is either

- **a join**: two base tables, `JOIN`/`,` or `LEFT JOIN`, one to four
  equality keys between them, the second item without a primary-key or
  ordered-index probe; or
- **a semi or anti join**: one base table whose WHERE has exactly one
  `EXISTS` / `NOT EXISTS` over a block of one base table that the binder
  decorrelated on equality keys, or one uncorrelated `x IN (SELECT y ...)` /
  `x NOT IN (SELECT y ...)`.

Every other conjunct of ON and WHERE (and of the subquery's WHERE) must be a
filter on one side: an integral column compared with an integer literal or
bound parameter, or an integer `IN` / `NOT IN` list. For a LEFT JOIN, ON may
filter the inner side and WHERE the preserved side only. Keys are integral
columns (`smallint`, `int`, `bigint`), dates, or `text`/`varchar` columns
whose projection keeps a dictionary (mixed in any combination; NOT IN keys
are integral). Grouping keys are integral columns of either side; aggregates
are `COUNT(*)`, `COUNT(column)`, and `SUM`, `AVG`, `MIN`, `MAX` of integral
columns, without DISTINCT or FILTER. Both tables need at least 4096 rows,
current projections (`currentProjection`: committed-only statement, valid
summary no newer than the snapshot, projection covering the directory) and
no work limit on the session.

Anything else, and any state that does not fit, leaves the block to the
general executor; nothing has been observed by then, so it simply runs.

## Execution

1. **Count.** Each side is scanned in 64-slot blocks: live slots, pushed-down
   filters (decoded narrow columns compared in place) and non-NULL keys.
   An inner join builds on the side with fewer keyed rows; a LEFT join on
   its inner side; semi and anti joins on the subquery's table.
2. **Partition.** The build side's rows go into 2^bits partitions by the top
   bits of a 64-bit key hash, so that a partition holds about 8,192 rows
   (its keys, slots and chains fit L2). The phase is chunked: a histogram per
   chunk of 65,536 slots, then offsets per (partition, chunk), then a scatter
   per chunk into its own disjoint ranges. Chunks share nothing, so they can
   run on separate workers when parallel scans arrive; partitions stay in
   slot order.
3. **Probe.** A build of at most 32,768 rows is one chained table, probed by
   a streaming scan of the probe side (nothing materialized). A larger build
   partitions the probe side the same way and joins one partition at a time.
   Entries hold the key itself (one key) or the key hash (several keys,
   then compared column by column); a candidate is always compared exactly.
   Text keys are compared as build-side dictionary codes: each probe-side
   dictionary string is looked up once in the build side's dictionary.
4. **Fold.** Each joined pair (inner), each probe row with its matches or
   NULL-extended (LEFT), or each probe row with a match (semi) or without
   one (anti, NOT IN) updates a group table: a direct index for one integral
   grouping key whose bounds span at most 65,536 values, open addressing
   otherwise (at most 2^20 groups). States are counts, minima, maxima and
   exact i128 sums whose positive and negative parts are kept apart.
5. **Groups.** The groups are written as the grouping operators write them,
   sorted by key (`GroupSorter`, as `group`/`groupsRows` sort), and run
   through `projectGroup` (HAVING, select list) and `finish` (DISTINCT,
   ORDER BY, LIMIT).

## Why the answer is the general executor's

- Equality: integers and dates compare as stored; text compares by its
  dictionary bytes, which is SQL `=` (every collation is deterministic,
  `join_hash.sig`). NULL keys never match.
- LEFT JOIN: a probe row without a match is folded once with the inner
  side's columns NULL; COUNT(column) and SUM skip them, a grouping key of the
  inner side is a NULL group.
- EXISTS is never NULL: semi keeps rows with a match, anti rows without one
  (a NULL outer key has none). IN keeps rows with a match. NOT IN keeps every
  row when the filtered set is empty, none when it holds a NULL, and
  otherwise the rows whose (non-NULL) value it lacks.
- `SUM(int2/int4)` is a checked `bigint` sum in the general executor. The
  fold keeps the sum of the positive and of the negative inputs; when both
  fit `bigint` no partial sum in any order overflows. Otherwise the block
  declines and the general executor raises its own error (or not).
  `SUM(bigint)` and `AVG` are exact i128 totals in both.
- Group order, HAVING, projection, ordering and limits are the executor's
  own operators over the same group rows.

## Workspace

The join's state takes half of the statement's free workspace cells from the
top (`Arena`); the group rows are written below it and the top is restored
afterwards. It needs about 16 bytes per keyed build row and, when
partitioned, per keyed probe row, plus the chains of the largest partition,
the histograms (4 bytes per chunk and partition) and the group table. That is
less than the general hash join's handle lists and chains. A group table
beyond 2^20 groups, a region too small, or a sum that might overflow returns
`Declined`; the general executor then runs the block. Nothing spills.

## Statistics

`StreamStats.radix_joins`, `radix_semi_joins`, `radix_partitions`,
`radix_build_rows`, `radix_probe_rows`.

## Validation

`contract-sql-radix-join` (`tests/test_sql_radix_join.sig`) loads 60,000 and
40,000 rows and runs 25 cases in an eligible form and an oracle form that the
radix join declines but the general executor still hashes (an always-true,
infallible `(x.id <> -1 OR x.id = -1)` conjunct), comparing every cell of every
row in order: inner, comma and LEFT joins, EXISTS, NOT EXISTS, IN and NOT IN
(with a NULL in the set and with an empty set), NULL keys, duplicated keys,
multi-column, mixed integral/text and text-only keys, a self join, NULL
groups, aggregates without GROUP BY over rows and over none, HAVING, ORDER BY
an aggregate with LIMIT, prepared parameters, both the streaming and the
partitioned forms. It then checks an older REPEATABLE READ snapshot after
committed updates and inserts (declined, still exact), committed changes,
deleted rows (holes), a transaction's own writes (declined) and a rollback,
and a group table beyond its capacity (declined, exact).

## Not yet

- Text grouping keys and text filters (dictionary codes would serve both).
- Several sublinks in one WHERE (`q07`-like IN and NOT IN together), and
  joins of three or more large tables.
- Blocks without aggregates (the general hash join still emits their rows).
- Running the chunked partition phase on scan lanes.
