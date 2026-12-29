//! Transactions, subtransactions, write sets and commit/abort (Layer 0,
//! design §4.4).
//!
//! A fixed transaction table of Config.transactions slots. Each slot holds
//! its unique epoch, the next command id, one write set (Config.tx_writes
//! entries: versions it created and versions it marked deleted, in user and
//! catalog relations), a subtransaction stack of Config.savepoints user
//! savepoints plus one reserved slot for the running statement, its lock
//! list, the pinned snapshot of a parked statement and its wait-for set.
//! Every subtransaction records the write-set index and lock-list watermark
//! at which it began: aborting it undoes exactly that slice (newest first)
//! and releases exactly the locks acquired inside it; completing or
//! releasing it merges by dropping the entry. Nothing is copied.
//!
//! Commit (store-driven, §4.6): prepare (encode the change record from the
//! write set; fallible, no state change) -> caller persists -> publish
//! (infallible: stamps every write with the next csn, advances csn, releases
//! locks, bumps wake_epoch). Abort undoes the whole write set, releases every
//! lock and bumps wake_epoch.
const std = @import("std");
const types = @import("types.sig");
const storage = @import("storage.sig");
const exclusive = @import("exclusive.sig");
const locks = @import("locks.sig");
const sequence = @import("sequence.sig");
const catalog_objects = @import("catalog_objects.sig");
const Error = types.Error;

pub fn Mvcc(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const L = locks.Locks(config);
    const Q = sequence.Sequences(config);
    return struct {
        pub const write_capacity: usize = if (config.tx_writes == 0) @max(config.rows_per_table * 2, 64) else config.tx_writes;
        pub const sub_capacity: usize = config.savepoints + 1;
        /// Config.external_write_sets (capacity lane, B12 wave 7): every
        /// slot's write set is a caller-bound runtime slice (bindWriteSets);
        /// otherwise it is an inline array of write_capacity entries.
        pub const WriteStore = if (config.external_write_sets) []Write else [write_capacity]Write;
        const write_store_default: WriteStore = if (config.external_write_sets) &.{} else undefined;
        const external_writes = config.external_write_sets;

        /// Runtime write sets: each slot has its own base slice, and a few
        /// shared bulk slices a transaction moves into (copying its entries;
        /// positions stay valid) when its base is full. A bulk slice is held
        /// until the transaction ends; with none free, or the bulk slice
        /// full too, the write is WriteSetCapacity (53200).
        pub const WritePool = struct {
            bulk: []Write = &.{},
            bulk_entries: usize = 0,
            bulk_count: usize = 0,
            used: [if (external_writes) config.transactions else 0]bool = @splat(false),

            /// Moves `tx` into a free bulk slice with room for `extra` more.
            pub fn grow(self: *WritePool, tx: *Tx, extra: usize) Error!void {
                if (comptime !external_writes) return error.WriteSetCapacity;
                if (tx.bulk != 0 or extra > self.bulk_entries or tx.write_len > self.bulk_entries - extra) return error.WriteSetCapacity;
                for (self.used[0..self.bulk_count], 0..) |*used, index| if (!used.*) {
                    const target = self.bulk[index * self.bulk_entries ..][0..self.bulk_entries];
                    @memcpy(target[0..tx.write_len], tx.writes[0..tx.write_len]);
                    used.* = true;
                    tx.writes = target;
                    tx.bulk = @intCast(index + 1);
                    return;
                };
                return error.WriteSetCapacity;
            }

            /// The transaction ended: its bulk slice is free again.
            pub fn release(self: *WritePool, tx: *Tx) void {
                if (comptime !external_writes) return;
                if (tx.bulk == 0) return;
                self.used[tx.bulk - 1] = false;
                tx.writes = tx.base;
                tx.bulk = 0;
            }
        };

        /// `truncate`: the table's latest committed rows and our earlier
        /// writes were marked deleted in place with xmax = (this transaction,
        /// `old` as command id). One entry covers the whole table. `new`
        /// saves the previous pending truncate command for savepoint rollback.
        /// `refresh_rows` uses the same WAL operation with ordinary visibility.
        /// `alter_table`: ALTER TABLE copied table slot `old` into slot `table`
        /// (same OID, new definition) at command id `new`; the old slot dies
        /// at commit, the new one is discarded at abort.
        /// `alter_sequence`: ALTER SEQUENCE copied sequence slot `old` into
        /// slot `table` (same OID, new options/state).
        /// `create_schema` / `drop_schema`: schema slot `table`.
        /// `rename_schema`: schema slot `table` took a new name; `old` and
        /// `new` are the versions of its catalog row (the top bit of `new`:
        /// the transaction had renamed it before).
        /// `create_object` / `drop_object` (B11 wave 3): routine, trigger or
        /// rule slot `table` of class `new` (routine_catalog.Class).
        /// `object_insert` / `object_delete`: catalog object entry `new` /
        /// `old` (catalog_objects.sig, B11 wave 3); an insert's `table` is 1
        /// when the version took a fresh OID.
        /// `event_role`: the deferred trigger events of the row writes from
        /// index `new` up to this entry were queued by role `old`
        /// (ats_rolid); no data, never logged.
        /// `event_when`: whether the WHEN condition of trigger slot
        /// `new` / 2 held (bit 0 of `new`) for the row write at index `old`
        /// when its event was queued; no data, never logged.
        /// `alter_settings`: the settings of table slot `table` changed in
        /// place; `new` is the key of the list before (Database.undoSettings).
        /// `validate_constraint`: constraint number `old` of table slot
        /// `table` was validated in place. `add_constraint`: constraint
        /// number `old` was added in place. `rename_index`: an index was
        /// renamed in place; `old` is its entry of Database.index_renames.
        /// The four keep their command id: `new`, `old` of alter_settings.
        pub const WriteKind = enum(u8) { insert, update, delete, create_table, drop_table, catalog_insert, catalog_delete, create_sequence, drop_sequence, truncate, alter_table, alter_sequence, create_schema, drop_schema, create_object, drop_object, object_insert, object_delete, refresh_rows, large_object_page, rename_schema, event_role, event_when, alter_settings, validate_constraint, add_constraint, rename_index };

        /// `table` is the table slot (catalog relation, sequence slot);
        /// `old`/`new` are version indices. It is 16 bits once tables or
        /// sequences outnumber a byte (types.WriteSlot); the entry keeps its
        /// 12 bytes either way (the u32 fields align it). `fk_replica`: an
        /// insert, update or delete written while session_replication_role
        /// was replica, whose foreign keys are never checked nor acted on
        /// (PostgreSQL queues no RI trigger event for it).
        pub const Write = struct { kind: WriteKind, table: types.WriteSlot(config), fk_replica: bool = false, old: u32 = 0, new: u32 = 0 };

        pub const Sub = struct {
            name: V.Name = .{},
            write_start: u32 = 0,
            lock_start: u32 = 0,
            /// The reserved statement subtransaction (not a user savepoint).
            statement: bool = false,
            /// The parent's READ ONLY (xact.c prevXactReadOnly): ending the
            /// subtransaction either way restores it.
            read_only: bool = false,
            /// The subtransaction's number within its transaction (from 1);
            /// ROLLBACK TO begins another one.
            serial: u16 = 0,
        };

        pub const TableWait = struct { table: types.TableSlot(config), mode: locks.TableMode, seq: u64 };

        /// The row a parked statement waits for (table slot, rowid, the
        /// strength it requests) and its place in the wait order.
        pub const RowWait = struct { table: types.TableSlot(config), rowid: u64, mode: locks.RowMode, seq: u64 };

        /// A SET CONSTRAINTS name: the table OID and constraint name.
        pub const ConstraintMode = struct { oid: u32, name: V.Name, deferred: bool };

        /// Effective isolation levels (READ UNCOMMITTED is READ COMMITTED,
        /// as in PostgreSQL).
        pub const Level = enum(u8) { read_committed, repeatable_read, serializable, read_uncommitted };

        pub const Tx = struct {
            large_objects: @import("large_object_command.sig").Descriptors = .{},
            active: bool = false,
            prepared: bool = false,
            epoch: u32 = 0,
            /// Command id of the most recent statement.
            cid: u32 = 0,
            writes: WriteStore = write_store_default,
            /// external_write_sets: the slot's own base slice, the bulk
            /// slice it holds (index + 1, 0 none) and the database's pool.
            base: if (external_writes) []Write else void = if (external_writes) &.{} else {},
            bulk: u16 = 0,
            pool: if (external_writes) ?*WritePool else void = if (external_writes) null else {},
            write_len: usize = 0,
            subs: [sub_capacity]Sub = undefined,
            sub_len: usize = 0,
            lock_list: [L.list_capacity]L.Entry = undefined,
            lock_len: usize = 0,
            /// Snapshot of a parked statement (resumed with the same snapshot).
            pin: ?storage.Snapshot = null,
            /// Statement body currently executing, including a resumed body.
            /// Reclamation must retain its snapshot until the call returns.
            running_snap: ?storage.Snapshot = null,
            /// An opt-in result scan spans codec calls. Its row positions and
            /// visible versions stay pinned until the caller closes it.
            result_scan: ?struct { table: usize, snapshot: storage.Snapshot } = null,
            /// The parked statement touched no data yet: resume re-snapshots.
            fresh: bool = false,
            waiting_for: L.Set = .{},
            /// Pending table-lock request of a parked statement (FIFO queue).
            table_wait: ?TableWait = null,
            /// Pending row request of a parked statement (FIFO queue, like
            /// PostgreSQL's tuple lock): valid while the statement is parked.
            row_wait: ?RowWait = null,
            /// Sequences whose log-ahead value this transaction recorded
            /// (non-transactional: carried into the next append on abort).
            seq_dirty: Q.Set = .{},
            /// Source rows of the running INSERT already handled (inserted,
            /// updated or skipped by ON CONFLICT) and its affected count; a
            /// resumed statement continues after them.
            progress: usize = 0,
            progress_affected: usize = 0,
            /// Of those, the rows ON DUPLICATE KEY UPDATE left as they were
            /// (MySQL layer; set with `progress`).
            progress_unchanged: u32 = 0,
            mysql_insert_value: ?struct { value: i64, generated: bool } = null,
            mysql_first_generated: u64 = 0,
            mysql_explicit_insert_id: u64 = 0,
            /// The open COPY FROM statement (its statement subtransaction
            /// stays on the stack between data messages): target table,
            /// statement snapshot and rows inserted so far. Any table slot
            /// (a u8 cut slots past 255 and every row then missed it).
            copy_table: ?u32 = null,
            copy_snap: storage.Snapshot = .{ .csn = 0 },
            copy_rows: usize = 0,
            /// The COPY FROM passed CopyFrom's checks and BEFORE STATEMENT
            /// triggers (run with its first row, after CopyInResponse),
            /// and the rows ON_ERROR IGNORE skipped.
            copy_started: bool = false,
            copy_skipped: u64 = 0,
            copy_freeze: bool = false,
            copy_silent: bool = false,
            /// A deferred constraint skipped a check: COMMIT (or SET
            /// CONSTRAINTS ... IMMEDIATE) re-checks this transaction's rows.
            deferred_checks: bool = false,
            /// A non-deferrable FOREIGN KEY found its row missing (or a NO
            /// ACTION key still referenced) mid-statement: the statement's
            /// end re-checks its rows, as PostgreSQL's AFTER-trigger RI
            /// checks do (ddl-dml, wave 4).
            statement_checks: bool = false,
            /// session_replication_role = replica when the running statement
            /// began: foreign keys are neither checked nor acted on (the RI
            /// triggers of PostgreSQL fire only under origin and local).
            fk_replica: bool = false,
            /// SET CONSTRAINTS ALL mode (null: each constraint's INITIALLY).
            constraints_all: ?bool = null,
            /// Per trigger slot (B11 wave 5): the write-set index below which
            /// a constraint trigger's events were handled (fired, or before
            /// it existed); its deferred events are the matching writes from
            /// here on. A rolled-back slice lowers it (abortSlice).
            trigger_handled: [config.triggers]u32 = @splat(0),
            /// SET CONSTRAINTS name modes, newest last.
            constraint_modes: [config.constraint_modes]ConstraintMode = undefined,
            constraint_mode_count: usize = 0,
            /// Transaction modes (tx-session lane): isolation level (RC, RR
            /// or SERIALIZABLE), READ ONLY and DEFERRABLE.
            isolation: Level = .read_committed,
            read_only: bool = false,
            deferrable: bool = false,
            /// REPEATABLE READ / SERIALIZABLE: the transaction snapshot
            /// (commit sequence number), taken by the first statement that
            /// needs one (command id `snapshot_cid`).
            snapshot_csn: ?u64 = null,
            snapshot_cid: u32 = 0,
            /// The session (engine session-state id) that began it.
            session: u64 = 0,
            /// SERIALIZABLE conflict tracking record (ssi.sig), if any.
            ssi: ?u16 = null,
            /// txid_current / pg_current_xact_id ran in this transaction
            /// (B11 wave 7, functions lane): PostgreSQL then has assigned
            /// it an id, which the *_if_assigned forms report.
            xid_assigned: bool = false,
            /// A write other than a row insert, update or delete (DDL,
            /// TRUNCATE, catalog objects, large-object pages) since begin.
            /// A checkpoint image pinned at a snapshot reads the catalog in
            /// place, so it stops while such a transaction is open and when
            /// one ends (Database.catalog_epoch).
            structural: bool = false,
            /// The last statement read only (a query without locking, a
            /// cursor command): the next one runs under its command id, as
            /// GetCurrentCommandId(false) uses none up.
            quiet: bool = false,
            /// Subtransactions begun so far (SAVEPOINT, ROLLBACK TO).
            sub_serial: u16 = 0,
            /// Combo command ids (combocid.c) given to the pairs of writes
            /// before `combo_mark`, all of rolled-back savepoints or older
            /// than one; the next pair's number.
            combo_count: u32 = 0,
            combo_mark: u32 = 0,

            /// The command id of the statement that starts now: a new one,
            /// or the last statement's when that one only read (`quiet`).
            /// Everything that starts a command takes its id here, or the
            /// next statement would share it and not see its rows.
            pub fn nextCommand(self: *Tx) void {
                if (self.quiet) self.quiet = false else self.cid +%= 1;
            }

            /// `sub`: the innermost open savepoint's serial, 0 outside.
            pub fn ref(self: *const Tx, slot: usize) storage.TxRef {
                return .{ .slot = @intCast(slot), .epoch = self.epoch, .sub = if (self.sub_serial == 0) 0 else self.subtransaction() };
            }

            noinline fn subtransaction(self: *const Tx) u16 {
                var index = self.sub_len;
                while (index != 0) {
                    index -= 1;
                    if (!self.subs[index].statement) return self.subs[index].serial;
                }
                return 0;
            }

            /// The number of a subtransaction that begins now.
            pub fn nextSubtransaction(self: *Tx) u16 {
                self.sub_serial +|= 1;
                return self.sub_serial;
            }

            pub fn push(self: *Tx, entry: Write) Error!void {
                if (self.write_len >= self.writes.len) {
                    if (comptime !external_writes) return error.WriteSetCapacity;
                    const pool = self.pool orelse return error.WriteSetCapacity;
                    try pool.grow(self, 1);
                }
                self.writes[self.write_len] = entry;
                if (self.fk_replica) self.writes[self.write_len].fk_replica = true;
                self.write_len += 1;
                switch (entry.kind) {
                    .insert, .update, .delete, .event_role, .event_when => {},
                    else => self.structural = true,
                }
            }

            /// Bounded by L.list_capacity (each table mode once, each held
            /// row's grant and upgrade once); checked all the same.
            pub fn pushLock(self: *Tx, entry: L.Entry) Error!void {
                if (self.lock_len == L.list_capacity) return error.LockCapacity;
                self.lock_list[self.lock_len] = entry;
                self.lock_len += 1;
            }

            pub fn userSavepoints(self: *const Tx) usize {
                var count: usize = 0;
                for (self.subs[0..self.sub_len]) |*sub| if (!sub.statement) {
                    count += 1;
                };
                return count;
            }
        };

        /// The combo command ids of a transaction's writes (combocid.c):
        /// each new pair of creating and deleting command, for a row the
        /// transaction both created and deleted, takes the next number from
        /// 0. Computed from the write set when a rollback or a query naming
        /// cmin needs them, so writes keep nothing. Pairs older than the
        /// last rollback, and those past the bounds here, have none (their
        /// rows show the deleting command).
        pub const Combos = struct {
            const combo_pairs = 64;
            const combo_writes = 4096;

            pairs: [combo_pairs]u64 = undefined,
            count: usize = 0,
            base: u32 = 0,

            fn pairOf(version: *const S.Version, epoch: u32) ?u64 {
                const deletion = version.pendingDeletion() orelse return null;
                const creation = version.pendingCreation() orelse return null;
                if (creation.tx.epoch != epoch or deletion.tx.epoch != epoch) return null;
                return (@as(u64, creation.cid) << 32) | deletion.cid;
            }

            pub fn collect(self: *Combos, db: anytype, tx: *const Tx) void {
                self.count = 0;
                self.base = tx.combo_count;
                if (tx.write_len > combo_writes) return;
                for (tx.writes[@min(tx.combo_mark, tx.write_len)..tx.write_len]) |*entry| {
                    if (entry.kind != .update and entry.kind != .delete) continue;
                    const pair = pairOf(&db.tables[entry.table].versions[entry.old], tx.epoch) orelse continue;
                    if (self.find(pair) != null) continue;
                    if (self.count == combo_pairs) return;
                    self.pairs[self.count] = pair;
                    self.count += 1;
                }
            }

            pub fn find(self: *const Combos, pair: u64) ?u32 {
                var index = self.count;
                while (index != 0) {
                    index -= 1;
                    if (self.pairs[index] == pair) return self.base + @as(u32, @intCast(index));
                }
                return null;
            }

            pub fn of(self: *const Combos, version: *const S.Version, epoch: u32) ?u32 {
                return self.find(pairOf(version, epoch) orelse return null);
            }
        };

        /// A savepoint's rollback leaves the combo command id in the rows of
        /// the transaction itself whose deletion it undoes.
        noinline fn keepCombos(db: anytype, tx: *Tx, start: usize) void {
            var combos: Combos = .{};
            combos.collect(db, tx);
            for (tx.writes[@max(start, @min(tx.combo_mark, tx.write_len))..tx.write_len]) |*entry| {
                if (entry.kind != .update and entry.kind != .delete) continue;
                const version = &db.tables[entry.table].versions[entry.old];
                if (combos.of(version, tx.epoch)) |number| version.undone(number);
            }
            tx.combo_count += @intCast(combos.count);
            tx.combo_mark = @intCast(start);
        }

        /// Whether writes[start..] delete a row of the transaction's own.
        fn undoesOwn(db: anytype, tx: *const Tx, start: usize) bool {
            for (tx.writes[start..tx.write_len]) |*entry| {
                if (entry.kind != .update and entry.kind != .delete) continue;
                if (Combos.pairOf(&db.tables[entry.table].versions[entry.old], tx.epoch) != null) return true;
            }
            return false;
        }

        /// The tables whose committed or shared state publishing or undoing
        /// writes[start..] changes (docs/SQL_PUBLISH_BESIDE_READERS.md): the
        /// rows of the tables written. Anything but row changes is not
        /// confined to a table.
        pub fn writeScope(db: anytype, slot: usize, start: usize) exclusive.Scope {
            const tx = &db.txs[slot];
            if (tx.structural) return exclusive.everything;
            var scope = exclusive.unstated;
            for (tx.writes[start..tx.write_len]) |*entry| switch (entry.kind) {
                .insert, .update, .delete => scope |= S.scopeOf(&db.tables[entry.table]),
                .event_role, .event_when => {},
                else => return exclusive.everything,
            };
            return scope;
        }

        /// Undoes writes[start..] newest first and releases locks[lock_start..].
        pub fn abortSlice(db: anytype, slot: usize, start: usize, lock_start: usize) void {
            const outer = exclusive.enter(writeScope(db, slot, start));
            defer exclusive.leave(outer);
            const tx = &db.txs[slot];
            for (&tx.trigger_handled) |*mark| mark.* = @min(mark.*, @as(u32, @intCast(start)));
            if (start != 0 and start < tx.write_len and undoesOwn(db, tx, start)) keepCombos(db, tx, start);
            tx.combo_mark = @min(tx.combo_mark, @as(u32, @intCast(start)));
            var index = tx.write_len;
            while (index > start) {
                index -= 1;
                const entry = tx.writes[index];
                switch (entry.kind) {
                    .insert => {
                        const table = &db.tables[entry.table];
                        const rowid = table.rows[table.versions[entry.new].rowSlot()].rowid;
                        S.reclaimVersion(table, entry.new);
                        // Keep rowids dense when nothing allocated after this one.
                        if (table.next_rowid == rowid + 1) table.next_rowid = rowid;
                    },
                    .update => {
                        const table = &db.tables[entry.table];
                        S.reclaimVersion(table, entry.new);
                        table.versions[entry.old].clearDeletion();
                    },
                    .delete => db.tables[entry.table].versions[entry.old].clearDeletion(),
                    .create_table => {
                        const table = &db.tables[entry.table];
                        table.pending_create = false;
                        table.live = false;
                        S.releaseTypedRows(table);
                        const width: u32 = S.oidWidth(table);
                        if (db.oid_counter + types_first_oid == table.oid + width) db.oid_counter -= width;
                    },
                    .drop_table => db.tables[entry.table].pending_drop = false,
                    .catalog_insert => db.catalog.undo(.{ .relation = @enumFromInt(entry.table), .version = entry.new }, true),
                    .catalog_delete => db.catalog.undo(.{ .relation = @enumFromInt(entry.table), .version = entry.old }, false),
                    .create_sequence => {
                        const seq = &db.seqs[entry.table];
                        seq.live = false;
                        seq.pending_create = false;
                        if (db.oid_counter + types_first_oid == seq.oid + 1) db.oid_counter -= 1;
                        tx.seq_dirty.remove(entry.table);
                    },
                    .drop_sequence => db.seqs[entry.table].pending_drop = false,
                    .truncate, .refresh_rows => {
                        const table = &db.tables[entry.table];
                        for (table.versions[0..table.version_high]) |*version| {
                            if (truncated(version, tx, slot, entry.old)) version.clearDeletion();
                        }
                        if (entry.kind == .truncate) {
                            table.pending_truncate = if (entry.new != 0) .{ .owner = tx.ref(slot), .cid = entry.new } else .{};
                        }
                    },
                    .alter_table => {
                        const copy = &db.tables[entry.table];
                        if (copy.pending_late_primary and copy.primary_index_oid != 0 and
                            db.oid_counter + types_first_oid == copy.primary_index_oid + 1) db.oid_counter -= 1;
                        // Index OIDs this ALTER took, when still the tail.
                        var position = copy.index_count;
                        while (position > 0) {
                            position -= 1;
                            const taken = copy.indexes[position].oid;
                            var kept = false;
                            const old = &db.tables[entry.old];
                            for (old.indexes[0..old.index_count]) |*existing| kept = kept or existing.oid == taken;
                            if (taken != 0 and !kept and db.oid_counter + types_first_oid == taken + 1) db.oid_counter -= 1;
                        }
                        copy.live = false;
                        copy.pending_create = false;
                        S.releaseTypedRows(copy);
                        db.tables[entry.old].pending_drop = false;
                        // Relation settings the ALTER recorded (tableddl lane).
                        if (comptime @hasDecl(@TypeOf(db.*), "undoSettings")) db.undoSettings(entry.table, db.tables[entry.old].oid);
                    },
                    .alter_sequence => {
                        const copy = &db.seqs[entry.table];
                        // A rolled-back RENAME: the defaults name the old one.
                        if (comptime @hasDecl(@TypeOf(db.*), "renameSerialDefaults")) {
                            const old = &db.seqs[entry.old];
                            if (!std.mem.eql(u8, copy.name.slice(), old.name.slice())) db.renameSerialDefaults(old.namespace, copy.name, old.name) catch {};
                        }
                        copy.live = false;
                        copy.pending_create = false;
                        tx.seq_dirty.remove(entry.table);
                        db.seqs[entry.old].pending_drop = false;
                    },
                    .create_schema => {
                        const schema = &db.schemas[entry.table];
                        schema.live = false;
                        schema.pending_create = false;
                        if (db.oid_counter + types_first_oid == schema.oid + 1) db.oid_counter -= 1;
                    },
                    .drop_schema => db.schemas[entry.table].pending_drop = false,
                    .rename_schema => if (comptime @hasDecl(@TypeOf(db.*), "undoSchemaRename")) db.undoSchemaRename(entry.table, entry.old, entry.new),
                    .create_object, .drop_object => db.undoObject(entry.kind == .create_object, entry.new, entry.table),
                    .object_insert => {
                        const object = &db.catalog_objects.items[entry.new];
                        // `table` 1: this version took a fresh OID.
                        if (entry.table == 1 and catalog_objects.ownsOid(object.kind) and db.oid_counter + types_first_oid == object.oid + 1) db.oid_counter -= 1;
                        db.catalog_objects.undoInsert(entry.new);
                    },
                    .object_delete => db.catalog_objects.undoDelete(entry.old),
                    .event_role, .event_when => {},
                    .alter_settings => if (comptime @hasDecl(@TypeOf(db.*), "undoSettings")) db.undoSettings(entry.new, db.tables[entry.table].oid),
                    .validate_constraint => db.tables[entry.table].constraints[entry.old].not_valid = true,
                    .add_constraint => S.removeLastConstraint(&db.tables[entry.table]),
                    .rename_index => if (comptime @hasDecl(@TypeOf(db.*), "undoIndexRename")) db.undoIndexRename(entry.old),
                    .large_object_page => {
                        const pages = &db.large_pages.?;
                        pages.rollback(&.{pages.changeFromVersions(entry.old, entry.new)});
                    },
                }
            }
            tx.write_len = start;
            if (comptime @hasDecl(@TypeOf(db.*), "abortTemporaryNamespaces"))
                db.abortTemporaryNamespaces(slot, start);
            releaseLocks(db, slot, lock_start);
        }

        const types_first_oid: u32 = 16384;

        /// A version this transaction's TRUNCATE (command `cid`) marked and
        /// has not published.
        pub fn truncated(version: *const S.Version, tx: *const Tx, slot: usize, cid: u32) bool {
            if (version.rowLink() == 0) return false;
            const deletion = version.pendingDeletion() orelse return false;
            return deletion.tx.epoch == tx.epoch and deletion.tx.slot == slot and deletion.cid == cid;
        }

        /// Lists a lock just granted to `slot`. When the list is full the
        /// grant is released again, so the failing statement leaves the
        /// lock table as it found it.
        pub fn recordLock(db: anytype, slot: usize, entry: L.Entry) Error!void {
            db.txs[slot].pushLock(entry) catch |err| {
                db.locks.release(slot, entry);
                return err;
            };
        }

        pub fn releaseLocks(db: anytype, slot: usize, lock_start: usize) void {
            const tx = &db.txs[slot];
            var index = tx.lock_len;
            while (index > lock_start) {
                index -= 1;
                db.locks.release(slot, tx.lock_list[index]);
            }
            if (tx.lock_len > lock_start) db.wake_epoch +%= 1;
            tx.lock_len = lock_start;
            // Detached reads' ACCESS SHARE locks end with the transaction.
            if (lock_start == 0) db.locks.clearShadowShare(slot);
        }

        /// Stamps every write with `csn` and returns the greatest number
        /// used (the caller advances db.csn to it): the rows written under
        /// a savepoint take the numbers after `csn`, one for each
        /// subtransaction, as each has an xid of its own (xmin / xmax).
        pub fn stamp(db: anytype, slot: usize, csn: u64) u64 {
            const serials = db.txs[slot].sub_serial;
            if (serials == 0) stampWrites(db, slot, csn, false) else stampWrites(db, slot, csn, true);
            return csn + serials;
        }

        fn stampWrites(db: anytype, slot: usize, csn: u64, comptime subtransactions: bool) void {
            exclusive.require();
            const tx = &db.txs[slot];
            for (tx.writes[0..tx.write_len]) |entry| {
                switch (entry.kind) {
                    .insert => {
                        const table = &db.tables[entry.table];
                        S.summarize(table, entry.new, true, csn);
                        S.scanPublish(table, entry.new, true);
                        table.versions[entry.new].publishCreation(if (subtransactions) csn + creator(table, entry.new) else csn);
                    },
                    .update => {
                        const table = &db.tables[entry.table];
                        S.publishUpdate(table, entry.old, entry.new, csn);
                        const own = if (subtransactions) csn + creator(table, entry.new) else csn;
                        table.versions[entry.new].publishCreation(own);
                        table.versions[entry.old].publishDeletion(own);
                    },
                    .delete => {
                        const table = &db.tables[entry.table];
                        S.summarize(table, entry.old, false, csn);
                        S.scanPublish(table, entry.old, false);
                        const deletion = if (subtransactions) table.versions[entry.old].pendingDeletion() else null;
                        table.versions[entry.old].publishDeletion(if (deletion) |change| csn + change.tx.sub else csn);
                    },
                    .create_table => {
                        db.tables[entry.table].pending_create = false;
                        S.initSummary(&db.tables[entry.table], csn);
                    },
                    .drop_table => {
                        const table = &db.tables[entry.table];
                        table.pending_drop = false;
                        table.dead_csn = csn;
                    },
                    .catalog_insert => db.catalog.stamp(.{ .relation = @enumFromInt(entry.table), .version = entry.new }, csn, true),
                    .catalog_delete => db.catalog.stamp(.{ .relation = @enumFromInt(entry.table), .version = entry.old }, csn, false),
                    .create_sequence => db.seqs[entry.table].pending_create = false,
                    .drop_sequence => {
                        const seq = &db.seqs[entry.table];
                        seq.pending_drop = false;
                        seq.dead_csn = csn;
                    },
                    .truncate, .refresh_rows => {
                        const table = &db.tables[entry.table];
                        for (table.versions[0..table.version_high], 0..) |*version, index| {
                            if (!truncated(version, tx, slot, entry.old)) continue;
                            S.summarize(table, @intCast(index), false, csn);
                            S.scanPublish(table, @intCast(index), false);
                            version.publishDeletion(csn);
                        }
                        if (entry.kind == .truncate) {
                            S.publishTruncate(table, csn);
                            if (comptime @hasDecl(@TypeOf(db.*), "moveHeapLayout")) db.moveHeapLayout(entry.table);
                        }
                    },
                    .alter_table => {
                        const old = &db.tables[entry.old];
                        old.pending_drop = false;
                        old.dead_csn = csn;
                        if (comptime @hasDecl(@TypeOf(db.*), "undoSettings")) db.keepSettings(entry.table);
                        // The copy's own versions from statements before the
                        // ALTER have no write entries in this slot: publish
                        // them here. Later statements' entries follow.
                        const copy = &db.tables[entry.table];
                        copy.pending_create = false;
                        for (copy.versions[0..copy.version_high]) |*version| {
                            if (version.rowLink() == 0) continue;
                            if (version.pendingCreation()) |creation| {
                                if (creation.tx.epoch == tx.epoch and creation.tx.slot == slot and creation.cid < entry.new) version.publishCreation(csn);
                            }
                            if (version.pendingDeletion()) |deletion| {
                                if (deletion.tx.epoch == tx.epoch and deletion.tx.slot == slot and deletion.cid < entry.new) version.publishDeletion(csn);
                            }
                        }
                        const inherited = copy.pending_truncate;
                        if (inherited.owner.epoch == tx.epoch and inherited.owner.slot == slot and inherited.cid < entry.new)
                            S.publishTruncate(copy, csn);
                        S.rebuildCommitted(copy, csn);
                    },
                    .alter_sequence => {
                        const old = &db.seqs[entry.old];
                        old.pending_drop = false;
                        old.dead_csn = csn;
                        db.seqs[entry.table].pending_create = false;
                    },
                    .create_schema => db.schemas[entry.table].pending_create = false,
                    .drop_schema => {
                        const schema = &db.schemas[entry.table];
                        schema.pending_drop = false;
                        schema.dead_csn = csn;
                    },
                    .rename_schema => db.schemas[entry.table].pending_rename = false,
                    .create_object, .drop_object => db.stampObject(entry.kind == .create_object, entry.new, entry.table, csn),
                    .object_insert => db.catalog_objects.stampInsert(entry.new, csn),
                    .object_delete => db.catalog_objects.stampDelete(entry.old, csn),
                    .event_role, .event_when, .validate_constraint, .add_constraint => {},
                    .rename_index => if (comptime @hasDecl(@TypeOf(db.*), "undoIndexRename")) db.keepIndexRename(entry.old),
                    .alter_settings => if (comptime @hasDecl(@TypeOf(db.*), "undoSettings")) db.keepSettings(entry.new),
                    .large_object_page => {
                        const pages = &db.large_pages.?;
                        pages.publish(&.{pages.changeFromVersions(entry.old, entry.new)}, csn);
                    },
                }
            }
        }

        /// The subtransaction that created a pending version.
        fn creator(table: *const S.Table, version: u32) u16 {
            return if (table.versions[version].pendingCreation()) |creation| creation.tx.sub else 0;
        }

        /// Reclaims up to reclaim_budget superseded versions of a published
        /// transaction that no pinned snapshot can still see: none of the
        /// horizon's snapshot points falls in a version's lifetime (RB-13).
        /// Large-object pages keep the oldest-snapshot rule.
        pub fn reclaim(db: anytype, slot: usize, horizon: storage.Horizon) void {
            exclusive.require();
            const tx = &db.txs[slot];
            const oldest = horizon.points[0];
            var budget: usize = S.reclaim_budget;
            for (tx.writes[0..tx.write_len]) |entry| {
                // A published TRUNCATE frees its table's dead versions at
                // once: older snapshots find the table empty (visibleAt), as
                // PostgreSQL's do, and a pinned image starts over (it is a
                // structural change).
                if (entry.kind == .truncate or entry.kind == .refresh_rows) {
                    const table = &db.tables[entry.table];
                    const now = [1]u64{db.csn};
                    const readers: storage.Horizon = if (entry.kind == .truncate) .{ .points = &now } else horizon;
                    if (table.live and table.dead_csn == 0) _ = S.vacuumIntervals(table, readers, 0, table.version_high);
                    continue;
                }
                if (budget == 0) break;
                if (entry.kind == .large_object_page) {
                    db.large_pages.?.reclaimPrevious(entry.old, oldest);
                    budget -= 1;
                    continue;
                }
                if (entry.kind != .update and entry.kind != .delete) continue;
                const table = &db.tables[entry.table];
                if (!table.live or table.dead_csn != 0) continue;
                if (!S.reclaimableAt(table, entry.old, horizon)) continue;
                S.reclaimVersion(table, entry.old);
                budget -= 1;
            }
        }

    };
}
