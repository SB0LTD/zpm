//! PostgreSQL's ruleutils.c for ZPM (B11 wave 6, catalog lane): the one
//! deparser behind pg_get_viewdef, pg_views and information_schema.views,
//! pg_get_constraintdef and check_constraints, pg_get_indexdef's
//! expressions and predicates, pg_get_expr, pg_get_triggerdef's WHEN and
//! column defaults.
//!
//! Stored definitions keep their source text. A deparse parses it into the
//! statement workspace pool, analyzes it as PostgreSQL's parse analysis
//! would (column types from the catalog, operator and function resolution
//! in ruleutils_types.sig, implicit casts inserted as `cast` nodes marked
//! implicit) and prints the result with ruleutils.c's rules:
//! parenthesisation, implicit casts shown in operator and function
//! arguments and hidden at the top, constant labels (`'x'::text`,
//! `(1)::numeric`, `'-1'::integer`), the PRETTYFLAG_INDENT layout and the
//! pretty variants (PRETTYFLAG_PAREN). A construct outside the supported
//! subset is UnsupportedStatement, and the caller keeps its previous text.
//!
//! Annotations live in the parsed nodes: `ty` / `typmod` hold the result
//! type (regclass / regtype / regnamespace as an OID with ast's markers),
//! a column node's `relation` / `level` / `column` its range table entry,
//! a unary minus over a numeric literal sets `boolean` (a negative
//! constant, as the grammar folds it), an implicit cast sets `distinct`.
//! Nothing here allocates: scopes are small stack values per query level
//! and output goes to the caller's buffer.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const lexer = @import("lexer.sig");
const value_module = @import("value.sig");
const numeric = @import("numeric.sig");
const collation = @import("collation.sig");
const R = @import("ruleutils_types.sig");
const Error = types.Error;
const none = ast.none;

const indent_std: i32 = 8;
const indent_join: i32 = 4;
const indent_var: i32 = 4;
const indent_limit: i32 = 40;

/// prettyFlags: PRETTYFLAG_PAREN, PRETTYFLAG_INDENT, PRETTYFLAG_SCHEMA.
pub const Flags = struct {
    paren: bool = false,
    indent: bool = true,
    schema: bool = false,

    /// GET_PRETTY_FLAGS(pretty).
    pub fn of(pretty: bool) Flags {
        return if (pretty) .{ .paren = true, .indent = true, .schema = true } else .{};
    }
};

/// The output buffer (the caller's): TextCapacity when it is full.
pub const Out = struct {
    buf: []u8,
    len: usize = 0,
    /// removeStringInfoSpaces stops here (a target list entry is printed
    /// as if into its own buffer).
    floor: usize = 0,

    pub fn add(self: *Out, bytes: []const u8) Error!void {
        if (bytes.len > self.buf.len - self.len) return error.TextCapacity;
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn byte(self: *Out, value: u8) Error!void {
        return self.add(&.{value});
    }

    fn spaces(self: *Out, count: usize) Error!void {
        if (count > self.buf.len - self.len) return error.TextCapacity;
        @memset(self.buf[self.len..][0..count], ' ');
        self.len += count;
    }

    fn number(self: *Out, value: i64) Error!void {
        var digits: [24]u8 = undefined;
        const text = std.fmt.bufPrint(&digits, "{d}", .{value}) catch unreachable;
        try self.add(text);
    }

    /// removeStringInfoSpaces.
    fn trimSpaces(self: *Out) void {
        while (self.len > self.floor and self.buf[self.len - 1] == ' ') self.len -= 1;
    }

    pub fn slice(self: *const Out) []const u8 {
        return self.buf[0..self.len];
    }

    /// quote_identifier.
    pub fn ident(self: *Out, name: []const u8, quote_all: bool) Error!void {
        if (!needsQuotes(name, quote_all)) return self.add(name);
        try self.byte('"');
        for (name) |c| {
            if (c == '"') try self.byte('"');
            try self.byte(c);
        }
        try self.byte('"');
    }

    /// simple_quote_literal.
    pub fn literal(self: *Out, value: []const u8) Error!void {
        try self.byte('\'');
        for (value) |c| {
            if (c == '\'' or c == '\\') try self.byte(c);
            try self.byte(c);
        }
        try self.byte('\'');
    }
};

/// PostgreSQL 18's keywords other than UNRESERVED_KEYWORD (kwlist.h):
/// quote_identifier quotes these.
const quoted_keywords = [_][]const u8{
    "all", "analyse", "analyze", "and", "any", "array", "as", "asc", "asymmetric", "authorization",
    "between", "bigint", "binary", "bit", "boolean", "both", "case", "cast", "char", "character", "check",
    "coalesce", "collate", "collation", "column", "concurrently", "constraint", "create", "cross",
    "current_catalog", "current_date", "current_role", "current_schema", "current_time", "current_timestamp",
    "current_user", "dec", "decimal", "default", "deferrable", "desc", "distinct", "do", "else", "end",
    "except", "exists", "extract", "false", "fetch", "float", "for", "foreign", "freeze", "from", "full",
    "grant", "greatest", "group", "grouping", "having", "ilike", "in", "initially", "inner", "inout", "int",
    "integer", "intersect", "interval", "into", "is", "isnull", "join", "json", "json_array",
    "json_arrayagg", "json_exists", "json_object", "json_objectagg", "json_query", "json_scalar",
    "json_serialize", "json_table", "json_value", "lateral", "leading", "least", "left", "like", "limit",
    "localtime", "localtimestamp", "merge_action", "national", "natural", "nchar", "none", "normalize",
    "not", "notnull", "null", "nullif", "numeric", "offset", "on", "only", "or", "order", "out", "outer",
    "overlaps", "overlay", "placing", "position", "precision", "primary", "real", "references", "returning",
    "right", "row", "select", "session_user", "setof", "similar", "smallint", "some", "substring",
    "symmetric", "system_user", "table", "tablesample", "then", "time", "timestamp", "to", "trailing",
    "treat", "trim", "true", "union", "unique", "user", "using", "values", "varchar", "variadic", "verbose",
    "when", "where", "window", "with", "xmlattributes", "xmlconcat", "xmlelement", "xmlexists", "xmlforest",
    "xmlnamespaces", "xmlparse", "xmlpi", "xmlroot", "xmlserialize", "xmltable",
};

/// quote_identifier's test: anything but a lower-case identifier that is
/// not a reserved, column-name or type/function-name keyword.
pub fn needsQuotes(name: []const u8, quote_all: bool) bool {
    if (quote_all or name.len == 0 or types.digit(name[0])) return true;
    for (name) |c| {
        if (!((c >= 'a' and c <= 'z') or types.digit(c) or c == '_')) return true;
    }
    for (quoted_keywords) |keyword| if (std.mem.eql(u8, keyword, name)) return true;
    return false;
}

/// format_type_with_typemod for the built-in types.
pub fn formatType(oid: u32, typmod: i32, out: *Out) Error!void {
    if (R.arrayElement(oid)) |element| {
        try formatType(element, typmod, out);
        return out.add("[]");
    }
    switch (oid) {
        R.NUMERIC => if (typmod >= 4) {
            const packed_value = typmod - 4;
            try out.add("numeric(");
            try out.number((packed_value >> 16) & 0xffff);
            try out.byte(',');
            // The scale is an 11-bit signed field (PostgreSQL 15+ negative
            // scales; B12 wave 7, RB-25).
            try out.number(((packed_value & 0x7ff) ^ 1024) - 1024);
            return out.byte(')');
        },
        R.VARCHAR, R.BPCHAR => if (typmod >= 4) {
            try out.add(if (oid == R.VARCHAR) "character varying(" else "character(");
            try out.number(typmod - 4);
            return out.byte(')');
        } else if (oid == R.BPCHAR) return out.add("bpchar"),
        R.TIMESTAMP, R.TIMESTAMPTZ, R.TIME, R.TIMETZ => if (typmod >= 0) {
            try out.add(if (oid == R.TIMESTAMP or oid == R.TIMESTAMPTZ) "timestamp(" else "time(");
            try out.number(typmod);
            return out.add(if (oid == R.TIMESTAMP or oid == R.TIME) ") without time zone" else ") with time zone");
        },
        R.INTERVAL => if (typmod >= 0) {
            // intervaltypmodout: "interval year to month", "interval(3)".
            var qualifier: [64]u8 = undefined;
            try out.add("interval");
            return out.add(@import("interval_text.sig").typmodText(@intCast(typmod), &qualifier));
        },
        R.BIT, R.VARBIT => if (typmod > 0) {
            try out.add(if (oid == R.BIT) "bit(" else "bit varying(");
            try out.number(typmod);
            return out.byte(')');
        },
        R.REGCLASS => return out.add("regclass"),
        R.REGTYPE => return out.add("regtype"),
        R.REGNAMESPACE => return out.add("regnamespace"),
        R.REGPROCEDURE => return out.add("regprocedure"),
        R.REGROLE => return out.add("regrole"),
        R.UNKNOWN => return out.add("unknown"),
        R.PG_NODE_TREE => return out.add("pg_node_tree"),
        else => {},
    }
    const data_type = types.typeFromOid(oid) orelse return error.UnsupportedStatement;
    const name = types.sqlTypeName(data_type);
    if (name.len == 0) return error.UnsupportedStatement;
    try out.add(name);
}

pub fn Ruleutils(comptime config: types.Config) type {
    const V = types.Values(config);
    const Ast = ast.Ast(config);
    const Io = value_module.Io(config);
    const Num = numeric.Ops(config.numeric_digits);
    const max_rtes = config.relations + 2;
    return struct {
        pub const Name = V.Name;

        /// A column of a relation a deparse reads: name, type OID, typmod.
        pub const Column = struct { name: []const u8 = "", oid: u32 = 0, typmod: i32 = -1 };

        /// A relation a FROM item (or an expression's owner) names.
        pub const Relation = struct {
            /// The engine's handle (a table slot).
            handle: usize = 0,
            oid: u32 = 0,
            name: []const u8 = "",
            schema: []const u8 = "",
            /// The unqualified name finds this relation on the search path.
            visible: bool = true,
            width: usize = 0,
        };

        /// The engine side of a deparse: catalog lookups under the
        /// statement snapshot.
        pub const Env = struct {
            ptr: *const anyopaque,
            relation: *const fn (ptr: *const anyopaque, schema: ?[]const u8, name: []const u8, out: *Relation) bool,
            column: *const fn (ptr: *const anyopaque, rel: *const Relation, index: usize) Column,
            session: *const value_module.Session,
            quote_all: bool = false,
        };

        const RteKind = enum { relation, query, values, cte, old, new };

        /// A range table entry of one query level.
        const Rte = struct {
            kind: RteKind = .relation,
            refname: Name = .{},
            /// FROM item index in its block (none for OLD / NEW / the
            /// expression owner).
            item: usize = 0,
            relation: Relation = .{},
            /// The block of a subquery, CTE or VALUES item.
            query: u16 = none,
            /// `AS alias (c1, ...)` column nodes, or the CTE's names.
            aliases: u16 = none,
            cte: ?*const Ast.Cte = null,
            width: usize = 0,
        };

        const Scope = struct {
            rtes: [max_rtes]Rte = undefined,
            count: usize = 0,
            /// The range table length PostgreSQL would have (JOINs count).
            rtable: usize = 0,
            parent: ?*const Scope = null,
            block: ?*const Ast.Select = null,
        };

        const Self = @This();

        env: *const Env,
        pool: *Ast.Pool,
        source: []const u8,

        fn node(self: *const Self, id: u16) *ast.Node {
            return &self.pool.nodes[id];
        }

        fn ident(self: *const Self, id: ast.Ident) Name {
            return decodeIdent(self.source, id);
        }

        pub fn decodeIdent(source: []const u8, id: ast.Ident) Name {
            var out: Name = .{};
            const length = @min(id.len, config.name_bytes);
            if (id.quoted) {
                var buffer: [512]u8 = undefined;
                if (id.len > buffer.len) return out;
                lexer.decodeQuotedIdentifier(source, .{ .start = id.span.start, .end = id.span.start + id.span.len, .len = id.len }, &buffer);
                @memcpy(out.bytes[0..length], buffer[0..length]);
            } else for (id.span.slice(source)[0..length], 0..) |c, index| out.bytes[index] = types.lower(c);
            out.len = length;
            return out;
        }

        // ---- types on nodes ----------------------------------------------

        pub fn typeOf(n: *const ast.Node) u32 {
            if (n.ty == .unknown) return R.UNKNOWN;
            if (n.ty == .oid) return switch (ast.regKind(n.typmod)) {
                .regclass => R.REGCLASS,
                .regtype => R.REGTYPE,
                .regnamespace => R.REGNAMESPACE,
                .regprocedure => R.REGPROCEDURE,
                .regrole => R.REGROLE,
                .none => R.OID,
            };
            return types.typeOid(types.dataTypeOf(n.ty));
        }

        fn typmodOf(n: *const ast.Node) i32 {
            return if (n.ty == .oid and ast.regKind(n.typmod) != .none) -1 else n.typmod;
        }

        fn setType(n: *ast.Node, oid: u32, typmod: i32) Error!void {
            switch (oid) {
                R.UNKNOWN => {
                    n.ty = .unknown;
                    n.typmod = -1;
                },
                R.REGCLASS, R.REGTYPE, R.REGNAMESPACE, R.REGPROCEDURE, R.REGROLE => {
                    n.ty = .oid;
                    n.typmod = switch (oid) {
                        R.REGCLASS => ast.regclass_typmod,
                        R.REGTYPE => ast.regtype_typmod,
                        R.REGPROCEDURE => ast.regprocedure_typmod,
                        R.REGROLE => ast.regrole_typmod,
                        else => ast.regnamespace_typmod,
                    };
                },
                else => {
                    const data_type = types.typeFromOid(oid) orelse return error.UnsupportedStatement;
                    n.ty = types.typeOfData(data_type);
                    n.typmod = typmod;
                },
            }
        }

        /// The OID of a cast target as written.
        fn castTarget(n: *const ast.Node) Error!u32 {
            if (n.cast_type == .unknown) return error.UnsupportedStatement;
            if (n.cast_type == .oid) return switch (ast.regKind(n.typmod)) {
                .regclass => R.REGCLASS,
                .regtype => R.REGTYPE,
                .regnamespace => R.REGNAMESPACE,
                .regprocedure => R.REGPROCEDURE,
                .regrole => R.REGROLE,
                .none => R.OID,
            };
            return types.typeOid(types.dataTypeOf(n.cast_type));
        }

        fn castTypmod(n: *const ast.Node) i32 {
            return if (n.cast_type == .oid) -1 else n.typmod;
        }

        // ---- scopes --------------------------------------------------------

        fn addRte(scope: *Scope, rte: Rte) Error!void {
            if (scope.count == max_rtes) return error.StatementTooComplex;
            scope.rtes[scope.count] = rte;
            scope.count += 1;
        }

        fn findCte(scope: ?*const Scope, source: []const u8, name: []const u8) ?*const Ast.Cte {
            var level = scope;
            while (level) |current| : (level = current.parent) {
                const block = current.block orelse continue;
                for (block.ctes[0..block.cte_count]) |*cte| {
                    if (types.same(decodeIdent(source, cte.name).slice(), name)) return cte;
                }
            }
            return null;
        }

        /// The range table of `block`: its FROM items in order.
        fn blockScope(self: *const Self, block: *const Ast.Select, parent: ?*const Scope, scope: *Scope) Error!void {
            scope.* = .{ .parent = parent, .block = block };
            for (block.items[0..block.item_count], 0..) |*item, index| {
                if (item.function != none or item.group_end != none or item.natural or item.using.len != 0 or item.lateral or item.sample_method != 0) return error.UnsupportedStatement;
                var rte: Rte = .{ .item = index, .aliases = item.column_aliases };
                if (item.query != none) {
                    const sub = &self.pool.queries[item.query];
                    // A VALUES block (the parser sets `count` to its width but
                    // no targets; B12 wave 7, RB-09).
                    rte.kind = if (sub.values != none and sub.set_op == .none) .values else .query;
                    rte.query = item.query;
                    if (item.alias == null) return error.UnsupportedStatement;
                } else {
                    const name = self.ident(item.name);
                    const cte = if (item.schema == null) findCte(scope, self.source, name.slice()) orelse findCte(parent, self.source, name.slice()) else null;
                    if (cte) |definition| {
                        rte.kind = .cte;
                        rte.cte = definition;
                        rte.query = definition.query;
                    } else {
                        const schema = if (item.schema) |qualifier| self.ident(qualifier) else Name{};
                        if (!self.env.relation(self.env.ptr, if (item.schema != null) schema.slice() else null, name.slice(), &rte.relation)) return error.UnsupportedStatement;
                    }
                    rte.refname = name;
                }
                if (item.alias) |alias| rte.refname = self.ident(alias);
                rte.width = try self.rteWidth(&rte);
                try addRte(scope, rte);
                if (index != 0 and !item.comma_separated) scope.rtable += 1;
                scope.rtable += 1;
            }
        }

        fn rteWidth(self: *const Self, rte: *const Rte) Error!usize {
            return switch (rte.kind) {
                .relation, .old, .new => rte.relation.width,
                .query, .cte => blk: {
                    const block = self.outputBlock(rte.query);
                    for (block.targets[0..block.count]) |*target| if (target.star) return error.UnsupportedStatement;
                    break :blk block.count;
                },
                .values => blk: {
                    const first = self.pool.queries[rte.query].values;
                    var width: usize = 0;
                    var item = self.node(first).b;
                    while (item != none) : (item = self.node(item).next) width += 1;
                    break :blk width;
                },
            };
        }

        /// The leftmost SELECT of a (set-operation) block.
        fn outputBlock(self: *const Self, index: u16) *const Ast.Select {
            var block = &self.pool.queries[index];
            while (block.set_op != .none) block = &self.pool.queries[block.left];
            return block;
        }

        /// The name, type and typmod of column `index` of `rte`.
        fn rteColumn(self: *const Self, rte: *const Rte, index: usize, name: *Name) Column {
            switch (rte.kind) {
                .relation, .old, .new => return self.env.column(self.env.ptr, &rte.relation, index),
                .query, .cte, .values => {
                    var out: Column = .{};
                    // Column aliases win over the block's output names.
                    var alias = rte.aliases;
                    var position: usize = 0;
                    if (rte.cte) |cte| {
                        if (index < cte.columns.len) {
                            name.* = self.ident(self.pool.namesOf(cte.columns)[index]);
                            alias = none;
                            position = index + 1;
                        }
                    }
                    while (alias != none and position < index) : (position += 1) alias = self.node(alias).next;
                    const values = rte.kind == .values;
                    if (alias != none) {
                        name.* = self.ident(self.node(alias).name);
                    } else if (position == 0) {
                        if (values) {
                            var label: [24]u8 = undefined;
                            const text = std.fmt.bufPrint(&label, "column{d}", .{index + 1}) catch unreachable;
                            name.* = .{ .len = text.len };
                            @memcpy(name.bytes[0..text.len], text);
                        } else name.* = self.targetName(self.outputBlock(rte.query), index);
                    }
                    out.name = name.slice();
                    if (values) {
                        var item = self.node(self.pool.queries[rte.query].values).b;
                        for (0..index) |_| item = self.node(item).next;
                        out.oid = typeOf(self.node(item));
                        out.typmod = typmodOf(self.node(item));
                    } else {
                        const block = self.outputBlock(rte.query);
                        const target = self.node(block.targets[index].expr);
                        out.oid = typeOf(target);
                        out.typmod = typmodOf(target);
                    }
                    return out;
                },
            }
        }

        /// FigureColname of target `index` (its alias when written).
        fn targetName(self: *const Self, block: *const Ast.Select, index: usize) Name {
            const target = &block.targets[index];
            if (target.alias) |alias| return self.ident(alias);
            var out: Name = .{};
            const text = self.figureColname(target.expr, &out);
            if (text.ptr != &out.bytes) {
                out.len = @min(text.len, config.name_bytes);
                @memcpy(out.bytes[0..out.len], text[0..out.len]);
            }
            return out;
        }

        fn figureColname(self: *const Self, id: u16, scratch: *Name) []const u8 {
            const n = self.node(id);
            return switch (n.kind) {
                .column => blk: {
                    scratch.* = self.ident(n.name);
                    break :blk scratch.slice();
                },
                .cast => if (n.distinct or n.a == none) "?column?" else blk: {
                    const inner = self.figureColname(n.a, scratch);
                    // A cast of a constant is named after the type.
                    if (std.mem.eql(u8, inner, "?column?") and !n.distinct) {
                        const target = castTarget(n) catch break :blk inner;
                        var out: Out = .{ .buf = &scratch.bytes };
                        formatTypeName(target, &out) catch break :blk inner;
                        scratch.len = out.len;
                        break :blk scratch.slice();
                    }
                    break :blk inner;
                },
                .function => switch (n.func) {
                    .current_database => "current_catalog",
                    .current_schema => "current_schema",
                    .current_user => if (n.name.len != 0) blk: {
                        scratch.* = self.ident(n.name);
                        break :blk scratch.slice();
                    } else "current_user",
                    .session_user => "session_user",
                    .greatest => "greatest",
                    .least => "least",
                    .array_constructor => "array",
                    else => blk: {
                        scratch.* = self.ident(n.name);
                        break :blk scratch.slice();
                    },
                },
                .case_expr => "case",
                .coalesce => "coalesce",
                .nullif => "nullif",
                .exists_subquery => "exists",
                .aggregate => blk: {
                    scratch.* = self.ident(n.name);
                    break :blk scratch.slice();
                },
                else => "?column?",
            };
        }

        /// The type keyword FigureColname gives `'x'::date` (the type's
        /// typname for most built-ins).
        fn formatTypeName(oid: u32, out: *Out) Error!void {
            const data_type = types.typeFromOid(oid) orelse return error.UnsupportedStatement;
            try out.add(types.typeInfo(data_type).name);
        }

        fn lookupColumn(self: *const Self, scope: *const Scope, qualifier: ?[]const u8, wanted: []const u8, levels: u8, out: *ColumnRef) Error!bool {
            var found = false;
            for (scope.rtes[0..scope.count], 0..) |*rte, rte_index| {
                if (qualifier) |name| if (!types.same(rte.refname.slice(), name)) continue;
                var scratch: Name = .{};
                for (0..rte.width) |column| {
                    const info = self.rteColumn(rte, column, &scratch);
                    if (!types.same(info.name, wanted)) continue;
                    if (found) return error.AmbiguousColumn;
                    found = true;
                    out.* = .{ .rte = @intCast(rte_index), .level = levels, .column = @intCast(column), .oid = info.oid, .typmod = info.typmod };
                }
                if (qualifier != null and found) return true;
            }
            if (found) return true;
            if (scope.parent) |parent| return self.lookupColumn(parent, qualifier, wanted, levels + 1, out);
            return false;
        }

        const ColumnRef = struct { rte: u8 = 0, level: u8 = 0, column: u16 = 0, oid: u32 = 0, typmod: i32 = -1 };

        // ---- analysis ------------------------------------------------------

        /// Wraps the expression in `slot` in an implicit cast to `target`
        /// (coerce_type): an unknown literal becomes a constant of the type,
        /// anything else gets a cast node. No-op for the same type.
        fn coerce(self: *Self, slot: *u16, target: u32, typmod: i32) Error!void {
            return self.coerceAs(slot, target, typmod, false);
        }

        /// coerce_type: `assignment` allows the assignment casts a column
        /// DEFAULT gets (PostgreSQL hides them at the top of the tree).
        fn coerceAs(self: *Self, slot: *u16, target: u32, typmod: i32, assignment: bool) Error!void {
            const id = slot.*;
            const n = self.node(id);
            const source = typeOf(n);
            if (source == target and (typmod < 0 or typmodOf(n) == typmod)) return;
            if (target == R.ANY or target == R.ANYELEMENT or target == R.ANYARRAY) return;
            if (source == R.UNKNOWN and (n.kind == .text_literal or n.kind == .null_literal)) {
                try setType(n, target, -1);
                if (typmod < 0) return;
            } else if (!assignment and !R.canCoerce(source, target)) return error.UnsupportedStatement;
            const relabel = R.castMethod(typeOf(n), target) != .function;
            const wrapped = try self.pool.add(.{ .kind = .cast, .a = id, .distinct = true, .symmetric = relabel, .next = n.next });
            n.next = none;
            const cast = self.node(wrapped);
            try setType(cast, target, typmod);
            cast.cast_type = cast.ty;
            cast.typmod = if (target == R.REGCLASS or target == R.REGTYPE or target == R.REGNAMESPACE or target == R.REGPROCEDURE or target == R.REGROLE) cast.typmod else typmod;
            slot.* = wrapped;
        }

        fn coerceBool(self: *Self, slot: *u16) Error!void {
            const n = self.node(slot.*);
            const source = typeOf(n);
            if (source == R.BOOL) return;
            if (source == R.UNKNOWN) return self.coerce(slot, R.BOOL, -1);
            return error.UnsupportedStatement;
        }

        fn opName(n: *const ast.Node) Error![]const u8 {
            return switch (n.op) {
                .add => "+",
                .sub => "-",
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
                else => error.UnsupportedStatement,
            };
        }

        fn likeName(n: *const ast.Node) Error![]const u8 {
            if (n.op == .regex_match) return error.UnsupportedStatement;
            return if (n.insensitive) (if (n.negated) "!~~*" else "~~*") else if (n.negated) "!~~" else "~~";
        }

        /// The type of an operator's input, as the resolved signature
        /// declares it.
        fn binaryOperator(self: *Self, scope: *const Scope, n_id: u16, name: []const u8) Error!void {
            const n = self.node(n_id);
            try self.expr(scope, n.a);
            try self.expr(scope, n.b);
            const left = typeOf(self.node(n.a));
            const right = typeOf(self.node(n.b));
            const signature = R.operator(name, left, right) orelse return error.UnsupportedStatement;
            try self.coerce(&n.a, signature.args[0], -1);
            try self.coerce(&n.b, signature.args[1], -1);
            try setType(n, signature.result, -1);
        }

        /// Annotates expression `id` under `scope` (transformExpr).
        fn expr(self: *Self, scope: *const Scope, id: u16) Error!void {
            if (id == none) return error.UnsupportedStatement;
            const n = self.node(id);
            if (n.window != none or n.order != none or n.within_group) return error.UnsupportedStatement;
            switch (n.kind) {
                .null_literal, .text_literal => try setType(n, R.UNKNOWN, -1),
                .bool_literal => try setType(n, R.BOOL, -1),
                .int_literal => try setType(n, if (n.integer >= -2147483648 and n.integer <= 2147483647) R.INT4 else R.INT8, -1),
                .decimal_literal => try setType(n, R.NUMERIC, -1),
                .column => {
                    if (n.star) return error.UnsupportedStatement;
                    const qualifier = if (n.qualifier.len != 0) self.ident(n.qualifier) else null;
                    var ref: ColumnRef = .{};
                    const wanted = self.ident(n.name);
                    if (!try self.lookupColumn(scope, if (qualifier) |q| q.slice() else null, wanted.slice(), 0, &ref)) return error.ColumnNotFound;
                    n.relation = ref.rte;
                    n.level = ref.level;
                    n.column = ref.column;
                    try setType(n, ref.oid, ref.typmod);
                },
                .binary => {
                    if (n.op == .is_distinct or n.op == .is_not_distinct) {
                        try self.binaryOperator(scope, id, "=");
                        return setType(n, R.BOOL, -1);
                    }
                    try self.binaryOperator(scope, id, try opName(n));
                },
                .unary => {
                    if (n.op == .neg and self.node(n.a).kind == .decimal_literal) {
                        // The grammar folds `-1.5` into a negative constant.
                        n.boolean = true;
                        return setType(n, R.NUMERIC, -1);
                    }
                    try self.expr(scope, n.a);
                    const name: []const u8 = switch (n.op) {
                        .neg => "-",
                        .pos => "+",
                        .bit_not => "~",
                        else => return error.UnsupportedStatement,
                    };
                    const signature = R.operator(name, 0, typeOf(self.node(n.a))) orelse return error.UnsupportedStatement;
                    try self.coerce(&n.a, signature.args[0], -1);
                    try setType(n, signature.result, -1);
                },
                .and_op, .or_op => {
                    try self.expr(scope, n.a);
                    try self.expr(scope, n.b);
                    try self.coerceBool(&n.a);
                    try self.coerceBool(&n.b);
                    try setType(n, R.BOOL, -1);
                },
                .not_op => {
                    try self.expr(scope, n.a);
                    try self.coerceBool(&n.a);
                    try setType(n, R.BOOL, -1);
                },
                .test_op => {
                    try self.expr(scope, n.a);
                    if (n.test_kind != .is_null and n.test_kind != .is_not_null) try self.coerceBool(&n.a);
                    try setType(n, R.BOOL, -1);
                },
                .between => {
                    if (n.symmetric) return error.UnsupportedStatement;
                    // a BETWEEN b AND c is (a >= b AND a <= c); NOT BETWEEN
                    // is (a < b OR a > c), the operand shared.
                    const low = try self.pool.add(.{ .kind = .binary, .op = if (n.negated) .lt else .ge, .a = n.a, .b = n.b });
                    const high = try self.pool.add(.{ .kind = .binary, .op = if (n.negated) .gt else .le, .a = n.a, .b = n.c });
                    n.kind = if (n.negated) .or_op else .and_op;
                    n.negated = false;
                    n.a = low;
                    n.b = high;
                    n.c = none;
                    return self.expr(scope, id);
                },
                .in_list => try self.inList(scope, id),
                .like => {
                    try self.binaryOperator(scope, id, try likeName(n));
                    if (n.c != none) return error.UnsupportedStatement;
                },
                .case_expr => try self.caseExpr(scope, id),
                .coalesce => try self.commonArgs(scope, id, n.b),
                .nullif => {
                    try self.binaryOperator(scope, id, "=");
                    try setType(n, typeOf(self.node(n.a)), typmodOf(self.node(n.a)));
                },
                .cast => try self.castExpr(scope, id),
                .function => try self.function(scope, id),
                .aggregate => return error.UnsupportedStatement,
                .scalar_subquery => {
                    if (n.func == .array_subquery) return error.UnsupportedStatement;
                    try self.query(@intCast(n.integer), scope);
                    const block = self.outputBlock(@intCast(n.integer));
                    if (block.count != 1 or block.targets[0].star) return error.UnsupportedStatement;
                    const result = self.node(block.targets[0].expr);
                    try setType(n, typeOf(result), typmodOf(result));
                },
                .exists_subquery => {
                    try self.query(@intCast(n.integer), scope);
                    try setType(n, R.BOOL, -1);
                },
                .in_subquery => {
                    try self.expr(scope, n.a);
                    try self.query(@intCast(n.integer), scope);
                    const block = self.outputBlock(@intCast(n.integer));
                    if (block.count != 1 or block.targets[0].star) return error.UnsupportedStatement;
                    const name = try opName(&.{ .op = quantifiedOp(n) });
                    const signature = R.operator(name, typeOf(self.node(n.a)), typeOf(self.node(block.targets[0].expr))) orelse return error.UnsupportedStatement;
                    if (signature.args[1] != typeOf(self.node(block.targets[0].expr))) return error.UnsupportedStatement;
                    try self.coerce(&n.a, signature.args[0], -1);
                    try setType(n, R.BOOL, -1);
                },
                else => return error.UnsupportedStatement,
            }
            if (n.collate_clause) _ = try self.collationRef(n);
        }

        /// A COLLATE clause the printer can name (deparse.sig's rule,
        /// collations lane): a built-in collation, or a user collation as
        /// written (qualified when it was).
        const CollationRef = union(enum) { builtin: usize, named: *const ast.CollationName };

        fn collationRef(self: *const Self, n: *const ast.Node) Error!CollationRef {
            switch (n.collation_state) {
                .explicit => return .{ .builtin = collation.builtinIndex(n.collation) orelse return error.UnsupportedStatement },
                .pending => {
                    if (n.collation >= self.pool.collation_name_len) return error.UnsupportedStatement;
                    const ref = &self.pool.collation_names[n.collation];
                    if (ref.unsupported) return error.UnsupportedStatement;
                    if (ref.builtin != 0) return .{ .builtin = collation.builtinIndex(ref.builtin) orelse return error.UnsupportedStatement };
                    return .{ .named = ref };
                },
                else => return error.UnsupportedStatement,
            }
        }

        /// The comparison of `a op ANY / ALL (...)` as written: the parser
        /// stores ALL as NOT ANY with the opposite comparison. `NOT IN`
        /// is NOT (= ANY), printed as such.
        fn quantifiedOp(n: *const ast.Node) ast.Op {
            if (!n.negated or (n.kind == .in_subquery and n.op == .eq)) return n.op;
            return switch (n.op) {
                .eq => .ne,
                .ne => .eq,
                .lt => .ge,
                .le => .gt,
                .gt => .le,
                .ge => .lt,
                else => n.op,
            };
        }

        /// IN (list): one item is `a = item`; several become
        /// `a = ANY (ARRAY[...])` over their common type (NOT IN: `<> ALL`).
        fn inList(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            try self.expr(scope, n.a);
            var inputs: [R.max_arguments * 4]u32 = undefined;
            inputs[0] = typeOf(self.node(n.a));
            var count: usize = 1;
            var item = n.b;
            while (item != none) : (item = self.node(item).next) {
                try self.expr(scope, item);
                if (count == inputs.len) return error.UnsupportedStatement;
                inputs[count] = typeOf(self.node(item));
                count += 1;
            }
            if (count == 2) {
                // `a IN (b)` is `a = b`.
                n.kind = .binary;
                n.op = if (n.negated) .ne else .eq;
                n.negated = false;
                self.node(n.b).next = none;
                return self.expr(scope, id);
            }
            const common = R.commonType(inputs[0..count]) orelse return error.UnsupportedStatement;
            const signature = R.operator(if (n.negated) "<>" else "=", common, common) orelse return error.UnsupportedStatement;
            if (signature.args[0] != common or signature.args[1] != common) return error.UnsupportedStatement;
            try self.coerce(&n.a, common, -1);
            var slot: *u16 = &n.b;
            while (slot.* != none) {
                try self.coerce(slot, common, -1);
                slot = &self.node(slot.*).next;
            }
            try setType(n, R.BOOL, -1);
        }

        fn caseExpr(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            if (n.a != none) return error.UnsupportedStatement;
            var inputs: [32]u32 = undefined;
            var count: usize = 0;
            var arm = n.b;
            while (arm != none) : (arm = self.node(arm).next) {
                const when = self.node(arm);
                try self.expr(scope, when.a);
                try self.coerceBool(&when.a);
                try self.expr(scope, when.b);
                if (count == inputs.len) return error.UnsupportedStatement;
                inputs[count] = typeOf(self.node(when.b));
                count += 1;
            }
            if (n.c != none) {
                try self.expr(scope, n.c);
                inputs[count] = typeOf(self.node(n.c));
                count += 1;
            }
            const common = R.commonType(inputs[0..count]) orelse return error.UnsupportedStatement;
            arm = n.b;
            while (arm != none) : (arm = self.node(arm).next) try self.coerce(&self.node(arm).b, common, -1);
            if (n.c != none) try self.coerce(&n.c, common, -1);
            try setType(n, common, -1);
        }

        /// COALESCE / GREATEST / LEAST: arguments to their common type.
        fn commonArgs(self: *Self, scope: *const Scope, id: u16, first: u16) Error!void {
            var inputs: [32]u32 = undefined;
            var count: usize = 0;
            var item = first;
            while (item != none) : (item = self.node(item).next) {
                try self.expr(scope, item);
                if (count == inputs.len) return error.UnsupportedStatement;
                inputs[count] = typeOf(self.node(item));
                count += 1;
            }
            const common = R.commonType(inputs[0..count]) orelse return error.UnsupportedStatement;
            var slot: *u16 = &self.node(id).b;
            while (slot.* != none) {
                try self.coerce(slot, common, -1);
                slot = &self.node(slot.*).next;
            }
            try setType(self.node(id), common, -1);
        }

        fn castExpr(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            if (n.domain_cast or n.enum_cast or n.flat_record_cast) return error.UnsupportedStatement;
            const target = try castTarget(n);
            try self.expr(scope, n.a);
            const inner = self.node(n.a);
            if (typeOf(inner) == R.UNKNOWN and (inner.kind == .text_literal or inner.kind == .null_literal)) {
                // coerce_type turns an unknown literal into a constant.
                try setType(inner, target, -1);
            }
            // `symmetric` marks a cast that is not a FuncExpr.
            n.symmetric = R.castMethod(typeOf(inner), target) != .function;
            try setType(n, target, castTypmod(n));
        }

        /// SQL-syntax niladic functions (SQLValueFunction).
        fn valueFunction(self: *const Self, n: *const ast.Node) ?u32 {
            if (n.b != none or n.star) return null;
            if (n.func == .current_database or n.func == .current_schema or n.func == .current_user or n.func == .session_user) return R.NAME;
            if (n.func != .none) return null;
            const name = self.ident(n.name);
            if (n.qualifier.len != 0 or n.name.quoted) return null;
            // The parser takes CURRENT_TIME[(p)] and friends as bare names.
            if (types.same(name.slice(), "current_date")) return R.DATE;
            if (types.same(name.slice(), "current_timestamp")) return R.TIMESTAMPTZ;
            if (types.same(name.slice(), "localtimestamp")) return R.TIMESTAMP;
            if (types.same(name.slice(), "localtime")) return R.TIME;
            if (types.same(name.slice(), "current_time")) return R.TIMETZ;
            return null;
        }

        fn function(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            // A chain cut into runs (ast.Func.chain) keeps its source text.
            if (n.func == .chain or n.func == .chain_carry) return error.UnsupportedStatement;
            if (self.valueFunction(n)) |oid| {
                // `column` keeps the written precision (plus one).
                n.column = if (n.typmod >= 0) @intCast(n.typmod + 1) else 0;
                n.integer = 1;
                return setType(n, oid, -1);
            }
            switch (n.func) {
                .none => {},
                .greatest, .least => return self.commonArgs(scope, id, n.b),
                .array_constructor => {
                    var inputs: [32]u32 = undefined;
                    var count: usize = 0;
                    var item = n.b;
                    while (item != none) : (item = self.node(item).next) {
                        try self.expr(scope, item);
                        if (count == inputs.len) return error.UnsupportedStatement;
                        inputs[count] = typeOf(self.node(item));
                        count += 1;
                    }
                    if (count == 0) return error.UnsupportedStatement;
                    const common = R.commonType(inputs[0..count]) orelse return error.UnsupportedStatement;
                    var slot: *u16 = &n.b;
                    while (slot.* != none) {
                        try self.coerce(slot, common, -1);
                        slot = &self.node(slot.*).next;
                    }
                    return setType(n, R.arrayOf(common) orelse return error.UnsupportedStatement, -1);
                },
                .array_any => {
                    try self.expr(scope, n.b);
                    const array = self.node(n.b).next;
                    if (array == none) return error.UnsupportedStatement;
                    try self.expr(scope, array);
                    const element = R.arrayElement(typeOf(self.node(array))) orelse return error.UnsupportedStatement;
                    const name = try opName(&.{ .op = quantifiedOp(n) });
                    const signature = R.operator(name, typeOf(self.node(n.b)), element) orelse return error.UnsupportedStatement;
                    if (signature.args[1] != element) return error.UnsupportedStatement;
                    try self.coerce(&n.b, signature.args[0], -1);
                    return setType(n, R.BOOL, -1);
                },
                else => return error.UnsupportedStatement,
            }
            if (n.distinct or n.c != none) return error.UnsupportedStatement;
            const name = self.ident(n.name);
            if (n.qualifier.len != 0 and !types.same(self.ident(n.qualifier).slice(), "pg_catalog")) return error.UnsupportedStatement;
            if (n.star) {
                if (!types.same(name.slice(), "count")) return error.UnsupportedStatement;
                n.integer = 2;
                return setType(n, R.INT8, -1);
            }
            var inputs: [R.max_arguments]u32 = undefined;
            var count: usize = 0;
            var item = n.b;
            while (item != none) : (item = self.node(item).next) {
                if (self.node(item).kind == .named_argument) return error.UnsupportedStatement;
                try self.expr(scope, item);
                if (count == inputs.len) return error.UnsupportedStatement;
                inputs[count] = typeOf(self.node(item));
                count += 1;
            }
            const chosen = R.function(name.slice(), inputs[0..count]) orelse return error.UnsupportedStatement;
            var slot: *u16 = &n.b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                if (!chosen.variadic or position < chosen.variadic_from) try self.coerce(slot, chosen.args[position], -1);
                slot = &self.node(slot.*).next;
            }
            if (chosen.aggregate) n.integer = 2;
            const result = if (chosen.polymorphic) blk: {
                const first = typeOf(self.node(n.b));
                break :blk if (chosen.result == R.ANYARRAY) R.arrayOf(first) orelse return error.UnsupportedStatement else first;
            } else chosen.result;
            try setType(n, result, if (chosen.polymorphic and chosen.result != R.ANYARRAY) typmodOf(self.node(n.b)) else -1);
        }

        /// Analyzes query block `index` under `parent` (transformSelectStmt).
        fn query(self: *Self, index: u16, parent: ?*const Scope) Error!void {
            const block = &self.pool.queries[index];
            if (block.lock.strength != .none or block.grouping_sets != none or block.window_defs != none or block.distinct_on_count != 0 or
                block.with_ties or block.rollup or block.limit_expr != none or block.offset_expr != none or block.recursive)
                return error.UnsupportedStatement;
            var scope: Scope = .{};
            try self.blockScope(block, parent, &scope);
            for (block.ctes[0..block.cte_count]) |*cte| {
                if (cte.dml != .none or cte.search.present or cte.cycle.present or cte.materialized != 0) return error.UnsupportedStatement;
                try self.query(cte.query, &scope);
            }
            if (block.set_op != .none) return self.setOperation(index, &scope);
            if (block.values != none and block.set_op == .none) return self.valuesBlock(index, &scope);
            for (block.items[0..block.item_count]) |*item| {
                if (item.query != none) try self.query(item.query, parent);
            }
            // Scope again: subquery columns are typed now.
            try self.blockScope(block, parent, &scope);
            for (block.items[0..block.item_count]) |*item| {
                if (item.on == none) continue;
                try self.expr(&scope, item.on);
                try self.coerceBool(@constCast(&item.on));
            }
            for (block.targets[0..block.count]) |*target| {
                if (target.star) continue;
                try self.expr(&scope, target.expr);
                // An untyped literal in the select list becomes text.
                if (typeOf(self.node(target.expr)) == R.UNKNOWN) try self.coerce(@constCast(&target.expr), R.TEXT, -1);
            }
            if (block.where != none) {
                try self.expr(&scope, block.where);
                try self.coerceBool(@constCast(&block.where));
            }
            for (block.group[0..block.group_count]) |*key| try self.sortKey(block, &scope, key);
            if (block.having != none) {
                try self.expr(&scope, block.having);
                try self.coerceBool(@constCast(&block.having));
            }
            for (block.order[0..block.order_count]) |*key| try self.sortKey(block, &scope, &key.expr);
        }

        /// ORDER BY / GROUP BY: a target position or output name refers
        /// to that target; anything else is an expression.
        fn sortKey(self: *Self, block: *const Ast.Select, scope: *const Scope, key: *const u16) Error!void {
            if (try self.targetReference(block, key.*) != null) return;
            try self.expr(scope, key.*);
        }

        fn targetReference(self: *const Self, block: *const Ast.Select, key: u16) Error!?usize {
            const n = self.node(key);
            if (n.kind == .int_literal) {
                if (n.integer < 1 or n.integer > block.count) return error.UnsupportedStatement;
                return @intCast(n.integer - 1);
            }
            if (n.kind == .column and n.qualifier.len == 0 and !n.star) {
                const name = self.ident(n.name);
                for (block.targets[0..block.count], 0..) |*target, index| {
                    if (target.alias) |alias| if (types.same(self.ident(alias).slice(), name.slice())) return index;
                }
            }
            return null;
        }

        fn valuesBlock(self: *Self, index: u16, scope: *const Scope) Error!void {
            const block = &self.pool.queries[index];
            var width: usize = 0;
            var row = block.values;
            while (row != none) : (row = self.node(row).next) {
                var count: usize = 0;
                var item = self.node(row).b;
                while (item != none) : (item = self.node(item).next) {
                    try self.expr(scope, item);
                    count += 1;
                }
                if (width == 0) width = count else if (count != width) return error.UnsupportedStatement;
            }
            // Each column to the common type of its rows.
            for (0..width) |column| {
                var inputs: [64]u32 = undefined;
                var count: usize = 0;
                row = block.values;
                while (row != none) : (row = self.node(row).next) {
                    var item = self.node(row).b;
                    for (0..column) |_| item = self.node(item).next;
                    if (count == inputs.len) return error.UnsupportedStatement;
                    inputs[count] = typeOf(self.node(item));
                    count += 1;
                }
                const common = R.commonType(inputs[0..count]) orelse return error.UnsupportedStatement;
                row = block.values;
                while (row != none) : (row = self.node(row).next) {
                    var slot: *u16 = &self.node(row).b;
                    for (0..column) |_| slot = &self.node(slot.*).next;
                    try self.coerce(slot, common, -1);
                }
            }
        }

        fn setOperation(self: *Self, index: u16, scope: *const Scope) Error!void {
            const block = &self.pool.queries[index];
            try self.query(block.left, scope.parent);
            try self.query(block.right, scope.parent);
            const left = self.outputBlock(block.left);
            const right = self.outputBlock(block.right);
            if (left.count != right.count) return error.UnsupportedStatement;
            for (0..left.count) |column| {
                const types_in = [_]u32{ typeOf(self.node(left.targets[column].expr)), typeOf(self.node(right.targets[column].expr)) };
                const common = R.commonType(&types_in) orelse return error.UnsupportedStatement;
                if (common != types_in[0] or common != types_in[1]) return error.UnsupportedStatement;
            }
            for (block.order[0..block.order_count]) |*key| {
                if (try self.targetReference(left, key.expr) == null) {
                    const n = self.node(key.expr);
                    if (n.kind != .column or n.qualifier.len != 0) return error.UnsupportedStatement;
                    var found = false;
                    for (0..left.count) |column| {
                        if (types.same(self.targetName(left, column).slice(), self.ident(n.name).slice())) found = true;
                    }
                    if (!found) return error.UnsupportedStatement;
                }
            }
        }

        // ---- printing ------------------------------------------------------

        const Printer = struct {
            rules: *const Self,
            out: *Out,
            flags: Flags,
            indent: i32 = 0,
            varprefix: bool = false,
            scope: ?*const Scope = null,

            fn add(self: *Printer, bytes: []const u8) Error!void {
                return self.out.add(bytes);
            }

            fn quote(self: *Printer, name: []const u8) Error!void {
                return self.out.ident(name, self.rules.env.quote_all);
            }

            /// appendContextKeyword.
            fn keyword(self: *Printer, text: []const u8, before: i32, after: i32, plus: i32) Error!void {
                if (self.flags.indent) {
                    self.indent += before;
                    self.out.trimSpaces();
                    try self.out.byte('\n');
                    const amount: i32 = if (self.indent < indent_limit)
                        @max(self.indent, 0) + plus
                    else
                        @mod(indent_limit + @divTrunc(self.indent - indent_limit, @divTrunc(indent_std, 2)), indent_limit) + plus;
                    try self.out.spaces(@intCast(amount));
                    try self.add(text);
                    self.indent += after;
                    if (self.indent < 0) self.indent = 0;
                } else try self.add(text);
            }

            fn node(self: *const Printer, id: u16) *const ast.Node {
                return &self.rules.pool.nodes[id];
            }

            fn isImplicit(n: *const ast.Node) bool {
                return n.kind == .cast and n.distinct;
            }

            /// isSimpleNode for the node kinds analysis produces.
            fn isSimple(self: *const Printer, id: u16, parent: u16) bool {
                const n = self.node(id);
                const p = self.node(parent);
                switch (n.kind) {
                    .column, .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal => return true,
                    .function => return n.func != .array_any,
                    .coalesce, .nullif, .case_expr => return true,
                    .scalar_subquery => {},
                    .cast => {
                        // A literal constant cast is a Const; a FuncExpr
                        // cast is simple; a RelabelType / CoerceViaIO is
                        // when its argument is.
                        if (self.literalCast(n)) return true;
                        if (n.symmetric and n.a != none) return self.isSimple(n.a, id);
                        return true;
                    },
                    .unary => if (n.boolean) return true,
                    .binary, .like => if (self.flags.paren and (p.kind == .binary or p.kind == .like)) {
                        const op = simpleOperator(n) orelse return false;
                        const lo = op == '+' or op == '-';
                        const hi = op == '*' or op == '/' or op == '%';
                        if (!lo and !hi) return false;
                        const parent_op = simpleOperator(p) orelse return false;
                        const parent_lo = parent_op == '+' or parent_op == '-';
                        const parent_hi = parent_op == '*' or parent_op == '/' or parent_op == '%';
                        if (!parent_lo and !parent_hi) return false;
                        if (hi and parent_lo) return true;
                        if (lo and parent_hi) return false;
                        return p.a == id;
                    },
                    .and_op, .or_op, .not_op => {
                        switch (p.kind) {
                            .and_op, .or_op, .not_op => if (self.flags.paren) {
                                return switch (n.kind) {
                                    .not_op, .and_op => p.kind == .and_op or p.kind == .or_op,
                                    .or_op => p.kind == .or_op,
                                    else => false,
                                };
                            } else return false,
                            .function => return !isImplicit(p),
                            .coalesce, .nullif, .case_expr, .when_arm => return true,
                            .cast => return false,
                            else => return false,
                        }
                    },
                    else => {},
                }
                // OpExpr (outside an operator parent), SubLink, NullTest,
                // BooleanTest, DistinctExpr.
                switch (n.kind) {
                    .binary, .like, .unary, .scalar_subquery, .exists_subquery, .in_subquery, .test_op => {},
                    else => return false,
                }
                return switch (p.kind) {
                    .function => p.func != .array_any,
                    .cast => false,
                    .and_op, .or_op, .not_op, .coalesce, .nullif, .case_expr, .when_arm => true,
                    else => false,
                };
            }

            fn simpleOperator(n: *const ast.Node) ?u8 {
                if (n.kind != .binary) return null;
                const name = opName(n) catch return null;
                return if (name.len == 1) name[0] else null;
            }

            fn exprParen(self: *Printer, id: u16, show_implicit: bool, parent: u16) Error!void {
                const paren = self.flags.paren and !self.isSimple(id, parent);
                if (paren) try self.out.byte('(');
                try self.expr(id, show_implicit);
                if (paren) try self.out.byte(')');
            }

            /// A cast of an unknown literal (a constant of its type).
            fn literalCast(self: *const Printer, n: *const ast.Node) bool {
                if (n.kind != .cast or n.distinct or n.a == none) return false;
                const inner = self.node(n.a);
                return (inner.kind == .text_literal or inner.kind == .null_literal) and typeOf(inner) == typeOf(n);
            }

            /// get_rule_expr.
            fn expr(self: *Printer, id: u16, show_implicit: bool) Error!void {
                const n = self.node(id);
                if (n.collate_clause) {
                    if (!self.flags.paren) try self.out.byte('(');
                    try self.exprBody(id, show_implicit);
                    try self.add(" COLLATE ");
                    switch (try self.rules.collationRef(n)) {
                        .builtin => |index| try self.add(collation.sql_names[index]),
                        .named => |ref| {
                            if (ref.schema.len != 0) {
                                const schema = decodeIdent(self.rules.source, ref.schema);
                                try self.quote(schema.slice());
                                try self.add(".");
                            }
                            const name = decodeIdent(self.rules.source, ref.name);
                            try self.quote(name.slice());
                        },
                    }
                    if (!self.flags.paren) try self.out.byte(')');
                    return;
                }
                return self.exprBody(id, show_implicit);
            }

            fn exprBody(self: *Printer, id: u16, show_implicit: bool) Error!void {
                const n = self.node(id);
                switch (n.kind) {
                    .null_literal, .text_literal, .bool_literal, .int_literal, .decimal_literal => try self.constant(id, 0),
                    .column => try self.variable(n),
                    .unary => if (n.boolean) {
                        try self.constant(id, 0);
                    } else {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.add(switch (n.op) {
                            .neg => "- ",
                            .pos => "+ ",
                            else => "~ ",
                        });
                        try self.exprParen(n.a, true, id);
                        if (!self.flags.paren) try self.out.byte(')');
                    },
                    .binary, .like => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.exprParen(n.a, true, id);
                        try self.add(" ");
                        try self.add(if (n.kind == .like) try likeName(n) else if (n.op == .is_distinct) "IS DISTINCT FROM" else if (n.op == .is_not_distinct) "IS NOT DISTINCT FROM" else try opName(n));
                        try self.add(" ");
                        try self.exprParen(n.b, true, id);
                        if (!self.flags.paren) try self.out.byte(')');
                    },
                    .and_op, .or_op => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.boolArgs(id, if (n.kind == .and_op) .and_op else .or_op, id);
                        if (!self.flags.paren) try self.out.byte(')');
                    },
                    .not_op => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.add("NOT ");
                        try self.exprParen(n.a, false, id);
                        if (!self.flags.paren) try self.out.byte(')');
                    },
                    .test_op => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.exprParen(n.a, false, id);
                        try self.add(switch (n.test_kind) {
                            .is_null => " IS NULL",
                            .is_not_null => " IS NOT NULL",
                            .is_true => " IS TRUE",
                            .is_not_true => " IS NOT TRUE",
                            .is_false => " IS FALSE",
                            .is_not_false => " IS NOT FALSE",
                            .is_unknown => " IS UNKNOWN",
                            .is_not_unknown => " IS NOT UNKNOWN",
                        });
                        if (!self.flags.paren) try self.out.byte(')');
                    },
                    .in_list => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.exprParen(n.a, true, id);
                        try self.add(if (n.negated) " <> ALL (ARRAY[" else " = ANY (ARRAY[");
                        var item = n.b;
                        var first = true;
                        while (item != none) : (item = self.node(item).next) {
                            if (!first) try self.add(", ");
                            first = false;
                            try self.expr(item, true);
                        }
                        try self.add("])");
                        if (!self.flags.paren) try self.out.byte(')');
                    },
                    .case_expr => {
                        try self.keyword("CASE", 0, indent_var, 0);
                        var arm = n.b;
                        while (arm != none) : (arm = self.node(arm).next) {
                            const when = self.node(arm);
                            if (!self.flags.indent) try self.out.byte(' ');
                            try self.keyword("WHEN ", 0, 0, 0);
                            try self.expr(when.a, false);
                            try self.add(" THEN ");
                            try self.expr(when.b, true);
                        }
                        if (!self.flags.indent) try self.out.byte(' ');
                        try self.keyword("ELSE ", 0, 0, 0);
                        if (n.c != none) try self.expr(n.c, true) else try self.add("NULL");
                        if (!self.flags.indent) try self.out.byte(' ');
                        try self.keyword("END", -indent_var, 0, 0);
                    },
                    .coalesce => try self.call("COALESCE", n.b),
                    .nullif => {
                        try self.add("NULLIF(");
                        try self.expr(n.a, true);
                        try self.add(", ");
                        try self.expr(n.b, true);
                        try self.out.byte(')');
                    },
                    .cast => try self.cast(id, show_implicit),
                    .function => try self.function(id),
                    .scalar_subquery, .exists_subquery, .in_subquery => try self.sublink(id),
                    else => return error.UnsupportedStatement,
                }
            }

            fn boolArgs(self: *Printer, id: u16, kind: ast.NodeKind, parent: u16) Error!void {
                // AND / OR chains print flat: (a AND b AND c).
                const n = self.node(id);
                if (n.kind == kind and id != parent and !n.collate_clause) {
                    try self.boolArgs(n.a, kind, id);
                    try self.add(if (kind == .and_op) " AND " else " OR ");
                    return self.boolArgs(n.b, kind, id);
                }
                if (id == parent) {
                    try self.boolArgs(n.a, kind, id);
                    try self.add(if (kind == .and_op) " AND " else " OR ");
                    return self.boolArgs(n.b, kind, id);
                }
                return self.exprParen(id, false, parent);
            }

            fn call(self: *Printer, name: []const u8, first: u16) Error!void {
                try self.add(name);
                try self.out.byte('(');
                var item = first;
                var position: usize = 0;
                while (item != none) : (item = self.node(item).next) {
                    if (position != 0) try self.add(", ");
                    position += 1;
                    try self.expr(item, true);
                }
                try self.out.byte(')');
            }

            fn function(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                if (n.integer == 1 and n.b == none) {
                    // SQLValueFunction.
                    try self.add(switch (n.func) {
                        .current_database => "CURRENT_CATALOG",
                        .current_schema => "CURRENT_SCHEMA",
                        .session_user => "SESSION_USER",
                        .current_user => blk: {
                            const name = self.rules.ident(n.name);
                            break :blk if (types.same(name.slice(), "current_role")) "CURRENT_ROLE" else if (types.same(name.slice(), "user")) "USER" else "CURRENT_USER";
                        },
                        else => switch (typeOf(n)) {
                            R.DATE => "CURRENT_DATE",
                            R.TIMESTAMPTZ => "CURRENT_TIMESTAMP",
                            R.TIMESTAMP => "LOCALTIMESTAMP",
                            R.TIME => "LOCALTIME",
                            else => "CURRENT_TIME",
                        },
                    });
                    if (n.column != 0) {
                        try self.out.byte('(');
                        try self.out.number(@as(i64, n.column) - 1);
                        try self.out.byte(')');
                    }
                    return;
                }
                switch (n.func) {
                    .greatest => return self.call("GREATEST", n.b),
                    .least => return self.call("LEAST", n.b),
                    .array_constructor => {
                        try self.add("ARRAY[");
                        var item = n.b;
                        var first = true;
                        while (item != none) : (item = self.node(item).next) {
                            if (!first) try self.add(", ");
                            first = false;
                            try self.expr(item, true);
                        }
                        return self.add("]");
                    },
                    .array_any => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.exprParen(n.b, true, id);
                        try self.add(" ");
                        try self.add(try opName(&.{ .op = quantifiedOp(n) }));
                        try self.add(if (n.negated) " ALL (" else " ANY (");
                        try self.exprParen(self.node(n.b).next, true, id);
                        try self.out.byte(')');
                        if (!self.flags.paren) try self.out.byte(')');
                        return;
                    },
                    else => {},
                }
                const name = self.rules.ident(n.name);
                try self.quote(name.slice());
                try self.out.byte('(');
                if (n.star) {
                    try self.out.byte('*');
                } else {
                    var item = n.b;
                    var position: usize = 0;
                    while (item != none) : (item = self.node(item).next) {
                        if (position != 0) try self.add(", ");
                        position += 1;
                        try self.expr(item, true);
                    }
                }
                try self.out.byte(')');
            }

            /// FuncExpr / RelabelType casts: an implicit cast shows only
            /// its argument unless the caller wants implicit casts shown.
            fn cast(self: *Printer, id: u16, show_implicit: bool) Error!void {
                const n = self.node(id);
                if (n.distinct and !show_implicit) return self.exprParen(n.a, false, id);
                const inner = self.node(n.a);
                if (self.literalCast(n)) {
                    // A constant: its own label, or the typmod'd type.
                    if (castTypmod(n) < 0) return self.constant(n.a, 0);
                    try self.constant(n.a, -1);
                } else if ((inner.kind == .text_literal or inner.kind == .null_literal) and typeOf(inner) == typeOf(n)) {
                    try self.constant(n.a, -1);
                } else {
                    if (!self.flags.paren) try self.out.byte('(');
                    try self.exprParen(n.a, false, id);
                    if (!self.flags.paren) try self.out.byte(')');
                }
                try self.add("::");
                try formatType(typeOf(n), castTypmod(n), self.out);
            }

            /// get_const_expr (showtype: -1 never label, 0 when needed).
            fn constant(self: *Printer, id: u16, showtype: i32) Error!void {
                const n = self.node(id);
                const oid = typeOf(n);
                if (n.kind == .null_literal) {
                    try self.add("NULL");
                    if (showtype >= 0 and oid != R.UNKNOWN) {
                        try self.add("::");
                        try formatType(oid, -1, self.out);
                    }
                    return;
                }
                var label = false;
                var text_buffer: [256]u8 = undefined;
                var value_buffer: [Io.format_bytes]u8 = undefined;
                switch (n.kind) {
                    .bool_literal => try self.add(if (n.boolean) "true" else "false"),
                    .int_literal => {
                        if (oid == R.INT4 and n.integer >= 0) try self.out.number(n.integer) else {
                            try self.out.byte('\'');
                            try self.out.number(n.integer);
                            try self.out.byte('\'');
                            label = true;
                        }
                    },
                    .decimal_literal, .unary => {
                        // numeric_out of the literal (negated when folded).
                        const literal = if (n.kind == .unary) self.node(n.a) else n;
                        var value = Num.parse(literal.name.span.slice(self.rules.source)) catch return error.UnsupportedStatement;
                        if (n.kind == .unary) value = Num.negate(value);
                        const text = Num.format(&value, &text_buffer) catch return error.UnsupportedStatement;
                        if (types.digit(text[0]) and std.mem.indexOfAny(u8, text, "eE.") != null) {
                            try self.add(text);
                        } else {
                            try self.out.literal(text);
                            label = true;
                        }
                    },
                    .text_literal => {
                        const raw = n.text;
                        if (oid == R.UNKNOWN or isText(oid)) {
                            try self.decodedLiteral(raw);
                        } else {
                            if (raw.len > text_buffer.len) return error.UnsupportedStatement;
                            lexer.decodeQuoted(self.rules.source, raw, &text_buffer);
                            const input = text_buffer[0..raw.len];
                            const output = try self.typedText(oid, input, &value_buffer);
                            switch (oid) {
                                R.INT4 => {
                                    if (output[0] == '-') {
                                        try self.out.literal(output);
                                        label = true;
                                    } else try self.add(output);
                                },
                                R.NUMERIC => if (types.digit(output[0]) and std.mem.indexOfAny(u8, output, "eE.") != null) {
                                    try self.add(output);
                                } else {
                                    try self.out.literal(output);
                                    label = true;
                                },
                                R.BOOL => try self.add(if (std.mem.eql(u8, output, "t")) "true" else "false"),
                                else => try self.out.literal(output),
                            }
                        }
                    },
                    else => return error.UnsupportedStatement,
                }
                if (showtype < 0) return;
                switch (oid) {
                    R.BOOL, R.UNKNOWN => label = false,
                    R.INT4, R.NUMERIC => {},
                    else => label = true,
                }
                if (label) {
                    try self.add("::");
                    try formatType(oid, -1, self.out);
                }
            }

            fn isText(oid: u32) bool {
                return oid == R.TEXT or oid == R.VARCHAR or oid == R.BPCHAR or oid == R.NAME or oid == R.REGCLASS;
            }

            fn decodedLiteral(self: *Printer, raw: lexer.Quoted) Error!void {
                // The literal's decoded bytes, re-quoted.
                var chunk: [256]u8 = undefined;
                if (raw.len > chunk.len) {
                    // Decode straight into the output, then escape in place.
                    return error.UnsupportedStatement;
                }
                lexer.decodeQuoted(self.rules.source, raw, &chunk);
                try self.out.literal(chunk[0..raw.len]);
            }

            /// The output function applied to the input function: the
            /// canonical text of a typed literal.
            fn typedText(self: *Printer, oid: u32, input: []const u8, buffer: []u8) Error![]const u8 {
                const data_type = types.typeFromOid(oid) orelse return error.UnsupportedStatement;
                const cell = Io.parse(types.typeOfData(data_type), -1, input, self.rules.env.session) catch return error.UnsupportedStatement;
                return Io.format(&cell, false, self.rules.env.session, buffer) catch error.UnsupportedStatement;
            }

            /// get_variable: `refname.column` when the query prefixes.
            fn variable(self: *Printer, n: *const ast.Node) Error!void {
                var scope = self.scope orelse return error.UnsupportedStatement;
                var level = n.level;
                while (level > 0) : (level -= 1) scope = scope.parent orelse return error.UnsupportedStatement;
                const rte = &scope.rtes[n.relation];
                if (self.varprefix) {
                    try self.quote(rte.refname.slice());
                    try self.out.byte('.');
                }
                var scratch: Name = .{};
                const column = self.rules.rteColumn(rte, n.column, &scratch);
                try self.quote(column.name);
            }

            fn sublink(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                // NOT IN is NOT (= ANY).
                const not_in = n.kind == .in_subquery and n.negated and n.op == .eq;
                if (not_in) {
                    if (!self.flags.paren) try self.out.byte('(');
                    try self.add("NOT ");
                }
                try self.out.byte('(');
                var paren = true;
                switch (n.kind) {
                    .exists_subquery => try self.add("EXISTS "),
                    .in_subquery => {
                        try self.exprParen(n.a, true, id);
                        const op = quantifiedOp(n);
                        if (op == .eq and (!n.negated or not_in)) {
                            try self.add(" IN ");
                        } else {
                            try self.add(" ");
                            try self.add(try opName(&.{ .op = op }));
                            try self.add(if (n.negated) " ALL " else " ANY ");
                        }
                    },
                    else => paren = false,
                }
                if (paren) try self.out.byte('(');
                try self.rules.printQuery(self, @intCast(n.integer), self.scope, null, false, self.indent);
                try self.add(if (paren) "))" else ")");
                if (not_in and !self.flags.paren) try self.out.byte(')');
            }
        };

        // ---- query printing (get_query_def) ------------------------------

        /// Prints query block `index` with `parent` as the enclosing scope.
        fn printQuery(self: *const Self, outer: *Printer, index: u16, parent: ?*const Scope, result_names: ?*const ResultNames, col_names_visible: bool, start_indent: i32) Error!void {
            const block = &self.pool.queries[index];
            var scope: Scope = .{};
            try self.blockScope(block, parent, &scope);
            var printer: Printer = .{ .rules = self, .out = outer.out, .flags = outer.flags, .indent = start_indent, .scope = &scope };
            printer.varprefix = parent != null or scope.rtable != 1;
            try self.withClause(&printer, block, &scope);
            if (block.set_op != .none) {
                try self.setOperationText(&printer, index, &scope, result_names, col_names_visible);
                for (block.order[0..block.order_count], 0..) |*key, position| {
                    if (position == 0) try printer.keyword(" ORDER BY ", -indent_std, indent_std, 1) else try printer.add(", ");
                    const left = self.outputBlock(block.left);
                    const column = (try self.targetReference(left, key.expr)) orelse blk: {
                        const wanted = self.ident(self.node(key.expr).name);
                        for (0..left.count) |candidate| {
                            if (types.same(self.targetName(left, candidate).slice(), wanted.slice())) break :blk candidate;
                        }
                        return error.UnsupportedStatement;
                    };
                    try printer.out.number(@intCast(column + 1));
                    try self.orderOptions(&printer, key);
                }
            } else {
                try self.basicSelect(&printer, index, &scope, result_names, col_names_visible);
                for (block.order[0..block.order_count], 0..) |*key, position| {
                    if (position == 0) try printer.keyword(" ORDER BY ", -indent_std, indent_std, 1) else try printer.add(", ");
                    try self.sortExpression(&printer, block, key.expr);
                    try self.orderOptions(&printer, key);
                }
            }
            if (block.offset_present) {
                try printer.keyword(" OFFSET ", -indent_std, indent_std, 0);
                try countText(&printer, block.offset);
            }
            if (block.limit_present) {
                try printer.keyword(" LIMIT ", -indent_std, indent_std, 0);
                if (block.limit == 0xffffffffffffffff) try printer.add("ALL") else try countText(&printer, block.limit);
            }
        }

        /// A LIMIT / OFFSET count (the parser keeps it within bigint):
        /// get_const_expr prints an int4 bare and an int8 as '...'::bigint.
        fn countText(printer: *Printer, count: u64) Error!void {
            if (count > 0x7fff_ffff_ffff_ffff) return error.InternalError;
            if (count <= 2147483647) return printer.out.number(@intCast(count));
            try printer.out.byte('\'');
            try printer.out.number(@intCast(count));
            try printer.add("'::bigint");
        }

        fn orderOptions(self: *const Self, printer: *Printer, key: *const Ast.OrderKey) Error!void {
            _ = self;
            const nulls_first = key.nulls_first orelse key.descending;
            if (key.descending) {
                try printer.add(" DESC");
                if (!nulls_first) try printer.add(" NULLS LAST");
            } else if (nulls_first) try printer.add(" NULLS FIRST");
        }

        /// get_rule_sortgroupclause for an expression or target reference.
        fn sortExpression(self: *const Self, printer: *Printer, block: *const Ast.Select, key: u16) Error!void {
            const sort_expr = if (try self.targetReference(block, key)) |index| block.targets[index].expr else key;
            const n = self.node(sort_expr);
            switch (n.kind) {
                .column => return printer.variable(n),
                .int_literal, .decimal_literal, .text_literal, .bool_literal, .null_literal => {
                    try printer.constant(sort_expr, 1);
                    return;
                },
                else => {},
            }
            const paren = printer.flags.paren or n.kind == .function;
            if (paren) try printer.out.byte('(');
            try printer.expr(sort_expr, true);
            if (paren) try printer.out.byte(')');
        }

        fn withClause(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope) Error!void {
            if (block.cte_count == 0) return;
            if (printer.flags.indent) {
                printer.indent += indent_std;
                try printer.out.byte(' ');
            }
            for (block.ctes[0..block.cte_count], 0..) |*cte, index| {
                try printer.add(if (index == 0) "WITH " else ", ");
                try printer.quote(self.ident(cte.name).slice());
                if (cte.columns.len != 0) {
                    try printer.out.byte('(');
                    for (self.pool.namesOf(cte.columns), 0..) |column, position| {
                        if (position != 0) try printer.add(", ");
                        try printer.quote(self.ident(column).slice());
                    }
                    try printer.out.byte(')');
                }
                try printer.add(" AS (");
                if (printer.flags.indent) try printer.keyword("", 0, 0, 0);
                try self.printQuery(printer, cte.query, scope, null, true, printer.indent);
                if (printer.flags.indent) try printer.keyword("", 0, 0, 0);
                try printer.out.byte(')');
            }
            if (printer.flags.indent) {
                printer.indent -= indent_std;
                try printer.keyword("", 0, 0, 0);
            } else try printer.out.byte(' ');
        }

        fn setOperationText(self: *const Self, printer: *Printer, index: u16, scope: *const Scope, result_names: ?*const ResultNames, col_names_visible: bool) Error!void {
            const block = &self.pool.queries[index];
            if (block.set_op == .none) {
                const paren = block.cte_count != 0 or block.order_count != 0 or block.limit_present or block.offset_present;
                if (paren) try printer.out.byte('(');
                try self.printQuery(printer, index, scope, result_names, col_names_visible, printer.indent);
                if (paren) try printer.out.byte(')');
                return;
            }
            const left = &self.pool.queries[block.left];
            var paren = left.set_op != .none and (left.set_op != block.set_op or left.set_all != block.set_all);
            var sub: i32 = 0;
            if (paren) {
                try printer.out.byte('(');
                sub = indent_std;
                try printer.keyword("", sub, 0, 0);
            }
            try self.setOperationText(printer, block.left, scope, result_names, col_names_visible);
            if (paren) try printer.keyword(") ", -sub, 0, 0) else if (printer.flags.indent) try printer.keyword("", -sub, 0, 0) else try printer.out.byte(' ');
            try printer.add(switch (block.set_op) {
                .@"union" => "UNION ",
                .intersect => "INTERSECT ",
                .except => "EXCEPT ",
                .none => unreachable,
            });
            if (block.set_all) try printer.add("ALL ");
            paren = self.pool.queries[block.right].set_op != .none;
            sub = if (paren) indent_std else 0;
            if (paren) try printer.out.byte('(');
            try printer.keyword("", sub, 0, 0);
            try self.setOperationText(printer, block.right, scope, result_names, false);
            if (printer.flags.indent) printer.indent -= sub;
            if (paren) try printer.keyword(")", 0, 0, 0);
        }

        fn basicSelect(self: *const Self, printer: *Printer, index: u16, scope: *const Scope, result_names: ?*const ResultNames, col_names_visible: bool) Error!void {
            const block = &self.pool.queries[index];
            if (printer.flags.indent) {
                printer.indent += indent_std;
                try printer.out.byte(' ');
            }
            if (block.values != none and block.set_op == .none) return self.valuesText(printer, index);
            try printer.add("SELECT");
            if (block.distinct) try printer.add(" DISTINCT");
            try self.targetList(printer, block, scope, result_names, col_names_visible);
            try self.fromClause(printer, block, scope);
            if (block.where != none) {
                try printer.keyword(" WHERE ", -indent_std, indent_std, 1);
                try printer.expr(block.where, false);
            }
            for (block.group[0..block.group_count], 0..) |key, position| {
                if (position == 0) try printer.keyword(" GROUP BY ", -indent_std, indent_std, 1) else try printer.add(", ");
                try self.sortExpression(printer, block, key);
            }
            if (block.having != none) {
                try printer.keyword(" HAVING ", -indent_std, indent_std, 0);
                try printer.expr(block.having, false);
            }
        }

        fn valuesText(self: *const Self, printer: *Printer, index: u16) Error!void {
            try printer.add("VALUES ");
            var row = self.pool.queries[index].values;
            var first_row = true;
            while (row != none) : (row = self.node(row).next) {
                if (!first_row) try printer.add(", ");
                first_row = false;
                try printer.out.byte('(');
                var item = self.node(row).b;
                var first = true;
                while (item != none) : (item = self.node(item).next) {
                    if (!first) try printer.out.byte(',');
                    first = false;
                    try printer.expr(item, false);
                }
                try printer.out.byte(')');
            }
        }

        /// get_target_list with wrapColumn 0: every column after the
        /// first starts a new line.
        fn targetList(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, result_names: ?*const ResultNames, col_names_visible: bool) Error!void {
            var column: usize = 0;
            for (block.targets[0..block.count]) |*target| {
                if (target.star) {
                    const qualifier = if (target.expr != none) self.node(target.expr) else null;
                    for (scope.rtes[0..scope.count], 0..) |*rte, rte_index| {
                        if (qualifier) |q| if (q.qualifier.len != 0 and !types.same(rte.refname.slice(), self.ident(q.qualifier).slice())) continue;
                        for (0..rte.width) |position| {
                            var expanded: ast.Node = .{ .kind = .column, .relation = @intCast(rte_index), .column = @intCast(position) };
                            try self.targetEntry(printer, &expanded, none, null, column, result_names, col_names_visible);
                            column += 1;
                        }
                    }
                    continue;
                }
                try self.targetEntry(printer, self.node(target.expr), target.expr, target.alias, column, result_names, col_names_visible);
                column += 1;
            }
        }

        fn targetEntry(self: *const Self, printer: *Printer, n: *const ast.Node, id: u16, alias: ?ast.Ident, column: usize, result_names: ?*const ResultNames, col_names_visible: bool) Error!void {
            try printer.add(if (column == 0) " " else ", ");
            const start = printer.out.len;
            const floor = printer.out.floor;
            printer.out.floor = start;
            defer printer.out.floor = floor;
            var attname: ?[]const u8 = null;
            var scratch: Name = .{};
            if (n.kind == .column) {
                try printer.variable(n);
                var scope = printer.scope.?;
                var level = n.level;
                while (level > 0) : (level -= 1) scope = scope.parent.?;
                attname = self.rteColumn(&scope.rtes[n.relation], n.column, &scratch).name;
            } else {
                try printer.expr(id, true);
                attname = if (col_names_visible) null else "?column?";
            }
            var name_buffer: Name = .{};
            const colname: []const u8 = if (result_names) |names| (if (column < names.count) names.name(names.ptr, column) else "") else blk: {
                if (alias) |written| {
                    name_buffer = self.ident(written);
                    break :blk name_buffer.slice();
                }
                if (n.kind == .column) break :blk attname.?;
                break :blk self.figureColname(id, &name_buffer);
            };
            if (colname.len != 0 and (attname == null or !std.mem.eql(u8, attname.?, colname))) {
                try printer.add(" AS ");
                try printer.quote(colname);
            }
            if (!printer.flags.indent) return;
            printer.out.floor = floor;
            // A field that starts a line of its own drops the separator's
            // trailing space; any other field after the first starts one.
            const text_len = printer.out.len - start;
            if (text_len > 0 and printer.out.buf[start] == '\n') {
                var trimmed = start;
                while (trimmed > floor and printer.out.buf[trimmed - 1] == ' ') trimmed -= 1;
                std.mem.copyForwards(u8, printer.out.buf[trimmed..][0..text_len], printer.out.buf[start..][0..text_len]);
                printer.out.len = trimmed + text_len;
                return;
            }
            if (column == 0) return;
            // appendContextKeyword("", -8, 8, 4) before the field.
            var moved: [4096]u8 = undefined;
            if (text_len > moved.len) return error.TextCapacity;
            @memcpy(moved[0..text_len], printer.out.buf[start..][0..text_len]);
            printer.out.len = start;
            try printer.keyword("", -indent_std, indent_std, indent_var);
            try printer.add(moved[0..text_len]);
        }

        fn fromClause(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope) Error!void {
            var index: usize = 0;
            while (index < block.item_count) : (index += 1) {
                const item = &block.items[index];
                if (index == 0) {
                    try printer.keyword(" FROM ", -indent_std, indent_std, 2);
                } else if (item.comma_separated) {
                    try printer.add(", ");
                    try printer.keyword("", -indent_std, indent_std, indent_var);
                } else return error.UnsupportedStatement;
                // A run of JOINs after this item nests left-deep:
                // ((a JOIN b ON ..) JOIN c ON ..).
                var end = index + 1;
                while (end < block.item_count and !block.items[end].comma_separated) end += 1;
                try self.joinTree(printer, block, scope, index, end);
                index = end - 1;
            }
        }

        fn joinTree(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, first: usize, end: usize) Error!void {
            if (end - first == 1) return self.fromItem(printer, block, scope, first);
            const item = &block.items[end - 1];
            if (!printer.flags.paren) try printer.out.byte('(');
            try self.joinTree(printer, block, scope, first, end - 1);
            const word: []const u8 = switch (item.join) {
                .inner => if (item.on != none) " JOIN " else " CROSS JOIN ",
                .cross => " CROSS JOIN ",
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .full => " FULL JOIN ",
                .first => return error.UnsupportedStatement,
            };
            try printer.keyword(word, -indent_std, indent_std, indent_join);
            try self.fromItem(printer, block, scope, end - 1);
            if (item.on != none) {
                try printer.add(" ON ");
                if (!printer.flags.paren) try printer.out.byte('(');
                try printer.expr(item.on, false);
                if (!printer.flags.paren) try printer.out.byte(')');
            } else if (item.join != .inner and item.join != .cross) try printer.add(" ON TRUE");
            if (!printer.flags.paren) try printer.out.byte(')');
        }

        fn fromItem(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, index: usize) Error!void {
            const item = &block.items[index];
            const rte = &scope.rtes[index];
            var print_alias = item.alias != null;
            switch (rte.kind) {
                .relation, .old, .new => {
                    if (item.only) try printer.add("ONLY ");
                    if (!rte.relation.visible) {
                        try printer.quote(rte.relation.schema);
                        try printer.out.byte('.');
                    }
                    try printer.quote(rte.relation.name);
                    if (print_alias and types.same(rte.refname.slice(), rte.relation.name) and item.column_aliases == none) print_alias = true;
                },
                .query => {
                    try printer.out.byte('(');
                    try self.printQuery(printer, rte.query, scope.parent, null, true, printer.indent);
                    try printer.out.byte(')');
                    print_alias = true;
                },
                .values => {
                    // A subquery that is a VALUES list: get_basic_select_query
                    // starts it with the pretty indent's space.
                    try printer.out.byte('(');
                    if (printer.flags.indent) try printer.out.byte(' ');
                    try self.valuesText(printer, rte.query);
                    try printer.out.byte(')');
                    print_alias = true;
                },
                .cte => {
                    try printer.quote(self.ident(item.name).slice());
                    print_alias = !types.same(rte.refname.slice(), self.ident(item.name).slice());
                },
            }
            if (print_alias) {
                try printer.out.byte(' ');
                try printer.quote(rte.refname.slice());
            }
            if (item.column_aliases != none or rte.kind == .values) {
                try printer.out.byte('(');
                var scratch: Name = .{};
                for (0..rte.width) |column| {
                    if (column != 0) try printer.add(", ");
                    try printer.quote(self.rteColumn(rte, column, &scratch).name);
                }
                try printer.out.byte(')');
            }
        }

        // ---- public API ----------------------------------------------------

        pub const Owner = struct {
            relation: Relation,
            /// OLD / NEW range table entries over the owner (trigger WHEN).
            old_new: bool = false,
        };

        /// Deparses the expression `source` over its owning relation
        /// (CHECK, DEFAULT, index expression or predicate, trigger WHEN):
        /// `top` is the type the expression is coerced to (0: none, BOOL
        /// for conditions, a column type for defaults).
        pub fn expression(env: *const Env, pool: *Ast.Pool, source: []const u8, id: u16, owner: Owner, top: u32, top_typmod: i32, flags: Flags, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            var scope: Scope = .{};
            if (owner.old_new) {
                var old: Rte = .{ .kind = .old, .relation = owner.relation, .width = owner.relation.width };
                old.refname.len = 3;
                @memcpy(old.refname.bytes[0..3], "old");
                var new: Rte = old;
                new.kind = .new;
                @memcpy(new.refname.bytes[0..3], "new");
                try addRte(&scope, old);
                try addRte(&scope, new);
            } else if (owner.relation.width != 0 or owner.relation.oid != 0) {
                var rte: Rte = .{ .relation = owner.relation, .width = owner.relation.width };
                const length = @min(owner.relation.name.len, config.name_bytes);
                @memcpy(rte.refname.bytes[0..length], owner.relation.name[0..length]);
                rte.refname.len = length;
                try addRte(&scope, rte);
            }
            var root = id;
            try self.expr(&scope, root);
            if (top != 0) {
                if (top == R.BOOL) try self.coerceBool(&root) else try self.coerceAs(&root, top, top_typmod, true);
            }
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags, .scope = &scope, .varprefix = owner.old_new };
            try printer.expr(root, false);
        }

        /// A rule action `INSERT INTO t [(columns)] VALUES (...)` over the
        /// rule's OLD / NEW (get_insert_query_def): every target column
        /// listed, each value coerced to its column.
        pub fn ruleInsert(env: *const Env, pool: *Ast.Pool, source: []const u8, insert: *const Ast.Insert, owner: Owner, flags: Flags, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            if (insert.source != .values or insert.row_count != 1 or insert.conflict != null or insert.returning.targets.len != 0 or insert.overriding != .none) return error.UnsupportedStatement;
            var target: Relation = .{};
            const schema = if (insert.schema) |qualifier| self.ident(qualifier) else Name{};
            if (!env.relation(env.ptr, if (insert.schema != null) schema.slice() else null, self.ident(insert.table).slice(), &target)) return error.UnsupportedStatement;
            var scope: Scope = .{};
            var old: Rte = .{ .kind = .old, .relation = owner.relation, .width = owner.relation.width };
            old.refname.len = 3;
            @memcpy(old.refname.bytes[0..3], "old");
            var new: Rte = old;
            new.kind = .new;
            @memcpy(new.refname.bytes[0..3], "new");
            try addRte(&scope, old);
            try addRte(&scope, new);
            // The target columns, by name or position.
            var columns: [config.columns]usize = undefined;
            var count: usize = 0;
            var item = self.node(insert.rows).b;
            while (item != none) : (item = self.node(item).next) {
                if (count == columns.len) return error.UnsupportedStatement;
                if (insert.explicit_columns) {
                    if (count >= insert.columns.len) return error.UnsupportedStatement;
                    const wanted = self.ident(self.pool.namesOf(insert.columns)[count]);
                    var scratch: Name = .{};
                    var found: ?usize = null;
                    for (0..target.width) |position| {
                        const rte: Rte = .{ .relation = target, .width = target.width };
                        if (types.same(self.rteColumn(&rte, position, &scratch).name, wanted.slice())) found = position;
                    }
                    columns[count] = found orelse return error.UnsupportedStatement;
                } else {
                    if (count >= target.width) return error.UnsupportedStatement;
                    columns[count] = count;
                }
                count += 1;
            }
            var slot: *u16 = &self.node(insert.rows).b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                try self.expr(&scope, slot.*);
                const column = env.column(env.ptr, &target, columns[position]);
                try self.coerceAs(slot, column.oid, column.typmod, true);
                slot = &self.node(slot.*).next;
            }
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags, .scope = &scope, .varprefix = true };
            if (flags.indent) {
                printer.indent += indent_std;
                try out.byte(' ');
            }
            try out.add("INSERT INTO ");
            if (!target.visible) {
                try printer.quote(target.schema);
                try out.byte('.');
            }
            try printer.quote(target.name);
            try out.add(" (");
            for (columns[0..count], 0..) |column, index| {
                if (index != 0) try out.add(", ");
                try printer.quote(env.column(env.ptr, &target, column).name);
            }
            try out.byte(')');
            try printer.keyword("VALUES (", -indent_std, indent_std, 2);
            item = self.node(insert.rows).b;
            var first = true;
            while (item != none) : (item = self.node(item).next) {
                if (!first) try out.add(", ");
                first = false;
                try printer.expr(item, false);
            }
            try out.byte(')');
        }

        /// The result type of expression `source` over `owner` (an index
        /// expression's key type).
        pub fn expressionType(env: *const Env, pool: *Ast.Pool, source: []const u8, id: u16, owner: Owner) Error!Column {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            var scope: Scope = .{};
            var rte: Rte = .{ .relation = owner.relation, .width = owner.relation.width };
            const length = @min(owner.relation.name.len, config.name_bytes);
            @memcpy(rte.refname.bytes[0..length], owner.relation.name[0..length]);
            rte.refname.len = length;
            try addRte(&scope, rte);
            try self.expr(&scope, id);
            const n = self.node(id);
            return .{ .oid = typeOf(n), .typmod = typmodOf(n) };
        }

        /// pg_get_viewdef's text of the query block `index`: the view's
        /// SELECT with its output column names, ending with ';'.
        pub fn view(env: *const Env, pool: *Ast.Pool, source: []const u8, index: u16, result_names: *const ResultNames, flags: Flags, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            try self.query(index, null);
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags };
            try self.printQuery(&printer, index, null, result_names, true, 0);
            try out.byte(';');
        }

        /// A view's output column names (its tuple descriptor).
        pub const ResultNames = struct {
            ptr: *const anyopaque,
            count: usize,
            name: *const fn (ptr: *const anyopaque, index: usize) []const u8,
        };
    };
}
