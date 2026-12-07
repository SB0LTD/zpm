//! Query execution (Layer 0, design §4.9): candidate scans with the
//! primary-key probe, WHERE filters, projections, ORDER BY and LockRows over
//! typed expressions, all under the statement snapshot. A failing SELECT
//! leaves the caller's result untouched: every fallible evaluation (and every
//! lock wait) completes before the first result byte is written.
const math = @import("std").math;
const types = @import("types.sig");
const ast = @import("ast.sig");
const storage = @import("storage.sig");
const expr = @import("expr.sig");
const binder = @import("binder.sig");
const value_module = @import("value.sig");
const sort_module = @import("sort.sig");
const top_n = @import("top_n.sig");
const stack_guard = @import("stack_guard.sig");
const catalog = @import("catalog.sig");
const aggregate_stats = @import("aggregates_stat.sig");
const numeric_module = @import("numeric.sig");
const tablesample = @import("tablesample.sig");
const collect_module = @import("aggregates_collect.sig");
const array_module = @import("array.sig");
const json_eval = @import("json_eval.sig");
const xml_eval = @import("xml_eval.sig");
const types_ext_eval = @import("types_ext_eval.sig");
const regex_eval = @import("regex_eval.sig");
const json_sets = @import("json_sets.sig");
const temporal = @import("temporal.sig");
const join_hash = @import("join_hash.sig");
const builtin = @import("builtin");
const Error = types.Error;
const none = ast.none;

pub fn Exec(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const E = expr.Eval(config);
    const B = binder.Binder(config);
    const Ast = ast.Ast(config);
    const Io = value_module.Io(config);
    const JH = join_hash;
    const JHP = join_hash.Probes(config);
    return struct {
        pub const work_rows = types.workRows(config);
        pub const work_cells = work_rows * 2 * config.columns;
        pub const work_refs = work_rows * 4 * (config.relations + 4);
        const integer_topk_capacity = if (config.external_workspace) 256 else types.workRows(config);
        const absent: u32 = 0xffffffff;
        /// projectedDimensionMap memo markers (never cell indices).
        const unresolved_label: u32 = 0xfffffffe;
        const present_label: u32 = 0xfffffffd;
        const group_relation = B.group_relation;

        /// Row handles in Work.refs: cell offsets of materialized rows, or
        /// version indices of a base table's visible rows.
        pub const List = struct {
            start: u32 = 0,
            count: u32 = 0,
            /// A grouped top-N heap (top_n.sig): the spare row's cells; the
            /// handles are then in heap order until finish sorts them.
            heap_spare: u32 = absent,
        };

        const Tuples = struct { start: u32, count: u32, width: u32 };
        // A tuple keeps its sources live together while expressions evaluate.
        const TupleRows = [config.relations]S.VersionRowScratch;

        const CteRun = struct {
            state: enum { idle, iterating, done } = .idle,
            rows: List = .{},
            working: List = .{},
        };

        /// An uncorrelated subquery's rows for the statement, with a hashed
        /// IN membership table over its first column (PERF-02), or the hash
        /// memo of a correlated single-table subquery: every visible row of
        /// its table in scan order, hashed by the correlation key.
        const Cache = struct {
            valid: bool = false,
            rows: List = .{},
            hash: enum(u8) { none, built, sorted, unusable } = .none,
            table: JH.Table = .{},
            has_null: bool = false,
            memo: enum(u8) { none, built, parted, unusable } = .none,
            memo_keys: JH.Keys = .{},
            /// A decorrelated block (binder Plan.decor, planner lane):
            /// `built` holds its rows for the statement in `rows`, hashed
            /// by their key columns in `table`; `per_key` runs the written
            /// form for each outer row instead (`limited`: because the
            /// keyed rows did not fit the workspace; `rescans` counts the
            /// runs that then read the block's tables whole).
            decor: enum(u8) { none, built, parted, per_key } = .none,
            /// A block with one range correlation (Plan.range, planner
            /// lane). EXISTS: the smallest and the largest key, two cells
            /// at `range_keys`, `range_count` keys seen. An aggregate:
            /// the `range_count` keys sorted, two references each, at
            /// `range_keys`, and the aggregates' running values, one
            /// record per position, at `range_states`.
            range: enum(u8) { none, built, unusable } = .none,
            range_keys: u32 = 0,
            range_count: u32 = 0,
            range_states: u32 = 0,
            /// Class mode (`parted`, planner lane): the block's keys are
            /// split into `parts` classes, by range of a single integer
            /// key (`part_low`, `part_span`) or by key hash; the rows of
            /// class `part` are the ones held, in the reserved cells and
            /// references `part_cells` / `part_refs` (low, high).
            parts: u32 = 0,
            part: u32 = 0xffffffff,
            part_ranged: bool = false,
            part_low: i64 = 0,
            part_span: u64 = 0,
            part_cells: [2]u32 = .{ 0, 0 },
            part_refs: [2]u32 = .{ 0, 0 },
            limited: bool = false,
            rescans: u32 = 0,
            /// The one row an aggregating block yields over no input,
            /// computed on first need (`no_row`: HAVING rejects it).
            empty: enum(u8) { unknown, row, no_row } = .unknown,
            empty_row: u32 = 0,
            /// The cell offset of the block's written form (decorPerKey),
            /// once copied.
            written: bool = false,
            written_at: u32 = 0,
            /// A correlated block's rows by the values of the enclosing
            /// columns it reads (binder Plan.params): an open-addressed
            /// table of entry cell offsets at `keyed_slots`. `closed`
            /// keeps answering but takes no new entry.
            keyed: enum(u8) { none, open, closed, unusable } = .none,
            keyed_slots: u32 = 0,
            keyed_mask: u32 = 0,
            keyed_used: u32 = 0,
            keyed_cells: u32 = 0,
            keyed_hits: u32 = 0,
            keyed_runs: u32 = 0,
        };

        const Mark = struct { cells: usize, refs: usize };

        /// Per-statement evidence for streaming read paths. Counts
        /// include nested eligible plans; scratch figures are per-plan peaks.
        pub const StreamStats = struct {
            rows: usize = 0,
            summary_rows: usize = 0,
            summary_plans: usize = 0,
            dense_plans: usize = 0,
            compact_plans: usize = 0,
            compact_rows: usize = 0,
            wide_dense_plans: usize = 0,
            narrow_dense_plans: usize = 0,
            factor_plans: usize = 0,
            factor_keys: usize = 0,
            membership_projection_rows: usize = 0,
            factor_selected_rows: usize = 0,
            factor_sparse_predicates: usize = 0,
            typed_group_plans: usize = 0,
            narrow_typed_group_plans: usize = 0,
            typed_group_channels: usize = 0,
            dimension_group_plans:usize=0,
            independent_dimension_plans: usize = 0,
            fact_summary_plans: usize = 0,
            fact_summary_cells: usize = 0,
            independent_sparse_plans: usize = 0,
            dimension_pivot_plans: usize = 0,
            dimension_group_keys:usize=0,
            dimension_group_ids:usize=0,
            dimension_group_rows:usize=0,
            dimension_group_channels: usize = 0,
            narrow_dimension_group_plans: usize = 0,
            nonnull_dimension_group_plans: usize = 0,
            dimension_rollup_plans:usize=0,
            dimension_distinct_plans:usize=0,
            late_distinct_plans: usize = 0,
            nested_factor_plans: usize = 0,
            nested_factor_keys: usize = 0,
            presence_rejected_blocks:usize=0,
            gathered_rows: usize = 0,
            distinct_bitmap_bytes: usize = 0,
            groups: usize = 0,
            date_key_memo_hits: usize = 0,
            date_key_memo_misses: usize = 0,
            dimension_date_group_plans: usize = 0,
            dimension_date_keys: usize = 0,
            rollup_folded_leaves: usize = 0,
            joined_projection_plans: usize = 0,
            joined_topk_plans: usize = 0,
            probes: usize = 0,
            /// Nested-loop and aggregate lookups through ordered indexes.
            index_probes: usize = 0,
            window_frame_rows:usize=0,
            window_prefix_rows:usize=0,
            window_scalar_visits:usize=0,
            window_tree_builds:usize=0,
            window_tree_visits:usize=0,
            window_range_probes:usize=0,
            dimension_probes: usize = 0,
            prefix_rejected: usize = 0,
            cascade_rejected: usize = 0,
            scratch_cells: usize = 0,
            scratch_refs: usize = 0,
            /// Hash joins (PERF-01) and their build rows; sorted fallbacks.
            hash_joins: usize = 0,
            hash_build_rows: usize = 0,
            sorted_joins: usize = 0,
            /// Hashed IN (subquery) tables and correlated subquery memos
            /// (PERF-02) built, and memo probes answered.
            hashed_in_lists: usize = 0,
            memo_builds: usize = 0,
            memo_probes: usize = 0,
            /// Table memos rebuilt for one class of keys (planner lane).
            memo_passes: usize = 0,
            /// Fact scans split across lanes, and the helper lanes they used.
            lane_scans: usize = 0,
            lane_helpers: usize = 0,
            /// Dimension key maps resolved on lanes.
            lane_maps: usize = 0,
            /// Dense NULL-free folds into narrow per-key totals.
            narrow_folds: usize = 0,
            /// Dimension maps built from committed projections (no probes per key).
            projected_maps: usize = 0,
            /// Bytes of narrow scan columns the dense kernels read (rows x widths).
            scan_bytes: usize = 0,
            /// ORDER BY ... LIMIT k finished through a k-row heap.
            top_rows: usize = 0,
            /// Grouped ORDER BY ... LIMIT blocks kept in a heap, and the groups offered to it.
            top_group_plans: usize = 0,
            top_group_offers: usize = 0,
            /// Joined top-N rows rejected on their ORDER BY columns alone.
            late_rejected_rows: usize = 0,
            /// Fact rows of a joined top-N that skipped their dimension probes.
            late_probe_skips: usize = 0,
            /// Dense folds into per-lane arrays by group ordinal (flushed after the scan).
            compact_folds: usize = 0,
            /// Decorrelated blocks (planner lane): keyed results built,
            /// their probes, and runs of a block's written form for one
            /// outer row.
            decor_builds: usize = 0,
            decor_probes: usize = 0,
            decor_rescans: usize = 0,
            /// Runs of a decorrelated block for one class of its keys
            /// (class mode, planner lane).
            decor_passes: usize = 0,
            /// Blocks with a range correlation sorted once, and outer rows
            /// answered from them by binary search (planner lane).
            range_builds: usize = 0,
            range_probes: usize = 0,
            /// First joins driven from the second item (planner lane).
            reverse_joins: usize = 0,
            /// Joined rows grouped by hashed key instead of a sort, and
            /// grouped joins folded while their second table was read
            /// (planner lane).
            hash_groups: usize = 0,
            fold_groups: usize = 0,
            /// Of the hash groups: those fed by the join as it ran.
            sink_groups: usize = 0,
            /// Blocks read one class of a subquery's keys at a time.
            class_orders: usize = 0,
            /// Equi-join stages run in passes over a part of their inner
            /// rows, and the passes (two rounds of the classes each), and
            /// IN lists searched sorted because their hash table did not
            /// fit (planner lane).
            partition_joins: usize = 0,
            partition_passes: usize = 0,
            sorted_in_lists: usize = 0,
            /// Correlated blocks answered from their key memo, and their
            /// runs with a memo open.
            keyed_hits: usize = 0,
            keyed_runs: usize = 0,
        };
        pub const ReadStats = struct {
            projected_filter_scans: usize = 0,
            /// Projected filters whose output came from the narrow columns by slot.
            projected_filter_slots: usize = 0,
            /// Bytes of narrow scan columns the projected filter and its slot
            /// projection read.
            scan_bytes: usize = 0,
            /// Bytes the slot projection wrote into result rows: a tag and one
            /// 8-byte value per cell (versus a whole Cell copied from a version row).
            result_cell_bytes: usize = 0,
            projected_filter_rows: usize = 0,
            projected_topk_scans: usize = 0,
            key_probes: usize = 0,
            key_walks: usize = 0,
            key_fallbacks: usize = 0,
            key_successes: usize = 0,
            nonnull_sort_keys: usize = 0,
            /// Ordered index walks (B11 wave 5) and the entries they read.
            index_scans: usize = 0,
            index_entries: usize = 0,
            lane_scans: usize = 0,
            lane_helpers: usize = 0,
        };

        /// One lane of an intra-query scan: `lane` is in [0, lanes).
        pub const LaneTask = *const fn (arg: *anyopaque, lane: usize, lanes: usize) void;

        /// Intra-query scan lanes, installed by the owner of a reader's
        /// workspace (Work.lanes). `run` calls task(arg, 0, lanes) on the
        /// calling thread and task(arg, lane, lanes) for every lane in
        /// [1, lanes) on helper threads it grants, at most `wanted` and
        /// possibly none, and returns `lanes` only after every lane returned.
        /// Lanes read statement-immutable table data and write lane-private
        /// scratch; only lane 0 (the statement's thread) touches the session,
        /// the workspace allocator or statistics. The hook's owner keeps the
        /// shared data stable (its read gate) for the whole call. `helpers`
        /// bounds the request; the grant follows the owner's CPU policy.
        pub const LaneHook = struct {
            ptr: *anyopaque,
            helpers: usize,
            run: *const fn (ptr: *anyopaque, wanted: usize, task: LaneTask, arg: *anyopaque) usize,
        };
        pub const max_scan_lanes: usize = 16;
        /// Rows one lane claims at a time, and the rows a lane must have
        /// before a scan asks for it.
        pub const lane_chunk_rows: usize = 16384;
        pub const lane_min_rows: usize = 4 * lane_chunk_rows;

        /// Runs a chunked scan of slots [0, rows) on lane 0 plus up to
        /// `helpers` granted lanes. K supplies `begin(lane)`, preparing a
        /// helper lane's private state, and `range(lane, chunk, start, end) bool`
        /// over 64-aligned starts; false stops every lane and fails with
        /// WorkspaceCapacity so the caller can retain ordinary SQL. Lane 0
        /// charges every scanned slot to the statement's work control, so
        /// cancellation and work limits keep their meaning.
        fn LaneJob(comptime K: type) type {
            return struct {
                kernel: *K,
                session: *const value_module.Session,
                rows: usize,
                chunk_rows: usize,
                chunks: usize,
                next: usize = 0,
                done: usize = 0,
                charged: usize = 0,
                stop: u32 = 0,
                kernel_failed: u32 = 0,
                failure: ?Error = null,
                const Job = @This();
                fn task(raw: *anyopaque, lane: usize, lanes: usize) void {
                    _ = lanes;
                    const job: *Job = @ptrCast(@alignCast(raw));
                    if (lane != 0) job.kernel.begin(lane);
                    while (@atomicLoad(u32, &job.stop, .acquire) == 0) {
                        const chunk = @atomicRmw(usize, &job.next, .Add, 1, .monotonic);
                        if (chunk >= job.chunks) break;
                        const start = chunk * job.chunk_rows;
                        const end = @min(start + job.chunk_rows, job.rows);
                        if (!job.kernel.range(lane, chunk, start, end)) {
                            @atomicStore(u32, &job.kernel_failed, 1, .release);
                            @atomicStore(u32, &job.stop, 1, .release);
                            break;
                        }
                        const total = @atomicRmw(usize, &job.done, .Add, end - start, .monotonic) + (end - start);
                        if (lane == 0) {
                            job.session.checkpoints(total - job.charged) catch |err| {
                                job.failure = err;
                                @atomicStore(u32, &job.stop, 1, .release);
                                break;
                            };
                            job.charged = total;
                        }
                    }
                }
            };
        }

        /// Drives a LaneJob: lane 0 on the calling thread, helpers through
        /// `hook` when granted. Returns the number of lanes that ran.
        fn driveLanes(comptime K: type, kernel: *K, session: *const value_module.Session, hook: ?LaneHook,
            rows: usize, helpers: usize, chunk_rows: usize) Error!usize {
            const Job = LaneJob(K);
            var job: Job = .{ .kernel = kernel, .session = session, .rows = rows, .chunk_rows = chunk_rows,
                .chunks = (rows + chunk_rows - 1) / chunk_rows };
            var lanes: usize = 1;
            if (helpers != 0 and job.chunks > 1 and hook != null) {
                lanes = hook.?.run(hook.?.ptr, @min(helpers, job.chunks - 1), &Job.task, &job);
            } else Job.task(&job, 0, 1);
            if (job.failure) |err| return err;
            if (@atomicLoad(u32, &job.kernel_failed, .acquire) != 0) return error.WorkspaceCapacity;
            try session.checkpoints(@atomicLoad(usize, &job.done, .acquire) - job.charged);
            return lanes;
        }

        /// The statement's query workspace (design §4.9): caller-owned,
        /// uninitialized until a statement writes it. Scratch grows from the
        /// bottom and is released per correlated subquery evaluation;
        /// materialized CTEs and uncorrelated subquery results are copied
        /// to the top and live for the statement.
        pub const Work = struct {
            cells: if (config.external_workspace) []V.Cell else [work_cells]V.Cell = if (config.external_workspace) &.{} else undefined,
            cell_low: usize = 0,
            cell_high: usize = if (config.external_workspace) 0 else work_cells,
            refs: if (config.external_storage) []u32 else [work_refs]u32 = if (config.external_storage) &.{} else undefined,
            ref_low: usize = 0,
            ref_high: usize = if (config.external_storage) 0 else work_refs,
            ctes: [config.ctes]CteRun = undefined,
            cache: [config.subqueries]Cache = undefined,
            stream_stats: StreamStats = .{},
            read_stats: ReadStats = .{},
            /// System-view rows (catalog.sig View) for this statement; set by
            /// the Database before it runs a query (kept across resets).
            views: ?ViewHook = null,
            /// Row locks of locking plans (B12 wave 7, ddl-compat); set by
            /// the Database with `views`.
            row_locker: ?RowLockHook = null,
            /// Helper lanes for large fact scans; kept across resets. Null
            /// runs every scan on the statement's thread.
            lanes: ?LaneHook = null,
            /// RETURNING rows of data-modifying WITH entries (B11), held at
            /// the top of the workspace across resets until the statement ends.
            pinned_cells: usize = 0,
            pinned_refs: usize = 0,
            dml_rows: [config.ctes]List = undefined,
            value_backing: [types.catalogValueBytes(config)]u8 = undefined,
            values: types.ValueBytes = .{},
            /// Runtime-sized statement scratch (value-heap lane, B12 wave 7):
            /// Database.bindValueMemory replaces value_backing with it.
            value_region: []u8 = &.{},
            /// Nested statements (B11 wave 4): the cells, refs and value
            /// bytes below the floors and the cells and refs above the tops
            /// belong to the statements suspended under the running one.
            floor_cells: usize = 0,
            top_cells: usize = 0,
            floor_refs: usize = 0,
            top_refs: usize = 0,
            floor_values: usize = 0,
            /// Contracts only (kept across resets): correlated blocks run
            /// as written for every outer row, with no keyed result and no
            /// key memo (the table memo of PERF-02 stays). The oracle the
            /// planner lane is checked against
            /// (tests/test_sql_decorrelate.sig).
            written_only: bool = false,
            /// Which part of the workspace last refused an allocation
            /// (types.Limit: cells, references, or the result's rows), for
            /// the message of a statement that fails for want of room.
            limit: types.Limit = .none,
            /// What the innermost stage that met the refusal was holding
            /// (types.Held; set as the error leaves that stage).
            holding: types.Held = .none,
            /// For Limit.matched_rows: how many fit. For work_rescans: how
            /// many outer rows were served.
            limit_count: usize = 0,
            /// For Limit.work_fit: what did not fit (a literal).
            fit: []const u8 = "",
            /// Room set aside for decorrelated blocks in class mode
            /// (planner lane, Exec.decorPartOpen): a quarter of the
            /// workspace that was free when the first one entered it, a
            /// quarter of which each of up to four blocks of the statement
            /// uses for the one class of rows it holds.
            part_cells: [2]usize = .{ 0, 0 },
            part_refs: [2]usize = .{ 0, 0 },
            part_blocks: u8 = 0,

            /// The statement value region: the bound scratch, else inline.
            pub fn valueBacking(self: *Work) []u8 {
                return if (self.value_region.len != 0) self.value_region else &self.value_backing;
            }

            /// 54000 from the query workspace: which part was short is
            /// recorded for the statement's message (Database.limitFailure
            /// names it, what was held and the option that raises it).
            pub fn short(self: *Work, limit: types.Limit) Error {
                self.limit = limit;
                self.holding = .none;
                return error.WorkspaceCapacity;
            }

            /// Likewise, from a list of the workspace that holds `count`.
            pub fn shortOf(self: *Work, limit: types.Limit, count: usize) Error {
                self.limit_count = count;
                return self.short(limit);
            }

            /// A workspace refusal of the single-table path that named no
            /// part is its one list: the rows it matched (selectMode).
            pub fn matched(self: *Work, err: Error) Error {
                if (err == error.WorkspaceCapacity and self.limit == .none) self.limit = .matched_rows;
                return err;
            }

            fn setupValues(self: *Work, session: *const value_module.Session) value_module.Session {
                self.values = .{ .bytes = self.valueBacking()[self.floor_values..] };
                var active = session.*;
                active.value_bytes = &self.values;
                return active;
            }

            fn reset(self: *Work) void {
                self.cell_low = self.floor_cells;
                self.cell_high = self.cells.len - self.top_cells - self.pinned_cells;
                self.ref_low = self.floor_refs;
                self.ref_high = self.refs.len - self.top_refs - self.pinned_refs;
                self.stream_stats = .{};
                self.read_stats = .{};
                self.limit = .none;
                self.holding = .none;
                self.part_blocks = 0;
                for (&self.ctes) |*cte| cte.* = .{};
                // Only the flags: the other fields are read once they say so.
                for (&self.cache) |*entry| {
                    entry.valid = false;
                    entry.hash = .none;
                    entry.memo = .none;
                    entry.decor = .none;
                    entry.limited = false;
                    entry.range = .none;
                    entry.parts = 0;
                    entry.part_ranged = false;
                    entry.rescans = 0;
                    entry.empty = .unknown;
                    entry.written = false;
                    entry.keyed = .none;
                }
            }
        };

        /// Locks one base row version for the snapshot's transaction
        /// (SELECT ... FOR UPDATE / SHARE in the general engine, B12 wave 7):
        /// the newest version now locked, or null when the row is skipped
        /// (SKIP LOCKED, or deleted meanwhile). A wait parks the statement.
        pub const RowLockHook = struct {
            ptr: *anyopaque,
            lock: *const fn (ptr: *anyopaque, table_index: usize, version: u32, snap: storage.Snapshot, strength: ast.LockStrength, wait: ast.LockWait) Error!?u32,
        };

        /// Produces a system view's rows into the workspace at scan time.
        pub const ViewHook = struct {
            ptr: *anyopaque,
            rows: *const fn (ptr: *anyopaque, view: catalog.View, sink: *RowSink) Error!void,
            sequence_rows: ?*const fn (ptr: *anyopaque, slot: usize, sink: *RowSink) Error!void = null,
        };

        /// Appends rows of `width` cells to a workspace row list.
        pub const RowSink = struct {
            query: *Query,
            list: List,
            width: usize,
            source_index: usize = 0,
            projection: ?*CatalogProjection = null,
            filter: ?*CatalogFilter = null,

            const CatalogProjection = struct {
                plan: *const B.Plan,
                context: E.Context,
                wanted: u64,
            };
            const CatalogFilter = struct { context: E.Context, predicate: u16 };

            pub fn valueBytes(self: *const RowSink) ?*types.ValueBytes {
                return self.query.session.value_bytes;
            }

            /// In a single bound query block, all column references are in
            /// this pool and their relation ordinals have one meaning.
            pub fn referencesColumn(self: *const RowSink, column: usize) bool {
                if (self.query.plans.len != 1) return true;
                for (self.query.pool.nodes[0..self.query.pool.len]) |node| {
                    if (node.kind == .column and node.level == 0 and node.relation == self.source_index and node.column == column) return true;
                }
                return false;
            }

            pub fn add(self: *RowSink, cells: []const V.Cell) Error!void {
                try self.query.session.checkpoint();
                // An emitter whose row disagrees with its view's width would
                // write into the next workspace row (B12 wave 7, RB-20).
                if (cells.len != self.width) return error.InternalError;
                if (self.projection) |projection| {
                    if (self.list.count >= projection.wanted) return;
                    projection.context.tuple[0] = cells.ptr;
                    if (try keep(&projection.context, projection.plan.where, null)) {
                        try self.query.projectRow(projection.plan, &projection.context, &self.list);
                    }
                    return;
                }
                if (self.filter) |filter| {
                    const source = self.source_index;
                    filter.context.tuple[source] = cells.ptr;
                    if (!try self.query.earlyKeepWithin(&filter.context, filter.predicate, source, source, true)) return;
                }
                const at = try self.query.cells(self.width);
                for (cells, 0..) |cell, index| self.query.work.cells[at + index] = cell;
                try self.query.push(&self.list, at);
            }
        };

        /// Executes a bound general query (joins, grouping, DISTINCT,
        /// subqueries, CTEs, set operations). Every row is computed in the
        /// workspace first; `result` is written only after success.
        pub const Query = struct {
            tables: *const [config.tables]S.Table,
            source: []const u8,
            pool: *const Ast.Pool,
            plans: *const B.Plans,
            snap: storage.Snapshot,
            session: *const value_module.Session,
            work: *Work,
            committed_only: bool = false,
            hook: E.Hook = undefined,
            /// Correlated subqueries may keep a per-statement hash memo of
            /// their table (PERF-02): only for a query statement, whose rows
            /// are all computed before anything is written.
            memo_allowed: bool = false,
            /// What the statement's expression pool holds (poolState).
            pool_state: PoolState = .unknown,
            /// The running block's operators may be replayed (repeatable).
            repeat: bool = false,
            /// The written form of a decorrelated block while it runs for
            /// one outer row: a plan copy standing for plan `alias_id`.
            alias: ?*const B.Plan = null,
            alias_id: usize = 0,
            /// The root block when every subquery it evaluates has been
            /// settled into a literal for this run (settle), else none.
            settled_root: u16 = none,
            /// The block whose join is running, and the class filter of a
            /// decorrelated block being run for one class of its keys
            /// (planner lane; decorPartBuild).
            joining: ?*const B.Plan = null,
            gate: ?Gate = null,
            /// The groups of a grouped block whose join's rows go straight
            /// into them as its last stage yields them (planner lane;
            /// sinkGroup).
            sink: ?Sink = null,
            /// A block asked to be run again one class of a subquery's
            /// keys at a time (planner lane; wantOrder, classOrdered).
            reorder: ?Reorder = null,

            /// `plain`: no subquery and only repeatable functions (every
            /// operator may be replayed); `sublinks`: subqueries, only
            /// repeatable functions; `effects`: a function whose calls
            /// cannot be repeated or moved (volatile, a routine).
            const PoolState = enum(u8) { unknown, plain, sublinks, effects };

            fn poolState(self: *Query) PoolState {
                if (self.pool_state == .unknown) {
                    var state: PoolState = .plain;
                    for (self.pool.nodes[0..self.pool.len]) |node| {
                        if (node.kind == .function) {
                            if (ast.canRepeatFunction(node.func)) continue;
                            state = .effects;
                            break;
                        }
                        if (node.kind == .scalar_subquery or node.kind == .exists_subquery or node.kind == .in_subquery) state = .sublinks;
                    }
                    self.pool_state = state;
                }
                return self.pool_state;
            }

            fn mark(self: *const Query) Mark {
                return .{ .cells = self.work.cell_low, .refs = self.work.ref_low };
            }

            /// Helper lanes worth requesting for a scan over `rows` slots.
            fn laneHelpers(self: *const Query, rows: usize) usize {
                const hook = self.work.lanes orelse return 0;
                return @min(@min(hook.helpers, max_scan_lanes - 1), (rows / lane_min_rows) -| 1);
            }

            /// Helpers that also fit `bytes` of private state each in at most
            /// half of the remaining cell scratch.
            fn laneHelpersFor(self: *const Query, rows: usize, bytes: usize) usize {
                const wanted = self.laneHelpers(rows);
                if (wanted == 0) return 0;
                const cells_each = (bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell) + 1;
                return @min(wanted, (self.work.cell_high - self.work.cell_low) / 2 / cells_each);
            }

            /// Private, Cell-aligned state for helper lanes 1..helpers, each
            /// `bytes` long. Lanes initialize their own state in `begin`.
            fn laneStates(self: *Query, helpers: usize, bytes: usize) Error![*]u8 {
                if (helpers == 0) return @ptrCast(&self.work.cells[self.work.cell_low]);
                const stride = (bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                const at = try self.cells(stride * helpers);
                return @ptrCast(&self.work.cells[at]);
            }

            /// Base pointers of the workspace arrays, inline or external.
            fn cellBase(self: *const Query) [*]V.Cell {
                return if (comptime config.external_workspace) self.work.cells.ptr else &self.work.cells;
            }
            fn refBase(self: *const Query) [*]u32 {
                return if (comptime config.external_storage) self.work.refs.ptr else &self.work.refs;
            }

            fn laneStride(bytes: usize) usize {
                return (bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell) * @sizeOf(V.Cell);
            }

            fn runLanes(self: *Query, comptime K: type, kernel: *K, rows: usize, helpers: usize) Error!usize {
                return self.runLanesChunked(K, kernel, rows, helpers, lane_chunk_rows);
            }

            fn runLanesChunked(self: *Query, comptime K: type, kernel: *K, rows: usize, helpers: usize, chunk_rows: usize) Error!usize {
                const lanes = try driveLanes(K, kernel, self.session, self.work.lanes, rows, helpers, chunk_rows);
                if (lanes > 1) {
                    self.work.stream_stats.lane_scans += 1;
                    self.work.stream_stats.lane_helpers += lanes - 1;
                }
                return lanes;
            }

            fn release(self: *Query, at: Mark) void {
                self.work.cell_low = at.cells;
                self.work.ref_low = at.refs;
            }

            fn cells(self: *Query, count: usize) Error!u32 {
                try self.session.checkpoint();
                const work = self.work;
                if (work.cell_high - work.cell_low < count) return work.short(.work_cells);
                const at = work.cell_low;
                work.cell_low += count;
                return @intCast(at);
            }

            fn refs(self: *Query, count: usize) Error!u32 {
                const work = self.work;
                if (work.ref_high - work.ref_low < count) return work.short(.work_refs);
                const at = work.ref_low;
                work.ref_low += count;
                return @intCast(at);
            }

            fn push(self: *Query, list: *List, handle: u32) Error!void {
                try self.session.checkpoint();
                const at = try self.refs(1);
                if (list.count == 0) list.start = at;
                // A list grows contiguously (RB-10: an error, not UB).
                if (list.start + list.count != at) return error.InternalError;
                self.work.refs[at] = handle;
                list.count += 1;
            }

            fn handles(self: *const Query, list: List) []u32 {
                return self.work.refs[list.start..][0..list.count];
            }

            fn row(self: *const Query, offset: u32) [*]const V.Cell {
                return self.work.cells[offset..].ptr;
            }

            /// Copies `width` cells of every row to the persistent top.
            fn persist(self: *Query, list: List, width: usize) Error!List {
                const work = self.work;
                const cell_count = @as(usize, list.count) * width;
                if (work.cell_high - work.cell_low < cell_count or work.ref_high - work.ref_low < list.count) return work.short(if (work.cell_high - work.cell_low < cell_count) .work_cells else .work_refs);
                work.cell_high -= cell_count;
                work.ref_high -= list.count;
                const out: List = .{ .start = @intCast(work.ref_high), .count = list.count };
                for (self.handles(list), 0..) |offset, index| {
                    const at = work.cell_high + index * width;
                    for (0..width) |column| work.cells[at + column] = work.cells[offset + column];
                    work.refs[out.start + index] = @intCast(at);
                }
                return out;
            }

            fn concatPersistent(self: *Query, a: List, b: List) Error!List {
                const work = self.work;
                const total = @as(usize, a.count) + b.count;
                if (work.ref_high - work.ref_low < total) return work.short(.work_refs);
                work.ref_high -= total;
                const out: List = .{ .start = @intCast(work.ref_high), .count = @intCast(total) };
                @memcpy(work.refs[out.start..][0..a.count], self.handles(a));
                @memcpy(work.refs[out.start + a.count ..][0..b.count], self.handles(b));
                return out;
            }

            fn context(self: *Query, outer: ?*const E.Context) E.Context {
                return .{ .source = self.source, .pool = self.pool, .session = self.session, .outer = outer, .hook = &self.hook };
            }

            pub fn run(self: *Query, plan_id: u16, outer: ?*const E.Context) Error!List {
                const p = &self.plans.items[plan_id];
                if (p.limit_expr != none or p.offset_expr != none) try self.resolveCounts(p, outer);
                // Binding already validates live planning diagnostics. LIMIT 0
                // must not start an aggregate, sort, window or set input at runtime.
                if(p.limit==0) {try self.session.checkpoint();return .{};}
                if (p.set_op != .none) return self.setOperation(p, outer);
                if (p.values != none) return self.valuesRows(p, outer);
                if (p.function != none) return self.tableFunction(p, outer);
                return self.core(p, outer);
            }

            /// A function in FROM (B11). generate_series follows PostgreSQL:
            /// a NULL argument yields no rows, a zero step is 22023, integer
            /// series stop at the type's overflow, numeric NaN / infinite
            /// bounds or steps are 22023. Rows count against the workspace
            /// (54000) and every row passes a work checkpoint. Any other
            /// function yields one row. ORDINALITY numbers rows from 1.
            fn tableFunction(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                if (p.series == .json_table) return self.jsonTableRows(p, outer);
                if (p.series == .xml_table) return self.xmlTableRows(p, outer);
                if (p.series == .partition_ancestors) return self.partitionAncestorRows(p, &ctx);
                if (p.series == .options_to_table) return self.optionRows(p, &ctx);
                if (p.series == .unnest) return self.unnestRows(p, &ctx);
                if (p.series == .routine) return self.routineRows(p, &ctx);
                if (p.series == .subscripts) return self.subscriptRows(p, &ctx);
                if (p.series == .set_function) return self.setFunctionRows(p, &ctx);
                if (p.series == .json_set) return self.jsonSetRows(p, &ctx);
                if (p.series == .transition) return self.transitionRows(p);
                if (p.series == .none) {
                    const at = try self.cells(p.width);
                    const columns = p.count - @intFromBool(p.ordinality);
                    if (p.split_record) try self.recordColumns(p, &ctx, at, columns) else self.work.cells[at] = try E.eval(&ctx, p.function);
                    if (p.ordinality) self.work.cells[at + columns] = .{ .integer = 1 };
                    try self.push(&out, at);
                    return self.finish(p, out);
                }
                var args: [3]V.Cell = undefined;
                var count: usize = 0;
                var arg = self.pool.nodes[p.function].b;
                while (arg != none) : (arg = self.pool.nodes[arg].next) {
                    if (count == 3) return error.UndefinedFunction;
                    args[count] = try E.eval(&ctx, arg);
                    count += 1;
                }
                for (args[0..count]) |cell| if (cell == .null_value) return self.finish(p, out);
                const ty = p.tys[0];
                var one: numeric_module.Numeric = .{};
                one.setCoef(1);
                const step: V.Cell = if (count == 3) args[2] else if (p.series == .numeric) .{ .numeric = one } else .{ .integer = 1 };
                var direction: i8 = 0;
                switch (p.series) {
                    .integer => direction = if (step.integer > 0) 1 else if (step.integer < 0) -1 else 0,
                    .numeric => {
                        for ([_]*const V.Cell{ &args[0], &args[1], &step }) |cell| {
                            if (cell.numeric.special != .finite) return error.InvalidParameterValue;
                        }
                        direction = if (step.numeric.isZero()) 0 else if (step.numeric.negative) -1 else 1;
                    },
                    .timestamp => {
                        // "step size cannot be infinite" (22023, RB-32).
                        if (step == .interval and !temporal.finiteInterval(step.interval)) return error.InvalidParameterValue;
                        const zero: V.Cell = .{ .interval = .{} };
                        direction = V.compare(&step, &zero);
                    },
                    .none, .json_table, .partition_ancestors, .options_to_table, .unnest, .routine, .subscripts, .set_function, .xml_table, .transition, .json_set => unreachable,
                }
                if (direction == 0) return error.InvalidParameterValue;
                var current = args[0];
                var ordinal: i64 = 0;
                while (true) {
                    const order = V.compare(&current, &args[1]);
                    if ((direction > 0 and order > 0) or (direction < 0 and order < 0)) break;
                    const at = try self.cells(p.width);
                    self.work.cells[at] = current;
                    ordinal += 1;
                    if (p.ordinality) self.work.cells[at + 1] = .{ .integer = ordinal };
                    try self.push(&out, at);
                    switch (p.series) {
                        .integer => {
                            const next = @addWithOverflow(current.integer, step.integer);
                            if (next[1] != 0) break;
                            if (ty == .int4 and (next[0] > 2147483647 or next[0] < -2147483648)) break;
                            current = .{ .integer = next[0] };
                        },
                        else => current = try Io.arithmetic(.add, &current, &step, ty, self.session),
                    }
                }
                return self.finish(p, out);
            }

            /// A record-returning function in FROM whose fields are the
            /// columns (pg_get_sequence_data): the record's fields into the
            /// row's first `columns` cells, NULLs for a NULL record.
            noinline fn recordColumns(self: *Query, p: *const B.Plan, ctx: *const E.Context, at: usize, columns: usize) Error!void {
                const target = self.work.cells[at..][0..columns];
                @memset(target, .null_value);
                const value = try E.eval(ctx, p.function);
                if (value == .null_value) return;
                if (value != .record) return error.TypeMismatch;
                var reader = V.Records.Reader.init(value.record.slice());
                var field: V.Records.Field = .{};
                var column: usize = 0;
                while (column < columns and reader.next(&field)) : (column += 1) target[column] = field.cell;
            }

            fn partitionAncestorRows(self: *Query, p: *const B.Plan, ctx: *E.Context) Error!List {
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                const value = try E.eval(ctx, self.pool.nodes[p.function].b);
                if (value == .null_value) return rows;
                const hook = self.session.sequences orelse return error.UnsupportedStatement;
                const lookup = hook.partition_ancestors orelse return error.UnsupportedStatement;
                var ancestors: [config.tables]u32 = undefined;
                const count = try lookup(hook.ptr, @intCast(value.integer), &ancestors);
                for (ancestors[0..count], 1..) |oid, position| {
                    const at = try self.cells(p.width);
                    self.work.cells[at] = .{ .integer = oid };
                    if (p.ordinality) self.work.cells[at + 1] = .{ .integer = @intCast(position) };
                    try self.push(&rows, at);
                }
                return self.finish(p, rows);
            }

            fn optionRows(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                const options = try E.eval(ctx, self.pool.nodes[p.function].b);
                if (options == .null_value) return rows;
                var reader = V.Arrays.Reader.init(options.array.slice());
                var entry: V.Cell = undefined;
                while (reader.next(&entry)) {
                    try self.session.checkpoint();
                    if (entry == .null_value) return error.NullValueNotAllowed;
                    const option = entry.text.slice();
                    const separator = @import("std").mem.indexOfScalar(u8, option, '=');
                    const at = try self.cells(p.width);
                    const row_cells = self.work.cells[at..][0..p.width];
                    row_cells[0] = try E.textCell(option[0 .. separator orelse option.len]);
                    row_cells[1] = if (separator) |index| try E.textCell(option[index + 1 ..]) else .null_value;
                    if (p.ordinality) row_cells[2] = .{ .integer = @as(i64, rows.count) + 1 };
                    try self.push(&rows, at);
                }
                return self.finish(p, rows);
            }

            /// A user routine in FROM (B11 wave 4): an inlined SQL body
            /// (`c` of the call: its plan) runs over the arguments' frame;
            /// other routines emit their rows through the routine hook. A
            /// STRICT routine with a NULL argument gives no row (a set) or
            /// one NULL row. ORDINALITY numbers rows from 1.
            fn routineRows(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                const call = &self.pool.nodes[p.function];
                const hook = self.session.routines orelse return error.UnsupportedStatement;
                var args: [config.routine_args]V.Cell = undefined;
                var count: usize = 0;
                var defaulted: u64 = 0;
                var item = call.b;
                while (item != none) : (item = self.pool.nodes[item].next) {
                    if (count == args.len or count == 64) return error.ColumnCapacity;
                    if (self.pool.nodes[item].kind == .default_value) {
                        defaulted |= @as(u64, 1) << @intCast(count);
                        args[count] = .null_value;
                    } else args[count] = try E.eval(ctx, item);
                    count += 1;
                }
                const routine: usize = @intCast(call.integer);
                const columns = p.count - @intFromBool(p.ordinality);
                var sink: RoutineSink = .{ .query = self, .plan = p, .columns = columns, .list = .{ .start = @intCast(self.work.ref_low) } };
                // A composite result yields one record per row (records
                // lane), unless an inlined body gives the field columns.
                sink.split = p.split_record and (call.c == none or self.plans.items[@intCast(self.pool.nodes[call.c].integer)].count == 1);
                if (call.c != none) {
                    const prepare = hook.prepare orelse return error.UnsupportedStatement;
                    if (!try prepare(hook.ptr, routine, &args, count, defaulted)) {
                        if (!call.boolean) {
                            const nulls: [types.projectionColumns(config)]V.Cell = @splat(.null_value);
                            try RoutineSink.emit(&sink, &nulls);
                        }
                        return self.finish(p, sink.list);
                    }
                    const frame: E.Frame = .{ .cells = &args, .count = count };
                    var inner = ctx.*;
                    inner.frame = &frame;
                    const body = try self.run(@intCast(self.pool.nodes[call.c].integer), &inner);
                    sink.list = .{ .start = @intCast(self.work.ref_low) };
                    for (self.handles(body)) |handle| try RoutineSink.emit(&sink, self.row(handle));
                    return self.finish(p, sink.list);
                }
                const rows = hook.rows orelse return error.UnsupportedStatement;
                try rows(hook.ptr, routine, &args, count, defaulted, &sink, &RoutineSink.emitOpaque);
                return self.finish(p, sink.list);
            }

            /// A REFERENCING transition table (B11 wave 5): the rows of the
            /// firing trigger's statement, from the routine hook.
            fn transitionRows(self: *Query, p: *const B.Plan) Error!List {
                const hook = self.session.routines orelse return error.UnsupportedStatement;
                const transition = hook.transition orelse return error.UnsupportedStatement;
                const code: u64 = @intCast(self.pool.nodes[p.function].integer);
                var sink: RoutineSink = .{ .query = self, .plan = p, .columns = p.count - @intFromBool(p.ordinality), .list = .{ .start = @intCast(self.work.ref_low) } };
                try transition(hook.ptr, code, &sink, &RoutineSink.emitOpaque);
                return self.finish(p, sink.list);
            }

            const RoutineSink = struct {
                query: *Query,
                plan: *const B.Plan,
                columns: usize,
                list: List,
                split: bool = false,

                fn emit(self: *RoutineSink, values: [*]const V.Cell) Error!void {
                    const at = try self.query.cells(self.plan.width);
                    if (self.split) {
                        // The fields of the record (a NULL one: NULLs).
                        const target = self.query.work.cells[at..][0..self.columns];
                        @memset(target, .null_value);
                        if (values[0] == .record) {
                            var reader = V.Records.Reader.init(values[0].record.slice());
                            var field: V.Records.Field = .{};
                            var index: usize = 0;
                            while (index < target.len and reader.next(&field)) : (index += 1) target[index] = field.cell;
                        } else if (values[0] != .null_value) return error.TypeMismatch;
                    } else @memcpy(self.query.work.cells[at..][0..self.columns], values[0..self.columns]);
                    if (self.plan.ordinality) self.query.work.cells[at + self.columns] = .{ .integer = @as(i64, self.list.count) + 1 };
                    try self.query.push(&self.list, at);
                }

                fn emitOpaque(ptr: *anyopaque, values: *const anyopaque) Error!void {
                    const self: *RoutineSink = @ptrCast(@alignCast(ptr));
                    return self.emit(@ptrCast(@alignCast(values)));
                }
            };

            /// unnest(array [, array ...]) in FROM: the arrays in lockstep,
            /// shorter ones padded with NULL (B11 wave 4: several arrays).
            fn unnestRows(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                if (p.split_record) return self.unnestRecords(p, ctx);
                const columns = p.count - @intFromBool(p.ordinality);
                var readers: [config.columns]V.Arrays.Reader = undefined;
                var longest: usize = 0;
                var arg = self.pool.nodes[p.function].b;
                for (0..columns) |column| {
                    const slot = try self.cells(1);
                    self.work.cells[slot] = try E.eval(ctx, arg);
                    arg = self.pool.nodes[arg].next;
                    if (self.work.cells[slot] == .multirange) self.work.cells[slot] = try types_ext_eval.TypesExt(config, E).rangesArray(&self.work.cells[slot]);
                    const value = &self.work.cells[slot];
                    readers[column] = if (value.* == .null_value) .{ .bytes = &.{}, .element = .integer, .at = 0, .total = 0 } else V.Arrays.Reader.init(value.array.slice());
                    longest = @max(longest, readers[column].total);
                }
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                for (0..longest) |index| {
                    try self.session.checkpoint();
                    const at = try self.cells(p.width);
                    for (0..columns) |column| {
                        var element: V.Cell = .null_value;
                        if (!readers[column].next(&element)) element = .null_value;
                        self.work.cells[at + column] = element;
                    }
                    if (p.ordinality) self.work.cells[at + columns] = .{ .integer = @as(i64, @intCast(index)) + 1 };
                    try self.push(&rows, at);
                }
                return self.finish(p, rows);
            }

            /// unnest of one array of a composite type in FROM (records
            /// lane): every element's fields are the columns (a NULL
            /// element: NULLs).
            fn unnestRecords(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                const columns = p.count - @intFromBool(p.ordinality);
                const slot = try self.cells(1);
                self.work.cells[slot] = try E.eval(ctx, self.pool.nodes[p.function].b);
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                if (self.work.cells[slot] == .null_value) return self.finish(p, rows);
                var reader = V.Arrays.Reader.init(self.work.cells[slot].array.slice());
                var element: V.Cell = undefined;
                var index: usize = 0;
                while (reader.next(&element)) : (index += 1) {
                    try self.session.checkpoint();
                    const at = try self.cells(p.width);
                    const target = self.work.cells[at..][0..columns];
                    @memset(target, .null_value);
                    if (element == .record) {
                        var fields = V.Records.Reader.init(element.record.slice());
                        var field: V.Records.Field = .{};
                        var column: usize = 0;
                        while (column < columns and fields.next(&field)) : (column += 1) target[column] = field.cell;
                    }
                    if (p.ordinality) self.work.cells[at + columns] = .{ .integer = @as(i64, @intCast(index)) + 1 };
                    try self.push(&rows, at);
                }
                return self.finish(p, rows);
            }

            /// generate_subscripts(array, dim [, reverse]) in FROM.
            fn subscriptRows(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                var series = try self.subscriptSeries(&self.pool.nodes[p.function], ctx);
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                var index: i64 = 0;
                while (series.next()) |value| {
                    try self.session.checkpoint();
                    index += 1;
                    const at = try self.cells(p.width);
                    self.work.cells[at] = .{ .integer = value };
                    if (p.ordinality) self.work.cells[at + 1] = .{ .integer = index };
                    try self.push(&rows, at);
                }
                return self.finish(p, rows);
            }

            const SubscriptSeries = struct {
                current: i64 = 0,
                step: i64 = 1,
                remaining: usize = 0,

                fn next(self: *SubscriptSeries) ?i64 {
                    if (self.remaining == 0) return null;
                    self.remaining -= 1;
                    const value = self.current;
                    self.current += self.step;
                    return value;
                }
            };

            /// The subscripts of dimension `dim` (none for NULL inputs or a
            /// dimension the array does not have).
            fn subscriptSeries(self: *Query, call: *const ast.Node, ctx: *const E.Context) Error!SubscriptSeries {
                _ = self;
                const array_value = try E.eval(ctx, call.b);
                const dim_id = ctx.pool.nodes[call.b].next;
                const dim = try E.eval(ctx, dim_id);
                const reverse_id = ctx.pool.nodes[dim_id].next;
                const reverse: V.Cell = if (reverse_id == none) .{ .boolean = false } else try E.eval(ctx, reverse_id);
                if (array_value == .null_value or dim == .null_value or reverse == .null_value) return .{};
                const shape = V.Arrays.shape(array_value.array.slice());
                if (dim.integer < 1 or dim.integer > shape.ndim) return .{};
                const index: usize = @intCast(dim.integer - 1);
                const count: usize = shape.dims[index];
                if (count == 0) return .{};
                if (reverse.boolean) return .{ .current = shape.upper(index), .step = -1, .remaining = count };
                return .{ .current = shape.lbounds[index], .step = 1, .remaining = count };
            }

            /// The values of a set-returning built-in call (wave 4 text-json).
            fn setRows(ctx: *const E.Context, call: u16, sink: regex_eval.RegexEval(config, E).Sink) Error!void {
                const n = &ctx.pool.nodes[call];
                return switch (n.func) {
                    .regexp_matches, .regexp_split_to_table => regex_eval.RegexEval(config, E).rows(ctx, n, sink),
                    .jsonb_path_query => json_eval.JsonEval(config, E).pathRows(ctx, n, sink.context, sink.row),
                    .routine => routineSetRows(ctx, n, sink),
                    .srf_series => seriesSetRows(ctx, n, sink),
                    .srf_unnest => unnestSetRows(ctx, n, sink),
                    .srf_subscripts => subscriptSetRows(ctx, n, sink),
                    .srf_expandarray => expandArraySetRows(ctx, n, sink),
                    .json_set_call => json_sets.Rows(config, E).selectRows(ctx, n, sink),
                    else => error.UnsupportedStatement,
                };
            }

            /// generate_series in a select list (as in FROM: a NULL argument
            /// yields no value, a zero step is 22023, an integer series stops
            /// at its type's range, numeric NaN / infinity is 22023).
            fn seriesSetRows(ctx: *const E.Context, call: *const ast.Node, sink: regex_eval.RegexEval(config, E).Sink) Error!void {
                var args: [3]V.Cell = undefined;
                var count: usize = 0;
                var arg = call.b;
                while (arg != none) : (arg = ctx.pool.nodes[arg].next) {
                    if (count == 3) return error.UndefinedFunction;
                    args[count] = try E.eval(ctx, arg);
                    count += 1;
                }
                for (args[0..count]) |cell| if (cell == .null_value) return;
                const series: B.Series = @enumFromInt(call.integer);
                var one: numeric_module.Numeric = .{};
                one.setCoef(1);
                const step: V.Cell = if (count == 3) args[2] else if (series == .numeric) .{ .numeric = one } else .{ .integer = 1 };
                var direction: i8 = 0;
                switch (series) {
                    .integer => direction = if (step.integer > 0) 1 else if (step.integer < 0) -1 else 0,
                    .numeric => {
                        for ([_]*const V.Cell{ &args[0], &args[1], &step }) |cell| {
                            if (cell.numeric.special != .finite) return error.InvalidParameterValue;
                        }
                        direction = if (step.numeric.isZero()) 0 else if (step.numeric.negative) -1 else 1;
                    },
                    .timestamp => {
                        // "step size cannot be infinite" (22023, RB-32).
                        if (step == .interval and !temporal.finiteInterval(step.interval)) return error.InvalidParameterValue;
                        const zero: V.Cell = .{ .interval = .{} };
                        direction = V.compare(&step, &zero);
                    },
                    else => return error.UnsupportedStatement,
                }
                if (direction == 0) return error.InvalidParameterValue;
                var current = args[0];
                while (true) {
                    try ctx.session.checkpoint();
                    const order = V.compare(&current, &args[1]);
                    if ((direction > 0 and order > 0) or (direction < 0 and order < 0)) break;
                    if (!try sink.row(sink.context, &current)) return;
                    switch (series) {
                        .integer => {
                            const next = @addWithOverflow(current.integer, step.integer);
                            if (next[1] != 0) break;
                            if (call.ty == .int4 and (next[0] > 2147483647 or next[0] < -2147483648)) break;
                            current = .{ .integer = next[0] };
                        },
                        else => current = try Io.arithmetic(.add, &current, &step, call.ty, ctx.session),
                    }
                }
            }

            /// unnest(array | multirange) in a select list: its elements.
            fn unnestSetRows(ctx: *const E.Context, call: *const ast.Node, sink: regex_eval.RegexEval(config, E).Sink) Error!void {
                var value = try E.eval(ctx, call.b);
                if (value == .null_value) return;
                if (value == .multirange) value = try types_ext_eval.TypesExt(config, E).rangesArray(&value);
                var reader = V.Arrays.Reader.init(value.array.slice());
                var element: V.Cell = undefined;
                while (reader.next(&element)) {
                    try ctx.session.checkpoint();
                    if (!try sink.row(sink.context, &element)) return;
                }
            }

            /// information_schema._pg_expandarray(anyarray) in a select list:
            /// per element (every dimension, in storage order) the record
            /// (x, n), n counting from 1, as PostgreSQL 18's unnest WITH
            /// ORDINALITY body; a NULL array yields nothing (STRICT).
            fn expandArraySetRows(ctx: *const E.Context, call: *const ast.Node, sink: regex_eval.RegexEval(config, E).Sink) Error!void {
                const value = try E.eval(ctx, call.b);
                if (value == .null_value) return;
                if (value != .array) return error.TypeMismatch;
                const element_type = types.dataTypeOf(call.cast_type);
                var reader = V.Arrays.Reader.init(value.array.slice());
                var element: V.Cell = undefined;
                var ordinal: i64 = 0;
                while (reader.next(&element)) {
                    try ctx.session.checkpoint();
                    ordinal += 1;
                    var out: V.Text = .{};
                    var builder = try V.Records.Builder.begin(&out, types.record_oid);
                    try builder.append(element_type, -1, &element);
                    try builder.append(.integer, -1, &.{ .integer = ordinal });
                    const cell: V.Cell = .{ .record = out };
                    if (!try sink.row(sink.context, &cell)) return;
                }
            }

            /// generate_subscripts(array, dim [, reverse]) in a select list.
            fn subscriptSetRows(ctx: *const E.Context, call: *const ast.Node, sink: regex_eval.RegexEval(config, E).Sink) Error!void {
                var query: Query = undefined;
                var series = try query.subscriptSeries(call, ctx);
                while (series.next()) |value| {
                    try ctx.session.checkpoint();
                    const cell: V.Cell = .{ .integer = value };
                    if (!try sink.row(sink.context, &cell)) return;
                }
            }

            /// A user set-returning function in a select list (B11 wave 5):
            /// its rows from the routine hook, one value each.
            fn routineSetRows(ctx: *const E.Context, call: *const ast.Node, sink: regex_eval.RegexEval(config, E).Sink) Error!void {
                const hook = ctx.session.routines orelse return error.UnsupportedStatement;
                const rows = hook.rows orelse return error.UnsupportedStatement;
                var args: [config.routine_args]V.Cell = undefined;
                var count: usize = 0;
                var defaulted: u64 = 0;
                var item = call.b;
                while (item != none) : (item = ctx.pool.nodes[item].next) {
                    if (count == args.len or count == 64) return error.ColumnCapacity;
                    if (ctx.pool.nodes[item].kind == .default_value) {
                        defaulted |= @as(u64, 1) << @intCast(count);
                        args[count] = .null_value;
                    } else args[count] = try E.eval(ctx, item);
                    count += 1;
                }
                const Adapter = struct {
                    sink: regex_eval.RegexEval(config, E).Sink,
                    open: bool = true,
                    fn emit(ptr: *anyopaque, row_cells: *const anyopaque) Error!void {
                        const self: *@This() = @ptrCast(@alignCast(ptr));
                        if (!self.open) return;
                        const values: [*]const V.Cell = @ptrCast(@alignCast(row_cells));
                        self.open = try self.sink.row(self.sink.context, &values[0]);
                    }
                };
                var adapter: Adapter = .{ .sink = sink };
                try rows(hook.ptr, @intCast(call.integer), &args, count, defaulted, &adapter, &Adapter.emit);
            }

            /// A set-returning built-in in FROM: one row per value, ORDINALITY
            /// numbering them from 1; rows count against the workspace.
            fn setFunctionRows(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                const Emit = struct {
                    query: *Query,
                    list: *List,
                    plan: *const B.Plan,
                    fn row(raw: *anyopaque, cell: *const V.Cell) Error!bool {
                        const state: *@This() = @ptrCast(@alignCast(raw));
                        const at = try state.query.cells(state.plan.width);
                        state.query.work.cells[at] = cell.*;
                        if (state.plan.ordinality) state.query.work.cells[at + 1] = .{ .integer = @as(i64, state.list.count) + 1 };
                        try state.query.push(state.list, at);
                        return true;
                    }
                };
                var producer: Emit = .{ .query = self, .list = &rows, .plan = p };
                try setRows(ctx, p.function, .{ .context = &producer, .row = Emit.row });
                return self.finish(p, rows);
            }

            /// JSON set-returning functions in FROM (B11 wave 7, functions
            /// lane, json_sets.sig): each row's cells go to the workspace as
            /// they are produced; ORDINALITY numbers them from 1.
            fn jsonSetRows(self: *Query, p: *const B.Plan, ctx: *const E.Context) Error!List {
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                const Emit = struct {
                    query: *Query,
                    list: *List,
                    plan: *const B.Plan,
                    fn row(raw: *anyopaque, values: []const V.Cell) Error!bool {
                        const state: *@This() = @ptrCast(@alignCast(raw));
                        const at = try state.query.cells(state.plan.width);
                        for (values, 0..) |cell, index| state.query.work.cells[at + index] = cell;
                        if (state.plan.ordinality) state.query.work.cells[at + values.len] = .{ .integer = @as(i64, state.list.count) + 1 };
                        try state.query.push(state.list, at);
                        return true;
                    }
                };
                var producer: Emit = .{ .query = self, .list = &rows, .plan = p };
                const columns = p.count - @intFromBool(p.ordinality);
                try json_sets.Rows(config, E).produce(ctx, &self.pool.nodes[p.function], .{ .tys = p.tys[0..columns], .typmods = p.typmods[0..columns], .names = p.names[0..columns] }, .{ .context = &producer, .row = Emit.row });
                return self.finish(p, rows);
            }

            /// JSON_TABLE rows (B11 json-agg lane, json_eval.sig): each row's
            /// cells go to the workspace as they are produced.
            fn jsonTableRows(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                const Emit = struct {
                    query: *Query,
                    list: *List,
                    width: usize,
                    fn row(raw: *anyopaque, values: []const V.Cell) Error!void {
                        const state: *@This() = @ptrCast(@alignCast(raw));
                        const at = try state.query.cells(state.width);
                        for (values, 0..) |cell, index| state.query.work.cells[at + index] = cell;
                        try state.query.push(state.list, at);
                    }
                };
                var rows: Emit = .{ .query = self, .list = &out, .width = p.width };
                try json_eval.JsonEval(config, E).jsonTable(&ctx, p.function, p.names[0..p.count], p.tys[0..p.count], p.typmods[0..p.count], .{ .context = &rows, .row = Emit.row });
                return self.finish(p, out);
            }

            /// XMLTABLE rows (B11 wave 5 xml lane, xml_eval.sig): each row's
            /// cells go to the workspace as they are produced.
            fn xmlTableRows(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                const Emit = struct {
                    query: *Query,
                    list: *List,
                    width: usize,
                    fn row(raw: *anyopaque, values: []const V.Cell) Error!void {
                        const state: *@This() = @ptrCast(@alignCast(raw));
                        const at = try state.query.cells(state.width);
                        for (values, 0..) |cell, index| state.query.work.cells[at + index] = cell;
                        try state.query.push(state.list, at);
                    }
                };
                var rows: Emit = .{ .query = self, .list = &out, .width = p.width };
                try xml_eval.XmlEval(config, E).xmlTable(&ctx, p.function, p.tys[0..p.count], p.typmods[0..p.count], .{ .context = &rows, .row = Emit.row });
                return self.finish(p, out);
            }

            /// Evaluates non-constant LIMIT / OFFSET expressions once for this
            /// execution of the plan, OFFSET first as PostgreSQL ExecLimit
            /// does, and stores them in the plan's statement-scoped count
            /// fields (plan storage is the statement's mutable workspace).
            fn resolveCounts(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!void {
                const plan: *B.Plan = @constCast(p);
                var ctx = self.context(outer);
                if (p.offset_expr != none) {
                    const cell = try E.eval(&ctx, p.offset_expr);
                    if (cell == .null_value) {
                        plan.offset = 0;
                    } else {
                        if (cell.integer < 0) return error.InvalidRowCountInResultOffset;
                        plan.offset = @intCast(cell.integer);
                    }
                }
                if (p.limit_expr != none) {
                    const cell = try E.eval(&ctx, p.limit_expr);
                    if (cell == .null_value) {
                        if (p.with_ties) return error.InvalidRowCountInLimit;
                        plan.limit = 0xffffffffffffffff;
                    } else {
                        if (cell.integer < 0) return error.InvalidRowCountInLimit;
                        if (p.with_ties) plan.ties_limit = @intCast(cell.integer) else plan.limit = @intCast(cell.integer);
                    }
                }
            }

            /// A VALUES block: each row's items in order, then ORDER BY /
            /// OFFSET / LIMIT (B11).
            fn valuesRows(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                var values_row = p.values;
                while (values_row != none) : (values_row = self.pool.nodes[values_row].next) {
                    const at = try self.cells(p.width);
                    var item = self.pool.nodes[values_row].b;
                    var column: usize = 0;
                    while (item != none) : (item = self.pool.nodes[item].next) {
                        if (column == p.width) return error.UnsupportedStatement;
                        self.work.cells[at + column] = if (p.required[column]) try E.eval(&ctx, item) else .null_value;
                        column += 1;
                    }
                    try self.push(&out, at);
                }
                return self.finish(p, out);
            }

            // ---- FROM items and joins ----------------------------------

            fn sourceRows(self: *Query, source: *const B.Source, outer: ?*const E.Context, synchronize_scan: bool, source_index: usize, predicate: u16) Error!List {
                return self.sourceRowsBody(source, outer, synchronize_scan, source_index, predicate) catch |err| self.heldBy(.rows, err);
            }

            fn sourceRowsBody(self: *Query, source: *const B.Source, outer: ?*const E.Context, synchronize_scan: bool, source_index: usize, predicate: u16) Error!List {
                if (source.sample_method != 0) return self.sampledRows(source, outer);
                if (source.table) |index| {
                    const table = &self.tables[index];
                    if (source.key != none) {
                        // WHERE fixes the primary key (binder sourceKey):
                        // the item is that one row, or no row.
                        var list: List = .{ .start = @intCast(self.work.ref_low) };
                        var ctx = self.context(outer);
                        const key = try E.eval(&ctx, source.key);
                        self.work.read_stats.key_probes += 1;
                        if (key != .null_value) if (S.lookupKeyAt(table, &key, self.snap)) |slot| if (S.visibleAt(table, slot, self.snap)) |version| {
                            try self.push(&list, version);
                        };
                        return list;
                    }
                    if (indexedSource(table, source)) if (try self.indexRows(source, table, outer)) |list| return list;
                    var list: List = .{ .start = @intCast(self.work.ref_low) };
                    var scan = S.PhysicalScan.init(table, synchronize_scan and self.session.synchronize_seqscans);
                    while (scan.next(table, table.row_high)) |range| {
                        for (range.start..range.end) |slot| {
                            try self.session.checkpoint();
                            const version = S.visibleAt(table, slot, self.snap) orelse continue;
                            try self.push(&list, version);
                        }
                    }
                    return list;
                }
                if (source.cte != B.no_cte) return self.materializeCte(source.cte, outer);
                if (source.view) |view| {
                    const hook = self.work.views orelse return error.UnsupportedStatement;
                    var sink: RowSink = .{ .query = self, .list = .{ .start = @intCast(self.work.ref_low) }, .width = catalog.viewColumns(view).len, .source_index = source_index };
                    var filter: RowSink.CatalogFilter = undefined;
                    if (predicate != none) {
                        filter = .{ .context = self.context(outer), .predicate = predicate };
                        sink.filter = &filter;
                    }
                    if (source.sequence) |slot| {
                        const scan = hook.sequence_rows orelse return error.UnsupportedStatement;
                        try scan(hook.ptr, slot, &sink);
                    } else try hook.rows(hook.ptr, view, &sink);
                    return sink.list;
                }
                return self.blockRows(source.plan, outer);
            }

            /// The rows of a FROM item's block for the enclosing row in
            /// `outer`: a decorrelated LATERAL block answers by key.
            fn blockRows(self: *Query, plan_id: u16, outer: ?*const E.Context) Error!List {
                if (self.plans.items[plan_id].decor.count != 0) return self.decorRows(plan_id, outer orelse return error.InternalError);
                return self.run(plan_id, outer);
            }

            fn indexedSource(table: *const S.Table, source: *const B.Source) bool {
                if (source.index.primary_list != none) return table.primary_column != null;
                const which = source.index.which;
                return which != B.no_index and S.hasIndexHash(table, which) and table.indexes[which].hash == source.index.hash;
            }

            /// A FROM item read through its index path (B11 wave 5): the
            /// visible versions of the walked span(s), in heap order, as a
            /// scan lists them; the plan's WHERE then filters them as it
            /// filters a scan. Null when a bound cannot be evaluated.
            fn indexRows(self: *Query, source: *const B.Source, table: *const S.Table, outer: ?*const E.Context) Error!?List {
                const path = &source.index;
                var ctx = self.context(outer);
                ctx.row = null;
                if (path.primary_list != none) {
                    self.work.read_stats.index_scans += 1;
                    const list: List = .{ .start = @intCast(self.work.ref_low) };
                    const count = (try primaryListCandidates(&ctx, table, path.primary_list, self.snap, self.work.refs[self.work.ref_low..self.work.ref_high], self.session)) orelse return null;
                    self.work.ref_low += count;
                    return .{ .start = list.start, .count = @intCast(count) };
                }
                const which: usize = path.which;
                var span: S.Span = .{};
                const empty = evalSpan(&ctx, path, &span) catch |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit => return err,
                    else => return null,
                };
                var values: [B.index_list_capacity]V.Cell = undefined;
                var value_count: usize = 0;
                var long_list = false;
                if (!empty and path.list != none) {
                    value_count = listValues(&ctx, path.list, table.indexes[which].options[path.eq_count], &values) catch |err| switch (err) {
                        error.QueryCanceled, error.QueryWorkLimit => return err,
                        error.WorkspaceCapacity => blk: {
                            long_list = true;
                            break :blk 0;
                        },
                        else => return null,
                    };
                }
                self.work.read_stats.index_scans += 1;
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                if (empty) return list;
                if (path.hash) {
                    var key_row: [config.columns]V.Cell = @splat(.null_value);
                    key_row[table.indexes[which].keys[0]] = span.cells[0];
                    var scan = S.hashScan(table, which, &key_row);
                    while (S.hashNext(table, which, &key_row, &scan)) |version| try self.pushVisible(table, version, &list);
                } else if (long_list) {
                    // More distinct values than listValues sorts (LIM-29):
                    // each value in list order, then heap order without the
                    // duplicates equal values find.
                    span.eq = path.eq_count + 1;
                    var item = self.pool.nodes[path.list].b;
                    while (item != none) : (item = self.pool.nodes[item].next) {
                        const value = E.eval(&ctx, item) catch |err| switch (err) {
                            error.QueryCanceled, error.QueryWorkLimit => return err,
                            else => return null,
                        };
                        if (value == .null_value) continue;
                        span.cells[path.eq_count] = value;
                        var scan = S.indexScan(table, which, &span, false);
                        // Repeated values can overflow before the dedupe:
                        // the scan then decides, as without the index.
                        while (S.scanNext(table, which, &scan)) |version| self.pushVisible(table, version, &list) catch |err| switch (err) {
                            error.WorkspaceCapacity => return null,
                            else => return err,
                        };
                    }
                    heapOrder(table, self.work.refs[list.start..][0..list.count]);
                    list.count = @intCast(dedupeSorted(self.work.refs[list.start..][0..list.count]));
                    self.work.ref_low = list.start + list.count;
                    return list;
                } else if (path.list != none) {
                    span.eq = path.eq_count + 1;
                    for (values[0..value_count]) |*value| {
                        span.cells[path.eq_count] = value.*;
                        var scan = S.indexScan(table, which, &span, false);
                        while (S.scanNext(table, which, &scan)) |version| try self.pushVisible(table, version, &list);
                    }
                } else {
                    var scan = S.indexScan(table, which, &span, false);
                    while (S.scanNext(table, which, &scan)) |version| try self.pushVisible(table, version, &list);
                }
                heapOrder(table, self.work.refs[list.start..][0..list.count]);
                return list;
            }

            fn pushVisible(self: *Query, table: *const S.Table, version: u32, list: *List) Error!void {
                try self.session.checkpoint();
                self.work.read_stats.index_entries += 1;
                if (S.visibleAt(table, table.versions[version].rowSlot(), self.snap) != version) return;
                try self.push(list, version);
            }

            /// TABLESAMPLE BERNOULLI / SYSTEM over the snapshot-visible rows
            /// (tablesample.sig). Arguments are evaluated once per scan: NULL
            /// or out-of-range percentages are 2202H, a NULL seed 2202G.
            /// Without REPEATABLE the seed comes from the statement snapshot.
            fn sampledRows(self: *Query, source: *const B.Source, outer: ?*const E.Context) Error!List {
                const index = source.table orelse return error.UnsupportedStatement;
                var ctx = self.context(outer);
                const percent_cell = try E.eval(&ctx, source.sample_percent);
                if (percent_cell != .float4) return error.InvalidTablesampleArgument;
                const percent = percent_cell.float4;
                if (!(percent >= 0 and percent <= 100)) return error.InvalidTablesampleArgument;
                var seed: u32 = undefined;
                if (source.sample_seed != none) {
                    const seed_cell = try E.eval(&ctx, source.sample_seed);
                    if (seed_cell != .float8) return error.InvalidTablesampleRepeat;
                    seed = tablesample.hashFloat8(seed_cell.float8);
                } else {
                    seed = tablesample.hash3(@truncate(self.snap.csn), @truncate(self.snap.csn >> 32), @truncate(@as(u64, self.snap.cid) ^ @as(u64, self.snap.slot)));
                }
                const threshold = tablesample.cutoff(percent);
                const table = &self.tables[index];
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                for (0..table.row_high) |slot| {
                    try self.session.checkpoint();
                    if (!tablesample.keep(source.sample_method, slot, seed, threshold)) continue;
                    const version = S.visibleAt(table, slot, self.snap) orelse continue;
                    try self.push(&list, version);
                }
                return list;
            }

            fn rowOf(self: *const Query, source: *const B.Source, handle: u32, scratch: *S.VersionRowScratch) [*]const V.Cell {
                if (source.table) |index| return S.borrowVersionRow(&self.tables[index], handle, scratch);
                return self.row(handle);
            }

            fn setTuple(self: *const Query, p: *const B.Plan, ctx: *E.Context, rows: *TupleRows, tuples: Tuples, index: usize) void {
                const base = tuples.start + index * tuples.width;
                for (0..tuples.width) |position| {
                    const handle = self.work.refs[base + position];
                    ctx.tuple[position] = if (handle == absent) null else self.rowOf(&p.sources[position], handle, &rows[position]);
                }
            }

            fn emit(self: *Query, out: *Tuples, previous: Tuples, index: ?usize, handle: u32) Error!void {
                try self.session.checkpoint();
                const at = try self.refs(out.width);
                if (out.count == 0) out.start = at;
                if (out.start + out.count * out.width != at) return error.InternalError;
                for (0..previous.width) |position| {
                    self.work.refs[at + position] = if (index) |i| self.work.refs[previous.start + i * previous.width + position] else absent;
                }
                self.work.refs[at + previous.width] = handle;
                out.count += 1;
            }

            /// Only pure, non-throwing comparisons may move across inner joins.
            /// Outer joins and volatile/computed/subquery predicates retain the
            /// original path. An OR moves only when all its inputs are present.
            fn earlyAvailable(self: *const Query, id: u16, stage: usize) bool {
                return self.availableAtStage(id, stage, false);
            }

            fn availableAtStage(self: *const Query, id: u16, stage: usize, comptime require_infallible: bool) bool {
                return self.availableWithin(id, 0, stage, require_infallible);
            }

            fn earlyKeep(self: *const Query, ctx: *E.Context, id: u16, stage: usize, comptime require_infallible: bool) Error!bool {
                return self.earlyKeepWithin(ctx, id, 0, stage, require_infallible);
            }

            fn availableWithin(self: *const Query, id: u16, first: usize, stage: usize, comptime require_infallible: bool) bool {
                if (id == none) return true;
                const n = self.pool.nodes[id];
                return switch (n.kind) {
                    .row_compare => blk: {
                        if (n.a != none) break :blk self.availableWithin(n.a, first, stage, require_infallible);
                        var item = n.b;
                        while (item != none) : (item = self.pool.nodes[item].next) {
                            const pair = self.pool.nodes[item];
                            if (!self.availableWithin(pair.a, first, stage, require_infallible) or !self.availableWithin(pair.b, first, stage, require_infallible)) break :blk false;
                        }
                        break :blk true;
                    },
                    .row_constructor, .row_in => blk: {
                        if (require_infallible and n.kind == .row_constructor) break :blk false;
                        var item = n.b;
                        while (item != none) : (item = self.pool.nodes[item].next) if (!self.availableWithin(item, first, stage, require_infallible)) break :blk false;
                        break :blk true;
                    },
                    .column, .catalog_tableoid => n.level == 0 and n.relation >= first and n.relation <= stage,
                    .param => require_infallible and self.session.params != null and n.integer >= 1 and n.integer <= config.statement_parameters,
                    .null_literal, .bool_literal, .int_literal => true,
                    .text_literal => !require_infallible or n.ty == .unknown or n.ty == .text or n.ty == .name or (n.ty == .date and n.date_bound),
                    .cast => blk: {
                        if (!require_infallible or n.ty != .oid or n.typmod >= 0) break :blk false;
                        const operand = self.pool.nodes[n.a];
                        break :blk operand.kind == .int_literal and operand.integer >= 0 and operand.integer <= 0xffffffff;
                    },
                    .decimal_literal => !require_infallible,
                    .binary => switch (n.op) {
                        .eq, .ne, .lt, .le, .gt, .ge => self.availableWithin(n.a, first, stage, require_infallible) and self.availableWithin(n.b, first, stage, require_infallible),
                        else => false,
                    },
                    .and_op, .or_op => self.availableWithin(n.a, first, stage, require_infallible) and self.availableWithin(n.b, first, stage, require_infallible),
                    .not_op, .test_op => self.availableWithin(n.a, first, stage, require_infallible),
                    // [NOT] IN (list): equality over available operands.
                    .in_list => blk: {
                        if (!self.availableWithin(n.a, first, stage, require_infallible)) break :blk false;
                        var item = n.b;
                        while (item != none) : (item = self.pool.nodes[item].next) if (!self.availableWithin(item, first, stage, require_infallible)) break :blk false;
                        break :blk true;
                    },
                    // [NOT] [I]LIKE with a literal pattern and the default
                    // escape cannot fail unless the pattern ends in a lone
                    // escape character (22025).
                    .like => blk: {
                        if (n.op == .regex_match or n.c != none) break :blk false;
                        if (!self.availableWithin(n.a, first, stage, require_infallible)) break :blk false;
                        const pattern = self.pool.nodes[n.b];
                        if (pattern.kind != .text_literal or pattern.text.len > 256) break :blk false;
                        var decoded: [256]u8 = undefined;
                        @import("lexer.sig").decodeQuoted(self.source, pattern.text, &decoded);
                        var trailing: usize = 0;
                        while (trailing < pattern.text.len and decoded[pattern.text.len - 1 - trailing] == '\\') trailing += 1;
                        break :blk trailing % 2 == 0;
                    },
                    else => false,
                };
            }

            fn earlyKeepWithin(self: *const Query, ctx: *E.Context, id: u16, first: usize, stage: usize, comptime require_infallible: bool) Error!bool {
                if (id == none) return true;
                const n = self.pool.nodes[id];
                if (n.kind == .and_op) return try self.earlyKeepWithin(ctx, n.a, first, stage, require_infallible) and try self.earlyKeepWithin(ctx, n.b, first, stage, require_infallible);
                return !self.availableWithin(id, first, stage, require_infallible) or (try E.truth(ctx, id)) == true;
            }

            fn joinKeep(self: *Query, ctx: *E.Context, id: u16, stage: usize, last: bool, early: bool) Error!bool {
                if (last) {
                    // A block run for one class of its keys keeps the
                    // complete rows of that class only.
                    if (self.gate) |*gate| if (gate.plan == self.joining and !try self.gatePass(gate, ctx)) return false;
                    if (!try keep(ctx, id, null)) return false;
                    // A grouped block's complete row goes into its group
                    // here and is not kept as a tuple (sinkGroup).
                    if (self.sink) |sink| if (sink.plan == self.joining) {
                        try self.groupAdd(sink.plan, ctx, sink.groups);
                        return false;
                    };
                    return true;
                }
                return !early or try self.earlyKeep(ctx, id, stage, false);
            }

            /// Single-source catalog predicates can be applied before an
            /// inner join retains a row. The full WHERE still runs afterward.
            fn catalogJoinPredicate(self: *const Query, p: *const B.Plan) u16 {
                var has_catalog = false;
                for (p.sources[0..p.source_count]) |source| has_catalog = has_catalog or source.view != null;
                if (!has_catalog or p.where == none) return none;
                // A lone catalog source keeps the rows its available,
                // infallible conjuncts accept (earlyKeepWithin keeps rows the
                // others would judge), so wide catalog views such as
                // information_schema.columns need not hold every row.
                if (p.source_count == 1) return p.where;
                if (!self.availableAtStage(p.where, p.source_count - 1, true)) return none;
                for (p.sources[1..p.source_count], 1..) |source, stage| {
                    if (source.join == .left or source.join == .right or source.join == .full or
                        !self.availableAtStage(source.on, stage, true)) return none;
                }
                return p.where;
            }

            /// Left-deep joins prune eligible WHERE conjuncts at their first
            /// complete tuple, before allocating the next intermediate stage.
            fn join(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!Tuples {
                return self.joinFrom(p, outer, null);
            }

            /// The join, continued after `start` when it holds the tuples
            /// of the first two items already (reverseStart).
            fn joinFrom(self: *Query, p: *const B.Plan, outer: ?*const E.Context, start: ?Tuples) Error!Tuples {
                return self.joinFromBody(p, outer, start) catch |err| self.heldBy(.join, err);
            }

            fn joinFromBody(self: *Query, p: *const B.Plan, outer: ?*const E.Context, start: ?Tuples) Error!Tuples {
                if (p.general_join) return self.joinGeneral(p, outer);
                const enclosing = self.joining;
                self.joining = p;
                defer self.joining = enclosing;
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                if (p.source_count == 0) {
                    const kept = try keep(&ctx, p.where, null);
                    return .{ .start = @intCast(self.work.ref_low), .count = @intFromBool(kept), .width = 0 };
                }
                var current: Tuples = start orelse .{ .start = @intCast(self.work.ref_low), .count = 1, .width = 0 };
                var early = self.earlyAvailable(p.where, p.source_count - 1) and self.prefixJoinsSafe(p);
                for (p.sources[0..p.source_count]) |source| if (source.join == .left or source.join == .right or source.join == .full) { early = false; break; };
                const catalog_predicate = self.catalogJoinPredicate(p);
                for (p.sources[0..p.source_count], 0..) |*source, stage| {
                    if (start != null and stage < 2) continue;
                    const last = stage + 1 == p.source_count;
                    // An ordered index probe (B11 wave 5) needs the index's
                    // tree; without it the inner table is scanned.
                    const index_probing = source.probe == none and source.index_probe != none and stage != 0 and
                        S.hasIndexTree(&self.tables[source.table.?], source.probe_index);
                    const probing = (source.probe != none and stage != 0) or index_probing;
                    const memo = if (stage == 0 and !probing) try self.memoRows(p, outer) else null;
                    const rows: List = if (probing) .{} else if (memo) |list| list else try self.sourceRows(source, outer, synchronizedProjection(p), stage, catalog_predicate);
                    const outer_join = source.join == .left or source.join == .full;
                    const tracks = source.join == .right or source.join == .full;
                    var matched: u32 = 0;
                    if (tracks) {
                        matched = try self.refs(rows.count);
                        @memset(self.work.refs[matched..][0..rows.count], 0);
                    }
                    // Equi-joins without a usable index hash (or sort) the
                    // inner rows once (PERF-01).
                    if (!probing and stage != 0 and current.count >= 2 and @as(u64, current.count) * rows.count >= JH.min_pairs) hashed: {
                        const keys = self.hashJoinKeys(p, source, stage) orelse break :hashed;
                        const before_build = self.mark();
                        const visit: JoinVisit = .{ .p = p, .source = source, .rows = rows, .stage = stage, .last = last, .early = early, .tracks = tracks, .matched = matched, .current = current, .index = 0 };
                        if (try self.joinBuild(source, &ctx, &tuple_rows, stage, rows, keys)) |built| {
                            const build = built;
                            if (self.hashStage(&build, visit, &ctx, &tuple_rows)) |joined| {
                                current = joined;
                                continue;
                            } else |err| {
                                // The build's references can leave too
                                // little room for the stage's output:
                                // release them and join again, when nothing
                                // in the statement can observe a rerun.
                                if (err != error.WorkspaceCapacity or !self.repeatable()) return err;
                                // Rows the stage handed to a sink are in
                                // their groups: the sink's caller starts
                                // over, not this stage.
                                if (last) if (self.sink) |sink| if (sink.plan == p) return err;
                                self.release(before_build);
                                if (tracks) @memset(self.work.refs[matched..][0..rows.count], 0);
                            }
                        }
                        // The inner rows fit neither hashed nor sorted, or
                        // not beside the output: the stage runs in passes
                        // over a part of them at a time (planner lane),
                        // unless a second evaluation could be observed.
                        if (self.repeatable()) {
                            // The passes count and then place the stage's
                            // rows: a sink receives them afterwards.
                            const held = self.sink;
                            self.sink = null;
                            defer self.sink = held;
                            current = try self.partitionedStage(keys, visit, &ctx, &tuple_rows);
                            continue;
                        }
                    }
                    var next: Tuples = .{ .start = @intCast(self.work.ref_low), .count = 0, .width = @intCast(stage + 1) };
                    for (0..current.count) |index| {
                        self.setTuple(p, &ctx, &tuple_rows, current, index);
                        var any = false;
                        if (probing) {
                            ctx.row = null;
                            const key = try E.eval(&ctx, if (index_probing) source.index_probe else source.probe);
                            if (key != .null_value and index_probing) {
                                // Equal keys of an ordered index, in heap
                                // order (the tree's tie order), as a scan
                                // of the inner table meets them.
                                const table = &self.tables[source.table.?];
                                self.work.stream_stats.index_probes += 1;
                                var span: S.Span = .{ .eq = 1 };
                                span.cells[0] = key;
                                var scan = S.indexScan(table, source.probe_index, &span, false);
                                while (S.scanNext(table, source.probe_index, &scan)) |version| {
                                    try self.session.checkpoint();
                                    if (S.visibleAt(table, table.versions[version].rowSlot(), self.snap) != version) continue;
                                    ctx.tuple[stage] = S.borrowVersionRow(table, version, &tuple_rows[stage]);
                                    if (source.on != none and (try E.truth(&ctx, source.on)) != true) continue;
                                    any = true;
                                    if (try self.joinKeep(&ctx, p.where, stage, last, early)) try self.emit(&next, current, index, version);
                                }
                            } else if (key != .null_value) {
                                const table = &self.tables[source.table.?];
                                if (S.lookupKeyAt(table, &key, self.snap)) |slot| if (S.visibleAt(table, slot, self.snap)) |version| {
                                    ctx.tuple[stage] = S.borrowVersionRow(table, version, &tuple_rows[stage]);
                                    if (source.on == none or (try E.truth(&ctx, source.on)) == true) {
                                        any = true;
                                        if (try self.joinKeep(&ctx, p.where, stage, last, early)) try self.emit(&next, current, index, version);
                                    }
                                };
                            }
                        } else for (self.handles(rows), 0..) |handle, position| {
                            try self.session.checkpoint();
                            ctx.tuple[stage] = self.rowOf(source, handle, &tuple_rows[stage]);
                            if (stage != 0 and source.on != none and (try E.truth(&ctx, source.on)) != true) continue;
                            any = true;
                            if (tracks) self.work.refs[matched + position] = 1;
                            if (try self.joinKeep(&ctx, p.where, stage, last, early)) try self.emit(&next, current, index, handle);
                        }
                        if (!any and outer_join) {
                            ctx.tuple[stage] = null;
                            if (try self.joinKeep(&ctx, p.where, stage, last, early)) try self.emit(&next, current, index, absent);
                        }
                    }
                    if (tracks) {
                        for (self.handles(rows), 0..) |handle, position| {
                            if (self.work.refs[matched + position] != 0) continue;
                            for (0..stage) |slot| ctx.tuple[slot] = null;
                            ctx.tuple[stage] = self.rowOf(source, handle, &tuple_rows[stage]);
                            if (try self.joinKeep(&ctx, p.where, stage, last, early)) try self.emit(&next, current, null, handle);
                        }
                    }
                    current = next;
                }
                return current;
            }

            // ---- an equi-join in passes (planner lane) --------------------

            /// The class of a key hash among `parts`: from bits the hash
            /// table's buckets do not use.
            fn partOf(code: u64, parts: usize) usize {
                return @intCast((((code ^ (code >> 29)) *% 0x9e3779b97f4a7c15) >> 40) % parts);
            }

            fn workspaceShort(self: *Query, comptime what: []const u8) Error {
                self.work.fit = what;
                return self.work.short(.work_fit);
            }

            /// A stage that ends in a workspace refusal says what it was
            /// holding, for the statement's message; the innermost stage's
            /// answer stands (the place that refuses clears it, Work.short).
            fn heldBy(self: *Query, what: types.Held, err: Error) Error {
                if (err == error.WorkspaceCapacity and self.work.holding == .none) self.work.holding = what;
                return err;
            }

            /// An equi-join stage whose inner rows fit the workspace
            /// neither hashed nor sorted by key, or not beside the stage's
            /// output. It ran as a nested loop: every pair of rows, the
            /// product of its inputs. Here it runs in passes. The inner
            /// rows are split into `parts` classes by key hash; a pass
            /// hashes one class, as many rows as fit, and probes it with
            /// the outer tuples whose key falls in the same class. Equal
            /// keys share a class, so every pair the join has is met in
            /// exactly one pass: the work is parts x (outer + inner) and
            /// the memory one class.
            ///
            /// The stage's output keeps the nested loop's order: outer
            /// tuples in their order, each with its matches in the inner
            /// rows' scan order (later stages, an ORDER BY's ties and a
            /// LIMIT see that order). All the matches of an outer tuple
            /// come from one pass, so a first round counts them per outer
            /// tuple, the counts become positions, and a second round
            /// writes each outer tuple's rows where they belong. ON and
            /// the WHERE conjuncts are evaluated once per round, which the
            /// caller has checked nothing can observe.
            ///
            /// Only what cannot be held at all fails, with 54000 naming
            /// the workspace: the output itself, or the inner rows of one
            /// key (a class is halved until it fits, down to one key).
            noinline fn partitionedStage(self: *Query, keys: JH.Keys, base: JoinVisit, ctx: *E.Context, tuple_rows: *TupleRows) Error!Tuples {
                const m: usize = base.current.count;
                const n: usize = base.rows.count;
                const width: u32 = @intCast(base.stage + 1);
                const counts = self.refs(m) catch |err| return if (err == error.WorkspaceCapacity) self.workspaceShort("a join's row counts") else err;
                var parts: usize = 2;
                self.work.stream_stats.partition_joins += 1;
                // Round one: how many rows each outer tuple yields.
                const first = self.mark();
                while (true) {
                    if (self.partitionRound(keys, base, ctx, tuple_rows, counts, null, parts)) |_| break else |err| {
                        if (err != error.WorkspaceCapacity) return err;
                        if (parts > 2 * n) return self.workspaceShort("a join's inner rows of one key");
                        parts *= 2;
                        self.release(first);
                    }
                }
                self.release(first);
                var total: usize = 0;
                for (self.work.refs[counts..][0..m]) |*count| {
                    const rows = count.*;
                    count.* = @intCast(total);
                    total += rows;
                }
                // Round two: each outer tuple's rows at their position.
                const at = self.refs(total * width) catch |err| return if (err == error.WorkspaceCapacity) self.workspaceShort("a join's result") else err;
                const second = self.mark();
                while (true) {
                    if (self.partitionRound(keys, base, ctx, tuple_rows, counts, at, parts)) |_| break else |err| {
                        if (err != error.WorkspaceCapacity) return err;
                        if (parts > 2 * n) return self.workspaceShort("a join's result and the inner rows of one key");
                        parts *= 2;
                        self.release(second);
                    }
                }
                self.release(second);
                var out: Tuples = .{ .start = at, .count = @intCast(total), .width = width };
                // RIGHT and FULL joins: the inner rows no pass matched.
                if (base.tracks) for (self.handles(base.rows), 0..) |handle, position| {
                    if (self.work.refs[base.matched + position] != 0) continue;
                    for (0..base.stage) |slot| ctx.tuple[slot] = null;
                    ctx.tuple[base.stage] = self.rowOf(base.source, handle, &tuple_rows[base.stage]);
                    if (try self.joinKeep(ctx, base.p.where, base.stage, base.last, base.early)) try self.emit(&out, base.current, null, handle);
                };
                return out;
            }

            /// One round of passes: for every class, its inner rows hashed
            /// and probed by the outer tuples of the class. `place` null:
            /// the rows of outer tuple i are counted into counts[i];
            /// otherwise they are written at place + counts[i] tuples.
            noinline fn partitionRound(self: *Query, keys: JH.Keys, base: JoinVisit, ctx: *E.Context, tuple_rows: *TupleRows, counts: u32, place: ?u32, parts: usize) Error!void {
                const p = base.p;
                const stage = base.stage;
                const width: usize = stage + 1;
                const outer_join = base.source.join == .left or base.source.join == .full;
                const top = self.mark();
                for (0..parts) |class| {
                    self.release(top);
                    self.work.stream_stats.partition_passes += 1;
                    // The class's inner rows, in scan order; for RIGHT and
                    // FULL joins also where each stands among all of them.
                    var part: List = .{ .start = @intCast(self.work.ref_low) };
                    for (self.handles(base.rows)) |handle| {
                        try self.session.checkpoint();
                        ctx.tuple[stage] = self.rowOf(base.source, handle, &tuple_rows[stage]);
                        const code = (try keyCode(ctx, keys.build[0..keys.count])) orelse continue;
                        if (partOf(code, parts) == class) try self.push(&part, handle);
                    }
                    const count: usize = part.count;
                    var visit = base;
                    visit.rows = part;
                    var positions: u32 = 0;
                    if (base.tracks) {
                        positions = try self.refs(count);
                        visit.matched = try self.refs(count);
                        @memset(self.work.refs[visit.matched..][0..count], 0);
                        var found: usize = 0;
                        for (self.handles(base.rows), 0..) |handle, position| {
                            ctx.tuple[stage] = self.rowOf(base.source, handle, &tuple_rows[stage]);
                            const code = (try keyCode(ctx, keys.build[0..keys.count])) orelse continue;
                            if (partOf(code, parts) != class) continue;
                            self.work.refs[positions + found] = @intCast(position);
                            found += 1;
                        }
                    }
                    const table_at = try self.refs(JH.Table.refsNeeded(count));
                    const build: JoinBuild = .{ .keys = keys, .table = JH.Table.init(self.work.refs[0..], table_at, count), .count = part.count };
                    var position = count;
                    while (position != 0) {
                        position -= 1;
                        ctx.tuple[stage] = self.rowOf(base.source, self.work.refs[part.start + position], &tuple_rows[stage]);
                        if (try keyCode(ctx, keys.build[0..keys.count])) |code| {
                            build.table.insert(self.work.refs[0..], @intCast(position), code);
                        } else build.table.skip(self.work.refs[0..], @intCast(position));
                    }
                    const scratch = self.mark();
                    for (0..base.current.count) |index| {
                        try self.session.checkpoint();
                        self.setTuple(p, ctx, tuple_rows, base.current, index);
                        // An outer tuple without a key matches nothing; it
                        // is handled with the first class.
                        const code = try keyCode(ctx, keys.probe[0..keys.count]);
                        if ((if (code) |hash| partOf(hash, parts) else 0) != class) continue;
                        visit.index = index;
                        var next: Tuples = .{ .start = @intCast(self.work.ref_low), .count = 0, .width = @intCast(width) };
                        const any = try self.joinCandidates(&build, &visit, ctx, tuple_rows, &next);
                        if (!any and outer_join) {
                            ctx.tuple[stage] = null;
                            if (try self.joinKeep(ctx, p.where, stage, base.last, base.early)) try self.emit(&next, base.current, index, absent);
                        }
                        if (place) |at| {
                            const to = at + self.work.refs[counts + index] * width;
                            @memcpy(self.work.refs[to..][0 .. next.count * width], self.work.refs[next.start..][0 .. next.count * width]);
                        } else self.work.refs[counts + index] = next.count;
                        self.release(scratch);
                    }
                    if (base.tracks) for (0..count) |local| {
                        if (self.work.refs[visit.matched + local] != 0) self.work.refs[base.matched + self.work.refs[positions + local]] = 1;
                    };
                }
                self.release(top);
            }

            // ---- the driving side of the first join (planner lane) -------

            /// Rows of the larger table that one row of the smaller one
            /// must stand for before the first join is driven from the
            /// smaller: a probe through the primary key and the general
            /// operators after it cost about that many scanned rows.
            const reverse_ratio: u64 = 64;

            /// A join of the first two items that the binder found
            /// reversible (Source.reverse) may be driven from the second
            /// item when that table has at most an eighth of the first
            /// table's row slots. Not when the first item has a cheaper
            /// path of its own (a key, an index), nor for a block that runs
            /// per outer row (its memo serves it).
            fn reverseCandidate(self: *const Query, p: *const B.Plan, outer: ?*const E.Context) bool {
                if (p.source_count < 2 or p.general_join) return false;
                const first = &p.sources[0];
                if (first.reverse == none or first.key != none or p.locking or p.carry or outer != null or p.correlated) return false;
                const big = &self.tables[first.table orelse return false];
                const small = &self.tables[p.sources[1].table orelse return false];
                if (indexedSource(big, first)) return false;
                return @as(u64, small.row_high) * 8 <= big.row_high;
            }

            const SlotOrder = struct {
                refs: [*]const u32,
                base: u32,

                pub fn order(self: *const SlotOrder, a: u32, b: u32) Error!i8 {
                    const x = self.refs[self.base + a * 3];
                    const y = self.refs[self.base + b * 3];
                    return if (x < y) -1 else if (x > y) 1 else 0;
                }
            };

            /// The tuples of the first two items, driven from the second,
            /// when few enough of its rows pass the WHERE conjuncts over it
            /// alone (one for every `reverse_ratio` row slots of the first
            /// table); null otherwise, and the join runs as written. Each
            /// such row probes the first table's primary key; the pairs
            /// that pass ON and the WHERE conjuncts over both are put in
            /// the order the written join yields them: the first table's
            /// rows in heap order, each with its matches in the second
            /// item's scan order (a stable sort by row slot). Reading the
            /// smaller table and probing the larger one's key visits fewer
            /// rows than reading the larger table, whichever was written
            /// first.
            noinline fn reverseStart(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?Tuples {
                const first = &p.sources[0];
                const second = &p.sources[1];
                const table = &self.tables[first.table.?];
                const last = p.source_count == 2;
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                const rows = try self.sourceRows(second, outer, false, 1, none);
                // The second item's rows that its own conjuncts keep.
                const kept: u32 = @intCast(self.work.ref_low);
                var kept_count: u32 = 0;
                for (self.handles(rows)) |handle| {
                    try self.session.checkpoint();
                    ctx.tuple[1] = self.rowOf(second, handle, &tuple_rows[1]);
                    if (!try self.earlyKeepWithin(&ctx, p.where, 1, 1, false)) continue;
                    self.work.refs[try self.refs(1)] = handle;
                    kept_count += 1;
                }
                if (@as(u64, kept_count) * reverse_ratio > table.row_high) return null;
                self.work.stream_stats.reverse_joins += 1;
                const pairs: u32 = @intCast(self.work.ref_low);
                var count: u32 = 0;
                for (0..kept_count) |index| {
                    try self.session.checkpoint();
                    const handle = self.work.refs[kept + index];
                    ctx.tuple[0] = null;
                    ctx.tuple[1] = self.rowOf(second, handle, &tuple_rows[1]);
                    const key = try E.eval(&ctx, first.reverse);
                    if (key == .null_value) continue;
                    self.work.stream_stats.probes += 1;
                    const slot = S.lookupKeyAt(table, &key, self.snap) orelse continue;
                    const version = S.visibleAt(table, slot, self.snap) orelse continue;
                    ctx.tuple[0] = S.borrowVersionRow(table, version, &tuple_rows[0]);
                    if (second.on != none and (try E.truth(&ctx, second.on)) != true) continue;
                    if (!try self.joinKeep(&ctx, p.where, 1, last, true)) continue;
                    const at = try self.refs(3);
                    self.work.refs[at] = slot;
                    self.work.refs[at + 1] = version;
                    self.work.refs[at + 2] = handle;
                    count += 1;
                }
                const order = try self.refs(@as(usize, count) * 2);
                for (0..count) |index| self.work.refs[order + index] = @intCast(index);
                const sorter: SlotOrder = .{ .refs = self.work.refs[0..].ptr, .base = pairs };
                _ = try sort_module.mergeSort(self.work.refs[order..][0..count], self.work.refs[order + count ..][0..count], &sorter);
                const start = try self.refs(@as(usize, count) * 2);
                for (0..count) |index| {
                    const pair = pairs + self.work.refs[order + index] * 3;
                    self.work.refs[start + index * 2] = self.work.refs[pair + 1];
                    self.work.refs[start + index * 2 + 1] = self.work.refs[pair + 2];
                }
                return .{ .start = start, .count = count, .width = 2 };
            }

            // ---- grouping joined rows by hash (planner lane) --------------

            /// Group records of a grouped block, found by hashed key (the
            /// record streamGroup keeps: the keys, the aggregate results,
            /// then the aggregate states). Their number follows the groups,
            /// not the rows grouped.
            const Groups = struct {
                buckets: u32,
                tickets: u32,
                slots: usize,
                capacity: usize,
                record_cells: usize,
                /// Groups the first table has room for (groupsStart).
                first: usize = 64,
                count: usize = 0,
                /// A record or a larger table did not fit (and nothing
                /// else failed): the caller may group another way.
                full: bool = false,
            };

            /// A table for the groups of at most `rows` input rows. It
            /// starts small and grows with the groups (groupsGrow), so its
            /// size follows them and not the input or the workspace.
            fn groupsOpen(self: *Query, p: *const B.Plan, rows: usize) Error!Groups {
                const record_cells = p.key_count + p.agg_count + accumulatorCells(p.agg_count);
                _ = self;
                // Nothing is taken before the first group: a block whose
                // sources need the whole workspace first still reads them.
                return .{ .buckets = 0, .tickets = 0, .slots = 0, .capacity = 0, .record_cells = record_cells, .first = @min(@max(rows, 1), 64) };
            }

            fn groupsStart(self: *Query, groups: *Groups) Error!void {
                const capacity = groups.first;
                var slots: usize = 2;
                while (slots < capacity * 2) slots *= 2;
                const buckets = try self.refs(slots);
                @memset(self.work.refs[buckets..][0..slots], absent);
                groups.tickets = try self.refs(capacity);
                groups.buckets = buckets;
                groups.slots = slots;
                groups.capacity = capacity;
            }

            fn groupCode(self: *const Query, p: *const B.Plan, at: u32) usize {
                var code: usize = 2166136261;
                for (0..p.key_count) |column| {
                    const key = &self.work.cells[at + column];
                    const hash: usize = if (key.* == .null_value) 0x9e3779b9 else V.hash(key);
                    code = (code ^ hash) *% 16777619;
                }
                return code;
            }

            /// Four times the room: a new table at the top of the scratch
            /// references, the records where they are. Only callers that
            /// keep no growing reference list of their own while they add
            /// groups use these tables.
            fn groupsGrow(self: *Query, p: *const B.Plan, groups: *Groups) Error!void {
                const capacity = groups.capacity * 4;
                var slots: usize = 2;
                while (slots < capacity * 2) slots *= 2;
                const buckets = try self.refs(slots);
                @memset(self.work.refs[buckets..][0..slots], absent);
                const tickets = try self.refs(capacity);
                for (0..groups.count) |index| {
                    const at = self.work.refs[groups.tickets + index];
                    var bucket = self.groupCode(p, at) & (slots - 1);
                    while (self.work.refs[buckets + bucket] != absent) bucket = (bucket + 1) & (slots - 1);
                    self.work.refs[buckets + bucket] = at;
                    self.work.refs[tickets + index] = at;
                }
                groups.buckets = buckets;
                groups.tickets = tickets;
                groups.slots = slots;
                groups.capacity = capacity;
            }

            /// Adds the row in `ctx` to its group: the record of its key
            /// values, created with empty aggregate states on first sight.
            fn groupAdd(self: *Query, p: *const B.Plan, ctx: *E.Context, groups: *Groups) Error!void {
                const states = try self.groupStates(p, ctx, groups);
                try self.addAggregates(p, ctx, states);
            }

            fn groupStates(self: *Query, p: *const B.Plan, ctx: *E.Context, groups: *Groups) Error![]Accumulator {
                var computed: [config.columns]V.Cell = undefined;
                var keys: [config.columns]*const V.Cell = undefined;
                var code: usize = 2166136261;
                for (p.keys[0..p.key_count], 0..) |key, column| {
                    keys[column] = try E.evalRef(ctx, key, &computed[column]);
                    // V.hash rejects NULL; NULL keys are one group.
                    const hash: usize = if (keys[column].* == .null_value) 0x9e3779b9 else V.hash(keys[column]);
                    code = (code ^ hash) *% 16777619;
                }
                const states_at: u32 = @intCast(p.key_count + p.agg_count);
                if (groups.slots == 0) self.groupsStart(groups) catch |err| {
                    groups.full = err == error.WorkspaceCapacity;
                    return err;
                };
                var bucket = code & (groups.slots - 1);
                var at: u32 = undefined;
                while (true) {
                    try self.session.checkpoint();
                    const found = self.work.refs[groups.buckets + bucket];
                    if (found == absent) {
                        if (groups.count == groups.capacity) {
                            self.groupsGrow(p, groups) catch |err| {
                                groups.full = err == error.WorkspaceCapacity;
                                return err;
                            };
                            bucket = code & (groups.slots - 1);
                            continue;
                        }
                        at = self.cells(groups.record_cells) catch |err| {
                            groups.full = err == error.WorkspaceCapacity;
                            return err;
                        };
                        for (keys[0..p.key_count], 0..) |key, column| self.work.cells[at + column] = key.*;
                        for (self.accumulators(at + states_at, p.agg_count)) |*state| state.* = .{};
                        self.work.refs[groups.tickets + groups.count] = at;
                        self.work.refs[groups.buckets + bucket] = at;
                        groups.count += 1;
                        break;
                    }
                    var equal = true;
                    for (keys[0..p.key_count], 0..) |key, column| {
                        if (V.compare(key, &self.work.cells[found + column]) != 0) {
                            equal = false;
                            break;
                        }
                    }
                    if (equal) {
                        at = found;
                        break;
                    }
                    bucket = (bucket + 1) & (groups.slots - 1);
                }
                return self.accumulators(at + states_at, p.agg_count);
            }

            /// The groups' rows in key order, the order the sorted grouping
            /// operator yields them, HAVING applied.
            fn groupsRows(self: *Query, p: *const B.Plan, groups: *const Groups, outer: ?*const E.Context) Error!List {
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                if (groups.count == 0) return out;
                const scratch = try self.refs(groups.count);
                const tickets = self.work.refs[groups.tickets..][0..groups.count];
                const sorter: GroupSorter = .{ .query = self, .width = p.key_count };
                if (self.topGroupRows(p) == null) _ = try sort_module.mergeSort(tickets, self.work.refs[scratch..][0..groups.count], &sorter);
                const states_at: u32 = @intCast(p.key_count + p.agg_count);
                for (tickets) |at| try self.projectGroup(p, at, self.accumulators(at + states_at, p.agg_count), outer, &out);
                self.work.stream_stats.groups += groups.count;
                return out;
            }

            /// Whether grouped block `p` can keep one record per group
            /// while its rows pass once (the conditions streamGroup has):
            /// GROUP BY keys, aggregates with a fixed-size state and no
            /// DISTINCT, nothing a second evaluation could change, and no
            /// LIMIT that stops the sorted operator after its first groups.
            fn hashGroupable(self: *const Query, p: *const B.Plan) bool {
                if (!p.grouped or p.key_count == 0 or !self.repeatable() or self.collectingPlan(p)) return false;
                for (p.aggs[0..p.agg_count], 0..) |agg, index| if (p.aggregate_required[index] and agg.distinct) return false;
                if (p.limit != 0xffffffffffffffff and p.order_count == 0 and p.distinct == .none) return false;
                return true;
            }

            /// Groups joined tuples. The sorted operator (group) evaluates
            /// every tuple's keys into the workspace and sorts the tuples:
            /// n keys held and n log n comparisons. A block that qualifies
            /// keeps a record per group instead and reads each tuple once,
            /// in the same order, so every aggregate sees its inputs as the
            /// sorted operator hands them over (it sorts stably). When the
            /// records do not fit, the sorted operator runs.
            fn groupTuples(self: *Query, p: *const B.Plan, tuples: Tuples, outer: ?*const E.Context) Error!List {
                if (tuples.count >= 2 and !self.work.written_only and self.hashGroupable(p)) {
                    const at = self.mark();
                    const stats = self.work.stream_stats;
                    if (self.hashGroup(p, tuples, outer)) |rows| return rows else |err| {
                        if (err != error.WorkspaceCapacity) return err;
                        self.release(at);
                        self.work.stream_stats = stats;
                    }
                }
                return self.group(p, tuples, outer);
            }

            noinline fn hashGroup(self: *Query, p: *const B.Plan, tuples: Tuples, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                ctx.row = null;
                var tuple_rows: TupleRows = undefined;
                var groups = try self.groupsOpen(p, tuples.count);
                for (0..tuples.count) |index| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    try self.groupAdd(p, &ctx, &groups);
                }
                self.work.stream_stats.hash_groups += 1;
                return self.groupsRows(p, &groups, outer);
            }

            /// Types whose equal values are the same value: a group's key,
            /// a minimum or a maximum of such a type does not depend on
            /// which of its rows came first. (A numeric keeps its scale, a
            /// float its zero's sign, a bpchar its trailing blanks.)
            fn identical(ty: ast.Type) bool {
                return switch (ty) {
                    .int2, .int4, .int8, .boolean, .text, .name, .varchar, .oid, .date, .timestamp, .timestamptz, .time, .uuid, .bytea => true,
                    else => false,
                };
            }

            /// Whether the join of grouped block `p` may be folded from its
            /// second table (foldGroup): two base tables joined on the
            /// first one's primary key (binder Source.fold), neither read
            /// through a key or an index, keys of types whose equal values
            /// are the same value, and aggregates whose result does not
            /// depend on the order of their inputs: counts, integer and
            /// numeric sums and averages, extremes of such types, boolean
            /// and bitwise folds. (A float sum rounds by order.)
            fn foldCandidate(self: *const Query, p: *const B.Plan) bool {
                if (self.work.written_only or p.source_count != 2 or p.general_join or p.correlated or !self.hashGroupable(p)) return false;
                const first = &p.sources[0];
                const second = &p.sources[1];
                if (first.fold == none or first.key != none or second.key != none or second.probe != none or second.index_probe != none) return false;
                const kept = &self.tables[first.table orelse return false];
                const read = &self.tables[second.table orelse return false];
                if (indexedSource(kept, first) or indexedSource(read, second)) return false;
                return self.orderFree(p);
            }

            /// Whether grouped block `p` yields the same rows whatever the
            /// order its input rows arrive in: keys of types whose equal
            /// values are the same value, and aggregates that cannot tell
            /// (counts, integer and numeric sums and averages, extremes
            /// of such types, boolean and bitwise folds).
            fn orderFree(self: *const Query, p: *const B.Plan) bool {
                for (p.keys[0..p.key_count]) |key| if (!identical(self.pool.nodes[key].ty)) return false;
                for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                    if (!p.aggregate_required[index]) continue;
                    switch (agg.kind) {
                        .count, .count_star, .bool_and, .bool_or, .bit_and, .bit_or, .bit_xor => {},
                        .sum, .avg => if (!value_module.integral(agg.arg_ty) and agg.arg_ty != .numeric) return false,
                        .min, .max => if (!identical(agg.arg_ty)) return false,
                        else => return false,
                    }
                }
                return true;
            }

            /// A grouped join of two tables on the first one's primary
            /// key, `first.pk = f(second)`, folded while the second table
            /// is read. The join's rows are the pairs that pass ON, and for
            /// a LEFT JOIN each first-table row without a pair, NULL
            /// extended. The key is unique, so a second-table row pairs
            /// with at most the one first-table row its key names: reading
            /// the second table once and probing the primary key meets
            /// every pair exactly once, and the first-table rows no pair
            /// marked are the NULL-extended ones. Each row that passes
            /// WHERE goes straight into its group. Nothing the size of the
            /// join is kept: a bit per first-table row slot and a record
            /// per group. The rows reach their groups in another order
            /// than the written join's, which the aggregates admitted
            /// (foldCandidate) cannot tell.
            noinline fn foldGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                const first = &p.sources[0];
                const second = &p.sources[1];
                const kept = &self.tables[first.table.?];
                const read = &self.tables[second.table.?];
                const left = second.join == .left;
                var ctx = self.context(outer);
                ctx.row = null;
                var tuple_rows: TupleRows = undefined;
                var groups = try self.groupsOpen(p, @as(usize, read.row_high) + kept.row_high);
                const words: usize = if (left) (@as(usize, kept.row_high) + 31) / 32 else 0;
                const matched = try self.refs(words);
                @memset(self.work.refs[matched..][0..words], 0);
                var scan = S.PhysicalScan.init(read, false);
                while (scan.next(read, read.row_high)) |range| {
                    for (range.start..range.end) |slot| {
                        try self.session.checkpoint();
                        const version = S.visibleAt(read, slot, self.snap) orelse continue;
                        ctx.tuple[0] = null;
                        ctx.tuple[1] = self.rowOf(second, version, &tuple_rows[1]);
                        ctx.row = null;
                        const key = try E.eval(&ctx, first.fold);
                        if (key == .null_value) continue;
                        self.work.stream_stats.dimension_probes += 1;
                        const pair = S.lookupVersionAt(kept, &key, self.snap) orelse continue;
                        ctx.tuple[0] = S.borrowVersionRow(kept, pair, &tuple_rows[0]);
                        if (second.on != none and (try E.truth(&ctx, second.on)) != true) continue;
                        if (left) {
                            const kept_slot = kept.versions[pair].rowSlot();
                            self.work.refs[matched + kept_slot / 32] |= @as(u32, 1) << @intCast(kept_slot % 32);
                        }
                        if (!try keep(&ctx, p.where, null)) continue;
                        try self.groupAdd(p, &ctx, &groups);
                    }
                }
                if (left) {
                    ctx.tuple[1] = null;
                    var rest = S.PhysicalScan.init(kept, false);
                    while (rest.next(kept, kept.row_high)) |range| {
                        for (range.start..range.end) |slot| {
                            try self.session.checkpoint();
                            if (self.work.refs[matched + slot / 32] & (@as(u32, 1) << @intCast(slot % 32)) != 0) continue;
                            const version = S.visibleAt(kept, slot, self.snap) orelse continue;
                            ctx.tuple[0] = S.borrowVersionRow(kept, version, &tuple_rows[0]);
                            if (!try keep(&ctx, p.where, null)) continue;
                            try self.groupAdd(p, &ctx, &groups);
                        }
                    }
                }
                self.work.stream_stats.fold_groups += 1;
                return self.finish(p, try self.groupsRows(p, &groups, outer));
            }

            // ---- hash joins and subquery memos (PERF-01/02) --------------

            /// A hashed (or key-sorted) inner side of one join stage.
            const JoinBuild = struct {
                keys: JH.Keys,
                table: JH.Table = .{},
                /// Sorted fallback: `count` build positions at `order`,
                /// stably ordered by key.
                sorted: bool = false,
                order: u32 = 0,
                count: u32 = 0,
            };

            /// What one candidate of a join stage needs to be judged as the
            /// nested loop judges it.
            const JoinVisit = struct {
                p: *const B.Plan,
                source: *const B.Source,
                rows: List,
                stage: usize,
                last: bool,
                early: bool,
                tracks: bool,
                matched: u32,
                current: Tuples,
                index: usize,
            };

            /// Equality keys of a hash join of `source` at `stage`: from its
            /// ON, or, in a plan with only inner joins, from WHERE (comma
            /// joins). Null when another conjunct could fail: the nested
            /// loop evaluates it on every pair.
            fn hashJoinKeys(self: *const Query, p: *const B.Plan, source: *const B.Source, stage: usize) ?JH.Keys {
                var keys: JH.Keys = .{};
                if (source.on != none and JHP.collect(self.pool, source.on, stage, &keys)) return keys;
                if (source.join != .inner and source.join != .cross) return null;
                for (p.sources[0..p.source_count]) |item| if (item.join == .left or item.join == .right or item.join == .full) return null;
                if (p.where == none or !JHP.infallible(self.pool, source.on, 0)) return null;
                keys = .{};
                if (JHP.collect(self.pool, p.where, stage, &keys)) return keys;
                return null;
            }

            /// Hash of the key expressions in `ctx`, or null when one is NULL.
            fn keyCode(ctx: *const E.Context, ids: []const u16) Error!?u64 {
                var code = JH.seed;
                for (ids) |id| {
                    var scratch: V.Cell = undefined;
                    const cell = try E.evalRef(ctx, id, &scratch);
                    code = JHP.cellCode(code, cell) orelse return null;
                }
                return code;
            }

            /// Hashes the inner rows by their build keys. When the table
            /// does not fit, sorts their positions by key instead (2n refs,
            /// half released after the sort). Null when neither fits: the
            /// nested loop runs.
            noinline fn joinBuild(self: *Query, source: *const B.Source, ctx: *E.Context, tuple_rows: *TupleRows, stage: usize, rows: List, keys: JH.Keys) Error!?JoinBuild {
                const n: usize = rows.count;
                const room = self.work.ref_high - self.work.ref_low;
                // Keep at least half the room for the stage's output; the
                // sorted form retains only n references.
                if (JH.Table.refsNeeded(n) <= room / 2) {
                    const at = try self.refs(JH.Table.refsNeeded(n));
                    const out: JoinBuild = .{ .keys = keys, .table = JH.Table.init(self.work.refs[0..], at, n), .count = rows.count };
                    var position = n;
                    while (position != 0) {
                        position -= 1;
                        try self.session.checkpoint();
                        ctx.tuple[stage] = self.rowOf(source, self.work.refs[rows.start + position], &tuple_rows[stage]);
                        if (try keyCode(ctx, keys.build[0..keys.count])) |code| {
                            out.table.insert(self.work.refs[0..], @intCast(position), code);
                        } else out.table.skip(self.work.refs[0..], @intCast(position));
                    }
                    self.work.stream_stats.hash_joins += 1;
                    self.work.stream_stats.hash_build_rows += n;
                    return out;
                }
                if (room < 2 * n) return null;
                const order = try self.refs(n);
                const scratch_mark = self.mark();
                const scratch = try self.refs(n);
                for (0..n) |position| self.work.refs[order + position] = @intCast(position);
                var sorter: EquiKeySorter = .{ .query = self, .source = source, .rows = rows, .keys = keys.build[0..keys.count] };
                _ = try sort_module.mergeSort(self.work.refs[order..][0..n], self.work.refs[scratch..][0..n], &sorter);
                self.release(scratch_mark);
                self.work.stream_stats.sorted_joins += 1;
                return .{ .keys = keys, .sorted = true, .order = order, .count = rows.count };
            }

            /// Orders build positions by their key columns (V.compare, the
            /// order `=` agrees with) for the sorted join fallback.
            const EquiKeySorter = struct {
                query: *const Query,
                source: *const B.Source,
                rows: List,
                keys: []const u16,
                left: S.VersionRowScratch = undefined,
                right: S.VersionRowScratch = undefined,

                fn cells(self: *EquiKeySorter, position: u32, scratch: *S.VersionRowScratch) [*]const V.Cell {
                    return self.query.rowOf(self.source, self.query.work.refs[self.rows.start + position], scratch);
                }

                pub fn order(self: *EquiKeySorter, a: u32, b: u32) Error!i8 {
                    const left = self.cells(a, &self.left);
                    const right = self.cells(b, &self.right);
                    for (self.keys) |id| {
                        const column = self.query.pool.nodes[id].column;
                        const c = V.compare(&left[column], &right[column]);
                        if (c != 0) return c;
                    }
                    return 0;
                }

                /// Build position `a`'s key against probe values.
                fn against(self: *EquiKeySorter, a: u32, probe: []const *const V.Cell) i8 {
                    const left = self.cells(a, &self.left);
                    for (self.keys, probe) |id, value| {
                        const c = V.compare(&left[self.query.pool.nodes[id].column], value);
                        if (c != 0) return c;
                    }
                    return 0;
                }
            };

            /// One hashed (or sorted) join stage: every outer tuple meets
            /// its candidates; LEFT/FULL null-extend, RIGHT/FULL then add
            /// the unmatched inner rows, as the nested loop does.
            noinline fn hashStage(self: *Query, build: *const JoinBuild, base: JoinVisit, ctx: *E.Context, tuple_rows: *TupleRows) Error!Tuples {
                const p = base.p;
                const stage = base.stage;
                const outer_join = base.source.join == .left or base.source.join == .full;
                var next: Tuples = .{ .start = @intCast(self.work.ref_low), .count = 0, .width = @intCast(stage + 1) };
                var visit = base;
                for (0..base.current.count) |index| {
                    self.setTuple(p, ctx, tuple_rows, base.current, index);
                    visit.index = index;
                    const any = try self.joinCandidates(build, &visit, ctx, tuple_rows, &next);
                    if (!any and outer_join) {
                        ctx.tuple[stage] = null;
                        if (try self.joinKeep(ctx, p.where, stage, base.last, base.early)) try self.emit(&next, base.current, index, absent);
                    }
                }
                if (base.tracks) {
                    for (self.handles(base.rows), 0..) |handle, position| {
                        if (self.work.refs[base.matched + position] != 0) continue;
                        for (0..stage) |slot| ctx.tuple[slot] = null;
                        ctx.tuple[stage] = self.rowOf(base.source, handle, &tuple_rows[stage]);
                        if (try self.joinKeep(ctx, p.where, stage, base.last, base.early)) try self.emit(&next, base.current, null, handle);
                    }
                }
                return next;
            }

            /// Joins the current outer tuple to the build rows whose keys
            /// may equal its own, in inner scan order. True when any
            /// satisfied ON (the nested loop's `any`).
            noinline fn joinCandidates(self: *Query, build: *const JoinBuild, visit: *const JoinVisit, ctx: *E.Context, tuple_rows: *TupleRows, next: *Tuples) Error!bool {
                var any = false;
                const keys = build.keys.probe[0..build.keys.count];
                if (!build.sorted) {
                    const code = (try keyCode(ctx, keys)) orelse return false;
                    var position = build.table.head(self.work.refs[0..], code);
                    while (position != JH.absent) : (position = build.table.next(self.work.refs[0..], position, code)) {
                        if (try self.joinVisit(visit, ctx, tuple_rows, next, position)) any = true;
                    }
                    return any;
                }
                // Probe keys are columns of earlier items (or an enclosing
                // query): borrowed in place while this stage's row changes.
                var probe: [JH.key_capacity]*const V.Cell = undefined;
                var scratch: V.Cell = undefined;
                for (keys, 0..) |id, k| {
                    probe[k] = try E.evalRef(ctx, id, &scratch);
                    if (probe[k].* == .null_value) return false;
                }
                var sorter: EquiKeySorter = .{ .query = self, .source = visit.source, .rows = visit.rows, .keys = build.keys.build[0..build.keys.count] };
                var low: usize = 0;
                var high: usize = build.count;
                while (low < high) {
                    try self.session.checkpoint();
                    const middle = low + (high - low) / 2;
                    if (sorter.against(self.work.refs[build.order + middle], probe[0..keys.len]) < 0) low = middle + 1 else high = middle;
                }
                while (low < build.count) : (low += 1) {
                    const position = self.work.refs[build.order + low];
                    if (sorter.against(position, probe[0..keys.len]) != 0) break;
                    if (try self.joinVisit(visit, ctx, tuple_rows, next, position)) any = true;
                }
                return any;
            }

            /// One candidate pair, judged and emitted as the nested loop does.
            fn joinVisit(self: *Query, visit: *const JoinVisit, ctx: *E.Context, tuple_rows: *TupleRows, next: *Tuples, position: u32) Error!bool {
                try self.session.checkpoint();
                const handle = self.work.refs[visit.rows.start + position];
                ctx.tuple[visit.stage] = self.rowOf(visit.source, handle, &tuple_rows[visit.stage]);
                if (visit.source.on != none and (try E.truth(ctx, visit.source.on)) != true) return false;
                if (visit.tracks) self.work.refs[visit.matched + position] = 1;
                if (try self.joinKeep(ctx, visit.p.where, visit.stage, visit.last, visit.early)) try self.emit(next, visit.current, visit.index, handle);
                return true;
            }

            /// Index of a plan of this statement in `plans`.
            fn planIndexOf(self: *const Query, p: *const B.Plan) ?usize {
                if (self.alias == p) return self.alias_id;
                const base = @intFromPtr(&self.plans.items[0]);
                const at = @intFromPtr(p);
                if (at < base) return null;
                const index = (at - base) / @sizeOf(B.Plan);
                if (index >= self.plans.len or &self.plans.items[index] != p) return null;
                return index;
            }

            // ---- decorrelated blocks (planner lane) ----------------------

            /// The rows of decorrelated block `plan_id` (binder Plan.decor)
            /// for the enclosing row in `outer`: the rows whose key columns
            /// equal the outer key values. The block runs once per
            /// statement and its rows stay at the persistent top of the
            /// workspace, hashed by key (decorBuild); each outer row costs
            /// one probe. A NULL key on either side equals nothing. A key
            /// without rows yields no row, or the one row over no input of
            /// an aggregate without GROUP BY. Handles are cell offsets of
            /// rows `p.width` wide whose first `p.count` cells are the
            /// block's output.
            noinline fn decorRows(self: *Query, plan_id: u16, outer: *const E.Context) Error!List {
                const p = &self.plans.items[plan_id];
                const cache = &self.work.cache[plan_id];
                if (cache.decor == .none) try self.decorBuild(plan_id, p, cache);
                if (cache.decor == .per_key) {
                    // The keyed rows did not fit and the first outer row
                    // found neither an index nor room for the table memo:
                    // from here on the block runs for one class of its
                    // keys at a time instead of whole per outer row.
                    if (!(cache.limited and cache.memo != .built and cache.rescans != 0 and cache.parts == 0 and partable(p) and self.decorPartOpen(p, cache))) return self.decorPerKey(plan_id, p, cache, outer);
                    // The enclosing block, when the order of its rows
                    // cannot be seen, starts over and reads them one class
                    // at a time.
                    if (self.wantOrder(plan_id)) return error.WorkspaceCapacity;
                }
                var ctx = self.context(outer);
                self.work.stream_stats.decor_probes += 1;
                const count: usize = p.decor.count;
                var scratch: [B.decor_capacity]V.Cell = undefined;
                var values: [B.decor_capacity]*const V.Cell = undefined;
                var code: ?u64 = JH.seed;
                for (0..count) |index| {
                    values[index] = try E.evalRef(&ctx, p.decor.outer[index], &scratch[index]);
                    if (code) |seen| code = JHP.cellCode(seen, values[index]);
                }
                // Class mode: the rows held are those of one class of keys;
                // a key of another class has the block run for its class.
                // A class that does not fit halves (twice the classes).
                if (cache.decor == .parted) if (code) |wanted| {
                    while (true) {
                        const class = partClass(cache, values[0], wanted);
                        if (class == cache.part) break;
                        if (self.decorPartBuild(plan_id, p, cache, class)) |_| break else |err| switch (err) {
                            error.QueryCanceled, error.QueryWorkLimit, error.WouldBlock, error.DeadlockDetected, error.StackDepthExceeded, error.InternalError, error.SerializationFailure => return err,
                            error.WorkspaceCapacity => if (cache.parts < part_limit) {
                                cache.parts *= 2;
                            } else {
                                // Not even one key's class fits: the
                                // written form runs per outer row, with
                                // the room back when no other block uses
                                // it and nothing was kept below it since.
                                cache.decor = .per_key;
                                cache.limited = true;
                                const work = self.work;
                                if (work.part_blocks == 1 and work.cell_high == work.part_cells[0] and work.ref_high == work.part_refs[0]) {
                                    work.cell_high = work.part_cells[1];
                                    work.ref_high = work.part_refs[1];
                                    work.part_blocks = 0;
                                }
                                return self.decorPerKey(plan_id, p, cache, outer);
                            },
                            // The written form decides any other outcome.
                            else => {
                                cache.decor = .per_key;
                                return self.decorPerKey(plan_id, p, cache, outer);
                            },
                        }
                    }
                };
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                if (code) |wanted| {
                    const slots = self.work.refs[0..];
                    var position = cache.table.head(slots, wanted);
                    while (position != JH.absent) : (position = cache.table.next(slots, position, wanted)) {
                        try self.session.checkpoint();
                        const handle = slots[cache.rows.start + position];
                        const keys = self.work.cells[handle + p.decor.column ..][0..count];
                        var equal = true;
                        for (keys, values[0..count]) |*key, value| {
                            if (E.compareOp(.eq, value, key) != true) {
                                equal = false;
                                break;
                            }
                        }
                        if (equal) try self.push(&list, handle);
                    }
                }
                if (list.count == 0 and p.decor.empty_group) {
                    if (try self.decorEmpty(p, cache)) |handle| try self.push(&list, handle);
                }
                return list;
            }

            /// Runs a decorrelated block once and hashes its rows by key.
            /// The keyed run reads rows no outer row may ever ask for, so
            /// it cannot decide that the statement fails: when it fails on
            /// a row, does not fit the workspace, or may not run at all (a
            /// data-modifying statement, a locking block, a function whose
            /// calls cannot be moved), the block's written form runs for
            /// each outer row instead (decorPerKey).
            noinline fn decorBuild(self: *Query, plan_id: u16, p: *const B.Plan, cache: *Cache) Error!void {
                cache.decor = .per_key;
                if (self.work.written_only or !self.memo_allowed or p.carry or p.locking or self.poolState() == .effects) return;
                const at = self.mark();
                defer self.release(at);
                if (self.decorKeyed(plan_id, p, cache)) |_| {
                    cache.decor = .built;
                    self.work.stream_stats.decor_builds += 1;
                } else |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit, error.WouldBlock, error.DeadlockDetected, error.StackDepthExceeded, error.InternalError, error.SerializationFailure => return err,
                    error.WorkspaceCapacity => cache.limited = true,
                    else => {},
                }
            }

            // ---- a range correlation (planner lane) -----------------------
            //
            // A block whose one reference to its enclosing block is `inner
            // column op outer column`, op an ordering comparison, sees for
            // an outer value v the inner rows whose key is below (or
            // above) v: a prefix, or a suffix, of the inner rows sorted by
            // key. The block's rows are read once without that conjunct,
            // sorted by key, and the aggregates are folded along the
            // order, their states kept per position. An outer row then
            // costs a binary search: outer x log(inner) instead of outer
            // keys x inner rows. EXISTS needs the smallest and the largest
            // key only. The build decides no error and no capacity
            // failure: when it cannot run or does not fit, the block runs
            // per distinct key as before (keyedRows).

            /// The rows of range block `plan_id` for the outer row in
            /// `outer`, or null when the block is not served this way.
            noinline fn rangeRows(self: *Query, plan_id: u16, p: *const B.Plan, outer: *const E.Context) Error!?List {
                const cache = &self.work.cache[plan_id];
                if (cache.range == .none) try self.rangeBuild(p, cache);
                if (cache.range != .built) return null;
                self.work.stream_stats.range_probes += 1;
                var ctx = self.context(outer);
                ctx.row = null;
                var scratch: V.Cell = undefined;
                const value = try E.evalRef(&ctx, p.range.outer, &scratch);
                const n: usize = cache.range_count;
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                const below = p.range.op < 2;
                if (p.range.exists) {
                    // Some key is below v when the smallest is; above v
                    // when the largest is.
                    if (n == 0 or value.* == .null_value) return list;
                    const bound = &self.work.cells[cache.range_keys + @intFromBool(!below)];
                    const order = V.compare(bound, value);
                    const holds = switch (p.range.op) {
                        0 => order < 0,
                        1 => order <= 0,
                        2 => order > 0,
                        else => order >= 0,
                    };
                    if (holds) try self.push(&list, cache.range_keys);
                    return list;
                }
                // Keys strictly below v, or up to v: the first position
                // whose key is not.
                const slots = self.work.refs[0..];
                var position: usize = if (below) 0 else n;
                if (value.* != .null_value) {
                    const wanted = rangeBits(value) orelse return null;
                    const strict = p.range.op == 0 or p.range.op == 3;
                    var low: usize = 0;
                    var high: usize = n;
                    while (low < high) {
                        try self.session.checkpoint();
                        const middle = low + (high - low) / 2;
                        const key = getBits(slots, cache.range_keys + middle * 2);
                        if (key < wanted or (!strict and key == wanted)) low = middle + 1 else high = middle;
                    }
                    position = low;
                }
                // The aggregates' states at that position, as the fold of
                // the rows below (or above) it would have left them.
                var width: usize = 0;
                for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                    if (p.aggregate_required[index]) width += rangeWidth(agg);
                }
                var record: usize = cache.range_states + position * width;
                var states: [config.columns]Accumulator = undefined;
                for (p.aggs[0..p.agg_count], states[0..p.agg_count], 0..) |*agg, *state, index| {
                    state.* = .{};
                    if (!p.aggregate_required[index]) continue;
                    switch (agg.kind) {
                        .count_star => state.count = @intCast(if (below) position else n - position),
                        .count => state.count = slots[record],
                        .sum, .avg => {
                            state.count = slots[record];
                            const sum = getWide(slots, record + 1);
                            if (agg.kind == .sum and agg.ty == .int8) state.integer = @intCast(sum) else state.wide = sum;
                        },
                        else => {
                            state.count = slots[record];
                            if (state.count != 0) state.value = rangeCell(agg.arg_ty, getBits(slots, record + 1));
                        },
                    }
                    record += rangeWidth(agg);
                }
                const at = try self.cells(p.agg_count);
                try self.projectGroup(p, at, states[0..p.agg_count], outer, &list);
                return list;
            }

            /// References one position's running value of `agg` takes: a
            /// count, a count and a 128-bit sum, a count and an extreme.
            fn rangeWidth(agg: *const B.Agg) usize {
                return switch (agg.kind) {
                    .count_star => 0,
                    .count => 1,
                    .sum, .avg => 5,
                    else => 3,
                };
            }

            /// A key or an extreme as 64 bits: integers, dates, timestamps.
            fn rangeBits(cell: *const V.Cell) ?i64 {
                return switch (cell.*) {
                    .integer => |bits| bits,
                    .date => |bits| bits,
                    .timestamp => |bits| bits,
                    .timestamptz => |bits| bits,
                    else => null,
                };
            }

            fn rangeCell(ty: ast.Type, bits: i64) V.Cell {
                return switch (ty) {
                    .date => .{ .date = @intCast(bits) },
                    .timestamp => .{ .timestamp = bits },
                    .timestamptz => .{ .timestamptz = bits },
                    else => .{ .integer = bits },
                };
            }

            fn putBits(slots: []u32, at: usize, bits: i64) void {
                const raw: u64 = @bitCast(bits);
                slots[at] = @truncate(raw);
                slots[at + 1] = @truncate(raw >> 32);
            }

            fn getBits(slots: []const u32, at: usize) i64 {
                return @bitCast(@as(u64, slots[at]) | (@as(u64, slots[at + 1]) << 32));
            }

            fn putWide(slots: []u32, at: usize, value: i128) void {
                const raw: u128 = @bitCast(value);
                for (0..4) |part| slots[at + part] = @truncate(raw >> @intCast(32 * part));
            }

            fn getWide(slots: []const u32, at: usize) i128 {
                var raw: u128 = 0;
                for (0..4) |part| raw |= @as(u128, slots[at + part]) << @intCast(32 * part);
                return @bitCast(raw);
            }

            const RangeValue = struct { count: u32 = 0, sum: i128 = 0, bits: i64 = 0 };

            /// Writes the running values of the required aggregates as
            /// position record `at`.
            fn rangeStore(self: *Query, p: *const B.Plan, at: usize, running: []const RangeValue) void {
                const slots = self.work.refs[0..];
                var record = at;
                for (p.aggs[0..p.agg_count], running, 0..) |*agg, *value, index| {
                    if (!p.aggregate_required[index]) continue;
                    switch (agg.kind) {
                        .count_star => {},
                        .count => slots[record] = value.count,
                        .sum, .avg => {
                            slots[record] = value.count;
                            putWide(slots, record + 1, value.sum);
                        },
                        else => {
                            slots[record] = value.count;
                            putBits(slots, record + 1, value.bits);
                        },
                    }
                    record += rangeWidth(agg);
                }
            }

            /// Whether every aggregate of block `p` has a running value
            /// that fits a few references per position and folds to the
            /// same result in any order of its inputs (the fold runs in
            /// key order, the written form in scan order): counts, sums
            /// and averages of integers, extremes of integers, dates and
            /// timestamps.
            fn rangeAggregates(self: *const Query, p: *const B.Plan) bool {
                if (!p.grouped or p.key_count != 0 or self.collectingPlan(p)) return false;
                for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                    if (!p.aggregate_required[index]) continue;
                    if (agg.distinct) return false;
                    switch (agg.kind) {
                        .count, .count_star => {},
                        .sum, .avg => if (!value_module.integral(agg.arg_ty)) return false,
                        .min, .max => switch (agg.arg_ty) {
                            .int2, .int4, .int8, .date, .timestamp, .timestamptz => {},
                            else => return false,
                        },
                        else => return false,
                    }
                }
                return true;
            }

            noinline fn rangeBuild(self: *Query, p: *const B.Plan, cache: *Cache) Error!void {
                cache.range = .unusable;
                if (self.work.written_only or !self.memo_allowed or p.carry or p.locking or self.poolState() == .effects) return;
                if (!p.range.exists and !self.rangeAggregates(p)) return;
                const at = self.mark();
                defer self.release(at);
                // The block without its range conjunct reads no outer row.
                const term: *ast.Node = @constCast(&self.pool.nodes[p.range.term]);
                const written = term.*;
                term.* = .{ .kind = .bool_literal, .ty = .boolean, .boolean = true, .constant = true, .next = written.next };
                defer term.* = written;
                if (self.rangeKeyed(p, cache)) |_| {
                    cache.range = .built;
                    self.work.stream_stats.range_builds += 1;
                } else |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit, error.WouldBlock, error.DeadlockDetected, error.StackDepthExceeded, error.InternalError, error.SerializationFailure => return err,
                    else => {},
                }
            }

            fn rangeKeyed(self: *Query, p: *const B.Plan, cache: *Cache) Error!void {
                const tuples = try self.join(p, null);
                var ctx = self.context(null);
                ctx.row = null;
                var tuple_rows: TupleRows = undefined;
                const work = self.work;
                const n: usize = tuples.count;
                if (p.range.exists) {
                    // The smallest and the largest key that is not NULL.
                    var least: V.Cell = .null_value;
                    var most: V.Cell = .null_value;
                    var seen: u32 = 0;
                    for (0..n) |index| {
                        try self.session.checkpoint();
                        self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                        const key = try E.eval(&ctx, p.range.inner);
                        if (key == .null_value) continue;
                        if (seen == 0 or V.compare(&key, &least) < 0) least = key;
                        if (seen == 0 or V.compare(&key, &most) > 0) most = key;
                        seen += 1;
                    }
                    if (work.cell_high - work.cell_low < 2) return error.WorkspaceCapacity;
                    work.cell_high -= 2;
                    work.cells[work.cell_high] = least;
                    work.cells[work.cell_high + 1] = most;
                    cache.range_keys = @intCast(work.cell_high);
                    cache.range_count = seen;
                    return;
                }
                const keys = try self.cells(n);
                for (0..n) |index| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    self.work.cells[keys + index] = try E.eval(&ctx, p.range.inner);
                }
                const order = try self.refs(n);
                for (0..n) |index| self.work.refs[order + index] = @intCast(index);
                const scratch = try self.refs(n);
                const sorter: KeySorter = .{ .query = self, .base = keys, .width = 1, .count = 1 };
                _ = try sort_module.mergeSort(self.work.refs[order..][0..n], self.work.refs[scratch..][0..n], &sorter);
                // NULL keys sort first and are below or above nothing.
                var nulls: usize = 0;
                while (nulls < n and self.work.cells[keys + self.work.refs[order + nulls]] == .null_value) nulls += 1;
                const kept = n - nulls;
                var width: usize = 0;
                for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                    if (p.aggregate_required[index]) width += rangeWidth(agg);
                }
                // Two references a key, one record a position (kept + 1).
                const needed = kept * 2 + (kept + 1) * width;
                if (work.ref_high - work.ref_low < needed) return error.WorkspaceCapacity;
                work.ref_high -= needed;
                const slots = work.refs[0..];
                const sorted: usize = work.ref_high;
                const records: usize = sorted + kept * 2;
                for (0..kept) |index| {
                    putBits(slots, sorted + index * 2, rangeBits(&work.cells[keys + slots[order + nulls + index]]) orelse return error.InternalError);
                }
                var running: [config.columns]RangeValue = undefined;
                for (running[0..p.agg_count]) |*value| value.* = .{};
                const below = p.range.op < 2;
                // Below: record j holds the first j rows. Above: record j
                // holds the rows from j on.
                self.rangeStore(p, records + (if (below) 0 else kept) * width, running[0..p.agg_count]);
                for (0..kept) |step| {
                    try self.session.checkpoint();
                    const index = if (below) step else kept - 1 - step;
                    self.setTuple(p, &ctx, &tuple_rows, tuples, slots[order + nulls + index]);
                    for (p.aggs[0..p.agg_count], running[0..p.agg_count], 0..) |*agg, *value, which| {
                        if (!p.aggregate_required[which] or agg.kind == .count_star) continue;
                        if (agg.filter != none and (try E.truth(&ctx, agg.filter)) != true) continue;
                        var scratch_cell: V.Cell = undefined;
                        const input = try E.evalRef(&ctx, agg.arg, &scratch_cell);
                        if (input.* == .null_value) continue;
                        switch (agg.kind) {
                            .count => {},
                            .sum, .avg => {
                                value.sum += input.integer;
                                // A bigint sum fails on a prefix that
                                // overflows; whether one does depends on
                                // the order, so the written form decides.
                                if (agg.kind == .sum and agg.ty == .int8 and (value.sum > 0x7fffffffffffffff or value.sum < -0x8000000000000000)) return error.NumericValueOutOfRange;
                            },
                            else => {
                                const bits = rangeBits(input) orelse return error.InternalError;
                                if (value.count == 0 or (agg.kind == .min and bits < value.bits) or (agg.kind == .max and bits > value.bits)) value.bits = bits;
                            },
                        }
                        value.count += 1;
                    }
                    self.rangeStore(p, records + (if (below) index + 1 else index) * width, running[0..p.agg_count]);
                }
                cache.range_keys = @intCast(sorted);
                cache.range_count = @intCast(kept);
                cache.range_states = @intCast(records);
            }

            // ---- a keyed block in class mode (planner lane) ---------------
            //
            // When the keyed rows of a decorrelated block do not fit the
            // workspace, and its written form found neither an index nor
            // room for the table memo, the block is run for a class of its
            // keys at a time and holds that class's rows only. An outer row whose key
            // falls in another class has the block run again for that
            // class, into the same room. A single integer key is classed
            // by range, so outer rows that arrive in key order (a scan of
            // a table loaded in key order) meet each class once: the work
            // is classes x the block's cost, in the memory of one class.
            // Outer rows in another order cost one run per change of class
            // and still answer; nothing fails but a class of one key that
            // does not fit, or the block's own scratch.

            const Gate = struct { plan: *const B.Plan, cache: *const Cache, part: u32 };
            const no_part: u32 = 0xffffffff;
            /// Classes a block may be split into before its written form
            /// runs per outer row instead.
            const part_limit: u32 = 1 << 16;

            /// Whether block `p` can run for one class of its keys: its
            /// rows all pass the last stage of joinFrom, where the class
            /// is judged.
            fn partable(p: *const B.Plan) bool {
                return p.set_op == .none and p.values == none and p.function == none and !p.general_join and p.source_count != 0 and
                    p.window_count == 0 and p.grouping_sets == none and !p.rollup and p.unnest_column == none and
                    p.limit_expr == none and p.offset_expr == none;
            }

            /// Key `index` of a decorrelated block as an expression over
            /// its joined row (a grouped block's hidden key outputs name
            /// its trailing GROUP BY keys).
            fn decorKey(self: *const Query, p: *const B.Plan, index: usize) u16 {
                const target = p.targets[p.decor.column + index];
                return if (p.grouped) p.keys[self.pool.nodes[target].column] else target;
            }

            /// Blocks of one statement that may be in class mode at once.
            const part_blocks = 4;

            /// Gives `cache` its room for one class of rows. The first
            /// block of a statement to ask sets a quarter of the free
            /// workspace aside (the rest stays scratch for the blocks'
            /// runs, which list their tables' rows); each block gets a
            /// quarter of that. False when four blocks hold one already.
            fn partSlot(self: *Query, cache: *Cache) bool {
                const work = self.work;
                if (work.part_blocks == part_blocks) return false;
                if (work.part_blocks == 0) {
                    const cell_room = (work.cell_high - work.cell_low) / 4;
                    const ref_room = (work.ref_high - work.ref_low) / 4;
                    work.part_cells = .{ work.cell_high - cell_room, work.cell_high };
                    work.part_refs = .{ work.ref_high - ref_room, work.ref_high };
                    work.cell_high -= cell_room;
                    work.ref_high -= ref_room;
                }
                const slot: usize = work.part_blocks;
                const cell_share = (work.part_cells[1] - work.part_cells[0]) / part_blocks;
                const ref_share = (work.part_refs[1] - work.part_refs[0]) / part_blocks;
                cache.part_cells = .{ @intCast(work.part_cells[0] + slot * cell_share), @intCast(work.part_cells[0] + (slot + 1) * cell_share) };
                cache.part_refs = .{ @intCast(work.part_refs[0] + slot * ref_share), @intCast(work.part_refs[0] + (slot + 1) * ref_share) };
                work.part_blocks += 1;
                cache.parts = 2;
                cache.part = no_part;
                cache.part_ranged = false;
                return true;
            }

            /// Classes by range when the one key is an integer column of a
            /// base table whose bounds are known (`key`), probed by an
            /// integer (`probe`).
            fn partRange(self: *const Query, cache: *Cache, table: ?*const S.Table, key: u16, probe: u16) void {
                const column = &self.pool.nodes[key];
                const bounded = table orelse return;
                if (column.kind != .column or !value_module.integral(column.ty) or !value_module.integral(self.pool.nodes[probe].ty)) return;
                const bounds = bounded.integer_bounds[column.column];
                if (!bounds.known or bounds.high < bounds.low) return;
                cache.part_ranged = true;
                cache.part_low = bounds.low;
                cache.part_span = @intCast(@as(i128, bounds.high) - bounds.low + 1);
            }

            /// The class of the key the expressions `ids` have in `ctx`;
            /// null when one is NULL.
            fn keysClass(cache: *const Cache, ctx: *const E.Context, ids: []const u16) Error!?u32 {
                var code: u64 = JH.seed;
                var first: V.Cell = .null_value;
                for (ids, 0..) |id, index| {
                    var scratch: V.Cell = undefined;
                    const cell = try E.evalRef(ctx, id, &scratch);
                    code = JHP.cellCode(code, cell) orelse return null;
                    if (index == 0 and cache.part_ranged) first = cell.*;
                }
                return partClass(cache, &first, code);
            }

            /// Enters class mode for a decorrelated block.
            fn decorPartOpen(self: *Query, p: *const B.Plan, cache: *Cache) bool {
                if (!self.partSlot(cache)) return false;
                if (p.decor.count == 1) {
                    const id = self.decorKey(p, 0);
                    const key = &self.pool.nodes[id];
                    if (key.kind == .column and key.level == 0 and key.relation < p.source_count) {
                        self.partRange(cache, if (p.sources[key.relation].table) |index| &self.tables[index] else null, id, p.decor.outer[0]);
                    }
                }
                cache.decor = .parted;
                return true;
            }

            // ---- a table memo in class mode (planner lane) ----------------
            //
            // The table memo of a correlated single-table block (PERF-02)
            // lists every row of the table and hashes them by key. When
            // that does not fit, the memo holds the rows of one class of
            // keys and is rebuilt, by one scan of the table, when an outer
            // row brings a key of another class: the same classes and the
            // same room as a keyed block's.

            /// The memo of `cache` holds the class of the outer row's key
            /// (true), or class mode is given up (false).
            noinline fn memoPart(self: *Query, cache: *Cache, source: *const B.Source, table: *const S.Table, outer: ?*const E.Context) Error!bool {
                var ctx = self.context(outer);
                ctx.row = null;
                const keys = &cache.memo_keys;
                while (true) {
                    // A NULL key finds nothing in any class.
                    const class = (try keysClass(cache, &ctx, keys.probe[0..keys.count])) orelse return true;
                    if (class == cache.part) return true;
                    if (try self.memoPartBuild(cache, source, table, &ctx, class)) return true;
                    if (cache.parts >= part_limit) {
                        cache.memo = .unusable;
                        return false;
                    }
                    cache.parts *= 2;
                }
            }

            /// Lists and hashes the table's rows of class `class` in the
            /// memo's room. False when they do not fit.
            fn memoPartBuild(self: *Query, cache: *Cache, source: *const B.Source, table: *const S.Table, ctx: *E.Context, class: u32) Error!bool {
                cache.part = no_part;
                self.work.stream_stats.memo_passes += 1;
                const slots = self.work.refs[0..];
                const low: usize = cache.part_refs[0];
                const room: usize = cache.part_refs[1] - cache.part_refs[0];
                const keys = &cache.memo_keys;
                var row_scratch: S.VersionRowScratch = undefined;
                var n: usize = 0;
                var scan = S.PhysicalScan.init(table, false);
                while (scan.next(table, table.row_high)) |range| {
                    for (range.start..range.end) |slot| {
                        try self.session.checkpoint();
                        const version = S.visibleAt(table, slot, self.snap) orelse continue;
                        ctx.tuple[0] = self.rowOf(source, version, &row_scratch);
                        if (((try keysClass(cache, ctx, keys.build[0..keys.count])) orelse continue) != class) continue;
                        if (n == room) return false;
                        slots[low + n] = version;
                        n += 1;
                    }
                }
                if (room < n + JH.Table.refsNeeded(n)) return false;
                const hashed = JH.Table.init(slots, low + n, n);
                var position = n;
                while (position != 0) {
                    position -= 1;
                    ctx.tuple[0] = self.rowOf(source, slots[low + position], &row_scratch);
                    if (try keyCode(ctx, keys.build[0..keys.count])) |code| {
                        hashed.insert(slots, @intCast(position), code);
                    } else hashed.skip(slots, @intCast(position));
                }
                cache.rows = .{ .start = @intCast(low), .count = @intCast(n) };
                cache.table = hashed;
                cache.part = class;
                return true;
            }

            /// The class of a key: `value` is its first cell, `code` its hash.
            fn partClass(cache: *const Cache, value: *const V.Cell, code: u64) u32 {
                return partClassOf(cache, cache.parts, value, code);
            }

            /// The same among `parts` classes. Twice the classes split
            /// each class in two (ranges halve; a hash class c becomes c
            /// and c + parts), so a finer class lies within one coarser.
            fn partClassOf(cache: *const Cache, parts: u32, value: *const V.Cell, code: u64) u32 {
                if (cache.part_ranged and value.* == .integer) {
                    const key = value.integer;
                    if (key <= cache.part_low) return 0;
                    const offset: u128 = @intCast(@as(i128, key) - cache.part_low);
                    if (offset >= cache.part_span) return parts - 1;
                    return @intCast(offset * parts / cache.part_span);
                }
                return @intCast(partOf(code, parts));
            }

            /// Whether the joined row in `ctx` belongs to the class being
            /// built. A row with a NULL key answers no outer row.
            fn gatePass(self: *const Query, gate: *const Gate, ctx: *E.Context) Error!bool {
                const p = gate.plan;
                ctx.row = null;
                var code: u64 = JH.seed;
                var first: V.Cell = .null_value;
                for (0..p.decor.count) |index| {
                    var scratch: V.Cell = undefined;
                    const cell = try E.evalRef(ctx, self.decorKey(p, index), &scratch);
                    code = JHP.cellCode(code, cell) orelse return false;
                    if (index == 0 and gate.cache.part_ranged) first = cell.*;
                }
                return partClass(gate.cache, &first, code) == gate.part;
            }

            /// Runs the block for class `class` of its keys and hashes the
            /// rows into the reserved room, in place of the class held.
            noinline fn decorPartBuild(self: *Query, plan_id: u16, p: *const B.Plan, cache: *Cache, class: u32) Error!void {
                cache.part = no_part;
                const at = self.mark();
                defer self.release(at);
                const saved = self.gate;
                defer self.gate = saved;
                self.gate = .{ .plan = p, .cache = cache, .part = class };
                self.work.stream_stats.decor_passes += 1;
                const list = try self.run(plan_id, null);
                const work = self.work;
                const n: usize = list.count;
                const table_refs = JH.Table.refsNeeded(n);
                if (@as(usize, cache.part_cells[1] - cache.part_cells[0]) < n * p.width or @as(usize, cache.part_refs[1] - cache.part_refs[0]) < n + table_refs) return error.WorkspaceCapacity;
                const slots = work.refs[0..];
                const rows: List = .{ .start = @intCast(cache.part_refs[1] - n), .count = list.count };
                for (self.handles(list), 0..) |offset, index| {
                    const to = cache.part_cells[0] + index * p.width;
                    for (0..p.width) |column| work.cells[to + column] = work.cells[offset + column];
                    slots[rows.start + index] = @intCast(to);
                }
                const hashed = JH.Table.init(slots, cache.part_refs[0], n);
                var position = n;
                while (position != 0) {
                    position -= 1;
                    const keys = work.cells[slots[rows.start + position] + p.decor.column ..][0..p.decor.count];
                    var code: ?u64 = JH.seed;
                    for (keys) |*key| {
                        if (code) |seen| code = JHP.cellCode(seen, key);
                    }
                    if (code) |known| hashed.insert(slots, @intCast(position), known) else hashed.skip(slots, @intCast(position));
                }
                try self.session.checkpoints(n);
                cache.rows = rows;
                cache.table = hashed;
                cache.part = class;
            }

            fn decorKeyed(self: *Query, plan_id: u16, p: *const B.Plan, cache: *Cache) Error!void {
                const list = try self.run(plan_id, null);
                const work = self.work;
                const n: usize = list.count;
                const table_refs = JH.Table.refsNeeded(n);
                // Rows, their handles and the table, or nothing.
                if (work.cell_high - work.cell_low < n * p.width or work.ref_high - work.ref_low < n + table_refs) return error.WorkspaceCapacity;
                const rows = try self.persist(list, p.width);
                work.ref_high -= table_refs;
                const slots = work.refs[0..];
                const hashed = JH.Table.init(slots, work.ref_high, n);
                var position = n;
                while (position != 0) {
                    position -= 1;
                    const keys = work.cells[slots[rows.start + position] + p.decor.column ..][0..p.decor.count];
                    var code: ?u64 = JH.seed;
                    for (keys) |*key| {
                        if (code) |seen| code = JHP.cellCode(seen, key);
                    }
                    if (code) |known| hashed.insert(slots, @intCast(position), known) else hashed.skip(slots, @intCast(position));
                }
                try self.session.checkpoints(n);
                cache.rows = rows;
                cache.table = hashed;
            }

            /// The one row an aggregating block without GROUP BY yields over
            /// no input (COUNT 0, the other aggregates NULL), computed once
            /// and kept at the persistent top; null when HAVING rejects it.
            noinline fn decorEmpty(self: *Query, p: *const B.Plan, cache: *Cache) Error!?u32 {
                if (cache.empty == .unknown) {
                    const at = self.mark();
                    defer self.release(at);
                    var out: List = .{ .start = @intCast(self.work.ref_low) };
                    const group_row = try self.cells(p.key_count + p.agg_count);
                    for (0..p.key_count) |column| self.work.cells[group_row + column] = .null_value;
                    const input: Tuples = .{ .start = 0, .count = 0, .width = @intCast(p.source_count) };
                    for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                        self.work.cells[group_row + p.key_count + index] = if (p.aggregate_required[index]) try self.aggregate(p, agg, input, 0, 0, 0, null) else .null_value;
                    }
                    var group_ctx = self.context(null);
                    group_ctx.tuple[group_relation] = self.row(group_row);
                    if (try keep(&group_ctx, p.having, null)) try self.projectRow(p, &group_ctx, &out);
                    if (out.count == 0) {
                        cache.empty = .no_row;
                    } else {
                        const kept = try self.persist(out, p.width);
                        cache.empty_row = self.work.refs[kept.start];
                        cache.empty = .row;
                    }
                }
                return if (cache.empty == .row) cache.empty_row else null;
            }

            /// Outer rows for which a correlated block may read its tables
            /// whole after its keyed rows (or its memo) did not fit the
            /// workspace; the next one fails the statement (54000).
            pub const decor_rescans: u32 = 16;

            /// One more run of a correlated block over its whole input
            /// because nothing keyed fits the workspace. The cost of such
            /// runs grows with outer rows times inner rows, so only
            /// `decor_rescans` of them are allowed; then the statement
            /// fails with the limit named instead of slowing down silently.
            fn countRescan(self: *Query, cache: *Cache) Error!void {
                if (cache.rescans == decor_rescans) {
                    self.work.limit_count = decor_rescans;
                    return self.work.short(.work_rescans);
                }
                cache.rescans += 1;
                self.work.stream_stats.decor_rescans += 1;
            }

            /// The written form of a decorrelated block for one outer row:
            /// a copy of the plan with the written WHERE (and its index
            /// path), kept at the persistent top for the statement, run as
            /// the correlated block it was written as. Its rows are the
            /// rows of this outer row's key, so the hidden key columns
            /// need no check.
            noinline fn decorPerKey(self: *Query, plan_id: u16, p: *const B.Plan, cache: *Cache, outer: *const E.Context) Error!List {
                comptime {
                    if (@alignOf(B.Plan) > @alignOf(V.Cell)) @compileError("SQL workspace must align plan copies");
                }
                if (!cache.written) {
                    const work = self.work;
                    const size = (@sizeOf(B.Plan) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                    if (work.cell_high - work.cell_low < size) return work.short(.work_cells);
                    work.cell_high -= size;
                    const written: *B.Plan = @ptrCast(@alignCast(&work.cells[work.cell_high]));
                    written.* = p.*;
                    written.where = p.decor.where;
                    written.correlated = true;
                    written.self_contained = false;
                    written.decor = .{};
                    if (p.source_count == 1) written.sources[0].index = p.decor.index;
                    cache.written_at = @intCast(work.cell_high);
                    cache.written = true;
                }
                const written: *const B.Plan = @ptrCast(@alignCast(&self.work.cells[cache.written_at]));
                if (cache.limited and cache.memo != .built and cache.memo != .parted) {
                    try self.countRescan(cache);
                } else self.work.stream_stats.decor_rescans += 1;
                const saved = self.alias;
                const saved_id = self.alias_id;
                self.alias = written;
                self.alias_id = plan_id;
                defer {
                    self.alias = saved;
                    self.alias_id = saved_id;
                }
                var list = try self.core(written, outer);
                if (list.count == 0 and p.decor.empty_group) {
                    list = .{ .start = @intCast(self.work.ref_low) };
                    if (try self.decorEmpty(p, cache)) |handle| try self.push(&list, handle);
                }
                return list;
            }

            // ---- correlated blocks by key (planner lane) -----------------

            const null_cell: V.Cell = .null_value;

            /// The cell of enclosing column `param` for a block that the
            /// context `ctx` asks for (level 1 is `ctx` itself), read as
            /// E.columnRef reads a column node.
            fn paramCell(ctx: *const E.Context, param: B.Param) ?*const V.Cell {
                var owner = ctx;
                var level = param.level;
                while (level > 1) : (level -= 1) owner = owner.outer orelse return null;
                if (owner.row) |single| if (param.relation == 0) return &single[param.column];
                const base = owner.tuple[param.relation] orelse return &null_cell;
                return &base[param.column];
            }

            /// Whether two cells hold one value in one representation, for
            /// the types the key memo keys by (null: another type). SQL
            /// equality is not enough: a block may show the difference
            /// between values that compare equal (1.0 and 1.00, 0 and -0).
            fn sameCell(a: *const V.Cell, b: *const V.Cell) ?bool {
                if (@as(V.CellTag, a.*) != @as(V.CellTag, b.*)) return false;
                return switch (a.*) {
                    .null_value => true,
                    .integer => |x| x == b.integer,
                    .boolean => |x| x == b.boolean,
                    .date => |x| x == b.date,
                    .timestamp => |x| x == b.timestamp,
                    .timestamptz => |x| x == b.timestamptz,
                    .time => |x| x == b.time,
                    .float8 => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.float8)),
                    .text => |*x| blk: {
                        const left = x.slice();
                        const right = b.text.slice();
                        if (left.len != right.len) break :blk false;
                        for (left, right) |l, r| if (l != r) break :blk false;
                        break :blk true;
                    },
                    else => null,
                };
            }

            /// A correlated block's rows for the row in `ctx`, computed
            /// once per distinct value of the enclosing columns it reads
            /// (binder Plan.params): with the statement's snapshot and no
            /// function whose calls cannot be repeated, its rows are a
            /// function of those values. The rows of each value stay at
            /// the persistent top, found through a table keyed by the
            /// exact representation of the values. The memo is an economy,
            /// never a need: it takes a bounded share of the free
            /// workspace and closes when that is used; values it does not
            /// hold run the block as written (a probe costs far less than
            /// a run, so a closed memo keeps answering).
            noinline fn keyedRows(self: *Query, plan_id: u16, p: *const B.Plan, ctx: *const E.Context) Error!List {
                const cache = &self.work.cache[plan_id];
                if (cache.keyed == .none) self.keyedOpen(p, cache);
                if (cache.keyed == .unusable) return self.run(plan_id, ctx);
                const count: usize = p.param_count;
                var values: [B.param_capacity]*const V.Cell = undefined;
                var code: u64 = JH.seed;
                for (p.params[0..count], 0..) |param, index| {
                    const cell = paramCell(ctx, param) orelse {
                        cache.keyed = .unusable;
                        return self.run(plan_id, ctx);
                    };
                    if (sameCell(cell, cell) == null) {
                        cache.keyed = .unusable;
                        return self.run(plan_id, ctx);
                    }
                    values[index] = cell;
                    code = JH.mix(code, if (cell.* == .null_value) 0x9e3779b9 else V.hash(cell));
                }
                const slots = self.work.refs[cache.keyed_slots..][0 .. @as(usize, cache.keyed_mask) + 1];
                var at: u32 = @as(u32, @truncate(code)) & cache.keyed_mask;
                while (slots[at] != absent) : (at = (at + 1) & cache.keyed_mask) {
                    const entry = slots[at];
                    var same = true;
                    for (values[0..count], 0..) |value, index| {
                        if (sameCell(value, &self.work.cells[entry + index]) != true) {
                            same = false;
                            break;
                        }
                    }
                    if (!same) continue;
                    cache.keyed_hits += 1;
                    self.work.stream_stats.keyed_hits += 1;
                    const header: u64 = @bitCast(self.work.cells[entry + count].integer);
                    return .{ .start = @intCast(header >> 32), .count = @truncate(header) };
                }
                const list = try self.run(plan_id, ctx);
                cache.keyed_runs += 1;
                self.work.stream_stats.keyed_runs += 1;
                if (cache.keyed == .open) self.keyedStore(p, cache, values[0..count], at, list);
                return list;
            }

            /// Opens the key memo of a block: a slot table at the
            /// persistent top (at most 1/16 of the free references and
            /// 65536 slots, half of them used) and a budget of 1/8 of the
            /// free cells for its entries.
            fn keyedOpen(self: *Query, p: *const B.Plan, cache: *Cache) void {
                cache.keyed = .unusable;
                if (self.work.written_only or !self.memo_allowed or p.param_count == 0 or p.param_count == B.param_overflow or p.carry or p.locking or
                    p.function != none or self.poolState() == .effects) return;
                const work = self.work;
                const free_refs = work.ref_high - work.ref_low;
                var size: usize = 16;
                if (free_refs / 16 < size) return;
                while (size < 65536 and size * 2 <= free_refs / 16) size *= 2;
                work.ref_high -= size;
                @memset(work.refs[work.ref_high..][0..size], absent);
                cache.keyed_slots = @intCast(work.ref_high);
                cache.keyed_mask = @intCast(size - 1);
                cache.keyed_used = 0;
                cache.keyed_hits = 0;
                cache.keyed_runs = 0;
                cache.keyed_cells = @intCast(@min((work.cell_high - work.cell_low) / 8, 0x7fffffff));
                cache.keyed = .open;
            }

            /// Keeps `list` as the rows of the block for `values` in free
            /// slot `slot`; closes the memo when the table is half full or
            /// the entry does not fit its budget or the workspace.
            fn keyedStore(self: *Query, p: *const B.Plan, cache: *Cache, values: []const *const V.Cell, slot: u32, list: List) void {
                const work = self.work;
                const entry_cells = values.len + 1;
                const need = entry_cells + @as(usize, list.count) * p.width;
                if ((@as(usize, cache.keyed_used) + 1) * 2 > @as(usize, cache.keyed_mask) + 1 or need > cache.keyed_cells or
                    work.cell_high - work.cell_low < need or work.ref_high - work.ref_low < list.count)
                {
                    cache.keyed = .closed;
                    return;
                }
                const rows = self.persist(list, p.width) catch {
                    cache.keyed = .closed;
                    return;
                };
                work.cell_high -= entry_cells;
                const entry = work.cell_high;
                for (values, 0..) |value, index| work.cells[entry + index] = value.*;
                work.cells[entry + values.len] = .{ .integer = @bitCast((@as(u64, rows.start) << 32) | rows.count) };
                work.refs[cache.keyed_slots + slot] = @intCast(entry);
                cache.keyed_used += 1;
                cache.keyed_cells -= @intCast(need);
            }

            /// The memo of a correlated single-table block, built on first
            /// need; null when the plan does not qualify or the memo does
            /// not fit. core() asks before the block's operators take
            /// workspace of their own (a streamed group holds most of it
            /// while it reads its input), and `counted` then charges a
            /// run that must scan the table to the rescan limit.
            noinline fn memoReady(self: *Query, p: *const B.Plan, outer: ?*const E.Context, counted: bool) Error!?*Cache {
                if (!self.memo_allowed or !p.correlated or outer == null or p.source_count != 1 or p.general_join or p.where == none) return null;
                const source = &p.sources[0];
                const table_index = source.table orelse return null;
                if (source.sample_method != 0 or source.lateral or source.key != none) return null;
                const table = &self.tables[table_index];
                if (indexedSource(table, source)) return null;
                const plan_id = self.planIndexOf(p) orelse return null;
                const cache = &self.work.cache[plan_id];
                if (cache.memo == .none) {
                    cache.memo = .unusable;
                    var keys: JH.Keys = .{};
                    if (!JHP.collect(self.pool, p.where, 0, &keys)) return null;
                    if (!try self.buildMemo(cache, source, table, keys, outer)) {
                        cache.limited = true;
                        // Not all its rows fit hashed: a class of keys at
                        // a time (memoPart). The written form of a
                        // decorrelated block has its own class mode.
                        if (cache.parts == 0 and self.alias != p and self.partSlot(cache)) {
                            cache.memo_keys = keys;
                            if (keys.count == 1) self.partRange(cache, table, keys.build[0], keys.probe[0]);
                            cache.memo = .parted;
                            if (self.wantOrder(@intCast(plan_id))) return error.WorkspaceCapacity;
                        }
                    }
                }
                if (cache.memo == .built) return cache;
                if (cache.memo == .parted and try self.memoPart(cache, source, table, outer)) return cache;
                // The memo did not fit: this run scans the table (the
                // written form of a decorrelated block counts its own).
                if (counted and cache.limited and self.alias != p) try self.countRescan(cache);
                return null;
            }

            /// The hash memo of a correlated single-table subquery (PERF-02):
            /// built once per statement over every visible row of its table
            /// (scan order), keyed by `column = enclosing-query column`
            /// conjuncts of WHERE. Each run then reads only the rows whose
            /// key hash equals the enclosing row's, in scan order; WHERE
            /// still filters them, so the rows are the scan's (the other
            /// conjuncts must be unable to fail). Null when the plan does not
            /// qualify or the memo does not fit in the workspace.
            noinline fn memoRows(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?List {
                const cache = (try self.memoReady(p, outer, false)) orelse return null;
                var ctx = self.context(outer);
                ctx.row = null;
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                self.work.stream_stats.memo_probes += 1;
                const code = (try keyCode(&ctx, cache.memo_keys.probe[0..cache.memo_keys.count])) orelse return list;
                var position = cache.table.head(self.work.refs[0..], code);
                while (position != JH.absent) : (position = cache.table.next(self.work.refs[0..], position, code)) {
                    try self.push(&list, self.work.refs[cache.rows.start + position]);
                }
                return list;
            }

            /// Lists the table's visible rows and hashes them at the
            /// persistent top of the workspace. False when they do not fit.
            fn buildMemo(self: *Query, cache: *Cache, source: *const B.Source, table: *const S.Table, keys: JH.Keys, outer: ?*const E.Context) Error!bool {
                const at = self.mark();
                defer self.release(at);
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                var scan = S.PhysicalScan.init(table, false);
                while (scan.next(table, table.row_high)) |range| {
                    for (range.start..range.end) |slot| {
                        try self.session.checkpoint();
                        const version = S.visibleAt(table, slot, self.snap) orelse continue;
                        self.push(&list, version) catch |err| {
                            if (err == error.WorkspaceCapacity) return false;
                            return err;
                        };
                    }
                }
                const n: usize = list.count;
                const total = n + JH.Table.refsNeeded(n);
                const work = self.work;
                if (work.ref_high - work.ref_low < total) return false;
                work.ref_high -= total;
                const rows: List = .{ .start = @intCast(work.ref_high), .count = list.count };
                @memcpy(work.refs[rows.start..][0..n], self.handles(list));
                const hashed = JH.Table.init(work.refs[0..], work.ref_high + n, n);
                var ctx = self.context(outer);
                ctx.row = null;
                var row_scratch: S.VersionRowScratch = undefined;
                var position = n;
                while (position != 0) {
                    position -= 1;
                    try self.session.checkpoint();
                    ctx.tuple[0] = self.rowOf(source, work.refs[rows.start + position], &row_scratch);
                    if (try keyCode(&ctx, keys.build[0..keys.count])) |code| {
                        hashed.insert(work.refs[0..], @intCast(position), code);
                    } else hashed.skip(work.refs[0..], @intCast(position));
                }
                cache.rows = rows;
                cache.table = hashed;
                cache.memo_keys = keys;
                cache.memo = .built;
                self.work.stream_stats.memo_builds += 1;
                return true;
            }

            /// `value IN (uncorrelated subquery)` through a hash table over
            /// the cached rows' first column (PERF-02), built on first use.
            /// True on a match, false on none; null when the table cannot
            /// be used (small list, unhashable value or no room): the linear
            /// scan then decides, with identical results.
            /// Heap sort of cell handles by V.compare (NULLs first), in
            /// place: no reference beyond the handles themselves.
            fn sortCells(self: *Query, items: []u32) Error!void {
                const values = self.work.cells;
                var end = items.len;
                var start = end / 2;
                while (end > 1) {
                    if (start > 0) {
                        start -= 1;
                    } else {
                        end -= 1;
                        const swap = items[0];
                        items[0] = items[end];
                        items[end] = swap;
                    }
                    var parent = start;
                    while (parent * 2 + 1 < end) {
                        try self.session.checkpoint();
                        var child = parent * 2 + 1;
                        if (child + 1 < end and V.compare(&values[items[child]], &values[items[child + 1]]) < 0) child += 1;
                        if (V.compare(&values[items[parent]], &values[items[child]]) >= 0) break;
                        const swap = items[parent];
                        items[parent] = items[child];
                        items[child] = swap;
                        parent = child;
                    }
                }
            }

            /// `value` among the sorted list of `cache`.
            fn sortedMembership(self: *Query, cache: *const Cache, value: *const V.Cell) Error!bool {
                const items = self.work.refs[cache.rows.start..][0..cache.rows.count];
                var low: usize = 0;
                var high: usize = items.len;
                while (low < high) {
                    try self.session.checkpoint();
                    const middle = low + (high - low) / 2;
                    if (V.compare(&self.work.cells[items[middle]], value) < 0) low = middle + 1 else high = middle;
                }
                while (low < items.len and V.compare(&self.work.cells[items[low]], value) == 0) : (low += 1) {
                    if (E.compareOp(.eq, value, &self.work.cells[items[low]]) == true) return true;
                }
                return false;
            }

            fn hashedMembership(self: *Query, cache: *Cache, value: *const V.Cell) Error!?bool {
                if (cache.hash == .unusable or !JHP.hashableTag(value.*)) return null;
                if (cache.hash == .sorted) return try self.sortedMembership(cache, value);
                const slots = self.work.refs[0..];
                if (cache.hash == .none) {
                    cache.hash = .unusable;
                    const n: usize = cache.rows.count;
                    const work = self.work;
                    if (n < 8) return null;
                    if (work.ref_high - work.ref_low < JH.Table.refsNeeded(n)) {
                        // No room for the table: the list's handles are
                        // sorted by value where they are (planner lane)
                        // and searched, instead of read whole per value.
                        // Membership does not depend on their order.
                        try self.sortCells(slots[cache.rows.start..][0..n]);
                        cache.has_null = work.cells[slots[cache.rows.start]] == .null_value;
                        cache.hash = .sorted;
                        self.work.stream_stats.sorted_in_lists += 1;
                        return try self.sortedMembership(cache, value);
                    }
                    work.ref_high -= JH.Table.refsNeeded(n);
                    const hashed = JH.Table.init(slots, work.ref_high, n);
                    var has_null = false;
                    var position = n;
                    while (position != 0) {
                        position -= 1;
                        try self.session.checkpoint();
                        const candidate = &work.cells[slots[cache.rows.start + position]];
                        if (JHP.cellCode(JH.seed, candidate)) |code| {
                            hashed.insert(slots, @intCast(position), code);
                        } else {
                            hashed.skip(slots, @intCast(position));
                            has_null = true;
                        }
                    }
                    cache.table = hashed;
                    cache.has_null = has_null;
                    cache.hash = .built;
                    self.work.stream_stats.hashed_in_lists += 1;
                }
                const code = JHP.cellCode(JH.seed, value) orelse return null;
                var position = cache.table.head(slots, code);
                while (position != JH.absent) : (position = cache.table.next(slots, position, code)) {
                    try self.session.checkpoint();
                    if (E.compareOp(.eq, value, &self.work.cells[slots[cache.rows.start + position]]) == true) return true;
                }
                return false;
            }

            // ---- general join trees (B11) ------------------------------

            /// Join tree with LATERAL items and parenthesized right operands
            /// (binder Plan.general_join). Every tuple holds one handle per
            /// FROM item, absent outside its operand. A right operand is
            /// joined as a whole; a LATERAL item reruns per left tuple with
            /// that tuple as its outer context. WHERE filters the complete
            /// tree. No probe, early filter or streamed path applies.
            fn joinGeneral(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!Tuples {
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                const tree = try self.joinRange(p, &ctx, &tuple_rows, outer, 0, p.source_count - 1);
                if (p.where == none) return tree;
                var out: Tuples = .{ .start = @intCast(self.work.ref_low), .count = 0, .width = tree.width };
                for (0..tree.count) |index| {
                    try self.session.checkpoint();
                    self.setTuple(p, &ctx, &tuple_rows, tree, index);
                    if (try keep(&ctx, p.where, null)) try self.emitPair(&out, tree, index, tree, null, tree.width);
                }
                return out;
            }

            /// Items first..last joined left-deep; each later operand is one
            /// item or a parenthesized group (Source.group_end).
            fn joinRange(self: *Query, p: *const B.Plan, ctx: *E.Context, tuple_rows: *TupleRows, outer: ?*const E.Context, first: usize, last: usize) Error!Tuples {
                const source = &p.sources[first];
                // A lateral first item can still refer to an enclosing query.
                // Its bound levels include this SELECT's context.
                const source_outer = if (source.lateral) ctx else outer;
                var current = try self.leafTuples(p, first, try self.sourceRows(source, source_outer, false, first, none));
                var next = first + 1;
                while (next <= last) {
                    const end: usize = if (p.sources[next].group_end != none) p.sources[next].group_end else next;
                    if (end < next or end > last) return error.UnsupportedStatement;
                    current = try self.joinStep(p, ctx, tuple_rows, outer, current, next, end, first);
                    next = end + 1;
                }
                return current;
            }

            fn leafTuples(self: *Query, p: *const B.Plan, slot: usize, rows: List) Error!Tuples {
                const width: u32 = @intCast(p.source_count);
                var out: Tuples = .{ .start = @intCast(self.work.ref_low), .count = 0, .width = width };
                for (self.handles(rows)) |handle| {
                    try self.session.checkpoint();
                    const at = try self.refs(width);
                    if (out.count == 0) out.start = at;
                    @memset(self.work.refs[at..][0..width], absent);
                    self.work.refs[at + slot] = handle;
                    out.count += 1;
                }
                return out;
            }

            /// Appends left[li] slots before `split` and right[ri] slots from
            /// it (a null index null-extends that side).
            fn emitPair(self: *Query, out: *Tuples, left: Tuples, li: ?usize, right: Tuples, ri: ?usize, split: usize) Error!void {
                try self.session.checkpoint();
                const at = try self.refs(out.width);
                if (out.count == 0) out.start = at;
                if (out.start + out.count * out.width != at) return error.WorkspaceCapacity;
                for (0..out.width) |slot| {
                    const side = if (slot < split) left else right;
                    const index = if (slot < split) li else ri;
                    self.work.refs[at + slot] = if (index) |i| self.work.refs[side.start + i * side.width + slot] else absent;
                }
                out.count += 1;
            }

            fn setSlots(self: *const Query, p: *const B.Plan, ctx: *E.Context, rows: *TupleRows, tuples: Tuples, index: usize, first: usize, last: usize) void {
                const base = tuples.start + index * tuples.width;
                for (first..last + 1) |slot| {
                    const handle = self.work.refs[base + slot];
                    ctx.tuple[slot] = if (handle == absent) null else self.rowOf(&p.sources[slot], handle, &rows[slot]);
                }
            }

            /// Joins the operand of items j..end (the item's join kind and
            /// condition) to `left`.
            fn joinStep(self: *Query, p: *const B.Plan, ctx: *E.Context, tuple_rows: *TupleRows, outer: ?*const E.Context, left: Tuples, j: usize, end: usize, first: usize) Error!Tuples {
                const source = &p.sources[j];
                const width: u32 = @intCast(p.source_count);
                const lateral = source.lateral and end == j;
                // WHERE conjuncts over the items before a LATERAL item are
                // judged before it runs for a left tuple: a tuple they
                // reject yields no row of the result, whatever the item
                // returns. That holds for the outermost join list when no
                // RIGHT or FULL join can null-extend the left items (a
                // conjunct such as `x IS NULL` could accept those rows).
                var filtered = lateral and first == 0 and p.where != none;
                if (filtered) for (p.sources[0..p.source_count]) |item| {
                    if (item.join == .right or item.join == .full) filtered = false;
                };
                // Every operand row is produced before the first output
                // tuple, so the output stays one contiguous workspace range.
                var lists: u32 = 0;
                var right: Tuples = .{ .start = 0, .count = 0, .width = width };
                if (lateral) {
                    lists = try self.refs(@as(usize, left.count) * 2);
                    for (0..left.count) |index| {
                        self.setTuple(p, ctx, tuple_rows, left, index);
                        if (filtered and !try self.earlyKeepWithin(ctx, p.where, 0, j - 1, false)) {
                            self.work.refs[lists + index * 2] = @intCast(self.work.ref_low);
                            self.work.refs[lists + index * 2 + 1] = 0;
                            continue;
                        }
                        // A run of the item as written leaves its scratch
                        // below its rows: the rows move to the persistent
                        // top and the scratch is released, so the item can
                        // run for every left tuple (a keyed block's rows
                        // are there already).
                        const child = &self.plans.items[source.plan];
                        const before = self.mark();
                        var rows = try self.blockRows(source.plan, ctx);
                        const keyed = child.decor.count != 0 and self.work.cache[source.plan].decor == .built;
                        if (!keyed and !child.carry and !child.locking and child.function == none) {
                            rows = try self.persist(rows, child.width);
                            self.release(before);
                        }
                        self.work.refs[lists + index * 2] = rows.start;
                        self.work.refs[lists + index * 2 + 1] = rows.count;
                    }
                } else if (end == j) {
                    right = try self.leafTuples(p, j, try self.sourceRows(source, outer, false, j, none));
                } else right = try self.joinRange(p, ctx, tuple_rows, outer, j, end);
                const tracks = source.join == .right or source.join == .full;
                if (lateral and tracks) return error.InvalidColumnReference;
                const outer_join = source.join == .left or source.join == .full;
                var matched: u32 = 0;
                if (tracks) {
                    matched = try self.refs(right.count);
                    @memset(self.work.refs[matched..][0..right.count], 0);
                }
                var out: Tuples = .{ .start = @intCast(self.work.ref_low), .count = 0, .width = width };
                for (0..left.count) |li| {
                    var any = false;
                    if (lateral) {
                        const rows: List = .{ .start = self.work.refs[lists + li * 2], .count = self.work.refs[lists + li * 2 + 1] };
                        for (self.handles(rows)) |handle| {
                            try self.session.checkpoint();
                            self.setTuple(p, ctx, tuple_rows, left, li);
                            ctx.tuple[j] = self.rowOf(source, handle, &tuple_rows[j]);
                            if (source.on != none and (try E.truth(ctx, source.on)) != true) continue;
                            any = true;
                            try self.emitPair(&out, left, li, left, null, width);
                            self.work.refs[out.start + (out.count - 1) * width + j] = handle;
                        }
                    } else for (0..right.count) |ri| {
                        try self.session.checkpoint();
                        self.setTuple(p, ctx, tuple_rows, left, li);
                        self.setSlots(p, ctx, tuple_rows, right, ri, j, end);
                        if (source.on != none and (try E.truth(ctx, source.on)) != true) continue;
                        any = true;
                        if (tracks) self.work.refs[matched + ri] = 1;
                        try self.emitPair(&out, left, li, right, ri, j);
                    }
                    if (!any and outer_join) try self.emitPair(&out, left, li, right, null, j);
                }
                if (tracks) for (0..right.count) |ri| {
                    if (self.work.refs[matched + ri] == 0) try self.emitPair(&out, left, null, right, ri, j);
                };
                return out;
            }

            // ---- projection and grouping -------------------------------

            fn projectRow(self: *Query, p: *const B.Plan, ctx: *E.Context, out: *List) Error!void {
                // A grouped select list with set-returning calls (ProjectSet
                // over the groups; composite lane).
                if (p.unnest_column != none) return self.projectSets(p, ctx, out, 0xffffffffffffffff);
                const at = try self.cells(p.width);
                try self.writeProjection(p, ctx, at);
                try self.push(out, at);
            }

            fn writeProjection(self: *Query, p: *const B.Plan, ctx: *E.Context, at: u32) Error!void {
                for (p.targets[0..p.width], 0..) |id, column| {
                    const value:V.Cell = if(p.required[column]) try E.eval(ctx,id) else .null_value;
                    self.work.cells[at + column] = value;
                }
            }

            fn project(self: *Query, p: *const B.Plan, tuples: Tuples, outer: ?*const E.Context) Error!List {
                return self.projectBody(p, tuples, outer) catch |err| self.heldBy(.output, err);
            }

            fn projectBody(self: *Query, p: *const B.Plan, tuples: Tuples, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                // Without sorting, stop once OFFSET + LIMIT rows exist.
                const lazy = p.order_count == 0 and p.distinct == .none;
                const wanted: u64 = if (p.limit > 0xffffffffffffffff - p.offset) 0xffffffffffffffff else p.offset + p.limit;
                for (0..tuples.count) |index| {
                    if (lazy and out.count >= wanted) break;
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    if (p.unnest_column == none) {
                        try self.projectRow(p, &ctx, &out);
                    } else try self.projectSets(p, &ctx, &out, if (lazy) wanted else 0xffffffffffffffff);
                }
                return out;
            }

            /// ProjectSet (B11 wave 5, composite lane; PostgreSQL 10+): every
            /// set-returning call of the select list runs once per input row
            /// and their values are zipped, the longest deciding the row count
            /// and exhausted calls yielding NULL; each output row evaluates the
            /// targets with every call reading its current value. The values
            /// are chained in workspace cells (value, next) so producers may
            /// use the workspace in between.
            fn projectSets(self: *Query, p: *const B.Plan, ctx: *const E.Context, out: *List, wanted: u64) Error!void {
                if (out.count >= wanted) return;
                const Chain = struct { head: u32 = no_cell, tail: u32 = no_cell, length: u64 = 0 };
                const Collector = struct {
                    query: *Query,
                    chain: *Chain,
                    fn row(raw: *anyopaque, cell: *const V.Cell) Error!bool {
                        const state: *@This() = @ptrCast(@alignCast(raw));
                        const query = state.query;
                        const at = try query.cells(2);
                        query.work.cells[at] = cell.*;
                        query.work.cells[at + 1] = .{ .integer = -1 };
                        if (state.chain.tail == no_cell) state.chain.head = at else query.work.cells[state.chain.tail + 1] = .{ .integer = at };
                        state.chain.tail = at;
                        state.chain.length += 1;
                        return true;
                    }
                };
                const count = p.set_call_count;
                var chains: [types.projectionColumns(config)]Chain = undefined;
                var longest: u64 = 0;
                for (p.set_calls[0..count], 0..) |call, index| {
                    chains[index] = .{};
                    var collector: Collector = .{ .query = self, .chain = &chains[index] };
                    try setRows(ctx, call, .{ .context = &collector, .row = Collector.row });
                    longest = @max(longest, chains[index].length);
                }
                var cursors: [types.projectionColumns(config)]u32 = undefined;
                var slots: [types.projectionColumns(config)]E.SetValue = undefined;
                // The current values live in workspace cells (wide cells stay
                // off the stack).
                const current = try self.cells(count);
                for (0..count) |index| {
                    cursors[index] = chains[index].head;
                    slots[index] = .{ .node = p.set_calls[index], .value = &self.work.cells[current + index] };
                }
                var inner = ctx.*;
                inner.set_values = slots[0..count];
                var produced: u64 = 0;
                while (produced < longest and out.count < wanted) : (produced += 1) {
                    try self.session.checkpoint();
                    for (0..count) |index| {
                        if (cursors[index] == no_cell) {
                            self.work.cells[current + index] = .null_value;
                            continue;
                        }
                        self.work.cells[current + index] = self.work.cells[cursors[index]];
                        const next = self.work.cells[cursors[index] + 1].integer;
                        cursors[index] = if (next < 0) no_cell else @intCast(next);
                    }
                    const at = try self.cells(p.width);
                    for (p.targets[0..p.width], 0..) |id, column| {
                        self.work.cells[at + column] = if (!p.required[column]) .null_value else try E.eval(&inner, id);
                    }
                    try self.push(out, at);
                }
            }

            const no_cell: u32 = 0xffffffff;

            /// Keep the selected cells of simple catalog scans. The candidate
            /// view row belongs to the caller and only lives for one sink call.
            fn projectCatalog(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?List {
                if (p.source_count != 1 or p.grouped or p.general_join) return null;
                const view = p.sources[0].view orelse return null;
                if (p.sources[0].sequence != null) return null;
                if (!self.availableAtStage(p.where, 0, true)) return null;
                for (p.targets[0..p.width], 0..) |target, column| {
                    if (!p.required[column]) continue;
                    const kind = self.pool.nodes[target].kind;
                    if (kind != .column and kind != .catalog_tableoid) return null;
                }
                const hook = self.work.views orelse return error.UnsupportedStatement;
                const wanted = if (p.order_count == 0 and p.distinct == .none) p.offset +| p.limit else 0xffffffffffffffff;
                var projection: RowSink.CatalogProjection = .{ .plan = p, .context = self.context(outer), .wanted = wanted };
                var sink: RowSink = .{
                    .query = self,
                    .list = .{ .start = @intCast(self.work.ref_low) },
                    .width = catalog.viewColumns(view).len,
                    .projection = &projection,
                };
                try hook.rows(hook.ptr, view, &sink);
                return try self.finish(p, sink.list);
            }

            const KeySorter = struct {
                query: *const Query,
                base: u32,
                width: u32,
                count: u32,

                pub fn order(self: *const KeySorter, a: u32, b: u32) Error!i8 {
                    try self.query.session.checkpoint();
                    const work = self.query.work;
                    for (0..self.count) |column| {
                        const result = V.compare(&work.cells[self.base + a * self.width + column], &work.cells[self.base + b * self.width + column]);
                        if (result != 0) return result;
                    }
                    return 0;
                }
            };

            fn sameKeys(self: *const Query, base: u32, width: u32, a: u32, b: u32) bool {
                for (0..width) |column| {
                    if (V.compare(&self.work.cells[base + a * width + column], &self.work.cells[base + b * width + column]) != 0) return false;
                }
                return true;
            }

            /// Sort-based grouping: keys are evaluated once per input row,
            /// row indices are merge-sorted by key, and each run of equal keys
            /// (NULLs equal) is one group. Without GROUP BY there is exactly
            /// one group, even over no rows.
            fn group(self: *Query, p: *const B.Plan, tuples: Tuples, outer: ?*const E.Context) Error!List {
                return self.groupBody(p, tuples, outer) catch |err| self.heldBy(.groups, err);
            }

            fn groupBody(self: *Query, p: *const B.Plan, tuples: Tuples, outer: ?*const E.Context) Error!List {
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                const n = tuples.count;
                const key_width: u32 = @intCast(p.key_count);
                const keys = try self.cells(@as(usize, n) * key_width);
                for (0..n) |index| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    for (p.keys[0..p.key_count], 0..) |key, column| self.work.cells[keys + index * key_width + column] = try E.eval(&ctx, key);
                }
                const order = try self.refs(n);
                for (0..n) |index| self.work.refs[order + index] = @intCast(index);
                if (key_width != 0) {
                    const scratch = try self.refs(n);
                    const sorter: KeySorter = .{ .query = self, .base = keys, .width = key_width, .count = key_width };
                    _ = try sort_module.mergeSort(self.work.refs[order..][0..n], self.work.refs[scratch..][0..n], &sorter);
                }
                const lazy = p.order_count == 0 and p.distinct == .none;
                const wanted: u64 = if (p.limit > 0xffffffffffffffff - p.offset) 0xffffffffffffffff else p.offset + p.limit;
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                var first: usize = 0;
                while (first < n or (first == 0 and key_width == 0)) {
                    if (lazy and out.count >= wanted) break;
                    var end = first + 1;
                    if (key_width == 0) {
                        end = n;
                    } else while (end < n and self.sameKeys(keys, key_width, self.work.refs[order + first], self.work.refs[order + end])) end += 1;
                    const group_row = try self.cells(p.key_count + p.agg_count);
                    if (key_width != 0) {
                        const source_row = keys + self.work.refs[order + first] * key_width;
                        for (0..p.key_count) |column| self.work.cells[group_row + column] = self.work.cells[source_row + column];
                    }
                    for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                        self.work.cells[group_row + p.key_count + index] = if(p.aggregate_required[index]) try self.aggregate(p, agg, tuples, order, first, end, outer) else .null_value;
                    }
                    var group_ctx = self.context(outer);
                    group_ctx.tuple[group_relation] = self.row(group_row);
                    if (try keep(&group_ctx, p.having, null)) try self.projectRow(p, &group_ctx, &out);
                    first = end;
                    if (key_width == 0) break;
                }
                return out;
            }

            const Accumulator = struct {
                count: i64 = 0,
                integer: i64 = 0,
                // Workspace Cell slots need not have the native i128 alignment.
                // Declare the actual alignment instead of promising an aligned
                // pointer to borrowed bytes that may only be 8-byte aligned.
                wide: i128 align(@alignOf(V.Cell)) = 0,
                value: V.Cell = .null_value,
                flag: ?bool = null,
                /// AVG(float): PostgreSQL float8_accum's Sx and Sxx.
                sx: f64 = 0,
                sxx: f64 = 0,
            };

            // B11 statistical aggregates reuse these slots, so the state size
            // (and every workspace budget) is unchanged:
            // - regression (Y, X): Sx/Sxx in sx/sxx, Sy in `integer`'s bits,
            //   Syy and Sxy in `wide`'s bits;
            // - integer variance: sum in `wide`, sum of squares as NUMERIC in
            //   `value`; numeric variance: both sums packed in `value`'s text
            //   bytes, `flag` marking a NaN/Infinity input;
            // - float variance: float8_accum's Sx/Sxx in sx/sxx.
            fn sumY(acc: *Accumulator) *f64 {
                return @ptrCast(&acc.integer);
            }

            fn sumsYY(acc: *Accumulator) *[2]f64 {
                return @ptrCast(&acc.wide);
            }

            const numeric_bytes = @sizeOf(numeric_module.Numeric);
            /// Whether NUMERIC variance can pack both sums into one cell.
            const packed_sums = config.text_bytes >= 2 * numeric_bytes;

            fn numericSums(acc: *const Accumulator) [2]numeric_module.Numeric {
                var sums: [2]numeric_module.Numeric = .{ .{}, .{} };
                if (comptime packed_sums) {
                    if (acc.value == .text) @memcpy(@as([*]u8, @ptrCast(&sums))[0 .. 2 * numeric_bytes], acc.value.text.bytes[0 .. 2 * numeric_bytes]);
                }
                return sums;
            }

            fn storeNumericSums(acc: *Accumulator, sums: *const [2]numeric_module.Numeric) void {
                if (comptime packed_sums) {
                    if (acc.value != .text) acc.value = .{ .text = .{ .len = 0 } };
                    @memcpy(acc.value.text.bytes[0 .. 2 * numeric_bytes], @as([*]const u8, @ptrCast(sums))[0 .. 2 * numeric_bytes]);
                }
            }

            /// Accumulators borrow whole Cell slots from the existing workspace.
            /// No second arena, heap, input-sized handle list or per-row Cell
            /// is needed. These reserved bytes are never read as tagged Cells.
            fn accumulatorCells(count: usize) usize {
                return (count * @sizeOf(Accumulator) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
            }

            fn accumulators(self: *Query, at: u32, count: usize) []Accumulator {
                comptime {
                    if (@alignOf(Accumulator) > @alignOf(V.Cell)) @compileError("SQL workspace must align aggregate states");
                }
                const ptr: [*]Accumulator = @ptrCast(@alignCast(&self.work.cells[at]));
                return ptr[0..count];
            }

            fn streamEligible(p: *const B.Plan) bool {
                return streamShape(p, false);
            }

            /// `left`: a LEFT JOIN through a unique key qualifies too. It
            /// also yields one row per fact row, the matching one or
            /// NULLs, and streams row by row (planner lane); the operators
            /// that read a join as an inner one keep to streamEligible.
            fn streamShape(p: *const B.Plan, left: bool) bool {
                if (!p.grouped or p.source_count == 0 or p.sources[0].table == null) return false;
                // Each later input contributes at most one visible row through
                // its unique primary key. Other join shapes retain the general
                // operator; no fanout-sized state is hidden in this path.
                for(p.sources[1..p.source_count]) |source| {
                    if((source.join!=.inner and !(left and source.join==.left)) or source.table==null or source.probe==none) return false;
                }
                // Integral COUNT(DISTINCT) may use exact caller-backed bitmap
                // states. Other types/aggregates keep the general operator.
                for (p.aggs[0..p.agg_count],0..) |agg,index| if (p.aggregate_required[index] and agg.distinct and
                    (agg.kind!=.count or !value_module.integral(agg.arg_ty))) return false;
                // Keep the existing lazy evaluation contract for finite LIMITs.
                if (p.limit != 0xffffffffffffffff and p.order_count == 0 and p.distinct == .none) {
                    if (p.key_count != 0 or (p.limit == 0 and p.offset == 0)) return false;
                }
                return true;
            }

            /// Whether a streamed block joins a later item with LEFT JOIN
            /// (streamShape).
            fn outerStream(p: *const B.Plan) bool {
                for (p.sources[1..p.source_count]) |source| if (source.join == .left) return true;
                return false;
            }

            /// A bound column input can be borrowed for this synchronous step;
            /// no whole tagged union copy is needed to read an integer or key.
            /// Computed/correlated expressions retain the ordinary evaluator.
            fn streamInput(self: *Query, ctx: *E.Context, id: u16, temporary: *V.Cell) Error!*const V.Cell {
                const node = &self.pool.nodes[id];
                if (node.kind == .column and node.level==0 and node.relation==0) return E.columnRef(ctx,node);
                return E.evalRef(ctx,id,temporary);
            }

            // One cache per grouping invocation and session zone. Admission
            // proves that the exact date is the only row-dependent input.
            const DateKeyMemo = struct {
                const Entry = struct { day: i32, len: u8, bytes: [32]u8 };
                const slots = 1024;
                entries: [slots]Entry = undefined,

                fn reset(self: *DateKeyMemo) void {
                    for (&self.entries) |*entry| entry.day = temporal.date_no_begin;
                }

                fn input(self: *DateKeyMemo, ctx: *const E.Context, id: u16, column: *const ast.Node, out: *V.Cell) Error!bool {
                    const date = E.columnRef(ctx, column);
                    if (date.* != .date or !temporal.finiteDate(date.date)) {
                        out.* = try E.eval(ctx, id);
                        return false;
                    }
                    const day = date.date;
                    const bits: u32 = @bitCast(day);
                    const entry = &self.entries[bits & (slots - 1)];
                    if (entry.day == day) {
                        // Charge the function, cast, column and format visits.
                        try ctx.session.checkpoints(4);
                        out.* = .{ .text = .{} };
                        out.text.len = entry.len;
                        @memcpy(out.text.bytes[0..entry.len], entry.bytes[0..entry.len]);
                        return true;
                    }
                    out.* = try E.eval(ctx, id);
                    if (out.* == .text and out.text.len <= entry.bytes.len) {
                        @memcpy(entry.bytes[0..out.text.len], out.text.slice());
                        entry.len = @intCast(out.text.len);
                        entry.day = day;
                    }
                    return false;
                }
            };

            fn dateKeyMemoColumn(self: *const Query, id: u16) ?*const ast.Node {
                const call = &self.pool.nodes[id];
                if (call.kind != .function or call.func != .to_char or call.b == none) return null;
                const cast = &self.pool.nodes[call.b];
                if (cast.kind != .cast or cast.cast_type != .timestamptz or cast.typmod != -1 or cast.a == none or cast.next == none) return null;
                const column = &self.pool.nodes[cast.a];
                const format = &self.pool.nodes[cast.next];
                if (column.kind != .column or column.level != 0 or column.ty != .date) return null;
                if (format.kind != .text_literal or format.ty != .text or format.next != none) return null;
                return column;
            }

            fn caseLabelLiteral(self: *const Query, id: u16) bool {
                if (id == none) return true;
                return switch (self.pool.nodes[id].kind) {
                    .null_literal, .bool_literal, .int_literal, .text_literal => true,
                    else => false,
                };
            }

            /// A searched CASE over one integral fact column and literal
            /// labels can be resolved once per value of its bounded domain.
            fn caseKeyMemoColumn(self: *const Query, id: u16) ?*const ast.Node {
                const expression = &self.pool.nodes[id];
                if (expression.kind != .case_expr or expression.a != none or !self.caseLabelLiteral(expression.c)) return null;
                var key: ?*const ast.Node = null;
                var arm = expression.b;
                while (arm != none) : (arm = self.pool.nodes[arm].next) {
                    const entry = &self.pool.nodes[arm];
                    if (entry.kind != .when_arm or !self.caseLabelLiteral(entry.b)) return null;
                    const condition = &self.pool.nodes[entry.a];
                    if (condition.kind != .binary) return null;
                    switch (condition.op) { .eq, .ne, .le, .lt, .ge, .gt => {}, else => return null }
                    const left = &self.pool.nodes[condition.a];
                    const right = &self.pool.nodes[condition.b];
                    const column = if (left.kind == .column and right.kind == .int_literal) left else
                        if (right.kind == .column and left.kind == .int_literal) right else return null;
                    if (column.level != 0 or column.relation != 0 or !value_module.integral(column.ty)) return null;
                    if (key) |prior| if (prior.column != column.column or prior.ty != column.ty) return null;
                    key = column;
                }
                return key;
            }

            fn addAggregates(self: *Query, p: *const B.Plan, ctx: *E.Context, states: []Accumulator) Error!void {
                for (p.aggs[0..p.agg_count], states,0..) |*agg, *acc,index| {
                    if(!p.aggregate_required[index]) continue;
                    if (agg.filter != none and (try E.truth(ctx, agg.filter)) != true) continue;
                    if (agg.kind == .count_star) {
                        acc.count += 1;
                    } else {
                        var temporary: V.Cell = undefined;
                        const input = try self.streamInput(ctx, agg.arg, &temporary);
                        if (input.* != .null_value) try self.accumulate(agg, acc, input);
                    }
                }
            }

            const DistinctDomain=struct {base:i64=0,span:usize=0,offset:usize=0,words:usize=0};
            const DistinctLayout=struct {
                domains:[config.columns]DistinctDomain=@splat(.{}),words:usize=0,cells:usize=0,active:bool=false,
            };
            fn distinctLayout(self:*const Query,p:*const B.Plan) ?DistinctLayout {
                var layout:DistinctLayout=.{};
                const available=self.work.cell_high-self.work.cell_low;
                for(p.aggs[0..p.agg_count],0..) |agg,i| {
                    if(!p.aggregate_required[i]) continue;
                    if(!agg.distinct) continue;
                    layout.active=true;
                    const node=&self.pool.nodes[agg.arg];
                    if(agg.kind!=.count or node.kind!=.column or node.level!=0 or node.relation>=p.source_count or
                        !value_module.integral(node.ty)) return null;
                    const source=p.sources[node.relation].table orelse return null;
                    const table=&self.tables[source];
                    const bounds=table.integer_bounds[node.column];
                    // Bounds include every inserted version, including aborted
                    // and pending writes, and are never narrowed by reclamation.
                    // They safely enclose old snapshots and own-write values.
                    const span:u128=if(bounds.known) @intCast(@as(i128,bounds.high)-bounds.low+1) else 0;
                    const words=(span+63)/64;
                    const total=@as(u128,layout.words)+words;
                    if(span>@as(u128,~@as(usize,0)) or total*8>@as(u128,available)*@sizeOf(V.Cell)) return null;
                    layout.domains[i]=.{.base=bounds.low,.span=@intCast(span),.offset=layout.words,.words=@intCast(words)};
                    layout.words=@intCast(total);
                }
                layout.cells=@intCast((@as(u128,layout.words)*8+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell));
                return layout;
            }
            fn distinctWords(self:*Query,at:u32,words:usize) []align(@alignOf(V.Cell)) u64 {
                if(words==0) return &.{};
                const data:[*]align(@alignOf(V.Cell)) u64=@ptrCast(&self.work.cells[at]);
                return data[0..words];
            }
            fn addDistinctAggregates(self:*Query,p:*const B.Plan,ctx:*E.Context,states:[]Accumulator,
                layout:*const DistinctLayout,seen:[]align(@alignOf(V.Cell)) u64) Error!void {
                for(p.aggs[0..p.agg_count],states,0..) |*agg,*acc,i| {
                    if(!p.aggregate_required[i]) continue;
                    if(agg.filter!=none and (try E.truth(ctx,agg.filter))!=true) continue;
                    if(agg.kind==.count_star) {acc.count+=1;continue;}
                    var temporary:V.Cell=undefined;
                    const input=try self.streamInput(ctx,agg.arg,&temporary);
                    if(input.*==.null_value) continue;
                    if(agg.distinct) {
                        try self.session.checkpoint();
                        const domain=layout.domains[i];
                        const relative=@as(i128,input.integer)-domain.base;
                        if(relative<0 or relative>=domain.span) return error.WorkspaceCapacity;
                        const bit:usize=@intCast(relative);const mask=@as(u64,1)<<@as(u6,@intCast(bit%64));
                        const word=&seen[domain.offset+bit/64];
                        if(word.*&mask!=0) continue;
                        word.*|=mask;
                    }
                    try self.accumulate(agg,acc,input);
                }
            }

            fn projectGroup(self: *Query, p: *const B.Plan, at: u32, states: []const Accumulator, outer: ?*const E.Context, out: *List) Error!void {
                return self.projectGroupMask(p,at,states,outer,out,0);
            }
            fn projectGroupMask(self:*Query,p:*const B.Plan,at:u32,states:[]const Accumulator,outer:?*const E.Context,out:*List,mask:u64) Error!void {
                for (p.aggs[0..p.agg_count], states, 0..) |*agg, *acc, index| {
                    self.work.cells[at + p.key_count + index] = if(p.aggregate_required[index]) try self.finishAggregate(agg, acc) else .null_value;
                }
                var ctx = self.context(outer);
                ctx.tuple[group_relation] = self.row(at);ctx.grouping_mask=mask;
                if (try keep(&ctx, p.having, null)) {
                    if (self.topGroupRows(p)) |wanted| try self.offerGroupRow(p, &ctx, at, out, wanted) else try self.projectRow(p, &ctx, out);
                }
            }

            // ---- grouped top-N (top_n.sig) --------------------------------

            /// OFFSET + LIMIT when a grouped block's ORDER BY rows can be
            /// kept in a heap instead of projecting and sorting every group;
            /// null when the written operator runs. The answer depends only
            /// on the plan, so the operators that skip their group-key sort
            /// and projectGroupMask always agree.
            fn topGroupRows(self: *const Query, p: *const B.Plan) ?usize {
                _ = self;
                if (!p.grouped or p.correlated or p.key_count == 0 or p.order_count == 0 or p.distinct != .none or p.with_ties or
                    p.unnest_column != none or p.window_count != 0 or p.grouping_sets != none or p.rollup or p.limit == 0) return null;
                const wanted = p.offset +| p.limit;
                if (wanted > top_n.group_capacity) return null;
                // DISTINCT aggregates may be completed late on the result
                // rows (completeLateDistinct), which needs stable handles.
                for (p.aggs[0..p.agg_count], 0..) |agg, index| if (p.aggregate_required[index] and agg.distinct) return null;
                return @intCast(wanted);
            }

            const TopGroupSorter = top_n.TieBroken(RowSorter, V.Cell, V.compare);

            fn topGroupSorter(self: *const Query, p: *const B.Plan) TopGroupSorter {
                return .{ .base = .{ .query = self, .keys = &p.order, .key_count = p.order_count },
                    .cells = self.cellBase(), .tie_column = p.width, .tie_width = p.key_count };
            }

            /// Projects group `record` (HAVING passed) into the spare row of
            /// heap list `out`, its key cells after the projection, and
            /// offers it. The heap's refs and the spare are taken on the
            /// first row; the list never grows past `wanted` handles.
            fn offerGroupRow(self: *Query, p: *const B.Plan, ctx: *E.Context, record: u32, out: *List, wanted: usize) Error!void {
                const stride = p.width + p.key_count;
                if (out.heap_spare == absent) {
                    if (out.count != 0) return error.InternalError;
                    out.start = try self.refs(wanted);
                    out.heap_spare = try self.cells(stride);
                }
                const candidate = out.heap_spare;
                try self.writeProjection(p, ctx, candidate);
                for (0..p.key_count) |column| self.work.cells[candidate + p.width + column] = self.work.cells[record + column];
                var used: usize = out.count;
                const full = used == wanted;
                const sorter = self.topGroupSorter(p);
                const free = try top_n.offer(self.work.refs[out.start..][0..wanted], &used, candidate, &sorter);
                out.count = @intCast(used);
                out.heap_spare = if (full) free else try self.cells(stride);
                self.work.stream_stats.top_group_offers += 1;
            }

            /// The kept rows of a heap list in ORDER BY order, ties in
            /// group-key order: what the full stable sort would yield first.
            fn sortTopGroups(self: *Query, p: *const B.Plan, list: List) Error!void {
                self.work.stream_stats.top_group_plans += 1;
                if (list.count < 2) return;
                const at = self.mark();
                defer self.release(at);
                const scratch = self.refs(list.count) catch |err| return self.heldBy(.order, err);
                const sorter = self.topGroupSorter(p);
                try top_n.sortKept(self.handles(list), self.work.refs[scratch..][0..list.count], &sorter);
            }

            const GroupSorter = struct {
                query: *const Query,
                width: usize,
                pub fn order(self: *const GroupSorter, a: u32, b: u32) Error!i8 {
                    try self.query.session.checkpoint();
                    for (0..self.width) |column| {
                        const compared = V.compare(&self.query.work.cells[a + column], &self.query.work.cells[b + column]);
                        if (compared != 0) return compared;
                    }
                    return 0;
                }
            };

            /// Every eligible aggregate can use exact published metadata.
            /// No computed/filter/distinct input is skipped. The caller proves
            /// this transaction has no writes; CSN protects pinned snapshots.
            fn summaryEligible(self: *const Query, p: *const B.Plan, table: *const S.Table) bool {
                return p.source_count == 1 and self.summaryInputsEligible(p, table) and self.factPredicateProven(p.where, table);
            }

            fn summaryInputsEligible(self: *const Query, p: *const B.Plan, table: *const S.Table) bool {
                if (!self.committed_only or !table.summary.valid or table.summary.csn > self.snap.csn) return false;
                for (p.aggs[0..p.agg_count],0..) |agg,index| {
                    if(!p.aggregate_required[index]) continue;
                    if (agg.distinct or agg.filter != none) return false;
                    if (agg.kind == .count_star) continue;
                    if (agg.kind != .count and !((agg.kind == .sum or agg.kind == .avg) and value_module.integral(agg.arg_ty))) return false;
                    // A legacy int8 -> int8 SUM must preserve prefix-overflow
                    // errors, even if cancellation makes the final total fit.
                    if (agg.kind == .sum and agg.ty == .int8 and agg.arg_ty == .int8) return false;
                    const node = &self.pool.nodes[agg.arg];
                    if (node.kind != .column or node.level != 0 or node.relation != 0) return false;
                }
                return true;
            }

            /// An integer predicate on one column keeps or rejects each
            /// group of that column in full. Fold the published group totals
            /// for exactly the groups that satisfy the conjunction.
            noinline fn filteredSummary(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table) Error!?List {
                if (comptime config.summary_groups == 0) return null;
                if (p.source_count != 1 or p.where == none or p.key_count != 0 or !self.summaryInputsEligible(p, table)) return null;
                var predicates: [config.predicates]CompactPredicate = undefined;
                var used: usize = 0;
                if (!compactPredicates(self.pool, p.where, table, &predicates, &used, self.session) or used == 0) return null;
                const key_column = predicates[0].column;
                if (!keyColumn(table, key_column)) return null;
                for (predicates[1..used]) |predicate| if (predicate.column != key_column) return null;
                const rollup = &table.rollups[key_column];
                if (!rollup.valid) return null;

                var rows: i64 = 0;
                var columns: [config.columns]S.ColumnSummary = @splat(.{});
                for (rollup.groups[0..rollup.used]) |*entry| {
                    try self.session.checkpoint();
                    if (entry.rows == 0 or entry.key != .integer) continue;
                    for (predicates[0..used]) |predicate| {
                        if (!compactValueKeeps(entry.key.integer, predicate)) break;
                    } else {
                        rows += entry.rows;
                        for (columns[0..table.column_count], entry.columns[0..table.column_count]) |*column, part| {
                            column.nonnull += part.nonnull;
                            column.total += part.total;
                        }
                    }
                }
                var states: [config.columns]Accumulator = undefined;
                try self.summaryStates(p, &columns, rows, states[0..p.agg_count]);
                var out: List = .{};
                const at = try self.cells(p.agg_count);
                try self.projectGroup(p, at, states[0..p.agg_count], outer, &out);
                self.work.stream_stats.summary_plans += 1;
                self.work.stream_stats.summary_rows += @intCast(rows);
                self.work.stream_stats.groups += 1;
                self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, p.agg_count);
                return try self.finish(p, out);
            }

            fn summaryStates(self: *Query, p: *const B.Plan, columns: *const [config.columns]S.ColumnSummary, rows: i64, states: []Accumulator) Error!void {
                // The native SB0 backend cannot lower a bulk fill of wide states.
                for (states) |*state| state.* = .{};
                try self.addSummaryStates(p, columns, rows, states);
            }

            fn addSummaryStates(self: *Query, p: *const B.Plan, columns: *const [config.columns]S.ColumnSummary, rows: i64, states: []Accumulator) Error!void {
                for (p.aggs[0..p.agg_count], states,0..) |agg, *state,index| {
                    try self.session.checkpoint();
                    if(!p.aggregate_required[index]) continue;
                    if (agg.kind == .count_star) { state.count += rows; continue; }
                    const column = &columns[self.pool.nodes[agg.arg].column];
                    state.count += column.nonnull;
                    state.wide += column.total;
                    if (agg.kind == .sum and agg.ty == .int8) state.integer = @intCast(state.wide);
                }
            }

            /// Join each exact fact-key group to its visible dimension rows
            /// once. All fact rows in that group see the same dimension keys
            /// and contribute their stored aggregate states as a unit.
            noinline fn joinedSummary(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?List {
                if (comptime config.summary_groups == 0 or config.relations < 2) return null;
                if (outer != null or p.correlated or p.key_count == 0 or p.agg_count == 0 or !streamEligible(p) or
                    !self.repeatable() or self.collectingPlan(p)) return null;
                for (p.sources[0..p.source_count]) |source| {
                    if (source.sample_method != 0 or source.lateral or source.expansion or source.group_end != none or source.key != none) return null;
                }
                const fact = &self.tables[p.sources[0].table.?];
                if (!self.summaryInputsEligible(p, fact) or !self.factPredicateProven(p.where, fact)) return null;
                const key = self.pool.nodes[p.sources[1].probe];
                if (key.kind != .column or key.level != 0 or key.relation != 0 or !keyColumn(fact, key.column)) return null;
                const rollup = &fact.rollups[key.column];
                if (!rollup.valid) return null;
                for (p.sources[1..p.source_count], 1..) |source, stage| {
                    const dimension = &self.tables[source.table.?];
                    const primary = dimension.primary_column orelse return null;
                    const probe = self.pool.nodes[source.probe];
                    if (probe.kind != .column or probe.level != 0 or probe.relation >= stage or
                        (probe.relation == 0 and probe.column != key.column) or !keyColumn(dimension, primary) or
                        !keyColumn(&self.tables[p.sources[probe.relation].table.?], probe.column) or
                        !self.onIsProbe(source, primary, stage)) return null;
                }
                for (p.keys[0..p.key_count]) |id| {
                    const group_key = self.pool.nodes[id];
                    if (group_key.kind != .column or group_key.level != 0 or group_key.relation == 0 or group_key.relation >= p.source_count or
                        !S.summaryKeyType(self.tables[p.sources[group_key.relation].table.?].columns[group_key.column].data_type)) return null;
                }

                var ctx = self.context(outer);
                ctx.row = null;
                var scratch: [2]S.VersionRowScratch = undefined;
                var groups = try self.groupsOpen(p, rollup.used);
                var rows: usize = 0;
                entries: for (rollup.groups[0..rollup.used]) |*entry| {
                    try self.session.checkpoint();
                    if (entry.rows == 0 or entry.key != .integer) continue;
                    for (p.sources[1..p.source_count], 1..) |source, stage| {
                        const dimension = &self.tables[source.table.?];
                        const probe = self.pool.nodes[source.probe];
                        var value: V.Cell = undefined;
                        const cell = if (probe.relation == 0) &entry.key else try E.evalRef(&ctx, source.probe, &value);
                        if (cell.* == .null_value) continue :entries;
                        const version = S.lookupVersionAt(dimension, cell, self.snap) orelse continue :entries;
                        ctx.tuple[stage] = S.borrowVersionRow(dimension, version, &scratch[stage - 1]);
                    }
                    const states = try self.groupStates(p, &ctx, &groups);
                    try self.addSummaryStates(p, &entry.columns, entry.rows, states);
                    rows += @intCast(entry.rows);
                }
                const result = try self.finish(p, try self.groupsRows(p, &groups, outer));
                self.work.stream_stats.summary_plans += 1;
                self.work.stream_stats.summary_rows += rows;
                self.work.stream_stats.groups += groups.count;
                return result;
            }

            const RollupSorter = struct {
                rollup: *const S.Rollup,
                session: *const value_module.Session,
                pub fn order(self: *const RollupSorter, a: u32, b: u32) Error!i8 {
                    try self.session.checkpoint();
                    const left = &self.rollup.groups[a];
                    const right = &self.rollup.groups[b];
                    return V.compare(&left.key, &right.key);
                }
            };

            fn rollupGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table, rollup: *const S.Rollup) Error!List {
                var out: List = .{};
                var groups: usize = 0;
                for (rollup.groups[0..rollup.used]) |*entry| if (entry.rows != 0) { groups += 1; };
                self.work.stream_stats.summary_plans += 1;
                self.work.stream_stats.summary_rows += @intCast(table.summary.rows);
                if (groups == 0) return self.finish(p, out);
                const order = try self.refs(groups);
                const scratch = try self.refs(groups);
                var used: usize = 0;
                for (rollup.groups[0..rollup.used], 0..) |*entry, i| if (entry.rows != 0) {
                    self.work.refs[order + used] = @intCast(i);
                    used += 1;
                };
                const sorter: RollupSorter = .{ .rollup = rollup, .session = self.session };
                _ = try sort_module.mergeSort(self.work.refs[order..][0..groups], self.work.refs[scratch..][0..groups], &sorter);
                var states: [config.columns]Accumulator = undefined;
                for (self.work.refs[order..][0..groups]) |index| {
                    const entry = &rollup.groups[index];
                    const at = try self.cells(1 + p.agg_count);
                    self.work.cells[at] = entry.key;
                    try self.summaryStates(p, &entry.columns, entry.rows, states[0..p.agg_count]);
                    try self.projectGroup(p, at, states[0..p.agg_count], outer, &out);
                }
                self.work.stream_stats.groups += groups;
                self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, groups * (1 + p.agg_count));
                self.work.stream_stats.scratch_refs = @max(self.work.stream_stats.scratch_refs, groups * 2);
                return self.finish(p, out);
            }

            const Transition = struct {
                kind: enum { count_star, count, sum_integer, sum_wide },
                column: u16 = 0,
            };

            fn allAggregatesRequired(p:*const B.Plan) bool {
                for(p.aggregate_required[0..p.agg_count]) |required| if(!required) return false;
                return true;
            }
            fn prepareTransitions(self: *const Query, p: *const B.Plan, output: []Transition) bool {
                return self.prepareTransitionsMode(p,output,false,false);
            }
            fn prepareTransitionsMode(self:*const Query,p:*const B.Plan,output:[]Transition,allow_distinct:bool,count_presence_helper:bool) bool {
                // Specialized channels retain all-state layouts until partial
                // transitions are proved; the generic streaming path handles them.
                for (p.aggs[0..p.agg_count], output,0..) |agg, *item,index| {
                    // A fused producer may need its pure COUNT(*) as an internal
                    // group-presence channel. It has no argument/filter/effects;
                    // bounded row identifiers keep its count representable.
                    if(!p.aggregate_required[index] and !(count_presence_helper and agg.kind==.count_star and agg.filter==none and !agg.distinct)) return false;
                    if (agg.filter!=none or (agg.distinct and (!allow_distinct or agg.kind!=.count or !value_module.integral(agg.arg_ty)))) return false;
                    if (agg.kind == .count_star) { item.* = .{ .kind = .count_star }; continue; }
                    if (agg.kind != .count and !((agg.kind == .sum or agg.kind == .avg) and value_module.integral(agg.arg_ty))) return false;
                    const node = &self.pool.nodes[agg.arg];
                    if (node.kind != .column or node.level != 0 or node.relation != 0) return false;
                    item.* = .{ .column = node.column, .kind = if (agg.kind == .count) .count else if (agg.kind == .sum and agg.ty == .int8) .sum_integer else .sum_wide };
                }
                return true;
            }

            inline fn addTransitions(transitions: []const Transition, states: []Accumulator, source_cells: *const [config.columns]V.Cell) Error!void {
                for (transitions, states) |item, *state| {
                    if (item.kind == .count_star) { state.count += 1; continue; }
                    const value = &source_cells[item.column];
                    if (value.* == .null_value) continue;
                    state.count += 1;
                    switch (item.kind) {
                        .count => {},
                        .sum_integer => {
                            const sum = @addWithOverflow(state.integer, value.integer);
                            if (sum[1] != 0) return error.IntegerOverflow;
                            state.integer = sum[0];
                        },
                        .sum_wide => state.wide += value.integer,
                        .count_star => unreachable,
                    }
                }
            }

            const DenseDomain = struct { column: u16, base: i64, span: usize };
            fn denseDomain(self: *const Query, p: *const B.Plan, table: *const S.Table, bucket_budget: usize) ?DenseDomain {
                if (p.key_count != 1) return null;
                const key = &self.pool.nodes[p.keys[0]];
                if (key.kind != .column or key.level != 0 or key.relation != 0 or !value_module.integral(key.ty)) return null;
                const bounds = table.integer_bounds[key.column];
                if (!bounds.known) return null;
                const span = @as(i128, bounds.high) - bounds.low + 1;
                // This is an optimization budget, not a SQL cardinality limit.
                // Wider domains keep the collision-safe hash/sort paths.
                if (span > 4096 or span + 1 > bucket_budget) return null;
                return .{ .column = key.column, .base = bounds.low, .span = @intCast(span) };
            }

            noinline fn denseGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table, domain: DenseDomain, capacity: usize, record_cells: usize) Error!List {
                var ctx = self.context(outer);
                var out: List = .{};
                var groups: usize = 0;
                var buckets: u32 = undefined;
                var tickets: u32 = undefined;
                var transitions: [config.columns]Transition = undefined;
                const prepared = self.prepareTransitions(p, transitions[0..p.agg_count]);
                var version_row: S.VersionRowScratch = undefined;
                for (0..table.row_high) |slot| {
                    try self.session.checkpoint();
                    const version = S.visibleAt(table, slot, self.snap) orelse continue;
                    self.work.stream_stats.rows += 1;
                    const source_cells = S.borrowVersionRow(table, version, &version_row);
                    ctx.tuple[0] = source_cells;
                    if (!try keep(&ctx, p.where, null)) continue;
                    if (groups == 0) {
                        if (capacity == 0) return error.WorkspaceCapacity;
                        buckets = try self.refs(domain.span + 1);
                        @memset(self.work.refs[buckets..][0..domain.span + 1], absent);
                        tickets = try self.refs(capacity);
                    }
                    const key = &source_cells[domain.column];
                    const bucket: usize = if (key.* == .null_value) domain.span else @intCast(@as(i128, key.integer) - domain.base);
                    self.work.stream_stats.probes += 1;
                    var at = self.work.refs[buckets + bucket];
                    if (at == absent) {
                        if (groups == capacity) return error.WorkspaceCapacity;
                        at = try self.cells(record_cells);
                        self.work.cells[at] = key.*;
                        for (self.accumulators(at + @as(u32, @intCast(1 + p.agg_count)), p.agg_count)) |*state| state.* = .{};
                        self.work.refs[tickets + groups] = at;
                        self.work.refs[buckets + bucket] = at;
                        groups += 1;
                    }
                    const states = self.accumulators(at + @as(u32, @intCast(1 + p.agg_count)), p.agg_count);
                    if (prepared) try addTransitions(transitions[0..p.agg_count], states, source_cells) else try self.addAggregates(p, &ctx, states);
                }
                self.work.stream_stats.dense_plans += 1;
                if (groups == 0) return self.finish(p, out);
                const scratch = try self.refs(groups);
                const sorter: GroupSorter = .{ .query = self, .width = 1 };
                if (self.topGroupRows(p) == null) _ = try sort_module.mergeSort(self.work.refs[tickets..][0..groups], self.work.refs[scratch..][0..groups], &sorter);
                for (self.work.refs[tickets..][0..groups]) |at|
                    try self.projectGroup(p, at, self.accumulators(at + @as(u32, @intCast(1 + p.agg_count)), p.agg_count), outer, &out);
                self.work.stream_stats.groups += groups;
                self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, groups * record_cells);
                self.work.stream_stats.scratch_refs = @max(self.work.stream_stats.scratch_refs, domain.span + 1 + capacity + groups);
                return self.finish(p, out);
            }

            /// `presence`: consult the block presence filter first (equality
            /// only). Scans turn it off for a predicate whose filter rarely
            /// rejects a block: the check then only costs its own reads.
            /// A list predicate (`list_count != 0`): `column IN (items)` with
            /// op .eq, `column NOT IN (items)` with op .ne; the items are int
            /// literals linked by `next` from `list_head` in `pool`, and a NULL
            /// column value keeps no row either way. `value` is the first item.
            const CompactPredicate = struct { column: u16, op: ast.Op, value: i64, nonnull: bool, presence: bool = true,
                list_head: u16 = 0, list_count: u8 = 0, pool: ?*const Ast.Pool = null, membership: ?[]const u64 = null,
                /// The table a membership's keys were selected from, if single.
                dimension: ?*const S.Table = null };
            /// Longer IN lists keep expression evaluation (the binder's index list capacity).
            const max_list_items = 16;

            /// An integer list predicate's items contain `value`.
            fn listHas(pool: *const Ast.Pool, head: u16, count: u8, value: i128) bool {
                var item = head;
                for (0..count) |_| {
                    const node = &pool.nodes[item];
                    if (node.integer == value) return true;
                    item = node.next;
                }
                return false;
            }

            /// An integer operand known for this execution: an int literal, or a
            /// prepared-statement parameter whose bound value is an integer.
            /// Anything else (NULL, other types, casts) keeps evaluation.
            fn integerOperand(node: *const ast.Node, session: ?*const value_module.Session) ?i64 {
                if (node.kind == .int_literal) return node.integer;
                if (node.kind != .param) return null;
                const active = session orelse return null;
                const raw = active.params orelse return null;
                if (node.integer < 1 or node.integer > config.statement_parameters) return null;
                const values: *const [config.statement_parameters]V.Cell = @ptrCast(@alignCast(raw));
                const cell = values[@intCast(node.integer - 1)];
                return if (cell == .integer) cell.integer else null;
            }

            /// Items of an integer IN list over a level-0 integral column of
            /// the scanned relation, or null when the list does not qualify.
            fn integerList(pool: *const Ast.Pool, node: *const ast.Node) ?u8 {
                const column = &pool.nodes[node.a];
                if (column.kind != .column or column.level != 0 or column.relation != 0 or !value_module.integral(column.ty)) return null;
                var count: usize = 0;
                var item = node.b;
                while (item != none) : (item = pool.nodes[item].next) {
                    if (pool.nodes[item].kind != .int_literal) return null;
                    count += 1;
                    if (count > max_list_items) return null;
                }
                return if (count == 0) null else @intCast(count);
            }

            /// Presence rejections per predicate over the first blocks of a scan.
            const PresenceProbe = struct {
                checked: [config.predicates]u16 = @splat(0),
                rejected: [config.predicates]u16 = @splat(0),
                const window = 64;
                /// After `window` checks, keep the filter only if it rejected at
                /// least one block in eight.
                fn note(probe: *PresenceProbe, predicates: []CompactPredicate, index: usize, rejected: bool) void {
                    if (!predicates[index].presence or predicates[index].op != .eq) return;
                    probe.checked[index] += 1;
                    probe.rejected[index] += @intFromBool(rejected);
                    if (probe.checked[index] == window and probe.rejected[index] * 8 < window) predicates[index].presence = false;
                }
            };
            fn compactPredicates(pool: *const Ast.Pool, id: u16, table: *const S.Table, out: []CompactPredicate, used: *usize, session: ?*const value_module.Session) bool {
                if (id == none) return true;
                const node = &pool.nodes[id];
                if (node.kind == .and_op) return compactPredicates(pool, node.a, table, out, used, session) and compactPredicates(pool, node.b, table, out, used, session);
                if (used.* == out.len) return false;
                if (node.kind == .in_list) {
                    // x IN (k1, ...) and x NOT IN (k1, ...) over int literals: an
                    // OR of equality masks, or an AND of inequality masks.
                    const count = integerList(pool, node) orelse return false;
                    const column = &pool.nodes[node.a];
                    out[used.*] = .{ .column = column.column, .op = if (node.negated) .ne else .eq, .value = pool.nodes[node.b].integer,
                        .nonnull = table.summary.columns[column.column].nonnull == table.summary.rows,
                        .list_head = node.b, .list_count = count, .pool = pool };
                    used.* += 1;
                    return true;
                }
                if (node.kind != .binary) return false;
                switch (node.op) { .eq, .ne, .lt, .le, .gt, .ge => {}, else => return false }
                var a = &pool.nodes[node.a];
                var b = &pool.nodes[node.b];
                var op = node.op;
                if (b.kind == .column and (a.kind == .int_literal or a.kind == .param)) {
                    const temp = a; a = b; b = temp;
                    op = switch (op) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => op };
                }
                // Computed, volatile, nullable literal and correlated inputs
                // retain expression evaluation and its normal error behavior.
                if (a.kind != .column or a.level != 0 or a.relation != 0 or !value_module.integral(a.ty)) return false;
                const literal = integerOperand(b, session) orelse return false;
                out[used.*] = .{ .column = a.column, .op = op, .value = literal,
                    .nonnull = table.summary.columns[a.column].nonnull == table.summary.rows };
                used.* += 1;
                return true;
            }

            /// An integer comparison over a committed, non-null fact column
            /// is true for every visible row if its conservative bounds prove it.
            /// Pending writes, older snapshots and possibly raising expressions
            /// retain the original predicate and its three-valued semantics.
            fn factPredicateProven(self: *const Query, id: u16, table: *const S.Table) bool {
                if (id == none) return true;
                return self.committed_only and committedPredicateProven(self.pool, id, table, self.snap, self.session);
            }

            pub fn committedPredicateProven(pool: *const Ast.Pool, id: u16, table: *const S.Table,
                snapshot: storage.Snapshot, session: *const value_module.Session) bool {
                if (id == none) return true;
                if (!table.summary.valid or table.summary.csn > snapshot.csn) return false;
                const node = &pool.nodes[id];
                if (node.kind == .and_op) return committedPredicateProven(pool, node.a, table, snapshot, session) and
                    committedPredicateProven(pool, node.b, table, snapshot, session);
                if (node.kind != .binary) return false;
                var leaf: [1]CompactPredicate = undefined;
                var count: usize = 0;
                if (!compactPredicates(pool, id, table, &leaf, &count, session) or !leaf[0].nonnull) return false;
                const predicate = leaf[0];
                const bounds = table.integer_bounds[predicate.column];
                if (!bounds.known) return false;
                return switch (predicate.op) {
                    .eq => bounds.low == predicate.value and bounds.high == predicate.value,
                    .ne => predicate.value < bounds.low or predicate.value > bounds.high,
                    .lt => bounds.high < predicate.value,
                    .le => bounds.high <= predicate.value,
                    .gt => bounds.low > predicate.value,
                    .ge => bounds.low >= predicate.value,
                    else => false,
                };
            }

            inline fn compactKeep(table: *const S.Table, slot: usize, predicates: []const CompactPredicate) bool {
                for (predicates) |predicate| {
                    if (!predicate.nonnull and table.scan_nonnull[slot] & (@as(u64, 1) << @intCast(predicate.column)) == 0) return false;
                    if (!compactValueKeeps(S.scanValue(table, predicate.column, slot), predicate)) return false;
                }
                return true;
            }

            inline fn compactValueKeeps(value: i64, predicate: CompactPredicate) bool {
                if (predicate.list_count != 0)
                    return listHas(predicate.pool.?, predicate.list_head, predicate.list_count, value) == (predicate.op == .eq);
                return switch (predicate.op) {
                    .eq => value == predicate.value, .ne => value != predicate.value,
                    .lt => value < predicate.value, .le => value <= predicate.value,
                    .gt => value > predicate.value, .ge => value >= predicate.value,
                    else => unreachable,
                };
            }

            fn liveMask(table:*const S.Table,start:usize,count:usize,dense:bool) u64 {
                if(dense) return if(count==64) ~@as(u64,0) else (@as(u64,1)<<@intCast(count))-1;
                var mask:u64=0;var i:usize=0;
                if(comptime builtin.zig_backend==.stage2_llvm) {
                    const zero:@Vector(8,u8)=@splat(0);
                    while(i+8<=count):(i+=8) {
                        const flags:@Vector(8,u8)=table.scan_live[start+i..][0..8].*;
                        var bits:u8=@bitCast(flags!=zero);
                        if(comptime builtin.cpu.arch.endian()==.big) bits=@bitReverse(bits);
                        mask|=@as(u64,bits)<<@intCast(i);
                    }
                }
                while(i<count):(i+=1) mask|=@as(u64,@intFromBool(table.scan_live[start+i]!=0))<<@intCast(i);
                return mask;
            }

            /// A comparison of a narrow column's stored offsets: `none`/`all`
            /// when the literal lies outside the column's range.
            const OffsetTest = struct { outcome: enum { none, all, compare }, op: ast.Op, offset: u64 };

            /// Rewrites `value op literal` as `offset op' k` for a narrow column
            /// (value = base + offset, offset in [0, cap]). Raw columns keep it.
            fn offsetTest(column: S.ScanColumn, op: ast.Op, literal: i64) OffsetTest {
                if (column.width >= 8) return .{ .outcome = .compare, .op = op, .offset = @bitCast(literal) };
                const cap: i128 = S.widthCap(column.width);
                const k = @as(i128, literal) - column.base;
                const below = k < 0;
                const above = k > cap;
                const at: u64 = if (below or above) 0 else @intCast(k);
                return switch (op) {
                    .eq => if (below or above) .{ .outcome = .none, .op = op, .offset = 0 } else .{ .outcome = .compare, .op = op, .offset = at },
                    .ne => if (below or above) .{ .outcome = .all, .op = op, .offset = 0 } else .{ .outcome = .compare, .op = op, .offset = at },
                    .lt => if (k <= 0) .{ .outcome = .none, .op = op, .offset = 0 } else if (above) .{ .outcome = .all, .op = op, .offset = 0 } else .{ .outcome = .compare, .op = op, .offset = at },
                    .le => if (below) .{ .outcome = .none, .op = op, .offset = 0 } else if (k >= cap) .{ .outcome = .all, .op = op, .offset = 0 } else .{ .outcome = .compare, .op = op, .offset = at },
                    .gt => if (below) .{ .outcome = .all, .op = op, .offset = 0 } else if (k >= cap) .{ .outcome = .none, .op = op, .offset = 0 } else .{ .outcome = .compare, .op = op, .offset = at },
                    .ge => if (k <= 0) .{ .outcome = .all, .op = op, .offset = 0 } else if (above) .{ .outcome = .none, .op = op, .offset = 0 } else .{ .outcome = .compare, .op = op, .offset = at },
                    else => unreachable,
                };
            }

            /// Bit i set when stored element `start + i` of `values` passes
            /// `op k`, for `count` <= 64 elements. Vector code on LLVM; the
            /// scalar loop elsewhere and for the tail.
            inline fn offsetMask(comptime T: type, comptime op: ast.Op, values: [*]const T, start: usize, count: usize, k: T) u64 {
                var mask: u64 = 0;
                var i: usize = 0;
                if (comptime builtin.zig_backend == .stage2_llvm) {
                    const lanes = 64 / @sizeOf(T);
                    const Bits = switch (lanes) { 64 => u64, 32 => u32, 16 => u16, 8 => u8, else => unreachable };
                    const rhs: @Vector(lanes, T) = @splat(k);
                    while (i + lanes <= count) : (i += lanes) {
                        const chunk: @Vector(lanes, T) = values[start + i ..][0..lanes].*;
                        const matched = switch (op) {
                            .eq => chunk == rhs, .ne => chunk != rhs,
                            .lt => chunk < rhs, .le => chunk <= rhs,
                            .gt => chunk > rhs, .ge => chunk >= rhs,
                            else => unreachable,
                        };
                        var bits: Bits = @bitCast(matched);
                        if (comptime builtin.cpu.arch.endian() == .big) bits = @bitReverse(bits);
                        mask |= @as(u64, bits) << @intCast(i);
                    }
                }
                while (i < count) : (i += 1) {
                    const value = values[start + i];
                    const matched = switch (op) {
                        .eq => value == k, .ne => value != k,
                        .lt => value < k, .le => value <= k,
                        .gt => value > k, .ge => value >= k,
                        else => unreachable,
                    };
                    mask |= @as(u64, @intFromBool(matched)) << @intCast(i);
                }
                return mask;
            }

            fn nonnullMask(table: *const S.Table, start: usize, count: usize, column: usize) u64 {
                var mask: u64 = 0;
                const bit = @as(u64, 1) << @intCast(column);
                for (0..count) |i| mask |= @as(u64, @intFromBool(table.scan_nonnull[start + i] & bit != 0)) << @intCast(i);
                return mask;
            }

            fn comparisonMask(comptime op: ast.Op, table: *const S.Table, start: usize, count: usize, predicate: CompactPredicate, rejected: ?*usize) u64 {
                if(comptime S.presence_enabled and op==.eq) if(predicate.presence and !S.blockMayContain(table,predicate.column,start,count,predicate.value)) {
                    if(rejected) |value| value.*+=1;
                    return 0;
                };
                const column = S.scanColumn(table, predicate.column);
                const valid: u64 = if (predicate.nonnull) (if (count == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(count)) - 1)
                    else nonnullMask(table, start, count, predicate.column);
                const t = offsetTest(column, op, predicate.value);
                return valid & switch (t.outcome) {
                    .none => 0,
                    .all => ~@as(u64, 0),
                    .compare => switch (column.width) {
                        1 => offsetMask(u8, op, column.bytes, start, count, @intCast(t.offset)),
                        2 => offsetMask(u16, op, column.wide16(), start, count, @intCast(t.offset)),
                        4 => offsetMask(u32, op, column.wide32(), start, count, @intCast(t.offset)),
                        else => offsetMask(i64, op, column.raw(), start, count, @bitCast(t.offset)),
                    },
                };
            }

            /// The rows of a 64-slot block that pass `predicate`.
            /// `rejected` counts blocks the presence filter rejects.
            fn predicateMask(table: *const S.Table, start: usize, count: usize, predicate: CompactPredicate, rejected: ?*usize) u64 {
                if (predicate.list_count != 0) return listMask(table, start, count, predicate, rejected);
                return switch (predicate.op) {
                    .eq => comparisonMask(.eq, table, start, count, predicate, rejected),
                    .ne => comparisonMask(.ne, table, start, count, predicate, rejected),
                    .lt => comparisonMask(.lt, table, start, count, predicate, rejected),
                    .le => comparisonMask(.le, table, start, count, predicate, rejected),
                    .gt => comparisonMask(.gt, table, start, count, predicate, rejected),
                    .ge => comparisonMask(.ge, table, start, count, predicate, rejected),
                    else => unreachable,
                };
            }

            /// IN: the OR of each item's equality mask; NOT IN: the AND of each
            /// item's inequality mask. Every item mask already excludes NULL
            /// column values. An IN list consults the block presence filter
            /// once for all its items.
            fn listMask(table: *const S.Table, start: usize, count: usize, predicate: CompactPredicate, rejected: ?*usize) u64 {
                const pool = predicate.pool.?;
                const in_list = predicate.op == .eq;
                if (comptime S.presence_enabled) if (in_list and predicate.presence) {
                    var item = predicate.list_head;
                    const may_contain = for (0..predicate.list_count) |_| {
                        if (S.blockMayContain(table, predicate.column, start, count, pool.nodes[item].integer)) break true;
                        item = pool.nodes[item].next;
                    } else false;
                    if (!may_contain) {
                        if (rejected) |value| value.* += 1;
                        return 0;
                    }
                };
                var single = predicate;
                single.list_count = 0;
                single.presence = false;
                var mask: u64 = if (in_list) 0 else ~@as(u64, 0);
                var item = predicate.list_head;
                for (0..predicate.list_count) |_| {
                    single.value = pool.nodes[item].integer;
                    if (in_list) mask |= comparisonMask(.eq, table, start, count, single, null) else mask &= comparisonMask(.ne, table, start, count, single, null);
                    item = pool.nodes[item].next;
                }
                return mask;
            }

            fn sparseComparisonMask(table: *const S.Table, start: usize, selected_mask: u64, predicate: CompactPredicate) u64 {
                if (predicate.list_count == 0) {
                    // One offset test for the block; each selected row reads
                    // its stored offset at the column's width.
                    const column = S.scanColumn(table, predicate.column);
                    var eligible = selected_mask;
                    if (!predicate.nonnull) {
                        const bit = @as(u64, 1) << @intCast(predicate.column);
                        var remaining = selected_mask;
                        while (remaining != 0) {
                            const index = @ctz(remaining);
                            remaining &= remaining - 1;
                            if (table.scan_nonnull[start + index] & bit == 0) eligible &= ~(@as(u64, 1) << @intCast(index));
                        }
                    }
                    const t = offsetTest(column, predicate.op, predicate.value);
                    switch (t.outcome) {
                        .none => return 0,
                        .all => return eligible,
                        .compare => {},
                    }
                    return switch (column.width) {
                        1 => sparseOffsets(u8, column.bytes + start, eligible, t),
                        2 => sparseOffsets(u16, column.wide16() + start, eligible, t),
                        4 => sparseOffsets(u32, column.wide32() + start, eligible, t),
                        else => sparseOffsets(i64, column.raw() + start, eligible, t),
                    };
                }
                const single = [_]CompactPredicate{predicate};
                var remaining = selected_mask;
                var matched: u64 = 0;
                while (remaining != 0) {
                    const bit = @ctz(remaining);
                    remaining &= remaining - 1;
                    if (compactKeep(table, start + bit, &single)) matched |= @as(u64, 1) << @intCast(bit);
                }
                return matched;
            }

            /// The eligible of a block whose stored element passes the
            /// offset test (raw i64 for width 8).
            fn sparseOffsets(comptime T: type, values: [*]const T, eligible: u64, t: OffsetTest) u64 {
                const k: T = if (T == i64) @bitCast(t.offset) else @intCast(t.offset);
                var remaining = eligible;
                var matched: u64 = 0;
                while (remaining != 0) {
                    const index = @ctz(remaining);
                    remaining &= remaining - 1;
                    const value = values[index];
                    const passes = switch (t.op) {
                        .eq => value == k, .ne => value != k,
                        .lt => value < k, .le => value <= k,
                        .gt => value > k, .ge => value >= k,
                        else => unreachable,
                    };
                    matched |= @as(u64, @intFromBool(passes)) << @intCast(index);
                }
                return matched;
            }

            fn refineFactorMask(self: *Query, table: *const S.Table, start: usize, count: usize,
                selected_mask: u64, predicate: CompactPredicate) u64 {
                // A prior selective predicate can leave fewer rows than one
                // vector. Read only those rows of the next fact column.
                if (@popCount(selected_mask) <= 4) {
                    self.work.stream_stats.factor_sparse_predicates += 1;
                    return sparseComparisonMask(table, start, selected_mask, predicate);
                }
                const stats = &self.work.stream_stats;
                return selected_mask & predicateMask(table, start, count, predicate, &stats.presence_rejected_blocks);
            }

            const CompactFold = struct {
                table: *const S.Table, domain: DenseDomain, grouped: bool, key_nonnull: bool,
                transitions: []const Transition, nonnull: []const bool,
                present: *[4097]bool, counts: *[4][4097]i64, totals: *[4][4097]i64,
                fused: bool, count_index: usize, sum_index: usize,
                presence_count: ?usize,
                inline fn add(self: *const CompactFold, slot: usize) void {
                    const table = self.table;
                    const bucket: usize = if (!self.grouped) 0 else if (!self.key_nonnull and table.scan_nonnull[slot] & (@as(u64,1) << @intCast(self.domain.column)) == 0) self.domain.span
                        else @intCast(@as(i128,S.scanValue(table,self.domain.column,slot))-self.domain.base);
                    if (self.presence_count == null) self.present[bucket] = true;
                    if (self.fused) {
                        self.counts[self.count_index][bucket] += 1;
                        self.totals[self.sum_index][bucket] += S.scanValue(table,self.transitions[self.sum_index].column,slot);
                    } else for (self.transitions,0..) |item,i| {
                        if (item.kind != .count_star and !self.nonnull[i] and table.scan_nonnull[slot] & (@as(u64,1) << @intCast(item.column)) == 0) continue;
                        self.counts[i][bucket] += 1;
                        if (item.kind == .sum_integer or item.kind == .sum_wide) self.totals[i][bucket] += S.scanValue(table,item.column,slot);
                    }
                }
            };

            inline fn countSumDense(keys: []const i64, values: []const i64, noalias counts: *[4097]i64, noalias sums: *[4097]i64, base: i64) void {
                for (keys,values) |key,value| {
                    // The validated domain is <=4096 wide. Modular subtraction
                    // is exact even when that signed interval crosses zero.
                    const bucket:usize=@intCast(@as(u64,@bitCast(key)) -% @as(u64,@bitCast(base)));
                    counts[bucket]+=1;sums[bucket]+=value;
                }
            }

            inline fn countSumMasked(keys: []const i64, values: []const i64, noalias counts: *[4097]i64, noalias sums: *[4097]i64, base: i64, selected: u64) void {
                var mask=selected;
                while(mask!=0) {
                    const i=@ctz(mask);mask&=mask-1;
                    const bucket:usize=@intCast(@as(u64,@bitCast(keys[i])) -% @as(u64,@bitCast(base)));
                    counts[bucket]+=1;sums[bucket]+=values[i];
                }
            }

            /// Integral committed scans use caller-backed column-major data
            /// and compact per-group arithmetic, not padded Cell unions.
            /// The shared publication/replay path maintains this projection;
            /// it is never a cached SQL result or a speculative row snapshot.
            noinline fn compactGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table) Error!?List {
                if (!self.committed_only or !table.summary.valid or table.summary.csn > self.snap.csn or p.key_count > 1 or p.agg_count > 4) return null;
                var transitions: [4]Transition = undefined;
                if (!self.prepareTransitions(p, transitions[0..p.agg_count])) return null;
                var nonnull: [4]bool = undefined;
                for (p.aggs[0..p.agg_count], 0..) |agg, i| {
                    // At most 2^31-1 values of these types fit exactly in i64.
                    // int8 inputs retain prefix-overflow/wide numeric handling.
                    if (agg.kind != .count and agg.kind != .count_star and agg.arg_ty != .int2 and agg.arg_ty != .int4 and agg.arg_ty != .oid) return null;
                    nonnull[i] = agg.kind == .count_star or table.summary.columns[transitions[i].column].nonnull == table.summary.rows;
                }
                const domain: DenseDomain = if (p.key_count == 0) .{ .column = 0, .base = 0, .span = 0 } else self.denseDomain(p, table, 4097) orelse return null;
                var predicates: [config.predicates]CompactPredicate = undefined;
                var predicate_count: usize = 0;
                if (!compactPredicates(self.pool, p.where, table, &predicates, &predicate_count, self.session)) return null;
                const size = domain.span + 1;
                var present: [4097]bool = undefined;
                var counts: [4][4097]i64 = undefined;
                var totals: [4][4097]i64 = undefined;
                @memset(present[0..size], false);
                for (0..p.agg_count) |i| { @memset(counts[i][0..size], 0); @memset(totals[i][0..size], 0); }
                if (p.key_count == 0) present[0] = true;
                const dense = table.summary.rows == @as(i64, @intCast(table.scan_high));
                const key_nonnull = p.key_count == 0 or table.summary.columns[domain.column].nonnull == table.summary.rows;
                var count_index:usize=0;var sum_index:usize=1;var fused=false;
                var presence_count:?usize=null;
                for(transitions[0..p.agg_count],0..) |item,i| if(item.kind==.count_star) {presence_count=i;break;};
                if (p.agg_count == 2) {
                    if (transitions[1].kind == .count_star) { count_index=1;sum_index=0; }
                    fused=transitions[count_index].kind==.count_star and transitions[sum_index].kind==.sum_integer and nonnull[sum_index];
                }
                const fold:CompactFold=.{.table=table,.domain=domain,.grouped=p.key_count!=0,.key_nonnull=key_nonnull,
                    .transitions=transitions[0..p.agg_count],.nonnull=nonnull[0..p.agg_count],.present=&present,.counts=&counts,.totals=&totals,
                    .fused=fused,.count_index=count_index,.sum_index=sum_index,.presence_count=presence_count};
                var visited:usize=0;
                defer { self.work.stream_stats.rows+=visited;self.work.stream_stats.compact_rows+=visited; }
                var start:usize=0;
                while (start < table.scan_high) : (start += 64) {
                    const count=@min(@as(usize,64),table.scan_high-start);
                    // Reserve/check every input step before reading this bounded
                    // block. A work/cancel failure still leaves results private.
                    try self.session.checkpoints(count);
                    var mask=liveMask(table,start,count,dense);
                    visited+=@popCount(mask);
                    for (predicates[0..predicate_count]) |predicate| mask &= predicateMask(table, start, count, predicate, &self.work.stream_stats.presence_rejected_blocks);
                    if (fused and p.key_count!=0 and key_nonnull) {
                        var key_block:[64]i64=undefined;var value_block:[64]i64=undefined;
                        const keys=S.scanColumn(table,domain.column).block(start,key_block[0..count]);
                        const values=S.scanColumn(table,transitions[sum_index].column).block(start,value_block[0..count]);
                        const full:u64=if(count==64) ~@as(u64,0) else (@as(u64,1)<<@intCast(count))-1;
                        if(mask==full) countSumDense(keys,values,&counts[count_index],&totals[sum_index],domain.base)
                        else countSumMasked(keys,values,&counts[count_index],&totals[sum_index],domain.base,mask);
                    } else if (predicate_count==0 and dense) {
                        for (0..count) |i| fold.add(start+i);
                    } else while (mask!=0) {
                        const i=@ctz(mask);mask&=mask-1;fold.add(start+i);
                    }
                }
                if(p.key_count!=0) if(presence_count) |index| for(present[0..size],0..) |*exists,bucket| {exists.*=counts[index][bucket]!=0;};
                var groups: usize = 0;
                for (present[0..size]) |used| groups += @intFromBool(used);
                var out: List = .{};
                self.work.stream_stats.compact_plans += 1;
                if (groups == 0) return try self.finish(p, out);
                const tickets = try self.refs(groups);
                var used: usize = 0;
                var states: [config.columns]Accumulator = undefined;
                // Retain the ordinary key sort/projection, HAVING and output
                // validation. No result bytes are published by this scan.
                for (present[0..size], 0..) |exists, bucket| {
                    if (!exists) continue;
                    try self.session.checkpoint();
                    const at = try self.cells(p.key_count + p.agg_count);
                    if (p.key_count != 0) self.work.cells[at] = if (bucket == domain.span) .null_value else .{ .integer = domain.base + @as(i64, @intCast(bucket)) };
                    // Store the bucket ID after the keys/aggregate output.
                    const bucket_cell = try self.cells(1);
                    self.work.cells[bucket_cell] = .{ .integer = @intCast(bucket) };
                    self.work.refs[tickets + used] = at;
                    used += 1;
                }
                if (p.key_count != 0) {
                    const scratch = try self.refs(groups);
                    const sorter: GroupSorter = .{ .query = self, .width = 1 };
                    if (self.topGroupRows(p) == null) _ = try sort_module.mergeSort(self.work.refs[tickets..][0..groups], self.work.refs[scratch..][0..groups], &sorter);
                }
                for (self.work.refs[tickets..][0..groups]) |at| {
                    const bucket: usize = @intCast(self.work.cells[at + p.key_count + p.agg_count].integer);
                    for (states[0..p.agg_count], 0..) |*state, i| state.* = .{ .count = counts[if(fused and i==sum_index) count_index else i][bucket], .integer = totals[i][bucket], .wide = totals[i][bucket] };
                    try self.projectGroup(p, at, states[0..p.agg_count], outer, &out);
                }
                self.work.stream_stats.groups += groups;
                self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, groups * (p.key_count + p.agg_count + 1));
                self.work.stream_stats.scratch_refs = @max(self.work.stream_stats.scratch_refs, groups * 2);
                return try self.finish(p, out);
            }

            /// Consume visible base-table versions directly. State grows with
            /// groups, not scanned rows. All output remains private until the
            const StreamCursor=struct {
                version_rows: TupleRows = undefined,
                next:usize=0,
                high:usize=0,
                columns:?u64=null,
                prefix:?CompactPredicate=null,
                complete_filter: []const CompactPredicate = &.{},
                prefix_mask:u64=0,
                prefix_start:usize=0,
                cascade:[config.predicates]CompactPredicate=undefined,
                cascade_count:usize=0,
                all_live:bool=false,
                all_nonnull:bool=false,
                row:if(S.compact_enabled) [config.columns]V.Cell else [0]V.Cell=undefined,
                /// A joined top-N whose ORDER BY reads the fact row only:
                /// rows that cannot enter its heap skip the dimension probes.
                top:?*const TopGate=null,
            };

            fn prefixOperandSafe(self:*const Query,id:u16) bool {
                const node=self.pool.nodes[id];
                return node.kind==.int_literal or (node.kind==.column and node.level==0 and value_module.integral(node.ty));
            }
            fn prefixOnSafe(self:*const Query,id:u16) bool {
                if(id==none) return true;
                const node=self.pool.nodes[id];
                if(node.kind==.and_op or node.kind==.or_op) return self.prefixOnSafe(node.a) and self.prefixOnSafe(node.b);
                if(node.kind!=.binary) return false;
                return switch(node.op) {
                    .eq,.ne,.lt,.le,.gt,.ge=>self.prefixOperandSafe(node.a) and self.prefixOperandSafe(node.b),
                    else=>false,
                };
            }
            fn prefixJoinsSafe(self:*const Query,p:*const B.Plan) bool {
                for(p.sources[1..p.source_count]) |source| {
                    if(source.probe!=none and !self.prefixOperandSafe(source.probe)) return false;
                    if(!self.prefixOnSafe(source.on)) return false;
                }
                return true;
            }
            fn prefixCanReject(table:*const S.Table,predicate:CompactPredicate) bool {
                if(predicate.list_count!=0) return true;
                const bounds=table.integer_bounds[predicate.column];
                if(!bounds.known) return true;
                // Bounds include pending/aborted inserts too. Proving that
                // even this conservative domain always passes safely avoids
                // an extra pass for an unselective leading conjunct.
                return switch(predicate.op) {
                    .eq=>bounds.low!=predicate.value or bounds.high!=predicate.value,
                    .ne=>predicate.value>=bounds.low and predicate.value<=bounds.high,
                    .lt=>bounds.high>=predicate.value,
                    .le=>bounds.high>predicate.value,
                    .gt=>bounds.low<=predicate.value,
                    .ge=>bounds.low<predicate.value,
                    else=>false,
                };
            }

            fn projectionList(self:*const Query,table:*const S.Table,first:u16,columns:*u64,depth:usize,budget:*usize) bool {
                var id=first;
                while(id!=none) {
                    if(!self.projectionNode(table,id,columns,depth,budget)) return false;
                    id=self.pool.nodes[id].next;
                }
                return true;
            }
            fn projectionNode(self:*const Query,table:*const S.Table,id:u16,columns:*u64,depth:usize,budget:*usize) bool {
                if(id==none) return true;
                if(depth>=config.expr_depth or budget.*==0) return false;
                budget.*-=1;
                const node=self.pool.nodes[id];
                switch(node.kind) {
                    .column=>{
                        if(node.level!=0 or node.relation!=0) return true;
                        if(node.column>=table.column_count) return false;
                        switch(table.columns[node.column].data_type) {
                            .smallint,.integer32,.integer,.oid=>if(!value_module.integral(node.ty)) return false,
                            .date=>if(node.ty!=.date) return false,
                            else=>return false,
                        }
                        columns.*|=@as(u64,1)<<@intCast(node.column);return true;
                    },
                    .null_literal,.bool_literal,.int_literal,.text_literal,.decimal_literal=>return true,
                    .unary,.not_op,.test_op,.cast=>return self.projectionNode(table,node.a,columns,depth+1,budget),
                    .binary,.and_op,.or_op,.nullif,.when_arm,.at_zone=>return self.projectionNode(table,node.a,columns,depth+1,budget) and self.projectionNode(table,node.b,columns,depth+1,budget),
                    .between,.like=>return self.projectionNode(table,node.a,columns,depth+1,budget) and self.projectionNode(table,node.b,columns,depth+1,budget) and self.projectionNode(table,node.c,columns,depth+1,budget),
                    .in_list=>return self.projectionNode(table,node.a,columns,depth+1,budget) and self.projectionList(table,node.b,columns,depth+1,budget),
                    .row_in=>return self.projectionList(table,node.b,columns,depth+1,budget),
                    .coalesce,.function=>return self.projectionList(table,node.b,columns,depth+1,budget),
                    .case_expr=>return self.projectionNode(table,node.a,columns,depth+1,budget) and self.projectionList(table,node.b,columns,depth+1,budget) and self.projectionNode(table,node.c,columns,depth+1,budget),
                    .aggregate=>return self.projectionNode(table,node.a,columns,depth+1,budget) and self.projectionNode(table,node.c,columns,depth+1,budget),
                    else=>return false,
                }
            }
            fn projectionColumns(self:*const Query,p:*const B.Plan,table:*const S.Table,columns:*u64) bool {
                // Relation numbers are local to a query block. Walking the
                // whole shared pool confuses unrelated CTE/outer columns with
                // this fact table and can disable (or over-gather) projection.
                var budget:usize=config.expr_nodes*4;
                if(!self.projectionNode(table,p.where,columns,0,&budget) or !self.projectionNode(table,p.having,columns,0,&budget)) return false;
                for(p.keys[0..p.key_count]) |id| if(!self.projectionNode(table,id,columns,0,&budget)) return false;
                for(p.aggs[0..p.agg_count]) |agg| if(!self.projectionNode(table,agg.arg,columns,0,&budget) or !self.projectionNode(table,agg.filter,columns,0,&budget)) return false;
                for(p.targets[0..p.width]) |id| if(!self.projectionNode(table,id,columns,0,&budget)) return false;
                for(p.distinct_on[0..p.distinct_on_count]) |id| if(!self.projectionNode(table,id,columns,0,&budget)) return false;
                for(p.sources[0..p.source_count]) |source| if(!self.projectionNode(table,source.on,columns,0,&budget) or !self.projectionNode(table,source.probe,columns,0,&budget)) return false;
                return true;
            }

            fn boundDate(node:*const ast.Node) ?i64 {
                if(node.ty!=.date or !node.date_bound or (node.kind!=.text_literal and node.kind!=.cast)) return null;
                return node.integer;
            }
            fn dateColumn(table:*const S.Table,node:*const ast.Node) bool {
                return node.kind==.column and node.level==0 and node.relation==0 and node.ty==.date and
                    node.column<table.column_count and table.columns[node.column].data_type==.date;
            }
            fn datePredicates(self:*const Query,id:u16,table:*const S.Table,out:*[2]CompactPredicate,used:*usize) bool {
                const node=&self.pool.nodes[id];
                if(node.kind==.between and !node.negated) {
                    const column=&self.pool.nodes[node.a];if(!dateColumn(table,column)) return false;
                    const low=boundDate(&self.pool.nodes[node.b]) orelse return false;
                    const high=boundDate(&self.pool.nodes[node.c]) orelse return false;
                    const nonnull=table.summary.columns[column.column].nonnull==table.summary.rows;
                    out[0]=.{.column=column.column,.op=.ge,.value=low,.nonnull=nonnull};
                    out[1]=.{.column=column.column,.op=.le,.value=high,.nonnull=nonnull};used.*=2;return true;
                }
                if(node.kind!=.binary) return false;
                var op=node.op;switch(op){.eq,.ne,.lt,.le,.gt,.ge=>{},else=>return false}
                var column=&self.pool.nodes[node.a];var literal=&self.pool.nodes[node.b];
                if(dateColumn(table,literal)) {
                    const swap=column;column=literal;literal=swap;
                    op=switch(op){.lt=>.gt,.le=>.ge,.gt=>.lt,.ge=>.le,else=>op};
                }
                if(!dateColumn(table,column)) return false;
                const value=boundDate(literal) orelse return false;
                out[0]=.{.column=column.column,.op=op,.value=value,.nonnull=table.summary.columns[column.column].nonnull==table.summary.rows};used.*=1;return true;
            }
            fn collectCascade(self:*const Query,id:u16,first:u16,table:*const S.Table,cursor:*StreamCursor) bool {
                if(id==first) return true;
                const node=&self.pool.nodes[id];
                if(node.kind==.and_op) return self.collectCascade(node.a,first,table,cursor) and self.collectCascade(node.b,first,table,cursor);
                var predicates:[2]CompactPredicate=undefined;var used:usize=0;
                if(!compactPredicates(self.pool,id,table,&predicates,&used,self.session)) {
                    used=0;if(!self.datePredicates(id,table,&predicates,&used)) return false;
                }
                if(used>cursor.cascade.len-cursor.cascade_count) return false;
                for(predicates[0..used]) |predicate| if(!predicate.nonnull) return false;
                for(predicates[0..used]) |predicate| if(prefixCanReject(table,predicate)) {
                    cursor.cascade[cursor.cascade_count]=predicate;cursor.cascade_count+=1;
                };
                return true;
            }
            fn prepareStreamCursor(self:*const Query,p:*const B.Plan,cursor:*StreamCursor,early:bool) void {
                const table=&self.tables[p.sources[0].table.?];
                cursor.high=table.row_high;
                if(comptime S.compact_enabled) {
                    // Exactly the committed projection guard used by compact
                    // aggregates: old snapshots and own writes retain MVCC.
                    if (!S.hasCompactScan(table) or !self.committed_only or !table.summary.valid or table.summary.csn > self.snap.csn) return;
                    cursor.all_live=table.summary.rows>=0 and @as(u64,@intCast(table.summary.rows))==table.scan_high and table.scan_high==table.row_high;
                    // A typed/computed residual need not prevent a safe first
                    // conjunct from rejecting fact rows before inner probes.
                    // Keep SQL's left-to-right error ordering: only the first
                    // non-null integral/literal comparison may move here.
                    if(!early and p.source_count>1 and p.where!=none and table.scan_high==table.row_high) {
                        var first=p.where;
                        while(self.pool.nodes[first].kind==.and_op) first=self.pool.nodes[first].a;
                        var predicate:[1]CompactPredicate=undefined;var used:usize=0;
                        if(self.prefixJoinsSafe(p) and compactPredicates(self.pool,first,table,&predicate,&used,self.session) and used==1 and predicate[0].nonnull and prefixCanReject(table,predicate[0])) {
                            cursor.prefix=predicate[0];
                            _=self.collectCascade(p.where,first,table,cursor);
                        }
                    }
                    var columns:u64=0;
                    if(!self.projectionColumns(p,table,&columns)) return;
                    cursor.all_nonnull=true;
                    var required=columns;
                    while(required!=0) {
                        const column=@ctz(required);required&=required-1;
                        if(table.summary.columns[column].nonnull!=table.summary.rows) {cursor.all_nonnull=false;break;}
                    }
                    cursor.columns=columns;cursor.high=table.scan_high;
                }
            }

            fn streamFactRow(self:*Query,table:*const S.Table,cursor:*StreamCursor,slot:usize) ?[*]const V.Cell {
                if(comptime S.compact_enabled) if(cursor.columns) |mask| {
                    if(!cursor.all_live and table.scan_live[slot]==0) return null;
                    const nonnull=if(cursor.all_nonnull) ~@as(u64,0) else table.scan_nonnull[slot];
                    var columns=mask;
                    while(columns!=0) {
                        const column=@ctz(columns);
                        const bit=@as(u64,1)<<@intCast(column);
                        if(nonnull&bit!=0) {
                            const value=S.scanValue(table,column,slot);
                            cursor.row[column]=if(table.columns[column].data_type==.date) .{.date=@intCast(value)} else .{.integer=value};
                        } else cursor.row[column]=.null_value;
                        columns&=columns-1;
                    }
                    self.work.stream_stats.gathered_rows+=1;
                    return &cursor.row;
                };
                const version=S.visibleAt(table,slot,self.snap) orelse return null;
                return S.borrowVersionRow(table, version, &cursor.version_rows[0]);
            }

            /// Scan one fact row and resolve unique-key inner dimensions using
            /// borrowed version cells. Scratch depends on group cardinality,
            /// not on fact cardinality or left-deep intermediate tuple counts.
            fn nextStreamTuple(self:*Query,p:*const B.Plan,ctx:*E.Context,cursor:*StreamCursor,early:bool,comptime require_infallible:bool) Error!bool {
                const table=&self.tables[p.sources[0].table.?];
                scan: while(cursor.next<cursor.high or cursor.prefix_mask!=0) {
                    var current:usize=undefined;
                    if(comptime S.compact_enabled) {
                      if(cursor.prefix!=null or cursor.complete_filter.len!=0 or (cursor.top!=null and cursor.top.?.block)) {
                        while(cursor.prefix_mask==0 and cursor.next<cursor.high) {
                            const start=cursor.next;const count=@min(@as(usize,64),cursor.high-start);
                            try self.session.checkpoints(count);
                            var mask=liveMask(table,start,count,cursor.all_live);
                            const visible=@popCount(mask);
                            self.work.stream_stats.rows+=visible;
                            try self.session.checkpoints(visible);
                            if (cursor.prefix) |predicate| {
                                mask &= predicateMask(table, start, count, predicate, &self.work.stream_stats.presence_rejected_blocks);
                            } else {
                                var lane_stats: FactLaneStats = .{};
                                for (cursor.complete_filter) |predicate| {
                                    if (mask == 0) break;
                                    mask = laneRefineMask(table, start, count, mask, predicate, &lane_stats);
                                }
                                self.work.stream_stats.presence_rejected_blocks += lane_stats.rejected;
                            }
                            self.work.stream_stats.prefix_rejected+=visible-@popCount(mask);
                            if(cursor.top) |top| if(top.block) {mask=self.topBlockMask(table,start,mask,top);};
                            for(cursor.cascade[0..cursor.cascade_count]) |extra| {
                                if(mask==0) break;
                                const before=@popCount(mask);try self.session.checkpoints(before);
                                const single=[_]CompactPredicate{extra};var selected=mask;
                                while(selected!=0) {
                                    const i=@ctz(selected);selected&=selected-1;
                                    if(!compactKeep(table,start+i,&single)) mask&=~(@as(u64,1)<<@intCast(i));
                                }
                                self.work.stream_stats.cascade_rejected+=before-@popCount(mask);
                            }
                            cursor.prefix_start=start;cursor.prefix_mask=mask;cursor.next+=count;
                        }
                        if(cursor.prefix_mask==0) return false;
                        current=cursor.prefix_start+@ctz(cursor.prefix_mask);
                        cursor.prefix_mask&=cursor.prefix_mask-1;
                      } else {
                        try self.session.checkpoint();current=cursor.next;cursor.next+=1;
                      }
                    } else {
                        try self.session.checkpoint();current=cursor.next;cursor.next+=1;
                    }
                    const fact_cells=self.streamFactRow(table,cursor,current) orelse continue;
                    if(cursor.prefix==null and cursor.complete_filter.len==0) self.work.stream_stats.rows+=1;
                    ctx.row=null;ctx.tuple[0]=fact_cells;
                    if(p.source_count>1 and early and !try self.earlyKeep(ctx,p.where,0,require_infallible)) continue;
                    if(cursor.top) |top| if(!try self.topGateKeep(p,ctx,top)) continue;
                    for(p.sources[1..p.source_count],1..) |*source,stage| {
                        try self.session.checkpoint();
                        var key_value:V.Cell=undefined;
                        const key=try E.evalRef(ctx,source.probe,&key_value);
                        // A LEFT JOIN keeps the row, NULL-extended, when
                        // its key is NULL, names no row or fails ON.
                        const outer_join=source.join==.left;
                        ctx.tuple[stage]=null;
                        if(key.*==.null_value) {if(outer_join) continue;continue :scan;}
                        const dimension=&self.tables[source.table.?];
                        self.work.stream_stats.dimension_probes+=1;
                        const visible=S.lookupVersionAt(dimension,key,self.snap) orelse {if(outer_join) continue;continue :scan;};
                        ctx.tuple[stage]=S.borrowVersionRow(dimension,visible,&cursor.version_rows[stage]);
                        if(source.on!=none and (try E.truth(ctx,source.on))!=true) {
                            if(!outer_join) continue :scan;
                            ctx.tuple[stage]=null;continue;
                        }
                        if(stage+1<p.source_count and early and !try self.earlyKeep(ctx,p.where,stage,require_infallible)) continue :scan;
                    }
                    if(cursor.complete_filter.len!=0 or try keep(ctx,p.where,null)) return true;
                }
                return false;
            }

            const FactorAggregate=struct {total:i128 align(@alignOf(V.Cell))=0,count:i64=0};
            const factor_header = factorHeader(FactorAggregate);
            fn factorHeader(comptime Aggregate: type) usize {
                const alignment = @alignOf(Aggregate);
                return (@sizeOf(i64) + alignment - 1) / alignment * alignment;
            }
            fn factorRows(bytes:[*]u8) *i64 {return @ptrCast(@alignCast(bytes));}
            fn factorStates(bytes:[*]u8,count:usize) []FactorAggregate {
                return factorStatesFor(FactorAggregate, bytes, count);
            }
            fn factorStatesFor(comptime Aggregate: type, bytes: [*]u8, count: usize) []Aggregate {
                const pointer: [*]Aggregate = @ptrCast(@alignCast(bytes + factorHeader(Aggregate)));
                return pointer[0..count];
            }
            fn factorOperand(self:*const Query,id:u16,key_column:u16) bool {
                const node=self.pool.nodes[id];
                return node.kind==.int_literal or (node.kind==.column and node.level==0 and value_module.integral(node.ty) and (node.relation!=0 or node.column==key_column));
            }
            fn factorOn(self:*const Query,id:u16,key_column:u16) bool {
                if(id==none) return true;
                const node=self.pool.nodes[id];
                if(node.kind==.and_op or node.kind==.or_op) return self.factorOn(node.a,key_column) and self.factorOn(node.b,key_column);
                if(node.kind!=.binary) return false;
                return switch(node.op) {
                    .eq,.ne,.lt,.le,.gt,.ge=>self.factorOperand(node.a,key_column) and self.factorOperand(node.b,key_column),
                    else=>false,
                };
            }

            /// Membership only observes whether a key occurs. Read eligible
            /// dimension columns directly into the destination bitmap, without
            /// building a SQL result row for each matching dimension row.
            noinline fn projectMembership(self: *Query, plan: *const B.Plan, bitmap: []u64, origin: i64, track_nulls: bool) Error!?bool {
                try stack_guard.check();
                if (!partable(plan) or plan.source_count != 1 or plan.grouped or plan.correlated or plan.set_call_count != 0 or
                    plan.order_count != 0 or plan.distinct != .none or plan.limit != 0xffffffffffffffff or
                    plan.offset != 0 or plan.with_ties or plan.planned_error != null) return null;
                const source = plan.sources[0];
                if (source.sample_method != 0 or source.expansion) return null;
                const table = &self.tables[source.table orelse return null];
                const target = &self.pool.nodes[plan.targets[0]];
                if (target.kind != .column or target.level != 0 or target.relation != 0 or
                    !keyColumn(table, target.column) or !self.currentProjection(table)) return null;

                const temporary = self.mark();
                defer self.release(temporary);
                var predicates: [config.predicates]CompactPredicate = undefined;
                var used: usize = 0;
                if (!try self.factorPredicates(plan.where, table, &predicates, &used, true)) return null;
                const keys = S.scanColumn(table, target.column);
                const dense = table.summary.rows == @as(i64, @intCast(table.scan_high));
                const nonnull = table.summary.columns[target.column].nonnull == table.summary.rows;
                const base: u64 = @bitCast(origin);
                var lane_stats: FactLaneStats = .{};
                var has_null = false;
                var start: usize = 0;
                while (start < table.scan_high) : (start += 64) {
                    try self.session.checkpoint();
                    const count = @min(@as(usize, 64), table.scan_high - start);
                    var mask = liveMask(table, start, count, dense);
                    for (predicates[0..used]) |predicate| {
                        if (mask == 0) break;
                        mask = laneRefineMask(table, start, count, mask, predicate, &lane_stats);
                    }
                    if (!nonnull) {
                        const keys_present = nonnullMask(table, start, count, target.column);
                        has_null = has_null or (track_nulls and mask & ~keys_present != 0);
                        mask &= keys_present;
                    }
                    while (mask != 0) {
                        const index = @as(u64, @bitCast(keys.get(start + @ctz(mask)))) -% base;
                        mask &= mask - 1;
                        if (index / 64 >= bitmap.len) continue;
                        bitmap[@intCast(index / 64)] |= @as(u64, 1) << @intCast(index % 64);
                    }
                }
                self.work.stream_stats.membership_projection_rows += @intCast(table.summary.rows);
                return has_null;
            }

            /// Compile uncorrelated integral membership into the fact
            /// column's value domain. For NOT IN require a nonnull fact
            /// input and preserve the unknown result from a NULL on the right.
            fn factorMembership(self: *Query, node: *const ast.Node, table: *const S.Table) Error!?CompactPredicate {
                if (node.op != .eq or node.input_ctype == .indeterminate) return null;
                const column = &self.pool.nodes[node.a];
                if (column.kind != .column or column.level != 0 or column.relation != 0 or !value_module.integral(column.ty)) return null;
                const nonnull = table.summary.columns[column.column].nonnull == table.summary.rows;
                if (node.negated and !nonnull) return null;
                const plan_id: u16 = @intCast(node.integer);
                const plan = &self.plans.items[plan_id];
                if (plan.correlated or plan.decor.count != 0 or plan.count != 1 or !value_module.integral(plan.tys[0])) return null;
                const bounds = table.integer_bounds[column.column];
                if (!bounds.known) return null;
                const span = @as(i128, bounds.high) - bounds.low + 1;
                const words = @import("std").math.cast(usize, @divTrunc(span + 63, 64)) orelse return null;
                const bytes = @mulWithOverflow(words, @sizeOf(u64));
                if (bytes[1] != 0) return null;
                const rounded = @addWithOverflow(bytes[0], @sizeOf(V.Cell) - 1);
                if (rounded[1] != 0) return null;
                const area = try self.cells(rounded[0] / @sizeOf(V.Cell));
                const bitmap: [*]u64 = @ptrCast(@alignCast(&self.work.cells[area]));
                @memset(bitmap[0..words], 0);
                const temporary = self.mark();
                defer self.release(temporary);
                var has_null = false;
                if (try self.projectMembership(plan, bitmap[0..words], bounds.low, node.negated)) |projected_null| {
                    has_null = projected_null;
                } else {
                    const rows = try self.run(plan_id, null);
                    for (self.handles(rows)) |at| {
                        try self.session.checkpoint();
                        const cell = &self.row(at)[0];
                        if (cell.* == .null_value) {
                            has_null = true;
                            continue;
                        }
                        if (cell.* != .integer) return null;
                        const offset = @as(i128, cell.integer) - bounds.low;
                        if (offset < 0 or offset >= span) continue;
                        const index: usize = @intCast(offset);
                        bitmap[index / 64] |= @as(u64, 1) << @intCast(index % 64);
                    }
                }
                if (node.negated) {
                    if (has_null) {
                        @memset(bitmap[0..words], 0);
                    } else {
                        for (bitmap[0..words]) |*word| word.* = ~word.*;
                    }
                }
                return .{ .column = column.column, .op = .eq, .value = bounds.low,
                    .nonnull = nonnull,
                    .membership = bitmap[0..words],
                    .dimension = if (plan.source_count != 1) null else if (plan.sources[0].table) |number| &self.tables[number] else null };
            }

            fn factorPredicates(self:*Query,id:u16,table:*const S.Table,out:[]CompactPredicate,used:*usize,allow_membership:bool) Error!bool {
                if(id==none) return true;
                const node=self.pool.nodes[id];
                if(node.kind==.and_op) return (try self.factorPredicates(node.a,table,out,used,allow_membership)) and (try self.factorPredicates(node.b,table,out,used,allow_membership));
                if (self.factPredicateProven(id, table)) return true;
                if (node.kind == .in_subquery) {
                    if (!allow_membership or used.* == out.len) return false;
                    out[used.*] = (try self.factorMembership(&node, table)) orelse return false;
                    used.* += 1;
                    return true;
                }
                var leaf:[2]CompactPredicate=undefined;var count:usize=0;
                if(!compactPredicates(self.pool,id,table,&leaf,&count,self.session)) {
                    count=0;if(!self.datePredicates(id,table,&leaf,&count)) return false;
                }
                if(count>out.len-used.*) return false;
                @memcpy(out[used.*..][0..count],leaf[0..count]);used.*+=count;return true;
            }

            fn hasFactMembership(self: *const Query, id: u16) bool {
                if (id == none) return false;
                const node = &self.pool.nodes[id];
                return switch (node.kind) {
                    .and_op => self.hasFactMembership(node.a) or self.hasFactMembership(node.b),
                    .in_subquery => node.op == .eq and self.pool.nodes[node.a].kind == .column,
                    else => false,
                };
            }

            noinline fn membershipGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table) Error!?List {
                if (p.source_count != 1) return self.factorGroup(p, outer, table, true);
                if (!self.currentProjection(table)) return null;
                var predicates: [config.predicates]CompactPredicate = undefined;
                var count: usize = 0;
                if (!try self.factorPredicates(p.where, table, &predicates, &count, true) or count == 0) return null;
                return try self.streamGroup(p, outer, predicates[0..count]);
            }

            /// Use factorized execution when a pure subquery supplies a
            /// membership filter or a grouped threshold. Fall back if eager
            /// evaluation would raise an error the written plan can avoid.
            noinline fn speculativeFactor(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?List {
                if (outer != null or p.correlated or p.source_count == 0 or !p.grouped or self.work.written_only or
                    !self.committed_only or self.collectingPlan(p) or p.where == none) return null;
                const membership = p.sources[0].table != null and streamEligible(p) and self.hasFactMembership(p.where);
                const threshold = p.sources[0].table == null and p.source_count == 2;
                if ((!membership and !threshold) or self.poolState() != .sublinks) return null;
                if (self.session.control) |control| if (control.max_work != 0) return null;
                for (self.plans.items[0..self.plans.len]) |*block| {
                    if (block.dml != B.no_dml or block.function != none or block.locking or block.carry) return null;
                    for (block.sources[0..block.source_count]) |*source| {
                        if (source.sample_method != 0 or source.view != null) return null;
                    }
                }
                const saved = self.mark();
                const stream = self.work.stream_stats;
                const read = self.work.read_stats;
                const held = self.work.holding;
                const attempt = if (membership) self.membershipGroup(p, outer, &self.tables[p.sources[0].table.?]) else
                    self.nestedFactorGroup(p, outer, true);
                const result = attempt catch |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit, error.WouldBlock, error.DeadlockDetected,
                    error.StackDepthExceeded, error.InternalError, error.SerializationFailure => return err,
                    else => null,
                };
                if (result == null) {
                    self.release(saved);
                    self.work.stream_stats = stream;
                    self.work.read_stats = read;
                    self.work.holding = held;
                }
                return result;
            }

            /// Dense, NULL-free, unfiltered folds keyed by one integral column:
            /// a row count and one i64 total per SUM channel for every key of
            /// the admitted domain, processed column at a time in blocks.
            /// Callers prove every subset sum fits i64.
            const NarrowFold = struct {
                key: S.ScanColumn,
                table: *const S.Table,
                filters: []const CompactPredicate,
                filter_stats: [max_scan_lanes]FactLaneStats = @splat(.{}),
                low: i64,
                span: usize,
                sums: [config.columns]S.ScanColumn = undefined,
                sum_count: usize = 0,
                main: [*]i64,
                shadow: [*]u8,
                lane_bytes: usize,
                bytes: [max_scan_lanes]usize = @splat(0),
                const block_rows = 1024;
                fn words(fold: *const NarrowFold) usize {
                    return fold.span * (1 + fold.sum_count);
                }
                fn lane(fold: *const NarrowFold, index: usize) [*]i64 {
                    return if (index == 0) fold.main else @ptrCast(@alignCast(fold.shadow + (index - 1) * fold.lane_bytes));
                }
                fn begin(fold: *NarrowFold, index: usize) void {
                    @memset(fold.lane(index)[0..fold.words()], 0);
                }
                /// Use the exact block mask and keep the measure and key in
                /// their stored widths. Read neither column for rejected slots.
                fn filtered(fold: *NarrowFold, index: usize, start: usize, end: usize, comptime K: type, comptime M: type) bool {
                    const rows = fold.lane(index);
                    const sums = rows + fold.span;
                    const key: [*]const K = @ptrCast(@alignCast(fold.key.bytes));
                    const measure = fold.sums[0];
                    const values: [*]const M = @ptrCast(@alignCast(measure.bytes));
                    const shift = @as(u64, @bitCast(fold.key.base)) -% @as(u64, @bitCast(fold.low));
                    var stats = fold.filter_stats[index];
                    var block = start;
                    while (block < end) : (block += 64) {
                        const count = @min(@as(usize, 64), end - block);
                        var mask = liveMask(fold.table, block, count, true);
                        for (fold.filters) |predicate| {
                            if (mask == 0) break;
                            mask = laneRefineMask(fold.table, block, count, mask, predicate, &stats);
                        }
                        stats.selected += @popCount(mask);
                        while (mask != 0) {
                            const slot = block + @ctz(mask);
                            mask &= mask - 1;
                            const bucket: usize = @intCast(if (K == i64)
                                @as(u64, @bitCast(key[slot])) -% @as(u64, @bitCast(fold.low))
                            else @as(u64, key[slot]) +% shift);
                            const value = if (M == i64) values[slot] else measure.base +% @as(i64, values[slot]);
                            rows[bucket] += 1;
                            sums[bucket] += value;
                        }
                    }
                    fold.bytes[index] += (stats.selected - fold.filter_stats[index].selected) * (@sizeOf(K) + @sizeOf(M));
                    fold.filter_stats[index] = stats;
                    return true;
                }

                fn range(fold: *NarrowFold, index: usize, _: usize, start: usize, end: usize) bool {
                    if (fold.filters.len != 0) return switch (fold.key.width) {
                        inline 1, 2, 4, 8 => |key_width| switch (fold.sums[0].width) {
                            inline 1, 2, 4, 8 => |measure_width| fold.filtered(index, start, end,
                                if (key_width == 8) i64 else WidthType(key_width), if (measure_width == 8) i64 else WidthType(measure_width)),
                            else => unreachable,
                        },
                        else => unreachable,
                    };
                    const state = fold.lane(index);
                    const rows = state[0..fold.span];
                    var buckets: [block_rows]u32 = undefined;
                    var values: [block_rows]i64 = undefined;
                    var block = start;
                    while (block < end) : (block += block_rows) {
                        const count = @min(block_rows, end - block);
                        // The admitted bounds prove every offset in [0, span).
                        fold.key.indexes(block, fold.low, buckets[0..count]);
                        fold.bytes[index] += @as(usize, count) * fold.key.width;
                        for (buckets[0..count]) |bucket| rows[bucket] += 1;
                        for (fold.sums[0..fold.sum_count], 0..) |column, channel| {
                            const totals = state[(1 + channel) * fold.span ..][0..fold.span];
                            for (buckets[0..count], column.block(block, values[0..count])) |bucket, value| totals[bucket] += value;
                            fold.bytes[index] += @as(usize, count) * column.width;
                        }
                    }
                    return true;
                }
            };

            /// Runs a NarrowFold over every slot of `table` on lanes and leaves
            /// the merged counts and totals in the returned lane-0 state.
            fn narrowFold(self: *Query, table: *const S.Table, key_column: u16, low: i64, span: usize, sum_columns: []const u16, filters: []const CompactPredicate) Error![]i64 {
                var fold: NarrowFold = .{ .key = S.scanColumn(table, key_column), .table = table, .filters = filters, .low = low, .span = span,
                    .main = undefined, .shadow = undefined, .lane_bytes = 0 };
                for (sum_columns) |column| {
                    fold.sums[fold.sum_count] = S.scanColumn(table, column);
                    fold.sum_count += 1;
                }
                const bytes = fold.words() * @sizeOf(i64);
                fold.lane_bytes = laneStride(bytes);
                const main_at = try self.cells(fold.lane_bytes / @sizeOf(V.Cell));
                fold.main = @ptrCast(@alignCast(&self.work.cells[main_at]));
                fold.begin(0);
                if (try self.foldKeySummary(table, key_column, low, span, sum_columns, filters, fold.main[0..fold.words()])) return fold.main[0..fold.words()];
                const helpers = self.laneHelpersFor(table.scan_high, fold.lane_bytes);
                fold.shadow = try self.laneStates(helpers, fold.lane_bytes);
                const lanes = try self.runLanes(NarrowFold, &fold, table.scan_high, helpers);
                self.work.stream_stats.narrow_folds += 1;
                for (fold.bytes[0..lanes]) |bytes_read| self.work.stream_stats.scan_bytes += bytes_read;
                self.work.stream_stats.rows += table.scan_high;
                if (filters.len == 0) self.work.stream_stats.factor_selected_rows += table.scan_high else {
                    for (fold.filter_stats[0..lanes]) |stats| {
                        self.work.stream_stats.factor_selected_rows += stats.selected;
                        self.work.stream_stats.factor_sparse_predicates += stats.sparse;
                        self.work.stream_stats.presence_rejected_blocks += stats.rejected;
                    }
                }
                const merged = fold.main[0..fold.words()];
                for (1..lanes) |index| for (merged, fold.lane(index)[0..fold.words()]) |*into, add| {
                    into.* += add;
                };
                return merged;
            }

            const FactLaneStats = struct { rows: usize = 0, selected: usize = 0, sparse: usize = 0, rejected: usize = 0 };

            /// refineFactorMask for scan lanes: counters go to lane statistics.
            fn laneRefineMask(table: *const S.Table, start: usize, count: usize, selected_mask: u64,
                predicate: CompactPredicate, lane_stats: *FactLaneStats) u64 {
                if (predicate.membership) |bitmap| {
                    const column = S.scanColumn(table, predicate.column);
                    const bit = @as(u64, 1) << @intCast(predicate.column);
                    var selected = selected_mask;
                    var matches: u64 = 0;
                    while (selected != 0) {
                        const index = @ctz(selected);
                        selected &= selected - 1;
                        const slot = start + index;
                        if (!predicate.nonnull and table.scan_nonnull[slot] & bit == 0) continue;
                        const offset = @as(u64, @bitCast(column.get(slot))) -% @as(u64, @bitCast(predicate.value));
                        if (offset / 64 >= bitmap.len) continue;
                        if (bitmap[@intCast(offset / 64)] & (@as(u64, 1) << @intCast(offset % 64)) == 0) continue;
                        matches |= @as(u64, 1) << @intCast(index);
                    }
                    return matches;
                }
                if (@popCount(selected_mask) <= 4) {
                    lane_stats.sparse += 1;
                    return sparseComparisonMask(table, start, selected_mask, predicate);
                }
                var rejected: usize = 0;
                const matched = selected_mask & predicateMask(table, start, count, predicate, &rejected);
                lane_stats.rejected += rejected;
                return matched;
            }

            /// The fact fold of factorGroup over a range of slots, into one
            /// lane's (rows, channel count, i128 total) states per join key.
            const FactorScan = struct {
                table: *const S.Table,
                predicates: []const CompactPredicate,
                transitions: []const Transition,
                columns: [config.columns]S.ScanColumn = undefined,
                bits: [config.columns]u64 = undefined,
                key: S.ScanColumn,
                key_bit: u64,
                key_nonnull: bool,
                dense: bool,
                low: u64,
                stride: usize,
                bytes: usize,
                main: [*]u8,
                shadow: [*]u8,
                lane_bytes: usize,
                stats: [max_scan_lanes]FactLaneStats = @splat(.{}),
                fn lane(scan: *const FactorScan, index: usize) [*]u8 {
                    return if (index == 0) scan.main else scan.shadow + (index - 1) * scan.lane_bytes;
                }
                fn begin(scan: *FactorScan, index: usize) void {
                    @memset(scan.lane(index)[0..scan.bytes], 0);
                }
                fn range(scan: *FactorScan, index: usize, _: usize, start: usize, end: usize) bool {
                    const states = scan.lane(index);
                    const table = scan.table;
                    var lane_stats = scan.stats[index];
                    defer scan.stats[index] = lane_stats;
                    var block = start;
                    while (block < end) : (block += 64) {
                        const count = @min(@as(usize, 64), end - block);
                        var mask = liveMask(table, block, count, scan.dense);
                        lane_stats.rows += @popCount(mask);
                        for (scan.predicates) |predicate| {
                            if (mask == 0) break;
                            mask = laneRefineMask(table, block, count, mask, predicate, &lane_stats);
                        }
                        while (mask != 0) {
                            const slot = block + @ctz(mask);
                            mask &= mask - 1;
                            const flags = table.scan_nonnull[slot];
                            if (!scan.key_nonnull and flags & scan.key_bit == 0) continue;
                            const at = states + @as(usize, @intCast(@as(u64, @bitCast(scan.key.get(slot))) -% scan.low)) * scan.stride;
                            factorRows(at).* += 1;
                            lane_stats.selected += 1;
                            for (scan.transitions, factorStates(at, scan.transitions.len), 0..) |transition, *state, channel| {
                                if (transition.kind != .count_star and flags & scan.bits[channel] == 0) continue;
                                state.count += 1;
                                if (transition.kind == .sum_integer or transition.kind == .sum_wide) state.total += scan.columns[channel].get(slot);
                            }
                        }
                    }
                    return true;
                }
            };

            const RecordLaneStats = struct { rows: usize = 0, grouped: usize = 0, distinct: usize = 0, bytes: usize = 0 };

            /// Shifts a lane's view of contiguous dimension records: lane 0
            /// writes the records themselves, helper lane i a private copy of
            /// the record region at `shadow_from + (i-1) * region_cells`.
            /// The unsigned type of a narrow scan width (1, 2 or 4 bytes).
            fn WidthType(comptime width: comptime_int) type {
                return switch (width) {
                    1 => u8,
                    2 => u16,
                    4 => u32,
                    else => @compileError("narrow widths are 1, 2 or 4 bytes"),
                };
            }
            fn recordDelta(region_from: usize, region_cells: usize, shadow_from: usize, index: usize) usize {
                return if (index == 0) 0 else shadow_from + (index - 1) * region_cells - region_from;
            }

            /// The fact fold of dimensionDistinctGroup over a range of slots.
            const DistinctScan = struct {
                table: *const S.Table,
                transitions: []const Transition,
                columns: [config.columns]S.ScanColumn = undefined,
                /// Nonnull bit to test per channel; 0 when always present.
                bits: [config.columns]u64 = undefined,
                distinct: [config.columns]bool = undefined,
                domains: [config.columns]DistinctDomain = undefined,
                /// The column's published hull lies inside the DISTINCT domain.
                inside: [config.columns]bool = @splat(false),
                key: S.ScanColumn,
                key_bit: u64,
                key_nonnull: bool,
                dense: bool,
                low: u64,
                mapping: [*]const u32,
                cells: [*]V.Cell,
                state_offset: usize,
                seen_offset: usize,
                region_from: usize,
                region_cells: usize,
                shadow_from: usize,
                /// No channel input can be NULL.
                all_present: bool = false,
                stats: [max_scan_lanes]RecordLaneStats = @splat(.{}),
                /// Compact fold (dense, one DISTINCT channel inside its domain,
                /// at most two SUMs): each lane adds into dense arrays indexed
                /// by record ordinal -- rows, i128 totals, then the DISTINCT
                /// bitmaps -- flushed into the records after the scan, like the
                /// oracle loop. 0 cells per lane: off.
                compact_cells: usize = 0,
                compact_from: usize = 0,
                compact_records: usize = 0,
                compact_words: usize = 0,
                compact_channel: usize = 0,
                compact_sums: [2]usize = undefined,
                compact_sum_count: usize = 0,
                /// Join index -> record ordinal, or `absent`.
                ordinals: [*]const u32 = undefined,
                fn delta(scan: *const DistinctScan, index: usize) usize {
                    return recordDelta(scan.region_from, scan.region_cells, scan.shadow_from, index);
                }
                fn compactBase(scan: *const DistinctScan, index: usize) [*]u8 {
                    return @ptrCast(&scan.cells[scan.compact_from + index * scan.compact_cells]);
                }
                fn compactTotalsAt(records: usize) usize {
                    return (records * @sizeOf(i64) + 15) / 16 * 16;
                }
                fn compactSeenAt(records: usize) usize {
                    return compactTotalsAt(records) + 2 * records * @sizeOf(i128);
                }
                fn compactBytes(records: usize, words: usize) usize {
                    return compactSeenAt(records) + records * words * @sizeOf(u64);
                }
                fn compactRange(scan: *DistinctScan, index: usize, start: usize, end: usize, comptime n: usize) bool {
                    const block_rows = 1024;
                    const base = scan.compactBase(index);
                    const records = scan.compact_records;
                    const rows: [*]i64 = @ptrCast(@alignCast(base));
                    var totals: [n][*]i128 = undefined;
                    inline for (0..n) |k| totals[k] = @ptrCast(@alignCast(base + compactTotalsAt(records) + k * records * @sizeOf(i128)));
                    const seen: [*]u64 = @ptrCast(@alignCast(base + compactSeenAt(records)));
                    const words = scan.compact_words;
                    const ordinals = scan.ordinals;
                    const domain = scan.domains[scan.compact_channel];
                    const members = scan.columns[scan.compact_channel];
                    var keys: [block_rows]u32 = undefined;
                    var positions: [block_rows]u32 = undefined;
                    var values: [n][block_rows]i64 = undefined;
                    var lane_stats = scan.stats[index];
                    defer scan.stats[index] = lane_stats;
                    var block = start;
                    while (block < end) : (block += block_rows) {
                        const count: usize = @min(block_rows, end - block);
                        lane_stats.rows += count;
                        scan.key.indexes(block, @bitCast(scan.low), keys[0..count]);
                        members.indexes(block, domain.base, positions[0..count]);
                        lane_stats.bytes += count * (@as(usize, scan.key.width) + members.width);
                        var columns: [n][]const i64 = undefined;
                        inline for (0..n) |k| {
                            const column = scan.columns[scan.compact_sums[k]];
                            columns[k] = column.block(block, values[k][0..count]);
                            lane_stats.bytes += count * column.width;
                        }
                        var kept: usize = 0;
                        for (keys[0..count], positions[0..count], 0..) |key, position, row_index| {
                            const ordinal: usize = ordinals[key];
                            if (ordinal == absent) continue;
                            rows[ordinal] += 1;
                            seen[ordinal * words + position / 64] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                            inline for (0..n) |k| totals[k][ordinal] += columns[k][row_index];
                            kept += 1;
                        }
                        lane_stats.grouped += kept;
                        lane_stats.distinct += kept;
                    }
                    return true;
                }
                /// compactRange with the key and DISTINCT columns read in place
                /// at their stored widths (no decoded index blocks).
                fn compactTyped(scan: *DistinctScan, index: usize, start: usize, end: usize, comptime K: type, comptime M: type, comptime n: usize) bool {
                    const block_rows = 1024;
                    const base = scan.compactBase(index);
                    const records = scan.compact_records;
                    const rows: [*]i64 = @ptrCast(@alignCast(base));
                    var totals: [n][*]i128 = undefined;
                    inline for (0..n) |k| totals[k] = @ptrCast(@alignCast(base + compactTotalsAt(records) + k * records * @sizeOf(i128)));
                    const seen: [*]u64 = @ptrCast(@alignCast(base + compactSeenAt(records)));
                    const words = scan.compact_words;
                    const ordinals = scan.ordinals;
                    const domain = scan.domains[scan.compact_channel];
                    const members = scan.columns[scan.compact_channel];
                    const keys: [*]const K = @ptrCast(@alignCast(scan.key.bytes));
                    const key_shift: u32 = @truncate(@as(u64, @bitCast(scan.key.base)) -% scan.low);
                    const positions: [*]const M = @ptrCast(@alignCast(members.bytes));
                    const member_shift: u32 = @truncate(@as(u64, @bitCast(members.base)) -% @as(u64, @bitCast(domain.base)));
                    var values: [n][block_rows]i64 = undefined;
                    var lane_stats = scan.stats[index];
                    defer scan.stats[index] = lane_stats;
                    var block = start;
                    while (block < end) : (block += block_rows) {
                        const count: usize = @min(block_rows, end - block);
                        lane_stats.rows += count;
                        lane_stats.bytes += count * (@sizeOf(K) + @sizeOf(M));
                        var columns: [n][]const i64 = undefined;
                        inline for (0..n) |k| {
                            const column = scan.columns[scan.compact_sums[k]];
                            columns[k] = column.block(block, values[k][0..count]);
                            lane_stats.bytes += count * column.width;
                        }
                        var kept: usize = 0;
                        for (keys[block..][0..count], positions[block..][0..count], 0..) |key, member, row_index| {
                            const ordinal: usize = ordinals[@as(u32, key) +% key_shift];
                            if (ordinal == absent) continue;
                            const position: u32 = @as(u32, member) +% member_shift;
                            rows[ordinal] += 1;
                            seen[ordinal * words + position / 64] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                            inline for (0..n) |k| totals[k][ordinal] += columns[k][row_index];
                            kept += 1;
                        }
                        lane_stats.grouped += kept;
                        lane_stats.distinct += kept;
                    }
                    return true;
                }
                /// Adds one lane's compact arrays into the records.
                fn compactFlush(scan: *const DistinctScan, index: usize, record_cells: usize) void {
                    const base = scan.compactBase(index);
                    const records = scan.compact_records;
                    const rows: [*]const i64 = @ptrCast(@alignCast(base));
                    const seen: [*]const u64 = @ptrCast(@alignCast(base + compactSeenAt(records)));
                    const words = scan.compact_words;
                    const domain = scan.domains[scan.compact_channel];
                    const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                    for (0..records) |ordinal| {
                        const count = rows[ordinal];
                        if (count == 0) continue;
                        const record = scan.region_from + ordinal * record_cells;
                        const state = cell_bytes + (record + scan.state_offset) * @sizeOf(V.Cell);
                        factorRows(state).* += count;
                        for (scan.compact_sums[0..scan.compact_sum_count], 0..) |channel, k| {
                            const lane_totals: [*]const i128 = @ptrCast(@alignCast(base + compactTotalsAt(records) + k * records * @sizeOf(i128)));
                            const total: *align(@alignOf(FactorAggregate)) i128 = @ptrCast(@alignCast(state + factor_header + channel * @sizeOf(FactorAggregate) + @offsetOf(FactorAggregate, "total")));
                            total.* += lane_totals[ordinal];
                        }
                        const into: [*]u64 = @ptrCast(@alignCast(cell_bytes + (record + scan.seen_offset) * @sizeOf(V.Cell)));
                        for (into[domain.offset..][0..words], seen[ordinal * words ..][0..words]) |*word, add| word.* |= add;
                    }
                }
                /// Every slot live and every input present: resolve records
                /// for a block first, then fold one channel at a time.
                fn denseMode(scan: *const DistinctScan) bool {
                    return scan.dense and scan.key_nonnull and scan.all_present;
                }
                /// Every slot live and every input present: resolve record
                /// states for a block first, then fold one channel at a time.
                /// Non-DISTINCT counts equal the record's rows here and are
                /// set once after the scan (denseCounts).
                /// One DISTINCT channel whose hull lies inside its domain and at
                /// most two SUM channels: one pass per block resolves each row's
                /// record, counts it, sets its DISTINCT bit and adds its sums.
                fn fusedRange(scan: *DistinctScan, index: usize, start: usize, end: usize, distinct_channel: usize, comptime n: usize, sums: [n]usize) bool {
                    const block_rows = 1024;
                    const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                    const state_shift = (scan.delta(index) + scan.state_offset) * @sizeOf(V.Cell);
                    const seen_shift = (scan.seen_offset - scan.state_offset) * @sizeOf(V.Cell);
                    const domain = scan.domains[distinct_channel];
                    const members = scan.columns[distinct_channel];
                    var keys: [block_rows]u32 = undefined;
                    var positions: [block_rows]u32 = undefined;
                    var values: [n][block_rows]i64 = undefined;
                    var at: [n]usize = undefined;
                    inline for (0..n) |k| at[k] = factor_header + sums[k] * @sizeOf(FactorAggregate) + @offsetOf(FactorAggregate, "total");
                    var lane_stats = scan.stats[index];
                    defer scan.stats[index] = lane_stats;
                    var block = start;
                    while (block < end) : (block += block_rows) {
                        const count: usize = @min(block_rows, end - block);
                        lane_stats.rows += count;
                        scan.key.indexes(block, @bitCast(scan.low), keys[0..count]);
                        members.indexes(block, domain.base, positions[0..count]);
                        lane_stats.bytes += count * (@as(usize, scan.key.width) + members.width);
                        var columns: [n][]const i64 = undefined;
                        inline for (0..n) |k| {
                            columns[k] = scan.columns[sums[k]].block(block, values[k][0..count]);
                            lane_stats.bytes += count * scan.columns[sums[k]].width;
                        }
                        var kept: usize = 0;
                        for (keys[0..count], positions[0..count], 0..) |key, position, row_index| {
                            const record = scan.mapping[key];
                            if (record == absent) continue;
                            const state = cell_bytes + @as(usize, record) * @sizeOf(V.Cell) + state_shift;
                            factorRows(state).* += 1;
                            const seen: [*]u64 = @ptrCast(@alignCast(state + seen_shift));
                            seen[domain.offset + position / 64] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                            inline for (0..n) |k| {
                                const total: *align(@alignOf(FactorAggregate)) i128 = @ptrCast(@alignCast(state + at[k]));
                                total.* += columns[k][row_index];
                            }
                            kept += 1;
                        }
                        lane_stats.grouped += kept;
                        lane_stats.distinct += kept;
                    }
                    return true;
                }
                fn denseRange(scan: *DistinctScan, index: usize, start: usize, end: usize) bool {
                    {
                        var distinct_channel: ?usize = null;
                        var sums: [2]usize = undefined;
                        var sum_count: usize = 0;
                        var fusable = true;
                        for (scan.transitions, 0..) |item, channel| {
                            if (scan.distinct[channel]) {
                                if (distinct_channel != null or !scan.inside[channel]) fusable = false;
                                distinct_channel = channel;
                            } else if (item.kind == .sum_integer or item.kind == .sum_wide) {
                                if (sum_count == 2) fusable = false else {
                                    sums[sum_count] = channel;
                                    sum_count += 1;
                                }
                            }
                        }
                        if (fusable) if (distinct_channel) |channel| switch (sum_count) {
                            0 => return scan.fusedRange(index, start, end, channel, 0, .{}),
                            1 => return scan.fusedRange(index, start, end, channel, 1, .{sums[0]}),
                            else => return scan.fusedRange(index, start, end, channel, 2, .{ sums[0], sums[1] }),
                        };
                    }
                    const block_rows = 1024;
                    const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                    const state_shift = (scan.delta(index) + scan.state_offset) * @sizeOf(V.Cell);
                    const seen_shift = (scan.seen_offset - scan.state_offset) * @sizeOf(V.Cell);
                    var states: [block_rows][*]u8 = undefined;
                    var offsets: [block_rows]u16 = undefined;
                    var keys: [block_rows]u32 = undefined;
                    var values: [block_rows]i64 = undefined;
                    var lane_stats = scan.stats[index];
                    defer scan.stats[index] = lane_stats;
                    var block = start;
                    while (block < end) : (block += block_rows) {
                        const count = @min(block_rows, end - block);
                        lane_stats.rows += count;
                        var kept: usize = 0;
                        scan.key.indexes(block, @bitCast(scan.low), keys[0..count]);
                        lane_stats.bytes += @as(usize, count) * scan.key.width;
                        for (keys[0..count], 0..) |key, offset| {
                            const record = scan.mapping[key];
                            if (record == absent) continue;
                            states[kept] = cell_bytes + @as(usize, record) * @sizeOf(V.Cell) + state_shift;
                            offsets[kept] = @intCast(offset);
                            kept += 1;
                        }
                        lane_stats.grouped += kept;
                        for (states[0..kept]) |state| factorRows(state).* += 1;
                        if (kept == count) {
                            // Every key mapped: row i is state i, no offsets.
                            if (!scan.fullBlock(states[0..count], block, &lane_stats, &values, &keys)) return false;
                            continue;
                        }
                        for (scan.transitions, 0..) |item, channel| {
                            if (scan.distinct[channel] or item.kind == .sum_integer or item.kind == .sum_wide) {} else continue;
                            const column = scan.columns[channel].block(block, values[0..count]);
                            lane_stats.bytes += @as(usize, count) * scan.columns[channel].width;
                            if (scan.distinct[channel]) {
                                lane_stats.distinct += kept;
                                const domain = scan.domains[channel];
                                const low: u64 = @bitCast(domain.base);
                                for (states[0..kept], offsets[0..kept]) |state, offset| {
                                    // Unsigned offsets reject values on both sides of the domain.
                                    const position = @as(u64, @bitCast(column[offset])) -% low;
                                    if (position >= domain.span) return false;
                                    const seen: [*]u64 = @ptrCast(@alignCast(state + seen_shift));
                                    seen[domain.offset + @as(usize, @intCast(position / 64))] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                                }
                                continue;
                            }
                            if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                            const at = factor_header + channel * @sizeOf(FactorAggregate) + @offsetOf(FactorAggregate, "total");
                            for (states[0..kept], offsets[0..kept]) |state, offset| {
                                const total: *align(@alignOf(FactorAggregate)) i128 = @ptrCast(@alignCast(state + at));
                                total.* += column[offset];
                            }
                        }
                    }
                    return true;
                }
                /// A dense block whose every key has a record: the channels read
                /// row i into state i. DISTINCT positions come straight from the
                /// stored offsets when the column's hull lies inside its domain
                /// (checked once per scan), else per row as before.
                fn fullBlock(scan: *DistinctScan, states: []const [*]u8, block: usize, lane_stats: *RecordLaneStats,
                    values: *[1024]i64, positions: *[1024]u32) bool {
                    const count = states.len;
                    const seen_shift = (scan.seen_offset - scan.state_offset) * @sizeOf(V.Cell);
                    for (scan.transitions, 0..) |item, channel| {
                        const column = scan.columns[channel];
                        if (scan.distinct[channel]) {
                            lane_stats.bytes += count * column.width;
                            lane_stats.distinct += count;
                            const domain = scan.domains[channel];
                            if (scan.inside[channel]) {
                                column.indexes(block, domain.base, positions[0..count]);
                                for (states, positions[0..count]) |state, position| {
                                    const seen: [*]u64 = @ptrCast(@alignCast(state + seen_shift));
                                    seen[domain.offset + position / 64] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                                }
                                continue;
                            }
                            const low: u64 = @bitCast(domain.base);
                            for (states, column.block(block, values[0..count])) |state, value| {
                                const position = @as(u64, @bitCast(value)) -% low;
                                if (position >= domain.span) return false;
                                const seen: [*]u64 = @ptrCast(@alignCast(state + seen_shift));
                                seen[domain.offset + @as(usize, @intCast(position / 64))] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                            }
                            continue;
                        }
                        if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                        lane_stats.bytes += count * column.width;
                        const at = factor_header + channel * @sizeOf(FactorAggregate) + @offsetOf(FactorAggregate, "total");
                        for (states, column.block(block, values[0..count])) |state, value| {
                            const total: *align(@alignOf(FactorAggregate)) i128 = @ptrCast(@alignCast(state + at));
                            total.* += value;
                        }
                    }
                    return true;
                }
                /// After a dense scan every non-DISTINCT channel counted every row.
                fn denseCounts(scan: *const DistinctScan, records: []const u32) void {
                    for (records) |record| {
                        const bytes: [*]u8 = @ptrCast(&scan.cells[@as(usize, record) + scan.state_offset]);
                        const rows = factorRows(bytes).*;
                        for (factorStates(bytes, scan.transitions.len), 0..) |*state, channel| {
                            if (!scan.distinct[channel]) state.count = rows;
                        }
                    }
                }
                fn begin(scan: *DistinctScan, index: usize) void {
                    if (scan.compact_cells != 0) {
                        @memset(scan.compactBase(index)[0 .. scan.compact_cells * @sizeOf(V.Cell)], 0);
                        return;
                    }
                    const bytes: [*]u8 = @ptrCast(&scan.cells[scan.region_from + scan.delta(index)]);
                    @memset(bytes[0 .. scan.region_cells * @sizeOf(V.Cell)], 0);
                }
                fn range(scan: *DistinctScan, index: usize, _: usize, start: usize, end: usize) bool {
                    if (scan.compact_cells != 0) {
                        switch (scan.key.width) {
                            inline 1, 2, 4 => |key_width| switch (scan.columns[scan.compact_channel].width) {
                                inline 1, 2, 4 => |member_width| switch (scan.compact_sum_count) {
                                    inline 0, 1, 2 => |n| return scan.compactTyped(index, start, end, WidthType(key_width), WidthType(member_width), n),
                                    else => {},
                                },
                                else => {},
                            },
                            else => {},
                        }
                    }
                    if (scan.compact_cells != 0) return switch (scan.compact_sum_count) {
                        0 => scan.compactRange(index, start, end, 0),
                        1 => scan.compactRange(index, start, end, 1),
                        else => scan.compactRange(index, start, end, 2),
                    };
                    if (scan.denseMode()) return scan.denseRange(index, start, end);
                    const table = scan.table;
                    const shift = scan.delta(index);
                    var lane_stats = scan.stats[index];
                    defer scan.stats[index] = lane_stats;
                    var block = start;
                    while (block < end) : (block += 64) {
                        const count = @min(@as(usize, 64), end - block);
                        var selected = liveMask(table, block, count, scan.dense);
                        lane_stats.rows += @popCount(selected);
                        while (selected != 0) {
                            const slot = block + @ctz(selected);
                            selected &= selected - 1;
                            const flags = table.scan_nonnull[slot];
                            if (!scan.key_nonnull and flags & scan.key_bit == 0) continue;
                            const record = scan.mapping[@intCast(@as(u64, @bitCast(scan.key.get(slot))) -% scan.low)];
                            if (record == absent) continue;
                            const base = @as(usize, record) + shift;
                            const bytes: [*]u8 = @ptrCast(&scan.cells[base + scan.state_offset]);
                            factorRows(bytes).* += 1;
                            lane_stats.grouped += 1;
                            const seen: [*]align(@alignOf(V.Cell)) u64 = @ptrCast(&scan.cells[base + scan.seen_offset]);
                            for (scan.transitions, factorStates(bytes, scan.transitions.len), 0..) |item, *channel, channel_index| {
                                if (flags & scan.bits[channel_index] != scan.bits[channel_index]) continue;
                                if (scan.distinct[channel_index]) {
                                    lane_stats.distinct += 1;
                                    const domain = scan.domains[channel_index];
                                    const value = @as(i128, scan.columns[channel_index].get(slot)) - domain.base;
                                    if (value < 0 or value >= domain.span) return false;
                                    const position: usize = @intCast(value);
                                    seen[domain.offset + position / 64] |= @as(u64, 1) << @as(u6, @intCast(position % 64));
                                    continue;
                                }
                                channel.count += 1;
                                if (item.kind == .sum_integer or item.kind == .sum_wide) channel.total += scan.columns[channel_index].get(slot);
                            }
                        }
                    }
                    return true;
                }
            };

            /// Distribute direct fact aggregates over non-throwing unique-key
            /// inner joins. All admission/proof failures retain ordinary SQL.
            /// Scratch scales with the admitted join-key domain, never fact rows.
            noinline fn factorGroup(self:*Query,p:*const B.Plan,outer:?*const E.Context,table:*const S.Table,allow_membership:bool) Error!?List {
                if(p.source_count<2 or p.key_count==0 or p.agg_count==0 or !self.committed_only or !table.summary.valid or
                    table.summary.rows<0 or table.summary.csn>self.snap.csn or table.scan_high!=table.row_high) return null;
                // Every wide integer sum of at most 2^31-1 i64 inputs fits i128.
                // Small configured NUMERIC capacities need their canonical path.
                if(comptime config.numeric_digits<39) return null;
                const join_key=self.pool.nodes[p.sources[1].probe];
                if(join_key.kind!=.column or join_key.level!=0 or join_key.relation!=0 or !value_module.integral(join_key.ty)) return null;
                for(p.sources[1..p.source_count]) |source| {
                    if(!self.factorOperand(source.probe,join_key.column) or !self.factorOn(source.on,join_key.column)) return null;
                }
                for(p.keys[0..p.key_count]) |id| {
                    const key=self.pool.nodes[id];
                    if(key.kind!=.column or key.level!=0 or key.relation==0) return null;
                    const dimension=&self.tables[p.sources[key.relation].table.?];
                    if(!S.summaryKeyType(dimension.columns[key.column].data_type)) return null;
                }
                var transitions:[config.columns]Transition=undefined;
                if(!self.prepareTransitions(p,transitions[0..p.agg_count])) return null;
                for(transitions[0..p.agg_count]) |transition| if(transition.kind==.sum_integer and table.summary.columns[transition.column].nonnull!=0) {
                    const amounts=table.integer_bounds[transition.column];if(!amounts.known) return null;
                    const n=@as(i128,table.summary.rows);
                    if(n*@as(i128,@min(amounts.low,0)) < -9223372036854775808 or n*@as(i128,@max(amounts.high,0))>9223372036854775807) return null;
                };
                var predicates:[config.predicates*2]CompactPredicate=undefined;var predicate_count:usize=0;
                if(!try self.factorPredicates(p.where,table,&predicates,&predicate_count,allow_membership)) return null;
                const bounds=table.integer_bounds[join_key.column];if(!bounds.known) return null;
                const span128=@as(i128,bounds.high)-bounds.low+1;
                const stride=factor_header+p.agg_count*@sizeOf(FactorAggregate);
                const state_cells=(stride+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell);
                const cells_per_key=(stride+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell)+p.key_count+p.agg_count+state_cells+p.width+1;
                const domain_budget=@min((self.work.cell_high-self.work.cell_low)/cells_per_key,(self.work.ref_high-self.work.ref_low)/16);
                if(span128<=0 or span128>domain_budget) return null;
                const span:usize=@intCast(span128);
                const bytes=span*stride;
                const cell_start=self.work.cell_low;const ref_start=self.work.ref_low;
                const partial_at=try self.cells((bytes+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell));
                const partial:[*]u8=@ptrCast(&self.work.cells[partial_at]);@memset(partial[0..bytes],0);
                var slots:usize=2;while(slots<span*2) slots*=2;
                const buckets=try self.refs(slots);@memset(self.work.refs[buckets..][0..slots],absent);
                const tickets=try self.refs(span);var groups:usize=0;
                const key_nonnull=table.summary.columns[join_key.column].nonnull==table.summary.rows;
                const dense=table.summary.rows==@as(i64,@intCast(table.scan_high));
                // Dense nonnull facts can keep their per-key totals in i64.
                // A single narrow sum with range filters uses a fused mask scan.
                var narrow = dense and key_nonnull;
                for (predicates[0..predicate_count]) |predicate| {
                    if (predicate.membership != null or predicate.list_count != 0 or predicate.op == .eq or predicate.op == .ne) {
                        narrow = false;
                        break;
                    }
                }
                var sum_columns: [config.columns]u16 = undefined;
                var sum_count: usize = 0;
                if (narrow) for (transitions[0..p.agg_count]) |transition| {
                    if (transition.kind == .count_star) continue;
                    if (table.summary.columns[transition.column].nonnull != table.summary.rows) {
                        narrow = false;
                        break;
                    }
                    if (transition.kind == .count) continue;
                    if (!sumPrefixesFitI64(table, transition.column)) {
                        narrow = false;
                        break;
                    }
                    sum_columns[sum_count] = transition.column;
                    sum_count += 1;
                };
                if (predicate_count != 0 and sum_count != 1) narrow = false;
                // The narrow totals must leave the admitted group scratch intact.
                if (narrow and (span * (1 + sum_count) * @sizeOf(i64) / @sizeOf(V.Cell) + 2) * 2 > self.work.cell_high - self.work.cell_low) narrow = false;
                if (narrow) {
                    const totals = try self.narrowFold(table, join_key.column, bounds.low, span, sum_columns[0..sum_count], predicates[0..predicate_count]);
                    for (0..span) |key_index| {
                        const rows = totals[key_index];
                        if (rows == 0) continue;
                        const at = partial + key_index * stride;
                        factorRows(at).* = rows;
                        var channel: usize = 0;
                        for (transitions[0..p.agg_count], factorStates(at, p.agg_count)) |transition, *state| {
                            state.count = rows;
                            if (transition.kind == .sum_integer or transition.kind == .sum_wide) {
                                state.total = totals[(1 + channel) * span + key_index];
                                channel += 1;
                            }
                        }
                    }
                } else if (dense and key_nonnull and try self.foldFactorSummary(table, join_key.column, bounds.low, span,
                    predicates[0..predicate_count], transitions[0..p.agg_count], partial, stride)) {} else {
                    var factor_scan: FactorScan = .{ .table = table, .predicates = predicates[0..predicate_count], .transitions = transitions[0..p.agg_count],
                        .key = S.scanColumn(table, join_key.column), .key_bit = @as(u64, 1) << @intCast(join_key.column),
                        .key_nonnull = key_nonnull, .dense = dense, .low = @bitCast(bounds.low), .stride = stride, .bytes = bytes, .main = partial,
                        .shadow = undefined, .lane_bytes = laneStride(bytes) };
                    for (transitions[0..p.agg_count], 0..) |transition, index| {
                        factor_scan.columns[index] = S.scanColumn(table, transition.column);
                        factor_scan.bits[index] = if (transition.kind == .count_star) 0 else @as(u64, 1) << @intCast(transition.column);
                    }
                    const helpers = self.laneHelpersFor(table.scan_high, factor_scan.lane_bytes);
                    factor_scan.shadow = try self.laneStates(helpers, factor_scan.lane_bytes);
                    const lanes = try self.runLanes(FactorScan, &factor_scan, table.scan_high, helpers);
                    for (0..lanes) |index| {
                        const lane_stats = factor_scan.stats[index];
                        self.work.stream_stats.rows += lane_stats.rows;
                        self.work.stream_stats.factor_selected_rows += lane_stats.selected;
                        self.work.stream_stats.factor_sparse_predicates += lane_stats.sparse;
                        self.work.stream_stats.presence_rejected_blocks += lane_stats.rejected;
                        if (index == 0) continue;
                        const add = factor_scan.lane(index);
                        for (0..span) |key_index| {
                            const from = add + key_index * stride;
                            if (factorRows(from).* == 0) continue;
                            const into = partial + key_index * stride;
                            factorRows(into).* += factorRows(from).*;
                            for (factorStates(into, p.agg_count), factorStates(from, p.agg_count)) |*state, value| {
                                state.count += value.count;
                                state.total += value.total;
                            }
                        }
                    }
                }
                var ctx=self.context(outer);var fact:[config.columns]V.Cell=undefined;
                var tuple_rows: TupleRows = undefined;
                var key_cells:[config.columns]*const V.Cell=undefined;
                for(0..span) |key_index| {
                    const input=partial+key_index*stride;if(factorRows(input).*==0) continue;
                    self.work.stream_stats.factor_keys+=1;
                    fact[join_key.column]=.{.integer=@intCast(@as(i128,bounds.low)+key_index)};ctx.row=null;ctx.tuple[0]=&fact;
                    var matched=true;
                    for(p.sources[1..p.source_count],1..) |source,stage| {
                        try self.session.checkpoint();var temporary:V.Cell=undefined;
                        const key=try E.evalRef(&ctx,source.probe,&temporary);
                        if(key.*==.null_value) {matched=false;break;}
                        self.work.stream_stats.dimension_probes+=1;
                        const dimension=&self.tables[source.table.?];
                        const visible=S.lookupVersionAt(dimension,key,self.snap) orelse {matched=false;break;};
                        ctx.tuple[stage]=S.borrowVersionRow(dimension,visible,&tuple_rows[stage]);
                        if(source.on!=none and (try E.truth(&ctx,source.on))!=true) {matched=false;break;}
                    }
                    if(!matched) continue;
                    var hash:usize=2166136261;
                    for(p.keys[0..p.key_count],0..) |id,column| {
                        key_cells[column]=E.columnRef(&ctx,&self.pool.nodes[id]);
                        hash=(hash^(if(key_cells[column].*==.null_value) @as(usize,0x9e3779b9) else V.hash(key_cells[column])))*%16777619;
                    }
                    var bucket=hash&(slots-1);var group_at:u32=undefined;
                    while(true) {
                        try self.session.checkpoint();self.work.stream_stats.probes+=1;
                        const found=self.work.refs[buckets+bucket];
                        if(found==absent) {
                            group_at=try self.cells(p.key_count+p.agg_count+state_cells);
                            for(key_cells[0..p.key_count],0..) |key,column| self.work.cells[group_at+column]=key.*;
                            const state_bytes:[*]u8=@ptrCast(&self.work.cells[group_at+p.key_count+p.agg_count]);@memset(state_bytes[0..stride],0);
                            self.work.refs[buckets+bucket]=group_at;self.work.refs[tickets+groups]=group_at;groups+=1;break;
                        }
                        var equal=true;for(key_cells[0..p.key_count],0..) |key,column| if(V.compare(key,&self.work.cells[found+column])!=0) {equal=false;break;};
                        if(equal) {group_at=found;break;}bucket=(bucket+1)&(slots-1);
                    }
                    const output:[*]u8=@ptrCast(&self.work.cells[group_at+p.key_count+p.agg_count]);
                    factorRows(output).*+=factorRows(input).*;
                    for(factorStates(input,p.agg_count),factorStates(output,p.agg_count)) |value,*state| {state.count+=value.count;state.total+=value.total;}
                }
                if(groups!=0) {
                    const scratch=try self.refs(groups);const sorter:GroupSorter=.{.query=self,.width=p.key_count};
                    if(self.topGroupRows(p)==null) _=try sort_module.mergeSort(self.work.refs[tickets..][0..groups],self.work.refs[scratch..][0..groups],&sorter);
                }
                var out:List=.{};
                for(self.work.refs[tickets..][0..groups]) |at| {
                    const bytes_at:[*]u8=@ptrCast(&self.work.cells[at+p.key_count+p.agg_count]);var states:[config.columns]Accumulator=undefined;
                    for(factorStates(bytes_at,p.agg_count),transitions[0..p.agg_count],states[0..p.agg_count]) |value,transition,*state| {
                        state.*=.{.count=value.count,.wide=value.total,.integer=if(transition.kind==.sum_integer) @intCast(value.total) else 0};
                    }
                    try self.projectGroup(p,at,states[0..p.agg_count],outer,&out);
                }
                const result=try self.finish(p,out);
                self.work.stream_stats.factor_plans+=1;self.work.stream_stats.groups+=groups;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,self.work.cell_low-cell_start);
                self.work.stream_stats.scratch_refs=@max(self.work.stream_stats.scratch_refs,self.work.ref_low-ref_start);
                return result;
            }

            const NestedInput=enum {none,key,rows,total};
            /// `list_count != 0`: input IN (items) with op .eq, NOT IN with .ne.
            const NestedPredicate=struct {input:NestedInput,op:ast.Op,value:i64,list_head:u16=0,list_count:u8=0,pool:?*const Ast.Pool=null};
            fn nestedPasses(predicate:NestedPredicate,input:i128) bool {
                if(predicate.list_count!=0) return listHas(predicate.pool.?,predicate.list_head,predicate.list_count,input)==(predicate.op==.eq);
                return switch(predicate.op){.eq=>input==predicate.value,.ne=>input!=predicate.value,.lt=>input<predicate.value,
                    .le=>input<=predicate.value,.gt=>input>predicate.value,.ge=>input>=predicate.value,else=>unreachable};
            }
            const NestedAggregate=struct {total:i128 align(@alignOf(V.Cell))=0,extreme:i128 align(@alignOf(V.Cell))=0,count:i64=0};
            fn nestedStates(bytes:[*]u8,count:usize) []NestedAggregate {
                const pointer:[*]NestedAggregate=@ptrCast(@alignCast(bytes+factor_header));return pointer[0..count];
            }
            fn nestedInput(self:*const Query,first:u16,outputs:[]const NestedInput) NestedInput {
                var id=first;
                for(0..config.expr_depth) |_| {
                    const node=self.pool.nodes[id];
                    if(node.kind==.cast and node.ty==.numeric and node.typmod<0 and !node.domain_cast) {id=node.a;continue;}
                    if(node.kind==.column and node.level==0 and node.relation==0 and node.column<outputs.len) return outputs[node.column];
                    return .none;
                }
                return .none;
            }
            fn nestedLiteral(self:*const Query,first:u16) ?i64 {
                var id=first;
                for(0..config.expr_depth) |_| {
                    const node=self.pool.nodes[id];
                    if(node.kind==.cast and node.ty==.numeric and node.typmod<0 and !node.domain_cast) {id=node.a;continue;}
                    return integerOperand(&node,self.session);
                }
                return null;
            }

            fn nestedThreshold(self: *Query, id: u16, op: ast.Op, allow_scalar: bool) Error!?i64 {
                if (self.nestedLiteral(id)) |value| return value;
                if (!allow_scalar) return null;
                const node = &self.pool.nodes[id];
                if (node.kind != .scalar_subquery or node.func == .array_subquery) return null;
                const plan = &self.plans.items[@intCast(node.integer)];
                if (plan.correlated or plan.decor.count != 0 or plan.count != 1) return null;
                const evaluation_context = self.context(null);
                const value = try subquery(self, &evaluation_context, id);
                return switch (value) {
                    .integer => value.integer,
                    .numeric => integerBound(op, &value.numeric),
                    else => null,
                };
            }

            /// The scalar global AVG(SUM(value) GROUP BY key) can read the
            /// consumer's buckets if both producers cover the same rows and
            /// use the same grouping and SUM input. Compare the integer
            /// bucket to the canonical NUMERIC average rounded in the
            /// appropriate direction.
            fn nestedAveragePredicate(self: *const Query, term: u16, outputs: []const NestedInput, source: B.Source,
                producer: *const B.Plan, key_column: u16, sum_index: usize, sum_column: u16, table: *const S.Table) ?NestedPredicate {
                if (term == none) return null;
                const cmp = &self.pool.nodes[term];
                if (cmp.kind != .binary) return null;
                var op = cmp.op;
                var operand = cmp.b;
                if (self.nestedInput(cmp.a, outputs) != .total) {
                    if (self.nestedInput(cmp.b, outputs) != .total) return null;
                    operand = cmp.a;
                    op = switch (op) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => return null };
                }
                switch (op) { .lt, .le, .gt, .ge => {}, else => return null }
                const sublink = &self.pool.nodes[operand];
                if (sublink.kind != .scalar_subquery or sublink.ty != .numeric or sublink.func == .array_subquery) return null;
                const avg = &self.plans.items[@intCast(sublink.integer)];
                if (!nestedProducerShape(avg) or avg.decor.count != 0 or avg.where != none or avg.key_count != 0 or
                    avg.count != 1 or avg.agg_count != 1) return null;
                const average_agg = &avg.aggs[0];
                if (average_agg.kind != .avg or average_agg.filter != none or average_agg.distinct or average_agg.ty != .numeric) return null;
                const target = &self.pool.nodes[avg.targets[0]];
                if (target.kind != .column or target.level != 0 or target.relation != group_relation or target.column != 0) return null;
                const argument = &self.pool.nodes[average_agg.arg];
                if (argument.kind != .column or argument.level != 0 or argument.relation != 0) return null;
                const input = avg.sources[0];
                if (input.table != null or input.view != null or input.lateral) return null;
                if (source.cte != B.no_cte) {
                    if (input.cte != source.cte or argument.column >= outputs.len or outputs[argument.column] != .total) return null;
                } else {
                    if (input.cte != B.no_cte or input.plan == none) return null;
                    const other = &self.plans.items[input.plan];
                    if (!nestedProducerShape(other) or other.key_count != 1 or other.agg_count != 1 or
                        other.sources[0].table != producer.sources[0].table or !self.factPredicateProven(other.where, table) or
                        argument.column >= other.count) return null;
                    const other_key = &self.pool.nodes[other.keys[0]];
                    if (other_key.kind != .column or other_key.level != 0 or other_key.relation != 0 or other_key.column != key_column) return null;
                    const other_sum = &other.aggs[0];
                    if (other_sum.kind != .sum or other_sum.ty != producer.aggs[sum_index].ty or other_sum.distinct or other_sum.filter != none) return null;
                    const value = &self.pool.nodes[other_sum.arg];
                    if (value.kind != .column or value.level != 0 or value.relation != 0 or value.column != sum_column) return null;
                    const item = &self.pool.nodes[other.targets[argument.column]];
                    if (item.kind != .column or item.level != 0 or item.relation != group_relation or item.column != 1) return null;
                }
                return .{ .input = .total, .op = op, .value = 0 };
            }

            fn nestedProducerShape(p: *const B.Plan) bool {
                return partable(p) and p.grouped and !p.correlated and p.source_count == 1 and p.having == none and
                    p.order_count == 0 and p.distinct == .none and p.limit == 0xffffffffffffffff and p.offset == 0 and
                    !p.with_ties and p.set_call_count == 0 and p.planned_error == null;
            }
            fn nestedPredicates(self:*Query,id:u16,outputs:[]const NestedInput,out:[]NestedPredicate,used:*usize,allow_scalar:bool) Error!bool {
                if(id==none) return true;
                const node=self.pool.nodes[id];
                if(node.kind==.and_op) return (try self.nestedPredicates(node.a,outputs,out,used,allow_scalar)) and (try self.nestedPredicates(node.b,outputs,out,used,allow_scalar));
                if(used.*==out.len) return false;
                if(node.kind==.in_list) {
                    const input=self.nestedInput(node.a,outputs);if(input==.none) return false;
                    var count:usize=0;var item=node.b;
                    while(item!=none):(item=self.pool.nodes[item].next) {
                        if(self.pool.nodes[item].kind!=.int_literal) return false;
                        count+=1;if(count>max_list_items) return false;
                    }
                    if(count==0) return false;
                    out[used.*]=.{.input=input,.op=if(node.negated) .ne else .eq,.value=self.pool.nodes[node.b].integer,
                        .list_head=node.b,.list_count=@intCast(count),.pool=self.pool};
                    used.*+=1;return true;
                }
                if(node.kind!=.binary) return false;
                var op=node.op;switch(op){.eq,.ne,.lt,.le,.gt,.ge=>{},else=>return false}
                var input=self.nestedInput(node.a,outputs);
                var operand = node.b;
                if(input==.none) {
                    input=self.nestedInput(node.b,outputs);
                    operand = node.a;
                    op=switch(op){.lt=>.gt,.le=>.ge,.gt=>.lt,.ge=>.le,else=>op};
                }
                if(input==.none) return false;
                const threshold = (try self.nestedThreshold(operand, op, allow_scalar)) orelse return false;
                out[used.*]=.{.input=input,.op=op,.value=threshold};used.*+=1;return true;
            }
            fn nestedValue(input:NestedInput,key:i64,bucket:*const NarrowBucket) i128 {
                return switch(input){.key=>key,.rows=>bucket.rows,.total=>bucket.total,.none=>unreachable};
            }

            /// The consumer side of nestedFactorGroup from the dimension's
            /// committed projection: one sequential pass over the dimension's
            /// slots meets every producer key it holds (a primary key matches at
            /// most one slot), with its group keys from narrow or dictionary
            /// columns. No probe or version row per key. Null when the ON
            /// clause or a group key needs version rows.
            fn projectedNestedGroups(self: *Query, p: *const B.Plan, partial: []const NarrowBucket, low: i64, predicates: []const NestedPredicate,
                dimension: *const S.Table, inputs: []const NestedInput, state_cells: usize, stride: usize,
                buckets: u32, slots: usize, tickets: u32) Error!?usize {
                if (comptime !S.compact_enabled) return null;
                if (p.key_count == 0 or p.key_count > 4 or p.source_count != 2) return null;
                const pk = dimension.primary_column orelse return null;
                if (!self.currentProjection(dimension) or !keyColumn(dimension, pk) or !self.onIsProbe(p.sources[1], pk, 1)) return null;
                var key_columns: [4]u16 = undefined;
                var codes: [4]?S.TextCodes = @splat(null);
                for (p.keys[0..p.key_count], 0..) |id, index| {
                    const key = self.pool.nodes[id];
                    if (key.kind != .column or key.level != 0 or key.relation != 1 or key.column >= dimension.column_count) return null;
                    switch (dimension.columns[key.column].data_type) {
                        .integer, .integer32, .smallint, .oid, .date => {},
                        .text, .varchar => codes[index] = S.textCodes(dimension, key.column) orelse return null,
                        else => return null,
                    }
                    key_columns[index] = key.column;
                }
                // One group key from a dictionary: a group per code, no hashing per key.
                var code_groups: u32 = 0;
                if (p.key_count == 1) if (codes[0]) |view| {
                    code_groups = try self.refs(@max(view.count, 1));
                    @memset(self.work.refs[code_groups..][0..@max(view.count, 1)], absent);
                };
                const key_values = S.scanColumn(dimension, pk);
                const dense = dimension.summary.rows == @as(i64, @intCast(dimension.scan_high));
                var groups: usize = 0;
                var key_cells: [4]V.Cell = undefined;
                var block: usize = 0;
                while (block < dimension.scan_high) : (block += 64) {
                    const count = @min(@as(usize, 64), dimension.scan_high - block);
                    try self.session.checkpoints(count);
                    var live = liveMask(dimension, block, count, dense);
                    slots_loop: while (live != 0) {
                        const slot = block + @ctz(live);
                        live &= live - 1;
                        const key_value = key_values.get(slot);
                        const offset = @as(i128, key_value) - low;
                        if (offset < 0 or offset >= partial.len) continue;
                        const value = &partial[@intCast(offset)];
                        if (value.rows == 0) continue;
                        self.work.stream_stats.nested_factor_keys += 1;
                        for (predicates) |predicate| {
                            if (!nestedPasses(predicate, nestedValue(predicate.input, key_value, value))) continue :slots_loop;
                        }
                        var group_at: u32 = absent;
                        const cached = code_groups != 0 and dimension.scan_nonnull[slot] & (@as(u64, 1) << @intCast(key_columns[0])) != 0;
                        if (cached) group_at = self.work.refs[code_groups + codes[0].?.codes[slot]];
                        if (group_at == absent) {
                            for (key_columns[0..p.key_count], 0..) |column, index| {
                                key_cells[index] = if (dimension.scan_nonnull[slot] & (@as(u64, 1) << @intCast(column)) == 0) .null_value
                                    else if (codes[index]) |view| .{ .text = V.Text.fromValueBytes(view.text(view.codes[slot])) }
                                    else slotCell(dimension, column, slot);
                            }
                            var hash: usize = 2166136261;
                            for (key_cells[0..p.key_count]) |*cell| hash = (hash ^ (if (cell.* == .null_value) @as(usize, 0x9e3779b9) else V.hash(cell))) *% 16777619;
                            var bucket = hash & (slots - 1);
                            while (true) : (bucket = (bucket + 1) & (slots - 1)) {
                                try self.session.checkpoint();
                                self.work.stream_stats.probes += 1;
                                const found = self.work.refs[buckets + bucket];
                                if (found == absent) {
                                    group_at = try self.cells(p.key_count + p.agg_count + state_cells);
                                    for (key_cells[0..p.key_count], 0..) |cell, column| self.work.cells[group_at + column] = cell;
                                    const bytes: [*]u8 = @ptrCast(&self.work.cells[group_at + p.key_count + p.agg_count]);
                                    @memset(bytes[0..stride], 0);
                                    self.work.refs[buckets + bucket] = group_at;
                                    self.work.refs[tickets + groups] = group_at;
                                    groups += 1;
                                    break;
                                }
                                var equal = true;
                                for (key_cells[0..p.key_count], 0..) |*cell, column| if (V.compare(cell, &self.work.cells[found + column]) != 0) {
                                    equal = false;
                                    break;
                                };
                                if (equal) {
                                    group_at = found;
                                    break;
                                }
                            }
                            if (cached) self.work.refs[code_groups + codes[0].?.codes[slot]] = group_at;
                        }
                        const bytes: [*]u8 = @ptrCast(&self.work.cells[group_at + p.key_count + p.agg_count]);
                        factorRows(bytes).* += 1;
                        for (p.aggs[0..p.agg_count], inputs, nestedStates(bytes, p.agg_count)) |agg, input, *state| {
                            if (agg.kind == .count_star or agg.kind == .count) {
                                state.count += 1;
                                continue;
                            }
                            const scalar = nestedValue(input, key_value, value);
                            if (agg.kind == .min or agg.kind == .max) state.extreme = if (state.count == 0) scalar else if (agg.kind == .min) @min(state.extreme, scalar) else @max(state.extreme, scalar)
                            else state.total += scalar;
                            state.count += 1;
                        }
                    }
                }
                self.work.stream_stats.projected_maps += 1;
                return groups;
            }

            /// The consumer side of nestedFactorGroup on lanes: each producer
            /// key's predicates, unique-key probe, ON test and group key tuple,
            /// interned in lane-private dictionaries. `assign` receives
            /// (lane << 16 | lane group) per kept key.
            const NestedMapLanes = struct {
                dimension: *const S.Table,
                pool: *const Ast.Pool,
                snap: storage.Snapshot,
                context: E.Context,
                on: u16,
                group_keys: []const u16,
                probe_column: u16,
                low: i64,
                partial: [*]const NarrowBucket,
                predicates: []const NestedPredicate,
                assign: [*]u32,
                dictionaries: [*]u8,
                dictionary_bytes: usize,
                labels: [*]V.Cell,
                prefetch: [config.columns + 1]u16 = undefined,
                prefetch_count: usize = 0,
                kept: [max_scan_lanes]usize = @splat(0),
                probes: [max_scan_lanes]usize = @splat(0),
                fn dictionary(scan: *const NestedMapLanes, index: usize) *LaneDictionary {
                    return @ptrCast(@alignCast(scan.dictionaries + index * scan.dictionary_bytes));
                }
                fn laneLabels(scan: *const NestedMapLanes, index: usize) [*]V.Cell {
                    return scan.labels + index * lane_labels * scan.group_keys.len;
                }
                fn begin(scan: *NestedMapLanes, index: usize) void {
                    const lane = scan.dictionary(index);
                    @memset(&lane.slots, 0);
                    lane.count = 0;
                }
                fn range(scan: *NestedMapLanes, index: usize, _: usize, start: usize, end: usize) bool {
                    const lane = scan.dictionary(index);
                    const labels = scan.laneLabels(index);
                    const width = scan.group_keys.len;
                    var ctx = scan.context;
                    var producer_cells: [config.columns]V.Cell = undefined;
                    var dimension_row: S.VersionRowScratch = undefined;
                    var key_cells: [config.columns]*const V.Cell = undefined;
                    keys: for (start..end) |key_index| {
                        scan.assign[key_index] = absent;
                        if (key_index + prefetch_keys < end and scan.partial[key_index + prefetch_keys].rows != 0)
                            S.prefetchKey(scan.dimension, @intCast(@as(i128, scan.low) + key_index + prefetch_keys), scan.prefetch[0..scan.prefetch_count]);
                        const value = &scan.partial[key_index];
                        if (value.rows == 0) continue;
                        scan.kept[index] += 1;
                        const key_value: i64 = @intCast(@as(i128, scan.low) + key_index);
                        for (scan.predicates) |predicate| {
                            if (!nestedPasses(predicate, nestedValue(predicate.input, key_value, value))) continue :keys;
                        }
                        producer_cells[scan.probe_column] = .{ .integer = key_value };
                        ctx.row = null;
                        ctx.tuple[0] = &producer_cells;
                        scan.probes[index] += 1;
                        const visible = S.lookupVersionAt(scan.dimension, &producer_cells[scan.probe_column], scan.snap) orelse continue;
                        ctx.tuple[1] = S.borrowVersionRow(scan.dimension, visible, &dimension_row);
                        switch (laneTruth(&ctx, scan.pool, scan.on)) {
                            .yes => {},
                            .no, .unknown => continue,
                            .unsupported => return false,
                        }
                        var lane_hash: usize = 2166136261;
                        for (scan.group_keys, 0..) |id, column| {
                            key_cells[column] = E.columnRef(&ctx, &scan.pool.nodes[id]);
                            lane_hash = (lane_hash ^ laneHash(key_cells[column])) *% 16777619;
                        }
                        var slot = lane_hash & (lane_label_slots - 1);
                        const local: u32 = probe: while (true) : (slot = (slot + 1) & (lane_label_slots - 1)) {
                            const entry = lane.slots[slot];
                            if (entry == 0) {
                                if (lane.count == lane_labels) return false;
                                const created: u32 = @intCast(lane.count);
                                var hash: usize = 2166136261;
                                for (key_cells[0..width], 0..) |cell, column| {
                                    labels[created * width + column] = cell.*;
                                    hash = (hash ^ globalHash(cell)) *% 16777619;
                                }
                                lane.hashes[created] = hash;
                                lane.slots[slot] = created + 1;
                                lane.count += 1;
                                break :probe created;
                            }
                            for (key_cells[0..width], 0..) |cell, column| {
                                if (!laneSame(cell, &labels[(entry - 1) * width + column])) continue :probe;
                            }
                            break :probe entry - 1;
                        };
                        scan.assign[key_index] = @as(u32, @intCast(index)) << 16 | local;
                    }
                    return true;
                }
            };

            fn laneNestedGroups(self: *Query, p: *const B.Plan, partial: []const NarrowBucket, low: i64, predicates: []const NestedPredicate,
                probe_column: u16, dimension: *const S.Table, inputs: []const NestedInput, state_cells: usize, stride: usize,
                buckets: u32, slots: usize, tickets: u32) Error!?usize {
                if (p.key_count > 4) return null;
                const span = partial.len;
                // A key resolves a unique-key probe: several scan rows of work.
                const helpers = self.laneHelpers(span *| 8);
                if (span < lane_map_min_keys or span > 0xffffffff) return null;
                const lanes_wanted = helpers + 1;
                const dictionary_bytes = laneStride(@sizeOf(LaneDictionary));
                const lane_cells = lanes_wanted * (dictionary_bytes / @sizeOf(V.Cell) + lane_labels * p.key_count);
                if (lane_cells > (self.work.cell_high - self.work.cell_low) / 2 or span > (self.work.ref_high - self.work.ref_low) / 2) return null;
                const at = self.mark();
                const assign = try self.refs(span);
                const dictionary_cells = try self.cells(lanes_wanted * dictionary_bytes / @sizeOf(V.Cell));
                const label_cells = try self.cells(lanes_wanted * lane_labels * p.key_count);
                var scan: NestedMapLanes = .{ .dimension = dimension, .pool = self.pool, .snap = self.snap, .context = self.context(null),
                    .on = p.sources[1].on, .group_keys = p.keys[0..p.key_count], .probe_column = probe_column, .low = low,
                    .partial = partial.ptr, .predicates = predicates, .assign = self.work.refs[assign..].ptr,
                    .dictionaries = @ptrCast(&self.work.cells[dictionary_cells]), .dictionary_bytes = dictionary_bytes,
                    .labels = self.work.cells[label_cells..].ptr };
                if (dimension.primary_column) |column| {
                    scan.prefetch[0] = @intCast(column);
                    scan.prefetch_count = 1;
                }
                for (p.keys[0..p.key_count]) |id| {
                    const key = self.pool.nodes[id];
                    if (key.relation != 1 or key.level != 0) continue;
                    scan.prefetch[scan.prefetch_count] = key.column;
                    scan.prefetch_count += 1;
                }
                scan.begin(0);
                const lanes = self.runLanesChunked(NestedMapLanes, &scan, span, helpers, 2048) catch |err| {
                    if (err != error.WorkspaceCapacity) return err;
                    self.release(at);
                    return null;
                };
                var groups: usize = 0;
                var kept: usize = 0;
                for (0..lanes) |index| {
                    kept += scan.kept[index];
                    self.work.stream_stats.dimension_probes += scan.probes[index];
                    const lane = scan.dictionary(index);
                    const labels = scan.laneLabels(index);
                    for (0..lane.count) |local| {
                        const key_cells = labels[local * p.key_count ..][0..p.key_count];
                        var bucket = lane.hashes[local] & (slots - 1);
                        const group_at: u32 = probe: while (true) : (bucket = (bucket + 1) & (slots - 1)) {
                            try self.session.checkpoint();
                            self.work.stream_stats.probes += 1;
                            const found = self.work.refs[buckets + bucket];
                            if (found == absent) {
                                const created = try self.cells(p.key_count + p.agg_count + state_cells);
                                for (key_cells, 0..) |cell, column| self.work.cells[created + column] = cell;
                                const bytes: [*]u8 = @ptrCast(&self.work.cells[created + p.key_count + p.agg_count]);
                                @memset(bytes[0..stride], 0);
                                self.work.refs[buckets + bucket] = created;
                                self.work.refs[tickets + groups] = created;
                                groups += 1;
                                break :probe created;
                            }
                            for (key_cells, 0..) |*cell, column| {
                                if (V.compare(cell, &self.work.cells[found + column]) != 0) continue :probe;
                            }
                            break :probe found;
                        };
                        lane.slots[local] = group_at;
                    }
                }
                try self.session.checkpoints(kept);
                self.work.stream_stats.nested_factor_keys += kept;
                if (lanes > 1) self.work.stream_stats.lane_maps += 1;
                for (self.work.refs[assign..][0..span], partial, 0..) |entry, *value, index| {
                    if (entry == absent) continue;
                    const group_at = scan.dictionary(entry >> 16).slots[entry & 0xffff];
                    const key_value: i64 = @intCast(@as(i128, low) + index);
                    const bytes: [*]u8 = @ptrCast(&self.work.cells[group_at + p.key_count + p.agg_count]);
                    factorRows(bytes).* += 1;
                    for (p.aggs[0..p.agg_count], inputs[0..p.agg_count], nestedStates(bytes, p.agg_count)) |agg, input, *state| {
                        if (agg.kind == .count_star or agg.kind == .count) {
                            state.count += 1;
                            continue;
                        }
                        const scalar = nestedValue(input, key_value, value);
                        if (agg.kind == .min or agg.kind == .max) state.extreme = if (state.count == 0) scalar else if (agg.kind == .min) @min(state.extreme, scalar) else @max(state.extreme, scalar)
                        else state.total += scalar;
                        state.count += 1;
                    }
                }
                return groups;
            }

            /// Carry a non-null COUNT/SUM producer directly into a grouped
            /// unique-key consumer. No producer Cell table or NUMERIC per key.
            noinline fn nestedFactorGroup(self:*Query,p:*const B.Plan,outer:?*const E.Context,allow_scalar:bool) Error!?List {
                if(!allAggregatesRequired(p)) return null;
                if(outer!=null or p.set_op!=.none or p.correlated or !p.grouped or p.source_count!=2 or p.key_count==0 or p.agg_count==0 or !self.committed_only) return null;
                if(comptime config.numeric_digits<39) return null;
                const source=p.sources[0];var producer_id=source.plan;
                var references: usize = 1;
                if(source.table!=null or source.view!=null or p.sources[1].table==null or p.sources[1].join!=.inner or p.sources[1].probe==none) return null;
                if(source.cte!=B.no_cte) {
                    // Leave recursive and shared producer lifetimes intact.
                    // A scalar average may be the second and final consumer.
                    for(self.plans.ctes[0..self.plans.cte_len]) |definition| if(definition.recursive) {return null;};
                    if(self.work.ctes[source.cte].state!=.idle) return null;
                    references = 0;
                    for(self.plans.items[0..self.plans.len]) |plan| for(plan.sources[0..plan.source_count]) |item| {references+=@intFromBool(item.cte==source.cte);};
                    if (references != 1 and (!allow_scalar or references != 2)) return null;
                    producer_id=self.plans.ctes[source.cte].plan;
                }
                if(producer_id==none) return null;
                const producer=&self.plans.items[producer_id];
                if (!nestedProducerShape(producer) or producer.sources[0].table == null or producer.key_count != 1 or
                    producer.agg_count == 0 or producer.agg_count > 2) return null;
                const table=&self.tables[producer.sources[0].table.?];
                if (!S.hasCompactScan(table) or !table.summary.valid or table.summary.rows < 0 or table.summary.csn > self.snap.csn or table.scan_high != table.row_high or
                    !self.factPredicateProven(producer.where, table)) return null;
                const key=self.pool.nodes[producer.keys[0]];
                if(key.kind!=.column or key.level!=0 or key.relation!=0 or !value_module.integral(key.ty)) return null;
                var transitions:[2]Transition=undefined;
                if(!self.prepareTransitionsMode(producer,transitions[0..producer.agg_count],false,true)) return null;
                const count_index: ?usize = if (producer.agg_count == 1) null else if (transitions[0].kind == .count_star) 0 else 1;
                if (count_index) |index| if (transitions[index].kind != .count_star) return null;
                const sum_index = if (count_index) |index| 1 - index else 0;
                if (producer.aggs[sum_index].kind != .sum) return null;
                if(transitions[sum_index].kind!=.sum_integer and transitions[sum_index].kind!=.sum_wide) return null;
                const sum_column=transitions[sum_index].column;
                // The narrow producer state represents every prefix exactly.
                // Nullable measures need a separate non-null count; defer those
                // to the canonical executor rather than treating NULL as zero.
                if(table.summary.columns[sum_column].nonnull!=table.summary.rows) return null;
                const amounts=table.integer_bounds[sum_column];const bounds=table.integer_bounds[key.column];if(!amounts.known or !bounds.known) return null;
                const n=@as(i128,table.summary.rows);const low=n*@as(i128,@min(amounts.low,0));const high=n*@as(i128,@max(amounts.high,0));
                if(low < -9223372036854775808 or high>9223372036854775807) return null;
                var outputs:[config.columns]NestedInput=undefined;
                for(producer.targets[0..producer.count],0..) |id,column| {
                    const target=self.pool.nodes[id];
                    if(target.kind!=.column or target.level!=0 or target.relation!=group_relation) return null;
                    outputs[column] = if (target.column == 0) .key else if (target.column == 1 + sum_index) .total else
                        if (count_index != null and target.column == 1 + count_index.?) .rows else return null;
                }
                const probe=self.pool.nodes[p.sources[1].probe];
                if(probe.kind!=.column or probe.level!=0 or probe.relation!=0 or probe.column>=producer.count or outputs[probe.column]!=.key or !self.factorOn(p.sources[1].on,probe.column)) return null;
                const dimension=&self.tables[p.sources[1].table.?];
                for(p.keys[0..p.key_count]) |id| {
                    const group_key=self.pool.nodes[id];
                    if(group_key.kind!=.column or group_key.level!=0 or group_key.relation!=1 or !S.summaryKeyType(dimension.columns[group_key.column].data_type)) return null;
                }
                var inputs:[config.columns]NestedInput=undefined;
                for(p.aggs[0..p.agg_count],0..) |agg,index| {
                    if(agg.distinct or agg.filter!=none) return null;
                    if(agg.kind==.count_star) {inputs[index]=.none;continue;}
                    if(agg.kind!=.count and agg.kind!=.sum and agg.kind!=.avg and agg.kind!=.min and agg.kind!=.max) return null;
                    const input=self.pool.nodes[agg.arg];
                    if(input.kind!=.column or input.level!=0 or input.relation!=0 or input.column>=producer.count) return null;
                    inputs[index]=outputs[input.column];
                    if(agg.kind==.sum and agg.ty==.int8) {
                        const lower:i128=switch(inputs[index]){.key=>@min(bounds.low,0),.rows=>0,.total=>low,.none=>unreachable};
                        const upper:i128=switch(inputs[index]){.key=>@max(bounds.high,0),.rows=>n,.total=>high,.none=>unreachable};
                        if(n*lower < -9223372036854775808 or n*upper>9223372036854775807) return null;
                    }
                }
                var predicates:[config.predicates]NestedPredicate=undefined;var predicate_count:usize=0;
                const key_nonnull = table.summary.columns[key.column].nonnull == table.summary.rows;
                const average = if (allow_scalar and key_nonnull)
                    self.nestedAveragePredicate(p.where, outputs[0..producer.count], source, producer, key.column, sum_index, sum_column, table)
                    else null;
                if (average == null) {
                    if (references != 1 or !try self.nestedPredicates(p.where, outputs[0..producer.count], &predicates, &predicate_count, allow_scalar))
                        return null;
                }
                const stride=factor_header+p.agg_count*@sizeOf(NestedAggregate);const state_cells=(stride+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell);
                const per_key=1+p.key_count+p.agg_count+state_cells+p.width+1;
                const domain_budget=@min((self.work.cell_high-self.work.cell_low)/per_key,(self.work.ref_high-self.work.ref_low)/16);
                // Admission is in caller-owned bytes and handles, never a new
                // compile-time SQL row ceiling. Conservative extrema can decline.
                const span128=@as(i128,bounds.high)-bounds.low+1;if(span128<=0 or span128>domain_budget) return null;
                const span:usize=@intCast(span128);const cell_start=self.work.cell_low;const ref_start=self.work.ref_low;
                const partial_at=try self.cells((span*@sizeOf(NarrowBucket)+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell));
                const partial_ptr:[*]NarrowBucket=@ptrCast(@alignCast(&self.work.cells[partial_at]));const partial=partial_ptr[0..span];for(partial) |*bucket| bucket.*=.{};
                var slots:usize=2;while(slots<span*2) slots*=2;
                const buckets=try self.refs(slots);@memset(self.work.refs[buckets..][0..slots],absent);const tickets=try self.refs(span);var groups:usize=0;
                const dense=table.summary.rows==@as(i64,@intCast(table.scan_high));
                const NestedScan = struct {
                    table: *const S.Table,
                    keys: S.ScanColumn,
                    values: S.ScanColumn,
                    low: u64,
                    span: usize,
                    key_bit: u64,
                    dense: bool,
                    key_nonnull: bool,
                    main: [*]NarrowBucket,
                    shadow: [*]u8,
                    stride: usize,
                    live: [max_scan_lanes]usize = @splat(0),
                    bytes: [max_scan_lanes]usize = @splat(0),
                    fn lane(scan: *const @This(), index: usize) [*]NarrowBucket {
                        return if (index == 0) scan.main else @ptrCast(@alignCast(scan.shadow + (index - 1) * scan.stride));
                    }
                    fn begin(scan: *@This(), index: usize) void {
                        for (scan.lane(index)[0..scan.span]) |*bucket| bucket.* = .{};
                    }
                    fn range(scan: *@This(), index: usize, _: usize, start: usize, end: usize) bool {
                        const buckets_of_lane = scan.lane(index);
                        if (scan.dense and scan.key_nonnull) {
                            scan.live[index] += end - start;
                            var keys: [1024]u32 = undefined;
                            var values: [1024]i64 = undefined;
                            var block = start;
                            while (block < end) : (block += 1024) {
                                const count = @min(@as(usize, 1024), end - block);
                                scan.keys.indexes(block, @bitCast(scan.low), keys[0..count]);
                                scan.bytes[index] += @as(usize, count) * (@as(usize, scan.keys.width) + scan.values.width);
                                for (keys[0..count], scan.values.block(block, values[0..count])) |key_index, value| {
                                    const bucket = &buckets_of_lane[key_index];
                                    bucket.rows += 1;
                                    bucket.total += value;
                                }
                            }
                            return true;
                        }
                        var block = start;
                        while (block < end) : (block += 64) {
                            const count = @min(@as(usize, 64), end - block);
                            var mask = liveMask(scan.table, block, count, scan.dense);
                            scan.live[index] += @popCount(mask);
                            while (mask != 0) {
                                const i = @ctz(mask);
                                mask &= mask - 1;
                                // A NULL producer key cannot pass this integral PK
                                // equality join. Its SUM is proven non-throwing above.
                                if (!scan.key_nonnull and scan.table.scan_nonnull[block + i] & scan.key_bit == 0) continue;
                                const bucket = &buckets_of_lane[@intCast(@as(u64, @bitCast(scan.keys.get(block + i))) -% scan.low)];
                                bucket.rows += 1;
                                bucket.total += scan.values.get(block + i);
                            }
                        }
                        return true;
                    }
                };
                const lane_bytes = laneStride(span * @sizeOf(NarrowBucket));
                const helpers = self.laneHelpersFor(table.scan_high, lane_bytes);
                var nested_scan: NestedScan = .{ .table = table, .keys = S.scanColumn(table, key.column),
                    .values = S.scanColumn(table, sum_column), .low = @bitCast(bounds.low), .span = span,
                    .key_bit = @as(u64, 1) << @intCast(key.column), .dense = dense, .key_nonnull = key_nonnull,
                    .main = partial.ptr, .shadow = try self.laneStates(helpers, lane_bytes), .stride = lane_bytes };
                var summarized = false;
                if (dense and key_nonnull and table.summary.columns[sum_column].nonnull == table.summary.rows and sumPrefixesFitI64(table, sum_column)) {
                    const scratch_mark = self.mark();
                    defer self.release(scratch_mark);
                    const words: [*]i64 = @ptrCast(@alignCast(&self.work.cells[try self.cells((span * 2 * @sizeOf(i64) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell))]));
                    if (try self.foldKeySummary(table, key.column, bounds.low, span, &.{sum_column}, &.{}, words[0 .. span * 2])) {
                        for (partial, words[0..span], words[span .. span * 2]) |*bucket, rows, total| bucket.* = .{ .rows = rows, .total = total };
                        summarized = true;
                    }
                }
                const lanes = if (summarized) 0 else try self.runLanes(NestedScan, &nested_scan, table.scan_high, helpers);
                for (0..lanes) |index| {
                    self.work.stream_stats.rows += nested_scan.live[index];
                    self.work.stream_stats.scan_bytes += nested_scan.bytes[index];
                    if (index == 0) continue;
                    for (partial, nested_scan.lane(index)[0..span]) |*bucket, add| {
                        bucket.rows += add.rows;
                        bucket.total += add.total;
                    }
                }
                if (average) |comparison| {
                    var groups_present: i64 = 0;
                    var total: i128 = 0;
                    for (partial, 0..) |*bucket, index| {
                        if (index % 1024 == 0) try self.session.checkpoint();
                        groups_present += @intFromBool(bucket.rows != 0);
                        total += bucket.total;
                    }
                    predicates[0] = comparison;
                    if (groups_present != 0) {
                        const sum = try self.numericOf(total);
                        const count = try self.numericOf(groups_present);
                        const mean = try Io.arithmetic(.div, &sum, &count, .numeric, self.session);
                        predicates[0].value = integerBound(comparison.op, &mean.numeric) orelse return null;
                    }
                    predicate_count = 1;
                }
                var ctx=self.context(outer);var producer_cells:[config.columns]V.Cell=undefined;var key_cells:[config.columns]*const V.Cell=undefined;
                var dimension_row: S.VersionRowScratch = undefined;
                var lane_groups: ?usize = null;
                if (comptime S.compact_enabled) lane_groups = try self.projectedNestedGroups(p, partial, bounds.low, predicates[0..predicate_count],
                    dimension, inputs[0..p.agg_count], state_cells, stride, buckets, slots, tickets);
                if (comptime S.compact_enabled) if (lane_groups == null) {
                    lane_groups = try self.laneNestedGroups(p, partial, bounds.low, predicates[0..predicate_count], probe.column,
                        dimension, inputs[0..p.agg_count], state_cells, stride, buckets, slots, tickets);
                };
                if (lane_groups) |count| groups = count;
                if (lane_groups == null) { for(partial,0..) |*value,index| {
                    if(value.rows==0) continue;try self.session.checkpoint();self.work.stream_stats.nested_factor_keys+=1;
                    const key_value:i64=@intCast(@as(i128,bounds.low)+index);var keep_key=true;
                    for(predicates[0..predicate_count]) |predicate| {
                        if(!nestedPasses(predicate,nestedValue(predicate.input,key_value,value))) {keep_key=false;break;}
                    }
                    if(!keep_key) continue;
                    producer_cells[probe.column]=.{.integer=key_value};ctx.row=null;ctx.tuple[0]=&producer_cells;
                    self.work.stream_stats.dimension_probes+=1;
                    const visible=S.lookupVersionAt(dimension,&producer_cells[probe.column],self.snap) orelse continue;
                    ctx.tuple[1]=S.borrowVersionRow(dimension,visible,&dimension_row);
                    if(p.sources[1].on!=none and (try E.truth(&ctx,p.sources[1].on))!=true) continue;
                    var hash:usize=2166136261;
                    for(p.keys[0..p.key_count],0..) |id,column| {key_cells[column]=E.columnRef(&ctx,&self.pool.nodes[id]);hash=(hash^(if(key_cells[column].*==.null_value) @as(usize,0x9e3779b9) else V.hash(key_cells[column])))*%16777619;}
                    var bucket=hash&(slots-1);var group_at:u32=undefined;
                    while(true) {
                        try self.session.checkpoint();self.work.stream_stats.probes+=1;const found=self.work.refs[buckets+bucket];
                        if(found==absent) {
                            group_at=try self.cells(p.key_count+p.agg_count+state_cells);
                            for(key_cells[0..p.key_count],0..) |group_key,column| self.work.cells[group_at+column]=group_key.*;
                            const bytes:[*]u8=@ptrCast(&self.work.cells[group_at+p.key_count+p.agg_count]);@memset(bytes[0..stride],0);
                            self.work.refs[buckets+bucket]=group_at;self.work.refs[tickets+groups]=group_at;groups+=1;break;
                        }
                        var equal=true;for(key_cells[0..p.key_count],0..) |group_key,column| if(V.compare(group_key,&self.work.cells[found+column])!=0) {equal=false;break;};
                        if(equal) {group_at=found;break;}bucket=(bucket+1)&(slots-1);
                    }
                    const bytes:[*]u8=@ptrCast(&self.work.cells[group_at+p.key_count+p.agg_count]);factorRows(bytes).*+=1;
                    for(p.aggs[0..p.agg_count],inputs[0..p.agg_count],nestedStates(bytes,p.agg_count)) |agg,input,*state| {
                        if(agg.kind==.count_star or agg.kind==.count) {state.count+=1;continue;}
                        const scalar=nestedValue(input,key_value,value);
                        if(agg.kind==.min or agg.kind==.max) state.extreme=if(state.count==0) scalar else if(agg.kind==.min) @min(state.extreme,scalar) else @max(state.extreme,scalar)
                        else state.total+=scalar;
                        state.count+=1;
                    }
                }}
                if(groups!=0) {const scratch=try self.refs(groups);const sorter:GroupSorter=.{.query=self,.width=p.key_count};if(self.topGroupRows(p)==null) _=try sort_module.mergeSort(self.work.refs[tickets..][0..groups],self.work.refs[scratch..][0..groups],&sorter);}
                var out:List=.{};
                for(self.work.refs[tickets..][0..groups]) |at| {
                    const bytes:[*]u8=@ptrCast(&self.work.cells[at+p.key_count+p.agg_count]);var states:[config.columns]Accumulator=undefined;
                    for(p.aggs[0..p.agg_count],nestedStates(bytes,p.agg_count),states[0..p.agg_count]) |agg,value,*state| {
                        state.*=.{.count=value.count,.wide=value.total};
                        if(value.count!=0) {
                            if(agg.kind==.min or agg.kind==.max) state.value=if(value_module.integral(agg.arg_ty)) .{.integer=@intCast(value.extreme)} else try self.numericOf(value.extreme)
                            else if(agg.kind==.sum or agg.kind==.avg) {
                                if(!value_module.integral(agg.arg_ty)) state.value=try self.numericOf(value.total)
                                else if(agg.kind==.sum and agg.ty==.int8) state.integer=@intCast(value.total);
                            }
                        }
                    }
                    try self.projectGroup(p,at,states[0..p.agg_count],outer,&out);
                }
                const result=try self.finish(p,out);self.work.stream_stats.nested_factor_plans+=1;self.work.stream_stats.groups+=groups;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,self.work.cell_low-cell_start);self.work.stream_stats.scratch_refs=@max(self.work.stream_stats.scratch_refs,self.work.ref_low-ref_start);
                return result;
            }

            const WideBucket=struct {
                // Storage references admit at most 2^31-1 rows; even i64 input
                // extremes therefore fit exactly in this signed i128 total.
                total:i128 align(@alignOf(V.Cell))=0,
                rows:i64=0,
                nonnull:i64=0,
            };
            const NarrowBucket=struct {total:i64=0,rows:i64=0};

            /// Exact wide arithmetic over bounded integral grouping domains.
            /// The state is borrowed from the query arena, never a comptime
            /// cardinality-sized array or an input-sized handle list.
            noinline fn wideDenseGroup(self:*Query,p:*const B.Plan,outer:?*const E.Context,table:*const S.Table) Error!?List {
                if(!self.committed_only or !table.summary.valid or table.summary.csn>self.snap.csn or p.where!=none or p.key_count!=1 or p.agg_count!=2) return null;
                const key=self.pool.nodes[p.keys[0]];
                if(key.kind!=.column or key.level!=0 or key.relation!=0 or !value_module.integral(key.ty)) return null;
                var transitions:[2]Transition=undefined;
                if(!self.prepareTransitions(p,&transitions)) return null;
                const count_index:usize=if(transitions[0].kind==.count_star) 0 else 1;
                const sum_index=1-count_index;
                if(transitions[count_index].kind!=.count_star or transitions[sum_index].kind!=.sum_wide) return null;
                const bounds=table.integer_bounds[key.column];
                if(!bounds.known) return null;
                const sum_column=transitions[sum_index].column;
                const amounts=table.integer_bounds[sum_column];
                if(amounts.known and table.summary.rows>=0 and table.summary.columns[sum_column].nonnull==table.summary.rows) {
                    const rows=@as(i128,table.summary.rows);
                    const low=rows*@as(i128,@min(amounts.low,0));
                    const high=rows*@as(i128,@max(amounts.high,0));
                    // This bounds every group AND every accumulation prefix,
                    // including mixed signs, not just the final table total.
                    if(low>=-9223372036854775808 and high<=9223372036854775807)
                        return self.typedDenseGroup(p,outer,table,key.column,bounds,sum_column,count_index,sum_index,true);
                }
                return self.typedDenseGroup(p,outer,table,key.column,bounds,sum_column,count_index,sum_index,false);
            }

            noinline fn typedDenseGroup(self:*Query,p:*const B.Plan,outer:?*const E.Context,table:*const S.Table,key_column:u16,bounds:S.IntegerBounds,sum_column:u16,count_index:usize,sum_index:usize,comptime narrow:bool) Error!?List {
                const Bucket=if(narrow) NarrowBucket else WideBucket;
                const span128=@as(i128,bounds.high)-bounds.low+1;
                const cell_budget=self.work.cell_high-self.work.cell_low;
                const ref_budget=self.work.ref_high-self.work.ref_low;
                const output_cells=1+p.agg_count+p.width;
                // Round state cost upward per domain entry and leave room for
                // all output groups and finish/sort handles before reserving.
                const state_per_bucket=(@sizeOf(Bucket)+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell);
                const bucket_budget=@min(cell_budget/(state_per_bucket+output_cells),ref_budget/4);
                if(span128+1>bucket_budget) return null;
                const span:usize=@intCast(span128);const size=span+1;
                const state_cells=(size*@sizeOf(Bucket)+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell);
                const state_at=try self.cells(state_cells);
                const ptr:[*]Bucket=@ptrCast(@alignCast(&self.work.cells[state_at]));
                const buckets=ptr[0..size];for(buckets) |*bucket| bucket.*=.{};
                const key_nonnull=table.summary.columns[key_column].nonnull==table.summary.rows;
                const sum_nonnull=if(narrow) true else table.summary.columns[sum_column].nonnull==table.summary.rows;
                const dense=table.summary.rows==@as(i64,@intCast(table.scan_high));
                var visited:usize=0;defer {self.work.stream_stats.rows+=visited;self.work.stream_stats.compact_rows+=visited;}
                var start:usize=0;
                while(start<table.scan_high):(start+=64) {
                    const count=@min(@as(usize,64),table.scan_high-start);
                    try self.session.checkpoints(count);
                    var key_block:[64]i64=undefined;var value_block:[64]i64=undefined;
                    const keys=S.scanColumn(table,key_column).block(start,key_block[0..count]);
                    const values=S.scanColumn(table,sum_column).block(start,value_block[0..count]);
                    if(dense and key_nonnull and sum_nonnull) {
                        visited+=count;
                        for(keys,values) |key_value,value| {
                            const bucket=&buckets[@intCast(@as(i128,key_value)-bounds.low)];
                            bucket.rows+=1;
                            if(comptime !narrow) bucket.nonnull+=1;
                            bucket.total+=value;
                        }
                    } else {
                        var mask=liveMask(table,start,count,dense);visited+=@popCount(mask);
                        while(mask!=0) {
                            const i=@ctz(mask);mask&=mask-1;
                            const nonnull=table.scan_nonnull[start+i];
                            const slot:usize=if(!key_nonnull and nonnull&(@as(u64,1)<<@intCast(key_column))==0) span else @intCast(@as(i128,keys[i])-bounds.low);
                            const bucket=&buckets[slot];bucket.rows+=1;
                            if(sum_nonnull or nonnull&(@as(u64,1)<<@intCast(sum_column))!=0) {
                                if(comptime !narrow) bucket.nonnull+=1;
                                bucket.total+=values[i];
                            }
                        }
                    }
                }
                var out:List=.{};var groups:usize=0;
                // Canonical grouping order uses NULL first, then integral keys.
                // Final SQL ORDER BY/HAVING/projection still run normally.
                for(0..size) |index| {
                    const bucket_index=if(index==0) span else index-1;
                    const bucket=&buckets[bucket_index];if(bucket.rows==0) continue;
                    const at=try self.cells(1+p.agg_count);
                    self.work.cells[at]=if(bucket_index==span) .null_value else .{.integer=@intCast(@as(i128,bounds.low)+bucket_index)};
                    var states:[2]Accumulator=.{.{},.{}};
                    states[count_index].count=bucket.rows;
                    states[sum_index].count=if(narrow) bucket.rows else bucket.nonnull;states[sum_index].wide=bucket.total;
                    try self.projectGroup(p,at,&states,outer,&out);groups+=1;
                }
                self.work.stream_stats.wide_dense_plans+=1;
                self.work.stream_stats.narrow_dense_plans+=@intFromBool(narrow);
                self.work.stream_stats.groups+=groups;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,state_cells+groups*(1+p.agg_count));
                return try self.finish(p,out);
            }

            const PresentGroupMeasures = struct {
                columns: [2]u16 = undefined,
                aggregate_measures: [config.columns]?u8 = undefined,
                count: usize = 0,
            };

            fn presentGroupMeasures(table: *const S.Table, key_column: u16, transitions: []const Transition) ?PresentGroupMeasures {
                const rows = table.summary.rows;
                if (rows == 0 or rows != @as(i64, @intCast(table.scan_high)) or table.summary.columns[key_column].nonnull != rows) return null;
                var out: PresentGroupMeasures = .{};
                for (transitions, out.aggregate_measures[0..transitions.len]) |transition, *measure| {
                    measure.* = null;
                    if (transition.kind == .count_star) continue;
                    if (table.summary.columns[transition.column].nonnull != rows) return null;
                    if (transition.kind == .count) continue;
                    var index: usize = 0;
                    while (index < out.count and out.columns[index] != transition.column) : (index += 1) {}
                    if (index == out.count) {
                        if (out.count == out.columns.len or !sumPrefixesFitI64(table, transition.column)) return null;
                        out.columns[index] = transition.column;
                        out.count += 1;
                    }
                    measure.* = @intCast(index);
                }
                return if (out.count == 0) null else out;
            }

            /// Dense, all-present published columns need only one row count
            /// per group and a signed total per distinct measure. The bounded
            /// channel count keeps the hot loop unrolled and honors the wider
            /// state or sparse/null executor when the proof fails.
            noinline fn scanPresentGroups(self: *Query, comptime measure_count: usize, p: *const B.Plan, outer: ?*const E.Context,
                table: *const S.Table, key_column: u16, bounds: S.IntegerBounds, measures: *const PresentGroupMeasures) Error!?List {
                const Bucket = struct { rows: i64 = 0, totals: [measure_count]i64 = @splat(0) };
                const span_wide = @as(i128, bounds.high) - bounds.low + 1;
                const cell_budget = self.work.cell_high - self.work.cell_low;
                const ref_budget = self.work.ref_high - self.work.ref_low;
                const bucket_cells = (@sizeOf(Bucket) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                const budget = @min(cell_budget / (bucket_cells + 1 + p.agg_count + p.width), ref_budget / 2);
                if (span_wide <= 0 or span_wide > budget) return null;
                const span: usize = @intCast(span_wide);
                const state_cells = (span * @sizeOf(Bucket) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                const at = try self.cells(state_cells);
                const data: [*]Bucket = @ptrCast(@alignCast(&self.work.cells[at]));
                const buckets = data[0..span];
                for (buckets) |*bucket| bucket.* = .{};

                const Scan = struct {
                    keys: S.ScanColumn,
                    sums: [measure_count]S.ScanColumn,
                    low: u64,
                    span: usize,
                    main: [*]Bucket,
                    shadow: [*]u8,
                    stride: usize,
                    bytes: [max_scan_lanes]usize = @splat(0),
                    fn lane(scan: *const @This(), index: usize) [*]Bucket {
                        return if (index == 0) scan.main else @ptrCast(@alignCast(scan.shadow + (index - 1) * scan.stride));
                    }
                    fn begin(scan: *@This(), index: usize) void {
                        for (scan.lane(index)[0..scan.span]) |*bucket| bucket.* = .{};
                    }
                    fn range(scan: *@This(), index: usize, chunk: usize, start: usize, end: usize) bool {
                        return switch (scan.keys.width) {
                            inline 1, 2, 4 => |width| scan.typedRange(index, start, end, WidthType(width)),
                            else => scan.decodedRange(index, chunk, start, end),
                        };
                    }
                    /// The key column read in place at its stored width.
                    fn typedRange(scan: *@This(), index: usize, start: usize, end: usize, comptime K: type) bool {
                        const lane_buckets = scan.lane(index);
                        const keys: [*]const K = @ptrCast(@alignCast(scan.keys.bytes));
                        const shift: u32 = @truncate(@as(u64, @bitCast(scan.keys.base)) -% scan.low);
                        var values: [measure_count][1024]i64 = undefined;
                        var block = start;
                        while (block < end) : (block += 1024) {
                            const count = @min(@as(usize, 1024), end - block);
                            var sums: [measure_count][]const i64 = undefined;
                            inline for (0..measure_count) |measure| sums[measure] = scan.sums[measure].block(block, values[measure][0..count]);
                            scan.bytes[index] += @as(usize, count) * @sizeOf(K);
                            inline for (0..measure_count) |measure| scan.bytes[index] += @as(usize, count) * scan.sums[measure].width;
                            for (keys[block..][0..count], 0..) |stored, position| {
                                const bucket = &lane_buckets[@as(u32, stored) +% shift];
                                bucket.rows += 1;
                                inline for (0..measure_count) |measure| bucket.totals[measure] += sums[measure][position];
                            }
                        }
                        return true;
                    }
                    fn decodedRange(scan: *@This(), index: usize, _: usize, start: usize, end: usize) bool {
                        const lane_buckets = scan.lane(index);
                        var keys: [1024]u32 = undefined;
                        var values: [measure_count][1024]i64 = undefined;
                        var block = start;
                        while (block < end) : (block += 1024) {
                            const count = @min(@as(usize, 1024), end - block);
                            // The observed key bounds and admitted span prove
                            // each offset in [0, span), even at int64 endpoints.
                            scan.keys.indexes(block, @bitCast(scan.low), keys[0..count]);
                            var sums: [measure_count][]const i64 = undefined;
                            inline for (0..measure_count) |measure| sums[measure] = scan.sums[measure].block(block, values[measure][0..count]);
                            scan.bytes[index] += @as(usize, count) * scan.keys.width;
                            inline for (0..measure_count) |measure| scan.bytes[index] += @as(usize, count) * scan.sums[measure].width;
                            for (keys[0..count], 0..) |key_index, position| {
                                const bucket = &lane_buckets[key_index];
                                bucket.rows += 1;
                                inline for (0..measure_count) |measure| bucket.totals[measure] += sums[measure][position];
                            }
                        }
                        return true;
                    }
                };
                const lane_bytes = laneStride(span * @sizeOf(Bucket));
                const helpers = self.laneHelpersFor(table.scan_high, lane_bytes);
                var scan: Scan = .{ .keys = S.scanColumn(table, key_column), .sums = undefined,
                    .low = @bitCast(bounds.low), .span = span, .main = data, .shadow = try self.laneStates(helpers, lane_bytes), .stride = lane_bytes };
                inline for (0..measure_count) |index| {
                    scan.sums[index] = S.scanColumn(table, measures.columns[index]);
                }
                var summarized = false;
                {
                    const scratch_mark = self.mark();
                    defer self.release(scratch_mark);
                    const words: [*]i64 = @ptrCast(@alignCast(&self.work.cells[try self.cells((span * (1 + measure_count) * @sizeOf(i64) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell))]));
                    if (try self.foldKeySummary(table, key_column, bounds.low, span, measures.columns[0..measure_count], &.{}, words[0 .. span * (1 + measure_count)])) {
                        for (buckets, 0..) |*bucket, key_index| {
                            bucket.rows = words[key_index];
                            inline for (0..measure_count) |measure| bucket.totals[measure] = words[(1 + measure) * span + key_index];
                        }
                        summarized = true;
                    }
                }
                const lanes = if (summarized) 0 else try self.runLanes(Scan, &scan, table.scan_high, helpers);
                for (scan.bytes[0..lanes]) |bytes_read| self.work.stream_stats.scan_bytes += bytes_read;
                if (lanes > 1) for (1..lanes) |index| {
                    for (buckets, scan.lane(index)[0..span]) |*bucket, partial| {
                        bucket.rows += partial.rows;
                        inline for (0..measure_count) |measure| bucket.totals[measure] += partial.totals[measure];
                    }
                };
                self.work.stream_stats.rows += table.scan_high;
                var out: List = .{};
                var groups: usize = 0;
                for (buckets, 0..) |*bucket, index| {
                    if (bucket.rows == 0) continue;
                    try self.session.checkpoint();
                    const group_at = try self.cells(1 + p.agg_count);
                    self.work.cells[group_at] = .{ .integer = @intCast(@as(i128, bounds.low) + index) };
                    var states: [config.columns]Accumulator = undefined;
                    for (measures.aggregate_measures[0..p.agg_count], states[0..p.agg_count]) |measure, *state| {
                        const total = if (measure) |which| bucket.totals[which] else 0;
                        state.* = .{ .count = bucket.rows, .integer = total, .wide = total };
                    }
                    try self.projectGroup(p, group_at, states[0..p.agg_count], outer, &out);
                    groups += 1;
                }
                self.work.stream_stats.typed_group_plans += 1;
                self.work.stream_stats.narrow_typed_group_plans += 1;
                self.work.stream_stats.typed_group_channels += p.agg_count;
                self.work.stream_stats.groups += groups;
                self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, state_cells + groups * (1 + p.agg_count + p.width));
                self.work.stream_stats.scratch_refs = @max(self.work.stream_stats.scratch_refs, groups * 2);
                return try self.finish(p, out);
            }

            /// A general typed state vector per admitted integral key. Multiple
            /// SUM/AVG channels stay on committed columns through aggregation;
            /// Cells are constructed only for final groups. No input-sized rows.
            noinline fn typedMultiGroup(self:*Query,p:*const B.Plan,outer:?*const E.Context,table:*const S.Table) Error!?List {
                if(!self.committed_only or !table.summary.valid or table.summary.rows<0 or table.summary.csn>self.snap.csn or
                    table.scan_high!=table.row_high or !self.factPredicateProven(p.where, table) or p.key_count!=1 or p.agg_count==0) return null;
                if(comptime config.numeric_digits<39) return null;
                const key=self.pool.nodes[p.keys[0]];
                if(key.kind!=.column or key.level!=0 or key.relation!=0 or !value_module.integral(key.ty)) return null;
                var transitions:[config.columns]Transition=undefined;
                if(!self.prepareTransitions(p,transitions[0..p.agg_count])) return null;
                // Preserve canonical checked-i64 SUM semantics: every possible
                // accumulation prefix must fit, not merely the final total.
                for(transitions[0..p.agg_count]) |item| if(item.kind==.sum_integer and table.summary.columns[item.column].nonnull!=0) {
                    const amounts=table.integer_bounds[item.column];if(!amounts.known) return null;
                    const rows=@as(i128,table.summary.rows);
                    if(rows*@as(i128,@min(amounts.low,0)) < -9223372036854775808 or rows*@as(i128,@max(amounts.high,0))>9223372036854775807) return null;
                };
                const bounds=table.integer_bounds[key.column];if(!bounds.known) return null;
                if (presentGroupMeasures(table, key.column, transitions[0..p.agg_count])) |*measures| {
                    const narrowed = if (measures.count == 1)
                        try self.scanPresentGroups(1, p, outer, table, key.column, bounds, measures)
                    else
                        try self.scanPresentGroups(2, p, outer, table, key.column, bounds, measures);
                    if (narrowed) |rows| return rows;
                }
                const span128=@as(i128,bounds.high)-bounds.low+1;
                const stride=factor_header+p.agg_count*@sizeOf(FactorAggregate);
                const per_bucket=(stride+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell)+1+p.agg_count+p.width;
                const budget=@min((self.work.cell_high-self.work.cell_low)/per_bucket,(self.work.ref_high-self.work.ref_low)/2);
                if(span128<=0 or span128>=budget) return null;
                const span:usize=@intCast(span128);const size=span+1; // independent NULL-key state
                const bytes=size*stride;
                const state_cells=(bytes+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell);
                const at=try self.cells(state_cells);
                const partial:[*]u8=@ptrCast(&self.work.cells[at]);@memset(partial[0..bytes],0);
                const key_nonnull=table.summary.columns[key.column].nonnull==table.summary.rows;
                const dense=table.summary.rows==@as(i64,@intCast(table.scan_high));
                var nonnull:[config.columns]bool=undefined;
                for(transitions[0..p.agg_count],0..) |item,index| nonnull[index]=item.kind==.count_star or table.summary.columns[item.column].nonnull==table.summary.rows;
                var start:usize=0;
                while(start<table.scan_high):(start+=64) {
                    const count=@min(@as(usize,64),table.scan_high-start);try self.session.checkpoints(count);
                    var selected=liveMask(table,start,count,dense);self.work.stream_stats.rows+=@popCount(selected);
                    while(selected!=0) {
                        const bit=@ctz(selected);selected&=selected-1;const slot=start+bit;
                        const flags=table.scan_nonnull[slot];
                        const bucket:usize=if(!key_nonnull and flags&(@as(u64,1)<<@intCast(key.column))==0) span
                            else @intCast(@as(i128,S.scanValue(table,key.column,slot))-bounds.low);
                        const state=partial+bucket*stride;factorRows(state).*+=1;
                        for(transitions[0..p.agg_count],factorStates(state,p.agg_count),0..) |item,*channel,index| {
                            if(item.kind!=.count_star and !nonnull[index] and flags&(@as(u64,1)<<@intCast(item.column))==0) continue;
                            channel.count+=1;
                            if(item.kind==.sum_integer or item.kind==.sum_wide) channel.total+=S.scanValue(table,item.column,slot);
                        }
                    }
                }
                var out:List=.{};var groups:usize=0;
                // Canonical group order is NULL, then increasing integral keys.
                // HAVING, arithmetic/projection errors and final sort/limit
                // retain their existing implementation and private publication.
                for(0..size) |index| {
                    const bucket=if(index==0) span else index-1;const state=partial+bucket*stride;
                    if(factorRows(state).*==0) continue;
                    try self.session.checkpoint();const group_at=try self.cells(1+p.agg_count);
                    self.work.cells[group_at]=if(bucket==span) .null_value else .{.integer=@intCast(@as(i128,bounds.low)+bucket)};
                    var values:[config.columns]Accumulator=undefined;
                    for(transitions[0..p.agg_count],factorStates(state,p.agg_count),values[0..p.agg_count]) |item,channel,*value| {
                        value.*=.{.count=channel.count,.wide=channel.total};
                        if(item.kind==.sum_integer) value.integer=@intCast(channel.total);
                    }
                    try self.projectGroup(p,group_at,values[0..p.agg_count],outer,&out);groups+=1;
                }
                self.work.stream_stats.typed_group_plans+=1;self.work.stream_stats.typed_group_channels+=p.agg_count;
                self.work.stream_stats.groups+=groups;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,state_cells+groups*(1+p.agg_count+p.width));
                self.work.stream_stats.scratch_refs=@max(self.work.stream_stats.scratch_refs,groups*2);
                return try self.finish(p,out);
            }

            const DimensionMap=struct {mapping:u32,dictionary:u32,groups:usize,first_record:usize};

            const LaneTruth = enum { yes, no, unknown, unsupported };
            /// ON conditions admitted by factorOn (integral columns, integer
            /// literals, comparisons, AND/OR) evaluated without the session,
            /// so scan lanes can test them. Anything else is `unsupported`.
            fn laneTruth(ctx: *const E.Context, pool: *const Ast.Pool, id: u16) LaneTruth {
                if (id == none) return .yes;
                const node = &pool.nodes[id];
                switch (node.kind) {
                    .and_op, .or_op => {
                        const a = laneTruth(ctx, pool, node.a);
                        const b = laneTruth(ctx, pool, node.b);
                        if (a == .unsupported or b == .unsupported) return .unsupported;
                        if (node.kind == .and_op) {
                            if (a == .no or b == .no) return .no;
                            return if (a == .unknown or b == .unknown) .unknown else .yes;
                        }
                        if (a == .yes or b == .yes) return .yes;
                        return if (a == .unknown or b == .unknown) .unknown else .no;
                    },
                    .binary => {
                        var values: [2]i64 = undefined;
                        for ([2]u16{ node.a, node.b }, &values) |operand_id, *value| {
                            const operand = &pool.nodes[operand_id];
                            if (operand.kind == .int_literal) {
                                value.* = operand.integer;
                                continue;
                            }
                            if (operand.kind != .column) return .unsupported;
                            const cell = E.columnRef(ctx, operand);
                            switch (cell.*) {
                                .null_value => return .unknown,
                                .integer => |integer| value.* = integer,
                                else => return .unsupported,
                            }
                        }
                        const holds = switch (node.op) {
                            .eq => values[0] == values[1], .ne => values[0] != values[1],
                            .lt => values[0] < values[1], .le => values[0] <= values[1],
                            .gt => values[0] > values[1], .ge => values[0] >= values[1],
                            else => return .unsupported,
                        };
                        return if (holds) .yes else .no;
                    },
                    else => return .unsupported,
                }
            }

            /// Lane-private label identity: exact bytes for text (no collation
            /// work per key), the SQL comparison for other values. Labels that
            /// SQL compares equal still meet when the statement's thread interns
            /// lane labels with the ordinary hash and comparison.
            fn laneHash(cell: *const V.Cell) usize {
                switch (cell.*) {
                    .null_value => return 0x9e3779b9,
                    .text => |*text| {
                        const bytes = text.slice();
                        var hash: u64 = (@as(u64, bytes.len) +% 0x9E3779B97F4A7C15) *% 0xff51afd7ed558ccd;
                        var at: usize = 0;
                        while (at + 8 <= bytes.len) : (at += 8) {
                            const word: u64 = @bitCast(bytes[at..][0..8].*);
                            hash = (hash ^ word) *% 0xc4ceb9fe1a85ec53;
                            hash ^= hash >> 29;
                        }
                        var tail: u64 = 0;
                        for (bytes[at..], 0..) |byte, shift| tail |= @as(u64, byte) << @intCast(shift * 8);
                        hash = (hash ^ tail) *% 0xff51afd7ed558ccd;
                        return @truncate(hash ^ (hash >> 32));
                    },
                    else => return V.hash(cell),
                }
            }
            fn laneSame(a: *const V.Cell, b: *const V.Cell) bool {
                if (a.* == .text and b.* == .text) return bytesEqual(a.text.slice(), b.text.slice());
                if (a.* == .null_value or b.* == .null_value) return a.* == .null_value and b.* == .null_value;
                return V.compare(a, b) == 0;
            }
            fn bytesEqual(a: []const u8, b: []const u8) bool {
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (x != y) return false;
                return true;
            }
            fn globalHash(cell: *const V.Cell) usize {
                return if (cell.* == .null_value) @as(usize, 0x9e3779b9) else V.hash(cell);
            }

            /// Labels one lane may intern before the map falls back to the
            /// sequential dictionary.
            const lane_labels: usize = 1024;
            /// Keys between a dimension row prefetch and its probe.
            const prefetch_keys: usize = 12;
            /// Key spans below this keep the statement's own dictionary loop.
            const lane_map_min_keys: usize = 4096;
            const lane_label_slots: usize = 2048;
            const LaneDictionary = struct {
                slots: [lane_label_slots]u32,
                hashes: [lane_labels]usize,
                count: usize,
            };

            /// Resolves each key's unique-key dimension chain and label on
            /// lanes, interning labels in small lane-private dictionaries. The
            /// shared mapping receives (lane << 16 | lane label) per key; the
            /// statement's thread then interns every lane label once.
            const MapLanes = struct {
                tables: *const [config.tables]S.Table,
                pool: *const Ast.Pool,
                sources: []const B.Source,
                snap: storage.Snapshot,
                context: E.Context,
                label: ast.Node,
                join_column: u16,
                low: i64,
                mapping: [*]u32,
                dictionaries: [*]u8,
                dictionary_bytes: usize,
                labels: [*]V.Cell,
                prefetch: [2]u16 = undefined,
                prefetch_count: usize = 0,
                probes: [max_scan_lanes]usize = @splat(0),
                fn dictionary(scan: *const MapLanes, index: usize) *LaneDictionary {
                    return @ptrCast(@alignCast(scan.dictionaries + index * scan.dictionary_bytes));
                }
                fn laneLabels(scan: *const MapLanes, index: usize) [*]V.Cell {
                    return scan.labels + index * lane_labels;
                }
                fn begin(scan: *MapLanes, index: usize) void {
                    const lane = scan.dictionary(index);
                    @memset(&lane.slots, 0);
                    lane.count = 0;
                }
                fn range(scan: *MapLanes, index: usize, _: usize, start: usize, end: usize) bool {
                    const lane = scan.dictionary(index);
                    const labels = scan.laneLabels(index);
                    var ctx = scan.context;
                    var fact: [config.columns]V.Cell = undefined;
                    var tuple_rows: TupleRows = undefined;
                    var probes: usize = 0;
                    defer scan.probes[index] += probes;
                    const first = &scan.tables[scan.sources[1].table.?];
                    keys: for (start..end) |key_index| {
                        // Fat version rows make every probe a cache miss;
                        // request the row a few keys ahead.
                        if (key_index + prefetch_keys < end) S.prefetchKey(first, @intCast(@as(i128, scan.low) + key_index + prefetch_keys), scan.prefetch[0..scan.prefetch_count]);
                        fact[scan.join_column] = .{ .integer = @intCast(@as(i128, scan.low) + key_index) };
                        ctx.row = null;
                        ctx.tuple[0] = &fact;
                        for (scan.sources[1..], 1..) |source, stage| {
                            const key = if (stage == 1) &fact[scan.join_column] else E.columnRef(&ctx, &scan.pool.nodes[source.probe]);
                            if (key.* == .null_value) continue :keys;
                            probes += 1;
                            const dimension = &scan.tables[source.table.?];
                            const visible = S.lookupVersionAt(dimension, key, scan.snap) orelse continue :keys;
                            ctx.tuple[stage] = S.borrowVersionRow(dimension, visible, &tuple_rows[stage]);
                            switch (laneTruth(&ctx, scan.pool, source.on)) {
                                .yes => {},
                                .no, .unknown => continue :keys,
                                .unsupported => return false,
                            }
                        }
                        const value = E.columnRef(&ctx, &scan.label);
                        var slot = laneHash(value) & (lane_label_slots - 1);
                        const local: u32 = while (true) : (slot = (slot + 1) & (lane_label_slots - 1)) {
                            const entry = lane.slots[slot];
                            if (entry == 0) {
                                if (lane.count == lane_labels) return false;
                                const created: u32 = @intCast(lane.count);
                                labels[created] = value.*;
                                lane.hashes[created] = globalHash(value);
                                lane.slots[slot] = created + 1;
                                lane.count += 1;
                                break created;
                            }
                            if (laneSame(value, &labels[entry - 1])) break entry - 1;
                        };
                        scan.mapping[key_index] = @as(u32, @intCast(index)) << 16 | local;
                    }
                    return true;
                }
            };

            /// The lane form of dimensionMap. Null when the chain needs SQL
            /// evaluation on the statement's thread, no lanes are granted, or a
            /// lane meets more labels than its dictionary holds.
            fn laneDimensionMap(self: *Query, p: *const B.Plan, label_id: u16, join_column: u16, keys: S.IntegerBounds,
                key_span: usize, capacity: usize, record_cells: usize, mapping: u32, buckets: u32, slots: usize, dictionary: u32) Error!?DimensionMap {
                // A key resolves a unique-key chain: several scan rows of work.
                const helpers = self.laneHelpers(key_span *| 8);
                if (key_span < lane_map_min_keys or key_span > 0xffffffff) return null;
                for (p.sources[2..p.source_count]) |source| if (self.pool.nodes[source.probe].kind != .column) return null;
                const lanes_wanted = helpers + 1;
                const dictionary_bytes = laneStride(@sizeOf(LaneDictionary));
                const lane_cells = lanes_wanted * (dictionary_bytes / @sizeOf(V.Cell) + lane_labels);
                // Keep at least half of the scratch for records and the scan.
                if (lane_cells > (self.work.cell_high - self.work.cell_low) / 2) return null;
                const at = self.mark();
                const dictionary_cells = try self.cells(lanes_wanted * dictionary_bytes / @sizeOf(V.Cell));
                const label_cells = try self.cells(lanes_wanted * lane_labels);
                var scan: MapLanes = .{ .tables = self.tables, .pool = self.pool, .sources = p.sources[0..p.source_count], .snap = self.snap,
                    .context = self.context(null), .label = self.pool.nodes[label_id], .join_column = join_column, .low = keys.low,
                    .mapping = self.work.refs[mapping..].ptr, .dictionaries = @ptrCast(&self.work.cells[dictionary_cells]),
                    .dictionary_bytes = dictionary_bytes, .labels = self.work.cells[label_cells..].ptr };
                const first = &self.tables[p.sources[1].table.?];
                if (first.primary_column) |column| {
                    scan.prefetch[0] = @intCast(column);
                    scan.prefetch_count = 1;
                }
                const label = self.pool.nodes[label_id];
                if (label.relation == 1 and label.level == 0) {
                    scan.prefetch[scan.prefetch_count] = label.column;
                    scan.prefetch_count += 1;
                }
                scan.begin(0);
                const lanes = self.runLanesChunked(MapLanes, &scan, key_span, helpers, 2048) catch |err| {
                    if (err != error.WorkspaceCapacity) return err;
                    @memset(self.work.refs[mapping..][0..key_span], absent);
                    self.release(at);
                    return null;
                };
                // Intern each lane label once; the translation reuses the
                // lane dictionaries' slot arrays, which are no longer needed.
                const first_record = self.work.cell_low;
                var group_ids: usize = 0;
                for (0..lanes) |index| {
                    const lane = scan.dictionary(index);
                    const labels = scan.laneLabels(index);
                    self.work.stream_stats.dimension_probes += scan.probes[index];
                    for (0..lane.count) |local| {
                        const value = &labels[local];
                        var bucket = lane.hashes[local] & (slots - 1);
                        const record: u32 = while (true) : (bucket = (bucket + 1) & (slots - 1)) {
                            try self.session.checkpoint();
                            self.work.stream_stats.probes += 1;
                            const found = self.work.refs[buckets + bucket];
                            if (found == absent) {
                                if (group_ids == capacity) return error.WorkspaceCapacity;
                                const record = try self.cells(record_cells);
                                self.work.cells[record] = value.*;
                                const bytes: [*]u8 = @ptrCast(&self.work.cells[record + 1]);
                                @memset(bytes[0 .. (record_cells - 1) * @sizeOf(V.Cell)], 0);
                                self.work.refs[dictionary + group_ids] = record;
                                self.work.refs[buckets + bucket] = record;
                                group_ids += 1;
                                break record;
                            }
                            if (V.compare(value, &self.work.cells[found]) == 0) break found;
                        };
                        lane.slots[local] = record;
                    }
                }
                try self.session.checkpoints(key_span);
                self.work.stream_stats.dimension_group_keys += key_span;
                if (lanes > 1) self.work.stream_stats.lane_maps += 1;
                for (self.work.refs[mapping..][0..key_span]) |*entry| {
                    if (entry.* == absent) continue;
                    entry.* = scan.dictionary(entry.* >> 16).slots[entry.* & 0xffff];
                }
                return .{ .mapping = mapping, .dictionary = dictionary, .groups = group_ids, .first_record = first_record };
            }
            const DateKeys = struct {
                days: u32,
                values: u32,
                buckets: u32,
                slots: usize,
                count: usize = 0,
            };

            fn dateGroupIndex(self: *Query, keys: *DateKeys, day_index: usize, value: V.Cell, expression: u16, column: *const ast.Node, ctx: *E.Context, row_values: *[config.columns]V.Cell) Error!usize {
                const encoded = &self.work.refs[keys.days + day_index];
                row_values[column.column] = value;
                ctx.tuple[0] = row_values;
                const formatted = try E.eval(ctx, expression);
                self.work.stream_stats.dimension_date_keys += 1;
                const hash = if (formatted == .null_value) @as(usize, 0x9e3779b9) else V.hash(&formatted);
                var bucket = hash & (keys.slots - 1);
                while (true) : (bucket = (bucket + 1) & (keys.slots - 1)) {
                    try self.session.checkpoint();
                    self.work.stream_stats.probes += 1;
                    const found = &self.work.refs[keys.buckets + bucket];
                    if (found.* == absent) {
                        const index: u32 = @intCast(keys.count);
                        self.work.cells[keys.values + index] = formatted;
                        found.* = index;
                        keys.count += 1;
                    } else if (V.compare(&formatted, &self.work.cells[keys.values + found.*]) != 0) continue;
                    encoded.* = found.*;
                    return found.*;
                }
            }

            fn dimensionChain(self: *const Query, p: *const B.Plan, join_column: u16) bool {
                for (p.sources[1..p.source_count], 1..) |source, stage| {
                    if (source.join != .inner or source.table == null or source.probe == none or
                        !self.factorOperand(source.probe, join_column) or !self.earlyAvailable(source.probe, stage - 1) or
                        !self.factorOn(source.on, join_column) or !self.earlyAvailable(source.on, stage)) return false;
                    if (self.tables[source.table.?].primary_column == null) return false;
                }
                return true;
            }
            /// The table's committed projection is exactly this statement's view.
            fn currentProjection(self: *const Query, table: *const S.Table) bool {
                return S.hasCompactScan(table) and self.committed_only and table.summary.valid and table.summary.rows >= 0 and
                    table.summary.csn <= self.snap.csn and table.scan_high == table.row_high;
            }

            fn keyColumn(table: *const S.Table, column: usize) bool {
                return switch (table.columns[column].data_type) {
                    .integer, .integer32, .smallint, .oid => true,
                    else => false,
                };
            }

            fn columnNode(node: ast.Node, relation: usize, column: usize) bool {
                return node.kind == .column and node.level == 0 and node.relation == relation and node.column == column;
            }

            /// A dimension source's ON adds nothing to its unique-key probe:
            /// absent, or `pk = probe` in either order.
            fn onIsProbe(self: *const Query, source: B.Source, pk: usize, stage: usize) bool {
                if (source.on == none) return true;
                const node = self.pool.nodes[source.on];
                if (node.kind != .binary or node.op != .eq) return false;
                const probe = self.pool.nodes[source.probe];
                if (probe.kind != .column) return false;
                const a = self.pool.nodes[node.a];
                const b = self.pool.nodes[node.b];
                return (columnNode(a, stage, pk) and columnNode(b, probe.relation, probe.column) and b.level == probe.level) or
                    (columnNode(b, stage, pk) and columnNode(a, probe.relation, probe.column) and a.level == probe.level);
            }

            /// Finds or creates the contiguous record of a label (dimensionMap's interning).
            fn internLabel(self: *Query, value: *const V.Cell, capacity: usize, record_cells: usize, buckets: u32, slots: usize,
                dictionary: u32, group_ids: *usize) Error!u32 {
                var bucket = (if (value.* == .null_value) @as(usize, 0x9e3779b9) else V.hash(value)) & (slots - 1);
                while (true) : (bucket = (bucket + 1) & (slots - 1)) {
                    try self.session.checkpoint();
                    self.work.stream_stats.probes += 1;
                    const found = self.work.refs[buckets + bucket];
                    if (found == absent) {
                        if (group_ids.* == capacity) return error.WorkspaceCapacity;
                        const record = try self.cells(record_cells);
                        self.work.cells[record] = value.*;
                        const bytes: [*]u8 = @ptrCast(&self.work.cells[record + 1]);
                        @memset(bytes[0 .. (record_cells - 1) * @sizeOf(V.Cell)], 0);
                        self.work.refs[dictionary + group_ids.*] = record;
                        self.work.refs[buckets + bucket] = record;
                        group_ids.* += 1;
                        return record;
                    }
                    if (V.compare(value, &self.work.cells[found]) == 0) return found;
                }
            }

            /// dimensionMap from committed projections: one sequential pass
            /// over the first dimension's slots (its key, label and next-key
            /// columns, narrow or dictionary-coded) instead of a unique-key
            /// probe and a version-row read per fact key. A second dimension is
            /// probed once per distinct key of the first one's join column.
            /// Null when a column or ON clause needs version rows.
            fn projectedDimensionMap(self: *Query, p: *const B.Plan, label_id: u16, keys: S.IntegerBounds, key_span: usize,
                capacity: usize, record_cells: usize, mapping: u32, buckets: u32, slots: usize, dictionary: u32) Error!?DimensionMap {
                if (comptime !S.compact_enabled) return null;
                if (p.source_count != 2 and p.source_count != 3) return null;
                const first = &self.tables[p.sources[1].table orelse return null];
                const pk = first.primary_column orelse return null;
                if (!self.currentProjection(first) or !keyColumn(first, pk) or !self.onIsProbe(p.sources[1], pk, 1)) return null;
                const label = self.pool.nodes[label_id];
                if (label.kind != .column or label.level != 0 or label.relation == 0 or label.relation >= p.source_count) return null;
                var second: ?*const S.Table = null;
                var second_probe: usize = 0;
                if (p.source_count == 3) {
                    const source = p.sources[2];
                    const dimension = &self.tables[source.table orelse return null];
                    const second_pk = dimension.primary_column orelse return null;
                    const probe = self.pool.nodes[source.probe];
                    if (probe.kind != .column or probe.level != 0 or probe.relation != 1 or !keyColumn(first, probe.column) or
                        !keyColumn(dimension, second_pk) or !self.onIsProbe(source, second_pk, 2)) return null;
                    second = dimension;
                    second_probe = probe.column;
                }
                // The first dimension's label column comes from its projection.
                var codes: ?S.TextCodes = null;
                if (label.relation == 1) {
                    if (label.column >= first.column_count) return null;
                    switch (first.columns[label.column].data_type) {
                        .integer, .integer32, .smallint, .oid, .date => {},
                        .text, .varchar => codes = S.textCodes(first, label.column) orelse return null,
                        else => return null,
                    }
                }
                // Second keys resolve once each over the probe column's hull.
                var memo: u32 = 0;
                var memo_low: i64 = 0;
                var memo_span: usize = 0;
                if (second != null) {
                    const hull = first.scan_codec[second_probe];
                    if (!hull.known) return null;
                    const span = @as(i128, hull.high) - hull.low + 1;
                    if (span > 65536) return null;
                    memo_low = hull.low;
                    memo_span = @intCast(span);
                    memo = try self.refs(memo_span);
                    @memset(self.work.refs[memo..][0..memo_span], unresolved_label);
                }
                var code_records: u32 = 0;
                if (codes) |view| {
                    code_records = try self.refs(@max(view.count, 1));
                    @memset(self.work.refs[code_records..][0..@max(view.count, 1)], absent);
                }
                const first_record = self.work.cell_low;
                var group_ids: usize = 0;
                const key_values = S.scanColumn(first, pk);
                const dense = first.summary.rows == @as(i64, @intCast(first.scan_high));
                const label_bit = @as(u64, 1) << @intCast(label.column);
                const probe_bit = @as(u64, 1) << @intCast(second_probe);
                var tuple_row: S.VersionRowScratch = undefined;
                var block: usize = 0;
                while (block < first.scan_high) : (block += 64) {
                    const count = @min(@as(usize, 64), first.scan_high - block);
                    try self.session.checkpoints(count);
                    var live = liveMask(first, block, count, dense);
                    while (live != 0) {
                        const slot = block + @ctz(live);
                        live &= live - 1;
                        const offset = @as(i128, key_values.get(slot)) - keys.low;
                        if (offset < 0 or offset >= key_span) continue;
                        var record: u32 = absent;
                        if (second) |dimension| {
                            if (first.scan_nonnull[slot] & probe_bit == 0) continue;
                            const at = memo + @as(usize, @intCast(@as(i128, S.scanValue(first, second_probe, slot)) - memo_low));
                            if (self.work.refs[at] == unresolved_label) {
                                self.work.stream_stats.dimension_probes += 1;
                                const probe_key: V.Cell = .{ .integer = S.scanValue(first, second_probe, slot) };
                                const visible = S.lookupVersionAt(dimension, &probe_key, self.snap);
                                self.work.refs[at] = if (visible == null) absent else if (label.relation == 2) blk: {
                                    const value = S.borrowVersionRow(dimension, visible.?, &tuple_row)[label.column];
                                    break :blk try self.internLabel(&value, capacity, record_cells, buckets, slots, dictionary, &group_ids);
                                } else present_label;
                            }
                            record = self.work.refs[at];
                            if (record == absent) continue;
                        }
                        if (label.relation == 1) {
                            if (first.scan_nonnull[slot] & label_bit == 0) {
                                const value: V.Cell = .null_value;
                                record = try self.internLabel(&value, capacity, record_cells, buckets, slots, dictionary, &group_ids);
                            } else if (codes) |view| {
                                const code = view.codes[slot];
                                record = self.work.refs[code_records + code];
                                if (record == absent) {
                                    const value: V.Cell = .{ .text = V.Text.fromValueBytes(view.text(code)) };
                                    record = try self.internLabel(&value, capacity, record_cells, buckets, slots, dictionary, &group_ids);
                                    self.work.refs[code_records + code] = record;
                                }
                            } else {
                                const value = slotCell(first, label.column, slot);
                                record = try self.internLabel(&value, capacity, record_cells, buckets, slots, dictionary, &group_ids);
                            }
                        }
                        self.work.refs[mapping + @as(usize, @intCast(offset))] = record;
                    }
                }
                self.work.stream_stats.dimension_group_keys += key_span;
                self.work.stream_stats.projected_maps += 1;
                return .{ .mapping = mapping, .dictionary = dictionary, .groups = group_ids, .first_record = first_record };
            }

            /// A projected integral or DATE value as the Cell its version row holds.
            fn slotCell(table: *const S.Table, column: usize, slot: usize) V.Cell {
                const value = S.scanValue(table, column, slot);
                return if (table.columns[column].data_type == .date) .{ .date = @intCast(value) } else .{ .integer = value };
            }

            /// Exact mixed-radix IDs for small tuples of dictionary-coded
            /// columns. Copy the label cells only when a tuple is first seen.
            fn projectedTextTupleMap(self: *Query, p: *const B.Plan, labels: []const u16, keys: S.IntegerBounds,
                key_span: usize, capacity: usize, record_cells: usize, mapping: u32, dictionary: u32) Error!?DimensionMap {
                if (comptime !S.compact_enabled) return null;
                if (p.source_count != 2) return null;
                const dimension = &self.tables[p.sources[1].table orelse return null];
                const pk = dimension.primary_column orelse return null;
                if (!self.currentProjection(dimension) or !keyColumn(dimension, pk) or !self.onIsProbe(p.sources[1], pk, 1)) return null;

                const Column = struct { view: S.TextCodes, bit: u64, stride: usize };
                var storage_columns: [config.columns]Column = undefined;
                const columns = storage_columns[0..labels.len];
                var domain: usize = 1;
                for (labels, columns) |id, *column| {
                    const label = &self.pool.nodes[id];
                    if (label.kind != .column or label.level != 0 or label.relation != 1) return null;
                    const view = S.textCodes(dimension, label.column) orelse return null;
                    column.* = .{ .view = view, .bit = @as(u64, 1) << @intCast(label.column), .stride = domain };
                    const product = @mulWithOverflow(domain, view.count + 1);
                    if (product[1] != 0 or product[0] > @max(key_span, 64)) return null;
                    domain = product[0];
                }
                if (domain > self.work.ref_high - self.work.ref_low) return null;
                const by_tuple = self.work.refs[try self.refs(domain)..][0..domain];
                @memset(by_tuple, absent);
                const first_record = self.work.cell_low;
                const primary = S.scanColumn(dimension, pk);
                const dense = dimension.summary.rows == @as(i64, @intCast(dimension.scan_high));
                var groups: usize = 0;
                var block: usize = 0;
                while (block < dimension.scan_high) : (block += 64) {
                    const count = @min(@as(usize, 64), dimension.scan_high - block);
                    try self.session.checkpoints(count);
                    var visible = liveMask(dimension, block, count, dense);
                    while (visible != 0) {
                        const slot = block + @ctz(visible);
                        visible &= visible - 1;
                        const offset = @as(i128, primary.get(slot)) - keys.low;
                        if (offset < 0 or offset >= key_span) continue;
                        const flags = dimension.scan_nonnull[slot];
                        var tuple_id: usize = 0;
                        for (columns) |column| {
                            if (flags & column.bit != 0) tuple_id += (@as(usize, column.view.codes[slot]) + 1) * column.stride;
                        }
                        const entry = &by_tuple[tuple_id];
                        if (entry.* == absent) {
                            if (groups == capacity) return error.WorkspaceCapacity;
                            const record = try self.cells(record_cells);
                            for (columns, self.work.cells[record..][0..labels.len]) |column, *cell| {
                                cell.* = if (flags & column.bit == 0) .null_value else
                                    .{ .text = V.Text.fromValueBytes(column.view.text(column.view.codes[slot])) };
                            }
                            const bytes: [*]u8 = @ptrCast(&self.work.cells[record + labels.len]);
                            @memset(bytes[0..(record_cells - labels.len) * @sizeOf(V.Cell)], 0);
                            self.work.refs[dictionary + groups] = record;
                            entry.* = record;
                            groups += 1;
                        }
                        self.work.refs[mapping + @as(usize, @intCast(offset))] = entry.*;
                    }
                }
                self.work.stream_stats.projected_maps += 1;
                return .{ .mapping = mapping, .dictionary = dictionary, .groups = groups, .first_record = first_record };
            }

            /// Inputs have already proven unique-key, nonthrowing dependencies
            /// in source order. Mapping cells own their label and zeroed payload.
            const DimensionBranch = struct {
                stage_roots: []const u8,
                root: usize,
                predicates: []const CompactPredicate,
                dimension_filters: []const u16 = &.{},
                condition_labels: bool = false,
            };

            fn dimensionMap(self:*Query,p:*const B.Plan,labels:[]const u16,join_column:u16,keys:S.IntegerBounds,
                key_span:usize,capacity:usize,record_cells:usize,branch:?DimensionBranch) Error!DimensionMap {
                const mapping=try self.refs(key_span);@memset(self.work.refs[mapping..][0..key_span],absent);
                const direct_mask = branch != null and branch.?.condition_labels;
                // A condition map contains masks instead of record handles.
                // A nonzero group count indicates that at least one key joined.
                const dictionary = if (direct_mask) 0 else try self.refs(capacity);
                if (branch == null and labels.len > 1) {
                    if (try self.projectedTextTupleMap(p, labels, keys, key_span, capacity, record_cells, mapping, dictionary)) |projected| return projected;
                }
                var slots: usize = if (direct_mask) 0 else 2;
                if (!direct_mask) {
                    while (slots < capacity * 2) : (slots *= 2) {}
                }
                const buckets = if (direct_mask) 0 else try self.refs(slots);
                @memset(self.work.refs[buckets..][0..slots], absent);
                var group_ids:usize=0;
                if (branch == null and labels.len == 1) {
                    if (try self.projectedDimensionMap(p, labels[0], keys, key_span, capacity, record_cells, mapping, buckets, slots, dictionary)) |projected| return projected;
                    if (try self.laneDimensionMap(p, labels[0], join_column, keys, key_span, capacity, record_cells, mapping, buckets, slots, dictionary)) |lane_map| return lane_map;
                }
                const first_record=self.work.cell_low;
                var ctx=self.context(null);var fact:[config.columns]V.Cell=undefined;ctx.row=null;ctx.tuple[0]=&fact;
                var tuple_rows: TupleRows = undefined;
                var values: [config.columns]*const V.Cell = undefined;
                for(0..key_span) |index| {
                    try self.session.checkpoint();self.work.stream_stats.dimension_group_keys+=1;
                    const root_key: i64 = @intCast(@as(i128, keys.low) + index);
                    if (branch) |selected| {
                        const keep_key = for (selected.predicates) |item| {
                            if (item.column == join_column and !compactValueKeeps(root_key, item)) break false;
                        } else true;
                        if (!keep_key) continue;
                    }
                    fact[join_column]=.{.integer=root_key};
                    var matched=true;
                    for(p.sources[1..p.source_count],1..) |source,stage| {
                        if (branch) |selected| if (selected.stage_roots[stage] != selected.root) continue;
                        var temporary:V.Cell=undefined;
                        const key=if(stage==1) &fact[join_column] else try E.evalRef(&ctx,source.probe,&temporary);
                        if(key.*==.null_value) {matched=false;break;}
                        self.work.stream_stats.dimension_probes+=1;
                        const dimension=&self.tables[source.table.?];
                        const visible=S.lookupVersionAt(dimension,key,self.snap) orelse {matched=false;break;};
                        ctx.tuple[stage]=S.borrowVersionRow(dimension,visible,&tuple_rows[stage]);
                        if(source.on!=none and (try E.truth(&ctx,source.on))!=true) {matched=false;break;}
                    }
                    if(!matched) continue;
                    if (branch) |selected| {
                        for (selected.dimension_filters) |filter| {
                            if ((try E.truth(&ctx, filter)) != true) {
                                matched = false;
                                break;
                            }
                        }
                        if (!matched) continue;
                    }
                    if (direct_mask) {
                        var mask: u32 = 0;
                        for (labels, 0..) |id, bit| {
                            if ((try E.truth(&ctx, id)) == true) mask |= @as(u32, 1) << @as(u5, @intCast(bit));
                        }
                        self.work.refs[mapping + index] = mask;
                        group_ids = 1;
                        continue;
                    }
                    var hash: usize = 0;
                    for (labels, values[0..labels.len]) |id, *value| {
                        value.* = E.columnRef(&ctx, &self.pool.nodes[id]);
                        const part = if (value.*.* == .null_value) @as(usize, 0x9e3779b9) else V.hash(value.*);
                        hash = (hash *% 16777619) ^ part;
                    }
                    var bucket = hash & (slots - 1);
                    while(true) {
                        try self.session.checkpoint();self.work.stream_stats.probes+=1;
                        const found=self.work.refs[buckets+bucket];
                        if(found==absent) {
                            if(group_ids==capacity) return error.WorkspaceCapacity;
                            const record = try self.cells(record_cells);
                            for (self.work.cells[record..][0..labels.len], values[0..labels.len]) |*cell, value| cell.* = value.*;
                            if (record_cells != labels.len) {
                                const bytes: [*]u8 = @ptrCast(&self.work.cells[record + labels.len]);
                                @memset(bytes[0..(record_cells - labels.len) * @sizeOf(V.Cell)], 0);
                            }
                            self.work.refs[dictionary+group_ids]=record;self.work.refs[buckets+bucket]=record;
                            self.work.refs[mapping+index]=record;group_ids+=1;break;
                        }
                        const equal = for (self.work.cells[found..][0..labels.len], values[0..labels.len]) |*cell, value| {
                            if (V.compare(value, cell) != 0) break false;
                        } else true;
                        if (equal) {self.work.refs[mapping+index]=found;break;}
                        bucket=(bucket+1)&(slots-1);
                    }
                }
                return .{.mapping=mapping,.dictionary=dictionary,.groups=group_ids,.first_record=first_record};
            }

            /// Admits the compact DISTINCT fold: a dense scan with one DISTINCT
            /// channel inside its domain and at most two SUMs, records laid out
            /// contiguously, and per-lane arrays that fit half of the remaining
            /// cell scratch. Returns the helper lanes, or null for the record
            /// path. Builds the join-index -> record-ordinal map.
            fn compactDistinct(self: *Query, scan: anytype, mapping_at: usize, span: usize, records_to: usize, record_cells: usize) Error!?usize {
                if (!scan.denseMode() or record_cells == 0) return null;
                var channel: ?usize = null;
                var sum_count: usize = 0;
                for (scan.transitions, 0..) |item, index| {
                    if (scan.distinct[index]) {
                        if (channel != null or !scan.inside[index]) return null;
                        channel = index;
                    } else if (item.kind == .sum_integer or item.kind == .sum_wide) {
                        if (sum_count == 2) return null;
                        scan.compact_sums[sum_count] = index;
                        sum_count += 1;
                    }
                }
                const distinct_channel = channel orelse return null;
                const region = records_to - scan.region_from;
                if (region == 0 or region % record_cells != 0) return null;
                const records = region / record_cells;
                const words = scan.domains[distinct_channel].words;
                const bytes = @TypeOf(scan.*).compactBytes(records, words);
                const lane_cells = (bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                if (self.work.ref_high - self.work.ref_low < span) return null;
                if (self.work.cell_high - self.work.cell_low < 2 * lane_cells) return null;
                const ordinals_at = try self.refs(span);
                const ordinals = self.work.refs[ordinals_at..][0..span];
                for (self.work.refs[mapping_at..][0..span], ordinals) |record, *ordinal| {
                    if (record == absent) {
                        ordinal.* = absent;
                        continue;
                    }
                    if (record < scan.region_from or (record - scan.region_from) % record_cells != 0) return null;
                    ordinal.* = @intCast((record - scan.region_from) / record_cells);
                }
                const helpers = self.laneHelpersFor(scan.table.scan_high, lane_cells * @sizeOf(V.Cell));
                scan.compact_from = try self.cells(lane_cells * (1 + helpers));
                scan.compact_cells = lane_cells;
                scan.compact_records = records;
                scan.compact_words = words;
                scan.compact_channel = distinct_channel;
                scan.compact_sum_count = sum_count;
                scan.ordinals = ordinals.ptr;
                // Lane 0 starts here; helpers clear their own arrays in begin.
                scan.begin(0);
                return helpers;
            }

            fn distinctOutput(self: *const Query, p: *const B.Plan, id: u16) bool {
                const node = &self.pool.nodes[id];
                return node.column >= p.key_count and p.aggs[node.column - p.key_count].distinct;
            }

            fn lateDistinctHaving(self: *const Query, p: *const B.Plan, id: u16) bool {
                if (id == none) return true;
                const node = &self.pool.nodes[id];
                if (node.kind == .and_op) return self.lateDistinctHaving(p, node.a) and self.lateDistinctHaving(p, node.b);
                if (node.kind != .binary) return false;
                switch (node.op) { .eq, .ne, .lt, .le, .gt, .ge => {}, else => return false }
                for ([_]u16{ node.a, node.b }) |arg| {
                    const term = &self.pool.nodes[arg];
                    if (term.kind == .int_literal) continue;
                    if (term.kind != .column or term.level != 0 or term.relation != group_relation or
                        !value_module.integral(term.ty) or term.column >= @as(usize, p.key_count) + p.agg_count or self.distinctOutput(p, arg)) return false;
                }
                return true;
            }

            /// Only direct, nonthrowing projections can be filled later.
            /// HAVING, ordering and the chosen rows must be independent of
            /// the DISTINCT counts. The optimization budget does not limit SQL.
            fn lateDistinctEligible(self: *const Query, p: *const B.Plan, table: *const S.Table, span: usize, join_column: u16) bool {
                if (p.limit == 0 or p.limit > @min(span / 8, 128) or p.order_count == 0 or p.offset != 0 or
                    p.distinct != .none or p.with_ties or !self.lateDistinctHaving(p, p.having) or
                    table.summary.rows != @as(i64, @intCast(table.scan_high)) or
                    table.summary.columns[join_column].nonnull != table.summary.rows) return false;
                for (p.targets[0..p.width]) |id| {
                    const key = self.pool.nodes[id];
                    if (key.kind != .column or key.level != 0 or key.relation != group_relation or
                        key.column >= @as(usize, p.key_count) + p.agg_count) return false;
                }
                for (p.order[0..p.order_count]) |order| {
                    if (self.distinctOutput(p, p.targets[order.column])) return false;
                }
                for (p.aggs[0..p.agg_count]) |agg| {
                    if (agg.distinct and table.summary.columns[self.pool.nodes[agg.arg].column].nonnull != table.summary.rows) return false;
                }
                return true;
            }

            /// The result handles are recorded in allocation order. Ranking
            /// changes only their order, so the original group is still known.
            fn lateDistinctOrigin(handles_in_order: []const u32, handle: u32) usize {
                var lo: usize = 0;
                var hi = handles_in_order.len;
                while (lo < hi) {
                    const middle = lo + (hi - lo) / 2;
                    if (handles_in_order[middle] < handle) lo = middle + 1 else hi = middle;
                }
                return lo;
            }

            noinline fn completeLateDistinct(self: *Query, p: *const B.Plan, table: *const S.Table,
                layout: *const DistinctLayout, scan: *const DistinctScan, map: DimensionMap, record_cells: usize,
                key_span: usize, outputs: []const u32, origins: []const u32, chosen: List) Error!void {
                const winners = self.handles(chosen);
                if (winners.len == 0) return;
                if (layout.cells > (self.work.cell_high - self.work.cell_low) / winners.len) return error.WorkspaceCapacity;
                const bitmap = self.distinctWords(try self.cells(layout.cells * winners.len), layout.words * winners.len);
                @memset(bitmap, 0);
                const ranked = self.work.refs[try self.refs(map.groups)..][0..map.groups];
                @memset(ranked, absent);
                for (winners, 0..) |handle, rank| {
                    const original = origins[lateDistinctOrigin(outputs, handle)];
                    ranked[(original - map.first_record) / record_cells] = @intCast(rank);
                }
                const mapping = self.work.refs[map.mapping..][0..key_span];
                for (mapping) |*record| if (record.* != absent) {
                    record.* = ranked[(record.* - map.first_record) / record_cells];
                };
                var columns: [config.columns]usize = undefined;
                var column_count: usize = 0;
                for (p.aggs[0..p.agg_count], 0..) |agg, channel| if (agg.distinct) {
                    columns[column_count] = channel;
                    column_count += 1;
                };
                const block_rows = 256;
                var keys: [block_rows]u32 = undefined;
                var slots: usize = 0;
                var work_count: usize = 0;
                if (scan.denseMode() and try self.lateDistinctSummary(p, table, layout, @bitCast(scan.low), mapping, columns[0..column_count], bitmap))
                    slots = table.scan_high;
                while (slots < table.scan_high) : (slots += block_rows) {
                    const count = @min(@as(usize, block_rows), table.scan_high - slots);
                    try self.session.checkpoints(count);
                    scan.key.indexes(slots, @bitCast(scan.low), keys[0..count]);
                    self.work.stream_stats.scan_bytes += @as(usize, count) * scan.key.width;
                    for (keys[0..count], 0..) |key, position| {
                        const rank = mapping[key];
                        if (rank == absent) continue;
                        const words = bitmap[@as(usize, rank) * layout.words ..][0..layout.words];
                        for (columns[0..column_count]) |channel| {
                            const domain = layout.domains[channel];
                            const source = scan.columns[channel];
                            const relative = @as(u64, @bitCast(source.get(slots + position))) -% @as(u64, @bitCast(domain.base));
                            if (relative >= domain.span) return error.WorkspaceCapacity;
                            words[domain.offset + @as(usize, @intCast(relative / 64))] |= @as(u64, 1) << @as(u6, @truncate(relative));
                            self.work.stream_stats.scan_bytes += source.width;
                        }
                        work_count += column_count;
                    }
                    try self.session.checkpoints(work_count);
                    work_count = 0;
                }
                for (winners, 0..) |handle, rank| {
                    var counts: [config.columns]i64 = undefined;
                    const words = bitmap[rank * layout.words ..][0..layout.words];
                    for (columns[0..column_count]) |channel| {
                        const domain = layout.domains[channel];
                        try self.session.checkpoint();
                        var count: i64 = 0;
                        for (words[domain.offset..][0..domain.words]) |word| count += @popCount(word);
                        counts[channel] = count;
                    }
                    for (p.targets[0..p.width], self.work.cells[handle..][0..p.width]) |id, *cell| {
                        if (self.distinctOutput(p, id)) cell.* = .{ .integer = counts[self.pool.nodes[id].column - p.key_count] };
                    }
                }
                self.work.stream_stats.distinct_bitmap_bytes += winners.len * layout.words * 8;
                self.work.stream_stats.late_distinct_plans += 1;
            }

            /// Exact distinct membership belongs to final dimension labels, not
            /// individual foreign keys: counts cannot be added across key-local
            /// distinct sets. Reuse the existing admitted bitmap domains.
            noinline fn dimensionDistinctGroup(self:*Query,p:*const B.Plan,outer:?*const E.Context,table:*const S.Table) Error!?List {
                if(outer!=null or p.correlated or p.source_count<2 or p.key_count==0 or p.agg_count==0 or !self.factPredicateProven(p.where,table) or
                    !self.committed_only or !table.summary.valid or table.summary.rows<=0 or table.summary.csn>self.snap.csn or table.scan_high!=table.row_high) return null;
                if(comptime config.numeric_digits<39) return null;
                if(p.sources[1].probe==none) return null;
                const join_key=self.pool.nodes[p.sources[1].probe];
                if(join_key.kind!=.column or join_key.level!=0 or join_key.relation!=0 or !value_module.integral(join_key.ty)) return null;
                if (!self.dimensionChain(p, join_key.column)) return null;
                const labels = p.keys[0..p.key_count];
                for (labels) |id| {
                    const label = &self.pool.nodes[id];
                    if (label.kind != .column or label.level != 0 or label.relation == 0 or label.relation >= p.source_count or
                        !S.summaryKeyType(self.tables[p.sources[label.relation].table.?].columns[label.column].data_type)) return null;
                }
                var transitions:[config.columns]Transition=undefined;
                if(!self.prepareTransitionsMode(p,transitions[0..p.agg_count],true,false)) return null;
                const distinct=self.distinctLayout(p) orelse return null;if(!distinct.active) return null;
                for(transitions[0..p.agg_count]) |item| if(item.kind==.sum_integer and table.summary.columns[item.column].nonnull!=0) {
                    const amounts=table.integer_bounds[item.column];if(!amounts.known) return null;const n=@as(i128,table.summary.rows);
                    if(n*@as(i128,@min(amounts.low,0)) < -9223372036854775808 or n*@as(i128,@max(amounts.high,0))>9223372036854775807) return null;
                };
                const keys=table.integer_bounds[join_key.column];if(!keys.known) return null;
                const span128=@as(i128,keys.high)-keys.low+1;
                const available_refs=self.work.ref_high-self.work.ref_low;const available_cells=self.work.cell_high-self.work.cell_low;
                if(span128<=0 or span128>=available_refs) return null;const span:usize=@intCast(span128);
                const state_bytes=factor_header+p.agg_count*@sizeOf(FactorAggregate);
                const state_cells=(state_bytes+@sizeOf(V.Cell)-1)/@sizeOf(V.Cell);
                const state_offset = labels.len + p.agg_count;
                const record_base = state_offset + state_cells;
                const late = self.lateDistinctEligible(p, table, span, join_key.column);
                const distinct_words = if (late) 0 else distinct.words;
                const record_sum=@addWithOverflow(record_base,if (late) 0 else distinct.cells);if(record_sum[1]!=0) return null;
                const record_cells=record_sum[0];const output_sum=@addWithOverflow(record_cells,@as(usize,p.width));if(output_sum[1]!=0) return null;
                const capacity=@min(span,@min(available_cells/output_sum[0],(available_refs-span)/8));if(capacity==0) return null;
                const cell_start=self.work.cell_low;const ref_start=self.work.ref_low;
                const map = try self.dimensionMap(p, labels, join_key.column, keys, span, capacity, record_cells, null);
                const records_to=self.work.cell_low;
                const key_nonnull=table.summary.columns[join_key.column].nonnull==table.summary.rows;
                const dense=table.summary.rows==@as(i64,@intCast(table.scan_high));
                var nonnull:[config.columns]bool=undefined;
                for(transitions[0..p.agg_count],0..) |item,index| nonnull[index]=item.kind==.count_star or table.summary.columns[item.column].nonnull==table.summary.rows;
                var distinct_scan: DistinctScan = .{ .table = table, .transitions = transitions[0..p.agg_count], .key = S.scanColumn(table, join_key.column),
                    .key_bit = @as(u64, 1) << @intCast(join_key.column), .key_nonnull = key_nonnull, .dense = dense, .low = @bitCast(keys.low),
                    .mapping = self.work.refs[map.mapping..].ptr, .cells = self.cellBase(), .state_offset = state_offset,
                    .seen_offset = record_base, .region_from = map.first_record, .region_cells = records_to - map.first_record, .shadow_from = 0 };
                for (transitions[0..p.agg_count], p.aggs[0..p.agg_count], 0..) |item, agg, index| {
                    distinct_scan.columns[index] = S.scanColumn(table, item.column);
                    distinct_scan.bits[index] = if (item.kind == .count_star or nonnull[index]) 0 else @as(u64, 1) << @intCast(item.column);
                    distinct_scan.distinct[index] = agg.distinct and !late;
                    distinct_scan.domains[index] = distinct.domains[index];
                    if (agg.distinct and !late) {
                        // Every published value inside the bitmap domain: no per-row range check.
                        const codec = table.scan_codec[item.column];
                        const domain = distinct.domains[index];
                        distinct_scan.inside[index] = codec.known and domain.span <= 0xffffffff and codec.low >= domain.base and
                            @as(i128, codec.high) - domain.base < domain.span;
                    }
                }
                distinct_scan.all_present = for (distinct_scan.bits[0..p.agg_count]) |bit| {
                    if (bit != 0) break false;
                } else true;
                var helpers: usize = 0;
                const summarized = distinct_scan.denseMode() and try self.foldDistinctSummary(p, table, join_key.column, keys.low,
                    self.work.refs[map.mapping..][0..span], transitions[0..p.agg_count], &distinct, late, state_offset, record_base, distinct_words);
                if (summarized) {} else if (try self.compactDistinct(&distinct_scan, map.mapping, span, records_to, record_cells)) |lane_helpers| {
                    helpers = lane_helpers;
                } else {
                    helpers = self.laneHelpersFor(table.scan_high, distinct_scan.region_cells * @sizeOf(V.Cell));
                    if (helpers != 0) distinct_scan.shadow_from = try self.cells(distinct_scan.region_cells * helpers);
                }
                const lanes = if (summarized) 0 else try self.runLanes(DistinctScan, &distinct_scan, table.scan_high, helpers);
                if (distinct_scan.compact_cells != 0) self.work.stream_stats.compact_folds += 1;
                var distinct_updates: usize = 0;
                for (0..lanes) |index| {
                    const lane_stats = distinct_scan.stats[index];
                    self.work.stream_stats.rows += lane_stats.rows;
                    self.work.stream_stats.dimension_group_rows += lane_stats.grouped;
                    self.work.stream_stats.scan_bytes += lane_stats.bytes;
                    distinct_updates += lane_stats.distinct;
                    if (distinct_scan.compact_cells != 0) {
                        distinct_scan.compactFlush(index, record_cells);
                        continue;
                    }
                    if (index == 0) continue;
                    const delta = distinct_scan.delta(index);
                    for (self.work.refs[map.dictionary..][0..map.groups]) |record| {
                        const into: [*]u8 = @ptrCast(&self.work.cells[record + state_offset]);
                        const from: [*]u8 = @ptrCast(&self.work.cells[record + delta + state_offset]);
                        if (factorRows(from).* == 0) continue;
                        factorRows(into).* += factorRows(from).*;
                        for (factorStates(into, p.agg_count), factorStates(from, p.agg_count)) |*state, add| {
                            state.count += add.count;
                            state.total += add.total;
                        }
                        const seen = self.distinctWords(record + @as(u32, @intCast(record_base)), distinct_words);
                        const more = self.distinctWords(@intCast(record + delta + record_base), distinct_words);
                        for (seen, more) |*word, extra| word.* |= extra;
                    }
                }
                if (distinct_scan.denseMode()) distinct_scan.denseCounts(self.work.refs[map.dictionary..][0..map.groups]);
                // Each distinct membership update is charged as before.
                try self.session.checkpoints(distinct_updates);
                if(map.groups>1) {
                    const scratch=try self.refs(map.groups);const sorter:GroupSorter=.{.query=self,.width=p.key_count};
                    _=try sort_module.mergeSort(self.work.refs[map.dictionary..][0..map.groups],self.work.refs[scratch..][0..map.groups],&sorter);
                }
                const rank_handles: []u32 = if (late) self.work.refs[try self.refs(map.groups)..][0..map.groups] else &.{};
                const rank_groups: []u32 = if (late) self.work.refs[try self.refs(map.groups)..][0..map.groups] else &.{};
                var accepted: usize = 0;
                var out:List=.{};var groups:usize=0;
                for(self.work.refs[map.dictionary..][0..map.groups]) |record| {
                    const bytes:[*]u8=@ptrCast(&self.work.cells[record+state_offset]);if(factorRows(bytes).*==0) continue;
                    var values:[config.columns]Accumulator=undefined;
                    const seen = self.distinctWords(record + @as(u32, @intCast(record_base)), distinct_words);
                    for (factorStates(bytes, p.agg_count), transitions[0..p.agg_count], p.aggs[0..p.agg_count], distinct.domains[0..p.agg_count], values[0..p.agg_count]) |channel, item, agg, domain, *value| {
                        value.*=.{.count=channel.count,.wide=channel.total,.integer=if(item.kind==.sum_integer) @intCast(channel.total) else 0};
                        if (agg.distinct and !late) {
                            // Membership is idempotent. Counting set bits here removes
                            // the duplicate branch and count update from the fact scan.
                            const words = seen[domain.offset..][0..domain.words];
                            var start_word: usize = 0;
                            while (start_word < words.len) {
                                try self.session.checkpoint();
                                const end_word = start_word + @min(words.len - start_word, 256);
                                for (words[start_word..end_word]) |word| value.count += @popCount(word);
                                start_word = end_word;
                            }
                        }
                    }
                    const before = out.count;
                    try self.projectGroup(p,record,values[0..p.agg_count],outer,&out);groups+=1;
                    if (late and out.count != before) {
                        rank_handles[accepted] = self.work.refs[out.start + before];
                        rank_groups[accepted] = record;
                        accepted += 1;
                    }
                }
                const result=try self.finish(p,out);
                if (late) try self.completeLateDistinct(p, table, &distinct, &distinct_scan, map, record_cells,
                    span, rank_handles[0..accepted], rank_groups[0..accepted], result);
                self.work.stream_stats.dimension_distinct_plans+=1;self.work.stream_stats.dimension_group_ids+=map.groups;
                self.work.stream_stats.groups+=groups;self.work.stream_stats.distinct_bitmap_bytes+=map.groups*distinct_words*8;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,self.work.cell_low-cell_start);
                self.work.stream_stats.scratch_refs=@max(self.work.stream_stats.scratch_refs,self.work.ref_low-ref_start);
                return result;
            }

            const DimensionGroupMode = enum { numeric, date_format, rollup };
            const NarrowFactorAggregate = struct { total: i64 = 0, count: i64 = 0 };
            const DimensionTransitions = struct {
                join_column: u16,
                fact_key_id: u16,
                fact_key: ast.Node,
                fact_position: usize,
                labels: []const u16,
                channels: []const Transition,
                aggregate_channels: []const u16,
            };
            const DimensionScan = struct {
                /// The table joined on the fact's join column.
                dimension: ?*const S.Table = null,
                mapping: u32,
                label_cells: usize,
                key_span: usize = 0,
                join_low: i64,
                fact_low: i64,
                fact_span: usize,
                stride: usize,
                join_nonnull: bool,
                fact_nonnull: bool,
                channel_nonnull: []const bool,
                records_from: usize,
                records_to: usize,
                buckets: usize,
                record_cells: usize,
            };

            fn sumPrefixesFitI64(table: *const S.Table, column: u16) bool {
                if (table.summary.columns[column].nonnull == 0) return true;
                const bounds = table.integer_bounds[column];
                if (!bounds.known) return false;
                const rows: i128 = table.summary.rows;
                // Every subset fits, including scan prefixes and disjoint
                // rollup merges. The observed final sum alone is insufficient.
                return rows * @as(i128, @min(bounds.low, 0)) >= -9223372036854775808 and
                    rows * @as(i128, @max(bounds.high, 0)) <= 9223372036854775807;
            }

            /// Keep one state per direct transition. Wide SUM and AVG over
            /// the same input share count and sum, with their own finalizers.
            /// Checked int8 SUM keeps its distinct transition kind.
            fn shareDimensionTransitions(transitions: []Transition, aggregate_channels: []u16) usize {
                var count: usize = 0;
                for (0..transitions.len) |index| {
                    const transition = transitions[index];
                    var channel: usize = 0;
                    while (channel < count) : (channel += 1) {
                        const candidate = transitions[channel];
                        if (candidate.kind == transition.kind and candidate.column == transition.column) break;
                    }
                    if (channel == count) {
                        transitions[count] = transition;
                        count += 1;
                    }
                    aggregate_channels[index] = @intCast(channel);
                }
                return count;
            }

            fn appendDimensionGroup(self: *Query, p: *const B.Plan, records: *List, fact_position: usize,
                fact_value: V.Cell, record: ?u32, bucket: usize) Error!void {
                const at = try self.cells(p.key_count + p.agg_count + 2);
                const keys = self.work.cells[at..][0..p.key_count];
                if (record) |source| {
                    @memcpy(keys[0..fact_position], self.work.cells[source..][0..fact_position]);
                    @memcpy(keys[fact_position + 1 ..], self.work.cells[source + fact_position ..][0 .. p.key_count - fact_position - 1]);
                } else @memset(keys, .null_value);
                keys[fact_position] = fact_value;
                self.work.cells[at + p.key_count + p.agg_count] = .{ .integer = record orelse 0 };
                self.work.cells[at + p.key_count + p.agg_count + 1] = .{ .integer = @intCast(bucket) };
                try self.push(records, at);
            }

            /// The fact fold of dimensionGroup over a range of slots. Formatted
            /// date keys are resolved before the scan; lanes only read them.
            fn DimensionLanes(comptime format_dates: bool, comptime Aggregate: type, comptime all_nonnull: bool) type {
                return struct {
                    const Scan = @This();
                    table: *const S.Table,
                    channels: []const Transition,
                    columns: [config.columns]S.ScanColumn = undefined,
                    /// Nonnull bit to test per channel; 0 when always present.
                    bits: [config.columns]u64 = undefined,
                    join: S.ScanColumn,
                    join_bit: u64,
                    join_nonnull: bool,
                    fact: S.ScanColumn,
                    fact_bit: u64,
                    fact_nonnull: bool,
                    dense: bool,
                    join_low: u64,
                    fact_low: u64,
                    fact_span: usize,
                    stride: usize,
                    mapping: [*]const u32,
                    days: [*]const u32,
                    cells: [*]V.Cell,
                    label_cells: usize,
                    region_from: usize,
                    region_cells: usize,
                    shadow_from: usize = 0,
                    stats: [max_scan_lanes]RecordLaneStats = @splat(.{}),
                    /// Compact fold (dense, NULL-free, join and fact keys of 1 or 2
                    /// bytes, at most two SUMs): each lane adds into arrays indexed
                    /// by group = record ordinal x buckets + fact value -- rows,
                    /// then one total array per SUM, the oracle loop's layout --
                    /// added into the records once after the scan. 0 cells: off.
                    compact_cells: usize = 0,
                    compact_from: usize = 0,
                    groups: usize = 0,
                    compact_sums: [2]usize = undefined,
                    compact_sum_count: usize = 0,
                    /// Join index -> record ordinal x buckets, or `absent`.
                    group_of: [*]const u32 = undefined,
                    const Total = @FieldType(Aggregate, "total");
                    fn delta(scan: *const Scan, index: usize) usize {
                        return recordDelta(scan.region_from, scan.region_cells, scan.shadow_from, index);
                    }
                    fn begin(scan: *Scan, index: usize) void {
                        if (scan.compact_cells != 0) {
                            @memset(scan.compactBase(index)[0 .. scan.compact_cells * @sizeOf(V.Cell)], 0);
                            return;
                        }
                        const bytes: [*]u8 = @ptrCast(&scan.cells[scan.region_from + scan.delta(index)]);
                        @memset(bytes[0 .. scan.region_cells * @sizeOf(V.Cell)], 0);
                    }
                    fn compactBase(scan: *const Scan, index: usize) [*]u8 {
                        return @ptrCast(&scan.cells[scan.compact_from + index * scan.compact_cells]);
                    }
                    fn compactTotalsAt(groups: usize) usize {
                        return (groups * @sizeOf(i64) + 15) / 16 * 16;
                    }
                    fn compactBytes(groups: usize) usize {
                        return compactTotalsAt(groups) + 2 * groups * @sizeOf(Total);
                    }
                    fn compactTyped(scan: *Scan, index: usize, start: usize, end: usize, comptime J: type, comptime F: type, comptime n: usize) bool {
                        const block_rows = 1024;
                        const base = scan.compactBase(index);
                        const groups = scan.groups;
                        const rows: [*]i64 = @ptrCast(@alignCast(base));
                        var totals: [n][*]Total = undefined;
                        inline for (0..n) |k| totals[k] = @ptrCast(@alignCast(base + compactTotalsAt(groups) + k * groups * @sizeOf(Total)));
                        const joins: [*]const J = @ptrCast(@alignCast(scan.join.bytes));
                        const join_shift: u32 = @truncate(@as(u64, @bitCast(scan.join.base)) -% scan.join_low);
                        const facts: [*]const F = @ptrCast(@alignCast(scan.fact.bytes));
                        const fact_shift: u32 = @truncate(@as(u64, @bitCast(scan.fact.base)) -% scan.fact_low);
                        const group_of = scan.group_of;
                        const days = scan.days;
                        var values: [n][block_rows]i64 = undefined;
                        var lane_stats = scan.stats[index];
                        defer scan.stats[index] = lane_stats;
                        var block = start;
                        while (block < end) : (block += block_rows) {
                            const count: usize = @min(block_rows, end - block);
                            lane_stats.rows += count;
                            lane_stats.bytes += count * (@sizeOf(J) + @sizeOf(F));
                            var columns: [n][]const i64 = undefined;
                            inline for (0..n) |k| {
                                const column = scan.columns[scan.compact_sums[k]];
                                columns[k] = column.block(block, values[k][0..count]);
                                lane_stats.bytes += count * column.width;
                            }
                            // Two passes: the block's groups from the key lookups
                            // alone, then the adds. Keeping the lookups out of the
                            // read-modify-write loop matters on AMD Zen 3/4 (1.4x
                            // the oracle loop there, against 1.8-2.7x in one pass).
                            var slots: [block_rows]u32 = undefined;
                            for (joins[block..][0..count], facts[block..][0..count], slots[0..count]) |join_stored, fact_stored, *slot| {
                                const first = group_of[@as(u32, join_stored) +% join_shift];
                                const fact_offset: u32 = @as(u32, fact_stored) +% fact_shift;
                                const value: u32 = if (format_dates) blk: {
                                    const resolved = days[fact_offset];
                                    if (resolved == absent) return false;
                                    break :blk resolved;
                                } else fact_offset;
                                slot.* = if (first == absent) absent else first + value;
                            }
                            var kept: usize = 0;
                            for (slots[0..count], 0..) |slot, position| {
                                if (slot == absent) continue;
                                rows[slot] += 1;
                                inline for (0..n) |k| totals[k][slot] += columns[k][position];
                                kept += 1;
                            }
                            lane_stats.grouped += kept;
                        }
                        return true;
                    }
                    fn compactRange(scan: *Scan, index: usize, start: usize, end: usize) bool {
                        switch (scan.join.width) {
                            inline 1, 2 => |join_width| switch (scan.fact.width) {
                                inline 1, 2 => |fact_width| switch (scan.compact_sum_count) {
                                    inline 0, 1, 2 => |n| return scan.compactTyped(index, start, end, WidthType(join_width), WidthType(fact_width), n),
                                    else => unreachable,
                                },
                                else => unreachable,
                            },
                            else => unreachable,
                        }
                    }
                    /// Adds one lane's compact arrays into the records (main copy).
                    fn compactFlush(scan: *const Scan, index: usize, records_from: usize, record_cells: usize, buckets: usize) void {
                        const base = scan.compactBase(index);
                        const groups = scan.groups;
                        const rows: [*]const i64 = @ptrCast(@alignCast(base));
                        const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                        for (0..groups) |slot| {
                            const count = rows[slot];
                            if (count == 0) continue;
                            const ordinal = slot / buckets;
                            const value = slot % buckets;
                            const state = cell_bytes + (records_from + ordinal * record_cells + scan.label_cells) * @sizeOf(V.Cell) + value * scan.stride;
                            factorRows(state).* += count;
                            for (scan.compact_sums[0..scan.compact_sum_count], 0..) |channel, k| {
                                const lane_totals: [*]const Total = @ptrCast(@alignCast(base + compactTotalsAt(groups) + k * groups * @sizeOf(Total)));
                                const total: *align(@alignOf(Aggregate)) Total = @ptrCast(@alignCast(state + factorHeader(Aggregate) + channel * @sizeOf(Aggregate) + @offsetOf(Aggregate, "total")));
                                total.* += lane_totals[slot];
                            }
                        }
                    }
                    /// Every slot live and every input present: resolve group
                    /// states for a block first, then fold one column at a time.
                    /// Every channel either counts rows or sums one column: one pass
                    /// per block resolves each row's state and adds into it.
                    fn fusedRange(scan: *Scan, index: usize, start: usize, end: usize, comptime n: usize, sums: [n]usize) bool {
                        const block_rows = 1024;
                        const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                        const shift = scan.delta(index) + scan.label_cells;
                        var joins: [block_rows]u32 = undefined;
                        var facts: [block_rows]u32 = undefined;
                        var values: [n][block_rows]i64 = undefined;
                        var at: [n]usize = undefined;
                        inline for (0..n) |k| at[k] = factorHeader(Aggregate) + sums[k] * @sizeOf(Aggregate) + @offsetOf(Aggregate, "total");
                        var lane_stats = scan.stats[index];
                        defer scan.stats[index] = lane_stats;
                        var block = start;
                        while (block < end) : (block += block_rows) {
                            const count: usize = @min(block_rows, end - block);
                            lane_stats.rows += count;
                            scan.join.indexes(block, @bitCast(scan.join_low), joins[0..count]);
                            scan.fact.indexes(block, @bitCast(scan.fact_low), facts[0..count]);
                            lane_stats.bytes += count * (@as(usize, scan.join.width) + scan.fact.width);
                            var columns: [n][]const i64 = undefined;
                            inline for (0..n) |k| {
                                columns[k] = scan.columns[sums[k]].block(block, values[k][0..count]);
                                lane_stats.bytes += count * scan.columns[sums[k]].width;
                            }
                            var kept: usize = 0;
                            for (joins[0..count], facts[0..count], 0..) |join_index, fact_offset, position| {
                                const record = scan.mapping[join_index];
                                if (record == absent) continue;
                                const value: usize = if (format_dates) blk: {
                                    const resolved = scan.days[fact_offset];
                                    if (resolved == absent) return false;
                                    break :blk resolved;
                                } else fact_offset;
                                const state = cell_bytes + (@as(usize, record) + shift) * @sizeOf(V.Cell) + value * scan.stride;
                                factorRows(state).* += 1;
                                inline for (0..n) |k| {
                                    const total: *align(@alignOf(Aggregate)) @FieldType(Aggregate, "total") = @ptrCast(@alignCast(state + at[k]));
                                    total.* += columns[k][position];
                                }
                                kept += 1;
                            }
                            lane_stats.grouped += kept;
                        }
                        return true;
                    }
                    /// fusedRange with the join and fact columns read in place at
                    /// their stored widths (no decoded index blocks).
                    fn fusedTyped(scan: *Scan, index: usize, start: usize, end: usize, comptime J: type, comptime F: type,
                        comptime n: usize, sums: [n]usize) bool {
                        const block_rows = 1024;
                        const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                        const shift = scan.delta(index) + scan.label_cells;
                        const joins: [*]const J = @ptrCast(@alignCast(scan.join.bytes));
                        const join_shift: u32 = @truncate(@as(u64, @bitCast(scan.join.base)) -% scan.join_low);
                        const facts: [*]const F = @ptrCast(@alignCast(scan.fact.bytes));
                        const fact_shift: u32 = @truncate(@as(u64, @bitCast(scan.fact.base)) -% scan.fact_low);
                        const mapping = scan.mapping;
                        const days = scan.days;
                        const stride = scan.stride;
                        var values: [n][block_rows]i64 = undefined;
                        var at: [n]usize = undefined;
                        inline for (0..n) |k| at[k] = factorHeader(Aggregate) + sums[k] * @sizeOf(Aggregate) + @offsetOf(Aggregate, "total");
                        var lane_stats = scan.stats[index];
                        defer scan.stats[index] = lane_stats;
                        var block = start;
                        while (block < end) : (block += block_rows) {
                            const count: usize = @min(block_rows, end - block);
                            lane_stats.rows += count;
                            lane_stats.bytes += count * (@sizeOf(J) + @sizeOf(F));
                            var columns: [n][]const i64 = undefined;
                            inline for (0..n) |k| {
                                columns[k] = scan.columns[sums[k]].block(block, values[k][0..count]);
                                lane_stats.bytes += count * scan.columns[sums[k]].width;
                            }
                            var kept: usize = 0;
                            for (joins[block..][0..count], facts[block..][0..count], 0..) |join_stored, fact_stored, position| {
                                const record = mapping[@as(u32, join_stored) +% join_shift];
                                if (record == absent) continue;
                                const fact_offset: u32 = @as(u32, fact_stored) +% fact_shift;
                                const value: usize = if (format_dates) blk: {
                                    const resolved = days[fact_offset];
                                    if (resolved == absent) return false;
                                    break :blk resolved;
                                } else fact_offset;
                                const state = cell_bytes + (@as(usize, record) + shift) * @sizeOf(V.Cell) + value * stride;
                                factorRows(state).* += 1;
                                inline for (0..n) |k| {
                                    const total: *align(@alignOf(Aggregate)) @FieldType(Aggregate, "total") = @ptrCast(@alignCast(state + at[k]));
                                    total.* += columns[k][position];
                                }
                                kept += 1;
                            }
                            lane_stats.grouped += kept;
                        }
                        return true;
                    }
                    fn denseRange(scan: *Scan, index: usize, start: usize, end: usize) bool {
                        var sums: [2]usize = undefined;
                        var sum_count: usize = 0;
                        for (scan.channels, 0..) |item, channel| {
                            if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                            if (sum_count == 2) {
                                sum_count = 3;
                                break;
                            }
                            sums[sum_count] = channel;
                            sum_count += 1;
                        }
                        // Join and fact keys of 1 or 2 bytes: read in place.
                        if (sum_count <= 2) switch (scan.join.width) {
                            inline 1, 2 => |join_width| switch (scan.fact.width) {
                                inline 1, 2 => |fact_width| switch (sum_count) {
                                    0 => return scan.fusedTyped(index, start, end, WidthType(join_width), WidthType(fact_width), 0, .{}),
                                    1 => return scan.fusedTyped(index, start, end, WidthType(join_width), WidthType(fact_width), 1, .{sums[0]}),
                                    else => return scan.fusedTyped(index, start, end, WidthType(join_width), WidthType(fact_width), 2, .{ sums[0], sums[1] }),
                                },
                                else => {},
                            },
                            else => {},
                        };
                        switch (sum_count) {
                            0 => return scan.fusedRange(index, start, end, 0, .{}),
                            1 => return scan.fusedRange(index, start, end, 1, .{sums[0]}),
                            2 => return scan.fusedRange(index, start, end, 2, .{ sums[0], sums[1] }),
                            else => {},
                        }
                        const block_rows = 1024;
                        const cell_bytes: [*]u8 = @ptrCast(scan.cells);
                        const shift = scan.delta(index) + scan.label_cells;
                        var states: [block_rows][*]u8 = undefined;
                        var offsets: [block_rows]u16 = undefined;
                        var joins: [block_rows]u32 = undefined;
                        var facts: [block_rows]u32 = undefined;
                        var values: [block_rows]i64 = undefined;
                        var lane_stats = scan.stats[index];
                        defer scan.stats[index] = lane_stats;
                        var block = start;
                        while (block < end) : (block += block_rows) {
                            const count = @min(block_rows, end - block);
                            lane_stats.rows += count;
                            var kept: usize = 0;
                            scan.join.indexes(block, @bitCast(scan.join_low), joins[0..count]);
                            scan.fact.indexes(block, @bitCast(scan.fact_low), facts[0..count]);
                            lane_stats.bytes += @as(usize, count) * (@as(usize, scan.join.width) + scan.fact.width);
                            for (joins[0..count], facts[0..count], 0..) |join_index, fact_offset, offset| {
                                const record = scan.mapping[join_index];
                                if (record == absent) continue;
                                const fact_index: usize = fact_offset;
                                const value: usize = if (format_dates) blk: {
                                    const resolved = scan.days[fact_index];
                                    if (resolved == absent) return false;
                                    break :blk resolved;
                                } else fact_index;
                                states[kept] = cell_bytes + (@as(usize, record) + shift) * @sizeOf(V.Cell) + value * scan.stride;
                                offsets[kept] = @intCast(offset);
                                kept += 1;
                            }
                            lane_stats.grouped += kept;
                            for (states[0..kept]) |state| factorRows(state).* += 1;
                            for (scan.channels, 0..) |item, channel| {
                                if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                                const column = scan.columns[channel].block(block, values[0..count]);
                                lane_stats.bytes += @as(usize, count) * scan.columns[channel].width;
                                const at = factorHeader(Aggregate) + channel * @sizeOf(Aggregate) + @offsetOf(Aggregate, "total");
                                if (kept == count) {
                                    // Every key mapped: row i is state i.
                                    for (states[0..count], column) |state, value| {
                                        const total: *align(@alignOf(Aggregate)) @FieldType(Aggregate, "total") = @ptrCast(@alignCast(state + at));
                                        total.* += value;
                                    }
                                    continue;
                                }
                                for (states[0..kept], offsets[0..kept]) |state, offset| {
                                    const total: *align(@alignOf(Aggregate)) @FieldType(Aggregate, "total") = @ptrCast(@alignCast(state + at));
                                    total.* += column[offset];
                                }
                            }
                        }
                        return true;
                    }
                    fn range(scan: *Scan, index: usize, _: usize, start: usize, end: usize) bool {
                        if (scan.compact_cells != 0) return scan.compactRange(index, start, end);
                        if (all_nonnull and scan.dense) return scan.denseRange(index, start, end);
                        const table = scan.table;
                        const shift = scan.delta(index) + scan.label_cells;
                        var lane_stats = scan.stats[index];
                        defer scan.stats[index] = lane_stats;
                        var block = start;
                        while (block < end) : (block += 64) {
                            const count = @min(@as(usize, 64), end - block);
                            var selected = liveMask(table, block, count, scan.dense);
                            lane_stats.rows += @popCount(selected);
                            while (selected != 0) {
                                const slot = block + @ctz(selected);
                                selected &= selected - 1;
                                const flags = if (all_nonnull) 0 else table.scan_nonnull[slot];
                                if (!all_nonnull and !scan.join_nonnull and flags & scan.join_bit == 0) continue;
                                const record = scan.mapping[@intCast(@as(u64, @bitCast(scan.join.get(slot))) -% scan.join_low)];
                                if (record == absent) continue;
                                const has_key = all_nonnull or scan.fact_nonnull or flags & scan.fact_bit != 0;
                                const fact_index: usize = if (has_key) @intCast(@as(u64, @bitCast(scan.fact.get(slot))) -% scan.fact_low) else scan.fact_span - 1;
                                const value: usize = if (format_dates) blk: {
                                    const resolved = scan.days[fact_index];
                                    if (resolved == absent) return false;
                                    break :blk resolved;
                                } else fact_index;
                                const partial: [*]u8 = @ptrCast(&scan.cells[@as(usize, record) + shift]);
                                const state = partial + value * scan.stride;
                                factorRows(state).* += 1;
                                lane_stats.grouped += 1;
                                for (scan.channels, factorStatesFor(Aggregate, state, scan.channels.len), 0..) |item, *channel, channel_index| {
                                    if (!all_nonnull and flags & scan.bits[channel_index] != scan.bits[channel_index]) continue;
                                    // Every channel counts exactly the group's rows when its inputs are present.
                                    if (!all_nonnull) channel.count += 1;
                                    if (item.kind == .sum_integer or item.kind == .sum_wide) channel.total += scan.columns[channel_index].get(slot);
                                }
                            }
                        }
                        return true;
                    }
                };
            }

            fn dimensionMemoValue(column: ast.Node, scalar: i64) V.Cell {
                return if (column.ty == .date) .{ .date = @intCast(scalar) } else .{ .integer = scalar };
            }

            /// Resolve the admitted domain before the fact scan, so lanes
            /// read labels without evaluating SQL. A failed pre-evaluation
            /// leaves the value for the lazy path to resolve in scan order.
            fn resolveDateKeys(self: *Query, keys: *DateKeys, input: *const DimensionTransitions, scan: DimensionScan) bool {
                var date_values: [config.columns]V.Cell = undefined;
                var date_context = self.context(null);
                for (0..scan.fact_span) |index| {
                    if (self.work.refs[keys.days + index] != absent) continue;
                    const null_bucket = index == scan.fact_span - 1;
                    if (null_bucket and scan.fact_nonnull) continue;
                    const value: V.Cell = if (null_bucket) .null_value else dimensionMemoValue(input.fact_key, @intCast(@as(i128, scan.fact_low) + index));
                    _ = self.dateGroupIndex(keys, index, value, input.fact_key_id, &input.fact_key, &date_context, &date_values) catch return false;
                }
                return true;
            }

            /// Admits the compact dimension fold: dense facts, join and fact keys
            /// of 1 or 2 bytes, at most two SUM channels, contiguous records and
            /// at most 2^20 groups whose per-lane arrays fit half of the
            /// remaining cell scratch. Returns the helper lanes, or null.
            fn compactDimension(self: *Query, comptime Lanes: type, lanes_scan: *Lanes, scan: DimensionScan) Error!?usize {
                if (!lanes_scan.dense or scan.record_cells == 0 or scan.key_span == 0 or scan.buckets == 0) return null;
                if (lanes_scan.join.width > 2 or lanes_scan.fact.width > 2) return null;
                var sum_count: usize = 0;
                for (lanes_scan.channels, 0..) |item, channel| {
                    if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                    if (sum_count == 2) return null;
                    lanes_scan.compact_sums[sum_count] = channel;
                    sum_count += 1;
                }
                const region = scan.records_to - scan.records_from;
                if (region == 0 or region % scan.record_cells != 0) return null;
                const records = region / scan.record_cells;
                const groups_wide = @as(u128, records) * scan.buckets;
                if (groups_wide > 1 << 20) return null;
                const groups: usize = @intCast(groups_wide);
                const lane_cells = (Lanes.compactBytes(groups) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                if (self.work.ref_high - self.work.ref_low < scan.key_span) return null;
                if (self.work.cell_high - self.work.cell_low < 2 * lane_cells) return null;
                const group_at = try self.refs(scan.key_span);
                const group_of = self.work.refs[group_at..][0..scan.key_span];
                for (self.work.refs[scan.mapping..][0..scan.key_span], group_of) |record, *first| {
                    if (record == absent) {
                        first.* = absent;
                        continue;
                    }
                    if (record < scan.records_from or (record - scan.records_from) % scan.record_cells != 0) return null;
                    first.* = @intCast((record - scan.records_from) / scan.record_cells * scan.buckets);
                }
                const helpers = self.laneHelpersFor(lanes_scan.table.scan_high, lane_cells * @sizeOf(V.Cell));
                lanes_scan.compact_from = try self.cells(lane_cells * (1 + helpers));
                lanes_scan.compact_cells = lane_cells;
                lanes_scan.groups = groups;
                lanes_scan.compact_sum_count = sum_count;
                lanes_scan.group_of = group_of.ptr;
                lanes_scan.begin(0);
                return helpers;
            }

            noinline fn scanDimensionGroups(self: *Query, comptime format_dates: bool, comptime Aggregate: type,
                comptime all_nonnull: bool, table: *const S.Table, input: *const DimensionTransitions, scan: DimensionScan,
                formatted_keys: *DateKeys) Error!void {
                if (all_nonnull and Aggregate == NarrowFactorAggregate) {
                    if (try self.foldDimensionSummary(format_dates, table, input, scan, formatted_keys)) return;
                }
                // A domain much larger than the fact table keeps lazy formatting.
                if (format_dates and (scan.fact_span * 4 > table.scan_high or !self.resolveDateKeys(formatted_keys, input, scan)))
                    return self.scanDimensionGroupsLazy(format_dates, Aggregate, all_nonnull, table, input, scan, formatted_keys);
                const Lanes = DimensionLanes(format_dates, Aggregate, all_nonnull);
                const join_column = input.join_column;
                const fact_column = input.fact_key.column;
                var lanes_scan: Lanes = .{ .table = table, .channels = input.channels,
                    .join = S.scanColumn(table, join_column), .join_bit = @as(u64, 1) << @intCast(join_column),
                    .join_nonnull = scan.join_nonnull, .fact = S.scanColumn(table, fact_column),
                    .fact_bit = @as(u64, 1) << @intCast(fact_column), .fact_nonnull = scan.fact_nonnull,
                    .dense = table.summary.rows == @as(i64, @intCast(table.scan_high)), .join_low = @bitCast(scan.join_low),
                    .fact_low = @bitCast(scan.fact_low), .fact_span = scan.fact_span, .stride = scan.stride,
                    .mapping = self.work.refs[scan.mapping..].ptr, .days = if (format_dates) self.work.refs[formatted_keys.days..].ptr else self.refBase(),
                    .cells = self.cellBase(), .label_cells = scan.label_cells, .region_from = scan.records_from, .region_cells = scan.records_to - scan.records_from };
                for (input.channels, 0..) |item, index| {
                    lanes_scan.columns[index] = S.scanColumn(table, item.column);
                    lanes_scan.bits[index] = if (scan.channel_nonnull[index]) 0 else @as(u64, 1) << @intCast(item.column);
                }
                var helpers: usize = 0;
                const compact = if (all_nonnull) try self.compactDimension(Lanes, &lanes_scan, scan) else null;
                if (compact) |lane_helpers| {
                    helpers = lane_helpers;
                } else {
                    helpers = self.laneHelpersFor(table.scan_high, lanes_scan.region_cells * @sizeOf(V.Cell));
                    if (helpers != 0) lanes_scan.shadow_from = try self.cells(lanes_scan.region_cells * helpers);
                }
                const lanes = try self.runLanes(Lanes, &lanes_scan, table.scan_high, helpers);
                for (0..lanes) |index| {
                    self.work.stream_stats.rows += lanes_scan.stats[index].rows;
                    self.work.stream_stats.dimension_group_rows += lanes_scan.stats[index].grouped;
                    self.work.stream_stats.scan_bytes += lanes_scan.stats[index].bytes;
                }
                if (compact != null) {
                    self.work.stream_stats.compact_folds += 1;
                    for (0..lanes) |index| lanes_scan.compactFlush(index, scan.records_from, scan.record_cells, scan.buckets);
                } else if (lanes > 1) {
                    // Records are contiguous [records_from, records_to): a label
                    // Cell followed by its bucket states, record_cells apart.
                    var record = scan.records_from;
                    while (record + scan.record_cells <= scan.records_to) : (record += scan.record_cells) {
                        const into: [*]u8 = @ptrCast(&self.work.cells[record + scan.label_cells]);
                        for (1..lanes) |index| {
                            const from: [*]u8 = @ptrCast(&self.work.cells[record + lanes_scan.delta(index) + scan.label_cells]);
                            for (0..scan.buckets) |bucket| {
                                const add = from + bucket * scan.stride;
                                const rows = factorRows(add).*;
                                if (rows == 0) continue;
                                const state = into + bucket * scan.stride;
                                factorRows(state).* += rows;
                                for (factorStatesFor(Aggregate, state, input.channels.len), factorStatesFor(Aggregate, add, input.channels.len)) |*channel, delta| {
                                    channel.count += delta.count;
                                    channel.total += delta.total;
                                }
                            }
                        }
                    }
                }
            }

            /// The dimension group's states from a summary of the join key's
            /// dimension classes by the fact key's values. False leaves the
            /// states untouched for the scan.
            fn foldDimensionSummary(self: *Query, comptime format_dates: bool, table: *const S.Table, input: *const DimensionTransitions,
                scan: DimensionScan, formatted_keys: *DateKeys) Error!bool {
                const F = FactSummaries;
                if (comptime !F.enabled) return false;
                const dimension = scan.dimension orelse return false;
                const fact_column = input.fact_key.column;
                if (table.scan_high < F.minimum_rows or scan.fact_span < 2 or fact_column == input.join_column or !self.currentProjection(table) or
                    !keyColumn(table, fact_column) or table.summary.rows != @as(i64, @intCast(table.scan_high))) return false;
                var channels: [config.columns]IndependentAggregate = undefined;
                var channel_count: usize = 0;
                for (input.channels) |item| {
                    if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                    channels[channel_count] = .{ .kind = .sum, .column = item.column };
                    channel_count += 1;
                }
                const mapping = self.work.refs[scan.mapping..][0..scan.key_span];
                const first = (try self.chooseFactDictionary(table, input.join_column, scan.join_low, mapping, dimension)) orelse return false;
                defer F.unpin(&F.dictionary_state[first]);
                const second = (try self.factDictionary(table, fact_column, scan.fact_low, scan.fact_span - 1, null, false, F.full_mask)) orelse return false;
                defer F.unpin(&F.dictionary_state[second]);
                const held = (try self.factSummary(table, .{ first, second }, null, channels[0..channel_count], false)) orelse return false;
                defer F.unpin(&F.summary_state[held]);
                const entry = &F.summaries[held];
                const outer = &F.dictionaries[first];
                const width = F.dictionaries[second].count;
                const counts = entry.plane(0);
                var date_values: [config.columns]V.Cell = undefined;
                var date_context = self.context(null);
                var grouped: usize = 0;
                for (outer.representatives()[0..outer.count], 0..) |key, ordinal| {
                    try self.session.checkpoint();
                    const record = mapping[@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(scan.join_low)))];
                    if (record == absent) continue;
                    const partial: [*]u8 = @ptrCast(&self.work.cells[record + scan.label_cells]);
                    const base = ordinal * width;
                    for (0..width) |fact_index| {
                        const cell = base + fact_index;
                        const rows = counts[cell];
                        if (rows == 0) continue;
                        const value = if (format_dates) blk: {
                            const cached = self.work.refs[formatted_keys.days + fact_index];
                            if (cached != absent) break :blk @as(usize, cached);
                            break :blk try self.dateGroupIndex(formatted_keys, fact_index,
                                dimensionMemoValue(input.fact_key, @intCast(@as(i128, scan.fact_low) + fact_index)),
                                input.fact_key_id, &input.fact_key, &date_context, &date_values);
                        } else fact_index;
                        const state = partial + value * scan.stride;
                        factorRows(state).* += rows;
                        grouped += @intCast(rows);
                        for (input.channels, factorStatesFor(NarrowFactorAggregate, state, input.channels.len)) |item, *channel| {
                            if (item.kind == .sum_integer or item.kind == .sum_wide) channel.total += entry.plane(entry.sum[item.column])[cell];
                        }
                    }
                }
                self.work.stream_stats.dimension_group_rows += grouped;
                self.work.stream_stats.fact_summary_plans += 1;
                self.work.stream_stats.fact_summary_cells += entry.cells;
                return true;
            }

            noinline fn scanDimensionGroupsLazy(self: *Query, comptime format_dates: bool, comptime Aggregate: type,
                comptime all_nonnull: bool, table: *const S.Table, input: *const DimensionTransitions, scan: DimensionScan,
                formatted_keys: *DateKeys) Error!void {
                const join_column = input.join_column;
                const fact_key = &input.fact_key;
                const dense = table.summary.rows == @as(i64, @intCast(table.scan_high));
                var date_values: [config.columns]V.Cell = undefined;
                var date_context = self.context(null);
                var start: usize = 0;
                while (start < table.scan_high) : (start += 64) {
                    const count = @min(@as(usize, 64), table.scan_high - start);
                    try self.session.checkpoints(count);
                    var selected = liveMask(table, start, count, dense);
                    self.work.stream_stats.rows += @popCount(selected);
                    while (selected != 0) {
                        const bit = @ctz(selected);
                        selected &= selected - 1;
                        const slot = start + bit;
                        const flags = if (all_nonnull) 0 else table.scan_nonnull[slot];
                        if (!all_nonnull and !scan.join_nonnull and flags & (@as(u64, 1) << @intCast(join_column)) == 0) continue;
                        const key: usize = @intCast(@as(i128, S.scanValue(table, join_column, slot)) - scan.join_low);
                        const record = self.work.refs[scan.mapping + key];
                        if (record == absent) continue;
                        const partial: [*]u8 = @ptrCast(&self.work.cells[record + scan.label_cells]);
                        const has_key = all_nonnull or scan.fact_nonnull or flags & (@as(u64, 1) << @intCast(fact_key.column)) != 0;
                        const scalar = if (has_key) S.scanValue(table, fact_key.column, slot) else 0;
                        const fact_index: usize = if (has_key) @intCast(@as(i128, scalar) - scan.fact_low) else scan.fact_span - 1;
                        const value = if (format_dates) blk: {
                            const cached = self.work.refs[formatted_keys.days + fact_index];
                            if (cached != absent) break :blk @as(usize, cached);
                            break :blk try self.dateGroupIndex(formatted_keys, fact_index,
                                if (has_key) dimensionMemoValue(fact_key.*, scalar) else .null_value, input.fact_key_id, fact_key, &date_context, &date_values);
                        } else fact_index;
                        const state = partial + value * scan.stride;
                        factorRows(state).* += 1;
                        self.work.stream_stats.dimension_group_rows += 1;
                        for (input.channels, factorStatesFor(Aggregate, state, input.channels.len), 0..) |item, *channel, index| {
                            if (!all_nonnull and !scan.channel_nonnull[index] and flags & (@as(u64, 1) << @intCast(item.column)) == 0) continue;
                            // Every channel counts exactly the group's rows when its inputs are present.
                            if (!all_nonnull) channel.count += 1;
                            if (item.kind == .sum_integer or item.kind == .sum_wide) channel.total += S.scanValue(table, item.column, slot);
                        }
                    }
                }
            }

            /// Map unique joins to dimension group IDs once and scan compact
            /// fact columns. The mode selects key encoding and output levels.
            noinline fn dimensionGroup(self:*Query,comptime mode:DimensionGroupMode,p:*const B.Plan,outer:?*const E.Context,table:*const S.Table) Error!?List {
                const format_dates = mode == .date_format;
                const rollup = mode == .rollup;
                if(outer!=null or p.correlated or p.source_count<2 or p.key_count<2 or p.agg_count==0 or !self.factPredicateProven(p.where,table) or
                    !self.committed_only or !table.summary.valid or table.summary.rows<=0 or table.summary.csn>self.snap.csn or table.scan_high!=table.row_high) return null;
                if(comptime config.numeric_digits<39) return null;
                if (!format_dates and p.source_count != 2) return null;
                if (rollup and p.key_count != 2) return null;
                const source=p.sources[1];
                if(source.probe==none) return null;
                const join_key=self.pool.nodes[source.probe];
                if(join_key.kind!=.column or join_key.level!=0 or join_key.relation!=0 or !value_module.integral(join_key.ty)) return null;
                if (!self.dimensionChain(p, join_key.column)) return null;
                var fact_index: ?usize = null;
                var labels: [config.columns]u16 = undefined;
                var label_count: usize = 0;
                for (p.keys[0..p.key_count], 0..) |id, position| {
                    const key = &self.pool.nodes[id];
                    if (key.relation == 0) {
                        if (fact_index != null) return null;
                        fact_index = position;
                        continue;
                    }
                    if (key.kind != .column or key.level != 0 or key.relation >= p.source_count or
                        !S.summaryKeyType(self.tables[p.sources[key.relation].table.?].columns[key.column].data_type)) return null;
                    labels[label_count] = id;
                    label_count += 1;
                }
                const fact_position = fact_index orelse return null;
                if (rollup and fact_position != 1) return null;
                const fact_key_id = p.keys[fact_position];
                const fact_key = if (format_dates) (self.dateKeyMemoColumn(fact_key_id) orelse self.caseKeyMemoColumn(fact_key_id) orelse return null).* else self.pool.nodes[fact_key_id];
                if (fact_key.kind != .column or fact_key.level != 0 or fact_key.relation != 0 or
                    (!format_dates and !value_module.integral(fact_key.ty))) return null;
                var transitions:[config.columns]Transition=undefined;
                if(!self.prepareTransitions(p,transitions[0..p.agg_count])) return null;
                var aggregate_channels: [config.columns]u16 = undefined;
                const channel_count = shareDimensionTransitions(transitions[0..p.agg_count], aggregate_channels[0..p.agg_count]);
                const channels = transitions[0..channel_count];
                var narrow = true;
                for (channels) |item| {
                    if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                    if (sumPrefixesFitI64(table, item.column)) continue;
                    // Preserve the canonical checked bigint transition.
                    if (item.kind == .sum_integer) return null;
                    narrow = false;
                }
                const input: DimensionTransitions = .{
                    .join_column = join_key.column, .fact_key_id = fact_key_id, .fact_key = fact_key,
                    .fact_position = fact_position, .labels = labels[0..label_count], .channels = channels,
                    .aggregate_channels = aggregate_channels[0..p.agg_count],
                };
                if (narrow) return self.dimensionGroupStates(mode, NarrowFactorAggregate, p, outer, table, &input);
                return self.dimensionGroupStates(mode, FactorAggregate, p, outer, table, &input);
            }

            noinline fn dimensionGroupStates(self: *Query, comptime mode: DimensionGroupMode, comptime Aggregate: type,
                p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table, input: *const DimensionTransitions) Error!?List {
                const format_dates = mode == .date_format;
                const rollup = mode == .rollup;
                const channel_count = input.channels.len;
                const join_column = input.join_column;
                const fact_key = &input.fact_key;
                const label_cells = input.labels.len;
                const keys=table.integer_bounds[join_column];const facts=table.integer_bounds[fact_key.column];
                if(!keys.known or !facts.known) return null;
                const key_span128=@as(i128,keys.high)-keys.low+1;const fact_span128=@as(i128,facts.high)-facts.low+2;
                const available_refs=self.work.ref_high-self.work.ref_low;const available_cells=self.work.cell_high-self.work.cell_low;
                if(key_span128<=0 or key_span128>=available_refs or fact_span128<=1 or fact_span128>=available_cells) return null;
                const key_span:usize=@intCast(key_span128);const fact_span:usize=@intCast(fact_span128);
                const stride=factorHeader(Aggregate)+channel_count*@sizeOf(Aggregate);
                const buckets_per_label=fact_span+@intFromBool(rollup);
                const state_bytes_product=@mulWithOverflow(buckets_per_label,stride);if(state_bytes_product[1]!=0) return null;
                const state_bytes=state_bytes_product[0];
                const rounded=@addWithOverflow(state_bytes,@sizeOf(V.Cell)-1);if(rounded[1]!=0) return null;
                const state_cells=rounded[0]/@sizeOf(V.Cell);
                const output_width=p.key_count+2+@as(usize,p.agg_count)+p.width;
                const output_cells=@mulWithOverflow(buckets_per_label,output_width);if(output_cells[1]!=0) return null;
                const record_cells = label_cells + state_cells;
                const group_cells=@addWithOverflow(record_cells,output_cells[0]);if(group_cells[1]!=0) return null;
                const output_refs=@mulWithOverflow(buckets_per_label,@as(usize,4));if(output_refs[1]!=0) return null;
                const group_refs=@addWithOverflow(output_refs[0],@as(usize,5));if(group_refs[1]!=0) return null;
                // Reserve bounded day-to-key and key-to-value dictionaries.
                // ROLLUP reserves its grand total outside the dimension map.
                var date_slots: usize = 0;
                if (format_dates) {
                    if (fact_span > available_refs / 8) return null;
                    date_slots = 2;
                    while (date_slots < fact_span * 2) date_slots *= 2;
                }
                const fixed_refs: usize = switch (mode) { .numeric => 0, .date_format => date_slots + fact_span, .rollup => 4 };
                const fixed_cells = switch (mode) { .numeric => 0, .date_format => fact_span, .rollup => output_width };
                if (fixed_refs > available_refs - key_span or fixed_cells > available_cells) return null;
                const capacity=@min(key_span,@min((available_cells-fixed_cells)/group_cells[0],(available_refs-key_span-fixed_refs)/group_refs[0]));
                if(capacity==0) return null;
                const cell_start=self.work.cell_low;const ref_start=self.work.ref_low;
                const map = try self.dimensionMap(p, input.labels, join_column, keys, key_span, capacity, record_cells, null);
                const records_to=self.work.cell_low;
                var formatted_keys: DateKeys = undefined;
                if (format_dates) {
                    formatted_keys = .{ .days = try self.refs(fact_span), .values = try self.cells(fact_span), .buckets = try self.refs(date_slots), .slots = date_slots };
                    @memset(self.work.refs[formatted_keys.days..][0..fact_span], absent);
                    @memset(self.work.refs[formatted_keys.buckets..][0..date_slots], absent);
                }
                const join_nonnull = table.summary.columns[join_column].nonnull == table.summary.rows;
                const fact_nonnull = table.summary.columns[fact_key.column].nonnull == table.summary.rows;
                var all_nonnull = join_nonnull and fact_nonnull;
                var nonnull: [config.columns]bool = undefined;
                for (input.channels, nonnull[0..channel_count]) |item, *present| {
                    present.* = item.kind == .count_star or table.summary.columns[item.column].nonnull == table.summary.rows;
                    all_nonnull = all_nonnull and present.*;
                }
                // The same committed snapshot guards the summary and compact
                // columns. Row holes still require the ordinary live mask.
                const scan: DimensionScan = .{
                    .mapping = map.mapping, .key_span = key_span, .join_low = keys.low, .fact_low = facts.low, .fact_span = fact_span, .stride = stride,
                    .join_nonnull = join_nonnull, .fact_nonnull = fact_nonnull, .channel_nonnull = nonnull[0..channel_count],
                    .records_from = map.first_record, .records_to = records_to, .buckets = fact_span,
                    .label_cells = label_cells, .record_cells = record_cells,
                    .dimension = if (p.sources[1].table) |number| &self.tables[number] else null,
                };
                if (all_nonnull) {
                    try self.scanDimensionGroups(format_dates, Aggregate, true, table, input, scan, &formatted_keys);
                } else {
                    try self.scanDimensionGroups(format_dates, Aggregate, false, table, input, scan, &formatted_keys);
                }
                var records:List=.{};
                const bucket_count = if (format_dates) formatted_keys.count else fact_span;
                var grand:[if(rollup) config.columns else 0]Aggregate=@splat(.{});
                var grand_rows: i64 = 0;
                // Use separate bucket tags for the two synthetic levels.
                if (rollup) try self.appendDimensionGroup(p, &records, input.fact_position, .null_value, null, fact_span + 1);
                for(self.work.refs[map.dictionary..][0..map.groups]) |record| {
                    const partial:[*]u8=@ptrCast(&self.work.cells[record+label_cells]);
                    if(rollup) {
                        const subtotal=partial+fact_span*stride;
                        const subtotal_channels=factorStatesFor(Aggregate,subtotal,channel_count);
                        var leaves:usize=0;
                        for(0..fact_span) |bucket| {
                            try self.session.checkpoint();
                            const leaf=partial+bucket*stride;
                            const leaf_rows = factorRows(leaf).*;
                            if (leaf_rows == 0) continue;
                            if (all_nonnull) factorRows(subtotal).* += leaf_rows;
                            for(subtotal_channels,factorStatesFor(Aggregate,leaf,channel_count)) |*channel,delta| {
                                if (!all_nonnull) channel.count += delta.count;
                                channel.total+=delta.total;
                            }
                            leaves+=1;
                        }
                        if(leaves==0) continue;
                        if (all_nonnull) grand_rows += factorRows(subtotal).*;
                        for(grand[0..channel_count],subtotal_channels) |*channel,delta| {
                            if (!all_nonnull) channel.count += delta.count;
                            channel.total+=delta.total;
                        }
                        self.work.stream_stats.rollup_folded_leaves+=leaves;
                        // Stable key sorting retains the prefix order when
                        // rolled and data NULLs have equal displayed keys.
                        try self.appendDimensionGroup(p, &records, input.fact_position, .null_value, record, fact_span);
                    }
                    for(0..bucket_count) |index| {
                        const bucket=if (format_dates) index else if(index==0) fact_span-1 else index-1;
                        if(factorRows(partial+bucket*stride).*==0) continue;
                        const fact_value: V.Cell = if (format_dates) self.work.cells[formatted_keys.values+bucket] else
                            if (bucket == fact_span - 1) .null_value else .{ .integer = @intCast(@as(i128, facts.low) + bucket) };
                        try self.appendDimensionGroup(p, &records, input.fact_position, fact_value, record, bucket);
                    }
                }
                if(records.count>1) {
                    const scratch=try self.refs(records.count);const sorter:GroupSorter=.{.query=self,.width=p.key_count};
                    _=try sort_module.mergeSort(self.handles(records),self.work.refs[scratch..][0..records.count],&sorter);
                }
                var out:List=.{};
                for(self.handles(records)) |at| {
                    const record:u32=@intCast(self.work.cells[at+p.key_count+p.agg_count].integer);const bucket:usize=@intCast(self.work.cells[at+p.key_count+p.agg_count+1].integer);
                    const mask:u64=if(!rollup or bucket<fact_span) 0 else if(bucket==fact_span) 1 else 3;
                    const state: ?[*]u8 = if (rollup and mask == 3) null else
                        @as([*]u8, @ptrCast(&self.work.cells[record + label_cells])) + bucket * stride;
                    const channels = if (state) |bytes| factorStatesFor(Aggregate, bytes, channel_count) else grand[0..channel_count];
                    const group_rows = if (state) |bytes| factorRows(bytes).* else grand_rows;
                    var values:[config.columns]Accumulator=undefined;
                    for (input.aggregate_channels, values[0..p.agg_count]) |channel_index, *value| {
                        const channel = channels[channel_index];
                        const item = input.channels[channel_index];
                        value.* = .{ .count = if (all_nonnull) group_rows else channel.count, .wide = channel.total,
                            .integer = if (item.kind == .sum_integer) @intCast(channel.total) else 0 };
                    }
                    try self.projectGroupMask(p,at,values[0..p.agg_count],outer,&out,mask);
                }
                const result=try self.finish(p,out);
                self.work.stream_stats.dimension_group_plans+=1;self.work.stream_stats.dimension_group_ids+=map.groups;
                self.work.stream_stats.dimension_group_channels += channel_count;
                self.work.stream_stats.narrow_dimension_group_plans += @intFromBool(Aggregate == NarrowFactorAggregate);
                self.work.stream_stats.nonnull_dimension_group_plans += @intFromBool(all_nonnull);
                if (format_dates and fact_key.ty == .date) self.work.stream_stats.dimension_date_group_plans += 1;
                if(rollup) self.work.stream_stats.dimension_rollup_plans+=1;
                self.work.stream_stats.groups+=records.count;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,self.work.cell_low-cell_start);
                self.work.stream_stats.scratch_refs=@max(self.work.stream_stats.scratch_refs,self.work.ref_low-ref_start);
                return result;
            }

            const IndependentAggregate = struct {
                kind: Kind,
                column: u16 = 0,
                subtract: u16 = none,

                const Kind = enum { count, sum, min, max };

                fn identity(kind: Kind) i64 {
                    return switch (kind) {
                        .min => math.maxInt(i64),
                        .max => math.minInt(i64),
                        else => 0,
                    };
                }

                inline fn merge(kind: Kind, left: i64, right: i64) i64 {
                    return switch (kind) {
                        .count, .sum => left + right,
                        .min => @min(left, right),
                        .max => @max(left, right),
                    };
                }
            };

            const SparseDimension = struct {
                root: usize,
                first: u64,
                last: u64,

                /// A tight hull of the surviving dictionary offsets. Gaps
                /// inside the hull still go through the exact dimension map.
                fn choose(keys: [2]S.ScanColumn, lows: [2]i64, maps: [2][]const u32) ?SparseDimension {
                    if (comptime builtin.target.cpu.arch.endian() != .little) return null;
                    var best: ?SparseDimension = null;
                    for (keys, lows, maps, 0..) |column, low, mapping, root| {
                        if (column.width == 8) continue;
                        var first: usize = 0;
                        while (first < mapping.len and mapping[first] == absent) : (first += 1) {}
                        if (first == mapping.len) continue;
                        var last = mapping.len - 1;
                        while (mapping[last] == absent) : (last -= 1) {}
                        if (last - first >= mapping.len / 8) continue;
                        const start = @as(i128, low) + first - column.base;
                        const end = @as(i128, low) + last - column.base;
                        const max_offset: u64 = switch (column.width) {
                            1 => math.maxInt(u8),
                            2 => math.maxInt(u16),
                            4 => math.maxInt(u32),
                            else => unreachable,
                        };
                        if (start < 0 or end > max_offset) continue;
                        const gate: SparseDimension = .{ .root = root, .first = @intCast(start), .last = @intCast(end) };
                        if (best == null or gate.last - gate.first < best.?.last - best.?.first) best = gate;
                    }
                    return best;
                }
            };

            const SparseMeasure = struct {
                kind: IndependentAggregate.Kind,
                offset: usize,
                value: usize,
                subtract: ?usize,
            };

            /// Exact summaries of a committed fact projection, built by the
            /// first reader that needs one and retained until the table's
            /// commit sequence moves. A dictionary assigns each fact key a
            /// dense ordinal: its dimension row, or the class of dimension
            /// rows that agree on every low-cardinality column. A summary
            /// holds one cell of row count, sums and extremes per ordinal
            /// pair. A query folds the cells through its own dimension maps
            /// after checking that each map is constant on every ordinal.
            /// Every access is a try-lock: a busy or missing entry leaves
            /// the ordinary scan in charge.
            const FactSummaries = struct {
                const enabled = config.fact_summaries != 0 and config.summary_groups != 0 and config.columns <= 64 and S.compact_enabled;
                const dictionary_count = if (enabled) config.fact_summaries else 0;
                const dictionary_bytes = if (enabled) config.fact_dictionary_bytes else 0;
                const summary_count = if (enabled) config.fact_summaries else 0;
                const summary_bytes = if (enabled) config.fact_summary_bytes else 0;
                const max_span = 1 << 20;
                const max_classes = 4096;
                const class_slots = max_classes * 2;
                const max_class_columns = 10;
                const class_radix = 65;
                const minimum_rows = config.fact_summary_rows;
                const writer: u32 = 1 << 31;
                /// Every class column of the dimension, or no classes at all.
                const full_mask: u16 = 0xffff;
                /// Class dictionaries this small are used whole.
                const keep_classes = 16;
                const no_dictionary: usize = math.maxInt(usize);

                /// The class code restricted to the columns in `mask`.
                fn maskedClass(digits: *const [max_class_columns]u8, count: usize, mask: u16) u64 {
                    var key: u64 = 0;
                    for (digits[0..count], 0..) |digit, column| {
                        if (mask >> @intCast(column) & 1 != 0) key = key * class_radix + digit;
                    }
                    return key;
                }

                const Dictionary = struct {
                    fact: usize,
                    column: u16,
                    low: i64,
                    span: usize,
                    dimension: usize,
                    dimension_csn: u64,
                    classes: bool,
                    /// The class columns that tell ordinals apart.
                    mask: u16,
                    class_count: usize,
                    class_columns: [max_class_columns]u16,
                    /// Each class ordinal's group number + 1 per class column.
                    digits: [max_classes][max_class_columns]u8,
                    generation: u64,
                    count: usize,
                    bytes: [dictionary_bytes]u8 align(64),

                    fn ordinals(self: *Dictionary) []u32 {
                        const words: [*]u32 = @ptrCast(@alignCast(&self.bytes));
                        return words[0..self.span];
                    }
                    fn representatives(self: *Dictionary) [*]i64 {
                        const start = (self.span * @sizeOf(u32) + 63) & ~@as(usize, 63);
                        return @ptrCast(@alignCast(self.bytes[start..].ptr));
                    }
                    fn capacity(self: *const Dictionary) usize {
                        const start = (self.span * @sizeOf(u32) + 63) & ~@as(usize, 63);
                        const scratch = class_slots * (@sizeOf(u64) + @sizeOf(u32));
                        if (start + scratch >= dictionary_bytes) return 0;
                        return (dictionary_bytes - start - scratch) / @sizeOf(i64);
                    }
                    fn classIds(self: *Dictionary) []u64 {
                        const start = dictionary_bytes - class_slots * (@sizeOf(u64) + @sizeOf(u32));
                        const words: [*]u64 = @ptrCast(@alignCast(self.bytes[start..].ptr));
                        return words[0..class_slots];
                    }
                    fn classOrdinals(self: *Dictionary) []u32 {
                        const start = dictionary_bytes - class_slots * @sizeOf(u32);
                        const words: [*]u32 = @ptrCast(@alignCast(self.bytes[start..].ptr));
                        return words[0..class_slots];
                    }
                };

                const Summary = struct {
                    fact: usize,
                    csn: u64,
                    rows: i64,
                    dictionaries: [2]usize,
                    generations: [2]u64,
                    counts: [2]usize,
                    /// An optional third key: cells nest it innermost.
                    third: usize,
                    third_generation: u64,
                    depth: usize,
                    cells: usize,
                    planes: usize,
                    /// Counts and sums accumulate along the second ordinal.
                    prefix: bool,
                    /// Instead of planes: one row of bits per first ordinal,
                    /// a bit per value of `presence_column` from `presence_base`.
                    presence: bool,
                    presence_column: u16,
                    presence_base: i64,
                    presence_span: usize,
                    /// Plane number of each column's sum, minimum and maximum; 0: not held.
                    sum: [config.columns]u8,
                    min: [config.columns]u8,
                    max: [config.columns]u8,
                    bytes: [summary_bytes]u8 align(64),

                    fn bits(self: *Summary, ordinal: usize) []u64 {
                        const row_words = (self.presence_span + 63) / 64;
                        const words: [*]u64 = @ptrCast(@alignCast(&self.bytes));
                        return words[ordinal * row_words ..][0..row_words];
                    }
                    fn plane(self: *Summary, number: usize) []i64 {
                        const words: [*]i64 = @ptrCast(@alignCast(&self.bytes));
                        return words[number * self.cells ..][0..self.cells];
                    }
                };

                var dictionary_state: [dictionary_count]u32 = @splat(0);
                var dictionary_ready: [dictionary_count]bool = @splat(false);
                var dictionaries: [dictionary_count]Dictionary = undefined;
                var summary_state: [summary_count]u32 = @splat(0);
                var summary_ready: [summary_count]bool = @splat(false);
                var summaries: [summary_count]Summary = undefined;
                var generation: u64 = 0;
                var clock: usize = 0;
                /// One reader builds at a time. Another reader that would
                /// build keeps its ordinary scan instead of repeating the
                /// work or waiting for it.
                var building: u32 = 0;

                fn beginBuild() bool {
                    return @cmpxchgStrong(u32, &building, 0, 1, .acq_rel, .acquire) == null;
                }
                fn endBuild() void {
                    @atomicStore(u32, &building, 0, .release);
                }

                fn pin(state: *u32) bool {
                    var seen = @atomicLoad(u32, state, .acquire);
                    while (seen & writer == 0) {
                        seen = @cmpxchgWeak(u32, state, seen, seen + 1, .acq_rel, .acquire) orelse return true;
                    }
                    return false;
                }
                fn unpin(state: *u32) void {
                    _ = @atomicRmw(u32, state, .Sub, 1, .release);
                }
                fn lock(state: *u32) bool {
                    return @cmpxchgStrong(u32, state, 0, writer, .acq_rel, .acquire) == null;
                }
                /// The builder keeps the entry as its first reader.
                fn publish(state: *u32) void {
                    @atomicStore(u32, state, 1, .release);
                }
                fn abandon(state: *u32) void {
                    @atomicStore(u32, state, 0, .release);
                }
                fn victim(states: []u32, ready: []const bool) ?usize {
                    for (states, ready, 0..) |*state, built, index| {
                        if (!built and lock(state)) return index;
                    }
                    const first = @atomicRmw(usize, &clock, .Add, 1, .monotonic);
                    for (0..states.len) |step| {
                        const index = (first + step) % states.len;
                        if (lock(&states[index])) return index;
                    }
                    return null;
                }
            };

            fn factIdentity(table: *const S.Table) usize {
                return if (comptime config.external_storage) @intFromPtr(table.rows.ptr) else @intFromPtr(&table.rows);
            }

            /// A pinned dictionary of `column`'s keys over `dimension`, or null.
            /// Without a dimension the dictionary is the key's own domain:
            /// one ordinal per value of the span, a single ordinal when
            /// `column` is `none`, or with `classes` one ordinal per value
            /// the committed fact holds, in value order. A `mask` other than
            /// `full_mask` keeps only those class columns.
            fn factDictionary(self: *Query, table: *const S.Table, column: u16, low: i64, span: usize,
                dimension: ?*const S.Table, classes: bool, mask: u16) Error!?usize {
                const F = FactSummaries;
                if (span == 0 or span > F.max_span) return null;
                if (dimension) |source| if (!source.summary.valid or source.summary.csn > self.snap.csn) return null;
                const fact = factIdentity(table);
                const origin = if (dimension) |source| factIdentity(source) else 0;
                const csn = if (dimension) |source| source.summary.csn else if (classes) table.summary.csn else 0;
                for (&F.dictionary_state, 0..) |*state, index| {
                    if (!F.pin(state)) continue;
                    const entry = &F.dictionaries[index];
                    if (F.dictionary_ready[index] and entry.fact == fact and entry.column == column and entry.low == low and
                        entry.span == span and entry.dimension == origin and entry.dimension_csn == csn and entry.classes == classes and
                        entry.mask == mask) return index;
                    F.unpin(state);
                }
                var parent: ?usize = null;
                if (mask != F.full_mask) parent = (try self.factDictionary(table, column, low, span, dimension, classes, F.full_mask)) orelse return null;
                defer if (parent) |held| F.unpin(&F.dictionary_state[held]);
                if (!F.beginBuild()) return null;
                defer F.endBuild();
                const index = F.victim(&F.dictionary_state, &F.dictionary_ready) orelse return null;
                const state = &F.dictionary_state[index];
                F.dictionary_ready[index] = false;
                const entry = &F.dictionaries[index];
                entry.fact = fact;
                entry.column = column;
                entry.low = low;
                entry.span = span;
                entry.dimension = origin;
                entry.dimension_csn = csn;
                entry.classes = classes;
                entry.mask = mask;
                entry.class_count = 0;
                entry.generation = @atomicRmw(u64, &F.generation, .Add, 1, .monotonic) + 1;
                const attempt = if (parent) |held| self.projectFactDictionary(entry, &F.dictionaries[held]) else
                    self.buildFactDictionary(entry, dimension, table);
                const built = attempt catch |err| {
                    F.abandon(state);
                    return err;
                };
                if (!built or (dimension != null and dimension.?.summary.csn != csn) or (dimension == null and classes and table.summary.csn != csn)) {
                    F.abandon(state);
                    return null;
                }
                F.dictionary_ready[index] = true;
                F.publish(state);
                return index;
            }

            /// `entry` as `parent`'s classes told apart by `entry.mask` only.
            fn projectFactDictionary(self: *Query, entry: *FactSummaries.Dictionary, parent: *FactSummaries.Dictionary) Error!bool {
                const F = FactSummaries;
                const capacity = entry.capacity();
                if (capacity == 0 or parent.class_count == 0) return false;
                entry.class_count = parent.class_count;
                entry.class_columns = parent.class_columns;
                const ids = entry.classIds();
                const class_ordinals = entry.classOrdinals();
                @memset(ids, 0);
                const representatives = entry.representatives();
                const sources = parent.representatives();
                const scratch_mark = self.mark();
                defer self.release(scratch_mark);
                const merged = self.work.refs[try self.refs(parent.count)..][0..parent.count];
                var count: usize = 0;
                for (merged, 0..) |*into, ordinal| {
                    if (ordinal % 256 == 0) try self.session.checkpoint();
                    const id = F.maskedClass(&parent.digits[ordinal], parent.class_count, entry.mask) + 1;
                    var slot: usize = @intCast((id *% 0x9e3779b97f4a7c15) >> 51);
                    while (ids[slot] != 0 and ids[slot] != id) slot = (slot + 1) & (F.class_slots - 1);
                    if (ids[slot] == 0) {
                        if (count == capacity) return false;
                        ids[slot] = id;
                        class_ordinals[slot] = @intCast(count);
                        representatives[count] = sources[ordinal];
                        entry.digits[count] = parent.digits[ordinal];
                        count += 1;
                    }
                    into.* = class_ordinals[slot];
                }
                for (entry.ordinals(), parent.ordinals(), 0..) |*ordinal, from, offset| {
                    if (offset % 4096 == 0) try self.session.checkpoint();
                    ordinal.* = if (from == absent) absent else merged[from];
                }
                entry.count = count;
                return count != 0;
            }

            /// The fewest class columns that still tell apart every pair of
            /// `parent`'s classes the query maps to different groups.
            fn factClassMask(self: *Query, parent: *FactSummaries.Dictionary, low: i64, mapping: []const u32) Error!u16 {
                const F = FactSummaries;
                const columns = parent.class_count;
                if (columns == 0 or parent.count <= F.keep_classes) return F.full_mask;
                const scratch_mark = self.mark();
                defer self.release(scratch_mark);
                const targets = self.work.refs[try self.refs(parent.count)..][0..parent.count];
                const slots = self.work.refs[try self.refs(F.class_slots)..][0..F.class_slots];
                for (targets, parent.representatives()[0..parent.count]) |*target, key| {
                    target.* = mapping[@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(low)))];
                }
                const all: u16 = @intCast((@as(u32, 1) << @intCast(columns)) - 1);
                var mask = all;
                // Columns with the most values go first: dropping one of
                // them merges the most classes.
                var widest: [F.max_class_columns]u8 = @splat(0);
                for (parent.digits[0..parent.count]) |*digits| {
                    for (widest[0..columns], digits[0..columns]) |*most, digit| most.* = @max(most.*, digit);
                }
                var order: [F.max_class_columns]u8 = undefined;
                for (order[0..columns], 0..) |*position, column| position.* = @intCast(column);
                for (1..columns) |index| {
                    const moved = order[index];
                    var at = index;
                    while (at > 0 and widest[order[at - 1]] < widest[moved]) : (at -= 1) order[at] = order[at - 1];
                    order[at] = moved;
                }
                for (order[0..columns]) |column| {
                    try self.session.checkpoint();
                    const trial = mask & ~(@as(u16, 1) << @intCast(column));
                    @memset(slots, 0);
                    const distinct = for (targets, 0..) |target, ordinal| {
                        const key = F.maskedClass(&parent.digits[ordinal], columns, trial);
                        var slot: usize = @intCast(((key + 1) *% 0x9e3779b97f4a7c15) >> 51);
                        const same = while (true) : (slot = (slot + 1) & (F.class_slots - 1)) {
                            const stored = slots[slot];
                            if (stored == 0) {
                                slots[slot] = @intCast(ordinal + 1);
                                break true;
                            }
                            if (F.maskedClass(&parent.digits[stored - 1], columns, trial) == key) break targets[stored - 1] == target;
                        };
                        if (!same) break false;
                    } else true;
                    if (distinct) mask = trial;
                }
                return if (mask == all) F.full_mask else mask;
            }

            fn buildFactDictionary(self: *Query, entry: *FactSummaries.Dictionary, source: ?*const S.Table, table: *const S.Table) Error!bool {
                const F = FactSummaries;
                const capacity = entry.capacity();
                if (capacity == 0) return false;
                const dimension = source orelse {
                    if (entry.span > capacity) return false;
                    const own = entry.representatives();
                    if (entry.classes) {
                        const marks = entry.ordinals();
                        @memset(marks, absent);
                        const keys = S.scanColumn(table, entry.column);
                        var offsets: [256]u32 = undefined;
                        var block: usize = 0;
                        while (block < table.scan_high) : (block += offsets.len) {
                            const count = @min(offsets.len, table.scan_high - block);
                            try self.session.checkpoints(count);
                            keys.indexes(block, entry.low, offsets[0..count]);
                            for (offsets[0..count]) |offset| {
                                if (offset >= marks.len) return false;
                                marks[offset] = 0;
                            }
                        }
                        var held: usize = 0;
                        for (marks, 0..) |*mark_slot, offset| {
                            if (mark_slot.* == absent) continue;
                            mark_slot.* = @intCast(held);
                            own[held] = entry.low +% @as(i64, @intCast(offset));
                            held += 1;
                        }
                        entry.count = held;
                        return held != 0;
                    }
                    for (entry.ordinals(), 0..) |*ordinal, offset| {
                        ordinal.* = @intCast(offset);
                        own[offset] = entry.low +% @as(i64, @intCast(offset));
                    }
                    entry.count = entry.span;
                    return true;
                };
                if (dimension.primary_column == null) return false;
                const pk = dimension.primary_column.?;
                var class_columns: [F.max_class_columns]u16 = undefined;
                var class_count: usize = 0;
                if (entry.classes) {
                    for (dimension.columns[0..dimension.column_count], 0..) |definition, column| {
                        if (column == pk or !S.summaryKeyType(definition.data_type)) continue;
                        const rollup = &dimension.rollups[column];
                        if (!rollup.valid or rollup.used >= F.class_radix) continue;
                        if (class_count == class_columns.len) return false;
                        class_columns[class_count] = @intCast(column);
                        class_count += 1;
                    }
                    if (class_count == 0) return false;
                    @memset(entry.classIds(), 0);
                    entry.class_count = class_count;
                    entry.class_columns = class_columns;
                }
                const ordinals = entry.ordinals();
                const representatives = entry.representatives();
                const ids = entry.classIds();
                const class_ordinals = entry.classOrdinals();
                var scratch: S.VersionRowScratch = undefined;
                var count: usize = 0;
                for (ordinals, 0..) |*ordinal, offset| {
                    if (offset % 256 == 0) try self.session.checkpoint();
                    const key: V.Cell = .{ .integer = entry.low +% @as(i64, @intCast(offset)) };
                    const version = S.lookupVersionAt(dimension, &key, self.snap) orelse {
                        ordinal.* = absent;
                        continue;
                    };
                    if (!entry.classes) {
                        if (count == capacity) return false;
                        representatives[count] = key.integer;
                        ordinal.* = @intCast(count);
                        count += 1;
                        continue;
                    }
                    const fact_row = S.versionValues(dimension, version, &scratch);
                    var id: u64 = 0;
                    var row_digits: [F.max_class_columns]u8 = @splat(0);
                    for (class_columns[0..class_count], 0..) |column, position| {
                        const slot_group = S.rollupGroupIndex(&dimension.rollups[column], &fact_row[column]) orelse return false;
                        id = id * F.class_radix + slot_group + 1;
                        row_digits[position] = @intCast(slot_group + 1);
                    }
                    var slot: usize = @intCast((id *% 0x9e3779b97f4a7c15) >> 51);
                    while (ids[slot] != 0 and ids[slot] != id) slot = (slot + 1) & (F.class_slots - 1);
                    if (ids[slot] == 0) {
                        if (count == F.max_classes or count == capacity) return false;
                        ids[slot] = id;
                        class_ordinals[slot] = @intCast(count);
                        representatives[count] = key.integer;
                        entry.digits[count] = row_digits;
                        count += 1;
                    }
                    ordinal.* = class_ordinals[slot];
                }
                entry.count = count;
                return count != 0;
            }

            /// Every key of an ordinal reaches the same query group, and a
            /// key outside the dictionary reaches none.
            fn factDictionaryFits(entry: *FactSummaries.Dictionary, mapping: []const u32) bool {
                const representatives = entry.representatives();
                const low: u64 = @bitCast(entry.low);
                for (entry.ordinals(), mapping) |ordinal, slot_group| {
                    if (ordinal == absent) {
                        if (slot_group != absent) return false;
                    } else if (slot_group != mapping[@intCast(@as(u64, @bitCast(representatives[ordinal])) -% low)]) return false;
                }
                return true;
            }

            /// The coarsest dictionary this query's map allows, pinned.
            fn chooseFactDictionary(self: *Query, table: *const S.Table, column: u16, low: i64, mapping: []const u32,
                dimension: *const S.Table) Error!?usize {
                const F = FactSummaries;
                if (try self.factDictionary(table, column, low, mapping.len, dimension, true, F.full_mask)) |index| {
                    const state = &F.dictionary_state[index];
                    const whole = &F.dictionaries[index];
                    if (factDictionaryFits(whole, mapping)) {
                        errdefer F.unpin(state);
                        const mask = try self.factClassMask(whole, low, mapping);
                        if (mask == F.full_mask) return index;
                        const narrowed = (try self.factDictionary(table, column, low, mapping.len, dimension, true, mask)) orelse return index;
                        F.unpin(state);
                        return narrowed;
                    }
                    F.unpin(state);
                }
                const index = (try self.factDictionary(table, column, low, mapping.len, dimension, false, F.full_mask)) orelse return null;
                if (factDictionaryFits(&F.dictionaries[index], mapping)) return index;
                F.unpin(&F.dictionary_state[index]);
                return null;
            }

            fn factSummaryCovers(entry: *const FactSummaries.Summary, channels: []const IndependentAggregate) bool {
                for (channels) |channel| switch (channel.kind) {
                    .count => {},
                    .sum => if (entry.sum[channel.column] == 0 or (channel.subtract != none and entry.sum[channel.subtract] == 0)) return false,
                    .min => if (entry.min[channel.column] == 0) return false,
                    .max => if (entry.max[channel.column] == 0) return false,
                };
                return true;
            }

            /// A pinned summary of `table` over two pinned dictionaries, or null.
            fn factSummary(self: *Query, table: *const S.Table, chosen: [2]usize, third: ?usize, channels: []const IndependentAggregate, prefix: bool) Error!?usize {
                const F = FactSummaries;
                const fact = factIdentity(table);
                const csn = table.summary.csn;
                const first = &F.dictionaries[chosen[0]];
                const second = &F.dictionaries[chosen[1]];
                const innermost = third orelse F.no_dictionary;
                const innermost_generation = if (third) |held| F.dictionaries[held].generation else 0;
                const depth = if (third) |held| F.dictionaries[held].count else 1;
                if (prefix and third != null) return null;
                const limit = if (prefix) table.scan_high else table.scan_high / 4;
                if (first.count == 0 or second.count == 0 or depth == 0 or first.count > limit / second.count or
                    first.count * second.count > limit / depth) return null;
                var upgrade: ?usize = null;
                for (&F.summary_state, 0..) |*state, index| {
                    if (!F.pin(state)) continue;
                    const entry = &F.summaries[index];
                    if (F.summary_ready[index] and !entry.presence and entry.fact == fact and entry.csn == csn and entry.rows == table.summary.rows and
                        entry.dictionaries[0] == chosen[0] and entry.dictionaries[1] == chosen[1] and entry.prefix == prefix and
                        entry.third == innermost and entry.third_generation == innermost_generation and
                        entry.generations[0] == first.generation and entry.generations[1] == second.generation) {
                        if (factSummaryCovers(entry, channels)) return index;
                        upgrade = index;
                    }
                    F.unpin(state);
                }
                if (!F.beginBuild()) return null;
                defer F.endBuild();
                const index = if (upgrade) |held| (if (F.lock(&F.summary_state[held])) held else return null) else
                    F.victim(&F.summary_state, &F.summary_ready) orelse return null;
                const state = &F.summary_state[index];
                const entry = &F.summaries[index];
                const extend = upgrade != null and F.summary_ready[index] and !entry.presence and entry.fact == fact and entry.csn == csn and entry.prefix == prefix and
                    entry.third == innermost and entry.third_generation == innermost_generation and
                    entry.generations[0] == first.generation and entry.generations[1] == second.generation;
                F.summary_ready[index] = false;
                entry.prefix = prefix;
                entry.presence = false;
                entry.third = innermost;
                entry.third_generation = innermost_generation;
                entry.depth = depth;
                const built = self.buildFactSummary(entry, table, chosen, channels, extend) catch |err| {
                    F.abandon(state);
                    return err;
                };
                if (!built or table.summary.csn != csn) {
                    F.abandon(state);
                    return null;
                }
                F.summary_ready[index] = true;
                F.publish(state);
                return index;
            }

            fn buildFactSummary(self: *Query, entry: *FactSummaries.Summary, table: *const S.Table, chosen: [2]usize,
                channels: []const IndependentAggregate, extend: bool) Error!bool {
                const F = FactSummaries;
                const dictionaries = [2]*F.Dictionary{ &F.dictionaries[chosen[0]], &F.dictionaries[chosen[1]] };
                const innermost: ?*F.Dictionary = if (entry.third == F.no_dictionary) null else &F.dictionaries[entry.third];
                const depth = entry.depth;
                const cell_count = dictionaries[0].count * dictionaries[1].count * depth;
                const limit = F.summary_bytes / @sizeOf(i64) / cell_count;
                if (limit < 2) return false;
                if (!extend) {
                    entry.min = @splat(0);
                    entry.max = @splat(0);
                }
                entry.sum = @splat(0);
                for (channels) |channel| switch (channel.kind) {
                    .min => entry.min[channel.column] = 1,
                    .max => entry.max[channel.column] = 1,
                    else => {},
                };
                // Requested sums come first. Every other exact integer
                // column joins while the entry has room, so a later query
                // seldom rebuilds it.
                var planes: usize = 1;
                for (channels) |channel| {
                    if (channel.kind != .sum) continue;
                    for ([_]u16{ channel.column, channel.subtract }) |column| {
                        if (column == none or entry.sum[column] != 0) continue;
                        if (planes == limit or planes == math.maxInt(u8)) return false;
                        entry.sum[column] = @intCast(planes);
                        planes += 1;
                    }
                }
                for (0..table.column_count) |column| {
                    for ([_]*[config.columns]u8{ &entry.min, &entry.max }) |held| {
                        if (held[column] == 0) continue;
                        if (planes == limit or planes == math.maxInt(u8)) return false;
                        held[column] = @intCast(planes);
                        planes += 1;
                    }
                }
                for (0..table.column_count) |column| {
                    if (entry.sum[column] != 0 or planes == limit or planes == math.maxInt(u8)) continue;
                    if (!keyColumn(table, column) or table.summary.columns[column].nonnull != table.summary.rows or
                        !sumPrefixesFitI64(table, @intCast(column))) continue;
                    entry.sum[column] = @intCast(planes);
                    planes += 1;
                }
                entry.fact = factIdentity(table);
                entry.csn = table.summary.csn;
                entry.rows = table.summary.rows;
                entry.dictionaries = chosen;
                entry.generations = .{ dictionaries[0].generation, dictionaries[1].generation };
                entry.counts = .{ dictionaries[0].count, dictionaries[1].count };
                entry.cells = cell_count;
                entry.planes = planes;
                @memset(entry.plane(0), 0);
                for (0..table.column_count) |column| {
                    if (entry.sum[column] != 0) @memset(entry.plane(entry.sum[column]), 0);
                    if (entry.min[column] != 0) @memset(entry.plane(entry.min[column]), math.maxInt(i64));
                    if (entry.max[column] != 0) @memset(entry.plane(entry.max[column]), math.minInt(i64));
                }
                const single = dictionaries[1].column == none;
                const keys = [2]S.ScanColumn{ S.scanColumn(table, dictionaries[0].column),
                    S.scanColumn(table, if (single) dictionaries[0].column else dictionaries[1].column) };
                const ordinals = [2][]const u32{ dictionaries[0].ordinals(), dictionaries[1].ordinals() };
                const width = dictionaries[1].count;
                const counts = entry.plane(0);
                const block_rows = 256;
                var left: [block_rows]u32 = undefined;
                var right: [block_rows]u32 = undefined;
                var deep: [block_rows]u32 = undefined;
                var input: [block_rows]i64 = undefined;
                var block: usize = 0;
                while (block < table.scan_high) : (block += block_rows) {
                    const count = @min(@as(usize, block_rows), table.scan_high - block);
                    try self.session.checkpoints(count);
                    const targets = left[0..count];
                    keys[0].indexes(block, dictionaries[0].low, targets);
                    if (single) @memset(right[0..count], 0) else keys[1].indexes(block, dictionaries[1].low, right[0..count]);
                    if (innermost) |inner| {
                        const inner_ordinals = inner.ordinals();
                        S.scanColumn(table, inner.column).indexes(block, inner.low, deep[0..count]);
                        for (deep[0..count]) |*code| {
                            if (code.* >= inner_ordinals.len) return false;
                            code.* = inner_ordinals[code.*];
                        }
                    } else @memset(deep[0..count], 0);
                    for (targets, right[0..count], deep[0..count]) |*target, other, code| {
                        if (target.* >= ordinals[0].len or other >= ordinals[1].len) return false;
                        const a = ordinals[0][target.*];
                        const b = ordinals[1][other];
                        if (a == absent or b == absent or code == absent) {
                            target.* = absent;
                            continue;
                        }
                        target.* = @intCast((@as(usize, a) * width + b) * depth + code);
                        counts[target.*] += 1;
                    }
                    for (0..table.column_count) |column| {
                        if (entry.sum[column] == 0 and entry.min[column] == 0 and entry.max[column] == 0) continue;
                        const values = S.scanColumn(table, column).block(block, input[0..count]);
                        if (entry.sum[column] != 0) {
                            const out = entry.plane(entry.sum[column]);
                            for (targets, values) |target, value| {
                                if (target != absent) out[target] += value;
                            }
                        }
                        if (entry.min[column] != 0) {
                            const out = entry.plane(entry.min[column]);
                            for (targets, values) |target, value| {
                                if (target != absent) out[target] = @min(out[target], value);
                            }
                        }
                        if (entry.max[column] != 0) {
                            const out = entry.plane(entry.max[column]);
                            for (targets, values) |target, value| {
                                if (target != absent) out[target] = @max(out[target], value);
                            }
                        }
                    }
                }
                if (entry.prefix) {
                    for (0..table.column_count) |column| if (entry.min[column] != 0 or entry.max[column] != 0) return false;
                    for (0..planes) |number| {
                        const out = entry.plane(number);
                        var start: usize = 0;
                        while (start < out.len) : (start += width) {
                            try self.session.checkpoint();
                            var running: i64 = 0;
                            for (out[start..][0..width]) |*cell| {
                                running += cell.*;
                                cell.* = running;
                            }
                        }
                    }
                }
                return true;
            }

            /// A pinned record of which values of `column` the committed
            /// fact holds for each ordinal of a pinned dictionary, or null.
            fn factPresence(self: *Query, table: *const S.Table, first: usize, column: u16, base: i64, span: usize) Error!?usize {
                const F = FactSummaries;
                const fact = factIdentity(table);
                const csn = table.summary.csn;
                const dictionary = &F.dictionaries[first];
                const row_words = (span + 63) / 64;
                if (span == 0 or dictionary.count == 0 or row_words > F.summary_bytes / @sizeOf(u64) / dictionary.count) return null;
                for (&F.summary_state, 0..) |*state, index| {
                    if (!F.pin(state)) continue;
                    const entry = &F.summaries[index];
                    if (F.summary_ready[index] and entry.presence and entry.fact == fact and entry.csn == csn and entry.rows == table.summary.rows and
                        entry.dictionaries[0] == first and entry.generations[0] == dictionary.generation and
                        entry.presence_column == column and entry.presence_base == base and entry.presence_span == span) return index;
                    F.unpin(state);
                }
                if (!F.beginBuild()) return null;
                defer F.endBuild();
                const index = F.victim(&F.summary_state, &F.summary_ready) orelse return null;
                const state = &F.summary_state[index];
                const entry = &F.summaries[index];
                F.summary_ready[index] = false;
                entry.third = F.no_dictionary;
                entry.third_generation = 0;
                entry.depth = 1;
                entry.fact = fact;
                entry.csn = csn;
                entry.rows = table.summary.rows;
                entry.dictionaries = .{ first, first };
                entry.generations = .{ dictionary.generation, dictionary.generation };
                entry.counts = .{ dictionary.count, 1 };
                entry.cells = 0;
                entry.planes = 0;
                entry.prefix = false;
                entry.presence = true;
                entry.presence_column = column;
                entry.presence_base = base;
                entry.presence_span = span;
                const built = self.buildFactPresence(entry, table, dictionary) catch |err| {
                    F.abandon(state);
                    return err;
                };
                if (!built or table.summary.csn != csn) {
                    F.abandon(state);
                    return null;
                }
                F.summary_ready[index] = true;
                F.publish(state);
                return index;
            }

            fn buildFactPresence(self: *Query, entry: *FactSummaries.Summary, table: *const S.Table, dictionary: *FactSummaries.Dictionary) Error!bool {
                const row_words = (entry.presence_span + 63) / 64;
                const words: [*]u64 = @ptrCast(@alignCast(&entry.bytes));
                const all = words[0 .. dictionary.count * row_words];
                @memset(all, 0);
                const keys = S.scanColumn(table, dictionary.column);
                const source = S.scanColumn(table, entry.presence_column);
                const ordinals = dictionary.ordinals();
                const base: u64 = @bitCast(entry.presence_base);
                const block_rows = 256;
                var offsets: [block_rows]u32 = undefined;
                var input: [block_rows]i64 = undefined;
                var block: usize = 0;
                while (block < table.scan_high) : (block += block_rows) {
                    const count = @min(@as(usize, block_rows), table.scan_high - block);
                    try self.session.checkpoints(count);
                    keys.indexes(block, dictionary.low, offsets[0..count]);
                    for (offsets[0..count], source.block(block, input[0..count])) |offset, value| {
                        if (offset >= ordinals.len) return false;
                        const ordinal = ordinals[offset];
                        if (ordinal == absent) continue;
                        const relative = @as(u64, @bitCast(value)) -% base;
                        if (relative >= entry.presence_span) return false;
                        all[@as(usize, ordinal) * row_words + @as(usize, @intCast(relative / 64))] |= @as(u64, 1) << @as(u6, @truncate(relative));
                    }
                }
                return true;
            }

            /// The states of dimensionDistinctGroup from summaries: rows and
            /// sums per dimension class, and for each DISTINCT input the
            /// values each class holds. Counts follow from the rows, as
            /// after a dense scan. False leaves the states untouched.
            fn foldDistinctSummary(self: *Query, p: *const B.Plan, table: *const S.Table, join_column: u16, low: i64, mapping: []const u32,
                transitions: []const Transition, layout: *const DistinctLayout, late: bool, state_offset: usize, record_base: usize,
                distinct_words: usize) Error!bool {
                const F = FactSummaries;
                if (comptime !F.enabled) return false;
                if (table.scan_high < F.minimum_rows or !self.currentProjection(table)) return false;
                const dimension = &self.tables[p.sources[1].table orelse return false];
                var channels: [config.columns]IndependentAggregate = undefined;
                var channel_count: usize = 0;
                for (transitions) |item| {
                    if (item.kind != .sum_integer and item.kind != .sum_wide) continue;
                    if (!sumPrefixesFitI64(table, item.column)) return false;
                    channels[channel_count] = .{ .kind = .sum, .column = item.column };
                    channel_count += 1;
                }
                const first = (try self.chooseFactDictionary(table, join_column, low, mapping, dimension)) orelse return false;
                defer F.unpin(&F.dictionary_state[first]);
                const unit = (try self.factDictionary(table, none, 0, 1, null, false, F.full_mask)) orelse return false;
                defer F.unpin(&F.dictionary_state[unit]);
                const held = (try self.factSummary(table, .{ first, unit }, null, channels[0..channel_count], false)) orelse return false;
                defer F.unpin(&F.summary_state[held]);
                var presences: [config.columns]usize = undefined;
                var presence_domains: [config.columns]DistinctDomain = undefined;
                var presence_count: usize = 0;
                defer for (presences[0..presence_count]) |index| F.unpin(&F.summary_state[index]);
                if (!late) for (p.aggs[0..p.agg_count], transitions, 0..) |agg, item, index| {
                    if (!agg.distinct) continue;
                    const domain = layout.domains[index];
                    if (domain.words != (domain.span + 63) / 64) return false;
                    presences[presence_count] = (try self.factPresence(table, first, item.column, domain.base, domain.span)) orelse return false;
                    presence_domains[presence_count] = domain;
                    presence_count += 1;
                };
                const entry = &F.summaries[held];
                const counts = entry.plane(0);
                const outer = &F.dictionaries[first];
                for (outer.representatives()[0..outer.count], 0..) |key, ordinal| {
                    try self.session.checkpoint();
                    const rows = counts[ordinal];
                    if (rows == 0) continue;
                    const record = mapping[@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(low)))];
                    if (record == absent) continue;
                    const bytes: [*]u8 = @ptrCast(&self.work.cells[record + state_offset]);
                    factorRows(bytes).* += rows;
                    for (transitions, factorStates(bytes, transitions.len)) |item, *state| {
                        if (item.kind == .sum_integer or item.kind == .sum_wide) state.total += entry.plane(entry.sum[item.column])[ordinal];
                    }
                    if (presence_count == 0) continue;
                    const seen = self.distinctWords(record + @as(u32, @intCast(record_base)), distinct_words);
                    for (presences[0..presence_count], presence_domains[0..presence_count]) |index, domain| {
                        for (seen[domain.offset..][0..domain.words], F.summaries[index].bits(ordinal)) |*word, add| word.* |= add;
                    }
                }
                self.work.stream_stats.fact_summary_plans += 1;
                self.work.stream_stats.fact_summary_cells += entry.cells;
                return true;
            }

            /// The winners' DISTINCT bitmaps of completeLateDistinct from
            /// presence summaries. `mapping` holds each key's winner rank.
            fn lateDistinctSummary(self: *Query, p: *const B.Plan, table: *const S.Table, layout: *const DistinctLayout, low: i64,
                mapping: []const u32, columns: []const usize, bitmap: []align(@alignOf(V.Cell)) u64) Error!bool {
                const F = FactSummaries;
                if (comptime !F.enabled) return false;
                if (table.scan_high < F.minimum_rows or !self.currentProjection(table) or table.summary.rows != @as(i64, @intCast(table.scan_high))) return false;
                const dimension = &self.tables[p.sources[1].table orelse return false];
                const join_key = &self.pool.nodes[p.sources[1].probe];
                if (table.summary.columns[join_key.column].nonnull != table.summary.rows) return false;
                const first = (try self.chooseFactDictionary(table, join_key.column, low, mapping, dimension)) orelse return false;
                defer F.unpin(&F.dictionary_state[first]);
                var presences: [config.columns]usize = undefined;
                var presence_count: usize = 0;
                defer for (presences[0..presence_count]) |index| F.unpin(&F.summary_state[index]);
                for (columns) |channel| {
                    const domain = layout.domains[channel];
                    const input = &self.pool.nodes[p.aggs[channel].arg];
                    if (domain.words != (domain.span + 63) / 64 or table.summary.columns[input.column].nonnull != table.summary.rows) return false;
                    presences[presence_count] = (try self.factPresence(table, first, input.column, domain.base, domain.span)) orelse return false;
                    presence_count += 1;
                }
                const outer = &F.dictionaries[first];
                for (outer.representatives()[0..outer.count], 0..) |key, ordinal| {
                    try self.session.checkpoint();
                    const rank = mapping[@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(low)))];
                    if (rank == absent) continue;
                    const words = bitmap[@as(usize, rank) * layout.words ..][0..layout.words];
                    for (presences[0..presence_count], columns) |index, channel| {
                        const domain = layout.domains[channel];
                        for (words[domain.offset..][0..domain.words], F.summaries[index].bits(ordinal)) |*word, add| word.* |= add;
                    }
                }
                self.work.stream_stats.fact_summary_plans += 1;
                return true;
            }

            /// The per-key states of factorGroup under one or two membership
            /// filters, from a summary of the join key by the classes of
            /// each filtered key's table. False leaves the states untouched.
            fn foldFactorSummary(self: *Query, table: *const S.Table, join_column: u16, low: i64, span: usize,
                predicates: []const CompactPredicate, transitions: []const Transition, partial: [*]u8, stride: usize) Error!bool {
                const F = FactSummaries;
                if (comptime !F.enabled) return false;
                if (table.scan_high < F.minimum_rows or !self.currentProjection(table) or predicates.len == 0 or predicates.len > 2) return false;
                var channels: [config.columns]IndependentAggregate = undefined;
                var channel_count: usize = 0;
                for (transitions) |item| {
                    if (item.kind == .count_star) continue;
                    if (table.summary.columns[item.column].nonnull != table.summary.rows) return false;
                    if (item.kind == .count) continue;
                    if (!sumPrefixesFitI64(table, item.column)) return false;
                    channels[channel_count] = .{ .kind = .sum, .column = item.column };
                    channel_count += 1;
                }
                const scratch_mark = self.mark();
                defer self.release(scratch_mark);
                const first = (try self.factDictionary(table, join_column, low, span, null, false, F.full_mask)) orelse return false;
                defer F.unpin(&F.dictionary_state[first]);
                var chosen: [2]usize = undefined;
                var members: [2][]const u32 = undefined;
                var pinned: usize = 0;
                defer for (chosen[0..pinned]) |index| F.unpin(&F.dictionary_state[index]);
                for (predicates, 0..) |predicate, position| {
                    const bitmap = predicate.membership orelse return false;
                    const dimension = predicate.dimension orelse return false;
                    if (predicate.list_count != 0 or predicate.column == join_column or (position == 1 and predicate.column == predicates[0].column) or
                        table.summary.columns[predicate.column].nonnull != table.summary.rows) return false;
                    const bounds = table.integer_bounds[predicate.column];
                    if (!bounds.known or bounds.low != predicate.value) return false;
                    const span128 = @as(i128, bounds.high) - bounds.low + 1;
                    if (span128 <= 0 or span128 > F.max_span or @divTrunc(span128 + 63, 64) > bitmap.len) return false;
                    const key_span: usize = @intCast(span128);
                    const mapping = self.work.refs[try self.refs(key_span)..][0..key_span];
                    for (mapping, 0..) |*target, offset| {
                        target.* = if (bitmap[offset / 64] >> @intCast(offset % 64) & 1 != 0) 0 else absent;
                    }
                    const index = (try self.chooseFactDictionary(table, predicate.column, bounds.low, mapping, dimension)) orelse return false;
                    chosen[pinned] = index;
                    pinned += 1;
                    const dictionary = &F.dictionaries[index];
                    const list = self.work.refs[try self.refs(dictionary.count)..][0..dictionary.count];
                    var held_count: usize = 0;
                    for (dictionary.representatives()[0..dictionary.count], 0..) |key, ordinal| {
                        if (mapping[@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(bounds.low)))] == absent) continue;
                        list[held_count] = @intCast(ordinal);
                        held_count += 1;
                    }
                    members[position] = list[0..held_count];
                }
                const third: ?usize = if (pinned == 2) chosen[1] else null;
                const held = (try self.factSummary(table, .{ first, chosen[0] }, third, channels[0..channel_count], false)) orelse return false;
                defer F.unpin(&F.summary_state[held]);
                const entry = &F.summaries[held];
                const width = F.dictionaries[chosen[0]].count;
                const depth = entry.depth;
                const counts = entry.plane(0);
                var planes: [config.columns][]const i64 = undefined;
                for (transitions, 0..) |item, index| {
                    planes[index] = if (item.kind == .sum_integer or item.kind == .sum_wide) entry.plane(entry.sum[item.column]) else &.{};
                }
                const single = [_]u32{0};
                const inner: []const u32 = if (third == null) &single else members[1];
                for (0..span) |key_index| {
                    try self.session.checkpoint();
                    const at = partial + key_index * stride;
                    const states = factorStates(at, transitions.len);
                    for (members[0]) |outer_ordinal| {
                        const base = (key_index * width + outer_ordinal) * depth;
                        for (inner) |inner_ordinal| {
                            const cell = base + inner_ordinal;
                            const rows = counts[cell];
                            if (rows == 0) continue;
                            factorRows(at).* += rows;
                            for (states, planes[0..transitions.len]) |*state, plane| {
                                state.count += rows;
                                if (plane.len != 0) state.total += plane[cell];
                            }
                        }
                    }
                }
                self.work.stream_stats.fact_summary_plans += 1;
                self.work.stream_stats.fact_summary_cells += entry.cells;
                return true;
            }

            /// Row counts and sums per value of one dense fact key, with
            /// range filters on at most one other dense fact column, in the
            /// layout of NarrowFold: `span` counts, then `span` totals per
            /// sum column. False leaves `out` untouched.
            fn foldKeySummary(self: *Query, table: *const S.Table, key_column: u16, low: i64, span: usize, sum_columns: []const u16,
                filters: []const CompactPredicate, out: []i64) Error!bool {
                const F = FactSummaries;
                if (comptime !F.enabled) return false;
                if (table.scan_high < F.minimum_rows or !self.currentProjection(table) or !table.summary.valid or
                    table.summary.csn > self.snap.csn or table.summary.rows != @as(i64, @intCast(table.scan_high))) return false;
                var filter_column: u16 = none;
                var filter_low: i64 = 0;
                var filter_span: usize = 1;
                var from: i128 = 0;
                var to: i128 = 0;
                if (filters.len != 0) {
                    filter_column = filters[0].column;
                    if (filter_column == key_column or !keyColumn(table, filter_column) or
                        table.summary.columns[filter_column].nonnull != table.summary.rows) return false;
                    const bounds = table.integer_bounds[filter_column];
                    if (!bounds.known) return false;
                    const span128 = @as(i128, bounds.high) - bounds.low + 1;
                    if (span128 <= 0 or span128 > F.max_span) return false;
                    filter_low = bounds.low;
                    filter_span = @intCast(span128);
                    from = bounds.low;
                    to = bounds.high;
                    for (filters) |predicate| {
                        if (predicate.column != filter_column or predicate.membership != null or predicate.list_count != 0) return false;
                        switch (predicate.op) {
                            .lt => to = @min(to, @as(i128, predicate.value) - 1),
                            .le => to = @min(to, predicate.value),
                            .gt => from = @max(from, @as(i128, predicate.value) + 1),
                            .ge => from = @max(from, predicate.value),
                            else => return false,
                        }
                    }
                }
                var channels: [config.columns]IndependentAggregate = undefined;
                if (sum_columns.len > channels.len) return false;
                for (sum_columns, 0..) |column, index| channels[index] = .{ .kind = .sum, .column = column };
                const first = (try self.factDictionary(table, key_column, low, span, null, false, F.full_mask)) orelse return false;
                defer F.unpin(&F.dictionary_state[first]);
                const second = (try self.factDictionary(table, filter_column, filter_low, filter_span, null, filters.len != 0, F.full_mask)) orelse return false;
                defer F.unpin(&F.dictionary_state[second]);
                const held = (try self.factSummary(table, .{ first, second }, null, channels[0..sum_columns.len], filters.len != 0)) orelse return false;
                defer F.unpin(&F.summary_state[held]);
                const entry = &F.summaries[held];
                const width = F.dictionaries[second].count;
                // The filter's value range as a range of held ordinals.
                var empty = from > to;
                var last: usize = 0;
                var before: ?usize = null;
                if (!empty and filters.len != 0) {
                    const held_ordinals = F.dictionaries[second].ordinals();
                    var low_offset: usize = @intCast(from - filter_low);
                    var high_offset: usize = @intCast(to - filter_low);
                    while (low_offset < high_offset and held_ordinals[low_offset] == absent) low_offset += 1;
                    while (high_offset > low_offset and held_ordinals[high_offset] == absent) high_offset -= 1;
                    if (held_ordinals[low_offset] == absent) empty = true else {
                        last = held_ordinals[high_offset];
                        if (held_ordinals[low_offset] != 0) before = held_ordinals[low_offset] - 1;
                    }
                }
                for (0..1 + sum_columns.len) |channel| {
                    const plane = entry.plane(if (channel == 0) 0 else entry.sum[sum_columns[channel - 1]]);
                    const target = out[channel * span ..][0..span];
                    if (channel % 4 == 0) try self.session.checkpoint();
                    if (empty) {
                        @memset(target, 0);
                    } else if (filters.len == 0) {
                        @memcpy(target, plane[0..span]);
                    } else for (target, 0..) |*total, key| {
                        const cell = key * width;
                        total.* = plane[cell + last] - (if (before) |skip| plane[cell + skip] else 0);
                    }
                }
                self.work.stream_stats.fact_summary_plans += 1;
                self.work.stream_stats.fact_summary_cells += entry.cells;
                return true;
            }

            /// Fills the totals of a two-dimension fold from a summary.
            /// False leaves `totals` untouched for the row scan.
            fn foldFactSummary(self: *Query, table: *const S.Table, roots: [2]u16, dimensions: [2]*const S.Table, lows: [2]i64,
                maps: [2][]const u32, right_groups: usize, groups: usize, channels: []const IndependentAggregate, totals: []i64) Error!bool {
                const F = FactSummaries;
                if (comptime !F.enabled) return false;
                if (table.scan_high < F.minimum_rows) return false;
                const first = (try self.chooseFactDictionary(table, roots[0], lows[0], maps[0], dimensions[0])) orelse return false;
                defer F.unpin(&F.dictionary_state[first]);
                const second = (try self.chooseFactDictionary(table, roots[1], lows[1], maps[1], dimensions[1])) orelse return false;
                defer F.unpin(&F.dictionary_state[second]);
                const held = (try self.factSummary(table, .{ first, second }, null, channels, false)) orelse return false;
                defer F.unpin(&F.summary_state[held]);
                const entry = &F.summaries[held];
                const outer = &F.dictionaries[first];
                const inner = &F.dictionaries[second];
                const scratch_mark = self.mark();
                defer self.release(scratch_mark);
                const inner_groups = self.work.refs[try self.refs(inner.count)..][0..inner.count];
                for (inner_groups, inner.representatives()[0..inner.count]) |*slot_group, key| {
                    slot_group.* = maps[1][@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(lows[1])))];
                }
                const Plane = struct { kind: IndependentAggregate.Kind, out: []i64, value: []const i64, subtract: ?[]const i64 };
                var folded: [config.columns]Plane = undefined;
                var folded_count: usize = 0;
                for (channels, 1..) |channel, at| {
                    if (channel.kind == .count) continue;
                    folded[folded_count] = .{
                        .kind = channel.kind,
                        .out = totals[at * groups ..][0..groups],
                        .value = entry.plane(switch (channel.kind) {
                            .sum => entry.sum[channel.column],
                            .min => entry.min[channel.column],
                            .max => entry.max[channel.column],
                            .count => unreachable,
                        }),
                        .subtract = if (channel.subtract == none) null else entry.plane(entry.sum[channel.subtract]),
                    };
                    folded_count += 1;
                }
                const counts = entry.plane(0);
                for (outer.representatives()[0..outer.count], 0..) |key, ordinal| {
                    try self.session.checkpoint();
                    const slot_group = maps[0][@intCast(@as(u64, @bitCast(key)) -% @as(u64, @bitCast(lows[0])))];
                    if (slot_group == absent) continue;
                    const base = @as(usize, slot_group) * right_groups;
                    const fact_row = ordinal * inner.count;
                    for (inner_groups, 0..) |inner_group, offset| {
                        const cell = fact_row + offset;
                        const rows = counts[cell];
                        if (rows == 0 or inner_group == absent) continue;
                        const target = base + inner_group;
                        totals[target] += rows;
                        for (folded[0..folded_count]) |item| {
                            const value = if (item.subtract) |other| item.value[cell] - other[cell] else item.value[cell];
                            item.out[target] = IndependentAggregate.merge(item.kind, item.out[target], value);
                        }
                    }
                }
                self.work.stream_stats.fact_summary_plans += 1;
                self.work.stream_stats.fact_summary_cells += entry.cells;
                return true;
            }

            const IndependentFold = struct {
                keys: [2]S.ScanColumn,
                low: [2]i64,
                maps: [2][]const u32,
                groups: usize,
                right_groups: usize,
                table: *const S.Table,
                channels: []const IndependentAggregate,
                main: [*]u8,
                shadow: [*]u8 = undefined,
                lane_bytes: usize,
                gate: ?SparseDimension,
                fact_filters: []const CompactPredicate,
                rejected_blocks: [max_scan_lanes]usize = @splat(0),
                measure_columns: []const S.ScanColumn,
                sparse_measures: []const SparseMeasure,
                scan_bytes: [max_scan_lanes]usize = @splat(0),

                fn lane(scan: *const IndependentFold, index: usize) []i64 {
                    const bytes = if (index == 0) scan.main else scan.shadow + (index - 1) * scan.lane_bytes;
                    const words: [*]i64 = @ptrCast(@alignCast(bytes));
                    return words[0..scan.groups * (scan.channels.len + 1)];
                }

                fn begin(scan: *IndependentFold, index: usize) void {
                    const totals = scan.lane(index);
                    @memset(totals[0..scan.groups], 0);
                    for (scan.channels, 1..) |channel, at| {
                        @memset(totals[at * scan.groups ..][0..scan.groups], IndependentAggregate.identity(channel.kind));
                    }
                }

                inline fn foldSelected(scan: *const IndependentFold, comptime root: usize, root_value: i64, slot: usize, totals: []i64, bytes: *usize) void {
                    const other = 1 - root;
                    const root_index: usize = @intCast(@as(u64, @bitCast(root_value)) -% @as(u64, @bitCast(scan.low[root])));
                    const first = scan.maps[root][root_index];
                    if (first == absent) return;
                    const other_value = scan.keys[other].get(slot);
                    bytes.* += scan.keys[other].width;
                    const other_index: usize = @intCast(@as(u64, @bitCast(other_value)) -% @as(u64, @bitCast(scan.low[other])));
                    const second = scan.maps[other][other_index];
                    if (second == absent) return;
                    const group_index = if (root == 0) @as(usize, first) * scan.right_groups + second else
                        @as(usize, second) * scan.right_groups + first;
                    totals[group_index] += 1;
                    var values: [config.columns]i64 = undefined;
                    for (scan.measure_columns, values[0..scan.measure_columns.len]) |column, *value| {
                        value.* = column.get(slot);
                        bytes.* += column.width;
                    }
                    for (scan.sparse_measures) |measure| {
                        const input = if (measure.subtract) |sub| values[measure.value] - values[sub] else values[measure.value];
                        const total = &totals[measure.offset + group_index];
                        total.* = IndependentAggregate.merge(measure.kind, total.*, input);
                    }
                }

                fn sparseRange(scan: *IndependentFold, index: usize, start: usize, end: usize, comptime root: usize, comptime K: type) bool {
                    const vector_rows = 16;
                    const gate = scan.gate.?;
                    const raw: [*]const K = @ptrCast(@alignCast(scan.keys[root].bytes));
                    const low: K = @intCast(gate.first);
                    const span: K = @intCast(gate.last - gate.first);
                    const lower: @Vector(vector_rows, K) = @splat(low);
                    const width: @Vector(vector_rows, K) = @splat(span);
                    const totals = scan.lane(index);
                    var bytes = (end - start) * @sizeOf(K);
                    var slot = start;
                    while (end - slot >= vector_rows) : (slot += vector_rows) {
                        const keys: @Vector(vector_rows, K) = raw[slot..][0..vector_rows].*;
                        const selected = keys -% lower <= width;
                        var mask: u16 = @bitCast(selected);
                        while (mask != 0) {
                            const bit = @ctz(mask);
                            mask &= mask - 1;
                            const at = slot + bit;
                            scan.foldSelected(root, scan.keys[root].base +% @as(i64, raw[at]), at, totals, &bytes);
                        }
                    }
                    while (slot < end) : (slot += 1) {
                        const key = raw[slot];
                        if (key -% low <= span) scan.foldSelected(root, scan.keys[root].base +% @as(i64, key), slot, totals, &bytes);
                    }
                    scan.scan_bytes[index] += bytes;
                    return true;
                }

                /// Apply exact block filters before touching join keys and
                /// aggregate columns. Very sparse blocks gather only matches.
                fn filteredRange(scan: *IndependentFold, index: usize, start: usize, end: usize) bool {
                    const totals = scan.lane(index);
                    var stats: FactLaneStats = .{};
                    var block = start;
                    var bytes: usize = 0;
                    while (block < end) : (block += 64) {
                        const count = @min(@as(usize, 64), end - block);
                        var selected = liveMask(scan.table, block, count, true);
                        for (scan.fact_filters) |predicate| {
                            if (selected == 0) break;
                            selected = laneRefineMask(scan.table, block, count, selected, predicate, &stats);
                        }
                        while (selected != 0) {
                            const slot = block + @ctz(selected);
                            selected &= selected - 1;
                            bytes += scan.keys[0].width;
                            scan.foldSelected(0, scan.keys[0].get(slot), slot, totals, &bytes);
                        }
                    }
                    scan.scan_bytes[index] += bytes;
                    scan.rejected_blocks[index] += stats.rejected;
                    return true;
                }

                fn range(scan: *IndependentFold, index: usize, _: usize, start: usize, end: usize) bool {
                    if (scan.fact_filters.len != 0) return scan.filteredRange(index, start, end);
                    if (scan.gate) |gate| switch (gate.root) {
                        inline 0, 1 => |root| switch (scan.keys[root].width) {
                            inline 1, 2, 4 => |width| return scan.sparseRange(index, start, end, root, WidthType(width)),
                            else => unreachable,
                        },
                        else => unreachable,
                    };
                    const block_rows = 256;
                    const totals = scan.lane(index);
                    var left: [block_rows]u32 = undefined;
                    var right: [block_rows]u32 = undefined;
                    var input: [block_rows]i64 = undefined;
                    var subtract: [block_rows]i64 = undefined;
                    var block = start;
                    var bytes: usize = 0;
                    while (block < end) : (block += block_rows) {
                        const count = @min(@as(usize, block_rows), end - block);
                        const ordinals = left[0..count];
                        const right_keys = right[0..count];
                        scan.keys[0].indexes(block, scan.low[0], ordinals);
                        scan.keys[1].indexes(block, scan.low[1], right_keys);
                        bytes += @as(usize, count) * (@as(usize, scan.keys[0].width) + scan.keys[1].width);
                        var kept: usize = 0;
                        for (ordinals, right_keys) |*ordinal, key| {
                            const a = scan.maps[0][ordinal.*];
                            const b = scan.maps[1][key];
                            if (a == absent or b == absent) {
                                ordinal.* = absent;
                                continue;
                            }
                            ordinal.* = @intCast(@as(usize, a) * scan.right_groups + b);
                            totals[ordinal.*] += 1;
                            kept += 1;
                        }
                        if (kept == 0) continue;
                        for (scan.channels, 1..) |channel, at| {
                            if (channel.kind == .count) continue;
                            const values = S.scanColumn(scan.table, channel.column);
                            const block_values = values.block(block, input[0..count]);
                            bytes += @as(usize, count) * values.width;
                            const out = totals[at * scan.groups ..][0..scan.groups];
                            if (channel.subtract != none) {
                                const sub = S.scanColumn(scan.table, channel.subtract);
                                const sub_values = sub.block(block, subtract[0..count]);
                                bytes += @as(usize, count) * sub.width;
                                for (ordinals, block_values, sub_values) |ordinal, a, b| {
                                    if (ordinal != absent) out[ordinal] += a - b;
                                }
                            } else switch (channel.kind) {
                                inline .sum, .min, .max => |kind| for (ordinals, block_values) |ordinal, value| {
                                    if (ordinal != absent) out[ordinal] = IndependentAggregate.merge(kind, out[ordinal], value);
                                },
                                .count => unreachable,
                            }
                        }
                    }
                    scan.scan_bytes[index] += bytes;
                    return true;
                }
            };

            fn integralFactColumn(node: ast.Node, table: *const S.Table) bool {
                return node.kind == .column and node.level == 0 and node.relation == 0 and value_module.integral(node.ty) and
                    table.summary.columns[node.column].nonnull == table.summary.rows;
            }

            fn independentAggregate(self: *const Query, agg: *const B.Agg, table: *const S.Table) ?IndependentAggregate {
                if (agg.distinct or agg.filter != none) return null;
                if (agg.kind == .count_star) return .{ .kind = .count };
                const kind: IndependentAggregate.Kind = switch (agg.kind) {
                    .count => .count,
                    .sum, .avg => .sum,
                    .min => .min,
                    .max => .max,
                    else => return null,
                };
                const arg = self.pool.nodes[agg.arg];
                if (integralFactColumn(arg, table)) {
                    if (kind == .sum and !sumPrefixesFitI64(table, arg.column)) return null;
                    return .{ .kind = kind, .column = arg.column };
                }
                if (kind != .sum or arg.kind != .binary or arg.op != .sub or !value_module.integral(arg.ty)) return null;
                const left = self.pool.nodes[arg.a];
                const right = self.pool.nodes[arg.b];
                if (!integralFactColumn(left, table) or !integralFactColumn(right, table)) return null;
                const a = table.integer_bounds[left.column];
                const b = table.integer_bounds[right.column];
                if (!a.known or !b.known) return null;
                const low = @as(i128, a.low) - b.high;
                const high = @as(i128, a.high) - b.low;
                const limits: [2]i128 = switch (arg.ty) {
                    .int2 => .{ math.minInt(i16), math.maxInt(i16) },
                    .int4 => .{ math.minInt(i32), math.maxInt(i32) },
                    .int8 => .{ math.minInt(i64), math.maxInt(i64) },
                    else => return null,
                };
                const rows: i128 = table.summary.rows;
                if (low < limits[0] or high > limits[1] or rows * @min(low, 0) < math.minInt(i64) or
                    rows * @max(high, 0) > math.maxInt(i64)) return null;
                return .{ .kind = .sum, .column = left.column, .subtract = right.column };
            }

            const PivotPlan = struct {
                const Channel = union(enum) { count, distinct, total, conditional: usize };
                channels: [config.columns]Channel = undefined,
                conditions: [config.columns]u16 = undefined,
                condition_count: usize = 0,
                amount: u16 = none,
                member: u16 = none,
                members: DistinctDomain = .{},
            };

            /// Exact integral comparisons may move to their dimension's map.
            /// NULL remains UNKNOWN for a WHERE test and false for a CASE arm.
            fn pivotCondition(self: *const Query, id: u16, stage_roots: []const u8) ?usize {
                const condition = &self.pool.nodes[id];
                if (condition.kind != .binary) return null;
                switch (condition.op) { .eq, .ne, .lt, .le, .gt, .ge => {}, else => return null }
                const left = &self.pool.nodes[condition.a];
                const right = &self.pool.nodes[condition.b];
                const column = if (left.kind == .column and integerOperand(right, self.session) != null) left else
                    if (right.kind == .column and integerOperand(left, self.session) != null) right else return null;
                if (!value_module.integral(column.ty) or column.level != 0 or column.relation == 0 or
                    column.relation >= stage_roots.len) return null;
                return stage_roots[column.relation];
            }

            fn pivotPredicates(self: *Query, id: u16, table: *const S.Table, stage_roots: []const u8,
                filters: *[2][config.predicates]u16, lengths: *[2]usize, fact: []CompactPredicate, used: *usize) Error!bool {
                if (id == none) return true;
                const node = &self.pool.nodes[id];
                if (node.kind == .and_op) return (try self.pivotPredicates(node.a, table, stage_roots, filters, lengths, fact, used)) and
                    (try self.pivotPredicates(node.b, table, stage_roots, filters, lengths, fact, used));
                if (self.pivotCondition(id, stage_roots)) |root| {
                    if (lengths[root] == filters[root].len) return false;
                    filters[root][lengths[root]] = id;
                    lengths[root] += 1;
                    return true;
                }
                return self.factorPredicates(id, table, fact, used, false);
            }

            fn pivotPlan(self: *Query, p: *const B.Plan, table: *const S.Table, stage_roots: []const u8, axis: usize) ?PivotPlan {
                var plan: PivotPlan = .{};
                for (p.aggs[0..p.agg_count], p.aggregate_required[0..p.agg_count], 0..) |*agg, required, index| {
                    if (!required or agg.filter != none) return null;
                    if (agg.kind == .count_star and !agg.distinct) {
                        plan.channels[index] = .count;
                        continue;
                    }
                    if (agg.kind == .count and agg.distinct) {
                        const member = self.pool.nodes[agg.arg];
                        if (plan.member != none or !integralFactColumn(member, table)) return null;
                        const layout = self.distinctLayout(p) orelse return null;
                        const domain = layout.domains[index];
                        if (domain.span == 0 or domain.span > math.maxInt(u32)) return null;
                        plan.member = member.column;
                        plan.members = domain;
                        plan.channels[index] = .distinct;
                        continue;
                    }
                    if (agg.kind != .sum or agg.distinct or !value_module.integral(agg.arg_ty)) return null;
                    var value = self.pool.nodes[agg.arg];
                    plan.channels[index] = .total;
                    if (value.kind == .case_expr) {
                        if (value.a != none or value.b == none or value.c == none or plan.condition_count == 31) return null;
                        const other = &self.pool.nodes[value.c];
                        if (other.kind != .int_literal or other.integer != 0) return null;
                        const arm = &self.pool.nodes[value.b];
                        if (arm.kind != .when_arm or arm.next != none or (self.pivotCondition(arm.a, stage_roots) orelse return null) != axis) return null;
                        const ordinal = plan.condition_count;
                        plan.conditions[ordinal] = arm.a;
                        plan.condition_count += 1;
                        plan.channels[index] = .{ .conditional = ordinal };
                        value = self.pool.nodes[arm.b];
                    }
                    if (!integralFactColumn(value, table) or (plan.amount != none and plan.amount != value.column)) return null;
                    plan.amount = value.column;
                }
                if (plan.condition_count == 0 or !sumPrefixesFitI64(table, plan.amount)) return null;
                return plan;
            }

            const PivotFold = struct {
                group_key: S.ScanColumn,
                axis_key: S.ScanColumn,
                amount: S.ScanColumn,
                member: ?S.ScanColumn,
                member_low: i64,
                group_low: i64,
                axis_low: i64,
                groups: []const u32,
                masks: []const u32,
                group_count: usize,
                sum_words: usize,
                row_words: usize,
                lane_bytes: usize,
                main: [*]u8,
                shadow: [*]u8 = undefined,
                scan_bytes: [max_scan_lanes]usize = @splat(0),

                fn lane(scan: *const PivotFold, index: usize) []u64 {
                    const base = if (index == 0) scan.main else scan.shadow + (index - 1) * scan.lane_bytes;
                    const words: [*]u64 = @ptrCast(@alignCast(base));
                    return words[0..scan.group_count * scan.row_words];
                }

                fn begin(scan: *PivotFold, index: usize) void {
                    @memset(scan.lane(index), 0);
                }

                fn fold(scan: *PivotFold, index: usize, start: usize, end: usize, comptime distinct: bool) bool {
                    const block_rows = 256;
                    const totals = scan.lane(index);
                    var axes: [block_rows]u32 = undefined;
                    var keys: [block_rows]u32 = undefined;
                    var members: [if (distinct) block_rows else 0]u32 = undefined;
                    var amounts: [block_rows]i64 = undefined;
                    var bytes: usize = 0;
                    var block = start;
                    while (block < end) : (block += block_rows) {
                        const count = @min(@as(usize, block_rows), end - block);
                        scan.axis_key.indexes(block, scan.axis_low, axes[0..count]);
                        bytes += @as(usize, count) * scan.axis_key.width;
                        for (axes[0..count]) |*axis| axis.* = scan.masks[axis.*];
                        if (for (axes[0..count]) |axis| { if (axis != absent) break false; } else true) continue;
                        scan.group_key.indexes(block, scan.group_low, keys[0..count]);
                        const values = scan.amount.block(block, amounts[0..count]);
                        bytes += @as(usize, count) * (@as(usize, scan.group_key.width) + scan.amount.width);
                        if (distinct) {
                            scan.member.?.indexes(block, scan.member_low, members[0..count]);
                            bytes += @as(usize, count) * scan.member.?.width;
                        }
                        for (axes[0..count], keys[0..count], values, 0..) |axis, key, amount, position| {
                            if (axis == absent) continue;
                            const group_id = scan.groups[key];
                            if (group_id == absent) continue;
                            const record = totals[@as(usize, group_id) * scan.row_words ..][0..scan.row_words];
                            const sums: [*]i64 = @ptrCast(@alignCast(record.ptr));
                            record[0] += 1;
                            sums[1] += amount;
                            var conditions = axis;
                            while (conditions != 0) {
                                const bit = @ctz(conditions);
                                conditions &= conditions - 1;
                                sums[@as(usize, bit) + 2] += amount;
                            }
                            if (distinct) {
                                const member = members[position];
                                record[scan.sum_words + member / 64] |= @as(u64, 1) << @as(u6, @truncate(member));
                            }
                        }
                    }
                    scan.scan_bytes[index] += bytes;
                    return true;
                }

                fn range(scan: *PivotFold, index: usize, _: usize, start: usize, end: usize) bool {
                    return if (scan.member != null) scan.fold(index, start, end, true) else scan.fold(index, start, end, false);
                }
            };

            /// Factor CASE branches into per-dimension masks. A fact row
            /// reads the amount once and contributes it only to matching sums.
            /// DISTINCT membership belongs to the final output group, so a
            /// customer present under several axis keys is counted once.
            noinline fn runDimensionPivot(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table,
                axis: usize, plan: *const PivotPlan, roots: [2]u16, maps: [2]DimensionMap, indexes: [2][]const u32, lows: [2]i64) Error!?List {
                const group_root = 1 - axis;
                const groups = maps[group_root].groups;
                const sum_words = plan.condition_count + 2;
                const row_words = sum_words + plan.members.words;
                const row_bytes = row_words * @sizeOf(u64);
                const per_group = (row_bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell) + p.width;
                if (groups > (self.work.cell_high - self.work.cell_low) / per_group or groups > (self.work.ref_high - self.work.ref_low) / 4) return null;
                const bytes = groups * row_bytes;
                const state = try self.cells((bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell));
                var scan: PivotFold = .{
                    .group_key = S.scanColumn(table, roots[group_root]), .axis_key = S.scanColumn(table, roots[axis]), .amount = S.scanColumn(table, plan.amount),
                    .member = if (plan.member == none) null else S.scanColumn(table, plan.member), .member_low = plan.members.base,
                    .group_low = lows[group_root], .axis_low = lows[axis], .groups = indexes[group_root], .masks = indexes[axis],
                    .group_count = groups, .sum_words = sum_words, .row_words = row_words, .lane_bytes = laneStride(bytes), .main = @ptrCast(&self.work.cells[state]),
                };
                const helpers = self.laneHelpersFor(table.scan_high, scan.lane_bytes);
                scan.shadow = try self.laneStates(helpers, scan.lane_bytes);
                scan.begin(0);
                const lanes = try self.runLanes(PivotFold, &scan, table.scan_high, helpers);
                for (scan.scan_bytes[0..lanes]) |read| self.work.stream_stats.scan_bytes += read;
                const totals = scan.lane(0);
                const group_size = @as(usize, p.key_count) + p.agg_count;
                const handles_at = try self.refs(groups);
                var entries: usize = 0;
                for (0..groups) |ordinal| {
                    const offset = ordinal * row_words;
                    const into = totals[offset..][0..row_words];
                    for (1..lanes) |lane| {
                        const from = scan.lane(lane)[offset..][0..row_words];
                        if (from[0] == 0) continue;
                        // These words hold signed sums. Exact prefix proofs
                        // permit adding their bits modulo 2^64 across lanes.
                        for (into[0..sum_words], from[0..sum_words]) |*word, add| word.* +%= add;
                        for (into[sum_words..], from[sum_words..]) |*word, add| word.* |= add;
                    }
                    if (into[0] == 0) continue;
                    self.work.refs[handles_at + entries] = self.work.refs[maps[group_root].dictionary + ordinal];
                    entries += 1;
                }
                const records = self.work.refs[handles_at..][0..entries];
                const scratch = try self.refs(entries);
                const sorter: GroupSorter = .{ .query = self, .width = p.key_count };
                if (self.topGroupRows(p) == null) _ = try sort_module.mergeSort(records, self.work.refs[scratch..][0..entries], &sorter);
                var output: List = .{};
                var states: [config.columns]Accumulator = undefined;
                for (records) |record| {
                    const ordinal = (record - maps[group_root].first_record) / group_size;
                    const bucket = totals[ordinal * row_words ..][0..row_words];
                    const rows: i64 = @intCast(bucket[0]);
                    for (plan.channels[0..p.agg_count], states[0..p.agg_count]) |channel, *result| {
                        result.* = switch (channel) {
                            .count => .{ .count = rows },
                            .distinct => blk: {
                                var count: i64 = 0;
                                for (bucket[sum_words..]) |word| count += @popCount(word);
                                break :blk .{ .count = count };
                            },
                            .total, .conditional => blk: {
                                const value: i64 = @bitCast(bucket[if (channel == .total) 1 else channel.conditional + 2]);
                                break :blk .{ .count = rows, .integer = value, .wide = value };
                            },
                        };
                    }
                    try self.projectGroup(p, record, states[0..p.agg_count], outer, &output);
                }
                self.work.stream_stats.rows += table.scan_high;
                self.work.stream_stats.groups += entries;
                self.work.stream_stats.dimension_pivot_plans += 1;
                return try self.finish(p, output);
            }

            /// Factor each independent chain into a map from the fact's
            /// foreign key to a dictionary ordinal. The product groups then
            /// require no row reconstruction, dimension probes or per-row
            /// hashing. Sparse and nullable facts keep the ordinary path.
            noinline fn independentDimensionGroups(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table) Error!?List {
                if (outer != null or p.correlated or p.key_count == 0 or p.source_count < 3 or p.agg_count == 0 or
                    !self.currentProjection(table) or table.summary.rows == 0 or
                    table.summary.rows != @as(i64, @intCast(table.scan_high))) return null;
                if (comptime config.numeric_digits < 39) return null;
                var roots: [2]u16 = undefined;
                var capacities: [2]usize = undefined;
                var root_dimensions: [2]*const S.Table = undefined;
                var root_count: usize = 0;
                var stages: [config.relations]u8 = undefined;
                for (p.sources[1..p.source_count], 1..) |source, stage| {
                    if (source.join != .inner or source.table == null or source.probe == none) return null;
                    const dimension = &self.tables[source.table.?];
                    const pk = dimension.primary_column orelse return null;
                    const probe = self.pool.nodes[source.probe];
                    if (probe.kind != .column or probe.level != 0 or probe.relation >= stage or
                        !self.onIsProbe(source, pk, stage)) return null;
                    if (probe.relation != 0) {
                        stages[stage] = stages[probe.relation];
                        continue;
                    }
                    if (root_count == roots.len or !integralFactColumn(probe, table)) return null;
                    stages[stage] = @intCast(root_count);
                    roots[root_count] = probe.column;
                    capacities[root_count] = dimension.row_high;
                    root_dimensions[root_count] = dimension;
                    root_count += 1;
                }
                if (root_count != roots.len) return null;
                var labels: [2][config.columns]u16 = undefined;
                var widths: [2]usize = .{ 0, 0 };
                var positions: [config.columns]usize = undefined;
                for (p.keys[0..p.key_count], positions[0..p.key_count]) |id, *position| {
                    const key = self.pool.nodes[id];
                    if (key.kind != .column or key.level != 0 or key.relation == 0 or key.relation >= p.source_count) return null;
                    const dimension = &self.tables[p.sources[key.relation].table.?];
                    if (!S.summaryKeyType(dimension.columns[key.column].data_type)) return null;
                    const root = stages[key.relation];
                    position.* = widths[root];
                    labels[root][widths[root]] = id;
                    widths[root] += 1;
                }
                const pivot_axis: ?usize = if (widths[0] == 0) 0 else if (widths[1] == 0) 1 else null;
                var pivot: PivotPlan = undefined;
                var filters: [2][config.predicates]u16 = undefined;
                var filter_counts: [2]usize = .{ 0, 0 };
                var predicates: [config.predicates * 2]CompactPredicate = undefined;
                var predicate_count: usize = 0;
                var channels: [config.columns]IndependentAggregate = undefined;
                if (pivot_axis) |axis| {
                    pivot = self.pivotPlan(p, table, stages[0..p.source_count], axis) orelse return null;
                    widths[axis] = pivot.condition_count;
                    @memcpy(labels[axis][0..pivot.condition_count], pivot.conditions[0..pivot.condition_count]);
                    if (!try self.pivotPredicates(p.where, table, stages[0..p.source_count], &filters, &filter_counts, &predicates, &predicate_count)) return null;
                } else {
                    if (!try self.factorPredicates(p.where, table, &predicates, &predicate_count, false)) return null;
                    for (p.aggs[0..p.agg_count], channels[0..p.agg_count], p.aggregate_required[0..p.agg_count]) |*agg, *channel, required| {
                        if (!required) return null;
                        channel.* = self.independentAggregate(agg, table) orelse return null;
                    }
                }
                // Root predicates move into the maps. Other fact predicates
                // are applied to a block mask before resolving either join.
                var root_predicates: [config.predicates * 2]CompactPredicate = undefined;
                var root_count_filters: usize = 0;
                var residual: [config.predicates * 2]CompactPredicate = undefined;
                var residual_count: usize = 0;
                for (predicates[0..predicate_count]) |item| {
                    if (item.column == roots[0] or item.column == roots[1]) {
                        root_predicates[root_count_filters] = item;
                        root_count_filters += 1;
                    } else {
                        if (pivot_axis != null) return null;
                        residual[residual_count] = item;
                        residual_count += 1;
                    }
                }
                var maps: [2]DimensionMap = undefined;
                var indexes: [2][]const u32 = undefined;
                var lows: [2]i64 = undefined;
                for (roots, capacities, widths, &maps, &indexes, &lows, 0..) |column, capacity, width, *map, *index, *low, root| {
                    const bounds = table.integer_bounds[column];
                    if (!bounds.known) return null;
                    const span128 = @as(i128, bounds.high) - bounds.low + 1;
                    if (span128 <= 0 or span128 >= self.work.ref_high - self.work.ref_low) return null;
                    const span: usize = @intCast(span128);
                    if (capacity == 0) return List{};
                    const condition_labels = pivot_axis != null and pivot_axis.? == root;
                    const branch: DimensionBranch = .{
                        .stage_roots = stages[0..p.source_count], .root = root, .predicates = root_predicates[0..root_count_filters],
                        .dimension_filters = filters[root][0..filter_counts[root]], .condition_labels = condition_labels,
                    };
                    const record_width = width + if (pivot_axis != null and !condition_labels) @as(usize, p.agg_count) else 0;
                    map.* = try self.dimensionMap(p, labels[root][0..width], column, bounds, span, @min(capacity, span), record_width, branch);
                    if (map.groups == 0) return List{};
                    const mapping = self.work.refs[map.mapping..][0..span];
                    if (!condition_labels) {
                        for (mapping) |*record| if (record.* != absent) {
                            record.* = @intCast((record.* - map.first_record) / record_width);
                        };
                    }
                    index.* = mapping;
                    low.* = bounds.low;
                }
                if (pivot_axis) |axis| return self.runDimensionPivot(p, outer, table, axis, &pivot, roots, maps, indexes, lows);
                const product = @mulWithOverflow(maps[0].groups, maps[1].groups);
                if (product[1] != 0) return null;
                const groups = product[0];
                const reservation = @as(usize, p.key_count) + p.agg_count + p.width + 1 +
                    ((@as(usize, p.agg_count) + 1) * @sizeOf(i64) + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell);
                if (groups > (self.work.cell_high - self.work.cell_low) / reservation or
                    groups > (self.work.ref_high - self.work.ref_low) / 4) return null;
                const bytes = groups * (@as(usize, p.agg_count) + 1) * @sizeOf(i64);
                const at = try self.cells((bytes + @sizeOf(V.Cell) - 1) / @sizeOf(V.Cell));
                const keys = [2]S.ScanColumn{ S.scanColumn(table, roots[0]), S.scanColumn(table, roots[1]) };
                const gate = if (residual_count == 0) SparseDimension.choose(keys, lows, indexes) else null;
                var measure_columns: [config.columns]S.ScanColumn = undefined;
                var measure_count: usize = 0;
                var sparse_measures: [config.columns]SparseMeasure = undefined;
                var sparse_count: usize = 0;
                if (gate != null or residual_count != 0) {
                    var column_offsets: [config.columns]?usize = @splat(null);
                    for (channels[0..p.agg_count], 1..) |channel, at_channel| {
                        if (channel.kind == .count) continue;
                        for ([_]u16{ channel.column, channel.subtract }) |column| {
                            if (column == none or column_offsets[column] != null) continue;
                            column_offsets[column] = measure_count;
                            measure_columns[measure_count] = S.scanColumn(table, column);
                            measure_count += 1;
                        }
                        sparse_measures[sparse_count] = .{
                            .kind = channel.kind, .offset = at_channel * groups, .value = column_offsets[channel.column].?,
                            .subtract = if (channel.subtract == none) null else column_offsets[channel.subtract].?,
                        };
                        sparse_count += 1;
                    }
                }
                var scan: IndependentFold = .{
                    .keys = keys, .low = lows, .maps = indexes,
                    .groups = groups, .right_groups = maps[1].groups, .channels = channels[0..p.agg_count],
                    .table = table, .main = @ptrCast(&self.work.cells[at]), .lane_bytes = laneStride(bytes),
                    .gate = gate, .fact_filters = residual[0..residual_count], .measure_columns = measure_columns[0..measure_count], .sparse_measures = sparse_measures[0..sparse_count],
                };
                scan.begin(0);
                const totals = scan.lane(0);
                var lanes: usize = 1;
                if (residual_count != 0 or !try self.foldFactSummary(table, roots, root_dimensions, lows, indexes, maps[1].groups, groups, scan.channels, totals)) {
                    const helpers = self.laneHelpersFor(table.scan_high, scan.lane_bytes);
                    scan.shadow = try self.laneStates(helpers, scan.lane_bytes);
                    lanes = try self.runLanes(IndependentFold, &scan, table.scan_high, helpers);
                }
                for (scan.scan_bytes[0..lanes]) |read| self.work.stream_stats.scan_bytes += read;
                for (scan.rejected_blocks[0..lanes]) |rejected| self.work.stream_stats.presence_rejected_blocks += rejected;
                for (1..lanes) |index| {
                    const partial = scan.lane(index);
                    for (totals[0..groups], partial[0..groups]) |*sum, value| sum.* += value;
                    for (scan.channels, 1..) |channel, column| {
                        const offset = column * groups;
                        for (totals[offset..][0..groups], partial[offset..][0..groups]) |*sum, value| {
                            sum.* = IndependentAggregate.merge(channel.kind, sum.*, value);
                        }
                    }
                }
                const group_handles = try self.refs(groups);
                var entries: usize = 0;
                for (totals[0..groups], 0..) |rows, ordinal| {
                    if (rows == 0) continue;
                    try self.session.checkpoint();
                    const lhs = self.work.refs[maps[0].dictionary + ordinal / maps[1].groups];
                    const rhs = self.work.refs[maps[1].dictionary + ordinal % maps[1].groups];
                    const record = try self.cells(@as(usize, p.key_count) + p.agg_count + 1);
                    for (p.keys[0..p.key_count], positions[0..p.key_count], self.work.cells[record..][0..p.key_count]) |id, position, *cell| {
                        const root = stages[self.pool.nodes[id].relation];
                        cell.* = self.work.cells[(if (root == 0) lhs else rhs) + position];
                    }
                    self.work.cells[record + p.key_count + p.agg_count] = .{ .integer = @intCast(ordinal) };
                    self.work.refs[group_handles + entries] = record;
                    entries += 1;
                }
                const records = self.work.refs[group_handles..][0..entries];
                const sort_scratch = try self.refs(entries);
                const sorter: GroupSorter = .{ .query = self, .width = p.key_count };
                if (self.topGroupRows(p) == null) _ = try sort_module.mergeSort(records, self.work.refs[sort_scratch..][0..entries], &sorter);
                var output: List = .{};
                var states: [config.columns]Accumulator = undefined;
                for (records) |record| {
                    const ordinal: usize = @intCast(self.work.cells[record + p.key_count + p.agg_count].integer);
                    for (scan.channels, states[0..p.agg_count], 1..) |channel, *state, column| {
                        const number = totals[column * groups + ordinal];
                        state.* = .{ .count = totals[ordinal], .integer = number, .wide = number,
                            .value = if (channel.kind == .min or channel.kind == .max) .{ .integer = number } else .null_value };
                    }
                    try self.projectGroup(p, record, states[0..p.agg_count], outer, &output);
                }
                self.work.stream_stats.rows += table.scan_high;
                self.work.stream_stats.groups += entries;
                self.work.stream_stats.independent_dimension_plans += 1;
                self.work.stream_stats.independent_sparse_plans += @intFromBool(gate != null);
                return try self.finish(p, output);
            }

            fn tryIndependentDimensionGroups(self: *Query, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table) Error!?List {
                const at = self.mark();
                const stats = self.work.stream_stats;
                const result = self.independentDimensionGroups(p, outer, table) catch |err| blk: {
                    if (err != error.WorkspaceCapacity) return err;
                    break :blk null;
                };
                if (result == null) {
                    self.release(at);
                    self.work.stream_stats = stats;
                }
                return result;
            }

            fn tryDimensionGroup(self: *Query, comptime mode: DimensionGroupMode, p: *const B.Plan, outer: ?*const E.Context, table: *const S.Table) Error!?List {
                const at = self.mark();
                const stats = self.work.stream_stats;
                return self.dimensionGroup(mode, p, outer, table) catch |err| {
                    if (err != error.WorkspaceCapacity) return err;
                    self.release(at);
                    self.work.stream_stats = stats;
                    return null;
                };
            }

            /// Aggregate states and projections remain private until the
            /// ordinary query publication step succeeds.
            fn streamGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context, complete_filter: []const CompactPredicate) Error!List {
                const table = &self.tables[p.sources[0].table.?];
                if (complete_filter.len == 0) if (try self.filteredSummary(p, outer, table)) |rows| return rows;
                const compact_scan = complete_filter.len == 0 and S.hasCompactScan(table);
                const outer_stream = outerStream(p);
                if (compact_scan and !outer_stream) {
                    if(comptime config.dimension_distinct_groups and S.compact_enabled) {
                        const at=self.mark();const stats=self.work.stream_stats;
                        if(self.dimensionDistinctGroup(p,outer,table)) |result| {if(result) |rows| return rows;} else |err| {
                            if(err!=error.WorkspaceCapacity) return err;
                            self.release(at);self.work.stream_stats=stats;
                        }
                    }
                    if(comptime config.dimension_group_ids and S.compact_enabled) {
                        if (comptime config.relations >= 3) if (try self.tryIndependentDimensionGroups(p, outer, table)) |rows| return rows;
                        if (try self.tryDimensionGroup(.numeric, p, outer, table)) |rows| return rows;
                        if (try self.tryDimensionGroup(.date_format, p, outer, table)) |rows| return rows;
                    }
                   if(comptime config.factorized_aggregates and S.compact_enabled and config.relations>=2) if(try self.factorGroup(p,outer,table,false)) |rows| return rows;
                }
                const distinct=self.distinctLayout(p) orelse return error.WorkspaceCapacity;
                var ctx = self.context(outer);
                var out: List = .{};
                if (comptime config.summary_groups != 0) {
                    if (complete_filter.len == 0 and p.key_count == 1 and self.summaryEligible(p, table)) {
                        const key = &self.pool.nodes[p.keys[0]];
                        if (key.kind == .column and key.level == 0 and key.relation == 0 and S.summaryKeyType(table.columns[key.column].data_type)) {
                            const rollup = &table.rollups[key.column];
                            if (rollup.valid) return self.rollupGroup(p, outer, table, rollup);
                        }
                    }
                }
                if (compact_scan) {
                    if(p.source_count==1) if(try self.wideDenseGroup(p,outer,table)) |rows| return rows;
                    if (p.source_count==1 and (p.key_count != 0 or !self.summaryEligible(p, table))) {
                        if (try self.compactGroup(p, outer, table)) |rows| return rows;
                    }
                    if(comptime config.typed_grouped_aggregates) if(p.source_count==1) if(try self.typedMultiGroup(p,outer,table)) |rows| return rows;
                }
                // WHERE is judged on the complete row of an outer join.
                const early=!outer_stream and p.source_count>1 and self.earlyAvailable(p.where,p.source_count-1) and self.prefixJoinsSafe(p);
                var cursor:StreamCursor=.{.complete_filter=complete_filter};
                self.prepareStreamCursor(p,&cursor,early);
                if (p.key_count == 0) {
                    var states: [config.columns]Accumulator = undefined;
                    for (states[0..p.agg_count]) |*state| state.* = .{};
                    var bitmap_at:u32=0;
                    if(distinct.active) {
                        bitmap_at=try self.cells(distinct.cells);
                        @memset(self.distinctWords(bitmap_at,distinct.words),0);
                        self.work.stream_stats.distinct_bitmap_bytes+=distinct.words*8;
                    }
                    if (complete_filter.len == 0 and self.summaryEligible(p, table)) {
                        try self.addSummaryStates(p, &table.summary.columns, table.summary.rows, states[0..p.agg_count]);
                        self.work.stream_stats.summary_rows += @intCast(table.summary.rows);
                        self.work.stream_stats.summary_plans += 1;
                    } else {
                        while(try self.nextStreamTuple(p,&ctx,&cursor,early,false)) {
                            if(distinct.active) try self.addDistinctAggregates(p,&ctx,states[0..p.agg_count],&distinct,self.distinctWords(bitmap_at,distinct.words))
                            else try self.addAggregates(p,&ctx,states[0..p.agg_count]);
                        }
                    }
                    const at = try self.cells(p.agg_count);
                    try self.projectGroup(p, at, states[0..p.agg_count], outer, &out);
                    self.work.stream_stats.groups += 1;
                    self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, p.agg_count+distinct.cells);
                    return self.finish(p, out);
                }

                const state_cells = accumulatorCells(p.agg_count);
                const ordinary_cells=p.key_count+p.agg_count+state_cells;
                if(distinct.cells>self.work.cell_high-self.work.cell_low or ordinary_cells>self.work.cell_high-self.work.cell_low-distinct.cells) return error.WorkspaceCapacity;
                const record_cells = ordinary_cells+distinct.cells;
                // Leave room for projection as well as group state. Ref budget
                // covers rounded buckets, tickets, group sorting and final sort.
                const cell_budget = self.work.cell_high - self.work.cell_low;
                const ref_budget = self.work.ref_high - self.work.ref_low;
                const capacity = @min(cell_budget / (record_cells + p.width), ref_budget / 8);
                var slots: usize = 2;
                while (slots < capacity * 2) slots *= 2;
                if(complete_filter.len==0 and !distinct.active and p.source_count==1) if (self.denseDomain(p, table, slots)) |domain| return self.denseGroup(p, outer, table, domain, capacity, record_cells);
                var buckets: u32 = undefined;
                var tickets: u32 = undefined;
                var groups: usize = 0;
                var computed_keys: [config.columns]V.Cell = undefined;
                var keys: [config.columns]*const V.Cell = undefined;
                var date_memo: DateKeyMemo = .{};
                var date_column: ?*const ast.Node = null;
                var date_key: usize = 0;
                for (p.keys[0..p.key_count], 0..) |key, column| {
                    if (self.dateKeyMemoColumn(key)) |candidate| {
                        date_column = candidate;
                        date_key = column;
                        date_memo.reset();
                        break;
                    }
                }
                while(try self.nextStreamTuple(p,&ctx,&cursor,early,false)) {
                    if (groups == 0) {
                        if (capacity == 0) return error.WorkspaceCapacity;
                        buckets = try self.refs(slots);
                        @memset(self.work.refs[buckets..][0..slots], absent);
                        tickets = try self.refs(capacity);
                    }
                    var code: usize = 2166136261;
                    for (p.keys[0..p.key_count], 0..) |key, column| {
                        if (column == date_key and date_column != null) {
                            if (try date_memo.input(&ctx, key, date_column.?, &computed_keys[column])) {
                                self.work.stream_stats.date_key_memo_hits += 1;
                            } else {
                                self.work.stream_stats.date_key_memo_misses += 1;
                            }
                            keys[column] = &computed_keys[column];
                        } else keys[column] = try self.streamInput(&ctx, key, &computed_keys[column]);
                        // V.hash deliberately rejects NULL (PK users exclude it).
                        const hash: usize = if (keys[column].* == .null_value) 0x9e3779b9 else V.hash(keys[column]);
                        code = (code ^ hash) *% 16777619;
                    }
                    var bucket = code & (slots - 1);
                    var at: u32 = undefined;
                    while (true) {
                        try self.session.checkpoint();
                        self.work.stream_stats.probes += 1;
                        const found = self.work.refs[buckets + bucket];
                        if (found == absent) {
                            if (groups == capacity) return error.WorkspaceCapacity;
                            at = try self.cells(record_cells);
                            for (keys[0..p.key_count], 0..) |key, column| self.work.cells[at + column] = key.*;
                            for (self.accumulators(at + @as(u32, @intCast(p.key_count + p.agg_count)), p.agg_count)) |*state| state.* = .{};
                            if(distinct.active) {
                                @memset(self.distinctWords(at+@as(u32,@intCast(ordinary_cells)),distinct.words),0);
                                self.work.stream_stats.distinct_bitmap_bytes+=distinct.words*8;
                            }
                            self.work.refs[tickets + groups] = at;
                            self.work.refs[buckets + bucket] = at;
                            groups += 1;
                            break;
                        }
                        var equal = true;
                        for (keys[0..p.key_count], 0..) |key, column| {
                            if (V.compare(key, &self.work.cells[found + column]) != 0) { equal = false; break; }
                        }
                        if (equal) { at = found; break; }
                        bucket = (bucket + 1) & (slots - 1);
                    }
                    const states=self.accumulators(at+@as(u32,@intCast(p.key_count+p.agg_count)),p.agg_count);
                    if(distinct.active) try self.addDistinctAggregates(p,&ctx,states,&distinct,self.distinctWords(at+@as(u32,@intCast(ordinary_cells)),distinct.words))
                    else try self.addAggregates(p,&ctx,states);
                }
                if (groups == 0) return self.finish(p, out);
                // Preserve the previous key-sorted group order, including NULLs;
                // sorting touches G handles, never N input ordinals or Cells.
                const scratch = try self.refs(groups);
                const sorter: GroupSorter = .{ .query = self, .width = p.key_count };
                if (self.topGroupRows(p) == null) _ = try sort_module.mergeSort(self.work.refs[tickets..][0..groups], self.work.refs[scratch..][0..groups], &sorter);
                for (self.work.refs[tickets..][0..groups]) |at| {
                    try self.projectGroup(p, at, self.accumulators(at + @as(u32, @intCast(p.key_count + p.agg_count)), p.agg_count), outer, &out);
                }
                self.work.stream_stats.groups += groups;
                self.work.stream_stats.scratch_cells = @max(self.work.stream_stats.scratch_cells, groups * record_cells);
                self.work.stream_stats.scratch_refs = @max(self.work.stream_stats.scratch_refs, slots + capacity + groups);
                return self.finish(p, out);
            }

            fn infinite(x: f64) bool {
                return x == x and x - x != 0;
            }

            fn accumulate(self: *Query, agg: *const B.Agg, acc: *Accumulator, input: *const V.Cell) Error!void {
                acc.count += 1;
                switch (agg.kind) {
                    .count, .count_star => {},
                    .sum, .avg => {
                        if (agg.arg_ty == .mysql_bigint_unsigned) {
                            if (agg.kind != .sum or input.* != .numeric) return error.TypeMismatch;
                            const magnitude = types.mysqlUnsignedValue(&input.numeric) orelse return error.TypeMismatch;
                            // i64.max rows times u64.max fits a signed i128.
                            acc.wide += @as(i128, magnitude);
                            return;
                        }
                        if (value_module.integral(agg.arg_ty)) {
                            if (agg.kind == .sum and agg.ty == .int8) {
                                const sum = @addWithOverflow(acc.integer, input.integer);
                                if (sum[1] != 0) return error.IntegerOverflow;
                                acc.integer = sum[0];
                            } else acc.wide += input.integer;
                            return;
                        }
                        if (agg.kind == .avg and (agg.arg_ty == .float4 or agg.arg_ty == .float8)) {
                            // float8_accum (Youngs-Cramer): finite inputs whose
                            // Sx or Sxx overflows raise 22003, as PostgreSQL.
                            const x: f64 = if (input.* == .float4) input.float4 else input.float8;
                            const n: f64 = @floatFromInt(acc.count);
                            const previous = acc.sx;
                            acc.sx += x;
                            if (acc.count > 1) {
                                const tmp = x * n - acc.sx;
                                acc.sxx += tmp * tmp / (n * (n - 1));
                                if (infinite(acc.sx) or infinite(acc.sxx)) {
                                    if (!infinite(previous) and !infinite(x)) return error.NumericValueOutOfRange;
                                    acc.sxx = acc.sx - acc.sx;
                                }
                            }
                            return;
                        }
                        const item = input.*;
                        acc.value = if (acc.value == .null_value) item else try Io.arithmetic(.add, &acc.value, &item, if (agg.kind == .avg) agg.ty else agg.arg_ty, self.session);
                    },
                    .min, .max => {
                        if (acc.value == .null_value) {
                            acc.value = input.*;
                        } else {
                            // No determinable collation (B11 wave 6): 42P22.
                            if (agg.indeterminate) return error.IndeterminateCollation;
                            const order = V.compare(input, &acc.value);
                            if ((agg.kind == .min and order < 0) or (agg.kind == .max and order > 0)) acc.value = input.*;
                        }
                    },
                    // any_value keeps the first non-null input.
                    .any_value => if (acc.value == .null_value) {
                        acc.value = input.*;
                    },
                    .bool_and => acc.flag = (acc.flag orelse true) and input.boolean,
                    .bool_or => acc.flag = (acc.flag orelse false) or input.boolean,
                    .bit_and, .bit_or, .bit_xor => {
                        if (acc.flag == null) {
                            acc.integer = input.integer;
                            acc.flag = true;
                        } else acc.integer = switch (agg.kind) {
                            .bit_and => acc.integer & input.integer,
                            .bit_or => acc.integer | input.integer,
                            else => acc.integer ^ input.integer,
                        };
                    },
                    .stddev_pop, .stddev_samp, .var_pop, .var_samp => switch (input.*) {
                        .integer => |x| {
                            acc.wide += x;
                            if (acc.value != .numeric) acc.value = .{ .numeric = .{} };
                            const square = Io.Numerics.fromInt(x);
                            const squared = try Io.Numerics.mul(&square, &square);
                            acc.value.numeric = try Io.Numerics.add(&acc.value.numeric, &squared);
                        },
                        .float4, .float8 => try aggregate_stats.accumulateOne(acc.count - 1, if (input.* == .float4) input.float4 else input.float8, &acc.sx, &acc.sxx),
                        .numeric => |*x| {
                            if (comptime !packed_sums) {
                                return error.WorkspaceCapacity;
                            } else if (x.special != .finite) {
                                acc.flag = true;
                            } else {
                                var sums = numericSums(acc);
                                sums[0] = try Io.Numerics.add(&sums[0], x);
                                const squared = try Io.Numerics.mul(x, x);
                                sums[1] = try Io.Numerics.add(&sums[1], &squared);
                                storeNumericSums(acc, &sums);
                            }
                        },
                        else => unreachable,
                    },
                    .regr_count => {},
                    // Collecting aggregates have no fixed-size transition
                    // state: other operators reject them (B11, 0A000).
                    .array_agg, .string_agg, .json_agg, .jsonb_agg, .json_object_agg, .jsonb_object_agg,
                    .percentile_cont, .percentile_disc, .mode, .hypothetical_rank, .hypothetical_dense_rank, .hypothetical_percent_rank, .hypothetical_cume_dist, .range_agg, .range_intersect_agg, .xmlagg => return error.UnsupportedStatement,
                    .corr, .covar_pop, .covar_samp, .regr_sxx, .regr_syy, .regr_sxy, .regr_avgx, .regr_avgy, .regr_slope, .regr_intercept, .regr_r2 => {
                        if (comptime config.text_bytes < 16) {
                            return error.WorkspaceCapacity;
                        } else {
                            const bytes = &input.text.bytes;
                            // Read back through u64 (see the writer in expr.sig).
                            var y_bits: u64 = 0;
                            var x_bits: u64 = 0;
                            for (0..8) |i| {
                                y_bits |= @as(u64, bytes[i]) << @intCast(i * 8);
                                x_bits |= @as(u64, bytes[8 + i]) << @intCast(i * 8);
                            }
                            const y: f64 = @bitCast(y_bits);
                            const x: f64 = @bitCast(x_bits);
                            const pair = sumsYY(acc);
                            try aggregate_stats.accumulatePair(acc.count - 1, y, x, .{ .sx = &acc.sx, .sxx = &acc.sxx, .sy = sumY(acc), .syy = &pair[0], .sxy = &pair[1] });
                        }
                    },
                    .none => unreachable,
                }
            }

            fn numericOf(self: *Query, value: i128) Error!V.Cell {
                if (comptime config.numeric_digits >= 39) {
                    // |i128| < 10^39 always fits: build what numeric_in would
                    // parse from the decimal text (scale 0, no negative zero)
                    // without formatting and reparsing every group's sum.
                    var number: numeric_module.Numeric = .{ .negative = value < 0 };
                    number.setCoef(@abs(value));
                    return .{ .numeric = number };
                }
                var digits: [48]u8 = undefined;
                var index: usize = digits.len;
                var magnitude: u128 = if (value < 0) @intCast(-value) else @intCast(value);
                while (true) {
                    index -= 1;
                    digits[index] = @intCast('0' + magnitude % 10);
                    magnitude /= 10;
                    if (magnitude == 0) break;
                }
                if (value < 0) {
                    index -= 1;
                    digits[index] = '-';
                }
                return Io.parse(.numeric, -1, digits[index..], self.session);
            }

            /// JSON_ARRAYAGG / JSON_OBJECTAGG RETURNING a string type: the
            /// json text, length-checked like an assignment (22001); bytea
            /// takes its UTF-8 bytes.
            fn jsonReturning(self: *Query, cell: V.Cell, agg: *const B.Agg) Error!V.Cell {
                if (cell == .null_value or agg.ty == .json or agg.ty == .jsonb) return cell;
                if (agg.ty == .bytea) return .{ .bytea = cell.text };
                const converted = try Io.cast(cell, .json, agg.ty, -1, self.session);
                return Io.applyTypmod(converted, agg.ty, agg.typmod);
            }

            fn finishAggregate(self: *Query, agg: *const B.Agg, acc: *const Accumulator) Error!V.Cell {
                if (ast.collectingAggregate(agg.kind)) return error.UnsupportedStatement;
                switch (agg.kind) {
                    .count, .count_star, .regr_count => return .{ .integer = acc.count },
                    .bool_and, .bool_or => return if (acc.flag) |flag| .{ .boolean = flag } else .null_value,
                    .bit_and, .bit_or, .bit_xor => return if (acc.flag != null) .{ .integer = acc.integer } else .null_value,
                    .stddev_pop, .stddev_samp, .var_pop, .var_samp => {
                        const kind: aggregate_stats.Variance = switch (agg.kind) {
                            .stddev_pop => .stddev_pop,
                            .stddev_samp => .stddev_samp,
                            .var_pop => .var_pop,
                            else => .var_samp,
                        };
                        if (agg.ty == .float8) return if (aggregate_stats.varianceFloat(kind, acc.count, acc.sxx)) |result| .{ .float8 = result } else .null_value;
                        var sum: numeric_module.Numeric = .{};
                        var square: numeric_module.Numeric = .{};
                        var special = false;
                        if (value_module.integral(agg.arg_ty)) {
                            sum = (try self.numericOf(acc.wide)).numeric;
                            if (acc.value == .numeric) square = acc.value.numeric;
                        } else {
                            const sums = numericSums(acc);
                            sum = sums[0];
                            square = sums[1];
                            special = acc.flag != null;
                        }
                        const result = try aggregate_stats.varianceNumeric(config.numeric_digits, kind, acc.count, &sum, &square, special);
                        return if (result) |number| .{ .numeric = number } else .null_value;
                    },
                    .corr, .covar_pop, .covar_samp, .regr_sxx, .regr_syy, .regr_sxy, .regr_avgx, .regr_avgy, .regr_slope, .regr_intercept, .regr_r2 => {
                        const kind: aggregate_stats.Regression = switch (agg.kind) {
                            .corr => .corr,
                            .covar_pop => .covar_pop,
                            .covar_samp => .covar_samp,
                            .regr_sxx => .regr_sxx,
                            .regr_syy => .regr_syy,
                            .regr_sxy => .regr_sxy,
                            .regr_avgx => .regr_avgx,
                            .regr_avgy => .regr_avgy,
                            .regr_slope => .regr_slope,
                            .regr_intercept => .regr_intercept,
                            else => .regr_r2,
                        };
                        var state = acc.*;
                        const pair = sumsYY(&state);
                        return if (aggregate_stats.regression(kind, acc.count, acc.sx, acc.sxx, sumY(&state).*, pair[0], pair[1])) |result| .{ .float8 = result } else .null_value;
                    },
                    .min, .max, .any_value => return acc.value,
                    else => {},
                }
                if (acc.count == 0) return .null_value;
                if (agg.kind == .sum and agg.arg_ty == .mysql_bigint_unsigned)
                    return self.numericOf(acc.wide);
                if (value_module.integral(agg.arg_ty)) {
                    if (agg.kind == .sum and agg.ty == .int8) return .{ .integer = acc.integer };
                    const total = try self.numericOf(acc.wide);
                    if (agg.kind == .sum) return total;
                    const count = try self.numericOf(acc.count);
                    return Io.arithmetic(.div, &total, &count, .numeric, self.session);
                }
                if (agg.kind == .sum) return acc.value;
                if (agg.ty == .interval) return .{ .interval = try aggregate_stats.intervalDivide(acc.value.interval, @floatFromInt(acc.count)) };
                if (agg.ty == .float8) return .{ .float8 = acc.sx / @as(f64, @floatFromInt(acc.count)) };
                const count = try self.numericOf(acc.count);
                return Io.arithmetic(.div, &acc.value, &count, agg.ty, self.session);
            }

            /// An aggregate over its argument with ORDER BY keys or several
            /// arguments (an aggregate_input node, B11).
            fn inputNode(self: *const Query, id: u16) bool {
                if (id == none) return false;
                const n = &self.pool.nodes[id];
                return n.kind == .function and n.func == .aggregate_input;
            }

            /// Plans with an aggregate that needs its whole sorted input run
            /// only on the sorted grouping operator (group / aggregate).
            fn collectingPlan(self: *const Query, p: *const B.Plan) bool {
                for (p.aggs[0..p.agg_count]) |agg| if (ast.collectingAggregate(agg.kind) or self.inputNode(agg.arg)) return true;
                return false;
            }

            /// One group of a collecting aggregate (B11 json-agg lane): each
            /// input row's values and sort keys are materialized (direct
            /// arguments of an ordered-set aggregate are evaluated once, at
            /// the group's first row), rows the aggregate ignores are
            /// dropped, the rest sorted (stable merge sort) by the keys,
            /// DISTINCT runs collapsed, and the fold runs in order.
            fn collectAggregate(self: *Query, p: *const B.Plan, agg: *const B.Agg, tuples: Tuples, order: u32, first: usize, end: usize, outer: ?*const E.Context) Error!V.Cell {
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                const at = self.mark();
                defer self.release(at);
                // Up to 24 values (a hypothetical-set aggregate's direct
                // arguments) and 24 keys (the binder's bounds; RB-31).
                var members: [48]u16 = undefined;
                var layout: ast.AggregateInput = .{};
                if (self.inputNode(agg.arg)) {
                    const input = &self.pool.nodes[agg.arg];
                    layout = ast.AggregateInput.decode(input.integer);
                    var item = input.b;
                    for (0..layout.values + layout.keys) |index| {
                        if (item == none or index == members.len) return error.UnsupportedStatement;
                        members[index] = item;
                        item = self.pool.nodes[item].next;
                    }
                } else members[0] = agg.arg;
                const ordered_set = ast.orderedSetAggregate(agg.kind);
                const direct = if (ordered_set) layout.values else 0;
                const width = layout.values + layout.keys - direct;
                const key_base = if (ordered_set) 0 else layout.values;
                var direct_values: [24]V.Cell = undefined;
                if (ordered_set) {
                    if (first < end) self.setTuple(p, &ctx, &tuple_rows, tuples, self.work.refs[order + first]);
                    for (members[0..direct], 0..) |id, index| direct_values[index] = try E.eval(&ctx, id);
                }
                const C = collect_module.Collect(config);
                const hypothetical = @intFromEnum(agg.kind) >= @intFromEnum(ast.Agg.hypothetical_rank);
                var rows: List = .{ .start = @intCast(self.work.ref_low) };
                // Rows that reached the transition (after FILTER): a strict
                // JSON aggregate over only skipped NULLs is [] / {  }.
                var passed: usize = 0;
                for (first..end) |position| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, self.work.refs[order + position]);
                    if (agg.filter != none and (try E.truth(&ctx, agg.filter)) != true) continue;
                    passed += 1;
                    const slot = try self.cells(width);
                    for (members[direct..][0..width], 0..) |id, column| self.work.cells[slot + column] = try E.eval(&ctx, id);
                    const first_cell = &self.work.cells[slot];
                    const skip = switch (agg.kind) {
                        .array_agg => false,
                        // The strict variants (ABSENT ON NULL) skip NULL values.
                        .json_agg, .jsonb_agg => agg.variant & 1 != 0 and first_cell.* == .null_value,
                        .json_object_agg, .jsonb_object_agg => agg.variant & 1 != 0 and first_cell.* != .null_value and self.work.cells[slot + 1] == .null_value,
                        .string_agg, .percentile_cont, .percentile_disc, .mode => first_cell.* == .null_value,
                        .hypothetical_rank, .hypothetical_dense_rank, .hypothetical_percent_rank, .hypothetical_cume_dist => false,
                        // Strict ordinary aggregates skip a NULL argument.
                        else => first_cell.* == .null_value,
                    };
                    if (agg.kind == .json_object_agg or agg.kind == .jsonb_object_agg) {
                        if (first_cell.* == .null_value) return error.NullValueNotAllowed;
                    }
                    if (!skip) try self.push(&rows, slot);
                }
                // Sort keys: the ORDER BY / WITHIN GROUP keys, then (DISTINCT)
                // every value column as a tie-breaker.
                var sort_keys: [28]B.SortKey = undefined;
                var sort_count: usize = 0;
                for (0..layout.keys) |index| {
                    sort_keys[sort_count] = .{ .column = @intCast(key_base + index), .descending = (layout.descending >> @intCast(index)) & 1 != 0, .nulls_first = (layout.nulls_first >> @intCast(index)) & 1 != 0 };
                    sort_count += 1;
                }
                if (agg.distinct) for (0..layout.values) |index| {
                    sort_keys[sort_count] = .{ .column = @intCast(index), .descending = false, .nulls_first = config.nulls_first_ascending };
                    sort_count += 1;
                };
                if (rows.count > 1 and sort_count != 0) {
                    const scratch = try self.refs(rows.count);
                    const sorter: RowSorter = .{ .query = self, .keys = &sort_keys, .key_count = sort_count };
                    _ = try sort_module.mergeSort(self.handles(rows), self.work.refs[scratch..][0..rows.count], &sorter);
                }
                if (agg.distinct and rows.count > 1) {
                    const items = self.handles(rows);
                    var kept: u32 = 1;
                    for (1..items.len) |index| {
                        var same = true;
                        for (0..layout.values) |column| {
                            const x = &self.work.cells[items[index] + column];
                            const y = &self.work.cells[items[kept - 1] + column];
                            const x_null = x.* == .null_value;
                            const y_null = y.* == .null_value;
                            if (x_null != y_null or (!x_null and V.compare(x, y) != 0)) {
                                same = false;
                                break;
                            }
                        }
                        if (same) continue;
                        items[kept] = items[index];
                        kept += 1;
                    }
                    rows.count = kept;
                }
                const sorted: C.Rows = .{ .cells = self.work.cells[0..], .handles = self.handles(rows) };
                const node_ty = struct {
                    fn of(query: *const Query, id: u16) ast.Type {
                        return query.pool.nodes[id].ty;
                    }
                }.of;
                switch (agg.kind) {
                    .array_agg => return C.arrayAgg(sorted, node_ty(self, members[0]), self.session),
                    .string_agg => return C.stringAgg(sorted, agg.ty == .bytea, self.session),
                    .range_agg, .range_intersect_agg => return types_ext_eval.TypesExt(config, E).rangeAggregate(sorted.cells, sorted.handles, agg.kind == .range_agg, agg.ty, self.session),
                    .xmlagg => return types_ext_eval.TypesExt(config, E).xmlAggregate(sorted.cells, sorted.handles, self.session),
                    .json_agg, .jsonb_agg => {
                        if (rows.count == 0 and passed != 0) return self.jsonReturning(try Io.parse(if (agg.kind == .jsonb_agg) .jsonb else .json, -1, "[]", self.session), agg);
                        return self.jsonReturning(try C.jsonAgg(sorted, node_ty(self, members[0]), agg.kind == .jsonb_agg, self.session), agg);
                    },
                    .json_object_agg, .jsonb_object_agg => {
                        if (rows.count == 0 and passed != 0) return self.jsonReturning(try Io.parse(if (agg.kind == .jsonb_object_agg) .jsonb else .json, -1, if (agg.kind == .jsonb_object_agg) "{}" else "{  }", self.session), agg);
                        return self.jsonReturning(try C.objectAgg(sorted, node_ty(self, members[0]), node_ty(self, members[1]), agg.kind == .jsonb_object_agg, agg.variant & 2 != 0, self.session), agg);
                    },
                    .percentile_cont, .percentile_disc => {
                        const percentile = try C.fraction(&direct_values[0]) orelse return .null_value;
                        if (agg.kind == .percentile_disc) return C.percentileDisc(sorted, percentile);
                        return C.percentileCont(sorted, percentile, agg.ty);
                    },
                    .mode => return C.mode(sorted, self.session),
                    .hypothetical_rank, .hypothetical_dense_rank, .hypothetical_percent_rank, .hypothetical_cume_dist => {
                        var keys: [24]C.Key = undefined;
                        for (0..layout.keys) |index| keys[index] = .{ .descending = (layout.descending >> @intCast(index)) & 1 != 0, .nulls_first = (layout.nulls_first >> @intCast(index)) & 1 != 0 };
                        const kind: C.Hypothetical = switch (agg.kind) {
                            .hypothetical_rank => .rank,
                            .hypothetical_dense_rank => .dense_rank,
                            .hypothetical_percent_rank => .percent_rank,
                            else => .cume_dist,
                        };
                        return C.hypotheticalSet(sorted, direct_values[0..direct], keys[0..layout.keys], kind, self.session);
                    },
                    else => {
                        // An ordinary aggregate with ORDER BY: its transition
                        // over the sorted (and DISTINCT) inputs.
                        _ = hypothetical;
                        var acc: Accumulator = .{};
                        for (sorted.handles) |handle| try self.accumulate(agg, &acc, &self.work.cells[handle]);
                        return self.finishAggregate(agg, &acc);
                    },
                }
            }

            fn aggregate(self: *Query, p: *const B.Plan, agg: *const B.Agg, tuples: Tuples, order: u32, first: usize, end: usize, outer: ?*const E.Context) Error!V.Cell {
                if (ast.collectingAggregate(agg.kind) or self.inputNode(agg.arg)) return self.collectAggregate(p, agg, tuples, order, first, end, outer);
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                var acc: Accumulator = .{};
                const at = self.mark();
                defer self.release(at);
                var values: List = .{ .start = @intCast(self.work.ref_low) };
                for (first..end) |position| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, self.work.refs[order + position]);
                    if (agg.filter != none and (try E.truth(&ctx, agg.filter)) != true) continue;
                    if (agg.kind == .count_star) {
                        acc.count += 1;
                        continue;
                    }
                    const input = try E.eval(&ctx, agg.arg);
                    if (input == .null_value) continue;
                    if (agg.distinct) {
                        const cell = try self.cells(1);
                        self.work.cells[cell] = input;
                        try self.push(&values, cell);
                    } else try self.accumulate(agg, &acc, &input);
                }
                if (agg.distinct and values.count != 0) {
                    // Sort-based DISTINCT: sort the values, skip repeats.
                    const scratch = try self.refs(values.count);
                    const sorter: RowSorter = .{ .query = self, .keys = &whole_row, .key_count = 1 };
                    _ = try sort_module.mergeSort(self.handles(values), self.work.refs[scratch..][0..values.count], &sorter);
                    const list = self.handles(values);
                    for (list, 0..) |offset, index| {
                        if (index != 0 and V.compare(&self.work.cells[offset], &self.work.cells[list[index - 1]]) == 0) continue;
                        try self.accumulate(agg, &acc, &self.work.cells[offset]);
                    }
                }
                return self.finishAggregate(agg, &acc);
            }

            const whole_row = [1]B.SortKey{.{ .column = 0, .descending = false, .nulls_first = false }};

            /// Orders materialized rows (cell offsets) by sort keys.
            const RowSorter = struct {
                query: *const Query,
                keys: [*]const B.SortKey,
                key_count: usize,

                pub fn order(self: *const RowSorter, a: u32, b: u32) Error!i8 {
                    try self.query.session.checkpoint();
                    const work = self.query.work;
                    for (self.keys[0..self.key_count]) |key| {
                        const x = &work.cells[a + key.column];
                        const y = &work.cells[b + key.column];
                        const x_null = x.* == .null_value;
                        const y_null = y.* == .null_value;
                        if (x_null or y_null) {
                            if (x_null and y_null) continue;
                            return if (x_null == key.nulls_first) -1 else 1;
                        }
                        const result = V.compare(x, y);
                        if (result != 0) return if (key.descending) -result else result;
                    }
                    return 0;
                }
            };

            fn equalColumns(self: *const Query, a: u32, b: u32, columns: []const u16) bool {
                for (columns) |column| if (V.compare(&self.work.cells[a + column], &self.work.cells[b + column]) != 0) return false;
                return true;
            }

            fn equalPrefix(self: *const Query, a: u32, b: u32, count: usize) bool {
                for (0..count) |column| if (V.compare(&self.work.cells[a + column], &self.work.cells[b + column]) != 0) return false;
                return true;
            }

            fn sortRows(self: *Query, list: List, keys: []const B.SortKey) Error!void {
                if (list.count < 2 or keys.len == 0) return;
                const at = self.mark();
                defer self.release(at);
                const scratch = self.refs(list.count) catch |err| return self.heldBy(.order, err);
                const sorter: RowSorter = .{ .query = self, .keys = keys.ptr, .key_count = keys.len };
                _ = try sort_module.mergeSort(self.handles(list), self.work.refs[scratch..][0..list.count], &sorter);
            }

            fn streamProjectionEligible(self: *const Query, p: *const B.Plan, outer: ?*const E.Context) bool {
                if (outer != null or p.correlated or p.general_join or p.grouped or p.source_count < 2 or
                    p.distinct != .none or p.with_ties or !self.repeatable()) return false;
                for (p.sources[0..p.source_count], 0..) |source, index| {
                    if (source.table == null or source.sample_method != 0) return false;
                    if (index != 0 and (source.join != .inner or source.probe == none)) return false;
                }
                // Interleave join stages only when their predicates cannot
                // fail, except for shared query control checkpoints.
                if (!self.prefixJoinsSafe(p) or !self.availableAtStage(p.where, p.source_count - 1, true)) return false;
                for (p.targets[0..p.width], p.required[0..p.width]) |id, required| {
                    if (!required) continue;
                    const n = self.pool.nodes[id];
                    // The different projection order must not run a
                    // volatile expression or raise an expression error.
                    switch (n.kind) {
                        .column => if (n.level != 0 or n.relation >= p.source_count) return false,
                        .null_literal, .bool_literal, .int_literal => {},
                        else => return false,
                    }
                }
                return true;
            }

            const JoinedTopSorter = struct {
                sorter: RowSorter,
                ordinal_column: usize,

                pub fn order(self: *const JoinedTopSorter, a: u32, b: u32) Error!i8 {
                    const comparison = try self.sorter.order(a, b);
                    if (comparison != 0) return comparison;
                    // Match the materialized stable sort when every SQL
                    // sort key ties, regardless of heap slot reuse.
                    const row_cells = self.sorter.query.work.cells;
                    return V.compare(&row_cells[a + self.ordinal_column], &row_cells[b + self.ordinal_column]);
                }
            };

            /// The heap of a running joined top-N, read before a fact row's
            /// dimension probes (StreamCursor.top).
            const TopGate = struct {
                heap: []const u32,
                kept: *const usize,
                candidate: *const u32,
                ordinal: *const i64,
                sorter: *const JoinedTopSorter,
                /// The first ORDER BY key is a NOT NULL integer column of the
                /// current compact fact projection: whole 64-row blocks are
                /// compared with the heap root before rows are gathered.
                block: bool = false,
                column: u16 = 0,
                target: u16 = 0,
                descending: bool = false,
                /// The only key: a row equal to the root loses (scan order).
                strict: bool = false,
            };

            /// The rows of `mask` (64 slots from `start`) whose first ORDER BY
            /// key is not worse than the heap root's, the root's ties kept
            /// unless that key decides alone.
            fn topBlockMask(self: *Query, table: *const S.Table, start: usize, mask: u64, top: *const TopGate) u64 {
                if (mask == 0 or top.kept.* < top.heap.len) return mask;
                const root = self.work.cells[top.heap[0] + top.target];
                if (root != .integer) return mask;
                const worst = root.integer;
                const column = S.scanColumn(table, top.column);
                var kept = mask;
                var bits = mask;
                while (bits != 0) {
                    const bit = @ctz(bits);
                    bits &= bits - 1;
                    const value = column.get(start + bit);
                    const stays = if (top.descending)
                        (if (top.strict) value > worst else value >= worst)
                    else if (top.strict) value < worst else value <= worst;
                    if (!stays) kept &= ~(@as(u64, 1) << @intCast(bit));
                }
                self.work.stream_stats.late_probe_skips += @popCount(mask) - @popCount(kept);
                return kept;
            }

            /// Whether the joined top-N may compare blocks (TopGate.block).
            fn topBlockEligible(self: *const Query, p: *const B.Plan, cursor: *const StreamCursor, gate: *TopGate) void {
                if (comptime !S.compact_enabled) return;
                if (cursor.columns == null or p.order_count == 0) return;
                const key = p.order[0];
                const node = self.pool.nodes[p.targets[key.column]];
                const table = &self.tables[p.sources[0].table.?];
                if (!value_module.integral(node.ty) or table.columns[node.column].data_type == .date or
                    table.summary.columns[node.column].nonnull != table.summary.rows) return;
                gate.* = .{ .heap = gate.heap, .kept = gate.kept, .candidate = gate.candidate, .ordinal = gate.ordinal, .sorter = gate.sorter,
                    .block = true, .column = node.column, .target = key.column, .descending = key.descending, .strict = p.order_count == 1 };
            }

            /// Every ORDER BY column is a column of the fact row: inner and
            /// outer joins only drop or extend a row, so a row that loses on
            /// those columns loses whatever its dimensions hold.
            fn topGateEligible(self: *const Query, p: *const B.Plan) bool {
                for (p.order[0..p.order_count]) |key| {
                    if (!p.required[key.column]) return false;
                    const node = self.pool.nodes[p.targets[key.column]];
                    if (node.kind != .column or node.level != 0 or node.relation != 0) return false;
                }
                return p.order_count != 0;
            }

            /// Whether the fact row in `ctx` could still enter a full heap
            /// (it takes the next scan ordinal, so a tie loses).
            fn topGateKeep(self: *Query, p: *const B.Plan, ctx: *E.Context, top: *const TopGate) Error!bool {
                if (top.kept.* < top.heap.len) return true;
                const candidate = top.candidate.*;
                self.work.cells[candidate + p.width] = .{ .integer = top.ordinal.* };
                try self.writeOrderColumns(p, ctx, candidate);
                if (try top_n.beats(top.heap, top.kept.*, candidate, top.sorter)) return true;
                self.work.stream_stats.late_probe_skips += 1;
                return false;
            }

            /// The ORDER BY columns of the current tuple's projection only.
            fn writeOrderColumns(self: *Query, p: *const B.Plan, ctx: *E.Context, at: u32) Error!void {
                for (p.order[0..p.order_count]) |key| {
                    const id = p.targets[key.column];
                    self.work.cells[at + key.column] = if (p.required[key.column]) try E.eval(ctx, id) else .null_value;
                }
            }

            /// Keep OFFSET+LIMIT rows and one spare in caller-owned storage.
            /// The existing sorter orders SQL values and all NULL modes.
            fn topJoinedProjection(self: *Query, p: *const B.Plan, ctx: *E.Context, cursor: *StreamCursor, wanted: u64) Error!?List {
                const capacity: usize = @intCast(@min(wanted, @as(u64, @intCast(cursor.high))));
                if (capacity == 0) return List{};
                const stride = p.width + 1;
                if (capacity >= (self.work.cell_high - self.work.cell_low) / stride or
                    capacity > (self.work.ref_high - self.work.ref_low) / 2) return null;
                var candidate = try self.cells((capacity + 1) * stride);
                const heap_start = try self.refs(capacity);
                const sorter: JoinedTopSorter = .{
                    .sorter = .{ .query = self, .keys = &p.order, .key_count = p.order_count },
                    .ordinal_column = p.width,
                };
                const heap = self.work.refs[heap_start..][0..capacity];
                var kept: usize = 0;
                var ordinal: i64 = 0;
                var gate: TopGate = .{ .heap = heap, .kept = &kept, .candidate = &candidate, .ordinal = &ordinal, .sorter = &sorter };
                const saved_top = cursor.top;
                defer cursor.top = saved_top;
                if (self.topGateEligible(p)) {
                    self.topBlockEligible(p, cursor, &gate);
                    cursor.top = &gate;
                }
                while (try self.nextStreamTuple(p, ctx, cursor, true, true)) {
                    self.work.cells[candidate + p.width] = .{ .integer = ordinal };
                    ordinal += 1;
                    const full = kept == capacity;
                    // Late materialisation: once the heap is full, a row
                    // that cannot beat its worst row needs only its ORDER
                    // BY columns (targets here are columns or constants,
                    // so skipping the others changes no result or error).
                    if (full) {
                        try self.writeOrderColumns(p, ctx, candidate);
                        if (!try top_n.beats(heap, kept, candidate, &sorter)) {
                            self.work.stream_stats.late_rejected_rows += 1;
                            continue;
                        }
                    }
                    try self.writeProjection(p, ctx, candidate);
                    const reusable = try sort_module.offerTopKSlot(heap, &kept, candidate, &sorter);
                    candidate = if (full) reusable else candidate + @as(u32, @intCast(stride));
                }
                if (kept > 1) {
                    const at = self.mark();
                    defer self.release(at);
                    const scratch = try self.refs(kept);
                    _ = try sort_module.mergeSort(heap[0..kept], self.work.refs[scratch..][0..kept], &sorter);
                }
                const skip: u32 = @intCast(@min(p.offset, @as(u64, @intCast(kept))));
                self.work.stream_stats.joined_topk_plans += 1;
                return .{ .start = heap_start + skip, .count = @as(u32, @intCast(kept)) - skip };
            }

            fn streamProjection(self: *Query, p: *const B.Plan) Error!List {
                var ctx = self.context(null);
                var cursor: StreamCursor = .{};
                // The admitted WHERE and join expressions can be checked
                // early. Also allow a compact prefix to reject a whole
                // block before the first tuple or dimension probe.
                self.prepareStreamCursor(p, &cursor, false);
                const wanted = p.offset +| p.limit;
                self.work.stream_stats.joined_projection_plans += 1;
                if (p.order_count != 0 and p.limit != 0xffffffffffffffff) {
                    if (try self.topJoinedProjection(p, &ctx, &cursor, wanted)) |rows| return rows;
                }
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                while ((p.order_count != 0 or out.count < wanted) and try self.nextStreamTuple(p, &ctx, &cursor, true, true)) {
                    try self.projectRow(p, &ctx, &out);
                }
                return self.finish(p, out);
            }

            /// ORDER BY, DISTINCT / DISTINCT ON (first row of each run of
            /// equal values, NULLs equal), OFFSET and LIMIT.
            /// Stable order on input positions: equal keys keep input order.
            const StableRowSorter = struct {
                rows: RowSorter,
                handles: [*]const u32,
                pub fn order(self: *const StableRowSorter, a: u32, b: u32) Error!i8 {
                    const result = try self.rows.order(self.handles[a], self.handles[b]);
                    if (result != 0) return result;
                    return if (a < b) -1 else if (a > b) 1 else 0;
                }
            };

            /// ORDER BY ... LIMIT k with k much smaller than the input: keep the
            /// k first rows of the stable order in a heap (one comparison per
            /// rejected row) and sort only those. Same rows, same order as a
            /// full stable sort followed by OFFSET/LIMIT.
            fn topRows(self: *Query, list: *List, keys: []const B.SortKey, wanted: usize) Error!bool {
                if (keys.len == 0 or wanted == 0 or wanted > 256 or list.count <= wanted * 4) return false;
                const at = self.mark();
                defer self.release(at);
                const items = self.handles(list.*);
                const heap = try self.refs(wanted);
                const scratch = try self.refs(wanted);
                const sorter: StableRowSorter = .{ .rows = .{ .query = self, .keys = keys.ptr, .key_count = keys.len }, .handles = items.ptr };
                var used: usize = 0;
                for (0..items.len) |position| try sort_module.offerTopK(self.work.refs[heap..][0..wanted], &used, @intCast(position), &sorter);
                const kept = self.work.refs[heap..][0..used];
                _ = try sort_module.mergeSort(kept, self.work.refs[scratch..][0..used], &sorter);
                // Heap positions name rows; write their handles in order.
                for (kept, 0..) |position, index| self.work.refs[scratch + index] = items[position];
                @memcpy(items[0..used], self.work.refs[scratch..][0..used]);
                list.count = @intCast(used);
                self.work.stream_stats.top_rows += 1;
                return true;
            }

            fn finish(self: *Query, p: *const B.Plan, input: List) Error!List {
                var list = input;
                const rows_wanted = p.offset +| p.limit;
                if (list.heap_spare != absent) try self.sortTopGroups(p, list) else
                if (p.distinct != .none or p.with_ties or !(try self.topRows(&list, p.order[0..p.order_count], if (rows_wanted > 0xffffffff) 0 else @intCast(rows_wanted))))
                    try self.sortRows(list, p.order[0..p.order_count]);
                if (p.distinct != .none and list.count > 1) {
                    const items = self.handles(list);
                    var kept: u32 = 1;
                    for (1..items.len) |index| {
                        const same = if (p.distinct == .all) self.equalPrefix(items[index], items[kept - 1], p.count) else self.equalColumns(items[index], items[kept - 1], p.distinct_on[0..p.distinct_on_count]);
                        if (same) continue;
                        items[kept] = items[index];
                        kept += 1;
                    }
                    list.count = kept;
                }
                const skip: u32 = if (p.offset >= list.count) list.count else @intCast(p.offset);
                list.start += skip;
                list.count -= skip;
                if (p.limit < list.count) list.count = @intCast(p.limit);
                if (p.with_ties and p.ties_limit < list.count) list.count = try self.withTies(p, list);
                return list;
            }

            /// FETCH ... WITH TIES: the first ties_limit rows plus every
            /// following row equal (NULLs equal) to the last one on the
            /// ORDER BY keys.
            fn withTies(self: *Query, p: *const B.Plan, list: List) Error!u32 {
                var kept: u32 = @intCast(p.ties_limit);
                if (kept == 0) return 0;
                const items = self.handles(list);
                const last = items[kept - 1];
                while (kept < list.count) : (kept += 1) {
                    try self.session.checkpoint();
                    const candidate = items[kept];
                    for (p.tie_keys[0..p.tie_key_count]) |key| {
                        if (V.compare(&self.work.cells[candidate + key.column], &self.work.cells[last + key.column]) != 0) return kept;
                    }
                }
                return kept;
            }

            fn rollupRecord(self:*Query,p:*const B.Plan,keys:[]const V.Cell,prefix:usize,buckets:u32,slots:usize,
                tickets:u32,groups:*usize,capacity:usize,record_cells:usize,ordinary_cells:usize,distinct:*const DistinctLayout) Error!u32 {
                var code:usize=2166136261^prefix;const null_value:V.Cell=.null_value;
                for(keys,0..) |*key,column| {
                    const value=if(column<prefix) key else &null_value;
                    const hash:usize=if(value.*==.null_value) 0x9e3779b9 else V.hash(value);
                    code=(code^hash)*%16777619;
                }
                var bucket=code&(slots-1);
                while(true) {
                    try self.session.checkpoint();self.work.stream_stats.probes+=1;
                    const found=self.work.refs[buckets+bucket];
                    if(found==absent) {
                        if(groups.*==capacity) return error.WorkspaceCapacity;
                        const at=try self.cells(record_cells);
                        for(keys,0..) |key,column| self.work.cells[at+column]=if(column<prefix) key else .null_value;
                        self.work.cells[at+p.key_count+p.agg_count]=.{.integer=@intCast(prefix)};
                        for(self.accumulators(at+@as(u32,@intCast(p.key_count+p.agg_count+1)),p.agg_count)) |*state| state.*=.{};
                        if(distinct.active) {
                            @memset(self.distinctWords(at+@as(u32,@intCast(ordinary_cells)),distinct.words),0);
                            self.work.stream_stats.distinct_bitmap_bytes+=distinct.words*8;
                        }
                        self.work.refs[buckets+bucket]=at;self.work.refs[tickets+groups.*]=at;groups.*+=1;return at;
                    }
                    var equal=self.work.cells[found+p.key_count+p.agg_count].integer==@as(i64,@intCast(prefix));
                    if(equal) for(keys[0..prefix],0..) |*key,column| if(V.compare(key,&self.work.cells[found+column])!=0) {equal=false;break;};
                    if(equal) return found;bucket=(bucket+1)&(slots-1);
                }
            }

            fn rollupCanFold(self: *const Query, p: *const B.Plan) bool {
                if (p.key_count < 2 or p.where != none or !self.prefixJoinsSafe(p) or !repeatablePool(self.pool)) return false;
                for (p.keys[0..p.key_count]) |id| {
                    const key = self.pool.nodes[id];
                    if (key.kind != .column or key.level != 0) return false;
                    const table = &self.tables[p.sources[key.relation].table.?];
                    if (!table.columns[key.column].not_null) return false;
                }
                for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                    if (!p.aggregate_required[index]) continue;
                    if (agg.distinct or agg.filter != none) return false;
                    if (agg.kind == .count_star) continue;
                    if (agg.kind != .count and !(value_module.integral(agg.arg_ty) and
                        (agg.kind == .avg or (agg.kind == .sum and agg.ty != .int8)))) return false;
                    const arg = self.pool.nodes[agg.arg];
                    if (arg.kind != .column or arg.level != 0) return false;
                }
                return true;
            }

            /// One input evaluation, independent exact aggregate state at every
            /// prefix. The level tag separates real NULL keys from rolled NULLs.
            /// Hash grouping keeps one accumulator per group: collecting
            /// aggregates and DISTINCT beyond count(DISTINCT integer column)
            /// use the sorted grouping-set path instead (B11 wave 4).
            fn sortedSetsNeeded(self: *const Query, p: *const B.Plan) bool {
                if (self.collectingPlan(p)) return true;
                for (p.aggs[0..p.agg_count], 0..) |agg, index| if (p.aggregate_required[index] and agg.distinct) {
                    if (agg.kind != .count or !value_module.integral(agg.arg_ty)) return true;
                    const argument = self.pool.nodes[agg.arg];
                    if (argument.kind != .column or argument.level != 0 or argument.relation >= p.source_count or p.sources[argument.relation].table == null) return true;
                };
                return false;
            }

            const MaskedKeySorter = struct {
                query: *const Query,
                base: u32,
                width: u32,
                mask: u64,

                pub fn order(self: *const MaskedKeySorter, a: u32, b: u32) Error!i8 {
                    try self.query.session.checkpoint();
                    const work = self.query.work;
                    for (0..self.width) |column| {
                        if ((self.mask >> @intCast(column)) & 1 == 0) continue;
                        const result = V.compare(&work.cells[self.base + a * self.width + column], &work.cells[self.base + b * self.width + column]);
                        if (result != 0) return result;
                    }
                    return 0;
                }
            };

            /// GROUPING SETS / CUBE / ROLLUP by sorting (B11 wave 4): per
            /// set, the input is sorted on the set's keys and every run of
            /// equal keys is one group whose aggregates read its sorted
            /// input like ordinary grouping (array_agg, string_agg, ORDER BY
            /// and DISTINCT inside aggregates). Empty sets always yield a
            /// group. GROUPING() reads the omitted-key mask.
            fn sortedGroupingSets(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                const tuples = try self.join(p, outer);
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                const n = tuples.count;
                const key_width: u32 = @intCast(p.key_count);
                const amount = @mulWithOverflow(@as(usize, n), @as(usize, key_width));
                if (amount[1] != 0) return error.WorkspaceCapacity;
                const keys = try self.cells(amount[0]);
                for (0..n) |index| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    for (p.keys[0..p.key_count], 0..) |key, column| self.work.cells[keys + index * key_width + column] = try E.eval(&ctx, key);
                }
                const order = try self.refs(n);
                const scratch = try self.refs(n);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                const set_total: usize = if (p.grouping_sets != none) blk: {
                    var count: usize = 0;
                    var node_id = p.grouping_sets;
                    while (node_id != none) : (node_id = self.pool.nodes[node_id].next) count += 1;
                    break :blk count;
                } else p.key_count + 1;
                var set_node = p.grouping_sets;
                for (0..set_total) |set| {
                    // Included keys (bit i: key i) and GROUPING()'s mask.
                    var mask: u64 = 0;
                    if (p.grouping_sets != none) {
                        mask = @bitCast(self.pool.nodes[set_node].integer);
                        set_node = self.pool.nodes[set_node].next;
                    } else {
                        const prefix = p.key_count - set;
                        for (0..prefix) |key| mask |= @as(u64, 1) << @intCast(key);
                    }
                    var omitted: u64 = 0;
                    for (0..p.key_count) |key| {
                        if ((mask >> @intCast(key)) & 1 == 0) omitted |= @as(u64, 1) << @intCast(p.key_count - 1 - key);
                    }
                    for (0..n) |index| self.work.refs[order + index] = @intCast(index);
                    if (mask != 0 and n > 1) {
                        const sorter: MaskedKeySorter = .{ .query = self, .base = keys, .width = key_width, .mask = mask };
                        _ = try sort_module.mergeSort(self.work.refs[order..][0..n], self.work.refs[scratch..][0..n], &sorter);
                    }
                    var first: usize = 0;
                    while (first < n or (first == 0 and mask == 0)) {
                        try self.session.checkpoint();
                        var end = first + 1;
                        if (mask == 0) {
                            end = n;
                        } else while (end < n) : (end += 1) {
                            const sorter: MaskedKeySorter = .{ .query = self, .base = keys, .width = key_width, .mask = mask };
                            if (try sorter.order(self.work.refs[order + first], self.work.refs[order + end]) != 0) break;
                        }
                        const group_row = try self.cells(p.key_count + p.agg_count);
                        for (0..p.key_count) |column| {
                            self.work.cells[group_row + column] = if (first < n and (mask >> @intCast(column)) & 1 != 0)
                                self.work.cells[keys + self.work.refs[order + first] * key_width + column]
                            else .null_value;
                        }
                        for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                            self.work.cells[group_row + p.key_count + index] = if (p.aggregate_required[index]) try self.aggregate(p, agg, tuples, order, first, end, outer) else .null_value;
                        }
                        var group_ctx = self.context(outer);
                        group_ctx.tuple[group_relation] = self.row(group_row);
                        group_ctx.grouping_mask = omitted;
                        if (try keep(&group_ctx, p.having, null)) try self.projectRow(p, &group_ctx, &out);
                        first = end;
                        if (mask == 0) break;
                    }
                }
                return self.finish(p, out);
            }

            fn groupingRollup(self:*Query,p:*const B.Plan,outer:?*const E.Context) Error!List {
                if (self.sortedSetsNeeded(p)) return self.sortedGroupingSets(p, outer);
                var scan_plan=p.*;scan_plan.limit=0xffffffffffffffff;scan_plan.offset=0;
                const streamed=streamEligible(&scan_plan);
                var tuples:Tuples=undefined;if(!streamed) tuples=try self.join(p,outer);
                for(p.aggs[0..p.agg_count],0..) |agg,index| if(p.aggregate_required[index] and agg.distinct) {
                    if(agg.kind!=.count or !value_module.integral(agg.arg_ty)) return error.UnsupportedStatement;
                    const argument=self.pool.nodes[agg.arg];
                    if(argument.kind!=.column or argument.level!=0 or argument.relation>=p.source_count or p.sources[argument.relation].table==null) return error.UnsupportedStatement;
                };
                const distinct=self.distinctLayout(p) orelse return error.WorkspaceCapacity;
                const ordinary_cells=p.key_count+p.agg_count+1+accumulatorCells(p.agg_count);
                const record_sum=@addWithOverflow(ordinary_cells,distinct.cells);if(record_sum[1]!=0) return error.WorkspaceCapacity;
                const record_cells=record_sum[0];
                const capacity=@min((self.work.cell_high-self.work.cell_low)/(record_cells+p.width),(self.work.ref_high-self.work.ref_low)/8);
                if(capacity==0) return error.WorkspaceCapacity;
                var slots:usize=2;while(slots<capacity*2) slots*=2;
                const buckets=try self.refs(slots);@memset(self.work.refs[buckets..][0..slots],absent);
                const tickets=try self.refs(capacity);var groups:usize=0;
                var keys:[config.columns]V.Cell=@splat(.null_value);
                const total = try self.rollupRecord(p,keys[0..p.key_count],0,buckets,slots,tickets,&groups,capacity,record_cells,ordinary_cells,&distinct);
                // PK joins admit at most one tuple per fact row. Exact wide
                // sums and counts of these rows can be added in any order.
                const fold = streamed and self.rollupCanFold(p);
                const first_prefix = if (fold) p.key_count else 0;
                var ctx=self.context(outer);var cursor:StreamCursor=.{};var row_index:usize=0;
                const early=streamed and p.source_count>1 and self.earlyAvailable(p.where,p.source_count-1) and self.prefixJoinsSafe(p);
                if(streamed) self.prepareStreamCursor(p,&cursor,early);
                while(true) {
                    if(streamed) {if(!try self.nextStreamTuple(p,&ctx,&cursor,early,false)) break;}
                    else {if(row_index==tuples.count) break;try self.session.checkpoint();self.setTuple(p,&ctx,&cursor.version_rows,tuples,row_index);row_index+=1;}
                    for(p.keys[0..p.key_count],0..) |id,index| keys[index]=try E.eval(&ctx,id);
                    var values:[config.columns]V.Cell=undefined;var allowed:[config.columns]bool=@splat(false);
                    for(p.aggs[0..p.agg_count],0..) |agg,index| {
                        if(!p.aggregate_required[index]) continue;
                        if(agg.filter!=none and try E.truth(&ctx,agg.filter)!=true) continue;
                        if(agg.kind==.count_star){allowed[index]=true;continue;}
                        values[index]=try E.eval(&ctx,agg.arg);allowed[index]=values[index]!=.null_value;
                    }
                    for(first_prefix..p.key_count+1) |prefix| {
                        const at=try self.rollupRecord(p,keys[0..p.key_count],prefix,buckets,slots,tickets,&groups,capacity,record_cells,ordinary_cells,&distinct);
                        const states=self.accumulators(at+@as(u32,@intCast(p.key_count+p.agg_count+1)),p.agg_count);
                        const seen=self.distinctWords(at+@as(u32,@intCast(ordinary_cells)),distinct.words);
                        for(p.aggs[0..p.agg_count],states,0..) |agg,*state,index| {
                            try self.session.checkpoint();if(!allowed[index]) continue;
                            if(agg.kind==.count_star){state.count+=1;continue;}
                            if(agg.distinct) {
                                const domain=distinct.domains[index];const relative=@as(i128,values[index].integer)-domain.base;
                                if(relative<0 or relative>=domain.span) return error.WorkspaceCapacity;
                                const position:usize=@intCast(relative);const bit=@as(u64,1)<<@as(u6,@intCast(position%64));
                                const word=&seen[domain.offset+position/64];if(word.*&bit!=0) continue;word.*|=bit;
                            }
                            try self.accumulate(&agg,state,&values[index]);
                        }
                    }
                }
                if (fold) {
                    // Derive subtotals once per leaf (the first ticket is the
                    // grand total). Reusing the same records keeps the existing
                    // group memory bound. Non-null leaf keys distinguish levels.
                    const leaves = groups - 1;
                    const state_offset: u32 = @intCast(p.key_count + p.agg_count + 1);
                    for (self.work.refs[tickets + 1..][0..leaves]) |leaf| {
                        const leaf_keys = self.work.cells[leaf..][0..p.key_count];
                        const input = self.accumulators(leaf + state_offset, p.agg_count);
                        for (0..p.key_count) |prefix| {
                            const parent = if (prefix == 0) total else try self.rollupRecord(
                                p, leaf_keys, prefix, buckets, slots, tickets, &groups,
                                capacity, record_cells, ordinary_cells, &distinct,
                            );
                            const states = self.accumulators(parent + state_offset, p.agg_count);
                            for (states, input) |*state, *delta| {
                                try self.session.checkpoint();
                                state.count += delta.count;
                                state.wide += delta.wide;
                            }
                        }
                    }
                    self.work.stream_stats.rollup_folded_leaves += leaves;
                }
                if(groups>1) {
                    const scratch=try self.refs(groups);const sorter:GroupSorter=.{.query=self,.width=p.key_count};
                    _=try sort_module.mergeSort(self.work.refs[tickets..][0..groups],self.work.refs[scratch..][0..groups],&sorter);
                }
                var out:List=.{};
                for(self.work.refs[tickets..][0..groups]) |at| {
                    const prefix:usize=@intCast(self.work.cells[at+p.key_count+p.agg_count].integer);
                    const omitted=p.key_count-prefix;
                    const mask:u64=if(omitted==64) ~@as(u64,0) else (@as(u64,1)<<@as(u6,@intCast(omitted)))-1;
                    try self.projectGroupMask(p,at,self.accumulators(at+@as(u32,@intCast(p.key_count+p.agg_count+1)),p.agg_count),outer,&out,mask);
                }
                self.work.stream_stats.groups+=groups;
                self.work.stream_stats.scratch_cells=@max(self.work.stream_stats.scratch_cells,groups*record_cells);
                self.work.stream_stats.scratch_refs=@max(self.work.stream_stats.scratch_refs,slots+capacity+groups);
                return self.finish(p,out);
            }

            /// The group record of grouping set `set` (bit mask `mask` over
            /// the keys) for `keys`; omitted keys are NULL. The set index is
            /// part of the identity, so repeated sets keep separate groups.
            fn groupingSetRecord(self: *Query, p: *const B.Plan, keys: []const V.Cell, set: usize, mask: u64, buckets: u32, slots: usize,
                tickets: u32, groups: *usize, capacity: usize, record_cells: usize, ordinary_cells: usize, distinct: *const DistinctLayout) Error!u32 {
                var code: usize = 2166136261 ^ set;
                const null_value: V.Cell = .null_value;
                for (keys, 0..) |*key, column| {
                    const included = (mask >> @intCast(column)) & 1 != 0;
                    const cell = if (included) key else &null_value;
                    const hash: usize = if (cell.* == .null_value) 0x9e3779b9 else V.hash(cell);
                    code = (code ^ hash) *% 16777619;
                }
                var bucket = code & (slots - 1);
                while (true) {
                    try self.session.checkpoint();
                    self.work.stream_stats.probes += 1;
                    const found = self.work.refs[buckets + bucket];
                    if (found == absent) {
                        if (groups.* == capacity) return error.WorkspaceCapacity;
                        const at = try self.cells(record_cells);
                        for (keys, 0..) |key, column| self.work.cells[at + column] = if ((mask >> @intCast(column)) & 1 != 0) key else .null_value;
                        self.work.cells[at + p.key_count + p.agg_count] = .{ .integer = @intCast(set) };
                        for (self.accumulators(at + @as(u32, @intCast(p.key_count + p.agg_count + 1)), p.agg_count)) |*state| state.* = .{};
                        if (distinct.active) @memset(self.distinctWords(at + @as(u32, @intCast(ordinary_cells)), distinct.words), 0);
                        self.work.refs[buckets + bucket] = at;
                        self.work.refs[tickets + groups.*] = at;
                        groups.* += 1;
                        return at;
                    }
                    var equal = self.work.cells[found + p.key_count + p.agg_count].integer == @as(i64, @intCast(set));
                    if (equal) for (keys, 0..) |*key, column| {
                        if ((mask >> @intCast(column)) & 1 == 0) continue;
                        if (V.compare(key, &self.work.cells[found + column]) != 0) {
                            equal = false;
                            break;
                        }
                    };
                    if (equal) return found;
                    bucket = (bucket + 1) & (slots - 1);
                }
            }

            /// GROUPING SETS / CUBE / composite ROLLUP (B11): one input pass;
            /// every input row updates one group of every set. A set with no
            /// key (`()`) has a group even over no input. GROUPING() reads the
            /// omitted-key mask of the row's set. Bounded by the workspace
            /// (54000) and the execution checkpoints.
            fn groupingSets(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                if (p.key_count > 64) return error.StatementTooComplex;
                if (self.sortedSetsNeeded(p)) return self.sortedGroupingSets(p, outer);
                const tuples = try self.join(p, outer);
                for (p.aggs[0..p.agg_count], 0..) |agg, index| if (p.aggregate_required[index] and agg.distinct) {
                    if (agg.kind != .count or !value_module.integral(agg.arg_ty)) return error.UnsupportedStatement;
                    const argument = self.pool.nodes[agg.arg];
                    if (argument.kind != .column or argument.level != 0 or argument.relation >= p.source_count or p.sources[argument.relation].table == null) return error.UnsupportedStatement;
                };
                const distinct = self.distinctLayout(p) orelse return error.WorkspaceCapacity;
                const ordinary_cells = p.key_count + p.agg_count + 1 + accumulatorCells(p.agg_count);
                const record_sum = @addWithOverflow(ordinary_cells, distinct.cells);
                if (record_sum[1] != 0) return error.WorkspaceCapacity;
                const record_cells = record_sum[0];
                const capacity = @min((self.work.cell_high - self.work.cell_low) / (record_cells + p.width), (self.work.ref_high - self.work.ref_low) / 8);
                if (capacity == 0) return error.WorkspaceCapacity;
                var slots: usize = 2;
                while (slots < capacity * 2) slots *= 2;
                const buckets = try self.refs(slots);
                @memset(self.work.refs[buckets..][0..slots], absent);
                const tickets = try self.refs(capacity);
                var groups: usize = 0;
                var keys: [config.columns]V.Cell = @splat(.null_value);
                // Empty grouping sets yield their group even without input.
                var set_node = p.grouping_sets;
                var set: usize = 0;
                while (set_node != none) : ({
                    set_node = self.pool.nodes[set_node].next;
                    set += 1;
                }) {
                    const mask: u64 = @bitCast(self.pool.nodes[set_node].integer);
                    if (mask == 0) _ = try self.groupingSetRecord(p, keys[0..p.key_count], set, 0, buckets, slots, tickets, &groups, capacity, record_cells, ordinary_cells, &distinct);
                }
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                for (0..tuples.count) |row_index| {
                    try self.session.checkpoint();
                    self.setTuple(p, &ctx, &tuple_rows, tuples, row_index);
                    for (p.keys[0..p.key_count], 0..) |id, index| keys[index] = try E.eval(&ctx, id);
                    var values: [config.columns]V.Cell = undefined;
                    var allowed: [config.columns]bool = @splat(false);
                    for (p.aggs[0..p.agg_count], 0..) |agg, index| {
                        if (!p.aggregate_required[index]) continue;
                        if (agg.filter != none and try E.truth(&ctx, agg.filter) != true) continue;
                        if (agg.kind == .count_star) {
                            allowed[index] = true;
                            continue;
                        }
                        values[index] = try E.eval(&ctx, agg.arg);
                        allowed[index] = values[index] != .null_value;
                    }
                    set_node = p.grouping_sets;
                    set = 0;
                    while (set_node != none) : ({
                        set_node = self.pool.nodes[set_node].next;
                        set += 1;
                    }) {
                        const mask: u64 = @bitCast(self.pool.nodes[set_node].integer);
                        const at = try self.groupingSetRecord(p, keys[0..p.key_count], set, mask, buckets, slots, tickets, &groups, capacity, record_cells, ordinary_cells, &distinct);
                        const states = self.accumulators(at + @as(u32, @intCast(p.key_count + p.agg_count + 1)), p.agg_count);
                        const seen = self.distinctWords(at + @as(u32, @intCast(ordinary_cells)), distinct.words);
                        for (p.aggs[0..p.agg_count], states, 0..) |agg, *state, index| {
                            try self.session.checkpoint();
                            if (!allowed[index]) continue;
                            if (agg.kind == .count_star) {
                                state.count += 1;
                                continue;
                            }
                            if (agg.distinct) {
                                const domain = distinct.domains[index];
                                const relative = @as(i128, values[index].integer) - domain.base;
                                if (relative < 0 or relative >= domain.span) return error.WorkspaceCapacity;
                                const position: usize = @intCast(relative);
                                const bit = @as(u64, 1) << @as(u6, @intCast(position % 64));
                                const word = &seen[domain.offset + position / 64];
                                if (word.* & bit != 0) continue;
                                word.* |= bit;
                            }
                            try self.accumulate(&agg, state, &values[index]);
                        }
                    }
                }
                if (groups > 1) {
                    const scratch = try self.refs(groups);
                    const sorter: GroupSorter = .{ .query = self, .width = p.key_count };
                    _ = try sort_module.mergeSort(self.work.refs[tickets..][0..groups], self.work.refs[scratch..][0..groups], &sorter);
                }
                var out: List = .{};
                for (self.work.refs[tickets..][0..groups]) |at| {
                    const index: usize = @intCast(self.work.cells[at + p.key_count + p.agg_count].integer);
                    var node = p.grouping_sets;
                    for (0..index) |_| node = self.pool.nodes[node].next;
                    const mask: u64 = @bitCast(self.pool.nodes[node].integer);
                    // GROUPING() reads key i at bit key_count-1-i (as ROLLUP).
                    var omitted: u64 = 0;
                    for (0..p.key_count) |key| {
                        if ((mask >> @intCast(key)) & 1 == 0) omitted |= @as(u64, 1) << @intCast(p.key_count - 1 - key);
                    }
                    try self.projectGroupMask(p, at, self.accumulators(at + @as(u32, @intCast(p.key_count + p.agg_count + 1)), p.agg_count), outer, &out, omitted);
                }
                self.work.stream_stats.groups += groups;
                return self.finish(p, out);
            }

            fn windowIncluded(self:*const Query,win:*const B.Window,at:u32) bool {
                if(win.filter_column==none) return true;
                const flag=&self.work.cells[at+win.filter_column];return flag.*==.boolean and flag.boolean;
            }
            fn windowAccumulate(self:*Query,win:*const B.Window,acc:*Accumulator,at:u32,outer:?*const E.Context) Error!void {
                try self.session.checkpoint();
                if(!self.windowIncluded(win,at)) return;
                if(win.deferred_filter!=none) {
                    var ctx=self.context(outer);ctx.tuple[0]=self.row(at);
                    if(try E.truth(&ctx,win.deferred_filter)!=true) return;
                }
                if(win.aggregate.kind==.count_star) {acc.count+=1;return;}
                if(win.deferred_arg!=none) {
                    var ctx=self.context(outer);ctx.tuple[0]=self.row(at);const item=try E.eval(&ctx,win.deferred_arg);
                    if(item!=.null_value) try self.accumulate(&win.aggregate,acc,&item);return;
                }
                const item=&self.work.cells[at+win.argument];
                if(item.*!=.null_value) try self.accumulate(&win.aggregate,acc,item);
            }
            fn windowPeers(self:*const Query,a:u32,b:u32,win:*const B.Window) Error!bool {
                try self.session.checkpoint();
                for(win.order[0..win.order_count]) |key| if(V.compare(&self.work.cells[a+key.column],&self.work.cells[b+key.column])!=0) return false;
                return true;
            }
            fn frameOffset(self:*Query,bound:Ast.FrameBound,outer:?*const E.Context) Error!u64 {
                if(bound.offset==none) return 0;
                var ctx=self.context(outer);const value=try E.eval(&ctx,bound.offset);
                if(value==.null_value) return error.NullWindowFrameOffset;
                if(value.integer<0) return error.InvalidWindowFrameOffset;
                return @intCast(value.integer);
            }
            fn framePosition(kind:Ast.BoundKind,offset:u64,position:usize,first:usize,end:usize,ending:bool) usize {
                var raw:i128=switch(kind){
                    .unbounded_preceding=>first,.unbounded_following=>end,
                    .current_row=>position,.preceding=>@as(i128,position)-offset,.following=>@as(i128,position)+offset,
                };
                if(ending and kind!=.unbounded_preceding and kind!=.unbounded_following) raw+=1;
                // The native SB0 backend supports wide comparisons, while
                // its min/max intrinsics are limited to machine integers.
                if(raw<@as(i128,first)) return first;
                if(raw>@as(i128,end)) return end;
                return @intCast(raw);
            }
            fn frameSelected(index:usize,current:usize,peer_first:usize,peer_end:usize,exclude:Ast.Exclusion) bool {
                return switch(exclude){.no_others=>true,.current_row=>index!=current,.group=>index<peer_first or index>=peer_end,.ties=>index==current or index<peer_first or index>=peer_end};
            }
            fn rangePosition(self:*Query,win:*const B.Window,row_handles:[]const u32,bound:Ast.FrameBound,offset:u64,current:usize,
                first:usize,end:usize,nonnull_first:usize,nonnull_end:usize,peer_first:usize,peer_end:usize,ending:bool) Error!usize {
                switch(bound.kind){.unbounded_preceding=>return first,.unbounded_following=>return end,.current_row=>return if(ending) peer_end else peer_first,else=>{}}
                const key=&self.work.cells[row_handles[current]+win.order[0].column];
                if(key.*==.null_value) return if(ending) peer_end else peer_first;
                const subtract=(bound.kind==.preceding)!=win.order[0].descending;
                const target=@as(i128,key.integer)+(if(subtract) -@as(i128,offset) else @as(i128,offset));
                var left=nonnull_first;var right=nonnull_end;
                while(left<right) {
                    try self.session.checkpoint();self.work.stream_stats.window_range_probes+=1;
                    const middle=left+(right-left)/2;const candidate=@as(i128,self.work.cells[row_handles[middle]+win.order[0].column].integer);
                    const advance=if(win.order[0].descending) (if(ending) candidate>=target else candidate>target) else (if(ending) candidate<=target else candidate<target);
                    if(advance) left=middle+1 else right=middle;
                }
                return left;
            }
            fn prefixRange(prefix:[]const FactorAggregate,first:usize,end:usize) FactorAggregate {
                if(first>=end) return .{};
                return .{.total=prefix[end].total-prefix[first].total,.count=prefix[end].count-prefix[first].count};
            }
            fn frameBest(self:*Query,win:*const B.Window,row_handles:[]const u32,a:u32,b:u32) Error!u32 {
                try self.session.checkpoint();
                if(a==absent) return b;if(b==absent) return a;
                const order=V.compare(&self.work.cells[row_handles[a]+win.argument],&self.work.cells[row_handles[b]+win.argument]);
                if(order==0) return @min(a,b);
                return if((win.aggregate.kind==.min and order<0) or (win.aggregate.kind==.max and order>0)) a else b;
            }
            fn frameTreeRange(self:*Query,win:*const B.Window,row_handles:[]const u32,tree:u32,leaves:usize,first:usize,end:usize) Error!u32 {
                if(first>=end) return absent;
                var left=first+leaves;var right=end+leaves;var best:u32=absent;
                while(left<right) {
                    try self.session.checkpoint();
                    if(left&1!=0){self.work.stream_stats.window_tree_visits+=1;best=try self.frameBest(win,row_handles,best,self.work.refs[tree+left]);left+=1;}
                    if(right&1!=0){right-=1;self.work.stream_stats.window_tree_visits+=1;best=try self.frameBest(win,row_handles,best,self.work.refs[tree+right]);}
                    left/=2;right/=2;
                }
                return best;
            }
            /// Select from at most three surviving intervals; exclusions never
            /// require scanning a frame. NULL values occupy positions normally.
            fn frameValue(self:*Query,win:*const B.Window,row_handles:[]const u32,current:usize,a:usize,b:usize,
                peer_first:usize,peer_end:usize,outer:?*const E.Context) Error!V.Cell {
                var ctx=self.context(outer);ctx.tuple[0]=self.row(row_handles[current]);
                var nth:usize=1;
                if(win.kind==.nth_value) {
                    const n=try E.eval(&ctx,win.offset_arg);
                    if(n==.null_value) return .{.null_value={}};
                    if(n.integer<=0) return error.InvalidArgumentForNthValue;
                    nth=@intCast(n.integer);
                }
                if(a>=b) return .{.null_value={}};
                var starts:[3]usize=undefined;var ends:[3]usize=undefined;var count:usize=0;
                if(win.exclude==.no_others) {starts[0]=a;ends[0]=b;count=1;}
                else {
                    const cut_first=if(win.exclude==.current_row) current else peer_first;
                    const cut_end=if(win.exclude==.current_row) current+1 else peer_end;
                    const left_end=@min(b,cut_first);
                    if(a<left_end){starts[count]=a;ends[count]=left_end;count+=1;}
                    if(win.exclude==.ties and current>=a and current<b){starts[count]=current;ends[count]=current+1;count+=1;}
                    const right_start=@max(a,cut_end);
                    if(right_start<b){starts[count]=right_start;ends[count]=b;count+=1;}
                }
                var target:?usize=null;
                if(win.kind==.last_value) {if(count!=0) target=ends[count-1]-1;}
                else for(0..count) |i| {
                    const len=ends[i]-starts[i];
                    if(nth<=len){target=starts[i]+nth-1;break;}
                    nth-=len;
                }
                if(target) |i| {ctx.tuple[0]=self.row(row_handles[i]);return E.eval(&ctx,win.deferred_arg);}
                return .{.null_value={}};
            }

            /// array_agg / string_agg over the frame rows [a, b) of the
            /// current row (exclusions and FILTER applied; B11 wave 4).
            fn frameCollect(self:*Query,win:*const B.Window,row_handles:[]const u32,current:usize,a:usize,b:usize,
                peer_first:usize,peer_end:usize,outer:?*const E.Context) Error!V.Cell {
                const saved=self.mark();defer self.release(saved);
                const width:usize=if(win.second_arg!=none) 2 else 1;
                var rows:List=.{.start=@intCast(self.work.ref_low)};
                var ctx=self.context(outer);
                if(a<b) for(row_handles[a..b],a..) |at,index| {
                    try self.session.checkpoint();
                    if(!frameSelected(index,current,peer_first,peer_end,win.exclude) or !self.windowIncluded(win,at)) continue;
                    ctx.tuple[0]=self.row(at);
                    if(win.deferred_filter!=none and try E.truth(&ctx,win.deferred_filter)!=true) continue;
                    const slot=try self.cells(width);
                    self.work.cells[slot]=try E.eval(&ctx,win.deferred_arg);
                    if(width==2) self.work.cells[slot+1]=try E.eval(&ctx,win.second_arg);
                    // string_agg skips NULL values; array_agg keeps them.
                    if(win.aggregate.kind==.string_agg and self.work.cells[slot]==.null_value) continue;
                    try self.push(&rows,slot);
                };
                const C=collect_module.Collect(config);
                const sorted:C.Rows=.{.cells=self.work.cells[0..],.handles=self.handles(rows)};
                return switch(win.aggregate.kind) {
                    .array_agg=>C.arrayAgg(sorted,win.aggregate.arg_ty,self.session),
                    .string_agg=>C.stringAgg(sorted,win.aggregate.ty==.bytea,self.session),
                    else=>error.UnsupportedStatement,
                };
            }

            fn boundedWindow(self:*Query,rows:List,win:*const B.Window,start_offset:u64,end_offset:u64,outer:?*const E.Context,demand:u64) Error!void {
                if(rows.count==0) return;
                const row_handles=self.handles(rows);
                const demand_end:usize=if(win.offset_prefix) @intCast(@min(@as(u64,row_handles.len),demand)) else row_handles.len;
                const peer_needed=win.frame!=.rows or win.exclude==.group or win.exclude==.ties;
                const peers=if(peer_needed) try self.refs(@as(usize,rows.count)+1) else 0;
                const eligible=win.deferred_arg==none and win.deferred_filter==none and (win.aggregate.kind==.count or win.aggregate.kind==.count_star or win.aggregate.kind==.bool_and or win.aggregate.kind==.bool_or or
                    ((win.aggregate.kind==.sum or win.aggregate.kind==.avg) and value_module.integral(win.aggregate.arg_ty)));
                var fast=false;
                var prefix:[]FactorAggregate=&.{};
                if(eligible) {
                    const bytes=@mulWithOverflow(@as(usize,rows.count)+1,@sizeOf(FactorAggregate));if(bytes[1]!=0) return error.WorkspaceCapacity;
                    const rounded=@addWithOverflow(bytes[0],@sizeOf(V.Cell)-1);if(rounded[1]!=0) return error.WorkspaceCapacity;
                    if(rounded[0]/@sizeOf(V.Cell)<=self.work.cell_high-self.work.cell_low) {
                        const at=try self.cells(rounded[0]/@sizeOf(V.Cell));
                        const pointer:[*]FactorAggregate=@ptrCast(@alignCast(&self.work.cells[at]));prefix=pointer[0..@as(usize,rows.count)+1];fast=true;
                    }
                }
                var tree:?u32=null;
                if(win.deferred_arg==none and win.deferred_filter==none and (win.aggregate.kind==.min or win.aggregate.kind==.max)) {
                    var leaves:usize=1;while(leaves<rows.count) {const next=@mulWithOverflow(leaves,@as(usize,2));if(next[1]!=0) return error.WorkspaceCapacity;leaves=next[0];}
                    const amount=@mulWithOverflow(leaves,@as(usize,2));if(amount[1]!=0) return error.WorkspaceCapacity;
                    if(amount[0]<=self.work.ref_high-self.work.ref_low) tree=try self.refs(amount[0]);
                }
                var first:usize=0;
                while(first<row_handles.len) {
                    if(first>=demand_end) break;
                    var end=first+1;
                    while(end<row_handles.len){try self.session.checkpoint();if(!self.equalColumns(row_handles[first],row_handles[end],win.partition[0..win.partition_count])) break;end+=1;}
                    var group_count:usize=1;
                    if(peer_needed) {
                        self.work.refs[peers]=@intCast(first);
                        for(first+1..end) |index| if(!try self.windowPeers(row_handles[index-1],row_handles[index],win)) {
                            self.work.refs[peers+group_count]=@intCast(index);group_count+=1;
                        };
                        self.work.refs[peers+group_count]=@intCast(end);
                    }
                    const range_offsets=win.frame==.range and (win.start.offset!=none or win.end.offset!=none);
                    var nonnull_first=first;var nonnull_end=end;
                    if(range_offsets) {
                        if(self.work.cells[row_handles[first]+win.order[0].column]==.null_value) nonnull_first=self.work.refs[peers+1];
                        if(self.work.cells[row_handles[end-1]+win.order[0].column]==.null_value) nonnull_end=self.work.refs[peers+group_count-1];
                    }
                    if(fast) {
                        prefix[0]=.{};
                        for(first..end) |index| {
                            try self.session.checkpoint();const relative=index-first;prefix[relative+1]=prefix[relative];
                            self.work.stream_stats.window_prefix_rows+=1;
                            if(!self.windowIncluded(win,row_handles[index])) continue;
                            if(win.aggregate.kind==.count_star) prefix[relative+1].count+=1
                            else {
                                const item=&self.work.cells[row_handles[index]+win.argument];
                                if(item.*!=.null_value) {
                                    prefix[relative+1].count+=1;
                                    if(win.aggregate.kind==.sum or win.aggregate.kind==.avg) prefix[relative+1].total+=item.integer;
                                    if(win.aggregate.kind==.bool_and or win.aggregate.kind==.bool_or) prefix[relative+1].total+=@intFromBool(item.boolean);
                                }
                            }
                        }
                    }
                    var leaves:usize=1;
                    if(tree) |root| {
                        while(leaves<end-first) leaves*=2;
                        for(0..leaves) |index| {
                            try self.session.checkpoint();
                            self.work.refs[root+leaves+index]=if(index<end-first and self.windowIncluded(win,row_handles[first+index]) and self.work.cells[row_handles[first+index]+win.argument]!=.null_value) @intCast(first+index) else absent;
                        }
                        var node=leaves;
                        while(node>1) {node-=1;self.work.stream_stats.window_tree_builds+=1;self.work.refs[root+node]=try self.frameBest(win,row_handles,self.work.refs[root+node*2],self.work.refs[root+node*2+1]);}
                    }
                    var peer_index:usize=0;
                    for(first..@min(end,demand_end)) |current| {
                        try self.session.checkpoint();
                        self.work.stream_stats.window_frame_rows+=1;
                        if(peer_needed) while(current>=self.work.refs[peers+peer_index+1]) {peer_index+=1;};
                        const peer_first:usize=if(peer_needed) self.work.refs[peers+peer_index] else current;
                        const peer_end:usize=if(peer_needed) self.work.refs[peers+peer_index+1] else current+1;
                        const a=if(win.frame==.rows) framePosition(win.start.kind,start_offset,current,first,end,false) else if(range_offsets)
                            try self.rangePosition(win,row_handles,win.start,start_offset,current,first,end,nonnull_first,nonnull_end,peer_first,peer_end,false) else
                            self.work.refs[peers+framePosition(win.start.kind,start_offset,peer_index,0,group_count,false)];
                        const b=if(win.frame==.rows) framePosition(win.end.kind,end_offset,current,first,end,true) else if(range_offsets)
                            try self.rangePosition(win,row_handles,win.end,end_offset,current,first,end,nonnull_first,nonnull_end,peer_first,peer_end,true) else
                            self.work.refs[peers+framePosition(win.end.kind,end_offset,peer_index,0,group_count,true)];
                        if(win.kind==.first_value or win.kind==.last_value or win.kind==.nth_value) {
                            self.work.cells[row_handles[current]+win.result]=try self.frameValue(win,row_handles,current,a,b,peer_first,peer_end,outer);
                            continue;
                        }
                        if(ast.collectingAggregate(win.aggregate.kind)) {
                            self.work.cells[row_handles[current]+win.result]=try self.frameCollect(win,row_handles,current,a,b,peer_first,peer_end,outer);
                            continue;
                        }
                        var state:Accumulator=.{};
                        if(fast) {
                            var total=prefixRange(prefix,a-first,b-first);
                            if(a<b and win.exclude!=.no_others) {
                                const drop_first=if(win.exclude==.current_row) @max(a,current) else @max(a,peer_first);
                                const drop_end=if(win.exclude==.current_row) @min(b,current+1) else @min(b,peer_end);
                                const drop=prefixRange(prefix,drop_first-first,drop_end-first);
                                total.total-=drop.total;total.count-=drop.count;
                                if(win.exclude==.ties and current>=a and current<b) {
                                    const own=prefixRange(prefix,current-first,current-first+1);total.total+=own.total;total.count+=own.count;
                                }
                            }
                            state.count=total.count;state.wide=total.total;
                            if(win.aggregate.kind==.sum and win.aggregate.ty==.int8) state.integer=@intCast(total.total);
                            if(total.count!=0 and (win.aggregate.kind==.bool_and or win.aggregate.kind==.bool_or)) state.flag=if(win.aggregate.kind==.bool_and) total.total==total.count else total.total!=0;
                        } else if(tree) |root| {
                            var best:u32=absent;
                            if(win.exclude==.no_others) best=try self.frameTreeRange(win,row_handles,root,leaves,a-first,b-first)
                            else if(a<b) {
                                const cut_first=if(win.exclude==.current_row) current else peer_first;
                                const cut_end=if(win.exclude==.current_row) current+1 else peer_end;
                                best=try self.frameTreeRange(win,row_handles,root,leaves,a-first,@min(b,cut_first)-first);
                                best=try self.frameBest(win,row_handles,best,try self.frameTreeRange(win,row_handles,root,leaves,@max(a,cut_end)-first,b-first));
                                if(win.exclude==.ties and current>=a and current<b and self.windowIncluded(win,row_handles[current]) and self.work.cells[row_handles[current]+win.argument]!=.null_value) best=try self.frameBest(win,row_handles,best,@intCast(current));
                            }
                            if(best!=absent){state.count=1;state.value=self.work.cells[row_handles[best]+win.argument];}
                        } else if(a<b) for(row_handles[a..b],a..) |at,index| {
                            try self.session.checkpoint();self.work.stream_stats.window_scalar_visits+=1;
                            if(frameSelected(index,current,peer_first,peer_end,win.exclude)) try self.windowAccumulate(win,&state,at,outer);
                        };
                        self.work.cells[row_handles[current]+win.result]=try self.finishAggregate(&win.aggregate,&state);
                    }
                    first=end;
                }
            }
            fn windowOutput(self:*Query,p:*const B.Plan,rows:List,outer:?*const E.Context) Error!List {
                if(p.distinct!=.none) {
                    const tuples:Tuples=.{.start=rows.start,.count=rows.count,.width=1};
                    return self.finish(p,try self.project(p,tuples,outer));
                }
                var sort_plan=p.*;var mapped=true;
                for(p.order[0..p.order_count],0..) |key,index| {
                    const target=self.pool.nodes[p.targets[key.column]];
                    if(target.kind!=.column or target.relation!=0 or target.level!=0){mapped=false;break;}
                    sort_plan.order[index].column=target.column;
                }
                // Only trivial projections can move across a sort without
                // changing error timing. PG16 and PG18 themselves differ for
                // unselected throwing expressions; retain the eager path.
                for(p.targets[0..p.width],0..) |id,index| {
                    const kind=self.pool.nodes[id].kind;
                    if(p.order_count!=0 and !p.window_late[index] and kind!=.column and kind!=.null_literal and kind!=.bool_literal and kind!=.int_literal and kind!=.text_literal and kind!=.decimal_literal) mapped=false;
                }
                if(mapped) {
                    const selected=try self.finish(&sort_plan,rows);
                    var projection=p.*;projection.order_count=0;projection.offset=0;projection.limit=0xffffffffffffffff;
                    return self.project(&projection,.{.start=selected.start,.count=selected.count,.width=1},outer);
                }
                var late=p.window_late;
                for(p.order[0..p.order_count]) |key| late[key.column]=false;
                var deferred=false;for(late[0..p.width]) |flag| deferred=deferred or flag;
                if(deferred) {
                    // Preserve input handles while sorting projected output.
                    // Contiguous output cells recover each selected input's
                    // ordinal without an extra Cell or per-row mapping array.
                    const amount=@mulWithOverflow(@as(usize,rows.count),p.width);if(amount[1]!=0) return error.WorkspaceCapacity;
                    const base=try self.cells(amount[0]);const inputs=self.handles(rows);
                    var out:List=.{.start=@intCast(self.work.ref_low)};var ctx=self.context(outer);
                    for(inputs,0..) |at,index| {
                        try self.session.checkpoint();ctx.tuple[0]=self.row(at);
                        const target=base+index*p.width;
                        for(p.targets[0..p.width],0..) |id,column| self.work.cells[target+column]=if(late[column]) .{.null_value={}} else try E.eval(&ctx,id);
                        try self.push(&out,@intCast(target));
                    }
                    const selected=try self.finish(p,out);
                    for(self.handles(selected)) |at| {
                        try self.session.checkpoint();const index=(at-base)/p.width;ctx.tuple[0]=self.row(inputs[index]);
                        for(p.targets[0..p.width],0..) |id,column| if(late[column]) {self.work.cells[at+column]=try E.eval(&ctx,id);};
                    }
                    return selected;
                }
                const tuples:Tuples=.{.start=rows.start,.count=rows.count,.width=1};
                return self.finish(p,try self.project(p,tuples,outer));
            }

            fn windowCore(self:*Query,p:*const B.Plan,outer:?*const E.Context) Error!List {
                if(p.limit==0) return .{};
                const rows=try self.run(p.sources[0].plan,outer);
                for(p.windows[0..p.window_count]) |*win| {
                    const scratch_mark=self.mark();defer self.release(scratch_mark);
                    const start_offset=if(win.kind==.aggregate or win.kind==.lag or win.kind==.lead or win.kind==.first_value or win.kind==.last_value or win.kind==.nth_value) try self.frameOffset(win.start,outer) else 0;
                    const end_offset=if(win.kind==.aggregate or win.kind==.lag or win.kind==.lead or win.kind==.first_value or win.kind==.last_value or win.kind==.nth_value) try self.frameOffset(win.end,outer) else 0;
                    var order:[2 * types.projectionColumns(config)]B.SortKey=undefined;var count:usize=0;
                    for(win.partition[0..win.partition_count]) |column| {order[count]=.{.column=column,.descending=false,.nulls_first=false};count+=1;}
                    for(win.order[0..win.order_count]) |key| {order[count]=key;count+=1;}
                    try self.sortRows(rows,order[0..count]);
                    if((win.kind==.aggregate or win.kind==.first_value or win.kind==.last_value or win.kind==.nth_value) and (win.frame==.rows or win.frame==.groups or win.frame==.range)) {
                        try self.boundedWindow(rows,win,start_offset,end_offset,outer,p.offset+|p.limit);continue;
                    }
                    const row_handles=self.handles(rows);var first:usize=0;
                    const demand_end:usize=if(win.offset_prefix) @intCast(@min(@as(u64,row_handles.len),p.offset+|p.limit)) else row_handles.len;
                    while(first<row_handles.len) {
                        if((win.kind==.lag or win.kind==.lead or win.kind==.ntile) and first>=demand_end) break;
                        var end=first+1;
                        while(end<row_handles.len) {
                            try self.session.checkpoint();if(!self.equalColumns(row_handles[first],row_handles[end],win.partition[0..win.partition_count])) break;end+=1;
                        }
                        if(win.kind==.cume_dist) {
                            var begin=first;
                            while(begin<end) {
                                var peer_end=begin+1;
                                while(peer_end<end and try self.windowPeers(row_handles[begin],row_handles[peer_end],win)) : (peer_end+=1) {}
                                const value:f64=@as(f64,@floatFromInt(peer_end-first))/@as(f64,@floatFromInt(end-first));
                                for(row_handles[begin..peer_end]) |at| {try self.session.checkpoint();self.work.cells[at+win.result]=.{.float8=value};}
                                begin=peer_end;
                            }
                        } else if(win.kind==.ntile) {
                            var bucket:usize=0;var within:usize=0;var boundary:usize=0;var remainder:usize=0;
                            var ctx=self.context(outer);
                            for(first..@min(end,demand_end)) |i| {
                                try self.session.checkpoint();
                                if(bucket==0) {
                                    ctx.tuple[0]=self.row(row_handles[i]);
                                    const bucket_count=try E.eval(&ctx,win.deferred_arg);
                                    if(bucket_count==.null_value) {self.work.cells[row_handles[i]+win.result]=.{.null_value={}};continue;}
                                    if(bucket_count.integer<=0) return error.InvalidArgumentForNtile;
                                    const buckets:usize=@intCast(bucket_count.integer);
                                    boundary=(end-first)/buckets;
                                    if(boundary==0) boundary=1 else {
                                        remainder=(end-first)%buckets;
                                        if(remainder!=0) boundary+=1;
                                    }
                                    bucket=1;
                                }
                                within+=1;
                                if(within>boundary) {
                                    if(remainder!=0 and bucket==remainder) {remainder=0;boundary-=1;}
                                    bucket+=1;within=1;
                                }
                                self.work.cells[row_handles[i]+win.result]=.{.integer=@intCast(bucket)};
                            }
                        } else if(win.kind==.lag or win.kind==.lead) {
                            var ctx=self.context(outer);
                            for(first..@min(end,demand_end)) |i| {
                                try self.session.checkpoint();ctx.tuple[0]=self.row(row_handles[i]);
                                const step=if(win.offset_arg==none) V.Cell{.integer=1} else try E.eval(&ctx,win.offset_arg);
                                if(step==.null_value) {self.work.cells[row_handles[i]+win.result]=.{.null_value={}};continue;}
                                // int4 offset and u32 workspace handles fit i64,
                                // including INT_MIN and negative-offset reversal.
                                const target=@as(i64,@intCast(i))+(if(win.kind==.lead) step.integer else -step.integer);
                                var value:V.Cell=.{.null_value={}};
                                if(target>=@as(i64,@intCast(first)) and target<@as(i64,@intCast(end))) {
                                    ctx.tuple[0]=self.row(row_handles[@intCast(target)]);
                                    value=try E.eval(&ctx,win.deferred_arg);
                                } else if(win.default_arg!=none) value=try E.eval(&ctx,win.default_arg);
                                self.work.cells[row_handles[i]+win.result]=value;
                            }
                        } else if(win.kind!=.aggregate) {
                            var rank:usize=1;var dense:usize=1;
                            for(first..end) |i| {
                                try self.session.checkpoint();
                                if(i!=first and !try self.windowPeers(row_handles[i-1],row_handles[i],win)){rank=i-first+1;dense+=1;}
                                self.work.cells[row_handles[i]+win.result]=if(win.kind==.percent_rank)
                                    .{.float8=if(end-first<=1) 0 else @as(f64,@floatFromInt(rank-1))/@as(f64,@floatFromInt(end-first-1))}
                                    else .{.integer=@intCast(switch(win.kind){.rank=>rank,.dense_rank=>dense,.row_number=>i-first+1,else=>unreachable})};
                            }
                        } else {
                            var state:Accumulator=.{};
                            const full=win.frame==.full or (win.frame==.default and win.order_count==0);
                            if(full) {
                                for(row_handles[first..end]) |at| try self.windowAccumulate(win,&state,at,outer);
                                const value=try self.finishAggregate(&win.aggregate,&state);
                                for(row_handles[first..end]) |at| {try self.session.checkpoint();self.work.cells[at+win.result]=value;}
                            } else {
                                var begin=first;
                                while(begin<end) {
                                    var peer_end=begin+1;
                                    if(win.frame==.default) while(peer_end<end and try self.windowPeers(row_handles[begin],row_handles[peer_end],win)):(peer_end+=1) {};
                                    for(row_handles[begin..peer_end]) |at| try self.windowAccumulate(win,&state,at,outer);
                                    const value=try self.finishAggregate(&win.aggregate,&state);
                                    for(row_handles[begin..peer_end]) |at| {try self.session.checkpoint();self.work.cells[at+win.result]=value;}
                                    begin=peer_end;
                                }
                            }
                        }
                        first=end;
                    }
                }
                return self.windowOutput(p,rows,outer);
            }

            /// A block's operators may be replayed when nothing they
            /// evaluate has an effect or needs the workspace mid-operator:
            /// no volatile function in the statement and no subquery in
            /// this block or the blocks it reads (planner lane; a subquery
            /// elsewhere in the statement does not run while this block's
            /// operators do).
            fn core(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                const saved = self.repeat;
                defer self.repeat = saved;
                // A refusal recorded before this block started was
                // recovered from: it words no later one.
                self.work.limit = .none;
                self.work.holding = .none;
                self.repeat = switch (self.poolState()) {
                    .plain => true,
                    .sublinks => p.self_contained or (self.settled_root != none and p == &self.plans.items[self.settled_root]),
                    else => false,
                };
                // A block run for one class of its keys: the join filters
                // the class, so no operator that reads a table otherwise.
                if (self.gate) |gate| if (gate.plan == p) return self.joinedRows(p, outer);
                if (outer != null and p.correlated) _ = try self.memoReady(p, outer, true);
                const rows = try self.coreBlock(p, outer);
                // Nor does one the block recovered from by itself.
                self.work.limit = .none;
                self.work.holding = .none;
                return rows;
            }

            fn coreBlock(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                if (p.locking or p.carry) return self.lockedRows(p, outer);
                if (p.unnest_column != none and !p.grouped) {
                    const tuples = try self.join(p, outer);
                    return self.finish(p, try self.project(p, tuples, outer));
                }
                if (p.window_count != 0) return self.windowCore(p, outer) catch |err| self.heldBy(.windows, err);
                if (p.grouping_sets != none) return self.groupingSets(p, outer) catch |err| self.heldBy(.groups, err);
                if(p.rollup) {
                    if(comptime config.dimension_group_ids and S.compact_enabled) if(streamEligible(p) and self.repeatable() and !self.collectingPlan(p)) {
                        if (try self.tryDimensionGroup(.rollup, p, outer, &self.tables[p.sources[0].table.?])) |rows| return rows;
                    };
                    return self.groupingRollup(p, outer) catch |err| self.heldBy(.groups, err);
                }
                if (try self.indexAggregates(p, outer)) |rows| return self.finish(p, rows);
                if (comptime config.summary_groups != 0 and config.relations >= 2) if (p.grouped and
                    p.source_count >= 2 and p.source_count <= 3) {
                    const at = self.mark();
                    const stats = self.work.stream_stats;
                    if (self.joinedSummary(p, outer)) |result| {
                        if (result) |rows| return rows;
                    } else |err| {
                        if (err != error.WorkspaceCapacity) return err;
                        self.release(at);
                        self.work.stream_stats = stats;
                    }
                };
                if (comptime config.factorized_aggregates and S.compact_enabled and config.relations >= 2) {
                    if (!self.repeatable()) {
                        if (try self.speculativeFactor(p, outer)) |result| return result;
                    }
                }
                // The driving item is one row by its primary key: the join
                // from it is all the plan reads (the scan operators below
                // would read the item whole).
                if (p.source_count != 0 and p.sources[0].key != none and !p.general_join) return self.joinedRows(p, outer);
                // Likewise when the first join is better driven from a much
                // smaller second table through the first one's primary key.
                if (self.reverseCandidate(p, outer)) {
                    const at = self.mark();
                    if (try self.reverseStart(p, outer)) |start| {
                        const tuples = try self.joinFrom(p, outer, start);
                        const rows = if (p.grouped) try self.groupTuples(p, tuples, outer) else try self.project(p, tuples, outer);
                        return self.finish(p, rows);
                    }
                    self.release(at);
                }
               if (self.streamProjectionEligible(p, outer)) return self.streamProjection(p);
                if(comptime config.factorized_aggregates and S.compact_enabled and config.relations>=2) if(self.repeatable()) {
                    const at=self.mark();const stats=self.work.stream_stats;
                    if(self.nestedFactorGroup(p,outer,false)) |result| {if(result) |rows| return rows;} else |err| {
                        if(err!=error.WorkspaceCapacity) return err;
                        self.release(at);self.work.stream_stats=stats;
                    }
                };
                // A grouped join on the first table's primary key folds its
                // rows into their groups while the second table is read
                // (planner lane). It decides no error: the written join
                // runs when it fails or its groups do not fit.
                if (self.foldCandidate(p)) {
                    const at = self.mark();
                    const stats = self.work.stream_stats;
                    const reads = self.work.read_stats;
                    if (self.foldGroup(p, outer)) |rows| return rows else |err| switch (err) {
                        error.QueryCanceled, error.QueryWorkLimit, error.WouldBlock, error.DeadlockDetected, error.StackDepthExceeded, error.InternalError, error.SerializationFailure => return err,
                        else => {
                            self.release(at);
                            self.work.stream_stats = stats;
                            self.work.read_stats = reads;
                        },
                    }
                }
                // An indexed FROM item reads its rows through join(). A
                // streamable aggregate whose index rows overflow the
                // workspace streams over a scan instead (B11 wave 5). Over a
                // compact column projection, which streams a scan faster
                // than an index range materializes its rows, only an
                // equality lookup takes the index first.
                const indexed = p.source_count == 1 and p.sources[0].table != null and indexedSource(&self.tables[p.sources[0].table.?], &p.sources[0]);
                const streamable = streamShape(p, !self.work.written_only) and self.repeatable() and !self.collectingPlan(p);
                const lookup = indexed and ((p.sources[0].index.eq_count != 0 and !p.sources[0].index.ranged and p.sources[0].index.list == none) or p.sources[0].index.primary_list != none);
                if (indexed and streamable and (lookup or !S.hasCompactScan(&self.tables[p.sources[0].table.?]))) {
                    const at = self.mark();
                    const stats = self.work.stream_stats;
                    const reads = self.work.read_stats;
                    if (self.joinedRows(p, outer)) |rows| return rows else |err| {
                        if (err != error.WorkspaceCapacity) return err;
                        self.release(at);
                        self.work.stream_stats = stats;
                        self.work.read_stats = reads;
                    }
                }
                if (streamable) {
                    const at = self.mark();
                    const stats = self.work.stream_stats;
                    if (self.streamGroup(p, outer, &.{})) |rows| return rows else |err| {
                        // Hash state can cost more than sorted runs at high
                        // cardinality. Preserve queries that fit the existing
                        // workspace by retrying that operator only when replay
                        // cannot repeat volatile functions or subquery effects.
                        if (err != error.WorkspaceCapacity or !self.repeatable()) return self.heldBy(.groups, err);
                        self.release(at);
                        self.work.stream_stats = stats;
                        // ExecutionControl remains charged for the attempted
                        // hash work; retry must not bypass cancellation/budgets.
                    }
                }
                if (try self.projectCatalog(p, outer)) |rows| return rows;
                return self.joinedRows(p, outer);
            }

            // ---- row locking (B12 wave 7, ddl-compat) -------------------

            /// A locking plan (PostgreSQL LockRows below Limit): every joined
            /// tuple is projected with its tuple index after the carried
            /// cells, the rows are sorted, then locked in output order until
            /// OFFSET + LIMIT rows hold their locks (rows skipped by OFFSET
            /// are locked too, as in PostgreSQL). A row a concurrent
            /// transaction changed is re-checked on its newest version
            /// (EvalPlanQual: the WHERE and inner join conditions) and
            /// re-projected; one that no longer qualifies, or that SKIP
            /// LOCKED passes over, is left out. A plan whose rows an
            /// enclosing clause locks (`carry`) appends the base rows of its
            /// FROM items to each row.
            noinline fn lockedRows(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                const tuples = try self.join(p, outer);
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                const stride = p.width + p.carry_count + 1;
                var list: List = .{ .start = @intCast(self.work.ref_low) };
                for (0..tuples.count) |index| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    const at = try self.cells(stride);
                    try self.writeProjection(p, &ctx, at);
                    self.work.cells[at + p.width + p.carry_count] = .{ .integer = @intCast(index) };
                    try self.push(&list, at);
                }
                try self.sortRows(list, p.order[0..p.order_count]);
                if (p.locking) {
                    const hook = self.work.row_locker orelse return error.UnsupportedStatement;
                    const wanted: u64 = if (p.limit > 0xffffffffffffffff - p.offset) 0xffffffffffffffff else p.offset + p.limit;
                    const items = self.handles(list);
                    var kept: u32 = 0;
                    for (0..items.len) |position| {
                        if (kept >= wanted) break;
                        const at = items[position];
                        if (!try self.lockTuple(p, &hook, tuples, at, &ctx, &tuple_rows)) continue;
                        items[kept] = at;
                        kept += 1;
                    }
                    list.count = kept;
                }
                if (p.carry) for (self.handles(list)) |at| self.writeCarry(p, tuples, at);
                const skip: u32 = if (p.offset >= list.count) list.count else @intCast(p.offset);
                list.start += skip;
                list.count -= skip;
                if (p.limit < list.count) list.count = @intCast(p.limit);
                if (p.with_ties and p.ties_limit < list.count) list.count = try self.withTies(p, list);
                return list;
            }

            fn tupleIndex(self: *const Query, p: *const B.Plan, at: u32) usize {
                return @intCast(self.work.cells[at + p.width + p.carry_count].integer);
            }

            /// The carried cells of a locking or carrying plan's row: each
            /// carried table's version (table index << 32 | version) and a
            /// derived item's own carried cells, in FROM order.
            fn writeCarry(self: *Query, p: *const B.Plan, tuples: Tuples, at: u32) void {
                const base = tuples.start + self.tupleIndex(p, at) * tuples.width;
                var cursor: usize = at + p.width;
                for (0..p.source_count) |index| {
                    if (!p.carry_sources.isSet(index)) continue;
                    const handle = self.work.refs[base + index];
                    const source = &p.sources[index];
                    if (source.table) |table| {
                        self.work.cells[cursor] = if (handle == absent) .null_value else .{ .integer = @intCast((@as(u64, table) << 32) | handle) };
                        cursor += 1;
                    } else {
                        const child = &self.plans.items[source.plan];
                        for (0..child.carry_count) |k| self.work.cells[cursor + k] = if (handle == absent) .null_value else self.work.cells[handle + child.width + k];
                        cursor += child.carry_count;
                    }
                }
            }

            /// Locks the rows of one output row's tuple; false when the row
            /// is left out (skipped, deleted, or no longer qualifying).
            fn lockTuple(self: *Query, p: *const B.Plan, hook: *const RowLockHook, tuples: Tuples, at: u32, ctx: *E.Context, tuple_rows: *TupleRows) Error!bool {
                const tuple = self.tupleIndex(p, at);
                const base = tuples.start + tuple * tuples.width;
                var changed = false;
                for (0..p.source_count) |index| {
                    const strength = p.lock_strength[index];
                    if (strength == .none) continue;
                    const handle = self.work.refs[base + index];
                    if (handle == absent) continue;
                    const source = &p.sources[index];
                    if (source.table) |table| {
                        const newest = (try hook.lock(hook.ptr, table, handle, self.snap, strength, p.lock_wait[index])) orelse return false;
                        if (newest != handle) {
                            self.work.refs[base + index] = newest;
                            changed = true;
                        }
                        continue;
                    }
                    const child = &self.plans.items[source.plan];
                    var versions: [B.lock_carry_capacity]V.Cell = undefined;
                    var row_changed = false;
                    for (0..child.carry_count) |k| {
                        const cell = self.work.cells[handle + child.width + k];
                        versions[k] = cell;
                        if (cell != .integer) continue;
                        const code: u64 = @bitCast(cell.integer);
                        const table: u64 = code >> 32;
                        const version: u32 = @truncate(code);
                        const newest = (try hook.lock(hook.ptr, @intCast(table), version, self.snap, strength, p.lock_wait[index])) orelse return false;
                        if (newest == version) continue;
                        versions[k] = .{ .integer = @bitCast((table << 32) | newest) };
                        row_changed = true;
                    }
                    if (!row_changed) continue;
                    // EvalPlanQual through the derived table: its row is
                    // rebuilt from the newest versions of its base rows.
                    const rebuilt = (try self.rebuildRow(source.plan, versions[0..child.carry_count], ctx.outer)) orelse return false;
                    self.work.refs[base + index] = rebuilt;
                    changed = true;
                }
                if (!changed) return true;
                self.setTuple(p, ctx, tuple_rows, tuples, tuple);
                for (p.sources[1..p.source_count]) |*source| {
                    if (source.on == none or source.join != .inner) continue;
                    if ((try E.truth(ctx, source.on)) != true) return false;
                }
                if (!try keep(ctx, p.where, null)) return false;
                try self.writeProjection(p, ctx, at);
                return true;
            }

            /// Whether a plan's rows can carry these cells' tables.
            fn carries(self: *const Query, plan_id: u16, cells_in: []const V.Cell) bool {
                const c = &self.plans.items[plan_id];
                if (c.set_op != .none) return self.carries(c.left, cells_in) or self.carries(c.right, cells_in);
                var cursor: usize = 0;
                for (0..c.source_count) |index| {
                    if (!c.carry_sources.isSet(index)) continue;
                    const source = &c.sources[index];
                    if (source.table) |table| {
                        if (cursor >= cells_in.len) return false;
                        const cell = cells_in[cursor];
                        if (cell == .integer and (@as(u64, @bitCast(cell.integer)) >> 32) != table) return false;
                        cursor += 1;
                    } else {
                        const width = self.plans.items[source.plan].carry_count;
                        if (cursor + width > cells_in.len or !self.carries(source.plan, cells_in[cursor..][0..width])) return false;
                        cursor += width;
                    }
                }
                return cursor == cells_in.len;
            }

            /// EvalPlanQual inside a derived table: its row rebuilt from the
            /// carried base rows `versions` (newest locked versions), or null
            /// when it no longer qualifies. A derived table reading anything
            /// but tables and derived tables (a function, a WITH query) or a
            /// LATERAL item cannot be rebuilt: 40001.
            noinline fn rebuildRow(self: *Query, plan_id: u16, versions: []const V.Cell, outer: ?*const E.Context) Error!?u32 {
                const c = &self.plans.items[plan_id];
                if (c.set_op != .none) {
                    if (self.carries(c.left, versions)) return self.rebuildRow(c.left, versions, outer);
                    return self.rebuildRow(c.right, versions, outer);
                }
                if (c.function != none or c.values != none or c.correlated or c.decor.count != 0) return error.SerializationFailure;
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                var cursor: usize = 0;
                for (0..c.source_count) |index| {
                    const source = &c.sources[index];
                    if (!c.carry_sources.isSet(index) or source.lateral) return error.SerializationFailure;
                    if (source.table) |table| {
                        const cell = versions[cursor];
                        cursor += 1;
                        const version: u32 = if (cell == .integer) @truncate(@as(u64, @bitCast(cell.integer))) else 0;
                        ctx.tuple[index] = if (cell == .integer) S.borrowVersionRow(&self.tables[table], version, &tuple_rows[index]) else null;
                    } else {
                        const width = self.plans.items[source.plan].carry_count;
                        const row_at = (try self.rebuildRow(source.plan, versions[cursor..][0..width], outer)) orelse return null;
                        cursor += width;
                        ctx.tuple[index] = self.row(row_at);
                    }
                }
                for (c.sources[1..c.source_count]) |*source| {
                    if (source.on == none or source.join != .inner) continue;
                    if ((try E.truth(&ctx, source.on)) != true) return null;
                }
                if (!try keep(&ctx, c.where, null)) return null;
                const at = try self.cells(c.width + c.carry_count + 1);
                try self.writeProjection(c, &ctx, at);
                @memcpy(self.work.cells[at + c.width ..][0..c.carry_count], versions);
                self.work.cells[at + c.width + c.carry_count] = .null_value;
                return at;
            }

            fn joinedRows(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                // A grouped block whose aggregates keep fixed-size states
                // groups its join's rows as they are produced: nothing the
                // size of the join is held.
                if (!self.work.written_only and self.sinkable(p)) {
                    const at = self.mark();
                    const stats = self.work.stream_stats;
                    const reads = self.work.read_stats;
                    // Null: the groups themselves did not fit. The join
                    // runs again for the sorted operator. Any other
                    // failure is the statement's (a source that does not
                    // fit must not be read a second time half kept).
                    if (try self.sinkGroup(p, outer)) |rows| return self.finish(p, rows);
                    self.release(at);
                    if (self.reorderOf(p)) {
                        // A subquery of this block went into class mode
                        // and the order of the block's rows cannot be
                        // seen: they are read one class at a time.
                        const sub = self.reorder.?.sub;
                        self.reorder = null;
                        if (try self.classOrdered(p, outer, sub)) |rows| return self.finish(p, rows);
                        self.release(at);
                    }
                    self.work.stream_stats = stats;
                    self.work.read_stats = reads;
                }
                const tuples = try self.join(p, outer);
                const rows = if (p.grouped) try self.groupTuples(p, tuples, outer) else try self.project(p, tuples, outer);
                return self.finish(p, rows);
            }

            const Sink = struct { plan: *const B.Plan, groups: *Groups };
            const Reorder = struct { block: *const B.Plan, sub: u16 };

            fn reorderOf(self: *const Query, p: *const B.Plan) bool {
                return if (self.reorder) |want| want.block == p else false;
            }

            /// Called when subquery `plan_id` enters class mode. In class
            /// mode an outer row whose key is of another class than the
            /// one held costs a run of the subquery, so the order the
            /// outer rows arrive in decides the cost. When the block that
            /// is evaluating the subquery reads one base table and feeds
            /// an aggregation that cannot tell the order of its rows
            /// (orderFree), that order is free: the block asks to start
            /// over and read its rows one class at a time (classOrdered).
            /// True when it did; the caller then fails the run under way.
            fn wantOrder(self: *Query, plan_id: u16) bool {
                if (self.reorder != null) return false;
                const sink = self.sink orelse return false;
                const block = self.joining orelse return false;
                if (sink.plan != block or block.source_count != 1 or block.general_join or block.correlated) return false;
                const source = &block.sources[0];
                if (source.table == null or source.lateral or source.sample_method != 0) return false;
                if (self.gate) |gate| if (gate.plan == block) return false;
                if (!self.orderFree(block)) return false;
                self.reorder = .{ .block = block, .sub = plan_id };
                return true;
            }

            /// Block `p` (one base table, an order-free aggregation) read
            /// one class of subquery `sub`'s keys at a time: for each
            /// class, the rows whose key for the subquery falls in it are
            /// judged by WHERE and added to their groups, so the subquery
            /// builds each class once however the table's rows are
            /// ordered. The work is classes x (the block's rows + the
            /// subquery's cost). When the subquery halves its classes
            /// meanwhile, the class under way is finished (its rows then
            /// alternate between two halves) and the passes go on over
            /// the finer classes. Null: the groups did not fit.
            noinline fn classOrdered(self: *Query, p: *const B.Plan, outer: ?*const E.Context, sub: u16) Error!?List {
                const child = &self.plans.items[sub];
                const cache = &self.work.cache[sub];
                const source = &p.sources[0];
                var groups = try self.groupsOpen(p, if (p.key_count == 0) 1 else self.tables[source.table.?].row_high);
                const rows = try self.sourceRows(source, outer, false, 0, none);
                const ids: []const u16 = if (child.decor.count != 0) child.decor.outer[0..child.decor.count] else cache.memo_keys.probe[0..cache.memo_keys.count];
                var ctx = self.context(outer);
                var tuple_rows: TupleRows = undefined;
                self.work.stream_stats.class_orders += 1;
                // The first rows are read in table order until the subquery
                // has built a class: only then is it known how many
                // classes it needs (it halves them until one fits).
                const all = self.handles(rows);
                var settled: usize = 0;
                while (settled < all.len and cache.part == no_part) : (settled += 1) {
                    try self.session.checkpoint();
                    ctx.tuple[0] = self.rowOf(source, all[settled], &tuple_rows[0]);
                    ctx.row = null;
                    if (!try keep(&ctx, p.where, null)) continue;
                    self.groupAdd(p, &ctx, &groups) catch |err| return if (groups.full) null else err;
                }
                var class: u32 = 0;
                while (class < cache.parts) {
                    const parts = cache.parts;
                    for (all[settled..]) |handle| {
                        try self.session.checkpoint();
                        ctx.tuple[0] = self.rowOf(source, handle, &tuple_rows[0]);
                        ctx.row = null;
                        // The subquery's key for this row, as the subquery
                        // will read it; a NULL key asks nothing and goes
                        // with the first class.
                        var inner = self.context(&ctx);
                        inner.row = null;
                        var code: ?u64 = JH.seed;
                        var first: V.Cell = .null_value;
                        for (ids, 0..) |id, index| {
                            var scratch: V.Cell = undefined;
                            const cell = try E.evalRef(&inner, id, &scratch);
                            if (code) |seen| code = JHP.cellCode(seen, cell);
                            if (index == 0 and cache.part_ranged) first = cell.*;
                        }
                        if ((if (code) |known| partClassOf(cache, parts, &first, known) else 0) != class) continue;
                        if (!try keep(&ctx, p.where, null)) continue;
                        self.groupAdd(p, &ctx, &groups) catch |err| return if (groups.full) null else err;
                    }
                    class = (class + 1) * (cache.parts / parts);
                }
                if (p.key_count == 0 and groups.count == 0) {
                    self.groupsStart(&groups) catch |err| return if (err == error.WorkspaceCapacity) null else err;
                    const empty = self.cells(groups.record_cells) catch |err| return if (err == error.WorkspaceCapacity) null else err;
                    for (self.accumulators(empty + @as(u32, @intCast(p.agg_count)), p.agg_count)) |*state| state.* = .{};
                    self.work.refs[groups.tickets] = empty;
                    groups.count = 1;
                }
                self.work.stream_stats.hash_groups += 1;
                return self.groupsRows(p, &groups, outer) catch |err| if (err == error.WorkspaceCapacity) null else err;
            }

            /// Whether grouped block `p` can take its join's rows one by
            /// one: hashGroupable's conditions, and also an aggregate
            /// without GROUP BY (one group, even over no rows).
            ///
            /// A block that evaluates subqueries qualifies too: the join
            /// runs a second time only when the groups themselves did not
            /// fit, and then every subquery it asked is answered from
            /// what the first run kept. Not when a function in the
            /// statement cannot be called again.
            fn sinkable(self: *Query, p: *const B.Plan) bool {
                if (!p.grouped or self.poolState() == .effects or self.collectingPlan(p)) return false;
                for (p.aggs[0..p.agg_count], 0..) |agg, index| if (p.aggregate_required[index] and agg.distinct) return false;
                if (p.key_count != 0 and p.limit != 0xffffffffffffffff and p.order_count == 0 and p.distinct == .none) return false;
                return true;
            }

            /// Groups the rows of block `p`'s join while the join runs: its
            /// last stage hands each complete row that passes WHERE to the
            /// row's group (joinKeep) instead of keeping a tuple for it,
            /// in the order the tuples would have had. The memory is the
            /// groups, whatever the size of the join. Rows a stage could
            /// not hand over one by one (a parenthesized join tree, a
            /// stage run in passes, a join driven from its second item)
            /// come back as tuples and are added afterwards.
            noinline fn sinkGroup(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?List {
                var estimate: usize = 0;
                for (p.sources[0..p.source_count]) |source| {
                    estimate +|= if (source.table) |index| @as(usize, self.tables[index].row_high) else 1 << 16;
                }
                var groups = self.groupsOpen(p, if (p.key_count == 0) 1 else estimate) catch |err| return if (err == error.WorkspaceCapacity) null else err;
                const held = self.sink;
                self.sink = .{ .plan = p, .groups = &groups };
                const joined = self.join(p, outer);
                self.sink = held;
                const tuples = joined catch |err| return if (groups.full or self.reorderOf(p)) null else err;
                var ctx = self.context(outer);
                ctx.row = null;
                var tuple_rows: TupleRows = undefined;
                for (0..tuples.count) |index| {
                    self.setTuple(p, &ctx, &tuple_rows, tuples, index);
                    self.groupAdd(p, &ctx, &groups) catch |err| return if (groups.full) null else err;
                }
                if (p.key_count == 0 and groups.count == 0) {
                    // No GROUP BY: the one group exists over no rows too.
                    self.groupsStart(&groups) catch |err| return if (err == error.WorkspaceCapacity) null else err;
                    const empty = self.cells(groups.record_cells) catch |err| return if (err == error.WorkspaceCapacity) null else err;
                    for (self.accumulators(empty + @as(u32, @intCast(p.agg_count)), p.agg_count)) |*state| state.* = .{};
                    self.work.refs[groups.tickets] = empty;
                    groups.count = 1;
                }
                self.work.stream_stats.hash_groups += 1;
                self.work.stream_stats.sink_groups += 1;
                // The groups' rows not fitting is the groups not fitting:
                // every source is read, nothing is half kept.
                return self.groupsRows(p, &groups, outer) catch |err| if (err == error.WorkspaceCapacity) null else err;
            }

            fn repeatable(self: *const Query) bool {
                return self.repeat;
            }

            /// The ordered index (with a tree, not partial) whose first key
            /// element is min / max's plain column argument (B11 wave 5).
            fn extremeIndex(self: *const Query, table: *const S.Table, agg: *const B.Agg) ?u8 {
                if ((agg.kind != .min and agg.kind != .max) or agg.distinct or agg.filter != none or agg.arg == none) return null;
                const arg = &self.pool.nodes[agg.arg];
                if (arg.kind != .column or arg.level != 0 or arg.relation != 0) return null;
                for (table.indexes[0..table.index_count], 0..) |*index, which| {
                    if (!S.hasIndexTree(table, which) or index.predicate.len != 0 or index.keys[0] != arg.column) continue;
                    return @intCast(which);
                }
                return null;
            }

            /// min / max of an index's first element: the first visible
            /// non-NULL entry from the end that holds it.
            fn indexExtreme(self: *Query, table: *const S.Table, agg: *const B.Agg, which: u8) Error!V.Cell {
                var row_scratch: S.VersionRowScratch = undefined;
                const index = &table.indexes[which];
                const descending = index.options[0] & 1 != 0;
                const backward = (agg.kind == .max) != descending;
                const span: S.Span = .{ .ranged = true };
                var scan = S.indexScan(table, which, &span, backward);
                self.work.stream_stats.index_probes += 1;
                while (S.scanNext(table, which, &scan)) |version| {
                    try self.session.checkpoint();
                    if (S.visibleAt(table, table.versions[version].rowSlot(), self.snap) != version) continue;
                    return S.borrowVersionRow(table, version, &row_scratch)[index.keys[0]];
                }
                return .null_value;
            }

            /// One ungrouped row of min() / max() calls over columns that
            /// lead ordered indexes, without WHERE, FILTER or DISTINCT, read
            /// from the indexes' ends (B11 wave 5). Null for other plans.
            fn indexAggregates(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!?List {
                if (!p.grouped or p.key_count != 0 or p.source_count != 1 or p.where != none or p.agg_count == 0 or p.general_join) return null;
                const source = &p.sources[0];
                const table_index = source.table orelse return null;
                if (source.sample_method != 0) return null;
                const table = &self.tables[table_index];
                if (table.index_count == 0) return null;
                for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                    if (p.aggregate_required[index] and self.extremeIndex(table, agg) == null) return null;
                }
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                const group_row = try self.cells(p.key_count + p.agg_count);
                for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                    const which = if (p.aggregate_required[index]) self.extremeIndex(table, agg) else null;
                    self.work.cells[group_row + index] = if (which) |found| try self.indexExtreme(table, agg, found) else .null_value;
                }
                var group_ctx = self.context(outer);
                group_ctx.tuple[group_relation] = self.row(group_row);
                if (try keep(&group_ctx, p.having, null)) try self.projectRow(p, &group_ctx, &out);
                return out;
            }

            // ---- set operations and CTEs -------------------------------

            fn concat(self: *Query, a: List, b: List) Error!List {
                const at = try self.refs(@as(usize, a.count) + b.count);
                @memcpy(self.work.refs[at..][0..a.count], self.handles(a));
                @memcpy(self.work.refs[at + a.count ..][0..b.count], self.handles(b));
                return .{ .start = at, .count = a.count + b.count };
            }

            /// Runs of equal rows over `left ++ right`, sorted stably so the
            /// left rows of a run come first. Emits per UNION / INTERSECT /
            /// EXCEPT [ALL] multiplicity rules.
            fn combine(self: *Query, op: ast.SetOp, all: bool, left: List, right: List, width: usize) Error!List {
                const merged = try self.concat(left, right);
                const n = merged.count;
                // Sort positions (to know each row's side), not offsets.
                const positions = try self.refs(n);
                for (0..n) |index| self.work.refs[positions + index] = @intCast(index);
                const scratch = try self.refs(n);
                const sorter: PositionSorter = .{ .query = self, .list = merged, .width = width };
                _ = try sort_module.mergeSort(self.work.refs[positions..][0..n], self.work.refs[scratch..][0..n], &sorter);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                var first: usize = 0;
                while (first < n) {
                    const head = self.work.refs[merged.start + self.work.refs[positions + first]];
                    var end = first + 1;
                    while (end < n and self.equalPrefix(head, self.work.refs[merged.start + self.work.refs[positions + end]], width)) end += 1;
                    var lefts: usize = 0;
                    for (first..end) |index| {
                        if (self.work.refs[positions + index] < left.count) lefts += 1;
                    }
                    const rights = (end - first) - lefts;
                    const emit_count: usize = switch (op) {
                        .@"union" => 1,
                        .intersect => if (all) @min(lefts, rights) else @intFromBool(lefts != 0 and rights != 0),
                        .except => if (all) (if (lefts > rights) lefts - rights else 0) else @intFromBool(lefts != 0 and rights == 0),
                        .none => unreachable,
                    };
                    for (0..emit_count) |index| {
                        const position = self.work.refs[positions + first + @min(index, end - first - 1)];
                        try self.push(&out, self.work.refs[merged.start + position]);
                    }
                    first = end;
                }
                return out;
            }

            const PositionSorter = struct {
                query: *const Query,
                list: List,
                width: usize,

                pub fn order(self: *const PositionSorter, a: u32, b: u32) Error!i8 {
                    const work = self.query.work;
                    const x = work.refs[self.list.start + a];
                    const y = work.refs[self.list.start + b];
                    for (0..self.width) |column| {
                        const result = V.compare(&work.cells[x + column], &work.cells[y + column]);
                        if (result != 0) return result;
                    }
                    return 0;
                }
            };

            fn setOperation(self: *Query, p: *const B.Plan, outer: ?*const E.Context) Error!List {
                const left = try self.run(p.left, outer);
                const right = try self.run(p.right, outer);
                const rows = (if (p.set_op == .@"union" and p.set_all) self.concat(left, right) else self.combine(p.set_op, p.set_all, left, right, p.count)) catch |err| return self.heldBy(.set_operation, err);
                return self.finish(p, rows);
            }

            /// New rows of a recursive UNION step: not already in `known`,
            /// each once.
            fn fresh(self: *Query, known: List, rows: List, width: usize) Error!List {
                const merged = try self.concat(known, rows);
                const n = merged.count;
                const positions = try self.refs(n);
                for (0..n) |index| self.work.refs[positions + index] = @intCast(index);
                const scratch = try self.refs(n);
                const sorter: PositionSorter = .{ .query = self, .list = merged, .width = width };
                _ = try sort_module.mergeSort(self.work.refs[positions..][0..n], self.work.refs[scratch..][0..n], &sorter);
                var out: List = .{ .start = @intCast(self.work.ref_low) };
                var first: usize = 0;
                while (first < n) {
                    const head = self.work.refs[merged.start + self.work.refs[positions + first]];
                    var end = first + 1;
                    var seen = self.work.refs[positions + first] < known.count;
                    while (end < n and self.equalPrefix(head, self.work.refs[merged.start + self.work.refs[positions + end]], width)) : (end += 1) {
                        if (self.work.refs[positions + end] < known.count) seen = true;
                    }
                    if (!seen) try self.push(&out, head);
                    first = end;
                }
                return out;
            }

            /// Materializes a CTE once per statement. WITH RECURSIVE
            /// iterates the recursive term over the previous step's rows
            /// until a step adds nothing (UNION drops rows already present);
            /// a non-terminating recursion ends in WorkspaceCapacity.
            fn materializeCte(self: *Query, id: u8, outer: ?*const E.Context) Error!List {
                return self.materializeCteBody(id, outer) catch |err| self.heldBy(.with_query, err);
            }

            fn materializeCteBody(self: *Query, id: u8, outer: ?*const E.Context) Error!List {
                const state = &self.work.ctes[id];
                if (self.plans.ctes[id].dml != B.no_dml) return self.work.dml_rows[self.plans.ctes[id].dml];
                switch (state.state) {
                    .done => return state.rows,
                    .iterating => return state.working,
                    .idle => {},
                }
                const definition = &self.plans.ctes[id];
                const p = &self.plans.items[definition.plan];
                if (p.correlated) {
                    if (definition.recursive) return error.UnsupportedStatement;
                    return self.run(definition.plan, outer);
                }
                const width = p.count;
                if (definition.search or definition.cycle) return self.searchCycleCte(id, outer);
                if (!definition.recursive) {
                    const at = self.mark();
                    const list = try self.run(definition.plan, outer);
                    state.rows = try self.persist(list, width);
                    self.release(at);
                    state.state = .done;
                    return state.rows;
                }
                var at = self.mark();
                var seed = try self.run(p.left, outer);
                if (!p.set_all) seed = try self.fresh(.{}, seed, width);
                var result = try self.persist(seed, width);
                self.release(at);
                var working = result;
                while (true) {
                    state.state = .iterating;
                    try self.session.checkpoint();
                    state.working = working;
                    at = self.mark();
                    var step = try self.run(p.right, outer);
                    if (!p.set_all) step = try self.fresh(result, step, width);
                    if (step.count == 0) {
                        self.release(at);
                        break;
                    }
                    const added = try self.persist(step, width);
                    self.release(at);
                    result = try self.concatPersistent(result, added);
                    working = added;
                }
                state.rows = result;
                state.state = .done;
                return result;
            }

            /// WITH RECURSIVE ... SEARCH / CYCLE (B11). Iterates like
            /// materializeCte; every new row gets its sequence key (depth-
            /// first: the parent's key plus this row's search columns;
            /// breadth-first: depth then the columns) and its cycle mark (an
            /// ancestor, the parent included, equal on every cycle column).
            /// Marked rows are emitted but never expanded, so CYCLE ends on
            /// any finite graph; otherwise the workspace bounds the recursion
            /// (54000). Each iteration and ancestor step is a checkpoint.
            fn searchCycleCte(self: *Query, id: u8, outer: ?*const E.Context) Error!List {
                const state = &self.work.ctes[id];
                const definition = &self.plans.ctes[id];
                const p = &self.plans.items[definition.plan];
                const width = p.count;
                // UNION compares the visible columns (PostgreSQL's), not
                // the hidden keys, parent link or row handle.
                const compared = definition.visible_columns;
                var at = self.mark();
                var seed = try self.run(p.left, outer);
                try self.searchCycleRows(definition, seed, true);
                if (!p.set_all) seed = try self.fresh(.{}, seed, compared);
                var result = try self.persist(seed, width);
                self.release(at);
                self.selfHandles(definition, result);
                var working = result;
                while (true) {
                    state.state = .iterating;
                    try self.session.checkpoint();
                    at = self.mark();
                    var expand: List = .{ .start = @intCast(self.work.ref_low) };
                    for (self.handles(working)) |handle| {
                        if (definition.cycle) {
                            const flag = &self.work.cells[handle + definition.mark_column];
                            if (flag.* == .null_value or V.compare(flag, &definition.mark_value) == 0) continue;
                        }
                        try self.push(&expand, handle);
                    }
                    state.working = expand;
                    var step = try self.run(p.right, outer);
                    try self.searchCycleRows(definition, step, false);
                    if (!p.set_all) step = try self.fresh(result, step, compared);
                    if (step.count == 0) {
                        self.release(at);
                        break;
                    }
                    const added = try self.persist(step, width);
                    self.release(at);
                    self.selfHandles(definition, added);
                    result = try self.concatPersistent(result, added);
                    working = added;
                }
                state.rows = result;
                state.state = .done;
                return result;
            }

            fn selfHandles(self: *Query, definition: *const B.CteDef, rows: List) void {
                for (self.handles(rows)) |handle| self.work.cells[handle + definition.self_column] = .{ .integer = handle };
            }

            /// Sequence keys and cycle marks for new rows (`seed`: no parent),
            /// and since B11 wave 5 (T133, proc-tx) the sequence and path
            /// values: PostgreSQL's record / record[] text, built from the
            /// parent's, and the path's order-preserving key.
            fn searchCycleRows(self: *Query, definition: *const B.CteDef, rows: List, seed: bool) Error!void {
                // Only the values the statement reads are built (UNION
                // compares them all), so a deep path costs nothing unread.
                const distinct = !self.plans.items[definition.plan].set_all;
                const with_ord = definition.ord_used or distinct;
                const with_path = definition.path_used or distinct;
                const with_path_key = definition.path_keyable and definition.path_key_used;
                for (self.handles(rows)) |handle| {
                    try self.session.checkpoint();
                    const row_cells = self.work.cells[handle..];
                    const link = definition.link_column;
                    const parent: ?u32 = if (seed or row_cells[link] == .null_value or !definition.cycle and !definition.search) null else @intCast(row_cells[link].integer);
                    if (definition.cycle) {
                        var cycle = false;
                        var ancestor = parent;
                        while (ancestor) |up| {
                            try self.session.checkpoint();
                            var equal = true;
                            for (definition.cycle_columns[0..definition.cycle_count]) |column| {
                                if (E.compareOp(.eq, &row_cells[column], &self.work.cells[up + column]) != true) {
                                    equal = false;
                                    break;
                                }
                            }
                            if (equal) {
                                cycle = true;
                                break;
                            }
                            const above = &self.work.cells[up + link];
                            ancestor = if (above.* == .null_value) null else @intCast(above.integer);
                        }
                        row_cells[definition.mark_column] = if (cycle) definition.mark_value else definition.mark_default;
                        if (with_path) try self.recordPath(definition, row_cells, parent, definition.path_column, definition.cycle_columns[0..definition.cycle_count]);
                        if (with_path_key) {
                            var key: V.Text = .{};
                            if (parent) |up| try appendKeyBytes(&key, self.work.cells[up + definition.path_key_column].text.slice());
                            for (definition.cycle_columns[0..definition.cycle_count]) |column| try appendKeyCell(&key, &row_cells[column]);
                            row_cells[definition.path_key_column] = .{ .text = key };
                        }
                    }
                    if (definition.search) {
                        var key: V.Text = .{};
                        var depth: i64 = 0;
                        if (definition.breadth) {
                            if (parent) |up| {
                                const above = &self.work.cells[up + definition.ord_key_column].text;
                                depth = decodeDepth(above.slice()) + 1;
                            }
                            try appendKeyCell(&key, &.{ .integer = depth });
                        } else if (parent) |up| {
                            const above = &self.work.cells[up + definition.ord_key_column].text;
                            try appendKeyBytes(&key, above.slice());
                        }
                        for (definition.search_columns[0..definition.search_count]) |column| try appendKeyCell(&key, &row_cells[column]);
                        row_cells[definition.ord_key_column] = .{ .text = key };
                        if (!with_ord) {} else if (definition.breadth) {
                            row_cells[definition.ord_column] = try self.breadthRecord(definition, row_cells, depth);
                        } else try self.depthPath(definition, row_cells, parent);
                    }
                    if (seed) row_cells[link] = .null_value;
                }
            }

            /// BREADTH FIRST's sequence value: an anonymous record of the
            /// depth (bigint) and the search columns (a record cell, B11
            /// wave 5 composite lane).
            noinline fn breadthRecord(self: *Query, definition: *const B.CteDef, row_cells: []const V.Cell, depth: i64) Error!V.Cell {
                const tys = &self.plans.items[definition.plan].tys;
                var out: V.Text = .{};
                var builder = try V.Records.Builder.begin(&out, types.record_oid);
                try builder.append(.integer, -1, &.{ .integer = depth });
                for (definition.search_columns[0..definition.search_count]) |column| {
                    try builder.append(types.dataTypeOf(tys[column]), -1, &row_cells[column]);
                }
                return .{ .record = out };
            }

            /// DEPTH FIRST's sequence value (B11 wave 6): a real record[] of
            /// anonymous records of the search columns, the parent's elements
            /// then this row's, so `o > ARRAY[ROW(1)]` and the other record[]
            /// operators behave as PostgreSQL's.
            noinline fn depthPath(self: *Query, definition: *const B.CteDef, row_cells: []V.Cell, parent: ?u32) Error!void {
                const tys = &self.plans.items[definition.plan].tys;
                var element: V.Text = .{};
                var builder = try V.Records.Builder.begin(&element, types.record_oid);
                for (definition.search_columns[0..definition.search_count]) |column| {
                    try builder.append(types.dataTypeOf(tys[column]), -1, &row_cells[column]);
                }
                const above: ?*const V.Cell = if (parent) |up| &self.work.cells[up + definition.ord_column] else null;
                var count: usize = 1;
                if (above) |cell| {
                    if (cell.* != .array) return error.InvalidParameterValue;
                    count += V.Arrays.shape(cell.array.slice()).count();
                }
                var layout: array_module.Shape = .{ .element = .record, .ndim = 1 };
                if (count > 0xffff_ffff) return error.TextCapacity;
                layout.dims[0] = @intCast(count);
                var path: V.Text = .{};
                var writer = try V.Arrays.Writer.begin(&path, &layout);
                if (above) |cell| {
                    var reader = V.Arrays.Reader.init(cell.array.slice());
                    var item: V.Cell = .null_value;
                    while (reader.next(&item)) try writer.append(&item);
                }
                try writer.append(&.{ .record = element });
                row_cells[definition.ord_column] = .{ .array = path };
            }

            /// A record[] path value: the parent's elements, then this row's
            /// record (array_out quoting).
            noinline fn recordPath(self: *Query, definition: *const B.CteDef, row_cells: []V.Cell, parent: ?u32, column: u16, fields: []const u16) Error!void {
                _ = definition;
                var element: V.Text = .{};
                try self.recordText(&element, row_cells, fields, null);
                var text: V.Text = .{};
                if (parent) |up| {
                    const above = &self.work.cells[up + column];
                    if (above.* != .text or above.text.len < 2) return error.InvalidParameterValue;
                    try appendKeyBytes(&text, above.text.slice()[0 .. above.text.len - 1]);
                    try appendKeyBytes(&text, ",");
                } else try appendKeyBytes(&text, "{");
                try appendArrayElement(&text, element.slice());
                try appendKeyBytes(&text, "}");
                row_cells[column] = .{ .text = text };
            }

            /// record_out: `(f1,f2,...)`, each field its type's output text,
            /// double-quoted when empty or holding a quote, backslash,
            /// parenthesis, comma or white space (quotes and backslashes
            /// doubled); NULL is empty. `depth` leads BREADTH FIRST's record.
            noinline fn recordText(self: *Query, out: *V.Text, row_cells: []const V.Cell, fields: []const u16, depth: ?i64) Error!void {
                var buffer: [config.text_bytes]u8 = undefined;
                try appendKeyBytes(out, "(");
                if (depth) |value| {
                    const digits = try Io.format(&.{ .integer = value }, false, self.session, &buffer);
                    try appendKeyBytes(out, digits);
                }
                for (fields, 0..) |column, index| {
                    if (index != 0 or depth != null) try appendKeyBytes(out, ",");
                    const cell = &row_cells[column];
                    if (cell.* == .null_value) continue;
                    const text = try Io.format(cell, false, self.session, &buffer);
                    var quote = text.len == 0;
                    for (text) |byte| switch (byte) {
                        '"', '\\', '(', ')', ',', ' ', '\t', '\n', '\r', 0x0b, 0x0c => quote = true,
                        else => {},
                    };
                    if (quote) try appendKeyBytes(out, "\"");
                    for (text) |byte| {
                        if (byte == '"' or byte == '\\') try appendKeyBytes(out, &.{byte});
                        try appendKeyBytes(out, &.{byte});
                    }
                    if (quote) try appendKeyBytes(out, "\"");
                }
                try appendKeyBytes(out, ")");
            }

            /// array_out's element: double-quoted when it holds a brace,
            /// comma, quote, backslash or white space (or is empty or NULL
            /// spelled out), quotes and backslashes backslash-escaped.
            fn appendArrayElement(out: *V.Text, element: []const u8) Error!void {
                var quote = element.len == 0 or (element.len == 4 and (element[0] | 0x20) == 'n' and (element[1] | 0x20) == 'u' and (element[2] | 0x20) == 'l' and (element[3] | 0x20) == 'l');
                for (element) |byte| switch (byte) {
                    '{', '}', ',', '"', '\\', ' ', '\t', '\n', '\r', 0x0b, 0x0c => quote = true,
                    else => {},
                };
                if (quote) try appendKeyBytes(out, "\"");
                for (element) |byte| {
                    if (byte == '"' or byte == '\\') try appendKeyBytes(out, "\\");
                    try appendKeyBytes(out, &.{byte});
                }
                if (quote) try appendKeyBytes(out, "\"");
            }

            fn decodeDepth(bytes: []const u8) i64 {
                if (bytes.len < 9) return 0;
                var raw: u64 = 0;
                for (bytes[1..9]) |byte| raw = (raw << 8) | byte;
                return @bitCast(raw ^ (@as(u64, 1) << 63));
            }

            fn appendKeyBytes(key: *V.Text, bytes: []const u8) Error!void {
                if (key.len + bytes.len > key.bytes.len) return error.TextCapacity;
                @memcpy(key.bytes[key.len..][0..bytes.len], bytes);
                key.len += bytes.len;
            }

            /// Order-preserving, self-delimiting key bytes: bytewise order of
            /// the keys equals PostgreSQL's record (NULL last) / array order.
            fn appendKeyCell(key: *V.Text, cell: *const V.Cell) Error!void {
                if (cell.* == .null_value) return appendKeyBytes(key, &.{0x02});
                try appendKeyBytes(key, &.{0x01});
                const integer: ?i64 = switch (cell.*) {
                    .integer => |value| value,
                    .date => |value| value,
                    .timestamp, .timestamptz => |value| value,
                    .boolean => |value| @intFromBool(value),
                    else => null,
                };
                if (integer) |value| {
                    const raw: u64 = @as(u64, @bitCast(value)) ^ (@as(u64, 1) << 63);
                    var bytes: [8]u8 = undefined;
                    for (0..8) |index| bytes[index] = @truncate(raw >> @intCast(56 - index * 8));
                    return appendKeyBytes(key, &bytes);
                }
                // Floats (wave 5): PostgreSQL's order, -0 = 0 and NaN last.
                const float: ?f64 = switch (cell.*) {
                    .float8 => |value| value,
                    .float4 => |value| value,
                    else => null,
                };
                if (float) |value| {
                    var bits: u64 = if (value != value) 0x7ff8000000000000 else if (value == 0) 0 else @bitCast(value);
                    bits = if (bits >> 63 != 0) ~bits else bits | (@as(u64, 1) << 63);
                    var bytes: [8]u8 = undefined;
                    for (0..8) |index| bytes[index] = @truncate(bits >> @intCast(56 - index * 8));
                    return appendKeyBytes(key, &bytes);
                }
                switch (cell.*) {
                    .text => |*text| {
                        for (text.slice()) |byte| {
                            if (byte == 0) try appendKeyBytes(key, &.{ 0x00, 0x01 }) else try appendKeyBytes(key, &.{byte});
                        }
                        try appendKeyBytes(key, &.{ 0x00, 0x00 });
                    },
                    else => return error.UnsupportedStatement,
                }
            }

            // ---- subqueries --------------------------------------------

            fn arrayFromSubquery(self: *Query, list: List, element_type: types.Type) Error!V.Cell {
                const nested = types.elementType(element_type);
                const offsets = self.handles(list);
                var layout: array_module.Shape = .{ .element = types.dataTypeOf(nested orelse element_type) };
                var inner: array_module.Shape = .{};
                if (offsets.len != 0) {
                    layout.ndim = 1;
                    layout.dims[0] = @intCast(offsets.len);
                    if (nested != null) {
                        const first = &self.work.cells[offsets[0]];
                        if (first.* == .null_value) return error.NullValueNotAllowed;
                        inner = V.Arrays.shape(first.array.slice());
                        if (inner.ndim == 0) return error.ArraySubscriptError;
                        if (inner.ndim == array_module.max_dims) return error.ProgramLimitExceeded;
                        layout.ndim += inner.ndim;
                        @memcpy(layout.dims[1..layout.ndim], inner.dims[0..inner.ndim]);
                        @memcpy(layout.lbounds[1..layout.ndim], inner.lbounds[0..inner.ndim]);
                    }
                }
                var result: V.Text = .{};
                var writer = try V.Arrays.Writer.begin(&result, &layout);
                for (offsets) |offset| {
                    try self.session.checkpoint();
                    const cell = &self.work.cells[offset];
                    if (nested == null) {
                        try writer.append(cell);
                    } else {
                        if (cell.* == .null_value) return error.NullValueNotAllowed;
                        const shape = V.Arrays.shape(cell.array.slice());
                        if (shape.ndim != inner.ndim) return error.ArraySubscriptError;
                        for (0..shape.ndim) |dim| {
                            if (shape.dims[dim] != inner.dims[dim] or shape.lbounds[dim] != inner.lbounds[dim]) return error.ArraySubscriptError;
                        }
                        var reader = V.Arrays.Reader.init(cell.array.slice());
                        var value: V.Cell = undefined;
                        while (reader.next(&value)) try writer.append(&value);
                    }
                }
                return .{ .array = result };
            }

            fn subquery(ptr: *anyopaque, ctx: *const E.Context, id: u16) Error!V.Cell {
                return subqueryBody(ptr, ctx, id) catch |err| @as(*Query, @ptrCast(@alignCast(ptr))).heldBy(.subquery, err);
            }

            fn subqueryBody(ptr: *anyopaque, ctx: *const E.Context, id: u16) Error!V.Cell {
                try stack_guard.check();
                const self: *Query = @ptrCast(@alignCast(ptr));
                const n = &self.pool.nodes[id];
                const plan_id: u16 = @intCast(n.integer);
                const p = &self.plans.items[plan_id];
                const at = self.mark();
                defer self.release(at);
                var list: List = undefined;
                if (p.decor.count != 0) {
                    list = try self.decorRows(plan_id, ctx);
                } else if (p.correlated) {
                    list = if (p.range.term != none) (try self.rangeRows(plan_id, p, ctx)) orelse try self.keyedRows(plan_id, p, ctx) else try self.keyedRows(plan_id, p, ctx);
                } else {
                    const cache = &self.work.cache[plan_id];
                    if (!cache.valid) {
                        // Nothing in an uncorrelated block reads the row
                        // that asks for it: it runs as a block of its own,
                        // as a WITH query does, and keeps every operator a
                        // WITH query has. A routine in the statement may
                        // pass its frame through the context instead.
                        const rows = try self.run(plan_id, if (self.poolState() == .effects) ctx else null);
                        cache.rows = try self.persist(rows, p.count);
                        cache.valid = true;
                    }
                    list = cache.rows;
                }
                switch (n.kind) {
                    .scalar_subquery => {
                        if (n.func == .array_subquery) return self.arrayFromSubquery(list, p.tys[0]);
                        if (list.count > 1) return error.CardinalityViolation;
                        if (list.count == 0) return .null_value;
                        // A row comparison's field reads its own column (F641).
                        return self.row(self.handles(list)[0])[n.column];
                    },
                    .exists_subquery => return .{ .boolean = list.count != 0 },
                    .in_subquery => {
                        if (self.pool.nodes[n.a].kind == .row_constructor) return rowInRows(self, ctx, n, list);
                        const value = try E.eval(ctx, n.a);
                        if (list.count == 0) return .{ .boolean = n.negated };
                        // All currently admitted comparison operators are
                        // strict. A NULL left operand cannot be decisive.
                        if (value == .null_value) return .null_value;
                        // Uncorrelated `=` membership probes a hash table
                        // (PERF-02): a match, else NULL when the list holds
                        // a NULL, else no match, as the scan below decides.
                        if (!p.correlated and p.decor.count == 0 and n.op == .eq and n.input_ctype != .indeterminate) {
                            if (try self.hashedMembership(&self.work.cache[plan_id], &value)) |found| {
                                if (found) return .{ .boolean = !n.negated };
                                if (self.work.cache[plan_id].has_null) return .null_value;
                                return .{ .boolean = n.negated };
                            }
                        }
                        var unknown = false;
                        for (self.handles(list)) |offset| {
                            try ctx.session.checkpoint();
                            const candidate = &self.work.cells[offset];
                            // Conflicting implicit collations (B11 wave 6).
                            if (n.input_ctype == .indeterminate and candidate.* != .null_value) return error.IndeterminateCollation;
                            if (E.compareOp(n.op, &value, candidate)) |matched| {
                                if (matched) return .{ .boolean = !n.negated };
                            } else {
                                unknown = true;
                            }
                        }
                        if (unknown) return .null_value;
                        return .{ .boolean = n.negated };
                    },
                    else => unreachable,
                }
            }
        };

        /// `(a, b) IN (SELECT x, y ...)` over the subquery's rows `list`
        /// (B11 wave 5): a row matches when every field is equal; a row
        /// with no unequal field and a NULL comparison is unknown. TRUE on
        /// a match, else NULL when any row was unknown, else FALSE (NOT IN
        /// and <> ALL negate it).
        fn rowInRows(self: *Query, ctx: *const E.Context, n: *const ast.Node, list: List) Error!V.Cell {
            if (list.count == 0) return .{ .boolean = n.negated };
            const width: usize = n.column;
            const left = try self.cells(width);
            var item = self.pool.nodes[n.a].b;
            var field: usize = 0;
            while (item != none and field < width) : (field += 1) {
                self.work.cells[left + field] = try E.eval(ctx, item);
                item = self.pool.nodes[item].next;
            }
            var unknown = false;
            for (self.handles(list)) |offset| {
                try ctx.session.checkpoint();
                const candidate = self.row(offset);
                var unequal = false;
                var row_unknown = false;
                for (0..width) |column| {
                    if (E.compareOp(.eq, &self.work.cells[left + column], &candidate[column])) |matched| {
                        if (!matched) {
                            unequal = true;
                            break;
                        }
                    } else row_unknown = true;
                }
                if (unequal) continue;
                if (!row_unknown) return .{ .boolean = !n.negated };
                unknown = true;
            }
            if (unknown) return .null_value;
            return .{ .boolean = n.negated };
        }

        /// Runs the plan `root` and writes its rows into `result`.
        pub fn runQuery(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, root: u16, snap: storage.Snapshot, result: anytype, session: *const value_module.Session, work: *Work, committed_only: bool) Error!void {
            var settled: Settled = .{};
            defer settled.restore(pool);
            const literal = try settle(tables, source, pool, plans, root, snap, session, work, committed_only, &settled);
            // A root block that is a single-table SELECT in everything but
            // its spelling runs as one (binder simpleTwin, planner lane),
            // once the subqueries its WHERE compares are literals.
            if (plans.twin_root == root and (literal or plans.constant_root != root)) {
                work.reset();
                return selectMode(tables, source, pool, &plans.twin, snap, result, NoLock{}, session, committed_only, &work.read_stats, work, null, plans.twin_skip) catch |err| work.matched(err);
            }
            const list = try executeSettled(tables, source, pool, plans, root, snap, session, work, committed_only, literal);
            const p = &plans.items[root];
            if (list.count > result.rows.len) {
                work.limit = .result_rows;
                work.holding = .none;
                return error.RowCapacity;
            }
            result.clear(0);
            result.command = .select;
            result.column_count = p.count;
            result.non_null_columns = p.non_null_columns;
            for (0..p.count) |column| {
                result.column_names[column] = p.names[column];
                result.column_types[column] = types.dataTypeOf(p.tys[column]);
                result.column_typmods[column] = p.typmods[column];
            }
            // Domain arrays report their array type (domains lane).
            for (0..p.count) |column| {
                if (p.targets[column] == none or p.targets[column] >= pool.len) continue;
                const target = &pool.nodes[p.targets[column]];
                if (!target.nominal_array) continue;
                if (!result.has_nominal_types) {
                    @memset(result.nominal_types[0..p.count], .{});
                    result.has_nominal_types = true;
                }
                result.nominal_types[column] = .{ .oid = target.nominal, .len = -1 };
            }
            for (work.refs[list.start..][0..list.count], 0..) |offset, index| {
                const output = result.rows[index].cells[0..p.count];
                const input = work.cells[offset..][0..p.count];
                if (work.values.used != 0) try result.copyCells(output, input) else @memcpy(output, input);
            }
            result.row_count = list.count;
        }
        /// Subqueries in a data-modifying statement's own expressions
        /// (WHERE, SET, VALUES, RETURNING; B11 wave 5): one runner for the
        /// statement under its snapshot. Uncorrelated results are computed
        /// once and cached for the statement, correlated ones per row. Rows
        /// the statement writes carry its command id and stay invisible to
        /// them, as PostgreSQL's statement snapshot does. `fresh` starts the
        /// workspace; otherwise rows already in it (UPDATE FROM / DELETE
        /// USING sources) stay below the runner's scratch.
        pub const StatementQueries = struct {
            runner: Query = undefined,
            active: value_module.Session = undefined,

            pub fn install(self: *StatementQueries, tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, snap: storage.Snapshot, session: *const value_module.Session, work: *Work, fresh: bool, ctx: *E.Context) void {
                if (fresh) {
                    work.reset();
                    self.active = work.setupValues(session);
                } else {
                    self.active = session.*;
                    self.active.value_bytes = &work.values;
                }
                self.runner = .{ .tables = tables, .source = source, .pool = pool, .plans = plans, .snap = snap, .session = &self.active, .work = work };
                self.runner.hook = .{ .ptr = &self.runner, .run = Query.subquery };
                ctx.hook = &self.runner.hook;
            }
        };

        /// Runs a bound general query and leaves its output rows in `work`
        /// (INSERT ... SELECT); read them with rowAt until the next reset.
        pub fn queryRows(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, root: u16, snap: storage.Snapshot, session: *const value_module.Session, work: *Work) Error!List {
            return executeQuery(tables, source, pool, plans, root, snap, session, work, false);
        }

        /// Execute ordinary plan operators and observe the completed root.
        pub fn observeQuery(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, root: u16, snap: storage.Snapshot, session: *const value_module.Session, work: *Work, committed_only: bool) Error!SelectObservation {
            const list = try executeQuery(tables, source, pool, plans, root, snap, session, work, committed_only);
            return .{ .operation = .query_plan, .rows = list.count };
        }

        fn executeQuery(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, root: u16, snap: storage.Snapshot, session: *const value_module.Session, work: *Work, committed_only: bool) Error!List {
            var settled: Settled = .{};
            defer settled.restore(pool);
            const literal = try settle(tables, source, pool, plans, root, snap, session, work, committed_only, &settled);
            return executeSettled(tables, source, pool, plans, root, snap, session, work, committed_only, literal);
        }

        fn executeSettled(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, root: u16, snap: storage.Snapshot, session: *const value_module.Session, work: *Work, committed_only: bool, literal: bool) Error!List {
            work.reset();
            const active = work.setupValues(session);
            var runner: Query = .{ .tables = tables, .source = source, .pool = pool, .plans = plans, .snap = snap, .session = &active, .work = work, .committed_only = committed_only, .memo_allowed = true, .settled_root = if (literal) root else none };
            runner.hook = .{ .ptr = &runner, .run = Query.subquery };
            return runner.run(root, null);
        }

        // ---- statement constants (planner lane) ----------------------------

        /// Expression nodes rewritten for one run of a statement, and what
        /// they held: restored when the run ends, whatever its outcome, so
        /// the bound statement is what the binder left for the next run.
        const Settled = struct {
            ids: [2 * B.constant_capacity]u16 = undefined,
            saved: [2 * B.constant_capacity]ast.Node = undefined,
            count: usize = 0,

            fn set(self: *Settled, pool: *const Ast.Pool, id: u16, node: ast.Node) void {
                const slot: *ast.Node = @constCast(&pool.nodes[id]);
                self.ids[self.count] = id;
                self.saved[self.count] = slot.*;
                self.count += 1;
                slot.* = node;
            }

            fn restore(self: *Settled, pool: *const Ast.Pool) void {
                while (self.count != 0) {
                    self.count -= 1;
                    const slot: *ast.Node = @constCast(&pool.nodes[self.ids[self.count]]);
                    slot.* = self.saved[self.count];
                }
            }
        };

        /// The integer bound that makes `column op bound` equal
        /// `column::numeric op value` for every integer: floor for > and
        /// <=, ceiling for >= and <. Null for NaN, infinities and values
        /// outside bigint.
        fn integerBound(op: ast.Op, value: *const numeric_module.Numeric) ?i64 {
            if (value.special != .finite) return null;
            const ceiling = switch (op) {
                .gt, .le => false,
                .ge, .lt => true,
                else => return null,
            };
            const whole = Io.Numerics.directedInteger(value, ceiling) catch return null;
            return Io.Numerics.toInt(&whole, -9223372036854775808, 9223372036854775807) catch null;
        }

        /// Evaluates the root block's statement constants (binder
        /// rootConstants) and rewrites each into an integer literal for
        /// this run: an uncorrelated scalar subquery has one value under
        /// the statement's snapshot, so the block may read it as the
        /// literal and run exactly as it would with the literal written
        /// out. True when every subquery the root block evaluates is now a
        /// literal. A subquery that fails here, or yields NULL or a value
        /// with no integer form, is left as it is: the block decides when
        /// (and whether) it is evaluated, as before.
        fn settle(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, plans: *const B.Plans, root: u16, snap: storage.Snapshot, session: *const value_module.Session, work: *Work, committed_only: bool, settled: *Settled) Error!bool {
            if (plans.constant_root != root or plans.constant_count == 0 or work.written_only) return false;
            work.reset();
            const active = work.setupValues(session);
            var runner: Query = .{ .tables = tables, .source = source, .pool = pool, .plans = plans, .snap = snap, .session = &active, .work = work, .committed_only = committed_only, .memo_allowed = true };
            runner.hook = .{ .ptr = &runner, .run = Query.subquery };
            if (runner.poolState() == .effects) return false;
            const ctx = runner.context(null);
            var every = true;
            for (plans.constants[0..plans.constant_count]) |constant| {
                const sub = pool.nodes[constant.node];
                const cell = Query.subquery(&runner, &ctx, constant.node) catch |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit, error.WouldBlock, error.DeadlockDetected, error.StackDepthExceeded, error.InternalError, error.SerializationFailure => return err,
                    else => {
                        every = false;
                        continue;
                    },
                };
                var literal: ast.Node = .{ .kind = .int_literal, .ty = sub.ty, .constant = true, .next = sub.next };
                if (constant.compare == none) {
                    if (cell != .integer) {
                        every = false;
                        continue;
                    }
                    literal.integer = cell.integer;
                    settled.set(pool, constant.node, literal);
                    continue;
                }
                // `column::numeric op subquery`: the integer bound on the
                // column itself (the operator mirrored when the subquery
                // is the left operand).
                var comparison = pool.nodes[constant.compare];
                const op: ast.Op = if (!constant.flipped) comparison.op else switch (comparison.op) {
                    .lt => .gt,
                    .le => .ge,
                    .gt => .lt,
                    .ge => .le,
                    else => comparison.op,
                };
                const bound = if (cell == .numeric) integerBound(op, &cell.numeric) else null;
                if (bound == null) {
                    every = false;
                    continue;
                }
                literal.integer = bound.?;
                literal.ty = pool.nodes[constant.column].ty;
                if (constant.flipped) comparison.b = constant.column else comparison.a = constant.column;
                settled.set(pool, constant.node, literal);
                settled.set(pool, constant.compare, comparison);
            }
            return every and plans.constants_cover;
        }

        pub fn rowAt(work: *const Work, list: List, index: usize) [*]const V.Cell {
            return work.cells[work.refs[list.start + index]..].ptr;
        }

        pub fn resetWork(work: *Work) void {
            work.reset();
        }

        /// Reserves `count` statement-lifetime cells (RETURNING staging).
        pub fn stageCells(work: *Work, count: usize) Error!usize {
            if (work.cell_high - work.cell_low < count) return work.short(.work_cells);
            const at = work.cell_low;
            work.cell_low += count;
            return at;
        }

        pub const Candidates = union(enum) { scan, empty, slot: struct { row: u32, version: u32 } };

        /// Restrict rotation to physical projections over one source. Joins,
        /// grouping, DISTINCT, windows and explicit ordering keep their paths.
        pub fn synchronizedProjection(plan: *const B.Plan) bool {
            return plan.source_count == 1 and !plan.general_join and !plan.correlated and !plan.grouped and
                plan.order_count == 0 and plan.window_count == 0 and plan.distinct == .none and plan.sources[0].sample_method == 0;
        }

        /// WHERE keeps a row only when the predicate is TRUE.
        pub fn keep(ctx: *E.Context, where: u16, row: ?*const E.Row) Error!bool {
            if (where == none) return true;
            ctx.row = row;
            return (try E.truth(ctx, where)) == true;
        }

        /// Evaluates a top-level `pk = constant` once and probes the index
        /// under the statement snapshot.
        pub fn candidates(ctx: *E.Context, table: *const S.Table, key: u16, snap: storage.Snapshot) Error!Candidates {
            if (key == none) return .scan;
            ctx.row = null;
            const value = try E.eval(ctx, key);
            if (value == .null_value) return .empty;
            const version = S.lookupVersionAt(table, &value, snap) orelse return .empty;
            return .{ .slot = .{ .row = table.versions[version].rowSlot(), .version = version } };
        }

        /// Plain SELECT: candidates are emitted as read.
        pub const NoLock = struct {
            pub const active = false;
            pub fn lock(_: @This(), _: usize, version: u32) Error!?u32 {
                return version;
            }
        };

        fn simple(pool: *const Ast.Pool, id: u16) bool {
            return pool.nodes[id].kind == .column;
        }

        fn repeatablePool(pool: *const Ast.Pool) bool {
            for (pool.nodes[0..pool.len]) |node| switch (node.kind) {
                .function => if (!ast.canRepeatFunction(node.func)) return false,
                .scalar_subquery, .exists_subquery, .in_subquery => return false,
                else => {},
            };
            return true;
        }

        /// A strict leading column makes later column sort keys irrelevant.
        /// A visible subset of this physical order remains ordered at every
        /// snapshot. NULLs/ties/key updates invalidate the stored proof.
        fn layoutOrder(table: *const S.Table, pool: *const Ast.Pool, query: *const B.Select) ?bool {
            const node = &pool.nodes[query.order[0].expr];
            const reverse = switch (table.column_order[node.column].state) {
                .increasing => query.order[0].descending,
                .decreasing => !query.order[0].descending,
                .one => if (table.row_high <= 1) false else return null,
                .empty => if (table.row_high == 0) false else return null,
                .unordered => return null,
            };
            if (!repeatablePool(pool)) return null;
            return reverse;
        }

        /// The computed sort keys of the two rows a bounded ORDER BY
        /// compares most (planner lane): the row being offered and the
        /// worst row kept. Each row's keys are evaluated once, when it is
        /// offered; a comparison then reads them instead of evaluating
        /// both rows' expressions again.
        const KeyMemo = struct {
            const width = @min(config.columns, 4);
            const empty: u32 = 0xffffffff;
            versions: [2]u32 = .{ empty, empty },
            last: u1 = 0,
            cells: [2][width]V.Cell = undefined,

            /// The keys of row `version` that are not plain columns,
            /// evaluated on first sight.
            fn row(memo: *KeyMemo, sorter: *const Sorter, version: u32) Error!*const [width]V.Cell {
                for (0..2) |slot| if (memo.versions[slot] == version) {
                    memo.last = @intCast(slot);
                    return &memo.cells[slot];
                };
                const slot: u1 = 1 - memo.last;
                memo.versions[slot] = empty;
                sorter.ctx.row = S.borrowVersionRow(sorter.table, version, sorter.row_scratch);
                for (sorter.query.order[0..sorter.query.order_count], 0..) |*key, index| {
                    if (sorter.ctx.pool.nodes[key.expr].kind != .column) memo.cells[slot][index] = try E.eval(sorter.ctx, key.expr);
                }
                memo.versions[slot] = version;
                memo.last = slot;
                return &memo.cells[slot];
            }
        };

        const Sorter = struct {
            ctx: *E.Context,
            table: *const S.Table,
            query: *const B.Select,
            row_scratch: *S.VersionRowScratch,
            memo: ?*KeyMemo = null,

            pub fn order(self: *const Sorter, left: u32, right: u32) Error!i8 {
                try self.ctx.session.checkpoint();
                for (self.query.order[0..self.query.order_count], 0..) |*key, index| {
                    const node = &self.ctx.pool.nodes[key.expr];
                    var av: V.Cell = undefined;
                    var bv: V.Cell = undefined;
                    const a: *const V.Cell = if (node.kind == .column) S.borrowVersionCell(self.table, left, node.column, &av) else if (self.memo) |memo| &(try memo.row(self, left))[index] else blk: {
                        self.ctx.row = S.borrowVersionRow(self.table, left, self.row_scratch);
                        av = try E.eval(self.ctx, key.expr);
                        break :blk &av;
                    };
                    const b: *const V.Cell = if (node.kind == .column) S.borrowVersionCell(self.table, right, node.column, &bv) else if (self.memo) |memo| &(try memo.row(self, right))[index] else blk: {
                        self.ctx.row = S.borrowVersionRow(self.table, right, self.row_scratch);
                        bv = try E.eval(self.ctx, key.expr);
                        break :blk &bv;
                    };
                    const nulls_first = key.nulls_first orelse (config.nulls_first_ascending != key.descending);
                    const result: i8 = if (a.* == .null_value or b.* == .null_value) blk: {
                        if (a.* == .null_value and b.* == .null_value) break :blk 0;
                        break :blk if ((a.* == .null_value) == nulls_first) -1 else 1;
                    } else blk: {
                        const value = V.compare(a, b);
                        break :blk if (key.descending) -value else value;
                    };
                    if (result != 0) return result;
                }
                return 0;
            }

            /// Stable bottom-up merge sort over version indices.
            fn sort(self: *const Sorter, items: []u32) Error!void {
                var scratch: [types.workRows(config)]u32 = undefined;
                _ = try sort_module.mergeSort(items, scratch[0..items.len], self);
            }
        };

        const StableSorter = struct {
            base: *const Sorter,
            pub fn order(self: *const StableSorter, left: u32, right: u32) Error!i8 {
                const result = try self.base.order(left, right);
                if (result != 0) return result;
                const a = self.base.table.versions[left].rowLink();
                const b = self.base.table.versions[right].rowLink();
                return if (a < b) -1 else if (a > b) 1 else 0;
            }
        };

        const IntegerKey = struct { rank: u64, null_rank: bool };
        const IntegerEntry = struct {
            keys: [config.columns]IntegerKey = undefined,
            version: u32,
            ordinal: u32,
        };
        const IntegerOrder = struct { column: u16, descending: bool, nulls_first: bool, nonnull: bool };
        const IntegerSorter = struct {
            entries: []const IntegerEntry,
            count: usize,
            session: *const value_module.Session,
            pub fn order(self: *const IntegerSorter, left: u32, right: u32) Error!i8 {
                try self.session.checkpoint();
                const a = &self.entries[left];
                const b = &self.entries[right];
                for (0..self.count) |column| {
                    const x = a.keys[column];
                    const y = b.keys[column];
                    if (x.null_rank != y.null_rank) return if (x.null_rank) 1 else -1;
                    if (x.rank != y.rank) return if (x.rank < y.rank) -1 else 1;
                }
                return if (a.ordinal < b.ordinal) -1 else if (a.ordinal > b.ordinal) 1 else 0;
            }
        };

        fn integerOrder(pool: *const Ast.Pool, query: *const B.Select) bool {
            for (query.order[0..query.order_count]) |key| {
                const node = &pool.nodes[key.expr];
                if (node.kind != .column or !value_module.integral(node.ty)) return false;
            }
            return query.order_count != 0;
        }

        /// Evaluate column keys once per qualifying row, then compare compact
        /// cached ranks. The heap moves only slot IDs; one spare key slot is
        /// recycled on rejection/replacement. NULL placement and stable row-slot
        /// order match Sorter/StableSorter. Keep this stack frame off point reads.
        /// A stored key that beats the heap root: strictly better, so a later
        /// slot equal to the root never displaces it (slot order breaks ties).
        /// Offsets order like their values; width 8 stores the raw i64.
        inline fn topKBeats(comptime T: type, value: T, root: T, descending: bool) bool {
            if (T == u64) {
                const signed: i64 = @bitCast(value);
                const worst: i64 = @bitCast(root);
                return if (descending) signed > worst else signed < worst;
            }
            return if (descending) value > root else value < root;
        }

        /// The projected integer top-K over a committed, current, NOT NULL key:
        /// the key column is read in place at its stored width, and once the
        /// heap is full a 64-slot block keeps only the slots that beat its
        /// root before any rank is built.
        fn projectedTopK(comptime T: type, ctx: *E.Context, table: *const S.Table, column: S.ScanColumn, descending: bool, nulls_first: bool,
            count: usize, entries: []IntegerEntry, indices: []u32, used: *usize, spare: *u32, sorter: *const IntegerSorter, stats: *ReadStats,
            predicates: []const Query.CompactPredicate, rest: []const LaterKey) Error!void {
            const stored: [*]const T = @ptrCast(@alignCast(column.bytes));
            const dense = table.summary.rows == @as(i64, @intCast(table.scan_high));
            stats.scan_bytes += table.row_high * @sizeOf(T);
            var root: T = 0;
            var block: usize = 0;
            while (block < table.row_high) : (block += 64) {
                const block_count = @min(@as(usize, 64), table.row_high - block);
                try ctx.session.checkpoints(block_count);
                var live = Query.liveMask(table, block, block_count, dense);
                if (used.* == count) {
                    var better: u64 = 0;
                    if (block_count == 64 and comptime builtin.zig_backend == .stage2_llvm) {
                        // One data-parallel compare of 64 stored keys with the root.
                        const Lane = if (T == u64) i64 else T;
                        const keys: @Vector(64, Lane) = @bitCast(@as(@Vector(64, T), stored[block..][0..64].*));
                        const worst: @Vector(64, Lane) = @splat(@as(Lane, @bitCast(root)));
                        // With later keys a tie on the first one may still win.
                        const beats: @Vector(64, bool) = if (rest.len == 0)
                            (if (descending) keys > worst else keys < worst)
                        else if (descending) keys >= worst else keys <= worst;
                        better = @bitCast(beats);
                        if (comptime builtin.cpu.arch.endian() == .big) better = @bitReverse(better);
                    } else for (stored[block..][0..block_count], 0..) |value, bit| {
                        better |= @as(u64, @intFromBool(topKBeats(T, value, root, descending) or (rest.len != 0 and value == root))) << @intCast(bit);
                    }
                    live &= better;
                }
                // A WHERE of compact comparisons (top_n.sig): judged on the
                // stored columns of the rows still in the running only.
                if (live != 0) live = topKFilterMask(table, block, block_count, live, predicates);
                while (live != 0) {
                    const slot = block + @ctz(live);
                    live &= live - 1;
                    const value = stored[slot];
                    const full = used.* == count;
                    if (full and !topKBeats(T, value, root, descending) and (rest.len == 0 or value != root)) continue;
                    const decoded: i64 = if (T == u64) @bitCast(value) else column.base +% @as(i64, @intCast(value));
                    var rank = @as(u64, @bitCast(decoded)) ^ 0x8000000000000000;
                    if (descending) rank = ~rank;
                    const candidate: u32 = if (full) spare.* else @intCast(used.*);
                    const entry = &entries[candidate];
                    entry.version = @intCast(slot);
                    entry.ordinal = @intCast(slot + 1);
                    entry.keys[0] = .{ .rank = rank, .null_rank = nulls_first };
                    for (rest, 1..) |later, position| {
                        var later_rank = @as(u64, @bitCast(later.column.get(slot))) ^ 0x8000000000000000;
                        if (later.descending) later_rank = ~later_rank;
                        entry.keys[position] = .{ .rank = later_rank, .null_rank = later.nulls_first };
                    }
                    // A first-key tie with the root: decided on the later
                    // keys, a full tie by slot order (this slot is later).
                    if (full and rest.len != 0 and try sorter.order(candidate, indices[0]) >= 0) continue;
                    const removed = try sort_module.offerTopKSlot(indices[0..count], used, candidate, sorter);
                    if (full) spare.* = removed;
                    if (used.* == count) root = stored[entries[indices[0]].version];
                }
            }
        }

        /// A NOT NULL integer sort key after the first, read in place.
        const LaterKey = struct { column: S.ScanColumn, descending: bool, nulls_first: bool };

        noinline fn integerTopK(ctx: *E.Context, table: *const S.Table, row_scratch: *S.VersionRowScratch, query: *const B.Select, snap: storage.Snapshot, indices: []u32, committed_only: bool, stats: *ReadStats, comptime projected: bool) Error!usize {
            var entries: [integer_topk_capacity + 1]IntegerEntry = undefined;
            var keys: [config.columns]IntegerOrder = undefined;
            const current = committed_only and table.summary.valid and table.summary.csn <= snap.csn;
            for (query.order[0..query.order_count], 0..) |key, column| {
                const index = ctx.pool.nodes[key.expr].column;
                const nonnull = table.columns[index].not_null or (current and table.summary.columns[index].nonnull == table.summary.rows);
                keys[column] = .{ .column = index, .descending = key.descending,
                    .nulls_first = key.nulls_first orelse (config.nulls_first_ascending != key.descending), .nonnull = nonnull };
                stats.nonnull_sort_keys += @intFromBool(nonnull);
            }
            const count: usize = @intCast(query.limit);
            if (count == 0) return 0;
            var used: usize = 0;
            var spare: u32 = @intCast(count);
            const sorter: IntegerSorter = .{ .entries = &entries, .count = query.order_count, .session = ctx.session };
            const projected_values: S.ScanColumn = if (projected) S.scanColumn(table, keys[0].column) else undefined;
            var predicates: [config.predicates]Query.CompactPredicate = undefined;
            var predicate_count: usize = 0;
            if (projected and !Query.compactPredicates(ctx.pool, query.where, table, &predicates, &predicate_count, ctx.session)) return error.InternalError;
            var later: [config.columns]LaterKey = undefined;
            const later_count: usize = if (projected) query.order_count - 1 else 0;
            for (keys[1..][0..later_count], later[0..later_count]) |key, *item| item.* = .{ .column = S.scanColumn(table, key.column), .descending = key.descending, .nulls_first = key.nulls_first };
            if (projected) {
                stats.projected_topk_scans += 1;
                const descending = keys[0].descending;
                const nulls_first = keys[0].nulls_first;
                switch (projected_values.width) {
                    1 => try projectedTopK(u8, ctx, table, projected_values, descending, nulls_first, count, &entries, indices, &used, &spare, &sorter, stats, predicates[0..predicate_count], later[0..later_count]),
                    2 => try projectedTopK(u16, ctx, table, projected_values, descending, nulls_first, count, &entries, indices, &used, &spare, &sorter, stats, predicates[0..predicate_count], later[0..later_count]),
                    4 => try projectedTopK(u32, ctx, table, projected_values, descending, nulls_first, count, &entries, indices, &used, &spare, &sorter, stats, predicates[0..predicate_count], later[0..later_count]),
                    else => try projectedTopK(u64, ctx, table, projected_values, descending, nulls_first, count, &entries, indices, &used, &spare, &sorter, stats, predicates[0..predicate_count], later[0..later_count]),
                }
            }
            // The projected scan ran above; the row loop serves the version path.
            rows: for (0..if (projected) 0 else table.row_high) |slot| {
                try ctx.session.checkpoint();
                const full = used == count;
                var projected_rank: u64 = undefined;
                const version: u32 = if (projected) blk: {
                    if (table.scan_live[slot] == 0) continue;
                    projected_rank = @as(u64, @bitCast(projected_values.get(slot))) ^ 0x8000000000000000;
                    if (keys[0].descending) projected_rank = ~projected_rank;
                    // Slot order breaks ties in both paths. A later slot
                    // matching the heap root cannot displace it.
                    if (full and projected_rank >= entries[indices[0]].keys[0].rank) continue;
                    break :blk @intCast(slot);
                } else blk: {
                    const visible = S.visibleAt(table, slot, snap) orelse continue;
                    if (!try keep(ctx, query.where, S.borrowVersionRow(table, visible, row_scratch))) continue;
                    break :blk visible;
                };
                const candidate: u32 = if (used < count) @intCast(used) else spare;
                const entry = &entries[candidate];
                entry.version = version;
                entry.ordinal = if (projected) @intCast(slot + 1) else table.versions[version].rowLink();
                var relation: i8 = 0;
                if (projected) {
                    entry.keys[0] = .{ .rank = projected_rank, .null_rank = keys[0].nulls_first };
                } else for (keys[0..query.order_count], 0..) |key, column| {
                    var temporary: V.Cell = undefined;
                    const value = S.borrowVersionCell(table, version, key.column, &temporary);
                    const is_null = !key.nonnull and value.* == .null_value;
                    var rank: u64 = if (is_null) 0 else @as(u64, @bitCast(value.integer)) ^ 0x8000000000000000;
                    if (!is_null and key.descending) rank = ~rank;
                    const normalized: IntegerKey = .{ .rank = rank, .null_rank = if (is_null) !key.nulls_first else key.nulls_first };
                    // The cached heap root is the worst retained row. Reject
                    // at its first decisive column before reading later keys
                    // or writing a spare entry for a losing candidate.
                    if (full and relation == 0) {
                        const worst = entries[indices[0]].keys[column];
                        relation = if (normalized.null_rank != worst.null_rank)
                            (if (normalized.null_rank) @as(i8, 1) else -1)
                        else if (normalized.rank < worst.rank) -1 else if (normalized.rank > worst.rank) 1 else 0;
                        if (relation > 0) continue :rows;
                    }
                    entry.keys[column] = normalized;
                }
                if (!projected and full and relation == 0 and entry.ordinal >= entries[indices[0]].ordinal) continue;
                const removed = try sort_module.offerTopKSlot(indices[0..count], &used, candidate, &sorter);
                if (full) spare = removed;
            }
            for (indices[0..used]) |*id| {
                const selected = entries[id.*].version;
                id.* = if (projected) S.visibleAt(table, selected, snap) orelse unreachable else selected;
            }
            return used;
        }

        /// No WHERE, or one made only of comparisons the compact masks
        /// decide exactly (non-NULL integer columns against constants).
        fn topKFilterable(pool: *const Ast.Pool, table: *const S.Table, where: u16, session: *const value_module.Session) bool {
            if (where == none) return true;
            var predicates: [config.predicates]Query.CompactPredicate = undefined;
            var count: usize = 0;
            if (!Query.compactPredicates(pool, where, table, &predicates, &count, session)) return false;
            for (predicates[0..count]) |predicate| if (!predicate.nonnull or predicate.membership != null) return false;
            return true;
        }

        /// The rows of `live` (a block of 64 slots from `block`) that every
        /// predicate keeps.
        fn topKFilterMask(table: *const S.Table, block: usize, count: usize, live: u64, predicates: []const Query.CompactPredicate) u64 {
            var mask = live;
            for (predicates) |predicate| {
                if (mask == 0) break;
                var rejected: usize = 0;
                mask = if (@popCount(mask) <= 8) Query.sparseComparisonMask(table, block, mask, predicate) else mask & Query.predicateMask(table, block, count, predicate, &rejected);
            }
            return mask;
        }

        fn canProjectIntegerTopK(table: *const S.Table, pool: *const Ast.Pool, query: *const B.Select,
            snap: storage.Snapshot, committed_only: bool, session: *const value_module.Session) bool {
            if (comptime !S.compact_enabled) return false;
            // The published live map agrees with visibility at this
            // snapshot. Resolve versions only for the retained slots.
            if (!S.hasCompactScan(table) or !committed_only or !table.summary.valid or
                table.summary.csn > snap.csn or table.scan_high != table.row_high or
                table.truncate_csn > snap.csn or snap.own(table.pending_truncate.owner) or
                query.order_count == 0 or query.order_count > config.columns or !topKFilterable(pool, table, query.where, session)) return false;
            for (query.order[0..query.order_count]) |key| {
                const column = pool.nodes[key.expr].column;
                if (!table.columns[column].not_null and table.summary.columns[column].nonnull != table.summary.rows) return false;
            }
            return true;
        }

        const KeyInterval = struct { low: i128, high: i128, exact: bool = true };
        fn restrictKeys(ctx: *E.Context, id: u16, column: usize, interval: *KeyInterval) Error!void {
            if (id == none) return;
            const node = &ctx.pool.nodes[id];
            if (node.kind == .and_op) {
                try restrictKeys(ctx, node.a, column, interval);
                try restrictKeys(ctx, node.b, column, interval);
                return;
            }
            if (node.kind != .binary) { interval.exact = false; return; }
            switch (node.op) { .eq, .lt, .le, .gt, .ge => {}, else => { interval.exact = false; return; } }
            const a = &ctx.pool.nodes[node.a];
            const b = &ctx.pool.nodes[node.b];
            var expression: u16 = undefined;
            var op = node.op;
            if (a.kind == .column and a.level == 0 and a.relation == 0 and a.column == column and b.constant) expression = node.b
            else if (b.kind == .column and b.level == 0 and b.relation == 0 and b.column == column and a.constant) {
                expression = node.a;
                op = switch (op) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => op };
            } else { interval.exact = false; return; }
            const value = try E.eval(ctx, expression);
            if (value != .integer) { interval.exact = false; return; }
            const key: i128 = value.integer;
            switch (op) {
                // Explicit comparisons also lower on the native AArch64
                // backend, whose min/max intrinsic currently stops at 64 bits.
                .eq => { if (interval.low < key) interval.low = key; if (interval.high > key) interval.high = key; },
                .lt => { if (interval.high > key - 1) interval.high = key - 1; },
                .le => { if (interval.high > key) interval.high = key; },
                .gt => { if (interval.low < key + 1) interval.low = key + 1; },
                .ge => { if (interval.low < key) interval.low = key; },
                else => unreachable,
            }
        }

        /// Uniqueness + N keys inside an N-wide integral interval proves
        /// density, regardless of physical layout. Probe in ORDER BY direction.
        /// A bounded failed speculation retries the ordinary scan, charging all
        /// work already done. Only repeatable plans may take this path.
        noinline fn densePrimaryScan(ctx: *E.Context, table: *const S.Table, row_scratch: *S.VersionRowScratch, query: *const B.Select, snap: storage.Snapshot, indices: []u32, committed_only: bool, stats: *ReadStats) Error!?usize {
            if (config.ordered_probe_rows == 0 or !committed_only or !table.summary.valid or table.summary.csn > snap.csn) return null;
            const column = table.primary_column orelse return null;
            const key = &ctx.pool.nodes[query.order[0].expr];
            if (key.column != column or !value_module.integral(key.ty) or !repeatablePool(ctx.pool)) return null;
            const bounds = table.summary.primary_bounds;
            if (!bounds.known or @as(i128, bounds.high) - bounds.low + 1 != table.summary.rows) return null;
            var interval: KeyInterval = .{ .low = bounds.low, .high = bounds.high };
            try restrictKeys(ctx, query.where, column, &interval);
            const reverse = query.order[0].descending;
            var current = if (reverse) interval.high else interval.low;
            const budget = @min(config.ordered_probe_rows, @max(@as(usize, 256), @as(usize, @intCast(query.limit)) * 128));
            // Do not replace a small broad sequential scan with random probes
            // when a residual predicate may require the entire key interval.
            if (!interval.exact and @as(i128, table.summary.rows) <= budget and interval.high - interval.low + 1 > @divTrunc(@as(i128, table.summary.rows), 4)) return null;
            stats.key_walks += 1;
            var probes: usize = 0;
            var found: usize = 0;
            while (current >= interval.low and current <= interval.high) : (current += if (reverse) @as(i128, -1) else 1) {
                if (probes == budget) { stats.key_fallbacks += 1; return null; }
                try ctx.session.checkpoint();
                probes += 1;stats.key_probes += 1;
                const value: V.Cell = .{ .integer = @intCast(current) };
                const version = S.lookupVersionAt(table, &value, snap) orelse { stats.key_fallbacks += 1; return null; };
                if (!try keep(ctx, query.where, S.borrowVersionRow(table, version, row_scratch))) continue;
                indices[found] = version;found += 1;
                if (found >= query.limit) break;
            }
            stats.key_successes += 1;
            return found;
        }

        fn projectedFilterInputs(pool: *const Ast.Pool, table: *const S.Table, query: *const B.Select,
            snap: storage.Snapshot, committed_only: bool, predicates: []Query.CompactPredicate, session: ?*const value_module.Session) ?usize {
            if (comptime !S.compact_enabled) return null;
            if (!S.hasCompactScan(table) or !committed_only or !table.summary.valid or table.summary.csn > snap.csn or
                table.scan_high != table.row_high or query.where == none or query.order_count != 0 or
                query.limit != 0xffffffffffffffff) return null;
            var count: usize = 0;
            if (!Query.compactPredicates(pool, query.where, table, predicates, &count, session) or count == 0) return null;
            for (predicates[0..count]) |predicate| if (!predicate.nonnull) return null;
            return count;
        }

        pub const projected_cache_columns: usize = @min(config.columns, 4);

        pub fn cacheableProjectedFilter(pool: *const Ast.Pool, table: *const S.Table, query: *const B.Select,
            snapshot: storage.Snapshot, min_scan_rows: usize) bool {
            if (query.key != none or query.lock.strength != .none or query.has_nominal_types or
                query.count == 0 or query.count > projected_cache_columns or table.row_high < min_scan_rows) return false;
            var predicates: [config.predicates]Query.CompactPredicate = undefined;
            const used = projectedFilterInputs(pool, table, query, snapshot, true, &predicates, null) orelse return false;
            // The read cache keeps its admitted shapes: single comparisons only.
            for (predicates[0..used]) |predicate| if (predicate.list_count != 0) return false;
            for (query.targets[0..query.count]) |id| {
                const node = &pool.nodes[id];
                if (node.kind != .column or node.level != 0 or node.relation != 0 or
                    !value_module.integral(node.ty) or
                    table.summary.columns[node.column].nonnull != table.summary.rows) return false;
            }
            return true;
        }

        const max_filter_chunks: usize = 1024;
        const FilterLaneStats = struct { rows: usize = 0, charged: usize = 0, rejected: usize = 0, bytes: usize = 0 };

        /// projectedFilterScan over lanes. Each lane fills its own region of
        /// caller scratch; chunk records restore the sequential (physical
        /// scan) order when the regions are concatenated.
        const FilterLanes = struct {
            table: *const S.Table,
            predicates: []const Query.CompactPredicate,
            snap: storage.Snapshot,
            /// Emit live slots instead of their visible versions (the
            /// projection is current, so a live slot is exactly a visible row).
            slots: bool = false,
            dense: bool,
            first: usize,
            high: usize,
            out: []u32,
            region: usize,
            used: [max_scan_lanes]usize = @splat(0),
            chunk_lane: [max_filter_chunks]u8 = undefined,
            chunk_from: [max_filter_chunks]u32 = undefined,
            chunk_count: [max_filter_chunks]u32 = undefined,
            stats: [max_scan_lanes]FilterLaneStats = @splat(.{}),
            fn begin(_: *FilterLanes, _: usize) void {}
            fn physical(scan: *FilterLanes, index: usize, from: usize, to: usize, lane_stats: *FilterLaneStats) bool {
                const table = scan.table;
                const region = scan.out[index * scan.region ..][0..scan.region];
                var local: [config.predicates]Query.CompactPredicate = undefined;
                @memcpy(local[0..scan.predicates.len], scan.predicates);
                const predicates = local[0..scan.predicates.len];
                var probe: Query.PresenceProbe = .{};
                var block = from;
                while (block < to) : (block += 64) {
                    const count = @min(@as(usize, 64), to - block);
                    var mask = Query.liveMask(table, block, count, scan.dense);
                    lane_stats.rows += @popCount(mask);
                    for (predicates, 0..) |predicate, position| {
                        const selected = @popCount(mask);
                        lane_stats.charged += selected;
                        const sparse = selected <= 8;
                        lane_stats.bytes += @as(usize, if (sparse) selected else count) * S.scanColumn(table, predicate.column).width;
                        var rejected: usize = 0;
                        mask = if (sparse) Query.sparseComparisonMask(table, block, mask, predicate) else mask & Query.predicateMask(table, block, count, predicate, &rejected);
                        lane_stats.rejected += rejected;
                        if (!sparse) probe.note(predicates, position, rejected != 0);
                        if (mask == 0) break;
                    }
                    while (mask != 0) {
                        const slot = block + @ctz(mask);
                        mask &= mask - 1;
                        const version: u32 = if (scan.slots) @intCast(slot) else S.visibleAt(table, slot, scan.snap) orelse continue;
                        if (scan.used[index] == region.len) return false;
                        region[scan.used[index]] = version;
                        scan.used[index] += 1;
                    }
                }
                return true;
            }
            fn range(scan: *FilterLanes, index: usize, chunk: usize, start: usize, end: usize) bool {
                var lane_stats = scan.stats[index];
                defer scan.stats[index] = lane_stats;
                const from = scan.used[index];
                // Logical positions follow the (possibly synchronized) physical
                // scan: [first, high) then [0, first). Both are 64-aligned.
                const a = scan.first + start;
                const b = scan.first + end;
                if (a >= scan.high) {
                    if (!scan.physical(index, a - scan.high, b - scan.high, &lane_stats)) return false;
                } else if (b <= scan.high) {
                    if (!scan.physical(index, a, b, &lane_stats)) return false;
                } else {
                    if (!scan.physical(index, a, scan.high, &lane_stats)) return false;
                    if (!scan.physical(index, 0, b - scan.high, &lane_stats)) return false;
                }
                scan.chunk_lane[chunk] = @intCast(index);
                scan.chunk_from[chunk] = @intCast(from);
                scan.chunk_count[chunk] = @intCast(scan.used[index] - from);
                return true;
            }
        };

        fn laneFilterScan(ctx: *E.Context, table: *const S.Table, predicates: []const Query.CompactPredicate, snap: storage.Snapshot,
            indices: []u32, scratch: []u32, hook: LaneHook, synchronize_scan: bool, stats: *ReadStats, slots: bool) Error!?usize {
            const rows = table.row_high;
            var helpers = @min(@min(hook.helpers, max_scan_lanes - 1), (rows / lane_min_rows) -| 1);
            // Every lane's region holds the whole result, so a full region is
            // exactly the sequential scan's WorkspaceCapacity.
            helpers = @min(helpers, (scratch.len / @max(indices.len, 1)) -| 1);
            const chunk_rows = @max(lane_chunk_rows, ((rows + max_filter_chunks - 1) / max_filter_chunks + 63) & ~@as(usize, 63));
            if (helpers == 0 or indices.len == 0 or indices.len > 0xffffffff) return null;
            const physical = S.PhysicalScan.init(table, synchronize_scan);
            if (physical.start % 64 != 0) return null;
            var scan: FilterLanes = .{ .table = table, .predicates = predicates, .snap = snap, .slots = slots,
                .dense = table.summary.rows >= 0 and @as(u64, @intCast(table.summary.rows)) == table.scan_high,
                .first = physical.start, .high = rows, .out = scratch, .region = indices.len };
            const lanes = driveLanes(FilterLanes, &scan, ctx.session, hook, rows, helpers, chunk_rows) catch |err| switch (err) {
                // A region filled up: the result exceeds the workspace.
                error.WorkspaceCapacity => return error.WorkspaceCapacity,
                else => return err,
            };
            var charged: usize = 0;
            for (scan.stats[0..lanes]) |lane_stats| {
                stats.projected_filter_rows += lane_stats.rows;
                stats.scan_bytes += lane_stats.bytes;
                charged += lane_stats.charged;
            }
            try ctx.session.checkpoints(charged);
            if (lanes > 1) {
                stats.lane_scans += 1;
                stats.lane_helpers += lanes - 1;
            }
            var found: usize = 0;
            const chunks = (rows + chunk_rows - 1) / chunk_rows;
            for (0..chunks) |chunk| {
                const count = scan.chunk_count[chunk];
                if (count == 0) continue;
                if (count > indices.len - found) return error.WorkspaceCapacity;
                const from = @as(usize, scan.chunk_lane[chunk]) * scan.region + scan.chunk_from[chunk];
                @memcpy(indices[found..][0..count], scratch[from..][0..count]);
                found += count;
            }
            return found;
        }

        /// Filter narrow committed integer columns first; resolve full MVCC
        /// versions only for survivors. Non-null proofs preserve AND's exact
        /// left-to-right short-circuit checkpoint count. Nullable/computed
        /// predicates and old/own-write snapshots keep the canonical path.
        noinline fn projectedFilterScan(ctx:*E.Context,table:*const S.Table,query:*const B.Select,snap:storage.Snapshot,
            indices:[]u32,committed_only:bool,synchronize_scan:bool,stats:*ReadStats,lanes:?LaneHook,scratch:[]u32,slots:bool) Error!?usize {
            var predicates:[config.predicates]Query.CompactPredicate=undefined;
            const used = projectedFilterInputs(ctx.pool, table, query, snap, committed_only, &predicates, ctx.session) orelse return null;
            stats.projected_filter_scans+=1;
            if (slots) stats.projected_filter_slots += 1;
            if (lanes) |hook| if (try laneFilterScan(ctx, table, predicates[0..used], snap, indices, scratch, hook, synchronize_scan, stats, slots)) |count| return count;
            const dense=table.summary.rows>=0 and @as(u64,@intCast(table.summary.rows))==table.scan_high;
            var found:usize=0;
            var probe: Query.PresenceProbe = .{};
            var scan = S.PhysicalScan.init(table, synchronize_scan);
            while (scan.next(table, 64)) |range| {
                const start = range.start;
                const count = range.end - start;
                // Charge dead slots too, exactly as the canonical scan does.
                try ctx.session.checkpoints(count);
                var mask=Query.liveMask(table,start,count,dense);
                stats.projected_filter_rows+=@popCount(mask);
                for(predicates[0..used],0..) |predicate,position| {
                    // Comparisons borrow their column and evaluate one literal;
                    // subsequent AND terms run only for preceding TRUE rows.
                    const selected = @popCount(mask);
                    var rejected: usize = 0;
                    try ctx.session.checkpoints(selected);
                    const sparse = selected <= 8;
                    stats.scan_bytes += @as(usize, if (sparse) selected else count) * S.scanColumn(table, predicate.column).width;
                    mask = if (sparse) Query.sparseComparisonMask(table, start, mask, predicate) else mask & Query.predicateMask(table, start, count, predicate, &rejected);
                    if (!sparse) probe.note(predicates[0..used], position, rejected != 0);
                    if(mask==0) break;
                }
                while(mask!=0) {
                    const slot=start+@ctz(mask);mask&=mask-1;
                    const version:u32=if(slots) @intCast(slot) else S.visibleAt(table,slot,snap) orelse continue;
                    if(found==indices.len) return error.WorkspaceCapacity;
                    indices[found]=version;found+=1;
                }
            }
            return found;
        }

        /// A projected filter's output can come straight from the narrow
        /// committed columns: every target is a column of a type the
        /// projection stores exactly (integers and DATE).
        fn slotProjection(pool: *const Ast.Pool, table: *const S.Table, query: *const B.Select) bool {
            if (query.count == 0 or query.has_nominal_types) return false;
            for (query.targets[0..query.count]) |id| {
                const node = &pool.nodes[id];
                if (node.kind != .column or node.level != 0 or node.relation != 0) return false;
                switch (table.columns[node.column].data_type) {
                    .integer, .integer32, .smallint, .oid, .date => {},
                    else => return false,
                }
            }
            return true;
        }

        /// Writes the Cell a version row holds for a projected value in place
        /// (tag and value only; the rest of the cell is never read).
        inline fn setProjectedCell(cell: *V.Cell, table: *const S.Table, view: S.ScanColumn, date: bool, bit: u64, slot: usize) void {
            if (table.scan_nonnull[slot] & bit == 0) {
                cell.* = .null_value;
            } else if (date) {
                cell.* = .{ .date = @intCast(view.get(slot)) };
            } else cell.* = .{ .integer = view.get(slot) };
        }

        // ---- ordered index paths (B11 wave 5) ------------------------------

        fn indexOperation(path: *const B.IndexPath) SelectOperation {
            if (path.covering) return .index_only_scan;
            return if (path.ordered or path.unique_lookup) .index_scan else .bitmap_heap_scan;
        }

        /// EXPLAIN without ANALYZE: the top node of a bound index path.
        pub fn plannedOperation(query: *const B.Select) ?SelectOperation {
            if (query.index.primary_list != none and query.table != null) {
                if (query.limit != 0xffffffffffffffff) return .limit;
                if (query.order_count != 0) return .sort;
                return .primary_lookup;
            }
            if (query.index.which == B.no_index or query.table == null) return null;
            if (query.limit != 0xffffffffffffffff) return .limit;
            if (query.order_count != 0 and !query.index.ordered) return .sort;
            return indexOperation(&query.index);
        }

        /// Evaluates the path's bounds into `span`; true when no row can
        /// match (an equality or range bound is NULL).
        fn evalSpan(ctx: *E.Context, path: *const B.IndexPath, span: *S.Span) Error!bool {
            span.eq = path.eq_count;
            for (0..path.eq_count) |i| {
                if (path.eq[i] == none) {
                    span.cells[i] = .null_value;
                    continue;
                }
                const value = try E.eval(ctx, path.eq[i]);
                if (value == .null_value) return true;
                span.cells[i] = value;
            }
            if (path.ranged) {
                span.ranged = true;
                if (path.low != none) {
                    span.low = try E.eval(ctx, path.low);
                    if (span.low == .null_value) return true;
                    span.has_low = true;
                    span.low_inclusive = path.low_inclusive;
                }
                if (path.high != none) {
                    span.high = try E.eval(ctx, path.high);
                    if (span.high == .null_value) return true;
                    span.has_high = true;
                    span.high_inclusive = path.high_inclusive;
                }
            }
            return false;
        }

        /// The distinct non-NULL values of an IN list in the index
        /// element's order (insertion sort; at most index_list_capacity).
        fn listValues(ctx: *E.Context, list: u16, option: u8, values: *[B.index_list_capacity]V.Cell) Error!usize {
            var count: usize = 0;
            var item = ctx.pool.nodes[list].b;
            while (item != none) : (item = ctx.pool.nodes[item].next) {
                const value = try E.eval(ctx, item);
                if (value == .null_value) continue;
                var at = count;
                var duplicate = false;
                while (at != 0) : (at -= 1) {
                    const order = S.keyOrder(&values[at - 1], &value, option);
                    if (order == 0) duplicate = true;
                    if (order <= 0) break;
                }
                if (duplicate) continue;
                if (count == values.len) return error.WorkspaceCapacity;
                var move = count;
                while (move > at) : (move -= 1) values[move] = values[move - 1];
                values[at] = value;
                count += 1;
            }
            return count;
        }

        fn reverseRun(items: []u32) void {
            var low: usize = 0;
            var high: usize = items.len;
            while (low + 1 < high) {
                high -= 1;
                const swap = items[low];
                items[low] = items[high];
                items[high] = swap;
                low += 1;
            }
        }

        /// Walks one span, appending the visible versions WHERE keeps. A
        /// backward walk restores heap order within runs of equal keys (a
        /// stable sort's tie order); `stop` ends at LIMIT rows.
        fn walkSpan(ctx: *E.Context, table: *const S.Table, row_scratch: *S.VersionRowScratch, path: *const B.IndexPath, where: u16, snap: storage.Snapshot, span: *const S.Span, indices: []u32, found: *usize, stop: u64, session: *const value_module.Session, stats: *ReadStats) Error!void {
            const which: usize = path.which;
            const backward = path.backward;
            var scan = S.indexScan(table, which, span, backward);
            var run_start = found.*;
            while (S.scanNext(table, which, &scan)) |version| {
                try session.checkpoint();
                stats.index_entries += 1;
                if (S.visibleAt(table, table.versions[version].rowSlot(), snap) != version) continue;
                if (!try keep(ctx, where, S.borrowVersionRow(table, version, row_scratch))) continue;
                if (backward and found.* != run_start and !S.sameIndexKey(table, which, indices[found.* - 1], version)) {
                    reverseRun(indices[run_start..found.*]);
                    if (found.* >= stop) return;
                    run_start = found.*;
                }
                if (found.* == indices.len) return error.WorkspaceCapacity;
                indices[found.*] = version;
                found.* += 1;
                if (!backward and found.* >= stop) return;
            }
            if (backward) reverseRun(indices[run_start..found.*]);
        }

        /// In-place heapsort of version handles by row slot (heap order, a
        /// scan's order). Each row contributes at most one visible version,
        /// so slots are distinct and stability is moot; no scratch.
        /// The visible versions whose primary key equals a non-NULL value
        /// of IN list `list`, in heap order without repeats (WHERE is not
        /// applied). Null when a value cannot be evaluated or `indices`
        /// overflows: the caller scans, as without the path.
        fn primaryListCandidates(ctx: *E.Context, table: *const S.Table, list: u16, snap: storage.Snapshot, indices: []u32, session: *const value_module.Session) Error!?usize {
            if (table.primary_column == null) return null;
            var found: usize = 0;
            var item = ctx.pool.nodes[list].b;
            ctx.row = null;
            while (item != none) : (item = ctx.pool.nodes[item].next) {
                const value = E.eval(ctx, item) catch |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit => return err,
                    else => return null,
                };
                try session.checkpoint();
                if (value == .null_value) continue;
                const slot = S.lookupKeyAt(table, &value, snap) orelse continue;
                const version = S.visibleAt(table, slot, snap) orelse continue;
                if (found == indices.len) return null;
                indices[found] = version;
                found += 1;
            }
            heapOrder(table, indices[0..found]);
            return dedupeSorted(indices[0..found]);
        }

        /// Drops adjacent repeats of a heap-ordered version list (one
        /// visible version per row slot); returns the new length.
        fn dedupeSorted(items: []u32) usize {
            var kept: usize = 0;
            for (items) |item| {
                if (kept != 0 and items[kept - 1] == item) continue;
                items[kept] = item;
                kept += 1;
            }
            return kept;
        }

        fn heapOrder(table: *const S.Table, items: []u32) void {
            if (items.len < 2) return;
            var start = items.len / 2;
            while (start > 0) {
                start -= 1;
                siftSlot(table, items, start, items.len);
            }
            var end = items.len;
            while (end > 1) {
                end -= 1;
                const swap = items[0];
                items[0] = items[end];
                items[end] = swap;
                siftSlot(table, items, 0, end);
            }
        }

        fn siftSlot(table: *const S.Table, items: []u32, first: usize, end: usize) void {
            var root = first;
            while (true) {
                var child = 2 * root + 1;
                if (child >= end) return;
                if (child + 1 < end and table.versions[items[child]].rowSlot() < table.versions[items[child + 1]].rowSlot()) child += 1;
                if (table.versions[items[root]].rowSlot() >= table.versions[items[child]].rowSlot()) return;
                const swap = items[root];
                items[root] = items[child];
                items[child] = swap;
                root = child;
            }
        }

        /// Equality through a hash index: the chain's visible versions
        /// WHERE keeps, in heap order.
        fn hashCandidates(ctx: *E.Context, table: *const S.Table, row_scratch: *S.VersionRowScratch, which: usize, where: u16, snap: storage.Snapshot, span: *const S.Span, indices: []u32, session: *const value_module.Session, stats: *ReadStats) Error!usize {
            var cells: [config.columns]V.Cell = @splat(.null_value);
            cells[table.indexes[which].keys[0]] = span.cells[0];
            var scan = S.hashScan(table, which, &cells);
            var found: usize = 0;
            while (S.hashNext(table, which, &cells, &scan)) |version| {
                try session.checkpoint();
                stats.index_entries += 1;
                if (S.visibleAt(table, table.versions[version].rowSlot(), snap) != version) continue;
                if (!try keep(ctx, where, S.borrowVersionRow(table, version, row_scratch))) continue;
                if (found == indices.len) return error.WorkspaceCapacity;
                indices[found] = version;
                found += 1;
            }
            heapOrder(table, indices[0..found]);
            return found;
        }

        /// Candidates of a bound index path: in index order when it serves
        /// ORDER BY, else in heap order (a scan's order). Null when a bound
        /// cannot be evaluated: the caller scans, as without the index.
        fn indexCandidates(ctx: *E.Context, table: *const S.Table, row_scratch: *S.VersionRowScratch, query: *const B.Select, snap: storage.Snapshot, indices: []u32, locking: bool, session: *const value_module.Session, stats: *ReadStats) Error!?usize {
            // Only an ordered walk without row locks can stop at LIMIT.
            const stop: u64 = if (query.index.ordered and !locking) query.limit else 0xffffffffffffffff;
            return pathCandidates(ctx, table, row_scratch, &query.index, query.where, stop, snap, indices, session, stats);
        }

        /// The visible versions of an UPDATE / DELETE target that an index
        /// path finds (wave 6 planner), in heap order: the rows a scan
        /// would visit, in the scan's order, minus rows the path rules out.
        /// WHERE is not applied here (the caller re-checks it per row, with
        /// any FROM / USING rows). Null when a bound cannot be evaluated or
        /// the candidates overflow `indices`: the caller scans instead.
        pub fn dmlCandidates(ctx: *E.Context, table: *const S.Table, path: *const B.IndexPath, snap: storage.Snapshot, indices: []u32, session: *const value_module.Session, stats: *ReadStats) Error!?usize {
            if (path.primary_list != none) {
                stats.index_scans += 1;
                return primaryListCandidates(ctx, table, path.primary_list, snap, indices, session);
            }
            if (path.which == B.no_index or !S.hasIndexHash(table, path.which) or table.indexes[path.which].hash != path.hash) return null;
            var row_scratch: S.VersionRowScratch = undefined;
            var unordered = path.*;
            unordered.ordered = false;
            unordered.backward = false;
            return pathCandidates(ctx, table, &row_scratch, &unordered, none, 0xffffffffffffffff, snap, indices, session, stats) catch |err| switch (err) {
                error.WorkspaceCapacity => null,
                else => err,
            };
        }

        /// Candidates of index path `path`, WHERE `where` applied: in index
        /// order when the path serves ORDER BY (stopping at `stop` rows),
        /// else in heap order. Null when a bound cannot be evaluated.
        fn pathCandidates(ctx: *E.Context, table: *const S.Table, row_scratch: *S.VersionRowScratch, path: *const B.IndexPath, where: u16, stop: u64, snap: storage.Snapshot, indices: []u32, session: *const value_module.Session, stats: *ReadStats) Error!?usize {
            var span: S.Span = .{};
            ctx.row = null;
            // Bounds are row-independent; a bound that fails to evaluate
            // leaves the statement (and any error a row raises) to the scan.
            const empty = evalSpan(ctx, path, &span) catch |err| switch (err) {
                error.QueryCanceled, error.QueryWorkLimit => return err,
                else => return null,
            };
            var values: [B.index_list_capacity]V.Cell = undefined;
            var value_count: usize = 0;
            var long_list = false;
            if (!empty and path.list != none) {
                const option = table.indexes[path.which].options[path.eq_count];
                value_count = listValues(ctx, path.list, option, &values) catch |err| switch (err) {
                    error.QueryCanceled, error.QueryWorkLimit => return err,
                    error.WorkspaceCapacity => blk: {
                        long_list = true;
                        break :blk 0;
                    },
                    else => return null,
                };
            }
            stats.index_scans += 1;
            if (empty) return 0;
            if (path.hash) return try hashCandidates(ctx, table, row_scratch, path.which, where, snap, &span, indices, session, stats);
            var found: usize = 0;
            if (long_list) {
                // More distinct values than listValues sorts (LIM-29): list
                // order, then heap order without duplicates (list paths are
                // never ordered walks). A repeated value would judge WHERE
                // twice on one row: only for a repeatable WHERE.
                if (!repeatablePool(ctx.pool)) return null;
                span.eq = path.eq_count + 1;
                var item = ctx.pool.nodes[path.list].b;
                while (item != none) : (item = ctx.pool.nodes[item].next) {
                    ctx.row = null;
                    const value = E.eval(ctx, item) catch |err| switch (err) {
                        error.QueryCanceled, error.QueryWorkLimit => return err,
                        else => return null,
                    };
                    if (value == .null_value) continue;
                    span.cells[path.eq_count] = value;
                    walkSpan(ctx, table, row_scratch, path, where, snap, &span, indices, &found, stop, session, stats) catch |err| switch (err) {
                        error.WorkspaceCapacity => return null,
                        else => return err,
                    };
                }
                heapOrder(table, indices[0..found]);
                return dedupeSorted(indices[0..found]);
            }
            if (path.list != none) {
                span.eq = path.eq_count + 1;
                for (values[0..value_count]) |*value| {
                    span.cells[path.eq_count] = value.*;
                    try walkSpan(ctx, table, row_scratch, path, where, snap, &span, indices, &found, stop, session, stats);
                }
            } else try walkSpan(ctx, table, row_scratch, path, where, snap, &span, indices, &found, stop, session, stats);
            if (!path.ordered) heapOrder(table, indices[0..found]);
            return found;
        }

        pub const SelectOperation = enum {
            select_plan, query_plan, result, limit, primary_lookup, table_scan,
            ordered_scan, primary_walk, compact_filter, integer_top_k, sort, lock_rows,
            index_scan, index_only_scan, bitmap_heap_scan,

            pub fn name(operation: SelectOperation) []const u8 {
                return switch (operation) {
                    .select_plan => "Select Plan",
                    .query_plan => "Query Plan",
                    .result => "Result",
                    .limit => "Limit",
                    .primary_lookup => "Primary Key Lookup",
                    .table_scan => "Table Scan",
                    .ordered_scan => "Ordered Table Scan",
                    .primary_walk => "Primary Key Walk",
                    .compact_filter => "Compact Filter Scan",
                    .integer_top_k => "Integer Top-N Scan",
                    .sort => "Sort",
                    .lock_rows => "Lock Rows",
                    .index_scan => "Index Scan",
                    .index_only_scan => "Index Only Scan",
                    .bitmap_heap_scan => "Bitmap Heap Scan",
                };
            }
        };

        pub const SelectObservation = struct { operation: SelectOperation, rows: usize = 0 };

        /// `locker` (FOR UPDATE/SHARE) runs after ORDER BY and before LIMIT, as
        /// PostgreSQL's LockRows does: it returns the version to emit (the
        /// newest committed one, whose WHERE is re-checked here when it
        /// changed), null to skip the row, or WouldBlock to park.
        pub fn select(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, query: *const B.Select, snap: storage.Snapshot, result: anytype, locker: anytype, session: *const value_module.Session, committed_only: bool, stats: *ReadStats, work: *Work) Error!void {
            return selectMode(tables, source, pool, query, snap, result, locker, session, committed_only, stats, work, null, 0) catch |err| work.matched(err);
        }

        pub fn observeSelect(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, query: *const B.Select, snap: storage.Snapshot, locker: anytype, session: *const value_module.Session, committed_only: bool, stats: *ReadStats, work: *Work) Error!SelectObservation {
            var observation: SelectObservation = .{ .operation = .limit };
            try selectMode(tables, source, pool, query, snap, {}, locker, session, committed_only, stats, work, &observation, 0);
            return observation;
        }

        /// `skip`: leading rows of the ordered, limited result that are not
        /// returned (the OFFSET of a single-table twin, whose `query.limit`
        /// already counts them: the scan keeps OFFSET + LIMIT rows, never
        /// the whole input).
        fn selectMode(tables: *const [config.tables]S.Table, source: []const u8, pool: *const Ast.Pool, query: *const B.Select, snap: storage.Snapshot, result: anytype, locker: anytype, session: *const value_module.Session, committed_only: bool, stats: *ReadStats, work: *Work, observation: anytype, skip: u64) Error!void {
            const observing = @TypeOf(observation) != @TypeOf(null);
            try session.checkpoint();
            var ctx: E.Context = .{ .source = source, .pool = pool, .session = session };
            var plain = true;
            for (query.targets[0..query.count]) |id| plain = plain and simple(pool, id);
            if (query.table == null) {
                // No FROM: one row when WHERE holds and LIMIT allows it.
                const active = work.setupValues(session);
                ctx.session = &active;
                var row: E.Row = undefined;
                var produced = false;
                if (query.limit != 0 and try keep(&ctx, query.where, null)) {
                    ctx.row = null;
                    for (query.targets[0..query.count], 0..) |id, column| {
                        const cell = try E.eval(&ctx, id);
                        if (comptime !observing) row[column] = cell;
                    }
                    produced = true;
                }
                if (comptime observing) {
                    observation.* = .{ .operation = if (query.limit == 0) .limit else .result, .rows = @intFromBool(produced) };
                } else {
                    writeHeader(query, result);
                    if (produced) {
                        const output = result.rows[0].cells[0..query.count];
                        if (work.values.used != 0) try result.copyCells(output, row[0..query.count]) else @memcpy(output, row[0..query.count]);
                    }
                    result.row_count = @intFromBool(produced);
                }
                return;
            }
            const table_index = query.table.?;
            const table = &tables[table_index];
            const locking = @TypeOf(locker).active;
            var inline_indices: [if (config.external_workspace) 0 else types.workRows(config)]u32 = undefined;
            const index_capacity = if (config.external_workspace) @min(work.refs.len / 2, work.cells.len / (2 * config.columns)) else inline_indices.len;
            work.limit_count = index_capacity;
            if (index_capacity == 0) return work.shortOf(.matched_rows, 0);
            const indices = if (config.external_workspace) work.refs[0..index_capacity] else inline_indices[0..];
            var found: usize = 0;
            var column_order = true;
            for (query.order[0..query.order_count]) |key| column_order = column_order and simple(pool, key.expr);
            const layout_reverse: ?bool = if (!locking and column_order and query.order_count != 0 and query.limit <= indices.len) layoutOrder(table, pool, query) else null;
            // The same proof for a statement without LIMIT.
            const stored_reverse: ?bool = if (!locking and column_order and query.order_count != 0 and query.limit == 0xffffffffffffffff and query.key == none) layoutOrder(table, pool, query) else null;
            var ordered = layout_reverse != null;
            // A bounded ORDER BY keeps its LIMIT best rows in a heap. Sort
            // keys that are expressions qualify when evaluating them again
            // changes nothing (planner lane): each row's keys are evaluated
            // once as it is read, so a failing key fails the statement as
            // it does when every row is collected and sorted.
            const top_k = !locking and (column_order or repeatablePool(pool)) and query.order_count != 0 and query.limit <= indices.len and (query.limit < table.row_high / 2 or table.row_high > indices.len);
            var row_scratch: S.VersionRowScratch = undefined;
            var key_memo: KeyMemo = .{};
            const sorter: Sorter = .{ .ctx = &ctx, .table = table, .query = query, .row_scratch = &row_scratch, .memo = if (top_k and !column_order and query.order_count <= KeyMemo.width) &key_memo else null };
            const stable: StableSorter = .{ .base = &sorter };
            // `indices` hold live slots of a current projection, not versions.
            var slot_rows = false;
            if (query.limit != 0) switch (try candidates(&ctx, table, query.key, snap)) {
                .empty => if (comptime observing) {
                    observation.operation = .primary_lookup;
                },
                .slot => |hit| {
                    if (comptime observing) observation.operation = .primary_lookup;
                    const version = hit.version;
                    if (try keep(&ctx, query.where, S.borrowVersionRow(table, version, &row_scratch))) {
                        indices[0] = version;
                        found = 1;
                    }
                },
                .scan => scan: {
                  if (comptime observing) observation.operation = .table_scan;
                  if (query.index.primary_list != none) primary: {
                    const count = (try primaryListCandidates(&ctx, table, query.index.primary_list, snap, indices, session)) orelse break :primary;
                    stats.index_scans += 1;
                    if (comptime observing) observation.operation = .primary_lookup;
                    for (indices[0..count]) |version| {
                        if (try keep(&ctx, query.where, S.borrowVersionRow(table, version, &row_scratch))) {
                            indices[found] = version;
                            found += 1;
                        }
                    }
                    break :scan;
                  }
                  if (query.index.which != B.no_index and S.hasIndexHash(table, query.index.which) and table.indexes[query.index.which].hash == query.index.hash) {
                    if (try indexCandidates(&ctx, table, &row_scratch, query, snap, indices, locking, session, stats)) |count| {
                        if (comptime observing) observation.operation = indexOperation(&query.index);
                        found = count;
                        ordered = query.index.ordered;
                        break :scan;
                    }
                  }
                  // ORDER BY the order the table's rows are stored in (a
                  // strictly ordered column, layoutOrder) with no LIMIT:
                  // every row WHERE keeps is returned, in heap order or its
                  // reverse. The statement is then its ORDER BY-less form,
                  // read through the same filter scan (planner lane).
                  if (stored_reverse) |reverse| {
                    var unordered = query.*;
                    unordered.order_count = 0;
                    // Integration: the scan lane's filter scan takes the lane hook, its
                    // chunk scratch and the slot-projection flag. Lanes restore the
                    // physical order this branch relies on; an ordered statement never
                    // projects by slot (as use_slots below requires order_count == 0).
                    const lane_scratch: []u32 = if (config.external_workspace) work.refs[index_capacity..@max(index_capacity, work.refs.len -| (work.top_refs + work.pinned_refs))] else &.{};
                    if (try projectedFilterScan(&ctx, table, &unordered, snap, indices, committed_only, false, stats, work.lanes, lane_scratch, false)) |count| {
                        if (comptime observing) observation.operation = .compact_filter;
                        found = count;
                        if (reverse) reverseRun(indices[0..found]);
                        ordered = true;
                        break :scan;
                    }
                  }
                  if (layout_reverse) |reverse| {
                    if (comptime observing) observation.operation = .ordered_scan;
                    var offset: usize = 0;
                    while (offset < table.row_high) : (offset += 1) {
                        try session.checkpoint();
                        const slot = if (reverse) table.row_high - 1 - offset else offset;
                        const version = S.visibleAt(table, slot, snap) orelse continue;
                        if (!try keep(&ctx, query.where, S.borrowVersionRow(table, version, &row_scratch))) continue;
                        if (found == indices.len) return work.shortOf(.matched_rows, indices.len);
                        indices[found] = version;
                        found += 1;
                        if (found >= query.limit) break;
                    }
                    break :scan;
                  }
                  if (!locking and column_order and query.order_count != 0 and query.limit <= indices.len) {
                    if (try densePrimaryScan(&ctx, table, &row_scratch, query, snap, indices, committed_only, stats)) |count| {
                        if (comptime observing) observation.operation = .primary_walk;
                        found = count;ordered = true;break :scan;
                    }
                  }
                   const synchronize_scan = !observing and !locking and query.order_count == 0 and session.synchronize_seqscans;
                   const want_slots = comptime !observing and !locking and !@hasDecl(@TypeOf(locker), "capture");
                   const use_slots = want_slots and plain and query.order_count == 0 and slotProjection(pool, table, query);
                   if(!locking and !top_k) if(try projectedFilterScan(&ctx,table,query,snap,indices,committed_only,synchronize_scan,stats,work.lanes,if (config.external_workspace) work.refs[index_capacity..@max(index_capacity, work.refs.len -| (work.top_refs + work.pinned_refs))] else &.{},use_slots)) |count| {
                    if (comptime observing) observation.operation = .compact_filter;
                    found=count;slot_rows=use_slots;break :scan;
                  };
                  if (top_k and query.limit <= integer_topk_capacity and integerOrder(pool, query)) {
                    if (comptime observing) observation.operation = .integer_top_k;
                    found = if (canProjectIntegerTopK(table, pool, query, snap, committed_only, session))
                        try integerTopK(&ctx, table, &row_scratch, query, snap, indices, committed_only, stats, true)
                    else
                        try integerTopK(&ctx, table, &row_scratch, query, snap, indices, committed_only, stats, false);
                  } else {
                    var physical = S.PhysicalScan.init(table, synchronize_scan);
                    ranges: while (physical.next(table, table.row_high)) |range| {
                        for (range.start..range.end) |slot| {
                            try session.checkpoint();
                            const version = S.visibleAt(table, slot, snap) orelse continue;
                            if (!try keep(&ctx, query.where, S.borrowVersionRow(table, version, &row_scratch))) continue;
                            if (top_k) {
                                if (sorter.memo) |memo| {
                                    _ = try memo.row(&sorter, version);
                                } else if (!column_order) {
                                    ctx.row = S.borrowVersionRow(table, version, &row_scratch);
                                    for (query.order[0..query.order_count]) |*key| if (!simple(pool, key.expr)) {
                                        _ = try E.eval(&ctx, key.expr);
                                    };
                                }
                                try sort_module.offerTopK(indices[0..@intCast(query.limit)], &found, version, &stable);
                            } else {
                                if (found == indices.len) return work.shortOf(.matched_rows, indices.len);
                                indices[found] = version;
                                found += 1;
                            }
                            if (!locking and query.order_count == 0 and found >= query.limit) break :ranges;
                        }
                    }
                    // Heap order (no synchronized start under ORDER BY)
                    // is the stored order: nothing to sort.
                    if (!top_k) if (stored_reverse) |reverse| {
                        if (reverse) reverseRun(indices[0..found]);
                        ordered = true;
                    };
                  }
                },
            };
            if (query.order_count != 0 and found != 0 and !ordered) {
                if (comptime observing) observation.operation = .sort;
                // Sort keys are evaluated for every candidate row, so an
                // erroring key fails even when one row (or none) is compared.
                for (query.order[0..query.order_count]) |*key| if (!simple(pool, key.expr)) {
                    for (indices[0..found]) |version| {
                        ctx.row = S.borrowVersionRow(table, version, &row_scratch);
                        _ = try E.eval(&ctx, key.expr);
                    }
                };
                if (top_k) {
                    var inline_scratch: [if (config.external_workspace) 0 else types.workRows(config)]u32 = undefined;
                    const scratch = if (config.external_workspace) work.refs[index_capacity..][0..index_capacity] else inline_scratch[0..];
                    _ = try sort_module.mergeSort(indices[0..found], scratch[0..found], &stable);
                } else if (comptime config.external_workspace) {
                    _ = try sort_module.mergeSort(indices[0..found], work.refs[index_capacity..][0..found], &sorter);
                } else try sorter.sort(indices[0..found]);
            }
            if (locking) {
                if (comptime observing) observation.operation = .lock_rows;
                // LockRows: lock in output order; LIMIT counts locked rows.
                var kept: usize = 0;
                for (0..found) |position| {
                    if (kept >= query.limit) break;
                    const version = indices[position];
                    const newest = (try locker.lock(table_index, version)) orelse continue;
                    if (newest != version and !try keep(&ctx, query.where, S.borrowVersionRow(table, newest, &row_scratch))) continue;
                    indices[kept] = newest;
                    kept += 1;
                }
                found = kept;
            }
            const limited: usize = if (query.limit < found) @intCast(query.limit) else found;
            const skipped: usize = @intCast(@min(skip, @as(u64, limited)));
            const rows: usize = limited - skipped;
            if (comptime !observing) if (rows > result.rows.len) return work.short(.result_rows);
            // A cursor's DECLARE keeps each output row's source row (B11
            // wave 5, WHERE CURRENT OF).
            if (comptime @hasDecl(@TypeOf(locker), "capture")) try locker.capture(table_index, indices[skipped..][0..rows]);
            if (comptime observing) {
                // Targets run once per output row, as they would publish.
                if (!plain) for (indices[skipped..][0..rows]) |version| {
                    ctx.row = S.borrowVersionRow(table, version, &row_scratch);
                    for (query.targets[0..query.count]) |id| _ = try E.eval(&ctx, id);
                };
                if (query.limit < 0xffffffffffffffff) observation.operation = .limit;
                observation.rows = rows;
                return;
            }
            // Each target is evaluated exactly once (B12 wave 7, RB-03):
            // volatile calls (set_config, lo_create, advisory locks) run once
            // per row. The rows are staged in the free workspace first, so a
            // failing or cancelled projection leaves the result untouched;
            // without room for them they are written in place and a failure
            // publishes no rows.
            const width = query.count;
            if (slot_rows) {
                writeHeader(query, result);
                var views: [types.projectionColumns(config)]S.ScanColumn = undefined;
                var dates: [types.projectionColumns(config)]bool = undefined;
                var bits: [types.projectionColumns(config)]u64 = undefined;
                for (query.targets[0..width], 0..) |id, column| {
                    const projected = pool.nodes[id].column;
                    views[column] = S.scanColumn(table, projected);
                    dates[column] = table.columns[projected].data_type == .date;
                    bits[column] = @as(u64, 1) << @intCast(projected);
                    stats.scan_bytes += @as(usize, rows) * views[column].width;
                    stats.result_cell_bytes += @as(usize, rows) * 16;
                }
                for (0..rows) |row_index| {
                    const slot = indices[row_index];
                    const cells = &result.rows[row_index].cells;
                    for (0..width) |column| setProjectedCell(&cells[column], table, views[column], dates[column], bits[column], slot);
                }
                result.row_count = rows;
                return;
            }
            if (plain) {
                writeHeader(query, result);
                for (0..rows) |row_index| {
                    const cells = S.borrowVersionRow(table, indices[skipped + row_index], &row_scratch);
                    for (query.targets[0..width], 0..) |id, column| result.rows[row_index].cells[column] = cells[pool.nodes[id].column];
                }
                result.row_count = rows;
                return;
            }
            if (work.cell_high >= work.cell_low and rows * width <= work.cell_high - work.cell_low) {
                // Reserved while the targets run (a nested statement takes
                // the free workspace above it).
                const base = work.cell_low;
                const free = work.cells[base..][0 .. rows * width];
                work.cell_low = base + rows * width;
                defer work.cell_low = base;
                for (0..rows) |row_index| {
                    const cells = S.borrowVersionRow(table, indices[skipped + row_index], &row_scratch);
                    ctx.row = cells;
                    for (query.targets[0..width], 0..) |id, column| {
                        const n = &pool.nodes[id];
                        free[row_index * width + column] = if (n.kind == .column) cells[n.column] else try E.eval(&ctx, id);
                    }
                }
                writeHeader(query, result);
                for (0..rows) |row_index| @memcpy(result.rows[row_index].cells[0..width], free[row_index * width ..][0..width]);
                result.row_count = rows;
                return;
            }
            writeHeader(query, result);
            errdefer result.row_count = 0;
            for (0..rows) |row_index| {
                const cells = S.borrowVersionRow(table, indices[skipped + row_index], &row_scratch);
                ctx.row = cells;
                for (query.targets[0..width], 0..) |id, column| {
                    const n = &pool.nodes[id];
                    result.rows[row_index].cells[column] = if (n.kind == .column) cells[n.column] else try E.eval(&ctx, id);
                }
                result.row_count = row_index + 1;
            }
        }

        /// The binder proved a single integral primary-key equality and
        /// direct output columns. A NULL key never matches.
        pub fn selectPrimaryKey(table: *const S.Table, query: *const B.Select, columns: []const u16, key: *const V.Cell, snap: storage.Snapshot, result: anytype, session: *const value_module.Session) Error!void {
            try session.checkpoint();
            const version = if (key.* == .null_value) null else S.lookupVersionAt(table, key, snap);
            if (version != null and result.rows.len == 0) return error.WorkspaceCapacity;
            writeHeader(query, result);
            if (version) |entry| {
                var scratch: V.Cell = undefined;
                for (columns, 0..) |column, index| {
                    result.rows[0].cells[index] = S.borrowVersionCell(table, entry, column, &scratch).*;
                }
                result.row_count = 1;
            }
        }

        pub fn writeHeader(query: *const B.Select, result: anytype) void {
            result.clear(0);
            result.command = .select;
            result.column_count = query.count;
            result.non_null_columns = query.non_null_columns;
            if (query.has_nominal_types) result.setNominalTypes(query.nominal_types[0..query.count]);
            for (0..query.count) |index| {
                result.column_names[index] = query.names[index];
                result.column_types[index] = query.types[index];
                result.column_typmods[index] = query.typmods[index];
            }
        }
    };
}
