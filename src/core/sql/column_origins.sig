//! Which table column each output column of a bound SELECT is.
//!
//! MySQL's column definitions name the base table and column of every
//! result column, and its key flags (`org_table`, `org_name`, PRI_KEY_FLAG):
//! JDBC's updatable result sets, mysqldump and several ORMs read them. The
//! MySQL codec asks before it runs a SELECT. The TDS codec asks for browse
//! mode, server cursors and descriptions only (tds_origins.sig). No other
//! path comes here.
//!
//! An output column has an origin when it is the bare column of a table,
//! seen through any number of derived tables, views, CTEs and GROUP BY keys.
//! Expressions and set operations have none.
const ast = @import("ast.sig");
const lexer = @import("lexer.sig");
const types = @import("types.sig");
const binder_module = @import("binder.sig");
const storage = @import("storage.sig");
const mysql_functions = @import("mysql_functions.sig");

pub fn Origins(comptime config: types.Config) type {
    const V = types.Values(config);
    const S = storage.Storage(config);
    const A = ast.Ast(config);
    const B = binder_module.Binder(config);
    const none = ast.none;

    return struct {
        pub const Origin = struct {
            /// The name the query reads the table by.
            alias: V.Name,
            table: *const V.Name,
            column: *const V.Column,
            /// NOT NULL, and no outer join of the query can null it.
            not_null: bool,
            primary: bool,
            /// The only column of a unique key.
            unique: bool,
            /// The first column of a key that allows duplicates of it.
            multiple: bool,
            /// The table's schema (pg_namespace OID).
            namespace: u32,
            /// The key that finds a row again: the primary key, else the
            /// first unique key without a nullable column. The column's
            /// place in it (1-based; 0: not in it) and its column count.
            key_ordinal: u16,
            key_count: u16,
        };

        /// Calls `each(context, column, origin)` for every output column of
        /// `bound`; origin is null for an expression. Pointers in it are
        /// valid during the call only. A context with a `takeOrder` gets the
        /// ORDER BY keys as well: `takeOrder(position, output, descending)`,
        /// where `output` is null for a key that is no output column.
        pub fn report(tables: []const S.Table, plans: []const B.Plan, pool: *const A.Pool, statement: *const A.Statement, source: []const u8, bound: *const B.Bound, context: anytype, comptime each: anytype) void {
            switch (bound.*) {
                .select => |*select| for (0..select.count) |index| {
                    each(context, index, if (select.table) |table| simple(tables, pool, statement, source, table, select.targets[index]) else null);
                },
                .query => |root| for (0..plans[root].count) |index| each(context, index, traced(tables, plans, pool, source, root, index)),
                else => {},
            }
            if (comptime @hasDecl(@TypeOf(context.*), "takeOrder")) switch (bound.*) {
                .select => |*select| for (select.order[0..select.order_count], 0..) |key, position| {
                    context.takeOrder(position, listed(pool, select.targets[0..select.count], key.expr), key.descending);
                },
                .query => |root| {
                    const plan = &plans[root];
                    for (plan.order[0..plan.order_count], 0..) |key, position| {
                        // Keys past the output columns are hidden ones.
                        context.takeOrder(position, if (key.column < plan.count) @as(?usize, key.column) else null, key.descending);
                    }
                },
                else => {},
            };
        }

        /// The output column that is the expression `key`.
        fn listed(pool: *const A.Pool, targets: []const u16, key: u16) ?usize {
            if (key == none or key >= pool.len) return null;
            const wanted = &pool.nodes[key];
            for (targets, 0..) |target, index| {
                if (target == key) return index;
                if (target == none or target >= pool.len) continue;
                const node = &pool.nodes[target];
                if (node.kind == .column and wanted.kind == .column and node.level == 0 and wanted.level == 0 and
                    node.relation == wanted.relation and node.column == wanted.column) return index;
            }
            return null;
        }

        fn simple(tables: []const S.Table, pool: *const A.Pool, statement: *const A.Statement, source: []const u8, table: usize, target: u16) ?Origin {
            if (target == none or target >= pool.len) return null;
            const node = &pool.nodes[target];
            if (node.kind != .column or node.level != 0) return null;
            var out = describe(&tables[table], node.column, true) orelse return null;
            if (statement.* == .select and statement.select < pool.query_len) if (pool.queries[statement.select].from) |*from| {
                if (from.alias) |alias| decode(source, alias, &out.alias);
            };
            return out;
        }

        fn traced(tables: []const S.Table, plans: []const B.Plan, pool: *const A.Pool, source: []const u8, root: usize, output: usize) ?Origin {
            var plan = &plans[root];
            var column = output;
            var alias: ?V.Name = null;
            var required = true;
            // Every step goes one derived table down.
            for (0..plans.len) |_| {
                if (plan.set_op != .none or column >= plan.count or column >= plan.targets.len) return null;
                var target = plan.targets[column];
                if (target == none or target >= pool.len) return null;
                var node = &pool.nodes[target];
                if (node.kind == .column and node.level == 0 and node.relation == ast.groupRelation(config)) {
                    if (node.column >= plan.key_count) return null;
                    target = plan.keys[node.column];
                    if (target == none or target >= pool.len) return null;
                    node = &pool.nodes[target];
                }
                if (node.kind != .column or node.level != 0 or node.relation >= plan.source_count) return null;
                const item = &plan.sources[node.relation];
                // A row an outer join adds has NULL in a NOT NULL column.
                for (plan.sources[0..plan.source_count]) |*other| switch (other.join) {
                    .first, .cross, .inner => {},
                    .left, .right, .full => required = false,
                };
                // ROLLUP adds rows whose keys are NULL.
                if (plan.rollup) required = false;
                if (alias == null) alias = itemName(pool, source, plan, node.relation);
                if (item.table) |table| {
                    if (item.plan != none or item.view != null) return null;
                    var out = describe(&tables[table], node.column, required) orelse return null;
                    if (alias) |name| out.alias = name;
                    return out;
                }
                if (item.plan == none or item.plan >= plans.len or item.expansion) return null;
                column = node.column;
                plan = &plans[item.plan];
            }
            return null;
        }

        fn itemName(pool: *const A.Pool, source: []const u8, plan: *const B.Plan, item: usize) ?V.Name {
            if (plan.block == none or plan.block >= pool.query_len) return null;
            const query = &pool.queries[plan.block];
            if (query.item_count != plan.source_count or item >= query.item_count) return null;
            const from = &query.items[item];
            var out: V.Name = .{};
            decode(source, from.alias orelse if (from.name.len != 0) from.name else return null, &out);
            return if (out.len != 0) out else null;
        }

        fn describe(table: *const S.Table, number: usize, required: bool) ?Origin {
            if (number >= table.column_count) return null;
            const column = &table.columns[number];
            var out: Origin = .{ .alias = table.name, .table = &table.name, .column = column, .not_null = required and column.not_null, .primary = column.primary_key, .unique = false, .multiple = false, .namespace = table.namespace, .key_ordinal = 0, .key_count = 0 };
            for (table.constraints[0..table.constraint_count]) |*constraint| switch (constraint.kind) {
                .primary => {
                    for (constraint.keyColumns()) |part| if (part == number) {
                        out.primary = true;
                    };
                },
                .unique => keyed(&out, constraint.keyColumns(), number, true),
                else => {},
            };
            for (table.indexes[0..table.index_count]) |*index| {
                keyed(&out, index.keyColumns(), number, index.unique);
                if (comptime config.mysql_dialect) folded(&out, index, column.name.slice());
            }
            if (out.primary) {
                out.unique = false;
                out.multiple = false;
                out.not_null = required;
            } else if (out.unique) out.multiple = false;
            identify(table, number, &out);
            return out;
        }

        fn identify(table: *const S.Table, number: usize, out: *Origin) void {
            for (table.constraints[0..table.constraint_count]) |*constraint| {
                if (constraint.kind == .primary) return place(constraint.keyColumns(), number, out);
            }
            // A primary key of one column may have no constraint entry.
            for (table.columns[0..table.column_count], 0..) |*column, index| {
                if (!column.primary_key) continue;
                out.key_count = 1;
                out.key_ordinal = @intFromBool(index == number);
                return;
            }
            for (table.constraints[0..table.constraint_count]) |*constraint| {
                if (constraint.kind == .unique and allRequired(table, constraint.keyColumns())) return place(constraint.keyColumns(), number, out);
            }
            for (table.indexes[0..table.index_count]) |*index| {
                if (!index.unique or index.expressions.len != 0 or index.predicate.len != 0 or index.invalid()) continue;
                if (allRequired(table, index.keyColumns())) return place(index.keyColumns(), number, out);
            }
        }

        fn allRequired(table: *const S.Table, columns: []const S.ColumnNumber) bool {
            for (columns) |column| if (column >= table.column_count or !table.columns[column].not_null) return false;
            return columns.len != 0;
        }

        fn place(columns: []const S.ColumnNumber, number: usize, out: *Origin) void {
            out.key_count = @intCast(columns.len);
            for (columns, 1..) |column, ordinal| if (column == number) {
                out.key_ordinal = @intCast(ordinal);
            };
        }

        fn keyed(out: *Origin, columns: []const S.ColumnNumber, number: usize, unique: bool) void {
            if (columns.len == 0 or columns[0] != number) return;
            if (unique and columns.len == 1) out.unique = true else out.multiple = true;
        }

        /// A key the MySQL layer made over `lower(column)`, a
        /// case-insensitive column's, or over a prefix of it.
        fn folded(out: *Origin, index: *const S.Index, name: []const u8) void {
            const columns = index.keyColumns();
            if (columns.len == 0 or columns[0] != S.expression_key) return;
            const texts = index.expressions.slice();
            var end: usize = 0;
            while (end < texts.len and texts[end] != 0) end += 1;
            const part = mysql_functions.keyPart(texts[0..end]) orelse return;
            if (!types.same(part.name, name)) return;
            if (index.unique and columns.len == 1 and part.prefix == 0) out.unique = true else out.multiple = true;
        }

        fn decode(source: []const u8, id: ast.Ident, out: *V.Name) void {
            var buffer: [512]u8 = undefined;
            const length = @min(id.len, out.bytes.len);
            if (id.quoted) {
                if (id.len > buffer.len or id.span.start + id.span.len > source.len) return;
                lexer.decodeQuotedIdentifier(source, .{ .start = id.span.start, .end = id.span.start + id.span.len, .len = id.len }, &buffer);
                @memcpy(out.bytes[0..length], buffer[0..length]);
            } else {
                if (id.span.start + id.span.len > source.len) return;
                for (id.span.slice(source)[0..length], 0..) |byte, index| out.bytes[index] = types.lower(byte);
            }
            out.len = length;
        }
    };
}
