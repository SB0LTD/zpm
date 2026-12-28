//! pg_get_sequence_data(sequence_oid regclass, OUT last_value bigint, OUT
//! is_called boolean) RETURNS record: PostgreSQL 18's function pg_dump 18
//! reads every sequence's state with, in one query over pg_sequence:
//!
//!   SELECT seqrelid, format_type(seqtypid, NULL), seqstart, seqincrement,
//!          seqmax, seqmin, seqcache, seqcycle, last_value, is_called
//!   FROM pg_catalog.pg_sequence, pg_get_sequence_data(seqrelid)
//!   ORDER BY seqrelid;
//!
//! A call is a functions_builtin `builtin_volatile` call whose Fn is
//! pg_get_sequence_data (provolatile 'v', strict). Its argument is a
//! regclass: an untyped literal, text or varchar is looked up as
//! `'name'::regclass` does (42P01 when missing); an OID or an integer names
//! the relation directly. The Database answers through the sequence hook's
//! `sequence_data` with the values `SELECT last_value, is_called FROM seq`
//! reads (sequence values are not transactional: nextval and setval show at
//! once, and a sequence this transaction created or ALTERed shows its own
//! state). Like PostgreSQL 18.7 the result is one record of NULLs, not an
//! error, when the OID names no visible sequence (a table, view, index,
//! catalog, or nothing), when the current user has no SELECT on the
//! sequence (USAGE alone is not enough), and for another session's
//! temporary sequence. A NULL argument gives NULL.
//!
//! In FROM the record's fields are the columns `last_value` and `is_called`
//! (binder: a series-none plan with split_record); in an expression the
//! value is an anonymous record whose fields bind by those names, so
//! `(pg_get_sequence_data(s)).last_value` and `(...).*` work, and its text
//! is record_out's `(5,t)`.
const types = @import("types.sig");
const ast = @import("ast.sig");
const value_module = @import("value.sig");
const Error = types.Error;

/// pg_proc.oid of PostgreSQL 18.7.
pub const proc_oid: u32 = 6427;

/// The OUT parameters (pg_proc proargnames after `sequence_oid`).
pub const field_count: usize = 2;

pub fn fieldName(index: usize) []const u8 {
    return switch (index) {
        0 => "last_value",
        else => "is_called",
    };
}

pub fn fieldType(index: usize) ast.Type {
    return switch (index) {
        0 => .int8,
        else => .boolean,
    };
}

/// The relation OID an evaluated regclass argument names: an int2 / int4
/// argument converts to oid as PostgreSQL's binary coercion does (-1 is
/// 4294967295); int8 arrives range-checked by its cast. Null when the
/// value can name no relation.
pub fn relationOid(value: i64) ?u32 {
    if (value >= 0 and value <= 0xffff_ffff) return @intCast(value);
    if (value >= -0x8000_0000 and value < 0) return @bitCast(@as(i32, @intCast(value)));
    return null;
}

pub fn Eval(comptime config: types.Config, comptime E: type) type {
    const V = types.Values(config);
    return struct {
        /// The record (last_value, is_called) of the sequence the argument
        /// names, NULL fields when it reads as NULLs; NULL for NULL.
        pub noinline fn call(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            if (n.b == ast.none) return error.UndefinedFunction;
            const argument = try E.eval(ctx, n.b);
            if (argument == .null_value) return .null_value;
            if (argument != .integer) return error.TypeMismatch;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const read = hook.sequence_data orelse return error.UnsupportedStatement;
            var state: ?value_module.SequenceState = if (relationOid(argument.integer)) |oid| read(hook.ptr, oid) else null;
            if (state) |found| if (!found.readable) {
                state = null;
            };
            const last_value: V.Cell = if (state) |found| .{ .integer = found.last_value } else .null_value;
            const is_called: V.Cell = if (state) |found| .{ .boolean = found.is_called } else .null_value;
            var out: V.Text = .{};
            var builder = try V.Records.Builder.begin(&out, types.record_oid);
            try builder.append(types.dataTypeOf(fieldType(0)), -1, &last_value);
            try builder.append(types.dataTypeOf(fieldType(1)), -1, &is_called);
            return .{ .record = out };
        }

        /// pg_sequence_last_value(regclass): the last value written, NULL
        /// before the first nextval, without SELECT or USAGE and for
        /// another session's temporary sequence (sequence.c). An OID that
        /// names nothing is the failed relation open (XX000).
        pub noinline fn lastValue(ctx: *const E.Context, n: *const ast.Node) Error!V.Cell {
            if (n.b == ast.none) return error.UndefinedFunction;
            const argument = try E.eval(ctx, n.b);
            if (argument == .null_value) return .null_value;
            if (argument != .integer) return error.TypeMismatch;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const read = hook.sequence_data orelse return error.UnsupportedStatement;
            const oid = relationOid(argument.integer) orelse 0;
            const state = read(hook.ptr, oid) orelse {
                var name: [64]u8 = undefined;
                if (hook.relation_name(hook.ptr, oid, &name) != null) return .null_value;
                if (ctx.session.report) |report| _ = report.begin(error.InternalError).message("could not open relation with OID {d}", .{oid});
                return error.InternalError;
            };
            return if (state.observable and state.is_called) .{ .integer = state.last_value } else .null_value;
        }

        /// pg_sequence_parameters(sequence_oid oid): the record (start_value,
        /// minimum_value, maximum_value, increment, cycle_option, cache_size,
        /// data_type) of the sequence's pg_sequence row (sequence.c). The
        /// user needs SELECT, UPDATE or USAGE on it (42501); an OID naming
        /// no visible sequence is the cache lookup failure (XX000).
        pub noinline fn parameters(ctx: *const E.Context, n: *const ast.Node, cells: []const V.Cell) Error!V.Cell {
            _ = n;
            if (cells.len != 1) return error.UndefinedFunction;
            if (cells[0] == .null_value) return .null_value;
            const hook = ctx.session.sequences orelse return error.UnsupportedStatement;
            const read = hook.sequence_data orelse return error.UnsupportedStatement;
            const oid = relationOid(cells[0].integer) orelse 0;
            const state = read(hook.ptr, oid) orelse {
                // pg_class_aclcheck first: no relation of that OID is 42P01.
                var name: [64]u8 = undefined;
                if (hook.relation_name(hook.ptr, oid, &name) == null) {
                    if (ctx.session.report) |report| _ = report.begin(error.TableNotFound).message("relation with OID {d} does not exist", .{oid});
                    return error.TableNotFound;
                }
                if (ctx.session.report) |report| _ = report.begin(error.InternalError).message("cache lookup failed for sequence {d}", .{oid});
                return error.InternalError;
            };

            if (!state.usable) {
                if (ctx.session.report) |report| _ = report.begin(error.InsufficientPrivilege).message("permission denied for sequence {s}", .{state.name});
                return error.InsufficientPrivilege;
            }
            const fields = [_]V.Cell{
                .{ .integer = state.start }, .{ .integer = state.min },     .{ .integer = state.max },
                .{ .integer = state.increment }, .{ .boolean = state.cycle }, .{ .integer = state.cache },
                .{ .integer = state.type_oid },
            };
            var out: V.Text = .{};
            var builder = try V.Records.Builder.begin(&out, types.record_oid);
            for (&fields, parameter_fields) |*cell, field| try builder.append(types.dataTypeOf(field.ty), -1, cell);
            return .{ .record = out };
        }
    };
}

/// A field of a built-in's record result (functions_builtin.RecordField):
/// here pg_sequence_parameters' OUT parameters (pg_proc proargnames).
pub const ParameterField = struct { name: []const u8, ty: ast.Type };

pub const parameter_fields = [_]ParameterField{
    .{ .name = "start_value", .ty = .int8 },   .{ .name = "minimum_value", .ty = .int8 }, .{ .name = "maximum_value", .ty = .int8 },
    .{ .name = "increment", .ty = .int8 },     .{ .name = "cycle_option", .ty = .boolean }, .{ .name = "cache_size", .ty = .int8 },
    .{ .name = "data_type", .ty = .oid },
};
