//! References to compressed columns in a bound statement
//! (docs/SQL_COMPRESSION.md).
//!
//! The binder marks each reference to a column whose stored values may be
//! compressed (Column.packs) and, once the statement is bound, `seal` turns
//! each marked one into a call of the internal `compressed_value` over the
//! column. The call restores the value into the statement's value memory
//! (value.sig Io.unpacked). A statement that names no such column is not
//! looked at, and its references stay the bare columns they were: reading
//! them costs what it did.
//!
//! What only asks how the value is stored, or whether there is one, keeps
//! the bare column: pg_column_size and its kin, IS [NOT] NULL and count().
//!
//! A test or another by-value result over a restored value is wrapped in a
//! second form of the call that gives the value's memory back, so a filter
//! over many rows needs room for one row's values.
const ast = @import("ast.sig");
const FB = @import("functions_builtin.sig");
const types = @import("types.sig");
const Error = types.Error;
const none = ast.none;

/// `integer` bit of the call form that gives the memory back.
pub const scope_flag: i64 = 0x200;

/// Whether `n` is a compressed_value call of either form.
pub fn isCall(n: *const ast.Node) bool {
    return n.kind == .function and n.func == .builtin_immutable and FB.of(n) == .compressed_value;
}

/// Marks a bound column reference.
pub fn mark(pool: anytype, n: *ast.Node) void {
    n.within_group = true;
    pool.compressed = true;
}

/// Turns the pool's marked references into calls. `plans`: the
/// statement's plan blocks (an optional pointer).
pub noinline fn seal(pool: anytype, plans: anytype) Error!void {
    pool.compressed = false;
    const len: usize = pool.len;
    const from: usize = if (pool.sealed_len <= len) pool.sealed_len else 0;
    for (pool.nodes[0..len]) |*n| switch (n.kind) {
        .test_op => if (n.test_kind == .is_null or n.test_kind == .is_not_null) keepStored(pool, n.a),
        .aggregate => if (n.agg == .count and !n.distinct) keepStored(pool, n.a),
        .function => switch (n.func) {
            .builtin_immutable, .builtin_stable, .builtin_volatile => switch (FB.of(n)) {
                .pg_column_size, .pg_column_compression, .pg_column_toast_chunk_id => keepStored(pool, n.b),
                else => {},
            },
            else => {},
        },
        else => {},
    };
    if (plans) |all| for (all.items[0..all.len]) |*plan| {
        for (plan.aggs[0..plan.agg_count]) |*agg| if (agg.kind == .count and !agg.distinct) keepStored(pool, agg.arg);
    };
    for (0..len) |id| {
        const n = &pool.nodes[id];
        if (n.kind != .column or !n.within_group) continue;
        var column = n.*;
        column.within_group = false;
        column.next = none;
        const child = try pool.add(column);
        // `column` stays: the T-SQL OUTPUT list reads it.
        n.within_group = false;
        n.kind = .function;
        n.func = .builtin_immutable;
        n.integer = @intFromEnum(FB.Fn.compressed_value);
        n.b = child;
        n.relation = 0;
        n.level = 0;
        n.name = .{};
        n.qualifier = .{};
        n.depth = 2;
    }
    for (from..len) |id| {
        const n = &pool.nodes[id];
        if (!wrappable(pool, n) or reads(pool, @intCast(id)) != .restored) continue;
        const outer = n.*;
        var inner = outer;
        inner.next = none;
        const child = try pool.add(inner);
        n.* = .{
            .kind = .function,
            .func = .builtin_immutable,
            .integer = @as(i64, @intFromEnum(FB.Fn.compressed_value)) | scope_flag,
            .b = child,
            .next = outer.next,
            .ty = outer.ty,
            .typmod = outer.typmod,
            .reg = outer.reg,
            .collation = outer.collation,
            .collation_state = outer.collation_state,
            .input_ctype = outer.input_ctype,
            .nominal = outer.nominal,
            .nominal_array = outer.nominal_array,
            .depth = outer.depth,
        };
    }
    pool.sealed_len = pool.len;
}

fn keepStored(pool: anytype, id: u16) void {
    if (id == none) return;
    const n = &pool.nodes[id];
    if (n.kind == .column) n.within_group = false;
}

/// Results that live in their cell alone.
fn byValue(ty: ast.Type) bool {
    return switch (ty) {
        .boolean, .int2, .int4, .int8, .float4, .float8, .date, .time, .timestamp, .timestamptz, .oid => true,
        else => false,
    };
}

fn wrappable(pool: anytype, n: *const ast.Node) bool {
    if (!byValue(n.ty)) return false;
    return switch (n.kind) {
        // An equality of two FROM items' columns may be a join key.
        .binary => n.op != .eq or fixed(pool, n.a) or fixed(pool, n.b),
        .like, .between, .in_list, .test_op, .cast => true,
        .function => !isCall(n),
        else => false,
    };
}

fn fixed(pool: anytype, id: u16) bool {
    if (id == none) return false;
    const n = &pool.nodes[id];
    return n.constant or n.kind == .param;
}

const Reads = enum { nothing, restored, refused };

/// Whether evaluating `id` restores a compressed value, and does nothing
/// that outlives the evaluation (a subquery's result, a routine's effects).
fn reads(pool: anytype, id: u16) Reads {
    if (id == none) return .nothing;
    const n = &pool.nodes[id];
    if (n.domain_cast or n.window != none) return .refused;
    const listed = switch (n.kind) {
        .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal, .param, .column => return .nothing,
        .unary, .binary, .and_op, .or_op, .not_op, .test_op, .between, .like, .when_arm, .nullif, .cast, .at_zone => false,
        .in_list, .case_expr, .coalesce => true,
        .function => blk: {
            if (isCall(n)) return if (n.integer & scope_flag != 0) .nothing else .restored;
            if (!ast.canRepeatFunction(n.func)) return .refused;
            break :blk true;
        },
        else => return .refused,
    };
    var out: Reads = .nothing;
    for ([_]u16{ n.a, n.c, if (listed) none else n.b }) |child| switch (reads(pool, child)) {
        .refused => return .refused,
        .restored => out = .restored,
        .nothing => {},
    };
    var item = if (listed) n.b else none;
    while (item != none) : (item = pool.nodes[item].next) switch (reads(pool, item)) {
        .refused => return .refused,
        .restored => out = .restored,
        .nothing => {},
    };
    return out;
}
