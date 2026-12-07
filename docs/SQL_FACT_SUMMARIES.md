# Exact fact summaries

The lane kernels of `exec.sig` answer star-schema aggregates by scanning the
committed projection of the fact table: every query reads every fact row, so
its cost is rows x bytes per row however small its answer is. A fact summary
replaces that scan with a fold over a small dense table that the first reader
needing it builds from the same projection and that later readers reuse until
the fact table's commit sequence moves.

A summary is not a result cache. It holds no query text, parameters or
results. It holds exact partial aggregates of committed rows keyed by
properties of the data, and any query whose grouping and filters are functions
of those properties folds it, with its own parameters. It is exact, never
approximate, and every use is validated against the commit sequence of the
tables it was built from.

`Config.fact_summaries = 0` (the default) compiles the feature out.

## Dictionaries

A dictionary gives each value of a fact key column a dense ordinal
(`FactSummaries.Dictionary`: `ordinals` over the key's integer span, and one
representative key per ordinal).

| kind | one ordinal per | valid while |
|---|---|---|
| class | set of dimension rows that agree on every low-cardinality column | the dimension's `summary.csn` is unchanged |
| row | dimension row | the dimension's `summary.csn` is unchanged |
| domain | value of the key's span | always |
| held | value the committed fact holds, in value order | the fact's `summary.csn` is unchanged |
| unit | (a single ordinal, for one-key summaries) | always |

A class dictionary is derived from the dimension's own valid rollups
(`S.Rollup`, at most 64 groups per column, at most 10 columns, at most 4096
classes): a class is a tuple of rollup group numbers. Keys without a visible
dimension row have no ordinal.

A query never trusts a dictionary by shape. It first builds its own dimension
map (key to group, or key to passes-the-filter) exactly as the scan kernels do,
then checks the map against the dictionary (`factDictionaryFits`): every key of
an ordinal must reach the same group, and a key without an ordinal must reach
none. Only then may ordinals stand for keys. A class dictionary that fits is
narrowed to the fewest class columns the map depends on (`factClassMask`,
checked on the classes themselves), and the narrowed dictionary is cached like
any other. A map that fits no class dictionary uses the row dictionary.

## Summaries

A summary (`FactSummaries.Summary`) is keyed by the fact table, its
`summary.csn` and row count, and two or three dictionaries (index and build
generation). It holds dense planes over the product of the dictionaries'
ordinals: plane 0 counts rows, further planes hold the `i64` sum of each
integral, NULL-free column whose every subset sum fits `i64`
(`sumPrefixesFitI64`), and minimum and maximum planes are added when a query
asks for them. Rows whose key has no ordinal are not counted: an inner join
drops them too.

Two more forms share the storage:

- **prefix** summaries accumulate counts and sums along the second dictionary,
  which must be a held dictionary. A range filter on that column is then the
  difference of two cells per group.
- **presence** summaries hold one bit per (first ordinal, value of a column).
  `COUNT(DISTINCT column)` of a group is the population count of the OR of its
  ordinals' rows, written straight into the bitmaps the DISTINCT kernels
  already use.

A summary is built only when its cells are at most a quarter of the fact rows
(all of them for a prefix summary) and it fits `fact_summary_bytes`; a table
smaller than `fact_summary_rows` is never summarised.

## Consumers

Each consumer leaves its kernel's state exactly as the scan would have, so
grouping, HAVING, ordering, projection and errors are unchanged. Each returns
`false` before touching that state when it cannot use a summary, and the scan
runs.

| consumer | kernel it replaces | shape |
|---|---|---|
| `foldFactSummary` | `IndependentFold` | two dimensions, COUNT/SUM/MIN/MAX |
| `foldKeySummary` | `NarrowFold`, `NestedScan`, `scanPresentGroups` | one fact key, optional range on one other column |
| `foldDimensionSummary` | `DimensionLanes` | a dimension by a fact key (plain, CASE or formatted) |
| `foldDistinctSummary`, `lateDistinctSummary` | `DistinctScan`, the late DISTINCT rescan | DISTINCT counts per dimension group |
| `foldFactorSummary` | `FactorScan` | a join key under one or two membership filters |
| `foldPivotSummary` | `PivotFold` | CASE pivots over one dimension's class columns, with dimension filters and DISTINCT counts |
| `membershipSummary` | `projectMembership` | `key IN (SELECT key FROM fact WHERE range on one column)` |

Summaries apply only where the kernels' own guards already hold: a committed
reader (`committed_only`), a valid table summary no newer than the snapshot,
and a dense current projection.

## Lattice

`fact_lattice.sig` owns the cell layout (`Shape`: up to three axes of
ordinals, the last innermost) and every fold over planes, so code that
builds, maintains or reads summaries goes through `Summary.shape`,
`Summary.plane` and `Summary.presenceRows` and never computes an offset.

- **One fold.** `lattice.fold` sends every cell through one group map per
  axis (an ordinal's group, or absent) and merges counts, sums, minima and
  maxima into the group. A query's GROUP BY over class columns and a
  roll-up of a finer summary into a coarser one are the same operation:
  for a roll-up the group of a fine cell is the coarse cell.
  `foldFactSummary` is this fold; `foldPivot` adds per-cell CASE masks
  (conditional sums) and `foldBits` ORs presence rows.
- **Roll-up.** A summary that is asked for is first derived from the
  smallest finer ready summary of the same committed fact
  (`rollUpFactSummary`) and only otherwise built from the projection. The
  proof is per dictionary (`factCoarsens`): every key of a fine ordinal
  must have one coarse ordinal, and a key without a fine ordinal none. A
  unit axis (all keys) is derived only from a summary that dropped no fact
  rows (`Summary.dropped`). Typical: `(segment x tier) x region` rolls up to
  `segment x region`, and every narrowed class summary from the full one.
- **Presence per cell.** Presence rows may be keyed by two dictionaries, so
  `COUNT(DISTINCT c)` of a pivot group ORs the rows of exactly the cells its
  filter and CASE arms admit.
- **Membership by range.** Per-key minimum and maximum planes over the
  key's domain answer `EXISTS row with value <= to` (minimum) and
  `>= from` (maximum); a range bounded on both sides inside the column's
  values keeps the scan.
- **Class-evaluated maps.** A dimension map (`dimensionMap`, for the
  independent-dimension and pivot kernels) normally evaluates labels and
  filters for every key of the fact's key span, which for 100,000 customers
  costs more than folding a summary. When a syntactic proof
  (`classDependent`) shows that every label, dimension filter and later
  probe reads only class columns of the root dimension (and rows reached
  from them by key), every key of one class maps alike: the map is
  evaluated once per class representative and spread to the other keys
  (`spreadClasses`), with the kernel's own per-key filters applied per key.
  Representatives are each class's smallest key, so groups appear in the
  same order and with the same labels as the per-key map.

A class dictionary that cannot be built (too many classes, no room) is
remembered by a signature of its inputs and not attempted again while they
are unchanged (`FactSummaries.declined`).

## Concurrency and validity

Dictionaries and summaries live in static storage shared by every reader of
the process (`fact_summaries` entries of `fact_dictionary_bytes` and
`fact_summary_bytes`; the pages are touched only once an entry is built).
Nothing is allocated.

- Every entry has an atomic state word: a reader count, or the builder's
  exclusive bit. Readers pin with a compare-and-swap that fails while a builder
  holds the entry; a builder takes only an entry no reader holds. Nothing ever
  waits: a busy entry means the ordinary scan.
- One reader builds at a time (`FactSummaries.building`). A reader that would
  build while another does keeps its scan, so a burst of first uses costs one
  build, not one per session.
- A builder records the commit sequence before it reads and publishes only if
  it is unchanged afterwards. Readers match an entry on that sequence, so a
  committed change to the fact table, or to a dimension a dictionary came
  from, makes the old entries unreachable; they are replaced round-robin.
- A summary names its dictionaries by index and build generation, so a
  replaced dictionary can never be mistaken for the one a summary was built
  over.

Writes do not maintain summaries. The first summarised query after a commit to
the fact table rebuilds what it needs in one pass over the projection
(about the cost of one ordinary scan); a workload that commits to the fact
table between most reads therefore gains nothing and loses nothing but that
check.

## Verification

`contract-sql-fact-summaries` runs every consumer's shape in its summarised
form twice (build, then reuse) and in a form the summaries decline, and
requires equal cells, before and after committed inserts and updates of the
fact, updates and deletes of dimensions, and holes in the fact directory. It
also requires that the shapes are in fact answered from summaries
(`StreamStats.fact_summary_plans`), including the lattice shapes (CASE
pivots with DISTINCT counts, membership by one- and two-sided ranges,
multi-dimension roll-ups, a UNION ALL roll-up with class labels), that some
summary was rolled up from a finer one (`fact_summary_rollups`) and that
some dimension map was evaluated per class (`fact_class_maps`).
