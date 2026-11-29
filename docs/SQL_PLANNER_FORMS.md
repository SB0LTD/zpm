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

Nothing here degrades without saying so. If the keyed rows of a
decorrelated block do not fit the workspace, the block's written form
runs per outer row; a single-table block then uses the table memo of
PERF-02 (`memoRows`, about three references per table row) if that fits.
If neither fits and no index serves the correlation key, each outer row
makes the block read its tables whole, which costs outer rows times inner
rows. The executor allows that for `Exec.decor_rescans` (16) outer rows
per block and statement; the next one fails the statement with 54000
(WorkspaceCapacity) and the message

    a correlated subquery does not fit the query workspace (N cells, M
    references; work_rows): it read its tables whole for 16 outer rows

The same limit applies to a correlated single-table block that is left as
written and whose table memo does not fit. The ways out are a larger
`work_rows`, or an index on the correlation key: an indexed key is read
through the index for each outer row and needs no workspace.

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
- A correlation that is not an equality of two columns runs once per
  distinct key (the key memo), which is still keys times inner rows.

## Limits

| Limit | Value | Beyond it |
|---|---|---|
| Key pairs of one decorrelated block | 4 (`join_hash.key_capacity`) | the block stays as written |
| Enclosing columns of one key memo | 8 (`param_capacity`) | no memo: the block runs per outer row |
| Key memo slots / cells | 1/16 of the free references (at most 65536 slots, half used) / 1/8 of the free cells | the memo closes and keeps answering |
| Statement constants | 4 per statement | the others are evaluated by the block |
| Outer rows a correlated block may serve by reading its tables whole when nothing keyed fits the workspace | 16 (`Exec.decor_rescans`) | 54000, naming `work_rows` |
