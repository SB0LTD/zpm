//! MySQL's lexical structure (dialect-only; docs/SQL_MYSQL_DIALECT.md): the
//! tokens of one packet of MySQL text in a caller-provided array. Backtick
//! names, '...' and "..." strings with backslash escapes, `#`, `-- ` and
//! block comments, version comments (`/*!40101 ... */` read as text),
//! hexadecimal and bit literals, @user and @@system variables, `?`
//! parameters and MySQL's own operators. No allocation.

pub const Error = error{ Syntax, ProgramLimitExceeded };

pub const Kind = enum(u8) {
    end,
    /// An unquoted word: a keyword or a name.
    word,
    /// `name` (the quotes are inside the token).
    quoted,
    /// '...' or "..." (the quotes are inside the token).
    string,
    number,
    /// 0x..., x'...'.
    hex,
    /// 0b..., b'...'.
    bits,
    /// `?` or `$n`; `value` is its number.
    param,
    /// @name, @`name`, @'name'.
    user_variable,
    /// @@name, @@session.name.
    system_variable,
    symbol,
};

pub const Symbol = enum(u8) {
    none,
    comma,
    lparen,
    rparen,
    semicolon,
    dot,
    star,
    plus,
    minus,
    slash,
    percent,
    eq,
    null_eq,
    ne,
    lt,
    le,
    gt,
    ge,
    shift_left,
    shift_right,
    ampersand,
    and_and,
    pipe,
    pipe_pipe,
    caret,
    tilde,
    bang,
    assign,
    arrow,
    arrow_text,
    colon,
};

pub const Token = struct {
    kind: Kind = .end,
    symbol: Symbol = .none,
    /// A parameter's number.
    value: u16 = 0,
    start: u32 = 0,
    end: u32 = 0,

    pub fn text(self: Token, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }
};

/// Version comments up to this server version are read as text
/// (`/*!80000 INVISIBLE */`), later ones skipped.
pub const version_number = 80400;

fn letter(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or byte == '_' or byte == '$' or byte >= 0x80;
}

fn digit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn hexDigit(byte: u8) bool {
    return digit(byte) or (byte >= 'a' and byte <= 'f') or (byte >= 'A' and byte <= 'F');
}

fn space(byte: u8) bool {
    return byte == ' ' or (byte >= 9 and byte <= 13);
}

/// Tokenizes `source` into `out`, an `end` token last. Returns the token
/// count without it. `fail_at` is the position of a syntax error.
pub fn tokenize(source: []const u8, backslash: bool, ansi_quotes: bool, out: []Token, fail_at: *usize) Error!usize {
    var at: usize = 0;
    var count: usize = 0;
    var params: u16 = 0;
    var in_version = false;
    while (true) {
        // Whitespace and comments.
        while (at < source.len) {
            const byte = source[at];
            const following: u8 = if (at + 1 < source.len) source[at + 1] else 0;
            if (space(byte)) {
                at += 1;
            } else if (byte == '#') {
                while (at < source.len and source[at] != '\n') at += 1;
            } else if (byte == '-' and following == '-' and (at + 2 >= source.len or space(source[at + 2]))) {
                while (at < source.len and source[at] != '\n') at += 1;
            } else if (in_version and byte == '*' and following == '/') {
                in_version = false;
                at += 2;
            } else if (byte == '/' and following == '*') {
                fail_at.* = at;
                if (at + 2 < source.len and source[at + 2] == '!') {
                    var number: usize = 0;
                    var digits: usize = 0;
                    at += 3;
                    while (at < source.len and digit(source[at]) and digits < 6) : (at += 1) {
                        number = number * 10 + (source[at] - '0');
                        digits += 1;
                    }
                    if (digits == 0 or number <= version_number) {
                        in_version = true;
                        continue;
                    }
                } else at += 2;
                while (at + 1 < source.len and !(source[at] == '*' and source[at + 1] == '/')) at += 1;
                if (at + 1 >= source.len) return error.Syntax;
                at += 2;
            } else break;
        }
        if (count + 1 > out.len) return error.ProgramLimitExceeded;
        if (at >= source.len) {
            if (in_version) return error.Syntax;
            out[count] = .{ .start = @intCast(source.len), .end = @intCast(source.len) };
            return count;
        }
        fail_at.* = at;
        const start = at;
        const byte = source[at];
        const following: u8 = if (at + 1 < source.len) source[at + 1] else 0;
        var token: Token = .{ .start = @intCast(start) };
        if (byte == '`' or (byte == '"' and ansi_quotes)) {
            at = try quotedEnd(source, at, byte, false);
            token.kind = .quoted;
        } else if (byte == '\'' or byte == '"') {
            at = try quotedEnd(source, at, byte, backslash);
            token.kind = .string;
        } else if ((byte == 'x' or byte == 'X' or byte == 'b' or byte == 'B') and following == '\'') {
            at = try quotedEnd(source, at + 1, '\'', false);
            token.kind = if (byte == 'x' or byte == 'X') .hex else .bits;
        } else if ((byte == 'n' or byte == 'N') and following == '\'') {
            token.start += 1;
            at = try quotedEnd(source, at + 1, '\'', backslash);
            token.kind = .string;
        } else if (letter(byte)) {
            if (byte == '$' and digit(following)) {
                at += 1;
                var number: u32 = 0;
                while (at < source.len and digit(source[at])) : (at += 1) number = @min(number * 10 + (source[at] - '0'), 100000);
                if (number == 0 or number > 65535) return error.Syntax;
                token.kind = .param;
                token.value = @intCast(number);
            } else {
                while (at < source.len and (letter(source[at]) or digit(source[at]))) at += 1;
                token.kind = .word;
            }
        } else if (byte == '0' and following == 'x' and at + 2 < source.len and hexDigit(source[at + 2])) {
            at += 2;
            while (at < source.len and hexDigit(source[at])) at += 1;
            token.kind = .hex;
        } else if (byte == '0' and following == 'b' and at + 2 < source.len and (source[at + 2] == '0' or source[at + 2] == '1')) {
            at += 2;
            while (at < source.len and (source[at] == '0' or source[at] == '1')) at += 1;
            token.kind = .bits;
        } else if (digit(byte) or (byte == '.' and digit(following) and !afterName(out[0..count], start))) {
            token.kind = .number;
            while (at < source.len and digit(source[at])) at += 1;
            if (at < source.len and source[at] == '.') {
                at += 1;
                while (at < source.len and digit(source[at])) at += 1;
            }
            if (at < source.len and (source[at] == 'e' or source[at] == 'E')) {
                var probe = at + 1;
                if (probe < source.len and (source[probe] == '+' or source[probe] == '-')) probe += 1;
                if (probe < source.len and digit(source[probe])) {
                    at = probe;
                    while (at < source.len and digit(source[at])) at += 1;
                }
            }
            // A name may start with digits (`2fa_codes`).
            if (at < source.len and letter(source[at])) {
                for (source[start..at]) |part| if (!digit(part)) return error.Syntax;
                while (at < source.len and (letter(source[at]) or digit(source[at]))) at += 1;
                token.kind = .word;
            }
        } else if (byte == '@') {
            at += 1;
            token.kind = .user_variable;
            if (following == '@') {
                at += 1;
                token.kind = .system_variable;
            }
            if (at < source.len and (source[at] == '`' or source[at] == '\'' or source[at] == '"')) {
                at = try quotedEnd(source, at, source[at], false);
            } else {
                const name_start = at;
                while (at < source.len and (letter(source[at]) or digit(source[at]) or source[at] == '.')) at += 1;
                if (at == name_start) return error.Syntax;
            }
        } else if (byte == '?') {
            at += 1;
            params += 1;
            token.kind = .param;
            token.value = params;
        } else {
            token.kind = .symbol;
            const third: u8 = if (at + 2 < source.len) source[at + 2] else 0;
            var width: usize = 1;
            token.symbol = switch (byte) {
                ',' => .comma,
                '(' => .lparen,
                ')' => .rparen,
                ';' => .semicolon,
                '.' => .dot,
                '*' => .star,
                '+' => .plus,
                '/' => .slash,
                '%' => .percent,
                '=' => .eq,
                '^' => .caret,
                '~' => .tilde,
                '-' => blk: {
                    if (following != '>') break :blk .minus;
                    width = if (third == '>') 3 else 2;
                    break :blk if (third == '>') Symbol.arrow_text else Symbol.arrow;
                },
                '<' => blk: {
                    if (following == '=') {
                        width = if (third == '>') 3 else 2;
                        break :blk if (third == '>') Symbol.null_eq else Symbol.le;
                    }
                    if (following == '>') {
                        width = 2;
                        break :blk .ne;
                    }
                    if (following == '<') {
                        width = 2;
                        break :blk .shift_left;
                    }
                    break :blk .lt;
                },
                '>' => blk: {
                    if (following == '=') {
                        width = 2;
                        break :blk .ge;
                    }
                    if (following == '>') {
                        width = 2;
                        break :blk .shift_right;
                    }
                    break :blk .gt;
                },
                '!' => blk: {
                    if (following != '=') break :blk .bang;
                    width = 2;
                    break :blk .ne;
                },
                '&' => blk: {
                    if (following != '&') break :blk .ampersand;
                    width = 2;
                    break :blk .and_and;
                },
                '|' => blk: {
                    if (following != '|') break :blk .pipe;
                    width = 2;
                    break :blk .pipe_pipe;
                },
                ':' => blk: {
                    if (following != '=') break :blk .colon;
                    width = 2;
                    break :blk .assign;
                },
                else => return error.Syntax,
            };
            at += width;
        }
        token.end = @intCast(at);
        out[count] = token;
        count += 1;
    }
}

/// `.5` right after a name is the start of a digit-led column (`t.5x`).
fn afterName(tokens: []const Token, start: usize) bool {
    if (tokens.len == 0) return false;
    const last = tokens[tokens.len - 1];
    return last.end == start and (last.kind == .word or last.kind == .quoted);
}

/// The position after the quoted text that opens at `start`.
fn quotedEnd(source: []const u8, start: usize, quote: u8, backslash: bool) Error!usize {
    var at = start + 1;
    while (at < source.len) {
        const byte = source[at];
        if (byte == '\\' and backslash) {
            at += 2;
            continue;
        }
        if (byte == quote) {
            if (at + 1 < source.len and source[at + 1] == quote) {
                at += 2;
                continue;
            }
            return at + 1;
        }
        at += 1;
    }
    return error.Syntax;
}

/// Decodes a quoted token (its quotes included) into `out`: doubled quotes,
/// and MySQL's backslash escapes for a string.
pub fn decode(text: []const u8, backslash: bool, out: []u8) Error![]u8 {
    if (text.len < 2) return error.Syntax;
    const quote = text[0];
    const escapes = backslash and quote != '`';
    var at: usize = 1;
    var len: usize = 0;
    while (at < text.len - 1) {
        var byte = text[at];
        if (byte == quote) {
            at += 1;
        } else if (byte == '\\' and escapes and at + 1 < text.len) {
            at += 1;
            byte = switch (text[at]) {
                '0' => 0,
                'b' => 8,
                'n' => 10,
                'r' => 13,
                't' => 9,
                'Z' => 26,
                // `\%` and `\_` keep the backslash: LIKE patterns read it.
                '%', '_' => blk: {
                    if (len == out.len) return error.ProgramLimitExceeded;
                    out[len] = '\\';
                    len += 1;
                    break :blk text[at];
                },
                else => text[at],
            };
        }
        at += 1;
        if (len == out.len) return error.ProgramLimitExceeded;
        out[len] = byte;
        len += 1;
    }
    return out[0..len];
}

/// The bytes of a hexadecimal (0x..., x'...') or bit (0b..., b'...') literal.
pub fn decodeBytes(token: Token, source: []const u8, out: []u8) Error![]u8 {
    var body = token.text(source);
    body = if (body.len >= 3 and body[1] == '\'') body[2 .. body.len - 1] else body[2..];
    const step: usize = if (token.kind == .hex) 2 else 8;
    const base: u8 = if (token.kind == .hex) 16 else 2;
    const total = (body.len + step - 1) / step;
    if (total > out.len) return error.ProgramLimitExceeded;
    var len: usize = 0;
    var filled = total * step - body.len;
    var value: u16 = 0;
    for (body) |byte| {
        const part: u16 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return error.Syntax,
        };
        if (part >= base) return error.Syntax;
        value = value * base + part;
        filled += 1;
        if (filled == step) {
            out[len] = @intCast(value);
            len += 1;
            value = 0;
            filled = 0;
        }
    }
    return out[0..len];
}
