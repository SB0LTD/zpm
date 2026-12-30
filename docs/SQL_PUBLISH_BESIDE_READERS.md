# Publication beside readers

A server may run detached reads (`Database.ReadContext`) while a writer runs
its statement. What the writer does that a reader could see half done first
needs the readers it could disturb to be out (`src/core/sql/exclusive.sig`).
This says which readers those are, why the others may stay, and what the
order of stores has to be on x86-64 and AArch64.

## What publication changes

| structure | how it changes | a reader of the table meanwhile | a reader of other tables |
|---|---|---|---|
| version stamps (`publishCreation`, `publishDeletion`) | one word each; the csn moves after all of them | could follow (snapshot older than the new csn) | never loads them |
| scan projection: values, non-NULL bits, live flags, dictionaries | overwritten in place, one version only | reads the new value for the old snapshot | never loads it |
| column codecs (width, base), presence filters, zone hulls | widened in place; a narrow column is re-encoded in place | decodes with the wrong base | never loads them |
| table summary, rollups | several words changed together | totals of half a commit | never loads them |
| fact summaries, dictionaries | in place, under the entry's own try-lock | entry pinned: the writer leaves it stale | the same lock: safe |
| ordered indexes | nodes split and shift in place | lost or doubled entries | never loads them |
| hash indexes | an insert is one store; deletes at reclamation | misses entries behind a moved one | never loads them |
| row slots, version slots, free lists | reused at reclamation | another row under its feet | never loads them |
| table bank (growth) | the table moves to another block | old addresses | never loads it |
| value heap: a new value | written, then named by a version | cannot see the version | cannot see the version |
| value heap: collection | sweeps values of every table | value reused | **value reused** |
| catalog, definitions, settings, sequence creation, large objects | several words, any table | **half a definition** | **half a definition** |
| `csn` | one 64-bit store | old or new, both right | old or new, both right |

The single-version structures are why RamSQL's scans are fast: a reader folds
the column itself, with no version check per row. Keeping an old copy for
readers that are in, or a check that sends them to the versions, would charge
every block of every scan. So a commit still waits for the readers **of the
tables it changed**, and for no others.

## Scopes

- A `Scope` is a set of tables, one bit per table slot modulo 63, and the bit
  `unstated`. Two tables may share a bit: then a writer waits when it need not.
- A read says what it reads once it has run for long (`ReadContext.readScope`,
  asked by the server at the first clocked poll, 10 ms). Before that it counts
  as a reader of everything, and it is short. A short read therefore does
  exactly the slot store and the snapshot load it did before. A long one adds
  two stores in its lifetime.
- `readScope` names the tables of every bound plan. It returns null, and the
  read stays a reader of everything, for plans that read more than named
  tables: views and catalog relations, sequences, set-returning functions
  outside a list of plain ones, data-modifying plans, retained key plans.
  **A new kind of plan source must be handled there.**
- A declaration never widens. A detached request has one text and one
  snapshot; binding it again gives the same tables because only DDL changes
  that, and DDL waits for every reader.
- `exclusive.enter(scope)` opens a writer's section of some tables;
  `exclusive.require()` is every reader. Code that is not proven to touch rows
  of known tables only uses `require`.

| step | readers out |
|---|---|
| publishing, or undoing, inserts, updates and deletes | of the tables written |
| ordered-index insert, version and row reclamation, bank growth | of the table |
| `nextval`, `setval` | those that have not stated their tables |
| DDL, TRUNCATE, ALTER, catalog objects, large objects, structural commits | all |
| value-heap collection, compaction, checkpoints, freeing dropped tables | all |

Freeing dropped tables is skipped when a reader is in; a later commit does it.

Reclamation needs no epochs: the slots of a table are reused only while no
reader of that table is in, and snapshots that outlive a statement are
registered (`snapshotPoints`). A reader that stays in cannot reach a slot of
a table it does not read.

So a long read of one table does not fill another. An UPDATE takes no row
slot, and its commit frees the versions it replaced (64 at most; a bulk
update's others are freed when the table next runs short). A single-row
workload holds one version per row and one per update not published yet. A
registered snapshot keeps the one version of each row it can see, however
many commits follow.

## Staged commits

With group commit a record is flushed first and published afterwards.
`Store.publishStagedReady(durable)` publishes every staged commit whose record
is durable and whose readers are out, in log order, and leaves the others.

- Nothing is visible before it is flushed: an entry whose sequence is above
  `durable` is never published.
- A commit may become visible before one that is earlier in the log. Both are
  staged at the same moment, so each still holds its row and table locks and
  neither saw the other's rows. Either order is a valid serialization, and
  replay in log order reaches the same rows.
- After a failed flush no staged commit is published: all are undone and
  storage stays failed, as before.
- A crash between the two loses nothing: both records are in the log.

## Memory order

Notation: R is a reader's thread, W the writer's.

**Entry.** R stores its slot (odd ticket), then loads `writers`. W adds to
`writers`, then loads every slot. This is store buffering: with acquire and
release alone both could miss each other. All four are sequentially
consistent. On x86-64 the store is an `xchg` (or `mov` and `mfence`) and the
load a plain `mov`; TSO reorders only a store with a later load, and the
locked instruction forbids that. On AArch64 they are `stlr` and `ldar`, which
are not reordered with each other. So either R sees the writer and leaves, or
W sees R's slot. This is the handshake the gate always had.

**Statement of tables.** R stores `reads` (relaxed), then `declared = ticket`
(sequentially consistent, so also release). W loads the slot's ticket, then
`declared` (acquire), then `reads`. If W sees the ticket in `declared`, it
sees the `reads` stored before it. Tickets are 64-bit and never repeat, so a
statement of an earlier read in the slot names an earlier ticket and counts
as none. If W read `reads` while a later read of the slot was overwriting it,
that read entered after W shut the gate, which cannot happen: W is announced
for as long as it relies on the answer. After `declared`, R loads `writers`
and wakes a waiting writer; the same store-buffering argument shows that W
sees the statement or R sees W.

**Exit.** R's last loads of table data come before the slot store (release);
W's load of the even ticket (acquire) comes before W's first store to the
table. So no store of W is seen by R's scan, also on AArch64, where the plain
loads of a scan may otherwise be delayed past a plain store.

**Next reader.** W's stores come before `writers` is decremented
(sequentially consistent, so release). A reader that then loads zero from
`writers` sees all of them. Its scan needs no barrier of its own.

**Readers that stay in.** They share exactly these words with W: `csn`, the
gate, summary-entry locks, and version words of tables they do not read
(never loaded). `csn` is stored once, with release, after every stamp, while
the gate is shut. A reader takes its snapshot with a plain aligned load after
it entered. It has not stated its tables yet, so no writer can be storing
`csn` then, and the entry above orders the load after the last writer's
stores. A reader that stays in has its snapshot already.

**Shared words.** Two tables never share a word of any of the structures
above: each is a whole number of 64-bit words of the table's own block. Rows
of one table may share one. If the non-NULL bits are a bit plane per column,
publishing a row is a read-modify-write of a word that holds 64 rows. It is a
plain one: every reader of the table is out, writers are serialized, so nobody
else can load or store it. The same holds for a zone (1,024 slots) that a
batch scan folds: its hull, codec, sum bounds and slots do not move while a
reader of the table is in. The bounds a reader derived when it entered hold
until it leaves. Readers use plain aligned loads.

## Publishing an UPDATE

`Storage.publishUpdate` decodes the old and the new row once and changes what
differs: the projection's columns, the table summary's totals, and in each
rollup whose key kept its value the totals of that one group. Before, each row
was decoded three times, and every column was taken out of and put back into
the summary and every rollup. Replay keeps the two-step form
(`summarizeUpdate`, `scanPublish`), and the contract compares the two.

An update that takes a narrow column out of its width still re-encodes the
column once (`reencode`), and fact summaries still take the row's delta.

## Limits

- A write to a table that a long read is reading waits for that read. Where
  every analytic query reads the fact, updates of the fact are paced by them.
- Commits that are not staged (no log, NOTIFY, SERIALIZABLE, WITH HOLD
  cursors, two-phase) and ordered-index inserts wait inside the statement,
  with the writer lane held.

## Contracts

- `contract-reader-slots` (`tests/test_reader_slots.sig`): statements, stale
  statements, scopes, widening.
- `contract-sql-publish-beside-readers`
  (`tests/test_sql_publish_beside_readers.sig`): commits, rollbacks, inserts
  and deletes in the middle of a read of another table; the byte image of a
  table's projection, zones and summary constant while its own reader is in;
  staged order; failed flush; replay equality.
