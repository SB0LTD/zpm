//! Batched folds of the committed scan projection (docs/SQL_BATCH_FOLDS.md).
//!
//! A filtered or star-joined aggregate over a large table spends its time per
//! row, not per block: the row-at-a-time kernels test one hard-to-predict
//! branch per dimension, switch on every aggregate's kind for every row and
//! add into 128-bit totals. This kernel handles one zone (1,024 slots) at a
//! time and one step at a time over all its rows:
//!
//!   1. predicates a zone's hull decides are settled once for the zone;
//!   2. the others give one mask per 64 slots, whose set bits become a list of
//!      slot positions;
//!   3. each dimension map is probed for the whole list, and rows without a
//!      partner drop out by not advancing the write position (no branch);
//!   4. every aggregate is one loop over the rows left, at the stored width of
//!      its column, into 64-bit sums when the table's bounds prove they fit.
//!
//! The states are the callers' own (row count, then a count and an i128 total
//! per aggregate). `finish` turns the kernel's shortcuts (a count equal to the
//! rows of its group, a sum kept in the low half of its total) into that form,
//! once per lane, before states are merged or read.
//!
//! Nothing here allocates, evaluates SQL or can fail; a batch's lists live on
//! the lane's stack (about 11 KiB).
const std = @import("std");
const builtin = @import("builtin");
const scan_expr = @import("scan_expr.sig");
const scan_zones = @import("scan_zones.sig");

/// Slots of one batch: one zone of the zone maps.
pub const batch_rows: usize = scan_zones.zone_rows;
/// `finish` reads a sum from the low half of an i128.
pub const supported = builtin.cpu.arch.endian() == .little;

/// `Storage` is the storage module of the database, `Ops` the predicates,
/// states and expression programs of its executor (exec.sig, BatchOps).
pub fn Batch(comptime Storage: type, comptime Ops: type) type {
    return struct {
        const Table = Storage.Table;
        const Predicate = Ops.Predicate;
        const Aggregate = Ops.Aggregate;
        const total_at = @offsetOf(Aggregate, "total");
        const count_at = @offsetOf(Aggregate, "count");

        /// A dimension's qualifying keys: a bit per key when every key has
        /// the same class, else class + 1 per key (0: no qualifying row) in
        /// the narrowest of two widths.
        pub const Map = union(enum) {
            bits: [*]const u64,
            narrow: [*]const u8,
            wide: [*]const u32,
        };

        /// An inner join of a fact column to a dimension's primary key.
        pub const Root = struct {
            column: u16,
            nullable: bool,
            low: i64,
            span: usize,
            classes: u32,
            map: Map,
        };

        /// A fact column among the group keys: its value - low, below `span`
        /// for every selected row.
        pub const Key = struct {
            column: u16,
            low: i64,
            span: usize,
            /// What a NULL key does: `none` when the column holds no NULL,
            /// `drop` leaves the row out, `bucket` puts it at `span`.
            nulls: enum { none, drop, bucket } = .none,
        };

        pub const Kind = enum { count_star, count, sum, min, max };
        pub const no_program: u8 = 0xff;
        pub const Item = struct {
            kind: Kind,
            column: u16 = 0,
            program: u8 = no_program,
            constant: ?i64 = null,
            /// The column (or every column of the program) holds no NULL.
            nonnull: bool = false,
            /// Every partial sum of any of the table's rows fits i64.
            narrow: bool = false,
            /// `CASE WHEN <conditions> THEN argument [ELSE 0] END`.
            condition_head: u8 = 0,
            condition_count: u8 = 0,
            else_zero: bool = false,
            /// COUNT(DISTINCT column): `words` bitmap words per group.
            distinct: bool = false,
            low: i64 = 0,
            words: usize = 0,
            bitmap: [*]u64 = undefined,

            /// The channel's count is its group's row count.
            fn everyRow(item: *const Item) bool {
                return switch (item.kind) {
                    .count_star => true,
                    .count, .sum => !item.distinct and item.condition_count == 0 and (item.nonnull or item.constant != null),
                    .min, .max => false,
                };
            }
        };

        pub const Spec = struct {
            table: *const Table,
            dense: bool,
            predicates: []const Predicate,
            conditions: []const Predicate = &.{},
            programs: *const Ops.Programs,
            roots: []const Root = &.{},
            keys: []const Key = &.{},
            items: []const Item,
            /// Bytes of one group's state.
            stride: usize,
            /// Several lanes fold into the same distinct bitmaps.
            shared: bool = false,
        };

        const Lists = struct {
            /// Selected slots, relative to the batch (8 more: see `list`).
            position: [batch_rows + 8]u16,
            /// Group number, then its state's byte offset.
            group: [batch_rows]u32,
            /// Group numbers, for distinct bitmaps.
            number: [batch_rows]u32,
        };

        /// Folds the slots [start, end) into `states`.
        pub fn range(spec: *const Spec, states: [*]u8, start: usize, end: usize, stats: *Ops.Stats) void {
            var lists: Lists = undefined;
            var at = start;
            while (at < end) {
                const stop = @min(end, (at / batch_rows + 1) * batch_rows);
                stats.selected += one(spec, &lists, states, at, stop, stats);
                at = stop;
            }
        }

        fn one(spec: *const Spec, lists: *Lists, states: [*]u8, start: usize, stop: usize, stats: *Ops.Stats) usize {
            var count = select(spec, lists, start, stop, stats);
            if (count == 0) return 0;
            const t = spec.table;
            @memset(lists.group[0..count], 0);
            for (spec.roots) |*root| {
                count = probe(Storage.scanColumn(t, root.column), root, lists, start, count);
                if (count == 0) return 0;
            }
            for (spec.keys) |*key| addKey(t, key, lists, start, count);
            for (spec.programs.comparisons[0..spec.programs.comparison_count]) |comparison| {
                var kept: usize = 0;
                var at: usize = 0;
                while (at < count) : (at += 64) {
                    const n = @min(@as(usize, 64), count - at);
                    var values: [scan_expr.block]i64 = undefined;
                    const valid = programValues(t, &spec.programs.items[comparison.program], start, lists.position[at..][0..n], &values);
                    const hits = valid & Ops.compare(&values, n, comparison.op, comparison.value);
                    for (0..n) |i| {
                        lists.position[kept] = lists.position[at + i];
                        lists.group[kept] = lists.group[at + i];
                        kept += @intCast((hits >> @intCast(i)) & 1);
                    }
                }
                count = kept;
                if (count == 0) return 0;
            }
            const stride: u32 = @intCast(spec.stride);
            for (spec.items) |*item| if (item.distinct) {
                @memcpy(lists.number[0..count], lists.group[0..count]);
                break;
            };
            for (lists.group[0..count]) |*group| group.* *= stride;
            for (lists.group[0..count]) |group| {
                const rows: *i64 = @ptrCast(@alignCast(states + group));
                rows.* += 1;
            }
            for (spec.items, 0..) |*item, index| {
                if (item.kind == .count_star or (item.kind == .count and item.everyRow())) continue;
                const channel = states + Ops.header + index * @sizeOf(Aggregate);
                if (item.kind == .sum and item.nonnull and item.program == no_program and item.constant == null and item.condition_count == 0) {
                    if (item.narrow) sumColumn(i64, Storage.scanColumn(t, item.column), channel, lists, start, count)
                    else sumColumn(i128, Storage.scanColumn(t, item.column), channel, lists, start, count);
                } else foldItem(spec, item, channel, lists, start, stop, count);
            }
            return count;
        }

        /// The batch's live slots that pass every predicate, as positions.
        fn select(spec: *const Spec, lists: *Lists, start: usize, stop: usize, stats: *Ops.Stats) usize {
            const t = spec.table;
            if (spec.dense) stats.rows += stop - start;
            var tests: [Ops.max_predicates]*const Predicate = undefined;
            var test_count: usize = 0;
            var empty = false;
            for (spec.predicates) |*predicate| {
                switch (Ops.zone(t, start, stop - start, predicate)) {
                    .none => {
                        empty = true;
                        break;
                    },
                    .all => if (predicate.nonnull) continue,
                    .compare => {},
                }
                tests[test_count] = predicate;
                test_count += 1;
            }
            if (empty) {
                if (!spec.dense) {
                    var block = start;
                    while (block < stop) : (block += 64) stats.rows += @popCount(Ops.live(t, block, @min(@as(usize, 64), stop - block), false));
                }
                return 0;
            }
            var used: usize = 0;
            var block = start;
            while (block < stop) : (block += 64) {
                const count = @min(@as(usize, 64), stop - block);
                var mask = Ops.live(t, block, count, spec.dense);
                if (!spec.dense) stats.rows += @popCount(mask);
                for (tests[0..test_count]) |predicate| {
                    if (mask == 0) break;
                    mask = Ops.refine(t, block, count, mask, predicate.*, stats);
                }
                for (spec.roots) |*root| {
                    if (root.nullable) mask &= Storage.nonnullBlock(t, root.column, block, count);
                }
                for (spec.keys) |*key| {
                    if (key.nulls == .drop) mask &= Storage.nonnullBlock(t, key.column, block, count);
                }
                used += list(mask, @intCast(block - start), lists.position[used..].ptr);
            }
            return used;
        }

        /// Writes base + i for every set bit i, eight at a time: the loop
        /// count, not each bit, is what the processor has to predict. Up to
        /// seven entries past the end are written and overwritten later.
        inline fn list(mask: u64, base: u16, out: [*]u16) usize {
            const found: usize = @popCount(mask);
            var rest = mask;
            var at: usize = 0;
            while (at < found) : (at += 8) {
                inline for (0..8) |i| {
                    out[at + i] = base + @as(u16, @ctz(rest));
                    rest &= rest -% 1;
                }
            }
            return found;
        }

        fn Stored(comptime width: comptime_int) type {
            return switch (width) {
                1 => u8,
                2 => u16,
                4 => u32,
                else => u64,
            };
        }

        /// The column's stored offsets (its raw bits when the width is 8)
        /// from slot `start` on.
        inline fn storedAt(comptime width: comptime_int, column: Storage.ScanColumn, start: usize) [*]const Stored(width) {
            const all: [*]const Stored(width) = @ptrCast(@alignCast(column.bytes));
            return all + start;
        }

        /// (value - low) mod 2^64 = stored + shift.
        inline fn shiftOf(column: Storage.ScanColumn, low: i64) u64 {
            return @as(u64, @bitCast(column.base)) -% @as(u64, @bitCast(low));
        }

        fn probe(column: Storage.ScanColumn, root: *const Root, lists: *Lists, start: usize, count: usize) usize {
            return switch (column.width) {
                1 => probeWidth(1, column, root, lists, start, count),
                2 => probeWidth(2, column, root, lists, start, count),
                4 => probeWidth(4, column, root, lists, start, count),
                else => probeWidth(8, column, root, lists, start, count),
            };
        }

        fn probeWidth(comptime width: comptime_int, column: Storage.ScanColumn, root: *const Root, lists: *Lists, start: usize, count: usize) usize {
            const stored = storedAt(width, column, start);
            const shift = shiftOf(column, root.low);
            return switch (root.map) {
                .bits => |map| probeMap(width, u64, stored, shift, root, map, lists, count),
                .narrow => |map| probeMap(width, u8, stored, shift, root, map, lists, count),
                .wide => |map| probeMap(width, u32, stored, shift, root, map, lists, count),
            };
        }

        /// `Entry` u64 is the bit map, whose only class is 0.
        fn probeMap(comptime width: comptime_int, comptime Entry: type, stored: [*]const Stored(width), shift: u64, root: *const Root,
            map: [*]const Entry, lists: *Lists, count: usize) usize {
            const span: u64 = root.span;
            const classes = root.classes;
            var kept: usize = 0;
            for (0..count) |i| {
                const position = lists.position[i];
                const offset = @as(u64, stored[position]) +% shift;
                const inside = offset < span;
                const at: usize = if (inside) @intCast(offset) else 0;
                const class: u32 = if (comptime Entry == u64) @intCast((map[at / 64] >> @intCast(at % 64)) & 1) else map[at];
                lists.position[kept] = position;
                lists.group[kept] = lists.group[i] *% classes +% (class -% 1);
                kept += @intFromBool(inside) & @intFromBool(class != 0);
            }
            return kept;
        }

        fn addKey(t: *const Table, key: *const Key, lists: *Lists, start: usize, count: usize) void {
            const column = Storage.scanColumn(t, key.column);
            switch (column.width) {
                1 => addKeyWidth(1, t, column, key, lists, start, count),
                2 => addKeyWidth(2, t, column, key, lists, start, count),
                4 => addKeyWidth(4, t, column, key, lists, start, count),
                else => addKeyWidth(8, t, column, key, lists, start, count),
            }
        }

        fn addKeyWidth(comptime width: comptime_int, t: *const Table, column: Storage.ScanColumn, key: *const Key, lists: *Lists, start: usize, count: usize) void {
            const stored = storedAt(width, column, start);
            const shift = shiftOf(column, key.low);
            if (key.nulls == .bucket) {
                const plane = Storage.nonnullPlane(t, key.column);
                const radix: u32 = @intCast(key.span + 1);
                for (lists.position[0..count], lists.group[0..count]) |position, *group| {
                    const offset: u32 = @truncate(@as(u64, stored[position]) +% shift);
                    group.* = group.* *% radix +% (if (Storage.present(plane, start + position)) offset else radix - 1);
                }
                return;
            }
            const radix: u32 = @intCast(key.span);
            for (lists.position[0..count], lists.group[0..count]) |position, *group| {
                group.* = group.* *% radix +% @as(u32, @truncate(@as(u64, stored[position]) +% shift));
            }
        }

        /// The column's values at `positions`.
        fn gather(column: Storage.ScanColumn, start: usize, positions: []const u16, out: []i64) void {
            switch (column.width) {
                1 => gatherWidth(1, column, start, positions, out),
                2 => gatherWidth(2, column, start, positions, out),
                4 => gatherWidth(4, column, start, positions, out),
                else => gatherWidth(8, column, start, positions, out),
            }
        }

        fn gatherWidth(comptime width: comptime_int, column: Storage.ScanColumn, start: usize, positions: []const u16, out: []i64) void {
            const stored = storedAt(width, column, start);
            const base: u64 = @bitCast(column.base);
            for (positions, out[0..positions.len]) |position, *value| value.* = @bitCast(@as(u64, stored[position]) +% base);
        }

        /// Bit i: the value at positions[i] is not NULL.
        fn presentBits(t: *const Table, column: usize, start: usize, positions: []const u16) u64 {
            const plane = Storage.nonnullPlane(t, column);
            var bits: u64 = 0;
            for (positions, 0..) |position, i| bits |= @as(u64, @intFromBool(Storage.present(plane, start + position))) << @intCast(i);
            return bits;
        }

        inline fn lowBits(count: usize) u64 {
            return if (count >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(count)) - 1;
        }

        /// An expression's values at up to 64 positions; the result has a
        /// bit for each that is not NULL.
        fn programValues(t: *const Table, program: *const scan_expr.Program, start: usize, positions: []const u16, out: *[scan_expr.block]i64) u64 {
            var inputs: [scan_expr.max_columns][scan_expr.block]i64 = undefined;
            var valid = lowBits(positions.len);
            for (program.columns[0..program.column_count], 0..) |column, slot| {
                gather(Storage.scanColumn(t, column), start, positions, inputs[slot][0..positions.len]);
                if (t.summary.columns[column].nonnull != t.summary.rows) valid &= presentBits(t, column, start, positions);
            }
            program.eval(&inputs, positions.len, out);
            return valid;
        }

        fn sumColumn(comptime Sum: type, column: Storage.ScanColumn, channel: [*]u8, lists: *const Lists, start: usize, count: usize) void {
            switch (column.width) {
                1 => sumWidth(1, Sum, column, channel, lists, start, count),
                2 => sumWidth(2, Sum, column, channel, lists, start, count),
                4 => sumWidth(4, Sum, column, channel, lists, start, count),
                else => sumWidth(8, Sum, column, channel, lists, start, count),
            }
        }

        fn sumWidth(comptime width: comptime_int, comptime Sum: type, column: Storage.ScanColumn, channel: [*]u8, lists: *const Lists, start: usize, count: usize) void {
            const stored = storedAt(width, column, start);
            const base: u64 = @bitCast(column.base);
            for (lists.position[0..count], lists.group[0..count]) |position, group| {
                const value: i64 = @bitCast(@as(u64, stored[position]) +% base);
                addTotal(Sum, channel + group, value);
            }
        }

        /// `Sum` i64 adds into the low half of the total (finish extends it).
        inline fn addTotal(comptime Sum: type, channel: [*]u8, value: i64) void {
            const total: *align(@alignOf(Aggregate)) Sum = @ptrCast(@alignCast(channel + total_at));
            total.* += value;
        }

        inline fn addCount(channel: [*]u8, count: i64) void {
            const total: *i64 = @ptrCast(@alignCast(channel + count_at));
            total.* += count;
        }

        /// The aggregates that need more than a column's value per row, 64
        /// rows at a time: values, then which rows take part.
        fn foldItem(spec: *const Spec, item: *const Item, channel: [*]u8, lists: *const Lists, start: usize, stop: usize, count: usize) void {
            const t = spec.table;
            var hits: [batch_rows / 64]u64 = undefined;
            if (item.condition_count != 0) conditionBits(spec, item, lists, start, stop, count, &hits);
            var at: usize = 0;
            while (at < count) : (at += 64) {
                const n = @min(@as(usize, 64), count - at);
                const positions = lists.position[at..][0..n];
                const groups = lists.group[at..][0..n];
                var values: [scan_expr.block]i64 = undefined;
                var take = lowBits(n);
                if (item.constant) |constant| {
                    @memset(values[0..n], constant);
                } else if (item.program != no_program) {
                    take = programValues(t, &spec.programs.items[item.program], start, positions, &values);
                } else {
                    if (item.kind != .count or item.distinct) gather(Storage.scanColumn(t, item.column), start, positions, values[0..n]);
                    if (!item.nonnull) take = presentBits(t, item.column, start, positions);
                }
                // Rows whose CASE took the ELSE 0 arm.
                var zero: u64 = 0;
                if (item.condition_count != 0) {
                    var hit: u64 = 0;
                    for (positions, 0..) |position, i| hit |= ((hits[position / 64] >> @intCast(position % 64)) & 1) << @intCast(i);
                    take &= hit;
                    if (item.else_zero) zero = lowBits(n) & ~hit;
                }
                if (item.distinct) {
                    markDistinct(spec, item, lists.number[at..][0..n], values[0..n], take);
                    continue;
                }
                switch (item.kind) {
                    .count_star => {},
                    .count => for (groups, 0..) |group, i| addCount(channel + group, @intCast(((take | zero) >> @intCast(i)) & 1)),
                    .sum => for (groups, values[0..n], 0..) |group, value, i| {
                        const taken: i64 = @intCast((take >> @intCast(i)) & 1);
                        const added = value & (0 - taken);
                        if (item.narrow) addTotal(i64, channel + group, added) else addTotal(i128, channel + group, added);
                        addCount(channel + group, @intCast(((take | zero) >> @intCast(i)) & 1));
                    },
                    .min, .max => {
                        var rest = take | zero;
                        while (rest != 0) {
                            const i: usize = @ctz(rest);
                            rest &= rest - 1;
                            const value: i64 = if (((zero >> @intCast(i)) & 1) != 0) 0 else values[i];
                            const state: *Aggregate = @ptrCast(@alignCast(channel + groups[i]));
                            state.total = if (state.count == 0) value else if (item.kind == .min) @min(state.total, value) else @max(state.total, value);
                            state.count += 1;
                        }
                    },
                }
            }
        }

        /// Which slots of the batch pass an item's CASE conditions, for the
        /// 64-slot blocks that hold selected rows.
        fn conditionBits(spec: *const Spec, item: *const Item, lists: *const Lists, start: usize, stop: usize, count: usize, hits: *[batch_rows / 64]u64) void {
            var blocks: u32 = 0;
            for (lists.position[0..count]) |position| blocks |= @as(u32, 1) << @intCast(position / 64);
            while (blocks != 0) {
                const index: usize = @ctz(blocks);
                blocks &= blocks - 1;
                const block = start + index * 64;
                const rows = @min(@as(usize, 64), stop - block);
                var hit = lowBits(rows);
                for (spec.conditions[item.condition_head..][0..item.condition_count]) |condition| {
                    if (hit == 0) break;
                    hit &= Ops.mask(spec.table, block, rows, condition, null);
                }
                hits[index] = hit;
            }
        }

        fn markDistinct(spec: *const Spec, item: *const Item, numbers: []const u32, values: []const i64, take: u64) void {
            var rest = take;
            while (rest != 0) {
                const i: usize = @ctz(rest);
                rest &= rest - 1;
                const offset: usize = @intCast(@as(u64, @bitCast(values[i])) -% @as(u64, @bitCast(item.low)));
                const bit = @as(usize, numbers[i]) * item.words * 64 + offset;
                const word = &item.bitmap[bit / 64];
                const set = @as(u64, 1) << @intCast(bit % 64);
                // A locked instruction costs more than the rest of the row:
                // only for lanes that share the bitmap.
                if (spec.shared) _ = @atomicRmw(u64, word, .Or, set, .monotonic) else word.* |= set;
            }
        }

        /// Completes the states of one lane after its last range: `groups`
        /// states of spec.stride bytes.
        pub fn finish(spec: *const Spec, states: [*]u8, groups: usize) void {
            for (0..groups) |group| {
                const state = states + group * spec.stride;
                const rows: *const i64 = @ptrCast(@alignCast(state));
                if (rows.* == 0) continue;
                const channels: [*]Aggregate = @ptrCast(@alignCast(state + Ops.header));
                for (spec.items, channels[0..spec.items.len]) |*item, *channel| {
                    if (item.everyRow()) channel.count = rows.*;
                    if (item.kind == .sum and item.narrow) {
                        const low: *const i64 = @ptrCast(@alignCast(&channel.total));
                        channel.total = low.*;
                    }
                }
            }
        }

        /// Whether `rows` values within [low, high] have every partial sum,
        /// in any order and over any subset, inside i64.
        pub fn fits(rows: i64, low: i128, high: i128) bool {
            const count: i128 = @max(rows, 0);
            return count * @min(low, 0) >= std.math.minInt(i64) and count * @max(high, 0) <= std.math.maxInt(i64);
        }
    };
}
