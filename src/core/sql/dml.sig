//! Row construction for INSERT values and expression SET (Layer 0, design
//! §4.9). Expressions are evaluated against the old row (UPDATE) or no row
//! (INSERT), converted with assignment casts (inserted by the binder; MySQL/TDS
//! integer 0/1 into boolean here), coerced to the column typmod (NUMERIC(p,s)
//! rounding and 22003, TIMESTAMP(p) rounding) and checked (NOT NULL, int2/int4
//! range). Primary-key
//! uniqueness is checked per row as PostgreSQL's immediate unique index
//! does: a key is taken by any committed row this statement has not already
//! replaced, or by a version this statement created.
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
            return storeAs(column, evaluated, session, false);
        }

        /// store() for a table row: a value longer than Config.text_bytes
        /// stays out of line, and the Database moves it into its value heap
        /// right before the row version is created (value-heap lane).
        pub fn storeValue(column: *const V.Column, evaluated: V.Cell, session: *const value.Session) Error!V.Cell {
            return storeAs(column, evaluated, session, true);
        }

        fn storeAs(column: *const V.Column, evaluated: V.Cell, session: *const value.Session, out_of_line: bool) Error!V.Cell {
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
            cell = Io.applyTypmodIn(cell, types.typeOfData(column.data_type), column.typmod, Io.spillRegion(session)) catch |err| return storeFailure(session, column, err);
            // Without bound value memory a long value is TextCapacity here, as before.
            (if (out_of_line and session.max_value_bytes != 0) V.validateValue(column, &cell) else V.validate(column, &cell)) catch |err| return storeFailure(session, column, err);
            // A domain column's value passes the domain's constraints
            // (CoerceToDomain; domains lane, B11 wave 6).
            if (column.domain != 0) try value.checkDomain(session, column.domain, &cell);
            return cell;
        }

        /// varchar(n) / bpchar(n) / numeric(p,s) / int2 / int4 coercion of
        /// a stored value: PostgreSQL's 22001 and 22003 messages.
        noinline fn storeFailure(session: *const value.Session, column: *const V.Column, err: Error) Error {
            const report = session.report orelse return err;
            switch (err) {
                error.StringDataRightTruncation => switch (column.data_type) {
                    .varchar => _ = report.begin(err).message("value too long for type character varying({d})", .{column.typmod - 4}),
                    .bpchar => _ = report.begin(err).message("value too long for type character({d})", .{column.typmod - 4}),
                    else => {},
                },
                error.NumericValueOutOfRange, error.IntegerOverflow => switch (column.data_type) {
                    .numeric => if (column.typmod >= 4) {
                        const precision: i32 = ((column.typmod - 4) >> 16) & 0xffff;
                        const scale: i32 = (column.typmod - 4) & 0xffff;
                        const digits = precision - scale;
                        _ = report.begin(err).message("numeric field overflow", .{});
                        if (digits > 0) {
                            report.print(.detail, "A field with precision {d}, scale {d} must round to an absolute value less than 10^{d}.", .{ precision, scale, digits });
                        } else report.print(.detail, "A field with precision {d}, scale {d} must round to an absolute value less than 1.", .{ precision, scale });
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
        };

        /// The bound CHECK constraints over an existing row (ALTER TABLE).
        pub fn checkRow(ctx: *const E.Context, table: *const S.Table, checks: *const [config.table_constraints]u16, cells: *const E.Row) Error!void {
            const empty: [config.columns]u16 = @splat(none);
            return checkConstraints(ctx, table, .{ .defaults = &empty, .generated = &empty, .checks = checks }, cells);
        }

        /// PostgreSQL ExecConstraints after NOT NULL: a CHECK that yields
        /// FALSE rejects the row (23514); NULL satisfies it.
        fn checkConstraints(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *const E.Row) Error!void {
            const checks = derived.checks orelse return;
            for (table.constraints[0..table.constraint_count], 0..) |*constraint, index| {
                if (constraint.kind != .check) continue;
                const id = checks[index];
                if (id == none) continue;
                var sub = ctx.*;
                sub.source = constraint.expression.slice();
                sub.row = cells;
                const verdict = try E.eval(&sub, id);
                if (verdict == .boolean and !verdict.boolean) return checkViolation(ctx.session, table, constraint, cells);
            }
        }

        // ---- client messages (B11 wave 6) ------------------------------------

        /// ExecConstraints' 23502: the column, and the failing row.
        pub noinline fn notNullViolation(session: *const value.Session, table: *const S.Table, column: usize, cells: *const E.Row) Error {
            const report = session.report orelse return error.NotNullViolation;
            const name = table.columns[column].name.slice();
            _ = report.begin(error.NotNullViolation).message("null value in column \"{s}\" of relation \"{s}\" violates not-null constraint", .{ name, table.name.slice() });
            failingRow(report, session, table, cells);
            report.put(.table, table.name.slice());
            report.put(.column, name);
            report.namespace = table.namespace;
            return error.NotNullViolation;
        }

        /// ExecConstraints' 23514 for a CHECK constraint.
        pub noinline fn checkViolation(session: *const value.Session, table: *const S.Table, constraint: *const S.Constraint, cells: *const E.Row) Error {
            const report = session.report orelse return error.CheckViolation;
            _ = report.begin(error.CheckViolation).message("new row for relation \"{s}\" violates check constraint \"{s}\"", .{ table.name.slice(), constraint.name.slice() });
            failingRow(report, session, table, cells);
            report.put(.table, table.name.slice());
            report.put(.constraint, constraint.name.slice());
            report.namespace = table.namespace;
            return error.CheckViolation;
        }

        /// ExecBuildSlotValueDescription: `Failing row contains (1, null).`,
        /// each value's text cut at 64 bytes (and `...` added).
        pub fn failingRow(report: *messages.Report, session: *const value.Session, table: *const S.Table, cells: *const E.Row) void {
            report.put(.detail, "Failing row contains (");
            for (cells[0..table.column_count], 0..) |*cell, index| {
                if (index != 0) report.append(.detail, ", ");
                appendValue(report, session, cell, 64);
            }
            report.append(.detail, ").");
        }

        /// A value's text output appended to the report's DETAIL (`null`
        /// for NULL), cut at `limit` bytes with `...` (0: whole).
        pub fn appendValue(report: *messages.Report, session: *const value.Session, cell: *const V.Cell, limit: usize) void {
            if (cell.* == .null_value) return report.append(.detail, "null");
            if (report.scratch.len < Io.format_bytes) return;
            const text = Io.format(cell, false, session, report.scratch) catch return;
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
                return cell;
            }
            var sub = ctx.*;
            sub.source = table.columns[column].expression.slice();
            sub.row = null;
            return E.eval(&sub, id);
        }

        fn isDefault(ctx: *const E.Context, id: u16) bool {
            return id == none or ctx.pool.nodes[id].kind == .default_value;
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
                const evaluated = try E.eval(&sub, id);
                cells[index] = try store(column, evaluated, ctx.session);
            }
        }

        /// `values[c]` none or a default_value node takes the column default.
        pub fn insertedRow(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived) Error!E.Row {
            return insertedRowWithValue(ctx, table, values, derived, {});
        }

        pub const InsertValue = struct { column: usize, value: i64 };

        /// An engine-owned explicit value, checked with the other assignments.
        pub fn insertedRowWithValue(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, replacement: anytype) Error!E.Row {
            var cells: E.Row = @splat(.null_value);
            ctx.row = null;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                if (comptime @TypeOf(replacement) == InsertValue) {
                    if (index == replacement.column) {
                        cells[index] = try store(column, .{ .integer = replacement.value }, ctx.session);
                        continue;
                    }
                }
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeNullable(column, evaluated, ctx.session);
            }
            try computeGenerated(ctx, table, derived, &cells);
            try requireNotNull(ctx.session, table, &cells);
            try checkConstraints(ctx, table, derived, &cells);
            return cells;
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
        fn requireNotNull(session: *const value.Session, table: *const S.Table, cells: *const E.Row) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (cells[index] == .null_value and column.not_null) return notNullViolation(session, table, index, cells);
            }
        }

        /// COPY FROM: `provided[c]` holds column c's input-function value;
        /// null takes the column default. Stored like an INSERT value
        /// (typmod, NOT NULL, ranges), then generated columns are computed.
        pub fn copiedRow(ctx: *E.Context, table: *const S.Table, provided: *const [config.columns]?V.Cell, derived: Derived) Error!E.Row {
            var cells: E.Row = @splat(.null_value);
            ctx.row = null;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (provided[index]) |cell| cell else try defaultCell(ctx, table, derived, index);
                cells[index] = try storeNullable(column, evaluated, ctx.session);
            }
            try computeGenerated(ctx, table, derived, &cells);
            try requireNotNull(ctx.session, table, &cells);
            try checkConstraints(ctx, table, derived, &cells);
            return cells;
        }

        /// copiedRow up to the BEFORE ROW triggers (B11 wave 5: COPY FROM
        /// fires them): inputs and defaults stored, NOT NULL, generated
        /// columns and CHECKs left to finishRow.
        pub fn copiedRowDeferred(ctx: *E.Context, table: *const S.Table, provided: *const [config.columns]?V.Cell, derived: Derived) Error!E.Row {
            var cells: E.Row = @splat(.null_value);
            ctx.row = null;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (provided[index]) |cell| cell else try defaultCell(ctx, table, derived, index);
                cells[index] = try storeRelaxed(column, evaluated, ctx.session);
            }
            return cells;
        }

        /// Every SET expression sees the old row, never a partly updated one.
        pub fn updatedRow(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, old: *const E.Row) Error!E.Row {
            var cells = old.*;
            ctx.row = old;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (values[index] == none or column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeNullable(column, evaluated, ctx.session);
            }
            try computeGenerated(ctx, table, derived, &cells);
            try requireNotNull(ctx.session, table, &cells);
            try checkConstraints(ctx, table, derived, &cells);
            ctx.row = old;
            return cells;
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
        pub fn insertedRowDeferred(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived) Error!E.Row {
            var cells: E.Row = @splat(.null_value);
            ctx.row = null;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeRelaxed(column, evaluated, ctx.session);
            }
            return cells;
        }

        /// updatedRow up to the BEFORE ROW triggers (see insertedRowDeferred).
        pub fn updatedRowDeferred(ctx: *E.Context, table: *const S.Table, values: *const [config.columns]u16, derived: Derived, old: *const E.Row) Error!E.Row {
            var cells = old.*;
            ctx.row = old;
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (values[index] == none or column.default_kind == .generated) continue;
                const evaluated: V.Cell = if (isDefault(ctx, values[index])) try defaultCell(ctx, table, derived, index) else try E.eval(ctx, values[index]);
                cells[index] = try storeRelaxed(column, evaluated, ctx.session);
            }
            ctx.row = old;
            return cells;
        }

        /// Row security (ddl-dml, wave 4): PostgreSQL computes stored
        /// generated columns, checks the WITH CHECK policies, then NOT NULL
        /// and CHECK constraints (ExecInsert / ExecUpdate). These are the
        /// halves around the policy check.
        pub fn generatedRow(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *E.Row) Error!void {
            try computeGenerated(ctx, table, derived, cells);
        }

        pub fn constrainRow(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *const E.Row) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (cells[index] == .null_value and column.not_null) return notNullViolation(ctx.session, table, index, cells);
            }
            try checkConstraints(ctx, table, derived, cells);
        }

        /// After the BEFORE ROW triggers: NOT NULL, stored generated
        /// columns, then CHECK constraints (PostgreSQL's order).
        pub fn finishRow(ctx: *const E.Context, table: *const S.Table, derived: Derived, cells: *E.Row) Error!void {
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (column.default_kind == .generated) continue;
                if (cells[index] == .null_value and column.not_null) return notNullViolation(ctx.session, table, index, cells);
            }
            try computeGenerated(ctx, table, derived, cells);
            try checkConstraints(ctx, table, derived, cells);
        }
    };
}
