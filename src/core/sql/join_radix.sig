//! Partitioned (radix) hash joins of two large base tables, with their
//! aggregates folded during the probe (docs/SQL_RADIX_JOINS.md).
//!
//! Layer 0, executor lane. The general executor's hash join
//! (join_hash.sig, Exec.joinBuild/hashStage) materializes both inputs as
//! version handles, hashes cells through the expression evaluator and hands
//! every joined tuple to the grouping operators. For a grouped block over two
//! base tables whose join keys, filters, grouping keys and aggregate
//! arguments are plain columns of the committed column projections, this
//! module does the whole block over the projections instead:
//!
//! 1. Both sides are filtered block by block (live slots, pushed-down
//!    integral comparisons and IN lists, non-NULL keys) and counted; an inner
//!    join builds on the smaller side.
//! 2. The build side's (key, slot) pairs are scattered into 2^bits
//!    partitions by the top bits of the key hash (radix partitioning, a
//!    histogram per chunk of `chunk_slots` slots and then a scatter per
//!    chunk, so chunks can run on separate workers later). A large probe
//!    side is partitioned the same way; a small build is probed by a
//!    streaming scan of the probe side instead.
//! 3. Each partition gets a chained table that fits the cache; its probes
//!    meet only candidates of their own partition. Every candidate's key is
//!    compared exactly.
//! 4. Each joined pair (or, for LEFT, semi and anti joins, each probe row
//!    with or without a match) is folded straight into a fixed-capacity
//!    group table: COUNT(*), COUNT, SUM, AVG, MIN and MAX of integral
//!    columns. Nothing the size of the join is held.
//!
//! The answer equals the general executor's: equality is decided on the
//! stored integers (text keys through their dictionaries' bytes), NULL keys
//! never match, and integer sums are exact (i128, with the positive and
//! negative parts kept apart so that the checked i64 SUM of the general
//! path is known not to overflow, or the block declines). Groups are
//! returned to the executor, which sorts them by key as its own grouping
//! operators do and runs HAVING, the select list, ORDER BY and LIMIT.
//!
//! Nothing is allocated: the caller hands one region of its query workspace
//! (`Arena`). When the region, the partition table or the group table is
//! too small, or a sum could overflow, `run` returns `error.Declined` and
//! the executor's own path runs instead. Spilling is never attempted.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const storage = @import("storage.sig");
const binder = @import("binder.sig");
const value_module = @import("value.sig");
const join_hash = @import("join_hash.sig");
const none = ast.none;

pub const absent: u32 = 0xffffffff;
/// Equality pairs of one join.
pub const key_capacity = join_hash.key_capacity;
/// Slots per histogram chunk of the partition phase: the unit a worker
/// would take when the phase runs on several lanes.
pub const chunk_slots: usize = 1 << 16;
/// Build rows a partition aims at: its keys, slots and chain fit L2.
pub const partition_rows: usize = 8192;
/// Builds up to this many rows are probed by a streaming scan.
pub const stream_build_rows: usize = 1 << 15;
pub const max_partition_bits: u6 = 12;
/// Both inputs must hold at least this many rows (smaller joins are the
/// general executor's).
pub const min_rows: i64 = 4096;
/// Groups the group table may hold.
pub const group_capacity: usize = 1 << 20;
/// A single integral grouping key whose bounds span at most this many
/// values is indexed directly.
pub const direct_span: usize = 1 << 16;

pub const Error = error{ Declined, QueryCanceled, QueryWorkLimit } || types.Error;

pub fn Radix(comptime config: types.Config) type {
    const S = storage.Storage(config);
    const B = binder.Binder(config);
    const Ast = ast.Ast(config);
    const V = types.Values(config);
    return struct {
        pub const Mode = enum(u8) { inner, left, semi, anti, not_in };
        pub const KeyKind = enum(u8) { integral, text };

        pub const Filter = struct {
            column: u16,
            op: ast.Op,
            value: i64 = 0,
            list_head: u16 = none,
            list_count: u16 = 0,
        };

        pub const filter_capacity = config.predicates * 2;
        const Found = struct { side: u1, filter: Filter };
        const Pair = struct { left: u16, right: u16, kind: KeyKind };

        pub const Side = struct {
            table: *const S.Table = undefined,
            filters: [filter_capacity]Filter = undefined,
            filter_count: usize = 0,
            keys: [key_capacity]u16 = undefined,
        };

        /// A column of side 0 (the block's first item, or the block of a
        /// semi/anti join) or side 1 (the second item, or the subquery).
        pub const Ref = struct { side: u1 = 0, column: u16 = 0 };

        pub const AggKind = enum(u8) { count_star, count, sum_integer, sum_wide, min, max };
        pub const Agg = struct { kind: AggKind, ref: Ref = .{} };

        pub const Shape = struct {
            mode: Mode = .inner,
            sides: [2]Side = .{ .{}, .{} },
            key_count: usize = 0,
            kinds: [key_capacity]KeyKind = undefined,
            groups: [config.list_keys]Ref = undefined,
            group_count: usize = 0,
            aggs: [config.block_aggregates]Agg = undefined,
            agg_count: usize = 0,
            /// Statement parameters for `$n` filter operands.
            pool: *const Ast.Pool = undefined,
        };

        // ---- shape analysis ------------------------------------------

        fn node(pool: *const Ast.Pool, id: u16) *const ast.Node {
            return &pool.nodes[id];
        }

        /// Column types the projection stores as exact integers.
        fn integralColumn(table: *const S.Table, column: usize) bool {
            return switch (table.columns[column].data_type) {
                .integer, .integer32, .smallint => true,
                else => false,
            };
        }

        /// Join keys may also be dates (days) and dictionary text.
        fn keyKind(table: *const S.Table, column: usize) ?KeyKind {
            return switch (table.columns[column].data_type) {
                .integer, .integer32, .smallint, .date => .integral,
                .text, .varchar => if (S.textCodes(table, column) != null) .text else null,
                else => null,
            };
        }

        /// A base table read whole, without anything a scan of its
        /// projection would skip.
        fn plainSource(source: *const B.Source) bool {
            return source.table != null and source.view == null and source.sequence == null and source.plan == none and
                source.cte == B.no_cte and source.key == none and source.sample_method == 0 and !source.expansion and
                !source.lateral and source.group_end == none;
        }

        fn plainBlock(p: *const B.Plan) bool {
            return p.set_op == .none and !p.general_join and p.unnest_column == none and p.set_call_count == 0 and
                p.window_count == 0 and !p.rollup and p.grouping_sets == none and !p.locking and !p.carry and
                p.values == none and p.function == none and p.dml == B.no_dml and p.planned_error == null;
        }

        /// An integer operand fixed for the execution: a literal or a bound
        /// integer parameter.
        fn integerOperand(n: *const ast.Node, session: *const value_module.Session) ?i64 {
            if (n.kind == .int_literal) return std.math.cast(i64, n.integer);
            if (n.kind != .param) return null;
            const raw = session.params orelse return null;
            if (n.integer < 1 or n.integer > config.statement_parameters) return null;
            const values: *const [config.statement_parameters]V.Cell = @ptrCast(@alignCast(raw));
            const cell = values[@intCast(n.integer - 1)];
            return if (cell == .integer) cell.integer else null;
        }

        /// `column op operand` or `column [NOT] IN (int literals)` over an
        /// integral column of FROM item `relation`: the side it filters.
        fn filterOf(pool: *const Ast.Pool, session: *const value_module.Session, id: u16, tables: [2]?*const S.Table) ?Found {
            const n = node(pool, id);
            if (n.kind == .in_list) {
                const column = node(pool, n.a);
                if (column.kind != .column or column.level != 0 or column.relation > 1) return null;
                const table = tables[column.relation] orelse return null;
                if (!integralColumn(table, column.column)) return null;
                var count: usize = 0;
                var item = n.b;
                while (item != none) : (item = node(pool, item).next) {
                    if (node(pool, item).kind != .int_literal or std.math.cast(i64, node(pool, item).integer) == null) return null;
                    count += 1;
                    if (count > 64) return null;
                }
                if (count == 0) return null;
                return .{ .side = @intCast(column.relation), .filter = .{ .column = column.column, .op = if (n.negated) .ne else .eq, .list_head = n.b, .list_count = @intCast(count) } };
            }
            if (n.kind != .binary) return null;
            switch (n.op) {
                .eq, .ne, .lt, .le, .gt, .ge => {},
                else => return null,
            }
            var a = node(pool, n.a);
            var b = node(pool, n.b);
            var op = n.op;
            if (b.kind == .column and a.kind != .column) {
                const swap = a;
                a = b;
                b = swap;
                op = switch (op) {
                    .lt => .gt,
                    .le => .ge,
                    .gt => .lt,
                    .ge => .le,
                    else => op,
                };
            }
            if (a.kind != .column or a.level != 0 or a.relation > 1 or !value_module.integral(a.ty)) return null;
            const table = tables[a.relation] orelse return null;
            if (!integralColumn(table, a.column)) return null;
            const value = integerOperand(b, session) orelse return null;
            return .{ .side = @intCast(a.relation), .filter = .{ .column = a.column, .op = op, .value = value } };
        }

        /// `a.x = b.y` between the two FROM items (or, for a semi join,
        /// between the block and its subquery's columns), plain columns of
        /// key kinds that compare equal exactly when their stored values
        /// (or dictionary bytes) do.
        fn keyPair(pool: *const Ast.Pool, id: u16, tables: [2]*const S.Table) ?Pair {
            const n = node(pool, id);
            if (n.kind != .binary or n.op != .eq or n.input_ctype == .indeterminate) return null;
            const a = node(pool, n.a);
            const b = node(pool, n.b);
            if (a.kind != .column or b.kind != .column or a.level != 0 or b.level != 0) return null;
            if (a.relation > 1 or b.relation > 1 or a.relation == b.relation) return null;
            const left = if (a.relation == 0) a else b;
            const right = if (a.relation == 0) b else a;
            return pairOf(tables, left.column, right.column, left.ty, right.ty);
        }

        fn pairOf(tables: [2]*const S.Table, left: u16, right: u16, left_ty: ast.Type, right_ty: ast.Type) ?Pair {
            const lk = keyKind(tables[0], left) orelse return null;
            const rk = keyKind(tables[1], right) orelse return null;
            if (lk != rk) return null;
            if (lk == .integral) {
                const ld = tables[0].columns[left].data_type == .date;
                const rd = tables[1].columns[right].data_type == .date;
                if (ld != rd) return null;
                if (!ld and (!value_module.integral(left_ty) or !value_module.integral(right_ty))) return null;
            } else if (!value_module.stringType(left_ty) or !value_module.stringType(right_ty)) return null;
            return .{ .left = left, .right = right, .kind = lk };
        }

        /// Where one conjunct may go: a key pair, or a filter on one side.
        const Place = enum { anywhere, on_left_join, where_left_join };

        fn addConjuncts(shape: *Shape, session: *const value_module.Session, root: u16, place: Place) bool {
            if (root == none) return true;
            const pool = shape.pool;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            stack[0] = root;
            const tables: [2]*const S.Table = .{ shape.sides[0].table, shape.sides[1].table };
            while (used != 0) {
                used -= 1;
                const id = stack[used];
                const n = node(pool, id);
                if (n.kind == .and_op) {
                    if (used + 2 > stack.len) return false;
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                if (keyPair(pool, id, tables)) |pair| {
                    // A key in WHERE rejects the null-extended rows of a
                    // LEFT JOIN: not this operator's shape.
                    if (place == .where_left_join or shape.key_count == key_capacity) return false;
                    shape.sides[0].keys[shape.key_count] = pair.left;
                    shape.sides[1].keys[shape.key_count] = pair.right;
                    shape.kinds[shape.key_count] = pair.kind;
                    shape.key_count += 1;
                    continue;
                }
                const found = filterOf(pool, session, id, .{ tables[0], tables[1] }) orelse return false;
                // ON of a LEFT JOIN may narrow the inner side only; WHERE
                // of a LEFT JOIN the preserved side only.
                if (place == .on_left_join and found.side != 1) return false;
                if (place == .where_left_join and found.side != 0) return false;
                const side = &shape.sides[found.side];
                if (side.filter_count == filter_capacity) return false;
                side.filters[side.filter_count] = found.filter;
                side.filter_count += 1;
            }
            return true;
        }

        /// The filters of a subquery's WHERE on its only table (side 1).
        fn addSubqueryFilters(shape: *Shape, session: *const value_module.Session, root: u16) bool {
            if (root == none) return true;
            const pool = shape.pool;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            stack[0] = root;
            while (used != 0) {
                used -= 1;
                const id = stack[used];
                const n = node(pool, id);
                if (n.kind == .and_op) {
                    if (used + 2 > stack.len) return false;
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                // The subquery's own relation 0 is side 1 here.
                const found = filterOf(pool, session, id, .{ shape.sides[1].table, null }) orelse return false;
                if (found.side != 0) return false;
                const side = &shape.sides[1];
                if (side.filter_count == filter_capacity) return false;
                side.filters[side.filter_count] = found.filter;
                side.filter_count += 1;
            }
            return true;
        }

        fn groupsAndAggregates(shape: *Shape, p: *const B.Plan, sides: usize) bool {
            const pool = shape.pool;
            if (p.key_count >= 63 or p.key_count > config.list_keys or p.agg_count > config.block_aggregates) return false;
            for (p.keys[0..p.key_count], 0..) |id, index| {
                const n = node(pool, id);
                if (n.kind != .column or n.level != 0 or n.relation >= sides) return false;
                const table = shape.sides[n.relation].table;
                if (!integralColumn(table, n.column) or !value_module.integral(n.ty)) return false;
                shape.groups[index] = .{ .side = @intCast(n.relation), .column = n.column };
            }
            shape.group_count = p.key_count;
            for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                if (!p.aggregate_required[index] or agg.filter != none or agg.distinct) return false;
                if (agg.kind == .count_star) {
                    shape.aggs[index] = .{ .kind = .count_star };
                    continue;
                }
                if (agg.arg == none) return false;
                const n = node(pool, agg.arg);
                if (n.kind != .column or n.level != 0 or n.relation >= sides) return false;
                const table = shape.sides[n.relation].table;
                const ref: Ref = .{ .side = @intCast(n.relation), .column = n.column };
                if (agg.kind == .count) {
                    shape.aggs[index] = .{ .kind = .count, .ref = ref };
                    continue;
                }
                if (!integralColumn(table, n.column) or !value_module.integral(agg.arg_ty)) return false;
                shape.aggs[index] = switch (agg.kind) {
                    .sum => .{ .kind = if (agg.ty == .int8) .sum_integer else .sum_wide, .ref = ref },
                    .avg => .{ .kind = .sum_wide, .ref = ref },
                    .min => .{ .kind = .min, .ref = ref },
                    .max => .{ .kind = .max, .ref = ref },
                    else => return false,
                };
                if ((agg.kind == .min or agg.kind == .max) and !value_module.integral(agg.ty)) return false;
            }
            shape.agg_count = p.agg_count;
            return true;
        }

        /// A grouped block of two base tables joined on equality keys.
        pub fn joinShape(pool: *const Ast.Pool, tables: *const [config.tables]S.Table, session: *const value_module.Session, p: *const B.Plan) ?Shape {
            if (!p.grouped or !plainBlock(p) or p.correlated or p.source_count != 2) return null;
            const first = &p.sources[0];
            const second = &p.sources[1];
            if (!plainSource(first) or !plainSource(second)) return null;
            // Primary-key and ordered-index probes keep their own paths.
            if (second.probe != none or second.index_probe != none) return null;
            const mode: Mode = switch (second.join) {
                .inner, .cross => .inner,
                .left => .left,
                else => return null,
            };
            var shape: Shape = .{ .mode = mode, .pool = pool };
            shape.sides[0].table = &tables[first.table.?];
            shape.sides[1].table = &tables[second.table.?];
            if (shape.sides[0].table == shape.sides[1].table) {
                // A self join reads one projection twice: fine.
            }
            if (!addConjuncts(&shape, session, second.on, if (mode == .left) .on_left_join else .anywhere)) return null;
            if (!addConjuncts(&shape, session, p.where, if (mode == .left) .where_left_join else .anywhere)) return null;
            if (shape.key_count == 0) return null;
            if (!groupsAndAggregates(&shape, p, 2)) return null;
            return shape;
        }

        /// A grouped block over one base table whose WHERE holds exactly one
        /// EXISTS, NOT EXISTS, IN or NOT IN over a subquery of one base
        /// table (decorrelated on equality keys for EXISTS, uncorrelated
        /// for IN), the other conjuncts filtering the table.
        pub fn semiShape(pool: *const Ast.Pool, plans: *const B.Plans, tables: *const [config.tables]S.Table, session: *const value_module.Session, p: *const B.Plan) ?Shape {
            if (!p.grouped or !plainBlock(p) or p.correlated or p.source_count != 1 or p.where == none) return null;
            if (!plainSource(&p.sources[0])) return null;
            var shape: Shape = .{ .pool = pool };
            shape.sides[0].table = &tables[p.sources[0].table.?];
            var sublink: u16 = none;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            stack[0] = p.where;
            while (used != 0) {
                used -= 1;
                const id = stack[used];
                const n = node(pool, id);
                if (n.kind == .and_op) {
                    if (used + 2 > stack.len) return null;
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                const negated_exists = n.kind == .not_op and node(pool, n.a).kind == .exists_subquery;
                if (n.kind == .exists_subquery or n.kind == .in_subquery or negated_exists) {
                    if (sublink != none) return null;
                    sublink = id;
                    continue;
                }
                const found = filterOf(pool, session, id, .{ shape.sides[0].table, null }) orelse return null;
                if (found.side != 0 or shape.sides[0].filter_count == filter_capacity) return null;
                shape.sides[0].filters[shape.sides[0].filter_count] = found.filter;
                shape.sides[0].filter_count += 1;
            }
            if (sublink == none) return null;
            var link = node(pool, sublink);
            const anti = link.kind == .not_op;
            if (anti) link = node(pool, link.a);
            const sub = &plans.items[@as(usize, @intCast(link.integer))];
            if (!plainBlock(sub) or sub.source_count != 1 or !plainSource(&sub.sources[0]) or sub.correlated) return null;
            if (sub.agg_count != 0 or sub.having != none or sub.limit != 0xffffffffffffffff or sub.offset != 0 or
                sub.with_ties or sub.limit_expr != none or sub.offset_expr != none or sub.range.term != none) return null;
            shape.sides[1].table = &tables[sub.sources[0].table.?];
            const tables2: [2]*const S.Table = .{ shape.sides[0].table, shape.sides[1].table };
            if (link.kind == .exists_subquery) {
                if (sub.decor.count == 0 or sub.decor.empty_group) return null;
                for (0..sub.decor.count) |index| {
                    const outer = node(pool, sub.decor.outer[index]);
                    var inner = node(pool, sub.targets[sub.decor.column + index]);
                    // A plain EXISTS block groups by its keys: its outputs
                    // read the grouped row, whose keys are the columns.
                    if (inner.kind == .column and inner.level == 0 and inner.relation == B.group_relation and inner.column < sub.key_count) inner = node(pool, sub.keys[inner.column]);
                    if (outer.kind != .column or outer.level != 1 or outer.relation != 0) return null;
                    if (inner.kind != .column or inner.level != 0 or inner.relation != 0) return null;
                    const pair = pairOf(tables2, outer.column, inner.column, outer.ty, inner.ty) orelse return null;
                    shape.sides[0].keys[index] = pair.left;
                    shape.sides[1].keys[index] = pair.right;
                    shape.kinds[index] = pair.kind;
                }
                shape.key_count = sub.decor.count;
                shape.mode = if (anti) .anti else .semi;
            } else {
                if (sub.decor.count != 0 or link.op != .eq or link.input_ctype == .indeterminate or sub.count != 1) return null;
                const outer = node(pool, link.a);
                const inner = node(pool, sub.targets[0]);
                if (outer.kind != .column or outer.level != 0 or outer.relation != 0) return null;
                if (inner.kind != .column or inner.level != 0 or inner.relation != 0) return null;
                const pair = pairOf(tables2, outer.column, inner.column, outer.ty, inner.ty) orelse return null;
                shape.sides[0].keys[0] = pair.left;
                shape.sides[1].keys[0] = pair.right;
                shape.kinds[0] = pair.kind;
                shape.key_count = 1;
                // NOT IN keeps a value its set lacks; a text value absent
                // from the set's dictionary reads as no key at all.
                if (link.negated and pair.kind != .integral) return null;
                shape.mode = if (link.negated) .not_in else .semi;
            }
            if (!addSubqueryFilters(&shape, session, sub.where)) return null;
            if (!groupsAndAggregates(&shape, p, 1)) return null;
            return shape;
        }

        // ---- workspace -----------------------------------------------

        /// Bump allocation in a caller's region.
        pub const Arena = struct {
            bytes: []u8,
            used: usize = 0,

            pub fn take(self: *Arena, comptime T: type, count: usize) Error![]T {
                const start = std.mem.alignForward(usize, self.used, @alignOf(T));
                const size = std.math.mul(usize, count, @sizeOf(T)) catch return error.Declined;
                if (start > self.bytes.len or self.bytes.len - start < size) return error.Declined;
                self.used = start + size;
                const ptr: [*]T = @ptrCast(@alignCast(self.bytes.ptr + start));
                return ptr[0..count];
            }
        };

        // ---- scanning ------------------------------------------------

        inline fn mix(value: u64) u64 {
            var h = value *% 0x9e3779b97f4a7c15;
            h ^= h >> 32;
            h *%= 0xd6e8feb86659fd93;
            h ^= h >> 29;
            return h;
        }

        fn listHas(pool: *const Ast.Pool, head: u16, count: u16, value: i64) bool {
            var item = head;
            for (0..count) |_| {
                const n = &pool.nodes[item];
                if (n.integer == value) return true;
                item = n.next;
            }
            return false;
        }

        fn passes(filter: Filter, pool: *const Ast.Pool, value: i64) bool {
            if (filter.list_count != 0) return listHas(pool, filter.list_head, filter.list_count, value) == (filter.op == .eq);
            return switch (filter.op) {
                .eq => value == filter.value,
                .ne => value != filter.value,
                .lt => value < filter.value,
                .le => value <= filter.value,
                .gt => value > filter.value,
                .ge => value >= filter.value,
                else => false,
            };
        }

        inline fn columnMask(table: *const S.Table, start: usize, count: usize, column: usize) u64 {
            var mask: u64 = 0;
            const bit = S.columnBit(column);
            for (0..count) |i| mask |= @as(u64, @intFromBool(table.scan_nonnull[start + i] & bit != 0)) << @intCast(i);
            return mask;
        }

        /// One side's view while it is scanned.
        const Reader = struct {
            table: *const S.Table,
            dense: bool,
            /// Columns that may hold NULL among the filter and key columns.
            nullable: S.ColumnMask,
        };

        fn readerOf(side: *const Side, shape: *const Shape) Reader {
            const table = side.table;
            var nullable: S.ColumnMask = 0;
            for (side.filters[0..side.filter_count]) |filter| if (table.summary.columns[filter.column].nonnull != table.summary.rows) {
                nullable |= S.columnBit(filter.column);
            };
            _ = shape;
            return .{ .table = table, .dense = table.summary.rows == @as(i64, @intCast(table.scan_high)), .nullable = nullable };
        }

        /// The slots of a block that are live and pass the side's filters.
        fn rowsMask(side: *const Side, reader: Reader, pool: *const Ast.Pool, start: usize, count: usize) u64 {
            const table = reader.table;
            var mask: u64 = if (count == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(count)) - 1;
            if (!reader.dense) {
                var live: u64 = 0;
                for (0..count) |i| live |= @as(u64, @intFromBool(table.scan_live[start + i] != 0)) << @intCast(i);
                mask &= live;
            }
            var values: [64]i64 = undefined;
            for (side.filters[0..side.filter_count]) |filter| {
                if (mask == 0) break;
                if (reader.nullable & (S.columnBit(filter.column)) != 0) mask &= columnMask(table, start, count, filter.column);
                S.scanColumn(table, filter.column).decode(start, values[0..count]);
                var keep: u64 = 0;
                if (filter.list_count == 0) {
                    switch (filter.op) {
                        inline .eq, .ne, .lt, .le, .gt, .ge => |op| for (values[0..count], 0..) |value, i| {
                            const ok = switch (op) {
                                .eq => value == filter.value,
                                .ne => value != filter.value,
                                .lt => value < filter.value,
                                .le => value <= filter.value,
                                .gt => value > filter.value,
                                .ge => value >= filter.value,
                                else => unreachable,
                            };
                            keep |= @as(u64, @intFromBool(ok)) << @intCast(i);
                        },
                        else => {},
                    }
                } else for (values[0..count], 0..) |value, i| {
                    keep |= @as(u64, @intFromBool(passes(filter, pool, value))) << @intCast(i);
                }
                mask &= keep;
            }
            return mask;
        }

        /// The key columns of one side as the join compares them.
        const Keys = struct {
            count: usize,
            kinds: [key_capacity]KeyKind,
            columns: [key_capacity]S.ScanColumn,
            codes: [key_capacity][*]const u16,
            /// Text keys of the probe side: build-side code of each code,
            /// or absent.
            maps: [key_capacity][]const u32,
            nullable: S.ColumnMask,
            table: *const S.Table,
        };

        fn keysOf(shape: *const Shape, side: *const Side) Keys {
            var keys: Keys = .{ .count = shape.key_count, .kinds = shape.kinds, .columns = undefined, .codes = undefined, .maps = .{&[_]u32{}} ** key_capacity, .nullable = 0, .table = side.table };
            for (0..shape.key_count) |k| {
                const column = side.keys[k];
                if (side.table.summary.columns[column].nonnull != side.table.summary.rows) keys.nullable |= S.columnBit(column);
                if (shape.kinds[k] == .text) {
                    keys.codes[k] = S.textCodes(side.table, column).?.codes;
                } else keys.columns[k] = S.scanColumn(side.table, column);
            }
            return keys;
        }

        /// Slots of a block whose key columns are all non-NULL.
        fn keyMask(keys: *const Keys, side: *const Side, start: usize, count: usize) u64 {
            var mask: u64 = if (count == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(count)) - 1;
            if (keys.nullable == 0) return mask;
            for (0..keys.count) |k| {
                const column = side.keys[k];
                if (keys.nullable & (S.columnBit(column)) != 0) mask &= columnMask(keys.table, start, count, column);
            }
            return mask;
        }

        /// Key value `k` of `slot` in the build side's terms; null when a
        /// probe text value is absent from the build dictionary.
        inline fn keyValue(keys: *const Keys, k: usize, slot: usize) ?u64 {
            if (keys.kinds[k] == .text) {
                const code = keys.codes[k][slot];
                if (keys.maps[k].len == 0) return code;
                const mapped = keys.maps[k][code];
                return if (mapped == absent) null else mapped;
            }
            return @bitCast(keys.columns[k].get(slot));
        }

        /// The value a table entry holds: the key itself for one key, the
        /// hash of all of them otherwise; and the hash.
        const Code = struct { stored: u64, hash: u64 };

        inline fn codeOf(keys: *const Keys, slot: usize) ?Code {
            const first = keyValue(keys, 0, slot) orelse return null;
            if (keys.count == 1) return .{ .stored = first, .hash = mix(first) };
            var hash = mix(first);
            for (1..keys.count) |k| hash = mix(hash ^ (keyValue(keys, k, slot) orelse return null));
            return .{ .stored = hash, .hash = hash };
        }

        inline fn sameKeys(build: *const Keys, build_slot: usize, probe: *const Keys, probe_slot: usize) bool {
            if (build.count == 1) return true;
            for (0..build.count) |k| {
                if (keyValue(build, k, build_slot) != keyValue(probe, k, probe_slot)) return false;
            }
            return true;
        }

        /// Maps each code of the probe side's dictionary of text key `k` to
        /// the build side's code of the same bytes (absent when none).
        fn mapText(arena: *Arena, build: *const Keys, build_side: *const Side, probe: *Keys, probe_side: *const Side, k: usize) Error!void {
            const from = S.textCodes(probe_side.table, probe_side.keys[k]) orelse return error.Declined;
            const to = S.textCodes(build_side.table, build_side.keys[k]) orelse return error.Declined;
            _ = build;
            var slots: usize = 2;
            while (slots < to.count * 2) slots *= 2;
            const table = try arena.take(u32, slots);
            @memset(table, absent);
            for (0..to.count) |code| {
                var at = textHash(to.text(code)) & (slots - 1);
                while (table[at] != absent) at = (at + 1) & (slots - 1);
                table[at] = @intCast(code);
            }
            const map = try arena.take(u32, @max(from.count, 1));
            for (0..from.count) |code| {
                const bytes = from.text(code);
                var at = textHash(bytes) & (slots - 1);
                map[code] = while (table[at] != absent) : (at = (at + 1) & (slots - 1)) {
                    if (std.mem.eql(u8, to.text(table[at]), bytes)) break table[at];
                } else absent;
            }
            probe.maps[k] = map;
        }

        fn textHash(bytes: []const u8) usize {
            var hash: u64 = 0xcbf29ce484222325;
            for (bytes) |byte| hash = (hash ^ byte) *% 0x100000001b3;
            return @truncate(mix(hash));
        }

        // ---- the fold --------------------------------------------------

        pub const State = struct {
            count: i64 = 0,
            low: i64 = std.math.maxInt(i64),
            high: i64 = std.math.minInt(i64),
            /// i128 sums of the positive and of the negative inputs.
            positive: [2]u64 = .{ 0, 0 },
            negative: [2]u64 = .{ 0, 0 },

            pub fn add(self: *State, value: i64) void {
                if (value >= 0) {
                    const sum: i128 = @as(i128, @bitCast(self.positive)) + value;
                    self.positive = @bitCast(sum);
                } else {
                    const sum: i128 = @as(i128, @bitCast(self.negative)) + value;
                    self.negative = @bitCast(sum);
                }
            }

            pub fn total(self: *const State) i128 {
                return @as(i128, @bitCast(self.positive)) + @as(i128, @bitCast(self.negative));
            }

            /// Every partial sum of the inputs, in any order, fits i64.
            pub fn partialsFit(self: *const State) bool {
                return @as(i128, @bitCast(self.positive)) <= std.math.maxInt(i64) and @as(i128, @bitCast(self.negative)) >= std.math.minInt(i64);
            }
        };

        /// A grouping key or aggregate argument as the fold reads it.
        const Column = struct {
            view: S.ScanColumn,
            nonnull: [*]const S.ColumnMask,
            bit: S.ColumnMask,
            nullable: bool,
        };

        fn columnOf(table: *const S.Table, column: u16) Column {
            return .{ .view = S.scanColumn(table, column), .nonnull = table.scan_nonnull.ptr, .bit = S.columnBit(column),
                .nullable = table.summary.columns[column].nonnull != table.summary.rows };
        }

        /// The group table: `capacity` records of the grouping key values,
        /// their NULL flags (bit 63: in use) and the aggregate states.
        pub const Groups = struct {
            capacity: usize,
            key_count: usize,
            agg_count: usize,
            values: []i64,
            flags: []u64,
            states: []State,
            used: usize = 0,
            /// Direct index on one integral key: value - low, NULL at span.
            direct: bool = false,
            low: i64 = 0,
            span: usize = 0,

            const used_bit: u64 = 1 << 63;

            pub fn inUse(self: *const Groups, index: usize) bool {
                return self.flags[index] & used_bit != 0;
            }

            pub fn isNull(self: *const Groups, index: usize, key: usize) bool {
                return self.flags[index] & (@as(u64, 1) << @intCast(key)) != 0;
            }

            pub fn value(self: *const Groups, index: usize, key: usize) i64 {
                return self.values[index * self.key_count + key];
            }

            pub fn statesOf(self: *const Groups, index: usize) []State {
                return self.states[index * self.agg_count ..][0..self.agg_count];
            }

            fn claim(self: *Groups, index: usize, values: []const i64, nulls: u64) void {
                self.flags[index] = nulls | used_bit;
                @memcpy(self.values[index * self.key_count ..][0..self.key_count], values);
                for (self.statesOf(index)) |*state| state.* = .{};
                self.used += 1;
            }

            fn find(self: *Groups, values: []const i64, nulls: u64) Error!usize {
                if (self.key_count == 0) {
                    if (self.used == 0) self.claim(0, values, nulls);
                    return 0;
                }
                if (self.direct) {
                    const offset: u64 = @bitCast(values[0] -% self.low);
                    if (nulls == 0 and offset >= self.span) return error.Declined;
                    const index: usize = if (nulls != 0) self.span else @intCast(offset);
                    if (!self.inUse(index)) self.claim(index, values, nulls);
                    return index;
                }
                var hash: u64 = mix(nulls);
                for (values) |v| hash = mix(hash ^ @as(u64, @bitCast(v)));
                var index: usize = @intCast(hash & (self.capacity - 1));
                while (self.inUse(index)) : (index = (index + 1) & (self.capacity - 1)) {
                    if (self.flags[index] == nulls | used_bit and std.mem.eql(i64, self.values[index * self.key_count ..][0..self.key_count], values)) return index;
                }
                if ((self.used + 1) * 4 > self.capacity * 3) return error.Declined;
                self.claim(index, values, nulls);
                return index;
            }
        };

        const Fold = struct {
            shape: *const Shape,
            groups: *Groups,
            keys: [config.list_keys]Column = undefined,
            args: [config.block_aggregates]Column = undefined,

            fn init(shape: *const Shape, groups: *Groups) Fold {
                var fold: Fold = .{ .shape = shape, .groups = groups };
                for (shape.groups[0..shape.group_count], 0..) |ref, i| fold.keys[i] = columnOf(shape.sides[ref.side].table, ref.column);
                for (shape.aggs[0..shape.agg_count], 0..) |agg, i| if (agg.kind != .count_star) {
                    fold.args[i] = columnOf(shape.sides[agg.ref.side].table, agg.ref.column);
                };
                return fold;
            }

            inline fn present(column: *const Column, slot: usize) bool {
                return !column.nullable or column.nonnull[slot] & column.bit != 0;
            }

            /// One joined row: `slots[side]`, absent for the NULL-extended
            /// side of a LEFT JOIN's unmatched row.
            fn add(self: *Fold, slots: [2]u32) Error!void {
                const shape = self.shape;
                var values: [config.list_keys]i64 = undefined;
                var nulls: u64 = 0;
                for (shape.groups[0..shape.group_count], 0..) |ref, i| {
                    const slot = slots[ref.side];
                    if (slot == absent or !present(&self.keys[i], slot)) {
                        nulls |= @as(u64, 1) << @intCast(i);
                        values[i] = 0;
                    } else values[i] = self.keys[i].view.get(slot);
                }
                const index = try self.groups.find(values[0..shape.group_count], nulls);
                const states = self.groups.statesOf(index);
                for (shape.aggs[0..shape.agg_count], states, 0..) |agg, *state, i| {
                    if (agg.kind == .count_star) {
                        state.count += 1;
                        continue;
                    }
                    const slot = slots[agg.ref.side];
                    if (slot == absent or !present(&self.args[i], slot)) continue;
                    state.count += 1;
                    switch (agg.kind) {
                        .count, .count_star => {},
                        .sum_integer, .sum_wide => state.add(self.args[i].view.get(slot)),
                        .min, .max => {
                            const value = self.args[i].view.get(slot);
                            state.low = @min(state.low, value);
                            state.high = @max(state.high, value);
                        },
                    }
                }
            }
        };

        // ---- the join ----------------------------------------------------

        pub const Stats = struct {
            build_rows: usize = 0,
            probe_rows: usize = 0,
            partitions: usize = 0,
            pairs: u64 = 0,
        };

        /// Rows of a side that pass its filters, and of those how many have
        /// non-NULL keys.
        fn countSide(shape: *const Shape, side: *const Side, control: anytype) Error![2]usize {
            const reader = readerOf(side, shape);
            const keys = keysOf(shape, side);
            var rows: usize = 0;
            var keyed: usize = 0;
            var start: usize = 0;
            const high = side.table.scan_high;
            while (start < high) : (start += 64) {
                if (start % chunk_slots == 0) try control.checkpoint();
                const count = @min(64, high - start);
                const mask = rowsMask(side, reader, shape.pool, start, count);
                rows += @popCount(mask);
                keyed += @popCount(mask & keyMask(&keys, side, start, count));
            }
            return .{ rows, keyed };
        }

        /// The partitioned (key, slot) pairs of one side: `offsets[part]`
        /// .. `offsets[part + 1]` in `stored`/`slots`, in slot order.
        const Parts = struct {
            stored: []u64,
            hashes: []u32,
            slots: []u32,
            offsets: []u32,
        };

        /// Radix partitioning of a side's keyed rows into 2^bits parts: a
        /// histogram per chunk of slots, offsets per (part, chunk), then a
        /// scatter per chunk. Rows the side keeps whose keys are NULL (or a
        /// text value the build side lacks) are handed to `alone`.
        fn partition(shape: *const Shape, side: *const Side, keys: *const Keys, arena: *Arena, rows: usize, bits: u6, control: anytype, alone: anytype) Error!Parts {
            const parts: usize = @as(usize, 1) << bits;
            const high = side.table.scan_high;
            const chunks = (high + chunk_slots - 1) / chunk_slots;
            const reader = readerOf(side, shape);
            const histogram = try arena.take(u32, chunks * parts);
            @memset(histogram, 0);
            const shift: u6 = if (bits == 0) 0 else @intCast(@as(u7, 64) - bits);
            // Histograms per chunk.
            for (0..chunks) |chunk| {
                try control.checkpoint();
                const counts = histogram[chunk * parts ..][0..parts];
                var start = chunk * chunk_slots;
                const end = @min(high, start + chunk_slots);
                while (start < end) : (start += 64) {
                    const count = @min(64, end - start);
                    var mask = rowsMask(side, reader, shape.pool, start, count) & keyMask(keys, side, start, count);
                    while (mask != 0) {
                        const slot = start + @ctz(mask);
                        mask &= mask - 1;
                        const code = codeOf(keys, slot) orelse continue;
                        const part: usize = if (bits == 0) 0 else @intCast(code.hash >> shift);
                        counts[part] += 1;
                    }
                }
            }
            // Offsets: part-major, chunks in order within a part.
            const offsets = try arena.take(u32, parts + 1);
            var total: u32 = 0;
            for (0..parts) |part| {
                offsets[part] = total;
                for (0..chunks) |chunk| {
                    const count = histogram[chunk * parts + part];
                    histogram[chunk * parts + part] = total;
                    total += count;
                }
            }
            offsets[parts] = total;
            if (total > rows) return error.Declined;
            const stored = try arena.take(u64, total);
            const hashes = try arena.take(u32, total);
            const slots = try arena.take(u32, total);
            // Scatter per chunk.
            for (0..chunks) |chunk| {
                try control.checkpoint();
                const cursor = histogram[chunk * parts ..][0..parts];
                var start = chunk * chunk_slots;
                const end = @min(high, start + chunk_slots);
                while (start < end) : (start += 64) {
                    const count = @min(64, end - start);
                    const kept = rowsMask(side, reader, shape.pool, start, count);
                    const keyed = kept & keyMask(keys, side, start, count);
                    var unkeyed = kept & ~keyed;
                    while (unkeyed != 0) {
                        try alone.add(@intCast(start + @ctz(unkeyed)));
                        unkeyed &= unkeyed - 1;
                    }
                    var mask = keyed;
                    while (mask != 0) {
                        const slot = start + @ctz(mask);
                        mask &= mask - 1;
                        const code = codeOf(keys, slot) orelse {
                            try alone.add(@intCast(slot));
                            continue;
                        };
                        const part: usize = if (bits == 0) 0 else @intCast(code.hash >> shift);
                        const at = cursor[part];
                        cursor[part] = at + 1;
                        stored[at] = code.stored;
                        hashes[at] = @truncate(code.hash);
                        slots[at] = @intCast(slot);
                    }
                }
            }
            return .{ .stored = stored, .hashes = hashes, .slots = slots, .offsets = offsets };
        }

        /// A chained table over entries [from, to) of a partitioned side:
        /// `heads[hash & mask]` is the first entry (relative), `next` links
        /// them in ascending order.
        const Chains = struct {
            heads: []u32,
            next: []u32,
            mask: u32,

            fn build(heads_area: []u32, next_area: []u32, parts: *const Parts, from: usize, to: usize) Chains {
                const n = to - from;
                var size: usize = 16;
                while (size < n) size *= 2;
                const heads = heads_area[0..size];
                @memset(heads, absent);
                const next = next_area[0..n];
                var i = n;
                const mask: u32 = @intCast(size - 1);
                while (i != 0) {
                    i -= 1;
                    const bucket = parts.hashes[from + i] & mask;
                    next[i] = heads[bucket];
                    heads[bucket] = @intCast(i);
                }
                return .{ .heads = heads, .next = next, .mask = mask };
            }
        };

        /// What a probe row does with its candidates.
        fn Probe(comptime mode: Mode) type {
            return struct {
                fold: *Fold,
                build_side: u1,
                pairs: u64 = 0,

                inline fn pair(self: *@This(), probe_slot: u32, build_slot: u32) Error!void {
                    self.pairs += 1;
                    var slots: [2]u32 = undefined;
                    slots[self.build_side] = build_slot;
                    slots[1 - self.build_side] = probe_slot;
                    try self.fold.add(slots);
                }

                /// The probe row (side 0) without a partner.
                fn add(self: *@This(), probe_slot: u32) Error!void {
                    switch (mode) {
                        .left, .anti => try self.fold.add(.{ probe_slot, absent }),
                        else => {},
                    }
                }

                /// The probe row against one chain, in ascending build order.
                inline fn row(self: *@This(), chains: *const Chains, build: *const Parts, build_keys: *const Keys, probe_keys: *const Keys, from: usize, probe_slot: u32, stored: u64, hash: u64) Error!void {
                    var at = chains.heads[@as(u32, @truncate(hash)) & chains.mask];
                    var matched = false;
                    while (at != absent) : (at = chains.next[at]) {
                        const entry = from + at;
                        if (build.stored[entry] != stored) continue;
                        const build_slot = build.slots[entry];
                        if (!sameKeys(build_keys, build_slot, probe_keys, probe_slot)) continue;
                        matched = true;
                        switch (mode) {
                            .inner, .left => try self.pair(probe_slot, build_slot),
                            .semi, .not_in, .anti => break,
                        }
                    }
                    switch (mode) {
                        .inner => {},
                        .left => if (!matched) try self.fold.add(.{ probe_slot, absent }),
                        .semi => if (matched) try self.fold.add(.{ probe_slot, absent }),
                        .anti, .not_in => if (!matched) try self.fold.add(.{ probe_slot, absent }),
                    }
                }
            };
        }

        /// A probe side scanned whole that only reports rows (NOT IN over
        /// an empty set: every kept row passes).
        fn foldAll(shape: *const Shape, fold: *Fold, control: anytype) Error!void {
            const side = &shape.sides[0];
            const reader = readerOf(side, shape);
            var start: usize = 0;
            while (start < side.table.scan_high) : (start += 64) {
                if (start % chunk_slots == 0) try control.checkpoint();
                const count = @min(64, side.table.scan_high - start);
                var mask = rowsMask(side, reader, shape.pool, start, count);
                while (mask != 0) {
                    try fold.add(.{ @intCast(start + @ctz(mask)), absent });
                    mask &= mask - 1;
                }
            }
        }

        /// Runs the join and its fold into `groups`. `arena` holds what is
        /// left of the caller's region.
        pub fn run(shape: *Shape, arena: *Arena, groups: *Groups, control: anytype, stats: *Stats) Error!void {
            if (shape.sides[0].table.summary.rows < min_rows or shape.sides[1].table.summary.rows < min_rows) return error.Declined;
            const counts0 = try countSide(shape, &shape.sides[0], control);
            const counts1 = try countSide(shape, &shape.sides[1], control);
            var fold = Fold.init(shape, groups);
            // Which side is hashed: the subquery for semi and anti joins,
            // the inner side of a LEFT JOIN, the smaller of an inner join.
            var build_side: u1 = 1;
            if (shape.mode == .inner and counts0[1] < counts1[1]) build_side = 0;
            const build_rows = (if (build_side == 1) counts1 else counts0)[1];
            const probe_rows = (if (build_side == 1) counts0 else counts1)[0];
            stats.build_rows = build_rows;
            stats.probe_rows = probe_rows;
            if (shape.mode == .not_in) {
                // NOT IN: an empty set keeps every row; a NULL in the set
                // keeps none; otherwise a non-NULL value absent from it.
                if (counts1[0] == 0) return foldAll(shape, &fold, control);
                if (counts1[1] != counts1[0]) return;
            }
            if (shape.mode == .inner and build_rows == 0) return;
            const build = &shape.sides[build_side];
            const probe = &shape.sides[1 - build_side];
            const build_keys = keysOf(shape, build);
            var probe_keys = keysOf(shape, probe);
            for (0..shape.key_count) |k| if (shape.kinds[k] == .text) try mapText(arena, &build_keys, build, &probe_keys, probe, k);
            var bits: u6 = 0;
            if (build_rows > stream_build_rows) {
                while (bits < max_partition_bits and (build_rows >> bits) > partition_rows) bits += 1;
            }
            stats.partitions = @as(usize, 1) << bits;
            const no_rows = struct {
                fn add(_: @This(), _: u32) Error!void {}
            }{};
            const built = try partition(shape, build, &build_keys, arena, build_rows, bits, control, no_rows);
            var largest: usize = 0;
            for (0..stats.partitions) |part| largest = @max(largest, built.offsets[part + 1] - built.offsets[part]);
            var head_count: usize = 16;
            while (head_count < largest) head_count *= 2;
            const heads = try arena.take(u32, head_count);
            const next = try arena.take(u32, @max(largest, 1));
            switch (shape.mode) {
                inline else => |mode| {
                    var visit: Probe(mode) = .{ .fold = &fold, .build_side = build_side };
                    if (bits == 0) {
                        // One table: the probe side streams past it.
                        const chains = Chains.build(heads, next, &built, 0, built.offsets[1]);
                        const reader = readerOf(probe, shape);
                        var start: usize = 0;
                        const high = probe.table.scan_high;
                        while (start < high) : (start += 64) {
                            if (start % chunk_slots == 0) try control.checkpoint();
                            const count = @min(64, high - start);
                            const kept = rowsMask(probe, reader, shape.pool, start, count);
                            const keyed = kept & keyMask(&probe_keys, probe, start, count);
                            var unkeyed = kept & ~keyed;
                            while (unkeyed != 0) {
                                try visit.add(@intCast(start + @ctz(unkeyed)));
                                unkeyed &= unkeyed - 1;
                            }
                            var mask = keyed;
                            while (mask != 0) {
                                const slot: u32 = @intCast(start + @ctz(mask));
                                mask &= mask - 1;
                                const code = codeOf(&probe_keys, slot) orelse {
                                    try visit.add(slot);
                                    continue;
                                };
                                try visit.row(&chains, &built, &build_keys, &probe_keys, 0, slot, code.stored, code.hash);
                            }
                        }
                    } else {
                        // Both sides partitioned; one partition's table at a time.
                        const probed = try partition(shape, probe, &probe_keys, arena, probe_rows, bits, control, &visit);
                        for (0..stats.partitions) |part| {
                            try control.checkpoint();
                            const from = built.offsets[part];
                            const to = built.offsets[part + 1];
                            const probe_from = probed.offsets[part];
                            const probe_to = probed.offsets[part + 1];
                            if (to == from) {
                                if (mode == .left or mode == .anti) for (probed.slots[probe_from..probe_to]) |slot| try visit.add(slot);
                                continue;
                            }
                            const chains = Chains.build(heads, next, &built, from, to);
                            for (probe_from..probe_to) |entry| {
                                const hash = @as(u64, probed.hashes[entry]);
                                try visit.row(&chains, &built, &build_keys, &probe_keys, from, probed.slots[entry], probed.stored[entry], hash);
                            }
                        }
                    }
                    stats.pairs = visit.pairs;
                },
            }
        }

        /// The group table for `shape` in `arena`, sized by the grouping
        /// keys' bounds (a direct index for one narrow key).
        pub fn groupTable(shape: *const Shape, arena: *Arena) Error!Groups {
            const key_count = shape.group_count;
            var capacity: usize = 1;
            var direct = false;
            var low: i64 = 0;
            var span: usize = 0;
            if (key_count != 0) {
                var product: u128 = 1;
                for (shape.groups[0..key_count]) |ref| {
                    const table = shape.sides[ref.side].table;
                    const bounds = table.integer_bounds[ref.column];
                    const values: u128 = if (bounds.known) @intCast(@as(i128, bounds.high) - bounds.low + 2) else group_capacity;
                    product *|= values;
                }
                const first = shape.groups[0];
                const bounds = shape.sides[first.side].table.integer_bounds[first.column];
                if (key_count == 1 and bounds.known and @as(i128, bounds.high) - bounds.low < direct_span) {
                    direct = true;
                    low = bounds.low;
                    span = @intCast(@as(i128, bounds.high) - bounds.low + 1);
                    capacity = span + 1;
                } else {
                    const wanted: usize = @intCast(@min(product, group_capacity));
                    capacity = 16;
                    while (capacity < wanted * 2) capacity *= 2;
                }
            }
            const groups: Groups = .{
                .capacity = capacity,
                .key_count = key_count,
                .agg_count = shape.agg_count,
                .values = try arena.take(i64, capacity * key_count),
                .flags = try arena.take(u64, capacity),
                .states = try arena.take(State, capacity * shape.agg_count),
                .direct = direct,
                .low = low,
                .span = span,
            };
            @memset(groups.flags, 0);
            return groups;
        }
    };
}
