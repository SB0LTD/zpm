//! Name resolution and typing (Layer 0, design §4.1). Binds a parsed
//! statement against the catalog visible to the statement snapshot without executing it, so
//! describe() never mutates data.
//!
//! Every expression is typed with PostgreSQL's implicit-cast rules for the
//! supported types (int4, int8, boolean, text): untyped string/NULL literals
//! take their type from context (and are parsed now, so `'x'::integer` and
//! `id = 'x'` raise 22P02 even over empty tables); int4/int8 mix to int8;
//! there is no integer-to-boolean coercion in expressions (`WHERE id` is
//! 42804 in every dialect); an operator with no matching signature is
//! UndefinedFunction (42883). Output columns are named like PostgreSQL
//! (column name, function name, cast type name or `?column?`).
//!
//! Bound statements keep node indices into the statement-scoped pool and
//! text-literal spans into the source; both stay valid until the statement
//! finishes executing. Names and catalog references are copied.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("lexer.sig");
const ast = @import("ast.sig");
const storage = @import("storage.sig");
const stack_guard = @import("stack_guard.sig");
const expr = @import("expr.sig");
const catalog = @import("catalog.sig");
const value = @import("value.sig");
const sequence = @import("sequence.sig");
const parser = @import("parser.sig");
const array_module = @import("array.sig");
const multirange_module = @import("multirange.sig");
const routine_catalog = @import("routine_catalog.sig");
const collation = @import("collation.sig");
const catalog_objects = @import("catalog_objects.sig");
const flat_record = @import("flat_record.sig");
const record_module = @import("record.sig");
const row_types = @import("row_types.sig");
const messages = @import("messages.sig");
const routine_types = @import("routine_types.sig");
const FB = @import("functions_builtin.sig");
const Error = types.Error;
const none = ast.none;

pub fn Binder(comptime config: types.Config) type {
    const V = types.Values(config);
    const Ast = ast.Ast(config);
    const S = storage.Storage(config);
    const K = catalog.Catalog(config);
    const E = expr.Eval(config);
    const Io = value.Io(config);
    const P = parser.Parser(config);
    const RC = routine_catalog.Catalog(config);
    return struct {
        /// INTEGER outside the PostgreSQL dialect and in legacy replay.
        pub const integer_type: types.DataType = if (config.integer_bits == 32) .integer32 else .integer;

        /// A column-owned sequence created with its table definition.
        pub const OwnedSequence = struct { column: u8, name: V.Name, spec: sequence.Spec };

        pub const Create = struct {
            name: V.Name,
            columns: [config.columns]V.Column,
            count: usize,
            /// CHECK / UNIQUE / named or composite PRIMARY KEY, named.
            constraints: [config.table_constraints]S.Constraint = undefined,
            constraint_count: usize = 0,
            namespace: u32 = catalog.public_namespace,
            plain_definition: bool = false,
            sequences: [config.columns]OwnedSequence = undefined,
            sequence_count: usize = 0,
            /// Relation kind, indexes (LIKE INCLUDING INDEXES), view query,
            /// inheritance and partitioning.
            extras: S.Extras = .{},
            /// CREATE TABLE AS / CREATE MATERIALIZED VIEW: root plan of the
            /// rows inserted (none: no rows).
            plan: u16 = none,
            command: types.CommandTag = .create_table,
            /// PARTITION OF: bound values checked against sibling partitions.
            parent_slot: ?usize = null,
            /// The name was schema-qualified (a view reading a temporary
            /// relation becomes temporary only when it was not, F531).
            qualified: bool = false,
        };

        /// DROP TABLE / VIEW / MATERIALIZED VIEW [CASCADE].
        pub const DropRelation = struct { slot: usize, cascade: bool, command: types.CommandTag };

        /// REFRESH MATERIALIZED VIEW: the view slot and its bound query.
        pub const Refresh = struct { slot: usize, plan: u16, with_data: bool };

        /// SET CONSTRAINTS: ALL, or constraint names (by table OID and
        /// constraint name), and the mode.
        pub const ConstraintRef = struct { oid: u32, name: V.Name };
        pub const SetConstraints = struct { all: bool, deferred: bool, names: [8]ConstraintRef = undefined, count: usize = 0 };

        /// ALTER SEQUENCE target slot and options (resolved against the
        /// sequence's current state when it runs).
        pub const AlterSequence = struct { slot: usize, options: sequence.Options, ownership: ?sequence.Ownership = null };

        pub const CreateSequence = struct { name: V.Name, namespace: u32, spec: sequence.Spec };

        /// RETURNING output columns, evaluated over one table row (relation 0).
        pub const Returning = struct {
            targets: [config.columns]u16 = undefined,
            names: [config.columns]V.Name = undefined,
            types: [config.columns]types.DataType = undefined,
            typmods: [config.columns]i32 = undefined,
            count: usize = 0,
            output: bool = false,
            deleted_columns: std.StaticBitSet(config.columns) = .empty,
            non_null_columns: std.StaticBitSet(types.projectionColumns(config)) = .empty,
        };

        /// VALUES: `rows` is the first values_row node; item p of every row
        /// is assigned to column mapping[p] (a default_value item, or an
        /// unlisted column, takes the column default). INSERT ... SELECT:
        /// `plan` is the root plan and `values[c]` reads its output row as
        /// relation 1. DEFAULT VALUES: neither (one row of defaults).
        pub const Insert = struct {
            table: usize,
            rows: u16 = none,
            row_count: usize = 0,
            mapping: [config.columns]u8 = undefined,
            count: usize = 0,
            plan: u16 = none,
            values: [config.columns]u16 = @splat(none),
            /// Column defaults (DEFAULT expression or identity nextval) and
            /// stored generation expressions; both evaluate with the
            /// column's expression text as source.
            defaults: [config.columns]u16 = @splat(none),
            generated: [config.columns]u16 = @splat(none),
            conflict: Conflict = .{},
            replace: bool = false,
            returning: Returning = .{},
            /// Bound CHECK expressions by constraint index (source: its text).
            checks: [config.table_constraints]u16 = @splat(none),
        };

        pub const Key = struct { expr: u16, descending: bool, nulls_first: ?bool };

        pub const Select = struct {
            table: ?usize,
            targets: [config.columns]u16,
            names: [config.columns]V.Name,
            types: [config.columns]types.DataType,
            typmods: [config.columns]i32 = @splat(-1),
            non_null_columns: std.StaticBitSet(types.projectionColumns(config)) = .empty,
            has_nominal_types: bool = false,
            nominal_types: [config.columns]types.NominalColumnType = undefined,
            count: usize,
            where: u16,
            /// Constant expression equal to the primary key (index probe), or none.
            key: u16,
            order: [config.columns]Key,
            order_count: usize,
            limit: u64,
            lock: ast.Locking = .{},
            /// Ordered index access path (B11 wave 5), or none.
            index: IndexPath = .{},
        };

        /// `values[c]` is the expression assigned to column c (a
        /// default_value node for SET c = DEFAULT), or none.
        /// UPDATE ... FROM: `from` is the root plan of `SELECT * FROM items`;
        /// FROM item i (relation i + 1 of WHERE/SET) starts at output
        /// column offsets[i + 1] of each joined row.
        pub const Update = struct { table: usize, values: [config.columns]u16, where: u16, key: u16, returning: Returning = .{}, defaults: [config.columns]u16 = @splat(none), generated: [config.columns]u16 = @splat(none), checks: [config.table_constraints]u16 = @splat(none), from: u16 = none, offsets: [config.relations]u16 = @splat(0),
            /// WHERE CURRENT OF cursor (B11 wave 5), resolved when it runs.
            current_of: ?ast.Ident = null,
            /// Index walk over the target's rows (wave 6 planner): its
            /// candidates are visited in heap order, as a scan visits them.
            index: IndexPath = .{} };

        /// DELETE ... USING: like Update.from.
        pub const Delete = struct { table: usize, where: u16, key: u16, returning: Returning = .{}, using: u16 = none, offsets: [config.relations]u16 = @splat(0),
            /// WHERE CURRENT OF cursor (B11 wave 5), resolved when it runs.
            current_of: ?ast.Ident = null,
            /// Index walk over the target's rows (wave 6 planner).
            index: IndexPath = .{} };

        /// Binds an UPDATE FROM / DELETE USING list as `SELECT * FROM items`
        /// and adds every item to the statement scope after the target
        /// (relation 0), so WHERE and SET resolve qualified and unqualified
        /// names over target and sources (42702 when ambiguous).
        fn bindSources(context: *const Context, block: u16, scope: *Scope, root: *u16, offsets: *[config.relations]u16) Error!void {
            const plans = context.plans orelse return error.UnsupportedStatement;
            const q = &context.pool.queries[block];
            if (q.item_count + 1 > config.relations) return error.StatementTooComplex;
            var sources = context.*;
            sources.star_exempt = block;
            const plan_id = try bindPlan(&sources, block, null, null, false);
            const p = &plans.items[plan_id];
            var expected: usize = 0;
            for (q.items[0..q.item_count], 0..) |*item, position| {
                const source = p.sources[position];
                var rel: Relation = .{ .table = source.table, .plan = source.plan, .cte = source.cte, .view = source.view };
                if (source.table) |table| rel.name = context.tables[table].name;
                if (source.view) |view| rel.name = literalName(@tagName(view));
                if (source.cte != no_cte) rel.name = plans.ctes[source.cte].name;
                if (item.alias) |alias| rel.name = toName(context, alias);
                scope.rels[position + 1] = rel;
                // The star output lists each item's columns in order; a
                // USING merge would break the layout (0A000).
                offsets[position + 1] = @intCast(expected);
                const width = relationWidth(context, &rel);
                for (0..width) |column| {
                    if (expected + column >= p.count) return error.UnsupportedStatement;
                    const n = context.node(p.targets[expected + column]);
                    if (n.kind != .column or n.level != 0 or n.relation != position or n.column != column) return error.UnsupportedStatement;
                }
                expected += width;
            }
            if (expected != p.count) return error.UnsupportedStatement;
            scope.rel_count = q.item_count + 1;
            root.* = plan_id;
        }

        /// ON CONFLICT on the primary key (the only unique index). DO UPDATE
        /// evaluates `update` with the existing row as relation 0 and the
        /// proposed row (EXCLUDED) as relation 1.
        pub const Conflict = struct {
            action: ast.ConflictAction = .none,
            update: Update = .{ .table = 0, .values = @splat(none), .where = none, .key = none },
            /// No conflict target: DO NOTHING arbitrates every unique index.
            inferred: bool = false,
            /// The arbiter: the single-column primary key, a UNIQUE or
            /// composite PRIMARY KEY constraint (constraint index), a UNIQUE
            /// secondary index (index number), or every unique index.
            arbiter: Arbiter = .primary,
        };

        pub const Arbiter = union(enum) { primary, constraint: usize, index: usize, any };

        /// The unique index whose key columns are exactly `used` (42P10 when
        /// none); deferrable constraints are not arbiters (42809).
        fn inferArbiter(entry: *const S.Table, used: *const [config.columns]bool) Error!Arbiter {
            if (entry.primary_column) |primary| {
                var exact = true;
                for (used, 0..) |flag, column| exact = exact and flag == (column == primary);
                if (exact) return .primary;
            }
            for (entry.constraints[0..entry.constraint_count], 0..) |*constraint, index| {
                if (!S.scannedUnique(entry, constraint)) continue;
                if (!sameColumnSet(constraint.keyColumns(), used)) continue;
                if (constraint.deferrable) return error.WrongObjectType;
                return .{ .constraint = index };
            }
            for (entry.indexes[0..entry.index_count], 0..) |*index, which| {
                if (!index.unique or !sameColumnSet(index.keyColumns(), used)) continue;
                return .{ .index = which };
            }
            return error.InvalidColumnReference;
        }

        /// A unique index whose plain columns are exactly `used` and whose
        /// expression elements are exactly `expressions` (PostgreSQL's
        /// infer_arbiter_indexes over index expressions; 42P10 otherwise).
        fn inferExpressionArbiter(context: *const Context, table: usize, entry: *const S.Table, used: *const [config.columns]bool, expressions: []const u16) Error!Arbiter {
            for (entry.indexes[0..entry.index_count], 0..) |*index, which| {
                if (!index.unique or !index.ordersExpressions()) continue;
                var elements: [config.columns]KeyElement = undefined;
                keyElements(context, table, index, &elements);
                var plain: usize = 0;
                var exact = true;
                var matched: [config.columns]bool = @splat(false);
                for (elements[0..index.key_count]) |element| {
                    if (element.column != S.expression_key) {
                        plain += 1;
                        exact = exact and used[element.column];
                        continue;
                    }
                    if (element.expr == none) {
                        exact = false;
                        continue;
                    }
                    var found = false;
                    for (expressions, 0..) |id, position| if (!matched[position] and sameIndexExpr(context, id, element.expr, 0)) {
                        matched[position] = true;
                        found = true;
                        break;
                    };
                    exact = exact and found;
                }
                var used_count: usize = 0;
                for (used) |flag| used_count += @intFromBool(flag);
                if (!exact or plain != used_count or plain + expressions.len != index.key_count) continue;
                return .{ .index = which };
            }
            return error.InvalidColumnReference;
        }

        fn sameColumnSet(columns: []const u8, used: *const [config.columns]bool) bool {
            var count: usize = 0;
            for (used) |flag| {
                if (flag) count += 1;
            }
            if (count != columns.len) return false;
            for (columns) |column| if (column == S.expression_key or !used[column]) return false;
            return true;
        }

        pub const Bound = union(enum) {
            noop: types.CommandTag,
            create_table: Create,
            drop_table: usize,
            create_sequence: CreateSequence,
            /// Sequence slot.
            drop_sequence: usize,
            insert: Insert,
            select: Select,
            /// Root plan of a general query (Context.plans).
            query: u16,
            update: Update,
            delete: Delete,
            control: ast.Control,
            truncate: Truncate,
            alter_table: AlterTable,
            legacy_attribute_options: struct { table: usize, validation: ?Error },
            alter_sequence: AlterSequence,
            create_schema: CreateSchema,
            drop_schema: DropSchema,
            drop_relation: DropRelation,
            refresh_view: Refresh,
            set_constraints: SetConstraints,
            merge: Merge,
        };

        /// MERGE: target table (relation 0) and source rows (`source` root
        /// plan of `SELECT * FROM source`, relation 1 at offsets[1]); each
        /// WHEN clause's condition, SET values / INSERT values and checks.
        pub const MergeWhen = struct {
            matched: bool,
            by_source: bool,
            condition: u16 = none,
            action: Ast.MergeAction,
            values: [config.columns]u16 = @splat(none),
            defaults: [config.columns]u16 = @splat(none),
            generated: [config.columns]u16 = @splat(none),
        };
        pub const Merge = struct {
            table: usize,
            source: u16,
            offsets: [config.relations]u16 = @splat(0),
            on: u16,
            whens: [Ast.merge_clauses]MergeWhen = undefined,
            when_count: usize = 0,
            checks: [config.table_constraints]u16 = @splat(none),
        };

        /// DROP SCHEMA target: its slot and OID.
        pub const DropSchema = struct { slot: usize, oid: u32, cascade: bool };

        /// ALTER TABLE: the complete new definition of table `table`. New
        /// column i reads old column sources[i], or is added (0xff) and
        /// filled with the once-evaluated DEFAULT `fills[i]` (text: its
        /// expression) or NULL. Existing rows are re-checked for the flagged
        /// NOT NULL columns and constraints.
        pub const AlterTable = struct {
            sets_defaults: bool = false,
            table: usize,
            name: V.Name,
            columns: [config.columns]V.Column,
            count: usize,
            constraints: [config.table_constraints]S.Constraint,
            constraint_count: usize,
            sources: [config.columns]u8,
            fills: [config.columns]u16 = @splat(none),
            identity: ?OwnedSequence = null,
            check_not_null: [config.columns]bool = @splat(false),
            check_constraint: [config.table_constraints]bool = @splat(false),
            /// Kind, secondary indexes, view and partition definition after
            /// the statement (CREATE / DROP INDEX change only the indexes;
            /// a new index has OID 0 until the statement assigns one).
            extras: S.Extras = .{},
            command: types.CommandTag = .alter_table,
            /// CREATE UNIQUE INDEX: existing rows are checked for this index.
            check_index: ?usize = null,
            /// ATTACH / DETACH PARTITION (ddl-dml, wave 4): the partitioned
            /// table, locked as PostgreSQL does (SHARE UPDATE EXCLUSIVE for
            /// ATTACH, ACCESS EXCLUSIVE for DETACH); ATTACH checks every row
            /// against the new bound and a DEFAULT partition's rows against
            /// the bound it gives up.
            partition_parent: ?usize = null,
            attach: bool = false,
            partition_default: ?usize = null,
            /// DROP IDENTITY drops the column's sequence; RESTART restarts
            /// it (ddl-dml, wave 4).
            drop_identity: ?u8 = null,
            restart_identity: ?u8 = null,
            restart_value: ?i64 = null,
            /// ALTER COLUMN TYPE (ddl-alter, wave 5): per new column, the
            /// bound expression over the old row that rewrites it (none:
            /// kept). `rewrite_source` is the text they were bound against.
            rewrites: [config.columns]u16 = @splat(none),
            rewrite_spans: [config.columns]ast.Span = @splat(.{}),
            rewrite_source: []const u8 = "",
            /// DROP COLUMN ... CASCADE: dependent views are dropped (ddl-alter).
            drop_cascade: bool = false,
            /// ALTER VIEW ... SET SCHEMA (B11 wave 6): the view's new namespace.
            namespace: ?u32 = null,
            /// Views reading the table are checked column by column by the
            /// engine (dropped or retyped columns they use).
            view_check: bool = false,
            /// ALTER COLUMN TYPE on an inheritance parent or a partitioned
            /// table (wave 6 planner): the engine binds the statement again
            /// for every descendant and alters it the same way.
            family_type: bool = false,
        };

        /// CREATE SCHEMA name [AUTHORIZATION role] (ddl-dml, wave 4).
        /// `elements`: CREATE TABLE / VIEW / INDEX / SEQUENCE / TRIGGER and
        /// GRANT text run in the new schema (ddl-alter, wave 5).
        pub const CreateSchema = struct { name: V.Name, owner: ?V.Name = null, owner_special: u8 = 0, elements: []const u8 = "" };

        /// TRUNCATE targets: distinct table slots in statement order.
        pub const Truncate = struct { tables: [config.tables]u8 = undefined, count: usize = 0, restart_identity: bool = false };

        pub const NamespaceUsage = struct {
            ptr: *const anyopaque,
            check: *const fn (*const anyopaque, u32, u32, storage.Snapshot) Error!void,
        };

        pub const NamespaceCreate = struct {
            ptr: *const anyopaque,
            check: *const fn (*const anyopaque, u32, u32, storage.Snapshot, bool) Error!void,
        };

        /// Columns of base table slot `table` a bound query references
        /// (view dependencies of DROP COLUMN / ALTER COLUMN TYPE, ddl-alter).
        pub const ColumnUsage = struct { table: usize, used: [config.columns]bool = @splat(false) };

        /// A relation CREATE VIEW names unqualified at source offset `at`
        /// that resolves in schema `schema` (not public): stored qualified.
        pub const ViewQualifier = struct { at: usize, schema: []const u8 };

        pub const Context = struct {
            /// Records column references of one base table (ddl-alter).
            column_usage: ?*ColumnUsage = null,
            view_qualifiers: []const ViewQualifier = &.{},
            source: []const u8,
            tables: *const [config.tables]S.Table,
            catalog: *const K,
            /// Present only when binding an independent top-level SQL read.
            user_type_catalog: ?*const catalog_objects.Objects(config) = null,
            /// Composite types every expression resolves (B11 wave 5,
            /// composite lane); falls back to user_type_catalog.
            composite_types: ?*const catalog_objects.Objects(config) = null,
            /// Statement snapshot: every name lookup reads the catalog under it.
            snapshot: storage.Snapshot,
            pool: *Ast.Pool,
            /// legacy_alpha replay: alpha INTEGER width and boolean integers.
            legacy: bool,
            dialect: types.Dialect,
            /// Time zone and resolver for datetime literals parsed at bind time.
            session: *const value.Session = &value.default_session,
            namespace_usage: ?NamespaceUsage = null,
            namespace_create: ?NamespaceCreate = null,
            /// Start of stored source appended by view and policy expansion.
            /// Existing stored references use their original public path.
            stored_source_start: usize = 0,
            /// Plan storage for general queries; null rejects subqueries.
            plans: ?*Plans = null,
            planning_plan:?*const Plan=null,
            constant_dependencies:?*[config.ctes]bool=null,
            describe_only:bool=false,
            // A definition without data may refer to an unpopulated relation.
            require_populated: bool = true,
            /// Binding a data-modifying WITH entry (B11): plans of the
            /// enclosing statement stay in place.
            nested_dml: bool = false,
            /// An INSERT / UPDATE / DELETE target may be a view (B11 wave 4:
            /// its INSTEAD OF triggers run the statement over its columns).
            view_target: bool = false,
            /// Declared parameter types of an EXECUTEd SQL prepared
            /// statement ($n nodes; their values are in the session).
            params: ?*const Parameters = null,
            // Routines (B11 wave 3).
            /// User functions resolvable by name; null: none.
            routines: ?*const RC.Set = null,
            /// Namespaces unqualified user routines resolve in, in
            /// search_path order (B11 wave 4); without `routine_path_known`
            /// public when it is on the path.
            routine_path: []const u32 = &.{},
            routine_path_known: bool = false,
            /// How many `routine_path` namespaces precede an explicitly
            /// listed pg_catalog (0: pg_catalog is searched first; S071,
            /// B11 wave 5).
            catalog_rank: usize = 0,
            // Temporary relations (B11 wave 5, F531).
            /// The session's temporary schema (0: none yet), whether an
            /// unqualified CREATE goes there (pg_temp leads search_path)
            /// and the relation search path: the routine path with the
            /// temporary schema (null: the routine path). Routines and
            /// types never search the temporary schema.
            temp_namespace: u32 = 0,
            temp_creation: bool = false,
            relation_path: ?[]const u32 = null,
            /// pg_temp / pg_temp_N qualifiers (null: none resolve).
            temp_schema: ?TempSchema = null,
            /// Expansion text [start, end) of temporary views: unqualified
            /// names there resolve in temp_namespace before public.
            temp_view_text: []const [2]usize = &.{},
            /// The FROM item's call node bindTableFunction binds: it may be
            /// a set-returning routine or return a record (B11 wave 4).
            table_function: u16 = none,
            /// Parsed copies of SQL routine bodies for inlining, one per
            /// call node and candidate routine (Database.expandRelations).
            inline_calls: []const InlineCall = &.{},
            /// Variables of the running routine (parameters, PL/pgSQL
            /// variables, NEW/OLD): names that no column binds read them.
            variables: ?*const RoutineVariables = null,
            /// UPDATE / DELETE through an inheritance parent or partitioned
            /// table (ddl-dml, wave 4): the member table this binding
            /// targets instead of the named one, which keeps naming it.
            family_target: ?usize = null,
            /// Column privileges (privileges lane, B11 wave 5): the columns
            /// the statement reads from tables the role reads only through
            /// column grants. Stored view bodies and column expressions
            /// (defaults, CHECK, generated) never record.
            column_reads: ?*ColumnReads = null,
            /// The FROM list block of an UPDATE ... FROM / DELETE ... USING
            /// (privileges lane, wave 6): its `*` output carries the items'
            /// columns and reads none of them; the statement's references
            /// record their own reads.
            star_exempt: u16 = none,
            /// Client messages (B11 wave 6): where a failing lookup
            /// describes its error; null drops descriptions.
            report: ?*messages.Report = null,
            /// NOTICEs the statement sends when it runs (IF [NOT] EXISTS
            /// skips); null drops them.
            notices: ?*PendingNotices = null,
            /// A domain CHECK expression (domains lane, B11 wave 6): VALUE
            /// is the value being checked, frame cell 0 of its evaluation.
            domain_value: ?DomainValue = null,

            fn node(self: *const Context, id: u16) *ast.Node {
                return &self.pool.nodes[id];
            }

            fn booleanIntegers(self: *const Context) bool {
                return self.legacy or self.dialect != .postgres;
            }
        };

        /// The type of VALUE in a domain CHECK expression.
        pub const DomainValue = struct { ty: ast.Type, typmod: i32 = -1, nominal: u32 = 0 };

        /// Columns read per table slot; `checked` marks the FROM items the
        /// role reads only through column grants (the Database checks those
        /// and the DML target after binding).
        pub const ColumnReads = struct {
            checked: std.StaticBitSet(config.tables) = .empty,
            columns: [config.tables]std.StaticBitSet(config.columns) = @splat(.empty),

            pub fn note(self: *ColumnReads, table: usize, column: usize) void {
                if (table < config.tables and column < config.columns) self.columns[table].set(column);
            }

            pub fn noteAll(self: *ColumnReads, table: usize, count: usize) void {
                for (0..count) |column| self.note(table, column);
            }
        };

        fn noteRead(context: *const Context, table: ?usize, column: usize) void {
            const reads = context.column_reads orelse return;
            reads.note(table orelse return, column);
        }

        /// Resolves a pg_temp / pg_temp_N schema name (B11 wave 5): the
        /// session's temporary schema, null for other names, 0A000 for
        /// another session's, 3F000 for pg_temp before the session has one.
        pub const TempSchema = struct {
            ptr: *const anyopaque,
            resolve: *const fn (*const anyopaque, []const u8) Error!?u32,
        };

        /// $1..$n of a SQL prepared statement (tx-session lane).
        pub const Parameters = struct {
            count: usize = 0,
            types: [config.statement_parameters]ast.Type = undefined,
            /// Extended-protocol Parse (U-02, wave 7 wire lane): the types
            /// of $1..$n, `unknown` until the statement's context gives one
            /// (parse_variable_parameters). When set it replaces `types`
            /// and `count`.
            inferred: ?[]ast.Type = null,
        };

        /// An untyped `$n` took a type from its context: its first one is
        /// the parameter's (a later reference reads it from the list).
        fn noteParameterType(context: *const Context, n: *const ast.Node) void {
            const params = context.params orelse return;
            const list = params.inferred orelse return;
            if (n.integer < 1 or n.integer > list.len) return;
            const slot = &list[@intCast(n.integer - 1)];
            if (slot.* == .unknown) slot.* = n.ty;
        }

        /// Binds the EXECUTE arguments (a `next` list from `head`) with no
        /// FROM scope and coerces each to its parameter type in assignment
        /// context, as PostgreSQL's EvaluateParams. Returns the bound ids.
        pub fn bindArguments(context: *const Context, head: u16, params: *const Parameters, out: *[config.statement_parameters]u16) Error!void {
            const empty: Scope = .{};
            var item = head;
            var index: usize = 0;
            while (item != none) : (index += 1) {
                if (index == params.count) return error.Syntax;
                const next = context.node(item).next;
                try typeExpr(context, &empty, item);
                out[index] = try convert(context, item, params.types[index], -1, .assignment);
                item = next;
            }
            if (index != params.count) return error.Syntax;
        }

        pub const no_cte: u8 = 0xff;
        pub const group_relation = ast.groupRelation(config);

        /// A SQL routine body appended to the statement for call `node`
        /// (B11 wave 4): `query` is its parsed SELECT over pool nodes
        /// [low, high).
        pub const InlineCall = struct { node: u16 = none, routine: u16 = 0, query: u16 = 0, low: u16 = 0, high: u16 = 0 };

        /// One routine variable visible to expressions (B11 wave 3).
        pub const RoutineVariable = struct { name: V.Name = .{}, ty: ast.Type = .int4, typmod: i32 = -1,
            /// A PL/pgSQL `record` variable's row shape: record_shapes
            /// index + 1 (0: not assigned yet; composite lane).
            shape: u8 = 0,
            /// PL/pgSQL ALIAS FOR (B11 wave 6): the aliased variable's index + 1.
            alias: u16 = 0,
            /// A domain-typed parameter or variable's domain (or domain array
            /// type): assignments pass its constraints and pg_typeof names it
            /// (B11 wave 6, domain-routines lane); 0 for others.
            domain: u32 = 0 };

        /// The field names and types of the row a `record` variable last
        /// took (catalog_objects.CompositeFields layout).
        pub const RecordShape = struct {
            bytes: [config.columns * (1 + config.name_bytes + 8)]u8 = undefined,
            len: usize = 0,
        };

        /// The variables of a routine frame, in frame order.
        pub const RoutineVariables = struct {
            items: [config.routine_variables]RoutineVariable = undefined,
            count: usize = 0,
            /// PL/pgSQL (variable_conflict = error): a name that is both a
            /// column and a variable is 42702. SQL routines prefer the column.
            conflict_error: bool = false,
            /// Trigger NEW / OLD: the rowtype of this table (null: none).
            record_table: ?*const S.Table = null,
            /// `routine.parameter` qualifies a parameter (SQL functions).
            routine_name: V.Name = .{},
            /// Parameters of the routine (the first `parameters` items).
            parameters: usize = 0,
            /// Row shapes of `record` variables (B11 wave 5, composite lane).
            record_shapes: [config.routine_records]RecordShape = undefined,
            record_shape_count: usize = 0,
            /// REFERENCING transition tables of the firing trigger (T212,
            /// B11 wave 5): FROM names reading its statement's rows through
            /// the trigger's window (Database.transition_windows).
            transition_old: V.Name = .{},
            transition_new: V.Name = .{},
            transition: usize = 0,
            transition_table: ?*const S.Table = null,
            /// Only nodes in pool[node_low..node_high] (the routine's own
            /// statement or expression) see the variables; view texts and
            /// stored expressions bound with it never do.
            node_low: usize = 0,
            node_high: usize = 0,

            pub fn covers(self: *const RoutineVariables, pool: *const Ast.Pool, n: *const ast.Node) bool {
                const index = (@intFromPtr(n) - @intFromPtr(&pool.nodes[0])) / @sizeOf(ast.Node);
                return index >= self.node_low and index < self.node_high;
            }

            pub fn find(self: *const RoutineVariables, name: []const u8) ?usize {
                var index = self.count;
                while (index != 0) {
                    index -= 1;
                    if (types.same(self.items[index].name.slice(), name)) return if (self.items[index].alias != 0) self.items[index].alias - 1 else index;
                }
                return null;
            }
        };

        /// A FROM item visible to expressions: a base table, or the result
        /// of a derived table / CTE plan.
        pub const Relation = struct {
            /// Qualifying name: the alias, else the table or CTE name.
            name: V.Name = .{},
            table: ?usize = null,
            plan: u16 = none,
            cte: u8 = no_cte,
            /// A system view (catalog.sig) computed at scan time.
            view: ?catalog.View = null,
            /// Hidden identity also retained by a catalog column-alias wrapper.
            catalog_oid: u32 = 0,
            catalog_qualified_only: bool = false,
            /// `JOIN this USING (...) AS alias` (F404): names only the
            /// join's merged columns.
            using_alias: ast.Ident = .{},
            /// ON CONFLICT's EXCLUDED row: reading it needs no privilege.
            privilege_exempt: bool = false,
            /// A row-security expansion of this table: column reads of the
            /// derived table are reads of the table (privileges lane).
            read_table: ?usize = null,
            /// An expanded view's row type (whole-row references; records lane).
            row_type: u32 = 0,
            /// The FROM item has an alias, and the schema of the table or
            /// view it names (0: none): `schema.table.column` matches an
            /// unaliased relation of that schema only (B11 wave 5).
            aliased: bool = false,
            namespace: u32 = 0,
        };

        /// USING column merged from the relations joined before `right`.
        const Using = struct { name: V.Name, left: u8, left_column: u16, right: u8, right_column: u16, join: ast.JoinKind, item: u8 = 0 };

        /// CTE names visible to a query block (innermost WITH first).
        const CteEnv = struct {
            ids: [config.ctes]u8 = undefined,
            count: usize = 0,
            parent: ?*const CteEnv = null,
        };

        const Scope = struct {
            rels: [config.relations]Relation = undefined,
            rel_count: usize = 0,
            /// First visible FROM item: a parenthesized join operand's ON
            /// and LATERAL items see only the items of their own group.
            rel_first: usize = 0,
            /// A plain ORDER BY column may name a SEARCH sequence column.
            search_order: bool = false,
            using: [config.columns]Using = undefined,
            using_count: usize = 0,
            /// Enclosing query block (correlated column references).
            parent: ?*const Scope = null,
            /// Plan being bound; none on the simple single-table path.
            plan: u16 = none,
            /// Aggregate calls are allowed (targets, HAVING, ORDER BY).
            aggregates: bool = false,
            windows: bool = false,
            window_error:Error=error.WindowingError,
            inside_window:bool=false,
            window_defs:u16=none,
            saw_aggregate: ?*bool = null,
            ctes: ?*const CteEnv = null,
            /// Set-returning calls may appear (one select-list target): the
            /// count of those seen (wave 4 text-json).
            set_calls: ?*u8 = null,
        };

        pub const SortKey = struct { column: u16, descending: bool, nulls_first: bool };

        pub const Agg = struct { kind: ast.Agg, arg: u16, filter: u16, distinct: bool, arg_ty: ast.Type, ty: ast.Type,
            /// JSON aggregates (wave 4 text-json): bit 0 strict (ABSENT ON
            /// NULL), bit 1 unique keys.
            variant: u8 = 0,
            /// The result typmod (JSON_ARRAYAGG ... RETURNING varchar(n)).
            typmod: i32 = -1,
            /// The input has no determinable collation (B11 wave 6): min /
            /// max raise 42P22 when they compare two values.
            indeterminate: bool = false };

        /// One FROM item of a plan, joined to the items before it.
        pub const Source = struct {
            table: ?usize = null,
            view: ?catalog.View = null,
            sequence: ?usize = null,
            plan: u16 = none,
            cte: u8 = no_cte,
            join: ast.JoinKind = .first,
            on: u16 = none,
            /// Expression over earlier items equal to this table's primary
            /// key (nested-loop index probe), or none.
            probe: u16 = none,
            /// A column of an earlier item equal to the first key element of
            /// ordered index `probe_index` of this table (B11 wave 5; only
            /// without a primary-key `probe`): the nested loop walks the
            /// index's equal keys per outer row. Paths that read `probe`
            /// (primary keys) ignore it.
            index_probe: u16 = none,
            probe_index: u8 = no_index,
            /// The only FROM item of a plan read through an ordered or hash
            /// index (B11 wave 5): which = no_index scans.
            index: IndexPath = .{},
            // Query composition (B11).
            /// A LATERAL derived table / table function, re-run per left row.
            lateral: bool = false,
            /// This item starts a parenthesized right operand ending at item
            /// group_end; its `on` joins the whole operand.
            group_end: u16 = none,
            /// TABLESAMPLE on this table (1 BERNOULLI, 2 SYSTEM): the float4
            /// percentage and float8 REPEATABLE seed expressions (B11).
            sample_method: u8 = 0,
            sample_percent: u16 = none,
            sample_seed: u16 = none,
        };

        pub const Window=struct {
            kind:Ast.WindowKind=.aggregate,mutable_keys:bool=false,materialized_full:bool=false,
            aggregate:Agg=.{.kind=.none,.arg=none,.filter=none,.distinct=false,.arg_ty=.unknown,.ty=.unknown},
            argument:u16=none,result:u16=0,output_node:u16=none,
            deferred_arg:u16=none,deferred_filter:u16=none,filter_column:u16=none,
            offset_arg:u16=none,default_arg:u16=none,offset_repeatable:bool=true,offset_total:bool=true,offset_prefix:bool=false,
            /// string_agg's delimiter as a window aggregate (B11 wave 4).
            second_arg:u16=none,
            partition:[config.columns]u16=undefined,partition_count:usize=0,
            order:[config.columns]SortKey=undefined,order_count:usize=0,
            frame:Ast.Frame=.default,
            start:Ast.FrameBound=.{.kind=.unbounded_preceding},end:Ast.FrameBound=.{},
            exclude:Ast.Exclusion=.no_others,
        };

        pub const Distinct = enum { none, all, on };

        /// generate_series result family; `none` is a scalar function in
        /// FROM (one row).
        pub const Series = enum { none, integer, numeric, timestamp,
            // JSON_TABLE (B11 json-agg lane): `function` is the table node.
            json_table, partition_ancestors, options_to_table, unnest,
            // A user routine in FROM (B11 wave 4): Exec.routineRows.
            routine,
            // generate_subscripts(anyarray, int4 [, bool]) (B11 wave 4).
            subscripts,
            // A set-returning built-in in FROM (wave 4 text-json):
            // `function` is the call (regexp_matches, regexp_split_to_table).
            set_function,
            // XMLTABLE (B11 wave 5 xml lane): `function` is the table node.
            xml_table,
            // A REFERENCING transition table (B11 wave 5): `function` is an
            // integer node holding the trigger window's code.
            transition };

        /// A bound query block of the general engine (design §4.9). Its
        /// materialized rows are `width` cells: the `count` visible output
        /// columns, then resjunk sort keys.
        pub const Plan = struct {
            // Preserve validation before aggregate/window lowering detaches
            // arguments from CASE. Report only if this plan remains reachable.
            planned_checked:bool=false,
            planned_error:?Error=null,
            planned_targets:[2 * types.projectionColumns(config)]?Error=@splat(null),
            prunable:[2 * types.projectionColumns(config)]bool=@splat(false),
            required:[2 * types.projectionColumns(config)]bool=@splat(true),
            demanded:bool=false,
            constant_source_safe:bool=false,
            constant_outputs:[2 * types.projectionColumns(config)]V.Cell=undefined,
            constant_known:[2 * types.projectionColumns(config)]bool=@splat(false),
            constant_dependencies:[2 * types.projectionColumns(config)][config.ctes]bool=@splat(@splat(false)),
            windows:[config.columns]Window=undefined,window_count:usize=0,
            window_late:[2 * types.projectionColumns(config)]bool=.{false}**(2 * types.projectionColumns(config)),
            window_origins:[config.columns]u16=.{none}**config.columns,
            set_op: ast.SetOp = .none,
            set_all: bool = false,
            left: u16 = none,
            right: u16 = none,
            sources: [config.relations]Source = undefined,
            source_count: usize = 0,
            where: u16 = none,
            grouped: bool = false,
            rollup:bool=false,
            keys: [config.columns]u16 = undefined,
            key_count: usize = 0,
            aggs: [config.columns]Agg = undefined,
            agg_count: usize = 0,
            aggregate_required:[config.columns]bool=@splat(true),
            /// Conservatively retain aggregates registered from named WINDOW
            /// clauses, including definitions with no consuming WindowAgg.
            window_aggregate_count:usize=0,
            having: u16 = none,
            targets: [2 * types.projectionColumns(config)]u16 = undefined,
            /// The first target holding a set-returning call (ProjectSet),
            /// expanded after WHERE.
            unnest_column: u16 = none,
            /// Every set-returning call of the select list (generate_series,
            /// unnest, generate_subscripts, regexp_matches, regexp_split_to_table,
            /// jsonb_path_query, user set-returning routines), anywhere in a
            /// target: they run in lockstep, as PostgreSQL 10's ProjectSet,
            /// and exhausted ones yield NULL (B11 wave 5, composite lane).
            set_calls: [types.projectionColumns(config)]u16 = undefined,
            set_call_count: usize = 0,
            count: usize = 0,
            width: usize = 0,
            names: [types.projectionColumns(config)]V.Name = undefined,
            tys: [types.projectionColumns(config)]ast.Type = undefined,
            typmods: [types.projectionColumns(config)]i32 = undefined,
            /// Output column collations (B11 wave 6): an OID, 0 when the
            /// inputs conflict (PostgreSQL's InvalidOid: no collation), or
            /// plan_collation_unset for the type's own.
            collations: [types.projectionColumns(config)]u32 = @splat(plan_collation_unset),
            non_null_columns: std.StaticBitSet(types.projectionColumns(config)) = .empty,
            order: [2 * types.projectionColumns(config)]SortKey = undefined,
            order_count: usize = 0,
            distinct: Distinct = .none,
            distinct_on: [config.columns]u16 = undefined,
            distinct_on_count: usize = 0,
            limit: u64 = 0xffffffffffffffff,
            offset: u64 = 0,
            /// References a column of an enclosing block (re-run per row).
            correlated: bool = false,
            // Query composition (B11).
            /// LATERAL items or parenthesized right operands: the nested-loop
            /// join tree runs in Exec.joinGeneral (no probes, no fast paths).
            general_join: bool = false,
            /// Standalone VALUES rows (values_row nodes linked by `next`),
            /// each item already converted to its column's common type.
            values: u16 = none,
            /// LIMIT / OFFSET count expressions evaluated once per execution
            /// (Exec.resolveCounts); constant ones are folded into limit/offset.
            limit_expr: u16 = none,
            offset_expr: u16 = none,
            /// FETCH FIRST n ROWS WITH TIES: `limit` stays unbounded (so no
            /// early-stop path cuts peers); finish keeps ties_limit rows and
            /// every following row equal on the ORDER BY keys tie_keys.
            /// GROUPING SETS / CUBE / composite ROLLUP: int_literal nodes
            /// linked by `next`, each a bit mask over `keys` (Exec.groupingSets).
            grouping_sets: u16 = none,
            /// Function in FROM: the bound call node, its row generator and
            /// WITH ORDINALITY (Exec.tableFunction).
            function: u16 = none,
            series: Series = .none,
            ordinality: bool = false,
            /// A routine in FROM returning a composite (records lane): the
            /// record it yields per row spreads into the field columns.
            split_record: bool = false,
            /// The RETURNING rows of data-modifying WITH entry `dml` (B11).
            dml: u8 = no_dml,
            with_ties: bool = false,
            ties_limit: u64 = 0xffffffffffffffff,
            tie_keys: [config.columns]SortKey = undefined,
            tie_key_count: usize = 0,
        };

        pub const RecursionPart = enum(u8) { none, non_recursive, recursive, malformed };

        pub const CteDef = struct {
            name: V.Name = .{},
            plan: u16 = none,
            /// WITH RECURSIVE body: `plan` is a UNION [ALL] whose right
            /// branch reads the working table.
            recursive: bool = false,
            referenced: bool = false,
            references:usize=0,
            /// checkWellFormedRecursion (B12 wave 7, RB-26): which part of
            /// its own WITH RECURSIVE body is binding (a self-reference there
            /// is 42P19), the sublink depth the recursive term starts at and
            /// its self-references so far.
            binding: RecursionPart = .none,
            sublink_base: u16 = 0,
            term_references: u16 = 0,
            // SEARCH / CYCLE (B11): columns appended after the `user_columns`
            // output columns of the recursive UNION plan (Exec.searchCycleCte).
            search: bool = false,
            breadth: bool = false,
            search_columns: [config.columns]u16 = undefined,
            search_count: usize = 0,
            cycle: bool = false,
            cycle_columns: [config.columns]u16 = undefined,
            cycle_count: usize = 0,
            user_columns: usize = 0,
            /// The sequence column: record (BREADTH) or record[] (DEPTH)
            /// text; ORDER BY over the CTE sorts by its hidden key (T133,
            /// B11 wave 5 proc-tx).
            ord_column: u16 = none,
            mark_column: u16 = none,
            /// The path column: record[] text.
            path_column: u16 = none,
            /// Hidden: the row's own workspace handle (never visible).
            self_column: u16 = none,
            /// Hidden (wave 5): the sequence's order-preserving key, the
            /// path's (when every cycle column has one), the parent link.
            ord_key_column: u16 = none,
            path_key_column: u16 = none,
            path_keyable: bool = false,
            link_column: u16 = none,
            /// User and visible SEARCH / CYCLE columns (UNION compares them).
            visible_columns: usize = 0,
            /// Whether the statement reads the sequence or path values or
            /// sorts by the path: the executor builds only what is read.
            ord_used: bool = false,
            path_used: bool = false,
            path_key_used: bool = false,
            /// SEARCH / CYCLE names while the recursive term binds: a
            /// reference to a WITH column sharing one is ambiguous (42702).
            extras: [3]V.Name = undefined,
            extra_count: usize = 0,
            extras_pending: bool = false,
            mark_value: V.Cell = .null_value,
            mark_default: V.Cell = .null_value,
            /// Data-modifying entry (B11): index into Plans.dml, and whether
            /// it has RETURNING (needed to read it).
            dml: u8 = no_dml,
            returning: bool = false,
        };

        pub const no_dml: u8 = 0xff;

        /// The bound statement of a data-modifying WITH entry.
        pub const DmlBound = union(enum) { insert: Insert, update: Update, delete: Delete };

        /// Statement-scoped plans (inside Database.workspace).
        pub const Plans = struct {
            items: [config.subqueries]Plan = undefined,
            len: usize = 0,
            ctes: [config.ctes]CteDef = undefined,
            cte_len: usize = 0,
            /// Data-modifying WITH entries in statement order (B11).
            dml: [config.ctes]DmlBound = undefined,
            dml_len: usize = 0,
            /// Sublinks (scalar, EXISTS, IN, ARRAY subqueries) being bound
            /// around the current block (checkWellFormedRecursion).
            sublink_depth: u16 = 0,

            pub fn reset(self: *Plans) void {
                self.len = 0;
                self.cte_len = 0;
                self.dml_len = 0;
                self.sublink_depth = 0;
            }

            fn add(self: *Plans) Error!u16 {
                if (self.len == config.subqueries) return error.StatementTooComplex;
                self.items[self.len] = .{};
                self.len += 1;
                return @intCast(self.len - 1);
            }
        };

        pub fn command(bound: *const Bound) types.CommandTag {
            return switch (bound.*) {
                .noop => |tag| tag,
                .create_table => |*create| create.command,
                .drop_relation => |*drop| drop.command,
                .refresh_view => .refresh_materialized_view,
                .set_constraints => .set_constraints,
                .merge => .merge,
                .drop_table => .drop_table,
                .create_sequence => .create_sequence,
                .drop_sequence => .drop_sequence,
                .insert => .insert,
                .select, .query => .select,
                .update => .update,
                .delete => .delete,
                .truncate => .truncate,
                .alter_table => |*alter| alter.command,
            .legacy_attribute_options => .alter_table,
                .alter_sequence => .alter_sequence,
                .create_schema => .create_schema,
                .drop_schema => .drop_schema,
                .control => |control| switch (control) {
                    .maintenance => |spec| if (spec.operation == .vacuum) .vacuum else .analyze,
                    .begin, .set_transaction => .begin,
                    .commit, .commit_chain => .commit,
                    .rollback, .rollback_to, .rollback_chain => .rollback,
                    .prepared_transaction => |prepared| switch (prepared.action) {
                        .prepare => .prepare_transaction,
                        .commit => .commit_prepared,
                        .rollback => .rollback_prepared,
                    },
                    .savepoint => .savepoint,
                    .release => .release,
                    .set, .set_session_characteristics => .set,
                    .show => .show,
                    .reset => .reset,
                },
            };
        }

        pub fn dataType(ty: ast.Type) types.DataType {
            return types.dataTypeOf(ty);
        }

        fn toName(context: *const Context, ident: ast.Ident) V.Name {
            var out: V.Name = .{ .len = ident.len };
            const raw = ident.span.slice(context.source);
            if (ident.quoted) {
                lexer.decodeQuotedIdentifier(context.source, .{ .start = ident.span.start, .end = ident.span.start + ident.span.len, .len = ident.len }, &out.bytes);
            } else for (raw, 0..) |byte, index| out.bytes[index] = types.lower(byte);
            return out;
        }

        // ---- client messages (B11 wave 6, messages.sig) ------------------

        /// Describe the error about to be returned (messages lane).
        fn fail(context: *const Context, err: Error) messages.Builder {
            const report = context.report orelse return .{ .report = null, .err = err };
            return report.begin(err);
        }

        /// As `fail`, with the statement position of `offset` in the bound
        /// text when it lies in the client's statement (not in view or
        /// policy text appended after it).
        fn failAt(context: *const Context, err: Error, offset: usize) messages.Builder {
            const builder = fail(context, err);
            if (context.stored_source_start != 0 and offset >= context.stored_source_start) return builder;
            return builder.position(offset);
        }

        pub const PendingNotices = messages.Pending(config.notices, config.message_bytes);

        /// A NOTICE for the statement to send when it runs.
        fn skipNotice(context: *const Context, comptime state: *const [5]u8, comptime format: []const u8, args: anytype) void {
            const pending = context.notices orelse return;
            pending.add(state, format, args);
        }

        /// DropErrorMsgNonExistent (tablecmds.c): DROP / ALTER of a missing
        /// relation is `<kind> "name" does not exist` (`, skipping` as a
        /// NOTICE with IF EXISTS); a qualifier naming no schema is reported
        /// as the missing schema instead.
        noinline fn relationAbsent(context: *const Context, schema: ?ast.Ident, name: ast.Ident, kind: []const u8, err: Error, missing_ok: bool) Error {
            if (schema) |qualifier| {
                const missing = if (specifiedNamespace(context, qualifier)) |_| false else |problem| problem == error.UndefinedSchema;
                if (missing) {
                    const schema_name = toName(context, qualifier);
                    if (missing_ok) {
                        skipNotice(context, "00000", "schema \"{s}\" does not exist, skipping", .{schema_name.slice()});
                        return err;
                    }
                    return fail(context, error.UndefinedSchema).message("schema \"{s}\" does not exist", .{schema_name.slice()}).raise();
                }
            }
            const relation = toName(context, name);
            if (missing_ok) {
                skipNotice(context, "00000", "{s} \"{s}\" does not exist, skipping", .{ kind, relation.slice() });
                return err;
            }
            return fail(context, err).message("{s} \"{s}\" does not exist", .{ kind, relation.slice() }).raise();
        }

        /// DropErrorMsgWrongType: `"v" is not a table` with the DROP that
        /// removes what it is.
        noinline fn wrongRelationKind(context: *const Context, name: ast.Ident, comptime kind: []const u8, relkind: u8) Error {
            const relation = toName(context, name);
            const builder = fail(context, error.WrongObjectType).message("\"{s}\" is not " ++ kind, .{relation.slice()});
            _ = switch (relkind) {
                'v' => builder.hint("Use DROP VIEW to remove a view.", .{}),
                'm' => builder.hint("Use DROP MATERIALIZED VIEW to remove a materialized view.", .{}),
                'S' => builder.hint("Use DROP SEQUENCE to remove a sequence.", .{}),
                'r', 'p' => builder.hint("Use DROP TABLE to remove a table.", .{}),
                'i', 'I' => builder.hint("Use DROP INDEX to remove an index.", .{}),
                'f' => builder.hint("Use DROP FOREIGN TABLE to remove a foreign table.", .{}),
                'c' => builder.hint("Use DROP TYPE to remove a type.", .{}),
                else => builder,
            };
            return error.WrongObjectType;
        }

        /// `relation "name" already exists` (42P07), or its NOTICE.
        noinline fn relationExists(context: *const Context, name: []const u8, skip: bool) Error {
            if (skip) {
                skipNotice(context, "42P07", "relation \"{s}\" already exists, skipping", .{name});
                return error.TableExists;
            }
            return fail(context, error.TableExists).message("relation \"{s}\" already exists", .{name}).raise();
        }

        /// The statement position of an error a callback described.
        fn amendAt(context: *const Context, err: Error, offset: usize) Error {
            const report = context.report orelse return err;
            if (!report.active or report.err != err) return err;
            if (context.stored_source_start != 0 and offset >= context.stored_source_start) return err;
            report.at(offset);
            return err;
        }

        /// The first byte of an identifier as written (its opening quote).
        fn identStart(ident: ast.Ident) usize {
            return if (ident.quoted and ident.span.start != 0) ident.span.start - 1 else ident.span.start;
        }

        /// parserOpenTable's 42P01 for a relation name as written.
        noinline fn relationMissing(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error {
            const relation = toName(context, name);
            const builder = failAt(context, error.TableNotFound, identStart(schema orelse name));
            if (schema) |qualifier| {
                const schema_name = toName(context, qualifier);
                return builder.message("relation \"{s}.{s}\" does not exist", .{ schema_name.slice(), relation.slice() }).raise();
            }
            return builder.message("relation \"{s}\" does not exist", .{relation.slice()}).raise();
        }

        /// errorMissingColumn (parse_relation.c): the message, and a HINT
        /// naming the one or two closest columns of the FROM items in
        /// scope (Levenshtein distance at most 3 and at most half the
        /// name's length, a qualifier's distance to the item's name added).
        noinline fn missingColumn(context: *const Context, scope: *const Scope, n: *const ast.Node) Error {
            const wanted = toName(context, n.name);
            const qualified = n.qualifier.len != 0;
            const qualifier = if (qualified) toName(context, n.qualifier) else V.Name{};
            const builder = failAt(context, error.ColumnNotFound, identStart(if (qualified) n.qualifier else n.name));
            if (qualified) {
                _ = builder.message("column {s}.{s} does not exist", .{ qualifier.slice(), wanted.slice() });
            } else _ = builder.message("column \"{s}\" does not exist", .{wanted.slice()});
            const Match = struct { rel: *const Relation, column: usize };
            var distance: usize = 4;
            var first: ?Match = null;
            var second: ?Match = null;
            var current: ?*const Scope = scope;
            while (current) |s| : (current = s.parent) {
                for (s.rels[0..s.rel_count]) |*rel| {
                    const penalty = if (qualified) messages.levenshtein(qualifier.slice(), rel.name.slice(), 4) else 0;
                    if (penalty > distance) continue;
                    for (0..relationWidth(context, rel)) |column| {
                        const actual = relationColumnName(context, rel, column);
                        if (actual.len == 0) continue;
                        // An exact name that was not visible here: no guess.
                        if (penalty == 0 and types.same(actual, wanted.slice())) return builder.raise();
                        var found = messages.levenshtein(actual, wanted.slice(), distance + 1);
                        if (found > wanted.len / 2) continue;
                        found += penalty;
                        if (found < distance) {
                            distance = found;
                            first = .{ .rel = rel, .column = column };
                            second = null;
                        } else if (found == distance) {
                            if (second != null) {
                                first = null;
                                second = null;
                            } else if (first != null) second = .{ .rel = rel, .column = column };
                        }
                    }
                }
            }
            if (first) |one| {
                if (second) |two| {
                    _ = builder.hint("Perhaps you meant to reference the column \"{s}.{s}\" or the column \"{s}.{s}\".", .{
                        one.rel.name.slice(), relationColumnName(context, one.rel, one.column), two.rel.name.slice(), relationColumnName(context, two.rel, two.column) });
                } else _ = builder.hint("Perhaps you meant to reference the column \"{s}.{s}\".", .{ one.rel.name.slice(), relationColumnName(context, one.rel, one.column) });
            }
            return builder.raise();
        }

        fn literalName(text: []const u8) V.Name {
            const length = @min(text.len, config.name_bytes);
            var out: V.Name = .{ .len = length };
            @memcpy(out.bytes[0..length], text[0..length]);
            return out;
        }

        /// Catalog lookup under a snapshot (cat_relations, design M2).
        pub fn tableIndex(cat: *const K, wanted: []const u8, snap: storage.Snapshot) Error!usize {
            return cat.lookup(wanted, snap) orelse error.TableNotFound;
        }

        fn resolveTable(context: *const Context, ident: ast.Ident) Error!usize {
            if (!publicLookup(context, ident)) return error.TableNotFound;
            const wanted = toName(context, ident);
            return tableIndex(context.catalog, wanted.slice(), context.snapshot);
        }

        /// A target column of the table (INSERT / UPDATE / COPY lists):
        /// `column "c" of relation "t" does not exist` at its position.
        fn columnIndex(context: *const Context, entry: *const S.Table, ident: ast.Ident) Error!usize {
            const wanted = toName(context, ident);
            return namedColumn(entry, wanted.slice()) catch |err| {
                if (err == error.ColumnNotFound) return failAt(context, err, identStart(ident)).message("column \"{s}\" of relation \"{s}\" does not exist", .{ wanted.slice(), entry.name.slice() }).raise();
                return err;
            };
        }

        fn namedColumn(entry: *const S.Table, wanted: []const u8) Error!usize {
            for (entry.columns[0..entry.column_count], 0..) |*column, index|
                if (types.same(column.name.slice(), wanted)) return index;
            return error.ColumnNotFound;
        }

        // ---- literal coercion ----------------------------------------------

        /// Resolves an untyped literal to `target`, parsing string input now
        /// (so `'x'::integer` and `id = 'x'` fail even over empty tables).
        fn coerce(context: *const Context, id: u16, target: ast.Type) Error!void {
            const n = context.node(id);
            if (n.ty != .unknown) return;
            if (n.kind == .text_literal) coerceLiteral(context, n, target) catch |err| return literalInputFailure(context, n, target, err);
            n.ty = if (target == .unknown) .text else target;
            if (n.kind == .param) noteParameterType(context, n);
            // A resolved literal takes its type's collation (implicitly),
            // as a Const of that type does (B11 wave 6).
            if (!n.collate_clause and n.collation_state == .none and n.collation != collation.no_collation) {
                n.collation = collation.typeCollation(n.ty);
                n.collation_state = if (n.collation == collation.none_oid) .none else .implicit;
            }
        }

        /// A literal the target type's input function rejects: its message
        /// and the literal's statement position (messages lane).
        noinline fn literalInputFailure(context: *const Context, n: *const ast.Node, target: ast.Type, err: Error) Error {
            const report = context.report orelse return err;
            const text = E.literalText(context.source, n.text);
            messages.describeInput(report, err, target, text.slice());
            if (report.active and report.err == err) {
                const quote = quotedStart(context.source, n.text);
                if (context.stored_source_start == 0 or quote < context.stored_source_start) report.at(quote);
            }
            return err;
        }

        /// The first byte of a string literal as written (its prefix and
        /// opening quote).
        fn quotedStart(source: []const u8, quoted: lexer.Quoted) usize {
            var start = quoted.start;
            switch (quoted.form) {
                .dollar => {
                    if (start == 0) return 0;
                    start -= 1;
                    while (start > 0 and source[start - 1] != '$') start -= 1;
                    return if (start > 0) start - 1 else 0;
                },
                .escape => return start -| 2,
                .unicode => return start -| 3,
                else => return start -| 1,
            }
        }

        inline fn coerceLiteral(context: *const Context, n: *ast.Node, target: ast.Type) Error!void {
            {
                const text = E.literalText(context.source, n.text);
                switch (target) {
                    .int2, .int4, .int8 => {
                        n.integer = try expr.parseInteger(text.slice(), if (target == .int2) .int4 else target);
                        if (target == .int2 and (n.integer < -32768 or n.integer > 32767)) return error.NumericValueOutOfRange;
                        n.kind = .int_literal;
                    },
                    .boolean => {
                        n.boolean = try expr.parseBoolean(text.slice());
                        n.kind = .bool_literal;
                    },
                    .text, .unknown => {},
                    .regproc => if (!context.describe_only) {
                        // Routine names require the serialized statement's
                        // catalog snapshot. Describe only needs the type.
                        if (context.session.sequences == null) return error.UnsupportedStatement;
                        _ = try Io.parse(target, -1, text.slice(), context.session);
                    },
                    .date=>{
                        const date=try Io.parse(target,-1,text.slice(),context.session);
                        n.integer=date.date;n.date_bound=true;
                    },
                    // Validated now, converted again at evaluation (an interval's
                    // fields, a record[]'s element type, an enum's type from the
                    // node's typmod).
                    else => _ = try Io.parse(target, if (target == .interval or types.recordArray(target) or types.enumType(target)) n.typmod else -1, text.slice(), context.session),
                }
            }
        }

        /// An untyped INTERVAL literal reads a bare number in the unit of
        /// its typmod's last field (interval_in(text, typmod)): the literal
        /// keeps the target typmod for coercion and evaluation.
        fn intervalLiteralTypmod(n: *ast.Node, target: ast.Type, typmod: i32) void {
            if (target == .interval and typmod >= 0 and n.kind == .text_literal) n.typmod = typmod;
        }

        /// Wraps `id` in an implicit/assignment cast to `target` when needed.
        fn convert(context: *const Context, id: u16, target: ast.Type, typmod: i32, mode: value.Context) Error!u16 {
            const n = context.node(id);
            // A user cast (CREATE CAST) for the pair wins (composite lane).
            if (try userCastConversion(context, id, target, typmod, mode)) |converted| return converted;
            if (target == .record or (n.ty == .record and target != .unknown)) return convertRecord(context, id, target, typmod, mode);
            if (types.recordArray(target)) return convertRecordArray(context, id, target, typmod, mode);
            if (n.ty == .unknown) {
                intervalLiteralTypmod(n, target, typmod);
                // An enum type's identity reads the literal (domains lane).
                if (types.enumType(target)) n.typmod = typmod;
                try coerce(context, id, target);
                return id;
            }
            // Another enum type converts to none (domains lane).
            if (types.enumType(target) and n.ty == target and typmod > 0 and outputTypmod(context, id) > 0 and outputTypmod(context, id) != typmod)
                return if (mode == .assignment) error.TypeMismatch else error.UndefinedFunction;
            if (n.ty == target and typmod < 0) return id;
            if (types.enumType(target) and n.ty == target) return id;
            // Integer cells need no conversion between int2/int4/int8 except
            // the range check, which assignment performs at store time.
            if (n.ty == target) return id;
            if (!value.castable(n.ty, target, mode)) return if (mode == .assignment) error.TypeMismatch else error.UndefinedFunction;
            const constant = n.constant;
            const cast_id = try context.pool.add(.{ .kind = .cast, .cast_type = target, .typmod = typmod, .a = id, .ty = target });
            context.node(cast_id).constant = constant;
            castCollation(context, cast_id, id);
            return cast_id;
        }

        /// A conversion to an array of composite type `typmod` (records
        /// lane): an untyped literal is read by array_in, record[] converts
        /// element by element (another composite type: no cast), a string
        /// by I/O conversion outside implicit contexts.
        fn convertRecordArray(context: *const Context, id: u16, target: ast.Type, typmod: i32, mode: value.Context) Error!u16 {
            const n = context.node(id);
            if (n.ty == .unknown) {
                n.typmod = typmod;
                try coerce(context, id, target);
                return id;
            }
            if (types.recordArray(n.ty)) {
                if (typmod <= 0 or n.typmod == typmod) return id;
                // record[] converts to a composite array explicitly only.
                if (n.typmod > 0 or mode != .explicit) return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
            } else if (!value.stringType(n.ty) or mode == .implicit) return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
            const cast_id = try context.pool.add(.{ .kind = .cast, .cast_type = target, .typmod = typmod, .a = id, .ty = target });
            context.node(cast_id).constant = isConstant(context, id);
            try context.pool.raise(cast_id, id);
            return cast_id;
        }

        /// Operands of a comparison: unknown takes the other side's type;
        /// numeric and datetime operands promote to their common type.
        fn comparable(context: *const Context, a: *u16, b: *u16) Error!void {
            // regtype has no operators of its own: oid's apply (binary
            // coercible), so an untyped literal beside it is read as an oid.
            if (context.node(a.*).ty == .regtype) a.* = try convert(context, a.*, .oid, -1, .implicit);
            if (context.node(b.*).ty == .regtype) b.* = try convert(context, b.*, .oid, -1, .implicit);
            if (context.node(a.*).ty == .regproc) a.* = try convert(context, a.*, .oid, -1, .implicit);
            if (context.node(b.*).ty == .regproc) b.* = try convert(context, b.*, .oid, -1, .implicit);
            const left = context.node(a.*).ty;
            const right = context.node(b.*).ty;
            if (left == .mysql_bigint_unsigned or right == .mysql_bigint_unsigned) {
                // Unsigned cells already have the exact NUMERIC representation.
                // Keep the bound column intact so equality can use its index.
                a.* = try unsignedComparisonOperand(context, a.*);
                b.* = try unsignedComparisonOperand(context, b.*);
                return;
            }
            if (left == .record or right == .record) return comparableRecords(context, a, b);
            // Enums compare within one type; a literal reads as its label
            // (domains lane).
            if (types.enumType(left) or types.enumType(right)) {
                if (left == .unknown) {
                    context.node(a.*).typmod = outputTypmod(context, b.*);
                    return coerce(context, a.*, right);
                }
                if (right == .unknown) {
                    context.node(b.*).typmod = outputTypmod(context, a.*);
                    return coerce(context, b.*, left);
                }
                const left_type = outputTypmod(context, a.*);
                const right_type = outputTypmod(context, b.*);
                if (left != right or (left_type > 0 and right_type > 0 and left_type != right_type)) return error.UndefinedFunction;
                return;
            }
            if (left == .unknown and right == .unknown) {
                try coerce(context, a.*, .text);
                return coerce(context, b.*, .text);
            }
            if (left == .unknown) return coerce(context, a.*, right);
            if (right == .unknown) return coerce(context, b.*, left);
            if (left == .json or right == .json or left == .jsonpath or right == .jsonpath or left == .refcursor or right == .refcursor) return error.UndefinedFunction;
            // point and box have no ordinary comparison operators here.
            if (geometricType(left) or geometricType(right) or left == .xml or right == .xml) return error.UndefinedFunction;
            // tsvector / tsquery comparison operators are not provided.
            if (left == .tsvector or right == .tsvector or left == .tsquery or right == .tsquery) return error.UndefinedFunction;
            if (types.unorderable(left) or types.unorderable(right)) return error.UndefinedFunction;
            if ((left == .macaddr and right == .macaddr8) or (left == .macaddr8 and right == .macaddr)) return error.AmbiguousFunction;
            if (left == right) return;
            if (value.integral(left) and value.integral(right)) return;
            if (context.legacy) {
                // Alpha replay compared boolean columns with integer 0/1.
                if (left == .boolean and context.node(b.*).kind == .int_literal) return legacyBoolean(context, b.*);
                if (right == .boolean and context.node(a.*).kind == .int_literal) return legacyBoolean(context, a.*);
            }
            const target = value.comparisonType(left, right) orelse return error.UndefinedFunction;
            a.* = try convert(context, a.*, target, -1, .implicit);
            b.* = try convert(context, b.*, target, -1, .implicit);
        }

        fn unsignedComparisonOperand(context: *const Context, id: u16) Error!u16 {
            const ty = context.node(id).ty;
            if (ty == .mysql_bigint_unsigned or ty == .numeric) return id;
            if (ty != .unknown and !value.integral(ty)) return error.UnsupportedStatement;
            return convert(context, id, .numeric, -1, .implicit);
        }

        fn legacyBoolean(context: *const Context, id: u16) Error!void {
            const n = context.node(id);
            if (n.integer != 0 and n.integer != 1) return error.TypeMismatch;
            n.boolean = n.integer == 1;
            n.kind = .bool_literal;
            n.ty = .boolean;
        }

        fn booleanArgument(context: *const Context, id: u16) Error!void {
            const ty = context.node(id).ty;
            if (ty == .unknown) return coerce(context, id, .boolean);
            if (ty != .boolean) return error.TypeMismatch;
        }

        /// Common type of CASE results / COALESCE arguments / IN lists
        /// (select_common_type).
        fn unifyInto(result: *ast.Type, ty: ast.Type) Error!void {
            if (ty == .unknown) return;
            if (result.* == .unknown) {
                result.* = ty;
                return;
            }
            result.* = value.common(result.*, ty) orelse return error.TypeMismatch;
        }

        /// Converts every member of a `next`-linked list to `target`,
        /// relinking cast nodes in place; returns the new head.
        fn convertList(context: *const Context, head: u16, target: ast.Type) Error!u16 {
            return convertListTyped(context, head, target, if (types.enumType(target)) listTypmod(context, head, target) else -1);
        }

        /// The typmod of the first member of type `target` that has one (an
        /// enum list's type; domains lane).
        fn listTypmod(context: *const Context, head: u16, target: ast.Type) i32 {
            var item = head;
            while (item != none) : (item = context.node(item).next) {
                if (context.node(item).ty == target and outputTypmod(context, item) > 0) return outputTypmod(context, item);
            }
            return -1;
        }

        fn convertListTyped(context: *const Context, head: u16, target: ast.Type, typmod: i32) Error!u16 {
            var first = head;
            var previous: u16 = none;
            var item = head;
            while (item != none) {
                const next = context.node(item).next;
                const converted = try convert(context, item, target, typmod, .implicit);
                if (converted != item) {
                    context.node(converted).next = next;
                    context.node(item).next = none;
                    if (previous == none) first = converted else context.node(previous).next = converted;
                }
                previous = converted;
                item = next;
            }
            return first;
        }

        // ---- expression typing ----------------------------------------------

        fn isConstant(context: *const Context, id: u16) bool {
            return id == none or context.node(id).constant;
        }

        fn listConstant(context: *const Context, head: u16) bool {
            var item = head;
            while (item != none) : (item = context.node(item).next) if (!context.node(item).constant) return false;
            return true;
        }

        fn timeType(ty: ast.Type) bool {
            return ty == .time or ty == .timetz;
        }

        /// Operators of TIME/TIMETZ (date.c): time - time -> interval;
        /// time/timetz +- interval and interval + time/timetz keep the
        /// operand type; date + time -> timestamp and date + timetz ->
        /// timestamptz (either order). An untyped operand of `-` takes the
        /// time type (time - time) or interval (timetz - interval); for `+`
        /// both interval and date candidates remain, so it is ambiguous.
        fn timeArithmetic(context: *const Context, n: *ast.Node) Error!void {
            const add = n.op == .add;
            const sub = n.op == .sub;
            if (!add and !sub) return error.UndefinedFunction;
            var left = context.node(n.a).ty;
            var right = context.node(n.b).ty;
            if (left == .unknown or right == .unknown) {
                if (add) return error.AmbiguousFunction;
                if (right == .unknown) try coerce(context, n.b, if (left == .time) .time else .interval);
                if (left == .unknown) {
                    if (right != .time) return error.UndefinedFunction;
                    try coerce(context, n.a, .time);
                }
                left = context.node(n.a).ty;
                right = context.node(n.b).ty;
            }
            if (sub and left == .time and right == .time) {
                n.ty = .interval;
                return;
            }
            if (timeType(left) and right == .interval) {
                n.ty = left;
                return;
            }
            if (add and left == .interval and timeType(right)) {
                n.ty = right;
                return;
            }
            if (add and ((left == .date and timeType(right)) or (timeType(left) and right == .date))) {
                n.ty = if (left == .timetz or right == .timetz) .timestamptz else .timestamp;
                return;
            }
            return error.UndefinedFunction;
        }

        /// Operators of MONEY (cash.c): money +- money -> money; money *
        /// int2/int4/int8/float4/float8 and the reverse -> money; money /
        /// those -> money; money / money -> float8. NUMERIC operands resolve
        /// the float8 operators (numeric -> float8 is implicit). An untyped
        /// operand is money, except for `*` (float8, the preferred type).
        fn moneyArithmetic(context: *const Context, n: *ast.Node) Error!void {
            if (n.op != .add and n.op != .sub and n.op != .mul and n.op != .div) return error.UndefinedFunction;
            if (context.node(n.a).ty == .unknown) try coerce(context, n.a, if (n.op == .mul) .float8 else .money);
            if (context.node(n.b).ty == .unknown) try coerce(context, n.b, if (n.op == .mul) .float8 else .money);
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (left == .money and right == .money) {
                if (n.op == .mul) return error.UndefinedFunction;
                n.ty = if (n.op == .div) .float8 else .money;
                return;
            }
            const scalar = if (left == .money) right else left;
            if (n.op == .add or n.op == .sub or (n.op == .div and right == .money)) return error.UndefinedFunction;
            if (!value.numericCategory(scalar)) return error.UndefinedFunction;
            if (scalar == .numeric) {
                if (left == .money) n.b = try convert(context, n.b, .float8, -1, .implicit) else n.a = try convert(context, n.a, .float8, -1, .implicit);
            }
            n.ty = .money;
        }

        /// pg_lsn operators: pg_lsn - pg_lsn -> numeric; pg_lsn + numeric,
        /// numeric + pg_lsn and pg_lsn - numeric -> pg_lsn. An untyped
        /// operand is taken as the other operand's type when that operator
        /// exists (`-`), otherwise as numeric (`+`).
        fn lsnArithmetic(context: *const Context, n: *ast.Node) Error!void {
            if (n.op != .add and n.op != .sub) return error.UndefinedFunction;
            if (context.node(n.a).ty == .unknown) try coerce(context, n.a, if (n.op == .sub) .pg_lsn else .numeric);
            if (context.node(n.b).ty == .unknown) try coerce(context, n.b, if (n.op == .sub) .pg_lsn else .numeric);
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (left == .pg_lsn and right == .pg_lsn) {
                if (n.op != .sub) return error.UndefinedFunction;
                n.ty = .numeric;
                return;
            }
            const scalar = if (left == .pg_lsn) right else left;
            if (left != .pg_lsn and n.op == .sub) return error.UndefinedFunction;
            if (!value.numericCategory(scalar) or !value.castable(scalar, .numeric, .implicit)) return error.UndefinedFunction;
            if (left == .pg_lsn) n.b = try convert(context, n.b, .numeric, -1, .implicit) else n.a = try convert(context, n.a, .numeric, -1, .implicit);
            n.ty = .pg_lsn;
        }

        fn arithmeticType(context: *const Context, n: *ast.Node) Error!void {
            if (context.node(n.a).ty == .mysql_bigint_unsigned or context.node(n.b).ty == .mysql_bigint_unsigned)
                return error.UnsupportedStatement;
            if (context.node(n.a).ty == .unknown and context.node(n.b).ty == .unknown) return error.AmbiguousFunction;
            if (context.node(n.a).ty == .money or context.node(n.b).ty == .money) return moneyArithmetic(context, n);
            if (context.node(n.a).ty == .pg_lsn or context.node(n.b).ty == .pg_lsn) return lsnArithmetic(context, n);
            if (types.isRange(context.node(n.a).ty) or types.isRange(context.node(n.b).ty)) return rangeOperator(context, n);
            if (timeType(context.node(n.a).ty) or timeType(context.node(n.b).ty)) return timeArithmetic(context, n);
            var left = context.node(n.a).ty;
            var right = context.node(n.b).ty;
            // An untyped literal takes the other operand's type, except
            // that datetime arithmetic takes an interval, and an interval
            // is scaled by double precision.
            if ((n.op == .mul or n.op == .div) and left == .interval and right == .unknown) {
                try coerce(context, n.b, .float8);
                right = .float8;
            }
            if (n.op == .mul and right == .interval and left == .unknown) {
                try coerce(context, n.a, .float8);
                left = .float8;
            }
            if (left == .unknown) {
                try coerce(context, n.a, if (value.datetime(right) and right != .date) .interval else right);
                left = context.node(n.a).ty;
            }
            if (right == .unknown) {
                const target: ast.Type = if (left == .date) (if (n.op == .sub) .date else return error.AmbiguousFunction) else if (value.datetime(left)) .interval else left;
                try coerce(context, n.b, target);
                right = context.node(n.b).ty;
            }
            if (value.numericCategory(left) and value.numericCategory(right)) {
                const result = value.arithmeticType(left, right);
                if (n.op == .mod and (result == .float4 or result == .float8)) return error.UndefinedFunction;
                if (!value.integral(result)) {
                    n.a = try convert(context, n.a, result, -1, .implicit);
                    n.b = try convert(context, n.b, result, -1, .implicit);
                }
                n.ty = result;
                return;
            }
            // interval * double precision, double precision * interval and
            // interval / double precision (interval_mul / interval_div).
            if ((n.op == .mul and (left == .interval) != (right == .interval)) or (n.op == .div and left == .interval)) {
                const factor_left = n.op == .mul and right == .interval;
                const factor_ty = if (factor_left) left else right;
                if (!value.numericCategory(factor_ty)) return error.UndefinedFunction;
                if (factor_left) n.a = try convert(context, n.a, .float8, -1, .implicit) else n.b = try convert(context, n.b, .float8, -1, .implicit);
                n.ty = .interval;
                return;
            }
            const add = n.op == .add;
            const sub = n.op == .sub;
            if (!add and !sub) return error.UndefinedFunction;
            // date +- integer, integer + date
            if (left == .date and value.integral(right)) {
                if (right == .int8) return error.UndefinedFunction;
                n.ty = .date;
                return;
            }
            if (add and value.integral(left) and right == .date) {
                if (left == .int8) return error.UndefinedFunction;
                n.ty = .date;
                return;
            }
            if (sub and value.datetime(left) and value.datetime(right)) {
                if (left == .date and right == .date) {
                    n.ty = .int4;
                    return;
                }
                const target = value.common(left, right).?;
                n.a = try convert(context, n.a, target, -1, .implicit);
                n.b = try convert(context, n.b, target, -1, .implicit);
                n.ty = .interval;
                return;
            }
            if (value.datetime(left) and right == .interval) {
                if (left == .date) n.a = try convert(context, n.a, .timestamp, -1, .implicit);
                n.ty = if (left == .timestamptz) .timestamptz else .timestamp;
                return;
            }
            if (add and left == .interval and value.datetime(right)) {
                if (right == .date) n.b = try convert(context, n.b, .timestamp, -1, .implicit);
                n.ty = if (right == .timestamptz) .timestamptz else .timestamp;
                return;
            }
            if (left == .interval and right == .interval) {
                n.ty = .interval;
                return;
            }
            return error.UndefinedFunction;
        }

        /// ~ ~* !~ !~* (textregexeq and friends): text, varchar and name
        /// subjects, bpchar read with its padding (bpcharregexeq); the
        /// pattern is text.
        fn regexOperator(context: *const Context, n: *ast.Node) Error!void {
            try coerce(context, n.a, .text);
            try coerce(context, n.b, .text);
            if (context.node(n.b).ty == .bpchar) n.b = try convert(context, n.b, .text, -1, .implicit);
            if (!value.characterType(context.node(n.a).ty) or !value.stringType(context.node(n.b).ty)) return error.UndefinedFunction;
            n.ty = .boolean;
        }

        fn textSearchType(ty: ast.Type) bool {
            return ty == .tsvector or ty == .tsquery;
        }

        fn textOrUnknown(ty: ast.Type) bool {
            return ty == .unknown or value.characterType(ty);
        }

        /// @@: tsvector @@ tsquery and tsquery @@ tsvector (an untyped side
        /// takes the other operand type), text @@ tsquery (`integer` 1:
        /// to_tsvector of the text) and text @@ text (`integer` 2, also for
        /// two untyped operands: to_tsvector @@ plainto_tsquery), both
        /// under default_text_search_config.
        fn textMatchOperator(context: *const Context, n: *ast.Node) Error!void {
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (textOrUnknown(left) and (right == .tsquery or textOrUnknown(right))) {
                n.a = try convert(context, n.a, .text, -1, .implicit);
                if (right != .tsquery) n.b = try convert(context, n.b, .text, -1, .implicit);
                if (context.node(n.a).ty != .text or (right != .tsquery and context.node(n.b).ty != .text)) return error.UndefinedFunction;
                n.integer = if (right == .tsquery) 1 else 2;
                n.ty = .boolean;
                n.constant = false;
                return;
            }
            if (left == .tsvector or right == .tsquery) {
                if (left == .unknown) return error.UnsupportedStatement;
                try coerce(context, n.b, .tsquery);
            }
            if (left == .tsquery) try coerce(context, n.b, .tsvector);
            const a = context.node(n.a).ty;
            const b = context.node(n.b).ty;
            if ((a == .tsvector and b == .tsquery) or (a == .tsquery and b == .tsvector)) {
                n.ty = .boolean;
                return;
            }
            if ((value.characterType(a) or a == .unknown) and (b == .tsquery or value.characterType(b) or b == .unknown)) return error.UnsupportedStatement;
            return error.UndefinedFunction;
        }

        /// to_tsvector / to_tsquery / plainto_tsquery / phraseto_tsquery
        /// (regconfig, text). The configuration is an untyped literal
        /// (regconfig input, checked now when constant); the one-argument
        /// forms (`integer` 1) read default_text_search_config when they
        /// run (STABLE).
        fn typeTextSearchFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            if (count == 1) {
                try bindSignature(context, n, &[_]ast.Type{.text}, if (n.func == .to_tsvector) .tsvector else .tsquery, true);
                n.integer = 1;
                n.constant = false;
                return;
            }
            if (count != 2) return error.UndefinedFunction;
            const config_node = context.node(n.b);
            if (config_node.ty != .unknown) return error.UndefinedFunction;
            if (config_node.kind == .text_literal) _ = try Io.TextSearch.configByName(E.literalText(context.source, config_node.text).slice());
            try bindSignature(context, n, &[_]ast.Type{ .text, .text }, if (n.func == .to_tsvector) .tsvector else .tsquery, true);
        }

        /// The regular-expression functions (pg_proc signatures over text
        /// and int4; wave 4 text-json lane, regex_eval.sig). A fourth
        /// regexp_replace argument that is untyped or a string selects the
        /// flags signature over the start position, as PostgreSQL's
        /// preference for the string category does.
        fn typeRegexFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            if (context.dialect != .postgres) return if (n.func == .substring_regex or n.func == .substring_similar) error.UnsupportedStatement else error.UndefinedFunction;
            const text_array = types.arrayType(.text).?;
            const texts = [_]T{ .text, .text, .text, .text };
            switch (n.func) {
                .regexp_match, .regexp_matches, .regexp_split_to_array, .regexp_split_to_table => {
                    if (count != 2 and count != 3) return error.UndefinedFunction;
                    try bindSignature(context, n, texts[0..count], if (n.func == .regexp_split_to_table) .text else text_array, true);
                },
                .substring_regex, .substring_similar => try bindSignature(context, n, texts[0..count], .text, true),
                .regexp_replace => {
                    const flags_form = count == 4 and (argumentType(context, n, 3) == .unknown or value.stringType(argumentType(context, n, 3)));
                    const signature: []const T = switch (count) {
                        3 => &.{ .text, .text, .text },
                        4 => if (flags_form) &.{ .text, .text, .text, .text } else &.{ .text, .text, .text, .int4 },
                        5 => &.{ .text, .text, .text, .int4, .int4 },
                        6 => &.{ .text, .text, .text, .int4, .int4, .text },
                        else => return error.UndefinedFunction,
                    };
                    try bindSignature(context, n, signature, .text, true);
                },
                .regexp_count => {
                    if (count < 2 or count > 4) return error.UndefinedFunction;
                    try bindSignature(context, n, (&[_]T{ .text, .text, .int4, .text })[0..count], .int4, true);
                },
                .regexp_instr => {
                    if (count < 2 or count > 7) return error.UndefinedFunction;
                    try bindSignature(context, n, (&[_]T{ .text, .text, .int4, .int4, .int4, .text, .int4 })[0..count], .int4, true);
                },
                .regexp_substr => {
                    if (count < 2 or count > 6) return error.UndefinedFunction;
                    try bindSignature(context, n, (&[_]T{ .text, .text, .int4, .int4, .text, .int4 })[0..count], .text, true);
                },
                else => return error.UndefinedFunction,
            }
            if (ast.setFunction(n.func)) n.constant = false;
        }

        /// The set-returning call of a select-list target reachable through
        /// expressions PostgreSQL evaluates unconditionally (not CASE,
        /// COALESCE, aggregates, window calls or subqueries), or none.
        /// Records the select list's set-returning calls of target `id`
        /// (PostgreSQL's ProjectSet): not inside CASE / COALESCE or an
        /// aggregate (0A000), and not nested in another one's arguments
        /// (0A000 here; PostgreSQL stacks ProjectSet nodes).
        fn collectSetCalls(context: *const Context, id: u16, p: *Plan, conditional: bool) Error!void {
            if (id == none) return;
            const n = context.node(id);
            switch (n.kind) {
                .function => {
                    if (ast.selectSetCall(n)) {
                        if (conditional) return error.UnsupportedStatement;
                        var item = n.b;
                        while (item != none) : (item = context.node(item).next) {
                            if (setCallIn(context, item) != none) return error.UnsupportedStatement;
                        }
                        if (p.set_call_count == p.set_calls.len) return error.ColumnCapacity;
                        p.set_calls[p.set_call_count] = id;
                        p.set_call_count += 1;
                        return;
                    }
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) try collectSetCalls(context, item, p, conditional);
                    try collectSetCalls(context, n.a, p, conditional);
                },
                .case_expr => {
                    try collectSetCalls(context, n.a, p, true);
                    var arm = n.b;
                    while (arm != none) : (arm = context.node(arm).next) {
                        try collectSetCalls(context, context.node(arm).a, p, true);
                        try collectSetCalls(context, context.node(arm).b, p, true);
                    }
                    try collectSetCalls(context, n.c, p, true);
                },
                .coalesce, .in_list, .row_constructor, .row_compare, .row_in => {
                    try collectSetCalls(context, n.a, p, conditional or n.kind == .coalesce);
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) try collectSetCalls(context, item, p, conditional or n.kind == .coalesce);
                },
                .aggregate => if (setCallIn(context, n.a) != none or setCallIn(context, n.c) != none) return error.UnsupportedStatement,
                .scalar_subquery, .exists_subquery => {},
                .in_subquery => try collectSetCalls(context, n.a, p, conditional),
                else => {
                    try collectSetCalls(context, n.a, p, conditional);
                    try collectSetCalls(context, n.b, p, conditional);
                    try collectSetCalls(context, n.c, p, conditional);
                },
            }
        }

        /// generate_series / unnest / generate_subscripts called in an
        /// expression: set-returning built-ins of a select list (ProjectSet;
        /// 0A000 elsewhere). False when the call is none of them.
        fn selectSetBuiltin(context: *const Context, scope: *const Scope, n: *ast.Node) Error!bool {
            if (n.kind != .function or n.func != .none or n.name.quoted or context.dialect != .postgres) return false;
            if (try expandArrayCall(context, scope, n)) return true;
            if (n.qualifier.len != 0 and !types.same(toName(context, n.qualifier).slice(), "pg_catalog")) return false;
            const name = toName(context, n.name);
            const series = types.same(name.slice(), "generate_series");
            const unnest = types.same(name.slice(), "unnest");
            const subscripts = types.same(name.slice(), "generate_subscripts");
            if (!series and !unnest and !subscripts) return false;
            if (n.window != none) return error.WindowingError;
            const seen = scope.set_calls orelse return error.UnsupportedStatement;
            if (series) {
                const kind = try bindSeriesArguments(context, scope, n);
                n.ty = kind.ty;
                n.integer = @intFromEnum(kind.series);
                n.func = .srf_series;
            } else if (unnest) {
                n.ty = try bindUnnestArgument(context, scope, n);
                n.func = .srf_unnest;
            } else {
                try bindSubscriptsArguments(context, scope, n);
                n.ty = .int4;
                n.func = .srf_subscripts;
            }
            n.typmod = -1;
            // unnest(composite[]): the composite type (records lane).
            if (unnest and n.ty == .record) n.typmod = context.node(n.b).typmod;
            n.constant = false;
            seen.* +|= 1;
            return true;
        }

        /// information_schema._pg_expandarray(anyarray): a set-returning
        /// call of a select list returning the anonymous record (x
        /// anyelement, n int4); the element type is in `cast_type`.
        fn expandArrayCall(context: *const Context, scope: *const Scope, n: *ast.Node) Error!bool {
            if (n.qualifier.len == 0 or !types.same(toName(context, n.qualifier).slice(), "information_schema")) return false;
            if (!types.same(toName(context, n.name).slice(), "_pg_expandarray")) return false;
            if (n.window != none) return error.WindowingError;
            const seen = scope.set_calls orelse return error.UnsupportedStatement;
            if (n.star or n.distinct or n.c != none or n.order != none or n.b == none or context.node(n.b).next != none) return error.UndefinedFunction;
            try typeExpr(context, scope, n.b);
            const argument = context.node(n.b).ty;
            // An untyped literal cannot decide anyarray (42804).
            if (argument == .unknown) return error.TypeMismatch;
            const element = types.elementType(argument) orelse return error.UndefinedFunction;
            n.cast_type = element;
            n.ty = .record;
            n.typmod = -1;
            n.func = .srf_expandarray;
            n.constant = false;
            seen.* +|= 1;
            return true;
        }

        const SeriesKind = struct { ty: ast.Type, series: Series };

        /// generate_series's arguments (FROM and select lists): integer,
        /// numeric or timestamp series, converted to the series type.
        fn bindSeriesArguments(context: *const Context, scope: *const Scope, call: *ast.Node) Error!SeriesKind {
            if (call.star or call.distinct or call.c != none) return error.UndefinedFunction;
            var args: [3]u16 = undefined;
            var count: usize = 0;
            var arg = call.b;
            while (arg != none) : (arg = context.node(arg).next) {
                if (count == 3) return error.UndefinedFunction;
                try typeExpr(context, scope, arg);
                args[count] = arg;
                count += 1;
            }
            if (count < 2) return error.UndefinedFunction;
            var target: ast.Type = .unknown;
            for (args[0..2]) |a| try unifyInto(&target, context.node(a).ty);
            // A numeric step selects the numeric series (all three
            // arguments share one type); a timestamp series steps by interval.
            const step_ty: ast.Type = if (count == 3) context.node(args[2]).ty else .unknown;
            if (count == 3 and target != .date and target != .timestamp and target != .timestamptz and step_ty != .interval) try unifyInto(&target, step_ty);
            switch (target) {
                .unknown => return error.AmbiguousFunction,
                .int2, .int4 => target = .int4,
                .int8, .numeric => {},
                .date, .timestamp, .timestamptz => {
                    if (target == .date) target = .timestamptz;
                    if (count != 3) return error.UndefinedFunction;
                },
                else => return error.UndefinedFunction,
            }
            const series: Series = switch (target) {
                .int4, .int8 => .integer,
                .numeric => .numeric,
                else => .timestamp,
            };
            for (args[0..count], 0..) |a, position| {
                const want: ast.Type = if (series == .timestamp and position == 2) .interval else target;
                const arg_ty = context.node(a).ty;
                if (arg_ty == .unknown) {
                    try coerce(context, a, want);
                } else if (arg_ty != want and !(value.integral(arg_ty) and value.integral(want))) {
                    if (!value.castable(arg_ty, want, .implicit)) return error.UndefinedFunction;
                    const converted = try convert(context, a, want, -1, .implicit);
                    const next = context.node(a).next;
                    context.node(converted).next = next;
                    if (position == 0) {
                        call.b = converted;
                    } else context.node(args[position - 1]).next = converted;
                    context.node(a).next = none;
                    args[position] = converted;
                }
            }
            return .{ .ty = target, .series = series };
        }

        fn setCallIn(context: *const Context, id: u16) u16 {
            if (id == none) return none;
            const n = context.node(id);
            switch (n.kind) {
                .function => {
                    if (ast.selectSetCall(n)) return id;
                    if (n.window != none) return none;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        const found = setCallIn(context, item);
                        if (found != none) return found;
                    }
                    return none;
                },
                .cast, .unary, .not_op, .test_op => return setCallIn(context, n.a),
                .binary, .and_op, .or_op, .nullif, .at_zone, .like, .between => {
                    for ([_]u16{ n.a, n.b, n.c }) |child| {
                        const found = setCallIn(context, child);
                        if (found != none) return found;
                    }
                    return none;
                },
                else => return none,
            }
        }

        /// The tsvector / tsquery utilities (pg_proc signatures; wave 4
        /// text-json). ts_delete's second argument is text or text[].
        fn typeTextSearchUtility(context: *const Context, n: *ast.Node, count: usize) Error!void {
            if (context.dialect != .postgres) return error.UndefinedFunction;
            const T = ast.Type;
            const text_array = types.arrayType(.text).?;
            switch (n.func) {
                .tsvector_length => try bindSignature(context, n, &[_]T{.tsvector}, .int4, true),
                .ts_strip => try bindSignature(context, n, &[_]T{.tsvector}, .tsvector, true),
                .ts_setweight => switch (count) {
                    2 => try bindSignature(context, n, &[_]T{ .tsvector, .pg_internal_char }, .tsvector, true),
                    3 => try bindSignature(context, n, &[_]T{ .tsvector, .pg_internal_char, text_array }, .tsvector, true),
                    else => return error.UndefinedFunction,
                },
                .tsvector_to_array => try bindSignature(context, n, &[_]T{.tsvector}, text_array, true),
                .array_to_tsvector => try bindSignature(context, n, &[_]T{text_array}, .tsvector, true),
                .ts_delete => {
                    if (count != 2) return error.UndefinedFunction;
                    const second = argumentType(context, n, 1);
                    const array = second != .unknown and types.isArray(second);
                    try bindSignature(context, n, &[_]T{ .tsvector, if (array) text_array else .text }, .tsvector, true);
                },
                .ts_filter => try bindSignature(context, n, &[_]T{ .tsvector, types.arrayType(.pg_internal_char) orelse return error.UndefinedFunction }, .tsvector, true),
                .ts_numnode => try bindSignature(context, n, &[_]T{.tsquery}, .int4, true),
                .ts_querytree => try bindSignature(context, n, &[_]T{.tsquery}, .text, true),
                else => return error.UndefinedFunction,
            }
        }

        /// int2/int4/int8 & | # (common integer type) and << >> (int4 count).
        fn bitwiseType(context: *const Context, n: *ast.Node) Error!void {
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (n.op == .shift_left or n.op == .shift_right) {
                // An unknown left operand also matches bit and inet shifts.
                if (left == .unknown) return error.AmbiguousFunction;
                if (!value.integral(left)) return error.UndefinedFunction;
                if (right != .unknown and right != .int2 and right != .int4) return error.UndefinedFunction;
                n.b = try convert(context, n.b, .int4, -1, .implicit);
                n.ty = left;
                return;
            }
            if (left == .unknown and right == .unknown) return error.AmbiguousFunction;
            const target: ast.Type = if (left == .unknown) right else if (right == .unknown) left else if (value.integral(left) and value.integral(right)) value.arithmeticType(left, right) else return error.UndefinedFunction;
            if (!value.integral(target)) return error.UndefinedFunction;
            try coerce(context, n.a, target);
            try coerce(context, n.b, target);
            n.ty = target;
        }

        fn jsonOperator(context: *const Context, n: *ast.Node) Error!void {
            const left = context.node(n.a).ty;
            if (left == .unknown) return error.AmbiguousFunction;
            if (left != .jsonb and left != .json) return error.UndefinedFunction;
            const right_node = context.node(n.b);
            switch (n.op) {
                .arrow, .arrow_text => {
                    if (right_node.ty == .unknown) try coerce(context, n.b, .text);
                    const right = context.node(n.b).ty;
                    if (right != .text and right != .int2 and right != .int4) return error.UndefinedFunction;
                    n.ty = if (n.op == .arrow) left else .text;
                },
                .path, .path_text => {
                    // The right operand is a text[] literal only.
                    if (right_node.ty != .unknown or right_node.kind != .text_literal) return error.UndefinedFunction;
                    const text = E.literalText(context.source, right_node.text);
                    var items: [32][]const u8 = undefined;
                    _ = try Io.Documents.parsePath(text.slice(), &items);
                    right_node.ty = .text;
                    n.ty = if (n.op == .path) left else .text;
                },
                .contains, .contained => {
                    if (left != .jsonb) return error.UndefinedFunction;
                    n.b = try convert(context, n.b, .jsonb, -1, .implicit);
                    if (context.node(n.b).ty != .jsonb) return error.UndefinedFunction;
                    n.ty = .boolean;
                },
                .exists => {
                    if (left != .jsonb) return error.UndefinedFunction;
                    if (right_node.ty == .unknown) try coerce(context, n.b, .text);
                    if (context.node(n.b).ty != .text) return error.UndefinedFunction;
                    n.ty = .boolean;
                },
                else => unreachable,
            }
        }

        /// A JSONB operator (B11 json-agg lane) as a call of its *_op
        /// function over the already typed operands.
        fn jsonOperatorCall(context: *const Context, n: *ast.Node, func: ast.Func) Error!void {
            const left = n.a;
            const right = n.b;
            context.node(left).next = right;
            context.node(right).next = none;
            n.kind = .function;
            n.func = func;
            n.a = none;
            n.b = left;
            n.name = .{};
            try typeJsonFunction(context, n, 2);
        }

        /// pg_proc signatures of the JSONB / SQL/JSON path functions; the
        /// optional trailing arguments default as in PostgreSQL (create /
        /// insert_after / vars '{}' / silent false / strip_in_arrays false).
        fn typeJsonFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            const text_array = types.arrayType(.text).?;
            switch (n.func) {
                .jsonb_set, .jsonb_insert => switch (count) {
                    3 => try bindSignature(context, n, &[_]T{ .jsonb, text_array, .jsonb }, .jsonb, true),
                    4 => try bindSignature(context, n, &[_]T{ .jsonb, text_array, .jsonb, .boolean }, .jsonb, true),
                    else => return error.UndefinedFunction,
                },
                .jsonb_set_lax => switch (count) {
                    3 => try bindSignature(context, n, &[_]T{ .jsonb, text_array, .jsonb }, .jsonb, false),
                    4 => try bindSignature(context, n, &[_]T{ .jsonb, text_array, .jsonb, .boolean }, .jsonb, false),
                    5 => try bindSignature(context, n, &[_]T{ .jsonb, text_array, .jsonb, .boolean, .text }, .jsonb, false),
                    else => return error.UndefinedFunction,
                },
                .jsonb_delete_path, .jsonb_delete_path_op => try bindSignature(context, n, &[_]T{ .jsonb, text_array }, .jsonb, true),
                .jsonb_exists_any, .jsonb_exists_all, .jsonb_exists_any_op, .jsonb_exists_all_op => try bindSignature(context, n, &[_]T{ .jsonb, text_array }, .boolean, true),
                .jsonb_strip_nulls => switch (count) {
                    1 => try bindSignature(context, n, &[_]T{.jsonb}, .jsonb, true),
                    2 => try bindSignature(context, n, &[_]T{ .jsonb, .boolean }, .jsonb, true),
                    else => return error.UndefinedFunction,
                },
                .jsonb_pretty => try bindSignature(context, n, &[_]T{.jsonb}, .text, true),
                // row_to_json(record [, pretty boolean]) (composite lane).
                .row_to_json => {
                    if (count != 1 and count != 2) return error.UndefinedFunction;
                    if (context.node(n.b).ty != .record) return error.UndefinedFunction;
                    if (count == 2) {
                        const pretty = context.node(n.b).next;
                        try coerce(context, pretty, .boolean);
                        if (context.node(pretty).ty != .boolean) return error.UndefinedFunction;
                    }
                    n.ty = .json;
                    n.constant = listConstant(context, n.b);
                },
                // VARIADIC "any": an untyped literal is text; an object
                // takes key / value pairs (22023 for an odd count).
                .json_build_object, .jsonb_build_object, .json_build_array, .jsonb_build_array => {
                    const object = n.func == .json_build_object or n.func == .jsonb_build_object;
                    if (object and count % 2 != 0) return error.InvalidParameterValue;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        if (context.node(item).ty == .unknown and context.node(item).kind != .null_literal) try coerce(context, item, .text);
                    }
                    n.ty = if (n.func == .json_build_object or n.func == .json_build_array) .json else .jsonb;
                    n.constant = listConstant(context, n.b);
                },
                .to_json, .to_jsonb => {
                    if (count != 1) return error.UndefinedFunction;
                    // anyelement: an untyped literal is 42804.
                    if (context.node(n.b).ty == .unknown) return error.TypeMismatch;
                    n.ty = if (n.func == .to_json) .json else .jsonb;
                    n.constant = isConstant(context, n.b);
                    n.planned_null = knownNull(context, n.b);
                    if (n.planned_null) context.pool.planned_nulls = true;
                },
                .jsonb_path_exists, .jsonb_path_match, .jsonb_path_query_array, .jsonb_path_query_first, .jsonb_path_query => {
                    const result: T = if (n.func == .jsonb_path_exists or n.func == .jsonb_path_match) .boolean else .jsonb;
                    defer if (n.func == .jsonb_path_query) {
                        n.constant = false;
                    };
                    switch (count) {
                        2 => try bindSignature(context, n, &[_]T{ .jsonb, .jsonpath }, result, true),
                        3 => try bindSignature(context, n, &[_]T{ .jsonb, .jsonpath, .jsonb }, result, true),
                        4 => try bindSignature(context, n, &[_]T{ .jsonb, .jsonpath, .jsonb, .boolean }, result, true),
                        else => return error.UndefinedFunction,
                    }
                },
                .jsonb_path_exists_op, .jsonb_path_match_op => try bindSignature(context, n, &[_]T{ .jsonb, .jsonpath }, .boolean, true),
                .jsonb_minus_op => {
                    // jsonb - text | int4 | text[]; an untyped operand is text.
                    const right = context.node(context.node(n.b).next).ty;
                    const target: T = if (right == .unknown or value.stringType(right)) .text else if (right == .int2 or right == .int4) .int4 else if (types.elementType(right)) |element| (if (value.stringType(element)) text_array else return error.UndefinedFunction) else return error.UndefinedFunction;
                    try bindSignature(context, n, &[_]T{ .jsonb, target }, .jsonb, true);
                },
                else => return error.UndefinedFunction,
            }
        }

        // ---- B11 wave 7 (functions lane): functions_builtin.sig -------------

        /// Parameter names of the wave-7 built-ins that have them (pg_proc
        /// proargnames), for named notation.
        fn builtinParams(f: FB.Fn) []const []const u8 {
            return switch (f) {
                .make_interval => &.{ "years", "months", "weeks", "days", "hours", "mins", "secs" },
                .random => &.{ "min", "max" },
                .random_normal => &.{ "mean", "stddev" },
                .uuidv7 => &.{"shift"},
                .jsonb_extract_path, .jsonb_extract_path_text, .json_extract_path, .json_extract_path_text => &.{ "from_json", "path_elems" },
                else => &.{},
            };
        }

        /// Links `args` as the call's argument list.
        fn linkBuiltinArgs(context: *const Context, n: *ast.Node, args: []const u16) void {
            for (args, 0..) |arg, index| context.node(arg).next = if (index + 1 < args.len) args[index + 1] else none;
            n.b = if (args.len == 0) none else args[0];
        }

        /// Result type, constness and the strict planned-NULL rule.
        fn finishBuiltin(context: *const Context, n: *ast.Node, args: []const u16, result: ast.Type, strict: bool) void {
            linkBuiltinArgs(context, n, args);
            n.ty = result;
            var constant = n.func != .builtin_volatile;
            var planned = false;
            for (args) |arg| {
                constant = constant and isConstant(context, arg);
                planned = planned or knownNull(context, arg);
            }
            n.constant = constant;
            n.planned_null = strict and planned;
            if (n.planned_null) context.pool.planned_nulls = true;
        }

        /// Converts each argument to its parameter type (implicit casts).
        fn builtinSignature(context: *const Context, n: *ast.Node, args: []u16, params: []const ast.Type, result: ast.Type) Error!void {
            if (args.len != params.len) return error.UndefinedFunction;
            for (params, args) |target, arg| {
                const ty = context.node(arg).ty;
                if (ty != .unknown and !value.castable(ty, target, .implicit)) return error.UndefinedFunction;
            }
            for (params, args) |target, *arg| arg.* = try convert(context, arg.*, target, -1, .implicit);
            finishBuiltin(context, n, args, result, true);
        }

        /// A VARIADIC argument that is not an array (42804).
        fn variadicNotArray(context: *const Context) Error {
            return fail(context, error.TypeMismatch).message("VARIADIC argument must be an array", .{}).raise();
        }

        /// A wave-7 built-in call (B11 wave 7, functions lane): PostgreSQL's
        /// pg_proc signatures, VARIADIC and named notation. `n.func` becomes
        /// the call's volatility family, `n.integer` the Fn.
        fn typeBuiltinScalar(context: *const Context, scope: *const Scope, n: *ast.Node, f: FB.Fn) Error!void {
            if (n.distinct or n.c != none or n.star) return error.UndefinedFunction;
            n.integer = @intFromEnum(f);
            n.func = FB.funcOf(FB.volatility(f));
            var args: [8]u16 = undefined;
            var count: usize = 0;
            var variadic = false;
            // Named notation: the parameter slot of each named argument.
            var slots: [8]u16 = undefined;
            const params = builtinParams(f);
            var named_count: usize = 0;
            var item = n.b;
            while (item != none) {
                const next = context.node(item).next;
                var value_id = item;
                const wrapper = context.node(item).*;
                if (wrapper.kind == .named_argument) {
                    value_id = wrapper.a;
                    if (wrapper.integer == 1) variadic = true;
                    if (wrapper.name.len != 0) {
                        const name = toName(context, wrapper.name);
                        const position = for (params, 0..) |param, index| {
                            if (types.same(param, name.slice())) break index;
                        } else return error.UndefinedFunction;
                        if (position < count - named_count) return error.UndefinedFunction;
                        for (slots[0..named_count]) |slot| if (slot == position) return fail(context, error.Syntax).message("argument name \"{s}\" used more than once", .{name.slice()}).raise();
                        if (named_count == slots.len) return error.UndefinedFunction;
                        slots[named_count] = @intCast(position);
                        named_count += 1;
                    }
                } else if (named_count != 0) return error.Syntax;
                try typeExpr(context, scope, value_id);
                if (count == args.len) return error.UndefinedFunction;
                args[count] = value_id;
                count += 1;
                item = next;
            }
            if (named_count != 0) {
                // Reorder into parameter order; missing parameters take
                // their defaults (make_interval 0, random_normal 0 and 1).
                var ordered: [8]u16 = @splat(none);
                const positional = count - named_count;
                for (args[0..positional], 0..) |arg, index| ordered[index] = arg;
                for (slots[0..named_count], args[positional..count]) |slot, arg| ordered[slot] = arg;
                var last: usize = 0;
                for (ordered[0..params.len], 0..) |arg, index| {
                    if (arg != none) last = index + 1;
                }
                const defaults = f == .make_interval or f == .random_normal;
                const wanted = if (defaults) params.len else last;
                for (ordered[0..wanted], 0..) |*arg, index| {
                    if (arg.* != none) continue;
                    if (!defaults) return error.UndefinedFunction;
                    arg.* = try builtinDefault(context, f, index);
                }
                for (ordered[0..wanted], 0..) |arg, index| args[index] = arg;
                count = wanted;
            }
            if (variadic) {
                switch (f) {
                    .format, .num_nulls, .num_nonnulls, .jsonb_extract_path, .jsonb_extract_path_text, .json_extract_path, .json_extract_path_text => {},
                    else => return error.UndefinedFunction,
                }
                n.integer |= FB.variadic_flag;
            }
            const T = ast.Type;
            const text_array = types.arrayType(.text).?;
            switch (f) {
                .md5 => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = context.node(args[0]).ty;
                    if (ty == .bytea) return builtinSignature(context, n, args[0..1], &[_]T{.bytea}, .text);
                    return builtinSignature(context, n, args[0..1], &[_]T{.text}, .text);
                },
                .sha224, .sha256, .sha384, .sha512 => return builtinSignature(context, n, args[0..count], &[_]T{.bytea}, .bytea),
                .encode => return builtinSignature(context, n, args[0..count], &[_]T{ .bytea, .text }, .text),
                .decode => return builtinSignature(context, n, args[0..count], &[_]T{ .text, .text }, .bytea),
                .make_interval => {
                    // Positional calls may stop early: the rest default to 0.
                    if (count > 7) return error.UndefinedFunction;
                    while (count < 7) : (count += 1) args[count] = try builtinDefault(context, f, count);
                    return builtinSignature(context, n, args[0..count], &[_]T{ .int4, .int4, .int4, .int4, .int4, .int4, .float8 }, .interval);
                },
                .format => {
                    if (count == 0) return error.UndefinedFunction;
                    const first_ty = context.node(args[0]).ty;
                    if (first_ty != .unknown and !value.castable(first_ty, .text, .implicit)) return error.UndefinedFunction;
                    args[0] = try convert(context, args[0], .text, -1, .implicit);
                    // Values print with their type's output function: the
                    // text cast but for booleans (boolout 't', not 'true').
                    if (variadic) {
                        const last = count - 1;
                        const ty = context.node(args[last]).ty;
                        if (ty == .unknown or !types.isArray(ty)) return variadicNotArray(context);
                        if (ty != types.arrayType(.boolean).?) args[last] = try convert(context, args[last], text_array, -1, .explicit);
                    } else for (args[1..count]) |*arg| {
                        const ty = context.node(arg.*).ty;
                        if (ty == .unknown) {
                            try coerce(context, arg.*, .text);
                        } else if (ty != .boolean) arg.* = try convert(context, arg.*, .text, -1, .explicit);
                    }
                    finishBuiltin(context, n, args[0..count], .text, false);
                },
                .num_nulls, .num_nonnulls => {
                    if (count == 0) return error.UndefinedFunction;
                    if (variadic) {
                        const ty = context.node(args[count - 1]).ty;
                        if (ty == .unknown or !types.isArray(ty)) return variadicNotArray(context);
                    } else for (args[0..count]) |arg| {
                        if (context.node(arg).ty == .unknown) try coerce(context, arg, .text);
                    }
                    finishBuiltin(context, n, args[0..count], .int4, false);
                },
                .quote_nullable => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = context.node(args[0]).ty;
                    if (ty != .unknown and !value.stringType(ty)) {
                        // quote_nullable(anyelement) is STABLE.
                        n.func = .builtin_stable;
                        args[0] = try convert(context, args[0], .text, -1, .explicit);
                    } else args[0] = try convert(context, args[0], .text, -1, .implicit);
                    finishBuiltin(context, n, args[0..1], .text, false);
                },
                .array_to_json => {
                    if (count != 1 and count != 2) return error.UndefinedFunction;
                    const ty = context.node(args[0]).ty;
                    if (ty == .unknown) return fail(context, error.TypeMismatch).message("could not determine polymorphic type because input has type unknown", .{}).raise();
                    if (!types.isArray(ty)) return error.UndefinedFunction;
                    if (count == 2) {
                        const flag_ty = context.node(args[1]).ty;
                        if (flag_ty != .unknown and flag_ty != .boolean) return error.UndefinedFunction;
                        args[1] = try convert(context, args[1], .boolean, -1, .implicit);
                    }
                    finishBuiltin(context, n, args[0..count], .json, true);
                },
                .json_typeof => return builtinSignature(context, n, args[0..count], &[_]T{.json}, .text),
                .json_array_length => return builtinSignature(context, n, args[0..count], &[_]T{.json}, .int4),
                .jsonb_extract_path, .jsonb_extract_path_text, .json_extract_path, .json_extract_path_text => {
                    const binary = f == .jsonb_extract_path or f == .jsonb_extract_path_text;
                    const document: T = if (binary) .jsonb else .json;
                    if (count < 2) return error.UndefinedFunction;
                    const first_ty = context.node(args[0]).ty;
                    if (first_ty != .unknown and !value.castable(first_ty, document, .implicit)) return error.UndefinedFunction;
                    args[0] = try convert(context, args[0], document, -1, .implicit);
                    if (variadic) {
                        const last = count - 1;
                        const ty = context.node(args[last]).ty;
                        if (ty != .unknown and ty != text_array and !(types.isArray(ty) and value.castable(ty, text_array, .implicit))) return error.UndefinedFunction;
                        args[last] = try convert(context, args[last], text_array, -1, .implicit);
                    } else for (args[1..count]) |*arg| {
                        const ty = context.node(arg.*).ty;
                        if (ty != .unknown and !value.castable(ty, .text, .implicit)) return error.UndefinedFunction;
                        arg.* = try convert(context, arg.*, .text, -1, .implicit);
                    }
                    const result: T = switch (f) {
                        .jsonb_extract_path => .jsonb,
                        .json_extract_path => .json,
                        else => .text,
                    };
                    finishBuiltin(context, n, args[0..count], result, true);
                },
                .random => {
                    if (count == 0) return finishBuiltin(context, n, args[0..0], .float8, true);
                    if (count != 2) return error.UndefinedFunction;
                    const left = context.node(args[0]).ty;
                    const right = context.node(args[1]).ty;
                    // random(int4, int4), random(int8, int8), random(numeric,
                    // numeric): two untyped literals match all three.
                    if (left == .unknown and right == .unknown) return error.AmbiguousFunction;
                    var target: T = .int4;
                    for ([_]T{ left, right }) |ty| switch (ty) {
                        .unknown, .int2, .int4 => {},
                        .int8 => {
                            if (target == .int4) target = .int8;
                        },
                        .numeric => target = .numeric,
                        else => return error.UndefinedFunction,
                    };
                    return builtinSignature(context, n, args[0..2], &[_]T{ target, target }, target);
                },
                .random_normal => {
                    if (count > 2) return error.UndefinedFunction;
                    while (count < 2) : (count += 1) args[count] = try builtinDefault(context, f, count);
                    return builtinSignature(context, n, args[0..2], &[_]T{ .float8, .float8 }, .float8);
                },
                .setseed => return builtinSignature(context, n, args[0..count], &[_]T{.float8}, .void),
                .gen_random_uuid => return builtinSignature(context, n, args[0..count], &[_]T{}, .uuid),
                .uuidv7 => {
                    if (count == 0) return builtinSignature(context, n, args[0..0], &[_]T{}, .uuid);
                    return builtinSignature(context, n, args[0..count], &[_]T{.interval}, .uuid);
                },
                .uuid_extract_version => return builtinSignature(context, n, args[0..count], &[_]T{.uuid}, .int2),
                .uuid_extract_timestamp => return builtinSignature(context, n, args[0..count], &[_]T{.uuid}, .timestamptz),
                .pg_sleep => return builtinSignature(context, n, args[0..count], &[_]T{.float8}, .void),
                .pg_sleep_for => return builtinSignature(context, n, args[0..count], &[_]T{.interval}, .void),
                .pg_sleep_until => return builtinSignature(context, n, args[0..count], &[_]T{.timestamptz}, .void),
                .txid_current, .txid_current_if_assigned => return builtinSignature(context, n, args[0..count], &[_]T{}, .int8),
                .pg_current_xact_id, .pg_current_xact_id_if_assigned => return builtinSignature(context, n, args[0..count], &[_]T{}, .xid8),
                _ => return error.UndefinedFunction,
            }
        }

        /// A defaulted parameter's value: 0 (int4, or float8 for
        /// make_interval's secs and random_normal's mean), random_normal's
        /// stddev 1.
        fn builtinDefault(context: *const Context, f: FB.Fn, index: usize) Error!u16 {
            const one = f == .random_normal and index == 1;
            const literal = try context.pool.add(.{ .kind = .int_literal, .integer = if (one) 1 else 0, .ty = .int4, .constant = true });
            const float = (f == .make_interval and index == 6) or f == .random_normal;
            return if (float) try convert(context, literal, .float8, -1, .implicit) else literal;
        }

        fn functionName(context: *const Context, n: *const ast.Node) ast.Func {
            const name = toName(context, n.name);
            const table = [_]struct { name: []const u8, func: ast.Func }{
                .{ .name = "now", .func = .now },
                .{ .name = "to_char", .func = .to_char },
                .{ .name = "grouping", .func = .grouping },
                .{ .name = "round", .func = .round },
                .{ .name = "abs", .func = .abs },
                .{ .name = "ceil", .func = .ceil },
                .{ .name = "ceiling", .func = .ceil },
                .{ .name = "floor", .func = .floor },
                .{ .name = "trunc", .func = .trunc },
                .{ .name = "sign", .func = .sign },
                .{ .name = "sqrt", .func = .sqrt },
                .{ .name = "transaction_timestamp", .func = .transaction_timestamp },
                .{ .name = "statement_timestamp", .func = .statement_timestamp },
                .{ .name = "clock_timestamp", .func = .clock_timestamp },
                .{ .name = "current_timestamp", .func = .current_timestamp },
                .{ .name = "current_date", .func = .current_date },
                .{ .name = "localtime", .func = .localtime },
                .{ .name = "localtimestamp", .func = .localtimestamp },
                .{ .name = "current_time", .func = .current_time },
                .{ .name = "jsonb_typeof", .func = .jsonb_typeof },
                .{ .name = "jsonb_array_length", .func = .jsonb_array_length },
                .{ .name = "nextval", .func = .nextval },
                .{ .name = "currval", .func = .currval },
                .{ .name = "setval", .func = .setval },
                .{ .name = "lastval", .func = .lastval },
                .{ .name = "lo_create", .func = .lo_create },
                .{ .name = "lo_creat", .func = .lo_creat },
                .{ .name = "lo_unlink", .func = .lo_unlink },
                .{ .name = "lo_from_bytea", .func = .lo_from_bytea },
                .{ .name = "lo_import", .func = .lo_import },
                .{ .name = "lo_export", .func = .lo_export },
                .{ .name = "lo_get", .func = .lo_get },
                .{ .name = "lo_truncate", .func = .lo_truncate },
                .{ .name = "lo_truncate64", .func = .lo_truncate64 },
                .{ .name = "current_database", .func = .current_database },
                .{ .name = "version", .func = .version },
                .{ .name = "current_schemas", .func = .current_schemas },
                .{ .name = "pg_encoding_to_char", .func = .pg_encoding_to_char },
                .{ .name = "current_schema", .func = .current_schema },
                .{ .name = "to_regtype", .func = .to_regtype },
                .{ .name = "to_regclass", .func = .to_regclass },
                .{ .name = "to_regnamespace", .func = .to_regnamespace },
                .{ .name = "to_regprocedure", .func = .to_regprocedure },
                .{ .name = "to_regproc", .func = .to_regproc },
                .{ .name = "format_type", .func = .format_type },
                .{ .name = "pg_get_expr", .func = .pg_get_expr },
                .{ .name = "pg_get_indexdef", .func = .pg_get_indexdef },
                .{ .name = "pg_get_constraintdef", .func = .pg_get_constraintdef },
                .{ .name = "pg_get_triggerdef", .func = .pg_get_triggerdef },
                .{ .name = "pg_get_ruledef", .func = .pg_get_ruledef },
                .{ .name = "pg_get_viewdef", .func = .pg_get_viewdef },
                .{ .name = "pg_get_statisticsobjdef_columns", .func = .pg_get_statisticsobjdef_columns },
                .{ .name = "pg_relation_is_publishable", .func = .pg_relation_is_publishable },
                .{ .name = "pg_get_partkeydef", .func = .pg_get_partkeydef },
                // String functions (B11).
                .{ .name = "lower", .func = .lower },               .{ .name = "casefold", .func = .casefold },               .{ .name = "upper", .func = .upper },
                .{ .name = "initcap", .func = .initcap },           .{ .name = "length", .func = .char_length },
                .{ .name = "char_length", .func = .char_length },   .{ .name = "character_length", .func = .char_length },
                .{ .name = "octet_length", .func = .octet_length }, .{ .name = "bit_length", .func = .bit_length },
                .{ .name = "substring", .func = .substring },       .{ .name = "substr", .func = .substring },
                .{ .name = "btrim", .func = .btrim },               .{ .name = "ltrim", .func = .ltrim },
                .{ .name = "rtrim", .func = .rtrim },               .{ .name = "strpos", .func = .strpos },
                .{ .name = "position", .func = .strpos },           .{ .name = "replace", .func = .replace },
                .{ .name = "left", .func = .left },                 .{ .name = "right", .func = .right },
                .{ .name = "repeat", .func = .repeat },             .{ .name = "reverse", .func = .reverse },
                .{ .name = "lpad", .func = .lpad },                 .{ .name = "rpad", .func = .rpad },
                .{ .name = "split_part", .func = .split_part },     .{ .name = "starts_with", .func = .starts_with },
                .{ .name = "ascii", .func = .ascii },               .{ .name = "chr", .func = .chr },
                .{ .name = "translate", .func = .translate },       .{ .name = "concat", .func = .concat },
                .{ .name = "concat_ws", .func = .concat_ws },       .{ .name = "overlay", .func = .overlay },
                .{ .name = "quote_ident", .func = .quote_ident },   .{ .name = "quote_literal", .func = .quote_literal },
                .{ .name = "to_hex", .func = .to_hex },
                // Mathematical functions (B11).
                .{ .name = "power", .func = .power },               .{ .name = "pow", .func = .power },
                .{ .name = "ln", .func = .ln },                     .{ .name = "log", .func = .log },
                .{ .name = "log10", .func = .log10 },               .{ .name = "exp", .func = .exp },
                .{ .name = "mod", .func = .mod },                   .{ .name = "div", .func = .div },
                .{ .name = "pi", .func = .pi },                     .{ .name = "degrees", .func = .degrees },
                .{ .name = "radians", .func = .radians },           .{ .name = "cbrt", .func = .cbrt },
                .{ .name = "sin", .func = .sin },                   .{ .name = "cos", .func = .cos },
                .{ .name = "sind", .func = .sind },                 .{ .name = "cosd", .func = .cosd },
                .{ .name = "tan", .func = .tan },                   .{ .name = "cot", .func = .cot },
                .{ .name = "asin", .func = .asin },                 .{ .name = "acos", .func = .acos },
                .{ .name = "atan", .func = .atan },                 .{ .name = "atan2", .func = .atan2 },
                .{ .name = "gcd", .func = .gcd },                   .{ .name = "lcm", .func = .lcm },
                .{ .name = "scale", .func = .scale },               .{ .name = "min_scale", .func = .min_scale },
                .{ .name = "trim_scale", .func = .trim_scale },
                .{ .name = "sinh", .func = .sinh },                 .{ .name = "cosh", .func = .cosh },
                .{ .name = "tanh", .func = .tanh },                 .{ .name = "asinh", .func = .asinh },
                .{ .name = "acosh", .func = .acosh },               .{ .name = "atanh", .func = .atanh },
                .{ .name = "tand", .func = .tand },                 .{ .name = "cotd", .func = .cotd },
                .{ .name = "asind", .func = .asind },               .{ .name = "acosd", .func = .acosd },
                .{ .name = "atand", .func = .atand },               .{ .name = "atan2d", .func = .atan2d },
                .{ .name = "factorial", .func = .factorial },
                // Date/time functions (B11).
                .{ .name = "extract", .func = .extract },           .{ .name = "date_part", .func = .date_part },
                .{ .name = "date_trunc", .func = .date_trunc },     .{ .name = "age", .func = .age },
                .{ .name = "date_bin", .func = .date_bin },
                .{ .name = "overlaps", .func = .overlaps },
                .{ .name = "justify_days", .func = .justify_days }, .{ .name = "justify_hours", .func = .justify_hours },
                .{ .name = "justify_interval", .func = .justify_interval }, .{ .name = "make_date", .func = .make_date },
                .{ .name = "make_timestamp", .func = .make_timestamp }, .{ .name = "isfinite", .func = .isfinite },
                // Formatting input functions (B11).
                .{ .name = "to_date", .func = .to_date },           .{ .name = "to_number", .func = .to_number },
                .{ .name = "to_timestamp", .func = .to_timestamp },
                // Unicode normalization (B11); NORMALIZE(...) is also SQL syntax.
                .{ .name = "normalize", .func = .normalize },       .{ .name = "is_normalized", .func = .is_normalized },
                // Array functions (B11 advanced types).
                .{ .name = "array_length", .func = .array_length }, .{ .name = "cardinality", .func = .cardinality },
                .{ .name = "array_ndims", .func = .array_ndims },   .{ .name = "array_dims", .func = .array_dims },
                .{ .name = "array_lower", .func = .array_lower },   .{ .name = "array_upper", .func = .array_upper },
                .{ .name = "array_append", .func = .array_append }, .{ .name = "array_prepend", .func = .array_prepend },
                .{ .name = "array_remove", .func = .array_remove },
                .{ .name = "array_cat", .func = .array_cat },       .{ .name = "array_to_string", .func = .array_to_string },
                .{ .name = "array_position", .func = .array_position }, .{ .name = "array_positions", .func = .array_positions },
                .{ .name = "array_replace", .func = .array_replace }, .{ .name = "trim_array", .func = .trim_array },
                .{ .name = "array_fill", .func = .array_fill },     .{ .name = "array_reverse", .func = .array_reverse },
                .{ .name = "array_sort", .func = .array_sort },     .{ .name = "array_sample", .func = .array_sample },
                .{ .name = "array_shuffle", .func = .array_shuffle }, .{ .name = "string_to_array", .func = .string_to_array },
                .{ .name = "width_bucket", .func = .array_width_bucket },
                // Range constructors and functions (B11 advanced types).
                .{ .name = "int4range", .func = .range_constructor }, .{ .name = "int8range", .func = .range_constructor },
                .{ .name = "numrange", .func = .range_constructor }, .{ .name = "daterange", .func = .range_constructor },
                .{ .name = "tsrange", .func = .range_constructor }, .{ .name = "tstzrange", .func = .range_constructor },
                .{ .name = "isempty", .func = .isempty },           .{ .name = "lower_inc", .func = .lower_inc },
                .{ .name = "upper_inc", .func = .upper_inc },       .{ .name = "lower_inf", .func = .lower_inf },
                .{ .name = "upper_inf", .func = .upper_inf },
                // Network address functions (B11 advanced types).
                .{ .name = "host", .func = .inet_host },            .{ .name = "masklen", .func = .masklen },
                .{ .name = "family", .func = .inet_family },        .{ .name = "network", .func = .inet_network },
                .{ .name = "broadcast", .func = .broadcast },       .{ .name = "netmask", .func = .netmask },
                // Network and macaddr8 functions (B11 wave 4).
                .{ .name = "abbrev", .func = .inet_abbrev },        .{ .name = "set_masklen", .func = .set_masklen },
                .{ .name = "hostmask", .func = .hostmask },         .{ .name = "inet_merge", .func = .inet_merge },
                .{ .name = "inet_same_family", .func = .inet_same_family }, .{ .name = "macaddr8_set7bit", .func = .macaddr8_set7bit },
                .{ .name = "macaddr8", .func = .to_macaddr8 },      .{ .name = "macaddr", .func = .to_macaddr },
                // Geometric functions over lseg/line/path/polygon/circle (B11 wave 4).
                .{ .name = "npoints", .func = .geo_call },          .{ .name = "radius", .func = .geo_call },
                .{ .name = "diameter", .func = .geo_call },         .{ .name = "isclosed", .func = .geo_call },
                .{ .name = "isopen", .func = .geo_call },           .{ .name = "pclose", .func = .geo_call },
                .{ .name = "popen", .func = .geo_call },            .{ .name = "slope", .func = .geo_call },
                .{ .name = "diagonal", .func = .geo_call },         .{ .name = "bound_box", .func = .geo_call },
                .{ .name = "circle", .func = .geo_call },           .{ .name = "line", .func = .geo_call },
                .{ .name = "lseg", .func = .geo_call },             .{ .name = "path", .func = .geo_call },
                .{ .name = "polygon", .func = .geo_call },          .{ .name = "ishorizontal", .func = .geo_call },
                .{ .name = "isvertical", .func = .geo_call },       .{ .name = "isparallel", .func = .geo_call },
                .{ .name = "isperp", .func = .geo_call },           .{ .name = "pt_contained_circle", .func = .geo_call },
                .{ .name = "pt_contained_poly", .func = .geo_call },
                // Multiranges (B11 wave 4).
                .{ .name = "int4multirange", .func = .multirange_constructor },
                .{ .name = "int8multirange", .func = .multirange_constructor },
                .{ .name = "nummultirange", .func = .multirange_constructor },
                .{ .name = "datemultirange", .func = .multirange_constructor },
                .{ .name = "tsmultirange", .func = .multirange_constructor },
                .{ .name = "tstzmultirange", .func = .multirange_constructor },
                .{ .name = "multirange", .func = .multirange_of },   .{ .name = "range_merge", .func = .range_merge },
                // SQL/XML publishing called by name (B11 wave 4).
                .{ .name = "xmlconcat", .func = .xmlconcat },       .{ .name = "xmlcomment", .func = .xmlcomment },
                .{ .name = "xmltext", .func = .xmlcomment },
                // Geometric functions (B11 advanced types).
                .{ .name = "point", .func = .point_constructor },   .{ .name = "box", .func = .box_constructor },
                .{ .name = "area", .func = .area },                 .{ .name = "center", .func = .center },
                .{ .name = "width", .func = .width },               .{ .name = "height", .func = .height },
                // SQL/XML XPath and table mapping (B11 wave 5 xml lane).
                .{ .name = "xpath", .func = .xml_call },             .{ .name = "xpath_exists", .func = .xml_call },
                .{ .name = "table_to_xml", .func = .xml_call },      .{ .name = "query_to_xml", .func = .xml_call },
                .{ .name = "cursor_to_xml", .func = .xml_call },     .{ .name = "table_to_xmlschema", .func = .xml_call },
                .{ .name = "query_to_xmlschema", .func = .xml_call }, .{ .name = "cursor_to_xmlschema", .func = .xml_call },
                .{ .name = "table_to_xml_and_xmlschema", .func = .xml_call }, .{ .name = "query_to_xml_and_xmlschema", .func = .xml_call },
                .{ .name = "schema_to_xml", .func = .xml_call },     .{ .name = "schema_to_xmlschema", .func = .xml_call },
                .{ .name = "schema_to_xml_and_xmlschema", .func = .xml_call }, .{ .name = "database_to_xml", .func = .xml_call },
                .{ .name = "database_to_xmlschema", .func = .xml_call }, .{ .name = "database_to_xml_and_xmlschema", .func = .xml_call },
                // XML predicates (B11 advanced types).
                .{ .name = "xml_is_well_formed", .func = .xml_is_well_formed },
                .{ .name = "xml_is_well_formed_document", .func = .xml_is_well_formed_document },
                .{ .name = "xml_is_well_formed_content", .func = .xml_is_well_formed_content },
                // Session functions (tx-session lane).
                .{ .name = "current_setting", .func = .current_setting },
                .{ .name = "set_config", .func = .set_config },
                .{ .name = "pg_try_advisory_lock", .func = .pg_try_advisory_lock },
                .{ .name = "pg_try_advisory_lock_shared", .func = .pg_try_advisory_lock_shared },
                .{ .name = "pg_try_advisory_xact_lock", .func = .pg_try_advisory_xact_lock },
                .{ .name = "pg_try_advisory_xact_lock_shared", .func = .pg_try_advisory_xact_lock_shared },
                .{ .name = "pg_advisory_unlock", .func = .pg_advisory_unlock },
                .{ .name = "pg_advisory_unlock_shared", .func = .pg_advisory_unlock_shared },
                .{ .name = "pg_backend_pid", .func = .pg_backend_pid },
                // Access privilege inquiry (privileges lane, B11 wave 5).
                .{ .name = "has_table_privilege", .func = .has_table_privilege },
                .{ .name = "has_column_privilege", .func = .has_column_privilege },
                .{ .name = "has_any_column_privilege", .func = .has_any_column_privilege },
                .{ .name = "has_schema_privilege", .func = .has_schema_privilege },
                .{ .name = "has_sequence_privilege", .func = .has_sequence_privilege },
                .{ .name = "has_type_privilege", .func = .has_type_privilege },
                .{ .name = "pg_has_role", .func = .pg_has_role },
                .{ .name = "has_database_privilege", .func = .has_database_privilege },
                .{ .name = "has_function_privilege", .func = .has_function_privilege },
                .{ .name = "has_language_privilege", .func = .has_language_privilege },
                .{ .name = "has_foreign_data_wrapper_privilege", .func = .has_foreign_data_wrapper_privilege },
                .{ .name = "has_server_privilege", .func = .has_server_privilege },
                .{ .name = "has_tablespace_privilege", .func = .has_tablespace_privilege },
                .{ .name = "has_parameter_privilege", .func = .has_parameter_privilege },
                .{ .name = "has_largeobject_privilege", .func = .has_largeobject_privilege },
                .{ .name = "pg_is_in_recovery", .func = .pg_is_in_recovery },
                .{ .name = "pg_my_temp_schema", .func = .pg_my_temp_schema },
                .{ .name = "pg_is_other_temp_schema", .func = .pg_is_other_temp_schema },
                // void-returning session functions (B11 wave-4 types-ext).
                .{ .name = "pg_notify", .func = .pg_notify },
                .{ .name = "pg_advisory_lock", .func = .pg_advisory_lock },
                .{ .name = "pg_advisory_lock_shared", .func = .pg_advisory_lock_shared },
                .{ .name = "pg_advisory_xact_lock", .func = .pg_advisory_xact_lock },
                .{ .name = "pg_advisory_xact_lock_shared", .func = .pg_advisory_xact_lock_shared },
                .{ .name = "pg_advisory_unlock_all", .func = .pg_advisory_unlock_all },
                // JSONB and SQL/JSON path functions (B11 json-agg lane).
                .{ .name = "jsonb_set", .func = .jsonb_set },       .{ .name = "jsonb_set_lax", .func = .jsonb_set_lax },
                .{ .name = "jsonb_insert", .func = .jsonb_insert }, .{ .name = "jsonb_delete_path", .func = .jsonb_delete_path },
                .{ .name = "jsonb_strip_nulls", .func = .jsonb_strip_nulls }, .{ .name = "jsonb_pretty", .func = .jsonb_pretty },
                .{ .name = "to_json", .func = .to_json },           .{ .name = "to_jsonb", .func = .to_jsonb },
                .{ .name = "row_to_json", .func = .row_to_json },
                .{ .name = "json_build_object", .func = .json_build_object },
                .{ .name = "jsonb_build_object", .func = .jsonb_build_object },
                .{ .name = "json_build_array", .func = .json_build_array },
                .{ .name = "jsonb_build_array", .func = .jsonb_build_array },
                .{ .name = "jsonb_path_exists", .func = .jsonb_path_exists }, .{ .name = "jsonb_path_match", .func = .jsonb_path_match },
                .{ .name = "jsonb_path_query_array", .func = .jsonb_path_query_array }, .{ .name = "jsonb_path_query_first", .func = .jsonb_path_query_first },
                // The *_tz variants differ only in datetime comparisons (wave 4).
                .{ .name = "jsonb_path_query", .func = .jsonb_path_query },       .{ .name = "jsonb_path_query_tz", .func = .jsonb_path_query },
                .{ .name = "jsonb_path_exists_tz", .func = .jsonb_path_exists },  .{ .name = "jsonb_path_match_tz", .func = .jsonb_path_match },
                .{ .name = "jsonb_path_query_array_tz", .func = .jsonb_path_query_array }, .{ .name = "jsonb_path_query_first_tz", .func = .jsonb_path_query_first },
                .{ .name = "jsonb_exists_any", .func = .jsonb_exists_any }, .{ .name = "jsonb_exists_all", .func = .jsonb_exists_all },
                // Comments (B11 wave 3).
                .{ .name = "obj_description", .func = .obj_description },
                .{ .name = "col_description", .func = .col_description },
                .{ .name = "shobj_description", .func = .shobj_description },
                .{ .name = "pg_get_userbyid", .func = .pg_get_userbyid },
                .{ .name = "pg_get_function_arguments", .func = .pg_get_function_arguments },
                .{ .name = "pg_get_functiondef", .func = .pg_get_functiondef },
                .{ .name = "pg_get_function_identity_arguments", .func = .pg_get_function_identity_arguments },
                .{ .name = "pg_get_function_result", .func = .pg_get_function_result },
                .{ .name = "pg_get_function_sqlbody", .func = .pg_get_function_sqlbody },
                .{ .name = "pg_tablespace_location", .func = .pg_tablespace_location },
                // Regular expressions (B11 text lane; positional functions:
                // wave 4 text-json lane).
                .{ .name = "regexp_like", .func = .regexp_like },
                .{ .name = "regexp_match", .func = .regexp_match },
                .{ .name = "regexp_matches", .func = .regexp_matches },
                .{ .name = "regexp_replace", .func = .regexp_replace },
                .{ .name = "regexp_split_to_array", .func = .regexp_split_to_array },
                .{ .name = "regexp_split_to_table", .func = .regexp_split_to_table },
                .{ .name = "regexp_count", .func = .regexp_count },
                .{ .name = "regexp_instr", .func = .regexp_instr },
                .{ .name = "regexp_substr", .func = .regexp_substr },
                // Full text search (B11 text lane).
                .{ .name = "to_tsvector", .func = .to_tsvector },
                .{ .name = "to_tsquery", .func = .to_tsquery },
                .{ .name = "plainto_tsquery", .func = .plainto_tsquery },
                .{ .name = "phraseto_tsquery", .func = .phraseto_tsquery },
                .{ .name = "strip", .func = .ts_strip },           .{ .name = "setweight", .func = .ts_setweight },
                .{ .name = "tsvector_to_array", .func = .tsvector_to_array }, .{ .name = "array_to_tsvector", .func = .array_to_tsvector },
                .{ .name = "ts_delete", .func = .ts_delete },       .{ .name = "ts_filter", .func = .ts_filter },
                .{ .name = "numnode", .func = .ts_numnode },
                .{ .name = "querytree", .func = .ts_querytree },
                .{ .name = "similar_to_escape", .func = .similar_to_escape },
                // Discovery functions (B11 text lane).
                .{ .name = "pg_typeof", .func = .pg_typeof },
                .{ .name = "pg_collation_for", .func = .pg_collation_for },
                .{ .name = "pg_get_serial_sequence", .func = .pg_get_serial_sequence },
                .{ .name = "pg_table_is_visible", .func = .pg_table_is_visible },
                .{ .name = "pg_function_is_visible", .func = .pg_function_is_visible },
                .{ .name = "pg_type_is_visible", .func = .pg_type_is_visible },
                .{ .name = "acldefault", .func = .acldefault },
            };
            for (table) |entry| if (types.same(name.slice(), entry.name)) return entry.func;
            return .none;
        }

        fn isJsonConstructorName(context: *const Context, n: *const ast.Node) bool {
            const name = toName(context, n.name).slice();
            return types.same(name, "json_arrayagg") or types.same(name, "json_objectagg");
        }

        fn jsonAggregate(kind: ast.Agg) bool {
            return kind == .json_agg or kind == .jsonb_agg or kind == .json_object_agg or kind == .jsonb_object_agg;
        }

        /// The strict / unique variant bits of a JSON aggregate call by name
        /// (json_agg_strict, json_object_agg_unique_strict, ...), or the
        /// flags JSON_ARRAYAGG / JSON_OBJECTAGG were parsed with.
        fn jsonAggregateVariant(context: *const Context, n: *const ast.Node) u8 {
            const name = toName(context, n.name).slice();
            if (types.same(name, "json_arrayagg") or types.same(name, "json_objectagg")) return @intCast(n.integer & 3);
            var variant: u8 = 0;
            if (name.len > 7 and types.same(name[name.len - 7 ..], "_strict")) variant |= 1;
            if (std.mem.indexOf(u8, name, "_unique") != null) variant |= 2;
            return variant;
        }

        fn aggregateKind(context: *const Context, n: *const ast.Node) ast.Agg {
            const name = toName(context, n.name);
            if (context.dialect == .postgres) {
                const jsonb_result = n.integer & 4 != 0;
                if (types.same(name.slice(), "json_arrayagg")) return if (jsonb_result) .jsonb_agg else .json_agg;
                if (types.same(name.slice(), "json_objectagg")) return if (jsonb_result) .jsonb_object_agg else .json_object_agg;
            }
            const table = [_]struct { name: []const u8, agg: ast.Agg }{
                .{ .name = "count", .agg = .count },
                .{ .name = "sum", .agg = .sum },
                .{ .name = "avg", .agg = .avg },
                .{ .name = "min", .agg = .min },
                .{ .name = "max", .agg = .max },
                .{ .name = "bool_and", .agg = .bool_and },
                .{ .name = "every", .agg = .bool_and },
                .{ .name = "bool_or", .agg = .bool_or },
                // B11 statistical and bitwise aggregates.
                .{ .name = "stddev", .agg = .stddev_samp },        .{ .name = "stddev_samp", .agg = .stddev_samp },
                .{ .name = "stddev_pop", .agg = .stddev_pop },      .{ .name = "variance", .agg = .var_samp },
                .{ .name = "var_samp", .agg = .var_samp },          .{ .name = "var_pop", .agg = .var_pop },
                .{ .name = "corr", .agg = .corr },                  .{ .name = "covar_pop", .agg = .covar_pop },
                .{ .name = "covar_samp", .agg = .covar_samp },      .{ .name = "regr_count", .agg = .regr_count },
                .{ .name = "regr_sxx", .agg = .regr_sxx },          .{ .name = "regr_syy", .agg = .regr_syy },
                .{ .name = "regr_sxy", .agg = .regr_sxy },          .{ .name = "regr_avgx", .agg = .regr_avgx },
                .{ .name = "regr_avgy", .agg = .regr_avgy },        .{ .name = "regr_slope", .agg = .regr_slope },
                .{ .name = "regr_intercept", .agg = .regr_intercept }, .{ .name = "regr_r2", .agg = .regr_r2 },
                .{ .name = "bit_and", .agg = .bit_and },            .{ .name = "bit_or", .agg = .bit_or },
                .{ .name = "bit_xor", .agg = .bit_xor },
                // B11 json-agg lane: collection, JSON and ordered-set aggregates.
                .{ .name = "array_agg", .agg = .array_agg },        .{ .name = "string_agg", .agg = .string_agg },
                .{ .name = "range_agg", .agg = .range_agg },        .{ .name = "range_intersect_agg", .agg = .range_intersect_agg },
                .{ .name = "xmlagg", .agg = .xmlagg },
                .{ .name = "any_value", .agg = .any_value },
                .{ .name = "json_agg", .agg = .json_agg },          .{ .name = "jsonb_agg", .agg = .jsonb_agg },
                .{ .name = "json_object_agg", .agg = .json_object_agg }, .{ .name = "jsonb_object_agg", .agg = .jsonb_object_agg },
                // The strict and unique variants (wave 4 text-json).
                .{ .name = "json_agg_strict", .agg = .json_agg },   .{ .name = "jsonb_agg_strict", .agg = .jsonb_agg },
                .{ .name = "json_object_agg_strict", .agg = .json_object_agg }, .{ .name = "jsonb_object_agg_strict", .agg = .jsonb_object_agg },
                .{ .name = "json_object_agg_unique", .agg = .json_object_agg }, .{ .name = "jsonb_object_agg_unique", .agg = .jsonb_object_agg },
                .{ .name = "json_object_agg_unique_strict", .agg = .json_object_agg }, .{ .name = "jsonb_object_agg_unique_strict", .agg = .jsonb_object_agg },
                .{ .name = "percentile_cont", .agg = .percentile_cont }, .{ .name = "percentile_disc", .agg = .percentile_disc },
                .{ .name = "mode", .agg = .mode },
            };
            for (table) |entry| if (types.same(name.slice(), entry.name)) return entry.agg;
            return .none;
        }

        /// Collection and JSON aggregates (B11 json-agg lane, after
        /// pg_aggregate): array_agg(anynonarray | anyarray), string_agg(text,
        /// text | bytea, bytea), json[b]_agg(anyelement), json[b]_object_agg
        /// ("any", "any"). Polymorphic arguments reject untyped literals
        /// (42804); "any" ones read them as text. Returns the result type;
        /// the typed arguments stay `next`-linked from n.b.
        fn typeCollectAggregate(context: *const Context, inner: *const Scope, n: *ast.Node, kind: ast.Agg) Error!ast.Type {
            if (n.star) return error.UndefinedFunction;
            var args: [2]u16 = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                if (count == 2) return error.UndefinedFunction;
                try typeExpr(context, inner, item);
                args[count] = item;
                count += 1;
            }
            const wanted: usize = switch (kind) {
                .string_agg, .json_object_agg, .jsonb_object_agg => 2,
                else => 1,
            };
            if (count != wanted) return error.UndefinedFunction;
            const first = context.node(args[0]).ty;
            switch (kind) {
                .array_agg => {
                    if (first == .unknown) return error.TypeMismatch;
                    if (types.isArray(first)) return first;
                    return types.arrayType(first) orelse error.UndefinedFunction;
                },
                // range_agg(anyrange | anymultirange) -> anymultirange;
                // range_intersect_agg keeps its input type (B11 wave 4).
                .xmlagg => {
                    if (first == .unknown) try coerce(context, args[0], .xml);
                    if (context.node(args[0]).ty != .xml) return error.UndefinedFunction;
                    return .xml;
                },
                .range_agg, .range_intersect_agg => {
                    if (first == .unknown) return error.TypeMismatch;
                    if (multirange_module.isMultirange(first)) return first;
                    if (!types.isRange(first)) return error.UndefinedFunction;
                    return if (kind == .range_agg) multirangeOfType(first).? else first;
                },
                .json_agg, .jsonb_agg => {
                    if (first == .unknown) return error.TypeMismatch;
                    return if (kind == .json_agg) .json else .jsonb;
                },
                .json_object_agg, .jsonb_object_agg => {
                    for (args[0..2]) |arg| if (context.node(arg).ty == .unknown) try coerce(context, arg, .text);
                    return if (kind == .json_object_agg) .json else .jsonb;
                },
                .string_agg => {
                    const second = context.node(args[1]).ty;
                    const binary = (first == .bytea or second == .bytea) and (first == .bytea or first == .unknown) and (second == .bytea or second == .unknown);
                    const target: ast.Type = if (binary) .bytea else .text;
                    for (args[0..2]) |arg| {
                        const ty = context.node(arg).ty;
                        if (ty != .unknown and !value.castable(ty, target, .implicit)) return error.UndefinedFunction;
                    }
                    const value_arg = try convert(context, args[0], target, -1, .implicit);
                    const delimiter = try convert(context, args[1], target, -1, .implicit);
                    context.node(value_arg).next = delimiter;
                    context.node(delimiter).next = none;
                    n.b = value_arg;
                    return target;
                },
                else => return error.UndefinedFunction,
            }
        }

        /// The ORDER BY keys of aggregate call `n` (B11): typed in the input
        /// scope (untyped literals as text) and appended after the
        /// `value_count` typed arguments listed from n.b into one
        /// aggregate_input node, which becomes n.b. With DISTINCT, every key
        /// must be one of the arguments (42P10).
        fn aggregateInput(context: *const Context, inner: *const Scope, n: *ast.Node, value_count: usize) Error!void {
            var layout: ast.AggregateInput = .{ .values = value_count };
            var tail: u16 = none;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) tail = item;
            if (n.order != none) {
                const spec = &context.pool.windows[n.order];
                if (spec.order_count > 24) return error.ColumnCapacity;
                layout.keys = spec.order_count;
                for (spec.order[0..spec.order_count], 0..) |*key, index| {
                    try typeExpr(context, inner, key.expr);
                    if (context.node(key.expr).ty == .unknown) try coerce(context, key.expr, .text);
                    try orderableType(context.node(key.expr).ty);
                    try keyCollation(context, key.expr, true);
                    if (n.distinct) {
                        var found = false;
                        var value_item = n.b;
                        for (0..value_count) |_| {
                            if (value_item == none) break;
                            if (sameExpr(context, value_item, key.expr)) found = true;
                            value_item = context.node(value_item).next;
                        }
                        if (!found) return error.InvalidColumnReference;
                    }
                    const bit = @as(u64, 1) << @intCast(index);
                    if (key.descending) layout.descending |= bit;
                    if (key.nulls_first orelse (config.nulls_first_ascending != key.descending)) layout.nulls_first |= bit;
                    context.node(key.expr).next = none;
                    if (tail == none) n.b = key.expr else context.node(tail).next = key.expr;
                    tail = key.expr;
                }
            }
            try linkAggregateInput(context, n, layout);
        }

        /// Wraps the `next`-linked members from n.b in an aggregate_input
        /// node with `layout`; it becomes n.b.
        fn linkAggregateInput(context: *const Context, n: *ast.Node, layout: ast.AggregateInput) Error!void {
            // The layout's fields hold at most 31 values and 24 keys.
            if (layout.values > 31 or layout.keys > 24) return error.StatementTooComplex;
            const input = try context.pool.add(.{ .kind = .function, .func = .aggregate_input, .b = n.b, .ty = .text, .name = n.name, .integer = layout.encode() });
            var item = n.b;
            while (item != none) : (item = context.node(item).next) try context.pool.raise(input, item);
            context.node(input).constant = false;
            n.b = input;
        }

        fn orderedSetName(context: *const Context, n: *const ast.Node) ast.Agg {
            const name = toName(context, n.name);
            const table = [_]struct { name: []const u8, agg: ast.Agg }{
                .{ .name = "percentile_cont", .agg = .percentile_cont }, .{ .name = "percentile_disc", .agg = .percentile_disc },
                .{ .name = "mode", .agg = .mode },                       .{ .name = "rank", .agg = .hypothetical_rank },
                .{ .name = "dense_rank", .agg = .hypothetical_dense_rank }, .{ .name = "percent_rank", .agg = .hypothetical_percent_rank },
                .{ .name = "cume_dist", .agg = .hypothetical_cume_dist },
            };
            for (table) |entry| if (types.same(name.slice(), entry.name)) return entry.agg;
            return .none;
        }

        /// `f(direct...) WITHIN GROUP (ORDER BY key...)` (B11, after
        /// orderedsetaggs.c): percentile_cont(float8) over float8 or interval
        /// keys, percentile_disc(float8) and mode() over any sortable key,
        /// and the hypothetical-set rank/dense_rank/percent_rank/cume_dist
        /// whose direct arguments pair with the keys (common types). Direct
        /// arguments are evaluated once per group; groupify checks that
        /// they read grouped columns only (42803). OVER is 0A000.
        fn typeOrderedSet(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            if (n.window != none) return error.UnsupportedStatement;
            const kind = orderedSetName(context, n);
            if (kind == .none) return if (aggregateKind(context, n) != .none) error.WrongObjectType else error.UndefinedFunction;
            if (!scope.aggregates) return error.GroupingError;
            var inner = scope.*;
            inner.aggregates = false;
            inner.windows = false;
            inner.window_error = if (scope.inside_window) error.WindowingError else error.GroupingError;
            const spec = &context.pool.windows[n.order];
            if (spec.order_count > 24) return error.ColumnCapacity;
            var direct: [24]u16 = undefined;
            var direct_count: usize = 0;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                if (direct_count == direct.len) return error.ColumnCapacity;
                try typeExpr(context, &inner, item);
                direct[direct_count] = item;
                direct_count += 1;
            }
            const hypothetical = @intFromEnum(kind) >= @intFromEnum(ast.Agg.hypothetical_rank);
            if (hypothetical) {
                if (direct_count != spec.order_count) return error.UndefinedFunction;
            } else {
                if (spec.order_count != 1) return error.UndefinedFunction;
                if (direct_count != @as(usize, if (kind == .mode) 0 else 1)) return error.UndefinedFunction;
            }
            for (spec.order[0..spec.order_count]) |*key| try typeExpr(context, &inner, key.expr);
            var result: ast.Type = .unknown;
            if (hypothetical) {
                for (spec.order[0..spec.order_count], direct[0..direct_count]) |*key, *arg| {
                    var target: ast.Type = .unknown;
                    try unifyInto(&target, context.node(arg.*).ty);
                    try unifyInto(&target, context.node(key.expr).ty);
                    if (target == .unknown) target = .text;
                    try sortableType(target);
                    arg.* = try convert(context, arg.*, target, -1, .implicit);
                    key.expr = try convert(context, key.expr, target, -1, .implicit);
                }
                result = if (kind == .hypothetical_rank or kind == .hypothetical_dense_rank) .int8 else .float8;
            } else {
                const key = &spec.order[0];
                const key_ty = context.node(key.expr).ty;
                switch (kind) {
                    .percentile_cont => {
                        // float8 and interval candidates: an untyped key is ambiguous.
                        if (key_ty == .unknown) return error.AmbiguousFunction;
                        const target: ast.Type = if (key_ty == .interval) .interval else .float8;
                        if (target == .float8 and !value.castable(key_ty, .float8, .implicit)) return error.UndefinedFunction;
                        key.expr = try convert(context, key.expr, target, -1, .implicit);
                        result = target;
                    },
                    .percentile_disc, .mode => {
                        if (key_ty == .unknown) return error.TypeMismatch;
                        try orderableType(key_ty);
                        result = key_ty;
                    },
                    else => return error.UndefinedFunction,
                }
                if (kind != .mode) {
                    const ty = context.node(direct[0]).ty;
                    if (ty != .unknown and !value.castable(ty, .float8, .implicit)) return error.UndefinedFunction;
                    direct[0] = try convert(context, direct[0], .float8, -1, .implicit);
                }
            }
            // Relink the direct arguments (casts may have replaced them),
            // then the already typed keys.
            n.b = none;
            var tail: u16 = none;
            for (direct[0..direct_count]) |arg| {
                context.node(arg).next = none;
                if (tail == none) n.b = arg else context.node(tail).next = arg;
                tail = arg;
            }
            var layout: ast.AggregateInput = .{ .values = direct_count, .keys = spec.order_count };
            for (spec.order[0..spec.order_count], 0..) |*key, index| {
                const bit = @as(u64, 1) << @intCast(index);
                if (key.descending) layout.descending |= bit;
                if (key.nulls_first orelse (config.nulls_first_ascending != key.descending)) layout.nulls_first |= bit;
                context.node(key.expr).next = none;
                if (tail == none) n.b = key.expr else context.node(tail).next = key.expr;
                tail = key.expr;
            }
            try linkAggregateInput(context, n, layout);
            if (n.c != none) {
                inner.window_error = error.WindowingError;
                try typeExpr(context, &inner, n.c);
                try booleanArgument(context, n.c);
            }
            n.kind = .aggregate;
            n.agg = kind;
            n.a = n.b;
            n.b = none;
            n.ty = result;
            n.typmod = -1;
            n.constant = false;
            if (scope.saw_aggregate) |flag| flag.* = true;
        }

        /// Types an aggregate call (PostgreSQL result types: COUNT int8,
        /// SUM(int2/int4) int8, SUM(int8)/AVG(integers) numeric, AVG(float)
        /// float8). Its argument and FILTER see the input rows and cannot
        /// contain aggregates (42803).
        fn typeAggregate(context: *const Context, scope: *const Scope, n: *ast.Node, kind_in: ast.Agg) Error!void {
            if (!scope.aggregates) return error.GroupingError;
            var inner = scope.*;
            inner.aggregates = false;
            inner.windows = false;
            inner.window_error=if(scope.inside_window) error.WindowingError else error.GroupingError;
            var kind = kind_in;
            // WITHIN GROUP is required for an ordered-set aggregate (42809).
            if (ast.orderedSetAggregate(kind)) return error.WrongObjectType;
            if (ast.collectingAggregate(kind)) {
                const variant: i64 = if (jsonAggregate(kind)) jsonAggregateVariant(context, n) else 0;
                // JSON_ARRAYAGG / JSON_OBJECTAGG RETURNING a string type or
                // bytea: the json result coerced like an assignment (22001
                // beyond a length); other types have no cast from json.
                var returning_ty: ast.Type = .unknown;
                var returning_typmod: i32 = -1;
                if (jsonAggregate(kind) and n.integer & 8 != 0 and isJsonConstructorName(context, n)) {
                    returning_ty = n.cast_type;
                    returning_typmod = n.typmod;
                    switch (returning_ty) {
                        .text, .varchar, .bpchar, .bytea => {},
                        else => return error.CannotCoerce,
                    }
                }
                const result = try typeCollectAggregate(context, &inner, n, kind);
                const input_typmod = if (n.b != none) outputTypmod(context, n.b) else -1;
                n.integer = variant;
                try aggregateInput(context, &inner, n, if (kind == .string_agg or kind == .json_object_agg or kind == .jsonb_object_agg) 2 else 1);
                if (n.c != none) {
                    inner.window_error = error.WindowingError;
                    try typeExpr(context, &inner, n.c);
                    try booleanArgument(context, n.c);
                }
                n.kind = .aggregate;
                n.agg = kind;
                n.a = n.b;
                n.b = none;
                n.ty = if (returning_ty != .unknown) returning_ty else result;
                n.typmod = returning_typmod;
                // array_agg(composite): an array of that type (records lane).
                if (returning_ty == .unknown and types.recordArray(result)) n.typmod = input_typmod;
                n.constant = false;
                if (scope.saw_aggregate) |flag| flag.* = true;
                return;
            }
            if (n.star) {
                if (kind != .count or n.distinct or n.order != none) return error.Syntax;
                kind = .count_star;
            } else if (ast.pairAggregate(kind)) {
                try typePairAggregate(context, &inner, n);
            } else if (n.b == none or context.node(n.b).next != none) return error.UndefinedFunction;
            const arg = n.b;
            var arg_ty: ast.Type = .unknown;
            if (arg != none) {
                try typeExpr(context, &inner, arg);
                arg_ty = context.node(arg).ty;
                if (arg_ty == .unknown) switch (kind) {
                    .count, .min, .max => try coerce(context, arg, .text),
                    // anyelement cannot be resolved from unknown (42804).
                    .any_value => return error.TypeMismatch,
                    .bool_and, .bool_or => try coerce(context, arg, .boolean),
                    // Every overload is numeric: float8 is preferred.
                    .stddev_pop, .stddev_samp, .var_pop, .var_samp => try coerce(context, arg, .float8),
                    else => return error.AmbiguousFunction,
                };
                arg_ty = context.node(arg).ty;
                // DISTINCT sorts its argument: a conflict is 42P21.
                if (n.distinct) try keyCollation(context, arg, false);
            }
            if (n.c != none) {
                inner.window_error=error.WindowingError;
                try typeExpr(context, &inner, n.c);
                try booleanArgument(context, n.c);
            }
            const result=try aggregateType(context,n,kind,arg,arg_ty);
            // ORDER BY inside an ordinary aggregate (B11): its inputs are
            // sorted before the transition runs (Exec.collectAggregate).
            if (n.order != none) try aggregateInput(context, &inner, n, 1);
            n.kind = .aggregate;
            n.agg = kind;
            n.a = n.b;
            n.b = none;
            n.ty = result;
            n.typmod = if (kind == .sum and arg_ty == .mysql_bigint_unsigned) ast.mysql_unsigned_sum_typmod else if (result == .record or types.recordArray(result)) context.node(n.a).typmod else if (types.enumType(result))
                // min / max of an enum (or its array) keep its type (domains lane).
                outputTypmod(context, n.a)
            else -1;
            n.constant = false;
            if (scope.saw_aggregate) |flag| flag.* = true;
        }

        /// corr/covar/regr_*(Y, X): both float8 (implicit numeric casts),
        /// wrapped in one aggregate_pair input; DISTINCT pairs are not provided.
        fn typePairAggregate(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            const y = n.b;
            if (y == none) return error.UndefinedFunction;
            const x = context.node(y).next;
            if (x == none or context.node(x).next != none) return error.UndefinedFunction;
            if (n.distinct) return error.UnsupportedStatement;
            context.node(y).next = none;
            var operands = [2]u16{ y, x };
            for (&operands) |*operand| {
                try typeExpr(context, scope, operand.*);
                const ty = context.node(operand.*).ty;
                if (ty != .unknown and !value.numericCategory(ty)) return error.UndefinedFunction;
                operand.* = try convert(context, operand.*, .float8, -1, .implicit);
            }
            context.node(operands[0]).next = operands[1];
            context.node(operands[1]).next = none;
            n.b = try context.pool.add(.{ .kind = .function, .func = .aggregate_pair, .b = operands[0], .ty = .text, .name = n.name });
            try context.pool.raise(n.b, operands[1]);
        }

        fn aggregateType(context:*const Context,n:*ast.Node,kind:ast.Agg,arg:u16,arg_ty:ast.Type) Error!ast.Type {
            return switch (kind) {
                .count, .count_star => .int8,
                .sum => switch (arg_ty) {
                    .int2, .int4 => .int8,
                    .int8, .numeric => .numeric,
                    .float4, .float8, .interval, .money => arg_ty,
                    .mysql_bigint_unsigned => if (n.window != none or n.order != none) return error.UnsupportedStatement else .numeric,
                    else => return error.UndefinedFunction,
                },
                .avg => switch (arg_ty) {
                    .int2, .int4, .int8, .numeric => .numeric,
                    .float4, .float8 => .float8,
                    // interval_avg (PostgreSQL 18).
                    .interval => .interval,
                    .mysql_bigint_unsigned => return error.UnsupportedStatement,
                    // AVG(interval) is not provided (no interval / number).
                    else => return error.UndefinedFunction,
                },
                // array_larger/array_smaller compare whole arrays.
                .min, .max => if (types.isArray(arg_ty)) arg_ty else switch (arg_ty) {
                    .int2, .int4, .int8, .numeric, .float4, .float8, .text, .oid, .date, .timestamp, .timestamptz, .interval, .bpchar, .time, .timetz, .money => arg_ty,
                    // record_larger / record_smaller (composite lane);
                    // enum_larger / enum_smaller (domains lane).
                    .record, .enum_value => arg_ty,
                    // pg_lsn_larger/smaller and xid8_larger/smaller.
                    .pg_lsn, .xid8, .mysql_bigint_unsigned => arg_ty,
                    // network_larger/network_smaller (cidr input converts).
                    .inet, .cidr => blk: {
                        n.b = try convert(context, arg, .inet, -1, .implicit);
                        break :blk .inet;
                    },
                    .name, .varchar => blk: {
                        n.b = try convert(context, arg, .text, -1, .implicit);
                        break :blk .text;
                    },
                    else => return error.UndefinedFunction,
                },
                .bool_and, .bool_or => if (arg_ty == .boolean) .boolean else return error.UndefinedFunction,
                // any_value(anyelement): the input type.
                .any_value => arg_ty,
                .stddev_pop, .stddev_samp, .var_pop, .var_samp => switch (arg_ty) {
                    .int2, .int4, .int8, .numeric => .numeric,
                    .float4, .float8 => .float8,
                    else => return error.UndefinedFunction,
                },
                .regr_count => .int8,
                .corr, .covar_pop, .covar_samp, .regr_sxx, .regr_syy, .regr_sxy, .regr_avgx, .regr_avgy, .regr_slope, .regr_intercept, .regr_r2 => .float8,
                .bit_and, .bit_or, .bit_xor => if (value.integral(arg_ty)) arg_ty else return error.UndefinedFunction,
                // Collection / ordered-set aggregates type elsewhere; as
                // window functions they are not provided (0A000).
                .array_agg, .string_agg, .json_agg, .jsonb_agg, .json_object_agg, .jsonb_object_agg,
                .percentile_cont, .percentile_disc, .mode, .hypothetical_rank, .hypothetical_dense_rank, .hypothetical_percent_rank, .hypothetical_cume_dist, .range_agg, .range_intersect_agg, .xmlagg => return error.UnsupportedStatement,
                .none => unreachable,
            };
        }

        fn repeatableWindowInput(context:*const Context,id:u16) bool {
            if(id==none) return true;const n=context.node(id);
            if(n.planned_null) return true;
            switch(n.kind){
                .function=>if(!ast.canRepeatFunction(n.func) and n.func!=.jsonb_typeof and n.func!=.jsonb_array_length and !immutableRoutine(context,n)) return false,
                .scalar_subquery,.exists_subquery,.in_subquery=>return false,
                else=>{},
            }
            if(!repeatableWindowInput(context,n.a) or !repeatableWindowInput(context,n.c)) return false;
            if(listOwner(n.kind)){var item=n.b;while(item!=none):(item=context.node(item).next) if(!repeatableWindowInput(context,item)) return false;}
            else if(!repeatableWindowInput(context,n.b)) return false;
            return true;
        }

        fn immutableRoutine(context: *const Context, n: *const ast.Node) bool {
            if (n.func != .routine) return false;
            const routines = context.routines orelse return false;
            if (n.integer < 0 or n.integer >= routines.routines.len) return false;
            const routine = &routines.routines[@intCast(n.integer)];
            return routine.live and routine.stamp.visible(context.snapshot) and routine.volatility == 'i';
        }

        fn framePlanRepeatable(context:*const Context,id:u16,seen:*[config.subqueries]bool) bool {
            if(id==none) return true;
            const plans=plansOf(context);if(id>=plans.len) return false;
            if(seen[id]) return true;seen[id]=true;const p=&plans.items[id];
            if(p.correlated) return false;
            if(p.set_op!=.none) return framePlanRepeatable(context,p.left,seen) and framePlanRepeatable(context,p.right,seen);
            for(p.targets[0..p.width]) |target| if(!frameExprRepeatable(context,target,seen)) return false;
            if(!frameExprRepeatable(context,p.where,seen) or !frameExprRepeatable(context,p.having,seen)) return false;
            for(p.keys[0..p.key_count]) |key| if(!frameExprRepeatable(context,key,seen)) return false;
            for(p.aggs[0..p.agg_count]) |agg| if(!frameExprRepeatable(context,agg.arg,seen) or !frameExprRepeatable(context,agg.filter,seen)) return false;
            for(p.windows[0..p.window_count]) |win| if(win.mutable_keys or !win.offset_repeatable) return false;
            for(p.sources[0..p.source_count]) |source| if(!framePlanRepeatable(context,source.plan,seen) or !frameExprRepeatable(context,source.on,seen)) return false;
            return framePlanRepeatable(context,p.left,seen) and framePlanRepeatable(context,p.right,seen);
        }
        fn frameExprRepeatable(context:*const Context,id:u16,seen:*[config.subqueries]bool) bool {
            if(id==none) return true;const n=context.node(id);
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery or n.kind==.in_subquery) {
                if(!framePlanRepeatable(context,@intCast(n.integer),seen)) return false;
                if(n.kind!=.in_subquery) return true;
            }
            if(n.kind==.function and !ast.canRepeatFunction(n.func) and n.func!=.jsonb_typeof and n.func!=.jsonb_array_length) return false;
            if(!frameExprRepeatable(context,n.a,seen) or !frameExprRepeatable(context,n.c,seen)) return false;
            if(listOwner(n.kind)) {var item=n.b;while(item!=none):(item=context.node(item).next) if(!frameExprRepeatable(context,item,seen)) return false;}
            else if(!frameExprRepeatable(context,n.b,seen)) return false;
            return true;
        }
        fn complexFrameRepeatable(context:*const Context,id:u16) bool {
            var seen:[config.subqueries]bool=@splat(false);return frameExprRepeatable(context,id,&seen);
        }
        fn repeatableFrameInput(context:*const Context,id:u16) bool {
            return repeatableWindowInput(context,id) or complexFrameRepeatable(context,id);
        }

        fn frameVariable(context:*const Context,id:u16) bool {
            if(id==none) return false;const node=context.node(id);
            if(node.kind==.column) return true;
            if(node.kind==.scalar_subquery or node.kind==.exists_subquery or node.kind==.in_subquery) {
                if(plansOf(context).items[@intCast(node.integer)].correlated) return true;
                if(node.kind!=.in_subquery) return false;
            }
            if(frameVariable(context,node.a) or frameVariable(context,node.c)) return true;
            if(listOwner(node.kind)){var item=node.b;while(item!=none):(item=context.node(item).next) if(frameVariable(context,item)) return true;}
            else if(frameVariable(context,node.b)) return true;
            return false;
        }
        fn typeFrameOffset(context:*const Context,scope:*const Scope,bound:*Ast.FrameBound) Error!void {
            if(bound.offset==none) return;
            var inner=scope.*;inner.aggregates=false;inner.windows=false;
            try typeExpr(context,&inner,bound.offset);
            if(frameVariable(context,bound.offset)) return error.InvalidColumnReference;
            const ty=context.node(bound.offset).ty;
            if(ty!=.unknown and !value.castable(ty,.int8,.assignment)) return error.TypeMismatch;
            bound.offset=try convert(context,bound.offset,.int8,-1,.assignment);
            // Native planning folds immutable errors even when an optimized
            // ranking frame or LIMIT0 will avoid runtime offset evaluation.
            if(generatedConstant(context,bound.offset)) _=try generatedValue(context,bound.offset);
        }

        fn valueWindowName(context:*const Context,n:*const ast.Node) bool {
            const name=toName(context,n.name);
            return types.same(name.slice(),"first_value") or types.same(name.slice(),"last_value") or types.same(name.slice(),"nth_value");
        }
        fn typeValueArguments(context:*const Context,scope:*const Scope,n:*ast.Node) Error!void {
            var inner=scope.*;inner.windows=false;inner.inside_window=true;
            if(n.c!=none) return error.UnsupportedStatement;
            if(n.star or n.b==none) return error.UndefinedFunction;
            const first=n.b;const second=context.node(first).next;
            const name=toName(context,n.name);const nth=types.same(name.slice(),"nth_value");
            if(nth) {if(second==none or context.node(second).next!=none) return error.UndefinedFunction;}
            else if(second!=none) return error.UndefinedFunction;
            try typeExpr(context,&inner,first);
            if(nth) {
                try typeExpr(context,&inner,second);
                const ty=context.node(second).ty;
                if(ty!=.unknown and ty!=.int2 and ty!=.int4) return error.UndefinedFunction;
                context.node(first).next=none;context.node(second).next=none;
                context.node(first).next=try convert(context,second,.int4,-1,.implicit);
            }
            n.ty=context.node(first).ty;
            if(n.ty==.unknown) return error.TypeMismatch;
        }

        fn offsetWindowName(context:*const Context,n:*const ast.Node) bool {
            const name=toName(context,n.name);
            return types.same(name.slice(),"lag") or types.same(name.slice(),"lead");
        }
        fn typeOffsetArguments(context:*const Context,scope:*const Scope,n:*ast.Node) Error!void {
            var inner=scope.*;inner.windows=false;inner.inside_window=true;
                if(n.c!=none) return error.UnsupportedStatement;
                if(n.star or n.b==none) return error.UndefinedFunction;
                var arguments:[3]u16=undefined;var count:usize=0;var item=n.b;
                while(item!=none) : (item=context.node(item).next) {
                    if(count==3) return error.UndefinedFunction;
                    arguments[count]=item;count+=1;try typeExpr(context,&inner,item);
                }
                if(count>=2) {
                    const ty=context.node(arguments[1]).ty;
                    if(ty!=.unknown and ty!=.int2 and ty!=.int4) return error.UndefinedFunction;
                }
                var target=context.node(arguments[0]).ty;
                if(count==3) unifyInto(&target,context.node(arguments[2]).ty) catch return error.UndefinedFunction;
                if(target==.unknown) target=.text;
                for(arguments[0..count]) |id| context.node(id).next=none;
                arguments[0]=try convert(context,arguments[0],target,-1,.implicit);
                if(count>=2) arguments[1]=try convert(context,arguments[1],.int4,-1,.implicit);
                if(count==3) arguments[2]=try convert(context,arguments[2],target,-1,.implicit);
                for(0..count-1) |index| context.node(arguments[index]).next=arguments[index+1];
                n.b=arguments[0];n.ty=target;
        }

        fn rankWindowName(context:*const Context,n:*const ast.Node) bool {
            const name=toName(context,n.name);
            return types.same(name.slice(),"rank") or types.same(name.slice(),"dense_rank") or types.same(name.slice(),"row_number") or types.same(name.slice(),"percent_rank") or types.same(name.slice(),"cume_dist");
        }
        fn typeRankArguments(context:*const Context,scope:*const Scope,n:*ast.Node) Error!void {
            var inner=scope.*;inner.windows=false;inner.inside_window=true;
            var item=n.b;
            while(item!=none) : (item=context.node(item).next) try typeExpr(context,&inner,item);
            const name=toName(context,n.name);
            if(n.b!=none) return if(types.same(name.slice(),"row_number")) error.UndefinedFunction else error.WrongObjectType;
            // Native PostgreSQL also accepts zero-argument window calls as fn(*).
            n.ty=if(types.same(name.slice(),"percent_rank") or types.same(name.slice(),"cume_dist")) .float8 else .int8;
        }
        fn typeNtileArgument(context:*const Context,scope:*const Scope,n:*ast.Node) Error!void {
            if(n.b==none or n.star or context.node(n.b).next!=none) return error.UndefinedFunction;
            var inner=scope.*;inner.windows=false;inner.inside_window=true;
            try typeExpr(context,&inner,n.b);
            const ty=context.node(n.b).ty;
            if(ty!=.unknown and ty!=.int2 and ty!=.int4) return error.UndefinedFunction;
            n.b=try convert(context,n.b,.int4,-1,.implicit);n.ty=.int4;
        }

        fn findWindow(context:*const Context,head:u16,stop:u16,name:ast.Ident) Error!?*Ast.Window {
            const wanted=toName(context,name);var id=head;
            while(id!=none and id!=stop) : (id=context.pool.windows[id].next) {
                try context.session.checkpoint();
                const spec=&context.pool.windows[id];
                if(spec.definition) |ident| if(types.same(wanted.slice(),toName(context,ident).slice())) return spec;
            }
            return null;
        }
        fn inheritWindow(context:*const Context,spec:*Ast.Window,head:u16,stop:u16) Error!void {
            const name=spec.base orelse return;
            const parent=(try findWindow(context,head,stop,name)) orelse return error.UndefinedObject;
            if(!spec.direct and (parent.framed or spec.partition_count!=0 or (parent.order_count!=0 and spec.order_count!=0))) return error.WindowingError;
            spec.partition_count=parent.partition_count;spec.partition_typed=parent.partition_typed;
            for(parent.partition[0..parent.partition_count],0..) |id,index| {spec.partition[index]=try cloneTree(context,id);spec.partition_origin[index]=parent.partition_origin[index];}
            if(spec.direct or spec.order_count==0) {
                spec.order_count=parent.order_count;spec.order_typed=parent.order_typed;
                for(parent.order[0..parent.order_count],0..) |key,index| {spec.order[index]=key;spec.order[index].expr=try cloneTree(context,key.expr);spec.order_origin[index]=parent.order_origin[index];}
            }
            if(spec.direct) {
                spec.frame=parent.frame;spec.framed=parent.framed;spec.start=parent.start;spec.end=parent.end;spec.exclude=parent.exclude;spec.bounds_typed=parent.bounds_typed;
                spec.start.offset=try cloneTree(context,parent.start.offset);spec.end.offset=try cloneTree(context,parent.end.offset);
            }
            spec.base=null;
        }
        fn resolveWindows(context:*const Context,head:u16) Error!void {
            var id=head;while(id!=none) : (id=context.pool.windows[id].next) {
                const spec=&context.pool.windows[id];
                if((try findWindow(context,head,id,spec.definition.?))!=null) return error.WindowingError;
                try inheritWindow(context,spec,head,id);
            }
        }
        fn typeWindowSpec(context:*const Context,scope:*const Scope,spec:*Ast.Window) Error!void {
            var inner=scope.*;inner.windows=false;inner.inside_window=true;
            if(!spec.partition_typed) for(spec.partition[0..spec.partition_count]) |id| {try valueExpr(context,&inner,id);try sortableType(context.node(id).ty);try keyCollation(context,id,false);};
            if(!spec.order_typed) for(spec.order[0..spec.order_count]) |key| {try valueExpr(context,&inner,key.expr);try orderableType(context.node(key.expr).ty);try keyCollation(context,key.expr,true);};
            if(spec.frame==.groups and spec.order_count==0) return error.WindowingError;
            if(spec.frame==.range and (spec.start.offset!=none or spec.end.offset!=none)) {
                if(spec.order_count!=1) return error.WindowingError;
                if(!value.integral(context.node(spec.order[0].expr).ty)) return error.UnsupportedStatement;
            }
            if(!spec.bounds_typed) {try typeFrameOffset(context,scope,&spec.start);try typeFrameOffset(context,scope,&spec.end);}
            if(spec.exclude==.no_others and spec.start.kind==.unbounded_preceding) {
                if(spec.end.kind==.unbounded_following) spec.frame=.full
                else if(spec.end.kind==.current_row and spec.frame!=.default) spec.frame=if(spec.frame==.rows or spec.frame==.rows_prefix) .rows_prefix else .default;
            }
            if(!spec.partition_typed) for(spec.partition[0..spec.partition_count]) |id| if(generatedConstant(context,id)) {_=try generatedValue(context,id);};
            if(!spec.order_typed) for(spec.order[0..spec.order_count]) |key| if(generatedConstant(context,key.expr)) {_=try generatedValue(context,key.expr);};
            spec.partition_typed=true;spec.order_typed=true;spec.bounds_typed=true;
        }

        fn typeWindow(context:*const Context,scope:*const Scope,n:*ast.Node) Error!void {
            if(!scope.windows) return scope.window_error;
            if(n.distinct) return error.UnsupportedStatement;
            const spec=&context.pool.windows[n.window];
            try inheritWindow(context,spec,scope.window_defs,none);
            var inner=scope.*;inner.windows=false;inner.inside_window=true;
            const name=toName(context,n.name);
            const tile=types.same(name.slice(),"ntile");
            const ranking=rankWindowName(context,n) or tile;
            const offset_window=offsetWindowName(context,n);
            const value_window=valueWindowName(context,n);
            if(value_window) {
                try typeValueArguments(context,&inner,n);
            } else if(offset_window) {
                try typeOffsetArguments(context,&inner,n);
            } else if(tile) {
                try typeNtileArgument(context,&inner,n);
                if(n.c!=none) return error.UnsupportedStatement;
            } else if(ranking) {
                try typeRankArguments(context,&inner,n);
                if(n.c!=none) return error.UnsupportedStatement;
            } else {
                var kind=aggregateKind(context,n);
                if(kind==.none) return error.UndefinedFunction;
                if(kind==.array_agg or kind==.string_agg) {
                    // B11 wave 4: collecting window aggregates (no ORDER BY
                    // inside, as PostgreSQL: 0A000).
                    if(n.order!=none) return error.UnsupportedStatement;
                    n.ty=try typeCollectAggregate(context,&inner,n,kind);n.agg=kind;
                    if(n.c!=none) {
                        var filter_scope=inner;filter_scope.aggregates=false;
                        try typeExpr(context,&filter_scope,n.c);try booleanArgument(context,n.c);
                    }
                    try typeWindowSpec(context,scope,spec);
                    n.func=.window_call;n.constant=false;
                    return;
                }
                if(n.star) {if(kind!=.count) return error.Syntax;kind=.count_star;}
                else if(n.b==none or context.node(n.b).next!=none) return error.UndefinedFunction;
                if(n.b!=none) try typeExpr(context,&inner,n.b);
                var ty:ast.Type=if(n.b==none) .unknown else context.node(n.b).ty;
                if(n.b!=none and ty==.unknown) {
                    switch(kind){.count,.min,.max=>try coerce(context,n.b,.text),.bool_and,.bool_or=>try coerce(context,n.b,.boolean),else=>return error.AmbiguousFunction}
                    ty=context.node(n.b).ty;
                }
                n.ty=try aggregateType(context,n,kind,n.b,ty);n.agg=kind;
            }
            if(n.c!=none) {
                var filter_scope=inner;filter_scope.aggregates=false;
                try typeExpr(context,&filter_scope,n.c);try booleanArgument(context,n.c);
            }
            try typeWindowSpec(context,scope,spec);
            if((spec.frame==.rows or spec.frame==.groups or spec.frame==.range) and !ranking and !offset_window and !value_window and (!repeatableWindowInput(context,n.b) or !repeatableWindowInput(context,n.c))) return error.UnsupportedStatement;
            n.func=.window_call;n.constant=false;
        }

        fn typeFunction(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            if (try selectSetBuiltin(context, scope, n)) return;
            const unqualified = n.qualifier.len == 0 and n.func != .routine;
            typeFunctionCall(context, scope, n) catch |err| {
                // No built-in takes these arguments: a user function of the
                // name may (PostgreSQL's candidates span every schema).
                const builtin = unqualified and n.func != .none and n.func != .routine;
                if (err != error.UndefinedFunction or !builtin or n.kind != .function or !userRoutineNamed(context, n)) return err;
                if (n.window != none or n.within_group or n.order != none or n.distinct or n.star or n.c != none) return err;
                var count: usize = 0;
                var item = n.b;
                while (item != none) : (item = context.node(item).next) count += 1;
                n.func = .none;
                // A candidate exists after all: no argument error stands.
                if (context.report) |report| if (report.active and report.err == error.UndefinedFunction) report.reset();
                try bindRoutineCall(context, n, count);
                return setReturningCall(context, scope, n);
            };
            try catalogPlacement(context, n);
            try setReturningCall(context, scope, n);
        }

        /// A user set-returning call outside FROM: only one select-list
        /// target may hold it (ProjectSet, B11 wave 5); elsewhere 0A000.
        fn setReturningCall(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            if (n.kind != .function or n.func != .routine or !n.boolean) return;
            const node_id: u16 = @intCast((@intFromPtr(n) - @intFromPtr(&context.pool.nodes[0])) / @sizeOf(ast.Node));
            if (context.table_function == node_id) return;
            const seen = scope.set_calls orelse return error.UnsupportedStatement;
            seen.* +|= 1;
        }

        /// A visible user routine of the call's name on the search path.
        fn userRoutineNamed(context: *const Context, n: *const ast.Node) bool {
            const set = context.routines orelse return false;
            if (!context.routine_path_known) return false;
            const name = toName(context, n.name);
            for (&set.routines) |*routine| {
                if (!routine.live or routine.kind != 'f' or !routine.stamp.visible(context.snapshot) or !types.same(routine.name.slice(), name.slice())) continue;
                if (std.mem.indexOfScalar(u32, context.routine_path, routine.namespace) != null) return true;
            }
            return false;
        }

        fn typeFunctionCall(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            // SQL/XML publishing parts (B11 wave 4): names, not calls.
            if (n.func == .xml_name) {
                n.ty = .text;
                n.constant = true;
                return;
            }
            if (n.func == .xml_attribute) {
                try typeExpr(context, scope, n.b);
                n.ty = context.node(n.b).ty;
                if (n.ty == .unknown) {
                    try coerce(context, n.b, .text);
                    n.ty = .text;
                }
                n.constant = isConstant(context, n.b);
                return;
            }
            // An explicitly named schema never falls back to a built-in.
            // Resolve ordinary routines before name-based aggregate/window
            // classification (public.count, public.row_number, etc.).
            if (n.qualifier.len != 0 and !types.same(toName(context, n.qualifier).slice(), "pg_catalog")) {
                if (n.func == .routine) return;
                if (n.window != none or n.within_group or n.order != none) return error.WrongObjectType;
                if (n.distinct or n.c != none or n.star) return error.UndefinedFunction;
                var count: usize = 0;
                var item = n.b;
                while (item != none) : (item = context.node(item).next) {
                    try typeExpr(context, scope, item);
                    count += 1;
                }
                return bindRoutineCall(context, n, count);
            }
            // B11 wave 7 (functions lane): md5, encode, format, random, ...
            if (n.func == .none and n.window == none and !n.within_group and n.order == none) {
                if (FB.lookup(toName(context, n.name).slice())) |f| return typeBuiltinScalar(context, scope, n, f);
            }
            // Built by linkAggregateInput with typed members (B11).
            if (n.func == .aggregate_input) return;
            if (n.func == .json_query_function) return bindJsonQueryFunction(context, scope, n);
            if (n.func == .json_constructor) return bindJsonConstructor(context, scope, n);
            if (n.func == .is_json) {
                // IS JSON over a string or JSON value (42804 otherwise).
                try typeExpr(context, scope, n.b);
                if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .text);
                switch (context.node(n.b).ty) {
                    .text, .varchar, .bpchar, .name, .json, .jsonb => {},
                    else => return error.TypeMismatch,
                }
                n.ty = .boolean;
                n.constant = isConstant(context, n.b);
                return;
            }
            // Named notation and VARIADIC reach user routines only (B11
            // wave 4; built-in functions have no parameter names here).
            if (n.func == .none and n.window == none and !n.within_group and n.order == none and namedArguments(context, n)) {
                if (n.distinct or n.c != none or n.star) return error.UndefinedFunction;
                var count: usize = 0;
                var item = n.b;
                while (item != none) : (item = context.node(item).next) {
                    try typeExpr(context, scope, item);
                    count += 1;
                }
                return bindRoutineCall(context, n, count);
            }
            if (n.within_group) return typeOrderedSet(context, scope, n);
            if (n.order != none) {
                // Aggregate ORDER BY is not implemented for window functions;
                // elsewhere ORDER BY needs an aggregate (42809).
                if (n.window != none) return error.UnsupportedStatement;
                if (aggregateKind(context, n) == .none) return error.WrongObjectType;
            }
            if(n.window!=none) return typeWindow(context,scope,n);
            if(valueWindowName(context,n)) {try typeValueArguments(context,scope,n);return error.WrongObjectType;}
            if(offsetWindowName(context,n)) {
                try typeOffsetArguments(context,scope,n);
                return error.WrongObjectType;
            }
            if(rankWindowName(context,n)) {try typeRankArguments(context,scope,n);return error.WrongObjectType;}
            const window_name=toName(context,n.name);
            if(types.same(window_name.slice(),"ntile")) {try typeNtileArgument(context,scope,n);return error.WrongObjectType;}
            switch (n.func) {
                // Bound internally (identity defaults, reg casts): already typed.
                .identity_next, .regclass_in, .regtype_in, .regclass_out, .regtype_out, .regnamespace_in, .regnamespace_out, .regprocedure_in, .regprocedure_out => {
                    n.constant = false;
                    return;
                },
                // Bound routine calls and variables (B11 wave 3).
                .routine, .routine_param => {
                    n.constant = false;
                    return;
                },
                // Built by typePairAggregate with typed arguments.
                .aggregate_pair => return,
                else => {},
            }
            const agg = aggregateKind(context, n);
            if (agg != .none) return typeAggregate(context, scope, n, agg);
            if (n.distinct or n.c != none or n.star) return error.UndefinedFunction;
            // GREATEST/LEAST are grammar forms, not ordinary named functions.
            // GREATEST/LEAST and SQL-syntax calls (TRIM, POSITION) arrive bound.
            if (n.func == .none) n.func = functionName(context, n);
            // timezone(zone, x) is x AT TIME ZONE zone; timezone(x) is
            // x AT LOCAL (PostgreSQL 17).
            if (n.func == .none and types.keyword(toName(context, n.name).slice(), "timezone") and n.b != none) {
                const first = n.b;
                const second = context.node(first).next;
                if (second == none or context.node(second).next == none) {
                    if (second == none) {
                        n.a = first;
                        n.b = none;
                    } else {
                        context.node(first).next = none;
                        n.a = second;
                        n.b = first;
                    }
                    n.kind = .at_zone;
                    return typeAtZone(context, scope, n);
                }
            }
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                try typeExpr(context, scope, item);
                count += 1;
            }
            // lower(anyrange) / upper(anyrange) beside the string functions.
            if ((n.func == .lower or n.func == .upper) and count == 1 and types.isRange(context.node(n.b).ty)) n.func = if (n.func == .lower) .range_lower else .range_upper;
            extFunctionOverload(context, n, count);
            switch (n.func) {
                // Select-list set-returning built-ins are typed when bound.
                .srf_series, .srf_unnest, .srf_subscripts, .srf_expandarray => {},
                // Wave-7 built-ins are typed by typeBuiltinScalar.
                .builtin_immutable, .builtin_stable, .builtin_volatile => {},
                .grouping => {
                    if(!scope.aggregates) return error.GroupingError;
                    if(count==0 or count>31) return error.InvalidParameterValue;
                    n.ty=.int4;n.constant=false;
                    if(scope.saw_aggregate) |flag| flag.*=true;
                },
                .window_call => unreachable,
                .mysql_ifnull => unreachable, // Parsed directly as COALESCE.
                .mysql_last_insert_id => n.ty = .mysql_bigint_unsigned,
                .mysql_date_add => {
                    if (count != 2) return error.UndefinedFunction;
                    const date = context.node(n.b);
                    const amount = context.node(date.next);
                    if (!value.integral(amount.ty) and amount.kind != .null_literal) return error.UnsupportedStatement;
                    if (date.ty == .unknown) try coerce(context, n.b, .text);
                    n.ty = if (date.ty == .date) .date else if (value.characterType(date.ty)) .bpchar else return error.UnsupportedStatement;
                    if (n.ty == .bpchar) n.typmod = ast.mysql_date_text_typmod;
                    n.constant = listConstant(context, n.b);
                },
                .routine, .routine_param => {},
                .none => return bindRoutineCall(context, n, count),
                .aggregate_input => return,
                // Bound by bindJsonTable only (B11).
                .json_table, .json_table_passing, .json_table_column, .json_table_nested, .json_table_path_name => return error.Syntax,
                .jsonb_set, .jsonb_set_lax, .jsonb_insert, .jsonb_delete_path, .jsonb_strip_nulls, .jsonb_pretty, .to_json, .to_jsonb, .row_to_json, .jsonb_path_exists, .jsonb_path_match, .jsonb_path_query_array, .jsonb_path_query_first, .jsonb_exists_any, .jsonb_exists_all, .jsonb_minus_op, .jsonb_delete_path_op, .jsonb_exists_any_op, .jsonb_exists_all_op, .jsonb_path_exists_op, .jsonb_path_match_op,
                .json_build_object, .jsonb_build_object, .json_build_array, .jsonb_build_array => try typeJsonFunction(context, n, count),
                .greatest, .least => {
                    if (count == 0) return error.Syntax;
                    var target: ast.Type = .unknown;
                    item = n.b;
                    while (item != none) : (item = context.node(item).next) try unifyInto(&target, context.node(item).ty);
                    if (target == .unknown) target = .text;
                    if (target == .json) return error.UndefinedFunction;
                    n.b = try convertList(context, n.b, target);
                    n.ty = target;
                    n.constant = listConstant(context, n.b);
                },
                .to_char => {
                    if (count != 2) return error.UndefinedFunction;
                    const first=n.b;const second=context.node(first).next;
                    const ty=context.node(first).ty;
                    if(ty==.unknown) return error.AmbiguousFunction;
                    const target:ast.Type=switch(ty){.date=>.timestamptz,.timestamp,.timestamptz=>ty,else=>return error.UndefinedFunction};
                    const argument=try convert(context,first,target,-1,.implicit);
                    const format=try convert(context,second,.text,-1,.implicit);
                    context.node(argument).next=format;context.node(format).next=none;
                    n.b=argument;n.ty=.text;n.constant=isConstant(context,argument) and isConstant(context,format);
                },
                .abs, .ceil, .floor, .trunc, .sign, .sqrt => {
                    const scaled=n.func==.trunc and count==2;
                    if(count!=1 and !scaled) return error.UndefinedFunction;
                    const first=n.b;const second=context.node(first).next;
                    const input=context.node(first).ty;
                    // TRUNC has additional native network-address overloads.
                    if(n.func==.trunc and count==1 and input==.unknown) return error.AmbiguousFunction;
                    switch(input){.unknown,.int2,.int4,.int8,.numeric,.float4,.float8=>{},else=>return error.UndefinedFunction}
                    if(scaled) {
                        if(input==.float4 or input==.float8) return error.UndefinedFunction;
                        const scale_type=context.node(second).ty;
                        if(scale_type!=.unknown and scale_type!=.int2 and scale_type!=.int4) return error.UndefinedFunction;
                    }
                    const target:ast.Type=if(scaled or input==.numeric) .numeric else if(n.func==.abs and input!=.unknown) input else .float8;
                    const argument=try convert(context,first,target,-1,.implicit);
                    const scale=if(scaled) try convert(context,second,.int4,-1,.implicit) else none;
                    context.node(argument).next=scale;if(scale!=none) context.node(scale).next=none;
                    n.b=argument;n.ty=target;
                    n.constant=isConstant(context,argument) and (scale==none or isConstant(context,scale));
                    n.planned_null=knownNull(context,argument) or (scale!=none and knownNull(context,scale));
                    if(n.planned_null) context.pool.planned_nulls=true;
                },
                .round => {
                    if (count != 1 and count != 2) return error.UndefinedFunction;
                    const first = n.b;
                    const second = context.node(first).next;
                    // PostgreSQL prefers float8 for one unknown/integral/real
                    // argument; two arguments have only the numeric,int4 form.
                    const target: ast.Type = if (count == 2 or context.node(first).ty == .numeric) .numeric else .float8;
                    const argument = try convert(context, first, target, -1, .implicit);
                    const scale = if (count == 2) try convert(context, second, .int4, -1, .implicit) else none;
                    context.node(argument).next = scale;
                    if (scale != none) context.node(scale).next = none;
                    n.b = argument;
                    n.ty = target;
                    n.constant = isConstant(context, argument) and (scale == none or isConstant(context, scale));
                },
                .now, .transaction_timestamp, .statement_timestamp, .clock_timestamp, .current_timestamp, .current_date, .localtime, .localtimestamp, .current_time => {
                    if (count != 0) return error.UndefinedFunction;
                    n.ty = switch (n.func) {
                        .current_date => .date,
                        .localtime => .time,
                        .localtimestamp => .timestamp,
                        .current_time => .timetz,
                        else => .timestamptz,
                    };
                    // The transaction and statement clocks are row-independent;
                    // clock_timestamp() reads the clock at every call, as
                    // PostgreSQL's volatile one does (B12 wave 7, RB-34).
                    n.constant = n.func != .clock_timestamp;
                },
                .jsonb_typeof, .jsonb_array_length => {
                    if (count != 1) return error.UndefinedFunction;
                    n.b = try convert(context, n.b, .jsonb, -1, .implicit);
                    if (context.node(n.b).ty != .jsonb) return error.UndefinedFunction;
                    n.ty = if (n.func == .jsonb_typeof) .text else .int4;
                    n.constant = isConstant(context, n.b);
                },
                .lo_create, .lo_creat, .lo_unlink => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{if (n.func == .lo_creat) .int4 else .oid}, if (n.func == .lo_unlink) .int4 else .oid, false);
                    n.constant = false;
                },
                .lo_truncate, .lo_truncate64 => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{ .int4, if (n.func == .lo_truncate64) .int8 else .int4 }, .int4, false);
                    n.constant = false;
                },
                .lo_from_bytea, .lo_get => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    const parameters: []const ast.Type = if (n.func == .lo_from_bytea) &.{ .oid, .bytea }
                        else if (count == 3) &.{ .oid, .int8, .int4 } else &.{.oid};
                    try bindSignature(context, n, parameters, if (n.func == .lo_from_bytea) .oid else .bytea, false);
                    n.constant = false;
                },
                .lo_import, .lo_export => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    const parameters: []const ast.Type = if (n.func == .lo_export) &.{ .oid, .text }
                        else if (count == 2) &.{ .text, .oid } else &.{.text};
                    try bindSignature(context, n, parameters, if (n.func == .lo_import) .oid else .int4, false);
                    n.constant = false;
                },
                // Sequence functions (regclass arguments as text; volatile).
                .nextval, .currval, .setval, .lastval => {
                    const wanted: []const ast.Type = switch (n.func) {
                        .lastval => &.{},
                        .setval => if (count == 3) &.{ .text, .int8, .boolean } else &.{ .text, .int8 },
                        else => &.{.text},
                    };
                    if (count != wanted.len) return error.UndefinedFunction;
                    var args: [3]u16 = undefined;
                    var arg_item = n.b;
                    for (0..count) |index| {
                        args[index] = arg_item;
                        arg_item = context.node(arg_item).next;
                    }
                    for (wanted, 0..) |target, index| {
                        const ty = context.node(args[index]).ty;
                        // A regclass (OID) names the sequence directly.
                        if (index == 0 and ty == .oid) continue;
                        if (ty != .unknown and ty != target and !(value.integral(ty) and value.integral(target))) return error.UndefinedFunction;
                        args[index] = try convert(context, args[index], target, -1, .implicit);
                    }
                    for (0..count) |index| context.node(args[index]).next = if (index + 1 < count) args[index + 1] else none;
                    if (count != 0) n.b = args[0];
                    n.ty = .int8;
                    n.constant = false;
                },
                // Catalog discovery functions (design §4.10).
                .current_database, .current_schema => {
                    if (count != 0) return error.UndefinedFunction;
                    n.ty = .name;
                },
                .version => {
                    if (count != 0) return error.UndefinedFunction;
                    n.ty = .text;
                },
                .current_schemas => {
                    try bindSignature(context, n, &.{.boolean}, types.arrayType(.name).?, true);
                    n.constant = false;
                },
                .pg_encoding_to_char => try bindSignature(context, n, &.{.int4}, .name, true),
                .to_regtype, .to_regclass, .to_regnamespace, .to_regprocedure => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = context.node(n.b).ty;
                    if (ty == .unknown) try coerce(context, n.b, .text) else if (ty != .text and ty != .name) return error.UndefinedFunction;
                    n.ty = .oid;
                    // PostgreSQL returns regtype / regclass: `::text` prints the name.
                    n.reg = switch (n.func) { .to_regtype => .regtype, .to_regclass => .regclass, .to_regnamespace => .regnamespace, .to_regprocedure => .regprocedure, else => unreachable };
                    n.constant = false;
                },
                .to_regproc => {
                    try bindSignature(context, n, &.{.text}, .regproc, false);
                    n.constant = false;
                },
                .format_type => {
                    if (count != 2) return error.UndefinedFunction;
                    const first = n.b;
                    const second = context.node(first).next;
                    for ([_]u16{ first, second }) |argument| {
                        const ty = context.node(argument).ty;
                        if (ty == .unknown) try coerce(context, argument, .int4) else if (!value.integral(ty) and ty != .oid) return error.UndefinedFunction;
                    }
                    // format_type(oid, integer): no implicit bigint -> integer,
                    // so the typmod always fits int4 (B12 wave 7, RB-10).
                    if (context.node(second).ty == .int8) return error.UndefinedFunction;
                    n.ty = .text;
                    n.constant = isConstant(context, first) and isConstant(context, second);
                },
                .pg_get_expr => {
                    if (count != 2 and count != 3) return error.UndefinedFunction;
                    // A quoted literal is pg_node_tree input, which
                    // PostgreSQL refuses (0A000; B12 wave 7, RB-33).
                    if (context.node(n.b).kind == .text_literal and context.node(n.b).ty == .unknown)
                        return fail(context, error.UnsupportedStatement).message("cannot accept a value of type pg_node_tree", .{}).raise();
                    if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .text);
                    if (context.node(n.b).ty != .text) return error.UndefinedFunction;
                    n.ty = .text;
                    n.constant = false;
                },
                .pg_get_indexdef => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    const signature: []const ast.Type = if (count == 1) &.{.oid} else &.{ .oid, .int4, .boolean };
                    try bindSignature(context, n, signature, .text, true);
                    n.constant = false;
                },
                .pg_get_constraintdef, .pg_get_triggerdef, .pg_get_ruledef, .pg_get_viewdef => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    // pg_get_viewdef(text [, bool]) names the view (B11 wave 6).
                    if (n.func == .pg_get_viewdef and n.b != none and context.node(n.b).kind == .text_literal) try regclassArgument(context, n);
                    const signature: []const ast.Type = if (count == 1) &.{.oid} else &.{ .oid, .boolean };
                    try bindSignature(context, n, signature, .text, true);
                    n.constant = false;
                },
                .pg_get_statisticsobjdef_columns, .pg_relation_is_publishable, .pg_get_partkeydef => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{.oid}, if (n.func == .pg_relation_is_publishable) .boolean else .text, true);
                    n.constant = false;
                },
                .identity_next, .regclass_in, .regtype_in, .regclass_out, .regtype_out, .regnamespace_in, .regnamespace_out, .regprocedure_in, .regprocedure_out => unreachable,
                .pg_partition_ancestors, .array_subquery => return error.UnsupportedStatement,
                .lower, .upper, .initcap, .casefold, .char_length, .octet_length, .bit_length, .substring, .btrim, .ltrim, .rtrim, .strpos, .replace,
                .left, .right, .repeat, .reverse, .lpad, .rpad, .split_part, .starts_with, .ascii, .chr, .translate, .concat, .concat_ws, .quote_ident, .quote_literal,
                .overlay, .to_hex => try typeStringFunction(context, n, count),
                .power, .ln, .log, .log10, .exp, .mod, .div, .pi, .degrees, .radians, .cbrt, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan, .atan2, .gcd, .lcm, .scale, .min_scale, .trim_scale => try typeMathFunction(context, n, count),
                .width_bucket, .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand, .atan2d, .factorial => try typeMathFunction(context, n, count),
                .extract, .extract_tz, .date_part, .date_part_tz, .date_trunc, .date_trunc_tz, .date_bin, .age, .age_tz, .justify_days, .justify_hours, .justify_interval, .make_date, .make_timestamp, .isfinite => try typeTemporalFunction(context, n, count),
                .tds_dateadd => {
                    if (context.dialect != .tds or count != 2) return error.UnsupportedStatement;
                    const number = context.node(n.b);
                    const date = context.node(number.next);
                    if ((!value.integral(number.ty) and !knownNull(context, n.b)) or
                        (date.ty != .date and !knownNull(context, number.next))) return error.UnsupportedStatement;
                    try bindSignature(context, n, &.{ .int8, .date }, .date, false);
                },
                .tds_isnull => {
                    if (context.dialect != .tds or count != 2) return error.UnsupportedStatement;
                    const first = n.b;
                    const second = context.node(first).next;
                    const left = context.node(first).ty;
                    const right = context.node(second).ty;
                    if ((!value.integral(left) and !(left == .unknown and knownNull(context, first))) or
                        (!value.integral(right) and !(right == .unknown and knownNull(context, second)))) return error.UnsupportedStatement;
                    const target: ast.Type = if (left != .unknown) left else if (right != .unknown) right else .int4;
                    const a = try convert(context, first, target, -1, .assignment);
                    const b = try convert(context, second, target, -1, .assignment);
                    context.node(a).next = b;
                    context.node(b).next = none;
                    n.b = a;
                    n.ty = target;
                    n.constant = isConstant(context, a) and isConstant(context, b);
                },
                .overlaps, .overlaps_tz => try typeOverlaps(context, n, count),
                .aggregate_pair => unreachable,
                .normalize, .is_normalized => try bindSignature(context, n, if (count == 1) &[_]ast.Type{.text} else &[_]ast.Type{ .text, .text }, if (n.func == .normalize) .text else .boolean, true),
                .to_date => try bindSignature(context, n, &[_]ast.Type{ .text, .text }, .date, true),
                .to_number => try bindSignature(context, n, &[_]ast.Type{ .text, .text }, .numeric, true),
                // to_timestamp(text, text) or to_timestamp(double precision).
                .to_timestamp => try bindSignature(context, n, if (count == 1) &[_]ast.Type{.float8} else &[_]ast.Type{ .text, .text }, .timestamptz, true),
                .array_constructor, .array_subscript, .array_any, .array_length, .cardinality, .array_ndims, .array_dims, .array_lower, .array_upper,
                .array_append, .array_prepend, .array_cat, .array_to_string, .array_remove => try typeArrayFunction(context, n, count),
                .array_position, .array_positions, .array_replace, .trim_array, .array_fill, .array_reverse, .array_sort, .array_sample, .array_shuffle,
                .string_to_array, .array_set => try typeArrayFunction(context, n, count),
                // width_bucket(operand, low, high, count) is the numeric /
                // float8 form; two arguments are the thresholds-array form.
                .array_width_bucket => if (count == 4) {
                    n.func = .width_bucket;
                    try typeMathFunction(context, n, count);
                } else try typeArrayFunction(context, n, count),
                .ext_op => return,
                .inet_abbrev, .set_masklen, .hostmask, .inet_merge, .inet_same_family, .macaddr8_set7bit, .to_macaddr8, .to_macaddr, .mac_trunc => try typeExtFunction(context, n, count),
                .geo_call => try typeGeometryFunction(context, n, count),
                .multirange_constructor, .multirange_of, .range_merge, .mr_call => try typeMultirangeFunction(context, n, count),
                .xmlelement, .xmlforest, .xmlconcat, .xmlcomment, .xmlpi, .xmlroot => try typeXmlFunction(context, n),
                .xml_name, .xml_attribute => unreachable,
                .range_constructor, .range_lower, .range_upper, .isempty, .lower_inc, .upper_inc, .lower_inf, .upper_inf => try typeRangeFunction(context, n, count),
                .xmlparse => {
                    n.b = try convert(context, n.b, .text, -1, .implicit);
                    if (!value.stringType(context.node(n.b).ty)) return error.UndefinedFunction;
                    n.ty = .xml;
                    n.constant = isConstant(context, n.b);
                },
                .xmlserialize => {
                    // The argument must be xml (42804); the target a string type.
                    if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .xml);
                    if (context.node(n.b).ty != .xml) return error.TypeMismatch;
                    if (!value.characterType(n.cast_type)) return error.CannotCoerce;
                    n.ty = n.cast_type;
                    n.constant = isConstant(context, n.b);
                },
                .xml_is_well_formed, .xml_is_well_formed_document, .xml_is_well_formed_content => try bindSignature(context, n, &[_]ast.Type{.text}, .boolean, true),
                .xml_call => try typeXmlCall(context, n, count),
                // Bound by bindXmlTable only (B11 wave 5 xml lane).
                .xmltable, .xmltable_namespace, .xmltable_column => return error.Syntax,
                // Session functions (tx-session lane): volatile.
                .current_setting => {
                    if (count == 2) try bindSignature(context, n, &[_]ast.Type{ .text, .boolean }, .text, true) else try bindSignature(context, n, &[_]ast.Type{.text}, .text, true);
                    n.constant = false;
                },
                .set_config => {
                    try bindSignature(context, n, &[_]ast.Type{ .text, .text, .boolean }, .text, false);
                    n.constant = false;
                },
                .pg_try_advisory_lock, .pg_try_advisory_lock_shared, .pg_try_advisory_xact_lock, .pg_try_advisory_xact_lock_shared, .pg_advisory_unlock, .pg_advisory_unlock_shared => {
                    if (count == 2) try bindSignature(context, n, &[_]ast.Type{ .int4, .int4 }, .boolean, true) else try bindSignature(context, n, &[_]ast.Type{.int8}, .boolean, true);
                    n.constant = false;
                },
                // Blocking advisory locks (strict) and pg_notify (not strict:
                // a NULL channel is 22023, a NULL payload empty) return void.
                .pg_advisory_lock, .pg_advisory_lock_shared, .pg_advisory_xact_lock, .pg_advisory_xact_lock_shared => {
                    if (count == 2) try bindSignature(context, n, &[_]ast.Type{ .int4, .int4 }, .void, true) else try bindSignature(context, n, &[_]ast.Type{.int8}, .void, true);
                    n.constant = false;
                },
                .pg_advisory_unlock_all => {
                    try bindSignature(context, n, &[_]ast.Type{}, .void, true);
                    n.constant = false;
                },
                .pg_notify => {
                    try bindSignature(context, n, &[_]ast.Type{ .text, .text }, .void, false);
                    n.constant = false;
                },
                .pg_is_in_recovery => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{}, .boolean, true);
                    n.constant = false;
                },
                // Temporary schemas (F531): STABLE oid / boolean.
                .pg_my_temp_schema => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{}, .oid, true);
                    n.constant = false;
                },
                .pg_is_other_temp_schema => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{.oid}, .boolean, true);
                    n.constant = false;
                },
                .pg_backend_pid => {
                    try bindSignature(context, n, &[_]ast.Type{}, .int4, true);
                    n.constant = false;
                },
                // obj_description(oid [, name]), col_description(oid, int4),
                // shobj_description(oid, name): STABLE catalog reads (text).
                .obj_description => {
                    if (count == 1) try bindSignature(context, n, &[_]ast.Type{.oid}, .text, true) else try bindSignature(context, n, &[_]ast.Type{ .oid, .name }, .text, true);
                    n.constant = false;
                },
                .col_description => {
                    try bindSignature(context, n, &[_]ast.Type{ .oid, .int4 }, .text, true);
                    n.constant = false;
                },
                .shobj_description => {
                    try bindSignature(context, n, &[_]ast.Type{ .oid, .name }, .text, true);
                    n.constant = false;
                },
                .pg_get_userbyid => {
                    try bindSignature(context, n, &[_]ast.Type{.oid}, .name, true);
                    n.constant = false;
                },
                .has_table_privilege, .has_column_privilege, .has_any_column_privilege, .has_schema_privilege,
                .has_sequence_privilege, .has_type_privilege, .pg_has_role, .has_database_privilege, .has_function_privilege,
                .has_language_privilege, .has_foreign_data_wrapper_privilege, .has_server_privilege, .has_tablespace_privilege,
                .has_parameter_privilege, .has_largeobject_privilege => try bindPrivilegeInquiry(context, n, count),
                .pg_tablespace_location => {
                    try bindSignature(context, n, &[_]ast.Type{.oid}, .text, true);
                    n.constant = false;
                },
                .pg_get_function_arguments, .pg_get_function_identity_arguments, .pg_get_function_result, .pg_get_function_sqlbody, .pg_get_functiondef => {
                    if (context.dialect != .postgres) return error.UndefinedFunction;
                    try bindSignature(context, n, &.{.oid}, .text, true);
                    n.constant = false;
                },
                .current_user, .session_user => {
                    if (count != 0) return error.UndefinedFunction;
                    n.ty = .name;
                    n.constant = false;
                },
                // pg_typeof("any") is not strict: the argument is evaluated
                // and its declared type is the result (unknown for an
                // untyped literal, regclass/regtype for the OID casts).
                .pg_typeof => {
                    if (count != 1) return error.UndefinedFunction;
                    const argument = context.node(n.b);
                    n.integer = switch (argument.reg) {
                        .regclass => 2205,
                        .regtype => 2206,
                        .regnamespace => 4089,
                        .regprocedure => 2202,
                        .none => if (argument.ty == .unknown) 705 else if (argument.ty == .record) types.recordTypeOid(argument.typmod) else if (types.recordArray(argument.ty)) row_types.recordArrayTypeOid(argument.typmod) else if (types.enumType(argument.ty) and outputTypmod(context, n.b) > 0)
                            // An enum (or its array) type (domains lane).
                            @as(i64, outputTypmod(context, n.b)) + @intFromBool(argument.ty != .enum_value)
                        else if (argument.typmod == ast.int2vector_typmod and types.isArray(argument.ty)) 22 else if (argument.typmod == ast.oidvector_typmod and types.isArray(argument.ty)) 30 else if (argument.typmod == ast.pg_node_tree_typmod and argument.ty == .text) 194 else types.typeOid(types.dataTypeOf(argument.ty)),
                    };
                    // A domain value's type is the domain (S071; columns
                    // too, domains lane).
                    if (argument.nominal != 0) n.integer = argument.nominal;
                    n.ty = .regtype;
                    n.constant = false;
                },
                .pg_get_serial_sequence => try bindSignature(context, n, &[_]ast.Type{ .text, .text }, .text, true),
                // pg_collation_for("any") (B11 wave 6): the call's input
                // collation (its argument's; none for a conflict).
                .pg_collation_for => {
                    if (count != 1) return error.UndefinedFunction;
                    const argument = context.node(n.b);
                    n.integer = if (!collation.collatable(argument.ty)) -1 else switch (argument.collation_state) {
                        .implicit, .explicit => argument.collation,
                        else => 0,
                    };
                    n.ty = .text;
                    n.constant = false;
                },
                .acldefault => {
                    try bindSignature(context, n, &[_]ast.Type{ .pg_internal_char, .oid }, types.arrayType(.aclitem).?, true);
                    n.constant = false;
                },
                .pg_table_is_visible, .pg_function_is_visible, .pg_type_is_visible => {
                    try bindSignature(context, n, &[_]ast.Type{.oid}, .boolean, true);
                    n.constant = false;
                },
                .to_tsvector, .to_tsquery, .plainto_tsquery, .phraseto_tsquery => try typeTextSearchFunction(context, n, count),
                .regexp_like => try bindSignature(context, n, if (count == 2) &[_]ast.Type{ .text, .text } else &[_]ast.Type{ .text, .text, .text }, .boolean, true),
                .regexp_match, .regexp_matches, .regexp_replace, .regexp_split_to_array, .regexp_split_to_table, .regexp_count, .regexp_instr, .regexp_substr => {
                    if (ast.setFunction(n.func)) {
                        // Only inside a select-list target (exec expands it).
                        const seen = scope.set_calls orelse return error.UnsupportedStatement;
                        seen.* +|= 1;
                    }
                    try typeRegexFunction(context, n, count);
                },
                .substring_regex, .substring_similar => try typeRegexFunction(context, n, count),
                .tsvector_length, .ts_strip, .ts_setweight, .tsvector_to_array, .array_to_tsvector, .ts_delete, .ts_filter, .ts_numnode, .ts_querytree => try typeTextSearchUtility(context, n, count),
                .json_query_function, .is_json, .json_constructor => return error.UnsupportedStatement, // bound before the arguments
                .jsonb_path_query => {
                    const seen = scope.set_calls orelse return error.UnsupportedStatement;
                    seen.* +|= 1;
                    try typeJsonFunction(context, n, count);
                },
                .similar_to_escape => try bindSignature(context, n, if (count == 1) &[_]ast.Type{.text} else &[_]ast.Type{ .text, .text }, .text, true),
                .point_constructor => try bindSignature(context, n, &[_]ast.Type{ .float8, .float8 }, .point, true),
                .box_constructor => try bindSignature(context, n, &[_]ast.Type{ .point, .point }, .box, true),
                .area, .width, .height => try bindSignature(context, n, &[_]ast.Type{.box}, .float8, true),
                .center => try bindSignature(context, n, &[_]ast.Type{.box}, .point, true),
                .inet_host, .masklen, .inet_family, .inet_network, .broadcast, .netmask => {
                    // One inet argument (cidr converts implicitly).
                    if (count != 1) return error.UndefinedFunction;
                    n.b = try convert(context, n.b, .inet, -1, .implicit);
                    if (context.node(n.b).ty != .inet) return error.UndefinedFunction;
                    n.ty = switch (n.func) {
                        .inet_host => .text,
                        .masklen, .inet_family => .int4,
                        .inet_network => .cidr,
                        else => .inet,
                    };
                    n.constant = isConstant(context, n.b);
                },
            }
        }

        fn geometricType(ty: ast.Type) bool {
            return ty == .point or ty == .box;
        }

        /// point <-> point (float8), point ~= point, box ~= box, box @>
        /// point, point <@ box and box && box; an untyped side takes the
        /// operator's other operand type.
        fn geometricOperator(context: *const Context, n: *ast.Node) Error!void {
            const wanted: [2]ast.Type = switch (n.op) {
                .contains => .{ .box, .point },
                .contained => .{ .point, .box },
                .overlap => .{ .box, .box },
                .distance => .{ .point, .point },
                .same => blk: {
                    const known = if (context.node(n.a).ty != .unknown) context.node(n.a).ty else context.node(n.b).ty;
                    if (!geometricType(known)) return error.UndefinedFunction;
                    break :blk .{ known, known };
                },
                else => return error.UndefinedFunction,
            };
            for ([_]*u16{ &n.a, &n.b }, wanted) |side, target| {
                if (context.node(side.*).ty == .unknown) try coerce(context, side.*, target);
                if (context.node(side.*).ty != target) return error.UndefinedFunction;
            }
            n.ty = if (n.op == .distance) .float8 else .boolean;
        }

        fn networkType(ty: ast.Type) bool {
            return ty == .inet or ty == .cidr;
        }

        // ---- types-ext lane (B11 wave 4) -----------------------------------------

        /// Overloads chosen by argument type: trunc(macaddr[8]).
        fn extFunctionOverload(context: *const Context, n: *ast.Node, count: usize) void {
            if (count == 0) return;
            const first = context.node(n.b).ty;
            if (n.func == .trunc and count == 1 and (first == .macaddr or first == .macaddr8)) n.func = .mac_trunc;
            // The range accessors over a multirange.
            if (count == 1 and multirange_module.isMultirange(first)) {
                const which: ?ast.MultirangeFn = switch (n.func) {
                    .lower, .range_lower => .lower,
                    .upper, .range_upper => .upper,
                    .isempty => .isempty,
                    .lower_inc => .lower_inc,
                    .upper_inc => .upper_inc,
                    .lower_inf => .lower_inf,
                    .upper_inf => .upper_inf,
                    else => null,
                };
                if (which) |code| {
                    n.func = .mr_call;
                    n.integer = @intFromEnum(code);
                }
            }
            // area/center/length/point/box over the other geometric types.
            const geometric_argument = first == .lseg or first == .line or first == .path or first == .polygon or first == .circle;
            switch (n.func) {
                .area, .center, .char_length => if (geometric_argument) {
                    n.func = .geo_call;
                },
                .point_constructor => if (count == 1) {
                    n.func = .geo_call;
                },
                .box_constructor => if (count == 1) {
                    n.func = .geo_call;
                },
                else => {},
            }
        }

        fn extArgument(context: *const Context, id: u16, wanted: ast.Type) Error!u16 {
            const ty = context.node(id).ty;
            if (ty == .unknown) {
                try coerce(context, id, wanted);
                return id;
            }
            if (ty != wanted and !value.castable(ty, wanted, .implicit)) return error.UndefinedFunction;
            return convert(context, id, wanted, -1, .implicit);
        }

        /// The network and macaddr8 functions of the types-ext lane.
        fn typeExtFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            switch (n.func) {
                .inet_abbrev => {
                    // abbrev(inet) and abbrev(cidr): a cidr keeps its type.
                    if (count != 1) return error.UndefinedFunction;
                    if (context.node(n.b).ty != .cidr) n.b = try extArgument(context, n.b, .inet);
                    n.ty = .text;
                },
                .set_masklen => {
                    if (count != 2) return error.UndefinedFunction;
                    const second = context.node(n.b).next;
                    context.node(n.b).next = none;
                    if (context.node(n.b).ty != .cidr) n.b = try extArgument(context, n.b, .inet);
                    context.node(n.b).next = try extArgument(context, second, .int4);
                    n.ty = context.node(n.b).ty;
                },
                .hostmask => try bindSignature(context, n, &[_]T{.inet}, .inet, true),
                .inet_merge => try bindSignature(context, n, &[_]T{ .inet, .inet }, .cidr, true),
                .inet_same_family => try bindSignature(context, n, &[_]T{ .inet, .inet }, .boolean, true),
                .macaddr8_set7bit => try bindSignature(context, n, &[_]T{.macaddr8}, .macaddr8, true),
                .to_macaddr8 => try bindSignature(context, n, &[_]T{.macaddr}, .macaddr8, true),
                .to_macaddr => try bindSignature(context, n, &[_]T{.macaddr8}, .macaddr, true),
                .mac_trunc => {
                    const ty = context.node(n.b).ty;
                    try bindSignature(context, n, &[_]T{ty}, ty, true);
                },
                else => unreachable,
            }
            n.constant = listConstant(context, n.b);
        }

        /// geo_call: the GeoFn from the call's name, typed per overload.
        fn typeGeometryFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            const name = toName(context, n.name);
            const which = std.meta.stringToEnum(ast.GeoFn, name.slice()) orelse
                (if (types.same(name.slice(), "char_length") or types.same(name.slice(), "character_length")) ast.GeoFn.length else return error.UndefinedFunction);
            n.integer = @intFromEnum(which);
            const first: T = if (count >= 1) context.node(n.b).ty else .unknown;
            const second: T = if (count >= 2) context.node(context.node(n.b).next).ty else .unknown;
            const one = count == 1;
            switch (which) {
                .area => if (one and (first == .circle or first == .path)) try bindSignature(context, n, &[_]T{first}, .float8, true) else return error.UndefinedFunction,
                .center => if (one and first == .circle) try bindSignature(context, n, &[_]T{.circle}, .point, true) else return error.UndefinedFunction,
                .length => if (one and (first == .lseg or first == .path)) try bindSignature(context, n, &[_]T{first}, .float8, true) else return error.UndefinedFunction,
                .npoints => if (one and (first == .path or first == .polygon)) try bindSignature(context, n, &[_]T{first}, .int4, true) else return error.UndefinedFunction,
                .radius, .diameter => try bindSignature(context, n, &[_]T{.circle}, .float8, true),
                .isclosed, .isopen => try bindSignature(context, n, &[_]T{.path}, .boolean, true),
                .pclose, .popen => try bindSignature(context, n, &[_]T{.path}, .path, true),
                .slope => try bindSignature(context, n, &[_]T{ .point, .point }, .float8, true),
                .diagonal => try bindSignature(context, n, &[_]T{.box}, .lseg, true),
                .bound_box => try bindSignature(context, n, &[_]T{ .box, .box }, .box, true),
                .box => if (one and (first == .point or first == .circle or first == .polygon)) try bindSignature(context, n, &[_]T{first}, .box, true) else return error.UndefinedFunction,
                .circle => if (count == 2) try bindSignature(context, n, &[_]T{ .point, .float8 }, .circle, true) else if (one and (first == .box or first == .polygon)) try bindSignature(context, n, &[_]T{first}, .circle, true) else return error.UndefinedFunction,
                .line => try bindSignature(context, n, &[_]T{ .point, .point }, .line, true),
                .lseg => if (count == 2) try bindSignature(context, n, &[_]T{ .point, .point }, .lseg, true) else try bindSignature(context, n, &[_]T{.box}, .lseg, true),
                .path => try bindSignature(context, n, &[_]T{.polygon}, .path, true),
                .polygon => if (count == 2) try bindSignature(context, n, &[_]T{ .int4, .circle }, .polygon, true) else if (one and (first == .box or first == .circle or first == .path)) try bindSignature(context, n, &[_]T{first}, .polygon, true) else return error.UndefinedFunction,
                .point => if (one and (first == .box or first == .circle or first == .lseg or first == .polygon)) try bindSignature(context, n, &[_]T{first}, .point, true) else return error.UndefinedFunction,
                .ishorizontal, .isvertical => if (count == 2) try bindSignature(context, n, &[_]T{ .point, .point }, .boolean, true) else if (one and (first == .lseg or first == .line)) try bindSignature(context, n, &[_]T{first}, .boolean, true) else return error.UndefinedFunction,
                .isparallel, .isperp => {
                    const kind: T = if (first == .line or second == .line) .line else .lseg;
                    try bindSignature(context, n, &[_]T{ kind, kind }, .boolean, true);
                },
                .pt_contained_circle => try bindSignature(context, n, &[_]T{ .point, .circle }, .boolean, true),
                .pt_contained_poly => try bindSignature(context, n, &[_]T{ .point, .polygon }, .boolean, true),
            }
        }

        /// SQL/XML publishing: XMLCONCAT arguments are xml (untyped ones
        /// read as xml; others 42804), XMLCOMMENT text, XMLPI content text,
        /// XMLROOT (xml, text); attribute names of one element are unique
        /// (42601). Every result is xml.
        fn typeXmlFunction(context: *const Context, n: *ast.Node) Error!void {
            switch (n.func) {
                .xmlconcat => {
                    if (n.b == none) return error.Syntax;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        if (context.node(item).ty == .unknown) try coerce(context, item, .xml);
                        if (context.node(item).ty != .xml) return error.TypeMismatch;
                    }
                },
                .xmlcomment => try bindSignature(context, n, &[_]ast.Type{.text}, .xml, true),
                .xmlpi => {
                    const content = context.node(n.b).next;
                    if (content != none) {
                        context.node(n.b).next = try convert(context, content, .text, -1, .implicit);
                        if (context.node(context.node(n.b).next).ty != .text) return error.UndefinedFunction;
                    }
                },
                .xmlroot => {
                    if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .xml);
                    if (context.node(n.b).ty != .xml) return error.TypeMismatch;
                    const version = context.node(n.b).next;
                    if (version != none) {
                        const converted = try convert(context, version, .text, -1, .implicit);
                        context.node(n.b).next = converted;
                        if (context.node(converted).ty != .text) return error.UndefinedFunction;
                    }
                },
                .xmlelement, .xmlforest => {
                    // Unique attribute names (XMLELEMENT only).
                    const attributes: usize = if (n.func == .xmlelement) @intCast(n.integer) else 0;
                    var outer = if (n.func == .xmlelement) context.node(n.b).next else none;
                    for (0..attributes) |index| {
                        var inner = context.node(outer).next;
                        for (index + 1..attributes) |_| {
                            if (types.same(toName(context, context.node(outer).name).slice(), toName(context, context.node(inner).name).slice())) return error.Syntax;
                            inner = context.node(inner).next;
                        }
                        outer = context.node(outer).next;
                    }
                },
                else => unreachable,
            }
            n.ty = .xml;
            n.constant = false;
        }

        fn multirangeOfType(ty: ast.Type) ?ast.Type {
            const data = multirange_module.ofRange(types.dataTypeOf(ty)) orelse return null;
            return types.typeOfData(data);
        }

        fn rangeOfMultirange(ty: ast.Type) ast.Type {
            return types.typeOfData(multirange_module.rangeOf(types.dataTypeOf(ty)).?);
        }

        /// Multirange constructors and functions.
        fn typeMultirangeFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            switch (n.func) {
                .multirange_constructor => {
                    const name = toName(context, n.name);
                    const data = types.typeByCatalogName(name.slice()) orelse return error.UndefinedFunction;
                    const result = types.typeOfData(data);
                    const range = rangeOfMultirange(result);
                    var item = n.b;
                    var previous: u16 = none;
                    while (item != none) {
                        const next = context.node(item).next;
                        context.node(item).next = none;
                        const ty = context.node(item).ty;
                        if (ty != .unknown and ty != range) return error.UndefinedFunction;
                        const converted = try convert(context, item, range, -1, .implicit);
                        if (previous == none) n.b = converted else context.node(previous).next = converted;
                        context.node(converted).next = next;
                        previous = converted;
                        item = next;
                    }
                    n.ty = result;
                    n.integer = @intCast(count);
                },
                .multirange_of => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = context.node(n.b).ty;
                    if (ty == .unknown) return error.TypeMismatch;
                    n.ty = multirangeOfType(ty) orelse return error.UndefinedFunction;
                },
                .range_merge => {
                    const ty = context.node(n.b).ty;
                    if (count == 1) {
                        if (!multirange_module.isMultirange(ty)) return error.UndefinedFunction;
                        n.ty = rangeOfMultirange(ty);
                    } else if (count == 2) {
                        const other = context.node(context.node(n.b).next).ty;
                        const range = if (ty != .unknown) ty else other;
                        if (!types.isRange(range)) return error.UndefinedFunction;
                        try bindSignature(context, n, &[_]ast.Type{ range, range }, range, true);
                    } else return error.UndefinedFunction;
                },
                .mr_call => {
                    const which: ast.MultirangeFn = @enumFromInt(n.integer);
                    const ty = context.node(n.b).ty;
                    n.ty = switch (which) {
                        .lower, .upper => types.rangeSubtype(rangeOfMultirange(ty)).?,
                        else => .boolean,
                    };
                },
                else => unreachable,
            }
            n.constant = listConstant(context, n.b);
        }

        /// Multirange operators: @> <@ && << >> &< &> -|- with a multirange
        /// on either side (a range or, for containment, an element on the
        /// other) and + - * between multiranges of one type.
        fn multirangeOperator(context: *const Context, n: *ast.Node) Error!bool {
            var left = context.node(n.a).ty;
            var right = context.node(n.b).ty;
            const left_mr = multirange_module.isMultirange(left);
            const right_mr = multirange_module.isMultirange(right);
            if (!left_mr and !right_mr) return false;
            const set = if (left_mr) left else right;
            const range = rangeOfMultirange(set);
            const subtype = types.rangeSubtype(range).?;
            switch (n.op) {
                .contains, .contained, .overlap, .shift_left, .shift_right, .over_left, .over_right, .adjacent, .add, .sub, .mul => {},
                else => return false,
            }
            if (left == .unknown) {
                try coerce(context, n.a, set);
                left = set;
            }
            if (right == .unknown) {
                try coerce(context, n.b, set);
                right = set;
            }
            for ([_]ast.Type{ left, right }, [_]bool{ true, false }) |ty, is_left| {
                if (ty == set or ty == range) continue;
                // An element: @> on the right, <@ on the left.
                const element_side = (n.op == .contains and !is_left) or (n.op == .contained and is_left);
                if (element_side and (ty == subtype or value.castable(ty, subtype, .implicit))) continue;
                return error.UndefinedFunction;
            }
            if ((n.op == .add or n.op == .sub or n.op == .mul) and (left != set or right != set)) return error.UndefinedFunction;
            if (left != set and left != range) n.a = try convert(context, n.a, subtype, -1, .implicit);
            if (right != set and right != range) n.b = try convert(context, n.b, subtype, -1, .implicit);
            extOperatorCall(context, n, n.a, n.b, if (n.op == .add or n.op == .sub or n.op == .mul) set else .boolean);
            return true;
        }

        fn newGeometry(ty: ast.Type) bool {
            return ty == .lseg or ty == .line or ty == .path or ty == .polygon or ty == .circle;
        }

        /// One geometric operator signature: left, op, right -> result.
        const GeoOperator = struct { left: ast.Type, op: ast.Op, right: ast.Type, result: ast.Type };
        const geo_operators = blk: {
            const T = ast.Type;
            var list: []const GeoOperator = &.{};
            for ([_]ast.Op{ .add, .sub, .mul, .div }) |op| {
                list = list ++ [_]GeoOperator{
                    .{ .left = T.point, .op = op, .right = T.point, .result = T.point },
                    .{ .left = T.box, .op = op, .right = T.point, .result = T.box },
                    .{ .left = T.circle, .op = op, .right = T.point, .result = T.circle },
                    .{ .left = T.path, .op = op, .right = T.point, .result = T.path },
                };
            }
            list = list ++ [_]GeoOperator{.{ .left = T.path, .op = .add, .right = T.path, .result = T.path }};
            for ([_]ast.Op{ .eq, .lt, .gt, .le, .ge }) |op| {
                list = list ++ [_]GeoOperator{
                    .{ .left = T.box, .op = op, .right = T.box, .result = T.boolean },
                    .{ .left = T.circle, .op = op, .right = T.circle, .result = T.boolean },
                    .{ .left = T.lseg, .op = op, .right = T.lseg, .result = T.boolean },
                    .{ .left = T.path, .op = op, .right = T.path, .result = T.boolean },
                };
            }
            list = list ++ [_]GeoOperator{
                .{ .left = T.circle, .op = .ne, .right = T.circle, .result = T.boolean },
                .{ .left = T.lseg, .op = .ne, .right = T.lseg, .result = T.boolean },
                .{ .left = T.point, .op = .ne, .right = T.point, .result = T.boolean },
                .{ .left = T.line, .op = .eq, .right = T.line, .result = T.boolean },
                .{ .left = T.circle, .op = .same, .right = T.circle, .result = T.boolean },
                .{ .left = T.polygon, .op = .same, .right = T.polygon, .result = T.boolean },
            };
            const distances = [_][2]T{
                .{ T.point, T.circle }, .{ T.circle, T.point }, .{ T.circle, T.circle }, .{ T.point, T.lseg }, .{ T.lseg, T.point },
                .{ T.point, T.line },   .{ T.line, T.point },   .{ T.point, T.box },     .{ T.box, T.point },   .{ T.line, T.line },
                .{ T.point, T.path },   .{ T.path, T.point },   .{ T.point, T.polygon }, .{ T.polygon, T.point },
            };
            for (distances) |pair| list = list ++ [_]GeoOperator{.{ .left = pair[0], .op = .distance, .right = pair[1], .result = T.float8 }};
            list = list ++ [_]GeoOperator{
                .{ .left = T.circle, .op = .contains, .right = T.point, .result = T.boolean },
                .{ .left = T.circle, .op = .contains, .right = T.circle, .result = T.boolean },
                .{ .left = T.polygon, .op = .contains, .right = T.point, .result = T.boolean },
                .{ .left = T.path, .op = .contains, .right = T.point, .result = T.boolean },
                .{ .left = T.box, .op = .contains, .right = T.box, .result = T.boolean },
                .{ .left = T.point, .op = .contained, .right = T.circle, .result = T.boolean },
                .{ .left = T.circle, .op = .contained, .right = T.circle, .result = T.boolean },
                .{ .left = T.point, .op = .contained, .right = T.polygon, .result = T.boolean },
                .{ .left = T.point, .op = .contained, .right = T.path, .result = T.boolean },
                .{ .left = T.point, .op = .contained, .right = T.lseg, .result = T.boolean },
                .{ .left = T.point, .op = .contained, .right = T.line, .result = T.boolean },
                .{ .left = T.box, .op = .contained, .right = T.box, .result = T.boolean },
                .{ .left = T.circle, .op = .overlap, .right = T.circle, .result = T.boolean },
            };
            for ([_]ast.Op{ .shift_left, .shift_right, .over_left, .over_right }) |op| {
                list = list ++ [_]GeoOperator{
                    .{ .left = T.circle, .op = op, .right = T.circle, .result = T.boolean },
                    .{ .left = T.box, .op = op, .right = T.box, .result = T.boolean },
                };
            }
            const array: [list.len]GeoOperator = list[0..list.len].*;
            break :blk array;
        };

        /// Geometric operators of geo_ops.c beyond point/box's original set;
        /// an untyped operand takes the other's type when that signature
        /// exists, else the single signature's.
        fn geometryOperator(context: *const Context, n: *ast.Node) Error!bool {
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (!value.geometryType(left) and !value.geometryType(right)) return false;
            if (!newGeometry(left) and !newGeometry(right)) {
                // point/box: only the operators the original lane lacked.
                const original = switch (n.op) {
                    .distance => left != .box and right != .box,
                    .same, .overlap => true,
                    .contains => left == .box and right != .box,
                    .contained => left != .box and right == .box,
                    else => false,
                };
                if (original) return false;
                if (n.op == .eq or n.op == .lt or n.op == .gt or n.op == .le or n.op == .ge or n.op == .ne) {
                    if (!(left == .box or right == .box or ((left == .point or right == .point) and n.op == .ne))) return false;
                }
            }
            var match: ?GeoOperator = null;
            var candidates: usize = 0;
            for (geo_operators) |signature| {
                if (signature.op != n.op) continue;
                if (left != .unknown and signature.left != left) continue;
                if (right != .unknown and signature.right != right) continue;
                if (left == .unknown and right != .unknown and signature.left == right) {
                    match = signature;
                    candidates = 1;
                    break;
                }
                if (right == .unknown and left != .unknown and signature.right == left) {
                    match = signature;
                    candidates = 1;
                    break;
                }
                match = signature;
                candidates += 1;
            }
            const found = match orelse return error.UndefinedFunction;
            if (candidates > 1) return error.AmbiguousFunction;
            if (left == .unknown) try coerce(context, n.a, found.left);
            if (right == .unknown) try coerce(context, n.b, found.right);
            extOperatorCall(context, n, n.a, n.b, found.result);
            return true;
        }

        fn macType(ty: ast.Type) bool {
            return ty == .macaddr or ty == .macaddr8;
        }

        /// Rewrites a bound operator node into an ext_op call over `left`
        /// (and `right`), named ?column?.
        fn extOperatorCall(context: *const Context, n: *ast.Node, left: u16, right: u16, result: ast.Type) void {
            context.node(left).next = right;
            if (right != none) context.node(right).next = none;
            n.integer = @intFromEnum(n.op);
            n.kind = .function;
            n.func = .ext_op;
            n.a = none;
            n.b = left;
            n.name = .{};
            n.ty = result;
            n.constant = isConstant(context, left) and (right == none or isConstant(context, right));
        }

        /// Binary operators over the types-ext types: inet + int8, int8 +
        /// inet, inet - int8, inet - inet, & and | over inet / macaddr /
        /// macaddr8. Returns false for every other operand type.
        fn extOperator(context: *const Context, n: *ast.Node) Error!bool {
            const T = ast.Type;
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            switch (n.op) {
                .add, .sub => {
                    if (!networkType(left) and !(n.op == .add and networkType(right))) return false;
                    if (networkType(left)) {
                        const a = try convert(context, n.a, .inet, -1, .implicit);
                        // inet - unknown is inet - inet; otherwise an integer.
                        const other: T = if (n.op == .sub and (right == .unknown or networkType(right))) .inet else .int8;
                        if (right != .unknown and other == .int8 and !value.integral(right)) return error.UndefinedFunction;
                        const b = try extArgument(context, n.b, other);
                        extOperatorCall(context, n, a, b, if (other == .inet) .int8 else .inet);
                        return true;
                    }
                    if (left != .unknown and !value.integral(left)) return error.UndefinedFunction;
                    const a = try extArgument(context, n.a, .int8);
                    const b = try convert(context, n.b, .inet, -1, .implicit);
                    extOperatorCall(context, n, a, b, .inet);
                    return true;
                },
                .bit_and, .bit_or => {
                    const known = if (left != .unknown) left else right;
                    if (!networkType(known) and !macType(known)) return false;
                    const target: T = if (networkType(known)) .inet else known;
                    for ([_]T{ left, right }) |ty| if (ty != .unknown and ty != target and !(target == .inet and networkType(ty))) return error.UndefinedFunction;
                    const a = try extArgument(context, n.a, target);
                    const b = try extArgument(context, n.b, target);
                    extOperatorCall(context, n, a, b, target);
                    return true;
                },
                else => return false,
            }
        }

        /// ~inet, ~macaddr, ~macaddr8.
        fn extUnary(context: *const Context, n: *ast.Node) Error!bool {
            if (n.op != .bit_not) return false;
            const ty = context.node(n.a).ty;
            if (!networkType(ty) and !macType(ty)) return false;
            const operand = if (networkType(ty)) try convert(context, n.a, .inet, -1, .implicit) else n.a;
            extOperatorCall(context, n, operand, none, if (networkType(ty)) .inet else ty);
            return true;
        }

        /// inet << <<= >> >>= && inet (cidr converts implicitly; an untyped
        /// side is inet).
        fn networkOperator(context: *const Context, n: *ast.Node) Error!void {
            if (context.node(n.a).ty == .unknown) try coerce(context, n.a, .inet);
            if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .inet);
            if (!networkType(context.node(n.a).ty) or !networkType(context.node(n.b).ty)) return error.UndefinedFunction;
            n.a = try convert(context, n.a, .inet, -1, .implicit);
            n.b = try convert(context, n.b, .inet, -1, .implicit);
            n.ty = .boolean;
        }

        // ---- ranges (B11 advanced types) ------------------------------------

        fn rangeNamed(context: *const Context, n: *const ast.Node) ?ast.Type {
            const name = toName(context, n.name);
            for ([_]ast.Type{ .int4range, .int8range, .numrange, .daterange, .tsrange, .tstzrange }) |ty| {
                if (types.same(name.slice(), types.typeInfo(types.dataTypeOf(ty)).name)) return ty;
            }
            return null;
        }

        fn typeRangeFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            if (n.func == .range_constructor) {
                // range(lower, upper [, flags]): bounds in the subtype.
                const range_type = rangeNamed(context, n) orelse return error.UndefinedFunction;
                const subtype = types.rangeSubtype(range_type).?;
                if (count != 2 and count != 3) return error.UndefinedFunction;
                var first = n.b;
                var second = context.node(first).next;
                var third = context.node(second).next;
                first = try convert(context, first, subtype, -1, .implicit);
                second = try convert(context, second, subtype, -1, .implicit);
                if (third != none) third = try convert(context, third, .text, -1, .implicit);
                if (third != none and !value.stringType(context.node(third).ty)) return error.UndefinedFunction;
                context.node(first).next = second;
                context.node(second).next = third;
                if (third != none) context.node(third).next = none;
                n.b = first;
                n.ty = range_type;
                n.constant = listConstant(context, n.b);
                return;
            }
            if (count != 1) return error.UndefinedFunction;
            const ty = context.node(n.b).ty;
            if (ty == .unknown) return error.TypeMismatch;
            const subtype = types.rangeSubtype(ty) orelse return error.UndefinedFunction;
            n.ty = switch (n.func) {
                .range_lower, .range_upper => subtype,
                else => .boolean,
            };
            n.constant = isConstant(context, n.b);
        }

        /// Range operators: both operands one range type (an untyped side
        /// takes the other's); @> and <@ also take an element of the
        /// subtype. + * - give the range type, the others boolean.
        fn rangeOperator(context: *const Context, n: *ast.Node) Error!void {
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (n.op == .contains and types.isRange(left) and right != .unknown and !types.isRange(right)) {
                n.b = try convert(context, n.b, types.rangeSubtype(left).?, -1, .implicit);
                n.ty = .boolean;
                return;
            }
            if (n.op == .contained and types.isRange(right) and left != .unknown and !types.isRange(left)) {
                n.a = try convert(context, n.a, types.rangeSubtype(right).?, -1, .implicit);
                n.ty = .boolean;
                return;
            }
            if (left == .unknown) try coerce(context, n.a, right);
            if (right == .unknown) try coerce(context, n.b, left);
            const ty = context.node(n.a).ty;
            if (!types.isRange(ty) or context.node(n.b).ty != ty) return error.UndefinedFunction;
            n.ty = switch (n.op) {
                .add, .sub, .mul => ty,
                .contains, .contained, .overlap, .shift_left, .shift_right, .over_left, .over_right, .adjacent => .boolean,
                else => return error.UndefinedFunction,
            };
        }

        // ---- arrays (B11 advanced types) ------------------------------------

        const ArrayConcat = enum { operator, cat, append, prepend };

        /// The array type of `||` / array_cat / array_append / array_prepend
        /// (anycompatiblearray with anycompatiblearray or anycompatible),
        /// converting both operands. An untyped operand of `||` or array_cat
        /// is the other operand's array type.
        fn arrayConcatTypes(context: *const Context, first: *u16, second: *u16, kind_in: ArrayConcat) Error!ast.Type {
            const left = context.node(first.*).ty;
            const right = context.node(second.*).ty;
            const kind: ArrayConcat = if (kind_in != .operator) kind_in else if (types.isArray(left))
                (if (types.isArray(right) or right == .unknown) ArrayConcat.cat else .append)
            else if (left == .unknown) .cat else .prepend;
            switch (kind) {
                .cat => {
                    if (left == .unknown and right == .unknown) return error.TypeMismatch;
                    const array_ty = if (left == .unknown) right else if (right == .unknown) left else value.common(left, right) orelse return error.UndefinedFunction;
                    if (!types.isArray(array_ty)) return error.UndefinedFunction;
                    first.* = try convert(context, first.*, array_ty, -1, .implicit);
                    second.* = try convert(context, second.*, array_ty, -1, .implicit);
                    return array_ty;
                },
                .append, .prepend => {
                    const array_at = if (kind == .append) first else second;
                    const element_at = if (kind == .append) second else first;
                    const array_ty = context.node(array_at.*).ty;
                    const element_ty = context.node(element_at.*).ty;
                    if (array_ty != .unknown and !types.isArray(array_ty)) return error.UndefinedFunction;
                    if (types.isArray(element_ty)) return error.UndefinedFunction;
                    const element = if (array_ty == .unknown)
                        (if (element_ty == .unknown) return error.TypeMismatch else element_ty)
                    else if (element_ty == .unknown) types.elementType(array_ty).? else value.common(types.elementType(array_ty).?, element_ty) orelse return error.UndefinedFunction;
                    const result = types.arrayType(element) orelse return error.UndefinedFunction;
                    array_at.* = try convert(context, array_at.*, result, -1, .implicit);
                    element_at.* = try convert(context, element_at.*, element, -1, .implicit);
                    return result;
                },
                .operator => unreachable,
            }
        }

        /// The composite type the record (or record[]) elements of an ARRAY
        /// constructor share: the first composite type among them, which
        /// row constructors take; another composite type is 42804. -1 when
        /// every element is an anonymous record.
        fn commonElementTypmod(context: *const Context, n: *ast.Node) Error!i32 {
            var typmod: i32 = -1;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                const element = context.node(item);
                if (element.ty == .unknown) continue;
                if (element.typmod > 0 and element.kind != .row_constructor) {
                    // Another composite type has no cast to the first (42846).
                    if (typmod > 0 and typmod != element.typmod) return error.CannotCoerce;
                    typmod = element.typmod;
                }
            }
            var link: *u16 = &n.b;
            while (link.* != none) {
                const id = link.*;
                const after = context.node(id).next;
                const element = context.node(id);
                var converted = id;
                if (element.ty == .unknown) {
                    // An untyped literal reads as the composite type (or array).
                    if (typmod <= 0) return error.UnsupportedStatement;
                    converted = try convert(context, id, if (types.isArray(n.ty)) n.ty else .record, typmod, .implicit);
                } else if (element.ty == .record or types.recordArray(element.ty)) {
                    if (element.kind == .row_constructor and element.typmod <= 0 and typmod > 0) {
                        converted = try convertRecord(context, id, .record, typmod, .implicit);
                    } else if (element.kind == .row_constructor) try anonymousFields(context, id);
                } else return error.TypeMismatch;
                context.node(converted).next = after;
                link.* = converted;
                link = &context.node(converted).next;
            }
            return typmod;
        }

        /// The composite type of a record[] array_append / array_cat / ||
        /// result (records lane): its operands' (-1 otherwise).
        fn recordArrayTypmod(context: *const Context, ty: ast.Type, first: u16, second: u16) i32 {
            if (!types.recordArray(ty)) return -1;
            for ([_]u16{ first, second }) |operand| {
                const node = context.node(operand);
                if ((node.ty == .record or types.recordArray(node.ty)) and node.typmod > 0) return node.typmod;
            }
            return -1;
        }

        /// anyarray @> <@ && anyarray: one array type (an untyped side
        /// takes the other's); unknown on both sides is ambiguous.
        fn arrayContainment(context: *const Context, n: *ast.Node) Error!void {
            const left = context.node(n.a).ty;
            const right = context.node(n.b).ty;
            if (left == .unknown and right == .unknown) return error.AmbiguousFunction;
            if (left == .unknown) try coerce(context, n.a, right);
            if (right == .unknown) try coerce(context, n.b, left);
            const ty = context.node(n.a).ty;
            if (!types.isArray(ty) or context.node(n.b).ty != ty) return error.UndefinedFunction;
            n.ty = .boolean;
        }

        /// An anyarray argument: untyped input cannot resolve the polymorphic
        /// type (42804), other non-array types have no such function (42883).
        fn arrayArgument(context: *const Context, id: u16) Error!void {
            const ty = context.node(id).ty;
            if (ty == .unknown) return error.TypeMismatch;
            if (!types.isArray(ty)) return error.UndefinedFunction;
        }

        /// Converts the `next`-linked list after `owner_first` to `target` in
        /// `mode`, relinking cast nodes in place.
        fn convertTail(context: *const Context, previous_in: u16, target: ast.Type, mode: value.Context) Error!void {
            var previous = previous_in;
            var item = context.node(previous).next;
            while (item != none) {
                const next = context.node(item).next;
                const converted = try convert(context, item, target, -1, mode);
                if (converted != item) {
                    context.node(converted).next = next;
                    context.node(item).next = none;
                    context.node(previous).next = converted;
                }
                previous = converted;
                item = next;
            }
        }

        fn typeArrayFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            switch (n.func) {
                .array_constructor => {
                    // ARRAY[...]: the common type of the elements (untyped
                    // ones are text), or of the sub-arrays (multi-dimensional).
                    if (count == 0) return error.IndeterminateDatatype;
                    var common: ast.Type = .unknown;
                    var nested = false;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        if (types.isArray(context.node(item).ty)) nested = true;
                        try unifyInto(&common, context.node(item).ty);
                    }
                    if (nested) {
                        if (!types.isArray(common)) return error.TypeMismatch;
                        n.b = try convertList(context, n.b, common);
                        n.ty = common;
                    } else if (common == .record) {
                        // An array of composite values (records lane): one
                        // composite type (row constructors take it) or record[].
                        n.typmod = try commonElementTypmod(context, n);
                        n.ty = types.arrayType(.record).?;
                    } else {
                        if (common == .unknown) common = .text;
                        n.b = try convertList(context, n.b, common);
                        n.ty = types.arrayType(common) orelse return error.UndefinedObject;
                    }
                    if (nested and types.recordArray(n.ty)) n.typmod = try commonElementTypmod(context, n);
                    // An enum array's type is its elements' (domains lane).
                    if (types.enumType(common)) n.typmod = listTypmod(context, n.b, common);
                    n.constant = listConstant(context, n.b);
                },
                .array_subscript => {
                    const base_ty = context.node(n.b).ty;
                    if (base_ty == .jsonb) {
                        // jsonb[...] (jsonb_subscript_fetch): integer
                        // subscripts stay int4, the others are text.
                        if (array_module.Subscripts.decode(n.integer).slice()) return error.TypeMismatch;
                        var link = &context.node(n.b).next;
                        while (link.* != none) {
                            const id = link.*;
                            const after = context.node(id).next;
                            const subscript = if (value.integral(context.node(id).ty)) try convert(context, id, .int4, -1, .implicit) else try convert(context, id, .text, -1, .implicit);
                            if (context.node(subscript).ty != .int4 and context.node(subscript).ty != .text) return error.TypeMismatch;
                            link.* = subscript;
                            context.node(subscript).next = after;
                            link = &context.node(subscript).next;
                        }
                        n.ty = .jsonb;
                        n.typmod = -1;
                        n.constant = listConstant(context, n.b);
                        return;
                    }
                    const element: ast.Type = switch (base_ty) {
                        .name => .pg_internal_char,
                        // Fixed-length geometric "arrays" (B11 wave 4).
                        .point, .line => .float8,
                        .box, .lseg => .point,
                        else => types.elementType(base_ty) orelse return error.TypeMismatch,
                    };
                    if (value.geometryType(base_ty) and array_module.Subscripts.decode(n.integer).slice()) return error.UnsupportedStatement;
                    // Subscripts are int4 by assignment (array subscript
                    // must have type integer: 42804).
                    try convertTail(context, n.b, .int4, .assignment);
                    const layout = array_module.Subscripts.decode(n.integer);
                    if (base_ty == .name and layout.slice()) return error.UnsupportedStatement;
                    n.ty = if (layout.slice()) base_ty else element;
                    n.typmod = if (base_ty == .name) -1 else outputTypmod(context, n.b);
                    n.constant = listConstant(context, n.b);
                    // An element of a domain array is a domain value; a
                    // slice keeps the array type (domains lane).
                    const array = context.node(n.b);
                    n.nominal = 0;
                    n.nominal_array = false;
                    if (array.nominal_array) {
                        n.nominal = if (layout.slice()) array.nominal else array.nominal - 1;
                        n.nominal_array = layout.slice();
                    }
                },
                .array_any => {
                    var left = n.b;
                    var right = context.node(left).next;
                    if (context.node(right).ty == .unknown) {
                        const left_ty = context.node(left).ty;
                        try coerce(context, right, types.arrayType(if (left_ty == .unknown) .text else left_ty) orelse return error.UndefinedFunction);
                    }
                    const element = types.elementType(context.node(right).ty) orelse return error.WrongObjectType;
                    if (context.node(left).ty == .unknown) try coerce(context, left, element);
                    const left_ty = context.node(left).ty;
                    if (left_ty == .json or element == .json) return error.UndefinedFunction;
                    if (left_ty != element and !(value.integral(left_ty) and value.integral(element))) {
                        const target = value.comparisonType(left_ty, element) orelse return error.UndefinedFunction;
                        left = try convert(context, left, target, -1, .implicit);
                        if (target != element) right = try convert(context, right, types.arrayType(target) orelse return error.UndefinedFunction, -1, .implicit);
                    }
                    context.node(left).next = right;
                    context.node(right).next = none;
                    n.b = left;
                    n.ty = .boolean;
                    n.constant = isConstant(context, left) and isConstant(context, right);
                },
                .cardinality, .array_ndims, .array_dims => {
                    if (count != 1) return error.UndefinedFunction;
                    try arrayArgument(context, n.b);
                    n.ty = if (n.func == .array_dims) .text else .int4;
                    n.constant = isConstant(context, n.b);
                },
                .array_length, .array_lower, .array_upper => {
                    if (count != 2) return error.UndefinedFunction;
                    try arrayArgument(context, n.b);
                    try convertTail(context, n.b, .int4, .implicit);
                    n.ty = .int4;
                    n.constant = listConstant(context, n.b);
                },
                .array_append, .array_prepend, .array_cat, .array_remove => {
                    if (count != 2) return error.UndefinedFunction;
                    var first = n.b;
                    var second = context.node(first).next;
                    n.ty = try arrayConcatTypes(context, &first, &second, switch (n.func) {
                        .array_append, .array_remove => .append,
                        .array_prepend => .prepend,
                        else => .cat,
                    });
                    context.node(first).next = second;
                    context.node(second).next = none;
                    n.b = first;
                    n.typmod = recordArrayTypmod(context, n.ty, first, second);
                    n.constant = isConstant(context, first) and isConstant(context, second);
                },
                .array_position, .array_positions, .array_width_bucket => {
                    // array_position(anycompatiblearray, anycompatible [, int4]),
                    // width_bucket(anycompatible, anycompatiblearray).
                    if (count != 2 and !(n.func == .array_position and count == 3)) return error.UndefinedFunction;
                    var first = n.b;
                    var second = context.node(first).next;
                    const third = context.node(second).next;
                    context.node(second).next = none;
                    if (n.func == .array_width_bucket) {
                        const array_ty = try arrayConcatTypes(context, &second, &first, .append);
                        const element = types.elementType(array_ty).?;
                        try sortableType(element);
                    } else _ = try arrayConcatTypes(context, &first, &second, .append);
                    context.node(first).next = second;
                    if (third != none) context.node(second).next = try convert(context, third, .int4, -1, .implicit);
                    n.b = first;
                    n.ty = if (n.func == .array_positions) types.arrayType(.int4).? else .int4;
                    n.constant = listConstant(context, n.b);
                },
                .array_replace => {
                    // anycompatiblearray, anycompatible, anycompatible.
                    if (count != 3) return error.UndefinedFunction;
                    const first = n.b;
                    const second = context.node(first).next;
                    const third = context.node(second).next;
                    const array_ty = context.node(first).ty;
                    if (array_ty != .unknown and !types.isArray(array_ty)) return error.UndefinedFunction;
                    var element: ast.Type = if (array_ty == .unknown) .unknown else types.elementType(array_ty).?;
                    for ([_]u16{ second, third }) |id| {
                        if (types.isArray(context.node(id).ty)) return error.UndefinedFunction;
                        unifyInto(&element, context.node(id).ty) catch return error.UndefinedFunction;
                    }
                    if (element == .unknown) return error.TypeMismatch;
                    const result = types.arrayType(element) orelse return error.UndefinedFunction;
                    context.node(second).next = none;
                    context.node(third).next = none;
                    const a = try convert(context, first, result, -1, .implicit);
                    const b = try convert(context, second, element, -1, .implicit);
                    const c = try convert(context, third, element, -1, .implicit);
                    context.node(a).next = b;
                    context.node(b).next = c;
                    n.b = a;
                    n.ty = result;
                    n.constant = listConstant(context, n.b);
                },
                .trim_array, .array_sample => {
                    if (count != 2) return error.UndefinedFunction;
                    try arrayArgument(context, n.b);
                    try convertTail(context, n.b, .int4, .implicit);
                    n.ty = context.node(n.b).ty;
                    n.constant = n.func == .trim_array and listConstant(context, n.b);
                },
                .array_reverse, .array_shuffle => {
                    if (count != 1) return error.UndefinedFunction;
                    try arrayArgument(context, n.b);
                    n.ty = context.node(n.b).ty;
                    n.constant = n.func == .array_reverse and isConstant(context, n.b);
                },
                .array_sort => {
                    // array_sort(anyarray [, descending [, nulls_first]]): the
                    // element type needs an ordering operator (0A000).
                    if (count < 1 or count > 3) return error.UndefinedFunction;
                    try arrayArgument(context, n.b);
                    const element = types.elementType(context.node(n.b).ty).?;
                    // Comparing two elements needs the ordering operator.
                    n.integer = if (sortableType(element)) |_| 0 else |_| 1;
                    try convertTail(context, n.b, .boolean, .implicit);
                    n.ty = context.node(n.b).ty;
                    n.constant = listConstant(context, n.b);
                },
                .array_fill => {
                    // array_fill(anyelement, int4[] [, int4[]]).
                    if (count != 2 and count != 3) return error.UndefinedFunction;
                    const element = context.node(n.b).ty;
                    if (element == .unknown) return error.TypeMismatch;
                    if (types.isArray(element)) return error.UndefinedObject;
                    try convertTail(context, n.b, types.arrayType(.int4).?, .implicit);
                    n.ty = types.arrayType(element) orelse return if (element == .record) error.UnsupportedStatement else error.UndefinedObject;
                    n.constant = listConstant(context, n.b);
                },
                .string_to_array => {
                    if (count != 2 and count != 3) return error.UndefinedFunction;
                    try bindSignature(context, n, if (count == 2) &[_]ast.Type{ .text, .text } else &[_]ast.Type{ .text, .text, .text }, types.arrayType(.text).?, false);
                },
                .array_set => {
                    // UPDATE SET a[...] = v: the base column's array type; an
                    // element is assigned in its element type, a slice as an
                    // array (both by assignment); subscripts are int4.
                    const base = n.b;
                    const base_ty = context.node(base).ty;
                    if (base_ty == .jsonb) return typeJsonbAssignment(context, n);
                    const element = types.elementType(base_ty) orelse return error.TypeMismatch;
                    const layout = array_module.Subscripts.decode(n.integer);
                    const assigned = context.node(base).next;
                    const rest = context.node(assigned).next;
                    context.node(assigned).next = none;
                    const typmod = outputTypmod(context, base);
                    const converted = try convert(context, assigned, if (layout.slice()) base_ty else element, typmod, .assignment);
                    context.node(base).next = converted;
                    context.node(converted).next = rest;
                    try convertTail(context, converted, .int4, .assignment);
                    n.ty = base_ty;
                    n.typmod = typmod;
                    n.constant = false;
                },
                .array_to_string => {
                    if (count != 2 and count != 3) return error.UndefinedFunction;
                    try arrayArgument(context, n.b);
                    try convertTail(context, n.b, .text, .implicit);
                    var item = context.node(n.b).next;
                    while (item != none) : (item = context.node(item).next) if (!value.stringType(context.node(item).ty)) return error.UndefinedFunction;
                    n.ty = .text;
                    n.constant = listConstant(context, n.b);
                },
                else => unreachable,
            }
        }

        /// UPDATE SET j[...] = v over jsonb (jsonb_subscript_transform): the
        /// value as jsonb by assignment; integer subscripts stay int4, the
        /// others are text; slices are 42804.
        fn typeJsonbAssignment(context: *const Context, n: *ast.Node) Error!void {
            const base = n.b;
            const layout = array_module.Subscripts.decode(n.integer);
            if (layout.slice()) return error.TypeMismatch;
            const assigned = context.node(base).next;
            const rest = context.node(assigned).next;
            context.node(assigned).next = none;
            const converted = try convert(context, assigned, .jsonb, -1, .assignment);
            context.node(base).next = converted;
            var link = &context.node(converted).next;
            link.* = rest;
            while (link.* != none) {
                const id = link.*;
                const next = context.node(id).next;
                const subscript = if (value.integral(context.node(id).ty)) try convert(context, id, .int4, -1, .implicit) else try convert(context, id, .text, -1, .implicit);
                if (context.node(subscript).ty != .int4 and context.node(subscript).ty != .text) return error.TypeMismatch;
                link.* = subscript;
                context.node(subscript).next = next;
                link = &context.node(subscript).next;
            }
            n.ty = .jsonb;
            n.typmod = -1;
            n.constant = false;
        }

        fn overlapSignatureScore(input: [4]ast.Type, params: [4]ast.Type) ?u8 {
            var score: u8 = 0;
            for (input, params) |arg, target| {
                if (!value.castable(arg, target, .implicit)) return null;
                if (arg == target) {
                    score += 5; // An exact match outweighs every preferred conversion.
                } else if (target == .timestamptz and value.datetime(arg)) {
                    score += 1;
                }
            }
            return score;
        }

        /// Unknown arguments select a preferred type only if the remaining
        /// signatures agree on the category at every unknown position.
        fn preferOverlapUnknowns(input: [4]ast.Type, candidates: u16) u16 {
            var preferred = candidates;
            for (input, 0..) |arg, position| {
                if (arg != .unknown) continue;
                var datetime: u16 = 0;
                var duration: u16 = 0;
                var zoned: u16 = 0;
                for (catalog.overlap_routines, 0..) |routine, index| {
                    const bit = @as(u16, 1) << @intCast(index);
                    if (candidates & bit == 0) continue;
                    switch (routine.args[position]) {
                        .timestamptz => {
                            datetime |= bit;
                            zoned |= bit;
                        },
                        .interval => duration |= bit,
                        else => datetime |= bit,
                    }
                }
                if (datetime != 0 and duration != 0) return candidates;
                if (zoned != 0) preferred &= zoned;
            }
            return if (preferred == 0) candidates else preferred;
        }

        /// PostgreSQL's final overload heuristic uses the common known type
        /// for unknown arguments if that leaves exactly one implicit match.
        fn inferOverlapUnknowns(input: [4]ast.Type, candidates: u16) u16 {
            var common: ast.Type = .unknown;
            for (input) |arg| {
                if (arg == .unknown) continue;
                if (common != .unknown and common != arg) return 0;
                common = arg;
            }
            if (common == .unknown) return 0;
            var inferred: u16 = 0;
            for (catalog.overlap_routines, 0..) |routine, index| {
                const bit = @as(u16, 1) << @intCast(index);
                if (candidates & bit != 0 and overlapSignatureScore(@splat(common), routine.args) != null) inferred |= bit;
            }
            return inferred;
        }

        fn typeOverlaps(context: *const Context, n: *ast.Node, count: usize) Error!void {
            if (count != 4) return error.UndefinedFunction;
            var input: [4]ast.Type = undefined;
            var item = n.b;
            for (&input) |*arg| {
                arg.* = context.node(item).ty;
                item = context.node(item).next;
            }
            var candidates: u16 = 0;
            var best: u8 = 0;
            for (catalog.overlap_routines, 0..) |routine, index| {
                const score = overlapSignatureScore(input, routine.args) orelse continue;
                if (score < best) continue;
                if (score > best) {
                    candidates = 0;
                    best = score;
                }
                candidates |= @as(u16, 1) << @intCast(index);
            }
            if (candidates == 0) return error.UndefinedFunction;
            if (@popCount(candidates) != 1) candidates = preferOverlapUnknowns(input, candidates);
            if (@popCount(candidates) != 1) candidates = inferOverlapUnknowns(input, candidates);
            if (@popCount(candidates) != 1) return error.AmbiguousFunction;
            const params = catalog.overlap_routines[@ctz(candidates)].args;
            try bindSignature(context, n, &params, .boolean, false);
            const zoned_duration = params[0] == .timestamptz and (params[1] == .interval or params[3] == .interval);
            const local_time_cast = params[0] == .timetz and std.mem.indexOfScalar(ast.Type, &input, .time) != null;
            n.func = if (zoned_duration or local_time_cast) .overlaps_tz else .overlaps;
        }

        /// Date/time functions; timestamptz overloads (date arguments prefer
        /// timestamptz, the datetime category's preferred type) are STABLE.
        fn typeTemporalFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            switch (n.func) {
                .extract, .extract_tz, .date_part, .date_part_tz => {
                    if (count != 2) return error.UndefinedFunction;
                    const source = argumentType(context, n, 1);
                    const extract = n.func == .extract or n.func == .extract_tz;
                    const ty: T = switch (source) {
                        .unknown => return error.AmbiguousFunction,
                        .date => if (extract) .date else .timestamp,
                        .timestamp, .timestamptz, .interval => source,
                        else => return error.UndefinedFunction,
                    };
                    try bindSignature(context, n, &[_]T{ .text, ty }, if (extract) .numeric else .float8, true);
                    n.func = if (ty == .timestamptz) (if (extract) .extract_tz else .date_part_tz) else (if (extract) .extract else .date_part);
                },
                .date_trunc, .date_trunc_tz => {
                    if (count != 2) return error.UndefinedFunction;
                    const source = argumentType(context, n, 1);
                    const ty: T = switch (source) {
                        .unknown => return error.AmbiguousFunction,
                        .date, .timestamptz => .timestamptz,
                        .timestamp, .interval => source,
                        else => return error.UndefinedFunction,
                    };
                    try bindSignature(context, n, &[_]T{ .text, ty }, ty, true);
                    n.func = if (ty == .timestamptz) .date_trunc_tz else .date_trunc;
                },
                .date_bin => {
                    if (count != 3 or context.dialect != .postgres) return error.UndefinedFunction;
                    const source = argumentType(context, n, 1);
                    const origin = argumentType(context, n, 2);
                    // A zoned argument requires the zoned overload. Otherwise
                    // an exact timestamp match wins before the preferred type.
                    const zoned = source == .timestamptz or origin == .timestamptz;
                    const exact_plain = source == .timestamp or origin == .timestamp;
                    const ty: T = if (!zoned and exact_plain) .timestamp else .timestamptz;
                    try bindSignature(context, n, &[_]T{ .interval, ty, ty }, ty, true);
                },
                .age, .age_tz => {
                    if (count != 1 and count != 2) return error.UndefinedFunction;
                    var zoned = false;
                    var plain = false;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) switch (context.node(item).ty) {
                        .timestamptz => zoned = true,
                        .timestamp => plain = true,
                        .date, .unknown => {},
                        else => return error.UndefinedFunction,
                    };
                    const ty: T = if (zoned or !plain) .timestamptz else .timestamp;
                    try bindSignature(context, n, if (count == 1) &[_]T{ty} else &[_]T{ ty, ty }, .interval, true);
                    // age(x) measures from current_date: STABLE.
                    n.func = if (ty == .timestamptz or count == 1) .age_tz else .age;
                },
                .justify_days, .justify_hours, .justify_interval => try bindSignature(context, n, &[_]T{.interval}, .interval, true),
                .make_date => try bindSignature(context, n, &[_]T{ .int4, .int4, .int4 }, .date, true),
                .make_timestamp => try bindSignature(context, n, &[_]T{ .int4, .int4, .int4, .int4, .int4, .float8 }, .timestamp, true),
                .isfinite => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = argumentType(context, n, 0);
                    switch (ty) {
                        .unknown => return error.AmbiguousFunction,
                        .date, .timestamp, .timestamptz, .interval => {},
                        else => return error.UndefinedFunction,
                    }
                    try bindSignature(context, n, &[_]T{ty}, .boolean, true);
                },
                else => unreachable,
            }
        }

        /// numeric when any argument is numeric and none is real/double,
        /// else double precision (PostgreSQL prefers float8 for integers).
        fn floatOrNumeric(context: *const Context, n: *const ast.Node) Error!ast.Type {
            var numeric_seen = false;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                switch (context.node(item).ty) {
                    .float4, .float8 => return .float8,
                    .numeric => numeric_seen = true,
                    .unknown, .int2, .int4, .int8 => {},
                    else => return error.UndefinedFunction,
                }
            }
            return if (numeric_seen) .numeric else .float8;
        }

        /// mod/gcd/lcm: the integer or numeric type of both operands.
        fn exactPair(context: *const Context, n: *const ast.Node, smallest: ast.Type) Error!ast.Type {
            const left = argumentType(context, n, 0);
            const right = argumentType(context, n, 1);
            if (left == .unknown and right == .unknown) return error.AmbiguousFunction;
            var result: ast.Type = smallest;
            for ([_]ast.Type{ left, right }) |ty| switch (ty) {
                .unknown => {},
                .int2, .int4, .int8, .numeric => if (value.numericRank(ty) > value.numericRank(result)) {
                    result = ty;
                },
                else => return error.UndefinedFunction,
            };
            return result;
        }

        /// PostgreSQL mathematical functions (float8 and numeric overloads).
        fn typeMathFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            switch (n.func) {
                .pi => try bindSignature(context, n, &[_]T{}, .float8, true),
                .ln, .log10, .exp => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = try floatOrNumeric(context, n);
                    try bindSignature(context, n, &[_]T{ty}, ty, true);
                },
                .log => {
                    if (count == 1) {
                        const ty = try floatOrNumeric(context, n);
                        try bindSignature(context, n, &[_]T{ty}, ty, true);
                    } else try bindSignature(context, n, &[_]T{ .numeric, .numeric }, .numeric, true);
                },
                .power => {
                    if (count != 2) return error.UndefinedFunction;
                    const ty = try floatOrNumeric(context, n);
                    try bindSignature(context, n, &[_]T{ ty, ty }, ty, true);
                },
                .cbrt, .degrees, .radians, .sin, .cos, .sind, .cosd, .tan, .cot, .asin, .acos, .atan => try bindSignature(context, n, &[_]T{.float8}, .float8, true),
                .atan2 => try bindSignature(context, n, &[_]T{ .float8, .float8 }, .float8, true),
                .mod, .gcd, .lcm => {
                    if (count != 2) return error.UndefinedFunction;
                    const ty = try exactPair(context, n, if (n.func == .mod) .int2 else .int4);
                    try bindSignature(context, n, &[_]T{ ty, ty }, ty, true);
                },
                .div => try bindSignature(context, n, &[_]T{ .numeric, .numeric }, .numeric, true),
                .scale, .min_scale => try bindSignature(context, n, &[_]T{.numeric}, .int4, true),
                .trim_scale => try bindSignature(context, n, &[_]T{.numeric}, .numeric, true),
                .width_bucket => {
                    // width_bucket(float8|numeric x3, int4) -> int4.
                    const ty = try floatOrNumeric(context, n);
                    try bindSignature(context, n, &[_]T{ ty, ty, ty, .int4 }, .int4, true);
                },
                .sinh, .cosh, .tanh, .asinh, .acosh, .atanh, .tand, .cotd, .asind, .acosd, .atand => try bindSignature(context, n, &[_]T{.float8}, .float8, true),
                .atan2d => try bindSignature(context, n, &[_]T{ .float8, .float8 }, .float8, true),
                .factorial => try bindSignature(context, n, &[_]T{.int8}, .numeric, true),
                else => unreachable,
            }
        }

        // ---- B11 builtins ----------------------------------------------------

        /// Binds a call to one fixed signature: an unknown argument takes the
        /// parameter type, a typed one needs an implicit cast (42883). A
        /// strict call with a syntactic NULL argument is planned NULL.
        /// has_*_privilege and pg_has_role (privileges lane): [user,] object
        /// [, column], privilege. A user or object given as a number is an
        /// OID (a column as a number its attnum); else a name. Strict.
        fn bindPrivilegeInquiry(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const base: usize = if (n.func == .has_column_privilege) 3 else 2;
            if (count != base and count != base + 1) return error.UndefinedFunction;
            var params: [4]ast.Type = undefined;
            var numbers: i64 = 0;
            var item = n.b;
            var index: usize = 0;
            while (item != none) : (item = context.node(item).next) {
                const ty = context.node(item).ty;
                const last = index + 1 == count;
                const numeric = !last and (ty == .int2 or ty == .int4 or ty == .int8 or ty == .oid);
                if (numeric) numbers |= @as(i64, 1) << @intCast(index);
                params[index] = if (numeric) (if (n.func == .has_column_privilege and index + 2 == count) ast.Type.int4 else ast.Type.oid) else .text;
                index += 1;
            }
            try bindSignature(context, n, params[0..count], .boolean, true);
            n.integer = numbers;
            n.constant = false;
        }

        fn bindSignature(context: *const Context, n: *ast.Node, params: []const ast.Type, result: ast.Type, strict: bool) Error!void {
            var args: [8]u16 = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                if (count == args.len) return error.UndefinedFunction;
                args[count] = item;
                count += 1;
            }
            if (count != params.len) return error.UndefinedFunction;
            for (params, args[0..count]) |target, arg| {
                const ty = context.node(arg).ty;
                if (ty != .unknown and !value.castable(ty, target, .implicit)) return error.UndefinedFunction;
            }
            for (params, args[0..count]) |target, *arg| arg.* = try convert(context, arg.*, target, -1, .implicit);
            var constant = true;
            var planned = false;
            for (args[0..count], 0..) |arg, index| {
                context.node(arg).next = if (index + 1 < count) args[index + 1] else none;
                constant = constant and isConstant(context, arg);
                planned = planned or knownNull(context, arg);
            }
            if (count != 0) n.b = args[0];
            n.ty = result;
            n.constant = constant;
            n.planned_null = strict and planned;
            if (n.planned_null) context.pool.planned_nulls = true;
        }

        fn argumentType(context: *const Context, n: *const ast.Node, index: usize) ast.Type {
            var item = n.b;
            for (0..index) |_| item = context.node(item).next;
            return context.node(item).ty;
        }

        /// PostgreSQL string functions (pg_proc signatures over text/int4).
        fn typeStringFunction(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            switch (n.func) {
                .lower, .upper, .initcap, .casefold, .reverse, .quote_ident => try bindSignature(context, n, &[_]T{.text}, .text, true),
                .quote_literal => {
                    if (count != 1) return error.UndefinedFunction;
                    const from = argumentType(context, n, 0);
                    if (from != .unknown and !value.stringType(from)) {
                        n.b = try convert(context, n.b, .text, -1, .explicit);
                        n.ty = .text;
                        n.constant = false;
                        return;
                    }
                    try bindSignature(context, n, &[_]T{.text}, .text, true);
                },
                // octet_length(bpchar) counts CHAR(n) padding; the others read
                // CHAR(n) through text, which drops trailing spaces.
                .char_length, .octet_length, .bit_length, .ascii => {
                    // length(tsvector) (wave 4 text-json).
                    if (n.func == .char_length and count == 1 and argumentType(context, n, 0) == .tsvector and types.same(toName(context, n.name).slice(), "length")) {
                        n.func = .tsvector_length;
                        return typeTextSearchUtility(context, n, count);
                    }
                    try bindSignature(context, n, &[_]T{if (n.func == .octet_length and count == 1 and argumentType(context, n, 0) == .bpchar) .bpchar else .text}, .int4, true);
                },
                .substring => {
                    // Unknown or text arguments after the first select the
                    // regular-expression overloads substring(text,text[,text]),
                    // which are not provided. With only NULL literals there the
                    // strict result is NULL text under either overload.
                    if (count >= 2 and count <= 3) {
                        var regex = true;
                        var concrete = false;
                        var item = context.node(n.b).next;
                        while (item != none) : (item = context.node(item).next) {
                            const ty = context.node(item).ty;
                            if (ty != .unknown and !value.stringType(ty)) regex = false;
                            if (!knownNull(context, item)) concrete = true;
                        }
                        if (regex and concrete) {
                            n.func = if (count == 2) .substring_regex else .substring_similar;
                            return typeRegexFunction(context, n, count);
                        }
                    }
                    try bindSignature(context, n, if (count == 2) &[_]T{ .text, .int4 } else &[_]T{ .text, .int4, .int4 }, .text, true);
                },
                .btrim, .ltrim, .rtrim => try bindSignature(context, n, if (count == 1) &[_]T{.text} else &[_]T{ .text, .text }, .text, true),
                .strpos => try bindSignature(context, n, &[_]T{ .text, .text }, .int4, true),
                .starts_with => try bindSignature(context, n, &[_]T{ .text, .text }, .boolean, true),
                .replace, .translate => try bindSignature(context, n, &[_]T{ .text, .text, .text }, .text, true),
                .left, .right, .repeat => try bindSignature(context, n, &[_]T{ .text, .int4 }, .text, true),
                .lpad, .rpad => try bindSignature(context, n, if (count == 2) &[_]T{ .text, .int4 } else &[_]T{ .text, .int4, .text }, .text, true),
                .split_part => try bindSignature(context, n, &[_]T{ .text, .text, .int4 }, .text, true),
                .chr => try bindSignature(context, n, &[_]T{.int4}, .text, true),
                .overlay => try bindSignature(context, n, if (count == 3) &[_]T{ .text, .text, .int4 } else &[_]T{ .text, .text, .int4, .int4 }, .text, true),
                .to_hex => {
                    if (count != 1) return error.UndefinedFunction;
                    const ty = argumentType(context, n, 0);
                    try bindSignature(context, n, &[_]T{if (ty == .int8) .int8 else .int4}, .text, true);
                },
                .concat, .concat_ws => {
                    // VARIADIC "any": at least one variadic argument; values
                    // print through their output functions (STABLE, not strict).
                    if (count < (if (n.func == .concat) @as(usize, 1) else 2)) return error.UndefinedFunction;
                    var item = n.b;
                    var constant = true;
                    var index: usize = 0;
                    while (item != none) : (item = context.node(item).next) {
                        if (context.node(item).ty == .unknown) try coerce(context, item, .text);
                        if (index == 0 and n.func == .concat_ws and !value.castable(context.node(item).ty, .text, .implicit)) return error.UndefinedFunction;
                        constant = constant and isConstant(context, item);
                        index += 1;
                    }
                    if (n.func == .concat_ws and context.node(n.b).ty != .text) {
                        const separator = n.b;
                        const rest = context.node(separator).next;
                        const converted = try convert(context, separator, .text, -1, .implicit);
                        context.node(converted).next = rest;
                        if (converted != separator) context.node(separator).next = none;
                        n.b = converted;
                    }
                    n.ty = .text;
                    n.constant = constant;
                },
                else => unreachable,
            }
        }

        /// `x::regclass` / `x::regtype`: text input becomes a lookup (42P01 /
        /// 42704 when missing); an integer or OID keeps its value. The result
        /// is an OID tagged with its reg type, so `::text` prints the name.
        fn regCast(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            const reg = ast.regKind(n.typmod);
            try typeExpr(context, scope, n.a);
            const from = context.node(n.a).ty;
            if (from == .unknown or from == .text or from == .name) {
                if (from == .unknown) try coerce(context, n.a, .text);
                n.kind = .function;
                n.func = switch (reg) { .regclass => .regclass_in, .regtype => .regtype_in, .regnamespace => .regnamespace_in, .regprocedure => .regprocedure_in, .none => unreachable };
                n.b = n.a;
                n.a = none;
                n.ty = .oid;
                n.typmod = -1;
                n.reg = reg;
                n.constant = false;
                return;
            }
            // regproc and regprocedure are the same OID (binary coercible).
            if (from == .regproc and reg == .regprocedure) n.a = try convert(context, n.a, .oid, -1, .explicit);
            if (!value.integral(context.node(n.a).ty) and context.node(n.a).ty != .oid) return error.CannotCoerce;
            n.cast_type = .oid;
            n.typmod = -1;
            n.ty = .oid;
            n.reg = reg;
            n.constant = isConstant(context, n.a);
        }

        /// Binds a column's DEFAULT or generation text (its own source) into
        /// the statement pool; generation expressions see the row (relation 0).
        pub fn generatedColumnDependencies(context: *const Context, table: usize) Error![config.columns]bool {
            const start = context.pool.len;
            defer context.pool.len = start;
            const id = try P.parseExpression(context.source, context.pool);
            const scope = tableScope(context, table);
            try typeExpr(context, &scope, id);
            var columns: [config.columns]bool = @splat(false);
            for (context.pool.nodes[start..context.pool.len]) |node| {
                if (node.kind == .column and node.ty != .unknown and node.column < columns.len) columns[node.column] = true;
            }
            return columns;
        }

        fn storedSource(table: usize, column: usize) i64 {
            return 1 + @as(i64, @intCast(table * config.columns + column));
        }

        fn bindExpressionText(context: *const Context, column: *const V.Column, row_table: ?usize, source_owner: i64) Error!u16 {
            var sub = context.*;
            sub.column_reads = null;
            sub.source = column.expression.slice();
            const start = context.pool.len;
            const id = try P.parseExpression(sub.source, context.pool);
            if (row_table != null) try generatedSubqueries(&sub, id);
            const scope: Scope = if (row_table) |table| tableScope(&sub, table) else .{};
            try typeExpr(&sub, &scope, id);
            const assigned = try assignment(&sub, id, column);
            if (row_table) |table| {
                try generatedReferences(&sub, assigned, table);
                try simplifyGenerated(&sub, assigned);
                if (!immutableGenerated(&sub, assigned)) return error.InvalidObjectDefinition;
            }
            // Store an index, never a pointer into temporary CREATE metadata.
            for (context.pool.nodes[start..context.pool.len]) |*n| {
                if (n.kind == .row_compare and n.a != none) n.integer = -1;
            }
            markStoredSources(&sub, assigned, source_owner);
            return assigned;
        }

        fn markStoredSources(context: *const Context, id: u16, owner: i64) void {
            if (id == none) return;
            const n = context.node(id);
            if (n.kind == .row_compare and n.a != none) n.integer = owner;
            markStoredSources(context, n.a, owner);
            markStoredSources(context, n.c, owner);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) markStoredSources(context, item, owner);
            } else markStoredSources(context, n.b, owner);
        }

        fn generatedSubqueries(context: *const Context, id: u16) Error!void {
            if (id == none) return;
            const n = context.node(id);
            switch (n.kind) { .scalar_subquery, .exists_subquery, .in_subquery => return error.UnsupportedStatement, else => {} }
            try generatedSubqueries(context, n.a);
            try generatedSubqueries(context, n.c);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) try generatedSubqueries(context, item);
            } else try generatedSubqueries(context, n.b);
        }

        fn generatedReferences(context: *const Context, id: u16, table: usize) Error!void {
            if (id == none) return;
            const n = context.node(id);
            if (n.kind == .column and n.level == 0 and n.relation == 0 and context.tables[table].columns[n.column].default_kind == .generated) return error.InvalidObjectDefinition;
            try generatedReferences(context, n.a, table);
            try generatedReferences(context, n.c, table);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) try generatedReferences(context, item, table);
            } else try generatedReferences(context, n.b, table);
        }

        fn knownNull(context: *const Context, id: u16) bool {
            if (id == none) return false;
            const n = context.node(id);
            return n.kind == .null_literal or (n.kind == .cast and knownNull(context, n.a));
        }

        fn immutableGenerated(context:*const Context,id:u16) bool {
            return immutableExpression(context,id,false);
        }
        fn immutableExpression(context: *const Context, id: u16, allow_aggregates:bool) bool {
            if (id == none) return true;
            const n = context.node(id);
            switch (n.kind) {
                .function => if (!ast.immutableFunction(n.func)) return false,
                .text_literal => if (n.ty == .regproc) return false,
                .cast => {
                    const from = context.node(n.a).ty; const to = n.cast_type;
                    if (from != to) {
                        if ((from == .regproc and value.characterType(to)) or
                            (to == .regproc and value.characterType(from))) return false;
                        if (value.stringType(from) and (value.datetime(to) or to == .interval)) return false;
                        if (value.stringType(to) and (value.datetime(from) or from == .interval)) return false;
                        if ((from == .timestamptz and value.datetime(to)) or (to == .timestamptz and value.datetime(from))) return false;
                    }
                },
                .binary => if ((n.op == .add or n.op == .sub) and n.ty == .timestamptz and
                    (context.node(n.a).ty == .interval or context.node(n.b).ty == .interval)) return false,
                .scalar_subquery, .exists_subquery, .in_subquery => return false,
                .aggregate => if(!allow_aggregates) return false,
                .row_compare => {
                    if (n.a != none) return true;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        const pair = context.node(item);
                        if ((n.op == .eq or n.op == .ne) and (knownNull(context, pair.a) or knownNull(context, pair.b))) continue;
                        if (!immutableExpression(context, pair.a, allow_aggregates) or !immutableExpression(context, pair.b, allow_aggregates)) return false;
                    }
                    return true;
                },
                else => {},
            }
            if (!immutableExpression(context, n.a, allow_aggregates) or !immutableExpression(context, n.c, allow_aggregates)) return false;
            if (!listOwner(n.kind)) return immutableExpression(context, n.b, allow_aggregates);
            var item = n.b;
            while (item != none) : (item = context.node(item).next) if (!immutableExpression(context, item, allow_aggregates)) return false;
            return true;
        }

        fn generatedConstant(context: *const Context, id: u16) bool {
            return id != none and context.node(id).ty != .unknown and isConstant(context, id) and immutableGenerated(context, id);
        }

        fn constantColumn(context:*const Context,n:*const ast.Node) Error!bool {
            try context.session.checkpoint();
            const p=context.planning_plan orelse return false;
            if(n.level!=0 or n.relation>=p.source_count) return false;
            for(p.sources[0..p.source_count]) |source| if(source.join==.left or source.join==.right or source.join==.full) return false;
            const source=p.sources[n.relation];if(source.plan==none) return false;
            if(source.cte!=no_cte) {const cte=&plansOf(context).ctes[source.cte];if(cte.references>1 or cte.recursive) return false;}
            const child=&plansOf(context).items[source.plan];
            if(!child.constant_source_safe or child.set_op!=.none or child.grouped or child.window_count!=0 or child.correlated or
                n.column>=child.count or !child.constant_known[n.column]) return false;
            // A dependency set, not recursive re-proof of a shared expression
            // DAG, invalidates a value when later consumers materialize a CTE.
            const dependencies=&child.constant_dependencies[n.column];
            for(dependencies,0..) |needed,index| if(needed) {
                const cte=&plansOf(context).ctes[index];if(cte.references>1 or cte.recursive) return false;
            };
            if(context.constant_dependencies) |out| {
                for(dependencies,0..) |needed,index| out[index]=out[index] or needed;
                if(source.cte!=no_cte) out[source.cte]=true;
            }
            return true;
        }
        fn planningEvalContext(context:*const Context) E.Context {
            var out:E.Context=.{.source=context.source,.pool=context.pool,.session=context.session};
            if(context.planning_plan) |p| for(p.sources[0..p.source_count],0..) |source,index| {
                if(source.plan!=none) {const child=&plansOf(context).items[source.plan];out.tuple[index]=&child.constant_outputs;}
            };
            return out;
        }
        fn generatedValue(context: *const Context, id: u16) Error!V.Cell {
            const eval_context=planningEvalContext(context);
            return E.eval(&eval_context, id);
        }

        fn generatedLiteral(context: *const Context, id: u16, boolean: ?bool) void {
            const n = context.node(id);
            n.* = .{ .kind = if (boolean == null) .null_literal else .bool_literal, .ty = n.ty, .boolean = boolean orelse false, .constant = true, .next = n.next, .name = n.name };
        }

        fn generatedReplace(context: *const Context, id: u16, replacement: u16) Error!void {
            const n = context.node(id);
            var source = replacement;
            if (context.node(source).ty != n.ty) source = try context.pool.add(.{ .kind = .cast, .a = source, .cast_type = n.ty, .ty = n.ty, .typmod = n.typmod, .constant = isConstant(context, source) });
            const next = n.next; const name = n.name;
            n.* = context.node(source).*; n.next = next; n.name = name;
        }

        /// Plan only the supported expression subset, without executing mutable
        /// calls. Pruned AST nodes remain in the pool but cannot be evaluated.
        fn simplifyGenerated(context: *const Context, id: u16) Error!void {
            if (id == none) return;
            const n = context.node(id);
            if (n.kind == .column) return;
            if (n.kind == .case_expr) {
                try simplifyGenerated(context, n.a);
                const known = n.a == none or generatedConstant(context, n.a);
                const operand = if (n.a != none and known) try generatedValue(context, n.a) else V.Cell.null_value;
                var head: u16 = none; var tail: u16 = none; var arm = n.b;
                while (arm != none) {
                    const entry = context.node(arm); const next = entry.next;
                    try simplifyGenerated(context, entry.a);
                    if (known and generatedConstant(context, entry.a)) {
                        const candidate = try generatedValue(context, entry.a);
                        const hit = if (n.a == none) candidate == .boolean and candidate.boolean else E.compareOp(.eq, &operand, &candidate) == true;
                        if (!hit) { arm = next; continue; }
                        try simplifyGenerated(context, entry.b);
                        if (head == none) return generatedReplace(context, id, entry.b);
                        n.c = entry.b; break;
                    }
                    try simplifyGenerated(context, entry.b);
                    entry.constant = isConstant(context, entry.a) and isConstant(context, entry.b);
                    if (head == none) head = arm else context.node(tail).next = arm;
                    tail = arm; entry.next = none; arm = next;
                }
                n.b = head;
                try simplifyGenerated(context, n.c);
                if (head == none) {
                    if (n.c != none) return generatedReplace(context, id, n.c);
                    generatedLiteral(context, id, null); return;
                }
                n.constant = isConstant(context, n.a) and listConstant(context, n.b) and isConstant(context, n.c);
                return;
            }
            if (n.kind == .coalesce) {
                var head: u16 = none; var tail: u16 = none; var item = n.b;
                while (item != none) {
                    const next = context.node(item).next;
                    try simplifyGenerated(context, item);
                    if (generatedConstant(context, item)) {
                        if ((try generatedValue(context, item)) == .null_value) { item = next; continue; }
                        if (head == none) return generatedReplace(context, id, item);
                        context.node(tail).next = item; context.node(item).next = none; n.b = head;
                        n.constant = listConstant(context, head); return;
                    }
                    if (head == none) head = item else context.node(tail).next = item;
                    tail = item; context.node(item).next = none; item = next;
                }
                n.b = head; n.constant = listConstant(context, head);
                if (head == none) generatedLiteral(context, id, null);
                return;
            }
            if (n.kind == .row_compare and n.a == none) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) {
                    const pair = context.node(item);
                    try simplifyGenerated(context, pair.a); try simplifyGenerated(context, pair.b);
                    pair.constant = isConstant(context, pair.a) and isConstant(context, pair.b);
                }
                n.constant = listConstant(context, n.b); return;
            }
            if (n.kind == .and_op or n.kind == .or_op) {
                const annihilator = n.kind == .or_op;
                try simplifyGenerated(context, n.a);
                if (generatedConstant(context, n.a)) {
                    const folded = try generatedValue(context, n.a);
                    if (folded == .boolean and folded.boolean == annihilator) { generatedLiteral(context, id, annihilator); return; }
                }
                try simplifyGenerated(context, n.b);
                if (generatedConstant(context, n.b)) {
                    const folded = try generatedValue(context, n.b);
                    if (folded == .boolean and folded.boolean == annihilator) { generatedLiteral(context, id, annihilator); return; }
                }
                n.constant = isConstant(context, n.a) and isConstant(context, n.b); return;
            }
            try simplifyGenerated(context, n.a); try simplifyGenerated(context, n.c);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) try simplifyGenerated(context, item);
                n.constant = isConstant(context, n.a) and isConstant(context, n.c) and listConstant(context, n.b);
            } else {
                try simplifyGenerated(context, n.b);
                n.constant = isConstant(context, n.a) and isConstant(context, n.b) and isConstant(context, n.c);
            }
            if (n.kind == .row_compare and n.a != none) { generatedLiteral(context, id, null); return; }
            if (n.kind == .cast and knownNull(context, n.a)) { generatedLiteral(context, id, null); return; }
            if (n.kind == .nullif and knownNull(context, n.a)) { generatedLiteral(context, id, null); return; }
            if (n.kind == .binary and n.op != .is_distinct and n.op != .is_not_distinct and (knownNull(context, n.a) or knownNull(context, n.b))) { generatedLiteral(context, id, null); return; }
            if (n.kind == .function and ast.strictFunction(n.func)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) if (knownNull(context, item)) { generatedLiteral(context, id, null); return; };
            }
            if (n.kind == .like and n.c != none and generatedConstant(context, n.b) and generatedConstant(context, n.c)) {
                const pattern = try generatedValue(context, n.b); const escape = try generatedValue(context, n.c);
                if (pattern != .null_value and escape != .null_value) try expr.validateLikeEscape(escape.text.slice());
            }
            if (generatedConstant(context, id)) {
                const evaluated = try generatedValue(context, id);
                if (evaluated == .null_value) generatedLiteral(context, id, null) else if (evaluated == .boolean) generatedLiteral(context, id, evaluated.boolean);
                if (evaluated == .integer) n.* = .{ .kind = .int_literal, .integer = evaluated.integer, .ty = n.ty, .constant = true, .next = n.next, .name = n.name };
            }
        }

        fn assignedDefaults(context: *const Context, values: *const [config.columns]u16) [config.columns]bool {
            var needed: [config.columns]bool = @splat(false);
            for (values, 0..) |id, column| needed[column] = id != none and context.node(id).kind == .default_value;
            return needed;
        }

        fn insertedDefaults(context: *const Context, insert: *const Insert) [config.columns]bool {
            if (insert.plan != none) {
                var needed: [config.columns]bool = undefined;
                for (insert.values, 0..) |id, column| needed[column] = id == none;
                return needed;
            }
            var needed: [config.columns]bool = @splat(true);
            if (insert.rows == none) return needed;
            for (insert.mapping[0..insert.count]) |column| needed[column] = false;
            var row = insert.rows;
            while (row != none) : (row = context.node(row).next) {
                var item = context.node(row).b;
                var position: usize = 0;
                while (item != none) : (item = context.node(item).next) {
                    if (context.node(item).kind == .default_value) needed[insert.mapping[position]] = true;
                    position += 1;
                }
            }
            return needed;
        }

        /// Binds a CHECK constraint's text over the table row (relation 0):
        /// boolean (42804), no subquery (0A000), aggregate (42803) or window
        /// function (42P20).
        fn bindCheckText(context: *const Context, text: []const u8, table: usize) Error!u16 {
            var sub = context.*;
            sub.column_reads = null;
            sub.source = text;
            const id = try P.parseExpression(text, context.pool);
            try generatedSubqueries(&sub, id);
            const scope = tableScope(&sub, table);
            try typeExpr(&sub, &scope, id);
            try booleanArgument(&sub, id);
            markStoredSources(&sub, id, -1);
            return id;
        }

        /// A row-security policy expression over table `table`'s row: bound
        /// like a CHECK constraint (boolean, no subqueries or aggregates).
        pub fn bindPolicyText(context: *const Context, text: []const u8, table: usize) Error!u16 {
            return bindCheckText(context, text, table);
        }

        /// Every CHECK constraint of the table, by constraint index.
        fn bindChecks(context: *const Context, index: usize, entry: *const S.Table, checks: *[config.table_constraints]u16) Error!void {
            for (entry.constraints[0..entry.constraint_count], 0..) |*constraint, position| {
                if (constraint.kind == .check and !constraint.not_enforced) checks[position] = try bindCheckText(context, constraint.expression.slice(), index);
            }
        }

        /// The flagged CHECK constraints of a table (ALTER TABLE re-checks).
        pub fn bindFlaggedChecks(context: *const Context, index: usize, flags: *const [config.table_constraints]bool, checks: *[config.table_constraints]u16) Error!void {
            const entry = &context.tables[index];
            for (entry.constraints[0..entry.constraint_count], 0..) |*constraint, position| {
                if (constraint.kind == .check and flags[position] and !constraint.not_enforced) checks[position] = try bindCheckText(context, constraint.expression.slice(), index);
            }
        }

        /// CHECK expressions of a table definition just written to storage
        /// (CREATE / ALTER), before its transaction publishes.
        pub fn validateConstraints(context: *const Context, index: usize) Error!void {
            var checks: [config.table_constraints]u16 = @splat(none);
            try bindChecks(context, index, &context.tables[index], &checks);
        }

        fn bindDefaults(context: *const Context, index: usize, entry: *const S.Table, needed: *const [config.columns]bool, defaults: *[config.columns]u16, generated: *[config.columns]u16) Error!void {
            for (entry.columns[0..entry.column_count], 0..) |*column, position| switch (column.default_kind) {
                .none, .mysql_auto_increment => {},
                .identity_always, .identity_by_default => defaults[position] = try context.pool.add(.{ .kind = .function, .func = .identity_next, .integer = @intCast(index), .column = @intCast(position), .ty = types.typeOfData(column.data_type) }),
                .default => if (needed[position]) { defaults[position] = try bindExpressionText(context, column, null, storedSource(index, position)); },
                .generated => generated[position] = try bindExpressionText(context, column, index, storedSource(index, position)),
            };
        }

        /// An explicit (non-DEFAULT) value for a column: GENERATED columns
        /// and ALWAYS identities reject it (428C9) unless OVERRIDING SYSTEM
        /// VALUE; OVERRIDING USER VALUE replaces identity values with the
        /// default. Returns whether the value is used.
        fn explicitValue(column: *const V.Column, overriding: ast.Overriding) Error!bool {
            switch (column.default_kind) {
                .generated => return error.GeneratedAlways,
                .identity_always => {
                    if (overriding == .user) return false;
                    if (overriding != .system) return error.GeneratedAlways;
                },
                .identity_by_default => if (overriding == .user) return false,
                else => {},
            }
            return true;
        }

        /// PostgreSQL's primary-key constraint name `<table>_pkey`, or the
        /// name given with CONSTRAINT.
        fn primaryKeyName(entry: *const S.Table) Error!V.Name {
            if (S.primaryConstraint(entry)) |index| return entry.constraints[index].name;
            var out: V.Name = .{};
            for ([_][]const u8{ entry.name.slice(), "_pkey" }) |part| {
                if (part.len > config.name_bytes - out.len) return error.NameCapacity;
                @memcpy(out.bytes[out.len..][0..part.len], part);
                out.len += part.len;
            }
            return out;
        }

        fn bindAssignments(context: *const Context, scope: *const Scope, entry: *const S.Table, assignments: []const Ast.Assignment, values: *[config.columns]u16) Error!void {
            for (assignments) |*item| {
                const column = try columnIndex(context, entry, item.column);
                if (values[column] != none) return error.DuplicateColumn;
                if (context.node(item.value).kind == .default_value) {
                    values[column] = item.value;
                    continue;
                }
                switch (entry.columns[column].default_kind) {
                    .generated, .identity_always => return error.GeneratedAlways,
                    else => {},
                }
                try typeExpr(context, scope, item.value);
                values[column] = try assignment(context, item.value, &entry.columns[column]);
            }
        }

        /// The conflict arbiter must be the primary key (42P10 otherwise; a
        /// missing named constraint is 42704; DO UPDATE needs a target).
        fn bindConflict(context: *const Context, index: usize, entry: *const S.Table, table_alias: ?ast.Ident, conflict: *const Ast.OnConflict, out: *Conflict) Error!void {
            if (conflict.constraint) |ident| {
                const wanted = toName(context, ident);
                out.arbiter = blk: {
                    if (entry.primary_column != null) {
                        const name = try primaryKeyName(entry);
                        if (types.same(wanted.slice(), name.slice())) break :blk .primary;
                    }
                    for (entry.constraints[0..entry.constraint_count], 0..) |*constraint, position| {
                        if (!types.same(wanted.slice(), constraint.name.slice())) continue;
                        if (!S.scannedUnique(entry, constraint)) return error.UndefinedObject;
                        if (constraint.deferrable) return error.WrongObjectType;
                        break :blk .{ .constraint = position };
                    }
                    // A plain unique index is not a constraint: PostgreSQL
                    // resolves ON CONSTRAINT through pg_constraint only (42704).
                    return error.UndefinedObject;
                };
            } else if (conflict.column_count + conflict.expression_count != 0) {
                var used: [config.columns]bool = @splat(false);
                for (conflict.columns[0..conflict.column_count]) |ident| used[try columnIndex(context, entry, ident)] = true;
                if (conflict.expression_count != 0) {
                    // Expression elements infer a unique expression index
                    // (wave 6): every element matches, in any order.
                    const scope = tableScope(context, index);
                    for (conflict.expressions[0..conflict.expression_count]) |id| try typeExpr(context, &scope, id);
                    out.arbiter = try inferExpressionArbiter(context, index, entry, &used, conflict.expressions[0..conflict.expression_count]);
                } else out.arbiter = try inferArbiter(entry, &used);
            } else if (conflict.action == .update) return error.Syntax else {
                out.arbiter = .any;
            }
            out.action = conflict.action;
            out.inferred = conflict.constraint == null and conflict.column_count == 0 and conflict.expression_count == 0;
            if (conflict.action != .update) return;
            var scope = tableScope(context, index);
            if (table_alias) |name| {
                scope.rels[0].name = toName(context, name);
                scope.rels[0].aliased = true;
            }
            // EXCLUDED is an ordinary relation name: an unqualified column
            // present in both is ambiguous (42702), as in PostgreSQL.
            scope.rels[1] = .{ .table = index, .name = literalName("excluded"), .privilege_exempt = true };
            scope.rel_count = 2;
            var update: Update = .{ .table = index, .values = @splat(none), .where = none, .key = none };
            try bindAssignments(context, &scope, entry, conflict.assignments[0..conflict.count], &update.values);
            update.where = try bindWhere(context, &scope, conflict.where);
            const needed = assignedDefaults(context, &update.values);
            try bindDefaults(context, index, entry, &needed, &update.defaults, &update.generated);
            try bindChecks(context, index, entry, &update.checks);
            out.update = update;
        }

        fn integerColumn(data_type: types.DataType) bool {
            return data_type == .smallint or data_type == .integer32 or data_type == .integer;
        }

        /// SET STATISTICS / STORAGE / COMPRESSION (ddl-alter): PostgreSQL's
        /// checks; nothing is stored.
        fn checkColumnOption(context: *const Context, columns: []const V.Column, option: anytype) Error!void {
            const wanted = toName(context, option.column);
            for (columns) |*column| {
                if (!types.same(column.name.slice(), wanted.slice())) continue;
                switch (option.option) {
                    // "statistics target -2 is too low" (22023); above
                    // 10000 PostgreSQL lowers it with a warning.
                    .statistics => if (option.value < -1) return error.InvalidParameterValue,
                    // Fixed-length types "can only have storage PLAIN" (42804).
                    .storage_external, .storage_extended, .storage_main => if (!varlenaColumn(column.data_type)) return error.TypeMismatch,
                    .storage_plain, .storage_default, .compression_pglz, .compression_lz4, .compression_default => {},
                }
                return;
            }
            return error.ColumnNotFound;
        }

        /// The name of a column's NOT NULL constraint (PostgreSQL 18).
        pub fn notNullName(table: V.Name, column: *const V.Column) V.Name {
            if (column.not_null_name.len != 0) return column.not_null_name;
            return objectName(table.slice(), column.name.slice(), "not_null");
        }

        /// Before a rename: the derived NOT NULL constraint name is stored.
        fn freezeNotNullName(table: V.Name, column: *V.Column) void {
            if (column.not_null and column.not_null_name.len == 0) column.not_null_name = objectName(table.slice(), column.name.slice(), "not_null");
        }

        /// COLLATE and a named NOT NULL constraint of a column definition
        /// (ddl-alter, wave 5; definition format 8). A user type's column
        /// is resolved first: a domain's collation is the column's unless
        /// COLLATE names another (domains lane).
        fn columnAttributes(context: *const Context, table: V.Name, definition: *const Ast.ColumnDef, column: *V.Column) Error!void {
            if (definition.collation.state != .none) {
                // A composite or enum type has no collation (42804); a
                // domain has its value type's.
                const declared: ast.Type = if (definition.user_type.len == 0) definition.type_name else types.typeOfData(column.data_type);
                if (!collation.collatable(declared)) return error.TypeMismatch;
                const oid = try clauseCollation(context, definition.collation);
                column.collation = if (oid == collation.default_oid) 0 else oid;
            }
            if (definition.not_null_name) |ident| {
                const name = toName(context, ident);
                const derived = objectName(table.slice(), column.name.slice(), "not_null");
                if (!types.same(name.slice(), derived.slice())) column.not_null_name = name;
            }
        }

        /// A variable-length (typlen -1) type: storage other than PLAIN.
        fn varlenaColumn(data_type: types.DataType) bool {
            return types.typeInfo(data_type).len < 0;
        }

        fn identityName(table: V.Name, column: V.Name) Error!V.Name {
            const parts = [_][]const u8{ table.slice(), "_", column.slice(), "_seq" };
            var out: V.Name = .{};
            for (parts) |part| {
                if (part.len > config.name_bytes - out.len) return error.NameCapacity;
                @memcpy(out.bytes[out.len..][0..part.len], part);
                out.len += part.len;
            }
            return out;
        }

        fn bindRowFields(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const row = context.node(id);
            var item = row.b;
            while (item != none) : (item = context.node(item).next) {
                const field_node = context.node(item);
                // A nested row is a record value (records lane): a pair of
                // them compares with the record operators.
                if (field_node.kind == .row_constructor) {
                    if (field_node.ty != .record) try bindRecordValue(context, scope, item);
                    continue;
                }
                // A clone of a bound field retains its scope and plan IDs.
                // Only unresolved fields need binding again (literals are
                // idempotent; a bound subquery must not be rebound as syntax).
                if (field_node.ty == .unknown) try typeExpr(context, scope, item);
            }
            row.constant = listConstant(context, row.b);
        }

        /// `row op (SELECT ...)` (F641, B11 wave 5): the subquery's output
        /// columns become the right row's fields, each a scalar_subquery
        /// node over the same plan reading its own output column (`column`).
        /// More than one row is 21000; no row compares as NULLs.
        fn rowSubquery(context: *const Context, scope: *const Scope, id: u16) Error!u16 {
            const plans = context.plans orelse return error.UnsupportedStatement;
            const plan_id = try bindPlan(context, @intCast(context.node(id).integer), scope, scope.ctes, false);
            var head: u16 = none;
            var tail: u16 = none;
            for (0..plans.items[plan_id].count) |column| {
                if (plans.items[plan_id].tys[column] == .unknown) try castColumn(context, plan_id, column, .text);
                const plan = &plans.items[plan_id];
                const field = try context.pool.add(.{ .kind = .scalar_subquery, .integer = plan_id, .column = @intCast(column), .ty = plan.tys[column], .typmod = plan.typmods[column] });
                if (head == none) head = field else context.node(tail).next = field;
                tail = field;
            }
            return context.pool.add(.{ .kind = .row_constructor, .b = head });
        }

        fn bindRowCompare(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            if (context.node(n.a).kind == .row_constructor and context.node(n.b).kind == .scalar_subquery and context.node(n.b).func != .array_subquery) {
                // Only the ordering and equality operators take a row
                // subquery; IS DISTINCT FROM reads a one-column one (42601).
                switch (n.op) { .eq, .ne, .lt, .le, .gt, .ge => {}, else => return error.Syntax }
                n.b = try rowSubquery(context, scope, n.b);
            }
            if (context.node(n.a).kind != .row_constructor or context.node(n.b).kind != .row_constructor) return error.UndefinedFunction;
            switch (n.op) { .eq, .ne, .lt, .le, .gt, .ge, .is_distinct, .is_not_distinct => {}, else => return error.UndefinedFunction }
            try bindRowFields(context, scope, n.a);
            try bindRowFields(context, scope, n.b);
            var left = context.node(n.a).b;
            var right = context.node(n.b).b;
            var l = left; var r = right;
            while (l != none and r != none) { l = context.node(l).next; r = context.node(r).next; }
            if (l != none or r != none) return error.Syntax;
            if (left == none) {
                if (n.op != .is_distinct and n.op != .is_not_distinct) return error.UnsupportedStatement;
                n.* = .{ .kind = .bool_literal, .boolean = n.op == .is_not_distinct, .ty = .boolean, .constant = true, .next = n.next, .name = n.name };
                return;
            }
            var head: u16 = none; var tail: u16 = none;
            while (left != none) {
                const left_next = context.node(left).next;
                const right_next = context.node(right).next;
                // Row fields require an operator even when one literal is
                // NULL: unlike a scalar IS DISTINCT FROM NULL shortcut.
                if (context.node(left).ty == .json or context.node(right).ty == .json) return error.UndefinedFunction;
                const pair = try context.pool.add(.{ .kind = .binary, .op = n.op, .a = left, .b = right, .ty = .boolean });
                const key = context.node(pair);
                try comparable(context, &key.a, &key.b);
                key.constant = isConstant(context, key.a) and isConstant(context, key.b);
                try context.pool.raise(pair, key.a);
                try context.pool.raise(pair, key.b);
                if (head == none) head = pair else context.node(tail).next = pair;
                tail = pair;
                left = left_next; right = right_next;
            }
            n.* = .{ .kind = .row_compare, .op = n.op, .b = head, .ty = .boolean, .constant = listConstant(context, head), .next = n.next, .name = n.name, .depth = 1 };
            var item = head;
            while (item != none) : (item = context.node(item).next) try context.pool.raise(id, item);
        }

        fn foldableScalar(context: *const Context, id: u16) Error!bool {
            if(id==none) return true;
            const n=context.node(id);
            if(n.planned_null) return false;
            if(n.kind==.catalog_tableoid) return false;
            if(n.kind==.column) return (try constantColumn(context,n));
            if(n.kind==.case_expr) {
                if(n.a!=none and !(try foldableScalar(context,n.a))) return false;
                const operand=if(n.a!=none) generatedValue(context,n.a) catch |err| {if(planningControlError(err)) return err;return false;} else V.Cell.null_value;
                var arm=n.b;
                while(arm!=none):(arm=context.node(arm).next) {
                    const entry=context.node(arm);if(!(try foldableScalar(context,entry.a))) return false;
                    const candidate=generatedValue(context,entry.a) catch |err| {if(planningControlError(err)) return err;return false;};
                    const hit=if(n.a==none) candidate==.boolean and candidate.boolean else E.compareOp(.eq,&operand,&candidate)==true;
                    if(hit) return (try foldableScalar(context,entry.b));
                }
                return (try foldableScalar(context,n.c));
            }
            if(n.kind==.coalesce) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) {
                    if(!(try foldableScalar(context,item))) return false;
                    const cell=generatedValue(context,item) catch |err| {if(planningControlError(err)) return err;return false;};
                    if(cell!=.null_value) return true;
                }
                return true;
            }
            if(n.kind==.and_op or n.kind==.or_op) {
                if(!(try foldableScalar(context,n.a))) return false;
                const cell=generatedValue(context,n.a) catch |err| {if(planningControlError(err)) return err;return false;};
                if(cell==.boolean and cell.boolean==(n.kind==.or_op)) return true;
                return (try foldableScalar(context,n.b));
            }
            switch(n.kind) {
                .scalar_subquery,.exists_subquery,.in_subquery,.aggregate,.default_value,.values_row,.row_constructor,.row_compare,.row_in=>return false,
                // Plans may be reused after the session changes identifier quoting.
                .function=>if(n.func == .quote_ident or !ast.immutableFunction(n.func)) return false,
                else=>{},
            }
            if(!immutableGenerated(context,id)) return false;
            if(!n.constant and context.planning_plan==null) return false;
            if(!(try foldableScalar(context,n.a)) or !(try foldableScalar(context,n.c))) return false;
            if(!listOwner(n.kind)) return (try foldableScalar(context,n.b));
            var item=n.b;while(item!=none):(item=context.node(item).next) if(!(try foldableScalar(context,item))) return false;
            return true;
        }

        fn planningControlError(err:Error) bool {
            return err==error.QueryCanceled or err==error.QueryWorkLimit;
        }

        fn constantTruth(context:*const Context,id:u16) Error!?V.Cell {
            if(id==none) return null;
            if((try foldableScalar(context,id))) return try generatedValue(context,id);
            const n=context.node(id);
            if(n.planned_null) return V.Cell.null_value;
            if(n.kind==.and_op or n.kind==.or_op) {
                const a=try constantTruth(context,n.a);
                if(a) |v| if(v==.boolean and v.boolean==(n.kind==.or_op)) return v;
                const b=try constantTruth(context,n.b);
                if(b) |v| if(v==.boolean and v.boolean==(n.kind==.or_op)) return v;
            }
            return null;
        }

        // A strict NULL record comparison discards runtime evaluation, but
        // PostgreSQL still simplifies immutable constant expressions first.
        // Never evaluate clocks, sequences, aggregates or subqueries here.
        fn validateDiscardedConstants(context: *const Context, id: u16) Error!void {
            if (id == none) return;
            const n = context.node(id);
            const eval_context=planningEvalContext(context);
            if ((try foldableScalar(context, id))) { _ = try E.eval(&eval_context, id); return; }
            if(n.kind==.and_op or n.kind==.or_op) {
                try validateDiscardedConstants(context,n.a);
                if(try constantTruth(context,n.a)) |v| if(v==.boolean and v.boolean==(n.kind==.or_op)) return;
                return validateDiscardedConstants(context,n.b);
            }
            if(n.window!=none) {
                const spec=&context.pool.windows[n.window];
                for(spec.partition[0..spec.partition_count]) |item| try validateDiscardedConstants(context,item);
                for(spec.order[0..spec.order_count]) |key| try validateDiscardedConstants(context,key.expr);
                try validateDiscardedConstants(context,spec.start.offset);try validateDiscardedConstants(context,spec.end.offset);
            }
            if (n.kind == .case_expr) {
                try validateDiscardedConstants(context, n.a);
                const known_operand = n.a == none or (try foldableScalar(context, n.a));
                const operand = if (n.a != none and known_operand) try E.eval(&eval_context, n.a) else V.Cell.null_value;
                var arm = n.b;
                while (arm != none) : (arm = context.node(arm).next) {
                    const entry = context.node(arm);
                    try validateDiscardedConstants(context, entry.a);
                    if (known_operand and (try foldableScalar(context, entry.a))) {
                        const candidate = try E.eval(&eval_context, entry.a);
                        const matches = if (n.a == none) candidate == .boolean and candidate.boolean else E.compareOp(.eq, &operand, &candidate) == true;
                        if (!matches) continue;
                        try validateDiscardedConstants(context, entry.b);
                        return;
                    }
                    try validateDiscardedConstants(context, entry.b);
                }
                return validateDiscardedConstants(context, n.c);
            }
            if (n.kind == .coalesce) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) {
                    try validateDiscardedConstants(context, item);
                    if ((try foldableScalar(context, item)) and (try E.eval(&eval_context, item)) != .null_value) return;
                }
                return;
            }
            try validateDiscardedConstants(context, n.a);
            try validateDiscardedConstants(context, n.c);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) try validateDiscardedConstants(context, item);
            } else try validateDiscardedConstants(context, n.b);
        }

        fn bindRowIn(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            const original = n.a;
            try bindRowFields(context, scope, original);
            var item = n.b;
            var head: u16 = none;
            var tail: u16 = none;
            while (item != none) {
                const next = context.node(item).next;
                // Keep the original unresolved literal types until the last
                // candidate: each equality operator resolves independently.
                const left = if (next == none) original else try cloneTree(context, original);
                var comparison: u16 = undefined;
                if (context.node(item).kind == .null_literal) {
                    context.pool.discarded_row_constants = true;
                    // Keep dependencies for grouping/name validation, without
                    // creating a record payload or evaluating the operand.
                    comparison = try context.pool.add(.{ .kind = .row_compare, .op = .eq, .a = left, .ty = .boolean, .constant = isConstant(context, left) });
                } else {
                    if (context.node(item).kind != .row_constructor) return error.UndefinedFunction;
                    comparison = try context.pool.add(.{ .kind = .binary, .op = .eq, .a = left, .b = item });
                    try bindRowCompare(context, scope, comparison);
                }
                if (head == none) head = comparison else context.node(tail).next = comparison;
                tail = comparison;
                item = next;
            }
            n.* = .{ .kind = .row_in, .b = head, .negated = n.negated, .ty = .boolean, .constant = listConstant(context, head), .next = n.next, .name = n.name };
            item = head;
            while (item != none) : (item = context.node(item).next) try context.pool.raise(id, item);
        }

        fn simpleRangeOperand(n: *const ast.Node) bool {
            return switch (n.kind) {
                .column, .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal => true,
                .cast => n.date_bound,
                else => false,
            };
        }

        fn rangeComparison(context: *const Context, scope: *const Scope, left: u16, right: u16, op: ast.Op) Error!u16 {
            const a = try cloneTree(context, left);
            const b = try cloneTree(context, right);
            const id = try context.pool.add(.{ .kind = .binary, .op = op, .a = a, .b = b, .ty = .boolean });
            const n = context.node(id);
            const left_row = context.node(a).kind == .row_constructor;
            const right_row = context.node(b).kind == .row_constructor;
            if (left_row or right_row) {
                if ((left_row and context.node(b).kind == .null_literal) or (right_row and context.node(a).kind == .null_literal)) {
                    context.pool.discarded_row_constants = true;
                    const row = if (left_row) a else b;
                    n.* = .{ .kind = .row_compare, .op = op, .a = row, .ty = .boolean, .constant = isConstant(context, row), .depth = n.depth };
                } else try bindRowCompare(context, scope, id);
            } else {
                if (context.node(a).ty == .json or context.node(b).ty == .json) return error.UndefinedFunction;
                try comparable(context, &n.a, &n.b);
                n.constant = isConstant(context, n.a) and isConstant(context, n.b);
                try context.pool.raise(id, n.a);
                try context.pool.raise(id, n.b);
                try deriveCollation(context, id);
            }
            return id;
        }

        fn rangeBoolean(context: *const Context, kind: ast.NodeKind, a: u16, b: u16) Error!u16 {
            return context.pool.add(.{ .kind = kind, .a = a, .b = b, .ty = .boolean, .constant = isConstant(context, a) and isConstant(context, b) });
        }

        fn bindBetween(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            for ([_]u16{n.a, n.b, n.c}) |part| {
                if (context.node(part).kind == .row_constructor) try bindRowFields(context, scope, part) else try typeExpr(context, scope, part);
            }
            const a = context.node(n.a); const b = context.node(n.b); const c = context.node(n.c);
            // Keep the existing compact date/integral scan shape where operands
            // are repeatable simple values in the same comparison domain.
            if (!n.symmetric and a.ty != .unknown and a.ty != .json and
                a.kind != .row_constructor and b.kind != .row_constructor and c.kind != .row_constructor and
                simpleRangeOperand(a) and simpleRangeOperand(b) and simpleRangeOperand(c) and
                ((a.ty == b.ty and a.ty == c.ty) or (value.integral(a.ty) and value.integral(b.ty) and value.integral(c.ty)))) {
                n.ty = .boolean;
                n.constant = isConstant(context, n.a) and isConstant(context, n.b) and isConstant(context, n.c);
                return;
            }
            const first = try rangeComparison(context, scope, n.a, n.b, if (n.negated) .lt else .ge);
            const second = try rangeComparison(context, scope, n.a, n.c, if (n.negated) .gt else .le);
            const inner: ast.NodeKind = if (n.negated) .or_op else .and_op;
            var left = first; var right = second; var kind = inner;
            if (n.symmetric) {
                left = try rangeBoolean(context, inner, first, second);
                const third = try rangeComparison(context, scope, n.a, n.c, if (n.negated) .lt else .ge);
                const fourth = try rangeComparison(context, scope, n.a, n.b, if (n.negated) .gt else .le);
                right = try rangeBoolean(context, inner, third, fourth);
                kind = if (n.negated) .and_op else .or_op;
            }
            n.* = .{ .kind = kind, .a = left, .b = right, .ty = .boolean, .constant = isConstant(context, left) and isConstant(context, right), .next = n.next, .name = n.name };
            try context.pool.raise(id, left);
            try context.pool.raise(id, right);
        }

        fn typeExpr(context: *const Context, scope: *const Scope, id: u16) Error!void {
            try stack_guard.check();
            typeExprKind(context, scope, id) catch |err| return unresolvedCall(context, id, err);
            try deriveCollation(context, id);
        }

        /// A function or operator no candidate takes (42883): ParseFuncOrColumn's
        /// `function f(integer) does not exist` and op_error's `operator
        /// does not exist: text - integer`, with their HINT; an argument's
        /// own error (described first) is kept.
        noinline fn unresolvedCall(context: *const Context, id: u16, err: Error) Error {
            if (err != error.UndefinedFunction) return err;
            const report = context.report orelse return err;
            if (report.active and report.err == err) return err;
            const n = context.node(id);
            switch (n.kind) {
                .function => {
                    if (n.name.len == 0) return err;
                    const builder = failAt(context, err, identStart(if (n.qualifier.len != 0) n.qualifier else n.name));
                    if (n.qualifier.len != 0) {
                        _ = builder.message("function {s}.", .{toName(context, n.qualifier).slice()});
                        report.append(.message, toName(context, n.name).slice());
                    } else _ = builder.message("function {s}", .{toName(context, n.name).slice()});
                    report.append(.message, "(");
                    var item = n.b;
                    var first = true;
                    while (item != none) : (item = context.node(item).next) {
                        if (!first) report.append(.message, ", ");
                        first = false;
                        report.append(.message, typeDisplayName(context.node(item).ty));
                    }
                    report.append(.message, ") does not exist");
                    _ = builder.hint("No function matches the given name and argument types. You might need to add explicit type casts.", .{});
                },
                .binary => {
                    const symbol = operatorSymbol(n.op) orelse return err;
                    _ = fail(context, err).message("operator does not exist: {s} {s} {s}", .{ typeDisplayName(context.node(n.a).ty), symbol, typeDisplayName(context.node(n.b).ty) })
                        .hint("No operator matches the given name and argument types. You might need to add explicit type casts.", .{});
                },
                .unary => {
                    const symbol = operatorSymbol(n.op) orelse return err;
                    _ = fail(context, err).message("operator does not exist: {s} {s}", .{ symbol, typeDisplayName(context.node(n.a).ty) })
                        .hint("No operator matches the given name and argument type. You might need to add an explicit type cast.", .{});
                },
                else => {},
            }
            return err;
        }

        /// format_type_be's name of a bound type (`unknown` for an untyped
        /// literal).
        fn typeDisplayName(ty: ast.Type) []const u8 {
            if (ty == .unknown) return "unknown";
            return types.sqlTypeName(types.dataTypeOf(ty));
        }

        fn operatorSymbol(op: ast.Op) ?[]const u8 {
            return switch (op) {
                .add, .pos => "+",
                .sub, .neg => "-",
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
                .bit_and => "&",
                .bit_or => "|",
                .bit_xor => "#",
                .shift_left => "<<",
                .shift_right => ">>",
                .bit_not => "~",
                .arrow => "->",
                .arrow_text => "->>",
                .path => "#>",
                .path_text => "#>>",
                .contains => "@>",
                .contained => "<@",
                .overlap => "&&",
                else => null,
            };
        }

        /// parse_collate.c (collation.sig): a COLLATE clause needs a
        /// collatable (or still untyped) operand (42804) and an existing
        /// collation (42704, 0A000; user collations resolve through the
        /// catalog). A node's inputs merge their collations
        /// (merge_collation_state: two different explicit ones are 42P21,
        /// two different non-default implicit ones conflict); the merged
        /// state is the node's input collation (`input_ctype`) and, for a
        /// collatable result, its own collation. A collatable result
        /// without collatable inputs takes its type's collation; a column
        /// keeps its stored one (bindColumn). Only collatable inputs count,
        /// and a CASE's result comes from its THEN / ELSE values.
        fn deriveCollation(context: *const Context, id: u16) Error!void {
            const n = context.node(id);
            if (n.collate_clause) {
                if (!collation.collatable(n.ty)) return error.TypeMismatch;
                switch (n.collation_state) {
                    .pending => {
                        n.collation = try resolveCollationName(context, n.collation);
                        n.collation_state = .explicit;
                    },
                    .unsupported => return error.UnsupportedStatement,
                    .explicit => {},
                    else => n.collation_state = .explicit,
                }
            }
            var merged: collation.Merge = .{};
            const Collations = struct {
                fn add(c: *const Context, child: u16, into: *collation.Merge) Error!void {
                    if (child == none) return;
                    const node = c.node(child);
                    if (!collation.collatable(node.ty)) return;
                    // A collatable input without a collation (InvalidOid).
                    if (node.collation_state == .none and node.collation == collation.no_collation) into.missing = true;
                    try into.add(node.collation, node.collation_state);
                }
            };
            switch (n.kind) {
                .case_expr => {
                    var arm = n.b;
                    while (arm != none) : (arm = context.node(arm).next) {
                        try Collations.add(context, context.node(arm).b, &merged);
                        // CASE x WHEN v: each `x = v` has its own collation.
                        if (n.a != none) {
                            var compared: collation.Merge = .{};
                            try Collations.add(context, n.a, &compared);
                            try Collations.add(context, context.node(arm).a, &compared);
                            context.node(arm).input_ctype = mergedCtype(context, compared);
                        }
                    }
                    try Collations.add(context, n.c, &merged);
                },
                .function, .coalesce, .in_list => {
                    try Collations.add(context, n.a, &merged);
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) try Collations.add(context, item, &merged);
                    try Collations.add(context, n.c, &merged);
                },
                .in_subquery => {
                    try Collations.add(context, n.a, &merged);
                    // The subquery's column takes part (implicitly).
                    if (context.plans) |plans| if (n.integer >= 0 and n.integer < plans.len) {
                        const plan = &plans.items[@intCast(n.integer)];
                        if (plan.count != 0 and collation.collatable(plan.tys[0])) {
                            const oid = planColumnCollation(context, plan, 0, plan.tys[0]);
                            if (oid != collation.none_oid) try merged.add(oid, .implicit);
                        }
                    };
                },
                .scalar_subquery, .exists_subquery, .column, .row_compare, .row_in => try Collations.add(context, n.a, &merged),
                else => {
                    try Collations.add(context, n.a, &merged);
                    try Collations.add(context, n.b, &merged);
                    try Collations.add(context, n.c, &merged);
                },
            }
            n.input_ctype = mergedCtype(context, merged);
            if (n.collate_clause) return;
            if (!collation.collatable(n.ty)) {
                n.collation = collation.none_oid;
                n.collation_state = .none;
            } else if (merged.state != .none) {
                n.collation = merged.oid;
                n.collation_state = merged.state;
            } else if ((n.kind != .column and n.kind != .scalar_subquery) or n.a != none or
                (n.collation_state != .implicit and n.collation != collation.no_collation))
            {
                n.collation = collation.typeCollation(n.ty);
                n.collation_state = if (n.collation == collation.none_oid) .none else .implicit;
            }
            // CoerceToDomain (domains lane): a domain's non-default
            // collation is the result's (implicit) unless the input's is
            // explicit, as parse_collate.c.
            if (n.kind == .cast and n.domain_cast and n.nominal != 0 and merged.state != .explicit and collation.collatable(n.ty)) {
                const domain_collation = domainCollation(context, if (n.nominal_array) n.nominal - 1 else n.nominal);
                if (domain_collation != 0) {
                    n.collation = domain_collation;
                    n.collation_state = .implicit;
                }
            }
        }

        /// A version-2 domain's collation (0: its base type's).
        fn domainCollation(context: *const Context, oid: u32) u32 {
            const objects = compositeCatalog(context) orelse return 0;
            const index = objects.byOid(.domain, oid, context.snapshot) orelse return 0;
            const domain = &objects.items[index].domain;
            return if (domain.version == 1) 0 else domain.collation;
        }

        /// A conversion node (cast) over `operand`: its input collation, and
        /// the operand's collation for a collatable result (else none).
        fn castCollation(context: *const Context, cast_id: u16, operand: u16) void {
            const cast = context.node(cast_id);
            const inner = context.node(operand);
            const carried = collation.collatable(inner.ty) and inner.collation_state != .none;
            var merged: collation.Merge = .{};
            if (carried) merged = .{ .oid = inner.collation, .state = inner.collation_state };
            merged.missing = collation.collatable(inner.ty) and inner.collation_state == .none and inner.collation == collation.no_collation;
            cast.input_ctype = mergedCtype(context, merged);
            if (!collation.collatable(cast.ty)) {
                cast.collation = collation.none_oid;
                cast.collation_state = .none;
            } else if (carried) {
                cast.collation = inner.collation;
                cast.collation_state = inner.collation_state;
            } else {
                cast.collation = collation.typeCollation(cast.ty);
                cast.collation_state = if (cast.collation == collation.none_oid) .none else .implicit;
            }
        }

        /// The ctype a merged input collation selects (indeterminate for a
        /// conflict, the database's when there is none).
        fn mergedCtype(context: *const Context, merged: collation.Merge) collation.Ctype {
            return switch (merged.state) {
                .conflict => .indeterminate,
                .implicit, .explicit => collationCtype(context, merged.oid),
                else => if (merged.missing) .indeterminate else .utf8,
            };
        }

        /// The ctype of collation `oid` (a built-in, or a user collation's
        /// catalog flags).
        fn collationCtype(context: *const Context, oid: u32) collation.Ctype {
            if (collation.builtin(oid)) return collation.builtinCtype(oid);
            const objects = compositeCatalog(context) orelse return .utf8;
            const index = objects.byOid(.collation, oid, context.snapshot) orelse return .utf8;
            return collation.flagsCtype(objects.items[index].flags);
        }

        /// The collation OID of a parsed COLLATE clause (a built-in, or a
        /// user collation the catalog names).
        fn clauseCollation(context: *const Context, clause: ast.CollateClause) Error!u32 {
            return switch (clause.state) {
                .explicit => clause.value,
                .pending => resolveCollationName(context, clause.value),
                .unsupported => error.UnsupportedStatement,
                else => collation.default_oid,
            };
        }

        /// A user collation named in COLLATE (Pool.collation_names slot):
        /// a qualified name in its schema (3F000 / 42501 for the schema),
        /// an unqualified one on the search path with pg_catalog where it
        /// ranks; 42704 when none exists.
        pub fn resolveCollationName(context: *const Context, slot: u32) Error!u32 {
            if (slot >= context.pool.collation_name_len) return error.UndefinedObject;
            const ref = context.pool.collation_names[slot];
            // An inner COLLATE clause (an earlier slot) is checked first.
            if (ref.inner < slot) _ = try resolveCollationName(context, ref.inner);
            if (ref.builtin != 0) return ref.builtin;
            if (ref.unsupported) return error.UnsupportedStatement;
            const name = toName(context, ref.name);
            const objects = compositeCatalog(context);
            if (ref.schema.len != 0) {
                const namespace = try qualifierNamespace(context, ref.schema);
                if (namespace == catalog.catalog_namespace) {
                    if (collation.builtinByName(name.slice())) |oid| return oid;
                    if (collation.foreignBuiltin(name.slice())) return error.UnsupportedStatement;
                }
                const store = objects orelse return error.UndefinedObject;
                const index = store.byName(.collation, namespace, name.slice(), context.snapshot) orelse return error.UndefinedObject;
                return store.items[index].oid;
            }
            const store = objects orelse return error.UndefinedObject;
            const path: []const u32 = if (context.routine_path_known) context.routine_path else &.{catalog.public_namespace};
            for (0..path.len + 1) |rank| {
                if (rank == context.catalog_rank or (rank == path.len and context.catalog_rank > path.len)) {
                    if (store.byName(.collation, catalog.catalog_namespace, name.slice(), context.snapshot)) |index| return store.items[index].oid;
                }
                if (rank == path.len) break;
                if (store.byName(.collation, path[rank], name.slice(), context.snapshot)) |index| return store.items[index].oid;
            }
            return error.UndefinedObject;
        }

        fn typeExprKind(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            n.constant = true;
            switch (n.kind) {
                .null_literal => n.ty = .unknown,
                .bool_literal => n.ty = .boolean,
                .int_literal => n.ty = if (n.integer >= -2147483648 and n.integer <= 2147483647) .int4 else .int8,
                .text_literal => n.ty = .unknown,
                .decimal_literal => {
                    // Validated now (54000 beyond numeric_digits).
                    const raw = n.name.span.slice(context.source);
                    const number = try Io.parse(.numeric, -1, raw, context.session);
                    n.ty = .numeric;
                    if (!context.legacy and context.dialect == .mysql and config.numeric_digits >= 20) classify: {
                        for (raw) |byte| if (byte < '0' or byte > '9') break :classify;
                        const magnitude = types.mysqlUnsignedValue(&number.numeric) orelse break :classify;
                        if (magnitude > 9223372036854775807) n.ty = .mysql_bigint_unsigned;
                    }
                },
                .param => {
                    // `$n` of a routine body is its n-th parameter (B11 wave 3).
                    if (context.variables) |variables| if (variables.covers(context.pool, n)) {
                        if (n.integer < 1 or n.integer > variables.parameters) return error.UndefinedParameter;
                        const index: usize = @intCast(n.integer - 1);
                        const item = &variables.items[index];
                        bindVariableNode(n, 0, index, 0, item.ty, item.typmod);
                        return;
                    };
                    const params = context.params orelse return error.UndefinedParameter;
                    // Extended-protocol parameters: a declared type, or
                    // unknown until the context types it (U-02).
                    if (params.inferred) |list| {
                        if (n.integer < 1 or n.integer > list.len) return error.UndefinedParameter;
                        n.ty = list[@intCast(n.integer - 1)];
                        n.typmod = -1;
                        n.constant = false;
                        return;
                    }
                    // PREPARE without a declared type for $n (PostgreSQL
                    // infers one from context; not here): 42P18.
                    if (n.integer < 1 or n.integer > params.count) return error.IndeterminateDatatype;
                    n.ty = params.types[@intCast(n.integer - 1)];
                    n.typmod = -1;
                    n.constant = false;
                },
                // DEFAULT outside an INSERT VALUES item or SET value (42601).
                .values_row, .default_value => return error.Syntax,
                .row_constructor => try bindRecordValue(context, scope, id),
                .field_select => try bindFieldSelect(context, scope, id),
                // Internal comparison lists have already bound every field.
                .row_compare, .row_in => { n.ty = .boolean; n.constant = isConstant(context, n.a) and listConstant(context, n.b); },
                // A named or VARIADIC call argument: typed through its value;
                // bindRoutineCall unwraps it (B11 wave 4).
                .named_argument => {
                    try typeExpr(context, scope, n.a);
                    const inner = context.node(n.a);
                    n.ty = inner.ty;
                    n.typmod = inner.typmod;
                    n.constant = false;
                },
                .function => try typeFunction(context, scope, n),
                .when_arm => unreachable,
                .column => {
                    // `t.*` as a value: t's whole row (records lane).
                    if (n.star) return if (context.dialect == .postgres and n.qualifier.len != 0) bindStarRow(context, scope, n) else error.Syntax;
                    try resolveColumn(context, scope, n);
                },
                .catalog_tableoid => n.constant = false,
                // Already typed (a shared subtree typed twice).
                .aggregate => n.constant = false,
                .scalar_subquery, .exists_subquery, .in_subquery => try typeSubquery(context, scope, n),
                .unary => {
                    try typeExpr(context, scope, n.a);
                    const ty = context.node(n.a).ty;
                    if (ty == .mysql_bigint_unsigned) {
                        // A sign immediately before a literal is not
                        // unsigned column arithmetic. A negative literal
                        // above the signed range remains exact DECIMAL.
                        if (context.node(n.a).kind != .decimal_literal or n.op == .bit_not)
                            return error.UnsupportedStatement;
                        n.ty = if (n.op == .neg) .numeric else .mysql_bigint_unsigned;
                        n.constant = isConstant(context, n.a);
                        return;
                    }
                    if (ty == .unknown) return error.AmbiguousFunction;
                    if (try extUnary(context, n)) return;
                    if (!value.numericCategory(ty) and ty != .interval) return error.UndefinedFunction;
                    if (n.op == .bit_not and !value.integral(ty)) return error.UndefinedFunction;
                    n.ty = ty;
                    n.constant = isConstant(context, n.a);
                },
                .binary => {
                    if (rowWise(context, n)) return bindRowCompare(context, scope, id);
                    try typeExpr(context, scope, n.a);
                    try typeExpr(context, scope, n.b);
                    n.constant = isConstant(context, n.a) and isConstant(context, n.b);
                    if (try extOperator(context, n)) return;
                    if (try geometryOperator(context, n)) return;
                    if (try multirangeOperator(context, n)) return;
                    switch (n.op) {
                        .eq, .ne, .lt, .le, .gt, .ge, .is_distinct, .is_not_distinct => {
                            try comparable(context, &n.a, &n.b);
                            n.ty = .boolean;
                        },
                        .add, .sub, .mul, .div, .mod => if (n.op == .sub and context.node(n.a).ty == .jsonb) try jsonOperatorCall(context, n, .jsonb_minus_op) else try arithmeticType(context, n),
                        .delete_path => try jsonOperatorCall(context, n, .jsonb_delete_path_op),
                        .exists_any => try jsonOperatorCall(context, n, .jsonb_exists_any_op),
                        .exists_all => try jsonOperatorCall(context, n, .jsonb_exists_all_op),
                        .path_exists => try jsonOperatorCall(context, n, .jsonb_path_exists_op),
                        // @@ is also tsvector @@ tsquery (either order).
                        .path_match => if (textSearchType(context.node(n.a).ty) or textSearchType(context.node(n.b).ty) or
                            (textOrUnknown(context.node(n.a).ty) and textOrUnknown(context.node(n.b).ty)))
                        {
                            n.op = .text_match;
                            try textMatchOperator(context, n);
                        } else try jsonOperatorCall(context, n, .jsonb_path_match_op),
                        .concat => {
                            const left_ty = context.node(n.a).ty;
                            const right_ty = context.node(n.b).ty;
                            // tsvector || tsvector (wave 4 text-json).
                            if ((left_ty == .tsvector and (right_ty == .tsvector or right_ty == .unknown)) or (right_ty == .tsvector and left_ty == .unknown)) {
                                try coerce(context, n.a, .tsvector);
                                try coerce(context, n.b, .tsvector);
                                n.ty = .tsvector;
                                return;
                            }
                            if (types.isArray(left_ty) or types.isArray(right_ty)) {
                                n.ty = try arrayConcatTypes(context, &n.a, &n.b, .operator);
                                n.typmod = recordArrayTypmod(context, n.ty, n.a, n.b);
                                return;
                            }
                            // record[] || x appends to the array in PostgreSQL (T133).
                            if (types.pseudoRecord(left_ty) or types.pseudoRecord(right_ty)) return error.UnsupportedStatement;
                            if ((left_ty == .jsonb and (right_ty == .jsonb or right_ty == .unknown)) or
                                (right_ty == .jsonb and left_ty == .unknown)) {
                                try coerce(context, n.a, .jsonb);
                                try coerce(context, n.b, .jsonb);
                                n.ty = .jsonb;
                                return;
                            }
                            // bytea || bytea (byteacat); an untyped side is bytea.
                            if ((left_ty == .bytea and (right_ty == .bytea or right_ty == .unknown)) or
                                (right_ty == .bytea and left_ty == .unknown)) {
                                try coerce(context, n.a, .bytea);
                                try coerce(context, n.b, .bytea);
                                n.ty = .bytea;
                                return;
                            }
                            // text || text, text || anynonarray, anynonarray || text.
                            if (context.node(n.a).ty == .unknown) try coerce(context, n.a, .text);
                            if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .text);
                            if (context.node(n.a).ty == .bpchar) n.a = try convert(context, n.a, .text, -1, .implicit);
                            if (context.node(n.b).ty == .bpchar) n.b = try convert(context, n.b, .text, -1, .implicit);
                            if (!value.stringType(context.node(n.a).ty) and !value.stringType(context.node(n.b).ty)) return error.UndefinedFunction;
                            n.ty = .text;
                        },
                        .contains, .contained => if (geometricType(context.node(n.a).ty) or geometricType(context.node(n.b).ty)) try geometricOperator(context, n) else if (types.isRange(context.node(n.a).ty) or types.isRange(context.node(n.b).ty)) try rangeOperator(context, n) else if (types.isArray(context.node(n.a).ty) or types.isArray(context.node(n.b).ty)) try arrayContainment(context, n) else try jsonOperator(context, n),
                        .distance, .same => try geometricOperator(context, n),
                        .overlap => if (geometricType(context.node(n.a).ty) or geometricType(context.node(n.b).ty)) try geometricOperator(context, n) else if (types.isRange(context.node(n.a).ty) or types.isRange(context.node(n.b).ty)) try rangeOperator(context, n) else if (networkType(context.node(n.a).ty) or networkType(context.node(n.b).ty)) try networkOperator(context, n) else try arrayContainment(context, n),
                        .within_eq, .contains_eq => try networkOperator(context, n),
                        .over_left, .over_right, .adjacent => try rangeOperator(context, n),
                        .arrow, .arrow_text, .path, .path_text, .exists => try jsonOperator(context, n),
                        .shift_left, .shift_right => if (types.isRange(context.node(n.a).ty) or types.isRange(context.node(n.b).ty)) try rangeOperator(context, n) else if (networkType(context.node(n.a).ty) or networkType(context.node(n.b).ty)) try networkOperator(context, n) else try bitwiseType(context, n),
                        .bit_and, .bit_or, .bit_xor => try bitwiseType(context, n),
                        .regex_match => try regexOperator(context, n),
                        .text_match => try textMatchOperator(context, n),
                        // record_image_* over two records (records lane).
                        .image_eq, .image_ne, .image_lt, .image_le, .image_gt, .image_ge => {
                            if (context.node(n.a).ty != .record or context.node(n.b).ty != .record) {
                                if (context.node(n.a).ty != .unknown and context.node(n.b).ty != .unknown) return error.UndefinedFunction;
                            }
                            try comparableRecords(context, &n.a, &n.b);
                            n.ty = .boolean;
                        },
                        .neg, .pos, .bit_not => unreachable,
                    }
                },
                .and_op, .or_op => {
                    try typeExpr(context, scope, n.a);
                    try booleanArgument(context, n.a);
                    try typeExpr(context, scope, n.b);
                    try booleanArgument(context, n.b);
                    n.ty = .boolean;
                    n.constant = isConstant(context, n.a) and isConstant(context, n.b);
                },
                .not_op => {
                    try typeExpr(context, scope, n.a);
                    try booleanArgument(context, n.a);
                    n.ty = .boolean;
                    n.constant = isConstant(context, n.a);
                },
                .test_op => {
                    if (context.node(n.a).kind == .row_constructor) {
                        if (n.test_kind != .is_null and n.test_kind != .is_not_null) return error.TypeMismatch;
                        try bindRowFields(context, scope, n.a);
                        var item = context.node(n.a).b;
                        while (item != none) : (item = context.node(item).next) {
                            if (context.node(item).ty == .unknown) try coerce(context, item, .text);
                        }
                        n.ty = .boolean;
                        n.constant = listConstant(context, context.node(n.a).b);
                        return;
                    }
                    try typeExpr(context, scope, n.a);
                    if (n.test_kind == .is_null or n.test_kind == .is_not_null) {
                        if (context.node(n.a).ty == .unknown) try coerce(context, n.a, .text);
                    } else try booleanArgument(context, n.a);
                    n.ty = .boolean;
                    n.constant = isConstant(context, n.a);
                },
                .between => {
                    try bindBetween(context, scope, id);
                },
                .in_list => {
                    if (context.node(n.a).kind == .row_constructor) return bindRowIn(context, scope, id);
                    try typeExpr(context, scope, n.a);
                    var result: ast.Type = context.node(n.a).ty;
                    var unsigned = result == .mysql_bigint_unsigned;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        try typeExpr(context, scope, item);
                        unsigned = unsigned or context.node(item).ty == .mysql_bigint_unsigned;
                    }
                    if (unsigned) {
                        n.a = try unsignedComparisonOperand(context, n.a);
                        var previous: u16 = none;
                        item = n.b;
                        while (item != none) {
                            const following = context.node(item).next;
                            const resolved = try unsignedComparisonOperand(context, item);
                            if (previous == none) n.b = resolved else context.node(previous).next = resolved;
                            context.node(resolved).next = following;
                            previous = resolved;
                            item = following;
                        }
                        n.ty = .boolean;
                        n.constant = isConstant(context, n.a) and listConstant(context, n.b);
                        return;
                    }
                    item = n.b;
                    while (item != none) : (item = context.node(item).next)
                        try unifyInto(&result, context.node(item).ty);
                    if (result == .unknown) result = .text;
                    if (result == .json) return error.UndefinedFunction;
                    if (value.integral(result)) {
                        // int2/int4/int8 cells compare directly.
                        if (context.node(n.a).ty == .unknown) try coerce(context, n.a, result);
                        item = n.b;
                        while (item != none) : (item = context.node(item).next) {
                            const ty = context.node(item).ty;
                            if (ty == .unknown) try coerce(context, item, result) else if (!value.integral(ty)) return error.UndefinedFunction;
                        }
                    } else if (types.enumType(result)) {
                        // Enum labels read with the enum's type (domains lane).
                        var typmod = if (context.node(n.a).ty == result) outputTypmod(context, n.a) else -1;
                        if (typmod <= 0) typmod = listTypmod(context, n.b, result);
                        n.a = try convert(context, n.a, result, typmod, .implicit);
                        n.b = try convertListTyped(context, n.b, result, typmod);
                    } else {
                        n.a = try convert(context, n.a, result, -1, .implicit);
                        n.b = try convertList(context, n.b, result);
                    }
                    n.ty = .boolean;
                    n.constant = isConstant(context, n.a) and listConstant(context, n.b);
                },
                .like => {
                    try typeExpr(context, scope, n.a);
                    try typeExpr(context, scope, n.b);
                    try coerce(context, n.a, .text);
                    try coerce(context, n.b, .text);
                    if (context.node(n.b).ty == .bpchar) n.b = try convert(context, n.b, .text, -1, .implicit);
                    // name LIKE text (namelike) and varchar share text's
                    // representation; bpchar LIKE text reads the padded value.
                    const left_ty = context.node(n.a).ty;
                    const right_ty = context.node(n.b).ty;
                    if (!value.characterType(left_ty) or !value.stringType(right_ty)) return error.UndefinedFunction;
                    if (n.c != none) {
                        try typeExpr(context, scope, n.c);
                        try coerce(context, n.c, .text);
                        if (context.node(n.c).ty == .bpchar) n.c = try convert(context, n.c, .text, -1, .implicit);
                        const escape_ty = context.node(n.c).ty;
                        if (!value.stringType(escape_ty)) return error.UndefinedFunction;
                    }
                    n.ty = .boolean;
                    n.constant = isConstant(context, n.a) and isConstant(context, n.b) and isConstant(context, n.c);
                },
                .case_expr => {
                    var constant = true;
                    if (n.a != none) {
                        try typeExpr(context, scope, n.a);
                        constant = isConstant(context, n.a);
                    }
                    var result: ast.Type = .unknown;
                    var arm = n.b;
                    while (arm != none) : (arm = context.node(arm).next) {
                        const entry = context.node(arm);
                        try typeExpr(context, scope, entry.a);
                        if (n.a != none) try comparable(context, &n.a, &entry.a) else try booleanArgument(context, entry.a);
                        try typeExpr(context, scope, entry.b);
                        try unifyInto(&result, context.node(entry.b).ty);
                        entry.constant = isConstant(context, entry.a) and isConstant(context, entry.b);
                        constant = constant and entry.constant;
                    }
                    if (n.c != none) {
                        try typeExpr(context, scope, n.c);
                        try unifyInto(&result, context.node(n.c).ty);
                        constant = constant and isConstant(context, n.c);
                    }
                    if (result == .unknown) result = .text;
                    const widen = !value.integral(result);
                    // Records take the arms' composite type (composite lane).
                    var result_typmod: i32 = -1;
                    if (result == .record) {
                        arm = n.b;
                        while (arm != none) : (arm = context.node(arm).next) try commonRecordTypmod(context, context.node(arm).b, &result_typmod);
                        if (n.c != none) try commonRecordTypmod(context, n.c, &result_typmod);
                    }
                    arm = n.b;
                    while (arm != none) : (arm = context.node(arm).next) {
                        const entry = context.node(arm);
                        if (widen) entry.b = try convert(context, entry.b, result, result_typmod, .implicit) else try coerce(context, entry.b, result);
                    }
                    if (n.c != none) {
                        if (widen) n.c = try convert(context, n.c, result, result_typmod, .implicit) else try coerce(context, n.c, result);
                    }
                    n.ty = result;
                    n.typmod = result_typmod;
                    n.constant = constant;
                },
                .coalesce => {
                    const mysql = n.func == .mysql_ifnull;
                    var result: ast.Type = .unknown;
                    var item = n.b;
                    while (item != none) : (item = context.node(item).next) {
                        try typeExpr(context, scope, item);
                        const arg = context.node(item);
                        if (mysql and arg.ty != .int4 and arg.ty != .int8 and arg.kind != .null_literal) return error.UnsupportedStatement;
                        const ty: ast.Type = if (mysql and signedLiteral(context, item) != null) .int8 else arg.ty;
                        try unifyInto(&result, ty);
                    }
                    if (result == .unknown) {
                        if (mysql) return error.UnsupportedStatement;
                        result = .text;
                    }
                    if (value.integral(result)) {
                        item = n.b;
                        while (item != none) : (item = context.node(item).next) try coerce(context, item, result);
                    } else if (result == .record) {
                        // Records take the arguments' composite type.
                        var result_typmod: i32 = -1;
                        item = n.b;
                        while (item != none) : (item = context.node(item).next) try commonRecordTypmod(context, item, &result_typmod);
                        var previous: u16 = none;
                        item = n.b;
                        while (item != none) {
                            const following = context.node(item).next;
                            const converted = try convert(context, item, .record, result_typmod, .implicit);
                            context.node(converted).next = following;
                            if (converted != item) context.node(item).next = none;
                            if (previous == none) n.b = converted else context.node(previous).next = converted;
                            previous = converted;
                            item = following;
                        }
                        n.typmod = result_typmod;
                    } else n.b = try convertList(context, n.b, result);
                    // An enum result keeps its type (domains lane).
                    if (types.enumType(result)) n.typmod = listTypmod(context, n.b, result);
                    n.ty = result;
                    n.constant = listConstant(context, n.b);
                },
                .nullif => {
                    try typeExpr(context, scope, n.a);
                    try typeExpr(context, scope, n.b);
                    const original = context.node(n.a).ty;
                    const right = context.node(n.b).ty;
                    // PostgreSQL has direct cross-type equality operators for
                    // these families. Our comparison casts must not change the
                    // returned first operand's type or representation.
                    const preserve = ((original == .float4 or original == .float8) and
                        (right == .float4 or right == .float8)) or
                        (value.datetime(original) and value.datetime(right)) or
                        (value.stringType(original) and value.stringType(right));
                    try comparable(context, &n.a, &n.b);
                    n.ty = if (preserve) original else context.node(n.a).ty;
                    n.constant = isConstant(context, n.a) and isConstant(context, n.b);
                },
                .cast => {
                    n.date_bound=false;
                    if (n.flat_record_cast) return;
                    // A domain named anywhere in an expression (S071, B11
                    // wave 5); composite types too (composite lane); enums
                    // only as a projected root.
                    if (n.cast_type == .unknown and !try bindDomainCast(context, n) and !try bindEnumCast(context, n)) {
                        // `x::name[]` (records lane): an array of a composite type.
                        if (n.star) return bindCompositeArrayCast(context, scope, id);
                        if (try bindCompositeCast(context, scope, id)) return;
                        return error.UnsupportedStatement;
                    }
                    if (n.cast_type == .record) return bindRecordCast(context, scope, id, n.typmod);
                    if (ast.regKind(n.typmod) != .none) return regCast(context, scope, n);
                    if (n.typmod == ast.mysql_integer_cast_typmod) {
                        if (context.dialect != .mysql or (n.cast_type == .mysql_bigint_unsigned and config.numeric_digits < 20))
                            return error.UnsupportedStatement;
                        try typeExpr(context, scope, n.a);
                        const input = context.node(n.a).ty;
                        if (!value.integral(input) and input != .mysql_bigint_unsigned and !knownNull(context, n.a))
                            return error.UnsupportedStatement;
                        n.ty = n.cast_type;
                        n.constant = isConstant(context, n.a);
                        return;
                    }
                    const target = n.cast_type;
                    const inner = context.node(n.a);
                    if (inner.kind == .function and inner.func == .array_constructor and inner.b == none and types.isArray(target)) {
                        // ARRAY[]::type[]: the cast supplies the element type.
                        inner.ty = target;
                        inner.constant = true;
                    } else if (inner.kind == .decimal_literal and (target == .float4 or target == .float8) and lexer.plainDecimal(inner.name.span.slice(context.source))) {
                        // numeric -> float8 is float8in of the numeric's text,
                        // so a float-cast literal is parsed as a float directly
                        // (no NUMERIC capacity limit for 1e100::float8).
                        _ = try Io.parse(target, -1, inner.name.span.slice(context.source), context.session);
                        inner.ty = target;
                        inner.constant = true;
                    } else try typeExpr(context, scope, n.a);
                    const reg = context.node(n.a).reg;
                    if (target == .text and reg != .none) {
                        // regclass/regtype output: the relation or type name.
                        n.kind = .function;
                        n.func = switch (reg) { .regclass => .regclass_out, .regtype => .regtype_out, .regnamespace => .regnamespace_out, .regprocedure => .regprocedure_out, .none => unreachable };
                        n.b = n.a;
                        n.a = none;
                        n.ty = .text;
                        n.constant = false;
                        return;
                    }
                    // A user cast (CREATE CAST) wins (composite lane).
                    if (try userCastConversion(context, n.a, target, n.typmod, .explicit)) |converted| n.a = converted;
                    const from = context.node(n.a).ty;
                    // Between enums only the same type (42846).
                    if (types.enumType(target) and from == target and outputTypmod(context, n.a) > 0 and outputTypmod(context, n.a) != n.typmod) return error.CannotCoerce;
                    if (from == .unknown) {
                        intervalLiteralTypmod(context.node(n.a), target, n.typmod);
                        // An untyped literal is read as the enum's label.
                        if (types.enumType(target)) context.node(n.a).typmod = n.typmod;
                        try coerce(context, n.a, target);
                    } else if (!value.castable(from, target, .explicit)) return error.CannotCoerce;
                    // Typmods are validated at bind time (eval applies them).
                    if (n.typmod >= 0 and context.node(n.a).kind == .text_literal) {
                        const text = E.literalText(context.source, context.node(n.a).text);
                        _ = try Io.parseCast(target, n.typmod, text.slice(), context.session);
                    }
                    n.ty = target;
                    n.constant = !n.domain_cast and isConstant(context, n.a);
                    const bound=context.node(n.a);
                    if(target==.date and !n.domain_cast and bound.kind==.text_literal and bound.ty==.date and bound.date_bound) {
                        n.date_bound=true;n.integer=bound.integer;
                    }
                },
                .at_zone => try typeAtZone(context, scope, n),
            }
        }

        /// `x AT TIME ZONE zone` (zone text or interval), `x AT LOCAL` and
        /// timezone([zone,] x): timestamp <-> timestamptz, and time / timetz
        /// to timetz.
        fn typeAtZone(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            try typeExpr(context, scope, n.a);
            if (n.b != none) try typeExpr(context, scope, n.b);
            var ty = context.node(n.a).ty;
            if (ty == .unknown or ty == .date) {
                n.a = try convert(context, n.a, .timestamptz, -1, .implicit);
                ty = .timestamptz;
            }
            n.ty = switch (ty) {
                .timestamptz => .timestamp,
                .timestamp => .timestamptz,
                .time, .timetz => .timetz,
                else => return error.UndefinedFunction,
            };
            if (n.b != none and context.node(n.b).ty != .interval) {
                n.b = try convert(context, n.b, .text, -1, .implicit);
                if (context.node(n.b).ty != .text) return error.UndefinedFunction;
            }
            n.constant = isConstant(context, n.a) and (n.b == none or isConstant(context, n.b));
        }

        /// Types an expression whose untyped result defaults to text.
        fn valueExpr(context: *const Context, scope: *const Scope, id: u16) Error!void {
            try typeExpr(context, scope, id);
            if (context.node(id).ty == .unknown) try coerce(context, id, .text);
        }

        /// WHERE / ON / policy qualifications: must be boolean. Any number
        /// of leaf predicates (LIM-07): Config.predicates only sizes the
        /// compact scan filters, whose collectors keep the general
        /// evaluator for conditions with more leaves.
        fn bindWhere(context: *const Context, scope: *const Scope, root: u16) Error!u16 {
            if (root == none) return none;
            try typeExpr(context, scope, root);
            try booleanArgument(context, root);
            return root;
        }

        /// A top-level `pk = constant` conjunct, for the primary-key probe.
        fn primaryKey(context: *const Context, entry: *const S.Table, root: u16) u16 {
            const primary = entry.primary_column orelse return none;
            if (root == none) return none;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            stack[0] = root;
            while (used != 0) {
                used -= 1;
                const n = context.node(stack[used]);
                if (n.kind == .and_op) {
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                if (n.kind != .binary or n.op != .eq) continue;
                const left = context.node(n.a);
                const right = context.node(n.b);
                if (left.kind == .column and left.column == primary and statementConstant(right) and storedTag(entry, primary, right.ty)) return n.b;
                if (right.kind == .column and right.column == primary and statementConstant(left) and storedTag(entry, primary, left.ty)) return n.a;
            }
            return none;
        }

        /// A value fixed for the whole statement: a constant subtree, a
        /// statement parameter ($n of PREPARE / EXECUTE) or a routine
        /// variable (PERF-11/15: prepared and routine statements probe the
        /// primary key instead of scanning). Evaluating them cannot fail.
        fn statementConstant(n: *const ast.Node) bool {
            return n.constant or n.kind == .param or (n.kind == .function and n.func == .routine_param);
        }

        // ---- ordered index paths (B11 wave 5) ------------------------------

        pub const no_index: u8 = 0xff;
        /// Values of an IN list an index path walks one by one.
        pub const index_list_capacity: usize = 16;
        const index_conjuncts: usize = 32;

        /// An ordered (btree) index access path of a single-table SELECT.
        /// The executor evaluates the bound expressions once, walks the
        /// index between them, keeps the versions its snapshot sees and
        /// re-checks the whole WHERE on each, so a path only narrows the
        /// rows a scan would test.
        pub const IndexPath = struct {
            which: u8 = no_index,
            /// Leading key elements fixed by `element = bound` (eq[i]) or by
            /// `element IS NULL` (eq[i] == none).
            eq_count: u8 = 0,
            eq: [config.columns]u16 = @splat(none),
            /// Element eq_count: an IN (bounds) list (the in_list node), or
            /// a range (`ranged`: non-NULL, between the bounds that are set).
            list: u16 = none,
            ranged: bool = false,
            low: u16 = none,
            low_inclusive: bool = true,
            high: u16 = none,
            high_inclusive: bool = true,
            /// The walk yields the ORDER BY order (backward: reversed).
            ordered: bool = false,
            backward: bool = false,
            /// Every column the query reads is a key or INCLUDE column.
            covering: bool = false,
            /// Equality on every key column of a UNIQUE index.
            unique_lookup: bool = false,
            /// A USING hash index: one equality (eq[0]), heap order.
            hash: bool = false,
            /// `primary key IN (bounds)` (the in_list node; `which` stays
            /// no_index): each value is looked up through the primary key,
            /// the versions read in heap order without repeats, WHERE
            /// re-checked on each. Used when no index gives an equality.
            primary_list: u16 = none,
        };

        fn collectConjuncts(context: *const Context, root: u16, out: *[index_conjuncts]u16) usize {
            if (root == none) return 0;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            var count: usize = 0;
            stack[0] = root;
            while (used != 0) {
                used -= 1;
                const n = context.node(stack[used]);
                if (n.kind == .and_op) {
                    if (used + 2 > stack.len) continue;
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                if (count == out.len) continue;
                out[count] = stack[used];
                count += 1;
            }
            return count;
        }

        /// A level-0 column of relation 0, through casts that keep its
        /// values and order (integer widening, varchar / text).
        fn indexedColumn(context: *const Context, id: u16) ?u16 {
            var n = context.node(id);
            var depth: usize = 0;
            while (n.kind == .cast) : (depth += 1) {
                if (depth == 4) return null;
                const inner = context.node(n.a);
                if (!keepingCast(inner.ty, n.ty, n.typmod)) return null;
                n = inner;
            }
            if (n.kind != .column or n.level != 0 or n.relation != 0) return null;
            return n.column;
        }

        fn integralWidth(ty: ast.Type) usize {
            return switch (ty) {
                .int2 => 2,
                .int4 => 4,
                .int8 => 8,
                else => 0,
            };
        }

        fn keepingCast(from: ast.Type, to: ast.Type, typmod: i32) bool {
            if (from == to and typmod < 0) return true;
            const from_width = integralWidth(from);
            const to_width = integralWidth(to);
            if (from_width != 0 and to_width != 0) return to_width >= from_width;
            return (from == .varchar or from == .text) and (to == .text or (to == .varchar and typmod < 0));
        }

        /// A row-independent bound: literals, parameters, and casts,
        /// arithmetic and immutable built-in calls over them.
        fn indexBound(context: *const Context, id: u16, depth: usize) bool {
            if (id == none or depth > 16) return false;
            const n = context.node(id);
            switch (n.kind) {
                .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal, .param => return true,
                // A column of an enclosing query is fixed while a correlated
                // subquery runs (PERF-02: the inner side's index serves it).
                .column => return n.level != 0,
                .cast, .unary => return indexBound(context, n.a, depth + 1),
                .binary => return switch (n.op) {
                    .add, .sub, .mul, .div, .mod, .concat => indexBound(context, n.a, depth + 1) and indexBound(context, n.b, depth + 1),
                    else => false,
                },
                .function => {
                    if (!ast.immutableBuiltin(n.func)) return false;
                    var item = n.b;
                    var items: usize = 0;
                    while (item != none) : (item = context.node(item).next) {
                        items += 1;
                        if (items > 8 or !indexBound(context, item, depth + 1)) return false;
                    }
                    return true;
                },
                else => return false,
            }
        }

        /// One key element of an ordered index: a plain column, or an
        /// expression element bound in the statement's pool (`expr`, B11
        /// wave 6) whose values the index's key program orders.
        const KeyElement = struct { column: u16, expr: u16 = none };

        fn plainElement(column: u16) KeyElement {
            return .{ .column = column };
        }

        /// Whether `id` is the element's column or expression, through
        /// value-preserving casts.
        fn elementSide(context: *const Context, id: u16, element: KeyElement) bool {
            if (element.expr == none) return (indexedColumn(context, id) orelse return false) == element.column;
            var n = context.node(id);
            var at = id;
            var depth: usize = 0;
            while (n.kind == .cast and !sameIndexExpr(context, at, element.expr, 0)) : (depth += 1) {
                if (depth == 4) return false;
                const inner = context.node(n.a);
                if (!keepingCast(inner.ty, n.ty, n.typmod)) return false;
                at = n.a;
                n = inner;
            }
            return sameIndexExpr(context, at, element.expr, 0);
        }

        fn boundFor(context: *const Context, entry: *const S.Table, element: KeyElement, id: u16) bool {
            if (!indexBound(context, id, 0)) return false;
            if (element.expr == none) return storedTag(entry, element.column, context.node(id).ty);
            return V.cellTag(types.dataTypeOf(context.node(element.expr).ty)) == V.cellTag(types.dataTypeOf(context.node(id).ty));
        }

        /// `element = bound` (either side): the bound.
        fn equalityBound(context: *const Context, entry: *const S.Table, term: u16, element: KeyElement) ?u16 {
            const n = context.node(term);
            if (n.kind != .binary or n.op != .eq) return null;
            for ([2][2]u16{ .{ n.a, n.b }, .{ n.b, n.a } }) |pair| {
                if (elementSide(context, pair[0], element) and boundFor(context, entry, element, pair[1])) return pair[1];
            }
            return null;
        }

        const RangeBound = struct { bound: u16, low: bool, inclusive: bool };

        /// `element < bound` and the like (either side), as a value bound.
        fn rangeBound(context: *const Context, entry: *const S.Table, term: u16, element: KeyElement) ?RangeBound {
            const n = context.node(term);
            if (n.kind != .binary) return null;
            switch (n.op) {
                .lt, .le, .gt, .ge => {},
                else => return null,
            }
            for ([2][2]u16{ .{ n.a, n.b }, .{ n.b, n.a } }, 0..) |pair, flipped| {
                if (!elementSide(context, pair[0], element) or !boundFor(context, entry, element, pair[1])) continue;
                const less = (n.op == .lt or n.op == .le) == (flipped == 0);
                return .{ .bound = pair[1], .low = !less, .inclusive = n.op == .le or n.op == .ge };
            }
            return null;
        }

        fn nullTest(context: *const Context, term: u16, element: KeyElement, kind: ast.Test) bool {
            const n = context.node(term);
            if (n.kind != .test_op or n.test_kind != kind) return false;
            return elementSide(context, n.a, element);
        }

        fn listBound(context: *const Context, entry: *const S.Table, term: u16, element: KeyElement) bool {
            const n = context.node(term);
            if (n.kind != .in_list or n.negated) return false;
            if (!elementSide(context, n.a, element)) return false;
            var item = n.b;
            var count: usize = 0;
            while (item != none) : (item = context.node(item).next) {
                count += 1;
                // Lists longer than index_list_capacity walk their values
                // in list order (LIM-29); a list path is never ordered.
                if (!boundFor(context, entry, element, item)) return false;
            }
            return count != 0;
        }

        /// The key elements of ordered index `index`: expression elements
        /// are bound from their stored text when the index orders them (a
        /// compiled key program); else they stay unusable (`expr` none,
        /// column expression_key).
        fn keyElements(context: *const Context, table: usize, index: *const S.Index, out: *[config.columns]KeyElement) void {
            for (index.keyColumns(), 0..) |column, i| out[i] = plainElement(column);
            if (!index.ordersExpressions()) return;
            var parts = std_split(index.expressions.slice());
            for (index.keyColumns(), 0..) |column, i| {
                if (column != S.expression_key) continue;
                const part = parts.next() orelse return;
                out[i].expr = bindIndexText(context, part, table, false) catch return;
            }
        }

        fn usableElement(element: KeyElement) bool {
            return element.column != S.expression_key or element.expr != none;
        }

        /// An integer literal (through casts and unary minus).
        fn literalInteger(context: *const Context, id: u16) ?i64 {
            const n = context.node(id);
            return switch (n.kind) {
                .int_literal => n.integer,
                .cast => if (integralWidth(n.ty) != 0) literalInteger(context, n.a) else null,
                .unary => if (n.op == .neg) blk: {
                    const literal = literalInteger(context, n.a) orelse break :blk null;
                    if (literal == -0x8000000000000000) break :blk null;
                    break :blk -literal;
                } else null,
                else => null,
            };
        }

        fn sameIndexExpr(context: *const Context, a: u16, b: u16, depth: usize) bool {
            if (a == none or b == none) return a == b;
            if (depth > 32) return false;
            const x = context.node(a);
            const y = context.node(b);
            if (x.kind != y.kind or x.op != y.op or x.ty != y.ty or x.negated != y.negated) return false;
            // An explicit or derived collation is part of the expression
            // (wave 6 planner): an index element bound without one never
            // stands for a COLLATE-qualified expression (collations lane:
            // collation-aware index order hooks in here).
            if (x.collation != y.collation or x.collate_clause != y.collate_clause) return false;
            switch (x.kind) {
                .column => return x.column == y.column and x.relation == y.relation and x.level == y.level,
                .null_literal => return true,
                .int_literal => return x.integer == y.integer,
                .bool_literal => return x.boolean == y.boolean,
                .test_op => return x.test_kind == y.test_kind and sameIndexExpr(context, x.a, y.a, depth + 1),
                .cast => return x.typmod == y.typmod and sameIndexExpr(context, x.a, y.a, depth + 1),
                .unary, .not_op => return sameIndexExpr(context, x.a, y.a, depth + 1),
                .binary, .and_op, .or_op => return sameIndexExpr(context, x.a, y.a, depth + 1) and sameIndexExpr(context, x.b, y.b, depth + 1),
                // Calls and COALESCE (B11 wave 6: expression index elements).
                .function, .coalesce => {
                    if (x.func != y.func or x.integer != y.integer or x.typmod != y.typmod or x.planned_null != y.planned_null) return false;
                    if (x.kind == .function and !ast.immutableBuiltin(x.func)) return false;
                    if (!sameIndexExpr(context, x.a, y.a, depth + 1) or !sameIndexExpr(context, x.c, y.c, depth + 1)) return false;
                    var i = x.b;
                    var j = y.b;
                    while (i != none and j != none) : ({
                        i = context.node(i).next;
                        j = context.node(j).next;
                    }) if (!sameIndexExpr(context, i, j, depth + 1)) return false;
                    return i == none and j == none;
                },
                .in_list => {
                    if (!sameIndexExpr(context, x.a, y.a, depth + 1)) return false;
                    var i = x.b;
                    var j = y.b;
                    while (i != none and j != none) : ({
                        i = context.node(i).next;
                        j = context.node(j).next;
                    }) if (!sameIndexExpr(context, i, j, depth + 1)) return false;
                    return i == none and j == none;
                },
                else => return false,
            }
        }

        /// A comparison of a column with an integer literal, column first.
        const IntegerTerm = struct { column: u16, op: ast.Op, value: i64 };

        fn integerTerm(context: *const Context, id: u16) ?IntegerTerm {
            const n = context.node(id);
            if (n.kind != .binary) return null;
            switch (n.op) {
                .eq, .lt, .le, .gt, .ge => {},
                else => return null,
            }
            if (indexedColumn(context, n.a)) |column| {
                const literal = literalInteger(context, n.b) orelse return null;
                return .{ .column = column, .op = n.op, .value = literal };
            }
            const column = indexedColumn(context, n.b) orelse return null;
            const literal = literalInteger(context, n.a) orelse return null;
            const op: ast.Op = switch (n.op) {
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
                else => n.op,
            };
            return .{ .column = column, .op = op, .value = literal };
        }

        /// Whether WHERE conjunct `term` implies partial-index predicate
        /// conjunct `part` (PostgreSQL predicate_implied_by, a subset):
        /// equal expressions, `col IS NOT NULL` by any strict comparison
        /// of col, and integer comparisons a narrower one implies.
        fn impliesTerm(context: *const Context, term: u16, part: u16) bool {
            if (sameIndexExpr(context, term, part, 0)) return true;
            const p = context.node(part);
            if (p.kind == .test_op and p.test_kind == .is_not_null) {
                const column = indexedColumn(context, p.a) orelse return false;
                const t = context.node(term);
                if (t.kind == .test_op and t.test_kind == .is_not_null) return (indexedColumn(context, t.a) orelse return false) == column;
                if ((t.kind == .in_list or t.kind == .between) and !t.negated) return (indexedColumn(context, t.a) orelse return false) == column;
                if (t.kind == .binary) switch (t.op) {
                    .eq, .lt, .le, .gt, .ge => for ([_]u16{ t.a, t.b }) |side| {
                        if ((indexedColumn(context, side) orelse continue) == column) return true;
                    },
                    else => {},
                };
                return false;
            }
            const want = integerTerm(context, part) orelse return false;
            const have = integerTerm(context, term) orelse return false;
            if (want.column != have.column) return false;
            const k = want.value;
            const v = have.value;
            return switch (want.op) {
                .eq => have.op == .eq and v == k,
                .gt => switch (have.op) {
                    .gt => v >= k,
                    .ge, .eq => v > k,
                    else => false,
                },
                .ge => switch (have.op) {
                    .gt, .ge, .eq => v >= k,
                    else => false,
                },
                .lt => switch (have.op) {
                    .lt => v <= k,
                    .le, .eq => v < k,
                    else => false,
                },
                .le => switch (have.op) {
                    .lt, .le, .eq => v <= k,
                    else => false,
                },
                else => false,
            };
        }

        /// A partial index is usable when the WHERE conjuncts imply every
        /// conjunct of its predicate (its entries cover every row anyway).
        fn predicateImplied(context: *const Context, table: usize, index: *const S.Index, terms: []const u16) bool {
            const text = index.predicate.slice();
            if (text.len == 0) return true;
            const root = bindIndexText(context, text, table, true) catch return false;
            var parts: [index_conjuncts]u16 = undefined;
            const count = collectConjuncts(context, root, &parts);
            if (count == 0 or count == parts.len) return false;
            for (parts[0..count]) |part| {
                var implied = false;
                for (terms) |term| {
                    if (impliesTerm(context, term, part)) {
                        implied = true;
                        break;
                    }
                }
                if (!implied) return false;
            }
            return true;
        }

        /// Whether every column under `id` is one of `columns` (bit set).
        fn columnsWithin(context: *const Context, id: u16, columns: u64, depth: usize) bool {
            if (id == none) return true;
            if (depth > config.expr_depth + 8) return false;
            const n = context.node(id);
            switch (n.kind) {
                .column => return n.level != 0 or (n.column < 64 and columns & (@as(u64, 1) << @intCast(n.column)) != 0),
                .catalog_tableoid, .scalar_subquery, .exists_subquery, .in_subquery, .aggregate => return false,
                else => {},
            }
            if (!columnsWithin(context, n.a, columns, depth + 1) or !columnsWithin(context, n.c, columns, depth + 1)) return false;
            if (!listOwner(n.kind)) return columnsWithin(context, n.b, columns, depth + 1);
            var item = n.b;
            while (item != none) : (item = context.node(item).next) if (!columnsWithin(context, item, columns, depth + 1)) return false;
            return true;
        }

        /// Whether walking `index` in order yields ORDER BY's order, ties
        /// included: the keys (after elements fixed by equality) must be
        /// every remaining key element, all forward or all reversed. Null
        /// when it does not; else whether the walk runs backward.
        fn orderWalk(context: *const Context, index: *const S.Index, elements: *const [config.columns]KeyElement, path: *const IndexPath, out: *const Select) ?bool {
            if (out.order_count == 0 or path.list != none) return null;
            var element: usize = path.eq_count;
            var backward: ?bool = null;
            for (out.order[0..out.order_count]) |*key| {
                // A column key, or an expression element's expression.
                var fixed = false;
                for (elements[0..path.eq_count]) |fixed_element| fixed = fixed or (usableElement(fixed_element) and orderSide(context, key.expr, fixed_element));
                if (fixed) continue;
                if (element >= index.key_count or !usableElement(elements[element]) or !orderSide(context, key.expr, elements[element])) return null;
                const option = index.options[element];
                const nulls_first = key.nulls_first orelse (config.nulls_first_ascending != key.descending);
                const same_order = key.descending == (option & 1 != 0);
                const same_nulls = nulls_first == (option & 2 != 0);
                if (same_order != same_nulls) return null;
                if (backward) |direction| if (direction == same_order) return null;
                backward = !same_order;
                element += 1;
            }
            if (element != index.key_count) return null;
            return backward orelse false;
        }

        /// An ORDER BY key that is exactly key element `element` (a plain
        /// column, no cast: the sort compares the column's own values).
        fn orderSide(context: *const Context, id: u16, element: KeyElement) bool {
            if (element.expr != none) return sameIndexExpr(context, id, element.expr, 0);
            const n = context.node(id);
            return n.kind == .column and n.level == 0 and n.relation == 0 and n.column == element.column;
        }

        /// The index path of ordered index `which` for these WHERE
        /// conjuncts, or null when it narrows nothing.
        fn indexPathFor(context: *const Context, table: usize, which: usize, terms: []const u16, select: ?*const Select) ?IndexPath {
            const entry = &context.tables[table];
            const index = &entry.indexes[which];
            var path: IndexPath = .{ .which = @intCast(which) };
            var elements: [config.columns]KeyElement = undefined;
            keyElements(context, table, index, &elements);
            for (elements[0..index.key_count]) |element| {
                if (!usableElement(element)) break;
                var found = false;
                for (terms) |term| {
                    if (equalityBound(context, entry, term, element)) |bound| {
                        path.eq[path.eq_count] = bound;
                        found = true;
                        break;
                    }
                    if (nullTest(context, term, element, .is_null)) {
                        path.eq[path.eq_count] = none;
                        found = true;
                        break;
                    }
                }
                if (!found) break;
                path.eq_count += 1;
            }
            if (path.eq_count < index.key_count and usableElement(elements[path.eq_count])) {
                const column = elements[path.eq_count];
                for (terms) |term| if (listBound(context, entry, term, column)) {
                    path.list = term;
                    break;
                };
                if (path.list == none) for (terms) |term| {
                    const n = context.node(term);
                    if (n.kind == .between and !n.negated and !n.symmetric and elementSide(context, n.a, column) and
                        boundFor(context, entry, column, n.b) and boundFor(context, entry, column, n.c))
                    {
                        path.ranged = true;
                        if (path.low == none) {
                            path.low = n.b;
                            path.low_inclusive = true;
                        }
                        if (path.high == none) {
                            path.high = n.c;
                            path.high_inclusive = true;
                        }
                        continue;
                    }
                    if (rangeBound(context, entry, term, column)) |range| {
                        path.ranged = true;
                        if (range.low and path.low == none) {
                            path.low = range.bound;
                            path.low_inclusive = range.inclusive;
                        } else if (!range.low and path.high == none) {
                            path.high = range.bound;
                            path.high_inclusive = range.inclusive;
                        }
                    } else if (nullTest(context, term, column, .is_not_null)) path.ranged = true;
                };
            }
            const narrows = path.eq_count != 0 or path.list != none or path.ranged;
            path.unique_lookup = index.unique and path.eq_count == index.key_count;
            // A query plan's FROM item: only the narrowing walk.
            const out = select orelse return if (narrows) path else null;
            if (orderWalk(context, index, &elements, &path, out)) |backward| {
                path.ordered = true;
                path.backward = backward;
            }
            // An ORDER BY alone uses the index for a LIMIT (top-N).
            if (!narrows and !(path.ordered and out.limit != 0xffffffffffffffff)) return null;
            var columns: u64 = 0;
            for (index.keyColumns()) |column| if (column < 64) {
                columns |= @as(u64, 1) << @intCast(column);
            };
            for (index.includes[0..index.include_count]) |column| if (column < 64) {
                columns |= @as(u64, 1) << @intCast(column);
            };
            var covering = columnsWithin(context, out.where, columns, 0);
            for (out.targets[0..out.count]) |target| covering = covering and columnsWithin(context, target, columns, 0);
            for (out.order[0..out.order_count]) |*key| covering = covering and columnsWithin(context, key.expr, columns, 0);
            path.covering = covering;
            return path;
        }

        /// A hash index serves one `column = bound` (PostgreSQL hash
        /// indexes return no tuples in order and no index-only data).
        fn hashPathFor(context: *const Context, table: usize, which: usize, terms: []const u16) ?IndexPath {
            const entry = &context.tables[table];
            const column = entry.indexes[which].keys[0];
            if (column == S.expression_key) return null;
            for (terms) |term| {
                const bound = equalityBound(context, entry, term, plainElement(column)) orelse continue;
                var path: IndexPath = .{ .which = @intCast(which), .eq_count = 1, .hash = true };
                path.eq[0] = bound;
                return path;
            }
            return null;
        }

        /// The index walk of a query plan's only FROM item (B11 wave 5):
        /// the item's rows come from the walk in heap order and the plan
        /// filters them with its WHERE as it filters a scan.
        fn planIndex(context: *const Context, table: usize, where: u16) IndexPath {
            const entry = &context.tables[table];
            if (where == none) return .{};
            var terms: [index_conjuncts]u16 = undefined;
            const count = collectConjuncts(context, where, &terms);
            if (entry.index_count == 0) return primaryListPath(context, table, terms[0..count]);
            var best: IndexPath = .{};
            var best_score: usize = 0;
            for (entry.indexes[0..entry.index_count], 0..) |*index, which| {
                if (!S.hasIndexHash(entry, which)) continue;
                const path = (if (index.hash) hashPathFor(context, table, which, terms[0..count]) else indexPathFor(context, table, which, terms[0..count], null)) orelse continue;
                if (!predicateImplied(context, table, index, terms[0..count])) continue;
                const score = pathScore(&path);
                if (score > best_score) {
                    best = path;
                    best_score = score;
                }
            }
            if (best.eq_count == 0) {
                const primary = primaryListPath(context, table, terms[0..count]);
                if (primary.primary_list != none) return primary;
            }
            return best;
        }

        /// `primary key IN (bounds)` among the conjuncts: one primary-key
        /// lookup per value (the IN list itself stays in WHERE).
        fn primaryListPath(context: *const Context, table: usize, terms: []const u16) IndexPath {
            const entry = &context.tables[table];
            const primary = entry.primary_column orelse return .{};
            for (terms) |term| {
                if (listBound(context, entry, term, plainElement(@intCast(primary)))) return .{ .primary_list = term };
            }
            return .{};
        }

        fn pathScore(path: *const IndexPath) usize {
            return @as(usize, path.eq_count) * 8 + @as(usize, @intFromBool(path.list != none or path.ranged)) * 4 +
                @as(usize, @intFromBool(path.ordered)) * 2 + @intFromBool(path.covering);
        }

        /// The best ordered index path of a single-table SELECT: the most
        /// leading equalities, then a range or IN list, then an ORDER BY it
        /// serves, then covering; the first such index on a tie. A primary
        /// key equality keeps its own lookup.
        fn chooseIndex(context: *const Context, table: usize, out: *const Select) IndexPath {
            const entry = &context.tables[table];
            if (out.key != none) return .{};
            var terms: [index_conjuncts]u16 = undefined;
            const count = collectConjuncts(context, out.where, &terms);
            if (entry.index_count == 0) return primaryListPath(context, table, terms[0..count]);
            var best: IndexPath = .{};
            var best_score: usize = 0;
            for (entry.indexes[0..entry.index_count], 0..) |*index, which| {
                if (!S.hasIndexHash(entry, which)) continue;
                const path = (if (index.hash) hashPathFor(context, table, which, terms[0..count]) else indexPathFor(context, table, which, terms[0..count], out)) orelse continue;
                if (!predicateImplied(context, table, index, terms[0..count])) continue;
                const score = pathScore(&path);
                if (score > best_score) {
                    best = path;
                    best_score = score;
                }
            }
            return best;
        }

        /// Whether a probe value of type `ty` has the key column's cell tag.
        fn storedTag(entry: *const S.Table, column: usize, ty: ast.Type) bool {
            return V.cellTag(entry.columns[column].data_type) == V.cellTag(types.dataTypeOf(ty));
        }

        /// Assignment (INSERT values, UPDATE SET) typing: PostgreSQL
        /// assignment casts, plus integer 0/1 into boolean for MySQL/TDS.
        /// Returns the (possibly cast-wrapped) expression id.
        fn assignment(context: *const Context, id: u16, column: *const V.Column) Error!u16 {
            const target = types.typeOfData(column.data_type);
            // A composite column (composite lane): its typmod is the type;
            // so is an enum column's (domains lane).
            if (target == .record) return convert(context, id, .record, column.typmod, .assignment);
            // An array of composite values (records lane): its typmod too.
            if (types.recordArray(target)) return convert(context, id, target, column.typmod, .assignment);
            if (types.enumType(target)) return convert(context, id, target, column.typmod, .assignment);
            const ty = context.node(id).ty;
            if (ty == .unknown) {
                intervalLiteralTypmod(context.node(id), target, column.typmod);
                try coerce(context, id, target);
                return id;
            }
            if (target == .boolean and value.integral(ty) and context.booleanIntegers()) return id;
            if (value.integral(target) and value.integral(ty)) return id;
            if (ty == target) return id;
            return convert(context, id, target, -1, .assignment);
        }

        const Strength = struct { name: []const u8, strength: u8 };

        fn figure(context: *const Context, id: u16, buffer: *V.Name) Strength {
            const n = context.node(id);
            return switch (n.kind) {
                .column, .catalog_tableoid => blk: {
                    buffer.* = toName(context, n.name);
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                },
                .function => blk: {
                    switch (n.func) {
                        // Converted casts: `x::regclass::text` is named like a cast.
                        .regclass_out, .regtype_out, .regnamespace_out, .regprocedure_out => {
                            const inner = figure(context, n.b, buffer);
                            if (inner.strength > 1) break :blk inner;
                            break :blk .{ .name = "text", .strength = 1 };
                        },
                        .regclass_in, .regtype_in, .regnamespace_in, .regprocedure_in => {
                            const inner = figure(context, n.b, buffer);
                            if (inner.strength > 1) break :blk inner;
                            const label = switch (n.func) { .regclass_in => "regclass", .regtype_in => "regtype", .regnamespace_in => "regnamespace", .regprocedure_in => "regprocedure", else => unreachable };
                            break :blk .{ .name = label, .strength = 1 };
                        },
                        // TRIM(...) calls btrim/ltrim/rtrim, named after them.
                        // IS [form] NORMALIZED calls is_normalized.
                        .btrim, .ltrim, .rtrim, .is_normalized, .pg_collation_for => break :blk .{ .name = @tagName(n.func), .strength = 2 },
                        // ARRAY[...]; a subscripted value keeps its base's name.
                        .array_constructor => break :blk .{ .name = "array", .strength = 2 },
                        .array_subscript => break :blk figure(context, n.b, buffer),
                        .array_any => break :blk .{ .name = "?column?", .strength = 0 },
                        .jsonb_minus_op, .jsonb_delete_path_op, .jsonb_exists_any_op, .jsonb_exists_all_op, .jsonb_path_exists_op, .jsonb_path_match_op, .is_json => break :blk .{ .name = "?column?", .strength = 0 },
                        .ext_op => break :blk .{ .name = "?column?", .strength = 0 },
                        .xmlelement, .xmlforest, .xmlpi, .xmlroot => break :blk .{ .name = @tagName(n.func), .strength = 2 },
                        .xml_call => if (n.name.len == 0) break :blk .{ .name = "?column?", .strength = 0 },
                        .inet_abbrev => break :blk .{ .name = "abbrev", .strength = 2 },
                        .to_macaddr8 => break :blk .{ .name = "macaddr8", .strength = 2 },
                        .to_macaddr => break :blk .{ .name = "macaddr", .strength = 2 },
                        .mac_trunc => break :blk .{ .name = "trunc", .strength = 2 },
                        .json_constructor => {
                            buffer.* = toName(context, n.name);
                            break :blk .{ .name = buffer.slice(), .strength = 2 };
                        },
                        // A user cast's function call (no name) is named
                        // like its argument (composite lane).
                        .routine => if (n.name.len == 0) break :blk figure(context, n.b, buffer),
                        else => {},
                    }
                    buffer.* = toName(context, n.name);
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                },
                // A merged FULL JOIN USING column keeps its column name.
                .coalesce => if (n.name.len != 0) blk: {
                    buffer.* = toName(context, n.name);
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                } else .{ .name = "coalesce", .strength = 2 },
                .aggregate => blk: {
                    buffer.* = toName(context, n.name);
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                },
                // PostgreSQL names a scalar subquery after its only column.
                .scalar_subquery => blk: {
                    if (n.func == .array_subquery) break :blk .{ .name = "array", .strength = 2 };
                    buffer.* = context.plans.?.items[@intCast(n.integer)].names[0];
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                },
                .exists_subquery => .{ .name = "exists", .strength = 2 },
                .nullif => .{ .name = "nullif", .strength = 2 },
                .at_zone => .{ .name = "timezone", .strength = 2 },
                // FigureColnameInternal: a named ELSE result names the CASE.
                .case_expr => blk: {
                    if (n.c != none) {
                        const inner = figure(context, n.c, buffer);
                        if (inner.strength > 1) break :blk inner;
                    }
                    break :blk .{ .name = "case", .strength = 1 };
                },
                // A row constructor is `row`; a field selection its field.
                // A whole-row reference keeps the name it was written as.
                .row_constructor => if (n.star and n.name.len != 0) blk: {
                    buffer.* = toName(context, n.name);
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                } else .{ .name = "row", .strength = 2 },
                .field_select => blk: {
                    if (n.name.len == 0) break :blk .{ .name = "?column?", .strength = 0 };
                    buffer.* = toName(context, n.name);
                    break :blk .{ .name = buffer.slice(), .strength = 2 };
                },
                .cast => blk: {
                    if (n.flat_record_cast and context.node(n.a).kind == .row_constructor)
                        break :blk .{ .name = "row", .strength = 2 };
                    const inner = figure(context, n.a, buffer);
                    if (inner.strength > 1) break :blk inner;
                    if (n.domain_cast or n.enum_cast or n.flat_record_cast or ((n.cast_type == .record or types.recordArray(n.cast_type)) and n.name.len != 0)) {
                        buffer.* = toName(context, n.name);
                        break :blk .{ .name = buffer.slice(), .strength = 1 };
                    }
                    const named_type = types.elementType(n.cast_type) orelse n.cast_type;
                    break :blk .{ .name = types.typeInfo(types.dataTypeOf(named_type)).name, .strength = 1 };
                },
                else => .{ .name = "?column?", .strength = 0 },
            };
        }

        fn targetName(context: *const Context, id: u16) V.Name {
            var buffer: V.Name = .{};
            const n = context.node(id);
            if (context.dialect == .tds and (n.kind == .cast or (n.kind == .function and
                (n.func == .tds_isnull or n.func == .tds_dateadd)))) return .{};
            if (context.dialect == .mysql and n.text.len != 0 and
                (n.kind == .aggregate or (n.kind == .cast and n.typmod == ast.mysql_integer_cast_typmod)))
                return literalName(context.source[n.text.start..n.text.end]);
            if (n.func == .mysql_ifnull or n.func == .mysql_date_add or n.func == .mysql_last_insert_id)
                return literalName(context.source[n.text.start..n.text.end]);
            const result = figure(context, id, &buffer);
            return literalName(result.name);
        }

        /// The system view a FROM name denotes (pg_catalog first, as
        /// PostgreSQL's implicit search_path), if any.
        fn viewOf(context: *const Context, schema: ?ast.Ident, name: ast.Ident) ?catalog.View {
            const wanted = toName(context, name);
            if (schema) |qualifier| {
                const schema_name = toName(context, qualifier);
                return context.catalog.findSystemView(schema_name.slice(), wanted.slice());
            }
            return context.catalog.findSystemView(null, wanted.slice());
        }

        /// The OID of a schema name: pg_catalog, public, information_schema
        /// or a user schema visible to the statement (3F000 otherwise).
        fn namespaceOf(context: *const Context, name: []const u8) Error!u32 {
            for (catalog.namespaces) |namespace| if (types.same(namespace.name, name)) return namespace.oid;
            if (context.temp_schema) |temp| if (try temp.resolve(temp.ptr, name)) |oid| return oid;
            const found = context.catalog.findSchema(name, context.snapshot) orelse return error.UndefinedSchema;
            return found.oid;
        }

        fn specifiedNamespace(context: *const Context, schema: ?ast.Ident) Error!u32 {
            const qualifier = schema orelse {
                // pg_temp leading search_path: the temporary schema (F531).
                if (context.temp_creation and context.temp_namespace != 0) return context.temp_namespace;
                // An unqualified CREATE: the search path's first existing
                // schema (ddl-dml, wave 4; 3F000 with none).
                if (context.routine_path_known) return if (context.routine_path.len != 0) context.routine_path[0] else error.UndefinedSchema;
                return if (context.session.public_schema_on_path) catalog.public_namespace else error.UndefinedSchema;
            };
            return namespaceOf(context, toName(context, qualifier).slice());
        }

        /// The schema an unqualified name of an existing relation resolves
        /// to: the search path's first schema holding it (ddl-dml, wave 4);
        /// names in stored view texts keep public. With no holder, the
        /// creation schema (so the caller's lookup reports it missing).
        fn relationPathNamespace(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error!u32 {
            if (schema != null or !context.routine_path_known or
                (context.stored_source_start != 0 and name.span.start >= context.stored_source_start)) return qualifierNamespace(context, schema);
            const wanted = toName(context, name);
            for (context.relation_path orelse context.routine_path) |namespace| {
                if (context.catalog.findIn(namespace, wanted.slice(), context.snapshot) == null) continue;
                if (context.namespace_usage) |usage| usage.check(usage.ptr, context.session.role, namespace, context.snapshot) catch |err| {
                    if (err == error.InsufficientPrivilege) continue;
                    return err;
                };
                return namespace;
            }
            return if (context.routine_path.len != 0) context.routine_path[0] else error.TableNotFound;
        }

        fn qualifierNamespace(context: *const Context, schema: ?ast.Ident) Error!u32 {
            const namespace = try specifiedNamespace(context, schema);
            const qualifier = schema orelse return namespace;
            const direct = context.stored_source_start == 0 or qualifier.span.start < context.stored_source_start;
            if (direct) if (context.namespace_usage) |usage| {
                usage.check(usage.ptr, context.session.role, namespace, context.snapshot) catch |err| return amendAt(context, err, identStart(qualifier));
            };
            return namespace;
        }

        /// DROP INDEX name: the search path's first schema with an index of
        /// that name (ddl-dml, wave 4).
        fn indexPathNamespace(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error!u32 {
            if (schema != null or !context.routine_path_known) return qualifierNamespace(context, schema);
            const wanted = toName(context, name);
            for (context.relation_path orelse context.routine_path) |namespace| if (indexNameTaken(context, namespace, wanted.slice())) return namespace;
            return if (context.routine_path.len != 0) context.routine_path[0] else error.UndefinedSchema;
        }

        fn publicLookup(context: *const Context, ident: ast.Ident) bool {
            return context.session.public_schema_on_path or
                (context.stored_source_start != 0 and ident.span.start >= context.stored_source_start);
        }

        fn resolveRelation(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error!K.Found {
            return lookupRelation(context, schema, name) catch |err| {
                if (err == error.TableNotFound) return relationMissing(context, schema, name);
                return err;
            };
        }

        fn lookupRelation(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error!K.Found {
            // PostgreSQL reports a relation in a missing schema as 42P01.
            const namespace = if (schema != null) qualifierNamespace(context, schema) catch |err| {
                return if (err == error.UndefinedSchema) error.TableNotFound else err;
            } else if (context.stored_source_start != 0 and name.span.start >= context.stored_source_start)
                storedNamespace(context, name)
            else if (context.routine_path_known)
                try relationPathNamespace(context, null, name)
            else if (publicLookup(context, name)) catalog.public_namespace else return error.TableNotFound;
            const wanted = toName(context, name);
            return context.catalog.findIn(namespace, wanted.slice(), context.snapshot) orelse return error.TableNotFound;
        }

        /// An unqualified relation name in a stored view text: public,
        /// except in a temporary view's text, where the session's
        /// temporary schema comes first (F531, B11 wave 5).
        fn storedNamespace(context: *const Context, name: ast.Ident) u32 {
            if (context.temp_namespace == 0) return catalog.public_namespace;
            for (context.temp_view_text) |range| {
                if (name.span.start < range[0] or name.span.start >= range[1]) continue;
                const wanted = toName(context, name);
                if (context.catalog.findIn(context.temp_namespace, wanted.slice(), context.snapshot) != null) return context.temp_namespace;
                break;
            }
            return catalog.public_namespace;
        }

        /// The schema a CREATE names (F531): TEMP makes the session's
        /// temporary schema (42P16 with any other schema named); a
        /// pg_temp qualifier or pg_temp leading search_path does too.
        fn creationNamespace(context: *const Context, schema: ?ast.Ident, temporary: bool, qualified_check: bool) Error!u32 {
            // Another session's pg_temp_N: "cannot create relations in
            // temporary schemas of other sessions" (42P16).
            const namespace = (if (temporary or !qualified_check or schema == null) specifiedNamespace(context, schema) else qualifierNamespace(context, schema)) catch |err| {
                return if (err == error.UnsupportedStatement) error.InvalidTableDefinition else err;
            };
            if (!temporary) return namespace;
            if (context.temp_namespace == 0) return error.UnsupportedStatement;
            if (schema != null and namespace != context.temp_namespace) return error.InvalidTableDefinition;
            return context.temp_namespace;
        }

        /// A user table, optionally schema-qualified.
        pub fn resolveQualified(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error!usize {
            const found = try resolveRelation(context, schema, name);
            if (found.kind == 'S') return error.TableNotFound;
            return found.slot;
        }

        /// A FROM table: views, partitioned tables and inheritance parents
        /// were expanded before binding (Database.expandRelations).
        fn readableTable(context: *const Context, index: usize) Error!usize {
            try context.session.restricted_relation_kinds.check(context.tables[index].relkind);
            switch (context.tables[index].relkind) {
                // A partitioned table holds no rows of its own (FROM ONLY).
                'r', 'm', 'p' => {},
                else => return error.UnsupportedStatement,
            }
            if (context.require_populated and !context.tables[index].populated) return error.ObjectNotInPrerequisiteState;
            return index;
        }

        /// A DML target: a table (or a partitioned table for INSERT);
        /// materialized views are 42809, views 0A000.
        fn writableTable(context: *const Context, index: usize, routed: bool) Error!usize {
            switch (context.tables[index].relkind) {
                'r' => {},
                'p' => if (!routed) return error.UnsupportedStatement,
                'm' => return error.WrongObjectType,
                'v' => if (!context.view_target) return error.UnsupportedStatement,
                else => return error.UnsupportedStatement,
            }
            return index;
        }

        fn modifyingTable(context: *const Context, index: usize, routed: bool) Error!usize {
            try context.session.restricted_relation_kinds.check(context.tables[index].relkind);
            return writableTable(context, index, routed);
        }

        /// Visible table slots (every relation kind but sequences).
        fn visibleTables(context: *const Context, out: *[K.relation_rows]usize) usize {
            var relations: [K.relation_rows]K.Found = undefined;
            const count = context.catalog.visibleRelations(context.snapshot, &relations);
            var used: usize = 0;
            for (relations[0..count]) |found| {
                if (found.kind == 'S') continue;
                out[used] = found.slot;
                used += 1;
            }
            return used;
        }

        /// An index-like relation name in `namespace`: a table's primary key
        /// or UNIQUE constraint index, or a secondary index.
        fn indexNameTaken(context: *const Context, namespace: u32, name: []const u8) bool {
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const entry = &context.tables[slot];
                if (entry.namespace != namespace) continue;
                for (entry.indexes[0..entry.index_count]) |*index| if (types.same(index.name.slice(), name)) return true;
                for (entry.constraints[0..entry.constraint_count]) |*constraint| {
                    if ((constraint.kind == .unique or constraint.kind == .primary or constraint.kind == .exclusion) and types.same(constraint.name.slice(), name)) return true;
                }
                if (entry.primary_column != null and S.primaryConstraint(entry) == null) {
                    const pkey = objectName(entry.name.slice(), "", "pkey");
                    if (types.same(pkey.slice(), name)) return true;
                }
            }
            return false;
        }

        fn relationNameTaken(context: *const Context, namespace: u32, name: []const u8) bool {
            return context.catalog.findIn(namespace, name, context.snapshot) != null or indexNameTaken(context, namespace, name);
        }

        /// Binds a stored expression text (index element or predicate) over
        /// the table row: immutable (42P17), no subquery or aggregate.
        /// The bound expression elements of index `index` of table slot
        /// `table` (B11 wave 6: the engine compiles them into the index's
        /// key program): roots[e] bound from sources[e], in key order.
        /// Binding errors propagate (ALTER COLUMN TYPE re-binds them, as
        /// PostgreSQL re-parses the index definition: 42883 when an
        /// expression no longer resolves).
        pub fn bindKeyExpressions(context: *const Context, table: usize, index: *const S.Index, sources: *[config.columns][]const u8, roots: *[config.columns]u16) Error!usize {
            var parts = std_split(index.expressions.slice());
            var count: usize = 0;
            for (index.keyColumns()) |column| {
                if (column != S.expression_key) continue;
                const part = parts.next() orelse return error.InvalidObjectDefinition;
                sources[count] = part;
                roots[count] = try bindIndexText(context, part, table, false);
                count += 1;
            }
            return count;
        }

        /// PostgreSQL FigureIndexColname of an expression element's text: a
        /// call's function name, a cast's operand name, coalesce, nullif or
        /// case; otherwise `expr`.
        fn expressionColumnName(context: *const Context, text: []const u8) V.Name {
            var sub = context.*;
            sub.source = text;
            const id = P.parseExpression(text, context.pool) catch return literalName("expr");
            return figureColumnName(&sub, id, 0) orelse literalName("expr");
        }

        fn figureColumnName(context: *const Context, id: u16, depth: usize) ?V.Name {
            if (id == none or depth > 8) return null;
            const n = context.node(id);
            return switch (n.kind) {
                .column => if (n.name.len != 0) toName(context, n.name) else null,
                .function => if (n.name.len != 0) toName(context, n.name) else null,
                .cast => figureColumnName(context, n.a, depth + 1) orelse literalName(types.typeInfo(types.dataTypeOf(n.cast_type)).name),
                .coalesce => literalName("coalesce"),
                .nullif => literalName("nullif"),
                .case_expr => literalName("case"),
                else => null,
            };
        }

        /// The columns (of `columns`, by name) the expression elements of
        /// `index` reference; an element that does not parse references
        /// none (wave 6 planner: which definitions ALTER COLUMN TYPE
        /// re-binds).
        pub fn keyExpressionColumns(context: *const Context, index: *const S.Index, columns: []const V.Column) [config.columns]bool {
            var used: [config.columns]bool = @splat(false);
            var parts = std_split(index.expressions.slice());
            while (parts.next()) |part| {
                const seen = textColumns(context, part, columns) catch continue;
                for (&used, seen) |*flag, hit| flag.* = flag.* or hit;
            }
            return used;
        }

        fn bindIndexText(context: *const Context, text: []const u8, table: usize, predicate: bool) Error!u16 {
            var sub = context.*;
            sub.source = text;
            const id = try P.parseExpression(text, context.pool);
            try generatedSubqueries(&sub, id);
            const scope = tableScope(&sub, table);
            try typeExpr(&sub, &scope, id);
            if (predicate) try booleanArgument(&sub, id);
            if (!immutableExpression(&sub, id, false)) return error.InvalidObjectDefinition;
            return id;
        }

        /// PostgreSQL ChooseIndexName for an index that is not a constraint:
        /// table_col1_col2_idx, numbered until free. ChooseIndexColumnNames
        /// (wave 6 planner): an expression element takes FigureIndexColname
        /// of its text (`lower`, a cast's column, `coalesce`, else `expr`),
        /// and a name equal to an earlier one gets the first free number
        /// (lower, lower1).
        fn chooseIndexName(context: *const Context, table_name: []const u8, namespace: u32, table_columns: []const V.Column, columns: []const u8, expression_texts: []const u8, taken: []const S.Index) V.Name {
            var name2: [256]u8 = undefined;
            var length: usize = 0;
            var names: [config.columns]V.Name = undefined;
            var parts = std_split(expression_texts);
            for (columns, 0..) |column, position| {
                if (position != 0) {
                    name2[length] = '_';
                    length += 1;
                }
                const origin = if (column == S.expression_key) expressionColumnName(context, parts.next() orelse "") else table_columns[column].name;
                var current = origin;
                var suffix: usize = 1;
                while (true) : (suffix += 1) {
                    var clash = false;
                    for (names[0..position]) |*previous| clash = clash or types.same(previous.slice(), current.slice());
                    if (!clash) break;
                    var digits: [20]u8 = undefined;
                    const text = std.fmt.bufPrint(&digits, "{d}", .{suffix}) catch break;
                    current = origin;
                    const room = @min(text.len, current.bytes.len - current.len);
                    @memcpy(current.bytes[current.len..][0..room], text[0..room]);
                    current.len += room;
                }
                names[position] = current;
                const part = current.slice();
                const take = @min(part.len, name2.len - length);
                @memcpy(name2[length..][0..take], part[0..take]);
                length += take;
            }
            const label: []const u8 = "idx";
            var pass: usize = 0;
            while (true) : (pass += 1) {
                var buffer: [24]u8 = undefined;
                @memcpy(buffer[0..label.len], label);
                var size = label.len;
                if (pass != 0) {
                    var digits: [20]u8 = undefined;
                    var at: usize = digits.len;
                    var rest = pass;
                    while (true) {
                        at -= 1;
                        digits[at] = @intCast('0' + rest % 10);
                        rest /= 10;
                        if (rest == 0) break;
                    }
                    @memcpy(buffer[size..][0 .. digits.len - at], digits[at..]);
                    size += digits.len - at;
                }
                const candidate = objectName(table_name, name2[0..length], buffer[0..size]);
                var used = relationNameTaken(context, namespace, candidate.slice());
                for (taken) |*index| used = used or types.same(index.name.slice(), candidate.slice());
                if (!used) return candidate;
            }
        }

        /// The identity definition of table `index` as an ALTER TABLE.
        fn alterOf(context: *const Context, index: usize, tag: types.CommandTag) AlterTable {
            const entry = &context.tables[index];
            var out: AlterTable = .{ .table = index, .name = entry.name, .columns = entry.columns, .count = entry.column_count, .constraints = entry.constraints, .constraint_count = entry.constraint_count, .sources = undefined, .extras = S.extrasOf(entry), .command = tag };
            for (0..config.columns) |column| out.sources[column] = @intCast(column);
            return out;
        }

        fn bindCreateIndex(context: *const Context, create: *const Ast.CreateIndex) Error!Bound {
            const index = try resolveQualified(context, create.table.schema, create.table.name);
            const entry = &context.tables[index];
            switch (entry.relkind) {
                'r', 'm' => {},
                'p' => return error.UnsupportedStatement,
                else => return error.WrongObjectType,
            }
            var definition: S.Index = .{ .unique = create.unique, .nulls_not_distinct = create.nulls_not_distinct, .hash = create.hash };
            // PostgreSQL's hash access method (DefineIndex order): no
            // unique, INCLUDE or multicolumn indexes, no ordering options.
            if (create.hash) {
                if (create.unique or create.include_count != 0 or create.count != 1) return error.UnsupportedStatement;
                for (create.elements[0..create.count]) |*element| {
                    if (element.descending or element.nulls_first != null) return error.UnsupportedStatement;
                }
            }
            var expressions: V.Text = .{};
            for (create.elements[0..create.count]) |*element| {
                var column: u8 = S.expression_key;
                if (element.column) |ident| {
                    column = @intCast(try columnIndex(context, entry, ident));
                    if (entry.columns[column].data_type == .json) return error.UndefinedFunction;
                    // PostgreSQL 18: no index over a virtual generated column.
                    if (entry.columns[column].virtual) return error.UnsupportedStatement;
                } else {
                    const text = element.expression.slice(context.source);
                    if (expressions.len != 0) {
                        if (expressions.len == config.text_bytes) return error.TextCapacity;
                        expressions.bytes[expressions.len] = 0;
                        expressions.len += 1;
                    }
                    if (text.len > config.text_bytes - expressions.len) return error.TextCapacity;
                    @memcpy(expressions.bytes[expressions.len..][0..text.len], text);
                    expressions.len += text.len;
                    _ = try bindIndexText(context, text, index, false);
                }
                definition.keys[definition.key_count] = column;
                definition.options[definition.key_count] = @as(u8, @intFromBool(element.descending)) | (@as(u8, @intFromBool(element.nulls_first orelse element.descending)) << 1);
                definition.key_count += 1;
            }
            definition.expressions = expressions;
            for (create.includes[0..create.include_count]) |ident| {
                const column: u8 = @intCast(try columnIndex(context, entry, ident));
                for (definition.includes[0..definition.include_count]) |previous| if (previous == column) return error.DuplicateColumn;
                definition.includes[definition.include_count] = column;
                definition.include_count += 1;
            }
            if (create.predicate.len != 0) {
                const text = create.predicate.slice(context.source);
                if (text.len > config.text_bytes) return error.TextCapacity;
                _ = try bindIndexText(context, text, index, true);
                definition.predicate.len = text.len;
                @memcpy(definition.predicate.bytes[0..text.len], text);
            }
            // A unique index with a predicate needs per-row evaluation at
            // every write: outside the subset. One over expressions checks
            // their key-program values (wave 6; 0A000 by the engine when
            // they compile to none).
            if (create.unique and definition.predicate.len != 0) return error.UnsupportedStatement;
            if (create.name) |ident| {
                definition.name = toName(context, ident);
                if (relationNameTaken(context, entry.namespace, definition.name.slice())) {
                    const described = relationExists(context, definition.name.slice(), create.if_not_exists);
                    if (create.if_not_exists) return .{ .noop = .create_index };
                    return described;
                }
            } else definition.name = chooseIndexName(context, entry.name.slice(), entry.namespace, entry.columns[0..entry.column_count], definition.keyColumns(), definition.expressions.slice(), entry.indexes[0..entry.index_count]);
            if (entry.index_count == S.index_capacity or !S.index_storage) return error.IndexCapacity;
            var out = alterOf(context, index, .create_index);
            out.extras.indexes[out.extras.index_count] = definition;
            if (create.unique) out.check_index = out.extras.index_count;
            out.extras.index_count += 1;
            return .{ .alter_table = out };
        }

        fn bindDropIndex(context: *const Context, drop: *const Ast.Drop) Error!Bound {
            const namespace = indexPathNamespace(context, drop.schema, drop.name) catch |err| {
                if (err == error.UndefinedSchema) {
                    const described = relationAbsent(context, drop.schema, drop.name, "index", error.UndefinedObject, drop.if_exists);
                    if (drop.if_exists) return .{ .noop = .drop_index };
                    return described;
                }
                return err;
            };
            const wanted = toName(context, drop.name);
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const entry = &context.tables[slot];
                if (entry.namespace != namespace) continue;
                for (entry.indexes[0..entry.index_count], 0..) |*index, position| {
                    if (!types.same(index.name.slice(), wanted.slice())) continue;
                    var out = alterOf(context, slot, .drop_index);
                    var at = position;
                    while (at + 1 < out.extras.index_count) : (at += 1) out.extras.indexes[at] = out.extras.indexes[at + 1];
                    out.extras.index_count -= 1;
                    return .{ .alter_table = out };
                }
            }
            // A constraint's index is dropped with the constraint (2BP01).
            if (indexNameTaken(context, namespace, wanted.slice())) return error.DependentObjects;
            if (context.catalog.findIn(namespace, wanted.slice(), context.snapshot)) |found| return wrongRelationKind(context, drop.name, "an index", found.kind);
            const described = relationAbsent(context, drop.schema, drop.name, "index", error.UndefinedObject, drop.if_exists);
            if (drop.if_exists) return .{ .noop = .drop_index };
            return described;
        }

        fn scopeFor(context: *const Context, from: ?Ast.TableRef) Error!Scope {
            const reference = from orelse return .{};
            const index = try readableTable(context, try resolveQualified(context, reference.schema, reference.name));
            var out = tableScope(context, index);
            if (reference.alias) |alias| {
                out.rels[0].name = toName(context, alias);
                out.rels[0].aliased = true;
            }
            return out;
        }

        fn tableScope(context: *const Context, index: usize) Scope {
            var out: Scope = .{ .rel_count = 1 };
            out.rels[0] = .{ .table = index, .name = context.tables[index].name, .namespace = context.tables[index].namespace };
            return out;
        }

        fn singleTable(scope: *const Scope) ?usize {
            return if (scope.rel_count == 0) null else scope.rels[0].table;
        }

        fn outputTypmod(context: *const Context, id: u16) i32 {
            const n = context.node(id);
            // A record's typmod is its composite type OID (composite lane),
            // a record[]'s its element's (records lane); an enum's (or its
            // array's) is its enum type (domains lane).
            if (n.ty == .record or types.recordArray(n.ty) or types.enumType(n.ty)) return n.typmod;
            // regclass / regtype / regnamespace values keep their wire
            // identity and print as names (B11 wave 6, catalog lane).
            if (n.ty == .oid) switch (n.reg) {
                .regclass => return ast.regclass_typmod,
                .regtype => return ast.regtype_typmod,
                .regnamespace => return ast.regnamespace_typmod,
                .regprocedure => return ast.regprocedure_typmod,
                .none => {
                    if (n.kind == .scalar_subquery and ast.regKind(n.typmod) != .none) return n.typmod;
                    if (n.kind == .case_expr) {
                        // Every result of the CASE is the same reg type.
                        var common: i32 = 0;
                        var arm = n.b;
                        while (arm != none) : (arm = context.node(arm).next) {
                            const result = context.node(arm).b;
                            if (context.node(result).kind == .null_literal) continue;
                            const typmod = outputTypmod(context, result);
                            if (ast.regKind(typmod) == .none or (common != 0 and common != typmod)) return -1;
                            common = typmod;
                        }
                        if (n.c != none and context.node(n.c).kind != .null_literal) {
                            const typmod = outputTypmod(context, n.c);
                            if (ast.regKind(typmod) == .none or (common != 0 and common != typmod)) return -1;
                            common = typmod;
                        }
                        if (common != 0) return common;
                    }
                },
            };
            return switch (n.kind) {
                .column, .aggregate => n.typmod,
                .cast => if (n.typmod == ast.mysql_integer_cast_typmod) -1 else n.typmod,
                // A subscript keeps the array's typmod (reftypmod); a
                // routine's domain result reports the domain's typmod, as
                // getBaseTypeAndTypmod (B11 wave 6, domain-routines lane).
                .function => if (n.func == .array_subscript or n.func == .xmlserialize or n.func == .mysql_date_add or n.func == .json_query_function or
                    n.func == .current_timestamp or n.func == .current_time or n.func == .localtime or n.func == .localtimestamp or
                    (n.func == .routine and n.nominal != 0)) n.typmod else -1,
                else => -1,
            };
        }

        /// RETURNING over the target table's row (`*`, `t.*`, expressions);
        /// `alias` (INSERT ... AS alias) replaces the table name.
        fn bindReturning(context: *const Context, index: usize, list: *const Ast.Returning, table_alias: ?ast.Ident, mutation: types.CommandTag) Error!Returning {
            var out: Returning = .{ .output = list.output };
            if (list.count == 0) return out;
            var scope = tableScope(context, index);
            if (table_alias) |name| {
                scope.rels[0].name = toName(context, name);
                scope.rels[0].aliased = true;
            }
            const entry = &context.tables[index];
            if (list.output and (context.dialect != .tds or context.nested_dml or entry.relkind != 'r')) return error.UnsupportedStatement;
            for (list.targets[0..list.count]) |*target| {
                var deleted = false;
                if (list.output) {
                    // Direct pseudo-table columns only, including the
                    // qualified star. Unqualified columns can never select
                    // from either image by accident.
                    if (target.expr == none) return error.ColumnNotFound;
                    const node = context.node(target.expr);
                    if (node.kind != .column) return error.UnsupportedStatement;
                    const qualifier = toName(context, node.qualifier);
                    if (types.keyword(qualifier.slice(), "deleted")) {
                        if (mutation == .insert) return error.ColumnNotFound;
                        deleted = true;
                    } else if (!types.keyword(qualifier.slice(), "inserted") or mutation == .delete) {
                        return error.ColumnNotFound;
                    }
                    // Both images share the schema. Bind one relation at a
                    // time and keep the image selector with the result column.
                    scope.rels[0].name = qualifier;
                }
                if (target.star) {
                    if (target.expr != none) {
                        const qualifier = toName(context, context.node(target.expr).qualifier);
                        if (!types.same(qualifier.slice(), scope.rels[0].name.slice())) return error.TableNotFound;
                    }
                    if (context.column_reads) |reads| reads.noteAll(index, entry.column_count);
                    for (entry.columns[0..entry.column_count], 0..) |*column, position| {
                        if (out.count == config.columns) return error.ColumnCapacity;
                        out.targets[out.count] = try context.pool.add(.{ .kind = .column, .column = @intCast(position), .ty = types.typeOfData(column.data_type), .typmod = column.typmod });
                        out.names[out.count] = column.name;
                        out.types[out.count] = column.data_type;
                        out.typmods[out.count] = column.typmod;
                        if (deleted) out.deleted_columns.set(out.count);
                        if (list.output and fixedInt4(context, &.{.{ .table = index }}, out.targets[out.count]))
                            out.non_null_columns.set(out.count);
                        out.count += 1;
                    }
                    continue;
                }
                if (out.count == config.columns) return error.ColumnCapacity;
                try valueExpr(context, &scope, target.expr);
                out.targets[out.count] = target.expr;
                out.names[out.count] = if (target.alias) |alias| toName(context, alias) else targetName(context, target.expr);
                out.types[out.count] = types.dataTypeOf(context.node(target.expr).ty);
                out.typmods[out.count] = outputTypmod(context, target.expr);
                if (deleted) out.deleted_columns.set(out.count);
                if (list.output and fixedInt4(context, &.{.{ .table = index }}, target.expr))
                    out.non_null_columns.set(out.count);
                out.count += 1;
            }
            return out;
        }

        fn bindValues(context: *const Context, entry: *const S.Table, out: *Insert, overriding: ast.Overriding) Error!void {
            const empty: Scope = .{};
            var row = out.rows;
            while (row != none) : (row = context.node(row).next) {
                if (context.node(row).integer != out.count) return error.Syntax;
                var previous: u16 = none;
                var item = context.node(row).b;
                var position: usize = 0;
                while (item != none) : (position += 1) {
                    const next = context.node(item).next;
                    var converted = item;
                    if (context.node(item).kind != .default_value and !try explicitValue(&entry.columns[out.mapping[position]], overriding)) {
                        context.node(item).kind = .default_value;
                    }
                    if (context.node(item).kind != .default_value) {
                        try typeExpr(context, &empty, item);
                        converted = try assignment(context, item, &entry.columns[out.mapping[position]]);
                    }
                    if (converted != item) {
                        context.node(converted).next = next;
                        context.node(item).next = none;
                        if (previous == none) context.node(row).b = converted else context.node(previous).next = converted;
                    }
                    previous = converted;
                    item = next;
                }
            }
        }

        /// INSERT ... SELECT: untyped output literals take the target column
        /// type (PostgreSQL does not resolve unknowns in an INSERT's SELECT).
        fn bindInsertQuery(context: *const Context, entry: *const S.Table, query_index: u16, out: *Insert, overriding: ast.Overriding, explicit_columns: bool) Error!void {
            const plans = context.plans orelse return error.UnsupportedStatement;
            if (!context.nested_dml) plans.reset();
            const root = try bindPlan(context, query_index, null, null, true);
            const p = &plans.items[root];
            // Without a column list a narrower SELECT fills the first N
            // columns (the mapping is the identity); the rest take defaults.
            if (!explicit_columns and p.count >= 1 and p.count < out.count) out.count = p.count;
            if (p.count != out.count) return error.Syntax;
            for (0..p.count) |position| if (p.tys[position] == .unknown) {
                try castColumn(context, root, position, types.typeOfData(entry.columns[out.mapping[position]].data_type));
            };
            try resolveUnknown(context, root);
            for (0..p.count) |position| {
                const column = out.mapping[position];
                if (!try explicitValue(&entry.columns[column], overriding)) continue;
                const id = try context.pool.add(.{ .kind = .column, .relation = 1, .column = @intCast(position), .ty = p.tys[position], .typmod = p.typmods[position] });
                out.values[column] = try assignment(context, id, &entry.columns[column]);
            }
            out.plan = root;
        }

        // ---- composite values (B11 wave 5, composite lane) -----------------

        fn compositeCatalog(context: *const Context) ?*const catalog_objects.Objects(config) {
            return context.composite_types orelse context.user_type_catalog;
        }

        /// The fields of composite type `oid` (catalog_objects layout).
        fn compositeLayout(context: *const Context, oid: u32) ?[]const u8 {
            const user_types = compositeCatalog(context) orelse return null;
            const index = user_types.byOid(.composite_type, oid, context.snapshot) orelse return null;
            return user_types.items[index].compositeFields().bytes;
        }

        /// The fields of a composite type or a table's row type (B11 wave
        /// 6, records lane).
        const RowFields = row_types.Fields(V.Column);

        fn rowFields(context: *const Context, oid: u32) ?RowFields {
            if (row_types.relationOfRowType(oid)) |relation| {
                const slot = findTableOid(context, relation) orelse return null;
                const table = &context.tables[slot];
                if (!row_types.hasRowType(table.relkind)) return null;
                return RowFields.ofColumns(table.columns[0..table.column_count]);
            }
            return RowFields.ofBytes(compositeLayout(context, oid) orelse return null);
        }

        /// A row type's fields in catalog_objects layout: a composite
        /// type's catalog bytes, or a table's written into `buffer`.
        fn rowLayout(context: *const Context, oid: u32, buffer: []u8) Error!?[]const u8 {
            if (row_types.relationOfRowType(oid)) |relation| {
                const slot = findTableOid(context, relation) orelse return null;
                const table = &context.tables[slot];
                if (!row_types.hasRowType(table.relkind)) return null;
                return try row_types.writeLayout(table.columns[0..table.column_count], buffer);
            }
            return compositeLayout(context, oid);
        }

        /// record_in of an untyped literal cast to row type `oid`, validated
        /// at bind time (its own frame holds a table's layout).
        noinline fn checkRecordLiteral(context: *const Context, id: u16, oid: u32) Error!void {
            var buffer: [config.columns * (1 + config.name_bytes + 8)]u8 = undefined;
            const layout = (try rowLayout(context, oid, &buffer)) orelse return error.UndefinedObject;
            const text = E.literalText(context.source, context.node(id).text);
            _ = try Io.parseRecord(text.slice(), oid, layout, context.session);
        }

        /// The row type of the table or view named `name` in `namespace`.
        fn tableRowTypeIn(context: *const Context, namespace: u32, name: []const u8) ?u32 {
            const found = context.catalog.findIn(namespace, name, context.snapshot) orelse return null;
            if (found.kind == 'S') return null;
            const table = &context.tables[found.slot];
            if (!row_types.hasRowType(table.relkind)) return null;
            return row_types.rowTypeOf(table.oid);
        }

        /// The composite type a type name denotes (an unqualified name: the
        /// search path's first schema with a user type of that name).
        fn compositeNamed(context: *const Context, name_ident: ast.Ident, qualifier: ast.Ident) Error!?u32 {
            return compositeLookup(context, name_ident, qualifier, false);
        }

        /// compositeNamed for a column definition: a type another
        /// transaction is dropping (or dropped after this snapshot) is
        /// 40001, so no committed column outlives its type.
        fn compositeLookup(context: *const Context, name_ident: ast.Ident, qualifier: ast.Ident, depended: bool) Error!?u32 {
            const user_types = compositeCatalog(context) orelse return null;
            const name = toName(context, name_ident);
            const namespace = if (qualifier.len == 0) blk: {
                if (!context.routine_path_known) break :blk catalog.public_namespace;
                // Type names search the session's temporary schema like
                // relation names (its tables' row types, F531).
                for (context.relation_path orelse context.routine_path) |candidate| {
                    if (user_types.userTypeNameTaken(candidate, name.slice(), context.snapshot) or tableRowTypeIn(context, candidate, name.slice()) != null) break :blk candidate;
                }
                return null;
            } else try qualifierNamespace(context, qualifier);
            // A table's or view's row type (B11 wave 6, records lane).
            if (!user_types.userTypeNameTaken(namespace, name.slice(), context.snapshot)) return tableRowTypeIn(context, namespace, name.slice());
            const index = user_types.byName(.composite_type, namespace, name.slice(), context.snapshot) orelse return null;
            const object = &user_types.items[index];
            if (depended and object.xmax.epoch != 0 and !context.snapshot.own(object.xmax)) return error.SerializationFailure;
            return object.oid;
        }

        /// Whether a comparison is PostgreSQL's row-wise comparison: two
        /// row constructors, or a row constructor and a row subquery.
        fn rowWise(context: *const Context, n: *const ast.Node) bool {
            const left = context.node(n.a).kind;
            const right = context.node(n.b).kind;
            if (left == .row_constructor and right == .row_constructor) return true;
            return left == .row_constructor and right == .scalar_subquery and context.node(n.b).func != .array_subquery;
        }

        /// ROW(...) / (a, b) as a value: an anonymous record of its fields'
        /// types. Untyped literals stay unknown until a composite target
        /// types them; an anonymous record keeps them as text.
        fn bindRecordValue(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            var count: usize = 0;
            var constant = true;
            // `t.*` among the fields stands for t's columns (records lane).
            if (context.dialect == .postgres) {
                var link: *u16 = &n.b;
                while (link.* != none) {
                    const current = context.node(link.*);
                    if (current.kind == .column and current.star and current.qualifier.len != 0) {
                        const next = current.next;
                        try bindStarRow(context, scope, current);
                        const first = current.b;
                        if (first == none) {
                            link.* = next;
                            continue;
                        }
                        link.* = first;
                        var tail = first;
                        while (context.node(tail).next != none) tail = context.node(tail).next;
                        context.node(tail).next = next;
                        link = &context.node(tail).next;
                        continue;
                    }
                    link = &current.next;
                }
            }
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                // Columns a `t.*` field expanded to are bound already.
                const pending = context.node(item);
                if (!(pending.kind == .column and pending.name.len == 0 and !pending.star)) try typeExpr(context, scope, item);
                const field = context.node(item);
                // A record field nests (records lane; depth checked when
                // the value is built).
                if (field.ty == .record and field.kind == .row_constructor) try anonymousFields(context, item);
                if (field.ty == .void) return error.UndefinedFunction;
                constant = constant and isConstant(context, item);
                count += 1;
                if (count > record_module.max_fields) return error.ColumnCapacity;
            }
            n.ty = .record;
            n.typmod = -1;
            n.constant = constant;
        }

        /// A field value converted to its declared type: always a cast node
        /// that carries the declared typmod (record evaluation reads it).
        fn fieldCast(context: *const Context, id: u16, target: ast.Type, typmod: i32, mode: value.Context) Error!u16 {
            const n = context.node(id);
            // A composite field takes a record or an untyped literal of its
            // type (records lane: nested records).
            if (target == .record) {
                if (n.ty != .record and n.ty != .unknown) return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
                const converted = try convertRecord(context, id, .record, typmod, mode);
                if (converted != id) return converted;
                const cast_id = try context.pool.add(.{ .kind = .cast, .cast_type = .record, .typmod = typmod, .a = id, .ty = .record });
                context.node(cast_id).constant = isConstant(context, id);
                try context.pool.raise(cast_id, id);
                return cast_id;
            }
            if (n.ty == .unknown) {
                try coerce(context, id, target);
            } else if (n.ty == .record) {
                return convertRecord(context, id, target, -1, mode);
            } else if (n.ty != target and !value.castable(n.ty, target, mode)) {
                return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
            }
            const cast_id = try context.pool.add(.{ .kind = .cast, .cast_type = target, .typmod = typmod, .a = id, .ty = target });
            const cast_node = context.node(cast_id);
            cast_node.constant = isConstant(context, id);
            castCollation(context, cast_id, id);
            try context.pool.raise(cast_id, id);
            return cast_id;
        }

        /// Coerces a bound row constructor to composite type `oid` field by
        /// field in `mode` (coerce_record_to_complex): a different field
        /// count is 42846.
        fn coerceRowTo(context: *const Context, id: u16, oid: u32, mode: value.Context) Error!void {
            var fields = rowFields(context, oid) orelse return error.UndefinedObject;
            const row = context.node(id);
            var link: *u16 = &row.b;
            var constant = true;
            while (fields.next()) |field| {
                const item = link.*;
                if (item == none) return error.CannotCoerce;
                const next = context.node(item).next;
                const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                const converted = try fieldCast(context, item, typed.ty, typed.typmod, mode);
                context.node(item).next = none;
                context.node(converted).next = next;
                link.* = converted;
                try context.pool.raise(id, converted);
                constant = constant and isConstant(context, converted);
                link = &context.node(converted).next;
            }
            if (link.* != none) return error.CannotCoerce;
            row.ty = .record;
            row.typmod = @intCast(oid);
            row.constant = constant;
        }

        /// A cast to a composite type named by the cast (`x::pt`), or to
        /// `record`; false when the name is no composite type.
        fn bindCompositeCast(context: *const Context, scope: *const Scope, id: u16) Error!bool {
            const n = context.node(id);
            if (context.dialect != .postgres or n.name.len == 0) return false;
            const name = toName(context, n.name);
            if (types.keyword(name.slice(), "record") and (n.qualifier.len == 0 or types.keyword(toName(context, n.qualifier).slice(), "pg_catalog"))) {
                try bindRecordCast(context, scope, id, -1);
                return true;
            }
            const oid = (try compositeNamed(context, n.name, n.qualifier)) orelse return false;
            try bindRecordCast(context, scope, id, @intCast(oid));
            return true;
        }

        /// `x::composite[]` (records lane): an untyped literal or a string is
        /// read by array_in with record_in elements, an array of composite
        /// values converts element by element; other user types' arrays
        /// stay 0A000.
        fn bindCompositeArrayCast(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            if (context.dialect != .postgres) return error.UnsupportedStatement;
            const oid = (try compositeNamed(context, n.name, n.qualifier)) orelse return error.UnsupportedStatement;
            const array_type = types.arrayType(.record).?;
            try typeExpr(context, scope, n.a);
            const inner = context.node(n.a);
            if (types.recordArray(inner.ty)) {
                if (inner.typmod > 0 and inner.typmod != @as(i64, oid)) return error.CannotCoerce;
            } else if (inner.ty != .unknown and !value.stringType(inner.ty)) return error.CannotCoerce;
            n.cast_type = array_type;
            n.typmod = @intCast(oid);
            n.ty = array_type;
            n.constant = isConstant(context, n.a);
            n.collation = collation.none_oid;
        }

        /// `x::composite` (typmod: its OID, -1 for `record`): a row
        /// constructor's fields convert explicitly, an untyped literal is
        /// read by record_in, a string by I/O conversion, a record of the
        /// same type passes; other records are checked when evaluated.
        fn bindRecordCast(context: *const Context, scope: *const Scope, id: u16, typmod: i32) Error!void {
            const n = context.node(id);
            const inner = context.node(n.a);
            if (inner.kind == .row_constructor) {
                if (inner.ty != .record) try bindRecordValue(context, scope, n.a);
                if (typmod > 0) try coerceRowTo(context, n.a, @intCast(typmod), .explicit) else try anonymousFields(context, n.a);
            } else {
                try typeExpr(context, scope, n.a);
                n.a = (try userCastConversion(context, n.a, .record, typmod, .explicit)) orelse try convertRecord(context, n.a, .record, typmod, .explicit);
            }
            n.cast_type = .record;
            n.typmod = typmod;
            n.ty = .record;
            n.constant = isConstant(context, n.a);
            n.collation = collation.none_oid;
            n.collation_state = .none;
        }

        /// An anonymous record's untyped fields read as text.
        fn anonymousFields(context: *const Context, id: u16) Error!void {
            var item = context.node(id).b;
            while (item != none) : (item = context.node(item).next) {
                if (context.node(item).ty == .unknown) try coerce(context, item, .text);
            }
        }

        /// A record conversion (convert's record branch): to a composite or
        /// `record` target, or from a record to another type.
        fn convertRecord(context: *const Context, id: u16, target: ast.Type, typmod: i32, mode: value.Context) Error!u16 {
            const n = context.node(id);
            if (target != .record) {
                // record -> text by I/O conversion (assignment or explicit).
                if (!value.stringType(target) or mode == .implicit) return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
                if (n.kind == .row_constructor) try anonymousFields(context, id);
                return recordCastNode(context, id, target, -1);
            }
            switch (n.ty) {
                .unknown => {
                    if (n.kind == .text_literal) {
                        // record_in, validated now and again when evaluated.
                        if (typmod <= 0) return error.UnsupportedStatement;
                        try checkRecordLiteral(context, id, @intCast(typmod));
                    }
                    n.ty = .record;
                    n.typmod = typmod;
                    return id;
                },
                .record => {
                    if (typmod <= 0 or n.typmod == typmod) {
                        if (n.kind == .row_constructor) try anonymousFields(context, id);
                        return id;
                    }
                    if (n.kind == .row_constructor and n.typmod <= 0) {
                        try coerceRowTo(context, id, @intCast(typmod), mode);
                        return id;
                    }
                    // Another composite type: no cast (42846); an
                    // anonymous record is checked field by field at run time.
                    if (n.typmod > 0) return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
                    if (mode != .explicit) return error.TypeMismatch;
                    return recordCastNode(context, id, .record, typmod);
                },
                else => {
                    // A string reads as the composite's text (record_in) in
                    // an explicit cast only.
                    if (!value.stringType(n.ty) or mode != .explicit) return if (mode == .explicit) error.CannotCoerce else error.TypeMismatch;
                    if (typmod <= 0) return error.UnsupportedStatement;
                    return recordCastNode(context, id, .record, typmod);
                },
            }
        }

        fn recordCastNode(context: *const Context, id: u16, target: ast.Type, typmod: i32) Error!u16 {
            const cast_id = try context.pool.add(.{ .kind = .cast, .cast_type = target, .typmod = typmod, .a = id, .ty = target });
            context.node(cast_id).constant = isConstant(context, id);
            try context.pool.raise(cast_id, id);
            return cast_id;
        }

        /// Comparison of composite values (record_eq, record_lt, ...): an
        /// untyped side or a row constructor takes the other side's
        /// composite type; two different composite types do not compare
        /// (42883).
        fn comparableRecords(context: *const Context, a: *u16, b: *u16) Error!void {
            const left = context.node(a.*);
            const right = context.node(b.*);
            // record_eq(record, record): an untyped side is an anonymous
            // record (whose input is 0A000).
            if (left.ty != .record) {
                if (left.ty != .unknown) return error.UndefinedFunction;
                a.* = try convertRecord(context, a.*, .record, -1, .implicit);
                return;
            }
            if (right.ty != .record) {
                if (right.ty != .unknown) return error.UndefinedFunction;
                b.* = try convertRecord(context, b.*, .record, -1, .implicit);
                return;
            }
            if (left.typmod == right.typmod) {
                // record_eq over anonymous records cannot compare an untyped
                // field (42883; records lane).
                if (left.typmod <= 0 and (untypedField(context, a.*) or untypedField(context, b.*))) return error.UndefinedFunction;
                if (left.kind == .row_constructor) try anonymousFields(context, a.*);
                if (right.kind == .row_constructor) try anonymousFields(context, b.*);
                return;
            }
            // Two composite types compare field by field when their fields
            // have the same types (record_eq), else 42804.
            if (left.typmod > 0 and right.typmod > 0) return sameLayouts(context, @intCast(left.typmod), @intCast(right.typmod));
            // A row constructor beside a composite value keeps its own
            // field types: record_eq needs the same column types (42804).
            if (left.typmod > 0 and right.kind == .row_constructor) return sameFieldTypes(context, b.*, @intCast(left.typmod));
            if (right.typmod > 0 and left.kind == .row_constructor) return sameFieldTypes(context, a.*, @intCast(right.typmod));
            if (left.kind == .row_constructor) try anonymousFields(context, a.*);
            if (right.kind == .row_constructor) try anonymousFields(context, b.*);
        }

        /// Whether a row constructor has a field still of unknown type.
        fn untypedField(context: *const Context, id: u16) bool {
            const n = context.node(id);
            if (n.kind != .row_constructor) return false;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                if (context.node(item).ty == .unknown) return true;
            }
            return false;
        }

        /// The type OID of a value type (a record: its composite type's).
        fn valueTypeOid(ty: ast.Type, typmod: i32) ?u32 {
            if (ty == .unknown) return null;
            if (ty == .record) return if (typmod > 0) @intCast(typmod) else null;
            return types.typeOid(types.dataTypeOf(ty));
        }

        /// A user cast (CREATE CAST, composite lane) converting `id` to
        /// `target` in `mode`, applied; null when none applies. WITH
        /// FUNCTION calls the function (with the typmod and explicitness
        /// arguments it takes), WITH INOUT converts through text and
        /// WITHOUT FUNCTION relabels the value.
        fn userCastConversion(context: *const Context, id: u16, target: ast.Type, typmod: i32, mode: value.Context) Error!?u16 {
            const set = context.routines orelse return null;
            const n = context.node(id);
            const source = valueTypeOid(n.ty, n.typmod) orelse return null;
            const destination = valueTypeOid(target, typmod) orelse return null;
            if (source == destination) return null;
            const index = set.findCast(source, destination, context.snapshot) orelse return null;
            const cast = &set.casts[index];
            // A pg_cast entry of another context leaves no coercion path
            // (find_coercion_pathway): no I/O conversion fallback.
            if (!cast.applies(switch (mode) {
                .explicit => 'e',
                .assignment => 'a',
                .implicit => 'i',
            })) return if (mode == .assignment) error.TypeMismatch else error.UndefinedFunction;
            const target_typmod: i32 = if (target == .record) typmod else -1;
            switch (cast.method) {
                'f' => {
                    const routine_index = for (&set.routines, 0..) |*routine, position| {
                        if (routine.live and routine.oid == cast.function and routine.stamp.visible(context.snapshot)) break position;
                    } else return error.UndefinedFunction;
                    const routine = &set.routines[routine_index];
                    var tail = id;
                    if (routine.arg_count > 1) {
                        const modifier = try context.pool.add(.{ .kind = .int_literal, .integer = if (target == .record) -1 else typmod, .ty = .int4, .constant = true });
                        context.node(tail).next = modifier;
                        tail = modifier;
                    }
                    if (routine.arg_count > 2) {
                        const explicit = try context.pool.add(.{ .kind = .bool_literal, .boolean = mode == .explicit, .ty = .boolean, .constant = true });
                        context.node(tail).next = explicit;
                        tail = explicit;
                    }
                    context.node(tail).next = none;
                    const call = try context.pool.add(.{ .kind = .function, .func = .routine, .integer = @intCast(routine_index), .b = id, .ty = target, .typmod = target_typmod, .constant = false });
                    var item = id;
                    while (item != none) : (item = context.node(item).next) try context.pool.raise(call, item);
                    return call;
                },
                'i' => {
                    // Output to text, then the target's input.
                    const text = if (n.ty == .text) id else try recordCastNode(context, id, .text, -1);
                    return try recordCastNode(context, text, target, target_typmod);
                },
                else => return try recordCastNode(context, id, target, target_typmod),
            }
        }

        /// The composite type CASE / COALESCE results share: two different
        /// composite types do not match (42804).
        fn commonRecordTypmod(context: *const Context, id: u16, typmod: *i32) Error!void {
            const n = context.node(id);
            if (n.ty != .record or n.typmod <= 0) return;
            if (typmod.* <= 0) {
                typmod.* = n.typmod;
            } else if (typmod.* != n.typmod) return error.TypeMismatch;
        }

        /// Two composite types with the same field types (record_eq's
        /// column check; 42804 otherwise).
        fn sameLayouts(context: *const Context, left: u32, right: u32) Error!void {
            var a = rowFields(context, left) orelse return error.UndefinedObject;
            var b = rowFields(context, right) orelse return error.UndefinedObject;
            while (a.next()) |x| {
                const y = b.next() orelse return error.TypeMismatch;
                if (x.oid != y.oid) return error.TypeMismatch;
            }
            if (b.next() != null) return error.TypeMismatch;
        }

        /// A row constructor compared with composite type `oid`: its fields
        /// must have the field types (record_eq's 42804 otherwise; an
        /// untyped field is `unknown`). The row then takes the type.
        fn sameFieldTypes(context: *const Context, id: u16, oid: u32) Error!void {
            var fields = rowFields(context, oid) orelse return error.UndefinedObject;
            const row = context.node(id);
            var item = row.b;
            while (fields.next()) |field| {
                if (item == none) return error.TypeMismatch;
                const field_type = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                const value_type = context.node(item).ty;
                if (value_type != field_type.ty and !(value.integral(value_type) and value_type == field_type.ty)) return error.TypeMismatch;
                item = context.node(item).next;
            }
            if (item != none) return error.TypeMismatch;
            return coerceRowTo(context, id, oid, .implicit);
        }

        /// One field of a record expression's row type.
        const RecordField = struct { index: usize, ty: ast.Type, typmod: i32, name: []const u8,
            /// A domain-typed OUT parameter's domain (domain-routines lane).
            nominal: u32 = 0 };

        /// Field `want` (by name, or by position when `name` is null) of the
        /// record expression `id`: a composite type's fields, or a user
        /// function's OUT / TABLE columns. Null when it has no such field.
        fn recordField(context: *const Context, scope: ?*const Scope, id: u16, name: ?[]const u8, want: usize) Error!?RecordField {
            const n = context.node(id);
            // A derived table's (or CTE's) anonymous record column: the
            // record its subquery's target computes.
            if (n.kind == .column and n.typmod <= 0) {
                var owner = scope orelse return null;
                var level = n.level;
                while (level > 0) : (level -= 1) owner = owner.parent orelse return null;
                if (n.relation >= owner.rel_count) return null;
                const rel = &owner.rels[n.relation];
                if (rel.plan == none or rel.table != null or rel.view != null) return null;
                const plan = &plansOf(context).items[rel.plan];
                if (plan.set_op != .none or plan.values != none or n.column >= plan.count) return null;
                return recordField(context, null, plan.targets[n.column], name, want);
            }
            if (n.kind == .function and n.func == .srf_expandarray) {
                const index: usize = if (name) |wanted| (if (types.same(wanted, "x")) 0 else if (types.same(wanted, "n")) 1 else return null) else want;
                return switch (index) {
                    0 => .{ .index = 0, .ty = n.cast_type, .typmod = -1, .name = "x" },
                    1 => .{ .index = 1, .ty = .int4, .typmod = -1, .name = "n" },
                    else => null,
                };
            }
            if (n.typmod > 0) {
                var fields = rowFields(context, @intCast(n.typmod)) orelse return error.UndefinedObject;
                var index: usize = 0;
                while (fields.next()) |field| : (index += 1) {
                    const hit = if (name) |wanted| types.same(field.name, wanted) else index == want;
                    if (!hit) continue;
                    const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                    return .{ .index = index, .ty = typed.ty, .typmod = typed.typmod, .name = field.name };
                }
                return null;
            }
            if (n.kind == .row_constructor) {
                // A row constructor's fields are f1, f2, ... (RowExpr); a
                // whole-row reference's are its columns (records lane).
                var item = n.b;
                var index: usize = 0;
                while (item != none) : ({
                    item = context.node(item).next;
                    index += 1;
                }) {
                    const column_name = if (n.star) wholeRowFieldName(context, scope, item) else null;
                    const hit = if (name) |wanted| (if (column_name) |own| types.same(own, wanted) else anonymousFieldIndex(wanted) == index) else index == want;
                    if (!hit) continue;
                    const field = context.node(item);
                    // An empty name: fN, formatted by its user.
                    return .{ .index = index, .ty = if (field.ty == .unknown) .text else field.ty, .typmod = if (field.kind == .cast or field.kind == .column) field.typmod else -1, .name = column_name orelse "" };
                }
                return null;
            }
            // A PL/pgSQL `record` variable: the row it last took.
            if (n.kind == .function and n.func == .routine_param and n.relation == 0) if (context.variables) |variables| {
                const index: usize = @intCast(n.integer);
                if (index < variables.count) {
                    const shape = variables.items[index].shape;
                    if (shape == 0) return error.ObjectNotInPrerequisiteState;
                    const layout = &variables.record_shapes[shape - 1];
                    var fields: catalog_objects.CompositeFields = .{ .bytes = layout.bytes[0..layout.len] };
                    var position: usize = 0;
                    while (fields.next()) |field| : (position += 1) {
                        const hit = if (name) |wanted| types.same(field.name, wanted) else position == want;
                        if (!hit) continue;
                        const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                        return .{ .index = position, .ty = typed.ty, .typmod = typed.typmod, .name = field.name };
                    }
                    return null;
                }
            };
            if (n.kind == .function and n.func == .routine) {
                const set = context.routines orelse return null;
                const routine = &set.routines[@intCast(n.integer)];
                for (0..routine.out_count) |index| {
                    const hit = if (name) |wanted| types.same(routine.out_names[index].slice(), wanted) else index == want;
                    if (!hit) continue;
                    const typed = routineValueType(context, routine.out_oids[index], routine.out_typmods[index]) orelse return error.UnsupportedStatement;
                    return .{ .index = index, .ty = typed.ty, .typmod = typed.typmod, .name = routine.out_names[index].slice(), .nominal = typed.domain };
                }
            }
            return null;
        }

        /// The column name of a whole-row reference's field `item` (a bound
        /// column node), or null without the scope it was bound in.
        fn wholeRowFieldName(context: *const Context, scope: ?*const Scope, item: u16) ?[]const u8 {
            const field = context.node(item);
            if (field.kind != .column) return null;
            var owner = scope orelse return null;
            var level = field.level;
            while (level > 0) : (level -= 1) owner = owner.parent orelse return null;
            if (field.relation >= owner.rel_count) return null;
            const rel = &owner.rels[field.relation];
            if (field.column >= relationWidth(context, rel)) return null;
            return relationColumnName(context, rel, field.column);
        }

        /// The 0-based index a row constructor field name `fN` denotes.
        fn anonymousFieldIndex(name: []const u8) ?usize {
            if (name.len < 2 or name.len > 4 or name[0] != 'f' or name[1] == '0') return null;
            var number: usize = 0;
            for (name[1..]) |byte| {
                if (byte < '0' or byte > '9') return null;
                number = number * 10 + (byte - '0');
            }
            return number - 1;
        }

        /// `(a).name` on a composite value: 42809 when `a` is no record,
        /// 42703 when its row type has no such field.
        fn bindFieldSelect(context: *const Context, scope: *const Scope, id: u16) Error!void {
            const n = context.node(id);
            // `(a).*` is a select list's row expansion only (0A000 here).
            if (n.star) return error.UnsupportedStatement;
            try typeExpr(context, scope, n.a);
            const base = context.node(n.a);
            if (base.ty != .record) return error.WrongObjectType;
            if (base.kind == .row_constructor) try anonymousFields(context, n.a);
            // An expanded `variable.*` field has no name: its position.
            const field = if (n.name.len == 0)
                (try recordField(context, scope, n.a, null, @intCast(n.integer))) orelse return error.ColumnNotFound
            else
                (try recordField(context, scope, n.a, toName(context, n.name).slice(), 0)) orelse return error.ColumnNotFound;
            n.integer = @intCast(field.index);
            n.ty = field.ty;
            n.typmod = field.typmod;
            n.nominal = field.nominal;
            n.nominal_array = field.nominal != 0 and domainArrayType(context, field.nominal);
            n.constant = isConstant(context, n.a);
        }

        /// A column of a user type (domains lane, B11 wave 6): a domain's
        /// column has the domain's value type, typmod and collation and the
        /// domain (for `domain[]` its array type) in `domain`; a composite
        /// type's is `record` with its OID as typmod (composite lane).
        fn userColumnType(context: *const Context, definition: *const Ast.ColumnDef, column: *V.Column) Error!void {
            if (try userTypeLookup(context, definition.user_type, definition.user_type_schema, .domain, true)) |index| {
                const object = &compositeCatalog(context).?.items[index];
                const info = object.domain;
                if (definition.user_array) {
                    // Arrays of array or composite domains stay open.
                    if (types.isArray(info.base) or info.base == .record) return error.UnsupportedStatement;
                    column.data_type = types.arrayData(types.dataTypeOf(info.base)) orelse return error.UnsupportedStatement;
                    column.domain = object.oid + 1;
                } else {
                    column.data_type = types.dataTypeOf(info.base);
                    column.domain = object.oid;
                }
                column.typmod = info.typmod;
                if (column.collation == 0) column.collation = info.collation;
                return;
            }
            // An enum column: enum_value with the type's OID as typmod.
            if (try userTypeLookup(context, definition.user_type, definition.user_type_schema, .enum_type, true)) |index| {
                column.data_type = if (definition.user_array) types.arrayData(.enum_value).? else .enum_value;
                column.typmod = @intCast(compositeCatalog(context).?.items[index].oid);
                return;
            }
            // A composite type or its array type (records lane): the
            // composite's OID is the column typmod.
            column.typmod = try compositeColumnTypmod(context, definition);
        }

        /// The user type of kind `kind` a type name denotes (an
        /// unqualified name: the search path's first schema with a user
        /// type of that name); `depended`: one another transaction is
        /// dropping is 40001.
        fn userTypeLookup(context: *const Context, name_ident: ast.Ident, qualifier: ast.Ident, kind: catalog_objects.Kind, depended: bool) Error!?usize {
            const user_types = compositeCatalog(context) orelse return null;
            const name = toName(context, name_ident);
            const namespace = if (qualifier.len == 0) blk: {
                if (!context.routine_path_known) break :blk catalog.public_namespace;
                for (context.routine_path) |candidate| {
                    if (user_types.userTypeNameTaken(candidate, name.slice(), context.snapshot)) break :blk candidate;
                }
                return null;
            } else try qualifierNamespace(context, qualifier);
            const index = user_types.byName(kind, namespace, name.slice(), context.snapshot) orelse return null;
            const object = &user_types.items[index];
            if (depended and object.xmax.epoch != 0 and !context.snapshot.own(object.xmax)) return error.SerializationFailure;
            return index;
        }

        /// A composite column's type: its OID as the column typmod. Domain
        /// and enum columns stay 0A000, `record` is a pseudo-type (42P16)
        /// and an unknown name is 42704.
        fn compositeColumnTypmod(context: *const Context, definition: *const Ast.ColumnDef) Error!i32 {
            if (definition.user_type.len == 0) return error.InvalidTableDefinition;
            if (try compositeLookup(context, definition.user_type, definition.user_type_schema, true)) |oid| return @intCast(oid);
            const name = toName(context, definition.user_type);
            if (definition.user_type_schema.len == 0 and types.keyword(name.slice(), "record")) return error.InvalidTableDefinition;
            const user_types = compositeCatalog(context) orelse return error.UnsupportedStatement;
            if (definition.user_type_schema.len != 0) {
                const namespace = try qualifierNamespace(context, definition.user_type_schema);
                if (user_types.userTypeNameTaken(namespace, name.slice(), context.snapshot)) return error.UnsupportedStatement;
                return error.UndefinedObject;
            }
            for (context.routine_path) |namespace| {
                if (user_types.userTypeNameTaken(namespace, name.slice(), context.snapshot)) return error.UnsupportedStatement;
            }
            if (user_types.userTypeNameTaken(catalog.public_namespace, name.slice(), context.snapshot)) return error.UnsupportedStatement;
            return error.UndefinedObject;
        }

        /// A select-list `(a).*`.
        fn recordStar(context: *const Context, id: u16) bool {
            if (id == none) return false;
            const n = context.node(id);
            return n.kind == .field_select and n.star;
        }

        /// The number of fields `(a).*` expands to, binding `a` (42809 when
        /// it is no record, 42703 for an anonymous record).
        fn recordStarWidth(context: *const Context, scope: *const Scope, id: u16) Error!usize {
            const n = context.node(id);
            try typeExpr(context, scope, n.a);
            const base = context.node(n.a);
            if (base.ty != .record) return error.WrongObjectType;
            var count: usize = 0;
            while (try recordField(context, scope, n.a, null, count)) |_| count += 1;
            if (count == 0 and base.typmod <= 0) return error.ColumnNotFound;
            return count;
        }

        /// Field `index` of an expanded `(a).*` (its base already bound):
        /// a new field_select node sharing the base.
        fn recordStarField(context: *const Context, scope: *const Scope, id: u16, index: usize) Error!u16 {
            const n = context.node(id);
            const field = (try recordField(context, scope, n.a, null, index)) orelse return error.ColumnNotFound;
            const selected = try context.pool.add(.{ .kind = .field_select, .a = n.a, .integer = @intCast(index), .ty = field.ty, .typmod = field.typmod, .constant = isConstant(context, n.a) });
            try context.pool.raise(selected, n.a);
            return selected;
        }

        /// `variable.*` (B11 wave 6, routines lane): the fields of a
        /// PL/pgSQL row-typed variable, or a trigger's NEW / OLD columns.
        const VariableStar = struct {
            /// The bound composite variable; none for NEW / OLD.
            base: u16 = none,
            /// 1 NEW, 2 OLD.
            record: u8 = 0,
            count: usize = 0,
        };

        /// The `variable.*` a qualified star `n` denotes when its
        /// qualifier names no FROM item but a routine variable. A `record`
        /// variable is 42809 (PostgreSQL passes it as an unregistered
        /// record type); a scalar one is null, left to the FROM items
        /// (42P01, PostgreSQL's missing FROM-clause entry).
        noinline fn variableStar(context: *const Context, scope: ?*const Scope, n: *const ast.Node) Error!?VariableStar {
            if (context.dialect != .postgres) return null;
            const variables = context.variables orelse return null;
            if (!variables.covers(context.pool, n)) return null;
            const qualifier = toName(context, n.qualifier);
            if (scope) |s| if (relationNamed(s, qualifier.slice())) return null;
            const record: u8 = if (types.same(qualifier.slice(), "new")) 1 else if (types.same(qualifier.slice(), "old")) 2 else 0;
            if (record != 0) if (variables.record_table) |table| return .{ .record = record, .count = table.column_count };
            const index = variables.find(qualifier.slice()) orelse return null;
            const item = &variables.items[index];
            if (item.ty != .record) return null;
            if (item.typmod <= 0) return error.WrongObjectType;
            const base = try context.pool.add(.{});
            bindVariableNode(context.node(base), 0, index, 0, item.ty, item.typmod);
            var count: usize = 0;
            while (try recordField(context, scope, base, null, count)) |_| count += 1;
            return .{ .base = base, .count = count };
        }

        /// Field `index` of a `variable.*`, bound.
        fn variableStarItem(context: *const Context, star: VariableStar, index: usize) Error!u16 {
            const item = try context.pool.add(.{});
            if (star.base == none) {
                const column = &context.variables.?.record_table.?.columns[index];
                bindVariableNode(context.node(item), star.record, 0, @intCast(index), types.typeOfData(column.data_type), column.typmod);
                return item;
            }
            const field = (try recordField(context, null, star.base, null, index)) orelse return error.ColumnNotFound;
            context.node(item).* = .{ .kind = .field_select, .a = star.base, .integer = @intCast(field.index), .ty = field.ty, .typmod = field.typmod };
            try context.pool.raise(item, star.base);
            return item;
        }

        /// The output name of field `index` of a `variable.*`.
        fn variableStarName(context: *const Context, star: VariableStar, index: usize) Error!V.Name {
            if (star.base == none) return context.variables.?.record_table.?.columns[index].name;
            const field = (try recordField(context, null, star.base, null, index)) orelse return error.ColumnNotFound;
            return literalName(field.name);
        }

        /// A select list's `variable.*`: one output column per field.
        noinline fn addVariableStar(context: *const Context, p: *Plan, star: VariableStar) Error!void {
            for (0..star.count) |index| try addTarget(context, p, try variableStarItem(context, star, index), try variableStarName(context, star, index));
        }

        /// INSERT ... VALUES rows: each `variable.*` item becomes the
        /// variable's fields (PostgreSQL expands it in a VALUES list).
        noinline fn variableValueStars(context: *const Context, rows: u16) Error!void {
            if (context.variables == null) return;
            var row = rows;
            while (row != none) : (row = context.node(row).next) {
                var link: *u16 = &context.node(row).b;
                var count: usize = 0;
                while (link.* != none) {
                    const current = context.node(link.*);
                    if (current.kind == .column and current.star and current.qualifier.len != 0) {
                        if (try variableStar(context, null, current)) |star| {
                            const next = current.next;
                            for (0..star.count) |index| {
                                // PostgreSQL: more expressions than target columns.
                                if (count == config.columns) return error.Syntax;
                                const item = try variableStarItem(context, star, index);
                                link.* = item;
                                link = &context.node(item).next;
                                count += 1;
                            }
                            link.* = next;
                            continue;
                        }
                    }
                    count += 1;
                    link = &current.next;
                }
                context.node(row).integer = @intCast(count);
            }
        }

        /// The output name of an expanded field.
        fn recordStarName(context: *const Context, scope: *const Scope, id: u16, index: usize) Error!V.Name {
            const n = context.node(id);
            const field = (try recordField(context, scope, n.a, null, index)) orelse return error.ColumnNotFound;
            var name: V.Name = .{};
            if (field.name.len == 0) {
                const label = std.fmt.bufPrint(&name.bytes, "f{d}", .{index + 1}) catch return error.NameCapacity;
                name.len = label.len;
                return name;
            }
            if (field.name.len > name.bytes.len) return error.NameCapacity;
            @memcpy(name.bytes[0..field.name.len], field.name);
            name.len = field.name.len;
            return name;
        }

        /// The domain a cast names (unqualified: the search path's first
        /// schema with a user type of that name), or null.
        fn domainIndex(context: *const Context, n: *const ast.Node) Error!?usize {
            const user_types = compositeCatalog(context) orelse return null;
            const name = toName(context, n.name);
            const namespace = if (n.qualifier.len == 0 and context.routine_path_known) blk: {
                for (context.relation_path orelse context.routine_path) |candidate| {
                    if (user_types.byName(.domain, candidate, name.slice(), context.snapshot) != null or
                        user_types.byName(.enum_type, candidate, name.slice(), context.snapshot) != null or
                        user_types.byName(.composite_type, candidate, name.slice(), context.snapshot) != null or
                        tableRowTypeIn(context, candidate, name.slice()) != null) break :blk candidate;
                }
                break :blk catalog.public_namespace;
            } else try qualifierNamespace(context, if (n.qualifier.len == 0) null else n.qualifier);
            return user_types.byName(.domain, namespace, name.slice(), context.snapshot);
        }

        /// A cast to a domain inside an expression: the base type's cast
        /// with the domain's constraint; false for other user types.
        fn bindDomainCast(context: *const Context, n: *ast.Node) Error!bool {
            if (context.dialect != .postgres or compositeCatalog(context) == null or n.name.len == 0) return false;
            const index = (try domainIndex(context, n)) orelse return false;
            try setDomainCast(context, n, index);
            return true;
        }

        /// A cast to an enum type (domains lane, B11 wave 6): enum_value with
        /// the type's OID as typmod (`[]`: its array type).
        fn bindEnumCast(context: *const Context, n: *ast.Node) Error!bool {
            if (context.dialect != .postgres or n.name.len == 0) return false;
            const user_types = compositeCatalog(context) orelse return false;
            const name = toName(context, n.name);
            const namespace = if (n.qualifier.len == 0 and context.routine_path_known) blk: {
                for (context.routine_path) |candidate| {
                    if (user_types.userTypeNameTaken(candidate, name.slice(), context.snapshot)) break :blk candidate;
                }
                break :blk catalog.public_namespace;
            } else try qualifierNamespace(context, if (n.qualifier.len == 0) null else n.qualifier);
            const index = user_types.byName(.enum_type, namespace, name.slice(), context.snapshot) orelse return false;
            n.cast_type = if (n.star) types.arrayType(.enum_value).? else .enum_value;
            n.typmod = @intCast(user_types.items[index].oid);
            n.enum_cast = true;
            return true;
        }

        /// Whether user type OID `oid` is a domain's array type.
        fn domainArrayType(context: *const Context, oid: u32) bool {
            const user_types = compositeCatalog(context) orelse return false;
            if (user_types.byOid(.domain, oid, context.snapshot) != null) return false;
            return oid > catalog_objects.first_oid and user_types.byOid(.domain, oid - 1, context.snapshot) != null;
        }

        /// A cast to the domain at catalog index `index`: its value type's
        /// cast (and typmod), then CoerceToDomain (domains lane, B11 wave
        /// 6). A version-1 domain keeps its constraint inline (`boolean`).
        fn setDomainCast(context: *const Context, n: *ast.Node, index: usize) Error!void {
            const object = &compositeCatalog(context).?.items[index];
            const info = object.domain;
            n.cast_type = info.base;
            n.domain_cast = true;
            n.nominal = object.oid;
            // `domain[]`: its array type, element by element.
            n.nominal_array = false;
            if (n.star) {
                if (types.isArray(info.base) or info.base == .record) return error.UnsupportedStatement;
                n.cast_type = types.arrayType(info.base) orelse return error.UnsupportedStatement;
                n.nominal = object.oid + 1;
                n.nominal_array = true;
            }
            n.boolean = info.version == 1 and !n.star;
            n.domain_not_null = info.version == 1 and info.not_null;
            n.domain_comparison = if (info.version == 1) info.comparison else .none;
            n.integer = if (info.version == 1) info.bound else 0;
            n.typmod = info.typmod;
        }

        /// pg_catalog placed after a schema of the search path (S071):
        /// a user function there with the same input types as the
        /// built-in the call bound hides it, as PostgreSQL's candidate
        /// list keeps the earlier schema's function of a signature.
        fn catalogPlacement(context: *const Context, n: *ast.Node) Error!void {
            if (context.catalog_rank == 0 or n.kind != .function or n.qualifier.len != 0 or n.func == .none or n.func == .routine) return;
            if (n.window != none or n.within_group or n.order != none or n.distinct or n.star or n.c != none) return;
            const set = context.routines orelse return;
            const name = toName(context, n.name);
            var arg_types: [config.routine_args]types.Type = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                if (count == arg_types.len) return;
                arg_types[count] = context.node(item).ty;
                count += 1;
            }
            const path = context.routine_path[0..@min(context.catalog_rank, context.routine_path.len)];
            for (&set.routines, 0..) |*routine, index| {
                if (!routine.live or !routine.stamp.visible(context.snapshot) or routine.kind != 'f') continue;
                if (!types.same(routine.name.slice(), name.slice()) or routine.arg_count != count) continue;
                if (std.mem.indexOfScalar(u32, path, routine.namespace) == null or routineHidden(set, index, context.routine_path, context.snapshot)) continue;
                const same_types = for (routine.args(), arg_types[0..count]) |oid, ty| {
                    if (types.typeFromOid(oid) != types.dataTypeOf(ty)) break false;
                } else true;
                if (!same_types) continue;
                n.func = .none;
                return bindRoutineCall(context, n, count);
            }
        }

        fn bindUserTypeCast(context: *const Context, scope: *const Scope, target: u16) Error!?types.NominalColumnType {
            _ = scope;
            const n = context.node(target);
            if (n.kind != .cast or n.cast_type != .unknown) return null;
            if (context.dialect != .postgres) return error.UnsupportedStatement;
            // `::name[]` binds in the expression (records lane).
            if (n.star) return null;
            const user_types = context.user_type_catalog orelse return error.UnsupportedStatement;
            const name = toName(context, n.name);
            // `record` binds as an expression cast (composite lane).
            if (n.qualifier.len == 0 and types.keyword(name.slice(), "record")) return null;
            // An unqualified type name: the search path's first schema with
            // a user type of that name (ddl-dml, wave 4).
            const namespace = if (n.qualifier.len == 0 and context.routine_path_known) blk: {
                for (context.relation_path orelse context.routine_path) |candidate| {
                    if (user_types.byName(.domain, candidate, name.slice(), context.snapshot) != null or
                        user_types.byName(.enum_type, candidate, name.slice(), context.snapshot) != null or
                        user_types.byName(.composite_type, candidate, name.slice(), context.snapshot) != null or
                        tableRowTypeIn(context, candidate, name.slice()) != null) break :blk candidate;
                }
                break :blk catalog.public_namespace;
            } else try qualifierNamespace(context, if (n.qualifier.len == 0) null else n.qualifier);
            if (user_types.byName(.domain, namespace, name.slice(), context.snapshot)) |index| {
                if (compositeCatalog(context) == null) return error.UnsupportedStatement;
                try setDomainCast(context, n, index);
                return null;
            }
            // Enum casts bind in any expression (domains lane); results
            // report the enum type (Database.enumResult).
            if (user_types.byName(.enum_type, namespace, name.slice(), context.snapshot) != null) return null;
            // Composite casts bind in any expression (composite lane).
            if (user_types.byName(.composite_type, namespace, name.slice(), context.snapshot) != null) return null;
            if (user_types.userTypeNameTaken(namespace, name.slice(), context.snapshot)) return error.UnsupportedStatement;
            // A table's row type (B11 wave 6, records lane).
            if (tableRowTypeIn(context, namespace, name.slice()) != null) return null;
            return error.UndefinedObject;
        }

        /// A signed literal has no computed operands. Negating a negative
        /// literal is a separate expression on the MySQL type path.
        fn signedLiteral(context: *const Context, id: u16) ?i64 {
            const n = context.node(id);
            if (n.kind == .int_literal) return n.integer;
            if (n.kind != .unary or (n.op != .neg and n.op != .pos)) return null;
            const operand = signedLiteral(context, n.a) orelse return null;
            if (n.op == .pos) return operand;
            if (operand < 0) return null;
            return -operand;
        }

        const Int4Source = union(enum) { table: usize, query: u16 };

        /// Admit fixed TDS INT4 only from bound expressions that cannot
        /// produce NULL. The relation map contains only direct, non-extended
        /// FROM items. Conversions and general expressions remain nullable.
        fn fixedInt4(context: *const Context, relations: []const ?Int4Source, id: u16) bool {
            if (id == none) return false;
            const node = context.node(id);
            if (node.ty != .int4 or node.planned_null) return false;
            return switch (node.kind) {
                .int_literal => true,
                .unary => signedLiteral(context, id) != null,
                .column => if (node.level == 0 and node.relation < relations.len) blk: {
                    const origin = relations[node.relation] orelse break :blk false;
                    switch (origin) {
                        .table => |index| {
                            const source = &context.tables[index];
                            break :blk source.relkind == 'r' and node.column < source.column_count and source.columns[node.column].not_null;
                        },
                        .query => |index| {
                            const source = &plansOf(context).items[index];
                            break :blk node.column < source.count and source.non_null_columns.isSet(node.column);
                        },
                    }
                } else false,
                .function => node.func == .tds_isnull and
                    fixedInt4(context, relations, context.node(node.b).next),
                else => false,
            };
        }

        fn bindSelect(context: *const Context, select: *const Ast.Select) Error!Select {
            const scope = try scopeFor(context, select.from);
            // FOR ... OF names a FROM item (42P01 otherwise; single-table locking).
            if (select.lock.strength != .none and select.lock.of_set) {
                if (scope.rel_count == 0) return error.TableNotFound;
                for ([_]?ast.Ident{ select.lock.of, if (select.lock.of_other_set) select.lock.of_other else null }) |maybe| {
                    const wanted = maybe orelse continue;
                    if (!types.same(toName(context, wanted).slice(), scope.rels[0].name.slice())) return error.TableNotFound;
                }
            }
            var out: Select = .{ .table = singleTable(&scope), .targets = undefined, .names = undefined, .types = undefined, .count = 0, .where = none, .key = none, .order = undefined, .order_count = 0, .limit = select.limit, .lock = select.lock };
            const origin: ?Int4Source = if (out.table) |index| .{ .table = index } else null;
            for (select.targets[0..select.count]) |*target| {
                if (target.star) {
                    const entry = &context.tables[out.table.?];
                    if (context.column_reads) |reads| reads.noteAll(out.table.?, entry.column_count);
                    for (entry.columns[0..entry.column_count], 0..) |*column, index| {
                        if (out.count == config.columns) return error.ColumnCapacity;
                        const data_type = projectedDataType(context, column.data_type);
                        const id = try context.pool.add(.{ .kind = .column, .column = @intCast(index), .ty = types.typeOfData(data_type), .typmod = column.typmod, .nominal = column.domain });
                        if (column.domain != 0 and domainArrayType(context, column.domain)) {
                            context.node(id).nominal_array = true;
                            if (!out.has_nominal_types) @memset(&out.nominal_types, .{});
                            out.has_nominal_types = true;
                            out.nominal_types[out.count] = .{ .oid = column.domain, .len = -1 };
                        }
                        out.targets[out.count] = id;
                        out.names[out.count] = column.name;
                        out.types[out.count] = data_type;
                        out.typmods[out.count] = column.typmod;
                        if (context.dialect == .tds and fixedInt4(context, &.{origin}, id))
                            out.non_null_columns.set(out.count);
                        out.count += 1;
                    }
                    continue;
                }
                if (recordStar(context, target.expr)) {
                    // `(a).*`: one output column per field (composite lane).
                    const width = try recordStarWidth(context, &scope, target.expr);
                    for (0..width) |index| {
                        if (out.count == config.columns) return error.ColumnCapacity;
                        const id = try recordStarField(context, &scope, target.expr, index);
                        out.targets[out.count] = id;
                        out.names[out.count] = try recordStarName(context, &scope, target.expr, index);
                        out.types[out.count] = types.dataTypeOf(context.node(id).ty);
                        out.typmods[out.count] = outputTypmod(context, id);
                        out.count += 1;
                    }
                    continue;
                }
                if (out.count == config.columns) return error.ColumnCapacity;
                if (select.from == null and select.where == none and select.order_count == 0 and !select.limit_present) {
                    if (try bindUserTypeCast(context, &scope, target.expr)) |nominal| {
                        if (!out.has_nominal_types) @memset(&out.nominal_types, .{});
                        out.has_nominal_types = true;
                        out.nominal_types[out.count] = nominal;
                    }
                }
                try valueExpr(context, &scope, target.expr);
                // MySQL projects standalone signed literals as BIGINT.
                if (!context.legacy and context.dialect == .mysql and signedLiteral(context, target.expr) != null)
                    context.node(target.expr).ty = .int8;
                // A domain array is its own type in the result (domains lane).
                if (context.node(target.expr).nominal_array) {
                    if (!out.has_nominal_types) @memset(&out.nominal_types, .{});
                    out.has_nominal_types = true;
                    out.nominal_types[out.count] = .{ .oid = context.node(target.expr).nominal, .len = -1 };
                }
                out.targets[out.count] = target.expr;
                out.names[out.count] = if (target.alias) |alias| toName(context, alias) else targetName(context, target.expr);
                out.types[out.count] = types.dataTypeOf(context.node(target.expr).ty);
                out.typmods[out.count] = outputTypmod(context, target.expr);
                if (context.dialect == .tds and fixedInt4(context, &.{origin}, target.expr))
                    out.non_null_columns.set(out.count);
                out.count += 1;
            }
            out.where = try bindWhere(context, &scope, select.where);
            if (out.table) |index| out.key = primaryKey(context, &context.tables[index], out.where);
            for (select.order[0..select.order_count]) |*key| {
                var id = key.expr;
                const n = context.node(id);
                try integerConstant(context, n, "ORDER BY");
                // `ORDER BY 1 COLLATE x` sorts by an integer expression (42804).
                if (n.kind == .int_literal and n.collate_clause) return error.TypeMismatch;
                if (n.kind == .int_literal) {
                    // ORDER BY <position>.
                    if (n.integer < 1 or n.integer > out.count) return error.InvalidColumnReference;
                    id = out.targets[@intCast(n.integer - 1)];
                } else blk: {
                    if (n.kind == .column and n.qualifier.len == 0 and !n.collate_clause) {
                        // An output column name wins over an input column.
                        const wanted = toName(context, n.name);
                        for (out.names[0..out.count], 0..) |*name, index| if (types.same(name.slice(), wanted.slice())) {
                            id = out.targets[index];
                            break :blk;
                        };
                    }
                    try valueExpr(context, &scope, id);
                }
                try sortableType(context.node(id).ty);
                try keyCollation(context, id, true);
                out.order[out.order_count] = .{ .expr = id, .descending = key.descending, .nulls_first = key.nulls_first };
                out.order_count += 1;
            }
            if (select.negative_limit) return error.InvalidRowCountInLimit;
            if (out.table) |index| out.index = chooseIndex(context, index, &out);
            return out;
        }

        // ---- general queries (design §4.9) ---------------------------------

        fn plansOf(context: *const Context) *Plans {
            return context.plans.?;
        }

        fn relationWidth(context: *const Context, rel: *const Relation) usize {
            if (rel.view) |view| return catalog.viewColumns(view).len;
            if (rel.table) |index| return context.tables[index].column_count;
            return plansOf(context).items[rel.plan].count;
        }

        fn relationColumnName(context: *const Context, rel: *const Relation, column: usize) []const u8 {
            if (rel.view) |view| return catalog.viewColumns(view)[column].name;
            if (rel.table) |index| return context.tables[index].columns[column].name.slice();
            return plansOf(context).items[rel.plan].names[column].slice();
        }

        fn projectedDataType(context: *const Context, stored: types.DataType) types.DataType {
            return if (stored == .mysql_bigint_unsigned and context.dialect != .mysql) .numeric else stored;
        }

        fn relationColumnType(context: *const Context, rel: *const Relation, column: usize) ast.Type {
            if (rel.view) |view| return catalog.viewColumns(view)[column].ty;
            if (rel.table) |index| return types.typeOfData(projectedDataType(context, context.tables[index].columns[column].data_type));
            return plansOf(context).items[rel.plan].tys[column];
        }

        /// The collation of a relation column: a table column's stored one
        /// (else its type's), a catalog column's type collation ("C" for
        /// name), a derived column's plan collation.
        fn relationColumnCollation(context: *const Context, rel: *const Relation, column: usize, ty: ast.Type) u32 {
            if (!collation.collatable(ty)) return collation.none_oid;
            if (rel.table) |index| {
                const stored = context.tables[index].columns[column].collation;
                if (stored != 0) return stored;
                return collation.typeCollation(ty);
            }
            if (rel.view == null and rel.plan != none) return planColumnCollation(context, &plansOf(context).items[rel.plan], column, ty);
            return collation.typeCollation(ty);
        }

        fn relationColumnTypmod(context: *const Context, rel: *const Relation, column: usize) i32 {
            if (rel.view) |view| return catalog.viewColumns(view)[column].typmod;
            if (rel.table) |index| return context.tables[index].columns[column].typmod;
            return plansOf(context).items[rel.plan].typmods[column];
        }

        fn findColumn(context: *const Context, rel: *const Relation, wanted: []const u8) ?usize {
            for (0..relationWidth(context, rel)) |column| {
                if (types.same(relationColumnName(context, rel, column), wanted)) return column;
            }
            return null;
        }

        // SQL-visible by name, but excluded from * and NATURAL / USING.
        const table_oid_column: u16 = 65535;

        fn selectableColumn(context: *const Context, rel: *const Relation, wanted: []const u8, qualified: bool) ?usize {
            if (findColumn(context, rel, wanted)) |column| return column;
            return if (rel.catalog_oid != 0 and (qualified or !rel.catalog_qualified_only) and types.same(wanted, "tableoid")) table_oid_column else null;
        }

        /// Marks every plan between `scope` and the scope `level` blocks up
        /// as correlated (re-executed per outer row).
        fn markCorrelated(context: *const Context, scope: *const Scope, level: u8) void {
            var current: ?*const Scope = scope;
            var remaining = level;
            while (remaining != 0) : (remaining -= 1) {
                const s = current orelse return;
                if (s.plan != none) plansOf(context).items[s.plan].correlated = true;
                current = s.parent;
            }
        }

        /// The domain of a routine's result column in FROM (domain-routines
        /// lane): its OUT parameter's or result type's; 0 for others.
        fn functionColumnDomain(context: *const Context, rel: *const Relation, column: usize) u32 {
            if (rel.plan == none or rel.cte != no_cte) return 0;
            const plan = &plansOf(context).items[rel.plan];
            if (plan.series != .routine or plan.split_record or plan.function == none) return 0;
            const call = context.node(plan.function);
            if (call.kind != .function or call.func != .routine) return 0;
            const set = context.routines orelse return 0;
            const routine = &set.routines[@intCast(call.integer)];
            const columns: usize = if (routine.out_count != 0) routine.out_count else 1;
            if (column >= columns) return 0;
            const oid = if (routine.out_count != 0) routine.out_oids[column] else routine.return_oid;
            const typed = routineValueType(context, oid, -1) orelse return 0;
            return typed.domain;
        }

        fn bindColumn(context: *const Context, scope: *const Scope, n: *ast.Node, owner: *const Scope, level: u8, relation: usize, column: usize) void {
            const rel = &owner.rels[relation];
            if (context.column_usage) |usage| if (rel.table) |table| {
                if (table == usage.table and column < config.columns) usage.used[column] = true;
            };
            n.relation = @intCast(relation);
            n.column = @intCast(column);
            n.level = level;
            n.constant = false;
            if (column == table_oid_column) {
                n.kind = .catalog_tableoid;
                n.integer = rel.catalog_oid;
                n.ty = .oid;
                n.typmod = -1;
            } else {
                n.kind = .column;
                n.ty = relationColumnType(context, rel, column);
                n.typmod = relationColumnTypmod(context, rel, column);
                // A domain column's values are named by the domain.
                n.nominal = if (rel.view == null) if (rel.table) |index| context.tables[index].columns[column].domain else functionColumnDomain(context, rel, column) else 0;
                n.nominal_array = n.nominal != 0 and domainArrayType(context, n.nominal);
                if (!rel.privilege_exempt) noteRead(context, rel.table orelse rel.read_table, column);
                // A column's collation is implicit (a COLLATE clause on the
                // reference keeps its own).
                if (!n.collate_clause) {
                    n.collation = relationColumnCollation(context, rel, column, n.ty);
                    n.collation_state = .implicit;
                    if (n.collation == collation.none_oid) {
                        // A derived column whose inputs conflicted.
                        n.collation_state = .none;
                        if (collation.collatable(n.ty)) n.collation = collation.no_collation;
                    }
                }
            }
            markCorrelated(context, scope, level);
            if (rel.cte != no_cte) {
                // SEARCH / CYCLE values the statement reads (T133).
                const def = &plansOf(context).ctes[rel.cte];
                if (column == def.ord_column) def.ord_used = true;
                if (column == def.path_column) def.path_used = true;
            }
        }

        fn columnNode(context: *const Context, scope: *const Scope, relation: usize, column: usize) Error!u16 {
            const id = try context.pool.add(.{ .kind = .column });
            bindColumn(context, scope, context.node(id), scope, 0, relation, column);
            return id;
        }

        /// A merged USING column: the left column (INNER/LEFT), the right
        /// one (RIGHT) or COALESCE(left, right) (FULL).
        fn bindUsing(context: *const Context, scope: *const Scope, n: *ast.Node, owner: *const Scope, level: u8, entry: *const Using) Error!void {
            switch (entry.join) {
                .right => bindColumn(context, scope, n, owner, level, entry.right, entry.right_column),
                .full => {
                    const next = n.next;
                    const name = n.name;
                    const left = try context.pool.add(.{ .kind = .column });
                    bindColumn(context, scope, context.node(left), owner, level, entry.left, entry.left_column);
                    const right = try context.pool.add(.{ .kind = .column });
                    bindColumn(context, scope, context.node(right), owner, level, entry.right, entry.right_column);
                    const target = value.common(context.node(left).ty, context.node(right).ty) orelse return error.TypeMismatch;
                    context.node(left).next = right;
                    const head = try convertList(context, left, target);
                    n.* = .{ .kind = .coalesce, .b = head, .ty = target, .next = next, .name = name, .depth = 3 };
                },
                else => {
                    // PostgreSQL types the merged column with the operands'
                    // common type (buildMergedJoinVar): int4 USING int8 is int8.
                    const right = entry.join == .right;
                    bindColumn(context, scope, n, owner, level, if (right) entry.right else entry.left, if (right) entry.right_column else entry.left_column);
                    const other = relationColumnType(context, &owner.rels[if (right) entry.left else entry.right], if (right) entry.left_column else entry.right_column);
                    const target = value.common(n.ty, other) orelse return;
                    if (target == n.ty) return;
                    const next = n.next;
                    const column = try context.pool.add(n.*);
                    context.node(column).next = none;
                    const converted = try convert(context, column, target, -1, .implicit);
                    n.* = context.node(converted).*;
                    n.next = next;
                },
            }
        }

        /// Resolves a column through the scope chain: qualified names match
        /// a FROM item's alias (else table/CTE name), unqualified names
        /// must be unique among the block's items (42702).
        // ---- routines (B11 wave 3) -------------------------------------------

        /// A user function call: the visible functions of that name whose
        /// parameters accept the argument types (an exact type counts more
        /// than an implicit cast); several equally good ones are 42725.
        /// Arguments are converted to the parameter types; the routine hook
        /// evaluates the body when the call runs.
        fn bindRoutineCall(context: *const Context, n: *ast.Node, count: usize) Error!void {
            var single: [1]u32 = .{catalog.public_namespace};
            const path: []const u32 = if (n.qualifier.len != 0) blk: {
                single[0] = try qualifierNamespace(context, n.qualifier);
                break :blk &single;
            } else if (context.stored_source_start != 0 and n.name.span.start >= context.stored_source_start)
                &single
            else if (context.routine_path_known)
                context.routine_path
            else if (publicLookup(context, n.name)) &single else &.{};
            if (path.len == 0) return error.UndefinedFunction;
            const set = context.routines orelse return error.UndefinedFunction;
            const name = toName(context, n.name);
            // The supplied arguments (B11 wave 4: named notation, VARIADIC).
            if (count > config.routine_args) return error.UndefinedFunction;
            var supplied: [config.routine_args]RC.Supplied = undefined;
            var values: [config.routine_args]u16 = undefined;
            var variadic_call = false;
            var item = n.b;
            var position: usize = 0;
            while (item != none) : ({
                item = context.node(item).next;
                position += 1;
            }) {
                const arg = context.node(item);
                var value_id = item;
                supplied[position] = .{};
                if (arg.kind == .named_argument) {
                    value_id = arg.a;
                    if (arg.name.len != 0) {
                        supplied[position].name = toName(context, arg.name);
                        // `name => a, name => b` (42601).
                        for (supplied[0..position]) |earlier| if (earlier.name.len != 0 and types.same(earlier.name.slice(), supplied[position].name.slice())) return error.Syntax;
                    }
                    if (arg.integer == 1) variadic_call = true;
                }
                values[position] = value_id;
                const value_node = context.node(value_id);
                supplied[position].ty = value_node.ty;
                supplied[position].typmod = value_node.typmod;
                supplied[position].unknown = value_node.ty == .unknown;
                supplied[position].nominal = value_node.nominal;
            }
            var best: ?usize = null;
            var best_match: RC.Match = .{};
            var ambiguous = false;
            var params: [config.routine_args]RC.Param = undefined;
            var candidate: RC.Match = undefined;
            for (&set.routines, 0..) |*routine, index| {
                if (!routine.live or !routine.stamp.visible(context.snapshot)) continue;
                if (!types.same(routine.name.slice(), name.slice())) continue;
                if (routineHidden(set, index, path, context.snapshot)) continue;
                const param_count = RC.callParams(routine, false, &params);
                if (compositeCatalog(context)) |objects| RC.resolveParams(params[0..param_count], &objects.items);
                if (!RC.matchCall(params[0..param_count], supplied[0..count], variadic_call, &candidate)) continue;
                if (best == null or RC.betterMatch(&candidate, &best_match)) {
                    best = index;
                    best_match = candidate;
                    ambiguous = false;
                } else if (!RC.betterMatch(&best_match, &candidate)) ambiguous = true;
            }
            const chosen = best orelse return error.UndefinedFunction;
            if (ambiguous) return error.AmbiguousFunction;
            const routine = &set.routines[chosen];
            // A procedure is CALLed (42809); trigger functions only fire (0A000).
            if (routine.kind == 'p') return error.WrongObjectType;
            if (routine.return_oid == routine_catalog.trigger_oid) return error.UnsupportedStatement;
            const node_id: u16 = @intCast((@intFromPtr(n) - @intFromPtr(&context.pool.nodes[0])) / @sizeOf(ast.Node));
            const from = context.table_function == node_id;
            // A record (several OUT parameters) has no scalar value here;
            // FROM binds it as a table function (0A000). A set of one
            // column is a select-list set-returning call (B11 wave 5,
            // ProjectSet; typeFunction admits it there only).
            // A record result in an expression (composite lane): several OUT
            // parameters make an anonymous record, a composite result type
            // a record of that type. Sets of records stay FROM items.
            if (!from and routine.retset and (routine.out_count > 1 or routine.return_oid == routine_catalog.record_oid)) return error.UnsupportedStatement;
            // A domain or enum result (B11 wave 6, domain-routines lane):
            // the domain's value type and typmod (RowDescription reports
            // them; pg_typeof names the domain), an enum's own type.
            const returned = routineValueType(context, routine.return_oid, routine.return_typmod);
            const scalar_user = if (returned) |typed| typed.scalarUser() else false;
            const composite_result = RC.userTypeOid(routine.return_oid) and !scalar_user;
            const record_result = !from and (routine.return_oid == routine_catalog.record_oid or composite_result);
            const result: types.DataType = if (routine.return_oid == routine_catalog.record_oid) (if (from) .text else .record) else if (composite_result) .record else if (scalar_user) types.dataTypeOf(returned.?.ty) else types.typeFromOid(routine.return_oid) orelse return error.UnsupportedStatement;
            // A void routine's value is the void type (B11 wave 5): NULL from
            // a SQL body, an empty value from PL/pgSQL, as in PostgreSQL.
            // One bound argument per input, in parameter order: converted
            // values, a DEFAULT placeholder, or ARRAY[...] of the variadic
            // elements.
            var head: u16 = none;
            var tail: u16 = none;
            for (0..routine.arg_count) |input| {
                const typed = routineValueType(context, routine.arg_oids[input], -1) orelse return error.UndefinedFunction;
                const to = typed.ty;
                const slot = best_match.slots[input];
                const bound: u16 = if (slot == RC.default_slot)
                    try context.pool.add(.{ .kind = .default_value, .ty = to, .typmod = if (typed.scalarUser()) typed.typmod else -1, .nominal = typed.domain, .constant = false })
                else if (typed.scalarUser() and slot != RC.expanded_slot)
                    try userArgument(context, values[slot], &typed)
                else if (slot == RC.expanded_slot) blk: {
                    const element = types.elementType(to) orelse return error.UndefinedFunction;
                    // An enum array's elements read labels with its type
                    // (domain-routines lane).
                    const identity: i32 = if (types.enumType(to)) typed.typmod else -1;
                    const array = try context.pool.add(.{ .kind = .function, .func = .array_constructor, .name = n.name, .ty = to, .typmod = identity, .constant = false });
                    var element_tail: u16 = none;
                    for (values[best_match.expand_from..count]) |value_id| {
                        const converted = try convert(context, value_id, element, identity, .implicit);
                        context.node(converted).next = none;
                        if (element_tail == none) context.node(array).b = converted else context.node(element_tail).next = converted;
                        element_tail = converted;
                    }
                    // A domain array passes the domain, element by element.
                    if (typed.domain != 0) break :blk try domainCoercion(context, array, &typed);
                    break :blk array;
                } else try convert(context, values[slot], to, if (to == .record) typed.typmod else -1, .implicit);
                context.node(bound).next = none;
                if (tail == none) head = bound else context.node(tail).next = bound;
                tail = bound;
            }
            n.b = head;
            n.func = .routine;
            n.integer = @intCast(chosen);
            n.ty = types.typeOfData(result);
            n.typmod = if (result == .record) (if (composite_result) @as(i32, @intCast(routine.return_oid)) else -1) else if (scalar_user) returned.?.typmod else routine.return_typmod;
            if (scalar_user and !from) {
                n.nominal = returned.?.domain;
                n.nominal_array = returned.?.kind == .domain_array;
            }
            n.constant = false;
            n.boolean = routine.retset;
            n.c = none;
            // A select-list set-returning call runs through the routine hook.
            if (!from and routine.retset) return;
            // A record result runs through the routine hook too (an inlined
            // body yields one column).
            if (record_result) return;
            for (context.inline_calls) |entry| {
                if (entry.node == node_id and entry.routine == chosen) {
                    n.c = try bindInlineBody(context, routine, entry, from);
                    break;
                }
            }
        }

        /// The value type of routine signature type `oid` (B11 wave 6,
        /// domain-routines lane): a domain's value type and typmod with the
        /// domain, an enum's own type, a composite type's record.
        fn routineValueType(context: *const Context, oid: u32, typmod: i32) ?routine_types.ValueType {
            if (compositeCatalog(context)) |objects| return routine_types.resolve(&objects.items, oid, typmod);
            const typed = types.oidType(oid, typmod) orelse return null;
            return .{ .kind = if (typed.ty == .record and RC.userTypeOid(oid)) .composite else .builtin, .ty = typed.ty, .typmod = typed.typmod };
        }

        /// Whether user type `oid` is a composite or row type (not a domain
        /// or enum).
        fn compositeOid(context: *const Context, oid: u32) bool {
            if (!RC.userTypeOid(oid)) return false;
            const typed = routineValueType(context, oid, -1) orelse return true;
            return typed.composite();
        }

        /// A call argument for a domain or enum parameter: converted
        /// implicitly to the value type (an untyped literal read as it), then
        /// CoerceToDomain for a domain (B11 wave 6, domain-routines lane).
        fn userArgument(context: *const Context, id: u16, typed: *const routine_types.ValueType) Error!u16 {
            const identity = types.enumType(typed.ty) or typed.ty == .record or types.recordArray(typed.ty);
            const converted = try convert(context, id, typed.ty, if (identity) typed.typmod else -1, .implicit);
            if (typed.domain == 0) return converted;
            // A value of the domain itself needs no second check.
            if (context.node(converted).nominal == typed.domain) return converted;
            return domainCoercion(context, converted, typed);
        }

        /// CoerceToDomain of a bound value: a cast to the domain (or domain
        /// array type) `typed.domain` over it.
        fn domainCoercion(context: *const Context, id: u16, typed: *const routine_types.ValueType) Error!u16 {
            const user_types = compositeCatalog(context) orelse return error.UnsupportedStatement;
            const array = typed.kind == .domain_array;
            const oid = if (array) typed.domain - 1 else typed.domain;
            const index = user_types.byOid(.domain, oid, context.snapshot) orelse return error.UndefinedObject;
            const cast_id = try context.pool.add(.{ .kind = .cast, .a = id, .star = array });
            const n = context.node(cast_id);
            try setDomainCast(context, n, index);
            n.ty = n.cast_type;
            n.constant = false;
            castCollation(context, cast_id, id);
            try context.pool.raise(cast_id, id);
            return cast_id;
        }

        /// Binds an appended SQL body for call inlining: its parameters are
        /// frame variables, it sees no FROM item of the caller, its columns
        /// convert to the result columns and it is re-run per call (a
        /// correlated plan); a scalar call takes its first row. Returns a
        /// scalar_subquery node over the plan.
        fn bindInlineBody(context: *const Context, routine: *const RC.Routine, entry: InlineCall, from: bool) Error!u16 {
            var variables: RoutineVariables = .{};
            for (0..routine.arg_count) |input| {
                if (variables.count == variables.items.len) return error.ColumnCapacity;
                const typed = routineValueType(context, routine.arg_oids[input], routine.arg_typmods[input]) orelse return error.UndefinedFunction;
                variables.items[variables.count] = .{ .name = routine.arg_names[input], .ty = typed.ty, .typmod = typed.typmod, .domain = typed.domain };
                variables.count += 1;
            }
            variables.parameters = variables.count;
            variables.routine_name = routine.name;
            variables.node_low = entry.low;
            variables.node_high = entry.high;
            var inner = context.*;
            inner.variables = &variables;
            inner.table_function = none;
            const scope: Scope = .{};
            const plan_id = try bindPlan(&inner, entry.query, &scope, null, false);
            const plans = plansOf(context);
            const plan = &plans.items[plan_id];
            plan.correlated = true;
            // The result columns: OUT / TABLE parameters, else the return type.
            if (routine.out_count == 0 and compositeOid(context, routine.return_oid)) {
                // A composite result in FROM (records lane): one record
                // column (spread by the scan), or one column per field.
                if (plan.count == 1 and plan.tys[0] == .record) {
                    if (plan.typmods[0] > 0 and plan.typmods[0] != @as(i64, routine.return_oid)) return error.InvalidFunctionDefinition;
                } else {
                    var fields = rowFields(context, routine.return_oid) orelse return error.UndefinedObject;
                    var column: usize = 0;
                    while (fields.next()) |field| : (column += 1) {
                        if (column == plan.count) return error.InvalidFunctionDefinition;
                        const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                        try inlineColumn(context, plan_id, column, typed.ty, typed.typmod);
                    }
                    if (column != plan.count) return error.InvalidFunctionDefinition;
                }
                if (!from) plan.limit = @min(plan.limit, 1);
                return context.pool.add(.{ .kind = .scalar_subquery, .integer = plan_id, .ty = plan.tys[0], .typmod = plan.typmods[0], .constant = false });
            }
            const wanted: usize = if (routine.out_count != 0) routine.out_count else 1;
            if (plan.count != wanted) return error.InvalidFunctionDefinition;
            for (0..wanted) |column| {
                const oid = if (routine.out_count != 0) routine.out_oids[column] else routine.return_oid;
                const typed = routineValueType(context, oid, if (routine.out_count != 0) routine.out_typmods[column] else routine.return_typmod) orelse return error.UnsupportedStatement;
                try inlineColumn(context, plan_id, column, typed.ty, typed.typmod);
                // A domain result passes the domain's constraints (domain-routines lane).
                if (typed.domain != 0) {
                    const result_plan = &plansOf(context).items[plan_id];
                    result_plan.targets[column] = try domainCoercion(context, result_plan.targets[column], &typed);
                }
            }
            if (!from) plan.limit = @min(plan.limit, 1);
            return context.pool.add(.{ .kind = .scalar_subquery, .integer = plan_id, .ty = plan.tys[0], .typmod = plan.typmods[0], .constant = false });
        }

        /// An inlined body's column `column` converted (by assignment) to a
        /// result column of type `target` (a record: of composite `typmod`).
        fn inlineColumn(context: *const Context, plan_id: u16, column: usize, target: ast.Type, typmod: i32) Error!void {
            const plan = &plansOf(context).items[plan_id];
            const ty = plan.tys[column];
            // An enum result (domain-routines lane): its own type, an
            // untyped literal read as its label.
            if (types.enumType(target)) {
                if (ty != target and ty != .unknown) return error.InvalidFunctionDefinition;
                if (ty == target and plan.typmods[column] == typmod) return;
                plan.targets[column] = try convert(context, plan.targets[column], target, typmod, .assignment);
                plan.tys[column] = target;
                plan.typmods[column] = typmod;
                return;
            }
            if (target == .record) {
                if (ty != .record and ty != .unknown) return error.InvalidFunctionDefinition;
                if (ty == .record and (typmod <= 0 or plan.typmods[column] == typmod)) return;
                plan.targets[column] = try convert(context, plan.targets[column], .record, typmod, .assignment);
                plan.tys[column] = .record;
                plan.typmods[column] = typmod;
                return;
            }
            if (ty != target and ty != .unknown and !value.castable(ty, target, .assignment) and !(value.integral(ty) and value.integral(target))) return error.InvalidFunctionDefinition;
            if (ty != target and ty != .unknown and !(value.integral(ty) and value.integral(target))) {
                plan.targets[column] = try convert(context, plan.targets[column], target, -1, .assignment);
                plan.tys[column] = target;
            } else try castColumn(context, plan_id, column, target);
        }

        fn namedArguments(context: *const Context, n: *const ast.Node) bool {
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                if (context.node(item).kind == .named_argument) return true;
            }
            return false;
        }

        /// A routine found through `path` is hidden by one with the same
        /// input types in an earlier namespace (or is outside the path).
        fn routineHidden(set: *const RC.Set, index: usize, path: []const u32, snap: storage.Snapshot) bool {
            const routine = &set.routines[index];
            const rank = std.mem.indexOfScalar(u32, path, routine.namespace) orelse return true;
            for (&set.routines) |*other| {
                if (!other.live or !other.stamp.visible(snap) or !types.same(other.name.slice(), routine.name.slice())) continue;
                if (std.mem.indexOfScalar(u32, path[0..rank], other.namespace) == null) continue;
                if (RC.sameArgs(other.args(), routine.args())) return true;
            }
            return false;
        }

        /// A column reference that names a routine variable: `name` (a
        /// parameter or PL/pgSQL variable), `routine.parameter`, or
        /// `new.column` / `old.column` in a trigger. PL/pgSQL rejects a name
        /// that is also a visible column (42702); SQL routines let the column
        /// win. Returns false when the name is not a variable.
        fn resolveVariable(context: *const Context, scope: *const Scope, variables: *const RoutineVariables, n: *ast.Node, wanted: V.Name, qualifier: ?V.Name) Error!bool {
            if (!variables.covers(context.pool, n)) return false;
            if (qualifier) |q| {
                const record: u8 = if (types.same(q.slice(), "new")) 1 else if (types.same(q.slice(), "old")) 2 else 0;
                if (record != 0) if (variables.record_table) |table| {
                    if (relationNamed(scope, q.slice())) return false;
                    for (table.columns[0..table.column_count], 0..) |*column, index| {
                        if (!types.same(column.name.slice(), wanted.slice())) continue;
                        bindVariableNode(n, record, 0, @intCast(index), types.typeOfData(column.data_type), column.typmod);
                        return true;
                    }
                    return error.ColumnNotFound;
                };
                if (variables.routine_name.len != 0 and types.same(q.slice(), variables.routine_name.slice())) {
                    if (relationNamed(scope, q.slice())) return false;
                    const index = variables.find(wanted.slice()) orelse return false;
                    if (index >= variables.parameters) return false;
                    const item = &variables.items[index];
                    bindVariableNode(n, 0, index, 0, item.ty, item.typmod);
                    variableNominal(context, n, item);
                    return true;
                }
                // `variable.field` of a composite variable (composite lane),
                // unless a FROM item has that name.
                if (variables.find(q.slice())) |index| {
                    const item = &variables.items[index];
                    if (item.ty != .record or relationNamed(scope, q.slice())) return false;
                    if (item.typmod <= 0 and item.shape == 0) return error.ObjectNotInPrerequisiteState;
                    const base = try context.pool.add(.{});
                    bindVariableNode(context.node(base), 0, index, 0, item.ty, item.typmod);
                    const field = (try recordField(context, scope, base, wanted.slice(), 0)) orelse return error.ColumnNotFound;
                    const name = n.name;
                    n.* = .{ .kind = .field_select, .a = base, .name = name, .integer = @intCast(field.index), .ty = field.ty, .typmod = field.typmod, .next = n.next };
                    try context.pool.raise(nodeIndex(context, n), base);
                    return true;
                }
                return false;
            }
            const index = variables.find(wanted.slice()) orelse return false;
            if (columnVisible(context, scope, wanted.slice())) {
                if (variables.conflict_error) return error.AmbiguousColumn;
                return false;
            }
            const item = &variables.items[index];
            bindVariableNode(n, 0, index, 0, item.ty, item.typmod);
            variableNominal(context, n, item);
            return true;
        }

        /// A domain-typed variable's values are named by the domain
        /// (pg_typeof; B11 wave 6, domain-routines lane).
        fn variableNominal(context: *const Context, n: *ast.Node, item: *const RoutineVariable) void {
            if (item.domain == 0) return;
            n.nominal = item.domain;
            n.nominal_array = domainArrayType(context, item.domain);
        }

        fn nodeIndex(context: *const Context, n: *const ast.Node) u16 {
            return @intCast((@intFromPtr(n) - @intFromPtr(&context.pool.nodes[0])) / @sizeOf(ast.Node));
        }

        fn bindVariableNode(n: *ast.Node, record: u8, index: usize, column: u16, ty: ast.Type, typmod: i32) void {
            n.kind = .function;
            n.func = .routine_param;
            n.relation = record;
            n.integer = @intCast(index);
            n.column = column;
            n.ty = ty;
            n.typmod = typmod;
            n.level = 0;
            n.constant = false;
            n.a = none;
            n.b = none;
            n.c = none;
        }

        fn relationNamed(scope: *const Scope, name: []const u8) bool {
            var current: ?*const Scope = scope;
            while (current) |s| : (current = s.parent) {
                for (s.rels[s.rel_first..s.rel_count]) |*rel| if (types.same(rel.name.slice(), name)) return true;
            }
            return false;
        }

        fn columnVisible(context: *const Context, scope: *const Scope, name: []const u8) bool {
            var current: ?*const Scope = scope;
            while (current) |s| : (current = s.parent) {
                for (s.rels[s.rel_first..s.rel_count]) |*rel| if (selectableColumn(context, rel, name, false) != null) return true;
                for (s.using[0..s.using_count]) |*entry| if (types.same(entry.name.slice(), name)) return true;
            }
            return false;
        }

        /// Binds a standalone routine expression (a PL/pgSQL expression or a
        /// SQL function's result expression) parsed into the pool: names
        /// resolve to `context.variables` only (no FROM item); subqueries
        /// need `context.plans`. With `target` the value is converted like
        /// an assignment to it (PL/pgSQL assignment, RETURN, conditions).
        /// A domain CHECK expression over VALUE (context.domain_value;
        /// domains lane, B11 wave 6), bound like a table CHECK: boolean
        /// (42804), no subquery (0A000), aggregate (42803), window
        /// function (42P20) or column (42703).
        /// `low`: the first pool node of the parsed expression.
        pub fn bindDomainCheck(context: *const Context, id: u16, low: usize) Error!u16 {
            var sub = context.*;
            sub.column_reads = null;
            try generatedSubqueries(&sub, id);
            const scope: Scope = .{};
            try typeExpr(&sub, &scope, id);
            for (context.pool.nodes[low..context.pool.len]) |*n| {
                if (n.kind == .aggregate) return error.GroupingError;
                if (n.kind == .function and n.window != none) return error.WindowingError;
            }
            try booleanArgument(&sub, id);
            return id;
        }

        /// A domain DEFAULT expression assigned to the domain's value type
        /// (`column`): no subquery (0A000) or column reference (42703).
        pub fn bindDomainDefault(context: *const Context, id: u16, column: *const V.Column) Error!u16 {
            var sub = context.*;
            sub.column_reads = null;
            try generatedSubqueries(&sub, id);
            const scope: Scope = .{};
            try typeExpr(&sub, &scope, id);
            const n = context.node(id);
            if (n.kind == .aggregate) return error.GroupingError;
            if (n.kind == .function and n.window != none) return error.WindowingError;
            return assignment(&sub, id, column);
        }

        pub fn bindRoutineExpression(context: *const Context, id: u16, target: ?*const V.Column) Error!u16 {
            const scope: Scope = .{};
            try typeExpr(context, &scope, id);
            const n = context.node(id);
            if (n.kind == .aggregate) return error.GroupingError;
            if (n.kind == .function and n.window != none) return error.WindowingError;
            const column = target orelse {
                if (n.ty == .unknown) try coerce(context, id, .text);
                return id;
            };
            const bound = try assignment(context, id, column);
            if (column.data_type == .boolean and context.node(bound).ty != .boolean) return error.TypeMismatch;
            return bound;
        }

        /// `schema.table.column` (B11 wave 5): the relation must be an
        /// unaliased table, view or system view of that schema, as
        /// PostgreSQL's scanNameSpaceForRelid (else 42P01).
        fn relationInSchema(context: *const Context, rel: *const Relation, schema: ast.Ident) bool {
            if (rel.aliased) return false;
            const name = toName(context, schema);
            if (rel.view) |view| return catalog.findView(name.slice(), @tagName(view)) == view;
            if (rel.namespace == 0) return false;
            const namespace = namespaceOf(context, name.slice()) catch return false;
            return namespace == rel.namespace;
        }

        fn resolveColumn(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            const wanted = toName(context, n.name);
            const qualifier: ?V.Name = if (n.qualifier.len != 0) toName(context, n.qualifier) else null;
            const schema = ast.columnSchema(n);
            // VALUE in a domain CHECK expression (domains lane).
            if (context.domain_value) |value_type| if (qualifier == null and schema == null and types.same(wanted.slice(), "value")) {
                bindVariableNode(n, 0, 0, 0, value_type.ty, value_type.typmod);
                n.nominal = value_type.nominal;
                return;
            };
            if (context.variables) |variables| if (schema == null) if (try resolveVariable(context, scope, variables, n, wanted, qualifier)) return;
            var current: ?*const Scope = scope;
            var level: u8 = 0;
            while (current) |s| {
                defer {
                    current = s.parent;
                    level += 1;
                }
                if (schema) |named| {
                    for (s.rels[s.rel_first..s.rel_count], s.rel_first..) |*rel, index| {
                        if (!types.same(rel.name.slice(), qualifier.?.slice()) or !relationInSchema(context, rel, named)) continue;
                        const column = selectableColumn(context, rel, wanted.slice(), true) orelse return error.ColumnNotFound;
                        try opaqueColumn(context, scope, rel, column);
                        return bindColumn(context, scope, n, s, level, index, column);
                    }
                    continue;
                }
                if (qualifier) |q| {
                    // A USING join alias names the join's merged columns
                    // only (F404): another column is 42703.
                    for (s.rels[s.rel_first..s.rel_count], s.rel_first..) |*rel, item| {
                        if (rel.using_alias.len == 0 or !types.same(toName(context, rel.using_alias).slice(), q.slice())) continue;
                        for (s.using[0..s.using_count]) |*entry| {
                            if (entry.item == item and types.same(entry.name.slice(), wanted.slice())) return bindUsing(context, scope, n, s, level, entry);
                        }
                        return missingColumn(context, scope, n);
                    }
                    for (s.rels[s.rel_first..s.rel_count], s.rel_first..) |*rel, index| {
                        if (!types.same(rel.name.slice(), q.slice())) continue;
                        const column = selectableColumn(context, rel, wanted.slice(), true) orelse return missingColumn(context, scope, n);
                        try opaqueColumn(context, scope, rel, column);
                        return bindColumn(context, scope, n, s, level, index, column);
                    }
                    continue;
                }
                var position = s.using_count;
                while (position != 0) {
                    position -= 1;
                    const entry = &s.using[position];
                    if (entry.right < s.rel_first) continue;
                    if (types.same(entry.name.slice(), wanted.slice())) return bindUsing(context, scope, n, s, level, entry);
                }
                var found: ?[2]usize = null;
                for (s.rels[s.rel_first..s.rel_count], s.rel_first..) |*rel, index| {
                    const column = selectableColumn(context, rel, wanted.slice(), false) orelse continue;
                    if (found != null) return failAt(context, error.AmbiguousColumn, identStart(n.name)).message("column reference \"{s}\" is ambiguous", .{wanted.slice()}).raise();
                    found = .{ index, column };
                }
                if (found) |hit| {
                    try opaqueColumn(context, scope, &s.rels[hit[0]], hit[1]);
                    return bindColumn(context, scope, n, s, level, hit[0], hit[1]);
                }
            }
            if (qualifier == null) if (try wholeRowReference(context, scope, n, wanted.slice())) return;
            if (qualifier) |q| return failAt(context, error.TableNotFound, identStart(n.qualifier)).message("missing FROM-clause entry for table \"{s}\"", .{q.slice()}).raise();
            return missingColumn(context, scope, n);
        }

        // ---- whole-row references (B11 wave 6, records lane) ---------------

        /// A name no column binds that names a FROM item: its whole row, as
        /// PostgreSQL's transformWholeRowRef (innermost query block first).
        fn wholeRowReference(context: *const Context, scope: *const Scope, n: *ast.Node, wanted: []const u8) Error!bool {
            var current: ?*const Scope = scope;
            var level: u8 = 0;
            while (current) |s| : ({
                current = s.parent;
                level += 1;
            }) {
                var found: ?usize = null;
                for (s.rels[s.rel_first..s.rel_count], s.rel_first..) |*rel, index| {
                    if (rel.using_alias.len != 0 or !types.same(rel.name.slice(), wanted)) continue;
                    if (found != null) return error.AmbiguousAlias;
                    found = index;
                }
                if (found) |index| {
                    try bindWholeRow(context, scope, n, s, level, index);
                    return true;
                }
            }
            return false;
        }

        /// `t.*` outside a select list's top level: the whole row of `t`.
        fn bindStarRow(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            const wanted = toName(context, n.qualifier);
            var current: ?*const Scope = scope;
            var level: u8 = 0;
            while (current) |s| : ({
                current = s.parent;
                level += 1;
            }) {
                for (s.rels[s.rel_first..s.rel_count], s.rel_first..) |*rel, index| {
                    if (!types.same(rel.name.slice(), wanted.slice())) continue;
                    return bindWholeRow(context, scope, n, s, level, index);
                }
            }
            return error.TableNotFound;
        }

        /// The row type of a FROM item's whole row: a table's (or a view's
        /// table entry's) row type, else an anonymous record.
        fn relationRowType(context: *const Context, rel: *const Relation) i32 {
            if (rel.row_type != 0) return @intCast(rel.row_type);
            const index = rel.table orelse return -1;
            const table = &context.tables[index];
            if (!row_types.hasRowType(table.relkind)) return -1;
            return @intCast(row_types.rowTypeOf(table.oid));
        }

        /// Rewrites `n` into a row constructor over every column of FROM
        /// item `index` (`level` query blocks up), typed as its row type.
        fn bindWholeRow(context: *const Context, scope: *const Scope, n: *ast.Node, owner: *const Scope, level: u8, index: usize) Error!void {
            const rel = &owner.rels[index];
            const id: u16 = @intCast((@intFromPtr(n) - @intFromPtr(&context.pool.nodes[0])) / @sizeOf(ast.Node));
            var head: u16 = none;
            var last: u16 = none;
            var count: usize = 0;
            for (0..relationWidth(context, rel)) |column| {
                const column_name = relationColumnName(context, rel, column);
                if (column_name.len != 0 and column_name[0] == 0) continue;
                try opaqueColumn(context, scope, rel, column);
                const item = try context.pool.add(.{ .kind = .column });
                bindColumn(context, scope, context.node(item), owner, level, index, column);
                try deriveCollation(context, item);
                if (context.node(item).ty == .record and context.node(item).typmod <= 0) return error.UnsupportedStatement;
                if (last == none) head = item else context.node(last).next = item;
                last = item;
                try context.pool.raise(id, item);
                count += 1;
                if (count > record_module.max_fields) return error.ColumnCapacity;
            }
            const node = context.node(id);
            node.kind = .row_constructor;
            node.a = none;
            node.b = head;
            node.star = true;
            node.ty = .record;
            node.typmod = relationRowType(context, rel);
            node.constant = false;
            node.collation = collation.none_oid;
        }

        /// SEARCH sequence and CYCLE path columns are record / record[]
        /// values (T133); their keys, the parent link and the row handle
        /// stay hidden. PostgreSQL binds the recursive term with the SEARCH
        /// / CYCLE columns already added, so a reference there to a WITH
        /// column named like one of them is ambiguous (42702).
        fn opaqueColumn(context: *const Context, scope: *const Scope, rel: *const Relation, column: usize) Error!void {
            _ = scope;
            if (rel.cte == no_cte) return;
            const def = &plansOf(context).ctes[rel.cte];
            if (def.extras_pending) for (def.extras[0..def.extra_count]) |*extra| {
                if (types.same(extra.slice(), relationColumnName(context, rel, column))) return error.AmbiguousColumn;
            };
            if (!def.search and !def.cycle) return;
            if (column == def.self_column or column == def.link_column or column == def.ord_key_column or column == def.path_key_column) return error.UnsupportedStatement;
        }

        /// ORDER BY / DISTINCT ON a SEARCH sequence or CYCLE path column read
        /// straight from its CTE sorts by the order-preserving key:
        /// PostgreSQL compares the records field by field, which their text
        /// does not. A path without a key (a cycle column type without one)
        /// is 0A000, as is ordering grouped or DISTINCT output by one. `id`
        /// is a bound column node; it is retargeted.
        fn searchKey(context: *const Context, scope: *const Scope, p: *const Plan, id: u16) Error!void {
            const n = context.node(id);
            if (n.kind != .column) return;
            var owner: *const Scope = scope;
            var level = n.level;
            while (level != 0) : (level -= 1) owner = owner.parent orelse return;
            if (n.relation >= owner.rel_count) return;
            const rel = &owner.rels[n.relation];
            if (rel.cte == no_cte) return;
            const def = &plansOf(context).ctes[rel.cte];
            const keyed = (def.search and n.column == def.ord_column) or (def.cycle and n.column == def.path_column);
            // Grouped or DISTINCT output has no key column to sort by.
            if (keyed and (p.grouped or p.distinct != .none or p.key_count != 0 or p.agg_count != 0 or p.having != none or p.grouping_sets != none)) return error.UnsupportedStatement;
            if (def.search and n.column == def.ord_column) {
                n.column = @intCast(def.ord_key_column);
                n.ty = .text;
            } else if (def.cycle and n.column == def.path_column) {
                if (!def.path_keyable) return error.UnsupportedStatement;
                def.path_key_used = true;
                n.column = @intCast(def.path_key_column);
                n.ty = .text;
            }
        }

        /// `(a, b) IN (SELECT x, y ...)`, `= ANY` and `<> ALL` (B11 wave
        /// 5): each field compares with its own output column, typed like
        /// a one-column IN; `column` keeps the field count. The subquery
        /// width must match (42601). Ordering operators stay 0A000.
        fn typeRowInSubquery(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            const plans = context.plans orelse return error.UnsupportedStatement;
            if (n.op != .eq) return error.UnsupportedStatement;
            try bindRowFields(context, scope, n.a);
            const plan_id = try bindPlan(context, @intCast(n.integer), scope, scope.ctes, false);
            n.integer = plan_id;
            var fields: usize = 0;
            var item = context.node(n.a).b;
            while (item != none) : (item = context.node(item).next) fields += 1;
            if (fields == 0 or fields != plans.items[plan_id].count) return error.Syntax;
            var previous: u16 = none;
            var field = context.node(n.a).b;
            var column: usize = 0;
            while (field != none) : (column += 1) {
                const next = context.node(field).next;
                if (plans.items[plan_id].tys[column] == .unknown) try castColumn(context, plan_id, column, .text);
                const left = context.node(field).ty;
                const right = plans.items[plan_id].tys[column];
                if (left == .json or right == .json) return error.UndefinedFunction;
                var bound = field;
                if (left == .unknown) {
                    try coerce(context, field, right);
                } else if (left != right and !(value.integral(left) and value.integral(right))) {
                    const target = value.comparisonType(left, right) orelse return error.UndefinedFunction;
                    context.node(field).next = none;
                    bound = try convert(context, field, target, -1, .implicit);
                    context.node(bound).next = next;
                    try castColumn(context, plan_id, column, target);
                }
                if (previous == none) context.node(n.a).b = bound else context.node(previous).next = bound;
                try context.pool.raise(n.a, bound);
                previous = bound;
                field = next;
            }
            n.column = @intCast(fields);
            n.ty = .boolean;
            n.constant = false;
        }

        fn typeSubquery(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            const plans = context.plans orelse return error.UnsupportedStatement;
            if (n.kind == .in_subquery and context.node(n.a).kind == .row_constructor) return typeRowInSubquery(context, scope, n);
            if (n.kind == .in_subquery) try typeExpr(context, scope, n.a);
            plans.sublink_depth += 1;
            const bound = bindPlan(context, @intCast(n.integer), scope, scope.ctes, false);
            plans.sublink_depth -= 1;
            const plan_id = try bound;
            n.integer = plan_id;
            const plan = &plans.items[plan_id];
            if (n.kind != .exists_subquery and plan.count != 1) return error.Syntax;
            switch (n.kind) {
                .scalar_subquery => {
                    if (n.func == .array_subquery) {
                        if (plan.tys[0] == .unknown) try castColumn(context, plan_id, 0, .text);
                        n.ty = if (types.isArray(plan.tys[0])) plan.tys[0] else types.arrayType(plan.tys[0]) orelse return if (plan.tys[0] == .record) error.UnsupportedStatement else error.UndefinedObject;
                    } else {
                        n.ty = plan.tys[0];
                        n.typmod = plan.typmods[0];
                    }
                    // The subquery's output column collation, implicit.
                    if (!n.collate_clause) {
                        n.collation = planColumnCollation(context, plan, 0, plan.tys[0]);
                        n.collation_state = .implicit;
                        if (n.collation == collation.none_oid) {
                            n.collation_state = .none;
                            if (collation.collatable(n.ty)) n.collation = collation.no_collation;
                        }
                    }
                },
                .exists_subquery => n.ty = .boolean,
                .in_subquery => {
                    const left = context.node(n.a).ty;
                    const right = plan.tys[0];
                    if (left == .json or right == .json) return error.UndefinedFunction;
                    if (left == .unknown) {
                        try coerce(context, n.a, right);
                    } else if (left != right and !(value.integral(left) and value.integral(right))) {
                        const target = value.comparisonType(left, right) orelse return error.UndefinedFunction;
                        n.a = try convert(context, n.a, target, -1, .implicit);
                        try castColumn(context, plan_id, 0, target);
                    }
                    n.ty = .boolean;
                },
                else => unreachable,
            }
            n.constant = false;
        }

        /// A FROM name of the firing trigger's own statement that is one of
        /// its REFERENCING transition tables (after CTE names, before
        /// relations, as PostgreSQL's ephemeral named relations).
        fn transitionOf(context: *const Context, item: *const Ast.FromItem) ?u64 {
            const variables = context.variables orelse return null;
            if (item.schema != null or (variables.transition_old.len == 0 and variables.transition_new.len == 0)) return null;
            if (context.stored_source_start != 0 and item.name.span.start >= context.stored_source_start) return null;
            const name = toName(context, item.name);
            if (variables.transition_old.len != 0 and types.same(name.slice(), variables.transition_old.slice())) return variables.transition * 2 + 1;
            if (variables.transition_new.len != 0 and types.same(name.slice(), variables.transition_new.slice())) return variables.transition * 2;
            return null;
        }

        /// A transition table's rows: the trigger table's columns.
        fn bindTransition(context: *const Context, code: u64) Error!u16 {
            const table = context.variables.?.transition_table orelse return error.TableNotFound;
            const plans = plansOf(context);
            const id = try plans.add();
            const p = &plans.items[id];
            if (table.column_count > p.names.len) return error.ColumnCapacity;
            p.series = .transition;
            p.function = try context.pool.add(.{ .kind = .int_literal, .integer = @intCast(code), .ty = .int8, .constant = true });
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                const ty = types.typeOfData(column.data_type);
                p.targets[index] = try context.pool.add(.{ .kind = .null_literal, .ty = ty, .constant = true });
                p.tys[index] = ty;
                p.typmods[index] = column.typmod;
                p.names[index] = column.name;
            }
            p.count = table.column_count;
            p.width = p.count;
            return id;
        }

        /// A transition table cannot be modified (0A000, PostgreSQL's
        /// "cannot be the target of a modifying statement").
        fn notTransition(context: *const Context, schema: ?ast.Ident, name: ast.Ident) Error!void {
            const variables = context.variables orelse return;
            if (schema != null) return;
            const wanted = toName(context, name);
            if ((variables.transition_old.len != 0 and types.same(wanted.slice(), variables.transition_old.slice())) or
                (variables.transition_new.len != 0 and types.same(wanted.slice(), variables.transition_new.slice()))) return error.UnsupportedStatement;
        }

        /// checkWellFormedRecursionWalker: a WITH RECURSIVE query refers to
        /// itself once, in its recursive term, outside sublinks and outside
        /// the nullable side of an outer join (42P19).
        fn recursiveReference(context: *const Context, q: *const Ast.Select, index: usize, cte: u8) Error!void {
            const plans = plansOf(context);
            const def = &plans.ctes[cte];
            const name = def.name.slice();
            switch (def.binding) {
                .none => return,
                .non_recursive => return fail(context, error.InvalidRecursion).message("recursive reference to query \"{s}\" must not appear within its non-recursive term", .{name}).raise(),
                .malformed => return fail(context, error.InvalidRecursion).message("recursive query \"{s}\" does not have the form non-recursive-term UNION [ALL] recursive-term", .{name}).raise(),
                .recursive => {},
            }
            if (plans.sublink_depth > def.sublink_base) return fail(context, error.InvalidRecursion).message("recursive reference to query \"{s}\" must not appear within a subquery", .{name}).raise();
            def.term_references += 1;
            if (def.term_references > 1) return fail(context, error.InvalidRecursion).message("recursive reference to query \"{s}\" must not appear more than once", .{name}).raise();
            // The nullable side of an outer join: this item LEFT / FULL
            // joined, or a later item RIGHT / FULL joined to it.
            var nullable = q.items[index].join == .left or q.items[index].join == .full;
            for (q.items[index + 1 .. q.item_count]) |*later| nullable = nullable or later.join == .right or later.join == .full;
            if (nullable) return fail(context, error.InvalidRecursion).message("recursive reference to query \"{s}\" must not appear within an outer join", .{name}).raise();
        }

        fn lookupCte(context: *const Context, env: ?*const CteEnv, ident: ast.Ident) ?u8 {
            const wanted = toName(context, ident);
            const plans = plansOf(context);
            var current = env;
            while (current) |e| : (current = e.parent) {
                var index = e.count;
                while (index != 0) {
                    index -= 1;
                    if (types.same(plans.ctes[e.ids[index]].name.slice(), wanted.slice())) return e.ids[index];
                }
            }
            return null;
        }

        /// Casts output column `column` of a plan (both branches of a set
        /// operation) to `target`.
        fn castColumn(context: *const Context, plan_id: u16, column: usize, target: ast.Type) Error!void {
            const p = &plansOf(context).items[plan_id];
            if (p.tys[column] == target) return;
            if (p.set_op != .none) {
                try castColumn(context, p.left, column, target);
                try castColumn(context, p.right, column, target);
            } else {
                const id = p.targets[column];
                const ty = context.node(id).ty;
                if (ty == .unknown) {
                    try coerce(context, id, target);
                } else if (!(value.integral(ty) and value.integral(target))) {
                    p.targets[column] = try convert(context, id, target, -1, .implicit);
                }
            }
            p.tys[column] = target;
            p.typmods[column] = -1;
        }

        /// Untyped output columns (literals in set-operation branches) become text.
        fn resolveUnknown(context: *const Context, plan_id: u16) Error!void {
            const p = &plansOf(context).items[plan_id];
            for (0..p.count) |column| if (p.tys[column] == .unknown) try castColumn(context, plan_id, column, .text);
        }

        fn bindPlan(context: *const Context, query_index: u16, parent: ?*const Scope, env: ?*const CteEnv, branch: bool) Error!u16 {
            const q = &context.pool.queries[query_index];
            if (q.lock.strength != .none) return error.UnsupportedStatement;
            var local: CteEnv = .{ .parent = env };
            var visible = env;
            if (q.cte_count != 0) {
                for (q.ctes[0..q.cte_count]) |*cte| try bindCte(context, q, cte, parent, &local);
                visible = &local;
            }
            if (q.values != none) return bindValuesBlock(context, q, parent, visible);
            if (q.set_op != .none) {
                const id = try bindSetOp(context, q, parent, visible);
                if (!branch) try resolveUnknown(context, id);
                return id;
            }
            return bindCore(context, q, parent, visible, branch);
        }

        /// `columnN`, PostgreSQL's VALUES output column name.
        fn valuesName(number: usize) Error!V.Name {
            var digits: [20]u8 = undefined;
            var used: usize = 0;
            var rest = number;
            while (true) {
                digits[used] = @intCast('0' + rest % 10);
                used += 1;
                rest /= 10;
                if (rest == 0) break;
            }
            var name: V.Name = .{};
            const prefix = "column";
            if (prefix.len + used > name.bytes.len) return error.NameCapacity;
            @memcpy(name.bytes[0..prefix.len], prefix);
            for (0..used) |index| name.bytes[prefix.len + index] = digits[used - 1 - index];
            name.len = prefix.len + used;
            return name;
        }

        /// A VALUES block (PostgreSQL transformValuesClause): every column
        /// takes the common type of its items (text when all are untyped)
        /// and is named columnN. Items may be correlated; aggregates and
        /// window calls are not allowed (42803 / 42P20). ORDER BY names
        /// output columns or positions.
        fn bindValuesBlock(context: *const Context, q: *const Ast.Select, parent: ?*const Scope, env: ?*const CteEnv) Error!u16 {
            const plans = plansOf(context);
            const id = try plans.add();
            var scope: Scope = .{ .parent = parent, .plan = id, .ctes = env };
            const width = q.count;
            var targets: [config.columns]ast.Type = @splat(.unknown);
            var typmods: [config.columns]i32 = @splat(-1);
            var row = q.values;
            var first = true;
            while (row != none) : (row = context.node(row).next) {
                var item = context.node(row).b;
                var column: usize = 0;
                while (item != none) : (item = context.node(item).next) {
                    try typeExpr(context, &scope, item);
                    const ty = context.node(item).ty;
                    try unifyInto(&targets[column], ty);
                    const typmod = outputTypmod(context, item);
                    if (first) typmods[column] = typmod else if (typmods[column] != typmod) typmods[column] = -1;
                    column += 1;
                }
                first = false;
            }
            const p = &plans.items[id];
            p.values = q.values;
            // Rows live in `values`; only targets[0] names an item. The other
            // target slots must not stay undefined, because planned-expression
            // validation walks targets[0..width].
            @memset(p.targets[0..width], none);
            row = q.values;
            while (row != none) : (row = context.node(row).next) {
                var previous: u16 = none;
                var item = context.node(row).b;
                var column: usize = 0;
                while (item != none) {
                    const next = context.node(item).next;
                    if (targets[column] == .unknown) targets[column] = .text;
                    const target = targets[column];
                    const ty = context.node(item).ty;
                    var converted = item;
                    if (ty == .unknown) {
                        try coerce(context, item, target);
                        typmods[column] = -1;
                    } else if (ty != target) {
                        typmods[column] = -1;
                        if (!(value.integral(ty) and value.integral(target))) converted = try convert(context, item, target, -1, .implicit);
                    }
                    context.node(converted).next = next;
                    if (previous == none) context.node(row).b = converted else context.node(previous).next = converted;
                    if (column == 0) p.targets[0] = converted;
                    previous = converted;
                    item = next;
                    column += 1;
                }
            }
            p.count = width;
            p.width = width;
            for (0..width) |column| {
                p.names[column] = try valuesName(column + 1);
                p.tys[column] = targets[column];
                p.typmods[column] = typmods[column];
            }
            // Column collations: every row's item merges (a conflict leaves
            // the column without one; B11 wave 6).
            var merged: [config.columns]collation.Merge = @splat(.{});
            row = q.values;
            while (row != none) : (row = context.node(row).next) {
                var item = context.node(row).b;
                var column: usize = 0;
                while (item != none and column < width) : (item = context.node(item).next) {
                    const n = context.node(item);
                    if (collation.collatable(n.ty)) try merged[column].add(n.collation, n.collation_state);
                    column += 1;
                }
            }
            for (0..width) |column| {
                if (!collation.collatable(p.tys[column])) continue;
                p.collations[column] = switch (merged[column].state) {
                    .conflict => collation.none_oid,
                    .implicit, .explicit => merged[column].oid,
                    else => collation.typeCollation(p.tys[column]),
                };
            }
            for (q.order[0..q.order_count]) |*key| {
                const n = context.node(key.expr);
                var column: ?usize = null;
                if (n.kind == .int_literal) {
                    if (n.integer < 1 or n.integer > width) return error.InvalidColumnReference;
                    column = @intCast(n.integer - 1);
                } else if (n.kind == .column and n.qualifier.len == 0 and !n.star) {
                    const wanted = toName(context, n.name);
                    for (p.names[0..width], 0..) |*name, index| if (types.same(name.slice(), wanted.slice())) {
                        column = index;
                        break;
                    };
                    if (column == null) return error.ColumnNotFound;
                }
                const index = column orelse return error.UnsupportedStatement;
                try orderableType(p.tys[index]);
                // A column whose rows' collations conflict has none: sorting
                // it is 42P22 (B11 wave 6).
                if (collation.collatable(p.tys[index]) and p.collations[index] == collation.none_oid) return error.IndeterminateCollation;
                p.order[p.order_count] = .{ .column = @intCast(index), .descending = key.descending, .nulls_first = nullsFirst(key) };
                p.order_count += 1;
            }
            try checkCounts(q, p);
            try bindCounts(context, &scope, q, p);
            bindTies(q, p, p.order[0..p.order_count]);
            return id;
        }

        fn applyAliases(context: *const Context, plan_id: u16, cte: *const Ast.Cte) Error!void {
            if (cte.column_count == 0) return;
            const p = &plansOf(context).items[plan_id];
            if (cte.column_count > p.count) return error.InvalidColumnReference;
            for (cte.columns[0..cte.column_count], 0..) |ident, index| p.names[index] = toName(context, ident);
        }

        /// Binds one WITH entry. A WITH RECURSIVE body of the form
        /// `non-recursive UNION [ALL] recursive` that references itself is
        /// iterated to a fixpoint by the executor.
        fn bindCte(context: *const Context, q: *const Ast.Select, cte: *const Ast.Cte, parent: ?*const Scope, local: *CteEnv) Error!void {
            const plans = plansOf(context);
            if (plans.cte_len == config.ctes) return error.StatementTooComplex;
            const name = toName(context, cte.name);
            for (local.ids[0..local.count]) |other| if (types.same(plans.ctes[other].name.slice(), name.slice())) return error.Syntax;
            const id: u8 = @intCast(plans.cte_len);
            plans.cte_len += 1;
            plans.ctes[id] = .{ .name = name };
            if (cte.dml != .none) {
                if (cte.search.present or cte.cycle.present) return error.Syntax;
                try bindModifyingCte(context, cte, id);
                local.ids[local.count] = id;
                local.count += 1;
                return;
            }
            const body = &context.pool.queries[cte.query];
            if (q.recursive and body.set_op == .@"union" and body.cte_count == 0) {
                if (body.order_count != 0 or body.limit != 0xffffffffffffffff or body.offset != 0) return error.UnsupportedStatement;
                const plan_id = try plans.add();
                // The non-recursive term sees the query only to reject a
                // reference to it (42P19).
                var self_env = local.*;
                self_env.ids[self_env.count] = id;
                self_env.count += 1;
                plans.ctes[id].binding = .non_recursive;
                const left = try bindPlan(context, body.left, parent, &self_env, true);
                plans.ctes[id].binding = .none;
                try resolveUnknown(context, left);
                const l = &plans.items[left];
                const p = &plans.items[plan_id];
                p.set_op = .@"union";
                p.set_all = body.set_all;
                p.left = left;
                p.count = l.count;
                p.width = l.count;
                for (0..l.count) |column| {
                    p.names[column] = l.names[column];
                    p.tys[column] = l.tys[column];
                    p.typmods[column] = l.typmods[column];
                    p.collations[column] = planColumnCollation(context, l, column, l.tys[column]);
                }
                try applyAliases(context, plan_id, cte);
                plans.ctes[id].plan = plan_id;
                plans.ctes[id].recursive = true;
                var with_self = local.*;
                with_self.ids[with_self.count] = id;
                with_self.count += 1;
                // The SEARCH / CYCLE names exist while the recursive term
                // binds (T133, B11 wave 5 proc-tx).
                {
                    const def = &plans.ctes[id];
                    def.extra_count = 0;
                    if (cte.search.present) def.extras[def.extra_count] = toName(context, cte.search.set);
                    if (cte.search.present) def.extra_count += 1;
                    if (cte.cycle.present) {
                        def.extras[def.extra_count] = toName(context, cte.cycle.mark);
                        def.extras[def.extra_count + 1] = toName(context, cte.cycle.path);
                        def.extra_count += 2;
                    }
                    def.extras_pending = def.extra_count != 0;
                }
                plans.ctes[id].binding = .recursive;
                plans.ctes[id].sublink_base = plans.sublink_depth;
                plans.ctes[id].term_references = 0;
                const right = try bindPlan(context, body.right, parent, &with_self, true);
                plans.ctes[id].binding = .none;
                // parseCheckAggregates: no aggregate in the recursive term.
                if (plans.ctes[id].term_references != 0 and plans.items[right].agg_count != 0)
                    return fail(context, error.InvalidRecursion).message("aggregate functions are not allowed in a recursive query's recursive term", .{}).raise();
                plans.ctes[id].extras_pending = false;
                const r = &plans.items[right];
                if (r.count != p.count) return error.Syntax;
                p.right = right;
                for (0..p.count) |column| {
                    const rt = r.tys[column];
                    const lt = p.tys[column];
                    if (rt == lt or (value.integral(rt) and value.integral(lt))) continue;
                    if (rt != .unknown and !value.castable(rt, lt, .implicit)) return error.TypeMismatch;
                    try castColumn(context, right, column, lt);
                }
                p.correlated = l.correlated or r.correlated;
                if (!plans.ctes[id].referenced) plans.ctes[id].recursive = false;
                if (cte.search.present or cte.cycle.present) {
                    // PostgreSQL: WITH query is not recursive (42601).
                    if (!plans.ctes[id].recursive) return error.Syntax;
                    try bindSearchCycle(context, cte, id, plan_id);
                }
            } else {
                if (cte.search.present or cte.cycle.present) return error.Syntax;
                // A WITH RECURSIVE query that is not `a UNION [ALL] b` must
                // not refer to itself (42P19, checkWellFormedRecursion).
                const malformed = q.recursive and body.set_op != .@"union";
                var self_env = local.*;
                if (malformed) {
                    self_env.ids[self_env.count] = id;
                    self_env.count += 1;
                    plans.ctes[id].binding = .malformed;
                }
                const plan_id = try bindPlan(context, cte.query, parent, if (malformed) &self_env else local, false);
                plans.ctes[id].binding = .none;
                try applyAliases(context, plan_id, cte);
                plans.ctes[id].plan = plan_id;
            }
            local.ids[local.count] = id;
            local.count += 1;
        }

        /// A data-modifying WITH entry (B11): its INSERT / UPDATE / DELETE is
        /// parsed again from its offset and bound like the statement; the
        /// CTE reads its RETURNING rows, which the Database captures when it
        /// runs every entry once, before the main query, under the same
        /// snapshot (Database.modifyingCtes). Reading an entry without
        /// RETURNING is 0A000.
        fn bindModifyingCte(context: *const Context, cte: *const Ast.Cte, id: u8) Error!void {
            const plans = plansOf(context);
            if (plans.dml_len == config.ctes) return error.StatementTooComplex;
            const statement = try P.parseNestedWithDialect(context.source, cte.dml_start, context.pool, context.dialect);
            var nested = context.*;
            nested.nested_dml = true;
            var bound: Bound = undefined;
            try bindStatement(&nested, &statement, &bound);
            const k = plans.dml_len;
            plans.dml[k] = switch (bound) {
                .insert => |insert| .{ .insert = insert },
                .update => |update| .{ .update = update },
                .delete => |delete| .{ .delete = delete },
                else => return error.UnsupportedStatement,
            };
            plans.dml_len += 1;
            const returning: *const Returning = switch (plans.dml[k]) {
                .insert => |*insert| &insert.returning,
                .update => |*update| &update.returning,
                .delete => |*delete| &delete.returning,
            };
            const plan_id = try plans.add();
            const p = &plans.items[plan_id];
            p.dml = @intCast(k);
            for (0..returning.count) |column| {
                const ty = types.typeOfData(returning.types[column]);
                p.targets[column] = try context.pool.add(.{ .kind = .null_literal, .ty = ty, .constant = true });
                p.names[column] = returning.names[column];
                p.tys[column] = ty;
                p.typmods[column] = returning.typmods[column];
            }
            p.count = returning.count;
            p.width = p.count;
            try applyAliases(context, plan_id, cte);
            plans.ctes[id].plan = plan_id;
            plans.ctes[id].dml = @intCast(k);
            plans.ctes[id].returning = returning.count != 0;
        }

        /// The output column of `p` named by `node` (a name-only column node).
        fn listedColumn(context: *const Context, p: *const Plan, count: usize, node: u16) Error!u16 {
            const wanted = toName(context, context.node(node).name);
            for (p.names[0..count], 0..) |*name, index| if (types.same(name.slice(), wanted.slice())) return @intCast(index);
            // PostgreSQL: search/cycle column not in WITH query column list.
            return error.Syntax;
        }

        fn searchListed(context: *const Context, p: *const Plan, count: usize, head: u16, out: *[config.columns]u16, used: *usize) Error!void {
            var node = head;
            while (node != none) : (node = context.node(node).next) {
                const column = try listedColumn(context, p, count, node);
                for (out[0..used.*]) |other| if (other == column) return error.DuplicateColumn;
                if (used.* == config.columns) return error.ColumnCapacity;
                out[used.*] = column;
                used.* += 1;
            }
        }

        fn appendColumn(context: *const Context, p: *Plan, target: u16, name: V.Name, ty: ast.Type) Error!void {
            if (p.count == config.columns) return error.ColumnCapacity;
            p.targets[p.count] = target;
            p.names[p.count] = name;
            p.tys[p.count] = ty;
            p.typmods[p.count] = -1;
            p.count += 1;
            p.width = p.count;
            _ = context;
        }

        /// SEARCH / CYCLE (PostgreSQL rewriteSearchAndCycle, B11). The CTE
        /// rows gain [sequence] [mark, path] and a hidden self handle; the
        /// non-recursive term emits placeholders, the recursive term emits
        /// placeholders plus its working-table row's handle as the path
        /// link. The executor fills sequence keys and cycle marks and never
        /// expands a cycle-marked row. Names must be distinct from the CTE
        /// columns and each other (42601); listed columns must exist (42601)
        /// once (42701); TO / DEFAULT need a common type (42804). Both terms
        /// must be plain SELECTs; the recursive one reads the CTE once
        /// without grouping, DISTINCT, ORDER BY or windows (0A000).
        fn bindSearchCycle(context: *const Context, cte: *const Ast.Cte, id: u8, plan_id: u16) Error!void {
            const plans = plansOf(context);
            const def = &plans.ctes[id];
            const p = &plans.items[plan_id];
            const user = p.count;
            def.user_columns = user;
            var names: [3]V.Name = undefined;
            var name_count: usize = 0;
            if (cte.search.present) {
                try searchListed(context, p, user, cte.search.columns, &def.search_columns, &def.search_count);
                for (def.search_columns[0..def.search_count]) |column| if (!searchKeyType(p.tys[column])) return error.UnsupportedStatement;
                names[name_count] = toName(context, cte.search.set);
                name_count += 1;
                def.search = true;
                def.breadth = cte.search.breadth;
            }
            var mark_ty: ast.Type = .boolean;
            if (cte.cycle.present) {
                try searchListed(context, p, user, cte.cycle.columns, &def.cycle_columns, &def.cycle_count);
                for (def.cycle_columns[0..def.cycle_count]) |column| if (p.tys[column] == .json) return error.UndefinedFunction;
                names[name_count] = toName(context, cte.cycle.mark);
                names[name_count + 1] = toName(context, cte.cycle.path);
                name_count += 2;
                def.cycle = true;
                if (cte.cycle.mark_value != none) {
                    const marks = [2]u16{ cte.cycle.mark_value, cte.cycle.mark_default };
                    var scope: Scope = .{};
                    var common: ast.Type = .unknown;
                    for (marks) |mark| {
                        try typeExpr(context, &scope, mark);
                        // PostgreSQL: CYCLE types %s and %s cannot be matched.
                        try unifyInto(&common, context.node(mark).ty);
                    }
                    if (common == .unknown) common = .text;
                    for (marks) |mark| if (context.node(mark).ty == .unknown) try coerce(context, mark, common);
                    for (marks, 0..) |mark, index| {
                        const typed = if (context.node(mark).ty != common and !(value.integral(context.node(mark).ty) and value.integral(common))) try convert(context, mark, common, -1, .implicit) else mark;
                        const cell = try generatedValue(context, typed);
                        if (index == 0) def.mark_value = cell else def.mark_default = cell;
                    }
                    mark_ty = common;
                } else {
                    def.mark_value = .{ .boolean = true };
                    def.mark_default = .{ .boolean = false };
                }
            }
            for (names[0..name_count], 0..) |*name, index| {
                for (p.names[0..user]) |*column| if (types.same(column.slice(), name.slice())) return error.Syntax;
                for (names[0..index]) |*other| if (types.same(other.slice(), name.slice())) return error.Syntax;
            }
            const left = &plans.items[p.left];
            const right = &plans.items[p.right];
            if (left.set_op != .none or left.values != none or left.function != none or left.window_count != 0 or left.width != left.count) return error.UnsupportedStatement;
            if (right.set_op != .none or right.grouped or right.distinct != .none or right.order_count != 0 or right.window_count != 0 or right.width != right.count or right.general_join) return error.UnsupportedStatement;
            var reference: ?usize = null;
            for (right.sources[0..right.source_count], 0..) |source, index| if (source.cte == id) {
                if (reference != null) return error.UnsupportedStatement;
                reference = index;
            };
            const working = reference orelse return error.UnsupportedStatement;
            // Final positions (PostgreSQL's): the user columns, [sequence]
            // [mark, path], then hidden: the sequence key, the path key, the
            // parent link and the row handle (T133, B11 wave 5 proc-tx).
            const Extra = struct { name: V.Name, ty: ast.Type };
            var extras: [7]Extra = undefined;
            var count: usize = 0;
            var at: usize = 0;
            if (def.search) {
                def.ord_column = @intCast(user + count);
                // DEPTH FIRST's sequence is a real record[] of anonymous records
                // (B11 wave 6), so it compares, sorts and converts as PostgreSQL's.
                extras[count] = .{ .name = names[at], .ty = if (def.breadth) types.record_type else types.arrayType(.record).? };
                count += 1;
                at += 1;
            }
            if (def.cycle) {
                def.mark_column = @intCast(user + count);
                extras[count] = .{ .name = names[at], .ty = mark_ty };
                def.path_column = @intCast(user + count + 1);
                extras[count + 1] = .{ .name = names[at + 1], .ty = types.record_array_type };
                count += 2;
            }
            def.visible_columns = user + count;
            if (def.search) {
                def.ord_key_column = @intCast(user + count);
                extras[count] = .{ .name = hiddenName("\x00ord"), .ty = .text };
                count += 1;
            }
            if (def.cycle) {
                def.path_key_column = @intCast(user + count);
                extras[count] = .{ .name = hiddenName("\x00pathkey"), .ty = .text };
                count += 1;
                def.path_keyable = true;
                for (def.cycle_columns[0..def.cycle_count]) |column| def.path_keyable = def.path_keyable and searchKeyType(p.tys[column]);
            }
            def.link_column = @intCast(user + count);
            extras[count] = .{ .name = hiddenName("\x00parent"), .ty = .int8 };
            def.self_column = @intCast(user + count + 1);
            extras[count + 1] = .{ .name = hiddenName("\x00self"), .ty = .int8 };
            count += 2;
            if (user + count > config.columns) return error.ColumnCapacity;
            for (extras[0..count], 0..) |extra, index| {
                const column = user + index;
                try appendColumn(context, p, none, extra.name, extra.ty);
                try appendColumn(context, left, try context.pool.add(.{ .kind = .null_literal, .ty = extra.ty, .constant = true }), extra.name, extra.ty);
                const link = if (column == def.link_column) try context.pool.add(.{ .kind = .column, .relation = @intCast(working), .column = def.self_column, .ty = .int8 }) else try context.pool.add(.{ .kind = .null_literal, .ty = extra.ty, .constant = true });
                try appendColumn(context, right, link, extra.name, extra.ty);
            }
        }

        fn hiddenName(comptime text: []const u8) V.Name {
            var name: V.Name = .{ .len = text.len };
            @memcpy(name.bytes[0..text.len], text);
            return name;
        }

        /// SEARCH / CYCLE column types with an order-preserving key
        /// (Exec.appendKeyCell).
        fn searchKeyType(ty: ast.Type) bool {
            return switch (ty) {
                .int2, .int4, .int8, .boolean, .text, .date, .timestamp, .timestamptz, .float4, .float8 => true,
                else => false,
            };
        }

        fn nullsFirst(key: *const Ast.OrderKey) bool {
            return key.nulls_first orelse (config.nulls_first_ascending != key.descending);
        }

        fn checkCounts(q: *const Ast.Select, p: *Plan) Error!void {
            p.limit = q.limit;
            p.offset = q.offset;
            if (q.negative_offset) return error.InvalidRowCountInResultOffset;
            if (q.negative_limit) return error.InvalidRowCountInLimit;
        }

        /// LIMIT / OFFSET expressions (PostgreSQL transformLimitClause): no
        /// column of this query level (42P10), no aggregate (42803) or window
        /// call (42P20); the value is bigint through implicit coercion only
        /// (42804). Constants fold now (negative: 2201W / 2201X, NULL: no
        /// limit / zero offset); the rest is evaluated at execution.
        fn bindCounts(context: *const Context, scope: *Scope, q: *const Ast.Select, p: *Plan) Error!void {
            for ([_]u16{ q.offset_expr, q.limit_expr }, 0..) |raw, position| {
                if (raw == none) continue;
                var id = raw;
                const is_limit = position == 1;
                var inner = scope.*;
                inner.aggregates = false;
                inner.windows = false;
                inner.saw_aggregate = null;
                try typeExpr(context, &inner, id);
                if (referencesLevel(context, id, 0)) return error.InvalidColumnReference;
                // A correlated sublink would need this level's row (0A000).
                if (correlatedSublink(context, id)) return error.UnsupportedStatement;
                const ty = context.node(id).ty;
                if (ty == .unknown) {
                    try coerce(context, id, .int8);
                } else if (!value.integral(ty)) {
                    // coerce_to_specific_type: an assignment cast to bigint
                    // (LIMIT 1.5 is LIMIT 2; B12 wave 7, RB-33).
                    if (!value.castable(ty, .int8, .assignment)) return error.TypeMismatch;
                    id = try convert(context, id, .int8, -1, .assignment);
                }
                if (try foldableScalar(context, id)) {
                    const cell = try generatedValue(context, id);
                    // ExecLimit: row count cannot be null in FETCH ... WITH TIES.
                    if (is_limit and q.with_ties and cell == .null_value) return error.InvalidRowCountInLimit;
                    if (is_limit) {
                        if (cell == .null_value) p.limit = 0xffffffffffffffff else if (cell.integer < 0) return error.InvalidRowCountInLimit else p.limit = @intCast(cell.integer);
                    } else {
                        if (cell == .null_value) p.offset = 0 else if (cell.integer < 0) return error.InvalidRowCountInResultOffset else p.offset = @intCast(cell.integer);
                    }
                    continue;
                }
                // Window demand is planned against a known LIMIT.
                if (p.window_count != 0) return error.UnsupportedStatement;
                if (is_limit) p.limit_expr = id else p.offset_expr = id;
            }
        }

        /// checkNameSpaceConflicts (parse_relation.c, B12 wave 7, RB-35): two
        /// FROM items of one query level with the same name are 42712, unless
        /// both are unaliased relations of different schemas.
        fn nameConflict(scope: *const Scope, rel: *const Relation, index: usize) bool {
            if (rel.name.len == 0) return false;
            for (scope.rels[0..index]) |*other| {
                if (!std.mem.eql(u8, other.name.slice(), rel.name.slice())) continue;
                const relations = !rel.aliased and !other.aliased and rel.namespace != 0 and other.namespace != 0 and
                    (rel.table != null or rel.view != null or rel.plan != none) and (other.table != null or other.view != null or other.plan != none);
                if (relations and rel.namespace != other.namespace) continue;
                return true;
            }
            return false;
        }

        fn correlatedSublink(context: *const Context, id: u16) bool {
            if (id == none) return false;
            const n = context.node(id);
            if (n.kind == .scalar_subquery or n.kind == .exists_subquery or n.kind == .in_subquery) {
                if (plansOf(context).items[@intCast(n.integer)].correlated) return true;
            }
            if (correlatedSublink(context, n.a) or correlatedSublink(context, n.c)) return true;
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) if (correlatedSublink(context, item)) return true;
                return false;
            }
            return correlatedSublink(context, n.b);
        }

        /// GROUPING SETS (B11): equal key expressions share one key, so a
        /// key is NULL exactly in the sets that omit it; the masks are
        /// rewritten in place over the deduplicated keys. GROUP BY DISTINCT
        /// drops repeated sets (PostgreSQL keeps repeats otherwise).
        fn bindGroupingSets(context: *const Context, q: *const Ast.Select, p: *Plan) Error!void {
            var canonical: [64]u6 = undefined;
            var kept: usize = 0;
            var unique: [config.columns]u16 = undefined;
            if (p.key_count > 64) return error.StatementTooComplex;
            for (p.keys[0..p.key_count], 0..) |key, index| {
                var found: ?usize = null;
                for (unique[0..kept], 0..) |other, position| if (sameExpr(context, other, key)) {
                    found = position;
                    break;
                };
                if (found == null) {
                    unique[kept] = key;
                    found = kept;
                    kept += 1;
                }
                canonical[index] = @intCast(found.?);
            }
            for (unique[0..kept], 0..) |key, index| p.keys[index] = key;
            const original = p.key_count;
            p.key_count = kept;
            var head: u16 = none;
            var last: u16 = none;
            var node = q.grouping_sets;
            while (node != none) {
                const next = context.node(node).next;
                const mask: u64 = @bitCast(context.node(node).integer);
                var remapped: u64 = 0;
                for (0..original) |bit| {
                    if ((mask >> @intCast(bit)) & 1 != 0) remapped |= @as(u64, 1) << canonical[bit];
                }
                context.node(node).integer = @bitCast(remapped);
                var duplicate = false;
                if (q.group_distinct) {
                    var seen = head;
                    while (seen != none) : (seen = context.node(seen).next) {
                        if (context.node(seen).integer == context.node(node).integer) duplicate = true;
                    }
                }
                if (!duplicate) {
                    context.node(node).next = none;
                    if (head == none) head = node else context.node(last).next = node;
                    last = node;
                }
                node = next;
            }
            p.grouping_sets = head;
        }

        /// FETCH ... WITH TIES over the ORDER BY keys `keys` (B11).
        fn bindTies(q: *const Ast.Select, p: *Plan, keys: []const SortKey) void {
            if (!q.with_ties) return;
            p.with_ties = true;
            p.ties_limit = p.limit;
            p.limit = 0xffffffffffffffff;
            for (keys, 0..) |key, index| p.tie_keys[index] = key;
            p.tie_key_count = keys.len;
        }

        /// Whether expression `id` reads a column `level` query levels up.
        fn referencesLevel(context: *const Context, id: u16, level: u8) bool {
            if (id == none) return false;
            const n = context.node(id);
            if (n.kind == .column or n.kind == .catalog_tableoid) return n.level == level;
            if (referencesLevel(context, n.a, level) or referencesLevel(context, n.c, level)) return true;
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) if (referencesLevel(context, item, level)) return true;
                return false;
            }
            return referencesLevel(context, n.b, level);
        }

        /// An ORDER BY key type. record / record[] values sort by their
        /// order-preserving key, which only the CTE that made them has
        /// (searchKey); their text would sort wrongly (0A000, T133).
        fn orderableType(ty: ast.Type) Error!void {
            if (types.pseudoRecord(ty)) return error.UnsupportedStatement;
            return sortableType(ty);
        }

        fn sortableType(ty: ast.Type) Error!void {
            if (ty == .json) return error.UndefinedFunction;
            // No btree or hash operator classes (could not identify an
            // ordering/equality operator: 42883).
            if (ty == .point or ty == .box or ty == .xml or ty == .jsonpath or ty == .refcursor or ty == .tsvector or ty == .tsquery) return error.UndefinedFunction;
            if (types.unorderable(ty)) return error.UndefinedFunction;
        }

        fn bindSetOp(context: *const Context, q: *const Ast.Select, parent: ?*const Scope, env: ?*const CteEnv) Error!u16 {
            const plans = plansOf(context);
            const id = try plans.add();
            const left = try bindPlan(context, q.left, parent, env, true);
            const right = try bindPlan(context, q.right, parent, env, true);
            const l = &plans.items[left];
            const r = &plans.items[right];
            if (l.count != r.count) return error.Syntax;
            const p = &plans.items[id];
            p.set_op = q.set_op;
            p.set_all = q.set_all;
            p.left = left;
            p.right = right;
            p.count = l.count;
            p.width = l.count;
            p.correlated = l.correlated or r.correlated;
            for (0..l.count) |column| {
                const lt = l.tys[column];
                const rt = r.tys[column];
                const target: ast.Type = if (lt == .unknown) rt else if (rt == .unknown) lt else if (lt == rt) lt else value.common(lt, rt) orelse return error.TypeMismatch;
                const typmod: i32 = if (l.typmods[column] == r.typmods[column]) l.typmods[column] else -1;
                if (target != .unknown) {
                    try castColumn(context, left, column, target);
                    try castColumn(context, right, column, target);
                }
                p.names[column] = l.names[column];
                p.tys[column] = target;
                p.typmods[column] = if (target == lt and target == rt) typmod else -1;
                if (!q.set_all) try sortableType(target);
                // select_common_collation over both branches: a conflict is
                // 42P21 except for UNION ALL, whose column has none.
                if (collation.collatable(target)) {
                    var merged = branchCollation(context, l, column);
                    const right_side = branchCollation(context, r, column);
                    try merged.add(right_side.oid, right_side.state);
                    if (merged.state == .conflict and !(q.set_op == .@"union" and q.set_all)) return error.CollationMismatch;
                    p.collations[column] = switch (merged.state) {
                        .conflict => collation.none_oid,
                        .implicit, .explicit => merged.oid,
                        // Untyped literals in both branches resolve as text, with the
                        // default collation (select_common_type; B11 wave 6).
                        else => if (target == .unknown) collation.default_oid else collation.typeCollation(target),
                    };
                }
            }
            // ORDER BY over a set operation names result columns only.
            for (q.order[0..q.order_count]) |*key| {
                const n = context.node(key.expr);
                var column: ?usize = null;
                if (n.kind == .int_literal) {
                    if (n.integer < 1 or n.integer > p.count) return error.InvalidColumnReference;
                    column = @intCast(n.integer - 1);
                } else if (n.kind == .column and n.qualifier.len == 0 and !n.star) {
                    const wanted = toName(context, n.name);
                    for (p.names[0..p.count], 0..) |*name, index| if (types.same(name.slice(), wanted.slice())) {
                        column = index;
                        break;
                    };
                }
                const index = column orelse return error.UnsupportedStatement;
                try orderableType(p.tys[index]);
                // A UNION ALL column whose branches' collations conflict has
                // none: sorting it is 42P22 (B11 wave 6).
                if (collation.collatable(p.tys[index]) and p.collations[index] == collation.none_oid) return error.IndeterminateCollation;
                p.order[p.order_count] = .{ .column = @intCast(index), .descending = key.descending, .nulls_first = nullsFirst(key) };
                p.order_count += 1;
            }
            try checkCounts(q, p);
            var count_scope: Scope = .{ .parent = parent, .plan = id, .ctes = env };
            try bindCounts(context, &count_scope, q, p);
            bindTies(q, p, p.order[0..p.order_count]);
            return id;
        }

        const OrderRef = union(enum) { column: u16, expr: u16 };

        /// ORDER BY / DISTINCT ON item: a position, an output column name,
        /// or an input expression.
        fn orderRef(context: *const Context, scope: *const Scope, p: *const Plan, id: u16, clause: []const u8) Error!OrderRef {
            const n = context.node(id);
            try integerConstant(context, n, clause);
            // `ORDER BY 1 COLLATE x` sorts by an integer expression (42804).
            if (n.kind == .int_literal and n.collate_clause) return error.TypeMismatch;
            if (n.kind == .int_literal) {
                if (n.integer < 1 or n.integer > p.count) return error.InvalidColumnReference;
                return searchTarget(context, scope, p, @intCast(n.integer - 1));
            }
            if (n.kind == .column and n.qualifier.len == 0 and !n.star and !n.collate_clause) {
                const wanted = toName(context, n.name);
                for (p.names[0..p.count], 0..) |*name, index| if (types.same(name.slice(), wanted.slice())) return searchTarget(context, scope, p, @intCast(index));
            }
            if (n.kind == .column and !n.star) {
                var inner = scope.*;
                inner.search_order = true;
                try valueExpr(context, &inner, id);
                try searchKey(context, scope, p, id);
                return .{ .expr = id };
            }
            try valueExpr(context, scope, id);
            return .{ .expr = id };
        }

        /// An output column as an order item; a SEARCH sequence or CYCLE path
        /// column taken straight from its CTE sorts by its key instead.
        fn searchTarget(context: *const Context, scope: *const Scope, p: *const Plan, column: u16) Error!OrderRef {
            const target = p.targets[column];
            if (target == none or context.node(target).kind != .column) return .{ .column = column };
            const copy = try context.pool.add(context.node(target).*);
            context.node(copy).next = none;
            try searchKey(context, scope, p, copy);
            if (context.node(copy).column == context.node(target).column) return .{ .column = column };
            return .{ .expr = copy };
        }

        /// The materialized column of an order item; input expressions equal
        /// to a target reuse it, others become resjunk columns (forbidden
        /// for SELECT DISTINCT: 42P10).
        fn refColumn(context: *const Context, p: *Plan, ref: OrderRef, forbid_resjunk: bool) Error!u16 {
            switch (ref) {
                .column => |column| return column,
                .expr => |id| {
                    for (0..p.width) |index| if (sameExpr(context, p.targets[index], id)) {
                        if (forbid_resjunk and index >= p.count) return error.InvalidColumnReference;
                        return @intCast(index);
                    };
                    if (forbid_resjunk) return error.InvalidColumnReference;
                    if (p.width == p.targets.len) return error.StatementTooComplex;
                    p.targets[p.width] = id;
                    p.width += 1;
                    return @intCast(p.width - 1);
                },
            }
        }

        fn planColumnType(p: *const Plan, context: *const Context, column: u16) ast.Type {
            return if (column < p.count) p.tys[column] else context.node(p.targets[column]).ty;
        }

        fn inputHas(context: *const Context, scope: *const Scope, wanted: []const u8) bool {
            for (scope.using[0..scope.using_count]) |*entry| {
                if (types.same(entry.name.slice(), wanted)) return true;
            }
            for (scope.rels[0..scope.rel_count]) |*rel| if (selectableColumn(context, rel, wanted, false) != null) return true;
            return false;
        }

        fn listOwner(kind: ast.NodeKind) bool {
            return switch (kind) {
                .in_list, .case_expr, .coalesce, .function, .row_constructor, .row_compare, .row_in => true,
                else => false,
            };
        }

        fn cloneTree(context: *const Context, id: u16) Error!u16 {
            if (id == none) return none;
            var copy = context.node(id).*;
            copy.a = try cloneTree(context, copy.a);
            copy.c = try cloneTree(context, copy.c);
            if (listOwner(copy.kind)) {
                var head: u16 = none;
                var last: u16 = none;
                var item = copy.b;
                while (item != none) : (item = context.node(item).next) {
                    const cloned = try cloneTree(context, item);
                    if (head == none) head = cloned else context.node(last).next = cloned;
                    last = cloned;
                }
                copy.b = head;
            } else copy.b = try cloneTree(context, copy.b);
            copy.next = none;
            return context.pool.add(copy);
        }

        /// GROUP BY item: a target position, an input expression, or (when
        /// no input column has the name) an output alias.
        /// findTargetlistEntrySQL92: a constant item must be an integer
        /// position; any other constant (a decimal, a number past bigint, a
        /// string, NULL, a boolean) is 42601 (B12 wave 7, RB-35).
        fn integerConstant(context: *const Context, n: *const ast.Node, clause: []const u8) Error!void {
            if (n.collate_clause) return;
            switch (n.kind) {
                .decimal_literal, .text_literal, .null_literal, .bool_literal => {},
                else => return,
            }
            return fail(context, error.Syntax).message("non-integer constant in {s}", .{clause}).raise();
        }

        fn groupKey(context: *const Context, scope: *const Scope, q: *const Ast.Select, id: u16) Error!u16 {
            const n = context.node(id);
            try integerConstant(context, n, "GROUP BY");
            var key = id;
            if (n.kind == .int_literal) {
                if (n.integer < 1 or n.integer > q.count) return error.InvalidColumnReference;
                const target = &q.targets[@intCast(n.integer - 1)];
                for (q.targets[0..@intCast(n.integer)]) |*t| if (t.star) return error.UnsupportedStatement;
                key = try cloneTree(context, target.expr);
            } else if (n.kind == .column and n.qualifier.len == 0 and !n.star) {
                const wanted = toName(context, n.name);
                if (!inputHas(context, scope, wanted.slice())) {
                    for (q.targets[0..q.count]) |*target| {
                        const alias = target.alias orelse continue;
                        const name = toName(context, alias);
                        if (types.same(name.slice(), wanted.slice())) {
                            key = try cloneTree(context, target.expr);
                            break;
                        }
                    }
                }
            }
            var inner = scope.*;
            inner.aggregates = false;
            inner.saw_aggregate = null;
            try valueExpr(context, &inner, key);
            try sortableType(context.node(key).ty);
            return key;
        }

        /// Structural equality of bound expressions (GROUP BY matching,
        /// ORDER BY reuse, aggregate deduplication).
        fn sameExpr(context: *const Context, a: u16, b: u16) bool {
            if (a == b) return true;
            if (a == none or b == none) return false;
            const x = context.node(a);
            const y = context.node(b);
            if (x.kind != y.kind or x.ty != y.ty or x.window!=none or y.window!=none) return false;
            switch (x.kind) {
                .column, .catalog_tableoid => return x.relation == y.relation and x.column == y.column and x.level == y.level,
                .int_literal => return x.integer == y.integer,
                .bool_literal => return x.boolean == y.boolean,
                .null_literal => return true,
                .param => return x.integer == y.integer,
                .text_literal => {
                    const left = E.literalText(context.source, x.text);
                    const right = E.literalText(context.source, y.text);
                    return types.same(left.slice(), right.slice());
                },
                .decimal_literal => return types.same(x.name.span.slice(context.source), y.name.span.slice(context.source)),
                .scalar_subquery, .exists_subquery, .in_subquery => return false,
                else => {},
            }
            if (x.op != y.op or x.test_kind != y.test_kind or x.negated != y.negated or x.insensitive != y.insensitive or
                x.cast_type != y.cast_type or x.typmod != y.typmod or x.func != y.func or x.agg != y.agg or x.distinct != y.distinct) return false;
            // Subscript layouts (array_subscript) and other call words.
            if (x.kind == .function and x.integer != y.integer) return false;
            if (!sameExpr(context, x.a, y.a) or !sameExpr(context, x.c, y.c)) return false;
            if (!listOwner(x.kind)) return sameExpr(context, x.b, y.b);
            var left = x.b;
            var right = y.b;
            while (left != none and right != none) {
                if (!sameExpr(context, left, right)) return false;
                left = context.node(left).next;
                right = context.node(right).next;
            }
            return left == none and right == none;
        }

        fn registerAgg(context: *const Context, p: *Plan, id: u16) Error!usize {
            const n = context.node(id);
            const variant: u8 = if (jsonAggregate(n.agg)) @intCast(n.integer & 3) else 0;
            for (p.aggs[0..p.agg_count], 0..) |*agg, index| {
                if (agg.kind == n.agg and agg.variant == variant and agg.distinct == n.distinct and sameExpr(context, agg.arg, n.a) and sameExpr(context, agg.filter, n.c)) return index;
            }
            if (p.agg_count == config.columns) return error.StatementTooComplex;
            p.aggs[p.agg_count] = .{ .kind = n.agg, .arg = n.a, .filter = n.c, .distinct = n.distinct, .arg_ty = if (n.a == none) .unknown else context.node(n.a).ty, .ty = n.ty, .variant = variant, .typmod = n.typmod,
                .indeterminate = n.input_ctype == .indeterminate };
            p.agg_count += 1;
            return p.agg_count - 1;
        }

        fn groupColumn(n: *ast.Node, column: usize, typmod: i32) void {
            const next = n.next;
            const ty = n.ty;
            const name = n.name;
            // The grouped value keeps its collation (B11 wave 6).
            const derived = n.collation;
            const state = n.collation_state;
            // reg* output and domain type names survive grouping too (B12
            // wave 7, RB-08).
            const reg = n.reg;
            const nominal = n.nominal;
            const nominal_array = n.nominal_array;
            n.* = .{ .kind = .column, .relation = group_relation, .column = @intCast(column), .ty = ty, .typmod = typmod, .next = next, .name = name,
                .collation = derived, .collation_state = if (state == .conflict) .none else state, .reg = reg, .nominal = nominal, .nominal_array = nominal_array };
            if (state == .conflict) n.collation = collation.no_collation;
        }

        /// Rewrites a post-grouping expression: GROUP BY keys and aggregate
        /// calls become grouped-row columns; any other column of this block
        /// is a GroupingError (42803).
        fn validateDiscardedGroup(context: *const Context, p: *const Plan, id: u16) Error!void {
            if (id == none) return;
            for (p.keys[0..p.key_count]) |key| if (sameExpr(context, id, key)) return;
            const n = context.node(id);
            if(n.kind==.function and n.func==.grouping) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) {
                    var found=false;
                    for(p.keys[0..p.key_count]) |key| if(sameExpr(context,item,key)){found=true;break;};
                    if(!found) return error.GroupingError;
                }
                return;
            }
            if(n.window!=none) {
                const spec=&context.pool.windows[n.window];
                for(spec.partition[0..spec.partition_count]) |item| try validateDiscardedGroup(context,p,item);
                for(spec.order[0..spec.order_count]) |key| try validateDiscardedGroup(context,p,key.expr);
            }
            switch (n.kind) {
                // Binding already validated aggregate arguments and nesting.
                // An aggregate eliminated by strict NULL must not execute.
                .aggregate, .scalar_subquery, .exists_subquery => return,
                .column, .catalog_tableoid => if (n.level == 0) return error.GroupingError else return,
                else => {},
            }
            try validateDiscardedGroup(context, p, n.a);
            try validateDiscardedGroup(context, p, n.c);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) try validateDiscardedGroup(context, p, item);
            } else try validateDiscardedGroup(context, p, n.b);
        }

        /// Direct arguments of an ordered-set aggregate (the leading members
        /// of its aggregate_input) may read grouped expressions only (42803).
        fn groupedDirectArguments(context: *const Context, p: *const Plan, input: u16) Error!void {
            const layout = ast.AggregateInput.decode(context.node(input).integer);
            var item = context.node(input).b;
            for (0..layout.values) |_| {
                if (item == none) break;
                if (!groupedOnly(context, p, item)) return error.GroupingError;
                item = context.node(item).next;
            }
        }

        fn groupedOnly(context: *const Context, p: *const Plan, id: u16) bool {
            if (id == none) return true;
            for (p.keys[0..p.key_count]) |key| if (sameExpr(context, id, key)) return true;
            const n = context.node(id);
            switch (n.kind) {
                .column, .catalog_tableoid => return n.level != 0,
                .aggregate, .scalar_subquery, .exists_subquery => return true,
                else => {},
            }
            if (!groupedOnly(context, p, n.a) or !groupedOnly(context, p, n.c)) return false;
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) if (!groupedOnly(context, p, item)) return false;
                return true;
            }
            return groupedOnly(context, p, n.b);
        }

        fn groupify(context: *const Context, p: *Plan, id: u16) Error!void {
            if (id == none) return;
            const n = context.node(id);
            if(n.kind==.function and n.func==.grouping) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) {
                    var found:?usize=null;
                    for(p.keys[0..p.key_count],0..) |key,index| if(sameExpr(context,item,key)){found=index;break;};
                    const index=found orelse return error.GroupingError;
                    const arg=context.node(item);const next=arg.next;
                    arg.*=.{.kind=.int_literal,.integer=@intCast(index),.ty=.int4,.constant=true,.next=next};
                }
                n.integer=@intCast(p.key_count);return;
            }
            if(n.window!=none) {
                const spec=&context.pool.windows[n.window];
                for(spec.partition[0..spec.partition_count]) |item| try groupify(context,p,item);
                for(spec.order[0..spec.order_count]) |key| try groupify(context,p,key.expr);
            }
            for (p.keys[0..p.key_count], 0..) |key, index| {
                if (sameExpr(context, id, key)) return groupColumn(n, index, context.node(key).typmod);
            }
            if(n.planned_null) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) try validateDiscardedGroup(context,p,item);
                return;
            }
            switch (n.kind) {
                .row_compare => if (n.a != none) return validateDiscardedGroup(context, p, n.a),
                .aggregate => {
                    if (ast.orderedSetAggregate(n.agg)) try groupedDirectArguments(context, p, n.a);
                    const index = try registerAgg(context, p, id);
                    return groupColumn(n, p.key_count + index, n.typmod);
                },
                .column, .catalog_tableoid => if (n.level == 0) return error.GroupingError else return,
                .scalar_subquery, .exists_subquery => return,
                .in_subquery => return groupify(context, p, n.a),
                else => {},
            }
            try groupify(context, p, n.a);
            try groupify(context, p, n.c);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) try groupify(context, p, item);
            } else try groupify(context, p, n.b);
        }

        fn expandStar(context: *const Context, scope: *const Scope, q: *const Ast.Select, p: *Plan, target: *const Ast.Target) Error!void {
            if (context.star_exempt != none and q == &context.pool.queries[context.star_exempt]) {
                var exempt = context.*;
                exempt.column_reads = null;
                exempt.star_exempt = none;
                return expandStarColumns(&exempt, scope, q, p, target);
            }
            return expandStarColumns(context, scope, q, p, target);
        }

        fn expandStarColumns(context: *const Context, scope: *const Scope, q: *const Ast.Select, p: *Plan, target: *const Ast.Target) Error!void {
            var only: ?usize = null;
            if (target.expr != none) {
                const qualifier = toName(context, context.node(target.expr).qualifier);
                for (scope.rels[0..scope.rel_count], 0..) |*rel, index| if (types.same(rel.name.slice(), qualifier.slice())) {
                    only = index;
                    break;
                };
                if (only == null) return error.TableNotFound;
            } else {
                if (scope.rel_count == 0) return error.Syntax;
                // A joined table lists each join's merged columns, then its
                // left and right operands' remaining columns (PostgreSQL).
                if (scope.using_count != 0) return starOperand(context, scope, q, p, 0, scope.rel_count - 1);
            }
            for (scope.rels[0..scope.rel_count], 0..) |*rel, index| {
                if (only) |wanted| if (wanted != index) continue;
                try starColumns(context, scope, p, index, rel, only == null);
            }
        }

        fn starColumns(context: *const Context, scope: *const Scope, p: *Plan, index: usize, rel: *const Relation, skip_merged: bool) Error!void {
            columns: for (0..relationWidth(context, rel)) |column| {
                // Hidden SEARCH / CYCLE bookkeeping columns start with NUL;
                // the record-typed sequence and path columns are opaque.
                const column_name = relationColumnName(context, rel, column);
                if (column_name.len != 0 and column_name[0] == 0) continue;
                try opaqueColumn(context, scope, rel, column);
                if (skip_merged) for (scope.using[0..scope.using_count]) |*entry| {
                    if ((entry.left == index and entry.left_column == column) or (entry.right == index and entry.right_column == column)) continue :columns;
                };
                const id = try columnNode(context, scope, index, column);
                try addTarget(context, p, id, literalName(relationColumnName(context, rel, column)));
            }
        }

        /// Star columns of the joined operand made of items first..last.
        /// Recursion is bounded by the FROM item count.
        fn starOperand(context: *const Context, scope: *const Scope, q: *const Ast.Select, p: *Plan, first: usize, last: usize) Error!void {
            var join: ?usize = null;
            var next = first + 1;
            while (next <= last) {
                join = next;
                const end = if (next < q.item_count) q.items[next].group_end else none;
                next = (if (end != none) end else next) + 1;
            }
            const k = join orelse return starColumns(context, scope, p, first, &scope.rels[first], true);
            for (scope.using[0..scope.using_count], 0..) |*entry, position| {
                if (entry.item != k) continue;
                // A later join that merges this column again lists it instead.
                var consumed = false;
                for (scope.using[position + 1 .. scope.using_count]) |*later| {
                    if (later.item == k) continue;
                    if ((later.left == entry.left and later.left_column == entry.left_column) or
                        (later.right == entry.left and later.right_column == entry.left_column)) consumed = true;
                }
                if (consumed) continue;
                const id = try context.pool.add(.{ .kind = .column });
                try bindUsing(context, scope, context.node(id), scope, 0, entry);
                try addTarget(context, p, id, entry.name);
            }
            try starOperand(context, scope, q, p, first, k - 1);
            try starOperand(context, scope, q, p, k, last);
        }

        fn addTarget(context: *const Context, p: *Plan, id: u16, name: V.Name) Error!void {
            if (p.count == p.names.len) return error.ColumnCapacity;
            p.targets[p.count] = id;
            p.names[p.count] = name;
            p.tys[p.count] = context.node(id).ty;
            p.typmods[p.count] = outputTypmod(context, id);
            p.collations[p.count] = nodeOutputCollation(context, id);
            p.count += 1;
        }

        pub const plan_collation_unset: u32 = 0xffff_ffff;

        /// The collation a CREATE VIEW / CREATE TABLE AS column stores (0
        /// for its type's default); 42P22 when its inputs conflicted.
        fn outputColumnCollation(context: *const Context, plan: *const Plan, column: usize) Error!u32 {
            const ty = plan.tys[column];
            if (!collation.collatable(ty)) return 0;
            const oid = planColumnCollation(context, plan, column, ty);
            if (oid == collation.none_oid) return error.IndeterminateCollation;
            return if (oid == collation.typeCollation(ty)) 0 else oid;
        }

        /// The collation a query output column carries (exprCollation of
        /// its target): 0 for conflicting inputs.
        fn nodeOutputCollation(context: *const Context, id: u16) u32 {
            const n = context.node(id);
            if (!collation.collatable(n.ty)) return collation.none_oid;
            return switch (n.collation_state) {
                .implicit, .explicit => n.collation,
                .conflict => collation.none_oid,
                else => if (n.collation == collation.no_collation) collation.none_oid else collation.typeCollation(n.ty),
            };
        }

        /// The collation of output column `column` of plan `p` (as a
        /// column reference reads it, implicitly).
        fn planColumnCollation(context: *const Context, p: *const Plan, column: usize, ty: ast.Type) u32 {
            if (!collation.collatable(ty)) return collation.none_oid;
            if (column < p.count and p.collations[column] != plan_collation_unset) return p.collations[column];
            if (column >= p.count and column < p.width) return nodeOutputCollation(context, p.targets[column]);
            return collation.typeCollation(ty);
        }

        /// The (collation, strength) a set operation's branch offers for
        /// `column` (select_common_collation's inputs): a leaf query's
        /// target expression, else the branch result's implicit collation.
        fn branchCollation(context: *const Context, p: *const Plan, column: usize) collation.Merge {
            if (p.set_op == .none and p.values == none and p.function == none and column < p.count and p.targets[column] != none) {
                const n = context.node(p.targets[column]);
                if (!collation.collatable(n.ty)) return .{};
                return switch (n.collation_state) {
                    .implicit, .explicit, .conflict => .{ .oid = n.collation, .state = n.collation_state },
                    // An untyped literal has no collation of its own (unknown's
                    // typcollation is 0): it reports none, not an implicit none.
                    else => if (n.collation == collation.no_collation or collation.typeCollation(n.ty) == collation.none_oid) .{} else .{ .oid = collation.typeCollation(n.ty), .state = .implicit },
                };
            }
            const oid = planColumnCollation(context, p, column, p.tys[column]);
            return if (oid == collation.none_oid) .{} else .{ .oid = oid, .state = .implicit };
        }

        /// A sort or group key's target (parse_collate.c's TargetEntry
        /// rule): conflicting implicit collations are 42P21. A key of a
        /// collatable type without a collation (a derived column whose
        /// inputs conflicted) cannot be compared: 42P22, which PostgreSQL
        /// raises when the sort starts (`sorted`) and, for hashed GROUP BY /
        /// DISTINCT keys, at the first row (here at once, even for an
        /// empty input).
        fn keyCollation(context: *const Context, id: u16, sorted: bool) Error!void {
            _ = sorted;
            if (id == none) return;
            const n = context.node(id);
            if (!collation.collatable(n.ty)) return;
            if (n.collation_state == .conflict) return error.CollationMismatch;
            if (n.collation_state == .none and n.collation == collation.no_collation) return error.IndeterminateCollation;
        }

        /// JOIN ... USING (columns): records merged columns and returns the
        /// equality condition.
        fn bindUsingClause(context: *const Context, scope: *Scope, item: *const Ast.FromItem, index: usize, last: usize) Error!u16 {
            var condition: u16 = none;
            for (item.using[0..item.using_count], 0..) |ident, position| {
                const wanted = toName(context, ident);
                // USING (a, a): PostgreSQL 42701, specified more than once.
                for (item.using[0..position]) |earlier| if (types.same(toName(context, earlier).slice(), wanted.slice())) return error.DuplicateColumn;
                condition = try usingColumn(context, scope, item.join, wanted, index, last, condition);
            }
            return condition;
        }

        /// One merged column `wanted` between the left operand (visible items
        /// before `index`) and the right operand (items index..last). The
        /// right operand must list the name exactly once (42703 / 42702).
        fn usingColumn(context: *const Context, scope: *Scope, join: ast.JoinKind, wanted: V.Name, index: usize, last: usize, condition: u16) Error!u16 {
            // A parenthesized right operand lists its own merged columns once.
            switch (operandHas(context, scope, index, last, wanted.slice())) {
                0 => return error.ColumnNotFound,
                1 => {},
                else => return error.AmbiguousColumn,
            }
            var right: ?[2]usize = null;
            for (scope.using[0..scope.using_count]) |*entry| {
                if (entry.left >= index and entry.right <= last and types.same(entry.name.slice(), wanted.slice())) right = .{ entry.left, entry.left_column };
            }
            if (right == null) for (scope.rels[index .. last + 1], index..) |*rel, rel_index| {
                for (0..relationWidth(context, rel)) |column| {
                    if (mergedIn(scope, index, last, rel_index, column)) continue;
                    if (types.same(relationColumnName(context, rel, column), wanted.slice())) right = .{ rel_index, column };
                }
            };
            const right_hit = right orelse return error.ColumnNotFound;
            var left: ?[2]usize = null;
            var position = scope.using_count;
            while (position != 0) {
                position -= 1;
                const entry = &scope.using[position];
                if (entry.right < scope.rel_first or entry.right >= index) continue;
                if (types.same(entry.name.slice(), wanted.slice())) {
                    left = .{ entry.left, entry.left_column };
                    break;
                }
            }
            if (left == null) for (scope.rels[scope.rel_first..index], scope.rel_first..) |*rel, rel_index| {
                const column = findColumn(context, rel, wanted.slice()) orelse continue;
                if (left != null) return error.AmbiguousColumn;
                left = .{ rel_index, column };
            };
            const hit = left orelse return error.ColumnNotFound;
            if (scope.using_count == config.columns) return error.ColumnCapacity;
            scope.using[scope.using_count] = .{ .name = wanted, .left = @intCast(hit[0]), .left_column = @intCast(hit[1]), .right = @intCast(right_hit[0]), .right_column = @intCast(right_hit[1]), .join = join, .item = @intCast(index) };
            scope.using_count += 1;
            const a = try columnNode(context, scope, hit[0], hit[1]);
            const b = try columnNode(context, scope, right_hit[0], right_hit[1]);
            const eq = try context.pool.add(.{ .kind = .binary, .op = .eq, .a = a, .b = b, .ty = .boolean });
            const node = context.node(eq);
            try comparable(context, &node.a, &node.b);
            return if (condition == none) eq else try context.pool.add(.{ .kind = .and_op, .a = condition, .b = eq, .ty = .boolean });
        }

        fn countColumn(context: *const Context, rel: *const Relation, wanted: []const u8) usize {
            var count: usize = 0;
            for (0..relationWidth(context, rel)) |column| {
                if (types.same(relationColumnName(context, rel, column), wanted)) count += 1;
            }
            return count;
        }

        /// Whether column `column` of item `index` is merged by a USING /
        /// NATURAL join inside items first..last.
        fn mergedIn(scope: *const Scope, first: usize, last: usize, index: usize, column: usize) bool {
            for (scope.using[0..scope.using_count]) |*entry| {
                if (entry.left < first or entry.right > last) continue;
                if ((entry.left == index and entry.left_column == column) or (entry.right == index and entry.right_column == column)) return true;
            }
            return false;
        }

        /// How often `wanted` names a column of the joined operand made of
        /// items first..last (merged columns once, then the others).
        fn operandHas(context: *const Context, scope: *const Scope, first: usize, last: usize, wanted: []const u8) usize {
            var count: usize = 0;
            for (scope.using[0..scope.using_count]) |*entry| {
                if (entry.left < first or entry.right > last) continue;
                if (types.same(entry.name.slice(), wanted)) count += 1;
            }
            for (scope.rels[first .. last + 1], first..) |*rel, index| {
                for (0..relationWidth(context, rel)) |column| {
                    if (mergedIn(scope, first, last, index, column)) continue;
                    if (types.same(relationColumnName(context, rel, column), wanted)) count += 1;
                }
            }
            return count;
        }

        /// NATURAL join: USING over the names both operands share, in the
        /// left operand's column order (PostgreSQL transformFromClauseItem).
        /// A shared name listed twice on either side is 42702; without a
        /// shared name the join has no condition (a cross product).
        fn bindNaturalClause(context: *const Context, scope: *Scope, item: *const Ast.FromItem, index: usize, last: usize) Error!u16 {
            const first = scope.rel_first;
            var names: [config.columns]V.Name = undefined;
            var count: usize = 0;
            for (scope.using[0..scope.using_count]) |*entry| {
                if (entry.left < first or entry.right >= index) continue;
                try naturalCandidate(context, scope, index, last, entry.name, &names, &count);
            }
            for (scope.rels[first..index], first..) |*rel, rel_index| {
                for (0..relationWidth(context, rel)) |column| {
                    if (mergedIn(scope, first, index - 1, rel_index, column)) continue;
                    try naturalCandidate(context, scope, index, last, literalName(relationColumnName(context, rel, column)), &names, &count);
                }
            }
            var condition: u16 = none;
            for (names[0..count]) |name| {
                if (operandHas(context, scope, first, index - 1, name.slice()) > 1) return error.AmbiguousColumn;
                condition = try usingColumn(context, scope, item.join, name, index, last, condition);
            }
            return condition;
        }

        fn naturalCandidate(context: *const Context, scope: *const Scope, index: usize, last: usize, name: V.Name, names: *[config.columns]V.Name, count: *usize) Error!void {
            for (names[0..count.*]) |*seen| if (types.same(seen.slice(), name.slice())) return;
            if (operandHas(context, scope, index, last, name.slice()) == 0) return;
            if (count.* == config.columns) return error.ColumnCapacity;
            names[count.*] = name;
            count.* += 1;
        }

        fn refsBelow(context: *const Context, id: u16, index: usize) bool {
            if (id == none) return true;
            const n = context.node(id);
            switch (n.kind) {
                .column, .catalog_tableoid => return n.level != 0 or n.relation < index,
                .scalar_subquery, .exists_subquery, .in_subquery, .aggregate => return false,
                else => {},
            }
            if (!refsBelow(context, n.a, index) or !refsBelow(context, n.c, index)) return false;
            if (!listOwner(n.kind)) return refsBelow(context, n.b, index);
            var item = n.b;
            while (item != none) : (item = context.node(item).next) if (!refsBelow(context, item, index)) return false;
            return true;
        }

        /// A top-level `item.pk = expr(earlier items)` conjunct of ON.
        fn joinProbe(context: *const Context, table: usize, on: u16, index: usize) u16 {
            const entry = &context.tables[table];
            const primary = entry.primary_column orelse return none;
            if (on == none) return none;
            var stack: [config.expr_depth + 2]u16 = undefined;
            var used: usize = 1;
            stack[0] = on;
            while (used != 0) {
                used -= 1;
                const n = context.node(stack[used]);
                if (n.kind == .and_op) {
                    if (used + 2 > stack.len) return none;
                    stack[used] = n.b;
                    stack[used + 1] = n.a;
                    used += 2;
                    continue;
                }
                if (n.kind != .binary or n.op != .eq) continue;
                for ([2][2]u16{ .{ n.a, n.b }, .{ n.b, n.a } }) |pair| {
                    const key = context.node(pair[0]);
                    if (key.kind == .column and key.level == 0 and key.relation == index and key.column == primary and
                        refsBelow(context, pair[1], index) and storedTag(entry, primary, context.node(pair[1]).ty)) return pair[1];
                }
            }
            return none;
        }

        const IndexProbe = struct { probe: u16 = none, which: u8 = no_index };

        /// A top-level `item.col = expr(earlier items)` conjunct of ON whose
        /// column leads an ordered index of the item (B11 wave 5): the
        /// nested loop walks that index's equal keys per outer row. Unique
        /// indexes first, then the first index; partial indexes are not
        /// used (their predicate is not proven by ON).
        fn joinIndexProbe(context: *const Context, table: usize, on: u16, index: usize) IndexProbe {
            const entry = &context.tables[table];
            if (on == none or entry.index_count == 0) return .{};
            var terms: [index_conjuncts]u16 = undefined;
            const count = collectConjuncts(context, on, &terms);
            var best: IndexProbe = .{};
            var best_unique = false;
            for (entry.indexes[0..entry.index_count], 0..) |*definition, which| {
                if (!S.hasIndexTree(entry, which) or definition.predicate.len != 0) continue;
                const column = definition.keys[0];
                if (column == S.expression_key) continue;
                if (best.which != no_index and (best_unique or !definition.unique)) continue;
                for (terms[0..count]) |term| {
                    const n = context.node(term);
                    if (n.kind != .binary or n.op != .eq) continue;
                    const found: ?u16 = for ([2][2]u16{ .{ n.a, n.b }, .{ n.b, n.a } }) |pair| {
                        // The outer side is a column (it cannot fail to
                        // evaluate when the inner table has no rows).
                        const key = context.node(pair[0]);
                        const other = context.node(pair[1]);
                        if (key.kind == .column and key.level == 0 and key.relation == index and key.column == column and
                            other.kind == .column and (other.level != 0 or other.relation < index) and storedTag(entry, column, other.ty)) break pair[1];
                    } else null;
                    if (found) |probe| {
                        best = .{ .probe = probe, .which = @intCast(which) };
                        best_unique = definition.unique;
                        break;
                    }
                }
            }
            return best;
        }

        /// JSON_TABLE (B11 json-agg lane) as a plan of its own. The context
        /// item becomes jsonb (untyped, json and string inputs convert;
        /// others are 42804), the row and column paths jsonpath constants,
        /// PASSING values keep their types (untyped as text), DEFAULT
        /// expressions convert to their column's type. They see the FROM
        /// items before it (implicit LATERAL). Column names must be
        /// distinct (42701); behaviors a column kind does not allow are
        /// 42601. Exec.jsonTableRows produces the rows (json_eval.sig).
        fn bindJsonTable(context: *const Context, scope: *Scope, item: *const Ast.FromItem, env: ?*const CteEnv) Error!u16 {
            const plans = plansOf(context);
            const id = try plans.add();
            var inner: Scope = .{ .parent = scope, .plan = id, .ctes = env };
            const table = context.node(item.function);
            try typeExpr(context, &inner, table.a);
            switch (context.node(table.a).ty) {
                .jsonb => {},
                .unknown, .json, .text, .varchar, .bpchar, .name => table.a = try convert(context, table.a, .jsonb, -1, .explicit),
                else => return error.CannotCoerce,
            }
            try typeExpr(context, &inner, table.c);
            try coerce(context, table.c, .jsonpath);
            const p = &plans.items[id];
            var count: usize = 0;
            var path_names: [ast.json_table_nesting * 4]V.Name = undefined;
            var path_name_count: usize = 0;
            try bindJsonTableMembers(context, &inner, p, table.b, &count, &path_names, &path_name_count, 0);
            if (count == 0) return error.Syntax;
            p.function = item.function;
            p.series = .json_table;
            p.count = count;
            p.width = count;
            return id;
        }

        /// The members of one JSON_TABLE level: PASSING values, path names,
        /// columns (flattened depth first into the plan's output) and NESTED
        /// levels. Column and path names share one namespace (42712).
        fn bindJsonTableMembers(context: *const Context, inner: *Scope, p: *Plan, first: u16, count: *usize, path_names: []V.Name, path_name_count: *usize, depth: usize) Error!void {
            var entry = first;
            while (entry != none) : (entry = context.node(entry).next) {
                const n = context.node(entry);
                if (n.func == .json_table_passing) {
                    try typeExpr(context, inner, n.b);
                    if (context.node(n.b).ty == .unknown) try coerce(context, n.b, .text);
                    n.ty = context.node(n.b).ty;
                    continue;
                }
                if (n.func == .json_table_path_name or n.func == .json_table_nested) {
                    if (n.name.len != 0) {
                        const path_name = toName(context, n.name);
                        for (p.names[0..count.*]) |previous| if (types.same(previous.slice(), path_name.slice())) return error.DuplicateAlias;
                        for (path_names[0..path_name_count.*]) |previous| if (types.same(previous.slice(), path_name.slice())) return error.DuplicateAlias;
                        if (path_name_count.* == path_names.len) return error.StatementTooComplex;
                        path_names[path_name_count.*] = path_name;
                        path_name_count.* += 1;
                    }
                    if (n.func == .json_table_path_name) continue;
                    if (depth + 1 >= ast.json_table_nesting) return error.StatementTooComplex;
                    try typeExpr(context, inner, n.c);
                    try coerce(context, n.c, .jsonpath);
                    try bindJsonTableMembers(context, inner, p, n.b, count, path_names, path_name_count, depth + 1);
                    continue;
                }
                if (count.* == config.columns) return error.ColumnCapacity;
                const name = toName(context, n.name);
                for (p.names[0..count.*]) |previous| if (types.same(previous.slice(), name.slice())) return error.DuplicateAlias;
                for (path_names[0..path_name_count.*]) |previous| if (types.same(previous.slice(), name.slice())) return error.DuplicateAlias;
                const spec = ast.JsonTableColumn.decode(n.integer);
                const B = ast.JsonTableColumn.Behavior;
                switch (spec.kind) {
                    .ordinality => {},
                    .exists => {
                        if (spec.on_empty != .unspecified) return error.Syntax;
                        switch (spec.on_error) {
                            .unspecified, .error_value, .true_value, .false_value, .unknown => {},
                            else => return error.Syntax,
                        }
                    },
                    .regular => {
                        const formatted = spec.format_json or spec.wrapper != .unspecified or spec.quotes != .unspecified or n.cast_type == .json or n.cast_type == .jsonb;
                        for ([_]B{ spec.on_empty, spec.on_error }) |behavior| switch (behavior) {
                            .unspecified, .null_value, .error_value, .default_value => {},
                            .empty_array, .empty_object => if (!formatted) return error.Syntax,
                            else => return error.Syntax,
                        };
                        if (spec.wrapper != .unspecified and spec.wrapper != .without and spec.quotes == .omit) return error.Syntax;
                    },
                }
                if (spec.kind != .ordinality and n.a != none) {
                    try typeExpr(context, inner, n.a);
                    try coerce(context, n.a, .jsonpath);
                }
                const ty: ast.Type = if (spec.kind == .ordinality) .int4 else n.cast_type;
                const typmod: i32 = if (spec.kind == .ordinality) -1 else n.typmod;
                for ([_]*u16{ &n.b, &n.c }) |slot| if (slot.* != none) {
                    try typeExpr(context, inner, slot.*);
                    slot.* = try convert(context, slot.*, ty, typmod, .assignment);
                };
                p.names[count.*] = name;
                p.tys[count.*] = ty;
                p.typmods[count.*] = typmod;
                p.targets[count.*] = try context.pool.add(.{ .kind = .null_literal, .ty = ty, .constant = true });
                count.* += 1;
            }
        }

        /// coerce_to_specific_type[_typmod] (B11 wave 5 xml lane): an
        /// expression of another type converts by assignment (42804 when it
        /// cannot); the same type stays as it is.
        fn specificType(context: *const Context, id: u16, target: ast.Type, typmod: i32) Error!u16 {
            const ty = context.node(id).ty;
            if (ty == target) return id;
            if (ty != .unknown and !value.castable(ty, target, .assignment)) return error.TypeMismatch;
            return convert(context, id, target, typmod, .assignment);
        }

        /// XMLTABLE (B11 wave 5 xml lane) as a plan of its own, after
        /// transformRangeTableFunc: the row expression becomes text and the
        /// document xml; per column (unique names, one FOR ORDINALITY
        /// column of int4, else 42601) PATH becomes text and DEFAULT the
        /// column's type; namespace URIs become text (unique names, one
        /// DEFAULT, else 42601). They see the FROM items before it.
        /// Exec.xmlTableRows produces the rows (xml_eval.sig).
        fn bindXmlTable(context: *const Context, scope: *Scope, item: *const Ast.FromItem, env: ?*const CteEnv) Error!u16 {
            const plans = plansOf(context);
            const id = try plans.add();
            var inner: Scope = .{ .parent = scope, .plan = id, .ctes = env };
            const table = context.node(item.function);
            try typeExpr(context, &inner, table.c);
            table.c = try specificType(context, table.c, .text, -1);
            try typeExpr(context, &inner, table.a);
            table.a = try specificType(context, table.a, .xml, -1);
            const p = &plans.items[id];
            var count: usize = 0;
            var ordinality = false;
            var entry = table.b;
            while (entry != none) : (entry = context.node(entry).next) {
                const n = context.node(entry);
                if (n.func != .xmltable_column) continue;
                if (count == config.columns) return error.ColumnCapacity;
                const spec = ast.XmlTableColumn.decode(n.integer);
                if (spec.ordinality) {
                    if (ordinality) return error.Syntax;
                    ordinality = true;
                }
                const ty: ast.Type = if (spec.ordinality) .int4 else n.cast_type;
                const typmod: i32 = if (spec.ordinality) -1 else n.typmod;
                if (n.a != none) {
                    try typeExpr(context, &inner, n.a);
                    n.a = try specificType(context, n.a, .text, -1);
                }
                if (n.b != none) {
                    try typeExpr(context, &inner, n.b);
                    n.b = try specificType(context, n.b, ty, typmod);
                }
                const name = toName(context, n.name);
                for (p.names[0..count]) |previous| if (types.same(previous.slice(), name.slice())) return error.Syntax;
                p.names[count] = name;
                p.tys[count] = ty;
                p.typmods[count] = typmod;
                p.targets[count] = try context.pool.add(.{ .kind = .null_literal, .ty = ty, .constant = true });
                count += 1;
            }
            var default_namespace = false;
            entry = table.b;
            while (entry != none) : (entry = context.node(entry).next) {
                const n = context.node(entry);
                if (n.func != .xmltable_namespace) continue;
                try typeExpr(context, &inner, n.b);
                n.b = try specificType(context, n.b, .text, -1);
                if (n.integer == 1) {
                    if (default_namespace) return error.Syntax;
                    default_namespace = true;
                    continue;
                }
                var other = table.b;
                while (other != entry) : (other = context.node(other).next) {
                    const earlier = context.node(other);
                    if (earlier.func == .xmltable_namespace and earlier.integer != 1 and types.same(toName(context, earlier.name).slice(), toName(context, n.name).slice())) return error.Syntax;
                }
            }
            if (count == 0) return error.Syntax;
            p.function = item.function;
            p.series = .xml_table;
            p.count = count;
            p.width = count;
            return id;
        }

        /// A regclass argument of the table mapping functions: an untyped
        /// literal is looked up (42P01 when missing); an OID stays.
        fn regclassArgument(context: *const Context, n: *ast.Node) Error!void {
            const first = n.b;
            if (context.node(first).ty != .unknown) return;
            try coerce(context, first, .text);
            const lookup = try context.pool.add(.{ .kind = .function, .func = .regclass_in, .b = first, .ty = .oid, .typmod = -1, .reg = .regclass, .next = context.node(first).next });
            context.node(first).next = none;
            n.b = lookup;
        }

        /// xml_call (B11 wave 5 xml lane): the XmlFn from the call's name
        /// (IS DOCUMENT arrives bound), typed as pg_proc declares it.
        fn typeXmlCall(context: *const Context, n: *ast.Node, count: usize) Error!void {
            const T = ast.Type;
            var which: ast.XmlFn = @enumFromInt(n.integer);
            if (n.name.len != 0) which = std.meta.stringToEnum(ast.XmlFn, toName(context, n.name).slice()) orelse return error.UndefinedFunction;
            n.integer = @intFromEnum(which);
            switch (which) {
                .xpath, .xpath_exists => {
                    const result: T = if (which == .xpath) types.arrayType(.xml).? else .boolean;
                    if (count == 2) {
                        try bindSignature(context, n, &[_]T{ .text, .xml }, result, true);
                    } else if (count == 3) {
                        try bindSignature(context, n, &[_]T{ .text, .xml, types.arrayType(.text).? }, result, true);
                    } else return error.UndefinedFunction;
                },
                .xmlexists => try bindSignature(context, n, &[_]T{ .text, .xml }, .boolean, true),
                .is_document => {
                    if (count != 1) return error.UndefinedFunction;
                    n.b = try specificType(context, n.b, .xml, -1);
                    n.ty = .boolean;
                    n.constant = isConstant(context, n.b);
                },
                .table_to_xml, .table_to_xmlschema, .table_to_xml_and_xmlschema => {
                    if (count != 4) return error.UndefinedFunction;
                    try regclassArgument(context, n);
                    try bindSignature(context, n, &[_]T{ .oid, .boolean, .boolean, .text }, .xml, true);
                    n.constant = false;
                },
                .query_to_xml, .query_to_xmlschema, .query_to_xml_and_xmlschema, .cursor_to_xmlschema => {
                    try bindSignature(context, n, &[_]T{ .text, .boolean, .boolean, .text }, .xml, true);
                    n.constant = false;
                },
                .cursor_to_xml => {
                    try bindSignature(context, n, &[_]T{ .text, .int4, .boolean, .boolean, .text }, .xml, true);
                    n.constant = false;
                },
                .schema_to_xml, .schema_to_xmlschema, .schema_to_xml_and_xmlschema => {
                    try bindSignature(context, n, &[_]T{ .name, .boolean, .boolean, .text }, .xml, true);
                    n.constant = false;
                },
                .database_to_xml, .database_to_xmlschema, .database_to_xml_and_xmlschema => {
                    try bindSignature(context, n, &[_]T{ .boolean, .boolean, .text }, .xml, true);
                    n.constant = false;
                },
            }
        }

        /// JSON_OBJECT / JSON_ARRAY / JSON_SCALAR / JSON_SERIALIZE (wave 4
        /// text-json): untyped arguments are text; the result is the
        /// RETURNING type (json, jsonb or a string type; json by default,
        /// text for JSON_SERIALIZE).
        fn bindJsonConstructor(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            if (context.dialect != .postgres) return error.UndefinedFunction;
            var item = n.b;
            while (item != none) : (item = context.node(item).next) {
                try typeExpr(context, scope, item);
                if (context.node(item).ty == .unknown) try coerce(context, item, .text);
            }
            switch (n.cast_type) {
                .json, .jsonb, .text, .varchar, .bpchar => {},
                else => return error.CannotCoerce,
            }
            if (n.integer & 3 == 3) switch (context.node(n.b).ty) {
                .json, .jsonb, .text, .varchar, .bpchar => {},
                else => return error.TypeMismatch,
            };
            n.ty = n.cast_type;
            n.typmod = n.typmod;
            n.constant = false;
        }

        /// JSON_EXISTS / JSON_VALUE / JSON_QUERY (wave 4 text-json): the
        /// context item becomes jsonb (an untyped or string item is parsed,
        /// json converts), the path jsonpath, PASSING values keep their
        /// types, DEFAULT expressions convert to the result type. The
        /// clauses follow the JSON_TABLE column rules.
        fn bindJsonQueryFunction(context: *const Context, scope: *const Scope, n: *ast.Node) Error!void {
            if (context.dialect != .postgres) return error.UndefinedFunction;
            try typeExpr(context, scope, n.a);
            switch (context.node(n.a).ty) {
                .jsonb => {},
                .unknown, .json, .text, .varchar, .bpchar, .name => n.a = try convert(context, n.a, .jsonb, -1, .explicit),
                else => return error.CannotCoerce,
            }
            var entry = n.b;
            while (entry != none) : (entry = context.node(entry).next) {
                const passing = context.node(entry);
                try typeExpr(context, scope, passing.b);
                if (context.node(passing.b).ty == .unknown) try coerce(context, passing.b, .text);
                passing.ty = context.node(passing.b).ty;
            }
            const column = context.node(n.c);
            try typeExpr(context, scope, column.a);
            try coerce(context, column.a, .jsonpath);
            if (context.node(column.a).ty != .jsonpath and !value.stringType(context.node(column.a).ty)) return error.UndefinedFunction;
            const spec = ast.JsonTableColumn.decode(column.integer);
            const B = ast.JsonTableColumn.Behavior;
            if (spec.kind == .exists) {
                if (spec.on_empty != .unspecified) return error.Syntax;
                switch (spec.on_error) {
                    .unspecified, .error_value, .true_value, .false_value, .unknown => {},
                    else => return error.Syntax,
                }
            } else {
                for ([_]B{ spec.on_empty, spec.on_error }) |behavior| switch (behavior) {
                    .unspecified, .null_value, .error_value, .default_value => {},
                    .empty_array, .empty_object => if (n.integer != 2) return error.Syntax,
                    else => return error.Syntax,
                };
                if (spec.wrapper != .unspecified and spec.wrapper != .without and spec.quotes == .omit) return error.Syntax;
            }
            const ty = column.cast_type;
            const typmod = column.typmod;
            for ([_]*u16{ &column.b, &column.c }) |slot| if (slot.* != none) {
                try typeExpr(context, scope, slot.*);
                slot.* = try convert(context, slot.*, ty, typmod, .assignment);
            };
            n.ty = ty;
            n.typmod = typmod;
            n.constant = false;
        }

        fn partitionAncestorsName(context: *const Context, name: ast.Ident, schema: ?ast.Ident) bool {
            if (context.dialect != .postgres or !types.same(toName(context, name).slice(), "pg_partition_ancestors")) return false;
            return if (schema) |namespace| types.same(toName(context, namespace).slice(), "pg_catalog") else true;
        }

        fn partitionAncestorsTarget(context: *const Context, select: *const Ast.Select) ?u16 {
            if (select.item_count != 0 or select.count != 1 or select.targets[0].star) return null;
            var expression = select.targets[0].expr;
            while (context.node(expression).kind == .cast) expression = context.node(expression).a;
            const node = context.node(expression);
            if (node.kind != .function or !partitionAncestorsName(context, node.name, functionSchema(node))) return null;
            return expression;
        }

        fn functionSchema(call: *const ast.Node) ?ast.Ident {
            return if (call.qualifier.span.len == 0) null else call.qualifier;
        }

        fn unnestName(context: *const Context, name: ast.Ident, schema: ?ast.Ident) bool {
            if (context.dialect != .postgres or !types.same(toName(context, name).slice(), "unnest")) return false;
            return if (schema) |namespace| types.same(toName(context, namespace).slice(), "pg_catalog") else true;
        }

        fn bindUnnestArgument(context: *const Context, scope: *const Scope, call: *ast.Node) Error!ast.Type {
            if (call.star or call.distinct or call.c != none or call.order != none or call.b == none or context.node(call.b).next != none) return error.UndefinedFunction;
            try typeExpr(context, scope, call.b);
            const argument = context.node(call.b).ty;
            if (argument == .unknown) return error.AmbiguousFunction;
            if (multirange_module.isMultirange(argument)) return rangeOfMultirange(argument);
            return types.elementType(argument) orelse error.UndefinedFunction;
        }

        /// unnest(anyarray, anyarray [, ...]) in FROM (B11 wave 4): one
        /// element type per argument into `out`; returns the count.
        fn bindUnnestArguments(context: *const Context, scope: *const Scope, call: *ast.Node, out: []ast.Type) Error!usize {
            if (call.star or call.distinct or call.c != none or call.order != none or call.b == none) return error.UndefinedFunction;
            var count: usize = 0;
            var arg = call.b;
            while (arg != none) : (arg = context.node(arg).next) {
                if (count == out.len) return error.ColumnCapacity;
                try typeExpr(context, scope, arg);
                const argument = context.node(arg).ty;
                if (argument == .unknown) return error.AmbiguousFunction;
                out[count] = if (multirange_module.isMultirange(argument)) rangeOfMultirange(argument) else types.elementType(argument) orelse return error.UndefinedFunction;
                count += 1;
            }
            return count;
        }

        fn subscriptsName(context: *const Context, name: ast.Ident, schema: ?ast.Ident) bool {
            if (context.dialect != .postgres or !types.same(toName(context, name).slice(), "generate_subscripts")) return false;
            return if (schema) |namespace| types.same(toName(context, namespace).slice(), "pg_catalog") else true;
        }

        /// generate_subscripts(anyarray, int4 [, bool]) -> setof int4.
        fn bindSubscriptsArguments(context: *const Context, scope: *const Scope, call: *ast.Node) Error!void {
            if (call.star or call.distinct or call.c != none or call.order != none or call.b == none) return error.UndefinedFunction;
            var count: usize = 0;
            var arg = call.b;
            while (arg != none) : (arg = context.node(arg).next) {
                try typeExpr(context, scope, arg);
                count += 1;
            }
            if (count != 2 and count != 3) return error.UndefinedFunction;
            const array_ty = context.node(call.b).ty;
            if (array_ty == .unknown) return error.TypeMismatch;
            if (!types.isArray(array_ty)) return error.UndefinedFunction;
            const dimension = context.node(call.b).next;
            const reverse = context.node(dimension).next;
            context.node(dimension).next = none;
            const converted = try convert(context, dimension, .int4, -1, .implicit);
            context.node(call.b).next = converted;
            if (reverse != none) context.node(converted).next = try convert(context, reverse, .boolean, -1, .implicit);
            call.ty = .int4;
        }

        fn replacePartitionAncestorTarget(context: *const Context, expression: u16, function: u16, column: u16) Error!u16 {
            if (expression == function) return column;
            var cast = context.node(expression).*;
            cast.a = try replacePartitionAncestorTarget(context, cast.a, function, column);
            return context.pool.add(cast);
        }

        /// A function in FROM (B11) as a plan of its own: generate_series
        /// over int4/int8/numeric (optional step) or timestamp[tz] with an
        /// interval step, otherwise any scalar function (one row). Arguments
        /// see the FROM items before it (implicit LATERAL); aggregates and
        /// window calls are not allowed (42803 / 42P20). The column is named
        /// after the function, or the table alias; ORDINALITY adds a bigint
        /// `ordinality` column.
        fn bindTableFunction(context: *const Context, scope: *Scope, item: *const Ast.FromItem, env: ?*const CteEnv) Error!u16 {
            if (context.node(item.function).func == .json_table) return bindJsonTable(context, scope, item, env);
            if (context.node(item.function).func == .xmltable) return bindXmlTable(context, scope, item, env);
            const plans = plansOf(context);
            const id = try plans.add();
            var inner: Scope = .{ .parent = scope, .plan = id, .ctes = env };
            const call = context.node(item.function);
            if (call.window != none) return error.WindowingError;
            const name = toName(context, item.name);
            var series: Series = .none;
            var ty: ast.Type = .unknown;
            var unnest_types: [config.columns]ast.Type = undefined;
            var unnest_count: usize = 1;
            if (!call.name.quoted and types.same(name.slice(), "generate_series")) {
                const kind = try bindSeriesArguments(context, &inner, call);
                series = kind.series;
                ty = kind.ty;
            } else if (partitionAncestorsName(context, item.name, item.schema)) {
                if (call.star or call.distinct or call.c != none or call.order != none or call.b == none or context.node(call.b).next != none) return error.UndefinedFunction;
                const converted = try context.pool.add(.{ .kind = .cast, .cast_type = .oid, .typmod = ast.regclass_typmod, .a = call.b });
                try typeExpr(context, &inner, converted);
                call.b = converted;
                call.func = .pg_partition_ancestors;
                call.ty = .oid;
                series = .partition_ancestors;
                ty = .oid;
            } else if (context.dialect == .postgres and types.same(name.slice(), "pg_options_to_table") and
                (if (item.schema) |schema| types.same(toName(context, schema).slice(), "pg_catalog") else true))
            {
                if (call.star or call.distinct or call.c != none or call.order != none or call.b == none or context.node(call.b).next != none) return error.UndefinedFunction;
                try typeExpr(context, &inner, call.b);
                try bindSignature(context, call, &.{types.arrayType(.text).?}, .text, true);
                series = .options_to_table;
                ty = .text;
            } else if (unnestName(context, item.name, item.schema)) {
                unnest_count = try bindUnnestArguments(context, &inner, call, &unnest_types);
                ty = unnest_types[0];
                series = .unnest;
            } else if (subscriptsName(context, item.name, item.schema)) {
                try bindSubscriptsArguments(context, &inner, call);
                ty = .int4;
                series = .subscripts;
            } else if (item.schema == null and context.dialect == .postgres and ast.setFunction(functionName(context, call))) {
                // regexp_matches / regexp_split_to_table (wave 4 text-json).
                if (call.star or call.distinct or call.c != none or call.order != none) return error.UndefinedFunction;
                call.func = functionName(context, call);
                var count: usize = 0;
                var arg = call.b;
                while (arg != none) : (arg = context.node(arg).next) {
                    try typeExpr(context, &inner, arg);
                    count += 1;
                }
                if (call.func == .jsonb_path_query) try typeJsonFunction(context, call, count) else try typeRegexFunction(context, call, count);
                ty = call.ty;
                series = .set_function;
            } else {
                var from_context = context.*;
                from_context.table_function = item.function;
                try typeExpr(&from_context, &inner, item.function);
                ty = context.node(item.function).ty;
                if (ty == .unknown) ty = .text;
                if (call.func == .routine) {
                    const routine = &context.routines.?.routines[@intCast(call.integer)];
                    // A domain or enum result too (its typmod and type;
                    // domain-routines lane).
                    const scalar_user = if (routineValueType(context, routine.return_oid, routine.return_typmod)) |typed| typed.scalarUser() else false;
                    if (routine.retset or routine.out_count != 0 or call.c != none or compositeOid(context, routine.return_oid) or scalar_user) return bindRoutineFrom(context, id, item, routine, name);
                }
            }
            const p = &plans.items[id];
            p.function = item.function;
            p.series = series;
            p.ordinality = item.ordinality;
            // A series has no per-row expression; planning validation sees a
            // typed NULL placeholder (the generator reads `function`).
            p.targets[0] = if (series == .none) item.function else try context.pool.add(.{ .kind = .null_literal, .ty = ty, .constant = true });
            p.names[0] = if (item.alias) |alias| toName(context, alias) else name;
            p.tys[0] = ty;
            p.typmods[0] = -1;
            p.count = 1;
            // unnest of one array of a composite type: one column per field
            // (records lane).
            if (series == .unnest and unnest_count == 1 and ty == .record) {
                const typmod = context.node(call.b).typmod;
                p.typmods[0] = typmod;
                if (typmod > 0) {
                    var fields = rowFields(context, @intCast(typmod)) orelse return error.UndefinedObject;
                    var column: usize = 0;
                    while (fields.next()) |field| : (column += 1) {
                        if (column + @intFromBool(item.ordinality) >= p.names.len) return error.ColumnCapacity;
                        const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                        p.targets[column] = try context.pool.add(.{ .kind = .null_literal, .ty = typed.ty, .typmod = typed.typmod, .constant = true });
                        p.tys[column] = typed.ty;
                        p.typmods[column] = typed.typmod;
                        p.names[column] = literalName(field.name);
                    }
                    p.count = column;
                    p.split_record = true;
                }
            }
            if (series == .unnest and unnest_count > 1) {
                // Several arrays: every column is named unnest.
                if (unnest_count > p.names.len) return error.ColumnCapacity;
                p.names[0] = literalName("unnest");
                for (1..unnest_count) |column| {
                    p.targets[column] = try context.pool.add(.{ .kind = .null_literal, .ty = unnest_types[column], .constant = true });
                    p.names[column] = literalName("unnest");
                    p.tys[column] = unnest_types[column];
                    p.typmods[column] = -1;
                }
                p.count = unnest_count;
            }
            if (series == .options_to_table) {
                if (comptime p.names.len < 2) return error.ColumnCapacity;
                p.names[0] = literalName("option_name");
                p.targets[1] = try context.pool.add(.{ .kind = .null_literal, .ty = .text, .constant = true });
                p.names[1] = literalName("option_value");
                p.tys[1] = .text;
                p.typmods[1] = -1;
                p.count = 2;
            }
            if (item.ordinality) {
                const column = p.count;
                if (column == p.names.len) return error.ColumnCapacity;
                p.targets[column] = try context.pool.add(.{ .kind = .null_literal, .ty = .int8, .constant = true });
                p.names[column] = literalName("ordinality");
                p.tys[column] = .int8;
                p.typmods[column] = -1;
                p.count += 1;
            }
            p.width = p.count;
            return id;
        }

        /// A user routine's FROM plan (B11 wave 4): its result columns are
        /// the OUT / TABLE parameters (named after them), else one column
        /// named after the function (or the table alias); ORDINALITY adds
        /// a bigint column.
        fn bindRoutineFrom(context: *const Context, id: u16, item: *const Ast.FromItem, routine: *const RC.Routine, name: V.Name) Error!u16 {
            const p = &plansOf(context).items[id];
            p.function = item.function;
            p.series = .routine;
            p.ordinality = item.ordinality;
            // A composite result (no OUT parameters) is one column per field
            // (B11 wave 6, records lane).
            if (routine.out_count == 0 and compositeOid(context, routine.return_oid)) {
                var fields = rowFields(context, routine.return_oid) orelse return error.UndefinedObject;
                var column: usize = 0;
                while (fields.next()) |field| : (column += 1) {
                    if (column + @intFromBool(item.ordinality) >= p.names.len) return error.ColumnCapacity;
                    const typed = types.oidType(field.oid, field.typmod) orelse return error.UnsupportedStatement;
                    p.targets[column] = try context.pool.add(.{ .kind = .null_literal, .ty = typed.ty, .typmod = typed.typmod, .constant = true });
                    p.tys[column] = typed.ty;
                    p.typmods[column] = typed.typmod;
                    p.names[column] = literalName(field.name);
                }
                p.count = column;
                p.split_record = true;
            } else {
                const columns: usize = if (routine.out_count != 0) routine.out_count else 1;
                if (columns + @intFromBool(item.ordinality) > p.names.len) return error.ColumnCapacity;
                for (0..columns) |column| {
                    const oid = if (routine.out_count != 0) routine.out_oids[column] else routine.return_oid;
                    const typmod = if (routine.out_count != 0) routine.out_typmods[column] else routine.return_typmod;
                    const typed = routineValueType(context, oid, typmod) orelse return error.UnsupportedStatement;
                    p.targets[column] = try context.pool.add(.{ .kind = .null_literal, .ty = typed.ty, .typmod = typed.typmod, .constant = true });
                    p.tys[column] = typed.ty;
                    p.typmods[column] = typed.typmod;
                    // One column takes the alias's name, else its parameter's or the function's.
                    p.names[column] = if (columns == 1 and item.alias != null) toName(context, item.alias.?) else if (routine.out_count != 0 and routine.out_names[column].len != 0) routine.out_names[column] else if (columns == 1) name else literalName("column");
                }
                p.count = columns;
            }
            const columns = p.count;
            if (item.ordinality) {
                p.targets[columns] = try context.pool.add(.{ .kind = .null_literal, .ty = .int8, .constant = true });
                p.names[columns] = literalName("ordinality");
                p.tys[columns] = .int8;
                p.typmods[columns] = -1;
                p.count += 1;
            }
            p.width = p.count;
            return id;
        }

        /// `alias (c1, ...)` (B11): renames the leading columns of a derived
        /// table or function plan in place; a table, view or CTE reference
        /// is wrapped in its own projection plan first. More aliases than
        /// columns is 42P10.
        fn applyColumnAliases(context: *const Context, item: *const Ast.FromItem, rel: *Relation, source: *Source) Error!void {
            const plans = plansOf(context);
            if (rel.plan == none or rel.cte != no_cte) {
                const wrapper = try wrapRelation(context, rel, source.*);
                rel.* = .{ .name = rel.name, .plan = wrapper, .catalog_oid = rel.catalog_oid };
                source.* = .{ .join = source.join, .plan = wrapper, .group_end = source.group_end };
            }
            const p = &plans.items[rel.plan];
            var alias = item.column_aliases;
            var column: usize = 0;
            while (alias != none) : (alias = context.node(alias).next) {
                if (column == p.count) return error.InvalidColumnReference;
                p.names[column] = toName(context, context.node(alias).name);
                column += 1;
            }
        }

        /// TABLESAMPLE (B11): only on a table (PostgreSQL 42809 otherwise),
        /// with exactly one argument (2202H). The percentage is real and the
        /// REPEATABLE seed double precision, both by implicit coercion
        /// (42804); they may reference enclosing queries only. The sampled
        /// table becomes a projection plan of its own whose scan applies the
        /// sample, so no fast path reads the table directly.
        fn bindSample(context: *const Context, parent: ?*const Scope, env: ?*const CteEnv, item: *const Ast.FromItem, rel: *Relation, source: *Source) Error!void {
            if (rel.table == null) return error.WrongObjectType;
            const call = context.node(item.sample_percent);
            const percent = call.b;
            if (percent == none or context.node(percent).next != none) return error.InvalidTablesampleArgument;
            var scope: Scope = .{ .parent = parent, .ctes = env };
            const args = [2]u16{ percent, item.sample_seed };
            for (args, 0..) |arg, index| {
                if (arg == none) continue;
                try typeExpr(context, &scope, arg);
                const want: ast.Type = if (index == 0) .float4 else .float8;
                const ty = context.node(arg).ty;
                if (ty == .unknown) {
                    try coerce(context, arg, want);
                } else if (ty != want) {
                    if (!value.castable(ty, want, .implicit)) return error.TypeMismatch;
                }
            }
            const typed_percent = if (context.node(percent).ty == .float4) percent else try convert(context, percent, .float4, -1, .implicit);
            const typed_seed = if (item.sample_seed == none or context.node(item.sample_seed).ty == .float8) item.sample_seed else try convert(context, item.sample_seed, .float8, -1, .implicit);
            const wrapper = try wrapRelation(context, rel, source.*);
            const p = &plansOf(context).items[wrapper];
            p.sources[0].sample_method = item.sample_method;
            p.sources[0].sample_percent = typed_percent;
            p.sources[0].sample_seed = typed_seed;
            // References to an enclosing query re-run the scan per outer row.
            for ([_]u16{ typed_percent, typed_seed }) |arg| if (arg != none and (correlatedSublink(context, arg) or referencesLevel(context, arg, 1) or referencesLevel(context, arg, 2))) {
                p.correlated = true;
            };
            rel.* = .{ .name = rel.name, .plan = wrapper };
            source.* = .{ .join = source.join, .plan = wrapper, .group_end = source.group_end };
        }

        /// `SELECT *` over one relation as a plan of its own.
        fn wrapRelation(context: *const Context, rel: *const Relation, source: Source) Error!u16 {
            const plans = plansOf(context);
            const id = try plans.add();
            var scope: Scope = .{ .plan = id };
            scope.rels[0] = rel.*;
            scope.rel_count = 1;
            const p = &plans.items[id];
            p.sources[0] = .{ .table = source.table, .view = source.view, .sequence = source.sequence, .plan = source.plan, .cte = source.cte };
            p.source_count = 1;
            for (0..relationWidth(context, rel)) |column| {
                const node = try columnNode(context, &scope, 0, column);
                try addTarget(context, p, node, literalName(relationColumnName(context, rel, column)));
            }
            p.width = p.count;
            if (rel.plan != none and plans.items[rel.plan].correlated) p.correlated = true;
            return id;
        }

        /// The first item of the innermost parenthesized join operand that
        /// contains item `k` after its start (0: the whole FROM list).
        fn enclosingGroup(q: *const Ast.Select, k: usize) usize {
            var group = k;
            while (group != 0) {
                group -= 1;
                const end = q.items[group].group_end;
                if (end != none and end >= k) return group;
            }
            return 0;
        }

        /// Binds item k's join condition (ON, USING or NATURAL) once items
        /// k..last (its right operand) are in scope; only the items of the
        /// enclosing operand are visible.
        fn bindJoinCondition(context: *const Context, scope: *Scope, q: *const Ast.Select, plan_id: u16, k: usize, last: usize) Error!void {
            const item = &q.items[k];
            const p = &plansOf(context).items[plan_id];
            const saved = scope.rel_first;
            const floor = enclosingGroup(q, k);
            var first = k;
            while (first > floor) {
                first -= 1;
                if (q.items[first].comma_separated) break;
            }
            scope.rel_first = first;
            defer scope.rel_first = saved;
            var on: u16 = none;
            if (item.natural) {
                on = try bindNaturalClause(context, scope, item, k, last);
            } else if (item.using_count != 0) {
                on = try bindUsingClause(context, scope, item, k, last);
            } else if (item.on != none) on = try bindWhere(context, scope, item.on);
            p.sources[k].on = on;
            if (p.sources[k].table) |table| if ((item.join == .inner or item.join == .left) and last == k and !p.general_join) {
                p.sources[k].probe = joinProbe(context, table, on, k);
                if (p.sources[k].probe == none) {
                    const found = joinIndexProbe(context, table, on, k);
                    p.sources[k].index_probe = found.probe;
                    p.sources[k].probe_index = found.which;
                }
            };
            // A SQL JOIN exposes only ordinary output columns unqualified.
            // Its constituent relation names still qualify their tableoid.
            if (item.join != .first and !item.comma_separated) {
                for (scope.rels[first .. last + 1]) |*relation| relation.catalog_qualified_only = true;
            }
        }

        fn bindCore(context: *const Context, q: *const Ast.Select, parent: ?*const Scope, env: ?*const CteEnv, branch: bool) Error!u16 {
            // One set-returning target and no FROM is equivalent to scanning
            // that function. The normal projection still owns WHERE and ORDER.
            if (partitionAncestorsTarget(context, q)) |function| {
                if (q.where != none or q.having != none or q.group_count != 0 or q.grouping_sets != none) return error.UnsupportedStatement;
                const call = context.node(function);
                var lifted = q.*;
                lifted.items[0] = .{ .function = function, .name = call.name, .schema = functionSchema(call) };
                lifted.item_count = 1;
                const column = try context.pool.add(.{ .kind = .column, .name = call.name, .reg = .regclass });
                lifted.targets[0].expr = try replacePartitionAncestorTarget(context, q.targets[0].expr, function, column);
                return bindCore(context, &lifted, parent, env, branch);
            }
            const plans = plansOf(context);
            const id = try plans.add();
            var scope: Scope = .{ .parent = parent, .plan = id, .ctes = env, .window_defs=q.window_defs };
            for (q.items[0..q.item_count]) |*item| if (item.group_end != none or item.lateral or item.function != none) {
                plans.items[id].general_join = true;
            };
            for (q.items[0..q.item_count], 0..) |*item, index| {
                var rel: Relation = .{};
                var source: Source = .{ .join = item.join, .group_end = item.group_end };
                if (item.function != none) {
                    // A function in FROM is implicitly LATERAL (B11).
                    const saved = scope.rel_first;
                    scope.rel_first = enclosingGroup(q, index);
                    const child = bindTableFunction(context, &scope, item, env);
                    scope.rel_first = saved;
                    rel.plan = try child;
                    source.plan = rel.plan;
                    rel.name = toName(context, item.name);
                    source.lateral = plans.items[rel.plan].correlated;
                    if (source.lateral and (item.join == .right or item.join == .full)) return error.InvalidColumnReference;
                } else if (item.query != none and item.lateral) {
                    // LATERAL (B11): the items before it (in its own join
                    // operand) are the derived table's parent scope; outer
                    // references mark this plan through markCorrelated.
                    const saved = scope.rel_first;
                    scope.rel_first = enclosingGroup(q, index);
                    const child = bindPlan(context, item.query, &scope, env, false);
                    scope.rel_first = saved;
                    rel.plan = try child;
                    source.plan = rel.plan;
                    source.lateral = plans.items[rel.plan].correlated;
                    // PostgreSQL: the combining JOIN type must be INNER or
                    // LEFT for a LATERAL reference (42P10).
                    if (source.lateral and (item.join == .right or item.join == .full)) return error.InvalidColumnReference;
                } else if (item.query != none) {
                    // Derived tables are not LATERAL: they see enclosing blocks
                    // only; an expanded view sees neither (it is a stored query).
                    var stored = context.*;
                    if (item.view_table != none or item.secured_table != none) stored.column_reads = null;
                    const child = try bindPlan(&stored, item.query, if (item.view) null else parent, if (item.view) null else env, false);
                    rel.plan = child;
                    source.plan = child;
                    if (item.secured_table != none) rel.read_table = item.secured_table;
                    if (item.view_table != none) {
                        const view = &context.tables[item.view_table];
                        if (row_types.hasRowType(view.relkind)) rel.row_type = row_types.rowTypeOf(view.oid);
                        const child_plan = &plans.items[child];
                        if (child_plan.count != view.column_count) return error.InvalidColumnReference;
                        // The stored names belong to the outward relation.
                        // The inner query binds ORDER BY and GROUP BY first.
                        for (child_plan.names[0..child_plan.count], view.columns[0..view.column_count]) |*name, *column| {
                            name.* = column.name;
                        }
                    }
                    if (plans.items[child].correlated) plans.items[id].correlated = true;
                } else if (lookupCte(context, env, item.name)) |cte| {
                    try recursiveReference(context, q, index, cte);
                    rel.cte = cte;
                    rel.plan = plans.ctes[cte].plan;
                    rel.name = plans.ctes[cte].name;
                    source.cte = cte;
                    source.plan = rel.plan;
                    plans.ctes[cte].referenced = true;plans.ctes[cte].references+=1;
                    // PostgreSQL: WITH query "x" does not have a RETURNING clause.
                    if (plans.ctes[cte].dml != no_dml and !plans.ctes[cte].returning) return error.UnsupportedStatement;
                    if (plans.items[rel.plan].correlated) plans.items[id].correlated = true;
                } else if (transitionOf(context, item)) |code| {
                    rel.plan = try bindTransition(context, code);
                    rel.name = toName(context, item.name);
                    source.plan = rel.plan;
                } else if (viewOf(context, item.schema, item.name)) |view| {
                    rel.view = view;
                    if (context.dialect == .postgres) rel.catalog_oid = catalog.bootstrapRelationOid(view) orelse 0;
                    rel.name = literalName(@tagName(view));
                    source.view = view;
                } else {
                    const found = try resolveRelation(context, item.schema, item.name);
                    if (found.kind == 'S') {
                        if (context.dialect != .postgres) return error.TableNotFound;
                        rel.view = .sequence_state;
                        rel.name = toName(context, item.name);
                        source.view = .sequence_state;
                        source.sequence = found.slot;
                    } else {
                        const table = try readableTable(context, found.slot);
                        rel.table = table;
                        rel.name = context.tables[table].name;
                        source.table = table;
                    }
                }
                if (item.alias) |alias| rel.name = toName(context, alias);
                // An expanded view or family keeps its own name as an alias.
                rel.aliased = if (item.alias) |alias| alias.span.start != item.name.span.start or alias.span.len != item.name.span.len else false;
                if (rel.table) |table| {
                    rel.namespace = context.tables[table].namespace;
                } else if (item.view and item.query != none) {
                    if (resolveRelation(context, item.schema, item.name)) |found| {
                        if (found.kind != 'S') rel.namespace = context.tables[found.slot].namespace;
                    } else |_| {}
                }
                if (item.sample_method != 0) {
                    try bindSample(context, parent, env, item, &rel, &source);
                    if (plans.items[rel.plan].correlated) plans.items[id].correlated = true;
                }
                if (item.column_aliases != none) try applyColumnAliases(context, item, &rel, &source);
                if (item.using_alias) |alias| rel.using_alias = alias;
                if (nameConflict(&scope, &rel, index)) return fail(context, error.DuplicateAlias).message("table name \"{s}\" specified more than once", .{rel.name.slice()}).raise();
                scope.rels[index] = rel;
                scope.rel_count = index + 1;
                plans.items[id].sources[index] = source;
                // A parenthesized right operand's own condition waits for
                // its last item; then every group ending here closes,
                // innermost (latest start) first.
                if (item.group_end == none) try bindJoinCondition(context, &scope, q, id, index, index);
                var group = index;
                while (group != 0) {
                    group -= 1;
                    if (q.items[group].group_end == index) try bindJoinCondition(context, &scope, q, id, group, index);
                }
            }
            const p = &plans.items[id];
            p.source_count = q.item_count;
            try resolveWindows(context,q.window_defs);
            p.where = try bindWhere(context, &scope, q.where);
            if (p.source_count == 1 and !p.general_join and p.sources[0].sample_method == 0 and !p.sources[0].lateral) if (p.sources[0].table) |table| {
                p.sources[0].index = planIndex(context, table, p.where);
            };
            for (q.group[0..q.group_count]) |expr_id| {
                p.keys[p.key_count] = try groupKey(context, &scope, q, expr_id);
                try keyCollation(context, p.keys[p.key_count], false);
                p.key_count += 1;
            }
            if (q.grouping_sets != none) try bindGroupingSets(context, q, p);
            var saw = false;
            scope.aggregates = true;
            scope.windows = true;
            scope.saw_aggregate = &saw;
            var window_def=q.window_defs;
            while(window_def!=none) : (window_def=context.pool.windows[window_def].next) try typeWindowSpec(context,&scope,&context.pool.windows[window_def]);
            for (q.targets[0..q.count]) |*target| {
                if (target.star) {
                    if (target.expr != none) if (try variableStar(context, &scope, context.node(target.expr))) |star| {
                        try addVariableStar(context, p, star);
                        continue;
                    };
                    try expandStar(context, &scope, q, p, target);
                    continue;
                }
                if (recordStar(context, target.expr)) {
                    // `(a).*`: one output column per field (composite lane);
                    // a set-returning `a` runs once for all of them.
                    var star_calls: u8 = 0;
                    scope.set_calls = &star_calls;
                    const width = recordStarWidth(context, &scope, target.expr) catch |err| {
                        scope.set_calls = null;
                        return err;
                    };
                    scope.set_calls = null;
                    if (star_calls != 0) {
                        if (q.lock.strength != .none) return error.UnsupportedStatement;
                        try collectSetCalls(context, context.node(target.expr).a, p, false);
                        if (p.unnest_column == none) p.unnest_column = @intCast(p.count);
                    }
                    for (0..width) |index| try addTarget(context, p, try recordStarField(context, &scope, target.expr, index), try recordStarName(context, &scope, target.expr, index));
                    continue;
                }
                // Set-returning calls anywhere in the target (ProjectSet).
                var set_calls: u8 = 0;
                scope.set_calls = &set_calls;
                if (branch) try typeExpr(context, &scope, target.expr) else try valueExpr(context, &scope, target.expr);
                scope.set_calls = null;
                if (set_calls != 0) {
                    if (q.lock.strength != .none) return error.UnsupportedStatement;
                    try collectSetCalls(context, target.expr, p, false);
                    if (p.unnest_column == none) p.unnest_column = @intCast(p.count);
                }
                const name = if (target.alias) |alias| toName(context, alias) else targetName(context, target.expr);
                try addTarget(context, p, target.expr, name);
            }
            p.width = p.count;
            if (q.having != none) {
                scope.windows=false;
                try typeExpr(context, &scope, q.having);
                try booleanArgument(context, q.having);
                p.having = q.having;
            }
            scope.windows=true;
            var order_refs: [config.columns]OrderRef = undefined;
            for (q.order[0..q.order_count], 0..) |*key, index| order_refs[index] = try orderRef(context, &scope, p, key.expr, "ORDER BY");
            var on_refs: [config.columns]OrderRef = undefined;
            for (q.distinct_on[0..q.distinct_on_count], 0..) |expr_id, index| on_refs[index] = try orderRef(context, &scope, p, expr_id, "DISTINCT ON");
            // Preserve diagnostics before lowering, separately for each output.
            // Child plans are validated later, after output demand is known.
            if(!context.describe_only) {
                var planning=context.*;planning.planning_plan=p;
                const constant_context=&planning;
                for(p.constant_outputs[0..p.width]) |*cell| cell.*=.null_value;
                var state:PlannedValidation=.{};
                var pending:?Error=null;
                for(p.targets[0..p.width],0..) |target,column| {
                    p.prunable[column]=immutableExpression(context,target,true);
                    planning.constant_dependencies=&p.constant_dependencies[column];
                    validateDiscardedConstants(constant_context,target) catch |err| {if(planningControlError(err)) return err;p.planned_targets[column]=err;};
                    if(p.planned_targets[column]==null) {
                        if(p.prunable[column] and (try foldableScalar(constant_context,target))) {
                            if(generatedValue(constant_context,target)) |value_cell| {p.constant_outputs[column]=value_cell;p.constant_known[column]=true;}
                            else |err| {if(planningControlError(err)) return err;p.planned_targets[column]=err;}
                        } else if(p.prunable[column] and context.node(target).planned_null) {p.constant_known[column]=true;p.constant_dependencies[column]=@splat(false);}
                    }
                    planning.constant_dependencies=null;
                    validatePlannedWindowTree(constant_context,&state,target) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                }
                for([_]u16{p.where,p.having}) |expression| validateDiscardedConstants(constant_context,expression) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                for(p.keys[0..p.key_count]) |expression| validateDiscardedConstants(constant_context,expression) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                for(p.sources[0..p.source_count]) |source| validateDiscardedConstants(constant_context,source.on) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                for(order_refs[0..q.order_count]) |ref| if(ref==.expr) {
                    validateDiscardedConstants(constant_context,ref.expr) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                    validatePlannedWindowTree(constant_context,&state,ref.expr) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                };
                for(on_refs[0..q.distinct_on_count]) |ref| if(ref==.expr) {
                    validateDiscardedConstants(constant_context,ref.expr) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                    validatePlannedWindowTree(constant_context,&state,ref.expr) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                };
                window_def=q.window_defs;
                while(window_def!=none):(window_def=context.pool.windows[window_def].next) {
                    validatePlannedWindowSpec(constant_context,&state,&context.pool.windows[window_def]) catch |err| {if(planningControlError(err)) return err;if(pending==null) pending=err;};
                }
                p.planned_checked=true;p.planned_error=pending;
            }
            p.rollup=q.rollup;
            p.grouped = q.rollup or p.key_count != 0 or saw or p.having != none or p.grouping_sets != none;
            if (p.grouped) {
                window_def=q.window_defs;
                while(window_def!=none) : (window_def=context.pool.windows[window_def].next) {
                    const spec=&context.pool.windows[window_def];
                    for(spec.partition[0..spec.partition_count]) |item| try groupify(context,p,item);
                    for(spec.order[0..spec.order_count]) |key| try groupify(context,p,key.expr);
                }
                p.window_aggregate_count=p.agg_count;
                for (p.targets[0..p.count]) |target| try groupify(context, p, target);
                try groupify(context, p, p.having);
                for (order_refs[0..q.order_count]) |ref| if (ref == .expr) try groupify(context, p, ref.expr);
                for (on_refs[0..q.distinct_on_count]) |ref| if (ref == .expr) try groupify(context, p, ref.expr);
                for (0..p.count) |column| {
                    p.tys[column] = context.node(p.targets[column]).ty;
                    p.typmods[column] = outputTypmod(context, p.targets[column]);
                    p.collations[column] = nodeOutputCollation(context, p.targets[column]);
                }
            }
            const plain_distinct = q.distinct and q.distinct_on_count == 0;
            var order: [config.columns]SortKey = undefined;
            for (q.order[0..q.order_count], 0..) |*key, index| {
                const column = try refColumn(context, p, order_refs[index], plain_distinct);
                try orderableType(planColumnType(p, context, column));
                try keyCollation(context, p.targets[column], true);
                order[index] = .{ .column = column, .descending = key.descending, .nulls_first = nullsFirst(key) };
            }
            const order_count = q.order_count;
            if (plain_distinct) {
                p.distinct = .all;
                for (order[0..order_count]) |key| appendKey(p, key);
                for (0..p.count) |column| {
                    try keyCollation(context, p.targets[column], false);
                    try sortableType(p.tys[column]);
                    appendKey(p, .{ .column = @intCast(column), .descending = false, .nulls_first = config.nulls_first_ascending });
                }
            } else if (q.distinct_on_count != 0) {
                p.distinct = .on;
                for (on_refs[0..q.distinct_on_count]) |ref| {
                    const column = try refColumn(context, p, ref, false);
                    try sortableType(planColumnType(p, context, column));
                    try keyCollation(context, p.targets[column], true);
                    var duplicate = false;
                    for (p.distinct_on[0..p.distinct_on_count]) |other| duplicate = duplicate or other == column;
                    if (duplicate) continue;
                    p.distinct_on[p.distinct_on_count] = column;
                    p.distinct_on_count += 1;
                }
                // PostgreSQL transformDistinctOnClause: DISTINCT ON items must
                // be the leading ORDER BY items (42P10 otherwise).
                var skipped = false;
                for (order[0..order_count]) |key| {
                    if (member(p.distinct_on[0..p.distinct_on_count], key.column)) {
                        if (skipped) return error.InvalidColumnReference;
                        appendKey(p, key);
                    } else skipped = true;
                }
                for (p.distinct_on[0..p.distinct_on_count]) |column| {
                    if (hasKey(p, column)) continue;
                    if (skipped) return error.InvalidColumnReference;
                    appendKey(p, .{ .column = column, .descending = false, .nulls_first = config.nulls_first_ascending });
                }
                for (order[0..order_count]) |key| appendKey(p, key);
            } else {
                for (order[0..order_count]) |key| appendKey(p, key);
            }
            try checkCounts(q, p);
            try bindCounts(context, &scope, q, p);
            bindTies(q, p, order[0..order_count]);
            p.constant_source_safe=!q.distinct and q.order_count==0 and !q.limit_present and !q.offset_present;
            try lowerWindows(context,id);
            if (p.window_count != 0 and p.unnest_column != none) return error.UnsupportedStatement;
            if (context.dialect == .tds and !p.grouped and p.window_count == 0) {
                var direct: [config.relations]?Int4Source = @splat(null);
                for (p.sources[0..p.source_count], 0..) |operand, index| {
                    if (operand.group_end != none) {
                        @memset(&direct, null);
                        break;
                    }
                    if (operand.join == .right or operand.join == .full) @memset(direct[0..index], null);
                    if (operand.join == .left or operand.join == .full) continue;
                    if (operand.table) |table| {
                        direct[index] = .{ .table = table };
                    } else if (operand.plan != none) {
                        direct[index] = .{ .query = operand.plan };
                    }
                }
                for (p.targets[0..p.count], 0..) |target, column| if (fixedInt4(context, direct[0..p.source_count], target)) {
                    p.non_null_columns.set(column);
                };
            }
            return id;
        }

        fn containsWindow(context:*const Context,id:u16) bool {
            if(id==none) return false;const n=context.node(id);if(n.window!=none) return true;
            if(n.planned_null) return false;
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery) return false;
            if(containsWindow(context,n.a) or containsWindow(context,n.c)) return true;
            if(listOwner(n.kind)) {var item=n.b;while(item!=none):(item=context.node(item).next) if(containsWindow(context,item)) return true;}
            else if(containsWindow(context,n.b)) return true;
            return false;
        }
        fn safeWindowOperand(context:*const Context,id:u16) bool {
            if(id==none) return false;
            return switch(context.node(id).kind){.column,.null_literal,.bool_literal,.int_literal,.text_literal,.decimal_literal=>true,else=>false};
        }
        fn safeWindowFilter(context:*const Context,id:u16) bool {
            const n=context.node(id);
            return switch(n.kind){
                .column,.null_literal,.bool_literal=>true,
                .test_op=>safeWindowOperand(context,n.a),
                .not_op=>safeWindowFilter(context,n.a),
                .and_op,.or_op=>safeWindowFilter(context,n.a) and safeWindowFilter(context,n.b),
                .binary=>switch(n.op){.eq,.ne,.lt,.le,.gt,.ge,.is_distinct,.is_not_distinct=>safeWindowOperand(context,n.a) and safeWindowOperand(context,n.b),else=>false},
                else=>false,
            };
        }

        fn windowInput(context:*const Context,input:*Plan,id:u16) Error!u16 {
            if(repeatableWindowInput(context,id)) for(input.targets[0..input.count],0..) |old,i| if(sameExpr(context,old,id)) return @intCast(i);
            if(input.count==config.columns) return error.StatementTooComplex;
            const index=input.count;input.count+=1;input.targets[index]=try cloneTree(context,id);input.window_origins[index]=none;
            input.tys[index]=context.node(id).ty;input.typmods[index]=outputTypmod(context,id);
            input.names[index]=literalName("window_input");return @intCast(index);
        }
        // Sort/group clauses reuse equal expressions even when volatile;
        // window value arguments deliberately keep their separate evaluation.
        fn windowKeyInput(context:*const Context,input:*Plan,id:u16,origin:u16) Error!u16 {
            for(input.window_origins[0..input.count],0..) |old,index| if(old==origin) return @intCast(index);
            for(input.targets[0..input.count],0..) |old,index| {
                try context.session.checkpoint();
                if(sameExpr(context,old,id)) return @intCast(index);
            }
            const index=try windowInput(context,input,id);input.window_origins[index]=origin;return index;
        }

        fn lowerWindowTree(context:*const Context,p:*Plan,input:*Plan,id:u16) Error!void {
            if(id==none) return;const n=context.node(id);
            if(n.planned_null) return;
            if(n.kind==.function and n.func==.grouping) {
                const column=try windowInput(context,input,id);const ty=n.ty;const next=n.next;
                n.*=.{.kind=.column,.relation=0,.column=column,.ty=ty,.next=next};return;
            }
            if(n.window!=none) {
                if(p.window_count==config.columns) return error.StatementTooComplex;
                const spec=&context.pool.windows[n.window];
                var win:Window=.{.frame=spec.frame,.start=spec.start,.end=spec.end,.exclude=spec.exclude,.output_node=id};
                const name=toName(context,n.name);
                win.kind=if(types.same(name.slice(),"rank")) .rank else if(types.same(name.slice(),"dense_rank")) .dense_rank else if(types.same(name.slice(),"row_number")) .row_number else if(types.same(name.slice(),"lag")) .lag else if(types.same(name.slice(),"lead")) .lead else if(types.same(name.slice(),"percent_rank")) .percent_rank else if(types.same(name.slice(),"cume_dist")) .cume_dist else if(types.same(name.slice(),"ntile")) .ntile else if(types.same(name.slice(),"first_value")) .first_value else if(types.same(name.slice(),"last_value")) .last_value else if(types.same(name.slice(),"nth_value")) .nth_value else .aggregate;
                if(win.kind==.first_value or win.kind==.last_value or win.kind==.nth_value) {
                    win.offset_repeatable=repeatableFrameInput(context,spec.start.offset) and repeatableFrameInput(context,spec.end.offset);
                    // Value arguments stay lazy at the selected frame row.
                    var item=n.b;var index:usize=0;
                    while(item!=none) : (item=context.node(item).next) {
                        win.offset_repeatable=win.offset_repeatable and repeatableWindowInput(context,item);
                        win.offset_total=win.offset_total and (safeWindowOperand(context,item) or generatedConstant(context,item));
                        if(generatedConstant(context,item)) {
                            const constant=try generatedValue(context,item);
                            if(index==1 and constant!=.null_value and constant.integer<=0) win.offset_total=false;
                        } else if(index==1) win.offset_total=false;
                        const cloned=try cloneTree(context,item);try lowerWindowTree(context,p,input,cloned);
                        if(index==0) win.deferred_arg=cloned else win.offset_arg=cloned;
                        index+=1;
                    }
                    for([_]u16{spec.start.offset,spec.end.offset}) |bound| if(bound!=none) {
                        if(generatedConstant(context,bound)) {
                            const v=try generatedValue(context,bound);
                            if(v==.null_value or v.integer<0) win.offset_total=false;
                        } else win.offset_total=false;
                    };
                    // Reuse the bounded frame resolver without aggregate state.
                    switch(win.frame) {
                        .full=>{win.frame=.rows;win.start=.{.kind=.unbounded_preceding};win.end=.{.kind=.unbounded_following};},
                        .rows_prefix=>{win.frame=.rows;win.start=.{.kind=.unbounded_preceding};win.end=.{.kind=.current_row};},
                        .default=>{if(spec.order_count==0){win.frame=.rows;win.end=.{.kind=.unbounded_following};}else win.frame=.range;},
                        else=>{},
                    }
                } else if(win.kind==.lag or win.kind==.lead) {
                    win.offset_repeatable=repeatableFrameInput(context,spec.start.offset) and repeatableFrameInput(context,spec.end.offset);
                    // Value is evaluated at the selected row; offset/default
                    // at the current row, with default only outside partition.
                    // Fold immutable constants first, like the native planner.
                    var item=n.b;var index:usize=0;
                    while(item!=none) : (item=context.node(item).next) {
                        win.offset_repeatable=win.offset_repeatable and repeatableWindowInput(context,item);
                        win.offset_total=win.offset_total and (safeWindowOperand(context,item) or generatedConstant(context,item));
                        if(generatedConstant(context,item)) _=try generatedValue(context,item);
                        const cloned=try cloneTree(context,item);
                        try lowerWindowTree(context,p,input,cloned);
                        switch(index){0=>win.deferred_arg=cloned,1=>win.offset_arg=cloned,2=>win.default_arg=cloned,else=>unreachable}
                        index+=1;
                    }
                } else if(win.kind==.ntile) {
                    win.offset_repeatable=repeatableWindowInput(context,n.b);
                    win.offset_total=false;
                    if(generatedConstant(context,n.b)) {
                        const bucket=try generatedValue(context,n.b);
                        win.offset_total=bucket==.null_value or bucket.integer>0;
                    }
                    win.deferred_arg=try cloneTree(context,n.b);
                    try lowerWindowTree(context,p,input,win.deferred_arg);
                } else if(win.kind==.aggregate and (n.agg==.array_agg or n.agg==.string_agg)) {
                    // B11 wave 4: array_agg / string_agg over the frame rows,
                    // evaluated lazily; every frame uses the bounded resolver.
                    win.offset_repeatable=repeatableWindowInput(context,n.b) and repeatableWindowInput(context,context.node(n.b).next) and repeatableWindowInput(context,n.c) and repeatableFrameInput(context,spec.start.offset) and repeatableFrameInput(context,spec.end.offset);
                    win.deferred_arg=try cloneTree(context,n.b);try lowerWindowTree(context,p,input,win.deferred_arg);
                    if(n.agg==.string_agg) {win.second_arg=try cloneTree(context,context.node(n.b).next);try lowerWindowTree(context,p,input,win.second_arg);}
                    win.aggregate=.{.kind=n.agg,.arg=none,.filter=none,.distinct=false,.arg_ty=context.node(n.b).ty,.ty=n.ty};
                    if(n.c!=none) {win.deferred_filter=try cloneTree(context,n.c);try lowerWindowTree(context,p,input,win.deferred_filter);}
                    switch(win.frame) {
                        .full=>{win.frame=.rows;win.start=.{.kind=.unbounded_preceding};win.end=.{.kind=.unbounded_following};},
                        .rows_prefix=>{win.frame=.rows;win.start=.{.kind=.unbounded_preceding};win.end=.{.kind=.current_row};},
                        .default=>{if(spec.order_count==0){win.frame=.rows;win.end=.{.kind=.unbounded_following};}else win.frame=.range;},
                        else=>{},
                    }
                } else if(win.kind==.aggregate) {
                    win.offset_repeatable=repeatableWindowInput(context,n.b) and repeatableWindowInput(context,n.c) and repeatableFrameInput(context,spec.start.offset) and repeatableFrameInput(context,spec.end.offset);
                    // For a full unsorted partition, input projection evaluates
                    // argument columns together, preserving per-row interleaving.
                    // Only accumulators with no failure/side effect qualify.
                    const total_accumulator=n.agg==.count or n.agg==.count_star or n.agg==.min or n.agg==.max or n.agg==.bool_and or n.agg==.bool_or;
                    win.materialized_full=total_accumulator and spec.partition_count==0 and spec.order_count==0 and n.c==none and (spec.frame==.full or spec.frame==.default) and repeatableFrameInput(context,spec.start.offset) and repeatableFrameInput(context,spec.end.offset);
                    // PostgreSQL folds immutable constant inputs before a
                    // FILTER/frame can discard them; never execute volatile
                    // or session-dependent expressions during binding.
                    if(generatedConstant(context,n.b)) _=try generatedValue(context,n.b);
                    if(generatedConstant(context,n.c)) _=try generatedValue(context,n.c);
                    if(n.agg!=.count_star) {
                        const arg=context.node(n.b);
                        const bounded=spec.frame==.rows or spec.frame==.groups or spec.frame==.range;
                        const simple=arg.kind==.column or arg.kind==.null_literal or arg.kind==.int_literal or arg.kind==.bool_literal or arg.kind==.text_literal or arg.kind==.decimal_literal;
                        if((bounded or n.c!=none or (!repeatableWindowInput(context,n.b) and !win.materialized_full)) and !simple) {
                            win.deferred_arg=try cloneTree(context,n.b);try lowerWindowTree(context,p,input,win.deferred_arg);
                        } else win.argument=try windowInput(context,input,n.b);
                    }
                    win.aggregate=.{.kind=n.agg,.arg=none,.filter=none,.distinct=false,.arg_ty=if(n.b==none) .unknown else context.node(n.b).ty,.ty=n.ty};
                    if(n.c!=none) {
                        if(safeWindowFilter(context,n.c)) win.filter_column=try windowInput(context,input,n.c)
                        else {win.deferred_filter=try cloneTree(context,n.c);try lowerWindowTree(context,p,input,win.deferred_filter);}
                    }
                }
                for(spec.partition[0..spec.partition_count],0..) |item,key_index| {
                    win.mutable_keys=win.mutable_keys or !repeatableWindowInput(context,item);
                    win.partition[win.partition_count]=try windowKeyInput(context,input,item,spec.partition_origin[key_index]);win.partition_count+=1;
                }
                for(spec.order[0..spec.order_count],0..) |key,key_index| {
                    win.mutable_keys=win.mutable_keys or !repeatableWindowInput(context,key.expr);
                    win.order[win.order_count]=.{.column=try windowKeyInput(context,input,key.expr,spec.order_origin[key_index]),.descending=key.descending,.nulls_first=nullsFirst(&key)};win.order_count+=1;
                }
                const next=n.next;const ty=n.ty;
                n.*=.{.kind=.column,.relation=0,.ty=ty,.next=next};
                p.windows[p.window_count]=win;p.window_count+=1;return;
            }
            if((n.kind==.column or n.kind==.catalog_tableoid) and n.level==0) {
                const column=try windowInput(context,input,id);n.kind=.column;n.relation=0;n.column=column;return;
            }
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery or n.kind==.in_subquery) {
                if(plansOf(context).items[@intCast(n.integer)].correlated) return error.UnsupportedStatement;
                if(n.kind!=.in_subquery) return;
            }
            try lowerWindowTree(context,p,input,n.a);try lowerWindowTree(context,p,input,n.c);
            if(listOwner(n.kind)) {var item=n.b;while(item!=none):(item=context.node(item).next) try lowerWindowTree(context,p,input,item);}
            else try lowerWindowTree(context,p,input,n.b);
        }
        /// A final order already supplied by WindowAgg needs no blocking
        /// sort. Match the exact prefix that windowOutput can project after
        /// LIMIT; reject uncertain demand for throwing/volatile expressions.
        fn offsetPrefixOrder(context:*const Context,p:*const Plan,win:*const Window) bool {
            if(p.distinct!=.none or p.order_count>win.partition_count+win.order_count) return false;
            for(p.order[0..p.order_count],0..) |key,index| {
                const target=context.node(p.targets[key.column]);
                if(target.kind!=.column or target.level!=0 or target.relation!=0) return false;
                const expected:SortKey=if(index<win.partition_count)
                    .{.column=win.partition[index],.descending=false,.nulls_first=false}
                    else win.order[index-win.partition_count];
                if(target.column!=expected.column or key.descending!=expected.descending or key.nulls_first!=expected.nulls_first) return false;
            }
            if(p.order_count!=0) for(p.targets[0..p.width],0..) |id,index| {
                const kind=context.node(id).kind;
                if(!p.window_late[index] and kind!=.column and kind!=.null_literal and kind!=.bool_literal and kind!=.int_literal and kind!=.text_literal and kind!=.decimal_literal) return false;
            };
            return true;
        }

        fn lowerWindows(context:*const Context,id:u16) Error!void {
            const plans=plansOf(context);const p=&plans.items[id];var active=false;
            for(p.targets[0..p.width]) |target| active=active or containsWindow(context,target);
            if(!active) return;
            for(p.targets[0..p.width]) |target| {if(generatedConstant(context,target)) _=try generatedValue(context,target);}
            const child=try plans.add();const input=&plans.items[child];input.*=p.*;
            input.planned_checked=true;input.planned_error=null;input.planned_targets=@splat(null);input.constant_known=@splat(false);
            input.count=0;input.width=0;input.window_count=0;input.order_count=0;input.distinct=.none;
            input.limit=0xffffffffffffffff;input.offset=0;
            for(p.targets[0..p.width]) |*target| {
                target.*=try cloneTree(context,target.*);try lowerWindowTree(context,p,input,target.*);
            }
            input.width=input.count+p.window_count;
            for(p.windows[0..p.window_count],0..) |*win,index| {
                win.result=@intCast(input.count+index);context.node(win.output_node).column=win.result;
                input.targets[win.result]=try context.pool.add(.{.kind=.null_literal,.ty=.unknown,.constant=true});
            }
            for(p.targets[0..p.width],0..) |target,index| p.window_late[index]=!repeatableWindowInput(context,target);
            for(p.windows[0..p.window_count]) |*win| {
                if(p.limit!=0 and win.mutable_keys) for(p.window_late[0..p.width]) |late| {if(late) return error.UnsupportedStatement;};
                if(win.kind==.aggregate) {
                    if(p.limit!=0 and !win.offset_repeatable) {
                        const full=win.frame==.full or (win.frame==.default and win.order_count==0);
                        if(p.window_count!=1) {
                            for(p.windows[0..p.window_count]) |other| if(!other.materialized_full) return error.UnsupportedStatement;
                        } else if(p.limit!=0xffffffffffffffff and (!full or win.partition_count!=0)) return error.UnsupportedStatement;
                        for(p.window_late[0..p.width]) |late| if(late) return error.UnsupportedStatement;
                    }
                    continue;
                }
                if(win.kind!=.lag and win.kind!=.lead and win.kind!=.ntile and win.kind!=.first_value and win.kind!=.last_value and win.kind!=.nth_value) continue;
                win.offset_prefix=p.window_count==1 and offsetPrefixOrder(context,p,win);
                if(p.limit==0 or (win.offset_repeatable and win.offset_total)) continue;
                if(p.window_count!=1 or (p.limit!=0xffffffffffffffff and !win.offset_prefix)) return error.UnsupportedStatement;
                for(p.window_late[0..p.width]) |late| if(late) return error.UnsupportedStatement;
            }
            p.source_count=1;p.sources[0]=.{.plan=child};p.where=none;p.grouped=false;p.rollup=false;p.key_count=0;p.agg_count=0;p.window_aggregate_count=0;p.having=none;
            p.grouping_sets=none;
        }

        fn member(list: []const u16, column: u16) bool {
            for (list) |item| if (item == column) return true;
            return false;
        }

        fn hasKey(p: *const Plan, column: u16) bool {
            for (p.order[0..p.order_count]) |key| if (key.column == column) return true;
            return false;
        }

        /// Appends a sort key unless its column already sorts earlier.
        fn appendKey(p: *Plan, key: SortKey) void {
            if (hasKey(p, key.column)) return;
            p.order[p.order_count] = key;
            p.order_count += 1;
        }

        fn columnType(context: *const Context, definition: *const Ast.ColumnDef) types.DataType {
            const plain_integer: types.DataType = if (context.legacy or context.dialect != .postgres) integer_type else .integer32;
            return switch (definition.type_name) {
                .int4 => plain_integer,
                else => types.dataTypeOf(definition.type_name),
            };
        }

        pub fn bind(context: *const Context, statement: *const Ast.Statement) Error!Bound {
            var bound: Bound = undefined;
            try bindInto(context, statement, &bound);
            return bound;
        }

        /// Bind into caller-owned storage. The result is usable after success.
        pub fn bindInto(context: *const Context, statement: *const Ast.Statement, bound: *Bound) Error!void {
            try bindStatement(context, statement, bound);
            // Parent LIMIT/filter/joins can stop demand for a nested WindowAgg.
            // Until execution propagates that demand, nonrepeatable offset
            // windows are only safe in the root query plan.
            const query_root: ?u16 = switch (bound.*) { .query => |root| root, else => null };
            if(context.plans) |plans| for(plans.items[0..plans.len],0..) |*plan,index| {
                for(plan.windows[0..plan.window_count]) |win| if(plan.limit!=0 and (win.mutable_keys or !win.offset_repeatable or !win.offset_total)) {
                    if (query_root == null or query_root.? != index) return error.UnsupportedStatement;
                };
            };
            if(context.describe_only) return;
            try planOutputDemand(context,bound);
            try validatePlannedExpressions(context,bound);
        }

        fn demandOutput(context:*const Context,plan_id:u16,column:?usize,changed:*bool) void {
            if(plan_id==none) return;
            const p=&plansOf(context).items[plan_id];
            if(!p.demanded) {p.demanded=true;changed.*=true;}
            if(column) |i| if(i<p.width and !p.required[i]) {p.required[i]=true;changed.*=true;};
        }
        fn demandAll(context:*const Context,plan_id:u16,changed:*bool) void {
            if(plan_id==none) return;
            demandOutput(context,plan_id,null,changed);
            for(0..plansOf(context).items[plan_id].width) |i| demandOutput(context,plan_id,i,changed);
        }
        fn demandExpr(context:*const Context,owner:u16,id:u16,changed:*bool) Error!void {
            if(id==none) return;
            const n=context.node(id);
            if(n.planned_null) return;
            if(n.kind==.column) {
                if(owner!=none and n.level==0) {
                    const p=&plansOf(context).items[owner];
                    if(p.grouped and n.relation==group_relation) {
                        if(n.column>=p.key_count) {
                            const index=n.column-p.key_count;
                            if(index<p.agg_count and !p.aggregate_required[index]) {p.aggregate_required[index]=true;changed.*=true;}
                        }
                    } else if(n.relation<p.source_count) demandOutput(context,p.sources[n.relation].plan,n.column,changed);
                }
                return;
            }
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery or n.kind==.in_subquery) {
                demandAll(context,@intCast(n.integer),changed);
                if(n.kind==.in_subquery) try demandExpr(context,owner,n.a,changed);
                return;
            }
            if(n.kind==.case_expr) {
                try demandExpr(context,owner,n.a,changed);
                var known=n.a==none or (try foldableScalar(context,n.a));
                const operand=if(n.a!=none and known) generatedValue(context,n.a) catch |err| blk:{if(planningControlError(err)) return err;known=false;break :blk V.Cell.null_value;} else V.Cell.null_value;
                var arm=n.b;
                while(arm!=none):(arm=context.node(arm).next) {
                    const entry=context.node(arm);try demandExpr(context,owner,entry.a,changed);
                    if(known and (try foldableScalar(context,entry.a))) {
                        const candidate=generatedValue(context,entry.a) catch |err| {if(planningControlError(err)) return err;try demandExpr(context,owner,entry.b,changed);continue;};
                        const hit=if(n.a==none) candidate==.boolean and candidate.boolean else E.compareOp(.eq,&operand,&candidate)==true;
                        if(!hit) continue;
                        try demandExpr(context,owner,entry.b,changed);return;
                    }
                    try demandExpr(context,owner,entry.b,changed);
                }
                return demandExpr(context,owner,n.c,changed);
            }
            if(n.kind==.and_op or n.kind==.or_op) {
                try demandExpr(context,owner,n.a,changed);
                if(constantTruth(context,n.a) catch |err| blk:{if(planningControlError(err)) return err;break :blk null;}) |v| if(v==.boolean and v.boolean==(n.kind==.or_op)) return;
                return demandExpr(context,owner,n.b,changed);
            }
            if(n.kind==.coalesce) {
                var item=n.b;while(item!=none):(item=context.node(item).next) {
                    try demandExpr(context,owner,item,changed);
                    if((try foldableScalar(context,item)) and (generatedValue(context,item) catch |err| blk:{if(planningControlError(err)) return err;break :blk V.Cell.null_value;})!=.null_value) return;
                }
                return;
            }
            try demandExpr(context,owner,n.a,changed);try demandExpr(context,owner,n.c,changed);
            if(listOwner(n.kind)) {var item=n.b;while(item!=none):(item=context.node(item).next) try demandExpr(context,owner,item,changed);}
            else try demandExpr(context,owner,n.b,changed);
        }
        fn planOutputDemand(context:*const Context,bound:*const Bound) Error!void {
            const plans=context.plans orelse return;
            // Correlation, windows and set operations retain conservative
            // dependencies; plain derived outputs can be suppressed without changing
            // width, column numbering, bags or row cardinality.
            var conservative=bound.*!=.query;
            for(plans.items[0..plans.len]) |*p| conservative=conservative or p.correlated;
            // B11 composition plans keep every output (no demand pruning).
            for(plans.items[0..plans.len]) |*p| conservative=conservative or p.values!=none or p.general_join or p.limit_expr!=none or p.offset_expr!=none or p.with_ties or p.grouping_sets!=none or p.function!=none or p.unnest_column!=none or (p.source_count!=0 and p.sources[0].sample_method!=0);
            for(plans.ctes[0..plans.cte_len]) |*def| conservative=conservative or def.search or def.cycle or def.dml!=no_dml;
            for(plans.items[0..plans.len]) |*p| {p.demanded=conservative;p.required=@splat(conservative);p.aggregate_required=@splat(conservative);}
            if(conservative) return;
            var cte_references:[config.ctes]usize=@splat(0);
            for(plans.items[0..plans.len]) |*consumer| for(consumer.sources[0..consumer.source_count]) |source| {if(source.cte!=no_cte) cte_references[source.cte]+=1;};
            var changed=true;demandAll(context,bound.query,&changed);
            while(changed) {
                changed=false;try context.session.checkpoint();
                for(plans.items[0..plans.len],0..) |*p,index| {
                    if(!p.demanded) continue;
                    const owner:u16=@intCast(index);
                    for(0..p.window_aggregate_count) |i| if(!p.aggregate_required[i]) {p.aggregate_required[i]=true;changed=true;};
                    if(p.set_op!=.none) {demandAll(context,p.left,&changed);demandAll(context,p.right,&changed);continue;}
                    var planning=context.*;planning.planning_plan=p;const demand_context=&planning;
                    const barrier=p.window_count!=0;
                    for(0..p.width) |i| if(barrier or p.distinct!=.none or !p.prunable[i]) demandOutput(context,owner,i,&changed);
                    for(p.order[0..p.order_count]) |key| demandOutput(context,owner,key.column,&changed);
                    for(p.sources[0..p.source_count]) |source| {
                        var materialized=false;
                        if(source.cte!=no_cte) {
                            materialized=cte_references[source.cte]>1 or plans.ctes[source.cte].recursive;
                        }
                        if(barrier or materialized) demandAll(context,source.plan,&changed) else demandOutput(context,source.plan,null,&changed);
                        try demandExpr(demand_context,owner,source.on,&changed);
                    }
                    for(p.targets[0..p.width],0..) |expression,i| if(p.required[i]) try demandExpr(demand_context,owner,expression,&changed);
                    for(p.keys[0..p.key_count]) |expression| try demandExpr(demand_context,owner,expression,&changed);
                    for(p.aggs[0..p.agg_count],0..) |agg,i| if(p.aggregate_required[i]) {try demandExpr(demand_context,owner,agg.arg,&changed);try demandExpr(demand_context,owner,agg.filter,&changed);};
                    try demandExpr(demand_context,owner,p.where,&changed);try demandExpr(demand_context,owner,p.having,&changed);
                    for(p.windows[0..p.window_count]) |win| {
                        for([_]u16{win.deferred_arg,win.deferred_filter,win.offset_arg,win.default_arg,win.start.offset,win.end.offset}) |expression| try demandExpr(demand_context,owner,expression,&changed);
                    }
                }
            }
        }

        const PlannedValidation=struct { plans:[config.subqueries]bool=@splat(false) };

        // Window clauses are planned independently of CASE and even when an
        // unused named specification produces no WindowAgg. Its value/filter
        // arguments, in contrast, stay attached to the owning expression.
        fn validatePlannedWindowSpec(context:*const Context,seen:*PlannedValidation,spec:*const Ast.Window) Error!void {
            for(spec.partition[0..spec.partition_count]) |id| try validatePlannedTree(context,seen,id);
            for(spec.order[0..spec.order_count]) |key| try validatePlannedTree(context,seen,key.expr);
            try validatePlannedTree(context,seen,spec.start.offset);try validatePlannedTree(context,seen,spec.end.offset);
        }

        fn validatePlannedWindowTree(context:*const Context,seen:*PlannedValidation,id:u16) Error!void {
            if(id==none) return;const n=context.node(id);
            if(n.window!=none) try validatePlannedWindowSpec(context,seen,&context.pool.windows[n.window]);
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery or n.kind==.in_subquery) return;
            try validatePlannedWindowTree(context,seen,n.a);try validatePlannedWindowTree(context,seen,n.c);
            if(listOwner(n.kind)) {
                var item=n.b;while(item!=none):(item=context.node(item).next) try validatePlannedWindowTree(context,seen,item);
            } else try validatePlannedWindowTree(context,seen,n.b);
        }

        fn containsPlannedNull(context: *const Context, id: u16) bool {
            if(id==none) return false;
            const n=context.node(id);
            if(n.planned_null) return true;
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery or n.kind==.in_subquery) return true;
            if(containsPlannedNull(context,n.a) or containsPlannedNull(context,n.c)) return true;
            if(listOwner(n.kind)) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) if(containsPlannedNull(context,item)) return true;
            } else if(containsPlannedNull(context,n.b)) return true;
            return false;
        }

        /// Runs after semantic binding over live roots, preserving immutable
        /// diagnostics and reachable scalar plans. Known-NULL calls retain
        /// argument diagnostics without executing volatile/runtime children.
        /// CASE/COALESCE and boolean reachability precede detached execution.
        fn validatePlannedTree(context: *const Context, seen:*PlannedValidation, id: u16) Error!void {
            try validateDiscardedConstants(context,id);
            if(!containsPlannedNull(context,id)) return;
            try context.session.checkpoint();
            const n=context.node(id);
            if(n.planned_null) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) try validateDiscardedConstants(context,item);
                return;
            }
            if(n.kind==.scalar_subquery or n.kind==.exists_subquery or n.kind==.in_subquery) {
                if(n.kind==.in_subquery) try validatePlannedTree(context,seen,n.a);
                return validatePlannedPlan(context,seen,@intCast(n.integer));
            }
            const eval_context=planningEvalContext(context);
            if(n.kind==.case_expr) {
                try validatePlannedTree(context,seen,n.a);
                const known=n.a==none or (try foldableScalar(context,n.a));
                const operand=if(n.a!=none and known) try E.eval(&eval_context,n.a) else V.Cell.null_value;
                var arm=n.b;
                while(arm!=none):(arm=context.node(arm).next) {
                    const entry=context.node(arm);
                    try validatePlannedTree(context,seen,entry.a);
                    if(known and (try foldableScalar(context,entry.a))) {
                        const candidate=try E.eval(&eval_context,entry.a);
                        const hit=if(n.a==none) candidate==.boolean and candidate.boolean else E.compareOp(.eq,&operand,&candidate)==true;
                        if(!hit) continue;
                        try validatePlannedTree(context,seen,entry.b);return;
                    }
                    try validatePlannedTree(context,seen,entry.b);
                }
                return validatePlannedTree(context,seen,n.c);
            }
            if(n.kind==.coalesce) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) {
                    try validatePlannedTree(context,seen,item);
                    if((try foldableScalar(context,item)) and (try E.eval(&eval_context,item))!=.null_value) return;
                }
                return;
            }
            try validatePlannedTree(context,seen,n.a);try validatePlannedTree(context,seen,n.c);
            if(listOwner(n.kind)) {
                var item=n.b;
                while(item!=none):(item=context.node(item).next) try validatePlannedTree(context,seen,item);
            } else try validatePlannedTree(context,seen,n.b);
        }

        fn validatePlannedReturning(context:*const Context,seen:*PlannedValidation, returning:*const Returning) Error!void {
            for(returning.targets[0..returning.count]) |target| try validatePlannedTree(context,seen,target);
        }

        fn validatePlannedStored(context:*const Context,seen:*PlannedValidation, table:usize, ids:*const [config.columns]u16) Error!void {
            for(ids,0..) |id,column| if(id!=none) {
                var sub=context.*;
                sub.source=context.tables[table].columns[column].expression.slice();
                try validatePlannedTree(&sub,seen,id);
            };
        }

        fn validatePlannedUpdate(context:*const Context,seen:*PlannedValidation, update:*const Update) Error!void {
            for(update.values) |id| try validatePlannedTree(context,seen,id);
            try validatePlannedTree(context,seen,update.where);
            try validatePlannedStored(context,seen,update.table,&update.defaults);
            try validatePlannedStored(context,seen,update.table,&update.generated);
            try validatePlannedReturning(context,seen,&update.returning);
        }

        fn validatePlannedPlan(context:*const Context,seen:*PlannedValidation,plan_id:u16) Error!void {
            if(plan_id==none or seen.plans[plan_id]) return;
            seen.plans[plan_id]=true;
            const p=&plansOf(context).items[plan_id];
            if(!p.demanded) return;
            var planning=context.*;planning.planning_plan=p;const constant_context=&planning;
            if(p.planned_checked) {
                // CTE materialization is known only after all consumers bind.
                // Plain target trees remain intact, so refresh these diagnostics
                // before clauses while keeping original pre-lowering group/window errors.
                if(!p.grouped and p.window_count==0) for(p.targets[0..p.width],0..) |id,column| if(p.required[column]) try validateDiscardedConstants(constant_context,id);
                for(p.planned_targets[0..p.width],0..) |pending,column| if(p.required[column]) {if(pending) |err| return err;};
                if(p.planned_error) |err| return err;
            }
            try validatePlannedPlan(context,seen,p.left);try validatePlannedPlan(context,seen,p.right);
            if(p.set_op!=.none) return;
            for(p.sources[0..p.source_count]) |source| try validatePlannedPlan(context,seen,source.plan);
            for(p.targets[0..p.width],0..) |id,column| if(p.required[column]) try validatePlannedTree(constant_context,seen,id);
            for(p.keys[0..p.key_count]) |id| try validatePlannedTree(constant_context,seen,id);
            if(!p.planned_checked) for(p.aggs[0..p.agg_count]) |agg| {try validatePlannedTree(constant_context,seen,agg.arg);try validatePlannedTree(constant_context,seen,agg.filter);};
            for(p.sources[0..p.source_count]) |source| try validatePlannedTree(constant_context,seen,source.on);
            try validatePlannedTree(constant_context,seen,p.where);try validatePlannedTree(constant_context,seen,p.having);
            if(!p.planned_checked) for(p.windows[0..p.window_count]) |win| {
                for([_]u16{win.deferred_arg,win.deferred_filter,win.offset_arg,win.default_arg,win.start.offset,win.end.offset}) |id| try validatePlannedTree(constant_context,seen,id);
            };
        }

        fn validatePlannedExpressions(context:*const Context, bound:*const Bound) Error!void {
            var state:PlannedValidation=.{};const seen=&state;
            switch(bound.*) {
                .query=>|root| try validatePlannedPlan(context,seen,root),
                .select=>|*select| {
                    for(select.targets[0..select.count]) |id| try validatePlannedTree(context,seen,id);
                    for(select.order[0..select.order_count]) |key| try validatePlannedTree(context,seen,key.expr);
                    try validatePlannedTree(context,seen,select.where);
                },
                .insert=>|*insert| {
                    try validatePlannedPlan(context,seen,insert.plan);
                    var row=insert.rows;
                    while(row!=none):(row=context.node(row).next) {
                        var item=context.node(row).b;
                        while(item!=none):(item=context.node(item).next) try validatePlannedTree(context,seen,item);
                    }
                    try validatePlannedStored(context,seen,insert.table,&insert.defaults);
                    try validatePlannedStored(context,seen,insert.table,&insert.generated);
                    if(insert.conflict.action==.update) try validatePlannedUpdate(context,seen,&insert.conflict.update);
                    try validatePlannedReturning(context,seen,&insert.returning);
                },
                .update=>|*update| try validatePlannedUpdate(context,seen,update),
                .delete=>|*delete| {try validatePlannedTree(context,seen,delete.where);try validatePlannedReturning(context,seen,&delete.returning);},
                else=>{},
            }
        }

        fn validateDiscardedRows(context: *const Context) Error!void {
            if (!context.pool.discarded_row_constants) return;
            for (context.pool.nodes[0..context.pool.len]) |*n| {
                if (n.kind != .row_compare or n.a == none or n.integer < 0) continue;
                var sub = context.*;
                if (n.integer > 0) {
                    const owner: usize = @intCast(n.integer - 1);
                    sub.source = context.tables[owner / config.columns].columns[owner % config.columns].expression.slice();
                }
                try validateDiscardedConstants(&sub, n.a);
            }
        }

        /// Validate generated expressions after the candidate schema exists in
        /// caller-owned table storage, before the CREATE transaction publishes.
        pub fn validateGenerated(context: *const Context, index: usize) Error!void {
            const entry = &context.tables[index];
            for (entry.columns[0..entry.column_count], 0..) |*column, position| {
                if (column.default_kind == .generated) _ = try bindExpressionText(context, column, index, storedSource(index, position));
            }
            try validateDiscardedRows(context);
        }

        fn plainTableDefinition(create: *const Ast.CreateTable) bool {
            // A temporary table is owned like a permanent one (F531): its
            // owner record is never durable.
            if (create.as_query != none or create.like != null or create.inherits != null or
                create.partition_by != .none or create.partition_of != null) return false;
            // Column defaults, CHECK and FOREIGN KEY need no ownership
            // model beyond the table's (privileges lane: REFERENCES is
            // checked after binding); owned sequences (SERIAL, identity)
            // follow the table's owner (wave 6).
            for (create.columns[0..create.count]) |*column| {
                switch (column.default_kind) {
                    .none, .default, .generated, .identity_always, .identity_by_default => {},
                    else => return false,
                }
            }
            for (create.constraints[0..create.constraint_count]) |*constraint| {
                if (constraint.kind != .primary and constraint.kind != .unique and constraint.kind != .foreign and constraint.kind != .check) return false;
            }
            return true;
        }

        /// Row-security quals of an UPDATE / DELETE target: bound without
        /// recording column reads (PostgreSQL's security quals need no
        /// SELECT), then AND-ed before the statement's WHERE.
        fn withSecurity(context: *const Context, scope: *const Scope, where: u16, security: u16) Error!u16 {
            if (security == none) return where;
            var exempt = context.*;
            exempt.column_reads = null;
            const quals = try bindWhere(&exempt, scope, security);
            if (where == none) return quals;
            return context.pool.add(.{ .kind = .and_op, .a = quals, .b = where, .ty = .boolean });
        }

        inline fn setBound(bound: *Bound, comptime kind: std.meta.Tag(Bound), payload: @FieldType(Bound, @tagName(kind))) void {
            bound.* = @unionInit(Bound, @tagName(kind), payload);
        }

        inline fn setBoundValue(bound: *Bound, payload: Bound) void {
            bound.* = payload;
        }

        fn bindStatement(context: *const Context, statement: *const Ast.Statement, bound: *Bound) Error!void {
            if (context.plans) |plans| if (!context.nested_dml) plans.reset();
            // Compile each alternative with its own scratch frame and
            // pass the same result slot through the dispatcher.
            const Handler = *const fn (*const Context, *const Ast.Statement, *Bound) Error!void;
            const handler: Handler = switch (std.meta.activeTag(statement.*)) {
                inline else => |kind| &StatementBinder(kind).run,
            };
            return handler(context, statement, bound);
        }

        fn StatementBinder(comptime kind: std.meta.Tag(Ast.Statement)) type {
            return struct {
                fn run(context: *const Context, statement: *const Ast.Statement, bound: *Bound) Error!void {
                    return bindStatementKind(kind, context, statement, bound);
                }
            };
        }

        inline fn bindStatementKind(comptime kind: std.meta.Tag(Ast.Statement), context: *const Context, statement: *const Ast.Statement, bound: *Bound) Error!void {
            switch (kind) {
                .create_table => {
                    const create = &statement.create_table;
                    const table_name = toName(context, create.name);
                    const postgres_acl = context.dialect == .postgres and context.namespace_create != null;
                    const namespace = try creationNamespace(context, create.schema, create.temporary, !postgres_acl);
                    // System namespaces are not writable here.
                    if (namespace == catalog.catalog_namespace or namespace == catalog.information_namespace or namespace == catalog.toast_namespace) return error.UnsupportedStatement;
                    // ON COMMIT belongs to temporary tables (42P16, F531).
                    if (create.on_commit != null and (context.temp_namespace == 0 or namespace != context.temp_namespace)) return error.InvalidTableDefinition;
                    const plain = plainTableDefinition(create);
                    if (postgres_acl) {
                        const privilege = context.namespace_create.?;
                        privilege.check(privilege.ptr, context.session.role, namespace, context.snapshot, plain) catch |err| {
                            if (create.schema) |qualifier| return amendAt(context, err, identStart(qualifier));
                            return err;
                        };
                    }
                    if (context.catalog.findIn(namespace, table_name.slice(), context.snapshot) != null) {
                        const described = relationExists(context, table_name.slice(), create.if_not_exists);
                        if (create.if_not_exists) return setBound(bound, .noop, if (create.as_query != none) .create_table_as else .create_table);
                        return described;
                    }
                    // PRIMARY KEY and UNIQUE create an index through a lookup
                    // of the newly created relation. PostgreSQL requires USAGE
                    // for that lookup, after an IF NOT EXISTS early return.
                    if (postgres_acl) {
                        var index_lookup = false;
                        for (create.columns[0..create.count]) |*column| index_lookup = index_lookup or column.primary_key;
                        for (create.constraints[0..create.constraint_count]) |*constraint| {
                            index_lookup = index_lookup or constraint.kind == .primary or constraint.kind == .unique;
                        }
                        if (index_lookup) _ = try qualifierNamespace(context, create.schema);
                    }
                    if (create.invalid_definition) return error.Syntax;
                    const on_commit: u8 = if (create.on_commit) |action| @intFromEnum(action) else 0;
                    if (create.as_query != none or create.partition_of != null) {
                        var bound_create = if (create.partition_of) |parent| try bindPartitionOf(context, create, table_name, namespace, parent) else try bindCreateAs(context, create, table_name, namespace);
                        if (bound_create == .create_table) bound_create.create_table.extras.on_commit = on_commit;
                        return setBoundValue(bound, bound_create);
                    }
                    if (create.inherits != null and (create.like != null or create.partition_by != .none)) return error.UnsupportedStatement;
                    var out: Create = .{ .name = table_name, .columns = @splat(.{}), .count = create.count, .namespace = namespace, .plain_definition = plain };
                    if (namespace != catalog.public_namespace) for (create.columns[0..create.count]) |*definition| {
                        if (definition.default_kind == .mysql_auto_increment) return error.UnsupportedStatement;
                    };
                    for (create.columns[0..create.count], 0..) |*definition, index| {
                        var column: V.Column = .{ .name = toName(context, definition.name), .not_null = definition.not_null, .primary_key = definition.primary_key, .typmod = definition.typmod, .default_kind = definition.default_kind, .virtual = definition.virtual };
                        for (out.columns[0..index]) |*previous|
                            if (types.same(previous.name.slice(), column.name.slice())) return fail(context, error.DuplicateColumn).message("column \"{s}\" specified more than once", .{column.name.slice()}).raise();
                        column.data_type = columnType(context, definition);
                        if (column.data_type == .record or types.elementData(column.data_type) == .record) try userColumnType(context, definition, &column);
                        try columnAttributes(context, table_name, definition, &column);
                        if (column.data_type == .mysql_bigint_unsigned and
                            (context.dialect != .mysql or !types.validTypeTypmod(config, column.data_type, column.typmod) or
                                definition.default_kind != .none or create.partition_by != .none or create.inherits != null))
                            return error.UnsupportedStatement;
                        if (definition.primary_key and column.data_type == .json) return error.UndefinedFunction;
                        const text = definition.expression.slice(context.source);
                        if (text.len > config.text_bytes) return error.TextCapacity;
                        column.expression.len = text.len;
                        @memcpy(column.expression.bytes[0..text.len], text);
                        if (definition.serial != 0) {
                            // PostgreSQL: multiple default values (42601).
                            if (definition.default_kind != .none) return error.Syntax;
                            const seq_name = try serialSequence(context, &out, column.name);
                            column.not_null = true;
                            column.default_kind = .default;
                            // A temporary table's sequence resolves through the
                            // session's search path (F531), like PostgreSQL's
                            // nextval('t_a_seq'::regclass).
                            const schema = if (namespace != catalog.public_namespace and namespace != context.temp_namespace)
                                toName(context, create.schema orelse return error.UndefinedSchema)
                            else
                                null;
                            column.expression = try serialDefault(if (schema) |qualifier| qualifier.slice() else null, seq_name);
                            out.sequences[out.sequence_count] = .{ .column = @intCast(index), .name = seq_name, .spec = try sequence.resolve(.{ .type_oid = definition.serial }) };
                            out.sequence_count += 1;
                        }
                        switch (definition.default_kind) {
                            .identity_always, .identity_by_default, .mysql_auto_increment => {
                                if (!integerColumn(column.data_type)) return error.TypeMismatch;
                                if (definition.default_kind == .mysql_auto_increment and
                                    (create.inherits != null or create.like != null or create.partition_by != .none or
                                    (column.data_type != .integer32 and column.data_type != .integer))) return error.UnsupportedStatement;
                                column.not_null = true;
                                var options = definition.sequence;
                                if (options.type_oid == 0) options.type_oid = types.typeOid(column.data_type);
                                const seq_name = try identityName(table_name, column.name);
                                if (context.catalog.findIn(namespace, seq_name.slice(), context.snapshot) != null) return error.TableExists;
                                for (out.sequences[0..out.sequence_count]) |other| {
                                    if (types.same(other.name.slice(), seq_name.slice())) return error.TableExists;
                                }
                                out.sequences[out.sequence_count] = .{ .column = @intCast(index), .name = seq_name, .spec = try sequence.resolve(options) };
                                out.sequence_count += 1;
                            },
                            // Type-checked now; evaluated per row.
                            .default => _ = try bindExpressionText(context, &column, null, -1),
                            else => {},
                        }
                        out.columns[index] = column;
                    }
                    if (create.like) |*like| try bindLike(context, like, &out);
                    if (create.inherits) |parent| {
                        // INHERITS: the parent's columns first (NOT NULL, DEFAULT,
                        // generation) and its CHECK constraints. A column
                        // named like a parent column merges into it
                        // (PostgreSQL MergeAttributes, ddl-dml wave 4).
                        const parent_index = try resolveQualified(context, parent.schema, parent.name);
                        const parent_entry = &context.tables[parent_index];
                        // Not a partitioned table or a partition (42809).
                        if (parent_entry.relkind != 'r' or parent_entry.partition.bound != .none) return error.WrongObjectType;
                        var merged: [config.columns]?V.Column = @splat(null);
                        try mergeInherited(parent_entry, &out, &merged);
                        const like: Ast.Like = .{ .table = parent, .position = 0, .defaults = true, .constraints = true, .generated = true };
                        try bindLike(context, &like, &out);
                        for (merged[0..parent_entry.column_count], out.columns[0..parent_entry.column_count]) |local, *column| {
                            const own = local orelse continue;
                            column.not_null = column.not_null or own.not_null;
                            column.primary_key = own.primary_key;
                            // A local DEFAULT replaces the inherited one.
                            if (own.default_kind == .default) {
                                column.default_kind = .default;
                                column.expression = own.expression;
                            }
                        }
                        out.extras.parent = parent_entry.oid;
                    }
                    try bindTableConstraints(context, create.constraints[0..create.constraint_count], &out, false);
                    for (out.sequences[0..out.sequence_count]) |seq| {
                        const key = &out.columns[seq.column];
                        if (key.default_kind == .mysql_auto_increment and (!key.primary_key or out.sequence_count != 1))
                            return error.InvalidTableDefinition;
                    }
                    if (create.partition_by != .none) {
                        const wanted = toName(context, create.partition_key);
                        const key = definitionColumn(out.columns[0..out.count], wanted.slice()) orelse return error.ColumnNotFound;
                        // Rows live in the partitions. A PRIMARY KEY or UNIQUE
                        // constraint must include the partition key (0A000),
                        // so each partition's own key enforces it (ddl-dml,
                        // wave 4); references and exclusions stay outside.
                        for (out.columns[0..out.count], 0..) |*column, position| if (column.primary_key and position != key) return error.UnsupportedStatement;
                        for (out.constraints[0..out.constraint_count]) |*constraint| switch (constraint.kind) {
                            .check => {},
                            .primary, .unique => {
                                var covers = false;
                                for (constraint.keyColumns()) |column| covers = covers or column == key;
                                if (!covers) return error.UnsupportedStatement;
                            },
                            .foreign, .exclusion => return error.UnsupportedStatement,
                        };
                        switch (out.columns[key].data_type) {
                            .json, .jsonb => return error.UndefinedFunction,
                            else => {},
                        }
                        out.extras.relkind = 'p';
                        out.extras.partition = .{ .strategy = if (create.partition_by == .range) .range else .list, .key = key };
                    }
                    out.extras.on_commit = on_commit;
                    return setBound(bound, .create_table, out);

                },
                .drop_table => {
                    const drop = statement.drop_table;
                    const wanted = toName(context, drop.name);
                    const namespace = relationPathNamespace(context, drop.schema, drop.name) catch |err| {
                        if (err == error.UndefinedSchema or err == error.TableNotFound) {
                            const described = relationAbsent(context, drop.schema, drop.name, "table", error.TableNotFound, drop.if_exists);
                            if (drop.if_exists) return setBound(bound, .noop, .drop_table);
                            return described;
                        }
                        return err;
                    };
                    const found = context.catalog.findIn(namespace, wanted.slice(), context.snapshot) orelse {
                        const described = relationAbsent(context, drop.schema, drop.name, "table", error.TableNotFound, drop.if_exists);
                        if (drop.if_exists) return setBound(bound, .noop, .drop_table);
                        return described;
                    };
                    if (found.kind != 'r' and found.kind != 'p') return wrongRelationKind(context, drop.name, "a table", found.kind);
                    if (drop.cascade) return setBound(bound, .drop_relation, .{ .slot = found.slot, .cascade = true, .command = .drop_table });
                    return setBound(bound, .drop_table, found.slot);
                },
                .create_sequence => {
                    const create = &statement.create_sequence;
                    const namespace = try creationNamespace(context, create.name.schema, create.temporary, false);
                    const name = toName(context, create.name.name);
                    // CREATE on the schema (privileges lane, wave 6), before
                    // IF NOT EXISTS (RangeVarGetAndCheckCreationNamespace).
                    if (context.dialect == .postgres) if (context.namespace_create) |privilege| {
                        try privilege.check(privilege.ptr, context.session.role, namespace, context.snapshot, true);
                    };
                    if (context.catalog.findIn(namespace, name.slice(), context.snapshot) != null or
                        indexNameTaken(context, namespace, name.slice())) {
                        const described = relationExists(context, name.slice(), create.if_not_exists);
                        if (create.if_not_exists) return setBound(bound, .noop, .create_sequence);
                        return described;
                    }
                    return setBound(bound, .create_sequence, .{ .name = name, .namespace = namespace, .spec = try sequence.resolve(create.options) });
                },
                .drop_sequence => {
                    const drop = statement.drop_sequence;
                    const found = resolveRelation(context, drop.schema, drop.name) catch |err| {
                        if (err == error.TableNotFound) {
                            const described = relationAbsent(context, drop.schema, drop.name, "sequence", error.TableNotFound, drop.if_exists);
                            if (drop.if_exists) return setBound(bound, .noop, .drop_sequence);
                            return described;
                        }
                        return err;
                    };
                    if (found.kind != 'S') return wrongRelationKind(context, drop.name, "a sequence", found.kind);
                    return setBound(bound, .drop_sequence, found.slot);
                },
                .insert => {
                    const insert = &statement.insert;
                    try notTransition(context, insert.schema, insert.table);
                    const index = try modifyingTable(context, try resolveQualified(context, insert.schema, insert.table), true);
                    const entry = &context.tables[index];
                    var mapping: [config.columns]usize = @splat(0);
                    var mapped: [config.columns]bool = @splat(false);
                    var count: usize = 0;
                    if (insert.source == .values) try variableValueStars(context, insert.rows);
                    if (insert.explicit_columns) {
                        for (insert.columns[0..insert.column_count]) |ident| {
                            const column = try columnIndex(context, entry, ident);
                            if (mapped[column]) return error.DuplicateColumn;
                            mapping[count] = column;
                            mapped[column] = true;
                            count += 1;
                        }
                    } else {
                        count = entry.column_count;
                        for (0..count) |column| mapping[column] = column;
                        // Without a column list PostgreSQL targets the first N
                        // columns of a shorter VALUES row; the rest take their
                        // defaults. Rows of different lengths stay 42601.
                        if (insert.source == .values and insert.rows != none) {
                            const first = context.node(insert.rows).integer;
                            if (first >= 1 and first < @as(i64, @intCast(count))) count = @intCast(first);
                        }
                    }
                    var out: Insert = .{ .table = index, .count = count, .rows = insert.rows, .row_count = insert.row_count, .replace = insert.replace };
                    for (0..count) |position| out.mapping[position] = @intCast(mapping[position]);
                    switch (insert.source) {
                        .values => try bindValues(context, entry, &out, insert.overriding),
                        .query => try bindInsertQuery(context, entry, insert.query, &out, insert.overriding, insert.explicit_columns),
                        .default_values => if (insert.explicit_columns) return error.Syntax,
                    }
                    const needed = insertedDefaults(context, &out);
                    try bindDefaults(context, index, entry, &needed, &out.defaults, &out.generated);
                    try bindChecks(context, index, entry, &out.checks);
                    if (insert.conflict) |*conflict| {
                        // A partitioned table's arbiter maps to the routed
                        // partition's key (Database.partitionArbiter).
                        try bindConflict(context, index, entry, insert.alias, conflict, &out.conflict);
                    }
                    if (insert.returning.output and insert.conflict != null) return error.UnsupportedStatement;
                    out.returning = try bindReturning(context, index, &insert.returning, insert.alias, .insert);
                    return setBound(bound, .insert, out);
                },
                .select => {
                    const index = statement.select;
                    const q = &context.pool.queries[index];
                    if (partitionAncestorsTarget(context, q) != null) {
                        const plans = context.plans orelse return error.UnsupportedStatement;
                        plans.reset();
                        const root = try bindPlan(context, index, null, null, false);
                        try resolveUnknown(context, root);
                        return setBound(bound, .query, root);
                    }
                    // A system view runs on the general engine (scan-time rows).
                    if (q.from) |reference| if (viewOf(context, reference.schema, reference.name) != null) {
                        if (context.plans == null) return error.UnsupportedStatement;
                        const root = try bindPlan(context, index, null, null, false);
                        try resolveUnknown(context, root);
                        return setBound(bound, .query, root);
                    };
                    const selected = bindSelect(context, q) catch |err| {
                        if (err != error.TableNotFound or context.dialect != .postgres) return err;
                        const ref = q.from orelse return err;
                        if ((try resolveRelation(context, ref.schema, ref.name)).kind != 'S') return err;
                        if (context.plans == null or q.lock.strength != .none) return error.UnsupportedStatement;
                        const root = try bindPlan(context, index, null, null, false);
                        try resolveUnknown(context, root);
                        return setBound(bound, .query, root);
                    };
                    return setBound(bound, .select, selected);
                },
                .query => {
                    const index = statement.query;
                    const plans = context.plans orelse return error.UnsupportedStatement;
                    plans.reset();
                    const root = try bindPlan(context, index, null, null, false);
                    try resolveUnknown(context, root);
                    return setBound(bound, .query, root);
                },
                .update => {
                    const update = &statement.update;
                    try notTransition(context, update.schema, update.table);
                    const family = context.family_target != null;
                    const index = try modifyingTable(context, context.family_target orelse try resolveQualified(context, update.schema, update.table), family);
                    const entry = &context.tables[index];
                    var scope = tableScope(context, index);
                    // A family member keeps the name the statement used.
                    if (family) scope.rels[0].name = toName(context, update.table);
                    if (update.alias) |alias| {
                        scope.rels[0].name = toName(context, alias);
                        scope.rels[0].aliased = true;
                    }
                    // An inheritance parent's UPDATE reaches its children
                    // through Database.familyMutation, one member at a time.
                    if (!family and !update.only and hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                    var out: Update = .{ .table = index, .values = @splat(none), .where = none, .key = none };
                    if (update.from != none) try bindSources(context, update.from, &scope, &out.from, &out.offsets);
                    for (update.assignments[0..update.count]) |*item| {
                        const column = try columnIndex(context, entry, item.column);
                        if (out.values[column] != none) return error.DuplicateColumn;
                        if (context.node(item.value).kind == .default_value) {
                            out.values[column] = item.value;
                            continue;
                        }
                        switch (entry.columns[column].default_kind) {
                            .generated, .identity_always => return error.GeneratedAlways,
                            else => {},
                        }
                        try typeExpr(context, &scope, item.value);
                        out.values[column] = try assignment(context, item.value, &entry.columns[column]);
                    }
                    out.where = try withSecurity(context, &scope, try bindWhere(context, &scope, update.where), update.security);
                    out.current_of = update.current_of;
                    // The key probe reads relation 0 only: no probe with FROM.
                    out.key = if (out.from != none) none else primaryKey(context, entry, out.where);
                    if (out.key == none and out.current_of == null) out.index = planIndex(context, index, out.where);
                    const needed = assignedDefaults(context, &out.values);
                    try bindDefaults(context, index, entry, &needed, &out.defaults, &out.generated);
                    try bindChecks(context, index, entry, &out.checks);
                    if (update.returning.output and out.from != none) return error.UnsupportedStatement;
                    out.returning = try bindReturning(context, index, &update.returning, if (family) update.alias orelse update.table else update.alias, .update);
                    return setBound(bound, .update, out);
                },
                .delete => {
                    const delete = &statement.delete;
                    try notTransition(context, delete.schema, delete.table);
                    const family = context.family_target != null;
                    const index = try modifyingTable(context, context.family_target orelse try resolveQualified(context, delete.schema, delete.table), family);
                    var scope = tableScope(context, index);
                    if (family) scope.rels[0].name = toName(context, delete.table);
                    if (delete.alias) |alias| {
                        scope.rels[0].name = toName(context, alias);
                        scope.rels[0].aliased = true;
                    }
                    if (!family and !delete.only and hasChildren(context, context.tables[index].oid)) return error.UnsupportedStatement;
                    var out: Delete = .{ .table = index, .where = none, .key = none };
                    if (delete.using != none) try bindSources(context, delete.using, &scope, &out.using, &out.offsets);
                    out.where = try withSecurity(context, &scope, try bindWhere(context, &scope, delete.where), delete.security);
                    out.current_of = delete.current_of;
                    if (delete.returning.output and out.using != none) return error.UnsupportedStatement;
                    out.returning = try bindReturning(context, index, &delete.returning, if (family) delete.alias orelse delete.table else delete.alias, .delete);
                    if (out.using == none) out.key = primaryKey(context, &context.tables[index], out.where);
                    if (out.key == none and out.current_of == null) out.index = planIndex(context, index, out.where);
                    return setBound(bound, .delete, out);
                },
                .control => {
                    const control = statement.control;
                    return setBound(bound, .control, control);
                },
                // Session commands run in Database (session.sig), never bound here.
                .session => return error.UnsupportedStatement,
                // Catalog objects run in the Database facade (catalog_objects.sig).
                .catalog_object => return error.UnsupportedStatement,
                // COPY runs through Database.copyInfo/copyBegin, never as a statement.
                .copy => return error.UnsupportedStatement,
                .truncate => {
                    const truncate = &statement.truncate;
                    return setBound(bound, .truncate, try bindTruncate(context, truncate));
                },
                .alter_table => {
                    const alter = &statement.alter_table;
                    return setBoundValue(bound, try bindAlter(context, alter));
                },
                .create_schema => {
                    const create = &statement.create_schema;
                    const name = toName(context, create.name);
                    // "unacceptable schema name": pg_ is reserved for system
                    // schemas, temporary ones included (42939, before IF NOT
                    // EXISTS, as PostgreSQL's IsReservedName check).
                    if (std.mem.startsWith(u8, name.slice(), "pg_")) return error.ReservedName;
                    var exists = context.catalog.findSchema(name.slice(), context.snapshot) != null;
                    for (catalog.namespaces) |namespace| exists = exists or types.same(namespace.name, name.slice());
                    if (exists) {
                        if (create.if_not_exists) {
                            skipNotice(context, "42P06", "schema \"{s}\" already exists, skipping", .{name.slice()});
                            return setBound(bound, .noop, .create_schema);
                        }
                        return fail(context, error.DuplicateSchema).message("schema \"{s}\" already exists", .{name.slice()}).raise();
                    }
                    return setBound(bound, .create_schema, .{ .name = name, .owner = if (create.owner) |ident| toName(context, ident) else null, .owner_special = create.owner_special, .elements = create.elements.slice(context.source) });
                },
                .drop_schema => {
                    const drop = &statement.drop_schema;
                    const name = toName(context, drop.name);
                    for (catalog.namespaces) |namespace| if (types.same(namespace.name, name.slice())) return error.UnsupportedStatement;
                    const found = context.catalog.findSchema(name.slice(), context.snapshot) orelse {
                        if (drop.if_exists) {
                            skipNotice(context, "00000", "schema \"{s}\" does not exist, skipping", .{name.slice()});
                            return setBound(bound, .noop, .drop_schema);
                        }
                        return fail(context, error.UndefinedSchema).message("schema \"{s}\" does not exist", .{name.slice()}).raise();
                    };
                    return setBound(bound, .drop_schema, .{ .slot = found.slot, .oid = found.oid, .cascade = drop.cascade });
                },
                .create_index => {
                    const create = &statement.create_index;
                    return setBoundValue(bound, try bindCreateIndex(context, create));
                },
                .drop_index => {
                    const drop = &statement.drop_index;
                    return setBoundValue(bound, try bindDropIndex(context, drop));
                },
                .create_view => {
                    const create = &statement.create_view;
                    return setBoundValue(bound, try bindCreateView(context, create));
                },
                .drop_view => {
                    const drop = &statement.drop_view;
                    return setBoundValue(bound, try bindDropView(context, &drop.drop, drop.materialized));
                },
                .refresh_view => {
                    const refresh = &statement.refresh_view;
                    return setBoundValue(bound, try bindRefresh(context, refresh));
                },
                .merge => {
                    const merge = &statement.merge;
                    return setBoundValue(bound, try bindMerge(context, merge));
                },
                .set_constraints => {
                    const set = &statement.set_constraints;
                    return setBoundValue(bound, try bindSetConstraints(context, set));
                },
                .alter_sequence => {
                    const alter = &statement.alter_sequence;
                    const found = resolveRelation(context, alter.name.schema, alter.name.name) catch |err| {
                        if (err == error.TableNotFound and alter.if_exists) {
                            if (relationAbsent(context, alter.name.schema, alter.name.name, "relation", error.TableNotFound, true) == error.TableNotFound) {}
                            return setBound(bound, .noop, .alter_sequence);
                        }
                        return err;
                    };
                    if (found.kind != 'S') return error.WrongObjectType;
                    var sequence_binding: AlterSequence = .{ .slot = found.slot, .options = alter.options };
                    if (alter.owned_by) |owned_by| {
                        sequence_binding.ownership = .{};
                        if (owned_by.column) |column| {
                            const target = try resolveRelation(context, owned_by.table.schema, owned_by.table.name);
                            if (target.kind != 'r' and target.kind != 'p') return error.WrongObjectType;
                            const table = &context.tables[target.slot];
                            const index = definitionColumn(table.columns[0..table.column_count], toName(context, column).slice()) orelse return error.ColumnNotFound;
                            sequence_binding.ownership = .{ .table = table.oid, .column = index };
                        }
                    }
                    return setBound(bound, .alter_sequence, sequence_binding);
                },
            }
        }

        /// A SERIAL column's sequence `<table>_<column>_seq` (ChooseRelationName
        /// numbering when taken) and its DEFAULT text nextval('name'::regclass).
        fn serialSequence(context: *const Context, out: *const Create, column: V.Name) Error!V.Name {
            var taken: [config.columns]S.Constraint = undefined;
            for (taken[0..out.sequence_count], out.sequences[0..out.sequence_count]) |*entry, seq| {
                entry.* = .{ .name = seq.name };
            }
            return chooseName(context, out.namespace, out.name.slice(), column.slice(), "seq", taken[0..out.sequence_count], true);
        }

        pub fn serialDefault(schema: ?[]const u8, name: V.Name) Error!V.Text {
            var out: V.Text = .{};
            try appendText(&out, "nextval('");
            if (schema) |qualifier| {
                try appendSerialName(&out, qualifier);
                try appendText(&out, ".");
            }
            try appendSerialName(&out, name.slice());
            try appendText(&out, "'::regclass)");
            return out;
        }

        fn appendSerialName(out: *V.Text, name: []const u8) Error!void {
            var plain = name.len != 0 and !types.digit(name[0]);
            for (name) |byte| {
                if (!((byte >= 'a' and byte <= 'z') or types.digit(byte) or byte == '_')) plain = false;
            }
            if (!plain) try appendText(out, "\"");
            for (name) |byte| try appendText(out, if (byte == '\'') "''" else if (byte == '"') "\"\"" else &[_]u8{byte});
            if (!plain) try appendText(out, "\"");
        }

        // ---- ALTER TABLE ------------------------------------------------

        /// Quotes a name for stored expression text when it is not a plain
        /// lower-case, non-keyword identifier.
        fn appendIdentifier(out: *V.Text, name: []const u8) Error!void {
            var plain = name.len != 0 and !types.digit(name[0]) and lexer.classify(name) == .none;
            for (name) |byte| {
                if (!((byte >= 'a' and byte <= 'z') or types.digit(byte) or byte == '_')) plain = false;
            }
            if (plain) return appendText(out, name);
            try appendText(out, "\"");
            for (name) |byte| try appendText(out, if (byte == '"') "\"\"" else &[_]u8{byte});
            try appendText(out, "\"");
        }

        fn appendText(out: *V.Text, bytes: []const u8) Error!void {
            if (bytes.len > config.text_bytes - out.len) return error.TextCapacity;
            @memcpy(out.bytes[out.len..][0..bytes.len], bytes);
            out.len += bytes.len;
        }

        /// Rewrites column references `from` -> `to` in stored expression
        /// text (CHECK, generation) token by token. A name followed by `(`
        /// (a call) or `.` (a qualifier) is kept; other bytes are copied.
        fn renameReferences(text: []const u8, from: []const u8, to: []const u8) Error!V.Text {
            var out: V.Text = .{};
            var tokens: lexer.Tokenizer = .{ .source = text, .text_limit = config.text_bytes };
            var copied: usize = 0;
            var current = try tokens.next();
            while (current.kind != .end) {
                var ahead = tokens;
                const next = try ahead.next();
                if (current.kind == .word or current.kind == .quoted_word) {
                    var decoded: [config.name_bytes]u8 = undefined;
                    var matches = false;
                    if (current.kind == .word) {
                        const raw = current.raw(text);
                        matches = raw.len == from.len;
                        if (matches) for (raw, from) |byte, wanted| {
                            if (types.lower(byte) != wanted) matches = false;
                        };
                    } else if (current.len == from.len) {
                        lexer.decodeQuotedWith(text, current.quoted(), '"', &decoded);
                        matches = types.same(decoded[0..current.len], from);
                    }
                    const call = next.kind == .symbol and next.symbol == .lparen;
                    const qualifier = next.kind == .symbol and next.symbol == .dot;
                    if (matches and !call and !qualifier) {
                        const quoted = current.kind == .quoted_word;
                        const begin = if (quoted) current.start - 1 else current.start;
                        try appendText(&out, text[copied..begin]);
                        try appendIdentifier(&out, to);
                        copied = if (quoted) current.end + 1 else current.end;
                    }
                }
                current = try tokens.next();
            }
            try appendText(&out, text[copied..]);
            return out;
        }

        /// Columns of `columns` named by stored expression text.
        fn textColumns(context: *const Context, text: []const u8, columns: []const V.Column) Error![config.columns]bool {
            var seen: [config.columns]bool = @splat(false);
            const saved = context.pool.len;
            defer context.pool.len = saved;
            var sub = context.*;
            sub.source = text;
            const id = try P.parseExpression(text, context.pool);
            referencedColumns(&sub, id, columns, &seen);
            return seen;
        }

        /// A default that must be evaluated per row (volatile function or
        /// subquery): ALTER TABLE ADD COLUMN would need a table rewrite.
        fn volatileDefault(context: *const Context, id: u16) bool {
            if (id == none) return false;
            const n = context.node(id);
            switch (n.kind) {
                .scalar_subquery, .exists_subquery, .in_subquery => return true,
                .function => switch (n.func) {
                    .nextval, .setval, .currval, .lastval, .identity_next, .clock_timestamp, .lo_create, .lo_creat, .lo_unlink, .lo_from_bytea, .lo_get, .lo_truncate, .lo_truncate64, .lo_import, .lo_export => return true,
                    else => {},
                },
                else => {},
            }
            if (volatileDefault(context, n.a) or volatileDefault(context, n.c)) return true;
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) if (volatileDefault(context, item)) return true;
                return false;
            }
            return volatileDefault(context, n.b);
        }

        /// NUL-separated index expression texts.
        const Parts = struct {
            text: []const u8,
            at: usize = 0,
            done: bool = false,
            fn next(self: *Parts) ?[]const u8 {
                if (self.done or self.text.len == 0) return null;
                var end = self.at;
                while (end < self.text.len and self.text[end] != 0) end += 1;
                const part = self.text[self.at..end];
                if (end == self.text.len) self.done = true else self.at = end + 1;
                return part;
            }
        };

        fn std_split(text: []const u8) Parts {
            return .{ .text = text };
        }

        fn renameParts(text: []const u8, from: []const u8, to: []const u8) Error!V.Text {
            var out: V.Text = .{};
            var parts = std_split(text);
            var first = true;
            while (parts.next()) |part| {
                const renamed = try renameReferences(part, from, to);
                if (!first) {
                    if (out.len == config.text_bytes) return error.TextCapacity;
                    out.bytes[out.len] = 0;
                    out.len += 1;
                }
                first = false;
                if (renamed.len > config.text_bytes - out.len) return error.TextCapacity;
                @memcpy(out.bytes[out.len..][0..renamed.len], renamed.slice());
                out.len += renamed.len;
            }
            return out;
        }

        /// A visible table that inherits from (or is a partition of) `oid`.
        fn hasChildren(context: *const Context, oid: u32) bool {
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| if (context.tables[slot].parent == oid) return true;
            return false;
        }

        /// A visible view or materialized view that reads relation `oid`.
        fn dependentViews(context: *const Context, oid: u32) bool {
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const entry = &context.tables[slot];
                for (entry.depends[0..entry.depend_count]) |depend| if (depend == oid) return true;
            }
            return false;
        }

        /// Column `column` of `entry` is referenced by another table's
        /// FOREIGN KEY.
        fn referencedColumn(context: *const Context, entry: *const S.Table, column: usize) bool {
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const other = &context.tables[slot];
                if (other.oid == entry.oid) continue;
                for (other.constraints[0..other.constraint_count]) |*constraint| {
                    if (constraint.kind != .foreign or constraint.ref_oid != entry.oid) continue;
                    for (constraint.refColumns()) |key| if (key == column) return true;
                }
            }
            return false;
        }

        fn alterColumn(out: *const AlterTable, name: []const u8) ?usize {
            for (out.columns[0..out.count], 0..) |*column, index| if (types.same(column.name.slice(), name)) return index;
            return null;
        }

        fn removeConstraint(out: *AlterTable, index: usize) void {
            var at = index;
            while (at + 1 < out.constraint_count) : (at += 1) {
                out.constraints[at] = out.constraints[at + 1];
                out.check_constraint[at] = out.check_constraint[at + 1];
            }
            out.constraint_count -= 1;
            out.check_constraint[out.constraint_count] = false;
        }

        fn inPrimaryKey(out: *const AlterTable, column: usize) bool {
            if (out.columns[column].primary_key) return true;
            for (out.constraints[0..out.constraint_count]) |*constraint| {
                if (constraint.kind != .primary) continue;
                for (constraint.keyColumns()) |key| if (key == column) return true;
            }
            return false;
        }

        fn checkLegacyAttributeColumns(context: *const Context, alter: *const Ast.AlterTable, columns: []const V.Column) Error!void {
            actions: for (alter.actions[0..alter.count]) |*action| {
                if (action.* != .legacy_attribute_options) continue;
                const name = toName(context, action.legacy_attribute_options);
                for (columns) |*column| if (types.same(column.name.slice(), name.slice())) continue :actions;
                for ([_][]const u8{ "ctid", "xmin", "xmax", "cmin", "cmax", "tableoid" }) |system| {
                    if (types.same(name.slice(), system)) return error.UnsupportedStatement;
                }
                return error.ColumnNotFound;
            }
        }

        /// ALTER COLUMN TYPE (ddl-alter, wave 5), PostgreSQL's
        /// ATPrepAlterColumnType: the new column definition and the
        /// expression that converts each old row's value (USING, or the
        /// column itself) with an assignment cast (42804 when none exists).
        /// Constraints, indexes and the default over the column are checked
        /// again over the rewritten rows; views using it are 0A000 (engine).
        fn bindAlterType(context: *const Context, entry: *const S.Table, index: usize, out: *AlterTable, change: anytype, alter: *const Ast.AlterTable) Error!void {
            if (context.dialect != .postgres) return error.UnsupportedStatement;
            const position = alterColumn(out, toName(context, change.column).slice()) orelse return error.ColumnNotFound;
            const origin = out.sources[position];
            // A column added by this statement: PostgreSQL resolves ALTER
            // TYPE before ADD COLUMN runs, so it does not exist yet (42703).
            if (origin == 0xff) return error.ColumnNotFound;
            // "cannot alter type of column twice" (0A000).
            if (out.rewrites[position] != none) return error.UnsupportedStatement;
            // Inheritance (wave 6 planner): "cannot alter inherited column"
            // (42P16) outside the parent's recursion; "cannot alter column
            // because it is part of the partition key" (42P16).
            if (context.family_target == null and entry.parent != 0 and inheritedColumn(context, entry, origin)) return error.InvalidTableDefinition;
            if (entry.relkind == 'p' and entry.partition.strategy != .none and entry.partition.key == origin) return error.InvalidTableDefinition;
            const column = &out.columns[position];
            if (column.data_type == .mysql_bigint_unsigned) return error.UnsupportedStatement;
            // "cannot specify USING when altering type of generated column" (42611).
            if (column.default_kind == .generated and change.using.len != 0) return error.InvalidColumnDefinition;
            // "cannot alter type of a column used by a generated column" (0A000).
            for (out.columns[0..out.count], 0..) |*other, at| {
                if (at == position or other.default_kind != .generated) continue;
                const seen = try textColumns(context, other.expression.slice(), out.columns[0..out.count]);
                if (seen[position]) return error.UnsupportedStatement;
            }
            var definition: Ast.ColumnDef = .{ .type_name = change.type_name, .typmod = change.typmod, .user_type = change.user_type, .user_type_schema = change.user_type_schema, .user_array = change.user_array };
            var target = column.*;
            target.data_type = columnType(context, &definition);
            target.typmod = change.typmod;
            target.domain = 0;
            // A composite type: its OID is the column typmod (composite
            // lane); a domain: its value type and collation (domains lane).
            // COLLATE, else the new type's (or domain's) collation.
            target.collation = 0;
            if (target.data_type == .record or types.elementData(target.data_type) == .record) try userColumnType(context, &definition, &target);
            if (change.collation.state != .none) {
                if (!collation.collatable(types.typeOfData(target.data_type))) return error.TypeMismatch;
                const oid = try clauseCollation(context, change.collation);
                target.collation = if (oid != collation.default_oid) oid else 0;
            }
            if (target.data_type == .mysql_bigint_unsigned) return error.UnsupportedStatement;
            // An identity column stays an integer (22023).
            switch (column.default_kind) {
                .identity_always, .identity_by_default => if (!integerColumn(target.data_type)) return error.InvalidParameterValue,
                else => {},
            }
            // The conversion, bound over the old row.
            var sub = context.*;
            var span: ast.Span = .{};
            const id = if (change.using.len != 0) blk: {
                span = change.using;
                sub.source = change.using.slice(context.source);
                const parsed = try P.parseExpression(sub.source, context.pool);
                // "cannot use subquery in transform expression" (0A000).
                try generatedSubqueries(&sub, parsed);
                const scope = tableScope(&sub, index);
                // Aggregates (42803) and window functions (42P20) fail here.
                try typeExpr(&sub, &scope, parsed);
                break :blk parsed;
            } else blk: {
                const scope = tableScope(&sub, index);
                break :blk try columnNode(&sub, &scope, 0, origin);
            };
            const converted = try assignment(&sub, id, &target);
            // A parent recurses into every descendant (the engine binds the
            // statement for each); ONLY is "type of inherited column must be
            // changed in child tables too" (42P16).
            if (context.family_target == null and hasChildren(context, entry.oid)) {
                if (alter.only) return error.InvalidTableDefinition;
                for (alter.actions[0..alter.count]) |*action| if (action.* != .alter_type) return error.UnsupportedStatement;
                out.family_type = true;
            }
            out.rewrites[position] = converted;
            out.rewrite_spans[position] = span;
            // The default must still be assignable (42804).
            if (target.default_kind == .default) _ = try bindExpressionText(context, &target, null, -1);
            column.* = target;
            out.check_not_null[position] = target.not_null;
            // Constraints over the column are checked again.
            for (out.constraints[0..out.constraint_count], 0..) |*constraint, at| {
                var uses = false;
                if (constraint.kind == .check) {
                    const seen = try textColumns(context, constraint.expression.slice(), out.columns[0..out.count]);
                    uses = seen[position];
                } else for (constraint.keyColumns()) |key| {
                    uses = uses or key == position;
                }
                if (constraint.kind == .foreign) for (constraint.keyColumns(), constraint.refColumns()) |key, referenced| {
                    if (key != position) continue;
                    // "foreign key constraint cannot be implemented" (42804).
                    const parent_index = if (constraint.ref_oid == entry.oid) index else (visibleOid(context, constraint.ref_oid) orelse continue);
                    const parent_column = if (constraint.ref_oid == entry.oid) out.columns[referenced] else context.tables[parent_index].columns[referenced];
                    if (V.cellTag(parent_column.data_type) != V.cellTag(target.data_type)) return error.TypeMismatch;
                };
                if (uses and !constraint.not_enforced and !constraint.not_valid) out.check_constraint[at] = true;
            }
            // Other tables' foreign keys referencing the column (42804).
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const other = &context.tables[slot];
                if (other.oid == entry.oid) continue;
                for (other.constraints[0..other.constraint_count]) |*constraint| {
                    if (constraint.kind != .foreign or constraint.ref_oid != entry.oid) continue;
                    for (constraint.keyColumns(), constraint.refColumns()) |key, referenced| {
                        if (referenced == origin and V.cellTag(other.columns[key].data_type) != V.cellTag(target.data_type)) return error.TypeMismatch;
                    }
                }
            }
        }

        /// Whether column `column` of child table `entry` comes from its
        /// parent (PostgreSQL's attinhcount > 0): the parent has a column
        /// of that name.
        fn inheritedColumn(context: *const Context, entry: *const S.Table, column: usize) bool {
            const parent = visibleOid(context, entry.parent) orelse return false;
            const name = entry.columns[column].name.slice();
            const columns = context.tables[parent].columns[0..context.tables[parent].column_count];
            for (columns) |*other| if (types.same(other.name.slice(), name)) return true;
            return false;
        }

        /// The visible table slot with OID `oid`.
        fn visibleOid(context: *const Context, oid: u32) ?usize {
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| if (context.tables[slot].oid == oid) return slot;
            return null;
        }

        /// DROP COLUMN of new column `first` (ddl-alter, wave 5: generated
        /// columns over it are dropped first under CASCADE, 2BP01 otherwise).
        fn dropAlterColumn(context: *const Context, entry: *const S.Table, out: *AlterTable, first: usize, cascade: bool) Error!void {
            var position = first;
            const dropped = out.columns[position].name;
            while (true) {
                var dependent: ?usize = null;
                for (out.columns[0..out.count], 0..) |*column, other| {
                    if (other == position or column.default_kind != .generated) continue;
                    const seen = try textColumns(context, column.expression.slice(), out.columns[0..out.count]);
                    if (seen[position]) {
                        dependent = other;
                        break;
                    }
                }
                const other = dependent orelse break;
                if (!cascade) return error.DependentObjects;
                try dropAlterColumn(context, entry, out, other, cascade);
                position = alterColumn(out, dropped.slice()) orelse return error.ColumnNotFound;
            }
            // A table keeps at least one column; identity columns
            // keep their positions (their sequences record them).
            if (out.count == 1) return error.UnsupportedStatement;
            for (out.columns[position..out.count]) |*column| switch (column.default_kind) {
                .identity_always, .identity_by_default => return error.UnsupportedStatement,
                else => {},
            };
            for (out.columns[0..out.count], 0..) |*column, other| {
                if (other == position or column.default_kind != .generated) continue;
                const seen = try textColumns(context, column.expression.slice(), out.columns[0..out.count]);
                if (seen[position]) return error.DependentObjects;
            }
            // Other tables' foreign keys referencing it: 2BP01 (CASCADE:
            // the engine drops those constraints, ddl-alter).
            if (!cascade and out.sources[position] != 0xff and referencedColumn(context, entry, out.sources[position])) return error.DependentObjects;
            // Indexes over the column go with it (PostgreSQL drops them).
            var kept: usize = 0;
            for (out.extras.indexes[0..out.extras.index_count]) |*candidate| {
                var uses = false;
                for (candidate.keyColumns()) |key| uses = uses or key == position;
                for (candidate.includes[0..candidate.include_count]) |key| uses = uses or key == position;
                for ([_][]const u8{ candidate.expressions.slice(), candidate.predicate.slice() }) |text| {
                    var parts = std_split(text);
                    while (parts.next()) |part| {
                        const seen = try textColumns(context, part, out.columns[0..out.count]);
                        uses = uses or seen[position];
                    }
                }
                if (uses) continue;
                var copy = candidate.*;
                for (copy.keys[0..copy.key_count]) |*key| if (key.* != S.expression_key and key.* > position) {
                    key.* -= 1;
                };
                for (copy.includes[0..copy.include_count]) |*key| if (key.* > position) {
                    key.* -= 1;
                };
                out.extras.indexes[kept] = copy;
                kept += 1;
            }
            out.extras.index_count = kept;
            // Constraints over the column go with it.
            var at: usize = 0;
            while (at < out.constraint_count) {
                const constraint = &out.constraints[at];
                var uses = false;
                if (constraint.kind == .check) {
                    const seen = try textColumns(context, constraint.expression.slice(), out.columns[0..out.count]);
                    uses = seen[position];
                } else for (constraint.keyColumns()) |key| {
                    if (key == position) uses = true;
                }
                if (uses) {
                    removeConstraint(out, at);
                    continue;
                }
                for (constraint.columns[0..constraint.column_count]) |*key| {
                    if (key.* > position) key.* -= 1;
                }
                at += 1;
            }
            var column = position;
            while (column + 1 < out.count) : (column += 1) {
                out.columns[column] = out.columns[column + 1];
                out.sources[column] = out.sources[column + 1];
                out.fills[column] = out.fills[column + 1];
                out.check_not_null[column] = out.check_not_null[column + 1];
                out.rewrites[column] = out.rewrites[column + 1];
                out.rewrite_spans[column] = out.rewrite_spans[column + 1];
            }
            out.rewrites[out.count - 1] = none;
            out.count -= 1;
        }

        /// ALTER VIEW, or ALTER TABLE naming a view (B11 wave 6): RENAME,
        /// RENAME COLUMN, column defaults (used by INSERT through the view),
        /// SET SCHEMA and the view options. Views keep their stored text,
        /// which names the relations it reads: a view another view reads
        /// cannot be renamed or moved (0A000, as for tables here).
        fn bindAlterView(context: *const Context, alter: *const Ast.AlterTable, index: usize) Error!Bound {
            const entry = &context.tables[index];
            if (entry.relkind != 'v') return error.WrongObjectType;
            var out = alterOf(context, index, if (alter.view) .alter_view else .alter_table);
            out.rewrite_source = context.source;
            const dependents = dependentViews(context, entry.oid);
            for (alter.actions[0..alter.count]) |*action| switch (action.*) {
                .rename_table => |ident| {
                    if (dependents) return error.UnsupportedStatement;
                    const name = toName(context, ident);
                    if (relationNameTaken(context, out.namespace orelse entry.namespace, name.slice())) return error.TableExists;
                    out.name = name;
                },
                .rename_column => |*rename| {
                    if (dependents) return error.UnsupportedStatement;
                    const from = toName(context, rename.from);
                    const to = toName(context, rename.to);
                    const position = alterColumn(&out, from.slice()) orelse return error.ColumnNotFound;
                    if (alterColumn(&out, to.slice()) != null) return error.DuplicateColumn;
                    out.columns[position].name = to;
                },
                .set_default => |*set| {
                    const position = alterColumn(&out, toName(context, set.column).slice()) orelse return error.ColumnNotFound;
                    const text = set.expression.slice(context.source);
                    if (text.len > config.text_bytes) return error.TextCapacity;
                    var candidate = out.columns[position];
                    candidate.default_kind = .default;
                    candidate.expression.len = text.len;
                    @memcpy(candidate.expression.bytes[0..text.len], text);
                    _ = try bindExpressionText(context, &candidate, null, -1);
                    out.columns[position] = candidate;
                },
                .drop_default => |ident| {
                    const position = alterColumn(&out, toName(context, ident).slice()) orelse return error.ColumnNotFound;
                    out.columns[position].default_kind = .none;
                    out.columns[position].expression = .{};
                },
                .set_schema => |ident| {
                    // CheckSetNamespace: no move into or out of a temporary
                    // schema, even to the same one (0A000, F531).
                    const schema_name = toName(context, ident);
                    if (std.mem.startsWith(u8, schema_name.slice(), "pg_temp") or (context.temp_namespace != 0 and entry.namespace == context.temp_namespace))
                        return fail(context, error.UnsupportedStatement).message("cannot move objects into or out of temporary schemas", .{}).raise();
                    const target = try qualifierNamespace(context, ident);
                    if (target == entry.namespace) continue;
                    if (dependents) return error.UnsupportedStatement;
                    if (context.namespace_create) |privilege| try privilege.check(privilege.ptr, context.session.role, target, context.snapshot, true);
                    if (relationNameTaken(context, target, out.name.slice())) return error.TableExists;
                    out.namespace = target;
                },
                .view_options => |options| {
                    if (options.set & 1 != 0) out.extras.check_option = options.check_option;
                    if (options.reset & 1 != 0) out.extras.check_option = 0;
                    out.extras.view_flags = viewFlags(out.extras.view_flags, &options);
                },
                else => return error.WrongObjectType,
            };
            return .{ .alter_table = out };
        }

        /// View flags after SET / RESET of security_barrier and
        /// security_invoker (B11 wave 6).
        pub fn viewFlags(current: u8, options: *const Ast.ViewOptions) u8 {
            var flags = current;
            if (options.set & 2 != 0) flags = (flags & ~S.view_barrier_on) | S.view_barrier_set | (if (options.barrier) S.view_barrier_on else 0);
            if (options.set & 4 != 0) flags = (flags & ~S.view_invoker_on) | S.view_invoker_set | (if (options.invoker) S.view_invoker_on else 0);
            if (options.reset & 2 != 0) flags &= ~(S.view_barrier_set | S.view_barrier_on);
            if (options.reset & 4 != 0) flags &= ~(S.view_invoker_set | S.view_invoker_on);
            return flags;
        }

        fn bindAlter(context: *const Context, alter: *const Ast.AlterTable) Error!Bound {
            const wanted = toName(context, alter.table.name);
            const namespace = relationPathNamespace(context, alter.table.schema, alter.table.name) catch |err| {
                if (err == error.UndefinedSchema or err == error.TableNotFound) {
                    const described = relationAbsent(context, alter.table.schema, alter.table.name, "relation", error.TableNotFound, alter.if_exists);
                    if (alter.if_exists) return .{ .noop = if (alter.view) .alter_view else .alter_table };
                    return described;
                }
                return err;
            };
            const found = context.catalog.findIn(namespace, wanted.slice(), context.snapshot) orelse {
                const described = relationAbsent(context, alter.table.schema, alter.table.name, "relation", error.TableNotFound, alter.if_exists);
                if (alter.if_exists) return .{ .noop = if (alter.view) .alter_view else .alter_table };
                return described;
            };
            // A descendant of an ALTER COLUMN TYPE recursion (wave 6).
            const index = context.family_target orelse found.slot;
            const kind = if (context.family_target) |target| context.tables[target].relkind else found.kind;
            if (alter.count == 1 and context.family_target == null) switch (alter.actions[0]) {
                .attach_partition => |*attach| return bindAttach(context, index, attach.table, &attach.bound),
                .detach_partition => |*detach| return bindDetach(context, index, detach.table),
                else => {},
            };
            // A partitioned table takes ALTER COLUMN TYPE (it recurses into
            // its partitions); other changes keep their relkind check.
            var type_only = alter.count != 0;
            for (alter.actions[0..alter.count]) |*action| type_only = type_only and action.* == .alter_type;
            var only_legacy_options = true;
            var sets_defaults = alter.count != 0;
            var has_legacy_options = false;
            for (alter.actions[0..alter.count]) |*action| {
                // SET STATISTICS / STORAGE / COMPRESSION store nothing either.
                const legacy = action.* == .legacy_attribute_options or action.* == .column_option;
                has_legacy_options = has_legacy_options or legacy;
                only_legacy_options = only_legacy_options and legacy;
                sets_defaults = sets_defaults and (legacy or action.* == .set_default);
            }
            if (has_legacy_options and context.dialect != .postgres) return error.UnsupportedStatement;
            if (has_legacy_options and only_legacy_options) {
                switch (kind) {
                    'r', 'p', 'm', 'f' => {},
                    else => return error.WrongObjectType,
                }
                const entry = &context.tables[index];
                const validation: ?Error = blk: {
                    checkLegacyAttributeColumns(context, alter, entry.columns[0..entry.column_count]) catch |err| break :blk err;
                    for (alter.actions[0..alter.count]) |*action| if (action.* == .column_option) {
                        checkColumnOption(context, entry.columns[0..entry.column_count], &action.column_option) catch |err| break :blk err;
                    };
                    break :blk null;
                };
                return .{ .legacy_attribute_options = .{ .table = index, .validation = validation } };
            }
            // ALTER VIEW, and the ALTER TABLE forms a view accepts (B11 wave 6).
            if (alter.view and kind != 'v') return error.WrongObjectType;
            if (kind == 'v') return bindAlterView(context, alter, index);
            for (alter.actions[0..alter.count]) |*action| switch (action.*) {
                .set_schema => if (kind == 'r') return error.UnsupportedStatement,
                .view_options => return error.WrongObjectType,
                else => {},
            };
            if (kind != 'r' and !(kind == 'p' and type_only)) return error.WrongObjectType;
            const entry = &context.tables[index];
            if (entry.relkind != 'r' and !(entry.relkind == 'p' and type_only)) return error.WrongObjectType;
            for (entry.columns[0..entry.column_count]) |column| if (column.default_kind == .mysql_auto_increment)
                return error.UnsupportedStatement;
            var out = alterOf(context, index, .alter_table);
            out.sets_defaults = sets_defaults;
            // Inheritance and partition definitions keep their column lists.
            if (entry.parent != 0 or hasChildren(context, entry.oid)) for (alter.actions[0..alter.count]) |*action| switch (action.*) {
                .add_column, .drop_column, .rename_column => return error.UnsupportedStatement,
                else => {},
            };
            // Views keep their stored text: their tables keep column names.
            // Dropped and retyped columns are checked against each view's
            // column usage by the engine (ddl-alter, wave 5).
            if (dependentViews(context, entry.oid)) for (alter.actions[0..alter.count]) |*action| switch (action.*) {
                .drop_column, .alter_type => out.view_check = true,
                .rename_column, .rename_table => return error.UnsupportedStatement,
                else => {},
            };
            out.rewrite_source = context.source;
            for (alter.actions[0..alter.count]) |*action| switch (action.*) {
                .add_column => |*add| {
                    const definition = &add.column;
                    const name = toName(context, definition.name);
                    if (alterColumn(&out, name.slice()) != null) {
                        if (add.if_not_exists) {
                            skipNotice(context, "42701", "column \"{s}\" of relation \"{s}\" already exists, skipping", .{ name.slice(), out.name.slice() });
                            continue;
                        }
                        return fail(context, error.DuplicateColumn).message("column \"{s}\" of relation \"{s}\" already exists", .{ name.slice(), out.name.slice() }).raise();
                    }
                    if (out.count == config.columns) return error.ColumnCapacity;
                    var column: V.Column = .{ .name = name, .not_null = definition.not_null, .typmod = definition.typmod, .default_kind = definition.default_kind };
                    column.data_type = columnType(context, definition);
                    if (column.data_type == .record or types.elementData(column.data_type) == .record) try userColumnType(context, definition, &column);
                    try columnAttributes(context, out.name, definition, &column);
                    if (column.data_type == .mysql_bigint_unsigned) return error.UnsupportedStatement;
                    switch (definition.default_kind) {
                        // Identity and stored generation need per-row values
                        // (a table rewrite); a new primary key needs an index.
                        .identity_always, .identity_by_default, .generated, .mysql_auto_increment => return error.UnsupportedStatement,
                        else => {},
                    }
                    if (definition.primary_key) return error.UnsupportedStatement;
                    const text = definition.expression.slice(context.source);
                    if (text.len > config.text_bytes) return error.TextCapacity;
                    column.expression.len = text.len;
                    @memcpy(column.expression.bytes[0..text.len], text);
                    if (column.default_kind == .default) {
                        const id = try bindExpressionText(context, &column, null, -1);
                        if (volatileDefault(context, id)) return error.UnsupportedStatement;
                        out.fills[out.count] = id;
                    }
                    out.sources[out.count] = 0xff;
                    out.check_not_null[out.count] = column.not_null;
                    out.columns[out.count] = column;
                    out.count += 1;
                },
                .drop_column => |*drop| {
                    const name = toName(context, drop.name);
                    const position = alterColumn(&out, name.slice()) orelse {
                        if (drop.if_exists) {
                            skipNotice(context, "00000", "column \"{s}\" of relation \"{s}\" does not exist, skipping", .{ name.slice(), out.name.slice() });
                            continue;
                        }
                        return fail(context, error.ColumnNotFound).message("column \"{s}\" of relation \"{s}\" does not exist", .{ name.slice(), out.name.slice() }).raise();
                    };
                    if (drop.cascade) out.drop_cascade = true;
                    try dropAlterColumn(context, entry, &out, position, drop.cascade);
                },
                .rename_column => |*rename| {
                    const from = toName(context, rename.from);
                    const to = toName(context, rename.to);
                    const position = alterColumn(&out, from.slice()) orelse return fail(context, error.ColumnNotFound).message("column \"{s}\" does not exist", .{from.slice()}).raise();
                    if (alterColumn(&out, to.slice()) != null) return error.DuplicateColumn;
                    // A NOT NULL constraint keeps the name it was created with.
                    freezeNotNullName(out.name, &out.columns[position]);
                    out.columns[position].name = to;
                    for (out.columns[0..out.count]) |*column| {
                        if (column.default_kind == .generated) column.expression = try renameReferences(column.expression.slice(), from.slice(), to.slice());
                    }
                    for (out.constraints[0..out.constraint_count]) |*constraint| {
                        if (constraint.kind == .check) constraint.expression = try renameReferences(constraint.expression.slice(), from.slice(), to.slice());
                    }
                    for (out.extras.indexes[0..out.extras.index_count]) |*candidate| {
                        candidate.expressions = try renameParts(candidate.expressions.slice(), from.slice(), to.slice());
                        candidate.predicate = try renameReferences(candidate.predicate.slice(), from.slice(), to.slice());
                    }
                },
                .set_default => |*set| {
                    const position = alterColumn(&out, toName(context, set.column).slice()) orelse return error.ColumnNotFound;
                    const column = &out.columns[position];
                    if (column.data_type == .mysql_bigint_unsigned) return error.UnsupportedStatement;
                    if (column.default_kind != .none and column.default_kind != .default) return error.Syntax;
                    const text = set.expression.slice(context.source);
                    if (text.len > config.text_bytes) return error.TextCapacity;
                    var candidate = column.*;
                    candidate.default_kind = .default;
                    candidate.expression.len = text.len;
                    @memcpy(candidate.expression.bytes[0..text.len], text);
                    _ = try bindExpressionText(context, &candidate, null, -1);
                    column.* = candidate;
                },
                .add_identity => |*definition| {
                    if (context.dialect != .postgres or alter.count != 1 or
                        entry.parent != 0 or hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                    const position = alterColumn(&out, toName(context, definition.column).slice()) orelse return error.ColumnNotFound;
                    const column = &out.columns[position];
                    if (!column.not_null or column.default_kind != .none) return error.ObjectNotInPrerequisiteState;
                    if (!integerColumn(column.data_type)) return error.TypeMismatch;
                    const name = if (definition.name) |reference| blk: {
                        if (reference.schema) |schema| {
                            if (try qualifierNamespace(context, schema) != entry.namespace) return error.InvalidTableDefinition;
                        }
                        break :blk toName(context, reference.name);
                    } else try identityName(entry.name, column.name);
                    if (indexNameTaken(context, entry.namespace, name.slice())) return error.TableExists;
                    var options = definition.options;
                    if (options.type_oid == 0) options.type_oid = types.typeOid(column.data_type);
                    out.identity = .{ .column = @intCast(position), .name = name, .spec = try sequence.resolve(options) };
                    column.default_kind = if (definition.always) .identity_always else .identity_by_default;
                },
                .drop_default => |ident| {
                    const position = alterColumn(&out, toName(context, ident).slice()) orelse return error.ColumnNotFound;
                    const column = &out.columns[position];
                    if (column.default_kind != .none and column.default_kind != .default) return error.Syntax;
                    column.default_kind = .none;
                    column.expression = .{};
                },
                .set_not_null => |ident| {
                    const position = alterColumn(&out, toName(context, ident).slice()) orelse return error.ColumnNotFound;
                    if (!out.columns[position].not_null) out.check_not_null[position] = true;
                    out.columns[position].not_null = true;
                },
                .drop_not_null => |ident| {
                    const position = alterColumn(&out, toName(context, ident).slice()) orelse return error.ColumnNotFound;
                    if (inPrimaryKey(&out, position)) return error.InvalidTableDefinition;
                    switch (out.columns[position].default_kind) {
                        .identity_always, .identity_by_default => return error.Syntax,
                        else => {},
                    }
                    out.columns[position].not_null = false;
                    out.columns[position].not_null_name = .{};
                    out.check_not_null[position] = false;
                },
                .legacy_attribute_options => {},
                .add_constraint => |*definition| {
                    if (definition.kind == .primary) {
                        if (context.dialect != .postgres or alter.count != 1 or
                            entry.parent != 0 or hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                        if (definition.name) |ident| if (indexNameTaken(context, entry.namespace, toName(context, ident).slice())) return error.TableExists;
                        for (out.columns[0..out.count]) |*column| if (column.primary_key) return error.InvalidTableDefinition;
                        for (out.constraints[0..out.constraint_count]) |*constraint| if (constraint.kind == .primary) return error.InvalidTableDefinition;
                    }
                    if (definition.name) |ident| {
                        const name = toName(context, ident);
                        for (out.constraints[0..out.constraint_count]) |*constraint| if (types.same(constraint.name.slice(), name.slice())) return error.DuplicateObject;
                    }
                    var staged: Create = .{ .name = out.name, .namespace = entry.namespace, .columns = out.columns, .count = out.count,
                        .constraints = out.constraints, .constraint_count = out.constraint_count };
                    try bindTableConstraints(context, (definition)[0..1], &staged, true);
                    if (staged.constraint_count != out.constraint_count + 1) return error.UnsupportedStatement;
                    for (staged.columns[0..staged.count], out.columns[0..out.count], 0..) |*after, *before, column| {
                        if (after.not_null and !before.not_null) out.check_not_null[column] = true;
                    }
                    out.columns = staged.columns;
                    out.constraints = staged.constraints;
                    // NOT VALID: existing rows are not checked (CHECK and
                    // FOREIGN KEY only, 0A000 otherwise; ddl-dml, wave 4).
                    if (definition.not_valid) {
                        if (definition.kind != .check and definition.kind != .foreign) return error.UnsupportedStatement;
                        out.constraints[out.constraint_count].not_valid = true;
                    }
                    out.check_constraint[out.constraint_count] = !definition.not_valid and !definition.not_enforced;
                    out.constraint_count += 1;
                },
                .drop_constraint => |*drop| {
                    const name = toName(context, drop.name);
                    var dropped = false;
                    for (out.constraints[0..out.constraint_count], 0..) |*constraint, at| {
                        if (!types.same(constraint.name.slice(), name.slice())) continue;
                        if (constraint.kind == .primary) for (out.columns[0..out.count]) |*column| {
                            column.primary_key = false;
                        };
                        removeConstraint(&out, at);
                        dropped = true;
                        break;
                    }
                    if (!dropped) {
                        // The default-named single-column primary key.
                        const pkey = objectName(out.name.slice(), "", "pkey");
                        for (out.columns[0..out.count]) |*column| if (column.primary_key and types.same(pkey.slice(), name.slice())) {
                            column.primary_key = false;
                            dropped = true;
                        };
                    }
                    // A NOT NULL constraint (PostgreSQL 18, ddl-alter): DROP
                    // NOT NULL, refused for a primary key column (42P16).
                    if (!dropped) for (out.columns[0..out.count], 0..) |*column, position| {
                        if (!column.not_null or !types.same(notNullName(out.name, column).slice(), name.slice())) continue;
                        if (inPrimaryKey(&out, position)) return error.InvalidTableDefinition;
                        switch (column.default_kind) {
                            .identity_always, .identity_by_default => return error.Syntax,
                            else => {},
                        }
                        column.not_null = false;
                        column.not_null_name = .{};
                        out.check_not_null[position] = false;
                        dropped = true;
                        break;
                    };
                    if (!dropped) {
                        if (!drop.if_exists) return fail(context, error.UndefinedObject).message("constraint \"{s}\" of relation \"{s}\" does not exist", .{ name.slice(), out.name.slice() }).raise();
                        skipNotice(context, "00000", "constraint \"{s}\" of relation \"{s}\" does not exist, skipping", .{ name.slice(), out.name.slice() });
                    }
                },
                .rename_table => |ident| {
                    const name = toName(context, ident);
                    if (context.catalog.findIn(entry.namespace, name.slice(), context.snapshot) != null) return relationExists(context, name.slice(), false);
                    for (out.columns[0..out.count]) |*column| freezeNotNullName(out.name, column);
                    // PostgreSQL keeps the index name `<old>_pkey`.
                    var primary = false;
                    for (out.columns[0..out.count]) |*column| primary = primary or column.primary_key;
                    var named = false;
                    for (out.constraints[0..out.constraint_count]) |*constraint| named = named or constraint.kind == .primary;
                    if (primary and !named) {
                        if (out.constraint_count == config.table_constraints) return error.ColumnCapacity;
                        var constraint: S.Constraint = .{ .kind = .primary, .name = objectName(out.name.slice(), "", "pkey"), .column_count = 1 };
                        for (out.columns[0..out.count], 0..) |*column, position| if (column.primary_key) {
                            constraint.columns[0] = @intCast(position);
                        };
                        out.constraints[out.constraint_count] = constraint;
                        out.constraint_count += 1;
                    }
                    out.name = name;
                },
                // Parsed alone (bindAttach / bindDetach above).
                .attach_partition, .detach_partition => return error.Syntax,
                // ddl-dml (wave 4): identity and generated columns. A column
                // of another kind is 55000 (IF EXISTS: nothing to do).
                .set_generated => |*set| {
                    const position = alterColumn(&out, toName(context, set.column).slice()) orelse return error.ColumnNotFound;
                    const column = &out.columns[position];
                    switch (column.default_kind) {
                        .identity_always, .identity_by_default => column.default_kind = if (set.always) .identity_always else .identity_by_default,
                        else => return error.ObjectNotInPrerequisiteState,
                    }
                },
                .drop_identity => |*drop| {
                    const position = alterColumn(&out, toName(context, drop.column).slice()) orelse return error.ColumnNotFound;
                    const column = &out.columns[position];
                    switch (column.default_kind) {
                        .identity_always, .identity_by_default => {},
                        else => if (drop.if_exists) continue else return error.ObjectNotInPrerequisiteState,
                    }
                    if (out.drop_identity != null or entry.parent != 0 or hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                    column.default_kind = .none;
                    out.drop_identity = @intCast(position);
                },
                .drop_expression => |*drop| {
                    const position = alterColumn(&out, toName(context, drop.column).slice()) orelse return error.ColumnNotFound;
                    const column = &out.columns[position];
                    if (column.default_kind != .generated) {
                        if (drop.if_exists) continue;
                        return error.ObjectNotInPrerequisiteState;
                    }
                    // A virtual column has no stored values to keep.
                    if (column.virtual or entry.parent != 0 or hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                    column.default_kind = .none;
                    column.expression = .{};
                },
                .restart_identity => |*restart| {
                    const position = alterColumn(&out, toName(context, restart.column).slice()) orelse return error.ColumnNotFound;
                    switch (out.columns[position].default_kind) {
                        .identity_always, .identity_by_default => {},
                        else => return error.ObjectNotInPrerequisiteState,
                    }
                    if (out.restart_identity != null) return error.UnsupportedStatement;
                    out.restart_identity = @intCast(position);
                    out.restart_value = restart.value;
                },
                .validate_constraint => |ident| {
                    // ddl-dml (wave 4): 42704 when missing, 42809 for a kind
                    // other than CHECK / FOREIGN KEY; a validated constraint
                    // is left alone. A parent's CHECK validates through its
                    // children in PostgreSQL (outside the subset, 0A000).
                    const name = toName(context, ident);
                    var named = false;
                    for (out.constraints[0..out.constraint_count], 0..) |*constraint, at| {
                        if (!types.same(constraint.name.slice(), name.slice())) continue;
                        named = true;
                        if (constraint.kind != .check and constraint.kind != .foreign) return error.WrongObjectType;
                        // A NOT ENFORCED constraint cannot be validated (55000).
                        if (constraint.not_enforced) return error.ObjectNotInPrerequisiteState;
                        if (!constraint.not_valid) break;
                        if (constraint.kind == .check and hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                        constraint.not_valid = false;
                        out.check_constraint[at] = true;
                        break;
                    }
                    if (!named) {
                        const pkey = objectName(out.name.slice(), "", "pkey");
                        if (entry.primary_column != null and types.same(pkey.slice(), name.slice())) return error.WrongObjectType;
                        return error.UndefinedObject;
                    }
                },
                // ddl-alter (wave 5): ALTER COLUMN TYPE, column storage
                // options and ALTER CONSTRAINT [NOT] DEFERRABLE.
                .alter_type => |*change| try bindAlterType(context, entry, index, &out, change, alter),
                .column_option => |*option| try checkColumnOption(context, out.columns[0..out.count], option),
                .alter_deferrable => |*timing| {
                    // PostgreSQL 18 changes the timing of foreign keys only
                    // (42809); 42704 when the table has no such constraint.
                    const name = toName(context, timing.name);
                    var named = false;
                    for (out.constraints[0..out.constraint_count]) |*constraint| {
                        if (!types.same(constraint.name.slice(), name.slice())) continue;
                        named = true;
                        if (constraint.kind != .foreign) return error.WrongObjectType;
                        // As processCASbits: both attributes are replaced,
                        // INITIALLY DEFERRED implies DEFERRABLE and NOT
                        // DEFERRABLE INITIALLY DEFERRED is 42601.
                        if (timing.deferrable == 1 and timing.deferred == 2) return error.Syntax;
                        constraint.deferrable = timing.deferrable == 2 or timing.deferred == 2;
                        constraint.initially_deferred = timing.deferred == 2;
                        break;
                    }
                    if (!named) {
                        const pkey = objectName(out.name.slice(), "", "pkey");
                        if (entry.primary_column != null and types.same(pkey.slice(), name.slice())) return error.WrongObjectType;
                        return error.UndefinedObject;
                    }
                },
                .alter_enforced => |*alter_enforced| {
                    // PostgreSQL 18 alters the enforceability of foreign
                    // keys only (42809); ENFORCED checks the rows (ddl-dml).
                    const name = toName(context, alter_enforced.name);
                    var named = false;
                    for (out.constraints[0..out.constraint_count], 0..) |*constraint, at| {
                        if (!types.same(constraint.name.slice(), name.slice())) continue;
                        named = true;
                        if (constraint.kind != .foreign) return error.WrongObjectType;
                        if (constraint.not_enforced == !alter_enforced.enforced) break;
                        constraint.not_enforced = !alter_enforced.enforced;
                        if (alter_enforced.enforced) {
                            constraint.not_valid = false;
                            out.check_constraint[at] = true;
                        }
                        break;
                    }
                    if (!named) return error.UndefinedObject;
                },
                // Views only (bindAlterView); rejected above for tables.
                .set_schema, .view_options => return error.UnsupportedStatement,
                .rename_constraint => |*rename| {
                    // ddl-dml (wave 4): 42704 when missing, 42710 when the
                    // table has the new name, 42P07 when an index-backed
                    // constraint's new name is a relation. Inherited CHECK
                    // constraints rename through the family in PostgreSQL;
                    // a parent or child table is outside the subset (0A000).
                    if (entry.parent != 0 or hasChildren(context, entry.oid)) return error.UnsupportedStatement;
                    const from = toName(context, rename.from);
                    const to = toName(context, rename.to);
                    // The implicit single-column primary key `<table>_pkey`.
                    var position: ?usize = null;
                    for (out.constraints[0..out.constraint_count], 0..) |*constraint, at| {
                        if (types.same(constraint.name.slice(), from.slice())) position = at;
                    }
                    if (position == null) {
                        var primary_column: ?usize = null;
                        for (out.columns[0..out.count], 0..) |*column, at| if (column.primary_key) {
                            primary_column = at;
                        };
                        const pkey = objectName(out.name.slice(), "", "pkey");
                        if (primary_column != null and S.primaryConstraint(entry) == null and types.same(pkey.slice(), from.slice())) {
                            if (out.constraint_count == config.table_constraints) return error.ColumnCapacity;
                            var constraint: S.Constraint = .{ .kind = .primary, .name = pkey, .column_count = 1 };
                            constraint.columns[0] = @intCast(primary_column.?);
                            out.constraints[out.constraint_count] = constraint;
                            position = out.constraint_count;
                            out.constraint_count += 1;
                        }
                    }
                    // A NOT NULL constraint (PostgreSQL 18, ddl-alter).
                    if (position == null) for (out.columns[0..out.count]) |*column| {
                        if (!column.not_null or !types.same(notNullName(out.name, column).slice(), from.slice())) continue;
                        for (out.constraints[0..out.constraint_count]) |*constraint| if (types.same(constraint.name.slice(), to.slice())) return error.DuplicateObject;
                        for (out.columns[0..out.count]) |*other| if (other.not_null and types.same(notNullName(out.name, other).slice(), to.slice())) return error.DuplicateObject;
                        const derived = objectName(out.name.slice(), column.name.slice(), "not_null");
                        column.not_null_name = if (types.same(derived.slice(), to.slice())) .{} else to;
                        break;
                    } else return error.UndefinedObject;
                    const at = position orelse continue;
                    for (out.constraints[0..out.constraint_count]) |*constraint| {
                        if (types.same(constraint.name.slice(), to.slice())) return error.DuplicateObject;
                    }
                    switch (out.constraints[at].kind) {
                        .unique, .primary, .exclusion => if (relationNameTaken(context, entry.namespace, to.slice())) return error.TableExists,
                        else => {},
                    }
                    out.constraints[at].name = to;
                },
            };
            if (has_legacy_options) try checkLegacyAttributeColumns(context, alter, out.columns[0..out.count]);
            return .{ .alter_table = out };
        }

        /// CREATE TABLE ... INHERITS: local columns named like a parent
        /// column leave `out` and are returned by the parent position for
        /// the merge after the parent's columns are laid out. The types
        /// (and typmods) must match (42804); merging identity or generated
        /// columns is outside the subset (0A000).
        fn mergeInherited(parent: *const S.Table, out: *Create, merged: *[config.columns]?V.Column) Error!void {
            var kept: usize = 0;
            for (0..out.count) |index| {
                const column = out.columns[index];
                if (findColumnIndex(parent, column.name.slice())) |at| {
                    const inherited = &parent.columns[at];
                    if (inherited.data_type != column.data_type or inherited.typmod != column.typmod) return error.TypeMismatch;
                    switch (column.default_kind) {
                        .none, .default => {},
                        else => return error.UnsupportedStatement,
                    }
                    switch (inherited.default_kind) {
                        .none, .default => {},
                        else => return error.UnsupportedStatement,
                    }
                    for (out.sequences[0..out.sequence_count]) |seq| if (seq.column == index) return error.UnsupportedStatement;
                    merged[at] = column;
                    continue;
                }
                for (out.sequences[0..out.sequence_count]) |*seq| if (seq.column == index) {
                    seq.column = @intCast(kept);
                };
                out.columns[kept] = column;
                kept += 1;
            }
            out.count = kept;
        }

        // ---- ATTACH / DETACH PARTITION (ddl-dml, wave 4) ------------------

        /// ALTER TABLE parent ATTACH PARTITION table bound: `table` becomes
        /// a partition of `parent` (PostgreSQL ATExecAttachPartition). It
        /// must be a plain table or a partitioned one, neither inheriting
        /// nor inherited (42809), with exactly the parent's columns (42804:
        /// missing or extra columns, another type or typmod, a parent NOT
        /// NULL column that is nullable, a generated column that is not) in
        /// the parent's order (0A000 otherwise: rows route by position) and
        /// every parent CHECK constraint by name and text (42804). The bound
        /// must not overlap a sibling's (42P17). Rows are checked when the
        /// statement runs (23514).
        fn bindAttach(context: *const Context, parent_index: usize, reference: Ast.TableRef, spec: *const Ast.PartitionBound) Error!Bound {
            const parent = &context.tables[parent_index];
            if (parent.relkind != 'p') return error.WrongObjectType;
            const index = try resolveQualified(context, reference.schema, reference.name);
            const entry = &context.tables[index];
            if (entry.relkind != 'r' and entry.relkind != 'p') return error.WrongObjectType;
            // Already a partition, an inheritance child or parent (42809).
            if (entry.parent != 0 or (entry.relkind == 'r' and hasChildren(context, entry.oid))) return error.WrongObjectType;
            // A table cannot be its own (or its ancestor's) partition.
            var ancestor: u32 = parent.oid;
            for (0..config.tables) |_| {
                if (ancestor == 0) break;
                if (ancestor == entry.oid) return error.InvalidObjectDefinition;
                const above = findTableOid(context, ancestor) orelse break;
                ancestor = context.tables[above].parent;
            }
            for (entry.columns[0..entry.column_count]) |*column| {
                if (findColumnIndex(parent, column.name.slice()) == null) return error.TypeMismatch;
            }
            for (parent.columns[0..parent.column_count], 0..) |*column, position| {
                const at = findColumnIndex(entry, column.name.slice()) orelse return error.TypeMismatch;
                const own = &entry.columns[at];
                if (own.data_type != column.data_type or own.typmod != column.typmod) return error.TypeMismatch;
                if (column.not_null and !own.not_null) return error.TypeMismatch;
                if ((column.default_kind == .generated) != (own.default_kind == .generated) or column.virtual != own.virtual) return error.TypeMismatch;
                if (at != position) return error.UnsupportedStatement;
            }
            for (parent.constraints[0..parent.constraint_count]) |*constraint| {
                if (constraint.kind != .check) continue;
                var matched = false;
                for (entry.constraints[0..entry.constraint_count]) |*own| {
                    if (own.kind == .check and types.same(own.name.slice(), constraint.name.slice()) and
                        std_eql(own.expression.slice(), constraint.expression.slice())) matched = true;
                }
                if (!matched) return error.TypeMismatch;
            }
            const bound = try partitionSpec(context, parent, spec);
            var default_sibling: ?usize = null;
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const sibling = &context.tables[slot];
                if (sibling.parent != parent.oid) continue;
                if (S.partitionsOverlap(&sibling.partition, &bound)) return error.InvalidObjectDefinition;
                if (sibling.partition.bound == .default) default_sibling = slot;
            }
            var out = alterOf(context, index, .alter_table);
            // The parent's PRIMARY KEY / UNIQUE constraints: the partition
            // keeps an equivalent one or gets a copy checked over its rows.
            var keys: [config.table_constraints + 1]S.Constraint = undefined;
            var key_count: usize = 0;
            for (parent.constraints[0..parent.constraint_count]) |*constraint| {
                if (constraint.kind != .primary and constraint.kind != .unique) continue;
                keys[key_count] = constraint.*;
                key_count += 1;
            }
            // A single-column primary key without a constraint entry.
            if (parent.primary_column) |column| if (S.primaryConstraint(parent) == null) {
                keys[key_count] = .{ .kind = .primary, .column_count = 1 };
                keys[key_count].columns[0] = @intCast(column);
                key_count += 1;
            };
            for (keys[0..key_count]) |*constraint| {
                var present = constraint.column_count == 1 and out.columns[constraint.columns[0]].primary_key;
                for (out.constraints[0..out.constraint_count]) |*own| {
                    if ((own.kind == .primary or own.kind == .unique) and own.nulls_not_distinct == constraint.nulls_not_distinct and
                        std_eql(own.keyColumns(), constraint.keyColumns())) present = true;
                }
                if (present) continue;
                if (out.constraint_count == config.table_constraints) return error.ColumnCapacity;
                if (constraint.kind == .primary) for (out.constraints[0..out.constraint_count]) |*own| if (own.kind == .primary) return error.InvalidTableDefinition;
                var copy = constraint.*;
                copy.oid = 0;
                if (constraint.kind == .primary) {
                    copy.name = objectName(out.name.slice(), "", "pkey");
                    if (copy.column_count == 1) {
                        for (out.columns[0..out.count]) |*column| if (column.primary_key) return error.InvalidTableDefinition;
                        out.columns[copy.columns[0]].primary_key = true;
                    }
                } else {
                    var name2: [256]u8 = undefined;
                    var name2_len: usize = 0;
                    for (copy.keyColumns(), 0..) |column, position| {
                        if (position != 0) {
                            name2[name2_len] = '_';
                            name2_len += 1;
                        }
                        const part = out.columns[column].name.slice();
                        const take = @min(part.len, name2.len - name2_len);
                        @memcpy(name2[name2_len..][0..take], part[0..take]);
                        name2_len += take;
                    }
                    copy.name = chooseName(context, entry.namespace, out.name.slice(), name2[0..name2_len], "key", out.constraints[0..out.constraint_count], true);
                }
                out.constraints[out.constraint_count] = copy;
                out.check_constraint[out.constraint_count] = true;
                out.constraint_count += 1;
            }
            // A primary key added to a keyless table is added alone (the
            // late primary-key rewrite), outside the subset otherwise.
            if (!S.keyed(entry)) {
                var added_primary = false;
                var added: usize = 0;
                for (out.check_constraint[0..out.constraint_count], out.constraints[0..out.constraint_count]) |flag, *constraint| if (flag) {
                    added += 1;
                    added_primary = added_primary or constraint.kind == .primary;
                };
                if (added_primary and added != 1) return error.UnsupportedStatement;
            }
            out.extras.parent = parent.oid;
            out.extras.partition.bound = bound.bound;
            out.extras.partition.count = bound.count;
            out.extras.partition.unbounded = bound.unbounded;
            out.extras.partition.values = bound.values;
            out.partition_parent = parent_index;
            out.attach = true;
            out.partition_default = default_sibling;
            return .{ .alter_table = out };
        }

        /// ALTER TABLE parent DETACH PARTITION table: the partition becomes
        /// a standalone table keeping its rows and constraints (42P01 when
        /// it is not a partition of `parent`).
        fn bindDetach(context: *const Context, parent_index: usize, reference: Ast.TableRef) Error!Bound {
            const parent = &context.tables[parent_index];
            if (parent.relkind != 'p') return error.WrongObjectType;
            const index = try resolveQualified(context, reference.schema, reference.name);
            const entry = &context.tables[index];
            if (entry.parent != parent.oid or entry.partition.bound == .none) return error.TableNotFound;
            var out = alterOf(context, index, .alter_table);
            out.extras.parent = 0;
            out.extras.partition.bound = .none;
            out.extras.partition.count = 0;
            out.extras.partition.unbounded = 0;
            out.extras.partition.values = @splat(.null_value);
            out.partition_parent = parent_index;
            return .{ .alter_table = out };
        }

        fn std_eql(a: []const u8, b: []const u8) bool {
            if (a.len != b.len) return false;
            for (a, b) |x, y| if (x != y) return false;
            return true;
        }

        fn findColumnIndex(entry: *const S.Table, name: []const u8) ?usize {
            for (entry.columns[0..entry.column_count], 0..) |*column, position| {
                if (types.same(column.name.slice(), name)) return position;
            }
            return null;
        }

        /// The visible table slot with `oid`.
        fn findTableOid(context: *const Context, oid: u32) ?usize {
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| if (context.tables[slot].oid == oid) return slot;
            return null;
        }

        // ---- table constraints (CREATE TABLE / ALTER TABLE ADD) ----------

        /// PostgreSQL makeObjectName: name1[_name2]_label, shortening the
        /// longer part first so the whole fits NAMEDATALEN - 1 (63) bytes and
        /// Config.name_bytes.
        pub fn objectName(name1: []const u8, name2: []const u8, label: []const u8) V.Name {
            const limit = @min(@as(usize, 63), config.name_bytes);
            const overhead = label.len + 1 + (if (name2.len != 0) @as(usize, 1) else 0);
            const available = if (limit > overhead) limit - overhead else 0;
            var first = name1.len;
            var second = name2.len;
            while (first + second > available) {
                if (first > second) first -= 1 else second -= 1;
            }
            var out: V.Name = .{};
            const parts = [_][]const u8{ name1[0..first], if (name2.len != 0) "_" else "", name2[0..second], "_", label };
            for (parts) |part| {
                const room = config.name_bytes - out.len;
                const take = @min(room, part.len);
                @memcpy(out.bytes[out.len..][0..take], part[0..take]);
                out.len += take;
            }
            return out;
        }

        /// A constraint name already used by this definition, by another
        /// visible table's constraint (PostgreSQL names are per schema) or,
        /// for index-backed kinds, by a relation.
        fn constraintNameUsed(context: *const Context, namespace: u32, table_name: []const u8, taken: []const S.Constraint, name: []const u8, relation: bool) bool {
            for (taken) |*constraint| if (types.same(constraint.name.slice(), name)) return true;
            if (relation) {
                if (types.same(table_name, name)) return true;
                if (context.catalog.findIn(namespace, name, context.snapshot) != null) return true;
            }
            var relations: [K.relation_rows]K.Found = undefined;
            const count = context.catalog.visibleRelations(context.snapshot, &relations);
            for (relations[0..count]) |found| {
                if (found.kind != 'r') continue;
                const entry = &context.tables[found.slot];
                if (entry.namespace != namespace or types.same(entry.name.slice(), table_name)) continue;
                for (entry.constraints[0..entry.constraint_count]) |*constraint| if (types.same(constraint.name.slice(), name)) return true;
            }
            return false;
        }

        /// ChooseConstraintName / ChooseRelationName: label, then label1,
        /// label2, ... until unused.
        fn chooseName(context: *const Context, namespace: u32, table_name: []const u8, name2: []const u8, label: []const u8, taken: []const S.Constraint, relation: bool) V.Name {
            var pass: usize = 0;
            while (true) : (pass += 1) {
                var buffer: [24]u8 = undefined;
                @memcpy(buffer[0..label.len], label);
                var length = label.len;
                if (pass != 0) {
                    var digits: [20]u8 = undefined;
                    var at: usize = digits.len;
                    var rest = pass;
                    while (true) {
                        at -= 1;
                        digits[at] = @intCast('0' + rest % 10);
                        rest /= 10;
                        if (rest == 0) break;
                    }
                    @memcpy(buffer[length..][0 .. digits.len - at], digits[at..]);
                    length += digits.len - at;
                }
                const candidate = objectName(table_name, name2, buffer[0..length]);
                if (!constraintNameUsed(context, namespace, table_name, taken, candidate.slice(), relation)) return candidate;
            }
        }

        fn definitionColumn(columns: []const V.Column, name: []const u8) ?u8 {
            for (columns, 0..) |*column, index| if (types.same(column.name.slice(), name)) return @intCast(index);
            return null;
        }

        /// Distinct columns of the definition a parsed expression names.
        fn referencedColumns(context: *const Context, id: u16, columns: []const V.Column, seen: *[config.columns]bool) void {
            if (id == none) return;
            const n = context.node(id);
            if (n.kind == .column and !n.star) {
                const name = toName(context, n.name);
                if (definitionColumn(columns, name.slice())) |column| seen[column] = true;
            }
            referencedColumns(context, n.a, columns, seen);
            referencedColumns(context, n.c, columns, seen);
            if (listOwner(n.kind)) {
                var item = n.b;
                while (item != none) : (item = context.node(item).next) referencedColumns(context, item, columns, seen);
            } else referencedColumns(context, n.b, columns, seen);
        }

        /// Resolves CHECK / UNIQUE / PRIMARY KEY definitions against the
        /// column list into named constraints. A single-column PRIMARY KEY
        /// marks its column (and keeps an entry only for a CONSTRAINT name);
        /// key columns become NOT NULL. Explicit duplicate names are 42710,
        /// index names already used by a relation 42P07, more than
        /// Config.table_constraints entries ColumnCapacity (54000).
        fn bindTableConstraints(context: *const Context, definitions: []const Ast.ConstraintDef, out: *Create, retain_single_primary: bool) Error!void {
            const columns = out.columns[0..out.count];
            // Explicit names first, so generated names avoid them.
            for (definitions, 0..) |*definition, position| if (definition.name) |ident| {
                const name = toName(context, ident);
                for (definitions[0..position]) |*earlier| if (earlier.name) |other| {
                    if (types.same(toName(context, other).slice(), name.slice())) return error.DuplicateObject;
                };
                if (definition.kind != .check and definition.kind != .foreign and (types.same(name.slice(), out.name.slice()) or context.catalog.findIn(out.namespace, name.slice(), context.snapshot) != null)) return error.TableExists;
            };
            var named: [config.table_constraints]S.Constraint = undefined;
            var named_count: usize = 0;
            for (definitions) |*definition| if (definition.name) |ident| {
                named[named_count] = .{ .name = toName(context, ident) };
                named_count += 1;
            };
            for (definitions) |*definition| {
                var entry: S.Constraint = .{ .nulls_not_distinct = definition.nulls_not_distinct, .deferrable = definition.deferrable, .initially_deferred = definition.initially_deferred, .not_enforced = definition.not_enforced, .kind = switch (definition.kind) {
                    .check => .check,
                    .unique => .unique,
                    .primary => .primary,
                    .foreign => .foreign,
                    .exclusion => .exclusion,
                } };
                for (definition.columns[0..definition.column_count]) |ident| {
                    const wanted = toName(context, ident);
                    const column = definitionColumn(columns, wanted.slice()) orelse return error.ColumnNotFound;
                    for (entry.keyColumns()) |previous| if (previous == column) return error.DuplicateColumn;
                    if (out.columns[column].data_type == .json) return error.UndefinedFunction;
                    entry.columns[entry.column_count] = column;
                    entry.column_count += 1;
                }
                var name2: [256]u8 = undefined;
                var name2_len: usize = 0;
                switch (definition.kind) {
                    .check => {
                        const text = definition.expression.slice(context.source);
                        if (text.len > config.text_bytes) return error.TextCapacity;
                        entry.expression.len = text.len;
                        @memcpy(entry.expression.bytes[0..text.len], text);
                        var seen: [config.columns]bool = @splat(false);
                        referencedColumns(context, definition.node, columns, &seen);
                        var referenced: ?usize = null;
                        var distinct: usize = 0;
                        for (seen, 0..) |hit, column| if (hit) {
                            distinct += 1;
                            referenced = column;
                        };
                        if (distinct == 1) {
                            const column_name = columns[referenced.?].name.slice();
                            @memcpy(name2[0..column_name.len], column_name);
                            name2_len = column_name.len;
                        }
                    },
                    .unique => for (entry.keyColumns(), 0..) |column, position| {
                        const column_name = columns[column].name.slice();
                        if (position != 0) {
                            name2[name2_len] = '_';
                            name2_len += 1;
                        }
                        const take = @min(column_name.len, name2.len - name2_len);
                        @memcpy(name2[name2_len..][0..take], column_name[0..take]);
                        name2_len += take;
                    },
                    .foreign => try bindForeignKey(context, definition, out, &entry, &name2, &name2_len),
                    .exclusion => try bindExclusion(context, definition, out, &entry, &name2, &name2_len),
                    .primary => {
                        if (definition.deferrable) return error.UnsupportedStatement;
                        for (entry.keyColumns()) |column| out.columns[column].not_null = true;
                        if (entry.column_count == 1) {
                            for (columns, 0..) |*column, index| if (column.primary_key and index != entry.columns[0]) return error.InvalidTableDefinition;
                            out.columns[entry.columns[0]].primary_key = true;
                            if (definition.name == null and !retain_single_primary) continue;
                        } else for (columns) |*column| if (column.primary_key) return error.InvalidTableDefinition;
                    },
                }
                if (definition.name) |ident| {
                    entry.name = toName(context, ident);
                } else {
                    const label: []const u8 = switch (definition.kind) {
                        .check => "check",
                        .unique => "key",
                        .primary => "pkey",
                        .foreign => "fkey",
                        .exclusion => "excl",
                    };
                    const taken = out.constraints[0..out.constraint_count];
                    entry.name = if (definition.kind == .primary)
                        objectName(out.name.slice(), "", label)
                    else blk: {
                        // Generated names also avoid every explicit name.
                        var avoid: [2 * config.table_constraints]S.Constraint = undefined;
                        @memcpy(avoid[0..taken.len], taken);
                        @memcpy(avoid[taken.len..][0..named_count], named[0..named_count]);
                        break :blk chooseName(context, out.namespace, out.name.slice(), name2[0..name2_len], label, avoid[0 .. taken.len + named_count], definition.kind != .check and definition.kind != .foreign);
                    };
                }
                if (out.constraint_count == config.table_constraints) return error.ColumnCapacity;
                out.constraints[out.constraint_count] = entry;
                out.constraint_count += 1;
            }
        }

        /// FOREIGN KEY ... REFERENCES table [(columns)]: the referenced
        /// columns default to its primary key and must be exactly a primary
        /// key or non-deferrable UNIQUE constraint or index of it (42830);
        /// the column types must match (42804). A reference to the table
        /// being created keeps ref_oid 0 until CREATE assigns its OID.
        fn bindForeignKey(context: *const Context, definition: *const Ast.ConstraintDef, out: *Create, entry: *S.Constraint, name2: *[256]u8, name2_len: *usize) Error!void {
            const columns = out.columns[0..out.count];
            for (entry.keyColumns(), 0..) |column, position| {
                if (position != 0) {
                    name2[name2_len.*] = '_';
                    name2_len.* += 1;
                }
                const column_name = columns[column].name.slice();
                const take = @min(column_name.len, name2.len - name2_len.*);
                @memcpy(name2[name2_len.*..][0..take], column_name[0..take]);
                name2_len.* += take;
            }
            entry.on_delete = @enumFromInt(@intFromEnum(definition.on_delete));
            entry.on_update = @enumFromInt(@intFromEnum(definition.on_update));
            entry.match_full = definition.match_full;
            const referenced_name = toName(context, definition.ref_table.name);
            const namespace = if (definition.ref_table.schema == null and types.same(referenced_name.slice(), out.name.slice()) and
                context.catalog.findIn(out.namespace, referenced_name.slice(), context.snapshot) == null) out.namespace else try relationPathNamespace(context, definition.ref_table.schema, definition.ref_table.name);
            const self_reference = namespace == out.namespace and types.same(referenced_name.slice(), out.name.slice());
            var parent_columns: []const V.Column = columns;
            var parent: ?*const S.Table = null;
            if (!self_reference) {
                const slot = try resolveQualified(context, definition.ref_table.schema, definition.ref_table.name);
                const table = &context.tables[slot];
                if (table.relkind != 'r') return error.WrongObjectType;
                parent = table;
                parent_columns = table.columns[0..table.column_count];
                entry.ref_oid = table.oid;
            }
            var used: [config.columns]bool = @splat(false);
            if (definition.ref_count == 0) {
                // The referenced table's primary key.
                var found = false;
                for (parent_columns, 0..) |*column, index| if (column.primary_key) {
                    entry.ref_columns[0] = @intCast(index);
                    used[index] = true;
                    found = true;
                    if (entry.column_count != 1) return error.InvalidForeignKey;
                };
                if (!found) {
                    const keys: []const u8 = if (parent) |table| (if (S.primaryConstraint(table)) |index| table.constraints[index].keyColumns() else &.{}) else &.{};
                    if (keys.len == 0 or keys.len != entry.column_count) return error.InvalidForeignKey;
                    for (keys, 0..) |key, position| {
                        entry.ref_columns[position] = key;
                        used[key] = true;
                    }
                }
            } else {
                if (definition.ref_count != entry.column_count) return error.InvalidForeignKey;
                for (definition.ref_columns[0..definition.ref_count], 0..) |ident, position| {
                    const wanted = toName(context, ident);
                    const column = definitionColumn(parent_columns, wanted.slice()) orelse return error.ColumnNotFound;
                    if (used[column]) return error.InvalidForeignKey;
                    used[column] = true;
                    entry.ref_columns[position] = column;
                }
            }
            // The referenced columns must carry a unique index.
            var unique = false;
            if (parent) |table| {
                if (table.primary_column) |primary| {
                    var exact = true;
                    for (used, 0..) |flag, column| exact = exact and flag == (column == primary);
                    unique = exact;
                }
                for (table.constraints[0..table.constraint_count]) |*constraint| {
                    if (S.scannedUnique(table, constraint) and !constraint.deferrable and sameColumnSet(constraint.keyColumns(), &used)) unique = true;
                }
                for (table.indexes[0..table.index_count]) |*index| {
                    if (index.unique and sameColumnSet(index.keyColumns(), &used)) unique = true;
                }
            } else {
                for (columns, 0..) |*column, index| {
                    if (column.primary_key) {
                        var exact = true;
                        for (used, 0..) |flag, other| exact = exact and flag == (other == index);
                        unique = unique or exact;
                    }
                }
                for (out.constraints[0..out.constraint_count]) |*constraint| {
                    if ((constraint.kind == .unique or constraint.kind == .primary) and !constraint.deferrable and sameColumnSet(constraint.keyColumns(), &used)) unique = true;
                }
            }
            if (!unique) return fail(context, error.InvalidForeignKey).message("there is no unique constraint matching given keys for referenced table \"{s}\"", .{referenced_name.slice()}).raise();
            for (entry.keyColumns(), entry.refColumns()) |child, key| {
                const a = types.typeOfData(columns[child].data_type);
                const b = types.typeOfData(parent_columns[key].data_type);
                const integral = (a == .int2 or a == .int4 or a == .int8) and (b == .int2 or b == .int4 or b == .int8);
                // text and varchar share text equality (T201, ddl-dml).
                const textual = (a == .text or a == .varchar) and (b == .text or b == .varchar);
                if (a != b and !integral and !textual) return error.TypeMismatch;
            }
        }

        /// EXCLUDE [USING gist | btree | hash] (column WITH op, ...): `=` over
        /// any comparable type, `&&` over range columns (42883 otherwise).
        fn bindExclusion(context: *const Context, definition: *const Ast.ConstraintDef, out: *Create, entry: *S.Constraint, name2: *[256]u8, name2_len: *usize) Error!void {
            _ = context;
            for (entry.keyColumns(), definition.operators[0..definition.column_count], 0..) |column, operator, position| {
                if (position != 0 and name2_len.* < name2.len) {
                    name2[name2_len.*] = '_';
                    name2_len.* += 1;
                }
                const column_name = out.columns[column].name.slice();
                const take = @min(column_name.len, name2.len - name2_len.*);
                @memcpy(name2[name2_len.*..][0..take], column_name[0..take]);
                name2_len.* += take;
                if (out.columns[column].virtual) return error.UnsupportedStatement;
                if (operator == 2) {
                    if (types.rangeSubtype(types.typeOfData(out.columns[column].data_type)) == null) return error.UndefinedFunction;
                    entry.operators[position] = .overlap;
                } else entry.operators[position] = .equal;
            }
        }

        /// The view text with `schema.` before each relation recorded in
        /// context.view_qualifiers (ddl-alter, wave 5).
        fn qualifiedViewText(context: *const Context, span: ast.Span, out: []u8) Error!usize {
            var length: usize = 0;
            var at = span.start;
            // Qualifiers at or after `search` are still to be written.
            var search = span.start;
            const end = span.start + span.len;
            while (at < end) {
                var next = end;
                var qualifier: ?[]const u8 = null;
                for (context.view_qualifiers) |item| if (item.at >= search and item.at < next) {
                    next = item.at;
                    qualifier = item.schema;
                };
                const plain = context.source[at..next];
                if (plain.len > out.len - length) return error.TextCapacity;
                @memcpy(out[length..][0..plain.len], plain);
                length += plain.len;
                at = next;
                search = next + 1;
                const schema = qualifier orelse break;
                var simple = schema.len != 0 and !types.digit(schema[0]) and !lexer.reserved(lexer.classify(schema));
                for (schema) |byte| simple = simple and ((byte >= 'a' and byte <= 'z') or types.digit(byte) or byte == '_');
                if (schema.len * 2 + 3 > out.len - length) return error.TextCapacity;
                if (!simple) {
                    out[length] = '"';
                    length += 1;
                }
                for (schema) |byte| {
                    out[length] = byte;
                    length += 1;
                    if (!simple and byte == '"') {
                        out[length] = '"';
                        length += 1;
                    }
                }
                if (!simple) {
                    out[length] = '"';
                    length += 1;
                }
                out[length] = '.';
                length += 1;
            }
            return length;
        }

        /// CREATE VIEW / CREATE MATERIALIZED VIEW: the query is bound now
        /// (its output columns become the relation's columns; a column list
        /// renames them) and stored as text, expanded again by each reader.
        /// Dependencies are the tables its plans read (and the views the
        /// statement expanded, added by the caller).
        fn bindCreateView(context: *const Context, create: *const Ast.CreateView) Error!Bound {
            const name = toName(context, create.name.name);
            const namespace = try creationNamespace(context, create.name.schema, create.temporary, true);
            if (namespace == catalog.catalog_namespace or namespace == catalog.information_namespace or namespace == catalog.toast_namespace) return error.UnsupportedStatement;
            const tag: types.CommandTag = if (create.materialized) .create_materialized_view else .create_view;
            const existing_view = context.catalog.findIn(namespace, name.slice(), context.snapshot);
            if (relationNameTaken(context, namespace, name.slice())) {
                if (create.if_not_exists) {
                    if (relationExists(context, name.slice(), true) == error.TableExists) {}
                    return .{ .noop = tag };
                }
                if (!create.replace) return relationExists(context, name.slice(), false);
                // PostgreSQL also requires CREATE in the target namespace;
                // owning the existing view alone does not authorize replacement.
                if (context.dialect == .postgres) if (context.namespace_create) |privilege|
                    try privilege.check(privilege.ptr, context.session.role, namespace, context.snapshot, true);
                if (existing_view == null or existing_view.?.kind != 'v') return error.WrongObjectType;
            }
            const plans = context.plans orelse return error.UnsupportedStatement;
            plans.reset();
            var definition = context.*;
            definition.require_populated = create.materialized and create.with_data;
            const root = try bindPlan(&definition, create.query, null, null, false);
            try resolveUnknown(context, root);
            const plan = &plans.items[root];
            if (create.column_count > plan.count) return error.Syntax;
            if (create.column_count != 0) {
                const top = &context.pool.queries[create.query];
                var star = top.set_op != .none;
                for (top.targets[0..top.count]) |*target| star = star or target.star;
                if (star) return error.UnsupportedStatement;
            }
            var out: Create = .{ .name = name, .columns = @splat(.{}), .count = plan.count, .namespace = namespace, .command = tag, .qualified = create.name.schema != null };
            if (plan.count > config.columns) return error.ColumnCapacity;
            for (0..plan.count) |index| {
                const typmod = if (plan.typmods[index] == ast.mysql_unsigned_sum_typmod) -1 else plan.typmods[index];
                // PostgreSQL: column has pseudo-type record (42P16).
                if (types.pseudoColumn(plan.tys[index], plan.typmods[index])) return error.InvalidTableDefinition;
                var column: V.Column = .{ .name = plan.names[index], .data_type = dataType(plan.tys[index]), .typmod = typmod };
                if (index < create.column_count) column.name = toName(context, create.columns[index]);
                // "could not determine which collation to use for view
                // column" (42P22, B11 wave 6).
                column.collation = try outputColumnCollation(context, plan, index);
                for (out.columns[0..index]) |*previous| if (types.same(previous.name.slice(), column.name.slice())) return error.DuplicateColumn;
                out.columns[index] = column;
            }
            const text = create.text.slice(context.source);
            if (create.check_option != 0) try checkOptionUpdatable(context, create.query, plan);
            out.extras.check_option = create.check_option;
            out.extras.view_flags = viewFlags(0, &create.view_options);
            out.extras.relkind = if (create.materialized) 'm' else 'v';
            if (context.view_qualifiers.len != 0) {
                out.extras.query.len = try qualifiedViewText(context, create.text, &out.extras.query.bytes);
            } else if (text.len > out.extras.query.bytes.len) {
                out.extras.query.len = try lexer.compactDefinition(text, &out.extras.query.bytes);
            } else {
                out.extras.query.len = text.len;
                @memcpy(out.extras.query.bytes[0..text.len], text);
            }
            for (plans.items[0..plans.len]) |*item| for (item.sources[0..item.source_count]) |*source| {
                const table = source.table orelse continue;
                const oid = context.tables[table].oid;
                var known = false;
                for (out.extras.depends[0..out.extras.depend_count]) |existing| known = known or existing == oid;
                if (known) continue;
                out.extras.depends[out.extras.depend_count] = oid;
                out.extras.depend_count += 1;
            };
            if (create.materialized) {
                out.extras.populated = create.with_data;
                if (create.with_data) out.plan = root;
            }
            if (create.replace) if (existing_view) |found| {
                const old = &context.tables[found.slot];
                if (out.count < old.column_count) return error.InvalidTableDefinition;
                for (old.columns[0..old.column_count], out.columns[0..old.column_count]) |*before, *after| {
                    if (!types.same(before.name.slice(), after.name.slice()) or before.data_type != after.data_type or before.typmod != after.typmod)
                        return error.InvalidTableDefinition;
                }
                // Stored stars are currently expanded at read time. Until
                // their projections are frozen, an added column must not
                // silently change an existing dependent view's row shape.
                if (out.count != old.column_count and dependentViews(context, old.oid)) return error.UnsupportedStatement;
                var replacement = alterOf(context, found.slot, .create_view);
                replacement.extras.check_option = out.extras.check_option;
                replacement.extras.query = out.extras.query;
                replacement.extras.depends = out.extras.depends;
                replacement.extras.depend_count = out.extras.depend_count;
                for (old.column_count..out.count) |index| {
                    replacement.columns[index] = out.columns[index];
                    replacement.sources[index] = 0xff;
                }
                replacement.count = out.count;
                return .{ .alter_table = replacement };
            };
            return .{ .create_table = out };
        }

        /// WITH CHECK OPTION needs an automatically updatable view
        /// (PostgreSQL's view_query_is_auto_updatable with updatable
        /// columns): one FROM item that is a table or a view, no DISTINCT,
        /// grouping, HAVING, set operation, WITH, LIMIT / OFFSET, aggregate
        /// or window target, and at least one plain column (0A000).
        fn checkOptionUpdatable(context: *const Context, query: u16, plan: *const Plan) Error!void {
            const q = &context.pool.queries[query];
            if (q.distinct or q.distinct_on_count != 0 or q.group_count != 0 or q.grouping_sets != none or q.rollup or q.having != none or
                q.set_op != .none or q.cte_count != 0 or q.limit_present or q.offset_present or q.item_count != 1) return error.UnsupportedStatement;
            const item = &q.items[0];
            // A view in FROM was expanded into a derived table (item.view).
            if ((item.query != none and !item.view) or item.function != none or item.sample_method != 0 or item.column_aliases != none) return error.UnsupportedStatement;
            if (plan.source_count != 1 or plan.grouped or plan.window_count != 0) return error.UnsupportedStatement;
            if (!item.view) {
                const table = plan.sources[0].table orelse return error.UnsupportedStatement;
                const kind = context.tables[table].relkind;
                if (kind != 'r' and kind != 'p') return error.UnsupportedStatement;
            }
            var plain = false;
            for (q.targets[0..q.count]) |*target| {
                if (target.star) {
                    plain = true;
                    continue;
                }
                const n = context.node(target.expr);
                if (n.kind == .aggregate or (n.kind == .function and n.window != none)) return error.UnsupportedStatement;
                plain = plain or n.kind == .column;
            }
            if (!plain) return error.UnsupportedStatement;
        }

        /// A view's check option condition, already rewritten over the
        /// statement's target table (B11 wave 5): bound like a CHECK
        /// constraint over the row, the relation named by `alias` when the
        /// base item had one.
        pub fn bindViewCheck(context: *const Context, id: u16, table: usize, alias: ?ast.Ident) Error!u16 {
            var scope = tableScope(context, table);
            if (alias) |name| {
                scope.rels[0].name = toName(context, name);
                scope.rels[0].aliased = true;
            }
            try typeExpr(context, &scope, id);
            try booleanArgument(context, id);
            return id;
        }

        /// DROP VIEW / DROP MATERIALIZED VIEW (42809 for another kind).
        fn bindDropView(context: *const Context, drop: *const Ast.Drop, materialized: bool) Error!Bound {
            const tag: types.CommandTag = if (materialized) .drop_materialized_view else .drop_view;
            const kind = if (materialized) "materialized view" else "view";
            const namespace = relationPathNamespace(context, drop.schema, drop.name) catch |err| {
                if (err == error.UndefinedSchema or err == error.TableNotFound) {
                    const described = relationAbsent(context, drop.schema, drop.name, kind, error.TableNotFound, drop.if_exists);
                    if (drop.if_exists) return .{ .noop = tag };
                    return described;
                }
                return err;
            };
            const wanted = toName(context, drop.name);
            const found = context.catalog.findIn(namespace, wanted.slice(), context.snapshot) orelse {
                const described = relationAbsent(context, drop.schema, drop.name, kind, error.TableNotFound, drop.if_exists);
                if (drop.if_exists) return .{ .noop = tag };
                return described;
            };
            if (found.kind != @as(u8, if (materialized) 'm' else 'v'))
                return if (materialized) wrongRelationKind(context, drop.name, "a materialized view", found.kind) else wrongRelationKind(context, drop.name, "a view", found.kind);
            return .{ .drop_relation = .{ .slot = found.slot, .cascade = drop.cascade, .command = tag } };
        }

        /// REFRESH MATERIALIZED VIEW: the stored query (parsed by the facade)
        /// must still produce the view's columns.
        fn bindRefresh(context: *const Context, refresh: *const Ast.Refresh) Error!Bound {
            const index = try resolveQualified(context, refresh.name.schema, refresh.name.name);
            const entry = &context.tables[index];
            if (entry.relkind != 'm') return error.WrongObjectType;
            if (refresh.query == none) return error.TableNotFound;
            const plans = context.plans orelse return error.UnsupportedStatement;
            plans.reset();
            var definition = context.*;
            definition.require_populated = refresh.with_data;
            const root = try bindPlan(&definition, refresh.query, null, null, false);
            try resolveUnknown(context, root);
            const plan = &plans.items[root];
            if (plan.count != entry.column_count) return error.InvalidObjectDefinition;
            for (0..plan.count) |column| {
                if (dataType(plan.tys[column]) != entry.columns[column].data_type) return error.InvalidObjectDefinition;
            }
            return .{ .refresh_view = .{ .slot = index, .plan = root, .with_data = refresh.with_data } };
        }

        /// CREATE TABLE ... AS query [WITH [NO] DATA]: the columns are the
        /// query's output columns (renamed by a column list).
        fn bindCreateAs(context: *const Context, create: *const Ast.CreateTable, name: V.Name, namespace: u32) Error!Bound {
            if (create.partition_of != null or create.inherits != null or create.partition_by != .none) return error.Syntax;
            const plans = context.plans orelse return error.UnsupportedStatement;
            plans.reset();
            var definition = context.*;
            definition.require_populated = create.with_data;
            const root = try bindPlan(&definition, create.as_query, null, null, false);
            try resolveUnknown(context, root);
            const plan = &plans.items[root];
            if (create.as_column_count > plan.count) return error.Syntax;
            if (plan.count > config.columns) return error.ColumnCapacity;
            var out: Create = .{ .name = name, .columns = @splat(.{}), .count = plan.count, .namespace = namespace, .command = .create_table_as };
            for (0..plan.count) |index| {
                const typmod = if (plan.typmods[index] == ast.mysql_unsigned_sum_typmod) -1 else plan.typmods[index];
                // PostgreSQL: column has pseudo-type record (42P16).
                if (types.pseudoColumn(plan.tys[index], plan.typmods[index])) return error.InvalidTableDefinition;
                var column: V.Column = .{ .name = plan.names[index], .data_type = dataType(plan.tys[index]), .typmod = typmod };
                if (index < create.as_column_count) column.name = toName(context, create.as_columns[index]);
                // "no collation was derived for column" (42P22, B11 wave 6).
                column.collation = try outputColumnCollation(context, plan, index);
                for (out.columns[0..index]) |*previous| if (types.same(previous.name.slice(), column.name.slice())) return error.DuplicateColumn;
                out.columns[index] = column;
            }
            if (create.with_data) out.plan = root;
            return .{ .create_table = out };
        }

        /// LIKE source [INCLUDING ...]: the source's columns (types, NOT NULL
        /// and, when included, defaults, generation and identity) at the
        /// LIKE position, then its CHECK constraints (CONSTRAINTS) and its
        /// primary key, UNIQUE constraints and indexes under new names
        /// (INDEXES). Foreign keys are never copied.
        fn bindLike(context: *const Context, like: *const Ast.Like, out: *Create) Error!void {
            const source_index = try resolveQualified(context, like.table.schema, like.table.name);
            const source = &context.tables[source_index];
            if (out.count + source.column_count > config.columns) return error.ColumnCapacity;
            const at = like.position;
            const shift = source.column_count;
            // Own identity / SERIAL columns after the LIKE position move.
            for (out.sequences[0..out.sequence_count]) |*seq| if (seq.column >= at) {
                seq.column += @intCast(shift);
            };
            var position = out.count;
            while (position > at) {
                position -= 1;
                out.columns[position + shift] = out.columns[position];
            }
            for (source.columns[0..source.column_count], 0..) |column, index| {
                var copy = column;
                copy.primary_key = column.primary_key and like.indexes;
                // A copied NOT NULL constraint keeps its name (PostgreSQL 18:
                // `<parent>_<column>_not_null` in a child, ddl-alter).
                copy.not_null_name = .{};
                if (column.not_null) {
                    const inherited = notNullName(source.name, &column);
                    if (!types.same(inherited.slice(), objectName(out.name.slice(), column.name.slice(), "not_null").slice())) copy.not_null_name = inherited;
                }
                switch (column.default_kind) {
                    .mysql_auto_increment => return error.UnsupportedStatement,
                    .default => if (!like.defaults) {
                        copy.default_kind = .none;
                        copy.expression = .{};
                    },
                    .generated => if (!like.generated) {
                        copy.default_kind = .none;
                        copy.expression = .{};
                        copy.virtual = false;
                    },
                    .identity_always, .identity_by_default => if (like.identity) {
                        out.sequences[out.sequence_count] = .{ .column = @intCast(at + index), .name = try identityName(out.name, copy.name), .spec = try sequence.resolve(.{ .type_oid = types.typeOid(copy.data_type) }) };
                        out.sequence_count += 1;
                    } else {
                        copy.default_kind = .none;
                    },
                    .none => {},
                }
                for (out.columns[0..out.count + shift], 0..) |*other, other_index| {
                    if (other_index >= at and other_index < at + shift) continue;
                    if (types.same(other.name.slice(), copy.name.slice())) return error.DuplicateColumn;
                }
                out.columns[at + index] = copy;
            }
            out.count += shift;
            const offset: u8 = @intCast(at);
            for (source.constraints[0..source.constraint_count]) |*constraint| {
                const wanted = switch (constraint.kind) {
                    .check => like.constraints,
                    .unique, .primary, .exclusion => like.indexes,
                    .foreign => false,
                };
                if (!wanted) continue;
                if (out.constraint_count == config.table_constraints) return error.ColumnCapacity;
                var copy = constraint.*;
                for (copy.columns[0..copy.column_count]) |*column| column.* += offset;
                // CHECK texts name columns, not positions: they keep theirs.
                if (constraint.kind != .check) {
                    var name2: [256]u8 = undefined;
                    var name2_len: usize = 0;
                    for (copy.keyColumns(), 0..) |column, index| {
                        if (index != 0) {
                            name2[name2_len] = '_';
                            name2_len += 1;
                        }
                        const part = out.columns[column].name.slice();
                        const take = @min(part.len, name2.len - name2_len);
                        @memcpy(name2[name2_len..][0..take], part[0..take]);
                        name2_len += take;
                    }
                    copy.name = if (constraint.kind == .primary) objectName(out.name.slice(), "", "pkey") else chooseName(context, out.namespace, out.name.slice(), name2[0..name2_len], if (constraint.kind == .unique) "key" else "excl", out.constraints[0..out.constraint_count], true);
                }
                out.constraints[out.constraint_count] = copy;
                out.constraint_count += 1;
            }
            if (like.indexes) for (source.indexes[0..source.index_count]) |*index| {
                if (out.extras.index_count == S.index_capacity) return error.IndexCapacity;
                var copy = index.*;
                copy.oid = 0;
                for (copy.keys[0..copy.key_count]) |*key| if (key.* != S.expression_key) {
                    key.* += offset;
                };
                for (copy.includes[0..copy.include_count]) |*key| key.* += offset;
                copy.name = chooseIndexName(context, out.name.slice(), out.namespace, out.columns[0..out.count], copy.keyColumns(), copy.expressions.slice(), out.extras.indexes[0..out.extras.index_count]);
                out.extras.indexes[out.extras.index_count] = copy;
                out.extras.index_count += 1;
            };
        }

        /// MERGE: the target is relation 0, the USING source relation 1 (a
        /// `SELECT * FROM source` plan, like UPDATE FROM); ON and every WHEN
        /// condition, SET and INSERT value bind over both.
        fn bindMerge(context: *const Context, merge: *const Ast.Merge) Error!Bound {
            const index = try modifyingTable(context, try resolveQualified(context, merge.table.schema, merge.table.name), false);
            const entry = &context.tables[index];
            if (entry.primary_column) |key| if (entry.columns[key].default_kind == .mysql_auto_increment)
                return error.UnsupportedStatement;
            var scope = tableScope(context, index);
            if (merge.table.alias) |alias| {
                scope.rels[0].name = toName(context, alias);
                scope.rels[0].aliased = true;
            }
            var out: Merge = .{ .table = index, .source = none, .on = none };
            try bindSources(context, merge.source, &scope, &out.source, &out.offsets);
            out.on = try bindWhere(context, &scope, merge.on);
            try bindChecks(context, index, entry, &out.checks);
            for (merge.whens[0..merge.when_count]) |*when| {
                var bound: MergeWhen = .{ .matched = when.matched, .by_source = when.by_source, .action = when.action };
                if (when.condition != none) bound.condition = try bindWhere(context, &scope, when.condition);
                switch (when.action) {
                    .update => {
                        try bindAssignments(context, &scope, entry, when.assignments[0..when.count], &bound.values);
                        const needed = assignedDefaults(context, &bound.values);
                        try bindDefaults(context, index, entry, &needed, &bound.defaults, &bound.generated);
                    },
                    .insert => {
                        var mapping: [config.columns]usize = undefined;
                        var count: usize = 0;
                        if (when.column_count != 0) {
                            var mapped: [config.columns]bool = @splat(false);
                            for (when.columns[0..when.column_count]) |ident| {
                                const column = try columnIndex(context, entry, ident);
                                if (mapped[column]) return error.DuplicateColumn;
                                mapped[column] = true;
                                mapping[count] = column;
                                count += 1;
                            }
                        } else {
                            count = entry.column_count;
                            for (0..count) |column| mapping[column] = column;
                        }
                        if (when.values != none) {
                            if (context.node(when.values).integer > count) return error.Syntax;
                            var item = context.node(when.values).b;
                            var position: usize = 0;
                            while (item != none) : (position += 1) {
                                const next = context.node(item).next;
                                const column = mapping[position];
                                if (context.node(item).kind == .default_value) {
                                    bound.values[column] = item;
                                } else {
                                    if (!try explicitValue(&entry.columns[column], .none)) {
                                        bound.values[column] = none;
                                    } else {
                                        try typeExpr(context, &scope, item);
                                        bound.values[column] = try assignment(context, item, &entry.columns[column]);
                                    }
                                }
                                item = next;
                            }
                        }
                        var needed: [config.columns]bool = @splat(false);
                        for (bound.values, 0..) |id, column| needed[column] = id == none or context.node(id).kind == .default_value;
                        try bindDefaults(context, index, entry, &needed, &bound.defaults, &bound.generated);
                    },
                    .delete, .nothing => {},
                }
                out.whens[out.when_count] = bound;
                out.when_count += 1;
            }
            return .{ .merge = out };
        }

        /// SET CONSTRAINTS names: every visible constraint with the name
        /// (42704 when none, 42809 when one is not deferrable).
        fn bindSetConstraints(context: *const Context, set: *const Ast.SetConstraints) Error!Bound {
            var out: SetConstraints = .{ .all = set.all, .deferred = set.deferred };
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (set.names[0..set.count]) |ident| {
                const name = toName(context, ident);
                var found = false;
                for (slots[0..count]) |slot| {
                    const entry = &context.tables[slot];
                    for (entry.constraints[0..entry.constraint_count]) |*constraint| {
                        if (!types.same(constraint.name.slice(), name.slice())) continue;
                        if (!constraint.deferrable) return error.WrongObjectType;
                        if (out.count == out.names.len) return error.TableCapacity;
                        out.names[out.count] = .{ .oid = entry.oid, .name = name };
                        out.count += 1;
                        found = true;
                    }
                }
                // Constraint triggers are constraints too (B11 wave 5).
                if (context.routines) |objects| for (&objects.triggers) |*trigger| {
                    if (!trigger.live or !trigger.constraint or !trigger.stamp.visible(context.snapshot) or !types.same(trigger.name.slice(), name.slice())) continue;
                    if (!trigger.deferrable) return error.WrongObjectType;
                    if (out.count == out.names.len) return error.TableCapacity;
                    out.names[out.count] = .{ .oid = trigger.table_oid, .name = name };
                    out.count += 1;
                    found = true;
                };
                if (!found) return error.UndefinedObject;
            }
            return .{ .set_constraints = out };
        }

        /// CREATE TABLE name PARTITION OF parent FOR VALUES ...: the parent's
        /// columns and CHECK constraints, a constant bound of its strategy
        /// (42P16 otherwise) that is not empty and overlaps no sibling
        /// partition (42P17); at most one DEFAULT partition.
        fn bindPartitionOf(context: *const Context, create: *const Ast.CreateTable, name: V.Name, namespace: u32, parent: Ast.TableRef) Error!Bound {
            const parent_index = try resolveQualified(context, parent.schema, parent.name);
            const entry = &context.tables[parent_index];
            if (entry.relkind != 'p') return error.WrongObjectType;
            var out: Create = .{ .name = name, .columns = @splat(.{}), .count = 0, .namespace = namespace };
            // The partition's own PRIMARY KEY / UNIQUE constraints enforce
            // the partitioned table's (ddl-dml, wave 4).
            const like: Ast.Like = .{ .table = parent, .position = 0, .defaults = true, .constraints = true, .generated = true, .indexes = true };
            try bindLike(context, &like, &out);
            out.extras.parent = entry.oid;
            const bound = try partitionSpec(context, entry, &create.bound);
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            for (slots[0..count]) |slot| {
                const sibling = &context.tables[slot];
                if (sibling.parent != entry.oid) continue;
                if (S.partitionsOverlap(&sibling.partition, &bound)) return error.InvalidObjectDefinition;
            }
            out.extras.partition = bound;
            return .{ .create_table = out };
        }

        /// FOR VALUES ... / DEFAULT of a partition of `entry` (CREATE TABLE
        /// ... PARTITION OF and ATTACH PARTITION).
        fn partitionSpec(context: *const Context, entry: *const S.Table, spec: *const Ast.PartitionBound) Error!S.Partition {
            const strategy = entry.partition.strategy;
            const key_column = &entry.columns[entry.partition.key];
            var bound: S.Partition = .{};
            const empty: Scope = .{};
            switch (spec.kind) {
                .none => return error.Syntax,
                .default => bound.bound = .default,
                .range => {
                    if (strategy != .range) return error.InvalidTableDefinition;
                    bound.bound = .range;
                    bound.count = 2;
                    for (spec.values[0..2], 0..) |id, position| {
                        if (id == none) {
                            bound.unbounded |= @as(u8, 1) << @intCast(position);
                            continue;
                        }
                        bound.values[position] = try boundValue(context, &empty, id, key_column);
                    }
                    if (bound.unbounded == 0 and V.compare(&bound.values[0], &bound.values[1]) >= 0) return error.InvalidObjectDefinition;
                },
                .list => {
                    if (strategy != .list) return error.InvalidTableDefinition;
                    bound.bound = .list;
                    for (spec.values[0..spec.count]) |id| {
                        bound.values[bound.count] = try boundValue(context, &empty, id, key_column);
                        bound.count += 1;
                    }
                },
            }
            return bound;
        }

        fn boundValue(context: *const Context, scope: *const Scope, id: u16, column: *const V.Column) Error!V.Cell {
            try typeExpr(context, scope, id);
            const assigned = try assignment(context, id, column);
            if (!isConstant(context, assigned)) return error.InvalidTableDefinition;
            const cell = try generatedValue(context, assigned);
            if (cell == .null_value) return error.InvalidTableDefinition;
            return cell;
        }

        /// The identity ALTER TABLE of a table (facade-built rewrites such as
        /// DROP ... CASCADE removing a foreign key).
        pub fn identityAlter(context: *const Context, index: usize) AlterTable {
            return alterOf(context, index, .alter_table);
        }

        /// A bound DEFAULT of column `column` of table `index` (NULL when it
        /// has none), for ON DELETE / UPDATE SET DEFAULT.
        pub fn columnDefault(context: *const Context, index: usize, column: usize) Error!u16 {
            const entry = &context.tables[index];
            const definition = &entry.columns[column];
            return switch (definition.default_kind) {
                .default => try bindExpressionText(context, definition, null, storedSource(index, column)),
                .identity_always, .identity_by_default => try context.pool.add(.{ .kind = .function, .func = .identity_next, .integer = @intCast(index), .column = @intCast(column), .ty = types.typeOfData(definition.data_type) }),
                else => none,
            };
        }

        /// A user table (not a sequence or view): 42P01 when missing, 42809
        /// for another relation kind.
        fn resolveRelationTable(context: *const Context, reference: Ast.TableRef) Error!usize {
            if (reference.schema != null) {
                const slot = try resolveQualified(context, reference.schema, reference.name);
                const kind = context.tables[slot].relkind;
                if (kind != 'r' and kind != 'p') return error.WrongObjectType;
                return slot;
            }
            const wanted = toName(context, reference.name);
            if (context.routine_path_known) {
                const namespace = try relationPathNamespace(context, null, reference.name);
                const found = context.catalog.findIn(namespace, wanted.slice(), context.snapshot) orelse return error.TableNotFound;
                if (found.kind != 'r' and found.kind != 'p') return error.WrongObjectType;
                return found.slot;
            }
            if (!publicLookup(context, reference.name)) return error.TableNotFound;
            const found = context.catalog.find(wanted.slice(), context.snapshot) orelse return error.TableNotFound;
            if (found.kind != 'r' and found.kind != 'p') return error.WrongObjectType;
            return found.slot;
        }

        /// TRUNCATE also empties every inheritance child and partition of a
        /// listed table (ONLY is not distinguished).
        fn bindTruncate(context: *const Context, truncate: *const Ast.Truncate) Error!Truncate {
            var out: Truncate = .{ .restart_identity = truncate.restart_identity };
            // ONLY names keep their children unless another item names them.
            var only: [config.tables]bool = @splat(false);
            for (truncate.tables[0..truncate.count], truncate.only[0..truncate.count]) |reference, only_item| {
                const index: u8 = @intCast(try resolveRelationTable(context, reference));
                // A partitioned table holds no rows: ONLY is 42809.
                if (only_item and context.tables[index].relkind == 'p') return error.WrongObjectType;
                for (out.tables[0..out.count], 0..) |previous, position| {
                    if (previous == index) {
                        only[position] = only[position] and only_item;
                        break;
                    }
                } else {
                    out.tables[out.count] = index;
                    only[out.count] = only_item;
                    out.count += 1;
                }
            }
            var slots: [K.relation_rows]usize = undefined;
            const count = visibleTables(context, &slots);
            var position: usize = 0;
            while (position < out.count) {
                var next = position + 1;
                defer position = next;
                const oid = context.tables[out.tables[position]].oid;
                // CASCADE: every table with a foreign key to a truncated
                // table (itself, not its children, as PostgreSQL).
                if (truncate.cascade) for (slots[0..count]) |slot| {
                    const other = &context.tables[slot];
                    var references = false;
                    for (other.constraints[0..other.constraint_count]) |*constraint| references = references or (constraint.kind == .foreign and constraint.ref_oid == oid);
                    if (!references) continue;
                    for (out.tables[0..out.count]) |previous| {
                        if (previous == slot) break;
                    } else {
                        if (out.count == out.tables.len) return error.TableCapacity;
                        out.tables[out.count] = @intCast(slot);
                        only[out.count] = true;
                        out.count += 1;
                    }
                };
                if (only[position]) continue;
                for (slots[0..count]) |slot| {
                    if (context.tables[slot].parent != oid) continue;
                    for (out.tables[0..out.count], 0..) |previous, listed| {
                        if (previous != slot) continue;
                        // A child named with ONLY is still reached through
                        // its parent, with its own children (rescan).
                        if (only[listed]) {
                            only[listed] = false;
                            next = @min(next, listed);
                        }
                        break;
                    } else {
                        if (out.count == out.tables.len) return error.TableCapacity;
                        out.tables[out.count] = @intCast(slot);
                        only[out.count] = false;
                        out.count += 1;
                    }
                }
            }
            return out;
        }

        /// COPY's target: field p fills column mapping[p]; every other
        /// column takes its default (identity, DEFAULT, NULL) and generated
        /// columns are computed. COPY TO lists the columns it emits.
        pub const Copy = struct {
            table: usize,
            mapping: [config.columns]u8 = undefined,
            count: usize = 0,
            force_quote: [config.columns]bool = @splat(false),
            defaults: [config.columns]u16 = @splat(none),
            generated: [config.columns]u16 = @splat(none),
            checks: [config.table_constraints]u16 = @splat(none),
        };

        /// PostgreSQL CopyGetAttnums: without a column list every
        /// non-generated column in order; listed generated columns are
        /// 42P10, repeated ones 42701. Identity columns accept the supplied
        /// value (COPY ignores GENERATED ALWAYS, as PostgreSQL does).
        pub fn bindCopy(context: *const Context, copy: *const Ast.Copy, with_defaults: bool) Error!Copy {
            const index = try writableTable(context, try resolveQualified(context, copy.table.schema, copy.table.name), false);
            const entry = &context.tables[index];
            if (entry.primary_column) |key| if (copy.direction == .from and entry.columns[key].default_kind == .mysql_auto_increment)
                return error.UnsupportedStatement;
            var out: Copy = .{ .table = index };
            if (copy.explicit_columns) {
                var mapped: [config.columns]bool = @splat(false);
                for (copy.columns[0..copy.column_count]) |ident| {
                    const column = try columnIndex(context, entry, ident);
                    if (mapped[column]) return error.DuplicateColumn;
                    if (entry.columns[column].default_kind == .generated) return error.InvalidColumnReference;
                    mapped[column] = true;
                    out.mapping[out.count] = @intCast(column);
                    out.count += 1;
                }
            } else {
                for (entry.columns[0..entry.column_count], 0..) |*column, position| {
                    if (column.default_kind == .generated) continue;
                    out.mapping[out.count] = @intCast(position);
                    out.count += 1;
                }
            }
            if (copy.force_quote_count != 0) {
                var requested: [config.columns]bool = @splat(false);
                for (copy.force_quote_columns[0..copy.force_quote_count]) |*name| {
                    const column = try namedColumn(entry, name.slice());
                    if (entry.columns[column].default_kind == .generated) return error.InvalidColumnReference;
                    if (requested[column]) return error.DuplicateColumn;
                    requested[column] = true;
                }
                for (out.mapping[0..out.count], 0..) |column, field| {
                    out.force_quote[field] = requested[column];
                    requested[column] = false;
                }
                for (requested) |missing| if (missing) return error.InvalidColumnReference;
            }
            if (with_defaults) {
                var needed: [config.columns]bool = @splat(true);
                for (out.mapping[0..out.count]) |column| needed[column] = false;
                try bindDefaults(context, index, entry, &needed, &out.defaults, &out.generated);
                try bindChecks(context, index, entry, &out.checks);
            }
            try validateDiscardedRows(context);
            if(context.pool.planned_nulls) {
                var seen:PlannedValidation=.{};
                try validatePlannedStored(context,&seen,index,&out.defaults);
                try validatePlannedStored(context,&seen,index,&out.generated);
            }
            return out;
        }
    };
}
