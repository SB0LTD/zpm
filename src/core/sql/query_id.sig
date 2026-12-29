//! Query identifiers (0.5.2, pgdetail lane): one 64-bit number for all
//! statements of one shape, as PostgreSQL's queryjumblefuncs.c gives
//! pg_stat_activity.query_id and EXPLAIN VERBOSE's "Query Identifier".
//!
//! The identifier is a hash of the statement's parse tree with its names
//! resolved: a column is its FROM item and position (`a`, `t.a` and a `*`
//! over the same table agree), ORDER BY and GROUP BY positions and output
//! names are the select-list entry they stand for, and constants are left
//! out, a list of nothing but constants whatever its length (PostgreSQL
//! 18). A relation counts by the name it goes by in the statement (its
//! alias, else its name), as PostgreSQL 18's does, so the tables of two
//! schemas share an identifier. Output column names, comments, white
//! space, letter case and redundant parentheses count for nothing.
//! PostgreSQL's own values differ: they hash its node structures.
//!
//! What has no query tree (a utility statement), and a data-modifying
//! statement inside WITH, hashes its words and symbols, constants left out.
//!
//! Nothing here runs for a statement on its own: the identifier is computed
//! from the statement's text when EXPLAIN VERBOSE prints it or
//! pg_stat_activity is read, and is kept nowhere. The tree is parsed above
//! the live entries of the caller's pool, which the caller cuts back.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("lexer.sig");
const ast = @import("ast.sig");
const parser = @import("parser.sig");

const none = ast.none;

/// The relations a statement's names stand for.
pub const Catalog = struct {
    ptr: *const anyopaque,
    /// The position of `column` in the relation `schema`.`name` (`schema`
    /// empty: on the search path): null for no such relation.
    column: *const fn (ptr: *const anyopaque, schema: []const u8, name: []const u8, column: []const u8) ?Position,
    /// The relation's column count; null for no such relation.
    width: *const fn (ptr: *const anyopaque, schema: []const u8, name: []const u8) ?usize,

    pub const Position = union(enum) { absent, at: usize };
};

/// Where the statement EXPLAIN explains starts in `source`, or 0 when
/// `source` is no EXPLAIN.
pub fn explained(source: []const u8) usize {
    var tokens: lexer.Tokenizer = .{ .source = source, .text_limit = source.len };
    var token = tokens.next() catch return 0;
    if (!word(source, token, "explain")) return 0;
    token = tokens.next() catch return 0;
    if (token.kind == .symbol and token.symbol == .lparen) {
        // The option list; `(SELECT ...)` is a query.
        const open = token.start;
        token = tokens.next() catch return 0;
        if (word(source, token, "select") or word(source, token, "with") or word(source, token, "values") or word(source, token, "table") or
            (token.kind == .symbol and token.symbol == .lparen)) return open;
        while (!(token.kind == .symbol and token.symbol == .rparen)) {
            if (token.kind == .end) return 0;
            token = tokens.next() catch return 0;
        }
        token = tokens.next() catch return 0;
    } else {
        if (word(source, token, "analyze") or word(source, token, "analyse")) token = tokens.next() catch return 0;
        if (word(source, token, "verbose")) token = tokens.next() catch return 0;
    }
    if (word(source, token, "declare")) {
        // DECLARE name ... CURSOR ... FOR query.
        while (!word(source, token, "for")) {
            if (token.kind == .end) return 0;
            token = tokens.next() catch return 0;
        }
        token = tokens.next() catch return 0;
    }
    return token.start - token.prefix;
}

fn word(source: []const u8, token: lexer.Token, expected: []const u8) bool {
    return token.kind == .word and types.keyword(token.raw(source), expected);
}

pub fn QueryId(comptime config: types.Config) type {
    const Ast = ast.Ast(config);
    const Parser = parser.Parser(config);
    return struct {
        const Self = @This();

        /// An identifier as the catalog spells it.
        const Name = struct {
            bytes: [@max(64, config.name_bytes)]u8 = undefined,
            len: usize = 0,

            fn slice(self: *const Name) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        /// One level of names: a query block's FROM items, and for a
        /// data-modifying statement its target relation before them.
        const Scope = struct {
            parent: ?*const Scope = null,
            block: u16 = none,
            /// A block holding only the statement's WITH list.
            with: u16 = none,
            target: ?Ast.TableRef = null,
        };

        source: []const u8,
        pool: *Ast.Pool,
        catalog: ?Catalog,
        hash: u64 = 0xcbf29ce484222325,
        /// Nodes left to visit: a tree larger than its pool is a cycle.
        budget: usize = 4 * config.expr_nodes,
        /// The statement holds something this tree walk cannot name.
        failed: bool = false,

        /// The identifier of the one statement `source` holds (a trailing
        /// `;` is no part of it); null for an empty text or one the
        /// tokenizer refuses. Entries are added to `pool` and left there.
        pub fn identify(source: []const u8, pool: *Ast.Pool, catalog: ?Catalog) ?i64 {
            var tokens: lexer.Tokenizer = .{ .source = source, .text_limit = source.len };
            const first = tokens.next() catch return null;
            if (first.kind == .end) return null;
            var end: usize = 0;
            var token = first;
            while (token.kind != .end) {
                if (!(token.kind == .symbol and token.symbol == .semicolon)) end = token.end + token.suffix;
                token = tokens.next() catch return null;
            }
            if (end == 0) return null;
            const text = source[0..end];
            var self: Self = .{ .source = text, .pool = pool, .catalog = catalog };
            const start = first.start - first.prefix;
            // A statement beyond the pool's room has no identifier: its
            // words would give it another one than it has elsewhere.
            const known = self.statement(first, start) catch |err| switch (err) {
                error.Syntax, error.UnsupportedStatement => false,
                else => return null,
            };
            if (!known or self.failed) {
                self.hash = 0x84222325cbf29ce4;
                self.words() catch return null;
            }
            // Zero is "not computed".
            const value: u64 = if (self.hash == 0) 1 else self.hash;
            return @bitCast(value);
        }

        fn mix(self: *Self, value: u64) void {
            self.hash = (self.hash ^ value) *% 0x9e3779b97f4a7c15;
            self.hash ^= self.hash >> 32;
        }

        fn bytes(self: *Self, text: []const u8) void {
            self.mix(text.len);
            for (text) |byte| self.hash = (self.hash ^ byte) *% 0x100000001b3;
            self.mix(0);
        }

        /// FNV-1a of a mark in the hash.
        fn label(comptime what: []const u8) u64 {
            var value: u64 = 0xcbf29ce484222325;
            for (what) |byte| value = (value ^ byte) *% 0x100000001b3;
            return value;
        }

        fn tag(self: *Self, comptime what: []const u8) void {
            self.mix(comptime label(what));
        }

        fn flag(self: *Self, value: bool) void {
            self.mix(@intFromBool(value));
        }

        fn decode(self: *Self, name: ast.Ident) Name {
            var out: Name = .{};
            if (name.len > out.bytes.len) {
                self.failed = true;
                return out;
            }
            out.len = name.len;
            if (name.quoted) {
                lexer.decodeQuotedIdentifier(self.source, .{ .start = name.span.start, .end = name.span.start + name.span.len, .len = name.len }, &out.bytes);
            } else for (name.span.slice(self.source), 0..) |byte, index| {
                if (index == out.len) break;
                out.bytes[index] = types.lower(byte);
            }
            return out;
        }

        fn ident(self: *Self, name: ast.Ident) void {
            const decoded = self.decode(name);
            self.bytes(decoded.slice());
        }

        fn optional(self: *Self, name: ?ast.Ident) void {
            if (name) |given| self.ident(given) else self.tag("no name");
        }

        fn names(self: *Self, run: ast.Run) void {
            self.mix(run.len);
            for (self.pool.namesOf(run)) |name| self.ident(name);
        }

        // ---- statements -------------------------------------------------

        /// Hashes a query or data-modifying statement; false for any other.
        fn statement(self: *Self, first: lexer.Token, start: usize) types.Error!bool {
            const query = word(self.source, first, "select") or word(self.source, first, "values") or word(self.source, first, "table") or
                (first.kind == .symbol and first.symbol == .lparen);
            if (query) {
                const block = try Parser.parseQueryAt(self.source, start, self.source.len, self.pool);
                self.select(block, null);
                return true;
            }
            const writes = word(self.source, first, "insert") or word(self.source, first, "update") or word(self.source, first, "delete") or
                word(self.source, first, "merge") or word(self.source, first, "with");
            if (!writes) return false;
            const parsed = try Parser.parseStatementAt(self.source, start, self.source.len, self.pool);
            switch (parsed) {
                .select, .query => |block| self.select(block, null),
                .insert => |*insert| self.insertion(insert),
                .update => |*update| {
                    const scope: Scope = .{ .block = update.from, .with = update.with, .target = .{ .schema = update.schema, .name = update.table, .alias = update.alias } };
                    self.tag("update");
                    self.withList(update.with, &scope);
                    self.target(&scope, update.only);
                    self.fromBlock(update.from, &scope);
                    self.assignments(update.assignments, &scope);
                    self.child(update.where, &scope);
                    self.optional(update.current_of);
                    self.returning(&update.returning, &scope);
                },
                .delete => |*delete| {
                    const scope: Scope = .{ .block = delete.using, .with = delete.with, .target = .{ .schema = delete.schema, .name = delete.table, .alias = delete.alias } };
                    self.tag("delete");
                    self.withList(delete.with, &scope);
                    self.target(&scope, delete.only);
                    self.fromBlock(delete.using, &scope);
                    self.child(delete.where, &scope);
                    self.optional(delete.current_of);
                    self.returning(&delete.returning, &scope);
                },
                .merge => |*merge| self.merging(merge),
                else => return false,
            }
            return true;
        }

        fn insertion(self: *Self, insert: *const Ast.Insert) void {
            const scope: Scope = .{ .with = insert.with, .target = .{ .schema = insert.schema, .name = insert.table, .alias = insert.alias } };
            self.tag("insert");
            self.withList(insert.with, &scope);
            self.target(&scope, false);
            self.flag(insert.explicit_columns);
            self.names(insert.columns);
            self.children(insert.indirection, &scope);
            self.mix(@intFromEnum(insert.source));
            self.mix(@intFromEnum(insert.overriding));
            self.children(insert.rows, &scope);
            if (insert.query != none) {
                const outer: Scope = .{ .with = insert.with };
                self.select(insert.query, &outer);
            }
            if (insert.conflict) |*conflict| {
                self.tag("on conflict");
                self.names(conflict.columns);
                self.optional(conflict.constraint);
                self.mix(@intFromEnum(conflict.action));
                for (self.pool.nodeListOf(conflict.expressions)) |id| self.child(id, &scope);
                for (self.pool.nodeListOf(conflict.limits)) |id| self.child(id, &scope);
                self.child(conflict.index_where, &scope);
                self.assignments(conflict.assignments, &scope);
                self.child(conflict.where, &scope);
            }
            self.returning(&insert.returning, &scope);
        }

        fn merging(self: *Self, merge: *const Ast.Merge) void {
            const scope: Scope = .{ .block = merge.source, .with = merge.with, .target = merge.table };
            self.tag("merge");
            self.withList(merge.with, &scope);
            self.target(&scope, merge.only);
            self.fromBlock(merge.source, &scope);
            self.child(merge.on, &scope);
            self.mix(merge.whens.len);
            for (self.pool.mergeWhensOf(merge.whens)) |*when| {
                self.flag(when.matched);
                self.flag(when.by_source);
                self.child(when.condition, &scope);
                self.mix(@intFromEnum(when.action));
                self.assignments(when.assignments, &scope);
                self.names(when.columns);
                self.mix(@intFromEnum(when.overriding));
                self.child(when.values, &scope);
                self.children(when.indirection, &scope);
            }
            self.returning(&merge.returning, &scope);
        }

        fn target(self: *Self, scope: *const Scope, only: bool) void {
            const relation = scope.target.?;
            self.ident(relation.alias orelse relation.name);
            self.flag(only);
        }

        fn assignments(self: *Self, run: ast.Run, scope: *const Scope) void {
            self.mix(run.len);
            for (self.pool.assignmentsOf(run)) |*item| {
                self.ident(item.column);
                self.child(item.indirection, scope);
                self.child(item.value, scope);
            }
        }

        fn returning(self: *Self, list: *const Ast.Returning, scope: *const Scope) void {
            self.mix(list.targets.len);
            self.optional(list.old_alias);
            self.optional(list.new_alias);
            for (self.pool.returningOf(list.targets)) |*item| self.output(item, scope);
        }

        // ---- query blocks -----------------------------------------------

        fn select(self: *Self, block: u16, parent: ?*const Scope) void {
            if (!self.spend() or block >= self.pool.query_len) {
                self.failed = true;
                return;
            }
            const q = &self.pool.queries[block];
            const scope: Scope = .{ .parent = parent, .block = block };
            self.tag("query");
            self.withList(block, &scope);
            if (q.set_op != .none) {
                self.mix(@intFromEnum(q.set_op));
                self.flag(q.set_all);
                self.select(q.left, &scope);
                self.select(q.right, &scope);
            }
            self.children(q.values, &scope);
            self.flag(q.distinct);
            self.mix(q.distinct_on_count);
            for (q.distinct_on[0..q.distinct_on_count]) |id| self.sortKey(id, &scope);
            for (q.targets) |*item| self.output(item, &scope);
            self.tag("end of targets");
            self.fromBlock(block, &scope);
            self.child(q.where, &scope);
            self.mix(q.group_count);
            for (q.group[0..q.group_count]) |id| self.sortKey(id, &scope);
            self.flag(q.rollup);
            self.flag(q.group_distinct);
            var set = q.grouping_sets;
            while (set != none and self.spend()) : (set = self.pool.nodes[set].next) self.mix(@bitCast(self.pool.nodes[set].integer));
            self.child(q.having, &scope);
            self.window(q.window_defs, &scope);
            self.mix(q.order_count);
            for (q.order[0..q.order_count]) |*key| self.orderKey(key, &scope);
            // The number of rows is a constant; that there is a limit is not.
            self.flag(q.limit_present or q.limit != std.math.maxInt(u64));
            self.flag(q.offset_present or q.offset != 0);
            self.child(q.limit_expr, &scope);
            self.child(q.offset_expr, &scope);
            self.flag(q.with_ties);
            self.mix(@intFromEnum(q.lock.strength));
            self.mix(@intFromEnum(q.lock.wait));
            self.mix(q.lock.name_count);
            for (0..q.lock.name_count) |index| {
                self.ident(q.lock.names[index]);
                self.mix(@intFromEnum(q.lock.name_strength[index]));
                self.mix(@intFromEnum(q.lock.name_wait[index]));
            }
        }

        fn withList(self: *Self, block: u16, scope: *const Scope) void {
            if (block == none) return;
            const q = &self.pool.queries[block];
            self.mix(q.ctes.len);
            self.flag(q.recursive);
            for (q.ctes) |*cte| {
                // A data-modifying entry is parsed when it is bound.
                if (cte.dml != .none) {
                    self.failed = true;
                    return;
                }
                self.ident(cte.name);
                self.names(cte.columns);
                self.mix(cte.materialized);
                self.select(cte.query, scope);
                self.flag(cte.search.present);
                if (cte.search.present) {
                    self.flag(cte.search.breadth);
                    self.children(cte.search.columns, scope);
                    self.ident(cte.search.set);
                }
                self.flag(cte.cycle.present);
                if (cte.cycle.present) {
                    self.children(cte.cycle.columns, scope);
                    self.ident(cte.cycle.mark);
                    self.child(cte.cycle.mark_value, scope);
                    self.child(cte.cycle.mark_default, scope);
                    self.ident(cte.cycle.path);
                }
            }
        }

        /// The FROM items of `block` (none: no FROM list).
        fn fromBlock(self: *Self, block: u16, scope: *const Scope) void {
            if (block == none) return self.tag("no from");
            const q = &self.pool.queries[block];
            if (q.item_count == 0) {
                if (q.from) |*from| {
                    self.mix(1);
                    self.ident(from.alias orelse from.name);
                } else self.mix(0);
                return;
            }
            self.mix(q.item_count);
            for (q.items[0..q.item_count]) |*item| {
                self.mix(@intFromEnum(item.join));
                if (item.query != none) self.select(item.query, if (item.lateral) scope else scope.parent);
                self.child(item.function, scope);
                self.flag(item.ordinality);
                if (item.alias) |alias| self.ident(alias) else self.ident(item.name);
                self.flag(item.only);
                self.flag(item.natural);
                self.mix(item.group_end);
                self.names(item.using);
                self.child(item.on, scope);
                self.mix(item.sample_method);
                self.child(item.sample_percent, scope);
                self.child(item.sample_seed, scope);
            }
        }

        /// A select-list entry; its output name is not part of the query.
        fn output(self: *Self, item: *const Ast.Target, scope: *const Scope) void {
            if (!item.star) return self.child(item.expr, scope);
            if (item.expr == none and self.expanded(scope)) return;
            self.tag("*");
            self.child(item.expr, scope);
        }

        /// `*` over relations whose columns are known: each column, as if
        /// it had been written.
        fn expanded(self: *Self, scope: *const Scope) bool {
            const catalog = self.catalog orelse return false;
            if (scope.block == none or scope.target != null) return false;
            const q = &self.pool.queries[scope.block];
            const count = itemsOf(q);
            if (count == 0) return false;
            var widths: [config.relations]usize = undefined;
            for (0..count) |index| {
                const item = itemAt(q, index);
                if (item.query != none or item.function != none or item.using.len != 0 or item.natural or self.cteNamed(&item, scope) != null) return false;
                const schema = if (item.schema) |given| self.decode(given) else Name{};
                const name = self.decode(item.name);
                widths[index] = catalog.width(catalog.ptr, schema.slice(), name.slice()) orelse return false;
            }
            for (widths[0..count], 0..) |width, index| for (0..width) |position| self.place(0, index + 1, position);
            return true;
        }

        fn itemsOf(q: *const Ast.Select) usize {
            if (q.item_count != 0) return q.item_count;
            return @intFromBool(q.from != null);
        }

        fn itemAt(q: *const Ast.Select, index: usize) Ast.FromItem {
            if (q.item_count != 0) return q.items[index];
            const from = q.from.?;
            return .{ .schema = from.schema, .name = from.name, .alias = from.alias };
        }

        /// A GROUP BY / ORDER BY / DISTINCT ON key: a position or an output
        /// name is the select-list entry it stands for.
        fn sortKey(self: *Self, id: u16, scope: *const Scope) void {
            if (id == none or id >= self.pool.len) return self.child(id, scope);
            const n = &self.pool.nodes[id];
            const q = &self.pool.queries[scope.block];
            if (n.kind == .int_literal) {
                if (n.integer > 0 and n.integer <= q.targets.len) {
                    const item = &q.targets[@intCast(n.integer - 1)];
                    if (!item.star and item.expr != none) return self.child(item.expr, scope);
                }
                self.tag("position");
                return self.mix(@bitCast(n.integer));
            }
            if (n.kind == .column and n.qualifier.len == 0 and !n.star) {
                const wanted = self.decode(n.name);
                for (q.targets) |*item| if (item.alias) |alias| {
                    const given = self.decode(alias);
                    if (!item.star and item.expr != none and types.same(given.slice(), wanted.slice())) return self.child(item.expr, scope);
                };
            }
            self.child(id, scope);
        }

        fn orderKey(self: *Self, key: *const Ast.OrderKey, scope: *const Scope) void {
            if (scope.block != none) self.sortKey(key.expr, scope) else self.child(key.expr, scope);
            self.flag(key.descending);
            // NULLS LAST is ascending order's default, NULLS FIRST descending's.
            self.flag(key.nulls_first orelse key.descending);
            self.mix(key.using);
        }

        /// A window specification and those after it in a WINDOW clause.
        fn window(self: *Self, first: u16, scope: *const Scope) void {
            var id = first;
            while (id != none and id < self.pool.window_len and self.spend()) {
                const w = &self.pool.windows[id];
                self.tag("window");
                self.optional(w.definition);
                self.optional(w.base);
                self.flag(w.direct);
                self.mix(w.partition_count);
                for (self.pool.partitionOf(w)) |expression| self.child(expression, scope);
                self.mix(w.order_count);
                for (self.pool.orderOf(w)) |*key| {
                    self.child(key.expr, scope);
                    self.flag(key.descending);
                    self.flag(key.nulls_first orelse key.descending);
                    self.mix(key.using);
                }
                self.mix(@intFromEnum(w.frame));
                self.mix(@intFromEnum(w.start.kind));
                self.child(w.start.offset, scope);
                self.mix(@intFromEnum(w.end.kind));
                self.child(w.end.offset, scope);
                self.mix(@intFromEnum(w.exclude));
                id = w.next;
            }
        }

        // ---- expressions ------------------------------------------------

        fn spend(self: *Self) bool {
            if (self.budget == 0) {
                self.failed = true;
                return false;
            }
            self.budget -= 1;
            return true;
        }

        /// A list linked by `next`.
        fn children(self: *Self, first: u16, scope: *const Scope) void {
            var id = first;
            while (id != none and id < self.pool.len and self.spend()) : (id = self.pool.nodes[id].next) self.child(id, scope);
            self.tag("end");
        }

        fn child(self: *Self, id: u16, scope: *const Scope) void {
            if (id == none) return self.tag("none");
            if (id >= self.pool.len or !self.spend()) {
                self.failed = true;
                return;
            }
            const n = &self.pool.nodes[id];
            if (self.literal(id)) return self.constant(id);
            self.mix(@intFromEnum(n.kind));
            switch (n.kind) {
                .column => return self.columnReference(n, scope),
                .param => return self.mix(@bitCast(n.integer)),
                .scalar_subquery, .exists_subquery, .in_subquery => {
                    // `integer` is the block; the other fields below.
                    self.child(n.a, scope);
                    if (n.integer < 0 or n.integer >= self.pool.query_len) {
                        self.failed = true;
                        return;
                    }
                    self.select(@intCast(n.integer), scope);
                    self.mix(n.column);
                    self.mix(n.relation);
                },
                .cast => {
                    // Above the low byte: the source offset of a FORMAT clause.
                    self.mix(@bitCast(n.integer & 0xff));
                },
                .function => switch (n.func) {
                    // Offsets of ON EMPTY and ON ERROR fill the high bits.
                    .json_table_column => self.mix(@bitCast(n.integer & 0xffff)),
                    else => self.mix(@bitCast(n.integer)),
                },
                else => self.mix(@bitCast(n.integer)),
            }
            self.mix(@intFromEnum(n.op));
            if (n.op == .user_operator) {
                if (n.text.start + n.text.len <= self.source.len) self.bytes(self.source[n.text.start..][0..n.text.len]) else self.failed = true;
            }
            self.mix(@intFromEnum(n.test_kind));
            self.mix(@as(u64, @intFromBool(n.negated)) | (@as(u64, @intFromBool(n.symmetric)) << 1) | (@as(u64, @intFromBool(n.insensitive)) << 2) |
                (@as(u64, @intFromBool(n.boolean)) << 3) | (@as(u64, @intFromBool(n.distinct)) << 4) | (@as(u64, @intFromBool(n.star)) << 5) |
                (@as(u64, @intFromBool(n.within_group)) << 6));
            self.mix(@intFromEnum(n.func));
            self.mix(@intFromEnum(n.agg));
            self.mix(@intFromEnum(n.reg));
            if (n.kind == .cast or n.kind == .function) {
                self.mix(@intFromEnum(n.cast_type));
                if (n.kind == .cast) self.mix(@as(u32, @bitCast(n.typmod)));
            }
            if (n.name.len != 0) self.ident(n.name);
            if (n.qualifier.len != 0) {
                const qualifier = self.decode(n.qualifier);
                if (!types.same(qualifier.slice(), "pg_catalog")) self.bytes(qualifier.slice());
            }
            if (n.collate_clause) self.collate(n);
            if (n.kind == .in_subquery or n.kind == .scalar_subquery or n.kind == .exists_subquery) return;
            self.child(n.a, scope);
            // IN (1, 2, 3) and ARRAY[1, 2, 3]: one constant list.
            if ((n.kind == .in_list or (n.kind == .function and n.func == .array_constructor)) and self.constants(n.b)) self.tag("constants") else self.children(n.b, scope);
            self.child(n.c, scope);
            if (n.window != none) self.window(n.window, scope);
            if (n.order != none and n.order < self.pool.window_len) {
                const w = &self.pool.windows[n.order];
                self.mix(w.order_count);
                for (self.pool.orderOf(w)) |*key| {
                    self.child(key.expr, scope);
                    self.flag(key.descending);
                    self.flag(key.nulls_first orelse key.descending);
                    self.mix(key.using);
                }
            }
        }

        fn collate(self: *Self, n: *const ast.Node) void {
            if (n.collation_state != .pending) return self.mix(n.collation);
            if (n.collation >= self.pool.collation_name_len) return self.tag("collation");
            const name = &self.pool.collation_names[n.collation];
            self.ident(name.schema);
            self.ident(name.name);
            self.mix(name.builtin);
        }

        /// A literal, one with a sign, or a literal cast to a type.
        fn literal(self: *const Self, id: u16) bool {
            const n = &self.pool.nodes[id];
            return switch (n.kind) {
                .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal => true,
                .unary => (n.op == .neg or n.op == .pos) and n.a != none and
                    (self.pool.nodes[n.a].kind == .int_literal or self.pool.nodes[n.a].kind == .decimal_literal),
                else => false,
            };
        }

        /// A constant counts by its kind alone.
        fn constant(self: *Self, id: u16) void {
            const n = &self.pool.nodes[id];
            self.tag("constant");
            self.mix(@intFromEnum(if (n.kind == .unary) self.pool.nodes[n.a].kind else n.kind));
        }

        /// Whether the list from `first` holds at least two entries, each a
        /// constant, a parameter, or a cast of one.
        fn constants(self: *Self, first: u16) bool {
            var count: usize = 0;
            var id = first;
            while (id != none and id < self.pool.len and self.spend()) : (id = self.pool.nodes[id].next) {
                var at = id;
                while (self.pool.nodes[at].kind == .cast and self.pool.nodes[at].a != none) at = self.pool.nodes[at].a;
                if (!self.literal(at) and self.pool.nodes[at].kind != .param) return false;
                count += 1;
            }
            return count > 1;
        }

        // ---- names ------------------------------------------------------

        /// Column `position` of FROM item `item` (0: a write's target),
        /// `level` query levels up.
        fn place(self: *Self, level: usize, item: usize, position: usize) void {
            self.mix(@intFromEnum(ast.NodeKind.column));
            self.tag("column");
            self.mix(level);
            self.mix(item);
            self.mix(position);
        }

        /// A column of an item whose columns are not known here.
        fn placeNamed(self: *Self, level: usize, item: usize, name: *const Name) void {
            self.tag("named column");
            self.mix(level);
            self.mix(item);
            self.bytes(name.slice());
        }

        const Lookup = union(enum) { absent, unknown, at: usize };

        fn columnReference(self: *Self, n: *const ast.Node, first: *const Scope) void {
            const name = self.decode(n.name);
            const qualifier = self.decode(n.qualifier);
            var scope: ?*const Scope = first;
            var level: usize = 0;
            while (scope) |s| : ({
                scope = s.parent;
                level += 1;
            }) {
                const q: ?*const Ast.Select = if (s.block == none) null else &self.pool.queries[s.block];
                const count = if (q) |block| itemsOf(block) else 0;
                var unknown: ?usize = null;
                var unknowns: usize = 0;
                for (0..count + 1) |index| {
                    // Item 0: the target of a data-modifying statement.
                    const item: Ast.FromItem = if (index == 0) blk: {
                        const relation = s.target orelse continue;
                        break :blk .{ .schema = relation.schema, .name = relation.name, .alias = relation.alias };
                    } else itemAt(q.?, index - 1);
                    if (qualifier.len != 0) {
                        const known = self.decode(item.alias orelse item.name);
                        if (!types.same(known.slice(), qualifier.slice())) continue;
                        if (n.star or n.name.len == 0) {
                            self.tag("whole row");
                            self.mix(level);
                            return self.mix(index);
                        }
                        switch (self.lookup(&item, &name, s)) {
                            .at => |position| {
                                // child() counted the kind.
                                self.tag("column");
                                self.mix(level);
                                self.mix(index);
                                self.mix(position);
                            },
                            else => self.placeNamed(level, index, &name),
                        }
                        return;
                    }
                    if (n.star) continue;
                    switch (self.lookup(&item, &name, s)) {
                        .absent => {},
                        .unknown => {
                            unknown = index;
                            unknowns += 1;
                        },
                        .at => |position| {
                            self.tag("column");
                            self.mix(level);
                            self.mix(index);
                            return self.mix(position);
                        },
                    }
                }
                if (unknowns == 1) return self.placeNamed(level, unknown.?, &name);
            }
            self.tag("name");
            self.flag(n.star);
            self.bytes(qualifier.slice());
            self.bytes(name.slice());
        }

        /// Where FROM item `item` has a column `name`.
        fn lookup(self: *Self, item: *const Ast.FromItem, name: *const Name, scope: *const Scope) Lookup {
            // AS alias (c1, c2, ...) renames the first columns.
            var renamed: usize = 0;
            var alias = item.column_aliases;
            while (alias != none and alias < self.pool.len and self.spend()) : (alias = self.pool.nodes[alias].next) {
                const given = self.decode(self.pool.nodes[alias].name);
                if (types.same(given.slice(), name.slice())) return .{ .at = renamed };
                renamed += 1;
            }
            const found: Lookup = blk: {
                if (item.function != none) break :blk .unknown;
                if (item.query != none) break :blk self.outputNamed(item.query, name);
                if (self.cteNamed(item, scope)) |cte| {
                    const columns = self.pool.namesOf(cte.columns);
                    for (columns, 0..) |column, index| {
                        const given = self.decode(column);
                        if (types.same(given.slice(), name.slice())) break :blk .{ .at = index };
                    }
                    if (columns.len != 0) break :blk .unknown;
                    break :blk self.outputNamed(cte.query, name);
                }
                const catalog = self.catalog orelse break :blk .unknown;
                const schema = if (item.schema) |given| self.decode(given) else Name{};
                const relation = self.decode(item.name);
                const position = catalog.column(catalog.ptr, schema.slice(), relation.slice(), name.slice()) orelse break :blk .unknown;
                break :blk switch (position) {
                    .absent => .absent,
                    .at => |at| .{ .at = at },
                };
            };
            // A renamed column does not answer to its own name.
            if (found == .at and found.at < renamed) return .absent;
            return found;
        }

        /// The WITH entry an unqualified FROM name stands for.
        fn cteNamed(self: *Self, item: *const Ast.FromItem, first: *const Scope) ?*const Ast.Cte {
            if (item.schema != null or item.query != none or item.function != none) return null;
            const name = self.decode(item.name);
            var scope: ?*const Scope = first;
            while (scope) |s| : (scope = s.parent) {
                for ([_]u16{ s.block, s.with }) |block| {
                    if (block == none) continue;
                    for (self.pool.queries[block].ctes) |*cte| {
                        const given = self.decode(cte.name);
                        if (types.same(given.slice(), name.slice())) return cte;
                    }
                }
            }
            return null;
        }

        /// The output column `name` of query block `first`.
        fn outputNamed(self: *Self, first: u16, name: *const Name) Lookup {
            var block = first;
            while (block < self.pool.query_len and self.spend()) {
                const q = &self.pool.queries[block];
                if (q.set_op != .none) {
                    block = q.left;
                    continue;
                }
                if (q.values != none) return .unknown;
                for (q.targets, 0..) |*item, index| {
                    if (item.star) return .unknown;
                    const given = self.outputName(item) orelse continue;
                    if (types.same(given.slice(), name.slice())) return .{ .at = index };
                }
                return .unknown;
            }
            return .unknown;
        }

        /// FigureColname, as far as the names a query can refer to go.
        fn outputName(self: *Self, item: *const Ast.Target) ?Name {
            if (item.alias) |alias| return self.decode(alias);
            if (item.expr == none) return null;
            const n = &self.pool.nodes[item.expr];
            return switch (n.kind) {
                .column, .function, .aggregate, .field_select => if (n.name.len == 0) null else self.decode(n.name),
                else => null,
            };
        }

        // ---- words ------------------------------------------------------

        /// The statement's tokens: words in lower case, constants left out.
        fn words(self: *Self) types.Error!void {
            var tokens: lexer.Tokenizer = .{ .source = self.source, .text_limit = self.source.len };
            while (true) {
                const token = try tokens.next();
                switch (token.kind) {
                    .end => return,
                    .string, .integer, .decimal => self.tag("constant"),
                    .word => {
                        const raw = token.raw(self.source);
                        self.mix(raw.len);
                        for (raw) |byte| self.hash = (self.hash ^ types.lower(byte)) *% 0x100000001b3;
                        self.mix(0);
                    },
                    // `"name"` and `name` are one identifier.
                    .quoted_word => {
                        const raw = token.raw(self.source);
                        self.bytes(raw);
                    },
                    .parameter, .symbol => self.bytes(token.whole(self.source)),
                }
            }
        }
    };
}
