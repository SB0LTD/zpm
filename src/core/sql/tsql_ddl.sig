//! T-SQL definitions as the engine's (Layer 0, tsql lane): CREATE, ALTER
//! and DROP of tables, indexes, schemas, views, sequences and procedures'
//! kin, as SSMS scripts and EF Core migrations write them.
//!
//! One T-SQL definition can take several engine statements; each ends with
//! `Translator.step` and the runner runs them as one unit. What the engine
//! has no place for is kept in two tables of schema sys:
//!
//! - sys.tsql_defaults: a DEFAULT constraint's name and its own text;
//! - sys.tsql_modules: the source of procedures and views.
//!
//! A string key is unique in any letter case, as the default collation asks:
//! beside the index the script names, `<name>$ci` covers the folded keys.
//! Lookups by string use it (the binder folds both sides the same way), and
//! the catalog views do not show it.
const std = @import("std");
const lexer = @import("tsql_lexer.sig");
const tsql_types = @import("tsql_types.sig");
const Lexer = lexer.Lexer;
const Token = lexer.Token;

/// A column of the table a statement makes.
pub const Field = struct {
    kind: @FieldType(Token, "kind"),
    character: bool,
    start: u32,
    end: u32,

    fn of(token: Token, character: bool) Field {
        return .{ .kind = token.kind, .character = character, .start = @intCast(token.start), .end = @intCast(token.end) };
    }

    fn name(self: Field) Token {
        return .{ .kind = self.kind, .start = self.start, .end = self.end };
    }
};

pub const max_fields = 1024;
/// Computed columns of one statement (their types are asked first).
pub const max_computed = 64;
pub const type_bytes = 64;

/// The suffix of the index over a string key's folded form.
pub const folded_suffix = "$ci";

/// What a CREATE / ALTER of these leaves for the runner to do.
pub const Kind = enum {
    /// The steps are the whole work.
    plain,
    /// The text is a query for the types of the statement's computed
    /// columns: answer in `computed_types` and translate again.
    probe,
};

pub fn Ddl(comptime T: type) type {
    return struct {
        const Error = @import("tsql_translate.sig").Error;
        const Object = @import("tsql_translate.sig").Object;
        const NameBuffer = @import("tsql_translate.sig").NameBuffer;
        const Out = @import("tsql_translate.sig").Out;
        const name_bytes = @import("tsql_translate.sig").name_bytes;

        /// CREATE, ALTER, DROP or TRUNCATE (procedures are the runner's).
        pub fn statement(self: *T) Error!Kind {
            const src = self.lx.source;
            const verb = try self.lx.next();
            if (verb.is(src, "TRUNCATE")) return truncateTable(self);
            if (verb.is(src, "DROP")) return drop(self);
            const altering = verb.is(src, "ALTER");
            var either = false;
            if (!altering and try self.lx.take("OR")) {
                try self.lx.expect("ALTER");
                either = true;
            }
            const what = try self.lx.next();
            if (what.is(src, "TABLE")) return if (altering) alterTable(self) else createTable(self, null);
            if (what.is(src, "VIEW")) return view(self, altering or either);
            if (what.is(src, "SCHEMA")) return if (altering) moveToSchema(self) else createSchema(self);
            if (what.is(src, "SEQUENCE")) return sequence(self, altering);
            if (what.is(src, "INDEX") or what.is(src, "UNIQUE") or what.is(src, "CLUSTERED") or what.is(src, "NONCLUSTERED")) {
                if (altering) return alterIndex(self);
                var unique = false;
                var token = what;
                while (!token.is(src, "INDEX")) : (token = try self.lx.next()) {
                    if (token.is(src, "UNIQUE")) unique = true else if (!token.is(src, "CLUSTERED") and !token.is(src, "NONCLUSTERED")) return self.unsupported("this kind of index");
                }
                return createIndex(self, unique);
            }
            if (what.is(src, "DATABASE")) return database(self, altering);
            return self.unsupported(definitionName(what.text(src)));
        }

        fn definitionName(word: []const u8) []const u8 {
            const known = [_][2][]const u8{
                .{ "TRIGGER", "a T-SQL trigger" },       .{ "FUNCTION", "a T-SQL function" },
                .{ "TYPE", "a T-SQL alias or table type" }, .{ "LOGIN", "CREATE / ALTER LOGIN (use CREATE ROLE over PostgreSQL)" },
                .{ "USER", "CREATE / ALTER USER (use CREATE ROLE over PostgreSQL)" }, .{ "SYNONYM", "a synonym" },
                .{ "COLUMNSTORE", "a columnstore index" },
            };
            for (known) |entry| if (std.ascii.eqlIgnoreCase(entry[0], word)) return entry[1];
            return "this definition";
        }

        // ---- CREATE TABLE ---------------------------------------------------

        /// CREATE TABLE after its name word; `variable`: DECLARE @t TABLE.
        pub fn createTable(self: *T, variable: ?Object) Error!Kind {
            var buffer: NameBuffer = undefined;
            const name = variable orelse try self.object(&buffer);
            try self.checkDatabase(name);
            const start = self.lx.position;
            try self.lx.expectSymbol("(");
            self.field_count = 0;
            const items = self.lx.position;
            const computed = try scanItems(self);
            const end = self.lx.position;
            if (computed != 0 and self.computed_count == 0) {
                try probeTypes(self, items, null);
                self.lx.position = end;
                try skipStorage(self);
                return .probe;
            }
            if (variable != null) {
                try self.put("DROP TABLE IF EXISTS");
                try self.tableName(name);
                try self.step();
            }
            try self.put(if (T.temporary(name)) "CREATE TEMPORARY TABLE" else "CREATE TABLE");
            // A new table: its name is taken as it is written.
            try newName(self, name);
            try self.put("(");
            self.lx.position = start;
            try self.lx.expectSymbol("(");
            self.computed_next = 0;
            var first = true;
            while (true) {
                if (try self.peekSymbol(")")) break;
                const token = try self.lx.peek();
                if (token.is(self.lx.source, "INDEX")) {
                    try skipItem(self);
                } else {
                    if (!first) try self.put(",");
                    first = false;
                    if (tableLevel(token, self.lx.source)) try constraint(self, null) else try column(self, .create);
                }
                if (!try self.lx.takeSymbol(",")) break;
            }
            try self.lx.expectSymbol(")");
            try self.put(")");
            try skipStorage(self);
            const after = self.lx.position;
            try self.step();
            // What each item needs beside the table.
            self.lx.position = items;
            while (true) {
                if (try self.peekSymbol(")")) break;
                const token = try self.lx.peek();
                if (tableLevel(token, self.lx.source) or token.is(self.lx.source, "INDEX")) try constraintExtras(self, name, null) else try columnExtras(self, name, null);
                if (!try self.lx.takeSymbol(",")) break;
            }
            self.lx.position = after;
            return .plain;
        }

        /// The name of an object being made.
        fn newName(self: *T, name: Object) Error!void {
            if (T.temporary(name)) return self.tableName(name);
            try self.schemaName(name.schema);
            try self.out.raw(".");
            try self.bareName(name.name);
        }

        fn tableLevel(token: Token, src: []const u8) bool {
            for ([_][]const u8{ "CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN", "PERIOD" }) |word| if (token.is(src, word)) return true;
            return false;
        }

        /// Reads the items after "(": the columns into `fields`. Returns how
        /// many are computed and leaves the position after ")".
        fn scanItems(self: *T) Error!usize {
            const src = self.lx.source;
            var computed: usize = 0;
            while (true) {
                if (try self.peekSymbol(")")) break;
                const token = try self.lx.peek();
                if (!tableLevel(token, src) and !token.is(src, "INDEX")) {
                    const name = try self.identifier();
                    if (self.field_count == max_fields) return error.TooManyItems;
                    if (try self.peekIs("AS")) {
                        computed += 1;
                        self.fields[self.field_count] = Field.of(name, false);
                    } else {
                        const spec = try tsql_types.parse(&self.lx);
                        self.fields[self.field_count] = Field.of(name, spec.kind.character());
                    }
                    self.field_count += 1;
                }
                try skipItem(self);
                if (!try self.lx.takeSymbol(",")) break;
            }
            try self.lx.expectSymbol(")");
            if (self.field_count == 0) return error.Syntax;
            return computed;
        }

        /// To the "," or ")" that ends the item, or the statement's end.
        fn skipItem(self: *T) Error!void {
            const src = self.lx.source;
            while (true) {
                const token = try self.lx.peek();
                if (token.kind == .eof or token.symbol(src, ",") or token.symbol(src, ")") or token.symbol(src, ";")) return;
                _ = try self.lx.next();
                if (token.symbol(src, "(")) _ = try self.lx.skipGroup();
            }
        }

        /// ON filegroup, TEXTIMAGE_ON, WITH (...): where and how the server
        /// stores things, which is the engine's own affair.
        fn skipStorage(self: *T) Error!void {
            while (true) {
                if (try self.lx.take("ON") or try self.lx.take("TEXTIMAGE_ON") or try self.lx.take("FILESTREAM_ON")) {
                    const token = try self.lx.next();
                    if (token.kind != .word and token.kind != .quoted and token.kind != .string) return error.Syntax;
                    if (try self.lx.takeSymbol("(")) _ = try self.lx.skipGroup();
                } else if (try self.peekIs("WITH")) {
                    const second = try self.lx.second();
                    if (second.symbol(self.lx.source, "(")) {
                        _ = try self.lx.next();
                        _ = try self.lx.next();
                        var look = self.lx;
                        const end = try self.lx.skipGroup();
                        while (look.position < end) {
                            const token = try look.next();
                            if (token.is(look.source, "SYSTEM_VERSIONING")) return self.unsupported("a system-versioned table");
                            if (token.is(look.source, "MEMORY_OPTIMIZED")) return self.unsupported("a memory-optimized table (every table here is in memory)");
                        }
                    } else if (second.is(self.lx.source, "FILLFACTOR")) {
                        _ = try self.lx.next();
                        _ = try self.lx.next();
                        try self.lx.expectSymbol("=");
                        _ = try self.lx.next();
                    } else return;
                } else return;
            }
        }

        const Place = enum { create, add };

        fn clusteredWords(self: *T) Error!void {
            if (!try self.lx.take("CLUSTERED")) _ = try self.lx.take("NONCLUSTERED");
        }

        /// One column's definition.
        fn column(self: *T, place: Place) Error!void {
            const src = self.lx.source;
            const token = try self.identifier();
            var buffer: [name_bytes]u8 = undefined;
            try self.out.name(try lexer.nameOf(token, src, &buffer));
            if (try self.lx.take("AS")) return computedColumn(self);
            const spec = try tsql_types.parse(&self.lx);
            if (spec.kind == .sysname) try self.columnType(.{ .kind = .nvarchar, .length = 128 }) else try self.columnType(spec);
            if (spec.kind == .sysname) try self.put("NOT NULL");
            while (true) {
                const next = try self.lx.peek();
                if (next.kind == .eof or next.kind == .symbol) break;
                _ = try self.lx.next();
                if (next.is(src, "NULL")) {
                    // As a column is unless it says otherwise.
                } else if (next.is(src, "NOT")) {
                    if (try self.lx.take("FOR")) {
                        try self.lx.expect("REPLICATION");
                        continue;
                    }
                    try self.lx.expect("NULL");
                    if (spec.kind != .sysname) try self.put("NOT NULL");
                } else if (next.is(src, "COLLATE")) {
                    const collation = try self.identifier();
                    if (T.caseSensitive(collation.text(src))) try self.put("COLLATE \"C\"");
                } else if (next.is(src, "IDENTITY")) {
                    try identity(self);
                } else if (next.is(src, "SPARSE") or next.is(src, "ROWGUIDCOL")) {
                    // Storage and naming hints only.
                } else if (next.is(src, "CONSTRAINT")) {
                    const name = try self.identifier();
                    const kind = try self.lx.peek();
                    // A DEFAULT's name is kept by columnExtras.
                    if (!kind.is(src, "DEFAULT")) {
                        try self.put("CONSTRAINT");
                        try self.columnName(null, name);
                    }
                } else if (next.is(src, "DEFAULT")) {
                    const mark = self.out.len;
                    try self.put("DEFAULT");
                    const start = self.out.len;
                    try self.expression();
                    try self.convertTo(start, spec, null, false, true);
                    const with_values = try takeValues(self);
                    // Added to rows that exist, a nullable column's default
                    // is for new rows only: columnExtras sets it after.
                    if (place == .add and !with_values and !try notNull(self)) self.out.len = mark;
                } else if (next.is(src, "PRIMARY")) {
                    try self.lx.expect("KEY");
                    try clusteredWords(self);
                    try self.put("PRIMARY KEY");
                    try skipStorage(self);
                } else if (next.is(src, "UNIQUE")) {
                    try clusteredWords(self);
                    try self.put("UNIQUE NULLS NOT DISTINCT");
                    try skipStorage(self);
                } else if (next.is(src, "CHECK")) {
                    try check(self);
                } else if (next.is(src, "FOREIGN") or next.is(src, "REFERENCES")) {
                    if (next.is(src, "FOREIGN")) {
                        try self.lx.expect("KEY");
                        try self.lx.expect("REFERENCES");
                    }
                    try references(self);
                } else if (next.is(src, "INDEX")) {
                    try skipItem(self);
                } else if (next.is(src, "ON") or next.is(src, "WITH")) {
                    self.lx.position = next.start;
                    try skipStorage(self);
                } else if (place == .add and lexer.isStarter(next.text(src))) {
                    self.lx.position = next.start;
                    break;
                } else return self.unsupported("this column option");
            }
        }

        fn takeValues(self: *T) Error!bool {
            if (!try self.peekIs("WITH") or !(try self.lx.second()).is(self.lx.source, "VALUES")) return false;
            _ = try self.lx.next();
            _ = try self.lx.next();
            return true;
        }

        /// Whether the definition around the current position says NOT NULL
        /// (before or after it).
        fn notNull(self: *T) Error!bool {
            const src = self.lx.source;
            // Back to the item's start is not needed: NOT NULL before the
            // default was written to the output already.
            const text = self.out.text();
            var from: usize = if (self.step_count == 0) 0 else self.steps[self.step_count - 1];
            if (std.mem.lastIndexOf(u8, text, "ADD COLUMN")) |at| from = @max(from, at);
            if (std.mem.indexOf(u8, text[from..], "NOT NULL") != null) return true;
            var look = self.lx;
            while (true) {
                const token = try look.next();
                if (token.kind == .eof or token.symbol(src, ",") or token.symbol(src, ")") or token.symbol(src, ";")) return false;
                if (token.symbol(src, "(")) _ = try look.skipGroup();
                if (token.is(src, "NOT") and (try look.peek()).is(src, "NULL")) return true;
            }
        }

        /// IDENTITY [(seed, step)].
        fn identity(self: *T) Error!void {
            try self.put("GENERATED ALWAYS AS IDENTITY");
            if (!try self.lx.takeSymbol("(")) return;
            try self.put("( START WITH");
            const seed = self.lx.position;
            try signed(self);
            try self.lx.expectSymbol(",");
            try self.put("INCREMENT BY");
            const mark = self.out.len;
            try signed(self);
            const after = self.lx.position;
            const down = std.mem.indexOfScalar(u8, self.out.bytes[mark..self.out.len], '-') != null;
            // The seed bounds the sequence where its own range would not
            // hold it: below 1 going up, above -1 going down.
            var look: Lexer = .{ .source = self.lx.source, .position = seed };
            const first = try look.next();
            if (down != first.symbol(self.lx.source, "-") or std.mem.eql(u8, first.text(self.lx.source), "0")) {
                try self.put(if (down) "MAXVALUE" else "MINVALUE");
                self.lx.position = seed;
                try signed(self);
                self.lx.position = after;
            }
            try self.lx.expectSymbol(")");
            try self.put(")");
        }

        fn signed(self: *T) Error!void {
            const minus = try self.lx.takeSymbol("-");
            if (!minus) _ = try self.lx.takeSymbol("+");
            const token = try self.lx.next();
            if (token.kind != .integer) return error.Syntax;
            try self.put(if (minus) "-" else "");
            try self.out.raw(token.text(self.lx.source));
        }

        fn check(self: *T) Error!void {
            if (try self.lx.take("NOT")) {
                try self.lx.expect("FOR");
                try self.lx.expect("REPLICATION");
            }
            try self.lx.expectSymbol("(");
            try self.put("CHECK (");
            try self.condition();
            try self.lx.expectSymbol(")");
            try self.put(")");
        }

        /// The table and columns after REFERENCES, and the actions.
        fn references(self: *T) Error!void {
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.put("REFERENCES");
            try self.tableName(name);
            if (try self.peekSymbol("(")) try self.columnList(self.lookup(name));
            while (true) {
                if (try self.peekIs("ON")) {
                    const event = try self.lx.second();
                    if (!event.is(self.lx.source, "DELETE") and !event.is(self.lx.source, "UPDATE")) return;
                    _ = try self.lx.next();
                    _ = try self.lx.next();
                    try self.put(if (event.is(self.lx.source, "DELETE")) "ON DELETE" else "ON UPDATE");
                    if (try self.lx.take("CASCADE")) {
                        try self.put("CASCADE");
                    } else if (try self.lx.take("NO")) {
                        try self.lx.expect("ACTION");
                        try self.put("NO ACTION");
                    } else {
                        try self.lx.expect("SET");
                        if (try self.lx.take("NULL")) try self.put("SET NULL") else {
                            try self.lx.expect("DEFAULT");
                            try self.put("SET DEFAULT");
                        }
                    }
                } else if (try self.peekIs("NOT") and (try self.lx.second()).is(self.lx.source, "FOR")) {
                    _ = try self.lx.next();
                    _ = try self.lx.next();
                    try self.lx.expect("REPLICATION");
                } else return;
            }
        }

        /// `AS (expression) [PERSISTED [NOT NULL]]`, its type as asked.
        fn computedColumn(self: *T) Error!void {
            if (self.computed_next >= self.computed_count) return error.TooManyItems;
            const ty = &self.computed_types[self.computed_next];
            self.computed_next += 1;
            try self.put(ty.bytes[0..ty.len]);
            try self.put("GENERATED ALWAYS AS (");
            try self.expression();
            try self.put(") STORED");
            if (try self.lx.take("PERSISTED")) if (try self.lx.take("NOT")) {
                try self.lx.expect("NULL");
                try self.put("NOT NULL");
            };
        }

        /// SELECT the type of each computed column from `position` on, over
        /// one row of the table's other columns, all NULL.
        fn probeTypes(self: *T, position: usize, table: ?Object) Error!void {
            const src = self.lx.source;
            self.lx.position = position;
            try self.put("SELECT");
            var first = true;
            while (true) {
                if (try self.peekSymbol(")")) break;
                const token = try self.lx.peek();
                if (token.kind == .eof) break;
                if (!tableLevel(token, src) and !token.is(src, "INDEX")) {
                    _ = try self.identifier();
                    if (try self.lx.take("AS")) {
                        if (!first) try self.put(",");
                        first = false;
                        try self.put("CAST ( pg_typeof (");
                        try self.expression();
                        try self.put(") AS text )");
                    }
                }
                try skipItem(self);
                if (!try self.lx.takeSymbol(",")) break;
            }
            if (first) return error.Syntax;
            try self.put("FROM ( SELECT 1 AS _one ) AS _o LEFT JOIN");
            if (table) |name| {
                try self.tableName(name);
                return self.put("AS _t ON false");
            }
            try self.put("( SELECT");
            self.lx.position = position;
            first = true;
            while (true) {
                if (try self.peekSymbol(")")) break;
                const token = try self.lx.peek();
                if (!tableLevel(token, src) and !token.is(src, "INDEX")) {
                    const name = try self.identifier();
                    if (!try self.peekIs("AS")) {
                        if (!first) try self.put(",");
                        first = false;
                        try self.put("CAST ( NULL AS");
                        try self.valueType(try tsql_types.parse(&self.lx));
                        try self.put(") AS");
                        try self.columnName(null, name);
                    }
                }
                try skipItem(self);
                if (!try self.lx.takeSymbol(",")) break;
            }
            if (first) try self.put("1 AS _none");
            try self.put(") AS _t ON false");
        }

        /// `(a ASC, b DESC)` of a key. `ordered` keeps the directions, for an
        /// index. Returns whether a key is a string.
        fn keyList(self: *T, table: ?usize, ordered: bool, folded: bool) Error!bool {
            const src = self.lx.source;
            try self.lx.expectSymbol("(");
            try self.put("(");
            var strings = false;
            while (true) {
                const token = try self.identifier();
                const character = try isCharacter(self, table, token);
                strings = strings or character;
                if (folded and character) {
                    try self.put("lower ( rtrim (");
                    try keyName(self, table, token);
                    try self.put(") )");
                } else try keyName(self, table, token);
                const down = try self.lx.take("DESC");
                if (!down) _ = try self.lx.take("ASC");
                if (ordered) try self.put(if (down) "DESC NULLS LAST" else "NULLS FIRST");
                if (!try self.lx.takeSymbol(",")) break;
                try self.put(",");
            }
            if (!(try self.lx.peek()).symbol(src, ")")) return error.Syntax;
            _ = try self.lx.next();
            try self.put(")");
            return strings;
        }

        /// The column as it was made: the table's, or this statement's.
        fn keyName(self: *T, table: ?usize, token: Token) Error!void {
            if (table != null) return self.columnName(table, token);
            var left: [name_bytes]u8 = undefined;
            var right: [name_bytes]u8 = undefined;
            const wanted = try lexer.nameOf(token, self.lx.source, &left);
            for (self.fields[0..self.field_count]) |field| {
                const name = try lexer.nameOf(field.name(), self.lx.source, &right);
                if (std.ascii.eqlIgnoreCase(name, wanted)) return self.out.name(name);
            }
            try self.out.name(wanted);
        }

        fn isCharacter(self: *T, table: ?usize, token: Token) Error!bool {
            var left: [name_bytes]u8 = undefined;
            var right: [name_bytes]u8 = undefined;
            const wanted = try lexer.nameOf(token, self.lx.source, &left);
            if (table) |known| {
                var index: usize = 0;
                while (self.host.column(known, index)) |item| : (index += 1) if (std.ascii.eqlIgnoreCase(item.name, wanted)) return item.character;
                return false;
            }
            for (self.fields[0..self.field_count]) |field| {
                if (std.ascii.eqlIgnoreCase(try lexer.nameOf(field.name(), self.lx.source, &right), wanted)) return field.character;
            }
            return false;
        }

        /// A table constraint (`[CONSTRAINT name] PRIMARY KEY (...)` ...).
        fn constraint(self: *T, table: ?usize) Error!void {
            const src = self.lx.source;
            if (try self.lx.take("CONSTRAINT")) {
                try self.put("CONSTRAINT");
                try self.columnName(null, try self.identifier());
            }
            const kind = try self.lx.next();
            if (kind.is(src, "PRIMARY")) {
                try self.lx.expect("KEY");
                try clusteredWords(self);
                try self.put("PRIMARY KEY");
                _ = try keyList(self, table, false, false);
                try skipStorage(self);
            } else if (kind.is(src, "UNIQUE")) {
                try clusteredWords(self);
                try self.put("UNIQUE NULLS NOT DISTINCT");
                _ = try keyList(self, table, false, false);
                try skipStorage(self);
            } else if (kind.is(src, "CHECK")) {
                try check(self);
            } else if (kind.is(src, "FOREIGN")) {
                try self.lx.expect("KEY");
                try self.put("FOREIGN KEY");
                _ = try keyList(self, table, false, false);
                try self.lx.expect("REFERENCES");
                try references(self);
            } else if (kind.is(src, "PERIOD")) {
                return self.unsupported("a system-versioned table");
            } else return error.Syntax;
        }

        // ---- what a table item needs beside it --------------------------------

        /// The folded index of a string key: `CREATE [UNIQUE] INDEX name$ci`.
        fn foldedIndex(self: *T, name: Object, table: ?usize, index_name: []const u8, unique: bool, position: usize, where: ?usize) Error!void {
            const saved = self.lx.position;
            defer self.lx.position = saved;
            const mark = self.out.len;
            self.lx.position = position;
            try self.put(if (unique) "CREATE UNIQUE INDEX" else "CREATE INDEX");
            var bytes: [name_bytes]u8 = undefined;
            try self.out.name(foldedName(index_name, &bytes));
            try self.put("ON");
            try namedTable(self, name, table);
            if (!try keyList(self, table, false, true)) {
                self.out.len = mark;
                return;
            }
            if (unique) try self.put("NULLS NOT DISTINCT");
            if (where) |at| {
                self.lx.position = at;
                try self.put("WHERE");
                try self.condition();
            }
            try self.step();
        }

        /// The table, which this statement may just have made.
        fn namedTable(self: *T, name: Object, table: ?usize) Error!void {
            if (table == null) return newName(self, name);
            try self.tableName(name);
        }

        /// `<name>$ci`, within the engine's 63 bytes.
        pub fn foldedName(name: []const u8, out: *[name_bytes]u8) []const u8 {
            const room = 63 - folded_suffix.len;
            if (name.len <= room) {
                @memcpy(out[0..name.len], name);
                out[name.len..][0..folded_suffix.len].* = folded_suffix.*;
                return out[0 .. name.len + folded_suffix.len];
            }
            const kept = room - 17;
            const hash = std.hash.Wyhash.hash(0, name);
            return std.fmt.bufPrint(out, "{s}_{x:0>16}" ++ folded_suffix, .{ name[0..kept], hash }) catch unreachable;
        }

        /// A constraint's name as written, or the one the engine gives it.
        fn keyConstraintName(name: Object, written: ?[]const u8, column_name: []const u8, unique: bool, out: *[name_bytes]u8) Error![]const u8 {
            if (written) |known| return known;
            const base = if (name.name.len != 0) name.name else "t";
            return std.fmt.bufPrint(out, "{s}_{s}{s}", .{ base[0..@min(base.len, 100)], column_name[0..@min(column_name.len, 100)], if (unique) "_key" else "pkey" }) catch error.NameCapacity;
        }

        fn constraintExtras(self: *T, name: Object, table: ?usize) Error!void {
            const src = self.lx.source;
            var written_bytes: [name_bytes]u8 = undefined;
            var written: ?[]const u8 = null;
            if (try self.lx.take("CONSTRAINT")) written = try lexer.nameOf(try self.identifier(), src, &written_bytes);
            const kind = try self.lx.next();
            if (kind.is(src, "INDEX")) {
                const index_name = try self.identifier();
                const unique = try self.lx.take("UNIQUE");
                try clusteredWords(self);
                if (try self.peekIs("COLUMNSTORE")) return self.unsupported("a columnstore index");
                try indexOn(self, index_name, unique, name, table, null);
            } else if (kind.is(src, "PRIMARY") or kind.is(src, "UNIQUE")) {
                const unique = kind.is(src, "UNIQUE");
                if (!unique) try self.lx.expect("KEY");
                try clusteredWords(self);
                const position = self.lx.position;
                var bytes: [name_bytes]u8 = undefined;
                var first_bytes: [name_bytes]u8 = undefined;
                var look = self.lx;
                try look.expectSymbol("(");
                const first = try lexer.nameOf(try look.next(), src, &first_bytes);
                try foldedIndex(self, name, table, try keyConstraintName(name, written, if (unique) first else "", unique, &bytes), true, position, null);
            }
            try skipItem(self);
        }

        fn columnExtras(self: *T, name: Object, table: ?usize) Error!void {
            const src = self.lx.source;
            const token = try self.identifier();
            if (try self.peekIs("AS")) return skipItem(self);
            const spec = try tsql_types.parse(&self.lx);
            var column_bytes: [name_bytes]u8 = undefined;
            const column_name = try lexer.nameOf(token, src, &column_bytes);
            if (spec.kind == .rowversion) try rowversion(self, name, column_name);
            var written_bytes: [name_bytes]u8 = undefined;
            var written: ?[]const u8 = null;
            while (true) {
                const next = try self.lx.peek();
                if (next.kind == .eof or next.kind == .symbol) return;
                _ = try self.lx.next();
                if (next.is(src, "CONSTRAINT")) {
                    written = try lexer.nameOf(try self.identifier(), src, &written_bytes);
                    continue;
                }
                if (next.is(src, "DEFAULT")) {
                    const from = self.lx.position;
                    try self.skipValue();
                    try defaultRow(self, name, column_name, written, std.mem.trim(u8, src[from..self.lx.position], " \t\r\n"));
                } else if (next.is(src, "PRIMARY") or next.is(src, "UNIQUE")) {
                    if (spec.kind.character()) try foldedColumn(self, name, column_name, written, next.is(src, "UNIQUE"));
                } else if (next.is(src, "INDEX")) {
                    const index_name = try self.identifier();
                    const unique = try self.lx.take("UNIQUE");
                    try clusteredWords(self);
                    try indexOn(self, index_name, unique, name, table, column_name);
                } else if (next.symbol(src, "(")) {
                    _ = try self.lx.skipGroup();
                } else if (next.is(src, "CHECK")) {
                    if (try self.lx.takeSymbol("(")) _ = try self.lx.skipGroup();
                } else if (lexer.isStarter(next.text(src)) and !next.is(src, "SET") and !next.is(src, "DELETE") and !next.is(src, "UPDATE")) {
                    self.lx.position = next.start;
                    return;
                } else {
                    if (try self.lx.takeSymbol("(")) _ = try self.lx.skipGroup();
                    continue;
                }
                written = null;
            }
        }

        fn foldedColumn(self: *T, name: Object, column_name: []const u8, written: ?[]const u8, unique: bool) Error!void {
            var bytes: [name_bytes]u8 = undefined;
            var folded: [name_bytes]u8 = undefined;
            try self.put("CREATE UNIQUE INDEX");
            try self.out.name(foldedName(try keyConstraintName(name, written, if (unique) column_name else "", unique, &bytes), &folded));
            try self.put("ON");
            try newName(self, name);
            try self.put("( lower ( rtrim (");
            try self.out.name(column_name);
            try self.put(") ) ) NULLS NOT DISTINCT");
            try self.step();
        }

        /// The name and text of a DEFAULT, for sys.default_constraints.
        fn defaultRow(self: *T, name: Object, column_name: []const u8, written: ?[]const u8, text: []const u8) Error!void {
            try self.put("DELETE FROM sys.tsql_defaults WHERE table_id = CAST ( CAST (");
            try self.quotedObject(name, name.name);
            try self.put("AS regclass ) AS oid ) AND column_name =");
            try self.out.string(column_name);
            try self.step();
            try self.put("INSERT INTO sys.tsql_defaults ( table_id , column_name , name , definition ) VALUES ( CAST ( CAST (");
            try self.quotedObject(name, name.name);
            try self.put("AS regclass ) AS oid ) ,");
            try self.out.string(column_name);
            try self.put(",");
            if (written) |known| try self.out.string(known) else try self.put("NULL");
            try self.put(",");
            var shown: Out = .{ .bytes = &self.definition_bytes };
            const whole = text.len > 1 and text[0] == '(' and text[text.len - 1] == ')';
            // A number is shown as ((0)), everything else as (...).
            const inner = std.mem.trim(u8, if (whole) text[1 .. text.len - 1] else text, " ");
            const number = inner.len != 0 and std.mem.indexOfNone(u8, inner, "0123456789.-") == null;
            if (number or !whole) try shown.raw(if (number) "((" else "(");
            try shown.raw(if (number) inner else text);
            if (number or !whole) try shown.raw(if (number) "))" else ")");
            try self.out.string(shown.text());
            try self.put(")");
            try self.step();
        }

        /// A rowversion column: a new number of the database's one counter
        /// at every INSERT and UPDATE of its row.
        fn rowversion(self: *T, name: Object, column_name: []const u8) Error!void {
            var bytes: [name_bytes + 16]u8 = undefined;
            const function = std.fmt.bufPrint(&bytes, "tsql_row_{s}", .{column_name[0..@min(column_name.len, 50)]}) catch return error.NameCapacity;
            try self.put("CREATE OR REPLACE FUNCTION sys.");
            try self.bareName(function);
            try self.put("() RETURNS trigger LANGUAGE plpgsql AS $_tsql_$ BEGIN NEW.");
            try self.bareName(column_name);
            try self.put(":= decode ( lpad ( to_hex ( nextval ( 'sys.tsql_rowversions' ) ) , 16 , '0' ) , 'hex' ) ; RETURN NEW ; END $_tsql_$");
            try self.step();
            try self.put("CREATE TRIGGER");
            try self.out.name(function);
            try self.put("BEFORE INSERT OR UPDATE ON");
            try newName(self, name);
            try self.put("FOR EACH ROW EXECUTE FUNCTION sys.");
            try self.bareName(function);
            try self.put("()");
            try self.step();
        }

        // ---- indexes --------------------------------------------------------

        fn createIndex(self: *T, unique: bool) Error!Kind {
            const index_name = try self.identifier();
            try self.lx.expect("ON");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.checkDatabase(name);
            try indexOn(self, index_name, unique, name, self.lookup(name), null);
            return .plain;
        }

        /// The key list, INCLUDE, WHERE and options of an index. `only`: the
        /// index stands in the definition of this column, its only key.
        fn indexOn(self: *T, index_token: Token, unique: bool, name: Object, table: ?usize, only: ?[]const u8) Error!void {
            const src = self.lx.source;
            var name_buffer: [name_bytes]u8 = undefined;
            const index_name = try lexer.nameOf(index_token, src, &name_buffer);
            try self.put(if (unique) "CREATE UNIQUE INDEX" else "CREATE INDEX");
            try self.out.name(index_name);
            try self.put("ON");
            try namedTable(self, name, table);
            if (only) |column_name| {
                try self.put("(");
                try self.out.name(column_name);
                try self.put(")");
                return self.step();
            }
            const keys = self.lx.position;
            const strings = try keyList(self, table, true, false);
            if (try self.lx.take("INCLUDE")) {
                try self.put("INCLUDE");
                _ = try keyList(self, table, false, false);
            }
            if (unique) try self.put("NULLS NOT DISTINCT");
            var where: ?usize = null;
            if (try self.lx.take("WHERE")) {
                where = self.lx.position;
                try self.put("WHERE");
                try self.condition();
            }
            try skipStorage(self);
            try self.step();
            if (strings) try foldedIndex(self, name, table, index_name, unique, keys, where);
        }

        fn alterIndex(self: *T) Error!Kind {
            const index_name = try self.identifier();
            try self.lx.expect("ON");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            if (!try self.lx.take("REBUILD") and !try self.lx.take("REORGANIZE")) return self.unsupported("this ALTER INDEX action");
            try skipStorage(self);
            if (index_name.is(self.lx.source, "ALL")) {
                try self.put("REINDEX TABLE");
                try self.tableName(name);
            } else {
                try self.put("REINDEX INDEX");
                try self.schemaName(name.schema);
                try self.out.raw(".");
                var bytes: [name_bytes]u8 = undefined;
                try self.bareName(try lexer.nameOf(index_name, self.lx.source, &bytes));
            }
            try self.step();
            return .plain;
        }

        // ---- ALTER TABLE ----------------------------------------------------

        fn alterTable(self: *T) Error!Kind {
            const src = self.lx.source;
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.checkDatabase(name);
            const table = self.lookup(name);
            var unchecked = false;
            if (try self.lx.take("WITH")) {
                unchecked = try self.lx.take("NOCHECK");
                if (!unchecked) try self.lx.expect("CHECK");
            }
            const verb = try self.lx.next();
            if (verb.is(src, "ADD")) return add(self, name, table, unchecked);
            if (verb.is(src, "ALTER")) {
                try self.lx.expect("COLUMN");
                return alterColumn(self, name, table);
            }
            if (verb.is(src, "DROP")) return dropParts(self, name, table);
            if (verb.is(src, "CHECK")) {
                // Constraints cannot be switched off here, so they are on.
                try self.lx.expect("CONSTRAINT");
                while (true) {
                    const token = try self.identifier();
                    if (!token.is(src, "ALL")) {
                        try self.put("ALTER TABLE");
                        try self.tableName(name);
                        try self.put("VALIDATE CONSTRAINT");
                        try self.columnName(null, token);
                        try self.step();
                    }
                    if (!try self.lx.takeSymbol(",")) break;
                }
                return .plain;
            }
            if (verb.is(src, "NOCHECK")) return self.unsupported("ALTER TABLE ... NOCHECK CONSTRAINT");
            if (verb.is(src, "SET")) {
                try self.lx.expectSymbol("(");
                const option = try self.lx.next();
                if (!option.is(src, "LOCK_ESCALATION")) return self.unsupported("this ALTER TABLE ... SET option");
                // Row locks never escalate here.
                _ = try self.lx.skipGroup();
                return .plain;
            }
            if (verb.is(src, "REBUILD")) {
                try skipStorage(self);
                try self.put("REINDEX TABLE");
                try self.tableName(name);
                try self.step();
                return .plain;
            }
            return self.unsupported("this ALTER TABLE action");
        }

        fn add(self: *T, name: Object, table: ?usize, unchecked: bool) Error!Kind {
            const src = self.lx.source;
            const start = self.lx.position;
            // Computed columns among them?
            var computed: usize = 0;
            while (true) {
                const token = try self.lx.peek();
                if (!tableLevel(token, src) and !token.is(src, "DEFAULT") and !token.is(src, "INDEX")) {
                    _ = try self.identifier();
                    if (try self.peekIs("AS")) computed += 1;
                }
                try skipDefinition(self);
                if (!try self.lx.takeSymbol(",")) break;
            }
            const end = self.lx.position;
            if (computed != 0 and self.computed_count == 0) {
                // Their text ends with the statement.
                const whole = self.lx.source;
                self.lx.source = whole[0..end];
                defer self.lx.source = whole;
                try probeTypes(self, start, name);
                self.lx.position = end;
                return .probe;
            }
            self.lx.position = start;
            self.computed_next = 0;
            while (true) {
                const token = try self.lx.peek();
                const item = self.lx.position;
                if (try addedDefault(self, name, table)) {
                    // Done.
                } else if (tableLevel(token, src)) {
                    try self.put("ALTER TABLE");
                    try self.tableName(name);
                    try self.put("ADD");
                    try constraint(self, table);
                    if (unchecked) try self.put("NOT VALID");
                    try self.step();
                    const after = self.lx.position;
                    self.lx.position = item;
                    try constraintExtras(self, stored(self, name, table), table);
                    self.lx.position = after;
                } else {
                    try self.put("ALTER TABLE");
                    try self.tableName(name);
                    try self.put("ADD COLUMN");
                    try column(self, .add);
                    try self.step();
                    const after = self.lx.position;
                    try laterDefault(self, name, item);
                    self.lx.position = item;
                    try columnExtras(self, stored(self, name, table), table);
                    self.lx.position = after;
                }
                if (!try self.lx.takeSymbol(",")) break;
            }
            return .plain;
        }

        /// The name with the letters the table was made with.
        fn stored(self: *T, name: Object, table: ?usize) Object {
            var out = name;
            if (table) |known| if (!T.temporary(name)) {
                out.name = self.host.tableName(known);
            };
            return out;
        }

        /// To the "," or the end of one ADD item: the next statement may
        /// follow without a semicolon.
        fn skipDefinition(self: *T) Error!void {
            const src = self.lx.source;
            var before: Token = .{};
            while (true) {
                const token = try self.lx.peek();
                if (token.kind == .eof or token.symbol(src, ",") or token.symbol(src, ";")) return;
                if (token.kind == .word and lexer.isStarter(token.text(src)) and !before.is(src, "ON")) return;
                _ = try self.lx.next();
                if (token.symbol(src, "(")) _ = try self.lx.skipGroup();
                // ON DELETE SET NULL.
                if (before.is(src, "ON") and (try self.peekIs("SET"))) _ = try self.lx.next();
                before = token;
            }
        }

        /// `[CONSTRAINT name] DEFAULT value FOR column [WITH VALUES]`.
        fn addedDefault(self: *T, name: Object, table: ?usize) Error!bool {
            const src = self.lx.source;
            const saved = self.lx.position;
            var written_bytes: [name_bytes]u8 = undefined;
            var written: ?[]const u8 = null;
            if (try self.lx.take("CONSTRAINT")) written = try lexer.nameOf(try self.identifier(), src, &written_bytes);
            if (!try self.lx.take("DEFAULT")) {
                self.lx.position = saved;
                return false;
            }
            const value = self.lx.position;
            try self.skipValue();
            const text = std.mem.trim(u8, src[value..self.lx.position], " \t\r\n");
            try self.lx.expect("FOR");
            const token = try self.identifier();
            _ = try takeValues(self);
            const after = self.lx.position;
            try self.put("ALTER TABLE");
            try self.tableName(name);
            try self.put("ALTER COLUMN");
            try self.columnName(table, token);
            try self.put("SET DEFAULT");
            self.lx.position = value;
            try typedDefault(self, table, token);
            self.lx.position = after;
            try self.step();
            var column_bytes: [name_bytes]u8 = undefined;
            try defaultRow(self, stored(self, name, table), try storedColumn(self, table, token, &column_bytes), written, text);
            return true;
        }

        fn storedColumn(self: *T, table: ?usize, token: Token, buffer: *[name_bytes]u8) Error![]const u8 {
            const wanted = try lexer.nameOf(token, self.lx.source, buffer);
            if (table) |known| {
                var index: usize = 0;
                while (self.host.column(known, index)) |item| : (index += 1) if (std.ascii.eqlIgnoreCase(item.name, wanted)) return item.name;
            }
            return wanted;
        }

        /// A default for a column whose type the table knows.
        fn typedDefault(self: *T, table: ?usize, token: Token) Error!void {
            const start = self.out.len;
            try self.expression();
            var buffer: [name_bytes]u8 = undefined;
            const wanted = try lexer.nameOf(token, self.lx.source, &buffer);
            var index: usize = 0;
            if (table) |known| while (self.host.column(known, index)) |item| : (index += 1) {
                if (!std.ascii.eqlIgnoreCase(item.name, wanted)) continue;
                if (item.boolean) try self.convertTo(start, .{ .kind = .bit }, null, false, true);
                if (item.character) try self.convertTo(start, .{ .kind = .nvarchar, .length = -1 }, null, false, true);
                return;
            };
        }

        /// A nullable column's default, set after the column was added so
        /// that the rows that exist keep NULL.
        fn laterDefault(self: *T, name: Object, position: usize) Error!void {
            const src = self.lx.source;
            self.lx.position = position;
            const token = try self.identifier();
            if (try self.peekIs("AS")) return;
            const spec = try tsql_types.parse(&self.lx);
            var nullable = true;
            var default: ?usize = null;
            var before: Token = .{};
            while (true) {
                const next = try self.lx.peek();
                if (next.kind == .eof or next.symbol(src, ",") or next.symbol(src, ";") or (next.kind == .word and lexer.isStarter(next.text(src)) and !before.is(src, "ON"))) break;
                _ = try self.lx.next();
                if (next.symbol(src, "(")) _ = try self.lx.skipGroup();
                if (next.is(src, "NOT") and try self.peekIs("NULL")) nullable = false;
                if (next.is(src, "DEFAULT")) {
                    default = self.lx.position;
                    try self.skipValue();
                    if (try takeValues(self)) return;
                }
                before = next;
            }
            const value = default orelse return;
            if (!nullable) return;
            try self.put("ALTER TABLE");
            try self.tableName(name);
            try self.put("ALTER COLUMN");
            try self.columnName(null, token);
            try self.put("SET DEFAULT");
            self.lx.position = value;
            const start = self.out.len;
            try self.expression();
            try self.convertTo(start, spec, null, false, true);
            try self.step();
        }

        /// ALTER COLUMN c type [NULL | NOT NULL].
        fn alterColumn(self: *T, name: Object, table: ?usize) Error!Kind {
            const src = self.lx.source;
            const token = try self.identifier();
            if (try self.peekIs("ADD") or try self.peekIs("DROP")) return self.unsupported("ALTER COLUMN ... ADD / DROP");
            const spec = try tsql_types.parse(&self.lx);
            var not_null = false;
            var sensitive = false;
            while (true) {
                if (try self.lx.take("COLLATE")) {
                    sensitive = T.caseSensitive((try self.identifier()).text(src));
                } else if (try self.lx.take("NOT")) {
                    try self.lx.expect("NULL");
                    not_null = true;
                } else if (try self.lx.take("SPARSE") or try self.lx.take("NULL")) {
                    // NULL is what is not NOT NULL.
                } else break;
            }
            try skipStorage(self);
            try self.put("ALTER TABLE");
            try self.tableName(name);
            try self.put("ALTER COLUMN");
            try self.columnName(table, token);
            try self.put("TYPE");
            try self.columnType(spec);
            if (sensitive) try self.put("COLLATE \"C\"");
            try self.put("USING");
            const start = self.out.len;
            try self.columnName(table, token);
            // A string that is too long is an error, not cut.
            var target = spec;
            if (spec.kind.character() or spec.kind.isBinary()) target.length = -1;
            if (spec.kind == .char or spec.kind == .nchar) target.kind = .nvarchar;
            if (!spec.kind.isBinary()) try self.convertTo(start, target, null, false, true);
            try self.put(", ALTER COLUMN");
            try self.columnName(table, token);
            try self.put(if (not_null) "SET NOT NULL" else "DROP NOT NULL");
            try self.step();
            return .plain;
        }

        /// DROP [CONSTRAINT] [IF EXISTS] a, b, COLUMN [IF EXISTS] c, d.
        fn dropParts(self: *T, name: Object, table: ?usize) Error!Kind {
            const src = self.lx.source;
            var columns = false;
            var maybe = false;
            while (true) {
                if (try self.lx.take("COLUMN")) {
                    columns = true;
                    maybe = try ifExists(self);
                } else if (try self.lx.take("CONSTRAINT")) {
                    columns = false;
                    maybe = try ifExists(self);
                }
                const token = try self.identifier();
                if (token.is(src, "PERIOD")) return self.unsupported("a system-versioned table");
                if (columns) {
                    try self.put("ALTER TABLE");
                    try self.tableName(name);
                    try self.put(if (maybe) "DROP COLUMN IF EXISTS" else "DROP COLUMN");
                    try self.columnName(table, token);
                    try self.step();
                } else try dropConstraint(self, name, table, token, maybe);
                if (try self.peekIs("WITH")) try skipStorage(self);
                if (!try self.lx.takeSymbol(",")) break;
            }
            return .plain;
        }

        /// A DEFAULT constraint is a column's default here: found by its
        /// name when the statement runs.
        fn dropConstraint(self: *T, name: Object, table: ?usize, token: Token, maybe: bool) Error!void {
            var bytes: [name_bytes]u8 = undefined;
            const wanted = try lexer.nameOf(token, self.lx.source, &bytes);
            var folded: [name_bytes]u8 = undefined;
            const known = stored(self, name, table);
            try self.put("DO $_tsql_$ DECLARE _c text ; BEGIN SELECT _d.column_name INTO _c FROM ( SELECT CAST ( _a.attname AS text ) AS column_name , COALESCE ( _t.name , 'DF__' ||");
            try self.out.string(known.name);
            try self.put("|| '__' || CAST ( _a.attname AS text ) ) AS name FROM pg_catalog.pg_attribute _a LEFT JOIN sys.tsql_defaults _t ON _t.table_id = _a.attrelid AND _t.column_name = CAST ( _a.attname AS text ) WHERE _a.atthasdef AND _a.attrelid = CAST ( CAST (");
            try self.quotedObject(known, known.name);
            try self.put("AS regclass ) AS oid ) ) _d WHERE lower ( _d.name ) = lower (");
            try self.out.string(wanted);
            try self.put(") ; IF FOUND THEN EXECUTE format ( 'ALTER TABLE %s ALTER COLUMN %I DROP DEFAULT' ,");
            try self.quotedObject(known, known.name);
            try self.put(", _c ) ; DELETE FROM sys.tsql_defaults WHERE column_name = _c AND table_id = CAST ( CAST (");
            try self.quotedObject(known, known.name);
            try self.put("AS regclass ) AS oid ) ; ELSE ALTER TABLE");
            try self.tableName(name);
            try self.put(if (maybe) "DROP CONSTRAINT IF EXISTS" else "DROP CONSTRAINT");
            try self.out.name(wanted);
            try self.put("; DROP INDEX IF EXISTS");
            if (!T.temporary(name)) {
                try self.schemaName(name.schema);
                try self.out.raw(".");
                try self.bareName(foldedName(wanted, &folded));
            } else try self.out.name(foldedName(wanted, &folded));
            try self.put("; END IF ; END $_tsql_$");
            try self.step();
        }

        fn ifExists(self: *T) Error!bool {
            if (!try self.lx.take("IF")) return false;
            try self.lx.expect("EXISTS");
            return true;
        }

        // ---- DROP -----------------------------------------------------------

        fn drop(self: *T) Error!Kind {
            const src = self.lx.source;
            const what = try self.lx.next();
            const maybe = try ifExists(self);
            if (what.is(src, "INDEX")) {
                while (true) {
                    var buffer: NameBuffer = undefined;
                    var index_name = try self.object(&buffer);
                    var schema: []const u8 = "";
                    var other: NameBuffer = undefined;
                    if (try self.lx.take("ON")) {
                        schema = (try self.object(&other)).schema;
                    } else {
                        // The old form: table.index, schema.table.index.
                        schema = index_name.database;
                        index_name.database = "";
                    }
                    if (try self.peekIs("WITH")) try skipStorage(self);
                    var folded: [name_bytes]u8 = undefined;
                    for ([_][]const u8{ index_name.name, foldedName(index_name.name, &folded) }, 0..) |shown, index| {
                        try self.put(if (maybe or index == 1) "DROP INDEX IF EXISTS" else "DROP INDEX");
                        try self.schemaName(schema);
                        try self.out.raw(".");
                        try self.bareName(shown);
                        try self.step();
                    }
                    if (!try self.lx.takeSymbol(",")) return .plain;
                }
            }
            const word: []const u8 = if (what.is(src, "TABLE")) "DROP TABLE" else if (what.is(src, "VIEW")) "DROP VIEW" else if (what.is(src, "SEQUENCE")) "DROP SEQUENCE" else if (what.is(src, "SCHEMA")) {
                try self.put(if (maybe) "DROP SCHEMA IF EXISTS" else "DROP SCHEMA");
                try self.columnName(null, try self.identifier());
                try self.step();
                return .plain;
            } else if (what.is(src, "PROCEDURE") or what.is(src, "PROC")) {
                while (true) {
                    var buffer: NameBuffer = undefined;
                    try dropModule(self, try self.object(&buffer), "P", maybe);
                    if (!try self.lx.takeSymbol(",")) return .plain;
                }
            } else return self.unsupported(definitionName(what.text(src)));
            while (true) {
                var buffer: NameBuffer = undefined;
                const name = try self.object(&buffer);
                try self.put(word);
                if (maybe) try self.put("IF EXISTS");
                if (what.is(src, "SEQUENCE")) try sequenceName(self, name) else try self.tableName(name);
                try self.step();
                if (what.is(src, "VIEW")) try dropModule(self, name, "V", true);
                if (!try self.lx.takeSymbol(",")) break;
            }
            return .plain;
        }

        /// Forgets a module's source; an unknown one is an error (3701)
        /// unless `maybe`.
        fn dropModule(self: *T, name: Object, kind: []const u8, maybe: bool) Error!void {
            if (!maybe) try self.put("DO $_tsql_$ BEGIN");
            try self.put("DELETE FROM sys.tsql_modules WHERE");
            try moduleKey(self, name, kind);
            if (!maybe) {
                try self.put("; IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE = '42704' , MESSAGE =");
                var text: [name_bytes + 128]u8 = undefined;
                try self.out.string(std.fmt.bufPrint(&text, "Cannot drop the procedure '{s}', because it does not exist or you do not have permission.", .{name.name}) catch return error.NameCapacity);
                try self.put("; END IF ; END $_tsql_$");
            }
            try self.step();
        }

        /// The condition that finds a module by name.
        pub fn moduleKey(self: *T, name: Object, kind: []const u8) Error!void {
            try self.put("kind =");
            try self.out.string(kind);
            try self.put("AND lower ( name ) = lower (");
            try self.out.string(name.name);
            try self.put(") AND lower ( schema_name ) = lower (");
            try self.out.string(if (name.schema.len == 0 or std.ascii.eqlIgnoreCase(name.schema, "dbo")) "public" else name.schema);
            try self.put(")");
        }

        /// Keeps a module's source in place of an older one.
        pub fn keepModule(self: *T, name: Object, kind: []const u8, source: []const u8) Error!void {
            try self.put("DELETE FROM sys.tsql_modules WHERE");
            try moduleKey(self, name, kind);
            try self.step();
            try self.put("INSERT INTO sys.tsql_modules ( schema_name , name , kind , definition ) VALUES (");
            try self.out.string(if (name.schema.len == 0 or std.ascii.eqlIgnoreCase(name.schema, "dbo")) "public" else name.schema);
            try self.put(",");
            try self.out.string(name.name);
            try self.put(",");
            try self.out.string(kind);
            try self.put(",");
            try self.out.string(source);
            try self.put(")");
            try self.step();
        }

        fn truncateTable(self: *T) Error!Kind {
            try self.lx.expect("TABLE");
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.put("TRUNCATE TABLE");
            try self.tableName(name);
            // SQL Server starts the identity again too.
            try self.put("RESTART IDENTITY");
            try self.step();
            return .plain;
        }

        // ---- schemas, views, sequences ----------------------------------------

        fn createSchema(self: *T) Error!Kind {
            const token = try self.identifier();
            try self.put("CREATE SCHEMA");
            try self.columnName(null, token);
            if (try self.lx.take("AUTHORIZATION")) {
                const owner = try self.identifier();
                if (!owner.is(self.lx.source, "dbo") and !std.ascii.eqlIgnoreCase(std.mem.trim(u8, owner.text(self.lx.source), "[]\""), "dbo")) {
                    try self.put("AUTHORIZATION");
                    try self.columnName(null, owner);
                }
            }
            try self.step();
            return .plain;
        }

        /// ALTER SCHEMA s TRANSFER [OBJECT::]t.
        fn moveToSchema(self: *T) Error!Kind {
            const schema = try self.identifier();
            try self.lx.expect("TRANSFER");
            if ((try self.lx.second()).symbol(self.lx.source, "::")) {
                _ = try self.lx.next();
                _ = try self.lx.next();
            }
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.put("ALTER TABLE");
            try self.tableName(name);
            try self.put("SET SCHEMA");
            var bytes: [name_bytes]u8 = undefined;
            try self.schemaName(try lexer.nameOf(schema, self.lx.source, &bytes));
            try self.step();
            return .plain;
        }

        fn view(self: *T, replace: bool) Error!Kind {
            const src = self.lx.source;
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.checkDatabase(name);
            if (replace) {
                // Any new shape is allowed; views over it are not dropped.
                try self.put("DROP VIEW IF EXISTS");
                try self.tableName(name);
                try self.step();
            }
            try self.put("CREATE VIEW");
            try newName(self, name);
            if (try self.peekSymbol("(")) try self.columnList(null);
            if (try self.lx.take("WITH")) while (true) {
                const option = try self.identifier();
                if (!option.is(src, "SCHEMABINDING") and !option.is(src, "VIEW_METADATA") and !option.is(src, "ENCRYPTION")) return error.Syntax;
                if (!try self.lx.takeSymbol(",")) break;
            };
            try self.lx.expect("AS");
            try self.put("AS");
            // The query's own depth: a view has no SELECT @v or INTO.
            try self.enter();
            try self.query();
            self.leave();
            if (try self.lx.take("WITH")) {
                try self.lx.expect("CHECK");
                try self.lx.expect("OPTION");
                try self.put("WITH CASCADED CHECK OPTION");
            }
            try self.step();
            try keepModule(self, name, "V", std.mem.trim(u8, src[self.statement_start..self.lx.position], " \t\r\n;"));
            return .plain;
        }

        fn sequenceName(self: *T, name: Object) Error!void {
            try self.schemaName(name.schema);
            try self.out.raw(".");
            try self.bareName(self.host.sequence(name.schema, name.name) orelse name.name);
        }

        fn sequence(self: *T, altering: bool) Error!Kind {
            const src = self.lx.source;
            var buffer: NameBuffer = undefined;
            const name = try self.object(&buffer);
            try self.put(if (altering) "ALTER SEQUENCE" else "CREATE SEQUENCE");
            try sequenceName(self, name);
            if (try self.lx.take("AS")) {
                const spec = try tsql_types.parse(&self.lx);
                try self.put("AS");
                try self.valueType(switch (spec.kind) {
                    .smallint, .int, .bigint => spec,
                    .tinyint => .{ .kind = .smallint },
                    .decimal, .numeric => .{ .kind = .bigint },
                    else => return error.UnsupportedType,
                });
            }
            var started = altering;
            while (true) {
                const token = try self.lx.peek();
                if (token.is(src, "START") or token.is(src, "RESTART") or token.is(src, "INCREMENT") or token.is(src, "MINVALUE") or token.is(src, "MAXVALUE")) {
                    _ = try self.lx.next();
                    try self.put(token.text(src));
                    started = started or token.is(src, "START");
                    if (try self.lx.take("WITH")) try self.put("WITH") else if (try self.lx.take("BY")) try self.put("BY") else if (token.is(src, "RESTART")) continue;
                    try signed(self);
                } else if (try self.lx.take("NO")) {
                    const what = try self.lx.next();
                    // A cache is the engine's own affair.
                    if (what.is(src, "CACHE")) continue;
                    try self.put("NO");
                    try self.put(what.text(src));
                } else if (try self.lx.take("CYCLE")) {
                    try self.put("CYCLE");
                } else if (try self.lx.take("CACHE")) {
                    if ((try self.lx.peek()).kind == .integer) _ = try self.lx.next();
                } else break;
            }
            // SQL Server begins at the type's lowest value; written so.
            if (!started) return self.unsupported("CREATE SEQUENCE without START WITH");
            try self.step();
            return .plain;
        }

        /// CREATE / ALTER DATABASE: the server's databases are made over
        /// PostgreSQL; the options scripts set around are not kept.
        fn database(self: *T, altering: bool) Error!Kind {
            return self.unsupported(if (altering) "ALTER DATABASE" else "CREATE DATABASE (use CREATE DATABASE over PostgreSQL)");
        }
    };
}
