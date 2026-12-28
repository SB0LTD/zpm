//! Versioned table storage: S01 subset (Layer 0, design §4.3).
//!
//! Each table holds a row directory {rowid, generation, newest version}, a
//! rowid -> slot open-addressing index (default load <= 50%), a version arena of
//! Config.versions_per_table slots (default 2 x rows_per_table) and a
//! multi-entry primary-key index from key to version, filtered by
//! visibility. The default arrays are inline caller-owned storage. With
//! external_storage they are distinct caller-provided slices: their lengths,
//! not the inline Config profile, set row/version/index capacities. Nothing
//! allocates. External storage may give dense values their own row arena.
//!
//! Visibility (design §4.4): a statement reads under a Snapshot {csn, tx, cid}.
//! A version's creation is visible when it committed at or before snap.csn,
//! or when the snapshot's own transaction created it in an earlier statement
//! (xmin_cid < cid); deletion uses the same rule on xmax. A statement
//! therefore sees its transaction's earlier writes but never its own (no
//! Halloween problem). Uncommitted versions carry csn 0 and are invisible to
//! every other transaction; an aborted (sub)transaction frees its versions
//! and clears its marks immediately, so no aborted version is ever observed.
//! Superseded versions are reclaimed only once their xmax_csn is at or below
//! the reclamation horizon (no pinned snapshot can still see them).
//!
//! Directory slots are allocated at a high-water mark so slot order equals
//! rowid order (the historical insertion-ordered scan). When the mark reaches
//! capacity, dead versions are reclaimed and live slots are compacted; moved
//! slots get a fresh generation, so a stale RowRef never resolves.
const types = @import("types.sig");
const value_heap = @import("value_heap.sig");
const character = @import("character.sig");
const index_key = @import("index_key.sig");
const index_catalog = @import("index_catalog.sig");
const partition_key = @import("partition_key.sig");
const scan_zones = @import("scan_zones.sig");
const exclusive = @import("exclusive.sig");
const schema_arena = @import("schema_arena.sig");
const dropped_columns = @import("dropped_columns.sig");
const mem = @import("std").mem;
const math = @import("std").math;
const Error = types.Error;

/// Maximum load for caller-owned row and version index slices.
pub const HashLoad = enum {
    half,
    three_quarters,

    fn allows(self: HashLoad, slots: usize, entries: usize) bool {
        const limit = slots / 2 + if (self == .three_quarters) slots / 4 else 0;
        return entries <= limit;
    }

    pub fn slotsFor(self: HashLoad, entries: usize) Error!usize {
        var slots: usize = 2;
        while (!self.allows(slots, entries)) {
            const next = @mulWithOverflow(slots, 2);
            if (next[1] != 0) return error.InvalidParameterValue;
            slots = next[0];
        }
        return slots;
    }
};

fn pow2(minimum: usize) usize {
    var capacity: usize = 2;
    while (capacity < minimum) capacity *= 2;
    return capacity;
}

pub fn mix(value: u64) usize {
    var code = value *% 0x9e3779b97f4a7c15;
    code ^= code >> 33;
    code *%= 0xff51afd7ed558ccd;
    code ^= code >> 33;
    return @truncate(code);
}

/// {slot, epoch, sub}: transaction-table slot, the transaction's unique epoch
/// (0 means "no transaction") and its subtransaction depth.
pub const TxRef = struct { slot: u16 = 0, epoch: u32 = 0, sub: u16 = 0 };

/// Statement snapshot. epoch 0 has no own transaction (committed view).
pub const Snapshot = struct {
    csn: u64,
    slot: u16 = 0,
    epoch: u32 = 0,
    cid: u32 = 0,

    pub fn own(self: Snapshot, ref: TxRef) bool {
        return self.epoch != 0 and ref.epoch == self.epoch and ref.slot == self.slot;
    }
};

/// Every committed version, nothing uncommitted.
pub const committed_view: Snapshot = .{ .csn = 0xffffffffffffffff };

/// The snapshots live readers can still read at (capacity lane, B12 wave 7,
/// RB-13): their commit sequence numbers, ascending and distinct. A
/// committed dead version lived over [creation, deletion) and is visible to
/// a snapshot `s` exactly when creation <= s < deletion, so it can be
/// reclaimed once no point falls in that interval, not only once it died
/// before the oldest snapshot. One long REPEATABLE READ snapshot (pg_dump)
/// then keeps the versions it can see, and a hot row's later versions stay
/// reclaimable, so writers keep working.
pub const Horizon = struct {
    points: []const u64,

    /// Some point sees a version that lived over [creation, deletion).
    pub fn sees(self: Horizon, creation: u64, deletion: u64) bool {
        var low: usize = 0;
        var high: usize = self.points.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.points[middle] < creation) low = middle + 1 else high = middle;
        }
        return low < self.points.len and self.points[low] < deletion;
    }
};

pub fn Storage(comptime config: types.Config) type {
    const V = types.Values(config);
    const KeyPrograms = index_key.Keys(config);
    return struct {
        /// Point-read step counters (config.path_stats; per thread).
        pub const PathStats = struct {
            /// lookupVersionAt calls, those answered by the ordered-key
            /// directory, open-addressing probes of the key hash and
            /// version stamps visited while resolving visibility.
            lookups: u64 = 0,
            directory_hits: u64 = 0,
            hash_probes: u64 = 0,
            versions_visited: u64 = 0,
        };
        pub threadlocal var path_stats: if (config.path_stats) PathStats else void = if (config.path_stats) .{} else {};
        inline fn countPath(comptime field: []const u8) void {
            if (comptime config.path_stats) @field(path_stats, field) += 1;
        }
        pub const versions_capacity: usize = if (config.versions_per_table == 0) config.rows_per_table * 2 else config.versions_per_table;
        pub const row_index_capacity: usize = pow2(config.rows_per_table * 2);
        pub const key_index_capacity: usize = pow2(versions_capacity * 2);
        /// Opportunistic reclamation bound after a transaction publishes.
        pub const reclaim_budget: usize = 64;
        pub const compact_enabled = config.compact_integral_scans and config.external_storage;
        /// One bit per column of a row: a u64 up to 64 columns, wider (whole
        /// 64-bit words) for wider schemas. Sets of columns; the projection
        /// itself keeps its non-NULL bits by column (nonnullPlane).
        pub const ColumnMask = if (config.columns <= 64) u64 else @Int(.unsigned, 64 * ((config.columns + 63) / 64));
        /// A stored column's number where definitions keep one (constraint
        /// and index keys, INCLUDE columns, a partition key, ALTER TABLE
        /// sources) and their counts: a byte while every number stays below
        /// the byte sentinels (config.columns <= 255), 16 bits for wider
        /// schemas (change-log definition format 10).
        pub const ColumnNumber = types.ColumnNumber(config);
        /// ALTER TABLE source of an added column (taken from `fills`).
        pub const added_column: ColumnNumber = math.maxInt(ColumnNumber);
        pub inline fn columnBit(column: usize) ColumnMask {
            return @as(ColumnMask, 1) << @intCast(column);
        }
        pub const presence_enabled = compact_enabled and config.block_presence_filters;
        /// Per-zone value hulls of the projection (scan_zones.sig).
        pub const zones_enabled = presence_enabled and config.block_zone_maps;
        pub const zone_rows = scan_zones.zone_rows;
        pub const ZoneCompare = scan_zones.Compare;
        pub const split_versions = config.split_external_versions and config.external_storage;
        pub const integral_enabled = split_versions and config.integral_external_versions;
        const compact_stamps = config.compact_external_version_stamps;
        pub const VersionRow = [config.columns]V.Cell;
        /// Config.external_schema: a table's column definitions and their
        /// per-column state are slices of one block of the bound schema
        /// arena (schema_arena.sig) sized by the definition's column count;
        /// otherwise arrays of config.columns entries inside the slot.
        pub const dynamic_schema = config.external_schema;
        pub const SchemaArena = schema_arena.Arena;
        pub fn PerColumn(comptime T: type) type {
            return if (dynamic_schema) []T else [config.columns]T;
        }
        /// Config.external_banks: a table's storage (row slots, versions,
        /// indexes) is a block of the bound bank arena taken when the table
        /// is created and moved to a larger block when it fills.
        pub const dynamic_banks = config.external_banks;
        comptime {
            if (config.external_schema and !config.external_storage) @compileError("external_schema requires external_storage");
            if (config.external_banks and !config.external_storage) @compileError("external_banks requires external_storage");
        }
        /// Stored SQL belongs to the query-expansion budget, not to the
        /// inline size of a user data cell. The existing WAL uses u16 bytes.
        pub const query_capacity = @min(@max(config.text_bytes, config.expansion_bytes), 0xffff);
        pub const QueryText = struct {
            bytes: [query_capacity]u8 = @splat(0),
            len: usize = 0,

            pub fn slice(self: *const QueryText) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        /// A table's stored view text with external_schema: the tail of
        /// its definition block, sized by the text.
        pub const StoredText = struct {
            bytes: []u8 = &.{},
            len: usize = 0,

            pub fn slice(self: *const StoredText) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        /// Longest text of one definition part (a CHECK, DEFAULT or
        /// generation expression, an index's expressions or predicate):
        /// the change log's u16 length.
        pub const definition_text_bytes: usize = 0xffff;

        /// A definition text over `bytes`: inline up to Config.text_bytes,
        /// past it a reference the engine moves to the value heap when the
        /// definition is installed (Database.ownDefinition). `bytes` must
        /// stay readable until then.
        pub fn definitionText(bytes: []const u8) Error!V.Text {
            if (bytes.len > definition_text_bytes) return error.ProgramLimitExceeded;
            if (comptime config.text_bytes < @sizeOf(usize)) if (bytes.len > config.text_bytes) return error.TextCapacity;
            return V.Text.fromValueBytes(bytes);
        }

        /// Visits every definition text kept outside its owner's inline
        /// bytes (longer than Config.text_bytes).
        pub fn longTexts(columns: []V.Column, constraints: []Constraint, indexes: []Index, context: anytype, comptime visit: fn (@TypeOf(context), *V.Text) Error!void) Error!void {
            for (columns) |*column| if (column.expression.indirect()) try visit(context, &column.expression);
            for (constraints) |*constraint| if (constraint.expression.indirect()) try visit(context, &constraint.expression);
            for (indexes) |*index| {
                if (index.expressions.indirect()) try visit(context, &index.expressions);
                if (index.predicate.indirect()) try visit(context, &index.predicate);
            }
        }

        /// longTexts of a table slot (one that holds no table has none).
        pub fn tableTexts(table: *Table, context: anytype, comptime visit: fn (@TypeOf(context), *V.Text) Error!void) Error!void {
            try longTexts(table.columns[0..@min(table.columns.len, table.column_count)], table.constraints[0..table.constraint_count], table.indexes[0..table.index_count], context, visit);
        }

        /// The slot holds no definition any more: its long texts are
        /// garbage at the next value-heap collection.
        pub fn forgetDefinition(table: *Table) void {
            exclusive.require();
            table.column_count = 0;
            table.constraint_count = 0;
            table.index_count = 0;
        }

        pub fn presenceWords(rows:usize) Error!usize {
            return presenceWordsFor(rows, config.columns);
        }

        pub fn presenceWordsFor(rows:usize, columns:usize) Error!usize {
            const rounded=@addWithOverflow(rows,63);if(rounded[1]!=0) return error.InvalidParameterValue;
            const words=@mulWithOverflow(rounded[0]/64,columns*4);if(words[1]!=0) return error.InvalidParameterValue;
            return words[0];
        }

        /// Words of the non-NULL planes of `rows` slots: one bit per slot for
        /// each of `columns` columns (nonnullPlane).
        pub fn nonnullWordsFor(rows: usize, columns: usize) Error!usize {
            const rounded = math.add(usize, rows, 63) catch return error.InvalidParameterValue;
            return math.mul(usize, rounded / 64, columns) catch error.InvalidParameterValue;
        }

        comptime {
            if (compact_stamps and !split_versions) @compileError("compact version stamps require split external storage");
            if (versions_capacity <= config.rows_per_table) @compileError("versions_per_table must exceed rows_per_table");
            if (versions_capacity > 0x7fffffff or config.rows_per_table > 0x7fffffff) @compileError("storage capacity exceeds u32 references");
        }

        const Truncation = struct {
            owner: TxRef = .{},
            cid: u32 = 0,
        };

        pub const RowSlot = struct {
            rowid: u64 = 0,
            generation: u32 = 0,
            /// Version index + 1; 0 marks a free slot.
            newest: u32 = 0,
        };

        pub const Version = struct {
            /// Directory slot + 1; 0 marks a free arena slot.
            row_link: u32 = 0,
            xmin: if (compact_stamps) void else TxRef = if (compact_stamps) {} else .{},
            xmin_cid: u32 = 0,
            xmin_csn: if (compact_stamps) void else u64 = if (compact_stamps) {} else 0,
            xmax: if (compact_stamps) void else TxRef = if (compact_stamps) {} else .{},
            xmax_cid: u32 = 0,
            xmax_csn: if (compact_stamps) void else u64 = if (compact_stamps) {} else 0,
            creation_stamp: if (compact_stamps) u64 else void = if (compact_stamps) 0 else {},
            deletion_stamp: if (compact_stamps) u64 else void = if (compact_stamps) 0 else {},
            /// Older version index + 1, or the next free slot + 1 while free.
            older_link: u32 = 0,
            cells: if (split_versions) void else VersionRow = if (split_versions) {} else @splat(.null_value),

            // Both links admit at most 31 bits. Steal no bits from the CSN,
            // pending owner or command, including their maximum values.
            const committed_flag: u32 = 0x80000000;
            const link_mask: u32 = ~committed_flag;
            const PendingStamp = packed struct(u64) {
                sub: u16,
                slot: u16,
                epoch: u32,

                inline fn encode(tx: TxRef) u64 {
                    return @bitCast(PendingStamp{ .sub = tx.sub, .slot = tx.slot, .epoch = tx.epoch });
                }

                inline fn decode(word: u64) TxRef {
                    const stamp: PendingStamp = @bitCast(word);
                    return .{ .sub = stamp.sub, .slot = stamp.slot, .epoch = stamp.epoch };
                }
            };

            /// One-based links use zero for an unused version or no older version.
            pub inline fn rowLink(self: *const Version) u32 {
                return if (comptime compact_stamps) self.row_link & link_mask else self.row_link;
            }

            pub inline fn rowSlot(self: *const Version) u32 {
                return self.rowLink() - 1;
            }

            inline fn setRowLink(self: *Version, link: u32) void {
                const state = if (comptime compact_stamps) self.row_link & committed_flag else 0;
                self.row_link = state | link;
            }

            inline fn olderLink(self: *const Version) u32 {
                return if (comptime compact_stamps) self.older_link & link_mask else self.older_link;
            }

            inline fn setOlderLink(self: *Version, link: u32) void {
                const state = if (comptime compact_stamps) self.older_link & committed_flag else 0;
                self.older_link = state | link;
            }

            pub const PendingChange = struct { tx: TxRef, cid: u32 };

            pub inline fn creationCsn(self: *const Version) u64 {
                if (comptime compact_stamps) return if (self.row_link & committed_flag != 0) self.creation_stamp else 0;
                return self.xmin_csn;
            }

            pub inline fn deletionCsn(self: *const Version) u64 {
                if (comptime compact_stamps) return if (self.older_link & committed_flag != 0) self.deletion_stamp else 0;
                return self.xmax_csn;
            }

            pub inline fn pendingCreation(self: *const Version) ?PendingChange {
                if (self.creationCsn() != 0) return null;
                const tx = if (comptime compact_stamps) PendingStamp.decode(self.creation_stamp) else self.xmin;
                return .{ .tx = tx, .cid = self.xmin_cid };
            }

            pub inline fn pendingDeletion(self: *const Version) ?PendingChange {
                if (self.deletionCsn() != 0 or !self.hasDeletion()) return null;
                const tx = if (comptime compact_stamps) PendingStamp.decode(self.deletion_stamp) else self.xmax;
                return .{ .tx = tx, .cid = self.xmax_cid };
            }

            pub inline fn hasDeletion(self: *const Version) bool {
                if (comptime compact_stamps) return self.deletion_stamp != 0;
                return self.xmax.epoch != 0;
            }

            pub inline fn creationAfter(self: *const Version, snap: Snapshot) bool {
                // A live transaction's own creations are still pending.
                if (comptime compact_stamps) return self.creationCsn() > snap.csn;
                return self.creationCsn() > snap.csn and !snap.own(self.xmin);
            }

            pub inline fn deletionOwnedBy(self: *const Version, snap: Snapshot) bool {
                if (comptime compact_stamps) {
                    const change = self.pendingDeletion() orelse return false;
                    return snap.own(change.tx);
                }
                return snap.own(self.xmax);
            }

            /// Set the mutation owner and command. Publication sets its CSN.
            pub inline fn markDeletion(self: *Version, tx: TxRef, cid: u32) void {
                if (comptime compact_stamps) {
                    // TRUNCATE can walk an old snapshot. A newer committed
                    // deletion stays committed and cannot become ours.
                    if (self.older_link & committed_flag != 0) return;
                    self.deletion_stamp = if (tx.epoch == 0) 0 else PendingStamp.encode(tx);
                } else self.xmax = tx;
                self.xmax_cid = cid;
            }

            pub inline fn clearDeletion(self: *Version) void {
                if (comptime compact_stamps) {
                    self.older_link &= link_mask;
                    self.deletion_stamp = 0;
                } else {
                    self.xmax = .{};
                    self.xmax_csn = 0;
                }
                // The command id stays, as t_cid does (systemValues).
            }

            /// A rollback leaves combo command id `number` (shown as cmin).
            pub inline fn undone(self: *Version, number: u32) void {
                self.xmax_cid = number +| 1;
            }

            pub inline fn publishCreation(self: *Version, csn: u64) void {
                if (comptime compact_stamps) {
                    self.row_link |= committed_flag;
                    self.creation_stamp = csn;
                } else self.xmin_csn = csn;
            }

            pub inline fn publishDeletion(self: *Version, csn: u64) void {
                if (comptime compact_stamps) {
                    self.older_link |= committed_flag;
                    self.deletion_stamp = csn;
                } else self.xmax_csn = csn;
            }

            inline fn initCreation(self: *Version, origin: VersionOrigin) void {
                self.xmin_cid = origin.cid;
                if (comptime compact_stamps) {
                    if (origin.csn == 0) {
                        self.creation_stamp = PendingStamp.encode(origin.xmin);
                    } else self.publishCreation(origin.csn);
                } else {
                    self.xmin = origin.xmin;
                    self.xmin_csn = origin.csn;
                }
            }
        };

        pub const VersionOrigin = struct {
            row: u32,
            xmin: TxRef,
            cid: u32,
            csn: u64 = 0,
            /// Previous version index + 1, or 0 for an insert.
            older: u32 = 0,
        };

        /// Dense versions lend rows directly. Integral banks decode here.
        pub const VersionRowScratch = if (integral_enabled) VersionRow else [0]V.Cell;

        /// Caller-owned memory for schema-sized typed slots. CREATE and the
        /// ALTER rewrite ask for exactly versions x packed row words of the
        /// new definition; reclamation and aborted DDL give it back. The
        /// embedder decides where the words live and charges its budget;
        /// null refuses the definition (VersionCapacity, 53200).
        pub const RowArenas = struct {
            context: *anyopaque,
            acquire: *const fn (context: *anyopaque, words: usize) ?[]u64,
            release: *const fn (context: *anyopaque, words: []u64) void,
        };

        /// A table's packed-row layout: inline arrays, or (external_schema)
        /// slices of its definition block sized by its column count.
        const StoredLayout = if (dynamic_schema) struct {
            offsets: []usize = &.{},
            wide_columns: []bool = &.{},
            bytes: usize = 0,
            out_of_line: bool = false,
        } else IntegralLayout;

        /// Installs `layout` (computed for the table's current definition).
        fn storeLayout(table: *Table, layout: *const IntegralLayout) void {
            if (comptime !dynamic_schema) {
                table.integral_layout = layout.*;
                return;
            }
            const count = table.integral_layout.offsets.len;
            @memcpy(table.integral_layout.offsets, layout.offsets[0..count]);
            @memcpy(table.integral_layout.wide_columns, layout.wide_columns[0..count]);
            table.integral_layout.bytes = layout.bytes;
            table.integral_layout.out_of_line = layout.out_of_line;
        }

        const IntegralLayout = struct {
            offsets: [config.columns]usize = undefined,
            wide_columns: [config.columns]bool = @splat(false),
            bytes: usize = 0,
            out_of_line: bool = false,

            fn forColumns(columns: []const V.Column, mixed: bool) ?IntegralLayout {
                var layout: IntegralLayout = .{ .bytes = (columns.len + 7) / 8 };
                for (columns, 0..) |column, i| {
                    layout.offsets[i] = layout.bytes;
                    layout.bytes += switch (column.data_type) {
                        .smallint => @as(usize, 2),
                        .integer32, .oid, .date => 4,
                        .integer => 8,
                        .boolean => if (mixed) 1 else return null,
                        .real => if (mixed) 4 else return null,
                        .double, .timestamp, .timestamptz, .time => if (mixed) 8 else return null,
                        .text, .varchar, .bpchar, .bytea, .jsonb, .xml => text: {
                            if (column.data_type == .varchar or column.data_type == .bpchar) {
                                if (character.declared(column.typmod)) |length| {
                                    const bytes = @min(config.text_bytes, length * 4);
                                    if (bytes <= 255 and (!mixed or length <= config.text_bytes / 4))
                                        break :text 1 + bytes;
                                }
                            }
                            if (mixed) {
                                layout.wide_columns[i] = true;
                                layout.out_of_line = true;
                                break :text @sizeOf(usize) + @as(usize, @max(config.text_bytes, @sizeOf(usize)));
                            }
                            return null;
                        },
                        else => generic: {
                            // Mixed slots hold every other type: Text-backed
                            // kinds use the wide text form, fixed payloads
                            // their native bytes.
                            if (!mixed) return null;
                            const width = genericWidth(column.data_type) orelse return null;
                            if (width == 0) {
                                layout.wide_columns[i] = true;
                                layout.out_of_line = true;
                                break :generic @sizeOf(usize) + @as(usize, @max(config.text_bytes, @sizeOf(usize)));
                            }
                            break :generic width;
                        },
                    };
                }
                return layout;
            }

            /// Native payload bytes of a column's cell kind, 0 for Text
            /// payloads (wide text form), null for kinds no column stores.
            fn genericWidth(data_type: anytype) ?usize {
                return switch (V.cellTag(data_type)) {
                    inline else => |tag| width: {
                        const P = @FieldType(V.Cell, @tagName(tag));
                        if (P == void) break :width null else if (P == V.Text) break :width 0 else break :width @sizeOf(P);
                    },
                };
            }
        };

        /// Stable reference to a directory slot. Resolves only while the slot
        /// still holds the same row (same generation).
        pub const RowRef = struct { slot: u32, generation: u32 };

        pub const Stats = struct {
            live_rows: usize = 0,
            row_slots: usize = 0,
            row_high: usize = 0,
            versions: usize = 0,
            pending: usize = 0,
            next_rowid: u64 = 0,
        };

        /// `live`: the slot is in use (from CREATE until reclamation). Name
        /// visibility comes from the versioned catalog; these flags only
        /// summarize it: `pending_create` until the creator publishes,
        /// `pending_drop` while an uncommitted DROP holds it, `dead_csn` once
        /// a DROP committed (storage is reclaimed when the horizon passes it).
        pub const Backing = struct {
            rows: []RowSlot,
            versions: []Version,
            /// Split external banks supply one dense row for every version.
            version_rows: if (split_versions) []VersionRow else void = if (split_versions) &.{} else {},
            integral_rows: if (integral_enabled) []u64 else void = if (integral_enabled) &.{} else {},
            integral_row_words: if (integral_enabled) usize else void = if (integral_enabled) 0 else {},
            mixed_version_rows: if (integral_enabled) bool else void = if (integral_enabled) false else {},
            /// A schema-sized typed slot: no dense rows and no fixed bank;
            /// each definition takes its words from the bound RowArenas.
            typed_rows: if (integral_enabled) bool else void = if (integral_enabled) false else {},
            /// Columns the per-column scan arrays hold (typed slots).
            scan_columns: usize = config.columns,
            row_index: []u32,
            key_index: []u32,
            hash_load: HashLoad = .half,
            scan_values: []i64 = &.{},
            /// nonnullWordsFor words (nonnullPlane).
            scan_nonnull: []u64 = &.{},
            scan_live: []u8 = &.{},
            scan_presence: []u64 = &.{},
            scan_zones: []i64 = &.{},
            /// Rollup memory of a non-typed slot (rollupBackingWords).
            rollup_words: []u64 = &.{},
            /// Explicitly request MVCC scan fallback with all scan spans empty.
            omit_compact_scan: bool = false,
            /// Secondary index entry hashes: one run of key_index.len slots
            /// per bound index (at most table_indexes runs; empty binds none).
            index_slots: []u32 = &.{},
            /// Up to this many logical indexes may use the version arena
            /// when their entry hashes are absent. Zero keeps hash-only admission.
            scan_index_limit: usize = 0,

            pub fn valid(self: Backing) bool {
                if (self.omit_compact_scan) {
                    if (self.scan_values.len != 0 or self.scan_nonnull.len != 0 or
                        self.scan_live.len != 0 or self.scan_presence.len != 0 or self.scan_zones.len != 0) return false;
                } else if (comptime compact_enabled) {
                    // A schema-sized slot carries its per-column arrays with
                    // its rows (RowArenas), sized for the definition's columns.
                    const columns: usize = if (comptime integral_enabled) (if (self.typed_rows) self.scan_columns else config.columns) else config.columns;
                    const scan_cells = @mulWithOverflow(self.rows.len, columns);
                    if (scan_cells[1] != 0 or self.scan_values.len < scan_cells[0] or
                        self.scan_nonnull.len < (nonnullWordsFor(self.rows.len, columns) catch return false) or
                        self.scan_live.len < self.rows.len) return false;
                    if (comptime presence_enabled) if (self.scan_presence.len < (presenceWordsFor(self.rows.len, columns) catch return false)) return false;
                    if (comptime zones_enabled) if (self.scan_zones.len < (scan_zones.words(self.rows.len, columns) orelse return false)) return false;
                }
                if (comptime integral_enabled) {
                    if (self.typed_rows) {
                        if (self.version_rows.len != 0) return false;
                        const required = @mulWithOverflow(self.integral_row_words, self.versions.len);
                        if (required[1] != 0 or self.integral_rows.len < required[0]) return false;
                    } else if (self.mixed_version_rows and self.integral_row_words == 0) return false
                    else if (self.integral_row_words != 0) {
                        const required = @mulWithOverflow(self.integral_row_words, self.versions.len);
                        if (required[1] != 0 or self.version_rows.len != 0 or self.integral_rows.len < required[0]) return false;
                    } else if (self.integral_rows.len != 0 or self.version_rows.len < self.versions.len) return false;
                } else if (comptime split_versions) {
                    if (self.version_rows.len < self.versions.len) return false;
                }
                return self.rows.len != 0 and self.rows.len <= 0x7fffffff and
                    self.versions.len > self.rows.len and self.versions.len <= 0x7fffffff and
                    self.hash_load.allows(self.row_index.len, self.rows.len) and powerOfTwo(self.row_index.len) and
                    self.hash_load.allows(self.key_index.len, self.versions.len) and powerOfTwo(self.key_index.len) and
                    self.indexRunsValid() and self.scan_index_limit <= index_capacity;
            }

            /// Words of each index run: a hash of key_index.len slots or an
            /// ordered index's node arena over every version (0: overflow).
            pub fn indexStride(self: Backing) usize {
                return indexRunWords(self.key_index.len, self.versions.len) catch 0;
            }

            fn indexRunsValid(self: Backing) bool {
                if (self.index_slots.len == 0) return true;
                const stride = self.indexStride();
                return stride != 0 and self.index_slots.len % stride == 0 and self.index_slots.len / stride <= index_capacity;
            }
        };

        fn powerOfTwo(n: usize) bool {
            return n != 0 and (n & (n - 1)) == 0;
        }

        pub const OrderState = enum { empty, one, increasing, decreasing, unordered };
        pub const OrderProof = struct { state: OrderState = .empty, last: V.Cell = .null_value };
        pub const PrimaryDirectory = struct {
            state: enum { empty, candidate, disabled } = .empty,
            base: i64 = 0,
        };

        /// Exact committed state, derived from published row transitions (not
        /// persisted). Old snapshots and transactions with own writes scan.
        /// At most 2^31-1 rows of i64 values fit comfortably in an i128 total.
        pub const ColumnSummary = struct { nonnull: i64 = 0, total: i128 = 0 };
        /// Conservative bounds over every inserted version, including pending
        /// and aborted writes. Never narrowed by deletion or reclamation.
        pub const IntegerBounds = struct { known: bool = false, low: i64 = 0, high: i64 = 0 };
        pub const Summary = struct {
            valid: bool = false,
            csn: u64 = 0,
            rows: i64 = 0,
            primary_bounds: IntegerBounds = .{},
            columns: PerColumn(ColumnSummary) = if (dynamic_schema) &.{} else @splat(.{}),
        };
        pub const SummaryGroup = struct {
            key: V.Cell = .null_value,
            rows: i64 = 0,
            /// One summary per column of the table's definition (rollup memory).
            columns: []ColumnSummary = &.{},
        };
        /// A GROUP BY synopsis of one key column. Its groups, their column
        /// summaries and its hash buckets live in the table's rollup memory
        /// (rollup_words), carved for the current definition by
        /// resetRollups; a rollup without memory is never valid.
        pub const Rollup = struct {
            valid: bool = false,
            used: usize = 0,
            groups: []SummaryGroup = &.{},
            buckets: []u32 = &.{},
        };
        pub const rollup_buckets: usize = if (config.summary_groups == 0) 0 else pow2(config.summary_groups * 2);
        /// Key columns a table keeps a rollup for, at most.
        pub const rollup_keys: usize = if (config.summary_groups == 0) 0 else @min(config.columns, config.rollup_columns);

        /// u64 words of one rollup of a table with `width` columns (with
        /// room to align its parts).
        pub fn rollupWords(width: usize) ?usize {
            return rollupWordsFor(config.summary_groups, width);
        }

        /// u64 words of one rollup of `groups` groups of a table with
        /// `width` columns.
        pub fn rollupWordsFor(groups: usize, width: usize) ?usize {
            if (comptime config.summary_groups == 0) return 0;
            const sums = math.mul(usize, groups, math.mul(usize, width, @sizeOf(ColumnSummary)) catch return null) catch return null;
            const fixed = groups * @sizeOf(SummaryGroup) + pow2(groups * 2) * @sizeOf(u32) + 3 * 16;
            const bytes = math.add(usize, sums, fixed) catch return null;
            return (bytes + 7) / 8;
        }

        /// Config.external_banks: a table's rollups share one block of the
        /// bank arena sized for the groups they hold, taken when the first
        /// group appears and moved to a block of twice the groups when one
        /// fills (up to summary_groups). When the arena cannot supply it,
        /// or only from its last eighth (kept for rows), the rollup is
        /// dropped (readers scan, results stay exact); the write never
        /// fails for it.
        pub const lazy_rollups = dynamic_banks and config.summary_groups != 0;
        /// Groups of a table's first rollup block (lazy_rollups).
        pub const rollup_first_groups: usize = if (config.summary_groups == 0) 0 else @min(config.summary_groups, 8);
        /// Summary cells (rollups x columns) each group position of a
        /// table's rollups may carry (lazy_rollups): a table wider than
        /// 128 columns keeps fewer rollups than rollup_keys, at least one.
        pub const rollup_cells: usize = rollup_keys * 128;

        /// Rollups a table of `width` columns keeps at most (lazy_rollups).
        pub fn rollupKeyLimit(width: usize) usize {
            if (comptime !lazy_rollups) return rollup_keys;
            return @max(1, @min(rollup_keys, rollup_cells / @max(width, 1)));
        }

        /// Rollups a definition keeps: its first rollup_keys columns of a
        /// supported key type.
        pub fn rollupKeyCount(columns: []const V.Column) usize {
            var count: usize = 0;
            for (columns) |column| {
                if (count == rollup_keys) break;
                if (summaryKeyType(column.data_type)) count += 1;
            }
            return count;
        }

        /// Words a definition's rollups take.
        pub fn rollupMemoryWords(columns: []const V.Column) ?usize {
            return math.mul(usize, rollupKeyCount(columns), rollupWords(columns.len) orelse return null) catch null;
        }

        /// Words of the rollup memory a slot of `config.columns` columns needs
        /// for any definition (the storage backing of non-typed slots).
        pub fn rollupBackingWords() ?usize {
            return math.mul(usize, rollup_keys, rollupWords(config.columns) orelse return null) catch null;
        }

        fn takeAligned(comptime T: type, bytes: *[]u8, count: usize) []T {
            const start = mem.alignForward(usize, @intFromPtr(bytes.ptr), @alignOf(T)) - @intFromPtr(bytes.ptr);
            const size = count * @sizeOf(T);
            const out: [*]T = @ptrCast(@alignCast(bytes.ptr + start));
            bytes.* = bytes.*[start + size ..];
            return out[0..count];
        }

        fn carveRollup(rollup: *Rollup, words: []u64, width: usize, count: usize) void {
            var bytes: []u8 = mem.sliceAsBytes(words);
            const groups = takeAligned(SummaryGroup, &bytes, count);
            const sums = takeAligned(ColumnSummary, &bytes, count * width);
            const buckets = takeAligned(u32, &bytes, pow2(count * 2));
            for (groups, 0..) |*group, index| group.* = .{ .columns = sums[index * width ..][0..width] };
            @memset(buckets, 0);
            rollup.* = .{ .valid = true, .groups = groups, .buckets = buckets };
        }

        /// Per-table constraints beyond NOT NULL and a single-column PRIMARY
        /// KEY (that one keeps Column.primary_key and the key index; a
        /// `primary` entry with one column only records its name). CHECK keeps
        /// its source text (bound per statement like a generation expression);
        /// UNIQUE and composite PRIMARY KEY list their key columns and are
        /// enforced by uniqueCheck over every version (no secondary index).
        pub const constraint_capacity: usize = config.table_constraints;
        /// Key columns of one constraint or index (Config.key_columns).
        pub const key_capacity: usize = if (config.key_columns == 0) config.columns else @min(config.key_columns, config.columns);
        /// Relations one view depends on (Config.view_dependencies).
        pub const depend_capacity: usize = if (config.view_dependencies == 0) config.tables else @min(config.view_dependencies, config.tables);
        pub const ConstraintKind = enum(u8) { check = 1, unique = 2, primary = 3, foreign = 4, exclusion = 5 };
        /// FOREIGN KEY referential actions (pg_constraint confdeltype letters).
        pub const ForeignAction = enum(u8) { no_action = 0, restrict = 1, cascade = 2, set_null = 3, set_default = 4 };
        /// EXCLUDE element operators: `=` (btree/hash equality), `&&`
        /// (overlap; ranges once a range type exists) and `-|-` (range
        /// adjacency; change-log code 3, round 19).
        pub const ExclusionOperator = enum(u8) {
            equal = 1,
            overlap = 2,
            adjacent = 3,

            pub fn text(self: ExclusionOperator) []const u8 {
                return switch (self) {
                    .equal => "=",
                    .overlap => "&&",
                    .adjacent => "-|-",
                };
            }
        };
        pub const Constraint = struct {
            kind: ConstraintKind = .check,
            name: V.Name = .{},
            /// Primary constraints use Table.primary_constraint_oid, including
            /// an implicit single-column primary key with no Constraint entry.
            oid: u32 = 0,
            nulls_not_distinct: bool = false,
            column_count: ColumnNumber = 0,
            columns: [key_capacity]ColumnNumber = @splat(0),
            expression: V.Text = .{},
            /// DEFERRABLE [INITIALLY DEFERRED] (UNIQUE, PRIMARY KEY, FOREIGN
            /// KEY, EXCLUDE): checked at COMMIT while deferred.
            deferrable: bool = false,
            initially_deferred: bool = false,
            /// FOREIGN KEY: referenced table OID and its key columns (a
            /// primary key or UNIQUE constraint of that table), MATCH SIMPLE.
            ref_oid: u32 = 0,
            ref_columns: [key_capacity]ColumnNumber = @splat(0),
            on_delete: ForeignAction = .no_action,
            on_update: ForeignAction = .no_action,
            /// EXCLUDE: operator of each key column. FOREIGN KEY: `.overlap`
            /// marks a column of ON DELETE SET NULL / SET DEFAULT (columns)
            /// (all `.equal`: no list, every key column).
            operators: [key_capacity]ExclusionOperator = @splat(.equal),
            /// ADD ... NOT VALID CHECK / FOREIGN KEY whose existing rows
            /// were not checked (pg_constraint.convalidated false) until
            /// VALIDATE CONSTRAINT (ddl-dml, wave 4).
            not_valid: bool = false,
            /// NOT ENFORCED CHECK / FOREIGN KEY: never checked
            /// (pg_constraint.conenforced and convalidated false).
            not_enforced: bool = false,
            /// FOREIGN KEY ... MATCH FULL (B11 wave 6, catalog lane): a key
            /// with some but not all columns NULL is a violation. Change-log
            /// constraint flag bit 5 (foreign keys only).
            match_full: bool = false,
            /// CHECK ... NO INHERIT (pg_constraint.connoinherit): children
            /// do not get it. Definition format 11, constraint flag bit 6.
            no_inherit: bool = false,
            /// A CHECK constraint that exists only because a parent has it
            /// (pg_constraint.conislocal false; coninhcount is derived from
            /// the current parents). Definition format 11, flag bit 7.
            inherited: bool = false,
            /// An EXCLUDE constraint that is a PRIMARY KEY ('p') or UNIQUE
            /// ('u') constraint WITHOUT OVERLAPS (PostgreSQL 18; tableddl
            /// lane): its last column is the period (operator `&&`), the
            /// others `=`. Change log: bit 4 / 5 of the first operator byte.
            period: u8 = 0,

            /// ON DELETE SET NULL / SET DEFAULT sets key column `position`.
            pub fn setsColumn(self: *const Constraint, position: usize) bool {
                var listed = false;
                for (self.operators[0..self.column_count]) |operator| listed = listed or operator == .overlap;
                return !listed or self.operators[position] == .overlap;
            }

            pub fn hasSetColumns(self: *const Constraint) bool {
                for (self.operators[0..self.column_count]) |operator| if (operator == .overlap) return true;
                return false;
            }

            pub fn keyColumns(self: *const Constraint) []const ColumnNumber {
                return self.columns[0..self.column_count];
            }

            pub fn refColumns(self: *const Constraint) []const ColumnNumber {
                return self.ref_columns[0..self.column_count];
            }

            /// A UNIQUE / PRIMARY KEY constraint's INCLUDE columns (round 4,
            /// ddl lane): kept in `expression` as a little-endian u16 per
            /// column (these kinds have no expression of their own).
            pub fn includeColumns(self: *const Constraint, out: *[key_capacity]ColumnNumber) []const ColumnNumber {
                const bytes = switch (self.kind) {
                    .unique, .primary => self.expression.slice(),
                    .exclusion => self.exclusionParts().includes,
                    else => return out[0..0],
                };
                const count = @min(bytes.len / 2, key_capacity);
                for (0..count) |position| out[position] = @intCast(@as(u16, bytes[2 * position]) | (@as(u16, bytes[2 * position + 1]) << 8));
                return out[0..count];
            }

            /// Renumbers INCLUDE column `slot` (includeColumns' order).
            pub fn setIncludeColumn(self: *Constraint, slot: usize, column: usize) void {
                const at = 2 * slot + @as(usize, if (self.kind == .exclusion) exclusion_header else 0);
                const number: u16 = @intCast(column);
                self.expression.bytes[at] = @truncate(number);
                self.expression.bytes[at + 1] = @truncate(number >> 8);
            }

            /// An EXCLUDE constraint's index definition (round 20), kept in
            /// `expression`: the access method (index_catalog.Method + 1,
            /// 0x80: hash), the INCLUDE count, the expressions' length (u16),
            /// the INCLUDE columns (a u16 each), the expression elements'
            /// texts (NUL-separated, a key column `expression_key` each) and
            /// the WHERE predicate's text. Empty (a definition logged before
            /// round 20, a WITHOUT OVERLAPS key): gist over plain columns.
            pub const ExclusionParts = struct {
                method: u8 = 2,
                hash: bool = false,
                includes: []const u8 = "",
                expressions: []const u8 = "",
                predicate: []const u8 = "",

                /// Neither expressions nor a predicate: the check compares
                /// stored columns only.
                pub fn plain(self: *const ExclusionParts) bool {
                    return self.expressions.len == 0 and self.predicate.len == 0;
                }

                pub fn same(self: *const ExclusionParts, other: *const ExclusionParts) bool {
                    return self.method == other.method and self.hash == other.hash and
                        mem.eql(u8, self.expressions, other.expressions) and mem.eql(u8, self.predicate, other.predicate);
                }
            };
            const exclusion_header = 4;

            pub fn exclusionParts(self: *const Constraint) ExclusionParts {
                if (self.kind != .exclusion or self.period != 0) return .{};
                return parseExclusion(self.expression.slice()) orelse .{};
            }

            fn parseExclusion(text: []const u8) ?ExclusionParts {
                if (text.len < exclusion_header or text[0] & 0x7f == 0) return null;
                const included = @as(usize, text[1]) * 2;
                const written = @as(usize, text[2]) | (@as(usize, text[3]) << 8);
                const rest = text[exclusion_header..];
                if (included + written > rest.len) return null;
                return .{ .method = (text[0] & 0x7f) - 1, .hash = text[0] & 0x80 != 0, .includes = rest[0..included], .expressions = rest[included..][0..written], .predicate = rest[included + written ..] };
            }

            /// Stores the index definition; TextCapacity when it does not fit.
            pub fn setExclusion(self: *Constraint, parts: *const ExclusionParts) Error!void {
                const length = exclusion_header + parts.includes.len + parts.expressions.len + parts.predicate.len;
                // The parts may stand in this very text.
                var out: V.Text = .{};
                if (length > config.text_bytes or parts.expressions.len > 0xffff) return error.TextCapacity;
                out.bytes[0] = (parts.method + 1) | @as(u8, if (parts.hash) 0x80 else 0);
                out.bytes[1] = @intCast(parts.includes.len / 2);
                out.bytes[2] = @truncate(parts.expressions.len);
                out.bytes[3] = @truncate(parts.expressions.len >> 8);
                var at: usize = exclusion_header;
                for ([_][]const u8{ parts.includes, parts.expressions, parts.predicate }) |piece| {
                    @memcpy(out.bytes[at..][0..piece.len], piece);
                    at += piece.len;
                }
                out.len = @intCast(length);
                self.expression = out;
            }

            /// Whether a logged EXCLUDE text is well formed over a table of
            /// `column_count` columns: one expression per expression key.
            pub fn validExclusion(self: *const Constraint, column_count: usize) bool {
                var wanted: usize = 0;
                for (self.keyColumns()) |column| wanted += @intFromBool(column == expression_key);
                if (self.expression.len == 0) return wanted == 0;
                const parts = (if (self.period != 0) null else parseExclusion(self.expression.slice())) orelse return false;
                if (parts.method >= 5 or (parts.hash and parts.method != 0)) return false;
                if (parts.includes.len / 2 + self.column_count > key_capacity) return false;
                var position: usize = 0;
                while (position < parts.includes.len) : (position += 2) {
                    if ((@as(usize, parts.includes[position]) | (@as(usize, parts.includes[position + 1]) << 8)) >= column_count) return false;
                }
                var written: usize = if (parts.expressions.len == 0) 0 else 1;
                for (parts.expressions) |byte| written += @intFromBool(byte == 0);
                return written == wanted;
            }
        };

        /// Secondary indexes per table and entries per index (types.Config).
        /// Inline storage keeps index_slot_capacity slots per index in the
        /// table. External storage binds Table.index_slots (Backing): each
        /// bound index owns key_index.len slots, the primary-key index's
        /// size (>= 2 x the table's runtime versions), so its entries cover
        /// every version and never cap a table that has version room.
        pub const index_capacity: usize = config.table_indexes;
        pub const index_entry_capacity: usize = if (config.index_entries != 0) config.index_entries else if (config.external_storage) 0 else versions_capacity;
        pub const index_slot_capacity: usize = if (index_entry_capacity == 0 or index_capacity == 0) 0 else pow2(index_entry_capacity * 2);
        /// Words of one inline index run: a hash index uses its first
        /// index_slot_capacity slots, an ordered index the whole run as its
        /// node arena (B11 wave 5).
        pub const index_run_capacity: usize = if (index_slot_capacity == 0) 0 else @max(index_slot_capacity, treeWordsOf(index_entry_capacity));
        /// Whether any table can hold a secondary index entry.
        pub const index_storage: bool = index_capacity != 0 and (config.external_storage or index_slot_capacity != 0);
        /// Indexes per table that Database.bindMemory carves (external only).
        pub const bound_indexes: usize = if (config.external_storage) config.external_indexes else 0;
        pub const IndexSlots = if (config.external_storage) []u32 else [index_capacity][index_run_capacity]u32;

        // ---- ordered (btree) index sizing (B11 wave 5) ----------------------

        pub const btree_fanout: usize = config.index_fanout;
        const half_fanout: usize = btree_fanout / 2;
        /// u32 words of one tree node: count | leaf flag, next leaf, previous
        /// leaf, a spare word, then `btree_fanout` cached keys (two words
        /// each), the entry references (leaf: version; internal: child node)
        /// and the version of each entry's first leaf entry.
        pub const node_words: usize = 4 + 4 * btree_fanout;

        fn depthEntries(depth: usize) usize {
            var entries: u64 = 2;
            for (0..depth) |_| {
                entries *= half_fanout;
                if (entries > 0xffffffff) return 0xffffffff;
            }
            return @intCast(entries - 1);
        }

        /// Height limit of every ordered index: Config.index_depth, or the
        /// smallest height any addressable entry count fits.
        pub const btree_depth: usize = if (config.index_depth != 0) config.index_depth else derived: {
            @setEvalBranchQuota(100000);
            var depth: usize = 1;
            while (depthEntries(depth) < 0x7fffffff) depth += 1;
            break :derived depth;
        };
        /// Entries an ordered index can hold within btree_depth: a tree of
        /// height h + 1 holds at least 2 x (fanout / 2)^h entries.
        pub const btree_entries: usize = depthEntries(btree_depth);
        comptime {
            if (btree_fanout < 8 or btree_fanout > 1024 or btree_fanout % 2 != 0) @compileError("index_fanout must be even and between 8 and 1024");
            if (btree_depth > 64) @compileError("index_depth exceeds 64");
        }

        /// Nodes of a tree of `entries` entries in the worst case (every
        /// non-root node half full).
        pub fn treeNodes(entries: usize) usize {
            var level: usize = @max(1, (entries + half_fanout - 1) / half_fanout);
            var total = level;
            while (level > 1) {
                level = (level + half_fanout - 1) / half_fanout;
                total += level;
            }
            return total;
        }

        fn treeWordsOf(entries: usize) usize {
            @setEvalBranchQuota(100000);
            return (1 + treeNodes(@min(entries, btree_entries))) * node_words;
        }

        /// u32 words of an ordered index's node arena (its metadata node
        /// included) for `entries` entries.
        pub fn treeWords(entries: usize) Error!usize {
            const nodes = 1 + treeNodes(@min(entries, btree_entries));
            const words = @mulWithOverflow(nodes, node_words);
            if (words[1] != 0) return error.InvalidParameterValue;
            return words[0];
        }

        /// Words of one external index run: a hash of `key_slots` slots or
        /// the node arena of a tree over `versions` entries.
        pub fn indexRunWords(key_slots: usize, versions: usize) Error!usize {
            return @max(key_slots, try treeWords(versions));
        }
        comptime {
            if (config.external_storage and config.index_entries != 0) @compileError("index_entries sizes inline index storage; external_storage binds index slots (external_indexes)");
            if (!config.external_storage and config.external_indexes != 0) @compileError("external_indexes requires external_storage");
            if (config.external_indexes > config.table_indexes) @compileError("external_indexes exceeds table_indexes");
        }
        /// Key element that is an expression (its text is in `expressions`).
        pub const expression_key: ColumnNumber = math.maxInt(ColumnNumber);
        /// Compiled expression elements of ordered indexes (B11 wave 6).
        pub const Keys = KeyPrograms;

        /// CREATE [UNIQUE] INDEX stores the key elements, INCLUDE columns and
        /// partial predicate. A btree index (the default) keeps a B+tree of
        /// version references in its run; a USING hash index keeps hash
        /// entries (version + 1 under its plain keys). Both validate
        /// visibility on probes. Scanned indexes use the same version
        /// arena. Expression elements and predicates are definitions bound
        /// per statement; unique indexes use plain columns only.
        pub const Index = struct {
            oid: u32 = 0,
            name: V.Name = .{},
            unique: bool = false,
            nulls_not_distinct: bool = false,
            key_count: ColumnNumber = 0,
            keys: [key_capacity]ColumnNumber = @splat(0),
            /// DESC per key element (bit 0) and NULLS FIRST (bit 1), and
            /// image_option for a record_image_ops element.
            options: [key_capacity]u8 = @splat(0),
            include_count: ColumnNumber = 0,
            includes: [key_capacity]ColumnNumber = @splat(0),
            /// Expression elements' source texts in key order, NUL-separated.
            expressions: V.Text = .{},
            /// Partial-index WHERE source text (empty: none).
            predicate: V.Text = .{},
            /// USING hash (change-log index flag 4). Every other index,
            /// including definitions logged before access methods were
            /// recorded, is an ordered (btree) index.
            hash: bool = false,
            /// The expression elements compiled to an index-key program (B11
            /// wave 6, index_key.sig): when ready, an ordered index orders
            /// them by value. Derived from `expressions` by the engine
            /// whenever a definition is installed; never logged.
            program: KeyPrograms.Program = .{},
            /// Access method (B11 wave 7, functions lane): 0 btree (hash per
            /// `hash`), else an index_catalog.Method whose definition is
            /// catalog-only (no entries; never planned).
            method: u8 = 0,
            /// Non-default operator class per key element
            /// (index_catalog.Opclass; 0: the type's default).
            opclasses: [key_capacity]u8 = @splat(0),

            /// `method` bit of an index a failed CREATE INDEX / REINDEX
            /// CONCURRENTLY left behind (indisvalid and indisready false):
            /// a definition without entries, neither planned nor enforced,
            /// until REINDEX builds it.
            pub const invalid_bit: u8 = 8;

            /// `options` bit of a record_image_ops element: its composite
            /// values are keys by their bytes. Derived from the operator
            /// class (setOptions); neither logged nor shown.
            pub const image_option: u8 = 4;
            /// The options PostgreSQL has (pg_index.indoption).
            pub const shown_options: u8 = 3;

            /// Element `i`'s DESC / NULLS FIRST bits, with image_option as
            /// its operator class says.
            pub fn setOptions(self: *Index, i: usize, shown: u8) void {
                const image = self.opclasses[i] == @intFromEnum(index_catalog.Opclass.record_image);
                self.options[i] = shown | (if (image) image_option else 0);
            }

            /// Whether element `i` orders by bytes: no comparison, ORDER BY
            /// or min / max, all of record_ops, can use it.
            pub fn imageElement(self: *const Index, i: usize) bool {
                return self.options[i] & image_option != 0;
            }

            /// Whether some element orders by bytes: the index's keys being
            /// unique says nothing about equality of its columns.
            pub fn imageKeys(self: *const Index) bool {
                for (self.options[0..self.key_count]) |option| if (option & image_option != 0) return true;
                return false;
            }

            /// A catalog-only index (gin, gist, brin, spgist, or invalid).
            pub fn catalogOnly(self: *const Index) bool {
                return self.method != 0;
            }

            pub fn invalid(self: *const Index) bool {
                return self.method & invalid_bit != 0;
            }

            /// The access method alone (index_catalog.Method).
            pub fn accessMethod(self: *const Index) u8 {
                return self.method & ~invalid_bit;
            }

            /// A unique index writes are checked against.
            pub fn enforced(self: *const Index) bool {
                return self.unique and !self.invalid();
            }

            pub fn keyColumns(self: *const Index) []const ColumnNumber {
                return self.keys[0..self.key_count];
            }

            /// Whether the tree orders the expression elements by value.
            pub fn ordersExpressions(self: *const Index) bool {
                return self.program.ready();
            }
        };

        /// Ordinal of key element `element` among the expression elements.
        fn expressionOrdinal(index: *const Index, element: usize) usize {
            var ordinal: usize = 0;
            for (index.keys[0..element]) |column| {
                if (column == expression_key) ordinal += 1;
            }
            return ordinal;
        }

        /// The expression element values of an ordered index for one row
        /// (zero values when it orders none); errors propagate.
        pub fn expressionValues(index: *const Index, cells: []const V.Cell, out: *[KeyPrograms.element_capacity]V.Cell) Error!usize {
            if (!index.ordersExpressions()) return 0;
            for (0..index.program.elements) |element| out[element] = try KeyPrograms.eval(&index.program, element, cells);
            return index.program.elements;
        }

        /// PARTITION BY strategy of a partitioned table ('p') and the bound
        /// of a partition (`parent` != 0 with a bound). A sub-partitioned
        /// partition has both (regression round 2, partitioning lane).
        pub const PartitionStrategy = enum(u8) { none = 0, range = 1, list = 2, hash = 3 };
        pub const PartitionBound = enum(u8) { none = 0, range = 1, list = 2, default = 3, hash = 4 };
        /// Key elements of one partition key (PostgreSQL allows 32; more
        /// here is ProgramLimitExceeded at CREATE TABLE).
        pub const partition_keys: usize = 4;
        /// Values of one bound: LIST values, or a RANGE bound's lower then
        /// upper datums (2 x key elements).
        pub const partition_values: usize = 255;
        pub const PartitionBounds = partition_key.Bounds(config);
        pub const Partition = struct {
            strategy: PartitionStrategy = .none,
            /// Key elements: a column, or expression_key (its text is the
            /// next of `expressions`, its value the next program element).
            key_count: u8 = 0,
            keys: [partition_keys]ColumnNumber = @splat(0),
            /// Each element's type, collation OID (0: the type's default)
            /// and operator class OID (0: the type's default class).
            key_types: [partition_keys]types.DataType = @splat(.integer),
            collations: [partition_keys]u32 = @splat(0),
            opclasses: [partition_keys]u32 = @splat(0),
            /// Expression elements' source texts in key order, NUL-separated.
            expressions: V.Text = .{},
            /// The expression elements compiled (index_key.sig); derived
            /// from `expressions` whenever a definition is installed.
            program: KeyPrograms.Program = .{},
            bound: PartitionBound = .none,
            /// LIST: values; RANGE: 2 x key elements (lower, then upper).
            count: u8 = 0,
            /// RANGE datum kinds (partition_key.RangeKind) per position.
            kinds: [2 * partition_keys]u8 = @splat(0),
            /// HASH: WITH (MODULUS m, REMAINDER r).
            modulus: u32 = 0,
            remainder: u32 = 0,
            /// The bound values encoded (partition_key.Bounds.encode).
            data_len: u16 = 0,
            data: [config.partition_bound_bytes]u8 = @splat(0),

            pub fn keyColumns(self: *const Partition) []const ColumnNumber {
                return self.keys[0..self.key_count];
            }

            /// Bound value `position` (decoded).
            pub fn value(self: *const Partition, position: usize) V.Cell {
                var at: usize = 0;
                var index: usize = 0;
                while (index < position) : (index += 1) _ = PartitionBounds.decode(&self.data, &at);
                return PartitionBounds.decode(&self.data, &at);
            }

            /// All bound values decoded (count of them).
            pub fn values(self: *const Partition, out: []V.Cell) usize {
                var at: usize = 0;
                const n = @min(out.len, self.count);
                for (out[0..n]) |*cell| cell.* = PartitionBounds.decode(&self.data, &at);
                return n;
            }

            /// Appends a bound value (54000 when it does not fit).
            pub fn push(self: *Partition, cell: *const V.Cell) Error!void {
                if (self.count == partition_values or !PartitionBounds.encode(&self.data, &self.data_len, cell)) return error.ProgramLimitExceeded;
                self.count += 1;
            }

            /// Drops the bound (DETACH PARTITION, NO INHERIT).
            pub fn clearBound(self: *Partition) void {
                self.bound = .none;
                self.count = 0;
                self.kinds = @splat(0);
                self.modulus = 0;
                self.remainder = 0;
                self.data_len = 0;
            }

            /// Copies another partition's bound part (ATTACH PARTITION).
            pub fn setBound(self: *Partition, other: *const Partition) void {
                self.bound = other.bound;
                self.count = other.count;
                self.kinds = other.kinds;
                self.modulus = other.modulus;
                self.remainder = other.remainder;
                self.data_len = other.data_len;
                self.data = other.data;
            }

            /// Whether key element `element` is the column `column` (or an
            /// expression reading it: see keyUsesColumn in the binder).
            pub fn keyHasColumn(self: *const Partition, column: usize) bool {
                for (self.keyColumns()) |key| if (key != expression_key and key == column) return true;
                return false;
            }
        };

        /// The key values of a row of a partitioned table (its column and
        /// expression elements, in key order).
        pub fn partitionKeyValues(partition: *const Partition, cells: []const V.Cell, out: *[partition_keys]V.Cell) Error!usize {
            var element: usize = 0;
            for (partition.keyColumns(), 0..) |column, position| {
                if (column == expression_key) {
                    if (!partition.program.ready() or element >= partition.program.elements) return error.UnsupportedStatement;
                    out[position] = try KeyPrograms.eval(&partition.program, element, cells);
                    element += 1;
                } else out[position] = cells[column];
            }
            return partition.key_count;
        }

        /// compute_partition_hash_value: the row hash of key values (NULL
        /// elements are skipped). Null when an element's type has no
        /// default hash support here.
        pub fn partitionRowHash(parent: *const Partition, key: []const V.Cell) ?u64 {
            var row: u64 = 0;
            for (key, 0..) |*cell, position| {
                if (cell.* == .null_value) continue;
                const hash = PartitionBounds.hashCell(cell, parent.key_types[position], partition_key.hash_partition_seed) orelse return null;
                row = partition_key.hashCombine64(row, hash);
            }
            return row;
        }

        const ScanHint = struct { slot: u32 align(64) = 0 };

        pub const Table = struct {
            live: bool = false,
            pending_create: bool = false,
            pending_late_primary: bool = false,
            pending_drop: bool = false,
            dead_csn: u64 = 0,
            oid: u32 = 0,
            name: V.Name = .{},
            column_count: usize = 0,
            columns: PerColumn(V.Column) = if (dynamic_schema) &.{} else @splat(.{}),
            /// The definition block (dynamic_schema): columns and per-column
            /// state carved from it, taken from `schema_arena` by
            /// prepareTypedRows / redefine and returned by releaseTypedRows.
            schema_block: if (dynamic_schema) []u64 else void = if (dynamic_schema) &.{} else {},
            /// The constraint list's own block once growConstraints moved it
            /// out of the definition block.
            constraint_block: if (dynamic_schema) []u64 else void = if (dynamic_schema) &.{} else {},
            /// The per-column part of the ALTER that made this slot's table
            /// (Database.AlterRecord), carved with its definition.
            alter_parts: if (dynamic_schema) AlterParts else void = if (dynamic_schema) .{} else {},
            schema_arena: if (dynamic_schema) ?*SchemaArena else void = if (dynamic_schema) null else {},
            /// Schema OID (cat_namespaces); public unless created in a schema.
            namespace: u32 = 2200,
            primary_constraint_oid: u32 = 0,
            /// Zero retains the legacy table OID + 1 identity.
            primary_index_oid: u32 = 0,
            constraint_count: usize = 0,
            /// With external_schema both lists (full capacity) are carved
            /// from the definition block, so a slot without a table holds
            /// neither.
            constraints: if (dynamic_schema) []Constraint else [constraint_capacity]Constraint = if (dynamic_schema) &.{} else @splat(.{}),
            /// pg_class relkind: 'r' table, 'v' view, 'm' materialized view,
            /// 'p' partitioned table (views and partitioned tables hold no rows).
            relkind: u8 = 'r',
            /// Logical indexes and the backed prefix of their entry hashes.
            index_count: usize = 0,
            indexes: if (dynamic_schema) []Index else [index_capacity]Index = if (dynamic_schema) &.{} else @splat(.{}),
            index_slots: IndexSlots = if (config.external_storage) &.{} else @splat(@splat(0)),
            scan_index_limit: if (config.external_storage) usize else void = if (config.external_storage) 0 else {},
            /// Words of each bound index run (Backing.indexStride).
            index_stride: if (config.external_storage) usize else void = if (config.external_storage) 0 else {},
            /// View / materialized view defining query (SELECT text); a
            /// table's dropped columns (dropped_columns.sig), if any.
            query: if (dynamic_schema) StoredText else QueryText = .{},
            /// A materialized view created WITH NO DATA is unpopulated.
            populated: bool = true,
            /// A view's WITH CHECK OPTION (F311-04, F751, B11 wave 5): 0
            /// none, 1 LOCAL, 2 CASCADED. Durable as change-log op 115.
            check_option: u8 = 0,
            /// A temporary table's ON COMMIT action (F531, B11 wave 5): 0
            /// PRESERVE ROWS, 1 DELETE ROWS, 2 DROP. Never durable.
            on_commit: u8 = 0,
            /// View options security_barrier and security_invoker (view_*
            /// bits below; B11 wave 6, change-log op 125).
            view_flags: u8 = 0,
            /// PostgreSQL heap layout facts for TABLESAMPLE and join-order
            /// estimates: bits 0-6 the fillfactor storage parameter, bit 7
            /// set once VACUUM or ANALYZE recorded the row count. Never
            /// durable (rebuilt from the reloptions; statistics reset).
            heap_layout: u8 = 100,
            /// OIDs of the relations a view reads (DROP dependency checks).
            depend_count: usize = 0,
            depends: [depend_capacity]u32 = @splat(0),
            /// INHERITS / PARTITION OF parent table OID (0: none).
            parent: u32 = 0,
            /// INHERITS parents after the first, in declaration order
            /// (pg_inherits.inhseqno 2...). Definition format 11.
            more_parents: [more_parent_capacity]u32 = @splat(0),
            more_parent_count: u8 = 0,
            /// pg_inherits.inhseqno of each parent when it is not its
            /// position + 1 (0: position + 1; NO INHERIT keeps the others').
            parent_seqnos: [1 + more_parent_capacity]u8 = @splat(0),
            partition: Partition = .{},
            primary_column: ?usize = null,
            primary_directory: PrimaryDirectory = .{},
            /// Conservative strict non-NULL order over physical row slots.
            /// Updates/aborts may discard a proof, never invent one. Not persisted.
            column_order: PerColumn(OrderProof) = if (dynamic_schema) &.{} else @splat(.{}),
            summary: Summary = .{},
            /// Conservative bounds on integer cells and DATE day numbers.
            integer_bounds: PerColumn(IntegerBounds) = if (dynamic_schema) &.{} else @splat(.{}),
            rollups: PerColumn(Rollup) = if (dynamic_schema) &.{} else @splat(.{}),
            /// Memory of the rollups (resetRollups carves it): a typed slot's
            /// share of its block, or the storage backing's.
            rollup_words: []u64 = &.{},
            rollup_static: if (!config.external_storage and config.summary_groups != 0) [rollupBackingWords().?]u64 else void =
                if (!config.external_storage and config.summary_groups != 0) undefined else {},
            /// Groups each rollup of rollup_words holds (lazy_rollups; 0:
            /// no block yet).
            rollup_capacity: if (lazy_rollups) usize else void = if (lazy_rollups) 0 else {},
            // TRUNCATE replaces the relation's contents even for older
            // snapshots that did not already lock the table.
            truncate_csn: u64 = 0,
            pending_truncate: Truncation = .{},
            next_rowid: u64 = 0,
            row_generation: u32 = 0,
            row_high: usize = 0,
            row_used: usize = 0,
            /// Freed row slots below row_high (PERF-12): slot + 1 of the
            /// most recently freed, 0 when none. A free slot's `rowid`
            /// links to the next. Slots are reused only once the directory
            /// is full with fewer than 1/8 of them free (reusesFreeSlot), so
            /// ordinary inserts still append.
            row_free: u32 = 0,
            version_high: usize = 0,
            version_used: usize = 0,
            version_free: u32 = 0,
            /// Column-major committed values. Every element below scan_high is
            /// initialized, including directory holes and unsupported columns.
            /// Integer values and exact DATE day counts occupy i64 lanes; a
            /// reader reconstructs the declared Cell tag before evaluation.
            scan_high: usize = 0,
            scan_values: []i64 = &.{},
            /// Non-NULL bits, one plane per column (nonnullPlane).
            scan_nonnull: []u64 = &.{},
            scan_live: []u8 = &.{},
            scan_presence: []u64 = &.{},
            /// Value hull per zone and column (scan_zones.sig).
            scan_zones: []i64 = &.{},
            /// Narrow encoding of each column's region of scan_values (ScanCodec).
            scan_codec: PerColumn(ScanCodec) = if (dynamic_schema) &.{} else @splat(.{}),
            rows: if (config.external_storage) []RowSlot else [config.rows_per_table]RowSlot = if (config.external_storage) &.{} else @splat(.{}),
            versions: if (config.external_storage) []Version else [versions_capacity]Version = if (config.external_storage) &.{} else @splat(.{}),
            version_rows: if (split_versions) []VersionRow else void = if (split_versions) &.{} else {},
            integral_rows: if (integral_enabled) []u64 else void = if (integral_enabled) &.{} else {},
            integral_row_words: if (integral_enabled) usize else void = if (integral_enabled) 0 else {},
            mixed_version_rows: if (integral_enabled) bool else void = if (integral_enabled) false else {},
            integral_layout: if (integral_enabled) StoredLayout else void = if (integral_enabled) .{} else {},
            /// Schema-sized typed slot (Backing.typed_rows) and its memory source.
            typed_rows: if (integral_enabled) bool else void = if (integral_enabled) false else {},
            row_arenas: if (integral_enabled) ?*const RowArenas else void = if (integral_enabled) null else {},
            /// Columns of the per-column scan arrays: the compiled width, or a
            /// schema-sized slot's definition (0 while it holds no table).
            scan_columns: usize = config.columns,
            /// A schema-sized slot keeps a compact scan projection.
            scan_wanted: bool = false,
            row_index: if (config.external_storage) []u32 else [row_index_capacity]u32 = if (config.external_storage) &.{} else @splat(0),
            key_index: if (config.external_storage) []u32 else [key_index_capacity]u32 = if (config.external_storage) &.{} else @splat(0),
            /// Config.external_banks: the pool the slot takes its storage
            /// from, the block holding its rows, versions and row/key indexes,
            /// the block of its index runs, and the size the next prepareBank
            /// takes (planBank; zero fields use the pool's policy).
            bank_pool: if (dynamic_banks) ?*BankPool else void = if (dynamic_banks) null else {},
            bank_block: if (dynamic_banks) []u64 else void = if (dynamic_banks) &.{} else {},
            run_block: if (dynamic_banks) []u64 else void = if (dynamic_banks) &.{} else {},
            bank_plan: if (dynamic_banks) BankPlan else void = if (dynamic_banks) .{} else {},
            /// Advisory position on its own cache line, outside the row directory.
            seqscan_hint: ScanHint = .{},
        };

        const seqscan_grain: usize = 256;

        pub fn supportsSynchronizedScan(table: *const Table) bool {
            return config.synchronized_scan_rows != 0 and table.row_high >= config.synchronized_scan_rows and
                table.row_high > seqscan_grain and table.row_high <= 0xffffffff and
                (table.relkind == 'r' or table.relkind == 'm') and !table.pending_create and table.pending_truncate.owner.epoch == 0;
        }

        /// Each cursor fixes its own physical range and wraps at most once.
        /// Readers share only an advisory location through relaxed atomics.
        pub const PhysicalScan = struct {
            high: usize,
            start: usize,
            next_slot: usize,
            left: usize,
            shared: bool,

            pub const Range = struct { start: usize, end: usize };

            pub fn init(table: *const Table, enabled: bool) PhysicalScan {
                const shared = enabled and supportsSynchronizedScan(table);
                const hint = if (shared) @atomicLoad(u32, &table.seqscan_hint.slot, .monotonic) else 0;
                const start = if (hint < table.row_high) hint else 0;
                return .{ .high = table.row_high, .start = start, .next_slot = start, .left = table.row_high, .shared = shared };
            }

            fn report(table: *const Table, slot: usize) void {
                const writable: *Table = @constCast(table);
                const next_hint: u32 = @intCast(slot);
                if (@atomicLoad(u32, &writable.seqscan_hint.slot, .monotonic) != next_hint) {
                    @atomicStore(u32, &writable.seqscan_hint.slot, next_hint, .monotonic);
                }
            }

            pub fn next(self: *PhysicalScan, table: *const Table, max_rows: usize) ?Range {
                if (self.left == 0) {
                    if (self.shared) {
                        report(table, self.start);
                        self.shared = false;
                    }
                    return null;
                }
                const start = self.next_slot;
                const limit = if (self.shared) @min(max_rows, seqscan_grain - start % seqscan_grain) else max_rows;
                const count = @min(@min(self.left, self.high - start), limit);
                if (self.shared and start % seqscan_grain == 0) report(table, start);
                self.left -= count;
                const end = start + count;
                self.next_slot = if (end == self.high) 0 else end;
                return .{ .start = start, .end = end };
            }
        };

        /// A bound physical bank, independent of catalog and MVCC metadata.
        pub fn backingOf(table: *const Table) Backing {
            if (comptime !config.external_storage) @compileError("backingOf requires external storage");
            return .{
                .rows = table.rows,
                .versions = table.versions,
                .version_rows = if (comptime split_versions) table.version_rows else {},
                .integral_rows = if (comptime integral_enabled) table.integral_rows else {},
                .integral_row_words = if (comptime integral_enabled) table.integral_row_words else {},
                .mixed_version_rows = if (comptime integral_enabled) table.mixed_version_rows else {},
                .typed_rows = if (comptime integral_enabled) table.typed_rows else {},
                .scan_columns = table.scan_columns,
                .omit_compact_scan = !table.scan_wanted,
                .row_index = table.row_index,
                .key_index = table.key_index,
                .scan_values = table.scan_values,
                .scan_nonnull = table.scan_nonnull,
                .scan_live = table.scan_live,
                .scan_presence = table.scan_presence,
                .scan_zones = table.scan_zones,
                .rollup_words = if (comptime integral_enabled) (if (table.typed_rows) &.{} else table.rollup_words) else table.rollup_words,
                .index_slots = table.index_slots,
                .scan_index_limit = table.scan_index_limit,
            };
        }

        /// The caller has validated each bank and its disjoint ownership.
        pub fn bindBacking(table: *Table, backing: Backing) void {
            if (comptime !config.external_storage) @compileError("bindBacking requires external storage");
            table.rows = backing.rows;
            table.versions = backing.versions;
            if (comptime split_versions) table.version_rows = backing.version_rows;
            if (comptime integral_enabled) {
                table.integral_rows = backing.integral_rows;
                table.integral_row_words = backing.integral_row_words;
                table.mixed_version_rows = backing.mixed_version_rows;
                table.typed_rows = backing.typed_rows;
            }
            table.scan_columns = backing.scan_columns;
            table.scan_wanted = !backing.omit_compact_scan;
            table.row_index = backing.row_index;
            table.key_index = backing.key_index;
            table.scan_values = backing.scan_values;
            table.scan_nonnull = backing.scan_nonnull;
            table.scan_live = backing.scan_live;
            table.scan_presence = backing.scan_presence;
            table.scan_zones = backing.scan_zones;
            table.rollup_words = backing.rollup_words;
            @memset(table.rollups[0..], .{});
            table.index_slots = backing.index_slots;
            table.scan_index_limit = backing.scan_index_limit;
            table.index_stride = backing.indexStride();
        }

        /// A table every committed reader can see (created and not dropped).
        pub fn committedTable(table: *const Table) bool {
            return table.live and !table.pending_create and table.dead_csn == 0;
        }

        /// The PRIMARY KEY constraint entry (named or composite), if any.
        pub fn primaryConstraint(table: *const Table) ?usize {
            for (table.constraints[0..table.constraint_count], 0..) |*constraint, index| {
                if (constraint.kind == .primary) return index;
            }
            return null;
        }

        /// A table with a primary key owns the next OID for its index.
        pub fn keyed(table: *const Table) bool {
            return table.primary_column != null or primaryConstraint(table) != null;
        }

        /// OIDs a table definition owns: itself and its primary-key index.
        pub fn primaryIndexAlias(table_oid: u32, has_key: bool, explicit_oid: u32) u32 {
            if (!has_key) return 0;
            return if (explicit_oid == 0) table_oid + 1 else explicit_oid;
        }

        pub fn primaryIndexOid(table: *const Table) u32 {
            return primaryIndexAlias(table.oid, keyed(table), table.primary_index_oid);
        }

        /// Contiguous allocation width. An explicit primary alias is separate.
        pub fn oidWidth(table: *const Table) u32 {
            return 1 + @as(u32, @intFromBool(keyed(table) and table.primary_index_oid == 0));
        }

        fn observeBounds(bounds: *IntegerBounds, cell: *const V.Cell) void {
            const value: i64 = switch (cell.*) {
                .integer => cell.integer,
                .date => cell.date,
                else => return,
            };
            if (!bounds.known) {
                // Readers copy the bounds: the range is in place before
                // they can see it marked known.
                bounds.low = value;
                bounds.high = value;
                exclusive.publishWord(bool, &bounds.known, true);
            } else {
                bounds.low = @min(bounds.low, value);
                bounds.high = @max(bounds.high, value);
            }
        }

        /// Conservative hints recomputed from every allocated version after
        /// a relayout: value bounds, no order proof, no dense key directory.
        pub fn rebuildHints(table: *Table) void {
            exclusive.require();
            var row_scratch: VersionRowScratch = undefined;
            @memset(table.integer_bounds[0..], .{});
            for (table.versions[0..table.version_high], 0..) |*version, index| {
                if (version.rowLink() == 0) continue;
                for (versionValues(table, index, &row_scratch), table.integer_bounds[0..table.column_count]) |*cell, *bounds| {
                    observeBounds(bounds, cell);
                }
            }
            @memset(table.column_order[0..], .{ .state = .unordered });
            table.primary_directory.state = .disabled;
        }

        /// Rebuilds the row and key indexes from the directory and arena.
        fn rebuildIndexes(table: *Table) void {
            exclusive.require();
            @memset(table.row_index[0..], 0);
            for (0..table.row_high) |slot| if (table.rows[slot].newest != 0) indexRow(table, @intCast(slot));
            if (table.primary_column != null) {
                @memset(table.key_index[0..], 0);
                for (0..table.version_high) |version| {
                    if (table.versions[version].rowLink() != 0) indexKeyOnly(table, @intCast(version));
                }
            }
            rebuildSecondary(table);
        }

        /// Relation-level definition beyond columns and constraints: kind,
        /// secondary indexes, view query and dependencies, inheritance and
        /// partitioning. Copied whole by CREATE, ALTER and replay.
        pub const Extras = struct {
            relkind: u8 = 'r',
            index_count: usize = 0,
            indexes: [index_capacity]Index = @splat(.{}),
            query: QueryText = .{},
            populated: bool = true,
            depend_count: usize = 0,
            depends: [depend_capacity]u32 = @splat(0),
            parent: u32 = 0,
            more_parents: [more_parent_capacity]u32 = @splat(0),
            more_parent_count: u8 = 0,
            parent_seqnos: [1 + more_parent_capacity]u8 = @splat(0),
            partition: Partition = .{},
            check_option: u8 = 0,
            on_commit: u8 = 0,
            view_flags: u8 = 0,
            reloptions: RelOptions = .{},
        };

        /// pg_class.reloptions of a table: "name=value" items in written
        /// order, each ended by a zero byte.
        pub const RelOptions = struct {
            bytes: [reloptions_capacity]u8 = @splat(0),
            len: u8 = 0,

            pub fn slice(self: *const RelOptions) []const u8 {
                return self.bytes[0..self.len];
            }
        };
        pub const reloptions_capacity: usize = 120;

        /// The storage parameters of the tables that have them, by table
        /// OID (Database.rel_options): kept out of Table so slots without
        /// them cost nothing.
        pub const RelOptionPool = struct {
            oids: [rel_option_tables]u32 = @splat(0),
            items: [rel_option_tables]RelOptions = @splat(.{}),

            pub fn find(self: *const RelOptionPool, oid: u32) []const u8 {
                for (self.oids, 0..) |held, at| if (oid != 0 and held == oid) return self.items[at].slice();
                return &.{};
            }

            /// Records `bytes` for `oid` (none: forgets it). Full: entries
            /// whose table `live` no longer finds are reused first.
            pub fn set(self: *RelOptionPool, oid: u32, bytes: []const u8, live: anytype) Error!void {
                if (bytes.len > reloptions_capacity) return error.InvalidChangeRecord;
                var free: ?usize = null;
                for (self.oids, 0..) |held, at| {
                    if (held == oid) {
                        free = at;
                        break;
                    }
                    if (held == 0 and free == null) free = at;
                }
                if (bytes.len == 0) {
                    if (free) |at| if (self.oids[at] == oid) {
                        self.oids[at] = 0;
                    };
                    return;
                }
                if (free == null) for (self.oids, 0..) |held, at| if (!live.has(held)) {
                    free = at;
                    break;
                };
                const at = free orelse return error.ProgramLimitExceeded;
                self.oids[at] = oid;
                @memcpy(self.items[at].bytes[0..bytes.len], bytes);
                self.items[at].len = @intCast(bytes.len);
            }
        };
        /// One entry per table slot, at most 64: a database with few table
        /// slots does not carry 64 entries (about 125 bytes each).
        pub const rel_option_tables: usize = @min(config.tables, 64);

        /// Table.view_flags bits (B11 wave 6): an option is set (it shows in
        /// reloptions) and its value.
        pub const view_barrier_set: u8 = 1;
        pub const view_barrier_on: u8 = 2;
        pub const view_invoker_set: u8 = 4;
        pub const view_invoker_on: u8 = 8;
        /// reloptions order (PostgreSQL keeps them as written): set when
        /// security_invoker precedes security_barrier.
        pub const view_invoker_first: u8 = 16;
        /// Table.view_flags of a table (never durable): some row's virtual
        /// generated column failed to compute and is stored NULL, so reads
        /// of the table compute its virtual columns (PostgreSQL raises the
        /// error when such a column is read).
        pub const virtual_errors: u8 = 128;

        /// Replay of a row: its NULL virtual column may be one that failed
        /// (the log does not say), so reads compute it.
        pub fn noteVirtualNulls(table: *Table, cells: []const V.Cell) void {
            if (table.view_flags & virtual_errors != 0) return;
            for (table.columns[0..@min(table.column_count, cells.len)], cells[0..@min(table.column_count, cells.len)]) |*column, *cell| {
                if (column.virtual and cell.* == .null_value) table.view_flags |= virtual_errors;
            }
        }

        /// INHERITS parents of one table beyond the first (PostgreSQL has
        /// no limit; inherit.sql and test_setup use up to three).
        pub const more_parent_capacity: usize = 7;

        /// Whether `table` inherits directly from (or is a partition of)
        /// the table `oid`.
        pub fn inheritsFrom(table: *const Table, oid: u32) bool {
            if (oid == 0) return false;
            if (table.parent == oid) return true;
            for (table.more_parents[0..table.more_parent_count]) |other| if (other == oid) return true;
            return false;
        }

        /// Whether foreign key `a` over columns `at` and `b` over `bt` are
        /// one definition (tryAttachPartitionForeignKey): the same key
        /// columns by name, referenced table, columns and equality, and
        /// the same deferrability, actions and match type.
        pub fn sameForeignKey(at: []const V.Column, a: *const Constraint, bt: []const V.Column, b: *const Constraint) bool {
            if (a.kind != .foreign or b.kind != .foreign) return false;
            if (a.ref_oid != b.ref_oid or a.column_count != b.column_count or a.period != b.period) return false;
            if (a.on_delete != b.on_delete or a.on_update != b.on_update or a.match_full != b.match_full) return false;
            if (a.deferrable != b.deferrable or a.initially_deferred != b.initially_deferred) return false;
            for (a.keyColumns(), b.keyColumns(), a.refColumns(), b.refColumns(), a.operators[0..a.column_count], b.operators[0..b.column_count]) |ak, bk, ar, br, ao, bo| {
                if (ar != br or ao != bo) return false;
                if (ak >= at.len or bk >= bt.len or !types.same(at[ak].name.slice(), bt[bk].name.slice())) return false;
            }
            return true;
        }

        /// A partition's index matching its partitioned table's index
        /// (CompareIndexInfo): the same access method, uniqueness, key
        /// columns by name with their options and classes, INCLUDE
        /// columns, expressions and predicate.
        pub fn sameIndex(at: []const V.Column, a: *const Index, bt: []const V.Column, b: *const Index) bool {
            if (a.unique != b.unique or a.nulls_not_distinct != b.nulls_not_distinct or a.hash != b.hash or a.accessMethod() != b.accessMethod()) return false;
            if (a.key_count != b.key_count or a.include_count != b.include_count) return false;
            for (a.keyColumns(), b.keyColumns(), a.options[0..a.key_count], b.options[0..b.key_count], a.opclasses[0..a.key_count], b.opclasses[0..b.key_count]) |ak, bk, ao, bo, ac, bc| {
                if (ao != bo or ac != bc) return false;
                if ((ak == expression_key) != (bk == expression_key)) return false;
                if (ak == expression_key) continue;
                if (ak >= at.len or bk >= bt.len or !types.same(at[ak].name.slice(), bt[bk].name.slice())) return false;
            }
            for (a.includes[0..a.include_count], b.includes[0..b.include_count]) |ak, bk| {
                if (ak >= at.len or bk >= bt.len or !types.same(at[ak].name.slice(), bt[bk].name.slice())) return false;
            }
            return mem.eql(u8, a.expressions.slice(), b.expressions.slice()) and mem.eql(u8, a.predicate.slice(), b.predicate.slice());
        }

        /// The parents of `table` in declaration order (empty: none).
        pub fn parentsOf(table: *const Table, out: *[1 + more_parent_capacity]u32) []const u32 {
            if (table.parent == 0) return out[0..0];
            out[0] = table.parent;
            for (table.more_parents[0..table.more_parent_count], 1..) |oid, at| out[at] = oid;
            return out[0 .. 1 + table.more_parent_count];
        }

        /// pg_inherits.inhseqno of the parent at `position`.
        pub fn parentSeqno(seqnos: *const [1 + more_parent_capacity]u8, position: usize) u32 {
            return if (seqnos[position] != 0) seqnos[position] else @intCast(position + 1);
        }

        pub fn extrasOf(table: *const Table) Extras {
            if (comptime dynamic_schema) {
                var out: Extras = .{ .relkind = table.relkind, .index_count = table.index_count, .indexes = indexArray(table), .populated = table.populated, .depend_count = table.depend_count, .depends = table.depends, .parent = table.parent, .more_parents = table.more_parents, .more_parent_count = table.more_parent_count, .parent_seqnos = table.parent_seqnos, .partition = table.partition, .check_option = table.check_option, .on_commit = table.on_commit, .view_flags = table.view_flags };
                @memcpy(out.query.bytes[0..table.query.len], table.query.slice());
                out.query.len = table.query.len;
                return out;
            }
            return .{ .relkind = table.relkind, .index_count = table.index_count, .indexes = table.indexes, .query = table.query, .populated = table.populated, .depend_count = table.depend_count, .depends = table.depends, .parent = table.parent, .more_parents = table.more_parents, .more_parent_count = table.more_parent_count, .parent_seqnos = table.parent_seqnos, .partition = table.partition, .check_option = table.check_option, .on_commit = table.on_commit, .view_flags = table.view_flags };
        }

        /// The dropped columns of a table (docs/SQL_COLUMN_NUMBERS.md);
        /// empty for every relation that never dropped one.
        pub fn droppedColumns(table: *const Table) []const u8 {
            return switch (table.relkind) {
                'r', 'p', 'f' => table.query.slice(),
                else => &.{},
            };
        }

        /// pg_attribute.attnum of the column at `position`. For catalog
        /// rows and binding only: rows are read by position.
        pub fn columnNumber(table: *const Table, position: usize) usize {
            const dropped = droppedColumns(table);
            return if (dropped.len == 0) position + 1 else dropped_columns.numberAt(dropped, position);
        }

        /// The position of the column numbered `number`; null for a dropped
        /// or missing one.
        pub fn columnPosition(table: *const Table, number: usize) ?usize {
            const position = dropped_columns.positionOf(droppedColumns(table), number) orelse return null;
            return if (position < table.column_count) position else null;
        }

        /// pg_class.relnatts: the columns, dropped ones included.
        pub fn attributeCount(table: *const Table) usize {
            return table.column_count + dropped_columns.count(droppedColumns(table));
        }

        /// check_attrmap_match: a row of `from` is a row of `to` as it is
        /// (every column has the same number in both, and the numbers one
        /// dropped the other dropped too, with one length and alignment).
        pub fn sameRowType(from: *const Table, to: *const Table) bool {
            const count = attributeCount(to);
            if (attributeCount(from) != count) return false;
            for (1..count + 1) |number| {
                const target = columnPosition(to, number);
                const source = columnPosition(from, number);
                if (target) |at| {
                    const other = source orelse return false;
                    if (!types.same(from.columns[other].name.slice(), to.columns[at].name.slice())) return false;
                    continue;
                }
                const gone = dropped_columns.find(droppedColumns(to), number) orelse return false;
                const also = dropped_columns.find(droppedColumns(from), number) orelse return false;
                if (gone.len != also.len or gone.alignment != also.alignment) return false;
            }
            return true;
        }

        /// Installs the extras after reset(); index entries are rebuilt by
        /// the caller (copyRelayout, redefine or rebuildSecondary).
        pub fn setExtras(table: *Table, extras: *const Extras) void {
            exclusive.require();
            table.relkind = extras.relkind;
            table.index_count = extras.index_count;
            if (comptime dynamic_schema) {
                @memset(table.indexes, .{});
                @memcpy(table.indexes[0..extras.index_count], extras.indexes[0..extras.index_count]);
            } else table.indexes = extras.indexes;
            // Empty hashes and trees for the installed indexes: external
            // memory starts uninitialized and a reused slot keeps its last
            // table's entries. Callers checked indexFits; a rebuild or copy
            // fills them.
            if (comptime index_storage) for (0..activeHashCount(table)) |which| clearIndex(table, which);
            // With external_schema the definition block was sized for the
            // text (prepareTypedRows / redefine).
            if (comptime dynamic_schema) {
                @memcpy(table.query.bytes[0..extras.query.len], extras.query.slice());
                table.query.len = extras.query.len;
            } else table.query = extras.query;
            table.populated = extras.populated;
            table.depend_count = extras.depend_count;
            table.depends = extras.depends;
            table.parent = extras.parent;
            table.more_parents = extras.more_parents;
            table.more_parent_count = extras.more_parent_count;
            table.parent_seqnos = extras.parent_seqnos;
            table.partition = extras.partition;
            table.check_option = extras.check_option;
            table.on_commit = extras.on_commit;
            table.view_flags = extras.view_flags;
        }

        /// Whether a partition's bound admits the key values `key` of its
        /// parent's key (NULL only into a DEFAULT partition or a list
        /// naming NULL; `row_hash` for a hash bound). DEFAULT admits
        /// nothing here: callers check its siblings.
        pub fn partitionContains(partition: *const Partition, key: []const V.Cell, row_hash: ?u64) bool {
            switch (partition.bound) {
                .none, .default => return false,
                .hash => {
                    const hash = row_hash orelse return false;
                    return partition.modulus != 0 and hash % partition.modulus == partition.remainder;
                },
                .range => {
                    for (key) |*cell| if (cell.* == .null_value) return false;
                    const n = key.len;
                    if (n == 0 or 2 * n != partition.count) return false;
                    var datums: [2 * partition_keys]V.Cell = undefined;
                    _ = partition.values(datums[0 .. 2 * n]);
                    if (PartitionBounds.rangeDatumCompare(datums[0..n], partition.kinds[0..n], key) > 0) return false;
                    if (PartitionBounds.rangeDatumCompare(datums[n .. 2 * n], partition.kinds[n .. 2 * n], key) <= 0) return false;
                    return true;
                },
                .list => {
                    if (key.len == 0) return false;
                    var at: usize = 0;
                    for (0..partition.count) |_| {
                        const listed = PartitionBounds.decode(&partition.data, &at);
                        if (listed == .null_value) {
                            if (key[0] == .null_value) return true;
                        } else if (key[0] != .null_value and V.compare(&key[0], &listed) == 0) return true;
                    }
                    return false;
                },
            }
        }

        /// Whether any part of the definition needs format version 3.
        pub fn extended(table: *const Table) bool {
            if (table.relkind != 'r' or table.index_count != 0 or table.parent != 0 or table.partition.strategy != .none or table.query.len != 0) return true;
            for (table.columns[0..table.column_count]) |*column| if (column.virtual) return true;
            for (table.constraints[0..table.constraint_count]) |*constraint| {
                if (constraint.kind == .foreign or constraint.kind == .exclusion or constraint.deferrable) return true;
            }
            return false;
        }

        fn secondaryHash(index: *const Index, cells: *const [config.columns]V.Cell, mask: usize) usize {
            var hash: u64 = 0x51ed2701a5b3c4d9;
            for (index.keyColumns()) |column| {
                if (column == expression_key) continue;
                const cell = &cells[column];
                const part: u64 = if (cell.* == .null_value) 0x9e3779b9 else V.hash(cell);
                hash = mix(hash ^ part);
            }
            return @intCast(hash & mask);
        }

        /// The whole storage run of secondary index `which`. Callers keep
        /// which < hashCapacity(table).
        fn runOf(table: *Table, which: usize) []u32 {
            if (comptime config.external_storage) {
                const stride = table.index_stride;
                return table.index_slots[which * stride ..][0..stride];
            }
            return table.index_slots[which][0..];
        }

        fn runConst(table: *const Table, which: usize) []const u32 {
            if (comptime config.external_storage) {
                const stride = table.index_stride;
                return table.index_slots[which * stride ..][0..stride];
            }
            return table.index_slots[which][0..];
        }

        /// Entry hash of hash index `which` (a power of two of slots at the
        /// start of its run).
        fn slotsOf(table: *Table, which: usize) []u32 {
            if (comptime config.external_storage) return runOf(table, which)[0..table.key_index.len];
            return table.index_slots[which][0..index_slot_capacity];
        }

        fn slotsConst(table: *const Table, which: usize) []const u32 {
            if (comptime config.external_storage) return runConst(table, which)[0..table.key_index.len];
            return table.index_slots[which][0..index_slot_capacity];
        }

        fn hashCapacity(table: *const Table) usize {
            if (comptime !index_storage) return 0;
            if (comptime !config.external_storage) return index_capacity;
            if (table.key_index.len == 0 or table.index_stride == 0) return 0;
            return @min(index_capacity, table.index_slots.len / table.index_stride);
        }

        fn activeHashCount(table: *const Table) usize {
            if (comptime !index_storage) return 0;
            if (comptime config.external_storage) {
                if (table.scan_index_limit != 0) return @min(table.index_count, hashCapacity(table));
            }
            return table.index_count;
        }

        /// Whether index `which` has entries (a hash or a tree); others are
        /// scanned over the version arena.
        pub fn hasIndexHash(table: *const Table, which: usize) bool {
            // A catalog-only index (B11 wave 7) holds no entries.
            return which < activeHashCount(table) and !table.indexes[which].catalogOnly();
        }

        /// Whether index `which` is an ordered index with a tree.
        pub fn hasIndexTree(table: *const Table, which: usize) bool {
            return hasIndexHash(table, which) and !table.indexes[which].hash;
        }

        /// Logical index admission, including explicitly enabled scanned indexes.
        pub fn indexLimit(table: *const Table) usize {
            // Banked tables take a run per index when it is defined.
            if (comptime dynamic_banks) return bound_indexes;
            const hashes = hashCapacity(table);
            if (comptime config.external_storage) return @max(hashes, table.scan_index_limit);
            return hashes;
        }

        /// Entries one index of this table can hold: the inline entry
        /// capacity (every version under external storage), within the
        /// ordered index height limit.
        fn entryLimit() usize {
            if (comptime config.external_storage) return btree_entries;
            return @min(index_entry_capacity, btree_entries);
        }

        /// Whether this table slot can carry `count` secondary indexes over
        /// `versions` allocated versions (external entries cover every
        /// version the slot can allocate).
        pub fn indexFits(table: *const Table, count: usize, versions: usize) bool {
            if (count == 0) return true;
            if (count > indexLimit(table)) return false;
            return versions <= entryLimit();
        }

        /// The exclusion scope of `table`'s rows, versions, indexes and scan
        /// projection (exclusive.sig): one bit of its place among the table
        /// slots, the same for the writer that changes them and the reader
        /// that says it reads them. Slots of several stores may share one.
        pub fn scopeOf(table: *const Table) exclusive.Scope {
            const place = (@intFromPtr(table) / @sizeOf(Table)) % exclusive.table_bits;
            return exclusive.unstated | (@as(exclusive.Scope, 1) << @intCast(place));
        }

        fn clearIndex(table: *Table, which: usize) void {
            exclusive.require();
            if (table.indexes[which].hash) @memset(slotsOf(table, which), 0) else @memset(runOf(table, which)[0..node_words], 0);
        }

        fn indexSecondary(table: *Table, version: u32) void {
            var row_scratch: VersionRowScratch = undefined;
            if (comptime !index_storage) return;
            for (0..activeHashCount(table)) |which| {
                if (table.indexes[which].catalogOnly()) continue;
                if (!table.indexes[which].hash) {
                    treeInsert(table, which, version);
                    continue;
                }
                const slots = slotsOf(table, which);
                const mask = slots.len - 1;
                var position = secondaryHash(&table.indexes[which], borrowVersionKeys(table, version, &row_scratch), mask);
                while (slots[position] != 0) position = (position + 1) & mask;
                exclusive.publishWord(u32, &slots[position], version + 1);
            }
        }

        /// REINDEX: the storage of the primary key's index, or of every
        /// secondary one (a constraint's index is one of them), emptied and
        /// built from the version arena.
        pub fn rebuildKeyIndex(table: *Table) void {
            exclusive.require();
            if (table.primary_column == null) return;
            @memset(table.key_index[0..], 0);
            for (0..table.version_high) |version| {
                if (table.versions[version].rowLink() != 0) indexKeyOnly(table, @intCast(version));
            }
        }

        /// Backward-shift deletion of slot `start` of secondary index `which`.
        fn removeSecondaryAt(table: *Table, which: usize, start: usize) void {
            exclusive.require();
            var row_scratch: VersionRowScratch = undefined;
            const slots = slotsOf(table, which);
            const mask = slots.len - 1;
            var hole = start;
            var probe = start;
            while (true) {
                probe = (probe + 1) & mask;
                const entry = slots[probe];
                if (entry == 0) break;
                const home = secondaryHash(&table.indexes[which], borrowVersionKeys(table, entry - 1, &row_scratch), mask);
                if (((probe -% hole) & mask) <= ((probe -% home) & mask)) {
                    slots[hole] = entry;
                    hole = probe;
                }
            }
            slots[hole] = 0;
        }

        fn unindexSecondary(table: *Table, version: u32) void {
            exclusive.require();
            var row_scratch: VersionRowScratch = undefined;
            if (comptime !index_storage) return;
            for (0..activeHashCount(table)) |which| {
                if (table.indexes[which].catalogOnly()) continue;
                if (!table.indexes[which].hash) {
                    treeDelete(table, which, version);
                    continue;
                }
                const slots = slotsOf(table, which);
                const mask = slots.len - 1;
                var position = secondaryHash(&table.indexes[which], borrowVersionKeys(table, version, &row_scratch), mask);
                while (slots[position] != version + 1) {
                    if (slots[position] == 0) break;
                    position = (position + 1) & mask;
                }
                if (slots[position] == version + 1) removeSecondaryAt(table, which, position);
            }
        }

        /// Rebuilds the backed secondary hashes and trees from the version arena.
        pub fn rebuildSecondary(table: *Table) void {
            exclusive.require();
            if (comptime !index_storage) return;
            const hashes = activeHashCount(table);
            if (hashes == 0) return;
            for (0..hashes) |which| clearIndex(table, which);
            for (0..table.version_high) |version| {
                if (table.versions[version].rowLink() != 0) indexSecondary(table, @intCast(version));
            }
        }

        /// Physical entries of a backed secondary index (a tree counts its
        /// leaf entries).
        pub fn indexEntries(table: *const Table, which: usize) usize {
            if (comptime !index_storage) return 0;
            if (!hasIndexHash(table, which)) return 0;
            if (!table.indexes[which].hash) return treeCount(runConst(table, which));
            var count: usize = 0;
            for (slotsConst(table, which)) |entry| {
                if (entry != 0) count += 1;
            }
            return count;
        }

        /// Whether `count` more versions fit every secondary index. External
        /// entries hold every version the arena can allocate.
        pub fn indexRoom(table: *const Table, count: usize) bool {
            if (table.index_count == 0) return true;
            return table.version_used + count <= entryLimit();
        }

        /// Bytes an ordered index entry spends on one value.
        fn cellBytes(cell: *const V.Cell) usize {
            return switch (cell.*) {
                .null_value => 0,
                .text, .jsonb, .bpchar, .bytea, .array, .range, .xml, .tsvector, .tsquery, .geo, .multirange => |*text| text.len,
                // A long numeric counts its digit bytes, as long text does.
                .numeric => |*value| if (value.long) value.longBytes().len else @sizeOf(@TypeOf(value.*)),
                inline else => |value| @sizeOf(@TypeOf(value)),
            };
        }

        fn entryBytes(index: *const Index, cells: []const V.Cell) usize {
            var bytes: usize = 0;
            for (index.keyColumns()) |column| {
                if (column != expression_key and column < cells.len) bytes += cellBytes(&cells[column]);
            }
            for (index.includes[0..index.include_count]) |column| {
                if (column < cells.len) bytes += cellBytes(&cells[column]);
            }
            return bytes;
        }

        /// Entry bytes including the expression element values (B11 wave
        /// 6); an expression's error propagates.
        fn keyBytes(index: *const Index, cells: []const V.Cell) Error!usize {
            const bytes = entryBytes(index, cells);
            if (!index.ordersExpressions()) return bytes;
            return bytes + try expressionBytes(index, cells);
        }

        noinline fn expressionBytes(index: *const Index, cells: []const V.Cell) Error!usize {
            var values: [KeyPrograms.element_capacity]V.Cell = undefined;
            const count = try expressionValues(index, cells, &values);
            var bytes: usize = 0;
            for (values[0..count]) |*value| bytes += cellBytes(value);
            return bytes;
        }

        /// Whether every allocated version of `table` fits an ordered
        /// index entry of `index` (CREATE INDEX over existing rows).
        pub fn keysFit(table: *const Table, index: *const Index) bool {
            if (index.hash or index.invalid()) return true;
            var row_scratch: VersionRowScratch = undefined;
            for (0..table.version_high) |version| {
                if (table.versions[version].rowLink() == 0) continue;
                const cells = versionValues(table, version, &row_scratch);
                const bytes = keyBytes(index, cells) catch entryBytes(index, cells);
                if (bytes > config.index_key_bytes) return false;
            }
            return true;
        }

        /// CREATE INDEX and ALTER COLUMN TYPE over existing rows (B11 wave
        /// 6): every entry within index_key_bytes (54000), and every
        /// expression element value of a version no committed transaction
        /// deleted evaluates (its error, e.g. 22012, fails the statement
        /// as PostgreSQL's index build does). A dead version's error orders
        /// as NULL; no snapshot reads it.
        pub fn keysAdmit(table: *const Table, index: *const Index) Error!void {
            if (index.hash or index.catalogOnly()) return;
            var row_scratch: VersionRowScratch = undefined;
            for (0..table.version_high) |version| {
                const entry = &table.versions[version];
                if (entry.rowLink() == 0) continue;
                const cells = versionValues(table, version, &row_scratch);
                const bytes = keyBytes(index, cells) catch |err| blk: {
                    if (entry.deletionCsn() == 0) return err;
                    break :blk entryBytes(index, cells);
                };
                if (bytes > config.index_key_bytes) return error.IndexCapacity;
            }
        }

        /// Whether one row's entry fits ordered index `index` (replay of an
        /// ALTER COLUMN TYPE rewrite, ddl-alter).
        pub fn entryFits(index: *const Index, cells: []const V.Cell) bool {
            if (index.hash) return true;
            const bytes = keyBytes(index, cells) catch return false;
            return bytes <= config.index_key_bytes;
        }

        /// Ordered index admission of a new version (before it is created):
        /// the entry's key and INCLUDE bytes stay within index_key_bytes
        /// (IndexCapacity, 54000), and its expression element values
        /// evaluate (B11 wave 6: their error fails the write). Nodes need no
        /// check: indexRoom keeps the entries within the count the arena
        /// holds in its worst case, and an insert allocates only nodes of
        /// the resulting tree.
        pub fn admitVersion(table: *const Table, cells: []const V.Cell) Error!void {
            if (comptime integral_enabled) if (integralBank(table) and !table.mixed_version_rows) {
                for (cells[0..table.column_count]) |*cell| {
                    if (V.outOfLine(cell) != null) return error.TextCapacity;
                }
            };
            if (comptime !index_storage) return;
            for (table.indexes[0..table.index_count]) |*index| {
                if (index.hash or index.catalogOnly()) continue;
                if (try keyBytes(index, cells) > config.index_key_bytes) return error.IndexCapacity;
            }
        }

        /// The first ordered index whose entry for `cells` is beyond
        /// index_key_bytes, and the entry's size (PostgreSQL's "index row
        /// size N exceeds btree version 4 maximum 2704" message).
        pub const OversizedEntry = struct { index: usize, bytes: usize };
        pub fn oversizedEntry(table: *const Table, cells: []const V.Cell) ?OversizedEntry {
            if (comptime !index_storage) return null;
            for (table.indexes[0..table.index_count], 0..) |*index, at| {
                if (index.hash or index.catalogOnly()) continue;
                const bytes = keyBytes(index, cells) catch continue;
                if (bytes > config.index_key_bytes) return .{ .index = at, .bytes = bytes };
            }
            return null;
        }

        /// The size of the first live entry of ordered index `index` beyond
        /// index_key_bytes (keysAdmit's refusal, described by the caller).
        pub fn oversizedKey(table: *const Table, index: *const Index) ?usize {
            var row_scratch: VersionRowScratch = undefined;
            for (0..table.version_high) |version| {
                if (table.versions[version].rowLink() == 0) continue;
                const cells = versionValues(table, version, &row_scratch);
                const bytes = keyBytes(index, cells) catch continue;
                if (bytes > config.index_key_bytes) return bytes;
            }
            return null;
        }

        fn sameColumns(columns: []const ColumnNumber, left: *const [config.columns]V.Cell, right: *const [config.columns]V.Cell) bool {
            for (columns) |column| {
                if (column == expression_key) continue;
                if (V.compare(&left[column], &right[column]) != 0) return false;
            }
            return true;
        }

        /// The leading plain key elements of an ordered index as an
        /// equality span over `cells` (a row in column order).
        fn plainSpan(index: *const Index, cells: *const [config.columns]V.Cell, span: *Span) void {
            span.* = .{};
            for (index.keyColumns()) |column| {
                if (column == expression_key) break;
                span.cells[span.eq] = cells[column];
                span.eq += 1;
            }
        }

        /// A walk of one hash chain of hash index `which` (B11 wave 5:
        /// equality lookups through USING hash).
        pub const HashScan = struct { position: usize = 0, mask: usize = 0, live: bool = false };

        pub fn hashScan(table: *const Table, which: usize, cells: *const [config.columns]V.Cell) HashScan {
            if (comptime !index_storage) return .{};
            if (!hasIndexHash(table, which) or !table.indexes[which].hash) return .{};
            const slots = slotsConst(table, which);
            const mask = slots.len - 1;
            return .{ .position = secondaryHash(&table.indexes[which], cells, mask), .mask = mask, .live = true };
        }

        /// The next version on the chain whose plain key columns equal
        /// `cells` (visible or not), in no particular order.
        pub fn hashNext(table: *const Table, which: usize, cells: *const [config.columns]V.Cell, scan: *HashScan) ?u32 {
            var row_scratch: VersionRowScratch = undefined;
            if (comptime !index_storage) return null;
            if (!scan.live) return null;
            const slots = slotsConst(table, which);
            while (slots[scan.position] != 0) {
                const entry = slots[scan.position] - 1;
                scan.position = (scan.position + 1) & scan.mask;
                if (plainKeyEqual(&table.indexes[which], borrowVersionKeys(table, entry, &row_scratch), cells)) return entry;
            }
            scan.live = false;
            return null;
        }

        /// Versions visible to `snap` whose plain key columns of index
        /// `which` equal `cells`, found through the index (probe path).
        pub fn indexLookup(table: *const Table, which: usize, cells: *const [config.columns]V.Cell, snap: Snapshot, out: []u32) usize {
            var row_scratch: VersionRowScratch = undefined;
            if (comptime !index_storage) return 0;
            if (!hasIndexHash(table, which)) return scanLookup(table, which, cells, snap, out);
            const index = &table.indexes[which];
            var count: usize = 0;
            if (!index.hash) {
                var span: Span = undefined;
                plainSpan(index, cells, &span);
                var scan = indexScan(table, which, &span, false);
                while (scanNext(table, which, &scan)) |entry| {
                    if (!plainKeyEqual(index, borrowVersionKeys(table, entry, &row_scratch), cells)) continue;
                    if (visibleAt(table, table.versions[entry].rowSlot(), snap) != entry) continue;
                    if (count < out.len) out[count] = entry;
                    count += 1;
                }
                return count;
            }
            const slots = slotsConst(table, which);
            const mask = slots.len - 1;
            var position = secondaryHash(index, cells, mask);
            while (slots[position] != 0) : (position = (position + 1) & mask) {
                const entry = slots[position] - 1;
                const version = &table.versions[entry];
                if (!plainKeyEqual(index, borrowVersionKeys(table, entry, &row_scratch), cells)) continue;
                if (visibleAt(table, version.rowSlot(), snap) != entry) continue;
                if (count < out.len) out[count] = entry;
                count += 1;
            }
            return count;
        }

        fn plainKeyEqual(index: *const Index, left: *const [config.columns]V.Cell, right: *const [config.columns]V.Cell) bool {
            for (index.keyColumns()) |column| {
                if (column == expression_key) continue;
                const a = &left[column];
                const b = &right[column];
                if ((a.* == .null_value) != (b.* == .null_value)) return false;
                if (a.* != .null_value and V.compare(a, b) != 0) return false;
            }
            return true;
        }

        /// The same versions found by scanning every row (scan path).
        pub fn scanLookup(table: *const Table, which: usize, cells: *const [config.columns]V.Cell, snap: Snapshot, out: []u32) usize {
            var row_scratch: VersionRowScratch = undefined;
            var count: usize = 0;
            for (0..table.row_high) |slot| {
                if (table.rows[slot].newest == 0) continue;
                const version = visibleAt(table, slot, snap) orelse continue;
                if (!plainKeyEqual(&table.indexes[which], borrowVersionKeys(table, version, &row_scratch), cells)) continue;
                if (count < out.len) out[count] = version;
                count += 1;
            }
            return count;
        }

        /// UNIQUE index check with the same dirty-snapshot rules on both paths.
        pub fn indexUniqueCheck(table: *const Table, which: usize, cells: *const [config.columns]V.Cell, own_slot: u32, snap: Snapshot, control: ?*types.ExecutionControl) Error!KeyState {
            var row_scratch: VersionRowScratch = undefined;
            if (comptime !index_storage) return .free;
            const index = &table.indexes[which];
            // A partial unique index (B11 wave 7, functions lane).
            if (index.program.has_predicate) return partialUniqueCheck(table, which, cells, own_slot, snap, control);
            if (index.ordersExpressions()) return expressionUniqueCheck(table, which, cells, own_slot, snap, control);
            if (!index.nulls_not_distinct) for (index.keyColumns()) |column| {
                if (column != expression_key and cells[column] == .null_value) return .free;
            };
            if (!hasIndexHash(table, which)) {
                if (index.imageKeys()) {
                    // No expression elements here: no values to read.
                    const values: [KeyPrograms.element_capacity]V.Cell = @splat(.null_value);
                    return scanUniqueKey(table, index, cells, &values, own_slot, snap, control);
                }
                return scanUnique(table, index.keyColumns(), cells, own_slot, snap, control);
            }
            var waiting: ?u16 = null;
            if (!index.hash) {
                // Every candidate is an entry with an equal key: a range of
                // the tree (plain key columns here).
                var span: Span = undefined;
                plainSpan(index, cells, &span);
                var scan = indexScan(table, which, &span, false);
                while (scanNext(table, which, &scan)) |entry| {
                    if (control) |accounting| try accounting.checkpoint();
                    const version = &table.versions[entry];
                    if (version.rowSlot() == own_slot) continue;
                    if (!sameColumns(index.keyColumns(), borrowVersionKeys(table, entry, &row_scratch), cells)) continue;
                    if (classify(version, entry, snap, &waiting)) |state| return state;
                }
                return if (waiting) |slot| .{ .wait = slot } else .free;
            }
            const slots = slotsConst(table, which);
            const mask = slots.len - 1;
            var position = secondaryHash(index, cells, mask);
            while (slots[position] != 0) : (position = (position + 1) & mask) {
                const entry = slots[position] - 1;
                const version = &table.versions[entry];
                if (version.rowSlot() == own_slot) continue;
                if (!sameColumns(index.keyColumns(), borrowVersionKeys(table, entry, &row_scratch), cells)) continue;
                if (classify(version, entry, snap, &waiting)) |state| return state;
            }
            return if (waiting) |slot| .{ .wait = slot } else .free;
        }

        /// UNIQUE check of a partial index (B11 wave 7, functions lane): a
        /// row outside the predicate conflicts with none; candidates are
        /// the rows with an equal key that are inside it.
        noinline fn partialUniqueCheck(table: *const Table, which: usize, cells: *const [config.columns]V.Cell, own_slot: u32, snap: Snapshot, control: ?*types.ExecutionControl) Error!KeyState {
            var row_scratch: VersionRowScratch = undefined;
            const index = &table.indexes[which];
            if (!try KeyPrograms.predicateHolds(&index.program, cells)) return .free;
            var values: [KeyPrograms.element_capacity]V.Cell = undefined;
            _ = try expressionValues(index, cells, &values);
            if (!index.nulls_not_distinct) {
                var ordinal: usize = 0;
                for (index.keyColumns()) |column| {
                    if (column == expression_key) {
                        if (index.ordersExpressions() and values[ordinal] == .null_value) return .free;
                        ordinal += 1;
                    } else if (cells[column] == .null_value) return .free;
                }
            }
            var waiting: ?u16 = null;
            if (hasIndexHash(table, which) and !index.hash) {
                var span: Span = undefined;
                keySpan(index, cells, &values, &span);
                var scan = indexScan(table, which, &span, false);
                while (scanNext(table, which, &scan)) |entry| {
                    if (control) |accounting| try accounting.checkpoint();
                    const version = &table.versions[entry];
                    if (version.rowSlot() == own_slot) continue;
                    const row = borrowVersionKeys(table, entry, &row_scratch);
                    if (!sameKey(index, row, cells, &values)) continue;
                    if (!(KeyPrograms.predicateHolds(&index.program, row[0..]) catch false)) continue;
                    if (classify(version, entry, snap, &waiting)) |state| return state;
                }
                return if (waiting) |slot| .{ .wait = slot } else .free;
            }
            for (table.versions[0..table.version_high], 0..) |*version, entry| {
                if (control) |accounting| try accounting.checkpoint();
                if (version.rowLink() == 0 or version.rowSlot() == own_slot) continue;
                const row = borrowVersionKeys(table, entry, &row_scratch);
                if (!sameKey(index, row, cells, &values)) continue;
                if (!(KeyPrograms.predicateHolds(&index.program, row[0..]) catch false)) continue;
                if (classify(version, entry, snap, &waiting)) |state| return state;
            }
            return if (waiting) |slot| .{ .wait = slot } else .free;
        }

        /// UNIQUE check of an index with expression elements (B11 wave 6):
        /// their values are the ones the key program computes for the new
        /// row; candidates are the tree's entries with an equal key.
        noinline fn expressionUniqueCheck(table: *const Table, which: usize, cells: *const [config.columns]V.Cell, own_slot: u32, snap: Snapshot, control: ?*types.ExecutionControl) Error!KeyState {
            var row_scratch: VersionRowScratch = undefined;
            const index = &table.indexes[which];
            var values: [KeyPrograms.element_capacity]V.Cell = undefined;
            _ = try expressionValues(index, cells, &values);
            if (!index.nulls_not_distinct) {
                var ordinal: usize = 0;
                for (index.keyColumns()) |column| {
                    if (column == expression_key) {
                        if (values[ordinal] == .null_value) return .free;
                        ordinal += 1;
                    } else if (cells[column] == .null_value) return .free;
                }
            }
            if (!hasIndexHash(table, which)) return scanUniqueKey(table, index, cells, &values, own_slot, snap, control);
            var waiting: ?u16 = null;
            var span: Span = undefined;
            keySpan(index, cells, &values, &span);
            var scan = indexScan(table, which, &span, false);
            while (scanNext(table, which, &scan)) |entry| {
                if (control) |accounting| try accounting.checkpoint();
                const version = &table.versions[entry];
                if (version.rowSlot() == own_slot) continue;
                if (!sameKey(index, borrowVersionKeys(table, entry, &row_scratch), cells, &values)) continue;
                if (classify(version, entry, snap, &waiting)) |state| return state;
            }
            return if (waiting) |slot| .{ .wait = slot } else .free;
        }

        /// Every key element of `cells` (a row in column order) as an
        /// equality span; expression elements from `values` (B11 wave 6).
        fn keySpan(index: *const Index, cells: *const [config.columns]V.Cell, values: *const [KeyPrograms.element_capacity]V.Cell, span: *Span) void {
            span.* = .{};
            var ordinal: usize = 0;
            for (index.keyColumns()) |column| {
                if (column == expression_key) {
                    if (!index.ordersExpressions()) return;
                    span.cells[span.eq] = values[ordinal];
                    ordinal += 1;
                } else span.cells[span.eq] = cells[column];
                span.eq += 1;
            }
        }

        /// Whether version row `row` has the key of `cells` / `values` in
        /// every element (a unique index's candidates).
        fn sameKey(index: *const Index, row: *const VersionRow, cells: *const [config.columns]V.Cell, values: *const [KeyPrograms.element_capacity]V.Cell) bool {
            var ordinal: usize = 0;
            for (index.keyColumns(), 0..) |column, i| {
                if (column == expression_key) {
                    if (index.ordersExpressions() and expressionOrder(index, ordinal, row, &values[ordinal], 0) != 0) return false;
                    ordinal += 1;
                    continue;
                }
                if (V.compare(&row[column], &cells[column]) != 0) return false;
                if (index.imageElement(i) and elementOrder(&row[column], &cells[column], index.options[i]) != 0) return false;
            }
            return true;
        }

        fn scanUniqueKey(table: *const Table, index: *const Index, cells: *const [config.columns]V.Cell, values: *const [KeyPrograms.element_capacity]V.Cell, own_slot: u32, snap: Snapshot, control: ?*types.ExecutionControl) Error!KeyState {
            var row_scratch: VersionRowScratch = undefined;
            var waiting: ?u16 = null;
            for (table.versions[0..table.version_high], 0..) |*version, entry| {
                if (control) |accounting| try accounting.checkpoint();
                if (version.rowLink() == 0 or version.rowSlot() == own_slot) continue;
                if (!sameKey(index, borrowVersionKeys(table, entry, &row_scratch), cells, values)) continue;
                if (classify(version, entry, snap, &waiting)) |state| return state;
            }
            return if (waiting) |slot| .{ .wait = slot } else .free;
        }

        /// Whether an update changed any key element of index `index`
        /// (expression elements by their values, B11 wave 6).
        pub fn indexKeyChanged(index: *const Index, old: *const [config.columns]V.Cell, new: *const [config.columns]V.Cell) bool {
            // A row entering a partial index's predicate is checked again
            // (B11 wave 7, functions lane).
            if (index.program.has_predicate) {
                const before = KeyPrograms.predicateHolds(&index.program, old[0..]) catch return true;
                const after = KeyPrograms.predicateHolds(&index.program, new[0..]) catch return true;
                if (before != after) return true;
            }
            var ordinal: usize = 0;
            for (index.keyColumns(), 0..) |column, i| {
                if (column == expression_key) {
                    if (index.ordersExpressions() and expressionRowsOrder(index, ordinal, old, new, 0) != 0) return true;
                    ordinal += 1;
                    continue;
                }
                if (@as(V.CellTag, old[column]) != @as(V.CellTag, new[column]) or V.compare(&old[column], &new[column]) != 0) return true;
                if (index.imageElement(i) and elementOrder(&old[column], &new[column], index.options[i]) != 0) return true;
            }
            return false;
        }

        // ---- ordered (btree) index trees (B11 wave 5) -----------------------
        //
        // An ordered index is a B+tree of version references in the index's
        // run: node 0 holds the tree's metadata, every other node is a leaf
        // or an internal node of node_words words. A leaf entry is (cached
        // key, version). An internal entry is (cached key, child, version)
        // of its child's first leaf entry, so every separator is a live entry
        // of the tree: a reclaimed version never leaves a stale separator.
        // Entries order by the key elements (DESC and NULLS FIRST per
        // element, values by the engine's comparator: code-point order for
        // text), then by row slot (heap order, the order a stable sort of a
        // scan keeps for ties), then by version. Expression elements do not
        // take part in the order. Every version is an entry, visible or not,
        // until reclamation removes it; readers filter by visibility.
        //
        // Inserts split full nodes upward (the left half keeps half + 1
        // entries), deletes borrow from a sibling with more than half or
        // merge with it, so every non-root node keeps at least half its
        // fanout: the node arena sized by treeNodes always suffices and
        // every operation touches at most btree_depth nodes per level step.

        const key_at: usize = 4;
        const ref_at: usize = 4 + 2 * btree_fanout;
        const min_at: usize = 4 + 3 * btree_fanout;
        const leaf_flag: u32 = 0x10000;
        const meta_root: usize = 0;
        const meta_height: usize = 1;
        const meta_free: usize = 2;
        const meta_high: usize = 3;
        const meta_entries: usize = 4;
        const meta_free_count: usize = 5;
        /// Cached key of a value the comparator alone orders.
        const opaque_key: u64 = 0x8000000000000000;
        const null_cell: V.Cell = .null_value;

        inline fn nodeAt(run: []u32, node: u32) []u32 {
            return run[@as(usize, node) * node_words ..][0..node_words];
        }

        inline fn nodeConst(run: []const u32, node: u32) []const u32 {
            return run[@as(usize, node) * node_words ..][0..node_words];
        }

        inline fn nodeCount(n: []const u32) usize {
            return n[0] & 0xffff;
        }

        inline fn nodeLeaf(n: []const u32) bool {
            return n[0] & leaf_flag != 0;
        }

        inline fn setCount(n: []u32, count: usize) void {
            n[0] = (n[0] & leaf_flag) | @as(u32, @intCast(count));
        }

        inline fn entryKey(n: []const u32, i: usize) u64 {
            return (@as(u64, n[key_at + 2 * i + 1]) << 32) | n[key_at + 2 * i];
        }

        inline fn entryRef(n: []const u32, i: usize) u32 {
            return n[ref_at + i];
        }

        inline fn entryMin(n: []const u32, i: usize) u32 {
            return n[min_at + i];
        }

        inline fn setEntry(n: []u32, i: usize, key: u64, ref: u32, min: u32) void {
            n[key_at + 2 * i] = @truncate(key);
            n[key_at + 2 * i + 1] = @truncate(key >> 32);
            n[ref_at + i] = ref;
            n[min_at + i] = min;
        }

        inline fn setMin(n: []u32, i: usize, key: u64, min: u32) void {
            n[key_at + 2 * i] = @truncate(key);
            n[key_at + 2 * i + 1] = @truncate(key >> 32);
            n[min_at + i] = min;
        }

        inline fn copyEntry(dst: []u32, di: usize, src: []const u32, si: usize) void {
            setEntry(dst, di, entryKey(src, si), entryRef(src, si), entryMin(src, si));
        }

        fn moveEntries(dst: []u32, di: usize, src: []const u32, si: usize, count: usize) void {
            for (0..count) |k| copyEntry(dst, di + k, src, si + k);
        }

        /// Opens a hole at `pos` of a node holding `count` entries.
        fn shiftRight(n: []u32, pos: usize, count: usize) void {
            var k = count;
            while (k > pos) : (k -= 1) copyEntry(n, k, n, k - 1);
        }

        /// Closes entry `pos` of a node holding `count` entries.
        fn shiftLeft(n: []u32, pos: usize, count: usize) void {
            for (pos + 1..count) |k| copyEntry(n, k - 1, n, k);
        }

        fn allocNode(run: []u32, leaf: bool) u32 {
            const meta = nodeAt(run, 0);
            var node: u32 = undefined;
            if (meta[meta_free] != 0) {
                node = meta[meta_free];
                meta[meta_free] = nodeConst(run, node)[1];
                meta[meta_free_count] -= 1;
            } else {
                if (meta[meta_high] == 0) meta[meta_high] = 1;
                node = meta[meta_high];
                meta[meta_high] += 1;
            }
            const n = nodeAt(run, node);
            n[0] = if (leaf) leaf_flag else 0;
            n[1] = 0;
            n[2] = 0;
            n[3] = 0;
            return node;
        }

        fn freeNode(run: []u32, node: u32) void {
            const meta = nodeAt(run, 0);
            const n = nodeAt(run, node);
            n[0] = 0;
            n[1] = meta[meta_free];
            meta[meta_free] = node;
            meta[meta_free_count] += 1;
        }

        fn treeCount(run: []const u32) usize {
            const meta = nodeConst(run, 0);
            if (meta[meta_root] == 0) return 0;
            var node = meta[meta_root];
            while (!nodeLeaf(nodeConst(run, node))) node = entryRef(nodeConst(run, node), 0);
            var count: usize = 0;
            while (node != 0) : (node = nodeConst(run, node)[1]) count += nodeCount(nodeConst(run, node));
            return count;
        }

        /// The order of one key element: NULLs first or last per element,
        /// values by the engine comparator, reversed for DESC.
        fn elementOrder(a: *const V.Cell, b: *const V.Cell, option: u8) i8 {
            const a_null = a.* == .null_value;
            const b_null = b.* == .null_value;
            if (a_null or b_null) {
                if (a_null and b_null) return 0;
                return if (a_null == (option & 2 != 0)) -1 else 1;
            }
            if (option & (1 | Index.image_option) == 0) return V.compare(a, b);
            const order = if (option & Index.image_option != 0 and a.* == .record and b.* == .record)
                V.Records.imageKeyOrder(a.record.slice(), b.record.slice())
            else
                V.compare(a, b);
            return if (option & 1 != 0) -order else order;
        }

        /// The order of two values of one key element with index options
        /// `option` (bit 0 DESC, bit 1 NULLS FIRST).
        pub fn keyOrder(a: *const V.Cell, b: *const V.Cell, option: u8) i8 {
            return elementOrder(a, b, option);
        }

        /// Whether two versions have equal plain key elements in index `which`.
        pub fn sameIndexKey(table: *const Table, which: usize, left: u32, right: u32) bool {
            // The left key's elements are copied out, so one row scratch
            // reads both versions.
            var scratch: VersionRowScratch = undefined;
            var keys: [key_capacity]V.Cell = undefined;
            const index = &table.indexes[which];
            const left_key = versionTarget(table, index, left, &scratch, &keys);
            const b = borrowVersionKeys(table, right, &scratch);
            var ordinal: usize = 0;
            for (index.keyColumns(), index.options[0..index.key_count], 0..) |column, option, i| {
                if (column == expression_key) {
                    if (index.ordersExpressions()) {
                        const value = KeyPrograms.orderValue(&index.program, ordinal, b);
                        if (elementOrder(left_key.cell(index, i), &value, option) != 0) return false;
                    }
                    ordinal += 1;
                    continue;
                }
                if (elementOrder(left_key.cell(index, i), &b[column], option) != 0) return false;
            }
            return true;
        }

        fn signedKey(value: i64) u64 {
            return @as(u64, @bitCast(value)) ^ 0x8000000000000000;
        }

        fn bytesKey(bytes: []const u8) u64 {
            var key: u64 = 0;
            for (0..8) |i| {
                key <<= 8;
                if (i < bytes.len) key |= bytes[i];
            }
            return key;
        }

        /// The cached (abbreviated) key of a first key element: an order
        /// the element order never contradicts (a < b implies key(a) <=
        /// key(b)), so unequal cached keys decide and equal ones fall back
        /// to the comparator.
        pub fn abbreviate(cell: *const V.Cell, option: u8) u64 {
            if (cell.* == .null_value) return if (option & 2 != 0) 0 else 0xffffffffffffffff;
            const raw: u64 = switch (cell.*) {
                .integer => |value| signedKey(value),
                .date => |value| signedKey(value),
                .timestamp, .timestamptz, .time, .money => |value| signedKey(value),
                .boolean => |value| @intFromBool(value),
                .pg_lsn, .xid8, .tid => |value| value,
                .regtype, .regproc => |value| value,
                .pg_internal_char => |value| value,
                .text, .bytea => |*text| bytesKey(text.slice()),
                .bpchar => |*text| bytesKey(character.trimmed(text.slice())),
                else => opaque_key,
            };
            return if (option & 1 != 0) ~raw else raw;
        }

        fn rowKey(index: *const Index, row: *const VersionRow) u64 {
            if (index.key_count == 0) return opaque_key;
            if (index.keys[0] == expression_key) {
                if (!index.ordersExpressions()) return opaque_key;
                return expressionKey(index, row);
            }
            return abbreviate(&row[index.keys[0]], index.options[0]);
        }

        // Expression element values (B11 wave 6) are computed in their own
        // frames, so the walk and maintenance frames stay small.

        noinline fn expressionKey(index: *const Index, row: *const VersionRow) u64 {
            const value = KeyPrograms.orderValue(&index.program, 0, row);
            return abbreviate(&value, index.options[0]);
        }

        noinline fn expressionOrder(index: *const Index, ordinal: usize, row: *const VersionRow, probe: *const V.Cell, option: u8) i8 {
            const value = KeyPrograms.orderValue(&index.program, ordinal, row);
            return elementOrder(&value, probe, option);
        }

        noinline fn expressionRowsOrder(index: *const Index, ordinal: usize, a: *const VersionRow, b: *const VersionRow, option: u8) i8 {
            const x = KeyPrograms.orderValue(&index.program, ordinal, a);
            const y = KeyPrograms.orderValue(&index.program, ordinal, b);
            return elementOrder(&x, &y, option);
        }

        /// A position in the order: a version's own entry, or a probe of the
        /// first `count` key elements (`cells`, the last one `tail` when
        /// set) that sorts before (-1) or after (+1) every equal entry.
        const Target = struct {
            row: ?*const VersionRow = null,
            cells: [*]const V.Cell = undefined,
            tail: ?*const V.Cell = null,
            count: usize = 0,
            key: u64 = 0,
            sentinel: i8 = 0,
            slot: u32 = 0,
            version: u32 = 0,
            /// A version target's expression element values (B11 wave 6),
            /// in caller-owned storage.
            values: ?[*]const V.Cell = null,

            fn cell(self: *const Target, index: *const Index, i: usize) *const V.Cell {
                if (self.row) |row| {
                    const column = index.keys[i];
                    if (column == expression_key) return &self.values.?[expressionOrdinal(index, i)];
                    return &row[column];
                }
                if (self.tail) |tail| if (i + 1 == self.count) return tail;
                return &self.cells[i];
            }
        };

        fn probeKey(index: *const Index, target: *const Target) u64 {
            if (target.count == 0 or (index.keys[0] == expression_key and !index.ordersExpressions())) return opaque_key;
            return abbreviate(target.cell(index, 0), index.options[0]);
        }

        /// The target of a version's own entry: its key elements, copied
        /// into `keys` (the row is read through `scratch`, which is free for
        /// the comparisons after; one row scratch serves a whole descent).
        fn versionTarget(table: *const Table, index: *const Index, version: u32, scratch: *VersionRowScratch, keys: *[key_capacity]V.Cell) Target {
            const row = borrowVersionKeys(table, version, scratch);
            var ordinal: usize = 0;
            for (0..index.key_count) |i| {
                const column = index.keys[i];
                if (column == expression_key) {
                    keys[i] = if (index.ordersExpressions()) KeyPrograms.orderValue(&index.program, ordinal, row) else .null_value;
                    ordinal += 1;
                } else keys[i] = row[column];
            }
            return .{ .cells = keys, .count = index.key_count, .key = rowKey(index, row), .slot = table.versions[version].rowSlot(), .version = version };
        }

        /// Order of entry (version, cached key) against a target.
        fn compareEntry(table: *const Table, index: *const Index, version: u32, key: u64, target: *const Target, scratch: *VersionRowScratch) i8 {
            if (target.count != 0) {
                if (key != target.key) return if (key < target.key) -1 else 1;
                const row = borrowVersionKeys(table, version, scratch);
                var ordinal: usize = 0;
                for (0..target.count) |i| {
                    const column = index.keys[i];
                    if (column == expression_key) {
                        if (!index.ordersExpressions()) continue;
                        const order = expressionOrder(index, ordinal, row, target.cell(index, i), index.options[i]);
                        ordinal += 1;
                        if (order != 0) return order;
                        continue;
                    }
                    const order = elementOrder(&row[column], target.cell(index, i), index.options[i]);
                    if (order != 0) return order;
                }
            }
            if (target.sentinel != 0) return -target.sentinel;
            const slot = table.versions[version].rowSlot();
            if (slot != target.slot) return if (slot < target.slot) -1 else 1;
            if (version != target.version) return if (version < target.version) -1 else 1;
            return 0;
        }

        /// The child of an internal node whose subtree holds the target's
        /// position: the last entry whose first version is not after it.
        fn childFor(table: *const Table, index: *const Index, n: []const u32, target: *const Target, scratch: *VersionRowScratch) usize {
            var low: usize = 0;
            var high: usize = nodeCount(n);
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (compareEntry(table, index, entryMin(n, mid), entryKey(n, mid), target, scratch) <= 0) low = mid + 1 else high = mid;
            }
            return if (low == 0) 0 else low - 1;
        }

        /// First leaf position whose entry is not before the target.
        fn lowerPos(table: *const Table, index: *const Index, n: []const u32, target: *const Target, scratch: *VersionRowScratch) usize {
            var low: usize = 0;
            var high: usize = nodeCount(n);
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (compareEntry(table, index, entryRef(n, mid), entryKey(n, mid), target, scratch) < 0) low = mid + 1 else high = mid;
            }
            return low;
        }

        const Step = struct { node: u32, pos: u32 };
        const Path = [btree_depth]Step;

        /// Descends to the leaf for `target`, recording the internal steps.
        fn descend(table: *const Table, index: *const Index, run: []const u32, target: *const Target, path: *Path, depth: *usize, scratch: *VersionRowScratch) u32 {
            var node = nodeConst(run, 0)[meta_root];
            depth.* = 0;
            while (!nodeLeaf(nodeConst(run, node))) {
                const n = nodeConst(run, node);
                const pos = childFor(table, index, n, target, scratch);
                path[depth.*] = .{ .node = node, .pos = @intCast(pos) };
                depth.* += 1;
                node = entryRef(n, pos);
            }
            return node;
        }

        /// A node's first entry changed: its ancestors' entries for it (and
        /// theirs, while it stays a first child) follow.
        fn propagateMin(run: []u32, path: *const Path, depth: usize, key: u64, min: u32) void {
            var level = depth;
            while (level != 0) {
                level -= 1;
                const step = path[level];
                setMin(nodeAt(run, step.node), step.pos, key, min);
                if (step.pos != 0) return;
            }
        }

        /// Inserts (key, ref, min) at `pos` of `node`, whose ancestors are
        /// path[0..depth], splitting full nodes upward.
        fn insertEntry(run: []u32, path: *const Path, depth_in: usize, node_in: u32, pos_in: usize, key_in: u64, ref_in: u32, min_in: u32) void {
            var depth = depth_in;
            var node = node_in;
            var pos = pos_in;
            var key = key_in;
            var ref = ref_in;
            var min = min_in;
            while (true) {
                const n = nodeAt(run, node);
                const count = nodeCount(n);
                if (count < btree_fanout) {
                    shiftRight(n, pos, count);
                    setEntry(n, pos, key, ref, min);
                    setCount(n, count + 1);
                    if (pos == 0) propagateMin(run, path, depth, key, min);
                    return;
                }
                const leaf = nodeLeaf(n);
                const right = allocNode(run, leaf);
                const r = nodeAt(run, right);
                if (pos <= half_fanout) {
                    moveEntries(r, 0, n, half_fanout, half_fanout);
                    setCount(r, half_fanout);
                    shiftRight(n, pos, half_fanout);
                    setEntry(n, pos, key, ref, min);
                    setCount(n, half_fanout + 1);
                    if (pos == 0) propagateMin(run, path, depth, key, min);
                } else {
                    moveEntries(r, 0, n, half_fanout + 1, half_fanout - 1);
                    setCount(n, half_fanout + 1);
                    const at = pos - (half_fanout + 1);
                    shiftRight(r, at, half_fanout - 1);
                    setEntry(r, at, key, ref, min);
                    setCount(r, half_fanout);
                }
                if (leaf) {
                    r[1] = n[1];
                    r[2] = node;
                    if (n[1] != 0) nodeAt(run, n[1])[2] = right;
                    n[1] = right;
                }
                if (depth == 0) {
                    const root = allocNode(run, false);
                    const t = nodeAt(run, root);
                    setEntry(t, 0, entryKey(n, 0), node, entryMin(n, 0));
                    setEntry(t, 1, entryKey(r, 0), right, entryMin(r, 0));
                    setCount(t, 2);
                    const meta = nodeAt(run, 0);
                    meta[meta_root] = root;
                    meta[meta_height] += 1;
                    return;
                }
                depth -= 1;
                const parent = path[depth];
                key = entryKey(r, 0);
                min = entryMin(r, 0);
                ref = right;
                node = parent.node;
                pos = parent.pos + 1;
            }
        }

        fn treeInsert(table: *Table, which: usize, version: u32) void {
            // Entries shift inside a node and nodes split in place: only the
            // readers of this table can be walking them.
            const outer = exclusive.enter(scopeOf(table));
            defer exclusive.leave(outer);
            const index = &table.indexes[which];
            const run = runOf(table, which);
            var scratch: VersionRowScratch = undefined;
            var keys: [key_capacity]V.Cell = undefined;
            const target = versionTarget(table, index, version, &scratch, &keys);
            const meta = nodeAt(run, 0);
            meta[meta_entries] += 1;
            if (meta[meta_root] == 0) {
                const root = allocNode(run, true);
                const n = nodeAt(run, root);
                setEntry(n, 0, target.key, version, version);
                setCount(n, 1);
                meta[meta_root] = root;
                meta[meta_height] = 1;
                return;
            }
            var path: Path = undefined;
            var depth: usize = 0;
            const leaf = descend(table, index, run, &target, &path, &depth, &scratch);
            const pos = lowerPos(table, index, nodeConst(run, leaf), &target, &scratch);
            insertEntry(run, &path, depth, leaf, pos, target.key, version, version);
        }

        /// Restores half occupancy from `node` (at path depth `depth`) up:
        /// borrow from a sibling with more than half, else merge with it;
        /// a root with one child gives way to that child.
        fn rebalance(run: []u32, path: *const Path, depth_in: usize, node_in: u32) void {
            var depth = depth_in;
            var node = node_in;
            while (depth != 0 and nodeCount(nodeConst(run, node)) < half_fanout) {
                const parent = path[depth - 1];
                const p = nodeAt(run, parent.node);
                const n = nodeAt(run, node);
                const pcount = nodeCount(p);
                const count = nodeCount(n);
                if (parent.pos > 0) {
                    const l = nodeAt(run, entryRef(p, parent.pos - 1));
                    const lcount = nodeCount(l);
                    if (lcount > half_fanout) {
                        shiftRight(n, 0, count);
                        copyEntry(n, 0, l, lcount - 1);
                        setCount(n, count + 1);
                        setCount(l, lcount - 1);
                        setMin(p, parent.pos, entryKey(n, 0), entryMin(n, 0));
                        return;
                    }
                }
                if (parent.pos + 1 < pcount) {
                    const r = nodeAt(run, entryRef(p, parent.pos + 1));
                    const rcount = nodeCount(r);
                    if (rcount > half_fanout) {
                        copyEntry(n, count, r, 0);
                        setCount(n, count + 1);
                        shiftLeft(r, 0, rcount);
                        setCount(r, rcount - 1);
                        setMin(p, parent.pos + 1, entryKey(r, 0), entryMin(r, 0));
                        return;
                    }
                }
                // Merge: the left node of the pair absorbs the right one.
                const left_pos: usize = if (parent.pos > 0) parent.pos - 1 else 0;
                const keep = entryRef(p, left_pos);
                const gone = entryRef(p, left_pos + 1);
                const k = nodeAt(run, keep);
                const g = nodeAt(run, gone);
                const kcount = nodeCount(k);
                moveEntries(k, kcount, g, 0, nodeCount(g));
                setCount(k, kcount + nodeCount(g));
                if (nodeLeaf(k)) {
                    k[1] = g[1];
                    if (g[1] != 0) nodeAt(run, g[1])[2] = keep;
                }
                freeNode(run, gone);
                shiftLeft(p, left_pos + 1, pcount);
                setCount(p, pcount - 1);
                depth -= 1;
                node = parent.node;
            }
            const meta = nodeAt(run, 0);
            while (meta[meta_root] != 0) {
                const root = meta[meta_root];
                const r = nodeConst(run, root);
                if (nodeLeaf(r) or nodeCount(r) != 1) break;
                meta[meta_root] = entryRef(r, 0);
                meta[meta_height] -= 1;
                freeNode(run, root);
            }
        }

        fn treeDelete(table: *Table, which: usize, version: u32) void {
            exclusive.require();
            const index = &table.indexes[which];
            const run = runOf(table, which);
            const meta = nodeAt(run, 0);
            if (meta[meta_root] == 0) return;
            var scratch: VersionRowScratch = undefined;
            var keys: [key_capacity]V.Cell = undefined;
            const target = versionTarget(table, index, version, &scratch, &keys);
            var path: Path = undefined;
            var depth: usize = 0;
            const leaf = descend(table, index, run, &target, &path, &depth, &scratch);
            const n = nodeAt(run, leaf);
            const count = nodeCount(n);
            const pos = lowerPos(table, index, n, &target, &scratch);
            if (pos == count or entryRef(n, pos) != version) return;
            meta[meta_entries] -= 1;
            shiftLeft(n, pos, count);
            setCount(n, count - 1);
            if (depth == 0) {
                if (count == 1) {
                    freeNode(run, leaf);
                    meta[meta_root] = 0;
                    meta[meta_height] = 0;
                }
                return;
            }
            if (pos == 0) propagateMin(run, &path, depth, entryKey(n, 0), entryMin(n, 0));
            rebalance(run, &path, depth, leaf);
        }

        /// Value-domain bounds over an ordered index: key elements
        /// 0..eq equal cells[0..eq] (a NULL cell matches NULL keys, as IS
        /// NULL does); with `ranged`, element `eq` is non-NULL and lies
        /// within the bounds that are set.
        pub const Span = struct {
            cells: [config.columns]V.Cell = undefined,
            eq: usize = 0,
            ranged: bool = false,
            has_low: bool = false,
            low_inclusive: bool = true,
            low: V.Cell = .null_value,
            /// A bound is a composite value (exec.sig recordBounds).
            records: bool = false,
            has_high: bool = false,
            high_inclusive: bool = true,
            high: V.Cell = .null_value,
        };

        /// An ordered index walk between two targets, in either direction.
        pub const Scan = struct {
            start: Target,
            stop: Target,
            node: u32 = 0,
            pos: u32 = 0,
            backward: bool = false,
        };

        fn spanTargets(index: *const Index, span: *const Span, start: *Target, stop: *Target) void {
            start.* = .{ .cells = &span.cells, .count = span.eq, .sentinel = -1 };
            stop.* = .{ .cells = &span.cells, .count = span.eq, .sentinel = 1 };
            if (span.ranged and span.eq < index.key_count) {
                const option = index.options[span.eq];
                const descending = option & 1 != 0;
                const nulls_first = option & 2 != 0;
                // The bound met first in index order, then the last one.
                const first_set = if (descending) span.has_high else span.has_low;
                const first: *const V.Cell = if (descending) &span.high else &span.low;
                const first_inclusive = if (descending) span.high_inclusive else span.low_inclusive;
                const last_set = if (descending) span.has_low else span.has_high;
                const last: *const V.Cell = if (descending) &span.low else &span.high;
                const last_inclusive = if (descending) span.low_inclusive else span.high_inclusive;
                if (first_set) {
                    start.* = .{ .cells = &span.cells, .tail = first, .count = span.eq + 1, .sentinel = if (first_inclusive) -1 else 1 };
                } else if (nulls_first) {
                    start.* = .{ .cells = &span.cells, .tail = &null_cell, .count = span.eq + 1, .sentinel = 1 };
                }
                if (last_set) {
                    stop.* = .{ .cells = &span.cells, .tail = last, .count = span.eq + 1, .sentinel = if (last_inclusive) 1 else -1 };
                } else if (!nulls_first) {
                    stop.* = .{ .cells = &span.cells, .tail = &null_cell, .count = span.eq + 1, .sentinel = -1 };
                }
            }
            start.key = probeKey(index, start);
            stop.key = probeKey(index, stop);
        }

        /// Positions a walk over the entries of `span` (ordered index
        /// `which` with a tree); scanNext returns their versions in index
        /// order (reversed when `backward`), visible or not.
        pub fn indexScan(table: *const Table, which: usize, span: *const Span, backward: bool) Scan {
            var scratch: VersionRowScratch = undefined;
            const index = &table.indexes[which];
            const run = runConst(table, which);
            var scan: Scan = .{ .start = undefined, .stop = undefined, .backward = backward };
            spanTargets(index, span, &scan.start, &scan.stop);
            if (nodeConst(run, 0)[meta_root] == 0) return scan;
            var path: Path = undefined;
            var depth: usize = 0;
            const target = if (backward) &scan.stop else &scan.start;
            const leaf = descend(table, index, run, target, &path, &depth, &scratch);
            const pos = lowerPos(table, index, nodeConst(run, leaf), target, &scratch);
            scan.node = leaf;
            // Backward walks keep the position after the next entry.
            scan.pos = @intCast(pos);
            return scan;
        }

        pub fn scanNext(table: *const Table, which: usize, scan: *Scan) ?u32 {
            var scratch: VersionRowScratch = undefined;
            const index = &table.indexes[which];
            const run = runConst(table, which);
            while (scan.node != 0) {
                const n = nodeConst(run, scan.node);
                if (scan.backward) {
                    if (scan.pos == 0) {
                        scan.node = n[2];
                        if (scan.node != 0) scan.pos = @intCast(nodeCount(nodeConst(run, scan.node)));
                        continue;
                    }
                    const at = scan.pos - 1;
                    const version = entryRef(n, at);
                    if (compareEntry(table, index, version, entryKey(n, at), &scan.start, &scratch) <= 0) {
                        scan.node = 0;
                        return null;
                    }
                    scan.pos = at;
                    return version;
                }
                if (scan.pos >= nodeCount(n)) {
                    scan.node = n[1];
                    scan.pos = 0;
                    continue;
                }
                const version = entryRef(n, scan.pos);
                if (compareEntry(table, index, version, entryKey(n, scan.pos), &scan.stop, &scratch) >= 0) {
                    scan.node = 0;
                    return null;
                }
                scan.pos += 1;
                return version;
            }
            return null;
        }

        /// Structural check of tree `which` (contracts): entry order,
        /// separators equal to their child's first entry, half occupancy
        /// below the root, uniform height, leaf links, counts, and one entry
        /// per allocated version.
        pub fn indexTreeValid(table: *const Table, which: usize) bool {
            if (!hasIndexTree(table, which)) return true;
            var scratch: VersionRowScratch = undefined;
            const index = &table.indexes[which];
            const run = runConst(table, which);
            const meta = nodeConst(run, 0);
            if (meta[meta_root] == 0) return table.version_used == 0 and meta[meta_entries] == 0;
            var first = meta[meta_root];
            var height: usize = 1;
            while (!nodeLeaf(nodeConst(run, first))) : (height += 1) {
                if (height > btree_depth) return false;
                first = entryRef(nodeConst(run, first), 0);
            }
            if (height != meta[meta_height]) return false;
            if (!subtreeValid(run, meta[meta_root], meta[meta_root], height)) return false;
            var previous: u32 = 0;
            var last: ?u32 = null;
            var count: usize = 0;
            var node = first;
            while (node != 0) {
                const n = nodeConst(run, node);
                if (!nodeLeaf(n) or n[2] != previous) return false;
                for (0..nodeCount(n)) |i| {
                    const version = entryRef(n, i);
                    if (version >= table.version_high or table.versions[version].rowLink() == 0) return false;
                    if (entryMin(n, i) != version) return false;
                    var keys: [key_capacity]V.Cell = undefined;
                    const own = versionTarget(table, index, version, &scratch, &keys);
                    if (own.key != entryKey(n, i)) return false;
                    if (last) |before| {
                        if (compareEntry(table, index, before, rowKey(index, borrowVersionKeys(table, before, &scratch)), &own, &scratch) >= 0) return false;
                    }
                    last = version;
                    count += 1;
                }
                if (count > table.version_high) return false;
                previous = node;
                node = n[1];
            }
            // The arena bound: nodes in use never exceed the worst case
            // (half-full nodes) of the entry count.
            const in_use = @max(1, meta[meta_high]) - 1 - meta[meta_free_count];
            if (in_use > treeNodes(count)) return false;
            return count == table.version_used and count == meta[meta_entries];
        }

        fn subtreeValid(run: []const u32, node: u32, root: u32, height: usize) bool {
            const n = nodeConst(run, node);
            const count = nodeCount(n);
            if (count == 0 or count > btree_fanout) return false;
            if (node != root and count < half_fanout) return false;
            if (nodeLeaf(n)) return height == 1;
            if (height <= 1) return false;
            for (0..count) |i| {
                const c = nodeConst(run, entryRef(n, i));
                if (nodeCount(c) == 0) return false;
                if (entryMin(c, 0) != entryMin(n, i) or entryKey(c, 0) != entryKey(n, i)) return false;
                if (!subtreeValid(run, entryRef(n, i), root, height - 1)) return false;
            }
            return true;
        }

        /// One candidate of a unique check (PostgreSQL's dirty snapshot):
        /// a committed live row or a version this transaction still holds
        /// takes the key; another live transaction's version means waiting.
        pub fn classify(version: *const Version, index: usize, snap: Snapshot, waiting: *?u16) ?KeyState {
            const marked = version.hasDeletion();
            if (version.pendingCreation()) |creation| {
                if (snap.own(creation.tx)) {
                    if (marked and version.deletionOwnedBy(snap)) return null;
                    return .{ .taken = @intCast(index) };
                }
                if (!marked and waiting.* == null) waiting.* = creation.tx.slot;
                return null;
            }
            if (!marked) return .{ .taken = @intCast(index) };
            const deletion = version.pendingDeletion() orelse return null;
            if (snap.own(deletion.tx)) return null;
            if (waiting.* == null) waiting.* = deletion.tx.slot;
            return null;
        }

        fn relayoutVersion(destination: *Table, source: *const Table, version: usize, sources: []const ColumnNumber, fills: []const V.Cell) void {
            exclusive.require();
            var old: [config.columns]V.Cell = undefined;
            copyVersionRow(source, version, &old);
            if (comptime integral_enabled) if (integralBank(destination)) {
                var row: [config.columns]V.Cell = @splat(.null_value);
                for (sources, 0..) |origin, column| row[column] = if (origin == added_column) fills[column] else old[origin];
                retypedAsNull(destination.columns[0..destination.column_count], &row);
                writeIntegral(destination, version, &row);
                return;
            };
            const cells = mutableVersionRow(destination, version);
            for (sources, 0..) |origin, column| cells[column] = if (origin == added_column) fills[column] else old[origin];
            for (cells[sources.len..]) |*cell| cell.* = .null_value;
        }

        /// ALTER TABLE: copies every row slot and version of `source` into
        /// `destination` (reset with the new definition), keeping rowids,
        /// generations and MVCC headers; new column i reads old column
        /// sources[i], or fills[i] when sources[i] is added_column. The caller checked
        /// capacity. Committed summaries are rebuilt at publication.
        pub fn copyRelayout(destination: *Table, source: *const Table, sources: []const ColumnNumber, fills: []const V.Cell) void {
            exclusive.require();
            destination.truncate_csn = source.truncate_csn;
            destination.pending_truncate = source.pending_truncate;
            destination.seqscan_hint.slot = 0;
            destination.next_rowid = source.next_rowid;
            destination.row_generation = source.row_generation;
            destination.row_high = source.row_high;
            destination.row_used = source.row_used;
            destination.row_free = source.row_free;
            destination.version_high = source.version_high;
            destination.version_used = source.version_used;
            destination.version_free = source.version_free;
            @memcpy(destination.rows[0..source.row_high], source.rows[0..source.row_high]);
            for (source.versions[0..source.version_high], destination.versions[0..source.version_high], 0..) |*from, *to, version| {
                to.* = from.*;
                if (from.rowLink() != 0) relayoutVersion(destination, source, version, sources, fills);
            }
            rebuildIndexes(destination);
            rebuildHints(destination);
        }

        /// ALTER COLUMN TYPE (ddl-alter, wave 5): copyRelayout without the
        /// index rebuild. The caller rewrites the converted cells of each
        /// row's kept version (setVersionCell), drops every other version
        /// (pruneRow) and then calls finishRelayout.
        pub fn copyRelayoutPending(destination: *Table, source: *const Table, sources: []const ColumnNumber, fills: []const V.Cell) void {
            exclusive.require();
            destination.truncate_csn = source.truncate_csn;
            destination.pending_truncate = source.pending_truncate;
            destination.seqscan_hint.slot = 0;
            destination.next_rowid = source.next_rowid;
            destination.row_generation = source.row_generation;
            destination.row_high = source.row_high;
            destination.row_used = source.row_used;
            destination.row_free = source.row_free;
            destination.version_high = source.version_high;
            destination.version_used = source.version_used;
            destination.version_free = source.version_free;
            @memcpy(destination.rows[0..source.row_high], source.rows[0..source.row_high]);
            for (source.versions[0..source.version_high], destination.versions[0..source.version_high], 0..) |*from, *to, version| {
                to.* = from.*;
                if (from.rowLink() != 0) relayoutVersion(destination, source, version, sources, fills);
            }
        }

        /// Overwrites one cell of a version in place (a table rewrite or
        /// its replay; never a version another snapshot reads).
        pub fn setVersionCell(table: *Table, version: usize, column: usize, cell: V.Cell) void {
            exclusive.require();
            if (comptime integral_enabled) if (integralBank(table)) {
                writeIntegralCell(table, mutableIntegralBytes(table, version), column, &cell);
                return;
            };
            mutableVersionRow(table, version)[column] = cell;
        }

        /// Keeps only version `keep` of row `slot` (null: the row goes).
        /// The indexes are rebuilt afterwards (finishRelayout).
        pub fn pruneRow(table: *Table, slot: u32, keep: ?u32) void {
            exclusive.require();
            const row = &table.rows[slot];
            var ref = row.newest;
            while (ref != 0) {
                const version: u32 = ref - 1;
                ref = table.versions[version].olderLink();
                if (keep != null and keep.? == version) continue;
                freeVersion(table, version);
            }
            if (keep) |version| {
                row.newest = version + 1;
                table.versions[version].setOlderLink(0);
                return;
            }
            row.newest = 0;
            table.row_generation +%= 1;
            row.generation = table.row_generation;
            table.row_used -= 1;
        }

        /// The newest version of row `row` that is committed or was created
        /// by transaction (`slot`, `epoch`) before command `cid` (op 105).
        pub fn versionBefore(table: *const Table, row: usize, slot: u16, epoch: u32, cid: u32) ?u32 {
            var ref = table.rows[row].newest;
            while (ref != 0) {
                const version = &table.versions[ref - 1];
                if (version.creationCsn() != 0) return ref - 1;
                if (version.pendingCreation()) |creation| {
                    if (creation.tx.slot == slot and creation.tx.epoch == epoch and creation.cid < cid) return ref - 1;
                }
                ref = version.olderLink();
            }
            return null;
        }

        /// Index and hint rebuild after copyRelayoutPending or redefinePending.
        pub fn finishRelayout(table: *Table) void {
            exclusive.require();
            rebuildIndexes(table);
            rebuildHints(table);
        }

        /// Replay of ALTER COLUMN TYPE (op 105): redefine without the index
        /// rebuild; the rewritten rows are set next, then finishRelayout.
        pub fn redefinePending(table: *Table, name: V.Name, columns: []const V.Column, constraints: []const Constraint, extras: *const Extras, sources: []const ColumnNumber, fills: []const V.Cell) Error!void {
            exclusive.require();
            // A banked slot takes runs for indexes the definition adds.
            try ensureRuns(table, extras.index_count);
            const size: DefinitionSize = .{ .columns = columns.len, .text = extras.query.len, .constraints = constraints.len, .indexes = extras.index_count };
            const block = try takeRedefinition(table, size);
            errdefer if (comptime dynamic_schema) table.schema_arena.?.release(block);
            if (typedSlot(table)) {
                try relayoutTypedInPlace(table, columns, sources, fills);
            } else for (table.versions[0..table.version_high], 0..) |*entry, version| {
                if (entry.rowLink() != 0) relayoutVersion(table, table, version, sources, fills);
            }
            installRedefinition(table, block, size);
            if (comptime dynamic_schema and integral_enabled) if (integralBank(table)) {
                if (IntegralLayout.forColumns(columns, table.mixed_version_rows)) |layout| storeLayout(table, &layout);
            };
            table.name = name;
            table.column_count = columns.len;
            @memcpy(table.columns[0..columns.len], columns);
            table.primary_column = null;
            for (columns, 0..) |column, index| if (column.primary_key) {
                table.primary_column = index;
            };
            setConstraints(table, constraints);
            const failed = table.view_flags & virtual_errors;
            setExtras(table, extras);
            table.view_flags |= failed;
        }

        /// Replay of ALTER TABLE in place (replay keeps no old snapshots):
        /// relayout every version, install the definition, rebuild indexes.
        pub fn redefine(table: *Table, name: V.Name, columns: []const V.Column, constraints: []const Constraint, extras: *const Extras, sources: []const ColumnNumber, fills: []const V.Cell) Error!void {
            exclusive.require();
            // A banked slot takes runs for indexes the definition adds.
            try ensureRuns(table, extras.index_count);
            const size: DefinitionSize = .{ .columns = columns.len, .text = extras.query.len, .constraints = constraints.len, .indexes = extras.index_count };
            const block = try takeRedefinition(table, size);
            errdefer if (comptime dynamic_schema) table.schema_arena.?.release(block);
            if (typedSlot(table)) {
                try relayoutTypedInPlace(table, columns, sources, fills);
            } else for (table.versions[0..table.version_high], 0..) |*entry, version| {
                if (entry.rowLink() != 0) relayoutVersion(table, table, version, sources, fills);
            }
            installRedefinition(table, block, size);
            if (comptime dynamic_schema and integral_enabled) if (integralBank(table)) {
                if (IntegralLayout.forColumns(columns, table.mixed_version_rows)) |layout| storeLayout(table, &layout);
            };
            table.name = name;
            table.column_count = columns.len;
            @memcpy(table.columns[0..columns.len], columns);
            table.primary_column = null;
            for (columns, 0..) |column, index| if (column.primary_key) {
                table.primary_column = index;
            };
            setConstraints(table, constraints);
            const failed = table.view_flags & virtual_errors;
            setExtras(table, extras);
            table.view_flags |= failed;
            rebuildIndexes(table);
            rebuildHints(table);
        }

        /// Recomputes the committed summary, rollups and scan projection
        /// from the committed view (publication or replay of a relayout).
        pub fn rebuildCommitted(table: *Table, csn: u64) void {
            exclusive.require();
            initSummary(table, csn);
            table.scan_high = 0;
            resetCodecs(table);
            for (0..table.row_high) |slot| {
                if (table.rows[slot].newest == 0) continue;
                if (visible(table, slot)) |version| {
                    summarize(table, version, true, csn);
                    scanPublish(table, version, true);
                } else scanPublish(table, table.rows[slot].newest - 1, false);
            }
            rebuildPresence(table);
        }

        /// Installs constraints after reset(); the caller checked capacity.
        pub fn setConstraints(table: *Table, constraints: []const Constraint) void {
            exclusive.require();
            table.constraint_count = constraints.len;
            @memcpy(table.constraints[0..constraints.len], constraints);
        }

        /// Room for one more constraint than a definition block was sized
        /// for: ALTER TABLE adding a constraint to the table itself. The
        /// rest of the definition stays where it is, for statements of other
        /// sessions that are suspended over it; the list moves to a block of
        /// its own, with room for a few more.
        pub fn reserveConstraint(table: *Table) Error!void {
            exclusive.require();
            const count = table.constraint_count;
            if (count == constraint_capacity) return error.ColumnCapacity;
            if (comptime dynamic_schema) {
                if (count < table.constraints.len) return;
                const arena = table.schema_arena orelse return error.CatalogCapacity;
                const room = @min(constraint_capacity, count + 4);
                const block = arena.acquire(listWords(room, 0) + 1) orelse return error.CatalogCapacity;
                var bytes: []u8 = mem.sliceAsBytes(block);
                const list = takeAligned(Constraint, &bytes, room);
                @memset(list, .{});
                @memcpy(list[0..count], table.constraints[0..count]);
                if (table.constraint_block.len != 0) arena.release(table.constraint_block);
                table.constraint_block = block;
                table.constraints = list;
            }
        }

        /// Adds a constraint after reserveConstraint; its position.
        pub fn appendConstraint(table: *Table, constraint: *const Constraint) usize {
            exclusive.require();
            const position = table.constraint_count;
            table.constraints[position] = constraint.*;
            table.constraint_count = position + 1;
            return position;
        }

        /// Takes the last constraint back (an aborted ALTER).
        pub fn removeLastConstraint(table: *Table) void {
            exclusive.require();
            table.constraint_count -= 1;
            table.constraints[table.constraint_count] = .{};
        }

        /// Constraints enforced by uniqueCheck: UNIQUE and a composite (or
        /// named multi-column) PRIMARY KEY. A single-column primary key uses
        /// the key index instead.
        pub fn scannedUnique(table: *const Table, constraint: *const Constraint) bool {
            return switch (constraint.kind) {
                .check, .foreign, .exclusion => false,
                .unique => true,
                .primary => table.primary_column == null,
            };
        }

        pub const KeyState = union(enum) { free, taken: u32, wait: u16 };

        /// Whether a proposed key can conflict at all: with NULLS DISTINCT
        /// (the default) a key with any NULL member never does.
        pub fn comparableKey(constraint: *const Constraint, cells: *const [config.columns]V.Cell) bool {
            if (constraint.nulls_not_distinct or constraint.kind == .primary) return true;
            for (constraint.keyColumns()) |column| if (cells[column] == .null_value) return false;
            return true;
        }

        /// The NULL rule of a referencing row's FOREIGN KEY: MATCH SIMPLE
        /// skips the check when any key column is NULL; MATCH FULL skips it
        /// only when every key column is NULL and rejects a mix (23503, as
        /// PostgreSQL's RI_FKey_check).
        pub fn foreignKeySkipped(constraint: *const Constraint, cells: *const [config.columns]V.Cell) error{ForeignKeyViolation}!bool {
            var nulls: usize = 0;
            for (constraint.keyColumns()) |column| {
                if (cells[column] == .null_value) nulls += 1;
            }
            if (nulls == 0) return false;
            if (constraint.match_full and nulls != constraint.column_count) return error.ForeignKeyViolation;
            return true;
        }

        /// Whether an update changed any key column of the constraint.
        pub fn keyChanged(constraint: *const Constraint, old: *const [config.columns]V.Cell, new: *const [config.columns]V.Cell) bool {
            for (constraint.keyColumns()) |column| {
                if (@as(V.CellTag, old[column]) != @as(V.CellTag, new[column]) or V.compare(&old[column], &new[column]) != 0) return true;
            }
            return false;
        }

        /// UNIQUE check against the newest state, with exactly the
        /// dirty-snapshot rules of the primary-key keyCheck: a committed live
        /// row or a version this transaction still holds takes the key; a
        /// version created, or deleted, by another live transaction makes the
        /// inserter wait for it. Row `own_slot` (the row being updated) never
        /// conflicts. Scans the version arena: O(versions x key columns).
        pub fn uniqueCheck(table: *const Table, constraint: *const Constraint, cells: *const [config.columns]V.Cell, own_slot: u32, snap: Snapshot) KeyState {
            if (!comparableKey(constraint, cells)) return .free;
            return scanUnique(table, constraint.keyColumns(), cells, own_slot, snap, null) catch unreachable;
        }

        fn scanUnique(table: *const Table, columns: []const ColumnNumber, cells: *const [config.columns]V.Cell, own_slot: u32, snap: Snapshot, control: anytype) Error!KeyState {
            var row_scratch: VersionRowScratch = undefined;
            var waiting: ?u16 = null;
            for (table.versions[0..table.version_high], 0..) |*version, entry| {
                if (comptime @TypeOf(control) != @TypeOf(null)) if (control) |accounting| try accounting.checkpoint();
                if (version.rowLink() == 0 or version.rowSlot() == own_slot) continue;
                if (!sameColumns(columns, borrowVersionKeys(table, entry, &row_scratch), cells)) continue;
                if (classify(version, entry, snap, &waiting)) |state| return state;
            }
            return if (waiting) |slot| .{ .wait = slot } else .free;
        }

        /// Prepare a free table slot for a new definition. Unused capacity is
        /// neither cleared nor read; only both indices are reset.
        pub fn reset(table: *Table, oid: u32, name: V.Name, columns: []const V.Column) void {
            exclusive.require();
            table.oid = oid;
            table.name = name;
            if (comptime integral_enabled) if (integralBank(table)) {
                storeLayout(table, &IntegralLayout.forColumns(columns, table.mixed_version_rows).?);
            };
            table.column_count = columns.len;
            @memcpy(table.columns[0..columns.len], columns);
            table.primary_column = null;
            for (columns, 0..) |column, index| if (column.primary_key) {
                table.primary_column = index;
            };
            table.namespace = 2200;
            table.primary_constraint_oid = 0;
            table.primary_index_oid = 0;
            table.pending_late_primary = false;
            table.constraint_count = 0;
            table.heap_layout = 100;
            setExtras(table, &.{});
            table.truncate_csn = 0;
            table.pending_truncate = .{};
            table.next_rowid = 1;
            table.dead_csn = 0;
            table.pending_drop = false;
            table.row_high = 0;
            clearSlotsAbove(table);
            table.seqscan_hint.slot = 0;
            table.row_used = 0;
            table.row_free = 0;
            table.version_high = 0;
            table.version_used = 0;
            table.version_free = 0;
            table.scan_high = 0;
            resetCodecs(table);
            @memset(table.column_order[0..], .{});
            table.primary_directory = .{};
            clearSummary(table, false, 0);
            @memset(table.integer_bounds[0..], .{});
            resetRollups(table);
            @memset(table.row_index[0..], 0);
            if (table.primary_column != null) @memset(table.key_index[0..], 0);
        }

        /// Copy a live table's observable state into distinct storage.
        pub fn copyTable(destination: *Table, source: *const Table) void {
            exclusive.require();
            destination.oid = source.oid;
            destination.name = source.name;
            destination.column_count = source.column_count;
            @memcpy(destination.columns[0..source.column_count], source.columns[0..source.column_count]);
            if (comptime integral_enabled) if (integralBank(destination)) {
                storeLayout(destination, &IntegralLayout.forColumns(destination.columns[0..destination.column_count], destination.mixed_version_rows).?);
            };
            destination.namespace = source.namespace;
            destination.primary_constraint_oid = source.primary_constraint_oid;
            destination.primary_index_oid = source.primary_index_oid;
            destination.constraint_count = source.constraint_count;
            @memcpy(destination.constraints[0..source.constraint_count], source.constraints[0..source.constraint_count]);
            setExtras(destination, &extrasOf(source));
            // Entries are version indices, identical in an inline copy; an
            // external copy rehashes them for its own masks (below).
            if (comptime !config.external_storage) destination.index_slots = source.index_slots;
            destination.primary_column = source.primary_column;
            destination.primary_directory = source.primary_directory;
            if (comptime dynamic_schema) {
                const width = source.column_count;
                @memcpy(destination.column_order[0..width], source.column_order[0..width]);
                const columns = destination.summary.columns;
                destination.summary = source.summary;
                destination.summary.columns = columns;
                @memcpy(columns[0..width], source.summary.columns[0..width]);
                @memcpy(destination.integer_bounds[0..width], source.integer_bounds[0..width]);
            } else {
                destination.column_order = source.column_order;
                destination.summary = source.summary;
                destination.integer_bounds = source.integer_bounds;
            }
            copyRollups(destination, source);
            destination.truncate_csn = source.truncate_csn;
            destination.pending_truncate = source.pending_truncate;
            destination.next_rowid = source.next_rowid;
            destination.row_generation = source.row_generation;
            destination.row_high = source.row_high;
            destination.seqscan_hint.slot = 0;
            destination.row_used = source.row_used;
            destination.row_free = source.row_free;
            destination.version_high = source.version_high;
            destination.version_used = source.version_used;
            destination.version_free = source.version_free;
            const copy_projection = hasCompactScan(destination) and hasCompactScan(source);
            destination.scan_high = 0;
            resetCodecs(destination);
            if (copy_projection) {
                destination.scan_high = source.scan_high;
                // The i64 element copy below covers each narrow column's bytes.
                if (comptime dynamic_schema) {
                    @memcpy(destination.scan_codec[0..source.column_count], source.scan_codec[0..source.column_count]);
                } else destination.scan_codec = source.scan_codec;
                for (destination.scan_codec[0..]) |*codec| if (codec.dict == .active) {
                    codec.dict = .failed;
                };
                @memcpy(destination.scan_live[0..source.scan_high], source.scan_live[0..source.scan_high]);
                const lanes = @min(destination.scan_columns, source.scan_columns);
                const words = (source.scan_high + 63) / 64;
                for (lanes..destination.scan_columns) |column| @memset(destination.scan_nonnull[column * planeWords(destination) ..][0..words], 0);
                for (0..lanes) |column| @memcpy(destination.scan_nonnull[column * planeWords(destination) ..][0..words], nonnullPlane(source, column)[0..words]);
                for (0..lanes) |column| @memcpy(destination.scan_values[column * destination.rows.len..][0..source.scan_high], source.scan_values[column * source.rows.len..][0..source.scan_high]);
                if(comptime presence_enabled) {
                    const blocks=(source.scan_high+63)/64;
                    for(0..lanes) |column| @memcpy(destination.scan_presence[presenceAt(destination,column,0)..][0..blocks*4],source.scan_presence[presenceAt(source,column,0)..][0..blocks*4]);
                }
                if (comptime zones_enabled) scan_zones.copy(destination.scan_zones, destination.rows.len, source.scan_zones, source.rows.len, lanes, scan_zones.zoneCount(source.scan_high));
            }
            @memcpy(destination.rows[0..source.row_high], source.rows[0..source.row_high]);
            @memcpy(destination.versions[0..source.version_high], source.versions[0..source.version_high]);
            if (comptime split_versions) {
                for (source.versions[0..source.version_high], 0..) |*entry, version| {
                    if (entry.rowLink() == 0) continue;
                    if (comptime integral_enabled) if (integralBank(destination)) {
                        var row_scratch: VersionRowScratch = undefined;
                        writeIntegral(destination, version, borrowVersionRow(source, version, &row_scratch));
                        continue;
                    };
                    copyVersionRow(source, version, mutableVersionRow(destination, version));
                }
            }
            if (comptime config.external_storage) {
                @memset(destination.row_index, 0);
                @memset(destination.key_index, 0);
                for (0..destination.row_high) |slot| if (destination.rows[slot].newest != 0) indexRow(destination, @intCast(slot));
                if (destination.primary_column != null) for (0..destination.version_high) |version| {
                    if (destination.versions[version].rowLink() != 0) indexKeyOnly(destination, @intCast(version));
                };
                rebuildSecondary(destination);
            } else {
                destination.row_index = source.row_index;
                if (source.primary_column != null) destination.key_index = source.key_index;
            }
            if (!copy_projection and hasCompactScan(destination)) rebuildScanFromVersions(destination);
        }

        pub inline fn hasCompactScan(table: *const Table) bool {
            return compact_enabled and table.scan_values.len != 0;
        }

        /// The copy has no active writers. Build the optional projection from
        /// committed versions, initializing holes and trailing deleted slots.
        fn rebuildScanFromVersions(table: *Table) void {
            exclusive.require();
            resetCodecs(table);
            scanEnsure(table, table.row_high);
            for (0..table.row_high) |slot| {
                if (visible(table, slot)) |version| scanPublish(table, version, true);
            }
        }

        fn scanEnsure(table: *Table, high: usize) void {
            if (high <= table.scan_high) return;
            if(comptime presence_enabled) {
                const first=(table.scan_high+63)/64;const end=(high+63)/64;
                for(0..table.scan_columns) |column| @memset(table.scan_presence[presenceAt(table,column,first)..][0..(end-first)*4],0);
            }
            if (comptime zones_enabled) scan_zones.clear(table.scan_zones, table.rows.len, table.scan_columns,
                scan_zones.zoneCount(table.scan_high), scan_zones.zoneCount(high));
            @memset(table.scan_live[table.scan_high..high], 0);
            // Bits past scan_high in its last word are clear already.
            const first_word = (table.scan_high + 63) / 64;
            const end_word = (high + 63) / 64;
            for (0..table.scan_columns) |column| @memset(table.scan_nonnull[column * planeWords(table) ..][first_word..end_word], 0);
            for (0..scanLanes(table)) |column| {
                const width = slotWidth(table, column);
                @memset(columnBytes(table, column)[table.scan_high * width .. high * width], 0);
            }
            table.scan_high = high;
        }

        /// Narrow committed projection (docs/SQL_NARROW_SCAN.md).
        ///
        /// Column c owns the bytes of its i64 region of scan_values,
        /// [c * rows.len * 8, (c + 1) * rows.len * 8). Slot s stores its value
        /// v as the unsigned offset v - base in `width` bytes at byte
        /// s * width (width 1, 2 or 4), or v itself as a raw i64 (width 8,
        /// base 0). NULL and non-integral cells store offset 0; readers test
        /// the column's non-NULL plane (nonnullPlane). The narrow form never needs more
        /// than the region, so the capacity ledger is unchanged.
        ///
        /// Only publication (scanPublish, rebuilds, compaction and copies)
        /// changes an encoding, and it rewrites the whole column before it
        /// returns. Readers may use the projection only while no publication
        /// runs (the read-context contract), so a reader sees one encoding.
        pub const ScanCodec = struct {
            /// Bytes per slot: 1, 2, 4, or 8 for raw i64.
            width: u8 = 1,
            /// Value of offset 0; 0 when the width is 8.
            base: i64 = 0,
            /// [low, high] holds every value published since the last rebuild
            /// (deleted and replaced values included; never narrowed).
            known: bool = false,
            low: i64 = 0,
            high: i64 = 0,
            /// Whole-column re-encodings since the last rebuild.
            reencodes: u32 = 0,
            /// TEXT/VARCHAR columns: dictionary codes in the region instead.
            dict: DictState = .none,
            /// Distinct strings and string bytes held by the dictionary.
            dict_count: u32 = 0,
            dict_used: u32 = 0,
        };

        /// A text column's dictionary: `active` while every published value
        /// has a code; `failed` (until the next rebuild) once one did not fit.
        pub const DictState = enum(u8) { none, active, failed };

        /// One dictionary string: bytes [offset, offset + len) of the string area.
        pub const DictEntry = extern struct { offset: u32, len: u32 };

        /// A dictionary column's region (rows.len * 8 bytes): u16 codes per
        /// slot, an open-addressing table of u16 entry numbers (+1, 0 empty),
        /// the entries, then the string bytes. Up to rows.len / 8 distinct
        /// values (and 32767); tables under 64 rows keep no dictionary.
        pub const DictLayout = struct {
            capacity: usize,
            slots: usize,
            slots_at: usize,
            entries_at: usize,
            bytes_at: usize,
            bytes_len: usize,

            pub fn of(rows: usize) ?DictLayout {
                if (rows < 64) return null;
                const capacity: usize = @min(rows / 8, 32767);
                var slots: usize = 2;
                while (slots < capacity * 2) slots *= 2;
                const slots_at = rows * 2;
                const entries_at = (slots_at + slots * 2 + 7) & ~@as(usize, 7);
                const bytes_at = entries_at + capacity * @sizeOf(DictEntry);
                const region = rows * @sizeOf(i64);
                if (bytes_at >= region) return null;
                const bytes_len = region - bytes_at;
                return .{ .capacity = capacity, .slots = slots, .slots_at = slots_at, .entries_at = entries_at,
                    .bytes_at = bytes_at, .bytes_len = bytes_len };
            }
        };

        /// A read-only view of an active text dictionary.
        pub const TextCodes = struct {
            codes: [*]const u16,
            entries: [*]const DictEntry,
            bytes: [*]const u8,
            count: usize,

            pub inline fn text(view: TextCodes, code: usize) []const u8 {
                const entry = view.entries[code];
                return view.bytes[entry.offset..][0..entry.len];
            }
        };

        /// The dictionary codes of a TEXT/VARCHAR column, when every
        /// published value of it has one.
        pub fn textCodes(table: *const Table, column: usize) ?TextCodes {
            const codec = table.scan_codec[column];
            if (codec.dict != .active) return null;
            const layout = DictLayout.of(table.rows.len) orelse return null;
            const region = @as([*]const u8, @ptrCast(table.scan_values.ptr)) + column * table.rows.len * @sizeOf(i64);
            return .{ .codes = @ptrCast(@alignCast(region)), .entries = @ptrCast(@alignCast(region + layout.entries_at)),
                .bytes = region + layout.bytes_at, .count = codec.dict_count };
        }

        fn dictColumn(table: *const Table, column: usize) bool {
            return switch (table.columns[column].data_type) {
                // A column that may hold compressed values has no dictionary:
                // the compact projection and its scans read plain bytes only.
                .text, .varchar => table.scan_codec[column].dict != .failed and !table.columns[column].not_null_state.packs,
                else => false,
            };
        }

        fn dictHash(bytes: []const u8) usize {
            var hash: u64 = 0xcbf29ce484222325;
            for (bytes) |byte| hash = (hash ^ byte) *% 0x100000001b3;
            return @truncate(hash ^ (hash >> 29));
        }

        /// Publication of a text value into a dictionary column.
        fn scanStoreText(table: *Table, column: usize, slot: usize, value: *const V.Text) void {
            exclusive.require();
            const codec = &table.scan_codec[column];
            const layout = DictLayout.of(table.rows.len) orelse {
                codec.dict = .failed;
                return;
            };
            const region = columnBytes(table, column);
            const codes: [*]u16 = @ptrCast(@alignCast(region));
            if (codec.dict == .none) {
                // Earlier slots of this column published only NULLs.
                @memset(codes[0..table.scan_high], 0);
                @memset(@as([*]u16, @ptrCast(@alignCast(region + layout.slots_at)))[0..layout.slots], 0);
                codec.dict = .active;
                codec.dict_count = 0;
                codec.dict_used = 0;
            }
            if (value.indirect()) {
                codec.dict = .failed;
                return;
            }
            const bytes = value.slice();
            const slots: [*]u16 = @ptrCast(@alignCast(region + layout.slots_at));
            const entries: [*]DictEntry = @ptrCast(@alignCast(region + layout.entries_at));
            const strings = region + layout.bytes_at;
            var at = dictHash(bytes) & (layout.slots - 1);
            const code: u16 = while (true) : (at = (at + 1) & (layout.slots - 1)) {
                const entry = slots[at];
                if (entry == 0) {
                    if (codec.dict_count == layout.capacity or bytes.len > layout.bytes_len - codec.dict_used) {
                        codec.dict = .failed;
                        return;
                    }
                    const added: u16 = @intCast(codec.dict_count);
                    entries[added] = .{ .offset = codec.dict_used, .len = @intCast(bytes.len) };
                    @memcpy(strings[codec.dict_used..][0..bytes.len], bytes);
                    codec.dict_used += @intCast(bytes.len);
                    codec.dict_count += 1;
                    slots[at] = added + 1;
                    break added;
                }
                const known = entries[entry - 1];
                if (known.len == bytes.len and mem.eql(u8, strings[known.offset..][0..known.len], bytes)) break entry - 1;
            };
            codes[slot] = code;
        }

        /// Publication of a NULL or unprojected cell.
        fn scanStoreNull(table: *Table, column: usize, slot: usize) void {
            exclusive.require();
            if (table.scan_codec[column].dict == .active) {
                @as([*]u16, @ptrCast(@alignCast(columnBytes(table, column))))[slot] = 0;
            } else storeOffset(columnBytes(table, column), table.scan_codec[column].width, slot, 0);
        }

        /// Bytes per slot of a column's stored element.
        inline fn slotWidth(table: *const Table, column: usize) usize {
            return if (table.scan_codec[column].dict == .active) 2 else table.scan_codec[column].width;
        }

        /// Largest offset a width can hold.
        pub inline fn widthCap(width: u8) u64 {
            return if (width >= 8) ~@as(u64, 0) else (@as(u64, 1) << @intCast(8 * @as(u32, width))) - 1;
        }

        /// A read-only view of one narrow column.
        pub const ScanColumn = struct {
            bytes: [*]const u8,
            width: u8,
            base: i64,

            pub inline fn wide16(column: ScanColumn) [*]const u16 {
                return @ptrCast(@alignCast(column.bytes));
            }
            pub inline fn wide32(column: ScanColumn) [*]const u32 {
                return @ptrCast(@alignCast(column.bytes));
            }
            pub inline fn raw(column: ScanColumn) [*]const i64 {
                return @ptrCast(@alignCast(column.bytes));
            }
            /// The stored offset of `slot` (the raw bits when the width is 8).
            pub inline fn offset(column: ScanColumn, slot: usize) u64 {
                return switch (column.width) {
                    1 => column.bytes[slot],
                    2 => column.wide16()[slot],
                    4 => column.wide32()[slot],
                    else => @bitCast(column.raw()[slot]),
                };
            }
            pub inline fn get(column: ScanColumn, slot: usize) i64 {
                return switch (column.width) {
                    1 => column.base +% @as(i64, column.bytes[slot]),
                    2 => column.base +% @as(i64, column.wide16()[slot]),
                    4 => column.base +% @as(i64, column.wide32()[slot]),
                    else => column.raw()[slot],
                };
            }
            /// The values of slots [start, start + out.len).
            pub fn decode(column: ScanColumn, start: usize, out: []i64) void {
                const base = column.base;
                switch (column.width) {
                    1 => for (column.bytes[start..][0..out.len], out) |stored, *value| {
                        value.* = base +% @as(i64, stored);
                    },
                    2 => for (column.wide16()[start..][0..out.len], out) |stored, *value| {
                        value.* = base +% @as(i64, stored);
                    },
                    4 => for (column.wide32()[start..][0..out.len], out) |stored, *value| {
                        value.* = base +% @as(i64, stored);
                    },
                    else => @memcpy(out, column.raw()[start..][0..out.len]),
                }
            }
            /// The values of slots [start, start + buffer.len): the column
            /// itself when it is raw, otherwise decoded into `buffer`.
            pub fn block(column: ScanColumn, start: usize, buffer: []i64) []const i64 {
                if (column.width >= 8) return column.raw()[start..][0..buffer.len];
                column.decode(start, buffer);
                return buffer;
            }
            /// (value - low) mod 2^64 for slots [start, start + out.len), as
            /// u32: the caller proved every value is in [low, low + 2^32).
            pub fn indexes(column: ScanColumn, start: usize, low: i64, out: []u32) void {
                const shift: u64 = @as(u64, @bitCast(column.base)) -% @as(u64, @bitCast(low));
                switch (column.width) {
                    1 => for (column.bytes[start..][0..out.len], out) |stored, *index| {
                        index.* = @truncate(@as(u64, stored) +% shift);
                    },
                    2 => for (column.wide16()[start..][0..out.len], out) |stored, *index| {
                        index.* = @truncate(@as(u64, stored) +% shift);
                    },
                    4 => for (column.wide32()[start..][0..out.len], out) |stored, *index| {
                        index.* = @truncate(@as(u64, stored) +% shift);
                    },
                    else => for (column.raw()[start..][0..out.len], out) |stored, *index| {
                        index.* = @truncate(@as(u64, @bitCast(stored)) -% @as(u64, @bitCast(low)));
                    },
                }
            }
        };

        pub inline fn scanColumn(table: *const Table, column: usize) ScanColumn {
            const codec = table.scan_codec[column];
            return .{ .bytes = @as([*]const u8, @ptrCast(table.scan_values.ptr)) + column * table.rows.len * @sizeOf(i64),
                .width = codec.width, .base = codec.base };
        }

        /// Words of one column's non-NULL plane.
        inline fn planeWords(table: *const Table) usize {
            return (table.rows.len + 63) / 64;
        }

        /// The non-NULL bits of `column`: bit slot % 64 of word slot / 64.
        /// A scan reads one word per 64 slots of each nullable column it
        /// tests and nothing for a column known to hold no NULL. Publication
        /// changes one slot's bit with one store of its word, so the other
        /// 63 slots read the same before and after.
        pub inline fn nonnullPlane(table: *const Table, column: usize) [*]const u64 {
            return table.scan_nonnull.ptr + column * planeWords(table);
        }

        /// A column's non-NULL plane, or null for a column no row of which
        /// needs the test.
        pub const NullPlane = ?[*]const u64;

        /// Whether the value at `slot` is present: always without a plane.
        pub inline fn present(plane: NullPlane, slot: usize) bool {
            const words = plane orelse return true;
            return ((words[slot / 64] >> @intCast(slot % 64)) & 1) != 0;
        }

        pub inline fn nonnullAt(table: *const Table, column: usize, slot: usize) bool {
            return present(nonnullPlane(table, column), slot);
        }

        /// Bit i: slot start + i holds a value of `column`, for the slots
        /// [start, start + count), count at most 64.
        pub inline fn nonnullBlock(table: *const Table, column: usize, start: usize, count: usize) u64 {
            const words = nonnullPlane(table, column);
            const shift = start % 64;
            var bits = words[start / 64] >> @intCast(shift);
            if (shift != 0 and count > 64 - shift) bits |= words[start / 64 + 1] << @intCast(64 - shift);
            return if (count >= 64) bits else bits & ((@as(u64, 1) << @intCast(count)) - 1);
        }

        fn setNonnull(table: *Table, column: usize, slot: usize, value: bool) void {
            exclusive.require();
            const word = &table.scan_nonnull[column * planeWords(table) + slot / 64];
            const bit = @as(u64, 1) << @intCast(slot % 64);
            word.* = if (value) word.* | bit else word.* & ~bit;
        }

        /// The committed projection's value of `column` at `slot`.
        pub inline fn scanValue(table: *const Table, column: usize, slot: usize) i64 {
            return scanColumn(table, column).get(slot);
        }

        fn columnBytes(table: *Table, column: usize) [*]u8 {
            return @as([*]u8, @ptrCast(table.scan_values.ptr)) + column * table.rows.len * @sizeOf(i64);
        }

        inline fn storeOffset(bytes: [*]u8, width: u8, slot: usize, offset: u64) void {
            switch (width) {
                1 => bytes[slot] = @intCast(offset),
                2 => @as([*]u16, @ptrCast(@alignCast(bytes)))[slot] = @intCast(offset),
                4 => @as([*]u32, @ptrCast(@alignCast(bytes)))[slot] = @intCast(offset),
                else => @as([*]u64, @ptrCast(@alignCast(bytes)))[slot] = offset,
            }
        }

        inline fn codecFits(codec: ScanCodec, value: i64) bool {
            if (codec.width >= 8) return true;
            const delta = @as(i128, value) - codec.base;
            return delta >= 0 and delta <= widthCap(codec.width);
        }

        inline fn codecOffset(codec: ScanCodec, value: i64) u64 {
            return if (codec.width >= 8) @bitCast(value) else @intCast(@as(i128, value) - codec.base);
        }

        /// The projection is rebuilt from nothing: every column restarts at
        /// one byte with an empty hull.
        fn resetCodecs(table: *Table) void {
            exclusive.require();
            @memset(table.scan_codec[0..], .{});
        }

        /// Copy one slot's encoded value to another slot of the same column.
        fn moveScanSlot(table: *Table, from: usize, to: usize) void {
            exclusive.require();
            for (0..scanLanes(table)) |column| {
                setNonnull(table, column, to, nonnullAt(table, column, from));
                if (table.scan_codec[column].dict == .active) {
                    const codes: [*]u16 = @ptrCast(@alignCast(columnBytes(table, column)));
                    codes[to] = codes[from];
                    continue;
                }
                const view = scanColumn(table, column);
                storeOffset(columnBytes(table, column), view.width, to, view.offset(from));
            }
        }

        fn clearScanSlot(table: *Table, slot: usize) void {
            exclusive.require();
            for (0..scanLanes(table)) |column| {
                setNonnull(table, column, slot, false);
                scanStoreNull(table, column, slot);
            }
        }

        /// Publication: record `value` for `slot` of `column`, re-encoding the
        /// column first when the value is outside its current range.
        fn scanStore(table: *Table, column: usize, slot: usize, value: i64) void {
            exclusive.require();
            const codec = &table.scan_codec[column];
            if (!codec.known) {
                codec.* = .{ .width = codec.width, .base = codec.base, .known = true, .low = value, .high = value, .reencodes = codec.reencodes };
            } else {
                codec.low = @min(codec.low, value);
                codec.high = @max(codec.high, value);
            }
            if (!codecFits(codec.*, value)) reencode(table, column);
            storeOffset(columnBytes(table, column), codec.width, slot, codecOffset(codec.*, value));
        }

        /// Rewrites slots [0, scan_high) of `column` for its grown hull: the
        /// narrowest width (never narrower than now) holding the hull, with
        /// equal room left on both sides. Amortized cost: the width grows at
        /// most three times; at a fixed width a re-encoding happens only when
        /// the hull outgrew one side's room, and the new room is half of the
        /// old one (room' = (cap - span') / 2 with span' >= span + room), so
        /// a column is rewritten at most 3 + 8 + 16 + 32 times per rebuild.
        fn reencode(table: *Table, column: usize) void {
            exclusive.require();
            const codec = &table.scan_codec[column];
            const old = codec.*;
            const span: u64 = @intCast(@as(i128, old.high) - old.low);
            var width: u8 = 8;
            for ([_]u8{ 1, 2, 4 }) |candidate| {
                if (candidate >= old.width and span <= widthCap(candidate)) {
                    width = candidate;
                    break;
                }
            }
            var base: i64 = 0;
            if (width < 8) {
                const room = @divTrunc(@as(i128, widthCap(width)) - @as(i128, span), 2);
                base = @intCast(@max(@as(i128, -0x8000000000000000), @as(i128, old.low) - room));
            }
            const next: ScanCodec = .{ .width = width, .base = base, .known = true, .low = old.low, .high = old.high, .reencodes = old.reencodes + 1 };
            const view: ScanColumn = .{ .bytes = columnBytes(table, column), .width = old.width, .base = old.base };
            const bytes = columnBytes(table, column);
            const count = table.scan_high;
            // A wider element at slot s covers old elements at slots >= s, so
            // widen from the top; an equal width rewrites in place.
            var index: usize = count;
            while (index > 0) {
                index -= 1;
                const value = view.get(index);
                // Holes, NULLs and other cells outside the hull store 0.
                const stored: u64 = if (codecFits(next, value)) codecOffset(next, value) else 0;
                storeOffset(bytes, width, index, stored);
            }
            codec.* = next;
        }

        pub fn zoneWords(rows: usize) Error!usize {
            return scan_zones.words(rows, config.columns) orelse error.InvalidParameterValue;
        }

        /// What a zone's hull proves about `column op literal` over the
        /// block [start, start + count). Snapshot-safe projection only.
        pub inline fn zoneOutcome(table: *const Table, column: usize, start: usize, count: usize, op: ZoneCompare, literal: i64) scan_zones.Outcome {
            if (comptime !zones_enabled) return .compare;
            const result = scan_zones.outcome(table.scan_zones, table.rows.len, table.scan_high, column, start, count, op, literal);
            if (comptime config.path_stats) if (result != .compare) {
                zone_decided[@intFromBool(result == .all)] += 1;
            };
            return result;
        }
        /// Blocks this thread's comparisons decided from zone hulls alone:
        /// [rejected, accepted] (config.path_stats). Helper lanes count their own.
        pub threadlocal var zone_decided: if (config.path_stats) [2]usize else void = if (config.path_stats) .{ 0, 0 } else {};
        pub fn zoneDecided() *[2]usize {
            if (comptime !config.path_stats) @compileError("zone counters require path_stats");
            return &zone_decided;
        }

        fn presenceAt(table:*const Table,column:usize,block:usize) usize {
            return (column*((table.rows.len+63)/64)+block)*4;
        }
        fn presenceAdd(table:*Table,slot:usize,column:usize,value:i64) void {
            const residue:u8=@truncate(@as(u64,@bitCast(value)));
            table.scan_presence[presenceAt(table,column,slot/64)+residue/64]|=@as(u64,1)<<@as(u6,@truncate(residue));
        }
        /// Absence is definitive; presence can be a residue collision or a
        /// retained old/deleted value. Call only on a snapshot-safe projection.
        pub fn blockMayContain(table:*const Table,column:usize,start:usize,count:usize,value:i64) bool {
            if(comptime !presence_enabled) return true;
            if (table.scan_presence.len == 0) return true;
            if(start%64!=0 or count>64 or start>=table.scan_high or count>table.scan_high-start) return true;
            const residue:u8=@truncate(@as(u64,@bitCast(value)));
            return table.scan_presence[presenceAt(table,column,start/64)+residue/64]&(@as(u64,1)<<@as(u6,@truncate(residue)))!=0;
        }
        fn rebuildPresence(table:*Table) void {
            if(comptime presence_enabled) {
                if (table.scan_presence.len == 0) return;
                const blocks=(table.scan_high+63)/64;
                for(0..table.scan_columns) |column| @memset(table.scan_presence[presenceAt(table,column,0)..][0..blocks*4],0);
                if (comptime zones_enabled) scan_zones.clear(table.scan_zones, table.rows.len, table.scan_columns, 0, scan_zones.zoneCount(table.scan_high));
                for(0..table.scan_high) |slot| {
                    if(table.scan_live[slot]==0) continue;
                    for(0..table.column_count) |column| {
                        const ty=table.columns[column].data_type;
                        if(ty!=.integer and ty!=.integer32 and ty!=.smallint and ty!=.oid and ty!=.date) continue;
                        if(nonnullAt(table,column,slot)) {
                            const value=scanValue(table,column,slot);
                            presenceAdd(table,slot,column,value);
                            if (comptime zones_enabled) scan_zones.add(table.scan_zones, table.rows.len, column, slot, value);
                        }
                    }
                }
            }
        }

        /// Publication/replay only, after durable success. Private versions and
        /// aborts never alter this projection. No allocation or fallible work.
        pub fn scanPublish(table: *Table, version: u32, live: bool) void {
            exclusive.require();
            var row_scratch: VersionRowScratch = undefined;
            if (comptime compact_enabled) {
                if (!hasCompactScan(table)) return;
                const entry = &table.versions[version];
                const slot = entry.rowSlot();
                scanEnsure(table, @as(usize, slot) + 1);
                table.scan_live[slot] = @intFromBool(live);
                for (versionValues(table, version, &row_scratch), 0..) |*cell, column| {
                    setNonnull(table, column, slot, cell.* != .null_value);
                    switch (cell.*) {
                        .integer => scanStore(table, column, slot, cell.integer),
                        .date => scanStore(table, column, slot, cell.date),
                        .text => |*text| if (dictColumn(table, column)) scanStoreText(table, column, slot, text) else scanStoreNull(table, column, slot),
                        else => scanStoreNull(table, column, slot),
                    }
                    if(comptime presence_enabled) if(live and (cell.*==.integer or cell.*==.date)) {
                        const value=scanValue(table,column,slot);
                        presenceAdd(table,slot,column,value);
                        if (comptime zones_enabled) scan_zones.add(table.scan_zones, table.rows.len, column, slot, value);
                    };
                }
            }
        }

        /// One slot's non-NULL bit of `column` in the projection. The word
        /// is shared (with the row's other columns), so it is read and
        /// written back: the table's readers are out.
        fn setNonnull(table: *Table, column: usize, slot: usize, value: bool) void {
            exclusive.require();
            const word = &table.scan_nonnull[slot];
            const bit = columnBit(column);
            word.* = if (value) word.* | bit else word.* & ~bit;
        }

        /// Whether publishing `after` where `before` was published leaves
        /// the projection of `column` as it is.
        fn sameProjected(table: *const Table, column: usize, before: *const V.Cell, after: *const V.Cell) bool {
            if ((before.* == .null_value) != (after.* == .null_value)) return false;
            return switch (after.*) {
                .integer => |value| before.* == .integer and before.integer == value,
                .date => |value| before.* == .date and before.date == value,
                // Only the text of a dictionary column is projected.
                .text => |*text| !dictColumn(table, column) or (before.* == .text and !text.indirect() and !before.text.indirect() and
                    mem.eql(u8, text.slice(), before.text.slice())),
                else => before.* != .integer and before.* != .date and before.* != .text,
            };
        }

        /// scanPublish of an UPDATE's new row over its old one, which the
        /// projection holds: only the columns whose value changed.
        fn scanUpdate(table: *Table, version: u32, before: []const V.Cell, after: []const V.Cell) void {
            exclusive.require();
            if (comptime compact_enabled) {
                if (!hasCompactScan(table)) return;
                const slot = table.versions[version].rowSlot();
                if (slot >= table.scan_high or table.scan_live[slot] == 0) return scanPublish(table, version, true);
                for (before, after, 0..) |*old, *cell, column| {
                    if (sameProjected(table, column, old, cell)) continue;
                    setNonnull(table, column, slot, cell.* != .null_value);
                    switch (cell.*) {
                        .integer => scanStore(table, column, slot, cell.integer),
                        .date => scanStore(table, column, slot, cell.date),
                        .text => |*text| if (dictColumn(table, column)) scanStoreText(table, column, slot, text) else scanStoreNull(table, column, slot),
                        else => scanStoreNull(table, column, slot),
                    }
                    if (comptime presence_enabled) if (cell.* == .integer or cell.* == .date) {
                        const value = scanValue(table, column, slot);
                        presenceAdd(table, slot, column, value);
                        if (comptime zones_enabled) scan_zones.add(table.scan_zones, table.rows.len, column, slot, value);
                    };
                }
            }
        }

        pub fn created(version: *const Version, snap: Snapshot) bool {
            if (version.pendingCreation()) |creation| return snap.own(creation.tx) and creation.cid < snap.cid;
            return version.creationCsn() <= snap.csn;
        }

        pub fn deleted(version: *const Version, snap: Snapshot) bool {
            if (!version.hasDeletion()) return false;
            if (version.pendingDeletion()) |deletion| return snap.own(deletion.tx) and deletion.cid < snap.cid;
            return version.deletionCsn() <= snap.csn;
        }

        pub fn publishTruncate(table: *Table, csn: u64) void {
            exclusive.require();
            table.truncate_csn = csn;
            table.pending_truncate = .{};
            table.seqscan_hint.slot = 0;
            if (table.summary.valid) table.summary.csn = csn;
        }

        /// The version of `slot` visible to `snap`, if any.
        pub fn visibleAt(table: *const Table, slot: usize, snap: Snapshot) ?u32 {
            var ref = table.rows[slot].newest;
            while (ref != 0) {
                countPath("versions_visited");
                const version = &table.versions[ref - 1];
                if (created(version, snap)) {
                    if (deleted(version, snap)) return null;
                    if (table.truncate_csn > snap.csn and version.creationCsn() != 0) return null;
                    const truncated = &table.pending_truncate;
                    if (snap.own(truncated.owner) and truncated.cid < snap.cid) {
                        const creation = version.pendingCreation() orelse return null;
                        if (creation.cid < truncated.cid) return null;
                    }
                    return ref - 1;
                }
                ref = version.olderLink();
            }
            return null;
        }

        /// Committed view: the newest stamped version, unless it is dead.
        pub fn visible(table: *const Table, slot: usize) ?u32 {
            return visibleAt(table, slot, committed_view);
        }

        /// PostgreSQL's heap tuples per 8 kB page for rows of the table:
        /// MAXALIGNed header and data plus a line pointer each, varlena
        /// values counted as short ones of 8 bytes, the fillfactor's free
        /// space kept back, at most MaxHeapTuplesPerPage (291).
        pub fn heapTuplesPerPage(table: *const Table) u32 {
            var data: u32 = 0;
            for (table.columns[0..table.column_count]) |*column| {
                const info = types.typeInfo(column.data_type);
                const alignment: u32 = switch (info.alignment) {
                    'c' => 1,
                    's' => 2,
                    'd' => 8,
                    else => 4,
                };
                if (info.len > 0) {
                    data = (data + alignment - 1) / alignment * alignment + @as(u32, @intCast(info.len));
                } else data += 8;
            }
            const tuple = (24 + data + 7) / 8 * 8 + 4;
            const fill: u32 = @max(10, @min(100, table.heap_layout & 0x7f));
            const usable: u32 = 8168 - 8192 * (100 - fill) / 100;
            return @max(1, @min(291, usable / tuple));
        }

        /// The xid a transaction's own writes carry: pg_current_xact_id's
        /// (the transaction's epoch + 2, Database's xact_id).
        pub fn pendingXid(tx: TxRef) u32 {
            return @truncate(@as(u64, tx.epoch) + 2);
        }

        /// The system columns ctid, xmin, cmin, xmax, cmax PostgreSQL shows
        /// for `version`, computed only for a query that names them: ctid
        /// is the version's arena position in heap pages of the table's
        /// rows; xmin / xmax the writing transaction's xid while pending
        /// (pendingXid), its commit sequence number once committed, 0 with
        /// no deletion; cmin and cmax both the raw command id (the deleting
        /// command's once deleted, also when that was rolled back), counted
        /// from 0, as heap_getsysattr reads t_cid.
        pub fn systemValues(table: *const Table, version: u32, out: []V.Cell) void {
            const per_page = heapTuplesPerPage(table);
            out[0] = .{ .tid = (@as(u64, version / per_page) << 16) | (version % per_page + 1) };
            const entry = &table.versions[version];
            const xmin: u32 = if (entry.pendingCreation()) |change| pendingXid(change.tx) else @truncate(entry.creationCsn());
            const xmax: u32 = if (!entry.hasDeletion()) 0 else if (entry.pendingDeletion()) |change| pendingXid(change.tx) else @truncate(entry.deletionCsn());
            const cid: u32 = (if (entry.xmax_cid != 0) entry.xmax_cid else entry.xmin_cid) -| 1;
            out[1] = .{ .integer = xmin };
            out[2] = .{ .integer = cid };
            out[3] = .{ .integer = xmax };
            out[4] = .{ .integer = cid };
        }

        /// The version created right after `version` in its row's chain.
        pub fn successor(table: *const Table, version: u32) ?u32 {
            var ref = table.rows[table.versions[version].rowSlot()].newest;
            while (ref != 0) {
                const entry = &table.versions[ref - 1];
                if (entry.olderLink() == version + 1) return ref - 1;
                ref = entry.olderLink();
            }
            return null;
        }

        fn rowHome(table: *const Table, entry: u32) usize {
            return mix(table.rows[entry - 1].rowid) & (table.row_index.len - 1);
        }

        inline fn rowAtVersion(table: *const Table, version: usize) *const VersionRow {
            if (comptime split_versions) return &table.version_rows[version];
            return &table.versions[version].cells;
        }

        inline fn mutableVersionRow(table: *Table, version: usize) *VersionRow {
            if (comptime split_versions) return &table.version_rows[version];
            return &table.versions[version].cells;
        }

        /// A schema-sized typed slot (Backing.typed_rows).
        pub inline fn typedSlot(table: *const Table) bool {
            if (comptime integral_enabled) return table.typed_rows;
            return false;
        }

        /// Fixed integral banks of different sizes make CREATE placement
        /// depend on the schema, so table DDL is fenced and serialized.
        /// Dense and schema-sized slots take any schema (first free slot).
        pub fn heterogeneousBanks(tables: []const Table) bool {
            // Banked slots are alike until a table takes its storage.
            if (comptime dynamic_banks) return false;
            if (comptime integral_enabled) for (tables) |*table| {
                if (!table.typed_rows and table.integral_row_words != 0) return true;
            };
            return false;
        }

        pub inline fn integralBank(table: *const Table) bool {
            if (comptime integral_enabled) return table.integral_row_words != 0;
            return false;
        }

        /// A view of the actual packed version arena, under the same read
        /// ownership as visibleAt. These are the database's own bytes.
        /// A consumer outside the database thread must supply equivalent
        /// publication validation and keep the arena alive while reading.
        pub const PackedKeyBank = struct {
            table: *const Table,
            key_base: i64,
            slots: []const RowSlot,
            versions: []const Version,
            values: []const u8,
            stride: usize,
            primary_column: u16,

            pub const Field = struct {
                const Encoding = union(enum) { integer: u8, text: struct { length_bytes: u8, inline_bytes: usize } };
                offset: usize,
                present_byte: usize,
                present_mask: u8,
                encoding: Encoding,
            };

            /// Numeric coordinates for a reader of the same mapped arena.
            /// Each lane can be checked by its own bounds before dereference.
            pub const MappedLayout = @import("packed_key_layout.sig").MappedLayout;

            /// Raw layouts change with the storage profile. Only the current
            /// native version header is exposed by this first reader, and all
            /// three arrays must belong to the supplied canonical mapping.
            pub fn mappedLayout(self: PackedKeyBank, arena: []const u8) ?MappedLayout {
                if (comptime !integral_enabled or compact_stamps) return null;
                const directory = mappedOffset(arena, mem.sliceAsBytes(self.slots)) orelse return null;
                const headers = mappedOffset(arena, mem.sliceAsBytes(self.table.versions)) orelse return null;
                const values = mappedOffset(arena, mem.sliceAsBytes(self.table.integral_rows)) orelse return null;
                return .{
                    .row_directory = directory,
                    .version_headers = headers,
                    .row_values = values,
                    .key_base = self.key_base,
                    .row_count = @intCast(self.slots.len),
                    .version_capacity = @intCast(self.table.versions.len),
                    .row_slot_bytes = @sizeOf(RowSlot),
                    .newest_offset = @offsetOf(RowSlot, "newest"),
                    .version_bytes = @sizeOf(Version),
                    .version_row_link_offset = @offsetOf(Version, "row_link"),
                    .creation_csn_offset = @offsetOf(Version, "xmin_csn"),
                    .deletion_epoch_offset = @offsetOf(Version, "xmax") + @offsetOf(TxRef, "epoch"),
                    .row_stride = @intCast(self.stride),
                };
            }

            fn mappedOffset(arena: []const u8, view: []const u8) ?u64 {
                const base = @intFromPtr(arena.ptr);
                const start = @intFromPtr(view.ptr);
                if (start < base or start - base > arena.len) return null;
                const offset = start - base;
                if (view.len > arena.len - offset) return null;
                return offset;
            }

            pub fn field(self: PackedKeyBank, column: usize) ?Field {
                if (comptime !integral_enabled) return null;
                if (column >= self.table.column_count) return null;
                const offset = self.table.integral_layout.offsets[column];
                const encoding: Field.Encoding = switch (self.table.columns[column].data_type) {
                    .smallint => .{ .integer = 2 },
                    .integer32 => .{ .integer = 4 },
                    .integer => .{ .integer = 8 },
                    .text, .varchar => text: {
                        const prefix: usize = if (self.table.integral_layout.wide_columns[column]) @sizeOf(usize) else 1;
                        const end = if (column + 1 < self.table.column_count) self.table.integral_layout.offsets[column + 1] else self.table.integral_layout.bytes;
                        break :text .{ .text = .{ .length_bytes = @intCast(prefix), .inline_bytes = @min(config.text_bytes, end - offset - prefix) } };
                    },
                    else => return null,
                };
                return .{
                    .offset = offset,
                    .present_byte = column / 8,
                    .present_mask = @as(u8, 1) << @as(u3, @truncate(column)),
                    .encoding = encoding,
                };
            }

            /// Borrow only an unambiguous committed head. A miss here is a
            /// reason to use normal MVCC lookup, even if an older version
            /// would match. In particular, do not follow uncommitted links.
            pub fn committedHead(self: PackedKeyBank, key: i64, snapshot: Snapshot) ?[]const u8 {
                if (comptime !integral_enabled) return null;
                if (snapshot.epoch != 0) return null;
                const offset = @as(i128, key) - self.key_base;
                if (offset < 0 or offset >= self.slots.len) return null;
                const head = self.slots[@intCast(offset)].newest;
                if (head == 0 or head > self.versions.len) return null;
                const version = &self.versions[head - 1];
                const created_at = version.creationCsn();
                if (version.rowLink() != offset + 1 or created_at == 0 or created_at > snapshot.csn or
                    version.hasDeletion() or visibleAt(self.table, @intCast(offset), snapshot) != head - 1) return null;
                var scratch: V.Cell = undefined;
                const found = borrowVersionCell(self.table, head - 1, self.primary_column, &scratch);
                if (found.* != .integer or found.integer != key) return null;
                return integralBytes(self.table, head - 1);
            }
        };

        pub fn packedKeyBank(table: *const Table) ?PackedKeyBank {
            if (comptime !integral_enabled) return null;
            if (!integralBank(table) or table.primary_directory.state != .candidate) return null;
            const primary = table.primary_column orelse return null;
            return .{
                .table = table,
                .key_base = table.primary_directory.base,
                .slots = table.rows[0..table.row_high],
                .versions = table.versions[0..table.version_high],
                .values = mem.sliceAsBytes(table.integral_rows[0 .. table.version_high * table.integral_row_words]),
                .stride = table.integral_row_words * @sizeOf(u64),
                .primary_column = @intCast(primary),
            };
        }

        pub fn anyIntegralBank(tables: []const Table) bool {
            if (comptime integral_enabled) for (tables) |*table| {
                if (integralBank(table)) return true;
            };
            return false;
        }

        pub fn integralRowWords(columns: []const V.Column) ?usize {
            return packedRowWords(columns, false);
        }

        pub fn packedRowWords(columns: []const V.Column, mixed: bool) ?usize {
            const layout = IntegralLayout.forColumns(columns, mixed) orelse return null;
            return @max(1, (layout.bytes + 7) / 8);
        }

        /// Words a schema-sized slot takes for `columns`: its versions'
        /// packed rows, then (with a compact scan) one value lane per column
        /// and row, the presence bitmaps and the zone hulls.
        pub fn typedRowWords(table: *const Table, columns: []const V.Column) Error!usize {
            const layout = typedLayout(table, columns) orelse return error.TableCapacity;
            return layout.total;
        }

        const TypedLayout = struct { rows: usize, values: usize, presence: usize, zones: usize, nonnull: usize = 0, rollups: usize = 0, total: usize };

        fn typedLayout(table: *const Table, columns: []const V.Column) ?TypedLayout {
            return typedLayoutSized(table, table.rows.len, table.versions.len, columns);
        }

        /// typedLayout for a slot of `slots` row slots and `versions` versions.
        fn typedLayoutSized(table: *const Table, slots: usize, versions: usize, columns: []const V.Column) ?TypedLayout {
            const words = packedRowWords(columns, true) orelse return null;
            const rows = math.mul(usize, words, versions) catch return null;
            var layout: TypedLayout = .{ .rows = rows, .values = 0, .presence = 0, .zones = 0, .total = rows };
            if (comptime compact_enabled) if (table.scan_wanted) {
                layout.values = math.mul(usize, slots, columns.len) catch return null;
                if (comptime presence_enabled) layout.presence = presenceWordsFor(slots, columns.len) catch return null;
                if (comptime zones_enabled) layout.zones = scan_zones.words(slots, columns.len) orelse return null;
                layout.nonnull = nonnullWordsFor(slots, columns.len) catch return null;
                layout.total = math.add(usize, rows, layout.values + layout.presence + layout.zones + layout.nonnull) catch return null;
            };
            // Banked rollups take their own block (lazy_rollups).
            layout.rollups = if (comptime dynamic_banks) 0 else rollupMemoryWords(columns) orelse return null;
            layout.total = math.add(usize, layout.total, layout.rollups) catch return null;
            return layout;
        }

        /// Points a schema-sized slot at the parts of its memory block.
        fn carveTyped(table: *Table, memory: []u64, layout: TypedLayout, columns: usize) void {
            exclusive.require();
            table.integral_rows = memory[0..layout.rows];
            table.scan_columns = columns;
            // The rollups end the block; resetRollups carves them.
            if (comptime lazy_rollups) releaseRollups(table) else {
                @memset(table.rollups[0..], .{});
                table.rollup_words = memory[layout.total - layout.rollups .. layout.total];
            }
            if (comptime compact_enabled) if (table.scan_wanted) {
                carveScan(table, memory, layout);
                table.scan_high = 0;
            };
        }

        /// The scan arrays of a typed block, after its rows.
        fn carveScan(table: *Table, memory: []u64, layout: TypedLayout) void {
            exclusive.require();
            var at = layout.rows;
            table.scan_values = @ptrCast(memory[at..][0..layout.values]);
            at += layout.values;
            table.scan_presence = memory[at..][0..layout.presence];
            at += layout.presence;
            table.scan_zones = @ptrCast(memory[at..][0..layout.zones]);
            at += layout.zones;
            table.scan_nonnull = memory[at..][0..layout.nonnull];
        }

        fn acquireTypedRows(table: *const Table, columns: []const V.Column) Error![]u64 {
            const total = (typedLayout(table, columns) orelse return error.VersionCapacity).total;
            const arenas = table.row_arenas orelse return error.VersionCapacity;
            const memory = arenas.acquire(arenas.context, total) orelse return error.VersionCapacity;
            if (memory.len < total) {
                arenas.release(arenas.context, memory);
                return error.VersionCapacity;
            }
            return memory[0..total];
        }

        // ---- definition blocks (Config.external_schema) ---------------------

        const DefinitionBlock = if (dynamic_schema) []u64 else void;

        /// Column sources, fills and rewrite flags of an ALTER copy.
        pub const AlterParts = struct {
            sources: []ColumnNumber = &.{},
            fills: []V.Cell = &.{},
            rewritten: []bool = &.{},
        };

        /// Per-column parts of a definition block, in carving order.
        const definition_parts = .{ V.Column, OrderProof, IntegerBounds, Rollup, ScanCodec, ColumnSummary, ColumnNumber, V.Cell, bool } ++
            (if (integral_enabled) .{ usize, bool } else .{});

        /// Entries of a definition: its columns, the bytes of its view
        /// text, its constraints and its indexes. A block holds exactly
        /// these, so a table pays for the lists it has and not for
        /// Config.table_constraints and table_indexes.
        pub const DefinitionSize = struct {
            columns: usize,
            text: usize = 0,
            constraints: usize = 0,
            indexes: usize = 0,

            pub fn of(table: *const Table) DefinitionSize {
                return .{ .columns = table.column_count, .text = table.query.len, .constraints = table.constraint_count, .indexes = table.index_count };
            }
        };

        /// u64 words of the definition block of a table of `size`: each
        /// part's entries plus room to align it.
        pub fn definitionWords(size: DefinitionSize) usize {
            const count = size.columns;
            var words: usize = (size.text + 7) / 8 + listWords(size.constraints, size.indexes);
            inline for (definition_parts) |T| {
                words += (count * @sizeOf(T) + 7) / 8;
                if (@alignOf(T) > 8) words += @alignOf(T) / 8;
            }
            return SchemaArena.rounded(words);
        }

        /// Bytes of definition blocks per column and per table: a set of
        /// tables with `columns` columns together takes no more than tables
        /// x definitionFixedWords + columns x definitionColumnBytes / 8 (+
        /// one word per part and table), as long as its tables have
        /// planned_indexes indexes each on average.
        pub fn definitionColumnBytes() usize {
            var bytes: usize = 0;
            inline for (definition_parts) |T| bytes += @sizeOf(T);
            return bytes;
        }

        /// Words of a table's constraint and index lists.
        fn listWords(constraints: usize, indexes: usize) usize {
            var words: usize = (constraints * @sizeOf(Constraint) + 7) / 8 + (indexes * @sizeOf(Index) + 7) / 8;
            if (@alignOf(Constraint) > 8) words += @alignOf(Constraint) / 8;
            if (@alignOf(Index) > 8) words += @alignOf(Index) / 8;
            return words;
        }

        /// Indexes per table a schema memory plan counts on: a higher
        /// Config.table_indexes lets single tables have more without
        /// reserving them for every table.
        const planned_indexes: usize = @min(index_capacity, 8);

        pub fn definitionFixedWords() usize {
            var words: usize = SchemaArena.min_words + listWords(constraint_capacity, planned_indexes) + 1;
            inline for (definition_parts) |T| words += 1 + if (@alignOf(T) > 8) @alignOf(T) / 8 else 0;
            return words;
        }

        /// Points a table's columns and per-column state at `block`,
        /// one entry per column each, all set to their empty values.
        fn carveDefinition(table: *Table, block: []u64, size: DefinitionSize) void {
            exclusive.require();
            const count = size.columns;
            var bytes: []u8 = mem.sliceAsBytes(block);
            table.columns = takeAligned(V.Column, &bytes, count);
            table.column_order = takeAligned(OrderProof, &bytes, count);
            table.integer_bounds = takeAligned(IntegerBounds, &bytes, count);
            table.rollups = takeAligned(Rollup, &bytes, count);
            table.scan_codec = takeAligned(ScanCodec, &bytes, count);
            table.summary.columns = takeAligned(ColumnSummary, &bytes, count);
            table.constraints = takeAligned(Constraint, &bytes, size.constraints);
            table.indexes = takeAligned(Index, &bytes, size.indexes);
            @memset(table.constraints, .{});
            @memset(table.indexes, .{});
            table.alter_parts = .{
                .sources = takeAligned(ColumnNumber, &bytes, count),
                .fills = takeAligned(V.Cell, &bytes, count),
                .rewritten = takeAligned(bool, &bytes, count),
            };
            if (comptime integral_enabled) {
                table.integral_layout = .{
                    .offsets = takeAligned(usize, &bytes, count),
                    .wide_columns = takeAligned(bool, &bytes, count),
                };
                @memset(table.integral_layout.offsets, 0);
                @memset(table.integral_layout.wide_columns, false);
            }
            table.query = .{ .bytes = bytes[0..size.text] };
            @memset(table.columns, .{});
            @memset(table.column_order, .{});
            @memset(table.integer_bounds, .{});
            @memset(table.rollups, .{});
            @memset(table.scan_codec, .{});
            @memset(table.summary.columns, .{});
            table.schema_block = block;
        }

        fn acquireDefinition(table: *const Table, size: DefinitionSize) Error![]u64 {
            const arena = table.schema_arena orelse return error.CatalogCapacity;
            return arena.acquire(definitionWords(size)) orelse error.CatalogCapacity;
        }

        /// Gives a slot an empty definition block of `size`
        /// (dynamic_schema), returning the block it held. Out of schema
        /// memory: CatalogCapacity (53200) and the slot keeps its block.
        pub fn prepareDefinition(table: *Table, size: DefinitionSize) Error!void {
            exclusive.require();
            if (comptime !dynamic_schema) return;
            const block = try acquireDefinition(table, size);
            releaseDefinition(table);
            carveDefinition(table, block, size);
        }

        /// Returns a slot's definition block to the schema arena; the slot
        /// then holds no columns (dynamic_schema).
        pub fn releaseDefinition(table: *Table) void {
            exclusive.require();
            if (comptime !dynamic_schema) return;
            if (table.schema_block.len != 0) if (table.schema_arena) |arena| arena.release(table.schema_block);
            table.schema_block = &.{};
            if (table.constraint_block.len != 0) if (table.schema_arena) |arena| arena.release(table.constraint_block);
            table.constraint_block = &.{};
            table.columns = &.{};
            table.column_order = &.{};
            table.integer_bounds = &.{};
            table.rollups = &.{};
            table.scan_codec = &.{};
            table.summary.columns = &.{};
            table.alter_parts = .{};
            table.query = .{};
            table.constraints = &.{};
            table.indexes = &.{};
            table.constraint_count = 0;
            table.index_count = 0;
            if (comptime integral_enabled) table.integral_layout = .{};
        }

        /// A table's column definitions as a config.columns array (statement
        /// and replay copies of a definition).
        /// A table's constraint and index lists as statement arrays.
        pub fn constraintArray(table: *const Table) [constraint_capacity]Constraint {
            if (comptime !dynamic_schema) return table.constraints;
            var out: [constraint_capacity]Constraint = @splat(.{});
            @memcpy(out[0..table.constraint_count], table.constraints[0..table.constraint_count]);
            return out;
        }

        pub fn indexArray(table: *const Table) [index_capacity]Index {
            if (comptime !dynamic_schema) return table.indexes;
            var out: [index_capacity]Index = @splat(.{});
            @memcpy(out[0..table.index_count], table.indexes[0..table.index_count]);
            return out;
        }

        pub fn columnArray(table: *const Table) [config.columns]V.Column {
            if (comptime !dynamic_schema) return table.columns;
            var out: [config.columns]V.Column = @splat(.{});
            @memcpy(out[0..table.column_count], table.columns[0..table.column_count]);
            return out;
        }

        /// Words of schema memory a slot holds (its definition block).
        pub fn definitionHeld(table: *const Table) usize {
            return if (comptime dynamic_schema) table.schema_block.len + table.constraint_block.len else 0;
        }

        /// Per-column scan lanes that have a codec: every compiled lane, or
        /// the definition's columns when per-column state is schema-sized.
        inline fn scanLanes(table: *const Table) usize {
            return if (comptime dynamic_schema) @min(table.scan_columns, table.column_count) else table.scan_columns;
        }

        /// In-place redefinition (replay): the new definition's block is
        /// taken before the old one is read for the relayout, and swapped
        /// in by installRedefinition.
        fn takeRedefinition(table: *const Table, size: DefinitionSize) Error!DefinitionBlock {
            if (comptime !dynamic_schema) return;
            return acquireDefinition(table, size);
        }

        fn installRedefinition(table: *Table, block: DefinitionBlock, size: DefinitionSize) void {
            exclusive.require();
            if (comptime !dynamic_schema) return;
            releaseDefinition(table);
            carveDefinition(table, block, size);
        }

        /// Gives a schema-sized slot the memory of a new definition, before
        /// reset/copyTable/copyRelayout install it. Any earlier memory of
        /// the slot is returned first. Other slots are unchanged.
        /// `size`: what setConstraints and setExtras install next.
        pub fn prepareTypedRows(table: *Table, columns: []const V.Column, size: DefinitionSize) Error!void {
            exclusive.require();
            if (comptime dynamic_schema) try prepareDefinition(table, size);
            errdefer if (comptime dynamic_schema) releaseDefinition(table);
            if (comptime dynamic_banks) try prepareBank(table);
            errdefer if (comptime dynamic_banks) releaseBank(table);
            if (comptime !integral_enabled) return;
            if (!table.typed_rows) return;
            releaseTypedBlock(table);
            const memory = try acquireTypedRows(table, columns);
            carveTyped(table, memory, typedLayout(table, columns).?, columns.len);
            table.integral_row_words = packedRowWords(columns, true).?;
            table.mixed_version_rows = true;
            storeLayout(table, &IntegralLayout.forColumns(columns, true).?);
        }

        /// The whole block a schema-sized slot holds: rows, then scan arrays.
        fn typedBlock(table: *const Table) []u64 {
            var words = table.integral_rows.len;
            if (comptime compact_enabled) if (table.scan_wanted) {
                words += table.scan_values.len + table.scan_presence.len + table.scan_zones.len + table.scan_nonnull.len;
            };
            if (comptime !lazy_rollups) words += table.rollup_words.len;
            return table.integral_rows.ptr[0..words];
        }

        /// Returns a schema-sized slot's memory once its table is gone
        /// (reclaimed, dropped on replay, or an aborted CREATE/ALTER copy).
        pub fn releaseTypedRows(table: *Table) void {
            exclusive.require();
            releaseTypedBlock(table);
            if (comptime dynamic_banks) releaseBank(table);
            if (comptime dynamic_schema) releaseDefinition(table);
            forgetDefinition(table);
        }

        fn releaseTypedBlock(table: *Table) void {
            exclusive.require();
            if (comptime !integral_enabled) return;
            if (!table.typed_rows or table.integral_row_words == 0) return;
            if (table.row_arenas) |arenas| arenas.release(arenas.context, typedBlock(table));
            table.integral_rows = &.{};
            table.integral_row_words = 0;
            table.scan_values = &.{};
            table.scan_presence = &.{};
            table.scan_zones = &.{};
            table.scan_nonnull = &.{};
            if (comptime lazy_rollups) releaseRollups(table) else {
                @memset(table.rollups[0..], .{});
                table.rollup_words = &.{};
            }
            table.scan_high = 0;
            table.scan_columns = 0;
            // No version of the gone table is read again (value marking
            // and slot scans stop at the high-water marks).
            table.version_high = 0;
            table.row_high = 0;
            clearSlotsAbove(table);
        }

        // ---- table banks (Config.external_banks) ----------------------------

        /// Storage of the tables created later (external_banks): the row
        /// slots and versions a table starts with, the most row slots one
        /// table may grow to, and the slot kind (TableBudget's fields of the
        /// same names).
        pub const BankPolicy = struct {
            rows: usize = 64,
            versions: usize = 192,
            /// Row slots one table may hold at most; its versions grow in
            /// the proportion of `versions` to `rows`. Past it an insert is
            /// RowCapacity (54000).
            max_rows: usize = 0x3fffffff,
            hash_load: HashLoad = .half,
            integral_row_words: usize = 0,
            mixed_version_rows: bool = false,
            typed_rows: bool = false,
            omit_compact_scan: bool = false,
            /// Blocks of at least this many words may come from the slot's
            /// row arenas instead of the bank arena (0: never). Index runs
            /// that large are taken there first, so a plan need not hold
            /// room for indexes no table has; a table's bank only when the
            /// arena has no room for it.
            page_words: usize = 0,

            pub fn valid(self: BankPolicy) bool {
                if (self.page_words != 0 and !integral_enabled) return false;
                if (self.rows == 0 or self.versions <= self.rows or self.versions > 0x7fffffff or
                    self.max_rows < self.rows or self.max_rows > 0x3fffffff) return false;
                if (!integral_enabled and (self.integral_row_words != 0 or self.typed_rows or self.mixed_version_rows)) return false;
                if (self.typed_rows and (self.integral_row_words != 0 or self.mixed_version_rows)) return false;
                if (self.mixed_version_rows and self.integral_row_words == 0) return false;
                return true;
            }

            /// Versions a table of `rows` row slots takes: the policy's
            /// proportion, at least one more than its rows.
            pub fn versionsFor(self: *const BankPolicy, rows: usize) usize {
                const scaled = (@as(u128, rows) * self.versions + self.rows - 1) / self.rows;
                return @intCast(@min(@as(u128, 0x7fffffff), @max(scaled, @as(u128, rows) + 1)));
            }
        };

        /// The size the next prepareBank takes (zero fields: the policy's)
        /// and the index runs it carves.
        pub const BankPlan = struct { rows: usize = 0, versions: usize = 0, runs: usize = 0 };

        /// Blocks one statement retires inline; more spill into an arena
        /// block (BankPool.spill), so a statement filling many tables (a
        /// partitioned INSERT growing each leaf several times) is bounded
        /// only by table memory.
        pub const retire_capacity: usize = 63;

        /// Words of one spilled retirement: block address, length, row
        /// arenas address (0: the bank arena).
        const spill_words: usize = 3;

        const Retired = struct {
            block: []u64 = &.{},
            /// The typed-row source of a typed block (null: the bank arena).
            arenas: if (integral_enabled) ?*const RowArenas else void = if (integral_enabled) null else {},
        };

        /// The bank arena of a database (external_banks) and its policy.
        pub const BankPool = struct {
            arena: SchemaArena = .{},
            policy: BankPolicy = .{},
            /// Blocks tables moved out of during the running statement:
            /// statement code may still read them until it ends
            /// (releaseRetired).
            retired: [retire_capacity]Retired = @splat(.{}),
            /// Retired blocks, inline ones first, then spilled ones.
            retired_count: usize = 0,
            /// Arena block holding the retirements past retire_capacity
            /// (spill_words each), returned with them (releaseRetired).
            spill: []u64 = &.{},
            /// Tables moved to a larger block, and moves refused for memory.
            grown: u64 = 0,
            refused: u64 = 0,
            /// Overwrite every block a table moved out of as it is returned
            /// (contracts: a reader still holding one then sees garbage).
            poison_released: bool = false,

            /// Room for `count` more retirements: past the inline array the
            /// spill block grows (doubling) from the arena. False when the
            /// arena cannot supply it; nothing then changes.
            fn reserveRetired(pool: *BankPool, count: usize) bool {
                const needed = pool.retired_count + count;
                if (needed <= retire_capacity) return true;
                const want = (needed - retire_capacity) * spill_words;
                if (want <= pool.spill.len) return true;
                const block = pool.arena.acquire(@max(want, pool.spill.len * 2, 16 * spill_words)) orelse return false;
                const used = (pool.retired_count -| retire_capacity) * spill_words;
                @memcpy(block[0..used], pool.spill[0..used]);
                pool.arena.release(pool.spill);
                pool.spill = block;
                return true;
            }

            /// Records a moved-out block; room was reserved (reserveRetired).
            fn retire(pool: *BankPool, entry: Retired) void {
                if (entry.block.len == 0) return;
                if (pool.retired_count < retire_capacity) {
                    pool.retired[pool.retired_count] = entry;
                } else {
                    const at = (pool.retired_count - retire_capacity) * spill_words;
                    pool.spill[at] = @intFromPtr(entry.block.ptr);
                    pool.spill[at + 1] = entry.block.len;
                    pool.spill[at + 2] = if (comptime integral_enabled) (if (entry.arenas) |arenas| @intFromPtr(arenas) else 0) else 0;
                }
                pool.retired_count += 1;
            }

            /// Returns the blocks tables moved out of (no statement runs).
            pub fn releaseRetired(pool: *BankPool) void {
                const inline_count = @min(pool.retired_count, retire_capacity);
                for (pool.retired[0..inline_count]) |entry| releaseMoved(pool, entry);
                for (0..pool.retired_count - inline_count) |index| {
                    const at = index * spill_words;
                    const start: [*]u64 = @ptrFromInt(pool.spill[at]);
                    var entry: Retired = .{ .block = start[0..pool.spill[at + 1]] };
                    if (comptime integral_enabled) if (pool.spill[at + 2] != 0) {
                        entry.arenas = @ptrFromInt(pool.spill[at + 2]);
                    };
                    releaseMoved(pool, entry);
                }
                pool.arena.release(pool.spill);
                pool.spill = &.{};
                pool.retired_count = 0;
            }

            fn releaseMoved(pool: *BankPool, entry: Retired) void {
                if (entry.block.len == 0) return;
                if (pool.poison_released) @memset(entry.block, 0xa5a5_a5a5_a5a5_a5a5);
                if (comptime integral_enabled) if (entry.arenas) |arenas| {
                    arenas.release(arenas.context, entry.block);
                    return;
                };
                pool.arena.release(entry.block);
            }
        };

        /// `words` words from the slot's row arenas, for a block of at least
        /// BankPolicy.page_words; null when the policy or the arenas have
        /// none to give.
        fn acquirePages(table: *const Table, pool: *const BankPool, words: usize) ?[]u64 {
            if (comptime !integral_enabled) return null;
            const least = pool.policy.page_words;
            if (least == 0 or words < least) return null;
            const arenas = table.row_arenas orelse return null;
            const memory = arenas.acquire(arenas.context, words) orelse return null;
            if (memory.len < words) {
                arenas.release(arenas.context, memory);
                return null;
            }
            // Whole: it is returned as it came.
            return memory;
        }

        /// A table's bank block: the arena its plan sized, else pages.
        fn acquireBankBlock(table: *const Table, pool: *BankPool, words: usize) ?[]u64 {
            return pool.arena.acquire(words) orelse acquirePages(table, pool, words);
        }

        /// A table's index runs: large ones from pages, so memory is taken
        /// for the indexes a table has and not planned for those it could.
        fn acquireRunBlock(table: *const Table, pool: *BankPool, words: usize) ?[]u64 {
            return acquirePages(table, pool, words) orelse pool.arena.acquire(words);
        }

        /// A bank or run block with the memory it came from.
        fn ownedBlock(table: *const Table, pool: *const BankPool, block: []u64) Retired {
            var entry: Retired = .{ .block = block };
            if (comptime integral_enabled) if (block.len != 0 and !pool.arena.owns(block)) {
                entry.arenas = table.row_arenas;
            };
            return entry;
        }

        fn releaseBankBlock(table: *const Table, pool: *BankPool, block: []u64) void {
            pool.releaseMoved(ownedBlock(table, pool, block));
        }

        /// Element counts of one table's bank block.
        pub const BankCounts = struct {
            rows: usize,
            versions: usize,
            version_rows: usize,
            integral: usize,
            row_index: usize,
            key_index: usize,
            scan_values: usize,
            scan_rows: usize,
            nonnull: usize,
            presence: usize,
            zones: usize,
            rollups: usize,
        };

        /// The parts of a bank of `rows` row slots and `versions` versions
        /// under `policy` (the per-slot parts of Database.backingBytesFor).
        pub fn bankCounts(policy: *const BankPolicy, rows: usize, versions: usize) Error!BankCounts {
            if (rows == 0 or rows > 0x7fffffff or versions <= rows or versions > 0x7fffffff) return error.InvalidParameterValue;
            const scan_rows: usize = if (compact_enabled and !policy.omit_compact_scan) rows else 0;
            const lane_rows: usize = if (policy.typed_rows) 0 else scan_rows;
            return .{
                .rows = rows,
                .versions = versions,
                .version_rows = if (split_versions and policy.integral_row_words == 0 and !policy.typed_rows) versions else 0,
                .integral = if (integral_enabled and !policy.typed_rows) math.mul(usize, versions, policy.integral_row_words) catch return error.InvalidParameterValue else 0,
                .row_index = try policy.hash_load.slotsFor(rows),
                .key_index = try policy.hash_load.slotsFor(versions),
                .scan_values = math.mul(usize, lane_rows, config.columns) catch return error.InvalidParameterValue,
                .scan_rows = scan_rows,
                .nonnull = try nonnullWordsFor(lane_rows, config.columns),
                .presence = if (presence_enabled) try presenceWords(lane_rows) else 0,
                .zones = if (zones_enabled) try zoneWords(lane_rows) else 0,
                .rollups = if (lazy_rollups or policy.typed_rows) 0 else rollupBackingWords() orelse return error.InvalidParameterValue,
            };
        }

        /// Words of `count` T in a word block, with room to align them.
        fn partWords(comptime T: type, count: usize) Error!usize {
            const bytes = math.mul(usize, count, @sizeOf(T)) catch return error.InvalidParameterValue;
            return bytes / 8 + 1 + if (@alignOf(T) > 8) @alignOf(T) / 8 else 0;
        }

        /// Words of a table's bank block (rows, versions, their rows, the
        /// row and key indexes and the slot's scan arrays).
        pub fn bankWords(counts: *const BankCounts) Error!usize {
            const parts = [_]usize{
                try partWords(RowSlot, counts.rows),
                try partWords(Version, counts.versions),
                if (comptime split_versions) try partWords(VersionRow, counts.version_rows) else 0,
                try partWords(u64, counts.integral),
                try partWords(u32, counts.row_index),
                try partWords(u32, counts.key_index),
                try partWords(i64, counts.scan_values),
                try partWords(u64, counts.nonnull),
                try partWords(u8, counts.scan_rows),
                try partWords(u64, counts.presence),
                try partWords(i64, counts.zones),
                try partWords(u64, counts.rollups),
            };
            var words: usize = 0;
            for (parts) |part| words = math.add(usize, words, part) catch return error.InvalidParameterValue;
            return SchemaArena.rounded(words);
        }

        /// Words of `runs` index runs of a bank (one per index).
        pub fn runWords(counts: *const BankCounts, runs: usize) Error!usize {
            if (runs == 0) return 0;
            const slots = math.mul(usize, runs, try indexRunWords(counts.key_index, counts.versions)) catch return error.InvalidParameterValue;
            return SchemaArena.rounded(try partWords(u32, slots));
        }

        /// Words a table of `rows` row slots, `versions` versions and `runs`
        /// indexes takes from the bank arena at most (sizing for
        /// embedders): with BankPolicy.page_words, index runs past that
        /// size take pages of their own.
        pub fn tableBankWords(policy: *const BankPolicy, rows: usize, versions: usize, runs: usize) Error!usize {
            const counts = try bankCounts(policy, rows, versions);
            var run_words = try runWords(&counts, runs);
            if (policy.page_words != 0) run_words = @min(run_words, policy.page_words);
            return math.add(usize, try bankWords(&counts), run_words) catch error.InvalidParameterValue;
        }

        /// Attaches a slot to its database's bank pool with no storage; the
        /// slot kind follows the policy.
        pub fn bindBankPool(table: *Table, pool: *BankPool) void {
            exclusive.require();
            if (comptime !dynamic_banks) @compileError("bindBankPool requires external_banks");
            table.bank_pool = pool;
            table.bank_plan = .{};
            const policy = &pool.policy;
            if (comptime integral_enabled) {
                table.typed_rows = policy.typed_rows;
                table.mixed_version_rows = policy.mixed_version_rows or policy.typed_rows;
                table.integral_row_words = if (policy.typed_rows) 0 else policy.integral_row_words;
            }
            table.scan_columns = if (policy.typed_rows) 0 else config.columns;
            table.scan_wanted = !policy.omit_compact_scan;
            clearBank(table);
        }

        /// Sizes the storage the slot's next prepareBank takes.
        pub fn planBank(table: *Table, plan: BankPlan) void {
            exclusive.require();
            if (comptime dynamic_banks) table.bank_plan = plan;
        }

        /// The storage CREATE takes for a definition: a run per index, and
        /// one row slot for relations that hold no rows (views, partitioned
        /// tables); a size planned earlier (restore) stays.
        pub fn planCreate(table: *Table, extras: *const Extras) void {
            exclusive.require();
            if (comptime !dynamic_banks) return;
            table.bank_plan.runs = extras.index_count;
            if (table.bank_plan.rows == 0 and (extras.relkind == 'v' or extras.relkind == 'p' or extras.relkind == 'f')) {
                table.bank_plan.rows = 1;
                table.bank_plan.versions = 2;
            }
        }

        /// The storage a slot keeps empty without a table.
        fn clearBank(table: *Table) void {
            exclusive.require();
            if (comptime !dynamic_banks) return;
            releaseRollups(table);
            table.rows = &.{};
            table.versions = &.{};
            if (comptime split_versions) table.version_rows = &.{};
            table.row_index = &.{};
            table.key_index = &.{};
            table.scan_live = &.{};
            table.index_slots = &.{};
            table.index_stride = 0;
            table.scan_index_limit = 0;
            if (!typedSlot(table)) {
                if (comptime integral_enabled) table.integral_rows = &.{};
                table.scan_values = &.{};
                table.scan_presence = &.{};
                table.scan_zones = &.{};
                table.scan_nonnull = &.{};
                @memset(table.rollups[0..], .{});
                table.rollup_words = &.{};
            }
            table.bank_block = &.{};
            table.run_block = &.{};
            table.row_high = 0;
            table.version_high = 0;
            table.scan_high = 0;
        }

        /// Points a slot at the parts of its bank block.
        fn installBank(table: *Table, block: []u64, counts: *const BankCounts) void {
            exclusive.require();
            var bytes: []u8 = mem.sliceAsBytes(block);
            table.rows = takeAligned(RowSlot, &bytes, counts.rows);
            table.versions = takeAligned(Version, &bytes, counts.versions);
            if (comptime split_versions) table.version_rows = takeAligned(VersionRow, &bytes, counts.version_rows);
            const integral = takeAligned(u64, &bytes, counts.integral);
            table.row_index = takeAligned(u32, &bytes, counts.row_index);
            table.key_index = takeAligned(u32, &bytes, counts.key_index);
            const values = takeAligned(i64, &bytes, counts.scan_values);
            const nonnull = takeAligned(u64, &bytes, counts.nonnull);
            table.scan_live = takeAligned(u8, &bytes, counts.scan_rows);
            const presence = takeAligned(u64, &bytes, counts.presence);
            const zones = takeAligned(i64, &bytes, counts.zones);
            const rollups = takeAligned(u64, &bytes, counts.rollups);
            // A typed slot's rows, scan lanes and rollups are its typed block.
            if (!typedSlot(table)) {
                if (comptime integral_enabled) table.integral_rows = integral;
                table.scan_values = values;
                table.scan_presence = presence;
                table.scan_nonnull = nonnull;
                table.scan_zones = zones;
                if (comptime !lazy_rollups) table.rollup_words = rollups;
            }
            table.bank_block = block;
        }

        fn installRuns(table: *Table, block: []u64, counts: *const BankCounts, runs: usize) void {
            exclusive.require();
            const stride = indexRunWords(counts.key_index, counts.versions) catch 0;
            var bytes: []u8 = mem.sliceAsBytes(block);
            table.index_slots = if (block.len == 0) &.{} else takeAligned(u32, &bytes, runs * stride);
            table.index_stride = stride;
            table.scan_index_limit = 0;
            table.run_block = block;
        }

        /// Gives a slot the storage of a new table (bank_plan, else the
        /// policy), returning any it held. Out of bank memory:
        /// VersionCapacity (53200) and the slot holds none.
        pub fn prepareBank(table: *Table) Error!void {
            exclusive.require();
            if (comptime !dynamic_banks) return;
            const plan = table.bank_plan;
            table.bank_plan = .{};
            releaseBank(table);
            const pool = table.bank_pool orelse return error.VersionCapacity;
            const policy = &pool.policy;
            const rows = if (plan.rows != 0) plan.rows else policy.rows;
            const wanted = if (plan.versions != 0) plan.versions else if (plan.rows != 0) policy.versionsFor(rows) else policy.versions;
            if (plan.runs > bound_indexes) return error.IndexCapacity;
            const counts = try bankCounts(policy, rows, @max(wanted, rows + 1));
            const block = acquireBankBlock(table, pool, try bankWords(&counts)) orelse return error.VersionCapacity;
            errdefer releaseBankBlock(table, pool, block);
            const runs = acquireRunBlock(table, pool, try runWords(&counts, plan.runs)) orelse return error.VersionCapacity;
            installBank(table, block, &counts);
            installRuns(table, runs, &counts, plan.runs);
            table.row_high = 0;
            table.version_high = 0;
            table.scan_high = 0;
            clearSlotsAbove(table);
        }

        /// Returns a slot's bank and index runs to its pool (the slot then
        /// holds no storage). Its typed block, if any, goes first
        /// (releaseTypedRows).
        pub fn releaseBank(table: *Table) void {
            exclusive.require();
            if (comptime !dynamic_banks) return;
            if (table.bank_pool) |pool| {
                releaseBankBlock(table, pool, table.bank_block);
                releaseBankBlock(table, pool, table.run_block);
            }
            clearBank(table);
        }

        /// Words of bank memory a slot holds (its bank and index runs).
        pub fn bankHeld(table: *const Table) usize {
            if (comptime !dynamic_banks) return 0;
            const rollups = if (comptime lazy_rollups) table.rollup_words.len else 0;
            return table.bank_block.len + table.run_block.len + rollups;
        }

        /// Index runs for `count` indexes on a banked slot whose definition
        /// changes in place (replay): the runs move to a larger block. The
        /// caller rebuilds the indexes.
        pub fn ensureRuns(table: *Table, count: usize) Error!void {
            exclusive.require();
            if (comptime !dynamic_banks) return;
            if (count <= hashCapacity(table) or table.bank_block.len == 0) return;
            if (count > bound_indexes) return error.IndexCapacity;
            const pool = table.bank_pool orelse return error.IndexCapacity;
            const counts = try bankCounts(&pool.policy, table.rows.len, table.versions.len);
            const block = acquireRunBlock(table, pool, try runWords(&counts, count)) orelse return error.VersionCapacity;
            const old = table.run_block;
            const previous = table.index_slots;
            installRuns(table, block, &counts, count);
            @memcpy(table.index_slots[0..previous.len], previous);
            releaseBankBlock(table, pool, old);
        }

        /// Row slots a table can reach (replay validation): a banked
        /// table's policy maximum, else its bound row slots.
        pub fn rowLimit(table: *const Table) usize {
            if (comptime dynamic_banks) if (table.bank_pool) |pool| return @max(pool.policy.max_rows, table.rows.len);
            return table.rows.len;
        }

        const Growth = struct {
            bank: []u64,
            runs: []u64,
            typed: []u64,
            counts: BankCounts,
            layout: if (integral_enabled) ?TypedLayout else void,
        };

        /// The blocks of a grown table, or null when memory is short.
        fn acquireGrowth(table: *const Table, pool: *BankPool, rows: usize, versions: usize, runs: usize) Error!?Growth {
            const counts = try bankCounts(&pool.policy, rows, versions);
            const bank = acquireBankBlock(table, pool, try bankWords(&counts)) orelse return null;
            const run_block = acquireRunBlock(table, pool, try runWords(&counts, runs)) orelse {
                releaseBankBlock(table, pool, bank);
                return null;
            };
            var growth: Growth = .{ .bank = bank, .runs = run_block, .typed = &.{}, .counts = counts, .layout = if (integral_enabled) null else {} };
            if (comptime integral_enabled) if (table.typed_rows and table.integral_row_words != 0) {
                const layout = typedLayoutSized(table, rows, versions, table.columns[0..table.column_count]) orelse {
                    releaseBankBlock(table, pool, run_block);
                    releaseBankBlock(table, pool, bank);
                    return error.VersionCapacity;
                };
                const arenas = table.row_arenas orelse {
                    releaseBankBlock(table, pool, run_block);
                    releaseBankBlock(table, pool, bank);
                    return null;
                };
                const memory = arenas.acquire(arenas.context, layout.total);
                if (memory == null or memory.?.len < layout.total) {
                    if (memory) |block| arenas.release(arenas.context, block);
                    releaseBankBlock(table, pool, run_block);
                    releaseBankBlock(table, pool, bank);
                    return null;
                }
                growth.typed = memory.?[0..layout.total];
                growth.layout = layout;
            };
            return growth;
        }

        /// Moves a banked table to a larger block so `rows` row slots and
        /// `versions` versions fit: what is short doubles, or grows less
        /// when the arena cannot supply that. Row slots, versions and their
        /// rows keep their positions; the indexes are rebuilt. The old
        /// blocks are retired until the statement ends when `deferred`
        /// (statement code may still read them), else returned at once.
        /// Out of memory: VersionCapacity (53200); past max_rows:
        /// RowCapacity (54000). Either leaves the table unchanged.
        pub fn growBank(table: *Table, rows: usize, versions: usize, deferred: bool) Error!void {
            exclusive.require();
            if (comptime !dynamic_banks) return error.VersionCapacity;
            const pool = table.bank_pool orelse return error.VersionCapacity;
            if (table.bank_block.len == 0) return error.VersionCapacity;
            const policy = &pool.policy;
            const old_rows = table.rows.len;
            const old_versions = table.versions.len;
            if (rows > @max(policy.max_rows, old_rows)) return error.RowCapacity;
            if (versions > 0x7fffffff) return error.VersionCapacity;
            if (deferred and !pool.reserveRetired(3)) {
                pool.refused += 1;
                return error.VersionCapacity;
            }
            const rows_needed = rows -| old_rows;
            const versions_needed = versions -| old_versions;
            var rows_step: usize = if (rows_needed != 0) @max(rows_needed, old_rows) else 0;
            var versions_step: usize = if (versions_needed != 0) @max(versions_needed, old_versions) else 0;
            const growth = while (true) {
                const new_rows = @min(old_rows + rows_step, @max(policy.max_rows, old_rows));
                var new_versions = old_versions + versions_step;
                if (rows_step != 0) new_versions = @max(new_versions, policy.versionsFor(new_rows));
                new_versions = @min(@max(new_versions, new_rows + 1), 0x7fffffff);
                if (new_versions < versions or new_versions <= new_rows) return error.VersionCapacity;
                if (try acquireGrowth(table, pool, new_rows, new_versions, hashCapacity(table))) |found| break found;
                if (rows_step == rows_needed and versions_step == versions_needed) {
                    // No piece fits even the smallest step at the policy's
                    // version proportion: a table past half the arena has
                    // no room for a second block its size. More row slots
                    // may still come from version slots it never used.
                    if (rows_needed != 0) if (try acquireLean(table, pool, old_rows, rows_needed, versions)) |found| break found;
                    pool.refused += 1;
                    return error.VersionCapacity;
                }
                rows_step = @max(rows_needed, rows_step / 2);
                versions_step = @max(versions_needed, versions_step / 2);
            };
            moveBank(table, pool, &growth, deferred);
            pool.grown += 1;
        }

        /// The blocks of a table gaining row slots when memory is short for
        /// the policy's version proportion: its versions shrink to the ones
        /// it has used (version_high: versions keep their positions, and the
        /// free list holds only slots below it) plus two per new row slot,
        /// so a block whose version slots mostly sat unused (WhatsApp's
        /// event_config: 46,080 versions, 15,360 used) moves into a smaller
        /// one. Row slots grow by a quarter, less when that does not fit,
        /// never below `rows_needed`. Null when no such block saves memory
        /// or fits; the versions grow back later as the policy has them.
        fn acquireLean(table: *const Table, pool: *BankPool, old_rows: usize, rows_needed: usize, versions: usize) Error!?Growth {
            const limit = @max(pool.policy.max_rows, old_rows);
            var step: usize = @max(rows_needed, old_rows / 4);
            while (true) {
                const new_rows = @min(old_rows + step, limit);
                if (new_rows <= old_rows) return null;
                var new_versions = @max(versions, table.version_high + 2 * (new_rows - old_rows));
                new_versions = @min(@max(new_versions, new_rows + 1), 0x7fffffff);
                if (new_versions < table.versions.len) {
                    if (try acquireGrowth(table, pool, new_rows, new_versions, hashCapacity(table))) |found| return found;
                }
                if (step == rows_needed) return null;
                step = @max(rows_needed, step / 2);
            }
        }

        /// Copies a table into its grown blocks and lets the old ones go.
        fn moveBank(table: *Table, pool: *BankPool, growth: *const Growth, deferred: bool) void {
            exclusive.require();
            const old_rows = table.rows;
            const old_versions = table.versions;
            const old_version_rows = if (comptime split_versions) table.version_rows else {};
            const old_integral = if (comptime integral_enabled) table.integral_rows else {};
            const old_values = table.scan_values;
            const old_nonnull = table.scan_nonnull;
            const old_live = table.scan_live;
            const old_presence = table.scan_presence;
            const old_zones = table.scan_zones;
            const old_rollups = table.rollup_words;
            const old_runs = table.run_block;
            const old_bank = table.bank_block;
            const typed = typedSlot(table) and integralBank(table);
            const old_typed: []u64 = if (comptime integral_enabled) (if (typed) typedBlock(table) else &.{}) else &.{};
            const projected = hasCompactScan(table);
            const runs = hashCapacity(table);
            installBank(table, growth.bank, &growth.counts);
            installRuns(table, growth.runs, &growth.counts, runs);
            if (comptime integral_enabled) if (typed) {
                const layout = growth.layout.?;
                const memory = growth.typed;
                table.integral_rows = memory[0..layout.rows];
                if (comptime !lazy_rollups) table.rollup_words = memory[layout.total - layout.rollups .. layout.total];
                if (comptime compact_enabled) if (table.scan_wanted) carveScan(table, memory, layout);
            };
            const versions = table.version_high;
            @memcpy(table.rows[0..table.row_high], old_rows[0..table.row_high]);
            clearSlotsAbove(table);
            @memcpy(table.versions[0..versions], old_versions[0..versions]);
            if (comptime split_versions) if (table.version_rows.len != 0) @memcpy(table.version_rows[0..versions], old_version_rows[0..versions]);
            if (comptime integral_enabled) if (table.integral_row_words != 0) {
                const words = versions * table.integral_row_words;
                @memcpy(table.integral_rows[0..words], old_integral[0..words]);
            };
            if (projected and hasCompactScan(table)) {
                const high = table.scan_high;
                const rows = table.rows.len;
                @memcpy(table.scan_live[0..high], old_live[0..high]);
                const words = (high + 63) / 64;
                for (0..table.scan_columns) |column| @memcpy(table.scan_nonnull[column * planeWords(table) ..][0..words], old_nonnull[column * ((old_rows.len + 63) / 64) ..][0..words]);
                // Narrow codecs keep a column's bytes in the first `high`
                // lanes of its region, as copyTable relies on.
                for (0..table.scan_columns) |column| @memcpy(table.scan_values[column * rows ..][0..high], old_values[column * old_rows.len ..][0..high]);
                if (comptime presence_enabled) {
                    const blocks = (high + 63) / 64;
                    for (0..table.scan_columns) |column| @memcpy(table.scan_presence[presenceAt(table, column, 0)..][0 .. blocks * 4],
                        old_presence[column * ((old_rows.len + 63) / 64) * 4 ..][0 .. blocks * 4]);
                }
                if (comptime zones_enabled) scan_zones.copy(table.scan_zones, rows, old_zones, old_rows.len, table.scan_columns, scan_zones.zoneCount(high));
                // A dictionary's layout follows the row count (DictLayout).
                for (table.scan_codec[0..]) |*codec| if (codec.dict == .active) {
                    codec.dict = .failed;
                };
            } else {
                table.scan_high = 0;
                resetCodecs(table);
            }
            moveRollups(table, old_rollups);
            @memset(table.key_index, 0);
            rebuildIndexes(table);
            const moved = [_]Retired{
                ownedBlock(table, pool, old_bank),
                ownedBlock(table, pool, old_runs),
                .{ .block = old_typed, .arenas = if (comptime integral_enabled) table.row_arenas else {} },
            };
            for (moved) |entry| if (deferred) pool.retire(entry) else pool.releaseMoved(entry);
        }

        /// Rollups whose memory moved: the same words at a new place, so
        /// each slice into them moves by the same distance.
        fn moveRollups(table: *Table, old: []const u64) void {
            exclusive.require();
            // Banked rollups keep their own block (lazy_rollups).
            if (comptime config.summary_groups == 0 or lazy_rollups) return;
            if (old.len == 0 or table.rollup_words.len != old.len) {
                resetRollups(table);
                for (table.rollups[0..]) |*rollup| rollup.valid = false;
                return;
            }
            @memcpy(table.rollup_words, old);
            const from = @intFromPtr(old.ptr);
            const to = @intFromPtr(table.rollup_words.ptr);
            for (table.rollups[0..]) |*rollup| {
                if (rollup.groups.len != 0) rollup.groups.ptr = @ptrFromInt(@intFromPtr(rollup.groups.ptr) - from + to);
                if (rollup.buckets.len != 0) rollup.buckets.ptr = @ptrFromInt(@intFromPtr(rollup.buckets.ptr) - from + to);
                for (rollup.groups) |*group| {
                    if (group.columns.len != 0) group.columns.ptr = @ptrFromInt(@intFromPtr(group.columns.ptr) - from + to);
                }
            }
        }

        /// ALTER COLUMN TYPE carries a column's old cell until the rewrite
        /// sets the converted one; a typed row stores it as NULL meanwhile.
        fn retypedAsNull(columns: []const V.Column, cells: []V.Cell) void {
            for (columns, cells[0..columns.len]) |column, *cell| {
                if (cell.* != .null_value and @as(V.CellTag, cell.*) != V.cellTag(column.data_type)) cell.* = .null_value;
            }
        }

        /// Replay of an ALTER in place on a schema-sized slot: every version
        /// moves to memory of the new layout; the old memory is returned.
        fn relayoutTypedInPlace(table: *Table, columns: []const V.Column, sources: []const ColumnNumber, fills: []const V.Cell) Error!void {
            exclusive.require();
            const memory = try acquireTypedRows(table, columns);
            const old_block = typedBlock(table);
            const layout = IntegralLayout.forColumns(columns, true).?;
            const words = packedRowWords(columns, true).?;
            for (table.versions[0..table.version_high], 0..) |*entry, version| {
                if (entry.rowLink() == 0) continue;
                var old: [config.columns]V.Cell = undefined;
                copyVersionRow(table, version, &old);
                var cells: [config.columns]V.Cell = @splat(.null_value);
                for (sources, 0..) |origin, column| cells[column] = if (origin == added_column) fills[column] else old[origin];
                retypedAsNull(columns, &cells);
                writeIntegralWith(&layout, columns, mem.sliceAsBytes(memory[version * words ..][0..words]), cells[0..columns.len]);
            }
            if (table.row_arenas) |arenas| arenas.release(arenas.context, old_block);
            // The scan projection is rebuilt from the new rows (rebuildCommitted).
            carveTyped(table, memory, typedLayout(table, columns).?, columns.len);
            table.integral_row_words = words;
            // With external_schema the caller installs the layout once the
            // new definition block is in place (installRedefinition).
            if (comptime !dynamic_schema) table.integral_layout = layout;
        }

        /// The bound bank size and schema must agree before a table is installed.
        pub fn schemaFits(table: *const Table, columns: []const V.Column) bool {
            if (comptime integral_enabled) if (integralBank(table)) {
                const words = packedRowWords(columns, table.mixed_version_rows) orelse return false;
                return words <= table.integral_row_words;
            };
            return true;
        }

        /// A legacy typed bank needs inline character payloads even when the
        /// same schema can store external values in the source bank.
        pub fn versionPayloadsFit(destination: *const Table, source: *const Table) bool {
            if (comptime !integral_enabled) return true;
            if (!integralBank(destination) or destination.mixed_version_rows) return true;
            if (integralBank(source) and !source.integral_layout.out_of_line) return true;
            for (source.columns[0..source.column_count], 0..) |*column, at| {
                if (column.data_type != .varchar and column.data_type != .bpchar) continue;
                const declared = character.declared(column.typmod) orelse return false;
                if (declared <= config.text_bytes / 4) continue;
                for (0..source.version_high) |index| {
                    if (source.versions[index].rowLink() == 0) continue;
                    var scratch: V.Cell = undefined;
                    if (V.outOfLine(borrowVersionCell(source, index, at, &scratch)) != null) return false;
                }
            }
            return true;
        }

        pub fn createBankFits(table: *const Table, columns: []const V.Column, indexes: usize) bool {
            if (comptime integral_enabled) return schemaFits(table, columns) and indexFits(table, indexes, 0);
            return true;
        }

        inline fn integralBytes(table: *const Table, version: usize) []const u8 {
            const stride = table.integral_row_words;
            const words: []const u64 = table.integral_rows[version * stride ..][0..stride];
            return mem.sliceAsBytes(words);
        }

        inline fn mutableIntegralBytes(table: *Table, version: usize) []u8 {
            const stride = table.integral_row_words;
            return mem.sliceAsBytes(table.integral_rows[version * stride ..][0..stride]);
        }

        fn packedTextBytes(bytes: []const u8, wide: bool) []const u8 {
            const width = @sizeOf(usize);
            const len: usize = if (wide) mem.readInt(usize, bytes[0..width], .little) else bytes[0];
            const payload = bytes[if (wide) width else 1 ..];
            if (wide and len > config.text_bytes) {
                const ptr: [*]const u8 = @ptrFromInt(mem.readInt(usize, payload[0..width], .little));
                return ptr[0..len];
            }
            return payload[0..len];
        }

        fn writePackedText(bytes: []u8, value: *const V.Text, mixed: bool) void {
            const width = @sizeOf(usize);
            const payload = bytes[if (mixed) width else 1 ..];
            if (mixed) {
                mem.writeInt(usize, bytes[0..width], value.len, .little);
                if (value.indirect()) {
                    mem.writeInt(usize, payload[0..width], @intFromPtr(value.slice().ptr), .little);
                    return;
                }
            } else {
                bytes[0] = @intCast(value.len);
            }
            @memcpy(payload[0..value.len], value.slice());
        }

        fn readIntegral(table: *const Table, version: usize, column: usize) V.Cell {
            const bytes = integralBytes(table, version);
            const bit: u8 = @as(u8, 1) << @as(u3, @truncate(column));
            if ((bytes[column / 8] & bit) == 0) return .null_value;
            const at = table.integral_layout.offsets[column];
            return switch (table.columns[column].data_type) {
                .smallint => .{ .integer = mem.readInt(i16, bytes[at..][0..2], .little) },
                .integer32 => .{ .integer = mem.readInt(i32, bytes[at..][0..4], .little) },
                .oid => .{ .integer = mem.readInt(u32, bytes[at..][0..4], .little) },
                .date => .{ .date = mem.readInt(i32, bytes[at..][0..4], .little) },
                .integer => .{ .integer = mem.readInt(i64, bytes[at..][0..8], .little) },
                .boolean => .{ .boolean = bytes[at] != 0 },
                .real => .{ .float4 = @bitCast(mem.readInt(u32, bytes[at..][0..4], .little)) },
                .double => .{ .float8 = @bitCast(mem.readInt(u64, bytes[at..][0..8], .little)) },
                inline .timestamp, .timestamptz, .time => |kind| @unionInit(V.Cell, @tagName(kind), mem.readInt(i64, bytes[at..][0..8], .little)),
                inline .text, .varchar, .bpchar, .bytea, .jsonb, .xml => |kind| @unionInit(
                    V.Cell, @tagName(V.cellTag(kind)), V.Text.fromValueBytes(packedTextBytes(bytes[at..], table.integral_layout.wide_columns[column])),
                ),
                else => readGeneric(table, bytes[at..], column),
            };
        }

        fn readGeneric(table: *const Table, bytes: []const u8, column: usize) V.Cell {
            switch (V.cellTag(table.columns[column].data_type)) {
                inline else => |tag| {
                    const P = @FieldType(V.Cell, @tagName(tag));
                    if (P == void) {
                        unreachable;
                    } else if (P == V.Text) {
                        return @unionInit(V.Cell, @tagName(tag), V.Text.fromValueBytes(packedTextBytes(bytes, true)));
                    } else {
                        var value: P = undefined;
                        @memcpy(mem.asBytes(&value), bytes[0..@sizeOf(P)]);
                        return @unionInit(V.Cell, @tagName(tag), value);
                    }
                },
            }
        }

        fn writeGeneric(bytes: []u8, data_type: anytype, cell: *const V.Cell) void {
            switch (V.cellTag(data_type)) {
                inline else => |tag| {
                    const P = @FieldType(V.Cell, @tagName(tag));
                    if (P == void) {
                        unreachable;
                    } else if (P == V.Text) {
                        writePackedText(bytes, &@field(cell.*, @tagName(tag)), true);
                    } else {
                        @memcpy(bytes[0..@sizeOf(P)], mem.asBytes(&@field(cell.*, @tagName(tag))));
                    }
                },
            }
        }

        fn writeIntegralCell(table: *const Table, bytes: []u8, column: usize, cell: *const V.Cell) void {
            writeCellWith(&table.integral_layout, table.columns[0..table.column_count], bytes, column, cell);
        }

        fn writeIntegralWith(layout: anytype, columns: []const V.Column, bytes: []u8, cells: []const V.Cell) void {
            @memset(bytes[0 .. (columns.len + 7) / 8], 0);
            for (cells[0..columns.len], 0..) |*cell, column| if (cell.* != .null_value)
                writeCellWith(layout, columns, bytes, column, cell);
        }

        fn writeCellWith(layout: anytype, columns: []const V.Column, bytes: []u8, column: usize, cell: *const V.Cell) void {
            const bit: u8 = @as(u8, 1) << @as(u3, @truncate(column));
            if (cell.* == .null_value) {
                bytes[column / 8] &= ~bit;
                return;
            }
            bytes[column / 8] |= bit;
            const at = layout.offsets[column];
            switch (columns[column].data_type) {
                .smallint => mem.writeInt(i16, bytes[at..][0..2], @intCast(cell.integer), .little),
                .integer32 => mem.writeInt(i32, bytes[at..][0..4], @intCast(cell.integer), .little),
                .oid => mem.writeInt(u32, bytes[at..][0..4], @intCast(cell.integer), .little),
                .date => mem.writeInt(i32, bytes[at..][0..4], cell.date, .little),
                .integer => mem.writeInt(i64, bytes[at..][0..8], cell.integer, .little),
                .boolean => bytes[at] = @intFromBool(cell.boolean),
                .real => mem.writeInt(u32, bytes[at..][0..4], @bitCast(cell.float4), .little),
                .double => mem.writeInt(u64, bytes[at..][0..8], @bitCast(cell.float8), .little),
                inline .timestamp, .timestamptz, .time => |kind| mem.writeInt(i64, bytes[at..][0..8], @field(cell, @tagName(kind)), .little),
                inline .text, .varchar, .bpchar, .bytea, .jsonb, .xml => |kind| writePackedText(
                    bytes[at..], &@field(cell, @tagName(V.cellTag(kind))), layout.wide_columns[column],
                ),
                else => writeGeneric(bytes[at..], columns[column].data_type, cell),
            }
        }

        /// Values have already passed DML coercion or change-record validation.
        fn writeIntegral(table: *Table, version: usize, cells: []const V.Cell) void {
            const bytes = mutableIntegralBytes(table, version);
            @memset(bytes[0 .. (table.column_count + 7) / 8], 0);
            for (cells[0..table.column_count], 0..) |*cell, column| if (cell.* != .null_value)
                writeIntegralCell(table, bytes, column, cell);
        }

        /// The view can borrow the arena or the caller's scratch. Use one
        /// scratch per live row and keep it in scope until the last read.
        pub inline fn borrowVersionRow(table: *const Table, version: usize, scratch: *VersionRowScratch) *const VersionRow {
            if (comptime integral_enabled) if (integralBank(table)) {
                copyVersionRow(table, version, scratch);
                return scratch;
            };
            return rowAtVersion(table, version);
        }

        /// borrowVersionRow for a key probe that reads only the table's own
        /// columns (key columns and key expressions over them). Integral
        /// banks decode the table's columns and leave the cells past them
        /// unset: clearing a config.columns-wide row once per version made
        /// every scan of the version arena (a UNIQUE check per inserted row)
        /// cost a full-width memset per version.
        pub inline fn borrowVersionKeys(table: *const Table, version: usize, scratch: *VersionRowScratch) *const VersionRow {
            if (comptime integral_enabled) if (integralBank(table)) {
                for (scratch[0..table.column_count], 0..) |*cell, column| cell.* = readIntegral(table, version, column);
                return scratch;
            };
            return rowAtVersion(table, version);
        }

        /// borrowVersionRow into caller storage sized by the table (at least
        /// column_count cells; workspace rows, not a config.columns array on
        /// the stack). Integral banks decode only the table's columns; dense
        /// versions lend their row and leave the scratch untouched.
        pub inline fn borrowRow(table: *const Table, version: usize, scratch: []V.Cell) [*]const V.Cell {
            if (comptime integral_enabled) if (integralBank(table)) {
                for (scratch[0..table.column_count], 0..) |*cell, column| cell.* = readIntegral(table, version, column);
                return scratch.ptr;
            };
            return rowAtVersion(table, version);
        }

        /// Materialize a row the caller can modify or retain independently.
        pub inline fn copyVersionRow(table: *const Table, version: usize, destination: *VersionRow) void {
            if (comptime integral_enabled) if (integralBank(table)) {
                for (destination[0..table.column_count], 0..) |*cell, column| cell.* = readIntegral(table, version, column);
                @memset(destination[table.column_count..], .null_value);
                return;
            };
            destination.* = rowAtVersion(table, version).*;
        }

        /// A single logical cell, valid until its scratch is reused.
        pub inline fn borrowVersionCell(table: *const Table, version: usize, column: usize, scratch: *V.Cell) *const V.Cell {
            if (comptime integral_enabled) if (integralBank(table)) {
                scratch.* = readIntegral(table, version, column);
                return scratch;
            };
            return &rowAtVersion(table, version)[column];
        }

        /// Untyped wire text bytes, valid while the caller holds the version.
        /// SQL value kinds with additional rendering rules use the cell view.
        pub fn borrowPackedText(table: *const Table, version: usize, column: usize) ?[]const u8 {
            if (comptime !integral_enabled) return null;
            if (!integralBank(table)) return null;
            const kind = table.columns[column].data_type;
            if (kind != .text and kind != .varchar) return null;
            const bytes = integralBytes(table, version);
            const bit: u8 = @as(u8, 1) << @as(u3, @truncate(column));
            if (bytes[column / 8] & bit == 0) return null;
            return packedTextBytes(bytes[table.integral_layout.offsets[column]..], table.integral_layout.wide_columns[column]);
        }

        /// Marks the out-of-line values of every version slot in use
        /// (value-heap lane, B12 wave 7): committed, pending and dead
        /// versions alike until reclamation frees them.
        pub fn markValues(table: *const Table, heap: *value_heap.Heap) void {
            if (!heap.holdsValues()) return;
            // Its definition's long texts.
            const Mark = struct {
                fn text(target: *value_heap.Heap, long: *V.Text) Error!void {
                    target.mark(long.slice());
                }
            };
            tableTexts(@constCast(table), heap, Mark.text) catch unreachable;
            // Cells the table keeps beside its versions: per-column order
            // proofs and GROUP BY synopsis keys.
            for (table.column_order[0..]) |*proof| if (V.outOfLine(&proof.last)) |bytes| heap.mark(bytes);
            if (comptime config.summary_groups != 0) for (table.rollups[0..]) |*rollup| {
                for (rollup.groups[0..rollup.used]) |*group| if (V.outOfLine(&group.key)) |bytes| heap.mark(bytes);
            };
            if (comptime integral_enabled) if (integralBank(table)) {
                if (!table.integral_layout.out_of_line) return;
                for (0..table.version_high) |index| {
                    if (table.versions[index].rowLink() == 0) continue;
                    const bytes = integralBytes(table, index);
                    for (table.integral_layout.wide_columns[0..table.column_count], 0..) |wide, at| {
                        if (!wide) continue;
                        const bit: u8 = @as(u8, 1) << @as(u3, @truncate(at));
                        if (bytes[at / 8] & bit == 0) continue;
                        const payload = bytes[table.integral_layout.offsets[at]..];
                        const width = @sizeOf(usize);
                        const len = mem.readInt(usize, payload[0..width], .little);
                        if (len <= config.text_bytes) continue;
                        const ptr: [*]const u8 = @ptrFromInt(mem.readInt(usize, payload[width..][0..width], .little));
                        heap.mark(ptr[0..len]);
                    }
                }
                return;
            };
            for (0..table.version_high) |index| {
                if (table.versions[index].rowLink() == 0) continue;
                for (rowAtVersion(table, index)) |*cell| if (V.outOfLine(cell)) |bytes| heap.mark(bytes);
            }
        }

        /// Moves the out-of-line values a table keeps beside its versions
        /// (order proofs, synopsis keys) with `move` (copyFromInto).
        pub fn moveKeptValues(table: *Table, context: anytype, comptime move: fn (@TypeOf(context), *V.Cell) types.Error!void) types.Error!void {
            exclusive.require();
            for (table.column_order[0..]) |*proof| try move(context, &proof.last);
            if (comptime config.summary_groups != 0) for (table.rollups[0..]) |*rollup| {
                for (rollup.groups[0..rollup.used]) |*group| try move(context, &group.key);
            };
        }

        /// Logical values in storage column order, excluding dense padding.
        pub inline fn versionValues(table: *const Table, version: usize, scratch: []V.Cell) []const V.Cell {
            return borrowRow(table, version, scratch)[0..table.column_count];
        }

        pub inline fn versionCellEquals(table: *const Table, version: usize, column: usize, value: *const V.Cell) bool {
            var scratch: V.Cell = undefined;
            return V.compare(borrowVersionCell(table, version, column, &scratch), value) == 0;
        }

        /// An exclusive DDL or replay caller may borrow an empty scalar
        /// index bank to validate an entire primary key without query scratch.
        pub fn validatePrimaryColumns(table: *Table, columns: []const ColumnNumber, definitions: []const V.Column, snap: Snapshot, control: ?*types.ExecutionControl, duplicate: *u32) types.Error!void {
            exclusive.require();
            const bank = table.key_index[0..];
            if (columns.len == 0 or bank.len == 0 or bank.len & (bank.len - 1) != 0) return error.IndexCapacity;
            // Without a scalar primary key the bank holds no live entries;
            // a reused slot (an ALTER TABLE rewrite copy, a dropped table's
            // slot) can still carry its previous table's: they are stale,
            // not a full index (ADD PRIMARY KEY (a, b) was 54000).
            if (table.primary_column != null) {
                for (bank) |entry| if (entry != 0) return error.IndexCapacity;
            } else @memset(bank, 0);
            defer @memset(bank, 0);
            var entries: usize = 0;
            for (0..table.row_high) |row| {
                const version = visibleAt(table, row, snap) orelse continue;
                if (control) |execution| try execution.checkpoint();
                if (entries >= bank.len / 2) return error.IndexCapacity;
                var hash: u64 = 0x51ed2701a5b3c4d9;
                for (columns) |column| {
                    var scratch: V.Cell = undefined;
                    const cell = borrowVersionCell(table, version, column, &scratch);
                    if (cell.* == .null_value) return error.NotNullViolation;
                    try V.validateValue(&definitions[column], cell);
                    hash = mix(hash ^ V.hash(cell));
                }
                var position: usize = @intCast(hash & (bank.len - 1));
                while (bank[position] != 0) : (position = (position + 1) & (bank.len - 1)) {
                    if (control) |execution| try execution.checkpoint();
                    for (columns) |column| {
                        var scratch: V.Cell = undefined;
                        const candidate = borrowVersionCell(table, version, column, &scratch);
                        if (!versionCellEquals(table, bank[position] - 1, column, candidate)) break;
                    } else {
                        duplicate.* = @intCast(version);
                        return error.PrimaryKeyViolation;
                    }
                }
                bank[position] = version + 1;
                entries += 1;
            }
        }

        fn keyPosition(table: *const Table, version: u32) ?usize {
            const column = table.primary_column orelse return null;
            var scratch: V.Cell = undefined;
            const key = borrowVersionCell(table, version, column, &scratch);
            // A historical version can predate a new primary key. The new
            // index only contains non-null keys, and validation rejects any
            // null visible under the DDL's validation snapshot.
            if (key.* == .null_value) return null;
            return V.hash(key) & (table.key_index.len - 1);
        }

        fn keyHome(table: *const Table, entry: u32) usize {
            // Deletion visits only entries inserted by indexKeyOnly.
            return keyPosition(table, entry - 1).?;
        }

        /// Backward-shift deletion keeps linear probing tombstone-free.
        fn removeAt(table: *const Table, index: []u32, start: usize, comptime home: fn (*const Table, u32) usize) void {
            const mask = index.len - 1;
            var hole = start;
            var probe = start;
            while (true) {
                probe = (probe + 1) & mask;
                const entry = index[probe];
                if (entry == 0) break;
                const distance_entry = (probe -% home(table, entry)) & mask;
                const distance_hole = (probe -% hole) & mask;
                if (distance_hole <= distance_entry) {
                    index[hole] = entry;
                    hole = probe;
                }
            }
            index[hole] = 0;
        }

        pub fn findRow(table: *const Table, rowid: u64) ?u32 {
            var position = mix(rowid) & (table.row_index.len - 1);
            while (true) {
                const entry = table.row_index[position];
                if (entry == 0) return null;
                if (table.rows[entry - 1].rowid == rowid) return entry - 1;
                position = (position + 1) & (table.row_index.len - 1);
            }
        }

        fn indexRow(table: *Table, slot: u32) void {
            var position = rowHome(table, slot + 1);
            while (table.row_index[position] != 0) position = (position + 1) & (table.row_index.len - 1);
            exclusive.publishWord(u32, &table.row_index[position], slot + 1);
        }

        fn unindexRow(table: *Table, slot: u32) void {
            exclusive.require();
            var position = rowHome(table, slot + 1);
            while (table.row_index[position] != slot + 1) {
                if (table.row_index[position] == 0) return;
                position = (position + 1) & (table.row_index.len - 1);
            }
            removeAt(table, table.row_index[0..], position, rowHome);
        }

        /// A published change of one row: the committed values it removes
        /// and adds, with the table summary's commit sequence and row count
        /// before the change (`valid` false: the summary is being rebuilt).
        pub const FactChange = struct {
            removed: ?[]const V.Cell,
            added: ?[]const V.Cell,
            valid: bool,
            prior_csn: u64,
            prior_rows: i64,
            csn: u64,
        };
        /// The executor's fact-summary maintenance (docs/SQL_FACT_SUMMARIES.md),
        /// installed when it first builds a summary. Publication and replay
        /// call it for every row change, before the table summary moves.
        /// Held as the function's address (0: none): the native SB0
        /// backend has no atomics on optional pointers.
        pub const FactObserver = *const fn (table: *const Table, change: FactChange) void;
        pub var fact_observer: usize = 0;

        fn observeFact(table: *const Table, removed: ?u32, added: ?u32, csn: u64) void {
            const address = @atomicLoad(usize, &fact_observer, .acquire);
            if (address == 0) return;
            observeFactRows(table, @ptrFromInt(address), removed, added, csn);
        }

        /// observeFact with an observer: out of line, so that the two rows
        /// it lends are no part of the callers' frames.
        noinline fn observeFactRows(table: *const Table, observer: FactObserver, removed: ?u32, added: ?u32, csn: u64) void {
            var removed_scratch: VersionRowScratch = undefined;
            var added_scratch: VersionRowScratch = undefined;
            observer(table, .{
                .removed = if (removed) |version| versionValues(table, version, &removed_scratch) else null,
                .added = if (added) |version| versionValues(table, version, &added_scratch) else null,
                .valid = table.summary.valid,
                .prior_csn = table.summary.csn,
                .prior_rows = table.summary.rows,
                .csn = csn,
            });
        }

        /// Called only at durable publication or validated change-record replay.
        pub fn summarize(table: *Table, version: u32, add: bool, csn: u64) void {
            exclusive.require();
            observeFact(table, if (add) null else version, if (add) version else null, csn);
            changeSummary(table, version, add, csn);
            if (table.summary.valid and table.summary.rows == 0) {
                resetRollups(table);
                table.summary.primary_bounds = .{};
            }
        }

        pub fn summarizeUpdate(table: *Table, old: u32, new: u32, csn: u64) void {
            exclusive.require();
            // An update does not empty/reinitialize the table's summaries.
            observeFact(table, old, new, csn);
            changeSummary(table, old, false, csn);
            changeSummary(table, new, true, csn);
        }

        /// Durable publication of an UPDATE: summarizeUpdate and scanPublish
        /// of the new version with each row decoded once, and with work for
        /// the columns that changed only. A row of a wide table with several
        /// rollups otherwise costs two passes over every column of each.
        pub noinline fn publishUpdate(table: *Table, old: u32, new: u32, csn: u64) void {
            exclusive.require();
            observeFact(table, old, new, csn);
            var before_scratch: VersionRowScratch = undefined;
            var after_scratch: VersionRowScratch = undefined;
            const before = versionValues(table, old, &before_scratch);
            const after = versionValues(table, new, &after_scratch);
            if (table.summary.valid) {
                const summary = &table.summary;
                summary.csn = csn;
                if (table.primary_column) |primary| observePrimary(summary, &after[primary]);
                adjustColumns(summary.columns[0..after.len], before, after);
                updateGroups(table, before, after);
            }
            scanUpdate(table, new, before, after);
        }

        /// The change an UPDATE makes to the totals over its row's columns:
        /// what removing `before` and adding `after` comes to.
        fn adjustColumns(columns: []ColumnSummary, before: []const V.Cell, after: []const V.Cell) void {
            for (before, after, columns) |*old, *cell, *column| {
                if (old.* == .integer and cell.* == .integer) {
                    if (old.integer != cell.integer) column.total += @as(i128, cell.integer) - old.integer;
                    continue;
                }
                if (old.* != .null_value) column.nonnull -= 1;
                if (cell.* != .null_value) column.nonnull += 1;
                if (old.* == .integer) column.total -= old.integer;
                if (cell.* == .integer) column.total += cell.integer;
            }
        }

        /// summarizeGroups of an UPDATE's old row removed and its new row
        /// added.
        fn updateGroups(table: *Table, before: []const V.Cell, after: []const V.Cell) void {
            exclusive.require();
            if (comptime config.summary_groups != 0) {
                var dropped = false;
                for (table.columns[0..table.column_count], table.rollups[0..table.column_count], 0..) |definition, *rollup, key_column| {
                    if (!rollup.valid or !summaryKeyType(definition.data_type)) continue;
                    if (V.compare(&before[key_column], &after[key_column]) == 0) {
                        // The row stays in its group, which has to be known.
                        const at = rollupGroupIndex(rollup, &before[key_column]);
                        if (at == null or rollup.groups[at.?].rows == 0) {
                            rollup.valid = false;
                            dropped = true;
                        } else adjustColumns(rollup.groups[at.?].columns[0..after.len], before, after);
                    } else if (!summarizeGroup(table, rollup, key_column, before, false) or !summarizeGroup(table, rollup, key_column, after, true)) {
                        dropped = true;
                    }
                }
                if (comptime lazy_rollups) if (dropped) releaseIdleRollups(table);
            }
        }

        fn changeSummary(table: *Table, version: u32, add: bool, csn: u64) void {
            exclusive.require();
            if (!table.summary.valid) return;
            changeValidSummary(table, version, add, csn);
        }

        noinline fn changeValidSummary(table: *Table, version: u32, add: bool, csn: u64) void {
            var row_scratch: VersionRowScratch = undefined;
            const cells = versionValues(table, version, &row_scratch);
            observeSummary(&table.summary, cells, table.primary_column, add, csn);
            summarizeGroups(table, cells, add);
        }

        fn observePrimary(summary: *Summary, value: *const V.Cell) void {
            if (value.* != .integer) return;
            const bounds = &summary.primary_bounds;
            if (!bounds.known) bounds.* = .{ .known = true, .low = value.integer, .high = value.integer }
            else { bounds.low = @min(bounds.low, value.integer); bounds.high = @max(bounds.high, value.integer); }
        }

        pub fn observeSummary(summary: *Summary, cells: []const V.Cell, primary_column: ?usize, add: bool, csn: u64) void {
            const sign: i64 = if (add) 1 else -1;
            summary.rows += sign;
            summary.csn = csn;
            if (add) if (primary_column) |primary| observePrimary(summary, &cells[primary]);
            for (cells, summary.columns[0..cells.len]) |*cell, *column| {
                if (cell.* == .null_value) continue;
                column.nonnull += sign;
                if (cell.* == .integer) column.total += @as(i128, cell.integer) * sign;
            }
        }

        pub fn initSummary(table: *Table, csn: u64) void {
            exclusive.require();
            clearSummary(table, true, csn);
            resetRollups(table);
        }

        /// Empties the committed summary (its per-column part stays the
        /// table's own: the definition block with dynamic_schema).
        fn clearSummary(table: *Table, valid: bool, csn: u64) void {
            exclusive.require();
            if (comptime dynamic_schema) {
                const columns = table.summary.columns;
                @memset(columns, .{});
                table.summary = .{ .valid = valid, .csn = csn, .columns = columns };
            } else table.summary = .{ .valid = valid, .csn = csn };
        }

        /// Per-column room for a summary built off to the side (ANALYZE):
        /// the summary's own array inline, a caller buffer with
        /// dynamic_schema.
        pub const SummaryColumns = if (dynamic_schema) [config.columns]ColumnSummary else void;

        pub fn freshSummary(csn: u64, columns: *SummaryColumns, width: usize) Summary {
            if (comptime dynamic_schema) {
                @memset(columns[0..width], .{});
                return .{ .valid = true, .csn = csn, .columns = columns[0..width] };
            }
            return .{ .valid = true, .csn = csn };
        }

        /// Installs a summary built by freshSummary + observeSummary.
        pub fn installSummary(table: *Table, summary: *const Summary) void {
            exclusive.require();
            if (comptime dynamic_schema) {
                const columns = table.summary.columns;
                const width = @min(columns.len, summary.columns.len);
                table.summary = summary.*;
                table.summary.columns = columns;
                @memcpy(columns[0..width], summary.columns[0..width]);
            } else table.summary = summary.*;
        }

        /// Carves the rollup memory for the table's current definition and
        /// empties every rollup: one per key column among the first
        /// rollup_keys of a supported type; the others stay invalid.
        fn resetRollups(table: *Table) void {
            exclusive.require();
            if (comptime config.summary_groups == 0) return;
            if (comptime lazy_rollups) {
                // Valid and empty; memory comes with the first group.
                releaseRollups(table);
                const width = table.column_count;
                const limit = rollupKeyLimit(width);
                var keys: usize = 0;
                for (table.columns[0..width], table.rollups[0..width]) |definition, *rollup| {
                    if (keys == limit) break;
                    if (!summaryKeyType(definition.data_type)) continue;
                    keys += 1;
                    rollup.valid = true;
                }
                return;
            }
            if (comptime !config.external_storage) table.rollup_words = &table.rollup_static;
            @memset(table.rollups[0..], .{});
            const width = table.column_count;
            const per = rollupWords(width) orelse return;
            var at: usize = 0;
            var keys: usize = 0;
            for (table.columns[0..width], table.rollups[0..width]) |definition, *rollup| {
                if (keys == rollup_keys) break;
                if (!summaryKeyType(definition.data_type)) continue;
                keys += 1;
                if (table.rollup_words.len - at < per) break;
                carveRollup(rollup, table.rollup_words[at..][0..per], width, config.summary_groups);
                at += per;
            }
        }

        /// A copy's rollups: its own memory, the source's groups.
        fn copyRollups(destination: *Table, source: *const Table) void {
            exclusive.require();
            if (comptime config.summary_groups == 0) return;
            resetRollups(destination);
            // Banked: the copy's block holds the source's valid rollups.
            if (comptime lazy_rollups) {
                const shared = @min(destination.rollups.len, source.rollups.len);
                for (destination.rollups[0..shared], source.rollups[0..shared]) |*into, *from| {
                    if (!from.valid) into.valid = false;
                }
                if (source.rollup_capacity != 0 and !resizeRollups(destination, source.rollup_capacity)) {
                    for (destination.rollups[0..]) |*rollup| rollup.valid = false;
                    return;
                }
            }
            const width = @min(destination.rollups.len, source.rollups.len);
            for (destination.rollups[0..width], source.rollups[0..width]) |*into, *from| {
                if (!into.valid) continue;
                if (!from.valid or from.groups.len != into.groups.len or from.used > into.groups.len or
                    (from.used != 0 and from.groups[0].columns.len != into.groups[0].columns.len))
                {
                    into.valid = false;
                    continue;
                }
                for (into.groups[0..from.used], from.groups[0..from.used]) |*group, *original| {
                    group.key = original.key;
                    group.rows = original.rows;
                    @memcpy(group.columns, original.columns);
                }
                @memcpy(into.buckets, from.buckets);
                into.used = from.used;
            }
        }

        /// Returns a table's rollup block to its bank arena; every rollup
        /// is invalid until resetRollups (lazy_rollups).
        fn releaseRollups(table: *Table) void {
            exclusive.require();
            if (comptime !lazy_rollups) return;
            @memset(table.rollups[0..], .{});
            if (table.bank_pool) |pool| pool.arena.release(table.rollup_words);
            table.rollup_words = &.{};
            table.rollup_capacity = 0;
        }

        /// Moves a table's valid rollups to a block of `groups` groups each
        /// (lazy_rollups): their groups keep their positions (rollupGroupIndex
        /// codes stay), the buckets are rebuilt. False, changing nothing,
        /// when the bank arena cannot supply it. Rollup memory changes only
        /// at publication and replay, when no reader holds it, so the old
        /// block returns at once.
        fn resizeRollups(table: *Table, groups: usize) bool {
            exclusive.require();
            if (comptime !lazy_rollups) return false;
            const pool = table.bank_pool orelse return false;
            const width = table.column_count;
            var keys: usize = 0;
            for (table.rollups[0..]) |*rollup| {
                if (!rollup.valid) continue;
                if (rollup.used > groups) return false;
                keys += 1;
            }
            if (keys == 0) return false;
            const per = rollupWordsFor(groups, width) orelse return false;
            const words = math.mul(usize, keys, per) catch return false;
            // Rows come first: synopses never take the last eighth of the
            // arena (at most page_words of it when large blocks may take
            // pages of their own).
            const capacity = pool.arena.capacity();
            const least = pool.policy.page_words;
            const kept = if (least == 0) capacity / 8 else @min(capacity / 8, least);
            if (words > capacity or pool.arena.used + words > capacity - kept) return false;
            const block = pool.arena.acquire(words) orelse return false;
            var at: usize = 0;
            for (table.rollups[0..]) |*rollup| {
                if (!rollup.valid) continue;
                const previous = rollup.*;
                carveRollup(rollup, block[at..][0..per], width, groups);
                at += per;
                for (rollup.groups[0..previous.used], previous.groups[0..previous.used], 0..) |*group, *from, index| {
                    group.key = from.key;
                    group.rows = from.rows;
                    const shared = @min(group.columns.len, from.columns.len);
                    @memcpy(group.columns[0..shared], from.columns[0..shared]);
                    insertBucket(rollup, index);
                }
                rollup.used = previous.used;
            }
            pool.arena.release(table.rollup_words);
            table.rollup_words = block;
            table.rollup_capacity = groups;
            return true;
        }

        /// Returns the block of a table none of whose rollups is valid any
        /// more (lazy_rollups).
        fn releaseIdleRollups(table: *Table) void {
            exclusive.require();
            if (table.rollup_words.len == 0) return;
            for (table.rollups[0..]) |*rollup| if (rollup.valid) return;
            releaseRollups(table);
        }

        /// Room for one more group in a table's rollups (lazy_rollups).
        fn growRollups(table: *Table) bool {
            exclusive.require();
            if (comptime !lazy_rollups) return false;
            const current = table.rollup_capacity;
            if (current >= config.summary_groups) return false;
            const groups = if (current == 0) rollup_first_groups else @min(config.summary_groups, current * 2);
            return resizeRollups(table, groups);
        }

        fn rollupHash(key: *const V.Cell) usize {
            return if (key.* == .null_value) 0x9e3779b9 else V.hash(key);
        }

        /// Files group `index` (not in the buckets yet) under its key.
        fn insertBucket(rollup: *Rollup, index: usize) void {
            const mask = rollup.buckets.len - 1;
            var bucket = rollupHash(&rollup.groups[index].key) & mask;
            while (rollup.buckets[bucket] != 0) bucket = (bucket + 1) & mask;
            rollup.buckets[bucket] = @intCast(index + 1);
        }

        /// Equality must also preserve the displayed representative. NUMERIC
        /// scale, float signed zero and equivalent interval forms need more
        /// representative tracking, so retain ordinary grouping for those.
        pub fn summaryKeyType(data_type: types.DataType) bool {
            return switch (data_type) {
                .integer, .integer32, .smallint, .oid, .text, .name, .boolean,
                .date, .timestamp, .timestamptz => true,
                else => false,
            };
        }

        fn summarizeGroups(table: *Table, cells: []const V.Cell, add: bool) void {
            exclusive.require();
            if (comptime config.summary_groups != 0) {
                var dropped = false;
                defer if (comptime lazy_rollups) if (dropped) releaseIdleRollups(table);
                for (table.columns[0..table.column_count], table.rollups[0..table.column_count], 0..) |definition, *rollup, key_column| {
                    if (!rollup.valid) continue;
                    if (!summaryKeyType(definition.data_type)) continue;
                    if (!summarizeGroup(table, rollup, key_column, cells, add)) dropped = true;
                }
            }
        }

        /// One row in or out of one valid rollup. False: the rollup is
        /// invalid now.
        fn summarizeGroup(table: *Table, rollup: *Rollup, key_column: usize, cells: []const V.Cell, add: bool) bool {
            const sign: i64 = if (add) 1 else -1;
            const key = &cells[key_column];
            const at = rollupGroupIndex(rollup, key) orelse rollup.used;
            if (at == rollup.used) {
                // A new group: a full rollup grows (lazy_rollups) or
                // is dropped, and so is one that loses an unknown row.
                if (!add) { rollup.valid = false; return false; }
                if (at == rollup.groups.len and !growRollups(table)) { rollup.valid = false; return false; }
                rollup.groups[at].key = key.*;
                rollup.groups[at].rows = 0;
                @memset(rollup.groups[at].columns, .{});
                insertBucket(rollup, at);
                rollup.used += 1;
            }
            const group = &rollup.groups[at];
            if (!add and group.rows == 0) { rollup.valid = false; return false; }
            group.rows += sign;
            for (cells, group.columns[0..table.column_count]) |*cell, *column| {
                if (cell.* == .null_value) continue;
                column.nonnull += sign;
                if (cell.* == .integer) column.total += @as(i128, cell.integer) * sign;
            }
            return true;
        }

        /// The position of `key` among a valid rollup's groups. Readers use
        /// it as an exact, stable code for a committed column value.
        pub fn rollupGroupIndex(rollup: *const Rollup, key: *const V.Cell) ?usize {
            if (comptime config.summary_groups == 0) return null;
            if (rollup.buckets.len == 0) return null;
            const mask = rollup.buckets.len - 1;
            var bucket = rollupHash(key) & mask;
            while (rollup.buckets[bucket] != 0) : (bucket = (bucket + 1) & mask) {
                const at = rollup.buckets[bucket] - 1;
                if (V.compare(&rollup.groups[at].key, key) == 0) return at;
            }
            return null;
        }

        pub fn indexKey(table: *Table, version: u32) void {
            var row_scratch: VersionRowScratch = undefined;
            for (versionValues(table, version, &row_scratch), table.integer_bounds[0..table.column_count]) |*cell, *bounds| {
                observeBounds(bounds, cell);
            }
            noteOrder(table, version);
            notePrimaryDirectory(table, version);
            indexKeyOnly(table, version);
            indexSecondary(table, version);
        }

        fn notePrimaryDirectory(table: *Table, version: u32) void {
            const column = table.primary_column orelse return;
            const hint = &table.primary_directory;
            if (hint.state == .disabled) return;
            const entry = &table.versions[version];
            var scratch: V.Cell = undefined;
            const key = borrowVersionCell(table, version, column, &scratch);
            if (key.* != .integer) { hint.state = .disabled; return; }
            if (hint.state == .empty) {
                if (entry.rowLink() != 1 or entry.olderLink() != 0) { hint.state = .disabled; return; }
                hint.* = .{ .state = .candidate, .base = key.integer };
            }
            // Dense key-to-slot mappings are stronger eligibility evidence
            // than monotonic order: sparse ordered keys disable speculation.
            if (@as(i128, key.integer) != @as(i128, hint.base) + entry.rowSlot())
                hint.state = .disabled;
        }

        fn noteOrder(table: *Table, version: u32) void {
            const entry = &table.versions[version];
            for (table.column_order[0..table.column_count], 0..) |*proof, column| {
                // Compressed values say nothing about their order.
                if (table.columns[column].not_null_state.packs) {
                    proof.state = .unordered;
                    continue;
                }
                var scratch: V.Cell = undefined;
                const value = borrowVersionCell(table, version, column, &scratch);
                if (entry.olderLink() != 0) {
                    if (entry.olderLink() == version + 1 or table.versions[entry.olderLink() - 1].rowLink() == 0) {
                        proof.state = .unordered;
                    } else if (proof.state != .unordered) {
                        var previous: V.Cell = undefined;
                        const old = borrowVersionCell(table, entry.olderLink() - 1, column, &previous);
                        if (V.compare(value, old) != 0) proof.state = .unordered;
                    }
                    continue;
                }
                // The first row after reset/full reclamation can start a new
                // proof. Other inserts must be appended to the directory.
                if (entry.rowLink() == 1 and table.row_high == 1) {
                    proof.* = .{ .state = if (value.* == .null_value) .unordered else .one, .last = value.* };
                    continue;
                }
                if (proof.state == .unordered) continue;
                if (entry.rowLink() != table.row_high or value.* == .null_value) { proof.state = .unordered; continue; }
                const compared = V.compare(value, &proof.last);
                proof.state = switch (proof.state) {
                    .one => if (compared > 0) .increasing else if (compared < 0) .decreasing else .unordered,
                    .increasing => if (compared > 0) .increasing else .unordered,
                    .decreasing => if (compared < 0) .decreasing else .unordered,
                    .empty, .unordered => .unordered,
                };
                if (proof.state != .unordered) proof.last = value.*;
            }
        }

        fn indexKeyOnly(table: *Table, version: u32) void {
            var position = keyPosition(table, version) orelse return;
            while (table.key_index[position] != 0) position = (position + 1) & (table.key_index.len - 1);
            exclusive.publishWord(u32, &table.key_index[position], version + 1);
        }

        fn unindexKey(table: *Table, version: u32) void {
            exclusive.require();
            var position = keyPosition(table, version) orelse return;
            while (table.key_index[position] != version + 1) {
                if (table.key_index[position] == 0) return;
                position = (position + 1) & (table.key_index.len - 1);
            }
            removeAt(table, table.key_index[0..], position, keyHome);
        }

        /// Probe the primary-key index using the dirty-snapshot rules shared
        /// with secondary unique indexes. The row being updated never conflicts.
        pub fn primaryKeyCheck(table: *const Table, key: *const V.Cell, own_slot: u32, snap: Snapshot) KeyState {
            const column = table.primary_column orelse return .free;
            if (key.* == .null_value) return .free;
            var waiting: ?u16 = null;
            const mask = table.key_index.len - 1;
            var position = V.hash(key) & mask;
            while (true) : (position = (position + 1) & mask) {
                const entry = table.key_index[position];
                if (entry == 0) break;
                const index = entry - 1;
                if (!versionCellEquals(table, index, column, key)) continue;
                const version = &table.versions[index];
                if (version.rowSlot() == own_slot) continue;
                if (classify(version, index, snap, &waiting)) |state| return state;
            }
            return if (waiting) |slot| .{ .wait = slot } else .free;
        }

        /// Cache hints for a version's stamp and the cells of `columns`.
        /// A point read loads these lines next; requesting them together
        /// overlaps their misses instead of taking them one after another.
        pub inline fn prefetchVersion(table: *const Table, version: usize, columns: []const u16) void {
            if (version >= table.versions.len) return;
            @prefetch(&table.versions[version], .{});
            if (comptime integral_enabled) if (integralBank(table)) {
                if (table.mixed_version_rows) {
                    const bytes = integralBytes(table, version);
                    @prefetch(bytes.ptr, .{});
                    for (columns) |column| @prefetch(bytes.ptr + table.integral_layout.offsets[column], .{});
                }
                return;
            };
            const row = rowAtVersion(table, version);
            for (columns) |column| @prefetch(&row[column], .{});
        }

        inline fn prefetchNewest(table: *const Table, slot: usize, column: usize) void {
            const newest = table.rows[slot].newest;
            if (newest != 0) prefetchVersion(table, newest - 1, &.{@intCast(column)});
        }

        /// Visible version whose primary key equals value. Returning the hit
        /// avoids walking its MVCC chain twice in read execution.
        pub fn lookupVersionAt(table: *const Table, value: *const V.Cell, snap: Snapshot) ?u32 {
            const column = table.primary_column orelse return null;
            if (value.* == .null_value) return null;
            countPath("lookups");
            // Ordered integral keys often share an offset with directory slots.
            // This is only a candidate: validate the canonical visible version
            // and its exact key before accepting it. Holes, compaction, key
            // changes and unmatched older/own versions retain the hash probe.
            if (value.* == .integer and table.primary_directory.state == .candidate) {
                const offset = @as(i128, value.integer) - table.primary_directory.base;
                if (offset >= 0 and offset < table.row_high) {
                    // The newest version's stamp and key cell are the next
                    // two dependent loads: request both lines at once.
                    prefetchNewest(table, @intCast(offset), column);
                    if (visibleAt(table, @intCast(offset), snap)) |candidate| {
                        var scratch: V.Cell = undefined;
                        const key = borrowVersionCell(table, candidate, column, &scratch);
                        if (key.* == .integer and key.integer == value.integer) {
                            countPath("directory_hits");
                            return candidate;
                        }
                    }
                }
            }
            var position = V.hash(value) & (table.key_index.len - 1);
            while (true) {
                const entry = table.key_index[position];
                countPath("hash_probes");
                if (entry == 0) return null;
                prefetchVersion(table, entry - 1, &.{@intCast(column)});
                if (versionCellEquals(table, entry - 1, column, value)) {
                    const slot = table.versions[entry - 1].rowSlot();
                    if (visibleAt(table, slot, snap) == entry - 1) return entry - 1;
                }
                position = (position + 1) & (table.key_index.len - 1);
            }
        }

        /// Hints what a dense-directory lookup of integral `key` will read:
        /// the slot's newest version and the given cells of its row. Only a
        /// prefetch; lookupVersionAt still validates every candidate.
        pub fn prefetchKey(table: *const Table, key: i64, columns: []const u16) void {
            if (table.primary_directory.state != .candidate) return;
            const offset = @as(i128, key) - table.primary_directory.base;
            if (offset < 0 or offset >= table.row_high) return;
            const ref = table.rows[@intCast(offset)].newest;
            if (ref == 0) return;
            if (comptime integral_enabled) if (integralBank(table)) {
                prefetchVersion(table, ref - 1, columns);
                return;
            };
            @prefetch(&table.versions[ref - 1], .{});
            const row = rowAtVersion(table, ref - 1);
            for (columns) |column| {
                const cell: [*]const u8 = @ptrCast(&row[column]);
                @prefetch(cell, .{});
                @prefetch(cell + @sizeOf(V.Cell) - 1, .{});
            }
        }

        /// Directory slot of the row visible to `snap` whose key equals value.
        pub fn lookupKeyAt(table: *const Table, value: *const V.Cell, snap: Snapshot) ?u32 {
            const version = lookupVersionAt(table, value, snap) orelse return null;
            return table.versions[version].rowSlot();
        }

        /// Directory slot of the committed row whose key equals value.
        pub fn lookupKey(table: *const Table, value: *const V.Cell) ?u32 {
            return lookupKeyAt(table, value, committed_view);
        }

        pub fn freeVersions(table: *const Table) usize {
            return table.versions.len - table.version_used;
        }

        /// Installs a logical row after the caller has reserved capacity.
        /// Linking the version does not publish it to other snapshots.
        /// Indexing and the transaction or replay bookkeeping are separate.
        pub inline fn createVersion(table: *Table, origin: VersionOrigin, cells: []const V.Cell) u32 {
            const version = allocVersion(table);
            const full_width = cells.len == config.columns;
            table.versions[version] = .{
                .row_link = origin.row + 1,
                .older_link = origin.older,
                .cells = if (comptime split_versions) {} else if (full_width) cells[0..config.columns].* else @splat(.null_value),
            };
            table.versions[version].initCreation(origin);
            if (comptime integral_enabled) if (integralBank(table)) {
                writeIntegral(table, version, cells);
                exclusive.publishWord(u32, &table.rows[origin.row].newest, version + 1);
                return version;
            };
            if (comptime split_versions) {
                mutableVersionRow(table, version).* = if (full_width) cells[0..config.columns].* else @splat(.null_value);
            }
            if (!full_width) @memcpy(mutableVersionRow(table, version)[0..cells.len], cells);
            // Concurrent readers follow newest to the version: it is
            // complete (stamps pending, so invisible to them) before it.
            exclusive.publishWord(u32, &table.rows[origin.row].newest, version + 1);
            return version;
        }

        /// A version slot as PostgreSQL's heap places tuples without VACUUM
        /// (the ctid systemValues shows): past the high-water mark while
        /// it has room, a reclaimed slot only once it is full; a table
        /// holding no version starts again at slot 0 (TRUNCATE's new
        /// storage once its old versions are reclaimed).
        fn allocVersion(table: *Table) u32 {
            if (table.version_used == 0) {
                table.version_high = 0;
                table.version_free = 0;
            }
            table.version_used += 1;
            if (table.version_free != 0 and table.version_high == table.versions.len) {
                const version = table.version_free - 1;
                table.version_free = table.versions[version].olderLink();
                return version;
            }
            table.version_high += 1;
            return @intCast(table.version_high - 1);
        }

        fn freeVersion(table: *Table, version: u32) void {
            exclusive.require();
            table.versions[version].setRowLink(0);
            table.versions[version].setOlderLink(table.version_free);
            table.version_free = version + 1;
            table.version_used -= 1;
        }

        /// A row slot past the high-water mark, a freed one once the
        /// directory is full. An empty directory restarts at slot 0 (the
        /// slots of a rolled-back INSERT), so rows keep insertion order; a
        /// table with published scan slots keeps them.
        pub fn allocRow(table: *Table, rowid: u64) u32 {
            if (table.row_used == 0 and table.row_high != 0 and table.scan_high == 0) {
                table.row_free = 0;
                exclusive.publishWord(usize, &table.row_high, 0);
            }
            var slot: u32 = @intCast(table.row_high);
            const fresh = !(table.row_high == table.rows.len and table.row_free != 0);
            if (!fresh) {
                // A full directory reuses the most recently freed slot.
                slot = table.row_free - 1;
                const next = table.rows[slot].rowid;
                table.row_free = if (next <= table.rows.len) @intCast(next) else 0;
            }
            table.row_used += 1;
            table.row_generation +%= 1;
            table.rows[slot] = .{ .rowid = rowid, .generation = table.row_generation, .newest = 0 };
            // A reader scanning to row_high finds the slot initialized (and
            // empty: newest stays 0 until createVersion links a version).
            if (fresh) exclusive.publishWord(usize, &table.row_high, table.row_high + 1);
            indexRow(table, slot);
            return slot;
        }

        /// Slots at and above row_high keep newest == 0: a reader that loads
        /// a slot before the writer's row_high store sees an empty row, not
        /// a stale one (rows a reset, compaction or new bank left behind).
        fn clearSlotsAbove(table: *Table) void {
            for (table.rows[@min(table.row_high, table.rows.len)..]) |*row| row.newest = 0;
        }

        /// Reclamation case 3: the row's last version is gone.
        fn freeRow(table: *Table, slot: u32) void {
            exclusive.require();
            unindexRow(table, slot);
            table.rows[slot].newest = 0;
            table.row_generation +%= 1;
            table.rows[slot].generation = table.row_generation;
            table.row_used -= 1;
            table.rows[slot].rowid = table.row_free;
            table.row_free = slot + 1;
        }

        /// Unlink, unindex and free one version; frees its row if empty.
        pub fn reclaimVersion(table: *Table, version: u32) void {
            exclusive.require();
            const slot = table.versions[version].rowSlot();
            const row = &table.rows[slot];
            if (row.newest == version + 1) {
                row.newest = table.versions[version].olderLink();
            } else {
                var previous = row.newest - 1;
                while (table.versions[previous].olderLink() != version + 1) previous = table.versions[previous].olderLink() - 1;
                table.versions[previous].setOlderLink(table.versions[version].olderLink());
            }
            unindexKey(table, version);
            unindexSecondary(table, version);
            freeVersion(table, version);
            if (row.newest == 0) freeRow(table, slot);
        }

        /// Reclamation case 2 at the Raw's horizon (Wave 1: its current csn).
        pub fn vacuum(table: *Table, horizon: u64) usize {
            exclusive.require();
            return vacuumRange(table, horizon, 0, table.version_high);
        }

        pub fn vacuumRange(table: *Table, horizon: u64, first: usize, end: usize) usize {
            exclusive.require();
            var freed: usize = 0;
            for (first..end) |index| {
                const version = &table.versions[index];
                const deletion_csn = version.deletionCsn();
                if (version.rowLink() == 0 or deletion_csn == 0 or deletion_csn > horizon) continue;
                reclaimVersion(table, @intCast(index));
                freed += 1;
            }
            return freed;
        }

        /// Reclamation case 2 by snapshot intervals (capacity lane, RB-13):
        /// a committed dead version no snapshot point can see.
        pub fn vacuumIntervals(table: *Table, horizon: Horizon, first: usize, end: usize) usize {
            exclusive.require();
            var freed: usize = 0;
            for (first..end) |index| {
                const version = &table.versions[index];
                if (version.rowLink() == 0) continue;
                const deletion_csn = version.deletionCsn();
                const creation_csn = version.creationCsn();
                if (deletion_csn == 0 or creation_csn == 0 or horizon.sees(creation_csn, deletion_csn)) continue;
                reclaimVersion(table, @intCast(index));
                freed += 1;
            }
            return freed;
        }

        /// A committed dead version no snapshot point can see.
        pub fn reclaimableAt(table: *const Table, version: u32, horizon: Horizon) bool {
            const entry = &table.versions[version];
            if (entry.rowLink() == 0) return false;
            const deletion_csn = entry.deletionCsn();
            const creation_csn = entry.creationCsn();
            return deletion_csn != 0 and creation_csn != 0 and !horizon.sees(creation_csn, deletion_csn);
        }

        /// ensureVersions without reclamation: `count` new versions fit.
        pub fn versionsFit(table: *const Table, count: usize) bool {
            return freeVersions(table) >= count and indexRoom(table, count);
        }

        /// ensureVersions reclaiming by snapshot intervals.
        pub fn ensureVersionsAt(table: *Table, count: usize, horizon: Horizon) Error!void {
            if (versionsFit(table, count)) return;
            _ = vacuumIntervals(table, horizon, 0, table.version_high);
            if (freeVersions(table) < count) return error.VersionCapacity;
            if (!indexRoom(table, count)) return error.IndexCapacity;
        }

        /// ensureRowSlot reclaiming by snapshot intervals.
        pub fn ensureRowSlotAt(table: *Table, horizon: Horizon) Error!void {
            if (table.row_high < table.rows.len) return;
            if (table.row_used == table.rows.len) _ = vacuumIntervals(table, horizon, 0, table.version_high);
            if (table.row_used == table.rows.len) return error.RowCapacity;
            if (reusesFreeSlot(table)) return;
            compact(table);
        }

        /// A full directory compacts once at least 1/8 of its slots are
        /// free: compaction is stable (physical order and the order proofs
        /// survive a batch delete followed by appends) and costs at most
        /// about eight row moves per later insert. With fewer free slots it
        /// reuses one in O(1) (PERF-12), which near-full churn needs; a reused
        /// slot below row_high leaves the order proofs unordered.
        fn reusesFreeSlot(table: *const Table) bool {
            return table.row_free != 0 and (table.rows.len - table.row_used) * 8 < table.rows.len;
        }

        fn compact(table: *Table) void {
            exclusive.require();
            const maintain_projection = hasCompactScan(table);
            var write: usize = 0;
            for (0..table.row_high) |read| {
                if (table.rows[read].newest == 0) continue;
                if (maintain_projection) {
                    if (read == write and read >= table.scan_high) {
                        table.scan_live[write] = 0;
                        clearScanSlot(table, write);
                    }
                }
                if (read != write) {
                    table.primary_directory.state = .disabled;
                    if (maintain_projection) {
                        if (read < table.scan_high) {
                            table.scan_live[write] = table.scan_live[read];
                            moveScanSlot(table, read, write);
                        } else {
                            // An unpublished appended row has no committed data.
                            table.scan_live[write] = 0;
                            clearScanSlot(table, write);
                        }
                    }
                    table.rows[write] = table.rows[read];
                    table.row_generation +%= 1;
                    table.rows[write].generation = table.row_generation;
                    var ref = table.rows[write].newest;
                    while (ref != 0) : (ref = table.versions[ref - 1].olderLink()) table.versions[ref - 1].setRowLink(@intCast(write + 1));
                }
                write += 1;
            }
            table.row_high = write;
            table.row_free = 0;
            clearSlotsAbove(table);
            if (maintain_projection) {
                table.scan_high = write;
                // Slots appended later find their non-NULL bits clear.
                if (write % 64 != 0) for (0..table.scan_columns) |column| {
                    table.scan_nonnull[column * planeWords(table) + write / 64] &= (@as(u64, 1) << @intCast(write % 64)) - 1;
                };
                rebuildPresence(table);
            }
            @memset(table.row_index[0..], 0);
            for (0..write) |slot| indexRow(table, @intCast(slot));
        }

        /// On-demand reclamation so `count` new versions fit, else 53200.
        pub fn ensureVersions(table: *Table, count: usize, horizon: u64) Error!void {
            if (freeVersions(table) >= count and indexRoom(table, count)) return;
            _ = vacuum(table, horizon);
            // A banked table (replay) moves to a larger block at once.
            if (freeVersions(table) < count) if (comptime dynamic_banks) if (table.bank_pool != null) try growBank(table, 0, table.versions.len + count, false);
            if (freeVersions(table) < count) return error.VersionCapacity;
            if (!indexRoom(table, count)) return error.IndexCapacity;
        }

        /// On-demand reclamation so one new row slot fits: a full directory
        /// compacts or reuses a freed slot (reusesFreeSlot).
        pub fn ensureRowSlot(table: *Table, horizon: u64) Error!void {
            if (table.row_high < table.rows.len) return;
            if (table.row_used == table.rows.len) _ = vacuum(table, horizon);
            if (table.row_used == table.rows.len) if (comptime dynamic_banks) if (table.bank_pool != null) {
                try growBank(table, table.rows.len + 1, 0, false);
                return;
            };
            if (table.row_used == table.rows.len) return error.RowCapacity;
            if (reusesFreeSlot(table)) return;
            compact(table);
        }

        pub fn liveRows(table: *const Table) usize {
            var count: usize = 0;
            for (0..table.row_high) |slot| if (table.rows[slot].newest != 0 and visible(table, slot) != null) {
                count += 1;
            };
            return count;
        }

        pub fn stats(table: *const Table) Stats {
            var out: Stats = .{ .live_rows = liveRows(table), .row_slots = table.row_used, .row_high = table.row_high, .versions = table.version_used, .next_rowid = table.next_rowid };
            for (table.versions[0..table.version_high]) |*version| {
                if (version.rowLink() == 0) continue;
                if (version.creationCsn() == 0 or version.pendingDeletion() != null) out.pending += 1;
            }
            return out;
        }
    };
}
