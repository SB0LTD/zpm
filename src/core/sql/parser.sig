//! Recursive-descent parser (Layer 0, design §4.1).
//!
//! Statements: CREATE/DROP TABLE; single-row INSERT [column list] VALUES
//! (expressions); [WITH [RECURSIVE] ...] SELECT [DISTINCT [ON (e, ...)]]
//! targets [FROM items joined by commas or [INNER|LEFT|RIGHT|FULL [OUTER]|
//! CROSS] JOIN ... ON e | USING (c, ...)] [WHERE e] [GROUP BY e, ...] [HAVING
//! e] {UNION|INTERSECT|EXCEPT [ALL] ...} [ORDER BY key [ASC|DESC] [NULLS
//! FIRST|LAST], ...] [LIMIT n|ALL] [OFFSET n] [FETCH FIRST n ROWS ONLY];
//! UPDATE t SET c = e, ... [WHERE e]; DELETE FROM t [WHERE e];
//! BEGIN/COMMIT/ROLLBACK [TRANSACTION]. Query blocks (subqueries, CTE bodies,
//! set-operation branches) live in Pool.queries; `Pool.complex` routes a
//! statement to the general engine.
//!
//! Expressions use PostgreSQL precedence, lowest first: OR, AND, NOT, IS,
//! comparison (non-associative), BETWEEN/IN/LIKE/ILIKE, `||` and the JSON
//! operators, `+ -`, `* / %`, AT TIME ZONE, unary `+ -`, `::`. Primaries
//! are literals (including typed literals such as DATE '...'), (qualified)
//! columns, parentheses, CASE, CAST, COALESCE, NULLIF, function calls,
//! CURRENT_TIMESTAMP / CURRENT_DATE and `$n`. Recursion and tree depth are bounded by
//! Config.expr_depth and nodes by Config.expr_nodes (StatementTooComplex).
//!
//! `legacy_alpha` first runs the frozen alpha recognizer (alpha.sig) so kind
//! 1/2 replay accepts exactly the alpha grammar; it must never grow.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("lexer.sig");
const ast = @import("ast.sig");
const collation_module = @import("collation.sig");
const alpha = @import("alpha.sig");
const numeric = @import("numeric.sig");
const sequence = @import("sequence.sig");
const character = @import("character.sig");
const interval_text = @import("interval_text.sig");
const bit_string = @import("bit_string.sig");
const array_module = @import("array.sig");
const catalog_objects = @import("catalog_objects.sig");
const stack_guard = @import("stack_guard.sig");
const index_catalog = @import("index_catalog.sig");
const Error = types.Error;
const Token = lexer.Token;
const Symbol = lexer.Symbol;
const none = ast.none;

pub const Mode = enum { standard, legacy_alpha };
pub const Options = struct {
    mode: Mode = .standard,
    dialect: types.Dialect = .postgres,
    /// Longest string literal (value-heap lane): 0 keeps Config.text_bytes.
    /// A longer bound admits literals that evaluate out of line.
    literal_limit: usize = 0,
    /// standard_conforming_strings: false reads '...' with backslash
    /// escapes (lexer.Tokenizer.standard_strings).
    standard_strings: bool = true,
};

pub fn Parser(comptime config: types.Config) type {
    const Ast = ast.Ast(config);
    return struct {
        const Self = @This();
        tokens: lexer.Tokenizer,
        current: Token = .{},
        previous_end: usize = 0,
        /// One-token lookahead cache: the token after current and the
        /// tokenizer state after it.
        peeked: Token = .{},
        after_peek: lexer.Tokenizer = undefined,
        has_peek: bool = false,
        pool: *Ast.Pool,
        source: []const u8,
        mode: Mode = .standard,
        /// Last consumed dialect-only token in source order.
        last_native_syntax: ?usize = null,
        /// Statement offset of the latest FETCH ... WITH TIES' WITH (the
        /// limit clause location gram.y's WITH TIES refusals point at).
        ties_at: usize = 0,
        recursion: usize = 0,
        /// `WITH ... INSERT / UPDATE / DELETE` (B12 wave 7): the block
        /// holding the WITH list the top-level query parsed, for topQuery.
        with_dml: u16 = none,
        /// The nesting level of the WITH entry body being read, where a
        /// WITH list may precede a data-modifying statement, and whether
        /// one did (query).
        body_level: usize = 0,
        body_dml: bool = false,
        /// The next functionCall is a FROM-clause function (func_table):
        /// OVER after it is a table alias there, never a window.
        from_call: bool = false,
        /// Inside a data-modifying WITH entry: the statement ends at `)`.
        nested: usize = 0,
        /// Parsing a b_expr (DEFAULT, a BETWEEN lower bound): COLLATE ends
        /// it instead of applying; every nested expression() is an a_expr.
        b_expr: bool = false,
        /// The table a CREATE TABLE / ALTER TABLE defines columns of (the
        /// column-definition messages name it).
        table_ident: ast.Ident = .{},
        /// CREATE UNLOGGED: the TABLE that follows is unlogged.
        unlogged_prefix: bool = false,
        /// Parsing PARTITION OF column options: no type follows the name.
        typed_column: bool = false,
        /// SELECT ... INTO (PostgreSQL's IntoClause): the recursion depth of
        /// the top-level query whose first SELECT may carry INTO (0: none),
        /// what a refused INTO reports, and the target once read.
        into_depth: usize = 0,
        into_context: IntoContext = .none,
        into_target: ?SelectInto = null,

        /// Parses exactly one statement. The pool is reset first.
        pub fn parse(source: []const u8, pool: *Ast.Pool, mode: Mode) Error!Ast.Statement {
            return parseWithOptions(source, pool, .{ .mode = mode });
        }

        pub fn parseWithOptions(source: []const u8, pool: *Ast.Pool, options: Options) Error!Ast.Statement {
            var statement: Ast.Statement = undefined;
            try parseInto(source, pool, options, &statement);
            return statement;
        }

        /// parseWithOptions writing the statement into `dest`. A statement
        /// is as large as its largest variant (CREATE TABLE's columns and
        /// constraints), so per-statement paths parse in place instead of
        /// copying the whole union through every return.
        pub fn parseInto(source: []const u8, pool: *Ast.Pool, options: Options, dest: *Ast.Statement) Error!void {
            var self: Self = undefined;
            self.pool = pool;
            self.source = &.{};
            pool.syntax_kind = .none;
            initParser(source, pool, options, &self) catch |err| return self.noteSyntax(err);
            return self.statementInto(dest) catch |err| self.noteSyntax(err);
        }

        /// Records where a syntax error was found (messages lane): the
        /// token being scanned when the tokenizer failed, else the current
        /// token (gram.y reports the lookahead token).
        fn noteSyntax(self: *Self, err: Error) Error {
            const unsafe_unicode = err == error.UnsupportedStatement and self.tokens.failure == .unsafe_unicode;
            if ((err != error.Syntax and !unsafe_unicode and !(err == error.InvalidEscapeSequence and self.tokens.failure != .none)) or self.source.len == 0 or self.pool.syntax_kind == .message) return err;
            if (unsafe_unicode) {
                self.pool.syntax_start = self.tokens.token_start;
                self.pool.syntax_end = self.tokens.token_start;
                self.pool.syntax_kind = .unsafe_unicode;
                return err;
            }

            const pool = self.pool;
            switch (pool.syntax_kind) {
                .select_into_here, .select_into_view, .select_into_copy => return err,
                else => {},
            }
            const failure = self.tokens.failure;
            if (self.tokens.failure_start) |start| {
                // A Unicode escape: PostgreSQL's position inside the literal.
                pool.syntax_start = start;
                pool.syntax_end = self.tokens.failure_end;
                pool.syntax_kind = switch (failure) {
                    .unicode_escape => .unicode_escape,
                    .unicode_escape_e => .unicode_escape_e,
                    .surrogate_pair => .surrogate_pair,
                    .surrogate_pair_near => .surrogate_pair_near,
                    .escape_value => .escape_value,
                    .escape_value_near => .escape_value_near,
                    .uescape_literal => .uescape_literal,
                    else => .uescape_character,
                };
                return err;
            }
            if (failure != .none) {
                pool.syntax_start = self.tokens.token_start;
                pool.syntax_end = self.source.len;
                pool.syntax_kind = switch (failure) {
                    .unterminated_string => .unterminated_string,
                    .unterminated_identifier => .unterminated_identifier,
                    .unterminated_dollar => .unterminated_dollar,
                    .unterminated_comment => .unterminated_comment,
                    .numeric_junk => .numeric_junk,
                    .parameter_junk => .parameter_junk,
                    .parameter_large => .parameter_large,
                    .invalid_hexadecimal => .invalid_hexadecimal,
                    .invalid_octal => .invalid_octal,
                    .invalid_binary => .invalid_binary,
                    else => .token,
                };
                if (@intFromEnum(failure) >= @intFromEnum(lexer.ScanFailure.numeric_junk)) pool.syntax_end = self.tokens.failure_end;
                if (pool.syntax_kind == .token) {
                    // The offending bytes up to the next space.
                    var end = @min(self.tokens.token_start + 1, self.source.len);
                    while (end < self.source.len and !lexer.isSpace(self.source[end])) end += 1;
                    pool.syntax_end = end;
                }
                return err;
            }
            const token = self.current;
            if (token.kind == .end) {
                pool.syntax_kind = .end_of_input;
                pool.syntax_start = self.source.len;
                pool.syntax_end = self.source.len;
            } else {
                pool.syntax_kind = .token;
                pool.syntax_start = token.start - token.prefix;
                pool.syntax_end = token.end + token.suffix;
            }
            return err;
        }

        const DatabaseName = types.Values(config).Name;
        pub const DatabaseCommand = union(enum) {
            create: CreateDatabase,
            drop: struct { name: DatabaseName, if_exists: bool },
        };
        /// CREATE DATABASE's options; null for the template's, or the
        /// default, value.
        pub const CreateDatabase = struct {
            name: DatabaseName,
            template: ?DatabaseName = null,
            owner: ?DatabaseName = null,
            tablespace: ?DatabaseName = null,
            connection_limit: i32 = -1,
            allow_connections: bool = true,
            is_template: bool = false,
        };

        /// A cluster owner can recognize these utility statements without
        /// borrowing a database workspace or changing the normal SQL parser.
        pub fn parseDatabaseCommand(source: []const u8, options: Options) Error!?DatabaseCommand {
            if (options.mode != .standard or options.dialect != .postgres) return null;
            var tokens: lexer.Tokenizer = .{ .source = source, .text_limit = config.text_bytes };
            const first = try tokens.next();
            const is_create = wordIs(source, first, "create");
            const is_drop = wordIs(source, first, "drop");
            if (!is_create and !is_drop) return null;
            if (!wordIs(source, try tokens.next(), "database")) return null;

            var token = try tokens.next();
            const if_exists = is_drop and wordIs(source, token, "if");
            if (if_exists) {
                if (!wordIs(source, try tokens.next(), "exists")) return error.Syntax;
                token = try tokens.next();
            }
            const name = try databaseName(source, token);
            var end = try tokens.next();
            var command: DatabaseCommand = .{ .drop = .{ .name = name, .if_exists = if_exists } };
            if (is_create) {
                command = .{ .create = .{ .name = name } };
                end = try databaseOptions(&tokens, source, end, &command.create);
            } else if (is_drop and (wordIs(source, end, "with") or (end.kind == .symbol and end.symbol == .lparen))) {
                // DROP DATABASE name [WITH] ( FORCE [, ...] ) (DropdbStmt).
                if (wordIs(source, end, "with")) end = try tokens.next();
                if (end.kind != .symbol or end.symbol != .lparen) return error.Syntax;
                while (true) {
                    if (!wordIs(source, try tokens.next(), "force")) return error.Syntax;
                    end = try tokens.next();
                    if (end.kind == .symbol and end.symbol == .comma) continue;
                    if (end.kind != .symbol or end.symbol != .rparen) return error.Syntax;
                    break;
                }
                end = try tokens.next();
            }
            if (end.kind == .symbol and end.symbol == .semicolon) {
                end = try tokens.next();
                if (end.kind != .end) return error.Syntax;
            }
            if (end.kind == .word) return error.UnsupportedStatement;
            if (end.kind != .end) return error.Syntax;
            return command;
        }

        pub const DropAccessMethod = struct { name: DatabaseName, if_exists: bool };

        /// DROP ACCESS METHOD [IF EXISTS] name [CASCADE | RESTRICT]
        /// (RemoveObjects of OBJECT_ACCESS_METHOD); null for any other
        /// statement.
        pub fn parseDropAccessMethod(source: []const u8) Error!?DropAccessMethod {
            var tokens: lexer.Tokenizer = .{ .source = source, .text_limit = config.text_bytes };
            if (!wordIs(source, try tokens.next(), "drop")) return null;
            if (!wordIs(source, try tokens.next(), "access")) return null;
            if (!wordIs(source, try tokens.next(), "method")) return error.Syntax;
            var token = try tokens.next();
            const if_exists = wordIs(source, token, "if");
            if (if_exists) {
                if (!wordIs(source, try tokens.next(), "exists")) return error.Syntax;
                token = try tokens.next();
            }
            const name = try databaseName(source, token);
            var end = try tokens.next();
            if (wordIs(source, end, "cascade") or wordIs(source, end, "restrict")) end = try tokens.next();
            if (end.kind == .symbol and end.symbol == .semicolon) end = try tokens.next();
            if (end.kind != .end) return error.Syntax;
            return .{ .name = name, .if_exists = if_exists };
        }

        fn databaseName(source: []const u8, token: Token) Error!DatabaseName {
            const ident = try identToken(token, .standard);
            var name: DatabaseName = .{ .len = ident.len };
            identBytes(source, ident, &name.bytes);
            return name;
        }

        const DatabaseOption = enum(u4) { template, encoding, locale, locale_provider, lc_collate, lc_ctype, tablespace, owner, connection_limit, allow_connections, is_template, strategy };

        /// The cluster resolves the names. Each database uses UTF-8 and the
        /// C locale.
        fn databaseOptions(tokens: *lexer.Tokenizer, source: []const u8, first: Token, out: *CreateDatabase) Error!Token {
            var key = if (wordIs(source, first, "with")) try tokens.next() else first;
            var seen: u16 = 0;
            while (key.kind == .word) : (key = try tokens.next()) {
                const option: DatabaseOption = if (wordIs(source, key, "connection")) blk: {
                    if (!wordIs(source, try tokens.next(), "limit")) return error.Syntax;
                    break :blk .connection_limit;
                } else databaseOption(source, key) orelse return error.UnsupportedStatement;
                const bit = @as(u16, 1) << @intFromEnum(option);
                if (seen & bit != 0) return error.Syntax;
                seen |= bit;
                var value = try tokens.next();
                if (value.kind == .symbol and value.symbol == .eq) value = try tokens.next();
                if (wordIs(source, value, "default")) continue;
                switch (option) {
                    .template, .owner, .tablespace => {
                        const name = try databaseTemplateName(source, value);
                        switch (option) {
                            .template => out.template = name,
                            .owner => out.owner = name,
                            else => out.tablespace = name,
                        }
                        continue;
                    },
                    .connection_limit => {
                        const negative = value.kind == .symbol and value.symbol == .minus;
                        if (negative) value = try tokens.next();
                        if (value.kind != .integer) return error.Syntax;
                        const limit = std.math.cast(i32, value.integer) orelse return error.Syntax;
                        out.connection_limit = if (negative) -limit else limit;
                        if (out.connection_limit < -1) return error.InvalidParameterValue;
                        continue;
                    },
                    else => {},
                }
                if (value.kind == .integer) switch (option) {
                    .encoding => {
                        if (value.integer != 6) return error.UnsupportedStatement;
                        continue;
                    },
                    .allow_connections, .is_template => {
                        if (value.integer > 1) return error.Syntax;
                        if (option == .is_template) out.is_template = value.integer == 1 else out.allow_connections = value.integer == 1;
                        continue;
                    },
                    else => return error.Syntax,
                };
                var buffer: [32]u8 = undefined;
                const setting = switch (value.kind) {
                    .word, .quoted_word => blk: {
                        // opt_boolean_or_string: reserved, but values here.
                        inline for (.{ "true", "false", "on" }) |word| if (wordIs(source, value, word)) break :blk word;
                        const ident = try identToken(value, .standard);
                        if (ident.len > buffer.len) return error.UnsupportedStatement;
                        identBytes(source, ident, &buffer);
                        break :blk buffer[0..ident.len];
                    },
                    .string => blk: {
                        if (value.len > buffer.len) return error.UnsupportedStatement;
                        lexer.decodeQuoted(source, value.quoted(), buffer[0..value.len]);
                        break :blk buffer[0..value.len];
                    },
                    else => return error.Syntax,
                };
                const supported = switch (option) {
                    .template, .owner, .tablespace, .connection_limit => unreachable,
                    .allow_connections, .is_template => blk: {
                        const yes = types.keyword(setting, "true") or types.keyword(setting, "on");
                        if (!yes and !types.keyword(setting, "false") and !types.keyword(setting, "off")) return error.Syntax;
                        if (option == .is_template) out.is_template = yes else out.allow_connections = yes;
                        break :blk true;
                    },
                    .encoding => types.keyword(setting, "utf8") or types.keyword(setting, "utf-8"),
                    .locale, .lc_collate, .lc_ctype => types.same(setting, "C"),
                    .locale_provider => types.keyword(setting, "libc"),
                    // How the template is copied: no difference to see.
                    .strategy => types.keyword(setting, "wal_log") or types.keyword(setting, "file_copy"),
                };
                if (!supported) return error.UnsupportedStatement;
            }
            return key;
        }

        fn databaseTemplateName(source: []const u8, value: Token) Error!DatabaseName {
            if (value.kind != .string) return databaseName(source, value);
            var name: DatabaseName = .{ .len = value.len };
            if (name.len == 0) return error.Syntax;
            if (name.len > name.bytes.len) return error.NameCapacity;
            lexer.decodeQuoted(source, value.quoted(), name.bytes[0..name.len]);
            return name;
        }

        fn databaseOption(source: []const u8, token: Token) ?DatabaseOption {
            inline for (@typeInfo(DatabaseOption).@"enum".field_names) |name| {
                if (wordIs(source, token, name)) return @field(DatabaseOption, name);
            }
            return null;
        }

        /// EXPLAIN options (B12 wave 7, ddl-compat adds the text format,
        /// the unparenthesized form and PostgreSQL's other options).
        pub const Explain = struct {
            analyze: bool = false,
            json: bool = false,
            costs: bool = true,
            verbose: bool = false,
            /// SUMMARY: Planning / Execution Time lines (default: ANALYZE).
            summary: ?bool = null,
            /// FORMAT JSON of more than one plan node (a join, a WITH, a set
            /// operation, a write, ...): the plan tree.
            tree: bool = false,
        };
        pub const Parsed = struct { command: Ast.Statement, explain: ?Explain = null };

        /// EXPLAIN uses the normal statement parser and original source spans.
        /// Only first-level PostgreSQL statements allow this wrapper.
        pub fn parseTop(source: []const u8, pool: *Ast.Pool, mode: Mode) Error!Parsed {
            return parseTopWithOptions(source, pool, .{ .mode = mode });
        }

        pub fn parseTopWithOptions(source: []const u8, pool: *Ast.Pool, options: Options) Error!Parsed {
            var parsed: Parsed = undefined;
            try parseTopInto(source, pool, options, &parsed);
            return parsed;
        }

        /// parseTopWithOptions writing into `dest` (no statement copies;
        /// see parseInto).
        pub fn parseTopInto(source: []const u8, pool: *Ast.Pool, options: Options, dest: *Parsed) Error!void {
            var self: Self = undefined;
            self.pool = pool;
            self.source = &.{};
            pool.syntax_kind = .none;
            initParser(source, pool, options, &self) catch |err| return self.noteSyntax(err);
            return self.parseTopBody(options, dest) catch |err| self.noteSyntax(err);
        }

        fn parseTopBody(self: *Self, options: Options, dest: *Parsed) Error!void {
            const pool = self.pool;
            dest.explain = null;
            if (options.mode != .standard or !try self.takeRaw("explain")) return self.statementInto(&dest.command);
            var explain = try self.explainOptions();
            // EXPLAIN DECLARE name ... CURSOR FOR query (ExplainOneUtility):
            // the cursor's query; no cursor is declared.
            if (self.rawWord("declare")) {
                try self.advance();
                _ = try self.identifier();
                while (true) {
                    if ((try self.takeRaw("binary")) or (try self.takeRaw("insensitive")) or (try self.takeRaw("asensitive")) or (try self.takeRaw("scroll"))) continue;
                    if (try self.takeWord("NO")) {
                        if (!try self.takeRaw("scroll")) return error.Syntax;
                        continue;
                    }
                    break;
                }
                if (!try self.takeRaw("cursor")) return error.Syntax;
                if (self.isWord("WITH") or self.rawWord("without")) {
                    try self.advance();
                    if (!try self.takeRaw("hold")) return error.Syntax;
                }
                if (!try self.takeWord("FOR")) return error.Syntax;
                if (!(self.isWord("SELECT") or self.isWord("WITH") or self.isWord("VALUES") or self.isWord("TABLE"))) return error.Syntax;
            }
            // EXPLAIN EXECUTE name [(args)] (ExplainExecuteQuery): the
            // prepared query's plan, its parameters the arguments' values.
            if (self.rawWord("execute")) {
                try self.statementInto(&dest.command);
                if (!(dest.command == .session and dest.command.session == .execute)) return error.UnsupportedStatement;
                dest.explain = explain;
                return;
            }
            // EXPLAIN CREATE TABLE ... AS / CREATE MATERIALIZED VIEW / SELECT
            // ... INTO (ExplainOneUtility's CreateTableAsStmt): the query's
            // plan; with ANALYZE the relation is created and filled.
            // EXPLAIN INSERT / UPDATE / DELETE / MERGE: the
            // statement's ModifyTable node; ANALYZE runs it.
            const creates = self.rawWord("create");
            const modifies = self.rawWord("insert") or self.rawWord("update") or self.rawWord("delete") or self.rawWord("merge");
            if (!creates and !modifies and !self.queryWord() and !(self.isSymbol(.lparen) and try self.parenthesizedQuery(false))) return error.UnsupportedStatement;
            try self.statementInto(&dest.command);
            const root = switch (dest.command) {
                .select, .query => |index| index,
                .insert, .update, .delete, .merge => {
                    explain.tree = true;
                    dest.explain = explain;
                    return;
                },
                .create_table => |*table| {
                    if (table.as_query == none and table.as_execute == null) return error.UnsupportedStatement;
                    explain.tree = true;
                    dest.explain = explain;
                    return;
                },
                .create_view => |*view| {
                    if (!view.materialized) return error.UnsupportedStatement;
                    explain.tree = true;
                    dest.explain = explain;
                    return;
                },
                else => return error.UnsupportedStatement,
            };
            // FORMAT JSON of a single block over at most one FROM item is
            // one plan node.
            const selected = &pool.queries[root];
            explain.tree = pool.query_len != 1 or selected.item_count > 1 or selected.cte_count != 0 or selected.set_op != .none or
                selected.distinct or selected.distinct_on_count != 0 or selected.group_count != 0 or
                selected.grouping_sets != none or selected.rollup or selected.having != none or selected.window_defs != none;
            dest.explain = explain;
        }

        fn initParser(source: []const u8, pool: *Ast.Pool, options: Options, self: *Self) Error!void {
            pool.reset();
            if (options.mode == .legacy_alpha) try alpha.Recognizer(config).check(source);
            const dialect: types.Dialect = if (options.mode == .legacy_alpha) .postgres else options.dialect;
            self.* = .{ .tokens = .{ .source = source, .text_limit = @max(config.text_bytes, options.literal_limit), .dialect = dialect, .standard_strings = options.standard_strings },
                .pool = pool, .source = source, .mode = options.mode };
            try self.advance();
        }

        /// `EXPLAIN [ANALYZE] [VERBOSE]` or `EXPLAIN (option [value], ...)`.
        /// FORMAT TEXT (the default) and JSON; COSTS, VERBOSE, SUMMARY
        /// apply; BUFFERS, SETTINGS, WAL, TIMING, MEMORY, SERIALIZE and
        /// GENERIC_PLAN are accepted (no extra lines). YAML and XML are 0A000.
        fn explainOptions(self: *Self) Error!Explain {
            var options: Explain = .{};
            if (!try self.takeSymbol(.lparen)) {
                if (try self.takeRaw("analyze") or try self.takeRaw("analyse")) options.analyze = true;
                if (try self.takeRaw("verbose")) options.verbose = true;
                return options;
            }
            var have_format = false;
            var have_analyze = false;
            while (true) {
                if (try self.takeRaw("format")) {
                    if (have_format or self.current.kind != .word) return error.Syntax;
                    if (try self.takeRaw("json")) options.json = true else if (!try self.takeRaw("text")) return error.UnsupportedStatement;
                    have_format = true;
                } else if (self.current.kind == .word) {
                    const word = self.current.raw(self.source);
                    const analyze = types.keyword(word, "analyze") or types.keyword(word, "analyse");
                    if (analyze and have_analyze) return error.Syntax;
                    try self.advance();
                    var on = true;
                    if (try self.takeRaw("false") or try self.takeRaw("off") or try self.takeExplainDigit("0")) {
                        on = false;
                    } else if (!try self.takeRaw("true") and !try self.takeRaw("on")) {
                        _ = try self.takeExplainDigit("1");
                    }
                    if (analyze) {
                        have_analyze = true;
                        options.analyze = on;
                    } else if (types.keyword(word, "costs")) {
                        options.costs = on;
                    } else if (types.keyword(word, "verbose")) {
                        options.verbose = on;
                    } else if (types.keyword(word, "summary")) {
                        options.summary = on;
                    } else {
                        const known = [_][]const u8{ "buffers", "settings", "wal", "timing", "memory", "serialize", "generic_plan" };
                        var found = false;
                        for (known) |name| found = found or types.keyword(word, name);
                        if (!found) return error.Syntax;
                        // SERIALIZE takes NONE / TEXT / BINARY.
                        if (types.keyword(word, "serialize")) _ = (try self.takeRaw("none")) or (try self.takeRaw("text")) or (try self.takeRaw("binary"));
                    }
                } else return error.Syntax;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            return options;
        }

        fn takeExplainDigit(self: *Self, comptime digit: []const u8) Error!bool {
            if (self.current.kind != .integer or !types.same(self.current.raw(self.source), digit)) return false;
            try self.advance();
            return true;
        }

        fn advance(self: *Self) Error!void {
            self.previous_end = self.current.end + self.current.suffix;
            if (self.current.dialectQuotedIdentifier(self.source))
                self.last_native_syntax = self.current.start - 1;
            if (self.has_peek) {
                self.current = self.peeked;
                self.tokens = self.after_peek;
                self.has_peek = false;
                if (self.current.truncated and self.pool.truncated == null) self.pool.truncated = .{
                    .start = self.current.start - self.current.prefix,
                    .len = self.current.end + self.current.suffix - (self.current.start - self.current.prefix),
                };
                return;
            }
            self.current = try self.tokens.next();
            if (self.current.truncated and self.pool.truncated == null) self.pool.truncated = .{
                .start = self.current.start - self.current.prefix,
                .len = self.current.end + self.current.suffix - (self.current.start - self.current.prefix),
            };
        }

        /// Whether the token after `current` can be a string constant, by
        /// its first byte: '...' $...$ E'' U&'' B'' X'' N'', or a comment
        /// that may hide one. Read for every name in an expression, before
        /// the word lists of typed literals.
        fn stringMayFollow(self: *const Self) bool {
            if (self.has_peek) return self.peeked.kind == .string;
            var at = self.tokens.position;
            while (at < self.source.len and lexer.isSpace(self.source[at])) at += 1;
            if (at == self.source.len) return false;
            return switch (self.source[at]) {
                '\'', '$', '-', '/', 'e', 'E', 'u', 'U', 'b', 'B', 'x', 'X', 'n', 'N' => true,
                else => false,
            };
        }

        /// The token after `current`, without consuming anything.
        fn peek(self: *Self) Error!Token {
            if (!self.has_peek) {
                var copy = self.tokens;
                self.peeked = copy.next() catch |err| {
                    self.tokens.failure = copy.failure;
                    self.tokens.failure_start = copy.failure_start;
                    self.tokens.failure_end = copy.failure_end;
                    self.tokens.token_start = copy.token_start;
                    self.tokens.position = copy.position;
                    return err;
                };
                self.after_peek = copy;
                self.has_peek = true;
            }
            return self.peeked;
        }

        /// The token after the peeked one (null when it does not scan).
        fn peekSecond(self: *Self) ?Token {
            _ = self.peek() catch return null;
            var copy = self.after_peek;
            return copy.next() catch null;
        }

        fn isWord(self: *const Self, comptime expected: []const u8) bool {
            return self.current.isWord(expected);
        }

        fn takeWord(self: *Self, comptime expected: []const u8) Error!bool {
            if (!self.isWord(expected)) return false;
            try self.advance();
            return true;
        }

        fn expectWord(self: *Self, comptime expected: []const u8) Error!void {
            if (!try self.takeWord(expected)) return error.Syntax;
        }

        fn isSymbol(self: *const Self, symbol: Symbol) bool {
            return self.current.kind == .symbol and self.current.symbol == symbol;
        }

        fn takeSymbol(self: *Self, symbol: Symbol) Error!bool {
            if (!self.isSymbol(symbol)) return false;
            try self.advance();
            return true;
        }

        fn expectSymbol(self: *Self, symbol: Symbol) Error!void {
            if (!try self.takeSymbol(symbol)) return error.Syntax;
        }

        fn wordIs(source: []const u8, token: Token, comptime wanted: []const u8) bool {
            return token.kind == .word and types.keyword(token.raw(source), wanted);
        }

        fn finish(self: *Self) Error!void {
            if (self.nested != 0) {
                if (!self.isSymbol(.rparen)) return error.Syntax;
                return;
            }
            _ = try self.takeSymbol(.semicolon);
            if (self.current.kind != .end) return error.Syntax;
        }

        /// A capacity refusal, with the limit that was met recorded for
        /// the message that names it and its option (types.Limit).
        /// A 42601 with PostgreSQL's own text at byte `at` of the statement
        /// (gram.y and transformColumnDefinition messages).
        fn syntaxMessage(self: *Self, at: usize, comptime format: []const u8, args: anytype) Error {
            const pool = self.pool;
            var writer: std.Io.Writer = .fixed(&pool.parse_message);
            writer.print(format, args) catch {};
            pool.parse_message_len = @intCast(writer.end);
            pool.syntax_kind = .message;
            pool.syntax_start = at;
            pool.syntax_end = at;
            pool.parse_message_positioned = true;
            return error.Syntax;
        }

        /// syntaxMessage's 42P17 counterpart (InvalidObjectDefinition).
        fn definitionMessage(self: *Self, at: usize, comptime format: []const u8, args: anytype) Error {
            const pool = self.pool;
            var writer: std.Io.Writer = .fixed(&pool.parse_message);
            writer.print(format, args) catch {};
            pool.parse_message_len = @intCast(writer.end);
            pool.syntax_kind = .definition_message;
            pool.syntax_start = at;
            pool.syntax_end = at;
            pool.parse_message_positioned = true;
            return error.InvalidObjectDefinition;
        }

        /// syntaxMessage without a statement position (parse analysis
        /// raising it where PostgreSQL has no location).
        fn plainSyntaxMessage(self: *Self, comptime format: []const u8, args: anytype) Error {
            const err = self.syntaxMessage(0, format, args);
            self.pool.parse_message_positioned = false;
            return err;
        }

        /// Statement offset of the current token (its delimiters included).
        fn here(self: *const Self) usize {
            return self.current.start - self.current.prefix;
        }

        fn over(self: *Self, limit: types.Limit, err: Error) Error {
            self.pool.limit = limit;
            self.pool.limit_error = err;
            return err;
        }

        /// A refusal from a list with no option of its own: `what` it
        /// holds and how many.
        /// transformContainerSubscripts' 54000: the subscripts past MAXDIM
        /// are read (and dropped) to count them all.
        fn tooManySubscripts(self: *Self) Error {
            var count: usize = array_module.max_dims + 1;
            while (true) {
                if (!self.isSymbol(.colon)) _ = try self.expression();
                if (try self.takeSymbol(.colon)) {
                    if (!self.isSymbol(.rbracket)) _ = try self.expression();
                }
                try self.expectSymbol(.rbracket);
                if (!try self.takeSymbol(.lbracket)) break;
                count += 1;
            }
            return self.overList(array_module.dimensions_limit_what, count, error.ProgramLimitExceeded);
        }

        fn overList(self: *Self, comptime what: []const u8, max: usize, err: Error) Error {
            self.pool.limit_what = what;
            self.pool.limit_max = max;
            return self.over(.fixed, err);
        }

        /// A chain of AND, or of OR. Both are associative in three-valued
        /// logic and their operands are evaluated left to right, up to the
        /// one that decides, however the chain is grouped. A chain of up
        /// to Ast.chain_run operands is the left-deep tree it always was.
        /// One operand more and its nodes are relinked into a balanced
        /// tree (`prefix`), and the operands after it are joined pairwise
        /// as they come (a binary counter: `stack[i]` holds 2^i of them
        /// when bit i of `count` is set). So a chain of n operands nests
        /// about 2 log2 n deep, and an expression's depth counts nesting.
        const Balance = struct {
            kind: ast.NodeKind,
            terms: usize = 1,
            /// The operators of the left-deep tree, bottom to top.
            spine: [Ast.chain_run]u16 = undefined,
            prefix: u16 = none,
            count: usize = 0,
            stack: [16]u16 = undefined,

            fn link(self: *Balance, parser: *Self, left: u16, right: u16) Error!u16 {
                if (self.prefix == none) {
                    if (self.terms < Ast.chain_run) {
                        const id = try parser.pool.add(.{ .kind = self.kind, .a = left, .b = right });
                        self.spine[self.terms - 1] = id;
                        self.terms += 1;
                        return id;
                    }
                    self.rebalance(parser);
                }
                // The operands after the prefix: `left` stands for nothing
                // until finish joins them.
                var tree = right;
                var level: usize = 0;
                var joined = self.count;
                while (joined & 1 == 1) : (joined >>= 1) {
                    tree = try parser.pool.add(.{ .kind = self.kind, .a = self.stack[level], .b = tree });
                    level += 1;
                }
                if (level == self.stack.len) return parser.over(.expr_nodes, error.StatementTooComplex);
                self.stack[level] = tree;
                self.count += 1;
                return right;
            }

            /// The left-deep tree of chain_run operands becomes a balanced
            /// one over the same operands in the same order, in its own
            /// nodes.
            fn rebalance(self: *Balance, parser: *Self) void {
                const nodes = &parser.pool.nodes;
                var items: [Ast.chain_run]u16 = undefined;
                var n: usize = Ast.chain_run;
                items[0] = nodes[self.spine[0]].a;
                for (self.spine[0 .. n - 1], 1..) |id, index| items[index] = nodes[id].b;
                var free: usize = 0;
                while (n > 1) {
                    var out: usize = 0;
                    var index: usize = 0;
                    while (index + 1 < n) : (index += 2) {
                        const id = self.spine[free];
                        free += 1;
                        nodes[id].a = items[index];
                        nodes[id].b = items[index + 1];
                        nodes[id].depth = @max(nodes[items[index]].depth, nodes[items[index + 1]].depth) + 1;
                        items[out] = id;
                        out += 1;
                    }
                    if (index < n) {
                        items[out] = items[index];
                        out += 1;
                    }
                    n = out;
                }
                self.prefix = items[0];
            }

            fn finish(self: *Balance, parser: *Self, left: u16) Error!u16 {
                if (self.prefix == none) return left;
                var tree: u16 = none;
                var level: usize = 0;
                var joined = self.count;
                while (joined != 0) : (joined >>= 1) {
                    if (joined & 1 == 1) tree = if (tree == none) self.stack[level] else try parser.pool.add(.{ .kind = self.kind, .a = self.stack[level], .b = tree });
                    level += 1;
                }
                return parser.pool.add(.{ .kind = self.kind, .a = self.prefix, .b = tree });
            }
        };

        /// A chain of binary operators of one precedence (`+ -`, `* / %`,
        /// `||` and the operators beside it). They are applied as written,
        /// left to right, so the chain cannot be regrouped. A chain of up
        /// to Ast.chain_run operands is the left-deep tree it always was.
        /// One operand more and it is cut into runs of Ast.chain_step
        /// terms: every run after the first starts from a chain_carry
        /// leaf that stands for the value of the run before, and the runs
        /// become the arguments of one `chain` call (ast.Func), evaluated
        /// in a loop. So a chain of any length nests a run deep.
        const Runs = struct {
            terms: usize = 1,
            /// The operators of the plain tree, bottom to top.
            spine: [Ast.chain_run]u16 = undefined,
            /// A node that is no operator of the chain stands in its tree
            /// (a quantified comparison): it is not cut.
            mixed: bool = false,
            cut: bool = false,
            head: u16 = none,
            tail: u16 = none,

            /// `node`: the operator over the chain so far (`a`) and its
            /// right operand.
            fn link(self: *Runs, parser: *Self, node: ast.Node) Error!u16 {
                if (!self.cut) {
                    if (self.terms < Ast.chain_run or self.mixed) {
                        const id = try parser.pool.add(node);
                        if (self.terms - 1 < self.spine.len) self.spine[self.terms - 1] = id;
                        self.terms += 1;
                        return id;
                    }
                    try self.cutPlain(parser);
                }
                var next = node;
                if (self.terms == Ast.chain_step) {
                    self.append(parser, node.a);
                    next.a = try parser.pool.add(.{ .kind = .function, .func = .chain_carry });
                    self.terms = 1;
                }
                self.terms += 1;
                return parser.pool.add(next);
            }

            fn append(self: *Runs, parser: *Self, run: u16) void {
                if (self.head == none) self.head = run else parser.pool.nodes[self.tail].next = run;
                self.tail = run;
            }

            /// The plain tree of chain_run operands becomes runs: the
            /// first chain_step operands, then chain_step - 1 after each
            /// carry. The top run stays open for the operators to come.
            fn cutPlain(self: *Runs, parser: *Self) Error!void {
                const nodes = &parser.pool.nodes;
                const top = Ast.chain_run - 2;
                var at: usize = Ast.chain_step - 2;
                var open: usize = Ast.chain_run;
                while (at < top) : (at += Ast.chain_step - 1) {
                    self.append(parser, self.spine[at]);
                    nodes[self.spine[at + 1]].a = try parser.pool.add(.{ .kind = .function, .func = .chain_carry });
                    open = top - at + 1;
                }
                for (self.spine[0 .. top + 1]) |id| nodes[id].depth = @max(nodes[nodes[id].a].depth, nodes[nodes[id].b].depth) + 1;
                self.terms = open;
                self.cut = true;
            }

            fn finish(self: *Runs, parser: *Self, left: u16) Error!u16 {
                if (self.head == none) return left;
                parser.pool.nodes[self.tail].next = left;
                const chain = try parser.pool.add(.{ .kind = .function, .func = .chain, .b = self.head });
                var run = parser.pool.nodes[self.head].next;
                while (run != none) : (run = parser.pool.nodes[run].next) try parser.pool.raise(chain, run);
                return chain;
            }
        };

        const IntoContext = enum(u8) { none, view, copy };
        const SelectInto = struct { reference: Ast.TableRef, temporary: bool, at: usize, name_at: usize = 0 };

        /// SELECT targets INTO [TEMPORARY | TEMP | UNLOGGED] [TABLE] name:
        /// read at the top-level query's first SELECT (topQueryInto turns
        /// the statement into CREATE TABLE AS); anywhere else PostgreSQL's
        /// "SELECT ... INTO is not allowed here" (42601), a view's or
        /// COPY's own wording.
        fn selectInto(self: *Self) Error!void {
            const at = self.tokenStart();
            if (self.into_depth == 0 or self.recursion != self.into_depth or self.into_target != null) {
                // At the target table's name (exprLocation of the
                // IntoClause), past TEMPORARY / UNLOGGED / TABLE.
                var copy = self.tokens;
                var token = try copy.next();
                while (wordIs(self.source, token, "temporary") or wordIs(self.source, token, "temp") or wordIs(self.source, token, "unlogged") or token.isWord("TABLE") or wordIs(self.source, token, "local") or wordIs(self.source, token, "global")) token = try copy.next();
                const name_at = if (token.kind == .quoted_word) token.start - token.prefix else if (token.kind == .end) at else token.start;
                self.pool.syntax_start = name_at;
                self.pool.syntax_end = name_at;
                self.pool.syntax_kind = switch (self.into_context) {
                    .view => .select_into_view,
                    .copy => .select_into_copy,
                    .none => .select_into_here,
                };
                return error.Syntax;
            }
            try self.advance();
            var temporary = false;
            if (try self.takeRaw("temporary") or try self.takeRaw("temp")) {
                temporary = true;
            } else if (try self.takeRaw("local") or try self.takeRaw("global")) {
                if (!try self.takeRaw("temporary") and !try self.takeRaw("temp")) return error.Syntax;
                temporary = true;
            } else _ = try self.takeRaw("unlogged");
            _ = try self.takeWord("TABLE");
            const name_at = self.tokenStart();
            self.into_target = .{ .reference = try self.qualifiedName(), .temporary = temporary, .at = at, .name_at = name_at };
        }

        fn enter(self: *Self) Error!void {
            self.recursion += 1;
            if (self.recursion > config.expr_depth) return self.over(.expr_depth, error.StatementTooComplex);
            try stack_guard.check();
        }

        fn leave(self: *Self) void {
            self.recursion -= 1;
        }

        fn identToken(token: Token, mode: Mode) Error!ast.Ident {
            if (token.kind == .quoted_word) {
                if (token.len > config.name_bytes) return error.NameCapacity;
                return .{ .span = .{ .start = token.start, .len = token.end - token.start }, .quoted = true, .len = token.len };
            }
            const legacy_quantifier_name = mode == .legacy_alpha and (token.keyword == .any or token.keyword == .some);
            if (token.kind != .word or (lexer.reserved(token.keyword) and !legacy_quantifier_name)) return error.Syntax;
            if (token.len > config.name_bytes) return error.NameCapacity;
            return .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
        }

        fn identCurrent(self: *const Self) Error!ast.Ident {
            return identToken(self.current, self.mode);
        }

        fn identifier(self: *Self) Error!ast.Ident {
            const out = try self.identCurrent();
            try self.advance();
            return out;
        }

        /// `AS` labels may be any word, reserved or not.
        fn label(self: *Self) Error!ast.Ident {
            const token = self.current;
            if (token.kind == .word) {
                if (token.len > config.name_bytes) return error.NameCapacity;
                try self.advance();
                return .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
            }
            return self.identifier();
        }

        /// A ColId in a FROM item's column alias list: words this parser
        /// reserves but PostgreSQL does not (KEY, SET, INSERT, ...) too
        /// (B11 wave 6, catalog lane).
        fn columnAlias(self: *Self) Error!ast.Ident {
            const token = self.current;
            if (token.kind == .word and lexer.reserved(token.keyword)) switch (token.keyword) {
                .key, .insert, .update, .delete, .set, .by, .drop, .values, .between => {
                    if (token.len > config.name_bytes) return error.NameCapacity;
                    try self.advance();
                    return .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
                },
                else => {},
            };
            return self.identifier();
        }

        fn bareAlias(self: *Self) Error!?ast.Ident {
            if (try self.takeWord("AS")) return try self.label();
            if (self.current.kind == .quoted_word or (self.current.kind == .word and !lexer.reserved(self.current.keyword)))
                return try self.identifier();
            return null;
        }

        /// The INSERT / UPDATE / DELETE of a data-modifying WITH entry, which
        /// starts at offset `start` of `source` (B11). Parsed into the pool
        /// without resetting it; the statement ends before the entry's `)`.
        pub fn parseNested(source: []const u8, start: usize, pool: *Ast.Pool) Error!Ast.Statement {
            return parseNestedWithDialect(source, start, pool, .postgres);
        }

        pub fn parseNestedWithDialect(source: []const u8, start: usize, pool: *Ast.Pool, dialect: types.Dialect) Error!Ast.Statement {
            var self = Self{ .tokens = .{ .source = source, .text_limit = @max(config.text_bytes, source.len), .position = start, .dialect = dialect }, .pool = pool, .source = source, .mode = .standard, .nested = 1 };
            try self.advance();
            return self.dataStatement();
        }

        /// INSERT, UPDATE, DELETE or MERGE, up to finish().
        fn dataStatement(self: *Self) Error!Ast.Statement {
            if (try self.takeWord("INSERT")) return .{ .insert = try self.insert() };
            if (try self.takeWord("UPDATE")) return .{ .update = try self.update() };
            if (try self.takeWord("DELETE")) return .{ .delete = try self.delete() };
            if (self.rawWord("merge")) {
                try self.advance();
                return .{ .merge = try self.merge() };
            }
            return error.Syntax;
        }

        /// The data-modifying statement that is source[start..end], with the
        /// WITH list before it if it has one (a statement of a SQL function's
        /// body), parsed into the pool without resetting it; spans stay
        /// absolute in `source`. The text was admitted when it was stored:
        /// neither it nor its literals have a limit here.
        pub fn parseStatementAt(source: []const u8, start: usize, end: usize, pool: *Ast.Pool) Error!Ast.Statement {
            var self = Self{ .tokens = .{ .source = source[0..end], .position = start, .text_limit = @max(config.text_bytes, source.len) }, .pool = pool, .source = source[0..end], .mode = .standard };
            try self.advance();
            if (!self.isWord("WITH")) return self.dataStatement();
            var out: Ast.Statement = undefined;
            try self.topQueryInto(&out);
            return out;
        }

        /// parseNested, with the WITH list before the statement if it has one
        /// (a rule's action, a WITH entry of a deparsed statement).
        pub fn parseNestedStatement(source: []const u8, start: usize, pool: *Ast.Pool) Error!Ast.Statement {
            var self = Self{ .tokens = .{ .source = source, .text_limit = @max(config.text_bytes, source.len), .position = start }, .pool = pool, .source = source, .mode = .standard, .nested = 1 };
            try self.advance();
            if (!self.isWord("WITH")) return parseNested(source, start, pool);
            var out: Ast.Statement = undefined;
            try self.topQueryInto(&out);
            return out;
        }

        /// A standalone expression (column DEFAULT / generation text) parsed
        /// into the statement's pool without resetting it; its spans refer to
        /// `source`, which must be evaluated with that source. The text was
        /// admitted when it was stored: its literals have no limit here.
        pub fn parseExpression(source: []const u8, pool: *Ast.Pool) Error!u16 {
            var self = Self{ .tokens = .{ .source = source, .text_limit = @max(config.text_bytes, source.len) }, .pool = pool, .source = source, .mode = .standard };
            try self.advance();
            const id = try self.expression();
            if (self.current.kind != .end) return error.Syntax;
            return id;
        }

        /// An expression spanning exactly source[start..end] (a PL/pgSQL
        /// expression or routine argument, or a row-security predicate the
        /// facade appends to the statement text; B11 wave 3), parsed into the
        /// pool without resetting it; spans stay absolute in `source`.
        pub fn parseExpressionAt(source: []const u8, start: usize, end: usize, pool: *Ast.Pool) Error!u16 {
            var self = Self{ .tokens = .{ .source = source[0..end], .position = start, .text_limit = @max(config.text_bytes, source.len) }, .pool = pool, .source = source[0..end], .mode = .standard };
            try self.advance();
            const id = try self.expression();
            if (self.current.kind != .end) return error.Syntax;
            return id;
        }

        /// parseExpressionAt with the session's literal bound and
        /// standard_conforming_strings (a PL/pgSQL expression is parsed as
        /// SPI parses its query; round 14).
        pub fn parseExpressionAtWith(source: []const u8, start: usize, end: usize, pool: *Ast.Pool, options: Options) Error!u16 {
            var self = Self{ .tokens = .{ .source = source[0..end], .position = start, .text_limit = @max(config.text_bytes, options.literal_limit), .standard_strings = options.standard_strings }, .pool = pool, .source = source[0..end], .mode = .standard };
            try self.advance();
            const id = try self.expression();
            if (self.current.kind != .end) return error.Syntax;
            return id;
        }

        pub const TypeAt = struct { spec: TypeSpec, end: usize,
            /// A PL/pgSQL declaration's domain (or domain array type) OID
            /// (B11 wave 6, domain-routines lane); 0 for others.
            domain: u32 = 0 };

        /// A type name starting at `start` (routine argument and variable
        /// declarations); returns it and the offset after it.
        pub fn parseTypeAt(source: []const u8, start: usize, pool: *Ast.Pool) Error!TypeAt {
            var self = Self{ .tokens = .{ .source = source, .position = start, .text_limit = config.text_bytes }, .pool = pool, .source = source, .mode = .standard };
            try self.advance();
            const spec = try self.typeName();
            const end = if (self.current.kind == .end) source.len else self.current.start - self.current.prefix;
            return .{ .spec = spec, .end = end };
        }

        /// A cast of `inner` to the type named by exactly source[start..end]
        /// (pg_input_is_valid / pg_input_error_info's type name string,
        /// PostgreSQL's parseTypeString): built-in names with typmods and
        /// array brackets, or a user type name (domain, enum, composite);
        /// its spans stay absolute in `source`.
        pub fn parseCastTargetAt(source: []const u8, start: usize, end: usize, pool: *Ast.Pool, inner: u16) Error!u16 {
            var self = Self{ .tokens = .{ .source = source[0..end], .position = start, .text_limit = config.text_bytes }, .pool = pool, .source = source[0..end], .mode = .standard };
            try self.advance();
            if (self.current.kind == .end) return error.Syntax;
            const id = try self.castTarget(inner);
            if (self.current.kind != .end) return error.Syntax;
            return id;
        }

        pub const CompositeFieldAt = struct { name: ast.Ident, spec: TypeSpec, next: ?usize,
            /// A composite (or table row) type's `[schema.]name` (records
            /// lane): spec is `record` until the caller resolves it.
            user_name: ast.Ident = .{},
            user_schema: ast.Ident = .{} };

        /// One composite attribute in a body already delimited by CREATE
        /// TYPE. Use the same built-in names, arrays and typmods as columns.
        pub fn parseCompositeFieldAt(source: []const u8, start: usize, pool: *Ast.Pool) Error!?CompositeFieldAt {
            var self = Self{ .tokens = .{ .source = source, .position = start, .text_limit = config.text_bytes }, .pool = pool, .source = source, .mode = .standard };
            try self.advance();
            if (self.current.kind == .end) return null;
            const name = try self.identifier();
            var out: CompositeFieldAt = .{ .name = name, .spec = undefined, .next = null };
            // A built-in type, or a user type name (records lane: nested
            // composite fields and arrays of them).
            try self.fieldType(&out);
            if (self.current.kind == .end) return out;
            if (!try self.takeSymbol(.comma)) return error.UnsupportedStatement;
            if (self.current.kind == .end) return error.Syntax;
            out.next = self.current.start - self.current.prefix;
            return out;
        }

        /// A composite attribute's type alone (ALTER TYPE ... ALTER
        /// ATTRIBUTE ... TYPE; records lane): a built-in type or a user
        /// type name, optionally `[]`; `name` stays empty.
        pub fn parseFieldTypeAt(source: []const u8, start: usize, pool: *Ast.Pool) Error!CompositeFieldAt {
            var self = Self{ .tokens = .{ .source = source, .position = start, .text_limit = config.text_bytes }, .pool = pool, .source = source, .mode = .standard };
            try self.advance();
            var out: CompositeFieldAt = .{ .name = .{}, .spec = undefined, .next = null };
            try self.fieldType(&out);
            if (self.current.kind != .end) return error.Syntax;
            return out;
        }

        /// A composite field's type into `out` (built-in, or a user type
        /// name with an optional `[]`).
        fn fieldType(self: *Self, out: *CompositeFieldAt) Error!void {
            if (!typeWord(self.current) and !(try self.catalogTypeAhead())) {
                if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
                out.user_name = try self.identifier();
                if (try self.takeSymbol(.dot)) {
                    out.user_schema = out.user_name;
                    out.user_name = try self.identifier();
                }
                out.spec = .{ .ty = if (try self.userArraySuffix()) types.arrayType(.record).? else .record };
            } else out.spec = try self.typeName();
        }

        /// `[]`, `[n]` (repeated) or ARRAY [ `[n]` ] after a user type name:
        /// its array type (domains lane, B11 wave 6).
        /// Past the parenthesis closing the one the parser is at.
        fn skipParenthesized(self: *Self) Error!void {
            var depth: usize = 0;
            while (true) {
                if (self.current.kind == .end) return error.Syntax;
                if (self.isSymbol(.lparen)) depth += 1;
                if (self.isSymbol(.rparen)) depth -= 1;
                try self.advance();
                if (depth == 0) return;
            }
        }

        fn userArraySuffix(self: *Self) Error!bool {
            var array = false;
            while (self.isSymbol(.lbracket)) {
                try self.advance();
                if (self.current.kind == .integer) try self.advance();
                try self.expectSymbol(.rbracket);
                array = true;
            }
            if (!array and self.rawWord("array")) {
                try self.advance();
                if (try self.takeSymbol(.lbracket)) {
                    if (self.current.kind != .integer) return error.Syntax;
                    try self.advance();
                    try self.expectSymbol(.rbracket);
                }
                array = true;
            }
            return array;
        }

        /// A CREATE DOMAIN constraint (domains lane, B11 wave 6).
        pub const DomainConstraintAt = struct {
            name: ?ast.Ident = null,
            kind: enum(u8) { not_null, nullable, check } = .check,
            /// The CHECK expression's text.
            expression: ast.Span = .{},
        };

        /// CREATE DOMAIN's body after the name: [AS] type [COLLATE c]
        /// [DEFAULT b_expr] { [CONSTRAINT name] NOT NULL | NULL | CHECK (e) }.
        pub const DomainAt = struct {
            spec: TypeSpec = .{ .ty = .unknown },
            /// A user base type (spec.ty unknown): its name, and `[]`.
            user_type: ast.Ident = .{},
            user_type_schema: ast.Ident = .{},
            user_array: bool = false,
            /// COLLATE: a built-in OID, or a Pool.collation_names slot the
            /// Database resolves (user collations; wave 6 collations lane).
            collation: ast.CollateClause = .{},
            default: ?ast.Span = null,
            constraints: [ast.domain_constraints]DomainConstraintAt = undefined,
            count: usize = 0,
            /// Statement offset of the base type's name (DefineDomain's
            /// error positions).
            type_at: usize = 0,
        };

        /// CREATE DOMAIN's body spanning source[start..end] (the catalog
        /// object parser delimits it); expressions are checked for syntax
        /// in `pool` and kept as spans.
        pub fn parseDomainAt(source: []const u8, start: usize, end: usize, pool: *Ast.Pool) Error!DomainAt {
            var self = Self{ .tokens = .{ .source = source[0..end], .position = start, .text_limit = config.text_bytes }, .pool = pool, .source = source[0..end], .mode = .standard };
            try self.advance();
            var out: DomainAt = .{};
            _ = try self.takeWord("AS");
            out.type_at = self.tokenStart();
            if (typeWord(self.current) or try self.catalogTypeAhead()) {
                out.spec = try self.typeName();
                // regclass and the other OID aliases stay outside domains.
                if (out.spec.typmod < -1) return error.UnsupportedStatement;
            } else {
                const named = try self.qualifiedName();
                out.user_type = named.name;
                out.user_type_schema = named.schema orelse .{};
                if (self.isSymbol(.lparen)) return error.Syntax;
                out.user_array = try self.userArraySuffix();
            }
            // DefineDomain's NULL / NOT NULL bookkeeping (42601 messages).
            var null_defined = false;
            var not_null = false;
            while (self.current.kind != .end) {
                var name: ?ast.Ident = null;
                const constraint_at = self.tokenStart();
                if (try self.takeWord("CONSTRAINT")) name = try self.identifier();
                if (name == null and try self.takeRaw("collate")) {
                    // PostgreSQL: multiple COLLATE clauses (42601).
                    if (out.collation.state != .none) return error.Syntax;
                    const value = try self.collationName();
                    if (value.state == .unsupported) return error.UnsupportedStatement;
                    out.collation = value;
                    continue;
                }
                if (self.isWord("DEFAULT")) {
                    // PostgreSQL: multiple default expressions (42601).
                    if (out.default != null) return self.syntaxMessage(constraint_at, "multiple default expressions", .{});
                    try self.advance();
                    const first = self.tokenStart();
                    self.b_expr = true;
                    defer self.b_expr = false;
                    _ = try self.other();
                    out.default = try self.storedSpan(first);
                    continue;
                }
                var constraint: DomainConstraintAt = .{ .name = name };
                // DefineDomain: a [NOT] ENFORCED attribute (42601, at it).
                if (name == null and (self.rawWord("enforced") or (self.isWord("NOT") and wordIs(self.source, try self.peek(), "enforced"))))
                    return self.syntaxMessage(constraint_at, "specifying constraint enforceability not supported for domains", .{});
                if (try self.takeWord("NOT")) {
                    try self.expectWord("NULL");
                    constraint.kind = .not_null;
                    if (null_defined and !not_null) return self.syntaxMessage(constraint_at, "conflicting NULL/NOT NULL constraints", .{});
                    if (null_defined and not_null) return self.definitionMessage(constraint_at, "redundant NOT NULL constraint definition", .{});
                    if (self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit"))
                        return self.definitionMessage(constraint_at, "not-null constraints for domains cannot be marked NO INHERIT", .{});
                    null_defined = true;
                    not_null = true;
                } else if (try self.takeWord("NULL")) {
                    constraint.kind = .nullable;
                    if (null_defined and not_null) return self.syntaxMessage(constraint_at, "conflicting NULL/NOT NULL constraints", .{});
                    null_defined = true;
                } else if (try self.takeRaw("check")) {
                    try self.expectSymbol(.lparen);
                    const first = self.tokenStart();
                    _ = try self.expression();
                    constraint.expression = try self.storedSpan(first);
                    try self.expectSymbol(.rparen);
                    if (self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit"))
                        return self.definitionMessage(constraint_at, "check constraints for domains cannot be marked NO INHERIT", .{});
                    // DEFERRABLE / INITIALLY ...: at the attribute.
                    if (self.rawWord("deferrable") or self.rawWord("initially") or (self.isWord("NOT") and wordIs(self.source, try self.peek(), "deferrable")))
                        return self.syntaxMessage(self.tokenStart(), "specifying constraint deferrability not supported for domains", .{});
                } else if (self.rawWord("unique")) {
                    return self.syntaxMessage(constraint_at, "unique constraints not possible for domains", .{});
                } else if (self.rawWord("primary")) {
                    return self.syntaxMessage(constraint_at, "primary key constraints not possible for domains", .{});
                } else if (self.rawWord("references") or self.rawWord("foreign")) {
                    return self.syntaxMessage(constraint_at, "foreign key constraints not possible for domains", .{});
                } else if (self.rawWord("exclude")) {
                    return self.syntaxMessage(constraint_at, "exclusion constraints not possible for domains", .{});
                } else if (self.rawWord("generated")) {
                    return self.syntaxMessage(constraint_at, "specifying GENERATED not supported for domains", .{});
                } else return error.Syntax;
                if (out.count == out.constraints.len) return self.overList("constraints in one CREATE DOMAIN", out.constraints.len, error.StatementTooComplex);
                out.constraints[out.count] = constraint;
                out.count += 1;
            }
            return out;
        }

        fn statementInto(self: *Self, dest: *Ast.Statement) Error!void {
            // (No catalog statement starts with SELECT or WITH: queries skip
            // the attempt and the copies of its large result.)
            if (self.mode == .standard and !self.isWord("SELECT") and !self.isWord("WITH")) {
                // A bad escape its scan meets is the statement parser's to
                // report, at its position (scan.l); a syntax error is at the
                // catalog statement's lookahead token.
                var lookahead: lexer.Token = .{};
                const object = catalog_objects.parseLookahead(self.source, config.name_bytes, config.text_bytes, self.tokens.dialect, &lookahead) catch |err| switch (err) {
                    error.InvalidEscapeSequence => null,
                    else => {
                        if (err == error.Syntax and (lookahead.kind != .end or lookahead.start != 0)) self.current = lookahead;
                        return err;
                    },
                };
                if (object) |found| { dest.* = .{ .catalog_object = found }; return; }
            }
            if (self.tokens.dialect == .mysql and try self.takeRaw("replace")) {
                _ = try self.takeWord("INTO");
                var replacement = try self.insertTarget();
                if (replacement.source != .values or replacement.conflict != null or replacement.returning.targets.len != 0 or
                    replacement.overriding != .none or replacement.alias != null) return error.UnsupportedStatement;
                replacement.replace = true;
                dest.* = .{ .insert = replacement };
                return;
            }
            if (try self.takeWord("CREATE")) {
                if (self.mode == .standard) {
                    if (try self.schemaObject()) |object| { dest.* = object; return; }
                }
                if (self.mode == .standard and try self.takeWord("SEQUENCE")) { dest.* = .{ .create_sequence = try self.createSequence() }; return; }
                if (self.mode == .standard and try self.takeRaw("schema")) {
                    var out: Ast.CreateSchema = .{ .if_not_exists = try self.ifNotExists() };
                    // [name] [AUTHORIZATION role_spec] (ddl-dml, wave 4).
                    if (!self.rawWord("authorization")) out.name = try self.identifier() else out.named = false;
                    if (try self.takeRaw("authorization")) {
                        if (try self.takeRaw("current_user") or try self.takeRaw("current_role")) {
                            out.owner_special = 1;
                        } else if (try self.takeRaw("session_user")) {
                            out.owner_special = 2;
                        } else out.owner = try self.identifier();
                        // Without a name the schema is named after the role
                        // (CURRENT_ROLE / SESSION_USER: resolved when bound).
                        if (!out.named) if (out.owner) |owner| {
                            out.name = owner;
                        };
                    } else if (!out.named) return error.Syntax;
                    // Schema elements (ddl-alter, wave 5): CREATE TABLE /
                    // VIEW / INDEX / SEQUENCE / TRIGGER and GRANT, split and
                    // run by the engine. IF NOT EXISTS cannot have them (0A000).
                    if (self.current.kind != .end and !self.isSymbol(.semicolon)) {
                        if (!self.isWord("CREATE") and !self.rawWord("grant")) return error.Syntax;
                        const start = self.tokenStart();
                        var end = start;
                        while (self.current.kind != .end and !self.isSymbol(.semicolon)) {
                            end = self.current.end + self.current.suffix;
                            try self.advance();
                        }
                        out.elements = .{ .start = start, .len = end - start };
                    }
                    try self.finish();
                    dest.* = .{ .create_schema = out };
                    return;
                }
                dest.* = .{ .create_table = try self.create() };
                return;
            }
            if (try self.takeWord("DROP")) {
                if (self.mode == .standard and (self.rawWord("index") or self.rawWord("view") or self.rawWord("materialized"))) {
                    const index = try self.takeRaw("index");
                    const materialized = !index and try self.takeRaw("materialized");
                    if (!index and !try self.takeRaw("view")) return error.Syntax;
                    const concurrently = index and try self.takeRaw("concurrently");
                    var drop: Ast.Drop = .{ .if_exists = try self.ifExists(), .name = undefined, .concurrently = concurrently };
                    const reference = try self.qualifiedName();
                    drop.name = reference.name;
                    drop.schema = reference.schema;
                    if (self.isSymbol(.comma)) return error.UnsupportedStatement;
                    drop.cascade = try self.dropBehavior();
                    try self.finish();
                    if (index) { dest.* = .{ .drop_index = drop }; return; }
                    dest.* = .{ .drop_view = .{ .drop = drop, .materialized = materialized } };
                    return;
                }
                if (self.mode == .standard and try self.takeRaw("schema")) {
                    var out: Ast.DropSchema = .{ .if_exists = try self.ifExists() };
                    out.name = try self.identifier();
                    if (try self.takeRaw("cascade")) out.cascade = true else _ = try self.takeRaw("restrict");
                    try self.finish();
                    dest.* = .{ .drop_schema = out };
                    return;
                }
                const sequence_kind = self.mode == .standard and try self.takeWord("SEQUENCE");
                if (!sequence_kind) try self.expectWord("TABLE");
                const conditional = self.mode == .standard and self.rawWord("if") and (try self.peek()).isWord("EXISTS");
                if (conditional) try self.advance();
                if (conditional) try self.expectWord("EXISTS");
                var drop: Ast.Drop = .{ .name = try self.identifier(), .if_exists = conditional };
                if (self.mode == .standard and try self.takeSymbol(.dot)) {
                    drop.schema = drop.name;
                    drop.name = try self.identifier();
                }
                if (self.mode == .standard) drop.cascade = try self.dropBehavior();
                try self.finish();
                dest.* = if (sequence_kind) .{ .drop_sequence = drop } else .{ .drop_table = drop };
                return;
            }
            if (try self.takeWord("INSERT")) { dest.* = .{ .insert = try self.insert() }; return; }
            if (self.isWord("SELECT") or (self.mode == .standard and (self.isWord("WITH") or self.isWord("VALUES") or self.isWord("TABLE")))) return self.topQueryInto(dest);
            // `(SELECT ... ORDER BY ...) UNION ...`: a parenthesized query
            // expression as the statement (F855, B11 wave 5).
            if (self.mode == .standard and self.isSymbol(.lparen) and try self.parenthesizedQuery(false)) return self.topQueryInto(dest);
            if (try self.takeWord("UPDATE")) { dest.* = .{ .update = try self.update() }; return; }
            if (try self.takeWord("DELETE")) { dest.* = .{ .delete = try self.delete() }; return; }
            if (self.mode == .standard and self.rawWord("copy")) {
                try self.advance();
                dest.* = .{ .copy = try self.copyStatement() };
                return;
            }
            if (self.mode == .standard and self.rawWord("refresh")) {
                try self.advance();
                if (!try self.takeRaw("materialized") or !try self.takeRaw("view")) return error.Syntax;
                const concurrently = try self.takeRaw("concurrently");
                const name = try self.qualifiedName();
                const with_data = try self.withData();
                try self.finish();
                // "CONCURRENTLY and WITH NO DATA options cannot be used
                // together" (42601) is bindRefresh's.
                dest.* = .{ .refresh_view = .{ .name = name, .with_data = with_data, .concurrently = concurrently } };
                return;
            }
            if (self.mode == .standard and self.rawWord("merge")) {
                try self.advance();
                dest.* = .{ .merge = try self.merge() };
                return;
            }
            if (self.mode == .standard and self.isWord("SET") and wordIs(self.source, try self.peek(), "constraints")) {
                try self.advance();
                try self.advance();
                var out: Ast.SetConstraints = .{};
                if (try self.takeWord("ALL")) {
                    out.all = true;
                } else while (true) {
                    if (out.count == out.names.len) return self.overList("constraint names in one SET CONSTRAINTS", out.names.len, error.TableCapacity);
                    const named = try self.qualifiedName();
                    out.names[out.count] = named.name;
                    out.schemas[out.count] = named.schema;
                    out.count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
                if (try self.takeRaw("deferred")) {
                    out.deferred = true;
                } else if (!try self.takeRaw("immediate")) return error.Syntax;
                try self.finish();
                dest.* = .{ .set_constraints = out };
                return;
            }
            if (self.mode == .standard and self.rawWord("truncate")) {
                try self.advance();
                dest.* = .{ .truncate = try self.truncateStatement() };
                return;
            }
            if (self.mode == .standard and self.rawWord("alter")) {
                try self.advance();
                if (try self.takeWord("TABLE")) { dest.* = .{ .alter_table = try self.alterTable() }; return; }
                // ALTER FOREIGN TABLE takes ALTER TABLE's forms.
                if (self.rawWord("foreign") and (try self.peek()).isWord("TABLE")) {
                    if (self.tokens.dialect != .postgres) return error.UnsupportedStatement;
                    try self.advance();
                    try self.advance();
                    dest.* = .{ .alter_table = try self.alterTable() };
                    dest.alter_table.foreign = true;
                    return;
                }
                if (try self.takeRaw("view")) { dest.* = .{ .alter_table = try self.alterView() }; return; }
                // ALTER MATERIALIZED VIEW: the forms ALTER VIEW shares.
                if (self.rawWord("materialized") and wordIs(self.source, try self.peek(), "view")) {
                    try self.advance();
                    try self.advance();
                    // Its other forms (SET TABLESPACE, ALL IN TABLESPACE,
                    // ...) stay outside the subset.
                    var out = self.alterView() catch |err| return if (err == error.Syntax) error.UnsupportedStatement else err;
                    out.view = false;
                    out.materialized = true;
                    dest.* = .{ .alter_table = out };
                    return;
                }
                // ALTER INDEX [IF EXISTS] name RENAME TO new (RenameRelation:
                // any relation kind renames).
                if (self.rawWord("index") and !wordIs(self.source, try self.peek(), "all")) {
                    try self.advance();
                    var out: Ast.AlterTable = .{ .if_exists = try self.ifExists(), .index = true };
                    out.table = try self.qualifiedName();
                    // ALTER INDEX name ATTACH PARTITION index (round 7).
                    if (try self.takeRaw("attach")) {
                        if (!try self.takeRaw("partition")) return error.Syntax;
                        const child = try self.qualifiedName();
                        try self.pushAction(&out, .{ .attach_partition = .{ .table = child } });
                        try self.finish();
                        dest.* = .{ .alter_table = out };
                        return;
                    }
                    // ALTER INDEX name ALTER [COLUMN] Iconst SET STATISTICS n
                    // (gram.y); the binder checks the number and the column.
                    if (self.tokens.dialect == .postgres and self.rawWord("alter")) {
                        try self.advance();
                        _ = try self.takeRaw("column");
                        // ALTER [COLUMN] ColId SET / RESET (reloptions): the
                        // binder refuses it for an index (ATSimplePermissions).
                        if (self.current.kind != .integer) {
                            const name = try self.identifier();
                            const reset = try self.takeRaw("reset");
                            if (!reset) {
                                try self.expectWord("SET");
                                if (!self.isSymbol(.lparen)) return error.UnsupportedStatement;
                            }
                            const first = out.option_count;
                            try self.relOptionList(&out.options, &out.option_count, !reset);
                            try self.pushAction(&out, .{ .column_settings = .{ .column = name, .reset = reset, .first = first, .count = out.option_count - first } });
                            try self.finish();
                            dest.* = .{ .alter_table = out };
                            return;
                        }
                        const number: ast.Ident = .{ .span = .{ .start = self.current.start, .len = self.current.len }, .len = self.current.len };
                        try self.advance();
                        try self.expectWord("SET");
                        if (!try self.takeRaw("statistics")) return error.Syntax;
                        const value: i64 = if (try self.takeWord("DEFAULT")) -1 else try self.signedInteger();
                        try self.pushAction(&out, .{ .column_option = .{ .column = number, .option = .index_statistics, .value = value } });
                        try self.finish();
                        dest.* = .{ .alter_table = out };
                        return;
                    }
                    // ALTER INDEX name SET / RESET (storage parameters).
                    if (self.tokens.dialect == .postgres and (self.isWord("SET") or self.rawWord("reset"))) {
                        const reset = self.rawWord("reset");
                        try self.advance();
                        if (!self.isSymbol(.lparen)) return error.UnsupportedStatement;
                        try self.relOptionList(&out.options, &out.option_count, !reset);
                        try self.pushAction(&out, .{ .table_options = .{ .reset = reset, .first = 0, .count = out.option_count } });
                        try self.finish();
                        dest.* = .{ .alter_table = out };
                        return;
                    }
                    if (!try self.takeRaw("rename")) return error.UnsupportedStatement;
                    try self.expectWord("TO");
                    try self.pushAction(&out, .{ .rename_table = try self.identifier() });
                    try self.finish();
                    dest.* = .{ .alter_table = out };
                    return;
                }
                if (try self.takeWord("SEQUENCE")) {
                    var out: Ast.AlterSequence = .{ .if_exists = try self.ifExists() };
                    out.name = try self.qualifiedName();
                    // ALTER SEQUENCE name RENAME TO name (RenameStmt, gram.y).
                    if (self.tokens.dialect == .postgres and try self.takeRaw("rename")) {
                        try self.expectWord("TO");
                        out.rename = try self.identifier();
                        try self.finish();
                        dest.* = .{ .alter_sequence = out };
                        return;
                    }
                    // ALTER SEQUENCE name SET LOGGED | UNLOGGED (gram.y's
                    // AlterTableStmt on a sequence: AT_SetLogged).
                    if (self.tokens.dialect == .postgres and self.isWord("SET")) {
                        const next = try self.peek();
                        const unlogged = wordIs(self.source, next, "unlogged");
                        if (unlogged or wordIs(self.source, next, "logged")) {
                            try self.advance();
                            try self.advance();
                            out.persistence = if (unlogged) 'u' else 'p';
                            try self.finish();
                            dest.* = .{ .alter_sequence = out };
                            return;
                        }
                    }
                    try self.sequenceOptions(&out.options, &out.owned_by);
                    if (self.current.kind != .end and !self.isSymbol(.semicolon)) return error.UnsupportedStatement;
                    try self.finish();
                    dest.* = .{ .alter_sequence = out };
                    return;
                }
                return error.UnsupportedStatement;
            }
            if (self.mode == .legacy_alpha) {
                if (try self.takeWord("BEGIN")) return self.legacyControlInto(.{ .begin = .{} }, dest);
                if (try self.takeWord("COMMIT")) return self.legacyControlInto(.commit, dest);
                if (try self.takeWord("ROLLBACK")) return self.legacyControlInto(.rollback, dest);
                return error.UnsupportedStatement;
            }
            if (self.tokens.dialect == .postgres and self.rawWord("prepare") and (try self.peek()).isWord("TRANSACTION")) {
                try self.advance();
                dest.* = .{ .control = try self.preparedTransaction(.prepare) };
                return;
            }
            if (self.mode == .standard) {
                if (try self.sessionCommand()) |command| { dest.* = .{ .session = command }; return; }
            }
            // A word that starts no PostgreSQL statement is a syntax error
            // (42601), not an unsupported command (ddl-dml, wave 4).
            if (self.mode == .standard and self.tokens.dialect == .postgres and !self.statementKeyword()) return error.Syntax;
            dest.* = .{ .control = try self.controlStatement() };
        }

        /// The first token can start a statement of PostgreSQL's grammar
        /// (gram.y stmt).
        fn statementKeyword(self: *const Self) bool {
            if (self.current.kind == .end) return true;
            if (self.current.kind == .symbol) return self.current.symbol == .lparen;
            if (self.current.kind != .word) return false;
            const words = [_][]const u8{ "abort", "alter", "analyze", "analyse", "begin", "call", "checkpoint", "close", "cluster", "comment", "commit", "copy", "create", "deallocate", "declare", "delete", "discard", "do", "drop", "end", "execute", "explain", "fetch", "grant", "import", "insert", "listen", "load", "lock", "merge", "move", "notify", "prepare", "reassign", "refresh", "reindex", "release", "reset", "revoke", "rollback", "savepoint", "security", "select", "set", "show", "start", "table", "truncate", "unlisten", "update", "vacuum", "values", "with" };
            inline for (words) |word| if (self.rawWord(word)) return true;
            return false;
        }

        /// `[CASCADE | RESTRICT]`: true for CASCADE.
        fn dropBehavior(self: *Self) Error!bool {
            if (try self.takeRaw("cascade")) return true;
            _ = try self.takeRaw("restrict");
            return false;
        }

        /// `[WITH [NO] DATA]`: false for WITH NO DATA.
        fn withData(self: *Self) Error!bool {
            if (!self.isWord("WITH")) return true;
            const next = try self.peek();
            if (!next.isWord("NO") and !wordIs(self.source, next, "data")) return true;
            try self.advance();
            const no = try self.takeWord("NO");
            if (!try self.takeRaw("data")) return error.Syntax;
            return !no;
        }

        /// CREATE [OR REPLACE] [UNIQUE] INDEX | [TEMP] [MATERIALIZED] VIEW |
        /// TEMP TABLE | TEMP SEQUENCE; null for the other CREATE forms
        /// (nothing consumed except an UNLOGGED prefix). TEMP is
        /// [LOCAL | GLOBAL] TEMP | TEMPORARY (B11 wave 5, F531).
        fn schemaObject(self: *Self) Error!?Ast.Statement {
            if (try self.takeWord("OR")) {
                if (!try self.takeRaw("replace")) return error.Syntax;
                // Routine CREATE OR REPLACE is handled by catalog_objects.
                // Do not accept OR REPLACE for unrelated schema objects.
                const temporary = try self.temporaryPrefix();
                const recursive = try self.takeWord("RECURSIVE");
                if (!try self.takeRaw("view")) return if (temporary != .none or recursive) error.Syntax else error.UnsupportedStatement;
                var view = if (recursive) try self.recursiveView() else try self.createView(false);
                view.replace = true;
                view.temporary = temporary != .none;
                return .{ .create_view = view };
            }
            if (try self.takeRaw("unique")) {
                if (!try self.takeRaw("index")) return error.Syntax;
                return .{ .create_index = try self.createIndex(true) };
            }
            if (try self.takeRaw("index")) return .{ .create_index = try self.createIndex(false) };
            if (self.tokens.dialect == .postgres and try self.takeRaw("foreign")) return .{ .create_table = try self.createIn(true) };
            const prefix = try self.temporaryPrefix();
            const temporary = prefix != .none;
            if (!temporary) self.unlogged_prefix = try self.takeRaw("unlogged");
            if (try self.takeRaw("materialized")) {
                if (temporary or !try self.takeRaw("view")) return error.Syntax;
                return .{ .create_view = try self.createView(true) };
            }
            if (try self.takeRaw("view")) {
                var view = try self.createView(false);
                view.temporary = temporary;
                return .{ .create_view = view };
            }
            if (self.isWord("RECURSIVE") and wordIs(self.source, try self.peek(), "view")) {
                try self.advance();
                try self.advance();
                var view = try self.recursiveView();
                view.temporary = temporary;
                return .{ .create_view = view };
            }
            if (temporary and try self.takeWord("SEQUENCE")) {
                var sequence_definition = try self.createSequence();
                sequence_definition.temporary = true;
                return .{ .create_sequence = sequence_definition };
            }
            if (temporary) {
                var out = try self.create();
                out.temporary = true;
                out.global_temp = prefix == .global;
                return .{ .create_table = out };
            }
            return null;
        }

        const TemporaryPrefix = enum { none, local, global };

        /// [LOCAL | GLOBAL] {TEMP | TEMPORARY} (PostgreSQL's OptTemp).
        fn temporaryPrefix(self: *Self) Error!TemporaryPrefix {
            var prefix: TemporaryPrefix = .local;
            if (try self.takeRaw("global")) prefix = .global else if (!try self.takeRaw("local")) {
                if (try self.takeRaw("temp") or try self.takeRaw("temporary")) return .local;
                return .none;
            }
            if (!try self.takeRaw("temp") and !try self.takeRaw("temporary")) return error.Syntax;
            return prefix;
        }

        /// ON COMMIT {PRESERVE ROWS | DELETE ROWS | DROP} (F531); null
        /// without the clause.
        fn onCommit(self: *Self) Error!?Ast.OnCommit {
            if (!self.rawWord("on")) return null;
            if (!wordIs(self.source, try self.peek(), "commit")) return null;
            try self.advance();
            try self.advance();
            if (try self.takeRaw("preserve")) {
                if (!try self.takeRaw("rows")) return error.Syntax;
                return .preserve_rows;
            }
            if (try self.takeRaw("delete")) {
                if (!try self.takeRaw("rows")) return error.Syntax;
                return .delete_rows;
            }
            if (try self.takeRaw("drop")) return .drop;
            return error.Syntax;
        }

        fn createIndex(self: *Self, unique: bool) Error!Ast.CreateIndex {
            var out: Ast.CreateIndex = .{ .unique = unique };
            out.concurrently = try self.takeRaw("concurrently");
            out.if_not_exists = try self.ifNotExists();
            if (!self.isWord("ON")) out.name = try self.identifier();
            if (out.if_not_exists and out.name == null) return error.Syntax;
            try self.expectWord("ON");
            out.only = try self.takeWord("ONLY");
            out.table = try self.qualifiedName();
            if (try self.takeWord("USING")) {
                // btree (the default), hash, and the catalog-only gin,
                // gist, brin and spgist (B11 wave 7); unknown ones 42704.
                const ident = try self.identifier();
                var buffer: [64]u8 = undefined;
                const method = identText(self.source, ident, &buffer) orelse return error.UndefinedObject;
                if (types.same(method, "hash")) {
                    out.hash = true;
                } else if (types.same(method, "rtree")) {
                    out.method = @intFromEnum(index_catalog.Method.gist);
                    out.rtree = true;
                } else if (index_catalog.methodByName(method)) |known| {
                    out.method = @intFromEnum(known);
                } else return error.UndefinedObject;
            }
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.elements.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                var element: Ast.IndexElement = .{};
                const open_at = self.tokenStart();
                if (try self.takeSymbol(.lparen)) {
                    const start = self.tokenStart();
                    element.node = try self.expression();
                    element.expression = try self.storedSpan(start);
                    try self.expectSymbol(.rparen);
                    // `(expr) COLLATE name` (B11 wave 6): an expression
                    // element whose stored text keeps the clause.
                    if (self.mode == .standard and self.rawWord("collate")) {
                        try self.advance();
                        _ = try self.collationName();
                        element.expression = try self.storedSpan(open_at);
                    }
                } else if ((self.current.kind == .word or self.current.kind == .quoted_word) and (try self.peek()).kind == .symbol and
                    ((try self.peek()).symbol == .lparen or (try self.peek()).symbol == .dot))
                {
                    // index_elem's func_expr_windowless: `lower(t)` and
                    // `s.f(t)` need no extra parentheses (B11 wave 5).
                    const start = self.tokenStart();
                    const qualified = (try self.peek()).symbol == .dot;
                    element.node = try self.expression();
                    if (qualified and self.pool.nodes[element.node].kind != .function) return error.Syntax;
                    element.expression = try self.storedSpan(start);
                } else {
                    element.column = try self.identifier();
                    // `column COLLATE name` (B11 wave 6): stored as the
                    // expression `column COLLATE name` (definitions keep no
                    // per-key collation); COLLATE "default" is the column.
                    if (self.mode == .standard and self.rawWord("collate")) {
                        try self.advance();
                        const value = try self.collationName();
                        if (value.state != .explicit or value.value != collation_module.default_oid) {
                            element.column = null;
                            element.expression = try self.storedSpan(open_at);
                        }
                    }
                }
                // An operator class name (B11 wave 7): `[schema.]name`;
                // opclass parameters are 0A000, except under btree and
                // hash, whose classes take none (22023 at bind time,
                // index_opclass_options, after the class resolves).
                if (!self.isSymbol(.comma) and !self.isSymbol(.rparen) and !self.isWord("ASC") and !self.isWord("DESC") and !self.isWord("NULLS")) {
                    var name = try self.identifier();
                    if (try self.takeSymbol(.dot)) name = try self.identifier();
                    element.opclass = name;
                    if (self.isSymbol(.lparen)) {
                        // tsvector_ops and gist_trgm_ops take siglen (the
                        // binder validates it, round 16); other classes'
                        // options are 0A000.
                        if (out.method != 0 and !name.quoted and !std.ascii.eqlIgnoreCase(name.span.slice(self.source), "tsvector_ops") and
                            !std.ascii.eqlIgnoreCase(name.span.slice(self.source), "gist_trgm_ops")) return error.UnsupportedStatement;
                        try self.advance();
                        var depth: usize = 1;
                        while (true) {
                            if (self.current.kind == .end) return error.Syntax;
                            if (self.isSymbol(.lparen)) depth += 1;
                            if (self.isSymbol(.rparen)) {
                                depth -= 1;
                                if (depth == 0) break;
                            }
                            try self.advance();
                        }
                        try self.advance();
                        element.opclass_options = true;
                    }
                }
                if (try self.takeWord("DESC")) element.descending = true else _ = try self.takeWord("ASC");
                if (try self.takeWord("NULLS")) {
                    if (try self.takeWord("FIRST")) element.nulls_first = true else {
                        try self.expectWord("LAST");
                        element.nulls_first = false;
                    }
                }
                try self.pool.pushIndexElement(&out.elements, element);
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            if (try self.takeRaw("include")) {
                try self.expectSymbol(.lparen);
                while (true) {
                    if (out.includes.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    try self.pool.pushName(&out.includes, try self.identifier(), 0);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            }
            out.nulls_not_distinct = try self.nullsDistinct();
            if (self.isWord("WITH")) {
                const next = try self.peek();
                if (next.kind == .symbol and next.symbol == .lparen) {
                    try self.advance();
                    try self.relOptionList(&out.options, &out.option_count, true);
                }
            }
            if (try self.takeWord("WHERE")) {
                const start = self.tokenStart();
                out.predicate_node = try self.expression();
                out.predicate = try self.storedSpan(start);
            }
            try self.finish();
            return out;
        }

        fn createView(self: *Self, materialized: bool) Error!Ast.CreateView {
            var out: Ast.CreateView = .{ .materialized = materialized };
            if (materialized) out.if_not_exists = try self.ifNotExists();
            out.name = try self.qualifiedName();
            if (try self.takeSymbol(.lparen)) {
                while (true) {
                    if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    try self.pool.pushName(&out.columns, try self.identifier(), 0);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            }
            // create_mv_target's table_access_method_clause.
            if (materialized and try self.takeWord("USING")) out.access_method = try self.identifier();
            // WITH (check_option = local | cascaded) (B11 wave 5),
            // security_barrier and security_invoker (B11 wave 6).
            if (!materialized and try self.takeWord("WITH")) {
                out.view_options = try self.viewOptions(false);
                if (out.view_options.set & 1 != 0) out.check_option = out.view_options.check_option;
            }
            try self.expectWord("AS");
            // Any SelectStmt: SELECT, WITH, VALUES, TABLE or a parenthesized query.
            if (!self.queryWord() and !self.isSymbol(.lparen)) return error.UnsupportedStatement;
            const start = self.tokenStart();
            self.into_context = .view;
            out.query = try self.query();
            self.into_context = .none;
            out.text = try self.storedSpan(start);
            if (materialized) out.with_data = try self.withData();
            // WITH [CASCADED | LOCAL] CHECK OPTION (F311-04, F751).
            if (!materialized and try self.takeWord("WITH")) {
                out.check_option = 2;
                if (try self.takeRaw("local")) out.check_option = 1 else _ = try self.takeRaw("cascaded");
                if (!try self.takeRaw("check") or !try self.takeRaw("option")) return error.Syntax;
            }
            try self.finish();
            return out;
        }

        /// CREATE [TEMP] RECURSIVE VIEW name (columns) AS query: gram.y's
        /// makeRecursiveViewSelect, WITH RECURSIVE name (columns) AS
        /// (query) SELECT columns FROM name. A column list is required.
        fn recursiveView(self: *Self) Error!Ast.CreateView {
            var out: Ast.CreateView = .{ .recursive = true };
            out.name = try self.qualifiedName();
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                try self.pool.pushName(&out.columns, try self.identifier(), 0);
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            if (try self.takeWord("WITH")) {
                out.view_options = try self.viewOptions(false);
                if (out.view_options.set & 1 != 0) out.check_option = out.view_options.check_option;
            }
            try self.expectWord("AS");
            if (!self.queryWord() and !self.isSymbol(.lparen)) return error.UnsupportedStatement;
            const start = self.tokenStart();
            const body = try self.query();
            out.text = try self.storedSpan(start);
            if (try self.takeWord("WITH")) {
                out.check_option = 2;
                if (try self.takeRaw("local")) out.check_option = 1 else _ = try self.takeRaw("cascaded");
                if (!try self.takeRaw("check") or !try self.takeRaw("option")) return error.Syntax;
            }
            try self.finish();
            self.pool.complex = true;
            const cte: Ast.Cte = .{ .name = out.name.name, .columns = out.columns, .query = body };
            const slot = try self.pool.newCte(&cte);
            const outer = try self.pool.newQuery();
            const block = &self.pool.queries[outer];
            block.ctes = try self.pool.cteRun(&.{slot});
            block.cte_count = 1;
            block.recursive = true;
            for (self.pool.namesOf(out.columns)) |column| {
                const node = try self.pool.add(.{ .kind = .column, .name = column });
                try self.pool.pushTarget(block, .{ .expr = node });
            }
            block.count = block.targets.len;
            block.items[0] = .{ .name = out.name.name };
            block.item_count = 1;
            block.from = .{ .name = out.name.name };
            out.query = outer;
            return out;
        }

        /// A check_option reloption value: local or cascaded, quoted or not
        /// (22023 otherwise, PostgreSQL's invalid value for the option).
        fn checkOptionValue(self: *Self) Error!u8 {
            const token = self.current;
            var buffer: [16]u8 = undefined;
            const text: []const u8 = switch (token.kind) {
                .string => blk: {
                    if (token.len > buffer.len) return error.InvalidParameterValue;
                    lexer.decodeQuoted(self.source, token.quoted(), &buffer);
                    break :blk buffer[0..token.len];
                },
                .word, .quoted_word => token.raw(self.source),
                else => return error.Syntax,
            };
            try self.advance();
            if (types.keyword(text, "local")) return 1;
            if (types.keyword(text, "cascaded")) return 2;
            return error.InvalidParameterValue;
        }

        /// A query block of a stored view text inside `source` from `start`
        /// (statement source plus appended view texts): spans stay absolute.
        pub fn parseQueryAt(source: []const u8, start: usize, end: usize, pool: *Ast.Pool) Error!u16 {
            var self = Self{ .tokens = .{ .source = source[0..end], .position = start, .text_limit = @max(config.text_bytes, source.len) }, .pool = pool, .source = source[0..end], .mode = .standard };
            try self.advance();
            const complex = pool.complex;
            const id = try self.query();
            if (self.current.kind != .end) return error.Syntax;
            pool.complex = complex;
            return id;
        }

        /// MERGE INTO target [[AS] alias] USING source [[AS] alias] ON cond
        /// WHEN MATCHED [AND cond] THEN UPDATE SET ... | DELETE | DO NOTHING
        /// WHEN NOT MATCHED [BY TARGET] [AND cond] THEN INSERT [(cols)]
        /// VALUES (...) | DEFAULT VALUES | DO NOTHING
        /// WHEN NOT MATCHED BY SOURCE [AND cond] THEN UPDATE | DELETE | DO NOTHING.
        fn merge(self: *Self) Error!Ast.Merge {
            try self.expectWord("INTO");
            const only = try self.takeWord("ONLY");
            var out: Ast.Merge = .{ .table = try self.qualifiedName(), .only = only };
            out.table.alias = try self.targetAlias();
            try self.expectWord("USING");
            const block = try self.pool.newQuery();
            try self.fromItem(&self.pool.queries[block], .first);
            // USING a joined table (the MERGE's own ON follows it).
            var joined = false;
            while (try self.joinClause(&self.pool.queries[block])) joined = true;
            if (joined) self.pool.complex = true;
            const q = &self.pool.queries[block];
            if (q.items[0].query == none and !joined) q.from = .{ .schema = q.items[0].schema, .name = q.items[0].name, .alias = q.items[0].alias };
            try self.pool.pushTarget(q, .{ .star = true });
            out.source = block;
            try self.expectWord("ON");
            out.on = try self.expression();
            var whens: [Ast.merge_clauses]Ast.MergeWhen = undefined;
            var when_count: usize = 0;
            while (try self.takeWord("WHEN")) {
                var when: Ast.MergeWhen = .{};
                if (try self.takeWord("NOT")) {
                    when.matched = false;
                    if (!try self.takeRaw("matched")) return error.Syntax;
                    if (try self.takeWord("BY")) {
                        if (try self.takeRaw("source")) {
                            when.by_source = true;
                            when.matched = true;
                        } else if (!try self.takeRaw("target")) return error.Syntax;
                    }
                } else if (!try self.takeRaw("matched")) return error.Syntax;
                if (try self.takeWord("AND")) when.condition = try self.expression();
                try self.expectWord("THEN");
                if (try self.takeWord("DO")) {
                    try self.expectWord("NOTHING");
                    when.action = .nothing;
                } else if (when.matched) {
                    if (try self.takeWord("UPDATE")) {
                        try self.expectWord("SET");
                        when.action = .update;
                        while (true) {
                            try self.setItem(&when.assignments);
                            if (!try self.takeSymbol(.comma)) break;
                        }
                    } else if (try self.takeWord("DELETE")) {
                        when.action = .delete;
                    } else return error.Syntax;
                } else {
                    try self.expectWord("INSERT");
                    when.action = .insert;
                    if (try self.takeSymbol(.lparen)) {
                        while (true) {
                            if (when.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                            const name = try self.identifier();
                            try self.pool.pushName(&when.columns, name, 0);
                            try self.targetSteps(&when.indirection, name, when.columns.len - 1);
                            if (!try self.takeSymbol(.comma)) break;
                        }
                        try self.expectSymbol(.rparen);
                    }
                    if (try self.takeWord("OVERRIDING")) {
                        if (try self.takeWord("SYSTEM")) when.overriding = .system else {
                            try self.expectWord("USER");
                            when.overriding = .user;
                        }
                        try self.expectWord("VALUE");
                    }
                    if (try self.takeWord("DEFAULT")) {
                        try self.expectWord("VALUES");
                    } else {
                        try self.expectWord("VALUES");
                        try self.expectSymbol(.lparen);
                        const row = try self.pool.add(.{ .kind = .values_row });
                        var last: u16 = none;
                        var items: usize = 0;
                        while (true) {
                            if (items == config.columns) return error.Syntax;
                            const item = try self.valueItem();
                            if (last == none) self.pool.nodes[row].b = item else self.pool.nodes[last].next = item;
                            last = item;
                            items += 1;
                            if (!try self.takeSymbol(.comma)) break;
                        }
                        try self.expectSymbol(.rparen);
                        self.pool.nodes[row].integer = @intCast(items);
                        when.values = row;
                    }
                }
                if (when_count == whens.len) return self.pool.mergeFull();
                whens[when_count] = when;
                when_count += 1;
            }
            if (when_count == 0) return error.Syntax;
            out.whens = try self.pool.keepMergeWhens(whens[0..when_count]);
            try self.returningClause(&out.returning);
            try self.finish();
            return out;
        }

        /// `name` or `schema.name`.
        fn qualifiedName(self: *Self) Error!Ast.TableRef {
            var out: Ast.TableRef = .{ .name = try self.identifier() };
            if (try self.takeSymbol(.dot)) {
                out.schema = out.name;
                out.name = try self.identifier();
                try self.catalogTail(&out.schema, &out.name);
            }
            return out;
        }

        /// `catalog.schema.name` (F651, B11 wave 5): after `schema.name`, a
        /// third part shifts the names. The catalog is recorded and checked
        /// against the session's database before binding (another one is
        /// 0A000, PostgreSQL's cross-database reference).
        fn catalogTail(self: *Self, schema: *?ast.Ident, name: *ast.Ident) Error!void {
            if (self.mode != .standard or !self.isSymbol(.dot)) return;
            try self.advance();
            try self.pool.addCatalog(schema.*.?);
            schema.* = name.*;
            name.* = try self.identifier();
        }

        fn ifExists(self: *Self) Error!bool {
            if (!self.rawWord("if") or !(try self.peek()).isWord("EXISTS")) return false;
            try self.advance();
            try self.advance();
            return true;
        }

        fn pushAlterConstraint(self: *Self, out: *Ast.AlterTable, constraint: Ast.ConstraintDef) Error!void {
            if (out.constraint_count == out.constraints.len) return self.over(.table_constraints, error.ColumnCapacity);
            out.constraints[out.constraint_count] = constraint;
            try self.pushAction(out, .{ .add_constraint = @intCast(out.constraint_count) });
            out.constraint_count += 1;
        }

        fn pushAction(self: *Self, out: *Ast.AlterTable, action: Ast.AlterAction) Error!void {
            if (out.actions.len == config.columns) return self.over(.columns, error.ColumnCapacity);
            try self.pool.pushAction(&out.actions, &action);
        }

        /// ALTER VIEW [IF EXISTS] name RENAME [COLUMN] a TO b | RENAME TO n |
        /// ALTER [COLUMN] c SET DEFAULT e | ALTER [COLUMN] c DROP DEFAULT |
        /// SET SCHEMA s | SET (option [= value], ...) | RESET (option, ...)
        /// (B11 wave 6). OWNER TO is a catalog-object statement.
        fn alterView(self: *Self) Error!Ast.AlterTable {
            var out: Ast.AlterTable = .{ .if_exists = try self.ifExists(), .view = true };
            out.table = try self.qualifiedName();
            if (try self.takeRaw("rename")) {
                if (try self.takeWord("TO")) {
                    try self.pushAction(&out, .{ .rename_table = try self.identifier() });
                } else {
                    _ = try self.takeRaw("column");
                    const from = try self.identifier();
                    try self.expectWord("TO");
                    try self.pushAction(&out, .{ .rename_column = .{ .from = from, .to = try self.identifier() } });
                }
            } else if (self.rawWord("alter")) {
                try self.advance();
                _ = try self.takeRaw("column");
                const name = try self.identifier();
                if (try self.takeWord("SET")) {
                    try self.expectWord("DEFAULT");
                    const start = self.tokenStart();
                    _ = try self.expression();
                    try self.pushAction(&out, .{ .set_default = .{ .column = name, .expression = try self.storedSpan(start) } });
                } else if (try self.takeWord("DROP")) {
                    try self.expectWord("DEFAULT");
                    try self.pushAction(&out, .{ .drop_default = name });
                } else return error.Syntax;
            } else if (try self.takeWord("SET")) {
                if (try self.takeRaw("schema")) {
                    try self.pushAction(&out, .{ .set_schema = try self.identifier() });
                } else if (self.tokens.dialect == .postgres and self.rawWord("access")) {
                    // alter_table_cmds: a list of its own actions.
                    while (true) {
                        try self.pushAction(&out, .{ .set_access_method = try self.setAccessMethod() });
                        if (!try self.takeSymbol(.comma)) break;
                        try self.expectWord("SET");
                    }
                } else try self.pushAction(&out, .{ .view_options = try self.viewOptions(false) });
            } else if (try self.takeRaw("reset")) {
                try self.pushAction(&out, .{ .view_options = try self.viewOptions(true) });
            } else return error.Syntax;
            try self.finish();
            return out;
        }

        /// ACCESS METHOD { name | DEFAULT } after SET (AT_SetAccessMethod;
        /// null: DEFAULT).
        fn setAccessMethod(self: *Self) Error!?ast.Ident {
            try self.advance();
            if (!try self.takeRaw("method")) return error.Syntax;
            if (try self.takeWord("DEFAULT")) return null;
            return try self.identifier();
        }

        /// `( name [= value] [, ...] )` of a view's options: check_option
        /// (local | cascaded), security_barrier, security_invoker (booleans;
        /// no value is true). An unknown name or a bad value is 22023.
        fn viewOptions(self: *Self, reset: bool) Error!Ast.ViewOptions {
            var out: Ast.ViewOptions = .{};
            try self.expectSymbol(.lparen);
            while (true) {
                const name_token = self.current;
                const which: u8 = if (try self.takeRaw("check_option")) 1 else if (try self.takeRaw("security_barrier")) 2 else if (try self.takeRaw("security_invoker")) 4 else blk: {
                    if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
                    break :blk 0;
                };
                if (which == 0) {
                    // "unrecognized parameter" (the binder words it); RESET
                    // validates only what remains (view_reloptions).
                    if (out.bad == 0 and !reset) {
                        out.bad = 1;
                        out.bad_name = .{ .start = name_token.start, .len = name_token.end - name_token.start };
                    }
                    try self.advance();
                    if (try self.takeSymbol(.eq)) try self.advance();
                    if (!try self.takeSymbol(.comma)) break;
                    continue;
                }
                if (which == 4 and out.set & 2 == 0) out.invoker_first = true;
                if (reset) {
                    out.reset |= which;
                } else {
                    out.set |= which;
                    out.reset &= ~which;
                    const given = try self.takeSymbol(.eq);
                    const value_token = self.current;
                    const value_span: ast.Span = .{ .start = value_token.start, .len = value_token.end - value_token.start };
                    if (which == 1) {
                        if (!given) return error.InvalidParameterValue;
                        out.check_option = self.checkOptionValue() catch |err| blk: {
                            if (err != error.InvalidParameterValue) return err;
                            if (out.bad == 0) {
                                out.bad = 3;
                                out.bad_option = which;
                                out.bad_value = value_span;
                            }
                            break :blk 0;
                        };
                    } else {
                        const value = if (given) self.booleanOptionValue() catch |err| blk: {
                            if (err != error.InvalidParameterValue) return err;
                            if (out.bad == 0) {
                                out.bad = 2;
                                out.bad_option = which;
                                out.bad_value = value_span;
                            }
                            break :blk false;
                        } else true;
                        if (which == 2) out.barrier = value else out.invoker = value;
                    }
                }
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            return out;
        }

        /// A boolean reloption value (PostgreSQL's parse_bool: true / false,
        /// on / off, yes / no, 1 / 0 and their prefixes; 22023 otherwise).
        fn booleanOptionValue(self: *Self) Error!bool {
            const token = self.current;
            var buffer: [16]u8 = undefined;
            const text: []const u8 = switch (token.kind) {
                .string => blk: {
                    if (token.len > buffer.len) return error.InvalidParameterValue;
                    lexer.decodeQuoted(self.source, token.quoted(), &buffer);
                    break :blk buffer[0..token.len];
                },
                .word, .quoted_word, .integer => token.raw(self.source),
                else => return error.Syntax,
            };
            try self.advance();
            inline for (.{ "true", "on", "yes", "1", "t", "y" }) |word| if (types.keyword(text, word)) return true;
            inline for (.{ "false", "off", "no", "0", "f", "n" }) |word| if (types.keyword(text, word)) return false;
            return error.InvalidParameterValue;
        }

        /// ALTER TABLE [IF EXISTS] [ONLY] name [*] followed by
        /// RENAME [COLUMN] a TO b | RENAME TO name, or a list of
        /// ADD [COLUMN] [IF NOT EXISTS] column | ADD table_constraint |
        /// DROP [COLUMN] [IF EXISTS] c | DROP CONSTRAINT [IF EXISTS] n
        /// [RESTRICT | CASCADE] | ALTER [COLUMN] c SET DEFAULT e | DROP
        /// DEFAULT | SET NOT NULL | DROP NOT NULL. Other forms are 0A000.
        fn alterTable(self: *Self) Error!Ast.AlterTable {
            var out: Ast.AlterTable = .{ .if_exists = try self.ifExists() };
            out.only = try self.takeWord("ONLY");
            out.table = try self.qualifiedName();
            self.table_ident = out.table.name;
            _ = try self.takeSymbol(.star);
            // ATTACH / DETACH PARTITION stand alone (gram.y partition_cmd).
            if (self.mode == .standard and try self.takeRaw("attach")) {
                if (!try self.takeRaw("partition")) return error.Syntax;
                const table = try self.qualifiedName();
                try self.partitionBound(&out.attach_bound);
                try self.pushAction(&out, .{ .attach_partition = .{ .table = table } });
                try self.finish();
                return out;
            }
            if (self.mode == .standard and try self.takeRaw("detach")) {
                if (!try self.takeRaw("partition")) return error.Syntax;
                const table = try self.qualifiedName();
                const concurrently = try self.takeRaw("concurrently");
                // FINALIZE completes an interrupted concurrent detach, which
                // never remains pending here: it detaches like a plain one.
                const finalize = !concurrently and try self.takeRaw("finalize");
                try self.pushAction(&out, .{ .detach_partition = .{ .table = table, .concurrently = concurrently, .finalize = finalize } });
                try self.finish();
                return out;
            }
            // SET SCHEMA (B11 wave 6: views; a table's is 0A000).
            if (self.mode == .standard and self.isWord("SET") and wordIs(self.source, try self.peek(), "schema")) {
                try self.advance();
                try self.advance();
                try self.pushAction(&out, .{ .set_schema = try self.identifier() });
                try self.finish();
                return out;
            }
            if (try self.takeRaw("rename")) {
                if (try self.takeWord("TO")) {
                    try self.pushAction(&out, .{ .rename_table = try self.identifier() });
                } else if (try self.takeWord("CONSTRAINT")) {
                    const from = try self.identifier();
                    try self.expectWord("TO");
                    try self.pushAction(&out, .{ .rename_constraint = .{ .from = from, .to = try self.identifier() } });
                } else {
                    _ = try self.takeRaw("column");
                    const from = try self.identifier();
                    try self.expectWord("TO");
                    try self.pushAction(&out, .{ .rename_column = .{ .from = from, .to = try self.identifier() } });
                }
                try self.finish();
                return out;
            }
            while (true) {
                if (try self.takeRaw("add")) {
                    if (try self.tableConstraint()) |constraint| {
                        if (constraint.not_null_column) |column| {
                            try self.pushAction(&out, .{ .add_not_null = .{ .name = constraint.name, .column = column, .no_inherit = constraint.no_inherit, .not_valid = constraint.not_valid } });
                        } else try self.pushAlterConstraint(&out, constraint);
                    } else {
                        _ = try self.takeRaw("column");
                        const conditional = try self.ifNotExists();
                        var constraints: [config.table_constraints]Ast.ConstraintDef = undefined;
                        var constraint_count: usize = 0;
                        var invalid = false;
                        var has_primary = false;
                        const column = try self.columnDef(false, &invalid, &has_primary, .{ .items = constraints[0..], .count = &constraint_count });
                        try self.pushAction(&out, .{ .add_column = .{ .column = column, .if_not_exists = conditional, .constraints = @intCast(constraint_count) } });
                        for (constraints[0..constraint_count]) |constraint| try self.pushAlterConstraint(&out, constraint);
                    }
                } else if (self.mode == .standard and self.rawWord("alter") and (try self.peek()).isWord("CONSTRAINT")) {
                    try self.advance();
                    try self.advance();
                    const constraint = try self.identifier();
                    // gram.y's ConstraintAttributeSpec: [NOT] DEFERRABLE,
                    // INITIALLY {DEFERRED | IMMEDIATE}, [NOT] ENFORCED and
                    // [NO] INHERIT in any order (processCASbits' checks).
                    var deferral: Ast.AlterAction = .{ .alter_deferrable = .{ .name = constraint } };
                    const timing = &deferral.alter_deferrable;
                    var enforced: ?bool = null;
                    var inherit: ?bool = null;
                    while (true) {
                        const at = self.here();
                        if (try self.takeRaw("deferrable")) {
                            if (timing.deferrable == 1) return self.syntaxMessage(at, "conflicting constraint properties", .{});
                            timing.deferrable = 2;
                        } else if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "deferrable")) {
                            try self.advance();
                            try self.advance();
                            if (timing.deferrable == 2) return self.syntaxMessage(at, "conflicting constraint properties", .{});
                            if (timing.deferred == 2) return self.syntaxMessage(at, "constraint declared INITIALLY DEFERRED must be DEFERRABLE", .{});
                            timing.deferrable = 1;
                        } else if (try self.takeRaw("initially")) {
                            const deferred: u8 = if (try self.takeRaw("deferred")) 2 else if (try self.takeRaw("immediate")) 1 else return error.Syntax;
                            if (timing.deferred != 0 and timing.deferred != deferred) return self.syntaxMessage(at, "conflicting constraint properties", .{});
                            if (deferred == 2 and timing.deferrable == 1) return self.syntaxMessage(at, "constraint declared INITIALLY DEFERRED must be DEFERRABLE", .{});
                            timing.deferred = deferred;
                        } else if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "enforced")) {
                            try self.advance();
                            try self.advance();
                            if (enforced == true) return self.syntaxMessage(at, "conflicting constraint properties", .{});
                            enforced = false;
                        } else if (try self.takeRaw("enforced")) {
                            if (enforced == false) return self.syntaxMessage(at, "conflicting constraint properties", .{});
                            enforced = true;
                        } else if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "valid")) {
                            return self.syntaxMessage(at, "constraints cannot be altered to be NOT VALID", .{});
                        } else if (try self.takeRaw("inherit")) {
                            inherit = true;
                        } else if (self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit")) {
                            try self.advance();
                            try self.advance();
                            inherit = false;
                        } else break;
                    }
                    if (timing.deferrable == 0 and timing.deferred == 0 and enforced == null and inherit == null) return error.Syntax;
                    if (enforced) |value| try self.pushAction(&out, .{ .alter_enforced = .{ .name = constraint, .enforced = value } });
                    if (timing.deferrable != 0 or timing.deferred != 0) try self.pushAction(&out, deferral);
                    if (inherit) |value| try self.pushAction(&out, .{ .alter_inherit = .{ .name = constraint, .inherit = value } });
                } else if (self.mode == .standard and try self.takeRaw("inherit")) {
                    try self.pushAction(&out, .{ .inherit = try self.qualifiedName() });
                } else if (self.mode == .standard and self.tokens.dialect == .postgres and try self.takeRaw("of")) {
                    try self.pushAction(&out, .{ .of_type = try self.qualifiedName() });
                } else if (self.mode == .standard and self.tokens.dialect == .postgres and self.isWord("NOT") and wordIs(self.source, try self.peek(), "of")) {
                    try self.advance();
                    try self.advance();
                    try self.pushAction(&out, .{ .not_of = {} });
                } else if (self.mode == .standard and self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit")) {
                    try self.advance();
                    try self.advance();
                    try self.pushAction(&out, .{ .no_inherit = try self.qualifiedName() });
                } else if (self.mode == .standard and self.isWord("SET")) {
                    // SET LOGGED | UNLOGGED | (options) | WITHOUT CLUSTER |
                    // WITHOUT OIDS (tableddl lane).
                    try self.advance();
                    if (try self.takeRaw("logged")) {
                        try self.pushAction(&out, .{ .set_persistence = false });
                    } else if (try self.takeRaw("unlogged")) {
                        try self.pushAction(&out, .{ .set_persistence = true });
                    } else if (self.tokens.dialect == .postgres and self.rawWord("access")) {
                        try self.pushAction(&out, .{ .set_access_method = try self.setAccessMethod() });
                    } else if (self.isSymbol(.lparen)) {
                        const first = out.option_count;
                        try self.relOptionList(&out.options, &out.option_count, true);
                        try self.pushAction(&out, .{ .table_options = .{ .reset = false, .first = first, .count = out.option_count - first } });
                    } else if (try self.takeRaw("without")) {
                        if (try self.takeRaw("cluster")) {
                            try self.pushAction(&out, .without_cluster);
                        } else if (try self.takeRaw("oids")) {
                            try self.pushAction(&out, .without_oids);
                        } else return error.Syntax;
                    } else return error.Syntax;
                } else if (self.mode == .standard and self.rawWord("reset") and (try self.peek()).kind == .symbol and (try self.peek()).symbol == .lparen) {
                    try self.advance();
                    const first = out.option_count;
                    try self.relOptionList(&out.options, &out.option_count, false);
                    try self.pushAction(&out, .{ .table_options = .{ .reset = true, .first = first, .count = out.option_count - first } });
                } else if (self.mode == .standard and self.rawWord("cluster") and (try self.peek()).isWord("ON")) {
                    try self.advance();
                    try self.advance();
                    try self.pushAction(&out, .{ .cluster_on = try self.identifier() });
                } else if (self.mode == .standard and self.rawWord("replica") and wordIs(self.source, try self.peek(), "identity")) {
                    try self.advance();
                    try self.advance();
                    if (try self.takeWord("DEFAULT")) {
                        try self.pushAction(&out, .{ .replica_identity = .{ .kind = 'd' } });
                    } else if (try self.takeRaw("full")) {
                        try self.pushAction(&out, .{ .replica_identity = .{ .kind = 'f' } });
                    } else if (try self.takeRaw("nothing")) {
                        try self.pushAction(&out, .{ .replica_identity = .{ .kind = 'n' } });
                    } else if (try self.takeWord("USING")) {
                        if (!try self.takeRaw("index")) return error.Syntax;
                        try self.pushAction(&out, .{ .replica_identity = .{ .kind = 'i', .index = try self.identifier() } });
                    } else return error.Syntax;
                } else if (self.mode == .standard and try self.takeRaw("validate")) {
                    try self.expectWord("CONSTRAINT");
                    try self.pushAction(&out, .{ .validate_constraint = try self.identifier() });
                } else if (try self.takeWord("DROP")) {
                    if (try self.takeWord("CONSTRAINT")) {
                        const conditional = try self.ifExists();
                        try self.pushAction(&out, .{ .drop_constraint = .{ .if_exists = conditional, .name = try self.identifier() } });
                    } else {
                        _ = try self.takeRaw("column");
                        const conditional = try self.ifExists();
                        const column_name = try self.identifier();
                        // DROP COLUMN ... CASCADE drops dependent views (ddl-alter).
                        const cascade = try self.takeRaw("cascade");
                        if (!cascade) _ = try self.takeRaw("restrict");
                        try self.pushAction(&out, .{ .drop_column = .{ .if_exists = conditional, .name = column_name, .cascade = cascade } });
                        if (!try self.takeSymbol(.comma)) break;
                        continue;
                    }
                    if (!try self.takeRaw("cascade")) _ = try self.takeRaw("restrict");
                } else if (try self.takeRaw("alter")) {
                    _ = try self.takeRaw("column");
                    // ALTER [COLUMN] Iconst SET STATISTICS n (an index's
                    // column by number; gram.y): the number's text is the
                    // action's column, bound (and range-checked) later.
                    if (self.mode == .standard and self.tokens.dialect == .postgres and self.current.kind == .integer) {
                        const number: ast.Ident = .{ .span = .{ .start = self.current.start, .len = self.current.len }, .len = self.current.len };
                        try self.advance();
                        try self.expectWord("SET");
                        if (!try self.takeRaw("statistics")) return error.Syntax;
                        const value: i64 = if (try self.takeWord("DEFAULT")) -1 else try self.signedInteger();
                        try self.pushAction(&out, .{ .column_option = .{ .column = number, .option = .index_statistics, .value = value } });
                        if (!try self.takeSymbol(.comma)) break;
                        continue;
                    }
                    const name = try self.identifier();
                    if (self.mode == .standard and self.tokens.dialect == .postgres and try self.takeRaw("type")) {
                        try self.pushAction(&out, try self.alterColumnType(name));
                    } else if (self.mode == .standard and try self.takeRaw("add")) {
                        try self.expectWord("GENERATED");
                        const always = try self.takeWord("ALWAYS");
                        if (!always) {
                            try self.expectWord("BY");
                            try self.expectWord("DEFAULT");
                        }
                        try self.expectWord("AS");
                        try self.expectWord("IDENTITY");
                        var action: Ast.AlterAction = .{ .add_identity = .{ .column = name, .always = always } };
                        if (try self.takeSymbol(.lparen)) {
                            const identity = &action.add_identity;
                            if (try self.takeWord("SEQUENCE")) {
                                try self.expectWord("NAME");
                                identity.name = try self.qualifiedName();
                            }
                            try self.sequenceOptions(&identity.options, null);
                            try self.expectSymbol(.rparen);
                        }
                        try self.pushAction(&out, action);
                    } else if (self.mode == .standard and self.isWord("SET") and self.identityOptionAhead(try self.peek())) {
                        try self.identityOptionList(&out, name);
                    } else if (self.mode == .standard and self.isWord("SET") and wordIs(self.source, try self.peek(), "expression")) {
                        try self.advance();
                        try self.advance();
                        try self.expectWord("AS");
                        try self.expectSymbol(.lparen);
                        const start = self.tokenStart();
                        _ = try self.expression();
                        const span = try self.storedSpan(start);
                        try self.expectSymbol(.rparen);
                        try self.pushAction(&out, .{ .set_expression = .{ .column = name, .expression = span } });
                    } else if (try self.takeWord("SET")) {
                        if (try self.takeWord("DEFAULT")) {
                            const start = self.tokenStart();
                            _ = try self.expression();
                            try self.pushAction(&out, .{ .set_default = .{ .column = name, .expression = try self.storedSpan(start) } });
                        } else if (try self.takeWord("NOT")) {
                            try self.expectWord("NULL");
                            try self.pushAction(&out, .{ .set_not_null = name });
                        } else if (self.mode == .standard and self.tokens.dialect == .postgres and try self.takeRaw("data")) {
                            if (!try self.takeRaw("type")) return error.Syntax;
                            try self.pushAction(&out, try self.alterColumnType(name));
                        } else if (self.mode == .standard and self.tokens.dialect == .postgres and (self.rawWord("statistics") or self.rawWord("storage") or self.rawWord("compression"))) {
                            try self.pushAction(&out, try self.columnOption(name));
                        } else if (self.isSymbol(.lparen)) {
                            const first = out.option_count;
                            try self.relOptionList(&out.options, &out.option_count, true);
                            try self.pushAction(&out, .{ .column_settings = .{ .column = name, .reset = false, .first = first, .count = out.option_count - first } });
                        } else return error.UnsupportedStatement;
                    } else if (try self.takeRaw("reset")) {
                        const first = out.option_count;
                        try self.relOptionList(&out.options, &out.option_count, false);
                        try self.pushAction(&out, .{ .column_settings = .{ .column = name, .reset = true, .first = first, .count = out.option_count - first } });
                    } else if (try self.takeWord("DROP")) {
                        if (try self.takeWord("DEFAULT")) {
                            try self.pushAction(&out, .{ .drop_default = name });
                        } else if (try self.takeWord("NOT")) {
                            try self.expectWord("NULL");
                            try self.pushAction(&out, .{ .drop_not_null = name });
                        } else if (self.mode == .standard and try self.takeWord("IDENTITY")) {
                            try self.pushAction(&out, .{ .drop_identity = .{ .column = name, .if_exists = try self.ifExists() } });
                        } else if (self.mode == .standard and try self.takeRaw("expression")) {
                            try self.pushAction(&out, .{ .drop_expression = .{ .column = name, .if_exists = try self.ifExists() } });
                        } else return error.UnsupportedStatement;
                    } else if (self.mode == .standard and self.rawWord("restart")) {
                        try self.identityOptionList(&out, name);
                    } else return error.UnsupportedStatement;
                } else return error.Syntax;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.finish();
            return out;
        }

        /// A token after SET that starts an identity column option.
        fn identityOptionAhead(self: *Self, next: lexer.Token) bool {
            _ = self;
            return next.isWord("GENERATED") or next.isWord("INCREMENT") or next.isWord("MINVALUE") or next.isWord("MAXVALUE") or
                next.isWord("START") or next.isWord("CACHE") or next.isWord("CYCLE") or next.isWord("NO");
        }

        /// ALTER COLUMN c {SET GENERATED ... | SET sequence_option |
        /// RESTART [[WITH] n]} ... (PostgreSQL's alter_identity_column_
        /// option_list; tableddl lane).
        fn identityOptionList(self: *Self, out: *Ast.AlterTable, name: ast.Ident) Error!void {
            var options: sequence.Options = .{};
            var any_option = false;
            while (true) {
                if (self.rawWord("restart")) {
                    try self.advance();
                    var value: ?i64 = null;
                    if (try self.takeWord("WITH") or self.current.kind == .integer or self.isSymbol(.minus) or self.isSymbol(.plus)) {
                        value = try self.signedInteger();
                    }
                    try self.pushAction(out, .{ .restart_identity = .{ .column = name, .value = value } });
                } else if (self.isWord("SET") and self.identityOptionAhead(try self.peek())) {
                    try self.advance();
                    if (try self.takeWord("GENERATED")) {
                        const always = try self.takeWord("ALWAYS");
                        if (!always) {
                            try self.expectWord("BY");
                            try self.expectWord("DEFAULT");
                        }
                        try self.pushAction(out, .{ .set_generated = .{ .column = name, .always = always } });
                    } else {
                        var one: sequence.Options = .{};
                        try self.sequenceOptions(&one, null);
                        if (one.increment) |v| options.increment = v;
                        if (one.min) |v| options.min = v;
                        if (one.max) |v| options.max = v;
                        if (one.no_min) options.no_min = true;
                        if (one.no_max) options.no_max = true;
                        if (one.start) |v| options.start = v;
                        if (one.cache) |v| options.cache = v;
                        if (one.cycle_set) {
                            options.cycle_set = true;
                            options.cycle = one.cycle;
                        }
                        if (one.restart) try self.pushAction(out, .{ .restart_identity = .{ .column = name, .value = one.restart_value } });
                        any_option = true;
                    }
                } else break;
            }
            if (any_option) try self.pushAction(out, .{ .identity_options = .{ .column = name, .options = options } });
        }

        /// After `ALTER [COLUMN] c [SET DATA] TYPE`: the type, an optional
        /// COLLATE and an optional USING expression (ddl-alter, wave 5).
        fn alterColumnType(self: *Self, column: ast.Ident) Error!Ast.AlterAction {
            // A user type: binding resolves a domain, enum or composite
            // type, as CREATE TABLE's columnDef does.
            if (!typeWord(self.current) and !(try self.catalogTypeAhead()) and
                (self.current.kind == .quoted_word or (self.current.kind == .word and !lexer.reserved(self.current.keyword)))) {
                const named = try self.qualifiedName();
                const array_of = try self.userArraySuffix();
                if (self.isSymbol(.lbracket) or self.isSymbol(.lparen) or self.rawWord("array")) return error.UnsupportedStatement;
                var action: Ast.AlterAction = .{ .alter_type = .{ .column = column, .type_name = if (array_of) types.arrayType(.record).? else .record, .user_type = named.name, .user_type_schema = named.schema orelse .{}, .user_array = array_of } };
                // COLLATE: the binder checks the resolved type (a domain's
                // value type) is collatable (42804; domains lane).
                if (try self.takeRaw("collate")) {
                    action.alter_type.collation = try self.collationName();
                    if (action.alter_type.collation.state == .unsupported) return error.UnsupportedStatement;
                }
                if (try self.takeRaw("using")) {
                    const start = self.tokenStart();
                    _ = try self.expression();
                    action.alter_type.using = try self.storedSpan(start);
                }
                return action;
            }
            const spec = try self.typeName();
            if (spec.typmod < -1) return error.UnsupportedStatement;
            if (spec.ty == .void) return error.InvalidTableDefinition;
            var action: Ast.AlterAction = .{ .alter_type = .{ .column = column, .type_name = spec.ty, .typmod = spec.typmod } };
            const change = &action.alter_type;
            if (try self.takeRaw("collate")) {
                // The binder resolves user collation names (42704).
                change.collation = try self.collationName();
                // A type without collations is the binder's 42804 (with
                // its message); an unsupported collation of one is 0A000.
                if (collation_module.collatable(spec.ty) and change.collation.state == .unsupported) return error.UnsupportedStatement;
            }
            if (try self.takeRaw("using")) {
                const start = self.tokenStart();
                _ = try self.expression();
                change.using = try self.storedSpan(start);
            }
            return action;
        }

        /// SET STATISTICS n | SET STORAGE {PLAIN | EXTERNAL | EXTENDED |
        /// MAIN | DEFAULT} | SET COMPRESSION method (ddl-alter), with
        /// PostgreSQL's checks.
        fn columnOption(self: *Self, column: ast.Ident) Error!Ast.AlterAction {
            if (try self.takeRaw("statistics")) {
                // SET STATISTICS DEFAULT (PostgreSQL 17+) resets to -1.
                if (try self.takeWord("DEFAULT")) return .{ .column_option = .{ .column = column, .option = .statistics, .value = -1 } };
                return .{ .column_option = .{ .column = column, .option = .statistics, .value = try self.signedInteger() } };
            }
            if (try self.takeRaw("storage")) {
                const options = [_]struct { word: []const u8, option: Ast.ColumnOption }{
                    .{ .word = "plain", .option = .storage_plain },       .{ .word = "external", .option = .storage_external },
                    .{ .word = "extended", .option = .storage_extended }, .{ .word = "main", .option = .storage_main },
                };
                if (try self.takeWord("DEFAULT")) return .{ .column_option = .{ .column = column, .option = .storage_default } };
                var buffer: [64]u8 = undefined;
                const word = identText(self.source, try self.identifier(), &buffer) orelse return error.InvalidParameterValue;
                for (options) |candidate| if (types.same(word, candidate.word)) return .{ .column_option = .{ .column = column, .option = candidate.option } };
                return error.InvalidParameterValue;
            }
            if (!try self.takeRaw("compression")) return error.Syntax;
            if (try self.takeWord("DEFAULT")) return .{ .column_option = .{ .column = column, .option = .compression_default } };
            var buffer: [64]u8 = undefined;
            const word = identText(self.source, try self.identifier(), &buffer) orelse return error.InvalidParameterValue;
            if (types.same(word, "pglz")) return .{ .column_option = .{ .column = column, .option = .compression_pglz } };
            if (types.same(word, "lz4")) return .{ .column_option = .{ .column = column, .option = .compression_lz4 } };
            return error.InvalidParameterValue;
        }

        /// Older PostgreSQL 18 dumps can include the internal row-format
        /// version in attoptions. PostgreSQL ignores this reserved option on
        /// restore. Other options have their own semantics and need storage.
        fn legacyAttributeOptions(self: *Self, reset: bool) Error!void {
            try self.expectSymbol(.lparen);
            var unsupported = false;
            while (true) {
                const option = try self.identifier();
                var buffer: [64]u8 = undefined;
                const name = identText(self.source, option, &buffer) orelse "";
                unsupported = unsupported or !types.same(name, "pg_attver");
                if (try self.takeSymbol(.dot)) {
                    _ = try self.identifier();
                    unsupported = true;
                }
                if (!reset and try self.takeSymbol(.eq)) {
                    const signed = try self.takeSymbol(.plus) or try self.takeSymbol(.minus);
                    switch (self.current.kind) {
                        .integer, .decimal => {},
                        .word, .quoted_word, .string => if (signed) return error.Syntax,
                        else => return error.Syntax,
                    }
                    try self.advance();
                }
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            if (unsupported) return error.UnsupportedStatement;
        }

        /// TRUNCATE [TABLE] [ONLY] name [*] [, ...] [RESTART IDENTITY |
        /// CONTINUE IDENTITY] [CASCADE | RESTRICT].
        fn truncateStatement(self: *Self) Error!Ast.Truncate {
            var out: Ast.Truncate = .{};
            _ = try self.takeWord("TABLE");
            while (true) {
                const only = try self.takeRaw("only");
                if (out.count == config.tables) return self.over(.tables, error.TableCapacity);
                try self.pool.pushTableRef(&out.tables, try self.qualifiedName(), only);
                out.count += 1;
                // `name *` names the children explicitly (ONLY name * is ONLY).
                _ = try self.takeSymbol(.star);
                if (!try self.takeSymbol(.comma)) break;
            }
            if (try self.takeRaw("restart")) {
                if (!try self.takeRaw("identity")) return error.Syntax;
                out.restart_identity = true;
            } else if (try self.takeRaw("continue")) {
                if (!try self.takeRaw("identity")) return error.Syntax;
            }
            out.cascade = try self.takeRaw("cascade");
            if (!out.cascade) _ = try self.takeRaw("restrict");
            try self.finish();
            return out;
        }

        /// The current token is the unquoted word `wanted` (any keyword
        /// class; COPY's words are not keywords of the tokenizer).
        fn rawWord(self: *const Self, comptime wanted: []const u8) bool {
            return wordIs(self.source, self.current, wanted);
        }

        fn takeRaw(self: *Self, comptime wanted: []const u8) Error!bool {
            if (!self.rawWord(wanted)) return false;
            try self.advance();
            return true;
        }

        /// COPY [BINARY] t [(columns)] FROM {STDIN | 'file'} | COPY {t
        /// [(columns)] | (query)} TO {STDOUT | 'file'}, then [WITH] (option
        /// [arg], ...) or the pre-9.0 option list, then (COPY FROM) WHERE
        /// condition. Options become PostgreSQL's DefElems: the parser
        /// records their values and the first error ProcessCopyOptions'
        /// loop would raise (CopyOptions.bad); Database.copyInfo raises it
        /// and checks the combination. PROGRAM parses (refused when bound).
        fn copyStatement(self: *Self) Error!Ast.Copy {
            var out: Ast.Copy = .{};
            var binary_at: ?usize = null;
            if (self.rawWord("binary")) {
                const next = try self.peek();
                if (next.kind == .word or next.kind == .quoted_word) {
                    binary_at = self.tokenStart();
                    try self.advance();
                }
            }
            if (try self.takeSymbol(.lparen)) {
                const start = self.tokenStart();
                var depth: usize = 1;
                // COPY (SELECT ... INTO ...): PostgreSQL's 0A000 (the query
                // is bound later from its text). INSERT INTO / MERGE INTO
                // are a data-modifying query's own words.
                const selecting = self.isWord("SELECT") or self.isWord("WITH") or self.isSymbol(.lparen);
                var after_dml = false;
                while (true) {
                    if (self.current.kind == .end) return error.Syntax;
                    if (self.isSymbol(.lparen)) depth += 1;
                    if (self.isSymbol(.rparen)) {
                        depth -= 1;
                        if (depth == 0) break;
                    }
                    if (selecting and self.isWord("INTO") and !after_dml and self.tokens.dialect == .postgres) {
                        self.pool.syntax_start = self.tokenStart();
                        self.pool.syntax_end = self.pool.syntax_start;
                        self.pool.syntax_kind = .select_into_copy;
                        return error.Syntax;
                    }
                    after_dml = self.isWord("INSERT") or self.rawWord("merge");
                    try self.advance();
                }
                out.query = self.spanTo(start);
                try self.advance();
                if (out.query.?.len == 0) return error.Syntax;
                // COPY select_with_parens TO only (gram.y).
                if (!self.rawWord("to")) return error.Syntax;
            } else {
                const first = try self.identifier();
                if (try self.takeSymbol(.dot)) {
                    out.table = .{ .schema = first, .name = try self.identifier() };
                } else out.table = .{ .name = first };
                if (try self.takeSymbol(.lparen)) {
                    out.explicit_columns = true;
                    while (true) {
                        if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                        try self.pool.pushName(&out.columns, try self.identifier(), 0);
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                }
            }
            if (try self.takeWord("FROM")) {
                out.direction = .from;
                // copy_file_name: STDIN and STDOUT both name the client.
                if (!try self.takeRaw("stdin") and !try self.takeRaw("stdout")) try self.copyFile(&out);
            } else if (try self.takeRaw("to")) {
                out.direction = .to;
                if (!try self.takeRaw("stdout") and !try self.takeRaw("stdin")) try self.copyFile(&out);
            } else return error.Syntax;
            if (binary_at) |at| {
                var arg: CopyArg = .{ .kind = .string };
                setCopyText(&arg.text, "binary");
                try self.copyApply(&out, "format", at, &arg);
            }
            _ = try self.takeWord("WITH");
            if (try self.takeSymbol(.lparen)) {
                while (true) {
                    try self.copyGenericOption(&out);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            } else try self.copyLegacyOptions(&out);
            if (self.isWord("WHERE")) {
                out.where_at = @intCast(self.tokenStart() + 1);
                try self.advance();
                out.where = try self.expression();
            }
            try self.finish();
            return out;
        }

        /// copy_file_name: 'file' or PROGRAM 'command' (the binder refuses
        /// programs; none is ever run).
        fn copyFile(self: *Self, out: *Ast.Copy) Error!void {
            if (try self.takeRaw("program")) out.program = true;
            if (self.current.kind != .string) return error.Syntax;
            out.file = self.current.quoted();
            try self.advance();
        }

        /// One copy_generic_opt_arg: none, a string (opt_boolean_or_string,
        /// DEFAULT), a number (NumericOnly), `*` or a parenthesized list
        /// (pushed as names into `list` when given).
        const CopyArg = struct {
            kind: enum { none, string, number, star, list } = .none,
            text: ast.CopyText = .{},
            integer: ?i64 = null,
        };

        fn setCopyText(out: *ast.CopyText, bytes: []const u8) void {
            out.set = true;
            out.len = bytes.len;
            const keep = @min(bytes.len, out.bytes.len);
            @memcpy(out.bytes[0..keep], bytes[0..keep]);
        }

        /// The current token's text into `out`: strings decoded, quoted
        /// identifiers as written, other words lowercased.
        fn copyTokenText(self: *Self, out: *ast.CopyText) void {
            const token = self.current;
            out.set = true;
            switch (token.kind) {
                .string => {
                    out.len = token.len;
                    if (token.len <= out.bytes.len) lexer.decodeQuoted(self.source, token.quoted(), out.bytes[0..token.len]);
                },
                .quoted_word => {
                    out.len = token.len;
                    if (token.len <= out.bytes.len) lexer.decodeQuotedIdentifier(self.source, token.quoted(), out.bytes[0..token.len]);
                },
                else => {
                    const raw = token.raw(self.source);
                    out.len = raw.len;
                    if (raw.len <= out.bytes.len) {
                        for (raw, 0..) |byte, index| out.bytes[index] = if (token.kind == .word) types.lower(byte) else byte;
                    }
                },
            }
        }

        fn copyArgument(self: *Self, arg: *CopyArg, list: ?*ast.Run) Error!void {
            if (self.isSymbol(.comma) or self.isSymbol(.rparen)) return;
            if (try self.takeSymbol(.star)) {
                arg.kind = .star;
                setCopyText(&arg.text, "*");
                return;
            }
            if (try self.takeSymbol(.lparen)) {
                arg.kind = .list;
                var scratch: ast.Run = .{};
                const run = list orelse &scratch;
                while (true) {
                    try self.copyListName(run, false);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                return;
            }
            var negative = false;
            if (self.isSymbol(.minus) or self.isSymbol(.plus)) {
                const next = try self.peek();
                if (next.kind == .integer or next.kind == .decimal) {
                    negative = self.isSymbol(.minus);
                    try self.advance();
                } else return error.Syntax;
            }
            switch (self.current.kind) {
                .integer, .decimal => {
                    arg.kind = .number;
                    var text: ast.CopyText = .{};
                    self.copyTokenText(&text);
                    if (negative) {
                        arg.text.set = true;
                        arg.text.bytes[0] = '-';
                        const keep = @min(text.len, arg.text.bytes.len - 1);
                        @memcpy(arg.text.bytes[1..][0..keep], text.bytes[0..keep]);
                        arg.text.len = text.len + 1;
                    } else arg.text = text;
                    if (self.current.kind == .integer and self.current.integer <= std.math.maxInt(i64)) {
                        const magnitude: i64 = @intCast(self.current.integer);
                        arg.integer = if (negative) -magnitude else magnitude;
                    }
                },
                .string, .word, .quoted_word => {
                    arg.kind = .string;
                    self.copyTokenText(&arg.text);
                },
                else => return error.Syntax,
            }
            try self.advance();
        }

        /// A column name of an option's list (strings and words; legacy
        /// lists take identifiers only).
        fn copyListName(self: *Self, run: *ast.Run, legacy: bool) Error!void {
            if (run.len == config.columns) return self.over(.columns, error.ColumnCapacity);
            const name = try self.pool.pushQuoteName(run);
            const token = self.current;
            if (!legacy and token.kind == .string) {
                if (token.len > name.bytes.len) return error.NameCapacity;
                name.len = token.len;
                lexer.decodeQuoted(self.source, token.quoted(), name.bytes[0..name.len]);
                try self.advance();
                return;
            }
            const boolean_label = !legacy and (self.rawWord("true") or self.rawWord("false") or self.rawWord("on"));
            const ident = if (boolean_label) try self.label() else try self.identifier();
            name.len = ident.len;
            if (ident.quoted) {
                lexer.decodeQuotedIdentifier(self.source, .{ .start = ident.span.start, .end = ident.span.start + ident.span.len, .len = ident.len }, &name.bytes);
            } else for (ident.span.slice(self.source), 0..) |byte, i| name.bytes[i] = types.lower(byte);
        }

        /// One `name [argument]` item of the parenthesized option list.
        fn copyGenericOption(self: *Self, copy: *Ast.Copy) Error!void {
            if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
            const at = self.tokenStart();
            var name: ast.CopyText = .{};
            self.copyTokenText(&name);
            try self.advance();
            const options = &copy.options;
            const value = name.slice();
            // A list goes into its option's run unless that option repeats
            // (the conflict is raised; the list is kept apart).
            const list: ?*ast.Run = if (types.same(value, "force_quote") and !options.force_quote_set)
                &copy.force_quote_columns
            else if (types.same(value, "force_not_null") and !options.force_not_null_set)
                &copy.force_not_null_columns
            else if (types.same(value, "force_null") and !options.force_null_set)
                &copy.force_null_columns
            else
                null;
            var arg: CopyArg = .{};
            try self.copyArgument(&arg, list);
            try self.copyApply(copy, value, at, &arg);
        }

        fn copyBad(options: *ast.CopyOptions, bad: ast.CopyBad, at: usize, value: []const u8) void {
            if (options.bad != .none) return;
            options.bad = bad;
            options.bad_at = @intCast(at + 1);
            setCopyText(&options.bad_value, value);
        }

        /// defGetBoolean: none is true; 0/1; true/false/on/off.
        fn copyArgBoolean(arg: *const CopyArg) ?bool {
            switch (arg.kind) {
                .none => return true,
                .number => if (arg.integer) |value| {
                    if (value == 0) return false;
                    if (value == 1) return true;
                    return null;
                } else return null,
                .string => {
                    const value = arg.text.slice();
                    if (types.keyword(value, "true") or types.keyword(value, "on")) return true;
                    if (types.keyword(value, "false") or types.keyword(value, "off")) return false;
                    return null;
                },
                else => return null,
            }
        }

        /// ProcessCopyOptions' loop body for option `name` at `at`.
        fn copyApply(self: *Self, copy: *Ast.Copy, name: []const u8, at: usize, arg: *const CopyArg) Error!void {
            _ = self;
            const options = &copy.options;
            const from = copy.direction == .from;
            const has_string = arg.kind == .string or arg.kind == .number or arg.kind == .star;
            if (types.same(name, "format")) {
                if (!has_string) return copyBad(options, .needs_parameter, at, name);
                if (options.format_set) return copyBad(options, .conflict, at, name);
                options.format_set = true;
                const value = arg.text.slice();
                if (std.mem.eql(u8, value, "text")) {
                    options.format = .text;
                } else if (std.mem.eql(u8, value, "csv")) {
                    options.format = .csv;
                } else if (std.mem.eql(u8, value, "binary")) {
                    options.format = .binary;
                } else copyBad(options, .format, at, value);
            } else if (types.same(name, "freeze")) {
                if (options.freeze_set) return copyBad(options, .conflict, at, name);
                options.freeze_set = true;
                options.freeze = copyArgBoolean(arg) orelse return copyBad(options, .needs_boolean, at, name);
            } else if (types.same(name, "delimiter") or types.same(name, "null") or types.same(name, "default") or types.same(name, "quote") or types.same(name, "escape")) {
                const target = if (types.same(name, "delimiter")) &options.delimiter else if (types.same(name, "null")) &options.null_string else if (types.same(name, "default")) &options.default_string else if (types.same(name, "quote")) &options.quote else &options.escape;
                if (target.set) return copyBad(options, .conflict, at, name);
                if (!has_string) return copyBad(options, .needs_parameter, at, name);
                target.* = arg.text;
                target.set = true;
            } else if (types.same(name, "header")) {
                if (options.header_set) return copyBad(options, .conflict, at, name);
                options.header_set = true;
                options.header = .on;
                switch (arg.kind) {
                    .none => {},
                    .number => options.header = if (arg.integer == 0) .off else if (arg.integer == 1) .on else return copyBad(options, .header_value, at, name),
                    else => {
                        const value = arg.text.slice();
                        if (types.keyword(value, "true") or types.keyword(value, "on")) {
                            options.header = .on;
                        } else if (types.keyword(value, "false") or types.keyword(value, "off")) {
                            options.header = .off;
                        } else if (types.keyword(value, "match")) {
                            if (!from) return copyBad(options, .header_match_to, at, value);
                            options.header = .match;
                        } else return copyBad(options, .header_value, at, name);
                    },
                }
            } else if (types.same(name, "force_quote") or types.same(name, "force_not_null") or types.same(name, "force_null")) {
                const set = if (types.same(name, "force_quote")) &options.force_quote_set else if (types.same(name, "force_not_null")) &options.force_not_null_set else &options.force_null_set;
                if (set.*) return copyBad(options, .conflict, at, name);
                set.* = true;
                switch (arg.kind) {
                    .star => if (types.same(name, "force_quote")) {
                        copy.force_quote_all = true;
                    } else if (types.same(name, "force_not_null")) {
                        options.force_not_null_all = true;
                    } else {
                        options.force_null_all = true;
                    },
                    .list => {},
                    else => return copyBad(options, .column_list, at, name),
                }
            } else if (types.same(name, "convert_selectively")) {
                if (options.convert_selectively) return copyBad(options, .conflict, at, name);
                options.convert_selectively = true;
                if (arg.kind != .none and arg.kind != .list) return copyBad(options, .column_list, at, name);
            } else if (types.same(name, "encoding")) {
                if (options.encoding_set) return copyBad(options, .conflict, at, name);
                if (!has_string) return copyBad(options, .needs_parameter, at, name);
                options.encoding_set = true;
                options.encoding = arg.text;
                if (@import("catalog.sig").encodingId(arg.text.slice()) == null) return copyBad(options, .encoding, at, name);
            } else if (types.same(name, "on_error")) {
                if (options.on_error != .unset) return copyBad(options, .conflict, at, name);
                if (!has_string) return copyBad(options, .needs_parameter, at, name);
                if (!from) return copyBad(options, .on_error_to, at, name);
                const value = arg.text.slice();
                options.on_error = if (types.keyword(value, "stop")) .stop else if (types.keyword(value, "ignore")) .ignore else {
                    options.on_error = .stop;
                    return copyBad(options, .on_error_value, at, value);
                };
            } else if (types.same(name, "log_verbosity")) {
                if (options.log_verbosity != .unset) return copyBad(options, .conflict, at, name);
                if (!has_string) return copyBad(options, .needs_parameter, at, name);
                const value = arg.text.slice();
                options.log_verbosity = if (types.keyword(value, "silent")) .silent else if (types.keyword(value, "default")) .default else if (types.keyword(value, "verbose")) .verbose else {
                    options.log_verbosity = .default;
                    return copyBad(options, .verbosity_value, at, value);
                };
            } else if (types.same(name, "reject_limit")) {
                if (options.reject_limit_set) return copyBad(options, .conflict, at, name);
                options.reject_limit_set = true;
                const limit: i64 = switch (arg.kind) {
                    .number => arg.integer orelse return copyBad(options, .reject_limit_numeric, at, name),
                    .string => std.fmt.parseInt(i64, std.mem.trim(u8, arg.text.slice(), " \t\n\r"), 10) catch return copyBad(options, .reject_limit_numeric, at, name),
                    else => return copyBad(options, .reject_limit_numeric, at, name),
                };
                options.reject_limit = limit;
                if (limit <= 0) return copyBad(options, .reject_limit_value, at, arg.text.slice());
            } else copyBad(options, .unknown_option, at, name);
        }

        fn copyLegacyList(self: *Self, copy: *Ast.Copy, name: []const u8, at: usize, run: *ast.Run) Error!void {
            var arg: CopyArg = .{ .kind = .list };
            if (try self.takeSymbol(.star)) {
                arg.kind = .star;
            } else {
                var scratch: ast.Run = .{};
                const set = if (types.same(name, "force_quote")) copy.options.force_quote_set else if (types.same(name, "force_not_null")) copy.options.force_not_null_set else copy.options.force_null_set;
                const target = if (set) &scratch else run;
                while (true) {
                    try self.copyListName(target, true);
                    if (!try self.takeSymbol(.comma)) break;
                }
            }
            try self.copyApply(copy, name, at, &arg);
        }

        /// copy_opt_list: the pre-9.0 options, as the DefElems gram.y makes.
        fn copyLegacyOptions(self: *Self, copy: *Ast.Copy) Error!void {
            while (self.current.kind == .word) {
                const at = self.tokenStart();
                if (try self.takeRaw("binary")) {
                    var arg: CopyArg = .{ .kind = .string };
                    setCopyText(&arg.text, "binary");
                    try self.copyApply(copy, "format", at, &arg);
                } else if (try self.takeRaw("csv")) {
                    var arg: CopyArg = .{ .kind = .string };
                    setCopyText(&arg.text, "csv");
                    try self.copyApply(copy, "format", at, &arg);
                } else if (try self.takeRaw("header")) {
                    try self.copyApply(copy, "header", at, &.{});
                } else if (try self.takeRaw("freeze")) {
                    try self.copyApply(copy, "freeze", at, &.{});
                } else if (self.rawWord("delimiter") or self.isWord("NULL") or self.rawWord("quote") or self.rawWord("escape") or self.rawWord("encoding")) {
                    const name: []const u8 = if (self.rawWord("delimiter")) "delimiter" else if (self.isWord("NULL")) "null" else if (self.rawWord("quote")) "quote" else if (self.rawWord("escape")) "escape" else "encoding";
                    try self.advance();
                    if (!std.mem.eql(u8, name, "encoding")) _ = try self.takeWord("AS");
                    if (self.current.kind != .string) return error.Syntax;
                    var arg: CopyArg = .{ .kind = .string };
                    self.copyTokenText(&arg.text);
                    try self.advance();
                    try self.copyApply(copy, name, at, &arg);
                } else if (try self.takeRaw("force")) {
                    if (try self.takeRaw("quote")) {
                        try self.copyLegacyList(copy, "force_quote", at, &copy.force_quote_columns);
                    } else if (try self.takeWord("NOT")) {
                        if (!try self.takeWord("NULL")) return error.Syntax;
                        try self.copyLegacyList(copy, "force_not_null", at, &copy.force_not_null_columns);
                    } else if (try self.takeWord("NULL")) {
                        try self.copyLegacyList(copy, "force_null", at, &copy.force_null_columns);
                    } else return error.Syntax;
                } else return;
            }
        }

        fn legacyControlInto(self: *Self, control: ast.Control, dest: *Ast.Statement) Error!void {
            _ = self.takeWord("TRANSACTION") catch return error.UnsupportedStatement;
            self.finish() catch return error.UnsupportedStatement;
            dest.* = .{ .control = control };
        }

        /// Transaction control and session commands (the store executes them).
        fn preparedTransaction(self: *Self, action: ast.PreparedTransactionAction) Error!ast.Control {
            // GIDs have their own protocol bound, independent of column text.
            const previous_limit = self.tokens.text_limit;
            self.tokens.text_limit = self.source.len;
            defer self.tokens.text_limit = previous_limit;
            try self.advance();
            if (self.current.kind != .string) return error.Syntax;
            const gid = self.current.quoted();
            try self.advance();
            try self.finish();
            return .{ .prepared_transaction = .{ .action = action, .gid = gid } };
        }

        /// `AND [NO] CHAIN` after COMMIT / END / ROLLBACK / ABORT (T261,
        /// B11 wave 5); true for AND CHAIN. The statement must end there.
        fn chainClause(self: *Self) Error!bool {
            if (self.mode != .standard or !try self.takeWord("AND")) return false;
            const chain = !try self.takeWord("NO");
            if (!try self.takeRaw("chain")) return error.Syntax;
            try self.finish();
            return chain;
        }

        /// `( option [value], ... )` of VACUUM / ANALYZE / REINDEX / CLUSTER
        /// (PostgreSQL's utility_option_list): known options set flags; the
        /// first unknown one is recorded for the engine's 42601.
        fn maintenanceOptions(self: *Self, out: *ast.Maintenance) Error!void {
            try self.expectSymbol(.lparen);
            while (true) {
                if (self.current.kind != .word) return error.Syntax;
                const start = self.tokenStart();
                const word = self.current.raw(self.source);
                try self.advance();
                var on = true;
                if (!self.isSymbol(.comma) and !self.isSymbol(.rparen)) {
                    if (self.isWord("FALSE") or self.rawWord("off") or (self.current.kind == .integer and self.current.integer == 0)) on = false;
                    try self.advance();
                }
                const vacuum = out.operation == .vacuum;
                const known = if (types.keyword(word, "verbose")) blk: {
                    out.verbose = on;
                    break :blk true;
                } else if (types.keyword(word, "full") and vacuum) blk: {
                    out.full = on;
                    break :blk true;
                } else if ((types.keyword(word, "analyze") or types.keyword(word, "analyse")) and vacuum) blk: {
                    out.analyze = on;
                    break :blk true;
                } else if (types.keyword(word, "concurrently") and out.operation == .reindex) blk: {
                    out.concurrently = on;
                    break :blk true;
                } else if (vacuum) blk: {
                    const words = [_][]const u8{ "freeze", "disable_page_skipping", "skip_locked", "index_cleanup", "process_main", "process_toast", "truncate", "parallel", "skip_database_stats", "only_database_stats", "buffer_usage_limit" };
                    var found = false;
                    for (words) |option| found = found or types.keyword(word, option);
                    break :blk found;
                } else if (out.operation == .analyze) types.keyword(word, "skip_locked") or types.keyword(word, "buffer_usage_limit") else if (out.operation == .reindex) types.keyword(word, "tablespace") else false;
                if (!known and out.bad_option == null) out.bad_option = .{ .start = @intCast(start), .len = @intCast(word.len) };
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// `[ONLY] name [*] [(column, ...)]`, comma-separated, to the end.
        fn maintenanceTargets(self: *Self, out: *ast.Maintenance, columns: bool) Error!void {
            if (self.current.kind == .end or self.isSymbol(.semicolon)) return;
            while (true) {
                if (out.target_count == ast.maintenance_targets) return self.overList("tables in one maintenance statement", ast.maintenance_targets, error.StatementTooComplex);
                var target: ast.MaintenanceTarget = .{ .only = try self.takeWord("ONLY") };
                const ref = try self.qualifiedName();
                target.schema = ref.schema;
                target.name = ref.name;
                _ = try self.takeSymbol(.star);
                if (columns and self.isSymbol(.lparen)) {
                    try self.advance();
                    target.column_start = out.column_count;
                    while (true) {
                        if (out.column_count == ast.maintenance_columns) return self.overList("columns in one maintenance statement", ast.maintenance_columns, error.StatementTooComplex);
                        out.columns[out.column_count] = try self.identifier();
                        out.column_count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    target.column_count = out.column_count - target.column_start;
                }
                out.targets[out.target_count] = target;
                out.target_count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
        }

        /// VACUUM [(options)] [FULL] [FREEZE] [VERBOSE] [ANALYZE] [targets]
        /// and ANALYZE [(options)] [VERBOSE] [targets] (B12 wave 7).
        fn vacuumStatement(self: *Self) Error!ast.Maintenance {
            const vacuum = self.rawWord("vacuum");
            try self.advance();
            var out: ast.Maintenance = .{ .operation = if (vacuum) .vacuum else .analyze };
            if (self.isSymbol(.lparen)) {
                try self.maintenanceOptions(&out);
            } else if (vacuum) {
                if (try self.takeRaw("full")) out.full = true;
                _ = try self.takeRaw("freeze");
                if (try self.takeRaw("verbose")) out.verbose = true;
                if (try self.takeRaw("analyze") or try self.takeRaw("analyse")) out.analyze = true;
            } else if (try self.takeRaw("verbose")) out.verbose = true;
            try self.maintenanceTargets(&out, true);
            if (vacuum and !out.analyze and out.column_count != 0) out.columns_without_analyze = true;
            try self.finish();
            return out;
        }

        /// REINDEX [(options)] {INDEX | TABLE | SCHEMA} [CONCURRENTLY] name
        /// and REINDEX [(options)] {DATABASE | SYSTEM} [CONCURRENTLY] [name].
        fn reindexStatement(self: *Self) Error!ast.Maintenance {
            try self.advance();
            var out: ast.Maintenance = .{ .operation = .reindex };
            if (self.isSymbol(.lparen)) try self.maintenanceOptions(&out);
            if (try self.takeRaw("index")) out.reindex = .index else if (try self.takeWord("TABLE")) out.reindex = .table else if (try self.takeRaw("schema")) out.reindex = .schema else if (try self.takeRaw("database")) out.reindex = .database else if (try self.takeRaw("system")) out.reindex = .system else return error.Syntax;
            if (try self.takeRaw("concurrently")) out.concurrently = true;
            switch (out.reindex) {
                .database, .system => if (self.current.kind != .end and !self.isSymbol(.semicolon)) {
                    out.database = try self.identifier();
                },
                .schema => {
                    out.targets[0] = .{ .name = try self.identifier() };
                    out.target_count = 1;
                },
                else => {
                    const ref = try self.qualifiedName();
                    out.targets[0] = .{ .schema = ref.schema, .name = ref.name };
                    out.target_count = 1;
                },
            }
            try self.finish();
            return out;
        }

        /// CLUSTER [(options)] [VERBOSE] [table [USING index]].
        fn clusterStatement(self: *Self) Error!ast.Maintenance {
            try self.advance();
            var out: ast.Maintenance = .{ .operation = .cluster };
            if (self.isSymbol(.lparen)) try self.maintenanceOptions(&out) else if (try self.takeRaw("verbose")) out.verbose = true;
            if (self.current.kind != .end and !self.isSymbol(.semicolon)) {
                const ref = try self.qualifiedName();
                out.targets[0] = .{ .schema = ref.schema, .name = ref.name };
                out.target_count = 1;
                if (try self.takeWord("USING")) out.using = try self.identifier();
            }
            try self.finish();
            return out;
        }

        fn controlStatement(self: *Self) Error!ast.Control {
            if (self.mode == .standard and (self.rawWord("vacuum") or self.rawWord("analyze") or self.rawWord("analyse"))) return .{ .maintenance = try self.vacuumStatement() };
            if (self.mode == .standard and self.rawWord("reindex")) return .{ .maintenance = try self.reindexStatement() };
            if (self.mode == .standard and self.rawWord("cluster")) return .{ .maintenance = try self.clusterStatement() };
            if (self.mode == .standard and self.rawWord("checkpoint")) {
                try self.advance();
                try self.finish();
                return .{ .maintenance = .{ .operation = .checkpoint } };
            }
            // Trailing text after plain transaction control stays an
            // unsupported statement (0A000), as before the pipeline split.
            if (try self.takeWord("BEGIN")) {
                _ = (try self.takeWord("WORK")) or (try self.takeWord("TRANSACTION"));
                const modes = try self.transactionModes();
                self.finish() catch return error.UnsupportedStatement;
                return .{ .begin = modes };
            }
            if (try self.takeWord("START")) {
                try self.expectWord("TRANSACTION");
                const modes = try self.transactionModes();
                self.finish() catch return error.UnsupportedStatement;
                return .{ .begin = modes };
            }
            const commit = self.isWord("COMMIT");
            if (commit or self.isWord("END")) {
                try self.advance();
                if (commit and self.tokens.dialect == .postgres and self.rawWord("prepared")) return self.preparedTransaction(.commit);
                _ = (try self.takeWord("WORK")) or (try self.takeWord("TRANSACTION"));
                if (try self.chainClause()) return .commit_chain;
                self.finish() catch return error.UnsupportedStatement;
                return .commit;
            }
            if (try self.takeWord("ABORT")) {
                _ = (try self.takeWord("WORK")) or (try self.takeWord("TRANSACTION"));
                if (try self.chainClause()) return .rollback_chain;
                try self.finish();
                return .rollback;
            }
            if (try self.takeWord("ROLLBACK")) {
                if (self.tokens.dialect == .postgres and self.rawWord("prepared")) return self.preparedTransaction(.rollback);
                _ = (try self.takeWord("WORK")) or (try self.takeWord("TRANSACTION"));
                if (try self.takeWord("TO")) {
                    _ = try self.takeWord("SAVEPOINT");
                    const name = try self.identifier();
                    try self.finish();
                    return .{ .rollback_to = name };
                }
                if (try self.chainClause()) return .rollback_chain;
                self.finish() catch return error.UnsupportedStatement;
                return .rollback;
            }
            if (try self.takeWord("SAVEPOINT")) {
                const name = try self.identifier();
                try self.finish();
                return .{ .savepoint = name };
            }
            if (try self.takeWord("RELEASE")) {
                _ = try self.takeWord("SAVEPOINT");
                const name = try self.identifier();
                try self.finish();
                return .{ .release = name };
            }
            if (try self.takeWord("SET")) {
                var local = false;
                var session = false;
                if (try self.takeWord("LOCAL")) local = true else session = try self.takeWord("SESSION");
                if ((session or (local and try self.takeWord("SESSION"))) and try self.takeRaw("authorization")) {
                    const value = try self.settingValue();
                    if (value.kind == .number) return error.Syntax;
                    try self.finish();
                    return .{ .set = .{ .local = local, .name = .{ .special = .session_authorization }, .value = value } };
                }
                if (session and try self.takeRaw("characteristics")) {
                    try self.expectWord("AS");
                    try self.expectWord("TRANSACTION");
                    const modes = try self.transactionModes();
                    if (modes.isolation == .default and modes.read_only == null and modes.deferrable == null) return error.Syntax;
                    try self.finish();
                    return .{ .set_session_characteristics = modes };
                }
                if (try self.takeWord("TRANSACTION")) {
                    if (self.rawWord("snapshot")) {
                        try self.advance();
                        const token = self.current;
                        if (token.kind != .string) return error.Syntax;
                        try self.advance();
                        try self.finish();
                        return .{ .set_transaction = .{ .snapshot = self.source[token.start..token.end] } };
                    }
                    const modes = try self.transactionModes();
                    if (modes.isolation == .default and modes.read_only == null and modes.deferrable == null) return error.Syntax;
                    try self.finish();
                    return .{ .set_transaction = modes };
                }
                if (try self.takeWord("TIME")) {
                    try self.expectWord("ZONE");
                    var value: ast.SettingValue = .{};
                    if (self.mode == .standard and self.rawWord("interval")) {
                        value = try self.zoneInterval();
                    } else if (!try self.takeWord("LOCAL")) value = try self.settingValue();
                    try self.finish();
                    return .{ .set = .{ .local = local, .name = .{ .special = .time_zone }, .value = value } };
                }
                // SET SCHEMA 'name': search_path (ddl-dml, wave 4).
                if (self.rawWord("schema") and (try self.peek()).kind == .string) {
                    try self.advance();
                    const value = try self.settingValue();
                    try self.finish();
                    return .{ .set = .{ .local = local, .name = .{ .special = .schema }, .value = value } };
                }
                if (self.rawWord("xml") and wordIs(self.source, try self.peek(), "option")) {
                    try self.advance();
                    try self.advance();
                    if (!self.rawWord("document") and !self.rawWord("content")) return error.Syntax;
                    const value = try self.settingValue();
                    try self.finish();
                    return .{ .set = .{ .local = local, .name = .{ .special = .xml_option }, .value = value } };
                }
                // SET [LOCAL | SESSION] ROLE { name | NONE } (gram.y; the
                // catalog-security lane resolves it as the `role` setting).
                if (self.rawWord("role")) {
                    const after = try self.peek();
                    if (!after.isWord("TO") and !(after.kind == .symbol and after.symbol == .eq)) {
                        const role_name = try self.settingLabel();
                        const value = try self.settingValue();
                        if (value.kind == .default or value.kind == .number) return error.Syntax;
                        try self.finish();
                        return .{ .set = .{ .local = local, .name = .{ .ident = role_name }, .value = value } };
                    }
                }
                const name: ast.SettingName = .{ .ident = try self.settingLabel() };
                if (!try self.takeWord("TO")) try self.expectSymbol(.eq);
                const first = self.current;
                var value = try self.settingValue();
                if (value.kind != .default and self.isSymbol(.comma)) {
                    value.list_start = first.start - first.prefix;
                    while (try self.takeSymbol(.comma)) {
                        const element = self.current;
                        const item = try self.settingValue();
                        if (item.kind == .default) return error.Syntax;
                        value.list_end = element.end + element.suffix;
                    }
                }
                try self.finish();
                return .{ .set = .{ .local = local, .name = name, .value = value } };
            }
            if (try self.takeWord("SHOW")) {
                const name = try self.settingName();
                try self.finish();
                return .{ .show = name };
            }
            if (try self.takeWord("RESET")) {
                if (try self.takeWord("ALL")) {
                    try self.finish();
                    return .{ .reset = null };
                }
                const name = try self.settingName();
                try self.finish();
                return .{ .reset = name };
            }
            return error.UnsupportedStatement;
        }

        fn settingName(self: *Self) Error!ast.SettingName {
            if (self.rawWord("session") and wordIs(self.source, try self.peek(), "authorization")) {
                try self.advance();
                try self.advance();
                return .{ .special = .session_authorization };
            }
            if (try self.takeWord("TIME")) {
                try self.expectWord("ZONE");
                return .{ .special = .time_zone };
            }
            if (try self.takeWord("TRANSACTION")) {
                try self.expectWord("ISOLATION");
                try self.expectWord("LEVEL");
                return .{ .special = .transaction_isolation };
            }
            return .{ .ident = try self.settingLabel() };
        }

        /// A setting name: a word, or a placeholder `prefix.name` of
        /// unquoted words (kept as one identifier span).
        fn settingLabel(self: *Self) Error!ast.Ident {
            var out = try self.label();
            if (out.quoted) return out;
            while (self.isSymbol(.dot)) {
                try self.advance();
                const part = self.current;
                // var_name: ColId parts, quoted ones included (the engine
                // decodes them and checks the custom name).
                if (part.kind != .word and part.kind != .quoted_word) return error.Syntax;
                try self.advance();
                out.span.len = part.end + @intFromBool(part.kind == .quoted_word) - out.span.start;
                out.len = out.span.len;
                if (out.len > config.name_bytes) return error.NameCapacity;
            }
            return out;
        }

        /// `INTERVAL 'text' [field [TO field]]` as a time zone (F761, B11
        /// wave 5, gram.y zone_value): the string and the qualifier's last
        /// field; the engine reads the offset.
        fn zoneInterval(self: *Self) Error!ast.SettingValue {
            try self.advance();
            if (self.current.kind != .string) return error.Syntax;
            var value: ast.SettingValue = .{ .kind = .interval, .quoted = self.current.quoted() };
            try self.advance();
            const first = try self.intervalField();
            var last = first;
            if (first != .none and try self.takeWord("TO")) {
                last = try self.intervalField();
                if (@intFromEnum(last) <= @intFromEnum(first)) return error.Syntax;
            }
            // PostgreSQL: only HOUR, MINUTE or HOUR TO MINUTE (42601).
            if (first != .none and first != .hour and first != .minute) return error.Syntax;
            if (last != .hour and last != .minute and last != .none) return error.Syntax;
            value.interval_field = last;
            return value;
        }

        fn intervalField(self: *Self) Error!ast.IntervalField {
            const fields = [_]struct { []const u8, ast.IntervalField }{ .{ "year", .year }, .{ "month", .month }, .{ "day", .day }, .{ "hour", .hour }, .{ "minute", .minute }, .{ "second", .second } };
            inline for (fields) |entry| {
                if (try self.takeRaw(entry[0])) return entry[1];
            }
            return .none;
        }

        fn settingValue(self: *Self) Error!ast.SettingValue {
            const token = self.current;
            if (token.kind == .word and token.isWord("DEFAULT")) {
                try self.advance();
                return .{ .kind = .default };
            }
            switch (token.kind) {
                .string => {
                    try self.advance();
                    return .{ .kind = .string, .quoted = token.quoted() };
                },
                .word => {
                    try self.advance();
                    return .{ .kind = .word, .span = .{ .start = token.start, .len = token.len } };
                },
                // A quoted identifier ("$user"): its whole text, quotes included.
                .quoted_word => {
                    try self.advance();
                    return .{ .kind = .word, .span = .{ .start = token.start - token.prefix, .len = token.end + token.suffix - (token.start - token.prefix) } };
                },
                .integer, .decimal => {
                    try self.advance();
                    return .{ .kind = .number, .span = .{ .start = token.start, .len = token.end - token.start }, .integer = token.kind == .integer };
                },
                .symbol => if (token.symbol == .minus or token.symbol == .plus) {
                    try self.advance();
                    const number = self.current;
                    if (number.kind != .integer and number.kind != .decimal) return error.Syntax;
                    try self.advance();
                    return .{ .kind = .number, .span = .{ .start = number.start, .len = number.end - number.start }, .number_sign = if (token.symbol == .minus) '-' else '+', .integer = number.kind == .integer };
                },
                else => {},
            }
            return error.Syntax;
        }

        /// transaction_mode [[,] transaction_mode ...]: ISOLATION LEVEL ...,
        /// READ WRITE | READ ONLY, [NOT] DEFERRABLE (gram.y
        /// transaction_mode_list; the last of a repeated mode wins).
        fn transactionModes(self: *Self) Error!ast.Characteristics {
            var out: ast.Characteristics = .{};
            var comma = false;
            while (true) {
                if (self.isWord("ISOLATION")) {
                    out.isolation = try self.isolationClause();
                } else if (self.isWord("READ")) {
                    try self.advance();
                    if (try self.takeRaw("only")) out.read_only = true else if (try self.takeRaw("write")) out.read_only = false else return error.Syntax;
                } else if (try self.takeRaw("deferrable")) {
                    out.deferrable = true;
                } else if (self.isWord("NOT")) {
                    try self.advance();
                    if (!try self.takeRaw("deferrable")) return error.Syntax;
                    out.deferrable = false;
                } else {
                    if (comma) return error.Syntax;
                    return out;
                }
                comma = try self.takeSymbol(.comma);
            }
        }

        // ---- session commands (tx-session lane) --------------------------

        fn sessionCommand(self: *Self) Error!?Ast.SessionCommand {
            if (try self.takeRaw("lock")) return try self.lockTable();
            if (try self.takeRaw("declare")) return try self.declareCursor();
            if (self.rawWord("fetch") or self.rawWord("move")) {
                const move = self.rawWord("move");
                try self.advance();
                return try self.fetchCommand(move);
            }
            if (try self.takeRaw("close")) {
                if (try self.takeWord("ALL")) {
                    try self.finish();
                    return .{ .close = .{ .all = true } };
                }
                const name = try self.identifier();
                try self.finish();
                return .{ .close = .{ .name = name } };
            }
            if (try self.takeRaw("prepare")) return try self.prepareStatement();
            if (try self.takeRaw("execute")) {
                const name = try self.identifier();
                var args: ArgList = .{};
                var count: usize = 0;
                if (try self.takeSymbol(.lparen)) {
                    try self.expressionList(&args);
                    try self.expectSymbol(.rparen);
                    var item = args.head;
                    while (item != ast.none) : (item = self.pool.nodes[item].next) count += 1;
                }
                try self.finish();
                return .{ .execute = .{ .name = name, .args = args.head, .count = count } };
            }
            if (try self.takeRaw("deallocate")) {
                _ = try self.takeRaw("prepare");
                if (try self.takeWord("ALL")) {
                    try self.finish();
                    return .{ .deallocate = .{ .all = true } };
                }
                const name = try self.identifier();
                try self.finish();
                return .{ .deallocate = .{ .name = name } };
            }
            if (try self.takeRaw("load")) {
                if (self.current.kind != .string) return error.Syntax;
                const file = self.current.quoted();
                try self.advance();
                try self.finish();
                return .{ .load = file };
            }
            if (try self.takeRaw("listen")) {
                const name = try self.identifier();
                try self.finish();
                return .{ .listen = name };
            }
            if (try self.takeRaw("discard")) {
                const target: ast.DiscardTarget = if (try self.takeWord("ALL")) .all else if ((try self.takeRaw("temp")) or (try self.takeRaw("temporary"))) .temp else if (try self.takeRaw("plans")) .plans else if (try self.takeRaw("sequences")) .sequences else return error.Syntax;
                try self.finish();
                return .{ .discard = target };
            }
            if (try self.takeRaw("unlisten")) {
                if (try self.takeSymbol(.star)) {
                    try self.finish();
                    return .{ .unlisten = .{ .all = true } };
                }
                const name = try self.identifier();
                try self.finish();
                return .{ .unlisten = .{ .name = name } };
            }
            if (try self.takeRaw("notify")) {
                const channel = try self.identifier();
                var payload: ?lexer.Quoted = null;
                if (try self.takeSymbol(.comma)) {
                    if (self.current.kind != .string) return error.Syntax;
                    payload = self.current.quoted();
                    try self.advance();
                }
                try self.finish();
                return .{ .notify = .{ .channel = channel, .payload = payload } };
            }
            return null;
        }

        /// LOCK [TABLE] [ONLY] name [*] [, ...] [IN lockmode MODE] [NOWAIT]
        fn lockTable(self: *Self) Error!Ast.SessionCommand {
            _ = try self.takeWord("TABLE");
            var out: Ast.SessionCommand = .{ .lock_table = .{} };
            const lock = &out.lock_table;
            while (true) {
                if (lock.count == config.tables) return self.over(.tables, error.TableCapacity);
                const only = try self.takeRaw("only");
                try self.pool.pushTableRef(&lock.tables, try self.qualifiedName(), only);
                _ = try self.takeSymbol(.star);
                lock.count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            if (try self.takeWord("IN")) {
                lock.mode = try self.lockMode();
                if (!try self.takeRaw("mode")) return error.Syntax;
            }
            lock.nowait = try self.takeRaw("nowait");
            try self.finish();
            return out;
        }

        fn lockMode(self: *Self) Error!ast.TableLockMode {
            if (try self.takeRaw("access")) {
                if (try self.takeRaw("share")) return .access_share;
                if (!try self.takeRaw("exclusive")) return error.Syntax;
                return .access_exclusive;
            }
            if (try self.takeRaw("row")) {
                if (try self.takeRaw("share")) return .row_share;
                if (!try self.takeRaw("exclusive")) return error.Syntax;
                return .row_exclusive;
            }
            if (try self.takeRaw("share")) {
                if (try self.takeRaw("update")) {
                    if (!try self.takeRaw("exclusive")) return error.Syntax;
                    return .share_update_exclusive;
                }
                if (try self.takeRaw("row")) {
                    if (!try self.takeRaw("exclusive")) return error.Syntax;
                    return .share_row_exclusive;
                }
                return .share;
            }
            if (try self.takeRaw("exclusive")) return .exclusive;
            return error.Syntax;
        }

        /// DECLARE name [BINARY] [ASENSITIVE|INSENSITIVE] [[NO] SCROLL]
        /// CURSOR [{WITH|WITHOUT} HOLD] FOR query
        fn declareCursor(self: *Self) Error!Ast.SessionCommand {
            const name = try self.identifier();
            var scroll: ?bool = null;
            var binary = false;
            while (true) {
                if (try self.takeRaw("binary")) {
                    binary = true;
                } else if ((try self.takeRaw("insensitive")) or (try self.takeRaw("asensitive"))) {
                    // Materialized cursors are insensitive either way.
                } else if (try self.takeWord("NO")) {
                    if (!try self.takeRaw("scroll")) return error.Syntax;
                    scroll = false;
                } else if (try self.takeRaw("scroll")) {
                    scroll = true;
                } else break;
            }
            if (!try self.takeRaw("cursor")) return error.Syntax;
            var hold = false;
            if (self.isWord("WITH") or self.rawWord("without")) {
                const with = self.isWord("WITH");
                try self.advance();
                if (!try self.takeRaw("hold")) return error.Syntax;
                hold = with;
            }
            if (!try self.takeWord("FOR")) return error.Syntax;
            const body = self.current.start;
            if (!(self.isWord("SELECT") or self.isWord("WITH") or self.isWord("VALUES") or self.isWord("TABLE"))) return error.Syntax;
            var declared: Ast.Statement = undefined;
            try self.topQueryInto(&declared);
            if (self.into_target) |into| {
                // At the IntoClause's table name.
                self.pool.syntax_start = into.name_at;
                self.pool.syntax_end = into.name_at;
                self.pool.syntax_kind = .select_into_here;
                return error.Syntax;
            }
            return .{ .declare = .{ .name = name, .scroll = scroll, .hold = hold, .binary = binary, .body = body } };
        }

        /// FETCH|MOVE [direction] [FROM|IN] name. NEXT/PRIOR/FORWARD/BACKWARD
        /// [count|ALL] are relative row counts; FIRST/LAST/ABSOLUTE/RELATIVE
        /// position the cursor (FIRST = ABSOLUTE 1, LAST = ABSOLUTE -1).
        fn fetchCommand(self: *Self, move: bool) Error!Ast.SessionCommand {
            var direction: ast.FetchDirection = .forward;
            var count: i64 = 1;
            var all = false;
            if (try self.takeRaw("next")) {} else if (try self.takeRaw("prior")) {
                direction = .backward;
            } else if (try self.takeRaw("first")) {
                direction = .absolute;
            } else if (try self.takeRaw("last")) {
                direction = .absolute;
                count = -1;
            } else if (try self.takeRaw("absolute")) {
                direction = .absolute;
                count = try self.signedInteger();
            } else if (try self.takeRaw("relative")) {
                direction = .relative;
                count = try self.signedInteger();
            } else if (try self.takeWord("ALL")) {
                all = true;
            } else if (self.rawWord("forward") or self.rawWord("backward")) {
                if (self.rawWord("backward")) direction = .backward;
                try self.advance();
                if (try self.takeWord("ALL")) all = true else if (self.current.kind == .integer or self.isSymbol(.minus) or self.isSymbol(.plus)) count = try self.signedInteger();
            } else if (self.current.kind == .integer or self.isSymbol(.minus) or self.isSymbol(.plus)) {
                count = try self.signedInteger();
            }
            if (!try self.takeWord("FROM")) _ = try self.takeWord("IN");
            const name = try self.identifier();
            try self.finish();
            return .{ .fetch = .{ .name = name, .direction = direction, .count = count, .all = all, .move = move } };
        }

        /// PREPARE name [(type [, ...])] AS {SELECT|VALUES|INSERT|UPDATE|DELETE|MERGE ...}
        fn prepareStatement(self: *Self) Error!Ast.SessionCommand {
            if (self.isWord("TRANSACTION")) return error.UnsupportedStatement;
            var out: Ast.SessionCommand = .{ .prepare = .{ .name = try self.identifier() } };
            const prepare = &out.prepare;
            if (try self.takeSymbol(.lparen)) {
                while (true) {
                    if (prepare.count == config.statement_parameters) return self.over(.statement_parameters, error.SessionCapacity);
                    // `unknown`: the type is inferred (parse_variable_parameters);
                    // another bare word that is no built-in type keeps its
                    // offset in a typmod below -1 for the engine to report
                    // (typenameTypeId, 42704).
                    if (self.current.kind == .word and !typeWord(self.current) and !(try self.catalogTypeAhead())) {
                        const next = try self.peek();
                        if (!(next.kind == .symbol and (next.symbol == .dot or next.symbol == .lbracket or next.symbol == .lparen))) {
                            const unknown = types.keyword(self.current.raw(self.source), "unknown");
                            prepare.types[prepare.count] = .unknown;
                            prepare.typmods[prepare.count] = if (unknown) -1 else -2 - @as(i32, @intCast(self.current.start));
                            try self.advance();
                            prepare.count += 1;
                            if (!try self.takeSymbol(.comma)) break;
                            continue;
                        }
                    }
                    // regclass[]: an oid[] the engine reads through
                    // regclassin (EXECUTE's arguments).
                    if (self.current.kind == .word and self.current.keyword == .regclass) {
                        const next = try self.peek();
                        if (next.kind == .symbol and next.symbol == .lbracket) {
                            try self.advance();
                            while (try self.takeSymbol(.lbracket)) {
                                if (self.current.kind == .integer) try self.advance();
                                try self.expectSymbol(.rbracket);
                            }
                            prepare.types[prepare.count] = types.arrayType(.oid).?;
                            prepare.typmods[prepare.count] = ast.regclass_typmod;
                            prepare.count += 1;
                            if (!try self.takeSymbol(.comma)) break;
                            continue;
                        }
                    }
                    const spec = try self.typeName();
                    prepare.types[prepare.count] = spec.ty;
                    prepare.typmods[prepare.count] = spec.typmod;
                    prepare.count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            }
            try self.expectWord("AS");
            prepare.body = self.current.start;
            var inner: Ast.Statement = undefined;
            try self.statementInto(&inner);
            switch (inner) {
                .select, .query, .insert, .update, .delete, .merge => {},
                else => return error.Syntax,
            }
            return out;
        }

        /// Two identifiers name the same object (unquoted ones fold case).
        fn sameIdent(self: *const Self, a: ast.Ident, b: ast.Ident) bool {
            if (self.tokens.dialect != .postgres) {
                if (a.len != b.len) return false;
                var left: [config.name_bytes]u8 = undefined;
                var right: [config.name_bytes]u8 = undefined;
                identBytes(self.source, a, &left);
                identBytes(self.source, b, &right);
                return types.same(left[0..a.len], right[0..b.len]);
            }
            const x = a.span.slice(self.source);
            const y = b.span.slice(self.source);
            if (a.quoted != b.quoted or x.len != y.len) return false;
            for (x, y) |left, right| {
                if (a.quoted) {
                    if (left != right) return false;
                } else if (types.lower(left) != types.lower(right)) return false;
            }
            return true;
        }

        /// [ISOLATION LEVEL {READ COMMITTED|READ UNCOMMITTED|REPEATABLE READ|SERIALIZABLE}]
        fn isolationClause(self: *Self) Error!ast.Isolation {
            if (!try self.takeWord("ISOLATION")) return .default;
            try self.expectWord("LEVEL");
            if (try self.takeWord("SERIALIZABLE")) return .serializable;
            if (try self.takeWord("REPEATABLE")) {
                try self.expectWord("READ");
                return .repeatable_read;
            }
            try self.expectWord("READ");
            if (try self.takeWord("COMMITTED")) return .read_committed;
            try self.expectWord("UNCOMMITTED");
            return .read_uncommitted;
        }

        pub const TypeSpec = struct { ty: ast.TypeName, typmod: i32 = -1 };

        fn typeWord(token: Token) bool {
            return switch (token.keyword) {
                .integer, .int, .int4, .bigint, .int8, .smallint, .int2, .boolean, .@"bool", .text, .numeric, .decimal, .real, .float4, .float8, .float, .double, .name, .oid, .date, .timestamp, .timestamptz, .interval, .json, .jsonb, .regclass, .regtype, .regnamespace, .regproc, .regprocedure, .regrole => true,
                .varchar, .character, .char, .bpchar, .uuid, .bytea, .time, .timetz, .bit, .varbit, .money => true,
                .pg_lsn, .xid8, .int4range, .int8range, .numrange, .daterange, .tsrange, .tstzrange, .inet, .cidr, .macaddr, .point, .box, .xml, .jsonpath, .tsvector, .tsquery => true,
                .void, .macaddr8, .lseg, .line, .path, .polygon, .circle => true,
                .int4multirange, .int8multirange, .nummultirange, .datemultirange, .tsmultirange, .tstzmultirange => true,
                .national, .nchar => true,
                .refcursor => true,
                else => false,
            };
        }

        fn typmodNumber(self: *Self) Error!i32 {
            var negative = false;
            if (try self.takeSymbol(.minus)) negative = true;
            // gram.y's Iconst: any int4; the type checks its own range
            // (numeric(100001) is 22023, not 42601; B12 wave 7, RB-35).
            if (self.current.kind != .integer or self.current.integer > 2147483647) return error.Syntax;
            const value: i32 = @intCast(self.current.integer);
            try self.advance();
            return if (negative) -value else value;
        }

        /// `(p)` timestamp precision: 0..6, larger values clamp to 6 as
        /// PostgreSQL does (it also warns).
        fn precision(self: *Self) Error!i32 {
            if (!try self.takeSymbol(.lparen)) return -1;
            const value = try self.typmodNumber();
            try self.expectSymbol(.rparen);
            if (value < 0) return error.InvalidParameterValue;
            return @min(value, 6);
        }

        /// INTERVAL's `(p)` or field qualifier (gram.y opt_interval): the
        /// INTERVAL typmod, -1 without one.
        fn intervalTypmod(self: *Self) Error!i32 {
            if (self.isSymbol(.lparen)) {
                try self.advance();
                const value = try self.intervalPrecision();
                try self.expectSymbol(.rparen);
                return try intervalModifier(interval_text.full_range, value);
            }
            return self.intervalQualifier();
        }

        /// The Iconst of INTERVAL(p) / SECOND(p) (a sign is 42601).
        fn intervalPrecision(self: *Self) Error!i32 {
            if (self.current.kind != .integer or self.current.integer > 2147483647) return error.Syntax;
            const value: i32 = @intCast(self.current.integer);
            try self.advance();
            return value;
        }

        fn intervalFieldMask(token: Token, source: []const u8) ?i32 {
            if (token.kind != .word) return null;
            const word = token.raw(source);
            if (types.keyword(word, "year")) return interval_text.mask_year;
            if (types.keyword(word, "month")) return interval_text.mask_month;
            if (types.keyword(word, "day")) return interval_text.mask_day;
            if (types.keyword(word, "hour")) return interval_text.mask_hour;
            if (types.keyword(word, "minute")) return interval_text.mask_minute;
            if (types.keyword(word, "second")) return interval_text.mask_second;
            return null;
        }

        /// intervaltypmodin: a negative precision is 22023; above 6 it is
        /// reduced to 6 (PostgreSQL warns).
        fn intervalModifier(range: i32, digits: ?i32) Error!i32 {
            const value = digits orelse return interval_text.typmod(interval_text.full_precision, range);
            if (value < 0) return error.InvalidParameterValue;
            return interval_text.typmod(@min(value, interval_text.max_precision), range);
        }

        /// YEAR | MONTH | DAY | HOUR | MINUTE | SECOND[(p)] | YEAR TO MONTH |
        /// DAY TO {HOUR | MINUTE | SECOND[(p)]} | HOUR TO {MINUTE |
        /// SECOND[(p)]} | MINUTE TO SECOND[(p)], or nothing (-1).
        fn intervalQualifier(self: *Self) Error!i32 {
            const first = intervalFieldMask(self.current, self.source) orelse return -1;
            try self.advance();
            var range = first;
            var last = first;
            if (try self.takeRaw("to")) {
                last = intervalFieldMask(self.current, self.source) orelse return error.Syntax;
                try self.advance();
                const M = interval_text;
                range = switch (first) {
                    M.mask_year => if (last == M.mask_month) M.mask_year | M.mask_month else return error.Syntax,
                    M.mask_day => switch (last) {
                        M.mask_hour => M.mask_day | M.mask_hour,
                        M.mask_minute => M.mask_day | M.mask_hour | M.mask_minute,
                        M.mask_second => M.mask_day | M.mask_hour | M.mask_minute | M.mask_second,
                        else => return error.Syntax,
                    },
                    M.mask_hour => switch (last) {
                        M.mask_minute => M.mask_hour | M.mask_minute,
                        M.mask_second => M.mask_hour | M.mask_minute | M.mask_second,
                        else => return error.Syntax,
                    },
                    M.mask_minute => if (last == M.mask_second) M.mask_minute | M.mask_second else return error.Syntax,
                    else => return error.Syntax,
                };
            }
            var digits: ?i32 = null;
            if (last == interval_text.mask_second and self.isSymbol(.lparen)) {
                try self.advance();
                digits = try self.intervalPrecision();
                try self.expectSymbol(.rparen);
            }
            return try intervalModifier(range, digits);
        }

        /// `(n)` of a character type: an unsigned integer constant (a sign
        /// is a syntax error), 1..10485760 (22023 otherwise). Without it,
        /// CHARACTER means CHARACTER(1) and VARCHAR/BPCHAR are unlimited.
        fn characterLength(self: *Self, default_one: bool) Error!i32 {
            if (!try self.takeSymbol(.lparen)) return if (default_one) character.typmodOf(1) else -1;
            if (self.current.kind != .integer) return error.Syntax;
            const length = self.current.integer;
            try self.advance();
            try self.expectSymbol(.rparen);
            return character.typmodOf(length);
        }

        /// `(n)` of BIT/VARBIT (typmod n, 1..83886080); BIT means BIT(1).
        fn bitLength(self: *Self, default_one: bool) Error!i32 {
            if (!try self.takeSymbol(.lparen)) return if (default_one) 1 else -1;
            if (self.current.kind != .integer) return error.Syntax;
            const length = self.current.integer;
            try self.advance();
            try self.expectSymbol(.rparen);
            return bit_string.typmodOf(length);
        }

        /// A type name with an optional array suffix: `[]`, `[n]` (repeated;
        /// sizes and dimensions are ignored) or `ARRAY [n]`.
        fn internalCharName(self: *const Self) bool {
            return self.mode == .standard and self.tokens.dialect == .postgres and
                self.current.kind == .quoted_word and types.same(
                    self.source[self.current.start..self.current.end], "char",
                );
        }

        fn internalCharQualifier(self: *Self) Error!bool {
            if (self.mode != .standard or self.tokens.dialect != .postgres or !self.rawWord("pg_catalog")) return false;
            const next = try self.peek();
            if (next.kind != .symbol or next.symbol != .dot) return false;
            var lookahead = self.after_peek;
            const type_name = try lookahead.next();
            return wordIs(self.source, type_name, "char") or
                (type_name.kind == .quoted_word and types.same(type_name.raw(self.source), "char"));
        }

        fn internalCharLiteral(self: *Self) Error!bool {
            if (self.internalCharName()) return (try self.peek()).kind == .string;
            if (!(try self.internalCharQualifier())) return false;
            var lookahead = self.after_peek;
            _ = try lookahead.next();
            return (try lookahead.next()).kind == .string;
        }

        fn catalogRegTypmod(name: []const u8) ?i32 {
            if (types.same(name, "regclass")) return ast.regclass_typmod;
            if (types.same(name, "regnamespace")) return ast.regnamespace_typmod;
            if (types.same(name, "regprocedure")) return ast.regprocedure_typmod;
            if (types.same(name, "regrole")) return ast.regrole_typmod;
            if (types.same(name, "regtype")) return ast.regtype_typmod;
            if (types.same(name, "regoper")) return ast.regoper_typmod;
            if (types.same(name, "regoperator")) return ast.regoperator_typmod;
            if (types.same(name, "regcollation")) return ast.regcollation_typmod;
            if (types.same(name, "regconfig")) return ast.regconfig_typmod;
            if (types.same(name, "regdictionary")) return ast.regdictionary_typmod;
            return null;
        }

        fn catalogQualifierAhead(self: *Self) Error!bool {
            if (!(self.rawWord("pg_catalog") or
                (self.current.kind == .quoted_word and types.same(self.current.raw(self.source), "pg_catalog")))) return false;
            const next = try self.peek();
            return next.kind == .symbol and next.symbol == .dot;
        }

        fn catalogTypeAhead(self: *Self) Error!bool {
            if (self.mode != .standard or self.tokens.dialect != .postgres) return false;
            if (try self.catalogQualifierAhead()) return true;
            if (catalogPlainWord(self.source, self.current)) return true;
            // An unquoted pg_type array name (`_int4`, `_text`): the array
            // type, as PostgreSQL's catalog lookup finds it (jsontext), only
            // when it names an array (types); vector types' names (types).
            if (self.current.kind == .word) {
                const raw = self.current.raw(self.source);
                if (vectorTypmod(raw) != null) return true;
                if (raw.len < 2 or raw[0] != '_' or raw.len > 63) return false;
                var lowered: [63]u8 = undefined;
                for (raw, 0..) |byte, index| lowered[index] = types.lower(byte);
                const data_type = types.typeByCatalogName(lowered[0..raw.len]) orelse return false;
                return types.isArray(types.typeOfData(data_type));
            }
            if (self.current.kind != .quoted_word) return false;
            const name = self.current.raw(self.source);
            return catalogRegTypmod(name) != null or vectorTypmod(name) != null or types.typeByCatalogName(name) != null;

        }

        /// int2vector / oidvector: int2[] / oid[] marked by their typmod.
        fn vectorTypmod(name: []const u8) ?i32 {
            if (types.same(name, "int2vector")) return ast.int2vector_typmod;
            if (types.same(name, "oidvector")) return ast.oidvector_typmod;
            return null;
        }

        /// Catalog types without a keyword of their own, written bare
        /// (xid, tid, pg_snapshot, txid_snapshot, aclitem).
        fn catalogPlainWord(source: []const u8, token: Token) bool {
            if (token.kind != .word or token.keyword != .none) return false;
            const raw = token.raw(source);
            return types.keyword(raw, "xid") or types.keyword(raw, "tid") or types.keyword(raw, "pg_snapshot") or types.keyword(raw, "txid_snapshot") or types.keyword(raw, "aclitem") or
                types.keyword(raw, "regoper") or types.keyword(raw, "regoperator") or types.keyword(raw, "regcollation") or
                types.keyword(raw, "regconfig") or types.keyword(raw, "regdictionary");
        }

        fn catalogScalarType(self: *Self, name: []const u8) Error!TypeSpec {
            if (catalogRegTypmod(name)) |typmod| return .{ .ty = .oid, .typmod = typmod };
            if (vectorTypmod(name)) |typmod| return .{ .ty = types.arrayType(if (typmod == ast.oidvector_typmod) .oid else .int2).?, .typmod = typmod };
            const data_type = types.typeByCatalogName(name) orelse return error.UndefinedObject;
            const base_type = types.typeOfData(types.elementData(data_type) orelse data_type);
            const typmod: i32 = switch (base_type) {
                .numeric => try self.numericModifier(),
                .varchar, .bpchar => try self.characterLength(false),
                .bit, .varbit => try self.bitLength(false),
                .time, .timetz, .timestamp, .timestamptz => try self.precision(),
                else => -1,
            };
            return .{ .ty = types.typeOfData(data_type), .typmod = typmod };
        }

        fn typeName(self: *Self) Error!TypeSpec {
            if (try self.catalogTypeAhead()) {
                if (try self.catalogQualifierAhead()) {
                    try self.advance();
                    try self.expectSymbol(.dot);
                }
                const ident = try self.label();
                var buffer: [64]u8 = undefined;
                const name = identText(self.source, ident, &buffer) orelse return error.UndefinedObject;
                return self.typeArraySuffix(try self.catalogScalarType(name));
            }
            return self.typeArraySuffix(try self.scalarTypeName());
        }

        fn typeArraySuffix(self: *Self, scalar: TypeSpec) Error!TypeSpec {
            var spec = scalar;
            var array = false;
            while (self.isSymbol(.lbracket)) {
                try self.advance();
                if (self.current.kind == .integer) try self.advance();
                try self.expectSymbol(.rbracket);
                array = true;
            }
            if (!array and self.rawWord("array")) {
                try self.advance();
                if (try self.takeSymbol(.lbracket)) {
                    if (self.current.kind != .integer) return error.Syntax;
                    try self.advance();
                    try self.expectSymbol(.rbracket);
                }
                array = true;
            }
            if (array) {
                // regtype[] has an element type of its own (`{text,date}`).
                if (spec.typmod == ast.regtype_typmod) spec = .{ .ty = .regtype };
                if (ast.regKind(spec.typmod) != .none) return error.UnsupportedStatement;
                // int2vector[] / oidvector[]: arrays of the vectors' text
                // forms, marked by the vector's typmod.
                if (spec.typmod == ast.int2vector_typmod or spec.typmod == ast.oidvector_typmod) spec.ty = types.arrayType(.text).?;
                if (!types.isArray(spec.ty)) spec.ty = types.arrayType(spec.ty) orelse return if (spec.ty == .void) error.UndefinedObject else error.Syntax;
            }
            return spec;
        }

        fn numericModifier(self: *Self) Error!i32 {
            if (!try self.takeSymbol(.lparen)) return -1;
            const precision_digits = try self.typmodNumber();
            const scale = if (try self.takeSymbol(.comma)) try self.typmodNumber() else 0;
            try self.expectSymbol(.rparen);
            return numeric.Ops(config.numeric_digits).encodeTypmod(precision_digits, scale);
        }

        fn scalarTypeName(self: *Self) Error!TypeSpec {
            const word = self.current;
            if (word.kind != .word or !typeWord(word)) return error.Syntax;
            try self.advance();
            return switch (word.keyword) {
                .integer, .int, .int4 => .{ .ty = .int4 },
                .bigint, .int8 => .{ .ty = .int8 },
                .smallint, .int2 => .{ .ty = .int2 },
                .boolean, .@"bool" => .{ .ty = .boolean },
                .text => .{ .ty = .text },
                .name => .{ .ty = .name },
                .oid => .{ .ty = .oid },
                .real, .float4 => .{ .ty = .float4 },
                .float8 => .{ .ty = .float8 },
                .double => blk: {
                    try self.expectWord("PRECISION");
                    break :blk .{ .ty = .float8 };
                },
                .float => blk: {
                    if (!try self.takeSymbol(.lparen)) break :blk .{ .ty = .float8 };
                    const bits = try self.typmodNumber();
                    try self.expectSymbol(.rparen);
                    if (bits < 1 or bits > 53) return error.InvalidParameterValue;
                    break :blk .{ .ty = if (bits <= 24) .float4 else .float8 };
                },
                .numeric, .decimal => .{ .ty = .numeric, .typmod = try self.numericModifier() },
                .date => .{ .ty = .date },
                .timestamp => blk: {
                    const p = try self.precision();
                    var zoned = false;
                    if (try self.takeWord("WITH")) {
                        try self.expectWord("TIME");
                        try self.expectWord("ZONE");
                        zoned = true;
                    } else if (try self.takeWord("WITHOUT")) {
                        try self.expectWord("TIME");
                        try self.expectWord("ZONE");
                    }
                    break :blk .{ .ty = if (zoned) .timestamptz else .timestamp, .typmod = p };
                },
                .timestamptz => .{ .ty = .timestamptz, .typmod = try self.precision() },
                .interval => .{ .ty = .interval, .typmod = try self.intervalTypmod() },
                .json => .{ .ty = .json },
                .jsonb => .{ .ty = .jsonb },
                .regproc => .{ .ty = .regproc },
                .regclass => .{ .ty = .oid, .typmod = ast.regclass_typmod },
                .regnamespace => .{ .ty = .oid, .typmod = ast.regnamespace_typmod },
                .regprocedure => .{ .ty = .oid, .typmod = ast.regprocedure_typmod },
                .regrole => .{ .ty = .oid, .typmod = ast.regrole_typmod },
                .regtype => .{ .ty = .oid, .typmod = ast.regtype_typmod },
                .varchar => .{ .ty = .varchar, .typmod = try self.characterLength(false) },
                .bpchar => .{ .ty = .bpchar, .typmod = try self.characterLength(false) },
                .uuid => .{ .ty = .uuid },
                .bytea => .{ .ty = .bytea },
                .time => blk: {
                    const p = try self.precision();
                    var zoned = false;
                    if (try self.takeWord("WITH")) {
                        try self.expectWord("TIME");
                        try self.expectWord("ZONE");
                        zoned = true;
                    } else if (try self.takeWord("WITHOUT")) {
                        try self.expectWord("TIME");
                        try self.expectWord("ZONE");
                    }
                    break :blk .{ .ty = if (zoned) .timetz else .time, .typmod = p };
                },
                .timetz => .{ .ty = .timetz, .typmod = try self.precision() },
                .bit => blk: {
                    const varying = try self.takeWord("VARYING");
                    break :blk .{ .ty = if (varying) .varbit else .bit, .typmod = try self.bitLength(!varying) };
                },
                .varbit => .{ .ty = .varbit, .typmod = try self.bitLength(false) },
                .money => .{ .ty = .money },
                .pg_lsn => .{ .ty = .pg_lsn },
                .xid8 => .{ .ty = .xid8 },
                .int4range => .{ .ty = .int4range },
                .int8range => .{ .ty = .int8range },
                .numrange => .{ .ty = .numrange },
                .daterange => .{ .ty = .daterange },
                .tsrange => .{ .ty = .tsrange },
                .tstzrange => .{ .ty = .tstzrange },
                .inet => .{ .ty = .inet },
                .cidr => .{ .ty = .cidr },
                .macaddr => .{ .ty = .macaddr },
                .point => .{ .ty = .point },
                .box => .{ .ty = .box },
                .xml => .{ .ty = .xml },
                .jsonpath => .{ .ty = .jsonpath },
                .refcursor => .{ .ty = .refcursor },
                .tsvector => .{ .ty = .tsvector },
                .tsquery => .{ .ty = .tsquery },
                .void => .{ .ty = .void },
                .macaddr8 => .{ .ty = .macaddr8 },
                .lseg => .{ .ty = .lseg },
                .line => .{ .ty = .line },
                .path => .{ .ty = .path },
                .polygon => .{ .ty = .polygon },
                .circle => .{ .ty = .circle },
                .int4multirange => .{ .ty = .int4multirange },
                .int8multirange => .{ .ty = .int8multirange },
                .nummultirange => .{ .ty = .nummultirange },
                .datemultirange => .{ .ty = .datemultirange },
                .tsmultirange => .{ .ty = .tsmultirange },
                .tstzmultirange => .{ .ty = .tstzmultirange },
                .character, .char, .nchar => blk: {
                    const varying = try self.takeWord("VARYING");
                    break :blk .{ .ty = if (varying) .varchar else .bpchar, .typmod = try self.characterLength(!varying) };
                },
                // NATIONAL CHARACTER / NATIONAL CHAR [VARYING] (F421).
                .national => blk: {
                    if (!try self.takeWord("CHARACTER")) try self.expectWord("CHAR");
                    const varying = try self.takeWord("VARYING");
                    break :blk .{ .ty = if (varying) .varchar else .bpchar, .typmod = try self.characterLength(!varying) };
                },
                else => unreachable,
            };
        }

        /// A signed integer option value.
        fn signedInteger(self: *Self) Error!i64 {
            const negative = try self.takeSymbol(.minus);
            if (!negative) _ = try self.takeSymbol(.plus);
            if (self.current.kind == .decimal) return error.NumericValueOutOfRange;
            if (self.current.kind != .integer) return error.Syntax;
            const magnitude = self.current.integer;
            try self.advance();
            if (negative) {
                if (magnitude > 9223372036854775808) return error.NumericValueOutOfRange;
                return if (magnitude == 9223372036854775808) -0x7fffffffffffffff - 1 else -@as(i64, @intCast(magnitude));
            }
            if (magnitude > 9223372036854775807) return error.NumericValueOutOfRange;
            return @intCast(magnitude);
        }

        /// Sequence options (CREATE SEQUENCE and identity specifications).
        fn sequenceOptions(self: *Self, out: *sequence.Options, ownership: ?*?Ast.SequenceOwner) Error!void {
            var seen:u16=0;
            while (true) {
                var option:u16=0;
                if (try self.takeWord("INCREMENT")) {
                    option=1;
                    _ = try self.takeWord("BY");
                    out.increment = try self.signedInteger();
                } else if (try self.takeWord("MINVALUE")) {
                    option=2;
                    out.min = try self.signedInteger();
                } else if (try self.takeWord("MAXVALUE")) {
                    option=4;
                    out.max = try self.signedInteger();
                } else if (try self.takeWord("START")) {
                    option=8;
                    _ = try self.takeWord("WITH");
                    out.start = try self.signedInteger();
                } else if (try self.takeWord("CACHE")) {
                    option=16;
                    out.cache = try self.signedInteger();
                } else if (try self.takeWord("CYCLE")) {
                    option=32;
                    out.cycle = true;
                    out.cycle_set = true;
                } else if (self.mode == .standard and try self.takeRaw("restart")) {
                    option=128;
                    out.restart = true;
                    if (try self.takeWord("WITH")) {
                        out.restart_value = try self.signedInteger();
                    } else if (self.current.kind == .integer or (self.current.kind == .symbol and (self.current.symbol == .minus or self.current.symbol == .plus))) {
                        out.restart_value = try self.signedInteger();
                    }
                } else if (try self.takeWord("NO")) {
                    if (try self.takeWord("MINVALUE")) {
                        option=2;
                        out.min = null;
                        out.no_min = true;
                    } else if (try self.takeWord("MAXVALUE")) {
                        option=4;
                        out.max = null;
                        out.no_max = true;
                    } else {
                        try self.expectWord("CYCLE");
                        option=32;
                        out.cycle = false;
                        out.cycle_set = true;
                    }
                } else if (try self.takeWord("AS")) {
                    option=64;
                    if (self.current.kind == .word and !typeWord(self.current) and !(try self.catalogTypeAhead()) and self.current.len <= std.math.maxInt(u16)) {
                        const next = try self.peek();
                        if (!(next.kind == .symbol and next.symbol == .dot)) {
                            out.unknown_type_at = @intCast(self.current.start);
                            out.unknown_type_len = @intCast(self.current.len);
                        }
                    }
                    const spec: TypeSpec = if (out.unknown_type_len != 0) blk: {
                        try self.advance();
                        break :blk .{ .ty = .unknown };
                    } else try self.typeName();
                    out.type_oid = switch (spec.ty) {
                        .int2 => 21,
                        .int4 => 23,
                        .int8 => 20,
                        // Type validity is semantic: an existing conditional
                        // creation skips option validation before resolve().
                        else => 0xffffffff,
                    };
                } else if (ownership != null and try self.takeRaw("owned")) {
                    option = 256;
                    try self.expectWord("BY");
                    ownership.?.* = try self.sequenceOwner();
                } else return;
                if(seen&option!=0) out.duplicate_options=true;
                seen|=option;
            }
        }

        fn sequenceOwner(self: *Self) Error!Ast.SequenceOwner {
            if (try self.takeRaw("none")) return .{};
            const first = try self.identifier();
            // A single name other than NONE: "invalid OWNED BY option"
            // (process_owned_by), raised when the statement binds.
            if (!self.isSymbol(.dot)) return .{ .table = .{ .name = first }, .invalid = true };
            try self.expectSymbol(.dot);
            const second = try self.identifier();
            return if (try self.takeSymbol(.dot))
                .{ .table = .{ .schema = first, .name = second }, .column = try self.identifier() }
            else
                .{ .table = .{ .name = first }, .column = second };
        }

        fn ifNotExists(self: *Self) Error!bool {
            if (self.mode != .standard or !self.rawWord("if") or !(try self.peek()).isWord("NOT")) return false;
            try self.advance();
            try self.expectWord("NOT");try self.expectWord("EXISTS");return true;
        }

        fn createSequence(self: *Self) Error!Ast.CreateSequence {
            const conditional = try self.ifNotExists();
            var out: Ast.CreateSequence = .{ .name = try self.qualifiedName(), .if_not_exists = conditional };
            try self.sequenceOptions(&out.options, &out.owned_by);
            // CREATE UNLOGGED SEQUENCE (RELPERSISTENCE_UNLOGGED).
            if (self.unlogged_prefix) out.persistence = 'u';
            try self.finish();
            return out;
        }

        /// Source text from `start` to the current token (exclusive), trimmed.
        fn spanTo(self: *const Self, start: usize) ast.Span {
            var end = self.current.start;
            if (self.current.kind == .end) end = self.source.len;
            if (self.current.kind == .string or self.current.kind == .quoted_word) end -= self.current.prefix;
            while (end > start and (self.source[end - 1] == ' ' or self.source[end - 1] == '\t' or self.source[end - 1] == '\r' or self.source[end - 1] == '\n')) end -= 1;
            return .{ .start = start, .len = end - start };
        }

        /// Stored definitions are reparsed in standard mode during evaluation
        /// and recovery. Admit dialect-only syntax in live statements without
        /// storing raw text that the shared definition reader cannot parse.
        fn storedSpan(self: *const Self, start: usize) Error!ast.Span {
            const span = self.spanTo(start);
            if (self.last_native_syntax) |position| {
                if (position >= start and position < start + span.len) return error.UnsupportedStatement;
            }
            return span;
        }

        fn tokenStart(self: *const Self) usize {
            return if (self.current.kind == .string or self.current.kind == .quoted_word) self.current.start - self.current.prefix else self.current.start;
        }

        /// Constraint list filled by CREATE TABLE or ALTER TABLE ADD.
        const ConstraintSink = struct { items: []Ast.ConstraintDef, count: *usize };

        fn pushConstraint(self: *Self, sink: ConstraintSink, definition: Ast.ConstraintDef) Error!void {
            if (sink.count.* == sink.items.len) return self.over(.table_constraints, error.ColumnCapacity);
            sink.items[sink.count.*] = definition;
            sink.count.* += 1;
        }

        /// `(expr) [NO INHERIT]` after CHECK.
        fn checkConstraint(self: *Self, name: ?ast.Ident) Error!Ast.ConstraintDef {
            try self.expectSymbol(.lparen);
            const start = self.tokenStart();
            const node = try self.expression();
            var out: Ast.ConstraintDef = .{ .name = name, .kind = .check, .node = node };
            out.expression = try self.storedSpan(start);
            try self.expectSymbol(.rparen);
            if (self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit")) {
                try self.advance();
                try self.advance();
                out.no_inherit = true;
            }
            return out;
        }

        /// `[NULLS [NOT] DISTINCT]` after UNIQUE; true for NOT DISTINCT.
        fn nullsDistinct(self: *Self) Error!bool {
            if (!try self.takeWord("NULLS")) return false;
            const not_distinct = try self.takeWord("NOT");
            try self.expectWord("DISTINCT");
            return not_distinct;
        }

        /// A table-level UNIQUE / PRIMARY KEY's `INCLUDE (column, ...)`.
        fn includeColumns(self: *Self, out: *Ast.ConstraintDef) Error!void {
            if (!try self.takeRaw("include")) return;
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.includes.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                try self.pool.pushName(&out.includes, try self.identifier(), 0);
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// `(column, ...)` of a table-level UNIQUE or PRIMARY KEY.
        fn keyColumns(self: *Self, out: *Ast.ConstraintDef) Error!void {
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                // FOREIGN KEY (..., PERIOD column) (PostgreSQL 18).
                if (out.kind == .foreign and out.columns.len != 0 and self.rawWord("period")) {
                    try self.advance();
                    out.period = true;
                    try self.pool.pushName(&out.columns, try self.identifier(), 0);
                    break;
                }
                try self.pool.pushName(&out.columns, try self.identifier(), 0);
                // PRIMARY KEY / UNIQUE (..., column WITHOUT OVERLAPS).
                if ((out.kind == .primary or out.kind == .unique) and self.rawWord("without") and wordIs(self.source, try self.peek(), "overlaps")) {
                    try self.advance();
                    try self.advance();
                    out.without_overlaps = true;
                    break;
                }
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// A table constraint element ([CONSTRAINT name] CHECK (...) |
        /// UNIQUE [NULLS [NOT] DISTINCT] (...) | PRIMARY KEY (...)), or null
        /// when the element is a column definition.
        /// A table constraint, then NOT VALID (ddl-dml, wave 4).
        fn tableConstraint(self: *Self) Error!?Ast.ConstraintDef {
            var out = (try self.tableConstraintBody()) orelse return null;
            try self.constraintAttributes(&out);
            return out;
        }

        /// [NOT] ENFORCED and NOT VALID after a constraint, in any order;
        /// enforceability is for CHECK and FOREIGN KEY only (42601).
        fn constraintAttributes(self: *Self, out: *Ast.ConstraintDef) Error!void {
            var enforced_seen = false;
            while (true) {
                const at = self.here();
                if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "valid")) {
                    try self.advance();
                    try self.advance();
                    out.not_valid = true;
                } else if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "enforced")) {
                    if (out.kind != .check and out.kind != .foreign) return self.syntaxMessage(at, "misplaced NOT ENFORCED clause", .{});
                    if (enforced_seen) return self.syntaxMessage(at, "multiple ENFORCED/NOT ENFORCED clauses not allowed", .{});
                    enforced_seen = true;
                    try self.advance();
                    try self.advance();
                    out.not_enforced = true;
                } else if (self.rawWord("enforced")) {
                    if (out.kind != .check and out.kind != .foreign) return self.syntaxMessage(at, "misplaced ENFORCED clause", .{});
                    if (enforced_seen) return self.syntaxMessage(at, "multiple ENFORCED/NOT ENFORCED clauses not allowed", .{});
                    enforced_seen = true;
                    try self.advance();
                    out.not_enforced = false;
                } else if (self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit") and out.kind == .check) {
                    try self.advance();
                    try self.advance();
                    out.no_inherit = true;
                } else return;
            }
        }

        /// A column constraint's [NOT] ENFORCED.
        fn enforceability(self: *Self, out: *Ast.ConstraintDef) Error!void {
            var seen = false;
            while (true) {
                const at = self.here();
                const not = self.isWord("NOT") and wordIs(self.source, try self.peek(), "enforced");
                if (!not and !self.rawWord("enforced")) return;
                if (seen) return self.syntaxMessage(at, "multiple ENFORCED/NOT ENFORCED clauses not allowed", .{});
                seen = true;
                if (not) try self.advance();
                try self.advance();
                out.not_enforced = not;
            }
        }

        fn tableConstraintBody(self: *Self) Error!?Ast.ConstraintDef {
            if (self.mode != .standard) return null;
            var name: ?ast.Ident = null;
            if (try self.takeWord("CONSTRAINT")) {
                name = try self.identifier();
            } else {
                const next = try self.peek();
                const paren = next.kind == .symbol and next.symbol == .lparen;
                const starts = (self.rawWord("check") and paren) or (self.rawWord("unique") and (paren or next.isWord("NULLS") or next.isWord("USING"))) or self.isWord("PRIMARY") or
                    (self.rawWord("foreign") and next.isWord("KEY")) or (self.isWord("EXCLUDE") and (paren or next.isWord("USING"))) or
                    (self.isWord("NOT") and next.isWord("NULL"));
                if (!starts) return null;
            }
            if (try self.takeRaw("check")) return try self.checkConstraint(name);
            // [CONSTRAINT name] NOT NULL column [NO INHERIT].
            if (try self.takeWord("NOT")) {
                try self.expectWord("NULL");
                var out: Ast.ConstraintDef = .{ .name = name, .kind = .check, .not_null_column = try self.identifier() };
                if (self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit")) {
                    try self.advance();
                    try self.advance();
                    out.no_inherit = true;
                }
                return out;
            }
            if (try self.takeRaw("unique")) {
                var out: Ast.ConstraintDef = .{ .name = name, .kind = .unique };
                if (try self.existingIndex(&out)) return out;
                out.nulls_not_distinct = try self.nullsDistinct();
                try self.keyColumns(&out);
                try self.includeColumns(&out);
                try self.deferrability(&out);
                return out;
            }
            if (try self.takeWord("PRIMARY")) {
                try self.expectWord("KEY");
                var out: Ast.ConstraintDef = .{ .name = name, .kind = .primary };
                if (try self.existingIndex(&out)) return out;
                try self.keyColumns(&out);
                try self.includeColumns(&out);
                try self.deferrability(&out);
                return out;
            }
            if (try self.takeRaw("foreign")) {
                try self.expectWord("KEY");
                var out: Ast.ConstraintDef = .{ .name = name, .kind = .foreign };
                try self.keyColumns(&out);
                if (!try self.takeRaw("references")) return error.Syntax;
                try self.references(&out);
                return out;
            }
            if (try self.takeWord("EXCLUDE")) {
                var out: Ast.ConstraintDef = .{ .name = name, .kind = .exclusion };
                if (try self.takeWord("USING")) {
                    const ident = try self.identifier();
                    var buffer: [64]u8 = undefined;
                    const method = identText(self.source, ident, &buffer) orelse return error.UndefinedObject;
                    if (types.same(method, "hash")) out.method = 0x81 else {
                        const known = index_catalog.methodByName(method) orelse return error.UndefinedObject;
                        // amgettuple: gin and brin have none (DefineIndex).
                        if (known == .gin or known == .brin) return error.UnsupportedStatement;
                        out.method = @intFromEnum(known) + 1;
                    }
                }
                try self.expectSymbol(.lparen);
                while (true) {
                    if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    // ExclusionConstraintElem: an index_elem WITH operator.
                    const open_at = self.tokenStart();
                    var tag: u8 = 0;
                    const column: ast.Ident = element: {
                        const next = try self.peek();
                        if (try self.takeSymbol(.lparen)) {
                            const start = self.tokenStart();
                            _ = try self.expression();
                            var span = try self.storedSpan(start);
                            try self.expectSymbol(.rparen);
                            if (self.rawWord("collate")) {
                                try self.advance();
                                _ = try self.collationName();
                                span = try self.storedSpan(open_at);
                            }
                            tag = 0x80;
                            break :element .{ .span = span, .len = span.len };
                        }
                        if (self.current.kind == .word and next.kind == .symbol and next.symbol == .lparen) {
                            _ = try self.expression();
                            const span = try self.storedSpan(open_at);
                            tag = 0x80;
                            break :element .{ .span = span, .len = span.len };
                        }
                        const ident = try self.identifier();
                        if (self.rawWord("collate")) {
                            try self.advance();
                            const value = try self.collationName();
                            if (value.state != .explicit or value.value != collation_module.default_oid) {
                                const span = try self.storedSpan(open_at);
                                tag = 0x80;
                                break :element .{ .span = span, .len = span.len };
                            }
                        }
                        break :element ident;
                    };
                    // An operator class: none is stored for a constraint.
                    if (!self.isWord("WITH") and (self.current.kind == .word or self.current.kind == .quoted_word)) return error.UnsupportedStatement;
                    try self.expectWord("WITH");
                    const operator: u8 = if (try self.takeSymbol(.eq)) 1 else if (try self.takeSymbol(.overlap)) 2 else if (try self.takeSymbol(.adjacent)) 3 else return error.UnsupportedStatement;
                    try self.pool.pushName(&out.columns, column, operator | tag);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                try self.includeColumns(&out);
                if (try self.takeWord("WHERE")) {
                    try self.expectSymbol(.lparen);
                    const start = self.tokenStart();
                    out.node = try self.expression();
                    out.expression = try self.storedSpan(start);
                    try self.expectSymbol(.rparen);
                }
                try self.deferrability(&out);
                return out;
            }
            return error.Syntax;
        }

        /// UNIQUE / PRIMARY KEY USING INDEX name (gram.y ExistingIndex, ALTER
        /// TABLE ADD only): the index name is the only `includes` entry and
        /// `columns` stays empty (Ast.ConstraintDef.usingIndex).
        fn existingIndex(self: *Self, out: *Ast.ConstraintDef) Error!bool {
            if (!(self.isWord("USING") and wordIs(self.source, try self.peek(), "index"))) return false;
            try self.advance();
            try self.advance();
            try self.pool.pushName(&out.includes, try self.identifier(), 0);
            try self.deferrability(out);
            return true;
        }

        /// [NOT] DEFERRABLE [INITIALLY DEFERRED | IMMEDIATE], in any order.
        fn deferrability(self: *Self, out: *Ast.ConstraintDef) Error!void {
            while (true) {
                if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "deferrable")) {
                    try self.advance();
                    try self.advance();
                    out.deferrable = false;
                } else if (try self.takeRaw("deferrable")) {
                    out.deferrable = true;
                } else if (try self.takeRaw("initially")) {
                    if (try self.takeRaw("deferred")) out.initially_deferred = true else if (try self.takeRaw("immediate")) out.initially_deferred = false else return error.Syntax;
                } else break;
            }
            if (out.initially_deferred) out.deferrable = true;
        }

        /// `at`: the clause's ON, where key_update points its error.
        fn foreignAction(self: *Self, out: *Ast.ConstraintDef, on_delete: bool, at: usize) Error!Ast.ForeignAction {
            if (try self.takeWord("NO")) {
                if (!try self.takeRaw("action")) return error.Syntax;
                return .no_action;
            }
            if (try self.takeRaw("restrict")) return .restrict;
            if (try self.takeRaw("cascade")) return .cascade;
            try self.expectWord("SET");
            const action: Ast.ForeignAction = if (try self.takeWord("NULL")) .set_null else blk: {
                try self.expectWord("DEFAULT");
                break :blk .set_default;
            };
            // SET NULL / SET DEFAULT (columns) (PostgreSQL 15).
            if (self.isSymbol(.lparen)) {
                try self.advance();
                if (!on_delete) out.update_set_columns_at = at;
                while (true) {
                    if (out.set_columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    try self.pool.pushName(&out.set_columns, try self.identifier(), 0);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                if (!on_delete) out.set_columns = .{};
            }
            return action;
        }

        /// REFERENCES table [(columns)] [MATCH SIMPLE | FULL] [ON DELETE
        /// action] [ON UPDATE action] [deferrability]; MATCH PARTIAL is
        /// 0A000 as in PostgreSQL.
        fn references(self: *Self, out: *Ast.ConstraintDef) Error!void {
            out.ref_table = try self.qualifiedName();
            if (try self.takeSymbol(.lparen)) {
                while (true) {
                    if (out.ref_columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    // REFERENCES t (..., PERIOD column) (PostgreSQL 18).
                    if (out.ref_columns.len != 0 and self.rawWord("period")) {
                        try self.advance();
                        out.ref_period = true;
                        try self.pool.pushName(&out.ref_columns, try self.identifier(), 0);
                        break;
                    }
                    try self.pool.pushName(&out.ref_columns, try self.identifier(), 0);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            }
            if (try self.takeRaw("match")) {
                if (try self.takeRaw("full")) out.match_full = true else if (!try self.takeRaw("simple")) return error.UnsupportedStatement;
            }
            while (self.isWord("ON")) {
                const at = self.tokenStart();
                try self.advance();
                if (try self.takeWord("DELETE")) out.on_delete = try self.foreignAction(out, true, at) else {
                    try self.expectWord("UPDATE");
                    out.on_update = try self.foreignAction(out, false, at);
                }
            }
            try self.deferrability(out);
        }

        /// One column definition with its column constraints; CHECK, UNIQUE
        /// and named PRIMARY KEY constraints go to `sink`.
        fn columnDef(self: *Self, if_not_exists: bool, invalid: *bool, has_primary: *bool, sink: ConstraintSink) Error!Ast.ColumnDef {
            var column: Ast.ColumnDef = .{ .name = try self.identifier() };
            // SMALLSERIAL / SERIAL / BIGSERIAL: an integer column owning a
            // sequence that its DEFAULT draws from (binder).
            const serials = [_]struct { word: []const u8, ty: ast.TypeName, oid: u32 }{
                .{ .word = "serial", .ty = .int4, .oid = 23 },      .{ .word = "serial4", .ty = .int4, .oid = 23 },
                .{ .word = "bigserial", .ty = .int8, .oid = 20 },   .{ .word = "serial8", .ty = .int8, .oid = 20 },
                .{ .word = "smallserial", .ty = .int2, .oid = 21 }, .{ .word = "serial2", .ty = .int2, .oid = 21 },
            };
            if (self.typed_column) {
                // PARTITION OF column options: `name [WITH OPTIONS] ...`.
                if (self.isWord("WITH") and wordIs(self.source, try self.peek(), "options")) {
                    try self.advance();
                    try self.advance();
                }
                column.options_only = true;
            } else for (serials) |serial| {
                if (self.mode == .standard and self.current.kind == .word and types.keyword(self.current.raw(self.source), serial.word)) {
                    try self.advance();
                    column.type_name = serial.ty;
                    column.serial = @intCast(serial.oid);
                    break;
                }
            } else {
                if (self.mode == .standard and !typeWord(self.current) and !(try self.catalogTypeAhead()) and
                    (self.current.kind == .quoted_word or (self.current.kind == .word and !lexer.reserved(self.current.keyword)))) {
                    // A user type: binding resolves a composite type
                    // (composite lane); arrays of user types stay open.
                    if (self.tokens.dialect != .postgres) return error.UnsupportedStatement;
                    const named = try self.qualifiedName();
                    // `name(...)`: a base type's modifiers. The binder reads
                    // them from here (typmod: their offset) for the type's
                    // typmod_in.
                    if (self.isSymbol(.lparen)) {
                        column.typmod = @intCast(self.current.start);
                        try self.skipParenthesized();
                    }
                    // `name[]`: an array of a user type (records lane:
                    // composite; domains lane: domain or enum).
                    const array_of = try self.userArraySuffix();
                    if (self.isSymbol(.lbracket) or self.isSymbol(.lparen) or self.rawWord("array")) return error.UnsupportedStatement;
                    column.user_array = array_of;
                    column.type_name = if (array_of) types.arrayType(.record).? else .record;
                    column.user_type = named.name;
                    column.user_type_schema = named.schema orelse .{};
                } else {
                    const mysql_bigint = self.mode == .standard and self.tokens.dialect == .mysql and self.isWord("BIGINT");
                    const spec = try self.typeName();
                    // A reg type (regclass, ...), int2vector or oidvector
                    // column keeps its type in the typmod; arrays of those
                    // stay outside the subset.
                    if (spec.typmod < -1 and !types.markedColumn(types.dataTypeOf(spec.ty), spec.typmod)) return error.UnsupportedStatement;
                    // A column cannot have the void pseudo-type (42P16).
                    if (spec.ty == .void) return error.InvalidTableDefinition;
                    column.type_name = if (mysql_bigint and spec.ty == .int8 and try self.takeRaw("unsigned")) .mysql_bigint_unsigned else spec.ty;
                    column.typmod = spec.typmod;
                }
                // opt_column_storage / opt_column_compression (PostgreSQL
                // 16+), kept as ALTER COLUMN SET STORAGE / COMPRESSION
                // keep them; the binder checks the column's type.
                if (self.mode == .standard and self.tokens.dialect == .postgres) {
                    if (try self.takeRaw("storage")) {
                        if (!try self.takeWord("DEFAULT")) {
                            var buffer: [64]u8 = undefined;
                            const word = identText(self.source, try self.identifier(), &buffer) orelse return error.InvalidParameterValue;
                            for ([_][]const u8{ "plain", "external", "extended", "main" }, "pexm") |candidate, letter| {
                                if (types.same(word, candidate)) {
                                    column.storage = letter;
                                    break;
                                }
                            } else return error.InvalidParameterValue;
                        }
                    }
                    if (try self.takeRaw("compression")) {
                        if (!try self.takeWord("DEFAULT")) {
                            var buffer: [64]u8 = undefined;
                            const word = identText(self.source, try self.identifier(), &buffer) orelse return error.InvalidParameterValue;
                            column.compression = if (types.same(word, "pglz")) 'p' else if (types.same(word, "lz4")) 'l' else return error.InvalidParameterValue;
                        }
                    }
                }
            }
            // transformColumnDefinition's clause checks (42601).
            var saw_nullable = false;
            var saw_default = false;
            var saw_identity = false;
            var saw_generated = false;
            var column_text: [64]u8 = undefined;
            var table_text: [64]u8 = undefined;
            const column_name = identText(self.source, column.name, &column_text) orelse "";
            const table_name = identText(self.source, self.table_ident, &table_text) orelse "";
            while (true) {
                var name: ?ast.Ident = null;
                                if (self.mode == .standard and try self.takeWord("CONSTRAINT")) name = try self.identifier();
                const at = self.here();
                if (self.mode == .standard and self.tokens.dialect == .mysql and try self.takeRaw("auto_increment")) {
                    if (name != null or column.default_kind != .none or column.serial != 0) return error.Syntax;
                    column.default_kind = .mysql_auto_increment;
                } else if (self.mode == .standard and try self.takeWord("DEFAULT")) {
                    if (saw_default) {if(if_not_exists) invalid.*=true else return self.syntaxMessage(at, "multiple default values specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });}
                    if (saw_identity) return self.syntaxMessage(at, "both default and identity specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                    if (saw_generated) return self.syntaxMessage(at, "both default and generation expression specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                    if (column.serial != 0) return self.syntaxMessage(at, "multiple default values specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                    saw_default = true;
                    column.default_kind = .default;
                    const start = self.tokenStart();
                    // DEFAULT takes a b_expr: a COLLATE after it is the column's.
                    self.b_expr = true;
                    defer self.b_expr = false;
                    _ = try self.other();
                    column.expression = try self.storedSpan(start);
                } else if (self.mode == .standard and try self.takeWord("GENERATED")) {
                    var always = true;
                    // generated_when's location (@2) for GENERATED BY DEFAULT AS (expr).
                    const when_at = self.tokenStart();
                    if (try self.takeWord("BY")) {
                        try self.expectWord("DEFAULT");
                        always = false;
                    } else try self.expectWord("ALWAYS");
                    try self.expectWord("AS");
                    if (try self.takeWord("IDENTITY")) {
                        if (saw_identity) return self.syntaxMessage(at, "multiple identity specifications for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        if (column.serial != 0) return self.plainSyntaxMessage("both default and identity specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        if (saw_default) return self.syntaxMessage(at, "both default and identity specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        if (saw_generated) return self.syntaxMessage(at, "both identity and generation expression specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        if (saw_nullable and !column.not_null) return self.syntaxMessage(at, "conflicting NULL/NOT NULL declarations for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        saw_identity = true;
                        saw_nullable = true;
                        column.not_null = true;
                        column.default_kind = if (always) .identity_always else .identity_by_default;
                        if (try self.takeSymbol(.lparen)) {
                            try self.sequenceOptions(&column.sequence, null);
                            try self.expectSymbol(.rparen);
                        }
                    } else {
                        if (!always) return self.syntaxMessage(when_at, "for a generated column, GENERATED ALWAYS must be specified", .{});
                        if (saw_generated) return self.syntaxMessage(at, "multiple generation clauses specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        if (saw_default) return self.syntaxMessage(at, "both default and generation expression specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        if (saw_identity) return self.syntaxMessage(at, "both identity and generation expression specified for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                        saw_generated = true;
                        try self.expectSymbol(.lparen);
                        const start = self.tokenStart();
                        _ = try self.expression();
                        column.expression = try self.storedSpan(start);
                        try self.expectSymbol(.rparen);
                        // PostgreSQL 18: VIRTUAL unless STORED is written.
                        if (!try self.takeWord("STORED")) {
                            _ = try self.takeRaw("virtual");
                            column.virtual = true;
                        }
                        column.default_kind = .generated;
                    }
                } else if (self.mode == .standard and name == null and try self.takeRaw("collate")) {
                    // Column collations (ddl-alter, wave 5): stored by
                    // definition format 8; "default" is the same as no clause.
                    const value = try self.collationName();
                    // A type without collations is the binder's 42804.
                    if (value.state == .unsupported and (collation_module.collatable(column.type_name) or column.user_type.len != 0)) return error.UnsupportedStatement;
                    column.collation = value;
                } else if (self.mode == .standard and self.isWord("NULL")) {
                    if (saw_nullable and column.not_null) return self.syntaxMessage(at, "conflicting NULL/NOT NULL declarations for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                    saw_nullable = true;
                    try self.advance();
                } else if (self.mode == .standard and self.isWord("NOT") and wordIs(self.source, try self.peek(), "enforced")) {
                    // NOT ENFORCED after a constraint that cannot take it
                    // (transformConstraintAttrs).
                    return self.syntaxMessage(at, "misplaced NOT ENFORCED clause", .{});
                } else if (try self.takeWord("NOT")) {
                    try self.expectWord("NULL");
                    if (saw_nullable and !column.not_null) return self.syntaxMessage(at, "conflicting NULL/NOT NULL declarations for column \"{s}\" of table \"{s}\"", .{ column_name, table_name });
                    var no_inherit = false;
                    if (self.mode == .standard and self.isWord("NO") and wordIs(self.source, try self.peek(), "inherit")) {
                        try self.advance();
                        try self.advance();
                        no_inherit = true;
                    }
                    // PostgreSQL 18: a repeated NOT NULL must agree with the
                    // first on its name and NO INHERIT.
                    if (column.not_null_name != null or (column.not_null and !saw_identity and column.serial == 0 and !column.primary_key)) {
                        if (name) |given| if (column.not_null_name) |earlier| {
                            var first_text: [64]u8 = undefined;
                            var second_text: [64]u8 = undefined;
                            const first = identText(self.source, earlier, &first_text) orelse "";
                            const second = identText(self.source, given, &second_text) orelse "";
                            if (!std.mem.eql(u8, first, second)) return self.plainSyntaxMessage("conflicting not-null constraint names \"{s}\" and \"{s}\"", .{ first, second });
                        };
                        if (column.not_null_no_inherit != no_inherit) return self.plainSyntaxMessage("conflicting NO INHERIT declarations for not-null constraints on column \"{s}\"", .{column_name});
                    } else column.not_null_no_inherit = no_inherit;
                    saw_nullable = true;
                    column.not_null = true;
                    if (name != null and column.not_null_name == null) column.not_null_name = name;
                } else if (try self.takeWord("PRIMARY")) {
                    // Multiple primary keys: 42P16, as PostgreSQL (ddl-dml).
                    if (has_primary.*) {if(if_not_exists) invalid.*=true else return error.InvalidTableDefinition;}
                    try self.expectWord("KEY");
                    has_primary.* = true;
                    column.not_null = true;
                    var definition: Ast.ConstraintDef = .{ .name = name, .kind = .primary };
                    if (self.mode == .standard) try self.deferrability(&definition);
                    // A DEFERRABLE key is checked like a UNIQUE constraint
                    // (at statement end or COMMIT), not by the key index.
                    column.primary_key = !definition.deferrable;
                    if (name != null or definition.deferrable) {
                        try self.pool.pushName(&definition.columns, column.name, 0);
                        try self.pushConstraint(sink, definition);
                    }
                } else if (self.mode == .standard and try self.takeRaw("check")) {
                    var definition = try self.checkConstraint(name);
                    try self.enforceability(&definition);
                    try self.pushConstraint(sink, definition);
                } else if (self.mode == .standard and try self.takeRaw("unique")) {
                    var definition: Ast.ConstraintDef = .{ .name = name, .kind = .unique, .nulls_not_distinct = try self.nullsDistinct() };
                    try self.pool.pushName(&definition.columns, column.name, 0);
                    try self.deferrability(&definition);
                    try self.pushConstraint(sink, definition);
                } else if (self.mode == .standard and try self.takeRaw("references")) {
                    var definition: Ast.ConstraintDef = .{ .name = name, .kind = .foreign };
                    try self.pool.pushName(&definition.columns, column.name, 0);
                    try self.references(&definition);
                    try self.enforceability(&definition);
                    try self.pushConstraint(sink, definition);
                } else if (self.mode == .standard and (self.rawWord("enforced") or (self.isWord("NOT") and wordIs(self.source, try self.peek(), "enforced")))) {
                    // ENFORCED after a constraint that cannot take it.
                    return self.syntaxMessage(at, "misplaced {s}ENFORCED clause", .{if (self.isWord("NOT")) "NOT " else ""});
                } else if (self.mode == .standard and (self.rawWord("deferrable") or self.rawWord("initially") or (self.isWord("NOT") and wordIs(self.source, try self.peek(), "deferrable")))) {
                    // Deferrability after a constraint that cannot take it
                    // (transformConstraintAttrs: misplaced clause).
                    var probe: Ast.ConstraintDef = .{};
                    try self.deferrability(&probe);
                    if (probe.deferrable) return error.UnsupportedStatement;
                } else {
                    if (name != null) return error.Syntax;
                    break;
                }
            }
            // Implicit inheritable NOT NULLs (SERIAL, identity, PRIMARY KEY)
            // conflict with a NO INHERIT one.
            if (column.not_null_no_inherit and (column.serial != 0 or saw_identity or column.primary_key))
                return self.plainSyntaxMessage("conflicting NO INHERIT declarations for not-null constraints on column \"{s}\"", .{column_name});
            return column;
        }

        fn create(self: *Self) Error!Ast.CreateTable {
            return self.createIn(false);
        }

        /// CREATE [FOREIGN] TABLE. A foreign table takes an element list,
        /// INHERITS, then SERVER name [OPTIONS (...)]; its PARTITION OF
        /// form and options of a column are not provided.
        fn createIn(self: *Self, foreign: bool) Error!Ast.CreateTable {
            try self.expectWord("TABLE");
            const conditional = try self.ifNotExists();
            const reference = try self.qualifiedName();
            var out: Ast.CreateTable = .{ .schema = reference.schema, .name = reference.name, .if_not_exists = conditional, .unlogged = self.unlogged_prefix };
            self.table_ident = reference.name;
            out.foreign = foreign;
            if (foreign and self.rawWord("partition")) return error.UnsupportedStatement;
            if (self.mode == .standard and !foreign) {
                // create_as_target's table_access_method_clause.
                if (self.tokens.dialect == .postgres and try self.takeWord("USING")) out.access_method = try self.identifier();
                // create_as_target's OptWith (round 18).
                if (self.tokens.dialect == .postgres) try self.tableOptions(&out);
                out.on_commit = try self.onCommit();
                if (try self.takeWord("AS")) return self.createAs(out);
                if (out.on_commit != null or out.access_method != null or out.option_count != 0) return error.Syntax;
                if (try self.takeRaw("partition")) {
                    if (!try self.takeRaw("of")) return error.Syntax;
                    out.partition_of = try self.qualifiedName();
                    // OptTypedTableElementList: column options and table
                    // constraints (round 2, partitioning lane).
                    if (self.isSymbol(.lparen)) try self.typedElements(&out);
                    try self.partitionBound(&out.bound);
                    if (try self.takeRaw("partition")) try self.partitionSpec(&out);
                    if (self.tokens.dialect == .postgres and try self.takeWord("USING")) out.access_method = try self.identifier();
                    if (self.tokens.dialect == .postgres) try self.tableOptions(&out);
                    out.on_commit = try self.onCommit();
                    try self.finish();
                    return out;
                }
                // CREATE TABLE t OF type [(elements)] [clauses] (typed tables).
                if (self.tokens.dialect == .postgres and self.rawWord("of")) {
                    out.of_head = self.tokenStart();
                    try self.advance();
                    out.of_at = self.tokenStart();
                    out.of_type = try self.qualifiedName();
                    if (self.isSymbol(.lparen)) {
                        try self.advance();
                        const first = self.tokenStart();
                        var depth: usize = 0;
                        while (true) {
                            if (self.current.kind == .end) return error.Syntax;
                            if (self.isSymbol(.lparen)) depth += 1;
                            if (self.isSymbol(.rparen)) {
                                if (depth == 0) break;
                                depth -= 1;
                            }
                            try self.advance();
                        }
                        out.of_elements = self.spanTo(first);
                        try self.advance();
                    }
                    const rest = self.tokenStart();
                    while (self.current.kind != .end and !self.isSymbol(.semicolon)) try self.advance();
                    out.of_rest = self.spanTo(rest);
                    try self.finish();
                    return out;
                }
                // CREATE TABLE t (a, b) AS query: a bare column-name list.
                if (self.isSymbol(.lparen)) {
                    const next = try self.peek();
                    if (next.kind == .word or next.kind == .quoted_word) {
                        var copy = self.*;
                        try copy.advance();
                        const named = if (copy.identifier()) |_| true else |_| false;
                        if (named and (copy.isSymbol(.comma) or copy.isSymbol(.rparen))) {
                            try self.advance();
                            while (true) {
                                if (out.as_columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                                try self.pool.pushName(&out.as_columns, try self.identifier(), 0);
                                if (!try self.takeSymbol(.comma)) break;
                            }
                            try self.expectSymbol(.rparen);
                            if (self.tokens.dialect == .postgres and try self.takeWord("USING")) out.access_method = try self.identifier();
                            if (self.tokens.dialect == .postgres) try self.tableOptions(&out);
                            out.on_commit = try self.onCommit();
                            try self.expectWord("AS");
                            return self.createAs(out);
                        }
                    }
                }
            }
            try self.expectSymbol(.lparen);
            var has_primary = false;
            const sink: ConstraintSink = .{ .items = out.constraints[0..], .count = &out.constraint_count };
            // An empty element list (CREATE TABLE child () INHERITS (parent)).
            const empty = self.mode == .standard and self.isSymbol(.rparen);
            while (!empty) {
                if (self.mode == .standard and self.isWord("LIKE")) {
                    try self.advance();
                    if (out.like_more != null) return error.UnsupportedStatement;
                    var like: Ast.Like = .{ .table = try self.qualifiedName(), .position = out.columns.len };
                    while (self.rawWord("including") or self.rawWord("excluding")) {
                        const including = try self.takeRaw("including");
                        if (!including) try self.advance();
                        const all = try self.takeWord("ALL");
                        var defaults = all;
                        var constraints = all;
                        var indexes = all;
                        var identity = all;
                        var generated = all;
                        var comments = all;
                        var storage = all;
                        var compression = all;
                        var statistics = all;
                        if (!all) {
                            if (try self.takeWord("DEFAULT") or try self.takeRaw("defaults")) defaults = true
                            else if (try self.takeWord("CONSTRAINT") or try self.takeRaw("constraints")) constraints = true
                            else if (try self.takeRaw("indexes")) indexes = true
                            else if (try self.takeWord("IDENTITY")) identity = true
                            else if (try self.takeWord("GENERATED")) generated = true
                            else if (try self.takeRaw("comments")) comments = true
                            else if (try self.takeRaw("storage")) storage = true
                            else if (try self.takeRaw("statistics")) statistics = true
                            else if (try self.takeRaw("compression")) compression = true
                            else return error.Syntax;
                        }
                        if (defaults) like.defaults = including;
                        if (constraints) like.constraints = including;
                        if (indexes) like.indexes = including;
                        if (identity) like.identity = including;
                        if (generated) like.generated = including;
                        if (comments) like.comments = including;
                        if (storage) like.storage = including;
                        if (compression) like.compression = including;
                        if (statistics) like.statistics = including;
                    }
                    // transformTableLikeClause and expandTableLikeClause
                    // copy none of these to a foreign table.
                    if (foreign) {
                        like.indexes = false;
                        like.identity = false;
                        like.storage = false;
                        like.compression = false;
                    }
                    if (out.like != null) out.like_more = like else out.like = like;
                    if (!try self.takeSymbol(.comma)) break;
                    continue;
                }
                if (try self.tableConstraint()) |constraint| {
                    if (constraint.not_null_column) |column| {
                        if (out.not_null_count == ast.not_null_elements) return error.UnsupportedStatement;
                        out.not_nulls[out.not_null_count] = .{ .name = constraint.name, .column = column, .no_inherit = constraint.no_inherit };
                        out.not_null_count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                        continue;
                    }
                    if (constraint.kind == .primary) {
                        if (has_primary) {if(out.if_not_exists) out.invalid_definition=true else return error.InvalidTableDefinition;}
                        has_primary = true;
                    }
                    try self.pushConstraint(sink, constraint);
                } else {
                    if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    const column = try self.columnDef(out.if_not_exists, &out.invalid_definition, &has_primary, sink);
                    if (foreign and self.rawWord("options")) return error.UnsupportedStatement;
                    try self.pool.pushColumnDef(&out.columns, &column);
                }
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            if (self.mode == .standard and try self.takeRaw("inherits")) {
                try self.expectSymbol(.lparen);
                out.inherits = try self.qualifiedName();
                while (try self.takeSymbol(.comma)) {
                    if (out.more_inherit_count == ast.inherit_more) return error.ProgramLimitExceeded;
                    out.more_inherits[out.more_inherit_count] = try self.qualifiedName();
                    out.more_inherit_count += 1;
                }
                try self.expectSymbol(.rparen);
            }
            if (foreign) {
                if (!try self.takeRaw("server")) return error.Syntax;
                out.access_method = try self.identifier();
                if (try self.takeRaw("options")) try self.foreignOptions(&out);
                try self.finish();
                return out;
            }
            if (self.mode == .standard and try self.takeRaw("partition")) try self.partitionSpec(&out);
            if (self.mode == .standard and self.tokens.dialect == .postgres and try self.takeWord("USING")) out.access_method = try self.identifier();
            if (self.mode == .standard and self.tokens.dialect == .postgres) try self.tableOptions(&out);
            if (self.mode == .standard) out.on_commit = try self.onCommit();
            try self.finish();
            return out;
        }

        /// create_generic_options after OPTIONS: `( name 'value', ... )`.
        fn foreignOptions(self: *Self, out: *Ast.CreateTable) Error!void {
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.option_count == Ast.rel_options) return self.overList("options of one foreign table", Ast.rel_options, error.StatementTooComplex);
                const name = try self.label();
                if (self.current.kind != .string) return error.Syntax;
                out.options[out.option_count] = .{ .name = name, .has_value = true, .string = true, .value = .{ .start = self.current.start, .len = self.current.end - self.current.start } };
                out.option_count += 1;
                try self.advance();
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// CREATE TABLE's WITH (name [= value], ...) storage parameters or
        /// WITHOUT OIDS; the binder validates them (reloptions).
        fn tableOptions(self: *Self, out: *Ast.CreateTable) Error!void {
            if (self.rawWord("without") and wordIs(self.source, try self.peek(), "oids")) {
                try self.advance();
                try self.advance();
                return;
            }
            if (!self.isWord("WITH")) return;
            const next = try self.peek();
            // OptWith is `WITH reloptions` only: WITH OIDS fails at OIDS.
            if (next.kind != .symbol or next.symbol != .lparen) {
                try self.advance();
                return error.Syntax;
            }
            try self.advance();
            try self.relOptionList(&out.options, &out.option_count, true);
        }

        /// `( name [= value], ... )` after its `(`: storage parameters
        /// (CREATE TABLE WITH, ALTER TABLE SET / RESET, a column's SET /
        /// RESET). Without `values` (RESET) names only.
        fn relOptionList(self: *Self, options: *[Ast.rel_options]Ast.RelOption, count: *u8, values: bool) Error!void {
            try self.expectSymbol(.lparen);
            while (true) {
                if (count.* == Ast.rel_options) return self.overList("storage parameters in one statement", Ast.rel_options, error.StatementTooComplex);
                var option: Ast.RelOption = .{ .name = try self.label() };
                if (try self.takeSymbol(.dot)) {
                    option.space = option.name;
                    option.name = try self.label();
                }
                if (!values and self.isSymbol(.eq)) return error.Syntax;
                if (try self.takeSymbol(.eq)) {
                    option.has_value = true;
                    if (self.isSymbol(.minus)) {
                        option.negative = true;
                        try self.advance();
                    }
                    const token = self.current;
                    switch (token.kind) {
                        .string => option.string = true,
                        .word, .quoted_word, .integer, .decimal => if (option.negative and (token.kind == .word or token.kind == .quoted_word)) return error.Syntax,
                        else => return error.Syntax,
                    }
                    option.value = .{ .start = token.start, .len = token.end - token.start };
                    try self.advance();
                }
                options[count.*] = option;
                count.* += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// CREATE TABLE ... AS query [WITH [NO] DATA].
        fn createAs(self: *Self, initial: Ast.CreateTable) Error!Ast.CreateTable {
            var out = initial;
            if (self.rawWord("execute")) {
                // CREATE TABLE ... AS EXECUTE name [(args)] [WITH [NO] DATA].
                out.as_execute_at = self.current.start;
                try self.advance();
                out.as_execute = try self.identifier();
                if (try self.takeSymbol(.lparen)) {
                    var args: ArgList = .{};
                    try self.expressionList(&args);
                    try self.expectSymbol(.rparen);
                    out.as_execute_args = args.head;
                    var item = args.head;
                    while (item != ast.none) : (item = self.pool.nodes[item].next) out.as_execute_count += 1;
                }
                out.with_data = try self.withData();
                try self.finish();
                return out;
            }
            if (!self.isWord("SELECT") and !self.isWord("WITH") and !self.isWord("VALUES") and !self.isWord("TABLE") and !self.isSymbol(.lparen)) return error.UnsupportedStatement;
            out.as_query = try self.query();
            out.with_data = try self.withData();
            try self.finish();
            return out;
        }

        /// PARTITION OF's `( column [WITH OPTIONS] constraints | table
        /// constraint, ... )`: column options parse as column definitions
        /// without a type (ColumnDef.options_only).
        fn typedElements(self: *Self, out: *Ast.CreateTable) Error!void {
            try self.expectSymbol(.lparen);
            var has_primary = false;
            const sink: ConstraintSink = .{ .items = out.constraints[0..], .count = &out.constraint_count };
            while (true) {
                if (try self.tableConstraint()) |constraint| {
                    if (constraint.not_null_column) |column| {
                        if (out.not_null_count == ast.not_null_elements) return error.UnsupportedStatement;
                        out.not_nulls[out.not_null_count] = .{ .name = constraint.name, .column = column, .no_inherit = constraint.no_inherit };
                        out.not_null_count += 1;
                    } else {
                        if (constraint.kind == .primary) has_primary = true;
                        try self.pushConstraint(sink, constraint);
                    }
                } else {
                    if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    self.typed_column = true;
                    defer self.typed_column = false;
                    const column = try self.columnDef(false, &out.invalid_definition, &has_primary, sink);
                    try self.pool.pushColumnDef(&out.columns, &column);
                }
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// PARTITION BY {RANGE | LIST | HASH} (element, ...): each element
        /// a column, `(expression)` or a function call, then an optional
        /// COLLATE and operator class (gram.y part_params).
        fn partitionSpec(self: *Self, out: *Ast.CreateTable) Error!void {
            try self.expectWord("BY");
            const spec = &out.partition;
            spec.start = @intCast(self.tokenStart());
            if (try self.takeWord("RANGE")) spec.strategy = .range else if (try self.takeRaw("list")) spec.strategy = .list else if (try self.takeRaw("hash")) spec.strategy = .hash else {
                if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
                // An unknown strategy word: the binder reports it.
                spec.unknown = .{ .start = @intCast(self.tokenStart()), .len = @intCast(self.current.end - self.tokenStart()) };
                spec.strategy = .range;
                try self.advance();
            }
            out.partition_by = spec.strategy;
            try self.expectSymbol(.lparen);
            while (true) {
                if (spec.count == Ast.partition_elements) return error.ProgramLimitExceeded;
                var element: Ast.PartitionElement = .{ .start = @intCast(self.tokenStart()) };
                if (try self.takeSymbol(.lparen)) {
                    const start = self.tokenStart();
                    element.node = try self.expression();
                    element.expression = try self.storedSpan(start);
                    try self.expectSymbol(.rparen);
                } else if (self.current.kind == .word and (try self.peek()).kind == .symbol and (try self.peek()).symbol == .lparen) {
                    const start = self.tokenStart();
                    self.b_expr = true;
                    defer self.b_expr = false;
                    element.node = try self.expression();
                    element.expression = try self.storedSpan(start);
                } else element.column = try self.identifier();
                if (self.rawWord("collate")) {
                    try self.advance();
                    element.collation = try self.collationName();
                }
                if (!self.isSymbol(.comma) and !self.isSymbol(.rparen)) {
                    var name = try self.identifier();
                    if (try self.takeSymbol(.dot)) {
                        element.opclass_schema = name;
                        name = try self.identifier();
                    }
                    element.opclass = name;
                }
                spec.elements[spec.count] = element;
                spec.count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// FOR VALUES FROM (datum, ...) TO (datum, ...) | IN (v, ...) |
        /// WITH (MODULUS m, REMAINDER r), or DEFAULT.
        fn partitionBound(self: *Self, out: *Ast.PartitionBound) Error!void {
            out.start = @intCast(self.tokenStart());
            if (try self.takeWord("DEFAULT")) {
                out.kind = .default;
                return;
            }
            try self.expectWord("FOR");
            try self.expectWord("VALUES");
            out.start = @intCast(self.tokenStart());
            if (try self.takeWord("FROM")) {
                out.kind = .range;
                for (0..2) |side| {
                    if (side == 1) try self.expectWord("TO");
                    try self.expectSymbol(.lparen);
                    while (true) {
                        if (out.count == out.values.len) return self.overList("values in one partition bound", out.values.len, error.ColumnCapacity);
                        out.starts[out.count] = @intCast(self.tokenStart());
                        if (self.rawWord("minvalue") and self.boundWordEnds()) {
                            try self.advance();
                            out.kinds[out.count] = 1;
                        } else if (self.rawWord("maxvalue") and self.boundWordEnds()) {
                            try self.advance();
                            out.kinds[out.count] = 2;
                        } else out.values[out.count] = try self.expression();
                        out.count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    if (side == 0) out.lower_count = out.count;
                }
                return;
            }
            if (try self.takeWord("WITH")) {
                out.kind = .hash;
                try self.expectSymbol(.lparen);
                while (true) {
                    const name_start = self.tokenStart();
                    if (self.current.kind != .word and self.current.kind != .quoted_word) return error.Syntax;
                    const span: ast.Span = .{ .start = @intCast(name_start), .len = @intCast(self.current.end - name_start) };
                    const is_modulus = self.rawWord("modulus");
                    const is_remainder = self.rawWord("remainder");
                    try self.advance();
                    const number = try self.signedInteger();
                    if (is_modulus) {
                        if (out.modulus != null and out.duplicate_option.len == 0) out.duplicate_option = span;
                        out.modulus = number;
                    } else if (is_remainder) {
                        if (out.remainder != null and out.duplicate_option.len == 0) out.duplicate_option = span;
                        out.remainder = number;
                    } else if (out.bad_option.len == 0) out.bad_option = span;
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                return;
            }
            try self.expectWord("IN");
            out.kind = .list;
            try self.expectSymbol(.lparen);
            while (true) {
                if (out.count == out.values.len) return self.overList("values in one partition's IN list", out.values.len, error.ColumnCapacity);
                out.starts[out.count] = @intCast(self.tokenStart());
                out.values[out.count] = try self.expression();
                out.count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// MINVALUE / MAXVALUE stand alone as a range datum (not a column
        /// or function named so).
        fn boundWordEnds(self: *Self) bool {
            const next = self.peek() catch return false;
            return next.kind == .symbol and (next.symbol == .comma or next.symbol == .rparen);
        }

        fn insert(self: *Self) Error!Ast.Insert {
            const action = try self.orAction();
            try self.expectWord("INTO");
            var out = try self.insertTarget();
            out.or_action = action;
            return out;
        }

        /// SQLite's conflict clause after INSERT / UPDATE: `OR ROLLBACK |
        /// ABORT | FAIL | IGNORE | REPLACE` (OR is reserved in PostgreSQL,
        /// so nothing valid there reads this way; the binder admits it
        /// under Session.sqlite_semantics only).
        fn orAction(self: *Self) Error!ast.OrAction {
            if (self.mode != .standard or !try self.takeWord("OR")) return .none;
            if (try self.takeWord("ROLLBACK")) return .rollback;
            if (try self.takeWord("ABORT")) return .abort;
            // (FAIL, IGNORE and REPLACE are no keywords of the tokenizer)
            if (try self.takeRaw("fail")) return .fail;
            if (try self.takeRaw("ignore")) return .ignore;
            if (try self.takeRaw("replace")) return .replace;
            return error.Syntax;
        }

        /// `f[1]`, `f.x` after target `position`'s name: a carrier at the
        /// end of `list`; the binder folds the targets of one column over
        /// NULL (transformAssignmentIndirection).
        fn targetSteps(self: *Self, list: *u16, name: ast.Ident, position: usize) Error!void {
            if (self.mode != .standard or !(self.isSymbol(.lbracket) or (self.tokens.dialect == .postgres and self.isSymbol(.dot)))) return;
            const base = try self.pool.add(.{ .kind = .null_literal, .name = name });
            const tree = try self.fieldTail(try self.subscriptTail(base));
            const carrier = try self.pool.add(.{ .kind = .null_literal, .integer = @intCast(position), .a = tree });
            var slot = list;
            while (slot.* != none) slot = &self.pool.nodes[slot.*].next;
            slot.* = carrier;
        }

        fn insertTarget(self: *Self) Error!Ast.Insert {
            var out: Ast.Insert = .{ .table = try self.identifier() };
            if (self.mode == .standard and try self.takeSymbol(.dot)) {
                out.schema = out.table;
                out.table = try self.identifier();
                try self.catalogTail(&out.schema, &out.table);
            }
            if (self.mode == .standard and try self.takeWord("AS")) out.alias = try self.identifier();
            // INSERT INTO t (SELECT ...): a parenthesized query, not a column list.
            const query_ahead = self.mode == .standard and self.isSymbol(.lparen) and blk: {
                const next = try self.peek();
                break :blk next.isWord("SELECT") or next.isWord("WITH") or next.isWord("VALUES") or (next.kind == .symbol and next.symbol == .lparen);
            };
            if (!query_ahead and try self.takeSymbol(.lparen)) {
                out.explicit_columns = true;
                while (true) {
                    if (out.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    const name = try self.identifier();
                    try self.pool.pushName(&out.columns, name, 0);
                    try self.targetSteps(&out.indirection, name, out.columns.len - 1);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            }
            if (self.mode == .standard and try self.takeWord("OVERRIDING")) {
                if (try self.takeWord("SYSTEM")) out.overriding = .system else {
                    try self.expectWord("USER");
                    out.overriding = .user;
                }
                try self.expectWord("VALUE");
            }
            try self.outputClause(&out.returning);
            if (self.mode == .standard and try self.takeWord("DEFAULT")) {
                try self.expectWord("VALUES");
                out.source = .default_values;
            } else if (self.mode == .standard and (self.isWord("SELECT") or self.isWord("WITH") or self.isSymbol(.lparen))) {
                out.source = .query;
                out.query = try self.query();
            } else {
                try self.expectWord("VALUES");
                var previous: u16 = none;
                while (true) {
                    // The row's `(` offset (name.span.start, len 0) places
                    // the binder's count errors on an item.
                    const row_start = self.tokenStart();
                    try self.expectSymbol(.lparen);
                    const row = try self.pool.add(.{ .kind = .values_row, .name = .{ .span = .{ .start = row_start } } });
                    var last: u16 = none;
                    var items: usize = 0;
                    while (true) {
                        if (items == config.columns) return error.Syntax;
                        const item = try self.valueItem();
                        if (last == none) self.pool.nodes[row].b = item else self.pool.nodes[last].next = item;
                        last = item;
                        items += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    self.pool.nodes[row].integer = @intCast(items);
                    if (previous == none) out.rows = row else self.pool.nodes[previous].next = row;
                    previous = row;
                    out.row_count += 1;
                    if (self.mode != .standard or !try self.takeSymbol(.comma)) break;
                }
            }
            const on_at = self.tokenStart();
            if (self.mode == .standard and try self.takeWord("ON")) {
                try self.expectWord("CONFLICT");
                var conflict: Ast.OnConflict = .{ .at = @intCast(on_at) };
                if (try self.takeSymbol(.lparen)) {
                    while (true) {
                        if (conflict.columns.len + conflict.expressions.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                        // index_elem: a column, `(expression)` or a call.
                        // Its collation and operator class only narrow the
                        // matching unique indexes (OnConflict.limits).
                        var limit: ast.Node = .{ .kind = .null_literal };
                        var limited = false;
                        if (try self.takeSymbol(.lparen)) {
                            limit.a = try self.expression();
                            try self.expectSymbol(.rparen);
                            // `(expression) COLLATE name`.
                            if (self.rawWord("collate")) limit.a = try self.collateTail(limit.a);
                        } else if (self.current.kind == .word and (try self.peek()).kind == .symbol and (try self.peek()).symbol == .lparen) {
                            limit.a = try self.expression();
                        } else {
                            limit.name = try self.identifier();
                            try self.pool.pushName(&conflict.columns, limit.name, 0);
                            if (self.rawWord("collate")) {
                                try self.advance();
                                const value = try self.collationName();
                                limit.collation = value.value;
                                limit.collation_state = value.state;
                                limit.collate_clause = true;
                                limited = true;
                            }
                        }
                        if (limit.a != none) {
                            try self.pool.pushNodeList(&conflict.expressions, limit.a);
                            limited = self.pool.nodes[limit.a].collate_clause;
                        }
                        if (self.current.kind == .word and !self.isSymbol(.comma) and !self.isSymbol(.rparen)) {
                            limit.qualifier = (try self.qualifiedName()).name;
                            limited = true;
                        }
                        if (limited) try self.pool.pushNodeList(&conflict.limits, try self.pool.add(limit));
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    // The inference WHERE of a partial unique index (B11 wave 7).
                    conflict.index_where = try self.where();
                } else if (try self.takeWord("ON")) {
                    try self.expectWord("CONSTRAINT");
                    conflict.constraint = try self.identifier();
                }
                try self.expectWord("DO");
                if (!try self.takeWord("NOTHING")) {
                    try self.expectWord("UPDATE");
                    try self.expectWord("SET");
                    while (true) {
                        try self.setItem(&conflict.assignments);
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    conflict.where = try self.where();
                    conflict.action = .update;
                }
                out.conflict = conflict;
            }
            try self.returningClause(&out.returning);
            try self.finish();
            return out;
        }

        /// An INSERT VALUES item or SET value: an expression or DEFAULT.
        fn valueItem(self: *Self) Error!u16 {
            if (self.mode == .standard and try self.takeWord("DEFAULT")) return self.pool.add(.{ .kind = .default_value });
            return self.expression();
        }

        /// RETURNING targets: `*`, `t.*` or expressions with aliases.
        fn returningClause(self: *Self, out: *Ast.Returning) Error!void {
            if (self.mode != .standard or !try self.takeWord("RETURNING")) return;
            if (out.output) return error.UnsupportedStatement;
            if (self.tokens.dialect == .postgres and self.isWord("WITH") and (try self.peek()).symbol == .lparen and (try self.peek()).kind == .symbol) {
                try self.advance();
                try self.advance();
                while (true) {
                    const at = self.tokenStart();
                    const old = self.rawWord("old");
                    if (!old and !self.rawWord("new")) return error.Syntax;
                    try self.advance();
                    try self.expectWord("AS");
                    const alias = try self.identifier();
                    if (old) {
                        if (out.old_alias != null and out.repeated == .none) {
                            out.repeated = .old;
                            out.repeated_at = at;
                        }
                        out.old_alias = alias;
                        out.old_at = at;
                    } else {
                        if (out.new_alias != null and out.repeated == .none) {
                            out.repeated = .new;
                            out.repeated_at = at;
                        }
                        out.new_alias = alias;
                        out.new_at = at;
                    }
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
            }
            try self.returningTargets(out);
        }

        fn outputClause(self: *Self, out: *Ast.Returning) Error!void {
            if (self.mode != .standard or self.tokens.dialect != .tds or !self.rawWord("output")) return;
            self.last_native_syntax = self.current.start;
            try self.advance();
            out.output = true;
            try self.returningTargets(out);
            if (self.isWord("INTO") or self.rawWord("output")) return error.UnsupportedStatement;
        }

        fn returningTargets(self: *Self, out: *Ast.Returning) Error!void {
            while (true) {
                if (out.targets.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                var target: Ast.Target = .{};
                if (try self.takeSymbol(.star)) {
                    target.star = true;
                } else {
                    target.expr = try self.expression();
                    const n = &self.pool.nodes[target.expr];
                    if (n.kind == .column and n.star) target.star = true else target.alias = try self.bareAlias();
                }
                try self.pool.pushReturning(&out.targets, target);
                if (!try self.takeSymbol(.comma)) break;
            }
        }

        /// `WHERE CURRENT OF cursor` of a positioned UPDATE / DELETE (E121-06,
        /// E121-07, B11 wave 5): the cursor's name, or null for another WHERE.
        fn currentOf(self: *Self) Error!?ast.Ident {
            if (self.mode != .standard or !self.isWord("WHERE") or !wordIs(self.source, try self.peek(), "current")) return null;
            try self.advance();
            try self.advance();
            if (!try self.takeRaw("of")) return error.Syntax;
            return try self.identifier();
        }

        fn where(self: *Self) Error!u16 {
            if (!try self.takeWord("WHERE")) return none;
            return self.expression();
        }

        /// A complete SELECT/WITH statement. Single-table queries without
        /// grouping, DISTINCT, OFFSET, subqueries, CTEs or set operations
        /// stay on the simple path (`.select`); the rest use the general
        /// query engine (`.query`).
        fn topQueryInto(self: *Self, dest: *Ast.Statement) Error!void {
            self.into_depth = self.recursion + 1;
            const top = try self.query();
            self.into_depth = 0;
            if (self.into_target) |into| {
                // SELECT ... INTO: CREATE TABLE name AS the query.
                if (self.with_dml != none) return error.Syntax;
                try self.finish();
                dest.* = .{ .create_table = .{ .schema = into.reference.schema, .name = into.reference.name, .temporary = into.temporary, .as_query = top } };
                return;
            }
            if (self.with_dml != none) {
                const with = self.with_dml;
                self.with_dml = none;
                return self.withStatementInto(with, dest);
            }
            try self.finish();
            const block = &self.pool.queries[top];
            if (!self.pool.complex and block.set_op == .none) {
                dest.* = .{ .select = top };
                return;
            }
            dest.* = .{ .query = top };
        }

        /// `(name type, ...)` after a ROWS FROM function's AS: column
        /// alias nodes marked `boolean`, the type in cast_type / typmod (a
        /// composite type named in `qualifier`, marked `star`), as the
        /// FROM item's own column definition list.
        fn columnDefinitionList(self: *Self) Error!u16 {
            try self.expectSymbol(.lparen);
            var head: u16 = none;
            var last: u16 = none;
            while (true) {
                const node = try self.pool.add(.{ .kind = .column, .name = try self.columnAlias(), .boolean = true });
                if (typeWord(self.current) or try self.catalogTypeAhead()) {
                    const spec = try self.typeName();
                    self.pool.nodes[node].cast_type = spec.ty;
                    self.pool.nodes[node].typmod = spec.typmod;
                } else {
                    const named = try self.qualifiedName();
                    if (named.schema != null or self.isSymbol(.lbracket)) return error.UnsupportedStatement;
                    self.pool.nodes[node].qualifier = named.name;
                    self.pool.nodes[node].star = true;
                    self.pool.nodes[node].cast_type = .unknown;
                }
                if (last == none) head = node else self.pool.nodes[last].next = node;
                last = node;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            return head;
        }

        /// The data-modifying statement after a top-level WITH list (B12
        /// wave 7): its CTEs are visible to the statement's FROM / USING
        /// items and subqueries; an INSERT ... SELECT's query takes them.
        fn withStatementInto(self: *Self, with: u16, dest: *Ast.Statement) Error!void {
            if (try self.takeWord("INSERT")) {
                var out = try self.insert();
                const block = &self.pool.queries[with];
                // Data-modifying entries run before an INSERT ... SELECT
                // reads them (its query carries the WITH list); an INSERT
                // ... VALUES / DEFAULT VALUES binds them as UPDATE / DELETE
                // do (Database.modifyingCtes runs them first).
                if (out.query != none) {
                    const target = &self.pool.queries[out.query];
                    if (target.cte_count + block.cte_count > config.ctes) {
                        self.pool.limit = .ctes;
                        self.pool.limit_error = error.StatementTooComplex;
                        return error.StatementTooComplex;
                    }
                    // The statement's WITH list comes first: the query's own
                    // entries may read it.
                    target.ctes = try self.pool.cteJoin(block.ctes[0..block.cte_count], target.ctes[0..target.cte_count]);
                    target.cte_count += block.cte_count;
                    target.recursive = target.recursive or block.recursive;
                } else out.with = with;
                dest.* = .{ .insert = out };
                return;
            }
            if (try self.takeWord("UPDATE")) {
                var out = try self.update();
                out.with = with;
                dest.* = .{ .update = out };
                return;
            }
            if (try self.takeWord("DELETE")) {
                var out = try self.delete();
                out.with = with;
                dest.* = .{ .delete = out };
                return;
            }
            if (self.rawWord("merge")) {
                try self.advance();
                var out = try self.merge();
                out.with = with;
                dest.* = .{ .merge = out };
                return;
            }
            return error.Syntax;
        }

        /// [WITH [RECURSIVE] name [(columns)] AS (query), ...] set-expression
        /// [ORDER BY ...] [LIMIT n|ALL] [OFFSET n [ROW|ROWS]]
        /// [FETCH FIRST|NEXT [n] ROW|ROWS ONLY] [FOR UPDATE|SHARE ...].
        fn query(self: *Self) Error!u16 {
            try self.enter();
            defer self.leave();
            // The block's WITH queries go to the statement's list as each
            // is read; here only where they went.
            var cte_slots: [config.ctes]u16 = undefined;
            var cte_count: usize = 0;
            var recursive = false;
            if (self.mode == .standard and try self.takeWord("WITH")) {
                self.pool.complex = true;
                recursive = try self.takeWord("RECURSIVE");
                while (true) {
                    if (cte_count == config.ctes) {
                        self.pool.limit = .ctes;
                        self.pool.limit_error = error.StatementTooComplex;
                        return error.StatementTooComplex;
                    }
                    var cte: Ast.Cte = .{ .name = try self.identifier() };
                    if (try self.takeSymbol(.lparen)) {
                        while (true) {
                            if (cte.columns.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                            try self.pool.pushName(&cte.columns, try self.identifier(), 0);
                            if (!try self.takeSymbol(.comma)) break;
                        }
                        try self.expectSymbol(.rparen);
                    }
                    try self.expectWord("AS");
                    // [NOT] MATERIALIZED (B11): the engine always materializes
                    // once; PostgreSQL never inlines volatile bodies, so rows
                    // are the same either way.
                    if (self.rawWord("materialized")) {
                        try self.advance();
                        cte.materialized = 1;
                    } else if (self.isWord("NOT") and wordIs(self.source, try self.peek(), "materialized")) {
                        try self.advance();
                        try self.advance();
                        cte.materialized = 2;
                    }
                    try self.expectSymbol(.lparen);
                    if (self.mode == .standard and (self.isWord("INSERT") or self.isWord("UPDATE") or self.isWord("DELETE") or self.rawWord("merge"))) {
                        // Data-modifying WITH entry (B11): checked here, bound
                        // again from its offset. PostgreSQL: only at the top
                        // level of the statement (0A000).
                        cte.dml_nested = self.recursion != 1;
                        cte.dml_start = self.tokenStart();
                        cte.dml_block = @intCast(self.pool.query_len);
                        cte.dml = if (self.isWord("INSERT")) .insert else if (self.isWord("UPDATE")) .update else if (self.isWord("DELETE")) .delete else .merge;
                        try self.advance();
                        self.nested += 1;
                        defer self.nested -= 1;
                        switch (cte.dml) {
                            .insert => _ = try self.insert(),
                            .update => _ = try self.update(),
                            .delete => _ = try self.delete(),
                            .merge => _ = try self.merge(),
                            .none => return error.Syntax,
                        }
                        self.pool.complex = true;
                    } else {
                        const start = self.tokenStart();
                        const first_block = self.pool.query_len;
                        const with_list = self.mode == .standard and self.tokens.dialect == .postgres and self.isWord("WITH");
                        const outer_level = self.body_level;
                        self.body_level = if (with_list) self.recursion + 1 else 0;
                        cte.query = try self.query();
                        self.body_level = outer_level;
                        if (self.body_dml) {
                            // PreparableStmt: `WITH ... DELETE ...`.
                            self.body_dml = false;
                            cte.query = none;
                            cte.dml_nested = self.recursion != 1;
                            cte.dml_with = true;
                            cte.dml_start = start;
                            cte.dml_block = @intCast(first_block);
                            self.nested += 1;
                            defer self.nested -= 1;
                            if (try self.takeWord("INSERT")) {
                                cte.dml = .insert;
                                _ = try self.insert();
                            } else if (try self.takeWord("UPDATE")) {
                                cte.dml = .update;
                                _ = try self.update();
                            } else if (try self.takeWord("DELETE")) {
                                cte.dml = .delete;
                                _ = try self.delete();
                            } else {
                                try self.advance();
                                cte.dml = .merge;
                                _ = try self.merge();
                            }
                            cte.dml_end = @intCast(self.pool.query_len);
                            self.pool.complex = true;
                        }
                    }
                    try self.expectSymbol(.rparen);
                    if (self.mode == .standard) try self.searchCycle(&cte);
                    cte_slots[cte_count] = try self.pool.newCte(&cte);
                    cte_count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
                // WITH ... INSERT / UPDATE / DELETE at the top level (B12
                // wave 7): topQuery parses the statement.
                if (self.recursion == 1 and self.with_dml == none and (self.isWord("INSERT") or self.isWord("UPDATE") or self.isWord("DELETE") or self.rawWord("merge"))) {
                    const with = try self.pool.newQuery();
                    const block = &self.pool.queries[with];
                    block.ctes = try self.pool.cteRun(cte_slots[0..cte_count]);
                    block.cte_count = cte_count;
                    block.recursive = recursive;
                    self.with_dml = with;
                    return with;
                }
                if (self.body_level == self.recursion and (self.isWord("INSERT") or self.isWord("UPDATE") or self.isWord("DELETE") or self.rawWord("merge"))) {
                    const with = try self.pool.newQuery();
                    const block = &self.pool.queries[with];
                    block.ctes = try self.pool.cteRun(cte_slots[0..cte_count]);
                    block.cte_count = cte_count;
                    block.recursive = recursive;
                    self.body_dml = true;
                    return with;
                }
            }
            const top = try self.setExpression();
            const block = &self.pool.queries[top];
            const has_core_limit = self.tokens.dialect == .tds and block.limit_present;
            if (cte_count != 0) {
                if (block.cte_count != 0) return error.Syntax;
                block.ctes = try self.pool.cteRun(cte_slots[0..cte_count]);
                block.cte_count = cte_count;
                block.recursive = recursive;
            }
            if (try self.takeWord("ORDER")) {
                if (block.order_count != 0) return error.Syntax;
                try self.expectWord("BY");
                while (true) {
                    if (block.order_count == config.list_keys) return self.over(.list_keys, error.ColumnCapacity);
                    const key_start = self.pool.len;
                    var key: Ast.OrderKey = .{ .expr = try self.expression() };
                    // A set-returning call in ORDER BY (a ProjectSet
                    // target): the query engine runs it.
                    if (self.mode == .standard and self.tokens.dialect == .postgres and !self.pool.complex and self.setCallParsed(key_start)) self.pool.complex = true;
                    if (!try self.orderUsing(&key)) {
                        if (try self.takeWord("DESC")) key.descending = true else _ = try self.takeWord("ASC");
                    }
                    if (try self.takeWord("NULLS")) {
                        if (try self.takeWord("FIRST")) key.nulls_first = true else if (try self.takeWord("LAST")) key.nulls_first = false else return error.Syntax;
                    } else if (has_core_limit) {
                        key.nulls_first = !key.descending;
                    }
                    block.order[block.order_count] = key;
                    block.order_count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
            }
            var limited = has_core_limit;
            var offset_seen = false;
            // `(SELECT ... LIMIT n) LIMIT m`: the parenthesized block's own
            // clauses cannot be given twice (42601, F856, B11 wave 5).
            const inner_limit = self.mode == .standard and !has_core_limit and block.limit_present;
            const inner_offset = self.mode == .standard and block.offset_present;
            if ((inner_limit and (self.isWord("LIMIT") or self.isWord("FETCH"))) or (inner_offset and self.isWord("OFFSET"))) return error.Syntax;
            try self.limitClauses(block, &limited, &offset_seen, has_core_limit);
            // PostgreSQL: WITH TIES cannot be specified without ORDER BY (42601).
            if (block.with_ties and block.order_count == 0) return self.tiesWithoutOrder();
            if (self.mode == .standard and self.isWord("FOR")) {
                // Every locking clause (B12 wave 7, ddl-compat):
                // FOR strength [OF name, ...] [NOWAIT | SKIP LOCKED] ...;
                // LIMIT / OFFSET / FETCH may follow them (PostgreSQL's
                // for_locking_clause opt_select_limit).
                // On a set operation the binder reports PostgreSQL's 0A000
                // (or, in a recursive query, checkWellFormedRecursion's).
                while (try self.takeWord("FOR")) try self.lockingClause(block);
                if (!limited and !offset_seen) try self.limitClauses(block, &limited, &offset_seen, has_core_limit);
                if (block.with_ties and block.order_count == 0) return self.tiesWithoutOrder();
                // insertSelectOptions (gram.y).
                if (block.with_ties and (block.lock.wait == .skip_locked or block.lock.all_wait == .skip_locked))
                    return self.syntaxMessage(self.ties_at, "SKIP LOCKED and WITH TIES options cannot be used together", .{});
            }
            return top;
        }

        pub const unknown_sample_method: u8 = 0xff;

        fn tiesWithoutOrder(self: *Self) Error {
            return self.syntaxMessage(self.ties_at, "WITH TIES cannot be specified without ORDER BY clause", .{});
        }

        /// LIMIT / OFFSET / FETCH of a query block (either order, each once).
        fn limitClauses(self: *Self, block: *Ast.Select, limited: *bool, offset_seen: *bool, has_core_limit: bool) Error!void {
            while (true) {
                if (!limited.* and try self.takeWord("LIMIT")) {
                    limited.* = true;
                    block.limit_present = true;
                    if (self.tokens.dialect == .mysql and self.current.kind == .integer and (try self.peek()).symbol == .comma) {
                        if (offset_seen.*) return error.Syntax;
                        if (self.current.integer > 0x7fff_ffff_ffff_ffff) return error.IntegerOverflow;
                        block.offset = self.current.integer;
                        block.offset_present = true;
                        offset_seen.* = true;
                        self.pool.complex = true;
                        try self.advance();
                        self.last_native_syntax = self.current.start;
                        try self.advance();
                        if (self.current.kind != .integer or self.current.integer > 0x7fff_ffff_ffff_ffff) return if (self.current.kind != .integer) error.Syntax else error.IntegerOverflow;
                        block.limit = self.current.integer;
                        try self.advance();
                    } else if (!(try self.takeWord("ALL")) and !(self.mode != .standard and try self.takeWord("NULL"))) {
                        try self.countClause(&block.limit, &block.negative_limit, &block.limit_expr);
                    }
                } else if (!offset_seen.* and self.mode == .standard and try self.takeWord("OFFSET")) {
                    if (has_core_limit) return error.Syntax;
                    offset_seen.* = true;
                    block.offset_present = true;
                    self.pool.complex = true;
                    try self.countClause(&block.offset, &block.negative_offset, &block.offset_expr);
                    _ = (try self.takeWord("ROW")) or (try self.takeWord("ROWS"));
                } else if (!limited.* and self.mode == .standard and try self.takeWord("FETCH")) {
                    limited.* = true;
                    block.limit_present = true;
                    if (!(try self.takeWord("FIRST"))) try self.expectWord("NEXT");
                    block.limit = 1;
                    if (self.current.kind == .integer or self.isSymbol(.minus) or self.isSymbol(.lparen) or self.current.kind == .decimal or
                        (self.mode == .standard and (self.current.kind == .parameter or self.isWord("NULL")))) try self.countClause(&block.limit, &block.negative_limit, &block.limit_expr);
                    if (!(try self.takeWord("ROW"))) try self.expectWord("ROWS");
                    if (self.mode == .standard and self.isWord("WITH")) {
                        self.ties_at = self.tokenStart();
                        try self.advance();
                        try self.expectWord("TIES");
                        block.with_ties = true;
                        self.pool.complex = true;
                    } else try self.expectWord("ONLY");
                } else break;
            }
        }

        /// One locking clause after FOR (B12 wave 7, ddl-compat). The first
        /// clause also fills the single-table fields the simple SELECT path
        /// reads; a second clause or a third OF name sends the block to the
        /// general query engine, which locks per FROM item.
        fn lockingClause(self: *Self, block: *Ast.Select) Error!void {
            var strength: ast.LockStrength = undefined;
            if (try self.takeWord("UPDATE")) strength = .update else if (try self.takeWord("NO")) {
                if (!try self.takeRaw("key")) return error.Syntax;
                try self.expectWord("UPDATE");
                strength = .no_key_update;
            } else if (try self.takeRaw("key")) {
                try self.expectWord("SHARE");
                strength = .key_share;
            } else {
                try self.expectWord("SHARE");
                strength = .share;
            }
            const lock = &block.lock;
            const first = lock.clauses == 0;
            if (lock.clauses != 0xff) lock.clauses += 1;
            if (!first) self.pool.complex = true;
            lock.strength = if (first) strength else ast.strongerLock(lock.strength, strength);
            const names_from = lock.name_count;
            var named = false;
            if (try self.takeRaw("of")) while (true) {
                const ref = try self.qualifiedName();
                // PostgreSQL: "FOR UPDATE must specify unqualified relation
                // names" (42601).
                if (ref.schema != null) return error.Syntax;
                const name = ref.name;
                named = true;
                if (lock.name_count == ast.lock_names) return self.overList("relation names in one locking clause", ast.lock_names, error.StatementTooComplex);
                lock.names[lock.name_count] = name;
                lock.name_strength[lock.name_count] = strength;
                lock.name_wait[lock.name_count] = .block;
                lock.name_count += 1;
                if (first) {
                    if (!lock.of_set) {
                        lock.of = name;
                        lock.of_set = true;
                    } else if (!lock.of_other_set and !self.sameIdent(lock.of, name)) {
                        lock.of_other = name;
                        lock.of_other_set = true;
                    } else if (!self.sameIdent(lock.of, name) and !self.sameIdent(lock.of_other, name)) {
                        self.pool.complex = true;
                    }
                }
                if (!try self.takeSymbol(.comma)) break;
            };
            var wait: ast.LockWait = .block;
            if (try self.takeWord("NOWAIT")) wait = .nowait else if (try self.takeWord("SKIP")) {
                try self.expectWord("LOCKED");
                wait = .skip_locked;
            }
            if (first) lock.wait = wait;
            for (lock.name_wait[names_from..lock.name_count]) |*entry| entry.* = wait;
            if (!named) {
                lock.all_strength = ast.strongerLock(lock.all_strength, strength);
                lock.all_wait = ast.strongerWait(lock.all_wait, wait);
            }
            // A query without FROM locks nothing (PostgreSQL accepts it).
            if (block.item_count == 0) self.pool.complex = true;
        }

        /// [SEARCH {DEPTH|BREADTH} FIRST BY c, ... SET seq]
        /// [CYCLE c, ... SET mark [TO value DEFAULT value] USING path]
        /// after a WITH entry (B11). Columns are name-only nodes.
        fn searchCycle(self: *Self, cte: *Ast.Cte) Error!void {
            if (self.rawWord("search")) {
                cte.search.location = @intCast(self.current.start);
                try self.advance();
                if (self.rawWord("breadth")) {
                    cte.search.breadth = true;
                } else if (!self.rawWord("depth")) return error.Syntax;
                try self.advance();
                try self.expectWord("FIRST");
                try self.expectWord("BY");
                cte.search.columns = try self.nameList();
                try self.expectWord("SET");
                cte.search.set = try self.identifier();
                cte.search.present = true;
            }
            if (self.isWord("CYCLE")) {
                cte.cycle.location = @intCast(self.current.start);
                try self.advance();
                cte.cycle.columns = try self.nameList();
                try self.expectWord("SET");
                cte.cycle.mark = try self.identifier();
                if (try self.takeWord("TO")) {
                    cte.cycle.mark_value = try self.primary();
                    try self.expectWord("DEFAULT");
                    cte.cycle.mark_default = try self.primary();
                }
                try self.expectWord("USING");
                cte.cycle.path = try self.identifier();
                cte.cycle.present = true;
            }
        }

        /// `name, ...` as column nodes linked by `next`.
        fn nameList(self: *Self) Error!u16 {
            var head: u16 = none;
            var last: u16 = none;
            while (true) {
                const node = try self.pool.add(.{ .kind = .column, .name = try self.identifier() });
                if (last == none) head = node else self.pool.nodes[last].next = node;
                last = node;
                if (!try self.takeSymbol(.comma)) break;
            }
            return head;
        }

        /// UNION/EXCEPT (left-associative) over INTERSECT terms.
        fn setExpression(self: *Self) Error!u16 {
            var left = try self.setTerm();
            while (self.mode == .standard and (self.isWord("UNION") or self.isWord("EXCEPT"))) {
                const op: ast.SetOp = if (self.isWord("UNION")) .@"union" else .except;
                try self.advance();
                const all = try self.setQuantifier();
                const right = try self.setTerm();
                left = try self.setNode(op, all, left, right);
            }
            return left;
        }

        fn setTerm(self: *Self) Error!u16 {
            var left = try self.setPrimary();
            while (self.mode == .standard and try self.takeWord("INTERSECT")) {
                const all = try self.setQuantifier();
                const right = try self.setPrimary();
                left = try self.setNode(.intersect, all, left, right);
            }
            return left;
        }

        fn setQuantifier(self: *Self) Error!bool {
            if (try self.takeWord("ALL")) return true;
            _ = try self.takeWord("DISTINCT");
            return false;
        }

        fn setNode(self: *Self, op: ast.SetOp, all: bool, left: u16, right: u16) Error!u16 {
            if (self.tokens.dialect == .tds) {
                const lhs = &self.pool.queries[left];
                const rhs = &self.pool.queries[right];
                if ((lhs.with_ties and lhs.order_count == 0) or (rhs.with_ties and rhs.order_count == 0)) return error.Syntax;
            }
            self.pool.complex = true;
            const index = try self.pool.newQuery();
            const block = &self.pool.queries[index];
            block.set_op = op;
            block.set_all = all;
            block.left = left;
            block.right = right;
            return index;
        }

        /// At `(`: whether the first token past this and any further `(`
        /// starts a query block, so the parentheses open a query expression
        /// such as `((SELECT ...) UNION ...)` rather than a join group (F855,
        /// B11 wave 5). Looks ahead without consuming.
        /// In FROM (`in_from`), `((SELECT ...) alias JOIN ...)` is a join
        /// group: the token after the `)` matching the current `(` decides
        /// (`)`, a set operator or a query tail clause continue the query).
        fn parenthesizedQuery(self: *Self, in_from: bool) Error!bool {
            var copy = self.tokens;
            var depth: usize = 1;
            var token = try copy.next();
            while (token.kind == .symbol and token.symbol == .lparen) : (token = try copy.next()) {
                if (depth == max_paren_lookahead) return false;
                depth += 1;
            }
            if (!(token.isWord("SELECT") or token.isWord("WITH") or token.isWord("VALUES") or token.isWord("TABLE"))) return false;
            if (!in_from) return true;
            // Scan to the `)` that closes the current `(` (depth 1).
            while (true) {
                if (token.kind == .end) return false;
                if (token.kind == .symbol and token.symbol == .lparen) depth += 1;
                if (token.kind == .symbol and token.symbol == .rparen) {
                    depth -= 1;
                    if (depth == 0) break;
                }
                token = try copy.next();
            }
            const after = try copy.next();
            return (after.kind == .symbol and after.symbol == .rparen) or after.isWord("UNION") or after.isWord("INTERSECT") or
                after.isWord("EXCEPT") or after.isWord("ORDER") or after.isWord("LIMIT") or after.isWord("OFFSET") or after.isWord("FETCH");
        }

        const max_paren_lookahead: usize = 64;

        /// A token that starts a query block: SELECT, WITH, VALUES, TABLE.
        /// At `(`: a select_with_parens that a set operation or a query
        /// clause continues (`((SELECT 2) UNION SELECT 2)`), so the
        /// enclosing parentheses hold a query, not an expression.
        fn parenthesizedQueryAhead(self: *Self) Error!bool {
            const saved_tokens = self.tokens;
            const saved_current = self.current;
            const saved_peeked = self.peeked;
            const saved_after = self.after_peek;
            const saved_has = self.has_peek;
            defer {
                self.tokens = saved_tokens;
                self.current = saved_current;
                self.peeked = saved_peeked;
                self.after_peek = saved_after;
                self.has_peek = saved_has;
            }
            var depth: usize = 0;
            while (self.isSymbol(.lparen)) {
                depth += 1;
                self.advance() catch return false;
            }
            if (!self.queryWord()) return false;
            while (depth != 0) {
                if (self.current.kind == .end) return false;
                if (self.isSymbol(.lparen)) depth += 1 else if (self.isSymbol(.rparen)) depth -= 1;
                self.advance() catch return false;
            }
            return self.isWord("UNION") or self.isWord("INTERSECT") or self.isWord("EXCEPT") or self.isWord("ORDER") or
                self.isWord("LIMIT") or self.isWord("OFFSET") or self.isWord("FETCH");
        }

        /// `((SELECT ...))` closing right after: a select_with_parens, not
        /// an a_expr such as `(SELECT ...)::text[]` (ANY's argument).
        fn parenthesizedQueryOnly(self: *Self) Error!bool {
            const saved_tokens = self.tokens;
            const saved_current = self.current;
            const saved_peeked = self.peeked;
            const saved_after = self.after_peek;
            const saved_has = self.has_peek;
            defer {
                self.tokens = saved_tokens;
                self.current = saved_current;
                self.peeked = saved_peeked;
                self.after_peek = saved_after;
                self.has_peek = saved_has;
            }
            var depth: usize = 0;
            while (self.isSymbol(.lparen)) {
                depth += 1;
                self.advance() catch return false;
            }
            if (!self.queryWord()) return false;
            while (depth != 0) {
                if (self.current.kind == .end) return false;
                if (self.isSymbol(.lparen)) depth += 1 else if (self.isSymbol(.rparen)) depth -= 1;
                self.advance() catch return false;
            }
            return self.isSymbol(.rparen) or self.isWord("UNION") or self.isWord("INTERSECT") or self.isWord("EXCEPT") or
                self.isWord("ORDER") or self.isWord("LIMIT") or self.isWord("OFFSET") or self.isWord("FETCH");
        }

        fn queryWord(self: *const Self) bool {
            return self.isWord("SELECT") or (self.mode == .standard and (self.isWord("WITH") or self.isWord("VALUES") or self.isWord("TABLE")));
        }

        fn setPrimary(self: *Self) Error!u16 {
            if (self.mode == .standard and try self.takeSymbol(.lparen)) {
                const inner = try self.query();
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
                return inner;
            }
            if (self.mode == .standard and self.isWord("VALUES")) return self.valuesBlock();
            if (self.mode == .standard and self.isWord("TABLE")) return self.tableBlock();
            try self.expectWord("SELECT");
            return self.core();
        }

        const GroupingKind = enum { expression, empty, rollup, cube, sets };

        /// PostgreSQL's limit on expanded grouping sets (54001).
        const max_grouping_sets: usize = 4096;

        /// GROUP BY [ALL | DISTINCT] element, ... (B11). Elements are
        /// expressions, `()`, ROLLUP / CUBE (items may be composite `(a, b)`)
        /// and GROUPING SETS (nested elements). A plain list, one ROLLUP of
        /// plain expressions and a lone `()` keep the original grouping and
        /// ROLLUP representation; anything else expands to the cross product
        /// of the elements' sets (PostgreSQL expand_grouping_sets) as bit
        /// masks over `out.group` positions in Select.grouping_sets.
        fn groupClause(self: *Self, out: *Ast.Select) Error!void {
            if (try self.takeWord("DISTINCT")) out.group_distinct = true else _ = try self.takeWord("ALL");
            var sets = try self.maskNode(0);
            var elements: usize = 0;
            var plain = true;
            var lone: GroupingKind = .expression;
            var lone_simple = true;
            // The elements as written, once one is not a plain key.
            var tree: u16 = none;
            var tree_last: u16 = none;
            while (true) {
                const kind = try self.groupingKind();
                var simple = true;
                const first = out.group_count;
                var written: u16 = none;
                const element = try self.groupingElement(out, kind, true, &simple, if (kind == .expression) null else &written);
                if (kind != .expression) {
                    if (plain) try self.groupingKeys(&tree, &tree_last, 0, first);
                    plain = false;
                    self.linkNode(&tree, &tree_last, written);
                } else if (!plain) try self.groupingKeys(&tree, &tree_last, first, out.group_count);
                lone = kind;
                lone_simple = simple;
                sets = try self.productSets(sets, element);
                elements += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            if (plain) return;
            if (out.group_count > 64) return self.over(.group_keys, error.StatementTooComplex);
            out.grouping_tree = tree;
            if (elements == 1 and (lone == .empty or (lone == .rollup and lone_simple))) {
                out.rollup = true;
                return;
            }
            if (out.group_count > 64) return self.over(.group_keys, error.StatementTooComplex);
            out.grouping_sets = sets;
        }

        fn groupingKind(self: *Self) Error!GroupingKind {
            if (self.mode != .standard) return .expression;
            const next = try self.peek();
            const lparen = next.kind == .symbol and next.symbol == .lparen;
            if (self.isSymbol(.lparen) and next.kind == .symbol and next.symbol == .rparen) return .empty;
            if (self.isWord("ROLLUP") and lparen) return .rollup;
            if (self.rawWord("cube") and lparen) return .cube;
            if (self.rawWord("grouping") and wordIs(self.source, next, "sets")) return .sets;
            return .expression;
        }

        fn maskNode(self: *Self, mask: u64) Error!u16 {
            return self.pool.add(.{ .kind = .int_literal, .integer = @bitCast(mask) });
        }

        fn maskOf(self: *const Self, node: u16) u64 {
            return @bitCast(self.pool.nodes[node].integer);
        }

        /// Appends `id` as a grouping key and returns its bit.
        fn groupBit(self: *Self, out: *Ast.Select, id: u16) Error!u64 {
            if (out.group_count == config.list_keys) return self.over(.list_keys, error.ColumnCapacity);
            self.pool.nodes[id].next = none;
            out.group[out.group_count] = id;
            out.group_count += 1;
            // Set masks cover the first 64 keys: a plain GROUP BY may have
            // more (up to the list_keys limit) and uses no mask; grouping
            // sets, ROLLUP and CUBE beyond 64 keys are refused below.
            if (out.group_count > 64) return 0;
            return @as(u64, 1) << @intCast(out.group_count - 1);
        }

        /// Links one element of Select.grouping_tree per key of
        /// `first..end` (flatten_grouping_sets: a top-level `(a, b)` is
        /// `a, b`).
        fn groupingKeys(self: *Self, head: *u16, last: *u16, first: usize, end: usize) Error!void {
            for (first..end) |position| self.linkNode(head, last, try self.groupingSimple(position, position + 1));
        }

        /// The `.simple` node of the grouping keys `first..end`.
        fn groupingSimple(self: *Self, first: usize, end: usize) Error!u16 {
            var keys: u16 = none;
            var last: u16 = none;
            for (first..end) |position| {
                const key = try self.groupingNode(.key, none);
                self.pool.nodes[key].column = @intCast(position);
                self.linkNode(&keys, &last, key);
            }
            return self.groupingNode(.simple, keys);
        }

        fn groupingNode(self: *Self, kind: ast.GroupingNode, content: u16) Error!u16 {
            return self.pool.add(.{ .kind = .int_literal, .integer = @intFromEnum(kind), .b = content });
        }

        fn linkNode(self: *Self, head: *u16, last: *u16, id: u16) void {
            if (head.* == none) head.* = id else self.pool.nodes[last.*].next = id;
            last.* = id;
        }

        /// One expression or, written as `(a, b, ...)`, a composite set.
        /// `simple` turns false for a composite.
        fn groupingItem(self: *Self, out: *Ast.Select, simple: *bool) Error!u64 {
            const parenthesized = self.isSymbol(.lparen);
            const id = try self.expression();
            if (!parenthesized or self.pool.nodes[id].kind != .row_constructor) return self.groupBit(out, id);
            simple.* = false;
            var mask: u64 = 0;
            var member = self.pool.nodes[id].b;
            while (member != none) {
                const next = self.pool.nodes[member].next;
                mask |= try self.groupBit(out, member);
                member = next;
            }
            return mask;
        }

        /// The grouping sets of one element as a mask list.
        fn groupingElement(self: *Self, out: *Ast.Select, kind: GroupingKind, top: bool, simple: *bool, written: ?*u16) Error!u16 {
            try self.enter();
            defer self.leave();
            switch (kind) {
                .empty => {
                    try self.advance();
                    try self.advance();
                    if (written) |to| to.* = try self.groupingNode(.empty, none);
                    return self.maskNode(0);
                },
                .expression => {
                    const first = out.group_count;
                    const mask = try self.groupingItem(out, simple);
                    if (written) |to| to.* = try self.groupingSimple(first, out.group_count);
                    return self.maskNode(mask);
                },
                .rollup, .cube => {
                    try self.advance();
                    try self.expectSymbol(.lparen);
                    var items: [config.list_keys]u64 = undefined;
                    var count: usize = 0;
                    var content: u16 = none;
                    var content_last: u16 = none;
                    while (true) {
                        if (count == config.list_keys) return self.over(.list_keys, error.ColumnCapacity);
                        const first = out.group_count;
                        items[count] = try self.groupingItem(out, simple);
                        self.linkNode(&content, &content_last, try self.groupingSimple(first, out.group_count));
                        count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    if (written) |to| to.* = try self.groupingNode(if (kind == .rollup) .rollup else .cube, content);
                    var head: u16 = none;
                    var last: u16 = none;
                    if (kind == .rollup) {
                        // PostgreSQL order: the longest prefix first, () last.
                        var size = count + 1;
                        while (size != 0) {
                            size -= 1;
                            var mask: u64 = 0;
                            for (items[0..size]) |item| mask |= item;
                            try self.appendMask(&head, &last, mask);
                        }
                    } else {
                        // PostgreSQL: CUBE is limited to 12 elements (54000).
                        if (count > 12) return self.overList("elements in one CUBE", 12, error.ProgramLimitExceeded);
                        for (0..@as(usize, 1) << @intCast(count)) |subset| {
                            var mask: u64 = 0;
                            for (items[0..count], 0..) |item, bit| {
                                if ((subset >> @intCast(bit)) & 1 != 0) mask |= item;
                            }
                            try self.appendMask(&head, &last, mask);
                        }
                    }
                    return head;
                },
                .sets => {
                    try self.advance();
                    try self.advance();
                    try self.expectSymbol(.lparen);
                    simple.* = false;
                    var head: u16 = none;
                    var last: u16 = none;
                    var total: usize = 0;
                    var content: u16 = none;
                    var content_last: u16 = none;
                    while (true) {
                        const inner = try self.groupingKind();
                        var item: u16 = none;
                        var nested = try self.groupingElement(out, inner, false, simple, &item);
                        // GROUPING SETS inside GROUPING SETS is flattened.
                        if (inner == .sets) item = self.pool.nodes[item].b;
                        while (item != none) {
                            const next = self.pool.nodes[item].next;
                            self.pool.nodes[item].next = none;
                            self.linkNode(&content, &content_last, item);
                            item = next;
                        }
                        while (nested != none) : (nested = self.pool.nodes[nested].next) {
                            total += 1;
                            if (total > max_grouping_sets) return self.over(.grouping_sets, error.StatementTooComplex);
                            try self.appendMask(&head, &last, self.maskOf(nested));
                        }
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                    if (written) |to| to.* = try self.groupingNode(.sets, content);
                    _ = top;
                    return head;
                },
            }
        }

        fn appendMask(self: *Self, head: *u16, last: *u16, mask: u64) Error!void {
            const node = try self.maskNode(mask);
            if (head.* == none) head.* = node else self.pool.nodes[last.*].next = node;
            last.* = node;
        }

        /// Cross product of two mask lists (left-major), at most 4096 sets.
        fn productSets(self: *Self, left: u16, right: u16) Error!u16 {
            var head: u16 = none;
            var last: u16 = none;
            var total: usize = 0;
            var a = left;
            while (a != none) : (a = self.pool.nodes[a].next) {
                var b = right;
                while (b != none) : (b = self.pool.nodes[b].next) {
                    total += 1;
                    if (total > max_grouping_sets) return self.over(.grouping_sets, error.StatementTooComplex);
                    try self.appendMask(&head, &last, self.maskOf(a) | self.maskOf(b));
                }
            }
            return head;
        }

        /// VALUES (e, ...) [, (e, ...)] ...: a query block of literal rows
        /// whose columns are column1..columnN. Every row has the same width
        /// (42601 otherwise); DEFAULT belongs to INSERT only.
        fn valuesBlock(self: *Self) Error!u16 {
            try self.expectWord("VALUES");
            self.pool.complex = true;
            const index = try self.pool.newQuery();
            var width: usize = 0;
            var previous: u16 = none;
            while (true) {
                try self.expectSymbol(.lparen);
                const row = try self.pool.add(.{ .kind = .values_row });
                var count: usize = 0;
                var last: u16 = none;
                while (true) {
                    if (count == config.columns) return self.over(.columns, error.ColumnCapacity);
                    const item = try self.expression();
                    if (last == none) self.pool.nodes[row].b = item else self.pool.nodes[last].next = item;
                    try self.pool.raise(row, item);
                    last = item;
                    count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                if (previous == none) {
                    self.pool.queries[index].values = row;
                    width = count;
                } else {
                    if (count != width) return error.Syntax;
                    self.pool.nodes[previous].next = row;
                }
                previous = row;
                if (!try self.takeSymbol(.comma)) break;
            }
            self.pool.queries[index].count = width;
            return index;
        }

        /// TABLE [ONLY] name: SELECT * FROM name.
        fn tableBlock(self: *Self) Error!u16 {
            try self.expectWord("TABLE");
            _ = try self.takeWord("ONLY");
            const index = try self.pool.newQuery();
            const out = &self.pool.queries[index];
            var item: Ast.FromItem = .{ .join = .first, .name = try self.identifier() };
            if (try self.takeSymbol(.dot)) {
                item.schema = item.name;
                item.name = try self.identifier();
            }
            out.items[0] = item;
            out.item_count = 1;
            try self.pool.pushTarget(out, .{ .star = true });
            out.from = .{ .schema = item.schema, .name = item.name };
            return index;
        }

        /// SELECT [DISTINCT [ON (exprs)] | ALL] targets [FROM items] [WHERE]
        /// [GROUP BY exprs] [HAVING expr].
        fn core(self: *Self) Error!u16 {
            const index = try self.pool.newQuery();
            const out = &self.pool.queries[index];
            if (self.mode == .standard and try self.takeWord("DISTINCT")) {
                self.pool.complex = true;
                out.distinct = true;
                if (try self.takeWord("ON")) {
                    try self.expectSymbol(.lparen);
                    while (true) {
                        if (out.distinct_on_count == config.list_keys) return self.over(.list_keys, error.ColumnCapacity);
                        out.distinct_on[out.distinct_on_count] = try self.expression();
                        out.distinct_on_count += 1;
                        if (!try self.takeSymbol(.comma)) break;
                    }
                    try self.expectSymbol(.rparen);
                }
            } else if (self.mode == .standard) _ = try self.takeWord("ALL");
            if (self.tokens.dialect == .tds and self.rawWord("top")) {
                self.last_native_syntax = self.current.start;
                try self.advance();
                try self.countValue(&out.limit, &out.negative_limit);
                if (out.negative_limit or out.limit > 0x7fff_ffff_ffff_ffff) return error.InvalidRowCountInLimit;
                out.limit_present = true;
                if (try self.takeRaw("percent")) return error.UnsupportedStatement;
                if (try self.takeWord("WITH")) {
                    try self.expectWord("TIES");
                    out.with_ties = true;
                    self.pool.complex = true;
                }
            }
            var star = false;
            // An empty target list (PostgreSQL's opt_target_list): a
            // zero-column row per input row. gram.y: DISTINCT needs targets.
            const no_targets = self.mode == .standard and self.tokens.dialect == .postgres and !out.distinct and self.emptyTargetList();
            if (no_targets) self.pool.complex = true;
            while (!no_targets) {
                if (out.count == types.projectionColumns(config)) return self.over(.projection_columns, error.ColumnCapacity);
                if (out.count == config.columns) self.pool.complex = true;
                var target: Ast.Target = .{};
                if (try self.takeSymbol(.star)) {
                    target.star = true;
                    star = true;
                } else {
                    const target_start = self.pool.len;
                    target.expr = try self.expression();
                    const n = &self.pool.nodes[target.expr];
                    if (n.kind == .column and n.star) {
                        // t.* (without FROM: a variable's fields, else
                        // the binder's 42P01, as PostgreSQL)
                        target.star = true;
                        self.pool.complex = true;
                    } else {
                        if (self.mode == .standard and self.tokens.dialect == .postgres and !self.pool.complex and n.kind == .function) {
                            var buf: [64]u8 = undefined;
                            if (identText(self.source, n.name, &buf)) |name| {
                                if (types.same(name, "unnest") or types.same(name, "generate_subscripts")) self.pool.complex = true;
                            }
                        }
                        // Set-returning built-ins anywhere in a target run in
                        // the query engine's ProjectSet (composite lane).
                        if (self.mode == .standard and self.tokens.dialect == .postgres and !self.pool.complex and self.setCallParsed(target_start)) self.pool.complex = true;
                        target.expression_end = self.previous_end;
                        target.alias = try self.bareAlias();
                    }
                }
                try self.pool.pushTarget(out, target);
                if (!try self.takeSymbol(.comma)) break;
            }
            if (self.mode == .standard and self.tokens.dialect == .postgres and self.isWord("INTO")) try self.selectInto();
            if (try self.takeWord("FROM")) {
                try self.fromList(out);
            } else if (star) return error.Syntax;
            out.where = try self.where();
            if (self.mode == .standard and try self.takeWord("GROUP")) {
                try self.expectWord("BY");
                self.pool.complex = true;
                try self.groupClause(out);
            }
            if (self.mode == .standard and try self.takeWord("HAVING")) {
                self.pool.complex = true;
                out.having = try self.expression();
            }
            if(self.mode==.standard and try self.takeWord("WINDOW")) {
                self.pool.complex=true;var previous:u16=none;
                while(true) {
                    const name=try self.identifier();try self.expectWord("AS");
                    const owner=try self.pool.add(.{.kind=.null_literal});
                    const window=try self.windowSpec(owner,false);
                    self.pool.windows[window].definition=name;
                    if(previous==none) out.window_defs=window else self.pool.windows[previous].next=window;
                    previous=window;if(!try self.takeSymbol(.comma)) break;
                }
            }
            return index;
        }

        /// The token after SELECT [ALL | DISTINCT] ends an empty target list.
        fn emptyTargetList(self: *const Self) bool {
            if (self.current.kind == .end) return true;
            if (self.isSymbol(.semicolon) or self.isSymbol(.rparen)) return true;
            inline for (.{ "FROM", "WHERE", "GROUP", "HAVING", "WINDOW", "UNION", "INTERSECT", "EXCEPT", "ORDER", "LIMIT", "OFFSET", "FETCH", "FOR", "INTO", "RETURNING" }) |word| {
                if (self.isWord(word)) return true;
            }
            return false;
        }

        fn fromList(self: *Self, out: *Ast.Select) Error!void {
            try self.fromItem(out, .first);
            while (self.mode == .standard) {
                if (try self.takeSymbol(.comma)) {
                    const start = out.item_count;
                    try self.fromItem(out, .cross);
                    out.items[start].comma_separated = true;
                    // JOIN binds tighter than the comma: `a, b FULL JOIN c`
                    // joins b and c, then crosses a with the result. Inner
                    // and LEFT joins associate either way; a RIGHT or FULL
                    // join makes the chain one operand.
                    var joined = false;
                    while (try self.joinClause(out)) joined = true;
                    if (joined) {
                        var nullable = false;
                        for (out.items[start + 1 .. out.item_count]) |*item| {
                            if (item.join == .right or item.join == .full) nullable = true;
                        }
                        if (nullable) {
                            // A parenthesized first operand starts at the
                            // same item: left-deep, so the wider group holds it.
                            out.items[start].group_end = @intCast(out.item_count - 1);
                            self.pool.complex = true;
                        }
                    }
                    continue;
                }
                if (!try self.joinClause(out)) break;
            }
            if (out.item_count == 1 and out.items[0].query == none and plainItem(&out.items[0])) {
                out.from = .{ .schema = out.items[0].schema, .name = out.items[0].name, .alias = out.items[0].alias };
            } else self.pool.complex = true;
        }

        /// `( joined_table )` after its `(`: a parenthesized join tree whose
        /// items follow in `out.items`. The first item carries the outer
        /// join `kind`; as a right operand it records the group's last
        /// item, so the executor joins the whole group (a left operand is
        /// already left-deep). `((SELECT ...)) alias` is one derived table.
        /// An alias on a join tree is outside the subset (0A000).
        fn joinGroup(self: *Self, out: *Ast.Select, kind: ast.JoinKind) Error!void {
            const start = out.item_count;
            try self.fromItem(out, kind);
            var joined = false;
            while (try self.joinClause(out)) joined = true;
            try self.expectSymbol(.rparen);
            self.pool.complex = true;
            if (!joined and out.item_count == start + 1) {
                const only = &out.items[start];
                if (only.query == none or only.alias != null) return error.Syntax;
                only.alias = try self.bareAlias();
                return;
            }
            // `((a JOIN b ON ...))`: redundant parentheses keep the inner group.
            if (self.mode == .standard and (self.isWord("AS") or self.current.kind == .quoted_word or (self.current.kind == .word and !lexer.reserved(self.current.keyword)))) {
                // `(a JOIN b ...) AS alias [(columns)]`: the join's columns
                // under one name, its own items hidden (transformFromClauseItem
                // with a join alias): a LATERAL `SELECT *` over the group.
                const index = try self.pool.newQuery();
                const inner = &self.pool.queries[index];
                const count = out.item_count - start;
                for (out.items[start..out.item_count], 0..) |*moved, position| {
                    var copy = moved.*;
                    if (position == 0) copy.join = .first;
                    if (copy.group_end != none) copy.group_end -= @intCast(start);
                    inner.items[position] = copy;
                }
                inner.item_count = count;
                try self.pool.pushTarget(inner, .{ .star = true });
                out.item_count = start;
                var item: Ast.FromItem = .{ .join = kind, .query = index, .lateral = true, .join_alias = true };
                try self.itemAliases(&item);
                out.items[start] = item;
                out.item_count = start + 1;
                return;
            }
            if (kind != .first) out.items[start].group_end = @intCast(out.item_count - 1);
        }

        /// `[AS] alias [(column, ...)]` after a derived join group.
        fn itemAliases(self: *Self, item: *Ast.FromItem) Error!void {
            item.alias = try self.bareAlias();
            if (item.alias == null or !self.isSymbol(.lparen)) return;
            try self.advance();
            var last: u16 = none;
            while (true) {
                const node = try self.pool.add(.{ .kind = .column, .name = try self.columnAlias() });
                if (last == none) item.column_aliases = node else self.pool.nodes[last].next = node;
                last = node;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        /// A FROM item the simple single-table path can scan as written.
        fn plainItem(item: *const Ast.FromItem) bool {
            return item.function == none and item.sample_method == 0 and item.column_aliases == none and item.group_end == none;
        }

        /// One `[NATURAL] [INNER|LEFT|RIGHT|FULL [OUTER]|CROSS] JOIN operand
        /// [ON e | USING (c, ...)]`; false when no join keyword follows. The
        /// condition belongs to the operand's first item (a parenthesized
        /// group's start). NATURAL takes neither ON nor USING (42601).
        fn joinClause(self: *Self, out: *Ast.Select) Error!bool {
            const natural = try self.takeWord("NATURAL");
            var kind: ast.JoinKind = .inner;
            if (try self.takeWord("JOIN")) {
                kind = .inner;
            } else if (try self.takeWord("INNER")) {
                try self.expectWord("JOIN");
            } else if (!natural and try self.takeWord("CROSS")) {
                if (self.tokens.dialect == .tds and self.rawWord("apply")) return self.applyOperand(out, .cross);
                try self.expectWord("JOIN");
                kind = .cross;
            } else if (!natural and self.tokens.dialect == .tds and try self.takeWord("OUTER")) {
                if (!self.rawWord("apply")) return error.Syntax;
                return self.applyOperand(out, .left);
            } else if (self.isWord("LEFT") or self.isWord("RIGHT") or self.isWord("FULL")) {
                kind = if (self.isWord("LEFT")) .left else if (self.isWord("RIGHT")) .right else .full;
                try self.advance();
                _ = try self.takeWord("OUTER");
                try self.expectWord("JOIN");
            } else {
                if (natural) return error.Syntax;
                return false;
            }
            const start = out.item_count;
            try self.fromItem(out, kind);
            if (kind == .cross) return true;
            // `a LEFT JOIN b LEFT JOIN c ON x ON y`: without ON / USING
            // yet, the right operand is itself a joined table (b ... c).
            if (!natural and self.mode == .standard and self.tokens.dialect == .postgres and !self.isWord("ON") and !self.isWord("USING")) {
                var nested = false;
                while (try self.joinClause(out)) nested = true;
                if (nested) {
                    // `x JOIN (a JOIN b ...) JOIN c ON ... ON ...`: the group
                    // starting here is the wider one's left-deep head.
                    out.items[start].group_end = @intCast(out.item_count - 1);
                    self.pool.complex = true;
                }
            }
            const item = &out.items[start];
            if (natural) {
                item.natural = true;
                self.pool.complex = true;
                return true;
            }
            if (try self.takeWord("ON")) {
                item.on = try self.expression();
            } else if (try self.takeWord("USING")) {
                try self.expectSymbol(.lparen);
                while (true) {
                    if (item.using.len == config.columns) return self.over(.columns, error.ColumnCapacity);
                    try self.pool.pushName(&item.using, try self.identifier(), 0);
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                // USING (...) AS alias (F404, B11 wave 5): AS is required.
                if (self.mode == .standard and try self.takeWord("AS")) {
                    item.using_alias = try self.identifier();
                    self.pool.complex = true;
                }
            } else return error.Syntax;
            return true;
        }

        /// APPLY is a correlated right operand without an ON predicate.
        /// OUTER APPLY null-extends that operand when it produces no rows.
        fn applyOperand(self: *Self, out: *Ast.Select, kind: ast.JoinKind) Error!bool {
            self.last_native_syntax = self.current.start;
            try self.advance();
            if (!self.isSymbol(.lparen)) return error.UnsupportedStatement;
            const index = out.item_count;
            try self.fromItem(out, kind);
            if (out.item_count != index + 1 or out.items[index].query == none or out.items[index].alias == null) return error.Syntax;
            out.items[index].lateral = true;
            return true;
        }

        fn fromItem(self: *Self, out: *Ast.Select, kind: ast.JoinKind) Error!void {
            if (out.item_count == config.relations) return self.over(.relations, error.StatementTooComplex);
            var item: Ast.FromItem = .{ .join = kind };
            var unnamed = false;
            // LATERAL (B11): the item sees the FROM items before it.
            if (self.mode == .standard and try self.takeWord("LATERAL")) {
                item.lateral = true;
                self.pool.complex = true;
            }
            if (self.mode == .standard and try self.takeSymbol(.lparen)) {
                if (!self.queryWord() and !(self.isSymbol(.lparen) and try self.parenthesizedQuery(true))) {
                    if (item.lateral) return error.Syntax;
                    return self.joinGroup(out, kind);
                }
                item.query = try self.query();
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
            } else if (self.mode == .standard and self.isWord("ROWS") and wordIs(self.source, try self.peek(), "from")) {
                // ROWS FROM (f(...)) [WITH ORDINALITY] (round 2, routines
                // lane): one function is that function in FROM. Several
                // zip their rows (nodeFunctionscan), which is not run here.
                try self.advance();
                try self.advance();
                try self.expectSymbol(.lparen);
                item.name = try self.identifier();
                if (try self.takeSymbol(.dot)) {
                    item.schema = item.name;
                    item.name = try self.identifier();
                }
                if (!self.isSymbol(.lparen)) return error.Syntax;
                item.function = try self.functionCall(item.name);
                if (item.schema) |schema| if (self.tokens.dialect == .postgres and self.pool.nodes[item.function].kind == .function and self.pool.nodes[item.function].qualifier.len == 0) {
                    self.pool.nodes[item.function].qualifier = schema;
                };
                // `f() AS (name type, ...)`: the function's column
                // definition list; one function takes it as the item's.
                if (self.isWord("AS")) {
                    try self.advance();
                    item.column_aliases = try self.columnDefinitionList();
                }
                // Several functions: the calls chain through `next`
                // (binder bindRowsFrom zips their rows); each call's own
                // column definition list is in its `a` (round 16).
                var last = item.function;
                while (try self.takeSymbol(.comma)) {
                    if (item.column_aliases != none) {
                        self.pool.nodes[item.function].a = item.column_aliases;
                        item.column_aliases = none;
                    }
                    var name = try self.identifier();
                    var qualifier: ?ast.Ident = null;
                    if (try self.takeSymbol(.dot)) {
                        qualifier = name;
                        name = try self.identifier();
                    }
                    if (!self.isSymbol(.lparen)) return error.Syntax;
                    const call = try self.functionCall(name);
                    if (qualifier) |schema| self.pool.nodes[call].qualifier = schema;
                    self.pool.nodes[last].next = call;
                    last = call;
                    if (self.isWord("AS")) {
                        try self.advance();
                        self.pool.nodes[call].a = try self.columnDefinitionList();
                    }
                }
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
                if (self.isWord("WITH") and wordIs(self.source, try self.peek(), "ordinality")) {
                    try self.advance();
                    try self.advance();
                    item.ordinality = true;
                }
            } else {
                if (self.mode == .standard and try self.takeWord("ONLY")) item.only = true;
                // ONLY (name): the parenthesized form (S111, ddl-dml).
                const wrapped = item.only and try self.takeSymbol(.lparen);
                // func_expr_common_subexpr: the SQL-syntax functions are
                // FROM items as written (CURRENT_DATE, CAST(... AS ...)).
                const sql_syntax = !item.only and try self.fromSyntaxFunction();
                item.name = if (sql_syntax) .{ .span = .{ .start = self.current.start, .len = self.current.len }, .len = self.current.len } else try self.identifier();
                // FigureColname gives these another name than the word.
                unnamed = sql_syntax and (wordIs(self.source, self.current, "cast") or wordIs(self.source, self.current, "trim") or wordIs(self.source, self.current, "collation"));
                if (sql_syntax) {
                    item.function = try self.primary();
                } else if (self.mode == .standard and try self.takeSymbol(.dot)) {
                    item.schema = item.name;
                    item.name = try self.identifier();
                    try self.catalogTail(&item.schema, &item.name);
                }
                if (wrapped) try self.expectSymbol(.rparen);
                // A function call in FROM (B11), implicitly LATERAL, with
                // optional WITH ORDINALITY.
                if (sql_syntax or (self.mode == .standard and !item.only and self.isSymbol(.lparen))) {
                    if (!sql_syntax) item.function = if (item.schema == null and !item.name.quoted and types.keyword(item.name.span.slice(self.source), "json_table")) try self.jsonTable(item.name) else if (item.schema == null and !item.name.quoted and types.keyword(item.name.span.slice(self.source), "xmltable")) try self.xmlTable(item.name) else blk: {
                        self.from_call = true;
                        const call = try self.functionCall(item.name);
                        // `schema.f(...)`: the call names its schema, as
                        // in an expression (a stored view's qualified call,
                        // pg_temp.f()).
                        if (item.schema) |schema| if (self.tokens.dialect == .postgres and self.pool.nodes[call].kind == .function and self.pool.nodes[call].qualifier.len == 0) {
                            self.pool.nodes[call].qualifier = schema;
                        };
                        break :blk call;
                    };
                    self.pool.complex = true;
                    if (self.isWord("WITH") and wordIs(self.source, try self.peek(), "ordinality")) {
                        try self.advance();
                        try self.advance();
                        item.ordinality = true;
                    }
                } else {
                    if (item.lateral) return error.Syntax;
                    if (self.mode == .standard and !item.only) _ = try self.takeSymbol(.star);
                }
            }
            // `AS (name type, ...)`: a column definition list with no
            // alias (a function returning record keeps its own name).
            var coldefs_only = false;
            if (self.mode == .standard and item.function != none and self.isWord("AS") and blk: {
                const after = try self.peek();
                break :blk after.kind == .symbol and after.symbol == .lparen;
            }) {
                try self.advance();
                coldefs_only = true;
            }
            item.alias = if (coldefs_only or (self.mode == .standard and self.rawWord("tablesample"))) null else try self.bareAlias();
            if (unnamed and item.alias == null) return error.UnsupportedStatement;
            // `alias (column, ...)`: column aliases (B11).
            if (self.mode == .standard and (item.alias != null or coldefs_only) and self.isSymbol(.lparen)) {
                // ROWS FROM's own definition list and outer aliases.
                if (item.column_aliases != none) return error.UnsupportedStatement;
                try self.advance();
                var last: u16 = none;
                while (true) {
                    const node = try self.pool.add(.{ .kind = .column, .name = try self.columnAlias() });
                    // `name type` is a column definition list entry of a
                    // function returning record (B11 wave 7, functions
                    // lane: jsonb_to_record): `boolean` marks it, the type
                    // is in cast_type / typmod.
                    if (item.function != none and !self.isSymbol(.comma) and !self.isSymbol(.rparen)) {
                        if (typeWord(self.current) or try self.catalogTypeAhead()) {
                            const spec = try self.typeName();
                            self.pool.nodes[node].cast_type = spec.ty;
                            self.pool.nodes[node].typmod = spec.typmod;
                        } else if (self.rawWord("record")) {
                            // An anonymous row, or an array of them.
                            try self.advance();
                            self.pool.nodes[node].cast_type = (try self.typeArraySuffix(.{ .ty = .record })).ty;
                        } else {
                            // A user type (a composite type): `qualifier`
                            // names it, `star` marks it; the binder
                            // resolves it.
                            const named = try self.qualifiedName();
                            if (named.schema != null or self.isSymbol(.lbracket)) return error.UnsupportedStatement;
                            self.pool.nodes[node].qualifier = named.name;
                            self.pool.nodes[node].star = true;
                            self.pool.nodes[node].cast_type = .unknown;
                        }
                        self.pool.nodes[node].boolean = true;
                    }
                    if (last == none) item.column_aliases = node else self.pool.nodes[last].next = node;
                    last = node;
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
            }
            // TABLESAMPLE method (argument, ...) [REPEATABLE (seed)] (B11).
            if (self.mode == .standard and self.rawWord("tablesample")) {
                if (item.query != none or item.function != none or item.lateral) return error.Syntax;
                try self.advance();
                if (self.rawWord("bernoulli")) {
                    item.sample_method = 1;
                } else if (self.isWord("SYSTEM") or self.rawWord("system")) {
                    item.sample_method = 2;
                } else {
                    // An unknown method: the binder reports it (42704, at
                    // its name, kept as the argument list's name).
                    item.sample_method = unknown_sample_method;
                }
                const method: ast.Ident = if (item.sample_method == unknown_sample_method) try self.identCurrent() else .{};
                try self.advance();
                // The argument list; the binder checks the count (2202H).
                item.sample_percent = try self.arguments(.function, false);
                if (item.sample_method == unknown_sample_method) self.pool.nodes[item.sample_percent].name = method;
                if (try self.takeWord("REPEATABLE")) {
                    try self.expectSymbol(.lparen);
                    item.sample_seed = try self.expression();
                    try self.expectSymbol(.rparen);
                }
                self.pool.complex = true;
            }
            out.items[out.item_count] = item;
            out.item_count += 1;
        }

        /// A LIMIT/OFFSET/FETCH count. The integer forms of countValue keep
        /// their exact behavior; any other expression (`(1+1)`, `'5'`, a
        /// subquery or an outer reference) is kept in `expression` for the
        /// binder (B11), which folds constants and otherwise evaluates it
        /// once per execution of the query block.
        fn countClause(self: *Self, value: *u64, negative: *bool, expr_out: *u16) Error!void {
            const saved_tokens = self.tokens;
            const saved_current = self.current;
            const saved_peeked = self.peeked;
            const saved_after = self.after_peek;
            const saved_has = self.has_peek;
            const saved_value = value.*;
            const saved_negative = negative.*;
            if (self.countValue(value, negative)) |_| {
                if (!(self.mode == .standard and self.current.kind == .symbol and self.current.symbol != .rparen and self.current.symbol != .semicolon and self.current.symbol != .comma)) return;
            } else |err| {
                if (err != error.Syntax or self.mode != .standard) return err;
            }
            self.tokens = saved_tokens;
            self.current = saved_current;
            self.peeked = saved_peeked;
            self.after_peek = saved_after;
            self.has_peek = saved_has;
            value.* = saved_value;
            negative.* = saved_negative;
            expr_out.* = try self.expression();
            self.pool.complex = true;
        }

        /// A LIMIT/OFFSET/FETCH count; negative counts are reported by the
        /// binder (2201W / 2201X) after name resolution, as PostgreSQL
        /// reports them at execution. One pair of parentheses is accepted,
        /// since the wire codecs splice a negative bound parameter as `(-n)`.
        fn countValue(self: *Self, value: *u64, negative: *bool) Error!void {
            const parenthesized = try self.takeSymbol(.lparen);
            const minus = try self.takeSymbol(.minus);
            if (self.current.kind == .decimal) {
                // An integer beyond u64 (bigint out of range, as PostgreSQL).
                for (self.current.raw(self.source)) |byte| if (!types.digit(byte)) return error.Syntax;
                return error.IntegerOverflow;
            }
            if (self.current.kind != .integer) return error.Syntax;
            // A bigint count (22003 "bigint out of range" beyond it): a u64
            // past maxInt(i64) would also alias LIMIT ALL's sentinel and
            // overflow the deparser's i64 (B12 wave 7, RB-10).
            if (self.current.integer > 0x7fff_ffff_ffff_ffff and !(minus and self.current.integer == 0x8000_0000_0000_0000)) return error.IntegerOverflow;
            value.* = self.current.integer;
            try self.advance();
            if (parenthesized) try self.expectSymbol(.rparen);
            if (minus and value.* != 0) negative.* = true;
        }

        /// One SET item: `column = value`, or a multiple-column assignment
        /// `(a, b) = (v1, v2)` / `= ROW(...)` expanded into one item per
        /// column (42601 when the counts differ; a sub-SELECT source is 0A000).
        fn setItem(self: *Self, items: *ast.Run) Error!void {
            if (self.mode != .standard or !self.isSymbol(.lparen)) {
                if (items.len == config.columns) return error.DuplicateColumn;
                const column = try self.identifier();
                var indirection: u16 = none;
                if (self.mode == .standard and (self.isSymbol(.lbracket) or (self.tokens.dialect == .postgres and self.isSymbol(.dot)))) {
                    const base = try self.pool.add(.{ .kind = .column, .name = column });
                    const tree = try self.fieldTail(try self.subscriptTail(base));
                    // Subscripts only: array_set over the column here.
                    if (self.pool.nodes[tree].kind == .function and self.pool.nodes[tree].b == base) return self.subscriptedSetItem(items, column, base, tree);
                    indirection = tree;
                }
                try self.expectSymbol(.eq);
                // A plain assignment after a subscripted one: 42601.
                if (self.mode == .standard) for (self.pool.assignmentsOf(items.*)) |*item| {
                    const previous = &self.pool.nodes[item.value];
                    if (previous.kind != .function or previous.func != .array_set) continue;
                    var a: [64]u8 = undefined;
                    var b: [64]u8 = undefined;
                    const left = identText(self.source, item.column, &a) orelse continue;
                    const right = identText(self.source, column, &b) orelse continue;
                    if (types.same(left, right)) return error.Syntax;
                };
                const value = try self.valueItem();
                return self.pool.pushAssignment(items, .{ .column = column, .value = value, .indirection = indirection });
            }
            try self.advance();
            // The target columns, kept in the statement's name list; a
            // subscripted one (`f2[1]`) assigns through array_set.
            var names: ast.Run = .{};
            var targets: MultiTargets = .{};
            while (true) {
                if (names.len == config.columns) return error.DuplicateColumn;
                const ident = try self.identifier();
                if (self.mode == .standard and self.isSymbol(.lbracket)) {
                    if (targets.count == targets.trees.len) return error.UnsupportedStatement;
                    const base = try self.pool.add(.{ .kind = .column, .name = ident });
                    const tree = try self.subscriptTail(base);
                    if (self.pool.nodes[tree].kind != .function or self.pool.nodes[tree].b != base) return error.UnsupportedStatement;
                    targets.positions[targets.count] = @intCast(names.len);
                    targets.trees[targets.count] = tree;
                    targets.bases[targets.count] = base;
                    targets.count += 1;
                }
                try self.pool.pushName(&names, ident, 0);
                if (!try self.takeSymbol(.comma)) break;
            }
            const width: usize = names.len;
            try self.expectSymbol(.rparen);
            try self.expectSymbol(.eq);
            const row = try self.takeWord("ROW");
            if (!row and self.isSymbol(.lparen) and ((try self.peek()).isWord("SELECT") or (try self.peek()).isWord("WITH"))) {
                // `(a, b) = (SELECT x, y ...)` (B12 wave 7): one field of the
                // sub-SELECT's row per column (the subquery is parsed once
                // per column; an uncorrelated one runs once per statement).
                const saved_tokens = self.tokens;
                const saved_current = self.current;
                const saved_peeked = self.peeked;
                const saved_after = self.after_peek;
                const saved_has = self.has_peek;
                for (0..width) |index| {
                    const column = self.pool.names[names.start + index];
                    if (index != 0) {
                        self.tokens = saved_tokens;
                        self.current = saved_current;
                        self.peeked = saved_peeked;
                        self.after_peek = saved_after;
                        self.has_peek = saved_has;
                    }
                    try self.expectSymbol(.lparen);
                    const query_index = try self.query();
                    try self.expectSymbol(.rparen);
                    self.pool.complex = true;
                    if (items.len == config.columns) return error.DuplicateColumn;
                    const node = try self.pool.add(.{ .kind = .scalar_subquery, .integer = query_index, .boolean = true, .column = @intCast(index), .relation = @intCast(width) });
                    try self.pool.pushAssignment(items, .{ .column = column, .value = try self.subscriptedTarget(&targets, index, node) });
                }
                return;
            }
            // `(a) = (v)` is a parenthesized scalar, not a row: 42601.
            if (!row and width == 1) return error.Syntax;
            try self.expectSymbol(.lparen);
            for (0..width) |index| {
                const column = self.pool.names[names.start + index];
                if (index != 0) try self.expectSymbol(.comma);
                if (items.len == config.columns) return error.DuplicateColumn;
                const value = try self.valueItem();
                if (index == 0 and width > 1 and self.isSymbol(.rparen)) {
                    if (targets.count != 0) return error.UnsupportedStatement;
                    return self.singleSourceSet(items, names, row, value);
                }
                try self.pool.pushAssignment(items, .{ .column = column, .value = try self.subscriptedTarget(&targets, index, value) });
            }
            try self.expectSymbol(.rparen);
        }

        /// The subscripted targets of a multiple-column SET list.
        const MultiTargets = struct {
            positions: [8]u16 = undefined,
            trees: [8]u16 = undefined,
            bases: [8]u16 = undefined,
            count: usize = 0,
        };

        /// Target `index`'s value: as written, or array_set over the
        /// column when the target is subscripted (as subscriptedSetItem).
        fn subscriptedTarget(self: *Self, targets: *const MultiTargets, index: usize, value: u16) Error!u16 {
            for (0..targets.count) |at| {
                if (targets.positions[at] != index) continue;
                if (self.pool.nodes[value].kind == .default_value) return error.UnsupportedStatement;
                const tree = targets.trees[at];
                const base = targets.bases[at];
                self.pool.nodes[tree].func = .array_set;
                self.pool.nodes[value].next = self.pool.nodes[base].next;
                self.pool.nodes[base].next = value;
                try self.pool.raise(tree, value);
                return tree;
            }
            return value;
        }

        /// `(a, b) = ROW(v.*)`: the star's fields by position, one per
        /// column (transformMultiAssignRef over the expanded RowExpr).
        /// `(a, b) = (expr)` is no RowExpr: a field_select marked
        /// `boolean` the binder refuses with PostgreSQL's 42601.
        fn singleSourceSet(self: *Self, items: *ast.Run, names: ast.Run, row: bool, value: u16) Error!void {
            try self.expectSymbol(.rparen);
            const source = self.pool.nodes[value];
            if (!row) {
                const marker = try self.pool.add(.{ .kind = .field_select, .a = value, .boolean = true });
                try self.pool.raise(marker, value);
                return self.pool.pushAssignment(items, .{ .column = self.pool.names[names.start], .value = marker });
            }
            if (source.kind != .column or !source.star) return error.Syntax;
            for (0..names.len) |index| {
                if (index != 0 and items.len == config.columns) return error.DuplicateColumn;
                const base = if (index == 0) value else try self.pool.add(.{ .kind = .column, .star = true, .qualifier = source.qualifier });
                const record = try self.pool.add(.{ .kind = .row_constructor, .b = base });
                try self.pool.raise(record, base);
                const field = try self.pool.add(.{ .kind = .field_select, .a = record, .integer = @intCast(index) });
                try self.pool.raise(field, record);
                try self.pool.pushAssignment(items, .{ .column = self.pool.names[names.start + index], .value = field });
            }
        }

        /// `column[...] = value` (B11 wave 4): the column becomes
        /// array_set(column, value, subscripts...). Further subscripted
        /// assignments to the same column apply to the previous result.
        fn subscriptedSetItem(self: *Self, items: *ast.Run, column: ast.Ident, base: u16, node: u16) Error!void {
            try self.expectSymbol(.eq);
            const assigned = try self.valueItem();
            if (self.pool.nodes[assigned].kind == .default_value) return error.UnsupportedStatement;
            self.pool.nodes[node].func = .array_set;
            self.pool.nodes[assigned].next = self.pool.nodes[base].next;
            self.pool.nodes[base].next = assigned;
            try self.pool.raise(node, assigned);
            var wanted_buffer: [64]u8 = undefined;
            const wanted = identText(self.source, column, &wanted_buffer);
            for (self.pool.assignmentsMut(items.*)) |*item| {
                var buffer: [64]u8 = undefined;
                const name = identText(self.source, item.column, &buffer);
                if (wanted == null or name == null or !types.same(wanted.?, name.?)) continue;
                const previous = &self.pool.nodes[item.value];
                // A plain assignment of the same column: 42601.
                if (previous.kind != .function or previous.func != .array_set) return error.Syntax;
                const next = self.pool.nodes[base].next;
                self.pool.nodes[base] = self.pool.nodes[item.value];
                self.pool.nodes[base].next = next;
                item.value = node;
                return;
            }
            try self.pool.pushAssignment(items, .{ .column = column, .value = node });
        }

        /// An xml_attribute node: `expr [AS name]`; without AS the value must
        /// be a column reference, whose name it takes (42601 otherwise).
        fn xmlAttribute(self: *Self) Error!u16 {
            const value_node = try self.expression();
            var attribute_name: ast.Ident = .{};
            if (try self.takeWord("AS")) {
                attribute_name = if (self.current.kind == .quoted_word) try self.identifier() else try self.label();
            } else {
                // An unnamed value that is not a column reference keeps an
                // empty name: the binder reports it (42601).
                const n = self.pool.nodes[value_node];
                if (n.kind == .column) attribute_name = n.name;
            }
            const node = try self.pool.add(.{ .kind = .function, .func = .xml_attribute, .name = attribute_name, .b = value_node });
            try self.pool.raise(node, value_node);
            return node;
        }

        /// XMLELEMENT(NAME n [, XMLATTRIBUTES(...)] [, content ...]),
        /// XMLFOREST(expr [AS n], ...), XMLPI(NAME n [, content]) and
        /// XMLROOT(xml, VERSION v | NO VALUE [, STANDALONE YES | NO | NO VALUE]).
        fn xmlPublishing(self: *Self) Error!u16 {
            const word = self.current;
            const call_name = try self.identifier();
            try self.expectSymbol(.lparen);
            var items: [64]u16 = undefined;
            var count: usize = 0;
            var call: ast.Node = .{ .kind = .function, .name = call_name };
            if (wordIs(self.source, word, "xmlforest")) {
                call.func = .xmlforest;
                while (true) {
                    if (count == items.len) return self.overList("arguments in one XML publishing call", items.len, error.StatementTooComplex);
                    items[count] = try self.xmlAttribute();
                    count += 1;
                    if (!try self.takeSymbol(.comma)) break;
                }
            } else if (wordIs(self.source, word, "xmlroot")) {
                call.func = .xmlroot;
                items[0] = try self.expression();
                count = 1;
                try self.expectSymbol(.comma);
                if (!try self.takeRaw("version")) return error.Syntax;
                var flags: i64 = 0;
                if (try self.takeWord("NO")) {
                    if (!try self.takeWord("VALUE")) return error.Syntax;
                } else {
                    items[1] = try self.expression();
                    count = 2;
                    flags |= 1;
                }
                if (try self.takeSymbol(.comma)) {
                    if (!try self.takeRaw("standalone")) return error.Syntax;
                    if (try self.takeWord("NO")) {
                        flags |= if (try self.takeWord("VALUE")) @as(i64, 3) << 1 else @as(i64, 2) << 1;
                    } else if (try self.takeRaw("yes")) {
                        flags |= @as(i64, 1) << 1;
                    } else return error.Syntax;
                }
                call.integer = flags;
            } else {
                const pi = wordIs(self.source, word, "xmlpi");
                call.func = if (pi) .xmlpi else .xmlelement;
                if (!try self.takeRaw("name")) return error.Syntax;
                const element = if (self.current.kind == .quoted_word) try self.identifier() else try self.label();
                items[0] = try self.pool.add(.{ .kind = .function, .func = .xml_name, .name = element });
                count = 1;
                var attributes: usize = 0;
                while (try self.takeSymbol(.comma)) {
                    if (count == items.len) return self.overList("arguments in one XML publishing call", items.len, error.StatementTooComplex);
                    if (!pi and count == 1 and self.rawWord("xmlattributes") and lparenNext(try self.peek())) {
                        try self.advance();
                        try self.expectSymbol(.lparen);
                        while (true) {
                            if (count == items.len) return self.overList("arguments in one XML publishing call", items.len, error.StatementTooComplex);
                            items[count] = try self.xmlAttribute();
                            count += 1;
                            attributes += 1;
                            if (!try self.takeSymbol(.comma)) break;
                        }
                        try self.expectSymbol(.rparen);
                        continue;
                    }
                    if (pi and count == 2) return error.Syntax;
                    items[count] = try self.expression();
                    count += 1;
                }
                call.integer = @intCast(attributes);
            }
            try self.expectSymbol(.rparen);
            for (0..count) |index| self.pool.nodes[items[index]].next = if (index + 1 < count) items[index + 1] else none;
            call.b = items[0];
            const node = try self.pool.add(call);
            for (items[0..count]) |item| try self.pool.raise(node, item);
            return node;
        }

        /// PostgreSQL reserved and type/function-name keywords the tokenizer
        /// does not classify: never a bare (AS-less) UPDATE/DELETE alias.
        fn reservedWord(raw: []const u8) bool {
            const words = [_][]const u8{
                "analyse", "analyze", "array", "both", "check", "collate", "column", "current_catalog", "current_role",
                "current_time", "current_user", "deferrable", "foreign", "grant", "initially", "leading",
                "localtime", "localtimestamp", "placing", "references", "session_user", "system_user", "trailing",
                "unique", "user", "variadic", "authorization", "binary", "collation", "concurrently", "current_schema",
                "freeze", "isnull", "notnull", "overlaps", "similar", "tablesample", "verbose",
            };
            for (words) |word| if (types.keyword(raw, word)) return true;
            return false;
        }

        /// UPDATE / DELETE target alias: AS label, or a bare identifier that
        /// is not a PostgreSQL reserved word.
        fn targetAlias(self: *Self) Error!?ast.Ident {
            if (self.tokens.dialect == .tds and self.rawWord("output")) return null;
            if (try self.takeWord("AS")) return try self.label();
            if (self.current.kind == .quoted_word) return try self.identifier();
            if (self.current.kind == .word and !lexer.reserved(self.current.keyword) and !reservedWord(self.current.raw(self.source))) return try self.identifier();
            return null;
        }

        /// A FROM / USING list parsed into its own query block.
        fn fromBlock(self: *Self) Error!u16 {
            const block = try self.pool.newQuery();
            try self.fromList(&self.pool.queries[block]);
            try self.pool.pushTarget(&self.pool.queries[block], .{ .star = true });
            return block;
        }

        fn update(self: *Self) Error!Ast.Update {
            const action = try self.orAction();
            const only = self.mode == .standard and try self.takeWord("ONLY");
            var out: Ast.Update = .{ .table = try self.identifier(), .only = only, .or_action = action };
            if (self.mode == .standard and try self.takeSymbol(.dot)) {
                out.schema = out.table;
                out.table = try self.identifier();
                try self.catalogTail(&out.schema, &out.table);
            }
            if (self.mode == .standard) out.alias = try self.targetAlias();
            try self.expectWord("SET");
            while (true) {
                try self.setItem(&out.assignments);
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.outputClause(&out.returning);
            if (self.mode == .standard and try self.takeWord("FROM")) out.from = try self.fromBlock();
            if (try self.currentOf()) |cursor| out.current_of = cursor else out.where = try self.where();
            try self.returningClause(&out.returning);
            try self.finish();
            return out;
        }

        fn delete(self: *Self) Error!Ast.Delete {
            try self.expectWord("FROM");
            const only = self.mode == .standard and try self.takeWord("ONLY");
            var out: Ast.Delete = .{ .table = try self.identifier(), .only = only };
            if (self.mode == .standard and try self.takeSymbol(.dot)) {
                out.schema = out.table;
                out.table = try self.identifier();
                try self.catalogTail(&out.schema, &out.table);
            }
            if (self.mode == .standard) out.alias = try self.targetAlias();
            try self.outputClause(&out.returning);
            if (self.mode == .standard and try self.takeWord("USING")) out.using = try self.fromBlock();
            if (try self.currentOf()) |cursor| out.current_of = cursor else out.where = try self.where();
            try self.returningClause(&out.returning);
            try self.finish();
            return out;
        }

        // ---- expressions ------------------------------------------------

        /// A token that cannot continue an expression after a bare column.
        /// A type name that continues past its first word (or into a
        /// modifier) before a typed literal: DOUBLE PRECISION, TIMESTAMP/TIME
        /// WITH[OUT] TIME ZONE, CHARACTER VARYING, NUMERIC(p,s), ...
        fn multiwordType(token: Token, after: Token) bool {
            const lparen = after.kind == .symbol and after.symbol == .lparen;
            return (token.isWord("DOUBLE") and after.isWord("PRECISION")) or
                ((token.isWord("TIMESTAMP") or token.isWord("TIME")) and (after.isWord("WITH") or after.isWord("WITHOUT"))) or
                ((token.isWord("CHARACTER") or token.isWord("CHAR") or token.isWord("BIT") or token.isWord("NCHAR")) and after.isWord("VARYING")) or
                (token.isWord("NATIONAL") and (after.isWord("CHARACTER") or after.isWord("CHAR"))) or (lparen and token.isWord("NCHAR")) or
                (lparen and (token.isWord("NUMERIC") or token.isWord("DECIMAL") or token.isWord("TIMESTAMP") or token.isWord("TIMESTAMPTZ") or
                token.isWord("TIME") or token.isWord("TIMETZ") or token.isWord("VARCHAR") or token.isWord("CHARACTER") or token.isWord("CHAR") or token.isWord("BPCHAR") or
                token.isWord("BIT") or token.isWord("VARBIT")));
        }

        fn ends(token: Token) bool {
            return switch (token.kind) {
                .end => true,
                .symbol => token.symbol == .comma or token.symbol == .rparen or token.symbol == .semicolon,
                .quoted_word => true,
                .word => switch (token.keyword) {
                    .from, .as, .where, .order, .limit, .asc, .desc, .nulls => true,
                    .group, .having, .@"union", .intersect, .except, .offset, .fetch, .join, .inner, .left, .right, .full, .cross, .on, .using, .natural, .window => true,
                    // AT TIME ZONE continues the expression.
                    .at => false,
                    else => !lexer.reserved(token.keyword),
                },
                else => false,
            };
        }

        pub fn expression(self: *Self) Error!u16 {
            try self.enter();
            defer self.leave();
            const outer_b_expr = self.b_expr;
            self.b_expr = false;
            defer self.b_expr = outer_b_expr;
            // Fast path for the common bare column (projection lists).
            const niladic = wordIs(self.source, self.current, "current_timestamp") or wordIs(self.source, self.current, "current_date") or
                wordIs(self.source, self.current, "current_time") or wordIs(self.source, self.current, "localtime") or wordIs(self.source, self.current, "localtimestamp") or
                (self.mode == .standard and (wordIs(self.source, self.current, "current_user") or wordIs(self.source, self.current, "current_role") or
                wordIs(self.source, self.current, "session_user") or wordIs(self.source, self.current, "system_user") or wordIs(self.source, self.current, "user") or
                wordIs(self.source, self.current, "current_catalog") or wordIs(self.source, self.current, "current_schema")));
            if ((self.current.kind == .word and !lexer.reserved(self.current.keyword) and !niladic) or self.current.kind == .quoted_word) {
                const after = try self.peek();
                // COLLATE and SIMILAR (not lexer keywords) continue the expression.
                if (ends(after) and !wordIs(self.source, after, "collate") and !wordIs(self.source, after, "similar") and
                    !wordIs(self.source, after, "operator") and !wordIs(self.source, after, "isnull") and !wordIs(self.source, after, "notnull") and !(typeWord(self.current) and multiwordType(self.current, after))) {
                    const name = try self.identifier();
                    return self.pool.add(.{ .kind = .column, .name = name });
                }
            }
            var left = try self.andExpr();
            var chain: Balance = .{ .kind = .or_op };
            while (try self.takeWord("OR")) {
                const right = try self.andExpr();
                left = try chain.link(self, left, right);
            }
            return chain.finish(self, left);
        }

        fn andExpr(self: *Self) Error!u16 {
            var left = try self.notExpr();
            var chain: Balance = .{ .kind = .and_op };
            while (try self.takeWord("AND")) {
                const right = try self.notExpr();
                left = try chain.link(self, left, right);
            }
            return chain.finish(self, left);
        }

        fn notExpr(self: *Self) Error!u16 {
            if (try self.takeWord("NOT")) {
                try self.enter();
                defer self.leave();
                const operand = try self.notExpr();
                return self.pool.add(.{ .kind = .not_op, .a = operand });
            }
            return self.isExpr();
        }

        fn isExpr(self: *Self) Error!u16 {
            var left = try self.comparison();
            while (true) {
                // PostgreSQL's postfix ISNULL / NOTNULL (a_expr ISNULL).
                if (self.tokens.dialect == .postgres) {
                    if (try self.takeRaw("isnull")) {
                        left = try self.pool.add(.{ .kind = .test_op, .test_kind = .is_null, .a = left });
                        continue;
                    }
                    if (try self.takeRaw("notnull")) {
                        left = try self.pool.add(.{ .kind = .test_op, .test_kind = .is_not_null, .a = left });
                        continue;
                    }
                }
                if (!try self.takeWord("IS")) break;
                const negated = try self.takeWord("NOT");
                if (try self.takeWord("DISTINCT")) {
                    try self.expectWord("FROM");
                    const right = try self.comparison();
                    left = try self.pool.add(.{ .kind = .binary, .op = if (negated) .is_not_distinct else .is_distinct, .a = left, .b = right });
                    continue;
                }
                if (self.mode == .standard and (self.rawWord("normalized") or self.rawWord("nfc") or self.rawWord("nfd") or self.rawWord("nfkc") or self.rawWord("nfkd"))) {
                    left = try self.normalizedTail(left, negated);
                    continue;
                }
                if (self.mode == .standard and self.tokens.dialect == .postgres and try self.takeRaw("document")) {
                    // IS [NOT] DOCUMENT (B11 wave 5 xml lane).
                    const test_node = try self.pool.add(.{ .kind = .function, .func = .xml_call, .b = left, .integer = @intFromEnum(ast.XmlFn.is_document) });
                    try self.pool.raise(test_node, left);
                    left = test_node;
                    if (negated) {
                        left = try self.pool.add(.{ .kind = .not_op, .a = test_node });
                        try self.pool.raise(left, test_node);
                    }
                    continue;
                }
                if (self.mode == .standard and self.tokens.dialect == .postgres and try self.takeRaw("json")) {
                    // IS [NOT] JSON [VALUE|ARRAY|OBJECT|SCALAR] [WITH|WITHOUT UNIQUE [KEYS]].
                    var flags: i64 = if (negated) 8 else 0;
                    if (try self.takeRaw("value")) {} else if (try self.takeRaw("array")) {
                        flags |= 1;
                    } else if (try self.takeRaw("object")) {
                        flags |= 2;
                    } else if (try self.takeRaw("scalar")) flags |= 3;
                    if (try self.takeRaw("with")) {
                        if (!try self.takeRaw("unique")) return error.Syntax;
                        _ = try self.takeRaw("keys");
                        flags |= 4;
                    } else if (try self.takeRaw("without")) {
                        if (!try self.takeRaw("unique")) return error.Syntax;
                        _ = try self.takeRaw("keys");
                    }
                    const node = try self.pool.add(.{ .kind = .function, .func = .is_json, .b = left, .integer = flags });
                    try self.pool.raise(node, left);
                    left = node;
                    continue;
                }
                const kind: ast.Test = if (try self.takeWord("NULL"))
                    (if (negated) .is_not_null else .is_null)
                else if (try self.takeWord("TRUE"))
                    (if (negated) .is_not_true else .is_true)
                else if (try self.takeWord("FALSE"))
                    (if (negated) .is_not_false else .is_false)
                else if (try self.takeWord("UNKNOWN"))
                    (if (negated) .is_not_unknown else .is_unknown)
                else
                    return error.Syntax;
                left = try self.pool.add(.{ .kind = .test_op, .test_kind = kind, .a = left });
            }
            return left;
        }

        fn comparisonOp(self: *const Self) ?ast.Op {
            if (self.current.kind != .symbol) return null;
            return switch (self.current.symbol) {
                .eq => .eq,
                .ne => .ne,
                .lt => .lt,
                .le => .le,
                .gt => .gt,
                .ge => .ge,
                else => null,
            };
        }

        fn comparison(self: *Self) Error!u16 {
            var left = try self.pattern();
            while (self.comparisonOp()) |op| {
                // The operator's offset (+1) for op_error's position.
                const op_at = self.current.start + 1;
                try self.advance();
                if (self.hasQuantifier()) {
                    left = try self.quantified(left, op, op_at);
                    left = try self.otherTail(left);
                    left = try self.patternTail(left);
                    continue;
                }
                const right = try self.pattern();
                // Ordinary comparisons are non-associative in PostgreSQL.
                if (self.comparisonOp() != null) return error.Syntax;
                return self.pool.add(.{ .kind = .binary, .op = op, .a = left, .b = right, .text = .{ .start = op_at, .end = 0, .len = 0 } });
            }
            return left;
        }

        fn hasQuantifier(self: *const Self) bool {
            return self.mode == .standard and (self.isWord("ANY") or self.isWord("SOME") or self.isWord("ALL"));
        }

        /// `op_at`: the operator's offset + 1 (0 none), the sublink's
        /// location (gram.y's @2) for make_scalar_array_op's errors.
        fn quantified(self: *Self, left: u16, op: ast.Op, op_at: usize) Error!u16 {
            const all = self.isWord("ALL");
            try self.advance();
            try self.expectSymbol(.lparen);
            // A non-comparison operator (`a @@ ANY (array)`) has no
            // opposite: `symmetric` marks it, and ALL is evaluated as is.
            const generic = !comparisonOperator(op);
            const comparison_op = if (all and !generic) oppositeComparison(op) else op;
            var value: u16 = undefined;
            if (self.isWord("SELECT") or self.isWord("WITH") or self.isWord("VALUES") or self.isWord("TABLE") or (self.isSymbol(.lparen) and try self.parenthesizedQueryOnly())) {
                const inner = try self.query();
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
                const at: usize = if (op_at != 0) op_at - 1 else 0;
                // `boolean`: written `<> ALL` (stored as NOT = ANY, which
                // NOT IN is too; ruleutils prints the written form).
                value = try self.pool.add(.{ .kind = .in_subquery, .op = comparison_op, .negated = all, .boolean = all and op == .ne, .a = left, .integer = inner, .text = .{ .start = at, .end = at, .len = 0 } });
            } else {
                const array = try self.expression();
                try self.expectSymbol(.rparen);
                if (generic and self.isWord("SELECT")) return error.UnsupportedStatement;
                value = try self.pool.add(.{ .kind = .function, .func = .array_any, .op = comparison_op, .negated = all, .symmetric = generic, .b = left });
                self.pool.nodes[left].next = array;
                try self.pool.raise(value, left);
                try self.pool.raise(value, array);
            }
            // A completed sublink may be an operand of a tighter operator.
            value = try self.castTail(value);
            value = try self.collateTail(value);
            value = try self.atZoneTail(value);
            value = try self.exponentTail(value);
            value = try self.multiplicativeTail(value);
            return self.additiveTail(value);
        }

        fn comparisonOperator(op: ast.Op) bool {
            return switch (op) {
                .eq, .ne, .lt, .le, .gt, .ge => true,
                else => false,
            };
        }

        /// `a + ANY (array)` and the like: grammatical (a_expr subquery_Op
        /// sub_type '(' a_expr ')'); the binder refuses an operator that
        /// does not yield boolean (make_scalar_array_op). `text.start` is
        /// the operator's offset + 1, for the error position.
        fn quantifiedArithmetic(self: *Self, left: u16, op: ast.Op, op_at: usize) Error!u16 {
            const all = self.isWord("ALL");
            try self.advance();
            try self.expectSymbol(.lparen);
            if (self.isWord("SELECT") or self.isWord("WITH")) return error.Syntax;
            const array = try self.expression();
            try self.expectSymbol(.rparen);
            const value = try self.pool.add(.{ .kind = .function, .func = .array_any, .op = op, .negated = all, .b = left, .text = .{ .start = op_at, .end = 0, .len = 0 } });
            self.pool.nodes[left].next = array;
            try self.pool.raise(value, left);
            try self.pool.raise(value, array);
            return value;
        }

        /// `x [NOT] [I]LIKE ANY|ALL (array)` (~~ ANY, !~~ ALL ...): an
        /// array_any whose `integer` has like_flag, and not_like_flag for
        /// NOT LIKE; `negated` is ALL, as for comparisons.
        fn quantifiedLike(self: *Self, left: u16, not_like: bool, insensitive: bool) Error!u16 {
            const all = self.isWord("ALL");
            try self.advance();
            try self.expectSymbol(.lparen);
            if (self.isWord("SELECT") or self.isWord("WITH") or self.isSymbol(.lparen)) return error.Syntax;
            const array = try self.expression();
            try self.expectSymbol(.rparen);
            const flags: i64 = ast.like_any_flag | if (not_like) ast.not_like_any_flag else 0;
            const value = try self.pool.add(.{ .kind = .function, .func = .array_any, .op = .eq, .negated = all, .insensitive = insensitive, .integer = flags, .b = left });
            self.pool.nodes[left].next = array;
            try self.pool.raise(value, left);
            try self.pool.raise(value, array);
            return value;
        }

        /// `x ~ ANY|ALL (array)` (~*, !~, !~*): an array_any whose
        /// `integer` has regex_any_flag, and not_like_any_flag for the
        /// negated operators; `negated` is ALL, as for comparisons.
        fn quantifiedRegex(self: *Self, left: u16, not_match: bool, insensitive: bool) Error!u16 {
            const all = self.isWord("ALL");
            try self.advance();
            try self.expectSymbol(.lparen);
            if (self.isWord("SELECT") or self.isWord("WITH") or self.isSymbol(.lparen)) return error.Syntax;
            const array = try self.expression();
            try self.expectSymbol(.rparen);
            const flags: i64 = ast.regex_any_flag | if (not_match) ast.not_like_any_flag else 0;
            const value = try self.pool.add(.{ .kind = .function, .func = .array_any, .op = .eq, .negated = all, .insensitive = insensitive, .integer = flags, .b = left });
            self.pool.nodes[left].next = array;
            try self.pool.raise(value, left);
            try self.pool.raise(value, array);
            return value;
        }

        fn oppositeComparison(op: ast.Op) ast.Op {
            return switch (op) {
                .eq => .ne, .ne => .eq, .lt => .ge,
                .le => .gt, .gt => .le, .ge => .lt,
                else => unreachable,
            };
        }

        fn lparenNext(token: Token) bool {
            return token.kind == .symbol and token.symbol == .lparen;
        }

        fn patternKeyword(token: Token) bool {
            return token.isWord("IN") or token.isWord("LIKE") or token.isWord("ILIKE") or token.isWord("BETWEEN");
        }

        fn pattern(self: *Self) Error!u16 {
            const left = try self.other();
            return self.patternTail(left);
        }

        fn patternTail(self: *Self, left: u16) Error!u16 {
            var negated = false;
            if (self.isWord("NOT") and (patternKeyword(try self.peek()) or (self.mode == .standard and wordIs(self.source, try self.peek(), "similar")))) {
                try self.advance();
                negated = true;
            }
            // [NOT] SIMILAR TO pattern [ESCAPE escape]: a `.like` node with
            // op regex_match (similar_to_escape, then ~).
            if (self.mode == .standard and self.rawWord("similar") and wordIs(self.source, try self.peek(), "to")) {
                try self.advance();
                try self.advance();
                const pattern_node = try self.other();
                const escape_node = if (try self.takeRaw("escape")) try self.other() else none;
                return self.pool.add(.{ .kind = .like, .op = .regex_match, .negated = negated, .a = left, .b = pattern_node, .c = escape_node });
            }
            if (try self.takeWord("BETWEEN")) {
                const symmetric = try self.takeWord("SYMMETRIC");
                if (!symmetric) _ = try self.takeWord("ASYMMETRIC");
                // The lower bound is a b_expr (no COLLATE).
                const outer_b_expr = self.b_expr;
                self.b_expr = true;
                const low = self.other() catch |err| {
                    self.b_expr = outer_b_expr;
                    return err;
                };
                self.b_expr = outer_b_expr;
                try self.expectWord("AND");
                const high = try self.other();
                return self.pool.add(.{ .kind = .between, .negated = negated, .symmetric = symmetric, .a = left, .b = low, .c = high });
            }
            // 0-based for in_subquery (psqlcopy: COPY FROM WHERE's sublink
            // position), 1-based in in_list (query: 42883 at IN, end 0).
            const in_at = self.tokenStart();
            if (try self.takeWord("IN")) {
                try self.expectSymbol(.lparen);
                if (self.mode == .standard and self.queryWord()) {
                    const inner = try self.query();
                    try self.expectSymbol(.rparen);
                    self.pool.complex = true;
                    // `text` keeps the IN keyword's offset (the sublink's
                    // location, for COPY FROM WHERE's 0A000).
                    return self.pool.add(.{ .kind = .in_subquery, .op = .eq, .negated = negated, .a = left, .integer = inner, .text = .{ .start = in_at, .end = in_at, .len = 0 } });
                }
                const first = try self.expression();
                const node = try self.pool.add(.{ .kind = .in_list, .negated = negated, .a = left, .b = first, .text = .{ .start = in_at + 1, .end = 0, .len = 0 } });
                var last = first;
                while (try self.takeSymbol(.comma)) {
                    const item = try self.expression();
                    self.pool.nodes[last].next = item;
                    try self.pool.raise(node, item);
                    last = item;
                }
                try self.expectSymbol(.rparen);
                return node;
            }
            const insensitive = self.isWord("ILIKE");
            if (insensitive or self.isWord("LIKE")) {
                try self.advance();
                if (self.hasQuantifier()) return self.quantifiedLike(left, negated, insensitive);
                const pattern_node = try self.other();
                const escape_node = if (try self.takeRaw("escape")) try self.other() else none;
                return self.pool.add(.{ .kind = .like, .negated = negated, .insensitive = insensitive, .a = left, .b = pattern_node, .c = escape_node });
            }
            return left;
        }

        fn other(self: *Self) Error!u16 {
            return self.otherTail(try self.additive());
        }

        fn otherTail(self: *Self, initial: u16) Error!u16 {
            var left = initial;
            var runs: Runs = .{};
            while (true) {
                const qualified = self.mode == .standard and self.tokens.dialect == .postgres and
                    self.rawWord("operator") and lparenNext(try self.peek());
                // OPERATOR(schema.op) of a user operator: its schema.
                var op_schema: ast.Ident = .{};
                if (qualified) {
                    try self.advance();
                    try self.expectSymbol(.lparen);
                    const qualifier = try self.identifier();
                    op_schema = qualifier;
                    try self.expectSymbol(.dot);
                    if (self.current.kind != .symbol) return error.Syntax;
                    // A user operator may live in any schema (resolved on
                    // the path; round 2, routines lane).
                } else if (self.current.kind != .symbol) break;
                // `OPERATOR(s.||)`: another schema's operator is a user
                // operator whatever its name.
                const foreign = qualified and self.current.symbol != .user_op and !self.catalogQualifier(op_schema);
                const symbol = if (foreign) .user_op else self.current.symbol;
                if (!qualified and (symbol == .like_op or symbol == .not_like_op or symbol == .ilike_op or symbol == .not_ilike_op)) {
                    // ~~ !~~ ~~* !~~*: LIKE / ILIKE at operator precedence.
                    const like_at = self.current.start + 1;
                    try self.advance();
                    const like_pattern = try self.additive();
                    runs.mixed = true;
                    left = try self.pool.add(.{ .kind = .like, .negated = symbol == .not_like_op or symbol == .not_ilike_op, .insensitive = symbol == .ilike_op or symbol == .not_ilike_op, .a = left, .b = like_pattern, .c = none, .text = .{ .start = like_at, .end = 0, .len = 0 } });
                    // The operator form takes no ESCAPE clause: the error
                    // is at ESCAPE (not read as a column label).
                    if (self.rawWord("escape")) return error.Syntax;

                    continue;
                }
                const op: ast.Op = switch (symbol) {
                    .concat => .concat,
                    .pattern_lt => .pattern_lt,
                    .pattern_le => .pattern_le,
                    .pattern_ge => .pattern_ge,
                    .pattern_gt => .pattern_gt,

                    .arrow => .arrow,
                    .arrow_text => .arrow_text,
                    .path => .path,
                    .path_text => .path_text,
                    .contains => .contains,
                    .contained => .contained,
                    .question => .exists,
                    .ampersand => .bit_and,
                    .pipe => .bit_or,
                    .hash => .bit_xor,
                    .shift_left => .shift_left,
                    .shift_right => .shift_right,
                    .overlap => .overlap,
                    .over_left => .over_left,
                    .over_right => .over_right,
                    .adjacent => .adjacent,
                    .within_eq => .within_eq,
                    .contains_eq => .contains_eq,
                    .distance => .distance,
                    .same => .same,
                    .below => .below,
                    .above => .above,
                    .strict_below => .strict_below,
                    .strict_above => .strict_above,
                    .over_below => .over_below,
                    .over_above => .over_above,
                    .intersects => .intersects,
                    .horizontal => .horizontal,
                    .perpendicular => .perpendicular,
                    .parallel => .parallel,
                    .closest => .closest,
                    .question_pipe => .exists_any,
                    .question_amp => .exists_all,
                    .hash_minus => .delete_path,
                    .at_question => .path_exists,
                    .at_at => .path_match,
                    .tilde, .regex_icase, .not_regex, .not_regex_icase => .regex_match,
                    .star_eq => .image_eq,
                    .star_ne => .image_ne,
                    .star_lt => .image_lt,
                    .star_le => .image_le,
                    .star_gt => .image_gt,
                    .star_ge => .image_ge,
                    .user_op => .user_operator,
                    else => if (qualified) switch (symbol) {
                        .plus => .add,
                        .minus => .sub,
                        .star => .mul,
                        .slash => .div,
                        .percent => .mod,
                        else => self.comparisonOp() orelse return error.UndefinedFunction,
                    } else break,
                };
                const comparison_op = if (qualified and !foreign) self.comparisonOp() else null;
                // The operator's offset (+1; 0 none) for op_error's position.
                const op_at = self.current.start + 1;
                const op_len = if (symbol == .user_op) self.current.len else 0;
                try self.advance();
                if (qualified) try self.expectSymbol(.rparen);
                // `a @@ ANY (array)`: a quantified non-comparison operator.
                // `a *= ANY (array)` and the other record_image operators.
                const image = switch (symbol) {
                    .star_eq, .star_ne, .star_lt, .star_le, .star_gt, .star_ge => true,
                    else => false,
                };
                if (comparison_op == null and (symbol == .at_at or image) and self.hasQuantifier()) {
                    const after = try self.peek();
                    if (after.kind == .symbol and after.symbol == .lparen) {
                        left = try self.quantified(left, op, op_at);
                        runs.mixed = true;
                        continue;
                    }
                }
                // `a ~ ANY (array)` and ~*, !~, !~*: textregexeq and friends
                // over the array's elements.
                if (comparison_op == null and (symbol == .tilde or symbol == .regex_icase or symbol == .not_regex or symbol == .not_regex_icase) and self.hasQuantifier()) {
                    const after = try self.peek();
                    if (after.kind == .symbol and after.symbol == .lparen) {
                        left = try self.quantifiedRegex(left, symbol == .not_regex or symbol == .not_regex_icase, symbol == .regex_icase or symbol == .not_regex_icase);
                        runs.mixed = true;
                        continue;
                    }
                }
                if (comparison_op) |comparison_operator| {
                    if (self.hasQuantifier()) {
                        left = try self.quantified(left, comparison_operator, op_at);
                        runs.mixed = true;
                        continue;
                    }
                }
                const right = try self.additive();
                left = try runs.link(self, .{ .kind = .binary, .op = op, .a = left, .b = right, .text = .{ .start = if (qualified and op_len == 0) 0 else op_at, .end = 0, .len = op_len }, .qualifier = if (op_len != 0) op_schema else .{},
                    .insensitive = symbol == .regex_icase or symbol == .not_regex_icase, .negated = symbol == .not_regex or symbol == .not_regex_icase });
            }
            return runs.finish(self, left);
        }

        fn additive(self: *Self) Error!u16 {
            return self.additiveTail(try self.multiplicative());
        }

        fn additiveTail(self: *Self, initial: u16) Error!u16 {
            var left = initial;
            var runs: Runs = .{};
            while (self.isSymbol(.plus) or self.isSymbol(.minus)) {
                const op: ast.Op = if (self.isSymbol(.plus)) .add else .sub;
                // The operator's offset (+1) for op_error's position.
                const op_at = self.current.start + 1;
                try self.advance();
                if (self.hasQuantifier()) {
                    left = try self.quantifiedArithmetic(left, op, op_at);
                    continue;
                }
                const right = try self.multiplicative();
                left = try runs.link(self, .{ .kind = .binary, .op = op, .a = left, .b = right, .text = .{ .start = op_at, .end = 0, .len = 0 } });
            }
            return runs.finish(self, left);
        }

        fn multiplicative(self: *Self) Error!u16 {
            return self.multiplicativeTail(try self.exponent());
        }

        /// `a ^ b` (gram.y: left-associative, tighter than `*`, looser
        /// than AT TIME ZONE): a call of power(a, b).
        fn exponent(self: *Self) Error!u16 {
            return self.exponentTail(try self.atZone());
        }

        fn multiplicativeTail(self: *Self, initial: u16) Error!u16 {
            var left = try self.exponentTail(initial);
            var runs: Runs = .{};
            while (self.isSymbol(.star) or self.isSymbol(.slash) or self.isSymbol(.percent)) {
                const op: ast.Op = if (self.isSymbol(.star)) .mul else if (self.isSymbol(.slash)) .div else .mod;
                const op_at = self.current.start + 1;
                try self.advance();
                if (self.hasQuantifier()) {
                    left = try self.quantifiedArithmetic(left, op, op_at);
                    continue;
                }
                const right = try self.exponent();
                left = try runs.link(self, .{ .kind = .binary, .op = op, .a = left, .b = right, .text = .{ .start = op_at, .end = 0, .len = 0 } });
            }
            return runs.finish(self, left);
        }

        /// `a ^ b` (left-associative, tighter than `*`, looser than AT
        /// TIME ZONE): power(a, b) as an unnamed call (?column?).
        fn exponentTail(self: *Self, initial: u16) Error!u16 {
            var left = initial;
            while (self.mode == .standard and self.isSymbol(.caret)) {
                try self.enter();
                defer self.leave();
                try self.advance();
                const right = try self.atZone();
                self.pool.nodes[left].next = right;
                const call = try self.pool.add(.{ .kind = .function, .func = .power, .b = left });
                try self.pool.raise(call, left);
                try self.pool.raise(call, right);
                left = call;
            }
            return left;
        }

        /// `x AT TIME ZONE z` binds tighter than `*` and looser than COLLATE.
        fn atZone(self: *Self) Error!u16 {
            return self.atZoneTail(try self.collated());
        }

        /// `ORDER BY expr USING op` (transformSortClause's SORTBY_USING):
        /// `<` sorts ascending and `>` descending (NULLS default as for
        /// ASC/DESC); text_pattern_ops' `~<~` / `~>~` compare bytewise,
        /// which is the "C" collation's order; record_image's `*<` / `*>`
        /// order as `<` / `>`. Returns true when USING was written.
        fn orderUsing(self: *Self, key: *Ast.OrderKey) Error!bool {
            if (!try self.takeWord("USING")) return false;
            const start = self.current.start;
            var end = start;
            while (self.current.kind == .symbol and (end == start or self.current.start == end)) {
                const text = self.current.raw(self.source);
                var operator = text.len != 0;
                for (text) |byte| {
                    var known = false;
                    for ("~!@#^&|`?+-*/%<>=") |allowed| known = known or byte == allowed;
                    if (!known) operator = false;
                }
                if (!operator) break;
                end = self.current.end;
                try self.advance();
            }
            const op = self.source[start..end];
            for (Ast.using_operators[0..Ast.written_operators], 0..) |known, index| {
                if (types.same(known, op)) key.using = @intCast(index + 1);
            }
            if (key.using == 0) return error.Syntax;
            if (types.same(op, "<") or types.same(op, "*<")) {
                key.descending = false;
            } else if (types.same(op, ">") or types.same(op, "*>")) {
                key.descending = true;
            } else if (types.same(op, "~<~") or types.same(op, "~>~")) {
                key.descending = op[1] == '>';
                const target = &self.pool.nodes[key.expr];
                if (!target.collate_clause) {
                    target.collation = collation_module.c_oid;
                    target.collation_state = .explicit;
                    target.collate_clause = true;
                    key.using = @intCast(Ast.written_operators + 1 + @as(usize, @intFromBool(key.descending)));
                }
            }
            // Any other operator is refused by the binder once the key's
            // type is known (addTargetToSortList).
            return true;
        }

        /// `x COLLATE name` binds tighter than AT TIME ZONE and looser than
        /// unary minus.
        fn collated(self: *Self) Error!u16 {
            return self.collateTail(try self.unary());
        }

        /// COLLATE clauses mark their operand node (collation.sig): the
        /// binder checks the operand's type before the name (42804, then
        /// 42704 / 0A000). An outer clause replaces an inner valid one.
        fn collateTail(self: *Self, initial: u16) Error!u16 {
            while (self.mode == .standard and !self.b_expr and self.rawWord("collate")) {
                try self.advance();
                var value = try self.collationName();
                const target = &self.pool.nodes[initial];
                // The outermost clause decides (PostgreSQL nests them); an
                // inner clause naming a catalog collation is still resolved.
                if (target.collate_clause and target.collation_state == .pending) {
                    const slot = if (value.state == .pending) value.value else try self.pool.addCollationName(.{
                        .builtin = if (value.state == .explicit) value.value else 0,
                        .unsupported = value.state == .unsupported,
                    });
                    self.pool.collation_names[slot].inner = target.collation;
                    value = .{ .state = .pending, .value = slot };
                }
                target.collation = value.value;
                target.collation_state = value.state;
                target.collate_clause = true;
            }
            return initial;
        }

        /// `any_name` after COLLATE. An unqualified or pg_catalog-qualified
        /// name of a supported built-in collation is its OID; a built-in
        /// this engine cannot honour is unsupported (0A000, raised after
        /// the operand's type is checked); any other name is resolved by
        /// the binder through the catalog (user collations, wave 6).
        fn collationName(self: *Self) Error!ast.CollateClause {
            const first = try self.identifier();
            var name = first;
            var schema: ?ast.Ident = null;
            if (try self.takeSymbol(.dot)) {
                schema = first;
                name = if (self.tokens.dialect == .postgres) try self.label() else try self.identifier();
            }
            var buffer: [64]u8 = undefined;
            var catalog_schema = schema == null;
            if (schema) |qualifier| {
                if (identText(self.source, qualifier, &buffer)) |text| catalog_schema = types.same(text, "pg_catalog");
            }
            if (catalog_schema) if (identText(self.source, name, &buffer)) |text| {
                if (collation_module.builtinByName(text)) |oid| return .{ .state = .explicit, .value = oid };
                if (collation_module.foreignBuiltin(text)) return .{ .state = .unsupported };
            };
            const slot = try self.pool.addCollationName(.{ .schema = schema orelse .{}, .name = name });
            return .{ .state = .pending, .value = slot };
        }

        /// An identifier's name (quotes decoded, unquoted folded to lower
        /// case) when it fits `out`.
        fn identText(source: []const u8, ident: ast.Ident, out: *[64]u8) ?[]const u8 {
            if (ident.len > out.len) return null;
            identBytes(source, ident, out);
            return out[0..ident.len];
        }

        fn catalogQualifier(self: *const Self, name: ast.Ident) bool {
            var schema: [64]u8 = undefined;
            const spelling = identText(self.source, name, &schema) orelse return false;
            return types.same(spelling, "pg_catalog");
        }

        fn requireCatalogQualifier(self: *const Self, name: ast.Ident) Error!void {
            var schema: [64]u8 = undefined;
            const spelling = identText(self.source, name, &schema) orelse return error.UndefinedSchema;
            if (!types.same(spelling, "pg_catalog")) return error.UnsupportedStatement;
        }

        fn identBytes(source: []const u8, ident: ast.Ident, out: []u8) void {
            const raw = ident.span.slice(source);
            if (ident.quoted) {
                lexer.decodeQuotedIdentifier(source, .{ .start = ident.span.start, .end = ident.span.start + ident.span.len, .len = ident.len }, out);
            } else for (raw, 0..) |byte, index| {
                out[index] = types.lower(byte);
            }
        }

        fn atZoneTail(self: *Self, initial: u16) Error!u16 {
            var left = initial;
            while (self.isWord("AT")) {
                const after = try self.peek();
                // `x AT LOCAL`: the session time zone (PostgreSQL 17).
                if (wordIs(self.source, after, "local")) {
                    try self.advance();
                    try self.advance();
                    left = try self.pool.add(.{ .kind = .at_zone, .a = left, .b = ast.none });
                    continue;
                }
                if (!after.isWord("TIME")) break;
                try self.advance();
                try self.advance();
                try self.expectWord("ZONE");
                const zone = try self.collated();
                left = try self.pool.add(.{ .kind = .at_zone, .a = left, .b = zone });
            }
            return left;
        }

        fn unary(self: *Self) Error!u16 {
            if (self.mode == .standard and self.isSymbol(.tilde)) {
                // Prefix operators bind like PostgreSQL's generic Op: `~1+2`
                // is ~(1+2), while `~1||x` applies ~ first.
                try self.enter();
                defer self.leave();
                try self.advance();
                const operand = try self.additive();
                return self.pool.add(.{ .kind = .unary, .op = .bit_not, .a = operand });
            }
            // The geometric prefix operators # @@ @-@ ?- ?| (geo_ops.sig)
            // bind the same way.
            const prefix: ?ast.Op = if (self.mode != .standard or self.current.kind != .symbol) null else switch (self.current.symbol) {
                .hash => .bit_xor,
                .at_at => .path_match,
                .length => .length,
                .horizontal => .horizontal,
                .question_pipe => .exists_any,
                .bang_bang => .tsquery_not,
                else => null,
            };
            if (prefix) |op| {
                try self.enter();
                defer self.leave();
                try self.advance();
                const operand = try self.additive();
                return self.pool.add(.{ .kind = .unary, .op = op, .a = operand });
            }
            // Numeric prefix operators @ |/ ||/ (abs, sqrt, cbrt) bind
            // like the generic Op as well: unnamed calls (?column?).
            const numeric_prefix: ?ast.Func = if (self.mode != .standard or self.current.kind != .symbol) null else switch (self.current.symbol) {
                .at_sign => .abs,
                .root => .sqrt,
                .cube_root => .cbrt,
                else => null,
            };
            if (numeric_prefix) |func| {
                try self.enter();
                defer self.leave();
                try self.advance();
                const operand = try self.additive();
                const call = try self.pool.add(.{ .kind = .function, .func = func, .b = operand });
                try self.pool.raise(call, operand);
                return call;
            }
            // A user prefix operator (round 2, routines lane).
            if (self.mode == .standard and self.isSymbol(.user_op)) {
                try self.enter();
                defer self.leave();
                const op_at = self.current.start + 1;
                const op_len = self.current.len;
                try self.advance();
                const operand = try self.additive();
                return self.pool.add(.{ .kind = .unary, .op = .user_operator, .a = operand, .text = .{ .start = op_at, .end = 0, .len = op_len } });
            }
            if (!self.isSymbol(.minus) and !self.isSymbol(.plus)) return self.castExpr();
            const negative = self.isSymbol(.minus);
            try self.enter();
            defer self.leave();
            try self.advance();
            if (negative and self.current.kind == .integer) {
                // PostgreSQL negates a numeric constant in the grammar, unless
                // `::` binds to the constant first.
                const after = try self.peek();
                if (!(after.kind == .symbol and after.symbol == .cast) and self.current.integer <= 9223372036854775808) {
                    const literal = self.current;
                    const value: i64 = if (literal.integer == 9223372036854775808) -9223372036854775808 else -@as(i64, @intCast(literal.integer));
                    try self.advance();
                    return self.pool.add(.{ .kind = .int_literal, .integer = value, .text = literal.quoted() });
                }
            }
            const operand = try self.unary();
            return self.pool.add(.{ .kind = .unary, .op = if (negative) .neg else .pos, .a = operand });
        }

        fn castExpr(self: *Self) Error!u16 {
            return self.castTail(try self.primary());
        }

        fn castTail(self: *Self, initial: u16) Error!u16 {
            var node = initial;
            while (self.isSymbol(.cast)) {
                // The `::`'s offset (+1): a failed coercion's position.
                const cast_at = self.current.start + 1;
                try self.advance();
                node = try self.castTarget(node);
                self.notePosition(node, cast_at);
            }
            return node;
        }

        /// Records a cast's location (offset + 1, end 0) when it has none.
        fn notePosition(self: *Self, id: u16, at: usize) void {
            const n = &self.pool.nodes[id];
            if (n.kind == .cast and n.text.start == 0 and n.text.end == 0) n.text = .{ .start = at, .end = 0, .len = 0 };
        }

        fn castTarget(self: *Self, inner: u16) Error!u16 {
            if (typeWord(self.current) or try self.catalogTypeAhead()) {
                const next = try self.peek();
                if (next.kind != .symbol or next.symbol != .dot or
                    (self.tokens.dialect == .postgres and try self.catalogQualifierAhead())) {
                    const target = try self.typeName();
                    return self.pool.add(.{ .kind = .cast, .cast_type = target.ty, .typmod = target.typmod, .a = inner });
                }
            }
            const named = try self.qualifiedName();
            // `name[]` (records and domains lanes): `star` marks an array
            // of the user type.
            const array_of = self.tokens.dialect == .postgres and try self.userArraySuffix();
            if (self.isSymbol(.lbracket) or self.isSymbol(.lparen) or self.rawWord("array")) return error.UnsupportedStatement;
            return self.pool.add(.{ .kind = .cast, .cast_type = .unknown, .a = inner, .name = named.name, .qualifier = named.schema orelse .{}, .star = array_of });
        }

        /// Parses `( expr, ... )` arguments into a list; returns its head.
        fn arguments(self: *Self, owner_kind: ast.NodeKind, allow_star: bool) Error!u16 {
            try self.expectSymbol(.lparen);
            if (allow_star and try self.takeSymbol(.star)) {
                try self.expectSymbol(.rparen);
                return self.pool.add(.{ .kind = owner_kind });
            }
            if (allow_star and try self.takeSymbol(.rparen)) return self.pool.add(.{ .kind = owner_kind });
            const first = try self.expression();
            const node = try self.pool.add(.{ .kind = owner_kind, .b = first });
            var last = first;
            while (try self.takeSymbol(.comma)) {
                const item = try self.expression();
                self.pool.nodes[last].next = item;
                try self.pool.raise(node, item);
                last = item;
            }
            try self.expectSymbol(.rparen);
            return node;
        }

        fn aggregateName(self: *const Self, name: ast.Ident) bool {
            return builtinAggregateName(name.span.slice(self.source));
        }

        /// A built-in aggregate's name (case-insensitive).
        pub fn builtinAggregateName(raw: []const u8) bool {
            for ([_][]const u8{ "count", "sum", "avg", "min", "max", "bool_and", "bool_or", "every",
                "stddev", "stddev_pop", "stddev_samp", "variance", "var_pop", "var_samp", "corr", "covar_pop", "covar_samp",
                "regr_count", "regr_sxx", "regr_syy", "regr_sxy", "regr_avgx", "regr_avgy", "regr_slope", "regr_intercept",
                "regr_r2", "bit_and", "bit_or", "bit_xor",
                "array_agg", "string_agg", "json_agg", "jsonb_agg", "json_object_agg", "jsonb_object_agg",
                "json_agg_strict", "jsonb_agg_strict", "json_object_agg_strict", "jsonb_object_agg_strict", "json_object_agg_unique",
                "jsonb_object_agg_unique", "json_object_agg_unique_strict", "jsonb_object_agg_unique_strict",
                "percentile_cont", "percentile_disc", "mode", "xmlagg", "any_value", "range_agg", "range_intersect_agg" }) |word| {
                if (types.keyword(raw, word)) return true;
            }
            return false;
        }

        /// name(args) with `*`, DISTINCT/ALL and FILTER (WHERE ...) for aggregates.
        fn functionCall(self: *Self, name: ast.Ident) Error!u16 {
            const from_call = self.from_call;
            self.from_call = false;
            // JSON_TABLE (a col_name_keyword) is no function name: only a
            // FROM item (syntax error at its `(`).
            if (!from_call and self.tokens.dialect == .postgres and !name.quoted and types.keyword(name.span.slice(self.source), "json_table")) return error.Syntax;
            try self.expectSymbol(.lparen);
            // Volatile sequence functions run on the general engine, which
            // evaluates every projection exactly once per row.
            const raw_name = name.span.slice(self.source);
            if (self.tokens.dialect == .tds and !name.quoted and types.keyword(raw_name, "dateadd")) return self.tdsDateAdd(name);
            if (self.tokens.dialect == .mysql and !name.quoted and types.keyword(raw_name, "last_insert_id")) {
                self.last_native_syntax = name.span.start;
                const end = self.current.end;
                try self.expectSymbol(.rparen);
                return self.pool.add(.{ .kind = .function, .name = name, .func = .mysql_last_insert_id,
                    .text = .{ .start = name.span.start, .end = end, .len = end - name.span.start } });
            }
            if (!name.quoted and (types.keyword(raw_name, "nextval") or types.keyword(raw_name, "setval"))) self.pool.complex = true;
            if (self.tokens.dialect == .postgres and !name.quoted) {
                const which: ?u8 = if (types.keyword(raw_name, "json_exists")) 0 else if (types.keyword(raw_name, "json_value")) 1 else if (types.keyword(raw_name, "json_query")) 2 else null;
                if (which) |kind| return self.jsonQueryFunction(name, kind);
                const form: ?u8 = if (types.keyword(raw_name, "json_object")) 0 else if (types.keyword(raw_name, "json_array")) 1 else if (types.keyword(raw_name, "json_scalar")) 2 else if (types.keyword(raw_name, "json_serialize")) 3 else null;
                if (form) |shape| return self.jsonConstructor(name, shape);
                if (types.keyword(raw_name, "json")) return self.jsonParse(name);
                if (types.keyword(raw_name, "json_arrayagg")) return self.jsonAggregate(name, false);
                if (types.keyword(raw_name, "json_objectagg")) return self.jsonAggregate(name, true);
            }
            // Set-returning built-ins expand on the general engine (wave 4).
            if (!name.quoted and (types.keyword(raw_name, "regexp_matches") or types.keyword(raw_name, "regexp_split_to_table") or
                types.keyword(raw_name, "jsonb_path_query") or types.keyword(raw_name, "jsonb_path_query_tz"))) self.pool.complex = true;
            // JSON set-returning functions, string_to_table (B11 wave 7).
            if (!name.quoted and @import("json_sets.sig").lookupKeyword(raw_name)) self.pool.complex = true;
            var call: ast.Node = .{ .kind = .function, .name = name };
            if (self.tokens.dialect == .tds and !name.quoted and types.keyword(raw_name, "isnull")) {
                self.last_native_syntax = name.span.start;
                call.func = .tds_isnull;
            }
            var first: u16 = none;
            var close_end = self.current.end;
            var notation: CallNotation = .{};
            if (try self.takeSymbol(.star)) {
                call.star = true;
                close_end = self.current.end;
                try self.expectSymbol(.rparen);
            } else if (!try self.takeSymbol(.rparen)) {
                if (self.mode == .standard and try self.takeWord("DISTINCT")) {
                    call.distinct = true;
                } else if (self.mode == .standard) _ = try self.takeWord("ALL");
                first = try self.callArgument(&notation);
                call.b = first;
            }
            const node = try self.pool.add(call);
            if (first != none) {
                var last = first;
                while (try self.takeSymbol(.comma)) {
                    const item = try self.callArgument(&notation);
                    self.pool.nodes[last].next = item;
                    try self.pool.raise(node, item);
                    last = item;
                }
                // Aggregate ORDER BY inside the call (B11).
                if (self.mode == .standard and self.isWord("ORDER")) self.pool.nodes[node].order = try self.aggregateOrder(node);
                close_end = self.current.end;
                try self.expectSymbol(.rparen);
            }
            // WITHIN GROUP (ORDER BY ...) of an ordered-set aggregate (B11).
            if (self.mode == .standard and self.rawWord("within") and (try self.peek()).isWord("GROUP")) {
                const within_at = self.tokenStart();
                try self.advance();
                try self.advance();
                try self.expectSymbol(.lparen);
                // gram.y's func_expr checks, at WITHIN.
                if (self.pool.nodes[node].order != none) return self.syntaxMessage(within_at, "cannot use multiple ORDER BY clauses with WITHIN GROUP", .{});
                if (call.distinct) return self.syntaxMessage(within_at, "cannot use DISTINCT with WITHIN GROUP", .{});
                if (call.star) return error.Syntax;
                self.pool.nodes[node].order = try self.aggregateOrder(node);
                self.pool.nodes[node].within_group = true;
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
            }
            if (self.mode == .standard and self.isWord("FILTER") and lparenNext(try self.peek())) {
                try self.advance();
                try self.advance();
                try self.expectWord("WHERE");
                const filter = try self.expression();
                try self.expectSymbol(.rparen);
                self.pool.nodes[node].c = filter;
                try self.pool.raise(node, filter);
            }
            if(self.mode==.standard and !from_call and try self.takeWord("OVER")) {
                self.pool.complex=true;
                self.pool.nodes[node].window=try self.windowSpec(node,true);
            }
            const n = &self.pool.nodes[node];
            if (self.tokens.dialect == .mysql and !name.quoted and
                (types.keyword(raw_name, "count") or types.keyword(raw_name, "min") or
                    types.keyword(raw_name, "max") or types.keyword(raw_name, "sum")))
            {
                const start = name.span.start;
                n.text = .{ .start = start, .end = close_end, .len = close_end - start };
            }
            if (n.distinct or n.c != none or self.aggregateName(name)) self.pool.complex = true;
            return node;
        }

        const CallNotation = struct {
            named: bool = false,
            variadic: bool = false,
            /// The argument names so far (ParseFuncOrColumn's duplicate
            /// check; names past the capacity are not compared).
            names: [16]ast.Ident = undefined,
            name_count: usize = 0,
        };

        /// One call argument: `[VARIADIC] [name => | name :=] expr` (B11
        /// wave 4). Named and VARIADIC arguments are wrapped in a
        /// named_argument node; a positional argument after a named one,
        /// or any argument after VARIADIC, is 42601.
        fn callArgument(self: *Self, notation: *CallNotation) Error!u16 {
            if (self.mode != .standard or self.tokens.dialect != .postgres) return self.expression();
            const variadic = self.rawWord("variadic");
            if (notation.variadic) return error.Syntax;
            if (variadic) {
                try self.advance();
                notation.variadic = true;
            }
            var name: ast.Ident = .{};
            if (try self.namedArgumentAhead()) {
                const name_at = self.current.start;
                name = try self.identifier();
                try self.advance();
                try self.advance();
                notation.named = true;
                // "argument name used more than once" (42601, at the name).
                var buffer: [64]u8 = undefined;
                var earlier_buffer: [64]u8 = undefined;
                if (identText(self.source, name, &buffer)) |text| {
                    for (notation.names[0..notation.name_count]) |earlier| {
                        const seen = identText(self.source, earlier, &earlier_buffer) orelse continue;
                        if (std.mem.eql(u8, seen, text)) return self.syntaxMessage(name_at, "argument name \"{s}\" used more than once", .{text});
                    }
                }
                if (notation.name_count < notation.names.len) {
                    notation.names[notation.name_count] = name;
                    notation.name_count += 1;
                }
            } else if (notation.named) return self.syntaxMessage(self.current.start, "positional argument cannot follow named argument", .{});
            const value = try self.expression();
            if (!variadic and name.len == 0) return value;
            const node = try self.pool.add(.{ .kind = .named_argument, .name = name, .a = value, .integer = @intFromBool(variadic) });
            try self.pool.raise(node, value);
            return node;
        }

        /// `name =>` or `name :=` at the cursor (adjacent symbols).
        fn namedArgumentAhead(self: *Self) Error!bool {
            if (self.current.kind != .word and self.current.kind != .quoted_word) return false;
            const next = try self.peek();
            if (next.kind != .symbol or (next.symbol != .eq and next.symbol != .colon)) return false;
            var copy = self.after_peek;
            const third = try copy.next();
            if (third.kind != .symbol or third.start != next.end) return false;
            return (next.symbol == .eq and third.symbol == .gt) or (next.symbol == .colon and third.symbol == .eq);
        }

        fn tdsDateAdd(self: *Self, name: ast.Ident) Error!u16 {
            if (self.current.kind != .word) return error.Syntax;
            const unit = self.current.raw(self.source);
            const part: ast.DateAddPart = blk: {
                for ([_][]const u8{ "day", "dd", "d", "dayofyear", "dy", "y", "weekday", "dw", "w" }) |word| {
                    if (types.keyword(unit, word)) break :blk .days;
                }
                for ([_][]const u8{ "week", "wk", "ww" }) |word| if (types.keyword(unit, word)) break :blk .weeks;
                for ([_][]const u8{ "month", "mm", "m" }) |word| if (types.keyword(unit, word)) break :blk .months;
                for ([_][]const u8{ "quarter", "qq", "q" }) |word| if (types.keyword(unit, word)) break :blk .quarters;
                for ([_][]const u8{ "year", "yy", "yyyy" }) |word| if (types.keyword(unit, word)) break :blk .years;
                return error.UnsupportedStatement;
            };
            self.last_native_syntax = name.span.start;
            try self.advance();
            try self.expectSymbol(.comma);
            var parameters: ArgList = .{};
            parameters.push(self.pool, try self.expression());
            try self.expectSymbol(.comma);
            parameters.push(self.pool, try self.expression());
            try self.expectSymbol(.rparen);
            const id = try self.callNode(name, .tds_dateadd, parameters);
            self.pool.nodes[id].integer = @intFromEnum(part);
            return id;
        }

        /// JSON_TABLE(context, 'path' [AS name] [PASSING value AS name, ...]
        /// COLUMNS (...) [ERROR | EMPTY [ARRAY] ON ERROR]) in FROM (B11
        /// json-agg lane); see ast.JsonTableColumn. NESTED [PATH] members
        /// nest their own COLUMNS (wave 5).
        fn jsonTable(self: *Self, name: ast.Ident) Error!u16 {
            try self.expectSymbol(.lparen);
            try self.enter();
            defer self.leave();
            const context_item = try self.expression();
            try self.expectSymbol(.comma);
            // The row path is an a_expr in PostgreSQL's grammar: anything
            // but a string constant is refused by the binder (round 11).
            const path = if (self.current.kind == .string) try self.expression() else try self.jsonPathLiteral();
            var list: ArgList = .{};
            if (try self.takeWord("AS")) list.push(self.pool, try self.pool.add(.{ .kind = .function, .func = .json_table_path_name, .name = try self.identifier() }));
            if (try self.takeRaw("passing")) {
                while (true) {
                    const value_node = try self.expression();
                    try self.expectWord("AS");
                    const variable = try self.label();
                    list.push(self.pool, try self.pool.add(.{ .kind = .function, .func = .json_table_passing, .name = variable, .b = value_node }));
                    if (!try self.takeSymbol(.comma)) break;
                }
            }
            try self.jsonTableColumns(&list);
            var flags: i64 = 0;
            var bad_behavior: i32 = -1;
            // NULL / TRUE / FALSE / UNKNOWN / DEFAULT expr ON ERROR: the
            // binder reports PostgreSQL's "invalid ON ERROR behavior" at it.
            if (self.isWord("NULL") or self.isWord("TRUE") or self.isWord("FALSE") or self.rawWord("unknown") or self.isWord("DEFAULT")) {
                bad_behavior = @intCast(self.current.start);
                if (try self.takeWord("DEFAULT")) {
                    _ = try self.expression();
                } else try self.advance();
                try self.expectWord("ON");
                if (!try self.takeRaw("error")) return error.Syntax;
                flags |= 4;
            } else if (self.rawWord("error") or self.rawWord("empty")) {
                if (try self.takeRaw("error")) {
                    flags = 1;
                } else {
                    try self.advance();
                    _ = try self.takeRaw("array");
                }
                try self.expectWord("ON");
                if (!try self.takeRaw("error")) return error.Syntax;
            }
            try self.expectSymbol(.rparen);
            const node = try self.pool.add(.{ .kind = .function, .func = .json_table, .name = name, .a = context_item, .c = path, .b = list.head, .integer = flags, .typmod = bad_behavior });
            var item = list.head;
            while (item != none) : (item = self.pool.nodes[item].next) try self.pool.raise(node, item);
            return node;
        }

        /// [BY {REF | VALUE}] around a PASSING argument (B11 wave 5 xml).
        fn xmlPassingMechanism(self: *Self) Error!void {
            if (!try self.takeWord("BY")) return;
            if (!(try self.takeRaw("ref")) and !(try self.takeRaw("value"))) return error.Syntax;
        }

        /// XMLTABLE([XMLNAMESPACES(uri AS name | DEFAULT uri, ...),] row
        /// PASSING [BY ...] document [BY ...] COLUMNS column, ...) in FROM
        /// (B11 wave 5 xml lane). The row expression and document are
        /// c_expr (primary); PATH, DEFAULT and namespace URIs b_expr.
        fn xmlTable(self: *Self, name: ast.Ident) Error!u16 {
            try self.expectSymbol(.lparen);
            try self.enter();
            defer self.leave();
            var list: ArgList = .{};
            if (self.rawWord("xmlnamespaces") and lparenNext(try self.peek())) {
                try self.advance();
                try self.expectSymbol(.lparen);
                while (true) {
                    var entry: ast.Node = .{ .kind = .function, .func = .xmltable_namespace };
                    if (try self.takeWord("DEFAULT")) {
                        entry.integer = 1;
                        entry.b = try self.comparison();
                    } else {
                        entry.b = try self.comparison();
                        try self.expectWord("AS");
                        entry.name = try self.label();
                    }
                    list.push(self.pool, try self.pool.add(entry));
                    if (!try self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                try self.expectSymbol(.comma);
            }
            const row = try self.primary();
            if (!try self.takeRaw("passing")) return error.Syntax;
            try self.xmlPassingMechanism();
            const document = try self.primary();
            try self.xmlPassingMechanism();
            if (!try self.takeRaw("columns")) return error.Syntax;
            while (true) {
                list.push(self.pool, try self.xmlTableColumn());
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            const node = try self.pool.add(.{ .kind = .function, .func = .xmltable, .name = name, .a = document, .c = row, .b = list.head });
            try self.pool.raise(node, row);
            try self.pool.raise(node, document);
            var item = list.head;
            while (item != none) : (item = self.pool.nodes[item].next) try self.pool.raise(node, item);
            return node;
        }

        /// name FOR ORDINALITY | name type [PATH b_expr] [DEFAULT b_expr]
        /// [NOT NULL | NULL] (any order; a repeated option is 42601).
        fn xmlTableColumn(self: *Self) Error!u16 {
            var column: ast.Node = .{ .kind = .function, .func = .xmltable_column, .name = try self.identifier() };
            var spec: ast.XmlTableColumn = .{};
            if (try self.takeWord("FOR")) {
                if (!try self.takeRaw("ordinality")) return error.Syntax;
                spec.ordinality = true;
                column.cast_type = .int4;
                column.integer = spec.encode();
                return self.pool.add(column);
            }
            const type_spec = try self.typeName();
            column.cast_type = type_spec.ty;
            column.typmod = type_spec.typmod;
            var has_path = false;
            var has_default = false;
            while (true) {
                if (try self.takeWord("DEFAULT")) {
                    if (has_default) return error.Syntax;
                    has_default = true;
                    column.b = try self.comparison();
                } else if (try self.takeWord("NOT")) {
                    try self.expectWord("NULL");
                    if (spec.nullability) return error.Syntax;
                    spec.nullability = true;
                    spec.not_null = true;
                } else if (try self.takeWord("NULL")) {
                    if (spec.nullability) return error.Syntax;
                    spec.nullability = true;
                } else if (try self.takeRaw("path")) {
                    if (has_path) return error.Syntax;
                    has_path = true;
                    column.a = try self.comparison();
                } else if (self.current.kind == .word) {
                    // xmltable_column_option_el's IDENT b_expr: the name
                    // reserved for NOT NULL is refused as it is read, any
                    // other is an unrecognized column option (42601).
                    const at = self.current.start;
                    const raw = self.current.raw(self.source);
                    var lowered: [64]u8 = undefined;
                    if (raw.len > lowered.len) return error.Syntax;
                    const option = lowered[0..raw.len];
                    _ = std.ascii.lowerString(option, raw);
                    try self.advance();
                    _ = try self.comparison();
                    if (std.mem.eql(u8, option, "__pg__is_not_null")) return self.syntaxMessage(at, "option name \"{s}\" cannot be used in XMLTABLE", .{option});
                    return self.syntaxMessage(at, "unrecognized column option \"{s}\"", .{option});
                } else break;
            }
            column.integer = spec.encode();
            const id = try self.pool.add(column);
            if (column.a != none) try self.pool.raise(id, column.a);
            if (column.b != none) try self.pool.raise(id, column.b);
            return id;
        }

        /// COLUMNS (column | NESTED [PATH] 'path' [AS name] COLUMNS (...), ...).
        fn jsonTableColumns(self: *Self, list: *ArgList) Error!void {
            if (!try self.takeRaw("columns")) return error.Syntax;
            try self.expectSymbol(.lparen);
            while (true) {
                if (self.rawWord("nested") and (try self.peek()).kind != .symbol) {
                    try self.advance();
                    try self.enter();
                    defer self.leave();
                    _ = try self.takeRaw("path");
                    const nested_path = try self.jsonPathLiteral();
                    var path_name: ast.Ident = .{};
                    if (try self.takeWord("AS")) path_name = try self.identifier();
                    var members: ArgList = .{};
                    try self.jsonTableColumns(&members);
                    const nested = try self.pool.add(.{ .kind = .function, .func = .json_table_nested, .name = path_name, .c = nested_path, .b = members.head });
                    var member = members.head;
                    while (member != none) : (member = self.pool.nodes[member].next) try self.pool.raise(nested, member);
                    list.push(self.pool, nested);
                } else list.push(self.pool, try self.jsonTableColumn());
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
        }

        fn jsonPathLiteral(self: *Self) Error!u16 {
            if (self.current.kind != .string) return error.Syntax;
            const token = self.current;
            try self.advance();
            return self.pool.add(.{ .kind = .text_literal, .text = token.quoted() });
        }

        fn jsonTableColumn(self: *Self) Error!u16 {
            var column: ast.Node = .{ .kind = .function, .func = .json_table_column, .name = try self.identifier() };
            var spec: ast.JsonTableColumn = .{};
            if (try self.takeWord("FOR")) {
                if (!try self.takeRaw("ordinality")) return error.Syntax;
                spec.kind = .ordinality;
                column.cast_type = .int4;
                column.integer = spec.encode();
                return self.pool.add(column);
            }
            if (typeWord(self.current) or try self.catalogTypeAhead()) {
                const type_spec = try self.typeName();
                column.cast_type = type_spec.ty;
                column.typmod = type_spec.typmod;
            } else {
                // A user type (a domain): `qualifier` names it, `star`
                // marks it; the binder resolves it.
                const named = try self.qualifiedName();
                if (named.schema != null or self.isSymbol(.lbracket)) return error.UnsupportedStatement;
                column.qualifier = named.name;
                column.star = true;
                column.cast_type = .unknown;
            }
            if (try self.takeRaw("exists")) spec.kind = .exists;
            if (spec.kind == .regular and try self.takeRaw("format")) {
                if (!try self.takeRaw("json")) return error.Syntax;
                if (try self.takeRaw("encoding")) {
                    if (!try self.takeRaw("utf8")) return error.Syntax;
                }
                spec.format_json = true;
            }
            if (try self.takeRaw("path")) column.a = try self.jsonPathLiteral();
            try self.jsonColumnClauses(&column, &spec);
            column.integer = spec.encode();
            return self.pool.add(column);
        }

        /// [FORMAT JSON [ENCODING UTF8]] after a JSON value expression.
        fn jsonFormat(self: *Self) Error!bool {
            const info = try self.jsonFormatInfo();
            if (info.encoding == .unsupported or info.encoding == .unrecognized) return error.Syntax;
            return info.present;
        }

        const JsonEncoding = enum { none, utf8, unsupported, unrecognized };
        const JsonFormatInfo = struct { present: bool = false, encoding: JsonEncoding = .none, format_at: usize = 0, encoding_at: usize = 0 };

        /// [FORMAT JSON [ENCODING name]]: UTF8, or UTF16 / UTF32 (PostgreSQL
        /// knows them and refuses them), or an unrecognized name; with the
        /// offsets errors point at.
        fn jsonFormatInfo(self: *Self) Error!JsonFormatInfo {
            var info: JsonFormatInfo = .{ .format_at = self.current.start };
            if (!try self.takeRaw("format")) return info;
            if (!try self.takeRaw("json")) return error.Syntax;
            info.present = true;
            if (try self.takeRaw("encoding")) {
                info.encoding_at = self.current.start;
                if (try self.takeRaw("utf8")) {
                    info.encoding = .utf8;
                } else if ((try self.takeRaw("utf16")) or (try self.takeRaw("utf32"))) {
                    info.encoding = .unsupported;
                } else if (self.current.kind == .word) {
                    try self.advance();
                    info.encoding = .unrecognized;
                } else return error.Syntax;
            }
            return info;
        }

        /// A RETURNING clause's FORMAT JSON [ENCODING]: constructor flag
        /// bits 7 (unsupported encoding) / 8 (unrecognized) / 10 (ENCODING
        /// UTF8), the offset the binder's error points at from bit 32.
        fn jsonReturningFormat(self: *Self) Error!i64 {
            const info = try self.jsonFormatInfo();
            return switch (info.encoding) {
                .unsupported => 128 | (@as(i64, @intCast(info.format_at)) << 32),
                .unrecognized => 256 | (@as(i64, @intCast(info.encoding_at)) << 32),
                .utf8 => 1024 | (@as(i64, @intCast(info.format_at)) << 32),
                else => 0,
            };
        }

        /// JSON_EXISTS / JSON_VALUE / JSON_QUERY (wave 4 text-json) after
        /// `(`: context item [FORMAT JSON], path [PASSING value AS name,
        /// ...] [RETURNING type [FORMAT JSON]] [wrapper] [quotes]
        /// [behavior ON EMPTY] [behavior ON ERROR].
        fn jsonQueryFunction(self: *Self, name: ast.Ident, which: u8) Error!u16 {
            try self.enter();
            defer self.leave();
            const context_item = try self.expression();
            _ = try self.jsonFormat();
            try self.expectSymbol(.comma);
            const path = try self.expression();
            var list: ArgList = .{};
            if (try self.takeRaw("passing")) {
                while (true) {
                    const value_node = try self.expression();
                    _ = try self.jsonFormat();
                    try self.expectWord("AS");
                    const variable = try self.label();
                    list.push(self.pool, try self.pool.add(.{ .kind = .function, .func = .json_table_passing, .name = variable, .b = value_node }));
                    if (!try self.takeSymbol(.comma)) break;
                }
            }
            var column: ast.Node = .{ .kind = .function, .func = .json_table_column, .name = name, .a = path };
            var spec: ast.JsonTableColumn = .{};
            switch (which) {
                0 => {
                    spec.kind = .exists;
                    column.cast_type = .boolean;
                },
                1 => column.cast_type = .text,
                else => {
                    spec.format_json = true;
                    column.cast_type = .jsonb;
                },
            }
            if (which != 0 and try self.takeRaw("returning")) {
                if (typeWord(self.current) or try self.catalogTypeAhead()) {
                    const type_spec = try self.typeName();
                    column.cast_type = type_spec.ty;
                    column.typmod = type_spec.typmod;
                } else {
                    // RETURNING a user type (a domain) or a pseudo-type:
                    // `qualifier` names it, `star` marks it; the binder
                    // resolves it.
                    const named = try self.qualifiedName();
                    if (named.schema != null or self.isSymbol(.lparen)) return error.UnsupportedStatement;
                    // `symmetric`: the type's array type (`type[]`).
                    if (try self.takeSymbol(.lbracket)) {
                        try self.expectSymbol(.rbracket);
                        if (self.isSymbol(.lbracket)) return error.UnsupportedStatement;
                        column.symmetric = true;
                    }
                    column.qualifier = named.name;
                    column.star = true;
                    column.cast_type = .unknown;
                }
                // JSON_VALUE refuses FORMAT JSON here (the binder raises it
                // at the FORMAT keyword, `text.start`; `text.len` 1).
                const format = try self.jsonFormatInfo();
                if (format.encoding == .unsupported or format.encoding == .unrecognized) return error.Syntax;
                if (format.present and which == 1) column.text = .{ .start = format.format_at, .end = format.format_at, .len = 1 };
            }
            if (which == 1) {
                // JSON_VALUE has no wrapper or quotes clauses.
                if (self.isWord("WITH") or self.rawWord("without") or self.rawWord("keep") or self.rawWord("omit")) return error.Syntax;
            }
            try self.jsonColumnClauses(&column, &spec);
            try self.expectSymbol(.rparen);
            column.integer = spec.encode();
            const column_id = try self.pool.add(column);
            for ([_]u16{ path, column.b, column.c }) |member| if (member != none) try self.pool.raise(column_id, member);
            const node = try self.pool.add(.{ .kind = .function, .func = .json_query_function, .name = name, .a = context_item, .b = list.head, .c = column_id, .integer = which });
            try self.pool.raise(node, context_item);
            try self.pool.raise(node, column_id);
            var item = list.head;
            while (item != none) : (item = self.pool.nodes[item].next) try self.pool.raise(node, item);
            return node;
        }

        /// A constructor value [FORMAT JSON] (a FORMAT JSON value is read
        /// as json).
        fn jsonValueArgument(self: *Self) Error!u16 {
            const value_node = try self.expression();
            const info = try self.jsonFormatInfo();
            if (info.encoding == .unsupported or info.encoding == .unrecognized) return error.Syntax;
            // `integer`: bit 0 FORMAT JSON, bit 1 ENCODING, FORMAT's
            // offset from bit 8 (the binder's checks point at it).
            if (info.present) return self.pool.add(.{ .kind = .cast, .cast_type = .json, .a = value_node, .integer = 1 | (@as(i64, @intFromBool(info.encoding != .none)) << 1) | (@as(i64, @intCast(info.format_at)) << 8) });
            return value_node;
        }

        /// NULL ON NULL / ABSENT ON NULL (true for ABSENT), or null.
        fn jsonNullClause(self: *Self) Error!?bool {
            var absent = false;
            if (self.isWord("NULL") and (try self.peek()).isWord("ON")) {
                try self.advance();
            } else if (try self.takeRaw("absent")) {
                absent = true;
            } else return null;
            try self.expectWord("ON");
            try self.expectWord("NULL");
            return absent;
        }

        /// WITH UNIQUE [KEYS] (true) / WITHOUT UNIQUE [KEYS] (false), or null.
        fn jsonUniqueClause(self: *Self) Error!?bool {
            var unique = true;
            if (self.isWord("WITH") and wordIs(self.source, try self.peek(), "unique")) {
                try self.advance();
            } else if (try self.takeRaw("without")) {
                unique = false;
            } else return null;
            if (!try self.takeRaw("unique")) return error.Syntax;
            _ = try self.takeRaw("keys");
            return unique;
        }

        /// JSON(expr [FORMAT JSON [ENCODING UTF8]] [WITH | WITHOUT UNIQUE
        /// [KEYS]]) after `(`: a json_constructor of form 3 (the argument's
        /// JSON text) returning json; `integer` bit 4 marks JSON(), bit 3
        /// WITH UNIQUE KEYS, bit 5 FORMAT JSON, bit 6 ENCODING.
        fn jsonParse(self: *Self, name: ast.Ident) Error!u16 {
            try self.enter();
            defer self.leave();
            const argument = try self.expression();
            var flags: i64 = 3 | 16;
            const format_at = self.current.start;
            if (try self.takeRaw("format")) {
                if (!try self.takeRaw("json")) return error.Syntax;
                // FORMAT's offset from bit 32 (the ENCODING error points at it).
                flags |= 32 | (@as(i64, @intCast(format_at)) << 32);
                if (try self.takeRaw("encoding")) {
                    if (!try self.takeRaw("utf8")) return error.Syntax;
                    flags |= 64;
                }
            }
            if (try self.jsonUniqueClause()) |unique| {
                if (unique) flags |= 8;
            }
            try self.expectSymbol(.rparen);
            const id = try self.pool.add(.{ .kind = .function, .func = .json_constructor, .name = name, .cast_type = .json, .b = argument, .integer = flags });
            try self.pool.raise(id, argument);
            return id;
        }

        /// JSON_OBJECT / JSON_ARRAY / JSON_SCALAR / JSON_SERIALIZE after
        /// `(` (wave 4 text-json).
        fn jsonConstructor(self: *Self, name: ast.Ident, form: u8) Error!u16 {
            try self.enter();
            defer self.leave();
            // JSON_ARRAY(select_no_parens [FORMAT JSON] [RETURNING type]):
            // a sublink aggregating the query's one column, located at the
            // JSON_ARRAY (transformJsonArrayQueryConstructor; round 11).
            if (form == 1 and self.mode == .standard and self.queryWord()) {
                const query_index = try self.query();
                _ = try self.jsonFormat();
                var sublink: ast.Node = .{ .kind = .scalar_subquery, .func = .json_array_subquery, .integer = query_index, .cast_type = .json, .typmod = -1,
                    .text = .{ .start = @intCast(name.span.start + 1), .end = 0, .len = 0 } };
                if (try self.takeRaw("returning")) {
                    const type_spec = try self.typeName();
                    sublink.cast_type = type_spec.ty;
                    sublink.typmod = type_spec.typmod;
                    _ = try self.jsonFormat();
                }
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
                return self.pool.add(sublink);
            }
            var list: ArgList = .{};
            var flags: i64 = form;
            // JSON_ARRAY defaults to ABSENT ON NULL.
            if (form == 1) flags |= 4;
            var node: ast.Node = .{ .kind = .function, .func = .json_constructor, .name = name, .cast_type = if (form == 3) .text else .json };
            const clause = struct {
                fn starts(parser: *Self) Error!bool {
                    return parser.isSymbol(.rparen) or parser.rawWord("returning") or parser.rawWord("absent") or parser.rawWord("without") or
                        (parser.isWord("NULL") and (try parser.peek()).isWord("ON")) or
                        (parser.isWord("WITH") and wordIs(parser.source, try parser.peek(), "unique"));
                }
            };
            switch (form) {
                0, 1 => if (!try clause.starts(self)) {
                    while (true) {
                        if (form == 0) {
                            const key = try self.expression();
                            // json_object(text[] [, text[]]): the function.
                            if (list.head == none and (self.isSymbol(.comma) or self.isSymbol(.rparen))) {
                                const call = try self.pool.add(.{ .kind = .function, .name = name, .b = key });
                                try self.pool.raise(call, key);
                                var last = key;
                                while (try self.takeSymbol(.comma)) {
                                    const item = try self.expression();
                                    self.pool.nodes[last].next = item;
                                    try self.pool.raise(call, item);
                                    last = item;
                                }
                                try self.expectSymbol(.rparen);
                                return call;
                            }
                            list.push(self.pool, key);
                            if (!try self.takeRaw("value") and !try self.takeSymbol(.colon)) return error.Syntax;
                        }
                        list.push(self.pool, try self.jsonValueArgument());
                        if (!try self.takeSymbol(.comma)) break;
                    }
                },
                else => list.push(self.pool, try self.jsonValueArgument()),
            }
            if (form <= 1) {
                if (try self.jsonNullClause()) |absent| flags = if (absent) flags | 4 else flags & ~@as(i64, 4);
                if (form == 0) {
                    if (try self.jsonUniqueClause()) |unique| {
                        if (unique) flags |= 8;
                    }
                }
            }
            if (try self.takeRaw("returning")) {
                if (self.tokens.dialect != .postgres or typeWord(self.current) or try self.catalogTypeAhead()) {
                    const type_spec = try self.typeName();
                    node.cast_type = type_spec.ty;
                    node.typmod = type_spec.typmod;
                } else {
                    // RETURNING a domain (round 11 json): `qualifier` names
                    // it, `star` marks it; the binder resolves it.
                    const named = try self.qualifiedName();
                    if (named.schema != null or self.isSymbol(.lbracket) or self.isSymbol(.lparen)) return error.UnsupportedStatement;
                    node.qualifier = named.name;
                    node.star = true;
                    node.cast_type = .unknown;
                }
                // Bit 9: RETURNING given (else the binder derives it).
                flags |= 512 | try self.jsonReturningFormat();
            }
            try self.expectSymbol(.rparen);
            node.b = list.head;
            node.integer = flags;
            const id = try self.pool.add(node);
            var item = list.head;
            while (item != none) : (item = self.pool.nodes[item].next) try self.pool.raise(id, item);
            return id;
        }

        /// JSON_ARRAYAGG(value [FORMAT JSON] [ORDER BY ...] [ABSENT|NULL ON
        /// NULL] [RETURNING type]) and JSON_OBJECTAGG(key VALUE|: value
        /// [NULL|ABSENT ON NULL] [WITH|WITHOUT UNIQUE [KEYS]] [RETURNING
        /// type]): aggregate calls named so, `integer` bit 0 ABSENT ON
        /// NULL, bit 1 WITH UNIQUE KEYS, bit 2 RETURNING jsonb, bit 3
        /// RETURNING another type (in cast_type / typmod; wave 5).
        fn jsonAggregate(self: *Self, name: ast.Ident, object: bool) Error!u16 {
            var flags: i64 = if (object) 0 else 1;
            const node = try self.pool.add(.{ .kind = .function, .name = name });
            const first = if (object) try self.expression() else try self.jsonValueArgument();
            self.pool.nodes[node].b = first;
            try self.pool.raise(node, first);
            if (object) {
                if (!try self.takeRaw("value") and !try self.takeSymbol(.colon)) return error.Syntax;
                const second = try self.jsonValueArgument();
                self.pool.nodes[first].next = second;
                try self.pool.raise(node, second);
            } else if (self.isWord("ORDER")) self.pool.nodes[node].order = try self.aggregateOrder(node);
            if (try self.jsonNullClause()) |absent| flags = if (absent) flags | 1 else flags & ~@as(i64, 1);
            if (object) {
                if (try self.jsonUniqueClause()) |unique| {
                    if (unique) flags |= 2;
                }
            }
            if (try self.takeRaw("returning")) {
                const type_spec = try self.typeName();
                switch (type_spec.ty) {
                    .json => {},
                    .jsonb => flags |= 4,
                    else => {
                        flags |= 8;
                        self.pool.nodes[node].cast_type = type_spec.ty;
                        self.pool.nodes[node].typmod = type_spec.typmod;
                    },
                }
                _ = try self.jsonFormat();
            }
            try self.expectSymbol(.rparen);
            if (self.isWord("FILTER") and lparenNext(try self.peek())) {
                try self.advance();
                try self.advance();
                try self.expectWord("WHERE");
                const filter = try self.expression();
                try self.expectSymbol(.rparen);
                self.pool.nodes[node].c = filter;
                try self.pool.raise(node, filter);
            }
            if (try self.takeWord("OVER")) self.pool.nodes[node].window = try self.windowSpec(node, true);
            self.pool.nodes[node].integer = flags;
            self.pool.complex = true;
            return node;
        }

        /// The wrapper, quotes and ON EMPTY / ON ERROR clauses of a
        /// JSON_TABLE column or SQL/JSON query function.
        fn jsonColumnClauses(self: *Self, column: *ast.Node, spec: *ast.JsonTableColumn) Error!void {
            if (spec.kind == .regular) {
                if (try self.takeRaw("without")) {
                    _ = try self.takeRaw("array");
                    if (!try self.takeRaw("wrapper")) return error.Syntax;
                    spec.wrapper = .without;
                } else if (self.isWord("WITH")) {
                    const after = try self.peek();
                    if (wordIs(self.source, after, "conditional") or wordIs(self.source, after, "unconditional") or wordIs(self.source, after, "array") or wordIs(self.source, after, "wrapper")) {
                        try self.advance();
                        spec.wrapper = if (try self.takeRaw("conditional")) .conditional else .unconditional;
                        if (spec.wrapper == .unconditional) _ = try self.takeRaw("unconditional");
                        _ = try self.takeRaw("array");
                        if (!try self.takeRaw("wrapper")) return error.Syntax;
                    }
                }
                if (self.rawWord("keep") or self.rawWord("omit")) {
                    spec.quotes = if (try self.takeRaw("keep")) .keep else blk: {
                        try self.advance();
                        break :blk .omit;
                    };
                    if (!try self.takeRaw("quotes")) return error.Syntax;
                    if (try self.takeWord("ON")) {
                        if (!try self.takeRaw("scalar")) return error.Syntax;
                        if (!try self.takeRaw("string")) return error.Syntax;
                    }
                }
            }
            // [behavior ON EMPTY] [behavior ON ERROR]
            while (true) {
                var behavior: ast.JsonTableColumn.Behavior = .unspecified;
                var expression_node: u16 = none;
                const behavior_at: u32 = @intCast(@min(self.current.start, 0xffff_ffff));
                if (try self.takeRaw("error")) {
                    behavior = .error_value;
                } else if (try self.takeWord("NULL")) {
                    behavior = .null_value;
                } else if (try self.takeRaw("empty")) {
                    if (try self.takeRaw("object")) behavior = .empty_object else {
                        _ = try self.takeRaw("array");
                        behavior = .empty_array;
                    }
                } else if (try self.takeWord("DEFAULT")) {
                    behavior = .default_value;
                    expression_node = try self.expression();
                } else if (try self.takeWord("TRUE")) {
                    behavior = .true_value;
                } else if (try self.takeWord("FALSE")) {
                    behavior = .false_value;
                } else if (try self.takeRaw("unknown")) {
                    behavior = .unknown;
                } else break;
                try self.expectWord("ON");
                // EXISTS has json_on_error_clause_opt only: ON EMPTY is a
                // syntax error at EMPTY (round 11 json).
                if (spec.kind == .exists and self.rawWord("empty")) return error.Syntax;
                if (try self.takeRaw("empty")) {
                    if (spec.on_empty != .unspecified or spec.on_error != .unspecified) return error.Syntax;
                    spec.on_empty = behavior;
                    spec.on_empty_at = behavior_at;
                    column.b = expression_node;
                } else if (try self.takeRaw("error")) {
                    if (spec.on_error != .unspecified) return error.Syntax;
                    spec.on_error = behavior;
                    spec.on_error_at = behavior_at;
                    column.c = expression_node;
                } else return error.Syntax;
            }
        }

        /// `ORDER BY key [ASC|DESC] [NULLS FIRST|LAST], ...` of an aggregate
        /// call: the keys go to a Pool.windows slot of their own (B11).
        fn aggregateOrder(self: *Self, owner: u16) Error!u16 {
            try self.expectWord("ORDER");
            try self.expectWord("BY");
            if (self.pool.window_len == self.pool.windows.len) return self.over(.windows, error.StatementTooComplex);
            const index = self.pool.window_len;
            self.pool.window_len += 1;
            self.pool.windows[index] = .{};
            const spec = &self.pool.windows[index];
            // Keys collect here and enter the pool together: an argument may
            // hold windows of its own whose keys must not interleave.
            var order: [config.window_keys]Ast.OrderKey = undefined;
            var origin: [config.window_keys]u16 = undefined;
            var count: usize = 0;
            while (true) {
                if (count == config.window_keys) return self.over(.window_keys, error.StatementTooComplex);
                const item = try self.expression();
                try self.pool.raise(owner, item);
                var key: Ast.OrderKey = .{ .expr = item };
                if (!try self.orderUsing(&key)) {
                        if (try self.takeWord("DESC")) key.descending = true else _ = try self.takeWord("ASC");
                    }
                if (try self.takeWord("NULLS")) {
                    if (try self.takeWord("FIRST")) key.nulls_first = true else {
                        try self.expectWord("LAST");
                        key.nulls_first = false;
                    }
                }
                order[count] = key;
                origin[count] = item;
                count += 1;
                if (!try self.takeSymbol(.comma)) break;
            }
            if (!self.pool.commitWindowKeys(spec, &.{}, &.{}, order[0..count], origin[0..count])) return self.over(.window_keys, error.StatementTooComplex);
            self.pool.complex = true;
            return @intCast(index);
        }

        fn windowSpec(self:*Self,owner:u16,allow_bare:bool) Error!u16 {
            if (self.pool.window_len==self.pool.windows.len) return self.over(.windows, error.StatementTooComplex);
            const index=self.pool.window_len;self.pool.window_len+=1;
            self.pool.windows[index]=.{};const spec=&self.pool.windows[index];
            if(allow_bare and !self.isSymbol(.lparen)) {
                spec.base=try self.identifier();spec.direct=true;return @intCast(index);
            }
            spec.location=@intCast(self.current.start);
            try self.expectSymbol(.lparen);
            if((self.current.kind==.word or self.current.kind==.quoted_word) and !self.isWord("PARTITION") and !self.isWord("ORDER") and !self.isWord("ROWS") and !self.isWord("RANGE") and !self.isWord("GROUPS")) spec.base=try self.identifier();
                // Keys collect here and enter the pool together (a key may
                // hold windows of its own).
                var partition:[config.window_keys]u16=undefined;var partition_count:usize=0;
                var order:[config.window_keys]Ast.OrderKey=undefined;var order_origin:[config.window_keys]u16=undefined;var order_count:usize=0;
                if(try self.takeWord("PARTITION")) {
                    try self.expectWord("BY");
                    while(true) {
                        if (partition_count==config.window_keys) return self.over(.window_keys, error.StatementTooComplex);
                        const item=try self.expression();try self.pool.raise(owner,item);
                        partition[partition_count]=item;partition_count+=1;
                        if(!try self.takeSymbol(.comma)) break;
                    }
                }
                if(try self.takeWord("ORDER")) {
                    try self.expectWord("BY");
                    while(true) {
                        if (order_count==config.window_keys) return self.over(.window_keys, error.StatementTooComplex);
                        const item=try self.expression();try self.pool.raise(owner,item);
                        var key:Ast.OrderKey=.{.expr=item};
                        if(!try self.orderUsing(&key)) {if(try self.takeWord("DESC")) key.descending=true else _=try self.takeWord("ASC");}
                        if(try self.takeWord("NULLS")) {
                            if(try self.takeWord("FIRST")) key.nulls_first=true else {try self.expectWord("LAST");key.nulls_first=false;}
                        }
                        order[order_count]=key;order_origin[order_count]=item;order_count+=1;
                        if(!try self.takeSymbol(.comma)) break;
                    }
                }
                if(!self.pool.commitWindowKeys(spec,partition[0..partition_count],partition[0..partition_count],order[0..order_count],order_origin[0..order_count])) return self.over(.window_keys, error.StatementTooComplex);
                if(self.isWord("ROWS") or self.isWord("GROUPS") or self.isWord("RANGE")) {
                    spec.framed=true;spec.frame=if(self.isWord("ROWS")) .rows else if(self.isWord("GROUPS")) .groups else .range;
                    try self.advance();const between=try self.takeWord("BETWEEN");
                    spec.between=between;
                    spec.start=try self.frameBound(owner);
                    if(between) {try self.expectWord("AND");spec.end=try self.frameBound(owner);}
                    if(spec.start.kind==.unbounded_following or spec.end.kind==.unbounded_preceding or @intFromEnum(spec.end.kind)<@intFromEnum(spec.start.kind)) return error.WindowingError;
                    if(try self.takeWord("EXCLUDE")) {
                        if(try self.takeWord("CURRENT")){try self.expectWord("ROW");spec.exclude=.current_row;}
                        else if(try self.takeWord("GROUP")) spec.exclude=.group
                        else if(try self.takeWord("TIES")) spec.exclude=.ties
                        else {try self.expectWord("NO");try self.expectWord("OTHERS");}
                    }
                }
            try self.expectSymbol(.rparen);return @intCast(index);
        }

        /// UNBOUNDED is a frame keyword only before PRECEDING or FOLLOWING;
        /// otherwise it starts an offset expression (a column, parameter
        /// or function named unbounded).
        fn unboundedKeyword(next: lexer.Token) bool {
            if (next.kind != .word) return false;
            return next.keyword == .preceding or next.keyword == .following;
        }

        fn frameBound(self:*Self,owner:u16) Error!Ast.FrameBound {
            if(self.isWord("UNBOUNDED") and unboundedKeyword(try self.peek())) {
                try self.advance();
                if(try self.takeWord("PRECEDING")) return .{.kind=.unbounded_preceding};
                try self.expectWord("FOLLOWING");return .{.kind=.unbounded_following};
            }
            if(try self.takeWord("CURRENT")){try self.expectWord("ROW");return .{.kind=.current_row};}
            const offset=try self.expression();try self.pool.raise(owner,offset);
            if(try self.takeWord("PRECEDING")) return .{.kind=.preceding,.offset=offset};
            try self.expectWord("FOLLOWING");return .{.kind=.following,.offset=offset};
        }

        /// unicode_normal_form: NFC, NFD, NFKC or NFKD as a text literal.
        fn normalForm(self: *Self) Error!u16 {
            const token = self.current;
            if (!(self.rawWord("nfc") or self.rawWord("nfd") or self.rawWord("nfkc") or self.rawWord("nfkd"))) return error.Syntax;
            try self.advance();
            return self.pool.add(.{ .kind = .text_literal, .text = .{ .start = token.start, .end = token.end, .len = token.len } });
        }

        /// `x IS [NOT] [form] NORMALIZED` (is_normalized), after IS [NOT].
        fn normalizedTail(self: *Self, left: u16, negated: bool) Error!u16 {
            var list: ArgList = .{};
            list.push(self.pool, left);
            if (!self.rawWord("normalized")) list.push(self.pool, try self.normalForm());
            const token = self.current;
            if (!self.rawWord("normalized")) return error.Syntax;
            try self.advance();
            const name: ast.Ident = .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
            const call = try self.callNode(name, .is_normalized, list);
            return if (negated) try self.pool.add(.{ .kind = .not_op, .a = call }) else call;
        }

        /// `row OVERLAPS row` (gram.y): both rows need exactly two members
        /// (42601); the call is overlaps(a, b, c, d).
        fn overlapsTail(self: *Self, left: u16) Error!u16 {
            if (self.mode != .standard or !self.rawWord("overlaps")) return left;
            const token = self.current;
            try self.advance();
            var right: u16 = none;
            if (self.isWord("ROW") and lparenNext(try self.peek())) {
                try self.advance();
                if ((try self.peek()).kind == .symbol and (try self.peek()).symbol == .rparen) return error.Syntax;
                right = try self.arguments(.row_constructor, false);
            } else {
                try self.expectSymbol(.lparen);
                const first = try self.expression();
                if (!self.isSymbol(.comma)) return error.Syntax;
                right = try self.pool.add(.{ .kind = .row_constructor, .b = first });
                var last = first;
                while (try self.takeSymbol(.comma)) {
                    const item = try self.expression();
                    self.pool.nodes[last].next = item;
                    try self.pool.raise(right, item);
                    last = item;
                }
                try self.expectSymbol(.rparen);
            }
            var list: ArgList = .{};
            var count: usize = 0;
            for ([_]u16{ left, right }) |row| {
                var members: usize = 0;
                var item = self.pool.nodes[row].b;
                while (item != none) {
                    const next = self.pool.nodes[item].next;
                    self.pool.nodes[item].next = none;
                    list.push(self.pool, item);
                    members += 1;
                    item = next;
                }
                if (members != 2) return error.Syntax;
                count += members;
            }
            const name: ast.Ident = .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
            return try self.callNode(name, .overlaps, list);
        }

        /// A function argument list under construction (`next`-linked).
        const ArgList = struct {
            head: u16 = none,
            tail: u16 = none,

            fn push(list: *ArgList, pool: *Ast.Pool, item: u16) void {
                if (list.head == none) list.head = item else pool.nodes[list.tail].next = item;
                list.tail = item;
            }
        };

        fn callNode(self: *Self, name: ast.Ident, func: ast.Func, list: ArgList) Error!u16 {
            const node = try self.pool.add(.{ .kind = .function, .name = name, .func = func, .b = list.head });
            var item = list.head;
            while (item != none) : (item = self.pool.nodes[item].next) try self.pool.raise(node, item);
            return node;
        }

        fn expressionList(self: *Self, list: *ArgList) Error!void {
            list.push(self.pool, try self.expression());
            while (try self.takeSymbol(.comma)) list.push(self.pool, try self.expression());
        }

        fn mysqlFunction(self: *Self, date_add: bool) Error!u16 {
            const start = self.current.start;
            self.last_native_syntax = start;
            const name = try self.identifier();
            try self.expectSymbol(.lparen);
            try self.enter();
            defer self.leave();
            var args: ArgList = .{};
            args.push(self.pool, try self.expression());
            try self.expectSymbol(.comma);
            if (date_add and !try self.takeRaw("interval")) return error.Syntax;
            args.push(self.pool, try self.expression());
            var months = false;
            if (date_add and !try self.takeRaw("day")) {
                if (!try self.takeRaw("month")) return error.UnsupportedStatement;
                months = true;
            }
            const end = self.current.end;
            try self.expectSymbol(.rparen);
            const id = try self.callNode(name, if (date_add) .mysql_date_add else .mysql_ifnull, args);
            const node = &self.pool.nodes[id];
            if (!date_add) node.kind = .coalesce;
            // Native column labels keep the original expression text.
            node.text = .{ .start = start, .end = end, .len = end - start };
            node.integer = @intFromBool(months);
            return id;
        }

        /// Whether a FROM item starts with a function of gram.y's
        /// func_expr_common_subexpr that is not written `name(args)`.
        fn fromSyntaxFunction(self: *Self) Error!bool {
            if (self.mode != .standard or self.tokens.dialect != .postgres or self.current.kind != .word) return false;
            const token = self.current;
            inline for (.{ "current_date", "current_time", "current_timestamp", "localtime", "localtimestamp" }) |word| if (wordIs(self.source, token, word)) return true;
            const lparen = lparenNext(try self.peek());
            inline for (.{ "current_user", "current_role", "session_user", "system_user", "user", "current_catalog", "current_schema" }) |word| if (wordIs(self.source, token, word)) return !lparen;
            if (wordIs(self.source, token, "collation")) return wordIs(self.source, try self.peek(), "for");
            if (!lparen) return false;
            inline for (.{ "cast", "trim", "substring", "position", "overlay", "extract", "normalize", "coalesce", "nullif", "greatest", "least" }) |word| if (wordIs(self.source, token, word)) return true;
            return false;
        }

        /// SQL-syntax functions of gram.y func_expr_common_subexpr: TRIM,
        /// SUBSTRING, POSITION and OVERLAY, plus LEFT/RIGHT (reserved join
        /// words that also name functions). The current word precedes `(`.
        fn specialFunction(self: *Self) Error!?u16 {
            const token = self.current;
            const name: ast.Ident = .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len };
            if (token.isWord("LEFT") or token.isWord("RIGHT")) {
                try self.advance();
                return try self.functionCall(name);
            }
            const Form = enum { trim, substring, position, overlay, extract, normalize };
            const form: Form = if (wordIs(self.source, token, "trim")) .trim else if (wordIs(self.source, token, "substring")) .substring else if (wordIs(self.source, token, "position")) .position else if (wordIs(self.source, token, "overlay")) .overlay else if (wordIs(self.source, token, "extract")) .extract else if (wordIs(self.source, token, "normalize")) .normalize else return null;
            try self.advance();
            try self.advance();
            try self.enter();
            defer self.leave();
            var list: ArgList = .{};
            var func: ast.Func = .none;
            switch (form) {
                .trim => {
                    func = .btrim;
                    if (try self.takeRaw("both")) {} else if (try self.takeRaw("leading")) {
                        func = .ltrim;
                    } else if (try self.takeRaw("trailing")) func = .rtrim;
                    // trim_list: a_expr FROM expr_list | FROM expr_list | expr_list.
                    if (try self.takeWord("FROM")) {
                        try self.expressionList(&list);
                    } else {
                        const first = try self.expression();
                        if (try self.takeWord("FROM")) {
                            try self.expressionList(&list);
                            list.push(self.pool, first);
                        } else {
                            list.push(self.pool, first);
                            while (try self.takeSymbol(.comma)) list.push(self.pool, try self.expression());
                        }
                    }
                },
                .substring => if (!self.isSymbol(.rparen)) {
                    list.push(self.pool, try self.expression());
                    if (self.mode == .standard and try self.takeRaw("similar")) {
                        // substring(x SIMILAR pattern ESCAPE escape) is
                        // substring(x, pattern, escape) (wave 4 text-json).
                        list.push(self.pool, try self.expression());
                        if (!try self.takeRaw("escape")) return error.Syntax;
                        list.push(self.pool, try self.expression());
                    } else if (try self.takeWord("FROM")) {
                        const start = try self.expression();
                        list.push(self.pool, start);
                        if (try self.takeWord("FOR")) list.push(self.pool, try self.expression());
                    } else if (try self.takeWord("FOR")) {
                        // substring(x FOR n) is substring(x, 1, n::int4); FROM may follow.
                        const count = try self.expression();
                        if (try self.takeWord("FROM")) {
                            list.push(self.pool, try self.expression());
                            list.push(self.pool, count);
                        } else {
                            list.push(self.pool, try self.pool.add(.{ .kind = .int_literal, .integer = 1 }));
                            list.push(self.pool, try self.pool.add(.{ .kind = .cast, .cast_type = .int4, .a = count }));
                        }
                    } else while (try self.takeSymbol(.comma)) list.push(self.pool, try self.expression());
                },
                .position => if (!self.isSymbol(.rparen)) {
                    func = .strpos;
                    const needle = try self.other();
                    try self.expectWord("IN");
                    list.push(self.pool, try self.other());
                    list.push(self.pool, needle);
                },
                .extract => if (!self.isSymbol(.rparen)) {
                    // extract_arg: an identifier, keyword or string constant,
                    // passed to extract(text, source) as a text literal.
                    const field = self.current;
                    const literal: lexer.Quoted = switch (field.kind) {
                        .string => field.quoted(),
                        .word, .quoted_word => blk: {
                            if (field.kind == .word and lexer.reserved(field.keyword)) return error.Syntax;
                            break :blk .{ .start = field.start, .end = field.end, .len = field.end - field.start };
                        },
                        else => return error.Syntax,
                    };
                    try self.advance();
                    list.push(self.pool, try self.pool.add(.{ .kind = .text_literal, .text = literal }));
                    try self.expectWord("FROM");
                    list.push(self.pool, try self.expression());
                },
                .normalize => if (!self.isSymbol(.rparen)) {
                    // NORMALIZE(a [, NFC|NFD|NFKC|NFKD]): the form is a keyword.
                    list.push(self.pool, try self.expression());
                    if (try self.takeSymbol(.comma)) list.push(self.pool, try self.normalForm());
                },
                .overlay => if (!self.isSymbol(.rparen)) {
                    list.push(self.pool, try self.expression());
                    if (try self.takeRaw("placing")) {
                        list.push(self.pool, try self.expression());
                        try self.expectWord("FROM");
                        list.push(self.pool, try self.expression());
                        if (try self.takeWord("FOR")) list.push(self.pool, try self.expression());
                    } else while (try self.takeSymbol(.comma)) list.push(self.pool, try self.expression());
                },
            }
            try self.expectSymbol(.rparen);
            return try self.callNode(name, func, list);
        }

        fn caseExpr(self: *Self) Error!u16 {
            const operand = if (self.isWord("WHEN")) none else try self.expression();
            var first: u16 = none;
            var last: u16 = none;
            while (try self.takeWord("WHEN")) {
                const condition = try self.expression();
                try self.expectWord("THEN");
                const result = try self.expression();
                const arm = try self.pool.add(.{ .kind = .when_arm, .a = condition, .b = result });
                if (first == none) {
                    first = arm;
                } else {
                    self.pool.nodes[last].next = arm;
                }
                last = arm;
            }
            if (first == none) return error.Syntax;
            const otherwise = if (try self.takeWord("ELSE")) try self.expression() else none;
            try self.expectWord("END");
            const node = try self.pool.add(.{ .kind = .case_expr, .a = operand, .b = first, .c = otherwise });
            var arm = self.pool.nodes[first].next;
            while (arm != none) : (arm = self.pool.nodes[arm].next) try self.pool.raise(node, arm);
            return node;
        }

        fn primary(self: *Self) Error!u16 {
            const token = self.current;
            switch (token.kind) {
                .integer => {
                    try self.advance();
                    // Integer literals beyond int8 are NUMERIC, as in PostgreSQL.
                    if (token.integer > 9223372036854775807) return self.pool.add(.{ .kind = .decimal_literal, .name = .{ .span = .{ .start = token.start, .len = token.len } } });
                    return self.pool.add(.{ .kind = .int_literal, .integer = @intCast(token.integer), .text = token.quoted() });
                },
                .decimal => {
                    try self.advance();
                    return self.pool.add(.{ .kind = .decimal_literal, .name = .{ .span = .{ .start = token.start, .len = token.len } } });
                },
                .string => {
                    try self.advance();
                    return self.pool.add(.{ .kind = .text_literal, .text = token.quoted() });
                },
                .parameter => {
                    try self.advance();
                    const param = try self.pool.add(.{ .kind = .param, .integer = @intCast(token.integer), .text = .{ .start = @intCast(token.start), .end = @intCast(token.start), .len = 0 } });
                    // `$1.field` / `$1[i]` (ParamRef indirection; B11 wave 6
                    // records lane).
                    return self.fieldTail(try self.subscriptTail(param));
                },
                .symbol => {
                    if (token.symbol != .lparen) return error.Syntax;
                    try self.advance();
                    if (self.mode == .standard and (self.queryWord() or (self.isSymbol(.lparen) and try self.parenthesizedQueryAhead()))) {
                        const query_index = try self.query();
                        try self.expectSymbol(.rparen);
                        self.pool.complex = true;
                        // Located at its "(" (the SubLink's location), one past
                        // the offset as an operator's.
                        const sublink = try self.pool.add(.{ .kind = .scalar_subquery, .integer = query_index, .text = .{ .start = @intCast(token.start + 1), .end = 0, .len = 0 } });
                        // `(SELECT ...)[i]` / `(SELECT ...).f` (select_with_parens
                        // indirection).
                        if (self.isSymbol(.lbracket) or self.isSymbol(.dot)) return self.fieldTail(try self.subscriptTail(sublink));
                        return sublink;
                    }
                    // exprLocation of the parenthesized expression: its
                    // first token (a missing field's error position).
                    const inner_start = self.current.start;
                    const inner = try self.expression();
                    if (self.mode == .standard and try self.takeSymbol(.comma)) {
                        const row = try self.pool.add(.{ .kind = .row_constructor, .b = inner });
                        var last = inner;
                        while (true) {
                            const item = try self.expression();
                            self.pool.nodes[last].next = item;
                            try self.pool.raise(row, item);
                            last = item;
                            if (!try self.takeSymbol(.comma)) break;
                        }
                        try self.expectSymbol(.rparen);
                        return self.overlapsTail(row);
                    }
                    try self.expectSymbol(.rparen);
                    return self.fieldTailFrom(try self.subscriptTail(inner), inner_start);
                },
                .end => return error.Syntax,
                .word, .quoted_word => {},
            }
            if (try self.internalCharLiteral()) {
                _ = try self.typeName();
                const literal = self.current;
                try self.advance();
                const inner = try self.pool.add(.{ .kind = .text_literal, .text = literal.quoted() });
                return self.pool.add(.{ .kind = .cast, .cast_type = .pg_internal_char, .a = inner, .typmod = -1 });
            }
            if (token.kind == .word) {
                // VALUES is a col_name_keyword: a column reference (a domain
                // CHECK's `values > 1`), never a function name.
                if (token.keyword == .values and self.mode == .standard and !lparenNext(try self.peek())) {
                    if (token.len > config.name_bytes) return error.NameCapacity;
                    try self.advance();
                    return self.pool.add(.{ .kind = .column, .name = .{ .span = .{ .start = token.start, .len = token.len }, .len = token.len } });
                }
                if (try self.takeWord("NULL")) return self.pool.add(.{ .kind = .null_literal });
                // TRUE / FALSE keep their token's place (exprLocation of an A_Const).
                if (try self.takeWord("TRUE")) return self.pool.add(.{ .kind = .bool_literal, .boolean = true, .text = token.quoted() });
                if (try self.takeWord("FALSE")) return self.pool.add(.{ .kind = .bool_literal, .boolean = false, .text = token.quoted() });
                if (try self.takeWord("CASE")) return self.caseExpr();
                if (self.mode == .standard and self.isWord("ROW") and lparenNext(try self.peek())) {
                    try self.advance();
                    const after = try self.peek();
                    if (after.kind == .symbol and after.symbol == .rparen) {
                        try self.advance();
                        try self.advance();
                        return self.overlapsTail(try self.pool.add(.{ .kind = .row_constructor }));
                    }
                    return self.overlapsTail(try self.arguments(.row_constructor, false));
                }
                if (try self.takeWord("CAST")) {
                    try self.expectSymbol(.lparen);
                    const inner = try self.expression();
                    try self.expectWord("AS");
                    if (self.mode == .standard and self.tokens.dialect == .mysql and
                        (self.rawWord("signed") or self.rawWord("unsigned")))
                    {
                        const target: ast.Type = if (self.rawWord("unsigned")) .mysql_bigint_unsigned else .int8;
                        try self.advance();
                        _ = try self.takeWord("INTEGER");
                        const end = self.current.end;
                        try self.expectSymbol(.rparen);
                        self.last_native_syntax = token.start;
                        return self.pool.add(.{
                            .kind = .cast, .cast_type = target, .typmod = ast.mysql_integer_cast_typmod, .a = inner,
                            .text = .{ .start = token.start, .end = end, .len = end - token.start },
                        });
                    }
                    const target = try self.castTarget(inner);
                    self.notePosition(target, token.start + 1);
                    try self.expectSymbol(.rparen);
                    return target;
                }
                // National character constant N'...' (scan.l xnstart): an
                // NCHAR-typed literal, bpchar without a length.
                if (token.len == 1 and wordIs(self.source, token, "n") and self.tokens.dialect == .postgres) {
                    const after = try self.peek();
                    if (after.kind == .string and after.form == .standard and after.start == token.end + 1) {
                        try self.advance();
                        const literal = self.current;
                        try self.advance();
                        const inner = try self.pool.add(.{ .kind = .text_literal, .text = literal.quoted() });
                        return self.pool.add(.{ .kind = .cast, .cast_type = .bpchar, .typmod = -1, .a = inner });
                    }
                }
                // Bit-string constants B'...' and X'...' (the quote follows
                // the letter directly): BIT without a typmod, read by bit_in
                // (an X literal reaches it as x and the hex digits).
                const hex_bits = token.len == 1 and wordIs(self.source, token, "x") and self.tokens.dialect == .postgres;
                if (token.len == 1 and (hex_bits or wordIs(self.source, token, "b"))) {
                    const after = try self.peek();
                    if (after.kind == .string and after.form == .standard and after.start == token.end + 1) {
                        try self.advance();
                        const literal = self.current;
                        try self.advance();
                        var quoted = literal.quoted();
                        quoted.form = if (hex_bits) .hex_bits else .bin_bits;
                        if (hex_bits) quoted.len += 1;
                        const inner = try self.pool.add(.{ .kind = .text_literal, .text = quoted });
                        return self.pool.add(.{ .kind = .cast, .cast_type = .bit, .typmod = -1, .a = inner });
                    }
                }
                // INTERVAL '...' [qualifier] and INTERVAL (p) '...' (gram.y
                // AexprConst): the qualifier follows the literal.
                if (token.keyword == .interval) {
                    const after = try self.peek();
                    if (after.kind == .string or (after.kind == .symbol and after.symbol == .lparen)) {
                        try self.advance();
                        var interval_typmod: i32 = -1;
                        if (self.isSymbol(.lparen)) {
                            try self.advance();
                            const value = try self.intervalPrecision();
                            try self.expectSymbol(.rparen);
                            interval_typmod = try intervalModifier(interval_text.full_range, value);
                        }
                        if (self.current.kind != .string) return error.Syntax;
                        const literal = self.current;
                        try self.advance();
                        if (interval_typmod == -1) interval_typmod = try self.intervalQualifier();
                        const inner = try self.pool.add(.{ .kind = .text_literal, .text = literal.quoted() });
                        return self.pool.add(.{ .kind = .cast, .cast_type = .interval, .typmod = interval_typmod, .a = inner });
                    }
                }
                // Typed literal: DATE '...', TIMESTAMP [WITH TIME ZONE] '...', ...
                if (typeWord(token) or (self.mode == .standard and self.tokens.dialect == .postgres and self.stringMayFollow() and catalogPlainWord(self.source, token))) {
                    const after = try self.peek();
                    // `timestamptz(date '...', time '...')` is a call: a
                    // type's precision is an integer.
                    const call = after.kind == .symbol and after.symbol == .lparen and self.tokens.dialect == .postgres and
                        (token.isWord("TIMESTAMPTZ") or token.isWord("TIMETZ")) and if (self.peekSecond()) |second| second.kind != .integer else false;
                    if (after.kind == .string or (typeWord(token) and !call and multiwordType(token, after))) {
                        const target = try self.typeName();
                        if (self.current.kind != .string) return error.Syntax;
                        // CHAR 'x' without a length is unrestricted (gram.y
                        // ConstCharacter), unlike a bpchar column's char(1).
                        const unrestricted = target.ty == .bpchar and self.previous_end > 0 and self.source[self.previous_end - 1] != ')';
                        const literal = self.current;
                        try self.advance();
                        const inner = try self.pool.add(.{ .kind = .text_literal, .text = literal.quoted() });
                        return self.pool.add(.{ .kind = .cast, .cast_type = target.ty, .typmod = if (unrestricted) -1 else target.typmod, .a = inner });
                    }
                }
                // A typed literal of any other type name (gram.y AexprConst
                // `func_name Sconst`): `widget '(0,0,3)'` is CAST('(0,0,3)'
                // AS widget), the type resolved when bound.
                if (self.mode == .standard and self.tokens.dialect == .postgres and token.keyword == .none and self.stringMayFollow() and
                    !reservedWord(token.raw(self.source)) and !wordIs(self.source, token, "escape") and !wordIs(self.source, token, "uescape"))
                {
                    const after = try self.peek();
                    if (after.kind == .string) {
                        const name = try self.identifier();
                        if (self.current.kind != .string) return error.Syntax;
                        const literal = self.current;
                        try self.advance();
                        const inner = try self.pool.add(.{ .kind = .text_literal, .text = literal.quoted() });
                        return self.pool.add(.{ .kind = .cast, .cast_type = .unknown, .a = inner, .name = name });
                    }
                }
                // XMLEXISTS(path PASSING [BY {REF|VALUE}] document [BY {REF|VALUE}])
                // (B11 wave 5 xml lane): xml_call xmlexists(path, document).
                if (self.mode == .standard and wordIs(self.source, token, "xmlexists") and lparenNext(try self.peek())) {
                    const name = try self.identifier();
                    try self.expectSymbol(.lparen);
                    try self.enter();
                    defer self.leave();
                    const path = try self.primary();
                    if (!try self.takeRaw("passing")) return error.Syntax;
                    try self.xmlPassingMechanism();
                    const document = try self.primary();
                    try self.xmlPassingMechanism();
                    try self.expectSymbol(.rparen);
                    self.pool.nodes[path].next = document;
                    const call = try self.pool.add(.{ .kind = .function, .func = .xml_call, .name = name, .b = path, .integer = @intFromEnum(ast.XmlFn.xmlexists) });
                    try self.pool.raise(call, path);
                    try self.pool.raise(call, document);
                    return call;
                }
                // XMLPARSE({DOCUMENT|CONTENT} expr [{PRESERVE|STRIP} WHITESPACE])
                // and XMLSERIALIZE({DOCUMENT|CONTENT} expr AS type).
                if (self.mode == .standard and (wordIs(self.source, token, "xmlparse") or wordIs(self.source, token, "xmlserialize")) and lparenNext(try self.peek())) {
                    const serialize = wordIs(self.source, token, "xmlserialize");
                    const name = try self.identifier();
                    try self.expectSymbol(.lparen);
                    var document = false;
                    if (try self.takeRaw("document")) {
                        document = true;
                    } else if (!try self.takeRaw("content")) return error.Syntax;
                    const argument = try self.expression();
                    var call: ast.Node = .{ .kind = .function, .func = if (serialize) .xmlserialize else .xmlparse, .name = name, .b = argument, .integer = @intFromBool(document) };
                    if (serialize) {
                        try self.expectWord("AS");
                        const target = try self.typeName();
                        call.cast_type = target.ty;
                        call.typmod = target.typmod;
                        // [NO] INDENT (B11 wave 5 xml lane).
                        if (try self.takeRaw("indent")) {
                            call.integer |= 2;
                        } else if (try self.takeRaw("no")) {
                            if (!try self.takeRaw("indent")) return error.Syntax;
                        }
                    } else if (try self.takeRaw("preserve")) {
                        // Bit 2: PRESERVE WHITESPACE (ruleutils prints it).
                        call.integer |= 4;
                        if (!try self.takeRaw("whitespace")) return error.Syntax;
                    } else if (try self.takeRaw("strip")) {
                        if (!try self.takeRaw("whitespace")) return error.Syntax;
                    }
                    try self.expectSymbol(.rparen);
                    return self.pool.add(call);
                }
                // SQL/XML publishing forms (B11 wave 4).
                if (self.mode == .standard and lparenNext(try self.peek()) and (wordIs(self.source, token, "xmlelement") or wordIs(self.source, token, "xmlforest") or
                    wordIs(self.source, token, "xmlpi") or wordIs(self.source, token, "xmlroot")))
                    return self.xmlPublishing();
                // Array literals and PostgreSQL's ARRAY(query) constructor.
                if (self.mode == .standard and wordIs(self.source, token, "array")) {
                    const after = try self.peek();
                    if (after.kind == .symbol and after.symbol == .lbracket) {
                        const name = try self.identifier();
                        return self.arrayConstructor(name);
                    }
                    if (self.tokens.dialect == .postgres and lparenNext(after)) {
                        try self.advance();
                        try self.expectSymbol(.lparen);
                        if (!self.queryWord()) return error.Syntax;
                        const query_index = try self.query();
                        try self.expectSymbol(.rparen);
                        self.pool.complex = true;
                        const node = try self.pool.add(.{ .kind = .scalar_subquery, .func = .array_subquery, .integer = query_index });
                        return self.subscriptTail(node);
                    }
                }
                // SQL-standard niladic functions.
                if (wordIs(self.source, token, "current_timestamp") or wordIs(self.source, token, "current_date") or
                    wordIs(self.source, token, "current_time") or wordIs(self.source, token, "localtime") or wordIs(self.source, token, "localtimestamp"))
                {
                    const name = try self.identifier();
                    // CURRENT_TIME[(p)], CURRENT_TIMESTAMP[(p)], LOCALTIME[(p)],
                    // LOCALTIMESTAMP[(p)]: an Iconst precision above 6 is 6.
                    var precision_typmod: i32 = -1;
                    if (!wordIs(self.source, token, "current_date") and self.isSymbol(.lparen)) {
                        try self.advance();
                        if (self.current.kind != .integer or self.current.integer > 2147483647) return error.Syntax;
                        // Above 6 is reduced to 6 by the binder, with
                        // PostgreSQL's WARNING.
                        precision_typmod = @intCast(@min(self.current.integer, 1000));
                        try self.advance();
                        try self.expectSymbol(.rparen);
                    }
                    return self.pool.add(.{ .kind = .function, .name = name, .typmod = precision_typmod });
                }
                // current_user / current_role / session_user / user (B11 wave 3).
                if (self.mode == .standard and (wordIs(self.source, token, "current_user") or wordIs(self.source, token, "current_role") or
                    wordIs(self.source, token, "session_user") or wordIs(self.source, token, "system_user") or wordIs(self.source, token, "user")) and !lparenNext(try self.peek()))
                {
                    const func: ast.Func = if (wordIs(self.source, token, "session_user")) .session_user else if (wordIs(self.source, token, "system_user")) .system_user else .current_user;
                    const name = try self.identifier();
                    return self.pool.add(.{ .kind = .function, .name = name, .func = func });
                }
                // Reserved: `system_user()` is 42601.
                if (self.mode == .standard and wordIs(self.source, token, "system_user") and lparenNext(try self.peek())) {
                    try self.advance();
                    return error.Syntax;
                }
                // CURRENT_CATALOG (F762) and CURRENT_SCHEMA (F763) without
                // parentheses: current_database() and current_schema().
                // current_catalog is reserved: `current_catalog()` is 42601.
                if (self.mode == .standard and wordIs(self.source, token, "current_catalog") and lparenNext(try self.peek())) return error.Syntax;
                if (self.mode == .standard and (wordIs(self.source, token, "current_catalog") or wordIs(self.source, token, "current_schema")) and !lparenNext(try self.peek())) {
                    const catalog_name = wordIs(self.source, token, "current_catalog");
                    const name = try self.identifier();
                    return self.pool.add(.{ .kind = .function, .name = name, .func = if (catalog_name) .current_database else .current_schema });
                }
                // COLLATION FOR (expr): pg_collation_for(expr) (B11 wave 6).
                if (self.mode == .standard and self.tokens.dialect == .postgres and wordIs(self.source, token, "collation") and wordIs(self.source, try self.peek(), "for")) {
                    const name = try self.identifier();
                    try self.advance();
                    try self.expectSymbol(.lparen);
                    try self.enter();
                    defer self.leave();
                    var list: ArgList = .{};
                    list.push(self.pool, try self.expression());
                    try self.expectSymbol(.rparen);
                    return try self.callNode(name, .pg_collation_for, list);
                }
                if (self.mode == .standard and lparenNext(try self.peek())) {
                    if (self.tokens.dialect == .mysql) {
                        if (self.rawWord("ifnull")) return self.mysqlFunction(false);
                        if (self.rawWord("date_add")) return self.mysqlFunction(true);
                    }
                    if (try self.specialFunction()) |id| return id;
                }
                if ((self.isWord("GREATEST") or self.isWord("LEAST")) and lparenNext(try self.peek())) {
                    const func: ast.Func = if (self.isWord("GREATEST")) .greatest else .least;
                    const name = try self.identifier();
                    const id = try self.arguments(.function, false);
                    self.pool.nodes[id].func = func;
                    self.pool.nodes[id].name = name;
                    return id;
                }
                if ((self.isWord("COALESCE") or self.isWord("NULLIF")) and lparenNext(try self.peek())) {
                    const is_coalesce = self.isWord("COALESCE");
                    try self.advance();
                    const node = try self.arguments(if (is_coalesce) .coalesce else .nullif, false);
                    if (!is_coalesce) {
                        // NULLIF takes exactly two arguments: a = first, b = second.
                        const first = self.pool.nodes[node].b;
                        const second = self.pool.nodes[first].next;
                        if (second == none or self.pool.nodes[second].next != none) return error.Syntax;
                        self.pool.nodes[first].next = none;
                        self.pool.nodes[node].a = first;
                        self.pool.nodes[node].b = second;
                    }
                    return node;
                }
            }
            if (self.mode == .standard and token.kind == .word and self.isWord("EXISTS") and lparenNext(try self.peek())) {
                try self.advance();
                try self.advance();
                if (!self.queryWord()) return error.Syntax;
                const query_index = try self.query();
                try self.expectSymbol(.rparen);
                self.pool.complex = true;
                return self.pool.add(.{ .kind = .exists_subquery, .integer = query_index });
            }
            // KEY is an unreserved word in PostgreSQL: a column name here
            // (B11 wave 6, catalog lane; Django reads `idx.key`).
            // KEY, and SET before `(` (a function named set), are
            // unreserved words in PostgreSQL.
            const unreserved = self.mode == .standard and self.current.kind == .word and
                (self.current.keyword == .key or (self.current.keyword == .set and lparenNext(try self.peek())));
            const name = if (unreserved) try self.label() else try self.identifier();
            if (self.isSymbol(.lparen)) return self.functionCall(name);
            if (try self.takeSymbol(.dot)) {
                if (self.mode == .standard and try self.takeSymbol(.star)) return self.pool.add(.{ .kind = .column, .star = true, .qualifier = name });
                var qualifier = name;
                // After a dot any word is a column label (ColLabel).
                var column = if (self.mode == .standard and self.current.kind == .word) try self.label() else try self.identifier();
                if (self.mode == .standard and self.tokens.dialect == .postgres and self.isSymbol(.lparen)) {
                    const call = try self.functionCall(column);
                    self.pool.nodes[call].qualifier = name;
                    return call;
                }
                // `schema.table.column` and `catalog.schema.table.column`
                // (F651, B11 wave 5): the column's qualifier is the table,
                // the binder checks the schema.
                var schema: ?ast.Ident = null;
                if (self.mode == .standard and self.isSymbol(.dot)) {
                    try self.advance();
                    // `A.B.*` (columnref with a star third field):
                    // schema.table.* or, in a SQL function,
                    // function.parameter.* (sql_fn_post_column_ref).
                    if (try self.takeSymbol(.star)) {
                        const star = try self.pool.add(.{ .kind = .column, .star = true, .qualifier = column });
                        ast.setColumnSchema(&self.pool.nodes[star], name);
                        return star;
                    }
                    const third = try self.identifier();
                    if (self.isSymbol(.dot)) {
                        try self.advance();
                        try self.pool.addCatalog(name);
                        schema = column;
                        qualifier = third;
                        column = try self.identifier();
                    } else {
                        schema = name;
                        qualifier = column;
                        column = third;
                    }
                }
                const node = try self.pool.add(.{ .kind = .column, .name = column, .qualifier = qualifier });
                if (schema) |named| ast.setColumnSchema(&self.pool.nodes[node], named);
                return self.columnTail(node);
            }
            return self.columnTail(try self.pool.add(.{ .kind = .column, .name = name }));
        }

        /// A column's subscripts, then field selections after them
        /// (`c2[2].f2`: indirection, as in a_expr's columnref).
        fn columnTail(self: *Self, column: u16) Error!u16 {
            const tree = try self.subscriptTail(column);
            return if (tree == column) tree else self.fieldTail(tree);
        }


        /// `[elem, ...]` after ARRAY (and nested `[...]` sub-arrays): an
        /// array_constructor call named `array`.
        fn arrayConstructor(self: *Self, name: ast.Ident) Error!u16 {
            try self.enter();
            defer self.leave();
            try self.expectSymbol(.lbracket);
            const node = try self.pool.add(.{ .kind = .function, .func = .array_constructor, .name = name });
            if (try self.takeSymbol(.rbracket)) return node;
            var last: u16 = none;
            while (true) {
                const item = if (self.isSymbol(.lbracket)) try self.arrayConstructor(name) else try self.expression();
                if (last == none) self.pool.nodes[node].b = item else self.pool.nodes[last].next = item;
                try self.pool.raise(node, item);
                last = item;
                if (!try self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rbracket);
            return node;
        }

        /// Whether a parsed target holds a call to a set-returning built-in
        /// (bounded walk; the binder checks where they may appear).
        fn setCallParsed(self: *Self, start: usize) bool {
            var index: usize = start;
            while (index < self.pool.len) : (index += 1) {
                const n = &self.pool.nodes[index];
                // A user operator's function may return a set.
                if ((n.kind == .unary or n.kind == .binary) and n.op == .user_operator) return true;
                if (n.kind != .function) continue;
                var buf: [64]u8 = undefined;
                const name = identText(self.source, n.name, &buf) orelse continue;
                if (types.same(name, "generate_series") or types.same(name, "unnest") or types.same(name, "generate_subscripts") or
                    types.same(name, "regexp_matches") or types.same(name, "regexp_split_to_table") or types.same(name, "jsonb_path_query") or
                    types.same(name, "_pg_expandarray") or types.same(name, "aclexplode") or @import("json_sets.sig").lookup(name) != null or
                    types.same(name, "pg_snapshot_xip") or types.same(name, "txid_snapshot_xip") or types.same(name, "pg_listening_channels") or
                    types.same(name, "pg_tablespace_databases") or types.same(name, "ts_token_type") or @import("server_sets.sig").lookup(name) != null) return true;
            }
            return false;
        }

        /// `(base).name` and `(base).*` field selection (B11 wave 5,
        /// composite lane), repeated and mixed with subscripts.
        fn fieldTail(self: *Self, base: u16) Error!u16 {
            return self.fieldTailFrom(base, 0);
        }

        /// The same; `start`: the offset of the parenthesized base's first
        /// token (a missing field's error position; 0: none).
        fn fieldTailFrom(self: *Self, base: u16, start: usize) Error!u16 {
            var current = base;
            while (self.mode == .standard and self.tokens.dialect == .postgres and self.isSymbol(.dot)) {
                try self.advance();
                if (try self.takeSymbol(.star)) {
                    const all = try self.pool.add(.{ .kind = .field_select, .a = current, .star = true });
                    try self.pool.raise(all, current);
                    return all;
                }
                // A field name is any label (attr_name: ColLabel).
                const name = try self.label();
                const node = try self.pool.add(.{ .kind = .field_select, .a = current, .name = name, .text = .{ .start = @intCast(start), .end = @intCast(start), .len = 0 } });
                try self.pool.raise(node, current);
                current = try self.subscriptTail(node);
            }
            return current;
        }

        /// `base[i]`, `base[lo:hi]` (either bound optional), repeated: one
        /// array_subscript call over every subscript (array.Subscripts).
        fn subscriptTail(self: *Self, base: u16) Error!u16 {
            if (self.mode != .standard or !self.isSymbol(.lbracket)) return base;
            const node = try self.pool.add(.{ .kind = .function, .func = .array_subscript, .b = base, .name = self.pool.nodes[base].name });
            var layout: array_module.Subscripts = .{};
            var last = base;
            while (try self.takeSymbol(.lbracket)) {
                if (layout.count == array_module.max_dims) return self.tooManySubscripts();
                var flag: u3 = 0;
                var bounds: [2]u16 = .{ none, none };
                if (!self.isSymbol(.colon)) {
                    bounds[0] = try self.expression();
                    flag |= array_module.Subscripts.lower_flag;
                }
                if (try self.takeSymbol(.colon)) {
                    flag |= array_module.Subscripts.slice_flag;
                    if (!self.isSymbol(.rbracket)) {
                        bounds[1] = try self.expression();
                        flag |= array_module.Subscripts.upper_flag;
                    }
                } else if (bounds[0] == none) return error.Syntax;
                try self.expectSymbol(.rbracket);
                for (bounds) |bound| if (bound != none) {
                    self.pool.nodes[last].next = bound;
                    try self.pool.raise(node, bound);
                    last = bound;
                };
                layout.flags[layout.count] = flag;
                layout.count += 1;
            }
            try self.pool.raise(node, base);
            self.pool.nodes[node].integer = layout.encode();
            return node;
        }
    };
}
