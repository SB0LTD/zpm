//! EXPLAIN's plan tree as PostgreSQL 18 chooses it (round 2, planner lane).
//!
//! The bound statement (binder Plans) is the query; planner.sig is
//! PostgreSQL's cost model and join search. This file is the glue that
//! PostgreSQL's planner front end and explain.c are:
//!
//! - statistics: pg_class sizes (estimate_rel_size from the rows a table
//!   holds now, its VACUUM / ANALYZE history and tuple widths) and, for
//!   analyzed tables, per-column ndistinct, null fraction and order
//!   correlation computed from the rows (ANALYZE samples every row of the
//!   small tables the tests use, so its statistics are exact);
//! - selectivities (clauselist_selectivity, var_eq_const, scalarineqsel,
//!   eqjoinsel with PostgreSQL's defaults when a table has no statistics);
//! - prep: simple subqueries and views pulled up into their parent
//!   (pull_up_subqueries), EXISTS / IN sublinks turned into semi and anti
//!   joins (pull_up_sublinks), outer joins reduced by strict WHERE quals
//!   (reduce_outer_joins), SpecialJoinInfo constraints (make_outerjoininfo);
//! - index matching (match_restriction_clauses_to_index), parameterized
//!   index scans for nested loops;
//! - upper planning: aggregation (plain, hashed or sorted), window
//!   functions, DISTINCT, ORDER BY with sorted index paths and LIMIT
//!   fractions, set operations, LockRows;
//! - explain.c's text: node names, refnames made unique
//!   (select_rtable_names_for_explain), Index Cond / Recheck Cond / Filter /
//!   Join Filter / Hash Cond / Merge Cond / Sort Key / Group Key lines with
//!   ruleutils' expression text, SubPlan / InitPlan numbering.
//!
//! EXPLAIN only: no executor path reads any of this, so ordinary queries
//! pay nothing. Everything is fixed capacity; a statement beyond it keeps
//! the engine's syntactic plan (the caller falls back).
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const compression_bind = @import("compression_bind.sig");
const storage = @import("storage.sig");
const binder_module = @import("binder.sig");
const lexer = @import("lexer.sig");
const join_hash = @import("join_hash.sig");
const activity = @import("activity.sig");
const planner = @import("planner.sig");
const catalog_objects = @import("catalog_objects.sig");
const none = ast.none;

pub fn Explain(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const A = ast.Ast(config);
    const B = binder_module.Binder(config);
    const group_relation = ast.groupRelation(config);
    const JHP = join_hash.Probes(config);
    const max_plans = 64;
    const max_items = @min(config.relations, 32);
    return struct {
        const Self = @This();
        pub const Error = types.Error;

        pub const max_out = 192;
        pub const max_refs = 640;
        pub const max_names = 80;
        pub const max_stats = 48;
        pub const max_props = 5;
        pub const max_restrict = 48;

        pub const Kind = enum(u8) {
            seq_scan,
            index_scan,
            index_only_scan,
            bitmap_heap_scan,
            bitmap_index_scan,
            sample_scan,
            subquery_scan,
            function_scan,
            values_scan,
            cte_scan,
            worktable_scan,
            result,
            nest_loop,
            hash_join,
            merge_join,
            hash,
            material,
            memoize,
            sort,
            incremental_sort,
            aggregate,
            hash_aggregate,
            group_aggregate,
            mixed_aggregate,
            group,
            unique,
            limit,
            lock_rows,
            window_agg,
            append,
            merge_append,
            hash_setop,
            setop,
            recursive_union,
            project_set,
            gather,
        };

        pub fn kindName(kind: Kind) []const u8 {
            return switch (kind) {
                .seq_scan => "Seq Scan",
                .index_scan => "Index Scan",
                .index_only_scan => "Index Only Scan",
                .bitmap_heap_scan => "Bitmap Heap Scan",
                .bitmap_index_scan => "Bitmap Index Scan",
                .sample_scan => "Sample Scan",
                .subquery_scan => "Subquery Scan",
                .function_scan => "Function Scan",
                .values_scan => "Values Scan",
                .cte_scan => "CTE Scan",
                .worktable_scan => "WorkTable Scan",
                .result => "Result",
                .nest_loop => "Nested Loop",
                .hash_join => "Hash",
                .merge_join => "Merge",
                .hash => "Hash",
                .material => "Materialize",
                .memoize => "Memoize",
                .sort => "Sort",
                .incremental_sort => "Incremental Sort",
                .aggregate => "Aggregate",
                .hash_aggregate => "HashAggregate",
                .group_aggregate => "GroupAggregate",
                .mixed_aggregate => "MixedAggregate",
                .group => "Group",
                .unique => "Unique",
                .limit => "Limit",
                .lock_rows => "LockRows",
                .window_agg => "WindowAgg",
                .append => "Append",
                .merge_append => "Merge Append",
                .hash_setop => "HashSetOp",
                .setop => "SetOp",
                .recursive_union => "Recursive Union",
                .project_set => "ProjectSet",
                .gather => "Gather",
            };
        }

        pub const Ref = struct { node: u16, plan: u16 };

        pub const Label = enum(u8) {
            index_cond,
            recheck_cond,
            filter,
            join_filter,
            hash_cond,
            merge_cond,
            sort_key,
            group_key,
            presorted_key,
            cache_key,
            one_time_filter,
            subplans_removed,
            run_condition,
            /// Grouping sets, one key line per set (a HashAggregate's sets,
            /// or a GroupAggregate sorting again for every set after the
            /// first): renderSets.
            hash_sets,
            sort_sets,

            fn text(self: Label) []const u8 {
                return switch (self) {
                    .index_cond => "Index Cond: ",
                    .recheck_cond => "Recheck Cond: ",
                    .filter => "Filter: ",
                    .join_filter => "Join Filter: ",
                    .hash_cond => "Hash Cond: ",
                    .merge_cond => "Merge Cond: ",
                    .sort_key => "Sort Key: ",
                    .group_key => "Group Key: ",
                    .presorted_key => "Presorted Key: ",
                    .cache_key => "Cache Key: ",
                    .one_time_filter => "One-Time Filter: ",
                    .subplans_removed => "Subplans Removed: ",
                    .run_condition => "Run Condition: ",
                    .hash_sets, .sort_sets => "",
                };
            }
        };

        /// A property line: a list of expressions (AND-ed quals, or comma
        /// separated keys with DESC / NULLS flags per position).
        pub const Prop = struct {
            label: Label,
            start: u16 = 0,
            len: u16 = 0,
            desc: u32 = 0,
            nulls_first: u32 = 0,
            count: u32 = 0,
            /// Qualify every column (join and upper nodes).
            prefix: bool = false,
            /// Keys that reference the input's output columns (OUTER_VAR):
            /// a non-Var output prints parenthesized (ruleutils get_variable).
            outer: bool = false,
        };

        pub const Out = struct {
            kind: Kind = .result,
            join: planner.JoinType = .inner,
            first: u16 = none,
            next: u16 = none,
            /// Scans: the table, index slot (pkey_index: the primary key)
            /// and refname.
            table: ?usize = null,
            index: u16 = none,
            backward: bool = false,
            name: u8 = 0xff,
            /// Scans: the FROM item scanned (quals print its columns bare).
            item_plan: u16 = none,
            item: u8 = 0xff,
            /// Set operation: 1 intersect, 2 except, +4 ALL.
            setop: u8 = 0,
            props: [max_props]Prop = undefined,
            prop_count: u8 = 0,
            /// The line printed before this child: "SubPlan n", "InitPlan n",
            /// "CTE name" (property indentation, then the child's arrow).
            caption: u8 = 0,
            caption_number: u16 = 0,
            caption_name: u8 = 0xff,
            rows: f64 = 1,
            width: f64 = 0,
            cost: planner.Cost = .{},
            binary_cache: bool = false,
            /// Subquery Scan: the parent block reads every column of the
            /// subquery (its tlist is the subquery's own, in order).
            full_tlist: bool = false,
            /// Family members whose columns this subtree's quals print by
            /// the member's refname (FamilyMember index, 0xff none).
            aliases: [4]u8 = @splat(0xff),
        };

        pub const pkey_index: u16 = 0xfffe;

        const Stat = struct {
            table: usize,
            column: u16,
            nd: f64 = planner.default_num_distinct,
            nd_default: bool = true,
            null_frac: f64 = 0,
            mcv: f64 = 0,
            correlation: f64 = 0,
            width: f64 = 0,
            analyzed: bool = false,
        };

        const TableInfo = struct {
            tuples: f64 = 0,
            pages: f64 = 0,
            live: f64 = 0,
            allvisfrac: f64 = 0,
            analyzed: bool = false,
            data_width: f64 = 0,
        };

        /// What a FROM item of a plan became in the current planner.
        const max_family = 128;
        const FamilyMember = struct {
            plan: u16,
            item: u8,
            slot: usize,
            root: usize,
            name: u8 = 0xff,
        };

        const Mapping = struct {
            rel: u8 = planner.no_rel,
            flattened: bool = false,
        };

        // ---- inputs ----
        tables: []const S.Table,
        stats: []const activity.TableStats,
        /// The statement's expression pool: equivalence classes add the
        /// `column = constant` quals they derive (EXPLAIN only; the
        /// statement does not run).
        pool: *A.Pool,
        plans: *const B.Plans,
        source: []const u8,
        snap: storage.Snapshot,
        params: planner.Params = .{},
        verbose: bool = false,
        /// VERBOSE: the top node and the plan whose select list it returns.
        verbose_node: u16 = none,
        verbose_plan: u16 = none,
        /// User composite types (a named row type's fields decide its
        /// hashability for set operations).
        composite_types: ?*const catalog_objects.Objects(config) = null,

        // ---- output tree ----
        minmax: [8]MinMax = undefined,
        minmax_count: u8 = 0,
        outs: [max_out]Out = undefined,
        out_count: u16 = 0,
        refs: [max_refs]Ref = undefined,
        ref_count: u16 = 0,
        names: [max_names]V.Name = undefined,
        name_count: u8 = 0,
        /// refname of FROM item `s` of plan `p` (names index).
        refname: [max_plans][max_items]u8 = @splat(@splat(0xff)),
        parent: [max_plans]u16 = @splat(none),
        map: [max_plans][max_items]Mapping = @splat(@splat(.{})),
        /// Results of planned blocks (child plans planned before parents).
        planned: [max_plans]u16 = @splat(none),
        /// Blocks being planned (bit per plan id): a recursive CTE's
        /// self-reference (through an inlined CTE) leads back to its own
        /// union, which must not be planned again inside itself.
        planning: u64 = 0,
        subplan_number: [max_plans]u16 = @splat(0),
        next_subplan: u16 = 1,
        stat_cache: [max_stats]Stat = undefined,
        stat_count: u8 = 0,
        info_cache: [16]struct { table: usize, info: TableInfo } = undefined,
        info_count: u8 = 0,
        rtable_size: u16 = 0,
        failed: bool = false,
        semi_inner: [planner.max_clauses]Ref = @splat(.{ .node = none, .plan = none }),
        pulled_up: [max_plans]bool = @splat(false),
        deparse_depth: u16 = 0,
        /// A pulled-up EXISTS: its select list and GROUP BY are dropped
        /// (simplify_EXISTS_query), so they read no columns.
        exists_pulled: [max_plans]bool = @splat(false),
        sub_out: [max_plans]u16 = @splat(none),
        sub_init: [max_plans]bool = @splat(false),
        sub_seen: [max_plans]bool = @splat(false),
        sub_shown: [max_plans]bool = @splat(false),
        sub_block: [max_plans]u16 = @splat(none),
        sub_parent: [max_plans]u16 = @splat(none),
        block_top: [max_plans]u16 = @splat(none),
        /// While printing a scan's quals: its FROM item.
        local_plan: u16 = none,
        local_item: u8 = 0xff,
        /// Members of partitioned / inheritance families (appendrels), in
        /// PostgreSQL's order, each with its child refname.
        fam: [max_family]FamilyMember = undefined,
        fam_count: u16 = 0,
        /// While printing: the members a node's quals name (partitionwise
        /// joins print t1_1.a for the family t1).
        alias_stack: [16]u8 = undefined,
        alias_depth: u8 = 0,
        /// FROM items (bit per item of each plan) whose Subquery Scan
        /// setrefs.c removed as trivial: their columns print as the
        /// subquery's output expressions.
        sub_removed: [max_plans]u32 = @splat(0),
        /// Nodes removeTrivialScans visited (a shared subtree, such as an
        /// inlined CTE, is walked once).
        trivial_seen: std.StaticBitSet(max_out) = .empty,

        fn plan(self: *const Self, id: u16) *const B.Plan {
            return &self.plans.items[id];
        }

        /// The block's WHERE as written: a decorrelated block keeps it in
        /// decor.where (the bound WHERE lost its correlation conjuncts).
        fn whereOf(p: *const B.Plan) u16 {
            if (p.decor.count != 0 and p.decor.where != none) return p.decor.where;
            return p.where;
        }

        /// GROUP BY keys as written (without a decorrelated block's keys).
        fn keysOf(p: *const B.Plan) []const u16 {
            var count = p.key_count;
            if (p.decor.count != 0 and count >= p.decor.count) count -= p.decor.count;
            return p.keys[0..count];
        }

        fn nd(self: *const Self, id: u16) *const ast.Node {
            return &self.pool.nodes[id];
        }

        fn newOut(self: *Self, out: Out) Error!u16 {
            if (self.out_count == max_out) return error.StatementTooComplex;
            self.outs[self.out_count] = out;
            self.out_count += 1;
            return self.out_count - 1;
        }

        fn addChild(self: *Self, parent_id: u16, child: u16) void {
            const p = &self.outs[parent_id];
            if (p.first == none) {
                p.first = child;
                return;
            }
            var at = p.first;
            while (self.outs[at].next != none) at = self.outs[at].next;
            self.outs[at].next = child;
        }

        fn wrap(self: *Self, kind: Kind, child: u16, rows: f64, width: f64, cost: planner.Cost) Error!u16 {
            const id = try self.newOut(.{ .kind = kind, .rows = rows, .width = width, .cost = cost });
            self.outs[id].first = child;
            return id;
        }

        fn addProp(self: *Self, out: u16, prop: Prop) void {
            const o = &self.outs[out];
            if (o.prop_count == max_props) return;
            o.props[o.prop_count] = prop;
            o.prop_count += 1;
        }

        fn pushRef(self: *Self, ref: Ref) Error!void {
            if (self.ref_count == max_refs) return error.StatementTooComplex;
            self.refs[self.ref_count] = ref;
            self.ref_count += 1;
        }

        /// A property over `list` (refs pushed by the caller from `start`).
        fn propFrom(self: *Self, out: u16, label: Label, start: u16, prefix: bool) void {
            if (self.ref_count == start) return;
            self.addProp(out, .{ .label = label, .start = start, .len = self.ref_count - start, .prefix = prefix });
        }

        fn internName(self: *Self, text: []const u8) u8 {
            if (self.name_count == max_names) return 0xff;
            var name: V.Name = .{};
            const length = @min(text.len, name.bytes.len);
            @memcpy(name.bytes[0..length], text[0..length]);
            name.len = length;
            self.names[self.name_count] = name;
            self.name_count += 1;
            return self.name_count - 1;
        }

        fn nameUsed(self: *const Self, text: []const u8) bool {
            for (self.names[0..self.name_count]) |*name| if (std.mem.eql(u8, name.slice(), text)) return true;
            return false;
        }

        /// A unique refname: `base`, else base_1, base_2 ...
        fn uniqueName(self: *Self, base: []const u8) u8 {
            if (!self.nameUsed(base)) return self.internName(base);
            var n: usize = 1;
            while (n < 1000) : (n += 1) {
                var buffer: [96]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{s}_{d}", .{ base[0..@min(base.len, 80)], n }) catch return 0xff;
                if (!self.nameUsed(text)) return self.internName(text);
            }
            return 0xff;
        }

        fn decodeIdent(self: *const Self, id: ast.Ident, out: *V.Name) void {
            out.* = .{};
            const length = @min(id.len, out.bytes.len);
            if (id.quoted) {
                var buffer: [512]u8 = undefined;
                if (id.len > buffer.len) return;
                lexer.decodeQuotedIdentifier(self.source, .{ .start = id.span.start, .end = id.span.start + id.span.len, .len = id.len }, &buffer);
                @memcpy(out.bytes[0..length], buffer[0..length]);
            } else for (id.span.slice(self.source)[0..length], 0..) |c, index| out.bytes[index] = types.lower(c);
            out.len = length;
        }

        /// The FROM item's syntactic alias, when the block is known.
        fn itemAlias(self: *const Self, plan_id: u16, item: usize, out: *V.Name) bool {
            const p = self.plan(plan_id);
            if (p.block == none or p.block >= self.pool.queries.len) return false;
            const q = &self.pool.queries[p.block];
            if (q.item_count != p.source_count or item >= q.item_count) return false;
            const it = &q.items[item];
            if (it.alias) |alias| {
                self.decodeIdent(alias, out);
                return true;
            }
            if (it.query == none and it.name.len != 0) {
                self.decodeIdent(it.name, out);
                return out.len != 0;
            }
            return false;
        }

        fn itemHasAlias(self: *const Self, plan_id: u16, item: usize) bool {
            const p = self.plan(plan_id);
            if (p.block == none or p.block >= self.pool.queries.len) return false;
            const q = &self.pool.queries[p.block];
            if (q.item_count != p.source_count or item >= q.item_count) return false;
            return q.items[item].alias != null;
        }

        /// select_rtable_names_for_explain: every FROM item of every block,
        /// breadth first from the root, gets a name unique in the statement.
        fn assignNames(self: *Self, root: u16) void {
            var queue: [max_plans]u16 = undefined;
            var head: usize = 0;
            var tail: usize = 0;
            queue[tail] = root;
            tail += 1;
            var seen: [max_plans]bool = @splat(false);
            if (root < max_plans) seen[root] = true;
            while (head < tail) {
                const id = queue[head];
                head += 1;
                const p = self.plan(id);
                if (p.set_op != .none) {
                    for ([_]u16{ p.left, p.right }) |child| if (child != none and child < max_plans and !seen[child]) {
                        // Each leaf is a "*SELECT* n" range table entry.
                        if (self.plan(child).set_op == .none) self.rtable_size += 1;
                        seen[child] = true;
                        self.parent[child] = id;
                        if (tail < max_plans) {
                            queue[tail] = child;
                            tail += 1;
                        }
                    };
                    continue;
                }
                for (p.sources[0..@min(p.source_count, max_items)], 0..) |*s, item| {
                    var name: V.Name = .{};
                    var base: []const u8 = "";
                    if (s.table) |t| {
                        base = self.tables[t].name.slice();
                        if (self.itemAlias(id, item, &name)) base = name.slice();
                    } else if (s.cte != B.no_cte) {
                        base = self.plans.ctes[s.cte].name.slice();
                        if (self.itemAlias(id, item, &name)) base = name.slice();
                    } else if (s.plan != none) {
                        const child = self.plan(s.plan);
                        if (self.itemHasAlias(id, item) and self.itemAlias(id, item, &name)) {
                            base = name.slice();
                        } else if (child.values != none) {
                            base = "*VALUES*";
                        } else if (child.function != none) {
                            base = self.functionName(child.function);
                            if (self.itemAlias(id, item, &name)) base = name.slice();
                        } else if (self.itemAlias(id, item, &name)) {
                            base = name.slice();
                        } else base = "unnamed_subquery";
                    } else if (s.view) |view| {
                        base = @tagName(view);
                    } else base = "?";
                    if (id < max_plans and item < max_items) self.refname[id][item] = self.uniqueName(base);
                    self.rtable_size += 1;
                    if (s.plan != none and s.plan < max_plans and !seen[s.plan]) {
                        seen[s.plan] = true;
                        self.parent[s.plan] = id;
                        if (tail < max_plans) {
                            queue[tail] = s.plan;
                            tail += 1;
                        }
                    }
                }
                // Sublink blocks: their parent for correlation levels.
                self.sublinkParents(id, &seen, &queue, &tail);
            }
            // Child relations come last in the range table.
            for (0..@min(self.plans.len, max_plans)) |id| {
                const p = self.plan(@intCast(id));
                if (p.set_op != .none) continue;
                for (p.sources[0..@min(p.source_count, max_items)], 0..) |*s, item| {
                    if (!s.family or s.plan == none) continue;
                    self.nameFamily(@intCast(id), @intCast(item), s.plan);
                }
            }
        }

        // ---- families (appendrels) ----------------------------------------------

        fn familyLeaves(self: *const Self, plan_id: u16, out: []usize, count: *usize) void {
            if (plan_id == none or plan_id >= self.plans.len) return;
            const p = self.plan(plan_id);
            if (p.set_op != .none) {
                self.familyLeaves(p.left, out, count);
                self.familyLeaves(p.right, out, count);
                return;
            }
            if (p.source_count != 1) return;
            const t = p.sources[0].table orelse return;
            if (count.* == out.len) return;
            out[count.*] = t;
            count.* += 1;
        }

        fn slotOfOid(self: *const Self, oid: u32) ?usize {
            if (oid == 0) return null;
            for (self.tables, 0..) |*table, slot| if (table.live and table.oid == oid) return slot;
            return null;
        }

        fn descends(self: *const Self, slot: usize, ancestor: usize) bool {
            var at = slot;
            var depth: usize = 0;
            while (depth < 32) : (depth += 1) {
                if (at == ancestor) return true;
                at = self.slotOfOid(self.tables[at].parent) orelse return false;
            }
            return false;
        }

        /// The member of `root`'s family directly under it on `slot`'s path.
        fn topMember(self: *const Self, slot: usize, root: usize) usize {
            var at = slot;
            var depth: usize = 0;
            while (depth < 32) : (depth += 1) {
                const above = self.slotOfOid(self.tables[at].parent) orelse return at;
                if (above == root) return at;
                at = above;
            }
            return at;
        }

        fn cellInt(cell: *const V.Cell) ?i64 {
            return switch (cell.*) {
                .integer => |v| v,
                .date => |v| v,
                else => null,
            };
        }

        /// The partition key's only column (a single-column key), or null
        /// for multi-column and expression keys (#461's partition keys).
        fn singleKeyColumn(part: *const S.Partition) ?u16 {
            if (part.key_count != 1 or part.keys[0] == S.expression_key) return null;
            return @intCast(part.keys[0]);
        }

        /// A single-column RANGE bound's lower and upper integer values
        /// (null: MINVALUE / MAXVALUE or not an integer).
        fn rangeInts(part: *const S.Partition) struct { lo: ?i64, hi: ?i64 } {
            if (part.bound != .range or part.count != 2) return .{ .lo = null, .hi = null };
            var datums: [2]V.Cell = undefined;
            _ = part.values(&datums);
            return .{
                .lo = if (part.kinds[0] != 0) null else cellInt(&datums[0]),
                .hi = if (part.kinds[1] != 0) null else cellInt(&datums[1]),
            };
        }

        /// A partition's sort position: its range's lower bound, its list's
        /// least value, its hash remainder; the default partition last.
        fn boundKey(self: *const Self, slot: usize) i64 {
            const part = &self.tables[slot].partition;
            switch (part.bound) {
                .range => {
                    if (part.kinds[0] == 1) return std.math.minInt(i64);
                    return cellInt(&part.value(0)) orelse 0;
                },
                .list => {
                    var least: i64 = std.math.maxInt(i64) - 1;
                    var datums: [S.partition_values]V.Cell = undefined;
                    const n = part.values(&datums);
                    for (datums[0..n]) |*v| {
                        if (cellInt(v)) |x| least = @min(least, x);
                    }
                    return least;
                },
                .hash => return part.remainder,
                .default => return std.math.maxInt(i64),
                .none => return 0,
            }
        }

        const LeafOrder = struct {
            explain: *const Self,
            root: usize,
            fn less(context: LeafOrder, a: usize, b: usize) bool {
                const e = context.explain;
                const ta = e.topMember(a, context.root);
                const tb = e.topMember(b, context.root);
                const ka = e.boundKey(ta);
                const kb = e.boundKey(tb);
                if (ka != kb) return ka < kb;
                if (ta != tb) return e.tables[ta].oid < e.tables[tb].oid;
                const la = e.boundKey(a);
                const lb = e.boundKey(b);
                if (la != lb) return la < lb;
                return e.tables[a].oid < e.tables[b].oid;
            }
        };

        fn nameFamily(self: *Self, plan_id: u16, item: u8, union_plan: u16) void {
            var leaves: [64]usize = undefined;
            var count: usize = 0;
            self.familyLeaves(union_plan, &leaves, &count);
            if (count == 0) return;
            // The root: the lowest ancestor of the first leaf every leaf
            // descends from (the leaf's parent for a lone partition).
            var root = leaves[0];
            var depth: usize = 0;
            while (depth < 32) : (depth += 1) {
                var all = count > 1 or self.tables[root].relkind == 'p';
                if (count > 1) for (leaves[0..count]) |leaf| {
                    if (!self.descends(leaf, root)) all = false;
                };
                if (all and (count > 1 or root != leaves[0])) break;
                root = self.slotOfOid(self.tables[root].parent) orelse break;
            }
            if (self.tables[root].relkind == 'p') {
                std.mem.sort(usize, leaves[0..count], LeafOrder{ .explain = self, .root = root }, LeafOrder.less);
            }
            const parent_name = self.refname[plan_id][item];
            var base: V.Name = .{};
            if (parent_name != 0xff) {
                const text = self.names[parent_name].slice();
                @memcpy(base.bytes[0..text.len], text);
                base.len = text.len;
            }
            for (leaves[0..count]) |leaf| {
                if (self.fam_count == max_family) return;
                self.fam[self.fam_count] = .{ .plan = plan_id, .item = item, .slot = leaf, .root = root, .name = self.uniqueName(base.slice()) };
                self.fam_count += 1;
            }
        }

        /// The appendrel's members: pruned, sized, their indexes matched.
        fn finishFamily(self: *Self, js: *JoinState, r: u8) Error!void {
            const rel = &js.planner.rels[r];
            const plan_id = js.rel_plan[r];
            const item = js.rel_item[r];
            rel.first_member = js.planner.member_total;
            rel.member_count = 0;
            var tuples: f64 = 0;
            var scheme: u32 = 0;
            var single_level = true;
            var root: usize = 0;
            var any = false;
            for (self.fam[0..self.fam_count], 0..) |*fm, fi| {
                if (fm.plan != plan_id or fm.item != item) continue;
                root = fm.root;
                any = true;
                const top = self.topMember(fm.slot, fm.root);
                if (top != fm.slot) single_level = false;
                const part = &self.tables[fm.slot].partition;
                scheme = scheme *% 31 +% @as(u32, @intFromEnum(part.bound)) *% 7 +% @as(u32, @truncate(@as(u64, @bitCast(self.boundKey(fm.slot)))));
                // The expansion holds only the partitions the executor
                // scans (Database.pruneFamily): every member here is read.
                const ti = self.tableInfo(fm.slot);
                const table = &self.tables[fm.slot];
                var width: f64 = 0;
                for (0..table.column_count) |c| if (js.used[r] & (@as(u64, 1) << @intCast(@min(c, 63))) != 0) {
                    width += self.columnStat(fm.slot, @intCast(c)).width;
                };
                const saved = rel.*;
                rel.kind = .table;
                rel.tuples = ti.tuples;
                rel.pages = ti.pages;
                rel.allvisfrac = ti.allvisfrac;
                rel.width = width;
                rel.index_count = 0;
                try self.matchIndexes(js, r, fm.slot);
                var member = rel.*;
                rel.* = saved;
                member.member_id = @intCast(fi);
                member.member_count = 0;
                tuples += member.tuples * member.sel;
                if (rel.member_count == 0) rel.width = member.width;
                _ = js.planner.addMember(member) orelse return error.StatementTooComplex;
                rel.member_count += 1;
            }
            rel.tuples = tuples;
            rel.sel = 1;
            if (any and single_level and self.tables[root].relkind == 'p' and self.tables[root].partition.strategy != .none) {
                if (singleKeyColumn(&self.tables[root].partition)) |column| {
                    rel.scheme = scheme | 1;
                    rel.part_col = column;
                }
            }
        }

        fn sublinkParents(self: *Self, id: u16, seen: *[max_plans]bool, queue: *[max_plans]u16, tail: *usize) void {
            const p = self.plan(id);
            var roots: [8]u16 = .{ whereOf(p), p.having, none, none, none, none, none, none };
            var count: usize = 2;
            for (p.sources[0..p.source_count]) |*s| if (s.on != none and count < roots.len) {
                roots[count] = s.on;
                count += 1;
            };
            for (roots[0..count]) |r| self.collectSublinks(r, id, seen, queue, tail);
            for (p.targets[0..@min(p.targets.len, p.width)]) |t| self.collectSublinks(t, id, seen, queue, tail);
        }

        fn collectSublinks(self: *Self, root: u16, id: u16, seen: *[max_plans]bool, queue: *[max_plans]u16, tail: *usize) void {
            if (root == none or root >= self.pool.len) return;
            const n = self.nd(root);
            switch (n.kind) {
                .scalar_subquery, .exists_subquery, .in_subquery => {
                    const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
                    if (child < self.plans.len and child < max_plans and !seen[child]) {
                        seen[child] = true;
                        self.parent[child] = id;
                        if (tail.* < max_plans) {
                            queue[tail.*] = child;
                            tail.* += 1;
                        }
                    }
                },
                else => {},
            }
            if (n.kind != .column) {
                self.collectSublinks(n.a, id, seen, queue, tail);
                self.collectSublinks(n.b, id, seen, queue, tail);
                self.collectSublinks(n.c, id, seen, queue, tail);
            }
            self.collectSublinks(n.next, id, seen, queue, tail);
        }

        fn functionName(self: *const Self, call: u16) []const u8 {
            if (call == none) return "function";
            const n = self.nd(call);
            if (n.name.len != 0 and !n.name.quoted) {
                const text = n.name.span.slice(self.source);
                if (text.len != 0) return text;
            }
            return @tagName(n.func);
        }

        // ---- table statistics --------------------------------------------------

        fn tableStat(self: *const Self, t: usize) ?*const activity.TableStats {
            if (t >= self.stats.len) return null;
            const s = &self.stats[t];
            if (s.oid != self.tables[t].oid) return null;
            return s;
        }

        fn typeWidth(column: *const V.Column) f64 {
            const type_info = types.typeInfo(column.data_type);
            if (type_info.len > 0) return @floatFromInt(type_info.len);
            // get_typavgwidth: bounded varchar / char use their typmod.
            if (column.typmod > 4 and (column.data_type == .varchar or column.data_type == .bpchar)) {
                const max: f64 = @floatFromInt(column.typmod - 4);
                if (max <= 32) return max + 1;
                return 32 + (max - 32) / 2 + 1;
            }
            return 32;
        }

        fn cellWidth(cell: *const V.Cell, column: *const V.Column) f64 {
            const type_info = types.typeInfo(column.data_type);
            if (type_info.len > 0) return @floatFromInt(type_info.len);
            const bytes: usize = switch (cell.*) {
                .null_value => return 0,
                .text, .bpchar, .jsonb, .bytea, .xml, .array, .range => |t| t.slice().len,
                else => 12,
            };
            return @as(f64, @floatFromInt(bytes)) + @as(f64, if (bytes < 127) 1 else 4);
        }

        fn tableInfo(self: *Self, t: usize) TableInfo {
            for (self.info_cache[0..self.info_count]) |*entry| if (entry.table == t) return entry.info;
            const table = &self.tables[t];
            var result: TableInfo = .{};
            var rows: f64 = 0;
            var bytes: f64 = 0;
            var scratch: S.VersionRowScratch = undefined;
            var row: usize = 0;
            const count = table.column_count;
            while (row < table.row_high) : (row += 1) {
                const version = S.visibleAt(table, row, self.snap) orelse continue;
                const values = S.versionValues(table, version, &scratch);
                rows += 1;
                var tuple: f64 = 0;
                var nulls = false;
                for (0..@min(count, values.len)) |c| {
                    if (values[c] == .null_value) nulls = true;
                    tuple += cellWidth(&values[c], &table.columns[c]);
                }
                const header: f64 = if (nulls) planner.maxAlign(23 + @as(f64, @floatFromInt((count + 7) / 8))) else planner.heap_tuple_header;
                bytes += planner.maxAlign(header + tuple);
            }
            var data_width: f64 = 0;
            for (table.columns[0..count]) |*column| data_width += typeWidth(column);
            const avg = if (rows > 0) bytes / rows else 0;
            const real_pages = planner.heapPages(rows, avg);
            const st = self.tableStat(t);
            const vacuumed = if (st) |s| s.vacuum_count > 0 else false;
            const analyzed = if (st) |s| s.analyze_count > 0 and table.relkind != 'p' else false;
            var has_stats = vacuumed or analyzed;
            if (!has_stats) {
                // CREATE INDEX on a filled table sets reltuples too.
                for (table.indexes[0..table.index_count]) |*index| if (!index.unique and rows > 0) {
                    has_stats = true;
                };
            }
            const est = planner.estimateRelSize(real_pages, if (has_stats) rows else -1, if (has_stats) real_pages else 0, data_width, false);
            result.tuples = est.tuples;
            result.pages = est.pages;
            result.live = rows;
            result.analyzed = analyzed;
            result.data_width = data_width;
            if (vacuumed) {
                const modified = if (st) |s| s.ins_since_vacuum != 0 else false;
                result.allvisfrac = if (modified) 0 else 1;
            }
            if (self.info_count < self.info_cache.len) {
                self.info_cache[self.info_count] = .{ .table = t, .info = result };
                self.info_count += 1;
            }
            return result;
        }

        /// Column statistics (pg_statistic) of an analyzed table, or the
        /// defaults get_variable_numdistinct uses.
        fn columnStat(self: *Self, t: usize, column: u16) Stat {
            for (self.stat_cache[0..self.stat_count]) |*entry| if (entry.table == t and entry.column == column) return entry.*;
            const table = &self.tables[t];
            const ti = self.tableInfo(t);
            var stat: Stat = .{ .table = t, .column = column };
            if (column < table.column_count) stat.width = typeWidth(&table.columns[column]);
            const unique = self.columnUnique(t, column);
            if (column < table.column_count and table.columns[column].data_type == .boolean) {
                stat.nd = 2;
                stat.nd_default = false;
            }
            if (ti.analyzed and column < table.column_count) {
                self.analyzeColumn(t, column, &stat);
            } else if (unique) {
                stat.nd = planner.clampRows(ti.tuples);
                stat.nd_default = false;
            } else if (stat.nd_default and ti.tuples < planner.default_num_distinct) {
                stat.nd = planner.clampRows(ti.tuples);
                stat.nd_default = false;
            }
            if (unique) {
                stat.nd = planner.clampRows(ti.tuples * (1 - stat.null_frac));
                stat.nd_default = false;
                stat.mcv = 0;
            }
            if (self.stat_count < max_stats) {
                self.stat_cache[self.stat_count] = stat;
                self.stat_count += 1;
            }
            return stat;
        }

        noinline fn analyzeColumn(self: *Self, t: usize, column: u16, stat: *Stat) void {
            const table = &self.tables[t];
            var bits: [1 << 13]u64 = @splat(0);
            const m: f64 = @floatFromInt(bits.len * 64);
            var scratch: S.VersionRowScratch = undefined;
            var rows: f64 = 0;
            var nulls: f64 = 0;
            var width: f64 = 0;
            var sx: f64 = 0;
            var sy: f64 = 0;
            var sxx: f64 = 0;
            var syy: f64 = 0;
            var sxy: f64 = 0;
            var numeric = true;
            var row: usize = 0;
            var previous: ?V.Cell = null;
            var runs: f64 = 0;
            defer _ = &runs;
            var longest: f64 = 0;
            var run: f64 = 0;
            while (row < table.row_high) : (row += 1) {
                const version = S.visibleAt(table, row, self.snap) orelse continue;
                const values = S.versionValues(table, version, &scratch);
                if (column >= values.len) continue;
                const cell = values[column];
                rows += 1;
                if (cell == .null_value) {
                    nulls += 1;
                    continue;
                }
                width += cellWidth(&cell, &table.columns[column]);
                const h = V.hash(&cell);
                const slot = h % (bits.len * 64);
                bits[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
                const y: f64 = switch (cell) {
                    .integer => |v| @floatFromInt(v),
                    .float8 => |v| v,
                    .float4 => |v| v,
                    .date => |v| @floatFromInt(v),
                    .timestamp, .timestamptz => |v| @floatFromInt(v),
                    else => blk: {
                        numeric = false;
                        break :blk 0;
                    },
                };
                const x = rows;
                sx += x;
                sy += y;
                sxx += x * x;
                syy += y * y;
                sxy += x * y;
                if (previous) |prev| {
                    if (V.compare(&prev, &cell) == 0) run += 1 else {
                        runs += 1;
                        run = 1;
                    }
                } else run = 1;
                if (run > longest) longest = run;
                previous = cell;
            }
            var set: f64 = 0;
            for (bits) |word| set += @floatFromInt(@popCount(word));
            const nonnull = rows - nulls;
            if (nonnull > 0) {
                const zero = m - set;
                var distinct = if (zero > 0) -m * @log(zero / m) else nonnull;
                if (distinct > nonnull) distinct = nonnull;
                if (set == nonnull) distinct = nonnull;
                stat.nd = planner.clampRows(@round(distinct));
                stat.nd_default = false;
                stat.width = width / nonnull;
                // The most common value's frequency, uniform unless runs
                // show a heavier value.
                stat.mcv = if (stat.nd < nonnull) 1.0 / stat.nd else 0;
            }
            if (rows > 0) stat.null_frac = nulls / rows;
            stat.analyzed = true;
            if (numeric and nonnull > 1) {
                const n = nonnull;
                const cov = sxy - sx * sy / n;
                const vx = sxx - sx * sx / n;
                const vy = syy - sy * sy / n;
                if (vx > 0 and vy > 0) stat.correlation = cov / @sqrt(vx * vy);
            }
        }

        fn columnUnique(self: *const Self, t: usize, column: u16) bool {
            const table = &self.tables[t];
            if (table.primary_column) |pk| if (pk == column) return true;
            for (table.indexes[0..table.index_count]) |*index| {
                if (index.enforced() and index.key_count == 1 and index.keys[0] == column and index.expressions.len == 0 and index.predicate.len == 0 and !index.imageKeys()) return true;
            }
            return false;
        }

        // ---- expressions -------------------------------------------------------

        /// The plan `levels` blocks above `plan_id`.
        fn up(self: *const Self, plan_id: u16, levels: u8) u16 {
            var at = plan_id;
            var left = levels;
            while (left > 0) : (left -= 1) {
                if (at >= max_plans) return none;
                at = self.parent[at];
                if (at == none) return none;
            }
            return at;
        }

        /// The planner relations an expression references (resolving
        /// pulled-up subqueries); `outer` collects references to enclosing
        /// blocks (params).
        fn relsOf(self: *const Self, plan_id: u16, root: u16, depth: u8) planner.Set {
            return self.relsOfAt(plan_id, root, depth, 0);
        }

        /// relsOf; `hops` counts flattened subquery columns followed (a
        /// lateral reference cycle stops there).
        fn relsOfAt(self: *const Self, plan_id: u16, root: u16, depth: u8, hops: u8) planner.Set {
            if (root == none or root >= self.pool.len or plan_id == none or hops > 32) return 0;
            const n = self.nd(root);
            switch (n.kind) {
                .column => {
                    // `plan_id` is the block the expression is in; a column
                    // `level` blocks up belongs to that block.
                    if (n.level < depth) return 0;
                    const scope = self.up(plan_id, n.level);
                    if (scope == none or scope >= max_plans) return 0;
                    return self.columnRelsAt(scope, n.relation, n.column, hops);
                },
                .scalar_subquery, .exists_subquery, .in_subquery => {
                    var set: planner.Set = 0;
                    if (n.kind == .in_subquery) set |= self.relsOf(plan_id, n.a, depth);
                    const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
                    if (child < self.plans.len) set |= self.outerRefsOf(child, depth + 1);
                    return set;
                },
                else => {},
            }
            var set = self.relsOfAt(plan_id, n.a, depth, hops) | self.relsOfAt(plan_id, n.b, depth, hops) | self.relsOfAt(plan_id, n.c, depth, hops);
            if (n.kind == .in_list or n.kind == .function or n.kind == .coalesce or n.kind == .row_constructor) {
                // Every list member after the first (a / b are walked above).
                for ([_]u16{ n.a, n.b }) |head| {
                    var item = head;
                    if (item != none) item = self.nd(item).next;
                    while (item != none) : (item = self.nd(item).next) set |= self.relsOfAt(plan_id, item, depth, hops);
                }
            }
            return set;
        }

        /// References a child block makes to blocks above `depth` levels.
        fn outerRefsOf(self: *const Self, child: u16, depth: u8) planner.Set {
            const p = self.plan(child);
            var set: planner.Set = 0;
            if (p.set_op != .none) {
                if (p.left != none) set |= self.outerRefsOf(p.left, depth);
                if (p.right != none) set |= self.outerRefsOf(p.right, depth);
                return set;
            }
            set |= self.relsOf(child, whereOf(p), depth);
            set |= self.relsOf(child, p.having, depth);
            for (p.sources[0..p.source_count]) |*s| {
                set |= self.relsOf(child, s.on, depth);
                if (s.plan != none and s.plan < self.plans.len) set |= self.outerRefsOf(s.plan, depth + 1);
            }
            for (p.targets[0..@min(p.targets.len, p.width)]) |t| set |= self.relsOf(child, t, depth);
            return set;
        }

        fn columnRels(self: *const Self, scope: u16, relation: u8, column: u16) planner.Set {
            return self.columnRelsAt(scope, relation, column, 0);
        }

        fn columnRelsAt(self: *const Self, scope: u16, relation: u8, column: u16, hops: u8) planner.Set {
            const p = self.plan(scope);
            if (relation == group_relation) {
                if (column < p.key_count) return self.relsOfAt(scope, p.keys[column], 0, hops + 1);
                return 0;
            }
            if (relation >= p.source_count or relation >= max_items) return 0;
            const m = self.map[scope][relation];
            if (m.flattened) {
                const s = &p.sources[relation];
                const child = self.plan(s.plan);
                if (column < child.targets.len) return self.relsOfAt(s.plan, child.targets[column], 0, hops + 1);
                return 0;
            }
            if (m.rel == planner.no_rel) return 0;
            return planner.bit(m.rel);
        }

        /// The base column a plain column reference resolves to.
        const BaseColumn = struct { rel: u8, table: ?usize, column: u16, plan: u16 = none, item: u8 = 0xff };

        fn baseColumn(self: *const Self, plan_id: u16, root: u16) ?BaseColumn {
            return self.baseColumnAt(plan_id, root, 0);
        }

        fn baseColumnAt(self: *const Self, plan_id: u16, root: u16, hops: u8) ?BaseColumn {
            if (root == none or hops > 32) return null;
            const n = self.nd(root);
            if (n.kind == .cast and n.distinct) return self.baseColumnAt(plan_id, n.a, hops + 1);
            if (n.kind != .column) return null;
            const scope = self.up(plan_id, n.level);
            if (scope == none or scope >= max_plans) return null;
            const p = self.plan(scope);
            if (n.relation >= p.source_count or n.relation >= max_items) return null;
            const m = self.map[scope][n.relation];
            const s = &p.sources[n.relation];
            if (m.flattened) {
                const child = self.plan(s.plan);
                if (n.column >= child.targets.len) return null;
                return self.baseColumnAt(s.plan, child.targets[n.column], hops + 1);
            }
            if (m.rel == planner.no_rel) return null;
            return .{ .rel = m.rel, .table = s.table, .column = n.column, .plan = scope, .item = n.relation };
        }

        // ---- selectivity ---------------------------------------------------------

        fn isConst(self: *const Self, root: u16) bool {
            if (root == none) return false;
            const n = self.nd(root);
            return switch (n.kind) {
                .int_literal, .text_literal, .decimal_literal, .bool_literal, .null_literal, .param => true,
                .cast, .unary => self.isConst(n.a),
                else => n.constant,
            };
        }

        /// clause_selectivity for a restriction or join clause.
        fn clauseSel(self: *Self, plan_id: u16, root: u16) f64 {
            if (root == none) return 1;
            const n = self.nd(root);
            switch (n.kind) {
                .and_op => return self.clauseSel(plan_id, n.a) * self.clauseSel(plan_id, n.b),
                .or_op => {
                    const a = self.clauseSel(plan_id, n.a);
                    const b = self.clauseSel(plan_id, n.b);
                    return a + b - a * b;
                },
                .not_op => return 1.0 - self.clauseSel(plan_id, n.a),
                .bool_literal => return if (n.boolean) 1.0 else 0.0,
                .test_op => {
                    const col = self.baseColumn(plan_id, n.a);
                    var null_frac: f64 = planner.default_unk_sel;
                    var known = false;
                    if (col) |c| if (c.table) |t| {
                        const st = self.columnStat(t, c.column);
                        if (st.analyzed) {
                            null_frac = st.null_frac;
                            known = true;
                        }
                    };
                    return switch (n.test_kind) {
                        .is_null => if (known) null_frac else planner.default_unk_sel,
                        .is_not_null => if (known) 1.0 - null_frac else planner.default_not_unk_sel,
                        .is_true, .is_not_false => 0.5,
                        else => 0.5,
                    };
                },
                .binary => return self.opSel(plan_id, n),
                .like => return if (n.negated) 1.0 - planner.default_match_sel else planner.default_match_sel,
                .in_list => {
                    var sel: f64 = 0;
                    var item = n.b;
                    while (item != none) : (item = self.nd(item).next) sel += self.eqSel(plan_id, n.a, item);
                    sel = planner.clampSel(sel);
                    return if (n.negated) 1.0 - sel else sel;
                },
                .column => return planner.default_bool_sel,
                .between => {
                    return planner.default_range_ineq_sel;
                },
                .exists_subquery, .in_subquery => return 0.5,
                else => return planner.default_bool_sel,
            }
        }

        fn opSel(self: *Self, plan_id: u16, n: *const ast.Node) f64 {
            return switch (n.op) {
                .eq => if (self.isConst(n.b) or self.isConst(n.a)) self.eqSel(plan_id, n.a, n.b) else self.joinEqSel(plan_id, n.a, n.b),
                .ne => 1.0 - (if (self.isConst(n.b) or self.isConst(n.a)) self.eqSel(plan_id, n.a, n.b) else self.joinEqSel(plan_id, n.a, n.b)),
                .lt, .le, .gt, .ge => self.ineqSel(plan_id, n),
                .is_distinct => 1.0 - self.eqSel(plan_id, n.a, n.b),
                .is_not_distinct => self.eqSel(plan_id, n.a, n.b),
                .regex_match => if (n.negated) 1.0 - planner.default_match_sel else planner.default_match_sel,
                else => planner.default_ineq_sel,
            };
        }

        /// A literal as a cell comparable with a column of `ty`.
        fn literalCell(self: *const Self, root: u16, column: *const V.Column, buffer: []u8) ?V.Cell {
            var id = root;
            var n = self.nd(id);
            if (n.kind == .cast) {
                id = n.a;
                n = self.nd(id);
            }
            switch (n.kind) {
                .int_literal => return switch (column.data_type) {
                    .integer, .integer32, .smallint => V.Cell{ .integer = n.integer },
                    .double => V.Cell{ .float8 = @floatFromInt(n.integer) },
                    .real => V.Cell{ .float4 = @floatFromInt(n.integer) },
                    else => null,
                },
                .unary => {
                    if (n.op == .neg) {
                        const inner = self.nd(n.a);
                        if (inner.kind == .int_literal) return switch (column.data_type) {
                            .integer, .integer32, .smallint => V.Cell{ .integer = -inner.integer },
                            else => null,
                        };
                    }
                    return null;
                },
                .text_literal => {
                    if (n.text.len > buffer.len) return null;
                    lexer.decodeQuoted(self.source, n.text, buffer);
                    if (n.text.len > config.text_bytes) return null;
                    const text = V.Text.fromValueBytes(buffer[0..n.text.len]);
                    return switch (column.data_type) {
                        .text, .varchar, .name => V.Cell{ .text = text },
                        .bpchar => V.Cell{ .bpchar = text },
                        else => null,
                    };
                },
                else => return null,
            }
        }

        /// The fraction of the table's rows where `column op value` holds.
        noinline fn countFraction(self: *Self, t: usize, column: u16, op: ast.Op, value: *const V.Cell) f64 {
            const table = &self.tables[t];
            var scratch: S.VersionRowScratch = undefined;
            var rows: f64 = 0;
            var hits: f64 = 0;
            var row: usize = 0;
            while (row < table.row_high) : (row += 1) {
                const version = S.visibleAt(table, row, self.snap) orelse continue;
                const values = S.versionValues(table, version, &scratch);
                if (column >= values.len) continue;
                rows += 1;
                const cell = values[column];
                if (cell == .null_value) continue;
                const c = V.compare(&cell, value);
                const ok = switch (op) {
                    .eq => c == 0,
                    .ne => c != 0,
                    .lt => c < 0,
                    .le => c <= 0,
                    .gt => c > 0,
                    .ge => c >= 0,
                    else => false,
                };
                if (ok) hits += 1;
            }
            if (rows == 0) return 0;
            return hits / rows;
        }

        fn eqSel(self: *Self, plan_id: u16, a: u16, b: u16) f64 {
            var col = self.baseColumn(plan_id, a);
            var other = b;
            if (col == null) {
                col = self.baseColumn(plan_id, b);
                other = a;
            }
            const c = col orelse return planner.default_eq_sel;
            const t = c.table orelse return planner.default_eq_sel;
            const st = self.columnStat(t, c.column);
            const ti = self.tableInfo(t);
            if (self.columnUnique(t, c.column) and !st.analyzed) return 1.0 / @max(ti.tuples, 1);
            if (st.analyzed and self.isConst(other)) {
                var buffer: [256]u8 = undefined;
                const table = &self.tables[t];
                if (c.column < table.column_count) if (self.literalCell(other, &table.columns[c.column], &buffer)) |value| {
                    const f = self.countFraction(t, c.column, .eq, &value);
                    if (f > 0) return f;
                    // Not a stored value: the non-MCV share.
                    return planner.clampSel((1.0 - st.null_frac) / @max(st.nd, 1) * 0.5);
                };
            }
            return planner.clampSel((1.0 - st.null_frac) / @max(st.nd, 1));
        }

        fn ineqSel(self: *Self, plan_id: u16, n: *const ast.Node) f64 {
            var col = self.baseColumn(plan_id, n.a);
            var other = n.b;
            var op = n.op;
            if (col == null) {
                col = self.baseColumn(plan_id, n.b);
                other = n.a;
                op = switch (op) {
                    .lt => .gt,
                    .le => .ge,
                    .gt => .lt,
                    .ge => .le,
                    else => op,
                };
            }
            const c = col orelse return planner.default_ineq_sel;
            const t = c.table orelse return planner.default_ineq_sel;
            if (!self.isConst(other)) return planner.default_ineq_sel;
            const st = self.columnStat(t, c.column);
            if (!st.analyzed) return planner.default_ineq_sel;
            var buffer: [256]u8 = undefined;
            const table = &self.tables[t];
            if (c.column >= table.column_count) return planner.default_ineq_sel;
            const value = self.literalCell(other, &table.columns[c.column], &buffer) orelse return planner.default_ineq_sel;
            const f = self.countFraction(t, c.column, op, &value);
            return @max(f, 0.0001);
        }

        /// eqjoinsel without MCV matching.
        fn joinEqSel(self: *Self, plan_id: u16, a: u16, b: u16) f64 {
            const s1 = self.exprStat(plan_id, a);
            const s2 = self.exprStat(plan_id, b);
            const n1 = s1.nd;
            const n2 = s2.nd;
            return planner.clampSel((1.0 - s1.null_frac) * (1.0 - s2.null_frac) / @max(@max(n1, n2), 1));
        }

        fn exprStat(self: *Self, plan_id: u16, root: u16) Stat {
            const c = self.baseColumn(plan_id, root) orelse return .{ .table = 0, .column = 0 };
            const t = c.table orelse return .{ .table = 0, .column = 0 };
            return self.columnStat(t, c.column);
        }

        // ---- strictness (reduce_outer_joins) --------------------------------------

        /// Relations for which `root` yields NULL / false when their
        /// columns are NULL (find_nonnullable_rels).
        fn strictRels(self: *const Self, plan_id: u16, root: u16) planner.Set {
            if (root == none) return 0;
            const n = self.nd(root);
            switch (n.kind) {
                .column => return self.relsOf(plan_id, root, 0),
                .and_op => return self.strictRels(plan_id, n.a) | self.strictRels(plan_id, n.b),
                .or_op => return self.strictRels(plan_id, n.a) & self.strictRels(plan_id, n.b),
                .binary => {
                    if (n.op == .is_distinct or n.op == .is_not_distinct or n.op == .concat) return 0;
                    return self.strictRels(plan_id, n.a) | self.strictRels(plan_id, n.b);
                },
                .test_op => return if (n.test_kind == .is_not_null) self.strictRels(plan_id, n.a) else 0,
                .cast, .unary, .like => return self.strictRels(plan_id, n.a) | (if (n.kind == .like) self.strictRels(plan_id, n.b) else 0),
                .in_list => return self.strictRels(plan_id, n.a),
                .between => return self.strictRels(plan_id, n.a),
                .not_op => return self.strictRels(plan_id, n.a) & 0,
                else => return 0,
            }
        }

        // ---- block planning ------------------------------------------------------------

        /// `ordered`: the join tree already returns the rows in the order
        /// the upper plan wants (an ordered index scan; query_pathkeys).
        pub const Planned = struct { out: u16, rows: f64, width: f64, cost: planner.Cost, ordered: bool = false,
            /// planagg.c replaced the block's MIN/MAX aggregates by
            /// InitPlans: the upper plan computes no aggregation.
            minmax: bool = false };

        /// One MIN/MAX aggregate planned as an InitPlan (planagg.c).
        const MinMax = struct { out: u16, number: u16, plan: u16, agg: u8, parent: u16 = none };

        /// Plans block `plan_id` with everything above its join tree.
        pub fn planBlock(self: *Self, plan_id: u16) Error!Planned {
            const bit: u64 = if (plan_id < max_plans) @as(u64, 1) << @intCast(plan_id) else 0;
            if (self.planning & bit != 0) return error.StatementTooComplex;
            self.planning |= bit;
            defer self.planning &= ~bit;
            const p = self.plan(plan_id);
            var result: Planned = undefined;
            if (p.set_op != .none) {
                result = try self.planSetOp(plan_id);
            } else if (p.values != none) {
                var rows: f64 = 0;
                var item = p.values;
                while (item != none) : (item = self.nd(item).next) rows += 1;
                const id = try self.newOut(.{ .kind = .values_scan, .name = self.uniqueName("*VALUES*"), .rows = rows, .width = 4 * @as(f64, @floatFromInt(p.count)) });
                result = .{ .out = id, .rows = rows, .width = self.outs[id].width, .cost = .{ .total = self.params.cpu_tuple_cost * rows } };
            } else {
                // Subqueries first: their costs feed this block's planner.
                try self.prepareChildren(plan_id);
                result = try self.realJoin(plan_id);
            }
            const upper = try self.planUpper(plan_id, result);
            // SS_attach_initplans: the MIN/MAX InitPlans hang on the
            // block's top node.
            for (self.minmax[0..self.minmax_count]) |*m| {
                if (m.plan == plan_id and m.parent == none) m.parent = upper.out;
            }
            if (plan_id < max_plans) self.block_top[plan_id] = upper.out;
            return upper;
        }

        fn prepareChildren(self: *Self, plan_id: u16) Error!void {
            const p = self.plan(plan_id);
            for (p.sources[0..@min(p.source_count, max_items)]) |*s| {
                if (s.plan == none or s.plan >= max_plans) continue;
                // A recursive self-reference: its union is being planned.
                if (self.planning & (@as(u64, 1) << @intCast(s.plan)) != 0) continue;
                if (self.flattenable(s)) {
                    try self.prepareChildren(s.plan);
                    continue;
                }
                if (self.planned[s.plan] == none) {
                    const child = try self.planBlock(s.plan);
                    self.planned[s.plan] = child.out;
                    self.outs[child.out].rows = child.rows;
                    self.outs[child.out].cost = child.cost;
                    self.outs[child.out].width = child.width;
                }
            }
        }

        /// pull_up_subqueries never applies: the executor runs a FROM
        /// subquery or view as its own block (exec sourceRows -> blockRows
        /// -> run) and joins its rows, so EXPLAIN shows a Subquery Scan
        /// over the block's own plan, never its tables in the parent join.
        fn flattenable(self: *const Self, s: *const B.Source) bool {
            _ = self;
            _ = s;
            return false;
        }

        const Restrict = struct { ref: Ref, rel: u8, sel: f64 };

        const JoinState = struct {
            planner: planner.Planner = .{},
            restrict: [max_restrict]Restrict = undefined,
            restrict_count: u8 = 0,
            /// Clause refs (planner clause index -> expression).
            clause_refs: [planner.max_clauses]Ref = undefined,
            /// Constant WHERE quals (One-Time Filter).
            constants: [8]Ref = undefined,
            constant_count: u8 = 0,
            /// Columns each relation must return (index-only scans, width).
            used: [planner.max_rels]u64 = @splat(0),
            /// FROM item (plan, source) of each relation.
            rel_plan: [planner.max_rels]u16 = undefined,
            rel_item: [planner.max_rels]u8 = undefined,
            /// Anti-join candidates: WHERE `col IS NULL` refs removed.
            removed: [8]u16 = undefined,
            removed_count: u8 = 0,
            /// Each special join's ON clause (join removal).
            special_on: [planner.max_specials]Ref = undefined,
        };

        // ---- the executor's join tree (exec joinFromBody / joinGeneral) ----

        /// A planned join input: its node and row estimate.
        const RealItem = struct { out: u16, rows: f64 };

        const max_conjuncts = 48;
        const never_stage: u16 = 0xffff;

        /// WHERE's conjuncts in evaluation order, each with the join stage
        /// that first evaluates it and whether a node already prints it.
        const Conjuncts = struct {
            ids: [max_conjuncts]u16 = undefined,
            stage: [max_conjuncts]u16 = undefined,
            used: [max_conjuncts]bool = undefined,
            count: usize = 0,

            fn add(self: *Conjuncts, ex: *const Self, root: u16) Error!void {
                if (root == none) return;
                const n = ex.nd(root);
                if (n.kind == .and_op) {
                    try self.add(ex, n.a);
                    return self.add(ex, n.b);
                }
                if (self.count == max_conjuncts) return error.StatementTooComplex;
                self.ids[self.count] = root;
                self.stage[self.count] = never_stage;
                self.used[self.count] = false;
                self.count += 1;
            }
        };

        /// exec availableWithin(id, 0, stage, false): an expression the
        /// executor may judge once items 0..stage are joined (pure
        /// comparisons over columns and literals).
        fn availableAt(self: *const Self, id: u16, stage: usize) bool {
            if (id == none) return true;
            const n = self.nd(id);
            return switch (n.kind) {
                .row_compare => blk: {
                    if (n.a != none) break :blk self.availableAt(n.a, stage);
                    var item = n.b;
                    while (item != none) : (item = self.nd(item).next) {
                        const pair = self.nd(item);
                        if (!self.availableAt(pair.a, stage) or !self.availableAt(pair.b, stage)) break :blk false;
                    }
                    break :blk true;
                },
                .row_constructor, .row_in => blk: {
                    var item = n.b;
                    while (item != none) : (item = self.nd(item).next) if (!self.availableAt(item, stage)) break :blk false;
                    break :blk true;
                },
                .column, .catalog_tableoid => n.level == 0 and n.relation <= stage,
                .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal => true,
                .binary => switch (n.op) {
                    .eq, .ne, .lt, .le, .gt, .ge => self.availableAt(n.a, stage) and self.availableAt(n.b, stage),
                    else => false,
                },
                .and_op, .or_op => self.availableAt(n.a, stage) and self.availableAt(n.b, stage),
                .not_op, .test_op => self.availableAt(n.a, stage),
                .in_list => blk: {
                    if (!self.availableAt(n.a, stage)) break :blk false;
                    var item = n.b;
                    while (item != none) : (item = self.nd(item).next) if (!self.availableAt(item, stage)) break :blk false;
                    break :blk true;
                },
                .like => blk: {
                    if (n.op == .regex_match or n.c != none) break :blk false;
                    if (!self.availableAt(n.a, stage)) break :blk false;
                    const pattern = self.nd(n.b);
                    if (pattern.kind != .text_literal or pattern.text.len > 256) break :blk false;
                    var decoded: [256]u8 = undefined;
                    lexer.decodeQuoted(self.source, pattern.text, &decoded);
                    var trailing: usize = 0;
                    while (trailing < pattern.text.len and decoded[pattern.text.len - 1 - trailing] == '\\') trailing += 1;
                    break :blk trailing % 2 == 0;
                },
                else => false,
            };
        }

        /// exec prefixJoinsSafe: probes and ON clauses that cannot fail.
        fn prefixSafe(self: *const Self, p: *const B.Plan) bool {
            for (p.sources[1..p.source_count]) |*s| {
                if (s.probe != none and !self.operandSafe(s.probe)) return false;
                if (!self.onSafe(s.on)) return false;
            }
            return true;
        }

        fn operandSafe(self: *const Self, id: u16) bool {
            const n = self.nd(id);
            return n.kind == .int_literal or (n.kind == .column and n.level == 0 and (n.ty == .int2 or n.ty == .int4 or n.ty == .int8 or n.ty == .oid));
        }

        fn onSafe(self: *const Self, id: u16) bool {
            if (id == none) return true;
            const n = self.nd(id);
            if (n.kind == .and_op or n.kind == .or_op) return self.onSafe(n.a) and self.onSafe(n.b);
            if (n.kind == .in_list) {
                const column = self.nd(n.a);
                if (column.kind != .column or column.level != 0) return false;
                var item = n.b;
                while (item != none) : (item = self.nd(item).next) switch (self.nd(item).kind) {
                    .int_literal, .text_literal, .bool_literal => {},
                    else => return false,
                };
                return true;
            }
            if (n.kind != .binary) return false;
            return switch (n.op) {
                .eq, .ne, .lt, .le, .gt, .ge => self.operandSafe(n.a) and self.operandSafe(n.b),
                else => false,
            };
        }

        /// A conjunct the executor's hash join takes as a key between item
        /// `stage` and the items before it (join_hash keyPair).
        fn hashKey(self: *const Self, id: u16, stage: usize) bool {
            var keys: join_hash.Keys = .{};
            return JHP.collect(self.pool, id, stage, &keys);
        }

        /// exec hashJoinKeys: where item `stage`'s hash keys come from (the
        /// ON clause, or WHERE for an inner join in a block without outer
        /// joins); null without keys.
        fn hashKeyRoot(self: *const Self, p: *const B.Plan, stage: usize) ?u16 {
            const s = &p.sources[stage];
            var keys: join_hash.Keys = .{};
            if (s.on != none and JHP.collect(self.pool, s.on, stage, &keys)) return s.on;
            if (s.join != .inner and s.join != .cross) return null;
            for (p.sources[0..p.source_count]) |*item| if (item.join == .left or item.join == .right or item.join == .full) return null;
            if (whereOf(p) == none or !JHP.infallible(self.pool, s.on, 0)) return null;
            keys = .{};
            if (JHP.collect(self.pool, whereOf(p), stage, &keys)) return whereOf(p);
            return null;
        }

        /// exec relEstimate.
        fn relEstimate(self: *const Self, index: usize) f64 {
            const table = &self.tables[index];
            const rows: f64 = @floatFromInt(table.row_used);
            var sized = table.heap_layout & 0x80 != 0;
            for (table.indexes[0..table.index_count]) |*entry| if (!entry.unique and rows > 0) {
                sized = true;
            };
            if (sized) return rows;
            var width: f64 = 0;
            for (table.columns[0..table.column_count]) |*column| {
                const info = types.typeInfo(column.data_type);
                width += if (info.len > 0) @as(f64, @floatFromInt(info.len)) else if (column.typmod > 4 and (column.data_type == .varchar or column.data_type == .bpchar)) blk: {
                    const max: f64 = @floatFromInt(column.typmod - 4);
                    break :blk if (max <= 32) max + 1 else 32 + (max - 32) / 2 + 1;
                } else 32;
            }
            const density = @floor(8168.0 / (width + 28.0));
            const pages = @max(10.0, @ceil(rows / @max(1.0, density)));
            return density * pages;
        }

        /// exec crossTable.
        fn crossTable(self: *const Self, s: *const B.Source) ?usize {
            if (s.table) |index| return index;
            if (s.plan == none or s.view != null or s.cte != B.no_cte) return null;
            const w = self.plan(s.plan);
            if (w.source_count != 1 or whereOf(w) != none or w.grouped or w.set_op != .none or w.values != none or w.function != none or w.correlated) return null;
            const inner = &w.sources[0];
            if (inner.plan != none or inner.view != null or inner.cte != B.no_cte or inner.sample_method != 0 or inner.lateral) return null;
            return inner.table;
        }

        /// exec crossOuterSecond: a chain of plain cross joins whose second
        /// table is estimated larger runs it outside the first.
        fn crossOuterSecond(self: *const Self, p: *const B.Plan) bool {
            if (p.source_count < 2 or whereOf(p) != none or p.correlated) return false;
            for (p.sources[0..p.source_count], 0..) |*s, index| {
                if (self.crossTable(s) == null or s.sample_method != 0 or s.lateral or s.on != none or s.group_end != none) return false;
                if (index != 0 and (s.join != .cross and s.join != .inner)) return false;
                if (s.probe != none or s.index_probe != none) return false;
            }
            return self.relEstimate(self.crossTable(&p.sources[1]).?) > self.relEstimate(self.crossTable(&p.sources[0]).?);
        }

        fn joinType(kind: ast.JoinKind) planner.JoinType {
            return switch (kind) {
                .left => .left,
                .right => .right,
                .full => .full,
                else => .inner,
            };
        }

        /// The conjunct of `root` one of whose sides is node `side`.
        fn conjunctWith(self: *const Self, root: u16, side: u16) u16 {
            if (root == none or side == none) return none;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                const a = self.conjunctWith(n.a, side);
                return if (a != none) a else self.conjunctWith(n.b, side);
            }
            if (root == side or n.a == side or n.b == side) return root;
            return none;
        }

        /// An index condition's ref: an equality whose indexed column
        /// (of item `item`) stands on the right prints commuted.
        fn condRef(self: *const Self, plan_id: u16, c: u16, item: usize) Ref {
            const n = self.nd(c);
            if (n.kind == .binary and n.op == .eq) {
                const a = self.nd(n.a);
                const b = self.nd(n.b);
                const a_own = a.kind == .column and a.level == 0 and a.relation == item;
                const b_own = b.kind == .column and b.level == 0 and b.relation == item;
                if (b_own and !a_own) return .{ .node = c, .plan = plan_id | 0x4000 };
            }
            return .{ .node = c, .plan = plan_id };
        }

        fn useConjunct(cs: *Conjuncts, id: u16) void {
            for (cs.ids[0..cs.count], 0..) |c, i| if (c == id) {
                cs.used[i] = true;
            };
        }

        /// Whether conjunct `id` is one the binder's index path bounds
        /// (Source.index): it compares a key element with one of the
        /// path's bounds, is its IN list, or tests a leading element for
        /// NULL.
        fn indexBound(self: *const Self, path: *const B.IndexPath, table: *const S.Table, item: usize, id: u16) bool {
            const n = self.nd(id);
            if (id == path.list or id == path.primary_list) return true;
            const bounds = [_]u16{ path.low, path.high };
            for (bounds) |b| if (b != none and (n.a == b or n.b == b)) return true;
            if (path.which == B.no_index or path.which >= table.index_count) return false;
            const index = &table.indexes[path.which];
            for (0..@min(path.eq_count, index.key_count)) |i| {
                const e = path.eq[i];
                if (e != none) {
                    if (n.a == e or n.b == e) return true;
                } else if (n.kind == .test_op) {
                    const c = self.nd(n.a);
                    if (c.kind == .column and c.level == 0 and c.relation == item and c.column == index.keys[i]) return true;
                }
            }
            return false;
        }

        /// Pushes the unprinted conjuncts of stage `stage` (all stages:
        /// never_stage) and marks them printed.
        fn pushStage(self: *Self, cs: *Conjuncts, plan_id: u16, stage: u16) Error!void {
            for (cs.ids[0..cs.count], 0..) |c, i| {
                if (cs.used[i] or (stage != never_stage and cs.stage[i] != stage)) continue;
                cs.used[i] = true;
                try self.pushRef(.{ .node = c, .plan = plan_id });
            }
        }

        fn stageSel(self: *Self, cs: *const Conjuncts, plan_id: u16, stage: u16) f64 {
            var sel: f64 = 1;
            for (cs.ids[0..cs.count], 0..) |c, i| if (cs.stage[i] == stage) {
                sel *= self.clauseSel(plan_id, c);
            };
            return sel;
        }

        /// FROM item `item` as exec sourceRows reads it. `stage_filter`:
        /// WHERE conjuncts of that stage print as the scan's Filter (the
        /// first item, whose rows are judged as they are read).
        fn realScan(self: *Self, plan_id: u16, item: usize, cs: *Conjuncts, stage_filter: bool) Error!RealItem {
            const p = self.plan(plan_id);
            const s = &p.sources[item];
            const name: u8 = if (plan_id < max_plans and item < max_items) self.refname[plan_id][item] else 0xff;
            const stage: u16 = @intCast(item);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            if (s.table) |t| {
                const table = &self.tables[t];
                var rows = self.tableInfo(t).tuples;
                var kind: Kind = .seq_scan;
                var index: u16 = none;
                var conds_start = self.ref_count;
                if (s.sample_method != 0) {
                    kind = .sample_scan;
                } else if (s.key != none) {
                    // WHERE fixes the primary key: one lookup.
                    kind = .index_scan;
                    index = pkey_index;
                    const c = self.conjunctWith(whereOf(p), s.key);
                    if (c != none) {
                        useConjunct(cs, c);
                        try self.pushRef(self.condRef(plan_id, c, item));
                    }
                    rows = 1;
                } else if (s.index.primary_list != none and table.primary_column != null) {
                    kind = .bitmap_heap_scan;
                    index = pkey_index;
                } else if (s.index.which != B.no_index and S.hasIndexHash(table, s.index.which) and table.indexes[s.index.which].hash == s.index.hash) {
                    kind = if (s.index.hash) .index_scan else .bitmap_heap_scan;
                    index = @as(u16, s.index.which);
                }
                if (kind == .bitmap_heap_scan or (kind == .index_scan and index != pkey_index)) {
                    conds_start = self.ref_count;
                    for (cs.ids[0..cs.count], 0..) |c, i| {
                        if (cs.used[i] or !self.indexBound(&s.index, table, item, c)) continue;
                        cs.used[i] = true;
                        try self.pushRef(self.condRef(plan_id, c, item));
                        rows *= self.clauseSel(plan_id, c);
                    }
                }
                const conds_end = self.ref_count;
                const out = try self.newOut(.{ .kind = kind, .name = name, .table = t, .index = index, .rows = rows, .width = width, .item_plan = plan_id, .item = @intCast(item) });
                if (kind == .bitmap_heap_scan) {
                    if (conds_end != conds_start) self.addProp(out, .{ .label = .recheck_cond, .start = conds_start, .len = conds_end - conds_start });
                    const child = try self.newOut(.{ .kind = .bitmap_index_scan, .table = t, .index = index, .rows = rows, .item_plan = plan_id, .item = @intCast(item) });
                    if (conds_end != conds_start) self.addProp(child, .{ .label = .index_cond, .start = conds_start, .len = conds_end - conds_start });
                    self.outs[out].first = child;
                } else if (kind == .index_scan) {
                    if (conds_end != conds_start) self.addProp(out, .{ .label = .index_cond, .start = conds_start, .len = conds_end - conds_start });
                }
                if (stage_filter) {
                    rows *= self.stageSel(cs, plan_id, stage);
                    const start = self.ref_count;
                    try self.pushStage(cs, plan_id, stage);
                    self.propFrom(out, .filter, start, false);
                }
                self.outs[out].rows = planner.clampRows(rows);
                return .{ .out = out, .rows = self.outs[out].rows };
            }
            var kind: Kind = .function_scan;
            var rows: f64 = 1000;
            var first: u16 = none;
            if (s.cte != B.no_cte) {
                kind = .cte_scan;
            } else if (s.view == null and s.plan != none and s.plan < max_plans and self.planned[s.plan] != none) {
                const cp = self.plan(s.plan);
                const child = self.planned[s.plan];
                rows = self.outs[child].rows;
                kind = if (cp.function != none) .function_scan else if (cp.values != none) .values_scan else .subquery_scan;
                // A VALUES list / function is read by the scan itself.
                if (kind == .subquery_scan) first = child;
            }
            const scan_name = if (kind == .values_scan) (self.valuesName(plan_id, item) orelse name) else name;
            const out = try self.newOut(.{ .kind = kind, .name = scan_name, .rows = rows, .width = width, .item_plan = plan_id, .item = @intCast(item), .first = first, .full_tlist = true });
            if (stage_filter) {
                rows *= self.stageSel(cs, plan_id, stage);
                const start = self.ref_count;
                try self.pushStage(cs, plan_id, stage);
                // show_scan_qual: a Subquery Scan always qualifies.
                self.propFrom(out, .filter, start, kind == .subquery_scan);
            }
            self.outs[out].rows = planner.clampRows(rows);
            return .{ .out = out, .rows = self.outs[out].rows };
        }

        /// The inner side of a probing nested loop (exec joinFromBody): the
        /// primary key looked up, or an ordered index's equal keys walked,
        /// per outer row.
        fn probeScan(self: *Self, plan_id: u16, item: usize, index: u16, probe: u16) Error!RealItem {
            const p = self.plan(plan_id);
            const s = &p.sources[item];
            const t = s.table.?;
            const name: u8 = if (plan_id < max_plans and item < max_items) self.refname[plan_id][item] else 0xff;
            const out = try self.newOut(.{ .kind = .index_scan, .name = name, .table = t, .index = index, .rows = 1, .width = 4 * @as(f64, @floatFromInt(p.count)), .item_plan = plan_id, .item = @intCast(item) });
            const c = self.conjunctWith(s.on, probe);
            if (c != none) {
                const start = self.ref_count;
                try self.pushRef(self.condRef(plan_id, c, item));
                self.propFrom(out, .index_cond, start, false);
            }
            return .{ .out = out, .rows = 1 };
        }

        /// The conjuncts of `root` other than `skip` (or key conjuncts of
        /// `key_stage` when it is not never_stage), as a property.
        fn pushOther(self: *Self, plan_id: u16, root: u16, skip: u16, key_stage: u16, keys: *usize) Error!void {
            if (root == none) return;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.pushOther(plan_id, n.a, skip, key_stage, keys);
                return self.pushOther(plan_id, n.b, skip, key_stage, keys);
            }
            if (root == skip) return;
            if (key_stage != never_stage and keys.* < join_hash.key_capacity and self.hashKey(root, key_stage)) return;
            try self.pushRef(.{ .node = root, .plan = plan_id });
        }

        fn pushKeys(self: *Self, plan_id: u16, root: u16, stage: usize, keys: *usize, cs: ?*Conjuncts) Error!void {
            if (root == none) return;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.pushKeys(plan_id, n.a, stage, keys, cs);
                return self.pushKeys(plan_id, n.b, stage, keys, cs);
            }
            if (keys.* >= join_hash.key_capacity or !self.hashKey(root, stage)) return;
            keys.* += 1;
            if (cs) |list| useConjunct(list, root);
            try self.pushRef(.{ .node = root, .plan = plan_id });
        }

        /// One stage of exec joinFromBody: `outer` joined to item `stage`.
        fn realStage(self: *Self, plan_id: u16, stage: usize, outer: RealItem, cs: *Conjuncts, swapped: bool) Error!RealItem {
            const p = self.plan(plan_id);
            const s = &p.sources[stage];
            const st: u16 = @intCast(stage);
            const join = joinType(s.join);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            const index_probing = s.probe == none and s.index_probe != none and s.table != null and S.hasIndexTree(&self.tables[s.table.?], s.probe_index);
            const probing = s.probe != none or index_probing;
            var inner: RealItem = undefined;
            var probe_node: u16 = none;
            if (probing) {
                probe_node = if (s.probe != none) s.probe else s.index_probe;
                inner = try self.probeScan(plan_id, stage, if (s.probe != none) pkey_index else @as(u16, s.probe_index), probe_node);
            } else inner = try self.realScan(plan_id, stage, cs, false);
            const key_root: ?u16 = if (probing) null else self.hashKeyRoot(p, stage);
            // exec: hashed when the stage has keys, at least two outer rows
            // and outer x inner >= join_hash.min_pairs (estimated here; the
            // executor decides on the real counts).
            const hashed = key_root != null and outer.rows >= 2 and outer.rows * inner.rows >= @as(f64, @floatFromInt(join_hash.min_pairs));
            var rows = outer.rows * inner.rows * self.stageSel(cs, plan_id, st);
            if (s.on != none) rows *= self.clauseSel(plan_id, s.on);
            if (probing) rows = outer.rows * self.stageSel(cs, plan_id, st);
            if (join == .left or join == .full) rows = @max(rows, outer.rows);
            rows = planner.clampRows(rows);
            const out = try self.newOut(.{ .kind = if (hashed) .hash_join else .nest_loop, .join = join, .rows = rows, .width = width });
            var keys: usize = 0;
            if (hashed) {
                const start = self.ref_count;
                try self.pushKeys(plan_id, key_root.?, stage, &keys, if (key_root.? == whereOf(p)) cs else null);
                self.propFrom(out, .hash_cond, start, true);
            }
            // ON: the conjuncts not printed as keys or the index condition.
            var start = self.ref_count;
            var on_keys: usize = 0;
            const on_key_stage: u16 = if (hashed and key_root.? == s.on) st else never_stage;
            const probe_conjunct = if (probing) self.conjunctWith(s.on, probe_node) else none;
            try self.pushOther(plan_id, s.on, probe_conjunct, on_key_stage, &on_keys);
            const outer_join = join != .inner;
            if (!outer_join) try self.pushStage(cs, plan_id, st);
            self.propFrom(out, .join_filter, start, true);
            if (outer_join) {
                start = self.ref_count;
                try self.pushStage(cs, plan_id, st);
                self.propFrom(out, .filter, start, true);
            }
            if (swapped) {
                // exec crossOuterSecond: the second table outside.
                const mat = try self.wrap(.material, outer.out, outer.rows, width, .{});
                self.outs[out].first = inner.out;
                self.outs[inner.out].next = mat;
            } else {
                var inner_out = inner.out;
                if (hashed) {
                    inner_out = try self.wrap(.hash, inner.out, inner.rows, width, .{});
                } else if (!probing) {
                    // The item's rows are read once and walked for every
                    // outer row.
                    inner_out = try self.wrap(.material, inner.out, inner.rows, width, .{});
                }
                self.outs[out].first = outer.out;
                self.outs[outer.out].next = inner_out;
            }
            return .{ .out = out, .rows = rows };
        }

        /// The block's join as the executor runs it.
        noinline fn realJoin(self: *Self, plan_id: u16) Error!Planned {
            const p = self.plan(plan_id);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            if (p.source_count == 0) return (try self.planCosted(plan_id, false)).?;
            // MIN/MAX through an index (exec indexAggregates).
            if (p.source_count == 1 and p.sources[0].table != null and p.agg_count != 0 and keysOf(p).len == 0 and !p.grouped and !self.hasSublink(whereOf(p))) {
                if (try self.planCosted(plan_id, true)) |planned| return planned;
            }
            // Each FROM item is its own relation (sublinks' outer
            // references read this map).
            if (plan_id < max_plans) for (0..@min(p.source_count, max_items)) |item| {
                self.map[plan_id][item] = .{ .rel = @intCast(item) };
            };
            var cs: Conjuncts = .{};
            try cs.add(self, whereOf(p));
            const n = p.source_count;
            if (p.general_join) return self.realGeneral(plan_id, &cs);
            var early = self.availableAt(whereOf(p), n - 1) and self.prefixSafe(p);
            for (p.sources[0..n]) |*s| if (s.join == .right or s.join == .full) {
                early = false;
            };
            for (cs.ids[0..cs.count], 0..) |c, i| {
                cs.stage[i] = @intCast(n - 1);
                if (!early) continue;
                for (0..n) |st| if (self.availableAt(c, st)) {
                    cs.stage[i] = @intCast(st);
                    break;
                };
            }
            var cur: RealItem = undefined;
            var next: usize = 1;
            if (self.reverseStage(plan_id, &cs)) |pair| {
                cur = pair;
                next = 2;
            } else cur = try self.realScan(plan_id, 0, &cs, true);
            const swapped = self.crossOuterSecond(p);
            while (next < n) : (next += 1) cur = try self.realStage(plan_id, next, cur, &cs, swapped and next == 1);
            return .{ .out = cur.out, .rows = cur.rows, .width = width, .cost = .{} };
        }

        /// exec reverseCandidate + reverseStart: the first two items joined
        /// from the second, much smaller one, probing the first table's
        /// primary key. The executor drives it so when, at run time, few
        /// enough of the second item's rows pass its conjuncts; the
        /// estimate decides here.
        fn reverseStage(self: *Self, plan_id: u16, cs: *Conjuncts) ?RealItem {
            const p = self.plan(plan_id);
            if (p.source_count < 2 or p.general_join) return null;
            const first = &p.sources[0];
            if (p.reverse == none or first.key != none or p.locking or p.carry or p.correlated) return null;
            const big_index = first.table orelse return null;
            const small_index = p.sources[1].table orelse return null;
            const big = &self.tables[big_index];
            const small = &self.tables[small_index];
            if (first.index.primary_list != none or first.index.which != B.no_index) return null;
            if (@as(u64, small.row_high) * 8 > big.row_high) return null;
            // Rows of the second item its own conjuncts keep.
            var kept = self.tableInfo(small_index).tuples;
            for (cs.ids[0..cs.count]) |c| if (self.withinItem(c, 1)) {
                kept *= self.clauseSel(plan_id, c);
            };
            if (kept * 64 > @as(f64, @floatFromInt(big.row_high))) return null;
            return self.reverseJoin(plan_id, cs, kept) catch null;
        }

        /// Every column of `id` is of item `item` (exec availableWithin
        /// over items item..item).
        fn withinItem(self: *const Self, id: u16, item: usize) bool {
            if (!self.availableAt(id, item)) return false;
            return !self.usesBefore(id, item);
        }

        fn usesBefore(self: *const Self, id: u16, item: usize) bool {
            if (id == none) return false;
            const n = self.nd(id);
            if (n.kind == .column or n.kind == .catalog_tableoid) return n.level == 0 and n.relation < item;
            var list = n.b;
            if (n.kind == .in_list or n.kind == .row_constructor or n.kind == .row_in) {
                while (list != none) : (list = self.nd(list).next) if (self.usesBefore(list, item)) return true;
                return self.usesBefore(n.a, item);
            }
            return self.usesBefore(n.a, item) or self.usesBefore(n.b, item) or self.usesBefore(n.c, item);
        }

        fn reverseJoin(self: *Self, plan_id: u16, cs: *Conjuncts, kept: f64) Error!RealItem {
            const p = self.plan(plan_id);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            // The second item, judged by its own conjuncts as it is read.
            const second = try self.realScan(plan_id, 1, cs, false);
            var start = self.ref_count;
            for (cs.ids[0..cs.count], 0..) |c, i| {
                if (cs.used[i] or !self.withinItem(c, 1)) continue;
                cs.used[i] = true;
                try self.pushRef(.{ .node = c, .plan = plan_id });
            }
            self.propFrom(second.out, .filter, start, false);
            self.outs[second.out].rows = planner.clampRows(kept);
            const name: u8 = if (plan_id < max_plans) self.refname[plan_id][0] else 0xff;
            const probe = try self.newOut(.{ .kind = .index_scan, .name = name, .table = p.sources[0].table.?, .index = pkey_index, .rows = 1, .width = width, .item_plan = plan_id, .item = 0 });
            const c = self.conjunctWith(whereOf(p), p.reverse);
            const on_c = if (c == none) self.conjunctWith(p.sources[1].on, p.reverse) else c;
            if (on_c != none) {
                useConjunct(cs, on_c);
                start = self.ref_count;
                try self.pushRef(self.condRef(plan_id, on_c, 0));
                self.propFrom(probe, .index_cond, start, false);
            }
            const join = try self.newOut(.{ .kind = .nest_loop, .join = joinType(p.sources[1].join), .rows = kept, .width = width });
            start = self.ref_count;
            var none_keys: usize = 0;
            try self.pushOther(plan_id, p.sources[1].on, on_c, never_stage, &none_keys);
            for (cs.ids[0..cs.count], 0..) |cj, i| {
                if (cs.used[i] or !self.availableAt(cj, 1)) continue;
                cs.used[i] = true;
                try self.pushRef(.{ .node = cj, .plan = plan_id });
            }
            self.propFrom(join, .join_filter, start, true);
            self.outs[join].first = second.out;
            self.outs[second.out].next = probe;
            return .{ .out = join, .rows = kept };
        }

        /// exec joinGeneral / joinRange / joinStep: parenthesized groups and
        /// LATERAL items, every step a nested loop over the right operand's
        /// rows (a LATERAL item re-run per left row). WHERE conjuncts over
        /// the outermost list's items are judged as soon as their items
        /// are joined (generalPrune); the whole WHERE again at the end.
        fn realGeneral(self: *Self, plan_id: u16, cs: *Conjuncts) Error!Planned {
            const p = self.plan(plan_id);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            var prune = whereOf(p) != none;
            for (p.sources[0..p.source_count]) |*s| if (s.join == .right or s.join == .full) {
                prune = false;
            };
            // Stage of each conjunct: the first step end of the outermost
            // list that makes it available (0: the first item's rows).
            for (cs.ids[0..cs.count], 0..) |c, i| {
                cs.stage[i] = never_stage;
                if (!prune) continue;
                var boundary: usize = 0;
                while (true) {
                    if (self.availableAt(c, boundary)) {
                        cs.stage[i] = @intCast(boundary);
                        break;
                    }
                    if (boundary + 1 >= p.source_count) break;
                    const s = &p.sources[boundary + 1];
                    boundary = if (s.group_end != none and s.group_end > boundary + 1) s.group_end else boundary + 1;
                }
            }
            const tree = try self.realRange(plan_id, cs, 0, p.source_count - 1);
            // The rest of WHERE on the joined rows.
            const start = self.ref_count;
            try self.pushStage(cs, plan_id, never_stage);
            const joined = self.outs[tree.out].kind == .nest_loop;
            self.propFrom(tree.out, .filter, start, joined or self.outs[tree.out].kind == .subquery_scan);
            return .{ .out = tree.out, .rows = tree.rows, .width = width, .cost = .{} };
        }

        fn realRange(self: *Self, plan_id: u16, cs: *Conjuncts, first: usize, last: usize) Error!RealItem {
            const p = self.plan(plan_id);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            var cur = try self.realScan(plan_id, first, cs, first == 0);
            var next = first + 1;
            while (next <= last) {
                const s = &p.sources[next];
                if (B.acrossKeys(self.pool, self.plans, p, next, last) != null) {
                    cur = try self.realAcross(plan_id, cs, cur, next, first == 0);
                    next += 2;
                    continue;
                }
                const end: usize = if (s.group_end != none) s.group_end else next;
                if (end < next or end > last) return error.StatementTooComplex;
                const lateral = s.lateral and end == next;
                var right: RealItem = undefined;
                if (end == next) {
                    right = try self.realScan(plan_id, next, cs, false);
                    if (!lateral) right.out = try self.wrap(.material, right.out, right.rows, width, .{});
                } else right = try self.realRange(plan_id, cs, next, end);
                const join = joinType(s.join);
                const swapped = !lateral and first == 0 and next == 1 and end == 1 and join == .inner and self.crossOuterSecond(p);
                var rows = cur.rows * right.rows;
                if (s.on != none) rows *= self.clauseSel(plan_id, s.on);
                if (join == .left or join == .full) rows = @max(rows, cur.rows);
                rows = planner.clampRows(rows);
                const out = try self.newOut(.{ .kind = .nest_loop, .join = join, .rows = rows, .width = width });
                var start = self.ref_count;
                var none_keys: usize = 0;
                try self.pushOther(plan_id, s.on, none, never_stage, &none_keys);
                if (first == 0 and join == .inner) try self.pushStage(cs, plan_id, @intCast(end));
                self.propFrom(out, .join_filter, start, true);
                if (first == 0 and join != .inner) {
                    start = self.ref_count;
                    try self.pushStage(cs, plan_id, @intCast(end));
                    self.propFrom(out, .filter, start, true);
                }
                if (swapped) {
                    const scan = self.outs[right.out].first;
                    self.outs[out].first = scan;
                    self.outs[scan].next = try self.wrap(.material, cur.out, cur.rows, width, .{});
                } else {
                    self.outs[out].first = cur.out;
                    self.outs[cur.out].next = right.out;
                }
                cur = .{ .out = out, .rows = rows };
                next = end + 1;
            }
            return cur;
        }

        /// exec joinAcross: LATERAL item j + 1 runs for each row so far,
        /// then item j is hashed and joined to those rows.
        noinline fn realAcross(self: *Self, plan_id: u16, cs: *Conjuncts, left: RealItem, j: usize, outermost: bool) Error!RealItem {
            const p = self.plan(plan_id);
            const width = 4 * @as(f64, @floatFromInt(p.count));
            const item = try self.realScan(plan_id, j, cs, false);
            const behind = try self.realScan(plan_id, j + 1, cs, false);
            const ran = planner.clampRows(left.rows * behind.rows);
            const loop = try self.newOut(.{ .kind = .nest_loop, .join = .inner, .rows = ran, .width = width });
            self.outs[loop].first = left.out;
            self.outs[left.out].next = behind.out;
            const rows = planner.clampRows(ran * item.rows * self.clauseSel(plan_id, p.sources[j + 1].on));
            const out = try self.newOut(.{ .kind = .hash_join, .join = .inner, .rows = rows, .width = width });
            var start = self.ref_count;
            var keys: usize = 0;
            try self.pushAcross(plan_id, p.sources[j + 1].on, j, true, &keys);
            self.propFrom(out, .hash_cond, start, true);
            start = self.ref_count;
            keys = 0;
            try self.pushAcross(plan_id, p.sources[j + 1].on, j, false, &keys);
            if (outermost) {
                try self.pushStage(cs, plan_id, @intCast(j));
                try self.pushStage(cs, plan_id, @intCast(j + 1));
            }
            self.propFrom(out, .join_filter, start, true);
            self.outs[out].first = loop;
            self.outs[loop].next = try self.wrap(.hash, item.out, item.rows, width, .{});
            return .{ .out = out, .rows = rows };
        }

        /// The conjuncts of `root` that are keys of joinAcross's hash join
        /// (`wanted`), or the other ones.
        fn pushAcross(self: *Self, plan_id: u16, root: u16, j: usize, wanted: bool, keys: *usize) Error!void {
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.pushAcross(plan_id, n.a, j, wanted, keys);
                return self.pushAcross(plan_id, n.b, j, wanted, keys);
            }
            const key = keys.* < join_hash.key_capacity and JHP.keyPairOf(self.pool, root, j, true) != null;
            if (key) keys.* += 1;
            if (key == wanted) try self.pushRef(.{ .node = root, .plan = plan_id });
        }

        /// PostgreSQL's planner over the block (planner.sig): kept for the
        /// MIN/MAX index path (`minmax_only`: null when that does not
        /// apply) and the FROM-less Result.
        noinline fn planCosted(self: *Self, plan_id: u16, minmax_only: bool) Error!?Planned {
            var js: JoinState = .{};
            js.planner.params = self.params;
            const p = self.plan(plan_id);
            if (p.source_count == 0) {
                const id = try self.newOut(.{ .kind = .result, .rows = 1, .width = 4 * @as(f64, @floatFromInt(p.count)) });
                if (whereOf(p) != none) {
                    const start = self.ref_count;
                    try self.pushConjuncts(plan_id, whereOf(p));
                    self.propFrom(id, .one_time_filter, start, false);
                }
                return .{ .out = id, .rows = 1, .width = self.outs[id].width, .cost = .{ .total = 0.01 } };
            }
            // Relations and the syntactic join tree.
            const all = try self.addItems(&js, plan_id, 0, p.source_count - 1);
            // WHERE.
            try self.addWhere(&js, plan_id, whereOf(p), all);
            // Sublinks of WHERE pulled up into semi / anti joins.
            self.reduceOuterJoins(&js, plan_id);
            self.removeUselessJoins(&js);
            try self.constClasses(&js);
            try self.finishRels(&js, plan_id);
            const root = js.planner.search() orelse return error.StatementTooComplex;
            const n = js.planner.pathNode(root).*;
            if (js.planner.rel_count == 1 and js.planner.rels[0].kind == .table and js.constant_count == 0) {
                if (try self.minmaxAggregates(&js, plan_id, n)) |planned| return planned;
            }
            if (minmax_only) return null;
            // No scan is chosen for its order: the executor sorts a block's
            // rows itself (exec finish), whatever order they arrive in.
            const out = try self.emitPath(&js, root);
            var result: Planned = .{ .out = out, .rows = n.rows, .width = n.width, .cost = n.cost };
            if (js.constant_count != 0) {
                const id = try self.newOut(.{ .kind = .result, .rows = n.rows, .width = n.width, .cost = n.cost });
                const start = self.ref_count;
                for (js.constants[0..js.constant_count]) |ref| try self.pushRef(ref);
                self.propFrom(id, .one_time_filter, start, false);
                self.outs[id].first = out;
                result.out = id;
            }
            return result;
        }

        /// Adds FROM items lo..hi of `plan_id` (a join operand) and their
        /// ON clauses; returns the operand's relations.
        fn addItems(self: *Self, js: *JoinState, plan_id: u16, lo: usize, hi: usize) Error!planner.Set {
            const p = self.plan(plan_id);
            var set = try self.addItem(js, plan_id, lo, if (p.sources[lo].group_end != none and lo != 0 and false) p.sources[lo].group_end else lo);
            var i = lo + 1;
            while (i <= hi) {
                const s = &p.sources[i];
                const end: usize = if (s.group_end != none and s.group_end > i and s.group_end <= hi) s.group_end else i;
                const rhs = if (end == i) try self.addItem(js, plan_id, i, i) else try self.addItems(js, plan_id, i, end);
                try self.addJoin(js, plan_id, s.join, s.on, set, rhs);
                set |= rhs;
                i = end + 1;
            }
            return set;
        }

        fn addItem(self: *Self, js: *JoinState, plan_id: u16, item: usize, end: usize) Error!planner.Set {
            _ = end;
            const p = self.plan(plan_id);
            const s = &p.sources[item];
            if (item >= max_items or plan_id >= max_plans) return error.StatementTooComplex;
            if (self.flattenable(s)) {
                self.map[plan_id][item] = .{ .flattened = true };
                const c = self.plan(s.plan);
                const set = try self.addItems(js, s.plan, 0, c.source_count - 1);
                try self.addWhere(js, s.plan, whereOf(c), set);
                return set;
            }
            var rel: planner.Rel = .{ .item = @intCast(item) };
            if (s.family and s.plan != none) {
                rel.kind = .append;
            } else if (s.table) |t| {
                const ti = self.tableInfo(t);
                rel.kind = .table;
                rel.tuples = ti.tuples;
                rel.pages = ti.pages;
                rel.allvisfrac = ti.allvisfrac;
                if (s.sample_method != 0) {
                    rel.sample = self.samplePercent(plan_id, s.sample_percent) / 100.0;
                    rel.sample_system = s.sample_method == 2;
                }
            } else if (s.plan != none and s.plan < max_plans and self.planned[s.plan] != none) {
                const child = &self.outs[self.planned[s.plan]];
                const cp = self.plan(s.plan);
                rel.kind = if (cp.function != none) .function else if (cp.values != none) .values else .subquery;
                rel.tuples = child.rows;
                rel.sub = child.cost;
                rel.width = child.width;
                if (cp.function != none) {
                    rel.tuples = if (cp.series != .none) 1000 else 1000;
                    rel.sub = .{ .total = self.params.cpu_operator_cost * 100 };
                }
            } else if (s.cte != B.no_cte) {
                rel.kind = .cte;
                rel.tuples = 1000;
            } else {
                rel.kind = .function;
                rel.tuples = 1000;
            }
            const r = js.planner.addRel(rel) orelse return error.StatementTooComplex;
            js.rel_plan[r] = plan_id;
            js.rel_item[r] = @intCast(item);
            self.map[plan_id][item] = .{ .rel = r };
            return planner.bit(r);
        }

        fn samplePercent(self: *const Self, plan_id: u16, node: u16) f64 {
            _ = plan_id;
            if (node == none) return 100;
            var n = self.nd(node);
            if (n.kind == .cast) n = self.nd(n.a);
            return switch (n.kind) {
                .int_literal => @floatFromInt(n.integer),
                .decimal_literal => std.fmt.parseFloat(f64, self.source[n.text.start..n.text.end]) catch 100,
                else => 100,
            };
        }

        /// A join of `lhs` and `rhs` by `kind` ON `on`.
        fn addJoin(self: *Self, js: *JoinState, plan_id: u16, kind: ast.JoinKind, on: u16, lhs: planner.Set, rhs: planner.Set) Error!void {
            switch (kind) {
                .first, .cross, .inner => return self.addWhere(js, plan_id, on, lhs | rhs),
                .left, .right, .full => {
                    const left = if (kind == .right) rhs else lhs;
                    const right = if (kind == .right) lhs else rhs;
                    const clause_rels = self.relsOf(plan_id, on, 0);
                    const strict = self.strictRels(plan_id, on);
                    var sj: planner.Special = .{ .kind = if (kind == .full) .full else .left, .syn_lhs = left, .syn_rhs = right, .clause_rels = clause_rels, .strict = strict };
                    // make_outerjoininfo.
                    var min_lhs = clause_rels & left;
                    var min_rhs = clause_rels & right;
                    for (js.planner.specials[0..js.planner.special_count]) |*other| {
                        if (planner.overlap(left, other.syn_rhs)) {
                            if ((planner.overlap(clause_rels, other.syn_rhs) and (!planner.overlap(strict, other.min_rhs))) or other.kind == .full)
                                min_lhs |= other.syn_lhs | other.syn_rhs;
                        }
                        if (planner.overlap(right, other.syn_rhs)) {
                            if (planner.overlap(clause_rels, other.syn_rhs) or !planner.overlap(clause_rels, other.min_lhs) or other.kind == .full or other.kind == .semi or other.kind == .anti or kind == .full)
                                min_rhs |= other.syn_lhs | other.syn_rhs;
                        }
                    }
                    if (min_lhs == 0) min_lhs = left;
                    if (min_rhs == 0) min_rhs = right;
                    if (kind == .full) {
                        min_lhs = left;
                        min_rhs = right;
                    }
                    sj.min_lhs = min_lhs;
                    sj.min_rhs = min_rhs;
                    const index = js.planner.addSpecial(sj) orelse return error.StatementTooComplex;
                    js.special_on[index] = .{ .node = on, .plan = plan_id };
                    try self.addOnClauses(js, plan_id, on, index);
                },
            }
        }

        fn addOnClauses(self: *Self, js: *JoinState, plan_id: u16, root: u16, special: u8) Error!void {
            if (root == none) return;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.addOnClauses(js, plan_id, n.a, special);
                return self.addOnClauses(js, plan_id, n.b, special);
            }
            if (n.kind == .bool_literal and n.boolean) return;
            const sj = js.planner.specials[special];
            const rels = self.relsOf(plan_id, root, 0);
            if (rels != 0 and planner.subset(rels, sj.syn_rhs) and sj.kind != .full) {
                // Pushed down into the nullable side.
                return self.addQual(js, plan_id, root, rels, planner.no_rel, 0);
            }
            return self.addQual(js, plan_id, root, rels, special, sj.min_lhs | sj.min_rhs);
        }

        fn addWhere(self: *Self, js: *JoinState, plan_id: u16, root: u16, scope: planner.Set) Error!void {
            _ = scope;
            if (root == none) return;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.addWhere(js, plan_id, n.a, 0);
                return self.addWhere(js, plan_id, n.b, 0);
            }
            // A constant TRUE qual is no qual (eval_const_expressions).
            if (n.kind == .bool_literal and n.boolean) return;
            // EXISTS / NOT EXISTS / IN (subquery): pull up into semi / anti joins.
            if (try self.pullUpSublink(js, plan_id, root)) return;
            const rels = self.relsOf(plan_id, root, 0);
            if (rels == 0 and !self.hasSublink(root)) {
                if (js.constant_count < js.constants.len) {
                    js.constants[js.constant_count] = .{ .node = root, .plan = plan_id };
                    js.constant_count += 1;
                }
                return;
            }
            return self.addQual(js, plan_id, root, rels, planner.no_rel, 0);
        }

        fn hasSublink(self: *const Self, root: u16) bool {
            if (root == none) return false;
            const n = self.nd(root);
            return switch (n.kind) {
                .scalar_subquery, .exists_subquery, .in_subquery => true,
                .column => false,
                else => self.hasSublink(n.a) or self.hasSublink(n.b) or self.hasSublink(n.c),
            };
        }

        fn pullUpSublink(self: *Self, js: *JoinState, plan_id: u16, root: u16) Error!bool {
            var n = self.nd(root);
            var negated = false;
            if (n.kind == .not_op) {
                negated = true;
                n = self.nd(n.a);
            }
            if (n.kind != .exists_subquery and !(n.kind == .in_subquery and n.op == .eq and !n.negated and !negated)) return false;
            if (n.kind == .exists_subquery and n.negated) negated = !negated;
            const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
            if (child >= self.plans.len or child >= max_plans) return false;
            const c = self.plan(child);
            // simplify_EXISTS_query: an EXISTS ignores a constant LIMIT
            // above zero (or LIMIT NULL) and a GROUP BY without aggregates
            // or HAVING.
            const exists = n.kind == .exists_subquery;
            const limited = c.limit != 0xffffffffffffffff or c.limit_expr != none;
            const limit_dropped = exists and c.limit != 0 and c.limit_expr == none and c.offset == 0 and c.offset_expr == none;
            if (limited and !limit_dropped) return false;
            const group_dropped = exists and c.grouped and c.agg_count == 0 and c.having == none and c.grouping_sets == none and !c.rollup;
            if (c.grouped and !group_dropped) return false;
            if (c.set_op != .none or c.values != none or c.function != none or c.agg_count != 0 or c.window_count != 0 or c.offset != 0 or c.offset_expr != none or c.source_count == 0 or c.set_call_count != 0 or c.general_join) return false;
            for (c.sources[0..c.source_count]) |*cs| if (cs.view != null or cs.sample_method != 0 or cs.lateral) return false;
            if (n.kind == .in_subquery and c.count != 1) return false;
            // Correlation only to this block.
            if (self.outerRefsOf(child, 2) != 0) return false;
            const lhs_all = self.allRels(js);
            self.parent[child] = plan_id;
            self.pulled_up[child] = true;
            self.exists_pulled[child] = exists;
            const rhs = try self.addItems(js, child, 0, c.source_count - 1);
            // Child WHERE: inner restrictions and the correlation quals.
            const corr = self.relsOf(child, whereOf(c), 0) & ~rhs;
            var link_rels = corr;
            if (n.kind == .in_subquery) link_rels |= self.relsOf(plan_id, n.a, 0);
            var sj: planner.Special = .{ .kind = if (negated) .anti else .semi, .syn_lhs = lhs_all, .syn_rhs = rhs, .min_rhs = rhs, .min_lhs = link_rels & lhs_all };
            if (sj.min_lhs == 0) sj.min_lhs = lhs_all;
            const index = js.planner.addSpecial(sj) orelse return error.StatementTooComplex;
            try self.addSemiQuals(js, child, whereOf(c), index, rhs);
            if (n.kind == .in_subquery and c.targets.len > 0) {
                // outer = inner target: a join clause of the semi join.
                try self.addSemiPair(js, plan_id, n.a, child, c.targets[0], index);
            }
            return true;
        }

        fn allRels(self: *const Self, js: *const JoinState) planner.Set {
            _ = self;
            if (js.planner.rel_count == 0) return 0;
            return planner.bit(js.planner.rel_count) - 1;
        }

        fn addSemiQuals(self: *Self, js: *JoinState, child: u16, root: u16, special: u8, rhs: planner.Set) Error!void {
            if (root == none) return;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.addSemiQuals(js, child, n.a, special, rhs);
                return self.addSemiQuals(js, child, n.b, special, rhs);
            }
            const rels = self.relsOf(child, root, 0);
            if (planner.subset(rels, rhs)) return self.addWhere(js, child, root, rhs);
            const sj = js.planner.specials[special];
            return self.addQual(js, child, root, rels, special, sj.min_lhs | sj.min_rhs);
        }

        fn addSemiPair(self: *Self, js: *JoinState, plan_id: u16, outer_expr: u16, child: u16, inner_expr: u16, special: u8) Error!void {
            const left = self.relsOf(plan_id, outer_expr, 0);
            const right = self.relsOf(child, inner_expr, 0);
            const sj = js.planner.specials[special];
            var clause: planner.Clause = .{ .required = left | right, .left = left, .right = right, .special = special, .delay = sj.min_lhs | sj.min_rhs };
            clause.hashable = left != 0 and right != 0;
            clause.mergeable = clause.hashable;
            const ls = self.exprStat(plan_id, outer_expr);
            const rs = self.exprStat(child, inner_expr);
            clause.sel = planner.clampSel(1.0 / @max(@max(ls.nd, rs.nd), 1));
            self.fillSides(&clause, plan_id, outer_expr, child, inner_expr);
            const index = js.planner.addClause(clause) orelse return error.StatementTooComplex;
            // The pair is printed as `outer = inner`: remember both halves.
            js.clause_refs[index] = .{ .node = outer_expr, .plan = plan_id };
            self.semi_inner[index] = .{ .node = inner_expr, .plan = child };
        }

        fn fillSides(self: *Self, clause: *planner.Clause, lplan: u16, a: u16, rplan: u16, b: u16) void {
            if (self.baseColumn(lplan, a)) |c| {
                clause.left_rel = c.rel;
                clause.left_col = c.column;
                if (c.table) |t| {
                    const st = self.columnStat(t, c.column);
                    clause.left_nd = st.nd;
                    clause.left_nd_default = st.nd_default;
                    clause.left_mcv = st.mcv;
                    clause.left_unique = self.columnUnique(t, c.column);
                }
            }
            if (self.baseColumn(rplan, b)) |c| {
                clause.right_rel = c.rel;
                clause.right_col = c.column;
                if (c.table) |t| {
                    const st = self.columnStat(t, c.column);
                    clause.right_nd = st.nd;
                    clause.right_nd_default = st.nd_default;
                    clause.right_mcv = st.mcv;
                    clause.right_unique = self.columnUnique(t, c.column);
                }
            }
            // Semi-join selectivities (eqjoinsel_semi): the fraction of one
            // side's rows that find a match on the other.
            const ln = clause.left_nd;
            const rn = clause.right_nd;
            clause.semi_left = if (rn >= ln) 1.0 else rn / ln;
            clause.semi_right = if (ln >= rn) 1.0 else ln / rn;
        }

        /// One qual: a restriction of one relation or a join clause.
        fn addQual(self: *Self, js: *JoinState, plan_id: u16, root: u16, rels: planner.Set, special: u8, delay: planner.Set) Error!void {
            const sel = self.clauseSel(plan_id, root);
            if (planner.single(rels) and special == planner.no_rel and delay == 0) {
                const r = planner.lowest(rels);
                if (js.restrict_count == max_restrict) return error.StatementTooComplex;
                js.restrict[js.restrict_count] = .{ .ref = .{ .node = root, .plan = plan_id }, .rel = r, .sel = sel };
                js.restrict_count += 1;
                return;
            }
            var clause: planner.Clause = .{ .required = rels, .sel = sel, .special = special, .delay = delay & ~rels };
            const n = self.nd(root);
            if (n.kind == .binary and n.op == .eq) {
                const left = self.relsOf(plan_id, n.a, 0);
                const right = self.relsOf(plan_id, n.b, 0);
                if (left != 0 and right != 0 and !planner.overlap(left, right) and !self.hasSublink(root)) {
                    clause.left = left;
                    clause.right = right;
                    clause.hashable = true;
                    clause.mergeable = true;
                    self.fillSides(&clause, plan_id, n.a, plan_id, n.b);
                }
            }
            const index = js.planner.addClause(clause) orelse return error.StatementTooComplex;
            js.clause_refs[index] = .{ .node = root, .plan = plan_id };
        }

        /// reduce_outer_joins: a WHERE qual strict for the nullable side
        /// makes a left join inner; `rhs.col IS NULL` over a column the join
        /// clause forces non-NULL makes it an anti join.
        fn reduceOuterJoins(self: *Self, js: *JoinState, plan_id: u16) void {
            _ = plan_id;
            const pl = &js.planner;
            for (pl.specials[0..pl.special_count], 0..) |*sj, index| {
                if (sj.kind == .full) {
                    // A full join with a strict WHERE qual over one side
                    // keeps that side's rows only: a left join from it (or
                    // inner, when both sides are forced non-null).
                    var nonnull: planner.Set = 0;
                    for (js.restrict[0..js.restrict_count]) |*rs| {
                        if (rs.rel != planner.no_rel and self.whereAbove(js, rs.ref, sj)) nonnull |= self.strictRels(rs.ref.plan, rs.ref.node);
                    }
                    for (pl.clauses[0..pl.clause_count], 0..) |*c, ci| {
                        if (c.special != planner.no_rel) continue;
                        const ref = js.clause_refs[ci];
                        if (self.whereAbove(js, ref, sj)) nonnull |= self.strictRels(ref.plan, ref.node);
                    }
                    const left_forced = planner.overlap(nonnull, sj.syn_lhs);
                    const right_forced = planner.overlap(nonnull, sj.syn_rhs);
                    if (left_forced and right_forced) {
                        sj.kind = .inner;
                        for (pl.clauses[0..pl.clause_count]) |*c| if (c.special == index) {
                            c.special = planner.no_rel;
                            c.delay = 0;
                        };
                    } else if (left_forced) {
                        sj.kind = .left;
                    } else if (right_forced) {
                        sj.kind = .left;
                        std.mem.swap(planner.Set, &sj.syn_lhs, &sj.syn_rhs);
                        std.mem.swap(planner.Set, &sj.min_lhs, &sj.min_rhs);
                    }
                    continue;
                }
                if (sj.kind != .left) continue;
                var nonnull: planner.Set = 0;
                // WHERE quals (no special) that are strict over the rhs.
                // (A qual an earlier anti join consumed has no relation.)
                for (js.restrict[0..js.restrict_count]) |*rs| {
                    if (rs.rel == planner.no_rel) continue;
                    if (planner.overlap(planner.bit(rs.rel), sj.syn_rhs) and self.whereAbove(js, rs.ref, sj)) nonnull |= self.strictRels(rs.ref.plan, rs.ref.node);
                }
                for (pl.clauses[0..pl.clause_count], 0..) |*c, ci| {
                    if (c.special != planner.no_rel) continue;
                    const ref = js.clause_refs[ci];
                    if (!self.whereAbove(js, ref, sj)) continue;
                    nonnull |= self.strictRels(ref.plan, ref.node);
                }
                if (planner.overlap(nonnull, sj.syn_rhs)) {
                    sj.kind = .inner;
                    // Its ON clauses become ordinary join clauses.
                    for (pl.clauses[0..pl.clause_count]) |*c| if (c.special == index) {
                        c.special = planner.no_rel;
                        c.delay = 0;
                    };
                    continue;
                }
                // Anti join: WHERE rhs_col IS NULL with the ON clause strict for it.
                var r: u8 = 0;
                while (r < js.restrict_count) : (r += 1) {
                    const rs = js.restrict[r];
                    if (rs.rel == planner.no_rel) continue;
                    if (!planner.overlap(planner.bit(rs.rel), sj.syn_rhs)) continue;
                    const node = self.nd(rs.ref.node);
                    if (node.kind != .test_op or node.test_kind != .is_null) continue;
                    if (!planner.overlap(sj.strict, planner.bit(rs.rel))) continue;
                    if (!self.columnInOn(js, index, rs.ref)) continue;
                    sj.kind = .anti;
                    js.restrict[r].sel = 1.0;
                    js.restrict[r].rel = planner.no_rel;
                    break;
                }
            }
            // Delay WHERE quals that read the nullable side of a remaining
            // outer join until that join is formed.
            for (pl.specials[0..pl.special_count]) |*sj| {
                if (sj.kind != .left and sj.kind != .full) continue;
                for (pl.clauses[0..pl.clause_count], 0..) |*c, ci| {
                    if (c.special != planner.no_rel) continue;
                    if (!self.whereAbove(js, js.clause_refs[ci], sj)) continue;
                    if (planner.overlap(c.required, sj.syn_rhs) or (sj.kind == .full and planner.overlap(c.required, sj.syn_lhs))) c.delay |= sj.min_lhs | sj.min_rhs;
                }
                var i: u8 = 0;
                while (i < js.restrict_count) : (i += 1) {
                    const rs = js.restrict[i];
                    if (rs.rel == planner.no_rel) continue;
                    if (!planner.overlap(planner.bit(rs.rel), sj.syn_rhs) and !(sj.kind == .full and planner.overlap(planner.bit(rs.rel), sj.syn_lhs))) continue;
                    if (!self.whereAbove(js, rs.ref, sj)) continue;
                    // Becomes a clause evaluated at the outer join.
                    var clause: planner.Clause = .{ .required = planner.bit(rs.rel), .sel = rs.sel, .delay = (sj.min_lhs | sj.min_rhs) & ~planner.bit(rs.rel) };
                    clause.ops = 1;
                    if (pl.addClause(clause)) |ci| {
                        js.clause_refs[ci] = rs.ref;
                        js.restrict[i].rel = planner.no_rel;
                    }
                }
            }
        }

        // ---- join removal (analyzejoins.c) -------------------------------------------

        /// remove_useless_joins: a left join whose nullable side is one
        /// relation that nothing above the join reads and that the join
        /// clauses prove unique (a unique index, or a grouped / DISTINCT
        /// subquery) can neither add nor drop rows: it goes.
        fn removeUselessJoins(self: *Self, js: *JoinState) void {
            var again = true;
            while (again) {
                again = false;
                const pl = &js.planner;
                for (pl.specials[0..pl.special_count], 0..) |sj, index| {
                    if (sj.kind != .left or !planner.single(sj.syn_rhs)) continue;
                    const r = planner.lowest(sj.syn_rhs);
                    if (pl.rels[r].kind != .table and pl.rels[r].kind != .subquery) continue;
                    if (!self.joinIsRemovable(js, @intCast(index), r)) continue;
                    self.removeRel(js, @intCast(index), r);
                    again = true;
                    break;
                }
            }
        }

        fn joinIsRemovable(self: *Self, js: *JoinState, special: u8, r: u8) bool {
            const pl = &js.planner;
            // Read anywhere but its own ON clause?
            const on = js.special_on[special];
            for (self.plans.items[0..@min(self.plans.len, max_plans)], 0..) |*p, id| {
                if (p.set_op != .none) continue;
                const pid: u16 = @intCast(id);
                const dropped = id < max_plans and self.exists_pulled[id];
                if (!dropped) for (p.targets[0..@min(p.targets.len, p.width)]) |t| if (self.readsRel(js, pid, t, r)) return false;
                if (self.readsRel(js, pid, whereOf(p), r) or self.readsRel(js, pid, p.having, r)) return false;
                if (!dropped) for (p.keys[0..p.key_count]) |k| if (self.readsRel(js, pid, k, r)) return false;
                for (p.aggs[0..p.agg_count]) |*agg| if (self.readsRel(js, pid, agg.arg, r) or self.readsRel(js, pid, agg.filter, r)) return false;
                for (p.sources[0..p.source_count]) |*src| {
                    if (pid == on.plan and src.on == on.node) continue;
                    if (self.readsRel(js, pid, src.on, r)) return false;
                }
            }
            // Columns of r the join equates to the outer side or to constants.
            var equated: u64 = 0;
            for (pl.clauses[0..pl.clause_count]) |*c| {
                if (c.special != special) continue;
                if (!c.hashable) continue;
                if (c.left_rel == r and c.right_rel != r and !planner.overlap(c.right, planner.bit(r))) equated |= @as(u64, 1) << @intCast(@min(c.left_col, 63));
                if (c.right_rel == r and c.left_rel != r and !planner.overlap(c.left, planner.bit(r))) equated |= @as(u64, 1) << @intCast(@min(c.right_col, 63));
            }
            for (js.restrict[0..js.restrict_count]) |*rs| {
                if (rs.rel != r or !self.constEquality(rs.ref)) continue;
                const n = self.nd(rs.ref.node);
                const c = self.baseColumn(rs.ref.plan, if (self.isConst(n.b)) n.a else n.b) orelse continue;
                equated |= @as(u64, 1) << @intCast(@min(c.column, 63));
            }
            if (equated == 0) return false;
            const source = &self.plan(js.rel_plan[r]).sources[js.rel_item[r]];
            if (pl.rels[r].kind == .table) {
                const t = source.table orelse return false;
                const table = &self.tables[t];
                if (table.primary_column) |pk| if (equated & (@as(u64, 1) << @intCast(@min(pk, 63))) != 0) return true;
                for (table.indexes[0..table.index_count]) |*index| {
                    if (!index.unique or index.catalogOnly() or index.expressions.len != 0 or index.predicate.len != 0 or index.key_count == 0 or index.imageKeys()) continue;
                    var all = true;
                    for (index.keys[0..index.key_count]) |k| all = all and equated & (@as(u64, 1) << @intCast(@min(k, 63))) != 0;
                    if (all) return true;
                }
                return false;
            }
            // query_is_distinct_for.
            if (source.plan == none or source.plan >= max_plans) return false;
            const c = self.plan(source.plan);
            if (c.set_op != .none or c.set_call_count != 0) return false;
            if (c.grouping_sets != none or c.rollup) return false;
            const keys = keysOf(c);
            if (keys.len == 0 and c.agg_count != 0) return true;
            if (keys.len != 0) {
                for (keys, 0..) |key, k| {
                    var found = false;
                    for (0..@min(c.count, 64)) |col| {
                        if (equated & (@as(u64, 1) << @intCast(col)) == 0) continue;
                        const t = c.targets[col];
                        const tn = self.nd(t);
                        if ((tn.kind == .column and tn.relation == group_relation and tn.column == k) or self.sameExpr(t, key)) found = true;
                    }
                    if (!found) return false;
                }
                return true;
            }
            if (c.distinct == .all) {
                for (0..@min(c.count, 64)) |col| if (equated & (@as(u64, 1) << @intCast(col)) == 0) return false;
                return true;
            }
            return false;
        }

        /// Whether expression `root` of block `plan_id` reads relation `r`.
        fn readsRel(self: *const Self, js: *const JoinState, plan_id: u16, root: u16, r: u8) bool {
            if (root == none or root >= self.pool.len) return false;
            const n = self.nd(root);
            if (n.kind == .column) {
                if (self.baseColumn(plan_id, root)) |c| if (ownRel(js, c) and c.rel == r) return true;
                return self.readsRel(js, plan_id, n.next, r);
            }
            return self.readsRel(js, plan_id, n.a, r) or self.readsRel(js, plan_id, n.b, r) or self.readsRel(js, plan_id, n.c, r) or self.readsRel(js, plan_id, n.next, r);
        }

        /// Takes relation `r` and special join `special` out of the join
        /// problem; the last relation takes r's number.
        fn removeRel(self: *Self, js: *JoinState, special: u8, r: u8) void {
            const pl = &js.planner;
            // Clauses of the join, and quals on r.
            var ci: usize = 0;
            while (ci < pl.clause_count) {
                const c = pl.clauses[ci];
                if (c.special == special or planner.overlap(c.required, planner.bit(r))) {
                    var j = ci;
                    while (j + 1 < pl.clause_count) : (j += 1) {
                        pl.clauses[j] = pl.clauses[j + 1];
                        js.clause_refs[j] = js.clause_refs[j + 1];
                    }
                    pl.clause_count -= 1;
                    continue;
                }
                ci += 1;
            }
            for (js.restrict[0..js.restrict_count]) |*rs| if (rs.rel == r) {
                rs.rel = planner.no_rel;
            };
            // The special join.
            var sj = special;
            while (sj + 1 < pl.special_count) : (sj += 1) {
                pl.specials[sj] = pl.specials[sj + 1];
                js.special_on[sj] = js.special_on[sj + 1];
            }
            pl.special_count -= 1;
            for (pl.clauses[0..pl.clause_count]) |*c| {
                if (c.special != planner.no_rel and c.special > special) c.special -= 1;
            }
            // r leaves every relation set; the last relation becomes r.
            const last: u8 = pl.rel_count - 1;
            const fix = struct {
                fn f(set: planner.Set, gone: u8, from: u8) planner.Set {
                    var out = set & ~planner.bit(gone);
                    if (from != gone and out & planner.bit(from) != 0) out = (out & ~planner.bit(from)) | planner.bit(gone);
                    return out;
                }
            }.f;
            for (pl.clauses[0..pl.clause_count]) |*c| {
                c.required = fix(c.required, r, last);
                c.left = fix(c.left, r, last);
                c.right = fix(c.right, r, last);
                c.delay = fix(c.delay, r, last);
                if (c.left_rel == last) c.left_rel = r;
                if (c.right_rel == last) c.right_rel = r;
            }
            for (pl.specials[0..pl.special_count]) |*x| {
                x.min_lhs = fix(x.min_lhs, r, last);
                x.min_rhs = fix(x.min_rhs, r, last);
                x.syn_lhs = fix(x.syn_lhs, r, last);
                x.syn_rhs = fix(x.syn_rhs, r, last);
                x.strict = fix(x.strict, r, last);
                x.clause_rels = fix(x.clause_rels, r, last);
            }
            const gone_plan = js.rel_plan[r];
            const gone_item = js.rel_item[r];
            if (gone_plan < max_plans and gone_item < max_items) self.map[gone_plan][gone_item].rel = planner.no_rel;
            if (last != r) {
                pl.rels[r] = pl.rels[last];
                js.rel_plan[r] = js.rel_plan[last];
                js.rel_item[r] = js.rel_item[last];
                js.used[r] = js.used[last];
                for (js.restrict[0..js.restrict_count]) |*rs| if (rs.rel == last) {
                    rs.rel = r;
                };
                const mp = js.rel_plan[r];
                const mi = js.rel_item[r];
                if (mp < max_plans and mi < max_items) self.map[mp][mi].rel = r;
            }
            js.used[last] = 0;
            pl.rel_count -= 1;
        }

        /// Equivalence classes with a constant (generate_base_implied_
        /// equalities_const, reconsider_outer_join_clauses): `a.x = b.y`
        /// with `a.x = 42` gives every member its own `= 42` restriction
        /// and the join clauses between them go; a left join's `outer.x =
        /// inner.y` with the outer column pinned by WHERE moves `inner.y =
        /// 42` into the nullable side.
        fn constClasses(self: *Self, js: *JoinState) Error!void {
            const pl = &js.planner;
            const Member = struct { rel: u8, col: u16, class: u8 };
            var members: [32]Member = undefined;
            var member_count: usize = 0;
            // Each class's constant (a node and its plan), if any.
            var constant: [32]?Ref = @splat(null);
            const find = struct {
                fn f(list: []Member, rel: u8, col: u16) ?usize {
                    for (list, 0..) |m, i| if (m.rel == rel and m.col == col) return i;
                    return null;
                }
            }.f;
            // Constant restrictions first: each starts a class.
            for (js.restrict[0..js.restrict_count]) |*rs| {
                if (rs.rel == planner.no_rel or !self.constEquality(rs.ref)) continue;
                const n = self.nd(rs.ref.node);
                const col_side = if (self.isConst(n.b)) n.a else n.b;
                const const_side = if (self.isConst(n.b)) n.b else n.a;
                const c = self.baseColumn(rs.ref.plan, col_side) orelse continue;
                if (c.rel != rs.rel) continue;
                if (find(members[0..member_count], c.rel, c.column)) |at| {
                    if (constant[members[at].class] == null) constant[members[at].class] = .{ .node = const_side, .plan = rs.ref.plan };
                    continue;
                }
                if (member_count == members.len) return;
                members[member_count] = .{ .rel = c.rel, .col = c.column, .class = @intCast(member_count) };
                constant[member_count] = .{ .node = const_side, .plan = rs.ref.plan };
                member_count += 1;
            }
            if (member_count == 0) return;
            // Inner join equalities merge classes.
            var merged = true;
            while (merged) {
                merged = false;
                for (pl.clauses[0..pl.clause_count]) |*c| {
                    if (c.special != planner.no_rel or c.delay != 0 or !c.hashable) continue;
                    if (c.left_rel == planner.no_rel or c.right_rel == planner.no_rel) continue;
                    const a = find(members[0..member_count], c.left_rel, c.left_col);
                    const b = find(members[0..member_count], c.right_rel, c.right_col);
                    if (a == null and b == null) continue;
                    if (a != null and b != null) {
                        const ca = members[a.?].class;
                        const cb = members[b.?].class;
                        if (ca == cb) continue;
                        for (members[0..member_count]) |*m| if (m.class == cb) {
                            m.class = ca;
                        };
                        if (constant[ca] == null) constant[ca] = constant[cb];
                        merged = true;
                        continue;
                    }
                    if (member_count == members.len) return;
                    const known = a orelse b.?;
                    members[member_count] = if (a == null) .{ .rel = c.left_rel, .col = c.left_col, .class = members[known].class } else .{ .rel = c.right_rel, .col = c.right_col, .class = members[known].class };
                    member_count += 1;
                    merged = true;
                }
            }
            // Derived restrictions, and the join clauses they replace.
            var ci: usize = 0;
            while (ci < pl.clause_count) {
                const c = pl.clauses[ci];
                const ref = js.clause_refs[ci];
                var drop = false;
                if (c.hashable and c.left_rel != planner.no_rel and c.right_rel != planner.no_rel and c.delay == 0) {
                    const n = self.nd(ref.node);
                    const a = find(members[0..member_count], c.left_rel, c.left_col);
                    const b = find(members[0..member_count], c.right_rel, c.right_col);
                    if (c.special == planner.no_rel) {
                        if (a != null and b != null and members[a.?].class == members[b.?].class and constant[members[a.?].class] != null) {
                            const k = constant[members[a.?].class].?;
                            try self.deriveConst(js, c.left_rel, n.a, ref.plan, k);
                            try self.deriveConst(js, c.right_rel, n.b, ref.plan, k);
                            drop = true;
                        }
                    } else if (c.special < pl.special_count and pl.specials[c.special].kind == .left) {
                        const sj = &pl.specials[c.special];
                        // The outer side pinned by a constant (from WHERE).
                        const left_outer = planner.overlap(planner.bit(c.left_rel), sj.syn_lhs) and planner.overlap(planner.bit(c.right_rel), sj.syn_rhs);
                        const right_outer = planner.overlap(planner.bit(c.right_rel), sj.syn_lhs) and planner.overlap(planner.bit(c.left_rel), sj.syn_rhs);
                        if (left_outer and a != null and constant[members[a.?].class] != null and self.pinnedOutside(js, members[0..member_count], constant[0..], members[a.?].class, sj.syn_rhs)) {
                            try self.deriveConst(js, c.right_rel, n.b, ref.plan, constant[members[a.?].class].?);
                            drop = true;
                        } else if (right_outer and b != null and constant[members[b.?].class] != null and self.pinnedOutside(js, members[0..member_count], constant[0..], members[b.?].class, sj.syn_rhs)) {
                            try self.deriveConst(js, c.left_rel, n.a, ref.plan, constant[members[b.?].class].?);
                            drop = true;
                        }
                    }
                }
                if (!drop) {
                    ci += 1;
                    continue;
                }
                // Remove clause ci (indices only matter after the search).
                var j = ci;
                while (j + 1 < pl.clause_count) : (j += 1) {
                    pl.clauses[j] = pl.clauses[j + 1];
                    js.clause_refs[j] = js.clause_refs[j + 1];
                }
                pl.clause_count -= 1;
            }
        }

        /// A class whose constant comes from a qual outside `nullable`.
        fn pinnedOutside(self: *const Self, js: *const JoinState, members: anytype, constant: []const ?Ref, class: u8, nullable: planner.Set) bool {
            _ = self;
            _ = constant;
            for (members) |m| {
                if (m.class != class) continue;
                if (planner.overlap(planner.bit(m.rel), nullable)) continue;
                for (js.restrict[0..js.restrict_count]) |*rs| if (rs.rel == m.rel) return true;
            }
            return false;
        }

        /// Adds `column = constant` to relation `rel` unless it has it.
        fn deriveConst(self: *Self, js: *JoinState, rel: u8, column: u16, plan_id: u16, k: Ref) Error!void {
            const c = self.baseColumn(plan_id, column) orelse return;
            for (js.restrict[0..js.restrict_count]) |*rs| {
                if (rs.rel != rel or !self.constEquality(rs.ref)) continue;
                const n = self.nd(rs.ref.node);
                const col_side = if (self.isConst(n.b)) n.a else n.b;
                const other = self.baseColumn(rs.ref.plan, col_side) orelse continue;
                if (other.column == c.column) return;
            }
            if (js.restrict_count == max_restrict) return error.StatementTooComplex;
            const node = self.pool.add(.{ .kind = .binary, .op = .eq, .a = column, .b = k.node }) catch return error.StatementTooComplex;
            js.restrict[js.restrict_count] = .{ .ref = .{ .node = node, .plan = plan_id }, .rel = rel, .sel = self.clauseSel(plan_id, node) };
            js.restrict_count += 1;
        }

        /// WHERE quals were recorded with their plan; ON quals are not
        /// pushed WHERE quals. A restriction whose node is a conjunct of its
        /// plan's WHERE is a WHERE qual.
        /// A WHERE qual sits above outer join `sj` (reduce_outer_joins and
        /// qual placement): a pulled-up subquery's own WHERE inside one
        /// side of the join stays below it.
        fn whereAbove(self: *const Self, js: *const JoinState, ref: Ref, sj: *const planner.Special) bool {
            if (!self.isPushedWhere(ref)) return false;
            const block = self.blockRels(js, ref.plan);
            if (block == 0) return true;
            if (planner.subset(block, sj.syn_rhs)) return false;
            if (sj.kind == .full and planner.subset(block, sj.syn_lhs)) return false;
            return true;
        }

        /// The relations of block `plan_id` and the blocks flattened into it.
        fn blockRels(self: *const Self, js: *const JoinState, plan_id: u16) planner.Set {
            var set: planner.Set = 0;
            for (0..js.planner.rel_count) |r| {
                var p = js.rel_plan[r];
                var hops: usize = 0;
                while (p != none and hops < max_plans) : (hops += 1) {
                    if (p == plan_id) {
                        set |= planner.bit(@intCast(r));
                        break;
                    }
                    if (p >= max_plans) break;
                    p = self.parent[p];
                }
            }
            return set;
        }

        fn isPushedWhere(self: *const Self, ref: Ref) bool {
            const p = self.plan(ref.plan);
            return self.conjunctOf(whereOf(p), ref.node);
        }

        fn conjunctOf(self: *const Self, root: u16, target: u16) bool {
            if (root == none) return false;
            if (root == target) return true;
            const n = self.nd(root);
            if (n.kind != .and_op) return false;
            return self.conjunctOf(n.a, target) or self.conjunctOf(n.b, target);
        }

        fn columnInOn(self: *const Self, js: *const JoinState, special: usize, ref: Ref) bool {
            const node = self.nd(ref.node);
            const target = self.baseColumn(ref.plan, node.a) orelse return false;
            for (js.planner.clauses[0..js.planner.clause_count]) |*c| {
                if (c.special != special) continue;
                if (c.left_rel == target.rel and c.left_col == target.column) return true;
                if (c.right_rel == target.rel and c.right_col == target.column) return true;
            }
            return false;
        }

        /// Relation sizes after restrictions, widths and index matches.
        fn finishRels(self: *Self, js: *JoinState, plan_id: u16) Error!void {
            _ = plan_id;
            const pl = &js.planner;
            // Columns used: every column reference anywhere in the statement
            // that resolves to a relation of this planner.
            for (self.plans.items[0..@min(self.plans.len, max_plans)], 0..) |*p, id| {
                if (p.set_op != .none) continue;
                const pid: u16 = @intCast(id);
                const dropped = id < max_plans and self.exists_pulled[id];
                if (!dropped) for (p.targets[0..@min(p.targets.len, p.width)]) |t| self.markUsed(js, pid, t);
                self.markUsed(js, pid, whereOf(p));
                self.markUsed(js, pid, p.having);
                if (!dropped) for (p.keys[0..p.key_count]) |k| self.markUsed(js, pid, k);
                for (p.aggs[0..p.agg_count]) |*agg| {
                    self.markUsed(js, pid, agg.arg);
                    self.markUsed(js, pid, agg.filter);
                }
                for (p.sources[0..p.source_count]) |*s| self.markUsed(js, pid, s.on);
            }
            for (pl.rels[0..pl.rel_count], 0..) |*rel, r| {
                var sel: f64 = 1;
                var quals: u8 = 0;
                for (js.restrict[0..js.restrict_count]) |*rs| if (rs.rel == r) {
                    sel *= rs.sel;
                    quals += 1;
                };
                sel = self.rangePairs(js, @intCast(r), sel);
                rel.sel = sel;
                rel.quals = quals;
                if (rel.kind == .table) {
                    const t = self.plan(js.rel_plan[r]).sources[js.rel_item[r]].table.?;
                    const table = &self.tables[t];
                    var width: f64 = 0;
                    for (0..table.column_count) |c| if (js.used[r] & (@as(u64, 1) << @intCast(@min(c, 63))) != 0) {
                        width += self.columnStat(t, @intCast(c)).width;
                    };
                    rel.width = width;
                    try self.matchIndexes(js, @intCast(r), t);
                }
                if (rel.kind == .append) try self.finishFamily(js, @intCast(r));
            }
        }

        /// clauselist_selectivity's range pairs: `x > a AND x < b` on one
        /// column with default estimates uses DEFAULT_RANGE_INEQ_SEL.
        fn rangePairs(self: *Self, js: *const JoinState, r: u8, sel: f64) f64 {
            var low: ?usize = null;
            var high: ?usize = null;
            for (js.restrict[0..js.restrict_count], 0..) |*rs, i| {
                if (rs.rel != r) continue;
                const n = self.nd(rs.ref.node);
                if (n.kind != .binary) continue;
                if (rs.sel != planner.default_ineq_sel) continue;
                switch (n.op) {
                    .gt, .ge => low = i,
                    .lt, .le => high = i,
                    else => {},
                }
            }
            if (low != null and high != null) {
                const a = self.baseColumn(js.restrict[low.?].ref.plan, self.nd(js.restrict[low.?].ref.node).a);
                const b = self.baseColumn(js.restrict[high.?].ref.plan, self.nd(js.restrict[high.?].ref.node).a);
                if (a != null and b != null and a.?.column == b.?.column) {
                    return sel / (planner.default_ineq_sel * planner.default_ineq_sel) * planner.default_range_ineq_sel;
                }
            }
            return sel;
        }

        /// A column of one of this planner's relations (every block's
        /// planner numbers its relations from 0).
        fn ownRel(js: *const JoinState, c: BaseColumn) bool {
            if (c.rel >= js.planner.rel_count) return false;
            return js.rel_plan[c.rel] == c.plan and js.rel_item[c.rel] == c.item;
        }

        fn markUsed(self: *const Self, js: *JoinState, plan_id: u16, root: u16) void {
            if (root == none or root >= self.pool.len) return;
            const n = self.nd(root);
            if (n.kind == .column) {
                if (n.star) {
                    // Whole-row reference: every column.
                    if (self.baseColumn(plan_id, root)) |c| if (ownRel(js, c)) {
                        js.used[c.rel] = ~@as(u64, 0);
                    };
                }
                if (self.baseColumn(plan_id, root)) |c| if (ownRel(js, c)) {
                    const source = &self.plan(js.rel_plan[c.rel]).sources[js.rel_item[c.rel]];
                    if (source.table != null or source.family or source.plan != none) {
                        js.used[c.rel] |= @as(u64, 1) << @intCast(@min(c.column, 63));
                    }
                };
                self.markUsed(js, plan_id, n.next);
                return;
            }
            self.markUsed(js, plan_id, n.a);
            self.markUsed(js, plan_id, n.b);
            self.markUsed(js, plan_id, n.c);
            self.markUsed(js, plan_id, n.next);
        }

        /// match_restriction_clauses_to_index for every index of `t`.
        fn matchIndexes(self: *Self, js: *JoinState, r: u8, t: usize) Error!void {
            const table = &self.tables[t];
            const rel = &js.planner.rels[r];
            const ti = self.tableInfo(t);
            var count: u8 = 0;
            // The primary key first when the table has a single-column one.
            var slot: usize = 0;
            while (slot < table.index_count + 1 and count < planner.max_indexes) : (slot += 1) {
                var keys: [4]u16 = @splat(0xffff);
                var key_count: u8 = 0;
                var unique = false;
                var hash = false;
                var handle: u16 = 0;
                var includes: u64 = 0;
                if (slot == table.index_count) {
                    const pk = table.primary_column orelse continue;
                    keys[0] = @intCast(pk);
                    key_count = 1;
                    unique = true;
                    handle = pkey_index;
                } else {
                    const index = &table.indexes[slot];
                    if (index.catalogOnly() or index.expressions.len != 0 or index.predicate.len != 0 or index.imageKeys()) continue;
                    key_count = @intCast(@min(index.key_count, 4));
                    for (0..key_count) |k| keys[k] = @intCast(index.keys[k]);
                    for (index.includes[0..index.include_count]) |c| includes |= @as(u64, 1) << @intCast(@min(c, 63));
                    unique = index.unique;
                    hash = index.hash;
                    handle = @intCast(slot);
                }
                var entry: planner.Index = .{ .handle = handle, .unique = unique, .hash = hash, .keys = keys, .key_count = key_count, .ordered = !hash };
                entry.tuples = ti.tuples;
                const pages = planner.btreePages(ti.tuples, 8.0 * @as(f64, @floatFromInt(key_count)));
                entry.pages = pages.pages;
                entry.height = pages.height;
                // Quals on key columns.
                var eq_prefix: u8 = 0;
                var bound: f64 = 1;
                var all_eq = true;
                for (keys[0..key_count], 0..) |key, k| {
                    var has_eq = false;
                    for (js.restrict[0..js.restrict_count], 0..) |*rs, i| {
                        if (rs.rel != r) continue;
                        const op = self.indexOp(rs.ref, r, key) orelse continue;
                        if (hash and op != .eq) continue;
                        entry.quals += 1;
                        entry.qual_mask |= @as(u64, 1) << @intCast(@min(i, 63));
                        entry.sel *= rs.sel;
                        if (op == .eq) has_eq = true;
                        if (k == eq_prefix) bound *= rs.sel;
                        if (op == .in_list) {
                            entry.sa_scans *= @max(1.0, self.listLength(rs.ref.node));
                        }
                    }
                    if (has_eq and k == eq_prefix) eq_prefix += 1 else all_eq = false;
                    if (hash) break;
                }
                entry.bound_sel = bound;
                entry.eq_unique = unique and all_eq and eq_prefix == key_count;
                if (key_count > 0) {
                    const st = self.columnStat(t, keys[0]);
                    entry.correlation = st.correlation;
                }
                // Covering: every used column is a key or INCLUDE column.
                var covered: u64 = includes;
                for (keys[0..key_count]) |k| covered |= @as(u64, 1) << @intCast(@min(k, 63));
                entry.covering = js.used[r] & ~covered == 0 and !hash;
                rel.indexes[count] = entry;
                count += 1;
            }
            rel.index_count = count;
        }

        const IndexOp = enum { eq, range, null_test, in_list };

        /// Whether qual `ref` is an indexable condition on column `key` of
        /// relation `r` (`key op const`, `const op key`, IS NULL, IN).
        fn indexOp(self: *const Self, ref: Ref, r: u8, key: u16) ?IndexOp {
            const n = self.nd(ref.node);
            switch (n.kind) {
                .binary => {
                    const op: IndexOp = switch (n.op) {
                        .eq => .eq,
                        .lt, .le, .gt, .ge => .range,
                        else => return null,
                    };
                    if (self.baseColumn(ref.plan, n.a)) |c| if (c.rel == r and c.column == key and self.relsOf(ref.plan, n.b, 0) & planner.bit(r) == 0) return op;
                    if (self.baseColumn(ref.plan, n.b)) |c| if (c.rel == r and c.column == key and self.relsOf(ref.plan, n.a, 0) & planner.bit(r) == 0) return op;
                    return null;
                },
                .test_op => {
                    if (n.test_kind != .is_null and n.test_kind != .is_not_null) return null;
                    const c = self.baseColumn(ref.plan, n.a) orelse return null;
                    return if (c.rel == r and c.column == key) .null_test else null;
                },
                .in_list => {
                    if (n.negated) return null;
                    const c = self.baseColumn(ref.plan, n.a) orelse return null;
                    return if (c.rel == r and c.column == key) .in_list else null;
                },
                .between => {
                    const c = self.baseColumn(ref.plan, n.a) orelse return null;
                    return if (c.rel == r and c.column == key and !n.negated) .range else null;
                },
                else => return null,
            }
        }

        fn listLength(self: *const Self, root: u16) f64 {
            var count: f64 = 0;
            var item = self.nd(root).b;
            while (item != none) : (item = self.nd(item).next) count += 1;
            return count;
        }

        // ---- path -> output tree ----------------------------------------------------

        fn emitPath(self: *Self, js: *JoinState, id: u16) Error!u16 {
            const n = js.planner.pathNode(id).*;
            switch (n.kind) {
                .seq_scan, .index_scan, .index_only_scan, .bitmap_heap_scan, .sample_scan, .subquery_scan, .function_scan, .values_scan, .cte_scan, .result => return self.emitScan(js, n),
                .material => {
                    const child = try self.emitPath(js, n.outer);
                    return self.wrap(.material, child, n.rows, n.width, n.cost);
                },
                .memoize => {
                    const child = try self.emitPath(js, n.outer);
                    const out = try self.wrap(.memoize, child, n.rows, n.width, n.cost);
                    const start = self.ref_count;
                    for (js.planner.clauses[0..js.planner.clause_count], 0..) |*c, ci| {
                        if (n.cond & (@as(u64, 1) << @intCast(ci)) == 0) continue;
                        const ref = js.clause_refs[ci];
                        const node = self.nd(ref.node);
                        // The outer side of the equality.
                        const outer_left = !planner.subset(c.left, n.set);
                        try self.pushRef(.{ .node = if (outer_left) node.a else node.b, .plan = ref.plan });
                    }
                    if (self.ref_count != start) self.addProp(out, .{ .label = .cache_key, .start = start, .len = self.ref_count - start, .prefix = true, .count = 0xffff });
                    return out;
                },
                .nest_loop, .hash_join, .merge_join => {
                    const kind: Kind = switch (n.kind) {
                        .nest_loop => .nest_loop,
                        .hash_join => .hash_join,
                        else => .merge_join,
                    };
                    const out = try self.newOut(.{ .kind = kind, .join = n.join, .rows = n.rows, .width = n.width, .cost = n.cost });
                    self.memberAliases(js, id, out);
                    // Conditions.
                    if (n.kind != .nest_loop) {
                        const start = self.ref_count;
                        try self.pushClauses(js, n.cond, js.planner.pathNode(n.outer).set);
                        self.propFrom(out, if (n.kind == .hash_join) .hash_cond else .merge_cond, start, true);
                    }
                    var start = self.ref_count;
                    try self.pushClauses(js, n.filter, 0);
                    self.propFrom(out, .join_filter, start, true);
                    start = self.ref_count;
                    try self.pushClauses(js, n.other, 0);
                    self.propFrom(out, .filter, start, true);
                    var outer = try self.emitPath(js, n.outer);
                    var inner = try self.emitPath(js, n.inner);
                    const on = js.planner.pathNode(n.outer);
                    const in = js.planner.pathNode(n.inner);
                    if (n.kind == .hash_join) {
                        inner = try self.wrap(.hash, inner, in.rows, in.width, in.cost);
                    } else if (n.kind == .merge_join) {
                        if (n.sort_outer) {
                            outer = try self.wrap(.sort, outer, on.rows, on.width, on.cost);
                            try self.sortKeysFor(js, outer, n.cond, on.set);
                        }
                        if (n.sort_inner) {
                            inner = try self.wrap(.sort, inner, in.rows, in.width, in.cost);
                            try self.sortKeysFor(js, inner, n.cond, in.set);
                        }
                        if (n.material_inner) inner = try self.wrap(.material, inner, in.rows, in.width, in.cost);
                    }
                    self.outs[out].first = outer;
                    self.outs[outer].next = inner;
                    return out;
                },
                .sort => return self.emitPath(js, n.outer),
                .append => {
                    const list = js.planner.append_list[n.outer..][0..n.inner];
                    // A lone child replaces the Append.
                    if (list.len == 1) return self.emitPath(js, list[0]);
                    const out = try self.newOut(.{ .kind = .append, .rows = n.rows, .width = n.width, .cost = n.cost });
                    var last: u16 = none;
                    for (list) |child| {
                        const c = try self.emitPath(js, child);
                        if (last == none) self.outs[out].first = c else self.outs[last].next = c;
                        last = c;
                    }
                    return out;
                },
                .dummy => {
                    const out = try self.newOut(.{ .kind = .result, .rows = 0, .width = n.width });
                    self.addProp(out, .{ .label = .one_time_filter, .start = self.ref_count, .len = 0 });
                    return out;
                },
            }
        }

        /// The family members a join's sides scan (their refnames print
        /// the join's quals).
        fn memberAliases(self: *Self, js: *const JoinState, id: u16, out: u16) void {
            const n = js.planner.nodes[id];
            if (n.member != planner.no_rel and js.planner.rels[n.rel].member_count > 1) {
                const fi: u8 = @intCast(js.planner.members[n.member].member_id);
                for (&self.outs[out].aliases) |*slot| {
                    if (slot.* == fi) return;
                    if (slot.* == 0xff) {
                        slot.* = fi;
                        return;
                    }
                }
                return;
            }
            switch (n.kind) {
                .nest_loop, .hash_join, .merge_join => {
                    self.memberAliases(js, n.outer, out);
                    self.memberAliases(js, n.inner, out);
                },
                .material, .memoize, .sort => self.memberAliases(js, n.outer, out),
                else => {},
            }
        }

        /// Clauses of `mask`, each equality printed outer side first.
        fn pushClauses(self: *Self, js: *JoinState, mask: u64, outer: planner.Set) Error!void {
            for (js.planner.clauses[0..js.planner.clause_count], 0..) |*c, ci| {
                if (mask & (@as(u64, 1) << @intCast(ci)) == 0) continue;
                // Hash / merge conditions read outer = inner.
                const switched = outer != 0 and c.hashable and c.left != 0 and !planner.subset(c.left, outer) and self.semi_inner[ci].node == none;
                const ref = js.clause_refs[ci];
                try self.pushRef(.{ .node = ref.node, .plan = ref.plan | @as(u16, if (switched) 0x4000 else 0) });
                if (self.semi_inner[ci].node != none) {
                    // A semi-join pair: printed as `outer = inner` (a
                    // synthesized equality: two refs flagged by count).
                    try self.pushRef(self.semi_inner[ci]);
                    self.refs[self.ref_count - 2].plan |= 0x8000;
                }
            }
        }

        fn sortKeysFor(self: *Self, js: *JoinState, out: u16, mask: u64, side: planner.Set) Error!void {
            const start = self.ref_count;
            for (js.planner.clauses[0..js.planner.clause_count], 0..) |*c, ci| {
                if (mask & (@as(u64, 1) << @intCast(ci)) == 0) continue;
                const ref = js.clause_refs[ci];
                if (self.semi_inner[ci].node != none) {
                    try self.pushRef(if (planner.subset(c.left, side)) ref else self.semi_inner[ci]);
                    continue;
                }
                const node = self.nd(ref.node);
                try self.pushRef(.{ .node = if (planner.subset(c.left, side)) node.a else node.b, .plan = ref.plan });
            }
            if (self.ref_count != start) self.addProp(out, .{ .label = .sort_key, .start = start, .len = self.ref_count - start, .prefix = true, .count = 0xffff });
        }

        /// FROM item `item` of `plan_id` is a VALUES list: the name of its
        /// "*VALUES*" scan (PostgreSQL pulls the subquery up, so its rows
        /// and columns print as "*VALUES*".columnN).
        fn valuesName(self: *const Self, plan_id: u16, item: usize) ?u8 {
            if (plan_id >= self.plans.len) return null;
            const p = self.plan(plan_id);
            if (item >= p.source_count) return null;
            const s = &p.sources[item];
            if (s.plan == none or s.plan >= max_plans or self.planned[s.plan] == none) return null;
            if (self.plan(s.plan).values == none) return null;
            const o = &self.outs[self.planned[s.plan]];
            if (o.kind != .values_scan or o.name == 0xff) return null;
            return o.name;
        }

        fn emitScan(self: *Self, js: *JoinState, n: planner.Node) Error!u16 {
            const r = n.rel;
            const plan_id = js.rel_plan[r];
            const item = js.rel_item[r];
            const s = &self.plan(plan_id).sources[item];
            const member = n.member != planner.no_rel;
            const fm: ?*const FamilyMember = if (member) &self.fam[js.planner.members[n.member].member_id] else null;
            // A lone surviving member takes the parent's name (the parent
            // is not in the plan).
            const lone = member and js.planner.rels[r].member_count == 1;
            const name = if (fm != null and !lone) fm.?.name else if (plan_id < max_plans and item < max_items) self.refname[plan_id][item] else 0xff;
            const rel = if (member) &js.planner.members[n.member] else &js.planner.rels[r];
            switch (n.kind) {
                .subquery_scan, .function_scan, .values_scan, .cte_scan => {
                    const kind: Kind = switch (n.kind) {
                        .subquery_scan => .subquery_scan,
                        .function_scan => .function_scan,
                        .values_scan => .values_scan,
                        else => .cte_scan,
                    };
                    // A VALUES list in FROM scans the pulled-up "*VALUES*" entry.
                    const scan_name = if (kind == .values_scan) (self.valuesName(plan_id, item) orelse name) else name;
                    const out = try self.newOut(.{ .kind = kind, .name = scan_name, .rows = n.rows, .width = n.width, .cost = n.cost, .table = null, .item_plan = plan_id, .item = item });
                    try self.restrictProps(js, out, r, 0, .filter);
                    // show_scan_qual: a Subquery Scan always qualifies.
                    if (kind == .subquery_scan) for (self.outs[out].props[0..self.outs[out].prop_count]) |*prop| {
                        prop.prefix = true;
                    };
                    if (kind == .subquery_scan and s.plan != none and s.plan < max_plans and self.planned[s.plan] != none) {
                        self.outs[out].first = self.planned[s.plan];
                        const count = @min(self.plan(s.plan).count, 64);
                        const all: u64 = if (count == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(count)) - 1;
                        self.outs[out].full_tlist = js.used[r] & all == all;
                    }
                    if (kind == .values_scan or kind == .function_scan) {
                        // Pulled-up VALUES / function: the child is the scan itself.
                        if (s.plan != none and s.plan < max_plans and self.planned[s.plan] != none) {
                            const child = &self.outs[self.planned[s.plan]];
                            if (child.kind == kind and child.first == none) {
                                self.outs[out].first = none;
                            }
                        }
                    }
                    return out;
                },
                else => {},
            }
            const t = if (fm) |f| f.slot else s.table;
            var kind: Kind = switch (n.kind) {
                .index_scan => .index_scan,
                .index_only_scan => .index_only_scan,
                .bitmap_heap_scan => .bitmap_heap_scan,
                .sample_scan => .sample_scan,
                else => .seq_scan,
            };
            if (kind == .seq_scan and n.kind == .result) kind = .result;
            const out = try self.newOut(.{ .kind = kind, .name = name, .table = t, .rows = n.rows, .width = n.width, .cost = n.cost, .item_plan = plan_id, .item = item });
            if (kind == .seq_scan or kind == .sample_scan) {
                try self.restrictProps(js, out, r, 0, .filter);
                return out;
            }
            const index = &rel.indexes[n.index];
            self.outs[out].index = index.handle;
            const mask = index.qual_mask;
            if (kind == .bitmap_heap_scan) {
                const start = self.ref_count;
                try self.pushIndexConds(js, r, index, n.cond);
                self.propFrom(out, .recheck_cond, start, false);
                try self.restrictProps(js, out, r, mask, .filter);
                const child = try self.newOut(.{ .kind = .bitmap_index_scan, .table = t, .index = index.handle, .rows = n.rows, .width = 0, .item_plan = plan_id, .item = item });
                const s2 = self.ref_count;
                try self.pushIndexConds(js, r, index, n.cond);
                self.propFrom(child, .index_cond, s2, false);
                self.outs[out].first = child;
                return out;
            }
            const start = self.ref_count;
            try self.pushIndexConds(js, r, index, n.cond);
            self.propFrom(out, .index_cond, start, false);
            try self.restrictProps(js, out, r, mask, .filter);
            self.outs[out].backward = n.backward;
            return out;
        }

        /// Index quals in index column order, then the parameterized ones.
        fn pushIndexConds(self: *Self, js: *JoinState, r: u8, index: *const planner.Index, cond: u64) Error!void {
            for (index.keys[0..index.key_count]) |key| {
                for (js.restrict[0..js.restrict_count], 0..) |*rs, i| {
                    if (index.qual_mask & (@as(u64, 1) << @intCast(@min(i, 63))) == 0) continue;
                    if (self.indexOp(rs.ref, r, key) == null) continue;
                    try self.pushRef(rs.ref);
                }
                for (js.planner.clauses[0..js.planner.clause_count], 0..) |*c, ci| {
                    if (cond & (@as(u64, 1) << @intCast(ci)) == 0) continue;
                    const col = if (c.left_rel == r) c.left_col else c.right_col;
                    if (col != key) continue;
                    // Printed with the indexed column on the left.
                    const ref = js.clause_refs[ci];
                    if (self.semi_inner[ci].node != none) {
                        try self.pushRef(self.semi_inner[ci]);
                        try self.pushRef(ref);
                        self.refs[self.ref_count - 2].plan |= 0x8000;
                        continue;
                    }
                    if (c.right_rel == r and c.right_col == key) {
                        try self.pushRef(.{ .node = ref.node, .plan = ref.plan | 0x4000 });
                    } else try self.pushRef(ref);
                }
            }
        }

        /// A relation's quals in baserestrictinfo order: clauses kept as
        /// written first, then `column = constant` equalities, which
        /// PostgreSQL turns into equivalence classes and regenerates after
        /// them (generate_base_implied_equalities); sublinks last
        /// (order_qual_clauses puts the costly ones at the end).
        fn restrictProps(self: *Self, js: *JoinState, out: u16, r: u8, skip: u64, label: Label) Error!void {
            const start = self.ref_count;
            for (0..3) |pass| {
                for (js.restrict[0..js.restrict_count], 0..) |*rs, i| {
                    if (rs.rel != r) continue;
                    if (skip & (@as(u64, 1) << @intCast(@min(i, 63))) != 0) continue;
                    const rank: usize = if (self.hasSublink(rs.ref.node)) 2 else if (self.constEquality(rs.ref)) 1 else 0;
                    if (rank != pass) continue;
                    try self.pushRef(rs.ref);
                }
            }
            self.propFrom(out, label, start, false);
        }

        /// `column = constant` (either way round): an equivalence class
        /// member with a constant.
        fn constEquality(self: *const Self, ref: Ref) bool {
            const n = self.nd(ref.node);
            if (n.kind != .binary or n.op != .eq) return false;
            if (self.baseColumn(ref.plan, n.a) != null and self.isConst(n.b)) return true;
            if (self.baseColumn(ref.plan, n.b) != null and self.isConst(n.a)) return true;
            return false;
        }

        fn pushConjuncts(self: *Self, plan_id: u16, root: u16) Error!void {
            if (root == none) return;
            const n = self.nd(root);
            if (n.kind == .and_op) {
                try self.pushConjuncts(plan_id, n.a);
                return self.pushConjuncts(plan_id, n.b);
            }
            try self.pushRef(.{ .node = root, .plan = plan_id });
        }

        // ---- ordered scans (query_pathkeys) ---------------------------------------------

        /// The ordering the upper plan wants from a block's single relation
        /// (root->query_pathkeys): ORDER BY's keys, or DISTINCT ON's needed
        /// keys (the binder puts them first in the plan's order), without
        /// the redundant ones (pinned to a constant by WHERE, or equal to an
        /// earlier key).
        const Want = struct {
            col: [8]u16 = undefined,
            desc: [8]bool = undefined,
            nulls_first: [8]bool = undefined,
            count: u8 = 0,
            /// DISTINCT ON without ORDER BY: the keys may come in any order.
            any_order: bool = false,
            /// DISTINCT ON whose keys are all redundant: one row (Limit 1).
            limit_one: bool = false,
        };

        /// The statement's own ORDER BY (the binder appends DISTINCT ON's
        /// keys to the plan's order).
        fn userOrdered(self: *const Self, plan_id: u16) bool {
            const p = self.plan(plan_id);
            if (p.block == none or p.block >= self.pool.queries.len) return true;
            return self.pool.queries[p.block].order_count != 0;
        }

        /// Whether a column of relation `r` is pinned to a constant by an
        /// equality restriction (its index pathkey is redundant).
        fn columnPinned(self: *const Self, js: *const JoinState, r: u8, column: u16) bool {
            for (js.restrict[0..js.restrict_count]) |*rs| {
                if (rs.rel != r) continue;
                const n = self.nd(rs.ref.node);
                if (n.kind != .binary or n.op != .eq) continue;
                if (self.indexOp(rs.ref, r, column) == .eq) return true;
            }
            return false;
        }

        /// The direction index `position` of relation `r` provides `want`
        /// in (build_index_pathkeys + pathkeys_contained_in): 1 forward,
        /// -1 backward, 0 not at all.
        fn indexDirection(self: *const Self, js: *const JoinState, r: u8, position: usize, want: *const Want) i8 {
            const index = &js.planner.rels[r].indexes[position];
            if (!index.ordered or !index.usable) return 0;
            const t = self.plan(js.rel_plan[r]).sources[js.rel_item[r]].table orelse return 0;
            const table = &self.tables[t];
            // The index's useful pathkeys: key columns not pinned by WHERE.
            var cols: [4]u16 = undefined;
            var options: [4]u8 = undefined;
            var n: usize = 0;
            for (index.keys[0..index.key_count], 0..) |key, k| {
                if (self.columnPinned(js, r, key)) continue;
                cols[n] = key;
                options[n] = if (index.handle == pkey_index or index.handle >= table.index_count) 0 else table.indexes[index.handle].options[k];
                n += 1;
            }
            if (want.count > n) return 0;
            var forward = true;
            var backward = true;
            for (0..want.count) |i| {
                const column = if (want.any_order) blk: {
                    // Any order of the keys: the index's i-th column must be one of them.
                    var found = false;
                    for (want.col[0..want.count]) |c| found = found or c == cols[i];
                    if (!found) return 0;
                    break :blk cols[i];
                } else want.col[i];
                if (column != cols[i]) return 0;
                const desc = if (want.any_order) false else want.desc[i];
                const nulls_first = if (want.any_order) false else want.nulls_first[i];
                const index_desc = options[i] & 1 != 0;
                const index_nulls_first = options[i] & 2 != 0;
                if (desc != index_desc or nulls_first != index_nulls_first) forward = false;
                if (desc == index_desc or nulls_first == index_nulls_first) backward = false;
            }
            if (want.any_order) return if (forward) 1 else if (backward) -1 else 0;
            return if (forward) 1 else if (backward) -1 else 0;
        }

        /// planagg.c preprocess_minmax_aggregates: a block over one table
        /// whose aggregates are all MIN / MAX of its columns, without
        /// grouping, reads each as `SELECT col FROM t WHERE quals AND col
        /// IS NOT NULL ORDER BY col LIMIT 1` through an ordered index
        /// scan (an InitPlan) when that beats aggregating the cheapest
        /// path. Null when the block does not qualify.
        fn minmaxAggregates(self: *Self, js: *JoinState, plan_id: u16, cheapest: planner.Node) Error!?Planned {
            const p = self.plan(plan_id);
            if (p.agg_count == 0 or p.agg_count > 8 or keysOf(p).len != 0 or p.rollup or p.grouping_sets != none) return null;
            if (p.window_count != 0 or p.set_op != .none or p.having != none) return null;
            if (self.minmax_count + p.agg_count > self.minmax.len) return null;
            // Only what the executor runs (exec.sig indexAggregates /
            // pathAggregates, binder minmaxIndex): with a WHERE, every
            // aggregate reads the same column, and WHERE has no sublinks.
            const where = whereOf(p);
            if (where != none) {
                if (self.hasSublink(where)) return null;
                for (p.aggs[0..p.agg_count]) |*agg| {
                    if (agg.arg == none or p.aggs[0].arg == none) return null;
                    if (!self.sameExpr(agg.arg, p.aggs[0].arg)) return null;
                }
            }
            const pl = &js.planner;
            const rel = &pl.rels[0];
            const t = self.plan(js.rel_plan[0]).sources[js.rel_item[0]].table orelse return null;
            const table = &self.tables[t];
            var picks: [8]planner.Node = undefined;
            var total: f64 = 0;
            for (p.aggs[0..p.agg_count], 0..) |*agg, i| {
                if ((agg.kind != .min and agg.kind != .max) or agg.distinct or agg.filter != none or self.aggInput(agg) != null) return null;
                if (agg.arg == none or self.nd(agg.arg).kind != .column) return null;
                const c = self.baseColumn(plan_id, agg.arg) orelse return null;
                if (c.rel != 0) return null;
                // max's sort operator is ">": DESC NULLS FIRST.
                var want: Want = .{};
                want.col[0] = c.column;
                want.desc[0] = agg.kind == .max;
                want.nulls_first[0] = agg.kind == .max;
                want.count = 1;
                const fraction: f64 = if (rel.rows > 1) 1.0 / rel.rows else 1.0;
                var best: ?planner.Node = null;
                var best_cost: f64 = std.math.inf(f64);
                for (rel.indexes[0..rel.index_count], 0..) |*index, position| {
                    // The executor reads secondary ordered, non-partial indexes.
                    if (index.handle == pkey_index or index.handle >= table.index_count or table.indexes[index.handle].predicate.len != 0) continue;
                    const direction = self.indexDirection(js, 0, position, &want);
                    if (direction == 0) continue;
                    const only = index.covering and !index.hash and pl.params.enable_indexonlyscan;
                    const residual: u8 = rel.quals -| index.quals;
                    const cost = pl.costIndex(rel, index, only, 1, 0, 1, residual);
                    if (cost.disabled != 0) continue;
                    const at = planner.Planner.fractional(cost, fraction);
                    if (at < best_cost) {
                        best_cost = at;
                        best = .{ .kind = if (only) .index_only_scan else .index_scan, .rel = 0, .index = @intCast(position), .backward = direction < 0, .set = planner.bit(0), .rows = rel.rows, .width = rel.width, .cost = cost };
                    }
                }
                picks[i] = best orelse return null;
                total += best_cost;
            }
            const aggs: f64 = @floatFromInt(p.agg_count);
            const plain = pl.costAgg(.plain, aggs, 0, 1, cheapest.cost, cheapest.rows, cheapest.width);
            if (cheapest.cost.disabled == 0 and plain.total <= total) return null;
            for (p.aggs[0..p.agg_count], 0..) |*agg, i| {
                const scan = try self.emitScan(js, picks[i]);
                try self.nullTestCond(js, scan, &rel.indexes[picks[i].index], agg.arg, plan_id);
                const limit_cost: planner.Cost = .{ .startup = picks[i].cost.startup, .total = planner.Planner.fractional(picks[i].cost, if (rel.rows > 1) 1.0 / rel.rows else 1.0) };
                const limit = try self.wrap(.limit, scan, 1, picks[i].width, limit_cost);
                self.minmax[self.minmax_count] = .{ .out = limit, .number = self.next_subplan, .plan = plan_id, .agg = @intCast(i) };
                self.minmax_count += 1;
                self.next_subplan += 1;
            }
            const width = 4 * @as(f64, @floatFromInt(@max(p.count, 1)));
            const cost: planner.Cost = .{ .startup = total, .total = total + pl.params.cpu_tuple_cost };
            const id = try self.newOut(.{ .kind = .result, .rows = 1, .width = width, .cost = cost });
            return .{ .out = id, .rows = 1, .width = width, .cost = cost, .minmax = true };
        }

        /// Adds the MIN/MAX subquery's `col IS NOT NULL` to an index scan's
        /// Index Cond, in index column order (before the column's own quals).
        fn nullTestCond(self: *Self, js: *JoinState, scan: u16, index: *const planner.Index, arg: u16, plan_id: u16) Error!void {
            const c = self.baseColumn(plan_id, arg) orelse return;
            const test_node = self.pool.add(.{ .kind = .test_op, .test_kind = .is_not_null, .a = arg }) catch return error.StatementTooComplex;
            const o = &self.outs[scan];
            var at: ?usize = null;
            for (o.props[0..o.prop_count], 0..) |prop, i| if (prop.label == .index_cond) {
                at = i;
            };
            const old: Prop = if (at) |i| o.props[i] else .{ .label = .index_cond, .start = self.ref_count, .len = 0 };
            const start = self.ref_count;
            for (index.keys[0..index.key_count]) |key| {
                if (key == c.column) try self.pushRef(.{ .node = test_node, .plan = plan_id });
                for (self.refs[old.start..][0..old.len]) |ref| {
                    if (self.indexOp(ref, 0, key) != null) try self.pushRef(ref);
                }
            }
            _ = js;
            var prop = old;
            prop.start = start;
            prop.len = self.ref_count - start;
            if (at) |i| {
                o.props[i] = prop;
            } else if (o.prop_count < max_props) {
                var k: usize = o.prop_count;
                while (k > 0) : (k -= 1) o.props[k] = o.props[k - 1];
                o.props[0] = prop;
                o.prop_count += 1;
            }
        }

        // ---- upper planning ----------------------------------------------------------

        fn planUpper(self: *Self, plan_id: u16, input: Planned) Error!Planned {
            const p = self.plan(plan_id);
            var cur = input;
            var dummy: planner.Planner = undefined;
            dummy.params = self.params;
            const pl = &dummy;
            if (input.minmax) {
                // The Result computes the aggregates from their InitPlans.
            } else if (p.grouped or p.agg_count != 0) {
                // The executor's grouping operator (exec coreBlock): one
                // group without GROUP BY; otherwise hashed group records
                // unless the plan needs the sorted operator (hashGroups).
                // An aggregate's own ORDER BY / DISTINCT sorts inside its
                // group, not the input: no presorting Sort.
                const aggs: f64 = @floatFromInt(p.agg_count);
                if (keysOf(p).len == 0) {
                    const cost = pl.costAgg(.plain, aggs, 0, 1, cur.cost, cur.rows, cur.width);
                    const id = try self.wrap(.aggregate, cur.out, 1, cur.width, cost);
                    cur = .{ .out = id, .rows = 1, .width = cur.width, .cost = cost };
                } else {
                    const groups = self.estimateGroups(plan_id, keysOf(p), cur.rows);
                    const cols: f64 = @floatFromInt(keysOf(p).len);
                    const sets = p.grouping_sets != none or p.rollup;
                    if (self.hashGroups(plan_id)) {
                        const hashed = pl.costAgg(.hashed, aggs, cols, groups, cur.cost, cur.rows, cur.width);
                        const id = try self.wrap(.hash_aggregate, cur.out, groups, cur.width, hashed);
                        if (sets) try self.setsProp(id, plan_id, .hash_sets) else try self.groupKeyProp(id, plan_id);
                        cur = .{ .out = id, .rows = groups, .width = cur.width, .cost = hashed };
                    } else {
                        const sort = pl.costSort(cur.cost, cur.rows, cur.width, 0);
                        const sorted = pl.costAgg(.sorted, aggs, cols, groups, sort, cur.rows, cur.width);
                        const s = try self.wrap(.sort, cur.out, cur.rows, cur.width, sort);
                        if (sets) {
                            // Sorted for the first set's keys (exec
                            // sortedGroupingSets sorts again for each set).
                            var first_keys: [64]u16 = undefined;
                            try self.keyProp(s, plan_id, self.setKeys(plan_id, 0, &first_keys), .sort_key);
                        } else try self.keyProp(s, plan_id, keysOf(p), .sort_key);
                        const id = try self.wrap(.group_aggregate, s, groups, cur.width, sorted);
                        if (sets) try self.setsProp(id, plan_id, .sort_sets) else try self.groupKeyProp(id, plan_id);
                        cur = .{ .out = id, .rows = groups, .width = cur.width, .cost = sorted };
                    }
                }
                if (p.having != none) {
                    const start = self.ref_count;
                    try self.pushConjuncts(plan_id, p.having);
                    self.propFrom(cur.out, .filter, start, false);
                }
            }
            // Window functions: a Sort for each window's keys.
            if (p.window_count != 0) {
                var w: usize = 0;
                while (w < p.window_count) : (w += 1) {
                    const win = &p.windows[w];
                    const part = p.windowPartition(win);
                    const order = p.windowOrder(win);
                    if (part.len + order.len != 0) {
                        const sort = pl.costSort(cur.cost, cur.rows, cur.width, 0);
                        const s = try self.wrap(.sort, cur.out, cur.rows, cur.width, sort);
                        const start = self.ref_count;
                        var desc: u32 = 0;
                        for (part) |k| try self.pushRef(.{ .node = self.windowKey(p, k), .plan = plan_id });
                        for (order, 0..) |k, i| {
                            try self.pushRef(.{ .node = self.outputExpr(p, k.column), .plan = plan_id });
                            if (k.descending) desc |= @as(u32, 1) << @intCast(@min(part.len + i, 31));
                        }
                        self.addProp(s, .{ .label = .sort_key, .start = start, .len = self.ref_count - start, .desc = desc, .prefix = self.rtable_size > 1, .count = 0xffff });
                        cur = .{ .out = s, .rows = cur.rows, .width = cur.width, .cost = sort };
                    }
                    const id = try self.wrap(.window_agg, cur.out, cur.rows, cur.width, cur.cost);
                    cur.out = id;
                }
            }
            if (p.set_call_count != 0) {
                const id = try self.wrap(.project_set, cur.out, cur.rows * 10, cur.width, cur.cost);
                cur = .{ .out = id, .rows = cur.rows * 10, .width = cur.width, .cost = cur.cost };
            }
            // ORDER BY, DISTINCT and DISTINCT ON (exec finish): one Sort on
            // the plan's keys (the statement's ORDER BY, then the keys the
            // binder appends for DISTINCT), then Unique keeps the first of
            // each run of rows equal on the output columns (DISTINCT ON:
            // on its keys). The executor sorts here whatever order its
            // input arrived in.
            if (p.order_count != 0) {
                const limit: f64 = if (p.distinct != .none) 0 else if (p.limit != 0xffffffffffffffff) @floatFromInt(p.limit +| p.offset) else if (p.limit_expr != none) 10 else 0;
                const sort = pl.costSort(cur.cost, cur.rows, cur.width, limit);
                const s = try self.wrap(.sort, cur.out, cur.rows, cur.width, sort);
                try self.planSortKeys(s, plan_id);
                cur = .{ .out = s, .rows = cur.rows, .width = cur.width, .cost = sort };
            }
            if (p.distinct != .none) {
                var distinct_buffer: [64]u16 = undefined;
                const keys: f64 = @floatFromInt(if (p.distinct == .on) p.distinct_on_count else p.count);
                const groups = if (p.distinct == .on) self.estimateGroups(plan_id, self.distinctExprs(plan_id, &distinct_buffer), cur.rows) else self.estimateOutputGroups(plan_id, cur.rows);
                const unique = pl.costUnique(cur.cost, cur.rows, keys);
                const id = try self.wrap(.unique, cur.out, groups, cur.width, unique);
                cur = .{ .out = id, .rows = groups, .width = cur.width, .cost = unique };
            }
            if (p.locking) {
                const id = try self.wrap(.lock_rows, cur.out, cur.rows, cur.width, cur.cost);
                cur.out = id;
            }
            if (p.limit != 0xffffffffffffffff or p.offset != 0 or p.limit_expr != none or p.offset_expr != none) {
                var rows = cur.rows;
                // adjust_limit_rows_costs: the input runs only for the
                // OFFSET + LIMIT rows it returns.
                var cost = cur.cost;
                const input_rows = @max(cur.rows, 1);
                const run = cost.total - cost.startup;
                if (p.offset != 0) {
                    const skip = @min(@as(f64, @floatFromInt(p.offset)), input_rows);
                    cost.startup += run * skip / input_rows;
                    rows = @max(rows - skip, 1);
                }
                if (p.limit != 0xffffffffffffffff) {
                    const count = @as(f64, @floatFromInt(p.limit));
                    if (count < rows) {
                        rows = @max(count, 1);
                        cost.total = cost.startup + run * rows / input_rows;
                    }
                }
                const id = try self.wrap(.limit, cur.out, rows, cur.width, cost);
                cur = .{ .out = id, .rows = rows, .width = cur.width, .cost = cost };
            }
            cur.width = 4 * @as(f64, @floatFromInt(@max(p.count, 1)));
            return cur;
        }

        /// Whether the executor groups block `plan_id` by hashing its rows
        /// into group records (exec sinkable / hashGroupable / streamGroup,
        /// groupingSets) rather than by its sorted operator (exec group,
        /// sortedGroupingSets). The sorted operator runs when an aggregate
        /// needs its group's rows in order or deduplicated (collectingPlan:
        /// array_agg, string_agg, ordered-set and ORDER BY inside; DISTINCT
        /// inside), when a LIMIT without ORDER BY or DISTINCT stops it after
        /// its first groups, or when a function that must not run twice
        /// forbids replaying the input. Grouping sets hash a DISTINCT only
        /// of count over an integer column. (The executor also falls back
        /// to the sorted operator when the records do not fit its
        /// workspace; that is decided while it runs.)
        fn hashGroups(self: *const Self, plan_id: u16) bool {
            const p = self.plan(plan_id);
            const sets = p.grouping_sets != none or p.rollup;
            for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                if (ast.collectingAggregate(agg.kind)) return false;
                if (agg.arg != none) {
                    const arg = self.nd(agg.arg);
                    if (arg.kind == .function and arg.func == .aggregate_input) return false;
                }
                if (!p.aggregate_required[index] or !agg.distinct) continue;
                if (!sets) return false;
                if (agg.kind != .count or !(agg.arg_ty == .int2 or agg.arg_ty == .int4 or agg.arg_ty == .int8)) return false;
                const arg = self.nd(agg.arg);
                if (arg.kind != .column or arg.level != 0 or arg.relation >= p.source_count or p.sources[arg.relation].table == null) return false;
            }
            if (sets) return true;
            if (p.limit != 0xffffffffffffffff and p.order_count == 0 and p.distinct == .none) return false;
            for (self.pool.nodes[0..self.pool.len]) |node| {
                if (node.kind == .function and !ast.canRepeatFunction(node.func)) return false;
            }
            return true;
        }

        /// An ordered aggregate's aggregate_input node (values then ORDER BY
        /// keys), or null.
        fn aggInput(self: *const Self, agg: *const B.Agg) ?*const ast.Node {
            if (agg.arg == none or agg.arg >= self.pool.nodes.len) return null;
            const n = self.nd(agg.arg);
            if (n.kind != .function or n.func != .aggregate_input) return null;
            const layout: u64 = @bitCast(n.integer);
            if ((layout >> 5) & 0xff == 0) return null;
            return n;
        }

        fn windowKey(self: *const Self, p: *const B.Plan, key: u16) u16 {
            _ = self;
            if (key < p.targets.len) return p.targets[key];
            return none;
        }

        fn outputExpr(self: *const Self, p: *const B.Plan, column: u16) u16 {
            _ = self;
            if (column < p.targets.len) return p.targets[column];
            return none;
        }

        fn sameExpr(self: *const Self, a: u16, b: u16) bool {
            if (a == b) return true;
            if (a == none or b == none) return false;
            const x = self.nd(a);
            const y = self.nd(b);
            if (x.kind == .column and y.kind == .column) {
                if (x.relation == group_relation) return x.column < 64 and false;
                return x.relation == y.relation and x.column == y.column and x.level == y.level;
            }
            return false;
        }

        /// estimate_num_groups: the product of the keys' ndistinct, at most
        /// the input rows.
        fn estimateGroups(self: *Self, plan_id: u16, keys: []const u16, rows: f64) f64 {
            var groups: f64 = 1;
            for (keys) |k| {
                const st = self.exprStat(plan_id, k);
                const c = self.baseColumn(plan_id, k);
                if (c == null) {
                    groups *= planner.default_num_distinct;
                    continue;
                }
                groups *= st.nd;
            }
            return planner.clampRows(@min(groups, rows));
        }

        fn estimateOutputGroups(self: *Self, plan_id: u16, rows: f64) f64 {
            const p = self.plan(plan_id);
            var groups: f64 = 1;
            for (0..p.count) |c| {
                const expr = self.outputExpr(p, @intCast(c));
                if (self.baseColumn(plan_id, expr) == null) {
                    groups *= planner.default_num_distinct;
                    continue;
                }
                groups *= self.exprStat(plan_id, expr).nd;
            }
            return planner.clampRows(@min(groups, rows));
        }

        fn groupKeyProp(self: *Self, out: u16, plan_id: u16) Error!void {
            const p = self.plan(plan_id);
            try self.keyProp(out, plan_id, keysOf(p), .group_key);
        }

        /// The grouping sets of block `plan_id` as key masks over its keys
        /// (GROUPING SETS / CUBE: the binder's list; ROLLUP: the key
        /// prefixes, longest first), as exec groupingSets / groupingRollup
        /// run them.
        fn setMasks(self: *const Self, plan_id: u16, out: *[64]u64) usize {
            const p = self.plan(plan_id);
            var count: usize = 0;
            if (p.grouping_sets != none) {
                var node = p.grouping_sets;
                while (node != none and count < out.len) : (node = self.nd(node).next) {
                    out[count] = @bitCast(self.nd(node).integer);
                    count += 1;
                }
                return count;
            }
            var k: usize = @min(p.key_count, 63) + 1;
            while (k > 0 and count < out.len) {
                k -= 1;
                out[count] = (@as(u64, 1) << @intCast(k)) - 1;
                count += 1;
            }
            return count;
        }

        fn setKeys(self: *const Self, plan_id: u16, set: usize, buffer: *[64]u16) []const u16 {
            const p = self.plan(plan_id);
            var masks: [64]u64 = undefined;
            const count = self.setMasks(plan_id, &masks);
            if (set >= count) return buffer[0..0];
            var n: usize = 0;
            for (p.keys[0..@min(p.key_count, 64)], 0..) |k, i| if (masks[set] & (@as(u64, 1) << @intCast(i)) != 0) {
                buffer[n] = k;
                n += 1;
            };
            return buffer[0..n];
        }

        /// One property for all of a block's grouping sets (renderSets
        /// prints a line per set); its refs are the block's keys.
        fn setsProp(self: *Self, out: u16, plan_id: u16, label: Label) Error!void {
            const p = self.plan(plan_id);
            const start = self.ref_count;
            for (p.keys[0..p.key_count]) |k| try self.pushRef(.{ .node = k, .plan = plan_id });
            self.addProp(out, .{ .label = label, .start = start, .len = self.ref_count - start, .prefix = self.rtable_size > 1, .count = plan_id });
        }

        fn renderSets(self: *Self, o: *const Out, prop: *const Prop, indent: usize, sink: Sink) Error!void {
            const plan_id: u16 = @intCast(prop.count);
            var masks: [64]u64 = undefined;
            const count = self.setMasks(plan_id, &masks);
            const keys = self.refs[prop.start..][0..prop.len];
            self.local_plan = o.item_plan;
            self.local_item = o.item;
            defer {
                self.local_plan = none;
                self.local_item = 0xff;
            }
            for (masks[0..count], 0..) |mask, set| {
                const lines: usize = if (prop.label == .sort_sets and set != 0 and mask != 0) 2 else 1;
                for (0..lines) |l| {
                    var pb: [2048]u8 = undefined;
                    var w: Writer = .{ .buffer = &pb };
                    for (0..indent) |_| w.add(" ");
                    if (lines == 2 and l == 0) w.add("Sort Key: ") else if (prop.label == .hash_sets and mask != 0) w.add("Hash Key: ") else w.add("Group Key: ");
                    if (mask == 0) w.add("()");
                    var first = true;
                    for (keys, 0..) |ref, i| {
                        if (i >= 64 or mask & (@as(u64, 1) << @intCast(i)) == 0) continue;
                        if (!first) w.add(", ");
                        first = false;
                        self.deparse(ref.node, ref.plan & 0x3fff, prop.prefix, true, &w);
                    }
                    try sink.line(sink.ptr, w.slice());
                }
            }
        }

        fn keyProp(self: *Self, out: u16, plan_id: u16, keys: []const u16, label: Label) Error!void {
            const start = self.ref_count;
            for (keys) |k| try self.pushRef(.{ .node = k, .plan = plan_id });
            self.addProp(out, .{ .label = label, .start = start, .len = self.ref_count - start, .prefix = self.rtable_size > 1, .count = 0xffff });
        }

        /// The keys the executor sorts a block's rows on (exec finish):
        /// every key of the plan's order, none dropped as redundant.
        fn planSortKeys(self: *Self, out: u16, plan_id: u16) Error!void {
            const p = self.plan(plan_id);
            const start = self.ref_count;
            var desc: u32 = 0;
            var nulls: u32 = 0;
            // A set operation's columns print as its first branch's.
            var leaf = plan_id;
            while (self.plan(leaf).set_op != .none) leaf = self.plan(leaf).left;
            const lp = self.plan(leaf);
            const prefix = self.rtable_size > 1 or leaf != plan_id;
            for (p.order[0..p.order_count], 0..) |key, i| {
                try self.pushRef(.{ .node = self.outputExpr(lp, key.column), .plan = leaf });
                if (key.descending) desc |= @as(u32, 1) << @intCast(@min(i, 31));
                if (key.nulls_first != key.descending) nulls |= @as(u32, 1) << @intCast(@min(i, 31));
            }
            self.addProp(out, .{ .label = .sort_key, .start = start, .len = self.ref_count - start, .desc = desc, .nulls_first = nulls, .prefix = prefix, .count = 0xffff });
        }

        /// DISTINCT ON's key expressions (the plan holds output columns).
        fn distinctExprs(self: *const Self, plan_id: u16, buffer: *[64]u16) []const u16 {
            const p = self.plan(plan_id);
            const n = @min(p.distinct_on_count, buffer.len);
            for (p.distinct_on[0..n], 0..) |c, i| buffer[i] = self.outputExpr(p, c);
            return buffer[0..n];
        }

        /// A set operation as the executor runs it (exec setOperation):
        /// both inputs run in full and their rows are concatenated
        /// (Append). UNION ALL is that concatenation; a UNION ALL input of
        /// a UNION ALL concatenates into the same Append. Otherwise one
        /// stable sort on every output column orders the rows (Sort) and a
        /// walk over runs of equal rows keeps one per run for UNION
        /// (Unique), or the INTERSECT / EXCEPT [ALL] count for the run from
        /// how many of its rows came from each input (SetOp, as
        /// PostgreSQL's sorted strategy before 18 read its one sorted
        /// input). The inputs keep their written order.
        fn planSetOp(self: *Self, plan_id: u16) Error!Planned {
            const p = self.plan(plan_id);
            var dummy: planner.Planner = undefined;
            dummy.params = self.params;
            const pl = &dummy;
            const width = 4 * @as(f64, @floatFromInt(p.count));
            const append = try self.newOut(.{ .kind = .append });
            var rows: f64 = 0;
            var cost: planner.Cost = .{};
            if (p.set_op == .@"union" and p.set_all) {
                try self.appendBranches(append, plan_id, &rows, &cost);
            } else {
                for ([_]u16{ p.left, p.right }) |child| {
                    const planned = try self.planBlock(child);
                    self.addChild(append, planned.out);
                    rows += planned.rows;
                    cost.total += planned.cost.total;
                    cost.disabled += planned.cost.disabled;
                    if (cost.startup == 0) cost.startup = planned.cost.startup;
                }
            }
            self.outs[append].rows = rows;
            self.outs[append].width = width;
            self.outs[append].cost = cost;
            if (p.set_op == .@"union" and p.set_all) return .{ .out = append, .rows = rows, .width = width, .cost = cost };
            const cols: f64 = @floatFromInt(p.count);
            var below = append;
            var sorted = cost;
            // No columns: every row equals every other, nothing to order.
            if (p.count != 0) {
                sorted = pl.costSort(cost, rows, width, 0);
                below = try self.wrap(.sort, append, rows, width, sorted);
                try self.setOpKeys(below, plan_id, .sort_key);
            }
            const groups = planner.clampRows(rows * 0.5);
            const unique = pl.costUnique(sorted, rows, cols);
            if (p.set_op == .@"union") {
                const id = try self.wrap(.unique, below, groups, width, unique);
                return .{ .out = id, .rows = groups, .width = width, .cost = unique };
            }
            const out_rows = if (p.set_op == .except or !p.set_all) groups else planner.clampRows(rows * 0.25);
            const id = try self.wrap(.setop, below, out_rows, width, unique);
            self.outs[id].setop = (if (p.set_op == .intersect) @as(u8, 1) else 2) + @as(u8, if (p.set_all) 4 else 0);
            return .{ .out = id, .rows = out_rows, .width = width, .cost = unique };
        }

        fn setOpKeys(self: *Self, out: u16, plan_id: u16, label: Label) Error!void {
            // The first branch's output columns.
            var leaf = plan_id;
            while (self.plan(leaf).set_op != .none) leaf = self.plan(leaf).left;
            const p = self.plan(leaf);
            const start = self.ref_count;
            for (0..p.count) |c| try self.pushRef(.{ .node = self.outputExpr(p, @intCast(c)), .plan = leaf });
            self.addProp(out, .{ .label = label, .start = start, .len = self.ref_count - start, .prefix = true, .count = 0xffff, .outer = true });
        }

        /// A UNION ALL's inputs into `append`: a UNION ALL input without
        /// its own ORDER BY or LIMIT runs as a concatenation of its inputs
        /// into the same list of rows, so its inputs join this Append.
        fn appendBranches(self: *Self, append: u16, plan_id: u16, rows: *f64, cost: *planner.Cost) Error!void {
            const p = self.plan(plan_id);
            for ([_]u16{ p.left, p.right }) |child| {
                const c = self.plan(child);
                if (c.set_op == .@"union" and c.set_all and c.order_count == 0 and c.limit == 0xffffffffffffffff and c.offset == 0 and c.limit_expr == none and c.offset_expr == none) {
                    try self.appendBranches(append, child, rows, cost);
                    continue;
                }
                const planned = try self.planBlock(child);
                self.addChild(append, planned.out);
                rows.* += planned.rows;
                cost.total += planned.cost.total;
                cost.disabled += planned.cost.disabled;
                if (cost.startup == 0) cost.startup = planned.cost.startup;
            }
        }

        // ---- text --------------------------------------------------------------

        pub const Writer = struct {
            buffer: []u8,
            len: usize = 0,
            overflow: bool = false,
            pub fn add(self: *Writer, text: []const u8) void {
                if (self.len + text.len > self.buffer.len) {
                    self.overflow = true;
                    const room = self.buffer.len - self.len;
                    @memcpy(self.buffer[self.len..][0..room], text[0..room]);
                    self.len = self.buffer.len;
                    return;
                }
                @memcpy(self.buffer[self.len..][0..text.len], text);
                self.len += text.len;
            }
            pub fn slice(self: *const Writer) []const u8 {
                return self.buffer[0..self.len];
            }
        };

        /// The line sink: one call per output line.
        pub const Sink = struct {
            ptr: *anyopaque,
            line: *const fn (ptr: *anyopaque, text: []const u8) Error!void,
        };

        pub fn render(self: *Self, root: u16, costs: bool, sink: Sink) Error!void {
            try self.renderNode(root, 0, false, costs, sink);
        }

        fn line(sink: Sink, indent: usize, text: []const u8) Error!void {
            var buffer: [2048]u8 = undefined;
            var w: Writer = .{ .buffer = &buffer };
            for (0..indent) |_| w.add(" ");
            w.add(text);
            try sink.line(sink.ptr, w.slice());
        }

        /// explain.c's ExplainNode: the node line, its properties, its
        /// InitPlans, its children, then its SubPlans.
        fn renderNode(self: *Self, id: u16, indent: usize, arrow: bool, costs: bool, sink: Sink) Error!void {
            const o = &self.outs[id];
            const depth = self.alias_depth;
            defer self.alias_depth = depth;
            for (o.aliases) |a| if (a != 0xff and self.alias_depth < self.alias_stack.len) {
                self.alias_stack[self.alias_depth] = a;
                self.alias_depth += 1;
            };
            var buffer: [1024]u8 = undefined;
            var w: Writer = .{ .buffer = &buffer };
            for (0..indent) |_| w.add(" ");
            if (arrow) w.add("->  ");
            self.nodeTitle(o, &w);
            if (costs) {
                var digits: [128]u8 = undefined;
                w.add(std.fmt.bufPrint(&digits, "  (cost={d:.2}..{d:.2} rows={d} width={d})", .{ o.cost.startup, o.cost.total, @as(u64, @intFromFloat(@max(o.rows, 0))), @as(u64, @intFromFloat(@max(o.width, 0))) }) catch "");
            }
            try sink.line(sink.ptr, w.slice());
            const prop_indent = indent + @as(usize, if (arrow) 6 else 2);
            if (self.verbose and id == self.verbose_node) try self.rootOutput(self.verbose_plan, prop_indent, sink);
            var subplans: [16]u16 = undefined;
            var subplan_count: usize = 0;
            for (o.props[0..o.prop_count]) |*prop| {
                if (prop.label == .hash_sets or prop.label == .sort_sets) {
                    try self.renderSets(o, prop, prop_indent, sink);
                    for (self.refs[prop.start..][0..prop.len]) |ref| self.collectSubplanRefs(ref.node, &subplans, &subplan_count);
                    continue;
                }
                var pb: [2048]u8 = undefined;
                var pw: Writer = .{ .buffer = &pb };
                for (0..prop_indent) |_| pw.add(" ");
                pw.add(prop.label.text());
                self.propText(o, prop, &pw);
                try sink.line(sink.ptr, pw.slice());
                if (prop.label == .cache_key) {
                    try line(sink, prop_indent, if (o.binary_cache) "Cache Mode: binary" else "Cache Mode: logical");
                }
                for (self.refs[prop.start..][0..prop.len]) |ref| self.collectSubplanRefs(ref.node, &subplans, &subplan_count);
            }
            // InitPlans attached here.
            for (0..@min(self.plans.len, max_plans)) |child| {
                if (self.sub_parent[child] != id or self.sub_out[child] == none or !self.sub_init[child]) continue;
                var digits: [32]u8 = undefined;
                try line(sink, prop_indent, std.fmt.bufPrint(&digits, "InitPlan {d}", .{self.subplan_number[child]}) catch "");
                try self.renderNode(self.sub_out[child], prop_indent + 2, true, costs, sink);
            }
            for (self.minmax[0..self.minmax_count]) |m| {
                if (m.parent != id) continue;
                var digits: [32]u8 = undefined;
                try line(sink, prop_indent, std.fmt.bufPrint(&digits, "InitPlan {d}", .{m.number}) catch "");
                try self.renderNode(m.out, prop_indent + 2, true, costs, sink);
            }
            var child = o.first;
            while (child != none) : (child = self.outs[child].next) {
                try self.renderNode(child, prop_indent, true, costs, sink);
            }
            // SubPlans its expressions evaluate, then those parked here.
            for (0..@min(self.plans.len, max_plans)) |c| {
                if (self.sub_parent[c] == id and !self.sub_init[c] and self.sub_out[c] != none and !self.sub_shown[c]) {
                    if (subplan_count < subplans.len) {
                        subplans[subplan_count] = @intCast(c);
                        subplan_count += 1;
                    }
                }
            }
            std.mem.sort(u16, subplans[0..subplan_count], self, subplanLess);
            for (subplans[0..subplan_count]) |c| {
                if (self.sub_shown[c] or self.sub_out[c] == none or self.sub_init[c]) continue;
                self.sub_shown[c] = true;
                var digits: [32]u8 = undefined;
                try line(sink, prop_indent, std.fmt.bufPrint(&digits, "SubPlan {d}", .{self.subplan_number[c]}) catch "");
                try self.renderNode(self.sub_out[c], prop_indent + 2, true, costs, sink);
            }
        }

        fn subplanLess(self: *Self, a: u16, b: u16) bool {
            return self.subplan_number[a] < self.subplan_number[b];
        }

        fn collectSubplanRefs(self: *const Self, root: u16, list: *[16]u16, count: *usize) void {
            if (root == none or root >= self.pool.len) return;
            const n = self.nd(root);
            switch (n.kind) {
                .scalar_subquery, .exists_subquery, .in_subquery => {
                    const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
                    if (child < max_plans and self.sub_out[child] != none and !self.sub_init[child] and count.* < list.len) {
                        for (list[0..count.*]) |seen| if (seen == child) return;
                        list[count.*] = child;
                        count.* += 1;
                    }
                    if (n.kind == .in_subquery) self.collectSubplanRefs(n.a, list, count);
                    return;
                },
                .column => {
                    // A pulled-up subquery's column: its expression.
                    return;
                },
                else => {},
            }
            self.collectSubplanRefs(n.a, list, count);
            self.collectSubplanRefs(n.b, list, count);
            self.collectSubplanRefs(n.c, list, count);
            self.collectSubplanRefs(n.next, list, count);
        }

        fn nodeTitle(self: *const Self, o: *const Out, w: *Writer) void {
            switch (o.kind) {
                .nest_loop => {
                    w.add("Nested Loop");
                    w.add(o.join.label());
                },
                .hash_join => {
                    w.add("Hash");
                    w.add(if (o.join == .inner) " Join" else o.join.label());
                },
                .merge_join => {
                    w.add("Merge");
                    w.add(if (o.join == .inner) " Join" else o.join.label());
                },
                .hash_setop, .setop => {
                    w.add(kindName(o.kind));
                    w.add(if (o.setop & 3 == 1) " Intersect" else " Except");
                    if (o.setop & 4 != 0) w.add(" All");
                },
                // A trigger's REFERENCING table: the rows the statement
                // kept for it, not a function call.
                .function_scan => w.add(if (self.transitionScan(o)) "Named Tuplestore Scan" else kindName(o.kind)),
                else => w.add(kindName(o.kind)),
            }
            switch (o.kind) {
                .index_scan, .index_only_scan => {
                    if (o.backward) w.add(" Backward");
                    w.add(" using ");
                    self.indexName(o, w);
                    w.add(" on ");
                    self.relationTitle(o, w);
                },
                .bitmap_index_scan => {
                    w.add(" on ");
                    self.indexName(o, w);
                },
                .seq_scan, .bitmap_heap_scan, .sample_scan => {
                    w.add(" on ");
                    self.relationTitle(o, w);
                },
                .subquery_scan, .cte_scan, .function_scan, .values_scan => {
                    if (o.name != 0xff and !self.transitionScan(o)) {
                        w.add(" on ");
                        const name = self.names[o.name].slice();
                        if (o.kind == .values_scan) {
                            w.add("\"");
                            w.add(name);
                            w.add("\"");
                        } else if (o.kind == .function_scan) {
                            // explain.c: the function's name, then the
                            // refname when it differs.
                            const fname = self.scanFunctionName(o) orelse name;
                            w.add(fname);
                            if (!std.mem.eql(u8, fname, name)) {
                                w.add(" ");
                                w.add(name);
                            }
                        } else w.add(name);
                    }
                },
                else => {},
            }
        }

        /// Whether a scan reads a trigger's transition table.
        fn transitionScan(self: *const Self, o: *const Out) bool {
            if (o.kind != .function_scan or o.item_plan == none or o.item_plan >= self.plans.len) return false;
            const p = self.plan(o.item_plan);
            if (o.item >= p.source_count) return false;
            const id = p.sources[o.item].plan;
            return id != none and id < self.plans.len and self.plan(id).series == .transition;
        }

        /// EXPLAIN VERBOSE's Output line of the statement's top node: the
        /// select list (a set operation's comes from its inputs: none).
        fn rootOutput(self: *Self, plan_id: u16, indent: usize, sink: Sink) Error!void {
            const p = self.plan(plan_id);
            if (p.set_op != .none or p.count == 0) return;
            var buffer: [2048]u8 = undefined;
            var w: Writer = .{ .buffer = &buffer };
            for (0..indent) |_| w.add(" ");
            w.add("Output: ");
            for (p.targets[0..p.count], 0..) |target, index| {
                if (index != 0) w.add(", ");
                self.deparse(target, plan_id, p.source_count > 1, true, &w);
            }
            try sink.line(sink.ptr, w.slice());
        }

        /// The function a Function Scan calls (its FROM item's call).
        fn scanFunctionName(self: *const Self, o: *const Out) ?[]const u8 {
            if (o.item_plan == none or o.item_plan >= self.plans.len or o.item == 0xff) return null;
            const p = self.plan(o.item_plan);
            if (o.item >= p.source_count) return null;
            const s = &p.sources[o.item];
            if (s.plan == none or s.plan >= self.plans.len) return null;
            const c = self.plan(s.plan);
            if (c.function == none) return null;
            // A user function returning one value is a SQL function that
            // inline_function replaces by its body: no FuncExpr is left.
            const n = self.nd(c.function);
            if (n.func == .routine and !n.boolean) return null;
            return self.functionName(c.function);
        }

        fn indexName(self: *const Self, o: *const Out, w: *Writer) void {
            const t = o.table orelse return;
            const table = &self.tables[t];
            if (o.index == pkey_index) {
                w.add(table.name.slice());
                w.add("_pkey");
                return;
            }
            if (o.index < table.index_count) w.add(table.indexes[o.index].name.slice());
        }

        fn relationTitle(self: *const Self, o: *const Out, w: *Writer) void {
            const t = o.table orelse return;
            const relname = self.tables[t].name.slice();
            w.add(relname);
            if (o.name != 0xff) {
                const alias = self.names[o.name].slice();
                if (!std.mem.eql(u8, alias, relname)) {
                    w.add(" ");
                    w.add(alias);
                }
            }
        }

        fn propText(self: *Self, o: *const Out, prop: *const Prop, w: *Writer) void {
            self.local_plan = o.item_plan;
            self.local_item = o.item;
            defer {
                self.local_plan = none;
                self.local_item = 0xff;
            }
            const list = self.refs[prop.start..][0..prop.len];
            if (prop.label == .one_time_filter and prop.len == 0) {
                w.add("false");
                return;
            }
            if (prop.label == .subplans_removed) {
                var digits: [24]u8 = undefined;
                w.add(std.fmt.bufPrint(&digits, "{d}", .{prop.count}) catch "");
                return;
            }
            const keys = prop.count == 0xffff;
            if (keys) {
                // show_sort_group_keys deparses the tlist of the node (Sort,
                // Merge Append) or of its input (Agg's group keys): when that
                // node does not project, its entries reference the input's
                // outputs and a non-Var prints parenthesized.
                const outer_ref = prop.outer or switch (prop.label) {
                    .sort_key, .presorted_key => o.kind == .sort or o.kind == .incremental_sort or o.kind == .merge_append,
                    .group_key => o.first != none and nonProjecting(self.outs[o.first].kind),
                    else => false,
                };
                for (list, 0..) |ref, i| {
                    if (i != 0) w.add(", ");
                    const paren = outer_ref and !self.simpleVar(ref.node, ref.plan & 0x3fff, 0);
                    if (paren) w.add("(");
                    self.deparse(ref.node, ref.plan & 0x3fff, prop.prefix, true, w);
                    if (paren) w.add(")");
                    if (i < 32 and prop.desc & (@as(u32, 1) << @intCast(i)) != 0) w.add(" DESC");
                    if (i < 32 and prop.nulls_first & (@as(u32, 1) << @intCast(i)) != 0) w.add(if (prop.desc & (@as(u32, 1) << @intCast(i)) != 0) " NULLS LAST" else " NULLS FIRST");
                }
                return;
            }
            // Count the quals (a semi pair counts once).
            var count: usize = 0;
            var i: usize = 0;
            while (i < list.len) : (i += 1) {
                count += 1;
                if (list[i].plan & 0x8000 != 0) i += 1;
            }
            if (count > 1) w.add("(");
            i = 0;
            var first = true;
            while (i < list.len) : (i += 1) {
                if (!first) w.add(" AND ");
                first = false;
                const ref = list[i];
                if (ref.plan & 0x8000 != 0 and i + 1 < list.len) {
                    w.add("(");
                    self.deparse(ref.node, ref.plan & 0x3fff, true, false, w);
                    w.add(" = ");
                    self.deparse(list[i + 1].node, list[i + 1].plan & 0x3fff, true, false, w);
                    w.add(")");
                    i += 1;
                    continue;
                }
                if (ref.plan & 0x4000 != 0) {
                    // Commuted equality: indexed column first.
                    const n = self.nd(ref.node);
                    w.add("(");
                    self.deparse(n.b, ref.plan & 0x3fff, prop.prefix, false, w);
                    w.add(" = ");
                    self.deparse(n.a, ref.plan & 0x3fff, prop.prefix or prop.label == .index_cond, false, w);
                    w.add(")");
                    continue;
                }
                self.deparseQual(ref.node, ref.plan & 0x3fff, prop.prefix, w);
            }
            if (count > 1) w.add(")");
        }

        /// Plan nodes that return their input's tuples without projecting.
        fn nonProjecting(kind: Kind) bool {
            return switch (kind) {
                .sort, .incremental_sort, .material, .memoize, .unique, .limit, .lock_rows, .append, .merge_append, .hash, .hash_setop, .setop, .gather => true,
                else => false,
            };
        }

        /// A plain column (a Var once planned).
        /// (Group keys resolve to their expression; a column of a removed
        /// Subquery Scan parenthesizes itself in deparseColumn.)
        fn simpleVar(self: *const Self, id: u16, plan_id: u16, hops: u8) bool {
            if (id == none or id >= self.pool.len or hops > 16) return false;
            const n = self.nd(id);
            if (n.kind != .column) return false;
            const scope = self.up(plan_id, n.level);
            if (scope == none or scope >= max_plans) return true;
            const p = self.plan(scope);
            if (n.relation == group_relation) {
                return n.column < p.key_count and self.simpleVar(p.keys[n.column], scope, hops + 1);
            }
            if (n.relation >= p.source_count or n.relation >= max_items) return true;
            if (n.relation < 32 and self.sub_removed[scope] & (@as(u32, 1) << @intCast(n.relation)) != 0) return true;
            if (self.map[scope][n.relation].flattened) {
                const child = self.plan(p.sources[n.relation].plan);
                if (n.column >= child.targets.len) return true;
                return self.simpleVar(child.targets[n.column], p.sources[n.relation].plan, hops + 1);
            }
            return true;
        }

        /// A qual at the top of a qual list: always parenthesized as an
        /// expression node.
        fn deparseQual(self: *Self, root: u16, plan_id: u16, prefix: bool, w: *Writer) void {
            self.deparse(root, plan_id, prefix, false, w);
        }

        fn opText(op: ast.Op, n: *const ast.Node) []const u8 {
            return switch (op) {
                .add => "+",
                .sub => "-",
                .mul => "*",
                .div => "/",
                .mod => "%",
                .concat => "||",
                .eq => "=",
                .ne => "<>",
                .lt => "<",
                .le => "<=",
                .gt => ">",
                .ge => ">=",
                .arrow => "->",
                .arrow_text => "->>",
                .path => "#>",
                .path_text => "#>>",
                .contains => "@>",
                .contained => "<@",
                .exists => "?",
                .bit_and => "&",
                .bit_or => "|",
                .bit_xor => "#",
                .shift_left => "<<",
                .shift_right => ">>",
                .overlap => "&&",
                .over_left => "&<",
                .over_right => "&>",
                .adjacent => "-|-",
                .within_eq => "<<=",
                .contains_eq => ">>=",
                .distance => "<->",
                .same => "~=",
                .regex_match => if (n.negated) (if (n.insensitive) "!~*" else "!~") else (if (n.insensitive) "~*" else "~"),
                .text_match => "@@",
                else => "?",
            };
        }

        /// ruleutils' expression text for EXPLAIN (operator expressions
        /// parenthesized, constants labeled as get_const_expr does).
        fn deparse(self: *Self, root: u16, plan_id: u16, prefix: bool, top_key: bool, w: *Writer) void {
            // A reference cycle through flattened lateral subqueries stops
            // here instead of exhausting the stack.
            if (self.deparse_depth > 64) {
                w.add("?");
                return;
            }
            self.deparse_depth += 1;
            defer self.deparse_depth -= 1;
            if (root == none or root >= self.pool.len) {
                w.add("?");
                return;
            }
            const n = self.nd(root);
            switch (n.kind) {
                .column => self.deparseColumn(n, plan_id, prefix, top_key, w),
                .int_literal => {
                    var digits: [32]u8 = undefined;
                    if (n.integer < 0) {
                        w.add("'");
                        w.add(std.fmt.bufPrint(&digits, "{d}", .{n.integer}) catch "");
                        w.add("'::integer");
                    } else w.add(std.fmt.bufPrint(&digits, "{d}", .{n.integer}) catch "");
                    if (n.ty == .int8 and n.integer > 2147483647) w.add("::bigint");
                },
                .decimal_literal => w.add(self.source[n.text.start..n.text.end]),
                .bool_literal => w.add(if (n.boolean) "true" else "false"),
                .null_literal => w.add("NULL"),
                .text_literal => {
                    var buffer: [512]u8 = undefined;
                    if (n.text.len <= buffer.len) {
                        lexer.decodeQuoted(self.source, n.text, &buffer);
                        w.add("'");
                        for (buffer[0..n.text.len]) |c| {
                            if (c == '\'') w.add("''") else w.add(&[_]u8{c});
                        }
                        w.add("'::");
                        w.add(typeName(n.ty));
                    } else w.add("'...'");
                },
                .param => {
                    var digits: [16]u8 = undefined;
                    w.add(std.fmt.bufPrint(&digits, "${d}", .{n.integer}) catch "$?");
                },
                .binary => {
                    w.add("(");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(" ");
                    if (n.op == .is_distinct) w.add("IS DISTINCT FROM") else if (n.op == .is_not_distinct) w.add("IS NOT DISTINCT FROM") else w.add(opText(n.op, n));
                    w.add(" ");
                    self.deparse(n.b, plan_id, prefix, false, w);
                    w.add(")");
                },
                .unary => {
                    if (n.op == .neg) {
                        const inner = self.nd(n.a);
                        if (inner.kind == .int_literal) {
                            var digits: [32]u8 = undefined;
                            w.add("'-");
                            w.add(std.fmt.bufPrint(&digits, "{d}", .{inner.integer}) catch "");
                            w.add("'::integer");
                            return;
                        }
                        w.add("(- ");
                    } else w.add("(+ ");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(")");
                },
                .and_op, .or_op => {
                    w.add("(");
                    self.deparseBool(root, n.kind, plan_id, prefix, w);
                    w.add(")");
                },
                .not_op => {
                    w.add("(NOT ");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(")");
                },
                .test_op => {
                    w.add("(");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(switch (n.test_kind) {
                        .is_null => " IS NULL",
                        .is_not_null => " IS NOT NULL",
                        .is_true => " IS TRUE",
                        .is_not_true => " IS NOT TRUE",
                        .is_false => " IS FALSE",
                        .is_not_false => " IS NOT FALSE",
                        .is_unknown => " IS UNKNOWN",
                        .is_not_unknown => " IS NOT UNKNOWN",
                    });
                    w.add(")");
                },
                .in_list => {
                    w.add("(");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(if (n.negated) " <> ALL ('{" else " = ANY ('{");
                    var item = n.b;
                    var first = true;
                    while (item != none) : (item = self.nd(item).next) {
                        if (!first) w.add(",");
                        first = false;
                        self.arrayElement(item, w);
                    }
                    w.add("}'::");
                    w.add(typeName(self.nd(n.a).ty));
                    w.add("[]))");
                },
                .like => {
                    w.add("(");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(if (n.negated) (if (n.insensitive) " !~~* " else " !~~ ") else (if (n.insensitive) " ~~* " else " ~~ "));
                    self.deparse(n.b, plan_id, prefix, false, w);
                    w.add(")");
                },
                .between => {
                    w.add("((");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(if (n.negated) " < " else " >= ");
                    self.deparse(n.b, plan_id, prefix, false, w);
                    w.add(if (n.negated) ") OR (" else ") AND (");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(if (n.negated) " > " else " <= ");
                    self.deparse(n.c, plan_id, prefix, false, w);
                    w.add("))");
                },
                .cast => {
                    if (n.distinct) {
                        // Implicit casts show as (expr)::type in arguments.
                        w.add("(");
                        self.deparse(n.a, plan_id, prefix, false, w);
                        w.add(")::");
                        w.add(typeName(n.ty));
                        return;
                    }
                    const inner = self.nd(n.a);
                    if (inner.kind == .text_literal or inner.kind == .int_literal) {
                        self.deparse(n.a, plan_id, prefix, false, w);
                        return;
                    }
                    w.add("(");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(")::");
                    w.add(typeName(n.ty));
                },
                .function => {
                    // A compressed column shows as the column it is.
                    if (compression_bind.isCall(n)) return self.deparse(n.b, plan_id, prefix, top_key, w);
                    w.add(self.functionName(root));
                    w.add("(");
                    // Calls list their arguments from b (callNode).
                    var item = if (n.b != none) n.b else n.a;
                    var first = true;
                    while (item != none) : (item = self.nd(item).next) {
                        if (!first) w.add(", ");
                        first = false;
                        self.deparse(item, plan_id, prefix, false, w);
                    }
                    w.add(")");
                },
                .coalesce => {
                    w.add("COALESCE(");
                    var item = if (n.b != none) n.b else n.a;
                    var first = true;
                    while (item != none) : (item = self.nd(item).next) {
                        if (!first) w.add(", ");
                        first = false;
                        self.deparse(item, plan_id, prefix, false, w);
                    }
                    w.add(")");
                },
                .scalar_subquery, .exists_subquery => {
                    const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
                    var digits: [48]u8 = undefined;
                    const number = if (child < max_plans) self.subplan_number[child] else 0;
                    const init = child < max_plans and self.sub_init[child];
                    if (init) {
                        w.add(std.fmt.bufPrint(&digits, "(InitPlan {d}).col1", .{number}) catch "");
                    } else if (n.kind == .exists_subquery) {
                        w.add(std.fmt.bufPrint(&digits, "EXISTS(SubPlan {d})", .{number}) catch "");
                    } else w.add(std.fmt.bufPrint(&digits, "(SubPlan {d})", .{number}) catch "");
                },
                .in_subquery => {
                    const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
                    var digits: [48]u8 = undefined;
                    const number = if (child < max_plans) self.subplan_number[child] else 0;
                    const correlated = child < self.plans.len and self.outerRefsOf(child, 1) != 0;
                    if (n.negated) w.add("(NOT ");
                    w.add("(ANY (");
                    self.deparse(n.a, plan_id, prefix, false, w);
                    w.add(" ");
                    w.add(opText(n.op, n));
                    w.add(std.fmt.bufPrint(&digits, " ({s}SubPlan {d}).col1))", .{ if (correlated) "" else "hashed ", number }) catch "");
                    if (n.negated) w.add(")");
                },
                .case_expr => w.add("CASE ... END"),
                else => w.add(@tagName(n.kind)),
            }
        }

        fn arrayElement(self: *const Self, id: u16, w: *Writer) void {
            const n = self.nd(id);
            switch (n.kind) {
                .int_literal => {
                    var digits: [32]u8 = undefined;
                    w.add(std.fmt.bufPrint(&digits, "{d}", .{n.integer}) catch "");
                },
                .text_literal => {
                    var buffer: [256]u8 = undefined;
                    if (n.text.len <= buffer.len) {
                        lexer.decodeQuoted(self.source, n.text, &buffer);
                        w.add(buffer[0..n.text.len]);
                    }
                },
                .unary => {
                    const inner = self.nd(n.a);
                    var digits: [32]u8 = undefined;
                    if (n.op == .neg and inner.kind == .int_literal) w.add(std.fmt.bufPrint(&digits, "-{d}", .{inner.integer}) catch "");
                },
                .cast => self.arrayElement(n.a, w),
                .decimal_literal => w.add(self.source[n.text.start..n.text.end]),
                else => w.add("?"),
            }
        }

        fn deparseBool(self: *Self, root: u16, kind: ast.NodeKind, plan_id: u16, prefix: bool, w: *Writer) void {
            const n = self.nd(root);
            if (n.kind == kind) {
                self.deparseBool(n.a, kind, plan_id, prefix, w);
                w.add(if (kind == .and_op) " AND " else " OR ");
                self.deparseBool(n.b, kind, plan_id, prefix, w);
                return;
            }
            self.deparse(root, plan_id, prefix, false, w);
        }

        fn typeName(ty: ast.Type) []const u8 {
            return switch (ty) {
                .text => "text",
                .int4 => "integer",
                .int8 => "bigint",
                .int2 => "smallint",
                .float8 => "double precision",
                .float4 => "real",
                .numeric => "numeric",
                .boolean => "boolean",
                .varchar => "character varying",
                .bpchar => "bpchar",
                .name => "name",
                .date => "date",
                .timestamp => "timestamp without time zone",
                .timestamptz => "timestamp with time zone",
                else => std.enums.tagName(ast.Type, ty) orelse "unknown",
            };
        }

        fn deparseColumn(self: *Self, n: *const ast.Node, plan_id: u16, prefix: bool, top_key: bool, w: *Writer) void {
            const scope = self.up(plan_id, n.level);
            if (scope == none or scope >= max_plans) {
                w.add("?column?");
                return;
            }
            const p = self.plan(scope);
            const force = prefix or n.level != 0 or (self.local_plan != none and !(scope == self.local_plan and n.relation == self.local_item) and !self.map[scope][@min(n.relation, max_items - 1)].flattened and n.relation != group_relation);
            if (n.relation == group_relation) {
                if (n.column < p.key_count) return self.deparse(p.keys[n.column], scope, prefix, top_key, w);
                const a = n.column - p.key_count;
                for (self.minmax[0..self.minmax_count]) |m| if (m.plan == scope and m.agg == a) {
                    var digits: [32]u8 = undefined;
                    w.add(std.fmt.bufPrint(&digits, "(InitPlan {d}).col1", .{m.number}) catch "");
                    return;
                };
                if (a < p.agg_count) return self.deparseAgg(&p.aggs[a], scope, prefix, w);
                w.add("?column?");
                return;
            }
            if (n.relation >= p.source_count or n.relation >= max_items) {
                w.add("?column?");
                return;
            }
            const s = &p.sources[n.relation];
            if (self.map[scope][n.relation].flattened) {
                const child = self.plan(s.plan);
                if (n.column < child.targets.len) return self.deparse(child.targets[n.column], s.plan, force, top_key, w);
            }
            if (scope < max_plans and n.relation < 32 and self.sub_removed[scope] & (@as(u32, 1) << @intCast(n.relation)) != 0 and s.plan != none) {
                // setrefs.c resolves the Var to the subplan's output; a
                // non-Var output prints parenthesized (ruleutils get_variable).
                var leaf = s.plan;
                while (self.plan(leaf).set_op != .none and self.plan(leaf).left != none) leaf = self.plan(leaf).left;
                const expr = self.outputExpr(self.plan(leaf), n.column);
                if (expr != none) {
                    const e = self.nd(expr);
                    const simple = e.kind == .column and e.relation != group_relation;
                    if (!simple) w.add("(");
                    self.deparse(expr, leaf, true, false, w);
                    if (!simple) w.add(")");
                    return;
                }
            }
            const values_name = self.valuesName(scope, n.relation);
            if (force) {
                var name = values_name orelse self.refname[scope][n.relation];
                var k = self.alias_depth;
                while (k > 0) {
                    k -= 1;
                    const f = &self.fam[self.alias_stack[k]];
                    if (f.plan == scope and f.item == n.relation) {
                        name = f.name;
                        break;
                    }
                }
                if (name != 0xff) {
                    identText(self.names[name].slice(), w);
                    w.add(".");
                }
            }
            if (values_name != null) {
                var digits: [24]u8 = undefined;
                w.add(std.fmt.bufPrint(&digits, "column{d}", .{n.column + 1}) catch "?column?");
                return;
            }
            if (s.table) |t| {
                const table = &self.tables[t];
                if (n.column < table.column_count) {
                    identText(table.columns[n.column].name.slice(), w);
                    return;
                }
            } else if (s.plan != none) {
                const child = self.plan(s.plan);
                if (n.column < child.count) {
                    identText(child.names[n.column].slice(), w);
                    return;
                }
            }
            w.add("?column?");
        }

        fn identText(name: []const u8, w: *Writer) void {
            var plain = name.len != 0 and (name[0] == '_' or (name[0] >= 'a' and name[0] <= 'z'));
            for (name) |c| if (!(c == '_' or (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9'))) {
                plain = false;
            };
            if (plain) {
                w.add(name);
                return;
            }
            w.add("\"");
            for (name) |c| if (c == '"') w.add("\"\"") else w.add(&[_]u8{c});
            w.add("\"");
        }

        fn deparseAgg(self: *Self, agg: *const B.Agg, plan_id: u16, prefix: bool, w: *Writer) void {
            const name: []const u8 = switch (agg.kind) {
                .count, .count_star => "count",
                else => @tagName(agg.kind),
            };
            w.add(name);
            w.add("(");
            if (agg.kind == .count_star) w.add("*") else {
                if (agg.distinct) w.add("DISTINCT ");
                self.deparse(agg.arg, plan_id, prefix, false, w);
            }
            w.add(")");
        }

        // ---- sublink plans -------------------------------------------------------------

        /// Plans every sublink of block `plan_id` that was not pulled up
        /// (SubPlan / InitPlan), numbering them as PostgreSQL does: target
        /// list, then quals, then HAVING; a sublink's own sublinks first.
        fn planSublinks(self: *Self, plan_id: u16) Error!void {
            const p = self.plan(plan_id);
            if (p.set_op != .none) {
                if (p.left != none) try self.planSublinks(p.left);
                if (p.right != none) try self.planSublinks(p.right);
                return;
            }
            for (p.targets[0..@min(p.targets.len, p.width)]) |t| try self.sublinksIn(t, plan_id);
            for (p.sources[0..p.source_count]) |*s| {
                if (s.plan != none and s.plan < max_plans and !self.sub_seen[s.plan]) {
                    self.sub_seen[s.plan] = true;
                    try self.planSublinks(s.plan);
                }
            }
            try self.sublinksIn(whereOf(p), plan_id);
            for (p.sources[0..p.source_count]) |*s| try self.sublinksIn(s.on, plan_id);
            try self.sublinksIn(p.having, plan_id);
        }

        fn sublinksIn(self: *Self, root: u16, plan_id: u16) Error!void {
            if (root == none or root >= self.pool.len) return;
            const n = self.nd(root);
            switch (n.kind) {
                .scalar_subquery, .exists_subquery, .in_subquery => {
                    if (n.kind == .in_subquery) try self.sublinksIn(n.a, plan_id);
                    const child: u16 = @intCast(@max(n.integer, 0) & 0xffff);
                    if (child < self.plans.len and child < max_plans and self.sub_out[child] == none and !self.pulled(child) and !self.sub_seen[child]) {
                        self.sub_seen[child] = true;
                        if (self.parent[child] == none) self.parent[child] = plan_id;
                        // Its own sublinks are numbered first.
                        try self.planSublinks(child);
                        const planned = try self.planBlock(child);
                        self.sub_out[child] = planned.out;
                        self.subplan_number[child] = self.next_subplan;
                        self.next_subplan += 1;
                        const correlated = self.outerRefsOf(child, 1) != 0;
                        self.sub_init[child] = !correlated and n.kind != .in_subquery;
                        self.sub_block[child] = plan_id;
                    }
                    return self.sublinksIn(n.next, plan_id);
                },
                .column => return self.sublinksIn(n.next, plan_id),
                else => {},
            }
            try self.sublinksIn(n.a, plan_id);
            try self.sublinksIn(n.b, plan_id);
            try self.sublinksIn(n.c, plan_id);
            try self.sublinksIn(n.next, plan_id);
        }

        /// setrefs.c trivial_subqueryscan: a Subquery Scan without quals
        /// whose tlist is the subquery's output in order is replaced by
        /// its child. `loose`: the parent asked for no particular tlist
        /// (create_plan_recurse flags 0 or CP_LABEL_TLIST), so the scan
        /// returns the physical tlist; otherwise (the top, Sort, Hash,
        /// Material, WindowAgg, Append children ...) only a scan whose
        /// block reads every column is trivial.
        fn removeTrivialScans(self: *Self, id: u16, loose: bool) u16 {
            if (id == none or id >= max_out or self.trivial_seen.isSet(id)) return id;
            self.trivial_seen.set(id);
            const o = &self.outs[id];
            const child_loose: bool = switch (o.kind) {
                .aggregate, .hash_aggregate, .group_aggregate, .mixed_aggregate, .group, .unique, .nest_loop, .merge_join, .hash_join, .result, .gather, .hash_setop, .setop => true,
                .limit, .lock_rows => loose,
                else => false,
            };
            var prev: u16 = none;
            var c = o.first;
            while (c != none) {
                const next = self.outs[c].next;
                const replaced = self.removeTrivialScans(c, child_loose);
                if (replaced != c) {
                    self.outs[replaced].next = next;
                    if (prev == none) self.outs[id].first = replaced else self.outs[prev].next = replaced;
                }
                prev = replaced;
                c = next;
            }
            if (o.kind != .subquery_scan or o.prop_count != 0 or o.first == none) return id;
            if (!loose and !o.full_tlist) return id;
            if (o.item_plan >= max_plans or o.item >= 32) return id;
            // A partitioned or inheritance family is the engine's own
            // derived table: its scan stays.
            if (o.item < self.plan(o.item_plan).source_count and self.plan(o.item_plan).sources[o.item].family) return id;
            // SubPlans parked on the scan stay with it.
            for (0..@min(self.plans.len, max_plans)) |sp| if (self.sub_parent[sp] == id) return id;
            self.sub_removed[o.item_plan] |= @as(u32, 1) << @intCast(o.item);
            const child = o.first;
            self.outs[child].caption = o.caption;
            self.outs[child].caption_number = o.caption_number;
            self.outs[child].caption_name = o.caption_name;
            for (o.aliases) |a| if (a != 0xff) {
                for (&self.outs[child].aliases) |*slot| {
                    if (slot.* == a) break;
                    if (slot.* == 0xff) {
                        slot.* = a;
                        break;
                    }
                }
            };
            return child;
        }

        fn removedScan(self: *const Self, id: u16) bool {
            const o = &self.outs[id];
            if (o.kind != .subquery_scan or o.item_plan >= max_plans or o.item >= 32) return false;
            return self.sub_removed[o.item_plan] & (@as(u32, 1) << @intCast(o.item)) != 0 and o.prop_count == 0 and o.first != none;
        }

        fn pulled(self: *const Self, child: u16) bool {
            return child < max_plans and self.pulled_up[child];
        }

        /// Plans the whole statement: the root block, its subplans.
        pub fn planStatement(self: *Self, root: u16) Error!u16 {
            // Paths the executor has no operator for are never chosen:
            // it joins no two inputs by merging sorted runs, caches no
            // inner rows by key (Memoize), always reads the table row an
            // index entry names (no index-only scan), and joins or
            // groups a partitioned table's rows as one input, not
            // partition by partition.
            self.params.enable_mergejoin = false;
            self.params.enable_memoize = false;
            self.params.enable_indexonlyscan = false;
            self.params.enable_partitionwise_join = false;
            self.params.enable_partitionwise_aggregate = false;
            self.assignNames(root);
            var planned = try self.planBlock(root);
            if (root < max_plans) self.block_top[root] = planned.out;
            try self.planSublinks(root);
            planned.out = self.removeTrivialScans(planned.out, false);
            if (root < max_plans) self.block_top[root] = planned.out;
            for (0..@min(self.plans.len, max_plans)) |child| {
                if (self.sub_out[child] == none) continue;
                self.sub_out[child] = self.removeTrivialScans(self.sub_out[child], false);
            }
            // Block tops that were removed scans: their children.
            for (&self.block_top) |*top| {
                while (top.* != none and self.removedScan(top.*)) top.* = self.outs[top.*].first;
            }
            // Each sublink's plan hangs under the top node of the block
            // whose expression evaluates it (SubPlans move to the node
            // that prints the expression when one does).
            for (0..@min(self.plans.len, max_plans)) |child| {
                if (self.sub_out[child] == none) continue;
                const block = self.sub_block[child];
                if (block < max_plans and self.block_top[block] != none) self.sub_parent[child] = self.block_top[block];
            }
            return planned.out;
        }
    };
}
