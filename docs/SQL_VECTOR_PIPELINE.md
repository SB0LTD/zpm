# Vector pipeline for single-table reads (design)

Status: stage 1 in progress on ZPM `perf/vector` (based on `bench/integration`).

| milestone | state | what runs vectorized |
|---|---|---|
| 1 | done | WHERE and ungrouped aggregates |
| 2 | done | GROUP BY: dense ids, hashed ids (passes deferred, see section 5) |
| 3 | done | top-K; WHERE for a plain SELECT (projection by the existing code) |

Stage 2 (section 11) is a proposal.

The typed kernels run at 0.1-1.5 ns per fact row, and the row-at-a-time path
at 43-210 ns. Which one a statement gets depends on its syntax:
`SUM(val * 2 + grp)`, `SUM(CASE ..)`, `GROUP BY grp, k % 7`, `grp = 3 OR val > c`,
`val + 0 > c`, MIN/MAX and BETWEEN all fall to the slow path (scratchpad probe
FINDINGS section 1). The pipeline makes the fast path depend on what a statement
computes rather than how it is written. A bound expression tree is compiled once
per statement into a short program of vector operations over typed blocks of the
committed narrow projection, and interpreted block by block. A statement whose
every node the compiler supports runs vectorized. Any other statement takes the
existing path, unchanged.

## 1. Where it runs and what it admits

- **Plans.** `streamGroup` (aggregates and GROUP BY over one table) and
  `selectMode` (filter, projection, ORDER BY ... LIMIT over one table). The
  existing kernels keep their place in front of it (section 10). New code lives
  in a new file, `src/core/sql/vector.sig` (compiler, batches, operations,
  interpreter; group ids and aggregate states join it in milestone 2).
  `exec.sig` gains one call per hook.
- **Snapshot guard.** The same guard as the kernels: committed-only read, current
  summary (`summary.csn <= snap.csn`), `scan_high == row_high` and no own
  writes. A live slot is then exactly a visible row. Otherwise the statement is
  not admitted.
- **Columns.** Level-0 columns of the scanned table whose projection is stored
  narrow: int2, int4, int8 and DATE.
  - BOOLEAN, TIMESTAMP and TIMESTAMPTZ have no narrow projection today:
    `scanPublish` stores them as NULL, and kernels such as the projected
    dimension map would read a projected boolean as an integer cell. They stay
    on the row path until stage 2 projects them and teaches `slotCell` their
    tags.
  - oid stays on the row path (its int4 cast wraps).
- **Small tables.** A table under 64 slots is not admitted. That keeps the
  10-row case's statement exactly as before (measured: 5.0 us with and without
  the pipeline).
- **Admission rule.** The compiler returns null on the first node it does not
  support, and the statement continues on the existing path with nothing
  executed. There is no partial vectorization of one expression. The answer,
  the error and its SQLSTATE are the row path's by construction (section 4),
  and the differential contract checks it (section 9).

## 1a. What it admits, and what falls to the row path

Measured on the local i9 at 1,000,000 rows, one run of the RAMSQL oracle tool
(`ramsql-scan-oracle filter 20 vector` and `filter 3 fallback`, perf/vector
on candidate 4). Hosted, the same shapes on Xeon 6975P-C, Xeon 8573C and
EPYC 9V45 (RAMSQL bench run 46412406728, ZPM fb128e11): within 3x of the
oracle everywhere except the grouped g_case_sum / g_expr_sum /
g_filtered_minmax (2.8-4.1x), j_expr_group on the 6975P-C (3.15x), the
dictionary-text shapes (3.2-5.4x), the IN sets (2.8-4.9x) and BETWEEN on
unique text (3.7-4.2x). The oracle is a hand loop over the narrow columns
that knows the data.

Admitted (the pipeline runs them):

| shape | statement | ns/row | x oracle |
|---|---|---|---|
| v_sum_expr | `SUM(val * 2 + grp)` | 1.09 | 2.22 |
| v_sum_case | `SUM(CASE WHEN grp = 3 THEN val ELSE 0 END)` | 0.64 | 1.25 |
| v_count_or | `COUNT(*) WHERE grp = 3 OR val > 990000` | 0.70 | 0.86 |
| v_count_plus | `COUNT(*) WHERE val + 0 > 990000` | 0.32 | 0.91 |
| v_min_max | `MIN(val), MAX(val)` | 0.89 | 1.17 |
| v_filtered_expr | `SUM(val * 2 + grp) WHERE grp = 3 AND val > 500000` | 0.47 | 1.15 |
| v_avg_mod | `AVG(val % 7)` | 1.22 | 1.42 |
| g_two_keys | `GROUP BY grp, val % 7` | 2.33 | 1.89 |
| g_expr_sum | `SUM(val * 2 + grp) GROUP BY grp` | 1.50 | 3.70 |
| g_case_sum | `SUM(CASE ...) GROUP BY grp` | 1.50 | 2.75 |
| g_mod_key | `COUNT(*) GROUP BY val % 100` | 1.48 | 1.77 |
| g_filtered_minmax | `COUNT, MIN, MAX WHERE val % 3 = 0 GROUP BY grp` | 2.54 | 3.89 |
| g_wide_having | `GROUP BY val / 100 HAVING COUNT(*) > 115` | 2.76 | 2.06 |
| t_expr_desc | `ORDER BY val * 2 DESC LIMIT 10` | 0.94 | 1.78 |
| t_limit_257 / t_offset_1000 | top-K past 256 / with OFFSET | 1.09 / 2.19 | 1.79 / 0.68 |
| f_plus / f_either | plain SELECT with an expression / OR filter | 0.35 / 0.95 | 1.15 / 1.35 |
| j_filtered | `JOIN d ON d.id = t.grp WHERE d.w > 5` | 1.80 | 2.88 |
| j_left_group | `LEFT JOIN ... GROUP BY d.x` | 2.19 | 2.80 |
| j_expr_group | `SUM(t.val * 2 + d.w) GROUP BY d.x` | 2.81 | 2.90 |
| x_eq_name / x_like_name | unique text (prefix form) `=` / `LIKE 'row-1%'` | 0.30 / 0.38 | 1.23 / 1.64 |
| x_range_name / x_between_name | unique text range / BETWEEN | 0.72 / 0.90 | 1.86 / 2.66 |
| x_eq_tag / x_like_tag / x_group_tag | 1,000-value text (dictionary) | 0.73 / 0.72 / 0.92 | 3.1-3.9 |
| i_in_dense / i_in_bits / i_in_keys | `IN (SELECT ...)`: 3 ids / 1,000 values (bitmap) / 1,000 sparse (hash) | 1.65 / 1.42 / 3.25 | 3.6 / 2.2 / 5.0 (row path 146 / 75 / 106) |
| e_key_join | join driven by one PK row, unindexed join column (item E) | 0.37 | 1.14 (row path 29.8) |

Where the joins' and grouped shapes' remaining multiple goes (local i9, a
quiet run; cycles per row from the per-operation profile hook, which lives on
a local branch and is not in this tree):

- The joins' oracles know the data (ten dense keys, key 7 absent, the
  attributes as constants). Floors that drop each assumption in turn cost
  next to nothing: j_filtered 0.35 ns/row (oracle), absence from a byte per
  key 0.40, the predicate from a byte per key 0.29, the key range-checked
  0.39; j_left_group 0.58, 0.80, 0.60, 0.57. So the general join's own
  checks are not the multiple.
- The multiple is the interpreter's passes, one per operation over the
  block's registers: j_filtered 0.98 ns/row = 3.0 cycles (key probe 0.88,
  per-key predicate 0.59, the SUM 0.48, the value load 0.42, masks 0.29);
  j_left_group 1.42 ns/row = 4.1 cycles (grouped adds 1.47, key probe
  0.90, ids 0.53, load 0.47, the attribute 0.21).
- The grouped shapes have the same anatomy: g_expr_sum 1.12 ns/row = 2.9
  cycles (grouped adds 0.92, the expression 0.87, load 0.38, ids 0.36),
  g_filtered_minmax 1.72 = 5.0 cycles (adds 1.24, the `val % 3` 1.00,
  loads 0.93, the compare 0.88, ids 0.36). The grouped adds alone are about
  the oracle's whole loop (one fused pass of about 1 to 1.5 cycles per
  row); closing the rest needs operations fused into one pass per block,
  which this interpreter does not do.

What falls to the row path (or a kernel), with the pipeline on:

| statement | why | ns/row |
|---|---|---|
| `SELECT name, COUNT(*) GROUP BY name LIMIT 10` (unique text) | prefixes cannot group; idea in section 11, not built | 254 |
| `ORDER BY name LIMIT 10` | ORDER BY over a prefix-form column | 43 |
| `name ILIKE 'ROW-1%'` | ILIKE (case mapping) | 143 |
| `name LIKE 'row-_1%'` | `_` (not a fixed prefix) | 161 |
| `length(name) = 9` | functions | 112 |
| `SUM(val * 1.5)` | numeric arithmetic | 353 |
| `SUM(abs(val - 500000))` | functions | 92 |
| `COUNT(DISTINCT name)` (50,000 rows of 1M) | DISTINCT aggregates | 75 per scanned row |
| `SUM(val / (id - id + 1)) WHERE val IN (SELECT ...)` | an IN set beside an operation that may raise | 169 |
| `val IN (SELECT ... WHERE k.id = t.grp)` | correlated subquery | 147 |
| `JOIN d ON d.x = t.grp` | join not on the dimension's primary key | 83 |
| `JOIN t ON t.val = k.v + 1 WHERE k.id = 77` | item E with an expression on the driving side | 86 |
| `ROW_NUMBER() OVER (...)` (50,000 rows) | window functions | 110 per scanned row |

Also on the row path: BOOLEAN and TIMESTAMP columns (section 1), text keys of
GROUP BY / ORDER BY beyond the dictionary, tables under 64 slots, plans with
more than two FROM items, ROLLUP / GROUPING SETS, and statements of a
transaction with its own writes (the snapshot guard).

## 2. Batch

- **Block.** 256 rows (four 64-bit mask words), aligned to the 64-slot blocks
  the projection, the live map and the presence filters already use. The block
  size is a single constant, measured at 128 and 256 on Intel and on AMD Zen 3
  (section 9). On the i9-14900HX, 256 is up to 32% faster than 128 (median of
  three alternating runs); only `AVG(val % 7)` is equal.
- **Registers.** A value register is 256 i64 lanes plus a NULL mask. A boolean
  register is a TRUE mask plus a NULL mask (FALSE = neither).
  - The compiler allocates registers by liveness: an operand's register is freed
    when its consumer is emitted, and decoded columns stay pinned for the whole
    program.
  - The working set is therefore the live registers (2 KB each), not the
    16-register file. The benchmark shapes use 2-4 value registers and 2-3
    boolean ones.
  - Registers come from the statement workspace and are reused across blocks.
- **Virtual values.** A column, constant or bound parameter is not
  materialized until an operation needs its lanes.
  - **Simple leaves stay narrow.** A plain column compared with a constant or
    parameter, or tested with IN / NOT IN, becomes a `narrow` operation (an
    offset-space compare at the stored width, with the presence filter), at any
    depth (inside OR, NOT, CASE and FILTER), not only as a top-level conjunct.
  - **Immediates.** Constants are immediate operands of arithmetic, comparison
    and blend operations.
  - **Algebraic identities.** `x + 0`, `x - 0`, `x * 1` and `x / 1` fold away,
    so `val + 0 > c` is a narrow leaf. Integer casts the column hull already
    fits are free. A multiply by a power of two is a shift.
  - **Fused reads.** A column not decoded yet, under `+`, `-` or `*` with a
    constant that cannot raise, is read at its stored width by that operation
    (one pass instead of a load and an arithmetic pass).
- **Loading a column.** The stored offsets (u8/u16/u32/raw i64) are widened to
  i64 with the column base added, which is one loop per width. The NULL mask
  comes from `scan_nonnull`. A column is decoded at most once per block (pinned
  register).
- **Selection.** Each block starts from the live mask (`scan_live`; all ones
  for dense tables). WHERE narrows it; aggregates and projections read only
  selected lanes. A block whose selection becomes empty stops at once.
- **Conjunct order.** Top-level conjuncts that are simple leaves run first, as
  offset-space masks (`leafMask`, presence filter included), when no other
  conjunct can raise. A block they empty is skipped before anything is decoded.
  - "Can raise" comes from interval analysis over the column hulls: an
    arithmetic, cast or negation whose result interval leaves its type, or a
    division whose divisor interval contains 0 (or -1 with the minimum).
  - When some conjunct can raise, every conjunct keeps its place and runs on its
    NOT FALSE prefix, which is exactly the rows the row path evaluates it for.
- **Gathered batches.** After the leaves, a block with at most 1/8 of its rows
  selected adds their slots to a batch. A full batch (256 selected rows) runs
  the program densely, its loads gathering by slot. Slot order is kept, and
  pending slots are flushed before a dense block, so first-error order holds.
  Selective filters then cost per selected row, not per scanned row.

## 3. Operations (interpreted per block, not specialized per query)

A program is a flat list of at most 96 operations over register numbers. The
interpreter switches once per operation per block, and each operation runs one
tight loop over 256 lanes. Operations are implemented once over i64 lanes, with
no comptime products of widths, operators and types. Width and type variety are
runtime parameters of a handful of loops, so compile cost stays near one
kernel's.

| operation | semantics (row path's, lane-wise) |
|---|---|
| `load col` / `const k` / `const null` / `param n` | integer-bound parameter only |
| `add sub mul` (ty) | i64 overflow or outside ty's range -> 22003 |
| `div mod` (ty) | divisor 0 -> 22012; `INT_MIN / -1` -> 22003; `x % -1` = 0; a constant divisor 2 <= abs(d) < 2^62 uses a multiply-high and shift (magic number) |
| `neg` (ty) | range check |
| `cast int2/int4/int8` | widening free; narrowing range-checked (22003) |
| `date +/- int`, `date - date` | stage 2 (row path today) |
| `cmp = <> < <= > >=` | NULL if either side is NULL |
| `is null`, `is not null`, `is [not] true/false` | |
| `and`, `or`, `not` | three-valued; see short-circuit below |
| `in list` (k1..kn), `not in` | OR / AND of equality masks; NULL operand -> NULL |
| `between` (DATE only; others arrive as `>= AND <=`) | |
| `case` (searched, simple), `coalesce`, `nullif` | blends under arm masks |

**Intervals.** Every value carries the interval its non-raising lanes can hold:
column hulls, constants, and per operation the interval arithmetic of the
operands, clamped to the result type. A quotient over a divisor interval of one
sign is bounded by its four corner quotients, and `x % d` by `abs(d) - 1` and
`abs(x)`. The intervals decide which operations need range and division checks,
whether a SUM fits i64, and the dense group-id domain (section 5).

Arithmetic is strict: a NULL operand gives NULL and no error, after both operands
are evaluated. That matches `evalArithmetic`, which evaluates both sides left to
right even when the left is NULL.

**Short-circuit.** Every operation runs under an active mask. AND evaluates its
right side only where the left is not FALSE, and OR only where the left is not
TRUE. A CASE arm's result is evaluated only where that arm is chosen, and a
COALESCE argument only where every earlier one was NULL. Lanes outside the
active mask may hold garbage, but they never raise and never feed a selected
result.

Date parts (`EXTRACT`, `date_part`, `date_trunc` to month or year) are
civil-from-days arithmetic. They are cheap enough for stage 1 only where the
result type is integral; `EXTRACT` returns numeric and stays on the row path
until a numeric register exists.

## 4. Errors

The row path stops at the first row, in scan order, whose evaluation fails, and
reports that row's first failing node in left-to-right order. The compiler emits
operations in the row path's evaluation order (WHERE, then the GROUP BY keys,
then each aggregate's FILTER and argument, as `streamGroup` evaluates them), so
for any one row program order is that row's evaluation order.

- Each block keeps an error mask and, per lane, the code of the first operation
  that failed on it (written only when the lane's bit is first set, and only
  under the active mask).
- At the end of a block a non-zero error mask raises the code of its lowest lane.
- Lanes run chunks in parallel. Each records its first failing slot, and the
  statement raises the error of the smallest one, which is the row path's
  first failing row.
- Work limits and cancellation are charged per block (section 7).

## 5. Aggregates and GROUP BY

- **Aggregates:**
  - `COUNT(*)`, `COUNT(x)`.
  - `SUM`: int2/int4 to int8, int8 to numeric, kept as i128 accumulators. The
    exact widening is proved like `sumPrefixesFitI64`: i64 lanes when every
    prefix fits, else i128.
  - The row path's int8 SUM raises 22003 at the first prefix, in scan order,
    that overflows. So an int8-result SUM is vectorized in any order only when
    the argument's interval and the row count prove that no prefix can overflow.
    Otherwise it runs on one lane, adding lanes in slot order with the per-row
    check, which reproduces the same row.
  - `MIN`, `MAX`, `AVG` (i128 sum and count).
  - `COUNT(DISTINCT x)` (section 6).
  - `FILTER (WHERE ..)` as a per-aggregate mask.
  - COUNT/SUM/AVG of `CASE WHEN p THEN x ELSE 0 END` or `CASE WHEN p THEN x END`
    is a masked add (implemented). WHEN is evaluated on the aggregate's rows
    and THEN only where it holds, exactly as CASE evaluates them, and x is
    added where it holds.
    - With ELSE 0, the other rows are inputs that add nothing, so they count
      for COUNT and AVG, and SUM over them is 0, not NULL.
    - Without ELSE, they are not inputs: the same as `FILTER (WHERE p)` on x.
    - MIN and MAX keep the CASE, since the 0 competes there.
  
  The pipeline fills the existing `Accumulator` per group and hands it to
  `projectGroup` and `finish()`, so finalization (AVG scale, numeric results,
  HAVING, ORDER BY, LIMIT) is the existing code.
- **Group ids, dense** (implemented).
  - Each key expression is compiled like any value and gets its interval
    (section 3). Its digit is 0 for NULL and `x - lo + 1` otherwise. The group
    id is the sum of digit x stride, with the first key most significant.
  - Ids therefore ascend in `GroupSorter`'s order (NULL first, then ascending
    values, key by key). Groups are emitted in id order with no sort.
  - Admitted when:
    - the product of the radices (span + 1 each) is at most 2^16;
    - it is at most 16 x rows + 4096 (the clear of every possible group stays
      in proportion to the scan);
    - every SUM/AVG total fits i64 (rows x max abs(argument));
    - the group state, the registers and every possible group's key, aggregate
      and output cells fit the workspace.
  - State is a few i64 arrays by group id, cleared per statement:
    - the group's selected rows (a group exists when this is not zero);
    - per aggregate, a count and a total (SUM, AVG) or extreme (MIN, MAX).
  - Two passes per block: the ids for the whole block, then each aggregate
    adds by id.
  - An aggregate without FILTER sees every selected row, so its count array
    holds only its NULL inputs and its count is rows - NULLs. The first such
    aggregate with an argument also counts the rows in the same loop, so a
    plain `GROUP BY k` + `SUM(expr)` costs one scatter per row.
  - The grouped kernels (`compactGroup`, typed and wide-dense groups) keep their
    place in front: the pipeline takes what they decline (expression keys or
    arguments, CASE, FILTER, more aggregates).
- **Group ids, hashed** (implemented). Otherwise an open-addressing table in
  the statement workspace, sized for min(key domain, visible rows) groups, so it
  cannot overflow and a statement never reruns on the row path.
  - Every key of a lane is hashed and probed in one operation after all keys
    are evaluated. A block that already raised probes nothing, because its
    failing lanes may hold garbage keys.
  - Groups are numbered in first-seen order. At the end their key cells are
    sorted with `GroupSorter`, the row path's sort, before projection.
  - Not admitted when that bound does not fit the workspace. Such a statement
    takes the existing path. The multi-pass scheme below is deferred: those
    statements return at least as many rows as the bound, so they meet the
    result capacity first unless HAVING or LIMIT cuts them. Key vectors
  are hashed per block, and each lane inserts in its own table; the tables are
  merged after the scan.
- **When the table does not fit.** The scan runs in P passes, each owning the
  groups whose hash mod P equals the pass. P is the smallest that fits, at most
  16. If 16 passes would not fit, the statement is not admitted (decided before
  any pass runs) and takes the existing path. There is never a silent quadratic
  fallback. What that existing path does today, per shape:
  - GROUP BY over one table (`streamGroup`): hash groups in the workspace.
    `WorkspaceCapacity` retries once with sorted runs when the statement is
    repeatable (`coreBlock`), else it reports 54000.
  - `COUNT(DISTINCT)` and `SELECT DISTINCT`: bitmaps or the sorted
    grouping-set path, else 54000.
  - Joins and nested loops over budget: the planner lane is replacing those
    with multi-pass hashing on its side (PR #394). The pipeline does not
    duplicate it, and a join shape reaches the pipeline only in stage 2.
- **Output order.** Groups are emitted key-sorted with `GroupSorter`, the order
  the row path produces.

## 6. DISTINCT

`COUNT(DISTINCT x)` (and `SELECT DISTINCT` over integer keys) uses one bitmap per
group over `x`'s interval when groups x span fits the workspace (the compact
DISTINCT fold's layout), else a bounded hash set per group with the same pass
rule as section 5.

## 6a. Fixed cost and plan reuse

- Compiling walks each bound node once into at most 96 operations, with no
  allocation, no hashing and no catalog access, and reserves the registers with
  one workspace bump (nothing is cleared).
- Measured on the i9-14900HX, statement end to end including parse and bind,
  best of three batches of 2,000. Each path's intercept at 0 rows comes from
  its 64-row and 448-row timings:

| statement | rows | pipeline | row path |
|---|---:|---:|---:|
| `SUM(val * 2 + grp)` | 448 | 4.8-5.3 us | 26.6-27.3 us |
| | 64 | 4.7 us | 7.9-8.1 us |
| | intercept | 4.6-4.7 us | 4.7-5.0 us |
| `COUNT(*) .. WHERE grp = 3 OR val > c` | 448 | 5.0-5.2 us | 26.5-27.1 us |
| | 64 | 4.7-5.0 us | 7.8-8.2 us |
| | intercept | 4.6-5.0 us | 4.7-5.1 us |
| `SUM(val * 2 + grp)`, not admitted | 10 | 5.1-5.2 us | 5.1-5.3 us |

  - The pipeline's fixed cost (compile plus register reservation) is within
    +-0.5 us of the row path's own setup, which is below the run-to-run noise.
  - The smallest admitted table (64 rows) is 1.7x faster than the row path.
  - The 10-row table is unchanged (section 1).
- The program depends on the bound tree, the session's parameter values (as
  immediates) and the column hulls (for which checks it skips). It is therefore
  rebuilt per execution today.
- If a retained plan is to carry it, the plan stores the program with the hull
  versions it assumed and recompiles when a hull or a parameter changes. That is
  cheap, but not needed at the measured cost.

## 7. Lanes, work and cancellation

- **Lanes.** The program is read-only and shared. Each lane owns its registers,
  error record and group state. Chunks are 16K slots, as the existing lanes use.
- **Work.** Work units count executor steps (`ExecutionControl.used`, bounded
  by `--max-query-work`), and the count depends on the execution path. The row
  path charges one unit per scanned slot plus its evaluation steps (one per
  evaluated node). The kernels charge the row path's exact count. The pipeline
  charges one unit per scanned slot, dead slots included.
  - Each block is charged after it runs, and only up to where the row path
    would have stopped: the raising row of a failing block, or the row that
    met LIMIT.
  - Blocks waiting in a gathered batch are charged when the batch runs, in
    scan order.
  - Compiling a program and reserving its registers and group state charge
    nothing (the row path reserves none of it). Emitting groups charges one
    unit per group, as the row path's group probes do at least.
  - So a statement on the pipeline never charges more work than the row path
    would have, and no statement that ran under a given `--max-query-work`
    can start failing because it became vectorized. `contract-sql-vector`
    asserts this for every statement it runs (pipeline work <= row path work,
    successes and errors alike).
  - Equivalent forms that both vectorize charge equal work. The planner lane's
    `contract-sql-decorrelate` and `contract-sql-equivalent-forms` pass
    unchanged.
  - Two assertions were widened (accepted):
    - `contract-sql-projected-filter` asserted exact equal work between the
      compact and scalar databases. That still holds for statements the
      kernels run; for one the pipeline runs, work must be above 0 and at
      most the row path's.
    - `contract-sql-parallel-read`'s gathered-row count for a vectorized SUM
      now accepts `vector_plans == 1` with the same visible row count.
- **Cancellation and timeouts** are checked at least once per block. A block
  that charges its slots goes through `ExecutionControl.advance`, which polls
  every 256 units (one block). A block whose charge is deferred (gathered, or
  skipped behind a pending batch) polls directly. Work limits stop the scan at
  the next charge; helpers stop at their next chunk.
- **Memory.** Everything comes from the statement workspace and is
  fixed-capacity: program, registers, group tables, DISTINCT state and top-K
  heap. Admission checks the sizes before anything runs.

## 8. Projection, top-K and late materialization

- A non-aggregate SELECT whose WHERE the kernels' filter scan declines (OR,
  NOT, CASE, arithmetic) compiles WHERE alone (implemented).
  - The selected slots are collected in the row path's physical order: from
    slot 0, or from a synchronized scan's shared start (a multiple of 256) with
    wrap, through the same `PhysicalScan`, which also reports the shared
    position.
  - Without ORDER BY the scan stops at LIMIT rows. A block that raises counts
    its error only when fewer than LIMIT rows passed before the raising lane;
    otherwise those rows are collected and the scan ends, as the row path
    never reads past them.
  - With ORDER BY and no top-K, every selected row is collected and the
    existing sort runs (its keys evaluated for every candidate).
  - Targets are projected by the existing code: plain column targets keep the
    slot projection (tag and value cells written only for selected rows), and
    others are evaluated once per output row.
- `ORDER BY expr [, ..] LIMIT k` (implemented) keeps a k-entry max-heap over the
  key registers, with slot order as the final tie-break (the row path's stable
  order). NULL placement follows each key's NULLS FIRST/LAST or the default.
  - Every key of a row passing WHERE is evaluated as the row is read, as the
    row path's top-K does, so a failing key fails the statement at the same
    row.
  - Once the heap is full, a block's lanes are first compared with the root's
    first key in one vector compare. Only lanes that sort before it, or tie
    it, are offered exactly.
  - The kept rows' versions are returned in output order. The existing code
    projects them (targets evaluated only for the survivors: late
    materialization) and applies OFFSET.
  - The integer top-K kernel keeps integer column keys with k <= 256. The
    pipeline takes expression keys, DATE keys, and k past 256 (`LIMIT 257`,
    `LIMIT 10 OFFSET 1000`), up to the statement's index capacity.
- OFFSET adds to k (`k = offset + limit`, bounded by the result rows).

## 9. Proof

- **Differential contract** (`contract-sql-vector`):
  - Random expression trees from a fixed seed over a table with int2, int4, int8
    and DATE columns, NULLs, extreme values, deletes, empty and all-NULL groups.
  - Shapes: WHERE, select lists, aggregates, FILTER, GROUP BY keys, HAVING,
    ORDER BY ... LIMIT.
  - Each statement runs once on the vector path and once with the pipeline
    disabled (`vector.enabled = false`). Both must give the same rows (same
    order, where the statement or the row path's group order defines it), or
    the same error.
  - Errors are replayed through the row path's own scalar function
    (`expr.arithmetic`, `Io.negate`, `Eval.cast`) for the first raising lane,
    so the error and any session report text are the row path's.
  - CI runs 3,000 random statements plus 1/4 more after deletes; local runs use
    24,000. Any failure prints the seed and statement index.
  - Hand-written cases cover, explicitly:
    - integer division and modulo signs;
    - the minimum divided by -1, and modulo -1;
    - int2/int4 results that overflow their type while fitting i64;
    - errors in CASE arms and AND/OR operands that are never reached, and the
      same errors when they are;
    - NULL in every operand position of AND/OR/NOT/IN/CASE/COALESCE/NULLIF;
    - FILTER with NULL;
    - aggregates over no rows;
    - a statement under a parameter (including 0 and NULL) and under a literal;
    - sparse selections (gathered batches) with an error.
  - A mutation of OR's NULL handling is caught by the explicit cases.
- **Equivalent forms** (planner style): `IN` and `OR` of equalities,
  `BETWEEN` and `>= AND <=`, and `NOT (a op b)` and the negated op must give
  equal rows, equal work and equal operation counts.
- **Efficiency counters** (`VectorStats`):
  - Blocks, operations executed, column bytes read (rows x width per loaded
    column) and groups.
  - Asserted for the FINDINGS shapes: bytes per row equal the widths of the
    referenced columns, and operations per block equal the program length.
- **Oracle tool.** `ramsql-scan-oracle` gains hand-written loops for the FINDINGS
  shapes at 400K and 1M rows. Targets: within 3x of the hand loop and at most
  about 3 ns per row on one thread, before lanes.
- **Compile cost.** contract-sql and the RAMSQL binary, time and peak RSS
  before and after, reported with each milestone.

## 10. What happens to the hand-fused kernels

They stay in front of the pipeline at first, as fast special cases.

| kernel | becomes |
|---|---|
| compact count / `compactGroup` | subsumed by masks + dense ids |
| `NarrowFold` | subsumed (single dense key SUM) |
| present / typed / wide-dense groups | subsumed |
| projected filter | subsumed (masks + slot projection) |
| integer top-K | subsumed (heap over a key register) |
| dimension, factor, DISTINCT dimension folds, nested CTE consumer | stay until stage 2 adds keys through foreign keys |

"Subsumed" means removed once the pipeline matches the kernel's measured time on
its own benchmark shape, within 10%, on Intel and AMD runners. Until then the
kernel keeps its place.

## 11. Stage 2 (proposal)

- **Keys through a foreign key** (implemented: one dimension). A plan whose
  second item joins on its primary key from a fact column
  (`ON dim.pk = fact.col`, inner or LEFT, read from a current projection) runs
  on the pipeline.
  - Arrays by key are built per statement over the keys both hulls allow,
    with one more entry for keys out of range: presence, and each gathered
    attribute's value and NULL flag. They cover at most 2^22 keys and at most
    4 x (fact + dimension rows) + 4096, from the statement workspace.
  - The first operation, `dim_probe`, gives each lane its key index. An inner
    join drops lanes with no row before WHERE, as the row path joins first; a
    NULL key names no row. `dim_load` is one gather per attribute (no slot
    indirection). A lane with no row (LEFT) reads NULL.
  - Dimension attributes are values like any other: expressions, WHERE,
    GROUP BY keys (dense or hashed), aggregate arguments, FILTER, HAVING.
  - An inner join's row path may test conjuncts over fact columns alone
    before probing. One that can raise keeps the row path (decided at
    compile), so errors stay those of the row path.
  - The dimension kernels (`tryDimensionGroup`, factor folds) keep their
    place in front. The pipeline takes what they decline: expressions over
    attributes, filters on attributes, LEFT JOIN.
  - Next: more than one dimension (a chain through the first dimension's
    key). Expressions over attributes alone could also be evaluated once per
    key, as text predicates are per dictionary entry.
- **Compact text** (implemented for dictionary-coded columns).
  - The dictionary is the projection's own. Publication (commit) gives each
    TEXT/VARCHAR value a u16 code in the column's projection region: codes
    per slot, an open-addressing table, the entries, then the string bytes.
    It holds at most min(rows / 8, 32767) distinct values within the 8 bytes
    per row the projection already holds per column. So it adds nothing to
    the capacity ledger beyond the projection's existing per-column bytes.
  - A value that does not fit (too many distinct values, an out-of-line
    value, string bytes full) marks the dictionary `.failed` until the next
    rebuild.
  - `.failed` or absent (a table under 64 rows, a column that was never
    coded): the column is not a vector value, and every statement that reads
    it keeps the row path, unchanged.
  - A boolean expression that reads one coded column and constants only
    (comparisons, LIKE/ILIKE with ESCAPE, IN, BETWEEN, IS NULL, CASE,
    COALESCE, casts, `||`; no functions or subqueries) is evaluated once per
    dictionary entry, and once for NULL, by the row path's own evaluator
    (`E.truth` on a row holding that text). That keeps LIKE, collation and
    error semantics exact.
    - Each lane then reads its entry's state: TRUE, FALSE, NULL, or raises.
      An entry that raises raises its error at its first selected lane in
      scan order.
    - When exactly one entry is TRUE (and none raises) the test is a code
      compare.
    - Evaluating entries charges no work: there are at most rows / 8 of them,
      against the row path's one evaluation per row.
  - `GROUP BY` a coded column takes dense ids from codes (count + 1 with
    NULL). Codes are not ordered by value, so groups are sorted by key cells
    with `GroupSorter`, as the row path's are. COUNT is the only aggregate
    over a coded value; MIN/MAX and ORDER BY keep the row path.
  - A grouped plan with LIMIT and no ORDER BY is not a stream shape. It now
    tries the pipeline before the general engine, whose groups come out in
    the same key order. The differential contract compares their rows.
  - When exactly one entry is TRUE the test is a code compare. Otherwise, when
    no entry is UNKNOWN or raises (the NULL entry aside), it is a TRUE bit per
    entry read a word at a time. Only then does it fall back to the entry's
    state byte.
- **Unique text: the prefix form** (implemented). When a text column's
  dictionary does not fit (too many values, an out-of-line value, string
  space full, or a table too small for a dictionary), the same region holds
  one 8-byte prefix per slot instead: the first 8 bytes, big-endian,
  zero-padded (`DictState.prefix`). It costs no memory beyond the projection
  region and no new ledger line.
  - The switch derives every slot's prefix from the committed view of its row
    (`visible`), the projection's own source. From then on, publication writes
    prefixes and never fails.
  - VACUUM (`compactTable`) tries the dictionary again from the committed view
    and goes back to the prefix form if it still does not fit. So a column
    crosses the limit in both directions between commits; the differential
    contract runs a column dictionary -> prefix -> dictionary.
  - Text holds no NUL byte, so a value shorter than 8 bytes is its prefix
    exactly.
  - Predicates:
    - `col = 'L'`: exact when L is under 8 bytes. Otherwise prefix-equal rows
      are candidates, and the row path evaluates the predicate on each
      candidate's committed row.
    - `col LIKE 'fixed%'` (no other wildcard, no ESCAPE, not ILIKE): exact
      when the fixed part is at most 8 bytes, as a masked prefix compare.
      Longer is a candidate filter, confirmed the same way.
    - Order comparisons (`<`, `<=`, `>`, `>=`, `<>`, either side) and
      `BETWEEN` (not SYMMETRIC, not NOT): a different prefix decides the
      comparison (big-endian prefixes compare as the bytes do, and the zero
      padding sorts a shorter value first, as a proper prefix sorts); an
      equal prefix decides it only when the literal is under 8 bytes, else
      the lane is a candidate confirmed as above. BETWEEN is two tests ANDed;
      a candidate of either is confirmed against the whole BETWEEN.
    - Which collations qualify: all of them (contract-sql-vector asserts it:
      collations with another order stay refused, and every collation in
      pg_collation, created ones included, sorts 'B' < 'a' < 'ab' and
      'z' < 'é'). Every collation RAMSQL has
      (database default = libc C.UTF-8, "C", "POSIX", ucs_basic, "C.utf8",
      builtin "C") is deterministic and sorts by code point, which is UTF-8
      byte order (collation.sig); they differ only in character
      classification, which ILIKE and case functions use and the prefix
      tests do not. The collations that sort otherwise (ICU, pg_c_utf8,
      pg_unicode_fast) are refused with 0A000, so no column can have one. A
      COLLATE clause on the column is not a plain column read and keeps the
      row path.
    - ORDER BY over the column keeps the row path.
  - `GROUP BY name LIMIT 10` keeps the row path. The row path's groups come
    out in key order (`GroupSorter` compares bytes), so LIMIT 10 is the ten
    smallest values. What prefixes can give: one pass keeping the k smallest
    distinct prefixes (a heap), then the rows whose prefix is at most the
    k-th are exactly the candidates; they are grouped by full value on the
    row path and the first k groups returned. That is exact, but its cost is
    set by how many values share the boundary prefix (with `'row-' || i`,
    `row-1000` shares 8 bytes with about a hundred values), and it needs a
    candidate buffer bounded by the work area, with a fallback past it. What
    they cannot give: grouping itself (distinct values that share 8 bytes
    look the same) or any aggregate over all groups. Not built, by decision:
    exact but narrow (a candidate buffer, an overflow fallback, a cost set by
    the boundary prefix) for a shape with little real use. The idea stays
    here.
  - Out-of-line values (past the inline text capacity) take the prefix form
    at once, from their bytes. The differential contract binds a value heap
    and covers them (40-byte values: equality, LIKE, `<>`, `<`).
- **Result batches to the wire.** Typed column views plus a row count, encoded
  straight into the send buffer by the server lane's codec. This is compatible
  with #391's bounded batches. The server lane measured the transport floor at
  15-19K 1,000-row responses per second, so the wire is not the limit.
- **IN (subquery) as a set** (implemented, stage 2.4). `x IN (SELECT ...)`
  and NOT IN, over one integer column of an uncorrelated block (no
  decorrelated form), with an integer subject that cannot raise.
  - The set loads at the first lane that evaluates the IN, through a
    callback into the executor. That is where the row path runs the
    subquery: at the first row that evaluates the IN, before the subject.
    So a subquery that raises raises at that row, and one that no row
    reaches never runs. The IN counts as raising, so conjuncts keep their
    written order (no leaf runs ahead of it).
  - Admitted only when nothing else in the program may raise (no checked
    arithmetic, cast or negation, no dictionary or prefix predicate the row
    path evaluates). No other error can then come first, and the work
    charged before the subquery runs is never more than the row path's.
  - Forms: a bit per value when the span is at most max(64 x count + 4096,
    min(2^20, 16 x the table's slots)) and at most 2^24, tested without a
    branch. Otherwise a hash table (twice the values' slots, power of two,
    Fibonacci hashing, linear probing, an empty marker just outside the
    values' range), or the sorted values when no marker exists. These sit
    at the persistent top, past the cells the groups' output needs. When
    none fits, the subquery's row handles are sorted in place and
    binary-searched (membership does not depend on their order). Building
    charges nothing; the row path's hash build charges a unit per row. The
    contract forces the sorted and the handle forms too.
  - Semantics as the row path: no row gives FALSE (NOT IN: TRUE) whatever
    the subject; a NULL subject gives NULL; a match gives TRUE (FALSE); no
    match gives NULL when a row is NULL, else FALSE (TRUE).
  - Blocks with a subquery are not `repeat`able (planner lane: the stream
    operators retry on capacity by replaying). Such a block runs as one
    vector program when its subqueries are the program's IN sets: the
    program never replays.
- **Dimension predicates by key** (implemented). A boolean expression over
  the joined dimension's columns alone (any type: the row path evaluates
  it) and constants is evaluated once per key while the arrays by key are
  built: a state byte per entry (FALSE, TRUE, NULL, raises with its error),
  the absent entry evaluated on the NULL-extended row. Lanes read their
  key's state through the key index; a raising state raises at its first
  selected row. When no state is NULL or raising, the state is the TRUE bit.
  On `WHERE d.w > 5` it measures the same as loading the attribute and
  comparing; it admits predicates on attributes the arrays do not carry
  (text, other types) and evaluates costly expressions once per key.
- **Item E: a PK-driven join into a filter program** (implemented). A join
  stage driven by one row (the first item fixed by its primary key) whose
  inner table is read whole, its join column having no index, with `ON
  inner.col = earlier.col` (integers; INNER or LEFT). The inner rows the
  nested loop can match are exactly those whose column equals the driving
  row's value. One narrow leaf with that value reads them (presence
  filters skip blocks), in the scan's order, into the list the scan would
  have filled. The loop then judges them as before (ON, WHERE). The other
  rows fail ON without raising, so nothing else is evaluated on them. A
  NULL driving value reads nothing. Charges: one unit per scanned slot (the
  scan's own), then the loop's units for the rows read, never more than the
  row path's.
- **Hooks in the planner lane's region** (for that lane to review):
  1. `sublinkRows(plan_id, ctx)`: the uncorrelated-block cache fill
     (`Cache.rows`), moved out of `subquery` unchanged, so the IN-set loader
     runs the block exactly as the row path does.
  2. `joinFrom`: before a stage reads its inner rows with `sourceRows`, it
     asks `vectorKeyRows` (item E). One line; null keeps the scan.
  Plus the dispatch in `coreBlock` for blocks that are not repeatable
  because of IN subqueries (`vectorAggregates(..., sets_only = true)`).
- **Work units.** The kernels charge the row path's exact work, while the
  pipeline charges one unit per scanned slot (section 7). An exact emulation
  is possible: per operation, popcount(active) times the row path's
  checkpoints for that node. It is left for the case where work limits must
  trigger at the same row on every path.
- **Speed.** Fused reads exist for arithmetic with a constant (section 2).
  Extending them to compares and column-column operations, and i32 lanes where
  the intervals fit (half the lanes' bytes), are the next steps. Each is
  measured before it is kept.
