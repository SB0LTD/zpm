//! Bounded logical image of committed base tables, schemas and sequences.
//! The caller freezes the source and owns an unpublished, fresh destination.
//! The caller verifies the enclosing snapshot seal before publication.
const std = @import("std");
const types = @import("types.sig");
const storage = @import("storage.sig");
const catalog = @import("catalog.sig");
const objects = @import("catalog_objects.sig");
const change_log = @import("change_log.sig");
const compression_store = @import("compression_store.sig");
const large = @import("large_object_pages.sig");
const routine_catalog = @import("routine_catalog.sig");
const row_types = @import("row_types.sig");

const single_magic = "RSBASE01";
const multi_magic = "RSBASE02";
const sequence_magic = "RSBASE03";
const defaults_magic = "RSBASE04";
// Version 5 inserts a schema count and checked definitions before tables.
const schemas_magic = "RSBASE05";
const pages_magic = "RSBASE06";
const large_defaults_magic = "RSBASE07";
const builtin_acl_magic = "RSBASE08";
const routine_defaults_magic = "RSBASE09";
const routine_objects_magic = "RSBASE10";
// Version 11 (full catalog image): after the header, self-describing parts
// in dependency order up to a final counters part. See Image.Full.
const full_magic = "RSBASE11";
/// RSBASE11 part tags outside the change-log op space.
const table_part: u8 = 0xf0;
const pages_part: u8 = 0xf1;
const header_size = 24;
const table_header_size = 8;
const part_size = 5;

fn appendPart(sink: anytype, kind: change_log.Op, record: []const u8) !void {
    var header: [part_size]u8 = undefined;
    header[0] = @intFromEnum(kind);
    std.mem.writeInt(u32, header[1..5], @intCast(record.len), .little);
    try sink.appendAll(&header);
    try sink.appendAll(record);
}

fn readExact(file: anytype, offset: u64, out: []u8, length: u64) !void {
    if (offset > length or out.len > length - offset) return error.InvalidSnapshotImage;
    var used: usize = 0;
    while (used < out.len) {
        const n = try file.readAt(offset + used, out[used..]);
        if (n == 0 or n > out.len - used) return error.InvalidSnapshotImage;
        used += n;
    }
}

fn readPart(file: anytype, offset: *u64, length: u64, scratch: []u8, kind: change_log.Op) ![]u8 {
    var part: [part_size]u8 = undefined;
    try readExact(file, offset.*, &part, length);
    offset.* += part.len;
    if (part[0] != @intFromEnum(kind)) return error.InvalidSnapshotImage;
    const count = std.mem.readInt(u32, part[1..5], .little);
    if (count > scratch.len) return error.SnapshotWorkspaceTooSmall;
    const record = scratch[0..count];
    try readExact(file, offset.*, record, length);
    offset.* += count;
    return record;
}

pub fn Image(comptime config: types.Config, comptime Database: type) type {
    const S = storage.Storage(config);
    const Packing = compression_store.Store(config);
    const O = objects.Objects(config);
    const C = change_log.ChangeLog(config);
    const RC = routine_catalog.Catalog(config);

    return struct {
        const CatalogImage = struct {
            counts: [catalog_kinds.len]u32 = @splat(0),
            routines: [3]u32 = @splat(0),
            pages: usize = 0,

            fn hasObjects(self: CatalogImage) bool {
                for (self.counts) |count| if (count != 0) return true;
                return self.hasRoutines();
            }

            fn hasRoutines(self: CatalogImage) bool {
                for (self.routines) |count| if (count != 0) return true;
                return false;
            }

            fn hasLargeDefaults(self: CatalogImage) bool {
                return self.counts[4] != 0;
            }

            fn hasBuiltinAcls(self: CatalogImage) bool {
                return self.counts[5] != 0;
            }

            fn hasRoutineDefaults(self: CatalogImage) bool {
                return self.counts[6] != 0;
            }
        };

        /// What a pinned image reads as sampled under the caller's writer
        /// exclusion (pin): its snapshot, the catalog epoch, each table's
        /// next rowid and each sequence's logged state. Rows are read at
        /// the snapshot itself; the rest of the catalog changes only by
        /// structural transactions, which end the image (SnapshotInterrupted).
        pub const Frozen = struct {
            csn: u64 = 0,
            epoch: u64 = 0,
            next_rowids: [config.tables]u64 = undefined,
            /// Row slots in use at the pin: a slot above can hold no row
            /// the image reads (moves keep slot positions), so the scan
            /// does not follow rows appended meanwhile.
            row_high: [config.tables]usize = undefined,
            sequences: [config.sequences]SequenceState = undefined,
        };
        pub const SequenceState = struct { value: i64 = 0, called: bool = false };

        /// Called between rows of a pinned image with the caller's writer
        /// exclusion held. `run` may release it (writers commit meanwhile)
        /// and take it again; it returns whether it did, and the image then
        /// checks that its catalog is unchanged.
        pub const Pause = struct {
            context: ?*anyopaque,
            run: *const fn (?*anyopaque) bool,
        };

        /// The database read at one snapshot: the live one (`write`, no
        /// transaction open) or a pinned one (`writePinned`).
        const View = struct {
            db: *const Database,
            csn: u64,
            frozen: ?*const Frozen = null,
            pause: ?Pause = null,

            fn snap(self: *const View) storage.Snapshot {
                return .{ .csn = self.csn };
            }

            /// A point between rows where a pinned image may let writers in.
            fn step(self: *const View) !void {
                const pause = self.pause orelse return;
                if (pause.run(pause.context)) try revalidate(self.db, self.frozen.?);
            }

            fn sequence(self: *const View, index: usize, seq: anytype) SequenceState {
                if (self.frozen) |frozen| return frozen.sequences[index];
                return .{ .value = seq.logged_value, .called = seq.logged_called };
            }

            fn nextRowids(self: *const View) ?*const [config.tables]u64 {
                return if (self.frozen) |frozen| &frozen.next_rowids else null;
            }

            /// The row slots to scan: those in use at the pin.
            fn rowHigh(self: *const View, table: *const S.Table) usize {
                const frozen = self.frozen orelse return table.row_high;
                const slot = (@intFromPtr(table) - @intFromPtr(&self.db.tables[0])) / @sizeOf(S.Table);
                return frozen.row_high[slot];
            }
        };

        /// Pin the committed state for a checkpoint image written later
        /// while writers continue (writePinned). Under the caller's writer
        /// exclusion, with no transaction open, as `write` requires. The
        /// snapshot becomes a reclamation point (Database.checkpoint_pin):
        /// every version it sees stays owned until unpin. Bounded work:
        /// tables and sequences, never rows.
        pub fn pin(db: *Database, frozen: *Frozen) !void {
            if (db.checkpoint_pin != null or db.csn == 0) return error.SnapshotUnsupportedState;
            for (&db.txs) |*tx| if (tx.active) return error.SnapshotUnsupportedState;
            frozen.csn = db.csn;
            frozen.epoch = db.catalog_epoch;
            for (db.tables[0..], 0..) |*table, slot| {
                frozen.next_rowids[slot] = table.next_rowid;
                frozen.row_high[slot] = table.row_high;
            }
            for (&db.seqs, 0..) |*seq, index| frozen.sequences[index] = .{ .value = seq.logged_value, .called = seq.logged_called };
            db.checkpoint_pin = db.csn;
        }

        /// Release a pin (writer exclusion held): its versions become
        /// reclaimable once no other snapshot sees them.
        pub fn unpin(db: *Database) void {
            db.checkpoint_pin = null;
        }

        /// Whether the pinned image can go on: the same pin, no structural
        /// transaction ended since it and none open now.
        fn revalidate(db: *const Database, frozen: *const Frozen) !void {
            if (db.checkpoint_pin != frozen.csn or db.catalog_epoch != frozen.epoch or db.structuralActive())
                return error.SnapshotInterrupted;
        }

        const catalog_kinds = [_]objects.Kind{ .role, .large_object, .large_object_acl, .comment, .large_object_default_acl, .builtin_routine_acl, .routine_default_acl };
        const routine_classes = .{
            .{ .field = "routines", .op = change_log.Op.create_routine },
            .{ .field = "triggers", .op = change_log.Op.create_trigger },
            .{ .field = "rules", .op = change_log.Op.create_rule },
        };

        fn writeRoutineObjects(v: *const View, sink: anytype, scratch: []u8) !void {
            const db = v.db;
            const snap = v.snap();
            // Roles, schemas and tables precede all routines. Functions
            // precede triggers so every dependency can be validated normally.
            inline for (routine_classes) |class| {
                for (&@field(db.objects, class.field), 0..) |*item, index| {
                    if (!item.live or !item.stamp.visible(snap)) continue;
                    // Triggers and rules of temporary tables are never durable.
                    if (db.temporaryRoutineObject(routineClass(class.op), index)) continue;
                    var bytes: [RC.payload_bytes]u8 = undefined;
                    var payload: RC.Payload = .{ .buffer = &bytes };
                    switch (class.op) {
                        .create_routine => try RC.encodeRoutine(&payload, item),
                        .create_trigger => try RC.encodeTrigger(&payload, item),
                        .create_rule => try RC.encodeRule(&payload, item),
                        else => unreachable,
                    }
                    var writer = try change_log.Writer.init(scratch, 0);
                    try C.encodeObject(&writer, class.op, bytes[0..payload.used]);
                    try appendPart(sink, class.op, scratch[0..try writer.finish()]);
                }
            }
        }

        fn writeCatalog(v: *const View, sink: anytype, scratch: []u8, kind: objects.Kind) !void {
            const db = v.db;
            const snap = v.snap();
            const passes: usize = if (objects.defaultAcl(kind)) 2 else 1;
            for (0..passes) |pass| {
                for (&db.catalog_objects.items) |*object| {
                    if (object.kind != kind or !O.visible(object, snap) or db.temporaryObject(object)) continue;
                    if (passes == 2 and (object.oid == 0) != (pass == 1)) continue;
                    var writer = try change_log.Writer.init(scratch, 0);
                    try writer.op(.object_create);
                    try O.encodeCreate(&writer, object);
                    try appendPart(sink, .object_create, scratch[0..try writer.finish()]);
                }
            }
        }

        fn restoreCatalog(db: *Database, file: anytype, size: u64, offset: *u64, scratch: []u8, replay: *C.Scratch, csn: u64, kind: objects.Kind, count: u32) !void {
            for (0..count) |_| {
                const frame = try readPart(file, offset, size, scratch, .object_create);
                try C.applyBaseImageRecord(db, frame, replay, .{ .csn = csn, .op = .object_create, .catalog_kind = kind });
            }
        }

        fn writePages(v: *const View, sink: anytype) !void {
            const pages = if (v.db.large_pages) |*value| value else return;
            const snap = v.snap();
            var cursor: large.Pages.Cursor = .{};
            while (cursor.next(pages, snap)) |entry| {
                const data = pages.versionBytes(entry.version);
                var header: [10]u8 = undefined;
                std.mem.writeInt(u32, header[0..4], entry.key.oid, .little);
                std.mem.writeInt(u32, header[4..8], entry.key.page, .little);
                std.mem.writeInt(u16, header[8..10], @intCast(data.len), .little);
                try sink.appendAll(&header);
                try sink.appendAll(data);
            }
        }

        fn restorePages(db: *Database, file: anytype, file_len: u64, offset: *u64, scratch: []u8, csn: u64, count: u32) !void {
            if (count == 0) return;
            const pages = if (db.large_pages) |*value| value else return error.SnapshotUnsupportedState;
            if (count > pages.capacity() or pages.committed_count != 0) return error.InvalidSnapshotImage;
            const snap: storage.Snapshot = .{ .csn = csn };
            var previous: u32 = 0;
            var object_length: u64 = 0;
            for (0..count) |_| {
                var header: [10]u8 = undefined;
                try readExact(file, offset.*, &header, file_len);
                offset.* += header.len;
                const key: large.Key = .{
                    .oid = std.mem.readInt(u32, header[0..4], .little),
                    .page = std.mem.readInt(u32, header[4..8], .little),
                };
                const size = std.mem.readInt(u16, header[8..10], .little);
                if (key.oid == 0 or key.page > large.end_page or size > large.page_bytes or
                    (key.page == large.end_page and size != 0)) return error.InvalidSnapshotImage;
                if (key.oid != previous) {
                    const object: O.Object = .{ .kind = .large_object, .target = key.oid };
                    const index = db.catalog_objects.findKey(&object, snap) orelse return error.InvalidSnapshotImage;
                    object_length = db.catalog_objects.items[index].largeObjectLength();
                    previous = key.oid;
                }
                if (@as(u64, key.page) * large.page_bytes + size > object_length or pages.page(key, snap) != null)
                    return error.InvalidSnapshotImage;
                if (size > scratch.len) return error.SnapshotWorkspaceTooSmall;
                try readExact(file, offset.*, scratch[0..size], file_len);
                offset.* += size;
                pages.replay(key, scratch[0..size], csn);
            }
        }

        fn checkCatalog(v: *const View) !CatalogImage {
            const db = v.db;
            if (v.frozen == null) for (&db.txs) |*tx| if (tx.active) return error.SnapshotUnsupportedState;
            const snap = v.snap();
            var image: CatalogImage = .{ .pages = if (db.large_pages) |*pages| pages.committed_count else 0 };
            for (&db.catalog_objects.items) |*object| {
                if (!O.visible(object, snap) or db.temporaryObject(object)) continue;
                if (object.kind == .comment and object.grantee != objects.class_large_object)
                    return error.SnapshotUnsupportedState;
                const position = std.mem.indexOfScalar(objects.Kind, &catalog_kinds, object.kind) orelse return error.SnapshotUnsupportedState;
                image.counts[position] += 1;
            }
            inline for (routine_classes, 0..) |class, index| {
                for (&@field(db.objects, class.field), 0..) |*item, slot|
                    if (item.live and item.stamp.visible(snap) and !db.temporaryRoutineObject(routineClass(class.op), slot)) { image.routines[index] += 1; };
            }
            // RSBASE10 has no layout for user casts (B11 wave 5).
            for (db.objects.casts[0..db.objects.casts_end]) |*item| {
                if (item.live and item.stamp.visible(snap)) return error.SnapshotUnsupportedState;
            }
            // Nor for routines naming composite types.
            for (db.objects.routines[0..db.objects.routines_end]) |*item| {
                if (!item.live or !item.stamp.visible(snap)) continue;
                if (RC.userTypeOid(item.return_oid)) return error.SnapshotUnsupportedState;
                for (item.arg_oids[0..item.arg_count]) |oid| if (RC.userTypeOid(oid)) return error.SnapshotUnsupportedState;
                for (item.out_oids[0..item.out_count]) |oid| if (RC.userTypeOid(oid)) return error.SnapshotUnsupportedState;
            }
            // RSBASE10 has no layout for parameter modes, defaults, set
            // results, SECURITY DEFINER or SET clauses (B11 wave 4).
            for (db.objects.routines[0..db.objects.routines_end]) |*item| {
                if (item.live and item.stamp.visible(snap) and item.extended()) return error.SnapshotUnsupportedState;
            }
            // Nor for transition tables, constraint triggers or rule actions
            // (ops 120 and 85): RSBASE11 carries them.
            for (db.objects.triggers[0..db.objects.triggers_end]) |*item| {
                if (item.live and item.stamp.visible(snap) and item.extended()) return error.SnapshotUnsupportedState;
            }
            for (db.objects.rules[0..db.objects.rules_end]) |*item| {
                if (item.live and item.stamp.visible(snap) and item.action.len != 0) return error.SnapshotUnsupportedState;
            }
            if (image.hasObjects() and image.counts[1] == 0 and !image.hasLargeDefaults() and !image.hasBuiltinAcls() and !image.hasRoutineDefaults() and !image.hasRoutines()) return error.SnapshotUnsupportedState;
            return image;
        }

        const Selected = struct { count: usize, first_bank: usize, with_defaults: bool };

        fn exportTables(v: *const View) !Selected {
            const db = v.db;
            if (v.csn == 0) return error.SnapshotUnsupportedState;
            var count: usize = 0;
            var first_bank: usize = 0;
            var with_defaults = false;
            for (db.tables[0..], 0..) |*table, bank| {
                // Temporary tables are never durable (B11 wave 5).
                if (!durableTable(db, table)) continue;
                if (!C.supportsBaseImage(table) or !liveNamespace(db, table.namespace)) return error.SnapshotUnsupportedState;
                // Settings (fillfactor, COMPRESSION, ...) are a second op of
                // the definition, which only the full image has.
                if (db.rel_options.find(table.oid).len != 0) return error.SnapshotUnsupportedState;
                for (table.columns[0..table.column_count]) |*column| {
                    with_defaults = with_defaults or column.default_kind != .none;
                }
                // Earlier committed banks are installed first. An earlier
                // vacant compatible bank would change first-fit placement
                // on restore and could change where WAL suffix DDL lands.
                // Banked slots (external_banks) are alike: the image numbers
                // its tables in order and restore packs them.
                if (comptime !S.dynamic_banks) for (db.tables[0..bank]) |*earlier| {
                    if (!durableTable(db, earlier) and S.createBankFits(earlier, table.columns[0..table.column_count], 0))
                        return error.SnapshotUnsupportedState;
                };
                if (count == 0) first_bank = bank;
                count += 1;
            }
            return .{ .count = count, .first_bank = first_bank, .with_defaults = with_defaults };
        }

        /// A committed table of a permanent schema.
        fn durableTable(db: *const Database, table: *const S.Table) bool {
            return S.committedTable(table) and !db.temporaryNamespace(table.namespace);
        }

        fn routineClass(op: change_log.Op) routine_catalog.Class {
            return switch (op) {
                .create_routine => .routine,
                .create_trigger => .trigger,
                else => .rule,
            };
        }

        fn liveNamespace(db: *const Database, oid: u32) bool {
            if (oid == catalog.public_namespace) return true;
            for (&db.schemas) |*schema| {
                if (schema.live and schema.dead_csn == 0 and schema.oid == oid) return true;
            }
            return false;
        }

        fn ownerBank(db: *const Database, oid: u32) ?usize {
            for (db.tables[0..], 0..) |*table, bank| {
                if (S.committedTable(table) and table.oid == oid) return bank;
            }
            return null;
        }

        /// The identity generator is part of the column definition. An
        /// ordinary owned sequence may coexist with other automatic links.
        fn validSequenceOwnership(db: *const Database) bool {
            const Bits = std.StaticBitSet(config.columns);
            var linked: [config.tables]Bits = @splat(.empty);
            for (&db.seqs) |*seq| {
                if (!seq.live or seq.dead_csn != 0 or db.temporaryNamespace(seq.namespace)) continue;
                if (seq.owner == 0) {
                    if (seq.owner_column != 0) return false;
                    continue;
                }
                const bank = ownerBank(db, seq.owner) orelse return false;
                const owner = &db.tables[bank];
                if (seq.namespace != owner.namespace or seq.owner_column >= owner.column_count) return false;
                const column = &owner.columns[seq.owner_column];
                if (column.default_kind == .identity_always or column.default_kind == .identity_by_default) {
                    if (linked[bank].isSet(seq.owner_column)) return false;
                    linked[bank].set(seq.owner_column);
                }
            }
            for (db.tables[0..], &linked) |*table, *set| {
                if (!durableTable(db, table)) continue;
                for (table.columns[0..table.column_count], 0..) |*column, index| {
                    if ((column.default_kind == .identity_always or column.default_kind == .identity_by_default) and
                        !set.isSet(index)) return false;
                }
            }
            return true;
        }

        const LegacyPlan = struct {
            catalog_image: CatalogImage,
            selected: Selected,
            schema_count: u32,
            sequence_count: usize,
            with_defaults: bool,
        };

        /// Whether RSBASE01-10 can hold the database (else RSBASE11).
        fn legacyPlan(v: *const View) !LegacyPlan {
            const db = v.db;
            const catalog_image = try checkCatalog(v);
            const with_pages = catalog_image.hasObjects();
            const selected = try exportTables(v);
            var schema_count: u32 = 0;
            for (&db.schemas) |*schema| {
                if (!schema.live or schema.dead_csn != 0) continue;
                if (schema.pending_create or schema.pending_drop or schema.pending_rename or schema.owner != objects.bootstrap_role)
                    return error.SnapshotUnsupportedState;
                schema_count += 1;
            }
            var sequence_count: usize = 0;
            var with_defaults = selected.with_defaults;
            for (&db.seqs) |*seq| {
                if (!seq.live or seq.dead_csn != 0 or db.temporaryNamespace(seq.namespace)) continue;
                if (seq.pending_create or seq.pending_drop or !liveNamespace(db, seq.namespace))
                    return error.SnapshotUnsupportedState;
                with_defaults = with_defaults or seq.owner != 0;
                sequence_count += 1;
            }
            if (with_defaults and !validSequenceOwnership(db)) return error.SnapshotUnsupportedState;
            if (selected.count == 0 and sequence_count == 0 and schema_count == 0 and !with_pages) return error.SnapshotUnsupportedState;
            return .{ .catalog_image = catalog_image, .selected = selected, .schema_count = schema_count, .sequence_count = sequence_count, .with_defaults = with_defaults };
        }

        /// Write schema definitions, batches of committed rows and exact
        /// allocation counters. Scratch need only hold one schema or row.
        /// Databases the RSBASE01-10 layouts hold keep them byte for byte;
        /// any other catalog writes RSBASE11 (full catalog image).
        pub fn write(db: *const Database, sink: anytype, scratch: []u8) !void {
            const view: View = .{ .db = db, .csn = db.csn };
            return writeView(&view, sink, scratch);
        }

        /// `write` at a pinned snapshot (pin), while writers may change the
        /// database between rows: whenever `pause` let them in, the image
        /// checks its catalog and ends with SnapshotInterrupted after any
        /// structural transaction. Rows are read at the pinned snapshot,
        /// table rowid counters and sequences as pinned, so the bytes equal
        /// those `write` produced at pin time. Without `pause` the caller
        /// keeps writers out throughout.
        pub fn writePinned(db: *const Database, frozen: *const Frozen, sink: anytype, scratch: []u8, pause: ?Pause) !void {
            try revalidate(db, frozen);
            const view: View = .{ .db = db, .csn = frozen.csn, .frozen = frozen, .pause = pause };
            return writeView(&view, sink, scratch);
        }

        fn writeView(v: *const View, sink: anytype, scratch: []u8) !void {
            const db = v.db;
            if (scratch.len > 0xffffffff or config.tx_writes == 0) return error.SnapshotWorkspaceTooSmall;
            if (v.frozen == null) for (&db.txs) |*tx| if (tx.active) return error.SnapshotUnsupportedState;
            const plan = legacyPlan(v) catch |err| {
                if (err != error.SnapshotUnsupportedState) return err;
                return Full.write(v, sink, scratch);
            };
            const catalog_image = plan.catalog_image;
            const with_pages = catalog_image.hasObjects();
            const selected = plan.selected;
            const schema_count = plan.schema_count;
            const sequence_count = plan.sequence_count;
            const with_defaults = plan.with_defaults;
            if (sequence_count != 0 and config.tx_writes < 2) return error.SnapshotWorkspaceTooSmall;
            var header: [header_size]u8 = undefined;
            std.mem.writeInt(u64, header[8..16], v.csn, .little);
            if (!with_pages and selected.count == 1 and sequence_count == 0 and schema_count == 0 and !with_defaults) {
                @memcpy(header[0..8], single_magic);
                const table = &db.tables[selected.first_bank];
                const rows = try rowsAt(v, table);
                writeTableHeader(header[16..24], if (comptime S.dynamic_banks) 0 else selected.first_bank, rows);
                try sink.appendAll(&header);
                try writeTableWith(v, table, rows, sink, scratch, {});
            } else {
                @memcpy(header[0..8], if (catalog_image.hasRoutines()) routine_objects_magic else if (catalog_image.hasRoutineDefaults()) routine_defaults_magic else if (catalog_image.hasBuiltinAcls()) builtin_acl_magic else if (catalog_image.hasLargeDefaults()) large_defaults_magic else if (with_pages) pages_magic else if (schema_count != 0) schemas_magic else if (with_defaults) defaults_magic else if (sequence_count == 0) multi_magic else sequence_magic);
                std.mem.writeInt(u32, header[16..20], @intCast(selected.count), .little);
                std.mem.writeInt(u32, header[20..24], @intCast(sequence_count), .little);
                try sink.appendAll(&header);
                if (with_pages) {
                    var counts: [44]u8 = undefined;
                    const groups: usize = if (catalog_image.hasRoutines() or catalog_image.hasRoutineDefaults()) 7 else if (catalog_image.hasBuiltinAcls()) 6 else if (catalog_image.hasLargeDefaults()) 5 else 4;
                    for (catalog_image.counts[0..groups], 0..) |count, index| std.mem.writeInt(u32, counts[index * 4 ..][0..4], count, .little);
                    std.mem.writeInt(u32, counts[groups * 4 ..][0..4], @intCast(catalog_image.pages), .little);
                    if (catalog_image.hasRoutines()) for (catalog_image.routines, 0..) |count, index| {
                        std.mem.writeInt(u32, counts[(groups + 1 + index) * 4 ..][0..4], count, .little);
                    };
                    const count_len = (groups + 1 + @as(usize, if (catalog_image.hasRoutines()) 3 else 0)) * 4;
                    try sink.appendAll(counts[0..count_len]);
                    try writeCatalog(v, sink, scratch, .role);
                }
                if (with_pages or schema_count != 0) {
                    var count: [4]u8 = undefined;
                    std.mem.writeInt(u32, &count, schema_count, .little);
                    try sink.appendAll(&count);
                    for (&db.schemas) |*schema| {
                        if (!schema.live or schema.dead_csn != 0) continue;
                        var definition = try change_log.Writer.init(scratch, 0);
                        try C.encodeCreateSchema(&definition, schema);
                        try appendPart(sink, .create_schema, scratch[0..try definition.finish()]);
                    }
                }
                var ordinal: usize = 0;
                for (db.tables[0..], 0..) |*table, bank| {
                    if (!durableTable(db, table)) continue;
                    var table_header: [table_header_size]u8 = undefined;
                    const rows = try rowsAt(v, table);
                    writeTableHeader(&table_header, if (comptime S.dynamic_banks) ordinal else bank, rows);
                    ordinal += 1;
                    try sink.appendAll(&table_header);
                    try writeTableWith(v, table, rows, sink, scratch, {});
                }
            }
            if (sequence_count != 0) for (&db.seqs, 0..) |*seq, index| {
                if (!seq.live or seq.dead_csn != 0 or db.temporaryNamespace(seq.namespace)) continue;
                const state_at = v.sequence(index, seq);
                var state = try change_log.Writer.init(scratch, 0);
                var automatic = false;
                if (seq.namespace != catalog.public_namespace and seq.owner != 0) {
                    const owner = &db.tables[ownerBank(db, seq.owner).?];
                    const kind = owner.columns[seq.owner_column].default_kind;
                    automatic = kind != .identity_always and kind != .identity_by_default;
                }
                try C.encodeCreateSequence(&state, seq, automatic);
                // Preserve the WAL's reservation boundary, including numbers
                // reserved in live session caches that restart discards.
                try C.encodeSequenceValue(&state, seq.oid, state_at.value, state_at.called);
                try appendPart(sink, .create_sequence, scratch[0..try state.finish()]);
            };
            if (with_pages) {
                for (catalog_kinds[1..]) |kind| try writeCatalog(v, sink, scratch, kind);
                try writePages(v, sink);
                if (catalog_image.hasRoutines()) try writeRoutineObjects(v, sink, scratch);
            }
            var counters = try change_log.Writer.init(scratch, 0);
            const temporary = db.temporaryTables();
            try C.encodeDurableCountersAt(&counters, change_log.first_oid + db.oid_counter, db.next_constraint_oid, db.next_default_oid, db.tables[0..], &temporary, v.nextRowids());
            try appendPart(sink, .catalog_counters, scratch[0..try counters.finish()]);
        }

        /// RSBASE11, the full catalog image: every committed class WAL replay
        /// restores, in dependency order. After the 24-byte header (magic,
        /// CSN, u32 tables, u32 sequences) come parts of (tag u8, u32
        /// length, bytes), each validated exactly as WAL replay validates
        /// the same op, so every reference is restored before its part:
        ///   object_create   roles, memberships, role settings
        ///   create_schema   schemas (owned and private ones too)
        ///   object_create   schema owners and grants, FDWs, servers,
        ///                   publications, extensions, database and
        ///                   default privileges
        ///   object_create   collations, enums, domains and their
        ///                   constraints, composite types, type grants
        ///   0xf0 (8 bytes: slot, rows), create_table, insert batches: each
        ///                   table, view, materialized view, partition and
        ///                   foreign table with its indexes, constraints and
        ///                   generated columns; referenced tables first.
        ///                   A type naming a table's row type (and the types
        ///                   and tables naming it) follows that table, so
        ///                   type parts may come between table parts.
        ///   alter_table     tables in a foreign-key cycle: each foreign key
        ///                   to a table later in the image is left out of
        ///                   its create_table and added here, after every
        ///                   table and its rows, as op 12 exactly as ALTER
        ///                   TABLE ... ADD CONSTRAINT logs it (images
        ///                   without a cycle have no such part)
        ///   create_sequence sequences and their logged values
        ///   routine ops     functions, casts, triggers, rules
        ///   object_create   every remaining kind, comments last
        ///   0xf1 (length = page count) raw large-object pages
        ///   catalog_counters, last
        /// Fixed table slots restore first-fit, so there a table may name
        /// only tables of earlier slots (save foreign keys, which wait for
        /// the alter_table parts); banked slots (external_banks) are
        /// numbered in dependency order and restore packs them.
        const Full = struct {
            const ObjectBits = std.StaticBitSet(O.capacity);
            const TableBits = std.StaticBitSet(config.tables);
            const NullSink = struct {
                pub fn appendAll(_: NullSink, _: []const u8) !void {}
            };
            const Counts = struct { tables: u32 = 0, sequences: u32 = 0 };

            const role_kinds = [_]objects.Kind{ .role, .member, .role_settings, .database, .peer_database_acl, .shared_version };
            const early_kinds = [_]objects.Kind{ .schema_owner, .schema_acl_state, .schema_acl, .fdw, .server, .publication, .publication_schema, .extension, .database_acl, .builtin_routine_acl, .default_acl, .routine_default_acl, .large_object_default_acl };
            const type_kinds = [_]objects.Kind{ .collation, .enum_type, .domain, .domain_constraint, .composite_type, .type_acl };
            const late_kinds = [_]objects.Kind{ .relation, .acl, .column_acl, .policy, .statistics, .publication_table, .sequence_acl, .large_object, .large_object_acl };

            fn listed(kind: objects.Kind) bool {
                inline for (.{ &role_kinds, &early_kinds, &type_kinds, &late_kinds }) |list| {
                    if (std.mem.indexOfScalar(objects.Kind, list, kind) != null) return true;
                }
                return kind == .comment;
            }

            fn durable(v: *const View, object: *const O.Object) bool {
                return O.visible(object, v.snap()) and !v.db.temporaryObject(object);
            }

            fn write(v: *const View, sink: anytype, scratch: []u8) !void {
                // A dry pass refuses before the sink sees a byte.
                var emitted: ObjectBits = .empty;
                const counts = try emit(v, NullSink{}, scratch, &emitted, true, .{});
                emitted = .empty;
                _ = try emit(v, sink, scratch, &emitted, false, counts);
            }

            fn emit(v: *const View, sink: anytype, scratch: []u8, emitted: *ObjectBits, comptime dry: bool, totals: Counts) !Counts {
                const db = v.db;
                if (v.csn == 0) return error.SnapshotUnsupportedState;
                if (!dry) {
                    var header: [header_size]u8 = undefined;
                    @memcpy(header[0..8], full_magic);
                    std.mem.writeInt(u64, header[8..16], v.csn, .little);
                    std.mem.writeInt(u32, header[16..20], totals.tables, .little);
                    std.mem.writeInt(u32, header[20..24], totals.sequences, .little);
                    try sink.appendAll(&header);
                }
                for (role_kinds) |kind| try objectsOf(v, sink, scratch, emitted, kind, dry);
                for (&db.schemas) |*schema| {
                    if (!schema.live or schema.dead_csn != 0) continue;
                    if (schema.pending_create or schema.pending_drop) return error.SnapshotUnsupportedState;
                    if (dry) continue;
                    var definition = try change_log.Writer.init(scratch, 0);
                    try C.encodeCreateSchema(&definition, schema);
                    try appendPart(sink, .create_schema, scratch[0..try definition.finish()]);
                }
                for (early_kinds) |kind| try objectsOf(v, sink, scratch, emitted, kind, dry);
                // Tables holding a foreign key deferred out of a cycle.
                var deferred: TableBits = .empty;
                var counts: Counts = .{ .tables = try tablesOf(v, sink, scratch, emitted, &deferred, dry) };
                // Their whole definitions, once every table has its rows.
                if (!dry) for (db.tables[0..], 0..) |*table, bank| {
                    if (!deferred.isSet(bank)) continue;
                    var writer = try change_log.Writer.init(scratch, 0);
                    try C.encodeConstraintsAdded(&writer, table, db.rel_options.find(table.oid));
                    try appendPart(sink, .alter_table, scratch[0..try writer.finish()]);
                };
                for (&db.seqs, 0..) |*seq, index| {
                    if (!seq.live or seq.dead_csn != 0 or db.temporaryNamespace(seq.namespace)) continue;
                    if (seq.pending_create or seq.pending_drop or !liveNamespace(db, seq.namespace))
                        return error.SnapshotUnsupportedState;
                    counts.sequences += 1;
                    if (dry) continue;
                    const state_at = v.sequence(index, seq);
                    var state = try change_log.Writer.init(scratch, 0);
                    var automatic = false;
                    if (seq.namespace != catalog.public_namespace and seq.owner != 0) {
                        const owner = &db.tables[ownerBank(db, seq.owner).?];
                        const kind = owner.columns[seq.owner_column].default_kind;
                        automatic = kind != .identity_always and kind != .identity_by_default;
                    }
                    try C.encodeCreateSequence(&state, seq, automatic);
                    try C.encodeSequenceValue(&state, seq.oid, state_at.value, state_at.called);
                    try appendPart(sink, .create_sequence, scratch[0..try state.finish()]);
                }
                if (counts.sequences != 0 and config.tx_writes < 2) return error.SnapshotWorkspaceTooSmall;
                if (!validSequenceOwnership(db)) return error.SnapshotUnsupportedState;
                try routinesOf(v, sink, scratch, dry);
                for (late_kinds) |kind| try objectsOf(v, sink, scratch, emitted, kind, dry);
                // Kinds of later lanes follow every class they may name.
                for (&db.catalog_objects.items, 0..) |*object, index| {
                    if (listed(object.kind) or emitted.isSet(index) or !durable(v, object)) continue;
                    try one(db, sink, scratch, emitted, index, dry);
                }
                try objectsOf(v, sink, scratch, emitted, .comment, dry);
                for (&db.catalog_objects.items, 0..) |*object, index| {
                    if (durable(v, object) and !emitted.isSet(index)) return error.SnapshotUnsupportedState;
                }
                if (db.large_pages) |*pages| if (pages.committed_count != 0 and !dry) {
                    try appendTag(sink, pages_part, @intCast(pages.committed_count));
                    try writePages(v, sink);
                };
                if (!dry) {
                    var counters = try change_log.Writer.init(scratch, 0);
                    const temporary = db.temporaryTables();
                    try C.encodeDurableCountersAt(&counters, change_log.first_oid + db.oid_counter, db.next_constraint_oid, db.next_default_oid, db.tables[0..], &temporary, v.nextRowids());
                    try appendPart(sink, .catalog_counters, scratch[0..try counters.finish()]);
                }
                return counts;
            }

            fn appendTag(sink: anytype, tag: u8, value: u32) !void {
                var header: [part_size]u8 = undefined;
                header[0] = tag;
                std.mem.writeInt(u32, header[1..5], value, .little);
                try sink.appendAll(&header);
            }

            fn one(db: *const Database, sink: anytype, scratch: []u8, emitted: *ObjectBits, index: usize, comptime dry: bool) !void {
                emitted.set(index);
                if (dry) return;
                var writer = try change_log.Writer.init(scratch, 0);
                try writer.op(.object_create);
                try O.encodeCreate(&writer, &db.catalog_objects.items[index]);
                try appendPart(sink, .object_create, scratch[0..try writer.finish()]);
            }

            fn objectsOf(v: *const View, sink: anytype, scratch: []u8, emitted: *ObjectBits, kind: objects.Kind, comptime dry: bool) !void {
                const db = v.db;
                // A default ACL's explicit entries precede the entries that
                // name them.
                const passes: usize = if (objects.defaultAcl(kind) or kind == .default_acl) 2 else 1;
                for (0..passes) |pass| for (&db.catalog_objects.items, 0..) |*object, index| {
                    if (object.kind != kind or emitted.isSet(index) or !durable(v, object)) continue;
                    if (passes == 2) {
                        const explicit = if (kind == .default_acl) object.oid >= change_log.first_oid else object.oid != 0;
                        if (explicit != (pass == 0)) continue;
                    }
                    try one(db, sink, scratch, emitted, index, dry);
                };
            }

            fn emittedOid(db: *const Database, emitted: *const ObjectBits, kind: objects.Kind, oid: u32) bool {
                for (&db.catalog_objects.items, 0..) |*object, index| {
                    if (emitted.isSet(index) and object.kind == kind and object.oid == oid) return true;
                }
                return false;
            }

            fn emittedType(db: *const Database, emitted: *const ObjectBits, oid: u32) bool {
                return emittedOid(db, emitted, .domain, oid) or emittedOid(db, emitted, .enum_type, oid) or emittedOid(db, emitted, .composite_type, oid);
            }

            /// Whether every user type, collation or domain an object names
            /// is already in the image (a table's row type: that table).
            fn typeReady(db: *const Database, emitted: *const ObjectBits, done: *const TableBits, object: *const O.Object) !bool {
                switch (object.kind) {
                    .domain => {
                        if (object.domain.version == 1) return true;
                        const base = object.domain.base_oid;
                        if (base >= change_log.first_oid and !emittedType(db, emitted, base) and
                            !(base > change_log.first_oid and emittedType(db, emitted, base - 1))) return false;
                        const collation = object.domain.collation;
                        return collation < change_log.first_oid or emittedOid(db, emitted, .collation, collation);
                    },
                    .domain_constraint => return emittedOid(db, emitted, .domain, object.target),
                    .type_acl => return emittedType(db, emitted, object.target),
                    .composite_type => {
                        var fields = object.compositeFields();
                        while (fields.next()) |field| {
                            const array = field.oid == types.record_array_oid;
                            if (!array and types.typeFromOid(field.oid) != null) continue;
                            // A user base type field (round 17): its base type
                            // first (images hold no base types yet).
                            if (types.baseFieldData(field.typmod) != null) {
                                if (!emittedOid(db, emitted, .base_type, field.oid)) return false;
                                continue;
                            }
                            const oid: u32 = if (array) @intCast(@max(field.typmod, 0)) else field.oid;
                            // A field of a table's row type follows that table.
                            if (row_types.relationOfRowType(oid)) |relation| {
                                if (!try tableDone(db, done, relation)) return false;
                                continue;
                            }
                            if (!emittedOid(db, emitted, .composite_type, oid)) return false;
                        }
                        return true;
                    },
                    else => return true,
                }
            }

            const TypeSweep = struct { pending: bool, progress: bool };

            /// Every type ready by now; `pending` types wait for a table
            /// (row types) or for a type that waits for one. Any left at
            /// the end of the image refuse it (emit's final check).
            fn typesOf(v: *const View, sink: anytype, scratch: []u8, emitted: *ObjectBits, done: *const TableBits, comptime dry: bool) !TypeSweep {
                const db = v.db;
                var any = false;
                while (true) {
                    var progress = false;
                    var pending = false;
                    for (&db.catalog_objects.items, 0..) |*object, index| {
                        if (std.mem.indexOfScalar(objects.Kind, &type_kinds, object.kind) == null or emitted.isSet(index) or !durable(v, object)) continue;
                        if (try typeReady(db, emitted, done, object)) {
                            try one(db, sink, scratch, emitted, index, dry);
                            progress = true;
                        } else pending = true;
                    }
                    any = any or progress;
                    if (!pending or !progress) return .{ .pending = pending, .progress = any };
                }
            }

            /// A type object of `kind` and `oid` not yet in the image.
            fn pendingOid(v: *const View, emitted: *const ObjectBits, kind: objects.Kind, oid: u32) bool {
                for (&v.db.catalog_objects.items, 0..) |*object, index| {
                    if (object.kind == kind and object.oid == oid and !emitted.isSet(index) and durable(v, object)) return true;
                }
                return false;
            }

            fn tableDone(db: *const Database, done: *const TableBits, oid: u32) !bool {
                const bank = ownerBank(db, oid) orelse return error.SnapshotUnsupportedState;
                if (!durableTable(db, &db.tables[bank])) return error.SnapshotUnsupportedState;
                return done.isSet(bank);
            }

            const Readiness = enum { ready, deferring, blocked };

            /// Whether the tables a table names (its parent, row types of
            /// its columns) and the types of its columns are already in the
            /// image: `blocked` if not, else `deferring` while a table it
            /// references is not.
            fn tableReady(v: *const View, table: *const S.Table, done: *const TableBits, emitted: *const ObjectBits, types_pending: bool) !Readiness {
                const db = v.db;
                if (table.parent != 0 and table.parent != table.oid and !try tableDone(db, done, table.parent)) return .blocked;
                for (table.more_parents[0..table.more_parent_count]) |parent| {
                    if (parent != table.oid and !try tableDone(db, done, parent)) return .blocked;
                }
                for (table.columns[0..table.column_count]) |*column| {
                    // Types wait only for row types of tables (typesOf).
                    if (types_pending and column.domain != 0 and
                        (pendingOid(v, emitted, .domain, column.domain) or pendingOid(v, emitted, .domain, column.domain -% 1))) return .blocked;
                    if ((column.data_type != .record and types.elementData(column.data_type) != .record) or column.typmod <= 0) continue;
                    const oid: u32 = @intCast(column.typmod);
                    const relation = row_types.relationOfRowType(oid) orelse {
                        if (types_pending and pendingOid(v, emitted, .composite_type, oid)) return .blocked;
                        continue;
                    };
                    if (relation != table.oid and !try tableDone(db, done, relation)) return .blocked;
                }
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (constraint.kind != .foreign or constraint.ref_oid == table.oid) continue;
                    if (!try tableDone(db, done, constraint.ref_oid)) return .deferring;
                }
                return .ready;
            }

            /// The constraints a deferring table's create_table part holds:
            /// all but its foreign keys to tables not yet in the image.
            const Keep = struct {
                db: *const Database,
                done: *const TableBits,
                oid: u32,

                pub fn keep(self: Keep, constraint: anytype) bool {
                    if (constraint.kind != .foreign or constraint.ref_oid == self.oid) return true;
                    const bank = ownerBank(self.db, constraint.ref_oid) orelse return false;
                    return self.done.isSet(bank);
                }
            };

            /// Tables in dependency order, with the types that wait for
            /// them. When only a reference cycle holds the rest back, the
            /// first table in it goes in without its foreign keys to tables
            /// not yet in the image; `deferred` marks it for alter_table.
            /// Fixed slots go in slot order, deferring such keys alike.
            fn tablesOf(v: *const View, sink: anytype, scratch: []u8, emitted: *ObjectBits, deferred: *TableBits, comptime dry: bool) !u32 {
                const db = v.db;
                var done: TableBits = .empty;
                var ordinal: usize = 0;
                var types_pending = (try typesOf(v, sink, scratch, emitted, &done, dry)).pending;
                while (true) {
                    var progress = false;
                    var pending = false;
                    var cycle: ?usize = null;
                    for (db.tables[0..], 0..) |*table, bank| {
                        if (!durableTable(db, table) or done.isSet(bank)) continue;
                        if (!liveNamespace(db, table.namespace)) return error.SnapshotUnsupportedState;
                        var readiness = try tableReady(v, table, &done, emitted, types_pending);
                        if (comptime !S.dynamic_banks) {
                            // Types waiting for earlier slots go first.
                            if (readiness == .blocked and types_pending) {
                                types_pending = (try typesOf(v, sink, scratch, emitted, &done, dry)).pending;
                                readiness = try tableReady(v, table, &done, emitted, types_pending);
                            }
                            if (readiness == .blocked) return error.SnapshotUnsupportedState;
                        } else if (readiness != .ready) {
                            if (readiness == .deferring and cycle == null) cycle = bank;
                            pending = true;
                            continue;
                        }
                        try tableOne(v, sink, scratch, &done, deferred, bank, ordinal, readiness == .deferring, dry);
                        progress = true;
                        ordinal += 1;
                    }
                    if (types_pending and (progress or !pending)) {
                        const sweep = try typesOf(v, sink, scratch, emitted, &done, dry);
                        types_pending = sweep.pending;
                        progress = progress or sweep.progress;
                    }
                    if (!pending) break;
                    if (progress) continue;
                    if (types_pending) {
                        const sweep = try typesOf(v, sink, scratch, emitted, &done, dry);
                        types_pending = sweep.pending;
                        if (sweep.progress) continue;
                    }
                    // Only a reference cycle is left (no progress otherwise).
                    const bank = cycle orelse return error.SnapshotUnsupportedState;
                    try tableOne(v, sink, scratch, &done, deferred, bank, ordinal, true, dry);
                    ordinal += 1;
                }
                return @intCast(ordinal);
            }

            fn tableOne(v: *const View, sink: anytype, scratch: []u8, done: *TableBits, deferred: *TableBits, bank: usize, ordinal: usize, deferring: bool, comptime dry: bool) !void {
                const db = v.db;
                const table = &db.tables[bank];
                // As exportTables: an earlier vacant slot that fits
                // would take this table on restore.
                if (comptime !S.dynamic_banks) for (db.tables[0..bank]) |*earlier| {
                    if (!durableTable(db, earlier) and S.createBankFits(earlier, table.columns[0..table.column_count], table.index_count))
                        return error.SnapshotUnsupportedState;
                };
                if (deferring) deferred.set(bank);
                if (!dry) {
                    var header: [table_header_size]u8 = undefined;
                    const rows = try rowsAt(v, table);
                    writeTableHeader(&header, if (comptime S.dynamic_banks) ordinal else bank, rows);
                    try appendTag(sink, table_part, table_header_size);
                    try sink.appendAll(&header);
                    if (deferring)
                        try writeTableWith(v, table, rows, sink, scratch, Keep{ .db = db, .done = done, .oid = table.oid })
                    else
                        try writeTableWith(v, table, rows, sink, scratch, {});
                }
                done.set(bank);
            }

            fn routinesOf(v: *const View, sink: anytype, scratch: []u8, comptime dry: bool) !void {
                const db = v.db;
                const snap = v.snap();
                // Functions first: casts, triggers and rules name them.
                inline for (.{ routine_catalog.Class.routine, routine_catalog.Class.cast, routine_catalog.Class.trigger, routine_catalog.Class.rule }) |class| {
                    const field = switch (class) {
                        .routine => "routines",
                        .cast => "casts",
                        .trigger => "triggers",
                        .rule => "rules",
                    };
                    for (@field(db.objects, field)[0..@field(db.objects, field ++ "_end")], 0..) |*item, index| {
                        if (!item.live or !item.stamp.visible(snap) or db.temporaryRoutineObject(class, index) or dry) continue;
                        var bytes: [RC.payload_bytes]u8 = undefined;
                        var payload: RC.Payload = .{ .buffer = &bytes };
                        // The ops the change log writes (Database.encodeObject).
                        const op: change_log.Op = switch (class) {
                            .routine => if (item.extended()) .create_routine_extended else .create_routine,
                            .cast => .create_cast,
                            .trigger => if (item.extended()) .create_trigger_extended else .create_trigger,
                            .rule => if (item.action.len != 0) .create_rule_action else .create_rule,
                        };
                        switch (class) {
                            .routine => if (item.extended()) try RC.encodeRoutineExtended(&payload, item) else try RC.encodeRoutine(&payload, item),
                            .cast => try RC.encodeCast(&payload, item),
                            .trigger => if (item.extended()) try RC.encodeTriggerExtended(&payload, item) else try RC.encodeTrigger(&payload, item),
                            .rule => if (item.action.len != 0) try RC.encodeRuleAction(&payload, item) else try RC.encodeRule(&payload, item),
                        }
                        var writer = try change_log.Writer.init(scratch, 0);
                        try C.encodeObject(&writer, op, bytes[0..payload.used]);
                        try appendPart(sink, op, scratch[0..try writer.finish()]);
                    }
                }
            }

            fn restore(db: *Database, file: anytype, length: u64, header: *const [header_size]u8, csn: u64, scratch: []u8, replay: *C.Scratch) !void {
                const table_total = std.mem.readInt(u32, header[16..20], .little);
                const sequence_total = std.mem.readInt(u32, header[20..24], .little);
                if (table_total > db.tables.len or sequence_total > db.seqs.len) return error.InvalidSnapshotImage;
                const base: C.BaseImageRecord = .{ .csn = csn, .op = .create_schema, .with_defaults = true, .with_schemas = true, .with_routines = true, .full = true };
                var offset: u64 = header_size;
                var counts: Counts = .{};
                var previous_bank: ?usize = null;
                var pages = false;
                var grants = false;
                while (true) {
                    var part: [part_size]u8 = undefined;
                    try readExact(file, offset, &part, length);
                    offset += part.len;
                    const size = std.mem.readInt(u32, part[1..5], .little);
                    switch (part[0]) {
                        table_part => {
                            if (size != table_header_size or counts.tables == table_total) return error.InvalidSnapshotImage;
                            var table_header: [table_header_size]u8 = undefined;
                            try readExact(file, offset, &table_header, length);
                            offset += table_header.len;
                            previous_bank = try restoreTable(db, file, length, &offset, &table_header, csn, previous_bank, scratch, replay, true, true, true);
                            counts.tables += 1;
                        },
                        pages_part => {
                            if (pages or size == 0 or db.large_pages == null or size > db.large_pages.?.capacity()) return error.InvalidSnapshotImage;
                            pages = true;
                            try restorePages(db, file, length, &offset, scratch, csn, size);
                        },
                        else => {
                            if (size > scratch.len) return error.SnapshotWorkspaceTooSmall;
                            const record = scratch[0..size];
                            try readExact(file, offset, record, length);
                            offset += size;
                            var image = base;
                            image.op = std.enums.fromInt(change_log.Op, part[0]) orelse return error.InvalidSnapshotImage;
                            switch (image.op) {
                                .catalog_counters => {
                                    if (offset != length or try file.length() != length or
                                        counts.tables != table_total or counts.sequences != sequence_total) return error.InvalidSnapshotImage;
                                    if (!validSequenceOwnership(db)) return error.InvalidSnapshotImage;
                                    if (grants) {
                                        replay.object_overlay.init(&db.catalog_objects);
                                        try replay.object_overlay.verifyLargeObjectGrants();
                                    }
                                    image.op = if (record.len <= 8) .catalog_counters else switch (record[8]) {
                                        @intFromEnum(change_log.Op.catalog_counters_with_constraints) => .catalog_counters_with_constraints,
                                        @intFromEnum(change_log.Op.catalog_counters_with_defaults) => .catalog_counters_with_defaults,
                                        @intFromEnum(change_log.Op.catalog_counters_wide) => .catalog_counters_wide,
                                        else => .catalog_counters,
                                    };
                                    image.table_count = counts.tables;
                                    return C.applyBaseImageRecord(db, record, replay, image);
                                },
                                .create_sequence => {
                                    if (counts.sequences == sequence_total) return error.InvalidSnapshotImage;
                                    counts.sequences += 1;
                                },
                                // A foreign key out of a cycle: every table is in.
                                .alter_table => if (counts.tables != table_total) return error.InvalidSnapshotImage,
                                .object_create => {
                                    if (record.len <= change_log.header_size + 1) return error.InvalidSnapshotImage;
                                    const kind: objects.Kind = @enumFromInt(record[change_log.header_size + 1]);
                                    image.catalog_kind = kind;
                                    grants = grants or kind == .large_object_acl or kind == .builtin_routine_acl;
                                },
                                .create_schema, .create_routine, .create_trigger, .create_rule, .create_routine_extended,
                                .create_trigger_extended, .create_rule_action, .create_cast => {},
                                else => return error.InvalidSnapshotImage,
                            }
                            try C.applyBaseImageRecord(db, record, replay, image);
                        },
                    }
                }
            }
        };

        /// Batch size at which a pinned image with a pause ends an insert
        /// part (a row larger than this still goes in its own part).
        const pinned_batch_bytes: usize = 64 * 1024;

        fn writeTableHeader(header: *[table_header_size]u8, bank: usize, rows: u32) void {
            std.mem.writeInt(u32, header[0..4], @intCast(bank), .little);
            std.mem.writeInt(u32, header[4..8], rows, .little);
        }

        /// The rows of a table visible at the image's snapshot (as
        /// S.liveRows counts the committed ones of a live image).
        fn rowsAt(v: *const View, table: *const S.Table) !u32 {
            const snap = v.snap();
            var count: u32 = 0;
            var position: usize = 0;
            const high = v.rowHigh(table);
            while (position < @min(high, table.row_high)) : (position += 1) {
                if (table.rows[position].newest != 0 and S.visibleAt(table, position, snap) != null) count += 1;
                try v.step();
            }
            return count;
        }

        /// `filter`: `{}`, or the constraints the definition keeps (RSBASE11).
        /// Exactly `rows` rows (rowsAt) follow the definition: a pinned
        /// image that would find another count refuses (SnapshotInterrupted)
        /// rather than seal a header its rows contradict.
        fn writeTableWith(v: *const View, table: *const S.Table, rows: u32, sink: anytype, scratch: []u8, filter: anytype) !void {
            var definition = try change_log.Writer.init(scratch, 0);
            const reloptions = v.db.rel_options.find(table.oid);
            if (@TypeOf(filter) == void) try C.encodeCreate(&definition, table, reloptions) else try C.encodeCreateKeeping(&definition, table, filter, reloptions);
            try appendPart(sink, .create_table, scratch[0..try definition.finish()]);

            const snap = v.snap();
            var row: S.VersionRowScratch = undefined;
            var marked: [config.columns]types.Values(config).Cell = undefined;
            var written: u32 = 0;
            var position: usize = 0;
            const high = v.rowHigh(table);
            while (position < @min(high, table.row_high)) {
                var batch = try change_log.Writer.init(scratch, 0);
                while (position < @min(high, table.row_high) and batch.ops < config.tx_writes) {
                    // A pinned image hands its sink at most about
                    // pinned_batch_bytes at a time: the caller writes it
                    // with the writers' exclusion held.
                    if (v.pause != null and batch.ops != 0 and batch.used >= pinned_batch_bytes) break;
                    // The scratch batch holds copies: writers may run here.
                    try v.step();
                    if (position >= @min(high, table.row_high)) break;
                    const version = S.visibleAt(table, position, snap) orelse {
                        position += 1;
                        continue;
                    };
                    var next = batch;
                    C.encodeRow(&next, .insert, table.oid, table.rows[position].rowid, Packing.markedRow(v.db, table, S.versionValues(table, version, &row), &marked)) catch |err| {
                        if (err == error.TransactionLogCapacity and batch.ops != 0) break;
                        return err;
                    };
                    batch = next;
                    written += 1;
                    position += 1;
                }
                if (written > rows) return error.SnapshotInterrupted;
                if (batch.ops != 0) try appendPart(sink, .insert, scratch[0..try batch.finish()]);
            }
            if (written != rows) return error.SnapshotInterrupted;
        }

        fn restoreTable(db: *Database, file: anytype, length: u64, offset: *u64, header: *const [table_header_size]u8, csn: u64, previous_bank: ?usize, scratch: []u8, replay: *C.Scratch, with_defaults: bool, with_schemas: bool, full: bool) !usize {
            const bank = std.mem.readInt(u32, header[0..4], .little);
            const rows = std.mem.readInt(u32, header[4..8], .little);
            if (bank >= db.tables.len or (previous_bank != null and bank <= previous_bank.?) or
                rows > S.rowLimit(&db.tables[bank]) or (!S.dynamic_banks and rows > db.tables[bank].versions.len)) return error.InvalidSnapshotImage;
            // A banked slot (external_banks) takes room for the image's rows at once.
            if (comptime S.dynamic_banks) S.planBank(&db.tables[bank], .{ .rows = @max(rows, db.bank_pool.policy.rows) });
            const definition = try readPart(file, offset, length, scratch, .create_table);
            try C.applyBaseImageRecord(db, definition, replay, .{ .csn = csn, .op = .create_table, .bank = bank, .with_defaults = with_defaults, .with_schemas = with_schemas, .with_routines = full, .full = full });
            var remaining = rows;
            while (remaining != 0) {
                const record = try readPart(file, offset, length, scratch, .insert);
                const added = try change_log.opCount(record);
                if (added == 0 or added > remaining) return error.InvalidSnapshotImage;
                try C.applyBaseImageRecord(db, record, replay, .{ .csn = csn, .op = .insert, .bank = bank, .with_defaults = full, .with_schemas = full, .with_routines = full, .full = full });
                remaining -= added;
            }
            return bank;
        }

        /// A failure discards this staged destination. The enclosing receipt
        /// provides the expected SQL CSN independently of the WAL sequence.
        pub fn restore(db: *Database, file: anytype, expected_csn: u64, scratch: []u8, replay: *C.Scratch) !void {
            const empty_view: View = .{ .db = db, .csn = db.csn };
            const empty = try checkCatalog(&empty_view);
            if (empty.hasObjects() or empty.pages != 0) return error.SnapshotUnsupportedState;
            if (db.csn != 0 or db.oid_counter != 0 or db.next_constraint_oid != change_log.first_oid or db.next_default_oid != change_log.first_oid) return error.SnapshotUnsupportedState;
            for (&db.schemas) |*schema| if (schema.live) return error.SnapshotUnsupportedState;
            for (db.tables[0..]) |*table| if (table.live) return error.SnapshotUnsupportedState;
            for (&db.seqs) |*seq| if (seq.live) return error.SnapshotUnsupportedState;
            if (comptime config.external_storage) if (db.workspace.query.refs.len == 0) return error.InvalidParameterValue;
            if (comptime config.external_workspace) if (db.workspace.query.cells.len == 0) return error.InvalidParameterValue;
            const length: u64 = try file.length();
            var header: [header_size]u8 = undefined;
            try readExact(file, 0, &header, length);
            const csn = std.mem.readInt(u64, header[8..16], .little);
            // The last csn cannot be followed by a WAL record (RB-10).
            if (csn == 0 or csn == std.math.maxInt(u64) or csn != expected_csn) return error.InvalidSnapshotImage;
            if (std.mem.eql(u8, header[0..8], full_magic)) return Full.restore(db, file, length, &header, csn, scratch, replay);

            var offset: u64 = header_size;
            var sequence_count: u32 = 0;
            const with_routines = std.mem.eql(u8, header[0..8], routine_objects_magic);
            const with_routine_defaults = with_routines or std.mem.eql(u8, header[0..8], routine_defaults_magic);
            const with_builtin_acls = with_routine_defaults or std.mem.eql(u8, header[0..8], builtin_acl_magic);
            const with_large_defaults = with_builtin_acls or std.mem.eql(u8, header[0..8], large_defaults_magic);
            const with_pages = with_large_defaults or std.mem.eql(u8, header[0..8], pages_magic);
            const with_schemas = with_pages or std.mem.eql(u8, header[0..8], schemas_magic);
            const groups: usize = if (with_routine_defaults) 7 else if (with_builtin_acls) 6 else if (with_large_defaults) 5 else 4;
            var counts: [catalog_kinds.len]u32 = @splat(0);
            var routine_counts: [3]u32 = @splat(0);
            var page_count: u32 = 0;
            if (with_pages) {
                var encoded: [44]u8 = undefined;
                const encoded_len = (groups + 1 + @as(usize, if (with_routines) 3 else 0)) * 4;
                try readExact(file, offset, encoded[0..encoded_len], length);
                offset += encoded_len;
                var objects_total: u64 = 0;
                for (counts[0..groups], 0..) |*count, index| {
                    count.* = std.mem.readInt(u32, encoded[index * 4 ..][0..4], .little);
                    objects_total += count.*;
                }
                page_count = std.mem.readInt(u32, encoded[groups * 4 ..][0..4], .little);
                var routines_total: u64 = 0;
                if (with_routines) inline for (routine_classes, 0..) |class, index| {
                    const count = std.mem.readInt(u32, encoded[(groups + 1 + index) * 4 ..][0..4], .little);
                    if (count > @field(db.objects, class.field).len) return error.InvalidSnapshotImage;
                    routine_counts[index] = count;
                    routines_total += count;
                };
                if ((objects_total == 0 and routines_total == 0) or objects_total > db.catalog_objects.items.len or
                    (with_routines and routines_total == 0) or
                    (!with_routines and with_routine_defaults and counts[6] == 0) or
                    (!with_routine_defaults and with_builtin_acls and counts[5] == 0) or
                    (!with_builtin_acls and with_large_defaults and counts[4] == 0) or
                    (page_count != 0 and (db.large_pages == null or page_count > db.large_pages.?.capacity())))
                    return error.InvalidSnapshotImage;
                try restoreCatalog(db, file, length, &offset, scratch, replay, csn, .role, counts[0]);
            }
            const with_defaults = with_schemas or std.mem.eql(u8, header[0..8], defaults_magic);
            const table_count = blk: {
                if (std.mem.eql(u8, header[0..8], single_magic)) {
                    _ = try restoreTable(db, file, length, &offset, header[16..24], csn, null, scratch, replay, false, false, false);
                    break :blk 1;
                }
                const count = std.mem.readInt(u32, header[16..20], .little);
                sequence_count = std.mem.readInt(u32, header[20..24], .little);
                if (count > db.tables.len) return error.InvalidSnapshotImage;
                if (with_schemas) {
                    if (sequence_count > db.seqs.len) return error.InvalidSnapshotImage;
                    var total: [4]u8 = undefined;
                    try readExact(file, offset, &total, length);
                    offset += total.len;
                    const schema_count = std.mem.readInt(u32, &total, .little);
                    if ((!with_pages and schema_count == 0) or schema_count > db.schemas.len) return error.InvalidSnapshotImage;
                    for (0..schema_count) |_| {
                        const schema = try readPart(file, &offset, length, scratch, .create_schema);
                        try C.applyBaseImageRecord(db, schema, replay, .{ .csn = csn, .op = .create_schema, .with_schemas = true });
                    }
                } else if (with_defaults) {
                    if (count == 0 or sequence_count > db.seqs.len) return error.InvalidSnapshotImage;
                } else if (std.mem.eql(u8, header[0..8], sequence_magic)) {
                    if (sequence_count == 0 or sequence_count > db.seqs.len) return error.InvalidSnapshotImage;
                } else if (!std.mem.eql(u8, header[0..8], multi_magic) or count < 2 or sequence_count != 0) {
                    return error.InvalidSnapshotImage;
                }
                var previous_bank: ?usize = null;
                for (0..count) |_| {
                    var table_header: [table_header_size]u8 = undefined;
                    try readExact(file, offset, &table_header, length);
                    offset += table_header.len;
                    previous_bank = try restoreTable(db, file, length, &offset, &table_header, csn, previous_bank, scratch, replay, with_defaults, with_schemas, false);
                }
                break :blk count;
            };
            for (0..sequence_count) |_| {
                const state = try readPart(file, &offset, length, scratch, .create_sequence);
                try C.applyBaseImageRecord(db, state, replay, .{ .csn = csn, .op = .create_sequence, .with_defaults = with_defaults, .with_schemas = with_schemas });
            }
            if (with_defaults and !validSequenceOwnership(db)) return error.InvalidSnapshotImage;
            if (with_pages) {
                for (catalog_kinds[1..groups], counts[1..groups]) |kind, count| {
                    try restoreCatalog(db, file, length, &offset, scratch, replay, csn, kind, count);
                }
                if (counts[2] != 0 or counts[5] != 0) {
                    replay.object_overlay.init(&db.catalog_objects);
                    try replay.object_overlay.verifyLargeObjectGrants();
                }
                try restorePages(db, file, length, &offset, scratch, csn, page_count);
                if (with_routines) inline for (routine_classes, 0..) |class, index| {
                    for (0..routine_counts[index]) |_| {
                        const frame = try readPart(file, &offset, length, scratch, class.op);
                        try C.applyBaseImageRecord(db, frame, replay, .{ .csn = csn, .op = class.op, .with_routines = true });
                    }
                };
            }
            const counters = try readPart(file, &offset, length, scratch, .catalog_counters);
            if (offset != length or try file.length() != length) return error.InvalidSnapshotImage;
            const counter_op: change_log.Op = if (counters.len <= 8) .catalog_counters else switch (counters[8]) {
                @intFromEnum(change_log.Op.catalog_counters_with_constraints) => .catalog_counters_with_constraints,
                @intFromEnum(change_log.Op.catalog_counters_with_defaults) => .catalog_counters_with_defaults,
                @intFromEnum(change_log.Op.catalog_counters_wide) => .catalog_counters_wide,
                else => .catalog_counters,
            };
            return C.applyBaseImageRecord(db, counters, replay, .{ .csn = csn, .op = counter_op, .table_count = table_count });
        }
    };
}
