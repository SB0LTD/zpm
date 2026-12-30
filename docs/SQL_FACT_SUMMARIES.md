# Exact fact summaries

The lane kernels of `exec.sig` answer star-schema aggregates by scanning the
committed projection of the fact table: every query reads every fact row, so
its cost is rows x bytes per row however small its answer is. A fact summary
replaces that scan with a fold over a small dense table that the first reader
needing it builds from the same projection, and that every later commit to the
fact table keeps current: publication applies each committed row change to it
in place (see [Writers](#writers)).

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
| class | set of dimension rows that agree on every low-cardinality column | the dimension's `summary.csn` is unchanged, or writers moved it (a dimension update that keeps each row's key and class values) |
| row | dimension row | the dimension's `summary.csn` is unchanged, or writers moved it (a dimension update that keeps each row's key) |
| domain | value of the key's span | always |
| held | value the committed fact holds, in value order | writers move it with the fact's `summary.csn` while every added value has an ordinal |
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
  it is unchanged afterwards. Readers match an entry on that sequence and the
  fact's row count. Writers move an entry to each new sequence as they apply
  the commit (below); an entry a writer could not maintain keeps its old
  sequence and becomes unreachable. A committed change to a dimension a
  dictionary came from makes that dictionary, and the summaries over it,
  unreachable, unless writers moved it (below: an update that keeps every
  key and class value). Unreachable entries are replaced round-robin.
- A summary names its dictionaries by index and build generation, so a
  replaced dictionary can never be mistaken for the one a summary was built
  over.

## Writers

Publication (`mvcc.stamp`) and change-record replay report every committed
row change of a table, with its removed and added values, through
`Storage.fact_observer` before the table summary moves
(`fact_summary_writer.sig`; the executor installs the observer when it first
builds a summary). Each summary of that table that is current at the change's
prior sequence and row count takes the delta and moves to the new sequence:

| part | added row | removed row |
|---|---|---|
| count and sum planes | exact add | exact subtract |
| prefix planes | add to the row's cell and every later cell of its row | subtract likewise |
| minimum and maximum planes | exact (`min`/`max` with the value) | exact unless the value is the cell's extreme: then that plane is dropped |
| presence bits (`COUNT(DISTINCT)`), per first ordinal or per cell of two | exact (set the bit) | the entry is dropped |
| `dropped` (rows no cell counts) | +1 when the row's key has no ordinal | -1 likewise |
| held dictionary | kept if the value has an ordinal, else dropped | kept (the value's ordinal may keep empty cells) |

An update is a removal and an addition (the addition first, so a changed value
is less often a cell's extreme); an update that leaves every column an entry
reads unchanged touches nothing. A dropped plane or entry is rebuilt by the
next reader that needs it, in one pass as before; a query that needs no
dropped part keeps using the entry. Per-cell counts of extremes and of
presence bits would let removals stay exact too, at several times the bytes;
they are not kept.

A key with no dimension row has no ordinal in a dimension dictionary: the row
is not counted, exactly as the build and the inner join leave it out, and
nothing is rebuilt; `dropped` counts it, so a roll-up to an axis of all keys
(which requires `dropped == 0`) declines that summary as a source. Roll-ups
need nothing else from writers: a rolled-up summary is an ordinary entry,
maintained on its own from the change, and a source is used only while
current. A later dimension commit that adds the row moves the
dimension's sequence and rebuilds the dictionary and its summaries. A value an
entry cannot place drops the entry: a key outside the dictionary's span, NULL
or a non-integral value in a column the entry reads, a fact value a held
dictionary lacks, a sum that would overflow or no longer meet
`sumPrefixesFitI64`, a prefix row wider than 65536 cell-planes, or a commit
whose deltas would rewrite more plane cells of the entry than rebuilding it
(about rows x planes: a bulk update of the whole fact). A dimension
commit that moves keys to other classes still makes its class dictionary
unreachable; it is rebuilt.

A dimension update that keeps a row's key (integral equality) and, for a
class dictionary, every class column's value (`V.compare`, the equality its
rollup groups by, while that rollup is valid) maps every key to the same
ordinal: writers move each dictionary over that dimension that is current at
the change's prior sequence to the new one, and the summaries over it stay
current. Any insert or delete of a dimension row, or an update that changes a
key or class value, leaves the dictionary at its old sequence (rebuilt by the
next reader). Without this, every update of a dimension row (say, one
customer's non-class column) sent every reader of every summary over that
dimension through a rebuild, which held writers behind long reads (RamSQL
mixed read/write concurrency).

Rolled-back transactions publish nothing, so they never reach a summary.
Row-directory compaction and VACUUM move or free slots without changing what
is committed and leave summaries as they are. A relayout that rebuilds the
table summary resets its row count, so no entry matches and all are dropped.

### Snapshots

The committed projection that summaries describe is itself updated in place
at publication, so it only ever describes the newest commit. Readers use it,
and the summaries, only when their snapshot is at or past the table's summary
sequence (`committed_only`, `summary.csn <= snapshot`); a snapshot older than
the last commit to the fact reads the versions through MVCC, exactly as
before. Summaries follow the same rule rather than keeping one generation per
commit: an entry records the sequence it is current at (its `csn`), a reader
uses it only when that is the table's current sequence, and older readers
scan. So a reader at snapshot S sees exactly the commits at or before S.
Keeping generations would only help readers that the projection already
sends to MVCC.

Writers never wait. A writer takes an entry with the builder's try-lock and,
if a reader or builder holds it, leaves it at its old sequence, which no
reader matches once the table moves. RamSQL publishes while no reader of the
tables it changes holds its data gate
([SQL_PUBLISH_BESIDE_READERS.md](SQL_PUBLISH_BESIDE_READERS.md)), so no reader
observes a half-applied commit, of the projection or of a summary. A reader of
other tables may be in, and may build or replace an entry at the same time:
the entry's lock keeps the two apart. A builder that races a commit
already discards its result (it publishes only if the sequence did not move).

### Not a read cache

A summary holds no query text, parameters or results, and writers maintain it
at commit as they maintain the projection, rollups and indexes: it is an
exact secondary index of aggregates over committed rows, readable by any
query whose groups and filters it can express, with that query's own
parameters. It is never consulted by a reader it does not describe and never
answers from a superseded state. The dbMeter rule against application read
caches therefore does not apply to it, any more than to a B-tree index.

## Verification

`contract-sql-fact-summaries` runs every consumer's shape in its summarised
form twice (build, then reuse) and in a form the summaries decline, and
requires equal cells, before and after committed inserts and updates of the
fact, updates and deletes of dimensions, and holes in the fact directory, and
that a dimension update keeping every key and class value rebuilds nothing. It
also requires that the shapes are in fact answered from summaries
(`StreamStats.fact_summary_plans`), including the lattice shapes (CASE
pivots with DISTINCT counts, membership by one- and two-sided ranges,
multi-dimension roll-ups, a UNION ALL roll-up with class labels), that some
summary was rolled up from a finer one (`fact_summary_rollups`) and that
some dimension map was evaluated per class (`fact_class_maps`).

Its mixed read/write part interleaves commits with reads: appended rows must
rebuild nothing (`StreamStats.fact_summary_builds`); updates of measures, keys
and extremes, a key without a dimension row and several commits between
reads must stay exact and summarised; a REPEATABLE READ snapshot taken before
later commits declines the summaries and keeps its own answer while new
readers get the commits from maintained summaries; a writing transaction
reads its own uncommitted rows (summaries declined) and its rollback leaves
the summaries current; after deletes, VACUUM and refilled holes, the summaries
writers kept through the deletes answer again with fewer rebuilds than
summarised shapes.
