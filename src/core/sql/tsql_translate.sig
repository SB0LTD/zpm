//! T-SQL statements as the engine's SQL (Layer 0, tsql lane).
//!
//! One statement of a batch is read token by token and written, in one
//! pass, as the PostgreSQL statement with the same meaning. Nothing is kept
//! between statements: a variable is written as a literal of its type, so
//! the engine plans the statement SQL Server would.
//!
//! What only the operands' types decide (is `+` a sum or a concatenation?
//! do two strings differ in case only?) is written as a `tsql_*` form, which
//! the binder resolves (binder.sig, tsqlForm). What needs SQL Server's own
//! rules for a value is a function of tsql_functions.sig.
//!
//! `Host` answers for the session: variables, tables and their columns
//! (tsql_runner.sig, Host). Statements are read here; control flow,
//! variables and procedures are the runner's.
const std = @import("std");
const lexer = @import("tsql_lexer.sig");
const tsql_types = @import("tsql_types.sig");
const catalog = @import("tsql_catalog.sig");
const ddl = @import("tsql_ddl.sig");
const Lexer = lexer.Lexer;
const Token = lexer.Token;

pub const Error = tsql_types.Error || error{
    /// `Translator.detail` says what.
    Unsupported,
    UndeclaredVariable,
    StatementTooDeep,
    TooManyItems,
};

/// Output text: a caller's buffer, never cut silently.
pub const Out = struct {
    bytes: []u8,
    len: usize = 0,

    pub fn text(self: *const Out) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn raw(self: *Out, value: []const u8) error{OutputFull}!void {
        if (value.len > self.bytes.len - self.len) return error.OutputFull;
        @memcpy(self.bytes[self.len..][0..value.len], value);
        self.len += value.len;
    }

    /// A token, apart from the one before it.
    pub fn put(self: *Out, value: []const u8) error{OutputFull}!void {
        if (self.len != 0 and self.bytes[self.len - 1] != ' ') try self.raw(" ");
        try self.raw(value);
    }

    pub fn print(self: *Out, comptime format: []const u8, args: anytype) error{OutputFull}!void {
        const written = std.fmt.bufPrint(self.bytes[self.len..], format, args) catch return error.OutputFull;
        self.len += written.len;
    }

    pub fn insert(self: *Out, at: usize, value: []const u8) error{OutputFull}!void {
        if (value.len > self.bytes.len - self.len) return error.OutputFull;
        std.mem.copyBackwards(u8, self.bytes[at + value.len .. self.len + value.len], self.bytes[at..self.len]);
        @memcpy(self.bytes[at..][0..value.len], value);
        self.len += value.len;
    }

    /// The text from `mark` on moves before the text from `at` on, a space
    /// between them.
    pub fn moveBefore(self: *Out, at: usize, mark: usize) error{OutputFull}!void {
        if (self.bytes[at] != ' ' and self.bytes[self.len - 1] != ' ') try self.raw(" ");
        std.mem.rotate(u8, self.bytes[at..self.len], mark - at);
    }

    /// `"name"`, its quotes doubled.
    pub fn name(self: *Out, value: []const u8) error{OutputFull}!void {
        try self.put("\"");
        for (value) |byte| {
            if (byte == '"') try self.raw("\"\"") else try self.raw(&.{byte});
        }
        try self.raw("\"");
    }

    /// `'value'`, its quotes doubled.
    pub fn string(self: *Out, value: []const u8) error{OutputFull}!void {
        try self.put("'");
        for (value) |byte| {
            if (byte == '\'') try self.raw("''") else try self.raw(&.{byte});
        }
        try self.raw("'");
    }

    /// Prints through a writer over the free bytes.
    pub fn advance(self: *Out, writer: *const std.Io.Writer) void {
        self.len += writer.end;
    }
};

/// The name result columns without one carry; the runner sends them empty.
pub const no_name = "(no column name)";
pub const name_bytes = 256;
const max_items = 1024;
const max_ctes = 32;
const max_sources = 64;
const max_depth = 64;

/// An object's name, `database.schema.name`; empty parts were not written.
pub const Object = struct {
    database: []const u8 = "",
    schema: []const u8 = "",
    name: []const u8 = "",
    /// `@name`: a table variable.
    variable: bool = false,
};

pub const NameBuffer = [3][name_bytes]u8;

/// What the last value expression was, where the operators around it care.
const Shape = enum {
    other,
    /// A numeric constant that is neither 0 nor 1 (never a bit).
    number,
    /// 0 or 1.
    digit,
    datetime,
};

const Item = struct {
    /// The alias, or the column's own name; `.eof` for none.
    label: Token = .{},
    expression: usize = 0,
    /// Safe and cheap to write a second time (ORDER BY its alias).
    simple: bool = false,
    star: bool = false,
};

const Source = struct {
    /// The name columns are qualified with, in the output's bytes.
    alias_start: usize = 0,
    alias_len: usize = 0,
    table: ?usize = null,
    /// A WITH entry, by index.
    cte: ?usize = null,
};

const Cte = struct { name: Token = .{}, body: usize = 0, base: ?usize = null };

/// What a statement did, for the runner.
pub const Outcome = struct {
    /// SELECT @a = ...: this many targets (Translator.targets).
    targets: usize = 0,
    /// SELECT ... INTO: result identities are off, and rows are counted.
    into: bool = false,
    /// The table an INSERT writes, for SCOPE_IDENTITY().
    inserted: ?usize = null,
    /// The statement returns rows to the client.
    rows: bool = false,
};

pub const max_targets = 64;
/// Engine statements one T-SQL definition can take.
pub const max_steps = 512;
pub const TypeText = struct { bytes: [ddl.type_bytes]u8 = undefined, len: usize = 0 };

pub fn Translator(comptime Host: type) type {
    return struct {
        const Self = @This();
        pub const Ddl = ddl.Ddl(Self);

        host: *Host,
        lx: Lexer,
        out: *Out,
        /// The object or feature an error names.
        detail: []const u8 = "",
        detail_bytes: [160]u8 = undefined,
        depth: usize = 0,
        shape: Shape = .other,
        items: [max_items]Item = undefined,
        item_count: usize = 0,
        ctes: [max_ctes]Cte = undefined,
        cte_count: usize = 0,
        sources: [max_sources]Source = undefined,
        source_count: usize = 0,
        /// Variables SELECT assigns, by token.
        targets: [max_targets]Token = undefined,
        target_count: usize = 0,
        allow_targets: bool = false,
        /// Sized `sys` types the statement names (made before it runs).
        needs: [32]tsql_types.Spec = undefined,
        need_count: usize = 0,
        /// The first item of the select list is a comparison key.
        key_items: bool = false,
        /// The select list feeds FOR JSON: nested JSON stays JSON.
        json_items: bool = false,
        /// Add the first source's row address to the select list, named so.
        address: bool = false,
        /// UPDLOCK / XLOCK, READPAST and NOWAIT on a source of this statement.
        lock: bool = false,
        skip_locked: bool = false,
        no_wait: bool = false,
        /// An aggregate, DISTINCT or GROUP BY was written: no row to lock.
        aggregated: bool = false,
        /// The last subquery ended in FOR XML ... TYPE.
        xml_type: bool = false,
        /// The only table the block just written read (null: not one).
        last_table: ?usize = null,
        /// SELECT ... INTO wrote a CREATE TABLE AS, there.
        into: bool = false,
        into_start: usize = 0,
        into_length: usize = 0,
        /// Where the select items of the query just written end: they stay
        /// in `items` above item_count until the next list is read.
        derived_end: usize = 0,
        /// The block just written read more than one source.
        joined: bool = false,
        /// The WITH entry whose rows an UPDATE or DELETE addresses.
        addressed: ?usize = null,
        /// inserted. and deleted. name the row's images (OUTPUT).
        images: bool = false,
        /// The image this statement's rows do not have.
        no_image: []const u8 = "",
        /// Where each engine statement but the last ends in `out` (step).
        steps: [max_steps]u32 = undefined,
        step_count: usize = 0,
        /// The T-SQL statement's first byte.
        statement_start: usize = 0,
        /// The columns of a CREATE TABLE (tsql_ddl.sig).
        fields: [ddl.max_fields]ddl.Field = undefined,
        field_count: usize = 0,
        /// Its computed columns' types, once asked.
        computed_types: [ddl.max_computed]TypeText = undefined,
        computed_count: usize = 0,
        computed_next: usize = 0,
        definition_bytes: [4096]u8 = undefined,
        /// The FROM clause an UPDATE or DELETE reads its rows from.
        from_position: usize = 0,
        /// FOR BROWSE: the client asks where the columns come from.
        browse: bool = false,

        // ---- small helpers --------------------------------------------------

        /// A new statement, read from `position` of `text`; the tables keep
        /// what they held, their counts say it is nothing.
        pub fn begin(self: *Self, host: *Host, out: *Out, text: []const u8, position: usize) void {
            self.host = host;
            self.out = out;
            self.lx = .{ .source = text, .position = position };
            self.detail = "";
            self.depth = 0;
            self.shape = .other;
            self.item_count = 0;
            self.cte_count = 0;
            self.source_count = 0;
            self.target_count = 0;
            self.allow_targets = false;
            self.need_count = 0;
            self.key_items = false;
            self.json_items = false;
            self.address = false;
            self.lock = false;
            self.skip_locked = false;
            self.no_wait = false;
            self.aggregated = false;
            self.xml_type = false;
            self.last_table = null;
            self.into = false;
            self.into_start = 0;
            self.into_length = 0;
            self.derived_end = 0;
            self.joined = false;
            self.addressed = null;
            self.images = false;
            self.no_image = "";
            self.step_count = 0;
            self.statement_start = position;
            self.field_count = 0;
            self.computed_count = 0;
            self.computed_next = 0;
            self.from_position = 0;
            self.browse = false;
        }

        pub fn source(self: *const Self) []const u8 {
            return self.lx.source;
        }

        pub fn put(self: *Self, value: []const u8) Error!void {
            try self.out.put(value);
        }

        /// Ends one engine statement; another follows.
        pub fn step(self: *Self) Error!void {
            if (self.step_count == max_steps) return error.TooManyItems;
            self.steps[self.step_count] = @intCast(self.out.len);
            self.step_count += 1;
        }

        pub fn unsupported(self: *Self, what: []const u8) Error {
            const length = @min(what.len, self.detail_bytes.len);
            @memcpy(self.detail_bytes[0..length], what[0..length]);
            self.detail = self.detail_bytes[0..length];
            return error.Unsupported;
        }

        pub fn enter(self: *Self) Error!void {
            if (self.depth == max_depth) return error.StatementTooDeep;
            self.depth += 1;
        }

        pub fn leave(self: *Self) void {
            self.depth -= 1;
        }

        pub fn peek(self: *Self) Error!Token {
            return self.lx.peek();
        }

        pub fn peekIs(self: *Self, wanted: []const u8) Error!bool {
            return (try self.lx.peek()).is(self.lx.source, wanted);
        }

        pub fn peekSymbol(self: *Self, wanted: []const u8) Error!bool {
            return (try self.lx.peek()).symbol(self.lx.source, wanted);
        }

        fn wrap(self: *Self, start: usize, prefix: []const u8, suffix: []const u8) Error!void {
            try self.out.insert(start, prefix);
            try self.out.put(suffix);
        }

        /// Writes the text at lexer position `position` through `writer`
        /// and comes back.
        fn again(self: *Self, position: usize, comptime writer: fn (*Self) Error!void) Error!void {
            const saved = self.lx.position;
            self.lx.position = position;
            defer self.lx.position = saved;
            try writer(self);
        }

        pub fn need(self: *Self, spec: tsql_types.Spec) Error!void {
            if (!spec.needsSys()) return;
            for (self.needs[0..self.need_count]) |*known| if (known.kind == spec.kind and known.length == spec.length) return;
            if (self.need_count == self.needs.len) return error.TooManyItems;
            self.needs[self.need_count] = spec;
            self.need_count += 1;
        }

        pub fn valueType(self: *Self, spec: tsql_types.Spec) Error!void {
            try self.put("");
            var writer: std.Io.Writer = .fixed(self.out.bytes[self.out.len..]);
            spec.writeValue(&writer) catch return error.OutputFull;
            self.out.advance(&writer);
        }

        pub fn columnType(self: *Self, spec: tsql_types.Spec) Error!void {
            try self.need(spec);
            try self.put("");
            var writer: std.Io.Writer = .fixed(self.out.bytes[self.out.len..]);
            spec.writeColumn(&writer) catch return error.OutputFull;
            self.out.advance(&writer);
        }

        // ---- names ----------------------------------------------------------

        /// Reads `[server.][database.][schema.]name`, `database..name`,
        /// `..name` or `@name`.
        pub fn object(self: *Self, buffer: *NameBuffer) Error!Object {
            const src = self.lx.source;
            var parts: [4][]const u8 = undefined;
            var count: usize = 0;
            var token = try self.lx.next();
            if (token.kind == .variable) return .{ .name = token.text(src)[1..], .variable = true };
            while (true) {
                if (count == parts.len) return error.Syntax;
                if (count == 3) return self.unsupported("a linked server name");
                if (token.symbol(src, ".")) {
                    // `a..b`, `..b`: the part between is the default one.
                    parts[count] = "";
                    count += 1;
                    token = try self.lx.next();
                    continue;
                }
                parts[count] = try lexer.nameOf(token, src, &buffer[count]);
                count += 1;
                if (!try self.lx.takeSymbol(".")) break;
                token = try self.lx.next();
            }
            return .{
                .database = if (count > 2) parts[count - 3] else "",
                .schema = if (count > 1) parts[count - 2] else "",
                .name = parts[count - 1],
            };
        }

        pub fn temporary(name: Object) bool {
            return name.variable or (name.name.len != 0 and name.name[0] == '#');
        }

        /// The database part must be this one (or tempdb, for a #table).
        pub fn checkDatabase(self: *Self, name: Object) Error!void {
            if (name.database.len == 0 or std.ascii.eqlIgnoreCase(name.database, self.host.database())) return;
            if (std.ascii.eqlIgnoreCase(name.database, "tempdb") and temporary(name)) return;
            return self.unsupported("a table of another database");
        }

        /// The stored table's index, if there is such a table.
        pub fn lookup(self: *Self, name: Object) ?usize {
            var buffer: [name_bytes + 2]u8 = undefined;
            return self.host.table(if (name.schema.len == 0 or temporary(name)) null else name.schema, storedName(name, &buffer));
        }

        /// A table variable is the temporary table `#@name`, a #table keeps
        /// its name in lower case.
        fn storedName(name: Object, buffer: *[name_bytes + 2]u8) []const u8 {
            if (!temporary(name)) return name.name;
            var used: usize = 0;
            if (name.variable) {
                buffer[0..2].* = "#@".*;
                used = 2;
            }
            const length = @min(name.name.len, name_bytes);
            for (name.name[0..length]) |byte| {
                buffer[used] = std.ascii.toLower(byte);
                used += 1;
            }
            return buffer[0..used];
        }

        pub fn schemaName(self: *Self, name: []const u8) Error!void {
            if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "dbo")) return self.put("\"public\"");
            try self.out.name(name);
        }

        /// The table as the engine names it: its schema, and its name in the
        /// letters it was made with.
        pub fn tableName(self: *Self, name: Object) Error!void {
            try self.checkDatabase(name);
            var buffer: [name_bytes + 2]u8 = undefined;
            const stored = storedName(name, &buffer);
            if (temporary(name)) return self.out.name(stored);
            try self.schemaName(name.schema);
            try self.out.raw(".");
            const known = if (self.lookup(name)) |table| self.host.tableName(table) else stored;
            try self.bareName(known);
        }

        /// `"name"` right after the text before it.
        pub fn bareName(self: *Self, name: []const u8) Error!void {
            try self.out.raw("\"");
            for (name) |byte| {
                if (byte == '"') try self.out.raw("\"\"") else try self.out.raw(&.{byte});
            }
            try self.out.raw("\"");
        }

        /// A column of `table` in the letters it was made with.
        pub fn columnName(self: *Self, table: ?usize, token: Token) Error!void {
            var buffer: [name_bytes]u8 = undefined;
            const wanted = try lexer.nameOf(token, self.lx.source, &buffer);
            if (table) |known| {
                var index: usize = 0;
                while (self.host.column(known, index)) |column| : (index += 1) {
                    if (std.ascii.eqlIgnoreCase(column.name, wanted)) return self.out.name(column.name);
                }
            }
            try self.out.name(wanted);
        }

        pub fn identifier(self: *Self) Error!Token {
            const token = try self.lx.next();
            if (token.kind != .word and token.kind != .quoted) return error.Syntax;
            return token;
        }

        /// `(a, b, c)` over the columns of `table`.
        pub fn columnList(self: *Self, table: ?usize) Error!void {
            try self.lx.expectSymbol("(");
            try self.put("(");
            while (true) {
                var token = try self.identifier();
                while (try self.lx.takeSymbol(".")) token = try self.identifier();
                try self.columnName(table, token);
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
            try self.lx.expectSymbol(")");
            try self.put(")");
        }

        // ---- values ---------------------------------------------------------

        /// A value: operators of one precedence level at a time, so that a
        /// form can enclose its whole left operand.
        pub fn expression(self: *Self) Error!void {
            try self.enter();
            defer self.leave();
            const start = self.out.len;
            try self.term();
            while (true) {
                const token = try self.lx.peek();
                const src = self.lx.source;
                const plus = token.symbol(src, "+");
                const minus = token.symbol(src, "-");
                if (plus or minus) {
                    _ = try self.lx.next();
                    const left = self.shape;
                    const mark = self.out.len;
                    try self.term();
                    const right = self.shape;
                    if (left != .other and left != .datetime and right != .other and right != .datetime) {
                        try self.out.insert(mark, if (plus) " +" else " -");
                        self.shape = .number;
                    } else {
                        try self.out.insert(mark, " ,");
                        try self.wrap(start, if (plus) " tsql_add (" else " tsql_sub (", ")");
                        self.shape = .other;
                    }
                } else if (token.symbol(src, "&") or token.symbol(src, "|") or token.symbol(src, "^")) {
                    _ = try self.lx.next();
                    try self.put(if (token.symbol(src, "^")) "#" else token.text(src));
                    try self.term();
                    self.shape = .other;
                } else return;
            }
        }

        fn term(self: *Self) Error!void {
            const start = self.out.len;
            try self.factor();
            while (true) {
                const token = try self.lx.peek();
                const src = self.lx.source;
                if (token.symbol(src, "/")) {
                    _ = try self.lx.next();
                    const mark = self.out.len;
                    try self.factor();
                    try self.out.insert(mark, " ,");
                    try self.wrap(start, " tsql_div (", ")");
                } else if (token.symbol(src, "*") or token.symbol(src, "%")) {
                    _ = try self.lx.next();
                    try self.put(token.text(src));
                    try self.factor();
                } else return;
                self.shape = .other;
            }
        }

        fn factor(self: *Self) Error!void {
            const token = try self.lx.peek();
            const src = self.lx.source;
            if (token.symbol(src, "-") or token.symbol(src, "~") or token.symbol(src, "+")) {
                _ = try self.lx.next();
                if (!token.symbol(src, "+")) try self.put(token.text(src));
                try self.enter();
                defer self.leave();
                try self.factor();
                if (self.shape == .digit) self.shape = .number;
                return;
            }
            try self.primary();
            while (true) {
                if (try self.lx.take("COLLATE")) {
                    const name = try self.identifier();
                    if (caseSensitive(name.text(src))) try self.put("COLLATE \"C\"");
                } else if (try self.peekIs("AT") and (try self.lx.second()).is(src, "TIME")) {
                    _ = try self.lx.next();
                    try self.lx.expect("TIME");
                    try self.lx.expect("ZONE");
                    try self.put("AT TIME ZONE");
                    try self.zoneName();
                    self.shape = .other;
                } else return;
            }
        }

        pub fn caseSensitive(name: []const u8) bool {
            const plain = std.mem.trim(u8, name, "[]\"");
            return std.ascii.findIgnoreCase(plain, "_CS") != null or std.ascii.findIgnoreCase(plain, "_BIN") != null;
        }

        /// A time zone: Windows' names as the IANA zones they stand for.
        fn zoneName(self: *Self) Error!void {
            const token = try self.lx.peek();
            const mark = self.out.len;
            try self.primary();
            if (token.kind != .string and token.kind != .variable) return;
            const written = std.mem.trim(u8, self.out.bytes[mark..self.out.len], " '");
            for (windows_zones) |zone| if (std.ascii.eqlIgnoreCase(zone[0], written)) {
                self.out.len = mark;
                return self.out.string(zone[1]);
            };
        }

        fn queryStart(self: *Self) Error!bool {
            var look = self.lx;
            var token = try look.next();
            while (token.symbol(look.source, "(")) token = try look.next();
            return token.is(look.source, "SELECT") or token.is(look.source, "WITH");
        }

        fn primary(self: *Self) Error!void {
            const src = self.lx.source;
            const token = try self.lx.next();
            self.shape = .other;
            switch (token.kind) {
                .string => {
                    const raw = token.text(src);
                    return self.put(if (token.national) raw[1..] else raw);
                },
                .integer => {
                    const raw = token.text(src);
                    self.shape = if (std.mem.eql(u8, raw, "0") or std.mem.eql(u8, raw, "1")) .digit else .number;
                    return self.put(raw);
                },
                .decimal => return self.decimal(token.text(src)),
                .binary => return self.binary(token.text(src)[2..]),
                .variable => {
                    try self.put("");
                    return self.host.variable(token.text(src)[1..], self.out);
                },
                .system => {
                    try self.put("");
                    return self.host.system(token.text(src)[2..], self.out);
                },
                .symbol => {
                    if (!token.symbol(src, "(")) return error.Syntax;
                    if (try self.queryStart()) return self.subquery();
                    try self.put("(");
                    try self.expression();
                    try self.lx.expectSymbol(")");
                    try self.put(")");
                    self.shape = .other;
                    return;
                },
                .word => {
                    if (token.is(src, "NULL")) return self.put("NULL");
                    if (token.is(src, "DEFAULT")) return self.put("DEFAULT");
                    if (token.is(src, "NEXT") and try self.peekIs("VALUE")) return self.nextValue();
                    if (token.is(src, "CASE")) return self.caseExpression();
                    if (try self.peekSymbol("(")) return self.function(token);
                    if (token.is(src, "CURRENT_TIMESTAMP")) {
                        self.shape = .datetime;
                        return self.put(now3);
                    }
                    for ([_][]const u8{ "CURRENT_USER", "SESSION_USER", "USER", "SYSTEM_USER" }) |known| if (token.is(src, known)) return self.put("CAST(CURRENT_USER AS text)");
                    if (token.is(src, "$action")) return self.put("merge_action()");
                    if (lexer.isReserved(token.text(src))) return error.Syntax;
                },
                .quoted => if (try self.peekSymbol("(")) return self.function(token),
                .eof => return error.Syntax,
            }
            try self.nameChain(token);
        }

        /// NEXT VALUE FOR sequence.
        fn nextValue(self: *Self) Error!void {
            _ = try self.lx.next();
            try self.lx.expect("FOR");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.checkDatabase(name);
            try self.put("nextval ( CAST (");
            try self.quotedObject(name, self.host.sequence(name.schema, name.name) orelse name.name);
            try self.put("AS regclass ) )");
        }

        /// `'"schema"."stored"'`: a name for a regclass cast.
        pub fn quotedObject(self: *Self, name: Object, stored: []const u8) Error!void {
            var bytes: [name_bytes * 4]u8 = undefined;
            var text: Out = .{ .bytes = &bytes };
            if (!temporary(name)) {
                try text.name(if (name.schema.len == 0 or std.ascii.eqlIgnoreCase(name.schema, "dbo")) "public" else name.schema);
                try text.raw(".");
            }
            try text.raw("\"");
            for (stored) |byte| {
                if (byte == '"') try text.raw("\"\"") else try text.raw(&.{byte});
            }
            try text.raw("\"");
            try self.out.string(text.text());
        }

        /// `column`, `table.column`, `schema.table.column` (written without
        /// the schema: the engine's columns are qualified by the item) or a
        /// `schema.function(...)` call.
        fn nameChain(self: *Self, first: Token) Error!void {
            const src = self.lx.source;
            var tokens: [4]Token = undefined;
            tokens[0] = first;
            var count: usize = 1;
            while (try self.lx.takeSymbol(".")) {
                if (count == tokens.len) return error.Syntax;
                tokens[count] = try self.lx.next();
                if (tokens[count].kind != .word and tokens[count].kind != .quoted) return error.Syntax;
                count += 1;
            }
            var buffer: [name_bytes]u8 = undefined;
            if (count > 1 and try self.peekSymbol("(")) {
                const schema = try lexer.nameOf(tokens[count - 2], src, &buffer);
                if (std.ascii.eqlIgnoreCase(schema, "sys")) return self.unsupported("a function of schema sys");
                try self.schemaName(schema);
                try self.out.raw(".");
                try self.bareName(try lexer.nameOf(tokens[count - 1], src, &buffer));
                return self.arguments(.{});
            }
            if (count > 1) {
                try self.out.name(try lexer.nameOf(tokens[count - 2], src, &buffer));
                try self.out.raw(".");
                return self.bareName(try lexer.nameOf(tokens[count - 1], src, &buffer));
            }
            try self.out.name(try lexer.nameOf(first, src, &buffer));
        }

        fn decimal(self: *Self, raw: []const u8) Error!void {
            self.shape = .number;
            if (raw[0] == '$') {
                try self.put("CAST('");
                try self.out.raw(raw[1..]);
                return self.out.raw("' AS numeric(19, 4))");
            }
            if (std.mem.indexOfAny(u8, raw, "eE") != null) {
                try self.put("CAST('");
                try self.out.raw(raw);
                return self.out.raw("' AS double precision)");
            }
            try self.put(raw);
        }

        fn binary(self: *Self, digits: []const u8) Error!void {
            try self.put("CAST('\\x");
            if (digits.len % 2 == 1) try self.out.raw("0");
            try self.out.raw(digits);
            try self.out.raw("' AS bytea)");
        }

        /// `(SELECT ...)` after its "(".
        fn subquery(self: *Self) Error!void {
            const start = self.out.len;
            const key = self.key_items;
            self.key_items = false;
            defer self.key_items = key;
            try self.put("(");
            self.xml_type = false;
            try self.query();
            const typed = self.xml_type;
            self.xml_type = false;
            try self.lx.expectSymbol(")");
            try self.put(")");
            self.shape = .other;
            // `(SELECT ... FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)')`
            if (typed and try self.peekSymbol(".") and (try self.lx.second()).is(self.lx.source, "value")) {
                _ = try self.lx.next();
                _ = try self.lx.next();
                try self.lx.expectSymbol("(");
                _ = try self.lx.skipGroup();
                try self.wrap(start, " tsql_unescape (", ")");
            }
        }

        fn caseExpression(self: *Self) Error!void {
            try self.enter();
            defer self.leave();
            var operand: ?usize = null;
            if (!try self.peekIs("WHEN")) {
                // Written again before every WHEN value: the forms compare
                // each pair by its own types.
                operand = self.lx.position;
                const mark = self.out.len;
                try self.expression();
                self.out.len = mark;
            }
            try self.put("CASE");
            while (try self.lx.take("WHEN")) {
                try self.put("WHEN");
                if (operand) |position| {
                    try self.put("tsql_eq (");
                    try self.again(position, expression);
                    try self.put(",");
                    try self.expression();
                    try self.put(")");
                } else try self.condition();
                try self.lx.expect("THEN");
                try self.put("THEN");
                try self.expression();
            }
            if (try self.lx.take("ELSE")) {
                try self.put("ELSE");
                try self.expression();
            }
            try self.lx.expect("END");
            try self.put("END");
            self.shape = .other;
        }

        // ---- conditions -----------------------------------------------------

        pub fn condition(self: *Self) Error!void {
            try self.enter();
            defer self.leave();
            while (true) {
                while (try self.lx.take("NOT")) try self.put("NOT");
                try self.predicate();
                if (try self.lx.take("AND")) {
                    try self.put("AND");
                } else if (try self.lx.take("OR")) {
                    try self.put("OR");
                } else return;
            }
        }

        /// Whether the group that starts here holds a condition, not a value.
        fn conditionGroup(self: *Self, start: Lexer) Error!bool {
            var look = start;
            try look.expectSymbol("(");
            const first = try look.peek();
            if (first.is(look.source, "SELECT") or first.is(look.source, "WITH")) return false;
            if (first.symbol(look.source, "(") and try self.conditionGroup(look)) return true;
            var depth: usize = 0;
            var cases: usize = 0;
            while (true) {
                const token = try look.next();
                if (token.kind == .eof) return error.Syntax;
                if (token.symbol(look.source, "(")) depth += 1;
                if (token.symbol(look.source, ")")) {
                    if (depth == 0) return false;
                    depth -= 1;
                }
                if (depth != 0) continue;
                if (token.is(look.source, "CASE")) cases += 1;
                if (token.is(look.source, "END") and cases != 0) cases -= 1;
                if (cases != 0) continue;
                if (token.kind == .symbol) {
                    for (comparisons) |entry| if (token.symbol(look.source, entry.symbol)) return true;
                } else for ([_][]const u8{ "AND", "OR", "NOT", "LIKE", "IN", "BETWEEN", "IS", "EXISTS" }) |word| {
                    if (token.is(look.source, word)) return true;
                }
            }
        }

        const comparisons = [_]struct { symbol: []const u8, form: []const u8, plain: []const u8 }{
            .{ .symbol = "=", .form = " tsql_eq (", .plain = " =" },    .{ .symbol = "<>", .form = " tsql_ne (", .plain = " <>" },
            .{ .symbol = "!=", .form = " tsql_ne (", .plain = " <>" },  .{ .symbol = "<", .form = " tsql_lt (", .plain = " <" },
            .{ .symbol = "<=", .form = " tsql_le (", .plain = " <=" },  .{ .symbol = ">", .form = " tsql_gt (", .plain = " >" },
            .{ .symbol = ">=", .form = " tsql_ge (", .plain = " >=" },  .{ .symbol = "!<", .form = " tsql_ge (", .plain = " >=" },
            .{ .symbol = "!>", .form = " tsql_le (", .plain = " <=" },
        };

        fn predicate(self: *Self) Error!void {
            try self.enter();
            defer self.leave();
            const src = self.lx.source;
            const first = try self.lx.peek();
            if (first.symbol(src, "(") and try self.conditionGroup(self.lx)) {
                _ = try self.lx.next();
                try self.put("(");
                try self.condition();
                try self.lx.expectSymbol(")");
                return self.put(")");
            }
            if (try self.lx.take("EXISTS")) {
                try self.lx.expectSymbol("(");
                try self.put("EXISTS");
                return self.subquery();
            }
            if (first.is(src, "CONTAINS") or first.is(src, "FREETEXT")) return self.unsupported("full-text search");
            const start = self.out.len;
            const left_position = self.lx.position;
            try self.expression();
            const left = self.shape;
            const token = try self.lx.peek();
            if (token.kind == .symbol) {
                for (comparisons) |entry| if (token.symbol(src, entry.symbol)) {
                    _ = try self.lx.next();
                    for ([_][]const u8{ "ALL", "ANY", "SOME" }) |word| if (try self.lx.take(word)) {
                        try self.out.raw(entry.plain);
                        try self.put(word);
                        try self.lx.expectSymbol("(");
                        return self.subquery();
                    };
                    const mark = self.out.len;
                    try self.expression();
                    if ((left == .number or left == .digit) and (self.shape == .number or self.shape == .digit)) return self.out.insert(mark, entry.plain);
                    try self.out.insert(mark, " ,");
                    return self.wrap(start, entry.form, ")");
                };
                return;
            }
            if (try self.lx.take("IS")) {
                try self.put("IS");
                if (try self.lx.take("NOT")) try self.put("NOT");
                if (try self.lx.take("DISTINCT")) {
                    try self.lx.expect("FROM");
                    try self.put("DISTINCT FROM");
                    return self.expression();
                }
                try self.lx.expect("NULL");
                return self.put("NULL");
            }
            const negated = try self.lx.take("NOT");
            if (try self.lx.take("BETWEEN")) {
                try self.put(",");
                try self.expression();
                try self.put(")");
                try self.lx.expect("AND");
                try self.put("AND tsql_le (");
                try self.again(left_position, expression);
                try self.put(",");
                try self.expression();
                return self.wrap(start, if (negated) " NOT ( tsql_ge (" else " ( tsql_ge (", ") )");
            }
            if (try self.lx.take("LIKE")) return self.like(start, negated);
            if (try self.lx.take("IN")) return self.inList(start, negated);
            if (negated) return error.Syntax;
        }

        /// LIKE: a constant pattern without a [set] is the engine's own
        /// match; any other goes through SQL Server's rules at run time.
        fn like(self: *Self, start: usize, negated: bool) Error!void {
            const src = self.lx.source;
            const sensitive = std.mem.endsWith(u8, self.out.text(), "COLLATE \"C\"");
            const first = try self.lx.peek();
            const mark = self.out.len;
            try self.expression();
            const written = std.mem.trim(u8, self.out.bytes[mark..self.out.len], " ");
            const whole = first.kind == .string or first.kind == .variable;
            const constant = whole and written.len >= 2 and written[0] == '\'' and std.mem.indexOfScalar(u8, written[1 .. written.len - 1], '\'') == null;
            const exact = sensitive or std.mem.endsWith(u8, written, "COLLATE \"C\"");
            if (constant and std.mem.indexOfScalar(u8, written, '[') == null) {
                try self.out.insert(mark, if (negated) (if (exact) " NOT LIKE" else " NOT ILIKE") else if (exact) " LIKE" else " ILIKE");
                try self.put("ESCAPE");
                if (try self.lx.take("ESCAPE")) {
                    const escape = try self.lx.next();
                    if (escape.kind != .string) return error.Syntax;
                    const raw = escape.text(src);
                    return self.put(if (escape.national) raw[1..] else raw);
                }
                return self.put("''");
            }
            try self.out.insert(mark, " ,");
            try self.put(",");
            if (try self.lx.take("ESCAPE")) try self.primary() else try self.put("''");
            try self.put(if (exact) ", 1 )" else ", 0 )");
            try self.out.insert(start, if (negated) " NOT tsql_like (" else " tsql_like (");
        }

        fn inList(self: *Self, start: usize, negated: bool) Error!void {
            try self.lx.expectSymbol("(");
            if (try self.queryStart()) {
                try self.wrap(start, " tsql_key (", ")");
                try self.put(if (negated) "NOT IN (" else "IN (");
                const saved = self.key_items;
                self.key_items = true;
                defer self.key_items = saved;
                try self.query();
                try self.lx.expectSymbol(")");
                return self.put(")");
            }
            while (true) {
                try self.put(",");
                try self.expression();
                if (!try self.lx.takeSymbol(",")) break;
            }
            try self.lx.expectSymbol(")");
            try self.wrap(start, if (negated) " tsql_notin (" else " tsql_in (", ")");
        }

        // ---- functions ------------------------------------------------------

        const Wrapping = struct {
            /// Written around each argument.
            before: []const u8 = "",
            after: []const u8 = "",
            /// Written before all of them (with its comma).
            first: []const u8 = "",
            /// The wrapping applies to the first argument only.
            only_first: bool = false,
        };

        /// `( a, b, ... )`.
        fn arguments(self: *Self, how: Wrapping) Error!void {
            try self.lx.expectSymbol("(");
            try self.put("(");
            if (how.first.len != 0) try self.put(how.first);
            if (!try self.peekSymbol(")")) {
                var index: usize = 0;
                while (true) : (index += 1) {
                    const applied = how.before.len != 0 and (index == 0 or !how.only_first);
                    if (applied) try self.put(how.before);
                    try self.expression();
                    if (applied) try self.put(how.after);
                    if (!try self.lx.takeSymbol(",")) break;
                    try self.put(",");
                }
            }
            try self.lx.expectSymbol(")");
            try self.put(")");
            self.shape = .other;
        }

        const now3 = "CAST(statement_timestamp() AT TIME ZONE 'UTC' AS timestamp(3))";
        const now6 = "CAST(statement_timestamp() AT TIME ZONE 'UTC' AS timestamp(6))";

        const Special = enum {
            cast, convert, try_cast, try_convert, parse, try_parse, isnull, coalesce, nullif, iif, choose, len, datalength, concat, concat_ws, left, right, replicate, space,
            count, count_big, sum, avg, string_agg, dateadd, datediff, datediff_big, datepart, datename, datetrunc, eomonth, round, log, log10, square, rand, getdate, getutcdate,
            sysdatetime, sysutcdatetime, sysdatetimeoffset, switchoffset, hashbytes, isjson, json_value, json_query, json_modify, object_id, object_name, schema_name,
            schema_id, db_name, db_id, col_length, serverproperty, scope_identity, ident_current, newid, newsequentialid, max, min, substring, columnproperty, databasepropertyex,
            session_context, type_name, openjson, object_schema_name, approx_count_distinct, reverse, typeproperty, objectproperty, has_dbaccess, is_srvrolemember, is_member,
            next,
        };

        const renames = [_]struct { []const u8, []const u8, Wrapping }{
            .{ "LOWER", "lower", .{ .before = "tsql_str (", .after = ")" } },     .{ "UPPER", "upper", .{ .before = "tsql_str (", .after = ")" } },
            .{ "LTRIM", "ltrim", .{ .before = "tsql_str (", .after = ")" } },     .{ "RTRIM", "rtrim", .{ .before = "tsql_str (", .after = ")" } },
            .{ "TRIM", "btrim", .{ .before = "tsql_str (", .after = ")" } },      .{ "CEILING", "ceil", .{} },
            .{ "ASCII", "ascii", .{} },                                           .{ "UNICODE", "ascii", .{} },
            .{ "CHAR", "chr", .{} },                                              .{ "NCHAR", "chr", .{} },
            .{ "REPLACE", "tsql_replace", .{ .before = "tsql_str (", .after = ")" } }, .{ "CHARINDEX", "tsql_charindex", .{} },
            .{ "PATINDEX", "tsql_patindex", .{} },                                .{ "STUFF", "tsql_stuff", .{ .before = "tsql_str (", .after = ")", .only_first = true } },
            .{ "QUOTENAME", "tsql_quotename", .{} },                              .{ "STR", "tsql_strnumber", .{} },
            .{ "FORMAT", "tsql_format", .{} },                                    .{ "STRING_ESCAPE", "tsql_escape", .{} },
            .{ "PARSENAME", "tsql_parsename", .{} },                              .{ "ISDATE", "tsql_isdate", .{ .before = "tsql_str (", .after = ")" } },
            .{ "ISNUMERIC", "tsql_isnumeric", .{ .before = "tsql_str (", .after = ")" } }, .{ "DATEFROMPARTS", "make_date", .{} },
            .{ "DATETIMEFROMPARTS", "tsql_dateparts", .{} },                      .{ "TODATETIMEOFFSET", "tsql_withoffset", .{} },
            .{ "STDEV", "stddev_samp", .{} },                                     .{ "STDEVP", "stddev_pop", .{} },
            .{ "VAR", "var_samp", .{} },                                          .{ "VARP", "var_pop", .{} },
            .{ "ATN2", "atan2", .{} },                                            .{ "GROUPING_ID", "grouping", .{} },
            .{ "TRANSLATE", "translate", .{} },
        };

        const error_functions = [_][]const u8{ "ERROR_NUMBER", "ERROR_MESSAGE", "ERROR_SEVERITY", "ERROR_STATE", "ERROR_LINE", "ERROR_PROCEDURE", "XACT_STATE", "SUSER_SNAME", "SUSER_NAME", "ORIGINAL_LOGIN", "USER_NAME", "HOST_NAME", "APP_NAME", "GETANSINULL" };

        fn function(self: *Self, name: Token) Error!void {
            try self.enter();
            defer self.leave();
            const src = self.lx.source;
            var buffer: [name_bytes]u8 = undefined;
            const text = try lexer.nameOf(name, src, &buffer);
            var lowered: [64]u8 = undefined;
            if (text.len <= lowered.len) {
                for (text, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
                if (std.meta.stringToEnum(Special, lowered[0..text.len])) |special| {
                    try self.specialFunction(special);
                    return self.over();
                }
            }
            for (renames) |entry| if (std.ascii.eqlIgnoreCase(entry[0], text)) {
                try self.put(entry[1]);
                try self.arguments(entry[2]);
                return self.over();
            };
            for (error_functions) |known| if (std.ascii.eqlIgnoreCase(known, text)) {
                try self.lx.expectSymbol("(");
                _ = try self.lx.skipGroup();
                try self.put("");
                return self.host.system(known, self.out);
            };
            for ([_][]const u8{ "YEAR", "MONTH", "DAY" }) |part| if (std.ascii.eqlIgnoreCase(part, text)) {
                try self.put("tsql_datepart (");
                try self.out.string(part);
                try self.put(",");
                try self.lx.expectSymbol("(");
                try self.expression();
                try self.lx.expectSymbol(")");
                self.shape = .other;
                return self.put(")");
            };
            // The engine's function of the same name, or its 42883 (195).
            if (name.kind == .quoted) try self.out.name(text) else try self.put(text);
            try self.arguments(.{});
            try self.over();
        }

        /// `OVER (...)` after a call.
        fn over(self: *Self) Error!void {
            if (!try self.peekIs("OVER")) return;
            _ = try self.lx.next();
            try self.put("OVER (");
            try self.lx.expectSymbol("(");
            if (try self.lx.take("PARTITION")) {
                try self.lx.expect("BY");
                try self.put("PARTITION BY");
                while (true) {
                    try self.put("tsql_key (");
                    try self.expression();
                    try self.put(")");
                    if (!try self.lx.takeSymbol(",")) break;
                    try self.put(",");
                }
            }
            if (try self.lx.take("ORDER")) {
                try self.lx.expect("BY");
                try self.orderKeys(null);
            }
            // ROWS / RANGE frames read the same.
            while (!try self.peekSymbol(")")) {
                const token = try self.lx.next();
                if (token.kind == .variable) {
                    try self.host.variable(token.text(self.lx.source)[1..], self.out);
                } else if (token.kind == .word or token.kind == .integer) try self.put(token.text(self.lx.source)) else return error.Syntax;
            }
            try self.lx.expectSymbol(")");
            try self.put(")");
            self.shape = .other;
        }

        /// The aggregate call itself, with its OVER, between `before` and
        /// `after`.
        fn aggregate(self: *Self, before: []const u8, name: []const u8, after: []const u8) Error!void {
            if (before.len != 0) try self.put(before);
            try self.put(name);
            try self.lx.expectSymbol("(");
            try self.put("(");
            self.aggregated = true;
            if (try self.lx.takeSymbol("*")) {
                try self.put("*");
            } else {
                _ = try self.lx.take("ALL");
                if (try self.lx.take("DISTINCT")) {
                    const key = std.mem.eql(u8, name, "count");
                    try self.put(if (key) "DISTINCT tsql_key (" else "DISTINCT");
                    try self.expression();
                    if (key) try self.put(")");
                } else try self.expression();
            }
            try self.lx.expectSymbol(")");
            try self.put(")");
            try self.over();
            if (after.len != 0) try self.put(after);
            self.shape = .other;
        }

        /// A date part's canonical name.
        fn datePart(self: *Self) Error!void {
            const token = try self.lx.next();
            if (token.kind != .word) return error.Syntax;
            const raw = token.text(self.lx.source);
            for (date_parts) |entry| for (entry[1]) |known| if (std.ascii.eqlIgnoreCase(known, raw)) return self.out.string(entry[0]);
            return self.unsupported("this date part");
        }

        fn specialFunction(self: *Self, special: Special) Error!void {
            const src = self.lx.source;
            switch (special) {
                .count => return self.aggregate("CAST (", "count", "AS integer )"),
                .count_big => return self.aggregate("", "count", ""),
                .approx_count_distinct => {
                    try self.put("count ( DISTINCT");
                    try self.lx.expectSymbol("(");
                    try self.expression();
                    try self.lx.expectSymbol(")");
                    return self.put(")");
                },
                .sum => return self.aggregate("tsql_sum (", "sum", ")"),
                .avg => return self.aggregate("tsql_avg (", "avg", ")"),
                .max => return self.aggregate("", "max", ""),
                .min => return self.aggregate("", "min", ""),
                .getdate, .getutcdate, .sysdatetime, .sysutcdatetime => {
                    try self.noArguments();
                    self.shape = .datetime;
                    return self.put(if (special == .getdate or special == .getutcdate) now3 else now6);
                },
                .sysdatetimeoffset => {
                    try self.noArguments();
                    return self.put("statement_timestamp()");
                },
                .newid => {
                    try self.noArguments();
                    return self.put("gen_random_uuid()");
                },
                .newsequentialid => {
                    try self.noArguments();
                    return self.put("uuidv7()");
                },
                .scope_identity => {
                    try self.noArguments();
                    try self.put("");
                    return self.host.system("SCOPE_IDENTITY", self.out);
                },
                else => {},
            }
            try self.lx.expectSymbol("(");
            switch (special) {
                .cast, .try_cast => {
                    const start = self.out.len;
                    const national = try self.nationalNext();
                    try self.expression();
                    try self.lx.expect("AS");
                    try self.convertTo(start, try tsql_types.parse(&self.lx), null, special == .try_cast, national);
                },
                .convert, .try_convert => {
                    const spec = try tsql_types.parse(&self.lx);
                    try self.lx.expectSymbol(",");
                    const start = self.out.len;
                    const national = try self.nationalNext();
                    try self.expression();
                    const style: ?usize = if (try self.lx.takeSymbol(",")) self.lx.position else null;
                    if (style != null) try self.skipValue();
                    try self.convertTo(start, spec, style, special == .try_convert, national);
                },
                .parse, .try_parse => {
                    const start = self.out.len;
                    try self.expression();
                    try self.lx.expect("AS");
                    const spec = try tsql_types.parse(&self.lx);
                    if (try self.lx.take("USING")) try self.skipValue();
                    try self.convertTo(start, spec, null, special == .try_parse, true);
                },
                .isnull => {
                    try self.put("tsql_isnull (");
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put(",");
                    try self.expression();
                    try self.put(")");
                },
                .coalesce => {
                    try self.put("COALESCE (");
                    try self.expression();
                    while (try self.lx.takeSymbol(",")) {
                        try self.put(",");
                        try self.expression();
                    }
                    try self.put(")");
                },
                .nullif => {
                    const position = self.lx.position;
                    try self.put("( CASE WHEN tsql_eq (");
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put(",");
                    try self.expression();
                    try self.put(") THEN NULL ELSE");
                    try self.again(position, expression);
                    try self.put("END )");
                },
                .iif => {
                    try self.put("( CASE WHEN");
                    try self.condition();
                    try self.lx.expectSymbol(",");
                    try self.put("THEN");
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put("ELSE");
                    try self.expression();
                    try self.put("END )");
                },
                .choose => {
                    try self.put("( CASE CAST ( tsql_int (");
                    try self.expression();
                    try self.put(") AS integer )");
                    var index: usize = 1;
                    while (try self.lx.takeSymbol(",")) : (index += 1) {
                        try self.put("WHEN ");
                        try self.out.print("{d}", .{index});
                        try self.put("THEN");
                        try self.expression();
                    }
                    if (index == 1) return error.Syntax;
                    try self.put("END )");
                },
                .len => {
                    try self.put("char_length ( rtrim ( tsql_str (");
                    try self.expression();
                    try self.put(") ) )");
                },
                .datalength => {
                    try self.put("tsql_size (");
                    try self.expression();
                    try self.put(")");
                },
                .reverse => {
                    try self.put("reverse ( tsql_str (");
                    try self.expression();
                    try self.put(") )");
                },
                .concat, .concat_ws => {
                    try self.put(if (special == .concat) "concat (" else "concat_ws (");
                    while (true) {
                        try self.put("tsql_str (");
                        try self.expression();
                        try self.put(")");
                        if (!try self.lx.takeSymbol(",")) break;
                        try self.put(",");
                    }
                    try self.put(")");
                },
                .left, .right, .replicate => {
                    try self.put(switch (special) {
                        .left => "left ( tsql_str (",
                        .right => "right ( tsql_str (",
                        else => "repeat ( tsql_str (",
                    });
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put(") , CAST ( tsql_int (");
                    try self.expression();
                    try self.put(") AS integer ) )");
                },
                .space => {
                    try self.put("repeat ( ' ' , CAST ( tsql_int (");
                    try self.expression();
                    try self.put(") AS integer ) )");
                },
                .substring => {
                    try self.put("substring (");
                    try self.expression();
                    for (0..2) |_| {
                        try self.lx.expectSymbol(",");
                        try self.put(", CAST ( tsql_int (");
                        try self.expression();
                        try self.put(") AS integer )");
                    }
                    try self.put(")");
                },
                .string_agg => {
                    try self.put("string_agg ( tsql_str (");
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put(") ,");
                    try self.expression();
                    try self.lx.expectSymbol(")");
                    if (try self.lx.take("WITHIN")) {
                        try self.lx.expect("GROUP");
                        try self.lx.expectSymbol("(");
                        try self.lx.expect("ORDER");
                        try self.lx.expect("BY");
                        try self.orderKeys(null);
                        try self.lx.expectSymbol(")");
                    }
                    self.shape = .other;
                    return self.put(")");
                },
                .dateadd => {
                    const part = self.lx.position;
                    _ = try self.lx.next();
                    try self.lx.expectSymbol(",");
                    const number = self.lx.position;
                    try self.skipValue();
                    try self.lx.expectSymbol(",");
                    try self.put("tsql_dateadd (");
                    try self.expression();
                    try self.put(",");
                    try self.again(part, datePart);
                    try self.put(", CAST ( tsql_int (");
                    try self.again(number, expression);
                    try self.put(") AS bigint ) )");
                },
                .datetrunc => {
                    const part = self.lx.position;
                    _ = try self.lx.next();
                    try self.lx.expectSymbol(",");
                    try self.put("tsql_datetrunc (");
                    try self.expression();
                    try self.put(",");
                    try self.again(part, datePart);
                    try self.put(")");
                },
                .datediff, .datediff_big => {
                    try self.put(if (special == .datediff) "tsql_datediff (" else "tsql_datediffbig (");
                    try self.datePart();
                    for (0..2) |_| {
                        try self.lx.expectSymbol(",");
                        try self.put(",");
                        try self.expression();
                    }
                    try self.put(")");
                },
                .datepart, .datename => {
                    try self.put(if (special == .datepart) "tsql_datepart (" else "tsql_datename (");
                    try self.datePart();
                    try self.lx.expectSymbol(",");
                    try self.put(",");
                    try self.expression();
                    try self.put(")");
                },
                .eomonth => {
                    try self.put("tsql_eomonth (");
                    try self.expression();
                    try self.put(",");
                    if (try self.lx.takeSymbol(",")) try self.expression() else try self.put("0");
                    try self.put(")");
                },
                .round => {
                    const mark = self.out.len;
                    try self.put("( CAST ( tsql_num (");
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put(") AS numeric ) , CAST (");
                    try self.expression();
                    try self.put("AS integer ) )");
                    var truncate = false;
                    if (try self.lx.takeSymbol(",")) {
                        const token = try self.lx.next();
                        if (token.kind != .integer) return self.unsupported("ROUND with a computed function argument");
                        truncate = !std.mem.eql(u8, token.text(src), "0");
                    }
                    try self.out.insert(mark, if (truncate) " trunc" else " round");
                },
                .log, .log10, .square => {
                    const mark = self.out.len;
                    try self.put("( CAST ( tsql_num (");
                    try self.expression();
                    try self.put(") AS double precision )");
                    if (special == .square) try self.put(", 2");
                    try self.put(")");
                    try self.out.insert(mark, switch (special) {
                        .log => " ln",
                        .log10 => " log",
                        else => " power",
                    });
                    if (special == .log and try self.lx.takeSymbol(",")) {
                        try self.put("/ ln ( CAST ( tsql_num (");
                        try self.expression();
                        try self.put(") AS double precision ) )");
                        try self.wrap(mark, " (", ")");
                    }
                },
                .rand => {
                    if (!try self.peekSymbol(")")) return self.unsupported("RAND with a seed");
                    try self.put("random()");
                },
                .switchoffset => {
                    // The instant is the same; offsets are kept as UTC.
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.skipValue();
                },
                .hashbytes => {
                    try self.put("tsql_hash (");
                    try self.expression();
                    try self.lx.expectSymbol(",");
                    try self.put(",");
                    const start = self.out.len;
                    const national = try self.nationalNext();
                    try self.expression();
                    try self.convertTo(start, .{ .kind = .varbinary, .length = -1 }, null, false, national);
                    try self.put(")");
                },
                .isjson => {
                    const position = self.lx.position;
                    try self.put("( CASE WHEN (");
                    try self.expression();
                    try self.put(") IS NULL THEN NULL WHEN CAST (");
                    try self.again(position, expression);
                    try self.put("AS text ) IS JSON THEN 1 ELSE 0 END )");
                },
                .json_value, .json_query => {
                    try self.put(if (special == .json_value) "JSON_VALUE ( CAST (" else "CAST ( JSON_QUERY ( CAST (");
                    try self.expression();
                    try self.put("AS jsonb ) ,");
                    if (try self.lx.takeSymbol(",")) try self.expression() else try self.put("'$'");
                    try self.put(if (special == .json_value) ")" else ") AS text )");
                },
                .json_modify => try self.jsonModify(),
                .openjson => return self.unsupported("OPENJSON outside FROM"),
                .object_id => try self.objectId(),
                .object_name => {
                    try self.put("( SELECT CAST ( _c.relname AS text ) FROM pg_catalog.pg_class _c WHERE _c.oid = CAST ( CAST (");
                    try self.expression();
                    try self.put("AS bigint ) AS oid ) )");
                },
                .object_schema_name => {
                    try self.put("( SELECT CASE _n.nspname WHEN 'public' THEN 'dbo' ELSE CAST ( _n.nspname AS text ) END FROM pg_catalog.pg_class _c JOIN pg_catalog.pg_namespace _n ON _n.oid = _c.relnamespace WHERE _c.oid = CAST ( CAST (");
                    try self.expression();
                    try self.put("AS bigint ) AS oid ) )");
                },
                .schema_name => if (try self.peekSymbol(")")) try self.put("'dbo'") else {
                    try self.put("( SELECT CASE _n.nspname WHEN 'public' THEN 'dbo' ELSE CAST ( _n.nspname AS text ) END FROM pg_catalog.pg_namespace _n WHERE _n.oid = CAST ( CAST (");
                    try self.expression();
                    try self.put("AS bigint ) AS oid ) )");
                },
                .schema_id => {
                    try self.put("( SELECT CAST ( CAST ( _n.oid AS bigint ) AS integer ) FROM pg_catalog.pg_namespace _n WHERE lower ( CAST ( _n.nspname AS text ) ) = replace ( lower (");
                    if (try self.peekSymbol(")")) try self.put("'dbo'") else try self.expression();
                    try self.put(") , 'dbo' , 'public' ) )");
                },
                .db_name, .db_id => {
                    if (!try self.peekSymbol(")")) try self.skipValue();
                    if (special == .db_id) try self.put("5") else try self.out.string(self.host.database());
                },
                .type_name => {
                    // (names of its own: the argument may be a column that
                    // sys.types has too, as in TYPE_NAME(system_type_id))
                    try self.put("( SELECT _t._n FROM ( SELECT _v.name AS _n , _v.user_type_id AS _u FROM");
                    try self.put(catalog.view("types").?);
                    try self.put("_v ) _t WHERE _t._u =");
                    try self.expression();
                    try self.put(")");
                },
                .col_length => {
                    try self.put("( SELECT _c._s FROM ( SELECT _v.max_length AS _s , _v.object_id AS _o , _v.name AS _n FROM");
                    try self.put(catalog.view("columns").?);
                    try self.put("_v ) _c WHERE _c._o =");
                    try self.objectId();
                    try self.lx.expectSymbol(",");
                    try self.put("AND lower ( _c._n ) = lower (");
                    try self.expression();
                    try self.put(") )");
                },
                .columnproperty => try self.columnProperty(),
                .serverproperty => try self.serverProperty(),
                .databasepropertyex, .typeproperty, .objectproperty => {
                    _ = try self.lx.skipGroup();
                    self.shape = .other;
                    return self.unsupported(@tagName(special));
                },
                .has_dbaccess, .is_member, .is_srvrolemember => {
                    try self.skipValue();
                    while (try self.lx.takeSymbol(",")) try self.skipValue();
                    try self.put(if (special == .has_dbaccess) "1" else "( SELECT CASE WHEN _r.rolsuper THEN 1 ELSE 0 END FROM pg_catalog.pg_roles _r WHERE _r.rolname = CURRENT_USER )");
                },
                .ident_current => {
                    var buffer: NameBuffer = undefined;
                    var text: [name_bytes * 2]u8 = undefined;
                    const name = try self.objectArgument(&text, &buffer);
                    const table = self.lookup(name) orelse {
                        try self.put("CAST ( NULL AS numeric )");
                        try self.lx.expectSymbol(")");
                        return;
                    };
                    // Before the first row it is the seed.
                    try self.put("COALESCE (");
                    try self.identityOf(table, "pg_sequence_last_value", "");
                    try self.put(",");
                    try self.identityOf(table, "( pg_sequence_parameters", ").start_value");
                    try self.put(")");
                },
                .session_context => {
                    try self.put("current_setting ( 'tsql_context.' || lower (");
                    try self.expression();
                    try self.put(") , true )");
                },
                .next => return error.Syntax,
                else => unreachable,
            }
            try self.lx.expectSymbol(")");
            self.shape = .other;
        }

        fn noArguments(self: *Self) Error!void {
            try self.lx.expectSymbol("(");
            try self.lx.expectSymbol(")");
            self.shape = .other;
        }

        /// `call` of the identity column's sequence, as numeric(38, 0).
        pub fn identityOf(self: *Self, table: usize, call: []const u8, after: []const u8) Error!void {
            return writeIdentity(self.host, self.out, table, call, after);
        }

        /// Skips one value, up to a "," or ")" outside parentheses.
        pub fn skipValue(self: *Self) Error!void {
            const saved = self.out.len;
            try self.expression();
            self.out.len = saved;
        }

        /// The value written since `start` as `spec`.
        pub fn convertTo(self: *Self, start: usize, spec: tsql_types.Spec, style: ?usize, attempt: bool, national: bool) Error!void {
            const kind = spec.kind;
            if (attempt) {
                // NULL where the text is not a value of the type.
                try self.wrap(start, " CAST ( tsql_try ( tsql_str (", ") ,");
                try self.out.string(@tagName(kind));
                try self.put(",");
                try self.out.print(" {d}, {d}", .{ if (kind == .decimal or kind == .numeric) (if (spec.precision == 0) @as(u8, 18) else spec.precision) else 0, spec.scale });
                try self.put(",");
                if (style) |position| try self.again(position, expression) else try self.put("0");
                try self.put(") AS");
                try self.valueType(convertLength(spec));
                return self.put(")");
            }
            if (kind.character()) {
                try self.out.insert(start, " CAST ( tsql_str (");
                if (style) |position| {
                    try self.put(",");
                    try self.again(position, expression);
                }
                try self.put(") AS");
                try self.valueType(convertLength(spec));
                return self.put(")");
            }
            if (kind.isBinary()) {
                if (style) |position| {
                    try self.wrap(start, " tsql_unhex ( tsql_str (", ") ,");
                    try self.again(position, expression);
                    try self.put(")");
                } else if (!national and self.singleByte(start)) {
                    try self.wrap(start, " tsql_narrow (", ")");
                } else try self.wrap(start, " tsql_bytes (", ")");
                if (spec.length > 0) {
                    try self.wrap(start, " substring (", ", 1 ,");
                    try self.out.print(" {d} )", .{spec.length});
                }
                return;
            }
            const form = if (kind == .bit) " tsql_bit (" else if (kind == .tinyint) " tsql_tiny ( tsql_int (" else if (kind.integral()) " tsql_int (" else if (kind.temporal() and style != null) " tsql_parsedate ( tsql_str (" else " tsql_num (";
            try self.out.insert(start, form);
            if (kind.temporal()) if (style) |position| {
                try self.put(") ,");
                try self.again(position, expression);
            };
            try self.put(if (kind == .tinyint) ") ) AS" else ") AS");
            try self.out.insert(start, " CAST (");
            try self.valueType(spec);
            try self.put(")");
        }

        /// The next value is a national string: N'...', or a variable of
        /// such a type (written as a plain constant).
        fn nationalNext(self: *Self) Error!bool {
            const token = try self.lx.peek();
            if (token.kind != .variable) return token.national;
            const spec = self.host.variableSpec(token.text(self.lx.source)[1..]) orelse return false;
            return spec.kind.national();
        }

        /// CONVERT's default length is 30, where a column's is 1.
        fn convertLength(spec: tsql_types.Spec) tsql_types.Spec {
            var out = spec;
            if (out.length == 0) switch (out.kind) {
                .char, .varchar, .nchar, .nvarchar, .binary, .varbinary => out.length = 30,
                else => {},
            };
            return out;
        }

        /// The text since `start` is one plain '...' constant.
        fn singleByte(self: *Self, start: usize) bool {
            const written = std.mem.trim(u8, self.out.bytes[start..self.out.len], " ");
            return written.len >= 2 and written[0] == '\'' and written[written.len - 1] == '\'';
        }

        /// A constant argument's text: a string or a variable.
        pub fn constantText(self: *Self, out: []u8) Error![]const u8 {
            const token = try self.lx.next();
            if (token.kind == .string) return lexer.stringOf(token, self.lx.source, out);
            if (token.kind != .variable) return self.unsupported("this argument unless it is a constant or a variable");
            var bytes: [name_bytes * 4]u8 = undefined;
            var text: Out = .{ .bytes = &bytes };
            try self.host.variable(token.text(self.lx.source)[1..], &text);
            const written = std.mem.trim(u8, text.text(), " ");
            var inner: Lexer = .{ .source = written };
            const value = try inner.next();
            if (value.kind != .string) return "";
            const found = try lexer.stringOf(value, written, out);
            if (found.ptr == out.ptr) return found;
            if (found.len > out.len) return error.NameCapacity;
            std.mem.copyForwards(u8, out[0..found.len], found);
            return out[0..found.len];
        }

        /// A name inside a string: `N'[dbo].[Orders]'`.
        pub fn objectArgument(self: *Self, text: []u8, buffer: *NameBuffer) Error!Object {
            const name = try self.constantText(text);
            const saved = self.lx;
            self.lx = .{ .source = name };
            defer self.lx = saved;
            return self.object(buffer) catch |err| switch (err) {
                error.Syntax => .{},
                else => err,
            };
        }

        fn objectId(self: *Self) Error!void {
            var buffer: NameBuffer = undefined;
            var text: [name_bytes * 2]u8 = undefined;
            const mark = self.lx;
            const token = try self.lx.next();
            if (token.kind != .string and token.kind != .variable) return self.unsupported("OBJECT_ID of an expression");
            self.lx = mark;
            const name = try self.objectArgument(&text, &buffer);
            var kind_text: [16]u8 = undefined;
            var kind: []const u8 = "";
            if (try self.peekSymbol(",") and !try self.columnFollows()) {
                _ = try self.lx.next();
                kind = std.mem.trim(u8, try self.constantText(&kind_text), " ");
            }
            const constraint = for ([_][]const u8{ "C", "D", "F", "PK", "UQ" }) |known| {
                if (std.ascii.eqlIgnoreCase(known, kind)) break true;
            } else false;
            const procedure = std.ascii.eqlIgnoreCase(kind, "P");
            var stored: [name_bytes + 2]u8 = undefined;
            const wanted = storedName(name, &stored);
            if (procedure) {
                try self.put("( SELECT _o.object_id FROM");
                try self.put(catalog.view("procedures").?);
                try self.put("_o WHERE lower ( _o.name ) = lower (");
                try self.out.string(wanted);
                return self.put(") )");
            }
            if (constraint) {
                try self.put("( SELECT CAST ( CAST ( _o.oid AS bigint ) AS integer ) FROM pg_catalog.pg_constraint _o JOIN pg_catalog.pg_namespace _n ON _n.oid = _o.connamespace WHERE lower ( CAST ( _o.conname AS text ) ) = lower (");
            } else try self.put("( SELECT CAST ( CAST ( _o.oid AS bigint ) AS integer ) FROM pg_catalog.pg_class _o JOIN pg_catalog.pg_namespace _n ON _n.oid = _o.relnamespace WHERE lower ( CAST ( _o.relname AS text ) ) = lower (");
            try self.out.string(wanted);
            try self.put(") AND");
            if (temporary(name)) {
                try self.put("_n.oid = pg_my_temp_schema ( )");
            } else {
                try self.put("lower ( CAST ( _n.nspname AS text ) ) = lower (");
                try self.out.string(if (name.schema.len == 0 or std.ascii.eqlIgnoreCase(name.schema, "dbo")) "public" else name.schema);
                try self.put(")");
            }
            if (!constraint) try self.put(if (std.ascii.eqlIgnoreCase(kind, "V")) "AND _o.relkind = 'v'" else if (std.ascii.eqlIgnoreCase(kind, "SO")) "AND _o.relkind = 'S'" else if (kind.len == 0) "AND _o.relkind IN ( 'r' , 'v' , 'S' )" else "AND _o.relkind = 'r'");
            try self.put("LIMIT 1 )");
        }

        /// COL_LENGTH's second argument is a column, not a type.
        fn columnFollows(self: *Self) Error!bool {
            var look = self.lx;
            _ = try look.next();
            const token = try look.next();
            if (token.kind != .string) return true;
            const raw = std.mem.trim(u8, token.text(look.source), "N' ");
            for ([_][]const u8{ "U", "V", "P", "C", "D", "F", "PK", "UQ", "SO", "FN", "TF", "IF", "TR", "S", "" }) |known| if (std.ascii.eqlIgnoreCase(known, raw)) return false;
            return true;
        }

        fn columnProperty(self: *Self) Error!void {
            const object_position = self.lx.position;
            try self.skipValue();
            try self.lx.expectSymbol(",");
            const column_position = self.lx.position;
            try self.skipValue();
            try self.lx.expectSymbol(",");
            var text: [64]u8 = undefined;
            const property = try self.constantText(&text);
            const properties = [_][2][]const u8{
                .{ "IsIdentity", "CAST ( _c.is_identity AS integer )" },
                .{ "IsComputed", "CAST ( _c.is_computed AS integer )" },
                .{ "AllowsNull", "CAST ( _c.is_nullable AS integer )" },
                .{ "ColumnId", "_c.column_id" },
                .{ "Precision", "CAST ( _c.precision AS integer )" },
                .{ "Scale", "CAST ( _c.scale AS integer )" },
            };
            const shown = for (properties) |entry| {
                if (std.ascii.eqlIgnoreCase(entry[0], property)) break entry[1];
            } else return self.unsupported("this COLUMNPROPERTY property");
            // (names of its own: COLUMNPROPERTY(object_id, name, ...))
            try self.put("( SELECT _c._s FROM ( SELECT");
            try self.put(shown);
            try self.put("AS _s , _c.object_id AS _o , _c.name AS _n FROM");
            try self.put(catalog.view("columns").?);
            try self.put("_c ) _c WHERE _c._o =");
            try self.again(object_position, expression);
            try self.put("AND lower ( _c._n ) = lower (");
            try self.again(column_position, expression);
            try self.put(") )");
        }

        fn serverProperty(self: *Self) Error!void {
            var text: [64]u8 = undefined;
            const property = try self.constantText(&text);
            for (server_properties) |entry| if (std.ascii.eqlIgnoreCase(entry[0], property)) return self.put(entry[1]);
            try self.put("CAST ( NULL AS text )");
        }

        /// JSON_MODIFY(json, '$.a.b', value): a NULL value removes the key.
        fn jsonModify(self: *Self) Error!void {
            try self.put("CAST ( jsonb_set_lax ( CAST (");
            try self.expression();
            try self.put("AS jsonb ) ,");
            try self.lx.expectSymbol(",");
            var text: [name_bytes]u8 = undefined;
            var path = try self.constantText(&text);
            if (std.ascii.startsWithIgnoreCase(path, "lax ")) path = path[4..];
            if (path.len < 3 or path[0] != '$' or std.mem.indexOfAny(u8, path, " \"") != null) return self.unsupported("this JSON_MODIFY path");
            var steps: [name_bytes + 2]u8 = undefined;
            var used: usize = 1;
            steps[0] = '{';
            for (path[1..]) |byte| {
                if (byte == ']') continue;
                const separator = byte == '.' or byte == '[';
                if (separator and used == 1) continue;
                steps[used] = if (separator) ',' else byte;
                used += 1;
            }
            steps[used] = '}';
            try self.out.string(steps[0 .. used + 1]);
            try self.lx.expectSymbol(",");
            const string = (try self.lx.peek()).kind == .string;
            try self.put(if (string) ", to_jsonb ( CAST (" else ", to_jsonb (");
            try self.expression();
            try self.put(if (string) "AS text ) ) , true , 'delete_key' ) AS text )" else ") , true , 'delete_key' ) AS text )");
        }

        // ---- queries --------------------------------------------------------

        /// WITH a AS (...), b (x) AS (...): the entries, `WITH` first.
        fn withClause(self: *Self) Error!void {
            const start = self.out.len;
            var recursive = false;
            try self.put("");
            while (true) {
                const name = try self.identifier();
                if (self.cte_count == max_ctes) return error.TooManyItems;
                const index = self.cte_count;
                self.ctes[index] = .{ .name = name };
                try self.cteName(index);
                if (try self.peekSymbol("(")) try self.columnList(null);
                try self.lx.expect("AS");
                try self.lx.expectSymbol("(");
                self.ctes[index].body = self.lx.position;
                try self.put("AS (");
                // Visible in its own body: a recursive entry names itself.
                self.cte_count += 1;
                if (try self.namesItself(name)) recursive = true;
                try self.query();
                // The table of the entry's own block, for an UPDATE or
                // DELETE through it.
                self.ctes[index].base = self.last_table;
                try self.lx.expectSymbol(")");
                try self.put(")");
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
            try self.out.insert(start, if (recursive) " WITH RECURSIVE" else " WITH");
        }

        fn cteName(self: *Self, index: usize) Error!void {
            var buffer: [name_bytes]u8 = undefined;
            try self.out.name(try lexer.nameOf(self.ctes[index].name, self.lx.source, &buffer));
        }

        fn findCte(self: *Self, wanted: []const u8) Error!?usize {
            var buffer: [name_bytes]u8 = undefined;
            var index = self.cte_count;
            while (index != 0) {
                index -= 1;
                if (std.ascii.eqlIgnoreCase(try lexer.nameOf(self.ctes[index].name, self.lx.source, &buffer), wanted)) return index;
            }
            return null;
        }

        fn namesItself(self: *Self, name: Token) Error!bool {
            var look = self.lx;
            const src = look.source;
            var left: [name_bytes]u8 = undefined;
            var right: [name_bytes]u8 = undefined;
            const wanted = try lexer.nameOf(name, src, &left);
            var depth: usize = 1;
            var before: Token = .{};
            while (depth != 0) {
                const token = try look.next();
                if (token.kind == .eof) return error.Syntax;
                if (token.symbol(src, "(")) depth += 1;
                if (token.symbol(src, ")")) depth -= 1;
                const source_place = before.is(src, "FROM") or before.is(src, "JOIN") or before.is(src, "APPLY") or before.symbol(src, ",");
                if (source_place and (token.kind == .word or token.kind == .quoted) and !(try look.peek()).symbol(src, ".")) {
                    if (std.ascii.eqlIgnoreCase(try lexer.nameOf(token, src, &right), wanted)) return true;
                }
                before = token;
            }
            return false;
        }

        /// What the clause at the end of the query that starts here is.
        fn endsIn(from: Lexer, what: []const u8) Error!bool {
            var look = from;
            var depth: usize = 0;
            while (true) {
                const token = try look.next();
                if (token.kind == .eof or token.symbol(look.source, ";")) return false;
                if (token.symbol(look.source, "(")) depth += 1;
                if (token.symbol(look.source, ")")) {
                    if (depth == 0) return false;
                    depth -= 1;
                }
                if (depth == 0 and token.is(look.source, "FOR") and (try look.peek()).is(look.source, what)) return true;
            }
        }

        const Limit = struct {
            position: ?usize = null,
            percent: bool = false,
            ties: bool = false,
        };

        const Block = struct {
            limit: Limit = .{},
            distinct: bool = false,
            first_item: usize = 0,
            item_end: usize = 0,
        };

        /// A query expression, its ORDER BY, OFFSET, FOR and OPTION.
        pub fn query(self: *Self) Error!void {
            try self.enter();
            defer self.leave();
            const start = self.out.len;
            const items = self.item_count;
            defer self.item_count = items;
            const saved_json = self.json_items;
            defer self.json_items = saved_json;
            const json = try endsIn(self.lx, "JSON");
            const xml = !json and try endsIn(self.lx, "XML");
            self.json_items = json;
            if (self.depth > 1 and try self.lx.take("WITH")) try self.withClause();
            const body = self.out.len;
            var block = try self.queryBlock();
            var combined = false;
            while (true) {
                const word: []const u8 = if (try self.lx.take("UNION")) "UNION" else if (try self.lx.take("EXCEPT")) "EXCEPT" else if (try self.lx.take("INTERSECT")) "INTERSECT" else break;
                if (block.limit.position != null) {
                    try self.limitClause(block, body);
                    try self.wrap(body, " (", ")");
                }
                combined = true;
                try self.put(word);
                if (try self.lx.take("ALL")) try self.put("ALL");
                const next = self.out.len;
                const right = try self.queryBlock();
                block.limit = .{};
                if (right.limit.position != null) {
                    try self.limitClause(right, next);
                    try self.wrap(next, " (", ")");
                }
            }
            const body_end = self.out.len;
            const ordered = try self.lx.take("ORDER");
            if (block.limit.ties and !ordered) return self.unsupported("TOP ... WITH TIES without ORDER BY");
            if (ordered) {
                try self.lx.expect("BY");
                try self.orderKeys(.{ .block = block, .plain = combined or block.distinct });
            }
            if (try self.lx.take("OFFSET")) {
                if (block.limit.position != null) return self.unsupported("TOP in the same query as OFFSET");
                try self.put("OFFSET CAST (");
                try self.expression();
                try self.put("AS bigint )");
                if (!try self.lx.take("ROWS")) try self.lx.expect("ROW");
                if (try self.lx.take("FETCH")) {
                    if (!try self.lx.take("NEXT")) try self.lx.expect("FIRST");
                    try self.put("LIMIT CAST (");
                    try self.expression();
                    try self.put("AS bigint )");
                    if (!try self.lx.take("ROWS")) try self.lx.expect("ROW");
                    try self.lx.expect("ONLY");
                }
            } else if (block.limit.position != null) try self.limitClauseOver(block, body, body_end);
            if (json) try self.forJson(start, block);
            if (xml) try self.forXml(start);
            if (try self.peekIs("FOR") and (try self.lx.second()).is(self.lx.source, "BROWSE")) {
                _ = try self.lx.next();
                _ = try self.lx.next();
                self.browse = true;
            }
            try self.skipOption();
            self.derived_end = block.item_end;
        }

        fn limitClause(self: *Self, block: Block, body: usize) Error!void {
            try self.limitClauseOver(block, body, self.out.len);
        }

        /// TOP, after the ORDER BY it follows. `body`..`body_end` is the
        /// query without its ORDER BY, which PERCENT counts.
        fn limitClauseOver(self: *Self, block: Block, body: usize, body_end: usize) Error!void {
            const position = block.limit.position.?;
            if (block.limit.percent) {
                if (block.limit.ties) return self.unsupported("TOP ... PERCENT WITH TIES");
                try self.put("LIMIT ( SELECT CAST ( ceil ( count (*) * (");
                try self.again(position, topValue);
                try self.put(") / 100.0 ) AS bigint ) FROM (");
                // CREATE TABLE ... AS of an INTO is not part of the query.
                const from = if (self.into) @max(body, self.into_start + self.into_length) else body;
                const length = body_end - from;
                if (length > self.out.bytes.len - self.out.len) return error.OutputFull;
                @memcpy(self.out.bytes[self.out.len..][0..length], self.out.bytes[from..body_end]);
                self.out.len += length;
                return self.put(") AS _all )");
            }
            try self.put(if (block.limit.ties) "FETCH FIRST ( CAST (" else "LIMIT CAST (");
            try self.again(position, topValue);
            try self.put(if (block.limit.ties) "AS bigint ) ) ROWS WITH TIES" else "AS bigint )");
        }

        fn topValue(self: *Self) Error!void {
            if (try self.lx.takeSymbol("(")) {
                try self.expression();
                return self.lx.expectSymbol(")");
            }
            try self.primary();
        }

        pub fn topClause(self: *Self) Error!Limit {
            if (!try self.lx.take("TOP")) return .{};
            var limit: Limit = .{ .position = self.lx.position };
            const mark = self.out.len;
            try self.topValue();
            self.out.len = mark;
            limit.percent = try self.lx.take("PERCENT");
            if (try self.peekIs("WITH") and (try self.lx.second()).is(self.lx.source, "TIES")) {
                _ = try self.lx.next();
                _ = try self.lx.next();
                limit.ties = true;
            }
            return limit;
        }

        fn queryBlock(self: *Self) Error!Block {
            if (try self.lx.takeSymbol("(")) {
                try self.put("(");
                const first = self.item_count;
                try self.query();
                try self.lx.expectSymbol(")");
                try self.put(")");
                return .{ .first_item = first, .item_end = first, .distinct = true };
            }
            if (try self.lx.take("VALUES")) {
                try self.valueRows();
                return .{ .first_item = self.item_count, .item_end = self.item_count };
            }
            try self.lx.expect("SELECT");
            var block: Block = .{ .first_item = self.item_count };
            const start = self.out.len;
            try self.put("SELECT");
            if (try self.lx.take("DISTINCT")) {
                try self.put("DISTINCT");
                block.distinct = true;
                self.aggregated = true;
            } else _ = try self.lx.take("ALL");
            block.limit = try self.topClause();
            const address = self.address;
            self.address = false;
            const address_mark = self.out.len;
            const key = self.key_items;
            defer self.key_items = key;
            try self.selectList();
            self.key_items = false;
            block.item_end = self.item_count;
            if (try self.lx.take("INTO")) {
                if (self.depth != 1) return error.Syntax;
                var buffer: NameBuffer = undefined;
                const name = try self.object(&buffer);
                const mark = self.out.len;
                try self.put(if (temporary(name)) "CREATE TEMPORARY TABLE" else "CREATE TABLE");
                try self.tableName(name);
                try self.put("AS");
                try self.out.moveBefore(start, mark);
                self.into_start = start;
                self.into_length = self.out.len - mark;
                self.into = true;
            }
            const sources = self.source_count;
            defer self.source_count = sources;
            if (try self.lx.take("FROM")) {
                try self.put("FROM");
                try self.sourceList();
            }
            const only_table = if (self.source_count == sources + 1) self.sources[sources].table else null;
            const joined = self.source_count > sources + 1;
            defer {
                self.last_table = only_table;
                self.joined = joined;
            }
            if (address) {
                if (self.source_count == sources) return error.Syntax;
                const item = self.sources[sources];
                var name: [name_bytes + 2]u8 = undefined;
                if (item.alias_len > name.len) return error.NameCapacity;
                @memcpy(name[0..item.alias_len], self.out.bytes[item.alias_start..][0..item.alias_len]);
                const mark = self.out.len;
                try self.put(name[0..item.alias_len]);
                try self.out.raw(".ctid AS _ctid ,");
                try self.out.moveBefore(address_mark, mark);
            }
            if (try self.lx.take("WHERE")) {
                try self.put("WHERE");
                try self.condition();
            }
            if (try self.lx.take("GROUP")) {
                try self.lx.expect("BY");
                try self.put("GROUP BY");
                try self.groupList();
                self.aggregated = true;
            }
            if (try self.lx.take("HAVING")) {
                try self.put("HAVING");
                try self.condition();
            }
            return block;
        }

        fn groupList(self: *Self) Error!void {
            const src = self.lx.source;
            while (true) {
                const token = try self.lx.peek();
                if (token.is(src, "ROLLUP") or token.is(src, "CUBE")) {
                    _ = try self.lx.next();
                    try self.put(token.text(src));
                    try self.lx.expectSymbol("(");
                    try self.put("(");
                    try self.groupList();
                    try self.lx.expectSymbol(")");
                    try self.put(")");
                } else if (token.is(src, "GROUPING") and (try self.lx.second()).is(src, "SETS")) {
                    _ = try self.lx.next();
                    _ = try self.lx.next();
                    try self.put("GROUPING SETS");
                    try self.lx.expectSymbol("(");
                    try self.put("(");
                    try self.groupList();
                    try self.lx.expectSymbol(")");
                    try self.put(")");
                } else if (token.symbol(src, "(") and !try self.queryStart()) {
                    // `(a, b)` and `()` of a grouping set.
                    _ = try self.lx.next();
                    try self.put("(");
                    if (!try self.peekSymbol(")")) try self.groupList();
                    try self.lx.expectSymbol(")");
                    try self.put(")");
                } else try self.expression();
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
            if (try self.peekIs("WITH")) {
                const second = try self.lx.second();
                if (second.is(src, "ROLLUP") or second.is(src, "CUBE")) return self.unsupported("GROUP BY ... WITH ROLLUP / CUBE (use GROUP BY ROLLUP (...))");
            }
        }

        fn addItem(self: *Self, item: Item) Error!void {
            if (self.item_count == max_items) return error.TooManyItems;
            self.items[self.item_count] = item;
            self.item_count += 1;
        }

        fn selectList(self: *Self) Error!void {
            const key = self.key_items;
            self.key_items = false;
            defer self.key_items = key;
            var first = true;
            while (true) : (first = false) {
                try self.selectItem(key and first);
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
        }

        fn aliasToken(token: Token, src: []const u8) bool {
            if (token.kind == .quoted or token.kind == .string) return true;
            return token.kind == .word and !lexer.isBoundary(token.text(src)) and !lexer.isReserved(token.text(src));
        }

        fn alias(self: *Self, token: Token) Error!void {
            var buffer: [name_bytes]u8 = undefined;
            const name = if (token.kind == .string) try lexer.stringOf(token, self.lx.source, &buffer) else try lexer.nameOf(token, self.lx.source, &buffer);
            try self.put("AS");
            try self.out.name(if (name.len == 0) no_name else name);
        }

        fn selectItem(self: *Self, key: bool) Error!void {
            const src = self.lx.source;
            const start = self.lx.position;
            const first = try self.lx.peek();
            if (first.symbol(src, "*")) {
                _ = try self.lx.next();
                try self.addItem(.{ .star = true });
                return self.put("*");
            }
            // `t.*`
            if (first.kind == .word or first.kind == .quoted) {
                var look = self.lx;
                var qualifier = try look.next();
                while (try look.takeSymbol(".")) {
                    if (try look.takeSymbol("*")) {
                        self.lx = look;
                        var buffer: [name_bytes]u8 = undefined;
                        try self.imageName(try lexer.nameOf(qualifier, src, &buffer));
                        try self.out.raw(".*");
                        return self.addItem(.{ .star = true });
                    }
                    qualifier = try look.next();
                }
            }
            const second = try self.lx.second();
            if (first.kind == .variable and self.allow_targets) {
                // SELECT @a = expression (and `+=` and its kin).
                var look = self.lx;
                _ = try look.next();
                const operator = try look.next();
                const combined = operator.kind == .symbol and operator.end - operator.start == 2 and src[operator.end - 1] == '=' and std.mem.indexOfScalar(u8, "+-*/%&|^", src[operator.start]) != null;
                if (operator.symbol(src, "=") or combined) {
                    self.lx = look;
                    if (self.target_count == max_targets) return error.TooManyItems;
                    self.targets[self.target_count] = first;
                    self.target_count += 1;
                    // Its text, converted as an assignment to the variable.
                    try self.put("( CAST (");
                    const mark = self.out.len;
                    if (combined) try self.compound(first, null, src[operator.start]) else try self.expression();
                    if (self.host.variableSpec(first.text(src)[1..])) |spec| try self.convertTo(mark, spec, null, false, true);
                    try self.put("AS text ) ) AS _v");
                    try self.out.print("{d}", .{self.target_count});
                    return self.addItem(.{});
                }
            }
            if ((first.kind == .word or first.kind == .quoted or first.kind == .string) and second.symbol(src, "=")) {
                // `alias = expression`
                _ = try self.lx.next();
                _ = try self.lx.next();
                const position = self.lx.position;
                try self.itemValue(key);
                try self.alias(first);
                return self.addItem(.{ .label = first, .expression = position, .simple = self.simpleSince(position) });
            }
            try self.itemValue(key);
            const simple = self.simpleSince(start);
            if (try self.lx.take("AS")) {
                const name = try self.lx.next();
                if (name.kind != .word and name.kind != .quoted and name.kind != .string) return error.Syntax;
                try self.alias(name);
                return self.addItem(.{ .label = name, .expression = start, .simple = simple });
            }
            const next = try self.lx.peek();
            if (aliasToken(next, src)) {
                _ = try self.lx.next();
                try self.alias(next);
                return self.addItem(.{ .label = next, .expression = start, .simple = simple });
            }
            if (self.lastName(start)) |label| return self.addItem(.{ .label = label, .expression = start, .simple = true });
            try self.put("AS");
            try self.out.name(no_name);
            try self.addItem(.{ .expression = start });
        }

        fn itemValue(self: *Self, key: bool) Error!void {
            if (key) try self.put("tsql_key (");
            var json = false;
            if (self.json_items) {
                var look = self.lx;
                const token = try look.next();
                if (token.is(look.source, "JSON_QUERY")) json = true;
                if (token.symbol(look.source, "(") and (try look.peek()).is(look.source, "SELECT")) {
                    json = try endsIn(look, "JSON");
                }
            }
            if (json) try self.put("CAST (");
            const only = try self.lx.peek();
            const mark = self.out.len;
            try self.expression();
            if (only.kind == .variable and self.lx.position == only.end) {
                // An INT variable is written as a number, which a client
                // would be told is never NULL (binder.sig, fixedInt4).
                const written = std.mem.trim(u8, self.out.bytes[mark..self.out.len], " ");
                if (std.mem.indexOfNone(u8, written, "0123456789") == null) {
                    try self.wrap(mark, " CAST (", "AS integer )");
                } else if (self.host.variableSpec(only.text(self.lx.source)[1..])) |spec| {
                    // Of the variable's length, where a constant has none.
                    if (spec.kind.character()) {
                        try self.wrap(mark, " CAST (", "AS");
                        try self.valueType(spec);
                        try self.put(")");
                    }
                }
            }
            if (json) try self.put("AS json )");
            if (key) try self.put(")");
        }

        /// The tokens since `start` hold no call or subquery.
        fn simpleSince(self: *Self, start: usize) bool {
            return std.mem.indexOfScalar(u8, self.lx.source[start..self.lx.position], '(') == null;
        }

        /// The column's own name when the item since `start` is only a
        /// column reference.
        fn lastName(self: *Self, start: usize) ?Token {
            var look: Lexer = .{ .source = self.lx.source[0..self.lx.position], .position = start };
            var last: Token = .{};
            var name = true;
            while (true) : (name = !name) {
                const token = look.next() catch return null;
                if (token.kind == .eof) return if (name) null else last;
                if (name) {
                    if (token.kind != .quoted and (token.kind != .word or lexer.isReserved(token.text(look.source)))) return null;
                    last = token;
                } else if (!token.symbol(look.source, ".")) return null;
            }
        }

        const Ordering = struct { block: Block, plain: bool };

        /// ORDER BY keys: NULLs first, as SQL Server sorts them, and strings
        /// as the default collation orders them.
        pub fn orderKeys(self: *Self, ordering: ?Ordering) Error!void {
            const src = self.lx.source;
            try self.put("ORDER BY");
            while (true) {
                const first = try self.lx.peek();
                var item: ?Item = null;
                if (ordering) |known| {
                    const next = try self.lx.second();
                    const alone = next.kind == .eof or next.symbol(src, ",") or next.symbol(src, ")") or next.symbol(src, ";") or
                        (next.kind == .word and lexer.isBoundary(next.text(src)));
                    if (alone and (first.kind == .word or first.kind == .quoted)) {
                        item = try self.labelled(known.block, first);
                    } else if (alone and first.kind == .integer) {
                        const ordinal = std.fmt.parseInt(usize, first.text(src), 10) catch return error.Syntax;
                        const index = (known.block.first_item + ordinal) -% 1;
                        if (ordinal != 0 and index < known.block.item_end and !self.starBefore(known.block, index)) item = self.items[index];
                    }
                    if (known.plain) {
                        try self.expression();
                    } else if (item) |found| {
                        if (found.simple and found.expression != 0) {
                            _ = try self.lx.next();
                            try self.put("tsql_key (");
                            try self.again(found.expression, expression);
                            try self.put(")");
                        } else try self.expression();
                    } else if (alone and first.kind == .integer) {
                        try self.expression();
                    } else try self.orderKey();
                } else try self.orderKey();
                if (try self.lx.take("DESC")) {
                    try self.put("DESC NULLS LAST");
                } else {
                    _ = try self.lx.take("ASC");
                    try self.put("NULLS FIRST");
                }
                if (!try self.lx.takeSymbol(",")) return;
                try self.put(",");
            }
        }

        fn orderKey(self: *Self) Error!void {
            // ORDER BY (SELECT NULL): no order at all.
            if (try self.queryStart()) return self.expression();
            try self.put("tsql_key (");
            try self.expression();
            try self.put(")");
        }

        fn labelled(self: *Self, block: Block, wanted: Token) Error!?Item {
            var left: [name_bytes]u8 = undefined;
            var right: [name_bytes]u8 = undefined;
            const name = try lexer.nameOf(wanted, self.lx.source, &left);
            for (self.items[block.first_item..block.item_end]) |item| {
                if (item.label.kind == .eof) continue;
                const label = if (item.label.kind == .string) try lexer.stringOf(item.label, self.lx.source, &right) else try lexer.nameOf(item.label, self.lx.source, &right);
                if (std.ascii.eqlIgnoreCase(label, name)) return item;
            }
            return null;
        }

        fn starBefore(self: *Self, block: Block, index: usize) bool {
            for (self.items[block.first_item .. index + 1]) |item| if (item.star) return true;
            return false;
        }

        pub fn valueRows(self: *Self) Error!void {
            try self.put("VALUES");
            while (true) {
                try self.arguments(.{});
                if (!try self.lx.takeSymbol(",")) return;
                try self.put(",");
            }
        }

        // ---- FROM -----------------------------------------------------------

        pub fn sourceList(self: *Self) Error!void {
            const src = self.lx.source;
            try self.tableSource(false);
            while (true) {
                const token = try self.lx.peek();
                if (token.symbol(src, ",")) {
                    _ = try self.lx.next();
                    // Binds as a join here too, so ON of a later join sees it.
                    try self.put(",");
                    try self.tableSource(false);
                    continue;
                }
                if (token.kind != .word) return;
                if (token.is(src, "CROSS") or token.is(src, "OUTER")) {
                    const second = try self.lx.second();
                    if (second.is(src, "APPLY")) {
                        _ = try self.lx.next();
                        _ = try self.lx.next();
                        const outer = token.is(src, "OUTER");
                        try self.put(if (outer) "LEFT JOIN LATERAL" else "CROSS JOIN LATERAL");
                        try self.tableSource(true);
                        if (outer) try self.put("ON true");
                        continue;
                    }
                    if (token.is(src, "OUTER")) return error.Syntax;
                    _ = try self.lx.next();
                    try self.lx.expect("JOIN");
                    try self.put("CROSS JOIN");
                    try self.tableSource(false);
                    continue;
                }
                var written: []const u8 = "JOIN";
                if (try self.lx.take("INNER")) {} else if (try self.lx.take("LEFT")) {
                    written = "LEFT JOIN";
                } else if (try self.lx.take("RIGHT")) {
                    written = "RIGHT JOIN";
                } else if (try self.lx.take("FULL")) {
                    written = "FULL JOIN";
                } else if (!token.is(src, "JOIN")) return;
                _ = try self.lx.take("OUTER");
                for ([_][]const u8{ "HASH", "LOOP", "MERGE", "REMOTE" }) |hint| if (try self.lx.take(hint)) break;
                try self.lx.expect("JOIN");
                try self.put(written);
                try self.tableSource(false);
                // `a JOIN b JOIN c ON .. ON ..`: the inner join comes first.
                if (!try self.peekIs("ON")) try self.nestedJoin();
                try self.lx.expect("ON");
                try self.put("ON");
                try self.condition();
            }
        }

        fn nestedJoin(self: *Self) Error!void {
            while (!try self.peekIs("ON")) {
                const src = self.lx.source;
                const token = try self.lx.peek();
                if (token.is(src, "INNER") or token.is(src, "JOIN")) {
                    _ = try self.lx.take("INNER");
                    try self.put("JOIN");
                } else if (try self.lx.take("LEFT")) {
                    try self.put("LEFT JOIN");
                } else if (try self.lx.take("RIGHT")) {
                    try self.put("RIGHT JOIN");
                } else if (try self.lx.take("FULL")) {
                    try self.put("FULL JOIN");
                } else return error.Syntax;
                _ = try self.lx.take("OUTER");
                try self.lx.expect("JOIN");
                try self.tableSource(false);
                if (!try self.peekIs("ON")) try self.nestedJoin();
                try self.lx.expect("ON");
                try self.put("ON");
                try self.condition();
            }
        }

        fn addSource(self: *Self, start: usize, table: ?usize, cte: ?usize) Error!void {
            if (self.source_count == max_sources) return error.TooManyItems;
            var from = start;
            while (from < self.out.len and self.out.bytes[from] == ' ') from += 1;
            self.sources[self.source_count] = .{ .alias_start = from, .alias_len = self.out.len - from, .table = table, .cte = cte };
            self.source_count += 1;
        }

        /// `[AS] alias [(columns)]`; whether one was written.
        fn sourceAlias(self: *Self, table: ?usize, cte: ?usize) Error!bool {
            const src = self.lx.source;
            const as = try self.lx.take("AS");
            const token = try self.lx.peek();
            if (!as and !aliasToken(token, src)) return false;
            if (token.kind != .word and token.kind != .quoted) return error.Syntax;
            _ = try self.lx.next();
            try self.put("AS");
            const start = self.out.len;
            var buffer: [name_bytes]u8 = undefined;
            try self.out.name(try lexer.nameOf(token, src, &buffer));
            try self.addSource(start, table, cte);
            return true;
        }

        fn tableHints(self: *Self) Error!void {
            const src = self.lx.source;
            var group = false;
            if (try self.peekIs("WITH") and (try self.lx.second()).symbol(src, "(")) {
                _ = try self.lx.next();
                group = true;
            } else if (try self.peekSymbol("(")) {
                const second = try self.lx.second();
                for ([_][]const u8{ "NOLOCK", "READUNCOMMITTED", "READPAST", "UPDLOCK", "ROWLOCK", "HOLDLOCK", "TABLOCK", "TABLOCKX", "XLOCK", "NOWAIT", "PAGLOCK" }) |hint| if (second.is(src, hint)) {
                    group = true;
                };
            }
            if (!group) return;
            try self.lx.expectSymbol("(");
            var look = self.lx;
            _ = try self.lx.skipGroup();
            while (look.position < self.lx.position) {
                const token = try look.next();
                if (token.is(src, "UPDLOCK") or token.is(src, "XLOCK") or token.is(src, "TABLOCKX")) self.lock = true;
                if (token.is(src, "READPAST")) self.skip_locked = true;
                if (token.is(src, "NOWAIT")) self.no_wait = true;
            }
        }

        fn tableSource(self: *Self, lateral: bool) Error!void {
            try self.enter();
            defer self.leave();
            const src = self.lx.source;
            const start = self.out.len;
            const token = try self.lx.peek();
            if (token.symbol(src, "(")) {
                _ = try self.lx.next();
                if (try self.queryStart() or try self.peekIs("VALUES")) {
                    const items = self.item_count;
                    try self.put("(");
                    try self.query();
                    try self.lx.expectSymbol(")");
                    try self.put(")");
                    const columns: Columns = .{ .first = items, .end = self.derived_end };
                    if (try self.pivot(start, columns)) return;
                    if (!try self.sourceAlias(null, null)) {
                        // SQL Server asks for an alias; so do the names here.
                        return error.Syntax;
                    }
                    if (try self.peekSymbol("(")) try self.columnList(null);
                    return;
                }
                try self.put("(");
                try self.sourceList();
                try self.lx.expectSymbol(")");
                return self.put(")");
            }
            if (token.is(src, "OPENJSON") and (try self.lx.second()).symbol(src, "(")) return self.openJson();
            if (token.is(src, "STRING_SPLIT") and (try self.lx.second()).symbol(src, "(")) {
                _ = try self.lx.next();
                try self.lx.expectSymbol("(");
                try self.put("( SELECT value , ordinal FROM unnest ( string_to_array ( tsql_str (");
                try self.expression();
                try self.lx.expectSymbol(",");
                try self.put(") ,");
                try self.expression();
                if (try self.lx.takeSymbol(",")) try self.skipValue();
                try self.lx.expectSymbol(")");
                try self.put(") ) WITH ORDINALITY AS _u ( value , ordinal ) )");
                return self.functionAlias("STRING_SPLIT");
            }
            if (token.is(src, "OPENROWSET") or token.is(src, "OPENQUERY") or token.is(src, "CHANGETABLE") or token.is(src, "CONTAINSTABLE") or token.is(src, "FREETEXTTABLE")) return self.unsupported(token.text(src));
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.tableHints();
            if (!name.variable and try self.peekSymbol("(")) {
                // A table function.
                if (name.schema.len != 0) {
                    try self.schemaName(name.schema);
                    try self.out.raw(".");
                    try self.bareName(name.name);
                } else if (std.ascii.eqlIgnoreCase(name.name, "GENERATE_SERIES")) try self.put("generate_series") else try self.out.name(name.name);
                try self.arguments(.{});
                return self.functionAlias(name.name);
            }
            if (lateral) try self.put("( SELECT * FROM");
            // sys.tables, INFORMATION_SCHEMA.COLUMNS, ...
            if (std.ascii.eqlIgnoreCase(name.schema, "sys") or std.ascii.eqlIgnoreCase(name.schema, "INFORMATION_SCHEMA")) {
                const information = name.schema.len != 3;
                var lowered: [64]u8 = undefined;
                if (name.name.len > lowered.len) return error.NameCapacity;
                for (name.name, 0..) |byte, index| lowered[index] = std.ascii.toLower(byte);
                const wanted = lowered[0..name.name.len];
                if (!information and std.mem.eql(u8, wanted, "databases")) {
                    try self.put("( SELECT _d.* FROM");
                    try self.put(catalog.view("databases").?);
                    try self.put("_d )");
                } else try self.put((if (information) catalog.information(wanted) else catalog.view(wanted)) orelse return self.unsupportedObject(name));
                if (lateral) try self.put("_l )");
                return self.functionAlias(name.name);
            }
            const cte = if (name.schema.len == 0 and !name.variable) try self.findCte(name.name) else null;
            const mark = self.out.len;
            var table: ?usize = null;
            if (cte) |index| {
                try self.cteName(index);
                table = self.ctes[index].base;
            } else {
                table = self.lookup(name);
                try self.tableName(name);
            }
            if (lateral) try self.put("_l )");
            if (try self.pivot(start, .{ .table = table })) return;
            if (!try self.sourceAlias(table, cte)) {
                if (lateral) return self.functionAlias(name.name);
                // Its own name qualifies its columns.
                var from = mark;
                if (cte == null and !temporary(name)) from = mark + (std.mem.indexOf(u8, self.out.bytes[mark..self.out.len], "\".\"") orelse 0) + 2;
                try self.addSource(from, table, cte);
            }
            try self.tableHints();
        }

        fn unsupportedObject(self: *Self, name: Object) Error {
            var text: [128]u8 = undefined;
            const shown = std.fmt.bufPrint(&text, "the system view {s}.{s}", .{ name.schema, name.name }) catch "this system view";
            return self.unsupported(shown);
        }

        /// The alias of a derived source, its own name when none is written.
        fn functionAlias(self: *Self, name: []const u8) Error!void {
            if (try self.sourceAlias(null, null)) {
                try self.tableHints();
                if (try self.peekSymbol("(")) try self.columnList(null);
                return;
            }
            try self.put("AS");
            const start = self.out.len;
            try self.out.name(name);
            try self.addSource(start, null, null);
        }

        const Columns = struct { first: usize = 0, end: usize = 0, table: ?usize = null };

        /// PIVOT / UNPIVOT after the source written since `start`.
        fn pivot(self: *Self, start: usize, columns: Columns) Error!bool {
            const src = self.lx.source;
            // `src AS s PIVOT (...)` as well as `src PIVOT (...)`.
            var look = self.lx;
            _ = try look.take("AS");
            const ahead = try look.next();
            var wanted = ahead;
            if (!ahead.is(src, "PIVOT") and !ahead.is(src, "UNPIVOT") and aliasToken(ahead, src)) {
                wanted = try look.next();
            }
            const unpivot = wanted.is(src, "UNPIVOT");
            if (!unpivot and !wanted.is(src, "PIVOT")) return false;
            if (!(try look.peek()).symbol(src, "(")) return false;
            self.lx = look;
            try self.lx.expectSymbol("(");
            const end = self.out.len;
            try self.put("( SELECT");
            var groups: usize = 0;
            if (unpivot) {
                const value = try self.identifier();
                try self.lx.expect("FOR");
                const label = try self.identifier();
                try self.lx.expect("IN");
                const list = self.lx.position;
                try self.lx.expectSymbol("(");
                _ = try self.lx.skipGroup();
                try self.lx.expectSymbol(")");
                groups = try self.otherColumns(columns, null, list, true);
                if (groups != 0) try self.put(",");
                try self.put("_u._n AS");
                try self.columnName(null, label);
                try self.put(", _u._v AS");
                try self.columnName(null, value);
                try self.put("FROM");
                try self.out.moveBefore(start, end);
                try self.put("AS _p CROSS JOIN LATERAL ( VALUES");
                var items: Lexer = .{ .source = src, .position = list };
                try items.expectSymbol("(");
                while (true) {
                    const column = try items.next();
                    var buffer: [name_bytes]u8 = undefined;
                    try self.put("(");
                    try self.out.string(try lexer.nameOf(column, src, &buffer));
                    try self.put(", _p.");
                    try self.bareName(try lexer.nameOf(column, src, &buffer));
                    try self.put(")");
                    if (!try items.takeSymbol(",")) break;
                    try self.put(",");
                }
                try self.put(") AS _u ( _n , _v ) WHERE _u._v IS NOT NULL )");
            } else {
                const aggregate_name = try self.identifier();
                try self.lx.expectSymbol("(");
                const value = try self.lx.next();
                try self.lx.expectSymbol(")");
                try self.lx.expect("FOR");
                const label = try self.identifier();
                try self.lx.expect("IN");
                const list = self.lx.position;
                try self.lx.expectSymbol("(");
                _ = try self.lx.skipGroup();
                try self.lx.expectSymbol(")");
                groups = try self.otherColumns(columns, .{ label, value }, list, false);
                var items: Lexer = .{ .source = src, .position = list };
                try items.expectSymbol("(");
                var first = groups == 0;
                while (true) : (first = false) {
                    const column = try items.next();
                    var buffer: [name_bytes]u8 = undefined;
                    if (!first) try self.put(",");
                    const kind = aggregate_name.text(src);
                    const integer = std.ascii.eqlIgnoreCase(kind, "COUNT");
                    const summed = std.ascii.eqlIgnoreCase(kind, "SUM");
                    if (integer) try self.put("CAST (");
                    if (summed) try self.put("tsql_sum (");
                    try self.put(kind);
                    try self.put("(");
                    if (value.symbol(src, "*")) try self.put("*") else {
                        try self.put("_p.");
                        try self.bareName(try lexer.nameOf(value, src, &buffer));
                    }
                    try self.put(") FILTER ( WHERE tsql_eq ( tsql_str ( _p.");
                    try self.bareName(try lexer.nameOf(label, src, &buffer));
                    try self.put(") ,");
                    try self.out.string(try lexer.nameOf(column, src, &buffer));
                    try self.put(") )");
                    if (integer) try self.put("AS integer )");
                    if (summed) try self.put(")");
                    try self.put("AS");
                    try self.columnName(null, column);
                    if (!try items.takeSymbol(",")) break;
                }
                try self.put("FROM");
                try self.out.moveBefore(start, end);
                try self.put("AS _p");
                if (groups != 0) {
                    try self.put("GROUP BY");
                    _ = try self.otherColumns(columns, .{ label, value }, list, false);
                }
                try self.put(")");
            }
            if (!try self.sourceAlias(null, null)) return error.Syntax;
            return true;
        }

        /// The source's columns but the ones PIVOT / UNPIVOT uses.
        fn otherColumns(self: *Self, columns: Columns, used: ?[2]Token, list: usize, listed: bool) Error!usize {
            const src = self.lx.source;
            var count: usize = 0;
            var index: usize = 0;
            while (true) : (index += 1) {
                var buffer: [name_bytes]u8 = undefined;
                var name: []const u8 = undefined;
                if (columns.table) |table| {
                    name = (self.host.column(table, index) orelse break).name;
                } else {
                    if (columns.first + index >= columns.end) break;
                    const item = self.items[columns.first + index];
                    if (item.star or item.label.kind == .eof) return self.unsupported("PIVOT over a source whose columns are not named");
                    name = if (item.label.kind == .string) try lexer.stringOf(item.label, src, &buffer) else try lexer.nameOf(item.label, src, &buffer);
                }
                var other: [name_bytes]u8 = undefined;
                var taken = false;
                if (used) |both| for (both) |token| {
                    if (token.kind == .symbol) continue;
                    if (std.ascii.eqlIgnoreCase(try lexer.nameOf(token, src, &other), name)) taken = true;
                };
                if (listed) {
                    var items: Lexer = .{ .source = src, .position = list };
                    try items.expectSymbol("(");
                    while (true) {
                        if (std.ascii.eqlIgnoreCase(try lexer.nameOf(try items.next(), src, &other), name)) taken = true;
                        if (!try items.takeSymbol(",")) break;
                    }
                }
                if (taken) continue;
                if (count != 0) try self.put(",");
                try self.put("_p.");
                try self.bareName(name);
                count += 1;
            }
            if (index == 0) return self.unsupported("PIVOT over a source whose columns are not known");
            return count;
        }

        /// OPENJSON(json [, path]) [WITH (name type ['path'] [AS JSON], ...)]
        fn openJson(self: *Self) Error!void {
            const src = self.lx.source;
            _ = try self.lx.next();
            try self.lx.expectSymbol("(");
            const json = self.lx.position;
            try self.skipValue();
            var path: ?usize = null;
            if (try self.lx.takeSymbol(",")) {
                path = self.lx.position;
                try self.skipValue();
            }
            try self.lx.expectSymbol(")");
            if (!try self.lx.take("WITH")) {
                try self.put("( SELECT _e.key , _e.value , _e.type FROM ( SELECT CAST ( JSON_QUERY ( CAST (");
                try self.again(json, expression);
                try self.put("AS jsonb ) ,");
                if (path) |position| try self.again(position, expression) else try self.put("'$'");
                try self.put(") AS jsonb ) AS _j ) _d CROSS JOIN LATERAL (");
                try self.put("SELECT CAST ( _a.o - 1 AS text ) AS key , CASE jsonb_typeof ( _a.v ) WHEN 'null' THEN NULL ELSE _a.v #>> '{}' END AS value , " ++ json_type ++ " AS type , _a.o AS _o FROM jsonb_array_elements ( CASE jsonb_typeof ( _d._j ) WHEN 'array' THEN _d._j ELSE '[]' END ) WITH ORDINALITY AS _a ( v , o )");
                try self.put("UNION ALL SELECT _b.k , CASE jsonb_typeof ( _b.v ) WHEN 'null' THEN NULL ELSE _b.v #>> '{}' END , " ++ json_type_b ++ " , 0 FROM jsonb_each ( CASE jsonb_typeof ( _d._j ) WHEN 'object' THEN _d._j ELSE '{}' END ) AS _b ( k , v ) ) _e ORDER BY _e._o )");
                return self.functionAlias("OPENJSON");
            }
            try self.lx.expectSymbol("(");
            try self.put("( SELECT * FROM JSON_TABLE ( CAST (");
            try self.again(json, expression);
            try self.put("AS jsonb ) ,");
            // Each element of an array, or the object itself.
            if (path) |position| {
                try self.again(position, expression);
                if (self.out.bytes[self.out.len - 1] != '\'') return self.unsupported("OPENJSON with a computed path");
                self.out.len -= 1;
                try self.out.raw("[*]'");
            } else try self.put("'$[*]'");
            try self.put("COLUMNS (");
            var first = true;
            while (true) : (first = false) {
                if (!first) try self.put(",");
                const name = try self.identifier();
                var buffer: [name_bytes]u8 = undefined;
                const text = try lexer.nameOf(name, src, &buffer);
                try self.out.name(text);
                const spec = try tsql_types.parse(&self.lx);
                const token = try self.lx.peek();
                const written: ?Token = if (token.kind == .string) try self.lx.next() else null;
                var as_json = false;
                if (try self.lx.take("AS")) {
                    try self.lx.expect("JSON");
                    as_json = true;
                }
                if (as_json) try self.put("jsonb") else try self.valueType(spec);
                try self.put("PATH");
                if (written) |given| {
                    const raw = given.text(src);
                    try self.put(if (given.national) raw[1..] else raw);
                } else {
                    try self.put("'$.\"");
                    try self.out.raw(text);
                    try self.out.raw("\"'");
                }
                if (as_json) try self.put("WITHOUT WRAPPER");
                if (!try self.lx.takeSymbol(",")) break;
            }
            try self.lx.expectSymbol(")");
            try self.put(") ) AS _t )");
            try self.functionAlias("OPENJSON");
        }

        const json_type = "CASE jsonb_typeof ( _a.v ) WHEN 'null' THEN 0 WHEN 'string' THEN 1 WHEN 'number' THEN 2 WHEN 'boolean' THEN 3 WHEN 'array' THEN 4 ELSE 5 END";
        const json_type_b = "CASE jsonb_typeof ( _b.v ) WHEN 'null' THEN 0 WHEN 'string' THEN 1 WHEN 'number' THEN 2 WHEN 'boolean' THEN 3 WHEN 'array' THEN 4 ELSE 5 END";

        // ---- FOR JSON / FOR XML ---------------------------------------------

        fn forJson(self: *Self, start: usize, block: Block) Error!void {
            const src = self.lx.source;
            try self.lx.expect("FOR");
            try self.lx.expect("JSON");
            const auto = try self.lx.take("AUTO");
            if (!auto) try self.lx.expect("PATH");
            var root: ?Token = null;
            var rooted = false;
            var wrapped = true;
            var nulls = false;
            while (try self.lx.takeSymbol(",")) {
                if (try self.lx.take("ROOT")) {
                    rooted = true;
                    if (try self.lx.takeSymbol("(")) {
                        root = try self.lx.next();
                        try self.lx.expectSymbol(")");
                    }
                } else if (try self.lx.take("WITHOUT_ARRAY_WRAPPER")) {
                    wrapped = false;
                } else if (try self.lx.take("INCLUDE_NULL_VALUES")) {
                    nulls = true;
                } else return error.Syntax;
            }
            if (auto and self.joined) return self.unsupported("FOR JSON AUTO over a join (use FOR JSON PATH)");
            var dotted = false;
            for (self.items[block.first_item..block.item_end]) |item| {
                if (item.label.kind == .eof and !item.star) return self.unsupported("FOR JSON over a column without a name");
                if (item.label.kind != .eof and item.label.kind != .word and std.mem.indexOfScalar(u8, item.label.text(src), '.') != null) dotted = true;
            }
            const end = self.out.len;
            try self.put("SELECT");
            if (rooted) {
                var buffer: [name_bytes]u8 = undefined;
                try self.put("'{\"");
                try self.out.raw(if (root) |token| try lexer.stringOf(token, src, &buffer) else "root");
                try self.out.raw("\":' ||");
            }
            if (wrapped) try self.put("'[' ||");
            // SQL Server writes a slash as \/; an escaped backslash stands
            // aside meanwhile, and a slash that is escaped already stays.
            try self.put("replace ( replace ( replace ( replace (");
            try self.put("string_agg ( CAST (");
            if (!nulls) try self.put("json_strip_nulls (");
            try self.put("row_to_json (");
            if (dotted) try self.jsonRow(block, "", 0) else try self.put("_j");
            try self.put(")");
            if (!nulls) try self.put(")");
            try self.put("AS text ) , ',' )");
            try self.put(", '\\\\' , chr (1) ) , '\\/' , '/' ) , '/' , '\\/' ) , chr (1) , '\\\\' )");
            if (wrapped) try self.put("|| ']'");
            if (rooted) try self.put("|| '}'");
            try self.put("AS \"JSON_F52E2B61-18A1-11d1-B105-00805F49916B\" FROM (");
            try self.out.moveBefore(start, end);
            try self.put(") AS _j");
            if (self.depth == 1) try self.put("HAVING count (*) > 0");
        }

        /// One object of a FOR JSON PATH row: the columns named under
        /// `prefix`, a dotted name's first part once, as a nested object.
        fn jsonRow(self: *Self, block: Block, prefix: []const u8, level: usize) Error!void {
            if (level == 8) return error.StatementTooDeep;
            const src = self.lx.source;
            try self.put("( SELECT _r FROM ( SELECT");
            var first = true;
            for (self.items[block.first_item..block.item_end], block.first_item..) |item, index| {
                if (item.star) return self.unsupported("FOR JSON PATH with * beside dotted names");
                var buffer: [name_bytes]u8 = undefined;
                const label = if (item.label.kind == .string) try lexer.stringOf(item.label, src, &buffer) else try lexer.nameOf(item.label, src, &buffer);
                if (!std.mem.startsWith(u8, label, prefix)) continue;
                const rest = label[prefix.len..];
                const dot = std.mem.indexOfScalar(u8, rest, '.');
                if (dot) |at| {
                    // Written with the first of its columns.
                    const group = label[0 .. prefix.len + at + 1];
                    const seen = for (self.items[block.first_item..index]) |before| {
                        var other: [name_bytes]u8 = undefined;
                        const text = if (before.label.kind == .string) try lexer.stringOf(before.label, src, &other) else try lexer.nameOf(before.label, src, &other);
                        if (std.mem.startsWith(u8, text, group)) break true;
                    } else false;
                    if (seen) continue;
                    if (!first) try self.put(",");
                    try self.jsonRow(block, group, level + 1);
                    try self.put("AS");
                    try self.out.name(rest[0..at]);
                } else {
                    if (!first) try self.put(",");
                    try self.put("_j.");
                    try self.bareName(label);
                    try self.put("AS");
                    try self.out.name(rest);
                }
                first = false;
            }
            try self.put(") AS _r )");
        }

        /// The one shape of FOR XML in wide use: PATH('') over one unnamed
        /// text column, which joins the rows' text.
        fn forXml(self: *Self, start: usize) Error!void {
            const src = self.lx.source;
            try self.lx.expect("FOR");
            try self.lx.expect("XML");
            if (!try self.lx.take("PATH")) return self.unsupported("FOR XML other than PATH('')");
            try self.lx.expectSymbol("(");
            const name = try self.lx.next();
            const raw = name.text(src);
            if (name.kind != .string or raw[raw.len - 2] != '\'' or raw.len > 3) return self.unsupported("FOR XML other than PATH('')");
            try self.lx.expectSymbol(")");
            while (try self.lx.takeSymbol(",")) {
                if (!try self.lx.take("TYPE")) return self.unsupported("this FOR XML option");
                self.xml_type = true;
            }
            const typed = self.xml_type;
            try self.out.insert(start, " SELECT string_agg ( tsql_xmltext ( _x._v ) , '' ) FROM (");
            try self.put(") AS _x ( _v )");
            self.xml_type = typed;
        }

        // ---- statements -----------------------------------------------------

        /// One SELECT, INSERT, UPDATE, DELETE or MERGE, WITH included.
        pub fn statement(self: *Self) Error!Outcome {
            const src = self.lx.source;
            var outcome: Outcome = .{};
            const start = self.out.len;
            if (try self.lx.take("WITH")) {
                const with = self.lx.position;
                try self.withClause();
                const token = try self.lx.peek();
                if (token.is(src, "DELETE") or token.is(src, "UPDATE")) if (try self.targetsCte()) |index| {
                    // Through an entry: its rows carry their address.
                    self.out.len = start;
                    self.cte_count = 0;
                    self.addressed = index;
                    self.lx.position = with;
                    try self.addressedClause(index);
                };
            }
            const token = try self.lx.peek();
            if (token.is(src, "INSERT")) self.no_image = "deleted" else if (token.is(src, "DELETE")) self.no_image = "inserted";
            if (token.is(src, "INSERT")) return self.insertStatement(start);
            if (token.is(src, "UPDATE")) return self.updateStatement(start);
            if (token.is(src, "DELETE")) return self.deleteStatement(start);
            if (token.is(src, "MERGE")) return self.mergeStatement(start);
            self.allow_targets = true;
            defer self.allow_targets = false;
            try self.query();
            outcome.targets = self.target_count;
            outcome.into = self.into;
            // CREATE TABLE ... AS goes before the statement's WITH.
            if (self.into) std.mem.rotate(u8, self.out.bytes[start .. self.into_start + self.into_length], self.into_start - start);
            outcome.rows = !self.into and outcome.targets == 0;
            if (self.lock and !self.into and !self.aggregated) {
                try self.put("FOR UPDATE");
                if (self.skip_locked) try self.put("SKIP LOCKED") else if (self.no_wait) try self.put("NOWAIT");
            } else if (self.skip_locked and !self.into and !self.aggregated) try self.put("FOR SHARE SKIP LOCKED");
            return outcome;
        }

        fn targetsCte(self: *Self) Error!?usize {
            var look = self.lx;
            const src = look.source;
            _ = try look.next();
            if (try look.take("TOP")) return null;
            _ = try look.take("FROM");
            const token = try look.next();
            if (token.kind != .word and token.kind != .quoted) return null;
            if ((try look.peek()).symbol(src, ".")) return null;
            var buffer: [name_bytes]u8 = undefined;
            return self.findCte(try lexer.nameOf(token, src, &buffer));
        }

        /// The WITH clause again, entry `wanted` with its rows' addresses.
        fn addressedClause(self: *Self, wanted: usize) Error!void {
            try self.put("WITH");
            var index: usize = 0;
            while (true) : (index += 1) {
                const name = try self.identifier();
                self.ctes[index] = .{ .name = name };
                try self.cteName(index);
                if (try self.peekSymbol("(")) {
                    if (index == wanted) return self.unsupported("an UPDATE or DELETE through a WITH entry with a column list");
                    try self.columnList(null);
                }
                try self.lx.expect("AS");
                try self.lx.expectSymbol("(");
                try self.put("AS (");
                self.address = index == wanted;
                try self.query();
                self.ctes[index].base = self.last_table;
                self.cte_count = index + 1;
                if (index == wanted and self.last_table == null) return self.unsupported("an UPDATE or DELETE through a WITH entry over more than one table");
                try self.lx.expectSymbol(")");
                try self.put(")");
                if (!try self.lx.takeSymbol(",")) return;
                try self.put(",");
            }
        }

        /// Skips tokens to the clause that follows an expression list:
        /// OUTPUT, FROM, WHERE, the end or another statement.
        fn skipClause(self: *Self) Error!void {
            const src = self.lx.source;
            var cases: usize = 0;
            while (true) {
                const token = try self.lx.peek();
                if (token.kind == .eof or token.symbol(src, ";") or token.symbol(src, ")")) return;
                if (token.kind == .word) {
                    if (token.is(src, "CASE")) cases += 1;
                    if (token.is(src, "END") and cases != 0) {
                        cases -= 1;
                        _ = try self.lx.next();
                        continue;
                    }
                    if (cases == 0) {
                        for ([_][]const u8{ "OUTPUT", "FROM", "WHERE", "OPTION", "WHEN" }) |stop| if (token.is(src, stop)) return;
                        if (lexer.isStarter(token.text(src))) return;
                    }
                }
                _ = try self.lx.next();
                if (token.symbol(src, "(")) _ = try self.lx.skipGroup();
                if (token.symbol(src, ".")) _ = try self.lx.next();
            }
        }

        /// `target op= value`: the value with the current one.
        pub fn compound(self: *Self, target: Token, table: ?usize, operator: u8) Error!void {
            const form: []const u8 = switch (operator) {
                '+' => "tsql_add (",
                '-' => "tsql_sub (",
                '/' => "tsql_div (",
                else => "(",
            };
            try self.put(form);
            if (target.kind == .variable) {
                try self.put("");
                try self.host.variable(target.text(self.lx.source)[1..], self.out);
            } else try self.columnName(table, target);
            try self.put(switch (operator) {
                '+', '-', '/' => ",",
                '*' => "*",
                '%' => "%",
                '&' => "&",
                '|' => "|",
                else => "#",
            });
            try self.put("(");
            try self.expression();
            try self.put(") )");
        }

        /// The clauses of one SET item.
        const Assignment = struct { column: Token, operator: u8, value: usize };

        fn assignment(self: *Self) Error!Assignment {
            const src = self.lx.source;
            var column = try self.lx.next();
            if (column.kind == .variable) return self.unsupported("SET @variable = ... in an UPDATE (use OUTPUT)");
            if (column.kind != .word and column.kind != .quoted) return error.Syntax;
            while (try self.lx.takeSymbol(".")) column = try self.identifier();
            const operator = try self.lx.next();
            const text = operator.text(src);
            if (operator.kind != .symbol or text[text.len - 1] != '=' or text.len > 2 or (text.len == 2 and std.mem.indexOfScalar(u8, "+-*/%&|^", text[0]) == null)) return error.Syntax;
            return .{ .column = column, .operator = if (text.len == 2) text[0] else '=', .value = self.lx.position };
        }

        fn assignedValue(self: *Self, item: Assignment, table: ?usize) Error!void {
            const saved = self.lx.position;
            self.lx.position = item.value;
            if (item.operator == '=') try self.expression() else try self.compound(item.column, table, item.operator);
            if (self.lx.position < saved) self.lx.position = saved;
        }

        /// OUTPUT's clause, at `position`, as RETURNING. `INTO` ends it.
        fn returning(self: *Self, position: ?usize, start: usize) Error!bool {
            const saved = position orelse return false;
            const after = self.lx.position;
            self.lx.position = saved;
            defer self.lx.position = @max(after, self.lx.position);
            try self.put("RETURNING");
            self.images = true;
            defer self.images = false;
            while (true) {
                try self.outputItem();
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
            if (!try self.lx.take("INTO")) return true;
            // The rows go to a table: WITH _o AS (this) INSERT INTO it.
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.wrap(start, " WITH _o AS (", ") INSERT INTO");
            try self.tableName(name);
            const table = self.lookup(name);
            if (try self.peekSymbol("(")) try self.columnList(table) else if (table) |known| try self.insertable(known, true);
            try self.put("SELECT * FROM _o");
            return false;
        }

        /// A row image's name, or another qualifier's.
        fn imageName(self: *Self, name: []const u8) Error!void {
            if (self.images) {
                if (std.ascii.eqlIgnoreCase(name, "inserted")) return self.put("new");
                if (std.ascii.eqlIgnoreCase(name, "deleted")) return self.put("old");
            }
            try self.out.name(name);
        }

        fn outputItem(self: *Self) Error!void {
            const start = self.lx.position;
            const src = self.lx.source;
            const first = try self.lx.peek();
            if (self.no_image.len != 0) {
                // PostgreSQL's NEW and OLD are NULL there.
                var look = self.lx;
                while (true) {
                    const token = try look.next();
                    if (token.symbol(src, "(")) {
                        _ = try look.skipGroup();
                        continue;
                    }
                    if (token.kind == .eof or token.symbol(src, ",") or token.symbol(src, ";")) break;
                    if (token.is(src, "FROM") or token.is(src, "VALUES") or token.is(src, "SELECT") or token.is(src, "WHERE") or token.is(src, "INTO")) break;
                    if (token.is(src, self.no_image) and (try look.peek()).symbol(src, ".")) return self.unsupported("This row image in the OUTPUT of an INSERT or DELETE");
                }
            }
            if ((first.is(src, "inserted") or first.is(src, "deleted")) and self.lx.position < src.len) {
                var look = self.lx;
                _ = try look.next();
                try look.expectSymbol(".");
                if (try look.takeSymbol("*")) {
                    self.lx = look;
                    return self.put(if (first.is(src, "inserted")) "new.*" else "old.*");
                }
            }
            const mark = self.out.len;
            try self.expression();
            // The images' names, as the expression wrote them.
            try self.replaceImages(mark);
            if (try self.lx.take("AS")) {
                const name = try self.lx.next();
                return self.alias(name);
            }
            const next = try self.lx.peek();
            if (aliasToken(next, src)) {
                _ = try self.lx.next();
                return self.alias(next);
            }
            if (first.is(src, "$action")) {
                try self.put("AS");
                return self.out.name("$action");
            }
            if (self.lastName(start)) |label| return self.alias(label);
            try self.put("AS");
            try self.out.name(no_name);
        }

        /// `"inserted".` and `"deleted".` written since `mark`.
        fn replaceImages(self: *Self, mark: usize) Error!void {
            var at = mark;
            while (at + 11 <= self.out.len) : (at += 1) {
                if (self.out.bytes[at] == '\'') {
                    // A string constant.
                    at += 1;
                    while (at < self.out.len and self.out.bytes[at] != '\'') at += 1;
                    continue;
                }
                const text = self.out.bytes[at..self.out.len];
                const size: usize = if (std.ascii.startsWithIgnoreCase(text, "\"inserted\".")) 11 else if (std.ascii.startsWithIgnoreCase(text, "\"deleted\".")) 10 else continue;
                const image = if (size == 11) "new." else "old.";
                @memcpy(text[0..4], image);
                std.mem.copyForwards(u8, self.out.bytes[at + 4 ..], self.out.bytes[at + size .. self.out.len]);
                self.out.len -= size - 4;
            }
        }

        /// `(a, b)`: the columns an INSERT without a list gives values, when
        /// some column takes none (`always`: even when all do).
        fn insertable(self: *Self, table: usize, always: bool) Error!void {
            var special = always;
            const explicit = self.host.identityInsert(table);
            var index: usize = 0;
            while (self.host.column(table, index)) |column| : (index += 1) if (column.computed or (column.identity and !explicit)) {
                special = true;
            };
            if (!special) return;
            try self.put("(");
            var first = true;
            index = 0;
            while (self.host.column(table, index)) |column| : (index += 1) {
                if (column.computed or (column.identity and !explicit)) continue;
                if (!first) try self.put(",");
                first = false;
                try self.out.name(column.name);
            }
            if (first) return error.Syntax;
            try self.put(")");
        }

        fn insertStatement(self: *Self, start: usize) Error!Outcome {
            _ = try self.lx.next();
            const limit = try self.topClause();
            _ = try self.lx.take("INTO");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            const table = self.lookup(name);
            try self.tableHints();
            try self.put("INSERT INTO");
            try self.tableName(name);
            const has_list = try self.peekSymbol("(") and !try self.queryStartInGroup();
            if (has_list) try self.columnList(table);
            var output: ?usize = null;
            if (try self.lx.take("OUTPUT")) {
                output = self.lx.position;
                try self.skipOutput();
            }
            if (try self.lx.take("DEFAULT")) {
                try self.lx.expect("VALUES");
                try self.put("DEFAULT VALUES");
            } else {
                if (!has_list) if (table) |known| {
                    try self.insertable(known, false);
                };
                if (table) |known| if (self.host.identityInsert(known)) try self.put("OVERRIDING SYSTEM VALUE");
                const body = self.out.len;
                if (try self.lx.take("VALUES")) {
                    try self.valueRows();
                } else if (try self.peekIs("EXEC") or try self.peekIs("EXECUTE")) {
                    return self.unsupported("INSERT ... EXEC");
                } else {
                    try self.query();
                    if (limit.position != null) {
                        try self.wrap(body, " SELECT * FROM (", ") AS _q");
                        try self.limitClause(.{ .limit = limit }, body);
                    }
                }
            }
            const rows = try self.returning(output, start);
            return .{ .inserted = table, .rows = rows };
        }

        fn queryStartInGroup(self: *Self) Error!bool {
            var look = self.lx;
            _ = try look.next();
            const token = try look.next();
            return token.is(look.source, "SELECT") or token.is(look.source, "WITH") or token.symbol(look.source, "(");
        }

        /// Skips OUTPUT's items and its INTO.
        fn skipOutput(self: *Self) Error!void {
            const src = self.lx.source;
            while (true) {
                const token = try self.lx.peek();
                if (token.kind == .eof or token.symbol(src, ";")) return;
                for ([_][]const u8{ "VALUES", "SELECT", "WITH", "DEFAULT", "FROM", "WHERE", "EXEC", "EXECUTE", "OPTION" }) |stop| if (token.is(src, stop)) return;
                _ = try self.lx.next();
                if (token.is(src, "INTO")) {
                    var buffer: NameBuffer = undefined;
                    _ = try self.object(&buffer);
                    if (try self.peekSymbol("(") and !try self.queryStartInGroup()) {
                        _ = try self.lx.next();
                        _ = try self.lx.skipGroup();
                    }
                    return;
                }
                if (token.symbol(src, "(")) _ = try self.lx.skipGroup();
                if (token.symbol(src, ".")) _ = try self.lx.next();
            }
        }

        /// The base table an UPDATE or DELETE names, and in which source its
        /// rows are: the alias in FROM, or the table itself.
        fn resolveTarget(self: *Self, name: Object, first: usize) Error!?usize {
            for (self.sources[first..self.source_count], first..) |item, index| {
                const text = self.out.bytes[item.alias_start..][0..item.alias_len];
                if (name.schema.len == 0 and text.len > 2 and std.ascii.eqlIgnoreCase(text[1 .. text.len - 1], name.name)) return index;
            }
            const table = self.lookup(name) orelse return null;
            for (self.sources[first..self.source_count], first..) |item, index| if (item.table == table) return index;
            return null;
        }

        fn updateStatement(self: *Self, start: usize) Error!Outcome {
            _ = try self.lx.next();
            const limit = try self.topClause();
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.tableHints();
            try self.lx.expect("SET");
            const set = self.lx.position;
            try self.skipClause();
            var output: ?usize = null;
            if (try self.lx.take("OUTPUT")) {
                output = self.lx.position;
                try self.skipOutput();
            }
            const from: ?usize = if (try self.lx.take("FROM")) self.lx.position else null;
            if (from == null and limit.position == null and self.addressed == null) {
                const table = self.lookup(name);
                try self.put("UPDATE");
                try self.tableName(name);
                try self.put("SET");
                const after = self.lx.position;
                self.lx.position = set;
                while (true) {
                    const item = try self.assignment();
                    try self.columnName(table, item.column);
                    try self.put("=");
                    try self.assignedValue(item, table);
                    if (!try self.lx.takeSymbol(",")) break;
                    try self.put(",");
                }
                self.lx.position = after;
                if (try self.lx.take("WHERE")) {
                    try self.put("WHERE");
                    try self.condition();
                }
                try self.skipOption();
                return .{ .rows = try self.returning(output, start) };
            }
            return self.updateJoined(start, name, limit, set, output, from);
        }

        fn skipOption(self: *Self) Error!void {
            if (!try self.lx.take("OPTION")) return;
            try self.lx.expectSymbol("(");
            _ = try self.lx.skipGroup();
        }

        /// UPDATE t SET c = e FROM ... WHERE ...: the joined rows give each
        /// target row's address and new values, and the table is updated by
        /// address (SQL Server's own reading: one matching row is used).
        fn updateJoined(self: *Self, start: usize, name: Object, limit: Limit, set: usize, output: ?usize, from: ?usize) Error!Outcome {
            const head = self.out.len;
            try self.put("FROM ( SELECT");
            const address_mark = self.out.len;
            const sources = self.source_count;
            defer self.source_count = sources;
            try self.put("FROM");
            const target = try self.targetSources(name, from, sources);
            if (try self.lx.take("WHERE")) {
                try self.put("WHERE");
                try self.condition();
            }
            const end = self.lx.position;
            const item = self.sources[target];
            const table = item.table orelse return self.unsupported("an UPDATE of a derived table");
            var qualifier: [name_bytes + 2]u8 = undefined;
            if (item.alias_len > qualifier.len) return error.NameCapacity;
            @memcpy(qualifier[0..item.alias_len], self.out.bytes[item.alias_start..][0..item.alias_len]);
            // The select list: the address, then each new value.
            const list_mark = self.out.len;
            try self.put(qualifier[0..item.alias_len]);
            try self.out.raw(if (item.cte != null) "._ctid AS _c" else ".ctid AS _c");
            self.lx.position = set;
            var count: usize = 0;
            while (true) {
                const assigned = try self.assignment();
                count += 1;
                if (!try self.standalone(assigned)) {
                    try self.put(", (");
                    try self.joinedValue(assigned, table, qualifier[0..item.alias_len]);
                    try self.put(") AS _v");
                    try self.out.print("{d}", .{count});
                } else try self.assignedSkip(assigned);
                if (!try self.lx.takeSymbol(",")) break;
            }
            try self.out.moveBefore(address_mark, list_mark);
            if (limit.position != null) try self.limitClause(.{ .limit = limit }, address_mark);
            try self.put(") AS _s WHERE _t.ctid = _s._c");
            // UPDATE t AS _t SET ...
            const update_mark = self.out.len;
            try self.put("UPDATE");
            try self.baseName(table, name);
            try self.put("AS _t SET");
            self.lx.position = set;
            count = 0;
            while (true) {
                const assigned = try self.assignment();
                count += 1;
                try self.columnName(table, assigned.column);
                try self.put("=");
                if (try self.standalone(assigned)) try self.assignedValue(assigned, table) else {
                    try self.put("_s._v");
                    try self.out.print("{d}", .{count});
                    try self.assignedSkip(assigned);
                }
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
            try self.out.moveBefore(head, update_mark);
            self.lx.position = end;
            try self.skipOption();
            return .{ .rows = try self.returning(output, start) };
        }

        fn assignedSkip(self: *Self, item: Assignment) Error!void {
            self.lx.position = item.value;
            try self.skipValue();
        }

        /// DEFAULT or a constant alone: assigned directly, with its column's
        /// type.
        fn standalone(self: *Self, item: Assignment) Error!bool {
            if (item.operator != '=') return false;
            var look: Lexer = .{ .source = self.lx.source, .position = item.value };
            const token = try look.next();
            const constant = token.kind == .string or token.kind == .integer or token.kind == .decimal or token.kind == .variable or
                token.is(look.source, "DEFAULT") or token.is(look.source, "NULL");
            if (!constant) return false;
            const next = try look.peek();
            return next.kind == .eof or next.symbol(look.source, ",") or next.symbol(look.source, ";") or (next.kind == .word and lexer.isBoundary(next.text(look.source)));
        }

        fn joinedValue(self: *Self, item: Assignment, table: usize, qualifier: []const u8) Error!void {
            self.lx.position = item.value;
            if (item.operator == '=') return self.expression();
            const mark = self.out.len;
            try self.compound(item.column, table, item.operator);
            // The column is the target's.
            const at = std.mem.indexOfScalarPos(u8, self.out.text(), mark, '"') orelse return;
            try self.out.insert(at, ".");
            try self.out.insert(at, qualifier);
        }

        /// The target's own table, as the engine names it.
        fn baseName(self: *Self, table: usize, name: Object) Error!void {
            var buffer: NameBuffer = undefined;
            if (self.lookup(name)) |known| if (known == table) return self.tableName(name);
            // Reached through an alias: read its name in FROM again.
            const saved = self.lx;
            defer self.lx = saved;
            self.lx.position = self.from_position;
            while (true) {
                const token = try self.lx.peek();
                if (token.kind == .eof) break;
                if (token.kind != .word and token.kind != .quoted and token.kind != .variable) {
                    _ = try self.lx.next();
                    continue;
                }
                const at = self.lx.position;
                const found = self.object(&buffer) catch {
                    self.lx.position = at;
                    _ = try self.lx.next();
                    continue;
                };
                if (self.lookup(found)) |known| if (known == table) return self.tableName(found);
            }
            return self.unsupported("this UPDATE or DELETE target");
        }

        /// Writes the sources (the FROM clause at `from`, or the target
        /// alone) and returns the target's.
        fn targetSources(self: *Self, name: Object, from: ?usize, first: usize) Error!usize {
            if (from) |position| {
                self.from_position = position;
                self.lx.position = position;
                try self.sourceList();
                if (try self.resolveTarget(name, first)) |found| return found;
                // `UPDATE t SET .. FROM other`: t itself joins the sources.
                const table = self.lookup(name) orelse return self.unsupported("this UPDATE or DELETE target");
                try self.put(",");
                const mark = self.out.len;
                try self.tableName(name);
                var at = mark;
                if (!temporary(name)) at = mark + (std.mem.indexOf(u8, self.out.bytes[mark..self.out.len], "\".\"") orelse 0) + 2;
                try self.addSource(at, table, null);
                return self.source_count - 1;
            }
            if (self.addressed) |index| {
                self.from_position = self.ctes[index].body;
                const mark = self.out.len;
                try self.cteName(index);
                try self.addSource(mark, self.ctes[index].base, index);
                return self.source_count - 1;
            }
            const mark = self.out.len;
            try self.tableName(name);
            var at = mark;
            if (!temporary(name)) at = mark + (std.mem.indexOf(u8, self.out.bytes[mark..self.out.len], "\".\"") orelse 0) + 2;
            try self.addSource(at, self.lookup(name), null);
            return self.source_count - 1;
        }

        fn deleteStatement(self: *Self, start: usize) Error!Outcome {
            _ = try self.lx.next();
            const limit = try self.topClause();
            _ = try self.lx.take("FROM");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.tableHints();
            var output: ?usize = null;
            if (try self.lx.take("OUTPUT")) {
                output = self.lx.position;
                try self.skipOutput();
            }
            const from: ?usize = if (try self.lx.take("FROM")) self.lx.position else null;
            if (from == null and limit.position == null and self.addressed == null) {
                try self.put("DELETE FROM");
                try self.tableName(name);
                if (try self.lx.take("WHERE")) {
                    try self.put("WHERE");
                    try self.condition();
                }
                try self.skipOption();
                return .{ .rows = try self.returning(output, start) };
            }
            const head = self.out.len;
            try self.put("WHERE _t.ctid IN ( SELECT");
            const list = self.out.len;
            const sources = self.source_count;
            defer self.source_count = sources;
            try self.put("FROM");
            const target = self.sources[try self.targetSources(name, from, sources)];
            const table = target.table orelse return self.unsupported("a DELETE from a derived table");
            var qualifier: [name_bytes + 2]u8 = undefined;
            if (target.alias_len > qualifier.len) return error.NameCapacity;
            @memcpy(qualifier[0..target.alias_len], self.out.bytes[target.alias_start..][0..target.alias_len]);
            if (try self.lx.take("WHERE")) {
                try self.put("WHERE");
                try self.condition();
            }
            const mark = self.out.len;
            try self.put(qualifier[0..target.alias_len]);
            try self.out.raw(if (target.cte != null) "._ctid" else ".ctid");
            try self.out.moveBefore(list, mark);
            if (limit.position != null) try self.limitClause(.{ .limit = limit }, list);
            try self.put(")");
            const delete = self.out.len;
            try self.put("DELETE FROM");
            try self.baseName(table, name);
            try self.put("AS _t");
            try self.out.moveBefore(head, delete);
            try self.skipOption();
            return .{ .rows = try self.returning(output, start) };
        }

        fn mergeStatement(self: *Self, start: usize) Error!Outcome {
            _ = try self.lx.next();
            if (try self.peekIs("TOP")) return self.unsupported("MERGE TOP");
            _ = try self.lx.take("INTO");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            const table = self.lookup(name);
            try self.put("MERGE INTO");
            try self.tableName(name);
            try self.tableHints();
            const sources = self.source_count;
            defer self.source_count = sources;
            _ = try self.sourceAlias(table, null);
            try self.tableHints();
            try self.lx.expect("USING");
            try self.put("USING");
            try self.tableSource(false);
            try self.lx.expect("ON");
            try self.put("ON");
            try self.condition();
            while (try self.lx.take("WHEN")) {
                try self.put("WHEN");
                if (try self.lx.take("NOT")) {
                    try self.lx.expect("MATCHED");
                    try self.put("NOT MATCHED");
                    if (try self.lx.take("BY")) {
                        if (try self.lx.take("SOURCE")) try self.put("BY SOURCE") else try self.lx.expect("TARGET");
                    }
                } else {
                    try self.lx.expect("MATCHED");
                    try self.put("MATCHED");
                }
                if (try self.lx.take("AND")) {
                    try self.put("AND");
                    try self.condition();
                }
                try self.lx.expect("THEN");
                try self.put("THEN");
                if (try self.lx.take("DELETE")) {
                    try self.put("DELETE");
                } else if (try self.lx.take("UPDATE")) {
                    try self.lx.expect("SET");
                    try self.put("UPDATE SET");
                    while (true) {
                        const item = try self.assignment();
                        try self.columnName(table, item.column);
                        try self.put("=");
                        try self.assignedValue(item, table);
                        if (!try self.lx.takeSymbol(",")) break;
                        try self.put(",");
                    }
                } else {
                    try self.lx.expect("INSERT");
                    try self.put("INSERT");
                    if (try self.peekSymbol("(")) try self.columnList(table) else if (table) |known| try self.insertable(known, false);
                    if (table) |known| if (self.host.identityInsert(known)) try self.put("OVERRIDING SYSTEM VALUE");
                    if (try self.lx.take("DEFAULT")) {
                        try self.lx.expect("VALUES");
                        try self.put("DEFAULT VALUES");
                    } else {
                        try self.lx.expect("VALUES");
                        try self.put("VALUES");
                        try self.arguments(.{});
                    }
                }
            }
            var output: ?usize = null;
            if (try self.lx.take("OUTPUT")) {
                output = self.lx.position;
                try self.skipOutput();
            }
            try self.skipOption();
            return .{ .inserted = table, .rows = try self.returning(output, start) };
        }
    };
}

/// A date part and the names SQL Server takes for it.
const date_parts = [_]struct { []const u8, []const []const u8 }{
    .{ "year", &.{ "year", "yy", "yyyy" } },
    .{ "quarter", &.{ "quarter", "qq", "q" } },
    .{ "month", &.{ "month", "mm", "m" } },
    .{ "dayofyear", &.{ "dayofyear", "dy", "y" } },
    .{ "day", &.{ "day", "dd", "d" } },
    .{ "week", &.{ "week", "wk", "ww" } },
    .{ "iso_week", &.{ "iso_week", "isowk", "isoww" } },
    .{ "weekday", &.{ "weekday", "dw", "w" } },
    .{ "hour", &.{ "hour", "hh" } },
    .{ "minute", &.{ "minute", "mi", "n" } },
    .{ "second", &.{ "second", "ss", "s" } },
    .{ "millisecond", &.{ "millisecond", "ms" } },
    .{ "microsecond", &.{ "microsecond", "mcs" } },
    .{ "nanosecond", &.{ "nanosecond", "ns" } },
    .{ "tzoffset", &.{ "tzoffset", "tz" } },
};

/// SERVERPROPERTY: what drivers and EF Core read a server's version by. The
/// version is the SQL Server release this dialect follows, not a claim about
/// the product, which ProductName and @@VERSION name.
const server_properties = [_][2][]const u8{
    .{ "ProductVersion", "'16.0.1000.6'" },
    .{ "ProductMajorVersion", "'16'" },
    .{ "ProductMinorVersion", "'0'" },
    .{ "ProductBuild", "'1000'" },
    .{ "ProductLevel", "'RTM'" },
    .{ "Edition", "'RamSQL'" },
    .{ "EngineEdition", "3" },
    .{ "Collation", "'SQL_Latin1_General_CP1_CI_AS'" },
    .{ "ServerName", "'RAMSQL'" },
    .{ "MachineName", "'RAMSQL'" },
    .{ "IsClustered", "0" },
    .{ "IsHadrEnabled", "0" },
    .{ "IsFullTextInstalled", "0" },
    .{ "IsXTPSupported", "0" },
    .{ "IsIntegratedSecurityOnly", "0" },
    .{ "IsSingleUser", "0" },
};

const windows_zones = [_][2][]const u8{
    .{ "UTC", "UTC" },                                       .{ "GMT Standard Time", "Europe/London" },
    .{ "Greenwich Standard Time", "Atlantic/Reykjavik" },    .{ "W. Europe Standard Time", "Europe/Berlin" },
    .{ "Central Europe Standard Time", "Europe/Budapest" },  .{ "Romance Standard Time", "Europe/Paris" },
    .{ "Central European Standard Time", "Europe/Warsaw" },  .{ "E. Europe Standard Time", "Europe/Chisinau" },
    .{ "GTB Standard Time", "Europe/Bucharest" },            .{ "FLE Standard Time", "Europe/Kiev" },
    .{ "Israel Standard Time", "Asia/Jerusalem" },           .{ "Turkey Standard Time", "Europe/Istanbul" },
    .{ "Russian Standard Time", "Europe/Moscow" },           .{ "Arab Standard Time", "Asia/Riyadh" },
    .{ "Arabian Standard Time", "Asia/Dubai" },              .{ "India Standard Time", "Asia/Kolkata" },
    .{ "SE Asia Standard Time", "Asia/Bangkok" },            .{ "China Standard Time", "Asia/Shanghai" },
    .{ "Singapore Standard Time", "Asia/Singapore" },        .{ "Tokyo Standard Time", "Asia/Tokyo" },
    .{ "Korea Standard Time", "Asia/Seoul" },                .{ "AUS Eastern Standard Time", "Australia/Sydney" },
    .{ "E. Australia Standard Time", "Australia/Brisbane" }, .{ "Cen. Australia Standard Time", "Australia/Adelaide" },
    .{ "W. Australia Standard Time", "Australia/Perth" },    .{ "New Zealand Standard Time", "Pacific/Auckland" },
    .{ "Eastern Standard Time", "America/New_York" },        .{ "Central Standard Time", "America/Chicago" },
    .{ "Mountain Standard Time", "America/Denver" },         .{ "US Mountain Standard Time", "America/Phoenix" },
    .{ "Pacific Standard Time", "America/Los_Angeles" },     .{ "Alaskan Standard Time", "America/Anchorage" },
    .{ "Hawaiian Standard Time", "Pacific/Honolulu" },       .{ "Atlantic Standard Time", "America/Halifax" },
    .{ "E. South America Standard Time", "America/Sao_Paulo" }, .{ "Argentina Standard Time", "America/Buenos_Aires" },
    .{ "SA Pacific Standard Time", "America/Bogota" },       .{ "South Africa Standard Time", "Africa/Johannesburg" },
    .{ "Egypt Standard Time", "Africa/Cairo" },
};

/// The identity column of `table` through its sequence: `call`(sequence)
/// `after`.
pub fn writeIdentity(host: anytype, out: *Out, table: usize, call: []const u8, after: []const u8) Error!void {
    var index: usize = 0;
    while (host.column(table, index)) |column| : (index += 1) if (column.identity) {
        try out.put("CAST (");
        try out.put(call);
        try out.put("( CAST ( pg_get_serial_sequence (");
        var quoted: [name_bytes * 3 + 8]u8 = undefined;
        var text: Out = .{ .bytes = &quoted };
        const schema = host.tableSchema(table);
        if (schema.len != 0) {
            try text.name(schema);
            try text.raw(".");
        }
        try text.raw("\"");
        for (host.tableName(table)) |byte| {
            if (byte == '"') try text.raw("\"\"") else try text.raw(&.{byte});
        }
        try text.raw("\"");
        try out.string(text.text());
        try out.put(",");
        try out.string(column.name);
        try out.put(") AS regclass ) )");
        try out.put(after);
        return out.put("AS numeric ( 38 , 0 ) )");
    };
    try out.put("CAST ( NULL AS numeric )");
}
