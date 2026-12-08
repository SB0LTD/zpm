//! Integer expressions over a few columns of one table, evaluated 64 rows at
//! a time from the compact projection (docs/SQL_FILTERED_FOLDS.md).
//!
//! An expression built from at most `max_columns` integral columns of the
//! scanned table and integer constants by +, -, *, unary - and unary + is
//! compiled into a stack program. It is accepted only if evaluation can never
//! raise: over the columns' conservative bounds (every version ever inserted,
//! never narrowed), every node's value interval must lie in that node's type
//! (int2, int4, int8). Wrapping i64 arithmetic is then exact.
//!
//! NULL: the expression is NULL exactly when one of its columns is; callers
//! AND the columns' non-NULL masks (`Program.columns`).
const ast = @import("ast.sig");

pub const max_columns = 4;
pub const max_steps = 16;
pub const max_depth = 8;
pub const block = 64;

pub const Step = struct {
    kind: enum(u8) { column, constant, add, sub, mul, neg },
    /// Index into `Program.columns` (column) or unused.
    slot: u8 = 0,
    value: i64 = 0,
};

pub const Program = struct {
    steps: [max_steps]Step = undefined,
    step_count: u8 = 0,
    columns: [max_columns]u16 = undefined,
    column_count: u8 = 0,
    /// Value interval of the whole expression over the bounds.
    low: i128 = 0,
    high: i128 = 0,

    /// Same steps over the same columns: the same values.
    pub fn same(a: *const Program, b: *const Program) bool {
        if (a.step_count != b.step_count or a.column_count != b.column_count) return false;
        for (a.columns[0..a.column_count], b.columns[0..b.column_count]) |x, y| if (x != y) return false;
        for (a.steps[0..a.step_count], b.steps[0..b.step_count]) |x, y| {
            if (x.kind != y.kind) return false;
            switch (x.kind) {
                .column => if (x.slot != y.slot) return false,
                .constant => if (x.value != y.value) return false,
                else => {},
            }
        }
        return true;
    }

    /// out[i] = the expression for row i of the block, from the decoded
    /// column blocks `inputs[slot][0..count]`. Rows whose columns are NULL
    /// hold an unspecified value.
    pub fn eval(program: *const Program, inputs: *const [max_columns][block]i64, count: usize, out: *[block]i64) void {
        var stack: [max_depth][block]i64 = undefined;
        var top: usize = 0;
        for (program.steps[0..program.step_count]) |step| {
            switch (step.kind) {
                .column => {
                    @memcpy(stack[top][0..count], inputs[step.slot][0..count]);
                    top += 1;
                },
                .constant => {
                    @memset(stack[top][0..count], step.value);
                    top += 1;
                },
                .neg => for (stack[top - 1][0..count]) |*value| {
                    value.* = 0 -% value.*;
                },
                .add, .sub, .mul => {
                    top -= 1;
                    const right = &stack[top];
                    const left = &stack[top - 1];
                    switch (step.kind) {
                        .add => for (left[0..count], right[0..count]) |*a, b| {
                            a.* +%= b;
                        },
                        .sub => for (left[0..count], right[0..count]) |*a, b| {
                            a.* -%= b;
                        },
                        else => for (left[0..count], right[0..count]) |*a, b| {
                            a.* *%= b;
                        },
                    }
                },
            }
        }
        @memcpy(out[0..count], stack[0][0..count]);
    }

    /// The expression for one row from its column values `inputs[slot]`
    /// (the same wrapping arithmetic as `eval`).
    pub fn evalRow(program: *const Program, inputs: *const [max_columns]i64) i64 {
        var stack: [max_depth]i64 = undefined;
        var top: usize = 0;
        for (program.steps[0..program.step_count]) |step| {
            switch (step.kind) {
                .column => {
                    stack[top] = inputs[step.slot];
                    top += 1;
                },
                .constant => {
                    stack[top] = step.value;
                    top += 1;
                },
                .neg => stack[top - 1] = 0 -% stack[top - 1],
                .add, .sub, .mul => {
                    top -= 1;
                    const right = stack[top];
                    stack[top - 1] = switch (step.kind) {
                        .add => stack[top - 1] +% right,
                        .sub => stack[top - 1] -% right,
                        else => stack[top - 1] *% right,
                    };
                },
            }
        }
        return stack[0];
    }
};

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

const Interval = struct { low: i128, high: i128, depth: u8 };

/// `Source` supplies `nodes: []const ast.Node`, `constant(*const ast.Node)
/// ?i64` (an int literal or bound integer parameter) and `bounds(column: u16)
/// ?[2]i64` (the column's conservative value bounds).
fn emit(source: anytype, program: *Program, id: u16, depth: u8) ?Interval {
    if (depth == 0 or id >= source.nodes.len) return null;
    const node = &source.nodes[id];
    const range = typeRange(node.ty) orelse return null;
    var result: Interval = undefined;
    switch (node.kind) {
        .int_literal, .param => {
            const value = source.constant(node) orelse return null;
            if (!push(program, .{ .kind = .constant, .value = value })) return null;
            result = .{ .low = value, .high = value, .depth = 1 };
        },
        .column => {
            if (node.level != 0 or node.relation != 0) return null;
            const bounds = source.bounds(node.column) orelse return null;
            const slot = columnSlot(program, node.column) orelse return null;
            if (!push(program, .{ .kind = .column, .slot = slot })) return null;
            result = .{ .low = bounds[0], .high = bounds[1], .depth = 1 };
        },
        .unary => {
            const inner = emit(source, program, node.a, depth - 1) orelse return null;
            switch (node.op) {
                .pos => result = inner,
                .neg => {
                    if (!push(program, .{ .kind = .neg })) return null;
                    result = .{ .low = -inner.high, .high = -inner.low, .depth = inner.depth };
                },
                else => return null,
            }
        },
        .binary => {
            const kind: @FieldType(Step, "kind") = switch (node.op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                else => return null,
            };
            const left = emit(source, program, node.a, depth - 1) orelse return null;
            const right = emit(source, program, node.b, depth - 1) orelse return null;
            if (!push(program, .{ .kind = kind })) return null;
            const needed = @max(left.depth, right.depth + 1);
            if (needed > max_depth) return null;
            result = switch (kind) {
                .add => .{ .low = left.low + right.low, .high = left.high + right.high, .depth = needed },
                .sub => .{ .low = left.low - right.high, .high = left.high - right.low, .depth = needed },
                else => blk: {
                    const products = [4]i128{ left.low * right.low, left.low * right.high, left.high * right.low, left.high * right.high };
                    var low = products[0];
                    var high = products[0];
                    for (products[1..]) |product| {
                        low = @min(low, product);
                        high = @max(high, product);
                    }
                    break :blk .{ .low = low, .high = high, .depth = needed };
                },
            };
        },
        else => return null,
    }
    // Every intermediate value of every possible row fits its type, so
    // evaluation never raises (operands are within i64, so i128 is exact).
    if (result.low < range[0] or result.high > range[1]) return null;
    return result;
}

fn push(program: *Program, step: Step) bool {
    if (program.step_count == max_steps) return false;
    program.steps[program.step_count] = step;
    program.step_count += 1;
    return true;
}

fn columnSlot(program: *Program, column: u16) ?u8 {
    for (program.columns[0..program.column_count], 0..) |known, slot| if (known == column) return @intCast(slot);
    if (program.column_count == max_columns) return null;
    program.columns[program.column_count] = column;
    program.column_count += 1;
    return program.column_count - 1;
}

/// The program of `expression`, or null if it is not such an expression
/// (at least one column) or its evaluation could raise.
pub fn compile(source: anytype, expression: u16) ?Program {
    var program: Program = .{ .step_count = 0, .column_count = 0 };
    const interval = emit(source, &program, expression, 12) orelse return null;
    if (program.column_count == 0) return null;
    program.low = interval.low;
    program.high = interval.high;
    return program;
}
