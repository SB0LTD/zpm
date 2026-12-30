//! Reader exclusion for a statement writer (RamSQL phase 1), by table
//! (docs/SQL_PUBLISH_BESIDE_READERS.md has the whole argument).
//!
//! A server may run a writer's statement while detached readers read the
//! same store: creating a version, marking a deletion, allocating a row and
//! the hash-index inserts leave every reader's view unchanged (pending
//! stamps are invisible) and are stored in an order a concurrent reader can
//! follow. Everything else a statement can do to shared storage (publication
//! and the csn advance, undo and reclamation, ordered-index inserts, index
//! deletes, bank growth, moves and compaction, value-heap collection,
//! catalog and DDL changes, NOTIFY) first asks for the readers it could
//! disturb to be out:
//!
//! - `require` waits for every reader. Anything not proven to concern the
//!   rows of known tables only uses it.
//! - `enter(scope)` waits for the readers that may read a table of `scope`,
//!   and tells the storage code called before `leave` that its own `require`
//!   is met. A long reader says which tables its bound plan reads
//!   (ReadContext.readScope); one that has not said counts as reading every
//!   table. No new reader enters until the writer section ends.
//!
//! With no server hooks installed (the default, and every embedder that
//! always holds readers out) all of it is a no-op.

/// A set of tables, one bit per table slot modulo 63 (Storage.scopeOf). Two
/// tables that share a bit only make a writer wait for a reader it could
/// have passed. Every scope a writer asks for has the bit `unstated` too.
pub const Scope = u64;
pub const table_bits = 63;
/// What no reader ever says it reads: a writer always waits for the readers
/// that have said nothing. Alone, it is the scope of a writer that changes
/// no table's rows (a sequence's value, a transaction that wrote nothing).
pub const unstated: Scope = @as(Scope, 1) << table_bits;
/// Every reader, whatever it said (DDL, catalog and global storage).
pub const everything: Scope = ~@as(Scope, 0);

/// Installed once at server start, before any reader runs. A call off the
/// writer's own thread is ignored (and counts as "nobody is in").
pub const Hooks = struct {
    /// The readers `scope` conflicts with are out and stay out.
    holds: *const fn (scope: Scope) bool,
    /// Waits until they are. `editing`: the caller is in the middle of an
    /// edit, so nobody may be let in meanwhile. Otherwise the server may do
    /// that while it waits for a long reader.
    drain: *const fn (scope: Scope, editing: bool) void,
    /// drain without the wait: false when a conflicting reader is in.
    try_drain: *const fn (scope: Scope) bool,
};
pub var hooks: ?*const Hooks = null;

/// The open section of this thread's writer (0: none). Its readers are out,
/// so the `require` calls of the storage code inside it are met.
threadlocal var section: Scope = 0;

pub inline fn covers(held: Scope, wanted: Scope) bool {
    return (wanted & ~held) == 0;
}

/// Every reader out, until the writer section ends. Outside a section only
/// between complete edits: whoever holds a part of the tables already may
/// let readers in while it waits for the rest.
pub inline fn require() void {
    if (hooks) |server| if (section == 0) server.drain(everything, false);
}

/// The readers of `scope`'s tables out, between complete edits.
pub fn requireTables(scope: Scope) void {
    const server = hooks orelse return;
    if (section != 0 and covers(section, scope)) return;
    server.drain(scope, section != 0);
}

/// Whether requireTables(scope) would return at once.
pub fn holds(scope: Scope) bool {
    const server = hooks orelse return true;
    return server.holds(scope);
}

/// requireTables without the wait: false when a conflicting reader is in.
pub fn tryTables(scope: Scope) bool {
    const server = hooks orelse return true;
    return server.try_drain(scope);
}

/// Opens a section: until `leave`, this thread edits shared storage of the
/// tables of `scope` only. Returns the enclosing section, for `leave`.
pub fn enter(scope: Scope) Scope {
    const outer = section;
    if (hooks == null) return outer;
    requireTables(scope);
    section = outer | scope;
    return outer;
}

pub fn leave(outer: Scope) void {
    section = outer;
}

/// Writer-side store of a word a concurrent reader may load: everything the
/// writer stored before it (the version it names) is visible first.
pub inline fn publishWord(comptime T: type, ptr: *T, value: T) void {
    @atomicStore(T, ptr, value, .release);
}
