//! SQL lexers (Layer 0). Callers keep `source` alive for the statement; spans
//! index into it.
//!
//! `Tokenizer` is the statement-pipeline lexer (design §4.1): words (ASCII
//! case-folded on comparison), double-quoted identifiers that keep their case
//! (`""` escapes), string literals with `''` escaping, integer, decimal and
//! exponent literals, `$n` placeholders, the operators
//! `= <> != < <= > >= + - * / % || :: -> ->> #> #>> @> <@ ? & | # << >> ~` and punctuation,
//! with whitespace, `--` and (nested) `/* */` comments between tokens.
//! PostgreSQL's other string forms are string tokens too: `E'...'` escape
//! strings, `$tag$...$tag$` dollar quoting and `U&'...' [UESCAPE 'c']`
//! Unicode-escape strings. They are fully validated here (22025, 22021 or
//! 42601, as scan.l/parser.c report them); `decodeQuoted` cannot fail later.
//!
//! `Lexer` is the frozen byte-level lexer of the alpha grammar. Only the
//! `legacy_alpha` recognizer (alpha.sig) uses it; it must never grow.
const types = @import("types.sig");
const Error = types.Error;

/// How a string token's raw span decodes.
/// `hex_bits` is X'...' (bit_in reads an x before the digits) and
/// `bin_bits` B'...': standard quoting after a one-letter prefix.
/// `backslash`: a plain '...' read with standard_conforming_strings off
/// (backslash escapes, as E'...' without the prefix letter).
pub const QuoteForm = enum(u8) { standard, escape, dollar, unicode, hex_bits, bin_bits, backslash };

pub const Quoted = struct {
    /// First raw byte after the opening quote.
    start: usize,
    /// Raw byte index of the closing quote.
    end: usize,
    /// Decoded length after collapsing the doubled quote.
    len: usize,
    /// `''` doubling, E'' backslash escapes, verbatim dollar quoting or U&''.
    form: QuoteForm = .standard,
    /// The U&'' escape character (UESCAPE); backslash by default.
    escape: u8 = '\\',
};

pub const Kind = enum { end, word, quoted_word, string, integer, decimal, parameter, symbol };

/// PostgreSQL NAMEDATALEN - 1: the longest identifier the lexer keeps.
pub const identifier_bytes: usize = 63;

/// Words the parser recognizes, classified once per token (quoted words are
/// never keywords).
pub const Keyword = enum {
    none,
    rollup, over, partition, current, preceding, following, unbounded, range, groups,
    exclude, others, ties,
    abort,
    all,
    @"and",
    as,
    asc,
    at,
    begin,
    between,
    bigint,
    @"bool",
    boolean,
    by,
    case,
    cast,
    coalesce,
    commit,
    committed,
    create,
    date,
    decimal,
    default,
    delete,
    desc,
    double,
    drop,
    @"else",
    end,
    @"false",
    first,
    float,
    float4,
    float8,
    @"for",
    from,
    ilike,
    in,
    insert,
    int,
    int2,
    int4,
    int8,
    integer,
    interval,
    into,
    is,
    isolation,
    json,
    jsonb,
    key,
    last,
    level,
    like,
    limit,
    local,
    locked,
    name,
    not,
    nowait,
    @"null",
    nullif,
    nulls,
    numeric,
    oid,
    @"or",
    order,
    precision,
    primary,
    read,
    real,
    release,
    repeatable,
    reset,
    rollback,
    savepoint,
    select,
    serializable,
    session,
    set,
    share,
    show,
    skip,
    smallint,
    start,
    table,
    text,
    then,
    time,
    timestamp,
    timestamptz,
    to,
    transaction,
    @"true",
    uncommitted,
    unknown,
    update,
    values,
    when,
    where,
    with,
    without,
    work,
    zone,
    // Query clauses (design §4.9).
    group,
    having,
    distinct,
    on,
    join,
    inner,
    left,
    right,
    full,
    outer,
    cross,
    using,
    natural,
    recursive,
    @"union",
    intersect,
    except,
    offset,
    fetch,
    next,
    row,
    rows,
    only,
    exists,
    filter,
    window,
    lateral,
    // DML, defaults, identity and sequences (design §5.10-§5.13).
    returning,
    conflict,
    do,
    nothing,
    constraint,
    sequence,
    increment,
    minvalue,
    maxvalue,
    cycle,
    cache,
    generated,
    always,
    identity,
    overriding,
    system,
    stored,
    no,
    user,
    value,
    regclass,
    regproc,
    regnamespace,
    regtype,
    greatest,
    least,
    any,
    some,
    symmetric,
    asymmetric,
    // Character types (B11 types lane).
    varchar,
    character,
    char,
    varying,
    bpchar,
    uuid,
    bytea,
    timetz,
    bit,
    varbit,
    money,
    // Advanced types (B11 advanced types lane).
    pg_lsn,
    xid8,
    int4range,
    int8range,
    numrange,
    daterange,
    tsrange,
    tstzrange,
    inet,
    cidr,
    macaddr,
    point,
    box,
    xml,
    // SQL/JSON path type (B11 json-agg lane).
    jsonpath,
    tsvector,
    tsquery,
    // B11 wave-4 types-ext.
    void,
    macaddr8,
    lseg,
    line,
    path,
    polygon,
    circle,
    int4multirange,
    int8multirange,
    nummultirange,
    datemultirange,
    tsmultirange,
    tstzmultirange,
    // NATIONAL CHARACTER [VARYING] / NCHAR [VARYING] (F421, wave 5).
    national,
    nchar,
    // B11 wave 6 (routines lane).
    refcursor,
    regprocedure,
    // RamSQL 0.5.0 roles.
    regrole,
};

/// Words that cannot be unquoted identifiers.
pub fn reserved(keyword: Keyword) bool {
    return switch (keyword) {
        .create, .drop, .insert, .select, .update, .delete, .table, .into, .values, .from, .where, .@"and", .@"or", .set, .order, .by, .asc, .desc, .limit, .is, .not, .@"null", .@"true", .@"false", .primary, .case, .when, .then, .@"else", .end, .cast, .as, .in, .between, .like, .ilike, .@"for" => true,
        // PostgreSQL reserved and type_func_name keywords used by queries.
        .group, .having, .distinct, .on, .join, .inner, .left, .right, .full, .outer, .cross, .using, .natural, .@"union", .intersect, .except, .offset, .fetch, .only, .with, .all, .window, .lateral => true,
        .returning, .do, .constraint, .default, .any, .some, .symmetric, .asymmetric => true,
        else => false,
    };
}

pub fn keywordOf(comptime text: []const u8) Keyword {
    comptime {
        var name: [text.len]u8 = undefined;
        for (text, 0..) |byte, index| name[index] = types.lower(byte);
        const final = name;
        return @field(Keyword, &final);
    }
}

pub fn classify(word: []const u8) Keyword {
    if (word.len < 2 or word.len > 14) return .none;
    var name: [14]u8 = undefined;
    for (word, 0..) |byte, index| name[index] = types.lower(byte);
    // Only keywords of the word's length are compared (bucketed at comptime).
    switch (word.len) {
        inline 2...14 => |length| {
            @setEvalBranchQuota(20000);
            const wanted = name[0..length];
            inline for (@typeInfo(Keyword).@"enum".field_names) |field| {
                if (comptime field.len == length) {
                    if (types.same(field, wanted)) return @field(Keyword, field);
                }
            }
        },
        else => {},
    }
    return .none;
}

pub const Symbol = enum {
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
    ne,
    lt,
    le,
    gt,
    ge,
    concat,
    cast,
    arrow,
    arrow_text,
    path,
    path_text,
    contains,
    contained,
    question,
    // Bitwise integer operators (B11): & | # << >> and prefix ~.
    ampersand,
    pipe,
    hash,
    shift_left,
    shift_right,
    tilde,
    // Arrays and ranges (B11 advanced types): [ ] : and &&.
    lbracket,
    rbracket,
    colon,
    overlap,
    // Ranges: &< &> -|-.
    over_left,
    over_right,
    adjacent,
    // Networks: <<= and >>=.
    within_eq,
    contains_eq,
    // Geometric <-> and ~=.
    distance,
    same,
    // Geometric <^ >^ <<| |>> &<| |&> ?# ?- ?-| ?|| ## @-@ (geo_ops.sig).
    below,
    above,
    strict_below,
    strict_above,
    over_below,
    over_above,
    intersects,
    horizontal,
    perpendicular,
    parallel,
    closest,
    length,
    // JSONB ?| ?& #- and SQL/JSON path @? @@ (B11 json-agg lane).
    question_pipe,
    question_amp,
    hash_minus,
    at_question,
    at_at,
    // Regular expressions (B11 text): ~* !~ !~* (~ is `tilde`).
    regex_icase,
    not_regex,
    not_regex_icase,
    // record_image operators *= *<> *< *<= *> *>= (B11 wave 6, records lane).
    star_eq,
    star_ne,
    star_lt,
    star_le,
    star_gt,
    star_ge,
    // tsquery's prefix !! (tsquery_not; jsontext lane).
    bang_bang,
    /// `^` exponentiation (PostgreSQL only; query lane).
    caret,
    // Numeric operators (types lane): prefix @ (abs), |/ (square root)
    // and ||/ (cube root); binary ^ is query's caret above.
    at_sign,
    root,
    cube_root,
    // ~~ !~~ ~~* !~~* (LIKE / ILIKE as operators) and the text_pattern_ops
    // operators ~<~ ~<=~ ~>=~ ~>~ (types lane).
    like_op,
    not_like_op,
    ilike_op,
    not_ilike_op,
    pattern_lt,
    pattern_le,
    pattern_ge,
    pattern_gt,
    /// Any other PostgreSQL operator (scan.l's Op): the token's span is
    /// its name (round 2, routines lane: CREATE OPERATOR).
    user_op,
};

/// scan.l's op_chars.
pub inline fn operatorChar(byte: u8) bool {
    return switch (byte) {
        '~', '!', '@', '#', '^', '&', '|', '`', '?', '+', '-', '*', '/', '%', '<', '>', '=' => true,
        else => false,
    };
}

/// The length of the operator scan.l reads at `start` ({operator}): the
/// run of op_chars up to a comment start, without trailing + / - unless
/// the name holds a character SQL operators never use.
pub fn operatorLength(source: []const u8, start: usize) usize {
    var end = start;
    while (end < source.len and operatorChar(source[end])) : (end += 1) {
        if (end + 1 < source.len and ((source[end] == '/' and source[end + 1] == '*') or (source[end] == '-' and source[end + 1] == '-'))) break;
    }
    var length = end - start;
    if (length > 1 and (source[start + length - 1] == '+' or source[start + length - 1] == '-')) {
        const special = for (source[start .. start + length - 1]) |byte| {
            switch (byte) {
                '~', '!', '@', '#', '^', '&', '|', '`', '?', '%' => break true,
                else => {},
            }
        } else false;
        if (!special) {
            length -= 1;
            while (length > 1 and (source[start + length - 1] == '+' or source[start + length - 1] == '-')) length -= 1;
        }
    }
    return length;
}

fn sameBytes(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// The operators this tokenizer names (several characters long).
const named_operators = [_]struct { []const u8, Symbol }{
    .{ "*=", .star_eq },        .{ "*<>", .star_ne },        .{ "*<", .star_lt },       .{ "*<=", .star_le },
    .{ "*>", .star_gt },        .{ "*>=", .star_ge },        .{ "?|", .question_pipe }, .{ "?||", .parallel },
    .{ "?-", .horizontal },     .{ "?-|", .perpendicular },  .{ "?#", .intersects },    .{ "?&", .question_amp },
    .{ "->", .arrow },          .{ "->>", .arrow_text },     .{ "-|-", .adjacent },     .{ "<->", .distance },
    .{ "<=", .le },             .{ "<>", .ne },              .{ "<@", .contained },     .{ "<<", .shift_left },
    .{ "<<=", .within_eq },     .{ "<<|", .strict_below },   .{ "<^", .below },         .{ ">=", .ge },
    .{ ">^", .above },          .{ ">>", .shift_right },     .{ ">>=", .contains_eq },  .{ "!=", .ne },
    .{ "!~", .not_regex },      .{ "!~*", .not_regex_icase }, .{ "||", .concat },       .{ "|>>", .strict_above },
    .{ "|&>", .over_above },    .{ "&&", .overlap },         .{ "&<", .over_left },     .{ "&<|", .over_below },
    .{ "&>", .over_right },     .{ "~=", .same },            .{ "~*", .regex_icase },   .{ "#>", .path },
    .{ "#>>", .path_text },     .{ "#-", .hash_minus },      .{ "##", .closest },       .{ "@>", .contains },
    .{ "@-@", .length },        .{ "@?", .at_question },     .{ "@@", .at_at },
    // Other lanes' operators (merge of round 2): jsontext's !!, types'
    // |/ ||/, the ~~ family and text_pattern_ops.
    .{ "!!", .bang_bang },      .{ "|/", .root },            .{ "||/", .cube_root },
    .{ "~~", .like_op },        .{ "!~~", .not_like_op },    .{ "~~*", .ilike_op },     .{ "!~~*", .not_ilike_op },
    .{ "~<~", .pattern_lt },    .{ "~<=~", .pattern_le },    .{ "~>=~", .pattern_ge },  .{ "~>~", .pattern_gt },
};


pub const Token = struct {
    kind: Kind = .end,
    symbol: Symbol = .none,
    keyword: Keyword = .none,
    /// Raw span; for quoted forms it excludes the quotes.
    start: usize = 0,
    end: usize = 0,
    /// Decoded length (quoted forms) or raw length.
    len: usize = 0,
    /// Integer literal magnitude or parameter number.
    integer: u64 = 0,
    /// String decoding form and U&'' escape character.
    form: QuoteForm = .standard,
    escape: u8 = '\\',
    /// Delimiter bytes before `start` and after `end` (quoted forms only):
    /// `'x'` is 1/1, `E'x'` 2/1, `$q$x$q$` 3/3, `U&'x' UESCAPE '!'` 3/13.
    prefix: usize = 0,
    suffix: usize = 0,
    /// An identifier longer than NAMEDATALEN - 1 bytes was clipped.
    truncated: bool = false,

    pub fn dialectQuotedIdentifier(self: Token, source: []const u8) bool {
        return self.kind == .quoted_word and self.start > 0 and identifierQuote(source[self.start - 1]) != '"';
    }

    pub fn raw(self: Token, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }

    pub fn quoted(self: Token) Quoted {
        return .{ .start = self.start, .end = self.end, .len = self.len, .form = self.form, .escape = self.escape };
    }

    /// The whole token as written, including its delimiters.
    pub fn whole(self: Token, source: []const u8) []const u8 {
        return source[self.start - self.prefix .. self.end + self.suffix];
    }

    pub fn isWord(self: Token, comptime expected: []const u8) bool {
        return self.keyword == comptime keywordOf(expected);
    }
};

/// SQL whitespace (scan.l's `space`).
pub fn isSpace(byte: u8) bool {
    return space(byte);
}

fn space(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n' or byte == 0x0b or byte == 0x0c;
}

fn lineBreak(byte: u8) bool {
    return byte == '\r' or byte == '\n';
}

fn lineCommentEnd(source: []const u8, first: usize) usize {
    var at = first;
    while (at < source.len and !lineBreak(source[at])) at += 1;
    return at;
}

/// Why scanning a token failed (B11 wave 6, messages lane: scan.l's
/// "unterminated ..." errors; `token` is any other bad token).
/// numeric_junk .. invalid_binary are scan.l's integer_junk / numeric_junk /
/// real_junk / realfail, param_junk and hexfail / octfail / binfail; they
/// end at `failure_end`.
pub const ScanFailure = enum(u8) { none, token, unterminated_string, unterminated_identifier, unterminated_dollar, unterminated_comment, numeric_junk, parameter_junk, parameter_large, invalid_hexadecimal, invalid_octal, invalid_binary,
    // Unicode escapes (scan.l / parser.c str_udeescape): failure_start is
    // where PostgreSQL places the error; `_near` ones quote failure_start
    // .. failure_end ("at or near").
    unicode_escape, unicode_escape_e, surrogate_pair, surrogate_pair_near, escape_value, escape_value_near, uescape_literal, uescape_character,
    // U&'...' with standard_conforming_strings off (0A000).
    unsafe_unicode };

/// Where a Unicode escape failed inside a literal body (offsets in it).
pub const EscapeFailure = struct {
    kind: ScanFailure = .none,
    at: usize = 0,
    end: usize = 0,
};

pub const Tokenizer = struct {
    source: []const u8,
    position: usize = 0,
    /// Decoded string literals beyond this raise TextCapacity.
    text_limit: usize,
    dialect: types.Dialect = .postgres,
    /// Start of the token being scanned, and why the last scan failed with
    /// a syntax error (messages lane).
    token_start: usize = 0,
    failure: ScanFailure = .none,
    /// Where a junk or fail token's text ends (numeric_junk ...).
    failure_end: usize = 0,
    /// Where a Unicode escape failure is reported (not the token start).
    failure_start: ?usize = null,
    /// standard_conforming_strings (PostgreSQL dialect): off reads '...'
    /// with backslash escapes and refuses U&'...'.
    standard_strings: bool = true,

    fn skip(self: *Tokenizer) Error!void {
        const source = self.source;
        while (self.position < source.len) {
            const byte = source[self.position];
            if (space(byte)) {
                self.position += 1;
            } else if (byte == '-' and self.position + 1 < source.len and source[self.position + 1] == '-') {
                if (self.dialect == .postgres) {
                    self.position = lineCommentEnd(source, self.position + 2);
                } else {
                    self.position += 2;
                    while (self.position < source.len and source[self.position] != '\n') self.position += 1;
                }
            } else if (byte == '/' and self.position + 1 < source.len and source[self.position + 1] == '*') {
                // PostgreSQL block comments nest.
                self.token_start = self.position;
                self.position += 2;
                var depth: usize = 1;
                while (depth != 0) {
                    if (self.position + 1 >= source.len) return error.Syntax;
                    if (source[self.position] == '/' and source[self.position + 1] == '*') {
                        depth += 1;
                        self.position += 2;
                    } else if (source[self.position] == '*' and source[self.position + 1] == '/') {
                        depth -= 1;
                        self.position += 2;
                    } else self.position += 1;
                }
            } else break;
        }
    }

    fn quotedForm(self: *Tokenizer, quote: u8, limit: usize, overflow: Error) Error!Token {
        const start = self.position;
        var len: usize = 0;
        while (self.position < self.source.len) {
            const byte = self.source[self.position];
            self.position += 1;
            if (byte == 0 and quote != '\'') return error.Syntax;
            if (byte == quote) {
                if (self.position == self.source.len or self.source[self.position] != quote)
                    return .{ .start = start, .end = self.position - 1, .len = len };
                self.position += 1;
            }
            if (len == limit) return overflow;
            len += 1;
        }
        return error.Syntax;
    }

    /// Digits in `base` with single underscores between them (PostgreSQL 16
    /// scan.l decinteger / hexinteger: `_` must be followed by a digit).
    /// Returns the digit count; `magnitude` accumulates with overflow.
    fn digitRun(self: *Tokenizer, base: u64, leading_underscore: bool, magnitude: *u64, overflow: *bool) usize {
        const source = self.source;
        var count: usize = 0;
        while (self.position < source.len) {
            var at = self.position;
            if (source[at] == '_' and self.dialect == .postgres and (count != 0 or leading_underscore)) at += 1;
            if (at >= source.len) break;
            const value: u64 = hexValue(source[at]) orelse break;
            if (value >= base) break;
            if (magnitude.* > (18446744073709551615 - value) / base) overflow.* = true else magnitude.* = magnitude.* * base + value;
            self.position = at + 1;
            count += 1;
        }
        return count;
    }

    /// A junk or fail token of scan.l: its text ends at `end`.
    fn junk(self: *Tokenizer, failure: ScanFailure, end: usize) Error {
        self.failure = failure;
        self.failure_end = end;
        return error.Syntax;
    }

    fn number(self: *Tokenizer) Error!Token {
        const source = self.source;
        const start = self.position;
        var token: Token = .{ .kind = .integer, .start = start };
        var magnitude: u64 = 0;
        var overflow = false;
        var ignored: u64 = 0;
        var ignored_overflow = false;
        const marker: u8 = if (start + 1 < source.len and source[start] == '0') source[start + 1] | 0x20 else 0;
        if (self.dialect == .postgres and (marker == 'x' or marker == 'o' or marker == 'b')) {
            // 0x / 0o / 0b integers (PostgreSQL 16); `0x` alone is hexfail.
            self.position = start + 2;
            if (self.digitRun(if (marker == 'x') 16 else if (marker == 'o') 8 else 2, true, &magnitude, &overflow) == 0) {
                // integer_junk ("0" and an identifier) when it is longer
                // than hexfail / octfail / binfail (0x, 0x_).
                const fail_end = if (start + 2 < source.len and source[start + 2] == '_') start + 3 else start + 2;
                if (identifierEnd(source, start + 1) > fail_end) return self.junk(.numeric_junk, identifierEnd(source, start + 1));
                return self.junk(switch (marker) {
                    'x' => .invalid_hexadecimal,
                    'o' => .invalid_octal,
                    else => .invalid_binary,
                }, fail_end);
            }
        } else {
            _ = self.digitRun(10, false, &magnitude, &overflow);
            if (self.position < source.len and source[self.position] == '.') {
                token.kind = .decimal;
                self.position += 1;
                _ = self.digitRun(10, false, &ignored, &ignored_overflow);
            }
            if (self.position == start + 1 and token.kind == .decimal) return error.Syntax;
            if (self.position < source.len and (source[self.position] == 'e' or source[self.position] == 'E')) {
                const mark = self.position;
                self.position += 1;
                if (self.position < source.len and (source[self.position] == '+' or source[self.position] == '-')) self.position += 1;
                if (self.position < source.len and types.digit(source[self.position])) {
                    token.kind = .decimal;
                    _ = self.digitRun(10, false, &ignored, &ignored_overflow);
                } else if (self.position > mark + 1 and self.dialect == .postgres) {
                    // realfail: an exponent sign without digits.
                    return self.junk(.numeric_junk, self.position);
                } else self.position = mark;
            }
        }
        // Trailing junk after a numeric literal (an identifier start) is a
        // syntax error.
        if (self.position < source.len and (types.letter(source[self.position]) or (self.dialect == .postgres and source[self.position] >= 0x80))) {
            if (self.dialect == .postgres) return self.junk(.numeric_junk, identifierEnd(source, self.position));
            return error.Syntax;
        }
        if (token.kind == .integer and overflow) token.kind = .decimal;
        token.integer = magnitude;
        token.end = self.position;
        token.len = token.end - start;
        return token;
    }

    fn sized(self: *const Tokenizer, len: usize) Error!usize {
        if (len > self.text_limit) return error.TextCapacity;
        return len;
    }

    /// `E'...'`: `\'` and `''` quote; the escapes are validated now.
    fn escapeString(self: *Tokenizer) Error!Token {
        const source = self.source;
        const start = self.position + 2;
        var at = try escapedQuoteEnd(source, start);
        // A newline-separated continuation stays an escape string.
        while (PostgresStatements.continuedQuote(source, at + 1)) |open| at = try escapedQuoteEnd(source, open + 1);
        var fail: EscapeFailure = .{};
        const decoded = decodeEscapeFailure(source[start..at], null, &fail) catch |err| return self.escapeFailure(err, start, &fail);
        const len = try self.sized(decoded);
        self.position = at + 1;
        return .{ .kind = .string, .form = .escape, .start = start, .end = at, .len = len, .prefix = 2, .suffix = 1 };
    }

    /// '...' with standard_conforming_strings off: E'...' rules, one-byte
    /// prefix.
    fn backslashString(self: *Tokenizer) Error!Token {
        const source = self.source;
        const start = self.position + 1;
        var at = try escapedQuoteEnd(source, start);
        while (PostgresStatements.continuedQuote(source, at + 1)) |open| at = try escapedQuoteEnd(source, open + 1);
        var fail: EscapeFailure = .{};
        const decoded = decodeEscapeFailure(source[start..at], null, &fail) catch |err| return self.escapeFailure(err, start, &fail);
        const len = try self.sized(decoded);
        self.position = at + 1;
        return .{ .kind = .string, .form = .backslash, .start = start, .end = at, .len = len, .prefix = 1, .suffix = 1 };
    }

    /// `$tag$...$tag$` (dollar quoting): verbatim content. A `$` that does
    /// not open a delimiter is not a token (PostgreSQL's dolqfailed).
    fn dollarString(self: *Tokenizer) Error!Token {
        const source = self.source;
        const open = self.position;
        var at = open + 1;
        if (at < source.len and dollarStart(source[at])) {
            at += 1;
            while (at < source.len and (dollarStart(source[at]) or types.digit(source[at]))) at += 1;
        }
        if (at >= source.len or source[at] != '$') return error.Syntax;
        const delimiter = source[open .. at + 1];
        const start = at + 1;
        var scan = start;
        while (scan + delimiter.len <= source.len) : (scan += 1) {
            if (source[scan] == '$' and types.same(source[scan..][0..delimiter.len], delimiter)) {
                const len = try self.sized(scan - start);
                self.position = scan + delimiter.len;
                return .{ .kind = .string, .form = .dollar, .start = start, .end = scan, .len = len, .prefix = delimiter.len, .suffix = delimiter.len };
            }
        }
        // No closing delimiter: scan.l's "unterminated dollar-quoted string"
        // (classifyFailure reads the scan having reached the end; RB-35).
        self.position = source.len;
        return error.Syntax;
    }

    /// `U&'...'` with an optional `UESCAPE 'c'` clause (parser.c).
    fn unicodeString(self: *Tokenizer) Error!Token {
        self.position += 3;
        var token = try self.quotedForm('\'', self.source.len, error.TextCapacity);
        token.kind = .string;
        token.form = .unicode;
        token.prefix = 3;
        token.suffix = 1;
        const clause = try self.uescapeClause();
        if (clause != 0) token.suffix = self.position - token.end;
        const escape: u8 = if (clause == 0) '\\' else clause;
        token.escape = escape;
        var fail: EscapeFailure = .{};
        const decoded = decodeUnicodeFailure(self.source[token.start..token.end], escape, '\'', null, &fail) catch |err| return self.escapeFailure(err, token.start, &fail);
        token.len = try self.sized(decoded);
        return token;
    }

    /// `U&"..."` with an optional `UESCAPE 'c'` clause: a quoted identifier
    /// whose escapes decode like U&'' (parser.c str_udeescape).
    fn unicodeIdentifier(self: *Tokenizer) Error!Token {
        self.position += 3;
        var token = try self.quotedForm('"', self.source.len, error.NameCapacity);
        token.kind = .quoted_word;
        token.form = .unicode;
        token.prefix = 3;
        token.suffix = 1;
        const clause = try self.uescapeClause();
        if (clause != 0) token.suffix = self.position - token.end;
        token.escape = if (clause == 0) '\\' else clause;
        token.len = try decodeUnicodeQuoted(self.source[token.start..token.end], token.escape, '"', null);
        if (token.len == 0) return error.Syntax;
        // Longer decoded names are not clipped (their spans are raw escapes).
        if (token.len > identifier_bytes) return error.NameCapacity;
        return token;
    }

    fn uescapeRefusal(self: *Tokenizer, kind: ScanFailure, start: usize, end: usize) Error {
        self.failure = kind;
        self.failure_start = start;
        self.failure_end = end;
        return error.Syntax;
    }

    /// A Unicode escape's failure at `base` + its offsets in the body.
    fn escapeFailure(self: *Tokenizer, err: Error, base: usize, fail: *const EscapeFailure) Error {
        if (fail.kind == .none) return err;
        self.failure = fail.kind;
        self.failure_start = base + fail.at;
        self.failure_end = base + fail.end;
        return err;
    }

    /// The `UESCAPE 'c'` after a U&'' / U&"" body, or 0 (position restored).
    fn uescapeClause(self: *Tokenizer) Error!u8 {
        const after = self.position;
        try self.skip();
        const word_start = self.position;
        while (self.position < self.source.len and (types.letter(self.source[self.position]) or types.digit(self.source[self.position]) or self.source[self.position] == '$')) self.position += 1;
        if (!types.keyword(self.source[word_start..self.position], "uescape")) {
            self.position = after;
            return 0;
        }
        try self.skip();
        // UESCAPE takes a plain string constant (never another U&'').
        const lead = if (self.position < self.source.len) self.source[self.position] else 0;
        const literal_start = self.position;
        if ((lead == 'u' or lead == 'U') and self.position + 1 < self.source.len and self.source[self.position + 1] == '&') return self.uescapeRefusal(.uescape_literal, literal_start, literal_start + 2);
        if (lead != '\'') {
            // Not a string constant: the next token is quoted.
            var end = literal_start + 1;
            while (end < self.source.len and !isSpace(self.source[end]) and self.source[end] != ';') end += 1;
            return self.uescapeRefusal(.uescape_literal, literal_start, @min(end, self.source.len));
        }
        const literal = try self.next();
        if (literal.kind != .string or (literal.form != .standard and literal.form != .backslash)) return self.uescapeRefusal(.uescape_literal, literal_start, literal.end + literal.suffix);
        var byte: [1]u8 = undefined;
        if (literal.len != 1) return self.uescapeRefusal(.uescape_character, literal_start, literal.end + literal.suffix);
        decodeQuoted(self.source, literal.quoted(), &byte);
        if (!uescapeCharacter(byte[0])) return self.uescapeRefusal(.uescape_character, literal_start, literal.end + literal.suffix);
        return byte[0];
    }

    /// PostgreSQL truncates identifiers to NAMEDATALEN - 1 bytes at a
    /// character boundary (scan.l truncate_identifier). The span shrinks to
    /// the kept bytes; `suffix` still reaches the end of the token as written.
    fn truncateIdentifier(self: *Tokenizer, token: *Token, quote: u8) void {
        if (self.dialect != .postgres or token.len <= identifier_bytes) return;
        const written_end = token.end + token.suffix;
        var at = token.start;
        var len: usize = 0;
        while (at < token.end) {
            const lead = self.source[at];
            const width: usize = if (lead < 0xc0) 1 else if (lead < 0xe0) 2 else if (lead < 0xf0) 3 else 4;
            if (len + width > identifier_bytes) break;
            at += if (quote != 0 and lead == quote) 2 else width;
            len += width;
        }
        token.end = at;
        token.len = len;
        token.suffix = written_end - at;
        token.truncated = true;
    }

    pub fn next(self: *Tokenizer) Error!Token {
        return self.scanToken() catch |err| {
            if (err == error.Syntax and self.failure == .none) self.failure = self.classifyFailure();
            return err;
        };
    }

    /// scan.l's message for the token that failed at `token_start`.
    fn classifyFailure(self: *const Tokenizer) ScanFailure {
        const source = self.source;
        const start = self.token_start;
        if (start >= source.len) return .token;
        const at_end = self.position >= source.len;
        const byte = source[start];
        if (byte == '/' and start + 1 < source.len and source[start + 1] == '*') return .unterminated_comment;
        if (byte == '\'' or ((byte == 'e' or byte == 'E') and start + 1 < source.len and source[start + 1] == '\'') or
            ((byte == 'u' or byte == 'U') and start + 2 < source.len and source[start + 1] == '&' and source[start + 2] == '\''))
            return if (at_end) .unterminated_string else .token;
        if (byte == '"') return if (at_end) .unterminated_identifier else .token;
        if (byte == '$' and start + 1 < source.len and !types.digit(source[start + 1]) and at_end) return .unterminated_dollar;
        return .token;
    }

    fn scanToken(self: *Tokenizer) Error!Token {
        try self.skip();
        const source = self.source;
        const start = self.position;
        self.token_start = start;
        if (start == source.len) return .{ .kind = .end, .start = start, .end = start };
        const byte = source[start];
        if ((byte == 'e' or byte == 'E') and start + 1 < source.len and source[start + 1] == '\'') return self.escapeString();
        if ((byte == 'u' or byte == 'U') and start + 2 < source.len and source[start + 1] == '&') {
            if (source[start + 2] == '\'' and !self.standard_strings and self.dialect == .postgres) {
                // scan.l: "unsafe use of string constant with Unicode escapes".
                self.failure = .unsafe_unicode;
                return error.UnsupportedStatement;
            }
            if (source[start + 2] == '\'') return self.unicodeString();
            if (source[start + 2] == '"' and self.dialect == .postgres) return self.unicodeIdentifier();
            if (source[start + 2] == '"') return error.Syntax;
        }
        if (byte == '$' and start + 1 < source.len and !types.digit(source[start + 1])) return self.dollarString();
        if (types.letter(byte)) {
            self.position += 1;
            while (self.position < source.len and (types.letter(source[self.position]) or types.digit(source[self.position]) or source[self.position] == '$')) self.position += 1;
            var token: Token = .{ .kind = .word, .keyword = classify(source[start..self.position]), .start = start, .end = self.position, .len = self.position - start };
            self.truncateIdentifier(&token, 0);
            return token;
        }
        if (types.digit(byte) or (byte == '.' and start + 1 < source.len and types.digit(source[start + 1]))) return self.number();
        if (byte == '\'' and !self.standard_strings and self.dialect == .postgres) return self.backslashString();
        if (byte == '\'') {
            self.position += 1;
            var token = try self.quotedForm('\'', self.text_limit, error.TextCapacity);
            // 'a'<newline>'b' is one literal (scan.l quotecontinue).
            if (self.dialect == .postgres) while (PostgresStatements.continuedQuote(source, self.position)) |open| {
                self.position = open + 1;
                const more = try self.quotedForm('\'', self.text_limit - token.len, error.TextCapacity);
                token.end = more.end;
                token.len += more.len;
            };
            token.kind = .string;
            token.prefix = 1;
            token.suffix = 1;
            return token;
        }
        if (byte == '"' or (byte == '`' and self.dialect == .mysql) or (byte == '[' and self.dialect == .tds)) {
            self.position += 1;
            const postgres = self.dialect == .postgres;
            var token = try self.quotedForm(identifierQuote(byte), if (postgres) source.len else 255, error.NameCapacity);
            if (token.len == 0) return error.Syntax;
            token.kind = .quoted_word;
            token.prefix = 1;
            token.suffix = 1;
            self.truncateIdentifier(&token, '"');
            return token;
        }
        if (byte == '$') {
            self.position += 1;
            var value: u64 = 0;
            var large = false;
            while (self.position < source.len and types.digit(source[self.position])) : (self.position += 1) {
                if (!large) value = value * 10 + (source[self.position] - '0');
                if (value > 2147483647) large = true;
            }
            if (self.position == start + 1) return error.Syntax;
            // scan.l: param_junk (digits then an identifier) before param;
            // a number past int32 is "parameter number too large".
            if (self.position < source.len and (types.letter(source[self.position]) or (self.dialect == .postgres and source[self.position] >= 0x80))) {
                if (self.dialect == .postgres) return self.junk(.parameter_junk, identifierEnd(source, self.position));
                return error.Syntax;
            }
            if (large and self.dialect == .postgres) return self.junk(.parameter_large, self.position);
            if (value == 0 or value > 65535) return error.Syntax;
            return .{ .kind = .parameter, .start = start, .end = self.position, .len = self.position - start, .integer = value };
        }
        // PostgreSQL reads the longest operator (scan.l): a name this
        // tokenizer does not know is a user operator. `=>` stays `=` `>`
        // (named arguments) and one character keeps its own symbol.
        if (self.dialect == .postgres and operatorChar(byte)) {
            const length = operatorLength(source, start);
            const text = source[start .. start + length];
            if (length > 1 and !sameBytes(text, "=>")) {
                const symbol: Symbol = for (named_operators) |entry| {
                    if (sameBytes(entry[0], text)) break entry[1];
                } else .user_op;
                self.position += length;
                return .{ .kind = .symbol, .symbol = symbol, .start = start, .end = self.position, .len = length };
            }
            if (byte == '!' or byte == '`') {
                self.position += 1;
                return .{ .kind = .symbol, .symbol = .user_op, .start = start, .end = self.position, .len = 1 };
            }
        }
        const following: u8 = if (start + 1 < source.len) source[start + 1] else 0;
        const third: u8 = if (start + 2 < source.len) source[start + 2] else 0;
        const fourth: u8 = if (start + 3 < source.len) source[start + 3] else 0;
        var width: usize = 1;
        const symbol: Symbol = switch (byte) {
            ',' => .comma,
            '(' => .lparen,
            ')' => .rparen,
            ';' => .semicolon,
            '.' => .dot,
            // *= *<> *< *<= *> *>= (records lane): PostgreSQL operators.
            '*' => if (self.dialect == .postgres and (following == '=' or following == '<' or following == '>')) blk: {
                width = 2;
                if (following == '=') break :blk Symbol.star_eq;
                if (following == '<' and third == '>') {
                    width = 3;
                    break :blk Symbol.star_ne;
                }
                if (third == '=') {
                    width = 3;
                    break :blk if (following == '<') Symbol.star_le else Symbol.star_ge;
                }
                break :blk if (following == '<') Symbol.star_lt else Symbol.star_gt;
            } else .star,
            '+' => .plus,
            '/' => .slash,
            '%' => .percent,
            '^' => if (self.dialect == .postgres and following != '@') .caret else return error.Syntax,
            '=' => .eq,
            '?' => if (following == '|') blk: {
                const parallel = third == '|' and self.dialect == .postgres;
                width = if (parallel) 3 else 2;
                break :blk if (parallel) Symbol.parallel else Symbol.question_pipe;
            } else if (following == '-' and self.dialect == .postgres) blk: {
                width = if (third == '|') 3 else 2;
                break :blk if (third == '|') Symbol.perpendicular else Symbol.horizontal;
            } else if (following == '#' and self.dialect == .postgres) blk: {
                width = 2;
                break :blk Symbol.intersects;
            } else if (following == '&') blk: {
                width = 2;
                break :blk Symbol.question_amp;
            } else .question,
            '-' => if (following == '>') blk: {
                width = if (third == '>') 3 else 2;
                break :blk if (third == '>') Symbol.arrow_text else Symbol.arrow;
            } else if (following == '|' and third == '-') blk: {
                width = 3;
                break :blk Symbol.adjacent;
            } else .minus,
            '<' => if (following == '-' and third == '>') blk: {
                width = 3;
                break :blk Symbol.distance;
            } else if (following == '=') blk: {
                width = 2;
                break :blk Symbol.le;
            } else if (following == '>') blk: {
                width = 2;
                break :blk Symbol.ne;
            } else if (following == '@') blk: {
                width = 2;
                break :blk Symbol.contained;
            } else if (following == '<') blk: {
                width = if (third == '=' or third == '|') 3 else 2;
                break :blk if (third == '=') Symbol.within_eq else if (third == '|') Symbol.strict_below else Symbol.shift_left;
            } else if (following == '^' and self.dialect == .postgres) blk: {
                width = 2;
                break :blk Symbol.below;
            } else .lt,
            '>' => if (following == '=') blk: {
                width = 2;
                break :blk Symbol.ge;
            } else if (following == '^' and self.dialect == .postgres) blk: {
                width = 2;
                break :blk Symbol.above;
            } else if (following == '>') blk: {
                width = if (third == '=') 3 else 2;
                break :blk if (third == '=') Symbol.contains_eq else Symbol.shift_right;
            } else .gt,
            '!' => if (following == '=') blk: {
                width = 2;
                break :blk Symbol.ne;
            } else if (following == '~' and third == '~' and self.dialect == .postgres) blk: {
                width = if (fourth == '*') 4 else 3;
                break :blk if (fourth == '*') Symbol.not_ilike_op else Symbol.not_like_op;
            } else if (following == '~') blk: {
                width = if (third == '*') 3 else 2;
                break :blk if (third == '*') Symbol.not_regex_icase else Symbol.not_regex;
            } else if (following == '!' and self.dialect == .postgres) blk: {
                width = 2;
                break :blk Symbol.bang_bang;
            } else return error.Syntax,
            '|' => if (following == '|' and third == '/' and self.dialect == .postgres) blk: {
                width = 3;
                break :blk Symbol.cube_root;
            } else if (following == '/' and self.dialect == .postgres) blk: {
                width = 2;
                break :blk Symbol.root;
            } else if (following == '|') blk: {
                width = 2;
                break :blk Symbol.concat;
            } else if (following == '>' and third == '>') blk: {
                width = 3;
                break :blk Symbol.strict_above;
            } else if (following == '&' and third == '>') blk: {
                width = 3;
                break :blk Symbol.over_above;
            } else .pipe,
            '&' => if (following == '&') blk: {
                width = 2;
                break :blk Symbol.overlap;
            } else if (following == '<') blk: {
                width = if (third == '|') 3 else 2;
                break :blk if (third == '|') Symbol.over_below else Symbol.over_left;
            } else if (following == '>') blk: {
                width = 2;
                break :blk Symbol.over_right;
            } else .ampersand,
            '[' => .lbracket,
            ']' => .rbracket,
            '~' => if (following == '=') blk: {
                width = 2;
                break :blk Symbol.same;
            } else if (following == '~' and self.dialect == .postgres) blk: {
                // ~~ ~~* (textlike / texticlike).
                width = if (third == '*') 3 else 2;
                break :blk if (third == '*') Symbol.ilike_op else Symbol.like_op;
            } else if ((following == '<' or following == '>') and self.dialect == .postgres and
                (third == '~' or (third == '=' and fourth == '~')))
            blk: {
                // ~<~ ~<=~ ~>=~ ~>~ (text_pattern_ops).
                width = if (third == '~') 3 else 4;
                break :blk if (following == '<')
                    (if (third == '~') Symbol.pattern_lt else Symbol.pattern_le)
                else
                    (if (third == '~') Symbol.pattern_gt else Symbol.pattern_ge);
            } else if (following == '*') blk: {
                width = 2;
                break :blk Symbol.regex_icase;
            } else .tilde,
            ':' => if (following == ':') blk: {
                width = 2;
                break :blk Symbol.cast;
            } else .colon,
            '#' => if (following == '>') blk: {
                width = if (third == '>') 3 else 2;
                break :blk if (third == '>') Symbol.path_text else Symbol.path;
            } else if (following == '-') blk: {
                width = 2;
                break :blk Symbol.hash_minus;
            } else if (following == '#') blk: {
                width = 2;
                break :blk Symbol.closest;
            } else .hash,
            '@' => if (following == '>') blk: {
                width = 2;
                break :blk Symbol.contains;
            } else if (following == '-' and third == '@') blk: {
                width = 3;
                break :blk Symbol.length;
            } else if (following == '?') blk: {
                width = 2;
                break :blk Symbol.at_question;
            } else if (following == '@') blk: {
                width = 2;
                break :blk Symbol.at_at;
            } else if (self.dialect == .postgres) .at_sign else return error.Syntax,
            else => return error.Syntax,
        };
        self.position += width;
        return .{ .kind = .symbol, .symbol = symbol, .start = start, .end = self.position, .len = width };
    }
};

/// The end of scan.l's {identifier} starting at `at` (ident_start then
/// ident_cont: letters, digits, `_`, `$` and non-ASCII bytes).
fn identifierEnd(source: []const u8, at: usize) usize {
    var end = at;
    while (end < source.len) : (end += 1) {
        const byte = source[end];
        const ok = types.letter(byte) or byte == '_' or byte >= 0x80 or (end > at and (types.digit(byte) or byte == '$'));
        if (!ok) break;
    }
    return end;
}

/// A numeric literal written with decimal digits, a point and an exponent
/// only (no 0x / 0o / 0b prefix, no underscores): float input reads it.
pub fn plainDecimal(raw: []const u8) bool {
    for (raw) |byte| switch (byte) {
        '_', 'x', 'X', 'o', 'O', 'b', 'B' => return false,
        else => {},
    };
    return true;
}

/// Compact a parsed definition into caller-owned storage. Token spelling,
/// quoting, and adjacency stay intact. A newline between separate string
/// tokens remains a newline for PostgreSQL's literal concatenation rule.
pub fn compactDefinition(source: []const u8, out: []u8) Error!usize {
    var lexer: Tokenizer = .{ .source = source, .text_limit = out.len };
    var previous: Token = .{};
    var previous_end: usize = 0;
    var length: usize = 0;
    while (true) {
        const token = try lexer.next();
        if (token.kind == .end) return length;
        const start = token.start - token.prefix;
        const end = token.end + token.suffix;
        if (length != 0 and previous_end < start) {
            if (length == out.len) return error.TextCapacity;
            var delimiter: u8 = ' ';
            if (previous.kind == .string and token.kind == .string) {
                for (source[previous_end..start]) |byte| if (lineBreak(byte)) {
                    delimiter = '\n';
                    break;
                };
            }
            out[length] = delimiter;
            length += 1;
        }
        const raw = source[start..end];
        if (raw.len > out.len - length) return error.TextCapacity;
        @memcpy(out[length..][0..raw.len], raw);
        length += raw.len;
        previous = token;
        previous_end = end;
    }
}

fn escapedQuoteEnd(source: []const u8, start: usize) Error!usize {
    var at = start;
    while (at < source.len) {
        if (source[at] == '\\') {
            at += 2;
        } else if (source[at] == '\'') {
            if (at + 1 == source.len or source[at + 1] != '\'') return at;
            at += 2;
        } else at += 1;
    }
    return error.Syntax;
}

/// Separate nonempty PostgreSQL raw statements without decoding or copying them.
/// The immutable source and current byte position are sufficient to resume a
/// batch after a command suspends. The parser validates each resulting span.
pub const PostgresStatements = struct {
    source: []const u8,
    position: usize = 0,
    standard_conforming_strings: bool = true,

    pub const Span = struct {
        start: usize,
        end: usize,

        pub fn slice(span: Span, source: []const u8) []const u8 {
            return source[span.start..span.end];
        }
    };

    const Head = enum { first, create, create_or, create_replace, routine, other };

    fn routineWord(value: []const u8) bool {
        return types.keyword(value, "function") or types.keyword(value, "procedure");
    }

    fn extendHead(current: Head, value: []const u8) Head {
        return switch (current) {
            .first => if (types.keyword(value, "create")) .create else .other,
            .create => if (types.keyword(value, "or")) .create_or else if (routineWord(value)) .routine else .other,
            .create_or => if (types.keyword(value, "replace")) .create_replace else .other,
            .create_replace => if (routineWord(value)) .routine else .other,
            .routine, .other => current,
        };
    }

    /// A newline through whitespace or -- comments continues a string in its
    /// original quoting mode. Block comments do not participate in that rule.
    fn continuedQuote(source: []const u8, after: usize) ?usize {
        var at = after;
        var newline = false;
        while (at < source.len) {
            const byte = source[at];
            if (space(byte)) {
                newline = newline or lineBreak(byte);
                at += 1;
            } else if (byte == '-' and at + 1 < source.len and source[at + 1] == '-') {
                at = lineCommentEnd(source, at + 2);
            } else break;
        }
        if (newline and at < source.len and source[at] == '\'') return at;
        return null;
    }

    fn skipQuote(tokens: *Tokenizer, quote: u8, escapes: bool) Error!void {
        while (true) {
            tokens.position += 1;
            if (escapes) {
                tokens.position = (try escapedQuoteEnd(tokens.source, tokens.position)) + 1;
            } else {
                _ = try tokens.quotedForm(quote, tokens.source.len, error.TextCapacity);
            }
            if (quote != '\'') return;
            tokens.position = continuedQuote(tokens.source, tokens.position) orelse return;
        }
    }

    pub fn next(self: *PostgresStatements) Error!?Span {
        const source = self.source;
        if (self.position > source.len) return error.Syntax;
        var tokens: Tokenizer = .{ .source = source, .text_limit = source.len, .position = self.position };
        var first: ?usize = null;
        var parentheses: usize = 0;
        var brackets: usize = 0;
        var atomic: usize = 0;
        var head: Head = .first;
        var begin_word = false;
        while (true) {
            try tokens.skip();
            const at = tokens.position;
            if (at == source.len) {
                if (parentheses != 0 or brackets != 0 or atomic != 0) return error.Syntax;
                self.position = at;
                return if (first) |start| .{ .start = start, .end = at } else null;
            }
            const byte = source[at];
            if (byte == ';' and parentheses == 0 and brackets == 0) {
                tokens.position += 1;
                if (atomic == 0) {
                    if (first) |start| {
                        self.position = tokens.position;
                        return .{ .start = start, .end = at };
                    }
                }
                head = .first;
                begin_word = false;
                continue;
            }
            if (first == null) first = at;
            const nested = parentheses != 0 or brackets != 0;
            if ((byte == 'e' or byte == 'E') and at + 1 < source.len and source[at + 1] == '\'') {
                tokens.position += 1;
                try skipQuote(&tokens, '\'', true);
            } else if (byte == '\'' or byte == '"') {
                try skipQuote(&tokens, byte, byte == '\'' and !self.standard_conforming_strings);
            } else if (byte == '$' and at + 1 < source.len and (source[at + 1] == '$' or dollarStart(source[at + 1]))) {
                _ = try tokens.dollarString();
            } else if (dollarStart(byte)) {
                tokens.position += 1;
                while (tokens.position < source.len) : (tokens.position += 1) {
                    const following = source[tokens.position];
                    if (!dollarStart(following) and !types.digit(following) and following != '$') break;
                }
                if (!nested) {
                    const word = source[at..tokens.position];
                    if (head == .routine and begin_word and types.keyword(word, "atomic")) {
                        atomic += 1;
                        head = .first;
                        begin_word = false;
                    } else if (atomic != 0 and head == .first and types.keyword(word, "end")) {
                        atomic -= 1;
                        head = .other;
                        begin_word = false;
                    } else {
                        head = extendHead(head, word);
                        begin_word = head == .routine and types.keyword(word, "begin");
                    }
                }
                continue;
            } else {
                switch (byte) {
                    0 => return error.Syntax,
                    '(' => parentheses += 1,
                    ')' => {
                        if (parentheses == 0) return error.Syntax;
                        parentheses -= 1;
                    },
                    '[' => brackets += 1,
                    ']' => {
                        if (brackets == 0) return error.Syntax;
                        brackets -= 1;
                    },
                    else => {},
                }
                tokens.position += 1;
            }
            if (!nested and head != .routine) head = .other;
            begin_word = false;
        }
    }
};

/// Frozen alpha-grammar byte lexer: whitespace and `--` comments separate
/// tokens; words are ASCII letters, digits and `_`; `''` escapes quotes.
pub const Lexer = struct {
    source: []const u8,
    position: usize = 0,

    pub fn space(self: *Lexer) void {
        while (self.position < self.source.len) {
            const byte = self.source[self.position];
            if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') {
                self.position += 1;
            } else if (byte == '-' and self.position + 1 < self.source.len and self.source[self.position + 1] == '-') {
                self.position += 2;
                while (self.position < self.source.len and self.source[self.position] != '\n') self.position += 1;
            } else break;
        }
    }

    pub fn take(self: *Lexer, byte: u8) bool {
        self.space();
        if (self.position == self.source.len or self.source[self.position] != byte) return false;
        self.position += 1;
        return true;
    }

    pub fn expect(self: *Lexer, byte: u8) Error!void {
        if (!self.take(byte)) return error.Syntax;
    }

    /// Returns the next word (possibly empty) and advances past it.
    pub fn word(self: *Lexer) []const u8 {
        self.space();
        const start = self.position;
        if (start == self.source.len or !types.letter(self.source[start])) return self.source[start..start];
        self.position += 1;
        while (self.position < self.source.len and (types.letter(self.source[self.position]) or types.digit(self.source[self.position]))) self.position += 1;
        return self.source[start..self.position];
    }

    pub fn takeWord(self: *Lexer, expected: []const u8) bool {
        const saved = self.position;
        if (types.keyword(self.word(), expected)) return true;
        self.position = saved;
        return false;
    }

    pub fn expectWord(self: *Lexer, expected: []const u8) Error!void {
        if (!self.takeWord(expected)) return error.Syntax;
    }

    pub fn unsigned(self: *Lexer, maximum: u64) Error!u64 {
        self.space();
        const start = self.position;
        var value: u64 = 0;
        while (self.position < self.source.len and types.digit(self.source[self.position])) : (self.position += 1) {
            const next: u64 = self.source[self.position] - '0';
            if (value > (maximum - next) / 10) return error.IntegerOverflow;
            value = value * 10 + next;
        }
        if (start == self.position) return error.Syntax;
        if (self.position < self.source.len and types.letter(self.source[self.position])) return error.Syntax;
        return value;
    }

    /// Scans a string literal whose opening quote was already consumed.
    /// Decoded bytes beyond `limit` raise TextCapacity at the first excess byte.
    pub fn quoted(self: *Lexer, limit: usize) Error!Quoted {
        const start = self.position;
        var len: usize = 0;
        while (self.position < self.source.len) {
            const byte = self.source[self.position];
            self.position += 1;
            if (byte == '\'') {
                if (self.position == self.source.len or self.source[self.position] != '\'')
                    return .{ .start = start, .end = self.position - 1, .len = len };
                self.position += 1;
            }
            if (len == limit) return error.TextCapacity;
            len += 1;
        }
        return error.Syntax;
    }

    pub fn finish(self: *Lexer) Error!void {
        _ = self.take(';');
        self.space();
        if (self.position != self.source.len) return error.Syntax;
    }
};

/// Copies a quoted literal's decoded bytes into `out` (len bytes). `quote`
/// is the doubled delimiter (`'` for strings, `"` for identifiers).
pub fn decodeQuotedWith(source: []const u8, quoted: Quoted, quote: u8, out: []u8) void {
    var index = quoted.start;
    var written: usize = 0;
    while (index < quoted.end) {
        if (quote == '\'' and source[index] == quote and (index + 1 >= quoted.end or source[index + 1] != quote)) {
            // A string continued on a following line (scan.l quotecontinue).
            index = (PostgresStatements.continuedQuote(source, index + 1) orelse quoted.end) + 1;
            continue;
        }
        out[written] = source[index];
        written += 1;
        index += if (source[index] == quote) 2 else 1;
    }
}

/// Decode an identifier without discarding its source delimiters.
pub fn decodeQuotedIdentifier(source: []const u8, quoted: Quoted, out: []u8) void {
    const quote = if (quoted.start > 0) identifierQuote(source[quoted.start - 1]) else '"';
    if (quote == '"') if (unicodeIdentifierEscape(source, quoted)) |escape| {
        _ = decodeUnicodeQuoted(source[quoted.start..quoted.end], escape, '"', out[0..quoted.len]) catch {};
        return;
    };
    decodeQuotedWith(source, quoted, quote, out);
}

/// A `U&"..."` identifier's escape character (backslash, or its UESCAPE
/// character), or null for an ordinary quoted identifier. Identifier spans
/// keep no form, so the written delimiters decide (the tokenizer validated
/// the token).
pub fn unicodeIdentifierEscape(source: []const u8, quoted: Quoted) ?u8 {
    if (quoted.form == .unicode) return quoted.escape;
    const start = quoted.start;
    if (start < 3 or source[start - 1] != '"' or source[start - 2] != '&' or (source[start - 3] | 0x20) != 'u') return null;
    if (start > 3 and (types.letter(source[start - 4]) or types.digit(source[start - 4]) or source[start - 4] == '$' or source[start - 4] >= 0x80)) return null;
    var tokens: Tokenizer = .{ .source = source, .position = start - 3, .text_limit = source.len };
    const token = tokens.next() catch return null;
    if (token.kind != .quoted_word or token.form != .unicode or token.start != start) return null;
    return token.escape;
}

fn identifierQuote(open: u8) u8 {
    return switch (open) { '`' => '`', '[' => ']', else => '"' };
}

/// Copies a string literal's decoded bytes (`quoted.len` of them) into
/// `out`, according to its form. The tokenizer validated the literal.
pub fn decodeQuoted(source: []const u8, quoted: Quoted, out: []u8) void {
    const raw = source[quoted.start..quoted.end];
    switch (quoted.form) {
        .standard, .bin_bits => decodeQuotedWith(source, quoted, '\'', out),
        .hex_bits => {
            out[0] = 'x';
            decodeQuotedWith(source, quoted, '\'', out[1..]);
        },
        .dollar => @memcpy(out[0..raw.len], raw),
        .escape, .backslash => _ = decodeEscape(raw, out[0..quoted.len]) catch {},

        .unicode => _ = decodeUnicode(raw, quoted.escape, out[0..quoted.len]) catch {},
    }
}

/// scan.l dolq_start: a letter, `_` or any non-ASCII byte.
fn dollarStart(byte: u8) bool {
    return types.letter(byte) or byte >= 0x80;
}

fn hexValue(byte: u8) ?u8 {
    if (byte >= '0' and byte <= '9') return byte - '0';
    if (byte >= 'a' and byte <= 'f') return byte - 'a' + 10;
    if (byte >= 'A' and byte <= 'F') return byte - 'A' + 10;
    return null;
}

/// parser.c check_uescapechar.
fn uescapeCharacter(byte: u8) bool {
    return hexValue(byte) == null and byte != '+' and byte != '\'' and byte != '"' and
        byte != ' ' and byte != '\t' and byte != '\n' and byte != '\r' and byte != 0x0b and byte != 0x0c;
}

/// Appends to an optional output, counting the decoded length either way
/// and checking that the decoded bytes form valid UTF-8.
const Sink = struct {
    out: ?[]u8,
    len: usize = 0,
    check: Utf8Check = .{},

    fn byte(self: *Sink, value: u8) void {
        if (self.out) |buffer| {
            if (self.len < buffer.len) buffer[self.len] = value;
        }
        self.len += 1;
        self.check.feed(value);
    }

    /// pg_unicode_to_server for a UTF-8 database; `code` is a valid scalar.
    fn scalar(self: *Sink, code: u32) void {
        if (code < 0x80) {
            self.byte(@intCast(code));
        } else if (code < 0x800) {
            self.byte(@intCast(0xc0 | (code >> 6)));
            self.byte(@intCast(0x80 | (code & 0x3f)));
        } else if (code < 0x10000) {
            self.byte(@intCast(0xe0 | (code >> 12)));
            self.byte(@intCast(0x80 | ((code >> 6) & 0x3f)));
            self.byte(@intCast(0x80 | (code & 0x3f)));
        } else {
            self.byte(@intCast(0xf0 | (code >> 18)));
            self.byte(@intCast(0x80 | ((code >> 12) & 0x3f)));
            self.byte(@intCast(0x80 | ((code >> 6) & 0x3f)));
            self.byte(@intCast(0x80 | (code & 0x3f)));
        }
    }
};

/// Streaming pg_utf8_islegal: NUL, overlong forms, surrogates and values
/// above U+10FFFF are invalid.
pub const Utf8Check = struct {
    need: u8 = 0,
    low: u8 = 0x80,
    high: u8 = 0xbf,
    valid: bool = true,

    pub fn feed(self: *Utf8Check, byte: u8) void {
        if (self.need != 0) {
            if (byte < self.low or byte > self.high) self.valid = false;
            self.need -= 1;
            self.low = 0x80;
            self.high = 0xbf;
            return;
        }
        switch (byte) {
            0 => self.valid = false,
            0x01...0x7f => {},
            0xc2...0xdf => self.need = 1,
            0xe0 => { self.need = 2; self.low = 0xa0; },
            0xe1...0xec, 0xee, 0xef => self.need = 2,
            0xed => { self.need = 2; self.high = 0x9f; },
            0xf0 => { self.need = 3; self.low = 0x90; },
            0xf1...0xf3 => self.need = 3,
            0xf4 => { self.need = 3; self.high = 0x8f; },
            else => self.valid = false,
        }
    }

    pub fn finish(self: *const Utf8Check) bool {
        return self.valid and self.need == 0;
    }
};

fn surrogateFirst(code: u32) bool {
    return code >= 0xd800 and code <= 0xdbff;
}

fn surrogateSecond(code: u32) bool {
    return code >= 0xdc00 and code <= 0xdfff;
}

fn validScalarValue(code: u32) bool {
    return code > 0 and code <= 0x10ffff;
}

fn hexDigits(raw: []const u8, at: usize, count: usize) ?u32 {
    if (at + count > raw.len) return null;
    var value: u32 = 0;
    for (raw[at..][0..count]) |byte| value = value * 16 + (hexValue(byte) orelse return null);
    return value;
}

/// E'' content (scan.l xe state): `''`, `\b \f \n \r \t \v`, octal `\ooo`,
/// hex `\xhh`, `\uXXXX`, `\UXXXXXXXX` and `\c`. A malformed Unicode escape
/// is 22025; an invalid code point or surrogate pair 42601; and when an
/// escape produced NUL or a high-bit byte the result must be valid UTF-8
/// (pg_verifymbstr, 22021). Returns the decoded length.
pub fn decodeEscape(raw: []const u8, out: ?[]u8) Error!usize {
    return decodeEscapeFailure(raw, out, null);
}

/// The xeu "token" at `at` for an "at or near" (an escape, else one
/// character, else the closing quote).
fn escapeNear(raw: []const u8, at: usize) usize {
    if (at >= raw.len) return at + 1;
    if (raw[at] == '\\' and at + 1 < raw.len) {
        const width: usize = if (raw[at + 1] == 'u') 4 else if (raw[at + 1] == 'U') 8 else 0;
        if (width != 0 and hexDigits(raw, at + 2, width) != null) return at + 2 + width;
    }
    const lead = raw[at];
    const len: usize = if (lead < 0xc0) 1 else if (lead < 0xe0) 2 else if (lead < 0xf0) 3 else 4;
    return @min(at + len, raw.len);
}

/// decodeEscape noting why and where a Unicode escape failed (scan.l xeu).
pub fn decodeEscapeFailure(raw: []const u8, out: ?[]u8, fail: ?*EscapeFailure) Error!usize {
    const Note = struct {
        fn at(target: ?*EscapeFailure, kind: ScanFailure, start: usize, end: usize, err: Error) Error {
            if (target) |f| f.* = .{ .kind = kind, .at = start, .end = end };
            return err;
        }
    };
    var sink: Sink = .{ .out = out };
    var non_ascii = false;
    var pair: u32 = 0;
    var at: usize = 0;
    while (at < raw.len) {
        const byte = raw[at];
        // A high surrogate must be followed directly by its low surrogate.
        if (pair != 0 and !(byte == '\\' and at + 1 < raw.len and (raw[at + 1] == 'u' or raw[at + 1] == 'U'))) return Note.at(fail, .surrogate_pair_near, at, escapeNear(raw, at), error.Syntax);
        if (byte == '\'') {
            if (at + 1 < raw.len and raw[at + 1] == '\'') {
                sink.byte('\'');
                at += 2;
            } else at = (PostgresStatements.continuedQuote(raw, at + 1) orelse raw.len) + 1;
            continue;
        }
        if (byte != '\\' or at + 1 >= raw.len) {
            sink.byte(byte);
            at += 1;
            continue;
        }
        const kind = raw[at + 1];
        switch (kind) {
            'b' => sink.byte(0x08),
            'f' => sink.byte(0x0c),
            'n' => sink.byte('\n'),
            'r' => sink.byte('\r'),
            't' => sink.byte('\t'),
            'v' => sink.byte(0x0b),
            '0'...'7' => {
                var value: u32 = 0;
                var count: usize = 0;
                while (count < 3 and at + 1 + count < raw.len and raw[at + 1 + count] >= '0' and raw[at + 1 + count] <= '7') : (count += 1) value = value * 8 + (raw[at + 1 + count] - '0');
                const decoded: u8 = @truncate(value);
                sink.byte(decoded);
                if (decoded == 0 or decoded >= 0x80) non_ascii = true;
                at += 1 + count;
                continue;
            },
            'x' => if (at + 2 < raw.len and hexValue(raw[at + 2]) != null) {
                var value: u8 = hexValue(raw[at + 2]).?;
                var count: usize = 1;
                if (at + 3 < raw.len) if (hexValue(raw[at + 3])) |digit| {
                    value = value * 16 + digit;
                    count = 2;
                };
                sink.byte(value);
                if (value == 0 or value >= 0x80) non_ascii = true;
                at += 2 + count;
                continue;
            } else sink.byte('x'),
            'u', 'U' => {
                const width: usize = if (kind == 'u') 4 else 8;
                const escape_at = at;
                const code = hexDigits(raw, at + 2, width) orelse return Note.at(fail, .unicode_escape_e, at, at, error.InvalidEscapeSequence);
                at += 2 + width;
                if (pair != 0) {
                    if (!surrogateSecond(code)) return Note.at(fail, .surrogate_pair_near, escape_at, at, error.Syntax);
                    sink.scalar(0x10000 + ((pair & 0x3ff) << 10) + (code & 0x3ff));
                    pair = 0;
                } else if (surrogateFirst(code)) {
                    pair = code;
                } else if (!validScalarValue(code)) {
                    return Note.at(fail, .escape_value_near, escape_at, at, error.Syntax);
                } else if (surrogateSecond(code)) {
                    return Note.at(fail, .surrogate_pair_near, escape_at, at, error.Syntax);
                } else sink.scalar(code);
                continue;
            },
            else => {
                sink.byte(kind);
                if (kind == 0 or kind >= 0x80) non_ascii = true;
            },
        }
        at += 2;
    }
    if (pair != 0) return Note.at(fail, .surrogate_pair_near, raw.len, raw.len + 1, error.Syntax);
    if (non_ascii and !sink.check.finish()) return error.CharacterNotInRepertoire;
    return sink.len;
}

/// The standard-string bytes of a U&'' body, collapsing `''` (`""` in
/// a U&"" identifier).
const Plain = struct {
    raw: []const u8,
    at: usize = 0,
    quote: u8 = '\'',

    fn done(self: *const Plain) bool {
        return self.at >= self.raw.len;
    }

    /// The decoded byte `ahead` positions on, without consuming it.
    fn peek(self: *const Plain, ahead: usize) ?u8 {
        var at = self.at;
        for (0..ahead) |_| {
            if (at >= self.raw.len) return null;
            at += if (self.raw[at] == self.quote) 2 else 1;
        }
        return if (at < self.raw.len) self.raw[at] else null;
    }

    fn skip(self: *Plain, count: usize) void {
        for (0..count) |_| {
            if (self.at >= self.raw.len) return;
            self.at += if (self.raw[self.at] == self.quote) 2 else 1;
        }
    }
};

/// U&'' content (parser.c str_udeescape): `cc` for the escape itself,
/// `cXXXX` and `c+XXXXXX`; every malformed escape, invalid code point or
/// unpaired surrogate is 42601.
pub fn decodeUnicode(raw: []const u8, escape: u8, out: ?[]u8) Error!usize {
    return decodeUnicodeQuoted(raw, escape, '\'', out);
}

pub fn decodeUnicodeQuoted(raw: []const u8, escape: u8, quote: u8, out: ?[]u8) Error!usize {
    return decodeUnicodeFailure(raw, escape, quote, out, null);
}

/// decodeUnicodeQuoted noting why and where it failed (str_udeescape's
/// errors and their positions).
pub fn decodeUnicodeFailure(raw: []const u8, escape: u8, quote: u8, out: ?[]u8, fail: ?*EscapeFailure) Error!usize {
    var sink: Sink = .{ .out = out };
    var plain: Plain = .{ .raw = raw, .quote = quote };
    var pair: u32 = 0;
    const Note = struct {
        fn at(target: ?*EscapeFailure, kind: ScanFailure, offset: usize) Error {
            if (target) |f| f.* = .{ .kind = kind, .at = offset, .end = offset };
            return error.Syntax;
        }
    };
    while (!plain.done()) {
        const byte = plain.peek(0).?;
        if (byte != escape) {
            if (pair != 0) return Note.at(fail, .surrogate_pair, plain.at);
            sink.byte(byte);
            plain.skip(1);
            continue;
        }
        if (plain.peek(1) == escape) {
            if (pair != 0) return Note.at(fail, .surrogate_pair, plain.at);
            sink.byte(escape);
            plain.skip(2);
            continue;
        }
        const escape_at = plain.at;
        var code: u32 = 0;
        var width: usize = 4;
        var first: usize = 1;
        if (plain.peek(1) == '+') {
            width = 6;
            first = 2;
        }
        for (0..width) |index| {
            const digit = plain.peek(first + index) orelse return Note.at(fail, .unicode_escape, escape_at);
            code = code * 16 + (hexValue(digit) orelse return Note.at(fail, .unicode_escape, escape_at));
        }
        plain.skip(first + width);
        if (!validScalarValue(code) and !surrogateFirst(code) and !surrogateSecond(code)) return Note.at(fail, .escape_value, escape_at);
        if (pair != 0) {
            if (!surrogateSecond(code)) return Note.at(fail, .surrogate_pair, escape_at);
            code = 0x10000 + ((pair & 0x3ff) << 10) + (code & 0x3ff);
            pair = 0;
        } else if (surrogateSecond(code)) return Note.at(fail, .surrogate_pair, escape_at);
        if (surrogateFirst(code)) pair = code else sink.scalar(code);
    }
    if (pair != 0) return Note.at(fail, .surrogate_pair, raw.len);
    return sink.len;
}
