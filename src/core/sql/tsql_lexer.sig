//! T-SQL tokens (Layer 0, tsql lane): what the SQL Server dialect front end
//! (tsql_translate.sig, tsql_runner.sig) reads a batch with.
//!
//! The lexer keeps no token array: a position is all its state, so a caller
//! looks ahead or reads a clause twice by copying the Lexer value. Comments
//! nest, [names] double their closing bracket, "names" follow QUOTED_IDENTIFIER
//! (always ON), and `N'...'` is a string token whose `national` flag is set.
const std = @import("std");

pub const Error = error{ Syntax, NameCapacity };

pub const Kind = enum {
    eof,
    /// A bare word: a keyword or a regular identifier (`#temp` included).
    word,
    /// `[name]` or `"name"`.
    quoted,
    string,
    integer,
    /// A decimal or `1e3` number, or a `$1.50` money constant.
    decimal,
    /// `0x...`.
    binary,
    /// `@name`.
    variable,
    /// `@@name`.
    system,
    symbol,
};

pub const Token = struct {
    kind: Kind = .eof,
    start: usize = 0,
    end: usize = 0,
    national: bool = false,

    pub fn text(self: Token, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }

    /// The bare word `wanted` (upper case), in any case.
    pub fn is(self: Token, source: []const u8, wanted: []const u8) bool {
        return self.kind == .word and std.ascii.eqlIgnoreCase(self.text(source), wanted);
    }

    pub fn symbol(self: Token, source: []const u8, wanted: []const u8) bool {
        return self.kind == .symbol and std.mem.eql(u8, self.text(source), wanted);
    }
};

pub fn nameStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte == '#' or byte >= 0x80;
}

pub fn nameByte(byte: u8) bool {
    return nameStart(byte) or std.ascii.isDigit(byte) or byte == '$' or byte == '@';
}

fn space(byte: u8) bool {
    return byte == ' ' or (byte >= 9 and byte <= 13) or byte == 0;
}

pub const Lexer = struct {
    source: []const u8,
    position: usize = 0,

    fn at(self: *const Lexer, index: usize) u8 {
        return if (index < self.source.len) self.source[index] else 0;
    }

    fn skip(self: *Lexer) Error!void {
        while (self.position < self.source.len) {
            const byte = self.source[self.position];
            if (space(byte)) {
                self.position += 1;
            } else if (byte == 0xc2 and self.at(self.position + 1) == 0xa0) {
                // A no-break space, as scripts pasted from documents hold.
                self.position += 2;
            } else if (byte == 0xef and self.at(self.position + 1) == 0xbb and self.at(self.position + 2) == 0xbf) {
                self.position += 3;
            } else if (byte == '-' and self.at(self.position + 1) == '-') {
                while (self.position < self.source.len and self.source[self.position] != '\n') self.position += 1;
            } else if (byte == '/' and self.at(self.position + 1) == '*') {
                var depth: usize = 1;
                self.position += 2;
                while (depth != 0) {
                    if (self.position + 1 >= self.source.len) return error.Syntax;
                    if (self.source[self.position] == '*' and self.source[self.position + 1] == '/') {
                        depth -= 1;
                        self.position += 2;
                    } else if (self.source[self.position] == '/' and self.source[self.position + 1] == '*') {
                        depth += 1;
                        self.position += 2;
                    } else self.position += 1;
                }
            } else return;
        }
    }

    /// Reads to `close` (doubled: one of it) from the byte after the opening.
    fn quotedEnd(self: *Lexer, close: u8) Error!void {
        while (self.position < self.source.len) : (self.position += 1) {
            if (self.source[self.position] != close) continue;
            if (self.at(self.position + 1) == close and self.position + 1 < self.source.len) {
                self.position += 1;
                continue;
            }
            self.position += 1;
            return;
        }
        return error.Syntax;
    }

    fn number(self: *Lexer) Kind {
        var kind: Kind = .integer;
        while (std.ascii.isDigit(self.at(self.position))) self.position += 1;
        if (self.at(self.position) == '.') {
            kind = .decimal;
            self.position += 1;
            while (std.ascii.isDigit(self.at(self.position))) self.position += 1;
        }
        const mark = self.at(self.position);
        if (mark == 'e' or mark == 'E') {
            var end = self.position + 1;
            if (self.at(end) == '+' or self.at(end) == '-') end += 1;
            if (std.ascii.isDigit(self.at(end))) {
                while (std.ascii.isDigit(self.at(end))) end += 1;
                self.position = end;
                kind = .decimal;
            }
        }
        return kind;
    }

    pub fn next(self: *Lexer) Error!Token {
        try self.skip();
        const start = self.position;
        if (start >= self.source.len) return .{ .start = self.source.len, .end = self.source.len };
        const byte = self.source[start];
        var kind: Kind = .symbol;
        var national = false;
        if (byte == '\'' or ((byte == 'N' or byte == 'n') and self.at(start + 1) == '\'')) {
            national = byte != '\'';
            self.position += if (national) @as(usize, 2) else 1;
            try self.quotedEnd('\'');
            kind = .string;
        } else if (byte == '[') {
            self.position += 1;
            try self.quotedEnd(']');
            kind = .quoted;
        } else if (byte == '"') {
            self.position += 1;
            try self.quotedEnd('"');
            kind = .quoted;
        } else if (nameStart(byte)) {
            while (self.position < self.source.len and nameByte(self.source[self.position])) self.position += 1;
            kind = .word;
        } else if (byte == '@') {
            kind = .variable;
            self.position += 1;
            if (self.at(self.position) == '@') {
                kind = .system;
                self.position += 1;
            }
            const name = self.position;
            while (self.position < self.source.len and nameByte(self.source[self.position])) self.position += 1;
            if (self.position == name) return error.Syntax;
        } else if (byte == '0' and (self.at(start + 1) == 'x' or self.at(start + 1) == 'X')) {
            self.position += 2;
            while (std.ascii.isHex(self.at(self.position))) self.position += 1;
            kind = .binary;
        } else if (std.ascii.isDigit(byte) or (byte == '.' and std.ascii.isDigit(self.at(start + 1)))) {
            kind = self.number();
        } else if (byte == '$' and (std.ascii.isDigit(self.at(start + 1)) or self.at(start + 1) == '.')) {
            self.position += 1;
            _ = self.number();
            kind = .decimal;
        } else if (byte == '$' and std.ascii.isAlphabetic(self.at(start + 1))) {
            // $action, $identity, $rowguid.
            self.position += 1;
            while (self.position < self.source.len and nameByte(self.source[self.position])) self.position += 1;
            kind = .word;
        } else {
            const following = self.at(start + 1);
            const pair = switch (byte) {
                '<' => following == '=' or following == '>',
                '>' => following == '=',
                '!' => following == '=' or following == '<' or following == '>',
                '+', '-', '*', '/', '%', '&', '|', '^' => following == '=',
                ':' => following == ':',
                else => false,
            };
            switch (byte) {
                '<', '>', '=', '!', '+', '-', '*', '/', '%', '&', '|', '^', '~', '(', ')', ',', '.', ';', ':' => {},
                else => return error.Syntax,
            }
            self.position += if (pair) @as(usize, 2) else 1;
        }
        return .{ .kind = kind, .start = start, .end = self.position, .national = national };
    }

    pub fn peek(self: *const Lexer) Error!Token {
        var copy = self.*;
        return copy.next();
    }

    /// The token after the next one.
    pub fn second(self: *const Lexer) Error!Token {
        var copy = self.*;
        _ = try copy.next();
        return copy.next();
    }

    /// Consumes the bare word `wanted` when it is next.
    pub fn take(self: *Lexer, wanted: []const u8) Error!bool {
        var copy = self.*;
        const token = try copy.next();
        if (!token.is(self.source, wanted)) return false;
        self.position = copy.position;
        return true;
    }

    pub fn takeSymbol(self: *Lexer, wanted: []const u8) Error!bool {
        var copy = self.*;
        const token = try copy.next();
        if (!token.symbol(self.source, wanted)) return false;
        self.position = copy.position;
        return true;
    }

    pub fn expect(self: *Lexer, wanted: []const u8) Error!void {
        if (!try self.take(wanted)) return error.Syntax;
    }

    pub fn expectSymbol(self: *Lexer, wanted: []const u8) Error!void {
        if (!try self.takeSymbol(wanted)) return error.Syntax;
    }

    /// Skips a parenthesised group whose "(" was just read; `position` is
    /// after its ")". Returns the offset of that ")".
    pub fn skipGroup(self: *Lexer) Error!usize {
        var depth: usize = 1;
        while (true) {
            const token = try self.next();
            if (token.kind == .eof) return error.Syntax;
            if (token.symbol(self.source, "(")) depth += 1;
            if (token.symbol(self.source, ")")) {
                depth -= 1;
                if (depth == 0) return token.start;
            }
        }
    }
};

/// The name a word or quoted token spells, unescaped into `out`.
pub fn nameOf(token: Token, source: []const u8, out: []u8) Error![]const u8 {
    const raw = token.text(source);
    if (token.kind == .word) return raw;
    if (token.kind != .quoted) return error.Syntax;
    const close = raw[raw.len - 1];
    return unescape(raw[1 .. raw.len - 1], close, out);
}

/// A string token's value, unescaped into `out`.
pub fn stringOf(token: Token, source: []const u8, out: []u8) Error![]const u8 {
    if (token.kind != .string) return error.Syntax;
    const raw = token.text(source);
    const first: usize = if (token.national) 2 else 1;
    return unescape(raw[first .. raw.len - 1], '\'', out);
}

fn unescape(raw: []const u8, close: u8, out: []u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, close) == null) return raw;
    var used: usize = 0;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        if (used == out.len) return error.NameCapacity;
        out[used] = raw[index];
        used += 1;
        if (raw[index] == close) index += 1;
    }
    return out[0..used];
}

/// The 1-based line `offset` stands on.
pub fn lineOf(source: []const u8, offset: usize) u32 {
    var line: u32 = 1;
    for (source[0..@min(offset, source.len)]) |byte| {
        if (byte == '\n') line += 1;
    }
    return line;
}

const reserved = [_][]const u8{
    "ADD", "ALL", "ALTER", "AND", "ANY", "AS", "ASC", "BEGIN", "BETWEEN", "BREAK", "BY", "CASE", "CHECK", "CLOSE", "COLLATE", "COLUMN", "COMMIT",
    "CONSTRAINT", "CONTINUE", "CREATE", "CROSS", "DEALLOCATE", "DECLARE", "DEFAULT", "DELETE", "DESC", "DISTINCT", "DROP", "ELSE", "END", "ESCAPE",
    "EXCEPT", "EXEC", "EXECUTE", "EXISTS", "FETCH", "FOR", "FOREIGN", "FROM", "FULL", "FUNCTION", "GOTO", "GRANT", "GROUP", "HAVING", "IDENTITY_INSERT",
    "IF", "IN", "INDEX", "INNER", "INSERT", "INTERSECT", "INTO", "IS", "JOIN", "KEY", "LIKE", "MERGE", "NOT", "NULL", "OF", "OFF", "ON", "OPEN", "OPTION",
    "OR", "ORDER", "OUTER", "OVER", "PERCENT", "PIVOT", "PRIMARY", "PRINT", "PROC", "PROCEDURE", "RAISERROR", "REFERENCES", "RETURN", "REVOKE", "ROLLBACK",
    "SAVE", "SELECT", "SET", "SOME", "TABLE", "TABLESAMPLE", "THEN", "TO", "TOP", "TRAN", "TRANSACTION", "TRIGGER", "TRUNCATE", "UNION", "UNIQUE",
    "UNPIVOT", "UPDATE", "USE", "VALUES", "VIEW", "WAITFOR", "WHEN", "WHERE", "WHILE", "WITH",
};

/// A word T-SQL reserves (never a regular identifier).
pub fn isReserved(word: []const u8) bool {
    for (reserved) |known| if (std.ascii.eqlIgnoreCase(known, word)) return true;
    return false;
}

const boundaries = [_][]const u8{
    // Clauses of the statement an expression stands in.
    "AS", "FROM", "WHERE", "GROUP", "HAVING", "ORDER", "UNION", "EXCEPT", "INTERSECT", "OPTION", "FOR", "OFFSET", "INTO", "ON", "INNER", "CROSS",
    "OUTER", "FULL", "JOIN", "LEFT", "RIGHT", "PIVOT", "UNPIVOT", "WHEN", "THEN", "ELSE", "END", "OUTPUT", "VALUES", "USING", "WITH", "ASC", "DESC",
    "ROWS", "ROW", "RANGE", "FETCH", "TO", "WITHIN",
    // Statements, which need no semicolon before them.
    "SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "DECLARE", "SET", "IF", "WHILE", "BEGIN", "RETURN", "PRINT", "EXEC", "EXECUTE", "CREATE", "ALTER",
    "DROP", "TRUNCATE", "COMMIT", "ROLLBACK", "SAVE", "THROW", "RAISERROR", "USE", "BREAK", "CONTINUE", "GOTO", "WAITFOR", "GRANT", "REVOKE", "DENY",
    "OPEN", "CLOSE", "DEALLOCATE", "GO",
};

/// A word that ends an expression standing at the top of a clause.
pub fn isBoundary(word: []const u8) bool {
    for (boundaries) |known| if (std.ascii.eqlIgnoreCase(known, word)) return true;
    return false;
}

const starters = [_][]const u8{
    "SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "DECLARE", "SET", "IF", "WHILE", "BEGIN", "RETURN", "PRINT", "EXEC", "EXECUTE", "CREATE", "ALTER",
    "DROP", "TRUNCATE", "COMMIT", "ROLLBACK", "SAVE", "THROW", "RAISERROR", "USE", "BREAK", "CONTINUE", "GOTO", "WAITFOR", "GRANT", "REVOKE", "DENY",
    "OPEN", "CLOSE", "DEALLOCATE", "END", "ELSE",
};

/// A word that begins a statement (or ends a block).
pub fn isStarter(word: []const u8) bool {
    for (starters) |known| if (std.ascii.eqlIgnoreCase(known, word)) return true;
    return false;
}
