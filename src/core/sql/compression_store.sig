//! Compressed column values of one Database (docs/SQL_COMPRESSION.md).
//!
//! A column takes part when its table's settings give it a compression
//! method (rel_settings.sig "c") and no key reads it; `Column.packs` says
//! so, and the binder looks at it to have such a column's values restored
//! where they are read (value.sig Io.unpacked). A value of such a column is
//! compressed when its row is stored, as PostgreSQL's
//! heap_toast_insert_or_update does it: only while the row is wider than
//! the table's toast_tuple_target, the widest value first, and only when it
//! gets at least a quarter smaller. The value heap's block says that its
//! value is a compressed one.
//!
//! Key columns keep their values as they are: an index entry, a key check
//! and a partition bound compare the stored cells, so a lookup never
//! restores anything.
//!
//! Every function takes the Database as `db: anytype`, as value_store.sig
//! does.
const std = @import("std");
const types = @import("types.sig");
const storage = @import("storage.sig");
const exclusive = @import("exclusive.sig");
const compression = @import("compression.sig");
const rel_settings = @import("rel_settings.sig");
const toast = @import("toast.sig");
const heap_module = @import("value_heap.sig");
const Error = types.Error;

/// The settings letter of COMPRESSION DEFAULT written out: the method is
/// default_toast_compression's when a value is stored.
pub const default_letter: u8 = 'd';

/// The attcompression setting of column number `attnum` in a table's
/// settings list: p, l, d (written DEFAULT) or 0 (never written).
pub fn setting(bytes: []const u8, attnum: usize) u8 {
    if (bytes.len == 0) return 0;
    const value = rel_settings.columnSetting(bytes, attnum, 'c') orelse return 0;
    return if (value.len == 1) value[0] else 0;
}

/// Whether a table's settings list gives any column a compression method.
fn anySetting(bytes: []const u8) bool {
    var items: rel_settings.Items = .{ .bytes = bytes };
    while (items.next()) |item| {
        if (item.len < 5 or item[0] != 3) continue;
        const colon = std.mem.indexOfScalar(u8, item, ':') orelse continue;
        if (colon + 2 < item.len and item[colon + 1] == 'c' and item[colon + 2] == '=') return true;
    }
    return false;
}

/// Whether `text`, an expression's source, names `name`; a word that only
/// looks like it counts too.
fn mentions(text: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > text.len) return false;
    var at: usize = 0;
    while (at + name.len <= text.len) : (at += 1) {
        if (types.keyword(text[at..][0..name.len], name)) return true;
    }
    return false;
}

pub fn Store(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    return struct {
        const Row = [config.columns]V.Cell;
        const ValueStore = @import("value_store.sig").Store(config);

        /// Whether a cell has room for the mark of a compressed value.
        const possible = config.text_bytes >= V.packed_mark_end;

        /// Types whose values may be compressed: the ones whose stored form
        /// is their text or their own bytes.
        pub fn packable(data_type: types.DataType) bool {
            return switch (V.cellTag(data_type)) {
                .text, .bpchar, .bytea, .jsonb, .xml => true,
                else => false,
            };
        }

        /// Whether some column of the table may hold compressed values.
        pub fn packs(table: *const S.Table) bool {
            for (table.columns[0..table.column_count]) |*column| if (column.not_null_state.packs) return true;
            return false;
        }

        /// Compresses values of `cells`, the row about to be stored in
        /// `table`, into the value heap. The caller opened a heap epoch.
        pub noinline fn packRow(db: anytype, table: *const S.Table, cells: *Row) Error!void {
            if (comptime !possible) return;
            const list = db.rel_options.find(table.oid);
            if (list.len == 0) return;
            const target = if (rel_settings.find(list, "toast_tuple_target")) |text|
                std.fmt.parseInt(usize, text, 10) catch toast.toast_tuple_threshold
            else
                toast.toast_tuple_threshold;
            const count = table.column_count;
            // PostgreSQL's tuple: header, line pointer, the columns.
            var width: usize = 28;
            for (cells[0..count]) |*cell| width += if (V.outOfLine(cell)) |bytes| bytes.len + 4 else @min(@sizeOf(V.Cell), 16);
            var tried: [config.columns]bool = @splat(false);
            while (width > target) {
                var widest: ?usize = null;
                var most: usize = 0;
                for (cells[0..count], table.columns[0..count], tried[0..count], 0..) |*cell, *column, done, at| {
                    if (done or !column.not_null_state.packs or !packable(column.data_type)) continue;
                    const bytes = V.outOfLine(cell) orelse continue;
                    // A row restored from a prepared transaction brings
                    // its compressed values along.
                    if (bytes.len <= most or db.value_heap.owns(bytes) or V.packedMark(cell) != null) continue;
                    widest = at;
                    most = bytes.len;
                }
                const at = widest orelse return;
                tried[at] = true;
                const letter = storageLetter(list, at + 1, table.columns[at].data_type);
                if (letter != 'x' and letter != 'm') continue;
                const method: compression.Method = switch (setting(list, at + 1)) {
                    0 => continue,
                    default_letter => db.defaultCompression(),
                    else => |chosen| compression.Method.fromLetter(chosen) orelse continue,
                };
                const kept = try packValue(db, method, &cells[at]) orelse continue;
                // A value still wider than the row may be leaves it anyway.
                width -= most - @min(kept, target);
            }
        }

        fn storageLetter(list: []const u8, attnum: usize, data_type: types.DataType) u8 {
            if (rel_settings.columnSetting(list, attnum, 's')) |text| if (text.len == 1) return text[0];
            return types.typeStorage(data_type);
        }

        /// Replaces `cell` with a compressed copy in the heap and returns
        /// its size; null leaves the cell as it is.
        fn packValue(db: anytype, method: compression.Method, cell: *V.Cell) Error!?usize {
            const heap: *heap_module.Heap = &db.value_heap;
            const raw = V.outOfLine(cell) orelse return null;
            // Refused where the value is kept, with PostgreSQL's message.
            if (raw.len > ValueStore.maxValue(heap)) return null;
            const most = compression.acceptable(raw.len);
            // The stored value stays out of line: a short one is filled up.
            const least = config.text_bytes + 1;
            if (most < least) return null;
            const block = heap.alloc(most) orelse blk: {
                ValueStore.collect(db);
                break :blk heap.alloc(most) orelse return null;
            };
            const len = compression.pack(method, raw, block) orelse {
                heap.discard(block);
                return null;
            };
            const size = @max(len, least);
            if (size - len > heap_module.max_padding) {
                heap.discard(block);
                return null;
            }
            @memset(block[len..size], 0);
            const kept = heap.shrink(block, size);
            heap.setPacked(kept, size - len);
            cell.* = V.relocated(cell, kept);
            return size;
        }

        // ---- which columns ----------------------------------------------

        /// Whether a key of the definition reads column `position` (named
        /// `name`): the values it holds must be the plain ones.
        fn keyed(constraints: []const S.Constraint, indexes: []const S.Index, partition: *const S.Partition, position: usize, name: []const u8) bool {
            for (constraints) |*constraint| {
                switch (constraint.kind) {
                    .primary, .unique, .foreign, .exclusion => {},
                    else => continue,
                }
                for (constraint.keyColumns()) |column| if (column == position) return true;
                var included: [S.key_capacity]S.ColumnNumber = undefined;
                for (constraint.includeColumns(&included)) |column| if (column == position) return true;
                if (constraint.kind == .exclusion and mentions(constraint.expression.slice(), name)) return true;
            }
            for (indexes) |*index| {
                // A gin, gist, brin or spgist index has no entries.
                if (index.catalogOnly() and !index.invalid()) continue;
                for (index.keyColumns()) |column| if (column == position) return true;
                for (index.includes[0..index.include_count]) |column| if (column == position) return true;
                if (mentions(index.expressions.slice(), name) or mentions(index.predicate.slice(), name)) return true;
            }
            return partitioned(partition, position, name);
        }

        fn partitioned(partition: *const S.Partition, position: ?usize, name: []const u8) bool {
            if (partition.strategy == .none) return false;
            for (partition.keyColumns()) |column| if (position != null and column == position.?) return true;
            return mentions(partition.expressions.slice(), name);
        }

        /// Whether a key of a partitioned ancestor (its partition key, a
        /// constraint or an index of it) reads the column `name` of a
        /// partition of `parent`.
        fn ancestorKeyed(db: anytype, parent: u32, name: []const u8) bool {
            var oid = parent;
            var depth: usize = 0;
            while (oid != 0 and depth < 64) : (depth += 1) {
                var next: u32 = 0;
                for (db.tables[0..]) |*table| {
                    if (table.oid != oid) continue;
                    for (table.columns[0..table.column_count], 0..) |*column, at| {
                        if (!types.same(column.name.slice(), name)) continue;
                        if (table.primary_column == at) return true;
                        if (keyed(table.constraints[0..table.constraint_count], table.indexes[0..table.index_count], &table.partition, at, name)) return true;
                    }
                    if (table.partition.bound != .none) next = table.parent;
                }
                oid = next;
            }
            return false;
        }

        /// Column.packs of `table` from its own settings and keys. A column
        /// that no longer takes part gets its plain values back first; one
        /// whose values do not fit the heap that way stays as it is.
        fn own(db: anytype, table: *S.Table) void {
            // A definition this transaction replaced: an abort brings it
            // back with the values it has.
            if (table.pending_drop) return;
            const list = db.rel_options.find(table.oid);
            var left: [config.columns]bool = @splat(false);
            var any = false;
            for (table.columns[0..table.column_count], 0..) |*column, at| {
                const name = column.name.slice();
                const takes = setting(list, at + 1) != 0 and packable(column.data_type) and table.primary_column != at and
                    !keyed(table.constraints[0..table.constraint_count], table.indexes[0..table.index_count], &table.partition, at, name) and
                    !(table.partition.bound != .none and ancestorKeyed(db, table.parent, name));
                if (takes) {
                    setPacks(table, at, true);
                } else if (column.not_null_state.packs) {
                    left[at] = true;
                    any = true;
                }
            }
            if (!any) return;
            if (table.version_high != 0) restoreColumns(db, table, &left) catch return;
            for (left[0..table.column_count], 0..) |plain, at| if (plain) setPacks(table, at, false);
        }

        /// Turns Column.packs of column `at`. The compact projection keeps
        /// no dictionary of such a column (storage.sig dictColumn); one it
        /// has, or had passed values by for, is not filled any further.
        fn setPacks(table: *S.Table, at: usize, value: bool) void {
            const column = &table.columns[at];
            if (column.not_null_state.packs == value) return;
            column.not_null_state.packs = value;
            if (comptime S.compact_enabled) {
                if (at < table.scan_codec.len) table.scan_codec[at].dict = .failed;
            }
        }

        /// Column.packs of a definition made from `source`'s, before its
        /// rows move over: `sources[i]` is the column that column i was.
        pub fn carry(columns: []V.Column, source: *const S.Table, sources: anytype) void {
            for (columns, sources[0..columns.len]) |*column, origin| {
                column.not_null_state.packs = origin < source.column_count and source.columns[origin].not_null_state.packs;
            }
        }

        /// refresh after a key was added to `table`: its columns have to
        /// hold plain values now.
        pub fn settleKeys(db: anytype, table: *S.Table) Error!void {
            if (comptime !possible) return;
            if (!packs(table)) return;
            refresh(db);
            for (table.columns[0..table.column_count], 0..) |*column, at| {
                if (column.not_null_state.packs and keyed(table.constraints[0..table.constraint_count], table.indexes[0..table.index_count], &table.partition, at, column.name.slice())) return error.ValueHeapCapacity;
            }
        }

        /// Clears Column.packs: a definition copied from another table's
        /// says nothing about this one's values.
        pub fn forget(table: *S.Table) void {
            for (table.columns[0..table.column_count]) |*column| column.not_null_state.packs = false;
        }

        /// Column.packs of every table, after a definition or a settings
        /// list changed: a table's own columns, and the columns a parent
        /// shows its children's values through. Without a compression
        /// setting anywhere it only looks through the settings lists.
        pub fn refresh(db: anytype) void {
            if (comptime !possible) return;
            for (&db.rel_options.oids, &db.rel_options.items) |oid, *item| {
                if (oid == 0 or !anySetting(item.slice())) continue;
                for (db.tables[0..]) |*table| if (table.oid == oid) {
                    own(db, table);
                    parents(db, table, null, 0);
                };
            }
            for (&db.rel_options.oids, &db.rel_options.items) |oid, *item| {
                if (oid == 0 or !anySetting(item.slice())) continue;
                for (db.tables[0..]) |*table| if (table.oid == oid) parents(db, table, table, 0);
            }
        }

        /// The ancestors of `table`: their own settings alone (`from`
        /// null), or with what `from`'s columns hold added.
        fn parents(db: anytype, table: *const S.Table, from: ?*const S.Table, depth: usize) void {
            if (depth == 64) return;
            var list: [1 + S.more_parent_capacity]u32 = undefined;
            for (S.parentsOf(table, &list)) |oid| for (db.tables[0..]) |*parent| {
                if (parent.oid != oid or oid == 0) continue;
                if (from) |child| {
                    for (child.columns[0..child.column_count]) |*column| {
                        if (!column.not_null_state.packs) continue;
                        for (parent.columns[0..parent.column_count], 0..) |*above, at| {
                            if (types.same(above.name.slice(), column.name.slice())) setPacks(parent, at, true);
                        }
                    }
                } else own(db, parent);
                parents(db, parent, from, depth + 1);
            };
        }

        // ---- restoring stored values --------------------------------------

        /// Before a definition that reads more columns as keys is installed
        /// over `table`'s rows: the compressed values of those columns are
        /// replaced by the plain ones. `sources[i]` is the column of
        /// `table` that column i of the new definition was.
        pub fn restoreKeys(db: anytype, table: *S.Table, columns: []const V.Column, sources: anytype, constraints: []const S.Constraint, extras: *const S.Extras) Error!void {
            if (comptime !possible) return;
            if (!packs(table)) return;
            var wanted: [config.columns]bool = @splat(false);
            var any = false;
            for (columns, sources[0..columns.len], 0..) |*column, origin, at| {
                if (origin >= table.column_count or !table.columns[origin].not_null_state.packs) continue;
                const name = column.name.slice();
                if (!column.primary_key and !keyed(constraints, extras.indexes[0..extras.index_count], &extras.partition, at, name) and
                    !(extras.partition.bound != .none and ancestorKeyed(db, extras.parent, name))) continue;
                wanted[origin] = true;
                any = true;
            }
            if (any) try restoreColumns(db, table, &wanted);
        }

        noinline fn restoreColumns(db: anytype, table: *S.Table, wanted: *const [config.columns]bool) Error!void {
            exclusive.require();
            const heap: *heap_module.Heap = &db.value_heap;
            for (table.column_order[0..table.column_count], wanted[0..table.column_count]) |*proof, take| {
                if (take) proof.state = .unordered;
            }
            // Groups counted under the compressed values name nothing now.
            if (comptime config.summary_groups != 0) for (table.rollups[0..table.column_count], wanted[0..table.column_count]) |*rollup, take| {
                if (take) rollup.valid = false;
            };
            for (0..table.version_high) |version| {
                if (table.versions[version].rowLink() == 0) continue;
                for (wanted[0..table.column_count], 0..) |take, column| {
                    if (!take) continue;
                    var scratch: V.Cell = undefined;
                    const cell = S.borrowVersionCell(table, version, column, &scratch);
                    const stored = heap.packedValue(V.outOfLine(cell) orelse continue) orelse continue;
                    const head = compression.header(stored) catch return corrupt(db);
                    // A collection keeps both: the version still refers to
                    // the old value, and the new one is this epoch's.
                    const out = heap.alloc(head.raw_len) orelse blk: {
                        ValueStore.collectReserved(db);
                        break :blk heap.alloc(head.raw_len) orelse return error.ValueHeapCapacity;
                    };
                    compression.unpack(stored, out) catch return corrupt(db);
                    S.setVersionCell(table, version, column, V.relocated(cell, out));
                }
            }
        }

        fn corrupt(db: anytype) Error {
            if (db.session.report) |report| _ = report.begin(error.InternalError).state("XX001").message("compressed data is corrupt", .{});
            return error.InternalError;
        }

        /// The cells of a stored row for a reader that takes them without
        /// evaluating an expression (a trigger's OLD and NEW): the
        /// compressed ones of `cells` restored in the statement's value
        /// memory.
        pub fn restoreRow(comptime Io: type, session: anytype, table: *const S.Table, cells: *Row) Error!void {
            if (comptime !possible) return;
            if (!packs(table)) return;
            for (cells[0..table.column_count]) |*cell| cell.* = try Io.unpacked(cell.*, session);
        }

        /// Whether `stored`, a table's cell, is the value `logged` that a
        /// prepared transaction's record gives: a compressed one byte for
        /// byte.
        pub fn sameStored(db: anytype, stored: *const V.Cell, logged: *const V.Cell) bool {
            if (@as(V.CellTag, stored.*) != @as(V.CellTag, logged.*)) return false;
            const bytes = V.outOfLine(stored) orelse return V.compare(stored, logged) == 0;
            const whole = db.value_heap.packedValue(bytes) != null;
            if (whole != (V.packedMark(logged) != null)) return false;
            if (!whole) return V.compare(stored, logged) == 0;
            return std.mem.eql(u8, bytes, V.outOfLine(logged) orelse return false);
        }

        /// `cells`, or a copy in `out` in which each compressed value says
        /// so itself (V.packedMark), for the change log's encoder.
        pub fn markedRow(db: anytype, table: *const S.Table, cells: []const V.Cell, out: *Row) []const V.Cell {
            if (comptime !possible) return cells;
            if (!packs(table)) return cells;
            const heap: *const heap_module.Heap = &db.value_heap;
            for (cells, out[0..cells.len]) |*cell, *copy| {
                copy.* = cell.*;
                const bytes = V.outOfLine(cell) orelse continue;
                const stored = heap.packedValue(bytes) orelse continue;
                V.markPacked(copy, bytes.len - stored.len);
            }
            return out[0..cells.len];
        }
    };
}
