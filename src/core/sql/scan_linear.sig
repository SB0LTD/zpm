//! Linear predicates over one integral column (docs/SQL_LINEAR_PREDICATES.md).
//!
//! `E op k`, where E is built from one column `c` with integer constants by
//! +, -, *, unary - and unary +, is `s * c + o op k` for exact integers s and
//! o, hence `c op' k'` for one integer k' (or a predicate that holds for
//! every / no non-NULL c). The rewrite is exact only if evaluating E can
//! never raise: every intermediate node's value, over the conservative bounds
//! of c (every version ever inserted, never narrowed), must lie in that
//! node's type. Otherwise the caller keeps expression evaluation.
//!
//! NULL behaves as before: E is NULL exactly when c is, and both forms then
//! keep no row.
const ast = @import("ast.sig");

pub const Rewritten = struct { column: u16, op: ast.Op, value: i64 };

const Form = struct {
    column: u16,
    /// E = scale * c + offset.
    scale: i128,
    offset: i128,
    /// Value range of E over the column's bounds.
    low: i128,
    high: i128,
};

const limit: i128 = 1 << 64;
const i64_min: i128 = -0x8000000000000000;
const i64_max: i128 = 0x7fffffffffffffff;

fn typeRange(ty: ast.Type) ?[2]i128 {
    return switch (ty) {
        .int2 => .{ -32768, 32767 },
        .int4 => .{ -2147483648, 2147483647 },
        .int8 => .{ i64_min, i64_max },
        else => null,
    };
}

/// `Source` supplies `nodes: []const ast.Node`, `constant(*const ast.Node)
/// ?i64` (an int literal or bound integer parameter) and `bounds(column: u16)
/// ?[2]i64` (the column's conservative value bounds).
fn form(source: anytype, id: u16, depth: u8) ?Form {
    if (depth == 0 or id >= source.nodes.len) return null;
    const node = &source.nodes[id];
    const range = typeRange(node.ty) orelse return null;
    var result: Form = undefined;
    switch (node.kind) {
        .column => {
            if (node.level != 0 or node.relation != 0) return null;
            const bounds = source.bounds(node.column) orelse return null;
            result = .{ .column = node.column, .scale = 1, .offset = 0, .low = bounds[0], .high = bounds[1] };
        },
        .unary => {
            const inner = form(source, node.a, depth - 1) orelse return null;
            result = switch (node.op) {
                .pos => inner,
                .neg => .{ .column = inner.column, .scale = -inner.scale, .offset = -inner.offset, .low = -inner.high, .high = -inner.low },
                else => return null,
            };
        },
        .binary => {
            const left_constant = constantOf(source, node.a);
            const right_constant = constantOf(source, node.b);
            if ((left_constant == null) == (right_constant == null)) return null;
            const c: i128 = left_constant orelse right_constant.?;
            const inner = form(source, if (left_constant == null) node.a else node.b, depth - 1) orelse return null;
            result = inner;
            switch (node.op) {
                .add => {
                    result.offset += c;
                    result.low += c;
                    result.high += c;
                },
                .sub => if (right_constant != null) {
                    result.offset -= c;
                    result.low -= c;
                    result.high -= c;
                } else {
                    result = .{ .column = inner.column, .scale = -inner.scale, .offset = c - inner.offset, .low = c - inner.high, .high = c - inner.low };
                },
                .mul => {
                    result.scale *= c;
                    result.offset *= c;
                    const a = inner.low * c;
                    const b = inner.high * c;
                    result.low = @min(a, b);
                    result.high = @max(a, b);
                },
                else => return null,
            }
        },
        else => return null,
    }
    // Every intermediate value of every possible row fits its type, so
    // evaluation never raises; coefficients stay far from i128 limits.
    if (result.low < range[0] or result.high > range[1]) return null;
    if (result.scale <= -limit or result.scale >= limit or result.offset <= -limit or result.offset >= limit) return null;
    return result;
}

fn constantOf(source: anytype, id: u16) ?i128 {
    if (id >= source.nodes.len) return null;
    const node = &source.nodes[id];
    if (node.kind == .unary and (node.op == .neg or node.op == .pos)) {
        const inner = constantOf(source, node.a) orelse return null;
        return if (node.op == .neg) -inner else inner;
    }
    if (node.kind != .int_literal and node.kind != .param) return null;
    if (typeRange(node.ty) == null and node.kind == .param) return null;
    return @as(i128, source.constant(node) orelse return null);
}

fn flip(op: ast.Op) ast.Op {
    return switch (op) { .lt => .gt, .le => .ge, .gt => .lt, .ge => .le, else => op };
}

/// A predicate every non-NULL value passes / none passes.
fn always(column: u16) Rewritten {
    return .{ .column = column, .op = .ge, .value = @intCast(i64_min) };
}
fn never(column: u16) Rewritten {
    return .{ .column = column, .op = .lt, .value = @intCast(i64_min) };
}

/// `node(expression) op k` as one comparison of a column, or null when
/// the expression is a plain column or the rewrite cannot be proved exact.
pub fn rewrite(source: anytype, expression: u16, op: ast.Op, k: i64) ?Rewritten {
    switch (op) { .eq, .ne, .lt, .le, .gt, .ge => {}, else => return null }
    if (expression >= source.nodes.len or source.nodes[expression].kind == .column) return null;
    const f = form(source, expression, 8) orelse return null;
    var scale = f.scale;
    var m: i128 = @as(i128, k) - f.offset;
    var compare = op;
    if (scale == 0) {
        // E is the constant `offset` for every non-NULL row.
        const holds = switch (op) {
            .eq => f.offset == k, .ne => f.offset != k,
            .lt => f.offset < k, .le => f.offset <= k,
            .gt => f.offset > k, .ge => f.offset >= k,
            else => unreachable,
        };
        return if (holds) always(f.column) else never(f.column);
    }
    if (scale < 0) {
        scale = -scale;
        m = -m;
        compare = flip(compare);
    }
    const floor = @divFloor(m, scale);
    const ceil = -@divFloor(-m, scale);
    const exact = @mod(m, scale) == 0;
    const target: i128 = switch (compare) {
        .eq => if (!exact) return never(f.column) else floor,
        .ne => if (!exact) return always(f.column) else floor,
        .lt, .ge => ceil,
        .le, .gt => floor,
        else => unreachable,
    };
    if (target < i64_min or target > i64_max) {
        // Every i64 column value lies on one side of the target.
        const above = target > i64_max;
        return switch (compare) {
            .eq => never(f.column),
            .ne => always(f.column),
            .lt, .le => if (above) always(f.column) else never(f.column),
            .gt, .ge => if (above) never(f.column) else always(f.column),
            else => unreachable,
        };
    }
    return .{ .column = f.column, .op = compare, .value = @intCast(target) };
}
