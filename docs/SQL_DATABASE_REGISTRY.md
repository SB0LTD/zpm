# PostgreSQL database registry

The in-memory registry manages names, durable OIDs, caller-owned Store pointers
and connection leases. The embedding serializes its operations. Its Store
backing stays at a stable address throughout registration and use. Runtime slot
and lease generations prevent stale handles from affecting recycled entries.
An embedding that retains a pointer beyond a connection's lifetime must hold
its own lease or include that use in its quiescence checks.

An embedding opts into PostgreSQL routing by exposing
`admitPostgresStartup(StartupAdmission)` on its protocol adapter. The hook runs
after successful SCRAM verification or with an explicit `.trusted` method when
the host configures trust. The adapter resolves the server-verified principal,
checks database CONNECT rights, acquires the lease, configures the database
session and publishes that binding together. It releases the provisional lease
on failure and the accepted lease after all connection work has stopped.
Startup option slices borrow the frame or the session's fixed buffer and must
be consumed synchronously. `SessionWithAdmission(DB, true)` accepts an
embedding-owned callback and a scratch slice of `routed_startup_capacity`
bytes as an alternative to extending the adapter type. SSL, GSS and cancellation requests follow their
existing transport paths. Adapters without the hook use the single-database
path.

The cluster utility parser recognizes standalone `CREATE DATABASE name` with
its options and `DROP DATABASE [IF EXISTS] name` in the PostgreSQL dialect.
Product integration requires an explicit cluster command path and
transaction-block checks; `checkCreateDatabase` and `checkDropDatabase` make
PostgreSQL's permission and option checks in the session's role. `ALTER
DATABASE` is an ordinary statement of the engine. The normal database executor remains responsible for
database-local SQL and WAL.

`Database.setDatabaseCatalog` optionally exposes the embedding's live OID,
name and owner rows through `pg_database`. The provider remains stable and
keeps a consistent view of its backing for the duration of SQL execution.

## Durable integration

The host needs a durable cluster journal that records each database's exact
name, stable OID, owner and physical Store/WAL identity. On startup, reconstruct
the published registry before listeners start, open each Store against the
recorded physical identity, and restore the OID high-water mark. OIDs allocated
to records that can survive a crash must never be reused. Catalogue access
should read the same published entries, and `current_database()` should report
the name from the bound lease.

1. For CREATE, check the role and command context, reserve the name and identity,
   initialize a new Store and WAL, and stage the Store. Persist the backing and
   its identity before committing the cluster publication record. Publish the
   staged Store in memory only after that commit. Incomplete staging must be
   recoverable as an orphan.
2. For DROP, check the role and command context, reject the current database
   and check for prepared transactions and other Store users. Fence the
   quiescent entry, durably record its tombstone, then return the Store and
   reclaim the backing. On a definite journal failure, cancel the fence. On
   uncertain publication, resolve the journal outcome before reopening access.
3. Pin each connection, detached executor and cancellation target to the same
   database identity throughout its work. Release the lease only after session,
   worker and background use has quiesced. Recycled Store addresses must
   invalidate database-specific cached state.

The product owns durable journaling, per-database Store provisioning,
identity policy, transport integration and crash/restart validation.

## Shared objects

Roles, memberships, role and database settings, tablespaces, comments on
roles, and every database's attributes (owner, current name, flags,
connection limit, tablespace) and grants are the same in every Store of a
cluster. Each Store holds a full copy, so a query and a privilege check read
their own Store only: several databases cost reads nothing.

`Store.cluster` names the peers; `DatabaseCatalog.peer` gives the engine
theirs. A transaction that changes shared objects:

1. claims them, one transaction in the cluster at a time; another gets
   `55P03`;
2. raises the shared version and commits in its own Store and WAL. This is
   the commit point;
3. is copied into every other open Store, as one durable transaction of each.

`Store.syncCluster` runs at startup, before any session: a crash between the
steps leaves a Store with an older version, and it takes the objects of the
newest. A cluster whose Stores never shared objects joins only when their
roles are equal; `syncCluster` answers false otherwise, and the embedding
leaves the databases separate. Two-phase commit of shared changes is refused
(`0A000`).

For CREATE, `storeDatabaseAttributes` records the new database's attributes
before its Store exists, and `adoptShared` gives the new Store the shared
objects before the journal lists it. For DROP, `forgetDatabases` removes them
after the journal's tombstone. `forgetDatabases` at startup removes what an
interrupted CREATE or DROP left. Attributes of an unlisted database are never
visible in `pg_database`.

`ALTER DATABASE ... RENAME` changes the attributes only. The embedding's
`changed` hook then gives the registry the new names (`describe`); its journal
keeps the name a database was created with, so uniqueness is checked against
the current names (`unique`), not the journal's.

These objects are additional change-log kinds. Older logs and images load
unchanged.
