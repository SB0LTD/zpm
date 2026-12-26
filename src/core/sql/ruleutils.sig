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
const operator_catalog = @import("operator_catalog.sig");
const R = @import("ruleutils_types.sig");
const index_catalog = @import("index_catalog.sig");
const parser_module = @import("parser.sig");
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

    /// simple_quote_literal: never E'...'; backslashes double only while
    /// standard_conforming_strings is off.
    pub fn literal(self: *Out, value: []const u8, escape_backslash: bool) Error!void {
        try self.byte('\'');
        for (value) |c| {
            if (c == '\'' or (c == '\\' and escape_backslash)) try self.byte(c);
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
        } else if (oid == R.BIT) return out.add("\"bit\""),
        R.REGCLASS => return out.add("regclass"),
        R.REGTYPE => return out.add("regtype"),
        R.REGNAMESPACE => return out.add("regnamespace"),
        R.REGPROCEDURE => return out.add("regprocedure"),
        R.REGROLE => return out.add("regrole"),
        2203, 2204, 4191, 3734, 3769 => return out.add(@tagName(ast.regFromOid(oid))),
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
    // FROM items, a JOIN entry per join between them, OLD / NEW.
    // a data-modifying statement's target, EXCLUDED and RETURNING's two.
    const max_rtes = 2 * config.relations + 6;
    // Data-modifying WITH queries of one deparse.
    const max_dml = 8;
    const P = parser_module.Parser(config);
    // USING column names a query level assigns (set_using_names).
    const max_using = 32;
    // Star-expanded target columns of one deparse (their names).
    const max_expanded = 256;
    const no_rte: u8 = 0xff;
    return struct {
        pub const Name = V.Name;

        /// A column of a relation a deparse reads: name, type OID, typmod.
        /// `print`: the name a reference prints with when it is not the
        /// name the text resolves (a rewrite before RENAME COLUMN: the
        /// stored text still says `name`, the catalog will say `print`).
        pub const Column = struct { name: []const u8 = "", oid: u32 = 0, typmod: i32 = -1, print: []const u8 = "" };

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
            /// Columns an ALTER TABLE ADD COLUMN is about to append (a view
            /// text written before the add): a printed column alias list
            /// names them too, made unique (set_relation_column_names over
            /// the columns the relation will have).
            added: []const []const u8 = &.{},
            /// Columns an ALTER TABLE DROP COLUMN is about to take (by
            /// position; empty: none): an alias list leaves them out.
            dropped: []const bool = &.{},

            fn gone(self: *const Relation, column: usize) bool {
                return column < self.dropped.len and self.dropped[column];
            }
        };

        /// The most inputs a FROM item's user function has here.
        pub const max_function_arguments = R.max_arguments;

        /// A user function a FROM item calls, as the engine resolves it
        /// (by name and argument types; an argument type of 0 matches any).
        pub const FromFunction = struct {
            /// The engine's handle (the routine).
            handle: usize = 0,
            schema: []const u8 = "",
            /// The unqualified name finds the function on the search path.
            visible: bool = true,
            /// The declared input types (the call's arguments coerce to
            /// them; 0: polymorphic, left as written).
            arg_count: usize = 0,
            args: [R.max_arguments]u32 = @splat(0),
            aggregate: bool = false,
            /// The result (expandRTE): a table's row type, `count` OUT
            /// columns read through Env.function_column, a scalar (`oid`;
            /// `out_name`: its single OUT parameter's name), or a record
            /// without OUT columns (the call needs a column definition
            /// list).
            kind: enum { rowtype, columns, scalar, record } = .scalar,
            rowtype: Relation = .{},
            count: usize = 0,
            oid: u32 = 0,
            typmod: i32 = -1,
            out_name: []const u8 = "",
        };

        /// A domain a JSON_TABLE column is typed with: its base type
        /// (the column reads as it; near lane r13).
        pub const Domain = struct { oid: u32 = 0, typmod: i32 = -1 };

        /// A composite type a cast names (format_type: schema-qualified
        /// when the search path does not find it).
        pub const Composite = struct { oid: u32 = 0, name: Name = .{}, schema: Name = .{}, visible: bool = true };

        /// A user operator: its result type and schema (named when the
        /// search path does not find it).
        pub const Operator = struct { result: u32 = 0, schema: []const u8 = "", visible: bool = true };

        /// One step of an assignment target (`f4[1].if2`): an array's
        /// element, a slice of it, or a composite's field.
        pub const TargetStep = union(enum) { element, slice, field: Name };

        /// The engine side of a deparse: catalog lookups under the
        /// statement snapshot.
        pub const Env = struct {
            ptr: *const anyopaque,
            relation: *const fn (ptr: *const anyopaque, schema: ?[]const u8, name: []const u8, out: *Relation) bool,
            column: *const fn (ptr: *const anyopaque, rel: *const Relation, index: usize) Column,
            /// A user function called in FROM (none: such items stay
            /// outside the deparser's subset).
            /// `names`: the last arguments' names, as written (`f(1, b => 2)`).
            function: ?*const fn (ptr: *const anyopaque, schema: ?[]const u8, name: []const u8, args: []const u32, names: []const Name, out: *FromFunction) bool = null,
            /// OUT column `index` of a `.columns` function.
            function_column: ?*const fn (ptr: *const anyopaque, function: *const FromFunction, index: usize) Column = null,
            /// The domain an unqualified type name finds on the path
            /// (none: a domain-typed JSON_TABLE column stays outside).
            domain: ?*const fn (ptr: *const anyopaque, name: []const u8, out: *Domain) bool = null,
            /// The type an assignment target's subscripts and fields reach
            /// from column `index` (none: such targets stay outside).
            target: ?*const fn (ptr: *const anyopaque, rel: *const Relation, index: usize, steps: []const TargetStep, out: *Column) bool = null,
            /// A composite type (or a relation's row type) by name, and its
            /// fields' types (none: casts to one stay outside).
            composite: ?*const fn (ptr: *const anyopaque, schema: ?[]const u8, name: []const u8, out: *Composite) bool = null,
            composite_field: ?*const fn (ptr: *const anyopaque, oid: u32, index: usize, out: *Column) bool = null,
            /// A user operator taking exactly (left, right) (none: such
            /// expressions stay outside).
            operator: ?*const fn (ptr: *const anyopaque, schema: ?[]const u8, name: []const u8, left: u32, right: u32, out: *Operator) bool = null,
            /// Told of each table column the printed query reads (a view's
            /// dependencies, sql.sig's ViewReads).
            read: ?*const fn (ptr: *const anyopaque, rel: *const Relation, index: usize) void = null,
            /// A table column the query reads without a dependency on it,
            /// which the ALTER TABLE being written for drops or retypes.
            lost: ?*const fn (ptr: *const anyopaque, rel: *const Relation, index: usize, out: *Lost) bool = null,
            session: *const value_module.Session,
            quote_all: bool = false,
            /// Text for a session with standard_conforming_strings off
            /// (stored text is always read with it on).
            escape_backslash: bool = false,
            /// The text is a stored definition (not shown): an alias
            /// set_rtable_names made up is marked (generated_alias).
            stored_form: bool = false,
        };

        /// What a lost column is: its number in its table, and its new type
        /// (0: dropped).
        pub const Lost = struct { number: usize = 0, retyped: u32 = 0 };

        /// A stored text's reference to a lost column (CheckVarSlotCompatibility
        /// and CheckScanTuple's errors when it is evaluated, nothing before):
        /// `pg_catalog."?dropped?column?"(number, row type, entry, column,
        /// new type, expected type)::expected type`.
        pub const lost_column = "?dropped?column?";

        /// After a made-up alias in a stored text: the alias the entry
        /// had before (empty: none), so a later deparse names the entry
        /// as PostgreSQL does (`/*rtname a2*/`).
        pub const generated_alias = "/*rtname";

        const RteKind = enum { relation, query, values, cte, old, new, join, function, table_func };

        /// A range table entry of one query level.
        const Rte = struct {
            kind: RteKind = .relation,
            refname: Name = .{},
            /// The name printed for the entry: refname, or refname_N when
            /// an outer level or an earlier entry has it (set_rtable_names).
            /// Empty: refname.
            display: Name = .{},
            /// FROM item index in its block (none for OLD / NEW / the
            /// expression owner). A JOIN entry: the item holding the join
            /// (kind, ON, USING): its right operand's first item.
            item: usize = 0,
            relation: Relation = .{},
            /// The block of a subquery, CTE or VALUES item.
            query: u16 = none,
            /// `AS alias (c1, ...)` column nodes, or the CTE's names.
            aliases: u16 = none,
            cte: ?*const Ast.Cte = null,
            width: usize = 0,
            /// A JOIN entry's operands (entries of the same level).
            left: u8 = no_rte,
            right: u8 = no_rte,
            /// The JOIN entry this entry is an operand of.
            parent: u8 = no_rte,
            /// Unqualified column names find this entry's columns (a FROM
            /// list operand: a lone item or the top join of a join tree).
            cols_visible: bool = true,
            /// The refname qualifies its columns (an unnamed join: no).
            rel_visible: bool = true,
            /// A JOIN USING entry's merged column names as assigned
            /// (set_using_names): Scope.using_names[using_first..].
            using_first: u16 = 0,
            using_count: u16 = 0,
            /// `JOIN ... USING (...) AS alias`.
            using_alias: Name = .{},
            /// The written alias is one a stored text made up
            /// (generated_alias); `user_alias` is the entry's own, if any.
            generated: bool = false,
            user_alias: Name = .{},
            /// A function entry: its first call (ROWS FROM chains the
            /// others through `next`), WITH ORDINALITY, and whether
            /// `aliases` is the call's column definition list.
            call: u16 = none,
            ordinality: bool = false,
            coldefs: bool = false,
            /// RETURNING's OLD / NEW: no range table entry of its own, its
            /// name takes none away.
            pseudo: bool = false,
            /// Its refname qualifies columns when its level is in reach (a
            /// subquery without an alias: no).
            named: bool = true,
            /// The function entry has a written alias.
            aliased: bool = false,
        };

        const Scope = struct {
            rtes: [max_rtes]Rte = undefined,
            count: usize = 0,
            /// The range table length PostgreSQL would have (JOINs count).
            rtable: usize = 0,
            parent: ?*const Scope = null,
            /// The parent level only names entries (set_rtable_names), its
            /// columns are not in reach: a FROM subquery or a CTE body.
            sealed: bool = false,
            block: ?*const Ast.Select = null,
            /// A data-modifying statement's WITH list.
            with: ?*const Ast.Select = null,
            /// The entry of each FROM item.
            item_rte: [config.relations]u8 = undefined,
            /// The FROM list operands (comma-separated), as entries.
            tops: [config.relations]u8 = undefined,
            top_count: usize = 0,
            /// set_using_names: every JOIN USING name of the level, and
            /// whether they must be unique across it (a merged column that
            /// is not a plain column of an input: has_dangerous_join_using).
            using_names: [max_using]Name = undefined,
            using_len: usize = 0,
            unique_using: bool = false,
            /// A FROM subquery's width is not known yet (its stars are
            /// expanded by its own analysis): the first scope pass.
            partial: bool = false,
        };

        /// A star-expanded target column: its name (FigureColname).
        const Expanded = struct { name: Name = .{} };

        const Self = @This();

        env: *const Env,
        pool: *Ast.Pool,
        source: []const u8,
        expanded: [max_expanded]Expanded = undefined,
        expanded_len: usize = 0,
        /// The view's stored column names: its top block's stars expand
        /// to the columns it had when it was created (PostgreSQL expands
        /// them in CREATE VIEW), not to columns added since.
        view_root: u16 = none,
        view_names: ?*const ResultNames = null,
        /// A SQL-standard function body's routine: names no column
        /// resolves and `$n` are its parameters (sql_fn_post_column_ref).
        routine: ?*const Function = null,
        /// The statement is a RETURN (Query.isReturn): RETURN for SELECT,
        /// and its target has no name to show.
        is_return: bool = false,
        /// Column references bound to the level they are analyzed in (a
        /// FROM function's arguments reading earlier items are LATERAL).
        level_refs: usize = 0,
        /// A rule action's ON CONFLICT / RETURNING clauses: whole rows of
        /// its target and EXCLUDED entries are in reach.
        rule_rows: bool = false,
        /// In a MERGE's RETURNING list: merge_action() is in reach.
        merge_returning: bool = false,
        /// The data-modifying WITH queries, analyzed.
        dmls: [max_dml]Dml = undefined,
        dml_count: usize = 0,

        /// A missing link (none, or past the pool) reads as a NULL constant
        /// node instead of indexing out of the pool: a deparse of a tree
        /// with an absent optional part degrades, it does not panic.
        threadlocal var absent: ast.Node = .{};
        fn node(self: *const Self, id: u16) *ast.Node {
            if (id >= self.pool.nodes.len) {
                absent = .{};
                return &absent;
            }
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
                .regoper, .regoperator, .regcollation, .regconfig, .regdictionary => |reg| ast.regOid(reg),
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
                R.REGCLASS, R.REGTYPE, R.REGNAMESPACE, R.REGPROCEDURE, R.REGROLE, 2203, 2204, 4191, 3734, 3769 => {
                    n.ty = .oid;
                    n.typmod = switch (oid) {
                        R.REGCLASS => ast.regclass_typmod,
                        R.REGTYPE => ast.regtype_typmod,
                        R.REGPROCEDURE => ast.regprocedure_typmod,
                        R.REGROLE => ast.regrole_typmod,
                        2203, 2204, 4191, 3734, 3769 => ast.regTypmod(ast.regFromOid(oid)),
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
                .regoper, .regoperator, .regcollation, .regconfig, .regdictionary => |reg| ast.regOid(reg),
                .none => R.OID,
            };
            return types.typeOid(types.dataTypeOf(n.cast_type));
        }

        fn castTypmod(n: *const ast.Node) i32 {
            return if (n.cast_type == .oid) -1 else n.typmod;
        }

        // ---- scopes --------------------------------------------------------

        /// set_rtable_names: a name no entry of this level or an outer one
        /// prints, `name_N` (the first free N from 1) when `name` is taken.
        fn uniqueName(scope: *const Scope, name: Name) Name {
            if (!nameTaken(scope, name.slice())) return name;
            var number: usize = 1;
            while (number < 10000) : (number += 1) {
                var candidate = name;
                var digits: [8]u8 = undefined;
                const suffix = std.fmt.bufPrint(&digits, "_{d}", .{number}) catch return name;
                const keep = @min(candidate.len, candidate.bytes.len - suffix.len);
                @memcpy(candidate.bytes[keep..][0..suffix.len], suffix);
                candidate.len = keep + suffix.len;
                if (!nameTaken(scope, candidate.slice())) return candidate;
            }
            return name;
        }

        fn nameTaken(scope: *const Scope, name: []const u8) bool {
            var level: ?*const Scope = scope;
            while (level) |current| : (level = current.parent) {
                for (current.rtes[0..current.count]) |*rte| if (!rte.pseudo and std.mem.eql(u8, displayName(rte), name)) return true;
            }
            return false;
        }

        fn displayName(rte: *const Rte) []const u8 {
            return if (rte.display.len != 0) rte.display.slice() else rte.refname.slice();
        }

        fn addRte(scope: *Scope, rte: Rte) Error!void {
            if (scope.count == max_rtes) return error.StatementTooComplex;
            scope.rtes[scope.count] = rte;
            scope.count += 1;
        }

        fn findCte(scope: ?*const Scope, source: []const u8, name: []const u8) ?*const Ast.Cte {
            var level = scope;
            while (level) |current| : (level = current.parent) {
                for ([_]?*const Ast.Select{ current.block, current.with }) |list| {
                    const block = list orelse continue;
                    for (block.ctes[0..block.cte_count]) |*cte| {
                        if (types.same(decodeIdent(source, cte.name).slice(), name)) return cte;
                    }
                }
            }
            return null;
        }

        /// The range table of `block`: its FROM items in order, a JOIN
        /// entry after the operands of each join (transformFromClause).
        /// `sealed`: the parent level names entries only (a FROM subquery,
        /// a CTE body).
        fn blockScope(self: *const Self, block: *const Ast.Select, parent: ?*const Scope, sealed: bool, scope: *Scope) Error!void {
            scope.* = .{ .parent = parent, .block = block, .sealed = sealed };
            try self.fromItems(block, scope);
            // A join's operands are reached by their names alone; the
            // join's own columns are the unqualified ones.
            for (scope.rtes[0..scope.count]) |*rte| rte.cols_visible = false;
            for (scope.tops[0..scope.top_count]) |top| scope.rtes[top].cols_visible = true;
            self.assignUsingNames(scope) catch |err| if (!scope.partial) return err;
        }

        /// The entries of the block's FROM items, after those the scope has.
        fn fromItems(self: *const Self, block: *const Ast.Select, scope: *Scope) Error!void {
            if (block.item_count > config.relations) return error.StatementTooComplex;
            var index: usize = 0;
            while (index < block.item_count) {
                // A FROM list operand: items joined left-deep up to the
                // next comma-separated item.
                var end = index + 1;
                while (end < block.item_count and !block.items[end].comma_separated) end += 1;
                scope.tops[scope.top_count] = try self.joinRun(block, scope, index, end);
                scope.top_count += 1;
                index = end;
            }
        }

        /// Items `first`..`end` - 1 as one left-deep join tree; a
        /// parenthesized right operand (`group_end`) nests. Its top entry.
        fn joinRun(self: *const Self, block: *const Ast.Select, scope: *Scope, first: usize, end: usize) Error!u8 {
            var left = try self.itemRte(block, scope, first);
            var index = first + 1;
            while (index < end) {
                const item = &block.items[index];
                var next = index + 1;
                var right: u8 = undefined;
                if (item.group_end != none and item.group_end > index) {
                    next = @as(usize, item.group_end) + 1;
                    if (next > end) return error.UnsupportedStatement;
                    right = try self.joinRun(block, scope, index, next);
                } else right = try self.itemRte(block, scope, index);
                const at: u8 = @intCast(scope.count);
                var join: Rte = .{ .kind = .join, .item = index, .left = left, .right = right, .rel_visible = false };
                if (item.using_alias) |alias| join.using_alias = self.ident(alias);
                try addRte(scope, join);
                scope.rtes[left].parent = at;
                scope.rtes[right].parent = at;
                const width_left = scope.rtes[left].width;
                const width_right = scope.rtes[right].width;
                const merged = self.usingCount(scope, at) catch 0;
                scope.rtes[at].width = (width_left + width_right) -| merged;
                scope.rtable += 1;
                left = at;
                index = next;
            }
            return left;
        }

        /// The entry of FROM item `index` (a table, CTE, subquery, VALUES
        /// list or aliased join group).
        fn itemRte(self: *const Self, block: *const Ast.Select, scope: *Scope, index: usize) Error!u8 {
            const item = &block.items[index];
            // TABLESAMPLE: BERNOULLI or SYSTEM over a relation.
            if (item.sample_method != 0 and (item.sample_method > 2 or item.query != none)) return error.UnsupportedStatement;
            var rte: Rte = .{ .item = index, .aliases = item.column_aliases };
            if (item.function != none) {
                // addRangeTableEntryForFunction: named by its alias, else
                // by its first function.
                const call = self.node(item.function);
                if (call.kind == .function and (call.func == .json_table or call.func == .xmltable)) {
                    // addRangeTableEntryForTableFunc: eref "json_table" /
                    // "xmltable".
                    if (item.column_aliases != none or item.ordinality) return error.UnsupportedStatement;
                    rte.kind = .table_func;
                    rte.call = item.function;
                    const eref: []const u8 = if (call.func == .json_table) "json_table" else "xmltable";
                    rte.refname = .{ .len = eref.len };
                    @memcpy(rte.refname.bytes[0..eref.len], eref);
                    if (item.alias) |alias| rte.refname = self.ident(alias);
                    rte.display = uniqueName(scope, rte.refname);
                    rte.width = try self.rteWidth(&rte);
                    const at: u8 = @intCast(scope.count);
                    try addRte(scope, rte);
                    scope.item_rte[index] = at;
                    scope.rtable += 1;
                    return at;
                }
                const syntax = self.syntaxCall(item.function);
                if (!syntax and (call.kind != .function or call.func != .none)) return error.UnsupportedStatement;
                rte.kind = .function;
                rte.call = item.function;
                rte.ordinality = item.ordinality;
                rte.coldefs = item.column_aliases != none and self.node(item.column_aliases).boolean;
                rte.aliased = item.alias != null;
                if (syntax) {
                    var scratch: Name = .{};
                    const label = self.figureColname(item.function, &scratch);
                    rte.refname.len = @min(label.len, rte.refname.bytes.len);
                    @memcpy(rte.refname.bytes[0..rte.refname.len], label[0..rte.refname.len]);
                } else rte.refname = self.ident(call.name);
            } else if (item.query != none) {
                const sub = &self.pool.queries[item.query];
                // A VALUES block (the parser sets `count` to its width but
                // no targets; B12 wave 7, RB-09).
                rte.kind = if (sub.values != none and sub.set_op == .none) .values else .query;
                rte.query = item.query;
                if (item.alias == null) {
                    // addRangeTableEntryForSubquery: a subquery without an
                    // alias is named for display only.
                    const eref = "unnamed_subquery";
                    rte.refname.len = eref.len;
                    @memcpy(rte.refname.bytes[0..eref.len], eref);
                    rte.rel_visible = false;
                    rte.named = false;
                }
                // An aliased join group's items are entries of this level
                // in PostgreSQL's range table.
                if (item.join_alias) scope.rtable += 2;
            } else {
                const name = self.ident(item.name);
                const cte = if (item.schema == null) findCte(scope, self.source, name.slice()) orelse findCte(scope.parent, self.source, name.slice()) else null;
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
            // set_rtable_names: an unaliased relation is named by its
            // current name (get_rel_name), not the name the text was
            // written with (a rewrite after RENAME prints the new one;
            // `refname` keeps resolving the text's own qualifiers).
            var printed = rte.refname;
            if (item.alias != null and rte.kind == .relation) if (self.generatedBase(item.alias.?, &rte.user_alias)) {
                rte.generated = true;
                printed = rte.user_alias;
            };
            if ((item.alias == null or (rte.generated and rte.user_alias.len == 0)) and rte.kind == .relation and rte.relation.name.len != 0 and rte.relation.name.len <= printed.bytes.len) {
                @memcpy(printed.bytes[0..rte.relation.name.len], rte.relation.name);
                printed.len = rte.relation.name.len;
            }
            rte.display = uniqueName(scope, printed);
            rte.width = try self.rteWidth(&rte);
            if ((rte.kind == .query or rte.kind == .cte) and rte.width == 0) scope.partial = true;
            const at: u8 = @intCast(scope.count);
            try addRte(scope, rte);
            scope.item_rte[index] = at;
            scope.rtable += 1;
            return at;
        }

        /// The alias a stored text's made-up alias stands for (empty:
        /// none); false when `alias` is written by the user.
        fn generatedBase(self: *const Self, alias: ast.Ident, out: *Name) bool {
            var at = alias.span.start + alias.span.len + @intFromBool(alias.quoted);
            while (at < self.source.len and lexer.isSpace(self.source[at])) at += 1;
            if (!std.mem.startsWith(u8, self.source[at..], generated_alias)) return false;
            at += generated_alias.len;
            while (at < self.source.len and self.source[at] == ' ') at += 1;
            const end = std.mem.indexOfPos(u8, self.source, at, "*/") orelse return false;
            const base = self.source[at..end];
            if (base.len > out.bytes.len) return false;
            out.* = .{ .len = base.len };
            @memcpy(out.bytes[0..base.len], base);
            return true;
        }

        // ---- join columns (expandRTE over a JOIN, buildMergedJoinVar) ----

        /// The number of merged columns of JOIN entry `at`: its USING
        /// list, or for NATURAL the column names its operands share.
        fn usingCount(self: *const Self, scope: *const Scope, at: u8) Error!usize {
            const rte = &scope.rtes[at];
            const item = &scope.block.?.items[rte.item];
            if (!item.natural) return item.using.len;
            var count: usize = 0;
            var scratch: Name = .{};
            for (0..scope.rtes[rte.left].width) |column| {
                const info = try self.columnOf(scope, rte.left, column, &scratch);
                if (try self.findColumn(scope, rte.right, info.name) != null) count += 1;
            }
            return count;
        }

        /// Merged column `k` of JOIN entry `at` as written (or, for
        /// NATURAL, the k-th shared name in the left operand's order).
        fn usingName(self: *const Self, scope: *const Scope, at: u8, k: usize) Error!Name {
            const rte = &scope.rtes[at];
            const item = &scope.block.?.items[rte.item];
            if (!item.natural) return self.ident(self.pool.namesOf(item.using)[k]);
            var seen: usize = 0;
            var scratch: Name = .{};
            for (0..scope.rtes[rte.left].width) |column| {
                const info = try self.columnOf(scope, rte.left, column, &scratch);
                if (try self.findColumn(scope, rte.right, info.name) == null) continue;
                if (seen == k) {
                    var out: Name = .{};
                    out.len = @min(info.name.len, out.bytes.len);
                    @memcpy(out.bytes[0..out.len], info.name[0..out.len]);
                    return out;
                }
                seen += 1;
            }
            return error.UnsupportedStatement;
        }

        fn isUsing(self: *const Self, scope: *const Scope, at: u8, name: []const u8) Error!bool {
            const count = try self.usingCount(scope, at);
            for (0..count) |k| if (types.same((try self.usingName(scope, at, k)).slice(), name)) return true;
            return false;
        }

        /// The first column of entry `at` named `name`.
        fn findColumn(self: *const Self, scope: *const Scope, at: u8, name: []const u8) Error!?usize {
            var scratch: Name = .{};
            for (0..scope.rtes[at].width) |column| {
                if (types.same((try self.columnOf(scope, at, column, &scratch)).name, name)) return column;
            }
            return null;
        }

        /// A column of an entry as a JOIN entry's input: entry and column.
        const VarRef = struct { rte: u8, column: u16 };

        /// Which operand column JOIN column `index` stands for: merged
        /// columns first, then the left operand's others, then the right's.
        const JoinPart = struct { merged: bool, side: u8, column: usize, right_column: usize = 0 };

        fn joinPart(self: *const Self, scope: *const Scope, at: u8, index: usize) Error!JoinPart {
            const rte = &scope.rtes[at];
            const merged = try self.usingCount(scope, at);
            if (index < merged) {
                const name = try self.usingName(scope, at, index);
                const left = (try self.findColumn(scope, rte.left, name.slice())) orelse return error.UnsupportedStatement;
                const right = (try self.findColumn(scope, rte.right, name.slice())) orelse return error.UnsupportedStatement;
                return .{ .merged = true, .side = rte.left, .column = left, .right_column = right };
            }
            var rest = index - merged;
            var scratch: Name = .{};
            for ([_]u8{ rte.left, rte.right }) |side| {
                for (0..scope.rtes[side].width) |column| {
                    const info = try self.columnOf(scope, side, column, &scratch);
                    if (merged != 0 and try self.isUsing(scope, at, info.name)) continue;
                    if (rest == 0) return .{ .merged = false, .side = side, .column = column };
                    rest -= 1;
                }
            }
            return error.UnsupportedStatement;
        }

        /// Name, type and typmod of column `index` of entry `at` (a JOIN
        /// entry's columns as expandRTE lists them).
        fn columnOf(self: *const Self, scope: *const Scope, at: u8, index: usize, name: *Name) Error!Column {
            const rte = &scope.rtes[at];
            if (rte.kind != .join) return self.rteColumn(rte, index, name);
            const part = try self.joinPart(scope, at, index);
            if (!part.merged) return self.columnOf(scope, part.side, part.column, name);
            var left_name: Name = .{};
            var right_name: Name = .{};
            const left = try self.columnOf(scope, rte.left, part.column, &left_name);
            const right = try self.columnOf(scope, rte.right, part.right_column, &right_name);
            const common = R.commonType(&.{ left.oid, right.oid }) orelse return error.UnsupportedStatement;
            name.* = try self.usingName(scope, at, index);
            return .{ .name = name.slice(), .oid = common, .typmod = mergedTypmod(left, right, common) };
        }

        /// select_common_typmod over a merged column's two inputs.
        fn mergedTypmod(left: Column, right: Column, common: u32) i32 {
            if (left.oid != common or right.oid != common or left.typmod != right.typmod) return -1;
            return left.typmod;
        }

        /// The input column JOIN column `index` of entry `at` is (a JOIN
        /// alias variable that is a plain Var), or null for a merged
        /// column that is an expression: FULL JOIN's COALESCE, or an input
        /// coerced to the common type (buildMergedJoinVar).
        fn joinSource(self: *const Self, scope: *const Scope, at: u8, index: usize) Error!?VarRef {
            const rte = &scope.rtes[at];
            const part = try self.joinPart(scope, at, index);
            if (!part.merged) return .{ .rte = part.side, .column = @intCast(part.column) };
            var left_name: Name = .{};
            var right_name: Name = .{};
            const left = try self.columnOf(scope, rte.left, part.column, &left_name);
            const right = try self.columnOf(scope, rte.right, part.right_column, &right_name);
            const common = R.commonType(&.{ left.oid, right.oid }) orelse return error.UnsupportedStatement;
            const typmod = mergedTypmod(left, right, common);
            const left_plain = left.oid == common and left.typmod == typmod;
            const right_plain = right.oid == common and right.typmod == typmod;
            const left_ref: VarRef = .{ .rte = rte.left, .column = @intCast(part.column) };
            const right_ref: VarRef = .{ .rte = rte.right, .column = @intCast(part.right_column) };
            return switch (scope.block.?.items[rte.item].join) {
                .full => null,
                .left => if (left_plain) left_ref else null,
                .right => if (right_plain) right_ref else null,
                else => if (left_plain) left_ref else if (right_plain) right_ref else null,
            };
        }

        /// A table's column behind a column of entry `rte`: the table's
        /// own, or one of a function's returning its row type; `before`:
        /// the entry's columns of the functions before that one.
        const TableColumn = struct { relation: Relation, index: usize, before: usize = 0 };

        fn tableColumn(self: *const Self, rte: *const Rte, column: usize) Error!?TableColumn {
            switch (rte.kind) {
                .relation, .old, .new => return .{ .relation = rte.relation, .index = column },
                .function => {
                    var funcs: [max_rtfuncs]RtFunc = undefined;
                    const count = try self.rtFuncs(rte, &funcs);
                    var before: usize = 0;
                    for (funcs[0..count]) |f| {
                        var result: FromFunction = .{};
                        try self.rtFuncResult(f, &result);
                        const width = try self.rtFuncWidth(f, &result);
                        if (column < before + width) return if (result.kind == .rowtype) .{ .relation = result.rowtype, .index = column - before, .before = before } else null;
                        before += width;
                    }
                    return null;
                },
                else => return null,
            }
        }

        /// The table columns column `column` of entry `at` reads (a merged
        /// USING column reads both operands').
        fn noteColumn(self: *const Self, scope: *const Scope, at: u8, column: usize) Error!void {
            const rte = &scope.rtes[at];
            if (rte.kind == .join) {
                const part = try self.joinPart(scope, at, column);
                if (!part.merged) return self.noteColumn(scope, part.side, part.column);
                try self.noteColumn(scope, rte.left, part.column);
                return self.noteColumn(scope, rte.right, part.right_column);
            }
            const read = (try self.tableColumn(rte, column)) orelse return;
            if (self.env.read) |note| note(self.env.ptr, &read.relation, read.index);
            var lost: Lost = .{};
            if (self.env.lost) |find| if (find(self.env.ptr, &read.relation, read.index, &lost)) return error.UnsupportedStatement;
        }

        // ---- column names (set_using_names, set_relation_column_names) --

        /// set_using_names over the level's join trees, after
        /// has_dangerous_join_using decides whether USING names must be
        /// unique across the level.
        fn assignUsingNames(self: *const Self, scope: *Scope) Error!void {
            for (scope.rtes[0..scope.count], 0..) |*rte, at| {
                if (rte.kind != .join) continue;
                const merged = self.usingCount(scope, @intCast(at)) catch 0;
                for (0..merged) |k| {
                    if ((try self.joinSource(scope, @intCast(at), k)) == null) scope.unique_using = true;
                }
            }
            for (scope.tops[0..scope.top_count]) |top| try self.setUsingNames(scope, top);
        }

        fn setUsingNames(self: *const Self, scope: *Scope, at: u8) Error!void {
            if (scope.rtes[at].kind != .join) return;
            const merged = self.usingCount(scope, at) catch return;
            if (scope.using_len + merged > max_using) return error.StatementTooComplex;
            scope.rtes[at].using_first = @intCast(scope.using_len);
            scope.rtes[at].using_count = 0;
            for (0..merged) |k| {
                var name: Name = .{};
                if (!try self.pushedName(scope, at, k, &name)) {
                    name = try self.usingName(scope, at, k);
                    name = uniqueColumnName(scope, at, name, null);
                }
                scope.using_names[scope.using_len] = name;
                scope.using_len += 1;
                scope.rtes[at].using_count += 1;
            }
            try self.setUsingNames(scope, scope.rtes[at].left);
            try self.setUsingNames(scope, scope.rtes[at].right);
        }

        /// The name a parent join pushes down to column `index` of entry
        /// `at`: the USING name of the topmost unnamed join merging it.
        fn pushedName(self: *const Self, scope: *const Scope, at: u8, index: usize, out: *Name) Error!bool {
            const parent = scope.rtes[at].parent;
            if (parent == no_rte) return false;
            const join = &scope.rtes[parent];
            const merged = try self.usingCount(scope, parent);
            // The parent's column standing for this one.
            var position: ?usize = null;
            for (0..join.width) |candidate| {
                const part = try self.joinPart(scope, parent, candidate);
                const hit = if (part.merged)
                    (join.left == at and part.column == index) or (join.right == at and part.right_column == index)
                else
                    part.side == at and part.column == index;
                if (hit) {
                    position = candidate;
                    break;
                }
            }
            const found = position orelse return false;
            if (found < merged and join.using_count > found) {
                out.* = scope.using_names[join.using_first + found];
                return true;
            }
            return self.pushedName(scope, parent, found, out);
        }

        /// make_colname_unique against the level's USING names (when they
        /// must be unique), the USING names of the joins above `at` and
        /// `others` (an entry's other columns).
        fn uniqueColumnName(scope: *const Scope, at: u8, name: Name, others: ?*const OtherNames) Name {
            if (columnNameFree(scope, at, name.slice(), others)) return name;
            var number: usize = 1;
            while (number < 10000) : (number += 1) {
                var candidate = name;
                var digits: [8]u8 = undefined;
                const suffix = std.fmt.bufPrint(&digits, "_{d}", .{number}) catch return name;
                const keep = @min(candidate.len, candidate.bytes.len - suffix.len);
                @memcpy(candidate.bytes[keep..][0..suffix.len], suffix);
                candidate.len = keep + suffix.len;
                if (columnNameFree(scope, at, candidate.slice(), others)) return candidate;
            }
            return name;
        }

        const OtherNames = struct { rules: *const Self, rte: u8, column: usize };

        fn columnNameFree(scope: *const Scope, at: u8, name: []const u8, others: ?*const OtherNames) bool {
            if (scope.unique_using) {
                for (scope.using_names[0..scope.using_len]) |*used| if (std.mem.eql(u8, used.slice(), name)) return false;
            }
            // The USING names of the joins above (parentUsing), and this
            // join's own earlier ones.
            var level = at;
            while (level != no_rte) : (level = scope.rtes[level].parent) {
                const rte = &scope.rtes[level];
                if (rte.kind != .join) continue;
                for (scope.using_names[rte.using_first..][0..rte.using_count]) |*used| if (std.mem.eql(u8, used.slice(), name)) return false;
            }
            if (others) |list| {
                var scratch: Name = .{};
                // make_colname_unique: the names given to the entry's
                // earlier columns.
                for (0..@min(list.column, scope.rtes[list.rte].width)) |column| {
                    const info = list.rules.columnOf(scope, list.rte, column, &scratch) catch continue;
                    const own = if (info.print.len != 0) info.print else info.name;
                    if (std.mem.eql(u8, own, name)) return false;
                }
            }
            return true;
        }

        /// The name a variable of column `index` of entry `at` prints
        /// with: a pushed-down USING name, else its own name made unique.
        fn columnName(self: *const Self, scope: *const Scope, at: u8, index: usize, out: *Name) Error!void {
            const rte = &scope.rtes[at];
            if (rte.kind == .join and index < rte.using_count) {
                out.* = scope.using_names[rte.using_first + index];
                return;
            }
            if (try self.pushedName(scope, at, index, out)) return;
            var scratch: Name = .{};
            const info = try self.columnOf(scope, at, index, &scratch);
            const own = if (info.print.len != 0) info.print else info.name;
            var name: Name = .{};
            name.len = @min(own.len, name.bytes.len);
            @memcpy(name.bytes[0..name.len], own[0..name.len]);
            const others: OtherNames = .{ .rules = self, .rte = at, .column = index };
            out.* = uniqueColumnName(scope, at, name, &others);
        }

        /// The entry's columns print under other names than their own
        /// (set_relation_column_names' changed_any: a USING name above it,
        /// or make_colname_unique among the entry's own columns, as in a
        /// join group whose sides share a name).
        fn columnsRenamed(self: *const Self, scope: *const Scope, at: u8) Error!bool {
            var scratch: Name = .{};
            var printed: Name = .{};
            const rte = &scope.rtes[at];
            for (0..rte.width) |column| {
                if (rte.kind == .relation and rte.relation.gone(column)) continue;
                const info = try self.columnOf(scope, at, column, &scratch);
                try self.columnName(scope, at, column, &printed);
                const own = if (info.print.len != 0) info.print else info.name;
                if (!std.mem.eql(u8, own, printed.slice())) return true;
            }
            // A column about to be added whose name a join's USING takes.
            if (rte.kind == .relation) for (rte.relation.added) |own| {
                if (!columnNameFree(scope, at, own, null)) return true;
            };
            return false;
        }

        fn rteWidth(self: *const Self, rte: *const Rte) Error!usize {
            return switch (rte.kind) {
                .relation, .old, .new => rte.relation.width,
                .join => rte.width,
                .query, .cte => blk: {
                    // A data-modifying WITH query not analyzed yet.
                    if (rte.query == none) break :blk 0;
                    // Before the block's analysis expands its stars its
                    // width is not known yet (the first scope pass).
                    const block = self.outputBlock(rte.query);
                    // A VALUES block has no targets: its count is its width.
                    if (isValuesBlock(block)) break :blk block.count;
                    for (block.targets[0..@min(block.count, block.targets.len)]) |*target| if (target.star) break :blk 0;
                    break :blk block.count;
                },
                .function => try self.functionWidth(rte),
                .table_func => blk: {
                    var ids: [json_table_columns]u16 = undefined;
                    var count: usize = 0;
                    try self.tableFuncColumns(rte.call, &ids, &count);
                    break :blk count;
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

        /// A bare VALUES block (no targets; `count` is its width).
        fn isValuesBlock(block: *const Ast.Select) bool {
            return block.values != none and block.set_op == .none;
        }

        /// The expression of output column `column` of a leftmost block:
        /// a VALUES block's first row item, else its target (none when
        /// out of range).
        fn outputColumnExpr(self: *const Self, block: *const Ast.Select, column: usize) u16 {
            if (isValuesBlock(block)) {
                var item = self.node(block.values).b;
                var position: usize = 0;
                while (item != none and position < column) : (position += 1) item = self.node(item).next;
                return item;
            }
            if (column >= block.targets.len) return none;
            return block.targets[column].expr;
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
                .relation, .old, .new => {
                    var out = self.env.column(self.env.ptr, &rte.relation, index);
                    // `name alias (c1, ...)`: the aliases name the first
                    // columns (and print as written).
                    var alias = rte.aliases;
                    var position: usize = 0;
                    while (alias != none and position < index) : (position += 1) alias = self.node(alias).next;
                    if (alias != none) {
                        name.* = self.ident(self.node(alias).name);
                        out.name = name.slice();
                        out.print = "";
                    }
                    return out;
                },
                // columnOf resolves a JOIN entry's columns.
                .join => return .{},
                .function => return self.functionColumn(rte, index, name) catch .{},
                .table_func => {
                    var ids: [json_table_columns]u16 = undefined;
                    var count: usize = 0;
                    self.tableFuncColumns(rte.call, &ids, &count) catch return .{};
                    if (index >= count) return .{};
                    const n = self.node(ids[index]);
                    name.* = self.ident(n.name);
                    const column_type = self.jsonColumnType(n) catch return .{ .name = name.slice() };
                    return .{ .name = name.slice(), .oid = column_type.oid, .typmod = column_type.typmod };
                },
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
                        } else if (isValuesBlock(self.outputBlock(rte.query))) {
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
                        const expr_id = self.outputColumnExpr(block, index);
                        if (expr_id != none) {
                            const target = self.node(expr_id);
                            out.oid = typeOf(target);
                            out.typmod = typmodOf(target);
                        }
                    }
                    return out;
                },
            }
        }

        // ---- functions in FROM (RangeTblFunction) ------------------------

        /// Functions of one entry (ROWS FROM's, a multi-argument unnest's).
        const max_rtfuncs = 16;

        /// One function of a function entry: a call, or argument `arg` of
        /// a multi-argument unnest, which transformRangeFunction splits
        /// into one unnest per argument.
        /// One function of a function entry; `coldefs` is its column
        /// definition list (the item's for a lone call, else the call's
        /// own inside ROWS FROM, parsed into its `a`).
        const RtFunc = struct { call: u16, arg: u16 = none, unnest: bool = false, coldefs: u16 = none };

        /// A call to the built-in set-returning function `name`
        /// (unqualified or pg_catalog).
        fn builtinCall(self: *const Self, call: u16, name: []const u8) bool {
            const n = self.node(call);
            if (n.qualifier.len != 0 and !types.same(self.ident(n.qualifier).slice(), "pg_catalog")) return false;
            return !n.name.quoted and types.same(self.ident(n.name).slice(), name);
        }

        fn builtinSrf(self: *const Self, call: u16) bool {
            return self.builtinCall(call, "unnest") or self.builtinCall(call, "generate_series");
        }

        fn rtFuncs(self: *const Self, rte: *const Rte, out: *[max_rtfuncs]RtFunc) Error!usize {
            var count: usize = 0;
            var call = rte.call;
            while (call != none) : (call = self.node(call).next) {
                const unnest = self.builtinCall(call, "unnest");
                const first = self.node(call).b;
                if (unnest and !rte.coldefs and first != none and self.node(first).next != none) {
                    var arg = first;
                    while (arg != none) : (arg = self.node(arg).next) {
                        if (count == out.len) return error.StatementTooComplex;
                        out[count] = .{ .call = call, .arg = arg, .unnest = true };
                        count += 1;
                    }
                    continue;
                }
                if (count == out.len) return error.StatementTooComplex;
                const own = if (self.syntaxCall(call)) none else self.node(call).a;
                out[count] = .{ .call = call, .unnest = unnest, .coldefs = if (own != none) own else if (rte.coldefs and call == rte.call) rte.aliases else none };
                count += 1;
            }
            return count;
        }

        /// The user function `call` names, resolved by its argument types
        /// (unknown ones match any).
        fn userFunction(self: *const Self, call: u16, out: *FromFunction) Error!void {
            const resolve = self.env.function orelse return error.UnsupportedStatement;
            const n = self.node(call);
            var inputs: [R.max_arguments]u32 = undefined;
            var names: [R.max_arguments]Name = undefined;
            var named: usize = 0;
            var count: usize = 0;
            var arg = n.b;
            while (arg != none) : (arg = self.node(arg).next) {
                if (count == inputs.len) return error.UnsupportedStatement;
                if (self.node(arg).kind == .named_argument) {
                    // `VARIADIC name => array`: not here.
                    if (self.node(arg).integer != 0) return error.UnsupportedStatement;
                    names[named] = self.ident(self.node(arg).name);
                    named += 1;
                } else if (named != 0) return error.UnsupportedStatement;
                const oid = typeOf(self.node(arg));
                inputs[count] = if (oid == R.UNKNOWN) 0 else oid;
                count += 1;
            }
            const schema = if (n.qualifier.len != 0) self.ident(n.qualifier) else Name{};
            out.* = .{};
            if (!resolve(self.env.ptr, if (n.qualifier.len != 0) schema.slice() else null, self.ident(n.name).slice(), inputs[0..count], names[0..named], out)) return error.UnsupportedStatement;
        }

        /// The result of function `f` (expandRTE): a built-in's scalar
        /// (its type once the arguments are analyzed), else the user
        /// function's.
        fn rtFuncResult(self: *const Self, f: RtFunc, out: *FromFunction) Error!void {
            if (f.unnest) {
                const arg = if (f.arg != none) f.arg else self.node(f.call).b;
                if (arg == none) return error.UnsupportedStatement;
                out.* = .{ .oid = R.arrayElement(typeOf(self.node(arg))) orelse R.UNKNOWN };
                return;
            }
            if (self.syntaxCall(f.call)) {
                out.* = .{ .oid = typeOf(self.node(f.call)), .typmod = typmodOf(self.node(f.call)) };
                return;
            }
            if (self.builtinCall(f.call, "generate_series")) {
                const first = self.node(f.call).b;
                if (first == none) return error.UnsupportedStatement;
                out.* = .{ .oid = typeOf(self.node(first)) };
                return;
            }
            try self.userFunction(f.call, out);
        }

        fn rtFuncWidth(self: *const Self, f: RtFunc, result: *const FromFunction) Error!usize {
            // A column definition list is only for a function returning
            // record.
            if (f.coldefs != none and result.kind != .record) return error.UnsupportedStatement;
            return switch (result.kind) {
                .rowtype => result.rowtype.width,
                .columns => result.count,
                .scalar => 1,
                .record => blk: {
                    if (f.coldefs == none) return error.UnsupportedStatement;
                    var width: usize = 0;
                    var coldef = f.coldefs;
                    while (coldef != none) : (coldef = self.node(coldef).next) width += 1;
                    break :blk width;
                },
            };
        }

        /// The most columns of a JSON_TABLE the deparser takes.
        const json_table_columns = 128;

        /// The column nodes of a table function (TableFunc's colnames):
        /// XMLTABLE's in order, JSON_TABLE's as jsonTableColumns.
        fn tableFuncColumns(self: *const Self, call: u16, out: []u16, count: *usize) Error!void {
            const table = self.node(call);
            if (table.func != .xmltable) return self.jsonTableColumns(table.b, out, count);
            var entry = table.b;
            while (entry != none) : (entry = self.node(entry).next) {
                if (self.node(entry).func != .xmltable_column) continue;
                if (count.* == out.len) return error.UnsupportedStatement;
                out[count.*] = entry;
                count.* += 1;
            }
        }

        /// The column nodes of a JSON_TABLE level in TableFunc order
        /// (transformJsonTableColumns): the level's own columns, then each
        /// NESTED level's, depth first.
        fn jsonTableColumns(self: *const Self, first: u16, out: []u16, count: *usize) Error!void {
            var entry = first;
            while (entry != none) : (entry = self.node(entry).next) {
                if (self.node(entry).func != .json_table_column) continue;
                if (count.* == out.len) return error.UnsupportedStatement;
                out[count.*] = entry;
                count.* += 1;
            }
            entry = first;
            while (entry != none) : (entry = self.node(entry).next) {
                if (self.node(entry).func == .json_table_nested) try self.jsonTableColumns(self.node(entry).b, out, count);
            }
        }

        const JsonColumnType = struct { oid: u32, typmod: i32, domain: bool = false };

        /// A JSON_TABLE column's type: FOR ORDINALITY integer, the written
        /// type, or a domain's base type (`domain`: printed by its name).
        fn jsonColumnType(self: *const Self, n: *const ast.Node) Error!JsonColumnType {
            if (n.func == .xmltable_column) {
                if (ast.XmlTableColumn.decode(n.integer).ordinality) return .{ .oid = R.INT4, .typmod = -1 };
                return .{ .oid = try castTarget(n), .typmod = castTypmod(n) };
            }
            const spec = ast.JsonTableColumn.decode(n.integer);
            if (spec.kind == .ordinality) return .{ .oid = R.INT4, .typmod = -1 };
            if (n.star) {
                const lookup = self.env.domain orelse return error.UnsupportedStatement;
                var found: Domain = .{};
                const type_name = self.ident(n.qualifier);
                if (!lookup(self.env.ptr, type_name.slice(), &found)) return error.UnsupportedStatement;
                return .{ .oid = found.oid, .typmod = found.typmod, .domain = true };
            }
            return .{ .oid = try castTarget(n), .typmod = castTypmod(n) };
        }

        fn functionWidth(self: *const Self, rte: *const Rte) Error!usize {
            var funcs: [max_rtfuncs]RtFunc = undefined;
            const count = try self.rtFuncs(rte, &funcs);
            var width: usize = @intFromBool(rte.ordinality);
            for (funcs[0..count]) |f| {
                var result: FromFunction = .{};
                try self.rtFuncResult(f, &result);
                width += try self.rtFuncWidth(f, &result);
            }
            return width;
        }

        /// Column `index` of a function entry: a written alias (or column
        /// definition) names it, else the function's own column name
        /// (chooseScalarFunctionAlias for a scalar).
        fn functionColumn(self: *const Self, rte: *const Rte, index: usize, name: *Name) Error!Column {
            var funcs: [max_rtfuncs]RtFunc = undefined;
            const count = try self.rtFuncs(rte, &funcs);
            var alias = rte.aliases;
            var position: usize = 0;
            while (alias != none and position < index) : (position += 1) alias = self.node(alias).next;
            var out: Column = .{};
            var rest = index;
            var found = false;
            for (funcs[0..count]) |f| {
                var result: FromFunction = .{};
                try self.rtFuncResult(f, &result);
                const width = try self.rtFuncWidth(f, &result);
                if (rest >= width) {
                    rest -= width;
                    continue;
                }
                found = true;
                switch (result.kind) {
                    .rowtype => out = self.env.column(self.env.ptr, &result.rowtype, rest),
                    .columns => out = (self.env.function_column orelse return error.UnsupportedStatement)(self.env.ptr, &result, rest),
                    .scalar => {
                        out = .{ .oid = result.oid, .typmod = result.typmod };
                        if (result.out_name.len != 0) {
                            out.name = result.out_name;
                        } else {
                            const item_alias = rte.refname;
                            if (count == 1 and rte.aliased) name.* = item_alias else if (self.syntaxCall(f.call)) {
                                var scratch: Name = .{};
                                const label = self.figureColname(f.call, &scratch);
                                name.* = .{ .len = @min(label.len, scratch.bytes.len) };
                                @memcpy(name.bytes[0..name.len], label[0..name.len]);
                            } else name.* = self.ident(self.node(f.call).name);
                            out.name = name.slice();
                        }
                    },
                    .record => {
                        var at = f.coldefs;
                        for (0..rest) |_| at = self.node(at).next;
                        const coldef = self.node(at);
                        out = .{ .oid = try castTarget(coldef), .typmod = castTypmod(coldef) };
                        name.* = self.ident(coldef.name);
                        out.name = name.slice();
                    },
                }
                break;
            }
            if (!found) {
                if (!rte.ordinality or rest != 0) return error.UnsupportedStatement;
                out = .{ .name = "ordinality", .oid = R.INT8 };
            }
            if (alias != none) {
                name.* = self.ident(self.node(alias).name);
                out.name = name.slice();
                out.print = "";
            }
            return out;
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
                    // A star-expanded column keeps its name aside.
                    scratch.* = if (n.name.len == 0 and !n.star and n.integer >= 0 and n.integer < self.expanded_len) self.expanded[@intCast(n.integer)].name else self.ident(n.name);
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
                    .system_user => "system_user",
                    .greatest => "greatest",
                    .least => "least",
                    .array_constructor => "array",
                    else => blk: {
                        scratch.* = self.ident(n.name);
                        break :blk scratch.slice();
                    },
                },
                .param => if (n.name.len != 0) blk: {
                    scratch.* = self.ident(n.name);
                    break :blk scratch.slice();
                } else "?column?",
                .at_zone => "timezone",
                .case_expr => "case",
                .coalesce => "coalesce",
                .row_constructor => "row",
                .nullif => "nullif",
                .exists_subquery => "exists",
                // A_Indirection: the last field name.
                .field_select => if (n.name.len != 0 and !n.star) blk: {
                    scratch.* = self.ident(n.name);
                    break :blk scratch.slice();
                } else "?column?",
                .aggregate => blk: {
                    scratch.* = self.ident(n.name);
                    break :blk scratch.slice();
                },
                // EXPR_SUBLINK: the sub-select's one column.
                .scalar_subquery => if (n.func == .array_subquery) "array" else if (n.func == .json_array_subquery) "json_array" else blk: {
                    const block = self.outputBlock(@intCast(n.integer));
                    if (isValuesBlock(block)) break :blk "column1";
                    if (block.count == 0) break :blk "?column?";
                    scratch.* = self.targetName(block, 0);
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

        /// colNameToVar / refnameNamespaceItem: an unqualified name in
        /// the columns of the level's FROM list operands, a qualified one
        /// in the entry the qualifier names (a USING alias names the
        /// join's merged columns); then the enclosing levels.
        fn lookupColumn(self: *const Self, scope: *const Scope, qualifier: ?[]const u8, wanted: []const u8, levels: u8, out: *ColumnRef) Error!bool {
            var found = false;
            for (scope.rtes[0..scope.count], 0..) |*rte, rte_index| {
                var limit = rte.width;
                if (qualifier) |name| {
                    if (rte.rel_visible and types.same(rte.refname.slice(), name)) {} else if (rte.kind == .join and rte.using_alias.len != 0 and types.same(rte.using_alias.slice(), name)) {
                        limit = try self.usingCount(scope, @intCast(rte_index));
                    } else continue;
                } else if (!rte.cols_visible) continue;
                var scratch: Name = .{};
                for (0..limit) |column| {
                    const info = try self.columnOf(scope, @intCast(rte_index), column, &scratch);
                    if (!types.same(info.name, wanted)) continue;
                    if (found) return error.AmbiguousColumn;
                    found = true;
                    out.* = .{ .rte = @intCast(rte_index), .level = levels, .column = @intCast(column), .oid = info.oid, .typmod = info.typmod };
                }
                if (qualifier != null and found) return true;
            }
            if (found) return true;
            const parent = scope.parent orelse return false;
            if (!scope.sealed) return self.lookupColumn(parent, qualifier, wanted, levels + 1, out);
            const grand = parent.parent orelse return false;
            return self.lookupColumn(grand, qualifier, wanted, levels + 2, out);
        }

        const ColumnRef = struct { rte: u8 = 0, level: u8 = 0, column: u16 = 0, oid: u32 = 0, typmod: i32 = -1 };

        /// The range table entry `name` of this level or an outer one a
        /// whole-row reference reads (refnameNamespaceItem): a relation,
        /// subquery, VALUES list, CTE, function or OLD / NEW entry.
        fn wholeRowEntry(scope: *const Scope, name: []const u8, levels: u8, out: *ColumnRef) bool {
            for (scope.rtes[0..scope.count], 0..) |*rte, at| {
                if (!rte.rel_visible or rte.kind == .join or rte.kind == .table_func) continue;
                if (!types.same(rte.refname.slice(), name)) continue;
                out.* = .{ .rte = @intCast(at), .level = levels };
                return true;
            }
            const parent = scope.parent orelse return false;
            if (!scope.sealed) return wholeRowEntry(parent, name, levels + 1, out);
            const grand = parent.parent orelse return false;
            return wholeRowEntry(grand, name, levels + 2, out);
        }

        /// A whole-row Var (`name.*`, or a lone `name`): its entry, typed
        /// as a record (the printer names a relation's row type).
        fn wholeRow(self: *Self, scope: *const Scope, n: *ast.Node, name: []const u8) Error!void {
            var entry: ColumnRef = .{};
            if (!wholeRowEntry(scope, name, 0, &entry)) return error.UnsupportedStatement;
            n.relation = entry.rte;
            n.level = entry.level;
            if (entry.level == 0) self.level_refs += 1;
            return setType(n, R.RECORD, -1);
        }

        /// sql_fn_resolve_param_name: `name` or `function.name` names
        /// parameter N (0-based).
        fn functionParameter(self: *const Self, qualifier: ?[]const u8, wanted: []const u8) ?usize {
            const body_fn = self.routine orelse return null;
            if (qualifier) |name| if (!types.same(name, body_fn.name)) return null;
            for (body_fn.arg_names, 0..) |name, position| {
                if (name.len != 0 and types.same(name, wanted)) return position;
            }
            return null;
        }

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
            // A composite type is known here as record: its constants would
            // print with the wrong name.
            if (target == R.RECORD or target == types.record_array_oid) return error.UnsupportedStatement;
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
            cast.typmod = if (target == R.REGCLASS or target == R.REGTYPE or target == R.REGNAMESPACE or target == R.REGPROCEDURE or target == R.REGROLE or ast.regFromOid(target) != .none) cast.typmod else typmod;
            slot.* = wrapped;
        }

        fn coerceBool(self: *Self, slot: *u16) Error!void {
            const n = self.node(slot.*);
            const source = typeOf(n);
            if (source == R.BOOL) return;
            if (source == R.UNKNOWN) return self.coerce(slot, R.BOOL, -1);
            return error.UnsupportedStatement;
        }

        /// array.Subscripts' layout word (ast array_subscript `integer`):
        /// the count at bit 32, three flag bits per subscript.
        const subscript_slice: u3 = 1;
        const subscript_lower: u3 = 2;
        const subscript_upper: u3 = 4;
        const SubscriptLayout = struct { count: usize = 0, flags: [8]u3 = @splat(0), slice: bool = false };

        fn subscriptLayout(word: i64) SubscriptLayout {
            var out: SubscriptLayout = .{ .count = @min(@as(usize, @intCast((word >> 32) & 7)), 6) };
            for (0..out.count) |index| {
                out.flags[index] = @truncate(@as(u64, @bitCast(word)) >> @intCast(index * 3));
                if (out.flags[index] & subscript_slice != 0) out.slice = true;
            }
            return out;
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
            const signature = R.operator(name, left, right) orelse {
                if (self.userOperator(n, name, left, right)) |op| {
                    n.integer = user_call;
                    return setType(n, op.result, -1);
                }
                return self.anyConcat(n, name, left, right);
            };
            try self.coerce(&n.a, signature.args[0], -1);
            try self.coerce(&n.b, signature.args[1], -1);
            try setType(n, signature.result, -1);
        }

        /// A user operator taking exactly these types.
        fn userOperator(self: *const Self, n: *const ast.Node, name: []const u8, left: u32, right: u32) ?Operator {
            const find = self.env.operator orelse return null;
            var found: Operator = .{};
            const schema = if (n.op == .user_operator and n.qualifier.len != 0) self.ident(n.qualifier) else null;
            return if (find(self.env.ptr, if (schema) |*q| q.slice() else null, name, left, right, &found)) found else null;
        }

        /// The symbol of a `.user_operator` node, as written.
        fn writtenOperator(self: *const Self, n: *const ast.Node) Error![]const u8 {
            if (n.text.start == 0 or n.text.start - 1 + n.text.len > self.source.len) return error.UnsupportedStatement;
            return self.source[n.text.start - 1 ..][0..n.text.len];
        }

        /// textanycat / anytextcat (text || anynonarray, anynonarray ||
        /// text), outside the operator table: a text (or unknown) side
        /// with a non-array side of another type is text; the other side
        /// keeps its type (`'111'::text || i`).
        fn anyConcat(self: *Self, n: *ast.Node, name: []const u8, left: u32, right: u32) Error!void {
            if (!std.mem.eql(u8, name, "||")) return error.UnsupportedStatement;
            const known = struct {
                fn nonArray(oid: u32) bool {
                    return oid != R.UNKNOWN and oid != R.TEXT and R.category(oid) != 'A' and R.category(oid) != 'P';
                }
            };
            if ((left == R.TEXT or left == R.UNKNOWN) and known.nonArray(right)) {
                try self.coerce(&n.a, R.TEXT, -1);
            } else if ((right == R.TEXT or right == R.UNKNOWN) and known.nonArray(left)) {
                try self.coerce(&n.b, R.TEXT, -1);
            } else return error.UnsupportedStatement;
            try setType(n, R.TEXT, -1);
        }

        /// Annotates expression `id` under `scope` (transformExpr).
        fn expr(self: *Self, scope: *const Scope, id: u16) Error!void {
            if (id == none) return error.UnsupportedStatement;
            const n = self.node(id);
            if ((n.order != none or n.within_group) and (n.kind != .function or n.func != .none or n.window != none)) return error.UnsupportedStatement;
            // A JSON aggregate as a window function stays outside.
            if (n.window != none and self.jsonAggregateKind(n) != null) return error.UnsupportedStatement;
            if (n.window != none) return self.windowFunction(scope, id);
            switch (n.kind) {
                .null_literal, .text_literal => try setType(n, R.UNKNOWN, -1),
                .bool_literal => try setType(n, R.BOOL, -1),
                .param => {
                    const body_fn = self.routine orelse return error.UnsupportedStatement;
                    if (n.integer < 1 or n.integer > body_fn.arg_types.len) return error.UnsupportedStatement;
                    try setType(n, body_fn.arg_types[@intCast(n.integer - 1)], -1);
                },
                .int_literal => try setType(n, if (n.integer >= -2147483648 and n.integer <= 2147483647) R.INT4 else R.INT8, -1),
                .decimal_literal => try setType(n, R.NUMERIC, -1),
                .column => {
                    if (n.star) {
                        // A trigger WHEN's whole-row `old.*` / `new.*`
                        // (a whole-row Var of the OLD / NEW entry).
                        if (n.qualifier.len == 0) return error.UnsupportedStatement;
                        const qualifier = self.ident(n.qualifier);
                        for (scope.rtes[0..scope.count], 0..) |*rte, rte_index| {
                            // A rule action's target and EXCLUDED rows too
                            // (`hat_data.* <> excluded.*`).
                            const whole = rte.rel_visible and (rte.kind == .old or rte.kind == .new or (self.rule_rows and rte.kind == .relation));
                            if (whole and types.same(rte.refname.slice(), qualifier.slice())) {
                                n.relation = @intCast(rte_index);
                                n.level = 0;
                                return setType(n, R.RECORD, -1);
                            }
                        }
                        return self.wholeRow(scope, n, qualifier.slice());
                    }
                    // A star-expanded column is bound already.
                    if (n.name.len == 0) return;
                    const qualifier = if (n.qualifier.len != 0) self.ident(n.qualifier) else null;
                    var ref: ColumnRef = .{};
                    const wanted = self.ident(n.name);
                    if (!try self.lookupColumn(scope, if (qualifier) |q| q.slice() else null, wanted.slice(), 0, &ref)) {
                        // transformColumnRef: a lone name that is no column
                        // is a whole-row reference to the entry it names.
                        if (qualifier == null) {
                            var entry: ColumnRef = .{};
                            if (wholeRowEntry(scope, wanted.slice(), 0, &entry)) {
                                n.star = true;
                                n.qualifier = n.name;
                                return self.wholeRow(scope, n, wanted.slice());
                            }
                        }
                        // A table column wins over a parameter of the same name.
                        const position = self.functionParameter(if (qualifier) |q| q.slice() else null, wanted.slice()) orelse return error.ColumnNotFound;
                        n.kind = .param;
                        n.integer = @intCast(position + 1);
                        return setType(n, self.routine.?.arg_types[position], -1);
                    }
                    n.relation = ref.rte;
                    n.level = ref.level;
                    n.column = ref.column;
                    if (ref.level == 0) self.level_refs += 1;
                    try setType(n, ref.oid, ref.typmod);
                },
                .binary => {
                    if (n.op == .is_distinct or n.op == .is_not_distinct) {
                        // Two whole rows compare with record_eq (no cast shown).
                        if (self.node(n.a).kind == .column and self.node(n.a).star and self.node(n.b).kind == .column and self.node(n.b).star) {
                            try self.expr(scope, n.a);
                            try self.expr(scope, n.b);
                            return setType(n, R.BOOL, -1);
                        }
                        try self.binaryOperator(scope, id, "=");
                        return setType(n, R.BOOL, -1);
                    }
                    if (self.node(n.a).kind == .row_constructor and self.node(n.b).kind == .row_constructor) return self.rowComparison(scope, n);
                    // Two whole rows compare with the record operators.
                    if (self.rule_rows and self.node(n.a).kind == .column and self.node(n.b).kind == .column) switch (n.op) {
                        .eq, .ne, .lt, .le, .gt, .ge => {
                            // A lone name may turn out to be a row.
                            try self.expr(scope, n.a);
                            try self.expr(scope, n.b);
                            if (self.node(n.a).star and self.node(n.b).star) return setType(n, R.BOOL, -1);
                        },
                        else => {},
                    };
                    if (n.op == .user_operator) {
                        try self.expr(scope, n.a);
                        try self.expr(scope, n.b);
                        const op = self.userOperator(n, try self.writtenOperator(n), typeOf(self.node(n.a)), typeOf(self.node(n.b))) orelse return error.UnsupportedStatement;
                        n.integer = user_call;
                        return setType(n, op.result, -1);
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
                .row_constructor => {
                    var item = n.b;
                    while (item != none) : (item = self.node(item).next) try self.expr(scope, item);
                    try setType(n, R.RECORD, -1);
                },
                .nullif => {
                    try self.binaryOperator(scope, id, "=");
                    try setType(n, typeOf(self.node(n.a)), typmodOf(self.node(n.a)));
                },
                .cast => try self.castExpr(scope, id),
                .function => try self.function(scope, id),
                .at_zone => try self.atZone(scope, id),
                .aggregate => return error.UnsupportedStatement,
                .scalar_subquery => {
                    if (n.func == .json_array_subquery) {
                        // transformJsonArrayQueryConstructor: (SELECT
                        // JSON_ARRAYAGG(a RETURNING type) FROM (query) q(a))
                        // over the query's one column.
                        try self.query(@intCast(n.integer), scope, false);
                        const block = self.outputBlock(@intCast(n.integer));
                        if (block.count != 1 or isValuesBlock(block) or block.targets.len == 0 or block.targets[0].star) return error.UnsupportedStatement;
                        if (n.cast_type == .bytea) return error.UnsupportedStatement;
                        return setType(n, try castTarget(n), castTypmod(n));
                    }
                    if (n.func == .array_subquery) return error.UnsupportedStatement;
                    try self.query(@intCast(n.integer), scope, false);
                    const block = self.outputBlock(@intCast(n.integer));
                    if (block.count != 1 or isValuesBlock(block) or block.targets.len == 0 or block.targets[0].star) return error.UnsupportedStatement;
                    const result = self.node(block.targets[0].expr);
                    try setType(n, typeOf(result), typmodOf(result));
                },
                .exists_subquery => {
                    try self.query(@intCast(n.integer), scope, false);
                    try setType(n, R.BOOL, -1);
                },
                .in_subquery => try self.quantifiedSublink(scope, id),
                .field_select => {
                    // `(record).field` (FieldSelect) over a whole row.
                    if (n.star or n.boolean or n.name.len == 0) return error.UnsupportedStatement;
                    if (!try self.columnPath(scope, id)) {
                        try self.expr(scope, n.a);
                        const wanted = self.ident(n.name);
                        var scratch: Name = .{};
                        const field = try self.recordField(scope, n.a, wanted.slice(), &scratch);
                        try setType(n, field.oid, field.typmod);
                    }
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

        /// make_row_comparison_op / transformSubLink's test expression: a
        /// row operand compares member by member with the subquery's
        /// columns (each member coerced to its operator's input), a scalar
        /// with its one column; two whole rows compare as records.
        fn quantifiedSublink(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            try self.query(@intCast(n.integer), scope, false);
            const block = self.outputBlock(@intCast(n.integer));
            const values = isValuesBlock(block);
            if (!values and (block.targets.len == 0 or block.targets[0].star)) return error.UnsupportedStatement;
            var width: usize = block.count;
            if (values) {
                width = 0;
                var item = self.node(block.values).b;
                while (item != none) : (item = self.node(item).next) width += 1;
            }
            const name = try opName(&.{ .op = quantifiedOp(n) });
            const left = self.node(n.a);
            if (left.kind == .row_constructor) {
                if (left.collate_clause) return error.UnsupportedStatement;
                var slot: *u16 = &left.b;
                var column: usize = 0;
                while (slot.* != none) : (column += 1) {
                    if (column >= width) return error.UnsupportedStatement;
                    try self.expr(scope, slot.*);
                    const right = typeOf(self.node(self.outputColumnExpr(block, column)));
                    const signature = R.operator(name, typeOf(self.node(slot.*)), right) orelse return error.UnsupportedStatement;
                    if (signature.args[1] != right) return error.UnsupportedStatement;
                    try self.coerce(slot, signature.args[0], -1);
                    slot = &self.node(slot.*).next;
                }
                if (column != width or column < 2) return error.UnsupportedStatement;
                return setType(n, R.BOOL, -1);
            }
            if (width != 1) return error.UnsupportedStatement;
            try self.expr(scope, n.a);
            const right = typeOf(self.node(self.outputColumnExpr(block, 0)));
            if (typeOf(self.node(n.a)) == R.RECORD and right == R.RECORD) {
                // record_eq and friends: no casts.
                switch (quantifiedOp(n)) {
                    .eq, .ne, .lt, .le, .gt, .ge => return setType(n, R.BOOL, -1),
                    else => return error.UnsupportedStatement,
                }
            }
            const signature = R.operator(name, typeOf(self.node(n.a)), right) orelse return error.UnsupportedStatement;
            if (signature.args[1] != right) return error.UnsupportedStatement;
            try self.coerce(&n.a, signature.args[0], -1);
            try setType(n, R.BOOL, -1);
        }

        /// `(column).field`, `column[i].field` ...: the fields and
        /// subscripts `id` ends with over a table's composite column (a
        /// domain over one reads as it). False (nothing analyzed) when
        /// the chain starts elsewhere.
        fn columnPath(self: *Self, scope: *const Scope, id: u16) Error!bool {
            var root = id;
            while (true) {
                const n = self.node(root);
                if (n.kind == .field_select) {
                    if (n.star) return false;
                    root = n.a;
                } else if (n.kind == .function and n.func == .array_subscript) root = n.b else break;
            }
            const base = self.node(root);
            if (base.kind != .column or base.star or base.name.len == 0) return false;
            const qualifier = if (base.qualifier.len != 0) self.ident(base.qualifier) else null;
            const wanted = self.ident(base.name);
            var ref: ColumnRef = .{};
            if (!try self.lookupColumn(scope, if (qualifier) |q| q.slice() else null, wanted.slice(), 0, &ref)) return false;
            var level_scope = scope;
            for (0..ref.level) |_| level_scope = level_scope.parent orelse return false;
            var at = ref.rte;
            var column: usize = ref.column;
            while (level_scope.rtes[at].kind == .join) {
                const source = (try self.joinSource(level_scope, at, column)) orelse return false;
                at = source.rte;
                column = source.column;
            }
            const rte = &level_scope.rtes[at];
            switch (rte.kind) {
                .relation, .old, .new => {},
                else => return false,
            }
            base.relation = ref.rte;
            base.level = ref.level;
            base.column = ref.column;
            if (ref.level == 0) self.level_refs += 1;
            try self.targetSubscripts(scope, id);
            const reached = try self.targetColumn(&rte.relation, column, id);
            try setType(self.node(id), reached.oid, reached.typmod);
            return true;
        }

        /// Field `name` of the record expression `id`: a whole-row Var's
        /// entry column, or, through a subquery or CTE column whose output
        /// is a whole-row Var, that entry's column (the record's tuple
        /// descriptor, get_expr_result_tupdesc).
        fn recordField(self: *Self, scope: *const Scope, id: u16, name: []const u8, scratch: *Name) Error!Column {
            const n = self.node(id);
            if (n.kind == .function and n.integer == user_call and typeOf(n) == R.RECORD and n.typmod > 0) {
                // A function's composite result.
                const field_of = self.env.composite_field orelse return error.UnsupportedStatement;
                var field: Column = .{};
                var index: usize = 0;
                while (field_of(self.env.ptr, @intCast(n.typmod), index, &field)) : (index += 1) {
                    if (types.same(field.name, name)) return if (field.oid == 0) error.UnsupportedStatement else field;
                }
                return error.UnsupportedStatement;
            }
            if (n.kind != .column) return error.UnsupportedStatement;
            var level_scope = scope;
            var level = n.level;
            while (level > 0) : (level -= 1) level_scope = level_scope.parent orelse return error.UnsupportedStatement;
            if (n.star) return self.entryField(level_scope, n.relation, name, scratch);
            // A join's column reads its input's (get_variable's walk).
            var at: u8 = n.relation;
            var column: usize = n.column;
            while (level_scope.rtes[at].kind == .join) {
                const source = (try self.joinSource(level_scope, at, column)) orelse return error.UnsupportedStatement;
                at = source.rte;
                column = source.column;
            }
            const rte = &level_scope.rtes[at];
            if (rte.kind != .query and rte.kind != .cte) return error.UnsupportedStatement;
            const block = self.outputBlock(rte.query);
            if (isValuesBlock(block)) return error.UnsupportedStatement;
            const output = self.outputColumnExpr(block, column);
            if (output == none) return error.UnsupportedStatement;
            const inner = self.node(output);
            if (inner.kind == .row_constructor) {
                // An anonymous record's fields are f1, f2, ...
                if (name.len < 2 or types.lower(name[0]) != 'f') return error.UnsupportedStatement;
                const position = std.fmt.parseInt(usize, name[1..], 10) catch return error.UnsupportedStatement;
                if (position == 0) return error.UnsupportedStatement;
                var member = inner.b;
                for (1..position) |_| {
                    if (member == none) return error.UnsupportedStatement;
                    member = self.node(member).next;
                }
                if (member == none) return error.UnsupportedStatement;
                return .{ .name = name, .oid = typeOf(self.node(member)), .typmod = typmodOf(self.node(member)) };
            }
            if (inner.kind == .function and self.keywordsCall(inner)) {
                for (@import("json_sets.sig").keyword_fields) |field| if (types.same(field.name, name)) return .{ .name = field.name, .oid = types.typeOid(types.dataTypeOf(field.ty)) };
                return error.UnsupportedStatement;
            }
            if (inner.kind != .column) return error.UnsupportedStatement;
            var inner_scope: Scope = .{};
            try self.blockScope(block, level_scope, rte.kind == .cte or !reachesLevel(&level_scope.block.?.items[rte.item]), &inner_scope);
            if (inner.star and inner.level == 0) {
                if (inner.relation >= inner_scope.count) return error.UnsupportedStatement;
                return self.entryField(&inner_scope, inner.relation, name, scratch);
            }
            // The column itself comes from another subquery or CTE.
            return self.recordField(&inner_scope, output, name, scratch);
        }

        /// pg_get_keywords(): a record of its OUT parameters.
        fn keywordsCall(self: *const Self, n: *const ast.Node) bool {
            if (n.b != none or n.star or n.distinct or n.c != none or n.window != none or n.name.quoted) return false;
            if (n.qualifier.len != 0 and !types.same(self.ident(n.qualifier).slice(), "pg_catalog")) return false;
            return types.same(self.ident(n.name).slice(), "pg_get_keywords");
        }

        fn entryField(self: *const Self, scope: *const Scope, at: u8, name: []const u8, scratch: *Name) Error!Column {
            const width = try self.rteWidth(&scope.rtes[at]);
            for (0..width) |column| {
                const info = try self.columnOf(scope, at, column, scratch);
                if (types.same(info.name, name)) return info;
            }
            return error.UnsupportedStatement;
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

        fn castComposite(self: *const Self, n: *const ast.Node, out: *Composite) Error!void {
            const find = self.env.composite orelse return error.UnsupportedStatement;
            if (n.name.len == 0) return error.UnsupportedStatement;
            const name = self.ident(n.name);
            const schema = self.ident(n.qualifier);
            if (!find(self.env.ptr, if (n.qualifier.len != 0) schema.slice() else null, name.slice(), out)) return error.UnsupportedStatement;
        }

        /// ROW(a, ...) op ROW(b, ...) (make_row_comparison_op's
        /// RowCompareExpr: `=` and `<>` become AND / OR lists instead).
        fn rowComparison(self: *Self, scope: *const Scope, n: *ast.Node) Error!void {
            switch (n.op) {
                .lt, .le, .gt, .ge => {},
                else => return error.UnsupportedStatement,
            }
            const name = try opName(n);
            var left: *u16 = &self.node(n.a).b;
            var right: *u16 = &self.node(n.b).b;
            while (left.* != none and right.* != none) {
                try self.expr(scope, left.*);
                try self.expr(scope, right.*);
                const a = typeOf(self.node(left.*));
                const b = typeOf(self.node(right.*));
                if (a != R.RECORD or b != R.RECORD) {
                    const signature = R.operator(name, a, b) orelse return error.UnsupportedStatement;
                    try self.coerce(left, signature.args[0], -1);
                    try self.coerce(right, signature.args[1], -1);
                }
                left = &self.node(left.*).next;
                right = &self.node(right.*).next;
            }
            if (left.* != none or right.* != none) return error.UnsupportedStatement;
            try setType(self.node(n.a), R.RECORD, -1);
            try setType(self.node(n.b), R.RECORD, -1);
            return setType(n, R.BOOL, -1);
        }

        /// A cast coerce_type adds nothing for: its operand stands in its
        /// place, keeping the cast's COLLATE clause (`(c::text) COLLATE
        /// "C"` over a text column is the CollateExpr `(c COLLATE "C")`).
        fn elideCast(n: *ast.Node, inner: *const ast.Node) void {
            const next = n.next;
            const collate = n.collate_clause;
            const which = n.collation;
            const state = n.collation_state;
            n.* = inner.*;
            n.next = next;
            if (collate) {
                n.collate_clause = true;
                n.collation = which;
                n.collation_state = state;
            }
        }

        fn castExpr(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            if (n.domain_cast or n.enum_cast) return error.UnsupportedStatement;
            if (n.flat_record_cast or (n.cast_type == .unknown and !n.star and self.node(n.a).kind == .row_constructor)) {
                // coerce_record_to_complex: each member to its field's type.
                var composite: Composite = .{};
                try self.castComposite(n, &composite);
                const field_of = self.env.composite_field orelse return error.UnsupportedStatement;
                try self.expr(scope, n.a);
                var slot: *u16 = &self.node(n.a).b;
                var index: usize = 0;
                var field: Column = .{};
                while (slot.* != none) : (index += 1) {
                    if (!field_of(self.env.ptr, composite.oid, index, &field)) return error.UnsupportedStatement;
                    const member = self.node(slot.*);
                    // A record member is a value of the field's row type.
                    if (field.oid == 0) {
                        if (member.kind != .column or !member.star) return error.UnsupportedStatement;
                    } else try self.coerceAs(slot, field.oid, field.typmod, true);
                    slot = &self.node(slot.*).next;
                }
                if (field_of(self.env.ptr, composite.oid, index, &field)) return error.UnsupportedStatement;
                n.flat_record_cast = true;
                return setType(n, R.RECORD, -1);
            }
            // `'literal'::unknown` is the literal (an unknown Const).
            if (n.cast_type == .unknown and !n.star and n.name.len != 0 and types.same(self.ident(n.name).slice(), "unknown")) {
                try self.expr(scope, n.a);
                const inner = self.node(n.a);
                if (typeOf(inner) != R.UNKNOWN) return error.UnsupportedStatement;
                const next = n.next;
                n.* = inner.*;
                n.next = next;
                return;
            }
            // `t.*::t`, as a whole-row Var of t prints: a value of the row
            // type already, so no cast remains.
            if (n.cast_type == .unknown and !n.star and n.name.len != 0 and self.node(n.a).kind == .column and self.node(n.a).star) {
                try self.expr(scope, n.a);
                const inner = self.node(n.a);
                var level_scope = scope;
                for (0..inner.level) |_| level_scope = level_scope.parent orelse return error.UnsupportedStatement;
                const rte = &level_scope.rtes[inner.relation];
                if (rte.kind != .relation and rte.kind != .old and rte.kind != .new) return error.UnsupportedStatement;
                const schema = self.ident(n.qualifier);
                const name = self.ident(n.name);
                var named: Relation = .{};
                if (!self.env.relation(self.env.ptr, if (n.qualifier.len != 0) schema.slice() else null, name.slice(), &named) or named.oid != rte.relation.oid) return error.UnsupportedStatement;
                return elideCast(n, inner);
            }
            const target = try castTarget(n);
            // transformTypeCast over ARRAY[...] (transformArrayExpr with the
            // cast's type): the elements are coerced to its element type
            // and no cast remains (an empty ARRAY[] takes the cast's type).
            const argument = self.node(n.a);
            if (argument.kind == .function and argument.func == .array_constructor and castTypmod(n) == -1 and !argument.collate_clause) {
                if (R.arrayElement(target)) |element| {
                    var slot: *u16 = &argument.b;
                    while (slot.* != none) {
                        try self.expr(scope, slot.*);
                        const item = self.node(slot.*);
                        if (typeOf(item) == R.UNKNOWN and (item.kind == .text_literal or item.kind == .null_literal)) {
                            try setType(item, element, -1);
                        } else if (typeOf(item) != element) {
                            if (!R.canCoerce(typeOf(item), element)) return error.UnsupportedStatement;
                            try self.coerce(slot, element, -1);
                            // COERCION_EXPLICIT: shown as written.
                            self.node(slot.*).distinct = false;
                        }
                        slot = &self.node(slot.*).next;
                    }
                    try setType(argument, target, -1);
                    const next = n.next;
                    n.* = argument.*;
                    n.next = next;
                    return;
                }
            }
            try self.expr(scope, n.a);
            const inner = self.node(n.a);
            // coerce_type adds nothing for an expression already of the
            // type (and no typmod): `(SELECT array[...])::text[]`.
            if (inner.kind == .scalar_subquery and typeOf(inner) == target and castTypmod(n) == -1 and typmodOf(inner) == -1) {
                elideCast(n, inner);
                return;
            }
            if (typeOf(inner) == R.UNKNOWN and (inner.kind == .text_literal or inner.kind == .null_literal)) {
                // coerce_type turns an unknown literal into a constant.
                try setType(inner, target, -1);
            }
            // coerce_type adds nothing for a column already of the type
            // and typmod: `f2::numeric` over a numeric column is `f2`.
            if (inner.kind == .column and typeOf(inner) == target and castTypmod(n) == -1 and typmodOf(inner) == -1) {
                elideCast(n, inner);
                return;
            }
            // `symmetric` marks a cast that is not a FuncExpr.
            n.symmetric = R.castMethod(typeOf(inner), target) != .function;
            try setType(n, target, castTypmod(n));
        }

        /// `x AT TIME ZONE z` is timezone(z, x) and `x AT LOCAL` is
        /// timezone(x), both FuncExprs with COERCE_SQL_SYNTAX: `a` keeps
        /// the value, `b` the zone (none: AT LOCAL).
        fn atZone(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            try self.expr(scope, n.a);
            var inputs: [2]u32 = undefined;
            var count: usize = 0;
            if (n.b != none) {
                try self.expr(scope, n.b);
                inputs[0] = typeOf(self.node(n.b));
                count = 1;
            }
            inputs[count] = typeOf(self.node(n.a));
            count += 1;
            const chosen = R.function("timezone", inputs[0..count]) orelse return error.UnsupportedStatement;
            if (n.b != none) {
                try self.coerce(&n.b, chosen.args[0], -1);
                try self.coerce(&n.a, chosen.args[1], -1);
            } else try self.coerce(&n.a, chosen.args[0], -1);
            try setType(n, chosen.result, -1);
        }

        /// A lost column's reference (lost_column), without its cast.
        fn lostCall(self: *const Self, n: *const ast.Node) bool {
            return n.kind == .function and n.func == .none and n.name.quoted and n.b != none and std.mem.eql(u8, self.ident(n.name).slice(), lost_column);
        }

        /// A lost column's reference, with or without its cast.
        fn lostReference(self: *const Self, n: *const ast.Node) ?*const ast.Node {
            if (self.lostCall(n)) return n;
            return if (n.kind == .cast and self.lostCall(self.node(n.a))) self.node(n.a) else null;
        }

        /// Argument `index` of a lost column's reference.
        fn lostArgument(self: *const Self, call: *const ast.Node, index: usize) Error!Name {
            var item = call.b;
            for (0..index) |_| {
                if (item == none) return error.UnsupportedStatement;
                item = self.node(item).next;
            }
            // Coerced to text or not: a string constant.
            while (item != none and self.node(item).kind == .cast) item = self.node(item).a;
            if (item == none or self.node(item).kind != .text_literal) return error.UnsupportedStatement;
            const raw = self.node(item).text;
            var out: Name = .{};
            if (raw.len > out.bytes.len) return error.UnsupportedStatement;
            lexer.decodeQuoted(self.source, raw, &out.bytes);
            out.len = raw.len;
            return out;
        }

        /// `x IS DOCUMENT` (XmlExpr IS_DOCUMENT): a postfix test.
        fn documentTest(n: *const ast.Node) bool {
            return n.func == .xml_call and n.name.len == 0 and n.integer == @intFromEnum(ast.XmlFn.is_document);
        }

        fn postfixTest(n: *const ast.Node) bool {
            return n.func == .is_json or documentTest(n);
        }

        /// SQL-syntax niladic functions (SQLValueFunction).
        fn valueFunction(self: *const Self, n: *const ast.Node) ?u32 {
            if (n.b != none or n.star) return null;
            if (n.func == .current_database or n.func == .current_schema or n.func == .current_user or n.func == .session_user) return R.NAME;
            if (n.func == .system_user) return R.TEXT;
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

        /// The functions the grammar gives a syntax of their own
        /// (COERCE_SQL_SYNTAX; AT TIME ZONE is a node kind).
        const Syntax = enum { extract, overlaps, normalize, is_normalized, overlay, position, substring, trim, collation_for };

        fn syntaxKind(self: *const Self, n: *const ast.Node) ?Syntax {
            if (n.kind != .function or n.qualifier.len != 0 or n.name.quoted or n.star or n.distinct or n.window != none) return null;
            switch (n.func) {
                .overlaps => return .overlaps,
                .is_normalized => return .is_normalized,
                .pg_collation_for => return .collation_for,
                .btrim, .ltrim, .rtrim => return .trim,
                .strpos => return .position,
                .none => {},
                else => return null,
            }
            const name = self.ident(n.name);
            if (types.same(name.slice(), "extract")) return .extract;
            if (types.same(name.slice(), "normalize")) return .normalize;
            if (types.same(name.slice(), "overlay")) return if (self.writtenWith(n.name, &.{"placing"})) .overlay else null;
            if (types.same(name.slice(), "substring")) return if (self.writtenWith(n.name, &.{ "from", "for", "similar" })) .substring else null;
            return null;
        }

        /// The call after `name` separates its first arguments by one of
        /// `words` (`substring(x FROM 2)`), not by a comma.
        fn writtenWith(self: *const Self, name: ast.Ident, words: []const []const u8) bool {
            var tokens: lexer.Tokenizer = .{ .source = self.source, .position = name.span.start + name.span.len, .text_limit = std.math.maxInt(usize) };
            var depth: usize = 0;
            while (true) {
                const token = tokens.next() catch return false;
                if (token.kind == .end) return false;
                if (token.kind == .symbol) switch (token.symbol) {
                    .lparen, .lbracket => depth += 1,
                    .rparen, .rbracket => {
                        depth -|= 1;
                        if (depth == 0) return false;
                    },
                    .comma => if (depth == 1) return false,
                    else => {},
                };
                if (depth != 1 or token.kind != .word) continue;
                for (words) |word| if (std.ascii.eqlIgnoreCase(self.source[token.start..token.end], word)) return true;
            }
        }

        /// Marks a function node syntaxFunction analyzed (`integer`).
        const syntax_call = 4;

        fn syntaxFunction(self: *Self, scope: *const Scope, id: u16, kind: Syntax) Error!bool {
            const n = self.node(id);
            var count: usize = 0;
            var slot: *u16 = &n.b;
            while (slot.* != none) : (count += 1) {
                try self.expr(scope, slot.*);
                slot = &self.node(slot.*).next;
            }
            if (count == 0) return error.UnsupportedStatement;
            const second = self.node(n.b).next;
            // The text or bytea variant.
            const base: u32 = if (typeOf(self.node(n.b)) == R.BYTEA) R.BYTEA else R.TEXT;
            const plan: struct { args: [4]u32, low: usize, high: usize, result: u32 } = switch (kind) {
                .extract => .{ .args = .{ R.TEXT, 0, 0, 0 }, .low = 2, .high = 2, .result = R.NUMERIC },
                .overlaps => .{ .args = @splat(0), .low = 4, .high = 4, .result = R.BOOL },
                .normalize => .{ .args = .{ R.TEXT, R.TEXT, 0, 0 }, .low = 1, .high = 2, .result = R.TEXT },
                .is_normalized => .{ .args = .{ R.TEXT, R.TEXT, 0, 0 }, .low = 1, .high = 2, .result = R.BOOL },
                .overlay => .{ .args = .{ base, base, R.INT4, R.INT4 }, .low = 3, .high = 4, .result = base },
                .position => .{ .args = .{ base, base, 0, 0 }, .low = 2, .high = 2, .result = R.INT4 },
                .trim => .{ .args = .{ base, base, 0, 0 }, .low = if (base == R.BYTEA) 2 else 1, .high = 2, .result = base },
                .collation_for => .{ .args = @splat(0), .low = 1, .high = 1, .result = R.TEXT },
                .substring => blk: {
                    if (second == none) return error.UnsupportedStatement;
                    const from = typeOf(self.node(second));
                    if (from == R.UNKNOWN or from == R.TEXT) {
                        // substring(text, text): a plain call's display;
                        // with an escape, SIMILAR ... ESCAPE.
                        if (base != R.TEXT) return error.UnsupportedStatement;
                        break :blk .{ .args = .{ R.TEXT, R.TEXT, R.TEXT, 0 }, .low = 2, .high = 3, .result = R.TEXT };
                    }
                    break :blk .{ .args = .{ base, R.INT4, R.INT4, 0 }, .low = 2, .high = 3, .result = base };
                },
            };
            if (count < plan.low or count > plan.high) return error.UnsupportedStatement;
            slot = &n.b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                if (plan.args[position] != 0) try self.coerce(slot, plan.args[position], -1);
                slot = &self.node(slot.*).next;
            }
            switch (kind) {
                .extract => switch (typeOf(self.node(second))) {
                    R.DATE, R.TIME, R.TIMETZ, R.TIMESTAMP, R.TIMESTAMPTZ, R.INTERVAL => {},
                    else => return error.UnsupportedStatement,
                },
                .overlaps => {
                    // overlaps(start, end or length, start, end or length).
                    const start = typeOf(self.node(n.b));
                    switch (start) {
                        R.TIME, R.TIMETZ, R.TIMESTAMP, R.TIMESTAMPTZ => {},
                        else => return error.UnsupportedStatement,
                    }
                    var item = n.b;
                    position = 0;
                    while (item != none) : (item = self.node(item).next) {
                        const oid = typeOf(self.node(item));
                        if (oid != start and !(position % 2 == 1 and oid == R.INTERVAL and start != R.TIMETZ)) return error.UnsupportedStatement;
                        position += 1;
                    }
                },
                .collation_for => if (typeOf(self.node(n.b)) == R.UNKNOWN) return error.UnsupportedStatement,
                else => {},
            }
            n.integer = if (kind == .substring and count == 2 and typeOf(self.node(self.node(n.b).next)) == R.TEXT) 0 else syntax_call;
            try setType(n, plan.result, -1);
            return true;
        }

        /// A FROM item's call that is not a plain function call: a value
        /// function, one with a syntax of its own, COALESCE / NULLIF /
        /// GREATEST / LEAST, or a CAST.
        fn syntaxCall(self: *const Self, id: u16) bool {
            const n = self.node(id);
            return switch (n.kind) {
                .coalesce, .nullif, .cast => true,
                .function => n.func == .greatest or n.func == .least or self.valueFunction(n) != null or self.syntaxKind(n) != null,
                else => false,
            };
        }

        /// looks_like_function: func_expr_windowless accepts its text.
        fn looksLikeFunction(self: *const Self, id: u16) bool {
            const n = self.node(id);
            if (n.collate_clause) return false;
            return switch (n.kind) {
                .coalesce, .nullif => true,
                .function => switch (n.func) {
                    .greatest, .least => true,
                    .none, .current_database, .current_schema, .current_user, .session_user, .system_user, .pg_collation_for, .btrim, .ltrim, .rtrim, .strpos => n.window == none,
                    else => false,
                },
                else => false,
            };
        }

        /// transformWindowFuncCall: a window function or an aggregate over
        /// an inline window (no WINDOW clause name), its FILTER, the
        /// window's keys and its frame offsets (transformFrameOffset: ROWS
        /// and GROUPS take bigint, RANGE the in_range type of its one
        /// ORDER BY key: an untyped offset of a date/time key is an
        /// interval).
        fn windowFunction(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            if (n.kind != .function or n.func != .none or n.distinct or n.window >= self.pool.window_len) return error.UnsupportedStatement;
            const spec = &self.pool.windows[n.window];
            if (spec.direct or spec.base != null or spec.definition != null) return error.UnsupportedStatement;
            const name = self.ident(n.name);
            if (n.qualifier.len != 0 and !types.same(self.ident(n.qualifier).slice(), "pg_catalog")) return error.UnsupportedStatement;
            const window = n.window;
            const filter = n.c;
            const arg_count = blk: {
                var count: usize = 0;
                var item = n.b;
                while (item != none) : (item = self.node(item).next) count += 1;
                break :blk count;
            };
            const ranking = [_][]const u8{ "row_number", "rank", "dense_rank", "percent_rank", "cume_dist" };
            var handled = false;
            for (ranking) |candidate| if (types.same(name.slice(), candidate)) {
                if (arg_count != 0 or n.star) return error.UnsupportedStatement;
                try setType(n, if (candidate[0] == 'p' or candidate[0] == 'c') R.FLOAT8 else R.INT8, -1);
                handled = true;
            };
            if (!handled and (types.same(name.slice(), "lag") or types.same(name.slice(), "lead") or types.same(name.slice(), "first_value") or
                types.same(name.slice(), "last_value") or types.same(name.slice(), "nth_value") or types.same(name.slice(), "ntile")))
            {
                if (n.star or arg_count == 0) return error.UnsupportedStatement;
                const ntile = types.same(name.slice(), "ntile");
                const nth = types.same(name.slice(), "nth_value");
                const shifts = name.slice()[0] == 'l' and name.slice().len <= 4;
                const most: usize = if (ntile) 1 else if (nth) 2 else if (shifts) 3 else 1;
                if (arg_count > most or (nth and arg_count != 2)) return error.UnsupportedStatement;
                try self.expr(scope, n.b);
                if (ntile) {
                    try self.coerce(&n.b, R.INT4, -1);
                    try setType(n, R.INT4, -1);
                } else {
                    const value = self.node(n.b);
                    if (typeOf(value) == R.UNKNOWN) return error.UnsupportedStatement;
                    var slot: *u16 = &value.next;
                    var position: usize = 1;
                    while (slot.* != none) : (position += 1) {
                        try self.expr(scope, slot.*);
                        // lag / lead's offset is integer, the default the
                        // value's type (nth_value's n integer).
                        try self.coerce(slot, if (position == 1) R.INT4 else typeOf(self.node(n.b)), -1);
                        slot = &self.node(slot.*).next;
                    }
                    try setType(n, typeOf(self.node(n.b)), typmodOf(self.node(n.b)));
                }
                handled = true;
            }
            if (!handled) {
                // An aggregate as a window function.
                n.window = none;
                n.c = none;
                defer {
                    self.node(id).window = window;
                    self.node(id).c = filter;
                }
                try self.function(scope, id);
                if (self.node(id).integer != 2 and self.node(id).integer != user_call) return error.UnsupportedStatement;
            }
            if (filter != none) {
                if (handled) return error.UnsupportedStatement;
                try self.expr(scope, filter);
                try self.coerceBool(&self.node(id).c);
            }
            for (self.pool.partitionOf(spec)) |key| try self.expr(scope, key);
            const order = self.pool.orderOf(spec);
            for (self.pool.orderMut(spec)) |*key| {
                self.writtenKey(key);
                try self.expr(scope, key.expr);
            }
            if (!spec.framed) return;
            for ([_]*Ast.FrameBound{ &spec.start, &spec.end }) |bound| {
                if (bound.offset == none) continue;
                try self.expr(scope, bound.offset);
                const offset = typeOf(self.node(bound.offset));
                const target: u32 = switch (spec.frame) {
                    .rows, .groups => R.INT8,
                    .range => blk: {
                        if (order.len != 1) return error.UnsupportedStatement;
                        const key = typeOf(self.node(order[0].expr));
                        if (offset != R.UNKNOWN) break :blk offset;
                        break :blk switch (key) {
                            R.DATE, R.TIMESTAMP, R.TIMESTAMPTZ, R.TIME, R.TIMETZ => R.INTERVAL,
                            else => key,
                        };
                    },
                    else => return error.UnsupportedStatement,
                };
                try self.coerce(&bound.offset, target, -1);
            }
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
            if (self.syntaxKind(n)) |kind| {
                _ = try self.syntaxFunction(scope, id, kind);
                return;
            }
            if (self.lostCall(n)) return setType(n, R.TEXT, -1);
            if (n.func == .json_constructor) return self.jsonConstructor(scope, id);
            if (n.func == .is_json) return self.jsonIsPredicate(scope, id);
            if (documentTest(n)) {
                if (n.b == none or self.node(n.b).next != none) return error.UnsupportedStatement;
                try self.expr(scope, n.b);
                try self.coerce(&n.b, R.XML, -1);
                return setType(n, R.BOOL, -1);
            }
            if (self.jsonAggregateKind(n)) |object| return self.jsonAggregate(scope, id, object);
            if (self.merge_returning and n.func == .none and n.qualifier.len == 0 and n.b == none and types.same(self.ident(n.name).slice(), "merge_action")) {
                // MergeSupportFunc.
                n.integer = merge_support;
                return setType(n, R.TEXT, -1);
            }
            switch (n.func) {
                .none => if (n.qualifier.len == 0 and !n.name.quoted and !n.star and !n.distinct and n.c == none and n.window == none and
                    types.same(self.ident(n.name).slice(), "xmlconcat"))
                {
                    // transformXmlExpr's IS_XMLCONCAT: the arguments as xml.
                    n.func = .xmlconcat;
                    return self.xmlExpr(scope, id);
                } else if (n.b != none and n.qualifier.len == 0 and !n.name.quoted and !n.star and !n.distinct and n.c == none and n.window == none and
                    types.same(self.ident(n.name).slice(), "grouping"))
                {
                    // GroupingFunc.
                    n.func = .grouping;
                    return self.function(scope, id);
                },
                .grouping => {
                    var item = n.b;
                    while (item != none) : (item = self.node(item).next) try self.expr(scope, item);
                    return setType(n, R.INT4, -1);
                },
                .greatest, .least => return self.commonArgs(scope, id, n.b),
                // transformContainerSubscripts over an array: int4
                // subscripts, the element type (a slice: the array type).
                .array_subscript => {
                    try self.expr(scope, n.b);
                    const base = self.node(n.b);
                    const array = typeOf(base);
                    const element = R.arrayElement(array) orelse return error.UnsupportedStatement;
                    const layout = subscriptLayout(n.integer);
                    var bounds: usize = 0;
                    for (layout.flags[0..layout.count]) |flag| bounds += @as(usize, @intFromBool(flag & subscript_lower != 0)) + @intFromBool(flag & subscript_upper != 0);
                    var slot: *u16 = &base.next;
                    var seen: usize = 0;
                    while (slot.* != none) : (seen += 1) {
                        try self.expr(scope, slot.*);
                        try self.coerce(slot, R.INT4, -1);
                        slot = &self.node(slot.*).next;
                    }
                    if (seen != bounds or layout.count == 0) return error.UnsupportedStatement;
                    return if (layout.slice) setType(n, array, typmodOf(base)) else setType(n, element, typmodOf(base));
                },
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
                    if (n.integer & ast.regex_any_flag != 0) return error.UnsupportedStatement;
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
                .json_query_function => return self.jsonFunction(scope, id),
                .xmlelement, .xmlforest, .xmlpi, .xmlroot, .xmlparse, .xmlserialize => return self.xmlExpr(scope, id),
                else => return error.UnsupportedStatement,
            }
            if (self.keywordsCall(n)) return setType(n, R.RECORD, -1);
            // transformAggregateCall: DISTINCT, ORDER BY, WITHIN GROUP and
            // FILTER belong to aggregates only.
            const modified = n.distinct or n.c != none or n.order != none;
            const name = self.ident(n.name);
            const user_schema = n.qualifier.len != 0 and !types.same(self.ident(n.qualifier).slice(), "pg_catalog");
            if (n.c != none) {
                try self.expr(scope, n.c);
                try self.coerceBool(&n.c);
            }
            if (n.order != none) for (self.pool.orderMut(&self.pool.windows[n.order])) |*key| {
                self.writtenKey(key);
                try self.expr(scope, key.expr);
                if (typeOf(self.node(key.expr)) == R.UNKNOWN and !n.within_group) try self.coerce(&key.expr, R.TEXT, -1);
            };
            if (n.star) {
                if (user_schema) return error.UnsupportedStatement;
                if (!types.same(name.slice(), "count")) return error.UnsupportedStatement;
                n.integer = 2;
                return setType(n, R.INT8, -1);
            }
            var inputs: [R.max_arguments]u32 = undefined;
            var count: usize = 0;
            var item = n.b;
            var named = false;
            while (item != none) : (item = self.node(item).next) {
                const argument = self.node(item);
                if (argument.kind == .named_argument) {
                    // NamedArgExpr: typed as its argument.
                    named = true;
                    try self.expr(scope, argument.a);
                    try setType(argument, typeOf(self.node(argument.a)), typmodOf(self.node(argument.a)));
                } else try self.expr(scope, item);
                if (count == inputs.len) return error.UnsupportedStatement;
                inputs[count] = typeOf(argument);
                count += 1;
            }
            if (n.within_group) {
                if (user_schema or named or n.distinct) return error.UnsupportedStatement;
                return self.orderedSetCall(id, name.slice(), count);
            }
            const chosen = (if (user_schema or named) null else R.function(name.slice(), inputs[0..count])) orelse return self.userCall(id, modified);
            if (modified and !chosen.aggregate) return error.UnsupportedStatement;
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

        /// Takes the COLLATE "C" the parser gives a `USING ~<~` key off it:
        /// the text prints the key as written, with its operator.
        fn writtenKey(self: *Self, key: *Ast.OrderKey) void {
            if (key.using <= Ast.written_operators) return;
            const n = self.node(key.expr);
            n.collate_clause = false;
            n.collation_state = .none;
            n.collation = 0;
        }

        /// ParseFuncOrColumn's ordered-set and hypothetical-set
        /// aggregates, arguments and keys analyzed: percentile_disc and
        /// mode return their key's type, percentile_cont float8 (or
        /// interval); a hypothetical-set aggregate's direct arguments and
        /// keys take a common type pair by pair (unify_hypothetical_args).
        fn orderedSetCall(self: *Self, id: u16, name: []const u8, count: usize) Error!void {
            const n = self.node(id);
            const keys = self.pool.orderMut(&self.pool.windows[n.order]);
            n.integer = 2;
            if (types.same(name, "mode")) {
                if (count != 0 or keys.len != 1) return error.UnsupportedStatement;
                const key = self.node(keys[0].expr);
                return setType(n, typeOf(key), typmodOf(key));
            }
            const continuous = types.same(name, "percentile_cont");
            if (continuous or types.same(name, "percentile_disc")) {
                if (count != 1 or keys.len != 1) return error.UnsupportedStatement;
                const several = R.category(typeOf(self.node(n.b))) == 'A';
                const fraction = if (several) R.arrayOf(R.FLOAT8) orelse return error.UnsupportedStatement else R.FLOAT8;
                try self.coerce(&n.b, fraction, -1);
                if (continuous and typeOf(self.node(keys[0].expr)) != R.INTERVAL) try self.coerce(&keys[0].expr, R.FLOAT8, -1);
                const result = typeOf(self.node(keys[0].expr));
                return setType(n, if (several) R.arrayOf(result) orelse return error.UnsupportedStatement else result, -1);
            }
            const bigint = types.same(name, "rank") or types.same(name, "dense_rank");
            if (!bigint and !types.same(name, "percent_rank") and !types.same(name, "cume_dist")) return error.UnsupportedStatement;
            if (count != keys.len) return error.UnsupportedStatement;
            var slot: *u16 = &n.b;
            for (keys) |*key| {
                const common = R.commonType(&.{ typeOf(self.node(slot.*)), typeOf(self.node(key.expr)) }) orelse return error.UnsupportedStatement;
                try self.coerce(slot, common, -1);
                try self.coerce(&key.expr, common, -1);
                slot = &self.node(slot.*).next;
            }
            try setType(n, if (bigint) R.INT8 else R.FLOAT8, -1);
        }

        /// A call of a user function in an expression, its arguments
        /// analyzed: they coerce to the declared types, and the printer
        /// writes its schema where the search path does not find it.
        fn userCall(self: *Self, id: u16, modified: bool) Error!void {
            const n = self.node(id);
            if (n.func != .none or n.window != none) return error.UnsupportedStatement;
            var called: FromFunction = .{};
            try self.userFunction(id, &called);
            if ((called.kind != .scalar and called.kind != .rowtype) or called.oid == 0 or (modified and !called.aggregate)) return error.UnsupportedStatement;
            var slot: *u16 = &n.b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                const declared = called.args[position];
                const argument = self.node(slot.*);
                if (declared == 0) {
                    if (typeOf(argument) == R.UNKNOWN) return error.UnsupportedStatement;
                } else if (argument.kind == .named_argument) {
                    try self.coerce(&argument.a, declared, -1);
                    try setType(argument, declared, typmodOf(self.node(argument.a)));
                } else try self.coerce(slot, declared, -1);
                slot = &self.node(slot.*).next;
            }
            n.integer = user_call;
            try setType(n, called.oid, called.typmod);
        }

        /// Marks a function node userCall analyzed (`integer`).
        const user_call = 3;
        /// merge_action() in a MERGE's RETURNING list.
        const merge_support = 5;

        /// Analyzes a WITH list's queries under `scope` (transformWithClause);
        /// whether one adds SEARCH / CYCLE columns.
        fn withQueries(self: *Self, block: *const Ast.Select, scope: *const Scope) Error!bool {
            var marked = false;
            for (block.ctes[0..block.cte_count]) |*cte| {
                if (cte.dml != .none) try self.dmlQuery(@constCast(cte), scope) else try self.query(cte.query, scope, true);
                if (cte.search.present or cte.cycle.present) {
                    // The added SEARCH / CYCLE columns are not among the
                    // body's targets: a star over the CTE stays outside.
                    marked = true;
                    if (cte.cycle.present and (cte.cycle.mark_value != none) != (cte.cycle.mark_default != none)) return error.UnsupportedStatement;
                    if (cte.cycle.mark_value != none) {
                        // transformCycleClause: both values to their common type.
                        const value: *u16 = @constCast(&cte.cycle.mark_value);
                        const default: *u16 = @constCast(&cte.cycle.mark_default);
                        try self.expr(scope, value.*);
                        try self.expr(scope, default.*);
                        var inputs = [_]u32{ typeOf(self.node(value.*)), typeOf(self.node(default.*)) };
                        const common = R.commonType(&inputs) orelse return error.UnsupportedStatement;
                        try self.coerce(value, common, -1);
                        try self.coerce(default, common, -1);
                    }
                }
            }
            return marked;
        }

        /// A data-modifying WITH query: its statement, and as its block
        /// that of its RETURNING list.
        fn dmlQuery(self: *Self, cte: *Ast.Cte, scope: *const Scope) Error!void {
            if (self.dml_count == max_dml) return error.UnsupportedStatement;
            const d = &self.dmls[self.dml_count];
            self.dml_count += 1;
            const statement = P.parseNestedStatement(self.source, cte.dml_start, self.pool) catch return error.UnsupportedStatement;
            d.* = try self.dmlOf(&statement);
            d.start = cte.dml_start;
            try self.dmlAnalysis(d, scope, true, null);
            cte.query = d.output;
        }

        /// The FROM items' subqueries and functions.
        fn fromQueries(self: *Self, block: *const Ast.Select, scope: *const Scope) Error!void {
            for (block.items[0..block.item_count]) |*item| {
                if (item.query != none) try self.query(item.query, scope, !reachesLevel(item));
                if (item.function != none) try self.fromFunction(@constCast(item), scope);
            }
        }

        /// The joins' ON conditions and TABLESAMPLE's arguments.
        fn fromConditions(self: *Self, block: *const Ast.Select, scope: *const Scope) Error!void {
            for (block.items[0..block.item_count]) |*item| {
                if (item.on == none) continue;
                try self.expr(scope, item.on);
                try self.coerceBool(@constCast(&item.on));
            }
            // transformRangeTableSample: the percentage to real, the
            // REPEATABLE seed to double precision (implicit casts).
            for (block.items[0..block.item_count]) |*item| {
                if (item.sample_method == 0 or item.sample_percent == none) continue;
                const call = self.node(item.sample_percent);
                if (call.b == none or self.node(call.b).next != none) return error.UnsupportedStatement;
                try self.expr(scope, call.b);
                try self.coerce(&call.b, R.FLOAT4, -1);
                if (item.sample_seed != none) {
                    try self.expr(scope, item.sample_seed);
                    try self.coerce(@constCast(&item.sample_seed), R.FLOAT8, -1);
                }
            }
        }

        /// Analyzes query block `index` under `parent` (transformSelectStmt);
        /// `sealed`: the parent level's columns are out of reach (a FROM
        /// subquery or CTE body).
        fn query(self: *Self, index: u16, parent: ?*const Scope, sealed: bool) Error!void {
            const block = &self.pool.queries[index];
            if (block.lock.strength != .none and (block.set_op != .none or block.values != none or (block.lock.name_count != 0 and block.lock.all_strength != .none)))
                return error.UnsupportedStatement;
            if (block.window_defs != none or block.distinct_on_count != 0 or
                ((block.grouping_sets != none or block.rollup) and block.grouping_tree == none))
                return error.UnsupportedStatement;
            // Count expressions are analyzed below for a plain SELECT only.
            if ((block.limit_expr != none or block.offset_expr != none) and (block.set_op != .none or block.values != none))
                return error.UnsupportedStatement;
            var scope: Scope = .{};
            try self.blockScope(block, parent, sealed, &scope);
            const marked = block.cte_count != 0 and try self.withQueries(block, &scope);
            if (marked) for (block.targets[0..@min(block.count, block.targets.len)]) |*target| if (target.star) return error.UnsupportedStatement;
            if (block.set_op != .none) return self.setOperation(index, &scope);
            if (block.values != none and block.set_op == .none) return self.valuesBlock(index, &scope);
            try self.fromQueries(block, &scope);
            // Scope again: subquery columns are typed now.
            try self.blockScope(block, parent, sealed, &scope);
            try self.expandStars(index, &scope);
            try self.fromConditions(block, &scope);
            for (block.targets[0..block.count]) |*target| {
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
            for (block.order[0..block.order_count]) |*key| {
                self.writtenKey(key);
                try self.sortKey(block, &scope, &key.expr);
            }
            // transformLimitClause: the counts to bigint (implicit casts).
            for ([_]*u16{ @constCast(&block.offset_expr), @constCast(&block.limit_expr) }) |count| {
                if (count.* == none) continue;
                try self.expr(&scope, count.*);
                try self.coerce(count, R.INT8, -1);
            }
        }

        /// transformRangeFunction: a FROM item's calls, their arguments
        /// analyzed and coerced to the function's input types (a
        /// built-in's as func_select_candidate picks); arguments reading
        /// this level's items make it LATERAL.
        fn fromFunction(self: *Self, item: *Ast.FromItem, scope: *const Scope) Error!void {
            if (self.node(item.function).kind == .function and self.node(item.function).func == .json_table) return self.jsonTableAnalysis(item, scope);
            if (self.node(item.function).kind == .function and self.node(item.function).func == .xmltable) return self.xmlTableAnalysis(item, scope);
            const refs = self.level_refs;
            var call = item.function;
            while (call != none) : (call = self.node(call).next) {
                const n = self.node(call);
                if (self.syntaxCall(call)) {
                    try self.expr(scope, call);
                    if (typeOf(self.node(call)) == R.UNKNOWN) return error.UnsupportedStatement;
                    continue;
                }
                if (n.kind != .function or n.func != .none or n.distinct or n.star or n.c != none or n.window != none or n.order != none or n.within_group) return error.UnsupportedStatement;
                var arg = n.b;
                var count: usize = 0;
                while (arg != none) : (arg = self.node(arg).next) {
                    if (self.node(arg).kind == .named_argument) return error.UnsupportedStatement;
                    try self.expr(scope, arg);
                    count += 1;
                }
                if (self.builtinCall(call, "unnest")) {
                    if (count == 0) return error.UnsupportedStatement;
                    arg = n.b;
                    while (arg != none) : (arg = self.node(arg).next) {
                        if (R.arrayElement(typeOf(self.node(arg))) == null) return error.UnsupportedStatement;
                    }
                } else if (self.builtinCall(call, "generate_series")) {
                    try self.seriesArguments(n, count);
                } else {
                    var result: FromFunction = .{};
                    try self.userFunction(call, &result);
                    if (result.arg_count != count) return error.UnsupportedStatement;
                    var slot: *u16 = &n.b;
                    var position: usize = 0;
                    while (slot.* != none) : (position += 1) {
                        if (result.args[position] != 0) try self.coerce(slot, result.args[position], -1);
                        slot = &self.node(slot.*).next;
                    }
                }
            }
            if (self.level_refs != refs) item.lateral = true;
        }

        /// transformXmlExpr / transformXmlSerialize: XMLCONCAT's and
        /// XMLROOT's xml argument as xml, XMLPI's and XMLPARSE's as text,
        /// XMLROOT's version as text, XMLELEMENT's content and the named
        /// arguments as they are; XMLSERIALIZE is text (its argument xml)
        /// coerced to the target type.
        fn xmlExpr(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            var slot: *u16 = &n.b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                const arg = self.node(slot.*);
                if (arg.kind == .function and arg.func == .xml_name) {} else if (arg.kind == .function and arg.func == .xml_attribute) {
                    try self.expr(scope, arg.b);
                    // The name of an attribute without AS: its column's.
                    if (arg.name.len == 0 and self.node(arg.b).kind != .column) return error.UnsupportedStatement;
                } else {
                    try self.expr(scope, slot.*);
                    const target: u32 = switch (n.func) {
                        .xmlconcat, .xmlserialize => R.XML,
                        .xmlroot => if (position == 0) R.XML else R.TEXT,
                        .xmlpi, .xmlparse => R.TEXT,
                        else => 0,
                    };
                    if (target != 0) {
                        const source = typeOf(self.node(slot.*));
                        if (source != target and source != R.UNKNOWN) return error.UnsupportedStatement;
                        try self.coerce(slot, target, -1);
                    }
                }
                slot = &self.node(slot.*).next;
            }
            if (n.func != .xmlserialize) return setType(n, R.XML, -1);
            // The XmlExpr is text; a coercion to the target type above it
            // (an implicit cast, shown at the top of a target).
            const target = try castTarget(n);
            const typmod = castTypmod(n);
            try setType(n, R.TEXT, -1);
            if (target == R.TEXT and typmod < 0) return;
            const inner = try self.pool.add(n.*);
            self.node(inner).next = none;
            // The XmlExpr's own `AS type` keeps the written typmod (text
            // ignores one).
            self.node(inner).typmod = typmod;
            const next = n.next;
            const relabel = R.castMethod(R.TEXT, target) != .function;
            n.* = .{ .kind = .cast, .a = inner, .distinct = true, .symmetric = relabel, .next = next };
            try setType(n, target, typmod);
            n.cast_type = n.ty;
            n.typmod = typmod;
        }

        /// A JsonValueExpr's `value FORMAT JSON [ENCODING UTF8]` (the
        /// parser's json cast with bit 0 set, bit 1 ENCODING).
        fn jsonFormatWrapper(n: *const ast.Node) bool {
            return n.kind == .cast and n.cast_type == .json and !n.domain_cast and n.integer & 1 != 0 and n.a != none;
        }

        /// JSON_OBJECTAGG (true) / JSON_ARRAYAGG (false) call, or null.
        fn jsonAggregateKind(self: *const Self, n: *const ast.Node) ?bool {
            if (n.kind != .function or n.func != .none or n.qualifier.len != 0 or n.name.quoted) return null;
            const name = self.ident(n.name);
            if (types.same(name.slice(), "json_objectagg")) return true;
            if (types.same(name.slice(), "json_arrayagg")) return false;
            return null;
        }

        /// transformJsonValueExpr: an unknown literal is text (a string
        /// type's implicit cast to text is left outside the subset).
        fn jsonValueArg(self: *Self, scope: *const Scope, slot: *u16) Error!void {
            const n = self.node(slot.*);
            const value_slot: *u16 = if (jsonFormatWrapper(n)) &n.a else slot;
            try self.expr(scope, value_slot.*);
            switch (typeOf(self.node(value_slot.*))) {
                R.UNKNOWN => try self.coerce(value_slot, R.TEXT, -1),
                R.VARCHAR, R.BPCHAR, R.NAME => return error.UnsupportedStatement,
                else => {},
            }
            if (value_slot != slot) {
                const inner = self.node(n.a);
                try setType(n, typeOf(inner), typmodOf(inner));
            }
        }

        /// transformJsonObjectConstructor / transformJsonArrayConstructor:
        /// JSON_OBJECT keys as they are, values (and JSON_ARRAY's
        /// elements) as JsonValueExprs; the result is the RETURNING type
        /// (json, or jsonb when an argument is jsonb:
        /// transformJsonConstructorOutput).
        fn jsonConstructor(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            const form = n.integer & 3;
            // JSON_SCALAR / JSON_SERIALIZE / JSON(), a RETURNING domain or
            // an unrecorded RETURNING format stay outside.
            if (form > 1 or n.integer & (16 | 128 | 256) != 0 or n.star) return error.UnsupportedStatement;
            var have_jsonb = false;
            var slot: *u16 = &n.b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                if (form == 0 and position % 2 == 0) try self.expr(scope, slot.*) else try self.jsonValueArg(scope, slot);
                if (typeOf(self.node(slot.*)) == R.JSONB) have_jsonb = true;
                slot = &self.node(slot.*).next;
            }
            if (form == 0 and position % 2 != 0) return error.UnsupportedStatement;
            var oid: u32 = if (have_jsonb) R.JSONB else R.JSON;
            var typmod: i32 = -1;
            if (n.integer & 512 != 0) {
                oid = try castTarget(n);
                typmod = castTypmod(n);
            }
            // RETURNING bytea FORMAT JSON without ENCODING is not recorded.
            if (oid == R.BYTEA and n.integer & 1024 == 0) return error.UnsupportedStatement;
            return setType(n, oid, typmod);
        }

        /// transformJsonIsPredicate: the operand as text when unknown
        /// (transformJsonParseArg); IS NOT JSON is NOT (... IS JSON).
        fn jsonIsPredicate(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            if (n.b == none or self.node(n.b).next != none) return error.UnsupportedStatement;
            try self.expr(scope, n.b);
            switch (typeOf(self.node(n.b))) {
                R.UNKNOWN => try self.coerce(&n.b, R.TEXT, -1),
                R.TEXT, R.JSON, R.JSONB, R.BYTEA => {},
                else => return error.UnsupportedStatement,
            }
            try setType(n, R.BOOL, -1);
            if (n.integer & 8 == 0) return;
            var positive = n.*;
            positive.integer &= ~@as(i64, 8);
            positive.next = none;
            const inner = try self.pool.add(positive);
            const next = n.next;
            n.* = .{ .kind = .not_op, .a = inner, .next = next };
            try setType(n, R.BOOL, -1);
        }

        /// transformJsonObjectAgg / transformJsonArrayAgg: the key as it
        /// is, the value a JsonValueExpr, FILTER boolean; the result is the
        /// RETURNING type (json by default).
        fn jsonAggregate(self: *Self, scope: *const Scope, id: u16, object: bool) Error!void {
            const n = self.node(id);
            if (n.distinct or n.star or n.within_group or n.order != none or n.window != none or n.b == none) return error.UnsupportedStatement;
            if (object) {
                try self.expr(scope, n.b);
                const value: *u16 = &self.node(n.b).next;
                if (value.* == none) return error.UnsupportedStatement;
                try self.jsonValueArg(scope, value);
                if (self.node(value.*).next != none) return error.UnsupportedStatement;
            } else {
                try self.jsonValueArg(scope, &n.b);
                if (self.node(n.b).next != none) return error.UnsupportedStatement;
            }
            if (n.c != none) {
                try self.expr(scope, n.c);
                try self.coerceBool(&n.c);
            }
            const oid: u32 = if (n.integer & 4 != 0) R.JSONB else if (n.integer & 8 != 0) try castTarget(n) else R.JSON;
            const typmod: i32 = if (n.integer & 8 != 0) castTypmod(n) else -1;
            return setType(n, oid, typmod);
        }

        /// transformJsonFuncExpr (JSON_EXISTS / JSON_VALUE / JSON_QUERY):
        /// the context item (jsonb; an unknown literal taken as jsonb), the
        /// path (a string constant), the PASSING values and the DEFAULT
        /// behaviors of the RETURNING type, which the call returns.
        fn jsonFunction(self: *Self, scope: *const Scope, id: u16) Error!void {
            const n = self.node(id);
            try self.expr(scope, n.a);
            switch (typeOf(self.node(n.a))) {
                R.JSONB => {},
                R.UNKNOWN => try self.coerce(&n.a, R.JSONB, -1),
                else => return error.UnsupportedStatement,
            }
            const column = self.node(n.c);
            if (column.a == none or self.node(column.a).kind != .text_literal) return error.UnsupportedStatement;
            var item = n.b;
            while (item != none) : (item = self.node(item).next) {
                const passing = self.node(item);
                if (passing.func != .json_table_passing) return error.UnsupportedStatement;
                try self.expr(scope, passing.b);
                if (typeOf(self.node(passing.b)) == R.UNKNOWN) try self.coerce(&passing.b, R.TEXT, -1);
            }
            const returning = try self.jsonColumnType(column);
            try self.jsonBehaviorDefault(scope, &column.b, returning.oid);
            try self.jsonBehaviorDefault(scope, &column.c, returning.oid);
            return setType(n, returning.oid, returning.typmod);
        }

        /// transformRangeTableFunc (XMLTABLE): the row expression and the
        /// PATHs as text, the document as xml, DEFAULTs as the column's
        /// type, namespace URIs as text (unknown literals take the type);
        /// reading this level's items makes the entry LATERAL.
        fn xmlTableAnalysis(self: *Self, item: *Ast.FromItem, scope: *const Scope) Error!void {
            const refs = self.level_refs;
            const table = self.node(item.function);
            try self.xmlOperand(scope, &table.c, R.TEXT);
            try self.xmlOperand(scope, &table.a, R.XML);
            var entry = table.b;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                switch (n.func) {
                    .xmltable_namespace => try self.xmlOperand(scope, &n.b, R.TEXT),
                    .xmltable_column => {
                        if (n.a != none) try self.xmlOperand(scope, &n.a, R.TEXT);
                        if (n.b != none) {
                            const column_type = try self.jsonColumnType(n);
                            try self.jsonBehaviorDefault(scope, &n.b, column_type.oid);
                        }
                    },
                    else => return error.UnsupportedStatement,
                }
            }
            if (self.level_refs != refs) item.lateral = true;
        }

        /// coerce_to_specific_type: the expression of `target` (an unknown
        /// literal taken as one; others stay outside).
        fn xmlOperand(self: *Self, scope: *const Scope, slot: *u16, target: u32) Error!void {
            try self.expr(scope, slot.*);
            const source = typeOf(self.node(slot.*));
            if (source == target) return;
            if (source != R.UNKNOWN) return error.UnsupportedStatement;
            try self.coerce(slot, target, -1);
        }

        /// transformJsonTable's expressions: the context item (an unknown
        /// literal as text), the PASSING values and the columns' DEFAULT
        /// behaviors (an unknown literal as the column's type); one
        /// reading this level's items makes the entry LATERAL.
        fn jsonTableAnalysis(self: *Self, item: *Ast.FromItem, scope: *const Scope) Error!void {
            const refs = self.level_refs;
            const table = self.node(item.function);
            try self.expr(scope, table.a);
            switch (typeOf(self.node(table.a))) {
                R.UNKNOWN => try self.coerce(&table.a, R.TEXT, -1),
                R.JSONB, R.JSON, R.TEXT, R.VARCHAR, R.BPCHAR, R.NAME => {},
                else => return error.UnsupportedStatement,
            }
            if (self.node(table.c).kind != .text_literal) return error.UnsupportedStatement;
            try self.jsonTableLevel(table.b, scope);
            if (self.level_refs != refs) item.lateral = true;
        }

        fn jsonTableLevel(self: *Self, first: u16, scope: *const Scope) Error!void {
            var entry = first;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                switch (n.func) {
                    .json_table_path_name => {},
                    .json_table_passing => {
                        try self.expr(scope, n.b);
                        if (typeOf(self.node(n.b)) == R.UNKNOWN) try self.coerce(&n.b, R.TEXT, -1);
                    },
                    .json_table_nested => {
                        if (self.node(n.c).kind != .text_literal) return error.UnsupportedStatement;
                        try self.jsonTableLevel(n.b, scope);
                    },
                    .json_table_column => {
                        if (n.a != none and self.node(n.a).kind != .text_literal) return error.UnsupportedStatement;
                        const column_type = try self.jsonColumnType(n);
                        try self.jsonBehaviorDefault(scope, &n.b, column_type.oid);
                        try self.jsonBehaviorDefault(scope, &n.c, column_type.oid);
                    },
                    else => return error.UnsupportedStatement,
                }
            }
        }

        /// transformJsonBehavior's DEFAULT expression: of the target type,
        /// or an unknown literal taken as one (a Const of the type).
        fn jsonBehaviorDefault(self: *Self, scope: *const Scope, slot: *u16, target: u32) Error!void {
            if (slot.* == none) return;
            try self.expr(scope, slot.*);
            const source = typeOf(self.node(slot.*));
            if (source == target) return;
            if (source != R.UNKNOWN) return error.UnsupportedStatement;
            try self.coerce(slot, target, -1);
        }

        /// generate_series' candidates: (int4 | int8 | numeric) with an
        /// optional step of the same type, or timestamp / timestamptz
        /// with an interval step.
        fn seriesArguments(self: *Self, n: *ast.Node, count: usize) Error!void {
            if (count != 2 and count != 3) return error.UnsupportedStatement;
            const first = n.b;
            const second = self.node(first).next;
            const step = self.node(second).next;
            const a = typeOf(self.node(first));
            const b = typeOf(self.node(second));
            const time = a == R.TIMESTAMP or a == R.TIMESTAMPTZ or b == R.TIMESTAMP or b == R.TIMESTAMPTZ;
            var target: u32 = undefined;
            if (time) {
                if (step == none) return error.UnsupportedStatement;
                const plain = (a == R.TIMESTAMP or a == R.UNKNOWN) and (b == R.TIMESTAMP or b == R.UNKNOWN);
                target = if (plain) R.TIMESTAMP else R.TIMESTAMPTZ;
                try self.coerce(&self.node(second).next, R.INTERVAL, -1);
            } else {
                const inputs = [_]u32{ a, b, if (step != none) typeOf(self.node(step)) else a };
                const common = R.commonType(&inputs) orelse return error.UnsupportedStatement;
                target = switch (common) {
                    R.INT2, R.INT4 => R.INT4,
                    R.INT8, R.NUMERIC => common,
                    else => return error.UnsupportedStatement,
                };
                if (step != none) try self.coerce(&self.node(second).next, target, -1);
            }
            try self.coerce(&n.b, target, -1);
            try self.coerce(&self.node(n.b).next, target, -1);
        }

        /// ExpandColumnRefStar: `*` and `name.*` in the select list become
        /// one column per column of the FROM list operands (of the named
        /// entry), bound here; their names are kept aside.
        fn expandStars(self: *Self, index: u16, scope: *const Scope) Error!void {
            const block = &self.pool.queries[index];
            var any = false;
            for (block.targets[0..block.count]) |*target| any = any or target.star;
            if (!any) return;
            const old = block.targets[0..block.count];
            // A view's lone star keeps the width it had at CREATE VIEW
            // (PostgreSQL stores the expanded list): columns added to its
            // relations since are not the view's.
            var stars: usize = 0;
            for (old) |target| stars += @intFromBool(target.star);
            var star_room: usize = std.math.maxInt(usize);
            if (index == self.view_root and stars == 1) if (self.view_names) |names| {
                star_room = names.count -| (old.len - 1);
            };
            var emitted: usize = 0;
            block.targets = &.{};
            block.target_room = 0;
            block.count = 0;
            for (old) |target| {
                if (!target.star) {
                    try self.pool.pushTarget(block, target);
                    continue;
                }
                const qualifier = if (target.expr != none and self.node(target.expr).qualifier.len != 0) self.ident(self.node(target.expr).qualifier) else null;
                var matched = false;
                for (scope.rtes[0..scope.count], 0..) |*rte, at| {
                    var limit = rte.width;
                    if (qualifier) |name| {
                        if (rte.rel_visible and types.same(rte.refname.slice(), name.slice())) {} else if (rte.kind == .join and rte.using_alias.len != 0 and types.same(rte.using_alias.slice(), name.slice())) {
                            limit = try self.usingCount(scope, @intCast(at));
                        } else continue;
                    } else if (!rte.cols_visible) continue;
                    matched = true;
                    for (0..limit) |column| {
                        if (self.expanded_len == max_expanded) return error.StatementTooComplex;
                        var scratch: Name = .{};
                        const info = try self.columnOf(scope, @intCast(at), column, &scratch);
                        if (emitted == star_room) break;
                        emitted += 1;
                        self.expanded[self.expanded_len] = .{};
                        const length = @min(info.name.len, config.name_bytes);
                        @memcpy(self.expanded[self.expanded_len].name.bytes[0..length], info.name[0..length]);
                        self.expanded[self.expanded_len].name.len = length;
                        const id = try self.pool.add(.{ .kind = .column, .relation = @intCast(at), .column = @intCast(column), .integer = @intCast(self.expanded_len) });
                        self.expanded_len += 1;
                        try setType(self.node(id), info.oid, info.typmod);
                        try self.pool.pushTarget(block, .{ .expr = id });
                    }
                    if (qualifier != null) break;
                }
                if (qualifier != null and !matched) {
                    // A rule action's sub-select reads the rule's OLD / NEW
                    // (an entry of the rule level): `NEW.*` is its columns.
                    const parent = scope.parent orelse return error.UnsupportedStatement;
                    if (scope.sealed) return error.UnsupportedStatement;
                    for (parent.rtes[0..parent.count], 0..) |*rte, at| {
                        if ((rte.kind != .old and rte.kind != .new) or !rte.rel_visible or !types.same(rte.refname.slice(), qualifier.?.slice())) continue;
                        matched = true;
                        for (0..rte.width) |column| {
                            if (self.expanded_len == max_expanded) return error.StatementTooComplex;
                            var scratch: Name = .{};
                            const info = try self.columnOf(parent, @intCast(at), column, &scratch);
                            self.expanded[self.expanded_len] = .{};
                            const length = @min(info.name.len, config.name_bytes);
                            @memcpy(self.expanded[self.expanded_len].name.bytes[0..length], info.name[0..length]);
                            self.expanded[self.expanded_len].name.len = length;
                            const id = try self.pool.add(.{ .kind = .column, .relation = @intCast(at), .level = 1, .column = @intCast(column), .integer = @intCast(self.expanded_len) });
                            self.expanded_len += 1;
                            try setType(self.node(id), info.oid, info.typmod);
                            try self.pool.pushTarget(block, .{ .expr = id });
                        }
                        break;
                    }
                    if (!matched) return error.UnsupportedStatement;
                }
            }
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

        /// A set operation's branches, each under `scope` (the set
        /// operation block's own level), nested set operations inline.
        fn setOperation(self: *Self, index: u16, scope: *const Scope) Error!void {
            const block = &self.pool.queries[index];
            for ([_]u16{ block.left, block.right }) |branch| {
                if (self.pool.queries[branch].set_op != .none) try self.setOperation(branch, scope) else try self.query(branch, scope, false);
            }
            const left = self.outputBlock(block.left);
            const right = self.outputBlock(block.right);
            if (left.count != right.count) return error.UnsupportedStatement;
            for (0..left.count) |column| {
                const left_expr = self.outputColumnExpr(left, column);
                const right_expr = self.outputColumnExpr(right, column);
                if (left_expr == none or right_expr == none) return error.UnsupportedStatement;
                const types_in = [_]u32{ typeOf(self.node(left_expr)), typeOf(self.node(right_expr)) };
                const common = R.commonType(&types_in) orelse return error.UnsupportedStatement;
                if (common == types_in[0] and common == types_in[1]) continue;
                // transformSetOperationTree leaves a typed leaf column as
                // it is (the planner converts it): a right leaf coercing
                // implicitly to the left's type, which the operation's
                // output keeps (an untyped literal would be coerced in
                // place, printed with its cast: not here).
                const leaves = self.pool.queries[block.left].set_op == .none and self.pool.queries[block.right].set_op == .none;
                if (!leaves or common != types_in[0] or types_in[1] == R.UNKNOWN or !R.canCoerce(types_in[1], common)) return error.UnsupportedStatement;
            }
            if (block.order_count != 0 and isValuesBlock(left)) return error.UnsupportedStatement;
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
            /// get_rule_expr_toplevel: a whole-row Var shows its type.
            toplevel: bool = false,

            fn add(self: *Printer, bytes: []const u8) Error!void {
                return self.out.add(bytes);
            }

            fn quote(self: *Printer, name: []const u8) Error!void {
                return self.out.ident(name, self.rules.env.quote_all);
            }

            /// `context->indentLevel += delta` under PRETTY_INDENT.
            fn shift(self: *Printer, delta: i32) void {
                if (self.flags.indent) self.indent += delta;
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

            /// get_parameter: a named parameter of the function body, as
            /// `function.name` when any query level has a range table.
            fn parameter(self: *Printer, n: *const ast.Node) Error!void {
                if (self.rules.routine) |body_fn| if (n.integer >= 1 and n.integer <= body_fn.arg_names.len) {
                    const name = body_fn.arg_names[@intCast(n.integer - 1)];
                    if (name.len != 0) {
                        var level = self.scope;
                        const qualify = while (level) |scope| : (level = scope.parent) {
                            if (scope.count != 0) break true;
                        } else false;
                        if (qualify) {
                            try self.quote(body_fn.name);
                            try self.add(".");
                        }
                        return self.quote(name);
                    }
                };
                try self.add("$");
                try self.out.number(n.integer);
            }

            fn isImplicit(n: *const ast.Node) bool {
                return n.kind == .cast and n.distinct;
            }

            /// isSimpleNode for the node kinds analysis produces.
            fn isSimple(self: *const Printer, id: u16, parent: u16) bool {
                const n = self.node(id);
                const p = self.node(parent);
                // A COLLATE clause is a CollateExpr, never simple.
                if (n.collate_clause) return false;
                switch (n.kind) {
                    .column, .param, .null_literal, .bool_literal, .int_literal, .text_literal, .decimal_literal => return true,
                    // A JsonIsPredicate is simple where a NullTest is.
                    .function => if (!postfixTest(n)) return n.func != .array_any,
                    .at_zone => return true,
                    .field_select => return true,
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
                            .function => return !isImplicit(p) and !postfixTest(p),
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
                    .function => if (!postfixTest(n)) return false,
                    else => return false,
                }
                return switch (p.kind) {
                    .function => p.func != .array_any and !postfixTest(p),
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

            /// get_rule_expr_toplevel.
            fn exprTop(self: *Printer, id: u16, show_implicit: bool) Error!void {
                const n = self.node(id);
                if (n.kind != .column or !n.star) return self.expr(id, show_implicit);
                self.toplevel = true;
                defer self.toplevel = false;
                var attname: Name = .{};
                return self.variable(n, &attname);
            }

            fn exprBody(self: *Printer, id: u16, show_implicit: bool) Error!void {
                const n = self.node(id);
                switch (n.kind) {
                    .null_literal, .text_literal, .bool_literal, .int_literal, .decimal_literal => try self.constant(id, 0),
                    .column => {
                        var attname: Name = .{};
                        try self.variable(n, &attname);
                    },
                    .param => try self.parameter(n),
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
                        if (n.kind == .binary and self.node(n.a).kind == .row_constructor and self.node(n.b).kind == .row_constructor) {
                            // RowCompareExpr.
                            try self.add("(");
                            try self.rowText(self.node(n.a).b);
                            try self.add(" ");
                            try self.add(try opName(n));
                            try self.add(" ");
                            try self.rowText(self.node(n.b).b);
                            return self.add(")");
                        }
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.exprParen(n.a, true, id);
                        try self.add(" ");
                        if (n.kind == .binary and n.integer == user_call) {
                            // generate_operator_name.
                            const written = if (n.op == .user_operator) try self.rules.writtenOperator(n) else try opName(n);
                            const op = self.rules.userOperator(n, written, typeOf(self.node(n.a)), typeOf(self.node(n.b))) orelse return error.UnsupportedStatement;
                            if (op.visible) try self.add(written) else {
                                try self.add("OPERATOR(");
                                try self.quote(op.schema);
                                try self.add(".");
                                try self.add(written);
                                try self.add(")");
                            }
                        } else try self.add(if (n.kind == .like) try likeName(n) else if (n.op == .is_distinct) "IS DISTINCT FROM" else if (n.op == .is_not_distinct) "IS NOT DISTINCT FROM" else try opName(n));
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
                    .row_constructor => try self.rowText(n.b),
                    .function => try self.function(id),
                    .at_zone => {
                        // get_func_sql_syntax: F_TIMEZONE_* (arguments
                        // reversed for AT TIME ZONE).
                        try self.out.byte('(');
                        try self.exprParen(n.a, false, id);
                        if (n.b == none) {
                            try self.add(" AT LOCAL)");
                        } else {
                            try self.add(" AT TIME ZONE ");
                            try self.exprParen(n.b, false, id);
                            try self.out.byte(')');
                        }
                    },
                    .scalar_subquery, .exists_subquery, .in_subquery => try self.sublink(id),
                    .field_select => {
                        // The argument is parenthesized unless it is a
                        // subscript or another FieldSelect.
                        const arg = self.node(n.a);
                        const parens = !(arg.kind == .field_select or (arg.kind == .function and arg.func == .array_subscript));
                        if (parens) try self.out.byte('(');
                        try self.expr(n.a, true);
                        if (parens) try self.out.byte(')');
                        try self.out.byte('.');
                        const field = self.rules.ident(n.name);
                        try self.quote(field.slice());
                    },
                    // SetToDefault (an INSERT VALUES item).
                    .default_value => try self.add("DEFAULT"),
                    .named_argument => {
                        const name = self.rules.ident(n.name);
                        try self.quote(name.slice());
                        try self.add(" => ");
                        try self.expr(n.a, show_implicit);
                    },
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

            /// printSubscripts: `[i]`, `[lo:hi]` ... over the bounds `first`
            /// links, `word` their layout.
            fn subscripts(self: *Printer, word: i64, first: u16) Error!void {
                const layout = subscriptLayout(word);
                var bound = first;
                for (layout.flags[0..layout.count]) |flag| {
                    try self.out.byte('[');
                    if (flag & subscript_slice == 0) {
                        // One subscript (in a slice access: 1:n).
                        if (layout.slice) try self.add("1:");
                        try self.expr(bound, false);
                        bound = self.node(bound).next;
                    } else {
                        if (flag & subscript_lower != 0) {
                            try self.expr(bound, false);
                            bound = self.node(bound).next;
                        }
                        try self.out.byte(':');
                        if (flag & subscript_upper != 0) {
                            try self.expr(bound, false);
                            bound = self.node(bound).next;
                        }
                    }
                    try self.out.byte(']');
                }
            }

            /// processIndirection: the fields and subscripts of an
            /// assignment target after its column's name.
            fn targetSteps(self: *Printer, tree: u16) Error!void {
                const n = self.node(tree);
                if (n.kind == .field_select) {
                    try self.targetSteps(n.a);
                    try self.out.byte('.');
                    const field = self.rules.ident(n.name);
                    return self.quote(field.slice());
                }
                if (n.kind != .function) return;
                if (n.func == .array_set) return self.subscripts(n.integer, self.node(self.node(n.b).next).next);
                try self.targetSteps(n.b);
                try self.subscripts(n.integer, self.node(n.b).next);
            }

            /// get_func_sql_syntax.
            fn syntaxText(self: *Printer, n: *const ast.Node, kind: Syntax) Error!void {
                const first = n.b;
                const second = self.node(first).next;
                const third = if (second != none) self.node(second).next else none;
                const fourth = if (third != none) self.node(third).next else none;
                switch (kind) {
                    .extract => {
                        try self.add("EXTRACT(");
                        var word: Name = .{};
                        try self.wordOf(first, &word, false);
                        try self.quote(word.slice());
                        try self.add(" FROM ");
                        try self.expr(second, false);
                        try self.add(")");
                    },
                    .overlaps => {
                        try self.add("((");
                        try self.expr(first, false);
                        try self.add(", ");
                        try self.expr(second, false);
                        try self.add(") OVERLAPS (");
                        try self.expr(third, false);
                        try self.add(", ");
                        try self.expr(fourth, false);
                        try self.add("))");
                    },
                    .is_normalized, .normalize => {
                        const test_form = kind == .is_normalized;
                        try self.add(if (test_form) "(" else "NORMALIZE(");
                        try self.expr(first, false);
                        if (test_form) try self.add(" IS");
                        if (second != none) {
                            try self.add(if (test_form) " " else ", ");
                            var word: Name = .{};
                            try self.wordOf(second, &word, true);
                            try self.add(word.slice());
                        }
                        try self.add(if (test_form) " NORMALIZED)" else ")");
                    },
                    .collation_for => {
                        try self.add("COLLATION FOR (");
                        try self.expr(first, false);
                        try self.add(")");
                    },
                    .overlay => {
                        try self.add("OVERLAY(");
                        try self.expr(first, false);
                        try self.add(" PLACING ");
                        try self.expr(second, false);
                        try self.add(" FROM ");
                        try self.expr(third, false);
                        if (fourth != none) {
                            try self.add(" FOR ");
                            try self.expr(fourth, false);
                        }
                        try self.add(")");
                    },
                    .position => {
                        // b_expr arguments: parenthesized.
                        try self.add("POSITION((");
                        try self.expr(second, false);
                        try self.add(") IN (");
                        try self.expr(first, false);
                        try self.add("))");
                    },
                    .substring => {
                        const similar = typeOf(self.node(second)) == R.TEXT;
                        try self.add("SUBSTRING(");
                        try self.expr(first, false);
                        try self.add(if (similar) " SIMILAR " else " FROM ");
                        try self.expr(second, false);
                        if (third != none) {
                            try self.add(if (similar) " ESCAPE " else " FOR ");
                            try self.expr(third, false);
                        }
                        try self.add(")");
                    },
                    .trim => {
                        try self.add(switch (n.func) {
                            .ltrim => "TRIM(LEADING",
                            .rtrim => "TRIM(TRAILING",
                            else => "TRIM(BOTH",
                        });
                        if (second != none) {
                            try self.add(" ");
                            try self.expr(second, false);
                        }
                        try self.add(" FROM ");
                        try self.expr(first, false);
                        try self.add(")");
                    },
                }
            }

            /// The text of a keyword the parser keeps as a text literal
            /// (EXTRACT's field, a normal form): a bare word folds.
            fn wordOf(self: *const Printer, id: u16, out: *Name, upper: bool) Error!void {
                const n = self.node(id);
                if (n.kind != .text_literal or n.text.len > out.bytes.len) return error.UnsupportedStatement;
                lexer.decodeQuoted(self.rules.source, n.text, &out.bytes);
                out.len = n.text.len;
                const start = n.text.start;
                const quoted = start > 0 and (self.rules.source[start - 1] == '\'' or self.rules.source[start - 1] == '"');
                for (out.bytes[0..out.len]) |*c| c.* = if (upper) std.ascii.toUpper(c.*) else if (quoted) c.* else types.lower(c.*);
            }

            /// `ROW(a, b)`: get_rule_expr's RowExpr.
            fn rowText(self: *Printer, first: u16) Error!void {
                try self.add("ROW(");
                var item = first;
                while (item != none) : (item = self.node(item).next) {
                    if (item != first) try self.add(", ");
                    try self.exprTop(item, true);
                }
                try self.add(")");
            }

            fn function(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                if (n.integer == syntax_call) if (self.rules.syntaxKind(n)) |kind| return self.syntaxText(n, kind);
                if (self.rules.lostCall(n)) return self.lostText(n, null);
                if (n.func == .json_query_function) return self.jsonFunctionText(id);
                if (n.func == .json_constructor) return self.jsonConstructorText(id);
                if (n.func == .is_json) return self.jsonIsText(id);
                if (documentTest(n)) {
                    if (!self.flags.paren) try self.out.byte('(');
                    try self.exprParen(n.b, false, id);
                    try self.add(" IS DOCUMENT");
                    if (!self.flags.paren) try self.out.byte(')');
                    return;
                }
                if (self.rules.jsonAggregateKind(n)) |object| return self.jsonAggregateText(id, object);
                switch (n.func) {
                    .xmlconcat, .xmlelement, .xmlforest, .xmlpi, .xmlroot, .xmlparse, .xmlserialize => return self.xmlExprText(id),
                    else => {},
                }
                if (n.func == .none and n.integer == merge_support and n.b == none) return self.add("MERGE_ACTION()");
                if (n.integer == 1 and n.b == none) {
                    // SQLValueFunction.
                    try self.add(switch (n.func) {
                        .current_database => "CURRENT_CATALOG",
                        .current_schema => "CURRENT_SCHEMA",
                        .session_user => "SESSION_USER",
                        .system_user => "SYSTEM_USER",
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
                    .grouping => return self.call("GROUPING", n.b),
                    // get_rule_expr's SubscriptingRef: the container
                    // parenthesized unless a Var or FieldSelect, then
                    // printSubscripts (a slice access gives every
                    // subscript a lower bound: 1 when not written).
                    .array_subscript => {
                        const base = self.node(n.b);
                        const parens = base.kind != .column and base.kind != .field_select;
                        if (parens) try self.out.byte('(');
                        try self.expr(n.b, false);
                        if (parens) try self.out.byte(')');
                        return self.subscripts(n.integer, base.next);
                    },
                    .array_constructor => {
                        try self.add("ARRAY[");
                        var item = n.b;
                        var first = true;
                        while (item != none) : (item = self.node(item).next) {
                            if (!first) try self.add(", ");
                            first = false;
                            try self.expr(item, true);
                        }
                        try self.add("]");
                        // get_rule_expr: an empty ArrayExpr shows its type.
                        if (n.b == none) {
                            try self.add("::");
                            try formatType(typeOf(n), -1, self.out);
                        }
                        return;
                    },
                    .array_any => {
                        if (!self.flags.paren) try self.out.byte('(');
                        try self.exprParen(n.b, true, id);
                        try self.add(" ");
                        try self.add(try opName(&.{ .op = quantifiedOp(n) }));
                        try self.add(if (n.negated) " ALL (" else " ANY (");
                        const array = self.node(n.b).next;
                        try self.exprParen(array, true, id);
                        // A bare sub-SELECT would read as an ANY / ALL
                        // SubLink: ruleutils adds a dummy coercion.
                        if (self.node(array).kind == .scalar_subquery) {
                            try self.add("::");
                            try formatType(typeOf(self.node(array)), typmodOf(self.node(array)), self.out);
                        }
                        try self.out.byte(')');
                        if (!self.flags.paren) try self.out.byte(')');
                        return;
                    },
                    else => {},
                }
                const name = self.rules.ident(n.name);
                if (n.func == .none and n.integer == user_call) {
                    // generate_function_name.
                    var called: FromFunction = .{};
                    try self.rules.userFunction(id, &called);
                    if (!called.visible) {
                        try self.quote(called.schema);
                        try self.out.byte('.');
                    }
                }
                try self.quote(name.slice());
                try self.out.byte('(');
                if (n.distinct) try self.add("DISTINCT ");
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
                // get_agg_expr_helper.
                if (n.order != none) {
                    try self.add(if (n.within_group) ") WITHIN GROUP (ORDER BY " else " ORDER BY ");
                    for (self.rules.pool.orderOf(&self.rules.pool.windows[n.order]), 0..) |*key, position| {
                        if (position != 0) try self.add(", ");
                        try self.windowKey(key.expr);
                        try self.rules.orderOptions(self, key);
                    }
                }
                if (n.c != none and n.window == none) {
                    try self.add(") FILTER (WHERE ");
                    try self.expr(n.c, false);
                }
                try self.out.byte(')');
                // get_windowfunc_expr_helper: FILTER, then OVER (...).
                if (n.window != none) {
                    if (n.c != none) {
                        try self.add(" FILTER (WHERE ");
                        try self.expr(n.c, false);
                        try self.out.byte(')');
                    }
                    try self.add(" OVER ");
                    try self.windowSpec(&self.rules.pool.windows[n.window]);
                }
            }

            /// get_rule_expr's XmlExpr: XMLCONCAT / XMLELEMENT / XMLFOREST /
            /// XMLPARSE / XMLPI / XMLROOT / XMLSERIALIZE.
            fn xmlExprText(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                try self.add(switch (n.func) {
                    .xmlconcat => "XMLCONCAT(",
                    .xmlelement => "XMLELEMENT(",
                    .xmlforest => "XMLFOREST(",
                    .xmlparse => "XMLPARSE(",
                    .xmlpi => "XMLPI(",
                    .xmlroot => "XMLROOT(",
                    else => "XMLSERIALIZE(",
                });
                if (n.func == .xmlparse or n.func == .xmlserialize) try self.add(if (n.integer & 1 != 0) "DOCUMENT " else "CONTENT ");
                var comma = false;
                var attributes = false;
                var item = n.b;
                var position: usize = 0;
                while (item != none) : ({
                    item = self.node(item).next;
                    position += 1;
                }) {
                    const arg = self.node(item);
                    if (arg.kind == .function and arg.func == .xml_name) {
                        try self.add("NAME ");
                        const name = self.rules.ident(arg.name);
                        try self.quote(name.slice());
                        comma = true;
                        continue;
                    }
                    if (arg.kind == .function and arg.func == .xml_attribute) {
                        if (n.func != .xmlforest and !attributes) {
                            if (comma) try self.add(", ");
                            try self.add("XMLATTRIBUTES(");
                            comma = false;
                            attributes = true;
                        }
                        if (comma) try self.add(", ");
                        try self.expr(arg.b, true);
                        try self.add(" AS ");
                        const name = if (arg.name.len != 0) self.rules.ident(arg.name) else self.rules.ident(self.node(arg.b).name);
                        try self.quote(name.slice());
                        comma = true;
                        continue;
                    }
                    if (attributes) {
                        try self.out.byte(')');
                        attributes = false;
                    }
                    if (comma) try self.add(", ");
                    if (n.func == .xmlroot and position == 1) {
                        try self.add("VERSION ");
                        try self.expr(item, false);
                    } else try self.expr(item, true);
                    comma = true;
                }
                if (attributes) try self.out.byte(')');
                switch (n.func) {
                    .xmlparse => try self.add(if (n.integer & 4 != 0) " PRESERVE WHITESPACE" else " STRIP WHITESPACE"),
                    .xmlroot => {
                        if (n.integer & 1 == 0) try self.add(", VERSION NO VALUE");
                        try self.add(switch ((n.integer >> 1) & 3) {
                            1 => ", STANDALONE YES",
                            2 => ", STANDALONE NO",
                            3 => ", STANDALONE NO VALUE",
                            else => "",
                        });
                    },
                    .xmlserialize => {
                        try self.add(" AS ");
                        try formatType(try castTarget(n), castTypmod(n), self.out);
                        try self.add(if (n.integer & 2 != 0) " INDENT" else " NO INDENT");
                    },
                    else => {},
                }
                try self.out.byte(')');
            }

            /// get_rule_expr's JsonExpr: JSON_EXISTS / JSON_VALUE /
            /// JSON_QUERY(context, path [PASSING value AS name, ...]
            /// [RETURNING type] options) (get_json_returning prints no
            /// FORMAT for the default formats).
            fn jsonFunctionText(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                const column = self.node(n.c);
                const spec = ast.JsonTableColumn.decode(column.integer);
                try self.add(switch (n.integer) {
                    0 => "JSON_EXISTS(",
                    1 => "JSON_VALUE(",
                    else => "JSON_QUERY(",
                });
                try self.expr(n.a, false);
                try self.add(", ");
                try self.rules.jsonPathText(self, column.a);
                var item = n.b;
                var first = true;
                while (item != none) : (item = self.node(item).next) {
                    const passing = self.node(item);
                    try self.add(if (first) " PASSING " else ", ");
                    first = false;
                    try self.expr(passing.b, false);
                    try self.add(" AS ");
                    const name = self.rules.ident(passing.name);
                    try self.quote(name.slice());
                }
                const returning = try self.rules.jsonColumnType(column);
                if (n.integer != 0 or returning.oid != R.BOOL) {
                    try self.add(" RETURNING ");
                    if (returning.domain) {
                        const type_name = self.rules.ident(column.qualifier);
                        try self.quote(type_name.slice());
                    } else try formatType(returning.oid, returning.typmod, self.out);
                }
                if (n.integer == 2) {
                    try self.add(switch (spec.wrapper) {
                        .conditional => " WITH CONDITIONAL WRAPPER",
                        .unconditional => " WITH UNCONDITIONAL WRAPPER",
                        else => " WITHOUT WRAPPER",
                    });
                    try self.add(if (spec.quotes == .omit) " OMIT QUOTES" else " KEEP QUOTES");
                }
                const default_behavior: ast.JsonTableColumn.Behavior = if (n.integer == 0) .false_value else .null_value;
                try Self.jsonBehaviorText(self, spec.on_empty, column.b, default_behavior, " ON EMPTY");
                try Self.jsonBehaviorText(self, spec.on_error, column.c, default_behavior, " ON ERROR");
                try self.out.byte(')');
            }

            /// A JsonValueExpr (get_rule_expr of its raw expression, then
            /// get_json_format) or another constructor argument.
            fn jsonValueText(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                if (jsonFormatWrapper(n)) {
                    try self.expr(n.a, false);
                    try self.add(" FORMAT JSON");
                    if (n.integer & 2 != 0) try self.add(" ENCODING UTF8");
                    return;
                }
                try self.expr(id, true);
            }

            /// get_json_returning (json_format_by_default): the type, and
            /// the FORMAT a bytea result was given.
            fn jsonReturningText(self: *Printer, n: *const ast.Node, encoding: bool) Error!void {
                try self.add(" RETURNING ");
                try formatType(typeOf(n), typmodOf(n), self.out);
                if (encoding and typeOf(n) == R.BYTEA) try self.add(" FORMAT JSON ENCODING UTF8");
            }

            /// get_json_constructor_options: ABSENT ON NULL (objects) or
            /// NULL ON NULL (arrays) when not the default, WITH UNIQUE
            /// KEYS, RETURNING.
            fn jsonOptionsText(self: *Printer, n: *const ast.Node, object: bool, absent_on_null: bool, unique: bool, encoding: bool) Error!void {
                if (absent_on_null) {
                    if (object) try self.add(" ABSENT ON NULL");
                } else if (!object) try self.add(" NULL ON NULL");
                if (unique) try self.add(" WITH UNIQUE KEYS");
                try self.jsonReturningText(n, encoding);
            }

            /// get_json_constructor: JSON_OBJECT(key : value, ...) /
            /// JSON_ARRAY(value, ...) with its options.
            fn jsonConstructorText(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                const object = n.integer & 3 == 0;
                try self.add(if (object) "JSON_OBJECT(" else "JSON_ARRAY(");
                var item = n.b;
                var index: usize = 0;
                while (item != none) : ({
                    item = self.node(item).next;
                    index += 1;
                }) {
                    if (index > 0) try self.add(if (object and index % 2 != 0) " : " else ", ");
                    try self.jsonValueText(item);
                }
                try self.jsonOptionsText(n, object, n.integer & 4 != 0, n.integer & 8 != 0, n.integer & 1024 != 0);
                try self.out.byte(')');
            }

            /// get_json_agg_constructor over get_agg_expr_helper:
            /// JSON_OBJECTAGG(key : value options) / JSON_ARRAYAGG(value
            /// options), then FILTER.
            fn jsonAggregateText(self: *Printer, id: u16, object: bool) Error!void {
                const n = self.node(id);
                try self.add(if (object) "JSON_OBJECTAGG(" else "JSON_ARRAYAGG(");
                if (object) {
                    try self.expr(n.b, true);
                    try self.add(" : ");
                    try self.jsonValueText(self.node(n.b).next);
                } else try self.jsonValueText(n.b);
                try self.jsonOptionsText(n, object, n.integer & 1 != 0, n.integer & 2 != 0, false);
                if (n.c != none) {
                    try self.add(") FILTER (WHERE ");
                    try self.expr(n.c, false);
                }
                try self.out.byte(')');
            }

            /// get_rule_expr's JsonIsPredicate.
            fn jsonIsText(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                if (!self.flags.paren) try self.out.byte('(');
                try self.exprParen(n.b, true, id);
                try self.add(" IS JSON");
                try self.add(switch (n.integer & 3) {
                    1 => " ARRAY",
                    2 => " OBJECT",
                    3 => " SCALAR",
                    else => "",
                });
                if (n.integer & 4 != 0) try self.add(" WITH UNIQUE KEYS");
                if (!self.flags.paren) try self.out.byte(')');
            }

            /// transformJsonArrayQueryConstructor's sublink, as
            /// get_sublink_expr prints it: (SELECT JSON_ARRAYAGG(q.a
            /// RETURNING type) AS "json_arrayagg" FROM (query) q(a)).
            fn jsonArraySubqueryText(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                const index: u16 = @intCast(n.integer);
                try self.out.byte('(');
                var level = self.*;
                if (level.flags.indent) {
                    level.indent += indent_std;
                    try level.out.byte(' ');
                }
                try level.add("SELECT JSON_ARRAYAGG(");
                try level.quote("q");
                try level.out.byte('.');
                try level.quote("a");
                try level.jsonReturningText(n, false);
                try level.add(") AS ");
                try level.quote("json_arrayagg");
                try level.keyword(" FROM ", -indent_std, indent_std, 2);
                try level.out.byte('(');
                try self.rules.printQuery(&level, index, self.scope, false, null, true, level.indent);
                try level.out.byte(')');
                try level.out.byte(' ');
                try level.quote("q");
                // set_relation_column_names: the alias list prints when it
                // renames the query's column.
                const column = self.rules.targetName(self.rules.outputBlock(index), 0);
                if (!std.mem.eql(u8, column.slice(), "a")) {
                    try level.out.byte('(');
                    try level.quote("a");
                    try level.out.byte(')');
                }
                try self.out.byte(')');
            }

            /// get_rule_windowspec of an inline window: PARTITION BY,
            /// ORDER BY and a written frame (get_window_frame_options).
            fn windowSpec(self: *Printer, spec: *const Ast.Window) Error!void {
                try self.out.byte('(');
                var space = false;
                const partition = self.rules.pool.partitionOf(spec);
                if (partition.len != 0) {
                    try self.add("PARTITION BY ");
                    for (partition, 0..) |key, position| {
                        if (position != 0) try self.add(", ");
                        try self.windowKey(key);
                    }
                    space = true;
                }
                const order = self.rules.pool.orderOf(spec);
                if (order.len != 0) {
                    if (space) try self.out.byte(' ');
                    try self.add("ORDER BY ");
                    for (order, 0..) |*key, position| {
                        if (position != 0) try self.add(", ");
                        try self.windowKey(key.expr);
                        try self.rules.orderOptions(self, key);
                    }
                    space = true;
                }
                if (spec.framed) {
                    if (space) try self.out.byte(' ');
                    try self.add(switch (spec.frame) {
                        .range => "RANGE ",
                        .groups => "GROUPS ",
                        else => "ROWS ",
                    });
                    if (spec.between) try self.add("BETWEEN ");
                    try self.frameBound(spec.start);
                    if (spec.between) {
                        try self.add("AND ");
                        try self.frameBound(spec.end);
                    }
                    try self.add(switch (spec.exclude) {
                        .current_row => "EXCLUDE CURRENT ROW ",
                        .group => "EXCLUDE GROUP ",
                        .ties => "EXCLUDE TIES ",
                        .no_others => "",
                    });
                    // The trailing space goes.
                    self.out.len -= 1;
                }
                try self.out.byte(')');
            }

            fn frameBound(self: *Printer, bound: Ast.FrameBound) Error!void {
                switch (bound.kind) {
                    .unbounded_preceding => try self.add("UNBOUNDED PRECEDING "),
                    .unbounded_following => try self.add("UNBOUNDED FOLLOWING "),
                    .current_row => try self.add("CURRENT ROW "),
                    .preceding, .following => {
                        try self.expr(bound.offset, false);
                        try self.add(if (bound.kind == .preceding) " PRECEDING " else " FOLLOWING ");
                    },
                }
            }

            /// get_rule_sortgroupclause of a window key: a constant with
            /// its type, a column bare, anything else parenthesized when
            /// it is a function call (or when not pretty).
            fn windowKey(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                if (!n.collate_clause) switch (n.kind) {
                    .column => return self.expr(id, true),
                    .int_literal, .decimal_literal, .text_literal, .bool_literal, .null_literal => return self.constant(id, 1),
                    else => {},
                };
                const paren = self.flags.paren or n.kind == .function;
                if (paren) try self.out.byte('(');
                try self.expr(id, true);
                if (paren) try self.out.byte(')');
            }

            /// FuncExpr / RelabelType casts: an implicit cast shows only
            /// its argument unless the caller wants implicit casts shown.
            /// A lost column's reference as get_variable prints the column
            /// (its name again; a dropped one has none), or as stored.
            fn lostText(self: *Printer, n: *const ast.Node, attname: ?*Name) Error!void {
                const call_node = self.rules.lostReference(n).?;
                var parts: [6]Name = undefined;
                for (&parts, 0..) |*part, index| part.* = try self.rules.lostArgument(call_node, index);
                if (self.rules.env.stored_form) {
                    try self.add("pg_catalog.\"" ++ lost_column ++ "\"(");
                    for (&parts, 0..) |*part, index| {
                        if (index != 0) try self.add(", ");
                        try self.out.literal(part.slice(), false);
                    }
                    try self.add(")");
                    if (n.kind != .cast) return;
                    try self.add("::");
                    return formatType(typeOf(n), castTypmod(n), self.out);
                }
                if (self.varprefix and parts[2].len != 0) {
                    try self.quote(parts[2].slice());
                    try self.out.byte('.');
                }
                var shown: Name = parts[3];
                if (parts[4].len == 0) {
                    shown.len = lost_column.len;
                    @memcpy(shown.bytes[0..shown.len], lost_column);
                }
                try self.quote(shown.slice());
                if (attname) |out| out.* = shown;
            }

            /// The column of table `rel` a reference reads; `at`, `column`:
            /// its entry. True when the reference was written as a lost
            /// column's.
            fn lostVariable(self: *Printer, scope: *const Scope, at: u8, column: usize) Error!bool {
                const find = self.rules.env.lost orelse return false;
                const entry = &scope.rtes[at];
                const read = (try self.rules.tableColumn(entry, column)) orelse return false;
                var lost: Lost = .{};
                if (!find(self.rules.env.ptr, &read.relation, read.index, &lost)) return false;
                var name: Name = .{};
                try self.rules.columnName(scope, at, column, &name);
                const expected = self.rules.env.column(self.rules.env.ptr, &read.relation, read.index);
                if (expected.oid == 0) return error.UnsupportedStatement;
                // The number is in the entry's row: a function's follow
                // those of the functions before it.
                try self.add("pg_catalog.\"" ++ lost_column ++ "\"('");
                try self.out.number(@intCast(read.before + lost.number));
                try self.add("', ");
                try self.out.literal(if (entry.kind == .relation) read.relation.name else "record", false);
                try self.add(", ");
                try self.out.literal(displayName(entry), false);
                try self.add(", ");
                try self.out.literal(name.slice(), false);
                try self.add(", '");
                if (lost.retyped != 0) try formatType(lost.retyped, -1, self.out);
                try self.add("', '");
                try formatType(expected.oid, -1, self.out);
                try self.add("')::");
                try formatType(expected.oid, expected.typmod, self.out);
                return true;
            }

            fn cast(self: *Printer, id: u16, show_implicit: bool) Error!void {
                const n = self.node(id);
                if (self.rules.lostReference(n) != null) return self.lostText(n, null);
                if (n.distinct and !show_implicit) return self.exprParen(n.a, false, id);
                if (n.flat_record_cast) {
                    // ROW(...) made a composite type's value.
                    var composite: Composite = .{};
                    try self.rules.castComposite(n, &composite);
                    try self.expr(n.a, true);
                    try self.add("::");
                    if (!composite.visible) {
                        try self.quote(composite.schema.slice());
                        try self.add(".");
                    }
                    return self.quote(composite.name.slice());
                }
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
                            try self.out.literal(text, self.rules.env.escape_backslash);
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
                                        try self.out.literal(output, self.rules.env.escape_backslash);
                                        label = true;
                                    } else try self.add(output);
                                },
                                R.NUMERIC => if (types.digit(output[0]) and std.mem.indexOfAny(u8, output, "eE.") != null) {
                                    try self.add(output);
                                } else {
                                    try self.out.literal(output, self.rules.env.escape_backslash);
                                    label = true;
                                },
                                R.BOOL => try self.add(if (std.mem.eql(u8, output, "t")) "true" else "false"),
                                else => try self.out.literal(output, self.rules.env.escape_backslash),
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
                try self.out.literal(chunk[0..raw.len], self.rules.env.escape_backslash);
            }

            /// The output function applied to the input function: the
            /// canonical text of a typed literal.
            fn typedText(self: *Printer, oid: u32, input: []const u8, buffer: []u8) Error![]const u8 {
                const data_type = types.typeFromOid(oid) orelse return error.UnsupportedStatement;
                const cell = Io.parse(types.typeOfData(data_type), -1, input, self.rules.env.session) catch return error.UnsupportedStatement;
                return Io.format(&cell, false, self.rules.env.session, buffer) catch error.UnsupportedStatement;
            }

            /// get_variable: `refname.column` when the query prefixes. A
            /// column of an unnamed join prints as the input column it
            /// stands for, or bare when it is an expression (a FULL JOIN
            /// merged column). `attname` receives the printed column name.
            fn variable(self: *Printer, n: *const ast.Node, attname: *Name) Error!void {
                var scope = self.scope orelse return error.UnsupportedStatement;
                var level = n.level;
                while (level > 0) : (level -= 1) scope = scope.parent orelse return error.UnsupportedStatement;
                // A whole-row Var: `refname.*`, with its row type at the
                // top level of a target list, VALUES row or ROW()
                // (get_variable's istoplevel).
                if (n.star) {
                    const rte = &scope.rtes[n.relation];
                    try self.quote(displayName(rte));
                    try self.add(".*");
                    if (!self.toplevel) return;
                    try self.add("::");
                    switch (rte.kind) {
                        .relation, .old, .new => {
                            if (!rte.relation.visible and rte.relation.schema.len != 0) {
                                try self.quote(rte.relation.schema);
                                try self.out.byte('.');
                            }
                            try self.quote(rte.relation.name);
                        },
                        else => try self.add("record"),
                    }
                    return;
                }
                var at: u8 = n.relation;
                var column: usize = n.column;
                while (scope.rtes[at].kind == .join) {
                    const source = (try self.rules.joinSource(scope, at, column)) orelse {
                        if (self.rules.env.read != null or self.rules.env.lost != null) try self.rules.noteColumn(scope, at, column);
                        try self.rules.columnName(scope, at, column, attname);
                        return self.quote(attname.slice());
                    };
                    at = source.rte;
                    column = source.column;
                }
                if (self.rules.env.read != null) try self.rules.noteColumn(scope, at, column);
                if (try self.lostVariable(scope, at, column)) {
                    // Printed as an expression: it needs its column's name.
                    attname.* = .{};
                    return;
                }
                if (self.varprefix) {
                    try self.quote(displayName(&scope.rtes[at]));
                    try self.out.byte('.');
                }
                try self.rules.columnName(scope, at, column, attname);
                try self.quote(attname.slice());
            }

            /// The name get_variable prints for a column reference.
            fn variableName(self: *Printer, n: *const ast.Node, attname: *Name) Error!void {
                var scope = self.scope orelse return error.UnsupportedStatement;
                var level = n.level;
                while (level > 0) : (level -= 1) scope = scope.parent orelse return error.UnsupportedStatement;
                var at: u8 = n.relation;
                var column: usize = n.column;
                while (scope.rtes[at].kind == .join) {
                    const source = (try self.rules.joinSource(scope, at, column)) orelse break;
                    at = source.rte;
                    column = source.column;
                }
                try self.rules.columnName(scope, at, column, attname);
            }

            fn sublink(self: *Printer, id: u16) Error!void {
                const n = self.node(id);
                if (n.kind == .scalar_subquery and n.func == .json_array_subquery) return self.jsonArraySubqueryText(id);
                // NOT IN is NOT (= ANY); a written `<> ALL` (`boolean`)
                // is stored alike.
                const not_in = n.kind == .in_subquery and n.negated and n.op == .eq and !n.boolean;
                if (not_in) {
                    if (!self.flags.paren) try self.out.byte('(');
                    try self.add("NOT ");
                }
                try self.out.byte('(');
                var paren = true;
                switch (n.kind) {
                    .exists_subquery => try self.add("EXISTS "),
                    .in_subquery => {
                        const left = self.node(n.a);
                        if (left.kind == .row_constructor) {
                            // get_sublink_expr: the test's left operands as
                            // a parenthesized list.
                            try self.out.byte('(');
                            var member = left.b;
                            var first = true;
                            while (member != none) : (member = self.node(member).next) {
                                if (!first) try self.add(", ");
                                first = false;
                                try self.expr(member, true);
                            }
                            try self.out.byte(')');
                        } else try self.exprParen(n.a, true, id);
                        if (n.op == .eq and (!n.negated or not_in)) {
                            try self.add(" IN ");
                        } else {
                            // ALL is stored as NOT ANY of the opposite
                            // comparison: print the written operator.
                            const op: ast.Op = if (n.negated and n.op == .eq) .ne else quantifiedOp(n);
                            try self.add(" ");
                            try self.add(try opName(&.{ .op = op }));
                            try self.add(if (n.negated) " ALL " else " ANY ");
                        }
                    },
                    else => paren = false,
                }
                if (paren) try self.out.byte('(');
                try self.rules.printQuery(self, @intCast(n.integer), self.scope, false, null, false, self.indent);
                try self.add(if (paren) "))" else ")");
                if (not_in and !self.flags.paren) try self.out.byte(')');
            }
        };

        // ---- query printing (get_query_def) ------------------------------

        /// Prints query block `index` with `parent` as the enclosing scope
        /// (`sealed`: for names only, a FROM subquery or CTE body).
        fn printQuery(self: *const Self, outer: *Printer, index: u16, parent: ?*const Scope, sealed: bool, result_names: ?*const ResultNames, col_names_visible: bool, start_indent: i32) Error!void {
            const block = &self.pool.queries[index];
            var scope: Scope = .{};
            try self.blockScope(block, parent, sealed, &scope);
            var printer: Printer = .{ .rules = self, .out = outer.out, .flags = outer.flags, .indent = start_indent, .scope = &scope };
            printer.varprefix = parent != null or self.routine != null or scope.rtable != 1;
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
                    try self.sortExpression(&printer, block, key.expr, result_names, true);
                    try self.orderOptions(&printer, key);
                }
            }
            if (block.offset_present) {
                try printer.keyword(" OFFSET ", -indent_std, indent_std, 0);
                if (block.offset_expr != none) try printer.expr(block.offset_expr, false) else try countText(&printer, block.offset);
            }
            if (block.limit_present) {
                if (block.with_ties) {
                    // The count is a c_expr: always parenthesized.
                    try printer.keyword(" FETCH FIRST ", -indent_std, indent_std, 0);
                    try printer.out.byte('(');
                    if (block.limit_expr != none) try printer.expr(block.limit_expr, false) else try countText(&printer, block.limit);
                    try printer.add(") ROWS WITH TIES");
                } else {
                    try printer.keyword(" LIMIT ", -indent_std, indent_std, 0);
                    // A NULL count (a null Const) is LIMIT ALL.
                    if (block.limit_expr != none and self.node(block.limit_expr).kind == .null_literal) {
                        try printer.add("ALL");
                    } else if (block.limit_expr != none) {
                        try printer.expr(block.limit_expr, false);
                    } else if (block.limit == 0xffffffffffffffff) try printer.add("ALL") else try countText(&printer, block.limit);
                }
            }
            try self.rowMarks(&printer, &block.lock, &scope);
        }

        /// get_select_query_def's locking clauses: one per relation or
        /// subquery locked (transformLockingClause: every one in range
        /// table order without OF, else those its names find).
        fn rowMarks(self: *const Self, printer: *Printer, lock: *const ast.Locking, scope: *const Scope) Error!void {
            if (lock.strength == .none) return;
            if (lock.name_count == 0) {
                for (scope.rtes[0..scope.count]) |*rte| {
                    if (rte.kind == .relation or rte.kind == .query or rte.kind == .values) try rowMark(printer, rte, lock.strength, lock.wait);
                }
                return;
            }
            var marked: [max_rtes]bool = @splat(false);
            for (lock.names[0..lock.name_count], lock.name_strength[0..lock.name_count], lock.name_wait[0..lock.name_count]) |written, strength, wait| {
                const name = self.ident(written);
                const at = for (scope.rtes[0..scope.count], 0..) |*rte, index| {
                    if (rte.rel_visible and types.same(rte.refname.slice(), name.slice())) break index;
                } else return error.UnsupportedStatement;
                // Named twice: one mark with the stronger lock.
                if (marked[at]) return error.UnsupportedStatement;
                marked[at] = true;
                try rowMark(printer, &scope.rtes[at], strength, wait);
            }
        }

        fn rowMark(printer: *Printer, rte: *const Rte, strength: ast.LockStrength, wait: ast.LockWait) Error!void {
            try printer.keyword(switch (strength) {
                .none, .update => " FOR UPDATE",
                .no_key_update => " FOR NO KEY UPDATE",
                .share => " FOR SHARE",
                .key_share => " FOR KEY SHARE",
            }, -indent_std, indent_std, 0);
            try printer.add(" OF ");
            try printer.quote(displayName(rte));
            switch (wait) {
                .block => {},
                .nowait => try printer.add(" NOWAIT"),
                .skip_locked => try printer.add(" SKIP LOCKED"),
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
            // USING an operator that is neither the type's < nor its >.
            if (key.using > 2) {
                try printer.add(" USING ");
                try printer.add(Ast.using_operators[key.using - 1]);
                try printer.add(if (nulls_first) " NULLS FIRST" else " NULLS LAST");
                return;
            }
            if (key.descending) {
                try printer.add(" DESC");
                if (!nulls_first) try printer.add(" NULLS LAST");
            } else if (nulls_first) try printer.add(" NULLS FIRST");
        }

        /// get_rule_sortgroupclause for an expression or target reference.
        fn sortExpression(self: *const Self, printer: *Printer, block: *const Ast.Select, key: u16, result_names: ?*const ResultNames, in_order_by: bool) Error!void {
            const sort_expr = if (try self.targetReference(block, key)) |index| block.targets[index].expr else key;
            const n = self.node(sort_expr);
            // A COLLATE clause makes it a CollateExpr (printed in parens).
            if (!n.collate_clause) {
                switch (n.kind) {
                    .column => {
                        var attname: Name = .{};
                        // get_variable's varInOrderBy: a plain Var whose name is
                        // another output column's is qualified, so that
                        // findTargetlistEntrySQL92 does not take it for that
                        // column.
                        const saved = printer.varprefix;
                        defer printer.varprefix = saved;
                        if (in_order_by and !saved) {
                            try printer.variableName(n, &attname);
                            for (block.targets[0..block.count], 0..) |*target, column| {
                                var buffer: Name = .{};
                                const colname: []const u8 = if (result_names) |names| (if (column < names.count) names.name(names.ptr, column) else "") else blk: {
                                    buffer = self.targetName(block, column);
                                    break :blk buffer.slice();
                                };
                                if (!std.mem.eql(u8, colname, attname.slice()) or self.sameVariable(target.expr, sort_expr)) continue;
                                printer.varprefix = true;
                                break;
                            }
                            attname = .{};
                        }
                        return printer.variable(n, &attname);
                    },
                    .int_literal, .decimal_literal, .text_literal, .bool_literal, .null_literal => {
                        try printer.constant(sort_expr, 1);
                        return;
                    },
                    else => {},
                }
            }
            const paren = printer.flags.paren or n.kind == .function;
            if (paren) try printer.out.byte('(');
            try printer.expr(sort_expr, true);
            if (paren) try printer.out.byte(')');
        }

        /// equal() of two analyzed column references.
        fn sameVariable(self: *const Self, a: u16, b: u16) bool {
            if (a == b) return true;
            const x = self.node(a);
            const y = self.node(b);
            return x.kind == .column and y.kind == .column and x.relation == y.relation and x.level == y.level and x.column == y.column;
        }

        /// get_with_clause's SEARCH and CYCLE clauses of `cte`.
        fn searchCycle(self: *const Self, printer: *Printer, cte: *const Ast.Cte) Error!void {
            if (cte.search.present) {
                try printer.add(if (cte.search.breadth) " SEARCH BREADTH FIRST BY " else " SEARCH DEPTH FIRST BY ");
                try self.nameList(printer, cte.search.columns);
                try printer.add(" SET ");
                try printer.quote(self.ident(cte.search.set).slice());
            }
            if (cte.cycle.present) {
                try printer.add(" CYCLE ");
                try self.nameList(printer, cte.cycle.columns);
                try printer.add(" SET ");
                try printer.quote(self.ident(cte.cycle.mark).slice());
                // TO / DEFAULT unless they are boolean true / false.
                if (cte.cycle.mark_value != none) {
                    const value = self.node(cte.cycle.mark_value);
                    const default = self.node(cte.cycle.mark_default);
                    const plain = value.kind == .bool_literal and value.boolean and default.kind == .bool_literal and !default.boolean;
                    if (!plain) {
                        try printer.add(" TO ");
                        try printer.expr(cte.cycle.mark_value, false);
                        try printer.add(" DEFAULT ");
                        try printer.expr(cte.cycle.mark_default, false);
                    }
                }
                try printer.add(" USING ");
                try printer.quote(self.ident(cte.cycle.path).slice());
            }
        }

        /// Column name nodes linked by `next`, quoted, comma separated.
        fn nameList(self: *const Self, printer: *Printer, head: u16) Error!void {
            var item = head;
            var first = true;
            while (item != none) : (item = self.node(item).next) {
                if (!first) try printer.add(", ");
                first = false;
                try printer.quote(self.ident(self.node(item).name).slice());
            }
        }

        fn withClause(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope) Error!void {
            if (block.cte_count == 0) return;
            if (printer.flags.indent) {
                printer.indent += indent_std;
                try printer.out.byte(' ');
            }
            for (block.ctes[0..block.cte_count], 0..) |*cte, index| {
                try printer.add(if (index != 0) ", " else if (block.recursive) "WITH RECURSIVE " else "WITH ");
                try printer.quote(self.ident(cte.name).slice());
                if (cte.columns.len != 0) {
                    try printer.out.byte('(');
                    for (self.pool.namesOf(cte.columns), 0..) |column, position| {
                        if (position != 0) try printer.add(", ");
                        try printer.quote(self.ident(column).slice());
                    }
                    try printer.out.byte(')');
                }
                // get_with_clause: CTEMaterializeAlways / Never as written.
                try printer.add(switch (cte.materialized) {
                    1 => " AS MATERIALIZED (",
                    2 => " AS NOT MATERIALIZED (",
                    else => " AS (",
                });
                if (printer.flags.indent) try printer.keyword("", 0, 0, 0);
                if (cte.dml != .none) {
                    for (self.dmls[0..self.dml_count]) |*d| {
                        if (d.start != cte.dml_start) continue;
                        try self.printDml(printer, d, scope, true, null, true, printer.indent);
                        break;
                    } else return error.UnsupportedStatement;
                } else try self.printQuery(printer, cte.query, scope, true, null, true, printer.indent);
                if (printer.flags.indent) try printer.keyword("", 0, 0, 0);
                try printer.out.byte(')');
                try self.searchCycle(printer, cte);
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
                try self.printQuery(printer, index, scope, false, result_names, col_names_visible, printer.indent);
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
            if (block.values != none and block.set_op == .none) {
                // get_simple_values_rte: a bare VALUES unless the result
                // names differ from column1...; then the query
                // transformValuesClause built, over "*VALUES*".
                if (result_names) |names| if (!self.simpleValues(index, names)) return self.valuesSelect(printer, index, names);
                return self.valuesText(printer, index);
            }
            try printer.add(if (self.is_return) "RETURN" else "SELECT");
            if (block.distinct) try printer.add(" DISTINCT");
            try self.targetList(printer, block, scope, result_names, col_names_visible);
            try self.fromClause(printer, block, scope);
            if (block.where != none) {
                try printer.keyword(" WHERE ", -indent_std, indent_std, 1);
                try printer.expr(block.where, false);
            }
            if (block.grouping_tree != none) {
                try printer.keyword(" GROUP BY ", -indent_std, indent_std, 1);
                if (block.group_distinct) try printer.add("DISTINCT ");
                var element = block.grouping_tree;
                while (element != none) : (element = self.node(element).next) {
                    if (element != block.grouping_tree) try printer.add(", ");
                    try self.groupingSet(printer, block, element, result_names, true);
                }
            } else for (block.group[0..block.group_count], 0..) |key, position| {
                if (position == 0) try printer.keyword(" GROUP BY ", -indent_std, indent_std, 1) else try printer.add(", ");
                try self.sortExpression(printer, block, key, result_names, false);
            }
            if (block.having != none) {
                try printer.keyword(" HAVING ", -indent_std, indent_std, 0);
                try printer.expr(block.having, false);
            }
        }

        /// get_rule_groupingset over one node of Select.grouping_tree.
        fn groupingSet(self: *const Self, printer: *Printer, block: *const Ast.Select, id: u16, result_names: ?*const ResultNames, omit_parens: bool) Error!void {
            const n = self.node(id);
            const kind: ast.GroupingNode = @enumFromInt(n.integer);
            const lone = n.b != none and self.node(n.b).next == none;
            const parens = kind != .simple or !omit_parens or !lone;
            switch (kind) {
                .empty => return printer.add("()"),
                .simple => {},
                .rollup => try printer.add("ROLLUP"),
                .cube => try printer.add("CUBE"),
                .sets => try printer.add("GROUPING SETS "),
                .key => return self.sortExpression(printer, block, block.group[n.column], result_names, false),
            }
            if (parens) try printer.out.byte('(');
            var item = n.b;
            while (item != none) : (item = self.node(item).next) {
                if (item != n.b) try printer.add(", ");
                try self.groupingSet(printer, block, item, result_names, kind != .sets);
            }
            if (parens) try printer.out.byte(')');
        }

        fn valuesWidth(self: *const Self, index: u16) usize {
            var width: usize = 0;
            var item = self.node(self.pool.queries[index].values).b;
            while (item != none) : (item = self.node(item).next) width += 1;
            return width;
        }

        fn valuesLabel(column: usize, out: *[24]u8) []const u8 {
            return std.fmt.bufPrint(out, "column{d}", .{column + 1}) catch unreachable;
        }

        fn simpleValues(self: *const Self, index: u16, names: *const ResultNames) bool {
            const width = self.valuesWidth(index);
            var label: [24]u8 = undefined;
            for (0..@min(width, names.count)) |column| {
                if (!std.mem.eql(u8, names.name(names.ptr, column), valuesLabel(column, &label))) return false;
            }
            return true;
        }

        /// SELECT column1 [AS name], ... FROM (VALUES ...) "*VALUES*".
        fn valuesSelect(self: *const Self, printer: *Printer, index: u16, names: *const ResultNames) Error!void {
            try printer.add("SELECT");
            var label: [24]u8 = undefined;
            for (0..self.valuesWidth(index)) |column| {
                if (column == 0) {
                    try printer.add(" ");
                } else {
                    try printer.add(", ");
                    if (printer.flags.indent) try printer.keyword("", -indent_std, indent_std, indent_var);
                }
                const own = valuesLabel(column, &label);
                try printer.add(own);
                const name = if (column < names.count) names.name(names.ptr, column) else "";
                if (name.len != 0 and !std.mem.eql(u8, name, own)) {
                    try printer.add(" AS ");
                    try printer.quote(name);
                }
            }
            try printer.keyword(" FROM ", -indent_std, indent_std, 2);
            try printer.out.byte('(');
            try self.valuesText(printer, index);
            try printer.add(") \"*VALUES*\"");
        }

        fn valuesText(self: *const Self, printer: *Printer, index: u16) Error!void {
            return self.printRows(printer, self.pool.queries[index].values);
        }

        /// get_values_def over the rows from `first_row_id`.
        fn printRows(self: *const Self, printer: *Printer, first_row_id: u16) Error!void {
            try printer.add("VALUES ");
            var row = first_row_id;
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
                    try printer.exprTop(item, false);
                }
                try printer.out.byte(')');
            }
        }

        /// get_target_list with wrapColumn 0: every column after the
        /// first starts a new line.
        fn targetList(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, result_names: ?*const ResultNames, col_names_visible: bool) Error!void {
            var column: usize = 0;
            _ = scope;
            for (block.targets[0..block.count]) |*target| {
                // Analysis expanded every star.
                if (target.star) return error.UnsupportedStatement;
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
            if (n.kind == .column and n.star) {
                // A whole-row Var has no attname (get_variable).
                try printer.exprTop(id, true);
            } else if (n.kind == .column) {
                try printer.variable(n, &scratch);
                attname = scratch.slice();
            } else if (self.lostReference(n) != null and !self.env.stored_form) {
                try printer.lostText(n, &scratch);
                attname = scratch.slice();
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
                if (attname) |written| if (n.kind == .column) break :blk written;
                break :blk self.figureColname(id, &name_buffer);
            };
            if (!self.is_return and colname.len != 0 and (attname == null or !std.mem.eql(u8, attname.?, colname))) {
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
            return self.fromList(printer, block, scope, " FROM ");
        }

        /// get_from_clause.
        fn fromList(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, prefix: []const u8) Error!void {
            for (scope.tops[0..scope.top_count], 0..) |top, position| {
                if (position == 0) {
                    try printer.keyword(prefix, -indent_std, indent_std, 2);
                } else {
                    try printer.add(", ");
                    try printer.keyword("", -indent_std, indent_std, indent_var);
                }
                try self.fromNode(printer, block, scope, top);
            }
        }

        /// get_from_clause_item: an entry, or a JOIN entry's operands
        /// joined (left-deep, a nested right operand parenthesized).
        fn fromNode(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, at: u8) Error!void {
            const rte = &scope.rtes[at];
            if (rte.kind != .join) return self.fromItem(printer, block, scope, at);
            const item = &block.items[rte.item];
            // NATURAL without a shared column is a join without quals.
            const merged = rte.using_count != 0;
            const right_join = scope.rtes[rte.right].kind == .join;
            const paren_right = printer.flags.paren and right_join;
            if (!printer.flags.paren) try printer.out.byte('(');
            try self.fromNode(printer, block, scope, rte.left);
            const word: []const u8 = switch (item.join) {
                .inner, .first => if (item.on != none or merged) " JOIN " else " CROSS JOIN ",
                .cross => " CROSS JOIN ",
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .full => " FULL JOIN ",
            };
            try printer.keyword(word, -indent_std, indent_std, indent_join);
            if (paren_right) try printer.out.byte('(');
            try self.fromNode(printer, block, scope, rte.right);
            if (paren_right) try printer.out.byte(')');
            if (merged) {
                // Both operands' columns are read; a lost one has no form
                // here (the ALTER refuses).
                if (self.env.read != null or self.env.lost != null) for (0..rte.using_count) |k| try self.noteColumn(scope, at, k);
                // The names set_using_names assigned.
                try printer.add(" USING (");
                for (scope.using_names[rte.using_first..][0..rte.using_count], 0..) |*name, position| {
                    if (position != 0) try printer.add(", ");
                    try printer.quote(name.slice());
                }
                try printer.out.byte(')');
                if (rte.using_alias.len != 0) {
                    try printer.add(" AS ");
                    try printer.quote(rte.using_alias.slice());
                }
            } else if (item.on != none) {
                try printer.add(" ON ");
                if (!printer.flags.paren) try printer.out.byte('(');
                try printer.expr(item.on, false);
                if (!printer.flags.paren) try printer.out.byte(')');
            } else if (item.join != .inner and item.join != .cross and item.join != .first) try printer.add(" ON TRUE");
            if (!printer.flags.paren) try printer.out.byte(')');
        }

        /// LATERAL as written: the subquery reads this level's items (an
        /// aliased join group is marked LATERAL by the parser alone).
        fn reachesLevel(item: *const Ast.FromItem) bool {
            return item.lateral and !item.join_alias;
        }

        fn fromItem(self: *const Self, printer: *Printer, block: *const Ast.Select, scope: *const Scope, at: u8) Error!void {
            const rte = &scope.rtes[at];
            const item = &block.items[rte.item];
            // get_rte_alias: a user's alias always prints.
            var print_alias = item.alias != null and (!rte.generated or rte.user_alias.len != 0);
            const renamed = try self.columnsRenamed(scope, at);
            switch (rte.kind) {
                .relation, .old, .new => {
                    if (item.only) try printer.add("ONLY ");
                    if (!rte.relation.visible) {
                        try printer.quote(rte.relation.schema);
                        try printer.out.byte('.');
                    }
                    try printer.quote(rte.relation.name);
                    // get_rte_alias: a written alias, column aliases to
                    // print, or a name set_rtable_names had to change.
                    if (renamed or !std.mem.eql(u8, displayName(rte), rte.relation.name)) print_alias = true;
                },
                .query => {
                    if (item.join_alias) {
                        // `(a JOIN b ...) alias`: the group's items are
                        // this level's in PostgreSQL; its block prints
                        // only its FROM clause.
                        try self.joinGroupText(printer, rte.query, scope);
                    } else {
                        if (reachesLevel(item)) try printer.add("LATERAL ");
                        try printer.out.byte('(');
                        try self.printQuery(printer, rte.query, scope, !reachesLevel(item), null, true, printer.indent);
                        try printer.out.byte(')');
                    }
                    print_alias = true;
                },
                .values => {
                    // A subquery that is a VALUES list: get_basic_select_query
                    // starts it with the pretty indent's space.
                    if (reachesLevel(item)) try printer.add("LATERAL ");
                    try printer.out.byte('(');
                    if (printer.flags.indent) try printer.out.byte(' ');
                    var values_scope: Scope = .{};
                    try self.blockScope(&self.pool.queries[rte.query], scope, !reachesLevel(item), &values_scope);
                    var inner: Printer = .{ .rules = self, .out = printer.out, .flags = printer.flags, .indent = printer.indent, .varprefix = true, .scope = &values_scope };
                    try self.valuesText(&inner, rte.query);
                    try printer.out.byte(')');
                    print_alias = true;
                },
                .cte => {
                    try printer.quote(self.ident(item.name).slice());
                    print_alias = renamed or !types.same(displayName(rte), self.ident(item.name).slice());
                },
                .function => {
                    try self.functionItem(printer, rte, item.lateral);
                    // get_rte_alias: a function entry always prints it.
                    print_alias = true;
                },
                .table_func => {
                    if (item.lateral) try printer.add("LATERAL ");
                    if (self.node(rte.call).func == .xmltable) try self.xmlTableText(printer, rte) else try self.jsonTableText(printer, rte);
                },
                .join => unreachable,
            }
            if (print_alias) {
                try printer.out.byte(' ');
                try printer.quote(displayName(rte));
                // A stored text marks an alias set_rtable_names made up.
                if (self.env.stored_form and rte.kind == .relation) {
                    const own = if (item.alias != null and !rte.generated) self.ident(item.alias.?) else rte.user_alias;
                    const base = if (item.alias == null or (rte.generated and rte.user_alias.len == 0)) rte.relation.name else own.slice();
                    if (!std.mem.eql(u8, displayName(rte), base)) {
                        const user = if (item.alias == null or (rte.generated and rte.user_alias.len == 0)) "" else own.slice();
                        if (std.mem.indexOf(u8, user, "*/") != null) return error.UnsupportedStatement;
                        try printer.add(" " ++ generated_alias);
                        if (user.len != 0) {
                            try printer.out.byte(' ');
                            try printer.add(user);
                        }
                        try printer.add("*/");
                    }
                }
            }
            if (rte.kind == .function) return self.functionAliases(printer, scope, at);
            // set_relation_column_names' printaliases: written column
            // aliases, or names that had to change.
            if (item.column_aliases != none or renamed) {
                try printer.out.byte('(');
                var slots: [max_alias_slots]AliasSlot = undefined;
                var count: usize = 0;
                if (rte.kind == .query and item.join_alias) {
                    var inner: Scope = .{};
                    try self.blockScope(&self.pool.queries[rte.query], scope, true, &inner);
                    if (inner.top_count != 1) return error.UnsupportedStatement;
                    try self.aliasSlots(&inner, inner.tops[0], &slots, &count);
                } else try self.leafSlots(rte, &slots, &count);
                try self.aliasNames(printer, scope, at, slots[0..count]);
                try printer.out.byte(')');
            }
            // get_tablesample_def: after any alias.
            if (item.sample_method != 0 and item.sample_percent != none) {
                try printer.add(if (item.sample_method == 1) " TABLESAMPLE bernoulli (" else " TABLESAMPLE system (");
                try printer.expr(self.node(item.sample_percent).b, false);
                try printer.out.byte(')');
                if (item.sample_seed != none) {
                    try printer.add(" REPEATABLE (");
                    try printer.expr(item.sample_seed, false);
                    try printer.out.byte(')');
                }
            }
        }

        /// get_from_clause_item's RTE_FUNCTION: one function as its call
        /// (unless a column definition list and WITH ORDINALITY need
        /// ROWS FROM), unnests alone collapsed into UNNEST(...), else
        /// ROWS FROM(...).
        fn functionItem(self: *const Self, printer: *Printer, rte: *const Rte, lateral: bool) Error!void {
            if (lateral) try printer.add("LATERAL ");
            var funcs: [max_rtfuncs]RtFunc = undefined;
            const count = try self.rtFuncs(rte, &funcs);
            if (count == 1 and !(rte.coldefs and rte.ordinality)) {
                try self.fromCall(printer, rte.call);
            } else {
                var all_unnest = !rte.coldefs;
                for (funcs[0..count]) |f| all_unnest = all_unnest and f.unnest and f.coldefs == none;
                if (all_unnest) {
                    try printer.add("UNNEST(");
                    for (funcs[0..count], 0..) |f, position| {
                        if (position != 0) try printer.add(", ");
                        try printer.expr(if (f.arg != none) f.arg else self.node(f.call).b, true);
                    }
                    try printer.out.byte(')');
                } else {
                    try printer.add("ROWS FROM(");
                    for (funcs[0..count], 0..) |f, position| {
                        if (position != 0) try printer.add(", ");
                        if (f.arg != none) {
                            try printer.add("unnest(");
                            try printer.expr(f.arg, true);
                            try printer.out.byte(')');
                        } else try self.fromCall(printer, f.call);
                        if (f.coldefs != none) {
                            try printer.add(" AS ");
                            try self.coldefList(printer, f.coldefs);
                        }
                    }
                    try printer.out.byte(')');
                }
            }
            if (rte.ordinality) try printer.add(" WITH ORDINALITY");
        }

        /// get_xmltable: XMLTABLE([XMLNAMESPACES (uri AS name | DEFAULT
        /// uri, ...), ](row) PASSING (document) COLUMNS name type
        /// [DEFAULT (expr)] [PATH (expr)] [NOT NULL], ...).
        fn xmlTableText(self: *const Self, printer: *Printer, rte: *const Rte) Error!void {
            const table = self.node(rte.call);
            try printer.add("XMLTABLE(");
            var first = true;
            var entry = table.b;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                if (n.func != .xmltable_namespace) continue;
                try printer.add(if (first) "XMLNAMESPACES (" else ", ");
                first = false;
                if (n.integer == 1) {
                    try printer.add("DEFAULT ");
                    try printer.expr(n.b, true);
                } else {
                    try printer.expr(n.b, true);
                    try printer.add(" AS ");
                    const name = self.ident(n.name);
                    try printer.quote(name.slice());
                }
            }
            if (!first) try printer.add("), ");
            try printer.out.byte('(');
            try printer.expr(table.c, true);
            try printer.add(") PASSING (");
            try printer.expr(table.a, true);
            try printer.out.byte(')');
            first = true;
            entry = table.b;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                if (n.func != .xmltable_column) continue;
                try printer.add(if (first) " COLUMNS " else ", ");
                first = false;
                const name = self.ident(n.name);
                try printer.quote(name.slice());
                try printer.out.byte(' ');
                const spec = ast.XmlTableColumn.decode(n.integer);
                if (spec.ordinality) {
                    try printer.add("FOR ORDINALITY");
                    continue;
                }
                try formatType(try castTarget(n), castTypmod(n), printer.out);
                if (n.b != none) {
                    try printer.add(" DEFAULT (");
                    try printer.expr(n.b, true);
                    try printer.out.byte(')');
                }
                if (n.a != none) {
                    try printer.add(" PATH (");
                    try printer.expr(n.a, true);
                    try printer.out.byte(')');
                }
                if (spec.not_null) try printer.add(" NOT NULL");
            }
            try printer.out.byte(')');
        }

        /// get_json_table: JSON_TABLE(context, path AS name [PASSING
        /// value AS name, ...] COLUMNS (...) [ERROR ON ERROR]); unnamed
        /// paths take json_table_path_N (generateJsonTablePathName: the
        /// root first, then the NESTED levels depth first).
        fn jsonTableText(self: *const Self, printer: *Printer, rte: *const Rte) Error!void {
            const table = self.node(rte.call);
            try printer.add("JSON_TABLE(");
            printer.shift(indent_var);
            try printer.keyword("", 0, 0, 0);
            try printer.expr(table.a, true);
            try printer.add(", ");
            try self.jsonPathText(printer, table.c);
            try printer.add(" AS ");
            var generated: usize = 0;
            var root: ?Name = null;
            var entry = table.b;
            while (entry != none) : (entry = self.node(entry).next) {
                if (self.node(entry).func == .json_table_path_name) root = self.ident(self.node(entry).name);
            }
            const root_name = root orelse try jsonPathName(&generated);
            try printer.quote(root_name.slice());
            var passing = false;
            entry = table.b;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                if (n.func != .json_table_passing) continue;
                if (passing) try printer.add(", ") else {
                    try printer.out.byte(' ');
                    try printer.keyword("PASSING ", 0, 0, 0);
                    printer.shift(indent_var);
                }
                passing = true;
                try printer.keyword("", 0, 0, 0);
                try printer.expr(n.b, false);
                try printer.add(" AS ");
                const name = self.ident(n.name);
                try printer.quote(name.slice());
            }
            if (passing) printer.shift(-indent_var);
            try self.jsonTableColumnsText(printer, table.b, &generated);
            // The top-level ON ERROR prints unless EMPTY [ARRAY].
            if (table.integer & 1 != 0) try printer.add(" ERROR ON ERROR");
            printer.shift(-indent_var);
            try printer.keyword(")", 0, 0, 0);
        }

        fn jsonPathName(generated: *usize) Error!Name {
            var out: Name = .{};
            const text = std.fmt.bufPrint(&out.bytes, "json_table_path_{d}", .{generated.*}) catch return error.UnsupportedStatement;
            out.len = text.len;
            generated.* += 1;
            return out;
        }

        /// get_json_table_columns: a level's columns, then its NESTED
        /// levels (get_json_table_nested_columns).
        fn jsonTableColumnsText(self: *const Self, printer: *Printer, first: u16, generated: *usize) Error!void {
            try printer.out.byte(' ');
            try printer.keyword("COLUMNS (", 0, 0, 0);
            printer.shift(indent_var);
            var comma = false;
            var entry = first;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                if (n.func != .json_table_column) continue;
                if (comma) try printer.add(", ");
                comma = true;
                try printer.keyword("", 0, 0, 0);
                try self.jsonColumnText(printer, n);
            }
            entry = first;
            while (entry != none) : (entry = self.node(entry).next) {
                const n = self.node(entry);
                if (n.func != .json_table_nested) continue;
                if (comma) try printer.out.byte(',');
                comma = true;
                try printer.out.byte(' ');
                try printer.keyword("NESTED PATH ", 0, 0, 0);
                try self.jsonPathText(printer, n.c);
                try printer.add(" AS ");
                const name = if (n.name.len != 0) self.ident(n.name) else try jsonPathName(generated);
                try printer.quote(name.slice());
                try self.jsonTableColumnsText(printer, n.b, generated);
            }
            printer.shift(-indent_var);
            try printer.keyword(")", 0, 0, 0);
        }

        /// One JSON_TABLE column: `name FOR ORDINALITY`, or its type,
        /// EXISTS or (JSON_QUERY of a string type) FORMAT JSON, its path
        /// (`$."name"` when none is written) and get_json_expr_options.
        fn jsonColumnText(self: *const Self, printer: *Printer, n: *const ast.Node) Error!void {
            const name = self.ident(n.name);
            try printer.quote(name.slice());
            try printer.out.byte(' ');
            const spec = ast.JsonTableColumn.decode(n.integer);
            if (spec.kind == .ordinality) return printer.add("FOR ORDINALITY");
            const column_type = try self.jsonColumnType(n);
            if (column_type.domain) {
                const type_name = self.ident(n.qualifier);
                try printer.quote(type_name.slice());
            } else try formatType(column_type.oid, column_type.typmod, printer.out);
            var default_behavior: ast.JsonTableColumn.Behavior = .null_value;
            var json_query = false;
            if (spec.kind == .exists) {
                try printer.add(" EXISTS");
                default_behavior = .false_value;
            } else {
                // isCompositeType or a FORMAT / WRAPPER / QUOTES clause:
                // JSON_QUERY (parse_jsontable.c).
                const oid = column_type.oid;
                json_query = spec.format_json or spec.wrapper != .unspecified or spec.quotes != .unspecified or
                    oid == R.JSON or oid == R.JSONB or oid == R.RECORD or R.arrayElement(oid) != null;
                if (json_query and (oid == R.TEXT or oid == R.VARCHAR or oid == R.BPCHAR or oid == R.NAME)) try printer.add(" FORMAT JSON");
            }
            try printer.add(" PATH ");
            if (n.a != none) try self.jsonPathText(printer, n.a) else {
                // transformJsonTableColumn's default path: $."name".
                var path: [2 + 2 * @as(usize, config.name_bytes) + 2]u8 = undefined;
                var len: usize = 0;
                for ("$.\"") |c| {
                    path[len] = c;
                    len += 1;
                }
                for (name.slice()) |c| {
                    if (c < 0x20) return error.UnsupportedStatement;
                    if (c == '"' or c == '\\') {
                        path[len] = '\\';
                        len += 1;
                    }
                    path[len] = c;
                    len += 1;
                }
                path[len] = '"';
                len += 1;
                try jsonPathCanonical(printer, path[0..len]);
            }
            if (json_query) {
                try printer.add(switch (spec.wrapper) {
                    .conditional => " WITH CONDITIONAL WRAPPER",
                    .unconditional => " WITH UNCONDITIONAL WRAPPER",
                    else => " WITHOUT WRAPPER",
                });
                try printer.add(if (spec.quotes == .omit) " OMIT QUOTES" else " KEEP QUOTES");
            }
            try jsonBehaviorText(printer, spec.on_empty, n.b, default_behavior, " ON EMPTY");
            try jsonBehaviorText(printer, spec.on_error, n.c, default_behavior, " ON ERROR");
        }

        /// get_json_behavior, when the behavior is not the default.
        fn jsonBehaviorText(printer: *Printer, written: ast.JsonTableColumn.Behavior, behavior_expr: u16, default_behavior: ast.JsonTableColumn.Behavior, on: []const u8) Error!void {
            const behavior = if (written == .unspecified) default_behavior else written;
            if (behavior == default_behavior) return;
            try printer.add(switch (behavior) {
                .null_value, .unspecified => " NULL",
                .error_value => " ERROR",
                .empty_array => " EMPTY ARRAY",
                .empty_object => " EMPTY OBJECT",
                .default_value => " DEFAULT ",
                .true_value => " TRUE",
                .false_value => " FALSE",
                .unknown => " UNKNOWN",
            });
            if (behavior == .default_value) {
                if (behavior_expr == none) return error.UnsupportedStatement;
                try printer.expr(behavior_expr, false);
            }
            try printer.add(on);
        }

        /// A jsonpath constant (get_const_expr, no label): its canonical
        /// text (jsonpath_out of jsonpath_in).
        fn jsonPathText(self: *const Self, printer: *Printer, id: u16) Error!void {
            const n = self.node(id);
            if (n.kind != .text_literal) return error.UnsupportedStatement;
            var text_buffer: [256]u8 = undefined;
            if (n.text.len > text_buffer.len) return error.UnsupportedStatement;
            lexer.decodeQuoted(self.source, n.text, &text_buffer);
            return jsonPathCanonical(printer, text_buffer[0..n.text.len]);
        }

        fn jsonPathCanonical(printer: *Printer, text: []const u8) Error!void {
            var value_buffer: [Io.format_bytes]u8 = undefined;
            const output = try printer.typedText(R.JSONPATH, text, &value_buffer);
            try printer.out.literal(output, printer.rules.env.escape_backslash);
        }

        /// get_func_expr's call in FROM: a user function qualified when
        /// its name alone would not find it.
        fn fromCall(self: *const Self, printer: *Printer, call: u16) Error!void {
            const n = self.node(call);
            if (self.syntaxCall(call)) {
                // get_rule_expr_funccall: what does not look like a
                // function call is wrapped in a CAST to its own type.
                const inner = if (n.kind == .cast and typeOf(self.node(n.a)) == typeOf(n) and castTypmod(n) == typmodOf(self.node(n.a))) n.a else call;
                if (self.looksLikeFunction(inner)) return printer.expr(inner, false);
                try printer.add("CAST(");
                try printer.expr(inner, false);
                try printer.add(" AS ");
                try formatType(typeOf(n), typmodOf(n), printer.out);
                return printer.add(")");
            }
            if (!self.builtinSrf(call)) {
                var result: FromFunction = .{};
                try self.userFunction(call, &result);
                if (!result.visible) {
                    try printer.quote(result.schema);
                    try printer.out.byte('.');
                }
            }
            try printer.quote(self.ident(n.name).slice());
            try printer.out.byte('(');
            var arg = n.b;
            var position: usize = 0;
            while (arg != none) : (arg = self.node(arg).next) {
                if (position != 0) try printer.add(", ");
                position += 1;
                try printer.expr(arg, true);
            }
            try printer.out.byte(')');
        }

        /// get_from_clause_coldeflist: `(name type, ...)`, the names as
        /// assigned (`scope`) or as written.
        fn columnDefinitions(self: *const Self, printer: *Printer, scope: ?*const Scope, rte: *const Rte, at: u8) Error!void {
            try printer.out.byte('(');
            var alias = rte.aliases;
            var column: usize = 0;
            while (alias != none) : (alias = self.node(alias).next) {
                if (column != 0) try printer.add(", ");
                const coldef = self.node(alias);
                var name: Name = self.ident(coldef.name);
                if (scope) |level| try self.columnName(level, at, column, &name);
                try printer.quote(name.slice());
                try printer.out.byte(' ');
                try formatType(try castTarget(coldef), castTypmod(coldef), printer.out);
                column += 1;
            }
            try printer.out.byte(')');
        }

        /// get_from_clause_coldeflist inside ROWS FROM: a function's own
        /// column definitions, named as written.
        fn coldefList(self: *const Self, printer: *Printer, first: u16) Error!void {
            try printer.out.byte('(');
            var coldef = first;
            while (coldef != none) : (coldef = self.node(coldef).next) {
                if (coldef != first) try printer.add(", ");
                const n = self.node(coldef);
                try printer.quote(self.ident(n.name).slice());
                try printer.out.byte(' ');
                try formatType(try castTarget(n), castTypmod(n), printer.out);
            }
            try printer.out.byte(')');
        }

        /// A function entry's column list: the column definitions of a
        /// lone call that has them, else every column's assigned name
        /// (printaliases is always true for a function).
        fn functionAliases(self: *const Self, printer: *Printer, scope: *const Scope, at: u8) Error!void {
            const rte = &scope.rtes[at];
            if (rte.coldefs and !rte.ordinality) return self.columnDefinitions(printer, scope, rte, at);
            var slots: [max_alias_slots]AliasSlot = undefined;
            var count: usize = 0;
            try self.functionSlots(rte, &slots, &count);
            try printer.out.byte('(');
            try self.aliasNames(printer, scope, at, slots[0..count]);
            try printer.out.byte(')');
        }

        /// The columns of a function entry: a function returning a table's
        /// row type has the columns an ALTER TABLE of that table adds, and
        /// loses those it drops (Relation.added, dropped).
        fn functionSlots(self: *const Self, rte: *const Rte, slots: *[max_alias_slots]AliasSlot, count: *usize) Error!void {
            var funcs: [max_rtfuncs]RtFunc = undefined;
            const function_count = try self.rtFuncs(rte, &funcs);
            var column: usize = 0;
            for (funcs[0..function_count]) |f| {
                var result: FromFunction = .{};
                try self.rtFuncResult(f, &result);
                const table = result.kind == .rowtype;
                for (0..try self.rtFuncWidth(f, &result)) |own| {
                    try pushSlot(slots, count, .{ .column = @intCast(column), .gone = table and result.rowtype.gone(own) });
                    column += 1;
                }
                if (table) for (result.rowtype.added) |name| try pushSlot(slots, count, .{ .added = name });
            }
            while (column < rte.width) : (column += 1) try pushSlot(slots, count, .{ .column = @intCast(column) });
        }

        /// A column of an entry's alias list: one the entry has (`column`),
        /// or one an ADD COLUMN is about to append (`added`).
        const AliasSlot = struct { column: u16 = 0, gone: bool = false, added: []const u8 = "" };

        const max_alias_slots = @as(usize, config.columns) + 72;

        fn pushSlot(slots: *[max_alias_slots]AliasSlot, count: *usize, slot: AliasSlot) Error!void {
            if (count.* == slots.len) return error.UnsupportedStatement;
            slots[count.*] = slot;
            count.* += 1;
        }

        fn leafSlots(self: *const Self, rte: *const Rte, slots: *[max_alias_slots]AliasSlot, count: *usize) Error!void {
            if (rte.kind == .function and !rte.coldefs) return self.functionSlots(rte, slots, count);
            const table = rte.kind == .relation;
            for (0..rte.width) |column| try pushSlot(slots, count, .{ .column = @intCast(column), .gone = table and rte.relation.gone(column) });
            if (table) for (rte.relation.added) |name| try pushSlot(slots, count, .{ .added = name });
        }

        /// The columns of entry `at` as expandRTE will list them after
        /// the ALTER TABLE being written for: a join's merged columns,
        /// then its left and right operands' others, each operand's added
        /// columns after its own.
        fn aliasSlots(self: *const Self, scope: *const Scope, at: u8, slots: *[max_alias_slots]AliasSlot, count: *usize) Error!void {
            const rte = &scope.rtes[at];
            if (rte.kind != .join) return self.leafSlots(rte, slots, count);
            const merged = try self.usingCount(scope, at);
            for (0..merged) |k| try pushSlot(slots, count, .{ .column = @intCast(k) });
            var position = merged;
            var scratch: Name = .{};
            for ([_]u8{ rte.left, rte.right }) |side| {
                const first = count.*;
                try self.aliasSlots(scope, side, slots, count);
                var kept = first;
                for (first..count.*) |index| {
                    var slot = slots[index];
                    if (slot.added.len == 0) {
                        const info = try self.columnOf(scope, side, slot.column, &scratch);
                        if (merged != 0 and try self.isUsing(scope, at, info.name)) continue;
                        slot.column = @intCast(position);
                        position += 1;
                    }
                    slots[kept] = slot;
                    kept += 1;
                }
                count.* = kept;
            }
        }

        /// An alias list: the entry's own columns by their assigned names
        /// (a dropped one left out), an added column by its own name made
        /// unique against them (make_colname_unique).
        fn aliasNames(self: *const Self, printer: *Printer, scope: *const Scope, at: u8, slots: []const AliasSlot) Error!void {
            const max_added = 8;
            var given: [max_added]Name = undefined;
            var given_count: usize = 0;
            var first = true;
            for (slots) |*slot| {
                if (slot.gone) continue;
                if (!first) try printer.add(", ");
                first = false;
                var name: Name = .{};
                if (slot.added.len == 0) {
                    try self.columnName(scope, at, slot.column, &name);
                    try printer.quote(name.slice());
                    continue;
                }
                if (given_count == max_added) return error.UnsupportedStatement;
                var base: Name = .{};
                base.len = @min(slot.added.len, base.bytes.len);
                @memcpy(base.bytes[0..base.len], slot.added[0..base.len]);
                name = base;
                var number: usize = 0;
                while (try self.aliasTaken(scope, at, name.slice(), slots, given[0..given_count])) {
                    number += 1;
                    if (number == 10000) return error.UnsupportedStatement;
                    var digits: [8]u8 = undefined;
                    const suffix = std.fmt.bufPrint(&digits, "_{d}", .{number}) catch return error.UnsupportedStatement;
                    name = base;
                    const keep = @min(name.len, name.bytes.len - suffix.len);
                    @memcpy(name.bytes[keep..][0..suffix.len], suffix);
                    name.len = keep + suffix.len;
                }
                given[given_count] = name;
                given_count += 1;
                try printer.quote(name.slice());
            }
        }

        fn aliasTaken(self: *const Self, scope: *const Scope, at: u8, name: []const u8, slots: []const AliasSlot, given: []const Name) Error!bool {
            if (!columnNameFree(scope, at, name, null)) return true;
            var printed: Name = .{};
            for (slots) |*slot| {
                if (slot.gone or slot.added.len != 0) continue;
                try self.columnName(scope, at, slot.column, &printed);
                if (std.mem.eql(u8, printed.slice(), name)) return true;
            }
            for (given) |*other| if (std.mem.eql(u8, other.slice(), name)) return true;
            return false;
        }

        /// An aliased join group's tree, parenthesized (its alias follows).
        fn joinGroupText(self: *const Self, printer: *Printer, index: u16, parent: *const Scope) Error!void {
            const block = &self.pool.queries[index];
            var scope: Scope = .{};
            try self.blockScope(block, parent, true, &scope);
            if (scope.top_count != 1) return error.UnsupportedStatement;
            var inner: Printer = .{ .rules = self, .out = printer.out, .flags = printer.flags, .indent = printer.indent, .varprefix = true, .scope = &scope };
            // One pair of parentheses: a join prints its own when not
            // pretty (PRETTY_PAREN).
            const own = printer.flags.paren or scope.rtes[scope.tops[0]].kind != .join;
            if (own) try printer.out.byte('(');
            try self.fromNode(&inner, block, &scope, scope.tops[0]);
            printer.indent = inner.indent;
            if (own) try printer.out.byte(')');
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

        /// A column as nodeToString's VAR names it.
        pub const Attribute = struct { number: usize = 0, collation: u32 = 0 };

        /// nodeToString of a boolean expression over `owner`'s row
        /// (pg_policy.polqual): built-in operators and AND, OR and NOT over
        /// columns, text, integer and boolean constants and built-in
        /// collations; UnsupportedStatement for any other tree.
        pub fn nodeTree(env: *const Env, pool: *Ast.Pool, source: []const u8, id: u16, owner: Owner, attribute: *const fn (*const Relation, usize) Attribute, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            var scope: Scope = .{};
            var rte: Rte = .{ .relation = owner.relation, .width = owner.relation.width };
            const length = @min(owner.relation.name.len, config.name_bytes);
            @memcpy(rte.refname.bytes[0..length], owner.relation.name[0..length]);
            rte.refname.len = length;
            try addRte(&scope, rte);
            var root = id;
            try self.expr(&scope, root);
            try self.coerceBool(&root);
            const tree: Tree = .{ .rules = &self, .scope = &scope, .attribute = attribute, .out = out };
            _ = try tree.node(root);
        }

        const Tree = struct {
            rules: *const Self,
            scope: *const Scope,
            attribute: *const fn (*const Relation, usize) Attribute,
            out: *Out,

            const Collated = struct { oid: u32 = 0, state: collation.State = .none };

            /// " :name value".
            fn field(self: *const Tree, name: []const u8, value: i64) Error!void {
                try self.out.add(" :");
                try self.out.add(name);
                try self.out.byte(' ');
                try self.out.number(value);
            }

            fn node(self: *const Tree, id: u16) Error!Collated {
                const n = self.rules.node(id);
                if (!n.collate_clause) return self.bare(id);
                const oid = switch (try self.rules.collationRef(n)) {
                    .builtin => |index| collation.oids[index],
                    .named => return error.UnsupportedStatement,
                };
                try self.out.add("{COLLATEEXPR :arg ");
                _ = try self.bare(id);
                try self.field("collOid", oid);
                try self.out.add(" :location -1}");
                return .{ .oid = oid, .state = .explicit };
            }

            fn bare(self: *const Tree, id: u16) Error!Collated {
                const n = self.rules.node(id);
                const oid = typeOf(n);
                switch (n.kind) {
                    .column => {
                        if (n.star or n.level != 0 or n.relation != 0) return error.UnsupportedStatement;
                        const relation = &self.scope.rtes[0].relation;
                        const attribute = self.attribute(relation, n.column);
                        try self.out.add("{VAR :varno 1");
                        try self.field("varattno", @intCast(attribute.number));
                        try self.field("vartype", oid);
                        try self.field("vartypmod", typmodOf(n));
                        try self.field("varcollid", attribute.collation);
                        try self.out.add(" :varnullingrels (b) :varlevelsup 0 :varreturningtype 0 :varnosyn 1");
                        try self.field("varattnosyn", @intCast(attribute.number));
                        try self.out.add(" :location -1}");
                        return .{ .oid = attribute.collation, .state = if (attribute.collation != 0) .implicit else .none };
                    },
                    .text_literal => return self.text(n, oid),
                    // 'x'::text is a constant of the type (coerce_type).
                    .cast => {
                        if (oid != R.TEXT or n.typmod >= 0 or n.a == none or self.rules.node(n.a).kind != .text_literal) return error.UnsupportedStatement;
                        return self.text(self.rules.node(n.a), oid);
                    },
                    .int_literal => {
                        if (oid != R.INT4) return error.UnsupportedStatement;
                        try self.word(oid, 4, @bitCast(n.integer));
                        return .{};
                    },
                    .bool_literal => {
                        try self.word(oid, 1, @intFromBool(n.boolean));
                        return .{};
                    },
                    .binary => {
                        const name = try opName(n);
                        const left = typeOf(self.rules.node(n.a));
                        const right = typeOf(self.rules.node(n.b));
                        const op = for (&operator_catalog.operators) |*candidate| {
                            if (candidate.left == left and candidate.right == right and std.mem.eql(u8, candidate.name, name)) break candidate;
                        } else return error.UnsupportedStatement;
                        if (n.integer == user_call) return error.UnsupportedStatement;
                        // The collations come before the arguments, which
                        // decide them.
                        const start = self.out.len;
                        var merged: collation.Merge = .{};
                        for ([_]u16{ n.a, n.b }) |arg| {
                            const found = try self.node(arg);
                            merged.add(found.oid, found.state) catch return error.UnsupportedStatement;
                        }
                        if (merged.state == .conflict) return error.UnsupportedStatement;
                        self.out.len = start;
                        const collated = collation.collatable(n.ty);
                        try self.out.add("{OPEXPR");
                        try self.field("opno", op.oid);
                        try self.field("opfuncid", op.function_oid);
                        try self.field("opresulttype", op.result);
                        try self.out.add(" :opretset false");
                        try self.field("opcollid", if (collated) merged.oid else 0);
                        try self.field("inputcollid", merged.oid);
                        try self.out.add(" :args (");
                        _ = try self.node(n.a);
                        try self.out.byte(' ');
                        _ = try self.node(n.b);
                        try self.out.add(") :location -1}");
                        return if (collated) .{ .oid = merged.oid, .state = merged.state } else .{};
                    },
                    .and_op, .or_op => {
                        try self.out.add(if (n.kind == .and_op) "{BOOLEXPR :boolop and :args (" else "{BOOLEXPR :boolop or :args (");
                        try self.chain(id, n.kind);
                        try self.out.add(") :location -1}");
                        return .{};
                    },
                    .not_op => {
                        try self.out.add("{BOOLEXPR :boolop not :args (");
                        _ = try self.node(n.a);
                        try self.out.add(") :location -1}");
                        return .{};
                    },
                    else => return error.UnsupportedStatement,
                }
            }

            /// makeAndExpr / makeOrExpr: a chain is flat on its left.
            fn chain(self: *const Tree, id: u16, kind: ast.NodeKind) Error!void {
                const n = self.rules.node(id);
                if (self.rules.node(n.a).kind == kind) try self.chain(n.a, kind) else _ = try self.node(n.a);
                try self.out.byte(' ');
                _ = try self.node(n.b);
            }

            /// A by-value constant: its Datum's eight bytes.
            fn word(self: *const Tree, oid: u32, size: i64, value: u64) Error!void {
                try self.out.add("{CONST");
                try self.field("consttype", oid);
                try self.out.add(" :consttypmod -1 :constcollid 0");
                try self.field("constlen", size);
                try self.out.add(" :constbyval true :constisnull false :location -1");
                try self.field("constvalue", size);
                try self.bytes(std.mem.asBytes(&std.mem.nativeToLittle(u64, value)), &.{});
            }

            /// A text constant: a varlena, its length word first.
            fn text(self: *const Tree, n: *const ast.Node, oid: u32) Error!Collated {
                if (oid != R.TEXT) return error.UnsupportedStatement;
                var buffer: [256]u8 = undefined;
                if (n.text.len > buffer.len) return error.UnsupportedStatement;
                lexer.decodeQuoted(self.rules.source, n.text, buffer[0..n.text.len]);
                const size: u32 = @intCast(n.text.len + 4);
                try self.out.add("{CONST :consttype 25 :consttypmod -1 :constcollid 100 :constlen -1 :constbyval false :constisnull false :location -1");
                try self.field("constvalue", size);
                try self.bytes(std.mem.asBytes(&std.mem.nativeToLittle(u32, size << 2)), buffer[0..n.text.len]);
                return .{ .oid = collation.default_oid, .state = .implicit };
            }

            /// outDatum: each byte a signed number.
            fn bytes(self: *const Tree, head: []const u8, rest: []const u8) Error!void {
                try self.out.add(" [ ");
                for ([_][]const u8{ head, rest }) |part| for (part) |c| {
                    try self.out.number(@as(i8, @bitCast(c)));
                    try self.out.byte(' ');
                };
                try self.out.add("]}");
            }
        };

        /// The OLD / NEW entries of a rule action's range table: reached
        /// by their names only (transformRuleStmt adds them to the
        /// relation namespace, not the column namespace).
        fn ruleScope(scope: *Scope, owner: Owner) Error!void {
            var old: Rte = .{ .kind = .old, .relation = owner.relation, .width = owner.relation.width, .cols_visible = false };
            old.refname.len = 3;
            @memcpy(old.refname.bytes[0..3], "old");
            var new: Rte = old;
            new.kind = .new;
            @memcpy(new.refname.bytes[0..3], "new");
            try addRte(scope, old);
            try addRte(scope, new);
        }

        /// A VALUES row's `old.*` / `new.*` items become one bound column
        /// per column of the entry (transformExpressionList's star
        /// expansion).
        fn expandRowStars(self: *Self, scope: *const Scope, head: *u16, level: u8) Error!void {
            var slot: *u16 = head;
            while (slot.* != none) {
                const n = self.node(slot.*);
                if (n.kind != .column or !n.star) {
                    slot = &n.next;
                    continue;
                }
                if (n.qualifier.len == 0) return error.UnsupportedStatement;
                const qualifier = self.ident(n.qualifier);
                var at: ?usize = null;
                for (scope.rtes[0..scope.count], 0..) |*rte, index| {
                    if (types.same(rte.refname.slice(), qualifier.slice())) at = index;
                }
                const found = at orelse return error.UnsupportedStatement;
                const rte = &scope.rtes[found];
                if (rte.width == 0) return error.UnsupportedStatement;
                const rest = n.next;
                var scratch: Name = .{};
                for (0..rte.width) |column| {
                    const info = self.rteColumn(rte, column, &scratch);
                    const id = try self.pool.add(.{ .kind = .column, .relation = @intCast(found), .level = level, .column = @intCast(column), .integer = -1 });
                    try setType(self.node(id), info.oid, info.typmod);
                    slot.* = id;
                    slot = &self.node(id).next;
                }
                slot.* = rest;
            }
        }

        // ---- data-modifying statements -----------------------------------

        /// An INSERT, UPDATE, DELETE or MERGE: a rule's action, a statement
        /// of a SQL function body or a WITH query. Its RETURNING list is,
        /// once analyzed, the targets of block `output`: a WITH query's
        /// readers find its columns there.
        const Dml = struct {
            kind: Ast.DmlKind,
            /// Cte.dml_start of the WITH query it is.
            start: usize = 0,
            schema: ?ast.Ident = null,
            table: ast.Ident = .{},
            alias: ?ast.Ident = null,
            only: bool = false,
            /// The WITH list's block, and that of the FROM / USING items.
            with: u16 = none,
            from: u16 = none,
            /// WHERE, or a MERGE's ON.
            where: u16 = none,
            assignments: ast.Run = .{},
            explicit_columns: bool = false,
            columns: ast.Run = .{},
            /// The VALUES rows, or the source query (neither: DEFAULT VALUES).
            rows: u16 = none,
            query: u16 = none,
            indirection: u16 = none,
            overriding: ast.Overriding = .none,
            conflict: ?Ast.OnConflict = null,
            whens: ast.Run = .{},
            returning: Ast.Returning = .{},
            output: u16 = none,
        };

        fn dmlOf(self: *Self, statement: *const Ast.Statement) Error!Dml {
            var d: Dml = switch (statement.*) {
                .insert => |*insert| blk: {
                    if (insert.replace or insert.or_action != .none) return error.UnsupportedStatement;
                    var out: Dml = .{ .kind = .insert, .schema = insert.schema, .table = insert.table, .alias = insert.alias, .with = insert.with, .explicit_columns = insert.explicit_columns, .columns = insert.columns, .indirection = insert.indirection, .overriding = insert.overriding, .conflict = insert.conflict, .returning = insert.returning };
                    switch (insert.source) {
                        .values => {
                            if (insert.rows == none) return error.UnsupportedStatement;
                            out.rows = insert.rows;
                        },
                        .query => {
                            out.query = insert.query;
                            try self.insertWith(&out);
                        },
                        .default_values => {},
                    }
                    break :blk out;
                },
                .update => |*update| blk: {
                    if (update.current_of != null or update.security != none or update.or_action != .none) return error.UnsupportedStatement;
                    break :blk .{ .kind = .update, .schema = update.schema, .table = update.table, .alias = update.alias, .only = update.only, .with = update.with, .from = update.from, .where = update.where, .assignments = update.assignments, .returning = update.returning };
                },
                .delete => |*delete| blk: {
                    if (delete.current_of != null or delete.security != none) return error.UnsupportedStatement;
                    break :blk .{ .kind = .delete, .schema = delete.schema, .table = delete.table, .alias = delete.alias, .only = delete.only, .with = delete.with, .from = delete.using, .where = delete.where, .returning = delete.returning };
                },
                .merge => |*merge| blk: {
                    if (merge.target_where != none) return error.UnsupportedStatement;
                    break :blk .{ .kind = .merge, .schema = merge.table.schema, .table = merge.table.name, .alias = merge.table.alias, .only = merge.only, .with = merge.with, .from = merge.source, .where = merge.on, .whens = merge.whens, .returning = merge.returning };
                },
                else => return error.UnsupportedStatement,
            };
            if (d.returning.output or d.returning.repeated != .none) return error.UnsupportedStatement;
            if (d.query == ast.none and d.kind == .insert and d.rows == none) d.explicit_columns = false;
            return d;
        }

        /// The parser gives an INSERT ... SELECT's query the WITH list
        /// written before INSERT: the entries before the target's name are
        /// the statement's own again.
        fn insertWith(self: *Self, d: *Dml) Error!void {
            const block = &self.pool.queries[d.query];
            var count: usize = 0;
            while (count < block.cte_count and block.ctes[count].name.span.start < d.table.span.start) count += 1;
            if (count == 0) return;
            const with = try self.pool.newQuery();
            const list = &self.pool.queries[with];
            list.ctes = block.ctes[0..count];
            list.cte_count = count;
            list.recursive = block.recursive;
            block.ctes = block.ctes[count..];
            block.cte_count -= count;
            d.with = with;
        }

        /// Where the entries of a data-modifying statement's level are.
        const DmlScope = struct {
            target: u8 = no_rte,
            /// The FROM / USING items' entries.
            sources: u8 = 0,
            sources_end: u8 = 0,
            /// EXCLUDED, and RETURNING's OLD and NEW.
            excluded: u8 = no_rte,
            old: u8 = no_rte,
            new: u8 = no_rte,
        };

        /// The statement's range table: a rule's OLD and NEW, the target,
        /// the FROM / USING items, EXCLUDED; then RETURNING's OLD and NEW,
        /// which name columns but are no entries of PostgreSQL's.
        fn dmlScope(self: *const Self, d: *const Dml, parent: ?*const Scope, sealed: bool, owner: ?Owner, scope: *Scope) Error!DmlScope {
            scope.* = .{ .parent = parent, .sealed = sealed };
            var at: DmlScope = .{};
            if (owner) |rule| {
                try ruleScope(scope, rule);
                scope.rtable = 2;
            }
            if (d.with != none) scope.with = &self.pool.queries[d.with];
            var target: Rte = .{ .cols_visible = false, .rel_visible = false };
            const schema = if (d.schema) |qualifier| self.ident(qualifier) else Name{};
            if (!self.env.relation(self.env.ptr, if (d.schema != null) schema.slice() else null, self.ident(d.table).slice(), &target.relation)) return error.UnsupportedStatement;
            target.width = target.relation.width;
            // An unaliased target goes by the name its text has, and
            // prints with its current one.
            target.refname = self.ident(d.alias orelse d.table);
            target.display = uniqueName(scope, if (d.alias != null) target.refname else relationName(target.relation));
            at.target = @intCast(scope.count);
            try addRte(scope, target);
            scope.rtable += 1;
            at.sources = @intCast(scope.count);
            if (d.from != none) {
                const block = &self.pool.queries[d.from];
                scope.block = block;
                try self.fromItems(block, scope);
                self.assignUsingNames(scope) catch |err| if (!scope.partial) return err;
            }
            at.sources_end = @intCast(scope.count);
            var extra: Rte = .{ .relation = target.relation, .width = target.width, .cols_visible = false, .rel_visible = false };
            if (d.conflict) |*conflict| if (conflict.action == .update) {
                extra.refname = nameOf("excluded");
                at.excluded = @intCast(scope.count);
                try addRte(scope, extra);
                scope.rtable += 1;
            };
            if (d.returning.targets.len != 0) {
                extra.pseudo = true;
                extra.kind = .old;
                extra.refname = if (d.returning.old_alias) |alias| self.ident(alias) else nameOf("old");
                at.old = @intCast(scope.count);
                try addRte(scope, extra);
                extra.kind = .new;
                extra.refname = if (d.returning.new_alias) |alias| self.ident(alias) else nameOf("new");
                at.new = @intCast(scope.count);
                try addRte(scope, extra);
            }
            return at;
        }

        fn nameOf(comptime text: []const u8) Name {
            var name: Name = .{ .len = text.len };
            @memcpy(name.bytes[0..text.len], text);
            return name;
        }

        fn relationName(relation: Relation) Name {
            var name: Name = .{};
            name.len = @min(relation.name.len, name.bytes.len);
            @memcpy(name.bytes[0..name.len], relation.name[0..name.len]);
            return name;
        }

        /// The names in reach: the target's, and the sources' (the FROM
        /// list's operands with their columns).
        fn dmlVisible(scope: *Scope, at: DmlScope, target: bool, sources: bool) void {
            scope.rtes[at.target].rel_visible = target;
            scope.rtes[at.target].cols_visible = target;
            for (scope.rtes[at.sources..at.sources_end]) |*rte| rte.rel_visible = sources and rte.kind != .join and rte.named;
            for (scope.tops[0..scope.top_count]) |top| scope.rtes[top].cols_visible = sources;
        }

        /// transformInsertStmt / transformUpdateStmt / transformDeleteStmt /
        /// transformMergeStmt.
        fn dmlAnalysis(self: *Self, d: *Dml, parent: ?*const Scope, sealed: bool, owner: ?Owner) Error!void {
            var scope: Scope = .{};
            var at = try self.dmlScope(d, parent, sealed, owner, &scope);
            if (d.with != none and try self.withQueries(&self.pool.queries[d.with], &scope)) return error.UnsupportedStatement;
            if (d.from != none) {
                const block = &self.pool.queries[d.from];
                try self.fromQueries(block, &scope);
                // Subquery columns are typed now.
                at = try self.dmlScope(d, parent, sealed, owner, &scope);
                try self.fromConditions(block, &scope);
            }
            const entry = &scope.rtes[at.target];
            const rows = self.rule_rows;
            defer self.rule_rows = rows;
            switch (d.kind) {
                .insert => {
                    if (d.rows != none) {
                        var row = d.rows;
                        while (row != none) : (row = self.node(row).next) {
                            try self.expandRowStars(&scope, &self.node(row).b, 0);
                            try self.insertRow(&scope, entry, self.insertList(d), row);
                        }
                    } else if (d.query != none) {
                        try self.query(d.query, &scope, false);
                        const count = self.outputBlock(d.query).count;
                        if (count == 0 or (d.explicit_columns and d.columns.len != count)) return error.UnsupportedStatement;
                        for (0..count) |position| _ = try self.insertColumn(entry, self.insertList(d), position);
                    }
                    try self.insertSteps(&scope, d.indirection);
                    if (d.conflict) |*conflict| {
                        // ON CONFLICT and RETURNING see the target alone.
                        for (scope.rtes[0..scope.count]) |*rte| rte.rel_visible = false;
                        dmlVisible(&scope, at, true, false);
                        self.rule_rows = true;
                        try self.conflictAnalysis(&scope, at, conflict);
                    }
                },
                .update, .delete => {
                    dmlVisible(&scope, at, true, true);
                    try self.assignmentAnalysis(&scope, entry, d.assignments);
                },
                .merge => {
                    dmlVisible(&scope, at, true, true);
                    for (self.pool.mergeWhensMut(d.whens)) |*when| {
                        dmlVisible(&scope, at, when.matched, !when.by_source);
                        if (when.condition != none) {
                            try self.expr(&scope, when.condition);
                            try self.coerceBool(&when.condition);
                        }
                        try self.assignmentAnalysis(&scope, entry, when.assignments);
                        if (when.values != none) {
                            try self.expandRowStars(&scope, &self.node(when.values).b, 0);
                            try self.insertRow(&scope, entry, whenList(when), when.values);
                        }
                        try self.insertSteps(&scope, when.indirection);
                    }
                    dmlVisible(&scope, at, true, true);
                },
                .none => return error.UnsupportedStatement,
            }
            if (d.where != none) {
                try self.expr(&scope, d.where);
                try self.coerceBool(&d.where);
            }
            d.output = try self.pool.newQuery();
            if (d.returning.targets.len != 0) try self.returningAnalysis(&scope, at, d);
        }

        /// The target columns an INSERT (or a MERGE's) names.
        const InsertList = struct { explicit: bool, columns: ast.Run, indirection: u16 };

        fn insertList(_: *const Self, d: *const Dml) InsertList {
            return .{ .explicit = d.explicit_columns, .columns = d.columns, .indirection = d.indirection };
        }

        fn whenList(when: *const Ast.MergeWhen) InsertList {
            return .{ .explicit = when.columns.len != 0, .columns = when.columns, .indirection = when.indirection };
        }

        /// The target column of value `position`.
        fn insertColumn(self: *const Self, target: *const Rte, list: InsertList, position: usize) Error!usize {
            if (!list.explicit) return if (position < target.width) position else error.UnsupportedStatement;
            if (position >= list.columns.len) return error.UnsupportedStatement;
            return self.targetNamed(target, self.pool.namesOf(list.columns)[position]);
        }

        fn targetNamed(self: *const Self, target: *const Rte, column: ast.Ident) Error!usize {
            const wanted = self.ident(column);
            var scratch: Name = .{};
            for (0..target.width) |position| {
                if (types.same(self.rteColumn(target, position, &scratch).name, wanted.slice())) return position;
            }
            return error.UnsupportedStatement;
        }

        /// The subscripts and fields of target `position` (`f3.if2[1]`;
        /// none: a plain column).
        fn insertTree(self: *const Self, list: InsertList, position: usize) u16 {
            var carrier = list.indirection;
            while (carrier != none) : (carrier = self.node(carrier).next) {
                if (self.node(carrier).integer == position) return self.node(carrier).a;
            }
            return none;
        }

        fn insertSteps(self: *Self, scope: *const Scope, indirection: u16) Error!void {
            var carrier = indirection;
            while (carrier != none) : (carrier = self.node(carrier).next) try self.targetSubscripts(scope, self.node(carrier).a);
        }

        /// transformInsertRow: each value coerced to its column.
        fn insertRow(self: *Self, scope: *const Scope, target: *const Rte, list: InsertList, row: u16) Error!void {
            var slot: *u16 = &self.node(row).b;
            var position: usize = 0;
            while (slot.* != none) : (position += 1) {
                const column = try self.insertColumn(target, list, position);
                if (self.node(slot.*).kind != .default_value) {
                    const tree = self.insertTree(list, position);
                    try self.expr(scope, slot.*);
                    const value = self.node(slot.*);
                    if (tree == none and value.kind == .column and value.star) {
                        // A whole row into a column of its row type.
                        if (self.env.column(self.env.ptr, &target.relation, column).oid != 0) return error.UnsupportedStatement;
                    } else {
                        const type_of = try self.targetColumn(&target.relation, column, tree);
                        try self.coerceAs(slot, type_of.oid, type_of.typmod, true);
                    }
                }
                slot = &self.node(slot.*).next;
            }
            if (position == 0 or (list.explicit and position != list.columns.len)) return error.UnsupportedStatement;
        }

        /// A SET item's subscripts and fields (none: a plain column) and
        /// where its value is: `c[i] = v` is the parser's array_set(c, v, i).
        const SetItem = struct { tree: u16, value: *u16 };

        fn setItemOf(self: *const Self, assignment: *Ast.Assignment) Error!SetItem {
            const n = self.node(assignment.value);
            if (n.kind != .function or n.func != .array_set) return .{ .tree = assignment.indirection, .value = &assignment.value };
            if (self.node(n.b).kind != .column) return error.UnsupportedStatement;
            return .{ .tree = assignment.value, .value = &self.node(n.b).next };
        }

        /// transformUpdateTargetList.
        fn assignmentAnalysis(self: *Self, scope: *const Scope, target: *const Rte, run: ast.Run) Error!void {
            for (self.pool.assignmentsMut(run), 0..) |*assignment, index| {
                const column = try self.targetNamed(target, assignment.column);
                const item = try self.setItemOf(assignment);
                if (item.tree != none) try self.targetSubscripts(scope, item.tree);
                if (self.node(item.value.*).kind == .default_value) continue;
                if (self.multiSource(item.value.*)) |source_node| {
                    // `(a, b) = (SELECT ...)`: the sub-select once, its
                    // columns assigned (hidden) to the targets.
                    if (source_node.column != 0) continue;
                    if (index + source_node.relation > run.len) return error.UnsupportedStatement;
                    const block_index: u16 = @intCast(source_node.integer);
                    try self.query(block_index, scope, false);
                    if (self.outputBlock(block_index).count != source_node.relation) return error.UnsupportedStatement;
                    continue;
                }
                try self.expr(scope, item.value.*);
                const type_of = try self.targetColumn(&target.relation, column, item.tree);
                try self.coerceAs(item.value, type_of.oid, type_of.typmod, true);
            }
        }

        /// transformOnConflictClause over the target entry: the inference
        /// WHERE; for DO UPDATE the EXCLUDED entry joins the namespace.
        fn conflictAnalysis(self: *Self, scope: *Scope, at: DmlScope, conflict: *Ast.OnConflict) Error!void {
            if (conflict.expressions.len != 0) return error.UnsupportedStatement;
            const target = &scope.rtes[at.target];
            for (self.pool.namesOf(conflict.columns)) |column| _ = try self.targetNamed(target, column);
            if (conflict.index_where != none) {
                try self.expr(scope, conflict.index_where);
                try self.coerceBool(&conflict.index_where);
            }
            if (conflict.action != .update) return;
            scope.rtes[at.excluded].rel_visible = true;
            try self.assignmentAnalysis(scope, target, conflict.assignments);
            if (conflict.where != none) {
                try self.expr(scope, conflict.where);
                try self.coerceBool(&conflict.where);
            }
            scope.rtes[at.excluded].rel_visible = false;
        }

        /// transformReturningClause: OLD and NEW (or their aliases) join
        /// the namespace unless a rule's own have the names; stars expand
        /// (an unqualified one: a MERGE's sources, then the target; else
        /// the target, then the FROM items).
        fn returningAnalysis(self: *Self, scope: *Scope, at: DmlScope, d: *const Dml) Error!void {
            if (d.kind == .insert) {
                for (scope.rtes[0..scope.count]) |*rte| rte.rel_visible = false;
                dmlVisible(scope, at, true, false);
            }
            for ([_]u8{ at.old, at.new }, [_]bool{ d.returning.old_alias != null, d.returning.new_alias != null }) |entry, named| {
                var taken = false;
                for (scope.rtes[0..at.old]) |*rte| taken = taken or (rte.rel_visible and types.same(rte.refname.slice(), scope.rtes[entry].refname.slice()));
                if (taken and named) return error.UnsupportedStatement;
                scope.rtes[entry].rel_visible = !taken;
            }
            self.rule_rows = true;
            const merge = self.merge_returning;
            self.merge_returning = d.kind == .merge;
            defer self.merge_returning = merge;
            const block = &self.pool.queries[d.output];
            // By position: expanding a star may move the statement's list.
            for (0..d.returning.targets.len) |index| {
                var item = self.pool.returningOf(d.returning.targets)[index];
                if (!item.star) {
                    try self.expr(scope, item.expr);
                    if (typeOf(self.node(item.expr)) == R.UNKNOWN) try self.coerce(&item.expr, R.TEXT, -1);
                    try self.pool.pushTarget(block, item);
                    continue;
                }
                if (item.expr != none and self.node(item.expr).qualifier.len != 0) {
                    const qualifier = self.ident(self.node(item.expr).qualifier);
                    const found = for (scope.rtes[0..scope.count], 0..) |*rte, position| {
                        if (rte.rel_visible and types.same(rte.refname.slice(), qualifier.slice())) break position;
                    } else return error.UnsupportedStatement;
                    try self.expandEntry(block, scope, @intCast(found));
                    continue;
                }
                if (d.kind != .merge) try self.expandEntry(block, scope, at.target);
                if (d.kind != .insert) for (scope.tops[0..scope.top_count]) |top| try self.expandEntry(block, scope, top);
                if (d.kind == .merge) try self.expandEntry(block, scope, at.target);
            }
            if (block.count == 0) return error.UnsupportedStatement;
        }

        /// Every column of entry `at` as a target of `block`.
        fn expandEntry(self: *Self, block: *Ast.Select, scope: *const Scope, at: u8) Error!void {
            for (0..scope.rtes[at].width) |column| {
                if (self.expanded_len == max_expanded) return error.StatementTooComplex;
                var scratch: Name = .{};
                const info = try self.columnOf(scope, at, column, &scratch);
                const kept = &self.expanded[self.expanded_len].name;
                kept.* = .{ .len = @min(info.name.len, config.name_bytes) };
                @memcpy(kept.bytes[0..kept.len], info.name[0..kept.len]);
                const id = try self.pool.add(.{ .kind = .column, .relation = at, .column = @intCast(column), .integer = @intCast(self.expanded_len) });
                self.expanded_len += 1;
                try setType(self.node(id), info.oid, info.typmod);
                try self.pool.pushTarget(block, .{ .expr = id });
            }
        }

        /// get_insert_query_def / get_update_query_def / get_delete_query_def
        /// / get_merge_query_def.
        fn printDml(self: *const Self, outer: *Printer, d: *const Dml, parent: ?*const Scope, sealed: bool, owner: ?Owner, col_names_visible: bool, start_indent: i32) Error!void {
            var scope: Scope = .{};
            const at = try self.dmlScope(d, parent, sealed, owner, &scope);
            var printer: Printer = .{ .rules = self, .out = outer.out, .flags = outer.flags, .indent = start_indent, .scope = &scope };
            printer.varprefix = parent != null or self.routine != null or scope.rtable != 1;
            if (d.with != none) try self.withClause(&printer, &self.pool.queries[d.with], &scope);
            if (printer.flags.indent) {
                printer.indent += indent_std;
                try printer.out.byte(' ');
            }
            const target = &scope.rtes[at.target];
            try printer.add(switch (d.kind) {
                .insert => "INSERT INTO ",
                .update => "UPDATE ",
                .delete => "DELETE FROM ",
                .merge => "MERGE INTO ",
                .none => return error.UnsupportedStatement,
            });
            if (d.only) try printer.add("ONLY ");
            if (!target.relation.visible) {
                try printer.quote(target.relation.schema);
                try printer.out.byte('.');
            }
            try printer.quote(target.relation.name);
            // get_rte_alias: a written alias, or a name set_rtable_names
            // had to change.
            if (d.alias != null or !std.mem.eql(u8, displayName(target), target.relation.name)) {
                try printer.add(" AS ");
                try printer.quote(displayName(target));
            }
            switch (d.kind) {
                .insert => {
                    try printer.out.byte(' ');
                    const count = if (d.query != none) self.outputBlock(d.query).count else self.rowWidth(d.rows);
                    if (count != 0) {
                        try self.printInsertList(&printer, target, self.insertList(d), count);
                        try printer.out.byte(' ');
                    }
                    try printer.add(switch (d.overriding) {
                        .none => "",
                        .system => "OVERRIDING SYSTEM VALUE ",
                        .user => "OVERRIDING USER VALUE ",
                    });
                    if (d.query != none) {
                        try self.printQuery(&printer, d.query, &scope, false, null, false, printer.indent);
                    } else if (d.rows == none) {
                        try printer.add("DEFAULT VALUES");
                    } else if (self.node(d.rows).next != none) {
                        try self.printRows(&printer, d.rows);
                    } else {
                        try printer.keyword("VALUES (", -indent_std, indent_std, 2);
                        try self.printRow(&printer, d.rows);
                    }
                    if (d.conflict) |*conflict| try self.printConflict(&printer, target, conflict);
                },
                .update, .delete => {
                    if (d.kind == .update) {
                        try printer.add(" SET ");
                        try self.printAssignments(&printer, target, d.assignments);
                    }
                    if (d.from != none) try self.fromList(&printer, &self.pool.queries[d.from], &scope, if (d.kind == .update) " FROM " else " USING ");
                    if (d.where != none) {
                        try printer.keyword(" WHERE ", -indent_std, indent_std, 1);
                        try printer.expr(d.where, false);
                    }
                },
                .merge => {
                    try self.fromList(&printer, &self.pool.queries[d.from], &scope, " USING ");
                    try printer.keyword(" ON ", -indent_std, indent_std, 2);
                    try printer.expr(d.where, false);
                    try self.printWhens(&printer, target, self.pool.mergeWhensOf(d.whens));
                },
                .none => unreachable,
            }
            const output = &self.pool.queries[d.output];
            if (output.count == 0) return;
            // get_returning_clause.
            try printer.keyword(" RETURNING", -indent_std, indent_std, 1);
            var named = false;
            for ([_]u8{ at.old, at.new }, [_][]const u8{ "old", "new" }, [_][]const u8{ "OLD AS ", "NEW AS " }) |entry, default, word| {
                const name = scope.rtes[entry].refname.slice();
                if (std.mem.eql(u8, name, default)) continue;
                try printer.add(if (named) ", " else " WITH (");
                named = true;
                try printer.add(word);
                try printer.quote(name);
            }
            if (named) try printer.out.byte(')');
            try self.targetList(&printer, output, &scope, null, col_names_visible);
        }

        fn rowWidth(self: *const Self, row: u16) usize {
            if (row == none) return 0;
            var width: usize = 0;
            var item = self.node(row).b;
            while (item != none) : (item = self.node(item).next) width += 1;
            return width;
        }

        /// The target columns' names, with their subscripts and fields.
        fn printInsertList(self: *const Self, printer: *Printer, target: *const Rte, list: InsertList, count: usize) Error!void {
            try printer.out.byte('(');
            for (0..count) |position| {
                if (position != 0) try printer.add(", ");
                try printer.quote(self.env.column(self.env.ptr, &target.relation, try self.insertColumn(target, list, position)).name);
                const tree = self.insertTree(list, position);
                if (tree != none) try printer.targetSteps(tree);
            }
            try printer.out.byte(')');
        }

        /// get_rule_list_toplevel over one VALUES row, and its `)`.
        fn printRow(self: *const Self, printer: *Printer, row: u16) Error!void {
            var item = self.node(row).b;
            var first = true;
            while (item != none) : (item = self.node(item).next) {
                if (!first) try printer.add(", ");
                first = false;
                try printer.exprTop(item, false);
            }
            try printer.out.byte(')');
        }

        /// get_update_query_targetlist_def.
        fn printAssignments(self: *const Self, printer: *Printer, target: *const Rte, run: ast.Run) Error!void {
            const assignments = self.pool.assignmentsMut(run);
            for (assignments, 0..) |*assignment, index| {
                const item = try self.setItemOf(assignment);
                const multiple = self.multiSource(item.value.*);
                if (index != 0) try printer.add(", ");
                if (multiple) |source_node| if (source_node.column == 0) try printer.out.byte('(');
                try printer.quote(self.env.column(self.env.ptr, &target.relation, try self.targetNamed(target, assignment.column)).name);
                if (item.tree != none) try printer.targetSteps(item.tree);
                if (multiple) |source_node| {
                    if (@as(usize, source_node.column) + 1 != source_node.relation) continue;
                    try printer.add(") = (");
                    try self.printQuery(printer, @intCast(self.multiSource(self.multiFirst(assignments, index)).?.integer), printer.scope, false, null, false, printer.indent);
                    try printer.out.byte(')');
                    continue;
                }
                try printer.add(" = ");
                try printer.expr(item.value.*, false);
            }
        }

        /// get_merge_query_def's actions.
        fn printWhens(self: *const Self, printer: *Printer, target: *const Rte, whens: []const Ast.MergeWhen) Error!void {
            var by_source = false;
            for (whens) |*when| by_source = by_source or when.by_source;
            for (whens) |*when| {
                try printer.keyword(" WHEN ", -indent_std, indent_std, 2);
                try printer.add(if (when.by_source) "NOT MATCHED BY SOURCE" else if (when.matched) "MATCHED" else if (by_source) "NOT MATCHED BY TARGET" else "NOT MATCHED");
                if (when.condition != none) {
                    try printer.keyword(" AND ", -indent_std, indent_std, 3);
                    try printer.expr(when.condition, false);
                }
                try printer.keyword(" THEN ", -indent_std, indent_std, 3);
                switch (when.action) {
                    .insert => {
                        try printer.add("INSERT");
                        const count = self.rowWidth(when.values);
                        if (count != 0) {
                            try printer.out.byte(' ');
                            try self.printInsertList(printer, target, whenList(when), count);
                        }
                        try printer.add(switch (when.overriding) {
                            .none => "",
                            .system => " OVERRIDING SYSTEM VALUE",
                            .user => " OVERRIDING USER VALUE",
                        });
                        if (count != 0) {
                            try printer.keyword(" VALUES (", -indent_std, indent_std, 4);
                            try self.printRow(printer, when.values);
                        } else try printer.add(" DEFAULT VALUES");
                    },
                    .update => {
                        try printer.add("UPDATE SET ");
                        try self.printAssignments(printer, target, when.assignments);
                    },
                    .delete => try printer.add("DELETE"),
                    .nothing => try printer.add("DO NOTHING"),
                }
            }
        }

        /// Analyzes a target's subscripts (int4, transformContainerSubscripts).
        fn targetSubscripts(self: *Self, scope: *const Scope, tree: u16) Error!void {
            const n = self.node(tree);
            if (n.kind == .field_select) return if (n.star) error.UnsupportedStatement else self.targetSubscripts(scope, n.a);
            if (n.kind != .function) return;
            var slot: *u16 = undefined;
            if (n.func == .array_set) {
                // array_set(column, value, bounds...): one target alone.
                if (self.node(n.b).kind != .column) return error.UnsupportedStatement;
                slot = &self.node(self.node(n.b).next).next;
            } else {
                if (n.func != .array_subscript) return error.UnsupportedStatement;
                try self.targetSubscripts(scope, n.b);
                slot = &self.node(n.b).next;
            }
            while (slot.* != none) {
                try self.expr(scope, slot.*);
                try self.coerce(slot, R.INT4, -1);
                slot = &self.node(slot.*).next;
            }
        }

        /// The type the value assigned to a target takes: the column's, or
        /// what its subscripts and fields (`tree`) reach.
        fn targetColumn(self: *const Self, relation: *const Relation, column: usize, tree: u16) Error!Column {
            if (tree == none) return self.env.column(self.env.ptr, relation, column);
            var steps: [16]TargetStep = undefined;
            var count: usize = 0;
            var at = tree;
            while (true) {
                const n = self.node(at);
                const field = n.kind == .field_select;
                if (!field and (n.kind != .function or (n.func != .array_subscript and n.func != .array_set))) break;
                if (count == steps.len) return error.UnsupportedStatement;
                count += 1;
                steps[steps.len - count] = if (field) .{ .field = self.ident(n.name) } else if (subscriptLayout(n.integer).slice) .slice else .element;
                at = if (field) n.a else n.b;
            }
            const resolve = self.env.target orelse return error.UnsupportedStatement;
            var out: Column = .{};
            if (!resolve(self.env.ptr, relation, column, steps[steps.len - count ..], &out) or out.oid == 0) return error.UnsupportedStatement;
            return out;
        }

        /// get_insert_query_def's ON CONFLICT clause.
        fn printConflict(self: *const Self, printer: *Printer, target: *const Rte, conflict: *const Ast.OnConflict) Error!void {
            try printer.add(" ON CONFLICT");
            if (conflict.columns.len != 0) {
                try printer.add("(");
                for (self.pool.namesOf(conflict.columns), 0..) |column, index| {
                    if (index != 0) try printer.add(", ");
                    try printer.quote(self.ident(column).slice());
                    try self.inferenceSuffix(printer, column);
                }
                try printer.add(")");
                if (conflict.index_where != none) {
                    // The parser takes the WHERE's columns as the target's.
                    const saved = printer.varprefix;
                    printer.varprefix = false;
                    defer printer.varprefix = saved;
                    try printer.keyword(" WHERE ", -indent_std, indent_std, 1);
                    try printer.expr(conflict.index_where, false);
                }
            } else if (conflict.constraint) |name| {
                try printer.add(" ON CONSTRAINT ");
                try printer.quote(self.ident(name).slice());
            }
            if (conflict.action != .update) return printer.add(" DO NOTHING");
            try printer.add(" DO UPDATE SET ");
            try self.printAssignments(printer, target, conflict.assignments);
            if (conflict.where != none) {
                try printer.keyword(" WHERE ", -indent_std, indent_std, 1);
                try printer.expr(conflict.where, false);
            }
        }

        /// An inference column's written COLLATE and operator class (the
        /// parser reads past them): InferenceElem's ` COLLATE name` and a
        /// non-default class's name.
        fn inferenceSuffix(self: *const Self, printer: *Printer, column: ast.Ident) Error!void {
            var tokens: lexer.Tokenizer = .{ .source = self.source, .position = column.span.start + column.span.len + @intFromBool(column.quoted), .text_limit = std.math.maxInt(usize) };
            var token = tokens.next() catch return error.UnsupportedStatement;
            if (token.kind == .word and std.ascii.eqlIgnoreCase(self.source[token.start..token.end], "collate")) {
                var name = tokens.next() catch return error.UnsupportedStatement;
                token = tokens.next() catch return error.UnsupportedStatement;
                // A qualified name prints its last part (pg_catalog's
                // collations are visible).
                while (token.kind == .symbol and token.symbol == .dot) {
                    name = tokens.next() catch return error.UnsupportedStatement;
                    token = tokens.next() catch return error.UnsupportedStatement;
                }
                if (name.kind != .word and name.kind != .quoted_word) return error.UnsupportedStatement;
                try printer.add(" COLLATE ");
                try printer.quote(decodeIdent(self.source, .{ .span = .{ .start = name.start, .len = name.end - name.start }, .quoted = name.kind == .quoted_word, .len = name.len }).slice());
            }
            if (token.kind != .word) return;
            const opclass = decodeIdent(self.source, .{ .span = .{ .start = token.start, .len = token.end - token.start }, .len = token.len });
            // get_opclass_name: the default class prints nothing.
            for (1..index_catalog.opclass_count) |index| {
                if (!types.same(index_catalog.opclassName(@enumFromInt(index)), opclass.slice())) continue;
                try printer.add(" ");
                return printer.quote(opclass.slice());
            }
        }

        /// A rule action that is an INSERT, UPDATE or DELETE over the rule's
        /// OLD / NEW, or a WITH list before one.
        pub fn ruleDml(env: *const Env, pool: *Ast.Pool, source: []const u8, statement: *const Ast.Statement, owner: Owner, flags: Flags, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            var d = try self.dmlOf(statement);
            try self.dmlAnalysis(&d, null, false, owner);
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags };
            try self.printDml(&printer, &d, null, false, owner, true, 0);
        }

        /// A rule action that is a query (block `index`): SELECT or VALUES
        /// over the rule's OLD / NEW (get_query_def).
        pub fn ruleQuery(env: *const Env, pool: *Ast.Pool, source: []const u8, index: u16, owner: Owner, flags: Flags, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source };
            var scope: Scope = .{};
            try ruleScope(&scope, owner);
            const block = &pool.queries[index];
            if (isValuesBlock(block)) {
                var row = block.values;
                while (row != none) : (row = self.node(row).next) try self.expandRowStars(&scope, &self.node(row).b, 1);
            }
            try self.query(index, &scope, false);
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags, .scope = &scope, .varprefix = true };
            try self.printQuery(&printer, index, &scope, false, null, true, 0);
        }

        /// The sub-select an item of `(a, b) = (SELECT ...)` takes a
        /// column of (its `column`, of `relation` ones); else null.
        fn multiSource(self: *const Self, value: u16) ?*const ast.Node {
            const n = self.node(value);
            return if (n.kind == .scalar_subquery and n.boolean and n.relation != 0) n else null;
        }

        /// The value of the first item of the multiple assignment whose
        /// last item is `last` (the analyzed copy of the sub-select).
        fn multiFirst(self: *const Self, assignments: []const Ast.Assignment, last: usize) u16 {
            var at = last;
            while (true) : (at -= 1) {
                var value = assignments[at].value;
                if (self.node(value).kind == .function and self.node(value).func == .array_set) value = self.node(self.node(value).b).next;
                const n = self.multiSource(value) orelse return value;
                if (n.column == 0 or at == 0) return value;
            }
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
            var self: Self = .{ .env = env, .pool = pool, .source = source, .view_root = index, .view_names = result_names };
            try self.query(index, null, false);
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags };
            try self.printQuery(&printer, index, null, false, result_names, true, 0);
            try out.byte(';');
        }

        /// print_function_sqlbody's routine: name and input parameters.
        pub const Function = struct {
            name: []const u8,
            arg_names: []const []const u8,
            arg_types: []const u32,
        };

        /// One statement of a SQL-standard function body (the SELECT
        /// block `index`): get_query_def with colNamesVisible false, as
        /// RETURN when `is_return`; `atomic`: inside BEGIN ATOMIC
        /// (PRETTYFLAG_INDENT, start indent 1), else no pretty flags.
        pub fn functionStatement(env: *const Env, pool: *Ast.Pool, source: []const u8, index: u16, body_fn: *const Function, is_return: bool, atomic: bool, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source, .routine = body_fn, .is_return = is_return };
            try self.query(index, null, false);
            const flags: Flags = if (atomic) .{} else .{ .indent = false };
            var printer: Printer = .{ .rules = &self, .out = out, .flags = flags };
            try self.printQuery(&printer, index, null, false, null, false, if (atomic) 1 else 0);
        }

        /// A data-modifying statement of a BEGIN ATOMIC body
        /// (print_function_sqlbody).
        pub fn functionDml(env: *const Env, pool: *Ast.Pool, source: []const u8, statement: *const Ast.Statement, body_fn: *const Function, out: *Out) Error!void {
            var self: Self = .{ .env = env, .pool = pool, .source = source, .routine = body_fn };
            var d = try self.dmlOf(statement);
            try self.dmlAnalysis(&d, null, false, null);
            var printer: Printer = .{ .rules = &self, .out = out, .flags = .{} };
            try self.printDml(&printer, &d, null, false, null, false, 1);
        }

        /// A view's output column names (its tuple descriptor).
        pub const ResultNames = struct {
            ptr: *const anyopaque,
            count: usize,
            name: *const fn (ptr: *const anyopaque, index: usize) []const u8,
        };
    };
}
