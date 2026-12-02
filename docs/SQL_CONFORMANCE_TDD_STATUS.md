# SQL conformance TDD checkpoint

## Prepared PostgreSQL wire path candidate

Named Bind can use a direct statement-slot hint after verifying liveness,
hash and the full case-sensitive name. Slot collisions and replacements
fall back to the existing lookup. The codec reserves frame headers and
fixed-length data fields in one step, then writes their final bytes directly.
Binary integer payloads share the existing width and signedness rules.
The Sig 0.6.7 Windows ReleaseSafe PostgreSQL contract passed 17,262
assertions, including collision/close/reuse and byte-exact response checks.
End-to-end throughput awaits the published-image dbMeter checks.

## Merged: distributed readers and released Sig 0.6.7

The next runtime candidate adds `worker_thread.ReaderSlotGate`: cache-line
isolated, caller-indexed reader indicators replace the shared reader-count RMW
on every request. Writer intent closes admission, then writers drain all active
slots before touching data. SC entry/intent checks prevent the store-buffering
race on ARM; the SC release/check handshake prevents a lost writer wake. The
existing RwLock stays available. Cooperative writer yield retains its external
writer-mutex contract. `WorkerActivity` publishes each worker's execution state
with private stores; LanePool counts it only when considering scan helpers.
This observation is a scheduling hint, never a snapshot or exclusion primitive.

New native contracts exercise independent reader slots, queued-writer admission,
12,000 reads and 4,001 consistent exclusive publications, cooperative handoff,
ownership cleanup and 128-byte separation. LanePool's same CPU/contention policy
passes using both counter and observed APIs (1,314 assertions). Windows and
Linux Debug/ReleaseSafe pass with Sig 0.6.6, including both Linux worker backends.
The mandatory ARM macOS job now runs worker contracts in both modes too.

Sig [0.6.7](https://github.com/SB0LTD/sig/releases/tag/sig-0.6.7-zig0.17.0.659265f)
has shipped from `659265f1`, after both consolidation merges, with all release
jobs green. The official SDK hashes verify on all four hosts. ZPM #396 and
RamSQL #142 merged as `b818cb27` and `28cab6b9` after the full RamSQL release
matrix and both stock PG16/PG18 round-trip directions passed. The focused
original dbMeter cases passed correctness and p99 and reached 1.89x at 100K
and 1.86x at 1M rows with eight clients. Existing spin profiles (46399170121)
show server kernel CPU dominates user CPU. Both 2x throughput gates remain open.

## Shipped to main, 1 December 2026

Consolidation [#391](https://github.com/SB0LTD/zpm/pull/391) merged as `30b9db2d`,
including #372 and #392–#395. The qualified source is `8df98c76`; the merged
tree is identical. [Platform CI 46643149461](https://github.com/SB0LTD/zpm/actions/runs/46643149461)
passes all 20 jobs: all 126 SQL contracts on each of Linux/macOS/Windows, the six
original platform aggregates, native/libc workers, CLI checks, both PG16/18
oracles and focused macOS Debug/ReleaseSafe safety/JSON. The final collector
verifies all 15 source/run/toolchain-matched receipts. The complete native graph,
Linux 4 MiB contracts and real CLI forwarding also pass in
[46643149951](https://github.com/SB0LTD/zpm/actions/runs/46643149951).

RamSQL [#137](https://github.com/SB0LTD/ramsql/pull/137) merged as `d7e92940`.
Its [complete source CI](https://github.com/SB0LTD/ramsql/actions/runs/46644271103)
and [full release matrix](https://github.com/SB0LTD/ramsql/actions/runs/46644271110)
pass, including stock PG16/PG18 memory/durable round trips both directions,
all six hosted artifacts with 19 programs each, native SB0X/SB0K and attestation.
An ARM macOS runner-acquisition cancellation executed no tests; the same-image
retry passed. The [29-asset prerelease](https://github.com/SB0LTD/ramsql/releases/tag/ci-v0.3.0-beta.3-run.46644271110.1)
is published. Its immutable source `ce915aaf` has the same tree as the qualified
`f0265637` product head and merged main.

This closes the missing stack guards, Linux depth overreport, relative-sleep
clock correction and production-worker JSON fixture findings below. Full SQL
parity and the two dbMeter eight-client PK advantage misses remain open. After
these merges, Sig 0.6.7 release
[46663841586](https://github.com/SB0LTD/sig/actions/runs/46663841586) was dispatched
from fully merged master `659265f1` and has published successfully. Actual downstream SDK qualification is pending;
earlier runtime-source checks do not replace it.

## 1 December 2026: relative sleep and JSON worker follow-up

The stack fixes pass native [46542459140](https://github.com/SB0LTD/zpm/actions/runs/46542459140),
14/15 full platform shards and focused macOS Debug/ReleaseSafe safety. RamSQL
[46542578545](https://github.com/SB0LTD/ramsql/actions/runs/46542578545) passes all
four native OS suites and all four actual PG16/PG18 memory/durable lanes. Exact
release [46542578486](https://github.com/SB0LTD/ramsql/actions/runs/46542578486)
passes native SB0, COPY, native suites, five hosted artifact executions, all four
stock tooling lanes and the durable benchmark. It correctly refuses publication:
the Windows x64 artifact returned from pg_sleep(0.2) after 188 ms; the original
190 ms lower-bound assertion failed. No timing tolerance is relaxed.

Relative pg_sleep/pg_sleep_for now consume the Store's existing monotonic clock,
forwarded into serialized and detached session values. Wall-clock corrections
cannot shorten or extend their elapsed delay. Absolute pg_sleep_until keeps its
wall-time deadline. Positive fractional microseconds round up; huge durations
avoid nanosecond multiplication overflow, and every bounded sleep step retains
work/cancellation polling. Embedders with only a wall clock keep the documented
fallback. This follows PostgreSQL's
[minimum-delay contract](https://www.postgresql.org/docs/18/functions-datetime.html#FUNCTIONS-DATETIME-DELAY).
Deterministic tests cover forward/backward wall jumps, early wakeups, tiny and
huge delays, cancellation/recovery and the Store callback boundary. The unchanged
old sleep implementation fails 13 new SQL assertions and the Store regression;
the candidate is restored byte-for-byte after that negative control.

The remaining macOS platform failure is the original JSON fixture's physical
256 KiB worker, which correctly lacks headroom beyond the ReleaseSafe guard
margin. The full 8,051 assertions now execute on the actual production worker
backend on every hosted OS (4 MiB ReleaseSafe, 16 MiB Debug), including TLS and
the guard page. No engine guard or JSON assertion is bypassed. Linux 4 MiB main
stack runs pass JSON 8,051 and SQL functions 1,011 assertions in both modes; the
expanded Store test passes 3,285 assertions in both Debug and ReleaseSafe.
Focused macOS CI now includes the complete JSON workload in both modes. Fresh
complete native/platform/product/release CI remains required before merge and
the subsequent Sig 0.6.7 release.

## 30 November 2026 consolidation candidate

The candidate combines pending SQL/runtime PRs #372 and #391–#395, including
the validated integration follow-ups through `1dafda72`. It preserves bounded
result scans, fail-closed complete-frame WAL recovery and explicit PG16/PG18
tooling profiles while adding narrow analytical scans, lane helpers, retained
PK plans, lazy read-only transaction blocks, planner rewrites, capacity reports,
typed statement-ending diagnostics and the CLI command-buffer fix.
Temporary toast namespaces retain the merged snapshot visibility rules.

Debug integration contracts pass: PostgreSQL 17,128 assertions, PK path 4,022,
narrow scans 521,370, read diagnostics 159, temporary namespaces 721, equivalent
forms 551 and decorrelation 475. Streaming runs 7,198 wire assertions plus
854 core and 924 existing stream assertions, including both eager and lazy
transaction blocks. Large fixtures use static caller-owned storage for the
4 MiB stack gate. ReleaseSafe also passes these contracts, plus store 3,280 and
WAL 11,019 assertions. PostgreSQL/stream/temp executables run successfully on an
actual Linux 4 MiB stack in both modes. Full combined product CI remains required.

[Native CI 46461424486](https://github.com/SB0LTD/zpm/actions/runs/46461424486)
passes the full library/transport graph, 4 MiB contracts and real CLI forwarding
on the combined engine. RAMSQL source
[46465790931](https://github.com/SB0LTD/ramsql/actions/runs/46465790931) passes all
four PG16/PG18 memory/durable lanes: each durable lane completes 50 stock tooling,
10 large-object archive and 13 file/permission checks, with real plain/custom
archives both directions and no version-refusal success. The product's Windows
job subsequently hits its 75-minute deadline compiling remaining tools; that is
not a passing full native matrix. The follow-up retains all assertions, gives
the native product jobs sufficient time, and strips only debug information from
this repository's large ReleaseSafe contract graph to reduce compiler memory.
Fresh complete native/platform/release results remain merge requirements.

The old three-hour platform run exhausted its deadline before the whole compile
graph could execute (Linux/Windows built about 145 contracts; macOS about 95).
The follow-up partitions all 126 literal test-sql contracts into four balanced
jobs per OS, keeping the six original remaining aggregates, native concurrency,
libc and CLI checks intact in a fifth job. Every invocation retains ReleaseSafe,
debug stripping and -j2; batches respect older Sig's 32-request bound. A final
gate requires all 15 receipts, exact source/run/toolchain and step identities,
successful invocations and the complete matrix/oracles. Missing, duplicate,
failed or changed-safety evidence fails. Eight local negative-control tests pass.
The team's recorded compile times guide scheduling only, not correctness or
runtime benchmark claims. At revision 59c009da, runtime .sig sources and RamSQL's
validated e9cd2290 pin were unchanged; fresh sharded CI was still required.

## 1 December 2026: macOS stack guard qualification

The complete sharded run
[46500784351](https://github.com/SB0LTD/zpm/actions/runs/46500784351) passed 14 of
15 platform shards. macOS sql-3 exposed a real RB-01 recursion crash: the guard
reported zero stack depth because automatic bounds discovery and thread-local
state covered Windows/Linux only. This is not a passing matrix or a waived test.

The allocator-free guard now discovers the calling Darwin pthread's stack using
`pthread_get_stackaddr_np` and `pthread_get_stacksize_np`, with thread-local state
for macOS libc workers. Apple's
[libpthread implementation](https://github.com/apple-oss-distributions/libpthread/blob/main/src/pthread.c)
defines the returned address as the high end of the downward-growing stack.
Known stacks smaller than the safety margin reject entry instead of disabling
the guard. The contract tests shallow execution, deep-recursion SQLSTATE 54001,
post-error recovery, independent worker floors, thread reuse and explicit tiny
stack bounds. Large test fixtures initialize in place.

Windows and actual Linux 4 MiB Debug/ReleaseSafe executables each pass 358
assertions and replay 63 records. Linux reports 3,996/3,836 KiB usable main
depth and 16,288/3,840 KiB usable worker depth respectively. Focused macOS
Debug/ReleaseSafe execution remains required, alongside all 15 platform shards
and the full native/product matrices. macOS subsequently passed both modes in
[46539299411](https://github.com/SB0LTD/zpm/actions/runs/46539299411), with 358
assertions/63 records each. Its executable retains a 16 MiB main-stack reservation
despite the shell limit; ReleaseSafe workers use actual 4 MiB mappings, Debug
workers 16 MiB. Do not treat that as a 4 MiB macOS main-stack result. The new
macOS job is mandatory for final coverage. Native CI retains the complete graph
with bounded -j2 compiler concurrency and a 105-minute budget. RamSQL must pin
this runtime fix and repeat stock PG16/PG18 round trips before merge.

Fresh native [46539311270](https://github.com/SB0LTD/zpm/actions/runs/46539311270)
then caught a Linux bounds-reporting error: a worker requested 16,384 KiB but
reported 16,556 KiB because `/proc/self/maps` coalesced its stack with adjacent
readable mappings. Its low guard boundary remained correct. Linux worker bounds
now conservatively cap the reported high end at the initial discovery frame;
the safety floor is unchanged. The upper-bound assertion is retained, and fresh
Linux 4 MiB Debug/ReleaseSafe reruns each pass 358 assertions/63 replayed records
with conservative worker depths 16,027/3,579 KiB. Fresh native/platform/product
qualification remains required. No wait or assertion is
weakened. A separate RamSQL PG16 source lane records an invalid native-reference
isolation observation (LK7 COMMIT exceeded its unchanged 300 ms completion
window); its failed evidence remains retained and the full lane must rerun.
Platform concurrency now includes the immutable source SHA: a fixed revision
can qualify without waiting for an older failing revision to drain, without
launching a duplicate matrix on a temporary ref or cancelling running work.

RamSQL's preceding full source and release matrices passed in
[46498718147](https://github.com/SB0LTD/ramsql/actions/runs/46498718147) and
[46498718075](https://github.com/SB0LTD/ramsql/actions/runs/46498718075).
The latter published the 29-asset prerelease; its notes record this newly found
macOS gap. Those results do not qualify a subsequent dependency change.

[dbMeter 46464531096](https://github.com/benor1470/dbMeter/actions/runs/46464531096)
passes every original correctness/capacity suite, including complete fetch-all
through 1M on all three engines and actual 1M/5M sales data. The unchanged full
advantage decision is **14/16**: eight-client PK lookups remain below 2x (100K
1.83x; 1M 1.50x). Single-client PK, both filters/top-N and all four sales cases
pass their full gates. Keep dbMeter PR2 unmerged; no overall performance claim.

Merge gates: stock PG16 and PG18 must complete unmodified plain/custom archive
round trips in both directions, including large objects, privileges and recovery.
A newer-server refusal is not a successful round trip under the selected
matching tooling profile. Keep all 119 frozen dbMeter inputs, complete fetch-all
through 1M, both actual sales datasets and the unchanged 16-case CI performance
gate. Selected-query diagnostics and predecessor successes do not qualify the
combined candidate. Full PostgreSQL conformance and general resumable filtered,
sorted, joined or expression results remain open.

Tooling version follow-up: PostgreSQL 16's unmodified pg_dump refuses servers
advertising major 18. The candidate adds per-connection PG16/PG18 presentation profiles
in the shared store, retaining PG18 as default. Startup ParameterStatus,
SHOW/current_setting and version() must agree on both serialized and detached
paths; version() must not fold across sessions with different profiles. This is
a tooling compatibility profile over the documented SQL subset, not a claim of
complete release parity. Require stock PG16/18 archives using the same binary
with the selected explicit server option, including ACL preservation.
The Debug PostgreSQL contract passes 17,128 assertions, including matching
version parameters/settings/banner on ordinary and detached execution paths.
Full product PG16/18 archive CI remains a merge requirement.

Candidate follow-up, 29 November 2026: hosted dbMeter run 46257946653 passes
all original correctness, including six complete fetch-all results through 1M
on three engines, but only 7/16 full advantage cases. Product CI exposes
detached Describe's obsolete autocommit-only guard and missing detached protocol
idle bookkeeping. The candidate aligns Describe with the admitted read-only
READ COMMITTED block state; own writes and older snapshots remain excluded.
New contracts cover those boundaries. ZPM also exposes explicit fail-closed
WAL corruption policies: RamSQL must refuse checksum-damaged complete frames
while repairing physically incomplete final appends. Existing corrupt-tail
repair remains separate. Follow-up tests and stock PG16/18 CI remain required;
these changes are not shipped qualifications.

Native follow-up: Sig 0.6.6 resolves the pinned compiler crash. QEMU then
exposes uninitialized PL011 receive FIFO state; an 8-byte startup header loses
bytes with FEN at reset. A native classifier/UART probe verifies that explicit
8N1/FIFO initialization preserves the exact header. Shared QEMU virt UART
initialization lives in ZPM; RAMSQL's privileged boot and public ABI fixture
must call it before readiness. Full SB0X/SB0K protocol/loader gates are required.

## Bounded fetch-all result candidate — 29 November 2026

This candidate integrates merged main `fc47291b` with direct-projection result
scans, transaction-held MVCC snapshot points, owned value batches and PostgreSQL
DataRow continuations through backpressure. The original dbMeter fetch-all
SQL/data and 4096/2048 work/result budgets remain unchanged. See
[ownership, finite scope and gates](SQL_RESULT_STREAMING.md). Contracts run inside
`run-contract-pg_stream` with tiny budgets, concurrent commits/reclamation,
out-of-line values, text/binary limited portals, cancellation, timeout and
cleanup. Fresh Debug/ReleaseSafe, JDBC, PG16/18 and hosted CI must qualify this
combined runtime. The team's 434/434 scoreboard remains scoped to its recorded
fixtures; it does not establish full-result streaming, universal speed or
production readiness.

## Merged-wave integration regressions — 28 November 2026

RamSQL's first wave-5/6 qualification of ZPM `4a78bff9` found two real
integration failures: the strict PostgreSQL inventory was 105/106 because a
rolled-back TEMP transaction left `pg_temp_1` listed, and both PG16 and PG18
durable lanes could not restore RamSQL's public SERIAL defaults under stock
`pg_dump`'s empty search path. Neither comparator nor archive fixture is relaxed.

The namespace fix builds on merged PR #369. Namespace creation now attaches to
the executing transaction's epoch and write watermark, rather than parse
analysis or only a savepoint depth. Statement failure, savepoint rollback and
failed durable publication undo the claim after undoing its objects. Successful
commit publishes it after the store's durability hook. Catalog and regnamespace
reads hide uncommitted claims from other snapshots; parse-only reservations
remain private. Existing committed namespaces survive later rollback and
disconnect. A pending-claim counter avoids scanning temporary namespaces on the
ordinary commit/abort path. The original `claimRollback` tests remain enabled.

`contract-sql-temp` adds parse-only, failed CREATE, cross-session visibility,
savepoint-before/after-creation, committed-session cleanup and injected
`StorageFailure` regressions. `contract-sql-catalog` checks SERIAL/BIGSERIAL
`pg_get_expr` and information_schema defaults with normal/empty search paths and
`quote_all_identifiers`. Stored sequence defaults use the existing catalog text
writer and caller-owned buffers. The output identifies an existing supported
sequence; it does not fabricate catalog objects or add a SQL dependency parser.

The additional expectations were observed on native PostgreSQL 18.3; see
[the recorded observations](research/catalog-qualification-20261128/README.md).
Fresh stock PG16/18 plain/custom archives in both directions, strict inventory,
native matrix and dbMeter CI are required before qualification or merge. Local
contracts alone do not close those gates. Full result streaming remains open:
the original 10K-row dbMeter fetch-all query returns 54000 WorkspaceCapacity at
the normal 4096-workspace/2048-result-row benchmark profile. No complete SQL or
all-workload performance claim follows from these fixes.

## SQL/XML (lane B11 wave 5, xml) — 28 November 2026

Branch `w5/xml` replaces libxml2 with pure Sig and closes the open SQL/XML
features. `contract-sql-xml` (tests/test_sql_xml.sig) checks values, result
OIDs, typmods and names, exact SQLSTATEs with statement atomicity, Config
capacities, work budgets and cancellation, and change-record replay. Its
expectations are native PostgreSQL 18.7 output, generated, never edited by
hand. Separate differential batteries were also run: 499 XPath
expressions all match native PostgreSQL 18.7. Of 235 SQL statements, all
match except three: a set-returning call under a cast in a select list
and constant folding of an unused `DEFAULT 1/0` (both general engine
behavior), and a DTD default attribute under INDENT.

- **XML tree** (xml_tree.sig): what libxml2 2.9 builds for PostgreSQL.
  Line ends are normalized and references decoded. Character data is merged
  into one text node per run; CDATA sections, comments, processing
  instructions and the DOCTYPE are kept. Namespaces resolve with libxml2's
  errors, which XPath and XMLTABLE reject as 2200M: an undeclared prefix, a
  URI that is not RFC 3986, reserved prefixes, an empty prefixed namespace,
  duplicate expanded attributes.
- **Serialization**: a node copy written as xmlCopyNode + xmlNodeDump
  writes it, with namespace declarations reconciled and character
  references in attribute values. XMLSERIALIZE ... INDENT follows libxml2's
  NOBLANKS heuristic, xml:space, its formatting rules and its escaping.
- **XPath 1.0** (xpath.sig): every axis, name and node-type tests,
  predicates with proximity positions, and the core function library. It
  follows libxml2's grammar quirks, number parsing and formatting, and its
  substring and round rules; id() uses xml:id.
- **Functions**: xpath() and xpath_exists(), with namespace arrays (22000,
  22004, XX000); XMLEXISTS with PASSING BY REF / BY VALUE; IS [NOT]
  DOCUMENT. xml_is_well_formed follows xmloption. XMLAGG works without
  ORDER BY.
- **XMLTABLE** in FROM: XMLNAMESPACES, PATH, DEFAULT, NOT NULL and FOR
  ORDINALITY, with PostgreSQL's parse-time (42601) and run-time (22004,
  10608, 21000, 0A000) errors. It is lateral and set-returning.
- **Table mapping**: table_to_xml, query_to_xml, cursor_to_xml,
  schema_to_xml and database_to_xml, their XML Schema forms and the
  `_and_xmlschema` forms. They cover nulls (absent or xsi:nil), table forest
  or element, target namespace, data mapping and name mapping. The xmlbinary
  setting (base64 with CRLF every 72 characters, or hex) also applies to
  XMLELEMENT and XMLFOREST. Queries run nested in the running statement,
  read-only, under its snapshot: a write or utility statement is 0A000 and
  an empty one 22000.
- **Storage and work control**: Config.xml_nodes, xpath_nodes, xpath_depth
  and xml_bytes size one Database scratch region. It is used in stack order,
  so XPath inside an XMLTABLE DEFAULT or a mapping query works. Going over a
  capacity is 54000. Every node visit is a work checkpoint.

Deviations kept on purpose:

- Wide XML results (beyond Config.text_bytes) are large values. An
  inline-result PostgreSQL session keeps up to DB.Result.inline_value_bytes
  (eight text cells) of them per result, and only beyond that are they 54000
  (B11 wave 6, catalog lane). X047's 860-byte schema passes the 512-byte
  features gate configuration.
- Mapping functions list every table without a privilege filter
  (has_table_privilege is not available).
- A DTD's default attributes are not applied by INDENT.
- Non-ASCII characters count as XML name characters in name mapping.

Not done: X014 needs composite-type values (ROW(...)::type, composite
columns, (expr).field). X410 waits for the ddl-alter lane's ALTER COLUMN
TYPE: text -> xml USING x::xml and the implicit xml -> text already
behave as in PostgreSQL.

New SQLSTATE mappings: 10608 (InvalidArgumentForXquery) and XX000
(InternalError). Change records: no new op, value tag or format; XML
results store as ordinary xml (value tag 27).

## Integrated wave-4 reassessment — qualification pending, 27 November 2026

Stronger local plain/custom stock archive fixtures found stored view SQL tied
to the 128-byte inline data-cell budget. The candidate separates owned query
metadata from cells and returns long catalog definitions through caller-owned
result memory. The regression covers ordinary/materialized views, replacement,
result lifetime and WAL replay. The existing 16-bit WAL length and configured
query-expansion budget remain explicit bounds; compact base-image view support
remains open. PG16/18 qualification is still required for this later candidate.

The stronger native outbound restore then caught INSTEAD OF view triggers being
deparsed as AFTER. The deparser now preserves the actual timing bit; regression
contracts check full/pretty definitions, replacement and WAL replay. The failed
native restore is retained, and real native restoration with the fixed binary
is required in addition to the metadata assertions.

The current candidate includes main b87c97a6: routine schemas/signatures and
SECURITY DEFINER, nested SQL/updatable views/rule actions, extended types,
regex/text-search/SQL-JSON, inheritance/partition DML, constraints, search_path
and the refreshed feature scoreboard. The scoreboard records 312/434 matching
PostgreSQL 18.7 probes: 326 in-scope records classified closed by those probes,
4 partial and 123 open, with 302 reviewed out-of-scope records. These finite
probe classifications do not establish complete feature-family or production
closure. See [the ranked remaining work](SQL_FEATURE_STATUS.md).

View replacement is integrated with these changes and tests retention of the
new INSTEAD OF trigger/non-SELECT rule behavior after its defining SELECT changes.
The earlier standalone replacement revision 9c401778 passed full source and
platform CI, strict 106/106 inventory, stock PG16/18 archives both directions and
the full release matrix, publishing a 29-asset preview (run 46046582945). Those
results remain evidence for that revision, not qualification of this combined
candidate. Fresh source/4 MiB and PG16/18 CI is required before merging it.

Native privilege verification found a missing namespace CREATE check: the
candidate accepted replacement by a public-view owner without schema CREATE.
The new red regression reproduces it. Replacement now uses the existing namespace
authorization hook, with a positive owned-private-schema case and unchanged data
after denial. General schema privilege GRANT/REVOKE remains open; this does not
claim full namespace ACL support.

## View replacement — candidate, 27 November 2026

The red contract reproduces 0A000 for CREATE OR REPLACE VIEW. The candidate uses
the existing MVCC/WAL definition rewrite, preserving OIDs, ownership and ACLs.
Existing column names/types/typmods must match; rollback, lock waits, quoted
aliases and replay are covered. Native PostgreSQL 18.3 caught and corrected an
initial assumption about recursion: circular definitions are accepted, then reads
fail with 42P17. Bounded expansion ancestry distinguishes cycles from repeated
sibling references without initializing storage for queries without views.

Appending columns with dependent stored views remains explicitly 0A000 until
creation-time star projections are frozen. View options, ALTER VIEW rename,
normalized dependency graphs and experimental packed-bank
definition rewrites remain open. See [scope and contracts](SQL_VIEWS.md).
PG16/18 stock round trips, strict inventory and complete source CI are pending
for this candidate; the qualified checkpoint below remains the release baseline.
## Text and JSON (lane B11 wave 4, text-json) — 27 November 2026

Branch `w4/text-json` closes most of the regular-expression, text-search
and SQL/JSON gaps left by waves 3 (`b11/text`, `b11/json-agg`).
`contract-sql-text-json` (tests/test_sql_text_json.sig, batteries in
tests/sql_text_json_batteries.sig) checks values, result names, OIDs and
typmods, NULLs, exact SQLSTATEs with statement atomicity, work budgets and
cancellation points, and change-record replay into a replica. Every
expectation was checked against native PostgreSQL 18.7, case by case: the
batteries are psql output, never edited by hand.

- **Character semantics (ctype)**: the engine follows glibc's C.UTF-8
  ctype under the libc provider, the locale of the feature-probe oracle.
  upper/lower/initcap use towupper/towlower per character and iswalnum
  word boundaries; regular expressions use regc_pg_locale.c's libc wide
  strategy (non-ASCII classes per iswalpha, iswupper, ... ; `\w` and the
  word constraints use alnum; a case-insensitive character is allcases(),
  towlower and towupper but not the character itself; bracket ranges add
  the case variants of their members; back references compare towlower);
  the text search parser classifies non-ASCII characters with iswalpha /
  iswspace and p_isspecial, and its dictionaries lower-case with towlower;
  ILIKE compares lower() of both sides. The tables (unicode_case.sig) were
  extracted from native PostgreSQL 18.7. Sorting is unchanged: C.UTF-8
  collates by code point, as C does for UTF-8. Six non-ASCII entries of
  contract-sql-text and two of the new batteries, first written for a C
  database, now hold the C.UTF-8 result.
- **Regular expressions** (regex.sig rewritten after regcomp.c /
  regexec.c): a subexpression tree with PostgreSQL's LONGER / SHORTER /
  MIXED preferences, leftmost start then longest or shortest match by the
  tree, and cdissect-style dissection, so back references (also inside
  quantified groups, `{0}`-removed groups never match), BREs (`(?b)` and
  regexp option `b`), quoted patterns (`q`), lookarounds nested to any depth (54001
  beyond Config.expr_depth) and capture positions all behave as in
  PostgreSQL. Matching stays a Pike VM per subexpression; dissection
  spends one work checkpoint per candidate split.
- **Regex functions**: regexp_match, regexp_matches (set-returning, in FROM
  with ORDINALITY and in the select list), regexp_replace (flags, start,
  N), regexp_split_to_array / regexp_split_to_table, regexp_count,
  regexp_instr, regexp_substr, `substring(... FROM pattern)` and
  `substring(... SIMILAR ... ESCAPE ...)`.
- **Full text search**: the english configuration (a port of Snowball
  2.2.0's English stemmer, snowball_english.sig, and PostgreSQL's english
  stop-word list; stop words keep their positions and become phrase
  gaps); `default_text_search_config` (session setting, SET / SET LOCAL /
  RESET, SHOW, pg_settings; default `pg_catalog.english`, other Snowball
  configurations 0A000, unknown names 22023); the one-argument to_tsvector
  / to_tsquery / plainto_tsquery / phraseto_tsquery; `text @@ tsquery` and
  `text @@ text` (two untyped operands now resolve to text @@ text);
  length(tsvector), strip, setweight (with and without lexemes), ts_delete
  (text and text[]), ts_filter, tsvector_to_array, array_to_tsvector,
  numnode and `tsvector || tsvector`.
- **SQL/JSON**: jsonpath like_regex (flags i, s, m, q; x is 0A000 as in
  PostgreSQL) and keyvalue() (ids from PostgreSQL's jsonb binary layout);
  jsonb_path_query as a set-returning function (FROM and select list) and
  the `_tz` variants; JSON_EXISTS, JSON_VALUE and JSON_QUERY as
  expressions (PASSING, RETURNING, FORMAT JSON, wrappers, quotes, ON EMPTY
  / ON ERROR with DEFAULT expressions); IS [NOT] JSON [VALUE | ARRAY |
  OBJECT | SCALAR] [WITH | WITHOUT UNIQUE [KEYS]]; JSON_OBJECT (`VALUE`
  and `:`), JSON_ARRAY, JSON_SCALAR, JSON_SERIALIZE with NULL / ABSENT ON
  NULL, WITH UNIQUE KEYS, RETURNING and FORMAT JSON; JSON_OBJECTAGG and
  JSON_ARRAYAGG (ORDER BY, NULL clauses, UNIQUE, RETURNING json / jsonb);
  json[b]_agg_strict and json[b]_object_agg_strict / _unique /
  _unique_strict.

Open, each 0A000 here: JSON_TABLE NESTED PATH; the jsonpath datetime
methods (datetime(), date(), time[_tz](), timestamp[_tz]()); jsonb
subscript assignment; JSON_ARRAYAGG / JSON_OBJECTAGG RETURNING a string
type; ts_rank, ts_rank_cd, ts_headline, websearch_to_tsquery, querytree,
tsvector / tsquery comparison and ordering operators and their binary
wire forms; Snowball configurations other than english. Collations were
completed later: column collations by ddl-alter (wave 5), and CREATE /
ALTER / DROP COLLATION, COLLATION FOR, implicit derivation with 42P22 and
the C ctype by the collations lane (wave 6; SQL_TEXT.md "Collations").

Deviations kept on purpose: JSON_SERIALIZE(jsonb) returns the jsonb text
(PostgreSQL 18.7 returns a corrupt '\x01'); JSON_OBJECT WITH UNIQUE KEYS
checks at most 64 keys (54000 beyond); a lexeme or case-mapped value that
grows past Config.text_bytes is 54000; regex dissection end points are
bounded by the caller's workspace (54000).

New SQLSTATE mappings: 22030 (DuplicateJsonObjectKeyValue) and 2200F
(ZeroLengthCharacterString). Change records: no new op, value tag or
format; the new values are stored in existing json, jsonb, tsvector and
text columns and replay unchanged. No new Config constant.

## Extended types (lane B11 wave 4, types-ext) — 27 November 2026

Branch `w4/types-ext` closes most of the advanced-types gaps of wave 2.
`contract-sql-types-ext` (tests/test_sql_types_ext.sig) checks values,
result OIDs and typmods, NULLs, exact SQLSTATEs, statement atomicity, wire
send/receive and change-record replay into a replica. Every expectation
was checked against native PostgreSQL 18.7.

- **void**: the pseudo-type (OID 2278, empty output, no operators, no
  columns: 42P16) and the void-returning session functions `pg_notify`,
  `pg_advisory_lock[_shared]`, `pg_advisory_xact_lock[_shared]` and
  `pg_advisory_unlock_all`. A conflicting blocking advisory request parks the
  statement (WouldBlock) waiting for the holders' transactions; a holder
  outside any transaction wakes it through unlock. A parked statement's
  session-level grants are undone so its re-delivery counts them once.
  `pg_sleep` is not provided.
- **Arrays**: `array_position(s)`, `array_replace`, `trim_array`,
  `array_fill`, `array_reverse`, `array_sort`, `array_sample`,
  `array_shuffle` (a session PRNG through the session hook),
  `string_to_array`, `width_bucket(anycompatible, anycompatiblearray)`,
  `generate_subscripts`, `unnest` of several arrays in FROM (WITH
  ORDINALITY), several set-returning targets in lockstep, `UPDATE ... SET
  a[i] = v` / `a[i:j] = v` (one-dimensional arrays extend with NULLs),
  `array_agg`/`string_agg` as window functions (frames, exclusions, FILTER),
  and collecting or DISTINCT aggregates in GROUPING SETS / ROLLUP / CUBE
  through a sorted grouping-set path.
- **Multiranges**: the six built-in multirange types (change-record value
  tag 40, rebuilt and checked canonical on replay; multirange_send/recv),
  constructors, `multirange(range)`, accessors, `range_merge`, the
  operators with ranges and elements, ordering/hashing, `unnest`,
  `range_agg` and `range_intersect_agg`. MIN/MAX over ranges stay 42883, as
  in PostgreSQL 18.
- **Geometry**: lseg, line, path, polygon and circle (value tag 41,
  validated on replay; their send/recv forms), every geo_ops function
  PostgreSQL 18 lists by name, the casts between geometric types, and the
  operators `+ - * /`, `= < > <= >= <>`, `~=`, `<->`, `@>`, `<@`, `&&`,
  `<< >> &< &>` for their PostgreSQL signatures. point/box/lseg/line take
  subscripts. Operators that need new lexer tokens (`@-@`, `@@`, `#`, `##`,
  `?#`, `?-`, `?|`, `?-|`, `?||`, `<<|`, `|>>`, `&<|`, `|&>`, `<^`, `>^`) and
  polygon `&&`/`@>`/`<<` remain open, as does element assignment into
  point/box columns.
- **Network**: macaddr8 (OID 774, value tag 46) with its seven input
  layouts, macaddr <-> macaddr8, `trunc`, `macaddr8_set7bit`, the bitwise
  operators, `inet + - int8`, `inet - inet`, `abbrev`, `set_masklen`,
  `hostmask`, `inet_merge` and `inet_same_family`.
- **XML**: XMLELEMENT/XMLATTRIBUTES, XMLFOREST, XMLCONCAT, XMLAGG (ORDER
  BY), XMLPI, XMLCOMMENT, XMLTEXT and XMLROOT with PostgreSQL's name
  escaping and value mapping (2200T, 2200S). XPath (`xpath`,
  `xpath_exists`, XMLEXISTS), XMLTABLE and `XMLSERIALIZE ... INDENT` remain
  open: no libxml2 replacement was written in this wave.

Change records: value tags 40 (multirange), 41 (geometry) and 46
(macaddr8); older records never use them and replay unchanged. No new op.
The built-in pg_type view grows from 99 to 123 rows; the types-advanced
and text contract workspaces grow to 256 rows to scan it.

## View _RETURN rule definitions — qualified, 27 November 2026

The failing contract reproduced a non-null pg_rewrite row whose pg_get_ruledef
returned NULL. View and materialized-view return rules now render their actual
stored SELECT through the existing pg_get_viewdef writer, including namespace
qualification, quoted identifiers and declared column aliases. Wide output uses
the caller's value region; insufficient space fails without clipping or publishing
a transaction. pg_rules continues to exclude implicit view rules.

Contracts exercise materialized views, quoted names, column aliases, drop/recreate,
rollback, WAL replay, unknown OIDs and exhausted result memory. The stock PG16/18
archive fixtures execute both pretty/non-pretty deparsed SELECT actions with an
empty search_path, comparing rows and column names/types with the real view before
dump and after restore/reopen. Formatting is not claimed byte-identical to native
PostgreSQL. Native PostgreSQL 18.3 independently confirms the _RETURN rule shape.
Stock PG16 and PG18 each pass all 48 tooling, 10 large-object and 13 file/routine
checks in [CI 46033230142](https://github.com/SB0LTD/ramsql/actions/runs/46033230142),
including deparsed SELECT actions and both archive directions. The unchanged
strict inventory passes 106/106 in
[CI 46033234852](https://github.com/SB0LTD/ramsql/actions/runs/46033234852).
Windows Debug and ReleaseSafe each pass 1,096 assertions / 340 WAL records, including
diagnostic 4 MiB PE copies. Linux CI passes the stricter routine and wide-cell
4 MiB gates in both modes. The complete library, transport and CLI workflow passes
in [ZPM CI 46036894578](https://github.com/SB0LTD/zpm/actions/runs/46036894578),
including the real argv-forwarding and child-exit probes. The release matrix is
separate; its publication remains conditional on every required native lane.

An additional Windows diagnostic found a 4,698,600-byte frame in the existing
changeRecords test, caused by two automatic complete DB fixtures. Its malformed
WAL probes now reuse fixed caller-owned storage, retaining all assertions. The
routine suite joins the 4 MiB Debug/ReleaseSafe CI gate; the gate is not increased.
The corrected test frame measures 114,168 bytes. The earlier full source run
46029049805 completed 497 library build/test steps and the CLI test/build graph,
but hit its
50-minute cold-build deadline before the final argv-forwarding probe. It is not a
full workflow pass. CI now allows 75 minutes without removing any check; this
budget-only change leaves the qualified production sources and tests unchanged.

This does not implement arbitrary CREATE RULE actions. Named routine namespaces,
broader search_path behavior, CREATE OR REPLACE VIEW and ALTER VIEW column rename
also remain open. The last two forms explicitly reject with 0A000 in the current
parser; the fixture uses supported DROP/CREATE and declared view-column aliases.

## Routine catalog checkpoints and stock archives - qualified, 27 November 2026

RSBASE10 preserves live SQL/PLpgSQL functions, procedures, delegated EXECUTE ACLs,
triggers and implemented DO NOTHING rules. Roles, schemas, tables and default ACLs
restore before routines; routines precede dependent triggers. Checked WAL payloads
validate owners, grantors/grantees, namespaces and trigger/table links. A routine-only
image needs no dummy table. RSBASE01-09 remain readable and retain their output
encoding when applicable. Other catalog classes/layouts still fail before export;
this does not establish full catalog image parity.

User-routine ALTER FUNCTION/PROCEDURE OWNER retains OIDs and remaps/coalesces ACL
owner endpoints, including delegation, rollback, read-only rejection and replay.
Rule/trigger discovery now has typed enable flags, public-qualified callbacks,
search-path-aware names and caller-owned wide definition output. Typed default
ACLs use the same checked writer for full 63-byte role names, without changing
privilege sets or item order. Unknown rule OIDs return NULL. Synthetic view
_RETURN rule deparsing and arbitrary rule actions remain open.

Thin value/arithmetic/call dispatch preserves evaluation order, NULL handling and
checkpoints while avoiding unrelated wide-cell frames. Debug PDB frame sizes fell
from 416,728 to 24,872 bytes for eval; arithmetic uses an 8,392-byte dispatcher plus
82,840-byte handler instead of the old 441,552-byte dispatcher. Routine reads bypass
the 974,792-byte scalar frame. These are stack measurements, not throughput claims.
A Windows diagnostic changed only its PE stack reservation to 4 MiB.

[ZPM CI 46014717587](https://github.com/SB0LTD/zpm/actions/runs/46014717587)
passed the complete library/transport/CLI workflow, Debug/ReleaseSafe wide-cell
contracts on the unchanged 4 MiB stack, 1,078 routine assertions / 329 WAL records,
158 base-image assertions and 1,761 security assertions / 432 records. Each wide-cell
run passed 2,521 assertions. Regressions cover triggered rows without refiring,
subsequent owner/body/revocation WAL, future defaults, malformed counts/namespaces,
orphan triggers, truncation/trailing bytes, version mismatch and exhausted bytes.

[PG16/18 CI 46014842554](https://github.com/SB0LTD/ramsql/actions/runs/46014842554)
passed 48 tooling, 10 large-object and 13 file/routine checks per lane. Plain/custom
archives pass both directions with owned routines, delegated ACLs, procedure/trigger
and rule effects and future defaults. Live rotation publishes a generation and
reopens with the expected replacement body/privileges. The unchanged strict
inventory passed 106/106 in
[CI 46014847242](https://github.com/SB0LTD/ramsql/actions/runs/46014847242).
Reports retain each independently compiled binary hash. Failed discovery, stack
and long-owner regressions remain in runs 46008582900, 46008997236 and 46012699753.

Other catalog images, non-public routine namespaces, broader routine signatures
and execution, the 755-record applicability/closure review, native MySQL/T-SQL
lanes and production qualification remain open. Full release/platform matrices
are separate; no full PostgreSQL or universal performance claim follows.

## Per-schema routine default privileges — qualified, 27 November 2026

IN SCHEMA now resolves bounded, deduplicated schema lists and stores the namespace
in the routine-default catalog key. Global defaults replace the built-in ACL;
schema defaults add grants/options, merging duplicate grantees before checking
the routine ACL budget. Schema REVOKE cannot remove global privileges. Existing
routines retain their ACLs; effective built-in defaults retain a null proacl.

Schema removal deletes its default ACLs and serializes against pending template
edits. WAL validates the namespace and the matching scoped parent before
publication. RSBASE09 restores named schemas before their default ACLs; no format
change or heap allocation is needed. The contracts cover functions/procedures,
namespace isolation, rollback, capacity, grant options, schema lists, schema-drop
races and malformed WAL. Local Windows Debug and ReleaseSafe each passed 1,021
routine assertions / 301 WAL records and 2,512 checkpoint assertions. Linux
Debug/ReleaseSafe routine/security and 4 MiB stack contracts passed in
[CI 46005857387](https://github.com/SB0LTD/zpm/actions/runs/46005857387).
The unchanged strict inventory passed 106/106 PostgreSQL smoke programs in
[CI 46005925696](https://github.com/SB0LTD/ramsql/actions/runs/46005925696).
Stock PG16 and PG18 each passed 48 tooling, 10 large-object and 13 file/routine
checks in [CI 46005923853](https://github.com/SB0LTD/ramsql/actions/runs/46005923853),
including plain/custom archives both directions, future routine grants/options,
concurrent committed defaults, schema deletion, rollback and crash/WAL recovery.
The independently compiled stock and inventory reports record their own hashes.

Routine creation in arbitrary namespaces and other default-privilege object
classes remain open. Full SQL conformance and the broader release/platform matrix
are separate gates; this slice does not close them.

## Global routine default privileges — 27 November 2026

The failing contract reproduced ALTER DEFAULT PRIVILEGES rejecting EXECUTE on
FUNCTIONS/ROUTINES. Global GRANT/REVOKE now applies to newly created functions
and procedures for the actual creating role, including FOR ROLE/USER lists,
PUBLIC and grant options. Existing routines and CREATE OR REPLACE retain their
ACLs. Restoring the built-in defaults removes the redundant pg_default_acl row.
Typed `f` default ACLs use caller-owned value storage, including ACLs larger than
an inline text cell. Role dependencies, read-only rejection, rollback, exhausted
routine ACL budgets and malformed WAL are covered. A failed CREATE does not
publish a routine or consume its OID when the default ACL exceeds its budget.

Routine defaults use catalog kind 24; existing kind encodings are unchanged.
Replay rejects invalid option/flag combinations, absent roles and orphaned
scope entries before publication. Compact format RSBASE09 adds a checked routine
default section, retaining readers for RSBASE01–08 and preserving older output
formats when no routine defaults exist. The checkpoint contract restores defaults
before creating a new routine and delegating its EXECUTE privilege. Live routines,
triggers and rules remain explicitly unsupported in compact snapshots; the
writer fails before emitting bytes rather than discarding them.

Creators read the latest committed defaults plus their own preceding commands.
They do not wait for an unrelated, uncommitted default-ACL edit. Routine creation
now checks pending changes to its owner role instead of all objects owned by that
role. A two-transaction contract and a live native comparison cover this path.
Local Windows Debug passed 968 routine assertions with 264 records replayed
before the final own-transaction regression was added. The expanded wide-cell
checkpoint contract passed 2,510 assertions. The final Debug/ReleaseSafe contracts
and 4 MiB stack checks passed in
[ZPM CI 46001571791](https://github.com/SB0LTD/zpm/actions/runs/46001571791).
All 106 PostgreSQL smoke programs passed in
[CI 46001794455](https://github.com/SB0LTD/ramsql/actions/runs/46001794455).
PG16 and PG18 each passed 48 stock tooling, 10 large-object and 12 file/routine
checks in [CI 46001792289](https://github.com/SB0LTD/ramsql/actions/runs/46001792289),
including both archive formats/directions, concurrent template visibility,
own-transaction rollback and committed/uncommitted default WAL recovery. Each
artifact report records its binary hash; the stock and inventory jobs compiled
separately. The broader platform/release matrix is separate.

Per-schema routine defaults, other default-privilege object classes, other routine
namespaces, broader role semantics and full routine/catalog snapshot parity remain
open. This slice does not close the complete privilege family.
[PostgreSQL 18 default privileges](https://www.postgresql.org/docs/18/sql-alterdefaultprivileges.html)

## Qualified routine resolution — 27 November 2026

The failing contract reproduced `public`-qualified expression calls, CALL and
DROP returning 0A000. Parsing now preserves an ordinary function's qualifier;
binding resolves that schema before classifying built-in scalar, aggregate or
window names. `public.abs` and `public.count` therefore resolve the actual user
routine, while unqualified and pg_catalog-qualified built-ins retain their
previous resolution. Quoted routine names are preserved.

Public-qualified CREATE/CALL/DROP and EXECUTE grants work with an empty explicit
search path. Unqualified routine lookup does not silently use public in that
state; unqualified CREATE returns 3F000. This extends the existing public/empty
path subset, not arbitrary schema ordering or other routine namespaces.
An additional failing window query exposed missing repeatability classification
for user routines. Window planning now recognizes visible IMMUTABLE routines,
while checking every argument separately; volatile routines retain the existing
demand restrictions. Qualified routines are tested within aggregates and full
window aggregates, including scalar/aggregate/window built-in name collisions.
The native Windows Debug contract passes 904 assertions and 224 replayed records;
the existing window contract passes 9,971 assertions. The new sequence-argument
case verifies that an immutable wrapper does not erase volatile argument effects.
RAMSQL's PG16/18 stock fixture adds qualified calls, prepared parameters,
same-name built-ins, empty-path failures and executable archive/recovery checks.
Native Windows Debug and ReleaseSafe pass the routine contract. Linux CI passed
both modes and the hard 4 MiB wide-cell contract. Both PG16 and PG18 passed 48
stock tooling, 10 large-object archive/checkpoint and 11 file/routine checks in
[CI 45928135880](https://github.com/SB0LTD/ramsql/actions/runs/45928135880).

The unchanged strict inventory matched all **106 PostgreSQL smoke programs**
against frozen PostgreSQL 18.3 in
[CI 45929457438](https://github.com/SB0LTD/ramsql/actions/runs/45929457438).
It covers 103 transaction/COPY programs plus database lifecycle, two-phase and
maintenance scopes. The inventory binary SHA-256 matches the passing PG18 stock
binary. The initial 105/106 run used a single-database server for CREATE DATABASE;
the corrected harness uses the documented cluster profile for that case and
records the actual profile per scope. Neither SQL nor comparison rules changed.

This is smoke qualification, not feature-family closure. The 755 upstream
records still require applicability review and closure evidence; six MySQL and
six T-SQL programs need their own current native lanes. Routine default ACLs,
schema-wide grants, non-public routine namespaces, SECURITY DEFINER, broader
function bodies, OUT/INOUT/VARIADIC/default parameters and volatile-window demand
semantics remain open. See the
[machine-readable checkpoint](../tests/sql_conformance/checkpoint_20261127.json).
[PostgreSQL routine volatility](https://www.postgresql.org/docs/18/xfunc-volatility.html)

## SQL routine EXECUTE delegation — 27 November 2026

User-defined SQL/PLpgSQL functions and procedures use the shared, caller-owned
privilege graph for EXECUTE grants. Tests cover grant options, dependent
RESTRICT/CASCADE revocation, circular-grant rejection, independent grant paths,
PUBLIC grants issued by a delegate, and mixed FUNCTION/PROCEDURE targets through
ON ROUTINE. Function and grantee lists and GRANTED BY retain the existing rules.
CREATE FUNCTION/PROCEDURE accepts explicit `public` qualification, as emitted
by stock archives. Other routine namespaces remain unsupported.

Each routine version stores its grantor/grantee edges and options. WAL reads
old owner-issued ACL records unchanged; records needing delegation use a flagged
extension. Replay validates roles, duplicate pairs, option bits and the complete
owner-rooted support graph before publication. Unsupported grantors and malformed
options fail without advancing the replay CSN. Exhausting the configured ACL
budget returns 54000 and rolls back the complete list statement. ACL rendering
uses caller-owned value storage instead of requiring one inline text cell.

A failing regression also exposed routine CREATE/DROP/GRANT/REVOKE in read-only
transactions. These now return 25006. Read-only CALL/DO and scalar function reads
continue to work; statements inside routines still enforce their own write rules.
The routine contract passes 858 assertions with 205 committed records replayed
in native Windows Debug and ReleaseSafe; catalog security passes 1,761 assertions
and 432 records. ZPM CI passed both modes and the hard 4 MiB wide-cell contract.

RAMSQL's stock PG16/18 fixture now exercises SQL functions and procedures with
delegated ACLs, actual execution by each role, rollback, forced-process recovery,
and plain/custom archives in both directions. Both PG16 and PG18 passed 48 stock
tooling checks, 10 large-object archive/checkpoint checks and 10 file/routine
checks in [CI 45924960970](https://github.com/SB0LTD/ramsql/actions/runs/45924960970).
All three reports within each lane identify the same binary. ZPM #326 and RAMSQL
#129 merged after these gates and the targeted ZPM contracts passed. The broader
platform/release matrix is separate and was still running at this checkpoint. General
built-in function ACLs, ALL FUNCTIONS/PROCEDURES IN SCHEMA, routine default ACLs,
other routine namespaces and the wider routine-language inventory remain open.

[PostgreSQL 18 GRANT](https://www.postgresql.org/docs/18/sql-grant.html) ·
[PostgreSQL 18 read-only transactions](https://www.postgresql.org/docs/18/sql-set-transaction.html)

## PostgreSQL server-side large-object files

`lo_import(text)`, `lo_import(text, oid)`, and `lo_export(oid, text)`
stream regular files through a caller-installed platform provider. The
allocator-free engine uses a 16 KiB transfer buffer. Imported payloads use
the existing large-object page WAL and compact checkpoint formats.
Recovery reads the logged pages after the source file has disappeared.

The effective SQL role needs EXECUTE on the selected overload, and the
process must have operating-system permission to access the file. Missing paths, denied
access, and stream failures return SQL errors. The provider follows
symlinks and rejects nonregular streams. Export replaces existing file
contents, retains their mode, and survives SQL rollback. Import observes
read-only transactions and statement rollback.

The built-in signatures default to owner-only EXECUTE ACLs. GRANT and
REVOKE EXECUTE (or ALL) support function and grantee lists, including
pg_catalog qualification, PUBLIC, inherited roles, WITH GRANT OPTION,
REVOKE GRANT OPTION FOR, and RESTRICT/CASCADE. The existing
owner-rooted grant graph rejects circular delegation and preserves
independently supported grants. Export also requires SELECT on its large
object; import creates objects owned by the effective caller.

Function ACLs are MVCC catalog objects, with transactional rollback,
role dependencies and validated WAL replay. pg_proc exposes the current
typed ACL, while pg_init_privs retains the initial owner-only ACL.
Function discovery exposes invoker, scalar-result, cost, parallel-safety
and empty configuration/transform/support metadata. The function argument,
identity-argument and result renderers use registered signatures; supported
quoted SQL bodies have no SQL-standard body expression tree.
GRANTED BY accepts the current SQL user, written as a role name,
CURRENT_USER, CURRENT_ROLE or SESSION_USER when it denotes that user.
Like PG16 and PG18, a different grantor returns 0A000; PUBLIC as grantor
returns 42704. The clause does not impersonate another role or override
the inherited grant-option selection used to record the actual grantor.
Grantee lists also accept those user aliases, GROUP and quoted names.
Duplicate function identities and grantees are applied once. All targets
and roles are resolved before edits; a later RESTRICT or capacity failure
rolls back the entire statement, including earlier function edits.
Pending writers on any listed function are checked before the first edit;
the contract parks, resumes and rolls back a list waiting on its last target.

Lists use the existing eight-entry catalog statement budget per list;
exceeding it returns 54000 without publishing any change. SQL bytes,
catalog versions and transaction write budgets also apply. Lists and
GRANTED BY work for SQL functions/procedures. The subsequent routine-delegation
checkpoint above extends their former owner-issued ACL model. Generalized
built-in function ACLs remain open.

Compact checkpoint RSBASE08 carries these grants and accepts older
formats. Embedded callers
install their provider explicitly. RAMSQL installs ZPM's native file
provider for its server.

The large-object contract injects short reads and read/close failures
and verifies page WAL replay. The 4 MiB Debug/ReleaseSafe contract checks
overload isolation, inherited grants, grant-option cascades and compact
checkpoint recovery. The stock PG16/18 file qualification checks
OS permissions, binary transfers, rollback, forced-process restart, and
plain and custom archives in both directions with ACLs enabled. It checks
delegated file transfers, revoked access and uncommitted ACL rollback
after a forced process kill. List tests cover grantor rejection, aliases,
quoted recipients, duplicate entries, independent delegation chains and
rollback when a later function fails. WAL and checkpoint tests preserve
the list grants and discard uncommitted list grants and revocations.
CI qualification is required before merge.
[PostgreSQL server-side functions](https://www.postgresql.org/docs/18/lo-funcs.html)
[PostgreSQL 16 GRANT](https://www.postgresql.org/docs/16/sql-grant.html)
[PostgreSQL 18 GRANT](https://www.postgresql.org/docs/18/sql-grant.html)

## Wide-cell SQL binding on a 4 MiB stack

The binder writes the selected statement into a caller-owned result slot.
Each statement alternative has its own scratch frame, and data-modifying
CTEs bind into an independent result slot. Statement execution, expression
evaluation, and catalog scans keep scratch for unrelated paths out of the
active call chain.

ZPM CI runs the existing large-object page contract with 4 KiB cells under
a hard 4 MiB Linux stack limit in both Debug and ReleaseSafe. The contract
exercises typed literals, large-object calls and catalog scans, including
failed writes, WAL replay, and checkpoint recovery.

## Native database copy and catalog qualification

Large-object page support introduced a native build regression in
`copyFromInto` for inline databases. The ownership check now uses the
database instance span for inline banks and references. It records
separate spans for caller-owned storage and scratch when configured.

The existing layout ordering, summary, dense grouping, and rollup
contracts exercise inline copies. The runtime workspace and compact scan
contracts cover externally bound buffers, and the large-object page
contract checks that a copy retains the payload.

Type catalog enumeration reuses the row temporary across PostgreSQL type
entries. The large-object page contract queries the catalog with 4 KiB
text cells and runs in Debug on Linux's default 8 MiB process stack.

## PostgreSQL large-object default privileges

`ALTER DEFAULT PRIVILEGES ... ON LARGE OBJECTS` supports SELECT and
UPDATE, ALL, grants to roles and PUBLIC, and grant-option revocation.
The command uses the current role by default. A role can also change
defaults for roles whose privileges it inherits. Large objects use
database-wide defaults, so the command rejects IN SCHEMA.

Creation copies the effective creator's template into the object's ACL.
Later default grants or revocations affect subsequent creations. A
template that returns to the built-in owner ACL disappears from
`pg_default_acl`. The catalog exposes the template as a typed ACL with
object kind `L`. WAL preserves the template OID and role dependencies.
Compact checkpoint format RSBASE07 carries templates and their grants,
and the reader still accepts earlier images.

Qualification checks actual access before and after GRANT, REVOKE GRANT
OPTION and REVOKE, including rollback, forced-crash WAL recovery, and
checkpoint replay. Stock PG18 archives preserve both default templates
and materialized object ACLs. Stock PG16 archives exercise only the
materialized ACLs because PG16 does not accept the default DDL.
[PostgreSQL 18 default privileges](https://www.postgresql.org/docs/18/sql-alterdefaultprivileges.html)
[PostgreSQL 16 default privileges](https://www.postgresql.org/docs/16/sql-alterdefaultprivileges.html)

## PostgreSQL large-object ACL values

`pg_largeobject_metadata.lomacl` and `acldefault('L', owner)` keep their
PostgreSQL `aclitem[]` type. Large arrays, array items and text casts use
caller-backed query and result bytes. The PostgreSQL writer can encode a
large value directly into its response buffer. The inline cell layout
and the stored user-column widths stay the same.

Query results and held cursors keep their own copies after the query
workspace is reused. Catalog, query, result, cursor and wire budgets
still apply. Embedded callers with inline result rows can attach wide
value storage with `Result.bindValueMemory`.

The default build fixture uses 63-byte role names, a mixed-case delegated
grantor, an ACL item over 128 bytes, and an ACL over 1,088 bytes. It checks
typed arrays, text casts, ordering, binary TEXT projection, cursor
compaction, and stock PG16 and PG18 archive round trips in both directions.
[PostgreSQL large-object catalog discovery](https://github.com/postgres/postgres/blob/REL_18_STABLE/src/bin/pg_dump/pg_dump.c)

## PostgreSQL large-object privileges and ownership

Large-object ACLs retain the grantor, grantee, SELECT/UPDATE mask, and
grant options. An owner or a role with the applicable grant option can
grant privileges. `REVOKE GRANT OPTION FOR` preserves ordinary access.
`RESTRICT` rejects a revoke that would invalidate another grant, and
`CASCADE` removes only the rights that have lost every grant-option
path. PUBLIC can receive ordinary rights. Owners keep implicit grant
authority and can revoke their own ordinary rights.

`ALTER LARGE OBJECT … OWNER TO` checks current ownership and SET ROLE
authority, then rewrites both ends of affected grants and combines
duplicate entries. Direct and descriptor reads require SELECT. A write
open and `lo_put` require SELECT and UPDATE, and write descriptors retain
their open-time access. Unlink and comments require ownership.

The catalog renders typed ACL entries in an order stock `pg_dump` can
restore, including delegated grantors via `SET SESSION AUTHORIZATION`.
The WAL and compact checkpoint validators check role references and
grant-option ancestry. Existing owner-issued records still replay.
PG16 and PG18 qualification includes delegated ACLs in stock plain and
custom archives in both directions, savepoint rollback, forced-crash
recovery, and revocation across checkpoint WAL replay.

Server-side file import/export remains open. Roles, large-object
metadata and ACL versions use the
shared catalog budget. The large-object ACL value checkpoint covers
display and archive output for large ACLs.
[PostgreSQL large-object permissions](https://www.postgresql.org/docs/18/lo-implementation.html)
[PostgreSQL ownership transfers](https://www.postgresql.org/docs/18/sql-alterlargeobject.html)

## PostgreSQL large-object truncation

`lo_truncate(int4, int4)` and `lo_truncate64(int4, int8)` use a writable
transaction descriptor and preserve its current offset. SQL and libpq
FunctionCall use PostgreSQL's result type and procedure OIDs. Growth
updates the logical length and stages at most one EOF page. Shrink
preserves the retained prefix and removes later pages. EOF on a page
boundary has a zero-length marker in `pg_largeobject`.

The tests cover sparse growth past 2 GiB and at the PostgreSQL size
boundary, reads from a snapshot opened before truncation, savepoint
rollback, and replay of a committed shrink followed by growth. Replay
also rejects a drop that would orphan a zero-length EOF marker. The
PG16 and PG18 stock archive gate includes truncate-grown objects and a
separate libpq FunctionCall and forced-crash recovery check.
[PostgreSQL large-object truncation](https://www.postgresql.org/docs/18/lo-interfaces.html#LO-TRUNCATE)

## PostgreSQL large-object transfers and compact checkpoints

Transaction-owned descriptor calls share one store path for SQL and
libpq FunctionCall messages. A read-only descriptor pins the snapshot
taken at open. Release reparents descriptor ownership, and rollback
closes handles opened within the affected savepoint. Commit and abort
release the transaction's handles. SQL and wire transfers use bounded
page and response buffers independently of inline `bytea` cells.
The transaction handle table has 64 entries. Standalone literal calls
and prepared scalar transfer calls use the ordinary packet and response
budgets. Larger objects can use repeated descriptor reads and writes.

Compact image format RSBASE06 includes supported large-object
metadata, role ownership, SELECT/UPDATE grants, comments and page
payloads. Restore validates page identity, length, duplicates and
capacity before installing each image into the unpublished startup
store. Earlier image formats remain readable. WAL suffix replay
can add or remove pages after the checkpoint.

The PG16/PG18 stock tooling gate requires plain and custom archives in
both directions, plus role checks, transaction rollback, forced-crash
recovery and compact checkpoint reopen. Server-side file imports and exports remain outside this slice.
[PostgreSQL large-object client behavior](https://www.postgresql.org/docs/18/lo-interfaces.html)

## PostgreSQL large-object pages and WAL

The SQL database can attach disjoint caller-owned page buffers. Ordinary
table cells and large-object pages use independent storage spans.
`lo_from_bytea` and both `lo_get` signatures use snapshot-visible pages.
The SQL forms in this slice use the existing inline `bytea` capacity.
Catalog readers can inspect `pg_largeobject` with superuser privileges.

Page writes and unlink operations participate in statement rollback,
savepoints, durable commit, and version reclamation. WAL opcode 72
stores a complete page image or a page removal. Replay validates the
whole frame, including object existence, logical EOF, peak capacity,
and references that would outlive metadata. The page bytes and their
catalog length publish at the same commit boundary.

The transfer and truncation checkpoints cover the subsequent binary
streaming, descriptor, sparse write and compact checkpoint work.

## PostgreSQL large-object SQL metadata and ACLs

ZPM implements `lo_create(oid)`, `lo_creat(int4)`, `lo_unlink(oid)`,
`ALTER LARGE OBJECT ... OWNER TO`, comments, and owner-issued SELECT
and UPDATE grants and revocations for large-object identities. The
PostgreSQL catalog exposes typed metadata, procedure identities,
comments and ACLs, including the default ACL used by PG16 and PG18
`pg_dump`. Explicit large-object OIDs can coexist with relation OIDs.

Metadata, ACLs and comments use the existing transactional catalog and
validated object WAL records. Replay checks owner and grantee
references, the live large-object identity, and the generated OID
high-water mark. Tests exercise duplicate OIDs, failed authorization,
same-statement effects, savepoint rollback, competing creators, and
malformed records. Native PostgreSQL 16.15 and 18.7 agree on the
ownership transfer, ACL output, comments and unlink results. Duplicate
explicit OIDs return 23505, matching the native metadata primary key.

The later checkpoints cover page storage, descriptor transfers, delegated
grant options and warnings for commands that convey no privileges.
[PostgreSQL large-object permissions](https://www.postgresql.org/docs/18/lo-implementation.html)

## PostgreSQL large-object substrate

The SQL layer now has a caller-backed 2 KiB page store that reuses the
ordinary hashed row directory and MVCC version arena. Sparse writes
consume backing only for touched pages. Reads fill gaps with zeros and
stop at the snapshot-visible length supplied by the caller.
The page contract covers competing writers, savepoint rollback,
capacity failure across a page boundary and snapshot-safe reclamation.

The PostgreSQL codec parses FunctionCall frames and encodes scalar
responses, including binary payloads, NULL and the empty result. An error
on a standalone FunctionCall ends with ReadyForQuery. Native PostgreSQL
16.15 and 18.7 verified an actual 16 KiB large-object call, the sparse page
layout and an offset at the native size boundary.

The later checkpoints cover how SQL, the catalog, host page admission,
WAL replay and stock archive qualification build on this substrate.
[PostgreSQL large-object API](https://www.postgresql.org/docs/18/lo-interfaces.html)

## PostgreSQL time bucketing candidate

`date_bin` supports both stock timestamp signatures and their `pg_proc`
identities. It bins finite strides on the microsecond timeline, including
negative offsets from the origin and exact boundaries. The contracts
cover overload selection, NULL, timestamp infinity, invalid strides and
range overflow. PostgreSQL 18 infinite interval values remain open as
a separate temporal type gap.

Stock restore exposed an incorrect TEXT cast on an untyped function
argument in a stored bucket expression. The expression writer preserves
unknown call arguments so native restore resolves the same overload.

## Temporal `OVERLAPS`

The original date-only inventory query already passed. New cases exposed
missing `TIME` and `TIMETZ` operands and datetime overload resolution that
treated untyped NULL and string endpoints differently from PostgreSQL.
The allocator-free binder now selects the declared endpoint and duration
signatures. It applies PostgreSQL's exact-match, preferred-type and
unknown-type rules. Evaluation shares the existing temporal arithmetic
and ordering, including local midnight wrap, the TIMETZ offset
tie-breaker, and the three-valued result for missing endpoints.

The native PG16 oracle confirmed boundary, duration and overload cases.
RAMSQL's PG16 and PG18 differential suite covers column predicates,
prepared parameters with binary output, invalid signatures, and the
distinction between a calendar day and 24 hours across a DST boundary.
The closure concerns the predicate and the temporal values already
supported by the engine. The wider type and catalog inventory remains
open.

The follow-up makes the same signatures callable through
`pg_catalog.overlaps` and exposes their 13 native `pg_proc` identities.
The binder and catalog share the signature list. The local PG16 wire
run passed all 19 boundary cases and the full 2,401-case combination
matrix. It also passed the 47 stock-tooling checks, including a stored
TIME predicate verified after restoring an archive and reopening its
WAL. The versioned CI suite uses the same checks on PG16 and PG18.

## Stock PostgreSQL dump and restore candidate

The database utility parser accepts the stock archive's database creation
options when they match RAMSQL's empty UTF-8, C-locale database. It retains
the parsed owner in `ALTER DATABASE ... OWNER TO` for registry validation.

The pristine `template0` identity now carries its template and
connection flags through the database catalog provider. The PostgreSQL
wire reports the stock errors for opening a connection to the disabled
template or dropping it. The parser retains an explicit template choice
so an existing user database with that name can keep its data and route
without being chosen in place of the pristine template.

The fixture now also parses a named database template and verifies its
lease count before copying. The durable log stages its frames from a
quiescent source, keeps the original sequence and rewrites the cluster
database identity and prepared record metadata for the copy. A torn
source fails without repair. The caller publishes only after syncing and
replaying the destination. Stock PG16 and PG18 each passed all 45 checks
with the named-template consumer. RAMSQL's next candidate adds writable
`template1` and a three-database archive fixture.
[Named-template qualification](https://github.com/SB0LTD/ramsql/actions/runs/45390681198)

The stock global-archive query now binds `pg_tablespace_location(oid)`
against the two built-in tablespaces. Their locations and the implicit
database default use PostgreSQL's empty-string convention. An unknown
OID returns 58P01. The supported tablespaces have catalog rows and the
location function has PostgreSQL procedure identity and return metadata.
User-defined tablespaces remain open.

Role defaults for the supported boolean settings are catalog objects with
MVCC visibility and WAL replay. `ALTER ROLE ... SET`, `FROM CURRENT`,
`RESET` and `RESET ALL` update the defaults for future PostgreSQL sessions.
The wire layer applies them after resolving the login role. Startup options
take precedence, and session RESET returns to the resulting startup value.
Stock `pg_dumpall` discovers the saved values through
`unnest(pg_db_role_setting.setconfig)`. The complete set fits the default
128-byte cell through compact in-memory text array entries. The wire and WAL
retain the usual text-array representation. Database-specific and non-boolean
role settings, and shared settings across the database cluster, remain open.

PostgreSQL 16 and 18 use `SET quote_all_identifiers = true` for both
`pg_dump --quote-all-identifiers` and `pg_dumpall --quote-all-identifiers`.
The candidate tracks the setting per session, including LOCAL, rollback,
RESET, and startup options. Structured catalog SQL quotes index, constraint,
partition, trigger and qualified names through the usual writer. Catalog
type output preserves PostgreSQL's SQL grammar spellings and quotes its
other identifiers. The parser resolves quoted and pg_catalog-qualified
built-in types and quoted index methods. PostgreSQL parameter inference
preserves schema qualification and quoted relation names in its catalog
probe. The PG16 and PG18 CI lanes passed all 42 stock checks. Stored views
and expressions emitted from source text still need a PostgreSQL deparser.
[Stock tooling CI](https://github.com/SB0LTD/ramsql/actions/runs/45282665508)

Stock `pg_dumpall --roles-only --no-role-passwords` reached the
`pg_parameter_acl` catalog query after emitting role memberships on
PostgreSQL 16 and 18. The candidate exposes the typed catalog and makes
`pg_get_userbyid(oid)` resolve roles at the statement snapshot. The Sig
catalog contract covers the stock query, the catalog OID, the name type,
NULL and missing roles. Role archives can restate the built-in superuser's
attributes and persist per-membership ADMIN, INHERIT, and SET options.
Explicit GRANTED BY is supported for the actual grantor. Legacy WAL
memberships continue to derive inheritance from the member role. Parameter
grants and multiple grantors per role membership remain open. A role archive
fixture in RAMSQL qualifies restore and WAL reopen.

The full ZPM test run on `ab781b39` found five failures outside the
qualified migration fixture. UNNEST detection now runs in SELECT target
parsing so VALUES forms never read SELECT target nodes. Inner catalog
joins can filter either source before retaining catalog rows, and a
single-block query reads relation ACL arrays only when it references
them. The composite and covering-index contracts check PostgreSQL's
internal character type and complete `indkey` values.
[Full ZPM run](https://github.com/SB0LTD/zpm/actions/runs/44926870713)

Separate whole-database work passed all 27 stock checks on PostgreSQL
16 and 18 at RAMSQL `f051b2e`. The fixture preserves a named schema
owner, a reader's schema and table grants, a table comment, rows and
defaults. The RamSQL import repeats these checks after WAL reopen.
ZPM persists schema owner changes as catalog versions and rewrites
existing schema ACL grantors with the change. The focused security
contract passed 1,616 assertions and replayed 352 change records.
[Whole-database CI](https://github.com/SB0LTD/ramsql/actions/runs/44929034456)

The scoped identity candidate creates an owned sequence in the table's
schema. Two schemas can contain the same table and derived sequence
names with independent values and OIDs. The new WAL record validates
the schema and owning column before applying. Older sequence records
retain their public placement. The scoped identity fixture passed 28 checks
on both PostgreSQL versions. The next candidate serves live sequence rows
and supports ADD GENERATED on existing NOT NULL integer columns. The local
Sig change-log suite passed 1,109 assertions, including rollback,
cross-schema record rejection, and replay of preserved rows and sequence
state. The stock archive tests exercise identity state and its use after
restore. Separate scoped standalone sequence DDL passed 1,114 local
change-log assertions, including qualified ALTER and DROP, CASCADE and
replay. Local stock PG16 passed 32 checks with those sequences, keyed
identity and stored generated columns in both directions.
[Scoped identity CI](https://github.com/SB0LTD/ramsql/actions/runs/44958119185)

The multiple-identity candidate assigns an owned sequence to each PostgreSQL
identity column. Stock restore can attach both sequences before COPY and apply
the key afterward. The change-log contract passed 1,126 assertions. Stock
PG16 and PG18 CI each passed all 36 checks, including archives in both
directions and verification of both sequence states after WAL reopen.
[Multiple-identity CI](https://github.com/SB0LTD/ramsql/actions/runs/45018672015)

The SERIAL archive fixtures reproduced two failures on stock PG16 and PG18.
The import rejected `ALTER SEQUENCE ... OWNED BY`. The export created
tables before the sequences referenced by their defaults. The candidate
versions sequence ownership in the transaction and records the change in
WAL. The catalog now supplies the sequence dependency for literal
`nextval` defaults and qualifies public sequence names with an empty
search path. The focused DDL suite passed 1,213 assertions. Both fixture
schemas passed both archive directions and WAL reopen on local PG16 and
PG18. Hosted qualification and complete sequence privileges remain open.

The checkpoint candidate adds a versioned image for supported public
tables with ordinary defaults, identity columns and owned sequences.
The prior three image formats remain readable. The 136-assertion Sig
contract verifies recovered ownership, sequence reservations and a WAL
suffix, and rejects corrupt ownership before publication. A local
RAMSQL server test also passed process kills after checkpoint rotation
and after writes to the selected WAL. Named schemas and full catalog
images remain open.

The named-schema follow-up restores committed schema definitions before
their tables and sequences. The Sig image suite passed 147 assertions,
including duplicate names across schemas, scoped defaults and sequence
ownership. The local Linux server passed rotation and process-kill
recovery with identity and SERIAL columns in a named schema. Images for
role-owned schemas, ACLs and the full object catalog remain open.

The dependent-view fixture found an outbound ordering failure after
`pg_get_viewdef` first returned the stored query. Typed `pg_rewrite`
rows now expose each view's implicit SELECT rule and its relation
dependencies. Local stock PG16 passed all 33 checks with that metadata,
including a view depending on another view whose base table sorts last.
The updated routine and rule suite passed 767 assertions and replayed
156 records. Column aliases introduced by a CREATE VIEW column list,
general rule deparsing and arbitrary view definitions still need coverage.

The view-column candidate binds catalog names at the outward relation after
the stored query resolves its own aliases. It preserves doubled quotes and
keeps the original name resolution for internal ordering. The dump deparser
emits catalog aliases on supported simple projections with no top-level
ORDER BY, GROUP BY or DISTINCT ON. The focused Sig suite passed 1,380
assertions and replayed 276 records. The packaged binary passed all 39
stock checks in PostgreSQL 16 and 18 CI, including quoted names, result
metadata and WAL reopen. The qualified revisions merged as ZPM #293 and
RAMSQL #100. General deparsing remains open.
[Exact release qualification](https://github.com/SB0LTD/ramsql/actions/runs/45051553539)

Stock PG16 and PG18 both restore materialized views with no data before
creating their dependents, then refresh the objects that had data at dump
time. RAMSQL now binds these definitions without requiring their source to
be populated. Queries and refreshes that read rows still enforce the
55000 error. The local Sig contract passed 1,393 assertions and replayed
284 records. The stock fixture passed both archive directions on both
versions locally and checked data, population state and WAL reopen.

The stock archive fixture now restores a two-column primary key after
loading the rows of a fresh table in a single transaction. The WAL uses
the validated keyed table definition before the row records. It preserves
rows, duplicate and NULL rejection, and key metadata after reopen. Stock
PG16 and PG18 CI each passed all 34 checks. Adding a composite primary key
to an existing committed table remains unsupported.
[Composite-key archive CI](https://github.com/SB0LTD/ramsql/actions/runs/44962030582)

A separate candidate supports adding a composite primary key to an
existing dense table in its own transaction. Live validation and replay
borrow an empty primary-index bank, use a composite hash, and check
equality on collisions. Expected validation cost is linear in the
existing rows for a fixed-width key. The local change-log suite passed
1,119 assertions, including WAL rejection on duplicate rows. PG16 and
PG18 each passed all 35 stock and differential checks.
[Late composite-key CI](https://github.com/SB0LTD/ramsql/actions/runs/44962874305)

The current 118-program smoke inventory matched all 106 PostgreSQL
programs against native PG18.3, including the database lifecycle,
prepared transactions and maintenance cases run on separate fresh
instances. The oracle was built with XML support. The audit resolves
allocated type OIDs to their namespace, name and kind and retains the
raw OIDs. All 19 audit unit tests passed. All six MySQL programs matched
native MySQL 8.0.36 through PyMySQL. The six T-SQL programs returned their
expected rows through python-tds. Native SQL Server comparison and the
separate 755-record SQL feature inventory remain unqualified.

Combining MySQL `REPLACE` with an `AUTO_INCREMENT` primary key exposed
a guard that rejected the statement despite both paths sharing the
same insert implementation. The focused MySQL contract passed 1,530
assertions and 1,024 fuzz inputs after enabling the combination for the
supported single-key table type. It verifies explicit and generated
IDs, affected rows, rollback and WAL reopen.

RAMSQL `d1ddbe5` with ZPM `ed00a0a1` passed all 24 stock
tooling checks on both PostgreSQL 16 and 18. Stock plain and custom
imports passed row, default and constraint checks after WAL reopen.
Stock custom archives from RamSQL restored on both native servers and
passed the same checks. The archive fixture selects two tables and uses
`--no-owner --no-acl`. Schema ACL metadata, generated expressions,
partition and index discovery are exercised in separate probes.
The local Sig catalog, change-log and snapshot contracts passed
137, 1,089 and 122 assertions. Whole-database migrations, owner and ACL
restore, wider schema fixtures and general PostgreSQL conformance remain
open.
[PG16 and PG18 stock round trips](https://github.com/SB0LTD/ramsql/actions/runs/44926381895)

RAMSQL `af7af9a` with ZPM `64b1a717` passed the subscription probe
with the standalone connection alias and progressed through operator
dependency, security-label, and database metadata discovery. The custom
archive stopped at the first target-list `unnest(setconfig)` query.
The new executor expands one typed top-level UNNEST target after
filtering, using the same array reader as FROM UNNEST. The contract covers
null arrays, empty arrays, null elements, filters, ordering and row counts.
General set-returning expressions and multiple set targets remain open.
[PostgreSQL 16 and 18 archive metadata CI](https://github.com/SB0LTD/ramsql/actions/runs/44925969411)

RAMSQL `ea70fda` with ZPM `a6f6cfe0` completed the stock
subscription query on PostgreSQL 16 and 18. The dedicated metadata
probe found that the standalone database row used the canonical name
even when a connection supplied an alias. The stock dumps then failed
when reading `pg_amop` and `pg_amproc` as part of dependency
discovery. The follow-up exposes built-in B-tree strategies and the
typed support-procedure catalog. ZPM uses its typed comparator directly.
The follow-up also covers database and search-path metadata for custom
archives. Logical subscriptions and security label providers remain
outside the supported SQL surface.
[PostgreSQL 16 and 18 subscription CI](https://github.com/SB0LTD/ramsql/actions/runs/44925395409)

RAMSQL `c175b9f` with ZPM `c8b764ab` passed range and list
partition discovery, default-child removal, and restored defaults on
PostgreSQL 16 and 18. Both stock outbound dumps advanced to the
logical subscription count, which returned `TableNotFound`. The new
typed `pg_subscription` catalog is empty because the engine has no
logical subscriptions. The standalone server supplies its own database
row to the existing `pg_database` provider interface.
[PostgreSQL 16 and 18 partition CI](https://github.com/SB0LTD/ramsql/actions/runs/44924845762)

RAMSQL `0cadbf6` with ZPM `9b7446b8` passed CHECK and index
discovery on PostgreSQL 16 and 18. Both lanes compared inherited CHECK
locality, primary and covering indexes, and NULLS NOT DISTINCT.
Both outbound stock dumps passed those queries and reached
`pg_partitioned_table`, which returned `TableNotFound` during the
enum hash-partition check.
[PostgreSQL 16 and 18 CHECK and index CI](https://github.com/SB0LTD/ramsql/actions/runs/44924228856)

`pg_attrdef` assigns catalog OIDs to column defaults and stored
generation expressions. Current change records persist the OIDs,
legacy records assign them during replay, and checkpoint counters
preserve the high-water mark after a default is dropped. The Sig
change-log and base-snapshot suites passed 1,089 and 122 assertions.
The `adbin` representation remains SQL expression text for
`pg_get_expr`.

RAMSQL `26d1089` with ZPM `ed5493c7` passed default-expression
discovery on PostgreSQL 16 and 18, including generated values and
identity preservation after a column rename. Both lanes passed native
plain and custom imports. Outbound stock `pg_dump` passed default
discovery and reached the CHECK constraint projection, which reported
`ColumnNotFound` for its `conislocal` query.
[PostgreSQL 16 and 18 default-expression CI](https://github.com/SB0LTD/ramsql/actions/runs/44923741114)

`pg_attribute` and `pg_type` expose the column and type metadata
used by stock `pg_dump`. Attribute and type storage policies match so
the dump does not emit an ALTER for a storage override. Attribute
locality reflects supported inheritance and partitions. Statistics
targets use the advertised PostgreSQL 16 default, and compression
and option fields have no overrides. RamSQL materializes added column
values, so `atthasmissing` is false and `attmissingval` is a typed
`anyarray` NULL. That pseudo-type is available for catalog output.

PostgreSQL 18.0's dump client can export the internal `pg_attver` column
option. The restore path accepts unqualified SET and RESET for that
reserved option, matching the later PostgreSQL 18 handler. It checks the
relation, owner, column and transaction mode and takes a SHARE UPDATE
EXCLUSIVE lock for an options-only command. The command leaves attributes,
rows and WAL unchanged. The DDL contract covers replay, compound ALTER,
bad syntax and two transactions contending for the lock.
User-configurable attribute options such as `n_distinct` remain open.

RAMSQL `9e4bfa6` with ZPM `7a160f13` passed the column discovery
projection against PostgreSQL 16 and 18, including inherited and
local columns, type formatting and the missing-value result OID.
The standalone Windows Sig catalog suite passed 118 assertions.
Native plain and custom imports passed row and constraint checks
after WAL reopen. Both outbound stock dumps passed column discovery
and returned `ColumnNotFound` on the subsequent `pg_attrdef` query
for column defaults. Both stock directions on both versions remain
the merge gate.
[PostgreSQL 16 and 18 column discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44921924815)

`pg_event_trigger` exposes the stock catalog at OID 3466, with an
internal `"char"` firing mode and `text[]` command tags. It has no rows
because RamSQL does not support DDL event triggers. Single-array
`unnest` in FROM uses the input's element type and emits values in
storage order, preserving NULL elements and supporting
`WITH ORDINALITY`. The stock tag expression uses a correlated array
subquery. Target-list and multi-array `unnest` remain open.

RAMSQL `2294b9b` with ZPM `935daea0` passed event-trigger discovery
on PostgreSQL 16 and 18. Both lanes matched native results for
parameterized tag quoting, multidimensional arrays, NULLs, duplicates,
and ordinality in text and binary formats. The standalone Windows
Sig catalog suite passed 116 assertions. Native plain and custom
imports passed row and constraint checks after WAL reopen. Both
outbound dumps passed event-trigger discovery and reached the
`pg_attribute` and `pg_type` column discovery query, which returned
`ColumnNotFound`. That projection needs additional storage, options,
and missing-value metadata. Both stock directions on both versions
remain the merge gate.
[PostgreSQL 16 and 18 event-trigger CI](https://github.com/SB0LTD/ramsql/actions/runs/44920992058)

`pg_range` exposes the six built-in ranges the Sig engine supports.
It derives subtype and B-tree operator-class references from the
existing registries and identifies the canonicalization routines
used for discrete integer and date ranges. PostgreSQL's companion
multirange OIDs let the stock `pg_cast` filter identify generated
casts. Multirange values and casts, subtype-distance callbacks,
direct SQL calls to canonicalization callbacks, and custom ranges
remain open.

RAMSQL `c6b7c51` with ZPM `393f4b0b` passed range discovery on
PostgreSQL 16 and 18. Both lanes compared range values and catalog
metadata in text and binary formats, resolved the three canonical
callbacks, and verified the stock cast filter. The standalone
Windows Sig catalog suite passed 110 assertions. Native plain and
custom imports passed row and constraint checks after WAL reopen.
Both outbound dumps passed the cast scan and reached the
`pg_event_trigger` discovery query, which returned `TableNotFound`.
Both stock directions on both versions remain the merge gate.
[PostgreSQL 16 and 18 range discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44920438148)

`pg_conversion` exposes relation OID 2607 with PostgreSQL's encoding
IDs, `regproc` callback column and Boolean default flag. RamSQL uses
UTF-8 for both client and server. UTF-8 identity transfer calls no
conversion procedure, so the catalog has zero rows. Cross-encoding
transcoding and user-defined conversions remain open. The standalone
Windows Sig catalog suite passed 107 assertions.

RAMSQL `d921dd3` with ZPM `9c4e83bb` passed conversion discovery on
PostgreSQL 16 and 18. Both lanes checked the stock projection, full
column types, relation OID, multilingual UTF-8 round trips in text
and binary formats, and rejection of LATIN1. Native plain and custom
imports passed row and constraint checks after WAL reopen. Outbound
`pg_dump` passed conversion discovery and stopped with `TableNotFound`
on the `pg_range` subquery in its `pg_cast` scan. Both stock directions
on both versions remain the merge gate.
[PostgreSQL 16 and 18 conversion CI](https://github.com/SB0LTD/ramsql/actions/runs/44919740184)

`pg_default_acl` exposes PostgreSQL's relation OID 826, with `"char"`
object codes and `aclitem[]` for both stored grants and the baseline
returned by the stock discovery query. Built-in privileges are
computed by `acldefault`. The catalog is empty because RamSQL has no
`ALTER DEFAULT PRIVILEGES` entries. The sequence catalog code
`S` is converted to `s` by the stock query. Table defaults follow the
server's advertised PostgreSQL 16 baseline. PostgreSQL 17 and 18 also
include `MAINTAIN`. The standalone Windows Sig catalog suite passed 105
assertions, including both arms of the stock ACL expression.

RAMSQL `65c5725` with ZPM `d94845a9` passed default ACL discovery
on PostgreSQL 16 and 18. Both lanes checked the stock projection's
type OIDs, the sequence-code translation, schema-local empty ACLs,
the built-in privilege lists and NULL arguments. Native plain and
custom imports passed row and constraint checks after WAL reopen.
Outbound stock `pg_dump` passed default ACL discovery and stopped
with `TableNotFound` on `pg_conversion`, before creating an archive.
Both stock directions on both versions remain the merge gate.
[PostgreSQL 16 and 18 default ACL CI](https://github.com/SB0LTD/ramsql/actions/runs/44919209003)

The stock `pg_foreign_data_wrapper` query uses the allocator-free
`pg_options_to_table(text[])` row source, SQL identifier and literal
quoting, and the default owner-only USAGE ACL. The Sig executor preserves
the outer row when the option function is the first FROM item in a
correlated array subquery. The PostgreSQL codec resolves explicit SELECT
parameter casts before probing FROM relations, so clients can bind option
arrays for table functions and derived tables. FDW handler callbacks and
DDL for setting wrapper options remain open. Identifier quoting uses
PostgreSQL 18's keyword categories.

The Windows Sig catalog, query-composition, catalog-security and
PostgreSQL protocol suites passed 101, 7,467, 1,594 and 23,830
assertions, respectively.

RAMSQL `0757df8` with ZPM `aaf1faa1` passed foreign-data-wrapper
discovery on PostgreSQL 16 and 18. Both lanes compared the stock
projection on an empty catalog and a created wrapper, option expansion
with text and binary results, quoting, and parameterized correlated
subqueries. Native plain and custom imports passed with row and
constraint checks after WAL reopen. Outbound stock `pg_dump` passed the
wrapper query and stopped with `TableNotFound` on `pg_default_acl` before
producing an archive. Both stock directions on both versions remain the
merge gate.
[PostgreSQL 16 and 18 foreign-data-wrapper CI](https://github.com/SB0LTD/ramsql/actions/runs/44918456811)

`pg_ts_config` exposes the supported `pg_catalog.simple` configuration
(OID 3748), with the bootstrap owner and a reference to the built-in
`default` parser (OID 3722). The standalone Windows Sig catalog suite
passed 93 assertions, including the stock projection and joins to the
namespace, owner and parser catalogs. The row describes the existing
Sig text-search configuration. Custom configurations and Snowball
configurations remain open.

RAMSQL `10930e2` with ZPM `ec6015d3` passed configuration discovery
against PostgreSQL 16 and 18 in text and binary modes. Native plain
and custom imports passed with row and constraint checks after WAL
reopen. Outbound `pg_dump` passed configuration discovery and then
received `UndefinedFunction` from its `pg_foreign_data_wrapper`
query in that earlier revision.
[PostgreSQL 16 and 18 text-search configuration CI](https://github.com/SB0LTD/ramsql/actions/runs/44912646310)

`pg_ts_dict` exposes the built-in `pg_catalog.simple` dictionary.
Its row uses PostgreSQL dictionary OID 3765, the bootstrap owner and
catalog namespace, and a reference to the supported `simple` template.
The default initialization has no options, so `dictinitoption` is SQL
NULL with type `text`. The row describes the existing stateless Sig
dictionary. Custom dictionaries and configurable initialization remain open.

RAMSQL `b9f3cde` with ZPM `ed450a4e` passed dictionary discovery on
PostgreSQL 16 and 18. CI compared the full stock projection in text and
binary mode and followed the owner, namespace, template and callback
references. Native plain and custom imports passed with row and constraint
checks after WAL reopen. The standalone Windows Sig catalog suite passed
91 assertions. Outbound `pg_dump` passed dictionary discovery and stopped
on the missing `pg_ts_config` catalog. The next catalog needs the
supported configuration's owner, namespace and parser reference. Both
stock directions on both versions remain the merge gate.
[PostgreSQL 16 and 18 text-search dictionary CI](https://github.com/SB0LTD/ramsql/actions/runs/44910583546)

`pg_ts_template` exposes the built-in `pg_catalog.simple` template with
typed `regproc` references to `dsimple_init` and `dsimple_lexize`. Both
references resolve through `pg_proc`. The Sig dictionary uses fixed,
stateless initialization and ASCII case folding. Custom templates,
custom dictionary options and direct SQL invocation of the internal
callbacks remain open.

RAMSQL `4f7ab02` with ZPM `516ed804` passed template discovery on
PostgreSQL 16 and 18. Both lanes matched the stock catalog projection,
text and binary `regproc` results, callback signatures, and default
dictionary normalization for mixed case, common words and inflections.
Native plain and custom imports passed with row and constraint checks
after WAL reopen. Outbound `pg_dump` passed template discovery and stopped
with `TableNotFound` on `pg_ts_dict`. Dictionary discovery needs the
supported dictionary's owner, namespace, template link and initialization
options. Both stock directions on both versions remain the merge gate.
[PostgreSQL 16 and 18 text-search template CI](https://github.com/SB0LTD/ramsql/actions/runs/44909920551)

`pg_ts_parser` exposes `pg_catalog.default`, the tokenizer used by
`pg_catalog.simple`. The startup, next-token, shutdown and token-type
references use `regproc` and resolve through `pg_proc`. The token-type
descriptors use the IDs emitted by the Sig tokenizer and drive the
`simple` dictionary's filtering. The headline reference is zero because
headline generation is unavailable. The callback rows are metadata for
internal routines. Parser registration and direct SQL invocation of
callbacks remain open.

RAMSQL `de05533` with ZPM `3fe43949` passed parser discovery on
PostgreSQL 16 and 18. Both lanes compared the stock projection, typed
references and callback signatures, and matched native `to_tsvector`
output for hyphenated words, URLs, markup, email and numbers. Both also
passed stock plain and custom imports with row and constraint checks after
WAL reopen. Local WSL could not start, so the standalone Sig catalog suite
was not run for this revision.

That candidate passed parser discovery on both versions and stopped
with `TableNotFound` on `pg_ts_template`.
[PostgreSQL 16 and 18 text-search parser CI](https://github.com/SB0LTD/ramsql/actions/runs/44906328296)

`pg_opclass` and `pg_opfamily` share the registry for 26 default index
classes across 21 families. Each row uses PostgreSQL 16 catalog OIDs and
links to the supported `btree` method and indexed type. Qualification
compares every row and link and exercises unique-index creation, ordered
reads, equality, and duplicate rejection for each type. The PostgreSQL 18
comparison matches generated class OIDs by method and name. These catalog
entries describe supported SQL semantics. Explicit operator-class selection,
per-index `pg_index.indclass`, planner use of PostgreSQL operator families,
and family-member catalogs remain open.

RAMSQL `6a737d3` with ZPM `14a11b7c` passed operator-class and family
qualification on PostgreSQL 16 and 18. Both lanes passed stock plain and
custom imports with row and constraint checks after WAL reopen. The local
Sig catalog suite passed 82 assertions.

That candidate passed operator-class discovery and stopped with
`TableNotFound` on `pg_ts_parser`.
[PostgreSQL 16 and 18 operator-class discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44899082739)

`pg_am` exposes the two implemented access methods with PostgreSQL table
and index kind codes and typed `regproc` handler references. Handler OIDs
resolve to `pg_proc` and their argument and result pseudo-types are visible
in `pg_type`. The same OID alias is used for operator implementation
references. Handler entries identify built-in implementation paths. Custom
access methods and direct invocation of PostgreSQL handlers remain open.

`regproc` resolves catalog and visible public routine names, supports
qualified and quoted names, accepts numeric OIDs, and preserves the stored
OID through binary encode and WAL replay. Ambiguous and missing names return
NULL through `to_regproc` and raise errors in strict casts. Routine
dependency tracking in stored expressions and `regprocedure` remain open.

B12 wave 7: regprocin reads its text as PostgreSQL 18.7 does
(`src/core/sql/qualified_names.sig`). `-` and digits are an OID as oidin
reads them (a leading 0 is octal; `invalid input syntax for type oid`
22P02, `value "x" is out of range for type oid` 22003). Names follow
stringToQualifiedNameList (`invalid name syntax` 42602; whitespace, `\v`
and `\f` around dots; quoted names keep case and may be empty; 63-byte
truncation) and DeconstructQualifiedName (`improper qualified name (too
many dotted names)` 42601, `cross-database references are not
implemented` 0A000 for a catalog other than the current database; both
raised by `to_regproc` too). Strict input reports `function "x" does not
exist` (42883) and `more than one function named "x"` (42725) with the
input text and the literal's position; `to_regproc` returns NULL for
those, for bad syntax and for bad OIDs. `contract-sql-catalog` checks it.

RAMSQL `459011f` with ZPM `b4415a17` passed access-method and handler
comparisons on PostgreSQL 16 and 18. Both lanes verified bound routine
names and binary OIDs through an overloaded name, and passed stock plain
and custom imports with row and constraint checks after WAL reopen. The
local Sig catalog suite passed 79 assertions, including scalar and array
`regproc` replay.

That candidate passed access-method discovery and failed with
`TableNotFound` on `pg_opclass`.
[PostgreSQL 16 and 18 access-method discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44897386171)

`pg_operator` now exposes PostgreSQL identities for 427 concrete operator
signatures that execute in Sig. It includes prefix and infix signatures,
argument and result OIDs, owner and namespace, and links to internal
implementation rows in `pg_proc`. Commutators and negators link to published
signatures. The stock projection of `oprcode` uses OIDs. Planner estimator
callbacks, polymorphic operator metadata and operator DDL remain open.
The CI probe compares each published signature and runs
typed operands against both PostgreSQL versions.

For first-source catalog rows in eligible left-deep joins, the executor
applies the existing early WHERE filter before reserving workspace for a
row. The filter is limited to infallible predicates and kept out of outer
joins. The routine catalog suite passed 767 assertions and replayed 156
WAL records with its existing workspace.

On RAMSQL `1de34ce` with ZPM `b70b3dfb`, PostgreSQL 16 and 18 both
passed the comparison of all 427 operator signatures, implementation
signatures and representative expression results. Both also passed stock
plain and custom imports and row and constraint checks after WAL reopen.
That candidate reached access-method discovery on both versions and
stopped with `UndefinedObject` on `pg_am.amhandler::pg_catalog.regproc`.
[PostgreSQL 16 and 18 operator discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44894008040)

Type discovery now exposes `pg_type.typacl` as `aclitem[]` and
`typisdefined` as boolean for defined built-in and user types. The types
have no explicit ACL overrides. `acldefault('T', owner)` provides USAGE for
PUBLIC and the owner. Shell type creation and per-type grants remain open.
Type and relation kind fields used by the discovery query return PostgreSQL
`"char"` values, including the range kind and a composite type's relation
kind. The subsequent language discovery query uses the same owner and
PUBLIC USAGE defaults through `acldefault('l', owner)`.

`name` subscripting uses zero-based byte offsets and the 64-byte padded
representation. Out-of-range or NULL indices yield NULL, padding yields
zero, and fixed-length slices return an unsupported-feature error. Name
casts clip at a UTF-8 boundary. The native comparison exercises stock
discovery predicates on built-in types, enums, domains, composites and
their array types, and checks byte subscripting and wire types.

On RAMSQL `8ef23fe` with ZPM `60e82388`, the PostgreSQL 16 and 18 lanes
passed the catalog comparisons and stock plain and custom imports, including
row and constraint checks after WAL reopen. The local Sig catalog and catalog
security suites passed 75 and 1,594 assertions, respectively.

That candidate passed type and language discovery and stopped at operator
discovery with `TableNotFound`.
[PostgreSQL 16 and 18 type discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44805214919)

Function discovery now reads routine owners and SQL language OIDs from the
catalog. `acldefault('f', owner)` grants EXECUTE by default to the owner and
PUBLIC. For supported functions and procedures, owner-authorized
`GRANT EXECUTE` and `REVOKE EXECUTE` update the visible `pg_proc.proacl` and
actual call permissions. The ACL and owner are versioned and survive WAL
replay and routine replacement. Older routine records imply the bootstrap owner
and default ACL. The default routine ACL admits 16 named grantees besides the
owner and PUBLIC, and catalog output uses the configured text capacity. Grant
delegation and multi-object statements remain open.

`pg_init_privs` exposes the explicit bootstrap namespace ACLs.
`pg_cast` lists the supported PostgreSQL binary-coercion entries that have no
separate function. `pg_transform` has catalog metadata and no rows because
language transforms cannot be installed. `pg_proc.proargtypes` stays a textual
OID list. The native comparison exercises stock function discovery against a
real user function and compares its default and modified routine ACLs.

RAMSQL `86626c3` with ZPM `c5f4a78c` passed function discovery and stock
imports on both PostgreSQL 16 and 18. The local Sig routine contract passed
767 assertions and replayed 156 WAL records, including ACL changes on a
trigger function and rollback of a pending revoke.

That candidate reached type discovery and failed with `ColumnNotFound`
before creating an archive.
[PostgreSQL 16 and 18 function discovery CI](https://github.com/SB0LTD/ramsql/actions/runs/44803356629)

Namespace introspection now returns `pg_namespace.nspacl` as `aclitem[]`
(OID 1034), with NULL before a custom schema ACL is materialized. The
projection reads visible schema grants and owner privilege changes.
`acldefault('n', owner)` provides the schema default for stock tools.
Catalog output uses RAMSQL's actual role names. General ACL input and
broader grant administration remain open.

The parser accepts the stock table-selection predicate
`OPERATOR(pg_catalog.=) ANY (array)` and uses the existing quantified
comparison semantics for ANY, SOME and ALL. Single-transaction restore can
add a single-column primary key to a table created and populated earlier in
that transaction. The WAL records the validated keyed definition before
the inserts. Late key creation after writes to an existing table and late
composite keys retain their earlier restrictions.

The stock-tooling CI gate runs actual PostgreSQL 16 and 18 clients against
the pinned RAMSQL build. It checks namespace ACL values and wire metadata,
unmodified native plain and custom imports including forced WAL reopen, and
the reverse custom export. Both native versions matched the namespace ACL
values and wire type. Both passed the stock plain and custom imports,
single-transaction restore, constraint checks and WAL reopen.
[Stock tooling CI](https://github.com/SB0LTD/ramsql/actions/runs/44761342559)

The candidate now sizes SELECT projections separately from stored rows.
The default RAMSQL build allows 48 projected columns, eight stored columns
and eight relations. Query workspace still accounts for projected cells.
`pg_tablespace` exposes the two built-in placements. `pg_foreign_table`
has the stock column types and stays empty until foreign tables are
implemented. `pg_class` exposes ownership, explicit composite type OIDs,
and visible table ACLs. Ordinary tables still lack implicit row type OIDs.
Relations have no PostgreSQL heap pages or transaction-age bookkeeping, and
no analyzed cardinality estimate or per-relation storage options.
`acldefault` also handles tables, sequences and tablespaces. The catalog
contract covers a populated wide DISTINCT result, stored-width rejection,
and table ACL grants and revocation.

CI built RAMSQL `cec3f10` against ZPM `5fe6f380` and ran the stock
PostgreSQL 16 and 18 tools. Both lanes pass namespace ACL and relation
discovery, and validate rows and constraints after stock plain and custom
imports and a WAL reopen. The dump fixture uses two public tables and
`--no-owner --no-acl`. Local Sig catalog, catalog security and core DDL
contracts passed with 69, 1,594 and 1,192 assertions, respectively.

That earlier candidate passed table discovery and failed with
`TableNotFound` in function discovery, before it could produce an archive.
[Stock tooling CI](https://github.com/SB0LTD/ramsql/actions/runs/44785147029)

## Shipped RAMSQL evidence, 20 November 2026

The beta.3 [prerelease](https://github.com/SB0LTD/ramsql/releases/tag/ci-v0.3.0-beta.3-run.44655295188.1) matches RAMSQL main at
`ee803728`. Its [release matrix](https://github.com/SB0LTD/ramsql/actions/runs/44655295188) passed the four exact Linux
PostgreSQL 16/18 lanes, the PostgreSQL COPY/backpressure comparison, six
hosted package suites, and native SB0X and SB0K boots. The source-built OS
suites exercised four process-kill boundaries and a selector rename failure
during live checkpoint rotation. This release supports checkpointing a single
durable PostgreSQL database with supported public base tables. Online backup,
full catalog snapshots and physical power-loss qualification remain open.

The 118-program cross-engine smoke run below retains its original revision
and scope. It covers 106 PostgreSQL programs, six MySQL programs and six SQL
Server programs. The separate 755-record PostgreSQL inventory, general
stock dump/restore and application parity remain open.

## Native conformance checkpoint — 18 November 2026

The unchanged 118-program smoke inventory passed against PostgreSQL 18.3,
MySQL 8.4.13 and SQL Server 2022 CU28 on the qualified beta candidate. This
inventory exercises 106 PostgreSQL, six MySQL and six SQL Server programs.
The separate PostgreSQL feature inventory contains 755 records. Full
coverage of that inventory and complete MySQL and SQL Server dialects remain
open.
[Native inventory results](https://github.com/benor1470/dbMeter/actions/runs/44203962081) ·
[RAMSQL scope and open gaps](https://github.com/SB0LTD/ramsql/blob/main/compatibility/GAP_CLOSING_PLAN.md)

The ordinary COMMIT fix landed in ZPM and RAMSQL and shipped in beta.3 CI
prerelease `44252147423.1` after the full hosted and SB0X/SB0K matrix. The exact
packaged Linux binary passed the four PostgreSQL 16 and 18 memory and durable
SCRAM lanes. An independent audit verified all 29 release assets and all 28
listed checksums. The published Windows executable passed 4,602 and 5,246
wire assertions at one and four workers, independent client drivers, 8,598
SCRAM assertions and 83 persistence cases with five process crash cycles.
[ZPM COMMIT fix](https://github.com/SB0LTD/zpm/pull/253) ·
[Published beta.3](https://github.com/SB0LTD/ramsql/releases/tag/ci-v0.3.0-beta.3-run.44252147423.1)

The combined simple and extended query draft passed 58 simple-query
comparisons, 15 extended checks and seven extended COPY cases with memory
and synchronous WAL at one and four workers. Both durable WALs were
successfully reopened. Native SB0X passed 966 boot assertions and SB0K
passed 952. The original COMMIT regression ran in the same exact candidate.
Multi-command simple COPY remains unsupported and fails before executing
any part of the batch. PostgreSQL 18.3's bare Sync behavior after a simple
query within an extended group diverges on one observed schedule. RAMSQL
commits that group before reporting idle and keeps the connection usable.
[Core draft](https://github.com/SB0LTD/zpm/pull/261) ·
[Product replay](https://github.com/SB0LTD/ramsql/actions/runs/44264474861)

Stock PostgreSQL 18.3 plain restore now passes for an ordinary two-table
fixture, in memory and through forced stop and WAL reopen at one and four
workers. Both primary keys, the foreign key, CHECK, NOT NULL and the omitted
default were verified after replay. Export advances through settings, the
relation guard, catalog `tableoid`, and real `pg_depend`, then stops in the
namespace ACL query. Existing stock export still needs `nspacl`, `acldefault`,
and later catalog projections. Separate native comparisons proved durable
schema owner identity and private schema usage checks. General late keys,
single-transaction restore and full outbound round trips remain open.
[Exact tooling trace](https://github.com/SB0LTD/ramsql/actions/runs/44255933360) ·
[Schema ownership](https://github.com/SB0LTD/ramsql/actions/runs/44258009287) ·
[Private schema usage](https://github.com/SB0LTD/ramsql/actions/runs/44260004999)

## Catalog and security candidate (lane B11, wave 3) - 5 November 2026

Branch `b11/catalog-security` (rebased on 4c028a6) closes seven smoke programs
test-first: PG.CATALOG, PG.SECURITY.ROLE, PG.SECURITY.RLS,
PG.UTILITY.COMMENT, PG.INTEGRATION.EXTENSION, PG.INTEGRATION.FOREIGN and
PG.INTEGRATION.REPLICATION. The unchanged driver moves from 89 passes to
96; it still exits 1 SqlConformanceIncomplete and no other program
changed. `contract-sql-catalog-security`
(tests/test_sql_catalog_security.sig) covers values, column names, OIDs
and typmods, exact SQLSTATEs (42501, 42939, 55006, 0LP01, 42710, 42704,
2BP01, 42P01, 42703, 42809, 3F000, 42601, 42804, 0A000, 22023, 54000),
statement atomicity, waits on uncommitted objects and table locks, SET ROLE
in the tx-session settings, and replay of every committed record into a
replica plus crafted records that must fail closed. Only the seven oracle
programs are native-verified; every other expectation is pending native
verification. Details, limits and open items: docs/SQL_CATALOG_SECURITY.md.

Durability: change-record ops 70 object_create and 71 object_drop (72-79
reserved, unused); value tags 36-41 and table definition format 4 unused;
existing records replay unchanged. Roles, grants, owners and RLS flags,
policies, comments, wrappers, servers and publications are versions in one
catalog-object store (Config.catalog_objects, object_text_bytes,
policy_roles). Roles are SQL-level: RAMSQL's single SCRAM user runs as the
bootstrap superuser `ramsql` (OID 10); created roles have no passwords and
are entered with SET ROLE. Wrappers, servers and publications are catalog
entries only (no foreign scans, no logical replication).

PG.TYPE.ENUM_DOMAIN_COMPOSITE remains open: its oracle OIDs 18673 / 18682
are the native cluster's OID counter after the earlier programs of the
oracle run (a fresh database would give OIDs about 2,278 lower, and ZPM
allocates two OIDs per keyed table where PostgreSQL allocates five), so
passing it would mean seeding the counter with the expected value.

## JSON and aggregates candidate (lane B11, wave 3) - 5 November 2026

Branch `b11/json-agg` (on 6f32405) closes six smoke programs test-first:
PG.AGG.COLLECTION, PG.JSON.AGG, PG.AGG.ORDERED_SET, PG.JSONB.MODIFY,
PG.JSON.PATH and PG.JSON.TABLE. The unchanged driver moves from 83 passes
to 89; it still exits 1 SqlConformanceIncomplete and no other program
changed. `contract-sql-json-agg` (tests/test_sql_json_agg.sig) covers
values, column names and OIDs, NULLs and empty inputs, exact SQLSTATEs
(22004, 22033-2203G, 42601, 42803, 42804, 42809, 42883, 42P10, 42701,
42704, 22023, 22003, 22012, 22P02, 2202E, 0A000, 54000, 54001), statement
atomicity, work budgets and cancellation, and replay into a replica. Only
the six oracle programs are native-verified; every other expectation is
pending native verification. Details, limits and open items:
docs/SQL_JSON_AGG.md.

Durability: no new change-record op (45-49 unused) and no new value tag
(32-35 unused). The new jsonpath type (OID 4072) stores its canonical text
with the existing text value tag; replay rejects a jsonpath that is not its
own canonical text (InvalidChangeRecord). pg_type grows from 78 to 80 rows.

## Routines candidate (lane B11, wave 3) - 5 November 2026

Branch `b11/routines` (rebased on f505a80) closes four smoke programs
test-first: PG.ROUTINE.FUNCTION, PG.ROUTINE.PROCEDURE, PG.ROUTINE.TRIGGER
and PG.ROUTINE.RULE. The unchanged driver moves from 79 passes to 83; it
still exits 1 SqlConformanceIncomplete and no other program changed.
`contract-sql-routines` (tests/test_sql_routines.sig, 663 assertions)
covers values, column names and OIDs, command tags, exact SQLSTATEs (42883,
42725, 42723, 42P13, 42809, 42P17, 42710, 42704, 42601, 42703, 42702,
2BP01, 0A000, P0001, P0002, P0003, 2F005, 20000, 22004, 22005, 22012,
22P02, 23502, 23505, 54000, 54001, 57014), statement atomicity, two-
transaction schedules (pending CREATE / DROP FUNCTION visibility and waits,
CREATE TRIGGER against a writer, a DO block restarted after a lock wait),
work budgets and cancellation inside routine loops, capacities, crafted
change records and replay of every committed record into a replica that
must answer, and fire its triggers and rules, like the primary. Only the
four oracle programs are native-verified; every other expectation is
pending native verification. Details, limits and open items:
docs/SQL_ROUTINES.md.

Durability: routines, triggers and rules are their own MVCC catalog objects
with change-record ops 60-65 (60/61 create/drop routine, 62/63 trigger,
64/65 rule; 66-69 reserved), each a length-prefixed payload validated
before anything applies. Existing records and the definition format are
unchanged.
## Text candidate (lane B11, wave 3) - 5 November 2026

Branch `b11/text` (rebased on 8ae0468) closes four smoke programs
test-first: PG.FUNC.DISCOVERY, PG.TEXT.COLLATION, PG.PRED.REGEX and
PG.TEXT.SEARCH. The unchanged driver moves from 96 passes (8ae0468) to 100;
it still exits 1 SqlConformanceIncomplete and no other program changed.
`contract-sql-text` (tests/test_sql_text.sig, 3341 assertions) covers
values, type OIDs, typmods and column names, NULLs, exact SQLSTATEs (new
42P21, 2201B, 2200C; also 42804, 42704, 3F000, 0A000, 22P02, 22003, 22012,
22023, 22025, 42601, 42883, 42P01, 42703, 23514, 54000, 54001, 57014),
statement atomicity, work budgets and cancellation for regular expressions
and text search, wire text and replay compared with
sameDatabase/sameCatalog. Only the four oracle programs are
native-verified; every other expectation is pending native verification
(each was compared by hand with a local PostgreSQL 18.3, LOCALE 'C', not a
recorded oracle run). Scope and limits: [SQL_TEXT.md](SQL_TEXT.md).

pg_typeof returns a new regtype value type (2206) with oid's operators;
pg_get_serial_sequence names SERIAL and identity sequences. COLLATE
supports the collations identical to this C database ("default", "C",
"POSIX", "ucs_basic") with parse_collate.c's explicit derivation (42P21);
column collations other than "default" are 0A000. Regular expressions are
regcomp.c's ARE language compiled to a bounded Pike VM (Config.regex_states,
default 512; one checkpoint per text position), with `~ ~* !~ !~*`,
SIMILAR TO, similar_to_escape and regexp_like; back references and BREs are
0A000. Full text search adds tsvector/tsquery (canonical text), the
default parser translated from wparser_def.c, the `simple` configuration,
to_tsvector/to_tsquery/plainto_tsquery/phraseto_tsquery and `@@` with
phrase semantics; Snowball configurations and default_text_search_config
forms are 0A000. Durability: value tags 28 tsvector, 29 tsquery (canonical
text, re-read on replay) and 30 regtype; ops 40-44 and tag 31 unused; no
table-definition format change. The pg_type view has 86 rows.

## Transaction and session candidate (lane B11, wave 3) - 5 November 2026

Branch `b11/tx-session` (on 20e7528) closes eight smoke programs
test-first: PG.TX.ISOLATION, PG.TX.CHARACTERISTICS, PG.TX.LOCK_MODES,
PG.TX.TABLE_LOCK, PG.CURSOR, PG.SQL_PREPARE, PG.SESSION.SETTINGS and
PG.SESSION.NOTIFY. The unchanged driver moves from 71 passes to 79; it
still exits 1 SqlConformanceIncomplete and no other program changed.
`contract-sql-tx-session` (tests/test_sql_tx_session.sig) covers values,
column names, OIDs and typmods, exact SQLSTATEs (40001, 25001, 25006,
25P01, 55P03, 55000, 34000, 42P03, 26000, 42P05, 42601, 42804, 42P18,
42704, 22023, 42P01, 3F000, 0A000, 54000), statement atomicity,
two-connection schedules (REPEATABLE READ conflicts, SSI write skew and
pivots, DEFERRABLE waits, LOCK TABLE and row-lock matrices, advisory locks,
LISTEN/NOTIFY across store connections and the wire) and replay of
REPEATABLE READ / SERIALIZABLE commits into a replica. Only the eight
oracle programs are native-verified; every other expectation is pending
native verification. Details, limits and open items: docs/SQL_TX_SESSION.md.

Durability: no new change-record op (50-59 unused) and no definition format
change; the lane adds transaction, lock and session state only.
SERIALIZABLE is SSI at relation granularity: sound, with more serialization
failures than PostgreSQL's tuple-level SSI; it is not claimed to match
PostgreSQL's failure set.

## Schema-object candidate (lane B11, wave 2) - 5 November 2026

Branch `b11/schema-objects` (rebased on d91020c) closes the thirteen
schema-object smoke programs test-first: PG.INDEX.SECONDARY,
PG.INDEX.ADVANCED, PG.DML.UPSERT_UNIQUE, PG.CONSTRAINT.FK,
PG.CONSTRAINT.DEFERRED, PG.CONSTRAINT.EXCLUSION, PG.VIEW.ORDINARY,
PG.VIEW.MATERIALIZED, PG.DDL.CREATE_VARIANTS, PG.DML.MERGE,
PG.DDL.VIRTUAL, PG.DDL.INHERITANCE and PG.DDL.PARTITION. The unchanged
driver moves from 45 passes (d91020c) to 58; it still exits 1
SqlConformanceIncomplete and no other program changed.
`contract-sql-schema-objects` (tests/test_sql_schema_objects.sig) covers
values, exact SQLSTATEs (23503, 23505, 23514, 23P01, 23502, 2BP01, 42P07,
42P01, 42703, 42704, 42701, 42804, 42809, 42830, 42P10, 42P16, 42P17,
55000, 21000, 428C9, 0A000, 54000), statement atomicity, concurrent
schedules (unique-index and upsert races, FOREIGN KEY insert against parent
delete, exclusion waits, deferred commits, MERGE EvalPlanQual and source
locks, DROP against view creators) and replay of every committed record
into a replica that must answer like the primary. Only the thirteen oracle
programs are native-verified; every other expectation is pending native
verification.

Durability: no new change-record op was needed. Every new object rides on
the existing table definition ops (1 create_table, 12 alter_table, 2
drop_table, 11 truncate, 3/4/5 rows) with definition format version 3,
written only when a definition needs it (version-1/2 records stay byte
identical and still replay): column flag bit 5 VIRTUAL; constraint kinds 4
FOREIGN KEY and 5 EXCLUDE with DEFERRABLE / INITIALLY DEFERRED flags;
relkind ('r', 'v', 'm', 'p'), secondary indexes with their OIDs, view query
text and dependencies, the inheritance / partition parent and the partition
strategy and bound. CREATE / DROP INDEX and REFRESH ... [NO] DATA rewrite
the table through op 12; views and materialized views are op 1 / op 2;
REFRESH logs op 11 plus inserts.

Limits: Config.table_indexes (4) secondary indexes per table and
Config.index_entries entries per index (0: the version arena; no storage
with external_storage), IndexCapacity 54000; Config.expansion_bytes (4096)
for a statement plus its expanded views / inheritance / partition texts,
TextCapacity 54000; Config.constraint_modes (8) SET CONSTRAINTS names;
8 MERGE WHEN clauses. CREATE / DROP INDEX and REFRESH WITH [NO] DATA copy
the table slot like ALTER TABLE (AccessExclusive, a free slot until
commit). Indexes are hash multimaps over plain key columns (equality only);
expression elements and predicates are definitions. UNIQUE / FOREIGN KEY /
EXCLUDE checks scan the version arena. Views are read-only; UPDATE/DELETE
through an inheritance parent with children and keys on partitioned tables
are 0A000; TEMP tables are ordinary durable tables. Non-deferrable foreign
keys are checked per row (PostgreSQL checks NO ACTION at statement end);
deferred checks never wait for another live writer (that writer's own
check sees the commit). No SQL family, production or native parity claim
follows from these smokes.

## Advanced types candidate (lane B11) - 5 November 2026

Branch `b11/types-advanced` (on 8458d77) closes six smoke programs
test-first: PG.TYPE.CATALOG_IDS, PG.TYPE.ARRAY, PG.TYPE.RANGE,
PG.TYPE.NETWORK, PG.TYPE.GEOMETRIC and PG.TYPE.XML. The unchanged driver
moves from 39 passes to 45; it still exits 1 SqlConformanceIncomplete and
no other program changed. `contract-sql-types-advanced`
(tests/test_sql_types_advanced.sig) covers values, OIDs/typmods, NULLs,
ordering and hash consistency, casts, exact SQLSTATEs, atomicity, wire
send/receive and replay compared with sameDatabase/sameCatalog. Only the
six oracle fixtures are native-verified; every other expectation is pending
native verification.

Array types are the unnamed values of DataType/Type (element ordinal with
bit 7 set), so every scalar type has its array type. Arrays, ranges and XML
live inline in the cell's text_bytes budget (54000 beyond it). New
change-record value tags: 19 pg_lsn, 20 xid8, 21 array, 22 range, 23
inet/cidr, 24 macaddr, 25 point, 26 box, 27 xml. Older records never use
them, so they replay unchanged. New SQLSTATEs: 42P18, 2202E, 22000, 2200N,
2200M and 2200L. The built-in pg_type view grows from 25 to 78 rows;
test_sql_catalog's workspace was raised to 128 rows to hold it.

PG.TYPE.ENUM_DOMAIN_COMPOSITE is not implemented. Its oracle expects the
database-local OIDs 18673/18682, which are artifacts of the native run's OID
counter. In addition, `sql.typeOid(DataType)` has no per-database type
identity. Multiranges, unnest, array element assignment, other geometric
types, macaddr8 and XPath functions also remain open.

## DDL, constraint and DML candidate (lane B11) - 4 November 2026

Branch `b11/ddl-constraints-dml` (started on 4ed58c9, rebased on 16788d4
with the types lane) closes ten smoke programs
test-first: PG.DDL.TRUNCATE, PG.CONSTRAINT.CHECK, PG.CONSTRAINT.UNIQUE,
PG.CONSTRAINT.COMPOSITE, PG.DDL.ALTER, PG.SEQUENCE.EXTENDED,
PG.DML.UPDATE_FROM, PG.DML.DELETE_USING, PG.DML.TUPLE_ASSIGN and
PG.DDL.SCHEMA. The unchanged driver moves from 12 passes/106 incomplete to
22/96 on 4ed58c9, and from 18/100 to 28/90 on 16788d4; it still exits 1
SqlConformanceIncomplete and no other program changed.
`contract-sql-ddl-core` (tests/test_sql_ddl_core.sig) covers values, exact
SQLSTATEs (23502, 23505, 23514, 42P16, 42710, 42P06, 3F000, 2BP01, 22023,
42702), atomicity, concurrent schedules (UNIQUE and key waits, table locks,
ALTER/ALTER SEQUENCE visibility) and replay of every committed record into a
replica that must answer like the primary. Only the ten oracle programs are
native-verified; every other expectation is pending native verification.

Every new effect is a change-record op: 11 truncate, 12 alter_table, 13
create_sequence_cached, 14 alter_sequence, 15 create_schema, 16
drop_schema (10 stays unassigned as the existing unknown-op probe), and
create_table definition format 2 (namespace and constraints), written only
when needed so version-1 records stay byte-identical. ALTER TABLE and ALTER
SEQUENCE copy into a free slot with the same OID and swap through the
versioned catalog; TRUNCATE marks rows in place with one write entry.
Limits: Config.table_constraints (8) and Config.schemas (4); UNIQUE scans
the version arena (no secondary index); ALTER needs a free table slot per
statement until commit. Evidence: `tests/sql_conformance/ddl_constraints_dml_evidence.json`.
No SQL family, production or native parity claim follows from these smokes.


## Qualified planner checkpoint - 2 November 2026

Plain derived-output demand and immutable error timing qualified and merged in
ZPM PR97 (main fe4479c) and RAMSQL PR51 (main c68e8f9). Database matrix41405262720
passed all five host/native-oracle jobs; Windows retained every check with an
independently reviewed45-minute job budget after two30-minute timeouts in the
final CLI checks. Core444 and parallel46 assertions/2400queries/eight threads
were independently reproduced. RAMSQL CI41367643673 passed all8 jobs and release
41367643674 passed25 active jobs plus one intentional duplicate skip.

The exact eight-target bundle is published as non-latest CI prerelease
ci-v0.3.0-beta.2-run.41367643674.1; all29 digests were verified. RAMSQL main,
qualified candidate and published source share tree e3a2624. Its immutable ZPM
pin ef6e3c0 is a merged ancestor; only the Windows CI budget file differs from
qualified ZPM main. Every runtime and test file is identical.

The broader ZPM graph still has four unchanged SABR/TLS/TTS failures, with324
successes and22skips. This is separate from the passing database/platform gates.
The original118-program inventory remains12smoke passes/89failures/17unexecuted,
with expected SqlConformanceIncomplete. No SQL family, production drop-in scope,
capacity limit or performance-superiority claim is closed by this slice.

## Aggregate-state demand investigation - 2 November 2026

A separate50-program native16.15 corpus reproduced25matches and25gaps on the
test-first baseline. The runtime candidate now passes all50 in ReleaseSafe.
These probes do not change the original118-program audit. Runtime aggregate-state
liveness is implemented in the candidate, but not yet qualified or merged.
Full CI caught a missing dependency for aggregates in unused named WINDOW
definitions. A native16 supplement adds three programs (53total), with a red
50pass/3gap checkpoint and a fixed aggregate-prefix dependency under qualification.
Duplicate groups, NULL/empty aggregates, row-dependent
errors, FILTER/DISTINCT, volatility and semantic errors now have frozen probes.
Native16.15/18.3 expectations each replay50/50 in oracle-calibration CI41407604728.
Physical-path tests now cover bounded streaming, typed/factorized fallbacks,
cancellation/work exhaustion, poisoned reuse and reader/private-write visibility.
Independent runtime review found no introduced blocking defect. Parameters and
full platform/product qualification remain open. See [the implementation scope](SQL_AGGREGATE_DEMAND.md)
and [historical test-first plan](SQL_AGGREGATE_DEMAND_PLAN.md). Existing right-hand
boolean absorbers still evaluate aggregates that PostgreSQL eliminates; that
separate parity gap is explicitly open. A separate
high-exponent numeric-literal capacity finding is retained rather than hidden by
the explicit float8 inputs used to isolate aggregate overflow.

## Historical planner candidate checkpoint - 2 November 2026

The concrete unused-derived TRUNC and empty-input SQRT examples have candidate
fixes in [SQL_PLANNER_DEMAND.md](SQL_PLANNER_DEMAND.md). Native PostgreSQL16.15
verifies94 execution cases plus4 Parse/Describe probes. The core contract adds
metadata/type checks,80 one-shot cancellation positions and existing depth bounds.
Required output bits and owned constant values are caller-backed, with no AST
substitution or hidden allocator. General grouping/window-state, scalar-subquery
output pruning, correlation and complete planner parity remain open. This is not
a SQL-family closure or a full-inventory compatibility percentage. Fresh hosted
qualification and final independent review are required before this candidate merges.

NET-02's shared-tokenizer slice qualified and merged in ZPM PR96 (main1440f9a)
and RAMSQL PR50 (main1c13ab7). Native16.15/18.3 each passed78 template cases;
all three ZPM database hosts, RAMSQL CI41339791061 and release41339791138 passed.
The exact eight-target bundle published automatically as a non-latest CI prerelease.

## Latest qualified checkpoint - 1 November 2026

The unchanged 118-program driver has **12 smoke passes, 89 failures and 17
unexecuted scopes/comparators**, and still exits1 SqlConformanceIncomplete.
JSON extraction/concatenation, LAG/LEAD, distribution ranking and named windows
have finite implementations and qualified main integrations. Frame value windows
also qualified their declared finite scope; their native boundary differences
remain open (see SQL_WINDOW_VALUES.md). Conditional DDL and quoted-name recovery qualified and merged in ZPM PR93 and
RAMSQL PR46. ZPM database matrix41259206264, RAMSQL CI41259423089 and release
qualification41259423088 passed. The broad legacy ZPM graph retains four
unrelated SABR/TLS/TTS failures (314 successes,22 skips).

Basic ABS/CEIL/FLOOR/TRUNC/SIGN functions qualified and merged in ZPM PR94
(main f4e3c61) and RAMSQL PR47 (main79d0fc0). ZPM database matrix41262543271,
RAMSQL CI41300988243 and release qualification41300988055 passed; the latter
has24 active successes and2 policy skips. The initial release Windows job timed
out at20 minutes; reviewed job budget30 preserves all checks. The broad legacy
ZPM graph retains4 unrelated failures,316 successes and22 skips.

SQRT qualified and merged in ZPM PR95 (main69f7555) and RAMSQL PR48
(main2756280). ZPM database matrix41310830772 passed all three host platforms;
RAMSQL CI41311411830 and release41311411851 passed. The initial PG18 durable
RC2 timing observation failed; the unchanged failed-job retry passed, with
original evidence retained and no relaxed waits. The automatic-publication
follow-up RAMSQL PR49 qualified on CI41315141760 and release41315141691,
then merged as0815419. Its exact bundle is published as a non-latest prerelease.
[SQL_SQUARE_ROOT.md](SQL_SQUARE_ROOT.md) records the scoped implementation. The mathematical family remains open,
including POWER/LN and the explicit planner/precision gaps.
The canonical core_smoke_results.ndjson now contains the recorded12/89/17
result. Its older8/93/17 consolidation rows are preserved separately;
[checkpoint_20261101.json](../tests/sql_conformance/checkpoint_20261101.json)
binds both files to the prior execution evidence. No new run is claimed by this
document reconciliation. These results do not close the SQL inventory.

The dated checkpoints below preserve historical qualification evidence.

## Historical checkpoint â€” 30 October 2026, after PR consolidation

The original feature map is
[tests/sql_conformance/README.md](../tests/sql_conformance/README.md), backed by
118 stable programs in `cases.json` and the 755-record upstream feature list.
It has now been rerun on consolidated main
`2c0ac40afa11177158b1eac5f8e7cb9bce1c72c7`, whose complete source tree matches
the qualified integration source `0f5af8d`. The original SQL/expected oracle
programs were unchanged.

**Historical result: 8 smoke passes, 93 failures, 17 unexecuted scopes/comparators.**
The executable intentionally returns SqlConformanceIncomplete. Preserve the
former 6/95/17 output as `core_smoke_results.stage4.ndjson`; the new output,
source hashes, tree identity and expected nonzero exit are recorded in
[consolidation_evidence.json](../tests/sql_conformance/consolidation_evidence.json).
These are targeted gap probes, not a PostgreSQL compatibility percentage.

| Inventory item | Reconciled state |
| --- | --- |
| Aggregate windows | The original smoke program now passes; default/prefix totals are implemented |
| ROLLUP/GROUPING | The original smoke program now passes; flat prefixes/empty grouping set are implemented |
| Ranking/offset windows | Probe advances from Syntax to UndefinedFunction: ranking works, LAG/LEAD do not |
| Named windows/frames | Combined named-window probe still fails; bounded ROWS/GROUPS, integral RANGE, exclusions and aggregate FILTER are independently implemented/tested |
| Formatting | Temporal to_char works; the combined probe still fails because to_date/to_number are missing |
| Earlier predicate slices | NULL-safe equality, scalar-subquery ANY/SOME/ALL, flat row predicates/list membership/BETWEEN, LIKE ESCAPE and GREATEST/LEAST retain their stated finite coverage |
| System/native dialect cases | 17 are unexecuted in this driver; separate server tests do not imply full SQL or native MySQL/T-SQL qualification |

The frame/FILTER contract replays 397 PostgreSQL 16.15 fixtures and executes
106,873 assertions, with caller-owned prefix/tree state, scalar fallback,
snapshot/private-write, poisoning, limits, cancellation and side-effect checks.
Scope and algorithm limitations are in [SQL_WINDOW_FRAMES.md](SQL_WINDOW_FRAMES.md).
DISTINCT windows are unsupported in PostgreSQL itself and are not an additional
PostgreSQL-parity feature to implement.

The consolidation merged ZPM PRs 77, 81 and 82â€“85 and RAMSQL PRs 30, 34 and 36.
It includes the newer parameter-boundary, DDL-replay, lock-upgrade and explicit
durable-create fixes plus the committed hardening audit. Seven inconclusive
performance experiments and the failed-advantage dbMeter workflow PR were closed
with branches/evidence preserved. All 17 original PRs are accounted for; see the
[consolidation decisions](PR_CONSOLIDATION_20261030.md).

Fresh qualification: ZPM's Linux/macOS/Windows database matrix
[41114412805](https://github.com/SB0LTD/zpm/actions/runs/41114412805) passes;
RAMSQL [CI 41114733707](https://github.com/SB0LTD/ramsql/actions/runs/41114733707)
and [release matrix 41114733789](https://github.com/SB0LTD/ramsql/actions/runs/41114733789)
pass all 32 active checks, including PG16/PG18 memory/durable+SCRAM, hosted exact
artifacts and native SB0X/SB0K. The broad legacy graph retains four unrelated
SABR/TLS/TTS failures, with 300 successes and 22 skips; it is not reported green.

### Temporal correctness follow-up

The SQLF-01 overflow paths and SQLF-05 infinite-date subtraction are now covered
by checked arithmetic/operator fixes and PostgreSQL boundary regressions; see
[SQL_TEMPORAL_BOUNDARIES.md](SQL_TEMPORAL_BOUNDARIES.md). This does not change the
118-program feature inventory or close interval syntax, JSONB or wider temporal
feature gaps. The FV-12 formal proof remains open.

### Snapshot and sequence safety follow-up â€” 31 October 2026

STO-02 and STO-04 now have reproduced regressions and implementation fixes:
running/COPY snapshots participate in reclamation, and a consumer commit
persists a live owner's pending sequence watermark. See
[SQL_SNAPSHOT_SEQUENCE_SAFETY.md](SQL_SNAPSHOT_SEQUENCE_SAFETY.md) for exact scope.
This is safety work and does not close additional SQL feature-map programs.
STO-05, NET-02 and the listed SQL feature gaps remain open.

### What is still missing

1. **Correctness before expansion.** General filter/error placement and planner
   constant folding remain unqualified. Retain the LIKE JOIN/WHERE mismatch and
   native PG16/PG18 projection-timing disagreement. The newer hardening audit's
   SQLF interval parsing, JSONB concatenation and ambiguous-binding cases remain
   open. The temporal follow-up above changes temporal/value/binder source after
   the consolidation baseline; it does not close the remaining feature probes.
2. **Common schema and types.** VARCHAR/CHAR, UUID/BYTEA, TIME/TIMETZ, arrays and
   general records; SERIAL, ALTER/TRUNCATE, views/schemas,
   secondary indexes and table/composite/UNIQUE/CHECK/FK/deferred constraints
   still block ordinary application schemas. Virtual generation, inheritance
   and partitioning remain beyond the qualified stored-generation slice.
3. **Ordinary functions/operators.** String/math/date/regex/discovery families,
   to_date/to_number, numeric/interval/localized/ISO/timezone formatting,
   remaining JSON/JSONB/SQL-JSON operations and additional aggregates/overloads.
4. **Query composition.** Remaining window forms beyond the qualified named,
   offset, ranking and frame-value slices; nonintegral or
   temporal RANGE offsets; volatile moving inputs; CUBE/general GROUPING SETS
   and composite ROLLUP; LATERAL/NATURAL/parenthesized joins, table functions,
   modifying/materialized CTE forms, SEARCH/CYCLE, VALUES/TABLE, TABLESAMPLE,
   expression LIMIT/OFFSET and FETCH WITH TIES. Row subquery/ANY/ALL, nested
   records, array predicates and OVERLAPS also remain open.
5. **Mutation and systems.** UPDATE FROM, DELETE USING, tuple assignment, MERGE,
   non-PK arbiters, broader sequence lifecycle; remaining isolation/transaction
   characteristics/locks, cursors, SQL PREPARE, settings/notifications, roles/RLS,
   routines/triggers/rules, catalogs, COPY options, administrative/integration SQL
   and independently qualified native MySQL/T-SQL behavior. READ COMMITTED,
   savepoint, wire-prepare and COPY subsets already have separate passing tests;
   they must not be relabeled wholly absent by a core-only utility failure.
6. **Scale and coverage.** Elastic schema/value storage, compact typed base/MVCC
   data and intra-query scheduling are still needed for the requested 100M-row
   workloads. Original dbMeter full/subset correctness is separately 7/7, but
   run 41024725859 fails its overall advantage gate, including stock 200-byte
   text, nine-column and 20-additional-table probes. No universal performance or
   production-readiness claim follows. The 755 upstream records still need
   reviewed applicability and mappings; these 118 programs do not cover every
   PostgreSQL feature or overload.

The per-ID table in the inventory retains every failure/unexecuted entry.
The newer [RAMSQL feature/divergence audit](https://github.com/SB0LTD/ramsql/blob/main/docs/compatibility/FEATURE_GAPS.md)
and [hardening plan](https://github.com/SB0LTD/ramsql/blob/main/PLAN.md) add
application priorities, safety findings and layer ownership. System findings
NET-02 and STO-05 remain open; STO-02/04 have qualified snapshot/sequence fixes.
The historical lists below must be read with these dated updates.

## Historical implementation checkpoints

2026-10-29. Branch `feat/sql-conformance-tdd`, isolated from concurrent RAMSQL
performance work. Baseline: ZPM `53655a9a89a3ddff6f2f5829388b09a10c3d9c93`.

## Main integration

The SQL work was integrated with upstream main `41d8dac` and the useful changes
from legacy master `42deef7`, preserving both histories. The only master merge
conflict was build registration; SQL/performance and Solana/game registrations
are all retained. The resulting native build passes 32 SQL, five Solana and one
game contract executables, plus nine Python harness tests. Source hashes and
the full Windows ReleaseSafe build log are recorded in
[main integration provenance](research/main-integration-20261029/provenance.json).
Historical milestone evidence below describes its original commits; it must not
be mistaken for the current merged source fingerprint. The broad conformance
audit remains incomplete, and host tests do not qualify on-chain or Android
device deployment.

## Implemented in this batch

### Follow-up: stored generated-column restrictions (2026-10-30)

Stored generation now rejects active mutable functions and context-sensitive
casts/operators with InvalidObjectDefinition (SQLSTATE 42P17). Self-references
and references to other generated columns are rejected even inside discarded
branches. Subqueries are rejected with 0A000; aggregate binding retains 42803.
Built-in immutability/strictness metadata is separate from physical retry safety.
Ordinary defaults retain their permitted volatile behavior.

A scoped planning pass reduces supported CASE, COALESCE, NULLIF, strict NULL
and Boolean-annihilator forms before checking immutability. Functions removed by
these reductions are never executed. Replacements preserve coercion boundaries,
including int4 overflow before widening to int8. Unreachable pool nodes are
excluded from deferred validation; reachable stored operands keep their source
owner. Constants use existing AST slots, with no heap allocation or node-size
increase. No claim of complete PostgreSQL expression-planner equivalence follows.

The first contract failed because an active nextval-generated column was
accepted. The completed suite passes 132 assertions in Windows ReleaseSafe and
Debug, including no sequence/clock effects during planning, hidden mutable calls,
generated dependencies, casts, arithmetic, rollback, replay and interruption
after candidate CREATE metadata exists. Native PostgreSQL 18.3 passes 52 probes.
Sixteen Python tests validate harness/evidence identity. The protocol mapping
contract explicitly checks 42P17. See
[generated oracle](../tests/sql_conformance/generated_oracle.json) and
[contract](../tests/test_sql_generated_restrictions.sig).

Virtual generation, inheritance/partitioning, system-column rules, additional
planner reductions and complete coercion/overload coverage remain unqualified.
These finite results do not close the entire generated-column feature family.

### Follow-up: stored expression source ownership

Deferred validation now resolves literal spans against the owning stored
column expression, instead of the surrounding CREATE/INSERT/UPDATE/COPY SQL.
Strict NULL comparison nodes reuse their existing integer metadata slot for
an owner index; no source pointer is retained and the AST node size is unchanged.
DDL defaults are type-checked without prematurely evaluating discarded
constants. Needed defaults are validated when binding the consuming statement;
defaults overridden by supplied values or unchanged UPDATE columns are not bound.
The masks cover VALUES rows, INSERT SELECT, conflict updates and COPY mapping.

Generated expressions are bound against caller-owned candidate table metadata
before CREATE publishes. Detected binding and discarded-constant errors abort it;
the table is absent afterward and the name can be reused. This does not qualify
every generated-column restriction, such as volatility or generated dependencies.

The new test first failed with InvalidTextRepresentation on a valid numeric
default. It now passes 75 assertions in Windows ReleaseSafe and Debug; 30 native
PostgreSQL 18.3 probes confirm default/generated error phases, source independence,
unused defaults, updates, conflict handling and rollback. Sig additionally checks
COPY components, cancellation/work exhaustion and schema replay after overwriting
the original record buffer. Fifteen Python tests verify harness/evidence identity.
See [source oracle](../tests/sql_conformance/sources_oracle.json) and
[contract](../tests/test_sql_expression_sources.sig).

This closes the stored-source audit item identified in the ESCAPE batch.
General planner error-order equivalence and complete generated-column constraints
remain unqualified. Storage remains caller-owned and existing AST budgets apply.
Performance remains to be measured independently of these correctness tests.

### Follow-up: LIKE / ILIKE ESCAPE

LIKE/ILIKE and their negated forms now accept ESCAPE expressions: empty disables
escaping, otherwise one UTF-8 character is required. Custom escapes include
multibyte characters and wildcard characters themselves. Input, pattern and
escape are evaluated in order; NULL pattern/escape propagation follows the
strict pattern-conversion operation independently of the outer match. Invalid
escape strings use the existing SQLSTATE 22025. Trailing pattern escapes are
reported only when the matching path reaches them, correcting the old test
that expected an error after the input had already ended.

The matcher scans the original pattern with constant scratch, avoiding a
rewritten-pattern buffer and its expansion/capacity costs. UTF-8 underscores
consume one character. ASCII ILIKE folding retains the existing scope; Unicode
case folding and locale/nondeterministic collations remain unqualified. Worst
case rescanning is O(text length Ã— pattern length); matcher and wildcard-run
loops now honor work/cancellation controls. An eight-byte pattern at an
eight-byte text budget succeeds without a larger temporary pattern buffer.

The new contract first failed with Syntax. The completed suite passes 16,348
assertions in Windows ReleaseSafe and Debug. PostgreSQL 18.3 passes 8,120 matrix
cases plus 44 targeted probes, with an independent code-point dynamic-program
reference. Sig additionally checks schema replay, exact work limits and
mid-match cancellation. Fourteen Python tests check harness/evidence identity.
See [oracle](../tests/sql_conformance/like_oracle.json) and
[contract](../tests/test_sql_like_escape.sig).

The ESCAPE-era broad audit had six smoke passes, 95 failures and 17 unexecuted
scopes/comparators. The former four-pass output is preserved as
`core_smoke_results.stage3.ndjson`. These are smoke counts, not a compatibility
percentage or a claim that whole feature families are closed.

**Open planner gap:** with the test fixture's invalid escape on row 8,
`SELECT COUNT(*) FROM lt x JOIN lt y ON x.v LIKE y.p ESCAPE y.e WHERE y.id=1`
returns 1 in PostgreSQL but raises InvalidEscapeSequence in the core because ON
is evaluated before the filtering WHERE clause. The passing JOIN contract uses
a prefiltered relation and does not count that query as compatible. General
filter/error ordering and planner constant-fold error timing remain unqualified.
Stored-expression source ownership then needed dedicated default/generated
audits; the later source-ownership and generation-restriction follow-ups above
address those concrete cases. General planner timing remains open.

### Follow-up: scalar and row BETWEEN variants

Flat row constructors now support BETWEEN / NOT BETWEEN, with optional
ASYMMETRIC or SYMMETRIC. Complex or mixed-domain scalar ranges use the same
lowering. Each comparison resolves its own operand types and owns the required
expression copies, matching PostgreSQL's repeated volatile evaluation. This
also fixes scalar mixed-REAL precision loss from coercing all three operands
into one result type. Simple typed scalar ranges retain their compact scan
shape, including the existing DATE column/literal path.

The lowering uses existing comparison and AND/OR nodes: ordinary ranges need
two comparisons; symmetric ranges need four. All AST storage comes from the
statement pool. Row field comparisons retain lexicographic NULL and
short-circuit behavior. Bare NULL record bounds reuse strict NULL comparison
metadata, including dependency validation and discarded-constant checks. No
record payload or heap allocation is introduced. Deparsing handles the lowered
Boolean forms and compact ranges for default/generated-expression replay.

The new contract first failed with UnsupportedStatement. It passes 17,939
assertions in Windows ReleaseSafe and Debug. The PostgreSQL 18.3 oracle passes
8,910 finite matrix cases plus 62 targeted probes for types, precision,
volatile evaluation, NULL bounds, correlation, grouping, joins, DML and errors.
Sig additionally checks replay, execution controls and AST exhaustion. Thirteen
Python tests verify harness and oracle identity. See
[range oracle](../tests/sql_conformance/between_oracle.json) and
[contract](../tests/test_sql_between.sig).

This qualifies scalar and flat constructor range predicates. General record
payloads and nested records remain unqualified. AST expansion consumes caller
capacity and reports StatementTooComplex on exhaustion; these correctness
checks do not establish performance superiority. The lowering follows
[PostgreSQL comparison semantics](https://www.postgresql.org/docs/18/functions-comparison.html).

### Follow-up: bare NULL candidates in row lists

`ROW(a,b) IN (NULL,...)` and NOT IN now treat a bare NULL candidate as
unknown without constructing a record payload or evaluating that candidate's
left operand. Other candidates retain their normal comparison/evaluation rules.
This also covers empty constructors compared only with NULL.

The retained AST records name/grouping dependencies. Grouping validation checks
them without registering eliminated aggregates, so discarded aggregates do not
run or overflow. A flagged post-binding pass validates immutable constant
subexpressions, respecting CASE/COALESCE selection and avoiding sequence/clock
evaluation. Statements without NULL row candidates skip that pass. Binding and
grouping errors take precedence over constant-evaluation errors.

The new test first failed with UnsupportedStatement. The independent PostgreSQL
18.3 oracle passes 43 probes; the Sig contract passes 98 assertions in Windows
ReleaseSafe and Debug, including replay, cancellation, errors, grouping,
volatile calls and eliminated aggregates. Twelve Python tests verify the
harness/evidence. The earlier constructor-list contract now accepts its former
bare-NULL rejection case; its refreshed native evidence has 2,916 matrix queries
and 41 additional probes. Earlier assertion counts below are historical.

See [row NULL oracle](../tests/sql_conformance/row_null_oracle.json) and
[contract](../tests/test_sql_row_null_candidates.sig). This closes bare NULL
candidates; general record payloads, nested records and row subquery/ANY/ALL
forms remain unqualified. The constant pass is scoped to discarded row operands,
not a claim of complete PostgreSQL optimizer equivalence.

### Follow-up: flat row-constructor membership

`ROW(a,b) IN (ROW(x,y),...)` and tuple shorthand now bind independent
field-pair equality operators per candidate. A flat predicate list folds their
three-valued results and short-circuits on a match; NOT IN negates that result.
Each candidate owns its left expression, matching PostgreSQL's repeated
evaluation of volatile operands. Strict equality against a literal NULL omits
the other operand's evaluation, while runtime NULLs retain normal evaluation.

The implementation reuses the statement AST pool and existing row comparator;
it adds no record payload or heap allocation. Binding consumes O(candidates Ã—
fields) AST storage, with ordinary StatementTooComplex errors on exhaustion.
The flat list avoids an execution-depth increase per candidate: 64 candidates
pass with an expression-depth budget of five and sufficient AST storage.
Schema deparsing uses equivalent OR comparisons, subject to the existing
schema-expression size and depth budgets.

The contract first failed with UnsupportedStatement. The completed suite passes
5,928 assertions in Windows ReleaseSafe and Debug. The independent PostgreSQL
18.3 oracle passes 2,916 finite matrix cases plus 40 targeted probes covering
types, volatile calls, NULLs, grouping, joins, correlation, mutations and errors.
Schema replay, cancellation, work limits and AST exhaustion are checked in Sig.
See [membership oracle](../tests/sql_conformance/membership_oracle.json) and
[the contract](../tests/test_sql_row_membership.sig). Eleven Python tests check
the oracle/harness identity and semantic comparison machinery.

This qualifies flat constructor lists. General record values (including bare
NULL record candidates), nested records, row subquery membership and row
ANY/ALL remain unqualified and are not counted as passing compatibility cases.
PostgreSQL's [IN lowering](https://doxygen.postgresql.org/parse__expr_8c.html)
informs the repeated-left-expression design; performance superiority is not
claimed by these correctness tests.

### Follow-up: NULLIF cross-type results

`NULLIF(real, double precision)`, mixed date/timestamp comparisons, and
name/text comparisons now retain the selected equality operator's original
first-operand type and value. Numeric combinations that require promotion keep
their promoted result type. The comparison-only cast uses caller storage and
evaluates each operand once, including volatile sequence calls and aggregate
inputs. No AST child is duplicated, and evaluation checkpoints are preserved.

The new contract first failed with OID 701 instead of PostgreSQL's 700. After
the fix, 24 PostgreSQL 18.3 oracle cases and 93 assertions pass in both Windows
ReleaseSafe and ReleaseFast. Coverage includes payload tags, NULL metadata,
sequences, column and aggregate inputs, and error/result preservation. See
[the oracle](../tests/sql_conformance/nullif_oracle.json) and
[the executable contract](../tests/test_sql_nullif_types.sig).
This closes a result-type bug; it does not qualify all SQL functionality.

### Original conformance batch

- Scalar `IS DISTINCT FROM` and `IS NOT DISTINCT FROM`: grammar, common comparison
  binding, non-null Boolean evaluation and expression deparsing. The evaluator
  borrows stable column operands and evaluates computed operands once. Existing
  unsupported fast paths conservatively fall back to generic execution.
- `GREATEST` and `LEAST`: special SQL grammar forms, common argument typing,
  PostgreSQL NULL exclusion, ordering over supported comparable scalar types,
  eager argument evaluation and schema-expression round trips. Quoted ordinary
  function names do not acquire these special semantics.
- Neither feature adds heap allocation, platform dependencies or a higher-layer
  RAMSQL dependency to the SQL core. Existing caller storage and work/cancellation
  contracts remain in force.

## Evidence

Both contracts failed before implementation: `Syntax` for null-safe equality and
`UndefinedFunction` for `GREATEST`. The recorded red outputs, exact source hashes,
toolchain and regression outputs are in
[evidence.json](../tests/sql_conformance/evidence.json). This is the historical
first-batch record at `a7c4695`, not evidence for later changed source.

The null-safe comparison suite passes 917 assertions in Windows ReleaseSafe and
Debug, including three-by-three typed NULL/value truth tables for 15 orderable
scalar families. Other cases cover mixed types, NaNs, aggregates and right-side
subqueries, joins, volatile sequences, errors, default/generated-expression replay,
work limits and cancellation. The min/max suite passes 49 assertions, covering
NULLs, common types, ordering, side effects, errors and schema replay. Its 23
positive/negative SQL examples were also checked on native PostgreSQL 18.3.

Existing expression, type, query, catalog, change-log, compact-scan and DML suites
pass on the changed SQL core. Harness tests verify wire fragmentation, NULL versus
empty text, Unicode, duplicate-preserving bag comparison, type/typmod metadata,
error rejection, and versioned manifest/evidence consistency.

This is Windows validation, not all-platform qualification. Prepared-wire behavior,
concurrent schedules and crash durability require integration-level closure.

## Second batch: quantified scalar subqueries

`ANY`, `SOME` and `ALL` now support the six ordinary scalar comparison operators
over one-column subqueries, including correlated queries, CTEs, set-operation
results and aggregate operands. IN and quantified forms share binding and the
same evaluator. `ALL(op)` is normalized to `NOT ANY(opposite(op))`, preserving
three-valued logic without enlarging expression nodes. Ordinary non-associative
comparisons and valid post-sublink casts/operators have native-oracle tests.
New ANY/SOME keyword reservation preserves the frozen alpha identifier behavior.

The focused suite passes 3,582 assertions in ReleaseSafe and Debug on Windows.
Native PostgreSQL 18.3 passes all 1,152 generated NULL/empty/subset/operator cases
and 42 additional positive/negative SQL probes. Both implementations produce
matrix digest `7886b30b421deb63`; the digest identifies the finite test matrix,
not a proof for arbitrary SQL. Native evidence is
[quantified_oracle.json](../tests/sql_conformance/quantified_oracle.json).
All 26 default SQL contract executables pass in ReleaseSafe: 440,666 assertions.
The complete outputs, source hashes, red-before-green failures and Debug result
are in [quantified_evidence.json](../tests/sql_conformance/quantified_evidence.json).
Validation paused while another shared-host benchmark ran, then resumed the
unchecked contracts after that campaign completed. These are correctness results,
not throughput measurements.
Sig-only tests additionally check cache reset across statements, READ COMMITTED
and own-write/abort visibility, frozen replay names, work/cancellation errors,
workspace exhaustion and unchanged results after failures.

The tests found and corrected two shared issues: JSON equality was incorrectly
accepted by IN subqueries, and mixed REAL/exact comparisons rounded exact operands
to REAL instead of selecting the float8 comparison domain. Common-result typing
for GREATEST/CASE remains distinct from operator comparison typing. The default
expression-contract database footprint remains 315,168 bytes after normalization.

This is partial SELECT-context quantified-comparison support. DML contexts remain
unqualified. Array/row forms, LIKE/ILIKE and
custom operators remain open. The executor still materializes subqueries in
bounded workspace; it does not yet have constant-space streamed reducers for
large subquery results. Server wire preparation, crash/replay integration and
all-platform qualification remain separate work.

The semantic reference is PostgreSQL 18's
[subquery expressions](https://www.postgresql.org/docs/18/functions-subquery.html);
[row and array comparisons](https://www.postgresql.org/docs/18/functions-comparisons.html)
are separately specified and must not be inferred from these scalar-subquery tests.

## Third batch: flat row-constructor predicates

Explicit `ROW(a,b)` and implicit `(a,b)` constructors now support `= <> != < <= >
>= IS DISTINCT FROM IS NOT DISTINCT FROM` against another flat constructor.
Constructor `IS NULL` and `IS NOT NULL` tests follow their separate all-fields
rules; neither is implemented as the complement of the other. Ordering stops at
the first unequal or NULL pair, while equality can continue past NULLs to find a
later mismatch. Empty constructors follow the native distinction: ordinary
comparison is unsupported, distinctness and NULL tests have defined Boolean results.

Binding builds a list of typed field pairs in caller-owned statement storage.
Execution borrows stable column operands and uses fixed Cell scratch rather than
constructing a heap record or copying every field into a temporary tuple. AST
cloning, grouping rewrites, dependency walks, safe early filters and expression
deparsing visit every field. Defaults/generated expressions survive kind-3 schema
record replay without changing the log format.

All 27 default SQL contract executables pass: 449,096 assertions. The focused row
suite passes 8,430 assertions in ReleaseSafe and Debug. Native PostgreSQL 18.3
passes the independent 4,160-case matrix plus 49 additional SQL probes, covering
NULLs, order, types, sequence effects, correlation, grouping, DML and errors.
Both implementations identify the matrix as `c35321a7fe106b6f`. Additional Sig
contracts check schema replay, cancellation, exhausted AST grants and untouched
results after failures. A 16-field predicate works with an eight-column result
configuration; the explicit AST-budget test rejects excess work without truncation.

The row-comparison checkpoint proof is [row_evidence.json](../tests/sql_conformance/row_evidence.json),
with [row_oracle.json](../tests/sql_conformance/row_oracle.json). The previous
quantified record is historical at `b2d8474` and retains its archived smoke run.
These are Windows correctness results, not database throughput measurements.

This does not provide general record values. Projection/storage of records,
nested records, field selection, whole-row/table-star expansion, row membership,
quantified row comparisons and row BETWEEN remain open. Those scopes must not
be inferred from a passing constructor-predicate test. Prepared-wire and other
platform qualification also remain incomplete. Native semantics are specified in
[PostgreSQL row comparisons](https://www.postgresql.org/docs/18/functions-comparisons.html).

## The broad audit remains red

The [inventory](../tests/sql_conformance/README.md) contains 118 stable smoke
programs. Native PostgreSQL 18.3 accepted all 102 transaction-harness programs;
16 require additional execution scopes. Expected results are checked into
`postgres18_oracle.json` with a manifest SHA-256, and generate an allocator-free
Sig core test executable.

Current core results: **8 smoke passes, 93 failures, 17 unexecuted scopes or
comparators**. A smoke pass does not close a full feature family. A core utility
rejection also does not establish what the server integration implements. The
suite intentionally exits with an error until the declared scope is qualified.

The separate PostgreSQL upstream inventory contains 755 standard feature records.
Their applicability/mapping is still unreviewed. Many routines, overloads,
administrative features and dialect-specific behaviors need additional contracts;
118 probes are not an exhaustive compatibility test suite.

## Next batches

1. Close known wrong-result/crash and planner-order cases with failing native
   differential regressions first; preserve the scoped successes already proved.
2. Prioritize schema/type/constraint and ordinary-function blockers from the
   application audit, then complete the remaining relational/window/grouping and
   row/array predicate forms listed in the current checkpoint. Record payload
   ownership must be defined before exposing general record results. Streamed
   subquery reducers need independent state/result and workspace contracts.
3. Complete schema dependencies and DML, including WAL failure/replay and all
   newly exposed constraint/concurrency interactions.
4. Multi-session transaction, locking, security, routine, COPY, catalog and native
   dialect harnesses. Adjudicate every applicable upstream feature before a full
   compatibility claim.
5. Apply the [costed execution design](SQL_EXECUTION_REDESIGN.md) through measured,
   separately tested physical implementations. Typed base blocks, MVCC deltas,
   shared task scheduling and adaptive operators remain proposals until validated.

No release or performance-superiority claim follows from this checkpoint. The
next release decision needs the declared SQL scope, integration/system evidence,
and reproducible workload results in addition to these core regressions.

### JSON inventory candidate — 31 October 2026

The next slice implements plain JSON extraction and JSONB concatenation and
changes the canonicalizer/work-control paths. Local re-execution of the unchanged
118 programs gives **9 smoke passes / 92 failures / 17 unexecuted**, with the
required SqlConformanceIncomplete failure. The consolidated 8/93/17 baseline above
remains historical qualification evidence. PG.JSONB.MODIFY still fails because
jsonb_set is missing; JSON constructors, aggregates, paths and table functions
remain open. See [SQL_JSON_OPERATORS.md](SQL_JSON_OPERATORS.md) for exact scope,
regressions and capacity limits. Cross-platform/wire qualification is pending.

### Offset-window inventory candidate —31 October2026

LAG/LEAD implement typed offsets/defaults, lazy selected-row evaluation and
bounded root-query prefix demand. Native-reference and independent adversarial
checks are documented in [SQL_WINDOW_OFFSETS.md](SQL_WINDOW_OFFSETS.md). The
unchanged inventory now gives **10 smoke passes /91 failures /17 unexecuted**
locally and retains SqlConformanceIncomplete. PG.QUERY.WINDOW advances; named
windows and the wider family remain incomplete. Non-total/nonrepeatable nested
or uncertain demand combinations reject explicitly; no complete SQL claim.
Hosted qualification is pending.

### Distribution/ranking candidate —31 October2026

percent_rank/cume_dist/ntile add native-backed coverage within the existing
window family. The118-program smoke counts remain10/91/17: do not count each
new function as a closed feature family or a compatibility percentage. See
[SQL_WINDOW_RANKING.md](SQL_WINDOW_RANKING.md) for scope, native quirks, remaining
demand restrictions and independent tests. Hosted/wire qualification pending.

### Named-window candidate, 31 October 2026

WINDOW definitions and scoped inheritance advance PG.QUERY.WINDOW_FRAMES. The
unchanged118-program inventory now gives **11 smoke passes /90 failures /
17 unexecuted**, with mandatory SqlConformanceIncomplete. See
[SQL_NAMED_WINDOWS.md](SQL_NAMED_WINDOWS.md) for native-backed scope, volatile
evaluation fixes, explicit unsupported combinations and capacity/control checks.
Five Linux ReleaseSafe suites pass: named1832, frames108118, offsets2023,
ranking3053 and windows9035. Independent review reproduced all five,27 native
fixtures and extra scalar-key/sequence-interleaving probes. Cross-platform,
wire and PG18 qualification remain separate pending gates. Complete SQL,
window-family and performance-superiority claims remain unsupported.

### Frame value-window candidate - 31 October 2026

first_value/last_value/nth_value now have scoped implementation and78 native
reference programs,600 independent interval-membership property queries,
work/cancel/error/reuse and lazy side-effect checks. Linux ReleaseSafe passes:
value6179, named1832, frames108118, offsets2023, ranking3053, windows9035;
PostgreSQL protocol17325. The unchanged118 inventory remains11/90/17 and
intentionally exits1 SqlConformanceIncomplete. The separate evidence manifest
pins current source/output hashes; historical manifests describe older slices.

Native parity remains incomplete:12 extra EXCLUDE TIES boundary programs retain
four PostgreSQL16 value differences against independently observed array_agg
frame membership. A separate native executor XX000/mark-state discrepancy is
also documented. These differences are not passing compatibility evidence;
PG18 version characterization, hosted/wire qualification and broader SQL closure
remain pending. See the value-window scope document and boundary fixture.

### Conditional DDL candidate - 1 November 2026

PG.DDL.IF_EXISTS now passes the unchanged smoke program: **12 passes /89 failures /
17 unexecuted**, with mandatory SqlConformanceIncomplete. CREATE/DROP TABLE and
SEQUENCE conditional clauses preserve existing state and skip empty durability
work while retaining carried sequence persistence. Adversarial tests corrected
IF identifiers, skipped semantic validation, repeated sequence options and stale
DROP SEQUENCE retry snapshots. Core207 assertions and seven existing suites pass
in Linux ReleaseSafe and were independently rerun.49 frozen native programs match.
See SQL_CONDITIONAL_DDL.md and conditional_ddl_evidence.json for scope/provenance.
NoticeResponse, full READ ONLY semantics, wider DDL variants, hosted/wire/PG18
qualification and the full SQL inventory remain open. No throughput claim follows.


### Conditional DDL durability correction - 1 November 2026

The first candidate's hosted durable run exposed unreplayable quoted schema
names. The corrected decoder preserves bounded non-NUL identifier bytes; quoted
identifier NULs are rejected before publication. Core220 assertions and the
seven existing regression suites pass in Linux ReleaseSafe. The broad118 driver
still gives12/89/17 and exits1. Updated evidence includes lexer/change-log hashes.
The preserved failing WAL and recovery gate are documented in SQL_CONDITIONAL_DDL.md.
Fresh hosted and full durable-wire recovery remain pending; no compatibility or
production-completeness claim follows from the earlier49 live case successes.
