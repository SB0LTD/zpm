//! Nested statement execution (conformance lane B11 wave 4,
//! docs/SQL_NESTED_STATEMENTS.md): a statement that runs while another
//! statement is executing (the SQL of a trigger function, of a function
//! called from an expression, or a rule action) gets a pristine statement
//! workspace and leaves the suspended statement's workspace exactly as it
//! found it.
//!
//! The suspended statement keeps its query cells, refs and value bytes in
//! place: the nested statement works only in the free middle of the query
//! workspace (Work floors and tops). Everything else the nested statement
//! would overwrite (the used part of the node pool, the plans, the
//! expansion text and the statement-scoped scalars of the Database) is
//! copied into the top of that free middle, below the suspended statement's
//! top cells, and copied back when the nested statement ends, whether it
//! succeeded or failed. Nothing allocates; a workspace too full to hold the
//! saved state is WorkspaceCapacity (54000).
//!
//! One `Stream` walk serves three modes over the same field order: measure
//! (the bytes needed), save and restore. Variable-length parts follow the
//! scalars that give their length, so a restore reads the length before the
//! items. Saved values never point into the saved region itself.
pub const Mode = enum { measure, save, restore };

pub const Stream = struct {
    mode: Mode,
    bytes: [*]u8 = undefined,
    at: usize = 0,

    /// One value of any type.
    pub fn value(self: *Stream, pointer: anytype) void {
        const T = @typeInfo(@TypeOf(pointer)).pointer.child;
        self.raw(@ptrCast(pointer), @sizeOf(T));
    }

    /// The first `count` items of an array.
    pub fn prefix(self: *Stream, array: anytype, count: usize) void {
        const Array = @typeInfo(@TypeOf(array)).pointer.child;
        const Item = @typeInfo(Array).array.child;
        if (count == 0) return;
        self.raw(@ptrCast(&array[0]), count * @sizeOf(Item));
    }

    /// The last `count` items of an array.
    pub fn suffix(self: *Stream, array: anytype, count: usize) void {
        const Array = @typeInfo(@TypeOf(array)).pointer.child;
        const Item = @typeInfo(Array).array.child;
        if (count == 0) return;
        self.raw(@ptrCast(&array[array.len - count]), count * @sizeOf(Item));
    }

    /// Every field of a struct except the named ones (in declaration order).
    pub fn fieldsExcept(self: *Stream, object: anytype, comptime skip: []const []const u8) void {
        const T = @typeInfo(@TypeOf(object)).pointer.child;
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            if (comptime !listed(skip, name)) self.value(&@field(object, name));
        }
    }

    fn raw(self: *Stream, data: [*]u8, size: usize) void {
        switch (self.mode) {
            .measure => {},
            .save => @memcpy(self.bytes[self.at..][0..size], data[0..size]),
            .restore => @memcpy(data[0..size], self.bytes[self.at..][0..size]),
        }
        self.at += size;
    }
};

fn listed(comptime skip: []const []const u8, comptime name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    for (skip) |entry| {
        if (entry.len == name.len) {
            var same = true;
            for (entry, name) |a, b| same = same and a == b;
            if (same) return true;
        }
    }
    return false;
}

/// The statement workspace parts a nested statement replaces: the used
/// node pool, plans and expansion texts, and the query workspace's
/// statement scalars (its cells, refs and value bytes stay in place).
pub fn workspace(stream: *Stream, ws: anytype) void {
    // The pool the statement's nodes live in: a statement parsed before
    // its writer section (Workspace.override) has them in its own pool,
    // where the nested statement parses too.
    const pool = ws.pool();
    stream.fieldsExcept(pool, &.{ "windows", "nodes", "queries", "ctes", "cte_at", "window_partition", "window_partition_origin", "window_order", "window_order_origin", "targets", "names", "name_tags", "assignments", "column_defs", "actions", "index_elements", "returning_targets", "node_lists", "quote_names" });
    stream.prefix(&pool.windows, pool.window_len);
    stream.prefix(&pool.window_partition, pool.window_partition_len);
    stream.prefix(&pool.window_partition_origin, pool.window_partition_len);
    stream.prefix(&pool.window_order, pool.window_order_len);
    stream.prefix(&pool.window_order_origin, pool.window_order_len);
    stream.prefix(&pool.nodes, pool.len);
    // The lists kept at its end (Pool.keep).
    stream.suffix(&pool.nodes, pool.kept);
    stream.prefix(&pool.queries, pool.query_len);
    // The pooled lists (select lists, column-name and SET lists ...): what
    // is used of them. Blocks point into `targets` by address, and the
    // restore puts the list back where it was.
    stream.prefix(&pool.targets, pool.target_len);
    stream.prefix(&pool.names, pool.name_len);
    stream.prefix(&pool.name_tags, pool.name_len);
    stream.prefix(&pool.assignments, pool.assignment_len);
    stream.prefix(&pool.column_defs, pool.column_def_len);
    stream.prefix(&pool.actions, pool.action_len);
    stream.prefix(&pool.index_elements, pool.index_element_len);
    stream.prefix(&pool.returning_targets, pool.returning_target_len);
    stream.prefix(&pool.node_lists, pool.node_list_len);
    stream.prefix(&pool.quote_names, pool.quote_name_len);
    // The statement's WITH list and the list lengths its blocks were
    // created at (planner lane): what is used of them, like the rest.
    stream.prefix(&pool.ctes, pool.cte_len);
    stream.prefix(&pool.cte_at, @max(pool.query_len, pool.query_seen));
    const plans = &ws.plans;
    stream.fieldsExcept(plans, &.{ "items", "ctes", "dml", "constant_cells", "constant_deps", "column_names", "column_tys", "column_typmods", "column_collations", "column_set_calls", "width_targets", "width_planned", "width_prunable", "width_required", "width_constant_known", "width_window_late", "width_window_origins", "width_order" });
    stream.prefix(&plans.items, plans.len);
    stream.prefix(&plans.ctes, plans.cte_len);
    stream.prefix(&plans.dml, plans.dml_len);
    stream.prefix(&plans.constant_cells, plans.constant_len);
    stream.prefix(&plans.constant_deps, plans.constant_len);
    // The plans' column runs (plans point into them by address).
    stream.prefix(&plans.column_names, plans.column_len);
    stream.prefix(&plans.column_tys, plans.column_len);
    stream.prefix(&plans.column_typmods, plans.column_len);
    stream.prefix(&plans.column_collations, plans.column_len);
    stream.prefix(&plans.column_set_calls, plans.column_len);
    stream.prefix(&plans.width_targets, plans.width_len);
    stream.prefix(&plans.width_planned, plans.width_len);
    stream.prefix(&plans.width_prunable, plans.width_len);
    stream.prefix(&plans.width_required, plans.width_len);
    stream.prefix(&plans.width_constant_known, plans.width_len);
    stream.prefix(&plans.width_window_late, plans.width_len);
    stream.prefix(&plans.width_window_origins, plans.width_len);
    stream.prefix(&plans.width_order, plans.width_len);
    // The per-plan caches of the plans the statement has, not of every
    // plan a statement may have: the cost of suspending a statement does
    // not grow with Config.subqueries.
    stream.fieldsExcept(&ws.query, &.{ "cells", "refs", "value_backing", "cache" });
    stream.prefix(&ws.query.cache, plans.len);
    stream.fieldsExcept(ws, &.{ "nodes", "plans", "query", "expansion", "expanded" });
    stream.prefix(&ws.expanded, @min(ws.expanded_count, ws.expanded.len));
    stream.prefix(&ws.expansion, @min(ws.expansion_used, ws.expansion.len));
}

/// Bytes of the suspended statement's value region (the nested statement's
/// value floor): what the running query's value bytes already hold.
pub fn valueFloor(work: anytype) usize {
    const values = &work.values;
    if (values.bytes.len == 0) return work.floor_values;
    const backing = work.valueBacking();
    const base = @intFromPtr(backing.ptr);
    const at = @intFromPtr(values.bytes.ptr);
    if (at < base or at > base + backing.len) return work.floor_values;
    return @min(at - base + values.used, backing.len);
}

/// Cells needed to hold `bytes`.
pub fn cellsFor(comptime Cell: type, bytes: usize) usize {
    return (bytes + @sizeOf(Cell) - 1) / @sizeOf(Cell);
}
