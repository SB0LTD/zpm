//! Row construction for INSERT values and expression SET (Layer 0, design
//! §4.9). Expressions are evaluated against the old row (UPDATE) or no row
//! (INSERT), converted with assignment casts (inserted by the binder; MySQL/TDS
//! integer 0/1 into boolean here), coerced to the column typmod (NUMERIC(p,s)
//! rounding and 22003, TIMESTAMP(p) rounding) and checked (NOT NULL, int2/int4
//! range). Primary-key
//! uniqueness is checked per row as PostgreSQL's immediate unique index
//! does: a key is taken by any committed row this statement has not already
//! replaced, or by a version this statement created.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const storage = @import("storage.sig");
const expr = @import("expr.sig");
const value = @import("value.sig");
const messages = @import("messages.sig");
const Error = types.Error;
const none = ast.none;

pub fn Dml(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const E = expr.Eval(config);
    const Io = value.Io(config);
    return struct {
        /// Converts an evaluated value into the column's stored form.
        pub fn store(column: *const V.Column, evaluated: V.Cell, session: *const value.Session) Error!V.Cell {
            return storeAs(column, evaluated, session, false, true);
        }

        /// store() for a table row: a value longer than Config.text_bytes
        /// stays out of line, and the Database moves it into its value heap
        /// right before the row version is created (value-heap lane).
        pub fn storeValue(column: *const V.Column, evaluated: V.Cell, session: *const value.Session) Error!V.Cell {
            return storeAs(column, evaluated, session, true, true);
        }

        /// storeValue of a query's output of the column's own type (CREATE
        /// TABLE AS, a materialized view): a domain's values are taken as
        /// they are, as PostgreSQL does without a CoerceToDomain (an outer
        /// join may have made one of a NOT NULL domain null).
        pub fn storeOutput(column: *const V.Column, evaluated: V.Cell, session: *const value.Session) Error!V.Cell {
            return storeAs(column, evaluated, session, true, false);
        }

        fn storeAs(column: *const V.Column, evaluated: V.Cell, session: *const value.Session, out_of_line: bool, constrain: bool) Error!V.Cell {
            var cell = evaluated;
            switch (column.data_type) {
                .text, .name => if (cell != .null_value and cell != .text) {
                    cell = try E.toText(&evaluated, true, session);
                },
                .boolean => if (cell == .integer) {
                    // The binder admits integers here only for MySQL/TDS.
                    const integer = cell.integer;
                    if (integer != 0 and integer != 1) return error.TypeMismatch;
                    cell = .{ .boolean = integer == 1 };
                },
                else => {},
            }
            cell = Io.applyTypmodIn(cell, types.typeOfData(column.data_type), column.typmod, Io.spillRegion(session)) catch |err| {
                // bit(n) / bit varying(n): bit_in's length messages.
                if (cell == .bits) if (session.report) |report| messages.describeTypmod(report, err, types.typeOfData(column.data_type), column.typmod, cell.bits.len);
                // An infinite numeric fits no NUMERIC(p,s).
                if (cell == .numeric and (cell.numeric.special == .pinf or cell.numeric.special == .ninf) and column.typmod >= 4 and err == error.NumericValueOutOfRange)
                    if (session.report) |report| if (!report.describes(err)) messages.numericInfiniteOverflow(report, err, column.typmod);
                return storeFailure(session, column, err);
            };
            // Without bound value memory a long value is TextCapacity here, as before.
            (if (out_of_line and session.max_value_bytes != 0) V.validateValue(column, &cell) else V.validate(column, &cell)) catch |err| return storeFailure(session, column, err);
            // A domain column's value passes the domain's constraints
            // (CoerceToDomain; domains lane, B11 wave 6).
            if (constrain and column.domain != 0) try value.checkDomain(session, column.domain, &cell);
            return cell;
        }

        /// varchar(n) / bpchar(n) / numeric(p,s) / int2 / int4 coercion of
        /// a stored value: PostgreSQL's 22001 and 22003 messages.
        noinline fn storeFailure(session: *const value.Session, column: *const V.Column, err: Error) Error {
            const report = session.report orelse return err;
            // MySQL names the column, which also tells the failure from an
            // expression's (mysql_codes.sig).
            if (session.mysql) switch (err) {
                error.StringDataRightTruncation => {
                    _ = report.begin(err).message("Data too long for column '{s}'", .{column.name.slice()});
                    return err;
                },
                error.NumericValueOutOfRange, error.IntegerOverflow => {
                    _ = report.begin(err).message("Out of range value for column '{s}'", .{column.name.slice()});
                    return err;
                },
                else => {},
            };
            if (report.describes(err)) return err;
            // An array column's typmod is its elements' (varchar(n)[]).
            const element = types.elementData(column.data_type) orelse column.data_type;
            switch (err) {
                error.StringDataRightTruncation => switch (element) {
                    .varchar => _ = report.begin(err).message("value too long for type character varying({d})", .{column.typmod - 4}),

                    .bpchar => _ = report.begin(err).message("value too long for type character({d})", .{column.typmod - 4}),
                    else => {},
                },
                error.NumericValueOutOfRange, error.IntegerOverflow => switch (element) {
                    .numeric => if (column.typmod >= 4) {
                        _ = report.begin(err).message("numeric field overflow", .{});
                        messages.numericFieldDetail(report, column.typmod);
                    },
                    .smallint => _ = report.begin(err).message("smallint out of range", .{}),
                    .integer32 => _ = report.begin(err).message("integer out of range", .{}),
                    .integer => _ = report.begin(err).message("bigint out of range", .{}),
                    else => {},
                },
                else => {},
            }
            return err;
        }

        /// Bound column defaults and generation expressions (binder), and the
        /// table's CHECK constraints by constraint index (null: none bound).
        pub const Derived = struct {
            defaults: *const [config.columns]u16,
            generated: *const [config.columns]u16,
            checks: ?*const [config.table_constraints]u16 = null,
            /// The NOT NULL pass waits (an UPDATE through a partitioned
            /// table: the row's partition is decided first, ExecUpdateAct).
            defer_not_null: bool = false,
            /// The statement reads the row it writes (RETURNING): a virtual
            /// column that fails to compute fails the statement.
            reads_row: bool = false,
        };

        /// The bound CHECK constraints over an existing row (ALTER TABLE).
        pub fn checkRow(ctx: *const E.Context, table: *const S.Table, checks: *const [config.table_constraints]u16, cells: *const E.Row) Error!void {
            const empty: [config.columns]u16 = @splat(none);
            return checkConstraints(ctx, table, .{ .defaults = &empty, .generated = &empty, .checks = checks }, cells);
        }

        /// PostgreSQL ExecConstraints after NOT NULL: a CHECK that yields
        /// FALSE rejects the row (23514); NULL satisfies it.
        /// The failing constraint reported is the first by name, as
        /// PostgreSQL's relcache sorts the CHECKs (CheckConstraintFetch).
        fn checkConstraints(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *const E.Row) Error!void {
            const checks = derived.checks orelse return;
            if (try failedCheck(ctx, table, checks, cells, null)) |constraint| return checkViolation(ctx.session, table, constraint, cells, ctx.modified_columns);
        }

        /// The CHECK of `table` reported as failing, or null. PostgreSQL
        /// checks in name order (CheckConstraintFetch sorts them): after a
        /// failure only constraints named before it are still evaluated,
        /// so the first failing name is reported. `before`: a failure
        /// already found elsewhere, which a later name does not displace.
        pub fn failedCheck(ctx: *const E.Context, table: *const S.Table, checks: *const [config.table_constraints]u16, cells: *const E.Row, before: ?*const S.Constraint) Error!?*const S.Constraint {
            var failed: ?*const S.Constraint = null;
            for (table.constraints[0..table.constraint_count], 0..) |*constraint, index| {
                if (constraint.kind != .check) continue;
                const id = checks[index];
                if (id == none) continue;
                if (failed orelse before) |first| if (std.mem.order(u8, constraint.name.slice(), first.name.slice()) != .lt) continue;
                var sub = ctx.*;
                sub.source = constraint.expression.slice();
                sub.row = cells;
                const verdict = try E.eval(&sub, id);
                if (verdict == .boolean and !verdict.boolean) failed = constraint;
            }
            return failed;
        }

        /// ExecConstraints of a row a partitioned table routed to `leaf`:
        /// the messages name the partition, the failing row is shown in
        /// the root's column order (`root`, the layout of `cells`). NOT
        /// NULL holds where the root or the partition declares it; the
        /// root's bound CHECKs, then `leaf_failed` (a failing CHECK of the
        /// partition's own) by name.
        pub fn routedNotNull(session: *const value.Session, root: *const S.Table, leaf: *const S.Table, cells: *const E.Row, modified: ?*const [config.columns]u16) Error!void {
            for (root.columns[0..root.column_count], 0..) |*column, index| {
                if (cells[index] != .null_value) continue;
                var required = column.not_null;
                if (!required) for (leaf.columns[0..leaf.column_count]) |*own| {
                    if (types.same(own.name.slice(), column.name.slice())) required = own.not_null;
                };
                if (required) return routedViolation(session, error.NotNullViolation, root, leaf, index, null, cells, modified);
            }
        }

        pub noinline fn routedViolation(session: *const value.Session, err: Error, root: *const S.Table, leaf: *const S.Table, column: usize, constraint: ?*const S.Constraint, cells: *const E.Row, modified: ?*const [config.columns]u16) Error {
            const report = session.report orelse return err;
            if (constraint) |failed| {
                _ = report.begin(err).message("new row for relation \"{s}\" violates check constraint \"{s}\"", .{ leaf.name.slice(), failed.name.slice() });
            } else {
                _ = report.begin(err).message("null value in column \"{s}\" of relation \"{s}\" violates not-null constraint", .{ root.columns[column].name.slice(), leaf.name.slice() });
            }
            failingRow(report, session, root, cells, modified);
            report.put(.table, leaf.name.slice());
            if (constraint) |failed| report.put(.constraint, failed.name.slice()) else report.put(.column, root.columns[column].name.slice());
            report.namespace = leaf.namespace;
            return err;
        }

        // ---- client messages (B11 wave 6) ------------------------------------

        /// ExecConstraints' 23502: the column, and the failing row.
        pub noinline fn notNullViolation(session: *const value.Session, table: *const S.Table, column: usize, cells: *const E.Row, modified: ?*const [config.columns]u16) Error {
            const report = session.report orelse return error.NotNullViolation;
            const name = table.columns[column].name.slice();
            _ = report.begin(error.NotNullViolation).message("null value in column \"{s}\" of relation \"{s}\" violates not-null constraint", .{ name, table.name.slice() });
            failingRow(report, session, table, cells, modified);
            report.put(.table, table.name.slice());
            report.put(.column, name);
            report.namespace = table.namespace;
            return error.NotNullViolation;
        }

        /// ExecConstraints' 23514 for a CHECK constraint.
        pub noinline fn checkViolation(session: *const value.Session, table: *const S.Table, constraint: *const S.Constraint, cells: *const E.Row, modified: ?*const [config.columns]u16) Error {
            const report = session.report orelse return error.CheckViolation;
            _ = report.begin(error.CheckViolation).message("new row for relation \"{s}\" violates check constraint \"{s}\"", .{ table.name.slice(), constraint.name.slice() });
            failingRow(report, session, table, cells, modified);
            report.put(.table, table.name.slice());
            report.put(.constraint, constraint.name.slice());
            report.namespace = table.namespace;
            return error.CheckViolation;
        }

        /// ExecBuildSlotValueDescription: `Failing row contains (1, null).`,
        /// each value's text cut at 64 bytes (and `...` added). The
        /// Database chooses what a role may see (SessionCall.row_description):
        /// no DETAIL under row security, `(a, b) = (1, null)` for the
        /// columns it may read or the statement writes (`modified`: the
        /// row's value expressions, none for a column not written) when it
        /// lacks SELECT on the table.
        pub fn failingRow(report: *messages.Report, session: *const value.Session, table: *const S.Table, cells: *const E.Row, modified: ?*const [config.columns]u16) void {
            var written: [config.columns]u8 = @splat(0);
            if (modified) |values| for (0..table.column_count) |index| {
                written[index] = @intFromBool(values[index] != none);
            };
            var order: [2 * config.columns]u8 = undefined;
            const reply: ?value.SessionReply = if (session.engine) |hook| (hook.call(hook.ptr, .row_description, written[0..table.column_count], "", table.oid, 0, 0, &order) catch null) else null;
            if (reply) |shown| {
                if (shown.null_value) return;
                if (shown.integer != 0) {
                    const count = shown.len / 2;
                    report.put(.detail, "Failing row contains (");
                    if (shown.integer == 1) {
                        for (0..count) |at| {
                            if (at != 0) report.append(.detail, ", ");
                            const index = std.mem.readInt(u16, order[2 * at ..][0..2], .little);
                            if (index < table.column_count) report.append(.detail, table.columns[index].name.slice());
                        }
                        report.append(.detail, ") = (");
                    }
                    for (0..count) |at| {
                        if (at != 0) report.append(.detail, ", ");
                        const index = std.mem.readInt(u16, order[2 * at ..][0..2], .little);
                        if (index >= table.column_count) continue;
                        if (table.columns[index].virtual) {
                            report.append(.detail, "virtual");
                            continue;
                        }
                        appendValue(report, session, &cells[index], 64);
                    }
                    report.append(.detail, ").");
                    return;
                }
            }
            report.put(.detail, "Failing row contains (");
            for (cells[0..table.column_count], 0..) |*cell, index| {
                if (index != 0) report.append(.detail, ", ");
                // ExecBuildSlotValueDescription: a virtual generated
                // column shows as "virtual".
                if (table.columns[index].virtual) {
                    report.append(.detail, "virtual");
                    continue;
                }
                appendValue(report, session, cell, 64);
            }
            report.append(.detail, ").");
        }

        /// A value's text output appended to the report's DETAIL (`null`
        /// for NULL), cut at `limit` bytes with `...` (0: whole).
        pub fn appendValue(report: *messages.Report, session: *const value.Session, cell: *const V.Cell, limit: usize) void {
            if (cell.* == .null_value) return report.append(.detail, "null");
            if (report.scratch.len < Io.format_bytes) return;
            // A compressed column value of a stored row shows as itself.
            const shown = Io.unpacked(cell.*, session) catch cell.*;
            const text = Io.format(&shown, false, session, report.scratch) catch return;
            if (limit != 0 and text.len > limit) {
                report.append(.detail, text[0..messages.utf8Prefix(text, limit)]);
                return report.append(.detail, "...");
            }
            report.append(.detail, text);
        }

        /// The column default (DEFAULT expression, identity nextval) for an
        /// unlisted column or a DEFAULT item; NULL without one.
        fn defaultCell(ctx: *const E.Context, table: *const S.Table, derived: Derived, column: usize) Error!V.Cell {
            const id = derived.defaults[column];
            if (id == none) {
                // A domain column without a DEFAULT takes the domain's
                // (domains lane, B11 wave 6).
                var cell: V.Cell = .null_value;
                if (table.columns[column].domain != 0) _ = try value.domainDefault(ctx.session, table.columns[column].domain, &cell);
                // A base type column takes the type's default (round 4).
                if (table.columns[column].domain == 0 and types.userBaseValue(table.columns[column].data_type) and table.columns[column].typmod > 0)
                    _ = try value.domainDefault(ctx.session, @intCast(table.columns[column].typmod), &cell);
                return cell;
            }
            var sub = ctx.*;
            sub.source = table.columns[column].expression.slice();
            sub.row = null;
            return E.eval(&sub, id);
        }

        /// Whether a used column default is a constant expression_planner
        /// folds (BeginCopyFrom): constantDefaults then stores it.
        pub fn hasConstantDefault(ctx: *const E.Context, table: *const S.Table, derived: Derived, used: *const [config.columns]bool) bool {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (!used[index] or column.default_kind == .generated or column.domain != 0) continue;
                const id = derived.defaults[index];
                if (id != none and literalValue(ctx, id)) return true;
            }
            return false;
        }

        /// BeginCopyFrom runs the defaults COPY FROM may use through the
        /// planner: a constant one is coerced to its column then, so one
        /// the column cannot store fails before any row is read. CoerceToDomain
        /// is not folded (a domain column's check waits for its row).
        pub fn constantDefaults(ctx: *const E.Context, table: *const S.Table, derived: Derived, used: *const [config.columns]bool) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (!used[index] or column.default_kind == .generated or column.domain != 0) continue;
                const id = derived.defaults[index];
                if (id == none or !literalValue(ctx, id)) continue;
                var sub = ctx.*;
                sub.source = column.expression.slice();
                sub.row = null;
                _ = try storeNullable(column, try E.eval(&sub, id), ctx.session);
            }
        }

        fn isDefault(ctx: *const E.Context, id: u16) bool {
            return id == none or ctx.pool.nodes[id].kind == .default_value;
        }

        /// A literal, or a cast or sign of one: a constant the planner folds.
        fn literalValue(ctx: *const E.Context, id: u16) bool {
            var at = id;
            while (at != none) {
                const n = &ctx.pool.nodes[at];
                switch (n.kind) {
                    .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal => return true,
                    .cast, .unary => at = n.a,
                    else => return false,
                }
            }
            return false;
        }

        /// Stored generated columns, computed from the new row after every
        /// other column (PostgreSQL ExecComputeStoredGenerated).
        fn computeGenerated(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *E.Row) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                const id = derived.generated[index];
                if (id == none) continue;
                var sub = ctx.*;
                sub.source = column.expression.slice();
                sub.row = cells;
                // A NULL is left to the row's NOT NULL pass, which names
                // the column and the row (ExecConstraints).
                cells[index] = generatedCell(&sub, column, id) catch |err| blk: {
                    if (!column.virtual or !virtualDeferred(ctx.session, table, derived, column, err)) return err;
                    break :blk .null_value;
                };
            }
        }

        fn generatedCell(sub: *const E.Context, column: *const V.Column, id: u16) Error!V.Cell {
            const evaluated = try E.eval(sub, id);
            return storeNullable(column, evaluated, sub.session);
        }

        /// PostgreSQL computes a virtual generated column when it is read:
        /// a data error (class 22) there does not fail the write, unless a
        /// constraint or RETURNING reads the column. The row stores NULL
        /// and the table's reads compute the column (S.virtual_errors).
        noinline fn virtualDeferred(session: *const value.Session, table: *const S.Table, derived: Derived, column: *const V.Column, err: Error) bool {
            if (derived.reads_row or column.not_null or table.relkind != 'r') return false;
            const state = messages.softInputState(err) orelse return false;
            if (state[0] != '2' or state[1] != '2') return false;
            for (table.constraints[0..table.constraint_count]) |*constraint| {
                if (constraint.kind == .check and std.mem.indexOf(u8, constraint.expression.slice(), column.name.slice()) != null) return false;
            }
            if (session.report) |report| report.reset();
            // The table is one of the database's own (bound by the statement).
            @constCast(table).view_flags |= S.virtual_errors;
            return true;
        }

        /// `values[c]` none or a default_value node takes the column default.
        pub fn insertedRow(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, cells: *E.Row) Error!void {
            return insertedRowWithValue(ctx, table, values, derived, {}, cells);
        }

        pub const InsertValue = struct { column: usize, value: i64 };

        /// An engine-owned explicit value, checked with the other assignments.
        pub fn insertedRowWithValue(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, replacement: anytype, cells: *E.Row) Error!void {
            cells.* = @splat(.null_value);
            ctx.row = null;
            ctx.modified_columns = values;
            // Literal values first: PostgreSQL coerces them while planning
            // (eval_const_expressions), so an out-of-range one fails before
            // any column default (nextval) runs.
            var literal: [config.columns]bool = @splat(false);
            const skip: ?usize = if (comptime @TypeOf(replacement) == InsertValue) replacement.column else null;
            try literalsFirst(ctx, table, values, skip, false, cells, &literal);
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated or literal[index]) continue;
                if (comptime @TypeOf(replacement) == InsertValue) {
                    if (index == replacement.column) {
                        cells[index] = try store(column, .{ .integer = replacement.value }, ctx.session);
                        continue;
                    }
                }
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeNullable(column, evaluated, ctx.session);
            }
            try computeGenerated(ctx, table, derived, cells);
            try requireNotNull(ctx, table, cells);
            try checkConstraints(ctx, table, derived, cells);
        }

        /// The literal values of an INSERT row, coerced to their columns
        /// before anything else runs (eval_const_expressions folds them
        /// while planning); `literal[c]` marks the cells stored. `relaxed`:
        /// NOT NULL waits for the BEFORE ROW triggers.
        fn literalsFirst(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, skip: ?usize, relaxed: bool, cells: *E.Row, literal: *[config.columns]bool) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                // CoerceToDomain is not folded: a domain column's check runs in order.
                if (column.default_kind == .generated or column.domain != 0 or isDefault(ctx, values[index]) or !literalValue(ctx, values[index])) continue;
                if (skip) |column_index| if (column_index == index) continue;
                const evaluated = try E.eval(ctx, values[index]);
                cells[index] = if (relaxed) try storeRelaxed(column, evaluated, ctx.session) else try storeNullable(column, evaluated, ctx.session);
                literal[index] = true;
            }
        }

        /// store() with a NULL kept for the NOT NULL check of the whole
        /// row (ExecConstraints names the first such column and the row).
        fn storeNullable(column: *const V.Column, evaluated: V.Cell, session: *const value.Session) Error!V.Cell {
            if (evaluated == .null_value) {
                // A domain's NOT NULL holds as the value is coerced
                // (CoerceToDomain), before the row's pass (domains lane).
                if (column.domain != 0) try value.checkDomain(session, column.domain, &evaluated);
                return .null_value;
            }
            return storeValue(column, evaluated, session);
        }

        /// ExecConstraints' NOT NULL pass over a built row (23502).
        pub fn requireNotNull(ctx: *const E.Context, table: *const S.Table, cells: *const E.Row) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (cells[index] == .null_value and column.not_null) return notNullViolation(ctx.session, table, index, cells, ctx.modified_columns);
            }
        }

        /// COPY FROM: `provided[c]` holds column c's input-function value;
        /// null takes the column default. Stored like an INSERT value
        /// (typmod, NOT NULL, ranges), then generated columns are computed.
        pub fn copiedRow(ctx: *E.Context, table: *const S.Table, provided: *const [config.columns]?V.Cell, derived: Derived, cells: *E.Row) Error!void {
            cells.* = @splat(.null_value);
            ctx.row = null;
            ctx.modified_columns = null;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (provided[index]) |cell| cell else try defaultCell(ctx, table, derived, index);
                cells[index] = try storeNullable(column, evaluated, ctx.session);
            }
            try computeGenerated(ctx, table, derived, cells);
            try requireNotNull(ctx, table, cells);
            try checkConstraints(ctx, table, derived, cells);
        }

        /// copiedRow up to the BEFORE ROW triggers (B11 wave 5: COPY FROM
        /// fires them): inputs and defaults stored, NOT NULL, generated
        /// columns and CHECKs left to finishRow.
        pub fn copiedRowDeferred(ctx: *E.Context, table: *const S.Table, provided: *const [config.columns]?V.Cell, derived: Derived, cells: *E.Row) Error!void {
            cells.* = @splat(.null_value);
            ctx.row = null;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (provided[index]) |cell| cell else try defaultCell(ctx, table, derived, index);
                cells[index] = try storeRelaxed(column, evaluated, ctx.session);
            }
        }

        /// Every SET expression sees the old row, never a partly updated one.
        pub fn updatedRow(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, old: *const E.Row, cells: *E.Row) Error!void {
            cells.* = old.*;
            ctx.row = old;
            ctx.modified_columns = values;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (values[index] == none or column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeNullable(column, evaluated, ctx.session);
            }
            try computeGenerated(ctx, table, derived, cells);
            if (!derived.defer_not_null) try requireNotNull(ctx, table, cells);
            try checkConstraints(ctx, table, derived, cells);
            ctx.row = old;
        }

        // ---- rows with BEFORE triggers or rules (B11 wave 3) -------------

        /// store() without the NOT NULL check, which PostgreSQL applies
        /// after BEFORE ROW triggers (ExecConstraints).
        pub fn storeRelaxed(column: *const V.Column, evaluated: V.Cell, session: *const value.Session) Error!V.Cell {
            var relaxed = column.*;
            relaxed.not_null = false;
            return storeValue(&relaxed, evaluated, session);
        }

        /// insertedRow up to the BEFORE ROW triggers: values and defaults
        /// stored, NOT NULL, generated columns and CHECKs left to finishRow.
        pub fn insertedRowDeferred(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, cells: *E.Row) Error!void {
            cells.* = @splat(.null_value);
            ctx.row = null;
            ctx.modified_columns = values;
            // Literal values first, as insertedRowWithValue: planning
            // folds them before any default or BEFORE ROW trigger runs.
            var literal: [config.columns]bool = @splat(false);
            try literalsFirst(ctx, table, values, null, true, cells, &literal);
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated or literal[index]) continue;
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeRelaxed(column, evaluated, ctx.session);
            }
        }

        /// updatedRow up to the BEFORE ROW triggers (see insertedRowDeferred).
        pub fn updatedRowDeferred(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, old: *const E.Row, cells: *E.Row) Error!void {
            cells.* = old.*;
            ctx.row = old;
            ctx.modified_columns = values;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (values[index] == none or column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeRelaxed(column, evaluated, ctx.session);
            }
            ctx.row = old;
        }

        /// Row security (ddl-dml, wave 4): PostgreSQL computes stored
        /// generated columns, checks the WITH CHECK policies, then NOT NULL
        /// and CHECK constraints (ExecInsert / ExecUpdate). These are the
        /// halves around the policy check.
        pub fn generatedRow(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *E.Row) Error!void {
            try computeGenerated(ctx, table, derived, cells);
        }

        pub fn constrainRow(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *const E.Row) Error!void {
            if (!derived.defer_not_null) for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (cells[index] == .null_value and column.not_null) return notNullViolation(ctx.session, table, index, cells, ctx.modified_columns);
            };
            try checkConstraints(ctx, table, derived, cells);
        }

        /// After the BEFORE ROW triggers: NOT NULL, stored generated
        /// columns, then CHECK constraints (PostgreSQL's order).
        pub fn finishRow(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *E.Row) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated or derived.defer_not_null) continue;
                if (cells[index] == .null_value and column.not_null) return notNullViolation(ctx.session, table, index, cells, ctx.modified_columns);
            }
            try computeGenerated(ctx, table, derived, cells);
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind != .generated or derived.defer_not_null) continue;
                if (cells[index] == .null_value and column.not_null) return notNullViolation(ctx.session, table, index, cells, ctx.modified_columns);
            }
            try checkConstraints(ctx, table, derived, cells);
        }
    };
}
