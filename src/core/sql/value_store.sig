//! Out-of-line values of one Database (Layer 0; B12 wave 7, value-heap
//! lane). Design: docs/SQL_VALUE_HEAP.md.
//!
//! The Database owns a value_heap.Heap. This file moves values into it
//! (row versions), out of it (results) and collects it (marking every row
//! version's values). Every function takes the Database as `db: anytype`
//! with fields `value_heap`, `tables` and `value_row`.
const types = @import("types.sig");
const storage = @import("storage.sig");
const exclusive = @import("exclusive.sig");
const heap_module = @import("value_heap.sig");
const compression_store = @import("compression_store.sig");
const Error = types.Error;

pub const Heap = heap_module.Heap;
pub const Stats = heap_module.Stats;

pub fn Store(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const Packing = compression_store.Store(config);
    return struct {
        /// Whether cells of `tag` keep their bytes in a Text payload (and
        /// so may be out of line).
        pub fn textTag(tag: V.CellTag) bool {
            switch (tag) {
                inline else => |known| return @FieldType(V.Cell, @tagName(known)) == V.Text,
            }
        }

        /// The effective per-value limit of a bound heap.
        pub fn maxValue(heap: *const Heap) usize {
            return @min(heap.max_value, config.max_value_bytes);
        }

        /// Marks every row version's out-of-line values, then sweeps.
        pub fn collect(db: anytype) void {
            exclusive.require();
            // Dead versions no snapshot sees go first: version reclamation
            // drives value reclamation.
            db.reclaimForValues();
            const heap: *Heap = &db.value_heap;
            for (db.tables[0..]) |*table| S.markValues(table, heap);
            db.markPendingValues();
            heap.sweep();
        }

        /// collect while a replayed record may hold a reservation: what is
        /// left of it is reserved again afterwards.
        pub fn collectReserved(db: anytype) void {
            const heap: *Heap = &db.value_heap;
            const left = heap.reserve_end - heap.reserve_at;
            collect(db);
            if (left != 0) _ = heap.reserve(left);
        }

        /// A heap copy of `bytes` (collecting once when it does not fit).
        /// No bound heap: TextCapacity (the inline-only behaviour); longer
        /// than the per-value limit: ProgramLimitExceeded (54000); no room:
        /// ValueHeapCapacity (53200).
        pub fn keep(db: anytype, bytes: []const u8) Error![]const u8 {
            const heap: *Heap = &db.value_heap;
            if (!heap.enabled()) return error.TextCapacity;
            if (bytes.len > maxValue(heap)) {
                if (db.session.report) |report| _ = report.begin(error.ProgramLimitExceeded).message("value of {d} bytes exceeds the maximum value size of {d} bytes", .{ bytes.len, maxValue(heap) });
                return error.ProgramLimitExceeded;
            }
            const out = heap.alloc(bytes.len) orelse blk: {
                collect(db);
                break :blk heap.alloc(bytes.len) orelse {
                    // PostgreSQL's out-of-memory report (53200).
                    if (db.session.report) |report| {
                        _ = report.begin(error.ValueHeapCapacity).message("out of memory", .{});
                        report.print(.detail, "Failed on request of size {d} in the value heap.", .{bytes.len});
                    }
                    return error.ValueHeapCapacity;
                };
            };
            @memcpy(out, bytes);
            return out;
        }

        /// The row a version stores: `cells` itself when every value is
        /// inline or already in the heap, else `db.value_row` with the other
        /// out-of-line values copied into the heap. Called right before the
        /// version is created, after every check that can fail. `table`
        /// stores the row: its columns with a compression method get their
        /// long values compressed on the way (compression_store.sig).
        pub fn ownedRow(db: anytype, table: *const S.Table, cells: *const [config.columns]V.Cell) Error!*const [config.columns]V.Cell {
            var first: ?usize = null;
            for (cells, 0..) |*cell, index| if (V.outOfLine(cell)) |bytes| {
                if (!db.value_heap.owns(bytes)) {
                    first = index;
                    break;
                }
            };
            const start = first orelse return cells;
            // A fresh epoch: earlier rows' blocks are referenced by their
            // versions already, and this row's blocks survive collections
            // until its version exists (nothing runs in between).
            db.value_heap.advance();
            db.value_row.cells = cells.*;
            if (Packing.packs(table)) try Packing.packRow(db, table, &db.value_row.cells);
            for (db.value_row.cells[start..]) |*cell| if (V.outOfLine(cell)) |bytes| {
                if (db.value_heap.owns(bytes)) continue;
                if (!V.storableOutOfLine(cell)) return error.TextCapacity;
                const kept = try keep(db, bytes);
                if (V.packedMark(cell)) |padding| db.value_heap.setPacked(kept, padding);
                cell.* = V.relocated(cell, kept);
            };
            return &db.value_row.cells;
        }

        /// One cell a version stores (ALTER rewrites, setVersionCell).
        pub fn ownedCell(db: anytype, cell: V.Cell) Error!V.Cell {
            const bytes = V.outOfLine(&cell) orelse return cell;
            if (db.value_heap.owns(bytes)) return cell;
            if (!V.storableOutOfLine(&cell)) return error.TextCapacity;
            db.value_heap.advance();
            return V.relocated(&cell, try keep(db, bytes));
        }

        /// Moves a definition's long texts into the heap (their owner is
        /// the table slot, which markValues visits): called when the
        /// definition is installed, with nothing advancing the epoch while
        /// the texts move.
        pub fn ownTexts(db: anytype, table: *S.Table) Error!void {
            const Own = struct {
                fn text(target: @TypeOf(db), long: *V.Text) Error!void {
                    const bytes = long.slice();
                    if (target.value_heap.owns(bytes)) return;
                    long.* = V.Text.fromValueBytes(try keep(target, bytes));
                }
            };
            db.value_heap.advance();
            try S.tableTexts(table, db, Own.text);
        }

        /// ownedCell for several cells kept together: all of them survive a
        /// collection until the next epoch.
        pub fn ownCells(db: anytype, cells: []V.Cell) Error!void {
            var advanced = false;
            for (cells) |*cell| {
                const bytes = V.outOfLine(cell) orelse continue;
                if (db.value_heap.owns(bytes)) continue;
                if (!V.storableOutOfLine(cell)) return error.TextCapacity;
                if (!advanced) db.value_heap.advance();
                advanced = true;
                cell.* = V.relocated(cell, try keep(db, bytes));
            }
        }

        /// Copies every out-of-line value of `result` that its value bytes
        /// do not already hold into them, so no result row keeps a heap,
        /// scratch or statement-text handle past the statement (a suspended
        /// portal reads it after later writes collect the heap).
        pub fn ownResult(result: anytype) Error!void {
            const columns = result.column_count;
            if (columns == 0 or result.row_count == 0) return;
            var any = false;
            for (result.column_types[0..columns]) |data_type| {
                if (textTag(V.cellTag(data_type))) any = true;
            }
            // Untyped or record outputs can still carry text cells.
            if (!any and !anyTextCell(result)) return;
            const values = &result.values;
            const base = @intFromPtr(values.bytes.ptr);
            for (0..result.row_count) |row_index| {
                for (result.rowMut(row_index)[0..columns]) |*cell| {
                    const bytes = V.outOfLine(cell) orelse continue;
                    const at = @intFromPtr(bytes.ptr);
                    if (values.bytes.len != 0 and at >= base and at - base + bytes.len <= values.used) continue;
                    cell.* = V.relocated(cell, try values.copy(bytes));
                }
            }
        }

        /// `cell`, a compressed value of `len` bytes in `bytes` (another
        /// heap's), kept in this heap as one.
        fn keptPacked(db: anytype, cell: *const V.Cell, bytes: []const u8, len: usize) Error!V.Cell {
            const kept = keep(db, bytes) catch |err| return if (err == error.ProgramLimitExceeded) err else error.WorkspaceCapacity;
            db.value_heap.setPacked(kept, bytes.len - len);
            return V.relocated(cell, kept);
        }

        fn anyTextCell(result: anytype) bool {
            const columns = result.column_count;
            for (0..result.row_count) |row_index| {
                for (result.row(row_index)[0..columns]) |*cell| if (V.outOfLine(cell) != null) return true;
            }
            return false;
        }

        /// Copies the out-of-line values of the `source` database's tables
        /// (copyFromInto) into `db`'s heap: the copies must not keep the
        /// source's handles. WorkspaceCapacity when they do not fit.
        pub fn rehome(db: anytype, source: anytype) Error!void {
            if (!source.value_heap.holdsValues()) return;
            const Move = struct {
                db: @TypeOf(db),
                source: @TypeOf(source),
                fn cell(self: @This(), value: *V.Cell) Error!void {
                    const bytes = V.outOfLine(value) orelse return;
                    if (!self.source.value_heap.contains(bytes.ptr)) return;
                    if (self.source.value_heap.packedValue(bytes)) |stored| {
                        value.* = try keptPacked(self.db, value, bytes, stored.len);
                        return;
                    }
                    const kept = keep(self.db, bytes) catch |err| return if (err == error.ProgramLimitExceeded) err else error.WorkspaceCapacity;
                    value.* = V.relocated(value, kept);
                }
                fn text(self: @This(), long: *V.Text) Error!void {
                    if (!self.source.value_heap.contains(long.slice().ptr)) return;
                    const kept = keep(self.db, long.slice()) catch |err| return if (err == error.ProgramLimitExceeded) err else error.WorkspaceCapacity;
                    long.* = V.Text.fromValueBytes(kept);
                }
            };
            for (db.tables[0..]) |*table| {
                if (!table.live) continue;
                try S.tableTexts(table, Move{ .db = db, .source = source }, Move.text);
                try S.moveKeptValues(table, Move{ .db = db, .source = source }, Move.cell);
                var index: usize = 0;
                while (index < table.version_high) : (index += 1) {
                    if (table.versions[index].rowLink() == 0) continue;
                    for (0..table.column_count) |column| {
                        var scratch: V.Cell = undefined;
                        const cell = S.borrowVersionCell(table, index, column, &scratch);
                        const bytes = V.outOfLine(cell) orelse continue;
                        if (!source.value_heap.contains(bytes.ptr)) continue;
                        if (source.value_heap.packedValue(bytes)) |stored| {
                            S.setVersionCell(table, index, column, try keptPacked(db, cell, bytes, stored.len));
                            continue;
                        }
                        const kept = keep(db, bytes) catch |err| return if (err == error.ProgramLimitExceeded) err else error.WorkspaceCapacity;
                        S.setVersionCell(table, index, column, V.relocated(cell, kept));
                    }
                }
            }
        }
    };
}
