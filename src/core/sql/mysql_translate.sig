//! MySQL statements as PostgreSQL text (dialect-only;
//! docs/SQL_MYSQL_DIALECT.md). A translated statement runs on the engine's
//! PostgreSQL paths, so MySQL's rules are decided here, once per statement
//! and never per row: string collations become `lower(...)` keys, a string
//! meeting a number is converted, division is decimal, GROUP BY takes
//! aliases, NULLs sort first. What has no exact equal is refused with a
//! message. Fixed storage in the caller's Translator; no allocation.
const std = @import("std");
const types = @import("types.sig");
const lexer = @import("mysql_lexer.sig");
const functions = @import("mysql_functions.sig");
const dates = @import("mysql_datetime.sig");
const session_module = @import("mysql_session.sig");
const model = @import("mysql_types.sig");
const ddl = @import("mysql_ddl.sig");
const show = @import("mysql_show.sig");
const calls = @import("mysql_calls.sig");
const dml = @import("mysql_dml.sig");

const Token = lexer.Token;
const Symbol = lexer.Symbol;
pub const Error = types.Error;
pub const Ty = model.Ty;
pub const Class = model.Class;
pub const Session = session_module.Session;

pub const token_capacity = 32768;
pub const output_bytes = 256 * 1024;
pub const step_capacity = 1024;
pub const relation_capacity = 128;
pub const item_capacity = 1024;
pub const column_capacity = 2048;
pub const cte_capacity = 32;
pub const frame_capacity = 32;
pub const argument_capacity = 64;
const depth_limit = 128;

/// One emitted expression: it starts at `start` and ends where the output
/// ended when it was made.
pub const Expr = struct {
    start: usize = 0,
    ty: Ty = .{},
    /// The literal token it is, when it is nothing else.
    literal: Literal = .none,
    token: u32 = 0,
    /// A plain column of the current frame (relation and column index).
    relation: u16 = no_relation,
    column: u16 = 0,

    /// (TRUE and FALSE are numbers everywhere but in JSON.)
    pub const Literal = enum(u8) { none, string, number, boolean };
};
const no_relation: u16 = 0xffff;

pub const Relation = struct {
    /// Alias or table name.
    name: [64]u8 = undefined,
    len: u8 = 0,
    /// Catalog slot, or `derived` with its columns in the pool.
    table: u32 = derived,
    first: u16 = 0,
    count: u16 = 0,
    /// Columns of a NATURAL / USING join may repeat: names stay bare.
    merged: bool = false,
    /// Nullable side of an outer join: its columns are.
    outer: bool = false,

    const derived: u32 = 0xffffffff;

    fn text(self: *const Relation) []const u8 {
        return self.name[0..self.len];
    }
};

pub const PoolColumn = struct {
    name: [64]u8 = undefined,
    len: u8 = 0,
    ty: Ty = .{},
};

pub const Item = struct {
    /// Its tokens, without the alias.
    first: u32 = 0,
    last: u32 = 0,
    /// The alias token (0: none; token 0 is the statement's first word).
    alias: u32 = 0,
    star: bool = false,
    ty: Ty = .{},
    /// Its text without the alias, while its SELECT is being made.
    start: usize = 0,
    end: usize = 0,
};

/// A GROUP BY key: a plain column (or `no_relation`) and its tokens.
const GroupKey = struct {
    relation: u16 = no_relation,
    column: u16 = 0,
    first: u32 = 0,
    last: u32 = 0,
    /// Grouped by its case-folded text.
    folded: bool = false,
};

/// Two columns WHERE or ON made equal (`other` absent: a constant).
const Equality = struct { relation: u16, column: u16, other: u16 = no_relation, other_column: u16 = 0 };

const Phase = enum { source, keys, items, having, order };

pub const Frame = struct {
    parent: u16 = no_relation,
    relations: u16 = 0,
    items: u16 = 0,
    item_count: u16 = 0,
    phase: Phase = .source,
    grouped: bool = false,
    rollup: bool = false,
    /// Inside an aggregate's arguments.
    aggregate: u8 = 0,
    keys: [32]GroupKey = @splat(.{}),
    key_count: u8 = 0,
    equalities: [24]Equality = undefined,
    equality_count: u8 = 0,
};

const Cte = struct {
    name: [64]u8 = undefined,
    len: u8 = 0,
    first: u16 = 0,
    count: u16 = 0,
};

/// Clause positions of one SELECT (0: absent).
/// Where a moved string is: the tokens of the whole expression (`outer` to
/// `last`) and the first of the string, a function's argument (`call`) or an
/// operand. `first` 0: none.
pub const Moved = struct { outer: usize = 0, first: usize = 0, last: usize = 0, call: bool = false };

const Clauses = struct {
    from: usize = 0,
    where: usize = 0,
    group: usize = 0,
    having: usize = 0,
    window: usize = 0,
    order: usize = 0,
    limit: usize = 0,
    lock: usize = 0,
    end: usize = 0,
    set_operator: bool = false,
};

pub const StepKind = enum(u8) {
    /// Its result is the statement's.
    main,
    /// Runs first or last; its result is dropped.
    side,
    /// One of several whose affected rows add up.
    row,
    /// Its one cell is FOUND_ROWS().
    count,
    /// Its one cell is the new value of the system variable `variable`.
    variable,
};

pub const Step = struct { start: usize = 0, len: usize = 0, kind: StepKind = .main };

/// What the translated statement is to the connection.
pub const Kind = enum {
    statement,
    /// Commits an open transaction first and runs its steps in one.
    definition,
    /// Nothing to run: an OK packet.
    done,
    /// `control` says what the connection does; nothing else runs.
    control,
};

/// Transaction control, which the connection itself does.
pub const Control = enum { none, begin, begin_read_only, commit, commit_chain, rollback, rollback_chain, autocommit_on, autocommit_off };

pub const Translator = struct {
    source: []const u8 = "",
    session: *Session,
    catalog: model.Catalog,
    /// Wall clock of the statement, for nothing but messages.
    connection_id: u64 = 0,
    user: []const u8 = "root",
    tokens: [token_capacity]Token,
    token_count: usize = 0,
    at: usize = 0,
    /// Exclusive bound of the tokens an alias substitution may read.
    out: [output_bytes]u8,
    len: usize = 0,
    /// Assembly space of one function call or literal.
    temp: [output_bytes]u8,
    steps: [step_capacity]Step,
    step_count: usize = 0,
    step_start: usize = 0,
    kind: Kind = .statement,
    relations: [relation_capacity]Relation,
    relation_count: usize = 0,
    items: [item_capacity]Item,
    item_count: usize = 0,
    columns: [column_capacity]PoolColumn,
    column_count: usize = 0,
    ctes: [cte_capacity]Cte,
    cte_count: usize = 0,
    frames: [frame_capacity]Frame,
    frame_count: usize = 0,
    frame: u16 = no_relation,
    depth: usize = 0,
    /// An expression the engine stores (a default, a generated column, a
    /// CHECK, an index): host functions cannot be in it.
    stored: bool = false,
    /// Inside ON DUPLICATE KEY UPDATE: VALUES(c) and the row alias.
    upsert: bool = false,
    row_alias: []const u8 = "",
    target: u32 = Relation.derived,
    /// Columns a single-table UPDATE assigned so far (MySQL's later
    /// assignments read them): their new expressions' text.
    assigned: [64]Assigned,
    assigned_count: usize = 0,
    /// ON DUPLICATE KEY UPDATE of several rows, one engine statement each
    /// (set by the caller after 21000: a row met another of its own).
    split_rows: bool = false,
    /// Rows of that INSERT (0: no such statement).
    upsert_rows: usize = 0,
    /// The recursive CTE whose first SELECT gives its columns.
    pending_cte: u16 = no_relation,
    unify_items: bool = false,
    /// Token of the column list the pending recursive WITH query has.
    cte_names: usize = 0,
    calc_found_rows: bool = false,
    count_only: bool = false,
    /// The statement stores rows: in strict mode a date argument that is
    /// none is an error, where a query only warns.
    writes: bool = false,
    /// The last string expression moved by whole days, months or years.
    moved: Moved = .{},
    /// An order key wants the grouped column itself.
    raw_keys: bool = false,
    /// Where the aggregate itself ends inside the last call's text (0: at
    /// its end): OVER goes there.
    call_end: usize = 0,
    /// Column definitions of CREATE and ALTER TABLE (mysql_ddl.sig).
    definitions: [ddl.definition_capacity]ddl.Definition,
    definition_count: usize = 0,
    definition_at: usize = 0,
    /// Hashes of the objects this statement made already.
    made: [512]u64,
    made_count: usize = 0,
    foreign_count: usize = 0,
    control: Control = .none,
    /// The connection's state, set by the caller after reset.
    autocommit: bool = true,
    in_transaction: bool = false,
    /// The system variable a `.variable` step's value goes to.
    variable: u16 = 0,
    /// A SHOW statement as the query over information_schema it is.
    rewrite: [16384]u8,
    /// Parameters used (the highest number).
    parameters: u16 = 0,
    message: [256]u8,
    message_len: usize = 0,
    fail_at: usize = 0,

    const Self = @This();
    pub const Assigned = struct { column: u16 = 0, start: usize = 0, end: usize = 0 };

    /// Prepares for one statement. The big arrays stay undefined.
    pub fn reset(self: *Self, source: []const u8, session: *Session, catalog: model.Catalog) void {
        self.source = source;
        self.session = session;
        self.catalog = catalog;
        self.at = 0;
        self.len = 0;
        self.step_count = 0;
        self.step_start = 0;
        self.kind = .statement;
        self.relation_count = 0;
        self.item_count = 0;
        self.column_count = 0;
        self.cte_count = 0;
        self.frame_count = 0;
        self.frame = no_relation;
        self.depth = 0;
        self.stored = false;
        self.upsert = false;
        self.row_alias = "";
        self.target = Relation.derived;
        self.assigned_count = 0;
        self.split_rows = false;
        self.upsert_rows = 0;
        self.pending_cte = no_relation;
        self.unify_items = false;
        self.cte_names = 0;
        self.calc_found_rows = false;
        self.count_only = false;
        self.writes = false;
        self.raw_keys = false;
        self.call_end = 0;
        self.definition_count = 0;
        self.definition_at = 0;
        self.made_count = 0;
        self.foreign_count = 0;
        self.control = .none;
        self.variable = 0;
        self.parameters = 0;
        self.message_len = 0;
        self.fail_at = 0;
    }

    // ---- failures -------------------------------------------------------

    pub fn fail(self: *Self, err: Error, comptime format: []const u8, args: anytype) Error {
        if (std.fmt.bufPrint(&self.message, format, args)) |written| {
            self.message_len = written.len;
        } else |_| self.message_len = 0;
        return err;
    }

    fn overflow(self: *Self) Error {
        return self.fail(error.ProgramLimitExceeded, "the statement is too long once translated (maximum {d} bytes)", .{output_bytes});
    }

    pub fn unsupported(self: *Self, what: []const u8) Error {
        return self.fail(error.UnsupportedStatement, "MySQL's {s} is not supported", .{what[0..@min(what.len, 100)]});
    }

    /// MySQL's 1064 with the text the statement could not be read at.
    pub fn syntax(self: *Self) Error {
        const here = self.tokens[self.at];
        const rest = self.source[@min(here.start, self.source.len)..];
        self.fail_at = here.start;
        var keep = @min(rest.len, 80);
        while (keep > 0 and keep < rest.len and (rest[keep] & 0xc0) == 0x80) keep -= 1;
        var line: usize = 1;
        for (self.source[0..@min(here.start, self.source.len)]) |byte| line += @intFromBool(byte == '\n');
        return self.fail(error.Syntax, "near '{s}' at line {d}", .{ rest[0..keep], line });
    }

    // ---- tokens ---------------------------------------------------------

    pub inline fn token(self: *const Self) Token {
        return self.tokens[self.at];
    }

    pub fn text(self: *const Self, index: usize) []const u8 {
        return self.tokens[index].text(self.source);
    }

    pub fn wordAt(self: *const Self, index: usize, word: []const u8) bool {
        if (index > self.token_count) return false;
        const found = self.tokens[index];
        return found.kind == .word and std.ascii.eqlIgnoreCase(found.text(self.source), word);
    }

    pub fn symbolAt(self: *const Self, index: usize, symbol: Symbol) bool {
        return index <= self.token_count and self.tokens[index].kind == .symbol and self.tokens[index].symbol == symbol;
    }

    pub fn isWord(self: *const Self, word: []const u8) bool {
        return self.wordAt(self.at, word);
    }

    pub fn isSymbol(self: *const Self, symbol: Symbol) bool {
        return self.symbolAt(self.at, symbol);
    }

    pub fn takeWord(self: *Self, word: []const u8) bool {
        if (!self.isWord(word)) return false;
        self.at += 1;
        return true;
    }

    /// Two words in a row.
    pub fn takeWords(self: *Self, first: []const u8, second: []const u8) bool {
        if (!self.isWord(first) or !self.wordAt(self.at + 1, second)) return false;
        self.at += 2;
        return true;
    }

    pub fn takeSymbol(self: *Self, symbol: Symbol) bool {
        if (!self.isSymbol(symbol)) return false;
        self.at += 1;
        return true;
    }

    pub fn expectWord(self: *Self, word: []const u8) Error!void {
        if (!self.takeWord(word)) return self.syntax();
    }

    pub fn expectSymbol(self: *Self, symbol: Symbol) Error!void {
        if (!self.takeSymbol(symbol)) return self.syntax();
    }

    pub fn atEnd(self: *const Self) bool {
        return self.tokens[self.at].kind == .end or (self.isSymbol(.semicolon) and self.at + 1 == self.token_count);
    }

    pub fn expectEnd(self: *Self) Error!void {
        if (!self.atEnd()) return self.syntax();
    }

    /// The token after the parenthesis that closes the one at `open`.
    pub fn closing(self: *Self, open: usize) Error!usize {
        var depth: usize = 0;
        var index = open;
        while (index < self.token_count) : (index += 1) {
            if (self.symbolAt(index, .lparen)) depth += 1;
            if (self.symbolAt(index, .rparen)) {
                depth -= 1;
                if (depth == 0) return index + 1;
            }
        }
        self.at = open;
        return self.syntax();
    }

    pub const Name = struct {
        bytes: [64]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const Name) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn isName(self: *const Self, index: usize) bool {
        const kind = self.tokens[index].kind;
        return kind == .word or kind == .quoted;
    }

    /// The identifier (or alias string) token at `index`, decoded.
    pub fn nameAt(self: *Self, index: usize, out: *Name) Error!void {
        const found = self.tokens[index];
        const raw = found.text(self.source);
        switch (found.kind) {
            .word => {
                if (raw.len > out.bytes.len) return self.fail(error.NameCapacity, "Identifier name '{s}' is too long", .{raw[0..64]});
                @memcpy(out.bytes[0..raw.len], raw);
                out.len = raw.len;
            },
            .quoted, .string => {
                const decoded = lexer.decode(raw, false, &out.bytes) catch return self.fail(error.NameCapacity, "Identifier name is too long", .{});
                out.len = decoded.len;
                if (out.len == 0) return self.syntax();
            },
            else => {
                self.at = index;
                return self.syntax();
            },
        }
    }

    pub fn takeName(self: *Self, out: *Name) Error!void {
        if (!self.isName(self.at)) return self.syntax();
        try self.nameAt(self.at, out);
        self.at += 1;
    }

    // ---- output ---------------------------------------------------------

    pub fn put(self: *Self, bytes: []const u8) Error!void {
        if (bytes.len > self.out.len - self.len) return self.overflow();
        @memcpy(self.out[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn print(self: *Self, comptime format: []const u8, args: anytype) Error!void {
        const written = std.fmt.bufPrint(self.out[self.len..], format, args) catch return self.overflow();
        self.len += written.len;
    }

    /// A quoted PostgreSQL identifier.
    pub fn putName(self: *Self, name: []const u8) Error!void {
        try self.put("\"");
        for (name) |byte| {
            if (byte == '"') try self.put("\"");
            try self.put(&.{byte});
        }
        try self.put("\"");
    }

    /// A standard string literal.
    pub fn putString(self: *Self, value: []const u8) Error!void {
        try self.put("'");
        var from: usize = 0;
        for (value, 0..) |byte, index| {
            if (byte == 0) return self.fail(error.CharacterNotInRepertoire, "a text value holds a zero byte; use a BINARY or BLOB column", .{});
            if (byte != '\'') continue;
            try self.put(value[from .. index + 1]);
            try self.put("'");
            from = index + 1;
        }
        try self.put(value[from..]);
        try self.put("'");
    }

    pub fn putBytes(self: *Self, value: []const u8) Error!void {
        try self.put("'\\x");
        for (value) |byte| try self.put(&.{ "0123456789abcdef"[byte >> 4], "0123456789abcdef"[byte & 15] });
        try self.put("'::bytea");
    }

    /// Inserts `bytes` at `position`, moving what follows.
    pub fn insertAt(self: *Self, position: usize, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        const old = self.len;
        try self.put(bytes);
        std.mem.copyBackwards(u8, self.out[position + bytes.len .. self.len], self.out[position..old]);
        @memcpy(self.out[position..][0..bytes.len], bytes);
    }

    /// Wraps out[start..end]; returns the new end.
    pub fn wrap(self: *Self, start: usize, end: usize, prefix: []const u8, suffix: []const u8) Error!usize {
        try self.insertAt(end, suffix);
        try self.insertAt(start, prefix);
        return end + prefix.len + suffix.len;
    }

    /// Replaces out[start..end] with `bytes` (not a slice of `out`).
    pub fn replace(self: *Self, start: usize, end: usize, bytes: []const u8) Error!usize {
        const tail = self.len - end;
        if (start + bytes.len + tail > self.out.len) return self.overflow();
        if (bytes.len > end - start) {
            std.mem.copyBackwards(u8, self.out[start + bytes.len ..][0..tail], self.out[end..][0..tail]);
        } else std.mem.copyForwards(u8, self.out[start + bytes.len ..][0..tail], self.out[end..][0..tail]);
        @memcpy(self.out[start..][0..bytes.len], bytes);
        self.len = start + bytes.len + tail;
        return start + bytes.len;
    }

    /// Ends the text of one engine statement.
    pub fn endStep(self: *Self, kind: StepKind) Error!void {
        if (self.step_count == self.steps.len) return self.fail(error.ProgramLimitExceeded, "the statement needs more than {d} engine statements", .{step_capacity});
        self.steps[self.step_count] = .{ .start = self.step_start, .len = self.len - self.step_start, .kind = kind };
        self.step_count += 1;
        self.step_start = self.len;
    }

    // ---- literals -------------------------------------------------------

    pub fn backslash(self: *const Self) bool {
        return !self.session.mode.no_backslash_escapes;
    }

    /// The decoded text of a string token, in `temp`.
    pub fn stringAt(self: *Self, index: usize) Error![]const u8 {
        return lexer.decode(self.text(index), self.backslash(), &self.temp) catch return self.fail(error.ProgramLimitExceeded, "a string literal is too long", .{});
    }

    // ---- names and scopes -----------------------------------------------

    pub const Found = struct {
        relation: u16,
        column: u16,
        frame: u16,
        ty: Ty,
        not_null: bool,
        ambiguous: bool,
        /// The column's real name.
        name: Name,
    };

    pub fn relationColumn(self: *Self, relation: *const Relation, index: usize, out: *model.Column) void {
        if (relation.table == Relation.derived) {
            const column = &self.columns[relation.first + index];
            out.* = .{ .name = column.name[0..column.len], .ty = column.ty };
        } else self.catalog.column(self.catalog.ptr, relation.table, index, out);
        if (relation.outer) out.not_null = false;
    }

    pub fn relationColumns(self: *Self, relation: *const Relation) usize {
        return if (relation.table == Relation.derived) relation.count else self.catalog.columns(self.catalog.ptr, relation.table);
    }

    fn frameRelations(self: *Self, index: u16) []Relation {
        // The innermost frame's end is the pool's; an outer frame's are
        // those before the next frame's first.
        const first: usize = self.frames[index].relations;
        var end = self.relation_count;
        for (self.frames[index + 1 .. self.frame_count]) |*later| end = @min(end, @max(@as(usize, later.relations), first));
        return self.relations[first..end];
    }

    /// Finds a column by (table,) name, from the innermost frame outward.
    pub fn resolve(self: *Self, qualifier: ?[]const u8, name: []const u8) ?Found {
        var at = self.frame;
        while (at != no_relation) : (at = self.frames[at].parent) {
            var found: ?Found = null;
            for (self.frameRelations(at), 0..) |*relation, position| {
                if (qualifier) |wanted| if (!std.ascii.eqlIgnoreCase(relation.text(), wanted)) continue;
                for (0..self.relationColumns(relation)) |index| {
                    var column: model.Column = .{};
                    self.relationColumn(relation, index, &column);
                    if (!std.ascii.eqlIgnoreCase(column.name, name)) continue;
                    if (found) |*first| {
                        first.ambiguous = true;
                        break;
                    }
                    var out: Found = .{
                        .relation = @intCast(self.frames[at].relations + position),
                        .column = @intCast(index),
                        .frame = at,
                        .ty = column.ty,
                        .not_null = column.not_null,
                        .ambiguous = false,
                        .name = .{},
                    };
                    out.name.len = @min(column.name.len, out.name.bytes.len);
                    @memcpy(out.name.bytes[0..out.name.len], column.name[0..out.name.len]);
                    found = out;
                    break;
                }
            }
            if (found != null) return found;
        }
        return null;
    }

    pub fn addRelation(self: *Self, name: []const u8) Error!*Relation {
        if (self.relation_count == self.relations.len) return self.fail(error.ProgramLimitExceeded, "too many tables in one statement (maximum {d})", .{relation_capacity});
        const relation = &self.relations[self.relation_count];
        relation.* = .{};
        const len = @min(name.len, relation.name.len);
        @memcpy(relation.name[0..len], name[0..len]);
        relation.len = @intCast(len);
        self.relation_count += 1;
        return relation;
    }

    pub fn addColumn(self: *Self, name: []const u8, ty: Ty) Error!void {
        if (self.column_count == self.columns.len) return self.fail(error.ProgramLimitExceeded, "too many subquery columns in one statement (maximum {d})", .{column_capacity});
        const column = &self.columns[self.column_count];
        column.* = .{ .ty = ty };
        const len = @min(name.len, column.name.len);
        @memcpy(column.name[0..len], name[0..len]);
        column.len = @intCast(len);
        self.column_count += 1;
    }

    pub fn openFrame(self: *Self) Error!u16 {
        if (self.frame_count == self.frames.len) return self.fail(error.StatementTooComplex, "too many nested subqueries (maximum {d})", .{frame_capacity});
        const index: u16 = @intCast(self.frame_count);
        self.frames[index] = .{ .parent = self.frame, .relations = @intCast(self.relation_count), .items = @intCast(self.item_count) };
        self.frame_count += 1;
        self.frame = index;
        return index;
    }

    pub fn currentFrame(self: *Self) ?*Frame {
        return if (self.frame == no_relation) null else &self.frames[self.frame];
    }

    pub fn closeFrame(self: *Self, index: u16) void {
        self.relation_count = self.frames[index].relations;
        self.item_count = self.frames[index].items;
        self.frame = self.frames[index].parent;
        self.frame_count = index;
    }

    /// The schema a MySQL database is: `ramsql` is `public`.
    pub fn schemaOf(self: *const Self, database: []const u8) []const u8 {
        const name = if (database.len == 0) self.session.databaseName() else database;
        if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "ramsql")) return "public";
        return name;
    }

    /// `db.table` or `table` at the current token.
    pub const TableName = struct {
        database: Name = .{},
        name: Name = .{},
        /// Catalog slot, when it exists.
        slot: ?u32 = null,
        /// A temporary table of the session.
        temporary: bool = false,
    };

    pub fn takeTable(self: *Self, out: *TableName) Error!void {
        try self.takeName(&out.name);
        out.database.len = 0;
        if (self.isSymbol(.dot)) {
            self.at += 1;
            out.database = out.name;
            try self.takeName(&out.name);
        }
        out.temporary = false;
        // A temporary table hides the permanent one.
        if (out.database.len == 0) if (self.catalog.find(self.catalog.ptr, "", out.name.slice())) |slot| {
            out.slot = slot;
            out.temporary = true;
            return;
        };
        out.slot = self.catalog.find(self.catalog.ptr, self.schemaOf(out.database.slice()), out.name.slice());
    }

    pub fn putTable(self: *Self, table: *const TableName) Error!void {
        // (the catalog's spelling of a name that exists)
        const name = if (table.slot) |slot| self.catalog.table_name(self.catalog.ptr, slot) else table.name.slice();
        try self.putQualified(if (table.temporary) "pg_temp" else self.schemaOf(table.database.slice()), name);
    }

    /// The name of a table that is being made.
    pub fn putNew(self: *Self, table: *const TableName) Error!void {
        if (table.temporary) return self.putName(table.name.slice());
        try self.putTable(table);
    }

    pub fn putQualified(self: *Self, schema: []const u8, name: []const u8) Error!void {
        try self.putName(schema);
        try self.put(".");
        try self.putName(name);
    }

    pub fn noTable(self: *Self, table: *const TableName) Error {
        const database = if (table.database.len == 0) (if (self.session.database_len == 0) "ramsql" else self.session.databaseName()) else table.database.slice();
        return self.fail(error.TableNotFound, "Table '{s}.{s}' doesn't exist", .{ database, table.name.slice() });
    }

    // ---- conversions ----------------------------------------------------

    /// What an operand is converted to.
    pub const Target = enum {
        raw,
        /// Any numeric type.
        number,
        numeric,
        float,
        integer,
        text,
        /// Text, or bytes that stay bytes.
        string,
        /// Case-folded text.
        folded,
        boolean,
        date,
        datetime,
        timestamp,
        time,
        json,
        binary,
        label,
    };

    /// Converts the last expression.
    pub fn convert(self: *Self, expr: Expr, target: Target) Error!void {
        _ = try self.convertRange(expr, self.len, target);
    }

    /// Converts out[expr.start..end]; returns its new end.
    pub fn convertRange(self: *Self, expr: Expr, end: usize, target: Target) Error!usize {
        const start = expr.start;
        const class = expr.ty.class;
        switch (target) {
            .raw => return if (class == .boolean) try self.wrap(start, end, "(", ")::int") else end,
            .number, .numeric, .float, .integer => {
                if (expr.literal == .string) return self.numberLiteral(expr, end, target);
                const suffix: []const u8 = switch (target) {
                    .numeric => ")::numeric",
                    .float => ")::float8",
                    .integer => ")::bigint",
                    else => ")",
                };
                switch (class) {
                    .integer => return if (target == .number or target == .integer) end else self.wrap(start, end, "(", suffix),
                    .decimal => return if (target == .number or target == .numeric) end else self.wrap(start, end, "(", suffix),
                    .float => return if (target == .number or target == .float) end else self.wrap(start, end, "(", suffix),
                    .boolean => return self.wrap(start, end, "((", if (target == .number) ")::int)" else switch (target) {
                        .numeric => ")::int)::numeric",
                        .float => ")::int)::float8",
                        else => ")::int)::bigint",
                    }),
                    .null_value, .unknown => return if (target == .number) end else self.wrap(start, end, "(", suffix),
                    .param => return if (target == .number) end else self.wrap(start, end, "(", suffix),
                    .date => return self.wrap(start, end, "to_char(", if (target == .float) ", 'YYYYMMDD')::float8" else if (target == .integer) ", 'YYYYMMDD')::bigint" else ", 'YYYYMMDD')::numeric"),
                    .datetime, .timestamp => return self.wrap(start, end, "to_char(", if (target == .float) ", 'YYYYMMDDHH24MISS')::float8" else if (target == .integer) ", 'YYYYMMDDHH24MISS')::bigint" else ", 'YYYYMMDDHH24MISS')::numeric"),
                    .time => return self.wrap(start, end, "to_char(", if (target == .float) ", 'HH24MISS')::float8" else if (target == .integer) ", 'HH24MISS')::bigint" else ", 'HH24MISS')::numeric"),
                    .enumeration => {
                        const next = try self.enumIndex(expr, end);
                        return if (target == .number or target == .integer) next else self.wrap(start, next, "(", suffix);
                    },
                    .binary => if (self.bytesNumber(expr)) |number| {
                        // 0x10 is 16 where a number is wanted.
                        const from = self.len;
                        try self.print("({d}{s}", .{ number, suffix });
                        return self.moveInto(start, end, from);
                    } else return self.convertRange(.{ .start = start, .ty = .{ .class = .string } }, try self.convertRange(expr, end, .text), target),
                    .string, .set, .json => {
                        const closed = try self.convertRange(expr, end, .text);
                        if (self.stored) return self.wrap(start, closed, "(", if (target == .number) ")::numeric" else suffix);
                        return self.wrap(start, closed, "(mysql_num(", if (target == .number or target == .float) "))" else if (target == .integer) "))::bigint" else "))::numeric");
                    },
                    .row => return self.unsupported("row used as a number"),
                }
            },
            .text, .folded => {
                if (target == .folded and expr.literal == .string) {
                    const value = try self.stringAt(expr.token);
                    var plain = true;
                    for (value) |byte| plain = plain and byte < 0x80;
                    if (plain) {
                        const from = self.len;
                        const folded = self.temp[0..value.len];
                        for (folded) |*byte| byte.* = std.ascii.toLower(byte.*);
                        try self.putString(folded);
                        return self.moveInto(start, end, from);
                    }
                }
                const next = switch (class) {
                    .string => end,
                    .boolean => try self.wrap(start, end, "((", ")::int)::text"),
                    .timestamp => try self.fixedText(start, try self.wrap(start, end, "((", ")::timestamp)::text"), expr.ty.scale),
                    .datetime, .time => try self.fixedText(start, try self.wrap(start, end, "(", ")::text"), expr.ty.scale),
                    .json => try self.wrap(start, end, "((", ")::text)"),
                    .binary => if (self.stored) try self.wrap(start, end, "convert_from(", ", 'UTF8')") else try self.wrap(start, end, "mysql_bin_text(", ")"),
                    .row => return self.unsupported("row used as a string"),
                    else => if (expr.literal == .string) end else try self.wrap(start, end, "(", ")::text"),
                };
                return if (target == .folded) self.wrap(start, next, "lower(", ")") else next;
            },
            .string => return if (class == .binary) end else self.convertRange(expr, end, .text),
            .boolean => switch (class) {
                .boolean => return end,
                .integer, .decimal, .float => return self.wrap(start, end, "(", " <> 0)"),
                .null_value => return self.wrap(start, end, "(", ")::boolean"),
                .param => {
                    if (self.stored) return self.unsupported("parameter here");
                    return self.wrap(start, end, "(mysql_num((", ")::text) <> 0)");
                },
                .unknown => return self.wrap(start, end, "(", ")::boolean"),
                .date, .datetime, .timestamp => return self.wrap(start, end, "(", " > '-infinity')"),
                else => {
                    const next = try self.convertRange(expr, end, .number);
                    return self.wrap(start, next, "(", " <> 0)");
                },
            },
            .date, .datetime, .timestamp, .time => return self.convertTemporal(expr, end, target),
            .json => {
                if (class == .json) return end;
                if (expr.literal == .boolean) return self.replace(start, end, if (self.wordAt(expr.token, "TRUE")) "'true'::jsonb" else "'false'::jsonb");
                if (class == .null_value) return self.wrap(start, end, "(", ")::jsonb");
                if (class == .param or class == .string or class == .unknown or class.temporal() or class == .time or class == .enumeration or class == .set or class == .timestamp or class == .binary) {
                    const next = try self.convertRange(.{ .start = start, .ty = expr.ty }, end, .text);
                    return self.wrap(start, next, "to_jsonb((", ")::text)");
                }
                return self.wrap(start, end, "to_jsonb(", ")");
            },
            .binary => {
                if (class == .binary or class == .param or class == .null_value) return end;
                if (expr.literal == .string) {
                    const value = try self.stringAt(expr.token);
                    const from = self.len;
                    try self.putBytes(value);
                    return self.moveInto(start, end, from);
                }
                const next = try self.convertRange(expr, end, .text);
                return self.wrap(start, next, "convert_to(", ", 'UTF8')");
            },
            .label => return end,
        }
    }

    /// The text of a time in out[start..end] with all its `scale`
    /// fractional digits (the engine's own drops the zeros at the end).
    fn fixedText(self: *Self, start: usize, end: usize, scale: i8) Error!usize {
        if (scale <= 0 or self.stored) return end;
        const suffixes = [_][]const u8{ ", 1)", ", 2)", ", 3)", ", 4)", ", 5)", ", 6)" };
        return self.wrap(start, end, "mysql_temporal_text(", suffixes[@intCast(@min(scale, 6) - 1)]);
    }

    /// Converts a function's date or time argument. A string that is none
    /// is NULL with a warning; a strict statement that stores rows fails.
    pub fn convertArgument(self: *Self, expr: Expr, end: usize, target: Target) Error!usize {
        if (expr.literal != .string or self.stored) return self.convertRange(expr, end, target);
        const value = try self.stringAt(expr.token);
        const known = if (target == .time) dates.parseTime(value) != null else dates.parse(value) != null;
        if (known) return self.convertRange(expr, end, target);
        try self.badMoment(value, target == .time);
        return self.replace(expr.start, end, switch (target) {
            .date => "(NULL::date)",
            .timestamp => "(NULL::timestamptz)",
            .time => "(NULL::time)",
            else => "(NULL::timestamp)",
        });
    }

    /// Warns of a string argument that is no date (nor, when `hours`, a
    /// time); the function itself makes it NULL.
    pub fn checkMoment(self: *Self, expr: Expr, hours: bool) Error!void {
        if (expr.literal != .string or self.stored) return;
        const value = try self.stringAt(expr.token);
        if (dates.parse(value) != null or (hours and dates.parseTime(value) != null)) return;
        try self.badMoment(value, hours);
    }

    fn badMoment(self: *Self, value: []const u8, hours: bool) Error!void {
        const shown = value[0..@min(value.len, 64)];
        const what: []const u8 = if (hours) "Truncated incorrect time" else "Incorrect datetime";
        if (self.writes and self.session.mode.strict) return self.fail(error.InvalidDatetimeFormat, "{s} value: '{s}'", .{ what, shown });
        var buffer: [128]u8 = undefined;
        const told = std.fmt.bufPrint(&buffer, "{s} value: '{s}'", .{ what, shown }) catch return;
        self.session.warnOnce(1292, told);
    }

    /// Whether a value is a day without a time: a DATE, or a literal that
    /// is written as one.
    pub fn dateOnly(self: *Self, expr: Expr) Error!bool {
        if (expr.ty.class == .date) return true;
        if (expr.literal != .string) return false;
        const parsed = dates.parse(try self.stringAt(expr.token)) orelse return false;
        return !parsed.has_time;
    }

    /// DATE_ADD of a string is a string to the client (MySQL's result type).
    pub fn movedText(ty: Ty) bool {
        return ty.class == .string or ty.shown_text;
    }

    /// Fractional digits of a date or time (-1: not known).
    pub fn secondsScale(ty: Ty) i8 {
        return switch (ty.class) {
            .date => 0,
            .datetime, .timestamp, .time => ty.scale,
            else => -1,
        };
    }

    pub fn widerScale(a: i8, b: i8) i8 {
        return if (a < 0 or b < 0) -1 else @max(a, b);
    }

    /// The number a hexadecimal or bit literal is.
    pub fn bytesNumber(self: *Self, expr: Expr) ?u64 {
        const found = self.tokens[expr.token];
        if (found.kind != .hex and found.kind != .bits) return null;
        var bytes: [64]u8 = undefined;
        const value = lexer.decodeBytes(found, self.source, &bytes) catch return null;
        if (value.len > 8) return null;
        var number: u64 = 0;
        for (value) |byte| number = (number << 8) | byte;
        return number;
    }

    /// Moves the text made after `from` over out[start..end].
    pub fn moveInto(self: *Self, start: usize, end: usize, from: usize) Error!usize {
        const made = self.len - from;
        if (made > self.temp.len) return self.fail(error.ProgramLimitExceeded, "an expression is too long", .{});
        @memcpy(self.temp[0..made], self.out[from..self.len]);
        self.len = from;
        return self.replace(start, end, self.temp[0..made]);
    }

    fn numberLiteral(self: *Self, expr: Expr, end: usize, target: Target) Error!usize {
        const value = std.mem.trim(u8, try self.stringAt(expr.token), " \t\r\n");
        const keep = functions.prefixEnd(value);
        const from = self.len;
        const negative = keep != 0 and value[0] == '-';
        if (negative) try self.put("(");
        try self.put(if (keep == 0) "0" else if (value[0] == '+') value[1..keep] else value[0..keep]);
        if (negative) try self.put(")");
        switch (target) {
            .numeric => try self.put("::numeric"),
            .float => try self.put("::float8"),
            .integer => try self.put("::numeric::bigint"),
            else => {},
        }
        return self.moveInto(expr.start, end, from);
    }

    /// A date or time literal as a typed PostgreSQL literal.
    fn temporalLiteral(self: *Self, expr: Expr, end: usize, target: Target) Error!usize {
        const value = try self.stringAt(expr.token);
        const from = self.len;
        var buffer: [48]u8 = undefined;
        var writer: dates.Writer = .{ .buffer = &buffer };
        if (target == .time) {
            const micros = dates.parseTime(value) orelse return self.fail(error.InvalidDatetimeFormat, "Incorrect TIME value: '{s}'", .{value[0..@min(value.len, 64)]});
            if (micros < 0 or micros >= 86400000000) return self.unsupported("TIME value outside 00:00:00 to 23:59:59.999999");
            dates.writeTime(&writer, micros);
            try self.print("TIME '{s}'", .{writer.slice()});
        } else {
            const parsed = dates.parse(value) orelse {
                const name = if (target == .date) "DATE" else "DATETIME";
                return self.fail(error.InvalidDatetimeFormat, "Incorrect {s} value: '{s}'", .{ name, value[0..@min(value.len, 64)] });
            };
            if (target == .date and !parsed.zero()) dates.writeDate(&writer, &parsed) else dates.writeDateTime(&writer, &parsed);
            if (parsed.offset) |minutes| {
                // An offset names an instant, shown in the session's zone.
                const size: u64 = @abs(minutes);
                try self.print("(TIMESTAMPTZ '{s}{s}{d:0>2}:{d:0>2}')", .{ writer.slice(), if (minutes < 0) "-" else "+", size / 60, size % 60 });
                if (target != .timestamp) try self.put(if (target == .date) "::date" else "::timestamp");
            } else {
                try self.put(switch (target) {
                    .date => "DATE '",
                    .timestamp => "TIMESTAMPTZ '",
                    else => "TIMESTAMP '",
                });
                try self.put(writer.slice());
                try self.put("'");
            }
        }
        return self.moveInto(expr.start, end, from);
    }

    fn convertTemporal(self: *Self, expr: Expr, end: usize, target: Target) Error!usize {
        const start = expr.start;
        if (expr.literal == .string) return self.temporalLiteral(expr, end, target);
        const cast: []const u8 = switch (target) {
            .date => ")::date",
            .datetime => ")::timestamp",
            .timestamp => ")::timestamptz",
            else => ")::time",
        };
        switch (expr.ty.class) {
            .date => {
                if (target == .date) return end;
                return self.wrap(start, end, if (target == .time) "((" else "(", if (target == .time) ")::timestamp)::time" else cast);
            },
            .datetime => return if (target == .datetime) end else self.wrap(start, end, "(", cast),
            .timestamp => return if (target == .timestamp) end else self.wrap(start, end, "(", cast),
            .time => {
                if (target == .time) return end;
                return self.wrap(start, end, "((statement_timestamp()::date + ", if (target == .date) "))::date" else if (target == .timestamp) "))::timestamptz" else "))");
            },
            .null_value, .param, .unknown => return self.wrap(start, end, "(", cast),
            else => {
                const next = try self.convertRange(expr, end, .text);
                if (self.stored) return self.wrap(start, next, "(", cast);
                return switch (target) {
                    .date => self.wrap(start, next, "mysql_date(", ")"),
                    .datetime => self.wrap(start, next, "mysql_datetime(", ")"),
                    .timestamp => self.wrap(start, next, "(mysql_datetime(", "))::timestamptz"),
                    else => self.wrap(start, next, "mysql_time(", ")"),
                };
            },
        }
    }

    /// The labels of an ENUM or SET type, one after the other.
    pub fn labelsOf(self: *Self, domain: u32) functions.Labels {
        return .{ .text = self.catalog.labels(self.catalog.ptr, domain) };
    }

    /// An ENUM value's position among its labels (its number).
    fn enumIndex(self: *Self, expr: Expr, end: usize) Error!usize {
        if (self.stored) return self.unsupported("ENUM number here");
        const from = self.len;
        try self.put(", '");
        var labels = self.labelsOf(expr.ty.domain);
        var count: usize = 0;
        while (labels.next()) |label| : (count += 1) {
            if (count != 0) try self.put("\x01");
            try self.put(label);
        }
        try self.put("')");
        const made = self.len - from;
        if (made > self.temp.len) return self.fail(error.ProgramLimitExceeded, "an ENUM has too many labels", .{});
        @memcpy(self.temp[0..made], self.out[from..self.len]);
        self.len = from;
        return self.wrap(expr.start, end, "mysql_enum_index(", self.temp[0..made]);
    }

    /// Replaces a string literal with the label it names whatever its
    /// case; unknown labels stay as written (they equal nothing).
    pub fn labelLiteral(self: *Self, domain: u32, expr: Expr, end: usize) Error!usize {
        const value = try self.stringAt(expr.token);
        var labels = self.labelsOf(domain);
        while (labels.next()) |label| {
            // (labels keep doubled quotes; one without any compares as is)
            if (!std.ascii.eqlIgnoreCase(label, value)) continue;
            const from = self.len;
            try self.put("'");
            try self.put(label);
            try self.put("'");
            return self.moveInto(expr.start, end, from);
        }
        return end;
    }

    /// The label an ENUM number names.
    fn labelNumber(self: *Self, domain: u32, position: usize) ?[]const u8 {
        var labels = self.labelsOf(domain);
        var count: usize = 1;
        while (labels.next()) |label| : (count += 1) if (count == position) return label;
        return null;
    }

    // ---- comparisons ----------------------------------------------------

    /// How a pair of operands compares.
    pub fn pairTarget(self: *Self, left: Expr, right: Expr) Error!Target {
        const a = left.ty.class;
        const b = right.ty.class;
        if (a == .row or b == .row) return .raw;
        if (a == .null_value or b == .null_value) return .raw;
        if (a == .unknown or b == .unknown) return if (a == .param or b == .param) .raw else if (a.textual() or b.textual()) .text else .raw;
        if (a == .param and b == .param) return .folded;
        if (a == .json or b == .json) return .json;
        if (a == .enumeration or b == .enumeration) {
            const other = if (a == .enumeration) right else left;
            if (other.literal == .string) return .label;
            if (other.ty.class.number() or other.ty.class == .boolean) return .number;
            return .folded;
        }
        for ([_][2]Expr{ .{ left, right }, .{ right, left } }) |pair| {
            const one = pair[0].ty.class;
            const other = pair[1];
            switch (one) {
                .timestamp => return .timestamp,
                .datetime => return if (other.ty.class == .timestamp) .timestamp else .datetime,
                .date => {
                    if (other.ty.class == .timestamp or other.ty.class == .datetime or other.ty.class == .time) continue;
                    if (other.literal == .string) {
                        const value = try self.stringAt(other.token);
                        const parsed = dates.parse(value) orelse return .date;
                        return if (parsed.has_time and dates.daySeconds(&parsed) + parsed.micro != 0) .datetime else .date;
                    }
                    return if (other.ty.class == .string) .datetime else .date;
                },
                .time => if (!other.ty.class.temporal()) return .time,
                .binary => if (!other.ty.class.number()) return .binary,
                else => {},
            }
        }
        if (a.number() or b.number() or a == .boolean or b == .boolean) return .number;
        // Strings: a binary collation wins over a case-insensitive one.
        if (left.ty.collation == .binary or right.ty.collation == .binary) return .text;
        return .folded;
    }

    /// Converts one operand of a comparison. Dates are left as they are
    /// where PostgreSQL compares the pair itself (index use).
    pub fn operand(self: *Self, expr: Expr, end: usize, target: Target, other: Expr) Error!usize {
        switch (target) {
            .raw => return if (expr.ty.class == .boolean) try self.convertRange(expr, end, .number) else end,
            .label => {
                if (expr.literal == .string) return self.labelLiteral(other.ty.domain, expr, end);
                return end;
            },
            .date, .datetime, .timestamp => if (expr.ty.class.temporal() or expr.ty.class == .param) return end,
            .time => if (expr.ty.class == .param) return end,
            .number => if (expr.ty.class == .param) return end,
            .folded => if (expr.ty.class == .param) return self.wrap(expr.start, end, "lower((", ")::text)"),
            .text => if (expr.ty.class == .param) return end,
            else => {},
        }
        return self.convertRange(expr, end, target);
    }

    /// Remembers what WHERE and ON equate, for GROUP BY's dependencies.
    fn noteEquality(self: *Self, left: Expr, right: Expr) void {
        const frame = self.currentFrame() orelse return;
        if (frame.phase != .source or frame.equality_count == frame.equalities.len) return;
        const one = if (left.relation != no_relation) left else right;
        const other = if (left.relation != no_relation) right else left;
        if (one.relation == no_relation) return;
        if (other.relation == no_relation and other.literal == .none and other.ty.class != .param) return;
        frame.equalities[frame.equality_count] = .{ .relation = one.relation, .column = one.column, .other = other.relation, .other_column = other.column };
        frame.equality_count += 1;
    }

    fn groupedBy(frame: *const Frame, relation: u16, column: u16) bool {
        for (frame.keys[0..frame.key_count]) |*key| if (key.relation == relation and key.column == column) return true;
        return false;
    }

    /// Whether the GROUP BY keys decide `wanted`'s row: its primary key is
    /// among them, or equated with columns they decide.
    fn dependent(self: *Self, frame: *const Frame, wanted: u16) bool {
        var known: [relation_capacity]bool = @splat(false);
        const first = frame.relations;
        const count = self.relation_count - first;
        var changed = true;
        while (changed and !known[wanted]) {
            changed = false;
            for (self.relations[first..][0..count], first..) |*relation, position| {
                if (known[position] or relation.table == Relation.derived) continue;
                const at: u16 = @intCast(position);
                var keys: usize = 0;
                var decided: usize = 0;
                for (0..self.relationColumns(relation)) |index| {
                    var column: model.Column = .{};
                    self.relationColumn(relation, index, &column);
                    if (!column.primary) continue;
                    keys += 1;
                    var found = groupedBy(frame, at, @intCast(index));
                    for (frame.equalities[0..frame.equality_count]) |*pair| {
                        if (pair.relation == at and pair.column == index) {
                            found = found or pair.other == no_relation or known[pair.other] or groupedBy(frame, pair.other, pair.other_column);
                        } else if (pair.other == at and pair.other_column == index) {
                            found = found or known[pair.relation] or groupedBy(frame, pair.relation, pair.column);
                        }
                    }
                    decided += @intFromBool(found);
                }
                if (keys == 0 or decided != keys) continue;
                known[position] = true;
                changed = true;
            }
        }
        return known[wanted];
    }

    /// `left operator right`, both already emitted in that order.
    pub fn compare(self: *Self, left: Expr, right: Expr, operator: []const u8) Error!Expr {
        const target = try self.pairTarget(left, right);
        if (operator[1] == '=') self.noteEquality(left, right);
        _ = try self.operand(right, self.len, target, left);
        const middle = try self.operand(left, right.start, target, right);
        try self.insertAt(middle, operator);
        try self.insertAt(left.start, "(");
        try self.put(")");
        return .{ .start = left.start, .ty = .{ .class = .boolean } };
    }

    // ---- expressions ----------------------------------------------------

    fn enter(self: *Self) Error!void {
        if (self.depth == depth_limit) return self.fail(error.StatementTooComplex, "expression nesting is too deep", .{});
        self.depth += 1;
    }

    /// expr: OR / || is the loosest (`:=` below it is read in primary).
    pub fn expression(self: *Self) Error!Expr {
        try self.enter();
        defer self.depth -= 1;
        var left = try self.exclusiveOr();
        while (self.isWord("OR") or (self.isSymbol(.pipe_pipe) and !self.session.mode.pipes_as_concat)) {
            self.at += 1;
            const right = try self.exclusiveOr();
            left = try self.logical(left, right, " OR ");
        }
        return left;
    }

    fn logical(self: *Self, left: Expr, right: Expr, operator: []const u8) Error!Expr {
        try self.convert(right, .boolean);
        const middle = try self.convertRange(left, right.start, .boolean);
        try self.insertAt(middle, operator);
        try self.insertAt(left.start, "(");
        try self.put(")");
        return .{ .start = left.start, .ty = .{ .class = .boolean } };
    }

    fn exclusiveOr(self: *Self) Error!Expr {
        var left = try self.conjunction();
        while (self.takeWord("XOR")) {
            const right = try self.conjunction();
            left = try self.logical(left, right, " <> ");
        }
        return left;
    }

    fn conjunction(self: *Self) Error!Expr {
        var left = try self.negation();
        while (self.isWord("AND") or self.isSymbol(.and_and)) {
            self.at += 1;
            const right = try self.negation();
            left = try self.logical(left, right, " AND ");
        }
        return left;
    }

    fn negation(self: *Self) Error!Expr {
        if (!self.takeWord("NOT")) return self.predicate();
        try self.enter();
        defer self.depth -= 1;
        const inner = try self.negation();
        try self.convert(inner, .boolean);
        try self.insertAt(inner.start, "(NOT ");
        try self.put(")");
        return .{ .start = inner.start, .ty = .{ .class = .boolean } };
    }

    fn comparisonOperator(self: *Self) ?[]const u8 {
        if (self.token().kind != .symbol) return null;
        return switch (self.token().symbol) {
            .eq => " = ",
            .null_eq => " IS NOT DISTINCT FROM ",
            .ne => " <> ",
            .lt => " < ",
            .le => " <= ",
            .gt => " > ",
            .ge => " >= ",
            else => null,
        };
    }

    fn predicate(self: *Self) Error!Expr {
        var left = try self.bitOr();
        while (true) {
            if (self.comparisonOperator()) |operator| {
                self.at += 1;
                if (self.isWord("ALL") or self.isWord("ANY") or self.isWord("SOME")) {
                    const all = self.isWord("ALL");
                    self.at += 1;
                    left = try self.quantified(left, operator, all);
                    continue;
                }
                const right = try self.bitOr();
                left = try self.compare(left, right, operator);
                continue;
            }
            const negated = self.isWord("NOT") and (self.wordAt(self.at + 1, "LIKE") or self.wordAt(self.at + 1, "IN") or self.wordAt(self.at + 1, "BETWEEN") or
                self.wordAt(self.at + 1, "REGEXP") or self.wordAt(self.at + 1, "RLIKE"));
            const word = self.at + @intFromBool(negated);
            if (self.wordAt(word, "IS")) {
                self.at += 1;
                const not = self.takeWord("NOT");
                if (self.takeWord("NULL")) {
                    try self.insertAt(left.start, "(");
                    try self.put(if (not) " IS NOT NULL)" else " IS NULL)");
                } else {
                    const which = self.token();
                    const value = which.text(self.source);
                    if (!self.isWord("TRUE") and !self.isWord("FALSE") and !self.isWord("UNKNOWN")) return self.syntax();
                    self.at += 1;
                    try self.convert(left, .boolean);
                    try self.insertAt(left.start, "(");
                    try self.put(if (not) " IS NOT " else " IS ");
                    try self.put(value);
                    try self.put(")");
                }
                left = .{ .start = left.start, .ty = .{ .class = .boolean } };
            } else if (self.wordAt(word, "LIKE")) {
                self.at = word + 1;
                left = try self.like(left, negated);
            } else if (self.wordAt(word, "REGEXP") or self.wordAt(word, "RLIKE")) {
                self.at = word + 1;
                const right = try self.bitOr();
                const sensitive = left.ty.collation == .binary or right.ty.collation == .binary or left.ty.class == .binary;
                try self.convert(right, .text);
                const middle = try self.convertRange(left, right.start, .text);
                try self.insertAt(middle, if (sensitive) (if (negated) " !~ " else " ~ ") else (if (negated) " !~* " else " ~* "));
                try self.insertAt(left.start, "(");
                try self.put(")");
                left = .{ .start = left.start, .ty = .{ .class = .boolean } };
            } else if (self.wordAt(word, "BETWEEN")) {
                self.at = word + 1;
                left = try self.between(left, negated);
            } else if (self.wordAt(word, "IN")) {
                self.at = word + 1;
                left = try self.inList(left, negated);
            } else if (self.isWord("MEMBER")) {
                self.at += 1;
                try self.expectWord("OF");
                try self.expectSymbol(.lparen);
                const right = try self.expression();
                try self.expectSymbol(.rparen);
                try self.jsonDocument(right);
                const middle = try self.convertRange(left, right.start, .json);
                try self.insertAt(middle, " <@ ");
                try self.insertAt(left.start, "(");
                try self.put(")");
                left = .{ .start = left.start, .ty = .{ .class = .boolean } };
            } else return left;
        }
    }

    fn like(self: *Self, left: Expr, negated: bool) Error!Expr {
        const right = try self.bitOr();
        const target: Target = if (left.ty.collation == .binary or right.ty.collation == .binary or left.ty.class == .binary) .text else .folded;
        if (right.ty.class == .param) {
            _ = try self.wrap(right.start, self.len, if (target == .folded) "lower((" else "((", ")::text)");
        } else try self.convert(right, target);
        if (self.takeWord("ESCAPE")) {
            if (self.token().kind != .string) return self.syntax();
            const value = try self.stringAt(self.at);
            self.at += 1;
            try self.put(" ESCAPE ");
            // `temp` holds the value; putString writes to `out`.
            try self.putString(value);
        }
        const middle = try self.convertRange(left, right.start, target);
        try self.insertAt(middle, if (negated) " NOT LIKE " else " LIKE ");
        try self.insertAt(left.start, "(");
        try self.put(")");
        return .{ .start = left.start, .ty = .{ .class = .boolean } };
    }

    fn between(self: *Self, left: Expr, negated: bool) Error!Expr {
        const low = try self.bitOr();
        try self.expectWord("AND");
        const high = try self.bitOr();
        var target = try self.pairTarget(left, low);
        const second = try self.pairTarget(left, high);
        // A date between a day and an instant compares as an instant.
        if (second != target and target != .number) target = second;
        _ = try self.operand(high, self.len, target, left);
        const low_end = try self.operand(low, high.start, target, left);
        try self.insertAt(low_end, " AND ");
        const middle = try self.operand(left, low.start, target, low);
        try self.insertAt(middle, if (negated) " NOT BETWEEN " else " BETWEEN ");
        try self.insertAt(left.start, "(");
        try self.put(")");
        return .{ .start = left.start, .ty = .{ .class = .boolean } };
    }

    fn inList(self: *Self, left: Expr, negated: bool) Error!Expr {
        if (!self.isSymbol(.lparen)) return self.syntax();
        const middle = self.len;
        var target: Target = .raw;
        if (self.queryAt(self.at + 1)) {
            const first = self.column_count;
            try self.put("(");
            self.at += 1;
            try self.query(false);
            try self.expectSymbol(.rparen);
            try self.put(")");
            if (self.column_count == first + 1 and left.ty.class != .row) {
                const inner: Expr = .{ .start = middle, .ty = self.columns[first].ty };
                target = try self.pairTarget(left, inner);
                if (target == .label) target = .folded;
                const from = self.len;
                try self.put("\"$1\"");
                const converted: Expr = .{ .start = from, .ty = inner.ty };
                const end = try self.operand(converted, self.len, target, left);
                if (end - from > 4) {
                    try self.insertAt(from, "SELECT ");
                    try self.put(" FROM ");
                    const made = self.len - from;
                    @memcpy(self.temp[0..made], self.out[from..self.len]);
                    self.len = from;
                    try self.insertAt(middle, self.temp[0..made]);
                    try self.insertAt(middle, "(");
                    try self.put(" AS \"$in\"(\"$1\"))");
                } else self.len = from;
            }
            self.column_count = first;
        } else {
            self.at += 1;
            try self.put("(");
            var count: usize = 0;
            var witness: Expr = .{};
            while (true) : (count += 1) {
                if (count != 0) try self.put(", ");
                const item = try self.expression();
                if (count == 0) {
                    target = try self.pairTarget(left, item);
                    witness = item;
                }
                // A string column among numbers compares as numbers; a
                // list that mixes both keeps its first element's rule.
                _ = try self.operand(item, self.len, target, left);
                if (!self.takeSymbol(.comma)) break;
            }
            try self.expectSymbol(.rparen);
            try self.put(")");
            const end = try self.operand(left, middle, target, witness);
            try self.insertAt(end, if (negated) " NOT IN " else " IN ");
            try self.insertAt(left.start, "(");
            try self.put(")");
            return .{ .start = left.start, .ty = .{ .class = .boolean } };
        }
        const end = try self.operand(left, middle, target, .{});
        try self.insertAt(end, if (negated) " NOT IN " else " IN ");
        try self.insertAt(left.start, "(");
        try self.put(")");
        return .{ .start = left.start, .ty = .{ .class = .boolean } };
    }

    fn quantified(self: *Self, left: Expr, operator: []const u8, all: bool) Error!Expr {
        const middle = self.len;
        try self.put(if (all) "ALL (" else "ANY (");
        try self.expectSymbol(.lparen);
        const first = self.column_count;
        try self.query(false);
        self.column_count = first;
        try self.expectSymbol(.rparen);
        try self.put("))");
        try self.insertAt(middle, operator);
        try self.insertAt(left.start, "(");
        return .{ .start = left.start, .ty = .{ .class = .boolean } };
    }

    /// Whether a query expression starts at token `index`.
    pub fn queryAt(self: *const Self, index_in: usize) bool {
        var index = index_in;
        while (self.symbolAt(index, .lparen)) index += 1;
        return self.wordAt(index, "SELECT") or self.wordAt(index, "WITH") or (self.wordAt(index, "VALUES") and self.wordAt(index + 1, "ROW")) or
            (self.wordAt(index, "TABLE") and self.isName(index + 1) and index == index_in);
    }

    fn integers(self: *Self, left: Expr, right: Expr, operator: []const u8) Error!Expr {
        try self.convert(right, .integer);
        const middle = try self.convertRange(left, right.start, .integer);
        try self.insertAt(middle, operator);
        try self.insertAt(left.start, "(");
        try self.put(")");
        return .{ .start = left.start, .ty = .{ .class = .integer, .wide = true } };
    }

    pub fn bitOr(self: *Self) Error!Expr {
        var left = try self.bitAnd();
        while (self.takeSymbol(.pipe)) left = try self.integers(left, try self.bitAnd(), " | ");
        return left;
    }

    fn bitAnd(self: *Self) Error!Expr {
        var left = try self.shift();
        while (self.takeSymbol(.ampersand)) left = try self.integers(left, try self.shift(), " & ");
        return left;
    }

    fn shift(self: *Self) Error!Expr {
        var left = try self.additive();
        while (self.isSymbol(.shift_left) or self.isSymbol(.shift_right)) {
            const operator: []const u8 = if (self.isSymbol(.shift_left)) " << " else " >> ";
            self.at += 1;
            const right = try self.additive();
            _ = try self.wrap(right.start, try self.convertRange(right, self.len, .integer), "(", ")::int");
            const middle = try self.wrap(left.start, try self.convertRange(left, right.start, .integer), "(", ")::bigint");
            try self.insertAt(middle, operator);
            try self.insertAt(left.start, "(");
            try self.put(")");
            left = .{ .start = left.start, .ty = .{ .class = .integer, .wide = true } };
        }
        return left;
    }

    fn additive(self: *Self) Error!Expr {
        const first = self.at;
        var left = try self.multiplicative();
        while (self.isSymbol(.plus) or self.isSymbol(.minus)) {
            const plus = self.isSymbol(.plus);
            self.at += 1;
            if (self.isWord("INTERVAL")) {
                self.at += 1;
                left = try self.addInterval(left, plus);
                if (self.moved.first != 0) self.moved = .{ .outer = first, .first = first, .last = self.at, .call = false };
                continue;
            }
            const right = try self.multiplicative();
            left = try self.arithmetic(left, right, if (plus) " + " else " - ");
        }
        return left;
    }

    fn resultScale(left: Ty, right: Ty, product: bool) i8 {
        const a: i8 = if (left.class == .decimal) left.scale else 0;
        const b: i8 = if (right.class == .decimal) right.scale else 0;
        if (a < 0 or b < 0) return -1;
        return if (product) a +| b else @max(a, b);
    }

    fn arithmetic(self: *Self, left: Expr, right: Expr, operator: []const u8) Error!Expr {
        // A string is a double in arithmetic, whatever it looks like.
        try self.convert(right, if (right.literal == .string) .float else .number);
        var middle = try self.convertRange(left, right.start, if (left.literal == .string) .float else .number);
        const integer = (left.ty.class == .integer or left.ty.class == .boolean) and (right.ty.class == .integer or right.ty.class == .boolean);
        // MySQL computes in 64 bits whatever the columns' widths.
        if (integer and !left.ty.wide and !right.ty.wide) middle = try self.wrap(left.start, middle, "(", ")::bigint");
        try self.insertAt(middle, operator);
        try self.insertAt(left.start, "(");
        try self.put(")");
        const a = left.ty.class;
        const b = right.ty.class;
        const inexact = a == .float or b == .float or a == .string or b == .string or a == .json or b == .json;
        var ty: Ty = .{ .class = if (integer) .integer else if (inexact) .float else if (a == .param or b == .param or a == .unknown or b == .unknown or a == .null_value or b == .null_value) .unknown else .decimal, .wide = true };
        if ((a == .param and b == .integer) or (a == .integer and b == .param)) ty.class = .integer;
        if (ty.class == .decimal) ty.scale = resultScale(left.ty, right.ty, operator[1] == '*');
        return .{ .start = left.start, .ty = ty };
    }

    fn multiplicative(self: *Self) Error!Expr {
        var left = try self.bitXor();
        while (true) {
            if (self.takeSymbol(.star)) {
                left = try self.arithmetic(left, try self.bitXor(), " * ");
            } else if (self.takeSymbol(.slash)) {
                left = try self.divide(left, try self.bitXor());
            } else if (self.takeWord("DIV")) {
                const right = try self.bitXor();
                const whole = left.ty.class == .integer and right.ty.class == .integer;
                _ = try self.wrap(right.start, try self.convertRange(right, self.len, if (whole) .number else .numeric), "nullif(", ", 0)");
                const middle = try self.convertRange(left, right.start, if (whole) .number else .numeric);
                try self.insertAt(middle, " / ");
                try self.insertAt(left.start, if (whole) "(" else "trunc(");
                try self.put(")::bigint");
                left = .{ .start = left.start, .ty = .{ .class = .integer, .wide = true } };
            } else if (self.isSymbol(.percent) or self.isWord("MOD")) {
                self.at += 1;
                left = try self.modulo(left, try self.bitXor());
            } else return left;
        }
    }

    pub fn modulo(self: *Self, left: Expr, right: Expr) Error!Expr {
        const whole = left.ty.class == .integer and right.ty.class == .integer;
        _ = try self.wrap(right.start, try self.convertRange(right, self.len, if (whole) .number else .numeric), "nullif(", ", 0)");
        const middle = try self.convertRange(left, right.start, if (whole) .number else .numeric);
        try self.insertAt(middle, " % ");
        try self.insertAt(left.start, "(");
        try self.put(")");
        if (whole) return .{ .start = left.start, .ty = .{ .class = .integer, .wide = left.ty.wide or right.ty.wide } };
        return .{ .start = left.start, .ty = .{ .class = .decimal, .scale = resultScale(left.ty, right.ty, false) } };
    }

    /// `/`: exact division gives four more digits than its dividend
    /// (div_precision_increment); a zero divisor gives NULL.
    fn divide(self: *Self, left: Expr, right: Expr) Error!Expr {
        const inexact = left.ty.class == .float or right.ty.class == .float or left.ty.class == .string or right.ty.class == .string or left.ty.class == .json or right.ty.class == .json;
        const target: Target = if (inexact) .float else .numeric;
        _ = try self.wrap(right.start, try self.convertRange(right, self.len, target), "nullif(", ", 0)");
        const middle = try self.convertRange(left, right.start, target);
        try self.insertAt(middle, " / ");
        const scale: i8 = if (left.ty.class == .integer or left.ty.class == .boolean) 0 else if (left.ty.class == .decimal) left.ty.scale else -1;
        if (inexact or scale < 0) {
            try self.insertAt(left.start, "(");
            try self.put(")");
            return .{ .start = left.start, .ty = .{ .class = if (inexact) .float else .decimal } };
        }
        const places = @min(scale +| 4, 30);
        try self.insertAt(left.start, "round(");
        try self.print(", {d})", .{places});
        return .{ .start = left.start, .ty = .{ .class = .decimal, .scale = places } };
    }

    fn bitXor(self: *Self) Error!Expr {
        var left = try self.unary();
        while (self.takeSymbol(.caret)) left = try self.integers(left, try self.unary(), " # ");
        return left;
    }

    fn unary(self: *Self) Error!Expr {
        const found = self.token();
        if (found.kind == .symbol) switch (found.symbol) {
            .minus => {
                self.at += 1;
                try self.enter();
                defer self.depth -= 1;
                const inner = try self.unary();
                try self.convert(inner, .number);
                try self.insertAt(inner.start, "(- ");
                try self.put(")");
                const class: Class = if (inner.ty.class.number()) inner.ty.class else if (inner.ty.class == .string) .float else .unknown;
                return .{ .start = inner.start, .ty = .{ .class = class, .wide = inner.ty.wide, .scale = inner.ty.scale } };
            },
            .plus => {
                self.at += 1;
                return self.unary();
            },
            .bang => {
                self.at += 1;
                try self.enter();
                defer self.depth -= 1;
                const inner = try self.unary();
                try self.convert(inner, .boolean);
                try self.insertAt(inner.start, "(NOT ");
                try self.put(")");
                return .{ .start = inner.start, .ty = .{ .class = .boolean } };
            },
            .tilde => {
                self.at += 1;
                const inner = try self.unary();
                try self.convert(inner, .integer);
                // The complement is unsigned.
                try self.insertAt(inner.start, "((18446744073709551615 - (");
                try self.put(")) % 18446744073709551616)");
                return .{ .start = inner.start, .ty = .{ .class = .decimal, .scale = 0 } };
            },
            else => {},
        };
        if (self.isWord("BINARY") and !self.symbolAt(self.at + 1, .comma) and !self.symbolAt(self.at + 1, .rparen)) {
            self.at += 1;
            const inner = try self.unary();
            try self.convert(inner, .text);
            return .{ .start = inner.start, .ty = .{ .class = .string, .collation = .binary } };
        }
        return self.postfix();
    }

    fn postfix(self: *Self) Error!Expr {
        var left = try self.primary();
        while (true) {
            if (self.takeWord("COLLATE")) {
                var name: Name = .{};
                if (self.token().kind == .string) try self.nameAt(self.at, &name) else if (self.isName(self.at)) try self.nameAt(self.at, &name) else return self.syntax();
                self.at += 1;
                left.ty.collation = if (binaryCollation(name.slice())) .binary else .insensitive;
                if (left.ty.class == .param) {
                    _ = try self.wrap(left.start, self.len, "(", ")::text");
                    left.ty.class = .string;
                }
                left.relation = no_relation;
            } else if (self.isSymbol(.arrow) or self.isSymbol(.arrow_text)) {
                const unquote = self.isSymbol(.arrow_text);
                self.at += 1;
                if (self.token().kind != .string) return self.syntax();
                left = try calls.extractPath(self, left, self.at, unquote);
                self.at += 1;
            } else return left;
        }
    }

    pub fn binaryCollation(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "binary") or std.ascii.endsWithIgnoreCase(name, "_bin") or std.ascii.endsWithIgnoreCase(name, "_cs");
    }

    /// A JSON argument: text is read as a document.
    pub fn jsonDocument(self: *Self, expr: Expr) Error!void {
        if (expr.ty.class == .json) return;
        try self.convert(expr, .text);
        _ = try self.wrap(expr.start, self.len, "(", ")::jsonb");
    }

    fn primary(self: *Self) Error!Expr {
        const start = self.len;
        const index = self.at;
        const found = self.token();
        switch (found.kind) {
            .number => {
                self.at += 1;
                const raw = found.text(self.source);
                try self.put(raw);
                if (std.mem.indexOfAny(u8, raw, "eE") != null) {
                    try self.put("::float8");
                    return .{ .start = start, .ty = .{ .class = .float }, .token = @intCast(index) };
                }
                if (std.mem.indexOfScalar(u8, raw, '.')) |dot|
                    return .{ .start = start, .ty = .{ .class = .decimal, .scale = @intCast(@min(raw.len - dot - 1, 100)) }, .literal = .number, .token = @intCast(index) };
                const class: Class = if (std.fmt.parseInt(i64, raw, 10)) |_| .integer else |_| .decimal;
                return .{ .start = start, .ty = .{ .class = class, .scale = 0, .wide = raw.len > 9 }, .literal = .number, .token = @intCast(index) };
            },
            .string => return self.stringPrimary(false),
            .hex, .bits => {
                self.at += 1;
                const value = lexer.decodeBytes(found, self.source, &self.temp) catch return self.syntax();
                // (putBytes writes `out`, not `temp`)
                try self.putBytes(value);
                return .{ .start = start, .ty = .{ .class = .binary }, .token = @intCast(index) };
            },
            .param => {
                self.at += 1;
                self.parameters = @max(self.parameters, found.value);
                try self.print("${d}", .{found.value});
                return .{ .start = start, .ty = .{ .class = .param } };
            },
            .user_variable => return self.userVariable(),
            .system_variable => {
                self.at += 1;
                return show.systemVariable(self, found.text(self.source)[2..]);
            },
            .symbol => {
                if (found.symbol != .lparen) return self.syntax();
                if (self.queryAt(self.at)) return self.scalarQuery();
                self.at += 1;
                try self.put("(");
                const inner = try self.expression();
                if (self.isSymbol(.comma)) {
                    // A row constructor compares element by element.
                    _ = try self.convertRange(inner, self.len, .raw);
                    while (self.takeSymbol(.comma)) {
                        try self.put(", ");
                        try self.convert(try self.expression(), .raw);
                    }
                    try self.expectSymbol(.rparen);
                    try self.put(")");
                    return .{ .start = start, .ty = .{ .class = .row } };
                }
                try self.expectSymbol(.rparen);
                try self.put(")");
                var out = inner;
                out.start = start;
                return out;
            },
            .quoted => return self.columnReference(),
            .word => {},
            .end => return self.syntax(),
        }
        // Introducers: _utf8mb4'...', _binary'...'.
        const raw = found.text(self.source);
        const following = self.tokens[self.at + 1];
        if (raw[0] == '_' and (following.kind == .string or following.kind == .hex or following.kind == .bits)) {
            const binary = std.ascii.eqlIgnoreCase(raw, "_binary");
            self.at += 1;
            if (following.kind == .string) return self.stringPrimary(binary);
            const literal = try self.primary();
            if (!binary) {
                try self.convert(literal, .text);
                return .{ .start = start, .ty = .{ .class = .string } };
            }
            return literal;
        }
        if (self.symbolAt(self.at + 1, .dot)) return self.columnReference();
        if (self.symbolAt(self.at + 1, .lparen)) {
            // `IN (`, `EXISTS (` ... are read by their own rules.
            if (self.isWord("EXISTS")) {
                self.at += 2;
                try self.put("EXISTS (");
                const first = self.column_count;
                try self.query(false);
                self.column_count = first;
                try self.expectSymbol(.rparen);
                try self.put(")");
                return .{ .start = start, .ty = .{ .class = .boolean } };
            }
            return calls.call(self);
        }
        if (self.isWord("NULL")) {
            self.at += 1;
            try self.put("NULL");
            return .{ .start = start, .ty = .{ .class = .null_value } };
        }
        if (self.isWord("TRUE") or self.isWord("FALSE")) {
            try self.put(if (self.isWord("TRUE")) "1" else "0");
            self.at += 1;
            return .{ .start = start, .ty = .{ .class = .integer }, .literal = .boolean, .token = @intCast(index) };
        }
        if (self.isWord("CASE")) return self.caseExpression();
        if (self.isWord("INTERVAL")) {
            // INTERVAL n UNIT + date
            self.at += 1;
            const step = try self.intervalValue();
            try self.expectSymbol(.plus);
            const base = try self.multiplicative();
            const day = try self.dateOnly(base);
            const only_date = day and !step.has_time;
            const scale = widerScale(if (day) 0 else secondsScale(base.ty), step.scale);
            _ = try self.convertArgument(base, self.len, if (day) .date else .datetime);
            try self.insertAt(base.start, " + ");
            try self.insertAt(start, "(");
            try self.put(if (only_date) ")::date" else ")::timestamp");
            return .{ .start = start, .ty = .{ .class = if (only_date) .date else .datetime, .scale = scale, .shown_text = movedText(base.ty) } };
        }
        // Typed literals: DATE '...', TIME '...', TIMESTAMP '...'.
        if (following.kind == .string) {
            const target: ?Target = if (self.isWord("DATE")) .date else if (self.isWord("TIME")) .time else if (self.isWord("TIMESTAMP")) .datetime else null;
            if (target) |wanted| {
                self.at += 2;
                const literal: Expr = .{ .start = start, .ty = .{ .class = .string }, .literal = .string, .token = @intCast(index + 1) };
                try self.convert(literal, wanted);
                const scale = dates.fractionDigits(try self.stringAt(index + 1));
                return .{ .start = start, .ty = .{ .class = if (wanted == .date) .date else if (wanted == .time) .time else .datetime, .scale = scale } };
            }
        }
        if (try calls.bareWord(self)) |expr| return expr;
        return self.columnReference();
    }

    fn stringPrimary(self: *Self, binary: bool) Error!Expr {
        const start = self.len;
        const index = self.at;
        const value = try self.stringAt(index);
        self.at += 1;
        if (binary) {
            try self.putBytes(value);
            return .{ .start = start, .ty = .{ .class = .binary } };
        }
        // Bytes that are not text (an unescaped binary literal) stay bytes.
        if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) {
            try self.putBytes(value);
            return .{ .start = start, .ty = .{ .class = .binary } };
        }
        try self.putString(value);
        var literal: Expr.Literal = .string;
        // 'a' 'b' is one string.
        while (self.token().kind == .string) {
            literal = .none;
            self.len -= 1;
            const from = self.len;
            try self.putString(try self.stringAt(self.at));
            // Drop the second literal's opening quote.
            std.mem.copyForwards(u8, self.out[from .. self.len - 1], self.out[from + 1 .. self.len]);
            self.len -= 1;
            self.at += 1;
        }
        return .{ .start = start, .ty = .{ .class = .string }, .literal = literal, .token = @intCast(index) };
    }

    fn userVariable(self: *Self) Error!Expr {
        const start = self.len;
        var name: Name = .{};
        const raw = self.text(self.at)[1..];
        if (raw.len != 0 and (raw[0] == '`' or raw[0] == '\'' or raw[0] == '"')) {
            const decoded = lexer.decode(raw, false, &name.bytes) catch return self.syntax();
            name.len = decoded.len;
        } else {
            if (raw.len > name.bytes.len) return self.syntax();
            @memcpy(name.bytes[0..raw.len], raw);
            name.len = raw.len;
        }
        self.at += 1;
        if (self.stored) return self.unsupported("user variable here");
        if (self.takeSymbol(.assign)) {
            try self.put("mysql_set_variable(");
            try self.putString(name.slice());
            try self.put(", ");
            const inner = try self.expression();
            if (inner.ty.class == .string or inner.ty.class == .null_value or inner.ty.class == .param or inner.ty.class == .unknown) {
                _ = try self.wrap(inner.start, self.len, "(", ")::text");
            } else if (!inner.ty.class.number()) try self.convert(inner, if (inner.ty.class == .boolean) .number else .text);
            try self.put(")");
            const number = inner.ty.class.number() or inner.ty.class == .boolean;
            if (number) {
                _ = try self.wrap(start, self.len, "(", if (inner.ty.class == .float) ")::float8" else ")::numeric");
                return .{ .start = start, .ty = .{ .class = if (inner.ty.class == .float) .float else .decimal } };
            }
            return .{ .start = start, .ty = .{ .class = .string } };
        }
        // The value's kind when the statement starts is the read's type.
        const variable = self.session.state.find(name.slice());
        const kind = if (variable) |found| found.kind else .null_value;
        const class: Class = switch (kind) {
            .null_value, .text => .string,
            .integer => .integer,
            .float => .float,
            .decimal => .decimal,
        };
        try self.put(switch (kind) {
            .null_value, .text => "mysql_get_text(",
            .integer => "mysql_get_integer(",
            .float => "mysql_get_float(",
            .decimal => "mysql_get_decimal(",
        });
        try self.putString(name.slice());
        try self.put(")");
        return .{ .start = start, .ty = .{ .class = class, .wide = true } };
    }

    fn scalarQuery(self: *Self) Error!Expr {
        const start = self.len;
        const first = self.column_count;
        self.at += 1;
        try self.put("(");
        try self.query(false);
        try self.expectSymbol(.rparen);
        try self.put(")");
        const count = self.column_count - first;
        const ty: Ty = if (count == 1) self.columns[first].ty else .{ .class = if (count == 0) .unknown else .row };
        self.column_count = first;
        return .{ .start = start, .ty = ty };
    }

    fn caseExpression(self: *Self) Error!Expr {
        const start = self.len;
        self.at += 1;
        // CASE x WHEN y: each y is compared with a fresh copy of x.
        const subject = self.at;
        const simple = !self.isWord("WHEN");
        if (simple) {
            _ = try self.expression();
            self.len = start;
        }
        try self.put("CASE");
        var results: [argument_capacity]Expr = undefined;
        var ends: [argument_capacity]usize = undefined;
        var count: usize = 0;
        while (self.takeWord("WHEN")) {
            try self.put(" WHEN ");
            if (simple) {
                const resume_at = self.at;
                self.at = subject;
                const left = try self.expression();
                self.at = resume_at;
                const right = try self.expression();
                _ = try self.compare(left, right, " = ");
            } else try self.convert(try self.expression(), .boolean);
            try self.expectWord("THEN");
            try self.put(" THEN ");
            if (count + 1 >= results.len) return self.fail(error.StatementTooComplex, "too many WHEN branches (maximum {d})", .{argument_capacity - 1});
            results[count] = try self.expression();
            ends[count] = self.len;
            count += 1;
        }
        if (count == 0) return self.syntax();
        if (self.takeWord("ELSE")) {
            try self.put(" ELSE ");
            results[count] = try self.expression();
            ends[count] = self.len;
            count += 1;
        }
        try self.expectWord("END");
        const ty = try self.unify(results[0..count], ends[0..count]);
        try self.put(" END");
        try self.insertAt(start, "(");
        try self.put(")");
        return .{ .start = start, .ty = ty };
    }

    /// Converts expressions to the one type MySQL gives their set.
    pub fn unify(self: *Self, exprs: []const Expr, ends: []const usize) Error!Ty {
        const ty = commonType(exprs);
        const target: Target = switch (ty.class) {
            .string => .text,
            .integer, .decimal => .number,
            .float => .float,
            .datetime => .datetime,
            .json => .json,
            else => .raw,
        };
        var position = exprs.len;
        while (position != 0) {
            position -= 1;
            const expr = exprs[position];
            const class = expr.ty.class;
            if (class == ty.class and class != .boolean) continue;
            if (class == .null_value) continue;
            if (class == .param and ty.class != .string and ty.class != .float) continue;
            _ = try self.convertRange(expr, ends[position], target);
        }
        return ty;
    }

    pub fn commonType(exprs: []const Expr) Ty {
        var out: Ty = .{ .class = .null_value };
        for (exprs) |*expr| {
            var ty = expr.ty;
            if (ty.class == .boolean) ty = .{ .class = .integer };
            if (ty.class == .enumeration or ty.class == .set) ty = .{ .class = .string, .collation = .insensitive };
            if (ty.class == .timestamp and exprs.len > 1) ty.class = .datetime;
            if (ty.class == .null_value or ty.class == .param) {
                if (out.class == .null_value and ty.class == .param) out.class = .param;
                continue;
            }
            if (out.class == .null_value or out.class == .param) {
                out = ty;
                continue;
            }
            if (out.class == ty.class) {
                out.wide = out.wide or ty.wide;
                out.scale = if (out.scale < 0 or ty.scale < 0) -1 else @max(out.scale, ty.scale);
                if (ty.collation == .binary) out.collation = .binary else if (out.collation == .weak) out.collation = ty.collation;
                continue;
            }
            if (out.class == .unknown or ty.class == .unknown) {
                out = .{ .class = .unknown };
            } else if (out.class.number() and ty.class.number()) {
                if (out.class == .float or ty.class == .float) {
                    out = .{ .class = .float };
                } else {
                    const scale = resultScale(out, ty, false);
                    out = .{ .class = .decimal, .scale = scale };
                }
            } else if (out.class.temporal() and ty.class.temporal()) {
                out = .{ .class = .datetime, .scale = widerScale(secondsScale(out), secondsScale(ty)) };
            } else out = .{ .class = .string, .collation = if (out.collation == .binary or ty.collation == .binary) .binary else if (out.collation == .insensitive or ty.collation == .insensitive) .insensitive else .weak };
        }
        if (out.class == .null_value) out.class = .unknown;
        return out;
    }

    // ---- intervals ------------------------------------------------------

    pub const IntervalStep = struct {
        /// The unit has a time of day.
        has_time: bool,
        /// Fractional digits of its seconds (-1: not known).
        scale: i8,
    };

    /// `n UNIT` after INTERVAL, as PostgreSQL interval text.
    pub fn intervalValue(self: *Self) Error!IntervalStep {
        const start = self.len;
        const amount = try self.expression();
        const unit_token = self.token();
        const unit = unit_token.text(self.source);
        if (unit_token.kind != .word or !functions.intervalUnit(unit)) return self.syntax();
        self.at += 1;
        const seconds = std.ascii.findIgnoreCase(unit, "SECOND") != null;
        const has_time = seconds or std.ascii.findIgnoreCase(unit, "HOUR") != null or std.ascii.findIgnoreCase(unit, "MINUTE") != null;
        var step: IntervalStep = .{ .has_time = has_time, .scale = if (!seconds) 0 else if (std.ascii.findIgnoreCase(unit, "MICROSECOND") != null) 6 else switch (amount.ty.class) {
            .integer, .boolean => 0,
            .decimal => if (amount.ty.scale < 0) -1 else @min(amount.ty.scale, 6),
            else => -1,
        } };
        if (amount.literal == .string or amount.literal == .number) {
            // A literal amount is an interval constant.
            var buffer: [160]u8 = undefined;
            var writer: dates.Writer = .{ .buffer = &buffer };
            const value = if (amount.literal == .string) try self.stringAt(amount.token) else self.text(amount.token);
            // A string's own digits are not counted: any fraction is six.
            if (amount.literal == .string and step.scale < 0) step.scale = if (std.mem.indexOfScalar(u8, value, '.') != null) 6 else 0;
            functions.intervalText(value, unit, &writer) catch return self.fail(error.InvalidTextRepresentation, "Incorrect INTERVAL value: '{s}'", .{value[0..@min(value.len, 64)]});
            if (writer.full) return self.fail(error.InvalidTextRepresentation, "Incorrect INTERVAL value", .{});
            self.len = start;
            try self.print("INTERVAL '{s}'", .{writer.slice()});
            return step;
        }
        if (self.stored) {
            const single = std.mem.indexOfScalar(u8, unit, '_') == null;
            if (!single) return self.unsupported("composite INTERVAL here");
            try self.convert(amount, .numeric);
            const quarter = std.ascii.eqlIgnoreCase(unit, "QUARTER");
            try self.insertAt(start, "((");
            try self.print(")::float8 * INTERVAL '{s} {s}')", .{ if (quarter) "3" else "1", if (quarter) "month" else unit });
            return step;
        }
        if (amount.ty.class == .param) _ = try self.wrap(start, self.len, "(", ")::text") else try self.convert(amount, .text);
        try self.insertAt(start, "mysql_interval(");
        try self.put(", ");
        try self.putString(unit);
        try self.put(")");
        return step;
    }

    /// `left + INTERVAL n UNIT` (INTERVAL already read).
    pub fn addInterval(self: *Self, left: Expr, plus: bool) Error!Expr {
        const middle = self.len;
        const step = try self.intervalValue();
        // A DATE plus days stays a DATE; everything else is a DATETIME.
        const day = try self.dateOnly(left);
        const only_date = !step.has_time and day;
        // (a caller says where the string is)
        self.moved = .{ .first = @intFromBool(!step.has_time and left.ty.class == .string and left.literal != .string) };
        const scale = widerScale(if (day) 0 else secondsScale(left.ty), step.scale);
        const end = try self.convertArgument(left, middle, if (day) .date else .datetime);
        try self.insertAt(end, if (plus) " + " else " - ");
        try self.insertAt(left.start, "(");
        try self.put(if (only_date) ")::date" else ")");
        return .{ .start = left.start, .ty = .{ .class = if (only_date) .date else .datetime, .scale = scale, .shown_text = movedText(left.ty) } };
    }

    // ---- columns --------------------------------------------------------

    fn substitute(self: *Self, item: *const Item) Error!Expr {
        const resume_at = self.at;
        const phase = self.frames[self.frame].phase;
        const end_token = self.tokens[item.last];
        self.at = item.first;
        // The alias ends the item: it must not be read as an operator.
        self.tokens[item.last] = .{ .kind = .end, .start = end_token.start, .end = end_token.start };
        defer self.tokens[item.last] = end_token;
        // Its names are columns: an alias may repeat a name inside itself.
        self.frames[self.frame].phase = .items;
        defer self.frames[self.frame].phase = phase;
        const from = self.len;
        try self.put("(");
        var out = try self.expression();
        try self.put(")");
        out.start = from;
        self.at = resume_at;
        return out;
    }

    /// The select item an unqualified name is the alias of.
    pub fn aliasItem(self: *Self, name: []const u8) Error!?*Item {
        if (self.frame == no_relation) return null;
        const frame = &self.frames[self.frame];
        for (self.items[frame.items..][0..frame.item_count]) |*item| {
            if (item.alias == 0) continue;
            var alias: Name = .{};
            try self.nameAt(item.alias, &alias);
            if (std.ascii.eqlIgnoreCase(alias.slice(), name)) return item;
        }
        return null;
    }

    pub fn columnReference(self: *Self) Error!Expr {
        const start = self.len;
        var name: Name = .{};
        var qualifier: Name = .{};
        var qualified = false;
        try self.takeName(&name);
        while (self.isSymbol(.dot) and self.isName(self.at + 1)) {
            self.at += 1;
            // (a database name before the table's is dropped)
            qualifier = name;
            qualified = true;
            try self.takeName(&name);
        }
        if (self.upsert and qualified and self.row_alias.len != 0 and std.ascii.eqlIgnoreCase(qualifier.slice(), self.row_alias)) {
            return self.excludedColumn(name.slice());
        }
        const phase: Phase = if (self.frame == no_relation) .source else self.frames[self.frame].phase;
        if (!qualified and phase == .order) {
            if (try self.aliasItem(name.slice())) |item| return self.substitute(item);
        }
        const found = self.resolve(if (qualified) qualifier.slice() else null, name.slice());
        const current = if (found) |*column| column.frame == self.frame else false;
        if (!qualified and !current and (phase == .keys or phase == .having)) {
            if (try self.aliasItem(name.slice())) |item| return self.substitute(item);
        }
        const column = found orelse {
            if (qualified) {
                try self.putName(qualifier.slice());
                try self.put(".");
            }
            if (self.frame != no_relation and !self.unknownRelation()) {
                const where = switch (phase) {
                    .source => "where clause",
                    .keys => "group statement",
                    .items => "field list",
                    .having => "having clause",
                    .order => "order clause",
                };
                return self.fail(error.ColumnNotFound, "Unknown column '{s}{s}{s}' in '{s}'", .{ if (qualified) qualifier.slice() else "", if (qualified) "." else "", name.slice(), where });
            }
            try self.putName(name.slice());
            return .{ .start = start };
        };
        const relation = &self.relations[column.relation];
        if (self.assigned_count != 0 and relation.table == self.target) {
            for (self.assigned[0..self.assigned_count]) |*done| {
                if (done.column != column.column) continue;
                const size = done.end - done.start;
                if (size > self.temp.len) return self.fail(error.ProgramLimitExceeded, "an expression is too long", .{});
                @memcpy(self.temp[0..size], self.out[done.start..done.end]);
                try self.put("(");
                try self.put(self.temp[0..size]);
                try self.put(")");
                return .{ .start = start, .ty = column.ty };
            }
        }
        if (self.stored and self.definition_count != 0) {
            // A generated column or CHECK names its own table's columns.
        } else if (!column.ambiguous) {
            try self.putName(relation.text());
            try self.put(".");
        } else if (!relation.merged) return self.fail(error.ColumnNotFound, "Column '{s}' in field list is ambiguous", .{name.slice()});
        try self.putName(column.name.slice());
        var out: Expr = .{ .start = start, .ty = column.ty, .relation = column.relation, .column = column.column };
        if (column.frame != self.frame) {
            out.relation = no_relation;
            return out;
        }
        const frame = &self.frames[self.frame];
        if (frame.grouped and frame.aggregate == 0 and (phase == .items or phase == .having or phase == .order)) {
            const is_key = groupedBy(frame, column.relation, column.column);
            const folded = is_key and column.ty.class == .string and column.ty.collation == .insensitive;
            if (folded and self.raw_keys) return out;
            if (folded and frame.rollup) {
                const end = self.len;
                @memcpy(self.temp[0 .. end - start], self.out[start..end]);
                const text_len = end - start;
                self.len = start;
                try self.put("(CASE WHEN grouping(lower(");
                try self.put(self.temp[0..text_len]);
                try self.put(")) = 0 THEN any_value(");
                try self.put(self.temp[0..text_len]);
                try self.put(") END)");
                out.relation = no_relation;
            } else if (folded or (!is_key and !frame.rollup and (!self.session.mode.only_full_group_by or self.dependent(frame, column.relation)))) {
                _ = try self.wrap(start, self.len, "any_value(", ")");
                out.relation = no_relation;
            }
        }
        return out;
    }

    /// Whether some relation in scope has columns the translator does not
    /// know, so an unknown name is left to the engine.
    fn unknownRelation(self: *Self) bool {
        var at = self.frame;
        while (at != no_relation) : (at = self.frames[at].parent) {
            for (self.frameRelations(at)) |*relation| if (self.relationColumns(relation) == 0) return true;
        }
        return false;
    }

    pub fn excludedColumn(self: *Self, name: []const u8) Error!Expr {
        const start = self.len;
        var column: model.Column = .{};
        for (0..self.catalog.columns(self.catalog.ptr, self.target)) |index| {
            self.catalog.column(self.catalog.ptr, self.target, index, &column);
            if (!std.ascii.eqlIgnoreCase(column.name, name)) continue;
            try self.put("EXCLUDED.");
            try self.putName(column.name);
            return .{ .start = start, .ty = column.ty };
        }
        return self.fail(error.ColumnNotFound, "Unknown column '{s}' in 'field list'", .{name});
    }

    // ---- queries --------------------------------------------------------

    /// Whether `word` at `index` starts a clause (so it is no alias).
    pub fn reserved(self: *const Self, index: usize) bool {
        const found = self.tokens[index];
        if (found.kind != .word) return false;
        const words = [_][]const u8{
            "FROM",      "WHERE",   "GROUP",         "HAVING",   "ORDER",         "LIMIT",   "UNION",     "EXCEPT",  "INTERSECT", "FOR",
            "LOCK",      "INTO",    "ON",            "USING",    "JOIN",          "INNER",   "LEFT",      "RIGHT",   "CROSS",     "NATURAL",
            "STRAIGHT_JOIN", "SET", "WINDOW",        "AS",       "USE",           "FORCE",   "IGNORE",    "PARTITION", "AND",     "OR",
            "XOR",       "NOT",     "IS",            "LIKE",     "IN",            "BETWEEN", "REGEXP",    "RLIKE",   "DIV",       "MOD",
            "COLLATE",   "WHEN",    "THEN",          "ELSE",     "END",           "ASC",     "DESC",      "WITH",    "VALUES",    "SELECT",
            "LATERAL",   "OUTER",   "NULL",          "PROCEDURE", "OVER",
        };
        const value = found.text(self.source);
        for (&words) |word| if (std.ascii.eqlIgnoreCase(word, value)) return true;
        return false;
    }

    fn scanClauses(self: *const Self, first: usize) Clauses {
        var out: Clauses = .{};
        var depth: usize = 0;
        var index = first;
        while (index < self.token_count) : (index += 1) {
            if (self.symbolAt(index, .lparen)) {
                depth += 1;
                continue;
            }
            if (self.symbolAt(index, .rparen)) {
                if (depth == 0) break;
                depth -= 1;
                continue;
            }
            if (depth != 0) continue;
            if (self.symbolAt(index, .semicolon)) break;
            if (self.tokens[index].kind != .word or (index > 0 and self.symbolAt(index - 1, .dot))) continue;
            if (self.wordAt(index, "UNION") or self.wordAt(index, "EXCEPT") or self.wordAt(index, "INTERSECT")) {
                out.set_operator = true;
                break;
            }
            if (self.wordAt(index, "ON") and self.wordAt(index + 1, "DUPLICATE")) break;
            if (out.from == 0 and self.wordAt(index, "FROM")) out.from = index;
            if (out.where == 0 and self.wordAt(index, "WHERE")) out.where = index;
            if (out.group == 0 and self.wordAt(index, "GROUP") and self.wordAt(index + 1, "BY")) out.group = index;
            if (out.having == 0 and self.wordAt(index, "HAVING")) out.having = index;
            if (out.window == 0 and self.wordAt(index, "WINDOW") and self.wordAt(index + 2, "AS")) out.window = index;
            if (out.order == 0 and self.wordAt(index, "ORDER") and self.wordAt(index + 1, "BY")) out.order = index;
            if (out.limit == 0 and self.wordAt(index, "LIMIT")) out.limit = index;
            if (out.lock == 0 and ((self.wordAt(index, "FOR") and (self.wordAt(index + 1, "UPDATE") or self.wordAt(index + 1, "SHARE"))) or
                (self.wordAt(index, "LOCK") and self.wordAt(index + 1, "IN")))) out.lock = index;
        }
        out.end = index;
        return out;
    }

    /// A query expression: WITH, set operations, ORDER BY, LIMIT, locks.
    /// Its output columns are appended to the column pool.
    pub fn query(self: *Self, top: bool) Error!void {
        try self.enter();
        defer self.depth -= 1;
        const ctes = self.cte_count;
        defer self.cte_count = ctes;
        const base = self.column_count;
        if (self.isWord("WITH")) try self.withClause();
        const first = self.column_count;
        defer self.keepColumns(base, first, self.column_count);
        const pending = self.pending_cte;
        self.pending_cte = no_relation;
        const names = self.cte_names;
        self.cte_names = 0;
        const unify_columns = self.unify_items;
        const alone = try self.queryTerm(top, unify_columns, false);
        if (names != 0) try self.renameColumns(names, first);
        if (pending != no_relation) {
            self.ctes[pending].first = @intCast(first);
            self.ctes[pending].count = @intCast(self.column_count - first);
        }
        const count = self.column_count - first;
        var terms: usize = 1;
        while (self.isWord("UNION") or self.isWord("EXCEPT") or self.isWord("INTERSECT")) : (terms += 1) {
            try self.put(if (self.isWord("UNION")) " UNION " else if (self.isWord("EXCEPT")) " EXCEPT " else " INTERSECT ");
            self.at += 1;
            if (self.takeWord("ALL")) try self.put("ALL ") else _ = self.takeWord("DISTINCT");
            const next = self.column_count;
            _ = try self.queryTerm(false, unify_columns, true);
            // The set's column types are its terms' common ones.
            if (self.column_count - next == count) for (0..count) |index| {
                const pair = [_]Expr{ .{ .ty = self.columns[first + index].ty }, .{ .ty = self.columns[next + index].ty } };
                self.columns[first + index].ty = commonType(&pair);
            };
            self.column_count = next;
        }
        if (alone and terms == 1) return;
        // ORDER BY / LIMIT of the whole set: names and positions.
        if (self.takeWords("ORDER", "BY")) {
            try self.put(" ORDER BY ");
            var keys: usize = 0;
            while (true) : (keys += 1) {
                if (keys != 0) try self.put(", ");
                if (self.token().kind == .number) {
                    try self.put(self.text(self.at));
                    self.at += 1;
                } else {
                    var name: Name = .{};
                    try self.takeName(&name);
                    if (self.takeSymbol(.dot)) try self.takeName(&name);
                    const position = for (0..count) |index| {
                        const column = &self.columns[first + index];
                        if (std.ascii.eqlIgnoreCase(column.name[0..column.len], name.slice())) break index + 1;
                    } else return self.fail(error.ColumnNotFound, "Unknown column '{s}' in 'order clause'", .{name.slice()});
                    try self.print("{d}", .{position});
                }
                try self.direction(false);
                if (!self.takeSymbol(.comma)) break;
            }
        }
        try self.limitClause();
    }

    /// ASC / DESC with MySQL's NULL placement (first ascending).
    pub fn direction(self: *Self, not_null: bool) Error!void {
        const descending = self.takeWord("DESC");
        if (!descending) _ = self.takeWord("ASC");
        if (descending) try self.put(" DESC");
        if (!not_null) try self.put(if (descending) " NULLS LAST" else " NULLS FIRST");
    }

    fn limitNumber(self: *Self) Error!void {
        switch (self.token().kind) {
            .number, .param => {
                if (self.token().kind == .param) {
                    self.parameters = @max(self.parameters, self.token().value);
                    try self.print("${d}", .{self.token().value});
                    self.at += 1;
                    return;
                }
                // LIMIT's "all rows" number is past bigint.
                const raw = self.text(self.at);
                if (std.fmt.parseInt(i64, raw, 10)) |_| try self.put(raw) else |_| try self.put("9223372036854775807");
                self.at += 1;
            },
            .user_variable => try self.convert(try self.userVariable(), .integer),
            else => return self.syntax(),
        }
    }

    pub fn limitClause(self: *Self) Error!void {
        if (!self.takeWord("LIMIT")) return;
        const start = self.len;
        try self.limitNumber();
        if (self.takeSymbol(.comma)) {
            // LIMIT offset, count
            const middle = self.len;
            try self.limitNumber();
            const first = middle - start;
            const second = self.len - middle;
            std.mem.rotate(u8, self.out[start..self.len], first);
            try self.insertAt(start + second, " OFFSET ");
        } else if (self.takeWord("OFFSET")) {
            try self.put(" OFFSET ");
            try self.limitNumber();
        }
        try self.insertAt(start, " LIMIT ");
    }

    fn lockClause(self: *Self) Error!void {
        while (true) {
            if (self.isWord("LOCK") and self.wordAt(self.at + 1, "IN")) {
                self.at += 2;
                try self.expectWord("SHARE");
                try self.expectWord("MODE");
                try self.put(" FOR SHARE");
                return;
            }
            if (!self.isWord("FOR")) return;
            self.at += 1;
            if (self.takeWord("UPDATE")) try self.put(" FOR UPDATE") else if (self.takeWord("SHARE")) try self.put(" FOR SHARE") else return self.syntax();
            if (self.takeWord("OF")) {
                try self.put(" OF ");
                while (true) {
                    var name: Name = .{};
                    try self.takeName(&name);
                    try self.putName(name.slice());
                    if (!self.takeSymbol(.comma)) break;
                    try self.put(", ");
                }
            }
            if (self.takeWord("NOWAIT")) try self.put(" NOWAIT") else if (self.takeWords("SKIP", "LOCKED")) try self.put(" SKIP LOCKED");
        }
    }

    fn withClause(self: *Self) Error!void {
        self.at += 1;
        const recursive = self.takeWord("RECURSIVE");
        try self.put(if (recursive) "WITH RECURSIVE " else "WITH ");
        while (true) {
            if (self.cte_count == self.ctes.len) return self.fail(error.ProgramLimitExceeded, "too many WITH queries (maximum {d})", .{cte_capacity});
            var name: Name = .{};
            try self.takeName(&name);
            const index = self.cte_count;
            const cte = &self.ctes[index];
            cte.* = .{ .len = @intCast(name.len), .first = @intCast(self.column_count) };
            @memcpy(cte.name[0..name.len], name.slice());
            try self.putName(name.slice());
            var names: usize = 0;
            const list = self.at;
            if (self.takeSymbol(.lparen)) {
                try self.put("(");
                while (true) : (names += 1) {
                    if (names != 0) try self.put(", ");
                    var column: Name = .{};
                    try self.takeName(&column);
                    try self.putName(column.slice());
                    if (!self.takeSymbol(.comma)) break;
                }
                names += 1;
                try self.expectSymbol(.rparen);
                try self.put(")");
            }
            try self.expectWord("AS");
            try self.expectSymbol(.lparen);
            try self.put(" AS (");
            const first = self.column_count;
            if (recursive) {
                self.cte_count += 1;
                self.pending_cte = @intCast(index);
                self.unify_items = true;
            }
            // The body sees no outer columns.
            const outer = self.frame;
            self.frame = no_relation;
            if (names != 0 and recursive) self.cte_names = list;
            try self.query(false);
            self.frame = outer;
            self.unify_items = false;
            self.pending_cte = no_relation;
            try self.expectSymbol(.rparen);
            try self.put(")");
            if (names != 0) try self.renameColumns(list, first);
            self.ctes[index].first = @intCast(first);
            self.ctes[index].count = @intCast(self.column_count - first);
            if (!recursive) self.cte_count += 1;
            if (!self.takeSymbol(.comma)) break;
            try self.put(", ");
        }
        try self.put(" ");
    }

    /// Moves the pool's columns [first, end) down to `base`: what a query
    /// leaves there is its output alone, not its tables' columns too.
    fn keepColumns(self: *Self, base: usize, first: usize, end: usize) void {
        const count = end - first;
        if (base != first) std.mem.copyForwards(@TypeOf(self.columns[0]), self.columns[base..][0..count], self.columns[first..][0..count]);
        self.column_count = base + count;
    }

    /// Gives the pool's columns from `first` the names of the column list
    /// at token `list`.
    fn renameColumns(self: *Self, list: usize, first: usize) Error!void {
        var at = list + 1;
        var position = first;
        while (position < self.column_count) : (position += 1) {
            var name: Name = .{};
            try self.nameAt(at, &name);
            const column = &self.columns[position];
            @memcpy(column.name[0..name.len], name.slice());
            column.len = @intCast(name.len);
            at += 1;
            if (!self.symbolAt(at, .comma)) break;
            at += 1;
        }
    }

    /// One term of a set operation. True when it was a whole SELECT with
    /// its own ORDER BY and LIMIT (a term that stands alone).
    fn queryTerm(self: *Self, top: bool, unify_columns: bool, in_set: bool) Error!bool {
        if (self.isSymbol(.lparen)) {
            self.at += 1;
            try self.put("(");
            const keep = self.unify_items;
            self.unify_items = unify_columns;
            try self.query(false);
            self.unify_items = keep;
            try self.expectSymbol(.rparen);
            try self.put(")");
            return false;
        }
        if (self.takeWord("VALUES")) {
            try self.put("VALUES ");
            var rows: usize = 0;
            while (true) : (rows += 1) {
                if (rows != 0) try self.put(", ");
                try self.expectWord("ROW");
                try self.expectSymbol(.lparen);
                try self.put("(");
                var count: usize = 0;
                while (true) : (count += 1) {
                    if (count != 0) try self.put(", ");
                    const value = try self.expression();
                    try self.convert(value, .raw);
                    var buffer: [32]u8 = undefined;
                    if (rows == 0) try self.addColumn(std.fmt.bufPrint(&buffer, "column{d}", .{count + 1}) catch unreachable, value.ty);
                    if (!self.takeSymbol(.comma)) break;
                }
                try self.expectSymbol(.rparen);
                try self.put(")");
                if (!self.takeSymbol(.comma)) break;
            }
            return false;
        }
        if (self.takeWord("TABLE")) {
            var table: TableName = .{};
            try self.takeTable(&table);
            const slot = table.slot orelse return self.noTable(&table);
            try self.put("SELECT * FROM ");
            try self.putTable(&table);
            for (0..self.catalog.columns(self.catalog.ptr, slot)) |index| {
                var column: model.Column = .{};
                self.catalog.column(self.catalog.ptr, slot, index, &column);
                try self.addColumn(column.name, column.ty);
            }
            return false;
        }
        if (!self.isWord("SELECT")) return self.syntax();
        return self.select(top, unify_columns, in_set);
    }

    const aggregates = [_][]const u8{ "COUNT", "SUM", "AVG", "MIN", "MAX", "GROUP_CONCAT", "STD", "STDDEV", "STDDEV_POP", "STDDEV_SAMP", "VARIANCE", "VAR_POP", "VAR_SAMP", "BIT_AND", "BIT_OR", "BIT_XOR", "JSON_ARRAYAGG", "JSON_OBJECTAGG" };

    /// Whether tokens [first, last) call an aggregate outside a window.
    fn callsAggregate(self: *Self, first: usize, last: usize) Error!bool {
        var index = first;
        while (index + 1 < last) : (index += 1) {
            if (self.tokens[index].kind != .word or !self.symbolAt(index + 1, .lparen)) continue;
            // A subquery's aggregates are its own.
            const name = self.text(index);
            for (&aggregates) |aggregate| {
                if (!std.ascii.eqlIgnoreCase(aggregate, name)) continue;
                const after = try self.closing(index + 1);
                if (!self.wordAt(after, "OVER") and !self.insideQuery(first, index)) return true;
            }
        }
        return false;
    }

    fn insideQuery(self: *const Self, first: usize, index: usize) bool {
        var depth: usize = 0;
        var at = index;
        while (at > first) {
            at -= 1;
            if (self.symbolAt(at, .rparen)) depth += 1;
            if (self.symbolAt(at, .lparen)) {
                if (depth == 0) {
                    if (self.wordAt(at + 1, "SELECT") or self.wordAt(at + 1, "WITH")) return true;
                } else depth -= 1;
            }
        }
        return false;
    }

    /// Splits the select list [first, last) into the frame's items.
    fn scanItems(self: *Self, first: usize, last: usize) Error!void {
        const frame = &self.frames[self.frame];
        var begin = first;
        var depth: usize = 0;
        var index = first;
        while (index <= last) : (index += 1) {
            if (index < last) {
                if (self.symbolAt(index, .lparen)) depth += 1;
                if (self.symbolAt(index, .rparen)) depth -|= 1;
                if (depth != 0 or !self.symbolAt(index, .comma)) continue;
            }
            if (index == begin) {
                self.at = index;
                return self.syntax();
            }
            if (self.item_count == self.items.len) return self.fail(error.ProgramLimitExceeded, "too many select expressions in one statement (maximum {d})", .{item_capacity});
            const item = &self.items[self.item_count];
            item.* = .{ .first = @intCast(begin), .last = @intCast(index) };
            const final = index - 1;
            item.star = self.symbolAt(final, .star) and (final == begin or self.symbolAt(final - 1, .dot));
            const kind = self.tokens[final].kind;
            if (final > begin and (kind == .word or kind == .quoted or kind == .string)) {
                if (self.wordAt(final - 1, "AS")) {
                    item.alias = @intCast(final);
                    item.last = @intCast(final - 1);
                } else if (self.aliasAfter(begin, final)) {
                    item.alias = @intCast(final);
                    item.last = @intCast(final);
                }
            }
            self.item_count += 1;
            frame.item_count += 1;
            begin = index + 1;
        }
    }

    /// Whether the name at `index` can only be an alias of what precedes.
    fn aliasAfter(self: *const Self, first: usize, index: usize) bool {
        const before = self.tokens[index - 1];
        // `INTERVAL 1 DAY` ends in its unit.
        if (self.tokens[index].kind == .word and functions.intervalUnit(self.text(index))) {
            for (first..index) |at| if (self.wordAt(at, "INTERVAL")) return false;
        }
        switch (before.kind) {
            .symbol => return before.symbol == .rparen,
            .number, .quoted, .hex, .bits, .param, .user_variable, .system_variable => {},
            .string => if (self.tokens[index].kind == .string) return false,
            .word => {
                if (before.text(self.source)[0] == '_') return !(self.tokens[index].kind == .string);
                if (self.wordAt(index - 1, "END") or self.wordAt(index - 1, "NULL")) return true;
                if (self.wordAt(index - 1, "BINARY") or self.wordAt(index - 1, "INTERVAL") or self.wordAt(index - 1, "DISTINCT") or self.wordAt(index - 1, "ESCAPE") or self.wordAt(index - 1, "MEMBER") or self.wordAt(index - 1, "DATE") or self.wordAt(index - 1, "TIME") or self.wordAt(index - 1, "TIMESTAMP")) {
                    if (self.tokens[index].kind == .string or self.wordAt(index - 1, "BINARY") or self.wordAt(index - 1, "INTERVAL") or self.wordAt(index - 1, "DISTINCT")) return false;
                }
                if (self.reserved(index - 1)) return false;
            },
            .end => return false,
        }
        return self.tokens[index].kind != .word or !self.reserved(index);
    }

    fn select(self: *Self, top: bool, unify_columns: bool, in_set: bool) Error!bool {
        const start = self.len;
        const pool = self.column_count;
        self.at += 1;
        var distinct = false;
        while (true) {
            if (self.takeWord("DISTINCT") or self.takeWord("DISTINCTROW")) {
                distinct = true;
            } else if (self.takeWord("SQL_CALC_FOUND_ROWS")) {
                if (top) self.calc_found_rows = true;
            } else if (!(self.takeWord("ALL") or self.takeWord("HIGH_PRIORITY") or self.takeWord("STRAIGHT_JOIN") or self.takeWord("SQL_SMALL_RESULT") or
                self.takeWord("SQL_BIG_RESULT") or self.takeWord("SQL_BUFFER_RESULT") or self.takeWord("SQL_NO_CACHE") or self.takeWord("SQL_CACHE"))) break;
        }
        const list = self.at;
        const clauses = self.scanClauses(list);
        const alone = !in_set and !clauses.set_operator;
        const frame_index = try self.openFrame();
        defer self.closeFrame(frame_index);
        const frame = &self.frames[frame_index];
        var list_end = clauses.end;
        for ([_]usize{ clauses.from, clauses.where, clauses.group, clauses.having, clauses.window, clauses.order, clauses.limit, clauses.lock }) |position| {
            if (position != 0) list_end = @min(list_end, position);
        }
        for (list..list_end) |index| if (self.wordAt(index, "INTO") and !self.symbolAt(index - 1, .dot)) return self.unsupported("SELECT ... INTO");
        try self.scanItems(list, list_end);

        // FROM
        if (clauses.from != 0) {
            self.at = clauses.from + 1;
            if (!self.takeWord("DUAL")) {
                try self.put(" FROM ");
                try self.tableReferences();
            }
        } else self.at = list_end;

        // WHERE, with a HAVING that has nothing to group.
        const aggregates_here = try self.callsAggregate(list, list_end) or
            (clauses.having != 0 and try self.callsAggregate(clauses.having, self.clauseEnd(&clauses, clauses.having))) or
            (clauses.order != 0 and try self.callsAggregate(clauses.order, self.clauseEnd(&clauses, clauses.order)));
        const plain_having = clauses.having != 0 and clauses.group == 0 and !aggregates_here;
        if (clauses.where != 0) {
            if (self.at != clauses.where) return self.syntax();
            self.at += 1;
            try self.put(" WHERE ");
            try self.convert(try self.expression(), .boolean);
        }
        if (plain_having) {
            self.at = clauses.having + 1;
            frame.phase = .having;
            try self.put(if (clauses.where != 0) " AND " else " WHERE ");
            try self.convert(try self.expression(), .boolean);
        }

        // GROUP BY
        if (clauses.group != 0) {
            if (self.at != clauses.group) return self.syntax();
            self.at += 2;
            frame.phase = .keys;
            const keys = self.len;
            var count: usize = 0;
            while (true) : (count += 1) {
                if (count != 0) try self.put(", ");
                if (frame.key_count == frame.keys.len) return self.fail(error.ProgramLimitExceeded, "too many GROUP BY keys (maximum 32)", .{});
                const place = &frame.keys[frame.key_count];
                place.* = .{ .first = @intCast(self.at) };
                const key = try self.groupKey(frame, place);
                if (place.last == 0) place.last = @intCast(self.at);
                place.relation = key.relation;
                place.column = key.column;
                place.folded = key.ty.class == .string and key.ty.collation == .insensitive;
                frame.key_count += 1;
                try self.convert(key, if (place.folded) .folded else .raw);
                // MySQL 5's GROUP BY ... ASC|DESC is gone from MySQL 8.
                if (!self.takeSymbol(.comma)) break;
            }
            if (self.takeWords("WITH", "ROLLUP")) {
                frame.rollup = true;
                try self.insertAt(keys, "ROLLUP (");
                try self.put(")");
            }
            try self.insertAt(keys, " GROUP BY ");
        }
        frame.grouped = clauses.group != 0 or aggregates_here;

        // The select list.
        const resume_at = self.at;
        const items_at = self.len;
        frame.phase = .items;
        const output = self.column_count;
        const folded_distinct = try self.selectItems(frame, distinct, unify_columns, !self.writes and (alone or unify_columns));
        const output_end = self.column_count;
        const items_end = self.len;
        self.at = resume_at;
        if (clauses.having != 0 and !plain_having) {
            try self.expectWord("HAVING");
            frame.phase = .having;
            try self.put(" HAVING ");
            try self.convert(try self.expression(), .boolean);
        }
        if (clauses.window != 0) {
            try self.expectWord("WINDOW");
            try self.put(" WINDOW ");
            while (true) {
                var name: Name = .{};
                try self.takeName(&name);
                try self.putName(name.slice());
                try self.expectWord("AS");
                try self.put(" AS ");
                try self.windowDefinition();
                if (!self.takeSymbol(.comma)) break;
                try self.put(", ");
            }
        }
        const count_query = top and self.count_only;
        const tail = self.len;
        if (alone) {
            if (clauses.order != 0) {
                if (!self.takeWords("ORDER", "BY")) return self.syntax();
                frame.phase = .order;
                try self.put(" ORDER BY ");
                try self.orderList(frame, distinct, folded_distinct);
            }
            try self.limitClause();
            try self.lockClause();
            if (count_query) self.len = tail;
        }
        const tail_len = self.len - items_end;
        if (folded_distinct) try self.distinctOn(frame, items_at) else if (distinct) try self.insertAt(items_at, "DISTINCT ");
        try self.insertAt(items_at, "SELECT ");
        // [clauses][SELECT items][tail] -> [SELECT items][clauses][tail]
        std.mem.rotate(u8, self.out[start .. self.len - tail_len], items_at - start);
        self.keepColumns(pool, output, output_end);
        return alone;
    }

    /// Where the clause at `position` ends: the next clause's start.
    fn clauseEnd(self: *const Self, clauses: *const Clauses, position: usize) usize {
        _ = self;
        var end = clauses.end;
        for ([_]usize{ clauses.from, clauses.where, clauses.group, clauses.having, clauses.window, clauses.order, clauses.limit, clauses.lock }) |other| {
            if (other > position) end = @min(end, other);
        }
        return end;
    }

    /// A GROUP BY key: a position, an alias or an expression.
    fn groupKey(self: *Self, frame: *Frame, place: *GroupKey) Error!Expr {
        if (self.token().kind == .number and (self.symbolAt(self.at + 1, .comma) or self.tokens[self.at + 1].kind == .word or self.tokens[self.at + 1].kind == .end or self.symbolAt(self.at + 1, .rparen) or self.symbolAt(self.at + 1, .semicolon))) {
            const position = std.fmt.parseInt(usize, self.text(self.at), 10) catch return self.syntax();
            if (position == 0 or position > frame.item_count) return self.fail(error.ColumnNotFound, "Unknown column '{d}' in 'group statement'", .{position});
            self.at += 1;
            const item = &self.items[frame.items + position - 1];
            if (item.star) return self.unsupported("GROUP BY position of *");
            place.first = item.first;
            place.last = item.last;
            return self.substitute(item);
        }
        // An alias of an expression groups by that item's tokens.
        if (self.isName(self.at) and (self.orderEnds(self.at + 1) or self.wordAt(self.at + 1, "HAVING") or self.wordAt(self.at + 1, "ORDER") or self.wordAt(self.at + 1, "WITH"))) {
            var name: Name = .{};
            try self.nameAt(self.at, &name);
            const found = self.resolve(null, name.slice());
            if (found == null or found.?.frame != self.frame) if (try self.aliasItem(name.slice())) |item| {
                self.at += 1;
                place.first = item.first;
                place.last = item.last;
                return self.substitute(item);
            };
        }
        return self.expression();
    }

    /// Emits the select list; true when DISTINCT needs folded keys.
    fn selectItems(self: *Self, frame: *Frame, distinct: bool, unify_columns: bool, dates_as_text: bool) Error!bool {
        var folded = false;
        for (0..frame.item_count) |position| {
            const item = &self.items[frame.items + position];
            if (position != 0) try self.put(", ");
            self.at = item.first;
            if (item.star) {
                try self.starItem(frame, item, distinct, &folded);
                continue;
            }
            item.start = self.len;
            const end_token = self.tokens[item.last];
            self.tokens[item.last] = .{ .kind = .end, .start = end_token.start, .end = end_token.start };
            const outcome = self.selectItem(item, unify_columns, dates_as_text);
            self.tokens[item.last] = end_token;
            try outcome;
            if (distinct and item.ty.class == .string and item.ty.collation == .insensitive) folded = true;
            var name: Name = .{};
            if (item.alias != 0) {
                try self.nameAt(item.alias, &name);
            } else {
                // The label is the column's name, or the expression's text.
                const last = item.last - 1;
                const plain = self.isName(last) and (last == item.first or self.symbolAt(last - 1, .dot)) and (last < item.first + 5) and self.namePath(item.first, last);
                if (plain) {
                    try self.nameAt(last, &name);
                } else {
                    const raw = self.source[self.tokens[item.first].start..self.tokens[last].end];
                    var keep = @min(raw.len, 63);
                    while (keep > 0 and keep < raw.len and (raw[keep] & 0xc0) == 0x80) keep -= 1;
                    // A plain string's label is its value.
                    if (item.first == last and self.tokens[last].kind == .string) {
                        const value = try self.stringAt(last);
                        keep = @min(value.len, 63);
                        while (keep > 0 and keep < value.len and (value[keep] & 0xc0) == 0x80) keep -= 1;
                        @memcpy(name.bytes[0..keep], value[0..keep]);
                    } else @memcpy(name.bytes[0..keep], raw[0..keep]);
                    name.len = keep;
                }
            }
            if (name.len == 0) {
                name.bytes[0] = ' ';
                name.len = 1;
            }
            try self.put(" AS ");
            try self.putName(name.slice());
            try self.addColumn(name.slice(), item.ty);
        }
        return folded;
    }

    fn namePath(self: *const Self, first: usize, last: usize) bool {
        var index = first;
        while (index <= last) : (index += 1) {
            const name = (index - first) % 2 == 0;
            if (name != self.isName(index)) return false;
            if (!name and !self.symbolAt(index, .dot)) return false;
        }
        // Words that are values, not columns.
        return !(first == last and (self.wordAt(first, "NULL") or self.wordAt(first, "TRUE") or self.wordAt(first, "FALSE")));
    }

    /// The text of a moved string since `start`: only the string itself says
    /// whether it is a day or has a time.
    fn keepDayText(self: *Self, start: usize, moved: Moved) Error!void {
        // (a parameter cannot be written twice)
        for (self.tokens[moved.first..moved.last]) |token_of| if (token_of.kind == .param) return;
        const resume_at = self.at;
        self.at = moved.first;
        defer self.at = resume_at;
        _ = try self.wrap(start, self.len, "left(", ", CASE WHEN length(");
        const from = self.len;
        const given = if (moved.call) try self.expression() else try self.multiplicative();
        try self.convert(.{ .start = from, .ty = given.ty }, .text);
        try self.put(") > 10 THEN 26 ELSE 10 END)");
    }

    /// `dates_as_text`: a date moved from a string leaves as a string. The
    /// terms of a set operation and stored rows keep the date: their columns
    /// need one type.
    fn selectItem(self: *Self, item: *Item, unify_columns: bool, dates_as_text: bool) Error!void {
        // An expression grouped by its folded text shows one of its values.
        const frame = &self.frames[self.frame];
        var folded = false;
        if (frame.grouped) for (frame.keys[0..frame.key_count]) |*key| {
            folded = folded or (key.folded and key.relation == no_relation and self.sameTokens(key.first, key.last, item.first, item.last));
        };
        frame.aggregate += @intFromBool(folded);
        var value = try self.expression();
        frame.aggregate -= @intFromBool(folded);
        if (folded) {
            _ = try self.wrap(value.start, self.len, "any_value(", ")");
            value.relation = no_relation;
        }
        if (self.token().kind != .end) return self.syntax();
        try self.outputValue(value);
        item.ty = value.ty;
        if (item.ty.shown_text) {
            item.ty.shown_text = false;
            if (dates_as_text) {
                const moved = self.moved;
                const whole = moved.first != 0 and moved.outer == item.first and moved.last == self.at;
                try self.convert(value, .text);
                if (whole) try self.keepDayText(value.start, moved);
                item.ty = .{ .class = .string };
            }
        }
        if (item.ty.class == .boolean) item.ty = .{ .class = .integer };
        if (item.ty.class == .timestamp) item.ty.class = .datetime;
        if (unify_columns) {
            // The terms of a recursive query must agree in type.
            if (item.ty.class == .integer) {
                _ = try self.wrap(value.start, self.len, "(", ")::bigint");
                item.ty.wide = true;
            } else if (item.ty.class == .string or item.ty.class == .enumeration or item.ty.class == .set) {
                _ = try self.wrap(value.start, self.len, "(", ")::text");
                item.ty.class = .string;
            } else if (item.ty.class == .decimal) _ = try self.wrap(value.start, self.len, "(", ")::numeric");
        }
        item.end = self.len;
    }

    /// A value as the client or an outer query sees it.
    fn outputValue(self: *Self, value: Expr) Error!void {
        switch (value.ty.class) {
            .boolean => try self.convert(value, .number),
            .timestamp => {
                const casts = [_][]const u8{ ")::timestamp", ")::timestamp(1)", ")::timestamp(2)", ")::timestamp(3)", ")::timestamp(4)", ")::timestamp(5)", ")::timestamp" };
                _ = try self.wrap(value.start, self.len, "(", casts[@intCast(@min(@max(value.ty.scale, 0), 6))]);
            },
            else => {},
        }
    }

    fn starItem(self: *Self, frame: *Frame, item: *Item, distinct: bool, folded: *bool) Error!void {
        var qualifier: Name = .{};
        const qualified = !self.isSymbol(.star);
        if (qualified) {
            try self.takeName(&qualifier);
            self.at += 1;
            if (self.isName(self.at)) {
                try self.takeName(&qualifier);
                self.at += 1;
            }
        }
        const relations = self.frameRelations(self.frame);
        // Instants are shown in the session's zone, so their star is
        // written out; a merged join keeps PostgreSQL's column order.
        var written = distinct;
        var merged = false;
        var matched = false;
        for (relations) |*relation| {
            if (qualified and !std.ascii.eqlIgnoreCase(relation.text(), qualifier.slice())) continue;
            matched = true;
            merged = merged or relation.merged;
            for (0..self.relationColumns(relation)) |index| {
                var column: model.Column = .{};
                self.relationColumn(relation, index, &column);
                if (column.ty.class == .timestamp) written = true;
            }
        }
        if (qualified and !matched) return self.fail(error.TableNotFound, "Unknown table '{s}'", .{qualifier.slice()});
        if (merged and !qualified) written = false;
        if (frame.grouped and !self.session.mode.only_full_group_by) written = true;
        if (!written) {
            if (qualified) {
                try self.putName(qualifier.slice());
                try self.put(".");
            }
            try self.put("*");
        }
        var count: usize = 0;
        item.start = self.len;
        for (relations) |*relation| {
            if (qualified and !std.ascii.eqlIgnoreCase(relation.text(), qualifier.slice())) continue;
            for (0..self.relationColumns(relation)) |index| {
                var column: model.Column = .{};
                self.relationColumn(relation, index, &column);
                var ty = column.ty;
                if (written) {
                    if (count != 0) try self.put(", ");
                    const start = self.len;
                    try self.putName(relation.text());
                    try self.put(".");
                    try self.putName(column.name);
                    if (frame.grouped and !self.session.mode.only_full_group_by) _ = try self.wrap(start, self.len, "any_value(", ")");
                    try self.outputValue(.{ .start = start, .ty = ty });
                    try self.put(" AS ");
                    try self.putName(column.name);
                    if (distinct and ty.class == .string and ty.collation == .insensitive) folded.* = true;
                }
                if (ty.class == .timestamp) ty.class = .datetime;
                try self.addColumn(column.name, ty);
                count += 1;
            }
        }
        item.end = self.len;
        if (count == 0 and written) return self.syntax();
    }

    /// SELECT DISTINCT over case-insensitive strings keeps one row per
    /// folded key: DISTINCT ON (lower(a), b).
    fn distinctOn(self: *Self, frame: *Frame, items_at: usize) Error!void {
        const from = self.len;
        try self.put("DISTINCT ON (");
        for (0..frame.item_count) |position| {
            const item = &self.items[frame.items + position];
            if (position != 0) try self.put(", ");
            if (item.star) {
                try self.starKeys(item);
                continue;
            }
            try self.distinctKey(item);
        }
        try self.put(") ");
        const made = self.len - from;
        if (made > self.temp.len) return self.fail(error.ProgramLimitExceeded, "the select list is too long", .{});
        @memcpy(self.temp[0..made], self.out[from..self.len]);
        self.len = from;
        try self.insertAt(items_at, self.temp[0..made]);
    }

    /// The columns of `*` or `t.*` as DISTINCT ON keys.
    fn starKeys(self: *Self, item: *const Item) Error!void {
        var qualifier: Name = .{};
        const qualified = item.last - item.first >= 3;
        if (qualified) try self.nameAt(item.last - 3, &qualifier);
        var count: usize = 0;
        for (self.frameRelations(self.frame)) |*relation| {
            if (qualified and !std.ascii.eqlIgnoreCase(relation.text(), qualifier.slice())) continue;
            for (0..self.relationColumns(relation)) |index| {
                var column: model.Column = .{};
                self.relationColumn(relation, index, &column);
                if (count != 0) try self.put(", ");
                count += 1;
                const start = self.len;
                try self.putName(relation.text());
                try self.put(".");
                try self.putName(column.name);
                if (column.ty.class == .string and column.ty.collation == .insensitive) _ = try self.wrap(start, self.len, "lower(", ")");
            }
        }
    }

    fn distinctKey(self: *Self, item: *const Item) Error!void {
        const start = self.len;
        const size = item.end - item.start;
        try self.put("(");
        if (size > self.out.len - self.len) return self.overflow();
        @memcpy(self.out[self.len..][0..size], self.out[item.start..item.end]);
        self.len += size;
        try self.put(")");
        if (item.ty.class == .string and item.ty.collation == .insensitive) _ = try self.wrap(start, self.len, "lower(", ")");
    }

    fn orderList(self: *Self, frame: *Frame, distinct: bool, folded_distinct: bool) Error!void {
        var stars = false;
        for (self.items[frame.items..][0..frame.item_count]) |*item| stars = stars or item.star;
        var count: usize = 0;
        while (true) : (count += 1) {
            if (count != 0) try self.put(", ");
            var not_null = false;
            const position: ?usize = if (self.token().kind == .number and self.orderEnds(self.at + 1)) blk: {
                const number = std.fmt.parseInt(usize, self.text(self.at), 10) catch return self.syntax();
                break :blk number;
            } else if (distinct) try self.selectedPosition(frame) else null;
            if (position) |number| {
                if (number == 0 or (!stars and number > frame.item_count)) return self.fail(error.ColumnNotFound, "Unknown column '{d}' in 'order clause'", .{number});
                self.at = self.orderEnd(self.at);
                if (distinct or stars) {
                    if (folded_distinct and !stars) try self.distinctKey(&self.items[frame.items + number - 1]) else try self.print("{d}", .{number});
                } else try self.orderKey(try self.substitute(&self.items[frame.items + number - 1]));
            } else {
                self.raw_keys = true;
                const key = self.expression();
                self.raw_keys = false;
                const expr = try key;
                if (expr.relation != no_relation) {
                    var column: model.Column = .{};
                    self.relationColumn(&self.relations[expr.relation], expr.column, &column);
                    not_null = column.not_null and !frame.rollup;
                }
                try self.orderKey(expr);
            }
            try self.direction(not_null);
            if (!self.takeSymbol(.comma)) break;
        }
    }

    pub fn orderKey(self: *Self, expr: Expr) Error!void {
        switch (expr.ty.class) {
            .string => if (expr.ty.collation != .binary and expr.literal == .none) try self.convert(expr, .folded),
            .enumeration => if (!self.stored) try self.convert(expr, .number),
            .boolean => {},
            else => {},
        }
    }

    fn orderEnds(self: *const Self, index: usize) bool {
        return self.symbolAt(index, .comma) or self.symbolAt(index, .rparen) or self.symbolAt(index, .semicolon) or self.tokens[index].kind == .end or
            self.wordAt(index, "ASC") or self.wordAt(index, "DESC") or self.wordAt(index, "LIMIT") or self.wordAt(index, "FOR") or self.wordAt(index, "LOCK");
    }

    fn orderEnd(self: *const Self, first: usize) usize {
        var depth: usize = 0;
        var index = first;
        while (index < self.token_count) : (index += 1) {
            if (depth == 0 and self.orderEnds(index)) break;
            if (self.symbolAt(index, .lparen)) depth += 1;
            if (self.symbolAt(index, .rparen)) depth -|= 1;
        }
        return index;
    }

    /// The select item an ORDER BY key of a DISTINCT query names or
    /// repeats (1-based); an error when it is neither.
    fn selectedPosition(self: *Self, frame: *Frame) Error!?usize {
        const first = self.at;
        const last = self.orderEnd(first);
        for (0..frame.item_count) |position| {
            const item = &self.items[frame.items + position];
            if (item.star) return null;
            if (item.alias != 0 and last == first + 1 and self.isName(first)) {
                var alias: Name = .{};
                var name: Name = .{};
                try self.nameAt(item.alias, &alias);
                try self.nameAt(first, &name);
                if (std.ascii.eqlIgnoreCase(alias.slice(), name.slice())) return position + 1;
            }
            if (self.sameTokens(first, last, item.first, item.last)) return position + 1;
            // `t.a` and `a` are the same column.
            if (last == first + 1 and item.last - item.first == 3 and self.sameTokens(first, last, item.last - 1, item.last)) return position + 1;
            if (last == first + 3 and item.last - item.first == 1 and self.sameTokens(last - 1, last, item.first, item.last)) return position + 1;
        }
        return self.fail(error.InvalidColumnReference, "Expression of ORDER BY clause is not in SELECT list; this is incompatible with DISTINCT", .{});
    }

    pub fn sameTokens(self: *const Self, a_first: usize, a_last: usize, b_first: usize, b_last: usize) bool {
        if (a_last - a_first != b_last - b_first) return false;
        for (0..a_last - a_first) |offset| {
            var a = self.text(a_first + offset);
            var b = self.text(b_first + offset);
            if (self.tokens[a_first + offset].kind == .quoted) a = a[1 .. a.len - 1];
            if (self.tokens[b_first + offset].kind == .quoted) b = b[1 .. b.len - 1];
            if (!std.ascii.eqlIgnoreCase(a, b)) return false;
        }
        return true;
    }

    /// `(PARTITION BY ... ORDER BY ... frame)` or a window's name.
    pub fn windowDefinition(self: *Self) Error!void {
        if (!self.isSymbol(.lparen)) {
            var name: Name = .{};
            try self.takeName(&name);
            return self.putName(name.slice());
        }
        self.at += 1;
        try self.put("(");
        if (self.isName(self.at) and !self.isWord("PARTITION") and !self.isWord("ORDER") and !self.isWord("ROWS") and !self.isWord("RANGE")) {
            var name: Name = .{};
            try self.takeName(&name);
            try self.putName(name.slice());
            try self.put(" ");
        }
        if (self.takeWords("PARTITION", "BY")) {
            try self.put("PARTITION BY ");
            while (true) {
                const key = try self.expression();
                try self.convert(key, if (key.ty.class == .string and key.ty.collation == .insensitive) .folded else .raw);
                if (!self.takeSymbol(.comma)) break;
                try self.put(", ");
            }
            try self.put(" ");
        }
        if (self.takeWords("ORDER", "BY")) {
            try self.put("ORDER BY ");
            while (true) {
                try self.orderKey(try self.expression());
                try self.direction(false);
                if (!self.takeSymbol(.comma)) break;
                try self.put(", ");
            }
            try self.put(" ");
        }
        // The frame's words are the same in both.
        while (!self.isSymbol(.rparen)) {
            const kind = self.token().kind;
            if (kind != .word and kind != .number) return self.syntax();
            try self.put(self.text(self.at));
            try self.put(" ");
            self.at += 1;
        }
        self.at += 1;
        try self.put(")");
    }

    // ---- FROM -----------------------------------------------------------

    pub fn tableReferences(self: *Self) Error!void {
        while (true) {
            try self.joinedTable();
            if (!self.takeSymbol(.comma)) return;
            try self.put(", ");
        }
    }

    fn joinedTable(self: *Self) Error!void {
        const first = self.relation_count;
        try self.tableFactor();
        while (true) {
            const natural = self.takeWord("NATURAL");
            var kind: []const u8 = undefined;
            var left = false;
            var right = false;
            if (self.takeWord("LEFT")) {
                _ = self.takeWord("OUTER");
                try self.expectWord("JOIN");
                kind = "LEFT JOIN ";
                left = true;
            } else if (self.takeWord("RIGHT")) {
                _ = self.takeWord("OUTER");
                try self.expectWord("JOIN");
                kind = "RIGHT JOIN ";
                right = true;
            } else if (self.takeWord("INNER") or self.takeWord("CROSS")) {
                try self.expectWord("JOIN");
                kind = "JOIN ";
            } else if (self.takeWord("JOIN") or self.takeWord("STRAIGHT_JOIN")) {
                kind = "JOIN ";
            } else {
                if (natural) return self.syntax();
                return;
            }
            const middle = self.len;
            const joined = self.relation_count;
            try self.tableFactor();
            if (right) for (self.relations[first..joined]) |*relation| {
                relation.outer = true;
            };
            if (left) for (self.relations[joined..self.relation_count]) |*relation| {
                relation.outer = true;
            };
            if (natural) {
                for (self.relations[first..self.relation_count]) |*relation| relation.merged = true;
                try self.insertAt(middle, kind);
                try self.insertAt(middle, " NATURAL ");
                continue;
            }
            if (self.takeWord("ON")) {
                try self.insertAt(middle, kind);
                try self.insertAt(middle, " ");
                try self.put(" ON ");
                try self.convert(try self.expression(), .boolean);
            } else if (self.takeWord("USING")) {
                for (self.relations[first..self.relation_count]) |*relation| relation.merged = true;
                try self.insertAt(middle, kind);
                try self.insertAt(middle, " ");
                try self.put(" USING (");
                try self.expectSymbol(.lparen);
                while (true) {
                    var name: Name = .{};
                    try self.takeName(&name);
                    // The catalog's spelling of the column.
                    if (self.resolve(null, name.slice())) |found| name = found.name;
                    try self.putName(name.slice());
                    if (!self.takeSymbol(.comma)) break;
                    try self.put(", ");
                }
                try self.expectSymbol(.rparen);
                try self.put(")");
            } else {
                if (left or right) return self.syntax();
                try self.insertAt(middle, " CROSS JOIN ");
            }
        }
    }

    fn takeAlias(self: *Self, out: *Name) Error!bool {
        if (self.takeWord("AS")) {
            if (self.token().kind == .string) {
                try self.nameAt(self.at, out);
                self.at += 1;
            } else try self.takeName(out);
            return true;
        }
        if (self.isName(self.at) and !self.reserved(self.at)) {
            try self.takeName(out);
            return true;
        }
        return false;
    }

    fn tableFactor(self: *Self) Error!void {
        try self.enter();
        defer self.depth -= 1;
        if (self.isSymbol(.lparen) and !self.queryAt(self.at)) {
            self.at += 1;
            try self.put("(");
            try self.tableReferences();
            try self.expectSymbol(.rparen);
            try self.put(")");
            return;
        }
        const lateral = self.takeWord("LATERAL");
        if (self.isSymbol(.lparen)) {
            // A parenthesised join may start with a derived table.
            const first = self.column_count;
            self.at += 1;
            try self.put(if (lateral) "LATERAL (" else "(");
            const outer = self.frame;
            // A derived table sees the outer queries, not its siblings.
            if (!lateral and outer != no_relation) self.frame = self.frames[outer].parent;
            const hidden = self.relation_count;
            try self.query(false);
            self.relation_count = hidden;
            self.frame = outer;
            try self.expectSymbol(.rparen);
            try self.put(")");
            var alias: Name = .{};
            if (!try self.takeAlias(&alias)) return self.fail(error.Syntax, "Every derived table must have its own alias", .{});
            try self.put(" AS ");
            try self.putName(alias.slice());
            const list = self.at;
            if (self.takeSymbol(.lparen)) {
                try self.put("(");
                while (true) {
                    var name: Name = .{};
                    try self.takeName(&name);
                    try self.putName(name.slice());
                    if (!self.takeSymbol(.comma)) break;
                    try self.put(", ");
                }
                try self.expectSymbol(.rparen);
                try self.put(")");
                try self.renameColumns(list, first);
            }
            const relation = try self.addRelation(alias.slice());
            relation.first = @intCast(first);
            relation.count = @intCast(self.column_count - first);
            return;
        }
        if (self.isWord("JSON_TABLE") and self.symbolAt(self.at + 1, .lparen)) return self.unsupported("JSON_TABLE");
        var table: TableName = .{};
        try self.takeTable(&table);
        // WITH queries come before tables.
        var cte: ?*const Cte = null;
        if (table.database.len == 0) {
            var index = self.cte_count;
            while (index != 0) {
                index -= 1;
                const candidate = &self.ctes[index];
                if (!std.ascii.eqlIgnoreCase(candidate.name[0..candidate.len], table.name.slice())) continue;
                cte = candidate;
                break;
            }
        }
        var first: usize = self.column_count;
        const information = cte == null and std.ascii.eqlIgnoreCase(if (table.database.len != 0) table.database.slice() else self.session.databaseName(), "information_schema");
        if (cte) |found| {
            first = found.first;
            try self.putName(found.name[0..found.len]);
        } else if (information) {
            try show.informationTable(self, table.name.slice());
        } else {
            if (table.slot == null) return self.noTable(&table);
            try self.putTable(&table);
        }
        if (self.isWord("PARTITION") and self.symbolAt(self.at + 1, .lparen)) return self.unsupported("PARTITION selection");
        var alias: Name = .{};
        if (try self.takeAlias(&alias)) {
            try self.put(" AS ");
            try self.putName(alias.slice());
        } else {
            alias = table.name;
            if (information) {
                try self.put(" AS ");
                try self.putName(alias.slice());
            }
        }
        const relation = try self.addRelation(alias.slice());
        if (cte) |found| {
            relation.first = found.first;
            relation.count = found.count;
        } else if (information) {
            relation.first = @intCast(first);
            relation.count = @intCast(self.column_count - first);
        } else relation.table = table.slot.?;
        // Index hints: the planner chooses.
        while (self.isWord("USE") or self.isWord("FORCE") or self.isWord("IGNORE")) {
            if (!self.wordAt(self.at + 1, "INDEX") and !self.wordAt(self.at + 1, "KEY")) break;
            self.at += 2;
            if (self.takeWord("FOR")) while (!self.isSymbol(.lparen)) {
                if (self.token().kind != .word) return self.syntax();
                self.at += 1;
            };
            if (!self.isSymbol(.lparen)) return self.syntax();
            self.at = try self.closing(self.at);
            _ = self.takeSymbol(.comma);
        }
    }

    // ---- assignments ----------------------------------------------------

    /// Converts the last expression to a column's type as INSERT and
    /// UPDATE store it: literals are read here (SQL_MODE decides what a
    /// bad one is), the rest is cast.
    pub fn assign(self: *Self, expr: Expr, column: *const model.Column) Error!void {
        try self.assignValue(expr, column);
        if (column.low == column.high or self.session.mode.strict or self.stored or column.auto_increment) return;
        // Outside strict mode an integer type stores its nearest value.
        const class = expr.ty.class;
        if (class == .null_value or class == .boolean or expr.literal == .boolean) return;
        if (class == .integer and column.low == std.math.minInt(i64) and column.high == std.math.maxInt(i64)) return;
        if (expr.literal == .number) {
            const number: ?i128 = std.fmt.parseInt(i128, self.text(expr.token), 10) catch null;
            if (number != null and number.? >= column.low and number.? <= column.high) return;
        }
        if (class == .param or class == .unknown) _ = try self.wrap(expr.start, self.len, "(", ")::numeric");
        try self.insertAt(expr.start, "mysql_clamp(");
        try self.print(", {d}, {d}, ", .{ column.low, column.high });
        try self.putString(column.name);
        try self.put(")");
    }

    fn assignValue(self: *Self, expr: Expr, column: *const model.Column) Error!void {
        const start = expr.start;
        const strict = self.session.mode.strict;
        const class = expr.ty.class;
        if (class == .param and column.stripped()) {
            _ = try self.wrap(start, self.len, "rtrim((", ")::text)");
            return;
        }
        if (class == .null_value or class == .param) return;
        switch (column.ty.class) {
            .integer, .decimal, .float => {
                if (expr.literal == .string) {
                    const value = std.mem.trim(u8, try self.stringAt(expr.token), " \t\r\n");
                    const whole = functions.prefixEnd(value) == value.len and value.len != 0;
                    if (!whole and strict) {
                        const kind = if (column.ty.class == .integer) "integer" else if (column.ty.class == .decimal) "decimal" else "double";
                        return self.fail(error.InvalidTextRepresentation, "Incorrect {s} value: '{s}' for column '{s}' at row 1", .{ kind, value[0..@min(value.len, 64)], column.name });
                    }
                    if (!whole) self.session.warn(1366, false, "Incorrect numeric value");
                    return self.convert(expr, .number);
                }
                if (class == .binary) {
                    // BIT and integer columns take 0b101 and x'0f'.
                    const found = self.tokens[expr.token];
                    if (found.kind == .hex or found.kind == .bits) {
                        const bytes = lexer.decodeBytes(found, self.source, &self.temp) catch return self.syntax();
                        if (bytes.len > 8) return self.fail(error.IntegerOverflow, "Out of range value for column '{s}' at row 1", .{column.name});
                        var number: u64 = 0;
                        for (bytes) |byte| number = (number << 8) | byte;
                        self.len = start;
                        return self.print("{d}", .{number});
                    }
                }
                if (class.textual() or class == .json) {
                    try self.convert(expr, .text);
                    _ = try self.wrap(start, self.len, if (strict and !self.stored) "mysql_num_strict(" else if (self.stored) "(" else "mysql_num(", if (self.stored) ")::numeric" else ")");
                    if (column.ty.class == .decimal) _ = try self.wrap(start, self.len, "(", ")::numeric");
                    return;
                }
                if (!class.number() and class != .unknown) try self.convert(expr, .number);
            },
            .string => {
                const char = column.stripped();
                if (expr.literal == .string) {
                    if (!char and (strict or column.length == 0)) return;
                    var value = try self.stringAt(expr.token);
                    if (char) {
                        // (stringAt's text is in `temp`, putString writes `out`)
                        value = std.mem.trimEnd(u8, value, " ");
                        self.len = start;
                        try self.putString(value);
                    }
                    if (strict or column.length == 0) return;
                    var count: usize = 0;
                    for (value) |byte| count += @intFromBool((byte & 0xc0) != 0x80);
                    if (count <= column.length) return;
                    self.session.warn(1265, false, "Data truncated for column");
                    return self.print("::varchar({d})", .{column.length});
                }
                if (class != .string and class != .unknown) try self.convert(expr, .text);
                if (char) _ = try self.wrap(start, self.len, "rtrim((", ")::text)");
                if (!strict and column.length != 0) {
                    _ = try self.wrap(start, self.len, "(", ")");
                    try self.print("::varchar({d})", .{column.length});
                }
            },
            .enumeration, .set => {
                if (expr.literal == .string) {
                    if (column.ty.class == .enumeration) {
                        _ = try self.labelLiteral(column.ty.domain, expr, self.len);
                        return;
                    }
                    return self.setLiteral(column.ty.domain, expr);
                }
                if (expr.literal == .number and column.ty.class == .enumeration) {
                    const position = std.fmt.parseInt(usize, self.text(expr.token), 10) catch 0;
                    const label = self.labelNumber(column.ty.domain, position) orelse return self.fail(error.InvalidTextRepresentation, "Data truncated for column '{s}' at row 1", .{column.name});
                    self.len = start;
                    try self.put("'");
                    try self.put(label);
                    return self.put("'");
                }
                try self.convert(expr, .text);
            },
            .date, .datetime, .timestamp, .time => {
                const target: Target = switch (column.ty.class) {
                    .date => .date,
                    .datetime => .datetime,
                    .timestamp => .timestamp,
                    else => .time,
                };
                if (expr.literal == .number and column.ty.class != .time) {
                    const value = self.text(expr.token);
                    const parsed = dates.parse(value) orelse if (std.mem.eql(u8, value, "0")) dates.DateTime{} else return self.fail(error.InvalidDatetimeFormat, "Incorrect {s} value: '{s}' for column '{s}' at row 1", .{ if (target == .date) "date" else "datetime", value, column.name });
                    var buffer: [48]u8 = undefined;
                    var writer: dates.Writer = .{ .buffer = &buffer };
                    dates.writeDateTime(&writer, &parsed);
                    self.len = start;
                    return self.print("'{s}'", .{writer.slice()});
                }
                if (expr.literal == .string and column.ty.class != .time) {
                    const value = try self.stringAt(expr.token);
                    if (dates.parse(value)) |parsed| {
                        if (parsed.zero() and strict and self.session.mode.no_zero_date)
                            return self.fail(error.InvalidDatetimeFormat, "Incorrect {s} value: '{s}' for column '{s}' at row 1", .{ if (target == .date) "date" else "datetime", value[0..@min(value.len, 64)], column.name });
                    } else {
                        if (strict) return self.fail(error.InvalidDatetimeFormat, "Incorrect {s} value: '{s}' for column '{s}' at row 1", .{ if (target == .date) "date" else "datetime", value[0..@min(value.len, 64)], column.name });
                        self.session.warn(1264, false, "Incorrect date value replaced by the zero date");
                        self.len = start;
                        return self.put("'-infinity'");
                    }
                }
                if (class.temporal() and column.ty.class == .timestamp) {
                    if (class != .timestamp) _ = try self.wrap(start, self.len, "(", ")::timestamptz");
                    return;
                }
                try self.convert(expr, target);
            },
            // BOOLEAN of a table PostgreSQL made: MySQL clients send 0 and 1.
            .boolean => if (expr.literal != .string and class != .unknown) try self.convert(expr, .boolean),
            .json => {
                if (expr.literal == .string) return;
                if (class.textual()) {
                    try self.convert(expr, .text);
                    _ = try self.wrap(start, self.len, "(", ")::jsonb");
                } else try self.convert(expr, .json);
            },
            .binary => {
                if (class == .integer or class == .decimal or class == .float or class == .boolean) {
                    try self.convert(expr, .text);
                    _ = try self.wrap(start, self.len, "convert_to(", ", 'UTF8')");
                } else try self.convert(expr, .binary);
            },
            else => if (class == .boolean) try self.convert(expr, .number),
        }
    }

    /// A SET literal in the type's own order, without repeats.
    fn setLiteral(self: *Self, domain: u32, expr: Expr) Error!void {
        const value = try self.stringAt(expr.token);
        const from = self.len;
        try self.put("'");
        var count: usize = 0;
        var labels = self.labelsOf(domain);
        while (labels.next()) |label| {
            var parts = std.mem.splitScalar(u8, value, ',');
            while (parts.next()) |part| {
                if (!std.ascii.eqlIgnoreCase(part, label)) continue;
                if (count != 0) try self.put(",");
                try self.put(label);
                count += 1;
                break;
            }
        }
        try self.put("'");
        // Every member must be a label; the domain's CHECK refuses others.
        var given: usize = 0;
        var parts = std.mem.splitScalar(u8, value, ',');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            var known = false;
            var again = self.labelsOf(domain);
            while (again.next()) |label| known = known or std.ascii.eqlIgnoreCase(part, label);
            if (!known) {
                self.len = from;
                return;
            }
            given += 1;
        }
        _ = try self.moveInto(expr.start, from, from);
    }

    // ---- statements -----------------------------------------------------

    /// Translates `source` whole. The caller reads `kind` and `steps`.
    pub fn translate(self: *Self) Error!void {
        const mode = &self.session.mode;
        self.token_count = lexer.tokenize(self.source, !mode.no_backslash_escapes, mode.ansi_quotes, &self.tokens, &self.fail_at) catch |err| {
            if (err == error.ProgramLimitExceeded) return self.fail(error.ProgramLimitExceeded, "the statement has more than {d} tokens", .{token_capacity});
            const rest = self.source[@min(self.fail_at, self.source.len)..];
            return self.fail(error.Syntax, "near '{s}'", .{rest[0..@min(rest.len, 80)]});
        };
        if (self.token_count == 0 or self.atEnd()) return self.fail(error.Syntax, "Query was empty", .{});
        for (self.tokens[0..self.token_count -| 1]) |found| {
            if (found.kind == .symbol and found.symbol == .semicolon) return self.fail(error.Syntax, "one statement at a time is run here; multi-statements are split by the protocol", .{});
        }
        if (self.queryAt(0)) {
            try self.query(true);
            try self.expectEnd();
            if (self.count_only) {
                try self.insertAt(0, "SELECT count(*) FROM (");
                try self.put(") AS \"$count\"");
            }
            return self.endStep(if (self.count_only) .count else .main);
        }
        self.writes = self.isWord("INSERT") or self.isWord("REPLACE") or self.isWord("UPDATE") or self.isWord("DELETE") or self.isWord("CREATE");
        if (self.isWord("INSERT") or self.isWord("REPLACE")) return dml.insert(self);
        if (self.isWord("UPDATE")) return dml.update(self);
        if (self.isWord("DELETE")) return dml.delete(self);
        if (try show.statement(self)) return;
        if (try ddl.statement(self)) return;
        return self.syntax();
    }
};
