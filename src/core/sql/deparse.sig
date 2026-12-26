//! Canonical text of column DEFAULT and generation expressions (Layer 0,
//! design §4.10): the form PostgreSQL's pg_get_expr and
//! information_schema.columns show for the supported expression subset.
//! A literal takes the column type (`'x'::text`, `5`, `true`), function calls
//! print as name(args) (nextval's argument as `'s'::regclass`), operators are
//! parenthesized `(a + b)`, casts print `(x)::type`. Anything else falls back
//! to the expression's source text.
const types = @import("types.sig");
const ast = @import("ast.sig");
const lexer = @import("lexer.sig");
const collation = @import("collation.sig");
const Error = types.Error;
const none = ast.none;

pub fn Deparse(comptime config: types.Config) type {
    const V = types.Values(config);
    const Ast = ast.Ast(config);
    return struct {
        const Writer = struct {
            out: *V.Text,
            fn bytes(self: *Writer, value: []const u8) Error!void {
                if (value.len > config.text_bytes - self.out.len) return error.TextCapacity;
                @memcpy(self.out.bytes[self.out.len..][0..value.len], value);
                self.out.len += value.len;
            }
        };

        const Context = struct {
            pool: *const Ast.Pool,
            source: []const u8,
            fn node(self: *const Context, id: u16) *const ast.Node {
                return &self.pool.nodes[id];
            }
        };

        /// Canonical text of the expression `id` (parsed from `source`)
        /// assigned to a column of `data_type`; the raw source when the
        /// expression is outside the supported subset.
        pub fn column(pool: *const Ast.Pool, source: []const u8, id: u16, data_type: types.DataType, out: *V.Text) Error!void {
            out.len = 0;
            const context: Context = .{ .pool = pool, .source = source };
            var writer: Writer = .{ .out = out };
            if (top(&context, id, data_type, &writer)) |_| return else |err| if (err == error.TextCapacity) return err;
            out.len = 0;
            var raw: Writer = .{ .out = out };
            try raw.bytes(source);
        }

        /// generate_collation_name for a COLLATE clause: a built-in's
        /// quoted name, or the user collation name as written (qualified
        /// when it was). Anything else falls back to the source text.
        fn collateName(context: *const Context, n: *const ast.Node, w: *Writer) Error!void {
            switch (n.collation_state) {
                .explicit => {
                    const index = collation.builtinIndex(n.collation) orelse return error.UnsupportedStatement;
                    try w.bytes(collation.sql_names[index]);
                },
                .pending => {
                    if (n.collation >= context.pool.collation_name_len) return error.UnsupportedStatement;
                    const ref = context.pool.collation_names[n.collation];
                    if (ref.unsupported) return error.UnsupportedStatement;
                    if (ref.builtin != 0) {
                        const index = collation.builtinIndex(ref.builtin) orelse return error.UnsupportedStatement;
                        return w.bytes(collation.sql_names[index]);
                    }
                    if (ref.schema.len != 0) {
                        try identifier(context, ref.schema, w);
                        try w.bytes(".");
                    }
                    try identifier(context, ref.name, w);
                },
                else => return error.UnsupportedStatement,
            }
        }

        fn identifier(context: *const Context, ident: ast.Ident, w: *Writer) Error!void {
            var name: [64]u8 = undefined;
            if (ident.len > name.len) return error.UnsupportedStatement;
            if (ident.quoted) {
                lexer.decodeQuotedIdentifier(context.source, .{ .start = ident.span.start, .end = ident.span.start + ident.span.len, .len = ident.len }, &name);
            } else for (ident.span.slice(context.source), 0..) |byte, index| name[index] = types.lower(byte);
            var quoted: [2 * 64 + 2]u8 = undefined;
            try w.bytes(quoted[0..collation.quoteName(name[0..ident.len], &quoted)]);
        }

        fn integral(data_type: types.DataType) bool {
            return data_type == .smallint or data_type == .integer32 or data_type == .integer;
        }

        fn quotedLiteral(context: *const Context, n: *const ast.Node, w: *Writer) Error!void {
            var text: V.Text = .{ .len = n.text.len };
            if (n.text.len > config.text_bytes) return error.TextCapacity;
            lexer.decodeQuoted(context.source, n.text, &text.bytes);
            try w.bytes("'");
            for (text.slice()) |byte| try w.bytes(if (byte == '\'') "''" else &[_]u8{byte});
            try w.bytes("'");
        }

        fn top(context: *const Context, id: u16, data_type: types.DataType, w: *Writer) Error!void {
            const n = context.node(id);
            if (n.collate_clause) {
                try w.bytes("(");
                try topBody(context, id, data_type, w);
                try w.bytes(" COLLATE ");
                try collateName(context, n, w);
                try w.bytes(")");
                return;
            }
            return topBody(context, id, data_type, w);
        }

        fn topBody(context: *const Context, id: u16, data_type: types.DataType, w: *Writer) Error!void {
            const n = context.node(id);
            switch (n.kind) {
                .int_literal => {
                    if (!integral(data_type) and data_type != .numeric and data_type != .real and data_type != .double) return error.UnsupportedStatement;
                    try integer(n.integer, w);
                },
                .text_literal => {
                    if (data_type == .boolean or integral(data_type)) return error.UnsupportedStatement;
                    try quotedLiteral(context, n, w);
                    try w.bytes("::");
                    try w.bytes(types.sqlTypeName(data_type));
                },
                .unary => {
                    const inner = context.node(n.a);
                    if (n.op != .neg or inner.kind != .int_literal or !integral(data_type)) return expression(context, id, w);
                    try w.bytes("'-");
                    try integer(inner.integer, w);
                    try w.bytes("'::");
                    try w.bytes(types.sqlTypeName(data_type));
                },
                else => try expression(context, id, w),
            }
        }

        fn integer(value: i64, w: *Writer) Error!void {
            var digits: [24]u8 = undefined;
            var index: usize = digits.len;
            var magnitude: u64 = if (value < 0) @as(u64, @bitCast(-%value)) else @intCast(value);
            while (true) {
                index -= 1;
                digits[index] = @intCast('0' + magnitude % 10);
                magnitude /= 10;
                if (magnitude == 0) break;
            }
            if (value < 0) {
                index -= 1;
                digits[index] = '-';
            }
            try w.bytes(digits[index..]);
        }

        fn opText(op: ast.Op) ?[]const u8 {
            return switch (op) {
                .add => " + ",
                .sub => " - ",
                .mul => " * ",
                .div => " / ",
                .mod => " % ",
                .concat => " || ",
                .bit_and => " & ", .bit_or => " | ", .bit_xor => " # ",
                .shift_left => " << ", .shift_right => " >> ",
                .eq => " = ", .ne => " <> ", .lt => " < ",
                .le => " <= ", .gt => " > ", .ge => " >= ",
                .is_distinct => " IS DISTINCT FROM ",
                .is_not_distinct => " IS NOT DISTINCT FROM ",
                else => null,
            };
        }

        fn rowText(context: *const Context, head: u16, pair_side: ?bool, w: *Writer) Error!void {
            try w.bytes("ROW(");
            var item = head; var first = true;
            while (item != none) : (item = context.node(item).next) {
                if (!first) try w.bytes(", ");
                const field = if (pair_side) |right| (if (right) context.node(item).b else context.node(item).a) else item;
                try expression(context, field, w);
                first = false;
            }
            try w.bytes(")");
        }

        /// ruleutils' CollateExpr: `(operand COLLATE name)`.
        fn expression(context: *const Context, id: u16, w: *Writer) Error!void {
            const n = context.node(id);
            if (n.collate_clause) {
                try w.bytes("(");
                try expressionBody(context, id, w);
                try w.bytes(" COLLATE ");
                try collateName(context, n, w);
                try w.bytes(")");
                return;
            }
            return expressionBody(context, id, w);
        }

        fn expressionBody(context: *const Context, id: u16, w: *Writer) Error!void {
            const n = context.node(id);
            switch (n.kind) {
                .and_op, .or_op => {
                    try w.bytes("(");
                    try expression(context, n.a, w);
                    try w.bytes(if (n.kind == .and_op) " AND " else " OR ");
                    try expression(context, n.b, w);
                    try w.bytes(")");
                },
                .not_op => {
                    try w.bytes("NOT (");
                    try expression(context, n.a, w);
                    try w.bytes(")");
                },
                .between => {
                    try w.bytes("(");
                    try expression(context, n.a, w);
                    try w.bytes(if (n.negated) " NOT BETWEEN " else " BETWEEN ");
                    try expression(context, n.b, w);
                    try w.bytes(" AND ");
                    try expression(context, n.c, w);
                    try w.bytes(")");
                },
                .like => {
                    if (n.op == .regex_match) {
                        // SIMILAR TO is stored as ~ similar_to_escape(...).
                        try w.bytes("(");
                        try expression(context, n.a, w);
                        try w.bytes(if (n.negated) " !~ similar_to_escape(" else " ~ similar_to_escape(");
                        try expression(context, n.b, w);
                        if (n.c != none) {
                            try w.bytes(", ");
                            try expression(context, n.c, w);
                        }
                        try w.bytes("))");
                        return;
                    }
                    try w.bytes("(");
                    try expression(context, n.a, w);
                    try w.bytes(if (n.negated) " NOT " else " ");
                    try w.bytes(if (n.insensitive) "ILIKE " else "LIKE ");
                    try expression(context, n.b, w);
                    if (n.c != none) {
                        try w.bytes(" ESCAPE ");
                        try expression(context, n.c, w);
                    }
                    try w.bytes(")");
                },
                .row_constructor => {
                    // A bound whole-row reference (`t` or `t.*`): get_variable's
                    // `refname.*` for a whole-row Var below the top level.
                    if (n.star) {
                        const ref = if (n.qualifier.len != 0) n.qualifier else n.name;
                        if (ref.len == 0 or n.text.end > n.text.start) return error.UnsupportedStatement;
                        try w.bytes(ref.span.slice(context.source));
                        try w.bytes(".*");
                        return;
                    }
                    try rowText(context, n.b, null, w);
                },
                .row_compare => {
                    if (n.a != none) {
                        try w.bytes("(");
                        try expression(context, n.a, w);
                        try w.bytes(" IN (NULL))");
                        return;
                    }
                    try w.bytes("(");
                    try rowText(context, n.b, false, w);
                    try w.bytes(opText(n.op) orelse return error.UnsupportedStatement);
                    try rowText(context, n.b, true, w);
                    try w.bytes(")");
                },
                .row_in => {
                    try w.bytes(if (n.negated) "NOT (" else "(");
                    var item = n.b;
                    var first = true;
                    while (item != none) : (item = context.node(item).next) {
                        if (!first) try w.bytes(" OR ");
                        try expression(context, item, w);
                        first = false;
                    }
                    try w.bytes(")");
                },
                .test_op => {
                    try w.bytes("(");
                    try expression(context, n.a, w);
                    try w.bytes(switch (n.test_kind) { .is_null => " IS NULL)", .is_not_null => " IS NOT NULL)", else => return error.UnsupportedStatement });
                },
                .int_literal => try integer(n.integer, w),
                .decimal_literal => try w.bytes(n.name.span.slice(context.source)),
                .bool_literal => try w.bytes(if (n.boolean) "true" else "false"),
                .null_literal => try w.bytes("NULL"),
                .text_literal => {
                    try quotedLiteral(context, n, w);
                    try w.bytes("::text");
                },
                .column => {
                    // A column a whole-row reference expanded has no name
                    // of its own (ruleutils prints the reference itself).
                    if (n.qualifier.len != 0 or n.star or n.name.len == 0) return error.UnsupportedStatement;
                    try w.bytes(n.name.span.slice(context.source));
                },
                .binary => {
                    const regex_text: []const u8 = if (n.negated) (if (n.insensitive) " !~* " else " !~ ") else (if (n.insensitive) " ~* " else " ~ ");
                    const op = if (n.op == .regex_match) regex_text else if (n.op == .text_match) " @@ " else opText(n.op) orelse return error.UnsupportedStatement;
                    try w.bytes("(");
                    try expression(context, n.a, w);
                    try w.bytes(op);
                    try expression(context, n.b, w);
                    try w.bytes(")");
                },
                .function => {
                    if (n.star or n.distinct or n.c != none) return error.UnsupportedStatement;
                    // ARRAY[...], subscripts and op ANY (array) keep their source text.
                    if (n.func == .array_constructor or n.func == .array_subscript or n.func == .array_any or n.func == .xmlparse or n.func == .xmlserialize) return error.UnsupportedStatement;
                    if (n.func == .chain or n.func == .chain_carry) return error.UnsupportedStatement;
                    const raw = n.name.span.slice(context.source);
                    var lowered: [64]u8 = undefined;
                    if (raw.len > lowered.len) return error.UnsupportedStatement;
                    for (raw, 0..) |byte, index| lowered[index] = types.lower(byte);
                    const name = lowered[0..raw.len];
                    // SQL-syntax calls (TRIM(... FROM x), POSITION(a IN b), ...)
                    // keep their source text rather than a misleading call form.
                    if (types.same(name, "trim") or types.same(name, "position") or types.same(name, "substring") or types.same(name, "overlay")) return error.UnsupportedStatement;
                    // CURRENT_USER, CURRENT_ROLE, SESSION_USER, USER and CURRENT_CATALOG
                    // are keywords only: `current_user()` does not exist.
                    if (n.b == none and (types.same(name, "current_user") or types.same(name, "current_role") or
                        types.same(name, "session_user") or types.same(name, "system_user") or types.same(name, "user") or types.same(name, "current_catalog")))
                    {
                        for (raw, 0..) |byte, index| lowered[index] = if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
                        try w.bytes(lowered[0..raw.len]);
                        return;
                    }
                    if (types.same(name, "current_timestamp") or types.same(name, "current_date") or types.same(name, "current_time") or
                        types.same(name, "localtime") or types.same(name, "localtimestamp"))
                    {
                        for (raw, 0..) |byte, index| lowered[index] = if (byte >= 'a' and byte <= 'z') byte - 32 else byte;
                        try w.bytes(lowered[0..raw.len]);
                        if (n.typmod >= 0) {
                            try w.bytes("(");
                            var digit: [1]u8 = .{'0' + @as(u8, @intCast(@min(n.typmod, 6)))};
                            try w.bytes(&digit);
                            try w.bytes(")");
                        }
                        return;
                    }
                    try w.bytes(name);
                    try w.bytes("(");
                    const infer_date_bin = types.same(name, "date_bin");
                    var item = n.b;
                    var first = true;
                    while (item != none) : (item = context.node(item).next) {
                        if (!first) try w.bytes(", ");
                        const argument = context.node(item);
                        const nextval_literal = first and types.same(name, "nextval");
                        // DATE_BIN arguments can infer interval or a timestamp
                        // overload. Keep their original literal typing.
                        if (argument.kind == .text_literal and (nextval_literal or (infer_date_bin and !argument.collate_clause))) {
                            try quotedLiteral(context, argument, w);
                            if (nextval_literal) try w.bytes("::regclass");
                        } else try expression(context, item, w);
                        first = false;
                    }
                    try w.bytes(")");
                },
                .cast => {
                    const inner = context.node(n.a);
                    if (inner.kind == .text_literal) try quotedLiteral(context, inner, w) else {
                        try w.bytes("(");
                        try expression(context, n.a, w);
                        try w.bytes(")");
                    }
                    try w.bytes("::");
                    // ::regclass / ::regtype are OID casts marked by typmod.
                    if (n.cast_type == .oid and n.typmod == ast.regclass_typmod) try w.bytes("regclass")
                    else if (n.cast_type == .oid and n.typmod == ast.regtype_typmod) try w.bytes("regtype")
                    else if (n.cast_type == .oid and n.typmod == ast.regnamespace_typmod) try w.bytes("regnamespace")
                    else if (n.cast_type == .oid and n.typmod == ast.regprocedure_typmod) try w.bytes("regprocedure")
                    else if (n.cast_type == .oid and n.typmod == ast.regrole_typmod) try w.bytes("regrole")
                    else if (n.cast_type == .oid and ast.regKind(n.typmod) != .none) try w.bytes(@tagName(ast.regKind(n.typmod)))
                    else try w.bytes(types.sqlTypeName(types.dataTypeOf(n.cast_type)));
                },
                else => return error.UnsupportedStatement,
            }
        }
    };
}
