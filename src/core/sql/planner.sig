//! PostgreSQL's cost-based planner for ZPM (round 2, planner lane): the
//! parts of costsize.c, joinpath.c, joinrels.c and allpaths.c that decide a
//! plan's shape, ported so EXPLAIN shows the plan PostgreSQL 18 picks.
//!
//! The caller (explain_plan.sig) describes the query: base relations with
//! their size estimates (estimate_rel_size), restriction selectivities and
//! usable indexes, join clauses with their selectivities and the outer /
//! semi / anti joins with their ordering constraints (SpecialJoinInfo). The
//! planner builds every relation's paths (sequential, index, index-only and
//! bitmap scans), searches join orders level by level as
//! standard_join_search does (join_search_one_level, join_is_legal), adds
//! nested-loop (plain, materialized, parameterized index and memoized
//! inners), hash and merge join paths with PostgreSQL's cost formulas, and
//! keeps paths with add_path's fuzzy dominance rules. Disabled nodes count
//! first, as in PostgreSQL 18.
//!
//! Nothing allocates: every array is fixed capacity inside Planner, which
//! the caller declares (about 40 KiB). Over capacity, search() returns null
//! and the caller keeps its syntactic plan.
const std = @import("std");

pub const max_rels = 16;
pub const max_indexes = 6;
pub const max_clauses = 64;
pub const max_specials = 12;
pub const max_nodes = 512;
pub const max_members = 32;
pub const max_append = 256;
pub const max_joinrels = 300;
pub const paths_per_rel = 3;
pub const none: u16 = 0xffff;
pub const no_rel: u8 = 0xff;

pub const Set = u32;
pub const Mask = u64;

pub inline fn bit(index: usize) Set {
    return @as(Set, 1) << @intCast(index);
}
pub inline fn subset(a: Set, b: Set) bool {
    return a & ~b == 0;
}
pub inline fn overlap(a: Set, b: Set) bool {
    return a & b != 0;
}
pub inline fn single(a: Set) bool {
    return a != 0 and a & (a - 1) == 0;
}
pub fn members(a: Set) u32 {
    return @popCount(a);
}
pub fn lowest(a: Set) u8 {
    return @intCast(@ctz(a));
}

/// PostgreSQL's planner GUCs (defaults of postgresql.conf.sample).
pub const Params = struct {
    seq_page_cost: f64 = 1.0,
    random_page_cost: f64 = 4.0,
    cpu_tuple_cost: f64 = 0.01,
    cpu_index_tuple_cost: f64 = 0.005,
    cpu_operator_cost: f64 = 0.0025,
    /// Pages (4 GB / 8 kB).
    effective_cache_size: f64 = 524288,
    work_mem_kb: f64 = 4096,
    hash_mem_multiplier: f64 = 2.0,
    enable_seqscan: bool = true,
    enable_indexscan: bool = true,
    enable_indexonlyscan: bool = true,
    enable_bitmapscan: bool = true,
    enable_nestloop: bool = true,
    enable_hashjoin: bool = true,
    enable_mergejoin: bool = true,
    enable_material: bool = true,
    enable_memoize: bool = true,
    enable_sort: bool = true,
    enable_hashagg: bool = true,
    enable_incremental_sort: bool = true,
    enable_partitionwise_join: bool = false,
    enable_partitionwise_aggregate: bool = false,
    enable_presorted_aggregate: bool = true,
    enable_group_by_reordering: bool = true,

    pub fn workMemBytes(self: *const Params) f64 {
        return self.work_mem_kb * 1024.0;
    }
    pub fn hashMemBytes(self: *const Params) f64 {
        return self.work_mem_kb * 1024.0 * self.hash_mem_multiplier;
    }
};

pub const block_size: f64 = 8192;
pub const page_header: f64 = 24;
pub const heap_tuple_header: f64 = 24; // MAXALIGN(SizeofHeapTupleHeader)
pub const item_id: f64 = 4;

// ---- selectivity defaults (selfuncs.h) ------------------------------------
pub const default_eq_sel: f64 = 0.005;
pub const default_ineq_sel: f64 = 0.3333333333333333;
pub const default_range_ineq_sel: f64 = 0.005;
pub const default_match_sel: f64 = 0.005;
pub const default_unk_sel: f64 = 0.005;
pub const default_not_unk_sel: f64 = 1.0 - 0.005;
pub const default_bool_sel: f64 = 0.5;
pub const default_num_distinct: f64 = 200;

/// clamp_row_est.
pub fn clampRows(rows: f64) f64 {
    if (!(rows > 1.0)) return 1.0;
    if (rows > 1e100) return 1e100;
    return rint(rows);
}

/// C's rint: round half to even.
pub fn rint(x: f64) f64 {
    const r = @round(x);
    if (@abs(x - @trunc(x)) == 0.5) {
        const t = @trunc(x);
        return if (@mod(t, 2.0) == 0) t else r;
    }
    return r;
}

pub fn maxAlign(width: f64) f64 {
    return @ceil(width / 8.0) * 8.0;
}

/// relation_byte_size.
pub fn relationBytes(tuples: f64, width: f64) f64 {
    return tuples * (maxAlign(width) + heap_tuple_header);
}

/// page_size.
pub fn pageCount(tuples: f64, width: f64) f64 {
    return @ceil(relationBytes(tuples, width) / block_size);
}

fn log2(x: f64) f64 {
    return @log2(x);
}

pub const Cost = struct {
    startup: f64 = 0,
    total: f64 = 0,
    disabled: u16 = 0,
};

// ---- input ---------------------------------------------------------------

pub const RelKind = enum(u8) { table, subquery, function, values, cte, result, worktable, append };

/// One index of a base relation, as it matches the relation's restriction
/// clauses (match_restriction_clauses_to_index) and the query's ordering.
pub const Index = struct {
    /// The caller's handle (an index slot, or its primary key).
    handle: u16 = 0,
    unique: bool = false,
    hash: bool = false,
    tuples: f64 = 0,
    pages: f64 = 1,
    /// Btree height (0 for a one-page tree).
    height: f64 = 0,
    /// Key columns (relation column numbers), for parameterized matches.
    keys: [4]u16 = @splat(0xffff),
    key_count: u8 = 0,
    /// Restriction clauses this index can use (Index Cond).
    quals: u8 = 0,
    /// The restriction clause mask (caller numbering) used as Index Cond.
    qual_mask: Mask = 0,
    /// Selectivity of every index qual (indexSelectivity), and of the
    /// boundary quals that limit the scanned range (btcostestimate).
    sel: f64 = 1,
    bound_sel: f64 = 1,
    /// Equality on every key column of a unique index.
    eq_unique: bool = false,
    /// IN-list scans: num_sa_scans.
    sa_scans: f64 = 1,
    /// Order correlation of the leading column with heap order.
    correlation: f64 = 0,
    /// Every column the query reads is in the index (index-only scan).
    covering: bool = false,
    /// Provides the query's ORDER BY: 1 forward, -1 backward, 0 not.
    order: i8 = 0,
    /// The index may be used at all (partial predicate implied, btree/hash).
    usable: bool = true,
    /// Supports bitmap scans and ordered scans (btree).
    ordered: bool = true,
};

pub const Rel = struct {
    kind: RelKind = .table,
    /// Caller's FROM item.
    item: u16 = 0,
    tuples: f64 = 0,
    pages: f64 = 0,
    allvisfrac: f64 = 0,
    /// Output width (attr widths of the columns the query reads).
    width: f64 = 0,
    /// Restriction selectivity and its qual count (cost per tuple).
    sel: f64 = 1,
    quals: u8 = 0,
    rows: f64 = 0,
    indexes: [max_indexes]Index = undefined,
    index_count: u8 = 0,
    /// A derived relation's own plan cost and rows.
    sub: Cost = .{},
    sub_rows: f64 = 1,
    /// TABLESAMPLE: fraction of pages read (SYSTEM) or rows kept.
    sample: f64 = 0,
    /// An appendrel (partitioned / inheritance family): its members in
    /// Planner.members, and the partition scheme (0: none) partitionwise
    /// joins match on, with the partition key column of the parent.
    first_member: u8 = 0,
    member_count: u8 = 0,
    scheme: u32 = 0,
    part_col: u16 = 0xffff,
    /// A member: its cheapest scan (set by baseRel), and the caller's id.
    path: u16 = 0xffff,
    member_id: u16 = 0,
    sample_system: bool = false,
};

pub const JoinType = enum(u8) {
    inner,
    left,
    full,
    right,
    semi,
    anti,
    right_semi,
    right_anti,

    pub fn label(self: JoinType) []const u8 {
        return switch (self) {
            .inner => "",
            .left => " Left Join",
            .full => " Full Join",
            .right => " Right Join",
            .semi => " Semi Join",
            .anti => " Anti Join",
            .right_semi => " Right Semi Join",
            .right_anti => " Right Anti Join",
        };
    }
};

pub const Clause = struct {
    /// Every relation the clause references.
    required: Set = 0,
    /// Relations of the operands of a binary comparison (0 otherwise).
    left: Set = 0,
    right: Set = 0,
    /// `left = right` with a hashable / mergeable operator.
    hashable: bool = false,
    mergeable: bool = false,
    sel: f64 = 1,
    /// Selectivity as a semi join (fraction of left rows with a match when
    /// the right side is the inner side, and vice versa).
    semi_left: f64 = 1,
    semi_right: f64 = 1,
    /// The ON clause of special join `special` (none: WHERE / inner ON).
    special: u8 = no_rel,
    /// A pushed-down WHERE clause that must wait for these relations
    /// (outer joins that null its relations).
    delay: Set = 0,
    /// The operands when they are plain columns of one relation each: the
    /// relation and column (parameterized index scans), ndistinct and the
    /// most common value's frequency (hash bucket size), uniqueness.
    left_rel: u8 = no_rel,
    left_col: u16 = 0xffff,
    right_rel: u8 = no_rel,
    right_col: u16 = 0xffff,
    left_nd: f64 = default_num_distinct,
    right_nd: f64 = default_num_distinct,
    left_nd_default: bool = true,
    right_nd_default: bool = true,
    left_mcv: f64 = 0,
    right_mcv: f64 = 0,
    left_unique: bool = false,
    right_unique: bool = false,
    /// cpu_operator_cost units to evaluate.
    ops: f64 = 1,
};

pub const Special = struct {
    kind: JoinType = .left,
    min_lhs: Set = 0,
    min_rhs: Set = 0,
    syn_lhs: Set = 0,
    syn_rhs: Set = 0,
    /// The ON clause is strict for these relations (identity 3).
    strict: Set = 0,
    /// Relations the ON clause references.
    clause_rels: Set = 0,
};

// ---- paths ---------------------------------------------------------------

pub const Kind = enum(u8) {
    seq_scan,
    index_scan,
    index_only_scan,
    bitmap_heap_scan,
    sample_scan,
    subquery_scan,
    function_scan,
    values_scan,
    cte_scan,
    result,
    nest_loop,
    hash_join,
    merge_join,
    material,
    memoize,
    sort,
    append,
    dummy,
};

pub const Node = struct {
    kind: Kind = .seq_scan,
    join: JoinType = .inner,
    rel: u8 = no_rel,
    index: u8 = no_rel,
    backward: bool = false,
    outer: u16 = none,
    inner: u16 = none,
    set: Set = 0,
    /// Parameterized by these outer relations.
    param: Set = 0,
    rows: f64 = 0,
    width: f64 = 0,
    cost: Cost = .{},
    /// Join clauses (Planner.clauses numbering): the hash / merge
    /// condition or the parameterized Index Cond, the join filter and the
    /// pushed-down filter evaluated at this node.
    cond: Mask = 0,
    filter: Mask = 0,
    other: Mask = 0,
    /// Merge join: inner side needs a Sort / Materialize, outer a Sort.
    sort_outer: bool = false,
    sort_inner: bool = false,
    material_inner: bool = false,
    /// Rescan cost (cost_rescan) when used as a nested loop's inner.
    rescan: Cost = .{},
    /// Memoize cache keys: the parameterized clauses.
    loops: f64 = 1,
    /// A member scan of an appendrel: Planner.members index.
    member: u8 = no_rel,
};

const JoinRel = struct {
    set: Set = 0,
    rows: f64 = 0,
    width: f64 = 0,
    paths: [paths_per_rel]u16 = @splat(none),
    path_count: u8 = 0,
    cheapest: u16 = none,
};

pub const Planner = struct {
    params: Params = .{},
    rels: [max_rels]Rel = undefined,
    rel_count: u8 = 0,
    clauses: [max_clauses]Clause = undefined,
    clause_count: u8 = 0,
    specials: [max_specials]Special = undefined,
    special_count: u8 = 0,
    nodes: [max_nodes]Node = undefined,
    node_count: u16 = 0,
    joinrels: [max_joinrels]JoinRel = undefined,
    joinrel_count: u16 = 0,
    /// Index of the first joinrel of each level.
    level_start: [max_rels + 2]u16 = @splat(0),
    total_pages: f64 = 0,
    overflow: bool = false,
    members: [max_members]Rel = undefined,
    member_total: u8 = 0,
    /// Append children: Node.outer = first entry, Node.inner = count.
    append_list: [max_append]u16 = undefined,
    append_len: u16 = 0,

    pub fn addRel(self: *Planner, rel: Rel) ?u8 {
        if (self.rel_count == max_rels) {
            self.overflow = true;
            return null;
        }
        self.rels[self.rel_count] = rel;
        self.rel_count += 1;
        return self.rel_count - 1;
    }

    pub fn addClause(self: *Planner, clause: Clause) ?u8 {
        if (self.clause_count == max_clauses) {
            self.overflow = true;
            return null;
        }
        self.clauses[self.clause_count] = clause;
        self.clause_count += 1;
        return self.clause_count - 1;
    }

    pub fn addSpecial(self: *Planner, special: Special) ?u8 {
        if (self.special_count == max_specials) {
            self.overflow = true;
            return null;
        }
        self.specials[self.special_count] = special;
        self.special_count += 1;
        return self.special_count - 1;
    }

    pub fn addMember(self: *Planner, member: Rel) ?u8 {
        if (self.member_total == max_members) {
            self.overflow = true;
            return null;
        }
        self.members[self.member_total] = member;
        self.member_total += 1;
        return self.member_total - 1;
    }

    /// The cheapest unparameterized scan of a plain table (no joinrel).
    fn cheapestScan(self: *Planner, rel: *Rel, r: u8, member: u8) ?u16 {
        rel.rows = clampRows(rel.tuples * rel.sel);
        var best = self.newNode(.{ .kind = .seq_scan, .rel = r, .member = member, .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = self.costSeqScan(rel) }) orelse return null;
        for (rel.indexes[0..rel.index_count], 0..) |*index, position| {
            if (!index.usable) continue;
            const only = index.covering and !index.hash;
            if (index.quals == 0) {
                // A whole-index Index Only Scan (build_index_paths).
                if (!only or !index.ordered) continue;
                const cost = self.costIndex(rel, index, true, 1, 0, 1, rel.quals);
                if (costLess(cost, self.nodes[best].cost)) {
                    best = self.newNode(.{ .kind = .index_only_scan, .rel = r, .member = member, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = cost }) orelse return null;
                }
                continue;
            }
            const residual: u8 = rel.quals -| index.quals;
            const scan = self.costIndex(rel, index, only, 1, 0, 1, residual);
            if (costLess(scan, self.nodes[best].cost)) {
                best = self.newNode(.{ .kind = if (only) .index_only_scan else .index_scan, .rel = r, .member = member, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = scan }) orelse return null;
            }
            if (index.ordered) {
                const bm = self.costBitmap(rel, index, 1, 0, 1);
                if (costLess(bm, self.nodes[best].cost)) {
                    best = self.newNode(.{ .kind = .bitmap_heap_scan, .rel = r, .member = member, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = bm }) orelse return null;
                }
            }
        }
        return best;
    }

    /// An Append over `children` (create_append_path / cost_append).
    fn appendNode(self: *Planner, set: Set, children: []const u16, width: f64) ?u16 {
        if (self.append_len + children.len > max_append) {
            self.overflow = true;
            return null;
        }
        const start = self.append_len;
        @memcpy(self.append_list[start..][0..children.len], children);
        self.append_len += @intCast(children.len);
        var rows: f64 = 0;
        var cost: Cost = .{};
        for (children, 0..) |child, i| {
            const n = &self.nodes[child];
            rows += n.rows;
            if (i == 0) cost.startup = n.cost.startup;
            cost.total += n.cost.total;
            cost.disabled += n.cost.disabled;
        }
        cost.total += self.params.cpu_tuple_cost * 0.5 * rows;
        if (children.len == 0) return self.newNode(.{ .kind = .dummy, .set = set, .rows = 0, .width = width });
        return self.newNode(.{ .kind = .append, .set = set, .outer = start, .inner = @intCast(children.len), .rows = clampRows(rows), .width = width, .cost = cost });
    }

    fn newNode(self: *Planner, path: Node) ?u16 {
        if (self.node_count == max_nodes) {
            self.overflow = true;
            return null;
        }
        self.nodes[self.node_count] = path;
        self.node_count += 1;
        return self.node_count - 1;
    }

    pub fn pathNode(self: *const Planner, id: u16) *const Node {
        return &self.nodes[id];
    }

    // ---- scan costs (costsize.c) -----------------------------------------

    /// cost_seqscan.
    pub fn costSeqScan(self: *const Planner, rel: *const Rel) Cost {
        const p = &self.params;
        const disk = p.seq_page_cost * rel.pages;
        const cpu_per_tuple = p.cpu_tuple_cost + p.cpu_operator_cost * @as(f64, @floatFromInt(rel.quals));
        return .{ .startup = 0, .total = disk + cpu_per_tuple * rel.tuples, .disabled = if (p.enable_seqscan) 0 else 1 };
    }

    /// cost_samplescan (BERNOULLI reads every page, SYSTEM a fraction).
    pub fn costSampleScan(self: *const Planner, rel: *const Rel) Cost {
        const p = &self.params;
        const pages = if (rel.sample_system) @ceil(rel.pages * rel.sample) else rel.pages;
        const tuples = if (rel.sample_system) rel.tuples * rel.sample else rel.tuples;
        const spc = if (rel.sample_system) p.random_page_cost else p.seq_page_cost;
        const cpu = p.cpu_tuple_cost + p.cpu_operator_cost * @as(f64, @floatFromInt(rel.quals));
        return .{ .total = spc * pages + cpu * tuples };
    }

    /// index_pages_fetched: Mackert and Lohman.
    pub fn indexPagesFetched(self: *const Planner, tuples_fetched: f64, pages: f64, index_pages: f64) f64 {
        const T = if (pages > 1) pages else 1.0;
        const total_pages = self.total_pages + index_pages;
        const total = if (total_pages > 1) total_pages else 1.0;
        var b = self.params.effective_cache_size * T / total;
        if (b <= 1) b = 1;
        var fetched: f64 = 0;
        if (T <= b) {
            fetched = (2.0 * T * tuples_fetched) / (2.0 * T + tuples_fetched);
            if (fetched >= T) fetched = T else fetched = @ceil(fetched);
        } else {
            const lim = (2.0 * T * b) / (2.0 * T - b);
            if (tuples_fetched <= lim) {
                fetched = (2.0 * T * tuples_fetched) / (2.0 * T + tuples_fetched);
            } else {
                fetched = b + (tuples_fetched - lim) * (T - b) / T;
            }
            fetched = @ceil(fetched);
        }
        return fetched;
    }

    /// btcostestimate + genericcostestimate: the index's own cost.
    fn indexCost(self: *const Planner, rel: *const Rel, index: *const Index, extra_sel: f64, extra_quals: u8, loops: f64) struct { startup: f64, total: f64, sel: f64, tuples: f64 } {
        const p = &self.params;
        const sel = clampSel(index.sel * extra_sel);
        const bound = clampSel(index.bound_sel * extra_sel);
        const quals: f64 = @floatFromInt(index.quals + extra_quals);
        var num_index_tuples: f64 = undefined;
        if (index.eq_unique or (extra_quals != 0 and index.unique and index.key_count == 1)) {
            num_index_tuples = 1.0;
        } else {
            num_index_tuples = bound * index.tuples;
            num_index_tuples = rint(num_index_tuples / index.sa_scans);
        }
        if (num_index_tuples > index.tuples) num_index_tuples = index.tuples;
        if (num_index_tuples < 1) num_index_tuples = 1;
        var num_index_pages: f64 = 1;
        if (index.pages > 1 and index.tuples > 1) {
            num_index_pages = @ceil(num_index_tuples * index.pages / index.tuples);
        }
        var total: f64 = 0;
        if (loops > 1) {
            const pages_fetched = self.indexPagesFetched(num_index_pages * loops * index.sa_scans, index.pages, index.pages);
            total = (pages_fetched * p.random_page_cost) / loops;
        } else {
            total = num_index_pages * p.random_page_cost * index.sa_scans;
        }
        const qual_op_cost = p.cpu_operator_cost * quals;
        total += num_index_tuples * index.sa_scans * (p.cpu_index_tuple_cost + qual_op_cost);
        var startup: f64 = 0;
        if (!index.hash) {
            // Descent: comparisons, then one page per level.
            if (index.tuples > 1) {
                const descent = @ceil(log2(index.tuples)) * p.cpu_operator_cost;
                startup += descent;
                total += index.sa_scans * descent;
            }
            const pages_cost = (index.height + 1) * 50.0 * p.cpu_operator_cost;
            startup += pages_cost;
            total += index.sa_scans * pages_cost;
        }
        _ = rel;
        return .{ .startup = startup, .total = total, .sel = sel, .tuples = num_index_tuples };
    }

    /// cost_index: an Index Scan / Index Only Scan.
    pub fn costIndex(self: *const Planner, rel: *const Rel, index: *const Index, only: bool, extra_sel: f64, extra_quals: u8, loops: f64, residual_quals: u8) Cost {
        const p = &self.params;
        const ic = self.indexCost(rel, index, extra_sel, extra_quals, loops);
        var startup = ic.startup;
        var run = ic.total - ic.startup;
        const tuples_fetched = clampRows(ic.sel * rel.tuples);
        var pages_fetched: f64 = 0;
        const allvis = if (only) rel.allvisfrac else 0;
        if (loops > 1) {
            pages_fetched = self.indexPagesFetched(tuples_fetched * loops, rel.pages, index.pages);
            if (only) pages_fetched = @ceil(pages_fetched * (1.0 - allvis));
            const max_io = (pages_fetched * p.random_page_cost) / loops;
            pages_fetched = @ceil(ic.sel * rel.pages);
            pages_fetched = self.indexPagesFetched(pages_fetched * loops, rel.pages, index.pages);
            if (only) pages_fetched = @ceil(pages_fetched * (1.0 - allvis));
            const min_io = (pages_fetched * p.random_page_cost) / loops;
            const c2 = index.correlation * index.correlation;
            run += max_io + c2 * (min_io - max_io);
        } else {
            pages_fetched = self.indexPagesFetched(tuples_fetched, rel.pages, index.pages);
            if (only) pages_fetched = @ceil(pages_fetched * (1.0 - allvis));
            const max_io = pages_fetched * p.random_page_cost;
            pages_fetched = @ceil(ic.sel * rel.pages);
            if (only) pages_fetched = @ceil(pages_fetched * (1.0 - allvis));
            var min_io: f64 = 0;
            if (pages_fetched > 0) {
                min_io = p.random_page_cost;
                if (pages_fetched > 1) min_io += (pages_fetched - 1) * p.seq_page_cost;
            }
            const c2 = index.correlation * index.correlation;
            run += max_io + c2 * (min_io - max_io);
        }
        const cpu_per_tuple = p.cpu_tuple_cost + p.cpu_operator_cost * @as(f64, @floatFromInt(residual_quals));
        run += cpu_per_tuple * tuples_fetched;
        startup += 0;
        // costsize.c: enable_indexscan disables index-only scans too
        // (indxpath.c checks enable_indexonlyscan).
        var disabled: u16 = 0;
        if (only and !p.enable_indexonlyscan) disabled = 1;
        if (!p.enable_indexscan) disabled = 1;
        return .{ .startup = startup, .total = startup + run, .disabled = disabled };
    }

    /// cost_bitmap_heap_scan over one Bitmap Index Scan.
    pub fn costBitmap(self: *const Planner, rel: *const Rel, index: *const Index, extra_sel: f64, extra_quals: u8, loops: f64) Cost {
        const p = &self.params;
        const ic = self.indexCost(rel, index, extra_sel, extra_quals, 1);
        // cost_bitmap_tree_node: index total + 0.1 * cpu_operator_cost * rows.
        const index_rows = clampRows(ic.sel * rel.tuples);
        const index_total = ic.total + 0.1 * p.cpu_operator_cost * index_rows;
        const startup = index_total;
        const tuples_fetched = clampRows(ic.sel * rel.tuples);
        const T = if (rel.pages > 1) rel.pages else 1.0;
        var pages_fetched: f64 = 0;
        if (loops > 1) {
            pages_fetched = self.indexPagesFetched(tuples_fetched * loops, rel.pages, index.pages) / loops;
        } else {
            pages_fetched = (2.0 * T * tuples_fetched) / (2.0 * T + tuples_fetched);
        }
        if (pages_fetched >= T) pages_fetched = T else pages_fetched = @ceil(pages_fetched);
        const cost_per_page = if (pages_fetched >= 2.0)
            p.random_page_cost - (p.random_page_cost - p.seq_page_cost) * @sqrt(pages_fetched / T)
        else
            p.random_page_cost;
        var run = pages_fetched * cost_per_page;
        const recheck: f64 = @floatFromInt(rel.quals);
        const cpu_per_tuple = p.cpu_tuple_cost + p.cpu_operator_cost * recheck;
        run += cpu_per_tuple * tuples_fetched;
        return .{ .startup = startup, .total = startup + run, .disabled = if (p.enable_bitmapscan) 0 else 1 };
    }

    /// cost_sort (cost_tuplesort): `limit` = 0 for none.
    pub fn costSort(self: *const Planner, input: Cost, tuples_in: f64, width: f64, limit: f64) Cost {
        const p = &self.params;
        const tuples = if (tuples_in < 2.0) 2.0 else tuples_in;
        const comparison_cost = 2.0 * p.cpu_operator_cost;
        const input_bytes = relationBytes(tuples, width);
        const sort_mem = p.workMemBytes();
        var output_tuples = tuples;
        var output_bytes = input_bytes;
        if (limit > 0 and limit < tuples) {
            output_tuples = limit;
            output_bytes = relationBytes(output_tuples, width);
        }
        var startup = input.total;
        if (output_bytes > sort_mem) {
            const npages = @ceil(input_bytes / block_size);
            const nruns = input_bytes / sort_mem;
            const merge_order = mergeOrder(sort_mem);
            var log_runs: f64 = 1.0;
            if (nruns > merge_order) log_runs = @ceil(@log(nruns) / @log(merge_order));
            const page_accesses = 2.0 * npages * log_runs;
            startup += comparison_cost * tuples * log2(tuples);
            startup += page_accesses * (p.seq_page_cost * 0.75 + p.random_page_cost * 0.25);
        } else if (tuples > 2.0 * output_tuples or input_bytes > sort_mem) {
            startup += comparison_cost * tuples * log2(2.0 * output_tuples);
        } else {
            startup += comparison_cost * tuples * log2(tuples);
        }
        const run = p.cpu_operator_cost * tuples;
        return .{ .startup = startup, .total = startup + run, .disabled = input.disabled + @as(u16, if (p.enable_sort) 0 else 1) };
    }

    fn mergeOrder(mem: f64) f64 {
        // tuplesort_merge_order: (mem - TAPE_BUFFER_OVERHEAD) / (MERGE_BUFFER_SIZE + TAPE_BUFFER_OVERHEAD)
        const order = @floor((mem - block_size) / (block_size * 32 + block_size));
        return @max(@min(order, 500), 6);
    }

    /// cost_incremental_sort over `presorted` leading keys.
    pub fn costIncrementalSort(self: *const Planner, input: Cost, tuples: f64, width: f64, groups_in: f64, limit: f64) Cost {
        const p = &self.params;
        const groups = @max(1.0, @min(groups_in, tuples));
        const group_tuples = tuples / groups;
        const group_input: Cost = .{ .startup = 0, .total = 0 };
        const group = self.costSort(group_input, group_tuples, width, limit);
        var startup = group.startup + input.startup + (input.total - input.startup) * (group_tuples / tuples);
        var run = group.total - group.startup + (group.total) * (groups - 1.0) + (input.total - input.startup) * (1.0 - group_tuples / tuples);
        run += 2.0 * p.cpu_tuple_cost * groups;
        run += p.cpu_tuple_cost * tuples;
        startup += 0;
        return .{ .startup = startup, .total = startup + run, .disabled = input.disabled };
    }

    /// cost_material.
    pub fn costMaterial(self: *const Planner, input: Cost, tuples: f64, width: f64) Cost {
        const p = &self.params;
        var run = input.total - input.startup;
        const nbytes = relationBytes(tuples, width);
        run += 2.0 * p.cpu_operator_cost * tuples;
        if (nbytes > p.workMemBytes()) run += p.seq_page_cost * @ceil(nbytes / block_size);
        return .{ .startup = input.startup, .total = input.startup + run, .disabled = input.disabled + @as(u16, if (p.enable_material) 0 else 1) };
    }

    /// cost_rescan of a finished path.
    fn rescanOf(self: *const Planner, n: *const Node) Cost {
        const p = &self.params;
        switch (n.kind) {
            .material, .sort, .cte_scan => {
                var run = p.cpu_operator_cost * n.rows;
                const nbytes = relationBytes(n.rows, n.width);
                if (nbytes > p.workMemBytes()) run += p.seq_page_cost * @ceil(nbytes / block_size);
                return .{ .startup = 0, .total = run };
            },
            .function_scan => return .{ .startup = 0, .total = p.cpu_operator_cost * n.rows },
            .memoize => return n.rescan,
            else => return n.cost,
        }
    }

    // ---- base relations --------------------------------------------------

    /// set_baserel_size_estimates and the unparameterized paths.
    fn baseRel(self: *Planner, r: u8) ?void {
        const rel = &self.rels[r];
        rel.rows = clampRows(rel.tuples * rel.sel);
        const jr = self.newJoinRel(bit(r), rel.rows, rel.width) orelse return null;
        switch (rel.kind) {
            .append => {
                var children: [max_members]u16 = undefined;
                var count: usize = 0;
                var rows: f64 = 0;
                for (0..rel.member_count) |m| {
                    const mi: u8 = @intCast(rel.first_member + m);
                    const member = &self.members[mi];
                    member.path = self.cheapestScan(member, r, mi) orelse return null;
                    children[count] = member.path;
                    count += 1;
                    rows += member.rows;
                }
                rel.rows = clampRows(rows);
                self.joinrels[jr].rows = rel.rows;
                const id = self.appendNode(bit(r), children[0..count], rel.width) orelse return null;
                self.addPath(jr, id);
            },
            .table => {
                if (rel.sample > 0) {
                    const id = self.newNode(.{ .kind = .sample_scan, .rel = r, .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = self.costSampleScan(rel) }) orelse return null;
                    self.addPath(jr, id);
                    return;
                }
                const seq = self.newNode(.{ .kind = .seq_scan, .rel = r, .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = self.costSeqScan(rel) }) orelse return null;
                self.addPath(jr, seq);
                for (rel.indexes[0..rel.index_count], 0..) |*index, position| {
                    if (!index.usable) continue;
                    const only = index.covering and !index.hash;
                    // build_index_paths: an index with no usable quals
                    // still gives an Index Only Scan of the whole index.
                    if (index.quals == 0) {
                        if (!only or !index.ordered) continue;
                        const cost = self.costIndex(rel, index, true, 1, 0, 1, rel.quals);
                        const oid = self.newNode(.{ .kind = .index_only_scan, .rel = r, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = cost }) orelse return null;
                        self.addPath(jr, oid);
                        continue;
                    }
                    const residual: u8 = rel.quals -| index.quals;
                    const scan = self.costIndex(rel, index, false, 1, 0, 1, residual);
                    const id = self.newNode(.{ .kind = .index_scan, .rel = r, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = scan }) orelse return null;
                    self.addPath(jr, id);
                    if (only) {
                        const cost = self.costIndex(rel, index, true, 1, 0, 1, residual);
                        const oid = self.newNode(.{ .kind = .index_only_scan, .rel = r, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = cost }) orelse return null;
                        self.addPath(jr, oid);
                    }
                    if (index.ordered) {
                        const bm = self.costBitmap(rel, index, 1, 0, 1);
                        const bid = self.newNode(.{ .kind = .bitmap_heap_scan, .rel = r, .index = @intCast(position), .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = bm }) orelse return null;
                        self.addPath(jr, bid);
                    }
                }
            },
            else => {
                const kind: Kind = switch (rel.kind) {
                    .subquery => .subquery_scan,
                    .function => .function_scan,
                    .values => .values_scan,
                    .cte, .worktable => .cte_scan,
                    else => .result,
                };
                const p = &self.params;
                var cost = rel.sub;
                const tuples = rel.tuples;
                const cpu = p.cpu_tuple_cost + p.cpu_operator_cost * @as(f64, @floatFromInt(rel.quals));
                switch (kind) {
                    .function_scan => {
                        // cost_functionscan: the function runs once at startup.
                        cost.startup += cost.total;
                        cost.total = cost.startup + cpu * tuples;
                    },
                    .values_scan => cost.total += cpu * tuples,
                    .cte_scan => cost.total += cpu * tuples,
                    .subquery_scan => cost.total += cpu * tuples,
                    else => {},
                }
                const id = self.newNode(.{ .kind = kind, .rel = r, .set = bit(r), .rows = rel.rows, .width = rel.width, .cost = cost }) orelse return null;
                self.addPath(jr, id);
            },
        }
    }

    // ---- join relations ------------------------------------------------------

    fn newJoinRel(self: *Planner, set: Set, rows: f64, width: f64) ?u16 {
        if (self.joinrel_count == max_joinrels) {
            self.overflow = true;
            return null;
        }
        self.joinrels[self.joinrel_count] = .{ .set = set, .rows = rows, .width = width };
        self.joinrel_count += 1;
        return self.joinrel_count - 1;
    }

    fn findJoinRel(self: *const Planner, set: Set) ?u16 {
        for (self.joinrels[0..self.joinrel_count], 0..) |*jr, index| if (jr.set == set and set != 0) return @intCast(index);
        return null;
    }

    /// compare_path_costs_fuzzily with STD_FUZZ_FACTOR, disabled nodes first.
    fn fuzzyCompare(a: Cost, b: Cost) enum { better, worse, equal, different } {
        const fuzz = 1.01;
        if (a.disabled != b.disabled) return if (a.disabled < b.disabled) .better else .worse;
        if (a.total > b.total * fuzz) {
            if (b.startup > a.startup * fuzz) return .different;
            return .worse;
        }
        if (b.total > a.total * fuzz) {
            if (a.startup > b.startup * fuzz) return .different;
            return .better;
        }
        if (a.startup > b.startup * fuzz) return .worse;
        if (b.startup > a.startup * fuzz) return .better;
        return .equal;
    }

    /// compare_path_costs_fuzzily(new, old, 1.0000000001) == COSTS_BETTER1.
    fn strictlyBetter(a: Cost, b: Cost) bool {
        const fuzz = 1.0000000001;
        if (a.disabled != b.disabled) return a.disabled < b.disabled;
        if (b.total > a.total * fuzz) return a.startup <= b.startup * fuzz;
        if (a.total > b.total * fuzz) return false;
        return b.startup > a.startup * fuzz;
    }

    /// add_path: keep the paths no other path dominates.
    fn addPath(self: *Planner, jr_id: u16, id: u16) void {
        const jr = &self.joinrels[jr_id];
        const new = &self.nodes[id];
        var keep: [paths_per_rel]u16 = undefined;
        var kept: u8 = 0;
        var accept = true;
        for (jr.paths[0..jr.path_count]) |old_id| {
            const old = &self.nodes[old_id];
            var remove_old = false;
            switch (fuzzyCompare(new.cost, old.cost)) {
                .better => {
                    if (subset(new.param, old.param)) remove_old = true;
                },
                .worse => {
                    if (subset(old.param, new.param)) accept = false;
                },
                .equal => {
                    // Same cost: fewer rows (parameterized) or fewer params win;
                    // otherwise the old path stays.
                    if (new.param == old.param) {
                        if (new.rows < old.rows) {
                            remove_old = true;
                        } else if (new.rows > old.rows) {
                            accept = false;
                        } else if (strictlyBetter(new.cost, old.cost)) {
                            remove_old = true;
                        } else accept = false;
                    } else if (subset(new.param, old.param) and new.rows <= old.rows) {
                        remove_old = true;
                    } else if (subset(old.param, new.param) and old.rows <= new.rows) {
                        accept = false;
                    }
                },
                .different => {},
            }
            if (!remove_old) {
                keep[kept] = old_id;
                kept += 1;
            }
            if (!accept) break;
        }
        if (!accept) return;
        if (kept == paths_per_rel) {
            // Full: replace the most expensive by total cost.
            var worst: u8 = 0;
            for (keep[0..kept], 0..) |old_id, position| {
                if (costLess(self.nodes[keep[worst]].cost, self.nodes[old_id].cost)) worst = @intCast(position);
            }
            if (!costLess(new.cost, self.nodes[keep[worst]].cost)) return;
            keep[worst] = id;
        } else {
            keep[kept] = id;
            kept += 1;
        }
        jr.paths = @splat(none);
        @memcpy(jr.paths[0..kept], keep[0..kept]);
        jr.path_count = kept;
        // set_cheapest: cheapest unparameterized total cost, then startup.
        jr.cheapest = none;
        for (jr.paths[0..jr.path_count]) |path| {
            if (self.nodes[path].param != 0) continue;
            if (jr.cheapest == none or costLess(self.nodes[path].cost, self.nodes[jr.cheapest].cost)) jr.cheapest = path;
        }
    }

    /// compare_path_costs(TOTAL_COST).
    pub fn costLess(a: Cost, b: Cost) bool {
        if (a.disabled != b.disabled) return a.disabled < b.disabled;
        if (a.total != b.total) return a.total < b.total;
        return a.startup < b.startup;
    }

    /// join_is_legal: the special join this pair implements (null for an
    /// inner join), or Illegal.
    const Legal = struct { ok: bool, special: u8 = no_rel, reversed: bool = false };

    fn joinIsLegal(self: *const Planner, a: Set, b: Set) Legal {
        const joined = a | b;
        var match: u8 = no_rel;
        var reversed = false;
        var must_be_leftjoin = false;
        for (self.specials[0..self.special_count], 0..) |*sj, index| {
            if (!overlap(sj.min_rhs, joined)) continue;
            if (subset(joined, sj.min_rhs)) continue;
            if (subset(joined, sj.min_lhs) and !overlap(joined, sj.min_rhs)) continue;
            // Already done below?
            if (subset(sj.min_lhs, a) and subset(sj.min_rhs, a)) continue;
            if (subset(sj.min_lhs, b) and subset(sj.min_rhs, b)) continue;
            if (sj.kind == .full and ((overlap(a, sj.syn_rhs) and overlap(a, sj.syn_lhs)) or (overlap(b, sj.syn_rhs) and overlap(b, sj.syn_lhs)))) {
                // Only the whole sides may be joined by a full join.
                return .{ .ok = false };
            }
            if (subset(sj.min_lhs, a) and subset(sj.min_rhs, b)) {
                if (match != no_rel) return .{ .ok = false };
                if (sj.kind == .full and !(subset(sj.syn_lhs, a) and subset(sj.syn_rhs, b))) return .{ .ok = false };
                if ((sj.kind == .semi or sj.kind == .anti or sj.kind == .full) and !subset(b, sj.syn_rhs)) return .{ .ok = false };
                match = @intCast(index);
                reversed = false;
            } else if (subset(sj.min_lhs, b) and subset(sj.min_rhs, a)) {
                if (match != no_rel) return .{ .ok = false };
                if (sj.kind == .full and !(subset(sj.syn_lhs, b) and subset(sj.syn_rhs, a))) return .{ .ok = false };
                if ((sj.kind == .semi or sj.kind == .anti or sj.kind == .full) and !subset(a, sj.syn_rhs)) return .{ .ok = false };
                match = @intCast(index);
                reversed = true;
            } else {
                // Overlaps the RHS without implementing the join: legal only
                // when both inputs already overlap the RHS (an earlier
                // commutation), and never for semi / anti joins.
                if (overlap(a, sj.min_rhs) and overlap(b, sj.min_rhs) and sj.kind != .semi and sj.kind != .anti) continue;
                // Identity 3: a strict left join may move into the RHS of
                // this left join when it does not touch its LHS.
                if (sj.kind != .left or overlap(joined, sj.min_lhs)) return .{ .ok = false };
                must_be_leftjoin = true;
            }
        }
        if (must_be_leftjoin) {
            if (match == no_rel) return .{ .ok = false };
            const m = &self.specials[match];
            if (m.kind != .left or !overlap(m.strict, m.syn_lhs)) return .{ .ok = false };
        }
        return .{ .ok = true, .special = match, .reversed = reversed };
    }

    /// Clauses evaluated at the join of `outer` and `inner`.
    fn joinClauses(self: *const Planner, outer: Set, inner: Set) Mask {
        const joined = outer | inner;
        var mask: Mask = 0;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            const req = c.required | c.delay;
            if (!subset(req, joined)) continue;
            if (subset(c.required, outer) and subset(c.delay, outer)) continue;
            if (subset(c.required, inner) and subset(c.delay, inner)) continue;
            if (c.required == 0) continue;
            // A special join's ON clause belongs to that join only.
            if (c.special != no_rel) {
                const sj = &self.specials[c.special];
                const needed = sj.min_lhs | sj.min_rhs;
                if (!subset(needed, joined)) continue;
                const done_outer = subset(needed, outer);
                const done_inner = subset(needed, inner);
                if (done_outer or done_inner) continue;
            }
            mask |= @as(Mask, 1) << @intCast(index);
        }
        return mask;
    }

    fn haveJoinClause(self: *const Planner, a: Set, b: Set) bool {
        for (self.clauses[0..self.clause_count]) |*c| {
            const req = c.required;
            if (overlap(req, a) and overlap(req, b) and subset(req, a | b)) return true;
        }
        // Join order restrictions count as relevant (have_join_order_restriction).
        for (self.specials[0..self.special_count]) |*sj| {
            const all = sj.min_lhs | sj.min_rhs;
            if (overlap(all, a) and overlap(all, b)) return true;
        }
        return false;
    }

    fn hasAnyJoinClause(self: *const Planner, a: Set) bool {
        const all: Set = if (self.rel_count == 32) 0xffffffff else bit(self.rel_count) - 1;
        return self.haveJoinClause(a, all & ~a);
    }

    /// set_joinrel_size_estimates (calc_joinrel_size_estimate).
    fn joinRows(self: *const Planner, outer_rows: f64, inner_rows: f64, outer: Set, inner: Set, special: u8, reversed: bool) f64 {
        const mask = self.joinClauses(outer, inner);
        var jsel: f64 = 1;
        var psel: f64 = 1;
        var semi: f64 = 1;
        var kind: JoinType = .inner;
        if (special != no_rel) kind = self.specials[special].kind;
        const lhs_rows = if (reversed) inner_rows else outer_rows;
        const rhs_rows = if (reversed) outer_rows else inner_rows;
        const lhs = if (reversed) inner else outer;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            if (mask & (@as(Mask, 1) << @intCast(index)) == 0) continue;
            const pushed = c.special == no_rel;
            if (kind != .inner and pushed) {
                psel *= c.sel;
            } else {
                jsel *= c.sel;
                if (c.hashable) {
                    semi *= if (subset(c.left, lhs)) c.semi_left else c.semi_right;
                } else semi *= c.sel;
            }
        }
        var rows: f64 = 0;
        switch (kind) {
            .inner => rows = lhs_rows * rhs_rows * jsel,
            .left => {
                rows = lhs_rows * rhs_rows * jsel;
                if (rows < lhs_rows) rows = lhs_rows;
                rows *= psel;
            },
            .full => {
                rows = lhs_rows * rhs_rows * jsel;
                if (rows < lhs_rows) rows = lhs_rows;
                if (rows < rhs_rows) rows = rhs_rows;
                rows *= psel;
            },
            .semi => rows = lhs_rows * semi * psel,
            .anti => rows = lhs_rows * (1.0 - semi) * psel,
            else => rows = lhs_rows * rhs_rows * jsel,
        }
        return clampRows(rows);
    }

    /// make_join_rel.
    fn makeJoinRel(self: *Planner, a_id: u16, b_id: u16) ?void {
        const a = self.joinrels[a_id].set;
        const b = self.joinrels[b_id].set;
        if (overlap(a, b)) return;
        const legal = self.joinIsLegal(a, b);
        if (!legal.ok) return;
        const joined = a | b;
        const existing = self.findJoinRel(joined);
        const jr = existing orelse blk: {
            const rows = self.joinRows(self.joinrels[a_id].rows, self.joinrels[b_id].rows, a, b, legal.special, legal.reversed);
            break :blk self.newJoinRel(joined, rows, self.joinrels[a_id].width + self.joinrels[b_id].width) orelse return null;
        };
        if (self.joinrels[a_id].cheapest == none or self.joinrels[b_id].cheapest == none) return;
        self.bothOrders(jr, a_id, b_id, legal) orelse return null;
        if (self.params.enable_partitionwise_join) self.partitionwise(jr, a_id, b_id, legal) orelse return null;
    }

    /// add_paths_to_joinrel(rel1, rel2) then (rel2, rel1).
    fn bothOrders(self: *Planner, jr: u16, a_id: u16, b_id: u16, legal: Legal) ?void {
        var kind: JoinType = .inner;
        if (legal.special != no_rel) kind = self.specials[legal.special].kind;
        const l = if (legal.reversed) b_id else a_id;
        const r = if (legal.reversed) a_id else b_id;
        switch (kind) {
            .inner => {
                self.addJoinPaths(jr, a_id, b_id, .inner, legal.special) orelse return null;
                self.addJoinPaths(jr, b_id, a_id, .inner, legal.special) orelse return null;
            },
            .left => {
                self.addJoinPaths(jr, l, r, .left, legal.special) orelse return null;
                self.addJoinPaths(jr, r, l, .right, legal.special) orelse return null;
            },
            .full => {
                self.addJoinPaths(jr, l, r, .full, legal.special) orelse return null;
                self.addJoinPaths(jr, r, l, .full, legal.special) orelse return null;
            },
            .semi, .anti => {
                self.addJoinPaths(jr, l, r, kind, legal.special) orelse return null;
                self.addJoinPaths(jr, r, l, if (kind == .semi) .right_semi else .right_anti, legal.special) orelse return null;
            },
            else => {},
        }
    }

    /// A temporary joinrel (set 0 keeps it out of the search).
    fn tempJoinRel(self: *Planner, rows: f64, width: f64, path: u16) ?u16 {
        const id = self.newJoinRel(0, rows, width) orelse return null;
        if (path != none) {
            self.joinrels[id].paths[0] = path;
            self.joinrels[id].path_count = 1;
            self.joinrels[id].cheapest = path;
        }
        return id;
    }

    /// try_partitionwise_join: two appendrels with the same partition
    /// scheme joined on their partition keys join member by member.
    fn partitionwise(self: *Planner, jr: u16, a_id: u16, b_id: u16, legal: Legal) ?void {
        const a = self.joinrels[a_id].set;
        const b = self.joinrels[b_id].set;
        if (!single(a) or !single(b)) return;
        const ra = &self.rels[lowest(a)];
        const rb = &self.rels[lowest(b)];
        if (ra.kind != .append or rb.kind != .append or ra.scheme == 0 or ra.scheme != rb.scheme or ra.member_count != rb.member_count or ra.member_count == 0) return;
        // An equality between the partition keys.
        const mask = self.joinClauses(a, b);
        var keyed = false;
        for (self.clauses[0..self.clause_count], 0..) |*c, ci| {
            if (mask & (@as(Mask, 1) << @intCast(ci)) == 0 or !c.hashable) continue;
            if (c.left_rel == lowest(a) and c.left_col == ra.part_col and c.right_rel == lowest(b) and c.right_col == rb.part_col) keyed = true;
            if (c.left_rel == lowest(b) and c.left_col == rb.part_col and c.right_rel == lowest(a) and c.right_col == ra.part_col) keyed = true;
        }
        if (!keyed) return;
        const saved_count = self.joinrel_count;
        defer self.joinrel_count = saved_count;
        var children: [max_members]u16 = undefined;
        for (0..ra.member_count) |m| {
            const ma = &self.members[ra.first_member + m];
            const mb = &self.members[rb.first_member + m];
            const ta = self.tempJoinRel(ma.rows, ma.width, ma.path) orelse return null;
            const tb = self.tempJoinRel(mb.rows, mb.width, mb.path) orelse return null;
            // The member join's own size estimate.
            self.joinrels[ta].set = a;
            self.joinrels[tb].set = b;
            const rows = self.joinRows(ma.rows, mb.rows, a, b, legal.special, legal.reversed);
            self.joinrels[ta].set = 0;
            self.joinrels[tb].set = 0;
            const pair = self.tempJoinRel(rows, ma.width + mb.width, none) orelse return null;
            // addJoinPaths reads the sides' sets: give them while it runs.
            self.joinrels[ta].set = a;
            self.joinrels[tb].set = b;
            self.joinrels[pair].set = a | b;
            const result = self.bothOrders(pair, ta, tb, legal);
            self.joinrels[ta].set = 0;
            self.joinrels[tb].set = 0;
            self.joinrels[pair].set = 0;
            result orelse return null;
            if (self.joinrels[pair].cheapest == none) return;
            children[m] = self.joinrels[pair].cheapest;
        }
        const width = self.joinrels[jr].width;
        const id = self.appendNode(a | b, children[0..ra.member_count], width) orelse return null;
        self.nodes[id].rows = self.joinrels[jr].rows;
        self.addPath(jr, id);
    }

    const SemiFactors = struct { match_frac: f64 = 1, match_count: f64 = 1 };

    fn semiFactors(self: *const Planner, mask: Mask, outer: Set, outer_rows: f64, inner_rows: f64) SemiFactors {
        var jsel: f64 = 1;
        var nsel: f64 = 1;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            if (mask & (@as(Mask, 1) << @intCast(index)) == 0) continue;
            if (c.special == no_rel and false) continue;
            nsel *= c.sel;
            jsel *= if (c.hashable) (if (subset(c.left, outer)) c.semi_left else c.semi_right) else c.sel;
        }
        _ = outer_rows;
        var avgmatch: f64 = 1;
        if (jsel > 0) avgmatch = nsel * inner_rows / jsel;
        if (avgmatch < 1) avgmatch = 1;
        return .{ .match_frac = jsel, .match_count = avgmatch };
    }

    /// The inner side is provably unique for these clauses
    /// (innerrel_is_unique): a single relation whose unique column the
    /// equality matches.
    fn innerUnique(self: *const Planner, mask: Mask, inner: Set) bool {
        if (!single(inner)) return false;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            if (mask & (@as(Mask, 1) << @intCast(index)) == 0) continue;
            if (!c.hashable) continue;
            if (c.right == inner and c.right_unique) return true;
            if (c.left == inner and c.left_unique) return true;
        }
        return false;
    }

    fn clauseOps(self: *const Planner, mask: Mask) f64 {
        var ops: f64 = 0;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            if (mask & (@as(Mask, 1) << @intCast(index)) != 0) ops += c.ops;
        }
        return ops;
    }

    fn maskSel(self: *const Planner, mask: Mask) f64 {
        var sel: f64 = 1;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            if (mask & (@as(Mask, 1) << @intCast(index)) != 0) sel *= c.sel;
        }
        return sel;
    }

    /// add_paths_to_joinrel for one (outer, inner) order.
    fn addJoinPaths(self: *Planner, jr_id: u16, outer_id: u16, inner_id: u16, kind: JoinType, special: u8) ?void {
        const outer_rel = self.joinrels[outer_id];
        const inner_rel = self.joinrels[inner_id];
        const jr = self.joinrels[jr_id];
        const mask = self.joinClauses(outer_rel.set, inner_rel.set);
        // Hash / merge clauses: equalities between the two sides; for outer
        // joins only the join's own clauses qualify.
        var hash_mask: Mask = 0;
        var pushed_mask: Mask = 0;
        for (self.clauses[0..self.clause_count], 0..) |*c, index| {
            const m = @as(Mask, 1) << @intCast(index);
            if (mask & m == 0) continue;
            const pushed = c.special == no_rel and kind != .inner;
            if (pushed) {
                pushed_mask |= m;
                continue;
            }
            if (!c.hashable) continue;
            if (c.left == 0 or c.right == 0) continue;
            if ((subset(c.left, outer_rel.set) and subset(c.right, inner_rel.set)) or
                (subset(c.left, inner_rel.set) and subset(c.right, outer_rel.set))) hash_mask |= m;
        }
        const filter_mask = mask & ~pushed_mask;
        const unique = (kind == .inner and self.innerUnique(filter_mask, inner_rel.set)) or
            (kind == .left and self.innerUnique(filter_mask, inner_rel.set));
        const sf = if (kind == .semi or kind == .anti or kind == .right_semi or kind == .right_anti)
            self.semiFactors(filter_mask, outer_rel.set, outer_rel.rows, inner_rel.rows)
        else if (unique)
            SemiFactors{ .match_frac = @min(1.0, self.semiFactors(filter_mask, outer_rel.set, outer_rel.rows, inner_rel.rows).match_frac), .match_count = 1 }
        else
            SemiFactors{};
        const semi_like = kind == .semi or kind == .anti or unique;
        const outer_path = outer_rel.cheapest;
        const inner_path = inner_rel.cheapest;
        const p = &self.params;

        // Merge join (sort_inner_and_outer): not for right semi/anti or
        // without merge clauses.
        // A full join whose clauses are all pushed down (FULL JOIN ... ON
        // true) merges with no merge clauses (generate_mergejoin_paths
        // admits an empty list for JOIN_FULL): no sorts, inner materialized.
        const clauseless_full = kind == .full and hash_mask == 0 and mask & ~pushed_mask == 0;
        if ((hash_mask != 0 or clauseless_full) and kind != .right_semi and kind != .right_anti) {
            if (self.mergePath(jr_id, jr, outer_path, inner_path, kind, mask, hash_mask, pushed_mask, unique, sf)) |id| {
                self.addPath(jr_id, id);
            } else if (self.overflow) return null;
        }

        // Nested loops (match_unsorted_outer): not for right / full joins.
        if (kind == .inner or kind == .left or kind == .semi or kind == .anti) {
            // Plain inner, materialized inner, parameterized index inner.
            var candidates: [3]u16 = .{ inner_path, none, none };
            const inner_node = self.nodes[inner_path];
            if (p.enable_material and inner_node.kind != .material and inner_node.kind != .sort and inner_node.kind != .function_scan and inner_node.kind != .cte_scan and inner_node.kind != .values_scan) {
                const mat = self.costMaterial(inner_node.cost, inner_node.rows, inner_node.width);
                const mid = self.newNode(.{ .kind = .material, .outer = inner_path, .set = inner_node.set, .rows = inner_node.rows, .width = inner_node.width, .cost = mat }) orelse return null;
                self.nodes[mid].rescan = self.rescanOf(&self.nodes[mid]);
                candidates[1] = mid;
            }
            if (single(inner_rel.set)) {
                if (self.paramIndexPath(inner_rel.set, outer_rel.set, outer_rel.rows, filter_mask)) |pid| {
                    candidates[2] = pid;
                } else if (self.overflow) return null;
            }
            for (candidates) |cand| {
                if (cand == none) continue;
                const id = self.nestLoopPath(jr, outer_path, cand, kind, mask, pushed_mask, semi_like, sf) orelse continue;
                self.addPath(jr_id, id);
                // Memoize over a parameterized inner.
                if (self.nodes[cand].param != 0 and p.enable_memoize and outer_rel.rows >= 2) {
                    if (self.memoizePath(cand, outer_rel.rows)) |memo| {
                        if (self.nestLoopPath(jr, outer_path, memo, kind, mask, pushed_mask, semi_like, sf)) |mid| self.addPath(jr_id, mid);
                    }
                }
            }
        }

        // Hash join (hash_inner_and_outer).
        if (hash_mask != 0) {
            if (self.hashPath(jr, outer_path, inner_path, kind, mask, hash_mask, pushed_mask, unique, sf)) |id| {
                self.addPath(jr_id, id);
            } else if (self.overflow) return null;
        }
        _ = special;
    }

    /// A parameterized Index Scan of single relation `inner` using join
    /// clauses whose other side the outer relations supply.
    fn paramIndexPath(self: *Planner, inner: Set, outer: Set, outer_rows: f64, mask: Mask) ?u16 {
        const r = lowest(inner);
        const rel = &self.rels[r];
        if (rel.kind != .table or rel.sample > 0) return null;
        var best: u16 = none;
        for (rel.indexes[0..rel.index_count], 0..) |*index, position| {
            if (!index.usable or index.key_count == 0) continue;
            var cond: Mask = 0;
            var sel: f64 = 1;
            var quals: u8 = 0;
            for (self.clauses[0..self.clause_count], 0..) |*c, ci| {
                const m = @as(Mask, 1) << @intCast(ci);
                if (mask & m == 0 or !c.hashable) continue;
                var col: u16 = 0xffff;
                if (c.left_rel == r and c.left == inner and subset(c.right, outer)) col = c.left_col;
                if (c.right_rel == r and c.right == inner and subset(c.left, outer)) col = c.right_col;
                if (col == 0xffff) continue;
                // Leading key columns (or the next after restriction equalities).
                var usable = false;
                for (index.keys[0..@min(index.key_count, 4)], 0..) |key, k| {
                    if (key == col and (k == 0 or index.quals >= k)) usable = true;
                }
                if (!usable) continue;
                cond |= m;
                sel *= c.sel;
                quals += 1;
            }
            if (cond == 0) continue;
            const rows = clampRows(rel.tuples * rel.sel * sel);
            const residual: u8 = rel.quals -| index.quals;
            const only = index.covering and !index.hash;
            const cost = self.costIndex(rel, index, only, sel, quals, outer_rows, residual);
            const id = self.newNode(.{ .kind = if (only) .index_only_scan else .index_scan, .rel = r, .index = @intCast(position), .set = inner, .param = outer & paramRels(self, cond, inner), .rows = rows, .width = rel.width, .cost = cost, .cond = cond, .loops = outer_rows }) orelse return null;
            self.nodes[id].rescan = cost;
            if (best == none or costLess(self.nodes[id].cost, self.nodes[best].cost)) best = id;
            // Bitmap alternative.
            if (index.ordered) {
                const bm = self.costBitmap(rel, index, sel, quals, outer_rows);
                const bid = self.newNode(.{ .kind = .bitmap_heap_scan, .rel = r, .index = @intCast(position), .set = inner, .param = self.nodes[id].param, .rows = rows, .width = rel.width, .cost = bm, .cond = cond, .loops = outer_rows }) orelse return null;
                self.nodes[bid].rescan = bm;
                if (costLess(bm, self.nodes[best].cost)) best = bid;
            }
        }
        return if (best == none) null else best;
    }

    fn paramRels(self: *const Planner, cond: Mask, inner: Set) Set {
        var set: Set = 0;
        for (self.clauses[0..self.clause_count], 0..) |*c, ci| {
            if (cond & (@as(Mask, 1) << @intCast(ci)) != 0) set |= c.required & ~inner;
        }
        return set;
    }

    /// cost_memoize_rescan: a Memoize over a parameterized inner.
    fn memoizePath(self: *Planner, inner: u16, calls: f64) ?u16 {
        const p = &self.params;
        const n = self.nodes[inner];
        // Distinct parameter values: the outer side's ndistinct of the keys.
        var nd: f64 = calls;
        for (self.clauses[0..self.clause_count], 0..) |*c, ci| {
            if (n.cond & (@as(Mask, 1) << @intCast(ci)) == 0) continue;
            const outer_nd = if (subset(c.left, n.set)) c.right_nd else c.left_nd;
            const outer_default = if (subset(c.left, n.set)) c.right_nd_default else c.left_nd_default;
            if (!outer_default) nd = @min(nd, outer_nd) else nd = @min(nd, default_num_distinct);
        }
        nd = clampRows(nd);
        if (nd >= calls) return null;
        const entry_bytes = relationBytes(n.rows, n.width) + 64.0;
        const cache_entries = @floor(p.hashMemBytes() / entry_bytes);
        const evict_ratio = 1.0 - @min(cache_entries, nd) / nd;
        var hit_ratio = ((calls - nd) / calls) * (cache_entries / @max(nd, cache_entries)) - 0.01;
        if (hit_ratio < 0) hit_ratio = 0;
        var total = n.rescan.total * (1.0 - hit_ratio);
        var startup = n.rescan.startup * (1.0 - hit_ratio);
        startup += p.cpu_tuple_cost;
        total += p.cpu_tuple_cost + p.cpu_operator_cost * evict_ratio + p.cpu_operator_cost * hit_ratio;
        total += p.cpu_operator_cost * n.rows;
        const id = self.newNode(.{ .kind = .memoize, .outer = inner, .set = n.set, .param = n.param, .rows = n.rows, .width = n.width, .cost = n.cost, .cond = n.cond, .loops = calls }) orelse return null;
        self.nodes[id].rescan = .{ .startup = startup, .total = total, .disabled = n.cost.disabled };
        self.nodes[id].cost.disabled = n.cost.disabled + @as(u16, if (p.enable_memoize) 0 else 1);
        return id;
    }

    /// initial_cost_nestloop + final_cost_nestloop.
    fn nestLoopPath(self: *Planner, jr: JoinRel, outer_id: u16, inner_id: u16, kind: JoinType, mask: Mask, pushed: Mask, semi_like: bool, sf: SemiFactors) ?u16 {
        const p = &self.params;
        const outer = self.nodes[outer_id];
        const inner = self.nodes[inner_id];
        // A parameterized inner must be satisfied by this outer.
        if (inner.param != 0 and !subset(inner.param, outer.set)) return null;
        if (outer.param != 0) return null;
        const rescan = if (inner.kind == .index_scan or inner.kind == .index_only_scan or inner.kind == .bitmap_heap_scan) inner.cost else if (inner.kind == .material or inner.kind == .memoize) inner.rescan else self.rescanOf(&inner);
        const outer_rows = outer.rows;
        const inner_rows = inner.rows;
        var startup = outer.cost.startup + inner.cost.startup;
        var run = outer.cost.total - outer.cost.startup;
        const inner_run = inner.cost.total - inner.cost.startup;
        const inner_rescan_run = rescan.total - rescan.startup;
        if (outer_rows > 1) run += (outer_rows - 1) * rescan.startup;
        // The clauses the inner index evaluates are not rechecked.
        const quals = mask & ~inner.cond;
        var ntuples: f64 = 0;
        if (semi_like) {
            var matched = rint(outer_rows * sf.match_frac);
            var unmatched = outer_rows - matched;
            const scan_frac = 2.0 / (sf.match_count + 1.0);
            ntuples = matched * inner_rows * scan_frac;
            if (inner.cond != 0) {
                run += inner_run * scan_frac;
                if (matched > 1) run += (matched - 1) * inner_rescan_run * scan_frac;
                run += unmatched * inner_rescan_run / @max(inner_rows, 1);
            } else {
                ntuples += unmatched * inner_rows;
                run += inner_run;
                if (unmatched >= 1) unmatched -= 1 else matched -= 1;
                if (matched > 0) run += matched * inner_rescan_run * scan_frac;
                if (unmatched > 0) run += unmatched * inner_rescan_run;
            }
        } else {
            run += inner_run;
            if (outer_rows > 1) run += (outer_rows - 1) * inner_rescan_run;
            ntuples = outer_rows * inner_rows;
        }
        const cpu_per_tuple = p.cpu_tuple_cost + p.cpu_operator_cost * self.clauseOps(quals);
        run += cpu_per_tuple * ntuples;
        startup += 0;
        const disabled = outer.cost.disabled + inner.cost.disabled + @as(u16, if (p.enable_nestloop) 0 else 1);
        const join_type = if (kind == .inner) JoinType.inner else kind;
        return self.newNode(.{ .kind = .nest_loop, .join = join_type, .outer = outer_id, .inner = inner_id, .set = jr.set, .rows = jr.rows, .width = jr.width, .cost = .{ .startup = startup, .total = startup + run, .disabled = disabled }, .filter = quals & ~pushed, .other = pushed });
    }

    /// estimate_hash_bucket_stats over the hash clauses (smallest bucket).
    fn bucketSize(self: *const Planner, hash_mask: Mask, inner: Set, buckets: f64) struct { size: f64, mcv: f64 } {
        var best: f64 = 1.0;
        var best_mcv: f64 = 1.0;
        for (self.clauses[0..self.clause_count], 0..) |*c, ci| {
            if (hash_mask & (@as(Mask, 1) << @intCast(ci)) == 0) continue;
            const inner_left = subset(c.left, inner);
            const nd_raw = if (inner_left) c.left_nd else c.right_nd;
            const is_default = if (inner_left) c.left_nd_default else c.right_nd_default;
            const mcv = if (inner_left) c.left_mcv else c.right_mcv;
            const r = if (inner_left) c.left_rel else c.right_rel;
            var frac: f64 = 0;
            if (is_default) {
                frac = @max(0.1, 1.0 / buckets);
            } else {
                var nd = nd_raw;
                const avgfreq = 1.0 / nd;
                if (r != no_rel and self.rels[r].tuples > 0) nd = clampRows(nd * self.rels[r].rows / self.rels[r].tuples);
                frac = if (nd > buckets) 1.0 / nd else 1.0 / buckets;
                if (avgfreq > 0 and mcv > avgfreq) frac *= mcv / avgfreq;
                if (frac < 1.0e-6) frac = 1.0e-6 else if (frac > 1.0) frac = 1.0;
            }
            if (frac < best) best = frac;
            const m = if (mcv > 0) mcv else 0;
            if (m < best_mcv) best_mcv = m;
        }
        return .{ .size = best, .mcv = best_mcv };
    }

    /// ExecChooseHashTableSize (one batch unless the inner exceeds hash_mem).
    fn hashTableSize(self: *const Planner, rows: f64, width: f64) struct { buckets: f64, batches: f64 } {
        const tuple_bytes = maxAlign(width) + 16.0 + 8.0; // MAXALIGN(HJTUPLE_OVERHEAD) + header
        const inner_bytes = rows * tuple_bytes;
        const hash_mem = self.params.hashMemBytes();
        var buckets: f64 = 1024;
        while (buckets < rows and buckets < 1 << 30) buckets *= 2;
        var batches: f64 = 1;
        if (inner_bytes + buckets * 8 > hash_mem) {
            const bucket_bytes = tuple_bytes + 8;
            const per_batch = @floor(hash_mem / bucket_bytes);
            buckets = 1024;
            while (buckets * 2 <= per_batch) buckets *= 2;
            var need = @ceil(inner_bytes / (hash_mem - buckets * 8));
            if (need < 2) need = 2;
            batches = 2;
            while (batches < need) batches *= 2;
        }
        return .{ .buckets = buckets, .batches = batches };
    }

    fn hashPath(self: *Planner, jr: JoinRel, outer_id: u16, inner_id: u16, kind: JoinType, mask: Mask, hash_mask: Mask, pushed: Mask, unique: bool, sf: SemiFactors) ?u16 {
        const p = &self.params;
        const outer = self.nodes[outer_id];
        const inner = self.nodes[inner_id];
        const num_hash: f64 = @floatFromInt(@popCount(hash_mask));
        const outer_rows = outer.rows;
        const inner_rows = inner.rows;
        var startup = outer.cost.startup + inner.cost.total;
        var run = outer.cost.total - outer.cost.startup;
        startup += (p.cpu_operator_cost * num_hash + p.cpu_tuple_cost) * inner_rows;
        run += p.cpu_operator_cost * num_hash * outer_rows;
        const size = self.hashTableSize(inner_rows, inner.width);
        if (size.batches > 1) {
            const inner_pages = pageCount(inner_rows, inner.width);
            const outer_pages = pageCount(outer_rows, outer.width);
            startup += p.seq_page_cost * inner_pages;
            run += p.seq_page_cost * (inner_pages + 2 * outer_pages);
        }
        const virtual_buckets = size.buckets * size.batches;
        const bs = self.bucketSize(hash_mask, inner.set, virtual_buckets);
        var disabled = outer.cost.disabled + inner.cost.disabled + @as(u16, if (p.enable_hashjoin) 0 else 1);
        if (relationBytes(clampRows(inner_rows * bs.mcv), inner.width) > p.hashMemBytes()) disabled += 1;
        const hash_qual = p.cpu_operator_cost * num_hash;
        var tuples: f64 = 0;
        if (kind == .semi or kind == .anti or unique) {
            const matched = rint(outer_rows * sf.match_frac);
            const scan_frac = 2.0 / (sf.match_count + 1.0);
            run += hash_qual * matched * clampRows(inner_rows * bs.size * scan_frac) * 0.5;
            run += hash_qual * (outer_rows - matched) * clampRows(inner_rows / virtual_buckets) * 0.05;
            tuples = if (kind == .anti) outer_rows - matched else matched;
        } else {
            run += hash_qual * outer_rows * clampRows(inner_rows * bs.size) * 0.5;
            tuples = clampRows(outer_rows * inner_rows * self.maskSel(hash_mask));
        }
        const other = mask & ~hash_mask;
        const cpu_per_tuple = p.cpu_tuple_cost + p.cpu_operator_cost * self.clauseOps(other);
        run += cpu_per_tuple * tuples;
        return self.newNode(.{ .kind = .hash_join, .join = kind, .outer = outer_id, .inner = inner_id, .set = jr.set, .rows = jr.rows, .width = jr.width, .cost = .{ .startup = startup, .total = startup + run, .disabled = disabled }, .cond = hash_mask, .filter = other & ~pushed, .other = pushed });
    }

    fn mergePath(self: *Planner, jr_id: u16, jr: JoinRel, outer_id: u16, inner_id: u16, kind: JoinType, mask: Mask, merge_mask: Mask, pushed: Mask, unique: bool, sf: SemiFactors) ?u16 {
        _ = jr_id;
        _ = sf;
        const p = &self.params;
        const outer = self.nodes[outer_id];
        const inner = self.nodes[inner_id];
        // Full joins need every clause mergeable.
        if (kind == .full and (mask & ~pushed) != merge_mask) return null;
        // No merge clauses (a clauseless full join): nothing to sort by.
        const sorted = merge_mask != 0;
        const outer_sorted = if (sorted) self.sortCostOf(outer) else outer.cost;
        const inner_sorted = if (sorted) self.sortCostOf(inner) else inner.cost;
        var startup = outer_sorted.startup + inner_sorted.startup;
        var run = outer_sorted.total - outer_sorted.startup;
        const inner_run = inner_sorted.total - inner_sorted.startup;
        const outer_rows = outer.rows;
        const inner_rows = inner.rows;
        const tuples = clampRows(outer_rows * inner_rows * self.maskSel(merge_mask));
        var rescanned: f64 = 0;
        if (!unique and kind != .semi and kind != .anti) {
            rescanned = tuples - inner_rows;
            if (rescanned < 0) rescanned = 0;
        }
        const ratio = 1.0 + rescanned / @max(inner_rows, 1);
        const bare = inner_run * ratio;
        const mat = inner_run + p.cpu_operator_cost * inner_rows * ratio;
        var materialize = false;
        if (mat < bare and p.enable_material) materialize = true;
        if (!materialize and p.enable_material and relationBytes(inner_rows, inner.width) > p.workMemBytes()) materialize = true;
        if (!sorted) materialize = true;
        run += if (materialize) mat else bare;
        const merge_qual = p.cpu_operator_cost * @as(f64, @floatFromInt(@popCount(merge_mask)));
        run += merge_qual * (outer_rows + inner_rows * ratio);
        const other = mask & ~merge_mask;
        var out_tuples = tuples;
        if (kind == .semi or kind == .anti) out_tuples = jr.rows;
        const cpu_per_tuple = p.cpu_tuple_cost + p.cpu_operator_cost * self.clauseOps(other);
        run += cpu_per_tuple * out_tuples;
        startup += 0;
        const disabled = outer_sorted.disabled + inner_sorted.disabled + @as(u16, if (p.enable_mergejoin) 0 else 1);
        return self.newNode(.{ .kind = .merge_join, .join = kind, .outer = outer_id, .inner = inner_id, .set = jr.set, .rows = jr.rows, .width = jr.width, .cost = .{ .startup = startup, .total = startup + run, .disabled = disabled }, .cond = merge_mask, .filter = other & ~pushed, .other = pushed, .sort_outer = sorted, .sort_inner = sorted, .material_inner = materialize });
    }

    fn sortCostOf(self: *const Planner, n: Node) Cost {
        return self.costSort(n.cost, n.rows, n.width, 0);
    }

    // ---- search ------------------------------------------------------------

    /// standard_join_search; returns the cheapest path for every relation.
    pub fn search(self: *Planner) ?u16 {
        if (self.overflow or self.rel_count == 0) return null;
        self.total_pages = 0;
        for (self.rels[0..self.rel_count]) |*rel| {
            if (rel.kind == .table) self.total_pages += rel.pages;
        }
        self.level_start[1] = 0;
        for (0..self.rel_count) |r| self.baseRel(@intCast(r)) orelse return null;
        self.level_start[2] = self.joinrel_count;
        const n = self.rel_count;
        if (n == 1) return pathOrNull(self.joinrels[0].cheapest);
        var level: usize = 2;
        while (level <= n) : (level += 1) {
            const start = self.joinrel_count;
            self.joinLevel(level) orelse return null;
            if (self.joinrel_count == start) {
                // No legal join with clauses: force cartesian products.
                self.joinLevelClauseless(level) orelse return null;
            }
            self.level_start[level + 1] = self.joinrel_count;
            if (self.joinrel_count == start) return null;
        }
        const all: Set = if (n == 32) 0xffffffff else bit(n) - 1;
        const final = self.findJoinRel(all) orelse return null;
        // A joinrel no join method could build (no legal path) has none.
        return pathOrNull(self.joinrels[final].cheapest);
    }

    fn pathOrNull(path: u16) ?u16 {
        return if (path == none) null else path;
    }

    fn levelRange(self: *const Planner, level: usize) [2]u16 {
        return .{ self.level_start[level], self.level_start[level + 1] };
    }

    /// join_search_one_level.
    fn joinLevel(self: *Planner, level: usize) ?void {
        const prev = self.levelRange(level - 1);
        const base = self.levelRange(1);
        var i = prev[0];
        while (i < prev[1]) : (i += 1) {
            const old = self.joinrels[i].set;
            const has_clauses = self.hasAnyJoinClause(old);
            var first = base[0];
            if (level == 2) first = i + 1;
            var j = first;
            while (j < base[1]) : (j += 1) {
                const other = self.joinrels[j].set;
                if (overlap(old, other)) continue;
                if (has_clauses) {
                    if (!self.haveJoinClause(old, other)) continue;
                } else if (self.hasAnyJoinClause(other) and false) continue;
                self.makeJoinRel(i, j) orelse return null;
            }
        }
        // Bushy plans: level k from levels j and k - j, both >= 2.
        var k: usize = 2;
        while (k <= level / 2) : (k += 1) {
            const left = self.levelRange(k);
            const right = self.levelRange(level - k);
            var a = left[0];
            while (a < left[1]) : (a += 1) {
                const aset = self.joinrels[a].set;
                if (!self.hasAnyJoinClause(aset)) continue;
                var b = if (k == level - k) a + 1 else right[0];
                while (b < right[1]) : (b += 1) {
                    const bset = self.joinrels[b].set;
                    if (overlap(aset, bset)) continue;
                    if (!self.haveJoinClause(aset, bset)) continue;
                    self.makeJoinRel(a, b) orelse return null;
                }
            }
        }
    }

    fn joinLevelClauseless(self: *Planner, level: usize) ?void {
        const prev = self.levelRange(level - 1);
        const base = self.levelRange(1);
        var i = prev[0];
        while (i < prev[1]) : (i += 1) {
            var j = base[0];
            while (j < base[1]) : (j += 1) {
                if (overlap(self.joinrels[i].set, self.joinrels[j].set)) continue;
                self.makeJoinRel(i, j) orelse return null;
            }
        }
    }

    // ---- upper planning helpers (planner.c, costsize.c) ------------------------

    /// cost_agg. `strategy`: plain, sorted or hashed.
    pub const AggStrategy = enum { plain, sorted, hashed };
    pub fn costAgg(self: *const Planner, strategy: AggStrategy, aggs: f64, group_cols: f64, groups: f64, input: Cost, input_rows: f64, width: f64) Cost {
        const p = &self.params;
        const trans = p.cpu_operator_cost * aggs;
        switch (strategy) {
            .plain => {
                const startup = input.total + trans * input_rows;
                return .{ .startup = startup, .total = startup + p.cpu_tuple_cost, .disabled = input.disabled };
            },
            .sorted => {
                const startup = input.startup;
                var total = input.total + p.cpu_operator_cost * group_cols * input_rows + trans * input_rows;
                total += p.cpu_tuple_cost * groups;
                return .{ .startup = startup, .total = total, .disabled = input.disabled };
            },
            .hashed => {
                var startup = input.total + p.cpu_operator_cost * group_cols * input_rows + trans * input_rows;
                var total = startup + p.cpu_tuple_cost * groups;
                // Spilling past hash_mem (hash_agg_set_limits / cost_agg).
                const entry = maxAlign(width) + heap_tuple_header + 16 + aggs * 8;
                const mem = p.hashMemBytes();
                if (groups * entry > mem) {
                    const pages = pageCount(input_rows, width);
                    const depth = @max(1.0, @ceil(@log(groups * entry / mem) / @log(32.0)));
                    const spill = depth * pages * 2.0;
                    startup += spill * p.random_page_cost * 0.5;
                    total += spill * p.seq_page_cost * 2.0 + p.cpu_tuple_cost * 2.0 * input_rows * depth;
                }
                return .{ .startup = startup, .total = total, .disabled = input.disabled + @as(u16, if (p.enable_hashagg) 0 else 1) };
            },
        }
    }

    /// Unique over sorted input (create_upper_unique_path).
    pub fn costUnique(self: *const Planner, input: Cost, input_rows: f64, cols: f64) Cost {
        return .{ .startup = input.startup, .total = input.total + self.params.cpu_operator_cost * cols * input_rows, .disabled = input.disabled };
    }

    /// cost_group (Group node over sorted input).
    pub fn costGroup(self: *const Planner, input: Cost, input_rows: f64, cols: f64) Cost {
        return self.costUnique(input, input_rows, cols);
    }

    /// Fractional cost of fetching `fraction` of a path's rows.
    pub fn fractional(cost: Cost, fraction: f64) f64 {
        if (fraction <= 0 or fraction >= 1) return cost.total;
        return cost.startup + (cost.total - cost.startup) * fraction;
    }
};

pub fn clampSel(sel: f64) f64 {
    if (sel < 0) return 0;
    if (sel > 1) return 1;
    return sel;
}

/// estimate_rel_size for a heap: tuples and pages PostgreSQL would assume.
/// `real_pages`: the relation's pages now; `stats_tuples` / `stats_pages`:
/// pg_class.reltuples / relpages (negative tuples: never vacuumed or
/// analyzed); `data_width`: get_rel_data_width over every column.
pub fn estimateRelSize(real_pages_in: f64, stats_tuples: f64, stats_pages: f64, data_width: f64, has_subclass: bool) struct { tuples: f64, pages: f64 } {
    var cur = real_pages_in;
    if (cur < 10 and stats_tuples < 0 and !has_subclass) cur = 10;
    if (cur == 0) return .{ .tuples = 0, .pages = 0 };
    var density: f64 = 0;
    if (stats_tuples >= 0 and stats_pages > 0) {
        density = stats_tuples / stats_pages;
    } else {
        const tuple_width = data_width + heap_tuple_header + item_id;
        density = @floor((block_size - page_header) / tuple_width);
    }
    return .{ .tuples = rint(density * cur), .pages = cur };
}

/// Heap pages for `rows` tuples of `avg_tuple` bytes (header included):
/// 8 kB pages with a 24 byte header and a 4 byte line pointer per tuple.
pub fn heapPages(rows: f64, avg_tuple: f64) f64 {
    if (rows <= 0) return 0;
    const per_page = @floor((block_size - page_header) / (maxAlign(avg_tuple) + item_id));
    if (per_page < 1) return rows;
    return @ceil(rows / per_page);
}

/// Btree index pages for `rows` entries of `key_width` bytes (index tuple
/// header 8, line pointer 4, 90% leaf fill, metapage and root).
pub fn btreePages(rows: f64, key_width: f64) struct { pages: f64, height: f64 } {
    const tuple = maxAlign(8.0 + key_width) + item_id;
    const usable = (block_size - page_header - 16.0) * 0.9;
    const per_leaf = @max(1.0, @floor(usable / tuple));
    const leaves = @max(1.0, @ceil(rows / per_leaf));
    var height: f64 = 0;
    var level = leaves;
    var pages = leaves;
    const fanout = @max(2.0, @floor((block_size - page_header - 16.0) / tuple));
    while (level > 1) {
        level = @ceil(level / fanout);
        pages += level;
        height += 1;
    }
    return .{ .pages = pages + 1, .height = height };
}

test "planner basics" {
    var planner: Planner = .{};
    const a = planner.addRel(.{ .tuples = 1000, .pages = 10, .width = 8 }).?;
    const b = planner.addRel(.{ .tuples = 1000, .pages = 10, .width = 8 }).?;
    _ = planner.addClause(.{ .required = bit(a) | bit(b), .left = bit(a), .right = bit(b), .hashable = true, .mergeable = true, .sel = 0.001, .left_rel = a, .right_rel = b, .left_nd = 1000, .right_nd = 1000, .left_nd_default = false, .right_nd_default = false }).?;
    const root = planner.search().?;
    try std.testing.expect(planner.pathNode(root).kind == .hash_join);
}
