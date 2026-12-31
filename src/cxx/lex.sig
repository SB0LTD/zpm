//! @zpm/cxx: characters to preprocessing tokens. A token is a range of the source; line splices
//! (backslash, newline) inside it are taken out by `spelling`.

const std = @import("std");

pub const Kind = enum(u8) {
    eof,
    /// The end of a directive's line; only there.
    newline,
    ident,
    number,
    char_lit,
    string_lit,
    /// A character that begins no token.
    other,
    /// A word that says nothing to the parser: language.sig. The preprocessor leaves it out.
    dropped,
    // Only inside the preprocessor.
    placemarker,
    arg_end,
    macro_param,
    // From pragmas to the parser; `sym` is the pragma's text.
    pragma,
    /// Many numbers with commas between them, in a list in braces: pp_tables.sig.
    table,

    l_paren,
    r_paren,
    l_brace,
    r_brace,
    l_square,
    r_square,
    semi,
    comma,
    colon,
    colon_colon,
    question,
    dot,
    dot_star,
    ellipsis,
    arrow,
    arrow_star,
    plus,
    minus,
    star,
    slash,
    percent,
    caret,
    amp,
    pipe,
    tilde,
    bang,
    equal,
    less,
    greater,
    plus_equal,
    minus_equal,
    star_equal,
    slash_equal,
    percent_equal,
    caret_equal,
    amp_equal,
    pipe_equal,
    less_less,
    greater_greater,
    less_less_equal,
    greater_greater_equal,
    equal_equal,
    bang_equal,
    less_equal,
    greater_equal,
    spaceship,
    amp_amp,
    pipe_pipe,
    plus_plus,
    minus_minus,
    hash,
    hash_hash,
    /// In front of the words of Objective-C.
    at,

    kw_alignas,
    kw_alignof,
    kw_asm,
    kw_auto,
    kw_bool,
    kw_break,
    kw_case,
    kw_catch,
    kw_char,
    kw_char8_t,
    kw_char16_t,
    kw_char32_t,
    kw_class,
    kw_concept,
    kw_const,
    kw_consteval,
    kw_constexpr,
    kw_constinit,
    kw_const_cast,
    kw_continue,
    kw_co_await,
    kw_co_return,
    kw_co_yield,
    kw_decltype,
    kw_default,
    kw_delete,
    kw_do,
    kw_double,
    kw_dynamic_cast,
    kw_else,
    kw_enum,
    kw_explicit,
    kw_export,
    kw_extern,
    kw_false,
    kw_float,
    kw_for,
    kw_friend,
    kw_goto,
    kw_if,
    kw_inline,
    kw_int,
    kw_long,
    kw_mutable,
    kw_namespace,
    kw_new,
    kw_noexcept,
    kw_nullptr,
    kw_operator,
    kw_private,
    kw_protected,
    kw_public,
    kw_register,
    kw_reinterpret_cast,
    kw_requires,
    kw_return,
    kw_short,
    kw_signed,
    kw_sizeof,
    kw_static,
    kw_static_assert,
    kw_static_cast,
    kw_struct,
    kw_switch,
    kw_template,
    kw_this,
    kw_thread_local,
    kw_throw,
    kw_true,
    kw_try,
    kw_typedef,
    kw_typeid,
    kw_typename,
    kw_union,
    kw_unsigned,
    kw_using,
    kw_virtual,
    kw_void,
    kw_volatile,
    kw_wchar_t,
    kw_while,
    // Extensions of GCC and Clang.
    kw___attribute__,
    kw___builtin_bit_cast,
    kw___builtin_convertvector,
    kw___builtin_offsetof,
    kw___builtin_va_arg,
    kw___complex__,
    kw___imag__,
    kw___real__,
    kw___declspec,
    kw___extension__,
    kw___float128,
    kw___func__,
    kw___FUNCTION__,
    kw___PRETTY_FUNCTION__,
    kw___int128,
    kw___label__,
    kw___null,
    kw___restrict,
    kw___thread,
    kw___typeof__,
    kw__Atomic,
    kw__BitInt,
    kw__Float16,
    kw___fp16,
    kw___bf16,
    kw__Generic,
    kw__Noreturn,

    pub fn isKeyword(k: Kind) bool {
        return @backingInt(k) >= @backingInt(Kind.kw_alignas);
    }
    pub fn isPunct(k: Kind) bool {
        return @backingInt(k) >= @backingInt(Kind.l_paren) and !k.isKeyword();
    }

    /// Of operators and brackets; "" for the others.
    pub fn punct(k: Kind) []const u8 {
        return switch (k) {
            .l_paren => "(",
            .r_paren => ")",
            .l_brace => "{",
            .r_brace => "}",
            .l_square => "[",
            .r_square => "]",
            .semi => ";",
            .comma => ",",
            .colon => ":",
            .colon_colon => "::",
            .question => "?",
            .dot => ".",
            .dot_star => ".*",
            .ellipsis => "...",
            .arrow => "->",
            .arrow_star => "->*",
            .plus => "+",
            .minus => "-",
            .star => "*",
            .slash => "/",
            .percent => "%",
            .caret => "^",
            .amp => "&",
            .pipe => "|",
            .tilde => "~",
            .bang => "!",
            .equal => "=",
            .less => "<",
            .greater => ">",
            .plus_equal => "+=",
            .minus_equal => "-=",
            .star_equal => "*=",
            .slash_equal => "/=",
            .percent_equal => "%=",
            .caret_equal => "^=",
            .amp_equal => "&=",
            .pipe_equal => "|=",
            .less_less => "<<",
            .greater_greater => ">>",
            .less_less_equal => "<<=",
            .greater_greater_equal => ">>=",
            .equal_equal => "==",
            .bang_equal => "!=",
            .less_equal => "<=",
            .greater_equal => ">=",
            .spaceship => "<=>",
            .amp_amp => "&&",
            .pipe_pipe => "||",
            .plus_plus => "++",
            .minus_minus => "--",
            .hash => "#",
            .hash_hash => "##",
            .at => "@",
            else => "",
        };
    }
};

/// Other spellings of keywords, and the operators that are words.
pub const word_aliases = [_]struct { []const u8, Kind }{
    .{ "and", .amp_amp },
    .{ "and_eq", .amp_equal },
    .{ "bitand", .amp },
    .{ "bitor", .pipe },
    .{ "compl", .tilde },
    .{ "not", .bang },
    .{ "not_eq", .bang_equal },
    .{ "or", .pipe_pipe },
    .{ "or_eq", .pipe_equal },
    .{ "xor", .caret },
    .{ "xor_eq", .caret_equal },
    .{ "__alignof", .kw_alignof },
    .{ "__alignof__", .kw_alignof },
    .{ "_Alignof", .kw_alignof },
    .{ "_Alignas", .kw_alignas },
    .{ "__asm", .kw_asm },
    .{ "__asm__", .kw_asm },
    .{ "__attribute", .kw___attribute__ },
    .{ "__complex", .kw___complex__ },
    .{ "_Complex", .kw___complex__ },
    .{ "__imag", .kw___imag__ },
    .{ "__real", .kw___real__ },
    .{ "__const", .kw_const },
    .{ "__const__", .kw_const },
    .{ "__decltype", .kw_decltype },
    .{ "__inline", .kw_inline },
    .{ "__inline__", .kw_inline },
    .{ "__int128_t", .kw___int128 },
    .{ "__restrict__", .kw___restrict },
    .{ "__signed", .kw_signed },
    .{ "__signed__", .kw_signed },
    .{ "_Static_assert", .kw_static_assert },
    .{ "__typeof", .kw___typeof__ },
    .{ "__volatile", .kw_volatile },
    .{ "__volatile__", .kw_volatile },
    .{ "_Thread_local", .kw_thread_local },
};

pub const Raw = struct {
    kind: Kind,
    /// First on its line; white space before it; has splices inside.
    bol: bool = false,
    space: bool = false,
    spliced: bool = false,
    start: u32,
    end: u32,
};

/// Writes `src` to `dst`, which has as much room, with `??=` as `#` and so on. How much that is.
pub fn replaceTrigraphs(dst: []u8, src: []const u8) usize {
    const from = "=/'()!<>-";
    const to = "#\\^[]|{}~";
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) : (n += 1) {
        const which = if (i + 2 < src.len and src[i] == '?' and src[i + 1] == '?') std.mem.indexOfScalar(u8, from, src[i + 2]) else null;
        dst[n] = if (which) |k| to[k] else src[i];
        i += if (which != null) 3 else 1;
    }
    return n;
}

test "trigraphs" {
    var buf: [64]u8 = undefined;
    const src = "??=a ??(0??) ???/ ??' ?? ??";
    try std.testing.expectEqualStrings("#a [0] ?\\ ^ ?? ??", buf[0..replaceTrigraphs(&buf, src)]);
}

pub const Problem = enum { none, comment, string, char, raw_string };

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
pub fn isIdentStart(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '_', '$', 0x80...0xff => true,
        else => false,
    };
}
pub fn isIdentPart(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

/// Length of a line splice at `i`, 0 when there is none. Blanks before the newline are accepted.
pub fn spliceLen(src: []const u8, i: u32) u32 {
    if (i >= src.len or src[i] != '\\') return 0;
    var j = i + 1;
    while (j < src.len and (src[j] == ' ' or src[j] == '\t' or src[j] == '\r')) j += 1;
    return if (j < src.len and src[j] == '\n') j + 1 - i else 0;
}

pub const Lexer = struct {
    src: []const u8,
    i: u32 = 0,
    bol: bool = true,
    spliced: bool = false,
    /// Inside a directive: a newline is a token, and stays until `endLine`.
    directive: bool = false,
    /// The text is assembly: a quote that nothing closes is a character like others, and there are no
    /// raw strings, no other spellings of brackets and no `$` in names.
    assembly: bool = false,
    /// The text is no C, but has its directives and comments: a quote that nothing closes goes on to the
    /// end of the line, and there is none of the other things that `assembly` does without either.
    loose: bool = false,
    /// `$` may stand in names.
    dollars: bool = true,
    /// The text is C: a name right behind a literal is a token of its own.
    c: bool = false,
    /// Where the comments in front of the last token begin and end; the same place: there were none.
    comment: [2]u32 = .{ 0, 0 },
    /// What was not closed in the last token.
    problem: Problem = .none,

    pub fn init(src: []const u8) Lexer {
        // The byte order mark.
        return .{ .src = src, .i = if (std.mem.startsWith(u8, src, "\xef\xbb\xbf")) 3 else 0 };
    }

    fn simple(l: *const Lexer) bool {
        return l.assembly or l.loose;
    }

    /// The character here, 0 at the end; steps over splices.
    fn cur(l: *Lexer) u8 {
        while (l.i < l.src.len) {
            const c = l.src[l.i];
            if (c != '\\') return c;
            const n = spliceLen(l.src, l.i);
            if (n == 0) return c;
            l.i += n;
            l.spliced = true;
        }
        return 0;
    }
    fn bump(l: *Lexer) void {
        _ = l.cur();
        if (l.i < l.src.len) l.i += 1;
    }
    fn peek(l: *Lexer) u8 {
        const save = l.i;
        l.bump();
        const c = l.cur();
        l.i = save;
        return c;
    }
    fn eat(l: *Lexer, c: u8) bool {
        if (l.cur() != c) return false;
        l.bump();
        return true;
    }

    /// Steps over the rest of the line of a directive, its newline included.
    pub fn endLine(l: *Lexer) void {
        l.directive = true;
        while (true) {
            const t = l.next();
            if (t.kind == .newline or t.kind == .eof) break;
        }
        l.problem = .none;
        l.directive = false;
        if (l.i < l.src.len) l.i += 1;
        l.bol = true;
    }

    /// The bytes up to the end of the line, comments included, without moving.
    pub fn restOfLine(l: *const Lexer) []const u8 {
        var j = l.i;
        while (j < l.src.len and l.src[j] != '\n') {
            const n = spliceLen(l.src, j);
            j += if (n == 0) 1 else n;
        }
        return l.src[l.i..j];
    }

    pub fn next(l: *Lexer) Raw {
        var space = false;
        l.problem = .none;
        l.comment = .{ 0, 0 };
        while (true) {
            const c = l.cur();
            const before = l.i;
            if (l.i >= l.src.len) return .{ .kind = .eof, .bol = l.bol, .space = space, .start = l.i, .end = l.i };
            switch (c) {
                ' ', '\t', '\r', 0x0b, 0x0c => l.i += 1,
                '\n' => {
                    if (l.directive) return .{ .kind = .newline, .space = space, .start = l.i, .end = l.i };
                    l.i += 1;
                    l.bol = true;
                },
                '/' => switch (l.peek()) {
                    '/' => while (l.i < l.src.len and l.cur() != '\n' and l.i < l.src.len) {
                        l.i += 1;
                    },
                    '*' => {
                        l.bump();
                        l.bump();
                        if (std.mem.indexOfPos(u8, l.src, l.i, "*/")) |e| {
                            l.i = @intCast(e + 2);
                        } else {
                            l.i = @intCast(l.src.len);
                            l.problem = .comment;
                        }
                    },
                    else => break,
                },
                else => break,
            }
            if (c == '/') l.comment = .{ if (l.comment[1] == 0) before else l.comment[0], l.i };
            space = true;
        }
        var t: Raw = .{ .kind = .other, .bol = l.bol, .space = space, .start = l.i, .end = 0 };
        l.bol = false;
        l.spliced = false;
        t.kind = l.token();
        t.end = l.i;
        t.spliced = l.spliced;
        return t;
    }

    fn token(l: *Lexer) Kind {
        const c = l.cur();
        if (isIdentStart(c) and !((l.assembly or !l.dollars) and c == '$')) {
            const start = l.i;
            var n: u32 = 0;
            var word: [3]u8 = undefined;
            while (isIdentPart(l.cur()) and l.i < l.src.len and !((l.assembly or !l.dollars) and l.cur() == '$')) {
                if (n < 3) word[n] = l.cur();
                n += 1;
                l.bump();
            }
            if (n <= 3 and l.i - start <= 3 and (l.cur() == '"' or l.cur() == '\'')) {
                const w = word[0..n];
                const is_raw = w[n - 1] == 'R' and !l.simple();
                const p = if (is_raw) w[0 .. n - 1] else w;
                const prefix = p.len == 0 or (p.len == 1 and (p[0] == 'L' or p[0] == 'u' or p[0] == 'U')) or std.mem.eql(u8, p, "u8");
                if (prefix and l.cur() == '"') return if (is_raw) l.rawString() else l.quoted('"');
                if (prefix and !is_raw) return l.quoted('\'');
            }
            return .ident;
        }
        if (isDigit(c) or (c == '.' and isDigit(l.peek()))) {
            l.number();
            return .number;
        }
        if (c == '"' or c == '\'') return l.quoted(c);
        l.bump();
        return l.operator(c);
    }

    fn number(l: *Lexer) void {
        while (l.i < l.src.len) {
            const c = l.cur();
            if (c == 'e' or c == 'E' or c == 'p' or c == 'P') {
                l.bump();
                const s = l.cur();
                if (s == '+' or s == '-') l.bump();
            } else if (isIdentPart(c) or c == '.') {
                l.bump();
            } else if (c == '\'' and !l.loose and isIdentPart(l.peek()) and l.peek() < 0x80) {
                l.bump();
            } else break;
        }
    }

    fn quoted(l: *Lexer, quote: u8) Kind {
        l.bump();
        const behind = l.i;
        while (true) {
            const c = l.cur();
            if (l.i >= l.src.len or c == '\n') {
                if (l.assembly) {
                    l.i = behind;
                    return .other;
                }
                if (l.loose) return .other;
                l.problem = if (quote == '"') .string else .char;
                return .other;
            }
            l.bump();
            if (c == quote) break;
            if (c == '\\') l.bump();
        }
        if (!l.loose) l.suffix();
        return if (quote == '"') .string_lit else .char_lit;
    }

    fn rawString(l: *Lexer) Kind {
        l.i += 1; // the quote
        const d = l.i;
        while (l.i < l.src.len and l.src[l.i] != '(' and l.i - d <= 16) l.i += 1;
        const delim = l.src[d..l.i];
        if (l.i >= l.src.len or l.src[l.i] != '(') {
            l.problem = .raw_string;
            return .other;
        }
        while (l.i < l.src.len) : (l.i += 1) {
            if (l.src[l.i] != ')') continue;
            const rest = l.src[l.i + 1 ..];
            if (rest.len > delim.len and std.mem.startsWith(u8, rest, delim) and rest[delim.len] == '"') {
                l.i += @intCast(delim.len + 2);
                l.suffix();
                // Splices inside a raw string are part of it.
                l.spliced = false;
                return .string_lit;
            }
        }
        l.problem = .raw_string;
        return .other;
    }

    /// The suffix of a user-defined literal. `"%"PRId64` is not one: only names with an underscore
    /// and those of the standard library count.
    fn suffix(l: *Lexer) void {
        if (l.c or !isIdentStart(l.cur())) return;
        const save = l.i;
        var buf: [4]u8 = undefined;
        var n: u32 = 0;
        while (isIdentPart(l.cur()) and l.i < l.src.len) {
            if (n < 4) buf[n] = l.cur();
            n += 1;
            l.bump();
        }
        if (buf[0] == '_') return;
        for ([_][]const u8{ "s", "sv", "h", "min", "ms", "us", "ns", "y", "d", "i", "il", "if" }) |w| {
            if (n == w.len and std.mem.eql(u8, w, buf[0..n])) return;
        }
        l.i = save;
    }

    /// `c` has been read.
    fn operator(l: *Lexer, c: u8) Kind {
        switch (c) {
            '(' => return .l_paren,
            ')' => return .r_paren,
            '{' => return .l_brace,
            '}' => return .r_brace,
            '[' => return .l_square,
            ']' => return .r_square,
            ';' => return .semi,
            ',' => return .comma,
            '?' => return .question,
            '@' => return .at,
            '~' => return .tilde,
            ':' => {
                if (l.eat(':')) return .colon_colon;
                return if (!l.simple() and l.eat('>')) .r_square else .colon;
            },
            '.' => {
                if (l.eat('*')) return .dot_star;
                if (l.cur() == '.' and l.peek() == '.') {
                    l.bump();
                    l.bump();
                    return .ellipsis;
                }
                return .dot;
            },
            '+' => {
                if (l.eat('+')) return .plus_plus;
                return if (l.eat('=')) .plus_equal else .plus;
            },
            '-' => {
                if (l.eat('-')) return .minus_minus;
                if (l.eat('=')) return .minus_equal;
                if (!l.eat('>')) return .minus;
                return if (l.eat('*')) .arrow_star else .arrow;
            },
            '*' => return if (l.eat('=')) .star_equal else .star,
            '/' => return if (l.eat('=')) .slash_equal else .slash,
            '^' => return if (l.eat('=')) .caret_equal else .caret,
            '!' => return if (l.eat('=')) .bang_equal else .bang,
            '=' => return if (l.eat('=')) .equal_equal else .equal,
            '&' => {
                if (l.eat('&')) return .amp_amp;
                return if (l.eat('=')) .amp_equal else .amp;
            },
            '|' => {
                if (l.eat('|')) return .pipe_pipe;
                return if (l.eat('=')) .pipe_equal else .pipe;
            },
            '#' => return if (l.eat('#')) .hash_hash else .hash,
            '%' => {
                if (l.simple()) return .percent;
                if (l.eat('=')) return .percent_equal;
                if (l.eat('>')) return .r_brace;
                if (!l.eat(':')) return .percent;
                if (l.cur() == '%' and l.peek() == ':') {
                    l.bump();
                    l.bump();
                    return .hash_hash;
                }
                return .hash;
            },
            '<' => {
                if (l.eat('<')) return if (l.eat('=')) .less_less_equal else .less_less;
                if (l.eat('=')) return if (l.eat('>')) .spaceship else .less_equal;
                if (l.simple()) return .less;
                if (l.eat('%')) return .l_brace;
                if (l.cur() != ':') return .less;
                // `<::` is `<` `::` unless `:` or `>` follows.
                if (l.peek() == ':') {
                    const save = l.i;
                    l.bump();
                    l.bump();
                    const after = l.cur();
                    l.i = save;
                    if (after != ':' and after != '>') return .less;
                }
                l.bump();
                return .l_square;
            },
            '>' => {
                if (l.eat('>')) return if (l.eat('=')) .greater_greater_equal else .greater_greater;
                return if (l.eat('=')) .greater_equal else .greater;
            },
            else => return .other,
        }
    }

    /// The token's text; `buf` is used when it has splices, and must hold it.
    pub fn spelling(l: *const Lexer, t: Raw, buf: []u8) error{NoSpace}![]const u8 {
        const raw = l.src[t.start..t.end];
        if (!t.spliced) return raw;
        var n: usize = 0;
        var j = t.start;
        while (j < t.end) {
            const s = spliceLen(l.src, j);
            if (s != 0) {
                j += s;
                continue;
            }
            if (n == buf.len) return error.NoSpace;
            buf[n] = l.src[j];
            n += 1;
            j += 1;
        }
        return buf[0..n];
    }
};

fn expectKinds(src: []const u8, kinds: []const Kind) !void {
    var l: Lexer = .init(src);
    for (kinds) |k| try std.testing.expectEqual(k, l.next().kind);
    try std.testing.expectEqual(Kind.eof, l.next().kind);
}

test "assembly" {
    var l: Lexer = .init("mov 'a, %>$x // its\n@ don't\n'b' R\"c\"");
    l.assembly = true;
    for ([_]Kind{ .ident, .other, .ident, .comma, .percent, .greater, .other, .ident, .at, .ident, .other, .ident, .char_lit, .ident, .string_lit, .eof }) |k| {
        try std.testing.expectEqual(k, l.next().kind);
        try std.testing.expectEqual(Problem.none, l.problem);
    }
}
test "text that is no C" {
    var l: Lexer = .init("\"a\"\"b\" <: 1'2\n\"open  text\nend\"_x");
    l.loose = true;
    for ([_]Kind{ .string_lit, .string_lit, .less, .colon, .number, .other, .other, .ident, .other, .eof }) |k| {
        const t = l.next();
        try std.testing.expectEqual(k, t.kind);
        try std.testing.expectEqual(Problem.none, l.problem);
        if (t.kind == .other and t.bol) try std.testing.expectEqualStrings("\"open  text", l.src[t.start..t.end]);
    }
}

test "names without dollars" {
    try expectKinds("a$b", &.{.ident});
    var l: Lexer = .init("a$b");
    l.dollars = false;
    for ([_]Kind{ .ident, .other, .ident, .eof }) |k| try std.testing.expectEqual(k, l.next().kind);
}
test "comments are remembered" {
    var l: Lexer = .init("a /* b */ // c\nd e");
    _ = l.next();
    try std.testing.expectEqual([2]u32{ 0, 0 }, l.comment);
    _ = l.next();
    try std.testing.expectEqualStrings("/* b */ // c", l.src[l.comment[0]..l.comment[1]]);
    _ = l.next();
    try std.testing.expectEqual([2]u32{ 0, 0 }, l.comment);
}
test "operators" {
    try expectKinds("a<<=b<=>c->*d...x.*y", &.{ .ident, .less_less_equal, .ident, .spaceship, .ident, .arrow_star, .ident, .ellipsis, .ident, .dot_star, .ident });
    try expectKinds("<::a> <:b:> <:::c %:%: ..", &.{ .less, .colon_colon, .ident, .greater, .l_square, .ident, .r_square, .l_square, .colon_colon, .ident, .hash_hash, .dot, .dot });
    try expectKinds("@\"a\" @end", &.{ .at, .string_lit, .at, .ident });
    try expectKinds("a>>b >>= >= > =", &.{ .ident, .greater_greater, .ident, .greater_greater_equal, .greater_equal, .greater, .equal });
}

test "literals" {
    try expectKinds("1'000'000ull .5e+3 0x1p-3 1.2.3 'a' L'\\'' u8\"x\\\"y\"", &.{ .number, .number, .number, .number, .char_lit, .char_lit, .string_lit });
    try expectKinds("R\"x(a)\" b\n)x\" uR\"()\"", &.{ .string_lit, .string_lit });
    try expectKinds("\"a\"_km \"a\"sv \"a\"PRId", &.{ .string_lit, .string_lit, .string_lit, .ident });
    try expectKinds("LR 'x' foo\"y\"", &.{ .ident, .char_lit, .ident, .string_lit });
    var l: Lexer = .init("\"abc\n");
    try std.testing.expectEqual(Kind.other, l.next().kind);
    try std.testing.expectEqual(Problem.string, l.problem);
}

test "splices and comments" {
    var l: Lexer = .init("ab\\\ncd // x \\\n y\nz /* \n */ +\\\n=");
    var buf: [16]u8 = undefined;
    const t = l.next();
    try std.testing.expectEqualStrings("abcd", try l.spelling(t, &buf));
    const z = l.next();
    try std.testing.expect(z.bol and z.kind == .ident);
    try std.testing.expectEqual(Kind.plus_equal, l.next().kind);
    try std.testing.expectEqual(Kind.eof, l.next().kind);
    l = .init("/* open");
    _ = l.next();
    try std.testing.expectEqual(Problem.comment, l.problem);
}

test "directive lines" {
    var l: Lexer = .init("a b\nc");
    l.directive = true;
    _ = l.next();
    _ = l.next();
    try std.testing.expectEqual(Kind.newline, l.next().kind);
    try std.testing.expectEqual(Kind.newline, l.next().kind);
    l.endLine();
    const c = l.next();
    try std.testing.expect(c.kind == .ident and c.bol);
}
