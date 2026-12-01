# Planner forms: correlated subqueries, subquery reuse and canonical forms

Planner lane. The aim is that a query costs what its best equivalent form
costs: a correlated subquery costs what the join it means costs, an
uncorrelated subquery costs what the same block costs as a WITH query, and
two spellings of one predicate bind to one plan. Every rule here is a
general rewrite over bound plans: none knows a table, a column or a
statement, and nothing is kept between statements. Everything is
allocator-free: keyed rows, memos and plan copies live in the statement's
query workspace and go with it.

`tests/test_sql_decorrelate.sig` holds the contract for the correlated
part: every case runs as planned, as written (`Work.written_only`, the
oracle) and against native PostgreSQL 16, with stream statistics proving
the path and ExecutionControl work units proving the cost at two sizes.

## Correlated blocks

A block (a sublink's query, a LATERAL item) is correlated when it, or a
block inside it, reads a column of an enclosing block. The binder counts
those references per block (`Plan.outer_refs`, through every block on the
scope chain) and lists the distinct enclosing columns behind them
(`Plan.params`).

### Decorrelation (`Plan.decor`, `binder.sig decorrelate`)

A correlated scalar subquery, EXISTS / NOT EXISTS, IN / NOT IN / ANY / ALL
or LATERAL block is bound without its correlation when:

1. Every reference to an enclosing block, from the block or any block
   inside it, is one side of a top-level WHERE conjunct
   `inner column = outer column`: plain columns through casts that keep
   the cell (integer widening, varchar/text without a length), of one
   hashable cell type (`join_hash.sig`). At most four such pairs. Without
   those conjuncts the block reads nothing outside itself.
2. The block is a join of FROM items with WHERE and optional aggregates,
   GROUP BY and HAVING. DISTINCT, ORDER BY, LIMIT / OFFSET, window
   functions, set-returning targets, TABLESAMPLE, a LATERAL item inside, a
   locking clause and set operations keep the block as written: their
   result depends on the rows of one key being the only rows there are.
   An aggregate without GROUP BY that has a HAVING clause also stays as
   written (a key whose group HAVING rejects would look like a key
   without rows).
3. No index of the block's only table serves the correlation key. Such a
   block already reads just the key's rows through the index for each
   outer row and needs no workspace; it stays as written.

The decorrelated block is an ordinary uncorrelated plan: the residual
WHERE, the same joins, and the inner key columns as hidden trailing output
columns. When it aggregates (or has GROUP BY / HAVING) the keys become
trailing GROUP BY keys; a plain EXISTS keeps only its distinct keys. It
runs once per statement through every path an uncorrelated block has (hash
joins, primary-key probes, streamed and typed grouping), its rows stay at
the persistent top of the workspace hashed by key (`exec.sig decorBuild`),
and each outer row costs one probe (`decorRows`). So the work is O(outer
rows + inner rows).

Why the rows are the same. The rows of the written block for an outer row
are the rows of the join that pass the residual WHERE and whose key
columns equal the outer values. `=` on the admitted operands is
`V.compare == 0`, which grouping and the hash agree with, so those are
exactly the rows (or the one group) of the decorrelated block with that
key:

- A NULL key on either side equals nothing: NULL inner keys are left out
  of the table and a NULL outer value finds no row.
- EXISTS is "a row with the key"; NOT EXISTS its negation.
- IN / NOT IN / ANY / ALL run the existing three-valued comparison over
  the key's rows only: a NULL among them makes a non-match NULL, no row
  makes IN FALSE and NOT IN TRUE even for a NULL left operand.
- A scalar subquery reads the key's single row; more than one row for a
  key that an outer row asks for is 21000, and keys nobody asks for raise
  nothing.
- An aggregate without GROUP BY yields one row even over no input (COUNT
  0, the others NULL). For a key without rows the executor produces that
  row itself (`decorEmpty`), once per statement. With GROUP BY a key
  without rows yields no row (NULL), as written.

Errors. The keyed run evaluates rows that no outer row may ever ask for,
so it decides no error: when it fails on a row, the block's written form
runs for each outer row instead (`decorPerKey`: a copy of the plan with
the written WHERE and index path, kept at the persistent top), and that
run alone decides whether the statement fails. The same fallback applies
where the keyed run may not happen at all: data-modifying statements
(their subqueries always run as written), blocks under a locking clause,
and statements with a function whose calls cannot be repeated or moved
(volatile functions, routines).

`StreamStats.decor_builds`, `decor_probes` and `decor_rescans` record
keyed runs, probes and runs of a written form for one outer row.

### Per distinct key (`Plan.params`, `exec.sig keyedRows`)

A correlated block that is not decorrelated (a range or expression
correlation, LIMIT, DISTINCT, a correlated target, an indexed key, ...)
still depends only on the values of the enclosing columns it reads, the
statement's snapshot being fixed. In a query statement without functions
whose calls cannot be repeated, its rows are kept per distinct value of
those columns (up to eight columns; integers, booleans, text, dates,
timestamps, time and float8, compared by exact representation because a
block may show the difference between values that compare equal). The
block then runs once per distinct key instead of once per outer row.

The memo is an economy, never a need: a slot table of at most 1/16 of the
free references (65536 slots, half used) and 1/8 of the free cells. When
that is used it takes no new key and keeps answering the ones it holds.
`StreamStats.keyed_hits` and `keyed_runs` record its use.

### A range correlation (`Plan.range`, `exec.sig rangeRows`)

A block whose one reference to its enclosing block is a top-level WHERE
conjunct `inner column op outer column`, op one of `<`, `<=`, `>`, `>=`
over integers, dates or timestamps (either way round), sees for an outer
value v the inner rows whose key is below v, or above it: a prefix, or a
suffix, of the inner rows sorted by key. Two kinds of block are answered
from that order instead of once per distinct key:

- a scalar aggregate without GROUP BY whose aggregates fold to the same
  result in any order of their inputs (COUNT, SUM and AVG of integers and
  numerics, MIN and MAX of types whose equal values are the same value,
  boolean and bitwise folds; HAVING and any expression over them are
  fine). The block's rows are read once without the range conjunct, sorted
  by key, and the aggregates are folded along the order with their states
  kept per position (`rangeKeyed`). An outer row finds its position by
  binary search and the block's row is projected from the states there.
  NULL keys are below and above nothing and are left out; a NULL outer
  value sees no row, so COUNT is 0 and the others NULL.
- EXISTS / NOT EXISTS: some key is below v exactly when the smallest is,
  above v exactly when the largest is. Two cells are kept.

The cost is one run and one sort of the inner block, then outer rows x
log(inner rows), where the written form and the key memo cost distinct
outer keys x inner rows. The block stays bound as written. The sorted
form decides no error and no capacity failure: when the block cannot run
this way (a volatile function, a data-modifying statement, an error on
some row, no room for the keys and states) it runs per distinct key as
before. `Work.written_only` turns it off; `StreamStats.range_builds` and
`range_probes` record its use.

The decorrelate contract checks it against PostgreSQL 16 (the "range
count" case), against the written form for every operator, operand order,
NULLs on both sides, HAVING, EXISTS and NOT EXISTS, a join inside and an
empty inner set, and at two sizes: 4x the rows cost at most 6x, where the
written form costs 16x.

### LATERAL

A LATERAL block is decorrelated by the same rule (its hidden keys are not
visible to the enclosing block). WHERE conjuncts over the items before a
LATERAL item are judged before the item runs for a left tuple, for the
outermost join list of a block without RIGHT or FULL joins: a tuple they
reject yields no result row whatever the item returns (with a RIGHT or
FULL join a conjunct such as `x IS NULL` could accept a null-extended
row). A LATERAL item that still runs as written moves each run's rows to
the persistent top and releases the run's scratch, so it can run for
every left tuple.

### When the workspace is short

Nothing here degrades without saying so, and a correlated block does not
fail for want of room for all its rows. The ladder, in the order tried,
with the test that pins each rung (`tests/test_sql_decorrelate.sig`,
`capacity`, a database of 128 work rows):

| What is tried | Fits when | Otherwise |
|---|---|---|
| An index on the correlation key | it exists | next rung |
| The block's rows keyed and hashed (`decorBuild`) | the block's result and its hash table fit | the written form runs for the first outer row, next rungs |
| The table memo of a single-table block: the table's rows hashed by key (`memoRows`) | about three references per table row fit | next rung (350 keys of two rows: served for all 40 outer rows, pinned) |
| Class mode | one class of keys fits (the classes halve until one does) | see below |
| The key memo of any other correlated block (`keyedRows`) | its share of the workspace has room | it closes and keeps answering from what it holds; new keys run the block |

**Class mode** (`decorPartOpen`, `decorPartBuild`, `memoPart`). The keys
are split into classes: by range when the key is one integer column of a
base table whose bounds are known, by key hash otherwise. The block holds
the rows of one class only. An outer row whose key falls in another class
has that class built in the same room:

- a decorrelated block is run again with a class filter on the complete
  rows of its join (`gatePass`, judged at the last join stage, before
  grouping), so its groups and its result are those of the class;
- the table memo of a block left as written is rebuilt by one scan of the
  table that keeps the class's rows.

Range classes follow key order, so outer rows that arrive in key order (a
scan of a table loaded in key order, the usual case) meet each class
once: the work is classes x the block's cost, in the memory of one class.
Outer rows in another order cost one run per change of class; they are
still answered, and the statement's work limit bounds them as it bounds
everything else.

**Where the outer order cannot be seen** (`wantOrder`, `classOrdered`)
the enclosing block makes the good case the only case. When the block
that evaluates the subquery reads one base table and feeds an aggregation
that cannot tell the order of its rows (counts, integer and numeric sums
and averages, extremes and keys of types whose equal values are the same
value), it starts over when the subquery enters class mode and reads its
rows one class of the subquery's keys at a time: the first rows in table
order until the subquery has built a class (which settles how many
classes it needs), then one pass over the remaining rows per class, each
row judged by WHERE and added to its group only in the pass of its class.
The subquery builds every class once whatever the table's order: classes
x (outer rows + the subquery's cost). The subquery may sit in WHERE or
under an aggregate.

What blocks the same for other enclosing blocks: a block that returns
its rows (no aggregation) has an order that can be seen (the table's
order, or the ties of an ORDER BY), so reading it by class would need
every row's result held and put back in order, which is the memory class
mode exists to avoid; an aggregate that depends on input order (a float
sum, array_agg) has the same problem; and a block over a join would have
to re-run the join per class. Those keep the per-row order and its cost
of one run per change of class. Up to four blocks of a statement share a quarter of the
workspace that was free when the first entered class mode; the rest stays
scratch for their runs.

What is left to fail (54000, naming `work_rows`): a class of one key that
does not fit, a block's own scratch (its tables' row handles, one
reference per row), a fifth block in class mode, and a block class mode
cannot run (set operations, VALUES, table functions, parenthesized join
trees, windows, grouping sets). Those read their tables whole for at most
`Exec.decor_rescans` (16) outer rows per block and statement and then
fail with

    a correlated subquery does not fit the query workspace (N cells, M
    references; work_rows): it read its tables whole for 16 outer rows

Pinned (`capacity`): 600 keys of two rows in 128 work rows. 17 and 40
outer rows are served (the 17th used to fail); 600 outer rows in key
order are answered in passes whose work is at most passes x 1200 rows x
6 and under a third of outer x inner (720,000); two blocks of one
statement each hold their class; a block with a second, non-equality
condition on the outer row is served through its table memo in class
mode; and over a table whose 600 keys are scattered (key = 77 x id mod
600), three aggregating statements are answered in at most 96 passes for
under half of outer x inner, where reading the table in its own order
took 603 passes and four times the product's work.

### An equi-join whose inner rows do not fit (`partitionedStage`)

A join stage hashes its inner rows (PERF-01); when the table does not fit
it sorts them by key and searches; when neither fits, or the stage's
output did not fit beside them, it compared every pair of rows, the
product of its inputs, without saying so. It now runs in passes. The
inner rows are split into classes by key hash; a pass hashes one class,
as many rows as fit, and probes it with the outer tuples whose key falls
in the same class. Equal keys share a class, so every pair the join has
is met in exactly one pass. The work is passes x (outer + inner) rows and
the memory one class; the number of classes doubles until a class fits.

Order: a join stage yields its outer tuples in their order, each with its
matches in the inner rows' scan order, then for RIGHT and FULL joins the
unmatched inner rows in scan order. Later stages, the ties of an ORDER BY
and a LIMIT without ORDER BY see that order, so the passes keep it for
every join form: all matches of an outer tuple come from one pass, a
first round of passes counts them per outer tuple, the counts become
positions, and a second round writes each tuple's rows where they belong.
ON and the WHERE conjuncts are evaluated once per round, so the passes
run only when nothing in the statement can observe a second evaluation
(otherwise the nested loop runs, once per pair, as before).

Nothing fails that the workspace can hold. 54000 (naming the workspace
and `work_rows`) is left for the stage's output itself, and for the inner
rows of a single key when they alone do not fit hashed.

A join without an equality to hash (a cross join, a range or inequality
join), or whose other conjuncts could fail, compares its pairs: that is
its written cost and has no cap of its own. The statement's work limit
and cancellation bound it as they bound everything else.

`tests/test_sql_equivalent_forms.sig`, "join in passes": inner, LEFT and
RIGHT joins and a comma join under ORDER BY ... LIMIT, 300 x 1500 rows in
a workspace of 4608 references, return the rows of the roomy database's
hash join in the same order for at most passes x (outer + inner) x 4 work
units.

### An IN list whose hash table does not fit

`x IN (uncorrelated subquery)` probes a hash table over the subquery's
rows (PERF-02). Without room for the table the list was read whole for
every outer row. Its handles are now sorted by value where they lie (a
heap sort, no reference beyond the list itself) and searched: outer rows
x log(list) (`sortedMembership`; same contract, "sorted in list").
Membership does not depend on the list's order, and a NULL in the list
is found at its front.

## Uncorrelated blocks

An uncorrelated subquery runs once per statement as a block of its own,
with no enclosing context, exactly as a WITH query does, so it takes every
path a WITH query or derived table takes. A block's operators may be
replayed (the streamed, typed and factorized paths need that) when the
statement has no function whose calls cannot be repeated and no
expression of the block, or of a block it reads rows from, evaluates a
subquery (`Plan.self_contained`). A subquery elsewhere in the statement
does not run while this block's operators do, so it does not matter.

### Identical subqueries

An uncorrelated scalar or EXISTS subquery that is the same query as one
bound earlier in the statement reads that block (`binder.sig sameBlock`):
the same tables joined the same way and structurally equal expressions in
every clause (`sameExpr`), with no function whose calls cannot be repeated.
Both are the same rows under the statement's snapshot, so the block is
computed once and the duplicate takes no plan slot. Spellings that differ
(reordered conjuncts, another alias) are separate blocks. IN subqueries are
not shared (the comparison may cast their output column).

### A subquery compared like a constant

An uncorrelated scalar subquery has one value for the whole statement, as
a literal has. When a top-level WHERE conjunct of the statement's root
block compares one (`binder.sig rootConstants`, up to four per statement),
the executor evaluates it before the block runs and lets the block read
the value as an integer literal for that run (`exec.sig settle`); the
expression nodes are restored when the run ends, so a prepared statement
binds once and settles on every execution. The block then runs exactly as
it would with the literal written out, typed scans included:

- an integer subquery becomes its value;
- a numeric subquery compared with an integer column (which binds as
  `column::numeric op subquery`) becomes the equivalent integer bound on
  the column itself: for integers x, `x > v` is `x > floor(v)`, `x >= v` is
  `x >= ceil(v)`, `x < v` is `x < ceil(v)` and `x <= v` is
  `x <= floor(v)`.

A subquery that fails when evaluated early, or yields NULL, NaN, an
infinity or a value outside bigint, is left as written: the block decides
when (and whether) it is evaluated, as before. `=` and `<>` against a
numeric subquery are left as written too.

## Canonical forms

Spellings of one query bind to one plan. Each rule holds for every table
and every statement; `tests/test_sql_equivalent_forms.sig` is the
metamorphic contract (equal rows, equal work within 10%, the same
operators, at two table sizes).

| Spelling | Canonical form | Why it is the same |
|---|---|---|
| `x = a OR x = b`, `x IN (a) OR x = b` | `x IN (a, b)` | Both are TRUE when a constant equals x, else NULL when x or a constant is NULL, else FALSE. Applies to one plain column and constants or parameters of one type (`mergeEqualities`). The IN list's paths then serve it (primary-key list, index list). |
| `x BETWEEN a AND b` | `x >= a AND x <= b` | The SQL definition. `NOT BETWEEN` is `x < a OR x > b`. A date column between date bounds keeps the BETWEEN node, the one shape the compact date scan reads whole (`bindBetween`). |
| `NOT (a = b)`, `NOT (a < b)`, ... | `a <> b`, `a >= b`, ... | Both are NULL exactly when an operand is NULL; on values the six comparisons of a total order are complements in pairs. Scalar hashable types only (`negateComparison`). |
| `NOT (x IN (...))` | `x NOT IN (...)` | Negation of the same three-valued result. |
| `... OFFSET 0`, `SELECT t.* ...`, `(SELECT ...)`, any single-table block the grammar sends to the general engine | the single-table SELECT | `simpleTwin`: a root block that reads one base table, filters, sorts and limits it (no grouping, DISTINCT, window, set-returning target, OFFSET, locking, subquery other than statement constants, or function whose calls cannot be repeated) gets a single-table twin with the same targets, WHERE, ORDER BY and LIMIT, the primary-key probe and the index path. The executor runs the twin, so the statement costs what the simple spelling costs. |
| `ORDER BY k` over rows stored in k's order, no LIMIT | the same statement without ORDER BY | `selectMode`: when the table's rows are stored strictly ordered by the first sort key (`layoutOrder`) every row WHERE keeps is returned in heap order or its reverse; the filter scan of the ORDER BY-less statement runs and nothing is sorted. |
| `pk = constant` on any FROM item of a general block | that one row | `sourceKey`: a top-level WHERE conjunct that fixes an item's primary key is strict, so a result row either holds the item's row with that key or holds none and fails WHERE; the item is read through its primary key, whatever its join. A block whose driving item is keyed reads that row and joins from it. |
| `FROM big JOIN small ON big.pk = f(small)` and `FROM small JOIN big ...` (an inner or comma join on the first table's primary key) | the join driven from the smaller table | `reverseProbe` / `reverseStart`: when every join of the block is an inner or comma join and no ON or WHERE conjunct can fail, both directions judge the same pairs. The executor drives from the second item when its table has at most an eighth of the first table's row slots and at most one of its rows per 64 of those slots passes the WHERE conjuncts over it alone; each such row probes the first table's primary key, and the pairs are returned in the written join's order (the first table's rows in heap order, a stable sort by row slot). Otherwise the join runs as written. |
| WHERE conjuncts over the items before a LATERAL item | judged before the item runs | See LATERAL above. |
| `SELECT DISTINCT a, b FROM ...` | `SELECT a, b FROM ... GROUP BY a, b` | `distinctAsGroup`: both keep one row per distinct value of the select list, NULLs equal. A block that neither groups nor aggregates and whose targets hold no subquery, window or set-returning call is bound as the grouped form, so it takes every grouping operator there is and its state is the distinct values, not the input. The rows still leave in select-list order, as DISTINCT rows always have. Not DISTINCT ON, and not the TDS dialect (its result metadata reads the FROM items). |
| `ORDER BY ... LIMIT k OFFSET n` on a single-table block | the bounded scan of `LIMIT n + k`, its first n rows dropped | `simpleTwin` gives the twin `LIMIT n + k` and `selectMode` skips n rows of the ordered result: the scan keeps n + k rows in its heap, never its input. Without a LIMIT there is no bound and the block stays general. |
| `ORDER BY <expression> LIMIT k` on a single-table block | the same heap of k rows a column key gets | `selectMode`: when nothing in the statement changes on a second evaluation, each row's key expressions are evaluated once as it is read (so a failing key fails the statement as it does when every row is sorted) and kept for the two rows a heap compares most, the row offered and the worst row kept (`KeyMemo`, up to 4 sort keys). Before, every row and its keys were collected and sorted, or did not fit. |

### Grouped joins

A grouped block over a join used to sort the join's rows by key (`group`:
n keys held in the workspace, n log n comparisons) unless its fact table
came first with every other table inner-joined through its primary key.
Three operators replace the sort; `Work.written_only` turns each off, and
the equivalent-forms contract compares every shape with that oracle.

- **Folded** (`foldGroup`, binder `Source.fold`): a block of two base
  tables joined on the first one's primary key, `first.pk = f(second)`,
  inner or LEFT (`FROM customers c LEFT JOIN orders o ON o.customer = c.id
  GROUP BY c.region`). The key is unique, so a second-table row pairs with
  at most one first-table row: reading the second table once and probing
  the primary key meets every pair exactly once. A LEFT JOIN marks the
  first-table rows a pair matched (one bit per row slot) and adds the
  others, NULL-extended, afterwards. Each row that passes WHERE goes
  straight into its group, so the state is one record per group and the
  work is the two tables' rows. The rows reach their groups in another
  order than the written join's: only aggregates that cannot tell qualify
  (counts, sums and averages of integers and numerics, minima and maxima
  and GROUP BY keys of types whose equal values are the same value,
  boolean and bitwise folds), ON and WHERE must be unable to fail, and
  neither table may be read through a key or an index. The fold decides
  no error: when it fails, or its groups do not fit, the written join
  runs.
- **Streamed** (`streamShape`, `nextStreamTuple`): the fact table first and
  a LEFT JOIN through another table's primary key (`FROM orders o LEFT
  JOIN customers c ON c.id = o.customer GROUP BY ...`). Such a join
  yields one row per fact row, the matching one or NULLs, exactly as the
  inner join the stream operator already read; it now null-extends
  instead of dropping the row. WHERE is judged on the complete row. The
  operators that read a join as an inner one (the dimension and factor
  groups) do not run for these blocks.
- **Hashed as the join runs** (`sinkGroup`, `joinKeep`): any other
  grouped join whose aggregates have a fixed-size state (no DISTINCT, no
  collecting aggregate) and that nothing forbids evaluating twice, with or
  without GROUP BY. The last stage of the join hands each complete row
  that passes WHERE to the row's group instead of keeping a tuple for it,
  in the order the tuples would have had, so each aggregate sees its
  inputs in the order the stable sort handed them over and the result is
  the sorted operator's. Nothing the size of the join is held: the memory
  is the groups, whose table starts small and grows with them
  (`groupsGrow`). A stage that cannot hand its rows over one by one (a
  parenthesized join tree, a stage run in passes, a join driven from its
  second item) returns tuples, which are grouped by hash afterwards
  (`hashGroup`). When the groups do not fit, the join runs again and the
  sorted operator groups its tuples.

Groups leave all three in key order, as from the sort.

Not canonicalized, each because the typed scans would have to read a new
predicate shape (requests for the scan lane):

- An IN list of constants over a non-key column runs the row-at-a-time
  scan (`grp IN (1, 3, 5)` costs about 100x one equality): the typed scan
  predicate compiler reads comparisons with an integer literal only. The
  same holds for an OR of equalities, which is now the same IN list.
- An uncorrelated `x IN (subquery)` in WHERE keeps the general pass of the
  outer block (its cost is that of the join form, not of a typed scan).
- A join whose driving item is one row by its key and whose next item has
  no index on the join column (`FROM d JOIN t ON t.k = d.id WHERE d.id =
  7`) reads `t` row by row; the typed filter scan of `t.k = 7` would need
  the driving row's value as its literal.
- A correlation that is neither an equality of two columns nor the one
  range comparison described under "A range correlation" (an expression
  on either side, two outer references, a DISTINCT or collecting
  aggregate, a block that returns rows instead of an aggregate) runs once
  per distinct value of the enclosing columns it reads (the key memo).
  Its cost is distinct keys times the inner block's cost: linear in the
  inner table while the keys repeat, the product of the two tables when
  every outer row brings a new key. The complexity contract pins it as
  the known class that is not linear (4x the rows cost 12x to 20x).
- An expression sort key of a bounded ORDER BY is evaluated row by row
  (about 40 ns a row); the typed top-n scan reads plain integer columns
  only.

## Limits

| Limit | Value | Beyond it |
|---|---|---|
| Key pairs of one decorrelated block | 4 (`join_hash.key_capacity`) | the block stays as written |
| Enclosing columns of one key memo | 8 (`param_capacity`) | no memo: the block runs per outer row |
| Key memo slots / cells | 1/16 of the free references (at most 65536 slots, half used) / 1/8 of the free cells | the memo closes and keeps answering |
| Statement constants | 4 per statement | the others are evaluated by the block |
| Sort keys of a bounded ORDER BY kept per compared row | 4 (`KeyMemo.width`) | the keys are evaluated again for each comparison |
| Outer rows a correlated block may serve by reading its tables whole when nothing keyed fits the workspace | 16 (`Exec.decor_rescans`) | 54000, naming `work_rows` |
