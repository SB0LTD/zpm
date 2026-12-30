# Filtered folds and linear predicates

Exact fact summaries answer aggregates whose WHERE is proven true for every
committed row. Several typed kernels (typed groups, dimension folds, nested
folds) share that gate: `factPredicateProven(p.where)`. A real filter, such as
a range on a measure, a date window or a key range, therefore used to leave
the analytics lane for row evaluation on the statement's thread. This change
adds two pieces for those statements.

## Filtered single-table folds (`filteredFold`, exec.sig)

Taken by `streamGroup` after the existing single-table kernels decline, when:

- the table's compact projection is the statement's view (committed-only,
  current summary CSN, `scan_high == row_high`), exactly as for
  `typedMultiGroup`;
- there is no GROUP BY, or one integral key column whose conservative bounds
  span a dense domain within the workspace budget (one extra bucket holds NULL
  keys);
- every aggregate is COUNT(*), or COUNT/SUM/AVG/MIN/MAX of an integral
  column or of a column expression below (`foldItems`; no FILTER or
  DISTINCT), with the same prefix proof as `typedMultiGroup` for SUMs
  (an expression's prefix proof uses its value interval);
- the WHERE is a conjunction (`foldConjuncts`) of compact predicates
  (`factorPredicates`: comparisons of a column with an integer literal or
  parameter, IN/NOT IN lists, linear forms below, and conjuncts the bounds
  already prove) and of `expression op constant` comparisons (either side),
  with at least one predicate or expression left to apply.

### Column expressions (`scan_expr.sig`)

An integer expression over at most four integral columns of the table,
literals and parameters, by `+`, `-`, `*` and unary `-`/`+` (for example
`s.quantity * s.discount_pct` or `s.amount_cents - s.cost_cents`), compiles
to a stack program of at most 16 steps. It is accepted only if, over the
columns' conservative bounds (every version ever inserted, never narrowed),
every node's value interval lies within that node's type, so evaluation can
never raise and wrapping i64 arithmetic is exact; otherwise the statement
keeps row evaluation and its overflow error. A fold holds up to eight
programs; identical programs (the same expression in several aggregates)
are evaluated once.

Per 64-slot block, each program decodes its columns from the compact
projection and evaluates column-wise; a row's value is NULL when any of its
columns is (`scan_nonnull`, one bit plane per column). Comparisons AND `valid & compare` into the
block mask after the compact predicates; aggregates read the value of each
selected row.

Tables of at least 65,536 slots go a zone at a time instead
(`docs/SQL_BATCH_FOLDS.md`), with the same answers. In smaller ones each
64-slot block starts from its live mask and ANDs every predicate's mask
(`predicateMask`: offset-space compares at the column's stored width, block
presence filters, zone maps). Selected rows add into per-key buckets of
`FactorAggregate` channels (i128 totals; MIN/MAX keep the extreme in the
total once the channel's count is non-zero, and lanes merge extremes). HAVING, projection, ORDER BY and
LIMIT keep the ordinary implementation, as in the other typed kernels.

### Parallel scan within one query

The scan runs through `runLanes`: lane 0 is the statement's thread, helpers
come from the owner's `LaneHook` (RAMSQL's lane pool), which grants only idle
helpers to a statement running alone; under concurrent load every statement
keeps its own thread (docs/SQL_SCAN_LANES.md). Chunks of 16,384 slots are
claimed from one atomic counter; each helper folds into its own copy of the
buckets (`laneStates`, from the query arena, at most half of the remaining
scratch), and lane 0 adds them after the scan. Lane 0 charges every scanned
slot to the statement's work control, so cancellation and work limits apply.
Nothing allocates; no SQL expression runs on a helper.

## Dimension kernels under a filter (`selectedDimensionGroups`, exec.sig)

The dimension kernels (`dimensionDistinctGroup`, independent dimensions,
`dimensionGroup` numeric and date keys) require a WHERE proven true for every
committed row. When the WHERE is instead a conjunction of compact predicates of
the fact table (`factorPredicates`, linear forms included), and no earlier
kernel answered (the dimension kernels on the table itself and `factorGroup`,
which may fold fact summaries: a prefix summary answers a key range in
microseconds, while a view must mark every slot and may use no summary),
`streamGroup` marks the selected slots in a private live map (workspace bytes,
one per slot; zone maps and presence filters skip blocks), then runs those
kernels on a view of the fact table:

- the view is a copy of the table descriptor in the workspace; it shares the
  committed projection and replaces `scan_live` with the selected map;
- its summary counts the selected rows, and a column counts as NULL-free only
  if it is NULL-free in the whole table (otherwise -1, "some"), so the dense
  and NULL-free shortcuts never apply to a selection they do not describe;
- `factPredicateProven` is true for the view only, while it runs;
- fact summaries, fact dictionaries and presence records decline any view
  (`selectedPartial`), because they describe every row of the table. When the
  bounds prove every conjunct (`s.id + 0 <> $1`), the view is the table's
  projection unchanged, still without summaries: proofs stay syntactic.

The kernels' own lane split, merge and output are unchanged. Snapshots that
are not the committed projection's decline as before.

## Linear predicates (`scan_linear.sig`)

`E op k` where E is one integral column combined with integer constants by
`+`, `-`, `*`, unary `-` and `+` (nested, at most eight levels) is
`s * c + o op k` for exact integers s, o, so it equals one comparison of the
column (`c op' k'`, with floor/ceil rounding and a flipped operator for
negative s), or a predicate true or false for every non-NULL value (s = 0,
inexact equality, targets beyond i64). NULL behaves as before.

The rewrite is taken only when evaluation could never raise: over the
column's conservative `integer_bounds` (every version ever inserted, pending
and aborted ones included, never narrowed), every intermediate node's value
must fit that node's type (int2, int4, int8). Otherwise the predicate keeps
expression evaluation and its overflow errors. So `id + 0 <> $1`,
`amount_cents - 100 > $1` or `quantity * 2 >= $1` become compact predicates,
while `amount * 4611686018427387904 > 0` still raises.

Proofs stay syntactic: `committedPredicateProven` (which lets summaries and
proven-WHERE kernels drop a conjunct) does not use the rewrite, so a linear
tautology such as `s.id + 0 <> $1` still scans. Teaching the prover the
linear form is a separate decision (it changes which statements summaries
answer).

## Validation

- `contract-sql-filtered-dimensions`: DISTINCT, label-and-fact-key, date-key,
  two-dimension and HAVING/LIMIT shapes under tautologies, measure ranges,
  key ranges with linear forms and empty selections, against row evaluation
  on four lane runners; before and after whole-table fact summaries exist,
  on NULL-bearing facts, and after deletes and updates.

- `contract-sql-linear-predicates`: 600 random linear forms (all six
  comparisons, positive and negative scales, NULLs) on four statement shapes
  against a database without the compact projection; rounding at exact and
  inexact multiples; constant forms; targets beyond i64; overflow cases that
  must keep raising (including bounds widened by an aborted insert).
  160 rounds of multi-column expressions (as aggregate arguments, WHERE
  comparisons on either side, grouped and ungrouped, NULLs included) must
  take the filtered fold; possible overflows (`s*id*1000000`,
  `SUM(g*2147483647)`) keep raising.
- `contract-sql-parallel-scan`: 150,000 rows; every filtered fold (MIN/MAX
  included; measure
  ranges, date windows, IN lists with linear forms, nullable keys and
  measures, empty selections, the summaries' declined tautology) against the
  same statement spelled so only row evaluation can run it, then on a
  helper-first serial runner, a lane-0-first runner and a real seven-helper
  pool; again after deletes and updates.
