//! JSON input diagnostics (Layer 0, json lane), after PostgreSQL's
//! common/jsonapi.c (json_lex, json_lex_string, json_lex_number, the
//! recursive-descent pg_parse_json, report_parse_error, json_errdetail)
//! and jsonfuncs.c (json_errsave_error, report_json_context).
//!
//! The engine's own JSON parser only says whether text is valid. When
//! json_in / jsonb_in reject text, `describe` runs PostgreSQL's lexer and
//! parser decisions over it once more to find the error PostgreSQL
//! reports: the DETAIL (the offending token, as json_errdetail words it)
//! and the CONTEXT line (the input line up to the token, at most about
//! 50 bytes, with "..." where it is cut). Nothing is allocated: nesting is
//! tracked in a fixed bit stack (deeper input is left undescribed).
const types = @import("types.sig");
const messages = @import("messages.sig");
const Error = types.Error;

/// JsonParseErrorType values json_in / jsonb_in can report.
pub const Kind = enum {
    none,
    invalid_token,
    escaping_invalid,
    escaping_required,
    expected_end,
    expected_array_next,
    expected_colon,
    expected_json,
    expected_more,
    expected_object_first,
    expected_object_next,
    expected_string,
    unicode_code_point_zero,
    unicode_escape_format,
    unicode_high_surrogate,
    unicode_low_surrogate,
};

pub const Diagnosis = struct {
    kind: Kind = .none,
    /// The token json_errdetail names: text[token_start..token_end].
    token_start: usize = 0,
    token_end: usize = 0,
    line: usize = 1,
    line_start: usize = 0,
    /// The current token is the end of input (no "..." suffix).
    at_end: bool = false,
};

const Tok = enum { invalid, end, object_start, object_end, array_start, array_end, comma, colon, string, number, true_value, false_value, null_value };

/// JSON_ALPHANUMERIC_CHAR.
fn alphanumeric(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c >= 0x80;
}

fn hexValue(c: u8) ?u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

/// pg_mblen of the UTF-8 character `lead` starts.
fn charLength(lead: u8) usize {
    if (lead < 0x80) return 1;
    if (lead >= 0xf0) return 4;
    if (lead >= 0xe0) return 3;
    if (lead >= 0xc0) return 2;
    return 1;
}

const Lexer = struct {
    text: []const u8,
    /// jsonb_in de-escapes strings (surrogate pairs, \u0000); json_in
    /// only checks the escape syntax.
    escapes: bool,
    deepest: usize = 0,
    tok: Tok = .invalid,
    token_start: usize = 0,
    token_end: usize = 0,
    line: usize = 1,
    line_start: usize = 0,

    /// json_lex: the next token, or the error it is.
    fn next(self: *Lexer) Kind {
        const text = self.text;
        var s = self.token_end;
        while (s < text.len and (text[s] == ' ' or text[s] == '\t' or text[s] == '\n' or text[s] == '\r')) : (s += 1) {
            if (text[s] == '\n') {
                self.line += 1;
                self.line_start = s + 1;
            }
        }
        self.token_start = s;
        if (s >= text.len) {
            self.token_end = s;
            self.tok = .end;
            return .none;
        }
        const single: ?Tok = switch (text[s]) {
            '{' => .object_start,
            '}' => .object_end,
            '[' => .array_start,
            ']' => .array_end,
            ',' => .comma,
            ':' => .colon,
            else => null,
        };
        if (single) |tok| {
            self.token_end = s + 1;
            self.tok = tok;
            return .none;
        }
        switch (text[s]) {
            '"' => {
                const kind = self.string();
                if (kind == .none) self.tok = .string;
                return kind;
            },
            '-' => return self.number(s + 1),
            '0'...'9' => return self.number(s),
            else => {
                var p = s;
                while (p < text.len and alphanumeric(text[p])) p += 1;
                if (p == s) {
                    self.token_end = s + 1;
                    return .invalid_token;
                }
                self.token_end = p;
                const word = text[s..p];
                if (types.same(word, "true")) {
                    self.tok = .true_value;
                } else if (types.same(word, "null")) {
                    self.tok = .null_value;
                } else if (types.same(word, "false")) {
                    self.tok = .false_value;
                } else return .invalid_token;
                return .none;
            },
        }
    }

    /// FAIL_AT_CHAR_END: the token ends after the character at `s`.
    fn failAtCharEnd(self: *Lexer, s: usize, kind: Kind) Kind {
        self.token_end = @min(self.text.len, s + charLength(self.text[s]));
        return kind;
    }

    /// json_lex_string from the opening quote at token_start.
    fn string(self: *Lexer) Kind {
        const text = self.text;
        var s = self.token_start;
        var high: ?u32 = null;
        while (true) {
            s += 1;
            if (s >= text.len) {
                self.token_end = s;
                return .invalid_token;
            }
            const c = text[s];
            if (c == '"') break;
            if (c == '\\') {
                s += 1;
                if (s >= text.len) {
                    self.token_end = s;
                    return .invalid_token;
                }
                if (text[s] == 'u') {
                    var code: u32 = 0;
                    for (0..4) |_| {
                        s += 1;
                        if (s >= text.len) {
                            self.token_end = s;
                            return .invalid_token;
                        }
                        const digit = hexValue(text[s]) orelse return self.failAtCharEnd(s, .unicode_escape_format);
                        code = code * 16 + digit;
                    }
                    if (!self.escapes) continue;
                    if (code >= 0xd800 and code <= 0xdbff) {
                        if (high != null) return self.failAtCharEnd(s, .unicode_high_surrogate);
                        high = code;
                        continue;
                    } else if (code >= 0xdc00 and code <= 0xdfff) {
                        if (high == null) return self.failAtCharEnd(s, .unicode_low_surrogate);
                        high = null;
                        continue;
                    }
                    if (high != null) return self.failAtCharEnd(s, .unicode_low_surrogate);
                    if (code == 0) return self.failAtCharEnd(s, .unicode_code_point_zero);
                    continue;
                }
                if (self.escapes and high != null) return self.failAtCharEnd(s, .unicode_low_surrogate);
                switch (text[s]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                    else => {
                        // Only the escape sequence is reported.
                        self.token_start = s;
                        return self.failAtCharEnd(s, .escaping_invalid);
                    },
                }
                continue;
            }
            if (self.escapes and high != null) return self.failAtCharEnd(s, .unicode_low_surrogate);
            if (c <= 31) {
                self.token_end = s;
                return .escaping_required;
            }
        }
        if (high != null) {
            self.token_end = s + 1;
            return .unicode_low_surrogate;
        }
        self.token_end = s + 1;
        return .none;
    }

    /// json_lex_number from `start` (after any minus sign).
    fn number(self: *Lexer, start: usize) Kind {
        const text = self.text;
        var s = start;
        var bad = false;
        if (s < text.len and text[s] == '0') {
            s += 1;
        } else if (s < text.len and text[s] >= '1' and text[s] <= '9') {
            while (s < text.len and text[s] >= '0' and text[s] <= '9') s += 1;
        } else bad = true;
        if (s < text.len and text[s] == '.') {
            s += 1;
            if (s == text.len or text[s] < '0' or text[s] > '9') {
                bad = true;
            } else {
                while (s < text.len and text[s] >= '0' and text[s] <= '9') s += 1;
            }
        }
        if (s < text.len and (text[s] == 'e' or text[s] == 'E')) {
            s += 1;
            if (s < text.len and (text[s] == '+' or text[s] == '-')) s += 1;
            if (s == text.len or text[s] < '0' or text[s] > '9') {
                bad = true;
            } else {
                while (s < text.len and text[s] >= '0' and text[s] <= '9') s += 1;
            }
        }
        while (s < text.len and alphanumeric(text[s])) : (s += 1) bad = true;
        self.token_end = s;
        if (bad) return .invalid_token;
        self.tok = .number;
        return .none;
    }
};

/// Containers deeper than this are left undescribed.
const max_depth = 6400;

/// What PostgreSQL's parser reports for `text` (none: it accepts it).
pub fn diagnose(text: []const u8, escapes: bool) Diagnosis {
    var lexer: Lexer = .{ .text = text, .escapes = escapes };
    const kind = run(&lexer);
    return .{
        .kind = kind,
        .token_start = lexer.token_start,
        .token_end = lexer.token_end,
        .line = lexer.line,
        .line_start = lexer.line_start,
        .at_end = lexer.tok == .end,
    };
}

/// report_parse_error: a missing token at the end of input is
/// JSON_EXPECTED_MORE, otherwise the error of the parse context.
fn expected(lexer: *const Lexer, kind: Kind) Kind {
    return if (lexer.tok == .end) .expected_more else kind;
}

/// The containers open where PostgreSQL's recursive parser is deepest in
/// `text`, up to its first error or `max_depth`.
pub fn deepest(text: []const u8) usize {
    var lexer: Lexer = .{ .text = text, .escapes = false };
    _ = run(&lexer);
    return lexer.deepest;
}

fn run(lexer: *Lexer) Kind {
    // One bit per open container: 1 object, 0 array.
    var objects: [max_depth / 8]u8 = @splat(0);
    var depth: usize = 0;
    var kind = lexer.next();
    if (kind != .none) return kind;
    // State: expecting a value (`value`) or after one.
    var value = true;
    while (true) {
        if (value) {
            switch (lexer.tok) {
                .object_start, .array_start => {
                    if (depth == max_depth) return .none;
                    const object = lexer.tok == .object_start;
                    if (object) objects[depth / 8] |= @as(u8, 1) << @intCast(depth % 8) else objects[depth / 8] &= ~(@as(u8, 1) << @intCast(depth % 8));
                    depth += 1;
                    lexer.deepest = @max(lexer.deepest, depth);
                    kind = lexer.next();
                    if (kind != .none) return kind;
                    if (object) {
                        switch (lexer.tok) {
                            .string => {
                                kind = field(lexer);
                                if (kind != .none) return kind;
                                continue;
                            },
                            .object_end => {},
                            else => return expected(lexer, .expected_object_first),
                        }
                    } else if (lexer.tok != .array_end) continue;
                    // An empty container: its closing token ends it.
                    depth -= 1;
                    kind = lexer.next();
                    if (kind != .none) return kind;
                    value = false;
                },
                .string, .number, .true_value, .false_value, .null_value => {
                    kind = lexer.next();
                    if (kind != .none) return kind;
                    value = false;
                },
                else => return expected(lexer, .expected_json),
            }
            continue;
        }
        if (depth == 0) {
            if (lexer.tok != .end) return .expected_end;
            return .none;
        }
        const object = objects[(depth - 1) / 8] & (@as(u8, 1) << @intCast((depth - 1) % 8)) != 0;
        if (lexer.tok == .comma) {
            kind = lexer.next();
            if (kind != .none) return kind;
            if (object) {
                kind = field(lexer);
                if (kind != .none) return kind;
            }
            value = true;
            continue;
        }
        if (lexer.tok != (if (object) Tok.object_end else Tok.array_end))
            return expected(lexer, if (object) .expected_object_next else .expected_array_next);
        depth -= 1;
        kind = lexer.next();
        if (kind != .none) return kind;
    }
}

/// parse_object_field up to its value: a string key and a colon.
fn field(lexer: *Lexer) Kind {
    if (lexer.tok != .string) return expected(lexer, .expected_string);
    var kind = lexer.next();
    if (kind != .none) return kind;
    if (lexer.tok != .colon) return expected(lexer, .expected_colon);
    kind = lexer.next();
    return kind;
}

/// json_errsave_error for text json_in (escapes false) or jsonb_in
/// (escapes true) rejected with `err`: message, DETAIL and CONTEXT.
/// Whether it described the error.
pub noinline fn describe(report: *messages.Report, err: Error, text: []const u8, escapes: bool) bool {
    const found = diagnose(text, escapes);
    if (found.kind == .none) return false;
    const unsupported = found.kind == .unicode_code_point_zero;
    if (unsupported != (err == error.UntranslatableCharacter)) return false;
    const builder = report.begin(err).message("{s}", .{if (unsupported) "unsupported Unicode escape sequence" else "invalid input syntax for type json"});
    const token = text[@min(found.token_start, found.token_end)..found.token_end];
    _ = switch (found.kind) {
        .none => unreachable,
        .invalid_token => builder.detail("Token \"{s}\" is invalid.", .{token}),
        .escaping_invalid => builder.detail("Escape sequence \"\\{s}\" is invalid.", .{token}),
        .escaping_required => builder.detail("Character with value 0x{x:0>2} must be escaped.", .{text[found.token_end]}),
        .expected_end => builder.detail("Expected end of input, but found \"{s}\".", .{token}),
        .expected_array_next => builder.detail("Expected \",\" or \"]\", but found \"{s}\".", .{token}),
        .expected_colon => builder.detail("Expected \":\", but found \"{s}\".", .{token}),
        .expected_json => builder.detail("Expected JSON value, but found \"{s}\".", .{token}),
        .expected_more => builder.detail("The input string ended unexpectedly.", .{}),
        .expected_object_first => builder.detail("Expected string or \"}}\", but found \"{s}\".", .{token}),
        .expected_object_next => builder.detail("Expected \",\" or \"}}\", but found \"{s}\".", .{token}),
        .expected_string => builder.detail("Expected string, but found \"{s}\".", .{token}),
        .unicode_code_point_zero => builder.detail("\\u0000 cannot be converted to text.", .{}),
        .unicode_escape_format => builder.detail("\"\\u\" must be followed by four hexadecimal digits.", .{}),
        .unicode_high_surrogate => builder.detail("Unicode high surrogate must not follow a high surrogate.", .{}),
        .unicode_low_surrogate => builder.detail("Unicode low surrogate must follow a high surrogate.", .{}),
    };
    // report_json_context: the line up to the token's end, cut from the
    // left to under 50 bytes at a character boundary.
    const end = found.token_end;
    var start = found.line_start;
    while (end - start >= 50) start += @min(end - start, charLength(text[start]));
    if (start - found.line_start <= 3) start = found.line_start;
    const prefix: []const u8 = if (start > found.line_start) "..." else "";
    const suffix: []const u8 = if (!found.at_end and end < text.len and text[end] != '\n' and text[end] != '\r') "..." else "";
    report.print(.context, "JSON data, line {d}: {s}{s}{s}", .{ found.line, prefix, text[start..end], suffix });
    return true;
}
