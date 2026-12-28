# Bounded projection result streaming

Candidate, 29 November 2026, integrated with merged main `fc47291b` (interval
reclamation, value heap, wire storage and locking fixes). This addresses the
original dbMeter fetch-all queries at 10K/100K/1M rows under the unchanged
4096-workspace / 2048-result budgets. Original SQL/data/expected values stay intact.

## Ownership and execution

`Database.statementStreaming` opts into a caller-owned `ResultScan`. Eligible
queries project direct columns of one physical table without WHERE, ordering,
row locking or nominal/composite conversion. Binding, privileges, namespace
checks, table locks and SSI use the ordinary statement path. Small results and
ineligible shapes retain the normal executor and its explicit capacity errors.

The continuation owns column indices, a table OID, physical scan position,
captured row high-water mark, LIMIT and the statement snapshot. It retains no
SQL, AST, workspace or borrowed row pointer. `nextResultScan` fills a bounded
batch in the existing result storage; `closeResultScan` releases the hold. The
caller keeps its transaction alive throughout.

The snapshot joins `snapshotPoints`, so interval reclamation and value-heap
collection retain visible versions. Physical row compaction waits while a scan
holds that table. Writers can commit between batches; updates/deletes do not
change the scan's view, and later appended rows are excluded. Real version/row
storage pressure can still produce the existing write-capacity errors while old
snapshots retain data.

Every output value is owned by the result, including out-of-line text copied
from the value heap. When its value arena fills, the next complete row is retried
in a fresh batch. One row exceeding that arena still fails explicitly. Result
memory is independent of total returned rows; no full input/result row list is
built in the workspace.

## Store, PostgreSQL and transport

Streaming store entry points delay an autocommit transaction's end until drain
completes. Each batch polls interrupts and shares the original work budget.
Cancellation, timeout, abandonment and disconnect release the snapshot; explicit
blocks keep their commit/rollback behavior.

The codec emits one RowDescription, bounded DataRow batches and the final
CommandComplete. It retains the frontend frame until response completion. Simple
Query batches advance only after the scan drains. Limited extended Execute
suspends its portal at the requested count; subsequent Execute resumes it.
Text/binary formats work, and completion counts cover the current Execute.
Close and transaction end release the scan.

`continuingResponse` exposes pending output work to transports/reactors. RamSQL
releases database ownership between batches and waits for output capacity.
Detached contexts are borrowed for one call, so large streaming projections
hand off to the transaction-owned path. Existing PK/small-read paths remain.
Streaming is requested only for DataRow responses; COPY keeps its existing
executor and errors.

## Scope and gates

- Direct projections cover the six original fetch-all SQL shapes. Sorts, joins,
  DISTINCT, aggregates, WHERE/expression projections and SQL DECLARE cursors do
  not become resumable through this API.
- One database scan is active per connection. An unfinished named streaming
  portal cannot be spilled into the protocol heap to run another portal; that
  operation returns PortalBusy. Ordinary materialized multi-portal support
  remains. A new Query can abandon the unnamed portal; Close and full transaction
  end also release it.
- Input, value, statement, connection and storage budgets remain explicit.
  Nominal/composite conversion and MySQL keep their existing paths; TDS batches
  and RPCs stream (a NUMERIC column without a declared scale takes the first
  batch's scale, and a later value that needs more digits is an error). This is
  not unlimited SQL/memory or complete PostgreSQL parity.

`run-contract-pg_stream` includes the two new result-stream test files alongside
its existing fragmented-stream checks. A three-row result/four-row workspace
returns 128 rows with every value checked. Contracts cover snapshot stability
across commits and interval reclamation, compaction admission, LIMIT, owned
out-of-line value batching, simple batches, text/binary limited portals,
cancellation, timeout, Close and disconnect.

Debug/ReleaseSafe, existing PostgreSQL/store contracts, actual original JDBC
results through 1M on the hosted profile, product CI and stock PG16/18 archives
both directions are required before qualification. All 119 original reviewer
inputs and the 16-case 2x/p99/trial-separation gate remain unchanged. Local tests
do not establish hosted performance or release qualification.
