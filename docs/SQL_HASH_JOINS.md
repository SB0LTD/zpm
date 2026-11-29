# Hash joins, hashed subqueries and IN-list paths

B12 wave 7, executor lane (PERF-01, PERF-02, PERF-11, LIM-07, LIM-29).
Everything here is allocator-free: tables live in the statement's query
workspace references, sized by the rows they hash. Every path is an
accelerator over the existing nested loop and returns the same rows in the
same order, with the same NULL semantics and the same errors.

## Why the results stay exact

SQL `=` over the admitted operands is `V.compare(a, b) == 0`
(`expr.sig compareOp`; every collation is deterministic, so text equality is
byte equality, and `bpchar` compares without trailing blanks). `V.hash`
agrees with `V.compare`: equal values hash equally, including numeric scales
(1.0 = 1.00), `-0` = `0` and `NaN` = `NaN`. A hash table is therefore only a
filter: a candidate is a build row whose key hash equals the probe's, and
the executor still evaluates the complete ON, WHERE or comparison on every
candidate. A NULL key never satisfies `=` and is left out of the table.

The skipped pairs must not hide an error the nested loop would raise, so
every other conjunct of the condition must be unable to fail
(`join_hash.sig infallible`): columns of any level, non-failing literals,
comparisons of those (not of records or arrays, not with an indeterminate
collation), AND/OR/NOT, IS tests and IN lists. Otherwise the nested loop
runs. Key operands are plain columns, through casts that keep the cell
(integer widening, varchar/text without a length), of one hashable cell
type (integers, boolean, text, bpchar, floats, numeric, date/time types,
uuid, bytea, money, pg_lsn, xid8, reg*, "char", enums).

Candidates of one probe are visited in ascending build position (chains are
built from the last row back), so output order equals the nested loop's:
outer rows in order, matching inner rows in scan order.

## Hash join (PERF-01)

`Exec.Query.join`, at each left-deep stage without a primary-key or
ordered-index probe, when at least two outer tuples meet at least 64 pairs:

- Keys come from ON (`a.x = b.y [AND a.z = b.w ...]`, up to four pairs
  combined) or, in a plan with only inner and comma joins, from WHERE
  (`FROM a, b WHERE a.x = b.y`).
- INNER, LEFT, RIGHT and FULL joins share the nested loop's bookkeeping:
  `any` decides LEFT/FULL null extension and the match bits decide
  RIGHT/FULL unmatched rows.
- The build is `2n + buckets` references (buckets: a power of two at least
  n). When that does not fit the workspace, the build positions are
  merge-sorted by key (`sort.mergeSort`, 2n references, half released) and
  each probe binary-searches its run of equal keys. When neither fits, the
  nested loop runs.

`StreamStats.hash_joins`, `hash_build_rows` and `sorted_joins` record use.

## Subqueries (PERF-02)

- `x IN (uncorrelated subquery)`, `= ANY`, `NOT IN` and `<> ALL`: the
  statement's cached rows get a hash table over their first column at the
  persistent top of the workspace on first use (lists of 8 or more rows).
  A match is TRUE; otherwise NULL when the list holds a NULL; otherwise
  FALSE, then negated for NOT IN, exactly as the scan decides. Row-valued
  IN, other operators and unhashable values keep the scan.
  `StreamStats.hashed_in_lists`.
- Correlated single-table subqueries (EXISTS, NOT EXISTS, IN, scalar,
  grouped) whose WHERE has `column = enclosing-query column` conjuncts get a
  per-statement hash memo: every visible row of the table in scan order,
  hashed by those columns, built once at the persistent top of the
  workspace. Each run reads only the rows whose key hash equals the
  enclosing row's; WHERE still filters them. This is the semi/anti join
  PostgreSQL plans for these shapes, in the executor's own terms: the
  subquery's grouping, ordering and LIMIT run unchanged over the same rows.
  Memos are used only by query statements (rows are computed before
  anything is written) and not when the table has a usable index path.
  `StreamStats.memo_builds`, `memo_probes`.
- An index path's bounds may be columns of an enclosing query, so a
  correlated subquery walks the inner side's index per enclosing row.

## IN lists (LIM-29) and primary-key lists

- Ordered-index IN lists take any number of values. Up to
  `index_list_capacity` (16) distinct values are sorted and walked in index
  order as before; longer lists walk each value in list order, then the
  versions are put in heap order without repeats (the simple path also
  requires a repeatable WHERE, which it judges during the walk).
- `primary key IN (bounds)` (`IndexPath.primary_list`) looks each value up
  through the primary key when no secondary index gives an equality: SELECT
  (single-table and general plans) and UPDATE / DELETE. The versions are
  read in heap order without repeats and WHERE is re-checked on each.
- Statement parameters (`$n` of PREPARE / EXECUTE) and routine variables
  count as constants for the primary-key probe (PERF-11/15).

## WHERE leaves (LIM-07)

WHERE, ON, UPDATE/DELETE WHERE, MERGE ON and policy conditions take any
number of leaf predicates. `Config.predicates` only sizes the compact scan
filters; their collectors already keep the general evaluator when a
condition has more leaves, so the binder no longer raises
`PredicateCapacity` for them. The frozen alpha recognizer is unchanged.

## Measurements

Engine only, ReleaseFast, the RAMSQL hosted profile (`perf` auditor's
Config), same WSL2 host and sitting; PostgreSQL 18.7 timed through psql
(includes a local round trip). See the B12 wave-7 executor report for the
full table; headline numbers:

| Query | before | after | PostgreSQL 18.7 |
|---|---|---|---|
| self-join on a non-key column, 10k | 1,479-2,173 ms | 1.12-1.23 ms | 1.28 ms (audit), 2.39 ms (busy host) |
| LEFT JOIN on a non-key column, 10k | 2,611 ms | 1.23-1.39 ms | 1.46 ms (audit), 2.21 ms |
| self-join, 100k | about 137 s (extrapolated) | 17.7 ms | 28.1 ms (busy host) |
| IN (subquery), 10k | 455-572 ms | 1.22-1.43 ms | 1.22 ms (audit), 1.63 ms |
| NOT IN (subquery), 10k | 436-543 ms | 1.14-1.45 ms | 1.41 ms (audit), 2.69 ms |
| correlated EXISTS, 10k | 2,430-2,944 ms | 2.0-2.5 ms | 1.15 ms (audit), 2.62 ms |
| correlated EXISTS, indexed inner, 10k | 1,883-2,410 ms | 3.9 ms (index per row) | - |
| `pk IN` 20 values, 100k table | 24.7-30.8 ms | 0.018 ms | 0.23 ms |
| EXECUTE of a prepared PK lookup | 310-454 us | 5.7-8.4 us | - |
| psql `\du`-like, 400 roles | 348 ms | 38 ms | - |

1k to 10k scales linearly (self-join 0.12-0.15 ms to 1.1-1.2 ms; IN 0.11-0.15 ms to
1.2-1.4 ms). Fixed per-statement costs (SELECT 1, point reads, single-row
INSERT) are unchanged within run-to-run noise in interleaved A/B runs.

## Validation

`contract-sql-executor` (`tests/test_sql_executor.sig`) runs every case in
an eligible form and in a nested-loop oracle form that hides a key behind
`+ 0`, `|| ''` or a correlation, compares the complete row sequences, checks
which path ran through the statistics, and fingerprints each bag of rows
against native PostgreSQL 18.7 (recorded from the same setup). It covers
NULL keys and NULL list members, duplicates, numeric scales, float zero and
NaN, bpchar padding, text/varchar, multi-key, comma and three-way joins,
derived tables, all four join kinds over a size matrix around the
thresholds, the sorted fallback, error equivalence with fallible
conjuncts, long IN lists and primary-key lists in SELECT/UPDATE/DELETE, and
conditions with more leaves than `Config.predicates`.
